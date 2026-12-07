//
//  BLETransport.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Hardware-independent BLE link. Implementations: CoreBluetooth (production) and the simulator.
/// One active connection at a time. Streams finish only with `TransportError`.
package protocol BLETransport: Sendable {
    /// Scans while the stream is consumed. Finishing or cancelling iteration stops the scan.
    /// Starting a new discovery finishes the previous discovery stream normally.
    func discoverDevices() -> AsyncThrowingStream<BLEDevice, Error>

    /// Returns when the link is ready, with the notification stream for this connection.
    /// The stream ends normally after `disconnect()` and throws `.connectionLost` on unexpected loss, or
    /// `.bluetoothUnavailable(reason)` when Bluetooth turns off or loses authorization.
    /// Cancelling the stream's consumer does not disconnect; the caller must call `disconnect()`.
    /// Cancelling the calling task throws `CancellationError` and cancels the pending connection.
    ///
    /// Buffering must be bounded: the stream holds at most a fixed, implementation-chosen number of
    /// notifications (`.bufferingOldest`). A notification arriving while the buffer is full is
    /// discarded and counted; the count is attached to the next buffered notification as
    /// `droppedBefore` and then reset. This reports link-side overflow only, never device data loss.
    func connect(to device: BLEDevice) async throws -> AsyncThrowingStream<TransportNotification, Error>

    /// Hands bytes to the link, one command per write and in call order. Success means the link accepted
    /// them: for a write with response the peripheral's ATT layer confirmed it, for a write without response
    /// CoreBluetooth only accepted it for transmission. Neither means the peripheral processed the command;
    /// only the protocol's own responses confirm synchronization. After cancellation or a lost link, bytes
    /// already handed over may or may not arrive. Throws `.commandTooLong`, without writing, if `data`
    /// does not fit one write.
    func send(_ data: Data) async throws

    /// Ends the current connection or connection attempt. Idempotent. Returns once the link reports the
    /// disconnect, Bluetooth stops being available, or a bounded timeout passes.
    func disconnect() async
}

package struct TransportNotification: Sendable, Equatable {
    package let data: Data
    /// Notifications of this connection discarded by the transport's bounded buffer since the
    /// previously delivered one. Drops after the last delivered notification are not observable here.
    /// Not device-side record loss, and never used for correctness decisions.
    package let droppedBefore: Int

    package init(data: Data, droppedBefore: Int) {
        self.data = data
        self.droppedBefore = droppedBefore
    }
}

package enum TransportError: Error, Equatable, Sendable {
    case bluetoothUnavailable(SyncError.BluetoothUnavailableReason)
    case alreadyConnected
    case notConnected
    case connectionFailed
    case connectionLost
    case disconnectRequested
    /// The command is longer than one write on this connection allows.
    case commandTooLong
}
