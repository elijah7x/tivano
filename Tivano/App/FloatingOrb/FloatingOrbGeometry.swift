import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Persisted screen-relative placement for the floating conversation orb.
struct FloatingOrbPlacement: Equatable, Sendable {
    var screenUUID: String
    var relX: Double
    var relY: Double
    var dockedEdge: FloatingOrbDockedEdge
}

/// Pure display geometry snapshot (AppKit global screen coordinates) for offline geometry checks.
struct FloatingOrbScreenInfo: Equatable, Sendable {
    let uuid: String
    let frame: CGRect
    let visibleFrame: CGRect
}

/// Pure multi-display positioning, edge-snap, pod expansion, and hover-peek geometry for the orb.
enum FloatingOrbGeometry {
    static let orbDiameter: CGFloat = 48
    static let orbPanelPadding: CGFloat = 24
    static let orbPanelSize: CGFloat = 96
    static let podPreferredSize = CGSize(width: 392, height: 536)
    static let edgeSnapThreshold: CGFloat = 12
    static let dragThreshold: CGFloat = 5
    static let podGap: CGFloat = 10
    static let screenMargin: CGFloat = 8

    private static let sharedEdgeTolerance: CGFloat = 2

    /// Determines whether `screen`'s left or right border is shared with another display with
    /// positive vertical overlap. Shared borders disable half-hidden edge docking so the orb
    /// never clips into an adjacent monitor.
    static func sharedEdges(
        of screen: FloatingOrbScreenInfo,
        among screens: [FloatingOrbScreenInfo]
    ) -> (left: Bool, right: Bool) {
        var hasLeft = false
        var hasRight = false

        for other in screens where other.uuid != screen.uuid {
            let verticalOverlap = min(other.frame.maxY, screen.frame.maxY) - max(other.frame.minY, screen.frame.minY)
            guard verticalOverlap > 0 else { continue }

            if abs(other.frame.maxX - screen.frame.minX) <= sharedEdgeTolerance {
                hasLeft = true
            }
            if abs(other.frame.minX - screen.frame.maxX) <= sharedEdgeTolerance {
                hasRight = true
            }
            if hasLeft && hasRight {
                break
            }
        }

        return (left: hasLeft, right: hasRight)
    }

    /// Clamps the orb's origin inside `screen.visibleFrame`. When `allowEdgeSnap` is true and the
    /// orb is within `edgeSnapThreshold` of a non-shared left or right screen edge, snaps flush to
    /// that edge and reports `.left` or `.right`; otherwise reports `.none`.
    static func clampedOrbOrigin(
        proposedOrigin: CGPoint,
        diameter: CGFloat,
        screen: FloatingOrbScreenInfo,
        allScreens: [FloatingOrbScreenInfo],
        allowEdgeSnap: Bool
    ) -> (origin: CGPoint, dockedEdge: FloatingOrbDockedEdge) {
        let visible = screen.visibleFrame
        let minX = visible.minX
        let maxX = max(visible.minX, visible.maxX - diameter)
        let minY = visible.minY
        let maxY = max(visible.minY, visible.maxY - diameter)

        let safeX = proposedOrigin.x.isFinite ? proposedOrigin.x : minX
        let safeY = proposedOrigin.y.isFinite ? proposedOrigin.y : minY

        let clampedX = min(max(safeX, minX), maxX)
        let clampedY = min(max(safeY, minY), maxY)

        guard allowEdgeSnap else {
            return (origin: CGPoint(x: clampedX, y: clampedY), dockedEdge: .none)
        }

        let shared = sharedEdges(of: screen, among: allScreens)
        let distLeft = clampedX - minX
        let distRight = maxX - clampedX
        let canSnapLeft = !shared.left && distLeft <= edgeSnapThreshold
        let canSnapRight = !shared.right && distRight <= edgeSnapThreshold

        if canSnapLeft && canSnapRight {
            if distLeft <= distRight {
                return (origin: CGPoint(x: minX, y: clampedY), dockedEdge: .left)
            } else {
                return (origin: CGPoint(x: maxX, y: clampedY), dockedEdge: .right)
            }
        } else if canSnapLeft {
            return (origin: CGPoint(x: minX, y: clampedY), dockedEdge: .left)
        } else if canSnapRight {
            return (origin: CGPoint(x: maxX, y: clampedY), dockedEdge: .right)
        }

        return (origin: CGPoint(x: clampedX, y: clampedY), dockedEdge: .none)
    }

    /// Resolves a saved placement (or first-run default) against the currently attached displays.
    /// If the saved screen was disconnected, preserves relative position on the main display and
    /// re-validates `dockedEdge` against current shared edges. Without a saved placement, lands on
    /// the lower-middle right of the main display with `dockedEdge: .none` so it is immediately visible.
    static func resolvedOrbOrigin(
        placement: FloatingOrbPlacement?,
        diameter: CGFloat,
        screens: [FloatingOrbScreenInfo],
        mainScreenUUID: String?
    ) -> (origin: CGPoint, screenUUID: String, dockedEdge: FloatingOrbDockedEdge) {
        guard !screens.isEmpty else {
            return (origin: .zero, screenUUID: mainScreenUUID ?? "", dockedEdge: .none)
        }

        let mainScreen = mainScreenUUID.flatMap { uuid in
            screens.first(where: { $0.uuid == uuid })
        } ?? screens[0]

        guard let placement else {
            let visible = mainScreen.visibleFrame
            let defaultOrigin = CGPoint(
                x: visible.maxX - diameter - 12,
                y: visible.minY + visible.height * 0.34
            )
            let clamped = clampedOrbOrigin(
                proposedOrigin: defaultOrigin,
                diameter: diameter,
                screen: mainScreen,
                allScreens: screens,
                allowEdgeSnap: false
            )
            return (origin: clamped.origin, screenUUID: mainScreen.uuid, dockedEdge: .none)
        }

        let targetScreen = screens.first(where: { $0.uuid == placement.screenUUID }) ?? mainScreen
        let visible = targetScreen.visibleFrame
        let minX = visible.minX
        let maxX = max(visible.minX, visible.maxX - diameter)
        let minY = visible.minY
        let maxY = max(visible.minY, visible.maxY - diameter)
        let spanX = maxX - minX
        let spanY = maxY - minY

        let clampedRelX = placement.relX.isFinite ? min(max(placement.relX, 0), 1) : 1
        let clampedRelY = placement.relY.isFinite ? min(max(placement.relY, 0), 1) : 0.34
        let restoredY = min(max(minY + CGFloat(clampedRelY) * spanY, minY), maxY)
        let shared = sharedEdges(of: targetScreen, among: screens)

        switch placement.dockedEdge {
        case .left:
            let edge: FloatingOrbDockedEdge = shared.left ? .none : .left
            return (origin: CGPoint(x: minX, y: restoredY), screenUUID: targetScreen.uuid, dockedEdge: edge)
        case .right:
            let edge: FloatingOrbDockedEdge = shared.right ? .none : .right
            return (origin: CGPoint(x: maxX, y: restoredY), screenUUID: targetScreen.uuid, dockedEdge: edge)
        case .none:
            let restoredX = min(max(minX + CGFloat(clampedRelX) * spanX, minX), maxX)
            return (origin: CGPoint(x: restoredX, y: restoredY), screenUUID: targetScreen.uuid, dockedEdge: .none)
        }
    }

    /// Encodes a live orb origin on `screen` into normalized relative coordinates matching
    /// `resolvedOrbOrigin`.
    static func placement(
        forOrbOrigin origin: CGPoint,
        diameter: CGFloat = orbDiameter,
        on screen: FloatingOrbScreenInfo,
        dockedEdge: FloatingOrbDockedEdge
    ) -> FloatingOrbPlacement {
        let visible = screen.visibleFrame
        let spanX = max(visible.width - diameter, 0)
        let spanY = max(visible.height - diameter, 0)
        let relX: Double = spanX > 0
            ? min(max(Double((origin.x - visible.minX) / spanX), 0), 1)
            : 0
        let relY: Double = spanY > 0
            ? min(max(Double((origin.y - visible.minY) / spanY), 0), 1)
            : 0
        return FloatingOrbPlacement(
            screenUUID: screen.uuid,
            relX: relX,
            relY: relY,
            dockedEdge: dockedEdge
        )
    }

    /// Computes the expanded chat pod frame on the side of the orb with more horizontal room,
    /// shrinking to fit smaller displays, aligning vertically to the orb's top (upper half) or
    /// bottom (lower half), clamping inside `visibleFrame` inset by `margin`, and reporting
    /// whether the clamped pod overlaps `orbFrame`.
    static func podFrame(
        orbFrame: CGRect,
        visibleFrame: CGRect,
        preferredSize: CGSize = podPreferredSize,
        gap: CGFloat = podGap,
        margin: CGFloat = screenMargin
    ) -> (frame: CGRect, overlapsOrb: Bool) {
        let maxWidth = max(visibleFrame.width - 2 * margin, 0)
        let maxHeight = max(visibleFrame.height - 2 * margin, 0)
        let width = min(preferredSize.width, maxWidth)
        let height = min(preferredSize.height, maxHeight)

        let spaceLeft = orbFrame.minX - visibleFrame.minX
        let spaceRight = visibleFrame.maxX - orbFrame.maxX
        let proposedX: CGFloat = spaceLeft >= spaceRight
            ? orbFrame.minX - gap - width
            : orbFrame.maxX + gap

        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - width)
        let x = min(max(proposedX, minX), maxX)

        let proposedY: CGFloat = orbFrame.midY >= visibleFrame.midY
            ? orbFrame.maxY - height
            : orbFrame.minY

        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - margin - height)
        let y = min(max(proposedY, minY), maxY)

        let frame = CGRect(x: x, y: y, width: width, height: height)
        let overlap = frame.intersection(orbFrame)
        let overlapsOrb = !overlap.isNull && !overlap.isEmpty
            && overlap.width.isFinite && overlap.height.isFinite
            && overlap.width > 0 && overlap.height > 0

        return (frame: frame, overlapsOrb: overlapsOrb)
    }

    /// Computes the hover peek pill frame expanding toward the screen interior and clamped within
    /// `visibleFrame` inset by `margin`.
    static func peekFrame(
        orbFrame: CGRect,
        peekSize: CGSize,
        visibleFrame: CGRect,
        gap: CGFloat = 10,
        margin: CGFloat = 8
    ) -> CGRect {
        let maxWidth = max(visibleFrame.width - 2 * margin, 0)
        let maxHeight = max(visibleFrame.height - 2 * margin, 0)
        let width = min(peekSize.width, maxWidth)
        let height = min(peekSize.height, maxHeight)

        let proposedX: CGFloat = orbFrame.midX >= visibleFrame.midX
            ? orbFrame.minX - gap - width
            : orbFrame.maxX + gap

        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - width)
        let x = min(max(proposedX, minX), maxX)

        let proposedY = orbFrame.midY - height / 2
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - margin - height)
        let y = min(max(proposedY, minY), maxY)

        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func panelFrame(
        forOrbOrigin origin: CGPoint,
        diameter: CGFloat = orbDiameter,
        padding: CGFloat = orbPanelPadding
    ) -> CGRect {
        CGRect(
            x: origin.x - padding,
            y: origin.y - padding,
            width: diameter + 2 * padding,
            height: diameter + 2 * padding
        )
    }

    static func orbFrame(
        forPanelFrame panelFrame: CGRect,
        padding: CGFloat = orbPanelPadding
    ) -> CGRect {
        panelFrame.insetBy(dx: padding, dy: padding)
    }
}

// MARK: - AppKit Screen Snapshot

extension FloatingOrbGeometry {
    @MainActor
    static func screenInfos() -> [FloatingOrbScreenInfo] {
        screenInfos(from: NSScreen.screens)
    }

    @MainActor
    static func screenInfos(from screens: [NSScreen]) -> [FloatingOrbScreenInfo] {
        screens.enumerated().map { index, screen in
            screenInfo(for: screen, fallbackIndex: index)
        }
    }

    @MainActor
    static func screenInfo(for screen: NSScreen, fallbackIndex: Int = 0) -> FloatingOrbScreenInfo {
        FloatingOrbScreenInfo(
            uuid: screenUUID(for: screen) ?? "screen-\(fallbackIndex)",
            frame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
    }

    @MainActor
    static func screenUUID(for screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(number.uint32Value)
        if let unmanagedUUID = CGDisplayCreateUUIDFromDisplayID(displayID) {
            let uuid = unmanagedUUID.takeRetainedValue()
            if let uuidString = CFUUIDCreateString(nil, uuid) as String? {
                return uuidString
            }
        }
        return "display-\(displayID)"
    }
}
