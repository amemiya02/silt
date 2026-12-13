import SiltCore
import SwiftUI

struct WorkbenchShellView: View {
    @Bindable var state: WorkbenchState

    var body: some View {
        NavigationSplitView {
            List(WorkbenchTab.allCases, selection: $state.selectedTab) { tab in
                NavigationLink(value: tab) {
                    HStack {
                        Label(LocalizedStringKey(tab.rawValue), systemImage: tab.systemImage)
                        Spacer()
                        badge(for: tab)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 260)
            .safeAreaInset(edge: .bottom) {
                sidebarVolumeFooter
            }
        } detail: {
            VStack(spacing: 0) {
                // Live Full Disk Access Banner when denied (dismissible since FDA is optional)
                if state.fdaStatus == .denied && !state.fdaBannerDismissed {
                    FDABannerView(state: state)
                }

                // Error / Status Notification Bar
                if let error = state.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.callout)
                            .lineLimit(2)
                        Spacer()
                        Button("Dismiss") { state.errorMessage = nil }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.12))
                } else if let status = state.statusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(status)
                            .font(.callout)
                            .lineLimit(1)
                        Spacer()
                        Button("Dismiss") { state.statusMessage = nil }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.green.opacity(0.10))
                }

                // Active Tab Detail Content
                Group {
                    switch state.selectedTab {
                    case .smartReclaim:
                        SmartReclaimView(state: state)
                    case .spaceRadar:
                        TreemapCanvasView(state: state)
                    case .deepExplorer:
                        DirectoryOutlineView(state: state)
                    case .ghostSpace:
                        GhostSpaceView(state: state)
                    case .quarantineVault:
                        QuarantineAuditView(state: state)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .searchable(text: $state.searchQuery, placement: .toolbar, prompt: "Filter rules, paths, or audit log")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    state.chooseCustomScanDirectory()
                } label: {
                    Label(abbreviatedRoot, systemImage: "folder")
                }
                .help("Choose scan root folder (⌘O)")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                if state.selectedTab == .smartReclaim {
                    Picker("Risk", selection: $state.riskFilter) {
                        ForEach(RiskFilter.allCases) { filter in
                            Text(LocalizedStringKey(filter.rawValue)).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    // Size to the segment labels; a fixed 240pt clipped "All Risks" / "Caution" in the toolbar.
                    .fixedSize()
                }

                if state.isScanning {
                    Button {
                        state.cancelScan()
                    } label: {
                        Label("Stop Scan", systemImage: "stop.circle")
                    }
                } else {
                    Button {
                        state.startScan()
                    } label: {
                        Label("Scan", systemImage: "arrow.clockwise")
                    }
                    .help("Rescan selected folder (⌘R)")
                }
            }
        }
        .sheet(isPresented: $state.showFDASheet) {
            OnboardingFDAView(state: state)
        }
    }

    @ViewBuilder
    private func badge(for tab: WorkbenchTab) -> some View {
        switch tab {
        case .smartReclaim:
            if state.reclaimablePhysicalTotal > 0 {
                Text(ByteFormatter.format(state.reclaimablePhysicalTotal))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
            }
        case .ghostSpace:
            if let ghost = state.volumeMetrics?.purgeableGhostBytes, ghost > 0 {
                Text(ByteFormatter.format(ghost))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .quarantineVault:
            let activeCount = state.quarantineBatches.filter { $0.batchStatus == .active }.count
            if activeCount > 0 {
                Text("\(activeCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.20), in: Capsule())
            }
        default:
            EmptyView()
        }
    }

    private var sidebarVolumeFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if state.isScanning, let prog = state.scanProgress {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("\(prog.filesScanned) files")
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Text(ByteFormatter.format(prog.physicalBytesScanned))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if let metrics = state.volumeMetrics {
                HStack {
                    Text(metrics.volumeName)
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text("\(ByteFormatter.format(metrics.directlyFreeBytes)) free")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
                }
                Text("\(ByteFormatter.format(metrics.purgeableGhostBytes)) purgeable • \(metrics.snapshotCount) snap")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var abbreviatedRoot: String {
        let home = NSHomeDirectory()
        if state.scanRootPath == home { return String(localized: "Home (~)") }
        let name = (state.scanRootPath as NSString).lastPathComponent
        return name.isEmpty ? "/" : name
    }
}
