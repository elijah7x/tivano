import SwiftUI

/// Whether a chat column is the one on screen. Each hosted column owns one for its whole
/// life and `ThreadColumns` flips `isShown` as the column hides and shows. It reaches the
/// column's views as one stable environment object, so a flip re-evaluates only the views
/// that read `isShown`: flipping an environment value instead invalidated the whole column,
/// about 150 ms on every switch to a column built ahead of the click.
/// Not actor-isolated so it can be the environment's default; only the main thread writes it.
@Observable
final class ChatColumnVisibility {
    var isShown: Bool
    /// Whether this visibility belongs to a non-activating floating panel (such as the
    /// floating conversation pod) rather than a column in the main app window.
    let isFloatingPanel: Bool
    /// The message box the column hands the keyboard to when it is shown: the newest one
    /// built to take focus as it appears. A recycled column builds its box for the new
    /// thread in the update that shows it, and SwiftUI hands the box it replaces the new
    /// thread before removing it, so both boxes see `isShown` flip for the same thread.
    /// Weak, so a box that is gone frees it; never observed, so claiming re-evaluates nothing.
    @ObservationIgnored private weak var keyboardOwner: AnyObject?

    init(isShown: Bool = true, isFloatingPanel: Bool = false) {
        self.isShown = isShown
        self.isFloatingPanel = isFloatingPanel
    }

    /// Called as a box that takes focus on appear is built; the newest claim wins.
    /// `alwaysShown` is shared by every panel and the quick chat and is never written.
    func claimKeyboard(_ owner: AnyObject) {
        guard self !== Self.alwaysShown else { return }
        keyboardOwner = owner
    }

    /// Whether `owner` takes the keyboard when the column is shown: the newest claimant,
    /// or any box once none is left.
    func ownsKeyboard(_ owner: AnyObject) -> Bool {
        keyboardOwner.map { $0 === owner } ?? true
    }

    /// Outside a hosted column (a panel, the quick chat): always shown. Never written.
    nonisolated(unsafe) static let alwaysShown = ChatColumnVisibility(isShown: true)
}

/// Whether a newly built or recycled column is still on its first frame, so the timeline
/// mounts only a screenful slice and expands 90 ms later. Handed down once as a constant
/// environment object so flipping `isActive` invalidates only the timeline observers that
/// read it rather than the whole column.
@Observable
final class ChatColumnInitialFrame {
    var isActive: Bool

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    /// Default outside a hosted column (quick chat, floating pod, panels): settled. Never written.
    nonisolated(unsafe) static let settled = ChatColumnInitialFrame(isActive: false)
}

extension EnvironmentValues {
    @Entry var chatColumnVisibility: ChatColumnVisibility = .alwaysShown
    @Entry var chatColumnInitialFrame: ChatColumnInitialFrame = .settled
}
