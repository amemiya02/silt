import CSiltDarwin
import Foundation
import os

public struct ScanOptions: Sendable, Hashable {
    public var workerCount: Int
    public var stayOnSameVolume: Bool
    public var maxDepth: Int
    public var excludedAbsolutePaths: Set<String>
    public var progressIntervalMilliseconds: Int

    public init(
        workerCount: Int = min(max(ProcessInfo.processInfo.activeProcessorCount, 4), 8),
        stayOnSameVolume: Bool = true,
        maxDepth: Int = 256,
        excludedAbsolutePaths: Set<String> = [
            "/dev",
            "/Volumes",
            "/System/Volumes/VM",
            "/System/Volumes/Preboot",
            "/System/Volumes/Update",
            "/System/Volumes/Hardware",
            "/System/Volumes/xarts",
            "/System/Volumes/iSCPreboot",
        ],
        progressIntervalMilliseconds: Int = 120
    ) {
        self.workerCount = max(1, min(workerCount, 16))
        self.stayOnSameVolume = stayOnSameVolume
        self.maxDepth = max(1, maxDepth)
        self.excludedAbsolutePaths = excludedAbsolutePaths
        self.progressIntervalMilliseconds = max(25, progressIntervalMilliseconds)
    }
}

public struct ScanProgress: Sendable, Hashable {
    public let filesScanned: UInt64
    public let directoriesScanned: UInt64
    public let physicalBytesScanned: UInt64
    public let logicalBytesScanned: UInt64
    public let accessDeniedCount: Int
    public let elapsedSeconds: Double
    public let currentDirectory: String
}

public enum ScanEvent: Sendable {
    case progress(ScanProgress)
    case completed(ScanArena)
}

/// High-throughput APFS disk scanner backed by `CSiltDarwin.silt_read_dir_bulk()`
/// and a bounded worker pool isolated from Swift Concurrency's cooperative thread pool.
public final class DiskScanner: Sendable {
    public init() {}

    public func scan(
        rootPath: String,
        options: ScanOptions = ScanOptions()
    ) async throws -> ScanArena {
        var finalArena: ScanArena?
        for try await event in scanStream(rootPath: rootPath, options: options) {
            if case .completed(let arena) = event {
                finalArena = arena
            }
        }
        guard let arena = finalArena else {
            throw CancellationError()
        }
        return arena
    }

    public func scanStream(
        rootPath: String,
        options: ScanOptions = ScanOptions()
    ) -> AsyncThrowingStream<ScanEvent, Error> {
        AsyncThrowingStream { continuation in
            let cancelFlag = AtomicCancelFlag()
            continuation.onTermination = { @Sendable _ in
                cancelFlag.cancel()
            }

            // Launch coordinator on a dedicated OS pthread/DispatchQueue outside Swift's cooperative pool.
            let coordinatorQueue = DispatchQueue(
                label: "io.github.silt.scanner.coordinator",
                qos: .userInitiated
            )
            coordinatorQueue.async {
                do {
                    let arena = try self.runBlockingScan(
                        rootPath: rootPath,
                        options: options,
                        cancelFlag: cancelFlag,
                        onProgress: { progress in
                            continuation.yield(.progress(progress))
                        }
                    )
                    if cancelFlag.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.yield(.completed(arena))
                        continuation.finish()
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func runBlockingScan(
        rootPath: String,
        options: ScanOptions,
        cancelFlag: AtomicCancelFlag,
        onProgress: @escaping @Sendable (ScanProgress) -> Void
    ) throws -> ScanArena {
        let startTime = CFAbsoluteTimeGetCurrent()
        let canonicalRoot = Self.normalizeRootPath(rootPath)
        let rootStat = try DarwinBridge.statEntry(at: canonicalRoot, followSymlinks: false)
        guard rootStat.objectType == .directory else {
            throw POSIXBridgeError(errnoCode: ENOTDIR, operation: "DiskScanner.scan", path: canonicalRoot)
        }

        let rootName = (canonicalRoot == "/")
            ? "/"
            : ((canonicalRoot as NSString).lastPathComponent)

        var excludedPaths = options.excludedAbsolutePaths
        if canonicalRoot == "/" {
            // Avoid double counting macOS firmlinked Data volume when scanning "/"
            excludedPaths.insert("/System/Volumes/Data")
        }

        let builder = ArenaBuilder(
            rootPath: canonicalRoot,
            rootName: rootName,
            rootStat: rootStat
        )
        let deduplicator = HardlinkDeduplicator()
        let workQueue = BoundedWorkQueue(initialTask: ScanDirTask(
            nodeIndex: 0,
            path: canonicalRoot,
            depth: 0
        ))
        let progressTracker = ProgressReporter(
            startTime: startTime,
            intervalSeconds: Double(options.progressIntervalMilliseconds) / 1000.0,
            onProgress: onProgress
        )

        let workerCount = options.workerCount
        let group = DispatchGroup()
        let workerQueue = DispatchQueue(
            label: "io.github.silt.scanner.workers",
            qos: .userInitiated,
            attributes: .concurrent
        )

        let expectedDev = rootStat.dev
        let stayOnSameVolume = options.stayOnSameVolume
        let maxDepth = options.maxDepth
        let frozenExcluded = excludedPaths

        for _ in 0..<workerCount {
            group.enter()
            workerQueue.async {
                defer { group.leave() }
                Self.workerLoop(
                    workQueue: workQueue,
                    builder: builder,
                    deduplicator: deduplicator,
                    progressTracker: progressTracker,
                    cancelFlag: cancelFlag,
                    expectedDev: expectedDev,
                    stayOnSameVolume: stayOnSameVolume,
                    maxDepth: maxDepth,
                    excludedPaths: frozenExcluded
                )
            }
        }

        group.wait()

        if cancelFlag.isCancelled {
            throw CancellationError()
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        return builder.finalize(
            hardlinkStats: deduplicator.snapshotStats(),
            durationSeconds: elapsed
        )
    }

    private static func workerLoop(
        workQueue: BoundedWorkQueue,
        builder: ArenaBuilder,
        deduplicator: HardlinkDeduplicator,
        progressTracker: ProgressReporter,
        cancelFlag: AtomicCancelFlag,
        expectedDev: Int32,
        stayOnSameVolume: Bool,
        maxDepth: Int,
        excludedPaths: Set<String>
    ) {
        let bufSize = Int(SILT_BULK_BUFFER_DEFAULT_SIZE)
        let bulkBuf = silt_bulk_buffer_create(bufSize)
        defer { silt_bulk_buffer_destroy(bulkBuf) }

        var localBatch: [RawDirEntry] = []
        localBatch.reserveCapacity(128)

        while let task = workQueue.pop(cancelFlag: cancelFlag) {
            defer { workQueue.taskFinished() }
            if cancelFlag.isCancelled {
                break
            }

            localBatch.removeAll(keepingCapacity: true)
            let readErr = Self.readDirectoryRaw(
                path: task.path,
                reusableBuffer: bulkBuf,
                bufferSize: bufSize,
                into: &localBatch
            )

            if readErr != 0 {
                builder.recordDirectoryReadError(nodeIndex: task.nodeIndex, errnoCode: readErr)
                progressTracker.recordAccessDenied(path: task.path)
                continue
            }

            if localBatch.isEmpty {
                continue
            }

            var subdirsToEnqueue: [ScanDirTask] = []
            var filesInDir: UInt64 = 0
            var physInDir: UInt64 = 0
            var logInDir: UInt64 = 0

            // Compute hardlink dedup before acquiring the arena append lock.
            for idx in 0..<localBatch.count {
                if localBatch[idx].objectType == .regularFile {
                    filesInDir += 1
                    logInDir &+= localBatch[idx].logicalSize
                    if localBatch[idx].linkCount > 1 && localBatch[idx].inode != 0 {
                        localBatch[idx].isSharedHardlink = true
                        let firstSeen = deduplicator.registerIfFirstSeen(
                            dev: localBatch[idx].dev,
                            inode: localBatch[idx].inode,
                            physicalBytes: localBatch[idx].physicalSize
                        )
                        if !firstSeen {
                            localBatch[idx].isHardlinkDuplicate = true
                            localBatch[idx].effectivePhysicalSize = 0
                        } else {
                            localBatch[idx].effectivePhysicalSize = localBatch[idx].physicalSize
                            physInDir &+= localBatch[idx].physicalSize
                        }
                    } else {
                        localBatch[idx].effectivePhysicalSize = localBatch[idx].physicalSize
                        physInDir &+= localBatch[idx].physicalSize
                    }
                }
            }

            let appendedDirIndices = builder.appendChildren(
                parentIndex: task.nodeIndex,
                entries: localBatch
            )

            if task.depth < maxDepth {
                let prefix = task.path == "/" ? "/" : (task.path + "/")
                for (childIdx, rawIdx) in appendedDirIndices {
                    let raw = localBatch[rawIdx]
                    if raw.isMountpoint && stayOnSameVolume {
                        continue
                    }
                    if stayOnSameVolume && expectedDev != 0 && raw.dev != 0 && raw.dev != expectedDev {
                        continue
                    }
                    let childName = String(decoding: raw.nameUTF8, as: UTF8.self)
                    let childPath = prefix + childName
                    if excludedPaths.contains(childPath) {
                        continue
                    }
                    subdirsToEnqueue.append(ScanDirTask(
                        nodeIndex: childIdx,
                        path: childPath,
                        depth: task.depth + 1
                    ))
                }
            }

            if !subdirsToEnqueue.isEmpty {
                workQueue.pushBatch(subdirsToEnqueue)
            }

            progressTracker.recordDirectoryScanned(
                files: filesInDir,
                physicalBytes: physInDir,
                logicalBytes: logInDir,
                currentDir: task.path
            )
        }
    }

    private static func readDirectoryRaw(
        path: String,
        reusableBuffer: UnsafeMutableRawPointer?,
        bufferSize: Int,
        into batch: inout [RawDirEntry]
    ) -> Int32 {
        final class Box {
            var entries: [RawDirEntry] = []
        }
        let box = Box()
        swap(&box.entries, &batch)
        defer { swap(&box.entries, &batch) }

        return path.withCString { cPath in
            withExtendedLifetime(box) {
                let ctx = Unmanaged.passUnretained(box).toOpaque()
                return silt_read_dir_bulk(
                    cPath,
                    reusableBuffer,
                    bufferSize,
                    nil,
                    { entryPtr, rawCtx in
                        guard let entryPtr, let rawCtx else { return false }
                        let collector = Unmanaged<Box>.fromOpaque(rawCtx).takeUnretainedValue()
                        let e = entryPtr.pointee
                        guard let namePtr = e.name, e.name_len > 0 else { return true }
                        let bytePtr = UnsafeRawPointer(namePtr).assumingMemoryBound(to: UInt8.self)
                        let nameBytes = Array(UnsafeBufferPointer(start: bytePtr, count: Int(e.name_len)))
                        collector.entries.append(
                            RawDirEntry(
                                nameUTF8: nameBytes,
                                objectType: SiltObjectType(rawDarwinType: e.obj_type),
                                isMountpoint: e.is_mountpoint != 0,
                                dev: e.dev,
                                inode: e.inode,
                                logicalSize: e.logical_size,
                                physicalSize: e.physical_size,
                                effectivePhysicalSize: e.physical_size,
                                mtimeSec: e.mtime_sec,
                                atimeSec: e.atime_sec,
                                bsdFlags: e.bsd_flags,
                                linkCount: e.link_count,
                                entryError: e.entry_error,
                                isHardlinkDuplicate: false,
                                isSharedHardlink: false
                            )
                        )
                        return true
                    },
                    ctx
                )
            }
        }
    }

    private static func normalizeRootPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let canonical = DarwinBridge.canonicalPath(for: expanded)
        if canonical.count > 1 && canonical.hasSuffix("/") {
            return String(canonical.dropLast())
        }
        return canonical
    }
}

private struct RawDirEntry {
    let nameUTF8: [UInt8]
    let objectType: SiltObjectType
    let isMountpoint: Bool
    let dev: Int32
    let inode: UInt64
    let logicalSize: UInt64
    let physicalSize: UInt64
    var effectivePhysicalSize: UInt64
    let mtimeSec: Int64
    let atimeSec: Int64
    let bsdFlags: UInt32
    let linkCount: UInt32
    let entryError: UInt32
    var isHardlinkDuplicate: Bool
    var isSharedHardlink: Bool
}

private struct ScanDirTask: Sendable {
    let nodeIndex: UInt32
    let path: String
    let depth: Int
}

private final class AtomicCancelFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    func cancel() { state.withLock { $0 = true } }
    var isCancelled: Bool { state.withLock { $0 } }
}

private final class BoundedWorkQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var stack: [ScanDirTask] = []
    private var activeWorkers: Int = 0

    init(initialTask: ScanDirTask) {
        self.stack.reserveCapacity(1024)
        self.stack.append(initialTask)
    }

    func pushBatch(_ tasks: [ScanDirTask]) {
        condition.lock()
        stack.append(contentsOf: tasks)
        if tasks.count == 1 {
            condition.signal()
        } else {
            condition.broadcast()
        }
        condition.unlock()
    }

    func pop(cancelFlag: AtomicCancelFlag) -> ScanDirTask? {
        condition.lock()
        defer { condition.unlock() }

        while stack.isEmpty {
            if cancelFlag.isCancelled || activeWorkers == 0 {
                condition.broadcast()
                return nil
            }
            condition.wait(until: Date().addingTimeInterval(0.05))
        }

        if cancelFlag.isCancelled {
            stack.removeAll()
            condition.broadcast()
            return nil
        }

        activeWorkers += 1
        return stack.removeLast()
    }

    func taskFinished() {
        condition.lock()
        activeWorkers -= 1
        if activeWorkers == 0 && stack.isEmpty {
            condition.broadcast()
        }
        condition.unlock()
    }
}

private final class ArenaBuilder: Sendable {
    private struct State: Sendable {
        var nodes: ContiguousArray<EntryNode>
        var stringPool: UTF8StringPool
        var accessDeniedCount: Int
    }

    private let rootPath: String
    private let rootDev: Int32
    private let lock: OSAllocatedUnfairLock<State>

    init(rootPath: String, rootName: String, rootStat: PathStatInfo) {
        var pool = UTF8StringPool(initialCapacity: 256 * 1024)
        let (off, len) = pool.append(rootName)
        var nodes = ContiguousArray<EntryNode>()
        nodes.reserveCapacity(16_384)
        var flags: EntryNodeFlags = [.isRoot]
        if rootStat.bsdFlags.isProtected {
            flags.insert(.isProtected)
        }
        nodes.append(
            EntryNode(
                parentIndex: EntryNode.noIndex,
                nameOffset: off,
                nameLength: len,
                objectType: .directory,
                flags: flags,
                dev: rootStat.dev,
                linkCount: rootStat.linkCount,
                bsdFlags: rootStat.bsdFlags.rawValue,
                subtreeFileCount: 0,
                subtreeDirCount: 0,
                inode: rootStat.inode,
                logicalBytes: 0,
                physicalBytes: 0,
                mtimeSec: rootStat.mtimeSec,
                atimeSec: rootStat.atimeSec,
                latestDescendantMtimeSec: rootStat.mtimeSec
            )
        )
        self.rootPath = rootPath
        self.rootDev = rootStat.dev
        self.lock = OSAllocatedUnfairLock(
            initialState: State(nodes: nodes, stringPool: pool, accessDeniedCount: 0)
        )
    }

    func recordDirectoryReadError(nodeIndex: UInt32, errnoCode: Int32) {
        lock.withLock { state in
            let idx = Int(nodeIndex)
            if idx >= 0 && idx < state.nodes.count {
                state.nodes[idx].flags.insert(.hasAccessError)
            }
            if errnoCode == EACCES || errnoCode == EPERM {
                state.accessDeniedCount += 1
            }
        }
    }

    /// Appends all children of `parentIndex` in a single critical section.
    /// Returns `(childNodeIndex, rawEntryIndex)` pairs for child subdirectories.
    func appendChildren(
        parentIndex: UInt32,
        entries: [RawDirEntry]
    ) -> [(UInt32, Int)] {
        lock.withLock { state in
            var dirPairs: [(UInt32, Int)] = []
            var headChild = state.nodes[Int(parentIndex)].firstChildIndex

            for (rawIdx, raw) in entries.enumerated() {
                let (nameOffset, nameLength) = raw.nameUTF8.withUnsafeBufferPointer { buf in
                    state.stringPool.append(utf8Bytes: buf)
                }

                var flags: EntryNodeFlags = []
                if raw.isMountpoint { flags.insert(.isMountpoint) }
                let bsd = SiltBSDFlags(rawValue: raw.bsdFlags)
                if bsd.isProtected { flags.insert(.isProtected) }
                if bsd.contains(.compressed) { flags.insert(.isCompressed) }
                if raw.isHardlinkDuplicate { flags.insert(.isHardlinkDuplicate) }
                if raw.isSharedHardlink { flags.insert(.isSharedHardlink) }
                if raw.entryError != 0 { flags.insert(.hasAccessError) }

                let childIndex = UInt32(state.nodes.count)
                let isFile = raw.objectType == .regularFile
                let node = EntryNode(
                    parentIndex: parentIndex,
                    firstChildIndex: EntryNode.noIndex,
                    nextSiblingIndex: headChild,
                    nameOffset: nameOffset,
                    nameLength: nameLength,
                    objectType: raw.objectType,
                    flags: flags,
                    dev: raw.dev,
                    linkCount: raw.linkCount,
                    bsdFlags: raw.bsdFlags,
                    subtreeFileCount: isFile ? 1 : 0,
                    subtreeDirCount: 0,
                    inode: raw.inode,
                    logicalBytes: isFile ? raw.logicalSize : 0,
                    physicalBytes: isFile ? raw.effectivePhysicalSize : 0,
                    mtimeSec: raw.mtimeSec,
                    atimeSec: raw.atimeSec,
                    latestDescendantMtimeSec: raw.mtimeSec
                )
                state.nodes.append(node)
                headChild = childIndex

                if raw.objectType == .directory {
                    dirPairs.append((childIndex, rawIdx))
                }
            }

            state.nodes[Int(parentIndex)].firstChildIndex = headChild
            return dirPairs
        }
    }

    /// Performs a single O(N) reverse-order rollup pass exploiting the invariant `parentIndex < childIndex`.
    func finalize(
        hardlinkStats: HardlinkDeduplicationStats,
        durationSeconds: Double
    ) -> ScanArena {
        lock.withLock { state in
            if state.nodes.count > 1 {
                for i in stride(from: state.nodes.count - 1, through: 1, by: -1) {
                    let child = state.nodes[i]
                    let pIdx = Int(child.parentIndex)
                    guard pIdx >= 0 && pIdx < i else { continue }

                    state.nodes[pIdx].physicalBytes &+= child.physicalBytes
                    state.nodes[pIdx].logicalBytes &+= child.logicalBytes
                    state.nodes[pIdx].subtreeFileCount &+= child.subtreeFileCount
                    state.nodes[pIdx].subtreeDirCount &+= child.subtreeDirCount + (child.isDirectory ? 1 : 0)
                    if child.latestDescendantMtimeSec > state.nodes[pIdx].latestDescendantMtimeSec {
                        state.nodes[pIdx].latestDescendantMtimeSec = child.latestDescendantMtimeSec
                    }
                }
            }

            return ScanArena(
                rootPath: rootPath,
                rootDev: rootDev,
                nodes: state.nodes,
                stringPool: state.stringPool,
                hardlinkStats: hardlinkStats,
                accessDeniedCount: state.accessDeniedCount,
                scanDurationSeconds: durationSeconds
            )
        }
    }
}

private final class ProgressReporter: Sendable {
    private struct State: Sendable {
        var files: UInt64 = 0
        var dirs: UInt64 = 0
        var physBytes: UInt64 = 0
        var logBytes: UInt64 = 0
        var denied: Int = 0
        var lastEmitTime: Double
    }

    private let startTime: Double
    private let intervalSeconds: Double
    private let onProgress: @Sendable (ScanProgress) -> Void
    private let lock: OSAllocatedUnfairLock<State>

    init(
        startTime: Double,
        intervalSeconds: Double,
        onProgress: @escaping @Sendable (ScanProgress) -> Void
    ) {
        self.startTime = startTime
        self.intervalSeconds = intervalSeconds
        self.onProgress = onProgress
        self.lock = OSAllocatedUnfairLock(initialState: State(lastEmitTime: startTime))
    }

    func recordAccessDenied(path: String) {
        let maybeEmit: ScanProgress? = lock.withLock { state in
            state.denied += 1
            return maybeSnapshot(state: &state, currentDir: path)
        }
        if let progress = maybeEmit {
            onProgress(progress)
        }
    }

    func recordDirectoryScanned(
        files: UInt64,
        physicalBytes: UInt64,
        logicalBytes: UInt64,
        currentDir: String
    ) {
        let maybeEmit: ScanProgress? = lock.withLock { state in
            state.dirs += 1
            state.files &+= files
            state.physBytes &+= physicalBytes
            state.logBytes &+= logicalBytes
            return maybeSnapshot(state: &state, currentDir: currentDir)
        }
        if let progress = maybeEmit {
            onProgress(progress)
        }
    }

    private func maybeSnapshot(state: inout State, currentDir: String) -> ScanProgress? {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - state.lastEmitTime >= intervalSeconds else {
            return nil
        }
        state.lastEmitTime = now
        return ScanProgress(
            filesScanned: state.files,
            directoriesScanned: state.dirs,
            physicalBytesScanned: state.physBytes,
            logicalBytesScanned: state.logBytes,
            accessDeniedCount: state.denied,
            elapsedSeconds: now - startTime,
            currentDirectory: currentDir
        )
    }
}
