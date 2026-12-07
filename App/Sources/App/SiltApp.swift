import AppKit
import SiltCore
import SwiftUI

@main
struct SiltApp: App {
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
                Image(systemName: state.isBelowFreeSpaceThreshold ? "externaldrive.badge.exclamationmark" : "internaldrive")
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
                        Text(state.fdaStatus.rawValue.capitalized)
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

            Section("Software Updates (Sparkle 2)") {
                HStack {
                    Text(
                        state.updater.isConfiguredForReleases
                            ? "Automatic update checks are configured."
                            : "Local Ad-Hoc build — Sparkle auto-updates activate in signed GitHub releases."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Now") {
                        state.updater.checkForUpdates()
                    }
                    .disabled(!state.updater.canCheckForUpdates)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 300)
        .padding()
    }
}
