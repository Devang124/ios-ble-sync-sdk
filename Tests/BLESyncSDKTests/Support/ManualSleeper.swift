//
//  ManualSleeper.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

@testable import BLESyncSDK

/// Sleeps until the test wakes it. Records every requested duration; cancellation ends a sleep at once.
actor ManualSleeper: Sleeper {
    private(set) var requests: [UInt64] = []
    private var sleepers: [Int: (duration: UInt64, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var nextID = 0

    var pending: [UInt64] { sleepers.keys.sorted().compactMap { sleepers[$0]?.duration } }

    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        requests.append(nanoseconds)
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers[id] = (nanoseconds, continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// Wakes every sleep of exactly `nanoseconds`.
    func wake(nanoseconds: UInt64) {
        for (id, sleeper) in sleepers where sleeper.duration == nanoseconds {
            sleepers[id] = nil
            sleeper.continuation.resume()
        }
    }

    private func cancel(_ id: Int) {
        sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}
