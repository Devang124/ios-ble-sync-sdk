//
//  main.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK
import BLESyncSimulator
import Foundation

// Runs BLESyncClient against the simulated device, with no Bluetooth hardware, and checks what an app
// would see. Usage: swift run BLESyncDemo [--seed N]. Exits with 1 if any check fails.

/// Reads `items` as an app would, marking each item processed once it has it.
actor Consumer {
    private(set) var received: [SyncItem.Content] = []
    private var task: Task<Void, Never>?

    func start(_ items: SyncItems) {
        task = Task {
            do {
                for try await item in items {
                    received.append(item.content)
                    try await items.markProcessed(through: item)
                }
            } catch {}
        }
    }

    func stop() {
        task?.cancel()
    }
}

/// Holds each ACK until the consumer has received, from the store, the item the ACK names: the record at
/// the ACK's position, or a loss marker for an overwrite the device still reports there. An ACK that
/// arrives first would have told the device to free something not yet persisted.
actor AckCheck {
    private let consumer: Consumer
    private let device: SimulatedTransport
    private var accepted: [WirePosition] = []
    private var markersUsed = 0
    private(set) var checked = 0
    private(set) var markerAcks = 0
    private(set) var early: [String] = []

    init(consumer: Consumer, device: SimulatedTransport) {
        self.consumer = consumer
        self.device = device
    }

    func check(_ position: WirePosition) async {
        checked += 1
        guard !accepted.contains(position) else { return }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await isPersisted(position) {
                accepted.append(position)
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        early.append("ACK of sequence \(position.sequence) before its item reached the consumer")
    }

    private func isPersisted(_ position: WirePosition) async -> Bool {
        let received = await consumer.received
        let hasRecord = received.contains {
            guard case let .record(record) = $0 else { return false }
            return record.id.bootID == position.bootID && ReferenceWireFormat.sequence(of: record.id.recordID) == position.sequence
        }
        if hasRecord { return true }
        let markers = received.filter { if case .recordsLost = $0 { return true } else { return false } }.count
        let overwritten = await device.device.overwrittenThrough(for: position.bootID) ?? 0
        guard markers > markersUsed, overwritten >= position.sequence else { return false }
        markersUsed += 1
        markerAcks += 1
        return true
    }
}

/// The simulated link with every ACK passed through `AckCheck` first.
struct CheckedTransport: BLETransport {
    let link: SimulatedTransport
    let check: AckCheck

    func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        link.discoverDevices()
    }

    func connect(to device: BLEDevice) async throws -> AsyncThrowingStream<TransportNotification, Error> {
        try await link.connect(to: device)
    }

    func send(_ data: Data) async throws {
        if case let .ack(cursor)? = ReferenceWireFormat.decodeCommand(data), let position = ReferenceWireFormat.position(fromCursor: cursor) {
            await check.check(position)
        }
        try await link.send(data)
    }

    func disconnect() async {
        await link.disconnect()
    }
}

/// One scenario's client, device and consumer on a fresh storage directory.
final class Run: Sendable {
    let sleeper = VirtualSleeper()
    let link: SimulatedTransport
    let client: BLESyncClient
    let consumer = Consumer()
    let check: AckCheck
    let states: Task<[SyncState], Never>

    init(seed: UInt64, simulation: SimulationConfiguration, faults: FaultConfiguration, directory: URL) throws {
        guard let device = SimulatedDevice(configuration: simulation, seed: seed),
              let link = SimulatedTransport(device: device, faults: faults, seed: seed, sleeper: sleeper) else {
            throw DemoError("invalid simulation configuration")
        }
        self.link = link
        check = AckCheck(consumer: consumer, device: link)
        let configuration = SyncConfiguration(
            serviceUUID: UUID(),
            notifyCharacteristicUUID: UUID(),
            writeCharacteristicUUID: UUID(),
            storageDirectory: directory
        )
        let client = try BLESyncClient(configuration: configuration, transport: CheckedTransport(link: link, check: check), sleeper: sleeper)
        self.client = client
        states = Task {
            var seen: [SyncState] = []
            for await state in await client.states where state != seen.last {
                seen.append(state)
                if state == .idle, seen.count > 1 { break }
            }
            return seen
        }
    }

    func start() async throws {
        await consumer.start(client.items)
        try await client.start(device: link.peripheral)
    }

    /// Lets the client work, moving virtual time to the next deadline whenever `condition` does not hold
    /// within 20 ms of real time.
    func drive(_ what: String, until condition: @Sendable () async -> Bool) async throws {
        for _ in 0 ... 2_000 {
            let deadline = Date().addingTimeInterval(0.02)
            while Date() < deadline {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            if let next = await sleeper.nextDeadline {
                await sleeper.advance(to: next)
            }
        }
        throw DemoError("timed out waiting for \(what)")
    }

    /// Drives until the consumer holds `count` items and the device has nothing left unacknowledged.
    func syncAll(_ count: Int) async throws {
        try await drive("\(count) items") {
            let received = await self.consumer.received.count
            let device = await self.link.device
            return received >= count && device.heldRecords.isEmpty && device.status.overwrittenThrough == nil
        }
    }

    func stop() async -> [SyncState] {
        await client.stop()
        await consumer.stop()
        return await states.value
    }
}

struct DemoError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

struct Outcome {
    let name: String
    var checks: [(String, Bool)] = []
    var generated = 0
    var delivered = 0
    var lossReports = 0
    var acks = 0
    var resumes = 0
    var statusRequests = 0
    var virtualSeconds = 0.0

    var passed: Bool { !checks.isEmpty && checks.allSatisfy(\.1) }
}

/// Names boots by order of appearance and prints items as ranges, such as "boot 1 #4-8".
struct Narrator {
    var boots: [BootID] = []

    mutating func describe(_ contents: some Collection<SyncItem.Content>) -> String {
        var parts: [String] = []
        var range: (boot: Int, first: UInt32, last: UInt32)?
        func close() {
            if let range {
                parts.append(range.first == range.last ? "boot \(range.boot) #\(range.first)" : "boot \(range.boot) #\(range.first)-\(range.last)")
            }
            range = nil
        }
        for content in contents {
            switch content {
            case .recordsLost:
                close()
                parts.append("LOSS REPORT")
            case let .record(record):
                if !boots.contains(record.id.bootID) { boots.append(record.id.bootID) }
                let boot = (boots.firstIndex(of: record.id.bootID) ?? 0) + 1
                let sequence = ReferenceWireFormat.sequence(of: record.id.recordID) ?? 0
                if let current = range, current.boot == boot, current.last + 1 == sequence {
                    range = (boot, current.first, sequence)
                } else {
                    close()
                    range = (boot, sequence, sequence)
                }
            }
        }
        close()
        return parts.isEmpty ? "nothing" : parts.joined(separator: ", ")
    }
}

/// Runs `body` on a temporary storage directory that is removed whether the scenario passes, fails or throws.
func scenario(_ name: String, seed: UInt64, simulation: SimulationConfiguration = SimulationConfiguration(),
              faults: FaultConfiguration = FaultConfiguration(),
              _ body: (Run, inout Outcome, inout Narrator) async throws -> Void) async -> Outcome {
    print("\n== \(name)")
    var outcome = Outcome(name: name)
    var narrator = Narrator()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BLESyncDemo-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    do {
        let run = try Run(seed: seed, simulation: simulation, faults: faults, directory: directory)
        do {
            try await body(run, &outcome, &narrator)
        } catch {
            outcome.checks.append(("\(error)", false))
        }
        let states = await run.stop()
        let received = await run.consumer.received
        let commands = await run.link.commands
        outcome.delivered = received.filter { if case .record = $0 { return true } else { return false } }.count
        outcome.lossReports = received.count - outcome.delivered
        outcome.acks = commands.filter { if case .ack = $0 { return true } else { return false } }.count
        outcome.resumes = commands.filter { if case .resume = $0 { return true } else { return false } }.count
        outcome.statusRequests = commands.filter { $0 == .statusRequest }.count
        outcome.virtualSeconds = Double(await run.sleeper.now) / 1e9
        let early = await run.check.early
        let checked = await run.check.checked
        outcome.checks.append(("each of the \(checked) ACKs the client wrote was sent only after its item reached the consumer", early.isEmpty && checked > 0))
        let reconnects = states.filter { if case .reconnecting = $0 { return true } else { return false } }.count
        let path = states.filter { if case .reconnecting = $0 { return false } else { return true } }
            .reduce(into: [SyncState]()) { if $0.last != $1 { $0.append($1) } }
        print("   states: " + path.map { "\($0)" }.joined(separator: " -> ") + (reconnects > 0 ? ", with \(reconnects) reconnects" : ""))
        print("   consumer received: " + narrator.describe(received))
    } catch {
        outcome.checks.append(("\(error)", false))
    }
    for (check, passed) in outcome.checks {
        print("   \(passed ? "PASS" : "FAIL")  \(check)")
    }
    return outcome
}

func records(_ contents: [SyncItem.Content]) -> [BLERecord] {
    contents.compactMap { if case let .record(record) = $0 { return record } else { return nil } }
}

// MARK: - Scenarios

var seed: UInt64 = 1
if let index = CommandLine.arguments.firstIndex(of: "--seed") {
    guard index + 1 < CommandLine.arguments.count, let value = UInt64(CommandLine.arguments[index + 1]) else {
        print("usage: BLESyncDemo [--seed N]")
        exit(2)
    }
    seed = value
}
print("BLESyncDemo: BLESyncClient against a simulated device, seed \(seed), virtual time")

var outcomes: [Outcome] = []

outcomes.append(await scenario("1. Normal sync", seed: seed) { run, outcome, narrator in
    let stored = await run.link.generate(10)
    print("   device stored 10 records; the app starts the client")
    try await run.start()
    try await run.syncAll(10)
    let live = await run.link.generate(5)
    print("   device generated 5 more while connected; they stream live")
    try await run.syncAll(15)
    let received = await run.consumer.received
    outcome.generated = stored.count + live.count
    outcome.checks.append(("15 records delivered once, in generation order", received == (stored + live).map(SyncItem.Content.record)))
})

var lossy = FaultConfiguration()
lossy.chunkLength = 16 ... 32
lossy.drop = 0.05
lossy.duplicate = 0.05
lossy.reorder = 0.05
lossy.corrupt = 0.05
lossy.delay = 0.05

outcomes.append(await scenario("2. Recovery: lossy link, link loss and reboot", seed: seed, faults: lossy) { run, outcome, narrator in
    var generated = await run.link.generate(20)
    print("   link fragments records into 16-32 byte chunks and drops, duplicates, reorders, corrupts and delays 5% of frames each")
    try await run.start()
    try await run.drive("6 items") { await run.consumer.received.count >= 6 }
    await run.link.loseLink()
    generated += await run.link.generate(5)
    print("   link lost after \(await run.consumer.received.count) items; 5 more records generated")
    try await run.drive("12 items") { await run.consumer.received.count >= 12 }
    await run.link.reboot()
    generated += await run.link.generate(10)
    print("   device rebooted after \(await run.consumer.received.count) items; 10 records generated in the new boot")
    try await run.syncAll(generated.count)
    let received = await run.consumer.received
    let overwritten = await run.link.device.overwrittenRecords
    outcome.generated = generated.count
    outcome.checks.append(("all \(generated.count) records delivered once, in generation order", received == generated.map(SyncItem.Content.record)))
    outcome.checks.append(("no loss reported and none occurred", overwritten.isEmpty && records(received).count == received.count))
})

var small = SimulationConfiguration()
small.bufferCapacity = 5

outcomes.append(await scenario("3. Data loss: buffer overwrites unsynced records", seed: seed, simulation: small) { run, outcome, narrator in
    let generated = await run.link.generate(8)
    let overwritten = await run.link.device.overwrittenRecords
    print("   device holds 5 records and generated 8 before the phone connected: \(narrator.describe(generated.prefix(3).map(SyncItem.Content.record))) overwritten")
    try await run.start()
    try await run.syncAll(6)
    let received = await run.consumer.received
    let markerAcks = await run.check.markerAcks
    let lossFirst = received.first.map { if case .recordsLost = $0 { return true } else { return false } } ?? false
    outcome.generated = generated.count
    outcome.checks.append(("the device overwrote exactly records 1-3", overwritten == generated.prefix(3).map(\.id)))
    outcome.checks.append(("one loss report first, then records 4-8 once, in order",
                           lossFirst && received.count == 6 && records(received) == Array(generated[3...])))
    outcome.checks.append(("the loss report was persisted before the ACK that cleared the overwrite", markerAcks == 1))
    let status = await run.link.device.status
    outcome.checks.append(("the device no longer reports the overwrite", status.overwrittenThrough == nil))
})

// MARK: - Summary

print("\n== Summary")
print("scenario                                              generated delivered loss  ACK RESUME status virtual")
for outcome in outcomes {
    let name = outcome.name.padding(toLength: 52, withPad: " ", startingAt: 0)
    print(String(format: "%@ %9d %9d %4d %4d %6d %6d %6.1fs %@", name, outcome.generated, outcome.delivered, outcome.lossReports,
                 outcome.acks, outcome.resumes, outcome.statusRequests, outcome.virtualSeconds, outcome.passed ? "PASS" : "FAIL"))
}
let passed = outcomes.allSatisfy(\.passed)
print(passed ? "\nAll checks passed." : "\nSome checks failed.")
exit(passed ? 0 : 1)
