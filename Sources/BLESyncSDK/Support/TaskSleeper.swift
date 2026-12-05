//
//  TaskSleeper.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

struct TaskSleeper: Sleeper {
    func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}
