//
//  RecordType.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import Foundation

public struct RecordType: RawRepresentable, Hashable, Sendable {
    public let rawValue: Data

    public init(rawValue: Data) {
        self.rawValue = rawValue
    }
}
