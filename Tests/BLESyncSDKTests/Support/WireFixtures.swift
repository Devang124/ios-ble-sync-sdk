//
//  WireFixtures.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
@testable import BLESyncSDK

func bootID(_ value: UInt8) -> BootID {
    BootID(rawValue: Data([value, 0xB0]))
}

func wireRecord(_ sequence: UInt32, boot: UInt8 = 1, payload: [UInt8] = [0xAB, 0xCD]) -> BLERecord {
    BLERecord(
        id: BLERecord.ID(bootID: bootID(boot), recordID: ReferenceWireFormat.recordID(sequence)),
        timestamp: Date(timeIntervalSince1970: 1_700_000_000.125 + Double(sequence % 1000)),
        type: RecordType(rawValue: Data([0x07])),
        payload: Data(payload)
    )
}

func fragments(of body: [UInt8], sequence: UInt32, chunkLength: Int) -> [RecordFragment] {
    let chunks = stride(from: 0, to: body.count, by: chunkLength).map { Array(body[$0 ..< min($0 + chunkLength, body.count)]) }
    return chunks.enumerated().map {
        RecordFragment(sequence: sequence, index: UInt8($0.offset), count: UInt8(chunks.count), chunk: $0.element)
    }
}

func recordFrames(_ record: BLERecord, chunkLength: Int = 16) -> [Data] {
    let sequence = ReferenceWireFormat.sequence(of: record.id.recordID)!
    return fragments(of: ReferenceWireFormat.encodeRecord(record)!, sequence: sequence, chunkLength: chunkLength)
        .map { ReferenceWireFormat.encodeFragment($0)! }
}

func statusFrame(boot: UInt8, available: ClosedRange<UInt32>? = nil, overwrittenThrough: UInt32? = nil) -> Data {
    ReferenceWireFormat.encodeStatus(DeviceStatus(bootID: bootID(boot), available: available, overwrittenThrough: overwrittenThrough))!
}

func wireCursor(_ sequence: UInt32, boot: UInt8 = 1) -> Data {
    ReferenceWireFormat.cursor(for: WirePosition(bootID: bootID(boot), sequence: sequence))!
}

func notification(_ data: Data, droppedBefore: Int = 0) -> TransportNotification {
    TransportNotification(data: data, droppedBefore: droppedBefore)
}
