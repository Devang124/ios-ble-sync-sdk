//
//  ScenarioSweepTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import Foundation
import XCTest
@testable import BLESyncSDK

/// Seeded scenarios under five fault profiles, each checked with `SimulationHarness.violations`. The default
/// suite runs seeds 1-8. `BLESYNC_SIM_SEEDS` sets the seeds: a count `N` for 1-N, or a range `A-B`, so a
/// failure reported for seed S replays with `BLESYNC_SIM_SEEDS=S-S`. `BLESYNC_SIM_SOAK=N` runs the soak
/// test over N records. Both print measurements when set.
final class ScenarioSweepTests: XCTestCase {
    enum Profile: String, CaseIterable {
        case clean
        case lossyLink
        case overwrites
        case lifecycle
        case everything
    }

    enum Step: Equatable, CustomStringConvertible {
        case generate(Int)
        case reboot
        case loseLink
        case crash
        case reinstall
        case backup
        case restore
        case consume
        case compact

        var description: String {
            switch self {
            case let .generate(count): "generate(\(count))"
            case .reboot: "reboot"
            case .loseLink: "loseLink"
            case .crash: "crash"
            case .reinstall: "reinstall"
            case .backup: "backup"
            case .restore: "restore"
            case .consume: "consume"
            case .compact: "compact"
            }
        }
    }

    struct Scenario {
        let seed: UInt64
        let profile: Profile
        var simulation = SimulationConfiguration()
        var faults = FaultConfiguration()
        var maxPendingEntries = 1_000
        var steps: [Step] = []

        init(seed: UInt64, profile: Profile) {
            self.seed = seed
            self.profile = profile
            let index = UInt64(Profile.allCases.firstIndex(of: profile) ?? 0)
            var random = SeededRandomNumberGenerator(seed: seed ^ (index << 56))
            var choices: [Step] = [.generate(0), .generate(0), .generate(0), .consume, .loseLink]
            switch profile {
            case .clean:
                choices.append(.compact)
            case .lossyLink:
                lossy()
            case .overwrites:
                simulation.bufferCapacity = 6
                faults.drop = 0.1
                choices.append(.reboot)
            case .lifecycle:
                faults.disconnect = 0.01
                faults.connectFailure = 0.2
                choices += [.reboot, .crash, .reinstall, .backup, .restore, .compact]
            case .everything:
                lossy()
                faults.commandDrop = 0.05
                faults.disconnect = 0.01
                faults.connectFailure = 0.1
                simulation.bufferCapacity = 8
                maxPendingEntries = 6
                choices += [.reboot, .crash, .reinstall, .backup, .restore, .compact]
            }
            steps = (0 ..< 10).map { _ in
                let step = choices[Int(random.next(below: UInt64(choices.count)))]
                return step == .generate(0) ? .generate(random.next(in: 1 ... 12)) : step
            }
        }

        private mutating func lossy() {
            faults.chunkLength = 16 ... 64
            faults.drop = 0.05
            faults.duplicate = 0.05
            faults.reorder = 0.05
            faults.corrupt = 0.05
            faults.delay = 0.05
        }
    }

    struct Outcome {
        var violations: [String]
        var records: Int
        var virtualNanoseconds: UInt64
    }

    func testSeededScenariosKeepEveryInvariant() async throws {
        let seeds = try Self.seeds()
        let started = Date()
        var records = 0
        var virtual: UInt64 = 0
        for seed in seeds {
            for profile in Profile.allCases {
                let scenario = Scenario(seed: seed, profile: profile)
                let outcome = try await run(scenario)
                records += outcome.records
                virtual += outcome.virtualNanoseconds
                if !outcome.violations.isEmpty {
                    XCTFail("seed \(seed) profile \(profile) steps \(scenario.steps): \(outcome.violations)")
                }
            }
        }
        if ProcessInfo.processInfo.environment["BLESYNC_SIM_SEEDS"] != nil {
            Self.report("sweep", scenarios: seeds.count * Profile.allCases.count, records: records, started: started, virtual: virtual)
        }
    }

    func testTheSameScenarioGivesTheSameOutcome() async throws {
        let scenario = Scenario(seed: 3, profile: .everything)
        let first = try await run(scenario)
        let second = try await run(scenario)
        XCTAssertEqual(first.violations, [])
        XCTAssertEqual(first.records, second.records)
    }

    /// Thousands of records through a lossy link with reboots and link losses, a consumer that keeps up and
    /// compaction after every round. Checks the store, its files and the transport logs stay bounded.
    func testSoakKeepsStorageAndLogsBounded() async throws {
        guard let value = ProcessInfo.processInfo.environment["BLESYNC_SIM_SOAK"] else {
            throw XCTSkip("set BLESYNC_SIM_SOAK to a record count to run the soak test")
        }
        let total = max(Int(value) ?? 0, 1_000)
        var faults = FaultConfiguration()
        faults.chunkLength = 32 ... 128
        faults.drop = 0.02
        faults.duplicate = 0.02
        faults.reorder = 0.02
        faults.corrupt = 0.02
        let maxPending = 500
        let logLimit = 100
        let h = try SimulationHarness(seed: 42, faults: faults, logLimit: logLimit, window: 0.01) { $0.maxPendingEntries = maxPending }
        let started = Date()
        let memoryBefore = Self.peakResidentBytes()
        var largestStore = 0
        await h.start()
        var round = 0
        while h.generated.count < total {
            round += 1
            _ = await h.generate(min(200, total - h.generated.count))
            if round % 7 == 0 {
                await h.transport.reboot()
            } else if round % 5 == 0 {
                await h.transport.loseLink()
            }
            let settled = try await settle(h)
            XCTAssertTrue(settled, "round \(round) did not settle")
            let pending = try await h.pendingCount()
            XCTAssertLessThanOrEqual(pending, maxPending)
            let commands = await h.transport.commands.count
            XCTAssertLessThanOrEqual(commands, logLimit)
            try await h.processAll()
            try await h.compact()
            let size = try h.storeSize()
            largestStore = max(largestStore, size)
            XCTAssertLessThanOrEqual(size, 64 * 1_024, "store after compaction in round \(round)")
        }
        let found = try await h.violations(settled: true)
        XCTAssertEqual(found, [])
        await h.engine.stop()
        let virtual = await h.sleeper.now
        Self.report("soak", scenarios: 1, records: h.generated.count, started: started, virtual: virtual)
        print("soak: largest store after compaction \(largestStore) bytes, peak resident memory \(memoryBefore / 1_048_576) MiB before, \(Self.peakResidentBytes() / 1_048_576) MiB after")
    }

    // MARK: - Running scenarios

    private func run(_ scenario: Scenario) async throws -> Outcome {
        let h = try SimulationHarness(
            seed: scenario.seed,
            simulation: scenario.simulation,
            faults: scenario.faults,
            logLimit: 256,
            window: 0.01
        ) { $0.maxPendingEntries = scenario.maxPendingEntries }
        await h.start()
        var backup: URL?
        for step in scenario.steps {
            switch step {
            case let .generate(count):
                _ = await h.generate(count)
            case .reboot:
                await h.transport.reboot()
            case .loseLink:
                await h.transport.loseLink()
            case .crash:
                try await h.restart()
            case .reinstall:
                try await h.restart(in: h.freshDirectory())
            case .backup:
                await h.engine.stop()
                backup = try h.backup()
                await h.start()
            case .restore:
                if let directory = backup {
                    try await h.restart(in: directory)
                    backup = nil
                }
            case .consume:
                try await h.processAll()
                await h.engine.resumeIntake()
            case .compact:
                try await h.compact()
            }
            _ = await h.drive(maxSteps: 2) { false }
        }
        let settled = try await settle(h)
        var violations = try await h.violations(settled: true)
        if !settled {
            violations.append("did not settle")
        }
        await h.engine.stop()
        let virtual = await h.sleeper.now
        return Outcome(violations: violations, records: h.generated.count, virtualNanoseconds: virtual)
    }

    /// Drives until the device holds nothing unacknowledged and reports no overwrite, processing the store
    /// when intake pauses and starting the engine again if it gave up, as an app would. Gives up once 200
    /// moves of virtual time pass with the device acknowledging nothing new, or after 50 interventions.
    private func settle(_ h: SimulationHarness) async throws -> Bool {
        var held = Int.max
        for _ in 0 ..< 50 {
            let done = await h.drive(maxSteps: 200) {
                let device = await h.transport.device
                let state = await h.engine.state
                if device.heldRecords.isEmpty, device.status.overwrittenThrough == nil { return true }
                if case .failed = state { return true }
                return state == .paused
            }
            let device = await h.transport.device
            if device.heldRecords.isEmpty, device.status.overwrittenThrough == nil { return true }
            if done {
                if await h.engine.state == .paused {
                    try await h.processAll()
                    await h.engine.resumeIntake()
                } else {
                    await h.start()
                }
            } else {
                guard device.heldRecords.count < held else { return false }
            }
            held = device.heldRecords.count
        }
        return false
    }

    // MARK: - Configuration and measurements

    /// `BLESYNC_SIM_SEEDS` as `N` (seeds 1-N) or `A-B`; seeds 1-8 when unset.
    private static func seeds() throws -> ClosedRange<UInt64> {
        guard let value = ProcessInfo.processInfo.environment["BLESYNC_SIM_SEEDS"] else { return 1 ... 8 }
        let bounds = value.split(separator: "-").compactMap { UInt64($0) }
        switch bounds.count {
        case 1 where bounds[0] >= 1:
            return 1 ... bounds[0]
        case 2 where bounds[0] <= bounds[1]:
            return bounds[0] ... bounds[1]
        default:
            throw XCTSkip("BLESYNC_SIM_SEEDS must be N or A-B, not \(value)")
        }
    }

    private static func report(_ name: String, scenarios: Int, records: Int, started: Date, virtual: UInt64) {
        let seconds = Date().timeIntervalSince(started)
        let perThousand = records == 0 ? 0 : seconds * 1_000 / Double(records)
        let virtualPerRecord = records == 0 ? 0 : Double(virtual) / 1e6 / Double(records)
        print(String(
            format: "%@: %d scenarios, %d records, %.2f s real (%.3f s per 1,000 records), %.1f s virtual (%.2f ms per record), peak resident memory %d MiB",
            name, scenarios, records, seconds, perThousand, Double(virtual) / 1e9, virtualPerRecord, peakResidentBytes() / 1_048_576
        ))
    }

    private static func peakResidentBytes() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss)
    }
}
