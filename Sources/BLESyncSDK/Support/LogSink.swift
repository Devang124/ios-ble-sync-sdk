//
//  LogSink.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Structured, privacy-safe logging. Event names, keys, and labels are compile-time literals;
/// values are limited to counts, flags, and predefined labels.
protocol LogSink: Sendable {
    func log(_ level: LogLevel, _ category: LogCategory, _ event: StaticString, _ fields: [LogField])
}

enum LogLevel: Sendable {
    case debug
    case info
    case warning
    case error
}

enum LogCategory: Sendable {
    case transport
    case wire
    case sync
    case persistence
}

struct LogField: Sendable {
    let key: StaticString
    let value: LogValue
}

enum LogValue: Sendable {
    case int(Int)
    case bool(Bool)
    case label(StaticString)
}
