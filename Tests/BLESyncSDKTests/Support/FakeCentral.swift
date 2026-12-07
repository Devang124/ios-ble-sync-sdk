//
//  FakeCentral.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest
@testable import BLESyncSDK

/// `CentralDriver` that records every call. Tests deliver events with `emit`, which runs them on the
/// transport's queue before returning. Optionally answers like a peripheral, always on a later queue turn.
final class FakeCentral: CentralDriver, @unchecked Sendable {
    enum Call: Equatable {
        case scan
        case stopScan
        case connect(UUID)
        case cancel(UUID)
        case discoverService(UUID)
        case discoverCharacteristics(UUID)
        case enableNotifications(UUID)
        case write(Data, WriteType)
    }

    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var handler: (@Sendable (CentralEvent) -> Void)?
    private var recorded: [Call] = []
    private var createdCount = 0
    private var currentState: CentralState
    private var knownPeripherals: Set<UUID> = []
    private var writeLimit = 512
    private var canSend = true
    private var busyAfter: Int?
    private var peripheralSimulation = Simulation()

    /// Answers the transport like a peripheral would. Off by default.
    struct Simulation {
        var completesSetup = false
        var writeType = WriteType.withResponse
        var acknowledgesWrites = false
        var acknowledgesDisconnects = false
        var responder: (@Sendable (Data) -> [Data])?
    }

    init(state: CentralState = .poweredOn) {
        currentState = state
    }

    var makeDriver: CoreBluetoothTransport.MakeDriver {
        { [self] queue, handler in
            locked {
                createdCount += 1
                self.queue = queue
                self.handler = handler
            }
            return self
        }
    }

    var calls: [Call] { locked { recorded } }
    var created: Int { locked { createdCount } }
    var writes: [Data] {
        calls.compactMap {
            if case let .write(data, _) = $0 { return data }
            return nil
        }
    }

    func count(_ call: Call) -> Int {
        calls.filter { $0 == call }.count
    }

    var known: Set<UUID> {
        get { locked { knownPeripherals } }
        set { locked { knownPeripherals = newValue } }
    }

    var maximumWriteLength: Int {
        get { locked { writeLimit } }
        set { locked { writeLimit = newValue } }
    }

    /// Whether CoreBluetooth would take another write without response. `emit(.readyToSendWithoutResponse)` sets it.
    var canSendWriteWithoutResponse: Bool {
        get { locked { canSend } }
        set { locked { canSend = newValue } }
    }

    /// After this many further writes without response, `canSendWriteWithoutResponse` turns false.
    var busyAfterWrites: Int? {
        get { locked { busyAfter } }
        set { locked { busyAfter = newValue } }
    }

    var simulation: Simulation {
        get { locked { peripheralSimulation } }
        set { locked { peripheralSimulation = newValue } }
    }

    /// Runs `event` on the transport's queue and returns once it has been handled.
    func emit(_ event: CentralEvent) {
        let (queue, handler) = locked { (self.queue, self.handler) }
        guard let queue, let handler else { return XCTFail("emit before the transport created its driver") }
        locked {
            switch event {
            case let .stateChanged(state): currentState = state
            case .readyToSendWithoutResponse: canSend = true
            default: break
            }
        }
        queue.sync { handler(event) }
    }

    /// Returns once everything already queued on the transport's queue has run.
    func flush() {
        locked { queue }?.sync {}
    }

    // MARK: - CentralDriver

    var state: CentralState { locked { currentState } }

    func scan() { record(.scan) }

    func stopScan() { record(.stopScan) }

    func knowsPeripheral(_ id: UUID) -> Bool { locked { knownPeripherals.contains(id) } }

    func connect(_ id: UUID) {
        record(.connect(id))
        if simulation.completesSetup { later(.connected(id)) }
    }

    func cancelConnection(_ id: UUID) {
        record(.cancel(id))
        if simulation.acknowledgesDisconnects { later(.disconnected(id)) }
    }

    func discoverService(_ id: UUID) {
        record(.discoverService(id))
        if simulation.completesSetup { later(.serviceDiscovered(id, found: true)) }
    }

    func discoverCharacteristics(_ id: UUID) {
        record(.discoverCharacteristics(id))
        let simulation = simulation
        if simulation.completesSetup {
            later(.characteristicsDiscovered(id, writeType: simulation.writeType, notifiable: true))
        }
    }

    func enableNotifications(_ id: UUID) {
        record(.enableNotifications(id))
        if simulation.completesSetup { later(.notificationsEnabled(id, true)) }
    }

    func write(_ data: Data, to id: UUID, type: WriteType) {
        record(.write(data, type))
        locked {
            guard type == .withoutResponse, let remaining = busyAfter else { return }
            busyAfter = remaining - 1
            if remaining <= 1 {
                canSend = false
                busyAfter = nil
            }
        }
        let simulation = simulation
        if type == .withResponse, simulation.acknowledgesWrites { later(.wrote(id, success: true)) }
        for frame in simulation.responder?(data) ?? [] {
            later(.valueUpdated(id, frame))
        }
    }

    func maximumWriteLength(for id: UUID, type: WriteType) -> Int { maximumWriteLength }

    func canSendWithoutResponse(_ id: UUID) -> Bool { canSendWriteWithoutResponse }

    // MARK: - Private

    private func record(_ call: Call) {
        locked { recorded.append(call) }
    }

    /// Delivers `event` on a later turn of the transport's queue, as CoreBluetooth would.
    private func later(_ event: CentralEvent) {
        let (queue, handler) = locked { (self.queue, self.handler) }
        guard let queue, let handler else { return }
        queue.async { handler(event) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
