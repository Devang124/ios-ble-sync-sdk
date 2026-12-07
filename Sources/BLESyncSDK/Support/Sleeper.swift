//
//  Sleeper.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

package protocol Sleeper: Sendable {
    /// Throws `CancellationError` if the task is cancelled before or during the sleep.
    func sleep(nanoseconds: UInt64) async throws
}
