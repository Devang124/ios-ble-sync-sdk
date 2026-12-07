//
//  VirtualSleeperTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest

/// Every sleep a test starts is ended by `advance` or cancellation before the test returns, and every
/// wait is bounded.
final class VirtualSleeperTests: XCTestCase {
    func testZeroDurationReturnsAtOnce() async throws {
        let sleeper = VirtualSleeper()
        try await bounded("zero sleep") { try await sleeper.sleep(nanoseconds: 0) }
        let pending = await sleeper.pendingDeadlines
        let now = await sleeper.now
        XCTAssertEqual(pending, [])
        XCTAssertEqual(now, 0)
    }

    func testASleepEndsOnlyWhenNowReachesItsDeadline() async throws {
        let sleeper = VirtualSleeper()
        let sleep = startSleep(sleeper, 100)
        await waitUntil { await sleeper.pendingDeadlines == [100] }

        await sleeper.advance(by: 99)
        let stillPending = await sleeper.pendingDeadlines
        XCTAssertEqual(stillPending, [100])
        await sleeper.advance(by: 1)
        try await bounded("sleep at its deadline", sleep)
        let now = await sleeper.now
        XCTAssertEqual(now, 100)
    }

    func testAdvanceEndsDueSleepsAndLeavesLaterOnes() async throws {
        let sleeper = VirtualSleeper()
        let late = startSleep(sleeper, 30)
        let early = startSleep(sleeper, 10)
        let middle = startSleep(sleeper, 20)
        await waitUntil { await sleeper.pendingDeadlines == [10, 20, 30] }
        let next = await sleeper.nextDeadline
        XCTAssertEqual(next, 10)

        await sleeper.advance(to: 20)
        try await bounded("sleep due at 10", early)
        try await bounded("sleep due at 20", middle)
        let remaining = await sleeper.pendingDeadlines
        XCTAssertEqual(remaining, [30])

        await sleeper.advance(to: 30)
        try await bounded("sleep due at 30", late)
    }

    func testEqualDeadlinesEndTogether() async throws {
        let sleeper = VirtualSleeper()
        let first = startSleep(sleeper, 10)
        let second = startSleep(sleeper, 10)
        await waitUntil { await sleeper.pendingDeadlines == [10, 10] }
        await sleeper.advance(to: 10)
        try await bounded("first sleep due at 10", first)
        try await bounded("second sleep due at 10", second)
    }

    func testSleepsCountFromNowWhenTheyStart() async throws {
        let sleeper = VirtualSleeper()
        await sleeper.advance(to: 50)
        let sleep = startSleep(sleeper, 10)
        await waitUntil { await sleeper.pendingDeadlines == [60] }
        await sleeper.advance(by: 10)
        try await bounded("sleep from 50", sleep)
    }

    func testTimeNeverMovesBackward() async {
        let sleeper = VirtualSleeper()
        await sleeper.advance(to: 50)
        await sleeper.advance(to: 10)
        let now = await sleeper.now
        XCTAssertEqual(now, 50)
    }

    func testDeadlinesAndTimeSaturate() async throws {
        let sleeper = VirtualSleeper()
        await sleeper.advance(to: .max - 5)
        let sleep = startSleep(sleeper, 10)
        await waitUntil { await sleeper.pendingDeadlines == [.max] }
        await sleeper.advance(by: 100)
        try await bounded("saturated sleep", sleep)
        let now = await sleeper.now
        XCTAssertEqual(now, .max)
    }

    func testCancellationEndsASleepAndRemovesIt() async throws {
        let sleeper = VirtualSleeper()
        let sleep = startSleep(sleeper, 100)
        await waitUntil { await sleeper.pendingDeadlines == [100] }
        sleep.cancel()
        let result = try await bounded("cancelled sleep", Task { await sleep.result })
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        await waitUntil { await sleeper.pendingDeadlines.isEmpty }
    }

    func testACancelledTaskDoesNotSleep() async throws {
        let sleeper = VirtualSleeper()
        let sleep = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await sleeper.sleep(nanoseconds: 100)
        }
        let result = try await bounded("sleep in a cancelled task", Task { await sleep.result })
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        let pending = await sleeper.pendingDeadlines
        XCTAssertEqual(pending, [])
    }

    private func startSleep(_ sleeper: VirtualSleeper, _ nanoseconds: UInt64) -> Task<Void, Error> {
        Task { try await sleeper.sleep(nanoseconds: nanoseconds) }
    }
}

/// Polls in real time for at most `timeout` seconds.
private func waitUntil(
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        guard Date() < deadline else {
            XCTFail("condition not met in time", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}
