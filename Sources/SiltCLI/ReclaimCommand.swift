import ArgumentParser
import Darwin
import Foundation
import SiltCore

struct ReclaimCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reclaim",
        abstract: "Safely quarantine, trash, or purge stale developer artifacts matching Silt rules."
    )

    @Argument(help: "Optional workspace paths to scan. Defaults to home & global rules when omitted.")
    var paths: [String] = []

    @Option(name: .long, help: "Filter by one or more rule IDs.")
    var rule: [String] = []

    @Option(name: .long, help: "Filter by rule category (e.g. build_cache, dependencies, package_cache).")
    var category: [String] = []

    @Option(name: .long, help: "Minimum idle days required before reclaiming (default: 30).")
    var staleDays: Int = 30

    @Option(name: .long, help: "Minimum physical size threshold (e.g. 10MB, 0).")
    var minSize: String = "0"

    @Flag(name: .long, help: "Preview candidates without modifying the filesystem.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "After quarantining, immediately run background throttled unlinkat purge.")
    var purgeImmediately: Bool = false

    @Flag(name: .long, help: "Move targets to macOS Trash instead of Silt's quarantine vault.")
    var trash: Bool = false

    @Flag(name: .long, help: "Confirm execution without interactive prompt (required in non-interactive shells).")
    var yes: Bool = false

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        guard let minBytes = ByteFormatter.parseSize(minSize) else {
            throw ValidationError("Invalid --min-size '\(minSize)'.")
        }

        var parsedCategories: Set<RuleCategory> = []
        for rawCat in category {
            guard let cat = RuleCategory(rawValue: rawCat) else {
                let valid = RuleCategory.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("Unknown category '\(rawCat)'. Valid values: \(valid)")
            }
            parsedCategories.insert(cat)
        }

        let targetPaths = paths.isEmpty ? [NSHomeDirectory()] : paths
        let explicitRuleSelection = !rule.isEmpty
        let scanner = DiskScanner()
        let rules = try RuleLoader.loadAllRules()
        let lockIndex = try await ProcessLockIndex.captureLive(excludeSelf: true)
        let engine = RuleEngine()

        var hits: [RuleHit] = []
        var seen = Set<String>()
        for rawPath in targetPaths {
            let arena = try await scanner.scan(rootPath: rawPath)
            let evaluated = try await engine.evaluate(
                arena: arena,
                rules: rules,
                options: RuleEvaluationOptions(
                    staleDaysOverride: staleDays,
                    minimumSizeBytes: minBytes,
                    includeGlobalPathRules: paths.isEmpty && rawPath == targetPaths.first,
                    includeExternalToolProbes: paths.isEmpty && rawPath == targetPaths.first,
                    filterRuleIDs: rule.isEmpty ? nil : Set(rule),
                    filterCategories: parsedCategories.isEmpty ? nil : parsedCategories
                ),
                precomputedLockIndex: lockIndex
            )
            for hit in evaluated where seen.insert(hit.id).inserted {
                hits.append(hit)
            }
        }

        // Filter to actionable candidates: unlocked, unprotected, stale enough, and never auto-include caution unless explicit --rule
        let eligible = hits.filter { hit in
            guard !hit.isLocked && !hit.isProtected && hit.isStaleEnough else { return false }
            if hit.risk == .caution && !explicitRuleSelection {
                return false
            }
            return true
        }

        let skippedLocked = hits.filter(\.isLocked)
        let totalEligibleBytes = eligible.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }

        if dryRun || eligible.isEmpty {
            let preview = ReclaimExecutionReport(
                dryRun: true,
                batchID: nil,
                reclaimedCount: eligible.count,
                skippedLockedCount: skippedLocked.count,
                physicalBytesAffected: totalEligibleBytes,
                purgedImmediately: false,
                items: eligible
            )
            if format == .json {
                try CLIStyle.printJSON(preview)
            } else {
                printPreview(eligible: eligible, skippedLocked: skippedLocked, totalBytes: totalEligibleBytes, dryRun: true)
            }
            return
        }

        if !yes {
            if isatty(STDIN_FILENO) == 0 {
                throw ValidationError("Refusing to modify files in a non-interactive shell without --yes (or pass --dry-run to preview).")
            }
            printPreview(eligible: eligible, skippedLocked: skippedLocked, totalBytes: totalEligibleBytes, dryRun: false)
            let actionWord = trash ? "move to Trash" : (purgeImmediately ? "quarantine and immediately purge" : "quarantine")
            print("\nProceed to \(actionWord) \(eligible.count) item(s) totaling \(ByteFormatter.format(totalEligibleBytes))? [y/N] ", terminator: "")
            fflush(stdout)
            guard let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  answer == "y" || answer == "yes" else {
                print("Aborted.")
                return
            }
        }

        let store = try SiltStore()
        let manager = QuarantineManager(store: store)

        let fileHits = eligible.filter { $0.reclaimMethod == .quarantineDelete }
        let commandHits = eligible.filter { $0.reclaimMethod == .externalCommand }

        var batchID: String?
        var reclaimedBytes: UInt64 = 0
        var reclaimedCount = 0

        if !fileHits.isEmpty {
            let targets = fileHits.map {
                QuarantineTarget(
                    path: $0.path,
                    ruleID: $0.ruleID,
                    physicalBytes: $0.physicalBytes,
                    logicalBytes: $0.logicalBytes
                )
            }
            if trash {
                reclaimedBytes &+= try await manager.moveToTrash(targets: targets, precomputedLockIndex: lockIndex)
                reclaimedCount += targets.count
            } else {
                let batch = try await manager.quarantine(
                    targets: targets,
                    note: "CLI reclaim (\(targets.count) items)",
                    precomputedLockIndex: lockIndex
                )
                batchID = batch.batchID
                reclaimedBytes &+= batch.physicalBytesUInt64
                reclaimedCount += batch.itemCount

                if purgeImmediately {
                    _ = try await manager.purge(batchID: batch.batchID)
                }
            }
        }

        for cmdHit in commandHits {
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
                reclaimedCount += 1
                reclaimedBytes &+= cmdHit.physicalBytes
            }
        }

        let report = ReclaimExecutionReport(
            dryRun: false,
            batchID: batchID,
            reclaimedCount: reclaimedCount,
            skippedLockedCount: skippedLocked.count,
            physicalBytesAffected: reclaimedBytes,
            purgedImmediately: purgeImmediately,
            items: eligible
        )

        if format == .json {
            try CLIStyle.printJSON(report)
        } else {
            print(CLIStyle.green("Reclaimed \(reclaimedCount) item(s) totaling \(ByteFormatter.format(reclaimedBytes))."))
            if let batchID, !purgeImmediately {
                print("  Quarantine Batch : \(CLIStyle.cyan(batchID))")
                print("  Undo / Restore   : silt quarantine restore \(batchID)")
                print("  Permanent Purge  : silt quarantine purge \(batchID)")
            }
        }
    }

    private func printPreview(
        eligible: [RuleHit],
        skippedLocked: [RuleHit],
        totalBytes: UInt64,
        dryRun: Bool
    ) {
        let banner = dryRun ? "Dry-Run Preview (no files modified)" : "Pending Reclamation Plan"
        print(CLIStyle.bold(banner))
        if eligible.isEmpty {
            print(CLIStyle.dim("  No eligible stale, unlocked items matched your filters."))
        } else {
            let rows = eligible.map { hit in
                [
                    CLIStyle.riskTag(hit.risk),
                    ByteFormatter.format(hit.physicalBytes),
                    "\(hit.staleness.idleDays)d",
                    hit.ruleID,
                    CLIStyle.abbreviateHome(hit.path),
                ]
            }
            CLIStyle.printTable(
                headers: ["RISK", "PHYSICAL", "IDLE", "RULE", "PATH"],
                rows: rows,
                rightAlignColumns: [1, 2]
            )
            print("")
            print("  Eligible total : \(CLIStyle.cyan(ByteFormatter.format(totalBytes))) across \(eligible.count) item(s)")
        }
        if !skippedLocked.isEmpty {
            print(CLIStyle.yellow("  Skipped \(skippedLocked.count) item(s) locked by active processes."))
        }
    }
}

private struct ReclaimExecutionReport: Codable {
    let dryRun: Bool
    let batchID: String?
    let reclaimedCount: Int
    let skippedLockedCount: Int
    let physicalBytesAffected: UInt64
    let purgedImmediately: Bool
    let items: [RuleHit]
}
