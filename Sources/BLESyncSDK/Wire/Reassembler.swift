//
//  Reassembler.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Rebuilds one record at a time from in-order fragments. Holds at most `maxRecordLength` bytes
/// and `maxFragmentCount` fragment boundaries.
struct Reassembler {
    enum Outcome: Equatable {
        case complete([UInt8])
        case fault(WireFault)
    }

    private struct Partial {
        let sequence: UInt32
        let count: UInt8
        var buffer: [UInt8] = []
        /// End offset of each received fragment in `buffer`.
        var boundaries: [Int] = []
    }

    private let limits: WireLimits
    private var partial: Partial?

    init(limits: WireLimits) {
        self.limits = limits
    }

    var bufferedByteCount: Int { partial?.buffer.count ?? 0 }
    var isIdle: Bool { partial == nil }

    mutating func reset() {
        partial = nil
    }

    /// Returns no outcome while a record is incomplete or a fragment is an identical repeat.
    mutating func accept(_ fragment: RecordFragment) -> [Outcome] {
        guard fragment.count >= 1, Int(fragment.count) <= limits.maxFragmentCount,
              fragment.index < fragment.count, !fragment.chunk.isEmpty else {
            partial = nil
            return [.fault(.invalidFragment)]
        }
        guard let current = partial else { return start(fragment) }

        guard fragment.sequence == current.sequence else {
            partial = nil
            guard fragment.index == 0 else { return [.fault(.unexpectedFragment)] }
            return [.fault(.interruptedRecord)] + start(fragment)
        }
        guard fragment.count == current.count else {
            partial = nil
            return [.fault(.invalidFragment)]
        }

        let index = Int(fragment.index)
        let next = current.boundaries.count
        if index < next {
            let start = index == 0 ? 0 : current.boundaries[index - 1]
            if current.buffer[start ..< current.boundaries[index]].elementsEqual(fragment.chunk) { return [] }
            partial = nil
            return [.fault(.fragmentMismatch)]
        }
        guard index == next else {
            partial = nil
            return [.fault(.missingFragment)]
        }
        return append(fragment)
    }

    private mutating func start(_ fragment: RecordFragment) -> [Outcome] {
        guard fragment.index == 0 else { return [.fault(.unexpectedFragment)] }
        partial = Partial(sequence: fragment.sequence, count: fragment.count)
        return append(fragment)
    }

    private mutating func append(_ fragment: RecordFragment) -> [Outcome] {
        guard var current = partial else { return [] }
        guard current.buffer.count + fragment.chunk.count <= limits.maxRecordLength else {
            partial = nil
            return [.fault(.recordTooLarge)]
        }
        current.buffer += fragment.chunk
        current.boundaries.append(current.buffer.count)
        if current.boundaries.count == Int(current.count) {
            partial = nil
            return [.complete(current.buffer)]
        }
        partial = current
        return []
    }
}
