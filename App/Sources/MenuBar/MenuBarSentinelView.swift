import AppKit
import SiltCore
import SwiftUI

struct MenuBarSentinelView: View {
    @Bindable var state: WorkbenchState
    let openWorkbench: () -> Void
    @Environment(\.openSettings) private var openSettings
    @State private var confirmQuickQuarantine = false

    private var quickQuarantineTitle: String {
        if state.isReclaiming { return String(localized: "Quarantining…") }
        guard state.safeStaleReclaimableTotal > 0 else { return String(localized: "Quick Quarantine Safe Stale Items") }
        let size = ByteFormatter.format(state.safeStaleReclaimableTotal)
        if confirmQuickQuarantine {
            let count = state.ruleHits.filter(\.defaultSelected).count
            return String(localized: "Confirm: quarantine \(count) item(s) (\(size))")
        }
        return String(localized: "Quick Quarantine Safe Stale (\(size))")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 10) {
                Image(state.isBelowFreeSpaceThreshold ? "MenuBarIconAlert" : "MenuBarIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .foregroundStyle(state.isBelowFreeSpaceThreshold ? .orange : Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.volumeMetrics?.volumeName ?? "Macintosh HD")
                        .font(.headline)
                    Text(state.volumeMetrics?.isAPFS == true ? "APFS Physical Telemetry" : "Volume Telemetry")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await state.refreshVolumeMetrics() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh APFS volume metrics")
            }

            // Stacked APFS Storage Gauge
            if let metrics = state.volumeMetrics {
                VStack(alignment: .leading, spacing: 8) {
                    GeometryReader { geo in
                        let w = max(geo.size.width, 1)
                        let effectiveUsedRatio = metrics.totalBytes > 0
                            ? Double(metrics.effectiveUsedBytes) / Double(metrics.totalBytes)
                            : 0
                        let purgeableRatio = metrics.purgeableFraction
                        HStack(spacing: 1.5) {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(state.isBelowFreeSpaceThreshold ? Color.orange : Color.accentColor)
                                .frame(width: max(4, w * effectiveUsedRatio))
                            if purgeableRatio > 0.002 {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.yellow.opacity(0.85))
                                    .frame(width: max(3, w * purgeableRatio))
                            }
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.secondary.opacity(0.18))
                        }
                    }
                    .frame(height: 10)
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    HStack(spacing: 12) {
                        LegendPill(color: state.isBelowFreeSpaceThreshold ? .orange : .accentColor, label: "Used", value: ByteFormatter.format(metrics.effectiveUsedBytes))
                        LegendPill(color: .yellow, label: "Purgeable", value: ByteFormatter.format(metrics.purgeableGhostBytes))
                        LegendPill(color: .green, label: "Free", value: ByteFormatter.format(metrics.directlyFreeBytes))
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            } else {
                ProgressView("Reading APFS volume…")
                    .controlSize(.small)
            }

            if state.isBelowFreeSpaceThreshold {
                Label("Directly free space is below your \(Int(state.lowSpaceThresholdGB)) GB threshold.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            // Active Throttled Purge Progress
            if state.isPurging {
                let progress = state.activePurgeProgress
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("Throttled background purge…")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text(ByteFormatter.format(progress?.bytesFreed ?? 0))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("\((progress?.filesDeleted ?? 0).formatted()) files unlinked")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
            }

            // Top Reclaimable Summary
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Top Reclaimable Opportunities")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state.safeStaleReclaimableTotal > 0 {
                        Text("\(ByteFormatter.format(state.safeStaleReclaimableTotal)) safe")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }

                if state.ruleHits.isEmpty {
                    Text("Open Workbench to scan workspaces and developer caches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(state.ruleHits.prefix(4)) { hit in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(riskColor(hit.risk))
                                .frame(width: 7, height: 7)
                            Text(hit.displayName)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if hit.isLocked {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                            Text(ByteFormatter.format(hit.physicalBytes))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Gentle reminder from a background update check (Sparkle never pops over other apps).
            if let version = state.updater.pendingUpdateVersion {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Silt \(version) is available")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("Install…") {
                        state.updater.checkForUpdates()
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Primary Actions
            VStack(spacing: 6) {
                Button {
                    openWorkbench()
                } label: {
                    Label("Open Workbench", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                // Two-step: the popover shows no item list, so the first click only states what will move.
                Button {
                    if confirmQuickQuarantine {
                        confirmQuickQuarantine = false
                        Task { await state.quickQuarantineSafeStale() }
                    } else {
                        confirmQuickQuarantine = true
                    }
                } label: {
                    Label(quickQuarantineTitle, systemImage: confirmQuickQuarantine ? "checkmark.circle" : "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(confirmQuickQuarantine ? .orange : nil)
                .disabled(state.safeStaleReclaimableTotal == 0 || state.isReclaiming)

                if let error = state.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                } else if let status = state.statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            HStack {
                Button("Preferences…") {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button("Check for Updates…") {
                    state.updater.checkForUpdates()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(!state.updater.canCheckForUpdates)

                Spacer()

                Button("Quit Silt") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func riskColor(_ risk: RuleRisk) -> Color {
        switch risk {
        case .safe: return .green
        case .moderate: return .orange
        case .caution: return .red
        }
    }
}

private struct LegendPill: View {
    let color: Color
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 6, height: 6)
                Text(label).font(.caption2).foregroundStyle(.secondary)
            }
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
