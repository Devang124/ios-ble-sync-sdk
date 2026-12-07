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
        await h.transport.respond(answersStatus(boot: 2, available: 1 ... 5))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 2 }

        await h.transport.push(garbage)
        await waitUntil { await h.transport.sends.count == 3 }
        let cursorBeforeBootRecord = try await h.inner.recover().deviceCursor
        XCTAssertEqual(cursorBeforeBootRecord, wireCursor(10, boot: 1))

        await h.push(wireRecord(1, boot: 2))
        await waitUntil { await h.transport.sends.count == 4 }
        await h.transport.push(garbage)
        await waitUntil { await h.transport.sends.count == 5 }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [
            .statusRequest, .resume(after: nil), .resume(after: nil),
            .ack(cursor: wireCursor(1, boot: 2)), .resume(after: wireCursor(1, boot: 2)),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(10, boot: 1)), .record(wireRecord(1, boot: 2))])
    }

    // MARK: - Persistence before acknowledgement

    func testEveryRecordIsCommittedBeforeItIsAcknowledged() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 1 ... 2))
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
        await h.transport.respond(answersStatus(available: 1 ... 1))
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
        await h.transport.respond(answersStatus(available: 1 ... 2))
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
        await h.transport.push(statusFrame(boot: 1, available: 1 ... 1))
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
        await h.transport.respond(answersStatus(available: 1 ... 2))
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
        await h.transport.respond(answersStatus(available: 9 ... 12, overwrittenThrough: 8))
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
        await h.transport.respond(answersStatus(available: 5 ... 5, overwrittenThrough: 4))
        await h.startSyncing()
        await h.push(wireRecord(5))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(5))) }

        for (available, through): (ClosedRange<UInt32>, UInt32) in [(9 ... 12, 8), (15 ... 20, 14)] {
            await h.transport.respond(answersStatus(available: available, overwrittenThrough: through))
            await h.transport.finish(throwing: .connectionLost)
            await waitUntil { await h.sleeper.pending.contains(100) }
            await h.sleeper.wake(nanoseconds: 100)
            await waitUntil { await h.transport.sends.last == .resume(after: wireCursor(through)) }
        }

        let contents = try await h.contents()
        XCTAssertEqual(contents, [
            .recordsLost(DataLossReport(lastRecordBeforeLoss: nil)),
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
        await h.transport.respond(answersStatus(available: 1 ... 3))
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

    /// The first status is covered by the handshake watchdog, not the progress timer, which starts with it.
    func testADroppedFirstStatusEndsTheSessionAndNoTimerRemains() async throws {
        let h = try await Harness { $0.reconnectPolicy = ReconnectPolicy(baseDelayNanoseconds: 100, maxDelayNanoseconds: 100, maxAttempts: 1) }
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends == [.statusRequest] }
        await waitUntil { await h.sleeper.pending == [handshakeTimeout] }
        await h.sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await h.sleeper.pending == [100] }
        let retrying = await h.engine.state
        XCTAssertEqual(retrying, .reconnecting(attempt: 1))

        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.transport.sends == [.statusRequest, .statusRequest] }
        await waitUntil { await h.sleeper.pending == [handshakeTimeout] }
        await h.sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await h.engine.state == .failed(.reconnectAttemptsExhausted) }
        await waitUntil { await h.sleeper.pending.isEmpty }
        XCTAssertEqual(h.log.events.filter { $0 == "handshake_timeout" }.count, 2)
        let requests = await h.sleeper.requests
        XCTAssertFalse(requests.contains(pollInterval))

        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 3 }
        await h.engine.stop()
        await waitUntil { await h.sleeper.pending.isEmpty }
        let stopped = await h.engine.state
        XCTAssertEqual(stopped, .idle)
    }

    /// Only a status that decodes completes the handshake; malformed ones leave the watchdog running.
    func testMalformedStatusesDoNotCompleteTheHandshake() async throws {
        let h = try await Harness()
        let malformed: [Data] = [
            Data([1, 0x02, 2, 1, 0xB0, 3, 9, 0, 0, 0]),
            Data([1, 0x02, 2, 1, 0xB0, 2, 0, 0, 0, 0]),
            Data([1, 0x02, 2, 1, 0xB0, 2, 9, 0, 0]),
            Data([1, 0x02, 2, 1, 0xB0, 1, 0, 0, 0, 0, 5, 0, 0, 0]),
        ]
        await h.transport.respond { $0 == .statusRequest ? malformed : [] }
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends == [.statusRequest] }
        try await Task.sleep(nanoseconds: 50_000_000)
        let pending = await h.sleeper.pending
        XCTAssertEqual(pending, [handshakeTimeout])
        let connecting = await h.engine.state
        XCTAssertEqual(connecting, .connecting)

        await h.sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await h.engine.state == .reconnecting(attempt: 1) }
        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest])
        XCTAssertEqual(h.log.events.filter { $0 == "handshake_timeout" }.count, 1)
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
        await h.transport.respond(answersStatus(available: 1 ... 3))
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

    // MARK: - Progress polling

    func testADroppedFinalFragmentOrRecordIsRecoveredByPolling() async throws {
        for partial in [true, false] {
            let h = try await Harness()
            await h.transport.respond(answersStatus(available: 1 ... 2))
            await h.startSyncing()
            await h.push(wireRecord(1))
            await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(1))) }
            if partial {
                for frame in recordFrames(wireRecord(2)).dropLast() {
                    await h.transport.push(frame)
                }
            }

            await h.firePoll { await h.transport.sends.count == 6 }
            await h.push(wireRecord(2))
            await waitUntil { await h.transport.sends.count == 7 }

            let sends = await h.transport.sends
            XCTAssertEqual(sends, [
                .statusRequest, .resume(after: nil), .ack(cursor: wireCursor(1)),
                .statusRequest, .ack(cursor: wireCursor(1)), .resume(after: wireCursor(1)), .ack(cursor: wireCursor(2)),
            ], "partial: \(partial)")
            let contents = try await h.contents()
            XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(2))], "partial: \(partial)")
        }
    }

    func testAnIdleDevicePollsWithoutReconnecting() async throws {
        for seeded in [false, true] {
            let h = try await Harness(seed: seeded ? [wireRecord(5)] : [])
            await h.transport.respond(answersStatus(available: seeded ? 1 ... 5 : nil))
            await h.startSyncing()
            let perPoll = seeded ? 3 : 2
            for poll in 1 ... 6 {
                await h.firePoll { await h.transport.sends.count == perPoll * (poll + 1) }
            }

            let events = await h.transport.events
            XCTAssertFalse(events.contains(.disconnect), "seeded: \(seeded)")
            XCTAssertEqual(events.filter { $0 == .connect }.count, 1, "seeded: \(seeded)")
            XCTAssertEqual(events.filter { $0 == .send(.statusRequest) }.count, 7, "seeded: \(seeded)")
            let state = await h.engine.state
            XCTAssertEqual(state, .syncing, "seeded: \(seeded)")
        }
    }

    func testPendingDataWithoutProgressEventuallyReconnects() async throws {
        let h = try await Harness { $0.maxUnproductivePolls = 2 }
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.startSyncing()
        await h.firePoll { await h.transport.sends.count == 4 }
        await h.firePoll { await h.transport.sends.count == 6 }
        let beforeLimit = await h.transport.events.contains(.disconnect)
        XCTAssertFalse(beforeLimit)

        await h.firePoll { await h.sleeper.pending.contains(100) }
        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest, .resume(after: nil), .statusRequest, .resume(after: nil),
                               .statusRequest, .resume(after: nil)])
        XCTAssertTrue(h.log.events.contains("sync_not_progressing"))
        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
    }

    func testEachUnansweredPollCountsAndExpires() async throws {
        let h = try await Harness { $0.maxUnproductivePolls = 2 }
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.startSyncing()
        await h.transport.respond { _ in [] }
        await h.firePoll { await h.transport.sends.count == 3 }
        await h.firePoll { await h.transport.sends.count == 4 }
        await h.firePoll { await h.sleeper.pending.contains(100) }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest, .resume(after: nil), .statusRequest, .statusRequest])
        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
    }

    func testACommitResetsTheUnproductivePolls() async throws {
        let h = try await Harness { $0.maxUnproductivePolls = 2 }
        await h.transport.respond(answersStatus(available: 1 ... 5))
        await h.startSyncing()
        await h.firePoll { await h.transport.sends.count == 4 }
        await h.firePoll { await h.transport.sends.count == 6 }
        await h.push(wireRecord(1))
        await waitUntil { await h.transport.sends.count == 7 }

        await h.firePoll { await h.transport.sends.count == 10 }
        await h.firePoll { await h.transport.sends.count == 13 }
        let afterCommit = await h.transport.events.contains(.disconnect)
        XCTAssertFalse(afterCommit)
        await h.firePoll { await h.sleeper.pending.contains(100) }
        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
    }

    /// Sessions ended by the poll limit count as failed attempts unless they committed something.
    func testSessionsWithoutProgressExhaustTheReconnectPolicy() async throws {
        let h = try await Harness { $0.maxUnproductivePolls = 1 }
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.engine.start(device: h.device)
        for (session, delay): (Int, UInt64?) in [(1, 100), (2, 200), (3, 100), (4, 200), (5, 400), (6, nil)] {
            await waitUntil {
                let connects = await h.transport.events.filter { $0 == .connect }.count
                let state = await h.engine.state
                return connects == session && state == .syncing
            }
            if session == 3 {
                await h.push(wireRecord(1))
                await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(1))) }
            }
            let requests = await h.transport.sends.filter { $0 == .statusRequest }.count
            await h.firePoll { await h.transport.sends.filter { $0 == .statusRequest }.count == requests + 1 }
            guard let delay else {
                await h.firePoll { await h.engine.state == .failed(.reconnectAttemptsExhausted) }
                break
            }
            await h.firePoll { await h.sleeper.pending.contains(delay) }
            await h.sleeper.wake(nanoseconds: delay)
        }

        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [100, 200, 100, 200, 400])
        let pending = await h.sleeper.pending
        XCTAssertEqual(pending, [])
    }

    func testAFailedPollEndsTheSession() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.startSyncing()
        await h.transport.failNextSend(with: .connectionFailed)
        await h.firePoll { await h.sleeper.pending.contains(100) }

        let events = await h.transport.events
        XCTAssertEqual(Array(events.suffix(3)), [.send(.statusRequest), .disconnect, .disconnect])
        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
    }

    /// A session after one ended by the poll limit is judged on its own: a handshake resets the attempts.
    func testOnlyASessionEndedWithoutProgressKeepsTheAttemptCount() async throws {
        let h = try await Harness { $0.maxUnproductivePolls = 1 }
        await h.transport.respond(answersStatus(available: 1 ... 3))
        await h.startSyncing()
        await h.firePoll { await h.transport.sends.count == 4 }
        await h.firePoll { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.engine.state == .syncing }

        await h.transport.finish(throwing: .connectionLost)
        await waitUntil { await h.engine.state != .syncing }
        await waitUntil { await !h.sleeper.pending.filter { $0 != pollInterval }.isEmpty }
        let state = await h.engine.state
        XCTAssertEqual(state, .reconnecting(attempt: 1))
        let backoff = await h.backoffRequests()
        XCTAssertEqual(backoff, [100, 100])
    }

    func testRecordsWithoutABaselineRequestOneStatus() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus())
        await h.startSyncing()
        await h.transport.respond { _ in [] }
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.count == 3 }
        await h.firePoll { await h.transport.sends.count == 4 }

        await h.transport.respond(answersStatus(available: 1 ... 2))
        await h.firePoll { await h.transport.sends.count == 6 }
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.transport.sends.count == 8 }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [
            .statusRequest, .resume(after: nil), .statusRequest, .statusRequest, .statusRequest, .resume(after: nil),
            .ack(cursor: wireCursor(1)), .ack(cursor: wireCursor(2)),
        ])
        XCTAssertFalse(h.log.events.contains("resync_requested"))
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(2))])
    }

    /// Timers whose sleeps ignore cancellation still fire; only the latest arming may send.
    func testAStaleProgressTimerSendsNothing() async throws {
        let h = try await Harness(uncancellableSleeps: true)
        await h.transport.respond(answersStatus(available: 1 ... 9))
        await h.startSyncing()
        for sequence: UInt32 in 1 ... 3 {
            await h.push(wireRecord(sequence))
        }
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(3))) }
        await waitUntil { await h.sleeper.pending.filter { $0 == pollInterval }.count == 4 }
        await h.sleeper.wake(nanoseconds: pollInterval)
        await waitUntil { await h.transport.sends.count == 8 }

        await h.engine.stop()
        await h.sleeper.wake(nanoseconds: pollInterval)
        try await Task.sleep(nanoseconds: 50_000_000)
        let sends = await h.transport.sends
        XCTAssertEqual(sends.filter { $0 == .statusRequest }.count, 2)
        XCTAssertEqual(sends.count, 8)
    }

    func testNoTimerOutlivesASession() async throws {
        let stopped = try await Harness()
        await stopped.transport.respond(answersStatus(available: 1 ... 3))
        await stopped.startSyncing()
        await waitUntil { await stopped.sleeper.pending.contains(pollInterval) }
        await stopped.engine.stop()
        await waitUntil { await stopped.sleeper.pending.isEmpty }

        let paused = try await Harness { $0.maxPendingEntries = 1 }
        await paused.transport.respond(answersStatus(available: 1 ... 3))
        await paused.startSyncing()
        await paused.push(wireRecord(1))
        await waitUntil { await paused.engine.state == .paused }
        await waitUntil { await paused.sleeper.pending.isEmpty }

        let failed = try await Harness()
        await failed.transport.respond(answersStatus(available: 1 ... 3))
        await failed.inner.failNextCommit(with: .io(errno: 5))
        await failed.startSyncing()
        await failed.push(wireRecord(1))
        await waitUntil { await failed.engine.state == .failed(.persistenceFailed) }
        await waitUntil { await failed.sleeper.pending.isEmpty }

        let retrying = try await Harness()
        await retrying.transport.respond(answersStatus(available: 1 ... 3))
        await retrying.startSyncing()
        await retrying.transport.finish(throwing: .connectionLost)
        await waitUntil { await retrying.sleeper.pending == [100] }
    }

    // MARK: - Tombstones and device-reported overwrites

    func testATombstoneMarkerIsCommittedBeforeItsAck() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(overwrittenThrough: 4))
        await h.engine.start(device: h.device)
        await waitUntil { await h.transport.sends.count == 3 }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .commit, .send(.ack(cursor: wireCursor(4))), .send(.resume(after: wireCursor(4))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.recordsLost(DataLossReport(lastRecordBeforeLoss: nil))])
    }

    func testAFailedMarkerCommitSendsNoAck() async throws {
        for status in [answersStatus(overwrittenThrough: 4), answersStatus(available: 5 ... 9, overwrittenThrough: 4)] {
            let h = try await Harness()
            await h.transport.respond(status)
            await h.inner.failNextCommit(with: .io(errno: 5))
            await h.engine.start(device: h.device)
            await waitUntil { await h.engine.state == .failed(.persistenceFailed) }

            let events = await h.transport.events
            XCTAssertEqual(events, [.connect, .send(.statusRequest), .disconnect])
            let contents = try await h.contents()
            XCTAssertEqual(contents, [])
        }
    }

    /// The device keeps reporting the loss until it gets the ACK, so the relaunched engine must find the
    /// committed marker's cursor and only acknowledge it.
    func testACrashBetweenMarkerCommitAndAckWritesNoSecondMarker() async throws {
        for (status, through) in [(answersStatus(overwrittenThrough: 4), UInt32(4)), (answersStatus(available: 5 ... 9, overwrittenThrough: 4), 4)] {
            let h = try await Harness()
            await h.transport.respond(status)
            await h.commitGate.close()
            await h.engine.start(device: h.device)
            await waitUntil { await h.commitGate.isHolding }
            let stopping = Task { await h.engine.stop() }
            await waitUntil { await h.transport.events.last == .disconnect }
            await h.commitGate.open()
            await stopping.value
            let committed = await h.transport.events
            XCTAssertFalse(committed.contains(.send(.ack(cursor: wireCursor(through)))))

            await h.engine.start(device: h.device)
            await waitUntil { await h.transport.sends.count == 4 }
            let sends = await h.transport.sends
            XCTAssertEqual(Array(sends.suffix(3)), [
                .statusRequest, .ack(cursor: wireCursor(through)), .resume(after: wireCursor(through)),
            ])
            let events = await h.transport.events
            XCTAssertEqual(events.filter { $0 == .commit }.count, 1)
            let contents = try await h.contents()
            XCTAssertEqual(contents, [.recordsLost(DataLossReport(lastRecordBeforeLoss: nil))])
        }
    }

    func testDeviceReportedOverwriteOnTheFirstSync() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 5 ... 9, overwrittenThrough: 4))
        await h.startSyncing()
        await h.push(wireRecord(5))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(5))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .commit, .send(.ack(cursor: wireCursor(4))), .send(.resume(after: wireCursor(4))),
            .commit, .send(.ack(cursor: wireCursor(5))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.recordsLost(DataLossReport(lastRecordBeforeLoss: nil)), .record(wireRecord(5))])
    }

    /// After a reinstall the store is empty while the device freed records 1-10 the earlier install
    /// acknowledged: nothing is reported lost, nothing is acknowledged before a commit, and record 11 is
    /// taken without a gap or RESUME.
    func testFirstSyncAfterAReinstallReportsNoLoss() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 11 ... 12))
        await h.startSyncing()
        await h.push(wireRecord(11))
        await h.push(wireRecord(12))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(12))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .send(.resume(after: nil)),
            .commit, .send(.ack(cursor: wireCursor(11))), .commit, .send(.ack(cursor: wireCursor(12))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(11)), .record(wireRecord(12))])
    }

    /// Records 7-10 were acknowledged after 6 was overwritten, so the marker covers through 10.
    func testFirstSyncAfterAReinstallReportsADeviceReportedOverwrite() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 11 ... 12, overwrittenThrough: 6))
        await h.startSyncing()
        await h.push(wireRecord(11))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(11))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .commit, .send(.ack(cursor: wireCursor(10))), .send(.resume(after: wireCursor(10))),
            .commit, .send(.ack(cursor: wireCursor(11))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.recordsLost(DataLossReport(lastRecordBeforeLoss: nil)), .record(wireRecord(11))])
    }

    /// A store restored from a backup holds cursor 5 while the device already freed through 10.
    func testAStaleCursorAfterABackupRestoreReportsNoLossAndDoesNotLoop() async throws {
        let h = try await Harness(seed: [wireRecord(5)])
        await h.transport.respond(answersStatus(available: 11 ... 12))
        await h.startSyncing()
        await h.push(wireRecord(11))
        await h.push(wireRecord(12))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(12))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .send(.ack(cursor: wireCursor(5))), .send(.resume(after: wireCursor(5))),
            .commit, .send(.ack(cursor: wireCursor(11))), .commit, .send(.ack(cursor: wireCursor(12))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(5)), .record(wireRecord(11)), .record(wireRecord(12))])
    }

    func testAStaleCursorWithADeviceReportedOverwriteReportsTheLoss() async throws {
        let h = try await Harness(seed: [wireRecord(5)])
        await h.transport.respond(answersStatus(available: 11 ... 12, overwrittenThrough: 8))
        await h.startSyncing()
        await h.push(wireRecord(11))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(11))) }

        let events = await h.transport.events
        XCTAssertEqual(events, [
            .connect, .send(.statusRequest), .commit, .send(.ack(cursor: wireCursor(10))), .send(.resume(after: wireCursor(10))),
            .commit, .send(.ack(cursor: wireCursor(11))),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [
            .record(wireRecord(5)), .recordsLost(DataLossReport(lastRecordBeforeLoss: nil)), .record(wireRecord(11)),
        ])
    }

    func testARebootWithoutAnOverwriteReportsNoLoss() async throws {
        let h = try await Harness(seed: [wireRecord(1)])
        await h.transport.respond(answersStatus(boot: 2, available: 3 ... 5))
        await h.startSyncing()
        await h.push(wireRecord(3, boot: 2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(3, boot: 2))) }

        let sends = await h.transport.sends
        XCTAssertEqual(sends, [.statusRequest, .resume(after: nil), .ack(cursor: wireCursor(3, boot: 2))])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [.record(wireRecord(1)), .record(wireRecord(3, boot: 2))])
    }

    func testDeviceReportedOverwriteAfterAReboot() async throws {
        let h = try await Harness()
        await h.transport.respond(answersStatus(available: 1 ... 1))
        await h.startSyncing()
        await h.push(wireRecord(1))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(1))) }

        await h.transport.respond(answersStatus(boot: 2, available: 3 ... 5, overwrittenThrough: 2))
        await h.transport.finish(throwing: .connectionLost)
        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { await h.transport.sends.last == .resume(after: wireCursor(2, boot: 2)) }
        await h.push(wireRecord(3, boot: 2))
        await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(3, boot: 2))) }

        let sends = await h.transport.sends
        XCTAssertEqual(Array(sends.suffix(4)), [
            .statusRequest, .ack(cursor: wireCursor(2, boot: 2)), .resume(after: wireCursor(2, boot: 2)),
            .ack(cursor: wireCursor(3, boot: 2)),
        ])
        let contents = try await h.contents()
        XCTAssertEqual(contents, [
            .record(wireRecord(1)),
            .recordsLost(DataLossReport(lastRecordBeforeLoss: wireRecord(1).id)),
            .record(wireRecord(3, boot: 2)),
        ])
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
            await h.transport.respond(lossMarker ? answersStatus(available: 9 ... 12, overwrittenThrough: 8)
                                                 : answersStatus(available: 1 ... 1))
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
            await h.transport.respond(answersStatus(available: 6 ... 9, overwrittenThrough: 5))
            await h.startSyncing()
            await h.push(wireRecord(6))
            await h.transport.push(garbage)
            await h.push(wireRecord(7))
            await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(7))) }
            await h.transport.finish(throwing: .connectionLost)
            await waitUntil { await h.sleeper.pending.contains(100) }
            await h.transport.respond(answersStatus(boot: 2, available: 1 ... 1))
            await h.sleeper.wake(nanoseconds: 100)
            await waitUntil { await h.engine.state == .syncing }
            await h.push(wireRecord(1, boot: 2))
            await waitUntil { await h.transport.sends.contains(.ack(cursor: wireCursor(1, boot: 2))) }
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
/// Distinct from every other delay, so tests can fire the progress timer alone.
private let pollInterval: UInt64 = 777_000_000_000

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
        uncancellableSleeps: Bool = false,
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
        configuration.progressPollNanoseconds = pollInterval
        configuration.reconnectPolicy = ReconnectPolicy(baseDelayNanoseconds: 100, maxDelayNanoseconds: 1_000, maxAttempts: 3)
        configure(&configuration)
        let store = RecordingStore(inner: inner, transport: transport, recoveries: recoveries, commitGate: commitGate)
        let engineSleeper: Sleeper = uncancellableSleeps ? UncancellableSleeper(inner: sleeper) : sleeper
        engine = SyncEngine(transport: transport, store: store, sleeper: engineSleeper, log: log,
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

    /// Fires the progress timer until `condition` holds. A wake can land on a timer the engine has just
    /// replaced, whose cancellation the sleeper has not yet processed; that firing is ignored, so wake again.
    func firePoll(file: StaticString = #filePath, line: UInt = #line, until condition: @Sendable () async -> Bool) async {
        for _ in 0 ..< 5 {
            guard await holds(within: 5, { await sleeper.pending.contains(pollInterval) }) else {
                return XCTFail("no progress timer pending", file: file, line: line)
            }
            await sleeper.wake(nanoseconds: pollInterval)
            if await holds(within: 0.25, condition) { return }
        }
        XCTFail("poll had no effect", file: file, line: line)
    }

    /// Sleeps other than the handshake watchdog and the progress timer.
    func backoffRequests() async -> [UInt64] {
        await sleeper.requests.filter { $0 != handshakeTimeout && $0 != pollInterval }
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

/// Runs progress-timer sleeps on `inner` in a task of their own, so cancelling a timer leaves its sleep
/// pending; every other sleep stays cancellable.
private struct UncancellableSleeper: Sleeper {
    let inner: ManualSleeper

    func sleep(nanoseconds: UInt64) async throws {
        guard nanoseconds == pollInterval else { return try await inner.sleep(nanoseconds: nanoseconds) }
        try await Task { try await inner.sleep(nanoseconds: nanoseconds) }.value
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

private func answersStatus(
    boot: UInt8 = 1,
    available: ClosedRange<UInt32>? = nil,
    overwrittenThrough: UInt32? = nil
) -> @Sendable (DeviceCommand) -> [Data] {
    let frame = statusFrame(boot: boot, available: available, overwrittenThrough: overwrittenThrough)
    return { $0 == .statusRequest ? [frame] : [] }
}

/// Whether `condition` holds within `seconds` of real time.
private func holds(within seconds: TimeInterval, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !(await condition()) {
        guard Date() < deadline else { return false }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return true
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
