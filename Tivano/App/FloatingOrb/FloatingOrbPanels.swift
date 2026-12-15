import AppKit
import SwiftUI

/// Non-activating display-cycle-guarded borderless floating panel that hosts the 48pt conversation
/// orb inside a 96pt transparent hit-filtered canvas (24pt padding on each side).
final class FloatingOrbNSPanel: DCDisplayCycleGuardedPanel {
    static let orbCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .canJoinAllApplications,
        .stationary,
        .ignoresCycle,
        .fullScreenDisallowsTiling,
    ]

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(contentRect: NSRect) {
        self.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        canHide = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = Self.orbCollectionBehavior
    }

    func reinforceWindowBehavior(force: Bool = false) {
        if force || level != .floating {
            level = .floating
        }
        if force || collectionBehavior != Self.orbCollectionBehavior {
            collectionBehavior = Self.orbCollectionBehavior
        }
    }
}

/// Non-activating display-cycle-guarded panel hosting the expanded floating chat pod.
final class FloatingOrbPodPanel: DCDisplayCycleGuardedPanel {
    static let podCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .canJoinAllApplications,
        .ignoresCycle,
        .fullScreenDisallowsTiling,
    ]

    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    convenience init(contentRect: NSRect) {
        self.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        canHide = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = Self.podCollectionBehavior
    }

    func reinforceWindowBehavior(force: Bool = false) {
        if force || level != .floating {
            level = .floating
        }
        if force || collectionBehavior != Self.podCollectionBehavior {
            collectionBehavior = Self.podCollectionBehavior
        }
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.keyCode == 53,
           attachedSheet == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
                super.sendEvent(event)
                return
            }
            if Self.hasVisiblePopover(under: self) {
                Self.closeVisiblePopovers(under: self)
                return
            }
            onEscape?()
            return
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let textView = firstResponder as? NSTextView, textView.hasMarkedText() {
            super.cancelOperation(sender)
            return
        }
        if Self.hasVisiblePopover(under: self) {
            Self.closeVisiblePopovers(under: self)
            return
        }
        onEscape?()
    }

    /// Mirrors `QuickChatPanelController.hasVisiblePopover(under:)`: inspects child windows
    /// recursively for visible AppKit or SwiftUI popovers anchored to this panel.
    static func hasVisiblePopover(under window: NSWindow) -> Bool {
        (window.childWindows ?? []).contains { child in
            (child.isVisible && child.className.contains("Popover")) || hasVisiblePopover(under: child)
        }
    }

    static func closeVisiblePopovers(under window: NSWindow) {
        for child in window.childWindows ?? [] {
            closeVisiblePopovers(under: child)
            if child.isVisible && child.className.contains("Popover") {
                child.cancelOperation(nil)
                if child.isVisible {
                    child.close()
                }
            }
        }
    }
}

/// Non-activating display-cycle-guarded floating panel hosting the hover peek card beside the orb.
final class FloatingOrbPeekPanel: DCDisplayCycleGuardedPanel {
    static let peekCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .canJoinAllApplications,
        .ignoresCycle,
        .fullScreenDisallowsTiling,
    ]

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(contentRect: NSRect) {
        self.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        canHide = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = Self.peekCollectionBehavior
    }

    func reinforceWindowBehavior(force: Bool = false) {
        if force || level != .floating {
            level = .floating
        }
        if force || collectionBehavior != Self.peekCollectionBehavior {
            collectionBehavior = Self.peekCollectionBehavior
        }
    }
}

/// Hosting view for non-activating panels so the first click activates controls immediately.
final class FloatingOrbFirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Frame-driven hosting view for the floating chat pod: lets the panel's frame own sizing
/// (matching `FrameHostingView`) while accepting first-mouse clicks on a non-activating panel.
final class FloatingOrbPodHostingView: NSHostingView<AnyView> {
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// AppKit interaction host for the floating conversation orb.
///
/// Handles click-vs-drag disambiguation (5pt threshold), hover tracking for edge slide-out and
/// 250ms peek scheduling, 360ms non-shared screen-edge dwell snapping, and the right-click menu.
/// Half-hidden docking is expressed via `contentOffsetX` inside the panel bounds so the panel
/// window is never pushed across an adjacent display's shared border.
final class FloatingOrbInteractiveHostView: NSView {
    var onClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onPressedChanged: ((Bool) -> Void)?
    var onDragBegin: (() -> CGPoint)?
    var onDragStarted: (() -> Void)?
    var onDragMoved: ((CGPoint, CGPoint) -> FloatingOrbDockedEdge)?
    var onEdgeDwellSnapped: ((FloatingOrbDockedEdge) -> Void)?
    var onDragEnded: ((CGPoint, CGPoint, FloatingOrbDockedEdge) -> Void)?
    var onOpenMainWindow: (() -> Void)?
    var onDisableOrb: (() -> Void)?

    /// Horizontal visual offset applied inside the 96pt panel for half-hidden edge docking.
    /// Keeps hit-testing and hover tracking aligned with the visible portion of the orb while
    /// transparent padding remains click-through.
    var contentOffsetX: CGFloat = 0 {
        didSet {
            if abs(contentOffsetX - oldValue) > 0.5 {
                refreshTrackingArea()
            }
        }
    }

    private static let edgeDwellDuration: Duration = .milliseconds(360)
    private static let hitSlop: CGFloat = 4

    private var trackingArea: NSTrackingArea?
    private var isHoveringOrb = false
    private var isTrackingLeftMouse = false
    private var didExceedDragThreshold = false
    private var dragStartMouseLocation: CGPoint = .zero
    private var dragStartOrbOrigin: CGPoint = .zero
    private var pendingDwellEdge: FloatingOrbDockedEdge = .none
    private var snappedDwellEdge: FloatingOrbDockedEdge = .none
    private var edgeDwellTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setHostedContent(_ view: NSView) {
        for subview in subviews {
            subview.removeFromSuperview()
        }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    func resetInteractionState() {
        cancelEdgeDwell()
        isTrackingLeftMouse = false
        didExceedDragThreshold = false
        if isHoveringOrb {
            isHoveringOrb = false
            onHoverChanged?(false)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = convert(point, from: superview)
        return isPointInsideOrb(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea()
    }

    private func refreshTrackingArea() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        let radius = FloatingOrbGeometry.orbDiameter * 0.5 + Self.hitSlop
        let hitRect = CGRect(
            x: bounds.midX + contentOffsetX - radius,
            y: bounds.midY - radius,
            width: radius * 2,
            height: radius * 2
        ).intersection(bounds)
        guard !hitRect.isNull, !hitRect.isEmpty else { return }
        let area = NSTrackingArea(
            rect: hitRect,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isTrackingLeftMouse else { return }
        setHovering(false)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard isPointInsideOrb(local) else { return }
        cancelEdgeDwell()
        isTrackingLeftMouse = true
        didExceedDragThreshold = false
        dragStartMouseLocation = NSEvent.mouseLocation
        if let origin = onDragBegin?() {
            dragStartOrbOrigin = origin
        } else if let panelFrame = window?.frame {
            dragStartOrbOrigin = FloatingOrbGeometry.orbFrame(forPanelFrame: panelFrame).origin
        } else {
            dragStartOrbOrigin = .zero
        }
        onPressedChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingLeftMouse else { return }
        let currentMouse = NSEvent.mouseLocation
        let dx = currentMouse.x - dragStartMouseLocation.x
        let dy = currentMouse.y - dragStartMouseLocation.y

        if !didExceedDragThreshold {
            guard hypot(dx, dy) >= FloatingOrbGeometry.dragThreshold else { return }
            didExceedDragThreshold = true
            onDragStarted?()
        }

        let proposedOrigin = CGPoint(
            x: dragStartOrbOrigin.x + dx,
            y: dragStartOrbOrigin.y + dy
        )
        let candidateEdge = onDragMoved?(proposedOrigin, currentMouse) ?? .none
        updateEdgeDwell(candidateEdge: candidateEdge)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingLeftMouse else { return }
        let wasDrag = didExceedDragThreshold
        let resolvedDwellEdge = snappedDwellEdge
        cancelEdgeDwell()
        isTrackingLeftMouse = false
        didExceedDragThreshold = false
        onPressedChanged?(false)

        if !wasDrag {
            onClick?()
        } else {
            let currentMouse = NSEvent.mouseLocation
            let proposedOrigin = CGPoint(
                x: dragStartOrbOrigin.x + (currentMouse.x - dragStartMouseLocation.x),
                y: dragStartOrbOrigin.y + (currentMouse.y - dragStartMouseLocation.y)
            )
            onDragEnded?(proposedOrigin, currentMouse, resolvedDwellEdge)
        }
        updateHover(for: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let local = convert(event.locationInWindow, from: nil)
        guard isPointInsideOrb(local) else { return nil }
        let menu = NSMenu(title: "")
        menu.autoenablesItems = false

        let openItem = NSMenuItem(
            title: Chrome.localized("Open Tivano"),
            action: #selector(handleOpenMainWindow),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.isEnabled = true
        menu.addItem(openItem)

        let disableItem = NSMenuItem(
            title: Chrome.localized("Turn off floating chat orb"),
            action: #selector(handleDisableOrb),
            keyEquivalent: ""
        )
        disableItem.target = self
        disableItem.isEnabled = true
        menu.addItem(disableItem)

        return menu
    }

    @objc private func handleOpenMainWindow() {
        onOpenMainWindow?()
    }

    @objc private func handleDisableOrb() {
        onDisableOrb?()
    }

    // MARK: - Helpers

    private func isPointInsideOrb(_ localPoint: NSPoint) -> Bool {
        let centerX = bounds.midX + contentOffsetX
        let centerY = bounds.midY
        let radius = FloatingOrbGeometry.orbDiameter * 0.5 + Self.hitSlop
        let dx = localPoint.x - centerX
        let dy = localPoint.y - centerY
        return (dx * dx + dy * dy) <= (radius * radius)
    }

    private func updateHover(for event: NSEvent) {
        guard !isTrackingLeftMouse else { return }
        let local = convert(event.locationInWindow, from: nil)
        setHovering(isPointInsideOrb(local))
    }

    private func setHovering(_ hovering: Bool) {
        guard isHoveringOrb != hovering else { return }
        isHoveringOrb = hovering
        onHoverChanged?(hovering)
    }

    private func updateEdgeDwell(candidateEdge: FloatingOrbDockedEdge) {
        guard candidateEdge != .none else {
            if pendingDwellEdge != .none || snappedDwellEdge != .none {
                cancelEdgeDwell()
                onEdgeDwellSnapped?(.none)
            }
            return
        }
        if candidateEdge == snappedDwellEdge || candidateEdge == pendingDwellEdge {
            return
        }
        cancelEdgeDwell()
        pendingDwellEdge = candidateEdge
        edgeDwellTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.edgeDwellDuration)
            guard !Task.isCancelled, let self, self.isTrackingLeftMouse, self.pendingDwellEdge == candidateEdge else {
                return
            }
            self.snappedDwellEdge = candidateEdge
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            self.onEdgeDwellSnapped?(candidateEdge)
        }
    }

    private func cancelEdgeDwell() {
        edgeDwellTask?.cancel()
        edgeDwellTask = nil
        pendingDwellEdge = .none
        snappedDwellEdge = .none
    }
}
