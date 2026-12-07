import AppKit
import Foundation
@preconcurrency import Quartz

/// Manages macOS `QLPreviewPanel` for Spacebar and context-menu Quick Look previews
/// from both the Metal Treemap Canvas and virtualized `NSOutlineView`.
@MainActor
public final class QuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let shared = QuickLookController()

    private var previewURL: URL?

    private override init() {
        super.init()
    }

    public func togglePreview(for path: String) {
        let url = URL(fileURLWithPath: path)
        guard let panel = QLPreviewPanel.shared() else { return }

        if panel.isVisible && previewURL == url {
            panel.orderOut(nil)
            return
        }

        previewURL = url
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    public func updatePreviewIfVisible(for path: String) {
        guard let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        previewURL = URL(fileURLWithPath: path)
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    public nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            previewURL != nil ? 1 : 0
        }
    }

    public nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            previewURL as NSURL?
        }
    }
}

/// Shared native macOS Finder, Terminal, and System Settings actions.
@MainActor
public enum DesktopActions {
    public static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public static func openInTerminal(path: String) {
        var isDir: ObjCBool = false
        let targetDir: URL
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            targetDir = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            targetDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        }

        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([targetDir], withApplicationAt: terminalURL, configuration: config)
        } else {
            NSWorkspace.shared.open(targetDir)
        }
    }

    public static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    public static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
