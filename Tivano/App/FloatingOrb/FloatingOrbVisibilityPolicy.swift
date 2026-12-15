import AppKit
import CoreGraphics
import Foundation

/// Pure input snapshot for evaluating whether the floating conversation orb should be shown.
struct FloatingOrbVisibilityInput: Equatable, Sendable {
    var isEnabled: Bool
    var isFilePickerExempt: Bool
    var appIsActive: Bool
    var mainWindowVisible: Bool
    var mainWindowMiniaturized: Bool
    var mainWindowOnActiveSpace: Bool
    var mainWindowOccluded: Bool
    var stageManagerEnabled: Bool
    var mainWindowFullScaleOnStage: Bool
    var mainWindowCoveredByFrontApp: Bool
}

enum FloatingOrbVisibilityDecision: Equatable, Sendable {
    case hidden
    case visible
}

/// Pure visibility rules for the floating orb, including macOS Stage Manager detection.
enum FloatingOrbVisibilityPolicy {
    static func evaluate(_ input: FloatingOrbVisibilityInput) -> FloatingOrbVisibilityDecision {
        guard input.isEnabled else { return .hidden }
        if input.isFilePickerExempt { return .visible }

        if input.appIsActive {
            if input.mainWindowVisible && !input.mainWindowMiniaturized && input.mainWindowOnActiveSpace {
                return .hidden
            }
            return .visible
        }

        guard input.stageManagerEnabled else { return .visible }

        let visibleSideBySideOnStage = input.mainWindowVisible
            && !input.mainWindowMiniaturized
            && input.mainWindowOnActiveSpace
            && !input.mainWindowOccluded
            && input.mainWindowFullScaleOnStage
            && !input.mainWindowCoveredByFrontApp

        return visibleSideBySideOnStage ? .hidden : .visible
    }

    /// Returns true only when WindowServer bounds match the full AppKit window size (above
    /// `scaleThreshold`) and intersect at least one display with positive area. This filters out
    /// Stage Manager's shrunken left-strip thumbnails and off-screen (negative-X) auto-hidden strips.
    static func isFullScaleOnStage(
        appKitFrame: CGRect,
        serverBounds: CGRect?,
        screenCGFrames: [CGRect],
        scaleThreshold: CGFloat = 0.85
    ) -> Bool {
        guard let serverBounds,
              !appKitFrame.isNull, !appKitFrame.isEmpty,
              appKitFrame.width.isFinite, appKitFrame.height.isFinite,
              appKitFrame.width > 0, appKitFrame.height > 0,
              !serverBounds.isNull, !serverBounds.isEmpty,
              serverBounds.width.isFinite, serverBounds.height.isFinite,
              serverBounds.width > 0, serverBounds.height > 0 else {
            return false
        }

        guard serverBounds.width >= appKitFrame.width * scaleThreshold,
              serverBounds.height >= appKitFrame.height * scaleThreshold else {
            return false
        }

        return screenCGFrames.contains { screenFrame in
            guard !screenFrame.isNull, !screenFrame.isEmpty else { return false }
            let hit = serverBounds.intersection(screenFrame)
            return !hit.isNull && !hit.isEmpty && hit.width.isFinite && hit.height.isFinite
                && hit.width > 0 && hit.height > 0
        }
    }

    /// Computes exact union area of `coveringRects` clipped to `mainWindowCGRect` (avoiding
    /// double-counting overlapping windows) and returns whether covered fraction >= `threshold`.
    static func isSubstantiallyCovered(
        mainWindowCGRect: CGRect,
        coveringRects: [CGRect],
        threshold: CGFloat = 0.35
    ) -> Bool {
        guard !mainWindowCGRect.isNull, !mainWindowCGRect.isEmpty,
              mainWindowCGRect.width.isFinite, mainWindowCGRect.height.isFinite,
              mainWindowCGRect.width > 0, mainWindowCGRect.height > 0 else {
            return false
        }

        let totalArea = mainWindowCGRect.width * mainWindowCGRect.height
        guard totalArea > 0 else { return false }

        var clipped: [CGRect] = []
        clipped.reserveCapacity(coveringRects.count)
        for rect in coveringRects {
            guard !rect.isNull, !rect.isEmpty,
                  rect.width.isFinite, rect.height.isFinite else { continue }
            let hit = rect.intersection(mainWindowCGRect)
            guard !hit.isNull, !hit.isEmpty,
                  hit.width.isFinite, hit.height.isFinite,
                  hit.width > 0, hit.height > 0 else { continue }
            clipped.append(hit)
        }
        guard !clipped.isEmpty else { return false }

        var xs: [CGFloat] = []
        xs.reserveCapacity(clipped.count * 2)
        for rect in clipped {
            xs.append(rect.minX)
            xs.append(rect.maxX)
        }
        xs.sort()

        var coveredArea: CGFloat = 0
        var yIntervals: [(CGFloat, CGFloat)] = []
        yIntervals.reserveCapacity(clipped.count)

        for i in 0..<(xs.count - 1) {
            let x0 = xs[i]
            let x1 = xs[i + 1]
            let dx = x1 - x0
            guard dx > 0 else { continue }

            yIntervals.removeAll(keepingCapacity: true)
            for rect in clipped where rect.minX <= x0 && rect.maxX >= x1 {
                yIntervals.append((rect.minY, rect.maxY))
            }
            guard !yIntervals.isEmpty else { continue }

            yIntervals.sort { lhs, rhs in
                lhs.0 != rhs.0 ? lhs.0 < rhs.0 : lhs.1 < rhs.1
            }

            var mergedStart = yIntervals[0].0
            var mergedEnd = yIntervals[0].1
            var coveredY: CGFloat = 0

            for interval in yIntervals.dropFirst() {
                if interval.0 <= mergedEnd {
                    if interval.1 > mergedEnd {
                        mergedEnd = interval.1
                    }
                } else {
                    coveredY += mergedEnd - mergedStart
                    mergedStart = interval.0
                    mergedEnd = interval.1
                }
            }
            coveredY += mergedEnd - mergedStart
            coveredArea += dx * coveredY
        }

        let ratio = min(coveredArea / totalArea, 1)
        return ratio >= threshold
    }
}

/// Pure thread summary used to derive orb visual state, default target thread, and quick-switch list.
struct FloatingOrbThreadCandidate: Equatable, Sendable {
    let id: UUID
    let needsAttention: Bool
    let hasUnread: Bool
    let isRunning: Bool
    let updatedAt: Date
}

enum FloatingOrbThreadSelector {
    static func aggregateState(candidates: [FloatingOrbThreadCandidate]) -> FloatingOrbVisualState {
        if candidates.contains(where: \.needsAttention) {
            return .approval
        }
        if candidates.contains(where: \.hasUnread) {
            return .unread
        }
        if candidates.contains(where: \.isRunning) {
            return .working
        }
        return .idle
    }

    static func targetThreadID(
        candidates: [FloatingOrbThreadCandidate],
        boundThreadID: UUID?
    ) -> UUID? {
        guard !candidates.isEmpty else { return nil }

        let attention = candidates.filter(\.needsAttention)
        if let chosen = newest(in: attention) {
            return chosen.id
        }

        let unread = candidates.filter(\.hasUnread)
        if let chosen = newest(in: unread) {
            return chosen.id
        }

        if let boundThreadID, candidates.contains(where: { $0.id == boundThreadID }) {
            return boundThreadID
        }

        return newest(in: candidates)?.id
    }

    static func quickSwitchIDs(
        candidates: [FloatingOrbThreadCandidate],
        boundThreadID: UUID?
    ) -> [UUID] {
        guard let primaryID = targetThreadID(candidates: candidates, boundThreadID: boundThreadID) else {
            return []
        }

        let remaining = candidates.filter { $0.id != primaryID }
        guard !remaining.isEmpty else { return [primaryID] }

        let secondaryID: UUID?
        if let boundThreadID, remaining.contains(where: { $0.id == boundThreadID }) {
            secondaryID = boundThreadID
        } else if let chosen = newest(in: remaining.filter(\.needsAttention)) {
            secondaryID = chosen.id
        } else if let chosen = newest(in: remaining.filter(\.hasUnread)) {
            secondaryID = chosen.id
        } else if let chosen = newest(in: remaining.filter(\.isRunning)) {
            secondaryID = chosen.id
        } else {
            secondaryID = newest(in: remaining)?.id
        }

        if let secondaryID, secondaryID != primaryID {
            return [primaryID, secondaryID]
        }
        return [primaryID]
    }

    private static func newest(in items: [FloatingOrbThreadCandidate]) -> FloatingOrbThreadCandidate? {
        items.max { lhs, rhs in
            lhs.updatedAt < rhs.updatedAt
        }
    }
}

/// Reads AppKit and WindowServer metadata (window ID, layer, owner PID, alpha, and bounds only;
/// never titles or pixels, so no Screen Recording permission is required) to build a
/// `FloatingOrbVisibilityInput`.
@MainActor
enum FloatingOrbWindowProbe {
    private static let windowManagerDefaults = UserDefaults(suiteName: "com.apple.WindowManager")

    static var isStageManagerEnabled: Bool {
        windowManagerDefaults?.bool(forKey: "GloballyEnabled") ?? false
    }

    static func probe(
        isEnabled: Bool,
        isFilePickerExempt: Bool = false,
        appIsActive: Bool? = nil,
        mainWindow: NSWindow?
    ) -> FloatingOrbVisibilityInput {
        let resolvedAppIsActive = appIsActive ?? (NSApp?.isActive ?? false)
        let stageManagerEnabled = isStageManagerEnabled

        guard let mainWindow else {
            return FloatingOrbVisibilityInput(
                isEnabled: isEnabled,
                isFilePickerExempt: isFilePickerExempt,
                appIsActive: resolvedAppIsActive,
                mainWindowVisible: false,
                mainWindowMiniaturized: false,
                mainWindowOnActiveSpace: false,
                mainWindowOccluded: true,
                stageManagerEnabled: stageManagerEnabled,
                mainWindowFullScaleOnStage: false,
                mainWindowCoveredByFrontApp: false
            )
        }

        let mainWindowVisible = mainWindow.isVisible
        let mainWindowMiniaturized = mainWindow.isMiniaturized
        let mainWindowOnActiveSpace = mainWindow.isOnActiveSpace
        let mainWindowOccluded = !mainWindow.occlusionState.contains(.visible)

        var mainWindowFullScaleOnStage = false
        var mainWindowCoveredByFrontApp = false

        if isEnabled,
           !isFilePickerExempt,
           !resolvedAppIsActive,
           stageManagerEnabled,
           mainWindowVisible,
           !mainWindowMiniaturized,
           mainWindowOnActiveSpace,
           !mainWindowOccluded,
           mainWindow.windowNumber > 0 {
            let inspection = inspectWindowServerGeometry(for: mainWindow)
            mainWindowFullScaleOnStage = inspection.fullScaleOnStage
            mainWindowCoveredByFrontApp = inspection.coveredByFrontApp
        }

        return FloatingOrbVisibilityInput(
            isEnabled: isEnabled,
            isFilePickerExempt: isFilePickerExempt,
            appIsActive: resolvedAppIsActive,
            mainWindowVisible: mainWindowVisible,
            mainWindowMiniaturized: mainWindowMiniaturized,
            mainWindowOnActiveSpace: mainWindowOnActiveSpace,
            mainWindowOccluded: mainWindowOccluded,
            stageManagerEnabled: stageManagerEnabled,
            mainWindowFullScaleOnStage: mainWindowFullScaleOnStage,
            mainWindowCoveredByFrontApp: mainWindowCoveredByFrontApp
        )
    }

    private static func inspectWindowServerGeometry(
        for mainWindow: NSWindow
    ) -> (fullScaleOnStage: Bool, coveredByFrontApp: Bool) {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return (false, false)
        }

        let targetWindowID = CGWindowID(mainWindow.windowNumber)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let normalLayer = Int(CGWindowLevelForKey(.normalWindow))

        var coveringRects: [CGRect] = []
        var mainServerBounds: CGRect?

        for info in rawList {
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }
            let windowID = CGWindowID(number)

            if windowID == targetWindowID {
                if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary {
                    mainServerBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
                }
                break
            }

            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == normalLayer else { continue }

            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPID != ownPID else { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               !bounds.isNull,
               !bounds.isEmpty,
               bounds.width > 0,
               bounds.height > 0 {
                coveringRects.append(bounds)
            }
        }

        guard let serverBounds = mainServerBounds else {
            return (false, false)
        }

        let screenCGFrames = currentScreenCGFrames()
        let fullScale = FloatingOrbVisibilityPolicy.isFullScaleOnStage(
            appKitFrame: mainWindow.frame,
            serverBounds: serverBounds,
            screenCGFrames: screenCGFrames
        )
        let covered = FloatingOrbVisibilityPolicy.isSubstantiallyCovered(
            mainWindowCGRect: serverBounds,
            coveringRects: coveringRects
        )
        return (fullScale, covered)
    }

    private static func currentScreenCGFrames() -> [CGRect] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return [] }
        let primaryHeight = screens[0].frame.height
        return screens.map { screen in
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
                if !bounds.isNull && !bounds.isEmpty {
                    return bounds
                }
            }
            let frame = screen.frame
            return CGRect(
                x: frame.origin.x,
                y: primaryHeight - frame.maxY,
                width: frame.width,
                height: frame.height
            )
        }
    }
}
