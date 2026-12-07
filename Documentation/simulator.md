# Simulator

`BLESyncSimulator` replaces the wearable and the Bluetooth link with code that runs in-process, so the real `SyncEngine`, `FileRecordStore` and `BLESyncClient` can be tested without hardware. It is a `package` target: tests and `BLESyncDemo` use it; apps never see it.

The simulated device follows the provisional protocol assumptions P3 and P9-P15 in [architecture.md](architecture.md). They are simulator choices, not confirmed firmware behaviour, and passing simulator tests says nothing about compatibility with a real device.

## Parts

| Type | Role |
|---|---|
| `SimulatedDevice` | The device side of the reference protocol as a value: generates records, holds unacknowledged records of every boot in one buffer of `bufferCapacity` records, overwrites the oldest when full, answers status, ACK and RESUME, reboots with a new boot ID. Lists ignored commands and every record it overwrote (`overwrittenRecords`). |
| `SimulatedTransport` | `BLETransport` over a device. Fragments records, injects faults, buffers notifications up to `bufferLimit`. Logs commands, dropped commands and rejected writes, keeping the latest `logLimit` entries (all by default) and running totals. `blockFrames(true)` loses every frame while the link stays up. |
| `SimulationConfiguration` | Record types, payload lengths, timestamps, buffer capacity. |
| `FaultConfiguration` | Chunk lengths and per-frame, per-record, per-command and per-connect fault probabilities. |
| `VirtualSleeper` | Virtual time. Nothing waits for the wall clock; time moves only when a test or the demo advances it. |

## Configuring a run

```swift
var simulation = SimulationConfiguration()
simulation.bufferCapacity = 5               // overwrite after 5 unacknowledged records

var faults = FaultConfiguration()
faults.chunkLength = 16 ... 32              // fragment every record
faults.drop = 0.05                          // per frame
faults.duplicate = 0.05
faults.reorder = 0.05
faults.corrupt = 0.05                       // per record: CRC fails
faults.delay = 0.05                         // per frame, held for delayNanoseconds of virtual time
faults.disconnect = 0.01                    // per frame: link lost before it
faults.connectFailure = 0.1                 // per connect
faults.commandDrop = 0.05                   // per command: accepted, never reaches the device

let sleeper = VirtualSleeper()
let device = SimulatedDevice(configuration: simulation, seed: 7)!
let transport = SimulatedTransport(device: device, faults: faults, seed: 7, sleeper: sleeper)!
let client = try BLESyncClient(configuration: configuration, transport: transport, sleeper: sleeper)
```

Invalid configurations make the initializers return nil. Drive the device with `transport.generate(_:)`, `reboot()`, `loseLink()` and `blockFrames(_:)`, and move time with `sleeper.advance(to: sleeper.nextDeadline)` whenever the client has nothing left to do in real time. `driveVirtualTime` in the test support and `Run.drive` in the demo do this in a loop.

## Determinism

- Records and boot IDs come from the seed.
- Each fault decision comes from a generator seeded by the seed and the identity of what it applies to: a record's boot, sequence and transmission count, the status count, the command count or the connect count. The same seed meets the same faults on the same frames however tasks interleave.
- What is deterministic is the outcome: the records generated, which of them are overwritten, and what the store finally holds. The exact command timeline is not, because the engine's tasks interleave with virtual time differently from run to run.

## Invariant checker

`SimulationHarness.violations(settled:)` checks a whole run against what the device generated and overwrote, across every store lineage the run used (a reinstall or a restored backup starts a new lineage; the harness keeps what each held, including items already processed):

- every ACK named a cursor a commit or recovery had already made durable, and every write was a reference command;
- each lineage holds a record at most once, in generation order;
- a loss marker sits only in a gap holding records the device overwrote and that lineage never received, with no more markers than such records;
- every generated record was stored by some lineage, or was overwritten inside a marked gap;
- the store holds at most `maxPendingEntries` unprocessed entries;
- when settled, the device holds nothing unacknowledged and reports no overwrite.

`finish()` runs it at the end of every integration test.

Limitation: a loss marker carries only the last record before the loss, not the sequence it reports through, so the checker cannot tell a second report of the same overwrite from a report of a later one. It bounds markers by the overwritten records in their gap instead. The engine rules out repeated reports by construction (it records loss only past its durable cursor, which the marker's commit moves), and the integration tests check exact contents where a single report is expected.

## Sweeps, soak and measurements

`ScenarioSweepTests` draws ten steps per seed (generate, reboot, link loss, crash, reinstall, backup, restore, consume, compact) and runs them under five profiles: `clean`, `lossyLink`, `overwrites`, `lifecycle` and `everything`. The default suite runs seeds 1-8, 40 scenarios in about 15 seconds.

```bash
BLESYNC_SIM_SEEDS=100 swift test --filter ScenarioSweepTests/testSeededScenariosKeepEveryInvariant    # seeds 1-100
BLESYNC_SIM_SEEDS=9-100 swift test --filter ScenarioSweepTests/testSeededScenariosKeepEveryInvariant  # seeds 9-100
BLESYNC_SIM_SOAK=20000 swift test --filter ScenarioSweepTests/testSoakKeepsStorageAndLogsBounded      # 20,000 records
```

A failure names the seed, the profile and the steps, for example `seed 19 profile everything steps [crash, loseLink, generate(4), ...]`. Replay it with `BLESYNC_SIM_SEEDS=19-19`, which runs that seed under all five profiles.

The soak test sends records through a lossy link in rounds of 200, with reboots and link losses, a consumer that keeps up and compaction after every round. Each round it checks the unprocessed backlog against `maxPendingEntries`, the transport's command log against its limit, and the store's size after compaction against 64 KiB; at the end it runs the invariant checker.

With either variable set, the run prints real time per 1,000 records, virtual time per record and peak resident memory; the soak also prints the largest store size after compaction. These numbers are reports, not pass criteria: they depend on the machine.

## Demo

```bash
swift run BLESyncDemo            # seed 1
swift run BLESyncDemo --seed 7
```

The demo creates a `BLESyncClient` through its `package` initializer with a simulated transport, consumes `items` and marks them processed as an app would, and runs three scenarios: normal sync with live records, recovery through a lossy link with a link loss and a reboot, and a buffer overwrite reported as data loss. Every ACK the client writes is held until the consumer has received the item it names, which shows the item was persisted first. It prints each scenario's states, what the consumer received and its checks, then a summary, and exits with 1 if any check fails. Storage goes to a temporary directory removed at the end of each scenario.

## Not modelled

- Real radio timing, MTU negotiation, connection intervals and CoreBluetooth behaviour; `CoreBluetoothTransport` is checked on hardware.
- Byte-based device buffers (P15): the simulated buffer counts records.
- A fixed number of tombstones (P9): the simulator keeps any number.
- Power loss: a crash in the harness closes the store's files, but the operating system still has every write.
- Firmware that departs from the provisional assumptions, such as a device that never reports overwrites (flag 1 needs firmware support).
