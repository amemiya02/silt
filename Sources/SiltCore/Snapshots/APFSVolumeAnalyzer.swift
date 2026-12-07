import Foundation

public struct APFSVolumeMetrics: Sendable, Hashable, Codable {
    public let volumeName: String
    public let mountPoint: String
    public let fsTypeName: String
    public let isAPFS: Bool
    public let totalBytes: UInt64
    public let directlyFreeBytes: UInt64
    public let availableForImportantUsageBytes: UInt64
    public let availableForOpportunisticUsageBytes: UInt64
    public let purgeableGhostBytes: UInt64
    public let allocatedUsedBytes: UInt64
    public let effectiveUsedBytes: UInt64
    public let snapshots: [APFSSnapshotRecord]

    public var snapshotCount: Int { snapshots.count }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(allocatedUsedBytes) / Double(totalBytes)
    }

    public var purgeableFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(purgeableGhostBytes) / Double(totalBytes)
    }

    public var freeFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(directlyFreeBytes) / Double(totalBytes)
    }
}

/// Inspects APFS volume capacities, purgeable ("ghost") space, and local snapshots
/// off the Swift Concurrency cooperative thread pool.
public struct APFSVolumeAnalyzer: Sendable {
    private static let ioQueue = DispatchQueue(
        label: "io.github.silt.apfs.analyzer",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init() {}

    public func analyze(path: String = NSHomeDirectory()) async throws -> APFSVolumeMetrics {
        try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    let metrics = try self.analyzeBlocking(path: path)
                    continuation.resume(returning: metrics)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func analyzeBlocking(path: String = NSHomeDirectory()) throws -> APFSVolumeMetrics {
        let canonical = DarwinBridge.canonicalPath(for: (path as NSString).expandingTildeInPath)
        let statfsInfo = try DarwinBridge.volumeInfo(for: canonical)
        let url = URL(fileURLWithPath: canonical)

        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityForOpportunisticUsageKey,
        ]
        let values = try url.resourceValues(forKeys: keys)

        let volumeName = values.volumeName ?? (statfsInfo.mountPoint == "/" ? "Macintosh HD" : (statfsInfo.mountPoint as NSString).lastPathComponent)
        let total = Self.nonNegativeUInt64(values.volumeTotalCapacity) ?? statfsInfo.totalBytes
        let directlyFree = Self.nonNegativeUInt64(values.volumeAvailableCapacity) ?? statfsInfo.availableBytes
        let importantAvail = Self.nonNegativeUInt64(values.volumeAvailableCapacityForImportantUsage) ?? directlyFree
        let opportunisticAvail = Self.nonNegativeUInt64(values.volumeAvailableCapacityForOpportunisticUsage) ?? directlyFree

        let purgeable = importantAvail > directlyFree ? (importantAvail - directlyFree) : 0
        let allocatedUsed = total > directlyFree ? (total - directlyFree) : 0
        let effectiveUsed = total > importantAvail ? (total - importantAvail) : 0

        let snapshots = Self.enumerateLocalSnapshots(primaryMount: statfsInfo.mountPoint)

        return APFSVolumeMetrics(
            volumeName: volumeName,
            mountPoint: statfsInfo.mountPoint,
            fsTypeName: statfsInfo.fsTypeName,
            isAPFS: statfsInfo.isAPFS,
            totalBytes: total,
            directlyFreeBytes: directlyFree,
            availableForImportantUsageBytes: importantAvail,
            availableForOpportunisticUsageBytes: opportunisticAvail,
            purgeableGhostBytes: purgeable,
            allocatedUsedBytes: allocatedUsed,
            effectiveUsedBytes: effectiveUsed,
            snapshots: snapshots
        )
    }

    /// Queries APFS local snapshots on the Data volume and root mount, deduplicating by snapshot name.
    public static func enumerateLocalSnapshots(primaryMount: String = "/System/Volumes/Data") -> [APFSSnapshotRecord] {
        var mountsToProbe: [String] = [primaryMount]
        if primaryMount == "/" && FileManager.default.fileExists(atPath: "/System/Volumes/Data") {
            mountsToProbe.append("/System/Volumes/Data")
        } else if primaryMount == "/System/Volumes/Data" {
            mountsToProbe.append("/")
        }

        var seenNames = Set<String>()
        var allSnapshots: [APFSSnapshotRecord] = []

        for mount in mountsToProbe {
            guard let snaps = try? DarwinBridge.listAPFSSnapshots(mountPath: mount) else {
                continue
            }
            for snap in snaps {
                if seenNames.insert(snap.name).inserted {
                    allSnapshots.append(snap)
                }
            }
        }

        allSnapshots.sort { $0.name < $1.name }
        return allSnapshots
    }

    private static func nonNegativeUInt64(_ intValue: Int?) -> UInt64? {
        guard let intValue, intValue >= 0 else { return nil }
        return UInt64(intValue)
    }

    private static func nonNegativeUInt64(_ int64Value: Int64?) -> UInt64? {
        guard let int64Value, int64Value >= 0 else { return nil }
        return UInt64(int64Value)
    }
}
