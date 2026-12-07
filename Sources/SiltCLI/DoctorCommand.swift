import ArgumentParser
import Foundation
import SiltCore

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Inspect Full Disk Access, APFS volume/purgeable metrics, SQLite DB health, rules, and toolchains."
    )

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let fdaStatus = FullDiskAccessProbe.check()
        let analyzer = APFSVolumeAnalyzer()
        let volume = try await analyzer.analyze(path: NSHomeDirectory())

        let store = try SiltStore()
        let dbHealth = try await store.healthReport()

        let rulesDir = RuleLoader.locateBundledRulesDirectory()
        let ruleValidation = rulesDir.map { RuleLoader.validate(path: $0) }
        let toolchains = DeveloperToolchainDetector.detectInstalledToolchains()

        let report = DoctorReportOutput(
            fullDiskAccess: fdaStatus,
            volume: volume,
            database: dbHealth,
            bundledRulesDirectory: rulesDir,
            rulesValidated: ruleValidation?.rulesValidated ?? 0,
            rulesValid: ruleValidation?.isValid ?? false,
            toolchains: toolchains
        )

        if format == .json {
            try CLIStyle.printJSON(report)
            return
        }

        print(CLIStyle.bold("Silt System Diagnostics"))
        print("")

        let fdaLabel: String
        switch fdaStatus {
        case .granted: fdaLabel = CLIStyle.green("GRANTED")
        case .denied: fdaLabel = CLIStyle.yellow("DENIED (enable in System Settings > Privacy & Security > Full Disk Access)")
        case .unknown: fdaLabel = CLIStyle.dim("UNKNOWN")
        }
        print("  Full Disk Access : \(fdaLabel)")
        print("  Volume           : \(volume.volumeName) (\(volume.mountPoint), \(volume.fsTypeName))")
        print("  Capacity         : \(ByteFormatter.format(volume.totalBytes)) total | \(ByteFormatter.format(volume.allocatedUsedBytes)) used | \(CLIStyle.green(ByteFormatter.format(volume.directlyFreeBytes))) free")
        print("  Purgeable Ghost  : \(CLIStyle.yellow(ByteFormatter.format(volume.purgeableGhostBytes))) (\(volume.snapshotCount) local APFS snapshot(s))")
        print("  SQLite Store     : \(CLIStyle.abbreviateHome(dbHealth.databasePath)) [mode: \(dbHealth.journalMode.uppercased()), integrity: \(dbHealth.integrityOK ? CLIStyle.green("OK") : CLIStyle.red("FAIL"))]")
        print("  Vault & Audit    : \(dbHealth.activeQuarantineBatchCount) active quarantine batch(es), \(dbHealth.auditLogCount) audit event(s)")
        print("  Rule Packs       : \(report.rulesValidated) rules (\(report.rulesValid ? CLIStyle.green("VALID") : CLIStyle.red("INVALID")))")
        print("")

        let installed = toolchains.filter(\.available)
        let missing = toolchains.filter { !$0.available }.map(\.name)
        print(CLIStyle.bold("Detected Developer Toolchains (\(installed.count)/\(toolchains.count))"))
        if !installed.isEmpty {
            let rows = installed.map { [$0.name, $0.executablePath] }
            CLIStyle.printTable(headers: ["TOOL", "PATH"], rows: rows)
        }
        if !missing.isEmpty {
            print(CLIStyle.dim("  Not installed: \(missing.joined(separator: ", "))"))
        }
    }
}

private struct DoctorReportOutput: Codable {
    let fullDiskAccess: FullDiskAccessStatus
    let volume: APFSVolumeMetrics
    let database: StoreHealthReport
    let bundledRulesDirectory: String?
    let rulesValidated: Int
    let rulesValid: Bool
    let toolchains: [DetectedToolchain]
}
