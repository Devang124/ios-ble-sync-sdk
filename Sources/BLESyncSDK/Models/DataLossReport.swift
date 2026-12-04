//
//  DataLossReport.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

public struct DataLossReport: Equatable, Sendable {
    public let lastRecordBeforeLoss: BLERecord.ID?

    init(lastRecordBeforeLoss: BLERecord.ID?) {
        self.lastRecordBeforeLoss = lastRecordBeforeLoss
    }
}
