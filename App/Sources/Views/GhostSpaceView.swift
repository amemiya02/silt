import SiltCore
import SwiftUI

struct GhostSpaceView: View {
    @Bindable var state: WorkbenchState
    @State private var thinGigabytes: Double = 20
    @State private var snapshotPendingDelete: APFSSnapshotRecord?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ghost Space & APFS Snapshots")
                            .font(.title2.weight(.semibold))
                        Text("Inspect macOS purgeable space and local APFS snapshots enumerated directly via fs_snapshot_list().")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await state.refreshVolumeMetrics() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }

                // APFS Volume Capacity Cards
                if let metrics = state.volumeMetrics {
                    HStack(spacing: 12) {
                        MetricTile(
                            title: "Total Volume",
                            value: ByteFormatter.format(metrics.totalBytes),
                            subtitle: "\(metrics.volumeName) (\(metrics.fsTypeName.uppercased()))",
                            accent: .secondary
                        )
                        MetricTile(
                            title: "Allocated Used",
                            value: ByteFormatter.format(metrics.allocatedUsedBytes),
                            subtitle: "Physical blocks currently claimed",
                            accent: .accentColor
                        )
                        MetricTile(
                            title: "Purgeable Ghost Space",
                            value: ByteFormatter.format(metrics.purgeableGhostBytes),
                            subtitle: "Reclaimable by macOS / snapshots",
                            accent: .orange
                        )
                        MetricTile(
                            title: "Directly Free",
                            value: ByteFormatter.format(metrics.directlyFreeBytes),
                            subtitle: "Immediate unallocated APFS free",
                            accent: .green
                        )
                    }

                    // Thinning Action Panel
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Time Machine Local Snapshot Thinning")
                            .font(.headline)
                        Text("When macOS reports large Purgeable Ghost Space after deleting build artifacts, local APFS snapshots may still pin old blocks. Requesting thinning invokes Apple's tmutil with macOS administrator consent.")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 14) {
                            Text("Target to thin:")
                                .font(.callout)
                            Slider(value: $thinGigabytes, in: 5...200, step: 5)
                                .frame(width: 220)
                            Text("\(Int(thinGigabytes)) GB")
                                .font(.callout.monospacedDigit().weight(.semibold))
                                .frame(width: 56, alignment: .trailing)

                            Spacer()

                            Button {
                                let bytes = UInt64(thinGigabytes) * 1_000_000_000
                                Task { await state.thinLocalSnapshots(bytes: bytes) }
                            } label: {
                                Label("Request Snapshot Thinning", systemImage: "wand.and.stars")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(16)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                    )

                    // Local Snapshots List
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Mounted Local APFS Snapshots")
                                .font(.headline)
                            Text("\(metrics.snapshotCount)")
                                .font(.caption.monospacedDigit())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }

                        if metrics.snapshots.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text("No local APFS snapshots are currently pinning disk blocks on \(metrics.mountPoint).")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        } else {
                            ForEach(metrics.snapshots, id: \.name) { snapshot in
                                HStack(spacing: 12) {
                                    Image(systemName: snapshot.name.contains("TimeMachine") ? "clock.arrow.circlepath" : "lock.doc")
                                        .font(.title3)
                                        .foregroundStyle(snapshot.name.contains("TimeMachine") ? Color.orange : Color.secondary)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(snapshot.name)
                                            .font(.callout.monospaced().weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        HStack(spacing: 12) {
                                            Text("Mount: \(snapshot.mountPath)")
                                            if let created = snapshot.createdAt {
                                                Text("Created: \(created.formatted(date: .abbreviated, time: .shortened))")
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    let isOSBootSnap = snapshot.name.hasPrefix("com.apple.os.update-")
                                    if isOSBootSnap {
                                        Text("Sealed OS Snapshot")
                                            .font(.caption2)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(.quaternary, in: Capsule())
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Button(role: .destructive) {
                                            snapshotPendingDelete = snapshot
                                        } label: {
                                            Label("Delete Snapshot", systemImage: "trash")
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                .padding(12)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                                )
                            }
                        }
                    }
                } else {
                    ProgressView("Inspecting APFS container metrics…")
                        .frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(20)
        }
        .confirmationDialog(
            "Delete Local APFS Snapshot?",
            isPresented: Binding(
                get: { snapshotPendingDelete != nil },
                set: { if !$0 { snapshotPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let snap = snapshotPendingDelete {
                Button("Delete \(snap.name)", role: .destructive) {
                    Task { await state.deleteSnapshot(snap) }
                    snapshotPendingDelete = nil
                }
            }
            Button("Cancel", role: .cancel) {
                snapshotPendingDelete = nil
            }
        } message: {
            Text("Deleting a local snapshot prompts for macOS administrator authentication and cannot be undone.")
        }
    }
}

private struct MetricTile: View {
    let title: LocalizedStringKey
    let value: String
    let subtitle: LocalizedStringKey
    let accent: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.monospacedDigit().weight(.bold))
                .foregroundStyle(accent)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
        )
    }
}
