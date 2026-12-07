import Foundation
import os

public struct QuarantineTarget: Sendable, Hashable, Codable {
    public let path: String
    public let ruleID: String?
    public let physicalBytes: UInt64
    public let logicalBytes: UInt64

    public init(
        path: String,
        ruleID: String? = nil,
        physicalBytes: UInt64,
        logicalBytes: UInt64 = 0
    ) {
        self.path = path
        self.ruleID = ruleID
        self.physicalBytes = physicalBytes
        self.logicalBytes = logicalBytes == 0 ? physicalBytes : logicalBytes
    }
}

public enum QuarantineError: Error, LocalizedError, Sendable {
    case blockedProtectedPath(path: String, reason: String)
    case blockedProtectedFlags(path: String, flags: SiltBSDFlags)
    case blockedByActiveProcess(path: String, locks: [ProcessLockRecord])
    case targetMissing(path: String)
    case batchNotFound(batchID: String)
    case restoreDestinationExists(path: String)
    case emptySelection

    public var errorDescription: String? {
        switch self {
        case .blockedProtectedPath(let path, let reason):
            return "Blocked protected path '\(path)': \(reason)"
        case .blockedProtectedFlags(let path, let flags):
            return "Blocked path '\(path)' with protected BSD flags (0x\(String(flags.rawValue, radix: 16)))."
        case .blockedByActiveProcess(let path, let locks):
            let desc = locks.map { "\($0.processName) (PID \($0.pid))" }.joined(separator: ", ")
            return "Blocked path '\(path)' — actively locked by: \(desc)"
        case .targetMissing(let path):
            return "Target path no longer exists: '\(path)'"
        case .batchNotFound(let id):
            return "Quarantine batch '\(id)' not found."
        case .restoreDestinationExists(let path):
            return "Cannot restore to '\(path)' because an entry already exists there."
        case .emptySelection:
            return "No targets selected."
        }
    }
}

public struct QuarantineManifestItem: Sendable, Codable, Hashable {
    public let itemID: String
    public let originalPath: String
    public let quarantinePath: String
    public let ruleID: String?
    public let physicalBytes: UInt64
    public let logicalBytes: UInt64
}

public struct QuarantineManifest: Sendable, Codable, Hashable {
    public let batchID: String
    public let createdAt: Date
    public let note: String?
    public let items: [QuarantineManifestItem]
}

public struct PurgeProgressSnapshot: Sendable, Hashable {
    public let batchID: String
    public let itemID: String
    public let filesDeleted: UInt64
    public let dirsDeleted: UInt64
    public let bytesFreed: UInt64
}

public struct PurgeBatchSummary: Sendable, Hashable, Codable {
    public let batchID: String
    public let itemsPurged: Int
    public let itemsFailed: Int
    public let filesDeleted: UInt64
    public let dirsDeleted: UInt64
    public let bytesFreed: UInt64
    public let wasCancelled: Bool
}

public struct RestoreBatchSummary: Sendable, Hashable, Codable {
    public let batchID: String
    public let itemsRestored: Int
    public let bytesRestored: UInt64
}

/// Manages Stage 1 atomic `rename()` quarantine with undo manifests and Stage 2 throttled
/// background `unlinkat()` purging or atomic restoration, backed by `SiltStore`.
public final class QuarantineManager: Sendable {
    public let quarantineRootPath: String
    public let store: SiltStore
    public let pathGuard: ProtectedPathGuard

    private static let ioQueue = DispatchQueue(
        label: "io.github.silt.quarantine.io",
        qos: .utility,
        attributes: .concurrent
    )

    private let activeCancellations = OSAllocatedUnfairLock<[String: CancelToken]>(initialState: [:])

    private final class CancelToken: @unchecked Sendable {
        let storage: UnsafeMutablePointer<Int32>
        init() {
            storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
            storage.initialize(to: 0)
        }
        deinit {
            storage.deinitialize(count: 1)
            storage.deallocate()
        }
        func cancel() {
            storage.pointee = 1
        }
    }

    public static var defaultQuarantineRootPath: String {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent("io.github.silt.app", isDirectory: true)
            .appendingPathComponent("Quarantine", isDirectory: true)
            .path
    }

    public init(
        store: SiltStore,
        quarantineRootPath: String = QuarantineManager.defaultQuarantineRootPath,
        pathGuard: ProtectedPathGuard = ProtectedPathGuard()
    ) {
        self.store = store
        self.quarantineRootPath = quarantineRootPath
        self.pathGuard = pathGuard
    }

    /// Runs full safety pre-flight (protected path denylist, BSD immutable/SIP flags, and live process FD/CWD locks).
    public func verifyPreFlight(
        targets: [QuarantineTarget],
        lockIndex: ProcessLockIndex
    ) throws {
        guard !targets.isEmpty else {
            throw QuarantineError.emptySelection
        }
        for target in targets {
            switch pathGuard.evaluate(path: target.path, checkFilesystemFlags: true) {
            case .allowed:
                break
            case .deniedProtectedPath(let reason):
                throw QuarantineError.blockedProtectedPath(path: target.path, reason: reason)
            case .deniedProtectedFlag(let flags):
                throw QuarantineError.blockedProtectedFlags(path: target.path, flags: flags)
            case .deniedMissing(let missing):
                throw QuarantineError.targetMissing(path: missing)
            }

            let locks = lockIndex.locksAffecting(path: target.path)
            if !locks.isEmpty {
                throw QuarantineError.blockedByActiveProcess(path: target.path, locks: locks)
            }
        }
    }

    /// Stage 1: Atomically moves verified targets into a timestamped quarantine batch with an atomic `manifest.json`.
    public func quarantine(
        targets: [QuarantineTarget],
        note: String? = nil,
        excludeSelfProcessLocks: Bool = true,
        precomputedLockIndex: ProcessLockIndex? = nil
    ) async throws -> QuarantineBatchRecord {
        let lockIndex: ProcessLockIndex
        if let precomputedLockIndex {
            lockIndex = precomputedLockIndex
        } else {
            lockIndex = try await ProcessLockIndex.captureLive(excludeSelf: excludeSelfProcessLocks)
        }

        do {
            try verifyPreFlight(targets: targets, lockIndex: lockIndex)
        } catch {
            let firstPath = targets.first?.path ?? ""
            try? await store.appendAuditLog(
                AuditLogEntry(
                    action: "blocked",
                    ruleID: targets.first?.ruleID,
                    targetPath: firstPath,
                    bytesAffected: 0,
                    status: "blocked",
                    detail: error.localizedDescription
                )
            )
            throw error
        }

        let batchID = UUID().uuidString.lowercased()
        let createdAt = Date()
        let batchDir = "\(quarantineRootPath)/\(batchID)"

        let (itemRecords, manifestItems): ([QuarantineItemRecord], [QuarantineManifestItem]) =
            try await runOnIOQueue {
                try FileManager.default.createDirectory(
                    atPath: batchDir,
                    withIntermediateDirectories: true
                )

                var movedItems: [QuarantineItemRecord] = []
                var manifestEntries: [QuarantineManifestItem] = []

                do {
                    for target in targets {
                        let canonicalOrig = DarwinBridge.canonicalPath(for: (target.path as NSString).expandingTildeInPath)
                        let itemID = UUID().uuidString.lowercased()
                        let destPath = "\(batchDir)/\(itemID)"

                        try DarwinBridge.atomicRenameExclusive(from: canonicalOrig, to: destPath)

                        let rec = QuarantineItemRecord(
                            itemID: itemID,
                            batchID: batchID,
                            originalPath: canonicalOrig,
                            quarantinePath: destPath,
                            ruleID: target.ruleID,
                            physicalBytes: target.physicalBytes,
                            logicalBytes: target.logicalBytes,
                            quarantinedAt: createdAt,
                            status: .quarantined
                        )
                        movedItems.append(rec)
                        manifestEntries.append(
                            QuarantineManifestItem(
                                itemID: itemID,
                                originalPath: canonicalOrig,
                                quarantinePath: destPath,
                                ruleID: target.ruleID,
                                physicalBytes: target.physicalBytes,
                                logicalBytes: target.logicalBytes
                            )
                        )
                    }

                    let manifest = QuarantineManifest(
                        batchID: batchID,
                        createdAt: createdAt,
                        note: note,
                        items: manifestEntries
                    )
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    encoder.dateEncodingStrategy = .iso8601
                    let data = try encoder.encode(manifest)
                    let manifestURL = URL(fileURLWithPath: "\(batchDir)/manifest.json")
                    try data.write(to: manifestURL, options: .atomic)
                } catch {
                    // Best-effort rollback of any already-moved items if a later item in the batch fails
                    for moved in movedItems.reversed() {
                        try? DarwinBridge.atomicRenameExclusive(from: moved.quarantinePath, to: moved.originalPath)
                    }
                    try? FileManager.default.removeItem(atPath: batchDir)
                    throw error
                }

                return (movedItems, manifestEntries)
            }

        let totalPhys = manifestItems.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        let batch = QuarantineBatchRecord(
            batchID: batchID,
            createdAt: createdAt,
            status: .active,
            totalPhysicalBytes: totalPhys,
            itemCount: itemRecords.count,
            note: note
        )

        try await store.insertQuarantineBatch(batch, items: itemRecords)
        for item in itemRecords {
            try await store.appendAuditLog(
                AuditLogEntry(
                    action: "quarantine",
                    batchID: batchID,
                    ruleID: item.ruleID,
                    targetPath: item.originalPath,
                    bytesAffected: item.physicalBytesUInt64,
                    status: "success",
                    detail: "Moved to \(item.quarantinePath)"
                )
            )
        }

        return batch
    }

    /// Alternative Stage 1: Moves verified targets to macOS Trash via `FileManager.trashItem`.
    public func moveToTrash(
        targets: [QuarantineTarget],
        excludeSelfProcessLocks: Bool = true,
        precomputedLockIndex: ProcessLockIndex? = nil
    ) async throws -> UInt64 {
        let lockIndex: ProcessLockIndex
        if let precomputedLockIndex {
            lockIndex = precomputedLockIndex
        } else {
            lockIndex = try await ProcessLockIndex.captureLive(excludeSelf: excludeSelfProcessLocks)
        }
        try verifyPreFlight(targets: targets, lockIndex: lockIndex)

        var totalBytes: UInt64 = 0
        for target in targets {
            let canonical = DarwinBridge.canonicalPath(for: (target.path as NSString).expandingTildeInPath)
            let trashedDest: String = try await runOnIOQueue {
                var resultingURL: NSURL?
                try FileManager.default.trashItem(
                    at: URL(fileURLWithPath: canonical),
                    resultingItemURL: &resultingURL
                )
                return resultingURL?.path ?? "Trash"
            }
            totalBytes &+= target.physicalBytes
            try await store.appendAuditLog(
                AuditLogEntry(
                    action: "trash",
                    ruleID: target.ruleID,
                    targetPath: canonical,
                    bytesAffected: target.physicalBytes,
                    status: "success",
                    detail: "Moved to Trash (\(trashedDest))"
                )
            )
        }
        return totalBytes
    }

    /// Stage 2A: Atomically restores all quarantined items in a batch back to their original paths.
    public func restore(batchID: String) async throws -> RestoreBatchSummary {
        guard try await store.fetchQuarantineBatch(id: batchID) != nil else {
            throw QuarantineError.batchNotFound(batchID: batchID)
        }
        let items = try await store.fetchQuarantineItems(batchID: batchID)
            .filter { $0.itemStatus == .quarantined }

        // Check none of the original paths collide before restoring anything.
        for item in items {
            if FileManager.default.fileExists(atPath: item.originalPath) {
                throw QuarantineError.restoreDestinationExists(path: item.originalPath)
            }
        }

        var restoredCount = 0
        var restoredBytes: UInt64 = 0

        for item in items {
            try await runOnIOQueue {
                let parent = (item.originalPath as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
                try DarwinBridge.atomicRenameExclusive(from: item.quarantinePath, to: item.originalPath)
            }
            try await store.updateQuarantineItem(itemID: item.itemID, status: .restored)
            try await store.appendAuditLog(
                AuditLogEntry(
                    action: "restore",
                    batchID: batchID,
                    ruleID: item.ruleID,
                    targetPath: item.originalPath,
                    bytesAffected: item.physicalBytesUInt64,
                    status: "success",
                    detail: "Restored from \(item.quarantinePath)"
                )
            )
            restoredCount += 1
            restoredBytes &+= item.physicalBytesUInt64
        }

        let batchDir = "\(quarantineRootPath)/\(batchID)"
        try? await runOnIOQueue {
            let manifestPath = "\(batchDir)/manifest.json"
            if FileManager.default.fileExists(atPath: manifestPath) {
                try? FileManager.default.removeItem(atPath: manifestPath)
            }
            try? FileManager.default.removeItem(atPath: batchDir)
        }

        try await store.updateQuarantineBatchStatus(batchID: batchID, status: .restored)
        return RestoreBatchSummary(
            batchID: batchID,
            itemsRestored: restoredCount,
            bytesRestored: restoredBytes
        )
    }

    /// Stage 2B: Purges a quarantined batch on a background throttled I/O thread
    /// (`PRIO_DARWIN_BG` + `IOPOL_THROTTLE`) using descriptor-safe `unlinkat()`.
    public func purge(
        batchID: String,
        onProgress: (@Sendable (PurgeProgressSnapshot) -> Void)? = nil
    ) async throws -> PurgeBatchSummary {
        guard try await store.fetchQuarantineBatch(id: batchID) != nil else {
            throw QuarantineError.batchNotFound(batchID: batchID)
        }
        let items = try await store.fetchQuarantineItems(batchID: batchID)
            .filter { $0.itemStatus == .quarantined }

        let cancelToken = CancelToken()
        activeCancellations.withLock { $0[batchID] = cancelToken }
        defer {
            activeCancellations.withLock { _ = $0.removeValue(forKey: batchID) }
        }

        var itemsPurged = 0
        var itemsFailed = 0
        var totalFiles: UInt64 = 0
        var totalDirs: UInt64 = 0
        var totalBytes: UInt64 = 0
        var cancelled = false

        for item in items {
            if cancelToken.storage.pointee != 0 {
                cancelled = true
                break
            }

            // Progress is reported cumulatively for the whole batch, not reset per item.
            let (baseFiles, baseDirs, baseBytes) = (totalFiles, totalDirs, totalBytes)
            do {
                let result: SafeUnlinkResult = try await runOnIOQueue {
                    try? DarwinBridge.enterBackgroundIOMode()
                    defer { try? DarwinBridge.leaveBackgroundIOMode() }

                    return try DarwinBridge.safeUnlinkSubtree(
                        at: item.quarantinePath,
                        cancelFlag: UnsafePointer(cancelToken.storage),
                        onProgress: { files, dirs, bytes in
                            onProgress?(
                                PurgeProgressSnapshot(
                                    batchID: batchID,
                                    itemID: item.itemID,
                                    filesDeleted: baseFiles &+ files,
                                    dirsDeleted: baseDirs &+ dirs,
                                    bytesFreed: baseBytes &+ bytes
                                )
                            )
                        }
                    )
                }

                totalFiles &+= result.filesDeleted
                totalDirs &+= result.dirsDeleted
                totalBytes &+= result.bytesFreed

                if result.wasCancelled {
                    cancelled = true
                    // A cancel mid-item leaves a half-deleted tree: it must never be restorable as if intact.
                    if result.filesDeleted > 0 || result.dirsDeleted > 0 {
                        itemsFailed += 1
                        try await store.updateQuarantineItem(
                            itemID: item.itemID,
                            status: .failed,
                            errorMessage: "Purge cancelled mid-item; contents partially deleted"
                        )
                    }
                    break
                }

                itemsPurged += 1
                try await store.updateQuarantineItem(itemID: item.itemID, status: .purged)
                try await store.appendAuditLog(
                    AuditLogEntry(
                        action: "purge",
                        batchID: batchID,
                        ruleID: item.ruleID,
                        targetPath: item.originalPath,
                        bytesAffected: max(result.bytesFreed, item.physicalBytesUInt64),
                        status: "success",
                        detail: "Purged \(result.filesDeleted) files, \(result.dirsDeleted) dirs"
                    )
                )
            } catch {
                itemsFailed += 1
                try await store.updateQuarantineItem(
                    itemID: item.itemID,
                    status: .failed,
                    errorMessage: error.localizedDescription
                )
                try await store.appendAuditLog(
                    AuditLogEntry(
                        action: "purge",
                        batchID: batchID,
                        ruleID: item.ruleID,
                        targetPath: item.originalPath,
                        bytesAffected: 0,
                        status: "failed",
                        detail: error.localizedDescription
                    )
                )
            }
        }

        let batchDir = "\(quarantineRootPath)/\(batchID)"
        if !cancelled && itemsFailed == 0 {
            try? await runOnIOQueue {
                let manifestPath = "\(batchDir)/manifest.json"
                if FileManager.default.fileExists(atPath: manifestPath) {
                    _ = try? DarwinBridge.safeUnlinkSubtree(at: manifestPath)
                }
                _ = try? DarwinBridge.safeUnlinkSubtree(at: batchDir)
            }
            try await store.updateQuarantineBatchStatus(batchID: batchID, status: .purged)
        } else if itemsPurged > 0 || itemsFailed > 0 {
            try await store.updateQuarantineBatchStatus(batchID: batchID, status: .partiallyPurged)
        }

        return PurgeBatchSummary(
            batchID: batchID,
            itemsPurged: itemsPurged,
            itemsFailed: itemsFailed,
            filesDeleted: totalFiles,
            dirsDeleted: totalDirs,
            bytesFreed: totalBytes,
            wasCancelled: cancelled
        )
    }

    public func cancelPurge(batchID: String) {
        activeCancellations.withLock { $0[batchID]?.cancel() }
    }

    private func runOnIOQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
