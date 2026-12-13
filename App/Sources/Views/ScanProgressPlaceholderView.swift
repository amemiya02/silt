import SiltCore
import SwiftUI

/// Shared live scan progress view used across Smart Reclaim, Space Radar, and Deep Explorer
/// while background workers populate `ScanArena`. Always fills available height so tab headers
/// stay pinned cleanly at the top of the Workbench window.
struct ScanProgressPlaceholderView: View {
    let title: LocalizedStringKey
    let progress: ScanProgress?

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)

            Text(title)
                .font(.headline)

            if let prog = progress {
                Text("Scanned \(prog.filesScanned) files • \(ByteFormatter.format(prog.physicalBytesScanned)) physical")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.primary)

                Text(prog.currentDirectory)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 480)
            } else {
                Text("Enumerating directory trees on NVMe worker pool…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
