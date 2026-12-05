//
//  ScriptedTransport.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
@testable import BLESyncSDK

/// Test transport that records one timeline of connects, decoded commands, disconnects and
/// commits noted by the store. Follows the bounded-buffer contract of `BLETransport`.
actor ScriptedTransport: BLETransport {
    enum Event: Equatable {
        case connect
        case send(DeviceCommand)
        case disconnect
        case commit
    }

    enum ConnectResult {
        case succeed
        case fail(TransportError)
        /// Waits until `disconnect()`, like a CoreBluetooth connect that never times out.
        case hang
    }

    private(set) var events: [Event] = []
    private var connectResults: [ConnectResult] = []
    private var sendFailure: TransportError?
    private var responder: (@Sendable (DeviceCommand) -> [Data])?
    private var continuation: AsyncThrowingStream<TransportNotification, Error>.Continuation?
    private var pendingConnect: CheckedContinuation<Void, Error>?
    private var dropped = 0
    private let bufferLimit: Int
    private var discovered: [BLEDevice] = []
    private var discoveryError: TransportError?
    /// Yields each time a discovery stream ends, which stops its scan.
    nonisolated let scanStops: AsyncStream<Void>
    private let scanStopContinuation: AsyncStream<Void>.Continuation

    init(bufferLimit: Int = 64) {
        self.bufferLimit = bufferLimit
        (scanStops, scanStopContinuation) = AsyncStream.makeStream()
    }

    var sends: [DeviceCommand] {
        events.compactMap {
            if case let .send(command) = $0 { return command }
            return nil
        }
    }

    var isConnected: Bool { continuation != nil }

    /// Results for the next connects, in order; connects succeed once the script is used up.
    func script(_ results: [ConnectResult]) {
        connectResults += results
    }

    func failNextSend(with error: TransportError) {
        sendFailure = error
    }

    /// Frames pushed to the stream right after each command the engine sends.
    func respond(_ responder: @escaping @Sendable (DeviceCommand) -> [Data]) {
        self.responder = responder
    }

    func note(_ event: Event) {
        events.append(event)
    }

    /// Counts notifications as discarded by the link, as if the buffer had been full.
    func drop(_ count: Int) {
        dropped += count
    }

    func push(_ data: Data) {
        guard let continuation else { return }
        switch continuation.yield(TransportNotification(data: data, droppedBefore: dropped)) {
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

    func finish(throwing error: TransportError) {
        continuation?.finish(throwing: error)
        continuation = nil
    }

    /// Devices the next scans report, then `error` if given; without one the scan stays open.
    func scriptDiscovery(_ devices: [BLEDevice], then error: TransportError? = nil) {
        discovered = devices
        discoveryError = error
    }

    nonisolated func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [scanStopContinuation] _ in scanStopContinuation.yield() }
            Task { await self.scan(into: continuation) }
        }
    }

    private func scan(into continuation: AsyncThrowingStream<BLEDevice, Error>.Continuation) {
        for device in discovered {
            continuation.yield(device)
        }
        if let discoveryError {
            continuation.finish(throwing: discoveryError)
        }
    }

    func connect(to device: BLEDevice) async throws -> AsyncThrowingStream<TransportNotification, Error> {
        events.append(.connect)
        guard continuation == nil, pendingConnect == nil else { throw TransportError.alreadyConnected }
        let result = connectResults.isEmpty ? .succeed : connectResults.removeFirst()
        switch result {
        case .succeed:
            break
        case let .fail(error):
            throw error
        case .hang:
            try await withCheckedThrowingContinuation { pendingConnect = $0 }
        }
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: TransportNotification.self,
            bufferingPolicy: .bufferingOldest(bufferLimit)
        )
        self.continuation = continuation
        dropped = 0
        return stream
    }

    func send(_ data: Data) async throws {
        guard let command = ReferenceWireFormat.decodeCommand(data) else { throw TransportError.connectionFailed }
        events.append(.send(command))
        guard continuation != nil else { throw TransportError.notConnected }
        if let sendFailure {
            self.sendFailure = nil
            throw sendFailure
        }
        for frame in responder?(command) ?? [] {
            push(frame)
        }
    }

    func disconnect() async {
        events.append(.disconnect)
        continuation?.finish()
        continuation = nil
        pendingConnect?.resume(throwing: TransportError.disconnectRequested)
        pendingConnect = nil
    }
}
