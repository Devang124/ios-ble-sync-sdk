//
//  SimulatedTransport.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK
import Foundation

/// `BLETransport` over a `SimulatedDevice`, with no CoreBluetooth and no wall-clock time. Commands reach the
/// device in write order and its answers are sent, through `faults`, before `send` returns. Delayed frames
/// wait on `sleeper`. Follows the bounded-buffer contract of `BLETransport`.
package actor SimulatedTransport: BLETransport {
    private struct RecordKey: Hashable {
        let bootID: BootID
        let sequence: UInt32
    }

    private struct Delayed {
        let due: UInt64
        let order: UInt64
        let data: Data
    }

    package nonisolated let peripheral: BLEDevice
    package private(set) var device: SimulatedDevice
    private let faults: FaultConfiguration
    private let seed: UInt64
    private let sleeper: VirtualSleeper
    private let bufferLimit: Int
    private let logLimit: Int?
    private let onCommand: (@Sendable (DeviceCommand) -> Void)?

    private var continuation: AsyncThrowingStream<TransportNotification, Error>.Continuation?
    private var dropped = 0
    private var delayed: [Delayed] = []
    private var delayOrder: UInt64 = 0
    private var pump: Task<Void, Never>?
    private var transmissions: [RecordKey: UInt64] = [:]
    private var statusCount: UInt64 = 0
    private var commandCount: UInt64 = 0
    private var connectCount: UInt64 = 0
    private var framesBlocked = false

    /// Commands written while connected, in order, including dropped ones. The latest `logLimit` only.
    package private(set) var commands: [DeviceCommand] = []
    /// Commands the link accepted that never reached the device (`FaultConfiguration.commandDrop`). The
    /// latest `logLimit` only.
    package private(set) var droppedCommands: [DeviceCommand] = []
    /// Writes that are not reference commands. The link accepts them and the device never acts on them.
    /// The latest `logLimit` only.
    package private(set) var rejectedWrites: [Data] = []
    /// Counts of everything the three logs above have held.
    package private(set) var commandTotal = 0
    package private(set) var droppedCommandTotal = 0
    package private(set) var rejectedWriteTotal = 0

    /// `onCommand` sees each decoded command as it is written, before the device or a fault does. A nil
    /// `logLimit` keeps every entry of the command logs. Returns nil if `bufferLimit` or `logLimit` is
    /// below 1, a delay range starts below 0, or a fragment of `faults.chunkLength` does not fit a
    /// reference frame or the device's largest record needs more fragments than `WireLimits.reference`
    /// accepts.
    package init?(
        device: SimulatedDevice,
        faults: FaultConfiguration = FaultConfiguration(),
        seed: UInt64,
        sleeper: VirtualSleeper,
        bufferLimit: Int = 64,
        logLimit: Int? = nil,
        onCommand: (@Sendable (DeviceCommand) -> Void)? = nil
    ) {
        let limits = WireLimits.reference
        let largest = BLERecord(
            id: BLERecord.ID(bootID: device.bootID, recordID: ReferenceWireFormat.recordID(1)),
            timestamp: Date(timeIntervalSince1970: 0),
            type: RecordType(rawValue: Data([0])),
            payload: Data(count: device.configuration.payloadLength.upperBound)
        )
        let widest = RecordFragment(sequence: 1, index: 0, count: 1, chunk: [UInt8](repeating: 0, count: faults.chunkLength.upperBound))
        guard bufferLimit >= 1, logLimit.map({ $0 >= 1 }) ?? true, faults.chunkLength.lowerBound >= 1, faults.delayNanoseconds.lowerBound >= 0,
              let frame = ReferenceWireFormat.encodeFragment(widest), frame.count <= limits.maxFrameLength,
              let frames = ReferenceWireFormat.recordFrames(for: largest, chunkLength: faults.chunkLength.lowerBound),
              frames.count <= limits.maxFragmentCount else { return nil }

        var random = FaultConfiguration.random(seed, 0)
        let hex = Array(String(format: "%016llX%016llX", random.next(), random.next()))
        let uuid = [0 ..< 8, 8 ..< 12, 12 ..< 16, 16 ..< 20, 20 ..< 32].map { String(hex[$0]) }.joined(separator: "-")
        peripheral = BLEDevice(id: UUID(uuidString: uuid)!, name: "Simulated device")
        self.device = device
        self.faults = faults
        self.seed = seed
        self.sleeper = sleeper
        self.bufferLimit = bufferLimit
        self.logLimit = logLimit
        self.onCommand = onCommand
    }

    package var isConnected: Bool {
        continuation != nil
    }

    // MARK: - BLETransport

    /// Reports the device once and keeps scanning until the consumer stops.
    package nonisolated func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        AsyncThrowingStream { $0.yield(peripheral) }
    }

    package func connect(to device: BLEDevice) async throws -> AsyncThrowingStream<TransportNotification, Error> {
        try Task.checkCancellation()
        guard continuation == nil else { throw TransportError.alreadyConnected }
        connectCount += 1
        var random = FaultConfiguration.random(seed, 4, connectCount)
        guard device.id == peripheral.id, !random.chance(faults.connectFailure) else { throw TransportError.connectionFailed }
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: TransportNotification.self,
            bufferingPolicy: .bufferingOldest(bufferLimit)
        )
        self.continuation = continuation
        dropped = 0
        return stream
    }

    package func send(_ data: Data) async throws {
        let now = await sleeper.now
        guard continuation != nil else { throw TransportError.notConnected }
        guard let command = ReferenceWireFormat.decodeCommand(data) else {
            append(data, to: &rejectedWrites)
            rejectedWriteTotal += 1
            return
        }
        append(command, to: &commands)
        commandTotal += 1
        onCommand?(command)
        commandCount += 1
        var random = FaultConfiguration.random(seed, 3, commandCount)
        guard !random.chance(faults.commandDrop) else {
            append(command, to: &droppedCommands)
            droppedCommandTotal += 1
            return
        }
        deliver(device.handle(command), now: now)
        forgetFreedTransmissions()
    }

    package func disconnect() async {
        continuation?.finish()
        endConnection()
    }

    // MARK: - Device control

    /// Generates `count` records on the device and sends those a RESUME is streaming. Returns them all.
    package func generate(_ count: Int) async -> [BLERecord] {
        let now = await sleeper.now
        var records: [BLERecord] = []
        var live: [SimulatedDevice.Output] = []
        for _ in 0 ..< count {
            let generated = device.generate()
            records.append(generated.record)
            if generated.live {
                live.append(.record(generated.record))
            }
        }
        if continuation != nil {
            deliver(live, now: now)
        }
        return records
    }

    /// Reboots the device, which drops the link.
    package func reboot() {
        device.reboot()
        loseLink()
    }

    /// While blocked the link stays up and commands still reach the device, but every frame the device
    /// sends is lost, as when the phone is out of radio range without the link timing out.
    package func blockFrames(_ blocked: Bool) {
        framesBlocked = blocked
    }

    /// Ends the stream with `.connectionLost`, as an unexpected link loss.
    package func loseLink() {
        continuation?.finish(throwing: TransportError.connectionLost)
        endConnection()
    }

    // MARK: - Delivery

    private func endConnection() {
        continuation = nil
        pump?.cancel()
        pump = nil
        delayed = []
        device.disconnected()
    }

    /// Frames `outputs` and sends them through the faults. Each frame draws every decision in a fixed order,
    /// so one fault never shifts the draws of another.
    private func deliver(_ outputs: [SimulatedDevice.Output], now: UInt64) {
        var batch: [Data] = []
        var reordered: [Data] = []
        let delayedBefore = delayed.count
        defer {
            if delayed.count > delayedBefore {
                pump?.cancel()
                pump = Task { await self.releaseDelayed() }
            }
        }
        for output in outputs {
            var random: SeededRandomNumberGenerator
            var frames: [Data]
            switch output {
            case let .status(status):
                statusCount += 1
                random = FaultConfiguration.random(seed, 1, statusCount)
                frames = ReferenceWireFormat.encodeStatus(status).map { [$0] } ?? []
            case let .record(record):
                let sequence = ReferenceWireFormat.sequence(of: record.id.recordID) ?? 0
                let key = RecordKey(bootID: record.id.bootID, sequence: sequence)
                let transmission = transmissions[key, default: 0] + 1
                transmissions[key] = transmission
                random = FaultConfiguration.random(seed, 2, Self.hash(record.id.bootID.rawValue), UInt64(sequence), transmission)
                frames = ReferenceWireFormat.recordFrames(for: record, chunkLength: random.next(in: faults.chunkLength)) ?? []
                if random.chance(faults.corrupt), var last = frames.popLast() {
                    last[last.endIndex - 1] ^= 0xFF
                    frames.append(last)
                }
            }
            for frame in frames {
                var decisions = random.derive()
                let lost = decisions.chance(faults.disconnect)
                let drop = decisions.chance(faults.drop)
                let duplicate = decisions.chance(faults.duplicate)
                let delay = decisions.chance(faults.delay)
                let delayNanoseconds = UInt64(decisions.next(in: faults.delayNanoseconds))
                let reorder = decisions.chance(faults.reorder)
                if lost {
                    push(batch + reordered)
                    loseLink()
                    return
                }
                guard !drop else { continue }
                let copies = duplicate ? [frame, frame] : [frame]
                if delay {
                    schedule(copies, due: now.addingReportingOverflow(delayNanoseconds).partialValue)
                } else if reorder, reordered.isEmpty {
                    reordered = copies
                } else {
                    batch += copies + reordered
                    reordered = []
                }
            }
        }
        push(batch + reordered)
    }

    private func push(_ frames: [Data]) {
        guard let continuation, !framesBlocked else { return }
        for frame in frames {
            switch continuation.yield(TransportNotification(data: frame, droppedBefore: dropped)) {
            case .enqueued:
                dropped = 0
            case .dropped:
                dropped += 1
            case .terminated:
                break
            @unknown default:
                break
            }
        }
    }

    private func schedule(_ frames: [Data], due: UInt64) {
        for frame in frames {
            delayOrder += 1
            delayed.append(Delayed(due: due, order: delayOrder, data: frame))
        }
    }

    /// Sends delayed frames once virtual time reaches them, in due order and then scheduling order.
    private func releaseDelayed() async {
        while let next = delayed.map(\.due).min() {
            let now = await sleeper.now
            if next > now {
                do {
                    try await sleeper.sleep(nanoseconds: next - now)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let current = await sleeper.now
            guard !Task.isCancelled else { return }
            let due = delayed.filter { $0.due <= current }.sorted { ($0.due, $0.order) < ($1.due, $1.order) }
            delayed.removeAll { $0.due <= current }
            push(due.map(\.data))
        }
    }

    private func append<Element>(_ element: Element, to log: inout [Element]) {
        log.append(element)
        if let logLimit, log.count > logLimit {
            log.removeFirst(log.count - logLimit)
        }
    }

    /// Drops the transmission counts of records the device no longer holds, which it never sends again,
    /// so the counts stay bounded by the device buffer without changing any fault decision.
    private func forgetFreedTransmissions() {
        guard transmissions.count > 2 * device.configuration.bufferCapacity else { return }
        let held = Set(device.heldRecords.map { RecordKey(bootID: $0.id.bootID, sequence: ReferenceWireFormat.sequence(of: $0.id.recordID) ?? 0) })
        transmissions = transmissions.filter { held.contains($0.key) }
    }

    /// FNV-1a, so boot IDs key the fault generators the same way in every process.
    private static func hash(_ bytes: Data) -> UInt64 {
        bytes.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
    }
}
