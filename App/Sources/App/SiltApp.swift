import AppKit
import SiltCore
import SwiftUI

/// Launching Silt again (Finder, Spotlight, `open -a Silt`) while it runs opens the Workbench,
/// since a menu bar app has no Dock icon to click.
final class SiltAppDelegate: NSObject, NSApplicationDelegate {
    static let openWorkbenchNotification = Notification.Name("SiltOpenWorkbench")

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NotificationCenter.default.post(name: Self.openWorkbenchNotification, object: nil) }
        return true
    }
}

@main
struct SiltApp: App {
    @NSApplicationDelegateAdaptor(SiltAppDelegate.self) private var appDelegate
    @State private var state = WorkbenchState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra {
            MenuBarSentinelView(state: state) {
                openWindow(id: "workbench")
                state.workbenchDidOpen()
            }
        } label: {
            Label {
                Text("Silt")
            } icon: {
                Image(state.isBelowFreeSpaceThreshold ? "MenuBarIconAlert" : "MenuBarIcon")
                    .renderingMode(.template)
            }
            // The status item label lives for the whole app lifetime, so it hosts the reopen hook.
            .onReceive(NotificationCenter.default.publisher(for: SiltAppDelegate.openWorkbenchNotification)) { _ in
                openWindow(id: "workbench")
                state.workbenchDidOpen()
            }
        }
        .menuBarExtraStyle(.window)

        Window("Silt — APFS Disk Space Radar", id: "workbench") {
            WorkbenchShellView(state: state)
                .frame(minWidth: 1020, minHeight: 680)
                .onAppear {
                    state.workbenchDidOpen()
                }
                .onDisappear {
                    state.workbenchDidClose()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    state.refreshFDAStatus()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    state.updater.checkForUpdates()
                }
                .disabled(!state.updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button("Scan Folder…") {
                    state.chooseCustomScanDirectory()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Rescan Current Location") {
                    state.startScan()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }

        Settings {
            SiltSettingsView(state: state)
        }
    }
}

private struct SiltSettingsView: View {
    @Bindable var state: WorkbenchState
    @Bindable var updater: SparkleUpdaterController

    init(state: WorkbenchState) {
        self.state = state
        self.updater = state.updater
    }

    var body: some View {
        Form {
            Section("Menu Bar Sentinel") {
                HStack {
                    Text("Low Free Space Alert Threshold")
                    Spacer()
                    Slider(value: $state.lowSpaceThresholdGB, in: 5...200, step: 5)
                        .frame(width: 180)
                    Text("\(Int(state.lowSpaceThresholdGB)) GB")
                        .monospacedDigit()
                        .frame(width: 55, alignment: .trailing)
                }
            }

            Section("Permissions & Rules") {
                LabeledContent("Full Disk Access") {
                    HStack(spacing: 8) {
                        Text(LocalizedStringKey(state.fdaStatus.rawValue.capitalized))
                            .foregroundStyle(state.fdaStatus == .granted ? .green : .orange)
                        if state.fdaStatus != .granted {
                            Button("Open System Settings") {
                                DesktopActions.openFullDiskAccessSettings()
                            }
                        }
                    }
                }
                LabeledContent("Custom User Rules") {
                    Button("Reveal Rules Folder") {
                        let path = RuleLoader.userCustomRulesDirectory
                        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                        DesktopActions.revealInFinder(path: path)
                    }
                }
            }

            Section("Software Updates") {
                LabeledContent("Current Version", value: updater.currentVersion)
                if updater.isConfiguredForReleases {
                    Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                    Toggle("Automatically download and install updates", isOn: $updater.automaticallyDownloadsUpdates)
                        .disabled(!updater.automaticallyChecksForUpdates)
                    LabeledContent("Last Checked") {
                        if let date = updater.lastUpdateCheckDate {
                            Text(date, format: .relative(presentation: .named))
                        } else {
                            Text("Never")
                        }
                    }
                }
                HStack {
                    if let version = updater.pendingUpdateVersion {
                        Label("Silt \(version) is available", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    } else if !updater.isConfiguredForReleases {
                        Text("This build has no update feed configured.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(updater.pendingUpdateVersion == nil ? LocalizedStringKey("Check Now") : LocalizedStringKey("Install Update…")) {
                        updater.checkForUpdates()
                    }
                    .disabled(!updater.canCheckForUpdates)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 470)
        .padding()
    }
}
