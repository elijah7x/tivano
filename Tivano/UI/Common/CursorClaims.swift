import Foundation

/// How SwiftUI-declared text cursors tell `CursorReclaimer` (App layer) that the I-beam on screen
/// is theirs, not one AppKit left behind.
///
/// `CursorReclaimer` bumps `eventSerial` for every input event it sees, before AppKit dispatches
/// it. A hover handler that puts up its own I-beam while handling that event (reply text in
/// `LinkHover`) calls `claimText()`, and the reclaimer leaves an I-beam claimed in the latest
/// event alone: a pointer that leaves an AppKit field straight onto reply text keeps the text's
/// I-beam. A claim lapses by itself with the next event, so a paragraph that disappears or stops
/// hovering cannot leave one behind.
@MainActor
enum CursorClaims {
    /// Bumped by `CursorReclaimer` once per input event, before the event is dispatched.
    static var eventSerial: UInt64 = 0

    private static var textClaimSerial: UInt64?

    /// Called by a SwiftUI text cursor while it shows the I-beam for the current event.
    static func claimText() {
        textClaimSerial = eventSerial
    }

    /// Whether SwiftUI text claimed the I-beam while the latest input event was handled.
    static var textClaimedInLatestEvent: Bool {
        textClaimSerial == eventSerial
    }
}
