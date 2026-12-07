//
//  SimulatedTransportTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest
@testable import BLESyncSDK

final class SimulatedTransportTests: XCTestCase {
    private func makeTransport(
        seed: UInt64 = 1,
        faults: FaultConfiguration = FaultConfiguration(),
        payloadLength: ClosedRange<Int> = 1 ... 64,
        bufferLimit: Int = 64,
        logLimit: Int? = nil,
        sleeper: VirtualSleeper = VirtualSleeper()
    ) throws -> SimulatedTransport {
        var configuration = SimulationConfiguration()
        configuration.payloadLength = payloadLength
        let device = try XCTUnwrap(SimulatedDevice(configuration: configuration, seed: seed))
        return try XCTUnwrap(SimulatedTransport(device: device, faults: faults, seed: seed, sleeper: sleeper, bufferLimit: bufferLimit, logLimit: logLimit))
    }

    private func command(_ command: DeviceCommand) -> Data {
        ReferenceWireFormat.encodeCommand(command)!
    }

    /// Connects, has the device generate `count` records, sends RESUME(nil) and returns every frame the
    /// link delivered until disconnect, with the error the stream ended with.
    private func resumeAll(_ transport: SimulatedTransport, records count: Int) async throws -> (frames: [Data], error: Error?) {
        _ = await transport.generate(count)
        let stream = try await transport.connect(to: transport.peripheral)
        try await transport.send(command(.resume(after: nil)))
        await transport.disconnect()
        let result = try await untilEnd(of: stream, "frames")
        return (result.elements.map(\.data), result.error)
    }

    private func receive(_ frames: [Data], boot: BootID) -> [WireEvent] {
        var receiver = WireReceiver()
        let status = ReferenceWireFormat.encodeStatus(DeviceStatus(bootID: boot, available: 1 ... 1))!
        return ([status] + frames).flatMap { receiver.receive(TransportNotification(data: $0, droppedBefore: 0)) }.filter {
            if case .status = $0 { return false }
            if case .bootChanged = $0 { return false }
            return true
        }
    }

    // MARK: - Contract

    func testDiscoveryReportsTheDeviceUntilTheScanStops() async throws {
        let transport = try makeTransport()
        let found = try await take(1, from: transport.discoverDevices(), "discovery")
        XCTAssertEqual(found, [transport.peripheral])
        let again = try makeTransport()
        XCTAssertEqual(again.peripheral, transport.peripheral)
        let other = try makeTransport(seed: 2)
        XCTAssertNotEqual(other.peripheral, transport.peripheral)
    }

    func testConnectReturnsAStreamAndRejectsASecondConnectOrAnotherDevice() async throws {
        let transport = try makeTransport()
        await assertTransportError(.connectionFailed) { _ = try await transport.connect(to: BLEDevice(id: UUID(), name: nil)) }
        _ = try await transport.connect(to: transport.peripheral)
        let connected = await transport.isConnected
        XCTAssertTrue(connected)
        await assertTransportError(.alreadyConnected) { _ = try await transport.connect(to: transport.peripheral) }
    }

    func testSendWithoutALinkThrowsNotConnected() async throws {
        let transport = try makeTransport()
        await assertTransportError(.notConnected) { try await transport.send(self.command(.statusRequest)) }
        let commands = await transport.commands
        XCTAssertEqual(commands, [])
    }

    func testDisconnectEndsTheStreamNormallyAndCanBeRepeated() async throws {
        let transport = try makeTransport()
        let stream = try await transport.connect(to: transport.peripheral)
        try await transport.send(command(.statusRequest))
        await transport.disconnect()
        await transport.disconnect()
        let result = try await untilEnd(of: stream, "stream")
        XCTAssertEqual(result.elements.count, 1)
        XCTAssertNil(result.error)
        _ = try await transport.connect(to: transport.peripheral)
    }

    func testLinkLossAndRebootEndTheStreamWithConnectionLost() async throws {
        let transport = try makeTransport()
        for loseLink in [true, false] {
            let stream = try await transport.connect(to: transport.peripheral)
            if loseLink {
                await transport.loseLink()
            } else {
                await transport.reboot()
            }
            let result = try await untilEnd(of: stream, "stream")
            XCTAssertEqual(result.error as? TransportError, .connectionLost)
            let connected = await transport.isConnected
            XCTAssertFalse(connected)
        }
    }

    func testTheBufferIsBoundedAndCountsDiscardedNotifications() async throws {
        let transport = try makeTransport(bufferLimit: 2)
        _ = await transport.generate(3)
        let stream = try await transport.connect(to: transport.peripheral)
        try await transport.send(command(.resume(after: nil)))
        let first = try await take(2, from: stream, "buffered frames")
        XCTAssertEqual(first.map(\.droppedBefore), [0, 0])
        try await transport.send(command(.statusRequest))
        let next = try await take(1, from: stream, "status")
        XCTAssertEqual(next.map(\.droppedBefore), [1])
    }

    func testUndecodableWritesAreRecordedAndNeverReachTheDevice() async throws {
        let transport = try makeTransport()
        _ = await transport.generate(1)
        let stream = try await transport.connect(to: transport.peripheral)
        try await transport.send(Data([1, 0x7F]))
        try await transport.send(Data([9, 0x81]))
        await transport.disconnect()
        let result = try await untilEnd(of: stream, "stream")
        XCTAssertEqual(result.elements, [])
        let rejected = await transport.rejectedWrites
        XCTAssertEqual(rejected, [Data([1, 0x7F]), Data([9, 0x81])])
    }

    func testBoundedLogsKeepTheLatestEntriesAndCountEverything() async throws {
        var faults = FaultConfiguration()
        faults.commandDrop = 1
        let transport = try makeTransport(faults: faults, logLimit: 2)
        _ = try await transport.connect(to: transport.peripheral)
        let sent: [DeviceCommand] = [.statusRequest, .resume(after: nil), .statusRequest]
        for command in sent {
            try await transport.send(self.command(command))
        }
        for byte: UInt8 in [0x7D, 0x7E, 0x7F] {
            try await transport.send(Data([byte]))
        }
        let commands = await transport.commands
        let dropped = await transport.droppedCommands
        let rejected = await transport.rejectedWrites
        XCTAssertEqual(commands, Array(sent.suffix(2)))
        XCTAssertEqual(dropped, Array(sent.suffix(2)))
        XCTAssertEqual(rejected, [Data([0x7E]), Data([0x7F])])
        let totals = await [transport.commandTotal, transport.droppedCommandTotal, transport.rejectedWriteTotal]
        XCTAssertEqual(totals, [3, 3, 3])
    }

    /// A buffer of one record makes the transport forget transmission counts after three records; a buffer
    /// of 100 never does. Both must send the same frames, including the repeat of a record still held.
    func testForgettingFreedRecordsChangesNoFaultDecision() async throws {
        var faults = FaultConfiguration()
        faults.chunkLength = 13 ... 40
        var frames: [[Data]] = []
        for capacity in [1, 100] {
            var configuration = SimulationConfiguration()
            configuration.payloadLength = 64 ... 64
            configuration.bufferCapacity = capacity
            let device = try XCTUnwrap(SimulatedDevice(configuration: configuration, seed: 1))
            let transport = try XCTUnwrap(SimulatedTransport(device: device, faults: faults, seed: 1, sleeper: VirtualSleeper()))
            let stream = try await transport.connect(to: transport.peripheral)
            for _ in 0 ..< 2 {
                let record = await transport.generate(1)[0]
                try await transport.send(command(.resume(after: nil)))
                try await transport.send(command(.ack(cursor: ReferenceWireFormat.cursor(for: record)!)))
            }
            _ = await transport.generate(1)
            try await transport.send(command(.resume(after: nil)))
            await transport.disconnect()
            let first = try await untilEnd(of: stream, "frames").elements
            let again = try await transport.connect(to: transport.peripheral)
            try await transport.send(command(.resume(after: nil)))
            await transport.disconnect()
            let second = try await untilEnd(of: again, "repeated frames").elements
            frames.append((first + second).map(\.data))
        }
        XCTAssertEqual(frames[0], frames[1])
        XCTAssertGreaterThan(frames[0].count, 3)
    }

    /// Blocked frames are lost with the link still up; commands still reach the device.
    func testBlockedFramesAreLostWhileTheLinkStaysUp() async throws {
        let transport = try makeTransport()
        let records = await transport.generate(2)
        let stream = try await transport.connect(to: transport.peripheral)
        await transport.blockFrames(true)
        try await transport.send(command(.resume(after: nil)))
        try await transport.send(command(.ack(cursor: ReferenceWireFormat.cursor(for: records[0])!)))
        let connected = await transport.isConnected
        XCTAssertTrue(connected)
        await transport.blockFrames(false)
        try await transport.send(command(.statusRequest))
        await transport.disconnect()
        let result = try await untilEnd(of: stream, "frames")
        let device = await transport.device
        XCTAssertEqual(result.elements.map(\.data), [ReferenceWireFormat.encodeStatus(device.status)!])
        XCTAssertEqual(device.heldRecords, [records[1]])
    }

    func testAnInvalidConfigurationIsRejected() throws {
        let device = try XCTUnwrap(SimulatedDevice(configuration: SimulationConfiguration(), seed: 1))
        var tooWide = FaultConfiguration()
        tooWide.chunkLength = 1 ... 237
        var tooNarrow = FaultConfiguration()
        tooNarrow.chunkLength = 8 ... 8
        var negativeDelay = FaultConfiguration()
        negativeDelay.delayNanoseconds = -1 ... 1
        for faults in [tooWide, tooNarrow, negativeDelay] {
            XCTAssertNil(SimulatedTransport(device: device, faults: faults, seed: 1, sleeper: VirtualSleeper()))
        }
        XCTAssertNil(SimulatedTransport(device: device, seed: 1, sleeper: VirtualSleeper(), bufferLimit: 0))
        XCTAssertNil(SimulatedTransport(device: device, seed: 1, sleeper: VirtualSleeper(), logLimit: 0))
        var widest = FaultConfiguration()
        widest.chunkLength = 13 ... 236
        XCTAssertNotNil(SimulatedTransport(device: device, faults: widest, seed: 1, sleeper: VirtualSleeper()))
    }

    // MARK: - Fragmentation and faults

    func testFragmentsFollowTheChunkLengthsAndReassemble() async throws {
        var faults = FaultConfiguration()
        faults.chunkLength = 16 ... 32
        let transport = try makeTransport(faults: faults)
        let records = await transport.generate(10)
        let (frames, _) = try await resumeAll(transport, records: 0)
        XCTAssertGreaterThan(frames.count, records.count)
        XCTAssertTrue(frames.allSatisfy { $0.count <= 8 + 32 })
        let device = await transport.device
        XCTAssertEqual(receive(frames, boot: device.bootID), records.map(WireEvent.record))
    }

    func testTheSameSeedMeetsTheSameFaults() async throws {
        var faults = FaultConfiguration()
        faults.chunkLength = 16 ... 32
        faults.drop = 0.2
        faults.duplicate = 0.2
        faults.reorder = 0.2
        faults.corrupt = 0.2
        let first = try await resumeAll(makeTransport(faults: faults), records: 20).frames
        let second = try await resumeAll(makeTransport(faults: faults), records: 20).frames
        let other = try await resumeAll(makeTransport(seed: 2, faults: faults), records: 20).frames
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, other)
    }

    func testDroppedDuplicatedAndReorderedFrames() async throws {
        let clean = try await resumeAll(makeTransport(), records: 4).frames
        XCTAssertEqual(clean.count, 4)

        var drop = FaultConfiguration()
        drop.drop = 1
        let dropped = try await resumeAll(makeTransport(faults: drop), records: 4)
        XCTAssertEqual(dropped.frames, [])
        XCTAssertNil(dropped.error)

        var duplicate = FaultConfiguration()
        duplicate.duplicate = 1
        let duplicated = try await resumeAll(makeTransport(faults: duplicate), records: 4).frames
        XCTAssertEqual(duplicated, clean.flatMap { [$0, $0] })

        var reorder = FaultConfiguration()
        reorder.reorder = 1
        let reordered = try await resumeAll(makeTransport(faults: reorder), records: 4).frames
        XCTAssertEqual(reordered, [clean[1], clean[0], clean[3], clean[2]])
    }

    func testCorruptedRecordsFailTheirChecksum() async throws {
        var faults = FaultConfiguration()
        faults.chunkLength = 16 ... 32
        faults.corrupt = 1
        let transport = try makeTransport(faults: faults)
        let (frames, _) = try await resumeAll(transport, records: 3)
        let device = await transport.device
        XCTAssertEqual(receive(frames, boot: device.bootID), Array(repeating: .resyncNeeded(.checksumMismatch), count: 3))
    }

    func testADisconnectFaultEndsTheLinkBeforeTheFrame() async throws {
        var faults = FaultConfiguration()
        faults.disconnect = 1
        let transport = try makeTransport(faults: faults)
        let result = try await resumeAll(transport, records: 2)
        XCTAssertEqual(result.frames, [])
        XCTAssertEqual(result.error as? TransportError, .connectionLost)
    }

    func testDroppedCommandsNeverReachTheDevice() async throws {
        var faults = FaultConfiguration()
        faults.commandDrop = 1
        let transport = try makeTransport(faults: faults)
        let result = try await resumeAll(transport, records: 2)
        XCTAssertEqual(result.frames, [])
        let dropped = await transport.droppedCommands
        XCTAssertEqual(dropped, [.resume(after: nil)])
    }

    func testConnectFailures() async throws {
        var faults = FaultConfiguration()
        faults.connectFailure = 1
        let transport = try makeTransport(faults: faults)
        await assertTransportError(.connectionFailed) { _ = try await transport.connect(to: transport.peripheral) }
    }

    func testDelayedFramesArriveOnlyWhenVirtualTimeReachesThem() async throws {
        var faults = FaultConfiguration()
        faults.delay = 1
        faults.delayNanoseconds = 10 ... 10
        let sleeper = VirtualSleeper()
        let transport = try makeTransport(faults: faults, sleeper: sleeper)
        let records = await transport.generate(3)
        let stream = try await transport.connect(to: transport.peripheral)
        try await transport.send(command(.resume(after: nil)))
        try await bounded("delay pending") {
            while await sleeper.pendingDeadlines != [10] { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        await sleeper.advance(by: 9)
        let waiting = await sleeper.pendingDeadlines
        XCTAssertEqual(waiting, [10])

        await sleeper.advance(by: 1)
        let late = try await take(3, from: stream, "delayed frames")
        let device = await transport.device
        XCTAssertEqual(receive(late.map(\.data), boot: device.bootID), records.map(WireEvent.record))
        await transport.disconnect()
    }
}

private func assertTransportError(
    _ expected: TransportError,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        XCTFail("expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? TransportError, expected, file: file, line: line)
    }
}
