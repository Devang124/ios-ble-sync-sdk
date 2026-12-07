//
//  SeededRandomNumberGenerator.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

/// SplitMix64: the same seed always gives the same sequence, on every platform and toolchain.
/// Bounded draws use this type's own methods, never the standard library's `random(in:using:)`,
/// whose algorithm is not guaranteed to stay the same between Swift versions.
package struct SeededRandomNumberGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    package init(seed: UInt64) {
        state = seed
    }

    package mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// A generator seeded from this one's next value, so separate concerns draw from separate streams.
    package mutating func derive() -> SeededRandomNumberGenerator {
        SeededRandomNumberGenerator(seed: next())
    }

    /// Uniform in `0 ..< bound`, without bias (Lemire's multiply-and-reject). `bound` must be at least 1.
    package mutating func next(below bound: UInt64) -> UInt64 {
        precondition(bound > 0, "bound must be at least 1")
        var product = next().multipliedFullWidth(by: bound)
        if product.low < bound {
            let threshold = (0 &- bound) % bound
            while product.low < threshold {
                product = next().multipliedFullWidth(by: bound)
            }
        }
        return product.high
    }

    /// Uniform in `range`.
    package mutating func next(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound))
        let offset = span == .max ? next() : next(below: span + 1)
        return Int(Int64(range.lowerBound) &+ Int64(bitPattern: offset))
    }

    /// True with `probability`: never at 0 or below, always at 1 or above.
    package mutating func chance(_ probability: Double) -> Bool {
        Double(next() >> 11) * 0x1p-53 < probability
    }
}
