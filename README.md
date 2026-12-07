# ios-ble-sync-sdk
A lightweight, reliable iOS BLE Sync SDK with fragmented data reassembly, CRC validation, durable persistence, acknowledgements, and resumable synchronization.

## Objective

Build an SDK that syncs health records from a BLE wearable to an iOS app without loss,
duplication, or reordering. Records are persisted before being acknowledged, and sync resumes
after disconnects and device reboots. A deterministic, headless device simulator allows the SDK
to be tested without hardware.

## Technology Stack

- Swift 5.9+
- iOS 15.0+
- Swift Package Manager
- XCTest
- No third-party dependencies

## Status

The SDK syncs through `BLESyncClient`: Core Bluetooth transport, fragment reassembly with CRC checks,
an append-only file store that commits each record before it is acknowledged, resumable sync across
disconnects and reboots, loss reports when the device reports overwritten records, and backpressure.

The device protocol is a reference format whose open points are listed as provisional assumptions in
[Documentation/architecture.md](Documentation/architecture.md). It has not been checked against real
firmware, so compatibility with a particular wearable is not claimed.

## Getting Started

```bash
swift build
swift test
```

```swift
let client = try BLESyncClient(configuration: SyncConfiguration(
    serviceUUID: service, notifyCharacteristicUUID: notify, writeCharacteristicUUID: write))
for try await device in client.discoverDevices() { try await client.start(device: device); break }

let items = client.items
for try await item in items {
    switch item.content {
    case let .record(record): handle(record)
    case let .recordsLost(report): handleLoss(report)
    }
    try await items.markProcessed(through: item)
}
```

## Simulator and Demo

A deterministic simulated device and link run the real client, engine and store without hardware:

```bash
swift run BLESyncDemo                    # normal sync, recovery, and a reported data loss
swift run BLESyncDemo --seed 7
BLESYNC_SIM_SEEDS=100 swift test --filter ScenarioSweepTests   # larger seeded sweep
BLESYNC_SIM_SOAK=20000 swift test --filter ScenarioSweepTests  # soak test
```

See [Documentation/simulator.md](Documentation/simulator.md) for configuration, determinism, the
invariant checker, replaying a failing seed, and what the simulator does not model.
