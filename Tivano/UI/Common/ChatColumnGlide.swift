import SwiftUI

/// Carries a chat column through the sidebar's slide without laying it out per frame. The
/// column takes its final width once, held to the window's trailing edge, and what does not
/// belong to that edge glides over on an offset, the way `ReserveSlide` carries the
/// conversation beside a docked panel. Every frame's width went through the whole column
/// before: about 11 of the 17 ms a frame took.
/// Not actor-isolated so it can be the environment's default; only the main thread writes it.
@Observable
final class ChatColumnGlide {
    /// How far the column's leading edge still is from the sidebar's, on the slide's spring.
    private(set) var shift: CGFloat = 0
    /// The narrowest pane the column's content is laid out the same in as in any wider one.
    /// Infinite while something in the column follows its width.
    @ObservationIgnored var requiredPaneWidth: CGFloat = .infinity

    /// Puts the column where the slide starts, with no animation. The new width is laid out
    /// before `glide`: in one update with it, the spring took every view's new place too.
    func hold(at distance: CGFloat) {
        guard shift != distance else { return }
        var snap = Transaction()
        snap.disablesAnimations = true
        withTransaction(snap) { shift = distance }
    }

    func glide(_ animation: Animation) {
        withAnimation(animation) { shift = 0 }
    }

    /// Outside a hosted column (a panel, the quick chat): never written.
    nonisolated(unsafe) static let still = ChatColumnGlide()
}

/// Follows the sidebar's slide by a share of it: a half for what centres in the pane.
struct ChatColumnGlideOffset: ViewModifier {
    @Environment(\.chatColumnGlide) private var glide
    var share: CGFloat = 0.5

    func body(content: Content) -> some View {
        content.offset(x: glide.shift * share)
    }
}

extension EnvironmentValues {
    @Entry var chatColumnGlide: ChatColumnGlide = .still
}
