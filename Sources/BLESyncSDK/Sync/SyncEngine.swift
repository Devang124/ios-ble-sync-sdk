//
//  SyncEngine.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Connects to one device, receives records through `WireReceiver`, commits each record durably
/// and only then ACKs the store's cursor. Reconnects with backoff, pauses when the store's
/// backlog is full. Delivery into the store is at-least-once; duplicates are filtered by the
/// sequencer and by the store's record IDs.
actor SyncEngine {
    struct Configuration: Sendable {
        /// Time allowed for `connect` plus the first status. CoreBluetooth connects never time out.
        var handshakeTimeoutNanoseconds: UInt64 = 10_000_000_000
        /// Intake pauses once the store holds this many unprocessed entries, counting records and
        /// loss markers alike (`RecordStore` `pendingCount`).
        var maxPendingEntries = 1_000
        /// Wire faults tolerated after a RESUME before giving up on the connection.
        var maxResyncFaultsWithoutProgress = 32
        /// Interval of the progress timer: while connected, a status is requested once per interval
        /// in which nothing was committed and no status arrived.
        var progressPollNanoseconds: UInt64 = 5_000_000_000
        /// Polls in a row without a commit, while the device shows pending data or does not answer,
        /// before the session ends. A session ended this way counts as a failed reconnect attempt.
        var maxUnproductivePolls = 3
        var reconnectPolicy = ReconnectPolicy.standard
        var wireLimits = WireLimits.reference
    }

    private enum SessionEnd {
        case stopped
        case paused
        case failed(SyncError)
        case retry(poweredOff: Bool)
    }

    nonisolated let states: AsyncStream<SyncState>
    private let stateContinuation: AsyncStream<SyncState>.Continuation
    private(set) var state = SyncState.idle

    private let transport: BLETransport
    private let store: RecordStore
    private let sleeper: Sleeper
    private let log: LogSink
    private let configuration: Configuration
    private let onItemsCommitted: @Sendable () async -> Void

    private var device: BLEDevice?
    private var runTask: Task<Void, Never>?
    /// The store's cursor: from `recover()` or the latest successful commit, never from anything else.
    private var durableCursor: Data?
    /// The record whose commit set `durableCursor`, if this engine committed one; nil after a loss marker.
    private var durableRecord: BLERecord.ID?

    private var session = 0
    private var receiver = WireReceiver()
    private var watchdog: Task<Void, Never>?
    private var handshakeDone = false
    private var resyncOutstanding = false
    private var faultsWithoutProgress = 0
    private var progressTimer: Task<Void, Never>?
    private var pollGeneration = 0
    private var unproductivePolls = 0
    private var statusRequestOutstanding = false
    private var noProgressEnd = false
    private var sessionCommitted = false

    /// `onItemsCommitted` runs after each successful commit that added a record or loss marker.
    init(
        transport: BLETransport,
        store: RecordStore,
        sleeper: Sleeper,
        log: LogSink,
        configuration: Configuration = Configuration(),
        onItemsCommitted: @escaping @Sendable () async -> Void = {}
    ) {
        self.transport = transport
        self.store = store
        self.sleeper = sleeper
        self.log = log
        self.configuration = configuration
        self.onItemsCommitted = onItemsCommitted
        (states, stateContinuation) = AsyncStream.makeStream(of: SyncState.self, bufferingPolicy: .bufferingNewest(1))
    }

    deinit {
        stateContinuation.finish()
    }

    // MARK: - Lifecycle

    /// Starts syncing with `device`. Ignored while running or paused.
    func start(device: BLEDevice) {
        guard runTask == nil, state != .paused else { return }
        self.device = device
        launch()
    }

    /// Restarts intake after a pause. Returns once the backlog has been checked: if it is still full
    /// the engine stays paused and does not connect, otherwise it is already `connecting`.
    func resumeIntake() async {
        guard runTask == nil, state == .paused, device != nil else { return }
        await withCheckedContinuation { launch(backlogChecked: $0) }
    }

    /// Stops syncing and disconnects. Safe to call at any time and more than once.
    func stop() async {
        if let runTask {
            runTask.cancel()
            await transport.disconnect()
            await runTask.value
        }
        update(.idle)
    }

    private func launch(backlogChecked: CheckedContinuation<Void, Never>? = nil) {
        runTask = Task { await self.run(backlogChecked: backlogChecked) }
    }

    /// Resumes `backlogChecked` once intake is known to proceed or the run has ended.
    private func run(backlogChecked: CheckedContinuation<Void, Never>?) async {
        var backlogChecked = backlogChecked
        defer {
            runTask = nil
            backlogChecked?.resume()
        }
        guard let device else { return }
        do {
            let recovered = try await store.recover()
            durableCursor = recovered.deviceCursor
            guard recovered.pendingCount < configuration.maxPendingEntries else {
                update(.paused)
                return
            }
        } catch {
            log.log(.error, .persistence, "recover_failed", [])
            update(.failed(.persistenceFailed))
            return
        }

        update(.connecting)
        backlogChecked?.resume()
        backlogChecked = nil
        var failures = 0
        while !Task.isCancelled {
            switch await connectAndSync(device) {
            case .stopped:
                return
            case .paused:
                update(.paused)
                return
            case let .failed(error):
                update(.failed(error))
                return
            case let .retry(poweredOff):
                failures = handshakeDone && (!noProgressEnd || sessionCommitted) ? 1 : failures + 1
                guard let delay = configuration.reconnectPolicy.delay(beforeAttempt: failures) else {
                    update(.failed(poweredOff ? .bluetoothUnavailable(.poweredOff) : .reconnectAttemptsExhausted))
                    return
                }
                update(.reconnecting(attempt: failures))
                log.log(.info, .transport, "reconnect_scheduled", [LogField(key: "attempt", value: .int(failures))])
                do {
                    try await sleeper.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
        }
    }

    // MARK: - Session

    private func connectAndSync(_ device: BLEDevice) async -> SessionEnd {
        session += 1
        handshakeDone = false
        resyncOutstanding = false
        faultsWithoutProgress = 0
        unproductivePolls = 0
        statusRequestOutstanding = false
        noProgressEnd = false
        sessionCommitted = false
        receiver = WireReceiver(
            limits: configuration.wireLimits,
            durablePosition: durableCursor.flatMap(ReferenceWireFormat.position(fromCursor:))
        )
        watchdog = startWatchdog(for: session)
        defer {
            watchdog?.cancel()
            watchdog = nil
        }

        let end: SessionEnd
        do {
            let stream = try await transport.connect(to: device)
            end = try await sync(stream) ?? (Task.isCancelled ? .stopped : .retry(poweredOff: false))
        } catch {
            end = sessionEnd(for: error)
        }
        stopProgressTimer()
        if case .stopped = end { return end }
        await transport.disconnect()
        return end
    }

    private func sync(_ stream: AsyncThrowingStream<TransportNotification, Error>) async throws -> SessionEnd? {
        if let end = await requestStatus() { return end }
        for try await notification in stream {
            for event in receiver.receive(notification) {
                if let end = await handle(event) { return end }
            }
        }
        return nil
    }

    private func sessionEnd(for error: Error) -> SessionEnd {
        if Task.isCancelled { return .stopped }
        switch error as? TransportError {
        case .bluetoothUnavailable(.poweredOff):
            return .retry(poweredOff: true)
        case let .bluetoothUnavailable(reason):
            return .failed(.bluetoothUnavailable(reason))
        case .commandTooLong:
            log.log(.error, .transport, "command_too_long", [])
            return .failed(.connectionFailed)
        default:
            return .retry(poweredOff: false)
        }
    }

    private func startWatchdog(for session: Int) -> Task<Void, Never> {
        let timeout = configuration.handshakeTimeoutNanoseconds
        return Task { [sleeper] in
            do {
                try await sleeper.sleep(nanoseconds: timeout)
            } catch {
                return
            }
            await self.handshakeTimedOut(session: session)
        }
    }

    private func handshakeTimedOut(session: Int) async {
        guard session == self.session, !handshakeDone else { return }
        log.log(.warning, .transport, "handshake_timeout", [])
        await transport.disconnect()
    }

    /// Restarts the progress timer; a firing from any earlier arming is ignored.
    private func armProgressTimer() {
        pollGeneration += 1
        progressTimer?.cancel()
        let session = self.session
        let generation = pollGeneration
        let interval = configuration.progressPollNanoseconds
        progressTimer = Task { [sleeper] in
            do {
                try await sleeper.sleep(nanoseconds: interval)
            } catch {
                return
            }
            await self.progressTimerFired(session: session, generation: generation)
        }
    }

    private func stopProgressTimer() {
        pollGeneration += 1
        progressTimer?.cancel()
        progressTimer = nil
    }

    private func progressTimerFired(session: Int, generation: Int) async {
        guard session == self.session, generation == pollGeneration, runTask?.isCancelled == false else { return }
        progressTimer = nil
        statusRequestOutstanding = false
        guard unproductivePolls < configuration.maxUnproductivePolls else {
            log.log(.warning, .sync, "sync_not_progressing", [])
            noProgressEnd = true
            await transport.disconnect()
            return
        }
        unproductivePolls += 1
        armProgressTimer()
        let current = pollGeneration
        guard await requestStatus() != nil, session == self.session, current == pollGeneration else { return }
        noProgressEnd = true
        await transport.disconnect()
    }

    /// Sends a status request unless one is still unanswered in this timer interval.
    private func requestStatus() async -> SessionEnd? {
        guard !statusRequestOutstanding else { return nil }
        statusRequestOutstanding = true
        return await send([.statusRequest])
    }

    // MARK: - Events

    private func handle(_ event: WireEvent) async -> SessionEnd? {
        switch event {
        case let .status(status):
            return await handleStatus(status)
        case .bootChanged:
            log.log(.info, .sync, "boot_changed", [])
            return nil
        case let .record(record):
            return await handleRecord(record)
        case .resyncNeeded(.baselineUnknown):
            return await requestStatus()
        case .resyncNeeded:
            return await handleFault()
        }
    }

    private func handleStatus(_ status: DeviceStatus) async -> SessionEnd? {
        if !handshakeDone {
            handshakeDone = true
            watchdog?.cancel()
            update(.syncing)
        }
        resyncOutstanding = false
        faultsWithoutProgress = 0
        statusRequestOutstanding = false
        let durable = durableCursor.flatMap(ReferenceWireFormat.position(fromCursor:))
        let received = durable?.bootID == status.bootID ? durable?.sequence ?? 0 : 0
        if status.available?.upperBound ?? status.overwrittenThrough ?? 0 <= received {
            unproductivePolls = 0
        }
        armProgressTimer()

        switch ReferenceWireFormat.resumePlan(durableCursor: durableCursor, durableRecord: durableRecord, status: status) {
        case let .continueBoot(cursor):
            return await send([.ack(cursor: cursor), .resume(after: cursor)])
        case .requestAll:
            return await send([.resume(after: nil)])
        case let .recordLoss(report, cursor, through):
            log.log(.warning, .sync, "device_reported_loss", [])
            guard let receipt = await commit([.recordsLost(report)], cursor: cursor) else {
                return .failed(.persistenceFailed)
            }
            guard !Task.isCancelled else { return .stopped }
            guard receiver.markLost(through: through) else {
                log.log(.error, .sync, "loss_baseline_rejected", [])
                return .retry(poweredOff: false)
            }
            if let end = await acknowledge(receipt) { return end }
            if let end = pauseIfFull(receipt) { return end }
            return await send([.resume(after: receipt.deviceCursor)])
        }
    }

    private func handleRecord(_ record: BLERecord) async -> SessionEnd? {
        guard let cursor = ReferenceWireFormat.cursor(for: record) else { return .retry(poweredOff: false) }
        guard let receipt = await commit([.record(record)], cursor: cursor) else { return .failed(.persistenceFailed) }
        guard !Task.isCancelled else { return .stopped }
        resyncOutstanding = false
        faultsWithoutProgress = 0
        if let end = await acknowledge(receipt) { return end }
        return pauseIfFull(receipt)
    }

    private func handleFault() async -> SessionEnd? {
        guard handshakeDone else { return nil }
        if resyncOutstanding {
            faultsWithoutProgress += 1
            guard faultsWithoutProgress > configuration.maxResyncFaultsWithoutProgress else { return nil }
            log.log(.warning, .sync, "resync_not_progressing", [])
            return .retry(poweredOff: false)
        }
        resyncOutstanding = true
        log.log(.info, .wire, "resync_requested", [])
        let cursor = ReferenceWireFormat.resumeCursor(durableCursor: durableCursor, activeBoot: receiver.activeBoot)
        return await send([.resume(after: cursor)])
    }

    // MARK: - Persistence and commands

    /// Returns nil if the commit failed; nothing may then be acknowledged.
    private func commit(_ contents: [SyncItem.Content], cursor: Data) async -> CommitReceipt? {
        do {
            let receipt = try await store.commit(contents, deviceCursor: cursor)
            durableCursor = receipt.deviceCursor
            unproductivePolls = 0
            sessionCommitted = true
            armProgressTimer()
            if case let .record(record)? = contents.last {
                durableRecord = record.id
            } else {
                durableRecord = nil
            }
            log.log(.debug, .persistence, "committed", [LogField(key: "pending", value: .int(receipt.pendingCount))])
            if receipt.lastPosition != nil {
                await onItemsCommitted()
            }
            return receipt
        } catch {
            log.log(.error, .persistence, "commit_failed", [])
            return nil
        }
    }

    /// ACKs only the cursor of a commit that has already succeeded.
    private func acknowledge(_ receipt: CommitReceipt) async -> SessionEnd? {
        guard let cursor = receipt.deviceCursor else { return nil }
        return await send([.ack(cursor: cursor)])
    }

    private func pauseIfFull(_ receipt: CommitReceipt) -> SessionEnd? {
        guard receipt.pendingCount >= configuration.maxPendingEntries else { return nil }
        log.log(.info, .sync, "intake_paused", [LogField(key: "pending", value: .int(receipt.pendingCount))])
        return .paused
    }

    /// Sends nothing once the run is cancelled: a commit that completed stays durable, but shutdown wins.
    private func send(_ commands: [DeviceCommand]) async -> SessionEnd? {
        for command in commands {
            guard !Task.isCancelled else { return .stopped }
            guard let data = ReferenceWireFormat.encodeCommand(command) else { return .retry(poweredOff: false) }
            do {
                try await transport.send(data)
            } catch {
                return sessionEnd(for: error)
            }
        }
        return nil
    }

    private func update(_ newState: SyncState) {
        guard newState != state else { return }
        state = newState
        stateContinuation.yield(newState)
    }
}
