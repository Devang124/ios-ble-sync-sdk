//
//  FaultConfiguration.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

/// Faults the simulated link injects. Each decision comes from a generator seeded by the test's seed and
/// the identity of what it applies to: a record's boot, sequence and transmission count, the status count,
/// the command count or the connect count. The same seed therefore meets the same faults on the same
/// frames however tasks interleave. Probabilities run from 0 (never) to 1 (always).
package struct FaultConfiguration: Sendable {
    /// Bytes of record body per fragment, chosen per record transmission.
    package var chunkLength: ClosedRange<Int> = 236 ... 236
    /// Per frame: the frame is not sent.
    package var drop = 0.0
    /// Per frame: the frame is sent twice.
    package var duplicate = 0.0
    /// Per frame: the frame is sent after the next frame of the same batch.
    package var reorder = 0.0
    /// Per record: the last byte of its final fragment, part of the record's CRC, is flipped.
    package var corrupt = 0.0
    /// Per frame: the frame is held for `delayNanoseconds` of virtual time.
    package var delay = 0.0
    package var delayNanoseconds: ClosedRange<Int> = 1_000_000 ... 100_000_000
    /// Per frame: the link is lost before the frame is sent.
    package var disconnect = 0.0
    /// Per connect: the connect fails.
    package var connectFailure = 0.0
    /// Per command: the link accepts the write but the device never receives it.
    package var commandDrop = 0.0

    package init() {}

    /// A generator for one decision, seeded by `seed` and the parts that identify what it decides.
    static func random(_ seed: UInt64, _ parts: UInt64...) -> SeededRandomNumberGenerator {
        var random = SeededRandomNumberGenerator(seed: seed)
        for part in parts {
            random = SeededRandomNumberGenerator(seed: random.next() ^ part)
        }
        return random
    }
}
