import Darwin
import Foundation

public enum PathSafetyVerdict: Sendable, Equatable {
    case allowed
    case deniedProtectedPath(reason: String)
    case deniedProtectedFlag(flags: SiltBSDFlags)
    case deniedMissing(path: String)
}

/// Enforces hardcoded system & user sensitive denylists and Darwin BSD protection flags
/// (`SF_RESTRICTED`, `SF_IMMUTABLE`, `UF_IMMUTABLE`, `SF_FIRMLINK`).
public struct ProtectedPathGuard: Sendable {
    private let homeDirectory: String

    /// System directories that may never be quarantined or deleted (nor anything inside them).
    private static let protectedSystemPrefixes: [String] = [
        "/System",
        "/usr",
        "/bin",
        "/sbin",
        "/Library/Apple",
        "/Library/Keychains",
        "/private/var/db",
        "/private/etc",
        "/etc",
        "/dev",
    ]

    /// Top-level roots that cannot be deleted directly (though safe caches inside e.g. `~/Library/Caches` may be).
    private static let exactForbiddenRoots: Set<String> = [
        "/",
        "/Users",
        "/Applications",
        "/Library",
        "/Volumes",
        "/private",
        "/private/var",
        "/private/tmp",
        "/tmp",
        "/var",
    ]

    /// User-home relative personal & credential directories that are strictly protected.
    private static let protectedHomeRelativePrefixes: [String] = [
        "Documents",
        "Desktop",
        "Pictures",
        "Movies",
        "Music",
        ".ssh",
        ".gnupg",
        ".aws",
        ".config/gh",
        ".kube",
        "Library/Keychains",
        "Library/Mail",
        "Library/Messages",
    ]

    /// Path components that are NEVER safe to delete anywhere on disk (including active VCS metadata & credential dirs).
    private static let forbiddenPathComponents: Set<String> = [
        ".git",
        ".ssh",
        ".gnupg",
        ".aws",
    ]

    public init(homeDirectory: String = NSHomeDirectory()) {
        let canonicalHome = DarwinBridge.canonicalPath(for: homeDirectory)
        self.homeDirectory = canonicalHome.hasSuffix("/") && canonicalHome.count > 1
            ? String(canonicalHome.dropLast())
            : canonicalHome
    }

    /// Evaluates whether a path is safe to quarantine/delete without checking live process locks.
    public func evaluate(path rawPath: String, checkFilesystemFlags: Bool = true) -> PathSafetyVerdict {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let normalizedRaw = Self.normalizePath(expanded)
        let canonical = Self.normalizePath(DarwinBridge.canonicalPath(for: expanded))

        for candidate in [normalizedRaw, canonical] {
            if let reason = checkStaticDenylist(candidate) {
                return .deniedProtectedPath(reason: reason)
            }
        }

        if checkFilesystemFlags {
            do {
                let st = try DarwinBridge.statEntry(at: expanded, followSymlinks: false)
                if st.bsdFlags.isProtected {
                    return .deniedProtectedFlag(flags: st.bsdFlags)
                }
            } catch let err as POSIXBridgeError where err.errnoCode == ENOENT {
                return .deniedMissing(path: expanded)
            } catch {
                return .deniedProtectedPath(reason: "Unable to inspect path metadata: \(error.localizedDescription)")
            }
        }

        return .allowed
    }

    private func checkStaticDenylist(_ path: String) -> String? {
        if path.isEmpty || Self.exactForbiddenRoots.contains(path) {
            return "Path '\(path)' is a protected system root."
        }
        if path == homeDirectory || path == "\(homeDirectory)/Library" || path == "\(homeDirectory)/Library/Application Support" {
            return "Path '\(path)' is a protected user root directory."
        }

        for prefix in Self.protectedSystemPrefixes {
            if path == prefix || path.hasPrefix(prefix + "/") {
                return "Path '\(path)' lies within protected macOS system directory '\(prefix)'."
            }
        }

        for rel in Self.protectedHomeRelativePrefixes {
            let full = "\(homeDirectory)/\(rel)"
            if path == full || path.hasPrefix(full + "/") {
                return "Path '\(path)' lies within protected user directory '~/\(rel)'."
            }
        }

        let components = path.split(separator: "/")
        for (idx, comp) in components.enumerated() {
            let s = String(comp)
            if Self.forbiddenPathComponents.contains(s) {
                return "Path '\(path)' contains protected metadata or credential directory '\(s)'."
            }
            if s == ".config", idx + 1 < components.count, components[idx + 1] == "gh" {
                return "Path '\(path)' contains protected GitHub CLI credential directory '.config/gh'."
            }
        }

        return nil
    }

    public static func normalizePath(_ path: String) -> String {
        var cleaned = (path as NSString).standardizingPath
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }
}

/// Live probe for macOS Full Disk Access permission without spawning external tools.
public enum FullDiskAccessStatus: String, Sendable, Codable {
    case granted
    case denied
    case unknown
}

public enum FullDiskAccessProbe {
    /// Checks access to TCC-protected user/system locations that require Full Disk Access.
    public static func check() -> FullDiskAccessStatus {
        let home = NSHomeDirectory()
        let probeCandidates = [
            "\(home)/Library/Safari/Bookmarks.plist",
            "\(home)/Library/Safari",
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Messages",
            "\(home)/Library/Mail",
        ]

        var sawNotFound = 0
        for path in probeCandidates {
            var st = stat()
            if lstat(path, &st) != 0 {
                let err = errno
                if err == EPERM || err == EACCES {
                    return .denied
                }
                if err == ENOENT {
                    sawNotFound += 1
                }
                continue
            }

            if (st.st_mode & S_IFMT) == S_IFDIR {
                if let dir = opendir(path) {
                    closedir(dir)
                    return .granted
                }
                let err = errno
                if err == EPERM || err == EACCES {
                    return .denied
                }
            } else {
                let fd = open(path, O_RDONLY | O_NONBLOCK)
                if fd >= 0 {
                    close(fd)
                    return .granted
                }
                let err = errno
                if err == EPERM || err == EACCES {
                    return .denied
                }
            }
        }

        return sawNotFound == probeCandidates.count ? .unknown : .denied
    }
}
