//
//  SeededRandomNumberGeneratorTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest

final class SeededRandomNumberGeneratorTests: XCTestCase {
    func testMatchesTheSplitMix64ReferenceSequences() {
        var zero = SeededRandomNumberGenerator(seed: 0)
        XCTAssertEqual(draws(&zero, 4), [0xE220_A839_7B1D_CDAF, 0x6E78_9E6A_A1B9_65F4, 0x06C4_5D18_8009_454F, 0xF88B_B8A8_724C_81EC])
        var other = SeededRandomNumberGenerator(seed: 1_234_567)
        XCTAssertEqual(draws(&other, 5), [
            6_457_827_717_110_365_317, 3_203_168_211_198_807_973, 9_817_491_932_198_370_423,
            4_593_380_528_125_082_431, 16_408_922_859_458_223_821,
        ])
    }

    func testTheSameSeedRepeatsAndDifferentSeedsDiffer() {
        var first = SeededRandomNumberGenerator(seed: 99)
        var second = SeededRandomNumberGenerator(seed: 99)
        var third = SeededRandomNumberGenerator(seed: 100)
        let expected = draws(&first, 64)
        XCTAssertEqual(draws(&second, 64), expected)
        XCTAssertNotEqual(draws(&third, 64), expected)
    }

    func testDerivedStreamsAreReproducibleAndIndependent() {
        var master = SeededRandomNumberGenerator(seed: 42)
        var records = master.derive()
        var faults = master.derive()
        let recordDraws = draws(&records, 16)
        XCTAssertNotEqual(draws(&faults, 16), recordDraws)

        var again = SeededRandomNumberGenerator(seed: 42)
        var recordsAgain = again.derive()
        var faultsAgain = again.derive()
        _ = draws(&faultsAgain, 1_000)
        XCTAssertEqual(draws(&recordsAgain, 16), recordDraws)
    }

    func testBoundedDrawsStayInRangeAndReachEveryValue() {
        var random = SeededRandomNumberGenerator(seed: 7)
        XCTAssertTrue((0 ..< 100).allSatisfy { _ in random.next(below: 1) == 0 })
        XCTAssertEqual(Set((0 ..< 1_000).map { _ in random.next(below: 3) }), [0, 1, 2])
        XCTAssertTrue((0 ..< 1_000).allSatisfy { _ in random.next(below: .max) < .max })
        XCTAssertEqual(Set((0 ..< 1_000).map { _ in random.next(in: -2 ... 2) }), Set(-2 ... 2))
        XCTAssertEqual(random.next(in: 5 ... 5), 5)
        XCTAssertTrue((0 ..< 100).allSatisfy { _ in (Int.min ... Int.max).contains(random.next(in: Int.min ... Int.max)) })
        XCTAssertTrue((0 ..< 100).allSatisfy { _ in (Int.max - 1 ... Int.max).contains(random.next(in: Int.max - 1 ... Int.max)) })
    }

    /// Pins the bounded-draw algorithms, so a change to them shows up as a different sequence.
    func testBoundedDrawsArePinned() {
        var below = SeededRandomNumberGenerator(seed: 1)
        XCTAssertEqual((0 ..< 8).map { _ in below.next(below: 10) }, [5, 7, 9, 4, 4, 7, 8, 5])
        var range = SeededRandomNumberGenerator(seed: 1)
        XCTAssertEqual((0 ..< 8).map { _ in range.next(in: 1 ... 6) }, [4, 5, 6, 3, 3, 5, 6, 4])
        var chance = SeededRandomNumberGenerator(seed: 1)
        XCTAssertEqual((0 ..< 8).map { _ in chance.chance(0.5) }, [false, false, false, true, true, false, false, false])
    }

    func testChanceAtTheExtremes() {
        var random = SeededRandomNumberGenerator(seed: 3)
        XCTAssertTrue((0 ..< 1_000).allSatisfy { _ in !random.chance(0) })
        XCTAssertTrue((0 ..< 1_000).allSatisfy { _ in !random.chance(-1) })
        XCTAssertTrue((0 ..< 1_000).allSatisfy { _ in random.chance(1) })
        XCTAssertTrue((0 ..< 1_000).allSatisfy { _ in random.chance(2) })
    }

    private func draws(_ random: inout SeededRandomNumberGenerator, _ count: Int) -> [UInt64] {
        (0 ..< count).map { _ in random.next() }
    }
}
