import AppKit
import SiltCore
import SwiftUI

struct TreemapCanvasView: View {
    @Bindable var state: WorkbenchState
    @State private var tiles: [TreemapTile] = []
    @State private var hoveredTileID: UInt32?
    @State private var selectedTileID: UInt32?
    @State private var pointerLocation: CGPoint = .zero
    @State private var canvasSize: CGSize = .zero
    @State private var layoutTask: Task<Void, Never>?

    private var hoveredTile: TreemapTile? {
        guard let hoveredTileID else { return nil }
        return tiles.first { $0.nodeIndex == hoveredTileID }
    }

    private var activeTileForActions: TreemapTile? {
        if let hoveredTile { return hoveredTile }
        if let selectedTileID { return tiles.first { $0.nodeIndex == selectedTileID } }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            // Animated Breadcrumb & Metrics Header
            HStack(spacing: 12) {
                if state.arena == nil || state.treemapBreadcrumbs.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Space Radar")
                            .font(.title2.weight(.semibold))
                        Text("Metal-accelerated treemap of APFS physical allocation")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(state.treemapBreadcrumbs.enumerated()), id: \.element.index) { offset, crumb in
                                if offset > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Button {
                                    withAnimation(.snappy(duration: 0.22)) {
                                        state.drillDownTreemap(to: crumb.index)
                                    }
                                } label: {
                                    Text(crumb.name)
                                        .font(.callout.weight(offset == state.treemapBreadcrumbs.count - 1 ? .semibold : .regular))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            offset == state.treemapBreadcrumbs.count - 1
                                                ? Color.accentColor.opacity(0.16)
                                                : Color.secondary.opacity(0.10),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if let arena = state.arena, Int(state.treemapRootIndex) < arena.nodeCount {
                    let current = arena.nodes[Int(state.treemapRootIndex)]
                    Text("\(ByteFormatter.format(current.physicalBytes)) physical • \(current.subtreeFileCount) files")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Text("Click folder to zoom • Space for Quick Look")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if state.arena == nil {
                if state.isScanning {
                    ScanProgressPlaceholderView(
                        title: "Building Space Radar…",
                        progress: state.scanProgress
                    )
                } else {
                    ContentUnavailableView {
                        Label("No Scan Data Loaded", systemImage: "square.grid.3x3")
                    } description: {
                        Text("Run a scan to visualize disk space distribution with Metal acceleration.")
                    } actions: {
                        Button("Start Scan") { state.startScan() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        // Metal-backed SwiftUI Canvas via .drawingGroup()
                        Canvas(opaque: false, rendersAsynchronously: true) { context, _ in
                            for tile in tiles {
                                let rect = CGRect(
                                    x: tile.rect.x,
                                    y: tile.rect.y,
                                    width: tile.rect.width,
                                    height: tile.rect.height
                                )
                                let isHovered = (tile.nodeIndex == hoveredTileID)
                                let isSelected = (tile.nodeIndex == selectedTileID)
                                let radius = min(6.0, min(rect.width, rect.height) * 0.18)
                                let shape = Path(roundedRect: rect, cornerRadius: radius)

                                let baseColor = tileColor(for: tile)
                                context.fill(shape, with: .color(baseColor.opacity(isHovered ? 0.94 : 0.78)))

                                let borderColor: Color = isHovered
                                    ? .white
                                    : (isSelected ? Color.accentColor : Color.black.opacity(0.22))
                                context.stroke(
                                    shape,
                                    with: .color(borderColor),
                                    lineWidth: isHovered ? 2.0 : (isSelected ? 1.5 : 0.75)
                                )

                                // Draw tile label when tile area is legible
                                if rect.width >= 58 && rect.height >= 26 {
                                    let textRect = rect.insetBy(dx: 6, dy: 4)
                                    let label = Text(tile.name)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white)
                                    context.draw(
                                        label,
                                        in: CGRect(x: textRect.minX, y: textRect.minY, width: textRect.width, height: 15)
                                    )
                                    if rect.height >= 40 {
                                        let sizeLabel = Text(ByteFormatter.format(tile.physicalBytes))
                                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.85))
                                        context.draw(
                                            sizeLabel,
                                            in: CGRect(x: textRect.minX, y: textRect.minY + 15, width: textRect.width, height: 13)
                                        )
                                    }
                                }
                            }
                        }
                        .drawingGroup()
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let pt):
                                pointerLocation = pt
                                hoveredTileID = hitTestTile(at: pt)?.nodeIndex
                            case .ended:
                                hoveredTileID = nil
                            }
                        }
                        .onTapGesture { location in
                            guard let tile = hitTestTile(at: location) else { return }
                            selectedTileID = tile.nodeIndex
                            if tile.isDirectory {
                                withAnimation(.snappy(duration: 0.22)) {
                                    state.drillDownTreemap(to: tile.nodeIndex)
                                }
                            }
                        }
                        .contextMenu {
                            if let tile = activeTileForActions {
                                Text(tile.name)
                                Divider()
                                Button {
                                    QuickLookController.shared.togglePreview(for: tile.path)
                                } label: {
                                    Label("Quick Look", systemImage: "eye")
                                }
                                Button {
                                    DesktopActions.revealInFinder(path: tile.path)
                                } label: {
                                    Label("Reveal in Finder", systemImage: "folder")
                                }
                                Button {
                                    DesktopActions.openInTerminal(path: tile.path)
                                } label: {
                                    Label("Open in Terminal", systemImage: "terminal")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    Task {
                                        await state.quarantineSinglePath(tile.path, physicalBytes: tile.physicalBytes)
                                    }
                                } label: {
                                    Label("Quarantine", systemImage: "archivebox")
                                }
                            }
                        }
                        .focusable()
                        .onKeyPress(.space) {
                            if let tile = activeTileForActions {
                                QuickLookController.shared.togglePreview(for: tile.path)
                                return .handled
                            }
                            return .ignored
                        }
                        .onKeyPress(.escape) {
                            if state.treemapBreadcrumbs.count > 1 {
                                let parentCrumb = state.treemapBreadcrumbs[state.treemapBreadcrumbs.count - 2]
                                withAnimation(.snappy(duration: 0.22)) {
                                    state.drillDownTreemap(to: parentCrumb.index)
                                }
                                return .handled
                            }
                            return .ignored
                        }

                        // Floating 120Hz Hover Tooltip
                        if let hovered = hoveredTile {
                            TreemapTooltipCard(tile: hovered)
                                .offset(
                                    x: tooltipX(for: pointerLocation.x, containerWidth: proxy.size.width),
                                    y: tooltipY(for: pointerLocation.y, containerHeight: proxy.size.height)
                                )
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(10)
                    .onAppear {
                        canvasSize = CGSize(width: max(0, proxy.size.width - 20), height: max(0, proxy.size.height - 20))
                        recomputeLayout()
                    }
                    .onChange(of: proxy.size) { _, newSize in
                        canvasSize = CGSize(width: max(0, newSize.width - 20), height: max(0, newSize.height - 20))
                        recomputeLayout()
                    }
                    .onChange(of: state.treemapRootIndex) { _, _ in
                        hoveredTileID = nil
                        selectedTileID = nil
                        recomputeLayout()
                    }
                    .onChange(of: state.arena?.scannedAt) { _, _ in
                        recomputeLayout()
                    }
                }
            }
        }
    }

    private func recomputeLayout() {
        guard let arena = state.arena, canvasSize.width > 10, canvasSize.height > 10 else {
            tiles = []
            return
        }
        let rootIdx = state.treemapRootIndex
        let bounds = TreemapRect(x: 0, y: 0, width: canvasSize.width, height: canvasSize.height)

        layoutTask?.cancel()
        layoutTask = Task.detached(priority: .userInitiated) {
            let computed = SquarifiedTreemapLayout.compute(
                arena: arena,
                rootNodeIndex: rootIdx,
                bounds: bounds,
                maxTiles: 300,
                minTileDimension: 4.0,
                padding: 2.0
            )
            if Task.isCancelled { return }
            await MainActor.run {
                tiles = computed
            }
        }
    }

    private func hitTestTile(at point: CGPoint) -> TreemapTile? {
        for tile in tiles {
            if tile.rect.contains(x: point.x, y: point.y) {
                return tile
            }
        }
        return nil
    }

    private func tileColor(for tile: TreemapTile) -> Color {
        if !tile.isDirectory {
            return Color(hue: 0.57, saturation: 0.48, brightness: 0.55)
        }
        let lower = tile.name.lowercased()
        if lower == "node_modules" || lower == ".next" || lower == ".turbo" {
            return Color(hue: 0.09, saturation: 0.72, brightness: 0.72)
        }
        if lower == "target" || lower == ".build" || lower == "deriveddata" {
            return Color(hue: 0.03, saturation: 0.68, brightness: 0.68)
        }
        if lower == ".venv" || lower == "venv" || lower == "caches" {
            return Color(hue: 0.36, saturation: 0.56, brightness: 0.55)
        }
        // Deterministic rich hue per directory name
        var hash: UInt64 = 14695981039346656037
        for byte in tile.name.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let hue = Double(hash % 360) / 360.0
        return Color(hue: hue, saturation: 0.52, brightness: 0.58)
    }

    private func tooltipX(for px: Double, containerWidth: Double) -> Double {
        let cardWidth = 280.0
        if px + 18 + cardWidth > containerWidth - 16 {
            return max(8, px - cardWidth - 14)
        }
        return px + 16
    }

    private func tooltipY(for py: Double, containerHeight: Double) -> Double {
        let cardHeight = 86.0
        if py + 18 + cardHeight > containerHeight - 16 {
            return max(8, py - cardHeight - 14)
        }
        return py + 16
    }
}

private struct TreemapTooltipCard: View {
    let tile: TreemapTile

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: tile.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundStyle(Color.accentColor)
                Text(tile.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
            HStack(spacing: 10) {
                Text("Physical: \(ByteFormatter.format(tile.physicalBytes))")
                    .font(.caption.monospacedDigit().weight(.medium))
                Text(String(format: "%.1f%%", tile.fractionOfParent * 100))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if tile.logicalBytes > tile.physicalBytes + 4096 {
                Text("Logical: \(ByteFormatter.format(tile.logicalBytes)) (sparse savings)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.orange)
            }
            Text(tile.path)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(10)
        .frame(width: 276, alignment: .leading)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
    }
}
