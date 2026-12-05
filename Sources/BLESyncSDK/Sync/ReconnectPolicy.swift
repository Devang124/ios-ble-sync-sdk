//
//  ReconnectPolicy.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Capped exponential backoff without jitter: attempt n waits `min(baseDelay × 2^(n−1), maxDelay)`.
struct ReconnectPolicy: Equatable, Sendable {
    let baseDelayNanoseconds: UInt64
    let maxDelayNanoseconds: UInt64
    let maxAttempts: Int

    static let standard = ReconnectPolicy(
        baseDelayNanoseconds: 500_000_000,
        maxDelayNanoseconds: 30_000_000_000,
        maxAttempts: 8
    )

    /// Delay before reconnect attempt `attempt` (1-based), or nil once attempts are exhausted.
    func delay(beforeAttempt attempt: Int) -> UInt64? {
        guard attempt >= 1, attempt <= maxAttempts else { return nil }
        let shift = attempt - 1
        guard shift < UInt64.bitWidth else { return maxDelayNanoseconds }
        let (delay, overflow) = baseDelayNanoseconds.multipliedReportingOverflow(by: UInt64(1) << UInt64(shift))
        return overflow ? maxDelayNanoseconds : min(delay, maxDelayNanoseconds)
    }
}
