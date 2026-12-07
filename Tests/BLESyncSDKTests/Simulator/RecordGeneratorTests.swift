//
//  RecordGeneratorTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest
@testable import BLESyncSDK

final class RecordGeneratorTests: XCTestCase {
    func testTheSameSeedGivesTheSameRecords() throws {
        XCTAssertEqual(try records(seed: 9, count: 50), try records(seed: 9, count: 50))
    }

    func testDifferentSeedsGiveDifferentRecords() throws {
        XCTAssertNotEqual(try records(seed: 9, count: 50), try records(seed: 10, count: 50))
    }

    /// Pins the draw order and byte layout against an independent implementation, so a change that
    /// stays deterministic but alters the records still shows up.
    func testFirstRecordsArePinned() throws {
        var configuration = SimulationConfiguration()
        configuration.recordTypes = [1, 2, 3]
        configuration.payloadLength = 0 ... 12
        configuration.timestampJitterMilliseconds = 9
        let generated = try records(seed: 1, count: 2, configuration: configuration)
        XCTAssertEqual(generated.map(\.type.rawValue), [Data([2]), Data([3])])
        XCTAssertEqual(generated[0].payload, Data([0x5E, 0x55, 0x32, 0xFB, 0xEE, 0xA2, 0x93, 0xF8, 0x0B]))
        XCTAssertEqual(generated[1].payload, Data([0x75, 0x85, 0x27, 0x12, 0x0F, 0xBB, 0xE7, 0x85, 0xA8, 0x3D, 0x7E]))
        XCTAssertEqual(generated.map(milliseconds), [1_700_000_000_004, 1_700_000_001_007])
    }

    func testRecordsCarryTheGivenIdentity() throws {
        var generator = try XCTUnwrap(RecordGenerator(configuration: SimulationConfiguration(), random: SeededRandomNumberGenerator(seed: 1)))
        let record = generator.next(bootID: bootID(3), sequence: 41)
        XCTAssertEqual(record.id.bootID, bootID(3))
        XCTAssertEqual(ReferenceWireFormat.sequence(of: record.id.recordID), 41)
    }

    func testRecordsFollowTheConfiguredShape() throws {
        var configuration = SimulationConfiguration()
        configuration.recordTypes = [1, 2, 3]
        configuration.payloadLength = 0 ... 3
        configuration.firstTimestampMilliseconds = 1_000_000
        configuration.recordIntervalMilliseconds = 250
        configuration.timestampJitterMilliseconds = 7
        let generated = try records(seed: 5, count: 300, configuration: configuration)

        XCTAssertEqual(Set(generated.map(\.type.rawValue)), [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(Set(generated.map(\.payload.count)), [0, 1, 2, 3])
        let jitters = generated.enumerated().map { milliseconds($0.element) - 1_000_000 - Int64($0.offset) * 250 }
        XCTAssertTrue(jitters.allSatisfy { (0 ... 7).contains($0) }, "\(jitters)")
        XCTAssertEqual(Set(jitters), Set(0 ... 7))
    }

    func testEveryRecordRoundTripsThroughTheReferenceFormat() throws {
        var configuration = SimulationConfiguration()
        configuration.payloadLength = 0 ... WireLimits.reference.maxPayloadLength
        configuration.timestampJitterMilliseconds = 999
        for (index, record) in try records(seed: 11, count: 200, configuration: configuration).enumerated() {
            let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(record), "record \(index)")
            let decoded = try ReferenceWireFormat.decodeRecord(body, limits: .reference).get()
            XCTAssertEqual(decoded.record, record)
            XCTAssertEqual(decoded.sequence, UInt32(index + 1))
        }
    }

    func testTimestampsStopWhereMillisecondsStayExact() throws {
        let limit: UInt64 = 1 << 50
        var configuration = SimulationConfiguration()
        configuration.firstTimestampMilliseconds = limit - 500
        let generated = try records(seed: 2, count: 3, configuration: configuration)
        XCTAssertEqual(generated.map(milliseconds), [Int64(limit) - 500, Int64(limit), Int64(limit)])
        XCTAssertTrue(generated.allSatisfy { ReferenceWireFormat.encodeRecord($0) != nil })
    }

    func testInvalidConfigurationsAreRejected() {
        let random = SeededRandomNumberGenerator(seed: 1)
        func generator(_ change: (inout SimulationConfiguration) -> Void) -> RecordGenerator? {
            var configuration = SimulationConfiguration()
            change(&configuration)
            return RecordGenerator(configuration: configuration, random: random)
        }
        XCTAssertNil(generator { $0.recordTypes = [] })
        XCTAssertNil(generator { $0.payloadLength = -1 ... 2 })
        XCTAssertNil(generator { $0.payloadLength = 0 ... WireLimits.reference.maxPayloadLength + 1 })
        XCTAssertNil(generator { $0.timestampJitterMilliseconds = UInt64(UInt32.max) + 1 })
        XCTAssertNotNil(generator { $0.payloadLength = 0 ... WireLimits.reference.maxPayloadLength })
        XCTAssertNotNil(generator { $0.timestampJitterMilliseconds = UInt64(UInt32.max) })
    }

    private func records(seed: UInt64, count: Int, configuration: SimulationConfiguration = SimulationConfiguration()) throws -> [BLERecord] {
        var generator = try XCTUnwrap(RecordGenerator(configuration: configuration, random: SeededRandomNumberGenerator(seed: seed)))
        return (1 ... count).map { generator.next(bootID: bootID(1), sequence: UInt32($0)) }
    }

    private func milliseconds(_ record: BLERecord) -> Int64 {
        Int64((record.timestamp.timeIntervalSince1970 * 1000).rounded())
    }
}
