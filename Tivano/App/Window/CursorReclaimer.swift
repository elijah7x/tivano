import AppKit
import os
import SwiftTerm

/// Reclaims the AppKit I-beam cursor when the pointer leaves an AppKit text control.
///
/// AppKit text controls (`NSTextView`, editable or selectable `NSTextField` including the
/// backing field behind SwiftUI `TextField` and its field-editor `NSTextView`, and SwiftTerm's
/// `TerminalView`) put up `NSCursor.iBeam` directly through AppKit, while SwiftUI
/// `.pointerStyle` only sets a cursor when its own resolved style changes. `CursorReclaimer` is
/// the single owner that takes an AppKit I-beam down; individual views never add `NSCursor.set`,
/// cursor rects, or exit hand-backs (`scripts/cursor_stack_checks.py` enforces this).
///
/// Every monitored input event is sampled synchronously before dispatch so a fast pass across a
/// field, or several events handled before the main queue drains, still records that the pointer
/// visited AppKit text; the coalesced next-turn decision then evaluates the live pointer
/// position after the destination has had its turn. Classification mirrors AppKit's cursor-rect
/// model—walking the frame/bounds geometry of unhidden views rather than SwiftUI responder
/// probing, which lists temporarily disable while scrolling—inside the window AppKit delivered the
/// latest pointer event to, which is the window under the pointer, so no event pays a WindowServer
/// round trip. Key events are sampled too; if a
/// keyboard-driven change removes or moves a field under a stationary pointer after that turn,
/// the I-beam stays up until the pointer next moves, matching native AppKit. SwiftUI text views
/// that claimed the I-beam in the latest event via `CursorClaims` are left alone.
@MainActor
enum CursorReclaimer {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Tivano", category: "cursor")
    private static var monitor: Any?
    private static var pending = false
    private static var sawText = false
    private static var sawClaimedText = false
    private static var sawNonKeySample = false
    private static var lastOwnerClass: String?
    /// The window the latest pointer event went to; key events keep it, since the pointer stayed.
    private static weak var pointerWindow: NSWindow?

    static private(set) var reclaimCount = 0

    #if DEBUG
    struct Stats: Encodable, Sendable {
        var classifications = 0
        var decisions = 0
        var classifyTotalMicros = 0.0
        var classifyMaxMicros = 0.0
        var decideMaxMicros = 0.0
        var reclaimed = 0
        var skippedForTextClaim = 0
        var visitedViewsTotal = 0
        var visitedViewsMax = 0
    }

    private static var debugVisited = 0

    static private(set) var debugStats = Stats()
    static private(set) var debugLastClassification = "none"
    #endif

    static func install() {
        guard monitor == nil else { return }
        #if DEBUG
        if CommandLine.arguments.contains("--cursor-reclaimer-off") {
            return
        }
        #endif
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .rightMouseUp, .otherMouseUp, .mouseEntered, .mouseExited,
                .cursorUpdate, .scrollWheel, .keyDown,
            ]
        ) { event in
            MainActor.assumeIsolated {
                sample(event)
            }
            return event
        }
    }

    private static func sample(_ event: NSEvent) {
        if CursorClaims.textClaimedInLatestEvent {
            sawClaimedText = true
            if lastOwnerClass == nil {
                lastOwnerClass = "CursorClaims"
            }
        }
        CursorClaims.eventSerial &+= 1
        let screenPoint: NSPoint
        if event.type == .keyDown {
            screenPoint = NSEvent.mouseLocation
        } else {
            sawNonKeySample = true
            if event.window != nil { pointerWindow = event.window }
            screenPoint = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) } ?? NSEvent.mouseLocation
        }
        if let owner = classify(pointerWindow, atScreenPoint: screenPoint).owner {
            sawText = true
            lastOwnerClass = String(describing: type(of: owner))
        }
        scheduleDecision()
    }

    private static func scheduleDecision() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                pending = false
                decide()
            }
        }
    }

    private static func decide() {
        #if DEBUG
        let decideStart = DispatchTime.now().uptimeNanoseconds
        defer {
            let now = DispatchTime.now().uptimeNanoseconds
            let micros = Double(now >= decideStart ? now - decideStart : 0) / 1_000.0
            debugStats.decisions += 1
            if micros > debugStats.decideMaxMicros {
                debugStats.decideMaxMicros = micros
            }
        }
        #endif
        let screenPoint = NSEvent.mouseLocation
        let (window, owner) = classify(pointerWindow, atScreenPoint: screenPoint)
        // Outside the window the pointer was last seen over (it closed, or the pointer left without
        // a pointer event reaching this app): keep what was seen and decide at the next one.
        guard let window else { return }
        let frozenText = CursorClaims.hasFrozenText
        if frozenText {
            CursorClaims.clearFrozenText()
        }
        let claimedText = !frozenText && isOverClaimedText(in: window, atScreenPoint: screenPoint)
        let mouseButtonHeld = NSEvent.pressedMouseButtons != 0
        if (sawText || frozenText || (sawClaimedText && sawNonKeySample)), owner == nil, showsIBeam {
            if claimedText {
                sawClaimedText = true
                #if DEBUG
                debugStats.skippedForTextClaim += 1
                #endif
            } else if !mouseButtonHeld {
                NSCursor.arrow.set()
                reclaimCount += 1
                #if DEBUG
                debugStats.reclaimed += 1
                #endif
                let windowClass = String(describing: type(of: window))
                let ownerClass = lastOwnerClass ?? "unknown"
                log.info("reclaimed I-beam in \(windowClass, privacy: .public) after leaving \(ownerClass, privacy: .public)")
            }
        }
        if let owner {
            sawText = true
            sawClaimedText = false
            lastOwnerClass = String(describing: type(of: owner))
        } else if claimedText {
            sawText = false
            sawClaimedText = true
            lastOwnerClass = "CursorClaims"
        } else if !mouseButtonHeld {
            sawText = false
            if sawNonKeySample || frozenText {
                sawClaimedText = false
            }
            if !sawClaimedText {
                lastOwnerClass = nil
            }
        }
        sawNonKeySample = false
    }

    private static func isOverClaimedText(in window: NSWindow, atScreenPoint screenPoint: NSPoint) -> Bool {
        if CursorClaims.textClaimedInLatestEvent { return true }
        guard !CursorClaims.hasFrozenText,
              let view = CursorClaims.activeTextView as? LinkTextView else {
            return false
        }
        guard view.window === window, isHierarchyInteractiveVisible(view) else {
            CursorClaims.releaseActiveTextView(view)
            return false
        }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        var ancestor: NSView? = view
        while let current = ancestor {
            let local = current.convert(windowPoint, from: nil)
            if !current.bounds.contains(local) {
                CursorClaims.releaseActiveTextView(view)
                return false
            }
            ancestor = current.superview
        }
        let point = view.convert(windowPoint, from: nil)
        let overGlyphs = !view.hasLink(at: point) && view.isOverText(at: point) && view.headMention(at: point) == nil
        if !overGlyphs {
            CursorClaims.releaseActiveTextView(view)
        }
        return overGlyphs
    }

    private static func isHierarchyInteractiveVisible(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let node = current {
            if !isInteractiveVisible(node) { return false }
            current = node.superview
        }
        return true
    }

    /// The AppKit text control under `screenPoint` in `window`, if any.
    static func textOwner(in window: NSWindow?, atScreenPoint screenPoint: NSPoint) -> NSView? {
        classify(window, atScreenPoint: screenPoint).owner
    }

    private static func classify(_ candidate: NSWindow?, atScreenPoint screenPoint: NSPoint) -> (window: NSWindow?, owner: NSView?) {
        #if DEBUG
        let classifyStart = DispatchTime.now().uptimeNanoseconds
        debugVisited = 0
        #endif
        guard let window = candidate, window.isVisible, window.frame.contains(screenPoint),
              let root = window.contentView?.superview ?? window.contentView else {
            #if DEBUG
            recordClassification("outside", startedAt: classifyStart)
            #endif
            return (nil, nil)
        }
        let rootPoint = root.convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let owner: NSView?
        if isInteractiveVisible(root), root.bounds.contains(rootPoint), !(root is LinkTextView) {
            owner = isTextOwner(root) ? root : findTextOwner(in: root, point: rootPoint, depth: 0)
        } else {
            owner = nil
        }
        #if DEBUG
        if let owner {
            recordClassification("text:\(String(describing: type(of: owner)))", startedAt: classifyStart)
        } else {
            recordClassification("none", startedAt: classifyStart)
        }
        #endif
        return (window, owner)
    }

    #if DEBUG
    private static func recordClassification(_ label: String, startedAt: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let micros = Double(now >= startedAt ? now - startedAt : 0) / 1_000.0
        debugStats.classifications += 1
        debugStats.visitedViewsTotal += debugVisited
        debugStats.visitedViewsMax = max(debugStats.visitedViewsMax, debugVisited)
        debugStats.classifyTotalMicros += micros
        if micros > debugStats.classifyMaxMicros {
            debugStats.classifyMaxMicros = micros
        }
        debugLastClassification = label
    }
    #endif

    private static func isInteractiveVisible(_ view: NSView) -> Bool {
        !view.isHidden && view.alphaValue > 0.001 && (view as? FrameHostingView)?.acceptsInteraction != false
    }

    private static func findTextOwner(in view: NSView, point: NSPoint, depth: Int) -> NSView? {
        guard depth < 32 else { return nil }
        let subviews = view.subviews
        #if DEBUG
        debugVisited += subviews.count
        #endif
        for subview in subviews.reversed() where isInteractiveVisible(subview) && subview.frame.contains(point) {
            let local = subview.convert(point, from: view)
            guard subview.bounds.contains(local) else { continue }
            if subview is LinkTextView { continue }
            if isTextOwner(subview) { return subview }
            if let found = findTextOwner(in: subview, point: local, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func isTextOwner(_ view: NSView) -> Bool {
        if view is LinkTextView {
            return false
        }
        // AppKit gives a text view the I-beam only when it can be selected or edited.
        if let textView = view as? NSTextView {
            return textView.isSelectable || textView.isEditable
        }
        if let field = view as? NSTextField, field.isEditable || field.isSelectable {
            return true
        }
        if view is TerminalView {
            return true
        }
        return false
    }

    /// Whether the cursor on screen is the I-beam, by identity or, for a copy, by its shape.
    static var showsIBeam: Bool {
        if NSCursor.current === NSCursor.iBeam { return true }
        guard let shown = NSCursor.currentSystem else { return false }
        let iBeam = NSCursor.iBeam
        return shown.hotSpot == iBeam.hotSpot && shown.image.size == iBeam.image.size
    }
}
