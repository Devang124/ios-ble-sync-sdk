//
//  VirtualSleeper.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK

/// `Sleeper` on a virtual clock that moves only when `advance` is called; it never reads wall-clock time.
/// A sleep ends once `now` reaches its deadline, `now` when the sleep started plus its duration.
/// `advance` resumes due sleeps in deadline order, and in start order for equal deadlines, but the
/// woken tasks then run concurrently. A woken task that sleeps again counts from the `now` it sees,
/// so chained sleeps are stepped through by advancing to each `nextDeadline` in turn.
package actor VirtualSleeper: Sleeper {
    package private(set) var now: UInt64 = 0
    private var sleepers: [UInt64: (deadline: UInt64, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var nextID: UInt64 = 0

    package init() {}

    /// Deadlines of the sleeps not yet ended, earliest first.
    package var pendingDeadlines: [UInt64] {
        due(through: .max).map { $0.deadline }
    }

    package var nextDeadline: UInt64? {
        pendingDeadlines.first
    }

    /// Returns at once for a zero duration. Throws `CancellationError` if the task is cancelled before
    /// or during the sleep.
    package func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        guard nanoseconds > 0 else { return }
        let id = nextID
        nextID += 1
        let (sum, overflow) = now.addingReportingOverflow(nanoseconds)
        let deadline: UInt64 = overflow ? .max : sum
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sleepers[id] = (deadline: deadline, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// Moves `now` forward by `nanoseconds`, ending every sleep that falls due.
    package func advance(by nanoseconds: UInt64) {
        let (time, overflow) = now.addingReportingOverflow(nanoseconds)
        advance(to: overflow ? .max : time)
    }

    /// Moves `now` to `time` and ends every sleep due by then. A `time` before `now` changes nothing.
    package func advance(to time: UInt64) {
        guard time >= now else { return }
        for sleeper in due(through: time) {
            sleepers[sleeper.id] = nil
            now = sleeper.deadline
            sleeper.continuation.resume()
        }
        now = time
    }

    private func due(through time: UInt64) -> [(id: UInt64, deadline: UInt64, continuation: CheckedContinuation<Void, Error>)] {
        sleepers
            .filter { $0.value.deadline <= time }
            .map { (id: $0.key, deadline: $0.value.deadline, continuation: $0.value.continuation) }
            .sorted { ($0.deadline, $0.id) < ($1.deadline, $1.id) }
    }

    private func cancel(_ id: UInt64) {
        sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }
}
