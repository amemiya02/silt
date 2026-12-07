import Foundation
import Yams

public enum RuleRisk: String, Sendable, Codable, CaseIterable, Hashable {
    case safe
    case moderate
    case caution

    public var sortRank: Int {
        switch self {
        case .safe: return 0
        case .moderate: return 1
        case .caution: return 2
        }
    }
}

public enum RuleCategory: String, Sendable, Codable, CaseIterable, Hashable {
    case buildCache = "build_cache"
    case dependencies = "dependencies"
    case simulatorRuntime = "simulator_runtime"
    case containerImage = "container_image"
    case aiModel = "ai_model"
    case packageCache = "package_cache"
    case orphanedAppData = "orphaned_app_data"
    case logs = "logs"

    public var displayName: String {
        switch self {
        case .buildCache: return "Build Cache"
        case .dependencies: return "Dependencies"
        case .simulatorRuntime: return "Simulators"
        case .containerImage: return "Containers & VMs"
        case .aiModel: return "Local AI Models"
        case .packageCache: return "Package Cache"
        case .orphanedAppData: return "Orphaned App Data"
        case .logs: return "Logs"
        }
    }
}

public enum ReclaimMethod: String, Sendable, Codable, Hashable {
    case quarantineDelete = "quarantine_delete"
    case externalCommand = "external_command"
}

public struct RuleMatchSpec: Sendable, Codable, Hashable {
    public var directoryNames: [String]?
    public var pathGlobs: [String]?
    public var requiredSiblingFiles: [String]?
    public var excludedPaths: [String]?
    public var minSizeBytes: UInt64?
    public var orphanBundleCheck: Bool?
    public var sparseDiskExtensions: [String]?

    public init(
        directoryNames: [String]? = nil,
        pathGlobs: [String]? = nil,
        requiredSiblingFiles: [String]? = nil,
        excludedPaths: [String]? = nil,
        minSizeBytes: UInt64? = nil,
        orphanBundleCheck: Bool? = nil,
        sparseDiskExtensions: [String]? = nil
    ) {
        self.directoryNames = directoryNames
        self.pathGlobs = pathGlobs
        self.requiredSiblingFiles = requiredSiblingFiles
        self.excludedPaths = excludedPaths
        self.minSizeBytes = minSizeBytes
        self.orphanBundleCheck = orphanBundleCheck
        self.sparseDiskExtensions = sparseDiskExtensions
    }
}

public struct ReclaimRule: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var ecosystem: String
    public var category: RuleCategory
    public var description: String
    public var risk: RuleRisk
    public var defaultStaleDays: Int
    public var preferAccessTime: Bool?
    public var match: RuleMatchSpec
    public var reclaimMethod: ReclaimMethod
    public var externalCheckCommand: [String]?
    public var externalCleanCommand: [String]?
    public var rebuildHint: String
    public var hardlinkNote: String?

    public init(
        id: String,
        name: String,
        ecosystem: String,
        category: RuleCategory,
        description: String,
        risk: RuleRisk,
        defaultStaleDays: Int,
        preferAccessTime: Bool? = nil,
        match: RuleMatchSpec,
        reclaimMethod: ReclaimMethod,
        externalCheckCommand: [String]? = nil,
        externalCleanCommand: [String]? = nil,
        rebuildHint: String,
        hardlinkNote: String? = nil
    ) {
        self.id = id
        self.name = name
        self.ecosystem = ecosystem
        self.category = category
        self.description = description
        self.risk = risk
        self.defaultStaleDays = defaultStaleDays
        self.preferAccessTime = preferAccessTime
        self.match = match
        self.reclaimMethod = reclaimMethod
        self.externalCheckCommand = externalCheckCommand
        self.externalCleanCommand = externalCleanCommand
        self.rebuildHint = rebuildHint
        self.hardlinkNote = hardlinkNote
    }
}

public struct RulePack: Sendable, Codable, Hashable {
    public var version: Int
    public var pack: String
    public var ecosystem: String
    public var rules: [ReclaimRule]
}

public struct RuleValidationIssue: Sendable, Codable, Hashable {
    public let sourceFile: String
    public let ruleID: String?
    public let message: String
}

public struct RuleValidationReport: Sendable, Codable, Hashable {
    public let filesChecked: Int
    public let rulesValidated: Int
    public let issues: [RuleValidationIssue]

    public var isValid: Bool { issues.isEmpty }
}

public enum RuleLoaderError: Error, LocalizedError, Sendable {
    case yamlDecodeFailed(file: String, underlying: String)
    case directoryNotFound(path: String)

    public var errorDescription: String? {
        switch self {
        case .yamlDecodeFailed(let file, let underlying):
            return "Failed to parse rule YAML '\(file)': \(underlying)"
        case .directoryNotFound(let path):
            return "Rule directory not found at '\(path)'."
        }
    }
}

public enum RuleLoader {
    /// Strict allowlist of executables permitted in YAML `externalCheckCommand` / `externalCleanCommand`.
    public static let allowedExternalExecutables: Set<String> = [
        "xcrun",
        "docker",
        "orb",
        "colima",
        "brew",
        "go",
        "cargo",
        "uv",
        "pip3",
        "pnpm",
        "yarn",
        "npm",
        "pod",
    ]

    public static var userCustomRulesDirectory: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Silt", isDirectory: true)
            .appendingPathComponent("Rules", isDirectory: true)
            .path
    }

    /// Resolves the bundled `Rules/` directory across App bundles, SPM bundles, Homebrew installs, and source trees.
    public static func locateBundledRulesDirectory() -> String? {
        var candidates: [URL] = []

        // 1. Silt.app main bundle Resources/Rules
        if let mainRes = Bundle.main.resourceURL {
            candidates.append(mainRes.appendingPathComponent("Rules", isDirectory: true))
        }

        // 2. SPM SiltCore module bundle Resources
        #if SWIFT_PACKAGE
        if let modRes = Bundle.module.resourceURL {
            candidates.append(modRes.appendingPathComponent("Rules", isDirectory: true))
            candidates.append(modRes.appendingPathComponent("BundledRules", isDirectory: true))
        }
        #endif

        // 3. Relative to running executable (e.g., Homebrew /usr/local/share/silt/Rules or .build/release/)
        if let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let execDir = execURL.deletingLastPathComponent()
            candidates.append(execDir.appendingPathComponent("Rules", isDirectory: true))
            candidates.append(execDir.appendingPathComponent("../share/silt/Rules", isDirectory: true).standardizedFileURL)
            // Walk up to 4 levels from build output directory (e.g. .build/arm64-apple-macosx/release/silt)
            var cursor = execDir
            for _ in 0..<5 {
                candidates.append(cursor.appendingPathComponent("Rules", isDirectory: true))
                cursor = cursor.deletingLastPathComponent()
            }
        }

        // 4. Current working directory
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("Rules", isDirectory: true))

        // 5. Compile-time source tree relative path (dev & test runs)
        let sourceFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceFileURL
            .deletingLastPathComponent() // Rules
            .deletingLastPathComponent() // SiltCore
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
        candidates.append(repoRoot.appendingPathComponent("Rules", isDirectory: true))

        for url in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let items = try? FileManager.default.contentsOfDirectory(atPath: url.path),
                   items.contains(where: { $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") }) {
                    return url.path
                }
            }
        }
        return nil
    }

    /// Loads all bundled rules plus optional user custom rules from `~/Library/Application Support/Silt/Rules`.
    /// Custom rules with matching IDs override bundled defaults.
    public static func loadAllRules(
        bundledDirectory: String? = nil,
        userDirectory: String? = userCustomRulesDirectory
    ) throws -> [ReclaimRule] {
        var orderedIDs: [String] = []
        var byID: [String: ReclaimRule] = [:]

        func merge(from dir: String) throws {
            let packs = try loadPacks(inDirectory: dir)
            for pack in packs {
                for rule in pack.rules {
                    if byID[rule.id] == nil {
                        orderedIDs.append(rule.id)
                    }
                    byID[rule.id] = rule
                }
            }
        }

        if let bundled = bundledDirectory ?? locateBundledRulesDirectory() {
            try merge(from: bundled)
        }

        if let userDir = userDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: userDir, isDirectory: &isDir), isDir.boolValue {
                try merge(from: userDir)
            }
        }

        return orderedIDs.compactMap { byID[$0] }
    }

    public static func loadPack(atFile path: String) throws -> RulePack {
        let yamlString = try String(contentsOfFile: path, encoding: .utf8)
        let decoder = YAMLDecoder()
        do {
            return try decoder.decode(RulePack.self, from: yamlString)
        } catch {
            throw RuleLoaderError.yamlDecodeFailed(file: path, underlying: error.localizedDescription)
        }
    }

    public static func loadPacks(inDirectory dirPath: String) throws -> [RulePack] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue else {
            throw RuleLoaderError.directoryNotFound(path: dirPath)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: dirPath)
            .filter { $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") }
            .sorted()

        var packs: [RulePack] = []
        for file in entries {
            let fullPath = (dirPath as NSString).appendingPathComponent(file)
            packs.append(try loadPack(atFile: fullPath))
        }
        return packs
    }

    /// Validates a single YAML rule pack file or a directory of YAML files against strict schema & security checks.
    public static func validate(path targetPath: String) -> RuleValidationReport {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetPath, isDirectory: &isDir) else {
            return RuleValidationReport(
                filesChecked: 0,
                rulesValidated: 0,
                issues: [RuleValidationIssue(sourceFile: targetPath, ruleID: nil, message: "Path does not exist.")]
            )
        }

        let files: [String]
        if isDir.boolValue {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: targetPath)) ?? []
            files = names
                .filter { $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") }
                .sorted()
                .map { (targetPath as NSString).appendingPathComponent($0) }
        } else {
            files = [targetPath]
        }

        var issues: [RuleValidationIssue] = []
        var seenRuleIDs = Set<String>()
        var totalRules = 0

        for file in files {
            do {
                let pack = try loadPack(atFile: file)
                if pack.version != 1 {
                    issues.append(RuleValidationIssue(
                        sourceFile: file,
                        ruleID: nil,
                        message: "Unsupported rule pack version \(pack.version); expected 1."
                    ))
                }
                if pack.rules.isEmpty {
                    issues.append(RuleValidationIssue(
                        sourceFile: file,
                        ruleID: nil,
                        message: "Rule pack contains zero rules."
                    ))
                }

                for rule in pack.rules {
                    totalRules += 1
                    validateRule(rule, sourceFile: file, seenIDs: &seenRuleIDs, issues: &issues)
                }
            } catch {
                issues.append(RuleValidationIssue(
                    sourceFile: file,
                    ruleID: nil,
                    message: error.localizedDescription
                ))
            }
        }

        return RuleValidationReport(
            filesChecked: files.count,
            rulesValidated: totalRules,
            issues: issues
        )
    }

    private static func validateRule(
        _ rule: ReclaimRule,
        sourceFile: String,
        seenIDs: inout Set<String>,
        issues: inout [RuleValidationIssue]
    ) {
        if rule.id.isEmpty || rule.id.contains(" ") {
            issues.append(RuleValidationIssue(sourceFile: sourceFile, ruleID: rule.id, message: "Rule id must be a non-empty slug without spaces."))
        }
        if !seenIDs.insert(rule.id).inserted {
            issues.append(RuleValidationIssue(sourceFile: sourceFile, ruleID: rule.id, message: "Duplicate rule id '\(rule.id)'."))
        }
        if rule.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(RuleValidationIssue(sourceFile: sourceFile, ruleID: rule.id, message: "Rule name cannot be empty."))
        }
        if rule.defaultStaleDays < 0 {
            issues.append(RuleValidationIssue(sourceFile: sourceFile, ruleID: rule.id, message: "defaultStaleDays must be >= 0."))
        }
        if rule.rebuildHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(RuleValidationIssue(sourceFile: sourceFile, ruleID: rule.id, message: "rebuildHint cannot be empty."))
        }

        switch rule.reclaimMethod {
        case .quarantineDelete:
            let hasDirNames = !(rule.match.directoryNames ?? []).isEmpty
            let hasGlobs = !(rule.match.pathGlobs ?? []).isEmpty
            if !hasDirNames && !hasGlobs {
                issues.append(RuleValidationIssue(
                    sourceFile: sourceFile,
                    ruleID: rule.id,
                    message: "quarantine_delete rule must define at least one directoryNames or pathGlobs matcher."
                ))
            }
        case .externalCommand:
            guard let cleanCmd = rule.externalCleanCommand, let execName = cleanCmd.first else {
                issues.append(RuleValidationIssue(
                    sourceFile: sourceFile,
                    ruleID: rule.id,
                    message: "external_command rule must specify externalCleanCommand argv array."
                ))
                return
            }
            if !allowedExternalExecutables.contains(execName) {
                issues.append(RuleValidationIssue(
                    sourceFile: sourceFile,
                    ruleID: rule.id,
                    message: "Executable '\(execName)' is not in Silt's safe external command allowlist."
                ))
            }
            if let checkCmd = rule.externalCheckCommand, let checkExec = checkCmd.first {
                if !allowedExternalExecutables.contains(checkExec) {
                    issues.append(RuleValidationIssue(
                        sourceFile: sourceFile,
                        ruleID: rule.id,
                        message: "Check executable '\(checkExec)' is not in Silt's safe external command allowlist."
                    ))
                }
            }
            for arg in cleanCmd + (rule.externalCheckCommand ?? []) {
                if arg.contains(";") || arg.contains("&&") || arg.contains("||") || arg.contains("`") || arg.contains("$(") {
                    issues.append(RuleValidationIssue(
                        sourceFile: sourceFile,
                        ruleID: rule.id,
                        message: "Suspicious shell metacharacters detected in external command argument '\(arg)'."
                    ))
                }
            }
        }
    }
}
