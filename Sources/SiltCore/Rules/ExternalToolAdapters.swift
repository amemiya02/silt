import Foundation

public struct ExternalCommandOutput: Sendable, Hashable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
}

public enum ExternalCommandError: Error, LocalizedError, Sendable {
    case emptyCommand
    case executableNotAllowed(String)
    case executableNotFound(String)
    case nonZeroExit(command: [String], code: Int32, stderr: String)
    case timedOut(command: [String])

    public var errorDescription: String? {
        switch self {
        case .emptyCommand:
            return "External command argv array is empty."
        case .executableNotAllowed(let exe):
            return "Executable '\(exe)' is not permitted by Silt's command allowlist."
        case .executableNotFound(let exe):
            return "Developer tool '\(exe)' is not installed on this Mac."
        case .nonZeroExit(let cmd, let code, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Command '\(cmd.joined(separator: " "))' exited with status \(code)\(detail.isEmpty ? "" : ": \(detail)")."
        case .timedOut(let cmd):
            return "Command '\(cmd.joined(separator: " "))' timed out."
        }
    }
}

/// Strictly parameterized, shell-free external process runner isolated off Swift's cooperative thread pool.
public enum SafeExternalCommandRunner {
    private static let processQueue = DispatchQueue(
        label: "io.github.silt.external.command",
        qos: .utility,
        attributes: .concurrent
    )

    private static let allowedBinaries: Set<String> = RuleLoader.allowedExternalExecutables.union(["tmutil"])

    private static func searchDirectories() -> [String] {
        let home = NSHomeDirectory()
        return [
            "/usr/bin",
            "/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.local/bin",
            "\(home)/.volta/bin",
            "\(home)/go/bin",
        ]
    }

    public static func resolveExecutable(named name: String) -> String? {
        guard !name.contains("/"), allowedBinaries.contains(name) else {
            return nil
        }
        for dir in searchDirectories() {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    public static func run(
        argv: [String],
        timeoutSeconds: Double = 15.0
    ) async throws -> ExternalCommandOutput {
        guard let executableName = argv.first else {
            throw ExternalCommandError.emptyCommand
        }
        guard allowedBinaries.contains(executableName) else {
            throw ExternalCommandError.executableNotAllowed(executableName)
        }
        guard let executablePath = resolveExecutable(named: executableName) else {
            throw ExternalCommandError.executableNotFound(executableName)
        }
        let arguments = Array(argv.dropFirst())

        return try await withCheckedThrowingContinuation { continuation in
            processQueue.async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                proc.standardInput = FileHandle.nullDevice

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let deadline = DispatchTime.now() + timeoutSeconds
                let sema = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in
                    sema.signal()
                }

                let waitResult = sema.wait(timeout: deadline)
                var didTimeout = false
                if waitResult == .timedOut {
                    didTimeout = true
                    proc.terminate()
                    _ = sema.wait(timeout: .now() + 2.0)
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()

                let output = ExternalCommandOutput(
                    exitCode: proc.terminationStatus,
                    stdout: String(decoding: outData, as: UTF8.self),
                    stderr: String(decoding: errData, as: UTF8.self),
                    timedOut: didTimeout
                )
                continuation.resume(returning: output)
            }
        }
    }
}

public struct DetectedToolchain: Sendable, Codable, Hashable {
    public let name: String
    public let executablePath: String
    public let available: Bool
}

public enum DeveloperToolchainDetector {
    public static func detectInstalledToolchains() -> [DetectedToolchain] {
        let names = ["xcrun", "docker", "orb", "colima", "brew", "cargo", "go", "uv", "pnpm", "npm", "yarn", "pod"]
        return names.map { name in
            if let path = SafeExternalCommandRunner.resolveExecutable(named: name) {
                return DetectedToolchain(name: name, executablePath: path, available: true)
            }
            return DetectedToolchain(name: name, executablePath: "", available: false)
        }
    }
}

/// Scans `/Applications`, `~/Applications`, and system app directories to build a set of installed
/// `CFBundleIdentifier` strings without requiring AppKit/NSWorkspace in `SiltCore`.
public struct InstalledAppsInventory: Sendable {
    public let installedBundleIDs: Set<String>

    private static let protectedBundlePrefixes: [String] = [
        "com.apple.",
        "group.com.apple.",
        "io.github.silt.",
        "org.swift.",
    ]

    private static let protectedDirectoryNames: Set<String> = [
        "CloudKit",
        "GeoServices",
        "FamilyCircle",
        "PassKit",
        "Homebrew",
        "CocoaPods",
        "pip",
        "uv",
        "Yarn",
        "go-build",
        "pypoetry",
        "node-gyp",
        "ms-playwright",
        "typescript",
    ]

    public init(installedBundleIDs: Set<String>) {
        self.installedBundleIDs = installedBundleIDs
    }

    public static func scanSystem(additionalAppDirs: [String] = []) -> InstalledAppsInventory {
        let home = NSHomeDirectory()
        let appDirs = [
            "/Applications",
            "\(home)/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
        ] + additionalAppDirs

        var ids = Set<String>()
        for dir in appDirs {
            collectBundleIDs(in: dir, depth: 0, maxDepth: 2, into: &ids)
        }
        return InstalledAppsInventory(installedBundleIDs: ids)
    }

    private static func collectBundleIDs(
        in dirPath: String,
        depth: Int,
        maxDepth: Int,
        into ids: inout Set<String>
    ) {
        guard depth <= maxDepth else { return }
        guard let (_, entries) = try? DarwinBridge.readDirectoryBulk(at: dirPath) else {
            return
        }
        for entry in entries where entry.objectType == .directory {
            let full = "\(dirPath)/\(entry.name)"
            if entry.name.hasSuffix(".app") {
                let plistPath = "\(full)/Contents/Info.plist"
                if let dict = NSDictionary(contentsOfFile: plistPath),
                   let bundleID = dict["CFBundleIdentifier"] as? String,
                   !bundleID.isEmpty {
                    ids.insert(bundleID.lowercased())
                }
            } else if depth < maxDepth && !entry.name.hasPrefix(".") {
                collectBundleIDs(in: full, depth: depth + 1, maxDepth: maxDepth, into: &ids)
            }
        }
    }

    /// Returns `true` ONLY if `entryName` looks like a third-party reverse-DNS bundle identifier
    /// that does not match any installed macOS application or protected system prefix.
    public func isLikelyOrphanedBundleDirectory(named entryName: String) -> Bool {
        if Self.protectedDirectoryNames.contains(entryName) {
            return false
        }
        let lower = entryName.lowercased()
        for prefix in Self.protectedBundlePrefixes {
            if lower.hasPrefix(prefix) {
                return false
            }
        }

        // Must look like reverse-DNS (at least 2 dots, e.g., com.vendor.app)
        let dotParts = lower.split(separator: ".")
        guard dotParts.count >= 3 else {
            return false
        }

        if installedBundleIDs.contains(lower) {
            return false
        }

        // Also protect helper/group sub-identifiers belonging to an installed parent app
        for installed in installedBundleIDs {
            if lower.hasPrefix(installed + ".") || installed.hasPrefix(lower + ".") {
                return false
            }
        }

        return true
    }
}

/// Safe adapter parsing real CLI probes (`simctl`, `docker system df`, `pnpm store`).
public struct ExternalProbeResult: Sendable, Hashable {
    public let summaryText: String
    public let estimatedReclaimableBytes: UInt64
    public let itemCount: Int
    public let isActionable: Bool
}

public enum ExternalToolProbeAdapter {
    public static func probe(rule: ReclaimRule) async -> ExternalProbeResult? {
        guard rule.reclaimMethod == .externalCommand,
              let checkCmd = rule.externalCheckCommand,
              !checkCmd.isEmpty else {
            return nil
        }

        switch rule.id {
        case "xcode-unavailable-simulators":
            return await probeUnavailableSimulators(argv: checkCmd)
        case "docker-build-cache":
            return await probeDockerBuildCache(argv: checkCmd)
        case "js-pnpm-global-store":
            return await probePnpmStore(argv: checkCmd)
        default:
            guard let output = try? await SafeExternalCommandRunner.run(argv: checkCmd, timeoutSeconds: 10),
                  !output.timedOut,
                  output.exitCode == 0 else {
                return nil
            }
            let trimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return ExternalProbeResult(
                summaryText: trimmed.isEmpty ? rule.name : trimmed,
                estimatedReclaimableBytes: 0,
                itemCount: trimmed.isEmpty ? 0 : 1,
                isActionable: !trimmed.isEmpty
            )
        }
    }

    private static func probeUnavailableSimulators(argv: [String]) async -> ExternalProbeResult? {
        guard let output = try? await SafeExternalCommandRunner.run(argv: argv, timeoutSeconds: 12),
              !output.timedOut,
              output.exitCode == 0,
              let data = output.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devicesByRuntime = json["devices"] as? [String: [[String: Any]]] else {
            return nil
        }

        var unavailableCount = 0
        for (_, devices) in devicesByRuntime {
            unavailableCount += devices.count
        }
        guard unavailableCount > 0 else { return nil }

        // Check actual CoreSimulator/Devices directory size if present or estimate conservatively
        let estimatedPerDevice: UInt64 = 128 * 1024 * 1024
        return ExternalProbeResult(
            summaryText: "\(unavailableCount) unavailable simulator device(s)",
            estimatedReclaimableBytes: UInt64(unavailableCount) * estimatedPerDevice,
            itemCount: unavailableCount,
            isActionable: true
        )
    }

    private static func probeDockerBuildCache(argv: [String]) async -> ExternalProbeResult? {
        guard let output = try? await SafeExternalCommandRunner.run(argv: argv, timeoutSeconds: 8),
              !output.timedOut,
              output.exitCode == 0 else {
            return nil
        }

        // `docker system df --format "{{json .}}"` emits one JSON object per line
        var reclaimableBytes: UInt64 = 0
        var activeLines = 0
        for line in output.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["Type"] as? String else {
                continue
            }
            if type.lowercased().contains("build cache") {
                if let reclaimStr = obj["Reclaimable"] as? String {
                    let sizeToken = reclaimStr.split(separator: " ").first.map(String.init) ?? reclaimStr
                    reclaimableBytes &+= ByteFormatter.parseSize(sizeToken) ?? 0
                    activeLines += 1
                }
            }
        }

        guard reclaimableBytes > 0 else { return nil }
        return ExternalProbeResult(
            summaryText: "Docker BuildKit reclaimable cache (\(ByteFormatter.format(reclaimableBytes)))",
            estimatedReclaimableBytes: reclaimableBytes,
            itemCount: activeLines,
            isActionable: true
        )
    }

    private static func probePnpmStore(argv: [String]) async -> ExternalProbeResult? {
        guard let output = try? await SafeExternalCommandRunner.run(argv: argv, timeoutSeconds: 8),
              !output.timedOut,
              output.exitCode == 0 else {
            return nil
        }
        let storePath = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !storePath.isEmpty, FileManager.default.fileExists(atPath: storePath) else {
            return nil
        }
        let scanner = DiskScanner()
        guard let arena = try? await scanner.scan(rootPath: storePath) else {
            return nil
        }
        guard arena.totalPhysicalBytes > 0 else { return nil }
        return ExternalProbeResult(
            summaryText: "pnpm store at \(storePath)",
            estimatedReclaimableBytes: arena.totalPhysicalBytes,
            itemCount: Int(arena.totalFiles),
            isActionable: true
        )
    }
}
