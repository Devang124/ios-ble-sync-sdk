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

Initial package setup. BLE sync functionality is not implemented yet.

## Getting Started

```bash
swift build
swift test
```
