import Foundation

public struct RuleEvaluationOptions: Sendable, Hashable {
    public var staleDaysOverride: Int?
    public var minimumSizeBytes: UInt64
    public var includeGlobalPathRules: Bool
    public var includeExternalToolProbes: Bool
    public var filterRuleIDs: Set<String>?
    public var filterCategories: Set<RuleCategory>?
    public var excludeSelfProcessLocks: Bool

    public init(
        staleDaysOverride: Int? = nil,
        minimumSizeBytes: UInt64 = 0,
        includeGlobalPathRules: Bool = false,
        includeExternalToolProbes: Bool = false,
        filterRuleIDs: Set<String>? = nil,
        filterCategories: Set<RuleCategory>? = nil,
        excludeSelfProcessLocks: Bool = true
    ) {
        self.staleDaysOverride = staleDaysOverride
        self.minimumSizeBytes = minimumSizeBytes
        self.includeGlobalPathRules = includeGlobalPathRules
        self.includeExternalToolProbes = includeExternalToolProbes
        self.filterRuleIDs = filterRuleIDs
        self.filterCategories = filterCategories
        self.excludeSelfProcessLocks = excludeSelfProcessLocks
    }
}

public struct RuleHit: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let ruleID: String
    public let ruleName: String
    public let ecosystem: String
    public let category: RuleCategory
    public let description: String
    public let risk: RuleRisk
    public let reclaimMethod: ReclaimMethod
    public let rebuildHint: String
    public let hardlinkNote: String?
    public let path: String
    public let displayName: String
    public let physicalBytes: UInt64
    public let logicalBytes: UInt64
    public let fileCount: UInt32
    public let staleness: ProjectStalenessReport
    public let requiredStaleDays: Int
    public let processLocks: [ProcessLockRecord]
    public let isProtected: Bool
    public let isSparse: Bool
    public let sharedHardlinkDetected: Bool
    public let externalCleanCommand: [String]?

    public var isLocked: Bool { !processLocks.isEmpty }
    public var isStaleEnough: Bool { staleness.idleDays >= requiredStaleDays }

    /// Never auto-checks `caution` rules (e.g. Local AI models), locked items, protected paths, or fresh projects.
    public var defaultSelected: Bool {
        risk == .safe && !isLocked && !isProtected && isStaleEnough
    }

    public var sparseSavingsBytes: UInt64 {
        logicalBytes > physicalBytes ? (logicalBytes - physicalBytes) : 0
    }
}

/// Evaluates declarative YAML `ReclaimRule` packs against a `ScanArena`, global path globs,
/// and external developer tools, enriching every match with Git staleness, BSD safety, and `libproc` lock status.
public final class RuleEngine: Sendable {
    private let pathGuard: ProtectedPathGuard
    private let stalenessEvaluator: ProjectStalenessEvaluator
    private let scanner: DiskScanner

    public init(
        pathGuard: ProtectedPathGuard = ProtectedPathGuard(),
        stalenessEvaluator: ProjectStalenessEvaluator = ProjectStalenessEvaluator(),
        scanner: DiskScanner = DiskScanner()
    ) {
        self.pathGuard = pathGuard
        self.stalenessEvaluator = stalenessEvaluator
        self.scanner = scanner
    }

    public func evaluate(
        arena: ScanArena?,
        rules: [ReclaimRule],
        options: RuleEvaluationOptions = RuleEvaluationOptions(),
        precomputedLockIndex: ProcessLockIndex? = nil,
        installedApps: InstalledAppsInventory? = nil,
        now: Date = Date()
    ) async throws -> [RuleHit] {
        let activeRules = rules.filter { rule in
            if let ids = options.filterRuleIDs, !ids.isEmpty, !ids.contains(rule.id) {
                return false
            }
            if let cats = options.filterCategories, !cats.isEmpty, !cats.contains(rule.category) {
                return false
            }
            return true
        }

        let lockIndex: ProcessLockIndex
        if let precomputedLockIndex {
            lockIndex = precomputedLockIndex
        } else {
            lockIndex = (try? await ProcessLockIndex.captureLive(excludeSelf: options.excludeSelfProcessLocks))
                ?? ProcessLockIndex(locks: [])
        }

        let needsOrphanCheck = activeRules.contains { $0.match.orphanBundleCheck == true }
        let appsInventory: InstalledAppsInventory? = needsOrphanCheck
            ? (installedApps ?? InstalledAppsInventory.scanSystem())
            : installedApps

        var hits: [RuleHit] = []
        var matchedPaths = Set<String>()

        // 1. Arena-backed directoryName matching (zero extra directory walks!)
        if let arena {
            let dirRules = activeRules.filter { !($0.match.directoryNames ?? []).isEmpty }
            if !dirRules.isEmpty {
                let arenaHits = evaluateArenaDirectoryRules(
                    arena: arena,
                    rules: dirRules,
                    options: options,
                    lockIndex: lockIndex,
                    now: now,
                    matchedPaths: &matchedPaths
                )
                hits.append(contentsOf: arenaHits)
            }
        }

        // 2. Path-glob rules (global caches, AI models, orphaned app caches, sparse VM disks)
        if options.includeGlobalPathRules {
            let globRules = activeRules.filter { !($0.match.pathGlobs ?? []).isEmpty && $0.reclaimMethod == .quarantineDelete }
            for rule in globRules {
                let globHits = await evaluatePathGlobRule(
                    rule: rule,
                    arena: arena,
                    options: options,
                    lockIndex: lockIndex,
                    installedApps: appsInventory,
                    now: now,
                    matchedPaths: &matchedPaths
                )
                hits.append(contentsOf: globHits)
            }
        }

        // 3. Safe external command probes (simctl, docker, pnpm store)
        if options.includeExternalToolProbes {
            let extRules = activeRules.filter { $0.reclaimMethod == .externalCommand }
            for rule in extRules {
                if let probe = await ExternalToolProbeAdapter.probe(rule: rule), probe.isActionable {
                    let effectiveMin = max(options.minimumSizeBytes, rule.match.minSizeBytes ?? 0)
                    if probe.estimatedReclaimableBytes >= effectiveMin || options.minimumSizeBytes == 0 {
                        let reqStale = options.staleDaysOverride ?? rule.defaultStaleDays
                        let staleness = ProjectStalenessReport(
                            lastActiveDate: now,
                            idleDays: max(reqStale, 0),
                            signalSource: .artifactMtime,
                            projectRootPath: nil
                        )
                        hits.append(
                            RuleHit(
                                id: "\(rule.id)::\(probe.summaryText)",
                                ruleID: rule.id,
                                ruleName: rule.name,
                                ecosystem: rule.ecosystem,
                                category: rule.category,
                                description: rule.description,
                                risk: rule.risk,
                                reclaimMethod: .externalCommand,
                                rebuildHint: rule.rebuildHint,
                                hardlinkNote: rule.hardlinkNote,
                                path: probe.summaryText,
                                displayName: probe.summaryText,
                                physicalBytes: probe.estimatedReclaimableBytes,
                                logicalBytes: probe.estimatedReclaimableBytes,
                                fileCount: UInt32(max(0, probe.itemCount)),
                                staleness: staleness,
                                requiredStaleDays: reqStale,
                                processLocks: [],
                                isProtected: false,
                                isSparse: false,
                                sharedHardlinkDetected: rule.hardlinkNote != nil,
                                externalCleanCommand: rule.externalCleanCommand
                            )
                        )
                    }
                }
            }
        }

        hits.sort { lhs, rhs in
            if lhs.physicalBytes != rhs.physicalBytes {
                return lhs.physicalBytes > rhs.physicalBytes
            }
            return lhs.path < rhs.path
        }

        return hits
    }

    private func evaluateArenaDirectoryRules(
        arena: ScanArena,
        rules: [ReclaimRule],
        options: RuleEvaluationOptions,
        lockIndex: ProcessLockIndex,
        now: Date,
        matchedPaths: inout Set<String>
    ) -> [RuleHit] {
        // Build lookup map from directory name -> candidate rules for O(1) dispatch
        var rulesByDirName: [String: [ReclaimRule]] = [:]
        for rule in rules {
            for dirName in rule.match.directoryNames ?? [] {
                rulesByDirName[dirName, default: []].append(rule)
            }
        }

        var results: [RuleHit] = []

        // Top-down DFS over ScanArena so matching a parent artifact (e.g. node_modules) skips descending into it!
        func visit(nodeIdx: UInt32) {
            let node = arena.nodes[Int(nodeIdx)]
            guard node.isDirectory else { return }

            if nodeIdx != arena.rootIndex {
                let name = arena.name(of: nodeIdx)
                if let candidateRules = rulesByDirName[name] {
                    let parentIdx = node.parentIndex
                    let fullPath = arena.path(of: nodeIdx)

                    for rule in candidateRules {
                        if let reqSiblings = rule.match.requiredSiblingFiles, !reqSiblings.isEmpty {
                            guard parentIdx != EntryNode.noIndex else { continue }
                            let hasSibling = reqSiblings.contains { siblingName in
                                arena.hasChild(named: siblingName, of: parentIdx)
                            }
                            if !hasSibling { continue }
                        }

                        if let excluded = rule.match.excludedPaths, Self.matchesAnyGlob(path: fullPath, globs: excluded) {
                            continue
                        }

                        let effectiveMin = max(options.minimumSizeBytes, rule.match.minSizeBytes ?? 0)
                        guard node.physicalBytes >= effectiveMin else { continue }

                        if !matchedPaths.insert(fullPath).inserted {
                            return
                        }

                        if let hit = buildHit(
                            rule: rule,
                            path: fullPath,
                            physicalBytes: node.physicalBytes,
                            logicalBytes: node.logicalBytes,
                            fileCount: node.subtreeFileCount,
                            sharedHardlinkDetected: node.flags.contains(.isSharedHardlink) || hasSharedHardlinksInSubtree(arena: arena, root: nodeIdx),
                            isSparseHint: node.isSparse,
                            options: options,
                            lockIndex: lockIndex,
                            now: now
                        ) {
                            results.append(hit)
                        }
                        // Do not descend inside a matched artifact directory (prevents nested node_modules double-counting)
                        return
                    }
                }
            }

            arena.forEachChild(of: nodeIdx) { childIdx in
                if arena.nodes[Int(childIdx)].isDirectory {
                    visit(nodeIdx: childIdx)
                }
            }
        }

        if arena.nodeCount > 0 {
            visit(nodeIdx: 0)
        }
        return results
    }

    private func evaluatePathGlobRule(
        rule: ReclaimRule,
        arena: ScanArena?,
        options: RuleEvaluationOptions,
        lockIndex: ProcessLockIndex,
        installedApps: InstalledAppsInventory?,
        now: Date,
        matchedPaths: inout Set<String>
    ) async -> [RuleHit] {
        var hits: [RuleHit] = []

        for glob in rule.match.pathGlobs ?? [] {
            let resolvedPaths = Self.expandGlob(glob)
            for candidate in resolvedPaths {
                let canonical = DarwinBridge.canonicalPath(for: candidate)

                if let excluded = rule.match.excludedPaths, Self.matchesAnyGlob(path: canonical, globs: excluded) {
                    continue
                }

                if rule.match.orphanBundleCheck == true {
                    let baseName = (canonical as NSString).lastPathComponent
                    guard installedApps?.isLikelyOrphanedBundleDirectory(named: baseName) == true else {
                        continue
                    }
                }

                if matchedPaths.contains(canonical) {
                    continue
                }

                guard let st = try? DarwinBridge.statEntry(at: canonical, followSymlinks: false) else {
                    continue
                }

                let physBytes: UInt64
                let logBytes: UInt64
                let fileCount: UInt32
                let isSparse: Bool

                if st.objectType == .directory {
                    if let arena, let idx = arena.nodeIndex(forPath: canonical) {
                        let node = arena.nodes[Int(idx)]
                        physBytes = node.physicalBytes
                        logBytes = node.logicalBytes
                        fileCount = node.subtreeFileCount
                        isSparse = node.logicalBytes > node.physicalBytes && (node.logicalBytes - node.physicalBytes) >= 1024 * 1024
                    } else if let subArena = try? await scanner.scan(rootPath: canonical) {
                        physBytes = subArena.totalPhysicalBytes
                        logBytes = subArena.totalLogicalBytes
                        fileCount = subArena.totalFiles
                        isSparse = subArena.totalLogicalBytes > subArena.totalPhysicalBytes &&
                            (subArena.totalLogicalBytes - subArena.totalPhysicalBytes) >= 1024 * 1024
                    } else {
                        continue
                    }
                } else if st.objectType == .regularFile {
                    physBytes = st.physicalSize
                    logBytes = st.logicalSize
                    fileCount = 1
                    isSparse = st.logicalSize > st.physicalSize && (st.logicalSize - st.physicalSize) >= 4096
                } else {
                    continue
                }

                let effectiveMin = max(options.minimumSizeBytes, rule.match.minSizeBytes ?? 0)
                guard physBytes >= effectiveMin else { continue }

                matchedPaths.insert(canonical)

                if let hit = buildHit(
                    rule: rule,
                    path: canonical,
                    physicalBytes: physBytes,
                    logicalBytes: logBytes,
                    fileCount: fileCount,
                    sharedHardlinkDetected: false,
                    isSparseHint: isSparse,
                    options: options,
                    lockIndex: lockIndex,
                    now: now
                ) {
                    hits.append(hit)
                }
            }
        }

        return hits
    }

    private func buildHit(
        rule: ReclaimRule,
        path: String,
        physicalBytes: UInt64,
        logicalBytes: UInt64,
        fileCount: UInt32,
        sharedHardlinkDetected: Bool,
        isSparseHint: Bool,
        options: RuleEvaluationOptions,
        lockIndex: ProcessLockIndex,
        now: Date
    ) -> RuleHit? {
        let safety = pathGuard.evaluate(path: path, checkFilesystemFlags: true)
        let isProtected: Bool
        switch safety {
        case .allowed:
            isProtected = false
        case .deniedProtectedPath, .deniedProtectedFlag:
            isProtected = true
        case .deniedMissing:
            return nil
        }

        // Never surface hardcoded protected paths (like ~/.ssh or /System) as reclaimable hits
        if case .deniedProtectedPath = safety {
            return nil
        }

        let reqStale = options.staleDaysOverride ?? rule.defaultStaleDays
        let staleness = stalenessEvaluator.evaluate(
            artifactPath: path,
            preferAccessTime: rule.preferAccessTime ?? false,
            now: now
        )
        let locks = lockIndex.locksAffecting(path: path)
        let displayName = Self.formatDisplayName(for: path, rule: rule)

        return RuleHit(
            id: "\(rule.id)::\(path)",
            ruleID: rule.id,
            ruleName: rule.name,
            ecosystem: rule.ecosystem,
            category: rule.category,
            description: rule.description,
            risk: rule.risk,
            reclaimMethod: rule.reclaimMethod,
            rebuildHint: rule.rebuildHint,
            hardlinkNote: rule.hardlinkNote,
            path: path,
            displayName: displayName,
            physicalBytes: physicalBytes,
            logicalBytes: logicalBytes,
            fileCount: fileCount,
            staleness: staleness,
            requiredStaleDays: reqStale,
            processLocks: locks,
            isProtected: isProtected,
            isSparse: isSparseHint || (logicalBytes > physicalBytes && (logicalBytes - physicalBytes) >= 1024 * 1024),
            sharedHardlinkDetected: sharedHardlinkDetected,
            externalCleanCommand: rule.externalCleanCommand
        )
    }

    private func hasSharedHardlinksInSubtree(arena: ScanArena, root: UInt32) -> Bool {
        var stack: [UInt32] = [root]
        var checked = 0
        while let current = stack.popLast(), checked < 256 {
            checked += 1
            let node = arena.nodes[Int(current)]
            if node.flags.contains(.isSharedHardlink) || node.flags.contains(.isHardlinkDuplicate) {
                return true
            }
            arena.forEachChild(of: current) { child in
                stack.append(child)
            }
        }
        return false
    }

    private static func formatDisplayName(for path: String, rule: ReclaimRule) -> String {
        let base = (path as NSString).lastPathComponent
        if rule.id == "ai-huggingface-hub" && base.hasPrefix("models--") {
            let trimmed = String(base.dropFirst("models--".count))
            return trimmed.replacingOccurrences(of: "--", with: "/")
        }
        if rule.id == "ai-huggingface-hub" && base.hasPrefix("datasets--") {
            let trimmed = String(base.dropFirst("datasets--".count))
            return "dataset: " + trimmed.replacingOccurrences(of: "--", with: "/")
        }
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        if !parent.isEmpty && parent != "/" && (base == "node_modules" || base == "target" || base == ".venv" || base == "venv" || base == ".build" || base == ".next") {
            return "\(parent)/\(base)"
        }
        return base.isEmpty ? path : base
    }

    /// Expands `~` and single/multi-segment `*` globs safely via `DarwinBridge.readDirectoryBulk()` (never follows symlinks).
    public static func expandGlob(_ rawPattern: String) -> [String] {
        let expanded = (rawPattern as NSString).expandingTildeInPath
        guard expanded.contains("*") else {
            return FileManager.default.fileExists(atPath: expanded) ? [expanded] : []
        }

        let isAbsolute = expanded.hasPrefix("/")
        let parts = expanded.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentPaths = [isAbsolute ? "/" : "."]

        for part in parts {
            var nextPaths: [String] = []
            if part.contains("*") {
                for dir in currentPaths {
                    guard let (_, entries) = try? DarwinBridge.readDirectoryBulk(at: dir) else {
                        continue
                    }
                    let prefix = dir == "/" ? "/" : "\(dir)/"
                    for entry in entries where entry.objectType != .symlink {
                        if wildcardMatches(text: entry.name, pattern: part) {
                            nextPaths.append(prefix + entry.name)
                        }
                    }
                }
            } else {
                for dir in currentPaths {
                    let next = dir == "/" ? "/\(part)" : "\(dir)/\(part)"
                    if FileManager.default.fileExists(atPath: next) {
                        nextPaths.append(next)
                    }
                }
            }
            currentPaths = nextPaths
            if currentPaths.isEmpty { break }
        }
        return currentPaths
    }

    private static func matchesAnyGlob(path: String, globs: [String]) -> Bool {
        for glob in globs {
            let expanded = (glob as NSString).expandingTildeInPath
            if pathGlobMatches(path: path, pattern: expanded) {
                return true
            }
        }
        return false
    }

    private static func pathGlobMatches(path: String, pattern: String) -> Bool {
        // Convert glob (`**`, `*`, `?`) to regex cleanly
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let c = pattern[i]
            if c == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex && pattern[next] == "*" {
                    regex += ".*"
                    i = pattern.index(after: next)
                    continue
                } else {
                    regex += "[^/]*"
                }
            } else if c == "?" {
                regex += "[^/]"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(c))
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return path.range(of: regex, options: .regularExpression) != nil
    }

    private static func wildcardMatches(text: String, pattern: String) -> Bool {
        pathGlobMatches(path: text, pattern: pattern)
    }
}
