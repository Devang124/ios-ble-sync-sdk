# ios-ble-sync-sdk

A lightweight, reliable iOS BLE Sync SDK with fragmented data reassembly, CRC validation, durable persistence, acknowledgements, and resumable synchronization.

## Objective

Build an SDK that syncs health records from a BLE wearable to an iOS app without loss, duplication, or reordering. Records are persisted before being acknowledged, and sync resumes after disconnects and device reboots. A deterministic, headless device simulator allows the SDK to be tested without hardware.

## Technology Stack

- Swift 5.9+
- iOS 15.0+
- Swift Package Manager
- XCTest
- No third-party dependencies

## Status

The SDK syncs through `BLESyncClient`: Core Bluetooth transport, fragment reassembly with CRC checks, an append-only file store that commits each record before it is acknowledged, resumable sync across disconnects and reboots, loss reports when the device reports overwritten records, and backpressure.

The device protocol is a reference format whose open points are listed as provisional assumptions in [Documentation/architecture.md](Documentation/architecture.md). It has not been checked against real firmware, so compatibility with a particular wearable is not claimed.

## Getting Started

The SDK targets iOS. The test suite and the demo run on macOS through Swift Package Manager.

```bash
swift build
swift test
```

## Public API Example

```swift
let client = try BLESyncClient(configuration: SyncConfiguration(
    serviceUUID: service,
    notifyCharacteristicUUID: notify,
    writeCharacteristicUUID: write
))

// For brevity this starts the first device found; a real app lets the user choose.
for try await device in client.discoverDevices() {
    try await client.start(device: device)
    break
}

// Consume in a long-lived task: the sequence waits for new items until the task is cancelled.
let consumer = Task {
    let items = client.items

    for try await item in items {
        switch item.content {
        case let .record(record):
            handle(record)
        case let .recordsLost(report):
            handleLoss(report)
        }

        try await items.markProcessed(through: item)
    }
}

// When syncing should end:
consumer.cancel()
await client.stop()
```

Here, `handle(_:)` and `handleLoss(_:)` represent application-defined handling functions.

## Simulator and Demo

A deterministic simulated device and link run the real client, engine, and store without hardware.

```bash
swift run BLESyncDemo              # default seed (1)
swift run BLESyncDemo --seed 42    # another seed
```

A fixed seed reproduces the same records, faults, and outcomes. Command counts and reconnects in the summary can vary slightly between runs because tasks interleave with virtual time differently.

The demo runs three scenarios and exits with a non-zero status if any check fails:

1. **Normal synchronization:** Records are generated, synchronized, persisted, and acknowledged, including records streamed live while connected.
2. **Recovery:** Dropped, duplicated, reordered, corrupted, and delayed frames, a link loss, and a device reboot. Every record is delivered once, in order.
3. **Data loss:** A circular-buffer overwrite is reported to the consumer, and the loss report is persisted before the acknowledgement that clears it.

Seeded sweeps and the soak test are opt-in:

```bash
# Larger scenario sweep (seeds 1-100, five fault profiles each)
BLESYNC_SIM_SEEDS=100 swift test --filter ScenarioSweepTests/testSeededScenariosKeepEveryInvariant

# Replay one failing seed reported by a sweep
BLESYNC_SIM_SEEDS=19-19 swift test --filter ScenarioSweepTests/testSeededScenariosKeepEveryInvariant

# Soak test over 20,000 records
BLESYNC_SIM_SOAK=20000 swift test --filter ScenarioSweepTests/testSoakKeepsStorageAndLogsBounded
```

See [Documentation/simulator.md](Documentation/simulator.md) for configuration, determinism, the invariant checker, replaying a failing seed, and what the simulator does not model.

## Testing and Validation

At the M8c milestone:

- 453 tests pass; the soak test is skipped unless `BLESYNC_SIM_SOAK` is set.
- A clean build with strict concurrency checking and warnings as errors passes the full suite:

  ```bash
  swift build --build-tests -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
  ```

- The release build has no warnings.
- An extended seeded sweep covered 460 scenarios and 13,047 generated records with no invariant violations.
- A 10,000-record soak test kept the pending backlog within its limit and the store small after each compaction.
- Mutation testing during development caught every introduced mutation, after one test was added for a survivor. The mutation scripts are not part of the repository.
- The CLI demo passes for seeds 1–10.

The demo and simulator validate SDK behavior against an in-process simulated device. They do not establish compatibility with a particular physical wearable or its firmware.
