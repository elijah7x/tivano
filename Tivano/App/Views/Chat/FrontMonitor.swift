import AppKit
import Observation

/// Delivers return-to-front signals when the app comes to the front or a window hosting a
/// timeline is uncovered: the moments a reader comes back to a timeline that has been
/// changing unseen. Subscribers register per window (weakly, keyed by window identity) so
/// occlusion changes from popovers, tooltips, menus, sheets, or unrelated windows are
/// ignored without making every mounted timeline's `body` depend on a global counter.
///
/// Nothing lands while the reader holds the left mouse button in the active app. An
/// overlay of another app ordering in mid-drag (a notch drop zone, a screenshot
/// thumbnail) posts the same activation and occlusion changes as a reader coming back,
/// and the check the timeline runs on return rebuilt the rows under a selection being
/// dragged. What arrives meanwhile waits for the button to come up and lands as one
/// delivery and one visibility read; a release the app never sees (outside it, or after it
/// deactivated) is caught by the next activation change.
@MainActor
@Observable
final class FrontMonitor {
    static let shared = FrontMonitor()
    /// Whether anyone can see the app: it is frontmost and one of its windows is on screen.
    /// What the decorations that run without end follow, so a hidden or backgrounded
    /// window animates nothing.
    private(set) var isVisible = true
    /// Whether any subscribed non-activating floating panel hosting a timeline is currently
    /// visible and unoccluded on screen. Kept separate from `isVisible` so opening a
    /// background floating pod never wakes animations in the main window.
    private(set) var hasVisibleFloatingTimeline = false

    private struct Subscriber {
        weak var tracking: TimelineScrollTracking?
        weak var window: NSWindow?
    }

    /// Weak per-window subscribers, keyed by `ObjectIdentifier(window)` and then by the
    /// registering probe's token so a swapping `ScrollViewProbe` never unregisters its
    /// replacement.
    @ObservationIgnored private var subscribers: [ObjectIdentifier: [ObjectIdentifier: Subscriber]] = [:]
    @ObservationIgnored private var subscriberWindows: [ObjectIdentifier: ObjectIdentifier] = [:]
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// The delivery held back until the button comes up. The app coming to the front
    /// concerns every subscribed timeline, so it outranks a single window being uncovered.
    @ObservationIgnored private var pendingReturn = false
    @ObservationIgnored private var pendingAppWide = false
    @ObservationIgnored private weak var pendingWindow: NSWindow?
    @ObservationIgnored private var releaseMonitor: Any?
    @ObservationIgnored private var pendingVisibilityRefresh = false

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.arrive(returnFor: nil, returns: true) }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.arrive(returnFor: nil, returns: false) }
        })
        observers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Delivered on the main queue; the window is read on the main actor it belongs to.
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let self, let window = object as? NSWindow else { return }
                let becameVisible = window.occlusionState.contains(.visible)
                let hasTimeline = becameVisible && self.hasSubscribers(for: window)
                // Popovers, tooltips, menus, sheets, and non-timeline windows ordering in
                // while the app is already visible cannot change `isVisible` or concern any
                // timeline.
                if becameVisible, !hasTimeline, self.isVisible, NSApp.isActive { return }
                self.arrive(returnFor: hasTimeline ? window : nil, returns: hasTimeline)
            }
        })
    }

    /// Whether the reader holds the left mouse button in the active app or inside a visible
    /// non-activating floating panel hosting a timeline: a selection being dragged, a scroller
    /// held. What the timeline's own repairs wait out too, since a rebuilt row or a snap to the
    /// end under the pointer ends the drag.
    static var isHeld: Bool {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return false }
        return NSApp?.isActive == true || shared.hasVisibleSubscribedFloatingPanel
    }

    func register(_ tracking: TimelineScrollTracking, for window: NSWindow, token: ObjectIdentifier) {
        let windowID = ObjectIdentifier(window)
        if let previousWindowID = subscriberWindows[token], previousWindowID != windowID {
            removeSubscriber(token: token, from: previousWindowID)
        }
        subscriberWindows[token] = windowID
        subscribers[windowID, default: [:]][token] = Subscriber(tracking: tracking, window: window)
        if window.isNonActivatingFloatingPanel {
            scheduleVisibilityRefresh()
        }
    }

    func unregister(token: ObjectIdentifier) {
        guard let windowID = subscriberWindows.removeValue(forKey: token) else { return }
        let wasFloatingPanel = subscribers[windowID]?[token]?.window?.isNonActivatingFloatingPanel == true
        removeSubscriber(token: token, from: windowID)
        if wasFloatingPanel || hasVisibleFloatingTimeline {
            scheduleVisibilityRefresh()
        }
    }

    private func removeSubscriber(token: ObjectIdentifier, from windowID: ObjectIdentifier) {
        guard var bucket = subscribers[windowID] else { return }
        bucket.removeValue(forKey: token)
        if bucket.isEmpty {
            subscribers.removeValue(forKey: windowID)
        } else {
            subscribers[windowID] = bucket
        }
    }

    private func hasSubscribers(for window: NSWindow) -> Bool {
        let windowID = ObjectIdentifier(window)
        guard var bucket = subscribers[windowID] else { return false }
        var changed = false
        for (token, entry) in bucket where entry.tracking == nil || entry.window !== window {
            bucket.removeValue(forKey: token)
            if subscriberWindows[token] == windowID {
                subscriberWindows.removeValue(forKey: token)
            }
            changed = true
        }
        if changed {
            if bucket.isEmpty {
                subscribers.removeValue(forKey: windowID)
            } else {
                subscribers[windowID] = bucket
            }
        }
        return !bucket.isEmpty
    }

    private func liveSubscribers(for window: NSWindow?) -> [TimelineScrollTracking] {
        var targets: [TimelineScrollTracking] = []
        var seen: Set<ObjectIdentifier> = []

        func collect(from windowID: ObjectIdentifier, expectedWindow: NSWindow?) {
            guard var bucket = subscribers[windowID] else { return }
            var changed = false
            for (token, entry) in bucket {
                guard let tracking = entry.tracking, let entryWindow = entry.window,
                      expectedWindow == nil || entryWindow === expectedWindow else {
                    bucket.removeValue(forKey: token)
                    if subscriberWindows[token] == windowID {
                        subscriberWindows.removeValue(forKey: token)
                    }
                    changed = true
                    continue
                }
                if seen.insert(ObjectIdentifier(tracking)).inserted {
                    targets.append(tracking)
                }
            }
            if changed {
                if bucket.isEmpty {
                    subscribers.removeValue(forKey: windowID)
                } else {
                    subscribers[windowID] = bucket
                }
            }
        }

        if let window {
            collect(from: ObjectIdentifier(window), expectedWindow: window)
        } else {
            for windowID in Array(subscribers.keys) {
                collect(from: windowID, expectedWindow: nil)
            }
        }
        return targets
    }

    /// An activation or occlusion change: `returns` when it brings the reader back, for
    /// `window` or, with none, for the app. Applied now unless the button is held.
    private func arrive(returnFor window: NSWindow?, returns: Bool) {
        // A window "uncovered" under a held button is one the reader is dragging in: they
        // never left it, and a delivery landed on release would rebuild the rows under the
        // selection just made.
        if returns, window == nil || !Self.isHeld {
            pendingReturn = true
            if window == nil { pendingAppWide = true } else if !pendingAppWide { pendingWindow = window }
        }
        guard Self.isHeld else {
            land()
            return
        }
        guard releaseMonitor == nil else { return }
        releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            self?.land()
            return event
        }
    }

    /// Applies what has arrived: the per-window delivery, then the visibility as it is now.
    private func land() {
        if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
        releaseMonitor = nil
        let window = pendingWindow
        let returns = pendingReturn
        let appWide = pendingAppWide
        pendingReturn = false
        pendingAppWide = false
        pendingWindow = nil
        if returns {
            if appWide {
                deliverReturnToFront(for: nil)
            } else if let window {
                deliverReturnToFront(for: window)
            }
        }
        refreshVisibility()
    }

    private func deliverReturnToFront(for window: NSWindow?) {
        let targets = liveSubscribers(for: window)
        guard !targets.isEmpty else { return }
        #if DEBUG
        let cause: StaticString = window == nil ? "appActive" : "windowUncovered"
        for tracking in targets {
            tracking.noteReturnToFront(cause)
        }
        #else
        for tracking in targets {
            tracking.noteReturnToFront()
        }
        #endif
    }

    private var hasVisibleSubscribedFloatingPanel: Bool {
        NSApp?.windows.contains { window in
            window.isNonActivatingFloatingPanel
                && window.isVisible
                && window.occlusionState.contains(.visible)
                && hasSubscribers(for: window)
        } ?? false
    }

    private func scheduleVisibilityRefresh() {
        guard !pendingVisibilityRefresh else { return }
        pendingVisibilityRefresh = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingVisibilityRefresh = false
            self.refreshVisibility()
        }
    }

    private func refreshVisibility() {
        let activeVisible = NSApp?.isActive == true
            && (NSApp?.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false)
        if activeVisible != isVisible { isVisible = activeVisible }
        let floatingVisible = hasVisibleSubscribedFloatingPanel
        if floatingVisible != hasVisibleFloatingTimeline {
            hasVisibleFloatingTimeline = floatingVisible
        }
    }
}

extension ChatColumnVisibility {
    /// Whether the window hosting this column is currently visible on screen: a floating
    /// panel tracks only `hasVisibleFloatingTimeline`, while main-window columns follow
    /// `FrontMonitor.shared.isVisible`.
    @MainActor
    var isHostWindowVisible: Bool {
        isFloatingPanel ? FrontMonitor.shared.hasVisibleFloatingTimeline : FrontMonitor.shared.isVisible
    }
}
