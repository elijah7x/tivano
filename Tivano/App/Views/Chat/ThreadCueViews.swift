import AppKit
import SwiftUI

/// Unified content card shared by the sidebar hover peek panel and the chat header popover.
struct ThreadCueCardView: View {
    let title: String?
    let presentation: ThreadCuePresentation
    let interactive: Bool
    var onRefresh: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.ui(.callout, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if let cue = presentation.cue {
                Grid(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline), horizontalSpacing: 10, verticalSpacing: 7) {
                    GridRow(alignment: .firstTextBaseline) {
                        Text("Goal")
                            .font(.ui(.subheadline, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .fixedSize()
                        Text(verbatim: cue.goal)
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GridRow(alignment: .firstTextBaseline) {
                        Text("Stage")
                            .font(.ui(.subheadline, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .fixedSize()
                        Text(verbatim: cue.stage)
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.primaryText.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if interactive {
                Text("No cue generated for this thread yet.")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let liveStatus = presentation.liveStatus {
                HStack(spacing: 6) {
                    if presentation.isActivelyWorking {
                        MiniSpinner()
                    }
                    Text(verbatim: liveStatus)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Chrome.overlay(0.045))
                )
            }

            if let refreshNote = presentation.refreshNote, interactive {
                Text(verbatim: refreshNote)
                    .font(.ui(.footnote))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if presentation.cue != nil || interactive {
                HStack(alignment: .center, spacing: 8) {
                    if let cue = presentation.cue {
                        Text(verbatim: turnAnchorText(for: cue))
                            .font(.ui(.footnote))
                            .foregroundStyle(Chrome.secondaryText.opacity(0.82))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if interactive {
                        if presentation.isRefreshing {
                            Button {} label: {
                                HStack(spacing: 6) {
                                    MiniSpinner()
                                    Text("Updating…")
                                }
                            }
                            .chromePillButton(.compact)
                            .disabled(true)
                        } else {
                            Button {
                                onRefresh?()
                            } label: {
                                Label {
                                    Text(verbatim: Chrome.localized(presentation.cue == nil ? "Generate cue" : "Refresh cue"))
                                } icon: {
                                    Image(systemName: presentation.cue == nil ? "sparkles" : "arrow.clockwise")
                                }
                            }
                            .chromePillButton(.compact)
                            .disabled(onRefresh == nil)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 336, alignment: .leading)
    }

    private func turnAnchorText(for cue: ThreadCue) -> String {
        if presentation.staleTurnCount <= 0 {
            return String(format: Chrome.localized("Based on turn %lld"), Int64(cue.turnCount))
        }
        if presentation.staleTurnCount == 1 {
            return String(format: Chrome.localized("Turn %lld · 1 turn behind"), Int64(cue.turnCount))
        }
        return String(
            format: Chrome.localized("Turn %1$lld · %2$lld turns behind"),
            Int64(cue.turnCount),
            Int64(presentation.staleTurnCount)
        )
    }
}

// MARK: - Sidebar hover peek panel

/// Non-activating, click-through floating panel used for sidebar hover previews so showing a cue
/// never steals focus, interrupts IME input, or swallows the first click on a sidebar row.
private final class PeekPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private enum PeekBackdropMode: Equatable {
    case liquidGlass(isDark: Bool)
    case texture(isDark: Bool)
    case solidCreation(isDark: Bool)
    case reduceTransparency(isDark: Bool, cornerRadius: CGFloat)

    var cornerRadius: CGFloat {
        switch self {
        case .liquidGlass:
            20
        case .texture, .solidCreation:
            Chrome.cardCornerRadius
        case .reduceTransparency(_, let radius):
            radius
        }
    }

    var shadowInset: CGFloat {
        switch self {
        case .texture:
            0
        case .liquidGlass, .solidCreation, .reduceTransparency:
            24
        }
    }
}

private struct PeekCardSurface: View {
    let title: String
    let presentation: ThreadCuePresentation
    let mode: PeekBackdropMode
    @Environment(\.solidSurfaces) private var solid

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: mode.cornerRadius, style: .continuous)
        let card = ThreadCueCardView(
            title: title,
            presentation: presentation,
            interactive: false,
            onRefresh: nil
        )
        switch mode {
        case .liquidGlass(let isDark):
            card
                .background {
                    if !isDark {
                        Color.white.opacity(0.46)
                    }
                }
        case .texture(let isDark):
            card
                .background {
                    if !isDark {
                        Color.white.opacity(0.28)
                    }
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Chrome.floatingGlassRim(isDark: isDark), lineWidth: 1)
                }
        case .solidCreation:
            card
                .background(shape.fill(solid?.elevated ?? Color(nsColor: .controlBackgroundColor)))
                .clipShape(shape)
                .overlay {
                    if let solid {
                        shape.strokeBorder(solid.hairline, lineWidth: 1)
                    }
                }
        case .reduceTransparency(let isDark, _):
            card
                .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Chrome.floatingGlassRim(isDark: isDark), lineWidth: 1)
                }
        }
    }
}

private struct LivePeekCardRoot: View {
    let model: AppModel
    let threadID: UUID
    let fallbackTitle: String
    let backdropMode: PeekBackdropMode
    let onHeightChange: @MainActor (CGSize) -> Void

    var body: some View {
        let presentation = model.cuePresentation(for: threadID)
        let title = model.thread(threadID)?.displayTitle ?? fallbackTitle
        PeekCardSurface(title: title, presentation: presentation, mode: backdropMode)
            .presentedChrome()
            .environment(model)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                onHeightChange(size)
            }
    }
}

@MainActor
final class SidebarCuePeekController {
    static let shared = SidebarCuePeekController()

    private var panel: PeekPanel?
    private var hostingController: NSHostingController<AnyView>?
    private var activeBackdropMode: PeekBackdropMode?
    private var detachActiveGlassContent: (() -> Void)?
    private var activeCardSize: NSSize?
    private var cachedTextureMaskImage: NSImage?
    private var activeThreadID: UUID?
    private var pendingThreadID: UUID?
    private var activeScreenRect: NSRect?
    private weak var activeAnchorWindow: NSWindow?
    private(set) var interruptionToken: UInt64 = 0
    private var eventMonitor: Any?
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceNotificationObservers: [NSObjectProtocol] = []

    private init() {}

    func beginPendingHover(for threadID: UUID) -> UInt64 {
        pendingThreadID = threadID
        installGuards()
        return interruptionToken
    }

    func cancelPendingHover(for threadID: UUID) {
        if pendingThreadID == threadID {
            pendingThreadID = nil
        }
        if activeThreadID == nil && pendingThreadID == nil {
            removeGuards()
        }
    }

    func interruptAndHide() {
        interruptionToken &+= 1
        pendingThreadID = nil
        hide()
    }

    func show(
        threadID: UUID,
        title: String,
        presentation: ThreadCuePresentation,
        model: AppModel,
        anchorView: NSView,
        colorScheme: ColorScheme
    ) {
        guard presentation.hasSidebarPreview,
              NSApp.isActive,
              !anchorView.isHiddenOrHasHiddenAncestor,
              !anchorView.visibleRect.isEmpty,
              let anchorWindow = anchorView.window,
              anchorWindow.isVisible,
              anchorWindow.attachedSheet == nil else {
            cancelPendingHover(for: threadID)
            hide(for: threadID)
            return
        }

        let (panel, host) = ensurePanel()
        let isFixedLightSolid = ThemeManager.spec.solid != nil && ThemeManager.spec.scheme == .light
        if isFixedLightSolid {
            panel.appearance = NSAppearance(named: .aqua)
        } else {
            panel.appearance = anchorWindow.effectiveAppearance
        }

        let effectiveColorScheme: ColorScheme = isFixedLightSolid ? .light : colorScheme
        let mode = resolveBackdropMode(isDark: effectiveColorScheme == .dark)
        applyBackdrop(mode: mode, to: panel, host: host)

        let root = AnyView(
            LivePeekCardRoot(
                model: model,
                threadID: threadID,
                fallbackTitle: title,
                backdropMode: mode,
                onHeightChange: { [weak self] size in
                    self?.resizeActivePanelIfNeeded(for: threadID, measured: size)
                }
            )
            .environment(\.colorScheme, effectiveColorScheme)
        )
        host.rootView = root

        let measured = host.sizeThatFits(in: CGSize(width: 336, height: 1_200))
        let fallback = host.view.fittingSize
        let rawWidth = measured.width > 0 ? measured.width : fallback.width
        let rawHeight = measured.height > 0 ? measured.height : fallback.height
        let cardSize = NSSize(
            width: max(336, rawWidth.rounded(.up)),
            height: max(44, rawHeight.rounded(.up))
        )

        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let screenRect = anchorWindow.convertToScreen(rectInWindow)
        activeScreenRect = screenRect
        activeAnchorWindow = anchorWindow
        pendingThreadID = nil
        activeThreadID = threadID
        activeCardSize = cardSize

        positionPanel(panel, size: cardSize, shadowInset: mode.shadowInset, relativeTo: screenRect, in: anchorWindow)
        installGuards()
        panel.orderFront(nil)
        if panel.hasShadow {
            panel.invalidateShadow()
        }
    }

    private func resolveBackdropMode(isDark: Bool) -> PeekBackdropMode {
        if ThemeManager.spec.solid != nil {
            return .solidCreation(isDark: isDark)
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let radius: CGFloat = (ThemeManager.style == .liquidGlass && ThemeStyle.supportsLiquidGlass)
                ? 20
                : Chrome.cardCornerRadius
            return .reduceTransparency(isDark: isDark, cornerRadius: radius)
        }
        if ThemeManager.style == .liquidGlass {
            if #available(macOS 26.0, *) {
                return .liquidGlass(isDark: isDark)
            }
        }
        return .texture(isDark: isDark)
    }

    private func applyBackdrop(mode: PeekBackdropMode, to panel: PeekPanel, host: NSHostingController<AnyView>) {
        guard activeBackdropMode != mode else { return }
        activeBackdropMode = mode

        detachActiveGlassContent?()
        detachActiveGlassContent = nil
        host.view.removeFromSuperview()
        host.view.translatesAutoresizingMaskIntoConstraints = true
        host.view.autoresizingMask = [.width, .height]

        switch mode {
        case .liquidGlass:
            if #available(macOS 26.0, *) {
                let wrapper = makeTransparentWrapper(frame: NSRect(origin: .zero, size: panel.frame.size))
                let shadowHost = makeShadowHost(for: mode, in: wrapper)

                let glass = NSGlassEffectView(frame: .zero)
                glass.translatesAutoresizingMaskIntoConstraints = false
                glass.style = .regular
                glass.cornerRadius = mode.cornerRadius
                glass.tintColor = nil
                host.view.frame = glass.bounds
                glass.contentView = host.view
                detachActiveGlassContent = { [weak glass] in
                    glass?.contentView = nil
                }
                shadowHost.addSubview(glass)
                NSLayoutConstraint.activate([
                    glass.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
                    glass.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
                    glass.topAnchor.constraint(equalTo: shadowHost.topAnchor),
                    glass.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),
                ])

                panel.hasShadow = false
                panel.contentView = wrapper
            } else {
                installTextureBackdrop(on: panel, host: host)
            }

        case .texture:
            installTextureBackdrop(on: panel, host: host)

        case .solidCreation, .reduceTransparency:
            let wrapper = makeTransparentWrapper(frame: NSRect(origin: .zero, size: panel.frame.size))
            let shadowHost = makeShadowHost(for: mode, in: wrapper)

            host.view.translatesAutoresizingMaskIntoConstraints = false
            shadowHost.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: shadowHost.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),
            ])

            panel.hasShadow = false
            panel.contentView = wrapper
        }
    }

    private func installTextureBackdrop(on panel: PeekPanel, host: NSHostingController<AnyView>) {
        let vfx = NSVisualEffectView(frame: NSRect(origin: .zero, size: panel.frame.size))
        vfx.autoresizingMask = [.width, .height]
        vfx.material = .popover
        vfx.blendingMode = .behindWindow
        vfx.state = .active
        vfx.isEmphasized = false
        vfx.maskImage = textureMaskImage()
        host.view.frame = vfx.bounds
        vfx.addSubview(host.view)
        panel.hasShadow = true
        panel.contentView = vfx
    }

    private func makeTransparentWrapper(frame: NSRect) -> NSView {
        let wrapper = NSView(frame: frame)
        wrapper.wantsLayer = true
        wrapper.layer?.backgroundColor = NSColor.clear.cgColor
        return wrapper
    }

    private func makeShadowHost(for mode: PeekBackdropMode, in wrapper: NSView) -> NSView {
        let shadowHost = NSView(frame: .zero)
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        shadowHost.wantsLayer = true
        shadowHost.shadow = makeShadow(for: mode)
        wrapper.addSubview(shadowHost)

        let inset = mode.shadowInset
        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: inset),
            shadowHost.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -inset),
            shadowHost.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: inset),
            shadowHost.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -inset),
        ])
        return shadowHost
    }

    private func makeShadow(for mode: PeekBackdropMode) -> NSShadow {
        let shadow = NSShadow()
        switch mode {
        case .liquidGlass(let isDark):
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.50 : 0.14)
            shadow.shadowBlurRadius = 16
            shadow.shadowOffset = NSSize(width: 0, height: -4)
        case .solidCreation:
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
            shadow.shadowBlurRadius = 14
            shadow.shadowOffset = NSSize(width: 0, height: -4)
        case .reduceTransparency(let isDark, _):
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.14)
            shadow.shadowBlurRadius = 16
            shadow.shadowOffset = NSSize(width: 0, height: -4)
        case .texture:
            break
        }
        return shadow
    }

    private func textureMaskImage() -> NSImage {
        if let cachedTextureMaskImage {
            return cachedTextureMaskImage
        }
        let radius = Chrome.cardCornerRadius
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        cachedTextureMaskImage = image
        return image
    }

    private func resizeActivePanelIfNeeded(for threadID: UUID, measured: CGSize) {
        guard activeThreadID == threadID,
              let panel, panel.isVisible,
              let screenRect = activeScreenRect,
              measured.width > 0, measured.height > 0 else { return }
        let target = NSSize(
            width: max(336, measured.width.rounded(.up)),
            height: max(44, measured.height.rounded(.up))
        )
        if let current = activeCardSize,
           abs(target.width - current.width) <= 0.5 && abs(target.height - current.height) <= 0.5 {
            return
        }
        activeCardSize = target
        let shadowInset = activeBackdropMode?.shadowInset ?? 0
        positionPanel(panel, size: target, shadowInset: shadowInset, relativeTo: screenRect, in: activeAnchorWindow)
        if panel.hasShadow {
            panel.invalidateShadow()
        }
    }

    private func positionPanel(
        _ panel: PeekPanel,
        size cardSize: NSSize,
        shadowInset: CGFloat,
        relativeTo screenRect: NSRect,
        in anchorWindow: NSWindow?
    ) {
        let screen = anchorWindow?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: screenRect.midX, y: screenRect.midY)) })
            ?? NSScreen.main
        let visibleBounds = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: 8, dy: 8)

        let gap: CGFloat = 8
        var originX = screenRect.maxX + gap
        if originX + cardSize.width > visibleBounds.maxX {
            let leftCandidate = screenRect.minX - cardSize.width - gap
            if leftCandidate >= visibleBounds.minX {
                originX = leftCandidate
            } else {
                originX = max(visibleBounds.minX, visibleBounds.maxX - cardSize.width)
            }
        }
        originX = min(max(originX, visibleBounds.minX), max(visibleBounds.minX, visibleBounds.maxX - cardSize.width))

        // Screen Y grows upward; align the panel's top edge with the hovered row's top edge.
        var originY = screenRect.maxY - cardSize.height
        originY = min(max(originY, visibleBounds.minY), max(visibleBounds.minY, visibleBounds.maxY - cardSize.height))

        let cardRect = NSRect(origin: NSPoint(x: originX.rounded(), y: originY.rounded()), size: cardSize)
        panel.setFrame(
            cardRect.insetBy(dx: -shadowInset, dy: -shadowInset),
            display: true
        )
    }

    func hide(for threadID: UUID? = nil) {
        if let threadID {
            if pendingThreadID == threadID {
                pendingThreadID = nil
            }
            if activeThreadID != threadID {
                if activeThreadID == nil && pendingThreadID == nil {
                    removeGuards()
                }
                return
            }
        } else {
            pendingThreadID = nil
        }
        activeThreadID = nil
        activeCardSize = nil
        activeScreenRect = nil
        activeAnchorWindow = nil
        if pendingThreadID == nil {
            removeGuards()
        }
        panel?.orderOut(nil)
        hostingController?.rootView = AnyView(EmptyView())
    }

    private func ensurePanel() -> (panel: PeekPanel, host: NSHostingController<AnyView>) {
        if let panel, let hostingController {
            return (panel, hostingController)
        }
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor
        host.view.translatesAutoresizingMaskIntoConstraints = true
        host.view.autoresizingMask = [.width, .height]

        let panel = PeekPanel(
            contentRect: NSRect(x: 0, y: 0, width: 336, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false

        self.panel = panel
        self.hostingController = host
        return (panel, host)
    }

    private func installGuards() {
        if eventMonitor == nil {
            let mask: NSEvent.EventTypeMask = [
                .leftMouseDown, .rightMouseDown, .otherMouseDown,
                .scrollWheel, .keyDown, .gesture,
            ]
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.interruptAndHide()
                }
                return event
            }
        }
        if notificationObservers.isEmpty {
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                NSApplication.didResignActiveNotification,
                NSWindow.willCloseNotification,
                NSWindow.didResignKeyNotification,
                NSMenu.didBeginTrackingNotification,
                ThemeManager.didChange,
            ]
            notificationObservers = names.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.interruptAndHide()
                    }
                }
            }
        }
        if workspaceNotificationObservers.isEmpty {
            let workspaceCenter = NSWorkspace.shared.notificationCenter
            workspaceNotificationObservers = [
                workspaceCenter.addObserver(
                    forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.interruptAndHide()
                    }
                }
            ]
        }
    }

    private func removeGuards() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
        for observer in workspaceNotificationObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceNotificationObservers.removeAll()
    }
}

private final class PeekAnchorBox {
    weak var view: NSView?
}

/// Zero-subview, hit-test-transparent anchor mounted only while a sidebar row is hovered.
private final class PeekAnchorNSView: NSView {
    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PeekAnchorRepresentable: NSViewRepresentable {
    let box: PeekAnchorBox

    func makeNSView(context: Context) -> PeekAnchorNSView {
        let view = PeekAnchorNSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: PeekAnchorNSView, context: Context) {
        box.view = nsView
    }
}

extension View {
    func sidebarCuePeek(
        threadID: UUID,
        title: String,
        isHelper: Bool,
        inPopover: Bool,
        isEnabled: Bool,
        isHovering: Bool,
        isDragged: Bool,
        isMenuPresented: Bool
    ) -> some View {
        modifier(SidebarCuePeekModifier(
            threadID: threadID,
            title: title,
            isHelper: isHelper,
            inPopover: inPopover,
            isEnabled: isEnabled,
            isHovering: isHovering,
            isDragged: isDragged,
            isMenuPresented: isMenuPresented
        ))
    }
}

private struct SidebarCuePeekModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    let threadID: UUID
    let title: String
    let isHelper: Bool
    let inPopover: Bool
    let isEnabled: Bool
    let isHovering: Bool
    let isDragged: Bool
    let isMenuPresented: Bool

    @State private var anchorBox = PeekAnchorBox()
    @State private var peekTask: Task<Void, Never>?

    private var isSidebarReady: Bool {
        inPopover || (model.sidebar.isVisible && !model.sidebar.isSliding)
    }

    private var isEligible: Bool {
        isEnabled && model.settings.isThreadCuesEnabled && isSidebarReady && !isHelper && !isDragged && !isMenuPresented
    }

    private var shouldPeek: Bool {
        isHovering && isEligible
    }

    func body(content: Content) -> some View {
        content
            .background {
                if shouldPeek {
                    PeekAnchorRepresentable(box: anchorBox)
                        .allowsHitTesting(false)
                        .focusable(false)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: shouldPeek) { _, active in
                handlePeekStateChange(active)
            }
            .onChange(of: threadID) { oldID, _ in
                cancelAndHide(for: oldID)
                if shouldPeek {
                    handlePeekStateChange(true)
                }
            }
            .onDisappear {
                cancelAndHide(for: threadID)
            }
    }

    private func handlePeekStateChange(_ active: Bool) {
        peekTask?.cancel()
        peekTask = nil

        guard active else {
            SidebarCuePeekController.shared.cancelPendingHover(for: threadID)
            SidebarCuePeekController.shared.hide(for: threadID)
            return
        }

        let targetID = threadID
        let targetTitle = title
        let token = SidebarCuePeekController.shared.beginPendingHover(for: targetID)

        peekTask = Task { @MainActor in
            async let warmed: Void = model.warmThreadCue(targetID)
            try? await Task.sleep(for: .milliseconds(360))
            await warmed
            guard !Task.isCancelled,
                  SidebarCuePeekController.shared.interruptionToken == token,
                  threadID == targetID,
                  shouldPeek,
                  NSApp.isActive,
                  NSEvent.pressedMouseButtons == 0,
                  let anchorView = anchorBox.view,
                  !anchorView.isHiddenOrHasHiddenAncestor,
                  !anchorView.visibleRect.isEmpty,
                  anchorView.window?.isVisible == true else {
                SidebarCuePeekController.shared.cancelPendingHover(for: targetID)
                SidebarCuePeekController.shared.hide(for: targetID)
                return
            }

            let presentation = model.cuePresentation(for: targetID)
            guard presentation.hasSidebarPreview else {
                SidebarCuePeekController.shared.cancelPendingHover(for: targetID)
                SidebarCuePeekController.shared.hide(for: targetID)
                return
            }
            SidebarCuePeekController.shared.show(
                threadID: targetID,
                title: targetTitle,
                presentation: presentation,
                model: model,
                anchorView: anchorView,
                colorScheme: colorScheme
            )
        }
    }

    private func cancelAndHide(for id: UUID) {
        peekTask?.cancel()
        peekTask = nil
        SidebarCuePeekController.shared.cancelPendingHover(for: id)
        SidebarCuePeekController.shared.hide(for: id)
    }
}

// MARK: - Chat header cue tag

struct ChatChromeCueTag: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let runtime: ThreadRuntime

    @State private var isHovering = false
    @State private var isPresented = false

    private var isVisible: Bool {
        model.settings.isThreadCuesEnabled
            && model.thread(runtime.threadID)?.isHelper == false
            && (runtime.validThreadCue != nil || runtime.turns.contains(where: { $0.status != .running }))
    }

    var body: some View {
        Group {
            if isVisible {
                tagButton(presentation: model.cuePresentation(for: runtime.threadID))
            }
        }
        .onChange(of: runtime.threadID) { _, _ in
            isPresented = false
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                isPresented = false
            }
        }
    }

    private func tagButton(presentation: ThreadCuePresentation) -> some View {
        let isHighlighted = isHovering || isPresented
        let fillOpacity: Double = isHighlighted
            ? (colorScheme == .dark ? 0.10 : 0.085)
            : (colorScheme == .dark ? 0.06 : 0.05)
        let hasFreshCue = presentation.cue != nil && presentation.staleTurnCount == 0
        let dotColor: Color = hasFreshCue
            ? (ThemeManager.spec.accent ?? Color.accentColor).opacity(0.85)
            : Chrome.gray.opacity(0.65)
        let labelColor = Chrome.primaryText.opacity(isHighlighted ? 0.80 : 0.52)

        return Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                if presentation.isRefreshing {
                    MiniSpinner()
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 5, height: 5)
                }
                Text("Cue")
                    .font(.ui(size: 11.5, weight: .regular))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(labelColor)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule(style: .continuous).fill(Chrome.overlay(fillOpacity)))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .background { NoWindowDragArea() }
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .help(Text(verbatim: Chrome.localized("Thread cue - click to view or refresh")))
        .accessibilityLabel(Text(verbatim: Chrome.localized("Cue")))
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent) {
            ChatCuePopoverBody(runtime: runtime)
        }
    }
}

private struct ChatCuePopoverBody: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime

    var body: some View {
        let presentation = model.cuePresentation(for: runtime.threadID)
        ThreadCueCardView(
            title: nil,
            presentation: presentation,
            interactive: true,
            onRefresh: { model.refreshThreadCue(runtime.threadID) }
        )
    }
}
