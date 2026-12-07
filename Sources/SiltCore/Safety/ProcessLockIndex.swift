import Foundation

/// Path-component trie indexing all open vnode file descriptors and current working directories
/// gathered from `libproc`. Enables sub-millisecond subtree lock checks across 1,000+ candidates.
public final class ProcessLockIndex: Sendable {
    private static let ioQueue = DispatchQueue(
        label: "io.github.silt.safety.proclock",
        qos: .userInitiated
    )

    private final class TrieNode: @unchecked Sendable {
        var children: [String: TrieNode] = [:]
        var directLocks: [ProcessLockRecord] = []
        /// Deduplicated sample of locks at or beneath this directory component.
        var subtreeLocks: [ProcessLockRecord] = []
    }

    private let root: TrieNode
    public let totalLockCount: Int
    public let capturedAt: Date

    public init(locks: [ProcessLockRecord], capturedAt: Date = Date()) {
        let rootNode = TrieNode()
        var inserted = 0
        for lock in locks {
            let normalized = Self.canonicalizeLockPath(lock.lockedPath)
            guard normalized.hasPrefix("/") else { continue }
            inserted += 1

            let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
            var current = rootNode
            Self.appendUniqueSample(lock, into: &current.subtreeLocks)

            for comp in components {
                let key = String(comp)
                let next: TrieNode
                if let existing = current.children[key] {
                    next = existing
                } else {
                    next = TrieNode()
                    current.children[key] = next
                }
                Self.appendUniqueSample(lock, into: &next.subtreeLocks)
                current = next
            }
            if current.directLocks.count < 16 {
                current.directLocks.append(lock)
            }
        }

        self.root = rootNode
        self.totalLockCount = inserted
        self.capturedAt = capturedAt
    }

    /// Captures a fresh live process lock index off Swift Concurrency's cooperative thread pool.
    public static func captureLive(excludeSelf: Bool = true) async throws -> ProcessLockIndex {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let locks = try DarwinBridge.collectProcessLocks(excludeSelf: excludeSelf)
                    continuation.resume(returning: ProcessLockIndex(locks: locks))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Synchronous capture helper intended for non-cooperative background threads and tests.
    public static func captureLiveBlocking(excludeSelf: Bool = true) throws -> ProcessLockIndex {
        let locks = try DarwinBridge.collectProcessLocks(excludeSelf: excludeSelf)
        return ProcessLockIndex(locks: locks)
    }

    /// Returns any active process locks located at `candidatePath` or strictly inside `candidatePath`'s subtree.
    public func locksAffecting(path candidatePath: String) -> [ProcessLockRecord] {
        let canonical = Self.canonicalizeCandidatePath(candidatePath)
        let components = canonical.split(separator: "/", omittingEmptySubsequences: true)
        var current = root
        for comp in components {
            guard let next = current.children[String(comp)] else {
                return []
            }
            current = next
        }
        return current.subtreeLocks
    }

    public func isLocked(path candidatePath: String) -> Bool {
        !locksAffecting(path: candidatePath).isEmpty
    }

    private static func appendUniqueSample(_ lock: ProcessLockRecord, into bucket: inout [ProcessLockRecord]) {
        guard bucket.count < 8 else { return }
        if !bucket.contains(where: { $0.pid == lock.pid && $0.kind == lock.kind }) {
            bucket.append(lock)
        }
    }

    /// Fast zero-syscall canonicalization aligning user paths with macOS kernel vnode paths (`/private/var`, `/private/tmp`).
    private static func canonicalizeLockPath(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        if result == "/var" || result.hasPrefix("/var/") {
            result = "/private" + result
        } else if result == "/tmp" || result.hasPrefix("/tmp/") {
            result = "/private" + result
        } else if result == "/etc" || result.hasPrefix("/etc/") {
            result = "/private" + result
        }
        return result
    }

    private static func canonicalizeCandidatePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let fast = canonicalizeLockPath(expanded)
        if FileManager.default.fileExists(atPath: expanded) {
            return canonicalizeLockPath(DarwinBridge.canonicalPath(for: expanded))
        }
        return fast
    }
}
