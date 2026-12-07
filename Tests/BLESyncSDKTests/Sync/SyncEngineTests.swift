//
//  SyncEngineTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class SyncEngineTests: XCTestCase {
    private let garbage = Data([ReferenceWireFormat.version, 0x7F])

    // MARK: - Handshake and resume

    func testStartRequestsEverythingWithoutAnAck() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 2 }
        let events = await h.transport.events
        XCTAssertEqual(events, [.connect, .send(.statusRequest), .send(.resume(after: nil))])
        await waitUntil { await h.engine.state == .syncing }
    }

    func testSameBootAcksThenResumesFromTheDurableCursor() async throws {
        let h = try await Harness(seed: [wireRecord(5)])
        await h.transport.respond(answersStatus(available: 3 ... 9))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 3 }
        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest, .ack(cursor: wireCursor(5)), .resume(after: wireCursor(5))])
    }

    func testNewBootNeverReceivesTheOldBootsCursor() async throws {
        let h = try await Harness(seed: [wireRecord(10, boot: 1)])
        await h.transport.respond(answersStatus(boot: 2, available: 0 ... 5))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 2 }

        await h.transport.push(garbage)
        await waitUntil { await h.transport.sends.count == 3 }
        let cursorBeforeBootRecord = try await h.inner.recover().deviceCursor
        XCTAssertEqual(cursorBeforeBootRecord, wireCursor(10, boot: 1))

        await h.push(wireRecord(0, boot: 2))
        await waitUntil { await h.transport.sends.count == 4 }
        await h.transport.push(garbage)
        await waitUntil { await h.transport.sends.count == 5 }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [
            .statusRequest, .resume(after: nil), .resume(after: nil),
            .ack(cursor: wireCursor(0, boot: 2)), .resume(after: wireCursor(0, boot: 2)),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(10, boot: 1)), .record(wireRecord(0, boot: 2))])
    }

    // MARK: - Persistence before acknowledgement

    func testEveryRecordIsCommittedBeforeItIsAcknowledged() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(2))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .send(.resume(after: nil)),
            .commit, .send(.ack(cursor: wireCursor(1))),
            .commit, .send(.ack(cursor: wireCursor(2))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(2))])
    }

    func testCommitFailureFailsWithoutAcknowledging() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.inner.failNextCommit(with: .io(errno: 5))
        await h.startSyncing()
        await h.push(wireRecord(1))
        await waitUntil { await h.engine.state == .failed(.persistenceFailed) }

        let events = await h.transport.events
        XCTAssertEqual(events, [.connect, .send(.statusRequest), .send(.resume(after: nil)), .disconnect])
        XCTAssertTrue(h.log.events.contains("commit_failed"))
        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [])
    }

    func testRetransmittedRecordIsCommittedOnce() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(1))
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(2))) }

        let commits = await h.transport.events.filter { $0 == .commit }.count
        XCTAssertEqual(commits, 2)
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(2))])
    }

    // MARK: - Resync

    func testResyncIsRequestedOnceUntilProgressAndGivesUpAtTheLimit() async throws {
        let h = try await Harness { $0.maxResyncFaultsWithoutProgress = 2 }
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends == [.statusRequest] }
        await h.transport.push(garbage)
        await h.transport.push(statusFrame(boot: 1))
        await waitUntil { await h.transport.sends.count == 2 }

        await h.transport.push(garbage)
        await h.transport.push(garbage)
        await h.transport.push(garbage)
        await h.push(wireRecord(1))
        await waitUntil { await h.transport.sends.count == 4 }
        await h.transport.push(garbage)
        await waitUntil { await h.transport.sends.count == 5 }
        await h.transport.push(garbage)
        await h.transport.push(garbage)
        let sendsBeforeLimit = await h.transport.sends.count
        XCTAssertEqual(sendsBeforeLimit, 5)
        await h.transport.push(garbage)
        await waitUntil { await h.engine.state == .reconnecting(attempt: 1) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .send(.resume(after: nil)), .send(.resume(after: nil)),
            .commit, .send(.ack(cursor: wireCursor(1))), .send(.resume(after: wireCursor(1))), .disconnect,
        ])
        XCTAssertTrue(h.log.events.contains("resync_not_progressing"))
    }

    func testDroppedNotificationsAreNotDeviceLoss() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(1))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(1))) }
        await h.transport.drop(3)
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(2))) }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [
            .statusRequest, .resume(after: nil), .ack(cursor: wireCursor(1)),
            .resume(after: wireCursor(1)), .ack(cursor: wireCursor(2)),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(2))])
    }

    func testDeviceReportedLossIsCommittedBeforeItIsAcknowledged() async throws {
        let h = try await Harness(seed: [wireRecord(5)])
        await h.transport.respond(answersStatus(available: 9 ... 12))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 3 }
        await h.push(wireRecord(8))
        await h.push(wireRecord(9))
        await waitUntil { await h.transport.sends.count == 4 }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest),
            .commit, .send(.ack(cursor: wireCursor(8))), .send(.resume(after: wireCursor(8))),
            .commit, .send(.ack(cursor: wireCursor(9))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [
            .record(wireRecord(5)),
            .recordsLost(DataLossReport(lastRecordBeforeLoss: nil)),
            .record(wireRecord(9)),
        ])
    }

    func testConsecutiveLossesNameOnlyAReceivedRecord() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(5))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(5))) }

        for (available, through): (ClosedRange<UInt32>, UInt32) in [(9 ... 12, 8), (15 ... 20, 14)] {
            await h.transport.respond(answersStatus(available: available))
            await h.transport.finish(throwing: .connectionLost)
            await waitUntil { await h.sleeper.pending.contains(100) }
            await h.sleeper.wake(nanoseconds: 100)
            await waitUntil { await h.transport.sends.last == .resume(after: wireCursor(through)) }
        }

        let contents = try await h.contents()
        XCTAssertEqual(contents, [
            .record(wireRecord(5)),
            .recordsLost(DataLossReport(lastRecordBeforeLoss: wireRecord(5).id)),
            .recordsLost(DataLossReport(lastRecordBeforeLoss: nil)),
        ])
    }

    func testItemsCommittedHookFollowsEachCommitThatAddsItems() async throws {
        let timelines = Timelines()
        let transport = ScriptedTransport()
        let h = try await Harness(seed: [wireRecord(5)], transport: transport, onItemsCommitted: {
            await timelines.append(await transport.events)
        })
        _ = try await h.inner.commit([.record(wireRecord(6))], deviceCursor: nil)
        await h.transport.respond(answersStatus(available: 6 ... 9))
        await h.startSyncing()
        await h.push(wireRecord(6))
        await h.push(wireRecord(7))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(7))) }

        let events = await h.transport.events
        XCTAssertEqual(events.filter { $0 == .commit }.count, 2)
        let atHook = await timelines.values
        XCTAssertEqual(atHook.count, 1)
        XCTAssertEqual(atHook.first?.last, .commit)
        XCTAssertFalse(atHook.first?.contains(.send(.ack(cursor: wireCursor(7)))) ?? true)
    }

    // MARK: - Reconnect

    func testConnectionLossReconnectsFromTheAdvancedCursor() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(2))) }

        await h.transport.finish(throwing: .connectionLost)
        await waitUntil { await h.sleeper.pending.contains(100) }
        let reconnecting = await h.engine.state
        XCTAssertEqual(reconnecting, .reconnecting(attempt: 1))
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.transport.sends.count == 7 }
        for sequence: UInt32 in 1 ... 3 {
            await h.push(wireRecord(sequence))
        }
        await waitUntil { await h.transport.sends.count == 8 }

        let events = await h.transport.events
        XCTAssertEqual(Array(events.suffix(7)), [
            .disconnect, .connect, .send(.statusRequest),
            .send(.ack(cursor: wireCursor(2))), .send(.resume(after: wireCursor(2))),
            .commit, .send(.ack(cursor: wireCursor(3))),
        ])
        XCTAssertEqual(events.filter { $0 == .commit }.count, 3)
        let state = await h.engine.state
        XCTAssertEqual(state, .syncing)
    }

    func testAttemptsResetAfterAHandshakeAndThenRunOut() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.transport.script([.fail(.connectionFailed)])
        await h.engine.start(device: h.device)
        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.engine.state == .syncing }

        await h.transport.script([.fail(.connectionFailed), .fail(.connectionLost), .fail(.connectionFailed)])
        await h.transport.finish(throwing: .connectionLost)
        await waitUntil { await h.sleeper.pending.contains(100) }
        let afterHandshake = await h.engine.state
        XCTAssertEqual(afterHandshake, .reconnecting(attempt: 1))
        for delay: UInt64 in [100, 200, 400] {
            await waitUntil { await h.sleeper.pending.contains(delay) }
            await h.sleeper.wake(nanoseconds: delay)
        }
        await waitUntil { await h.engine.state == .failed(.reconnectAttemptsExhausted) }

        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [100, 100, 200, 400])
        let connects = await h.transport.events.filter { $0 == .connect }.count
        XCTAssertEqual(connects, 5)
    }

    func testPoweredOffIsRetriedAndReportedWhenAttemptsRunOut() async throws {
        let h = try await Harness { $0.reconnectPolicy = ReconnectPolicy(baseDelayNanoseconds: 100, maxDelayNanoseconds: 100, maxAttempts: 1) }
        await h.transport.script([.fail(.bluetoothUnavailable(.poweredOff)), .fail(.bluetoothUnavailable(.poweredOff))])
        await h.engine.start(device: h.device)
        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.engine.state == .failed(.bluetoothUnavailable(.poweredOff)) }

        let connects = await h.transport.events.filter { $0 == .connect }.count
        XCTAssertEqual(connects, 2)
    }

    func testUnauthorizedAndUnsupportedAreTerminal() async throws {
        for reason: SyncError.BluetoothUnavailableReason in [.unauthorized, .unsupported] {
            let h = try await Harness()
            await h.transport.script([.fail(.bluetoothUnavailable(reason))])
            await h.engine.start(device: h.device)
            await waitUntil { await h.engine.state == .failed(.bluetoothUnavailable(reason)) }

            let events = await h.transport.events
            XCTAssertEqual(events, [.connect, .disconnect])
            let backoff = await h.backoffRequests()
            XCTAssertEqual(backoff, [])
        }
    }

    func testHandshakeTimeoutEndsAHangingConnectAndASilentDevice() async throws {
        let h = try await Harness()
        await h.transport.script([.hang])
        await h.engine.start(device: h.device)
        await waitUntil { await h.sleeper.pending.contains(handshakeTimeout) }
        await h.sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await h.sleeper.pending.contains(100) }
        let first = await h.engine.state
        XCTAssertEqual(first, .reconnecting(attempt: 1))

        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.transport.sends == [.statusRequest] }
        await waitUntil { await h.sleeper.pending.contains(handshakeTimeout) }
        await h.sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await h.engine.state == .reconnecting(attempt: 2) }

        XCTAssertEqual(h.log.events.filter { $0 == "handshake_timeout" }.count, 2)
    }

    func testCommandTooLongFailsWithoutReconnecting() async throws {
        let h = try await Harness()
        await h.transport.failNextSend(with: .commandTooLong)
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .failed(.connectionFailed) }

        let events = await h.transport.events
        XCTAssertEqual(events, [.connect, .send(.statusRequest), .disconnect])
        XCTAssertTrue(h.log.events.contains("command_too_long"))
        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [])

        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.events.filter { $0 == .connect }.count == 2 }
    }

    func testOtherSendFailuresStillReconnect() async throws {
        let h = try await Harness()
        await h.transport.failNextSend(with: .connectionFailed)
        await h.engine.start(device: h.device)
        await waitUntil { await h.sleeper.pending.contains(100) }

        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
        XCTAssertFalse(h.log.events.contains("command_too_long"))
    }

    // MARK: - Backpressure

    func testIntakePausesAfterAcknowledgingTheCommitThatFillsTheBacklog() async throws {
        let h = try await Harness { $0.maxPendingEntries = 2 }
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await h.push(wireRecord(3))
        await waitUntil { await h.engine.state == .paused }

        let events = await h.transport.events
        XCTAssertEqual(Array(events.suffix(3)), [.commit, .send(.ack(cursor: wireCursor(2))), .disconnect])
        XCTAssertEqual(events.filter { $0 == .commit }.count, 2)
        let connected = await h.transport.isConnected
        XCTAssertFalse(connected)
    }

    func testResumeIntakeWaitsForTheBacklogToDrain() async throws {
        let h = try await Harness(seed: [wireRecord(1), wireRecord(2)]) { $0.maxPendingEntries = 2 }
        await h.transport.respond(answersStatus())
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .paused }

        await h.engine.resumeIntake()
        let recoveries = await h.recoveries.value
        XCTAssertEqual(recoveries, 2)
        let stillPaused = await h.engine.state
        XCTAssertEqual(stillPaused, .paused)
        let connects = await h.transport.events.filter { $0 == .connect }.count
        XCTAssertEqual(connects, 0)

        let items = try await h.inner.entries(after: nil, limit: 1)
        try await h.inner.markProcessed(through: items[0].position)
        await h.engine.resumeIntake()
        await waitUntil { await h.engine.state == .syncing }
        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest, .ack(cursor: wireCursor(2)), .resume(after: wireCursor(2))])
    }

    // MARK: - Lifecycle

    func testStopIsIdempotentAndStartWhileRunningIsIgnored() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .syncing }
        await h.engine.start(device: h.device)
        await h.engine.stop()
        await h.engine.stop()
        let stopped = await h.engine.state
        XCTAssertEqual(stopped, .idle)
        let connected = await h.transport.isConnected
        XCTAssertFalse(connected)
        let runs = await h.recoveries.value
        XCTAssertEqual(runs, 1)

        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .syncing }
        let connects = await h.transport.events.filter { $0 == .connect }.count
        XCTAssertEqual(connects, 2)
        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [])
    }

    func testStopEndsAHangingConnectAndABackoff() async throws {
        let h = try await Harness()
        await h.transport.script([.hang])
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.events == [.connect] }
        await h.engine.stop()
        let afterHang = await h.engine.state
        XCTAssertEqual(afterHang, .idle)

        await h.transport.script([.fail(.connectionFailed)])
        await h.engine.start(device: h.device)
        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.engine.stop()
        let afterBackoff = await h.engine.state
        XCTAssertEqual(afterBackoff, .idle)
        await waitUntil { await h.sleeper.pending.isEmpty }
        let connects = await h.transport.events.filter { $0 == .connect }.count
        XCTAssertEqual(connects, 2)
    }

    func testStopDuringACommitSendsNothingFurther() async throws {
        for lossMarker in [false, true] {
            let h = try await Harness(seed: lossMarker ? [wireRecord(5)] : [])
            await h.transport.respond(answersStatus(available: lossMarker ? 9 ... 12 : nil))
            if lossMarker {
                await h.commitGate.close()
                await h.engine.start(device: h.device)
            } else {
                await h.startSyncing()
                await h.commitGate.close()
                await h.push(wireRecord(1))
            }
            await waitUntil { await h.commitGate.isHolding }
            let stopping = Task { await h.engine.stop() }
            await waitUntil { await h.transport.events.last == .disconnect }
            await h.commitGate.open()
            await stopping.value

            let events = await h.transport.events
            let handshake: [ScriptedTransport.Event] = lossMarker ? [] : [.send(.resume(after: nil))]
            XCTAssertEqual(events, [.connect, .send(.statusRequest)] + handshake + [.disconnect, .commit])
            let contents = try await h.contents()
            XCTAssertEqual(contents.count, lossMarker ? 2 : 1)
            let state = await h.engine.state
            XCTAssertEqual(state, .idle)
        }
    }

    func testStateStreamKeepsOnlyTheLatestState() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .syncing }
        var states = h.engine.states.makeAsyncIterator()
        let latest = await states.next()
        XCTAssertEqual(latest, .syncing)
        await h.engine.stop()
        let afterStop = await states.next()
        XCTAssertEqual(afterStop, .idle)
    }

    func testTheSameScriptProducesTheSameTimeline() async throws {
        func run() async throws -> ([ScriptedTransport.Event], [SyncItem.Content]) {
            let h = try await Harness(seed: [wireRecord(3)])
            await h.transport.respond(answersStatus(available: 6 ... 9))
            await h.startSyncing()
            await h.push(wireRecord(6))
            await h.transport.push(garbage)
            await h.push(wireRecord(7))
            await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(7))) }
            await h.transport.finish(throwing: .connectionLost)
            await waitUntil { await h.sleeper.pending.contains(100) }
            await h.transport.respond(answersStatus(boot: 2))
            await h.sleeper.wake(nanoseconds: 100)
            await waitUntil { await h.engine.state == .syncing }
            await h.push(wireRecord(0, boot: 2))
            await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(0, boot: 2))) }
            await h.engine.stop()
            return try await (h.transport.events, h.contents())
        }
        let first = try await run()
        let second = try await run()
        XCTAssertEqual(first.0, second.0)
        XCTAssertEqual(first.1, second.1)
        XCTAssertEqual(first.1.count, 5)
    }
}

// MARK: - Harness

/// Distinct from every backoff delay, so tests can wake the watchdog alone.
private let handshakeTimeout: UInt64 = 999_000_000_000

private struct Harness: Sendable {
    let device = BLEDevice(id: UUID(uuidString: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")!, name: nil)
    let transport: ScriptedTransport
    let inner = InMemoryRecordStore()
    let sleeper = ManualSleeper()
    let log = RecordingLogSink()
    let recoveries = Counter()
    let commitGate = Gate()
    let engine: SyncEngine

    init(
        seed: [BLERecord] = [],
        transport: ScriptedTransport = ScriptedTransport(),
        configure: (inout SyncEngine.Configuration) -> Void = { _ in },
        onItemsCommitted: @escaping @Sendable () async -> Void = {}
    ) async throws {
        self.transport = transport
        _ = try await inner.recover()
        for record in seed {
            _ = try await inner.commit([.record(record)], deviceCursor: ReferenceWireFormat.cursor(for: record))
        }
        var configuration = SyncEngine.Configuration()
        configuration.handshakeTimeoutNanoseconds = handshakeTimeout
        configuration.reconnectPolicy = ReconnectPolicy(baseDelayNanoseconds: 100, maxDelayNanoseconds: 1_000, maxAttempts: 3)
        configure(&configuration)
        let store = RecordingStore(inner: inner, transport: transport, recoveries: recoveries, commitGate: commitGate)
        engine = SyncEngine(transport: transport, store: store, sleeper: sleeper, log: log,
                            configuration: configuration, onItemsCommitted: onItemsCommitted)
    }

    /// Starts the engine and waits until it has answered the first status with a RESUME.
    func startSyncing() async {
        await engine.start(device: device)
        await waitUntil {
            guard case .resume? = await transport.sends.last else { return false }
            return true
        }
    }

    func push(_ record: BLERecord) async {
        for frame in recordFrames(record) {
            await transport.push(frame)
        }
    }

    func contents() async throws -> [SyncItem.Content] {
        try await inner.entries(after: nil, limit: 100).map(\.content)
    }

    /// Sleeps other than the handshake watchdog.
    func backoffRequests() async -> [UInt64] {
        await sleeper.requests.filter { $0 != handshakeTimeout }
    }
}

/// Notes each successful commit on the transport's timeline, after the commit returned.
/// A closed `commitGate` holds commits until it opens.
private struct RecordingStore: RecordStore {
    let inner: InMemoryRecordStore
    let transport: ScriptedTransport
    let recoveries: Counter
    let commitGate: Gate

    func recover() async throws -> StoreState {
        await recoveries.increment()
        return try await inner.recover()
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor: Data?) async throws -> CommitReceipt {
        await commitGate.pass()
        let receipt = try await inner.commit(contents, deviceCursor: deviceCursor)
        await transport.note(.commit)
        return receipt
    }

    func entries(after position: StorePosition?, limit: Int) async throws -> [SyncItem] {
        try await inner.entries(after: position, limit: limit)
    }

    func markProcessed(through position: StorePosition) async throws {
        try await inner.markProcessed(through: position)
    }

    func compact() async throws {
        try await inner.compact()
    }
}

private actor Timelines {
    private(set) var values: [[ScriptedTransport.Event]] = []

    func append(_ timeline: [ScriptedTransport.Event]) {
        values.append(timeline)
    }
}

private actor Counter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor Gate {
    private var closed = false
    private var waiter: CheckedContinuation<Void, Never>?

    var isHolding: Bool { waiter != nil }

    func close() {
        closed = true
    }

    func open() {
        closed = false
        waiter?.resume()
        waiter = nil
    }

    func pass() async {
        guard closed else { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

private func answersStatus(boot: UInt8 = 1, available: ClosedRange<UInt32>? = nil) -> @Sendable (DeviceCommand) -> [Data] {
    let frame = statusFrame(boot: boot, available: available)
    return { $0 == .statusRequest ? [frame] : [] }
}

/// Polls in real time; the engine's own timers are driven by `ManualSleeper`.
private func waitUntil(
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        guard Date() < deadline else {
            XCTFail("condition not met in time", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}
