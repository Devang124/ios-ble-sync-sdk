//
//  BoundedWait.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest

/// Thrown after a bounded wait has recorded its own timeout failure.
struct BoundedWaitTimeout: Error {}

/// Awaits `task` for at most `timeout` seconds. On timeout, records a failure naming `operation`, cancels
/// `task` and throws `BoundedWaitTimeout`. The timer never delays a result that arrives in time.
func bounded<T: Sendable, Failure: Error>(
    _ operation: String,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ task: Task<T, Failure>
) async throws -> T {
    let result = await withCheckedContinuation { continuation in
        let race = Race<Result<T, Failure>>(continuation)
        Task { race.finish(await task.result) }
        race.setTimer(Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                return
            }
            race.finish(nil)
        })
    }
    guard let result else {
        XCTFail("timed out awaiting \(operation)", file: file, line: line)
        task.cancel()
        throw BoundedWaitTimeout()
    }
    return try result.get()
}

/// Runs `body` in a task and awaits it for at most `timeout` seconds.
func bounded<T: Sendable>(
    _ operation: String,
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await bounded(operation, timeout: timeout, file: file, line: line, Task { try await body() })
}

/// The next `count` elements of `stream`, within the time limit.
func take<T: Sendable>(
    _ count: Int,
    from stream: AsyncThrowingStream<T, Error>,
    _ operation: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> [T] {
    try await bounded(operation, file: file, line: line) {
        var iterator = stream.makeAsyncIterator()
        var elements: [T] = []
        while elements.count < count, let element = try await iterator.next() {
            elements.append(element)
        }
        return elements
    }
}

/// Every remaining element of `stream` and the error it ended with, if any, within the time limit.
func untilEnd<T: Sendable>(
    of stream: AsyncThrowingStream<T, Error>,
    _ operation: String,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> (elements: [T], error: Error?) {
    try await bounded(operation, file: file, line: line) {
        var elements: [T] = []
        do {
            for try await element in stream {
                elements.append(element)
            }
            return (elements, nil)
        } catch {
            return (elements, error)
        }
    }
}

/// Resumes its continuation once, with a result or with nil on timeout, and stops the timer.
private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func setTimer(_ timer: Task<Void, Never>) {
        lock.lock()
        let finished = continuation == nil
        if !finished {
            self.timer = timer
        }
        lock.unlock()
        if finished {
            timer.cancel()
        }
    }

    func finish(_ value: T?) {
        lock.lock()
        let continuation = continuation
        let timer = timer
        self.continuation = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        continuation?.resume(returning: value)
    }
}
