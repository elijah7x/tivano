import AppKit
import Foundation
import SwiftUI

extension EnvironmentValues {
    @Entry var timelineHitTestingFrozen = false
}

/// How SwiftUI-declared text cursors tell `CursorReclaimer` (App layer) that the I-beam on screen
/// is theirs, not one AppKit left behind.
///
/// `CursorReclaimer` bumps `eventSerial` for every input event it sees, before AppKit dispatches
/// it. A hover handler that puts up its own I-beam while handling that event (reply text in
/// `LinkHover`) calls `claimText()` and registers its `activeTextView`, and the reclaimer leaves
/// the I-beam alone both during that event and across stationary clicks while the pointer stays
/// over the same text glyphs, clearing it on hover exit or scroll freeze.
@MainActor
enum CursorClaims {
    /// Bumped by `CursorReclaimer` once per input event, before the event is dispatched.
    static var eventSerial: UInt64 = 0

    private static var textClaimSerial: UInt64?

    private(set) static weak var activeTextView: NSView?

    private(set) static var hasFrozenText = false

    /// Called by a SwiftUI text cursor while it shows the I-beam for the current event.
    static func claimText() {
        textClaimSerial = eventSerial
    }

    static func setActiveTextView(_ view: NSView?) {
        activeTextView = view
    }

    static func releaseActiveTextView(_ view: NSView?) {
        if view == nil || activeTextView === view {
            activeTextView = nil
        }
    }

    static func noteTextFrozen() {
        hasFrozenText = true
        activeTextView = nil
    }

    static func clearFrozenText() {
        hasFrozenText = false
    }

    /// Whether SwiftUI text claimed the I-beam while the latest input event was handled.
    static var textClaimedInLatestEvent: Bool {
        textClaimSerial == eventSerial
    }
}
