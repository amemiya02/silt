import Foundation

public struct EntryNodeFlags: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let isRoot = EntryNodeFlags(rawValue: 1 << 0)
    public static let isMountpoint = EntryNodeFlags(rawValue: 1 << 1)
    public static let isProtected = EntryNodeFlags(rawValue: 1 << 2)
    public static let isCompressed = EntryNodeFlags(rawValue: 1 << 3)
    public static let isHardlinkDuplicate = EntryNodeFlags(rawValue: 1 << 4)
    public static let isSharedHardlink = EntryNodeFlags(rawValue: 1 << 5)
    public static let hasAccessError = EntryNodeFlags(rawValue: 1 << 6)
}

/// Zero-ARC packed filesystem node stored in a contiguous memory arena.
/// Contains strictly value-type scalar fields with UInt32 indices (`UInt32.max` sentinel for nil).
public struct EntryNode: Sendable, Hashable {
    public static let noIndex: UInt32 = UInt32.max

    public var parentIndex: UInt32
    public var firstChildIndex: UInt32
    public var nextSiblingIndex: UInt32
    public var nameOffset: UInt32
    public var nameLength: UInt16
    public var objectType: SiltObjectType
    public var flags: EntryNodeFlags
    public var dev: Int32
    public var linkCount: UInt32
    public var bsdFlags: UInt32
    public var subtreeFileCount: UInt32
    public var subtreeDirCount: UInt32
    public var inode: UInt64
    public var logicalBytes: UInt64
    public var physicalBytes: UInt64
    public var mtimeSec: Int64
    public var atimeSec: Int64
    public var latestDescendantMtimeSec: Int64

    public init(
        parentIndex: UInt32,
        firstChildIndex: UInt32 = EntryNode.noIndex,
        nextSiblingIndex: UInt32 = EntryNode.noIndex,
        nameOffset: UInt32,
        nameLength: UInt16,
        objectType: SiltObjectType,
        flags: EntryNodeFlags = [],
        dev: Int32 = 0,
        linkCount: UInt32 = 1,
        bsdFlags: UInt32 = 0,
        subtreeFileCount: UInt32 = 0,
        subtreeDirCount: UInt32 = 0,
        inode: UInt64 = 0,
        logicalBytes: UInt64 = 0,
        physicalBytes: UInt64 = 0,
        mtimeSec: Int64 = 0,
        atimeSec: Int64 = 0,
        latestDescendantMtimeSec: Int64 = 0
    ) {
        self.parentIndex = parentIndex
        self.firstChildIndex = firstChildIndex
        self.nextSiblingIndex = nextSiblingIndex
        self.nameOffset = nameOffset
        self.nameLength = nameLength
        self.objectType = objectType
        self.flags = flags
        self.dev = dev
        self.linkCount = linkCount
        self.bsdFlags = bsdFlags
        self.subtreeFileCount = subtreeFileCount
        self.subtreeDirCount = subtreeDirCount
        self.inode = inode
        self.logicalBytes = logicalBytes
        self.physicalBytes = physicalBytes
        self.mtimeSec = mtimeSec
        self.atimeSec = atimeSec
        self.latestDescendantMtimeSec = latestDescendantMtimeSec
    }

    public var isDirectory: Bool {
        objectType == .directory
    }

    public var isSparse: Bool {
        objectType == .regularFile && logicalBytes > 0 && physicalBytes < logicalBytes && (logicalBytes - physicalBytes) >= 4096
    }

    public var sparseSavingsBytes: UInt64 {
        logicalBytes > physicalBytes ? logicalBytes - physicalBytes : 0
    }
}

/// Flat contiguous UTF-8 byte buffer storing all scanned filenames without per-string ARC allocations.
public struct UTF8StringPool: Sendable {
    public private(set) var bytes: ContiguousArray<UInt8>

    public init(initialCapacity: Int = 128 * 1024) {
        self.bytes = ContiguousArray<UInt8>()
        self.bytes.reserveCapacity(initialCapacity)
    }

    @discardableResult
    public mutating func append(utf8Bytes: UnsafeBufferPointer<UInt8>) -> (offset: UInt32, length: UInt16) {
        let clampedCount = min(utf8Bytes.count, Int(UInt16.max))
        guard bytes.count + clampedCount <= Int(UInt32.max) else {
            return (0, 0)
        }
        let offset = UInt32(bytes.count)
        if clampedCount > 0, let base = utf8Bytes.baseAddress {
            bytes.append(contentsOf: UnsafeBufferPointer(start: base, count: clampedCount))
        }
        return (offset, UInt16(clampedCount))
    }

    @discardableResult
    public mutating func append(_ string: String) -> (offset: UInt32, length: UInt16) {
        var copy = string
        return copy.withUTF8 { buf in
            append(utf8Bytes: buf)
        }
    }

    public func decodeString(offset: UInt32, length: UInt16) -> String {
        let start = Int(offset)
        let len = Int(length)
        guard len > 0, start >= 0, start + len <= bytes.count else {
            return ""
        }
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return "" }
            let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: len)
            return String(decoding: slice, as: UTF8.self)
        }
    }

    public func equals(offset: UInt32, length: UInt16, utf8Target: [UInt8]) -> Bool {
        let len = Int(length)
        guard len == utf8Target.count else { return false }
        let start = Int(offset)
        guard start >= 0, start + len <= bytes.count else { return false }
        return bytes.withUnsafeBufferPointer { poolBuf in
            utf8Target.withUnsafeBufferPointer { targetBuf in
                guard let p = poolBuf.baseAddress, let t = targetBuf.baseAddress else {
                    return len == 0
                }
                return memcmp(p.advanced(by: start), t, len) == 0
            }
        }
    }

    public func equals(offset: UInt32, length: UInt16, string: String) -> Bool {
        let len = Int(length)
        guard len == string.utf8.count else { return false }
        let start = Int(offset)
        guard start >= 0, start + len <= bytes.count else { return false }
        var copy = string
        return copy.withUTF8 { targetBuf in
            bytes.withUnsafeBufferPointer { poolBuf in
                guard let p = poolBuf.baseAddress, let t = targetBuf.baseAddress else {
                    return len == 0
                }
                return memcmp(p.advanced(by: start), t, len) == 0
            }
        }
    }

    public var byteCount: Int { bytes.count }
}

public struct HardlinkDeduplicationStats: Sendable, Hashable, Codable {
    public let uniqueSharedInodes: Int
    public let duplicateLinksSkipped: Int
    public let deduplicatedPhysicalBytes: UInt64

    public init(
        uniqueSharedInodes: Int = 0,
        duplicateLinksSkipped: Int = 0,
        deduplicatedPhysicalBytes: UInt64 = 0
    ) {
        self.uniqueSharedInodes = uniqueSharedInodes
        self.duplicateLinksSkipped = duplicateLinksSkipped
        self.deduplicatedPhysicalBytes = deduplicatedPhysicalBytes
    }
}

/// Immutable, `Sendable` snapshot of a completed filesystem scan stored in a flat zero-ARC arena.
public struct ScanArena: Sendable {
    public let rootPath: String
    public let rootDev: Int32
    public let nodes: ContiguousArray<EntryNode>
    public let stringPool: UTF8StringPool
    public let hardlinkStats: HardlinkDeduplicationStats
    public let accessDeniedCount: Int
    public let scanDurationSeconds: Double
    public let scannedAt: Date

    public init(
        rootPath: String,
        rootDev: Int32,
        nodes: ContiguousArray<EntryNode>,
        stringPool: UTF8StringPool,
        hardlinkStats: HardlinkDeduplicationStats,
        accessDeniedCount: Int,
        scanDurationSeconds: Double,
        scannedAt: Date = Date()
    ) {
        self.rootPath = rootPath
        self.rootDev = rootDev
        self.nodes = nodes
        self.stringPool = stringPool
        self.hardlinkStats = hardlinkStats
        self.accessDeniedCount = accessDeniedCount
        self.scanDurationSeconds = scanDurationSeconds
        self.scannedAt = scannedAt
    }

    public var rootIndex: UInt32 { 0 }
    public var nodeCount: Int { nodes.count }

    public var rootNode: EntryNode {
        nodes[0]
    }

    public var totalPhysicalBytes: UInt64 {
        nodes.isEmpty ? 0 : nodes[0].physicalBytes
    }

    public var totalLogicalBytes: UInt64 {
        nodes.isEmpty ? 0 : nodes[0].logicalBytes
    }

    public var totalFiles: UInt32 {
        nodes.isEmpty ? 0 : nodes[0].subtreeFileCount
    }

    public var totalDirectories: UInt32 {
        nodes.isEmpty ? 0 : nodes[0].subtreeDirCount
    }

    public func name(of index: UInt32) -> String {
        let i = Int(index)
        guard i >= 0, i < nodes.count else { return "" }
        let node = nodes[i]
        return stringPool.decodeString(offset: node.nameOffset, length: node.nameLength)
    }

    public func nameEquals(_ target: String, at index: UInt32) -> Bool {
        let i = Int(index)
        guard i >= 0, i < nodes.count else { return false }
        let node = nodes[i]
        return stringPool.equals(offset: node.nameOffset, length: node.nameLength, string: target)
    }

    /// Lazily reconstructs the full POSIX path for a given node index without storing paths per node.
    public func path(of index: UInt32) -> String {
        let idx = Int(index)
        guard idx >= 0, idx < nodes.count else { return "" }
        if index == 0 {
            return rootPath
        }

        var chain: [UInt32] = []
        chain.reserveCapacity(16)
        var current = index
        while current != 0 && current != EntryNode.noIndex {
            chain.append(current)
            current = nodes[Int(current)].parentIndex
        }

        var buffer: [UInt8] = []
        var estimatedLen = rootPath.utf8.count
        for nodeIdx in chain {
            estimatedLen += 1 + Int(nodes[Int(nodeIdx)].nameLength)
        }
        buffer.reserveCapacity(estimatedLen)

        let rootIsSlash = rootPath == "/"
        if !rootIsSlash {
            buffer.append(contentsOf: rootPath.utf8)
        }

        stringPool.bytes.withUnsafeBufferPointer { poolBuf in
            guard let base = poolBuf.baseAddress else { return }
            for nodeIdx in chain.reversed() {
                let node = nodes[Int(nodeIdx)]
                buffer.append(0x2F) // '/'
                let start = Int(node.nameOffset)
                let len = Int(node.nameLength)
                if len > 0 && start + len <= poolBuf.count {
                    buffer.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: start), count: len))
                }
            }
        }

        if buffer.isEmpty {
            return "/"
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    public func forEachChild(of parentIndex: UInt32, _ body: (UInt32) -> Void) {
        let p = Int(parentIndex)
        guard p >= 0, p < nodes.count else { return }
        var child = nodes[p].firstChildIndex
        while child != EntryNode.noIndex {
            body(child)
            child = nodes[Int(child)].nextSiblingIndex
        }
    }

    public func children(of parentIndex: UInt32) -> [UInt32] {
        var result: [UInt32] = []
        forEachChild(of: parentIndex) { result.append($0) }
        return result
    }

    public func childrenSortedByPhysicalSize(of parentIndex: UInt32) -> [UInt32] {
        var result = children(of: parentIndex)
        result.sort { lhs, rhs in
            let a = nodes[Int(lhs)]
            let b = nodes[Int(rhs)]
            if a.physicalBytes != b.physicalBytes {
                return a.physicalBytes > b.physicalBytes
            }
            return a.logicalBytes > b.logicalBytes
        }
        return result
    }

    public func findChild(named name: String, of parentIndex: UInt32) -> UInt32? {
        let p = Int(parentIndex)
        guard p >= 0, p < nodes.count else { return nil }
        var child = nodes[p].firstChildIndex
        while child != EntryNode.noIndex {
            if nameEquals(name, at: child) {
                return child
            }
            child = nodes[Int(child)].nextSiblingIndex
        }
        return nil
    }

    public func hasChild(named name: String, of parentIndex: UInt32) -> Bool {
        findChild(named: name, of: parentIndex) != nil
    }

    public func nodeIndex(forPath targetPath: String) -> UInt32? {
        let normalized = targetPath.hasSuffix("/") && targetPath.count > 1
            ? String(targetPath.dropLast())
            : targetPath

        if normalized == rootPath {
            return 0
        }

        let relative: Substring
        if rootPath == "/" {
            guard normalized.hasPrefix("/") else { return nil }
            relative = normalized.dropFirst()
        } else {
            let prefix = rootPath + "/"
            guard normalized.hasPrefix(prefix) else { return nil }
            relative = normalized.dropFirst(prefix.count)
        }

        var current: UInt32 = 0
        for component in relative.split(separator: "/") {
            guard let next = findChild(named: String(component), of: current) else {
                return nil
            }
            current = next
        }
        return current
    }

    /// Computes approximate in-memory footprint of the flat arena in bytes.
    public var memoryFootprintBytes: Int {
        nodes.count * MemoryLayout<EntryNode>.stride + stringPool.byteCount
    }
}
