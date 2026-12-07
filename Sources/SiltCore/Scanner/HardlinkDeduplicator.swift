import Foundation
import os

/// Sharded lock-striped hardlink deduplicator keyed by `(dev_t, ino_t)`.
/// Only invoked when `linkCount > 1` so ordinary single-link files incur zero synchronization overhead.
public final class HardlinkDeduplicator: Sendable {
    private struct InodeKey: Hashable, Sendable {
        let dev: Int32
        let inode: UInt64
    }

    private struct ShardState: Sendable {
        var seen: Set<InodeKey> = []
        var duplicateLinksSkipped: Int = 0
        var deduplicatedPhysicalBytes: UInt64 = 0
    }

    private static let shardCount = 64
    private static let shardMask = shardCount - 1

    private let shards: [OSAllocatedUnfairLock<ShardState>]

    public init() {
        var array: [OSAllocatedUnfairLock<ShardState>] = []
        array.reserveCapacity(Self.shardCount)
        for _ in 0..<Self.shardCount {
            array.append(OSAllocatedUnfairLock(initialState: ShardState()))
        }
        self.shards = array
    }

    /// Registers a multi-link file `(dev, inode)`.
    /// Returns `true` if this is the FIRST occurrence (physical bytes should be counted),
    /// or `false` if this inode was already accounted for in the current scan session.
    public func registerIfFirstSeen(dev: Int32, inode: UInt64, physicalBytes: UInt64) -> Bool {
        let key = InodeKey(dev: dev, inode: inode)
        let shardIndex = Self.shardIndex(dev: dev, inode: inode)
        return shards[shardIndex].withLock { state in
            let inserted = state.seen.insert(key).inserted
            if !inserted {
                state.duplicateLinksSkipped += 1
                state.deduplicatedPhysicalBytes &+= physicalBytes
            }
            return inserted
        }
    }

    public func snapshotStats() -> HardlinkDeduplicationStats {
        var uniqueInodes = 0
        var duplicates = 0
        var dedupBytes: UInt64 = 0
        for shard in shards {
            let (shardUnique, shardDup, shardBytes) = shard.withLock { state in
                (state.seen.count, state.duplicateLinksSkipped, state.deduplicatedPhysicalBytes)
            }
            uniqueInodes += shardUnique
            duplicates += shardDup
            dedupBytes &+= shardBytes
        }
        return HardlinkDeduplicationStats(
            uniqueSharedInodes: uniqueInodes,
            duplicateLinksSkipped: duplicates,
            deduplicatedPhysicalBytes: dedupBytes
        )
    }

    @inline(__always)
    private static func shardIndex(dev: Int32, inode: UInt64) -> Int {
        var h = inode ^ (UInt64(UInt32(bitPattern: dev)) &* 0x9E37_79B9_7F4A_7C15)
        h ^= h >> 30
        h &*= 0xBF58_476D_1CE4_E5B9
        h ^= h >> 27
        h &*= 0x94D0_49BB_1331_11EB
        h ^= h >> 31
        return Int(h & UInt64(shardMask))
    }
}
