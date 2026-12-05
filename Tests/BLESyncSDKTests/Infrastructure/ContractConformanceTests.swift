//
//  ContractConformanceTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

private actor StubTransport: BLETransport {
    nonisolated func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func connect(to device: BLEDevice) async throws -> AsyncThrowingStream<TransportNotification, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func send(_ data: Data) async throws {}

    func disconnect() async {}
}

private struct StubSleeper: Sleeper {
    func sleep(nanoseconds: UInt64) async throws {}
}

private struct StubLogSink: LogSink {
    func log(_ level: LogLevel, _ category: LogCategory, _ event: StaticString, _ fields: [LogField]) {}
}

final class ContractConformanceTests: XCTestCase {
    func testContractsCanBeImplementedAndUsedAcrossTasks() async throws {
        let transport: any BLETransport = StubTransport()
        let sleeper: any Sleeper = StubSleeper()
        let logSink: any LogSink = StubLogSink()

        try await Task.detached {
            for try await _ in transport.discoverDevices() {}
            let notifications = try await transport.connect(to: BLEDevice(id: UUID(), name: nil))
            for try await _ in notifications {}
            try await transport.send(Data())
            await transport.disconnect()
            try await sleeper.sleep(nanoseconds: 0)
            logSink.log(.info, .transport, "connected", [LogField(key: "attempt", value: .int(1))])
        }.value
    }
}
