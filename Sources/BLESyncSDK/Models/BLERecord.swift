//
//  BLERecord.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import Foundation

public struct BLERecord: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let bootID: BootID
        public let recordID: RecordID

        public init(bootID: BootID, recordID: RecordID) {
            self.bootID = bootID
            self.recordID = recordID
        }
    }

    public let id: ID
    public let timestamp: Date
    public let type: RecordType
    public let payload: Data

    public init(id: ID, timestamp: Date, type: RecordType, payload: Data) {
        self.id = id
        self.timestamp = timestamp
        self.type = type
        self.payload = payload
    }
}
