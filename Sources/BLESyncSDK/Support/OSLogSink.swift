//
//  OSLogSink.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import os

/// Writes to the unified log. Events, keys and values are compile-time labels, counts and flags,
/// so they are logged as public.
struct OSLogSink: LogSink {
    func log(_ level: LogLevel, _ category: LogCategory, _ event: StaticString, _ fields: [LogField]) {
        let message = Self.message(event, fields)
        Logger(subsystem: "BLESyncSDK", category: Self.name(category)).log(level: Self.type(level), "\(message, privacy: .public)")
    }

    static func message(_ event: StaticString, _ fields: [LogField]) -> String {
        ([event.description] + fields.map { "\($0.key)=\(value($0.value))" }).joined(separator: " ")
    }

    private static func value(_ value: LogValue) -> String {
        switch value {
        case let .int(number): return String(number)
        case let .bool(flag): return String(flag)
        case let .label(label): return label.description
        }
    }

    private static func name(_ category: LogCategory) -> String {
        switch category {
        case .transport: return "transport"
        case .wire: return "wire"
        case .sync: return "sync"
        case .persistence: return "persistence"
        }
    }

    private static func type(_ level: LogLevel) -> OSLogType {
        switch level {
        case .debug: return .debug
        case .info: return .info
        case .warning: return .default
        case .error: return .error
        }
    }
}
