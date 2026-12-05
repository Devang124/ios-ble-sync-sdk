//
//  RecordingLogSink.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
@testable import BLESyncSDK

final class RecordingLogSink: LogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func log(_ level: LogLevel, _ category: LogCategory, _ event: StaticString, _ fields: [LogField]) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append("\(event)")
    }
}
