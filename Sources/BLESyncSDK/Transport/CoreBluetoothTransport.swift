//
//  CoreBluetoothTransport.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// `BLETransport` over a `CentralDriver`. All state lives on one serial queue, which is also the driver's
/// callback queue. The driver, and with it `CBCentralManager`, is created on the first discovery or connect.
///
/// A peripheral whose connection this transport cancelled stays in `closing` until its disconnect callback
/// arrives or Bluetooth resets or becomes unavailable. No connection to it starts before then, so that
/// callback can only belong to the cancelled connection and is never delivered to a newer one.
///
/// Apple's CoreBluetooth documentation guarantees that after `centralManager(_:didDisconnectPeripheral:error:)`
/// executes, the peripheral's `CBPeripheralDelegate` receives no further method calls. The central and
/// peripheral delegates call back on this transport's serial queue, and `CoreBluetoothCentral` forwards each
/// callback synchronously to events handled on that queue, so no `CBPeripheralDelegate` callback of an ended
/// connection reaches the transport after its disconnect event. This requires `CBCentralManager`, the
/// peripheral delegate and the transport's event handling to share this one serial queue.
final class CoreBluetoothTransport: BLETransport, @unchecked Sendable {
    typealias MakeDriver = @Sendable (DispatchQueue, @escaping @Sendable (CentralEvent) -> Void) -> CentralDriver
    typealias Notifications = AsyncThrowingStream<TransportNotification, Error>

    private enum Phase {
        case waitingForPower
        case waitingForTeardown
        case connecting
        case discoveringService
        case discoveringCharacteristics
        case enablingNotifications
        case connected
    }

    private struct Write {
        let operation: UUID
        let data: Data
        var continuation: CheckedContinuation<Void, Error>?
    }

    /// The one connection or connection attempt.
    private final class Connection {
        let operation: UUID
        let peripheral: UUID
        var phase = Phase.waitingForPower
        var pendingConnect: CheckedContinuation<Notifications, Error>?
        var stream: Notifications?
        var notifications: Notifications.Continuation?
        var pendingDrops = 0
        var writeType = WriteType.withResponse
        var writes: [Write] = []
        /// A with-response write handed to the link; its caller may already have been resumed by cancellation.
        var inFlight: Write?

        init(operation: UUID, peripheral: UUID, pendingConnect: CheckedContinuation<Notifications, Error>) {
            self.operation = operation
            self.peripheral = peripheral
            self.pendingConnect = pendingConnect
        }

        /// Whether CoreBluetooth may hold a connection for this attempt.
        var hasLink: Bool { phase != .waitingForPower && phase != .waitingForTeardown }
    }

    private struct DisconnectWaiter {
        let peripheral: UUID
        let continuation: CheckedContinuation<Void, Never>
        let timeout: Task<Void, Never>
    }

    private let queue = DispatchQueue(label: "BLESyncSDK.CoreBluetoothTransport")
    private let sleeper: Sleeper
    private let log: LogSink
    private let bufferLimit: Int
    private let disconnectTimeoutNanoseconds: UInt64
    private let makeDriver: MakeDriver

    private var driver: CentralDriver?
    private var discovery: (operation: UUID, continuation: AsyncThrowingStream<BLEDevice, Error>.Continuation)?
    private var connection: Connection?
    private var closing: Set<UUID> = []
    private var disconnectWaiters: [UUID: DisconnectWaiter] = [:]

    init(
        configuration: SyncConfiguration,
        sleeper: Sleeper,
        log: LogSink,
        bufferLimit: Int = 256,
        disconnectTimeoutNanoseconds: UInt64 = 5_000_000_000,
        makeDriver: MakeDriver? = nil
    ) {
        self.sleeper = sleeper
        self.log = log
        self.bufferLimit = bufferLimit
        self.disconnectTimeoutNanoseconds = disconnectTimeoutNanoseconds
        self.makeDriver = makeDriver ?? { queue, handler in
            CoreBluetoothCentral(configuration: configuration, queue: queue, handler: handler)
        }
    }

    deinit {
        discovery?.continuation.finish()
        connection?.notifications?.finish(throwing: TransportError.connectionLost)
        guard let driver else { return }
        let scanning = discovery != nil
        let peripheral = connection.flatMap { $0.hasLink ? $0.peripheral : nil }
        queue.async {
            guard driver.state == .poweredOn else { return }
            if scanning { driver.stopScan() }
            if let peripheral { driver.cancelConnection(peripheral) }
        }
    }

    // MARK: - BLETransport

    func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        let operation = UUID()
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: BLEDevice.self,
            throwing: Error.self,
            bufferingPolicy: .bufferingNewest(64)
        )
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.endDiscovery(operation) }
        }
        queue.async { self.startDiscovery(operation, continuation) }
        return stream
    }

    func connect(to device: BLEDevice) async throws -> Notifications {
        try await perform { operation, continuation in
            self.startConnect(device.id, operation, continuation)
        } cancel: { operation in
            self.cancelConnect(operation)
        }
    }

    func send(_ data: Data) async throws {
        try await perform { operation, continuation in
            self.startWrite(data, operation, continuation)
        } cancel: { operation in
            self.cancelWrite(operation)
        }
    }

    func disconnect() async {
        let waiter = UUID()
        await withCheckedContinuation { continuation in
            queue.async { self.startDisconnect(waiter, continuation) }
        }
    }

    /// For tests: writes waiting for the link, not yet handed to it.
    var queuedWriteCount: Int {
        queue.sync { connection?.writes.count ?? 0 }
    }

    // MARK: - Operations

    /// Runs `start` on the queue with a continuation it must resume exactly once. If the task is cancelled,
    /// `cancel` runs on the queue after `start`, whichever happened first; it must ignore finished operations.
    private func perform<T: Sendable>(
        _ start: @escaping @Sendable (UUID, CheckedContinuation<T, Error>) -> Void,
        cancel: @escaping @Sendable (UUID) -> Void
    ) async throws -> T {
        let operation = UUID()
        let cancelled = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    start(operation, continuation)
                    if cancelled.isSet { cancel(operation) }
                }
            }
        } onCancel: {
            cancelled.set()
            queue.async { cancel(operation) }
        }
    }

    private func activeDriver() -> CentralDriver {
        if let driver { return driver }
        let driver = makeDriver(queue) { [weak self] event in self?.handle(event) }
        self.driver = driver
        return driver
    }

    // MARK: - Discovery

    private func startDiscovery(_ operation: UUID, _ continuation: AsyncThrowingStream<BLEDevice, Error>.Continuation) {
        dispatchPrecondition(condition: .onQueue(queue))
        discovery?.continuation.finish()
        discovery = (operation, continuation)
        let driver = activeDriver()
        if let reason = Self.unavailableReason(driver.state) {
            discovery = nil
            continuation.finish(throwing: TransportError.bluetoothUnavailable(reason))
        } else if driver.state == .poweredOn {
            driver.scan()
        }
    }

    private func endDiscovery(_ operation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard discovery?.operation == operation else { return }
        discovery = nil
        if driver?.state == .poweredOn {
            driver?.stopScan()
        }
    }

    // MARK: - Connection

    private func startConnect(_ peripheral: UUID, _ operation: UUID, _ continuation: CheckedContinuation<Notifications, Error>) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard connection == nil else {
            continuation.resume(throwing: TransportError.alreadyConnected)
            return
        }
        let connection = Connection(operation: operation, peripheral: peripheral, pendingConnect: continuation)
        self.connection = connection
        advance(connection, state: activeDriver().state)
    }

    /// Moves a waiting attempt on. The only place that starts a connection, and never to a peripheral in `closing`.
    private func advance(_ connection: Connection, state: CentralState) {
        guard !connection.hasLink, let driver else { return }
        if let reason = Self.unavailableReason(state) {
            end(connection, with: TransportError.bluetoothUnavailable(reason))
            return
        }
        guard state == .poweredOn else {
            connection.phase = .waitingForPower
            return
        }
        guard !closing.contains(connection.peripheral) else {
            if connection.phase != .waitingForTeardown {
                connection.phase = .waitingForTeardown
                driver.cancelConnection(connection.peripheral)
            }
            return
        }
        guard driver.knowsPeripheral(connection.peripheral) else {
            end(connection, with: TransportError.connectionFailed)
            return
        }
        connection.phase = .connecting
        driver.connect(connection.peripheral)
    }

    private func cancelConnect(_ operation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let connection, connection.operation == operation, connection.pendingConnect != nil else { return }
        if connection.hasLink {
            cancelLink(connection)
        }
        end(connection, with: CancellationError())
    }

    private func startDisconnect(_ waiter: UUID, _ continuation: CheckedContinuation<Void, Never>) {
        dispatchPrecondition(condition: .onQueue(queue))
        let peripheral: UUID?
        if let connection {
            peripheral = connection.hasLink ? connection.peripheral : nil
            if connection.hasLink {
                cancelLink(connection)
            }
            end(connection, with: TransportError.disconnectRequested, finishingStreamNormally: true)
        } else {
            peripheral = disconnectWaiters.values.first?.peripheral
        }
        guard let peripheral else {
            continuation.resume()
            return
        }
        let timeout = Task { [weak self, sleeper, disconnectTimeoutNanoseconds] in
            do {
                try await sleeper.sleep(nanoseconds: disconnectTimeoutNanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            self.queue.async { self.disconnectTimedOut(waiter) }
        }
        disconnectWaiters[waiter] = DisconnectWaiter(peripheral: peripheral, continuation: continuation, timeout: timeout)
    }

    /// Releases the caller only: the peripheral stays in `closing` until its disconnect callback.
    private func disconnectTimedOut(_ waiter: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let entry = disconnectWaiters.removeValue(forKey: waiter) else { return }
        log.log(.warning, .transport, "disconnect_timeout", [])
        entry.continuation.resume()
    }

    private func releaseDisconnectWaiters(where matches: (UUID) -> Bool) {
        for (id, waiter) in disconnectWaiters where matches(waiter.peripheral) {
            disconnectWaiters[id] = nil
            waiter.timeout.cancel()
            waiter.continuation.resume()
        }
    }

    /// Cancels the CoreBluetooth connection; the peripheral stays in `closing` until its disconnect callback.
    private func cancelLink(_ connection: Connection) {
        closing.insert(connection.peripheral)
        driver?.cancelConnection(connection.peripheral)
    }

    /// Ends the attempt or connection and resumes everything waiting on it. Issues no CoreBluetooth call.
    private func end(_ connection: Connection, with error: Error, finishingStreamNormally: Bool = false) {
        if self.connection === connection {
            self.connection = nil
        }
        connection.pendingConnect?.resume(throwing: error)
        connection.pendingConnect = nil
        connection.stream = nil
        if finishingStreamNormally {
            connection.notifications?.finish()
        } else {
            connection.notifications?.finish(throwing: error)
        }
        connection.notifications = nil
        for write in connection.writes {
            write.continuation?.resume(throwing: error)
        }
        connection.writes = []
        connection.inFlight?.continuation?.resume(throwing: error)
        connection.inFlight = nil
    }

    private func failSetup(_ connection: Connection) {
        cancelLink(connection)
        end(connection, with: TransportError.connectionFailed)
    }

    // MARK: - Events

    private func handle(_ event: CentralEvent) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch event {
        case let .stateChanged(state):
            stateChanged(state)
            return
        case let .discovered(device):
            discovery?.continuation.yield(device)
            return
        case let .disconnected(id):
            disconnected(id)
            return
        default:
            break
        }
        guard let id = event.peripheral else { return }
        guard !closing.contains(id) else {
            log.log(.debug, .transport, "late_callback_ignored", [])
            if case .connected = event {
                driver?.cancelConnection(id)
            }
            return
        }
        guard let connection, connection.peripheral == id else {
            log.log(.debug, .transport, "unexpected_callback_ignored", [])
            return
        }
        connectionEvent(event, connection)
    }

    private func connectionEvent(_ event: CentralEvent, _ connection: Connection) {
        let id = connection.peripheral
        switch (event, connection.phase) {
        case (.connected, .connecting):
            connection.phase = .discoveringService
            driver?.discoverService(id)
        case (.failedToConnect, .connecting):
            end(connection, with: TransportError.connectionFailed)
        case let (.serviceDiscovered(_, found), .discoveringService):
            guard found else { return failSetup(connection) }
            connection.phase = .discoveringCharacteristics
            driver?.discoverCharacteristics(id)
        case let (.characteristicsDiscovered(_, writeType, notifiable), .discoveringCharacteristics):
            guard let writeType, notifiable else { return failSetup(connection) }
            connection.writeType = writeType
            openStream(connection)
            connection.phase = .enablingNotifications
            driver?.enableNotifications(id)
        case let (.notificationsEnabled(_, enabled), .enablingNotifications):
            guard enabled, let stream = connection.stream else { return failSetup(connection) }
            connection.phase = .connected
            connection.stream = nil
            connection.pendingConnect?.resume(returning: stream)
            connection.pendingConnect = nil
        case let (.valueUpdated(_, data), .enablingNotifications), let (.valueUpdated(_, data), .connected):
            guard let data else {
                log.log(.warning, .transport, "notification_error", [])
                return
            }
            deliver(data, connection)
        case (.servicesInvalidated, .connected):
            cancelLink(connection)
            end(connection, with: TransportError.connectionLost)
        case (.servicesInvalidated, .discoveringCharacteristics), (.servicesInvalidated, .enablingNotifications):
            failSetup(connection)
        case let (.wrote(_, success), .connected):
            guard let write = connection.inFlight else { return }
            connection.inFlight = nil
            if success {
                write.continuation?.resume()
            } else {
                write.continuation?.resume(throwing: TransportError.connectionFailed)
            }
            drain(connection)
        case (.readyToSendWithoutResponse, .connected):
            drain(connection)
        default:
            log.log(.debug, .transport, "unexpected_callback_ignored", [])
        }
    }

    /// Resetting and unavailable states drop every CoreBluetooth connection without further callbacks.
    private func stateChanged(_ state: CentralState) {
        switch state {
        case .poweredOn:
            if discovery != nil {
                driver?.scan()
            }
            if let connection {
                advance(connection, state: state)
            }
            return
        case .unknown:
            return
        case .resetting, .poweredOff, .unauthorized, .unsupported:
            break
        }
        closing.removeAll()
        releaseDisconnectWaiters { _ in true }
        let reason = Self.unavailableReason(state)
        if let reason, let discovery {
            self.discovery = nil
            discovery.continuation.finish(throwing: TransportError.bluetoothUnavailable(reason))
        }
        guard let connection else { return }
        if let reason {
            end(connection, with: TransportError.bluetoothUnavailable(reason))
        } else if connection.phase == .connected {
            end(connection, with: TransportError.connectionLost)
        } else {
            connection.notifications?.finish()
            connection.notifications = nil
            connection.stream = nil
            connection.pendingDrops = 0
            connection.phase = .waitingForPower
        }
    }

    /// A callback for a peripheral in `closing` is that peripheral's teardown and nothing else.
    private func disconnected(_ id: UUID) {
        if closing.remove(id) != nil {
            releaseDisconnectWaiters { $0 == id }
            if let connection, connection.peripheral == id, connection.phase == .waitingForTeardown, let driver {
                advance(connection, state: driver.state)
            }
            return
        }
        guard let connection, connection.peripheral == id, connection.hasLink else {
            log.log(.debug, .transport, "unexpected_callback_ignored", [])
            return
        }
        end(connection, with: connection.phase == .connected ? TransportError.connectionLost : TransportError.connectionFailed)
    }

    // MARK: - Notifications

    private func openStream(_ connection: Connection) {
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: TransportNotification.self,
            throwing: Error.self,
            bufferingPolicy: .bufferingOldest(bufferLimit)
        )
        continuation.onTermination = { [weak self, operation = connection.operation] _ in
            guard let self else { return }
            self.queue.async { self.consumerLeft(operation) }
        }
        connection.stream = stream
        connection.notifications = continuation
        connection.pendingDrops = 0
    }

    /// The consumer stopped iterating. The connection stays up; later notifications are discarded.
    private func consumerLeft(_ operation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let connection, connection.operation == operation, connection.phase == .connected else { return }
        connection.notifications = nil
    }

    private func deliver(_ data: Data, _ connection: Connection) {
        guard let notifications = connection.notifications else { return }
        switch notifications.yield(TransportNotification(data: data, droppedBefore: connection.pendingDrops)) {
        case .enqueued:
            connection.pendingDrops = 0
        case .dropped:
            connection.pendingDrops += 1
        case .terminated:
            connection.notifications = nil
        @unknown default:
            break
        }
    }

    // MARK: - Writes

    private func startWrite(_ data: Data, _ operation: UUID, _ continuation: CheckedContinuation<Void, Error>) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let connection, connection.phase == .connected else {
            continuation.resume(throwing: TransportError.notConnected)
            return
        }
        connection.writes.append(Write(operation: operation, data: data, continuation: continuation))
        drain(connection)
    }

    /// A write not yet handed to the link is removed. A with-response write in flight resumes its caller
    /// now but keeps the link busy until its callback, so later writes stay in order.
    private func cancelWrite(_ operation: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let connection else { return }
        if let index = connection.writes.firstIndex(where: { $0.operation == operation }) {
            connection.writes.remove(at: index).continuation?.resume(throwing: CancellationError())
        } else if connection.inFlight?.operation == operation, let continuation = connection.inFlight?.continuation {
            connection.inFlight?.continuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Hands queued writes to the link in order. A with-response write holds the link until its callback;
    /// a write without response waits at the head while CoreBluetooth cannot take more.
    private func drain(_ connection: Connection) {
        guard connection.phase == .connected, let driver else { return }
        let id = connection.peripheral
        while connection.inFlight == nil, let write = connection.writes.first {
            guard write.data.count <= driver.maximumWriteLength(for: id, type: connection.writeType) else {
                connection.writes.removeFirst()
                write.continuation?.resume(throwing: TransportError.commandTooLong)
                continue
            }
            switch connection.writeType {
            case .withResponse:
                connection.writes.removeFirst()
                connection.inFlight = write
                driver.write(write.data, to: id, type: .withResponse)
            case .withoutResponse:
                guard driver.canSendWithoutResponse(id) else { return }
                connection.writes.removeFirst()
                driver.write(write.data, to: id, type: .withoutResponse)
                write.continuation?.resume()
            }
        }
    }

    private static func unavailableReason(_ state: CentralState) -> SyncError.BluetoothUnavailableReason? {
        switch state {
        case .poweredOff: return .poweredOff
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        case .unknown, .resetting, .poweredOn: return nil
        }
    }
}

private extension CentralEvent {
    var peripheral: UUID? {
        switch self {
        case .stateChanged, .discovered:
            return nil
        case let .connected(id), let .failedToConnect(id), let .disconnected(id), let .serviceDiscovered(id, _),
             let .characteristicsDiscovered(id, _, _), let .notificationsEnabled(id, _), let .valueUpdated(id, _),
             let .servicesInvalidated(id), let .wrote(id, _), let .readyToSendWithoutResponse(id):
            return id
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
