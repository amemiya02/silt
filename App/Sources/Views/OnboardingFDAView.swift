import SiltCore
import SwiftUI

struct FDABannerView: View {
    @Bindable var state: WorkbenchState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Full Disk Access Not Yet Granted")
                        .font(.callout.weight(.semibold))
                    Text("Until then, scans skip Desktop, Documents, Downloads, iCloud Drive and app containers to avoid permission prompts. Pick one as the scan folder to include it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Setup Guide") {
                    state.showFDASheet = true
                }
                .controlSize(.small)

                Button("Open System Settings") {
                    DesktopActions.openFullDiskAccessSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    state.fdaBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss banner for this session")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.orange.opacity(0.12))

            Divider()
        }
    }
}

struct OnboardingFDAView: View {
    @Bindable var state: WorkbenchState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: state.fdaStatus == .granted ? "checkmark.shield.fill" : "lock.shield.fill")
                    .font(.largeTitle)
                    .foregroundStyle(state.fdaStatus == .granted ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Full Disk Access for Silt")
                        .font(.title2.weight(.bold))
                    Text(statusSubtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Why Silt requests Full Disk Access")
                    .font(.headline)

                bullet("Inspects protected ~/Library/Caches, ~/Library/Containers, and Xcode DerivedData via Darwin getattrlistbulk().")
                bullet("Never transmits file names or telemetry off your Mac — 100% local, open-source inspection.")
                bullet("Hardcoded safety guards always block /System, ~/.ssh, ~/.gnupg, Documents, and active .git folders.")
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 6) {
                Text("How to enable:")
                    .font(.subheadline.weight(.semibold))
                Text("1. Click \"Open System Settings\" below.")
                Text("2. Locate Silt in Privacy & Security → Full Disk Access and toggle it on.")
                Text("3. Return to Silt — status refreshes automatically when the window regains focus.")
                Text("4. After updating Silt, if it is already toggled on, select it, click \"−\" to remove it, \"+\" to re-add Silt, and relaunch.")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            Spacer()

            HStack {
                Button("Re-check Now") {
                    state.refreshFDAStatus()
                }

                Spacer()

                if state.fdaStatus != .granted {
                    Button("Open System Settings") {
                        DesktopActions.openFullDiskAccessSettings()
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 540, height: 435)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.refreshFDAStatus()
        }
    }

    private var statusSubtitle: LocalizedStringKey {
        switch state.fdaStatus {
        case .granted: return "Permission granted — full APFS and ~/Library inspection active."
        case .denied: return "Currently restricted — some ~/Library and container caches cannot be read."
        case .unknown: return "Status undetermined — verify Silt in System Settings."
        }
    }

    private func bullet(_ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
                .padding(.top, 2)
            Text(text)
                .font(.callout)
        }
    }
}
