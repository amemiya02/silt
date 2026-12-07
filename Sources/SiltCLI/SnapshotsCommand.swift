import ArgumentParser
import Foundation
import SiltCore

struct SnapshotsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshots",
        abstract: "Inspect APFS local snapshots and purgeable ghost space, or request Time Machine thinning.",
        subcommands: [
            SnapshotsListCommand.self,
            SnapshotsThinCommand.self,
        ]
    )
}

struct SnapshotsListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List local APFS snapshots via fs_snapshot_list() alongside volume ghost-space metrics."
    )

    @Option(name: .long, help: "Target APFS mount point or path (defaults to /System/Volumes/Data or /).")
    var mount: String?

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        let target = mount ?? (FileManager.default.fileExists(atPath: "/System/Volumes/Data") ? "/System/Volumes/Data" : "/")
        let analyzer = APFSVolumeAnalyzer()
        let metrics = try await analyzer.analyze(path: target)

        if format == .json {
            try CLIStyle.printJSON(metrics)
            return
        }

        print(CLIStyle.bold("APFS Volume & Ghost Space (\(metrics.volumeName))"))
        print("  Mount Point      : \(metrics.mountPoint) (\(metrics.fsTypeName))")
        print("  Total Capacity   : \(ByteFormatter.format(metrics.totalBytes))")
        print("  Allocated Used   : \(ByteFormatter.format(metrics.allocatedUsedBytes))")
        print("  Directly Free    : \(CLIStyle.green(ByteFormatter.format(metrics.directlyFreeBytes)))")
        print("  Purgeable Ghost  : \(CLIStyle.yellow(ByteFormatter.format(metrics.purgeableGhostBytes)))")
        print("  Important Avail  : \(ByteFormatter.format(metrics.availableForImportantUsageBytes))")
        print("")

        print(CLIStyle.bold("Local APFS Snapshots (\(metrics.snapshotCount))"))
        if metrics.snapshots.isEmpty {
            print(CLIStyle.dim("  No local APFS snapshots found on \(metrics.mountPoint)."))
        } else {
            let formatter = ISO8601DateFormatter()
            let rows = metrics.snapshots.map { snap in
                [
                    snap.name,
                    snap.mountPath,
                    snap.createdAt.map { formatter.string(from: $0) } ?? "—",
                ]
            }
            CLIStyle.printTable(headers: ["SNAPSHOT NAME", "MOUNT", "CREATED"], rows: rows)
        }
    }
}

struct SnapshotsThinCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "thin",
        abstract: "Request macOS Time Machine local snapshot thinning via tmutil."
    )

    @Option(name: .long, help: "Amount of space to request thinning (e.g. 20GB, 5000000000).")
    var bytes: String = "20GB"

    @Option(name: .long, help: "Mount point to thin (default: /).")
    var mount: String = "/"

    @Option(name: .long, help: "Urgency level 1..4 (default: 4).")
    var urgency: Int = 4

    @Option(name: .long, help: "Output format: human or json.")
    var format: OutputFormat = .human

    mutating func run() async throws {
        guard let purgeBytes = ByteFormatter.parseSize(bytes), purgeBytes > 0 else {
            throw ValidationError("Invalid --bytes '\(bytes)'. Example: --bytes 20GB.")
        }
        let clampedUrgency = max(1, min(urgency, 4))
        let argv = ["tmutil", "thinlocalsnapshots", mount, "\(purgeBytes)", "\(clampedUrgency)"]
        let output = try await SafeExternalCommandRunner.run(argv: argv, timeoutSeconds: 60)

        let store = try? SiltStore()
        try? await store?.appendAuditLog(
            AuditLogEntry(
                action: "snapshot_thin",
                targetPath: mount,
                bytesAffected: purgeBytes,
                status: output.exitCode == 0 ? "success" : "failed",
                detail: output.exitCode == 0 ? output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : output.stderr
            )
        )

        let result = SnapshotThinOutput(
            mount: mount,
            requestedBytes: purgeBytes,
            urgency: clampedUrgency,
            exitCode: output.exitCode,
            stdout: output.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        if format == .json {
            try CLIStyle.printJSON(result)
            if output.exitCode != 0 {
                throw ExitCode(output.exitCode)
            }
            return
        }

        if output.exitCode == 0 {
            print(CLIStyle.green("Requested local snapshot thinning of \(ByteFormatter.format(purgeBytes)) on \(mount)."))
            if !result.stdout.isEmpty {
                print(result.stdout)
            }
        } else {
            print(CLIStyle.red("tmutil thinlocalsnapshots exited with status \(output.exitCode)."))
            if !result.stderr.isEmpty {
                print("  \(result.stderr)")
            }
            print(CLIStyle.dim("  Tip: On macOS, thinning or deleting local snapshots may require administrator privileges (sudo silt snapshots thin ...)."))
            throw ExitCode(output.exitCode)
        }
    }
}

private struct SnapshotThinOutput: Codable {
    let mount: String
    let requestedBytes: UInt64
    let urgency: Int
    let exitCode: Int32
    let stdout: String
    let stderr: String
}
