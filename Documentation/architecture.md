# Architecture

Implementation plan for the iOS BLE Sync SDK. Requirements come from the assignment. BLE protocol details the assignment does not define are listed as open assumptions in the last section.

## Requirements

From the assignment:

- Swift 5.9+, iOS 15+, Swift Package, no third-party dependencies.
- Small public API with no CoreBluetooth types; CoreBluetooth hidden behind an internal protocol.
- Discovery, connection, reconnection with retry/backoff, BLE notifications.
- Fragment reassembly, CRC validation, acknowledgements, sync resume after disconnect.
- Records contain Record ID, Boot ID, timestamp, record type, payload, and CRC.
- Persist records before ACK. No duplicate, missing, or out-of-order records.
- Detect and report records lost because the device buffer was overwritten.
- Deliver records through an `AsyncSequence` with backpressure.
- Swift concurrency, thread and lifecycle safety, logging without health data or identifiers.
- Deterministic headless simulator, comprehensive tests, CLI demo, README.

## Structure

Layered design: the public API calls the sync engine, which uses pure protocol logic and reaches the outside world only through four small internal protocols. The SDK has no UI dependency.

```
Sources/
├── BLESyncSDK/
│   ├── API/          BLESyncClient, SyncConfiguration, DeviceBinding
│   ├── Models/       Public value types: records, items, devices, state, errors
│   ├── Wire/         ReferenceWireFormat, WireReceiver, Reassembler, Sequencer
│   ├── Sync/         SyncEngine, SyncItems, ItemDelivery, ReconnectPolicy
│   ├── Persistence/  RecordStore, FileRecordStore, LogFormat
│   ├── Transport/    BLETransport, CoreBluetoothTransport, CoreBluetoothCentral
│   └── Support/      CRC32, Sleeper, LogSink
├── BLESyncSimulator/ SimulatedDevice, SimulatedTransport, VirtualSleeper, SeededRandomNumberGenerator
└── BLESyncDemo/      CLI demo
Tests/
└── BLESyncSDKTests/  Unit, store, engine, simulator, sweep and client tests
```

## Components

| Component | Kind | Responsibility |
|---|---|---|
| `BLESyncClient` | actor | Thin public entry point: discovery, start, stop, state, `items`; resumes intake and compacts as items are processed |
| `SyncItems` | struct (`AsyncSequence`) | Public consumer API: persisted records and loss markers in order, `markProcessed(through:)` |
| `SyncEngine` | actor | Owns sync state; runs the pipeline, reconnects, timeouts, cancellation |
| `ReferenceWireFormat`, `CRC32` | enums | Encode and decode frames, statuses and commands with bounds checks; never trap on bad input |
| `WireReceiver` | struct | Turns notifications into validated, ordered records using `Reassembler` and `Sequencer` |
| `Reassembler` | struct | Rebuild records from fragments with size and count limits |
| `Sequencer` | struct | Decide duplicate, next-in-order, out-of-order, or gap |
| `ReconnectPolicy` | struct | Capped exponential backoff without jitter |
| `FileRecordStore` | actor | Durable append-only log, crash recovery, cursors, compaction |
| `CoreBluetoothTransport`, `CoreBluetoothCentral` | final classes | The only CoreBluetooth code; maps it to bytes and events |
| `SimulatedDevice` | struct | Deterministic device used by tests and the CLI demo |

Internal protocols, each with a production and a test implementation:

| Protocol | Production | Tests |
|---|---|---|
| `BLETransport` | `CoreBluetoothTransport` | `SimulatedTransport` |
| `RecordStore` | `FileRecordStore` | `InMemoryRecordStore` |
| `Sleeper` | `Task.sleep` | `VirtualSleeper` (`Clock` needs iOS 16) |
| `LogSink` | `os.Logger` | Capturing sink that checks for leaked data |

Dependencies are passed through initializers: a public initializer with production defaults, and a `package` initializer for the simulator, CLI, and tests.

`CoreBluetoothTransport` runs all CoreBluetooth calls and callbacks on one private serial queue, which keeps notifications in order. It and `CoreBluetoothCentral` are the SDK's `@unchecked Sendable` types besides a lock-protected cancellation flag; their state is touched only on that queue, which the transport checks with `dispatchPrecondition`.

## Identifiers

Three separate types so they cannot be mixed up:

- `BLERecord.ID` — Boot ID + Record ID. Identifies a record and is used for deduplication. Records from different boots never collide.
- `StorePosition` — consecutive local number for each log entry. Orders consumer delivery and processed checkpoints. Never sent to the device.
- `DeviceCursor` — how far the device's data has been durably accounted for. The only value used in ACK and RESUME. Its encoding and cross-boot ordering are open (P4, P5).

## Record Data Flow

```
BLE notification
  → ReferenceWireFormat  decode fragment
  → Reassembler          complete record
  → CRC32                validate
  → Sequencer            drop duplicates, hold or reject out-of-order
  → RecordStore          durable commit → CommitReceipt
  → ACK                  receipt.deviceCursor
  → SyncItems            consumer reads from the store
```

## Persistence and ACK

- One append-only log file. Each entry carries a length and checksum, so a partially written entry is detected and cut off on recovery.
- A commit returns only after the entries are flushed with `F_FULLFSYNC`. If it fails, the batch is rolled back and nothing is acknowledged.
- The device cursor and processed cursor are rebuilt from log entries, so stored data and recovery state cannot disagree.
- **ACK and RESUME only use a cursor returned by a successful commit or by recovery.** They never advance beyond durably accounted progress. Because cross-boot cursor ordering is not yet defined, this is guaranteed by where the values come from, not by comparing cursors.
- After a crash, entries that were stored but not acknowledged are resent by the device and dropped as duplicates.

Consumer delivery:

- `SyncItems` reads small batches from the store on demand, so memory stays bounded regardless of consumer speed.
- Delivery is at-least-once. Duplicates are possible after a crash; apps should store records keyed by `record.id`.
- `markProcessed(through:)` advances only through a contiguous range of successfully processed items. Positions are consecutive and delivered in order; the store ignores positions already processed and rejects positions not yet delivered.
- One consumer at a time.

Backpressure:

- When unprocessed entries on disk reach a limit, the engine disconnects and reports `paused`, and resumes later with RESUME once the client sees half the backlog processed. Unacknowledged data stays on the device.
- Device-side credits or flow control are not assumed (P7).

## Reconnection and Recovery

```
1. On start, RecordStore.recover() returns the durable DeviceCursor D, or nil.
2. Connect, with exponential backoff on failure.
3. Read device status. If it reports overwritten data after D,
   commit a loss marker and move D to the reported end.        (P3)
4. If D exists: ACK(D), then RESUME(D).
   If D is nil: initial sync request; behaviour unresolved.     (P8)
5. Records at or before D are dropped as duplicates.
```

ACK and RESUME are separate: ACK says data is stored, RESUME asks for more. RESUME is not treated as an ACK. With a nil cursor no ACK is sent and no starting cursor is invented.

Missing fragments or records, timeouts, and out-of-order data trigger RESUME(D). Records are reported lost only when the device reports them overwritten. A new Boot ID discards partial reassembly.

The transport event buffer is bounded. Notifications dropped when it is full are counted and recovered with RESUME(D).

## Simulator and Testing

`SimulatedDevice` runs in-process and generates records from a seed, following P3 and P9-P15. `SimulatedTransport` implements `BLETransport` over it; `FaultConfiguration` sets fragment sizes and injects dropped, duplicated, reordered or delayed frames, CRC errors, disconnects, failed connects and dropped commands. Reboots and circular-buffer overwrites come from the device. Each fault decision is seeded by the identity of the frame, command or connect it applies to, so a seed meets the same faults however tasks interleave.

Determinism:

- Time is controlled by `VirtualSleeper`.
- Randomness comes from an injected `SeededRandomNumberGenerator`; `SystemRandomNumberGenerator` cannot be seeded.
- No behaviour depends on `Set` or `Dictionary` order.

Tests (XCTest):

| Level | Covers |
|---|---|
| Unit | Models, codec, CRC, reassembly, sequencing, backoff, malformed input |
| Store | Crash during write (truncate the log at every byte and recover); write and flush failures via an internal fault hook |
| Engine | No ACK when commit fails, reconnect, resume, backoff |
| Integration | The engine and file store against the simulated device: each fault, reboots, crashes, reinstalls, backups, and buffer overwrites while disconnected and while connected and streaming, within one boot and across a reboot |
| Sweeps | Seeded scenarios under five fault profiles, each checked by the harness's invariant checker against the records the device generated and overwrote; opt-in larger sweeps and a soak test with bounded storage and logs |
| Client | `BLESyncClient` end to end through its `package` initializer: discovery, start and stop, states, consumer delivery, loss reports, reinstall, backpressure |

`BLESyncDemo` runs the client against the simulator from the command line. [simulator.md](simulator.md) describes the simulator, the checker, the sweep and soak settings, and how to replay a seed.

`CoreBluetoothTransport` is checked manually on hardware.

## Open Protocol Assumptions

The assignment does not define the BLE wire protocol. These are working assumptions, not confirmed device behaviour:

| ID | Assumption |
|---|---|
| P1 | The device can resend everything after a given cursor (RESUME). |
| P2 | ACK write type (with or without response); correctness does not depend on it. |
| P3 | The device reports which records were overwritten. The reference status reports, for the boot it describes, the last sequence overwritten before it was acknowledged: in flag 1 alongside the range still held (0 if none), and as a tombstone in flag 2. Records missing below the oldest held and not reported overwritten are taken as acknowledged, possibly before a reinstall or backup restore, or by another phone, and are never reported lost. The flag 1 field is a provisional reference layout; it needs firmware support that has not been confirmed. |
| P4 | How records and cursors are ordered across a Boot ID change. |
| P5 | Field sizes, the device CRC algorithm, and timestamp units. |
| P6 | ACK is cumulative and repeatable; RESUME does not free device storage. |
| P7 | Device-side flow control such as credits. Not required by the design. |
| P8 | How the first sync, with no stored cursor, is requested. The reference format sends RESUME with no cursor and no ACK. A first sync, like a stale cursor after a backup restore, takes whatever the device still holds and reports loss only as the device reports it. |
| P9 | When every unacknowledged record of a boot is overwritten, the device keeps a tombstone (status flag 2, the boot's last lost sequence) until it is acknowledged. The simulator keeps any number of tombstones; a device needs a fixed capacity and an overflow policy, because a dropped tombstone is loss the phone cannot detect. |
| P10 | Record IDs start at 1 in every boot and increase by 1; sequence 0 is invalid in records, statuses and cursors. Boot IDs are never reused. |
| P11 | A status describes the oldest boot that still has unacknowledged history: none (flag 0), the range still held with the last overwritten sequence, or 0 (flag 1), or a tombstone (flag 2). Once that boot is fully acknowledged, the device sends the next boot's status without being asked. |
| P12 | ACK applies only to the boot in the current status, only up to its last sequence, and never moves backward. Only an ACK of a tombstone's boot and last sequence clears it; RESUME never does. The device keeps a flag 1 `overwrittenThrough` until it receives a cumulative ACK for that boot at or beyond it, then clears it to 0, so a later install is not told of the same overwrite again. The SDK commits its loss marker before sending that ACK. A RESUME for a boot the device no longer holds gets no response. |
| P13 | When storage is full, the device overwrites the oldest unacknowledged record across all boots. |
| P14 | The device tolerates a status request once per poll interval while connected, including while idle, and repeated ACK and RESUME for the same cursor. The power and radio cost of this on hardware is unknown. |
| P15 | After a RESUME, the device sends the held records of the status boot after the cursor, then sends records it generates later for that boot as they are created, until the link drops. A reboot keeps every boot's unacknowledged records. The simulator also counts its buffer in records, not bytes, which changes when an overwrite happens but not how it is reported. |
