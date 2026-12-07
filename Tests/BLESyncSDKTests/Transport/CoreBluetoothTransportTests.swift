//
//  CoreBluetoothTransportTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

/// Every wait that a broken transport could leave unfinished is bounded: `bounded`, `take` and `untilEnd`
/// for results and streams, `waitUntil` for conditions. `FakeCentral.emit` and `flush` return once the
/// transport's queue has run them, and `ManualSleeper` drives the disconnect timeout.
final class CoreBluetoothTransportTests: XCTestCase {
    // MARK: - Laziness

    func testOnlyDiscoveryOrConnectCreatesTheDriver() async throws {
        let h = harness()
        try await h.disconnect("idle disconnect")
        await assertFails(with: TransportError.notConnected) { try await h.send([1], "send while idle") }
        XCTAssertEqual(h.fake.created, 0)

        let devices = h.transport.discoverDevices()
        await waitUntil { h.fake.created == 1 }
        _ = try await h.connect()
        XCTAssertEqual(h.fake.created, 1)
        withExtendedLifetime(devices) {}
    }

    // MARK: - Discovery

    func testDiscoveryYieldsDevicesAndLeavingTheLoopStopsTheScan() async throws {
        let h = harness()
        let other = BLEDevice(id: UUID(), name: "Other")
        let scan = h.track("discovery") { [devices = h.transport.discoverDevices()] in
            var found: [BLEDevice] = []
            for try await device in devices {
                found.append(device)
                if found.count == 2 { break }
            }
            return found
        }
        await waitUntil { h.fake.calls == [.scan] }
        h.fake.emit(.discovered(h.device))
        h.fake.emit(.discovered(other))

        let found = try await bounded("two discovered devices", scan)
        XCTAssertEqual(found.map(\.id), [h.peripheral, other.id])
        XCTAssertEqual(found.last?.name, "Other")
        await waitUntil { h.fake.calls == [.scan, .stopScan] }
    }

    func testCancellingDiscoveryStopsTheScan() async throws {
        let h = harness()
        let scan = h.track("discovery") { [devices = h.transport.discoverDevices()] in
            for try await _ in devices {}
        }
        await waitUntil { h.fake.calls == [.scan] }
        scan.cancel()
        await waitUntil { h.fake.calls == [.scan, .stopScan] }
        _ = try await bounded("cancelled discovery", h.track("end of the cancelled discovery") { await scan.result })
    }

    func testNewDiscoveryFinishesThePreviousOneNormally() async throws {
        let h = harness()
        let first = h.transport.discoverDevices()
        await waitUntil { h.fake.calls == [.scan] }
        let second = h.transport.discoverDevices()
        let ended = try await untilEnd(of: first, "end of the replaced discovery")
        XCTAssertTrue(ended.elements.isEmpty)
        XCTAssertNil(ended.error)

        h.fake.flush()
        h.fake.emit(.discovered(h.device))
        let devices = try await take(1, from: second, "device from the new discovery")
        XCTAssertEqual(devices.map(\.id), [h.peripheral])
        XCTAssertEqual(h.fake.calls, [.scan, .scan])
    }

    func testDiscoveryWaitsWhileUnknownOrResettingThenScans() async throws {
        let h = harness(state: .unknown)
        let devices = h.transport.discoverDevices()
        await waitUntil { h.fake.created == 1 }
        h.fake.flush()
        XCTAssertEqual(h.fake.calls, [])

        h.fake.emit(.stateChanged(.poweredOn))
        h.fake.emit(.stateChanged(.resetting))
        h.fake.emit(.stateChanged(.poweredOn))
        XCTAssertEqual(h.fake.calls, [.scan, .scan])
        h.fake.emit(.discovered(h.device))
        let found = try await take(1, from: devices, "device after power on")
        XCTAssertEqual(found.map(\.id), [h.peripheral])
    }

    func testDiscoveryReportsUnavailableBluetooth() async throws {
        for (state, reason) in unavailableStates {
            let h = harness(state: state)
            let ended = try await untilEnd(of: h.transport.discoverDevices(), "discovery while \(state)")
            XCTAssertEqual(ended.error as? TransportError, .bluetoothUnavailable(reason))
            XCTAssertEqual(h.fake.calls, [])
        }
        let h = harness()
        let devices = h.transport.discoverDevices()
        await waitUntil { h.fake.calls == [.scan] }
        h.fake.emit(.stateChanged(.poweredOff))
        let ended = try await untilEnd(of: devices, "discovery after power off")
        XCTAssertEqual(ended.error as? TransportError, .bluetoothUnavailable(.poweredOff))
    }

    // MARK: - Connection

    func testConnectSetsUpTheLinkInOrderBeforeReturning() async throws {
        let h = harness()
        let stream = try await h.connect()
        XCTAssertEqual(h.fake.calls, [
            .connect(h.peripheral), .discoverService(h.peripheral),
            .discoverCharacteristics(h.peripheral), .enableNotifications(h.peripheral),
        ])
        h.fake.emit(.valueUpdated(h.peripheral, Data([1])))
        let received = try await take(1, from: stream, "first notification")
        XCTAssertEqual(received, [notification(Data([1]))])
    }

    func testUnknownPeripheralFailsWithoutConnecting() async throws {
        let h = harness()
        h.fake.known = []
        await assertFails(with: TransportError.connectionFailed) { _ = try await h.connectDirectly("connect to an unknown peripheral") }
        XCTAssertEqual(h.fake.calls, [])
    }

    func testSetupFailuresFailTheConnect() async throws {
        let failures: [(events: (UUID) -> [CentralEvent], cancels: Bool)] = [
            ({ [.failedToConnect($0)] }, false),
            ({ [.connected($0), .disconnected($0)] }, false),
            ({ [.connected($0), .serviceDiscovered($0, found: false)] }, true),
            ({ [.connected($0), .serviceDiscovered($0, found: true),
                .characteristicsDiscovered($0, writeType: nil, notifiable: true)] }, true),
            ({ [.connected($0), .serviceDiscovered($0, found: true),
                .characteristicsDiscovered($0, writeType: .withResponse, notifiable: false)] }, true),
            ({ [.connected($0), .serviceDiscovered($0, found: true),
                .characteristicsDiscovered($0, writeType: .withResponse, notifiable: true), .notificationsEnabled($0, false)] }, true),
            ({ [.connected($0), .serviceDiscovered($0, found: true),
                .characteristicsDiscovered($0, writeType: .withResponse, notifiable: true), .servicesInvalidated($0)] }, true),
        ]
        for (index, failure) in failures.enumerated() {
            let h = harness()
            let connecting = await h.startConnect()
            for event in failure.events(h.peripheral) {
                h.fake.emit(event)
            }
            await assertFails(with: TransportError.connectionFailed, "case \(index)") {
                _ = try await bounded("failed setup, case \(index)", connecting)
            }
            XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), failure.cancels ? 1 : 0, "case \(index)")
        }
    }

    func testSecondConnectIsRejectedWithoutDisturbingTheFirst() async throws {
        let h = harness()
        let connecting = await h.startConnect()
        await assertFails(with: TransportError.alreadyConnected) { _ = try await h.connectDirectly("connect during setup") }
        h.completeSetup()
        let stream = try await bounded("first connect", connecting)
        await assertFails(with: TransportError.alreadyConnected) { _ = try await h.connectDirectly("connect while connected") }

        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        h.fake.emit(.valueUpdated(h.peripheral, Data([2])))
        let received = try await take(1, from: stream, "notification on the first connection")
        XCTAssertEqual(received.map(\.data), [Data([2])])
    }

    func testConnectWaitsForPowerAndFailsWhenBluetoothIsUnavailable() async throws {
        let h = harness(state: .unknown)
        let connecting = h.connectTask()
        await waitUntil { h.fake.created == 1 }
        h.fake.flush()
        XCTAssertEqual(h.fake.calls, [])
        h.fake.emit(.stateChanged(.poweredOn))
        XCTAssertEqual(h.fake.calls, [.connect(h.peripheral)])
        h.completeSetup()
        _ = try await bounded("connect after power on", connecting)

        for (state, reason) in unavailableStates {
            let h = harness(state: state)
            await assertFails(with: TransportError.bluetoothUnavailable(reason)) { _ = try await h.connectDirectly("connect while \(state)") }
            XCTAssertEqual(h.fake.calls, [])
        }
    }

    func testBluetoothLossDuringSetupAndWhileConnected() async throws {
        for (state, reason) in unavailableStates {
            let setup = harness()
            let connecting = await setup.startConnect()
            setup.fake.emit(.connected(setup.peripheral))
            setup.fake.emit(.stateChanged(state))
            await assertFails(with: TransportError.bluetoothUnavailable(reason)) { _ = try await bounded("setup while \(state)", connecting) }

            let h = harness()
            let stream = try await h.connect()
            let write = h.startSend([1])
            await waitUntil { h.fake.writes.count == 1 }
            h.fake.emit(.stateChanged(state))
            let ended = try await untilEnd(of: stream, "stream after \(state)")
            XCTAssertEqual(ended.error as? TransportError, .bluetoothUnavailable(reason))
            await assertFails(with: TransportError.bluetoothUnavailable(reason)) { try await bounded("write after \(state)", write) }
            XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
        }
    }

    func testResetLosesALiveConnectionAndRestartsSetup() async throws {
        let h = harness()
        let stream = try await h.connect()
        h.fake.emit(.stateChanged(.resetting))
        let ended = try await untilEnd(of: stream, "stream after reset")
        XCTAssertEqual(ended.error as? TransportError, .connectionLost)

        let connecting = h.connectTask()
        h.fake.flush()
        h.fake.emit(.stateChanged(.poweredOn))
        await waitUntil { h.fake.count(.connect(h.peripheral)) == 2 }
        h.fake.emit(.connected(h.peripheral))
        h.fake.emit(.stateChanged(.resetting))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.fake.emit(.stateChanged(.poweredOn))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 3)
        h.completeSetup()
        _ = try await bounded("connect after reset during setup", connecting)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
    }

    // MARK: - Notifications

    func testNotificationArrivingDuringSetupIsDelivered() async throws {
        let h = harness()
        let connecting = await h.startConnect()
        h.fake.emit(.connected(h.peripheral))
        h.fake.emit(.serviceDiscovered(h.peripheral, found: true))
        h.fake.emit(.characteristicsDiscovered(h.peripheral, writeType: .withResponse, notifiable: true))
        h.fake.emit(.valueUpdated(h.peripheral, Data([9])))
        h.fake.emit(.notificationsEnabled(h.peripheral, true))
        let stream = try await bounded("connect", connecting)
        let received = try await take(1, from: stream, "notification sent during setup")
        XCTAssertEqual(received, [notification(Data([9]))])
    }

    func testCancellingTheConsumerDoesNotDisconnect() async throws {
        let h = harness()
        let stream = try await h.connect()
        let consumer = h.track("notification consumer") { for try await _ in stream {} }
        consumer.cancel()
        _ = try await bounded("cancelled consumer", h.track("end of the cancelled consumer") { await consumer.result })
        h.fake.flush()
        h.fake.emit(.valueUpdated(h.peripheral, Data([1])))

        let write = h.startSend([1])
        await waitUntil { h.fake.writes.count == 1 }
        h.fake.emit(.wrote(h.peripheral, success: true))
        try await bounded("write after the consumer left", write)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
    }

    func testNotificationErrorsAreLoggedAndNotCounted() async throws {
        let h = harness()
        let stream = try await h.connect()
        h.fake.emit(.valueUpdated(h.peripheral, nil))
        h.fake.emit(.valueUpdated(h.peripheral, Data([1])))
        let received = try await take(1, from: stream, "notification after an error")
        XCTAssertEqual(received, [notification(Data([1]), droppedBefore: 0)])
        XCTAssertTrue(h.log.events.contains("notification_error"))
    }

    func testOverflowIsCountedOnTheNextDeliveredNotification() async throws {
        let h = harness(bufferLimit: 2)
        let stream = try await h.connect()
        for byte: UInt8 in 1 ... 5 {
            h.fake.emit(.valueUpdated(h.peripheral, Data([byte])))
        }
        let buffered = try await take(2, from: stream, "buffered notifications")
        XCTAssertEqual(buffered, [notification(Data([1])), notification(Data([2]))])

        h.fake.emit(.valueUpdated(h.peripheral, Data([6])))
        h.fake.emit(.valueUpdated(h.peripheral, Data([7])))
        let afterOverflow = try await take(2, from: stream, "notifications after the overflow")
        XCTAssertEqual(afterOverflow, [notification(Data([6]), droppedBefore: 3), notification(Data([7]))])
    }

    func testBufferedNotificationsArriveBeforeTheEndAndLaterDropsAreUnreported() async throws {
        let h = harness(bufferLimit: 1)
        let stream = try await h.connect()
        h.fake.emit(.valueUpdated(h.peripheral, Data([1])))
        h.fake.emit(.valueUpdated(h.peripheral, Data([2])))
        h.fake.emit(.disconnected(h.peripheral))

        let ended = try await untilEnd(of: stream, "stream after loss")
        XCTAssertEqual(ended.elements, [notification(Data([1]))])
        XCTAssertEqual(ended.error as? TransportError, .connectionLost)
    }

    // MARK: - Disconnect

    func testExplicitDisconnectEndsTheStreamNormallyAndWaitsForTheCallback() async throws {
        let h = harness()
        let stream = try await h.connect()
        let disconnecting = h.startDisconnect()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 1 }
        let ended = try await untilEnd(of: stream, "stream after disconnect")
        XCTAssertNil(ended.error)
        h.fake.flush()
        XCTAssertFalse(disconnecting.isDone)

        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
        await waitUntil { await h.sleeper.pending.isEmpty }
        XCTAssertFalse(h.log.events.contains("disconnect_timeout"))
    }

    func testUnexpectedDisconnectThrowsConnectionLost() async throws {
        let h = harness()
        let stream = try await h.connect()
        h.fake.emit(.disconnected(h.peripheral))
        let ended = try await untilEnd(of: stream, "stream after loss")
        XCTAssertEqual(ended.error as? TransportError, .connectionLost)
        try await h.disconnect("disconnect after loss")
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
        _ = try await h.connect()
    }

    func testDisconnectIsIdempotentAndOverlappingCallersWaitTogether() async throws {
        let h = harness()
        try await h.disconnect("idle disconnect")
        _ = try await h.connect()
        let first = h.startDisconnect()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 1 }
        let second = h.startDisconnect()
        await waitUntil { await h.sleeper.pending.count == 2 }
        XCTAssertFalse(first.isDone || second.isDone)

        h.fake.emit(.disconnected(h.peripheral))
        await first.wait()
        await second.wait()
        try await h.disconnect("disconnect after teardown")
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 1)
    }

    func testBluetoothLossReleasesDisconnectAndClearsClosing() async throws {
        let h = harness()
        _ = try await h.connect()
        let disconnecting = h.startDisconnect()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 1 }
        h.fake.emit(.stateChanged(.poweredOff))
        await disconnecting.wait()

        h.fake.emit(.stateChanged(.poweredOn))
        _ = try await h.connect()
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
    }

    func testForcedReleaseEndsADisconnectWaitingForItsCallback() async throws {
        let h = harness()
        _ = try await h.connect()
        let disconnecting = h.startDisconnect()
        await waitUntil { await h.sleeper.pending == [disconnectTimeout] }
        XCTAssertFalse(disconnecting.isDone)

        await h.releaseLeftovers("forced release")
        XCTAssertTrue(disconnecting.isDone)
        XCTAssertEqual(h.tracker.pending, [])
        await waitUntil { await h.sleeper.pending.isEmpty }
    }

    // MARK: - Writes

    func testWritesWithResponseAreSerialized() async throws {
        let h = harness()
        _ = try await h.connect()
        let first = h.startSend([1])
        await waitUntil { h.fake.writes == [Data([1])] }
        let second = h.startSend([2])
        await waitUntil { h.transport.queuedWriteCount == 1 }
        XCTAssertEqual(h.fake.writes, [Data([1])])

        h.fake.emit(.wrote(h.peripheral, success: true))
        try await bounded("first write", first)
        XCTAssertEqual(h.fake.calls.suffix(2), [.write(Data([1]), .withResponse), .write(Data([2]), .withResponse)])
        h.fake.emit(.wrote(h.peripheral, success: true))
        try await bounded("second write", second)
    }

    func testWritesWithoutResponseKeepTheirOrderAcrossReadiness() async throws {
        let h = harness()
        _ = try await h.connect(writeType: .withoutResponse)
        h.fake.canSendWriteWithoutResponse = false
        let writes = await h.queueWrites([1, 2, 3])
        XCTAssertEqual(h.fake.writes, [])

        h.fake.busyAfterWrites = 1
        h.fake.emit(.readyToSendWithoutResponse(h.peripheral))
        try await bounded("write 1", writes[0])
        XCTAssertEqual(h.fake.writes, [Data([1])])
        XCTAssertEqual(h.transport.queuedWriteCount, 2)

        h.fake.emit(.readyToSendWithoutResponse(h.peripheral))
        try await bounded("write 2", writes[1])
        try await bounded("write 3", writes[2])
        XCTAssertEqual(h.fake.calls.suffix(3), [
            .write(Data([1]), .withoutResponse), .write(Data([2]), .withoutResponse), .write(Data([3]), .withoutResponse),
        ])
    }

    func testCancellingAQueuedWriteKeepsTheOthersInOrder() async throws {
        let h = harness()
        _ = try await h.connect(writeType: .withoutResponse)
        h.fake.canSendWriteWithoutResponse = false
        let writes = await h.queueWrites([1, 2, 3])
        writes[1].cancel()
        await assertCancelled { try await bounded("cancelled queued write", writes[1]) }
        XCTAssertEqual(h.transport.queuedWriteCount, 2)

        h.fake.emit(.readyToSendWithoutResponse(h.peripheral))
        try await bounded("write 1", writes[0])
        try await bounded("write 3", writes[2])
        XCTAssertEqual(h.fake.writes, [Data([1]), Data([3])])
    }

    func testDisconnectFailsQueuedWritesAndLaterReadinessWritesNothing() async throws {
        let h = harness()
        _ = try await h.connect(writeType: .withoutResponse)
        h.fake.canSendWriteWithoutResponse = false
        let writes = await h.queueWrites([1, 2])
        let disconnecting = h.startDisconnect()
        for (index, write) in writes.enumerated() {
            await assertFails(with: TransportError.disconnectRequested) { try await bounded("queued write \(index + 1)", write) }
        }
        h.fake.emit(.readyToSendWithoutResponse(h.peripheral))
        XCTAssertEqual(h.fake.writes, [])
        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
    }

    func testWriteWithoutResponseSucceedsOnceHandedOver() async throws {
        let h = harness()
        _ = try await h.connect(writeType: .withoutResponse)
        try await h.send([1], "write without response")
        XCTAssertEqual(h.fake.writes, [Data([1])])
        let disconnecting = h.startDisconnect()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 1 }
        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
        XCTAssertEqual(h.fake.writes, [Data([1])])
    }

    func testCancelledWriteInFlightHoldsTheLinkUntilItsCallback() async throws {
        let h = harness()
        _ = try await h.connect()
        let first = h.startSend([1])
        await waitUntil { h.fake.writes == [Data([1])] }
        first.cancel()
        await assertCancelled { try await bounded("cancelled write in flight", first) }

        let second = h.startSend([2])
        await waitUntil { h.transport.queuedWriteCount == 1 }
        XCTAssertEqual(h.fake.writes, [Data([1])])
        h.fake.emit(.wrote(h.peripheral, success: true))
        XCTAssertEqual(h.fake.writes, [Data([1]), Data([2])])

        let disconnecting = h.startDisconnect()
        await assertFails(with: TransportError.disconnectRequested) { try await bounded("write in flight at disconnect", second) }
        h.fake.emit(.wrote(h.peripheral, success: true))
        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
    }

    func testOversizedCommandIsRejectedWithoutWritingAndTheLinkStaysUp() async throws {
        let h = harness()
        _ = try await h.connect(writeType: .withoutResponse)
        h.fake.maximumWriteLength = 4
        await assertFails(with: TransportError.commandTooLong) { try await h.send(Array(repeating: 0, count: 5), "oversized write") }
        XCTAssertEqual(h.fake.writes, [])
        try await h.send(Array(repeating: 1, count: 4), "write that fits")
        XCTAssertEqual(h.fake.writes, [Data(repeating: 1, count: 4)])
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
    }

    func testSendBeforeTheLinkIsReadyAndFailedWrites() async throws {
        let h = harness()
        let connecting = await h.startConnect()
        await assertFails(with: TransportError.notConnected) { try await h.send([1], "send during setup") }
        h.completeSetup()
        _ = try await bounded("connect", connecting)

        let write = h.startSend([1])
        await waitUntil { h.fake.writes.count == 1 }
        h.fake.emit(.wrote(h.peripheral, success: false))
        await assertFails(with: TransportError.connectionFailed) { try await bounded("failed write", write) }
    }

    // MARK: - Cancellation races

    func testCancellingConnectWhileWaitingForPowerAndDuringSetup() async throws {
        let h = harness(state: .unknown)
        let waiting = h.connectTask()
        await waitUntil { h.fake.created == 1 }
        h.fake.flush()
        waiting.cancel()
        await assertCancelled { _ = try await bounded("connect cancelled while waiting for power", waiting) }
        XCTAssertEqual(h.fake.calls, [])

        h.fake.emit(.stateChanged(.poweredOn))
        let connecting = await h.startConnect()
        h.fake.emit(.connected(h.peripheral))
        connecting.cancel()
        await assertCancelled { _ = try await bounded("connect cancelled during setup", connecting) }
        XCTAssertEqual(h.fake.calls.suffix(2), [.discoverService(h.peripheral), .cancel(h.peripheral)])
        h.fake.emit(.serviceDiscovered(h.peripheral, found: true))
        XCTAssertEqual(h.fake.count(.discoverCharacteristics(h.peripheral)), 0)
    }

    func testConnectCancelledBeforeItIsRegistered() async throws {
        let h = harness()
        let connecting = h.track("connect cancelled before registration") { [transport = h.transport, device = h.device] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await transport.connect(to: device)
        }
        await assertCancelled { _ = try await bounded("connect cancelled before registration", connecting) }
        h.fake.flush()
        XCTAssertEqual(h.fake.calls, [.connect(h.peripheral), .cancel(h.peripheral)])
    }

    func testDisconnectDuringSetupFailsTheConnect() async throws {
        let h = harness()
        let connecting = await h.startConnect()
        h.fake.emit(.connected(h.peripheral))
        let disconnecting = h.startDisconnect()
        await assertFails(with: TransportError.disconnectRequested) { _ = try await bounded("connect at disconnect", connecting) }
        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
    }

    func testCallbacksWithoutAMatchingAttemptAreIgnored() async throws {
        let h = harness()
        let other = UUID()
        _ = h.transport.discoverDevices()
        await waitUntil { h.fake.created == 1 }
        for event: CentralEvent in [
            .connected(other), .failedToConnect(other), .disconnected(other), .serviceDiscovered(other, found: true),
            .characteristicsDiscovered(other, writeType: .withResponse, notifiable: true), .notificationsEnabled(other, true),
            .valueUpdated(other, Data([1])), .servicesInvalidated(other), .wrote(other, success: true),
            .readyToSendWithoutResponse(other),
        ] {
            h.fake.emit(event)
        }
        let stream = try await h.connect()
        h.fake.emit(.connected(h.peripheral))
        h.fake.emit(.notificationsEnabled(h.peripheral, false))
        h.fake.emit(.wrote(h.peripheral, success: true))
        h.fake.emit(.valueUpdated(h.peripheral, Data([3])))
        let received = try await take(1, from: stream, "notification after ignored callbacks")
        XCTAssertEqual(received, [notification(Data([3]))])
        XCTAssertTrue(h.log.events.contains("unexpected_callback_ignored"))
    }

    // MARK: - R1: stale disconnect callbacks

    func testR1TimeoutThenImmediateReconnectWaitsForTeardown() async throws {
        let h = harness()
        let waiting = try await h.timeOutDisconnectAndReconnect()
        XCTAssertTrue(h.log.events.contains("disconnect_timeout"))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 2)

        waiting.cancel()
        await assertCancelled { _ = try await bounded("connect cancelled while waiting for teardown", waiting) }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
    }

    func testR1OnlyTheDisconnectCallbackReleasesClosing() async throws {
        let h = harness()
        let waiting = try await h.timeOutDisconnectAndReconnect()
        for event: CentralEvent in [
            .failedToConnect(h.peripheral), .serviceDiscovered(h.peripheral, found: true),
            .characteristicsDiscovered(h.peripheral, writeType: .withResponse, notifiable: true),
            .notificationsEnabled(h.peripheral, true), .valueUpdated(h.peripheral, Data([1])),
            .servicesInvalidated(h.peripheral), .wrote(h.peripheral, success: true),
            .readyToSendWithoutResponse(h.peripheral), .stateChanged(.unknown), .stateChanged(.poweredOn),
        ] {
            h.fake.emit(event)
        }
        h.fake.emit(.connected(h.peripheral))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 3)
        XCTAssertTrue(h.log.events.contains("late_callback_ignored"))

        h.fake.emit(.disconnected(h.peripheral))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.completeSetup()
        _ = try await bounded("connect after teardown", waiting)
    }

    func testR1OldCallbackThenReconnectSucceeds() async throws {
        let h = harness()
        let waiting = try await h.timeOutDisconnectAndReconnect()
        h.fake.emit(.disconnected(h.peripheral))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.completeSetup()
        let stream = try await bounded("connect after teardown", waiting)

        h.fake.emit(.valueUpdated(h.peripheral, Data([5])))
        h.fake.emit(.disconnected(h.peripheral))
        let ended = try await untilEnd(of: stream, "new stream after its own disconnect")
        XCTAssertEqual(ended.elements, [notification(Data([5]))])
        XCTAssertEqual(ended.error as? TransportError, .connectionLost)
    }

    func testR1OldCallbackNeverEndsTheNewAttempt() async throws {
        let h = harness()
        _ = try await h.connect()
        let disconnecting = h.startDisconnect()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 1 }
        let reconnecting = h.connectTask()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 2 }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)

        h.fake.emit(.disconnected(h.peripheral))
        await disconnecting.wait()
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.completeSetup()
        let stream = try await bounded("reconnect", reconnecting)
        h.fake.emit(.valueUpdated(h.peripheral, Data([6])))
        let received = try await take(1, from: stream, "notification on the new connection")
        XCTAssertEqual(received, [notification(Data([6]))])
    }

    func testR1LateCallbacksAfterTheOldDisconnectAreIgnoredUntilTheNewConnectCallback() async throws {
        let h = harness()
        let waiting = try await h.timeOutDisconnectAndReconnect()
        h.fake.emit(.disconnected(h.peripheral))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        let callsBefore = h.fake.calls.count
        for event: CentralEvent in [
            .serviceDiscovered(h.peripheral, found: true),
            .characteristicsDiscovered(h.peripheral, writeType: .withResponse, notifiable: true),
            .notificationsEnabled(h.peripheral, true), .wrote(h.peripheral, success: true),
            .valueUpdated(h.peripheral, Data([1])), .servicesInvalidated(h.peripheral),
            .readyToSendWithoutResponse(h.peripheral),
        ] {
            h.fake.emit(event)
        }
        XCTAssertEqual(h.fake.calls.count, callsBefore)

        h.completeSetup()
        let stream = try await bounded("connect after late callbacks", waiting)
        h.fake.emit(.valueUpdated(h.peripheral, Data([2])))
        let received = try await take(1, from: stream, "first notification of the new connection")
        XCTAssertEqual(received, [notification(Data([2]))])
    }

    func testR1BluetoothResetOrPowerLossClearsClosing() async throws {
        let h = harness()
        let waiting = try await h.timeOutDisconnectAndReconnect()
        h.fake.emit(.stateChanged(.resetting))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        h.fake.emit(.stateChanged(.poweredOn))
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.completeSetup()
        _ = try await bounded("connect after reset", waiting)

        let off = harness()
        let waitingOff = try await off.timeOutDisconnectAndReconnect()
        off.fake.emit(.stateChanged(.poweredOff))
        await assertFails(with: TransportError.bluetoothUnavailable(.poweredOff)) {
            _ = try await bounded("waiting connect at power off", waitingOff)
        }
        off.fake.emit(.stateChanged(.poweredOn))
        _ = try await off.connect()
        XCTAssertEqual(off.fake.count(.connect(off.peripheral)), 2)
    }

    func testR1CancelAndDisconnectWhileWaitingLeaveClosing() async throws {
        let h = harness()
        let cancelled = try await h.timeOutDisconnectAndReconnect()
        cancelled.cancel()
        await assertCancelled { _ = try await bounded("connect cancelled while waiting for teardown", cancelled) }

        let stopped = h.connectTask()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 3 }
        try await h.disconnect("disconnect while waiting for teardown")
        await assertFails(with: TransportError.disconnectRequested) { _ = try await bounded("connect at disconnect", stopped) }
        let pending = await h.sleeper.pending
        XCTAssertEqual(pending, [])

        let next = h.connectTask()
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 4 }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        h.fake.emit(.disconnected(h.peripheral))
        h.completeSetup()
        _ = try await bounded("connect after teardown", next)
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
    }

    // MARK: - Lifetime

    func testReleasingTheTransportEndsItsStreamsAndLateEventsAreIgnored() async throws {
        let fake = FakeCentral()
        let peripheral = UUID()
        fake.known = [peripheral]
        var transport: CoreBluetoothTransport? = makeTransport(fake)
        let released = WeakBox(transport)

        let tracker = Tracker()
        addTeardownBlock {
            let leftover = tracker.pending
            guard !leftover.isEmpty else { return }
            XCTFail("tasks still suspended when the test ended: \(leftover)")
            if fake.created > 0 {
                fake.emit(.stateChanged(.poweredOff))
            }
            tracker.cancelAll()
            let stuck = await tracker.settle()
            XCTAssertTrue(stuck.isEmpty, "teardown: still suspended after release: \(stuck)")
        }

        let connecting = tracker.start("connect") { [transport] in
            try await transport!.connect(to: BLEDevice(id: peripheral, name: nil))
        }.task
        await waitUntil { fake.count(.connect(peripheral)) == 1 }
        fake.emit(.connected(peripheral))
        fake.emit(.serviceDiscovered(peripheral, found: true))
        fake.emit(.characteristicsDiscovered(peripheral, writeType: .withResponse, notifiable: true))
        fake.emit(.notificationsEnabled(peripheral, true))
        let stream = try await bounded("connect", connecting)
        let devices = transport!.discoverDevices()
        await waitUntil { fake.count(.scan) == 1 }

        transport = nil
        await waitUntil { released.value == nil }
        let ended = try await untilEnd(of: stream, "stream after release")
        XCTAssertEqual(ended.error as? TransportError, .connectionLost)
        let discovery = try await untilEnd(of: devices, "discovery after release")
        XCTAssertNil(discovery.error)
        fake.flush()
        XCTAssertEqual(fake.calls.suffix(2), [.stopScan, .cancel(peripheral)])

        fake.emit(.valueUpdated(peripheral, Data([1])))
        fake.emit(.disconnected(peripheral))
    }
}

// MARK: - Helpers

private extension CoreBluetoothTransportTests {
    /// A harness whose leftover tasks are released, and reported, when the test ends.
    func harness(state: CentralState = .poweredOn, bufferLimit: Int = 256) -> Harness {
        let harness = Harness(state: state, bufferLimit: bufferLimit)
        addTeardownBlock {
            let leftover = harness.tracker.pending
            guard !leftover.isEmpty else { return }
            XCTFail("tasks still suspended when the test ended: \(leftover)")
            await harness.releaseLeftovers("teardown")
        }
        return harness
    }
}

private let disconnectTimeout: UInt64 = 5_000

private let unavailableStates: [(CentralState, SyncError.BluetoothUnavailableReason)] = [
    (.poweredOff, .poweredOff), (.unauthorized, .unauthorized), (.unsupported, .unsupported),
]

private func makeTransport(
    _ fake: FakeCentral,
    sleeper: ManualSleeper = ManualSleeper(),
    log: RecordingLogSink = RecordingLogSink(),
    bufferLimit: Int = 256
) -> CoreBluetoothTransport {
    CoreBluetoothTransport(
        configuration: SyncConfiguration(
            serviceUUID: UUID(),
            notifyCharacteristicUUID: UUID(),
            writeCharacteristicUUID: UUID(),
            storageDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
        ),
        sleeper: sleeper,
        log: log,
        bufferLimit: bufferLimit,
        disconnectTimeoutNanoseconds: disconnectTimeout,
        makeDriver: fake.makeDriver
    )
}

private struct Harness {
    let peripheral: UUID
    let fake: FakeCentral
    let sleeper = ManualSleeper()
    let log = RecordingLogSink()
    let transport: CoreBluetoothTransport
    let tracker = Tracker()

    var device: BLEDevice { BLEDevice(id: peripheral, name: nil) }

    init(state: CentralState = .poweredOn, bufferLimit: Int = 256) {
        let peripheral = UUID()
        self.peripheral = peripheral
        fake = FakeCentral(state: state)
        fake.known = [peripheral]
        transport = makeTransport(fake, sleeper: sleeper, log: log, bufferLimit: bufferLimit)
    }

    /// Starts a connect and returns once the driver has been asked to connect.
    func startConnect() async -> Task<CoreBluetoothTransport.Notifications, Error> {
        let before = fake.count(.connect(peripheral))
        let task = connectTask()
        await waitUntil { fake.count(.connect(peripheral)) == before + 1 }
        return task
    }

    /// A connect expected to finish without further events.
    func connectDirectly(_ operation: String, file: StaticString = #filePath, line: UInt = #line) async throws -> CoreBluetoothTransport.Notifications {
        try await bounded(operation, file: file, line: line) { [transport, device] in try await transport.connect(to: device) }
    }

    func completeSetup(writeType: WriteType = .withResponse) {
        fake.emit(.connected(peripheral))
        fake.emit(.serviceDiscovered(peripheral, found: true))
        fake.emit(.characteristicsDiscovered(peripheral, writeType: writeType, notifiable: true))
        fake.emit(.notificationsEnabled(peripheral, true))
    }

    func connect(writeType: WriteType = .withResponse, file: StaticString = #filePath, line: UInt = #line) async throws -> CoreBluetoothTransport.Notifications {
        let task = await startConnect()
        completeSetup(writeType: writeType)
        return try await bounded("connect", file: file, line: line, task)
    }

    func startSend(_ bytes: [UInt8]) -> Task<Void, Error> {
        track("send \(bytes)") { [transport] in try await transport.send(Data(bytes)) }
    }

    func connectTask() -> Task<CoreBluetoothTransport.Notifications, Error> {
        track("connect") { [transport, device] in try await transport.connect(to: device) }
    }

    func startDisconnect() -> Disconnecting {
        let (task, id) = tracked("disconnect") { [transport] in await transport.disconnect() }
        return Disconnecting(task: task, id: id, harness: self)
    }

    /// Runs `body` in a task that `releaseLeftovers` can find if a failing test leaves it suspended.
    func track<T: Sendable>(_ name: String, _ body: @escaping @Sendable () async throws -> T) -> Task<T, Error> {
        tracked(name, body).task
    }

    private func tracked<T: Sendable>(_ name: String, _ body: @escaping @Sendable () async throws -> T) -> (task: Task<T, Error>, id: Int) {
        tracker.start(name, body)
    }

    /// Ends what a failed or timed-out test left suspended. `disconnect()` ignores cancellation, so its waits
    /// are ended the way CoreBluetooth would: the peripheral's disconnect callback, then power loss, which
    /// releases every disconnect waiter. Other tracked tasks end on cancellation. Fails naming any task
    /// still suspended afterwards.
    func releaseLeftovers(_ operation: String, file: StaticString = #filePath, line: UInt = #line) async {
        guard !tracker.pending.isEmpty else { return }
        if fake.created > 0 {
            fake.emit(.disconnected(peripheral))
            fake.emit(.stateChanged(.poweredOff))
        }
        tracker.cancelAll()
        let stuck = await tracker.settle()
        XCTAssertTrue(stuck.isEmpty, "\(operation): still suspended after release: \(stuck)", file: file, line: line)
    }

    /// A send expected to finish without further events.
    func send(_ bytes: [UInt8], _ operation: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await bounded(operation, file: file, line: line, startSend(bytes))
    }

    /// A disconnect expected to return without a disconnect callback. On timeout its wait is released first.
    func disconnect(_ operation: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await bounded(operation, file: file, line: line, startDisconnect().task)
        } catch is BoundedWaitTimeout {
            await releaseLeftovers(operation, file: file, line: line)
            throw BoundedWaitTimeout()
        }
    }

    /// Queues writes in order while the link cannot take them.
    func queueWrites(_ bytes: [UInt8]) async -> [Task<Void, Error>] {
        var tasks: [Task<Void, Error>] = []
        for (index, byte) in bytes.enumerated() {
            tasks.append(startSend([byte]))
            await waitUntil { transport.queuedWriteCount == index + 1 }
        }
        return tasks
    }

    /// Connects, disconnects without a disconnect callback until the timeout releases the caller, then
    /// starts a new connect, which waits for the old teardown.
    func timeOutDisconnectAndReconnect() async throws -> Task<CoreBluetoothTransport.Notifications, Error> {
        _ = try await connect()
        let disconnecting = startDisconnect()
        await waitUntil { await sleeper.pending == [disconnectTimeout] }
        await sleeper.wake(nanoseconds: disconnectTimeout)
        await disconnecting.wait()
        let cancels = fake.count(.cancel(peripheral))
        let task = connectTask()
        await waitUntil { fake.count(.cancel(peripheral)) == cancels + 1 }
        return task
    }
}

/// A `disconnect()` in progress. `wait` releases it through the harness if it does not return in time.
private struct Disconnecting {
    let task: Task<Void, Error>
    let id: Int
    let harness: Harness

    var isDone: Bool { !harness.tracker.isPending(id) }

    func wait(_ operation: String = "disconnect", file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !isDone, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        guard !isDone else { return }
        XCTFail("timed out awaiting \(operation)", file: file, line: line)
        await harness.releaseLeftovers(operation, file: file, line: line)
    }
}

/// Tasks a test started through its harness, until they return.
private final class Tracker: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID = 0
    private var entries: [Int: (name: String, cancel: (@Sendable () -> Void)?)] = [:]

    var pending: [String] {
        locked { entries.keys.sorted().compactMap { entries[$0]?.name } }
    }

    func isPending(_ id: Int) -> Bool {
        locked { entries[id] != nil }
    }

    func add(_ name: String) -> Int {
        locked {
            nextID += 1
            entries[nextID] = (name, nil)
            return nextID
        }
    }

    func setCancel(_ id: Int, _ cancel: @escaping @Sendable () -> Void) {
        locked { entries[id]?.cancel = cancel }
    }

    func finish(_ id: Int) {
        locked { entries[id] = nil }
    }

    func cancelAll() {
        locked { entries.values.compactMap(\.cancel) }.forEach { $0() }
    }

    /// Runs `body` in a task that stays pending here until it returns.
    func start<T: Sendable>(_ name: String, _ body: @escaping @Sendable () async throws -> T) -> (task: Task<T, Error>, id: Int) {
        let id = add(name)
        let task = Task { [self] in
            defer { finish(id) }
            return try await body()
        }
        setCancel(id) { task.cancel() }
        return (task, id)
    }

    /// Waits at most `timeout` seconds for every task to return; the names of those still suspended.
    func settle(timeout: TimeInterval = 5) async -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        while !pending.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return pending
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?

    init(_ value: T?) {
        self.value = value
    }
}

/// A `BoundedWaitTimeout` has already been reported by `bounded`, so it is not reported again here.
private func assertFails<E: Error & Equatable>(
    with expected: E,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("expected \(expected) \(message)", file: file, line: line)
    } catch is BoundedWaitTimeout {
        return
    } catch {
        XCTAssertEqual(error as? E, expected, message, file: file, line: line)
    }
}

private func assertCancelled(file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected CancellationError", file: file, line: line)
    } catch is BoundedWaitTimeout {
        return
    } catch {
        XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
    }
}

/// Polls in real time for at most `timeout` seconds; the transport's timeout is driven by `ManualSleeper`.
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
