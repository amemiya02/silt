import AppKit
import Foundation
import Observation
import SiltCore

public enum WorkbenchTab: String, CaseIterable, Identifiable, Sendable {
    case smartReclaim = "Smart Reclaim"
    case spaceRadar = "Space Radar"
    case deepExplorer = "Deep Explorer"
    case ghostSpace = "Ghost Space"
    case quarantineVault = "Quarantine & Audit"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .smartReclaim: return "sparkles.rectangle.stack"
        case .spaceRadar: return "square.grid.3x3.topleft.filled"
        case .deepExplorer: return "list.bullet.indent"
        case .ghostSpace: return "clock.arrow.2.circlepath"
        case .quarantineVault: return "archivebox"
        }
    }
}

public enum RiskFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All Risks"
    case safe = "Safe"
    case moderate = "Moderate"
    case caution = "Caution"

    public var id: String { rawValue }
}

/// Central `@MainActor` state coordinator for Silt.app.
/// Enforces Zero-Idle-Bloat memory discipline: heavy `ScanArena` trees and treemap tiles are
/// explicitly torn down when the Workbench window closes while keeping lightweight menu-bar metrics alive.
@MainActor
@Observable
public final class WorkbenchState {
    // Navigation & Filtering
    /// Remembered across launches (also settable with `-SiltSelectedTab "Space Radar"` on the command line).
    public var selectedTab: WorkbenchTab = WorkbenchTab(rawValue: UserDefaults.standard.string(forKey: "SiltSelectedTab") ?? "") ?? .smartReclaim {
        didSet { UserDefaults.standard.set(selectedTab.rawValue, forKey: "SiltSelectedTab") }
    }
    public var searchQuery: String = ""
    public var riskFilter: RiskFilter = .all
    public var showOnlyStale: Bool = false
    public var scanRootPath: String = NSHomeDirectory()
    public var isWorkbenchOpen: Bool = false

    // Lightweight Menu Bar & Volume Telemetry (kept resident ~few KB)
    public var volumeMetrics: APFSVolumeMetrics?
    public var fdaStatus: FullDiskAccessStatus = .unknown
    public var showFDASheet: Bool = false
    public var fdaBannerDismissed: Bool = false
    public var lastScanSummaryText: String = String(localized: "Ready to scan")
    public var reclaimablePhysicalTotal: UInt64 = 0
    public var safeStaleReclaimableTotal: UInt64 = 0

    // Scan State & Heavy Arena (released on Workbench window close)
    public var isScanning: Bool = false
    public var scanProgress: ScanProgress?
    public var arena: ScanArena?
    public var treemapRootIndex: UInt32 = 0
    public var treemapBreadcrumbs: [(index: UInt32, name: String)] = []
    public var ruleHits: [RuleHit] = []
    public var selectedHitIDs: Set<String> = []
    public var loadedRulesCount: Int = 0

    // Quarantine & Audit State
    public var quarantineBatches: [QuarantineBatchRecord] = []
    public var quarantineItemsByBatch: [String: [QuarantineItemRecord]] = [:]
    public var auditEntries: [AuditLogEntry] = []
    public var activePurgeProgress: PurgeProgressSnapshot?
    public var isPurging: Bool = false
    /// True while a quarantine / trash run is in flight; reclaim buttons disable so a second click can't race it.
    public var isReclaiming: Bool = false
    private var purgingBatchID: String?
    /// Bumped by every startScan(); a superseded scan task must not touch shared scan state.
    private var scanGeneration = 0

    // Feedback & Alerts
    public var statusMessage: String?
    public var errorMessage: String?
    public var lowSpaceThresholdGB: Double = 30.0

    // Services
    public let updater = SparkleUpdaterController()
    private let scanner = DiskScanner()
    private let volumeAnalyzer = APFSVolumeAnalyzer()
    private let ruleEngine = RuleEngine()
    private var store: SiltStore?
    private var quarantineManager: QuarantineManager?
    private var scanTask: Task<Void, Never>?
    private var watcher: FSEventsWatcher?
    private var watcherTask: Task<Void, Never>?
    private var sentinelTimerTask: Task<Void, Never>?

    public init() {
        do {
            let db = try SiltStore()
            self.store = db
            self.quarantineManager = QuarantineManager(store: db)
        } catch {
            self.errorMessage = String(localized: "Failed to open Silt SQLite store: \(error.localizedDescription)")
        }

        refreshFDAStatus()
        startSentinelPolling()
        Task {
            await refreshVolumeMetrics()
            await refreshQuarantineAndAudit()
        }
    }

    // MARK: - Zero-Idle-Bloat Lifecycle

    public func workbenchDidOpen() {
        isWorkbenchOpen = true
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        refreshFDAStatus()
        Task {
            await refreshVolumeMetrics()
            await refreshQuarantineAndAudit()
            if arena == nil && !isScanning {
                startScan(path: scanRootPath)
            }
        }
    }

    public func workbenchDidClose() {
        isWorkbenchOpen = false
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        stopFSEventsWatcher()

        // Drop heavy arena and treemap structures to keep resident memory minimal (~15-20 MB)
        arena = nil
        treemapRootIndex = 0
        treemapBreadcrumbs = []
        selectedHitIDs = []
        if ruleHits.count > 12 {
            // Keep only top summary hits for the Menu Bar sentinel popover
            ruleHits = Array(ruleHits.prefix(12))
            // Totals must describe the retained hits, or Quick Quarantine advertises bytes it won't touch.
            recomputeTotals()
        }

        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: - FDA & Volume Metrics

    public func refreshFDAStatus() {
        let status = FullDiskAccessProbe.check()
        fdaStatus = status
    }

    public func refreshVolumeMetrics() async {
        do {
            let metrics = try await volumeAnalyzer.analyze(path: NSHomeDirectory())
            volumeMetrics = metrics
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public var isBelowFreeSpaceThreshold: Bool {
        guard let metrics = volumeMetrics else { return false }
        let thresholdBytes = UInt64(lowSpaceThresholdGB * 1_000_000_000)
        return metrics.directlyFreeBytes < thresholdBytes
    }

    // MARK: - Scanning & Rule Evaluation

    public func chooseCustomScanDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a workspace or volume directory to inspect with Silt.")
        panel.prompt = String(localized: "Scan Folder")
        if panel.runModal() == .OK, let url = panel.url {
            scanRootPath = url.path
            startScan(path: url.path)
        }
    }

    public func startScan(path: String? = nil) {
        let targetPath = path ?? scanRootPath
        scanRootPath = targetPath
        scanTask?.cancel()
        scanGeneration &+= 1
        let generation = scanGeneration
        errorMessage = nil
        isScanning = true
        scanProgress = nil

        let homeCanonical = DarwinBridge.canonicalPath(for: NSHomeDirectory())
        let targetCanonical = DarwinBridge.canonicalPath(for: (targetPath as NSString).expandingTildeInPath)
        let includeGlobal = (targetCanonical == homeCanonical || targetCanonical == "/")

        // Without Full Disk Access, descending into these makes macOS prompt per folder (or per app container).
        // Excluding them only skips descent below a home/volume-wide root; choosing one of them directly still scans it.
        var scanOptions = ScanOptions()
        if fdaStatus != .granted {
            for rel in ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/Containers", "Library/Group Containers"] {
                scanOptions.excludedAbsolutePaths.insert("\(homeCanonical)/\(rel)")
            }
        }

        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                var completedArena: ScanArena?
                for try await event in scanner.scanStream(rootPath: targetPath, options: scanOptions) {
                    if Task.isCancelled { return }
                    switch event {
                    case .progress(let prog):
                        self.scanProgress = prog
                    case .completed(let builtArena):
                        completedArena = builtArena
                    }
                }

                // A cancelled task was usually superseded by a newer scan that now owns isScanning.
                guard let builtArena = completedArena, !Task.isCancelled else {
                    if self.scanGeneration == generation { self.isScanning = false }
                    return
                }

                self.arena = builtArena
                self.treemapRootIndex = builtArena.rootIndex
                self.treemapBreadcrumbs = [(builtArena.rootIndex, (builtArena.rootPath as NSString).lastPathComponent.isEmpty ? "/" : (builtArena.rootPath as NSString).lastPathComponent)]

                let rules = try RuleLoader.loadAllRules()
                self.loadedRulesCount = rules.count
                let hits = try await ruleEngine.evaluate(
                    arena: builtArena,
                    rules: rules,
                    options: RuleEvaluationOptions(
                        minimumSizeBytes: 0,
                        includeGlobalPathRules: includeGlobal,
                        includeExternalToolProbes: includeGlobal
                    )
                )

                if Task.isCancelled { return }
                self.ruleHits = hits
                self.selectedHitIDs = Set(hits.filter(\.defaultSelected).map(\.id))
                self.recomputeTotals()
                let duration = builtArena.scanDurationSeconds.formatted(.number.precision(.fractionLength(2)))
                self.lastScanSummaryText = String(localized: "\(ByteFormatter.format(builtArena.totalPhysicalBytes)) scanned in \(duration)s")
                self.isScanning = false

                if let store = self.store {
                    try? await store.saveDirectoryRollups(from: builtArena, maxDepth: 3)
                }
                await self.refreshVolumeMetrics()
                self.startFSEventsWatcher(rootPath: builtArena.rootPath)
            } catch is CancellationError {
                if self.scanGeneration == generation { self.isScanning = false }
            } catch {
                guard self.scanGeneration == generation else { return }
                self.isScanning = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    // MARK: - Treemap Drill-Down Navigation

    public func drillDownTreemap(to nodeIndex: UInt32) {
        guard let arena, Int(nodeIndex) < arena.nodeCount else { return }
        guard arena.nodes[Int(nodeIndex)].isDirectory else { return }
        treemapRootIndex = nodeIndex

        // Rebuild breadcrumb chain from root to nodeIndex
        var chain: [(index: UInt32, name: String)] = []
        var cursor = nodeIndex
        while cursor != EntryNode.noIndex {
            let label = cursor == 0
                ? ((arena.rootPath == "/") ? "/" : (arena.rootPath as NSString).lastPathComponent)
                : arena.name(of: cursor)
            chain.append((cursor, label))
            if cursor == 0 { break }
            cursor = arena.nodes[Int(cursor)].parentIndex
        }
        treemapBreadcrumbs = chain.reversed()
    }

    // MARK: - Filtering & Selection

    public var filteredRuleHits: [RuleHit] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ruleHits.filter { hit in
            if showOnlyStale && !hit.isStaleEnough { return false }
            switch riskFilter {
            case .all: break
            case .safe: if hit.risk != .safe { return false }
            case .moderate: if hit.risk != .moderate { return false }
            case .caution: if hit.risk != .caution { return false }
            }
            if !q.isEmpty {
                let matches = hit.displayName.lowercased().contains(q)
                    || hit.ruleName.lowercased().contains(q)
                    || hit.ecosystem.lowercased().contains(q)
                    || hit.path.lowercased().contains(q)
                if !matches { return false }
            }
            return true
        }
    }

    /// Only hits the current risk/stale/search filters show: a filtered-away selection is never reclaimed unseen.
    public var selectedHits: [RuleHit] {
        filteredRuleHits.filter { selectedHitIDs.contains($0.id) && !$0.isLocked && !$0.isProtected }
    }

    public var selectedPhysicalTotal: UInt64 {
        selectedHits.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
    }

    public func toggleHitSelection(_ hit: RuleHit) {
        guard !hit.isLocked && !hit.isProtected else { return }
        if selectedHitIDs.contains(hit.id) {
            selectedHitIDs.remove(hit.id)
        } else {
            selectedHitIDs.insert(hit.id)
        }
    }

    public func selectAllSafeStale() {
        selectedHitIDs = Set(filteredRuleHits.filter(\.defaultSelected).map(\.id))
    }

    public func clearSelection() {
        selectedHitIDs.removeAll()
    }

    // MARK: - Reclamation Actions (Quarantine, Trash, External Command, Single-Path Quarantine)

    public func quarantineSelected(moveToTrash: Bool = false) async {
        let chosen = selectedHits
        guard !chosen.isEmpty else { return }
        await executeReclaim(hits: chosen, moveToTrash: moveToTrash, note: "Smart Reclaim (\(chosen.count) items)")
    }

    public func quickQuarantineSafeStale() async {
        let safeStale = ruleHits.filter(\.defaultSelected)
        guard !safeStale.isEmpty else {
            statusMessage = String(localized: "No safe stale items ready for quick quarantine.")
            return
        }
        await executeReclaim(hits: safeStale, moveToTrash: false, note: "Menu Bar Quick Quarantine")
    }

    public func quarantineSinglePath(_ path: String, physicalBytes: UInt64) async {
        guard let manager = quarantineManager else { return }
        errorMessage = nil
        do {
            let batch = try await manager.quarantine(
                targets: [QuarantineTarget(path: path, ruleID: "manual-radar", physicalBytes: physicalBytes)],
                note: "Quarantined from Space Radar"
            )
            statusMessage = String(localized: "Quarantined \((path as NSString).lastPathComponent) (Batch \(String(batch.batchID.prefix(8)))).")
            await refreshQuarantineAndAudit()
            await refreshVolumeMetrics()
            if isWorkbenchOpen {
                startScan(path: scanRootPath)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func executeReclaim(hits: [RuleHit], moveToTrash: Bool, note: String) async {
        guard let manager = quarantineManager, let store, !isReclaiming else { return }
        isReclaiming = true
        defer { isReclaiming = false }
        errorMessage = nil
        statusMessage = nil

        let fileHits = hits.filter { $0.reclaimMethod == .quarantineDelete }
        // "Move to Trash" only moves files; it must never run external clean commands under that label.
        let cmdHits = moveToTrash ? [] : hits.filter { $0.reclaimMethod == .externalCommand }

        var reclaimedIDs = Set<String>()
        var skippedIDs = Set<String>()
        var totalReclaimed: UInt64 = 0

        do {
            if !fileHits.isEmpty {
                // Pre-flight every target on its own, off the main actor: one item that got locked or
                // deleted since the scan must be skipped, not abort the whole batch (the engine's batch
                // pre-flight is all-or-nothing by design).
                let lockIndex = try await ProcessLockIndex.captureLive(excludeSelf: true)
                let candidates = fileHits.map {
                    ($0.id, QuarantineTarget(
                        path: $0.path,
                        ruleID: $0.ruleID,
                        physicalBytes: $0.physicalBytes,
                        logicalBytes: $0.logicalBytes
                    ))
                }
                let (ready, blocked) = await Task.detached {
                    var ok: [(String, QuarantineTarget)] = []
                    var bad: [String] = []
                    for (id, target) in candidates {
                        do {
                            try manager.verifyPreFlight(targets: [target], lockIndex: lockIndex)
                            ok.append((id, target))
                        } catch {
                            bad.append(id)
                        }
                    }
                    return (ok, bad)
                }.value
                skippedIDs.formUnion(blocked)

                let targets = ready.map(\.1)
                if !targets.isEmpty {
                    if moveToTrash {
                        totalReclaimed &+= try await manager.moveToTrash(targets: targets, precomputedLockIndex: lockIndex)
                    } else {
                        let batch = try await manager.quarantine(targets: targets, note: note, precomputedLockIndex: lockIndex)
                        totalReclaimed &+= batch.physicalBytesUInt64
                    }
                    for (id, _) in ready { reclaimedIDs.insert(id) }
                }
            }

            for cmdHit in cmdHits {
                guard let argv = cmdHit.externalCleanCommand else { continue }
                let output = try await SafeExternalCommandRunner.run(argv: argv, timeoutSeconds: 120)
                let ok = !output.timedOut && output.exitCode == 0
                try await store.appendAuditLog(
                    AuditLogEntry(
                        action: "external_clean",
                        ruleID: cmdHit.ruleID,
                        targetPath: argv.joined(separator: " "),
                        bytesAffected: ok ? cmdHit.physicalBytes : 0,
                        status: ok ? "success" : "failed",
                        detail: ok ? output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : output.stderr
                    )
                )
                if ok {
                    reclaimedIDs.insert(cmdHit.id)
                    totalReclaimed &+= cmdHit.physicalBytes
                } else {
                    errorMessage = String(localized: "Command failed: \(output.stderr)")
                }
            }

            var summary = moveToTrash
                ? String(localized: "Moved \(reclaimedIDs.count) item(s) (\(ByteFormatter.format(totalReclaimed))) to Trash.")
                : String(localized: "Quarantined \(reclaimedIDs.count) item(s) (\(ByteFormatter.format(totalReclaimed))). Undo anytime in Quarantine Vault.")
            if !skippedIDs.isEmpty {
                summary += " " + String(localized: "Skipped \(skippedIDs.count) item(s) that are now locked, missing, or protected.")
            }
            statusMessage = summary
        } catch {
            errorMessage = error.localizedDescription
            // A failure midway (e.g. the Nth Trash move) leaves earlier items already moved: drop hits whose path is gone.
            for hit in fileHits where !FileManager.default.fileExists(atPath: hit.path) {
                reclaimedIDs.insert(hit.id)
            }
        }

        ruleHits.removeAll { reclaimedIDs.contains($0.id) }
        // Deselect skipped items too, so retrying doesn't trip over the same blocked paths.
        selectedHitIDs.subtract(reclaimedIDs.union(skippedIDs))
        recomputeTotals()
        await refreshQuarantineAndAudit()
        await refreshVolumeMetrics()
    }

    // MARK: - Quarantine Vault Actions

    public func refreshQuarantineAndAudit() async {
        guard let store else { return }
        do {
            let batches = try await store.fetchQuarantineBatches(status: nil)
            var itemMap: [String: [QuarantineItemRecord]] = [:]
            for batch in batches.prefix(30) {
                itemMap[batch.batchID] = try await store.fetchQuarantineItems(batchID: batch.batchID)
            }
            let audit = try await store.fetchAuditLog(limit: 250)

            quarantineBatches = batches
            quarantineItemsByBatch = itemMap
            auditEntries = audit
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restoreBatch(_ batchID: String) async {
        guard let manager = quarantineManager else { return }
        errorMessage = nil
        do {
            let summary = try await manager.restore(batchID: batchID)
            statusMessage = String(localized: "Restored \(summary.itemsRestored) item(s) (\(ByteFormatter.format(summary.bytesRestored))).")
            await refreshQuarantineAndAudit()
            await refreshVolumeMetrics()
            // Restored artifacts are reclaimable again; rescan so Smart Reclaim and totals reflect them.
            if isWorkbenchOpen && !isScanning {
                startScan(path: scanRootPath)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func purgeBatch(_ batchID: String) async {
        guard let manager = quarantineManager else { return }
        errorMessage = nil
        isPurging = true
        purgingBatchID = batchID
        activePurgeProgress = nil
        defer {
            isPurging = false
            purgingBatchID = nil
            activePurgeProgress = nil
        }

        do {
            let summary = try await manager.purge(batchID: batchID) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.activePurgeProgress = progress
                }
            }
            statusMessage = summary.wasCancelled
                ? String(localized: "Purge paused/cancelled (\(summary.filesDeleted) files removed so far).")
                : String(localized: "Purged \(summary.filesDeleted) files (\(ByteFormatter.format(summary.bytesFreed)) freed).")
            await refreshQuarantineAndAudit()
            await refreshVolumeMetrics()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cancelActivePurge() {
        // Keyed off the batch we started, not the first progress callback (which may not have arrived yet).
        if let batchID = purgingBatchID {
            quarantineManager?.cancelPurge(batchID: batchID)
        }
    }

    // MARK: - APFS Snapshot Actions

    public func thinLocalSnapshots(bytes: UInt64 = 20_000_000_000) async {
        errorMessage = nil
        do {
            let output = try await SnapshotAdminHelper.requestThinLocalSnapshots(mountPath: "/", bytesToThin: bytes)
            try? await store?.appendAuditLog(
                AuditLogEntry(
                    action: "snapshot_thin",
                    targetPath: "/",
                    bytesAffected: bytes,
                    status: "success",
                    detail: output.isEmpty ? "Thinned local snapshots" : output
                )
            )
            statusMessage = String(localized: "Requested APFS local snapshot thinning (\(ByteFormatter.format(bytes))).")
            await refreshVolumeMetrics()
            await refreshQuarantineAndAudit()
        } catch SnapshotAdminError.userCancelled {
            statusMessage = String(localized: "Snapshot thinning cancelled.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteSnapshot(_ snapshot: APFSSnapshotRecord) async {
        errorMessage = nil
        do {
            let output = try await SnapshotAdminHelper.deleteLocalSnapshot(
                name: snapshot.name,
                mountPath: snapshot.mountPath
            )
            try? await store?.appendAuditLog(
                AuditLogEntry(
                    action: "snapshot_delete",
                    targetPath: snapshot.name,
                    bytesAffected: 0,
                    status: "success",
                    detail: output.isEmpty ? "Deleted local snapshot" : output
                )
            )
            statusMessage = String(localized: "Deleted snapshot \(snapshot.name).")
            await refreshVolumeMetrics()
            await refreshQuarantineAndAudit()
        } catch SnapshotAdminError.userCancelled {
            statusMessage = String(localized: "Snapshot deletion cancelled.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Private Helpers

    private func recomputeTotals() {
        reclaimablePhysicalTotal = ruleHits.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        safeStaleReclaimableTotal = ruleHits
            .filter(\.defaultSelected)
            .reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
    }

    private func startSentinelPolling() {
        sentinelTimerTask?.cancel()
        sentinelTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(180))
                guard let self, !Task.isCancelled else { break }
                await self.refreshVolumeMetrics()
            }
        }
    }

    private func startFSEventsWatcher(rootPath: String) {
        stopFSEventsWatcher()
        // Only attach live FSEvents watcher to user workspaces (avoid high-churn "/" root)
        guard rootPath != "/" else { return }
        let fsWatcher = FSEventsWatcher(roots: [rootPath], debounceSeconds: 1.5)
        self.watcher = fsWatcher
        let stream = fsWatcher.events()
        self.watcherTask = Task { [weak self] in
            for await dirtyDirs in stream {
                guard let self, !Task.isCancelled else { break }
                guard self.isWorkbenchOpen, !self.isScanning, !dirtyDirs.isEmpty else { continue }
                await self.refreshVolumeMetrics()
            }
        }
    }

    private func stopFSEventsWatcher() {
        watcherTask?.cancel()
        watcherTask = nil
        watcher?.stop()
        watcher = nil
    }
}
