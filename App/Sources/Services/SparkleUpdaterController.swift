import AppKit
import Foundation
import Observation
import Sparkle

/// Wraps Sparkle 2 `SPUStandardUpdaterController`: background checks, download, install & relaunch.
///
/// Silt is a menu bar (accessory) app, so scheduled updates use Sparkle's *gentle reminders*: instead of
/// popping an alert over whatever the user is doing, a found update is surfaced in the menu bar popover
/// and in Settings, and Sparkle's window opens when the user chooses to install it.
@MainActor
@Observable
public final class SparkleUpdaterController: NSObject {
    public private(set) var isConfiguredForReleases = false
    public private(set) var canCheckForUpdates = false
    /// Version string of an update found by a background check that the user hasn't looked at yet.
    public private(set) var pendingUpdateVersion: String?
    public private(set) var lastUpdateCheckDate: Date?

    public var automaticallyChecksForUpdates: Bool {
        get { access(keyPath: \.automaticallyChecksForUpdates); return controller?.updater.automaticallyChecksForUpdates ?? false }
        set { withMutation(keyPath: \.automaticallyChecksForUpdates) { controller?.updater.automaticallyChecksForUpdates = newValue } }
    }

    public var automaticallyDownloadsUpdates: Bool {
        get { access(keyPath: \.automaticallyDownloadsUpdates); return controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { withMutation(keyPath: \.automaticallyDownloadsUpdates) { controller?.updater.automaticallyDownloadsUpdates = newValue } }
    }

    public var currentVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    override public init() {
        super.init()
        let info = Bundle.main.infoDictionary
        let publicKey = (info?["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (info?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        isConfiguredForReleases = !publicKey.isEmpty && !feedURL.isEmpty
        guard isConfiguredForReleases else { return }

        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        let updater = controller.updater
        canCheckForUpdates = updater.canCheckForUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
        // Read values from `change`, not `updater`: SPUUpdater is main-actor isolated and KVO closures are
        // Sendable, which Swift 6.1 (Xcode 16) rejects.
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.canCheckForUpdates = value }
            },
            updater.observe(\.lastUpdateCheckDate, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? nil
                Task { @MainActor in self?.lastUpdateCheckDate = value }
            },
        ]
    }

    /// User-initiated check. Also the way to act on a pending gentle reminder: Sparkle shows the found update.
    public func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }
}

extension SparkleUpdaterController: SPUUpdaterDelegate {
    nonisolated public func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        #if DEBUG
        // Local debug builds never check in the background; "Check for Updates…" still works for testing.
        if updateCheck == .updatesInBackground {
            throw NSError(domain: "io.github.silt.app", code: 1, userInfo: [NSLocalizedDescriptionKey: "Background update checks are disabled in Debug builds."])
        }
        #endif
    }
}

extension SparkleUpdaterController: SPUStandardUserDriverDelegate {
    nonisolated public var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated public func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        // Only let Sparkle open its window right away when it wouldn't steal focus (e.g. just after launch).
        immediateFocus
    }

    nonisolated public func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        Task { @MainActor in
            if !handleShowingUpdate { self.pendingUpdateVersion = version }
        }
    }

    nonisolated public func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        Task { @MainActor in self.pendingUpdateVersion = nil }
    }

    nonisolated public func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in self.pendingUpdateVersion = nil }
    }
}
