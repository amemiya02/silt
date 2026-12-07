import ArgumentParser
import Foundation
import SiltCore

struct ScanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scan",
        abstract: "Scan directories with getattrlistbulk and report APFS physical usage and reclaimable artifacts."
    )

    @Argument(help: "Directories to scan. Defaults to your home directory when omitted.")
    var paths: [String] = []

    @Option(name: .long, help: "Minimum project idle days to highlight as stale.")
    var staleDays: Int = 14

    @Option(name: .long, help: "Minimum physical size threshold (e.g. 50MB, 512KB, 1GB, 0).")
    var minSize: String = "50MB"

    @Flag(name: .long, help: "Include global ~/Library and home cache path-glob rules.")
    var includeGlobal: Bool = false

    @Flag(name: .long, help: "Probe external developer tools (simctl, docker, pnpm).")
    var externalTools: Bool = false

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        guard let minBytes = ByteFormatter.parseSize(minSize) else {
            throw ValidationError("Invalid --min-size '\(minSize)'. Examples: 50MB, 100KB, 1GiB, 0.")
        }

        let targetPaths = paths.isEmpty ? [NSHomeDirectory()] : paths
        let scanGlobalRules = includeGlobal || paths.isEmpty
        let scanExternal = externalTools || paths.isEmpty

        let scanner = DiskScanner()
        let rules = try RuleLoader.loadAllRules()
        let lockIndex = (try? await ProcessLockIndex.captureLive(excludeSelf: true)) ?? ProcessLockIndex(locks: [])
        let engine = RuleEngine()

        var rootSummaries: [ScannedRootSummary] = []
        var allHits: [RuleHit] = []
        var seenHitIDs = Set<String>()

        for rawPath in targetPaths {
            let arena = try await scanner.scan(rootPath: rawPath)
            let topEntries = arena.childrenSortedByPhysicalSize(of: arena.rootIndex)
                .prefix(8)
                .map { idx -> TopEntrySummary in
                    let node = arena.nodes[Int(idx)]
                    return TopEntrySummary(
                        name: arena.name(of: idx),
                        path: arena.path(of: idx),
                        isDirectory: node.isDirectory,
                        physicalBytes: node.physicalBytes,
                        logicalBytes: node.logicalBytes,
                        fileCount: node.subtreeFileCount
                    )
                }

            rootSummaries.append(
                ScannedRootSummary(
                    rootPath: arena.rootPath,
                    physicalBytes: arena.totalPhysicalBytes,
                    logicalBytes: arena.totalLogicalBytes,
                    files: arena.totalFiles,
                    directories: arena.totalDirectories,
                    hardlinksDeduplicated: arena.hardlinkStats.duplicateLinksSkipped,
                    hardlinkBytesSavedFromDoubleCount: arena.hardlinkStats.deduplicatedPhysicalBytes,
                    accessDeniedCount: arena.accessDeniedCount,
                    durationSeconds: arena.scanDurationSeconds,
                    topEntries: Array(topEntries)
                )
            )

            let hits = try await engine.evaluate(
                arena: arena,
                rules: rules,
                options: RuleEvaluationOptions(
                    staleDaysOverride: staleDays,
                    minimumSizeBytes: minBytes,
                    includeGlobalPathRules: scanGlobalRules && rawPath == targetPaths.first,
                    includeExternalToolProbes: scanExternal && rawPath == targetPaths.first
                ),
                precomputedLockIndex: lockIndex
            )
            for hit in hits where seenHitIDs.insert(hit.id).inserted {
                allHits.append(hit)
            }
        }

        allHits.sort { $0.physicalBytes > $1.physicalBytes }
        let totalReclaimable = allHits.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        let staleReclaimable = allHits
            .filter { $0.isStaleEnough && !$0.isLocked && !$0.isProtected }
            .reduce(UInt64(0)) { $0 &+ $1.physicalBytes }

        let report = ScanReportOutput(
            roots: rootSummaries,
            staleDaysThreshold: staleDays,
            minSizeBytes: minBytes,
            totalReclaimablePhysicalBytes: totalReclaimable,
            eligibleStalePhysicalBytes: staleReclaimable,
            hits: allHits
        )

        if format == .json {
            try CLIStyle.printJSON(report)
            return
        }

        // Human output
        for root in rootSummaries {
            print(CLIStyle.bold("Scan Summary: \(CLIStyle.abbreviateHome(root.rootPath))"))
            let durationMs = Int(root.durationSeconds * 1000.0)
            print("  Physical APFS : \(CLIStyle.cyan(ByteFormatter.format(root.physicalBytes)))  (Logical: \(ByteFormatter.format(root.logicalBytes)))")
            print("  Entries       : \(root.files) files, \(root.directories) dirs  (\(durationMs) ms)")
            if root.hardlinksDeduplicated > 0 {
                print("  Hardlinks     : \(root.hardlinksDeduplicated) shared links deduplicated (\(ByteFormatter.format(root.hardlinkBytesSavedFromDoubleCount)) avoided double-count)")
            }
            if root.accessDeniedCount > 0 {
                print("  Permissions   : \(CLIStyle.yellow("\(root.accessDeniedCount) directories skipped (grant Full Disk Access for full coverage)"))")
            }

            if !root.topEntries.isEmpty {
                print("")
                print(CLIStyle.bold("Top Entries by Physical Size"))
                let rows = root.topEntries.map { entry in
                    let kind = entry.isDirectory ? "DIR " : "FILE"
                    let sparseNote = entry.logicalBytes > entry.physicalBytes + 1_048_576
                        ? " (logical \(ByteFormatter.format(entry.logicalBytes)))"
                        : ""
                    return [
                        kind,
                        ByteFormatter.format(entry.physicalBytes) + sparseNote,
                        "\(entry.fileCount)",
                        entry.name,
                    ]
                }
                CLIStyle.printTable(
                    headers: ["TYPE", "PHYSICAL", "FILES", "NAME"],
                    rows: rows,
                    rightAlignColumns: [1, 2]
                )
            }
            print("")
        }

        print(CLIStyle.bold("Reclaimable Developer Artifacts (\(allHits.count) matches >= \(ByteFormatter.format(minBytes)))"))
        if allHits.isEmpty {
            print(CLIStyle.dim("  No matching artifacts above threshold. Try lowering --min-size (e.g. --min-size 0) or --stale-days."))
        } else {
            let rows = allHits.map { hit -> [String] in
                let lockCol: String
                if let firstLock = hit.processLocks.first {
                    lockCol = CLIStyle.red("LOCKED:\(firstLock.processName)(\(firstLock.pid))")
                } else if hit.isStaleEnough {
                    lockCol = CLIStyle.green("READY")
                } else {
                    lockCol = CLIStyle.dim("FRESH")
                }
                return [
                    CLIStyle.riskTag(hit.risk),
                    ByteFormatter.format(hit.physicalBytes),
                    "\(hit.staleness.idleDays)d",
                    lockCol,
                    hit.ruleID,
                    CLIStyle.abbreviateHome(hit.path),
                ]
            }
            CLIStyle.printTable(
                headers: ["RISK", "PHYSICAL", "IDLE", "STATUS", "RULE", "PATH"],
                rows: rows,
                rightAlignColumns: [1, 2]
            )
            print("")
            print("  Total matched physical : \(CLIStyle.bold(ByteFormatter.format(totalReclaimable)))")
            print("  Ready (stale & unlocked): \(CLIStyle.green(ByteFormatter.format(staleReclaimable)))")
        }
    }
}

private struct TopEntrySummary: Codable {
    let name: String
    let path: String
    let isDirectory: Bool
    let physicalBytes: UInt64
    let logicalBytes: UInt64
    let fileCount: UInt32
}

private struct ScannedRootSummary: Codable {
    let rootPath: String
    let physicalBytes: UInt64
    let logicalBytes: UInt64
    let files: UInt32
    let directories: UInt32
    let hardlinksDeduplicated: Int
    let hardlinkBytesSavedFromDoubleCount: UInt64
    let accessDeniedCount: Int
    let durationSeconds: Double
    let topEntries: [TopEntrySummary]
}

private struct ScanReportOutput: Codable {
    let roots: [ScannedRootSummary]
    let staleDaysThreshold: Int
    let minSizeBytes: UInt64
    let totalReclaimablePhysicalBytes: UInt64
    let eligibleStalePhysicalBytes: UInt64
    let hits: [RuleHit]
}
