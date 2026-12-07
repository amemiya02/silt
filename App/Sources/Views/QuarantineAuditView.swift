import SiltCore
import SwiftUI

struct QuarantineAuditView: View {
    @Bindable var state: WorkbenchState
    @State private var batchPendingPurge: QuarantineBatchRecord?

    private var activeBatches: [QuarantineBatchRecord] {
        state.quarantineBatches.filter { $0.batchStatus == .active || $0.batchStatus == .partiallyPurged }
    }

    private var filteredAuditEntries: [AuditLogEntry] {
        let q = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return state.auditEntries }
        return state.auditEntries.filter { entry in
            entry.targetPath.lowercased().contains(q)
                || entry.action.lowercased().contains(q)
                || (entry.ruleID?.lowercased().contains(q) ?? false)
                || (entry.detail?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quarantine Vault & Audit Log")
                            .font(.title2.weight(.semibold))
                        Text("Stage 1 moves files atomically via APFS rename(). Restore in one click or permanently purge with throttled background unlinkat().")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await state.refreshQuarantineAndAudit() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }

                // Active Throttled Purge Progress Banner
                // Shown from the moment a purge starts, so Cancel is reachable before the first progress callback.
                if state.isPurging {
                    let progress = state.activePurgeProgress
                    HStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Throttled Background Purge Running (PRIO_DARWIN_BG + IOPOL_THROTTLE)")
                                .font(.callout.weight(.semibold))
                            Text(progress.map { "\($0.filesDeleted.formatted()) files, \($0.dirsDeleted.formatted()) dirs unlinked • \(ByteFormatter.format($0.bytesFreed)) freed" } ?? "Starting…")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Cancel Purge", role: .destructive) {
                            state.cancelActivePurge()
                        }
                        .controlSize(.small)
                    }
                    .padding(12)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                }

                // Active Quarantine Batches
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Active Quarantined Batches")
                            .font(.headline)
                        Text("\(activeBatches.count)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }

                    if activeBatches.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "archivebox")
                                .foregroundStyle(.secondary)
                            Text("Quarantine vault is empty. Items quarantined from Smart Reclaim or Space Radar appear here before final deletion.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        ForEach(activeBatches) { batch in
                            QuarantineBatchCard(
                                batch: batch,
                                items: state.quarantineItemsByBatch[batch.batchID] ?? [],
                                isPurging: state.isPurging || state.isReclaiming,
                                onRestore: {
                                    Task { await state.restoreBatch(batch.batchID) }
                                },
                                onRequestPurge: {
                                    batchPendingPurge = batch
                                }
                            )
                        }
                    }
                }

                // Append-only Immutable Audit Log
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Immutable Audit History")
                            .font(.headline)
                        // Only the newest 100 rows render; say so instead of a count that doesn't match the list.
                        Text(filteredAuditEntries.count > 100 ? "100 of \(filteredAuditEntries.count)" : "\(filteredAuditEntries.count)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }

                    if filteredAuditEntries.isEmpty {
                        Text("No audit events recorded yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(filteredAuditEntries.prefix(100)) { entry in
                                HStack(alignment: .center, spacing: 12) {
                                    Text(entry.action.uppercased())
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(actionColor(entry.action).opacity(0.16), in: Capsule())
                                        .foregroundStyle(actionColor(entry.action))
                                        .frame(width: 92, alignment: .leading)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.targetPath)
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let detail = entry.detail, !detail.isEmpty {
                                            Text(detail)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer()

                                    if entry.bytesAffectedUInt64 > 0 {
                                        Text(ByteFormatter.format(entry.bytesAffectedUInt64))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }

                                    Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 130, alignment: .trailing)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                Divider()
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                        )
                    }
                }
            }
            .padding(20)
        }
        .confirmationDialog(
            "Permanently Purge Quarantined Batch?",
            isPresented: Binding(
                get: { batchPendingPurge != nil },
                set: { if !$0 { batchPendingPurge = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let batch = batchPendingPurge {
                Button("Purge \(ByteFormatter.format(batch.physicalBytesUInt64)) Permanently", role: .destructive) {
                    Task { await state.purgeBatch(batch.batchID) }
                    batchPendingPurge = nil
                }
            }
            Button("Cancel", role: .cancel) {
                batchPendingPurge = nil
            }
        } message: {
            Text("Silt will recursively unlink quarantined files on a throttled background thread using O_NOFOLLOW descriptors. This cannot be undone.")
        }
    }

    private func actionColor(_ action: String) -> Color {
        switch action {
        case "quarantine": return .blue
        case "restore": return .green
        case "purge", "trash": return .orange
        case "blocked": return .red
        default: return .secondary
        }
    }
}

private struct QuarantineBatchCard: View {
    let batch: QuarantineBatchRecord
    let items: [QuarantineItemRecord]
    let isPurging: Bool
    let onRestore: () -> Void
    let onRequestPurge: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("Batch \(String(batch.batchID.prefix(12)))")
                            .font(.headline.monospaced())
                        Text(ByteFormatter.format(batch.physicalBytesUInt64))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text("\(batch.itemCount) item(s) • Quarantined \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))\(batch.note.map { " • \($0)" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button(action: onRestore) {
                    Label("Undo / Restore", systemImage: "arrow.uturn.backward")
                }
                .disabled(isPurging)

                Button(role: .destructive, action: onRequestPurge) {
                    Label("Purge Permanently", systemImage: "flame")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(isPurging)
            }

            if !items.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items.prefix(6)) { item in
                        HStack {
                            Text(item.originalPath)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(ByteFormatter.format(item.physicalBytesUInt64))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if items.count > 6 {
                        Text("+\(items.count - 6) more item(s)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
        )
    }
}
