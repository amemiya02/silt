import AppKit
import SiltCore
import SwiftUI

/// High-performance Deep Explorer wrapping AppKit's virtualized `NSOutlineView` via `NSViewRepresentable`.
/// Lazily expands children on demand from `ScanArena` so 100k+ directory rows scroll at 120Hz with Spacebar Quick Look.
struct DirectoryOutlineView: View {
    @Bindable var state: WorkbenchState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Deep Explorer")
                        .font(.title2.weight(.semibold))
                    if let arena = state.arena {
                        Text("\(arena.totalFiles) files • \(arena.totalDirectories) dirs • Arena RAM: \(ByteFormatter.format(UInt64(arena.memoryFootprintBytes)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Virtualized AppKit NSOutlineView sorted by APFS physical allocated size")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if state.arena != nil {
                    Text("Press Space for Quick Look • Right-click for actions")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            if let arena = state.arena {
                ArenaOutlineRepresentable(
                    arena: arena,
                    searchQuery: state.searchQuery,
                    onQuarantine: { path, bytes in
                        Task { await state.quarantineSinglePath(path, physicalBytes: bytes) }
                    }
                )
            } else if state.isScanning {
                ScanProgressPlaceholderView(
                    title: "Scanning Directory Tree…",
                    progress: state.scanProgress
                )
            } else {
                ContentUnavailableView {
                    Label("No Directory Tree Loaded", systemImage: "list.bullet.indent")
                } description: {
                    Text("Start a scan to explore directories sorted by physical APFS blocks.")
                } actions: {
                    Button("Start Scan") { state.startScan() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private final class ArenaOutlineItem: NSObject {
    let nodeIndex: UInt32
    init(nodeIndex: UInt32) {
        self.nodeIndex = nodeIndex
    }
}

private final class SiltNSOutlineView: NSOutlineView {
    var onSpacebarPressed: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 { // Spacebar
            onSpacebarPressed?()
            return
        }
        super.keyDown(with: event)
    }
}

private struct ArenaOutlineRepresentable: NSViewRepresentable {
    let arena: ScanArena
    let searchQuery: String
    let onQuarantine: (String, UInt64) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(arena: arena, onQuarantine: onQuarantine)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let outline = SiltNSOutlineView()
        outline.usesAlternatingRowBackgroundColors = true
        outline.rowHeight = 24
        outline.style = .inset
        outline.allowsMultipleSelection = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = String(localized: "Name")
        nameCol.width = 420
        nameCol.minWidth = 220

        let physCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("physical"))
        physCol.title = String(localized: "Physical (APFS)")
        physCol.width = 125
        physCol.minWidth = 95

        let logCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("logical"))
        logCol.title = String(localized: "Logical")
        logCol.width = 115
        logCol.minWidth = 90

        let filesCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("files"))
        filesCol.title = String(localized: "Files")
        filesCol.width = 90
        filesCol.minWidth = 65

        let shareCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("share"))
        shareCol.title = String(localized: "Share of Parent")
        shareCol.width = 95
        shareCol.minWidth = 75

        outline.addTableColumn(nameCol)
        outline.addTableColumn(physCol)
        outline.addTableColumn(logCol)
        outline.addTableColumn(filesCol)
        outline.addTableColumn(shareCol)
        outline.outlineTableColumn = nameCol

        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        context.coordinator.outlineView = outline

        outline.onSpacebarPressed = { [weak coordinator = context.coordinator] in
            coordinator?.toggleQuickLookForSelectedRow()
        }

        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu

        scrollView.documentView = outline
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(arena: arena, searchQuery: searchQuery, onQuarantine: onQuarantine)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        private var arena: ScanArena
        private var lastScannedAt: Date
        private var currentQuery: String = ""
        private var onQuarantine: (String, UInt64) -> Void
        private var itemCache: [UInt32: ArenaOutlineItem] = [:]
        private var sortedChildrenCache: [UInt32: [UInt32]] = [:]
        weak var outlineView: NSOutlineView?

        init(arena: ScanArena, onQuarantine: @escaping (String, UInt64) -> Void) {
            self.arena = arena
            self.lastScannedAt = arena.scannedAt
            self.onQuarantine = onQuarantine
        }

        func update(arena: ScanArena, searchQuery: String, onQuarantine: @escaping (String, UInt64) -> Void) {
            self.onQuarantine = onQuarantine
            let arenaChanged = (arena.scannedAt != lastScannedAt || arena.rootPath != self.arena.rootPath)
            let queryChanged = (searchQuery != currentQuery)

            if arenaChanged || queryChanged {
                self.arena = arena
                self.lastScannedAt = arena.scannedAt
                self.currentQuery = searchQuery
                self.itemCache.removeAll(keepingCapacity: true)
                self.sortedChildrenCache.removeAll(keepingCapacity: true)
                outlineView?.reloadData()
            }
        }

        private func item(for nodeIndex: UInt32) -> ArenaOutlineItem {
            if let existing = itemCache[nodeIndex] {
                return existing
            }
            let created = ArenaOutlineItem(nodeIndex: nodeIndex)
            itemCache[nodeIndex] = created
            return created
        }

        private func childrenIndices(for parentIndex: UInt32) -> [UInt32] {
            if let cached = sortedChildrenCache[parentIndex] {
                return cached
            }
            var kids = arena.childrenSortedByPhysicalSize(of: parentIndex)
            let trimmed = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty && parentIndex == arena.rootIndex {
                kids = kids.filter { idx in
                    arena.name(of: idx).lowercased().contains(trimmed)
                }
            }
            sortedChildrenCache[parentIndex] = kids
            return kids
        }

        // MARK: - NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            let parentIdx: UInt32 = (item as? ArenaOutlineItem)?.nodeIndex ?? arena.rootIndex
            return childrenIndices(for: parentIdx).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            let parentIdx: UInt32 = (item as? ArenaOutlineItem)?.nodeIndex ?? arena.rootIndex
            let kids = childrenIndices(for: parentIdx)
            return self.item(for: kids[index])
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let outlineItem = item as? ArenaOutlineItem else { return false }
            let node = arena.nodes[Int(outlineItem.nodeIndex)]
            return node.isDirectory && node.firstChildIndex != EntryNode.noIndex
        }

        // MARK: - NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let outlineItem = item as? ArenaOutlineItem, let colID = tableColumn?.identifier else {
                return nil
            }
            let nodeIdx = outlineItem.nodeIndex
            let node = arena.nodes[Int(nodeIdx)]

            let cell = outlineView.makeView(withIdentifier: colID, owner: self) as? NSTableCellView
                ?? makeCell(identifier: colID)

            switch colID.rawValue {
            case "name":
                let name = arena.name(of: nodeIdx)
                cell.textField?.stringValue = node.flags.contains(.isProtected) ? "\(name) [Protected]" : name
                cell.textField?.textColor = node.flags.contains(.isProtected) ? .secondaryLabelColor : .labelColor
                let symbol = node.isDirectory
                    ? "folder.fill"
                    : (node.objectType == .symlink ? "link" : "doc")
                cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                cell.imageView?.contentTintColor = node.isDirectory ? .controlAccentColor : .secondaryLabelColor
            case "physical":
                cell.textField?.stringValue = ByteFormatter.format(node.physicalBytes)
                cell.textField?.alignment = .right
                cell.textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            case "logical":
                cell.textField?.stringValue = ByteFormatter.format(node.logicalBytes)
                cell.textField?.alignment = .right
                cell.textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                cell.textField?.textColor = node.isSparse ? .systemOrange : .secondaryLabelColor
            case "files":
                cell.textField?.stringValue = node.isDirectory ? node.subtreeFileCount.formatted() : "1"
                cell.textField?.alignment = .right
                cell.textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                cell.textField?.textColor = .secondaryLabelColor
            case "share":
                let parentIdx = node.parentIndex == EntryNode.noIndex ? arena.rootIndex : node.parentIndex
                let parentTotal = max(arena.nodes[Int(parentIdx)].physicalBytes, 1)
                let pct = Double(node.physicalBytes) / Double(parentTotal) * 100.0
                cell.textField?.stringValue = String(format: "%.1f%%", pct)
                cell.textField?.alignment = .right
                cell.textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                cell.textField?.textColor = .secondaryLabelColor
            default:
                break
            }

            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard let path = selectedNodePath() else { return }
            QuickLookController.shared.updatePreviewIfVisible(for: path)
        }

        func toggleQuickLookForSelectedRow() {
            guard let path = selectedNodePath() else { return }
            QuickLookController.shared.togglePreview(for: path)
        }

        private func selectedNodePath() -> String? {
            guard let outlineView else { return nil }
            let row = outlineView.selectedRow
            guard row >= 0, let item = outlineView.item(atRow: row) as? ArenaOutlineItem else {
                return nil
            }
            return arena.path(of: item.nodeIndex)
        }

        // MARK: - Context Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let outlineView else { return }
            let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
            guard row >= 0, let item = outlineView.item(atRow: row) as? ArenaOutlineItem else {
                return
            }

            let qlItem = NSMenuItem(title: "Quick Look", action: #selector(contextQuickLook(_:)), keyEquivalent: " ")
            qlItem.target = self
            qlItem.representedObject = item
            menu.addItem(qlItem)

            let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(contextReveal(_:)), keyEquivalent: "")
            revealItem.target = self
            revealItem.representedObject = item
            menu.addItem(revealItem)

            let termItem = NSMenuItem(title: "Open in Terminal", action: #selector(contextOpenTerminal(_:)), keyEquivalent: "")
            termItem.target = self
            termItem.representedObject = item
            menu.addItem(termItem)

            let copyItem = NSMenuItem(title: "Copy Path", action: #selector(contextCopyPath(_:)), keyEquivalent: "")
            copyItem.target = self
            copyItem.representedObject = item
            menu.addItem(copyItem)

            menu.addItem(.separator())

            let quarantineItem = NSMenuItem(title: "Quarantine", action: #selector(contextQuarantine(_:)), keyEquivalent: "")
            quarantineItem.target = self
            quarantineItem.representedObject = item
            menu.addItem(quarantineItem)
        }

        @objc private func contextQuickLook(_ sender: NSMenuItem) {
            guard let item = sender.representedObject as? ArenaOutlineItem else { return }
            QuickLookController.shared.togglePreview(for: arena.path(of: item.nodeIndex))
        }

        @objc private func contextReveal(_ sender: NSMenuItem) {
            guard let item = sender.representedObject as? ArenaOutlineItem else { return }
            DesktopActions.revealInFinder(path: arena.path(of: item.nodeIndex))
        }

        @objc private func contextOpenTerminal(_ sender: NSMenuItem) {
            guard let item = sender.representedObject as? ArenaOutlineItem else { return }
            DesktopActions.openInTerminal(path: arena.path(of: item.nodeIndex))
        }

        @objc private func contextCopyPath(_ sender: NSMenuItem) {
            guard let item = sender.representedObject as? ArenaOutlineItem else { return }
            DesktopActions.copyToPasteboard(arena.path(of: item.nodeIndex))
        }

        @objc private func contextQuarantine(_ sender: NSMenuItem) {
            guard let item = sender.representedObject as? ArenaOutlineItem else { return }
            let path = arena.path(of: item.nodeIndex)
            let bytes = arena.nodes[Int(item.nodeIndex)].physicalBytes
            onQuarantine(path, bytes)
        }

        private func makeCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier

            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf

            if identifier.rawValue == "name" {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                iv.symbolConfiguration = .init(pointSize: 13, weight: .regular)
                cell.addSubview(iv)
                cell.imageView = iv

                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            } else {
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }

            return cell
        }
    }
}
