//
//  FileRecordStore.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

enum FileOperation: Sendable, Equatable {
    case open
    case write(byteCount: Int)
    case read
    case sync
    case truncate
    case syncDirectory
    case rename
    case remove
}

enum FaultAction: Sendable, Equatable {
    case proceed
    case fail(errno: Int32)
    case shortWrite(bytesWritten: Int)
    case partialWrite(bytesWritten: Int, errno: Int32)
}

/// Append-only log store. A batch counts only once its commit marker is written and synchronized.
/// Compaction rewrites the log into `temporaryFileName` and renames it over `fileName`;
/// `fileName` is always the source of truth and a leftover temporary file is only ever deleted.
/// From its first `recover()` until it is deallocated, the store holds an exclusive lock on
/// `lockFileName`, a separate file that is never replaced or deleted, so one directory has one store.
actor FileRecordStore: RecordStore {
    static let fileName = "records.log"
    static let temporaryFileName = "records.log.compacting"
    static let lockFileName = "store.lock"

    private enum Phase {
        case notRecovered
        case ready
        case unavailable
    }

    private struct Recovered {
        var offsets: [Int] = []
        var firstPosition: UInt64 = 1
        var recordIDs: Set<BLERecord.ID> = []
        var deviceCursor: Data?
        var nextPosition: UInt64 = 1
        var processed: UInt64 = 0
        var end = LogFormat.fileHeader.count
    }

    private let directory: URL
    private let maxBodyLength: Int
    private let faultHook: (@Sendable (FileOperation) -> FaultAction)?

    private var phase = Phase.notRecovered
    private var lockDescriptor: Int32 = -1
    private var descriptor: Int32 = -1
    private var logicalEnd = 0
    private var entryOffsets: [Int] = []
    private var firstPosition: UInt64 = 1
    private var recordIDs: Set<BLERecord.ID> = []
    private var deviceCursor: Data?
    private var nextPosition: UInt64 = 1
    private var processed: UInt64 = 0
    private var durableProcessed: UInt64 = 0
    private var delivered: UInt64 = 0

    init(
        directory: URL,
        maxBodyLength: Int = LogFormat.defaultMaxBodyLength,
        faultHook: (@Sendable (FileOperation) -> FaultAction)? = nil
    ) {
        self.directory = directory
        self.maxBodyLength = maxBodyLength
        self.faultHook = faultHook
    }

    deinit {
        if descriptor >= 0 {
            close(descriptor)
        }
        if lockDescriptor >= 0 {
            close(lockDescriptor)
        }
    }

    /// Opens `lockFileName` in `directory` and takes its exclusive lock, which lasts until the returned
    /// descriptor is closed. Throws `StoreError.locked` if another descriptor holds it.
    static func acquireLock(in directory: URL) throws -> Int32 {
        let fd = open(directory.appendingPathComponent(lockFileName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.io(errno: errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw code == EWOULDBLOCK ? StoreError.locked : StoreError.io(errno: code)
        }
        return fd
    }

    #if DEBUG
    /// For tests that reopen a directory: closes the store's files, and so releases its lock, as process
    /// termination would. The store is unavailable afterwards.
    func simulateTermination() {
        if descriptor >= 0 {
            close(descriptor)
            descriptor = -1
        }
        if lockDescriptor >= 0 {
            close(lockDescriptor)
            lockDescriptor = -1
        }
        phase = .unavailable
    }
    #endif

    /// Highest processed position covered by a successful synchronization.
    var durableProcessedThrough: StorePosition? { Self.position(durableProcessed) }

    func recover() throws -> StoreState {
        switch phase {
        case .ready: return state
        case .unavailable: throw StoreError.unavailable
        case .notRecovered: break
        }
        if lockDescriptor < 0 {
            lockDescriptor = try Self.acquireLock(in: directory)
        }

        guard FileManager.default.fileExists(atPath: logPath) || !FileManager.default.fileExists(atPath: temporaryPath) else {
            throw StoreError.corrupted
        }
        try check(.open)
        let fd = open(logPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.io(errno: errno) }

        do {
            let recovered = try load(fd)
            descriptor = fd
            logicalEnd = recovered.end
            entryOffsets = recovered.offsets
            firstPosition = recovered.firstPosition
            recordIDs = recovered.recordIDs
            deviceCursor = recovered.deviceCursor
            nextPosition = recovered.nextPosition
            processed = recovered.processed
            durableProcessed = recovered.processed
            delivered = recovered.processed
            phase = .ready
            removeTemporaryFile()
            return state
        } catch {
            close(fd)
            throw error
        }
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor cursor: Data?) throws -> CommitReceipt {
        try ensureReady()

        var accepted: [SyncItem.Content] = []
        var batchIDs: Set<BLERecord.ID> = []
        var duplicates = 0
        for content in contents {
            if case let .record(record) = content,
               recordIDs.contains(record.id) || !batchIDs.insert(record.id).inserted {
                duplicates += 1
                continue
            }
            accepted.append(content)
        }

        if accepted.isEmpty, cursor == nil {
            return receipt(lastPosition: nil, duplicates: duplicates)
        }

        let newNext = try StorePosition.advancing(nextPosition, by: accepted.count)
        var buffer: [UInt8] = []
        var offsets: [Int] = []
        for (index, content) in accepted.enumerated() {
            let position = StorePosition(rawValue: nextPosition + UInt64(index))
            offsets.append(logicalEnd + buffer.count)
            buffer += try LogFormat.encode(Self.entry(content, at: position), maxBodyLength: maxBodyLength)
        }
        buffer += try LogFormat.encode(.commit(deviceCursor: cursor), maxBodyLength: maxBodyLength)

        try append(buffer, synchronize: true)

        entryOffsets += offsets
        for case let .record(record) in accepted {
            recordIDs.insert(record.id)
        }
        if let cursor {
            deviceCursor = cursor
        }
        nextPosition = newNext
        let lastPosition = accepted.isEmpty ? nil : StorePosition(rawValue: newNext - 1)
        return receipt(lastPosition: lastPosition, duplicates: duplicates)
    }

    func entries(after position: StorePosition?, limit: Int) throws -> [SyncItem] {
        try ensureReady()
        let start = position?.rawValue ?? processed
        guard limit > 0, start >= processed, start <= delivered else { throw StoreError.invalidReadRequest }

        var items: [SyncItem] = []
        var next = start + 1
        while items.count < limit, next < nextPosition {
            items.append(try readItem(at: next))
            next += 1
        }
        if let last = items.last {
            delivered = max(delivered, last.position.rawValue)
        }
        return items
    }

    func markProcessed(through position: StorePosition) throws {
        try ensureReady()
        guard position.rawValue > processed else { return }
        guard position.rawValue <= delivered else { throw StoreError.invalidProcessedPosition }
        let entry = try LogFormat.encode(.checkpoint(processedThrough: position), maxBodyLength: maxBodyLength)
        try append(entry, synchronize: false)
        processed = position.rawValue
    }

    /// Drops entries at or below the durable checkpoint. A newer, unsynchronized checkpoint is carried
    /// into the new log and becomes durable with it. Fails without touching the log until the rename;
    /// a directory synchronization failure after the rename makes the store unavailable.
    func compact() throws {
        try ensureReady()
        let retainedFrom = durableProcessed + 1
        var buffer = LogFormat.fileHeader
        buffer += try LogFormat.encode(
            .snapshot(
                nextPosition: StorePosition(rawValue: nextPosition),
                processedThrough: Self.position(durableProcessed),
                deviceCursor: deviceCursor
            ),
            maxBodyLength: maxBodyLength
        )
        var offsets: [Int] = []
        var ids: Set<BLERecord.ID> = []
        for position in retainedFrom ..< nextPosition {
            let (bytes, item) = try readEntry(at: position)
            offsets.append(buffer.count)
            buffer += bytes
            if case let .record(record) = item.content {
                ids.insert(record.id)
            }
        }
        buffer += try LogFormat.encode(.commit(deviceCursor: nil), maxBodyLength: maxBodyLength)
        if processed > durableProcessed {
            buffer += try LogFormat.encode(
                .checkpoint(processedThrough: StorePosition(rawValue: processed)),
                maxBodyLength: maxBodyLength
            )
        }

        try check(.open)
        let fd = open(temporaryPath, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.io(errno: errno) }
        do {
            try writeAll(fd, buffer, at: 0)
            try synchronize(fd)
            try check(.rename)
            guard rename(temporaryPath, logPath) == 0 else { throw StoreError.io(errno: errno) }
        } catch {
            close(fd)
            removeTemporaryFile()
            throw error
        }

        close(descriptor)
        descriptor = fd
        logicalEnd = buffer.count
        entryOffsets = offsets
        firstPosition = retainedFrom
        recordIDs = ids
        do {
            try synchronizeDirectory()
        } catch {
            phase = .unavailable
            throw error
        }
        durableProcessed = processed
    }

    // MARK: - Recovery

    private func load(_ fd: Int32) throws -> Recovered {
        let size = lseek(fd, 0, SEEK_END)
        guard size >= 0 else { throw StoreError.io(errno: errno) }
        let bytes = try readAll(fd, offset: 0, count: Int(size))
        let header = LogFormat.fileHeader

        if bytes.count < header.count {
            guard bytes.allSatisfy({ $0 == 0 }) || bytes.elementsEqual(header.prefix(bytes.count)) else {
                throw StoreError.corrupted
            }
            try truncateFile(fd, to: 0)
            try writeAll(fd, header, at: 0)
            try synchronize(fd)
            try synchronizeDirectory()
            return Recovered()
        }
        guard bytes.prefix(header.count).elementsEqual(header) else { throw StoreError.corrupted }

        var recovered = Recovered()
        var pending: [(id: BLERecord.ID?, offset: Int)] = []
        var snapshotNext: UInt64?
        var stableEnd = header.count
        var offset = header.count

        scan: while offset < bytes.count {
            switch LogFormat.parse(bytes, at: offset, maxBodyLength: maxBodyLength) {
            case .corrupted:
                throw StoreError.corrupted
            case .incomplete:
                // One or two bytes match the start of any frame, so they are treated as a
                // snapshot only where a snapshot may appear: the first entry.
                if LogFormat.isSnapshotPrefix(bytes, at: offset),
                   offset == header.count || bytes.count - offset >= 3 {
                    throw StoreError.corrupted
                }
                break scan
            case let .entry(entry, end):
                let expected = try? StorePosition.advancing(recovered.nextPosition, by: pending.count)
                switch entry {
                case let .record(record, position):
                    guard position.rawValue == expected else { throw StoreError.corrupted }
                    pending.append((record.id, offset))
                case let .lossMarker(_, position):
                    guard position.rawValue == expected else { throw StoreError.corrupted }
                    pending.append((nil, offset))
                case let .commit(cursor):
                    guard let expected, snapshotNext == nil || snapshotNext == expected else { throw StoreError.corrupted }
                    snapshotNext = nil
                    for item in pending {
                        recovered.offsets.append(item.offset)
                        if let id = item.id {
                            recovered.recordIDs.insert(id)
                        }
                    }
                    recovered.nextPosition = expected
                    if let cursor {
                        recovered.deviceCursor = cursor
                    }
                    pending = []
                    stableEnd = end
                case let .checkpoint(position):
                    guard pending.isEmpty, snapshotNext == nil,
                          position.rawValue >= recovered.processed,
                          position.rawValue < recovered.nextPosition else { throw StoreError.corrupted }
                    recovered.processed = position.rawValue
                    stableEnd = end
                case let .snapshot(next, processedThrough, cursor):
                    guard offset == header.count else { throw StoreError.corrupted }
                    let processed = processedThrough?.rawValue ?? 0
                    recovered.processed = processed
                    recovered.firstPosition = processed + 1
                    recovered.nextPosition = processed + 1
                    recovered.deviceCursor = cursor
                    snapshotNext = next.rawValue
                }
                offset = end
            }
        }
        guard snapshotNext == nil else { throw StoreError.corrupted }

        if stableEnd < bytes.count {
            try truncateFile(fd, to: stableEnd)
        }
        try synchronize(fd)
        try synchronizeDirectory()
        recovered.end = stableEnd
        return recovered
    }

    // MARK: - Reads and writes

    private func readItem(at position: UInt64) throws -> SyncItem {
        try readEntry(at: position).item
    }

    private func readEntry(at position: UInt64) throws -> (bytes: [UInt8], item: SyncItem) {
        let offset = entryOffsets[Int(position - firstPosition)]
        let header = try readAll(descriptor, offset: offset, count: LogFormat.frameHeaderLength)
        guard let length = LogFormat.entryLength(frameHeader: header),
              length <= LogFormat.frameHeaderLength + maxBodyLength + LogFormat.checksumLength else {
            throw StoreError.corrupted
        }
        let bytes = try readAll(descriptor, offset: offset, count: length)
        guard case let .entry(entry, _) = LogFormat.parse(bytes, at: 0, maxBodyLength: maxBodyLength) else {
            throw StoreError.corrupted
        }
        switch entry {
        case let .record(record, stored) where stored.rawValue == position:
            return (bytes, SyncItem(content: .record(record), position: stored))
        case let .lossMarker(report, stored) where stored.rawValue == position:
            return (bytes, SyncItem(content: .recordsLost(report), position: stored))
        default:
            throw StoreError.corrupted
        }
    }

    /// Writes at the logical end. On write failure the batch is rolled back; if rollback or
    /// synchronization fails, the store becomes unavailable and nothing is acknowledged.
    private func append(_ bytes: [UInt8], synchronize shouldSynchronize: Bool) throws {
        let start = logicalEnd
        do {
            try writeAll(descriptor, bytes, at: start)
        } catch {
            do {
                try truncateFile(descriptor, to: start)
                try synchronize(descriptor)
            } catch {
                phase = .unavailable
            }
            throw error
        }
        logicalEnd = start + bytes.count

        guard shouldSynchronize else { return }
        do {
            try synchronize(descriptor)
        } catch {
            phase = .unavailable
            throw error
        }
        durableProcessed = processed
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8], at offset: Int) throws {
        var written = 0
        while written < bytes.count {
            let remaining = bytes.count - written
            var count = remaining
            var injectedError: Int32?
            switch fault(.write(byteCount: remaining)) {
            case .proceed:
                break
            case let .fail(code):
                count = 0
                injectedError = code
            case let .shortWrite(bytesWritten):
                count = min(max(bytesWritten, 0), remaining)
            case let .partialWrite(bytesWritten, code):
                count = min(max(bytesWritten, 0), remaining)
                injectedError = code
            }

            if count > 0 {
                let result = bytes.withUnsafeBytes { buffer in
                    pwrite(fd, buffer.baseAddress! + written, count, off_t(offset + written))
                }
                if result < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw StoreError.io(errno: code)
                }
                written += result
            }
            if let injectedError {
                if injectedError == EINTR { continue }
                throw StoreError.io(errno: injectedError)
            }
            if count == 0 {
                throw StoreError.io(errno: EIO)
            }
        }
    }

    private func readAll(_ fd: Int32, offset: Int, count: Int) throws -> [UInt8] {
        try check(.read)
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let result = buffer.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress! + done, count - done, off_t(offset + done))
            }
            if result < 0 {
                let code = errno
                if code == EINTR { continue }
                throw StoreError.io(errno: code)
            }
            guard result > 0 else { throw StoreError.io(errno: EIO) }
            done += result
        }
        return buffer
    }

    private func synchronize(_ fd: Int32) throws {
        try check(.sync)
        #if canImport(Darwin)
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { throw StoreError.io(errno: code) }
        #endif
        guard fsync(fd) == 0 else { throw StoreError.io(errno: errno) }
    }

    private func synchronizeDirectory() throws {
        try check(.syncDirectory)
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw StoreError.io(errno: errno) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw StoreError.io(errno: errno) }
    }

    /// Best effort: a leftover temporary file is harmless and is removed by the next recovery or compaction.
    private func removeTemporaryFile() {
        guard case .proceed = fault(.remove) else { return }
        unlink(temporaryPath)
    }

    private func truncateFile(_ fd: Int32, to length: Int) throws {
        try check(.truncate)
        guard ftruncate(fd, off_t(length)) == 0 else { throw StoreError.io(errno: errno) }
    }

    // MARK: - Helpers

    private var logPath: String { directory.appendingPathComponent(Self.fileName).path }
    private var temporaryPath: String { directory.appendingPathComponent(Self.temporaryFileName).path }

    private func fault(_ operation: FileOperation) -> FaultAction {
        faultHook?(operation) ?? .proceed
    }

    private func check(_ operation: FileOperation) throws {
        if case let .fail(code) = fault(operation) {
            throw StoreError.io(errno: code)
        }
    }

    private func ensureReady() throws {
        switch phase {
        case .ready: return
        case .notRecovered: throw StoreError.notRecovered
        case .unavailable: throw StoreError.unavailable
        }
    }

    private var state: StoreState {
        StoreState(
            deviceCursor: deviceCursor,
            processedThrough: Self.position(processed),
            nextPosition: StorePosition(rawValue: nextPosition),
            pendingCount: Int(nextPosition - 1 - processed)
        )
    }

    private func receipt(lastPosition: StorePosition?, duplicates: Int) -> CommitReceipt {
        CommitReceipt(
            deviceCursor: deviceCursor,
            lastPosition: lastPosition,
            pendingCount: Int(nextPosition - 1 - processed),
            duplicatesSkipped: duplicates
        )
    }

    private static func position(_ rawValue: UInt64) -> StorePosition? {
        rawValue == 0 ? nil : StorePosition(rawValue: rawValue)
    }

    private static func entry(_ content: SyncItem.Content, at position: StorePosition) -> LogFormat.Entry {
        switch content {
        case let .record(record): return .record(record, position: position)
        case let .recordsLost(report): return .lossMarker(report, position: position)
        }
    }
}
