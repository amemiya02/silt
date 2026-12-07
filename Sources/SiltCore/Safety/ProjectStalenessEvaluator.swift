import Foundation

public enum StalenessSignalSource: String, Sendable, Codable {
    case gitIndex = "git_index"
    case gitHeadLog = "git_head_log"
    case manifestOrLockfile = "manifest_lockfile"
    case sourceFile = "source_file"
    case artifactMtime = "artifact_mtime"
    case artifactAtime = "artifact_atime"
}

public struct ProjectStalenessReport: Sendable, Hashable, Codable {
    public let lastActiveDate: Date
    public let idleDays: Int
    public let signalSource: StalenessSignalSource
    public let projectRootPath: String?

    public init(
        lastActiveDate: Date,
        idleDays: Int,
        signalSource: StalenessSignalSource,
        projectRootPath: String?
    ) {
        self.lastActiveDate = lastActiveDate
        self.idleDays = idleDays
        self.signalSource = signalSource
        self.projectRootPath = projectRootPath
    }
}

/// Evaluates true project staleness by inspecting ancestor `.git/index`, `.git/logs/HEAD`,
/// lockfiles, and non-ignored source files rather than trusting `node_modules` or `target` mtime alone.
public struct ProjectStalenessEvaluator: Sendable {
    private static let projectMarkers: [String] = [
        ".git",
        "package.json",
        "Cargo.toml",
        "pyproject.toml",
        "go.mod",
        "Package.swift",
        "pom.xml",
        "build.gradle",
        "build.gradle.kts",
    ]

    private static let manifestAndLockfiles: [String] = [
        "package.json",
        "package-lock.json",
        "pnpm-lock.yaml",
        "yarn.lock",
        "bun.lockb",
        "bun.lock",
        "Cargo.toml",
        "Cargo.lock",
        "pyproject.toml",
        "uv.lock",
        "poetry.lock",
        "requirements.txt",
        "go.mod",
        "go.sum",
        "Package.swift",
        "Package.resolved",
        "pom.xml",
        "build.gradle",
        "build.gradle.kts",
    ]

    private static let ignoredDirs: Set<String> = [
        ".git",
        "node_modules",
        "target",
        ".venv",
        "venv",
        "__pycache__",
        ".next",
        ".nuxt",
        ".turbo",
        "dist",
        "build",
        ".build",
        ".gradle",
        "DerivedData",
    ]

    private let homeDirectory: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.homeDirectory = DarwinBridge.canonicalPath(for: homeDirectory)
    }

    public func evaluate(
        artifactPath: String,
        preferAccessTime: Bool = false,
        now: Date = Date()
    ) -> ProjectStalenessReport {
        let canonicalArtifact = DarwinBridge.canonicalPath(for: (artifactPath as NSString).expandingTildeInPath)

        // For standalone caches/models (e.g. AI model blobs or global caches), check artifact atime/mtime directly if requested.
        let artifactStat = try? DarwinBridge.statEntry(at: canonicalArtifact, followSymlinks: false)

        if preferAccessTime, let stat = artifactStat {
            let bestSec = max(stat.atimeSec, stat.mtimeSec)
            let source: StalenessSignalSource = stat.atimeSec >= stat.mtimeSec ? .artifactAtime : .artifactMtime
            let date = Date(timeIntervalSince1970: TimeInterval(bestSec))
            return ProjectStalenessReport(
                lastActiveDate: date,
                idleDays: Self.daysBetween(date, and: now),
                signalSource: source,
                projectRootPath: nil
            )
        }

        let projectRoot = findNearestProjectRoot(startingFrom: (canonicalArtifact as NSString).deletingLastPathComponent)
        var bestTimestamp: Int64 = 0
        var bestSource: StalenessSignalSource = .artifactMtime

        func consider(_ sec: Int64, source: StalenessSignalSource) {
            if sec > bestTimestamp {
                bestTimestamp = sec
                bestSource = source
            }
        }

        if let root = projectRoot {
            // 1. Git activity signals
            if let gitIndexStat = try? DarwinBridge.statEntry(at: "\(root)/.git/index", followSymlinks: false) {
                consider(gitIndexStat.mtimeSec, source: .gitIndex)
            }
            if let gitHeadLogStat = try? DarwinBridge.statEntry(at: "\(root)/.git/logs/HEAD", followSymlinks: false) {
                consider(gitHeadLogStat.mtimeSec, source: .gitHeadLog)
            }
            if let gitHeadStat = try? DarwinBridge.statEntry(at: "\(root)/.git/HEAD", followSymlinks: false) {
                consider(gitHeadStat.mtimeSec, source: .gitHeadLog)
            }

            // 2. Lockfiles & project manifests
            for file in Self.manifestAndLockfiles {
                if let st = try? DarwinBridge.statEntry(at: "\(root)/\(file)", followSymlinks: false) {
                    consider(st.mtimeSec, source: .manifestOrLockfile)
                }
            }

            // 3. Shallow non-ignored source file mtime scan via getattrlistbulk (never touches node_modules/target)
            if let newestSrc = newestSourceFileMtime(in: root, maxDepth: 2, maxFiles: 96) {
                consider(newestSrc, source: .sourceFile)
            }
        }

        if bestTimestamp == 0, let stat = artifactStat {
            bestTimestamp = stat.mtimeSec
            bestSource = .artifactMtime
        }

        let lastActive = bestTimestamp > 0
            ? Date(timeIntervalSince1970: TimeInterval(bestTimestamp))
            : now

        return ProjectStalenessReport(
            lastActiveDate: lastActive,
            idleDays: Self.daysBetween(lastActive, and: now),
            signalSource: bestSource,
            projectRootPath: projectRoot
        )
    }

    private func findNearestProjectRoot(startingFrom dir: String) -> String? {
        var current = dir
        for _ in 0..<4 {
            if current.isEmpty || current == "/" || current == homeDirectory {
                break
            }
            for marker in Self.projectMarkers {
                let candidate = "\(current)/\(marker)"
                if (try? DarwinBridge.statEntry(at: candidate, followSymlinks: false)) != nil {
                    return current
                }
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current {
                break
            }
            current = parent
        }
        return nil
    }

    private func newestSourceFileMtime(in root: String, maxDepth: Int, maxFiles: Int) -> Int64? {
        var queue: [(path: String, depth: Int)] = [(root, 0)]
        var inspectedFiles = 0
        var newestMtime: Int64 = 0

        while !queue.isEmpty && inspectedFiles < maxFiles {
            let item = queue.removeFirst()
            guard let (_, entries) = try? DarwinBridge.readDirectoryBulk(at: item.path) else {
                continue
            }
            for entry in entries {
                if Self.ignoredDirs.contains(entry.name) {
                    continue
                }
                if entry.objectType == .regularFile {
                    inspectedFiles += 1
                    if entry.mtimeSec > newestMtime {
                        newestMtime = entry.mtimeSec
                    }
                    if inspectedFiles >= maxFiles {
                        break
                    }
                } else if entry.objectType == .directory && item.depth < maxDepth {
                    // Skip hidden dirs other than standard source roots
                    if entry.name.hasPrefix(".") && entry.name != ".github" {
                        continue
                    }
                    queue.append(("\(item.path)/\(entry.name)", item.depth + 1))
                }
            }
        }

        return newestMtime > 0 ? newestMtime : nil
    }

    private static func daysBetween(_ earlier: Date, and later: Date) -> Int {
        let delta = later.timeIntervalSince(earlier)
        if delta <= 0 { return 0 }
        return Int(delta / 86_400.0)
    }
}
