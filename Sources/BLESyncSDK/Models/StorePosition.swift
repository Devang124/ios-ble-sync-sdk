//
//  StorePosition.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

struct StorePosition: RawRepresentable, Hashable, Comparable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    static func < (lhs: StorePosition, rhs: StorePosition) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
