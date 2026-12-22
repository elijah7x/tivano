import AppKit
import os
import SwiftUI

extension NSWindow {
    var isNonActivatingFloatingPanel: Bool {
        (self as? NSPanel)?.styleMask.contains(.nonactivatingPanel) == true
    }
}

/// Builds Tivano's windows the way the app builds its settings window: a plain titled AppKit window
/// with a clear background and a SwiftUI glass pane, so no scene background draws a second corner.
/// Every window is a `DCDisplayCycleGuardedWindow`: SwiftUI under a transparent title bar makes
/// AppKit evaluate the view graph inside its own display cycle, and the guard is what keeps the
/// passes that evaluation asks for from ending the app on macOS 26 and later.
@MainActor
final class WindowManager {
    static let shared: WindowManager = WindowManager()

    let model: AppModel = AppModel()

    private var mainWindow: NSWindow?
    private weak var responderBeforeSettings: NSView?
    private var threadBeforeSettings: UUID?

    private enum Size {
        static let main = NSSize(width: 1320, height: 860)
        static let mainMinimum = NSSize(width: 860, height: 560)
    }

    private static let mainFrameName = "TivanoMainWindow"

    var isMainVisible: Bool { mainWindow?.isVisible == true && mainWindow?.isMiniaturized != true }
    var mainWindowRef: NSWindow? { mainWindow }

    func showMain(activating: Bool = true) {
        let window = mainWindow ?? makeMainWindow()
        mainWindow = window
        present(window, activating: activating)
    }

    func showSettings(page: SettingsPage? = nil) {
        let navigation = SettingsNavigation.shared
        let window = mainWindow ?? makeMainWindow()
        mainWindow = window
        if !navigation.isPresented {
            // The chat stays mounted behind Settings and must not keep keyboard focus.
            let responder = window.firstResponder
            // A shared field editor outlives its control; restore the control instead.
            if let editor = responder as? NSTextView, editor.isFieldEditor {
                responderBeforeSettings = editor.delegate as? NSView
            } else {
                responderBeforeSettings = responder as? NSView
            }
            threadBeforeSettings = model.selectedThreadID
            window.makeFirstResponder(nil)
        }
        model.isCommandPalettePresented = false
        navigation.present(page: page)
        present(window)
    }

    func hideSettings() {
        let navigation = SettingsNavigation.shared
        guard navigation.isPresented else { return }
        navigation.dismiss()
        guard let window = mainWindow else { return }
        window.makeFirstResponder(nil)
        let responder = responderBeforeSettings
        let threadID = threadBeforeSettings
        responderBeforeSettings = nil
        threadBeforeSettings = nil
        // Let the mounted chat become interactive again before restoring AppKit focus.
        DispatchQueue.main.async { [weak self, weak window, weak responder] in
            guard let self, let window, !SettingsNavigation.shared.isPresented,
                  window.firstResponder == nil || window.firstResponder === window else { return }
            guard model.selectedThreadID == threadID,
                  let responder, responder.window === window,
                  !responder.isHiddenOrHasHiddenAncestor, responder.acceptsFirstResponder,
                  window.makeFirstResponder(responder) else {
                window.makeFirstResponder(nil)
                return
            }
        }
    }

    func toggleSettings() {
        if SettingsNavigation.shared.isPresented, mainWindow?.isKeyWindow == true {
            hideSettings()
        } else {
            showSettings()
        }
    }

    private func present(_ window: NSWindow, activating: Bool = true) {
        guard activating else { window.orderFront(nil); return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeMainWindow() -> NSWindow {
        let window = makeWindow(title: AppInfo.name, size: Size.main, resizable: true, windowClass: ThreadWindow.self) { RootView() }
        (window as? ThreadWindow)?.escapeSettings = { [weak self] in
            guard SettingsNavigation.shared.isPresented else { return false }
            self?.hideSettings()
            return true
        }
        window.contentMinSize = Size.mainMinimum
        if !window.setFrameUsingName(Self.mainFrameName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.mainFrameName)
        return window
    }

    /// The main window for the onboarding captures: the same window, at a fixed size, with
    /// no frame autosave, so the run never reads or writes where the real window sits.
    func makeCaptureWindow(size: NSSize) -> NSWindow {
        makeWindow(title: AppInfo.name, size: size, resizable: true) { RootView() }
    }

    /// An interactive preview's capture window stands in for the main window, so Settings opens
    /// in it and a shortcut that asks on a sidebar row asks there, as it does in the app.
    func adoptPreviewWindow(_ window: NSWindow) {
        mainWindow = window
    }

    #if DEBUG
    func makeWeatherPreviewWindow<Overlay: View>(size: NSSize, @ViewBuilder overlay: () -> Overlay) -> NSWindow {
        let window = makeWindow(title: AppInfo.name, size: size, resizable: true) {
            RootView()
                .overlay(alignment: .top) { overlay() }
        }
        mainWindow = window
        return window
    }
    #endif

    private func makeWindow<Content: View>(
        title: String,
        size: NSSize,
        resizable: Bool,
        windowClass: DCDisplayCycleGuardedWindow.Type = DCDisplayCycleGuardedWindow.self,
        @ViewBuilder content: () -> Content
    ) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if resizable { style.insert(.resizable) }
        let frame = NSRect(origin: .zero, size: size)
        let window = windowClass.init(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.animationBehavior = .documentWindow
        window.tabbingMode = .disallowed
        WindowChrome.configure(window)

        let liveResize = WindowLiveResize(window: window)
        let hosting = FrameHostingView(rootView: AnyView(HostedRoot(model: model, liveResize: liveResize, content: content())))
        hosting.frame = frame
        let container = NSView(frame: frame)
        container.addSubview(hosting)
        window.contentView = container
        return window
    }
}

/// Whether the window is being dragged to a new size right now. Views read it from the
/// environment to hold their settle animations and heavier layout work until the drag
/// ends: a spring restarted on every frame of a live resize is what made panels lag
/// behind the window and land somewhere else. Flipped by AppKit's live-resize
/// notifications for this one window, so a resize elsewhere leaves it alone.
@MainActor @Observable
final class WindowLiveResize {
    private(set) var isActive = false
    /// Whether the sidebar's edge or the terminal's divider is being dragged: the pane
    /// changes width or height every frame the way a live resize does, so the timeline
    /// steps its row width and holds its animations exactly as it does for one. Written
    /// by the visible chat view, whose ownership follows ThreadColumns' selection.
    private(set) var isPaneResizing = false
    @ObservationIgnored private weak var parent: WindowLiveResize?
    @ObservationIgnored private weak var activeColumnProxy: WindowLiveResize?
    @ObservationIgnored private var paneOwner: UUID?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The window or a pane is being dragged to a new size right now.
    var isReshaping: Bool { isActive || isPaneResizing }

    func setPaneOwner(_ id: UUID?, resizing: Bool = false) {
        if let parent {
            parent.setPaneOwner(id, resizing: resizing)
            return
        }
        paneOwner = id
        let active = id != nil && resizing
        if isPaneResizing != active {
            isPaneResizing = active
            activeColumnProxy?.syncMirroredState(isActive: isActive, isPaneResizing: isPaneResizing)
        }
    }

    func updatePaneResizing(_ active: Bool, owner: UUID) {
        if let parent {
            parent.updatePaneResizing(active, owner: owner)
            return
        }
        guard paneOwner == owner else { return }
        if isPaneResizing != active {
            isPaneResizing = active
            activeColumnProxy?.syncMirroredState(isActive: isActive, isPaneResizing: isPaneResizing)
        }
    }

    func releasePane(_ id: UUID) {
        if let parent {
            parent.releasePane(id)
            return
        }
        guard paneOwner == id else { return }
        setPaneOwner(nil)
    }

    func setActiveColumnProxy(_ proxy: WindowLiveResize?) {
        if let parent {
            parent.setActiveColumnProxy(proxy)
            return
        }
        if activeColumnProxy !== proxy {
            activeColumnProxy?.syncMirroredState(isActive: false, isPaneResizing: false)
            activeColumnProxy = proxy
        }
        proxy?.syncMirroredState(isActive: isActive, isPaneResizing: isPaneResizing)
    }

    private func syncMirroredState(isActive: Bool, isPaneResizing: Bool) {
        if self.isActive != isActive { self.isActive = isActive }
        if self.isPaneResizing != isPaneResizing { self.isPaneResizing = isPaneResizing }
    }

    init(forwardingTo parent: WindowLiveResize) {
        self.parent = parent
    }

    init(window: NSWindow? = nil) {
        guard let window else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.isActive {
                        self.isActive = true
                        self.activeColumnProxy?.syncMirroredState(isActive: self.isActive, isPaneResizing: self.isPaneResizing)
                    }
                }
            },
            center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isActive {
                        self.isActive = false
                        self.activeColumnProxy?.syncMirroredState(isActive: self.isActive, isPaneResizing: self.isPaneResizing)
                    }
                }
            },
        ]
    }

    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Shared environment for every hosted window, plus the app-wide appearance choice.
private struct HostedRoot<Content: View>: View {
    let model: AppModel
    let liveResize: WindowLiveResize
    let content: Content

    var body: some View {
        let scheme = model.settings.effectiveColorScheme
        content
            .modifier(HostedEnvironment(model: model, liveResize: liveResize))
            .preferredColorScheme(scheme)
            .onChange(of: scheme, initial: true) { _, scheme in
                NSApp.appearance = switch scheme {
                case nil: nil
                case .light: NSAppearance(named: .aqua)
                case .dark: NSAppearance(named: .darkAqua)
                @unknown default: nil
                }
            }
    }
}

/// The environment every hosted view tree starts from: a window's root, and a chat column
/// hosted on its own inside the main window (see `ThreadColumns`).
struct HostedEnvironment: ViewModifier {
    let model: AppModel
    let liveResize: WindowLiveResize
    @State private var popoverHost: PopoverHostEnvironment?

    init(model: AppModel, liveResize: WindowLiveResize) {
        self.model = model
        self.liveResize = liveResize
        _popoverHost = State(initialValue: PopoverHostEnvironment {
            AnyView($0.modifier(HostedEnvironment(model: model, liveResize: liveResize)))
        })
    }

    func body(content: Content) -> some View {
        content
            .environment(model)
            .environment(liveResize)
            .font(.ui(.body))
            .buttonBorderShape(.capsule)
            .modifier(ThemeTint(theme: model.settings.theme))
            .environment(\.solidSurfaces, model.settings.solidSurfaces)
            .environment(\.popoverHostEnvironment, popoverHost)
    }
}

/// Tints prominent glass buttons, toggles and progress views with the
/// theme's accent. System Accent keeps the system control accent.
private struct ThemeTint: ViewModifier {
    let theme: AppTheme

    func body(content: Content) -> some View {
        // One branch, never two: an `if` here made the whole window's content a different
        // view once a theme with an accent replaced one without, so every page was built
        // afresh and Settings jumped back to its top on a theme change. A nil tint keeps
        // the system accent.
        content.tint(theme.spec.accent)
    }
}

/// Lets the frame it is given define the hosting view's size instead of the content
/// hugging it: a window's content view, or a chat column filling the detail pane.
final class FrameHostingView: NSHostingView<AnyView> {
    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = [.width, .height]
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Every window here holds focusable text (the composer, a search field), so the
    /// answer is always yes. SwiftUI's own answer searches the whole view tree for a
    /// navigable item, and AppKit asks on every display cycle while content scrolls
    /// under the title bar to work out the window's drag region.
    var acceptsInteraction = true

    override var acceptsFirstResponder: Bool { acceptsInteraction }

    override var canBecomeKeyView: Bool { false }

    /// A chat column in the main window's pane (see `ThreadColumns`), rather than a window's root.
    var isChatColumn = false

    /// How many chat columns are inside their own `layout()` right now.
    private(set) static var columnLayoutDepth = 0
    /// Counts the outermost chat column passes, so the sentinel records one nesting once.
    private(set) static var columnPass = 0

    #if DEBUG
    static private(set) var debugNestedOrReentrantLayoutCount = 0

    static func resetDebugLayoutReentryCount() {
        debugNestedOrReentrantLayoutCount = 0
    }

    private static let debugReentryLog = os.Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Tivano",
        category: "layout-reentry"
    )
    private var selfLayoutDepth = 0
    #endif

    override func layout() {
        #if DEBUG
        if selfLayoutDepth > 0 {
            Self.debugNestedOrReentrantLayoutCount += 1
            if Self.debugNestedOrReentrantLayoutCount <= 5 {
                let count = Self.debugNestedOrReentrantLayoutCount
                let depth = selfLayoutDepth
                Self.debugReentryLog.error(
                    "Reentrant FrameHostingView.layout() (#\(count, privacy: .public)): selfLayoutDepth=\(depth, privacy: .public)"
                )
            }
        }
        selfLayoutDepth += 1
        defer { selfLayoutDepth -= 1 }
        #endif
        let isColumn = isChatColumn
        if isColumn {
            if Self.columnLayoutDepth == 0 { Self.columnPass &+= 1 }
            Self.columnLayoutDepth += 1
        }
        defer { if isColumn { Self.columnLayoutDepth -= 1 } }
        super.layout()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        acceptsInteraction ? super.hitTest(point) : nil
    }

    /// A hidden chat column keeps its buttons' shortcuts to itself: AppKit offers a chord to
    /// hidden views too, and a Return meant for the shown column's card must not land on
    /// one behind it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        acceptsInteraction && !isHiddenOrHasHiddenAncestor && super.performKeyEquivalent(with: event)
    }
}

/// Records the window sizing the chat pane while a chat column is laying out: the step that
/// used to reach the column re-entrantly, so SwiftUI skipped the column's pass and replies
/// went blank (see docs/performance/text-display-structure.md). `ThreadColumns` answers its
/// own size now, which keeps the step out of the columns, but whatever forced the window's
/// pass is still worth knowing. Release builds keep it on: the check is a counter, and only
/// an occurrence costs a stack walk. Each line carries image offsets only, never content, so
/// `atos` against the same build names the call that forced the pass;
/// `log show --predicate 'category == "host-nesting"'` lists them.
@MainActor
enum HostNestingSentinel {
    private static let log = os.Logger(subsystem: Bundle.main.bundleIdentifier ?? "Tivano", category: "host-nesting")
    /// Occurrences this process; the first few carry their call stack, later ones a count.
    private static var occurrences = 0
    /// The column pass recorded last: SwiftUI sizes the pane more than once in one pass.
    private static var recordedPass = -1
    private static let stackLimit = 3
    /// Occurrences past this one go unrecorded.
    private static let occurrenceLimit = 40
    private static let framesPerLine = 24

    static func notePaneSizedInsideColumn() {
        let pass = FrameHostingView.columnPass
        guard pass != recordedPass else { return }
        recordedPass = pass
        occurrences += 1
        let number = occurrences
        guard number <= occurrenceLimit else { return }
        guard number <= stackLimit else {
            log.fault("chat pane sized inside a chat column's layout #\(number, privacy: .public)")
            return
        }
        let frames = Thread.callStackReturnAddresses.map { describe($0.uintValue) }
        let parts = stride(from: 0, to: frames.count, by: framesPerLine).map {
            frames[$0..<min($0 + framesPerLine, frames.count)].joined(separator: " ")
        }
        for (index, part) in parts.enumerated() {
            log.fault("chat pane sized inside a chat column's layout #\(number, privacy: .public) stack \(index + 1, privacy: .public)/\(parts.count, privacy: .public): \(part, privacy: .public)")
        }
    }

    /// `Image+0xoffset`, the offset from the image's load address, as `atos -l` takes it.
    private static func describe(_ address: UInt) -> String {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: address),
              dladdr(pointer, &info) != 0,
              let base = info.dli_fbase,
              let path = info.dli_fname else {
            return "0x" + String(address, radix: 16)
        }
        let image = (String(cString: path) as NSString).lastPathComponent
        return image + "+0x" + String(address - UInt(bitPattern: base), radix: 16)
    }
}
