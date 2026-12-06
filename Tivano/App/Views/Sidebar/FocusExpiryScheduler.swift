import AppKit
import Observation

/// Schedules a single wakeup at the earliest Current focus expiry while the app is active,
/// and bumps `revision` on expiry, wake, or system clock changes so the sidebar re-evaluates
/// the rolling 24-hour window without polling.
@MainActor
@Observable
final class FocusExpiryScheduler {
    private(set) var revision: UInt64 = 0

    @ObservationIgnored private var nextExpiry: Date?
    @ObservationIgnored private var isEnabled = false
    @ObservationIgnored private var isAppActive = NSApp?.isActive != false
    @ObservationIgnored private var needsClockRefresh = false
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init() {
        let defaultCenter = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observers = [
            (
                center: defaultCenter,
                token: defaultCenter.addObserver(
                    forName: NSApplication.didResignActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleDidResignActive() }
                }
            ),
            (
                center: defaultCenter,
                token: defaultCenter.addObserver(
                    forName: NSApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleDidBecomeActive() }
                }
            ),
            (
                center: defaultCenter,
                token: defaultCenter.addObserver(
                    forName: .NSSystemClockDidChange,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleClockDidChange() }
                }
            ),
            (
                center: workspaceCenter,
                token: workspaceCenter.addObserver(
                    forName: NSWorkspace.didWakeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleDidWake() }
                }
            ),
        ]
    }

    isolated deinit {
        sleepTask?.cancel()
        for observer in observers {
            observer.center.removeObserver(observer.token)
        }
    }

    func update(enabled: Bool, nextExpiry: Date?) {
        let target = enabled ? nextExpiry : nil
        if !enabled { needsClockRefresh = false }
        let needsSchedule = enabled && isAppActive && target != nil && sleepTask == nil
        guard isEnabled != enabled || self.nextExpiry != target || needsSchedule else { return }
        isEnabled = enabled
        self.nextExpiry = target
        reschedule()
    }

    private func handleDidResignActive() {
        isAppActive = false
        sleepTask?.cancel()
        sleepTask = nil
    }

    private func handleDidBecomeActive() {
        isAppActive = true
        if !isEnabled {
            needsClockRefresh = false
            return
        }
        if needsClockRefresh || CurrentFocus.hasExpired(nextExpiry, at: .now) {
            needsClockRefresh = false
            bumpRevision()
        } else {
            reschedule()
        }
    }

    private func handleDidWake() {
        guard isEnabled, isAppActive else { return }
        if needsClockRefresh || CurrentFocus.hasExpired(nextExpiry, at: .now) {
            needsClockRefresh = false
            bumpRevision()
        } else {
            reschedule()
        }
    }

    private func handleClockDidChange() {
        guard isEnabled else { return }
        if isAppActive {
            needsClockRefresh = false
            bumpRevision()
        } else {
            needsClockRefresh = true
        }
    }

    private func bumpRevision() {
        sleepTask?.cancel()
        sleepTask = nil
        nextExpiry = nil
        revision &+= 1
    }

    private func reschedule() {
        sleepTask?.cancel()
        sleepTask = nil
        guard isEnabled, isAppActive, let expiry = nextExpiry else { return }
        sleepTask = Task { [weak self] in
            while !Task.isCancelled {
                let now = Date.now
                if CurrentFocus.hasExpired(expiry, at: now) {
                    self?.bumpRevision()
                    return
                }
                guard let delay = CurrentFocus.sleepInterval(until: expiry, now: now) else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                if CurrentFocus.hasExpired(expiry, at: .now) {
                    self.bumpRevision()
                    return
                }
            }
        }
    }
}
