import CSiltDarwin
import Foundation

public enum SiltObjectType: UInt8, Sendable, Codable {
    case unknown = 0
    case regularFile = 1
    case directory = 2
    case symlink = 3
    case fifo = 4
    case charDevice = 5
    case blockDevice = 6
    case socket = 7

    public init(rawDarwinType: UInt8) {
        self = SiltObjectType(rawValue: rawDarwinType) ?? .unknown
    }
}

public struct SiltBSDFlags: OptionSet, Sendable, Codable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let userImmutable = SiltBSDFlags(rawValue: SILT_FLAG_UF_IMMUTABLE)
    public static let compressed = SiltBSDFlags(rawValue: SILT_FLAG_UF_COMPRESSED)
    public static let dataVault = SiltBSDFlags(rawValue: SILT_FLAG_UF_DATAVAULT)
    public static let systemImmutable = SiltBSDFlags(rawValue: SILT_FLAG_SF_IMMUTABLE)
    public static let sipRestricted = SiltBSDFlags(rawValue: SILT_FLAG_SF_RESTRICTED)
    public static let firmlink = SiltBSDFlags(rawValue: SILT_FLAG_SF_FIRMLINK)

    public var isProtected: Bool {
        !intersection([.userImmutable, .systemImmutable, .sipRestricted, .firmlink]).isEmpty
    }
}

public struct BulkDirEntry: Sendable, Hashable {
    public let name: String
    public let objectType: SiltObjectType
    public let isMountpoint: Bool
    public let dev: Int32
    public let fsid0: Int32
    public let fsid1: Int32
    public let inode: UInt64
    public let logicalSize: UInt64
    public let physicalSize: UInt64
    public let mtimeSec: Int64
    public let atimeSec: Int64
    public let bsdFlags: SiltBSDFlags
    public let linkCount: UInt32
    public let entryError: UInt32
}

public enum ProcessLockKind: UInt8, Sendable, Codable {
    case openFileDescriptor = 1
    case currentWorkingDirectory = 2
}

public struct ProcessLockRecord: Sendable, Hashable, Codable {
    public let pid: Int32
    public let fd: Int32
    public let kind: ProcessLockKind
    public let processName: String
    public let processPath: String
    public let lockedPath: String

    public init(
        pid: Int32,
        fd: Int32,
        kind: ProcessLockKind,
        processName: String,
        processPath: String,
        lockedPath: String
    ) {
        self.pid = pid
        self.fd = fd
        self.kind = kind
        self.processName = processName
        self.processPath = processPath
        self.lockedPath = lockedPath
    }
}

public struct APFSSnapshotRecord: Sendable, Hashable, Codable {
    public let mountPath: String
    public let name: String
    public let objectID: UInt64
    public let createdAt: Date?

    public init(mountPath: String, name: String, objectID: UInt64, createdAt: Date?) {
        self.mountPath = mountPath
        self.name = name
        self.objectID = objectID
        self.createdAt = createdAt
    }
}

public struct SafeUnlinkResult: Sendable, Hashable, Codable {
    public let filesDeleted: UInt64
    public let dirsDeleted: UInt64
    public let bytesFreed: UInt64
    public let firstError: Int32
    public let wasCancelled: Bool
}

public struct PathStatInfo: Sendable, Hashable {
    public let dev: Int32
    public let inode: UInt64
    public let objectType: SiltObjectType
    public let mode: UInt32
    public let uid: UInt32
    public let bsdFlags: SiltBSDFlags
    public let linkCount: UInt32
    public let logicalSize: UInt64
    public let physicalSize: UInt64
    public let mtimeSec: Int64
    public let atimeSec: Int64
}

public struct VolumeStatFSInfo: Sendable, Hashable, Codable {
    public let mountPoint: String
    public let fsTypeName: String
    public let fsid0: Int32
    public let fsid1: Int32
    public let blockSize: UInt32
    public let totalBytes: UInt64
    public let freeBytes: UInt64
    public let availableBytes: UInt64
    public let isAPFS: Bool
}

public struct POSIXBridgeError: Error, LocalizedError, Sendable, Equatable {
    public let errnoCode: Int32
    public let operation: String
    public let path: String?

    public init(errnoCode: Int32, operation: String, path: String? = nil) {
        self.errnoCode = errnoCode
        self.operation = operation
        self.path = path
    }

    public var errorDescription: String? {
        let message = String(cString: strerror(errnoCode))
        if let path {
            return "\(operation) failed for '\(path)': \(message) (errno \(errnoCode))"
        }
        return "\(operation) failed: \(message) (errno \(errnoCode))"
    }
}

public enum DarwinBridge {
    /// Reads all entries of a directory using `getattrlistbulk()` without following symlinks.
    /// Must only be invoked on dedicated I/O worker threads (never on Swift's cooperative pool).
    public static func readDirectoryBulk(
        at path: String,
        reusableBuffer: UnsafeMutableRawPointer? = nil,
        bufferSize: Int = Int(SILT_BULK_BUFFER_DEFAULT_SIZE)
    ) throws -> (dirDev: Int32, entries: [BulkDirEntry]) {
        final class Collector {
            var entries: [BulkDirEntry] = []
        }
        let collector = Collector()
        var dirDev: Int32 = 0

        let err = path.withCString { cPath in
            withExtendedLifetime(collector) {
                let ctx = Unmanaged.passUnretained(collector).toOpaque()
                return silt_read_dir_bulk(
                    cPath,
                    reusableBuffer,
                    bufferSize,
                    &dirDev,
                    { entryPtr, rawCtx in
                        guard let entryPtr, let rawCtx else { return false }
                        let box = Unmanaged<Collector>.fromOpaque(rawCtx).takeUnretainedValue()
                        let e = entryPtr.pointee
                        guard let namePtr = e.name, e.name_len > 0 else { return true }
                        let nameBytes = UnsafeBufferPointer(
                            start: UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self),
                            count: Int(e.name_len)
                        )
                        let name = String(decoding: nameBytes, as: UTF8.self)
                        box.entries.append(
                            BulkDirEntry(
                                name: name,
                                objectType: SiltObjectType(rawDarwinType: e.obj_type),
                                isMountpoint: e.is_mountpoint != 0,
                                dev: e.dev,
                                fsid0: e.fsid_val0,
                                fsid1: e.fsid_val1,
                                inode: e.inode,
                                logicalSize: e.logical_size,
                                physicalSize: e.physical_size,
                                mtimeSec: e.mtime_sec,
                                atimeSec: e.atime_sec,
                                bsdFlags: SiltBSDFlags(rawValue: e.bsd_flags),
                                linkCount: e.link_count,
                                entryError: e.entry_error
                            )
                        )
                        return true
                    },
                    ctx
                )
            }
        }

        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_read_dir_bulk", path: path)
        }
        return (dirDev, collector.entries)
    }

    /// Collects open vnode file descriptors and current working directories via `libproc`.
    /// Must only be invoked on dedicated I/O worker threads.
    public static func collectProcessLocks(excludeSelf: Bool = true) throws -> [ProcessLockRecord] {
        final class LockCollector {
            var locks: [ProcessLockRecord] = []
        }
        let collector = LockCollector()
        let excludePID: Int32 = excludeSelf ? silt_current_pid() : 0

        let err = withExtendedLifetime(collector) {
            let ctx = Unmanaged.passUnretained(collector).toOpaque()
            return silt_collect_process_locks(
                excludePID,
                { lockPtr, rawCtx in
                    guard let lockPtr, let rawCtx else { return false }
                    let box = Unmanaged<LockCollector>.fromOpaque(rawCtx).takeUnretainedValue()
                    let item = lockPtr.pointee
                    guard let lockedPtr = item.locked_path else { return true }
                    let kind: ProcessLockKind = (item.lock_kind == UInt8(SILT_LOCK_CWD))
                        ? .currentWorkingDirectory
                        : .openFileDescriptor
                    let procName = item.process_name.map { String(cString: $0) } ?? "unknown"
                    let procPath = item.process_path.map { String(cString: $0) } ?? ""
                    let lockedPath = String(cString: lockedPtr)
                    box.locks.append(
                        ProcessLockRecord(
                            pid: item.pid,
                            fd: item.fd,
                            kind: kind,
                            processName: procName,
                            processPath: procPath,
                            lockedPath: lockedPath
                        )
                    )
                    return true
                },
                ctx
            )
        }

        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_collect_process_locks")
        }
        return collector.locks
    }

    /// Lists local APFS snapshots on a mounted volume via `fs_snapshot_list()`.
    public static func listAPFSSnapshots(mountPath: String = "/System/Volumes/Data") throws -> [APFSSnapshotRecord] {
        final class SnapCollector {
            let mountPath: String
            var snapshots: [APFSSnapshotRecord] = []
            init(mountPath: String) { self.mountPath = mountPath }
        }
        let collector = SnapCollector(mountPath: mountPath)

        let err = mountPath.withCString { cPath in
            withExtendedLifetime(collector) {
                let ctx = Unmanaged.passUnretained(collector).toOpaque()
                return silt_list_apfs_snapshots(
                    cPath,
                    { snapPtr, rawCtx in
                        guard let snapPtr, let rawCtx else { return false }
                        let box = Unmanaged<SnapCollector>.fromOpaque(rawCtx).takeUnretainedValue()
                        let s = snapPtr.pointee
                        guard let namePtr = s.name, s.name_len > 0 else { return true }
                        let bytes = UnsafeBufferPointer(
                            start: UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self),
                            count: Int(s.name_len)
                        )
                        let name = String(decoding: bytes, as: UTF8.self)
                        let date: Date? = s.crtime_sec > 0
                            ? Date(timeIntervalSince1970: TimeInterval(s.crtime_sec))
                            : nil
                        box.snapshots.append(
                            APFSSnapshotRecord(
                                mountPath: box.mountPath,
                                name: name,
                                objectID: s.obj_id,
                                createdAt: date
                            )
                        )
                        return true
                    },
                    ctx
                )
            }
        }

        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_list_apfs_snapshots", path: mountPath)
        }
        return collector.snapshots
    }

    public static func enterBackgroundIOMode() throws {
        let err = silt_enter_background_io_mode()
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_enter_background_io_mode")
        }
    }

    public static func leaveBackgroundIOMode() throws {
        let err = silt_leave_background_io_mode()
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_leave_background_io_mode")
        }
    }

    public static func currentThreadDiskIOPolicy() -> Int32 {
        silt_get_thread_disk_iopolicy()
    }

    /// Descriptor-safe recursive unlink with optional cooperative cancellation and progress reporting.
    public static func safeUnlinkSubtree(
        at path: String,
        cancelFlag: UnsafePointer<Int32>? = nil,
        onProgress: ((_ filesDeleted: UInt64, _ dirsDeleted: UInt64, _ bytesFreed: UInt64) -> Void)? = nil
    ) throws -> SafeUnlinkResult {
        final class ProgressBox {
            let handler: ((UInt64, UInt64, UInt64) -> Void)?
            init(_ handler: ((UInt64, UInt64, UInt64) -> Void)?) {
                self.handler = handler
            }
        }
        let box = ProgressBox(onProgress)
        var rawResult = silt_unlink_result_t()

        let err = path.withCString { cPath in
            withExtendedLifetime(box) {
                let ctx = Unmanaged.passUnretained(box).toOpaque()
                let cb: silt_unlink_progress_cb? = onProgress != nil ? { progPtr, rawCtx in
                    guard let progPtr, let rawCtx else { return }
                    let pBox = Unmanaged<ProgressBox>.fromOpaque(rawCtx).takeUnretainedValue()
                    let p = progPtr.pointee
                    pBox.handler?(p.files_deleted, p.dirs_deleted, p.bytes_freed)
                } : nil

                return silt_safe_unlink_subtree(cPath, cancelFlag, cb, ctx, &rawResult)
            }
        }

        let result = SafeUnlinkResult(
            filesDeleted: rawResult.files_deleted,
            dirsDeleted: rawResult.dirs_deleted,
            bytesFreed: rawResult.bytes_freed,
            firstError: rawResult.first_error,
            wasCancelled: rawResult.was_cancelled
        )
        if err != 0 && err != ECANCELED {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_safe_unlink_subtree", path: path)
        }
        return result
    }

    public static func atomicRenameExclusive(from sourcePath: String, to destinationPath: String) throws {
        let err = sourcePath.withCString { src in
            destinationPath.withCString { dst in
                silt_atomic_rename_excl(src, dst)
            }
        }
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_atomic_rename_excl", path: destinationPath)
        }
    }

    public static func statEntry(at path: String, followSymlinks: Bool = false) throws -> PathStatInfo {
        var raw = silt_path_stat_t()
        let err = path.withCString { cPath in
            silt_stat_entry(cPath, followSymlinks, &raw)
        }
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_stat_entry", path: path)
        }
        return PathStatInfo(
            dev: raw.dev,
            inode: raw.inode,
            objectType: SiltObjectType(rawDarwinType: raw.obj_type),
            mode: raw.mode,
            uid: raw.uid,
            bsdFlags: SiltBSDFlags(rawValue: raw.bsd_flags),
            linkCount: raw.link_count,
            logicalSize: raw.logical_size,
            physicalSize: raw.physical_size,
            mtimeSec: raw.mtime_sec,
            atimeSec: raw.atime_sec
        )
    }

    public static func volumeInfo(for path: String) throws -> VolumeStatFSInfo {
        var raw = silt_volume_info_t()
        let err = path.withCString { cPath in
            silt_get_volume_info(cPath, &raw)
        }
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_get_volume_info", path: path)
        }
        let mountPoint = withUnsafePointer(to: &raw.mount_point) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
        }
        let fsTypeName = withUnsafePointer(to: &raw.fs_type_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
        }
        return VolumeStatFSInfo(
            mountPoint: mountPoint,
            fsTypeName: fsTypeName,
            fsid0: raw.fsid_val0,
            fsid1: raw.fsid_val1,
            blockSize: raw.block_size,
            totalBytes: raw.total_bytes,
            freeBytes: raw.free_bytes,
            availableBytes: raw.avail_bytes,
            isAPFS: raw.is_apfs
        )
    }

    public static func cloneFile(from sourcePath: String, to destinationPath: String) throws {
        let err = sourcePath.withCString { src in
            destinationPath.withCString { dst in
                silt_clonefile(src, dst)
            }
        }
        if err != 0 {
            throw POSIXBridgeError(errnoCode: err, operation: "silt_clonefile", path: destinationPath)
        }
    }

    public static var currentPID: Int32 {
        silt_current_pid()
    }

    /// Resolves symlinks (including `/var` -> `/private/var`) via POSIX `realpath()`,
    /// falling back to `NSString.standardizingPath` when the path does not yet exist.
    public static func canonicalPath(for path: String) -> String {
        let resolvedPtr = path.withCString { cPath in
            realpath(cPath, nil)
        }
        if let resolvedPtr {
            defer { free(resolvedPtr) }
            return String(cString: resolvedPtr)
        }
        return (path as NSString).standardizingPath
    }
}
