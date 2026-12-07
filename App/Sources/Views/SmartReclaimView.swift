import SiltCore
import SwiftUI

struct SmartReclaimView: View {
    @Bindable var state: WorkbenchState
    @State private var copiedHintID: String?

    private var groupedByEcosystem: [(ecosystem: String, hits: [RuleHit], totalBytes: UInt64)] {
        let dict = Dictionary(grouping: state.filteredRuleHits, by: \.ecosystem)
        return dict.map { eco, hits in
            let sorted = hits.sorted { $0.physicalBytes > $1.physicalBytes }
            let sum = sorted.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
            return (eco, sorted, sum)
        }
        .sorted { $0.totalBytes > $1.totalBytes }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Summary & Quick Selection Controls
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Smart Reclaim")
                        .font(.title2.weight(.semibold))
                    Text(state.isScanning ? "Scanning APFS metadata via getattrlistbulk…" : "\(state.filteredRuleHits.count) artifact matches across \(groupedByEcosystem.count) ecosystems • \(state.lastScanSummaryText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("Stale Only", isOn: $state.showOnlyStale)
                    .toggleStyle(.checkbox)

                Button("Select Safe Stale") {
                    state.selectAllSafeStale()
                }
                .controlSize(.small)

                Button("Clear") {
                    state.clearSelection()
                }
                .controlSize(.small)
                .disabled(state.selectedHitIDs.isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if state.isScanning && state.ruleHits.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    if let prog = state.scanProgress {
                        Text("Scanned \(prog.filesScanned) files • \(ByteFormatter.format(prog.physicalBytesScanned)) physical")
                            .font(.callout.monospacedDigit())
                        Text(prog.currentDirectory)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: 480)
                    } else {
                        Text("Enumerating directory trees on NVMe worker pool…")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groupedByEcosystem.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Artifacts", systemImage: "checkmark.seal")
                } description: {
                    Text("No reclaimable developer caches or artifacts match your current search and risk filter.")
                } actions: {
                    Button("Rescan") { state.startScan() }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(groupedByEcosystem, id: \.ecosystem) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group.ecosystem)
                                        .font(.headline)
                                    Text("\(group.hits.count)")
                                        .font(.caption.monospacedDigit())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                    Spacer()
                                    Text(ByteFormatter.format(group.totalBytes))
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 4)

                                ForEach(group.hits) { hit in
                                    RuleHitCard(
                                        hit: hit,
                                        isSelected: state.selectedHitIDs.contains(hit.id),
                                        isCopied: copiedHintID == hit.id,
                                        onToggle: { state.toggleHitSelection(hit) },
                                        onCopyHint: {
                                            DesktopActions.copyToPasteboard(hit.rebuildHint)
                                            copiedHintID = hit.id
                                            Task {
                                                try? await Task.sleep(for: .seconds(1.5))
                                                if copiedHintID == hit.id { copiedHintID = nil }
                                            }
                                        },
                                        onReveal: {
                                            if hit.reclaimMethod == .quarantineDelete {
                                                DesktopActions.revealInFinder(path: hit.path)
                                            }
                                        },
                                        onQuickLook: {
                                            if hit.reclaimMethod == .quarantineDelete {
                                                QuickLookController.shared.togglePreview(for: hit.path)
                                            }
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }

            Divider()

            // Sticky Bottom Action Bar
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(state.selectedHits.count) item(s) selected")
                        .font(.callout.weight(.semibold))
                    Text("Physical APFS space to reclaim: \(ByteFormatter.format(state.selectedPhysicalTotal))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { await state.quarantineSelected(moveToTrash: true) }
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
                .disabled(state.selectedHits.isEmpty)

                Button {
                    Task { await state.quarantineSelected(moveToTrash: false) }
                } label: {
                    Label("Quarantine Selected", systemImage: "archivebox.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.selectedHits.isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.regularMaterial)
        }
    }
}

private struct RuleHitCard: View {
    let hit: RuleHit
    let isSelected: Bool
    let isCopied: Bool
    let onToggle: () -> Void
    let onCopyHint: () -> Void
    let onReveal: () -> Void
    let onQuickLook: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: checkboxSymbol)
                    .font(.title3)
                    .foregroundStyle(checkboxColor)
            }
            .buttonStyle(.plain)
            .disabled(hit.isLocked || hit.isProtected)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(hit.displayName)
                        .font(.headline)
                        .lineLimit(1)

                    RiskPill(risk: hit.risk)

                    // Idle Age Pill
                    Text("Idle \(hit.staleness.idleDays)d")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(hit.isStaleEnough ? Color.blue.opacity(0.14) : Color.secondary.opacity(0.12), in: Capsule())
                        .foregroundStyle(hit.isStaleEnough ? .blue : .secondary)

                    if hit.sharedHardlinkDetected {
                        Label("Hardlinks Deduped", systemImage: "link")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                            .foregroundStyle(.purple)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 1) {
                        Text(ByteFormatter.format(hit.physicalBytes))
                            .font(.headline.monospacedDigit())
                        if hit.isSparse && hit.logicalBytes > hit.physicalBytes {
                            Text("Logical \(ByteFormatter.format(hit.logicalBytes)) (sparse)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Text(hit.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                // Process Lock Warning Badge (live libproc)
                if let firstLock = hit.processLocks.first {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                        let lockDesc = firstLock.kind == .currentWorkingDirectory ? "CWD" : "Open FD"
                        Text("Locked by \(firstLock.processName) (PID \(firstLock.pid) • \(lockDesc)) — disabled for safety")
                        if hit.processLocks.count > 1 {
                            Text("+\(hit.processLocks.count - 1) more")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }

                // Bottom Metadata & Copyable Rebuild Hint Pill
                HStack(spacing: 10) {
                    Text(hit.ruleName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    Button(action: onCopyHint) {
                        HStack(spacing: 4) {
                            Image(systemName: isCopied ? "checkmark" : "terminal")
                            Text(isCopied ? "Copied!" : hit.rebuildHint)
                                .lineLimit(1)
                        }
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.7), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Click to copy recovery/rebuild command")

                    Spacer()

                    if hit.reclaimMethod == .quarantineDelete {
                        Button(action: onQuickLook) {
                            Image(systemName: "eye")
                        }
                        .buttonStyle(.borderless)
                        .help("Quick Look")

                        Button(action: onReveal) {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.16), lineWidth: 1)
        )
        .opacity(hit.isLocked || hit.isProtected ? 0.72 : 1.0)
    }

    private var checkboxSymbol: String {
        if hit.isLocked || hit.isProtected { return "lock.square.fill" }
        return isSelected ? "checkmark.square.fill" : "square"
    }

    private var checkboxColor: Color {
        if hit.isLocked || hit.isProtected { return .red }
        return isSelected ? .accentColor : .secondary
    }
}

struct RiskPill: View {
    let risk: RuleRisk

    var body: some View {
        Text(risk.rawValue.capitalized)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch risk {
        case .safe: return .green
        case .moderate: return .orange
        case .caution: return .red
        }
    }
}
