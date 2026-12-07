import Foundation

public enum SnapshotAdminError: Error, LocalizedError, Sendable {
    case invalidSnapshotName(String)
    case invalidMountPath(String)
    case userCancelled
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSnapshotName(let name):
            return "Rejected snapshot name '\(name)' — failed strict alphanumeric safety validation."
        case .invalidMountPath(let mount):
            return "Rejected mount path '\(mount)' — failed strict mount point validation."
        case .userCancelled:
            return String(localized: "Administrator authorization was cancelled.")
        case .executionFailed(let message):
            return message
        }
    }
}

/// Executes macOS user-consented `tmutil` / `diskutil` APFS snapshot thinning and deletion via
/// `NSAppleScript` `with administrator privileges`, using strict allowlist validation to prevent shell injection.
public enum SnapshotAdminHelper {
    private static let scriptQueue = DispatchQueue(
        label: "io.github.silt.snapshot.admin",
        qos: .userInitiated
    )

    /// Strictly allows standard APFS / Time Machine snapshot identifiers only.
    private static func isValidSnapshotName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 256 else { return false }
        return name.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }

    private static func isValidMountPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count <= 256 else { return false }
        return path.range(of: "^/[A-Za-z0-9._/-]*$", options: .regularExpression) != nil
    }

    /// Requests macOS to thin local Time Machine snapshots on `mountPath` up to `bytesToThin`.
    public static func requestThinLocalSnapshots(
        mountPath: String = "/",
        bytesToThin: UInt64 = 20_000_000_000,
        urgency: Int = 4
    ) async throws -> String {
        guard isValidMountPath(mountPath) else {
            throw SnapshotAdminError.invalidMountPath(mountPath)
        }
        let clampedUrgency = max(1, min(urgency, 4))
        // Strictly constructed from validated mount path and integer literals only.
        let shellCmd = "/usr/bin/tmutil thinlocalsnapshots '\(mountPath)' \(bytesToThin) \(clampedUrgency)"
        return try await runWithAdminPrivileges(shellCommand: shellCmd)
    }

    /// Deletes a specific local snapshot using `tmutil deletelocalsnapshots <date>` for Time Machine
    /// snapshots, or `diskutil apfs deleteSnapshot <mount> -name <snapshot>` otherwise.
    public static func deleteLocalSnapshot(name: String, mountPath: String) async throws -> String {
        guard isValidSnapshotName(name) else {
            throw SnapshotAdminError.invalidSnapshotName(name)
        }
        guard isValidMountPath(mountPath) else {
            throw SnapshotAdminError.invalidMountPath(mountPath)
        }

        let shellCmd: String
        if let tmDate = extractTimeMachineDate(from: name) {
            shellCmd = "/usr/bin/tmutil deletelocalsnapshots '\(tmDate)'"
        } else {
            shellCmd = "/usr/sbin/diskutil apfs deleteSnapshot '\(mountPath)' -name '\(name)'"
        }
        return try await runWithAdminPrivileges(shellCommand: shellCmd)
    }

    private static func extractTimeMachineDate(from snapshotName: String) -> String? {
        // Format: com.apple.TimeMachine.2026-12-07-120000.local
        let prefix = "com.apple.TimeMachine."
        let suffix = ".local"
        guard snapshotName.hasPrefix(prefix), snapshotName.hasSuffix(suffix) else {
            return nil
        }
        let start = snapshotName.index(snapshotName.startIndex, offsetBy: prefix.count)
        let end = snapshotName.index(snapshotName.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let dateToken = String(snapshotName[start..<end])
        guard dateToken.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$", options: .regularExpression) != nil else {
            return nil
        }
        return dateToken
    }

    private static func runWithAdminPrivileges(shellCommand: String) async throws -> String {
        let escapedForAppleScript = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"

        return try await withCheckedThrowingContinuation { continuation in
            scriptQueue.async {
                var errorInfo: NSDictionary?
                guard let script = NSAppleScript(source: source) else {
                    continuation.resume(throwing: SnapshotAdminError.executionFailed(String(localized: "Failed to compile authorization script.")))
                    return
                }
                let result = script.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
                    if errorNumber == -128 {
                        continuation.resume(throwing: SnapshotAdminError.userCancelled)
                        return
                    }
                    let msg = (errorInfo[NSAppleScript.errorMessage] as? String) ?? String(localized: "Administrator command failed.")
                    continuation.resume(throwing: SnapshotAdminError.executionFailed(msg))
                    return
                }
                continuation.resume(returning: result.stringValue ?? "")
            }
        }
    }
}
