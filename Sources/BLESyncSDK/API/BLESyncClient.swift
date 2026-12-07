//
//  BLESyncClient.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Syncs one device into one storage directory and delivers its records through `items`.
/// Call `stop()` when done; releasing a running client also stops it.
public actor BLESyncClient {
    private let configuration: SyncConfiguration
    private let transport: BLETransport
    private let store: RecordStore
    private let log: LogSink
    private let engine: SyncEngine
    private let delivery: ItemDelivery

    private var boundDevice: UUID?
    private var watcher: Task<Void, Never>?
    private var latest = SyncState.idle
    private var subscribers: [UUID: AsyncStream<SyncState>.Continuation] = [:]
    private var maintenanceRequested = false
    private var maintenance: Task<Void, Never>?
    /// Processed position at the last successful compaction.
    private var compactedThrough: UInt64 = 0

    /// Validates `configuration` before creating its storage directory. Bluetooth is not used until the
    /// first discovery or start. Throws `SyncError.invalidConfiguration` or `SyncError.persistenceFailed`.
    public init(configuration: SyncConfiguration) throws {
        let sleeper = TaskSleeper()
        let log = OSLogSink()
        try self.init(
            configuration: configuration,
            transport: CoreBluetoothTransport(configuration: configuration, sleeper: sleeper, log: log),
            store: FileRecordStore(directory: configuration.storageDirectory),
            sleeper: sleeper,
            log: log
        )
    }

    /// Uses `transport` and `sleeper` in place of Core Bluetooth and real time, for the simulator and demo.
    /// Throws as `init(configuration:)`; the service and characteristic UUIDs are not used.
    package init(configuration: SyncConfiguration, transport: BLETransport, sleeper: Sleeper) throws {
        try self.init(
            configuration: configuration,
            transport: transport,
            store: FileRecordStore(directory: configuration.storageDirectory),
            sleeper: sleeper,
            log: OSLogSink()
        )
    }

    /// Validates `configuration` before creating its storage directory.
    /// Throws `SyncError.invalidConfiguration` or `SyncError.persistenceFailed`.
    init(configuration: SyncConfiguration, transport: BLETransport, store: RecordStore, sleeper: Sleeper, log: LogSink) throws {
        guard configuration.isValid else { throw SyncError.invalidConfiguration }
        do {
            try FileManager.default.createDirectory(at: configuration.storageDirectory, withIntermediateDirectories: true)
        } catch {
            throw SyncError.persistenceFailed
        }
        let delivery = ItemDelivery(store: store)
        self.configuration = configuration
        self.transport = transport
        self.store = store
        self.log = log
        self.delivery = delivery
        engine = SyncEngine(
            transport: transport,
            store: store,
            sleeper: sleeper,
            log: log,
            configuration: SyncEngine.Configuration(maxPendingEntries: configuration.maxPendingItems),
            onItemsCommitted: { await delivery.itemsCommitted() }
        )
    }

    deinit {
        watcher?.cancel()
        for continuation in subscribers.values {
            continuation.finish()
        }
        Task { [engine] in await engine.stop() }
    }

    /// Scans while iterated; leaving the loop stops the scan. Throws `SyncError.bluetoothUnavailable`
    /// or `SyncError.connectionFailed`.
    public nonisolated func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error> {
        let devices = transport.discoverDevices()
        return AsyncThrowingStream { continuation in
            let scan = Task {
                do {
                    for try await device in devices {
                        continuation.yield(device)
                    }
                    continuation.finish()
                } catch let TransportError.bluetoothUnavailable(reason) {
                    continuation.finish(throwing: SyncError.bluetoothUnavailable(reason))
                } catch {
                    continuation.finish(throwing: SyncError.connectionFailed)
                }
            }
            continuation.onTermination = { _ in scan.cancel() }
        }
    }

    /// Binds the storage directory to `device` on first use, then connects and syncs, reconnecting with
    /// backoff. Ignored while already running or paused. Throws `SyncError.deviceMismatch` if the directory
    /// belongs to another device, or `SyncError.persistenceFailed` if the store cannot be opened, including
    /// when another client holds the directory. Connection problems are reported through `state`.
    public func start(device: BLEDevice) async throws {
        if boundDevice == nil {
            do {
                _ = try await store.recover()
            } catch {
                throw SyncError.persistenceFailed
            }
            try DeviceBinding.bind(device.id, in: configuration.storageDirectory)
            boundDevice = device.id
        }
        guard boundDevice == device.id else { throw SyncError.deviceMismatch }
        if watcher == nil {
            watcher = Task { [weak self, states = engine.states] in
                for await state in states {
                    await self?.received(state)
                }
            }
        }
        await engine.start(device: device)
    }

    /// Disconnects and returns once idle. Idempotent. Stored items stay readable through `items`.
    public func stop() async {
        await engine.stop()
    }

    public var state: SyncState {
        get async { await engine.state }
    }

    /// A new stream that yields the latest state first, then later changes. Intermediate states may be skipped.
    public var states: AsyncStream<SyncState> {
        let (stream, continuation) = AsyncStream.makeStream(of: SyncState.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in await self?.removeSubscriber(id) }
        }
        continuation.yield(latest)
        subscribers[id] = continuation
        return stream
    }

    /// Persisted records and loss markers, in order. One consumer at a time.
    public nonisolated var items: SyncItems {
        SyncItems(delivery: delivery, onProcessed: { [weak self] in await self?.requestMaintenance() })
    }

    /// For tests: returns once no maintenance pass is running or queued.
    func maintenanceFinished() async {
        while let maintenance {
            await maintenance.value
        }
    }

    /// For tests.
    var subscriberCount: Int { subscribers.count }

    private func received(_ state: SyncState) {
        latest = state
        for (id, continuation) in subscribers {
            if case .terminated = continuation.yield(state) {
                subscribers[id] = nil
            }
        }
        if state == .paused {
            requestMaintenance()
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func requestMaintenance() {
        maintenanceRequested = true
        guard maintenance == nil else { return }
        maintenance = Task { [weak self] in await self?.runMaintenance() }
    }

    /// Resumes intake once the backlog is at most half full, and compacts after `maxPendingItems` more
    /// items have been processed. One pass at a time; a request made during a pass runs another.
    private func runMaintenance() async {
        while maintenanceRequested {
            maintenanceRequested = false
            let state: StoreState
            do {
                state = try await store.recover()
            } catch {
                log.log(.warning, .persistence, "maintenance_state_unavailable", [])
                continue
            }
            if state.pendingCount <= configuration.maxPendingItems / 2 {
                await engine.resumeIntake()
            }
            if let processed = state.processedThrough?.rawValue,
               processed - compactedThrough >= UInt64(configuration.maxPendingItems) {
                do {
                    try await store.compact()
                    compactedThrough = processed
                } catch {
                    log.log(.warning, .persistence, "compaction_failed", [])
                }
            }
        }
        maintenance = nil
    }
}
