import AppKit
import SwiftUI

/// The popover a link in the chat opens on a right-click, in place of the system's text menu:
/// the house rows, under the link. A merge or pull request link gets "Merge" first, wearing
/// the forge's favicon; every link gets Open Link and Copy link. One popover serves every
/// link paragraph; opening it on another link moves it there.
@MainActor
final class LinkPopover: NSObject, NSPopoverDelegate {
    static let shared = LinkPopover()

    private let popover = NSPopover()
    private var escapeMonitor: Any?

    /// One box for the popover's life, so the rows in it never see a new one.
    private lazy var closeBox = PopoverCloseBox { [weak self] in self?.close() }

    private static let menuWidth: CGFloat = 220
    private static let missingWidth: CGFloat = 260

    private override init() {
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    /// Opens under `rect` (in `view`'s coordinates), the link's own bounds, so the arrow
    /// points at the words that were clicked.
    func show(url: URL, linkBase: String? = nil, relativeTo rect: NSRect, of view: NSView) {
        let target = MarkdownLinkTarget.resolve(url, base: linkBase)
        switch target {
        case .file(let fileURL):
            present(
                LinkPopoverContent(mode: .file(fileURL), width: Self.menuWidth),
                width: Self.menuWidth,
                fallbackHeight: 110,
                relativeTo: rect,
                of: view
            )
        case .web(let webURL):
            present(
                LinkPopoverContent(mode: .web(webURL, linkBase: linkBase), width: Self.menuWidth),
                width: Self.menuWidth,
                fallbackHeight: 82,
                relativeTo: rect,
                of: view
            )
        case .missing(let path):
            showMissing(path: path, relativeTo: rect, of: view)
        }
    }

    /// Shows a missing-file notice anchored to `rect` in `view`, with Copy Path and
    /// an optional Open Parent Folder action when the parent directory exists.
    func showMissing(path: String, relativeTo rect: NSRect, of view: NSView) {
        present(
            LinkPopoverContent(mode: .missing(path), width: Self.missingWidth),
            width: Self.missingWidth,
            fallbackHeight: 132,
            relativeTo: rect,
            of: view
        )
    }

    private func present<Content: View>(
        _ content: Content,
        width: CGFloat,
        fallbackHeight: CGFloat,
        relativeTo rect: NSRect,
        of view: NSView
    ) {
        guard view.window != nil else { return }
        if popover.isShown { popover.close() }
        let rooted = content.environment(\.closePopoverBox, closeBox)
        let probe = NSHostingView(rootView: rooted)
        probe.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        let measuredHeight = ceil(probe.fittingSize.height)
        let height = measuredHeight > 0 ? measuredHeight : fallbackHeight
        popover.setFixedContent(rooted, size: NSSize(width: width, height: height))
        // `.minY` is below the words in the flipped text view.
        popover.show(relativeTo: rect, of: view, preferredEdge: .minY)
        startEscapeMonitor()
    }

    func close() {
        stopEscapeMonitor()
        if popover.isShown { popover.performClose(nil) }
    }

    func popoverDidClose(_ notification: Notification) {
        stopEscapeMonitor()
    }

    /// Escape closes it like a menu; the rows take no focus, so the popover never sees the key itself.
    private func startEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.close()
            return nil
        }
    }

    private func stopEscapeMonitor() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }
}

private struct LinkPopoverContent: View {
    enum Mode {
        case file(URL)
        case web(URL, linkBase: String?)
        case missing(String)
    }

    let mode: Mode
    let width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch mode {
            case .file(let fileURL):
                PopoverItem("Open", symbol: "arrow.up.forward.app") {
                    NSWorkspace.shared.open(fileURL)
                }
                PopoverItem("Show in Finder", symbol: "folder") {
                    Workspace.revealInFinder(fileURL.path)
                }
                PopoverItem("Copy Path", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fileURL.path, forType: .string)
                }
            case .web(let url, let linkBase):
                PopoverItem("Open Link", symbol: "safari") {
                    MarkdownLinkOpener.open(url, base: linkBase)
                }
                PopoverItem("Copy link", symbol: "link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            case .missing(let missingPath):
                missingSection(missingPath)
            }
        }
        .padding(6)
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder
    private func missingSection(_ missingPath: String) -> some View {
        let displayPath = missingPath.hasPrefix("/")
            ? (missingPath as NSString).abbreviatingWithTildeInPath
            : missingPath
        let parentDir = Self.existingParentDirectory(for: missingPath)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle")
                    .font(.ui(.subheadline, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                Text(verbatim: Chrome.localized("File not found"))
                    .font(.ui(.subheadline, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
            }
            if !displayPath.isEmpty {
                Text(verbatim: displayPath)
                    .font(.ui(.caption).monospaced())
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)

        PopoverDivider()

        PopoverItem("Copy Path", symbol: "doc.on.doc", isEnabled: !missingPath.isEmpty) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(missingPath, forType: .string)
        }
        if let parentDir {
            PopoverItem("Open Parent Folder", symbol: "folder") {
                NSWorkspace.shared.open(URL(fileURLWithPath: parentDir))
            }
        }
    }

    private static func existingParentDirectory(for missingPath: String) -> String? {
        guard !missingPath.isEmpty else { return nil }
        let parentDir = (missingPath as NSString).deletingLastPathComponent
        guard !parentDir.isEmpty, parentDir != missingPath else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parentDir, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return parentDir
    }
}
