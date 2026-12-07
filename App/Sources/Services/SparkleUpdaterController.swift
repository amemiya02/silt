import Foundation
import Observation
import Sparkle

/// Wraps Sparkle 2 `SPUStandardUpdaterController`.
/// In Ad-Hoc local contributor builds without a configured `SUPublicEDKey`, initializes safely
/// without starting automatic background update checks or presenting startup error alerts.
@MainActor
@Observable
public final class SparkleUpdaterController {
    public private(set) var isConfiguredForReleases: Bool = false
    public private(set) var canCheckForUpdates: Bool = false

    private let controller: SPUStandardUpdaterController
    private var canCheckObservation: NSKeyValueObservation?

    public init() {
        let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let configured = !publicKey.isEmpty && !feedURL.isEmpty
        self.isConfiguredForReleases = configured

        self.controller = SPUStandardUpdaterController(
            startingUpdater: configured,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )

        self.canCheckForUpdates = configured && controller.updater.canCheckForUpdates
        self.canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            let available = change.newValue ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.canCheckForUpdates = self.isConfiguredForReleases && available
            }
        }
    }

    public func checkForUpdates() {
        guard isConfiguredForReleases else { return }
        controller.checkForUpdates(nil)
    }
}
