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
    /// The thread the column holds now; `nil` outside a hosted column. A recycled column
    /// takes its new thread in the same update that shows it, and that update rebuilds the
    /// column's views for the new thread (see `ThreadColumns.recycle`). The views built for
    /// the old thread still see `isShown` flip on their way out. Never observed: read only
    /// in those reactions, so writing it re-evaluates nothing.
    @ObservationIgnored var threadID: UUID?

    init(isShown: Bool, threadID: UUID? = nil) {
        self.isShown = isShown
        self.threadID = threadID
    }

    /// Whether a view built for `threadID` belongs to the thread the column holds now.
    func holds(_ threadID: UUID) -> Bool {
        self.threadID.map { $0 == threadID } ?? true
    }

    /// Outside a hosted column (a panel, the quick chat): always shown. Never written.
    nonisolated(unsafe) static let alwaysShown = ChatColumnVisibility(isShown: true)
}

extension EnvironmentValues {
    @Entry var chatColumnVisibility: ChatColumnVisibility = .alwaysShown
}
