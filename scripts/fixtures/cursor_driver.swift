// Standalone system-cursor driver for CursorRepro `--cursor-repro`.
// Compile: swiftc -O cursor_driver.swift -o cursor_driver
// Usage:   cursor_driver <run-dir>

import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

struct DriverPoint: Codable {
    let x: Double
    let y: Double

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

struct DriverRect: Decodable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

protocol TimestampedReady: Decodable {
    var readyAtWallClock: Double { get }
}

struct ButtonReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    var buttonPoint: DriverPoint
    var buttonResolved: Bool
    let buttonTitle: String
    let skipped: Bool
    let skipReason: String?
    let readyAtWallClock: Double
}

struct PopoverReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let parentWindowNumber: Int
    let popoverFrame: DriverRect
    var fieldPoint: DriverPoint
    var fieldResolved: Bool
    var rowPoints: [DriverPoint]
    var rowsResolved: Bool
    let rowTitles: [String]
    let readyAtWallClock: Double
}

struct ComposerReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    let composerPoint: DriverPoint
    let readyAtWallClock: Double
}

struct SettingsBodyReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    let leftMarginPoint: DriverPoint
    let lowerLeftMarginPoint: DriverPoint
    let rightMarginPoint: DriverPoint
    var rowLabelPoint: DriverPoint
    var labelResolved: Bool
    let labelTitles: [String]
    let minDetailX: Double
    let readyAtWallClock: Double
}

struct SettingsWheelReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    let scrollFrame: DriverRect
    let point: DriverPoint
    let fieldFrame: DriverRect
    let wheelSign: Int32
    let lineScroll: Double
    let ticksToReach: Int
    let ticksToClear: Int
    let clipMinY: Double
    let readyAtWallClock: Double
}

struct SettingsWheelState: TimestampedReady {
    let seq: Int
    let fieldFrame: DriverRect
    let textAtPoint: Bool
    let clipMinY: Double
    let readyAtWallClock: Double
}

/// What the app found in the window after the keyboard step (`cursor-repro-new-group-diagnosis.json`).
struct NewGroupDiagnosis: Decodable {
    struct Field: Decodable {
        let className: String
        let value: String
        let editable: Bool
        let hidden: Bool
        let alpha: Double
        let editing: Bool
        let frame: DriverRect
    }

    let sectionNames: [String]
    let firstResponder: String
    let fields: [Field]
}

struct NewGroupFieldReady: TimestampedReady {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    var fieldFrame: DriverRect
    var fieldPoint: DriverPoint
    var fieldResolved: Bool
    let fieldLabel: String
    let hasCancelKey: Bool
    let skipped: Bool
    let skipReason: String?
    let readyAtWallClock: Double
}

struct StepAck: TimestampedReady {
    let ok: Bool
    let readyAtWallClock: Double
}

struct CursorReady: Decodable {
    let pid: Int32
    let windowNumber: Int
    let windowFrame: DriverRect
    let textPoint: DriverPoint
    var sidebarRowB: DriverPoint
    var sidebarRows: [DriverPoint]
    var projectHeaders: [DriverPoint]
    let emptyChatPoints: [DriverPoint]
    let composerPoint: DriverPoint
    let readyAt: Double
    let readyAtWallClock: Double
    let threadB: String
    let rowsResolved: Bool?
    let sidebarRowBTitle: String?
    let sidebarRowTitles: [String]?
    let projectHeaderTitles: [String]?
}

struct CursorSample: Codable {
    let t: Double
    let scenario: String
    let phase: String
    let region: String
    let cursor: String
    let hotSpotX: Double
    let hotSpotY: Double
    let imageWidth: Double
    let imageHeight: Double
}

struct PhaseReport: Codable {
    let phase: String
    let sampleCounts: [String: Int]
    let transitionCounts: [String: Int]
    let totalSamples: Int
    let samples: [CursorSample]
}

struct ScenarioReport: Codable {
    let scenario: String
    let sanityPhase: String
    let textHoverIbeamFraction: Double
    let textHoverSanityPassed: Bool
    let skipped: Bool?
    let skipReason: String?
    let phases: [PhaseReport]
}

struct DriverReport: Codable {
    let startedAt: String
    let verdict: String
    let reason: String
    let scenarios: [ScenarioReport]
}

struct DriverError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class SampleState {
    private let lock = NSLock()
    private var samples: [CursorSample] = []
    private var phaseOrder: [(scenario: String, phase: String)] = []
    private var scenario = "startup"
    private var phase = "startup"
    private var transitionUntil = 0.0
    private(set) var running = true

    func setPhase(scenario: String, phase: String) {
        lock.lock()
        if self.scenario != scenario || self.phase != phase {
            phaseOrder.append((scenario, phase))
        }
        self.scenario = scenario
        self.phase = phase
        transitionUntil = 0
        lock.unlock()
    }

    func departing() {
        lock.lock()
        transitionUntil = .infinity
        lock.unlock()
    }

    func arrived() {
        lock.lock()
        transitionUntil = Date().timeIntervalSince1970 + 0.150
        lock.unlock()
    }

    func record(origin: Date, references: CursorReferences) {
        let now = Date()
        let cursor = NSCursor.currentSystem
        let classification = references.classify(cursor)
        let hotSpot = cursor?.hotSpot ?? .zero
        let imageSize = cursor?.image.size ?? .zero

        lock.lock()
        let region = now.timeIntervalSince1970 < transitionUntil ? "transition" : "steady"
        if running {
            samples.append(CursorSample(
                t: now.timeIntervalSince(origin),
                scenario: scenario,
                phase: phase,
                region: region,
                cursor: classification,
                hotSpotX: Double(hotSpot.x),
                hotSpotY: Double(hotSpot.y),
                imageWidth: Double(imageSize.width),
                imageHeight: Double(imageSize.height)
            ))
        }
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    func snapshot() -> (samples: [CursorSample], order: [(scenario: String, phase: String)]) {
        lock.lock()
        defer { lock.unlock() }
        return (samples, phaseOrder)
    }
}

private struct CursorReference {
    let hotSpot: NSPoint
    let tiff: Data?
}

private struct CursorReferences {
    let ibeam: CursorReference
    let arrow: CursorReference
    let hand: CursorReference

    init() {
        ibeam = Self.reference(NSCursor.iBeam)
        arrow = Self.reference(NSCursor.arrow)
        hand = Self.reference(NSCursor.pointingHand)
    }

    func classify(_ cursor: NSCursor?) -> String {
        guard let cursor else { return "other" }
        if matches(cursor, ibeam) { return "ibeam" }
        if matches(cursor, arrow) { return "arrow" }
        if matches(cursor, hand) { return "hand" }
        return "other"
    }

    private static func reference(_ cursor: NSCursor) -> CursorReference {
        CursorReference(hotSpot: cursor.hotSpot, tiff: cursor.image.tiffRepresentation)
    }

    private func matches(_ cursor: NSCursor, _ reference: CursorReference) -> Bool {
        guard let expected = reference.tiff, let actual = cursor.image.tiffRepresentation else { return false }
        return cursor.hotSpot == reference.hotSpot && actual == expected
    }
}

private final class CursorSampler {
    private let state = SampleState()
    private let group = DispatchGroup()
    private let references = CursorReferences()
    private var origin = Date()

    func start() {
        origin = Date()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { self.group.leave() }
            while self.state.running {
                self.state.record(origin: self.origin, references: self.references)
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
    }

    func setPhase(scenario: String, phase: String) {
        state.setPhase(scenario: scenario, phase: phase)
    }

    func departing() {
        state.departing()
    }

    func arrived() {
        state.arrived()
    }

    func stop() -> (samples: [CursorSample], order: [(scenario: String, phase: String)]) {
        state.stop()
        group.wait()
        return state.snapshot()
    }
}

private final class CursorDriver {
    let runDir: URL
    private let startedAt = Date()
    private let sampler = CursorSampler()
    private var source: CGEventSource?
    private var currentPoint = CGPoint.zero
    private var ready: CursorReady?
    private var skippedScenarios: [String: String] = [:]
    /// Scenarios whose measured target turned out to be live text, so their I-beam proves nothing.
    private var postconditionFailures: [String: String] = [:]

    init(runDir: URL) {
        self.runDir = runDir
    }

    func run() throws -> Int32 {
        guard CGPreflightPostEventAccess() else {
            throw DriverError(message: "CGPreflightPostEventAccess() is false; grant Post Event/Accessibility permission to this signed driver process")
        }
        guard let eventSource = CGEventSource(stateID: .hidSystemState) else {
            throw DriverError(message: "failed to create CGEventSource(.hidSystemState)")
        }
        source = eventSource
        releaseModifiers()
        let mouse = NSEvent.mouseLocation
        currentPoint = CGPoint(x: mouse.x, y: CGDisplayBounds(CGMainDisplayID()).height - mouse.y)

        let first = try waitForReady(named: "cursor-repro-ready.json", notBefore: startedAt.timeIntervalSince1970 - 30)
        ready = first
        log("ready", "pid=\(first.pid) window=\(first.windowNumber); points are CG global top-left coordinates")
        sampler.start()

        try runClickSwitch(ready: first)

        sampler.setPhase(scenario: "reset", phase: "reset")
        let resetAt = Date().timeIntervalSince1970
        try writeControl("reset")
        let second = try waitForReady(named: "cursor-repro-ready2.json", notBefore: resetAt - 1)
        ready = second
        log("ready2", "pid=\(second.pid) window=\(second.windowNumber)")
        try runProgrammaticSwitch(ready: second)

        // The recording that started this: the user clicked and selected reply text, then
        // switched. Native NSTextView selection tracking owns the cursor during the drag.
        sampler.setPhase(scenario: "reset", phase: "reset")
        let resetAt3 = Date().timeIntervalSince1970
        try writeControl("reset")
        let third = try waitForReady(named: "cursor-repro-ready2.json", notBefore: resetAt3 - 0.5)
        ready = third
        log("ready3", "pid=\(third.pid) window=\(third.windowNumber)")
        try runSelectSwitch(ready: third)
        // Reset back to streaming thread A so reply-flick targets live rendered reply glyphs,
        // while keeping composer-type last among the hidden-column scenarios.
        sampler.setPhase(scenario: "reset", phase: "reset")
        let resetAt4 = Date().timeIntervalSince1970
        try writeControl("reset")
        let fourth = try waitForReady(named: "cursor-repro-ready2.json", notBefore: resetAt4 - 0.5)
        ready = fourth
        log("ready4", "pid=\(fourth.pid) window=\(fourth.windowNumber)")
        try runComposerType(ready: fourth)

        // H8S sticky I-beam scenarios: popover search fields, Cmd+, over composer typing,
        // notched wheel scrolling past a Settings TextField, and keyboard-dismissed group field.
        try runThreadsPopover()
        try runModelsAddPopover()
        try runSettingsShortcut()
        try runSettingsWheel()
        try runNewGroupKeyboard()

        releaseModifiers()
        let snapshot = sampler.stop()
        let report = evaluate(snapshot: snapshot)
        try writeJSON(report, named: "cursor-driver.json")
        try writeControl("cursor-repro-done")
        return report.verdict == "PASS" ? 0 : (report.verdict == "FAIL" ? 1 : 2)
    }

    func finishAfterError() {
        releaseModifiers()
        _ = sampler.stop()
        try? writeControl("cursor-repro-done")
    }

    private func runClickSwitch(ready: CursorReady) throws {
        let scenario = "click-switch"
        sampler.setPhase(scenario: scenario, phase: "text-hover")
        try move(to: ready.textPoint.cgPoint)
        try jiggle(around: ready.textPoint.cgPoint, seconds: 1.5)

        sampler.setPhase(scenario: scenario, phase: "travel")
        try move(to: ready.sidebarRowB.cgPoint)
        try click(at: ready.sidebarRowB.cgPoint, ready: ready)
        try waitForSelection(ready.threadB)
        Thread.sleep(forTimeInterval: 1.0)
        try runInspectionPhases(scenario: scenario, ready: ready)
    }

    /// The owner's report: type in the composer, move to the thread list, and the I-beam
    /// stays over the rows, even through a click on one. Only sidebar targets are measured:
    /// the chat pane behind holds reply text.
    private func runComposerType(ready: CursorReady) throws {
        let scenario = "composer-type"
        let composer = ready.composerPoint.cgPoint
        sampler.setPhase(scenario: scenario, phase: "text-hover")
        try move(to: composer)
        try jiggle(around: composer, seconds: 1.0)
        sampler.setPhase(scenario: scenario, phase: "type")
        try postClick(at: composer, clickState: 1)
        Thread.sleep(forTimeInterval: 0.3)
        for key: CGKeyCode in [4, 14, 37, 37, 31, 49, 13, 31, 15, 37, 2] { // "hello world"
            try postKey(key)
            Thread.sleep(forTimeInterval: 0.06)
        }
        Thread.sleep(forTimeInterval: 0.3)
        // Reply flick: one .mouseMoved straight from composer onto rendered reply glyphs,
        // guarding that SwiftUI text claims preserve reply text's own I-beam.
        sampler.setPhase(scenario: scenario, phase: "reply-flick")
        try flick(to: ready.textPoint.cgPoint, hold: 0.750)
        // Restore the pointer path at the composer that the existing phases below expect.
        sampler.setPhase(scenario: scenario, phase: "composer-restore")
        try move(to: composer)
        Thread.sleep(forTimeInterval: 0.15)
        // The owner's path from the recording: a quick flick up over reply text, a pause there,
        // then a quick flick into the thread list (about 1500 px/s at 60 Hz).
        sampler.setPhase(scenario: scenario, phase: "reply-text")
        try move(to: ready.textPoint.cgPoint, step: 25, interval: 0.016)
        try jiggle(around: ready.textPoint.cgPoint, seconds: 1.0)
        for phase in ["sidebar-rows", "project-headers"] {
            sampler.setPhase(scenario: scenario, phase: phase)
            let points = phase == "sidebar-rows" ? ready.sidebarRows : ready.projectHeaders
            for point in points {
                try ensureAlive()
                try move(to: point.cgPoint, step: 25, interval: 0.016)
                try jiggle(around: point.cgPoint, seconds: 1.0)
            }
        }
        // And straight from the composer into the list, fast, without the stop over text.
        sampler.setPhase(scenario: scenario, phase: "type-2")
        try move(to: composer, step: 25, interval: 0.016)
        try postClick(at: composer, clickState: 1)
        for key: CGKeyCode in [4, 14, 37] { try postKey(key); Thread.sleep(forTimeInterval: 0.06) }
        sampler.setPhase(scenario: scenario, phase: "sidebar-rows-2")
        for point in ready.sidebarRows {
            try move(to: point.cgPoint, step: 25, interval: 0.016)
            try jiggle(around: point.cgPoint, seconds: 1.0)
        }
        // Back to the composer and clear the draft so later scenarios start clean.
        sampler.setPhase(scenario: scenario, phase: "cleanup")
        try move(to: composer)
        try postClick(at: composer, clickState: 1)
        for _ in 0..<14 { try postKey(51); Thread.sleep(forTimeInterval: 0.03) }
    }

    private func postKey(_ key: CGKeyCode) throws {
        try requireCaptureFocused()
        try requireNoHeldModifiers()
        guard let source,
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw DriverError(message: "failed to create key event \(key)")
        }
        // Set, not inherited from the HID state, so no key carries or leaves a modifier behind.
        down.flags = []
        up.flags = []
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.01)
        up.post(tap: .cghidEventTap)
        releaseModifiers()
    }

    private func postCommandKey(_ key: CGKeyCode) throws {
        try requireCaptureFocused()
        try requireNoHeldModifiers()
        guard let source,
              let flagDown = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: true),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false),
              let flagUp = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: false) else {
            throw DriverError(message: "failed to create Cmd+\(key) key event")
        }
        flagDown.type = .flagsChanged
        flagDown.flags = .maskCommand
        down.flags = .maskCommand
        up.flags = .maskCommand
        flagUp.type = .flagsChanged
        flagUp.flags = []
        flagDown.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.015)
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.020)
        up.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.015)
        flagUp.post(tap: .cghidEventTap)
        releaseModifiers()
    }

    /// Modifiers that must not be held system-wide while the driver types. Arrow keys created from
    /// the HID state carry fn and keypad flags like hardware ones; a key-up that repeats them leaves
    /// the system-wide state stuck, and every later key, the user's own included, then arrives as
    /// Globe+key (Globe+E opens Emoji & Symbols; Return stops submitting).
    private static let heldModifierMask: CGEventFlags = [
        .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskNumericPad,
    ]

    /// Posts a modifier release; it types nothing.
    func releaseModifiers() {
        guard let source,
              let event = CGEvent(keyboardEventSource: source, virtualKey: 63, keyDown: false) else { return }
        event.type = .flagsChanged
        event.flags = []
        event.post(tap: .cghidEventTap)
    }

    private func requireNoHeldModifiers() throws {
        if CGEventSource.flagsState(.hidSystemState).intersection(Self.heldModifierMask).isEmpty { return }
        releaseModifiers()
        Thread.sleep(forTimeInterval: 0.05)
        let held = CGEventSource.flagsState(.hidSystemState).intersection(Self.heldModifierMask)
        guard held.isEmpty else {
            throw DriverError(message: "blocked: safety guard: modifier flags 0x\(String(held.rawValue, radix: 16)) stay held system-wide; refusing to post a key")
        }
    }

    private func runThreadsPopover() throws {
        let scenario = "threads-popover"
        sampler.setPhase(scenario: scenario, phase: "prepare")
        let prepAt = Date().timeIntervalSince1970
        try writeControl("threads-popover-prepare")
        var buttonReady: ButtonReady = try waitForJSON(named: "cursor-repro-threads-button-ready.json", notBefore: prepAt - 0.5)
        if !buttonReady.buttonResolved {
            try resolveButtonThroughAccessibility(&buttonReady, minX: buttonReady.windowFrame.x)
        }
        log("threads-button", "resolved button at (\(Int(buttonReady.buttonPoint.x)), \(Int(buttonReady.buttonPoint.y)))")

        sampler.setPhase(scenario: scenario, phase: "open")
        try move(to: buttonReady.buttonPoint.cgPoint)
        try clickWindow(at: buttonReady.buttonPoint.cgPoint, windowNumber: buttonReady.windowNumber, pid: buttonReady.pid)
        let openAt = Date().timeIntervalSince1970
        try writeControl("threads-popover-open")
        var popoverReady: PopoverReady = try waitForJSON(named: "cursor-repro-threads-popover-ready.json", notBefore: openAt - 0.5)
        if !popoverReady.fieldResolved || !popoverReady.rowsResolved {
            try resolvePopoverThroughAccessibility(&popoverReady, scenario: scenario)
        }
        try validatePopover(popoverReady, scenario: scenario)
        log("threads-popover", "window=\(popoverReady.windowNumber) rows=\(popoverReady.rowPoints.count)")

        sampler.setPhase(scenario: scenario, phase: "field-hover")
        try move(to: popoverReady.fieldPoint.cgPoint)
        try jiggle(around: popoverReady.fieldPoint.cgPoint, seconds: 1.0)

        sampler.setPhase(scenario: scenario, phase: "popover-rows")
        for rowPoint in popoverReady.rowPoints {
            try ensureAlive()
            try move(to: rowPoint.cgPoint)
            try jiggle(around: rowPoint.cgPoint, seconds: 1.0)
        }

        try runPopoverFlick(scenario: scenario, popover: popoverReady)

        sampler.setPhase(scenario: scenario, phase: "close")
        try postKey(53)
        Thread.sleep(forTimeInterval: 0.15)
        let closeAt = Date().timeIntervalSince1970
        try writeControl("threads-popover-close")
        let _: StepAck = try waitForJSON(named: "cursor-repro-threads-popover-closed.json", notBefore: closeAt - 0.5)
    }

    private func runModelsAddPopover() throws {
        let scenario = "models-add-popover"
        sampler.setPhase(scenario: scenario, phase: "prepare")
        let prepAt = Date().timeIntervalSince1970
        try writeControl("models-popover-prepare")
        var buttonReady: ButtonReady = try waitForJSON(named: "cursor-repro-models-button-ready.json", notBefore: prepAt - 0.5)
        if buttonReady.skipped {
            let reason = buttonReady.skipReason ?? "no deterministic provider models available"
            skippedScenarios[scenario] = reason
            log("models-popover-skip", reason)
            return
        }
        if !buttonReady.buttonResolved {
            try resolveButtonThroughAccessibility(&buttonReady, minX: buttonReady.windowFrame.x + 220)
        }
        log("models-add-button", "resolved Add button at (\(Int(buttonReady.buttonPoint.x)), \(Int(buttonReady.buttonPoint.y)))")

        sampler.setPhase(scenario: scenario, phase: "open")
        try move(to: buttonReady.buttonPoint.cgPoint)
        try clickWindow(at: buttonReady.buttonPoint.cgPoint, windowNumber: buttonReady.windowNumber, pid: buttonReady.pid)
        let openAt = Date().timeIntervalSince1970
        try writeControl("models-popover-open")
        var popoverReady: PopoverReady = try waitForJSON(named: "cursor-repro-models-popover-ready.json", notBefore: openAt - 0.5)
        if !popoverReady.fieldResolved || !popoverReady.rowsResolved {
            try resolvePopoverThroughAccessibility(&popoverReady, scenario: scenario)
        }
        try validatePopover(popoverReady, scenario: scenario)
        log("models-add-popover", "window=\(popoverReady.windowNumber) rows=\(popoverReady.rowPoints.count)")

        sampler.setPhase(scenario: scenario, phase: "field-hover")
        try move(to: popoverReady.fieldPoint.cgPoint)
        try jiggle(around: popoverReady.fieldPoint.cgPoint, seconds: 1.0)

        sampler.setPhase(scenario: scenario, phase: "popover-rows")
        for rowPoint in popoverReady.rowPoints {
            try ensureAlive()
            try move(to: rowPoint.cgPoint)
            try jiggle(around: rowPoint.cgPoint, seconds: 1.0)
        }

        try runPopoverFlick(scenario: scenario, popover: popoverReady)

        sampler.setPhase(scenario: scenario, phase: "close")
        try postKey(53)
        Thread.sleep(forTimeInterval: 0.15)
        let closeAt = Date().timeIntervalSince1970
        try writeControl("models-popover-close")
        let _: StepAck = try waitForJSON(named: "cursor-repro-models-popover-closed.json", notBefore: closeAt - 0.5)
    }

    private func runSettingsShortcut() throws {
        let scenario = "settings-shortcut"
        sampler.setPhase(scenario: scenario, phase: "prepare")
        let prepAt = Date().timeIntervalSince1970
        try writeControl("settings-shortcut-prepare")
        let composerReady: ComposerReady = try waitForJSON(named: "cursor-repro-settings-composer-ready.json", notBefore: prepAt - 0.5)
        let composer = composerReady.composerPoint.cgPoint

        sampler.setPhase(scenario: scenario, phase: "text-hover")
        try move(to: composer)
        try postClick(at: composer, clickState: 1)
        Thread.sleep(forTimeInterval: 0.10)
        try postKey(0) // 'a'
        Thread.sleep(forTimeInterval: 0.05)
        try jiggle(around: composer, seconds: 1.0)

        sampler.setPhase(scenario: scenario, phase: "open-settings")
        sampler.departing()
        try postCommandKey(43) // Cmd+,
        let openAt = Date().timeIntervalSince1970
        try writeControl("settings-shortcut-open")
        var bodyReady: SettingsBodyReady = try waitForJSON(named: "cursor-repro-settings-body-ready.json", notBefore: openAt - 0.5)
        if !bodyReady.labelResolved {
            try resolveSettingsLabelThroughAccessibility(&bodyReady)
        }
        let bodyPoints = [
            bodyReady.leftMarginPoint,
            bodyReady.rowLabelPoint,
            bodyReady.lowerLeftMarginPoint,
            bodyReady.rightMarginPoint,
        ]
        log("settings-shortcut", "inspecting \(bodyPoints.count) non-text points in Settings body")

        sampler.setPhase(scenario: scenario, phase: "settings-body")
        for point in bodyPoints {
            try ensureAlive()
            try move(to: point.cgPoint)
            try jiggle(around: point.cgPoint, seconds: 1.0)
        }

        sampler.setPhase(scenario: scenario, phase: "cleanup")
        let closeAt = Date().timeIntervalSince1970
        try writeControl("settings-shortcut-close")
        let closedReady: ComposerReady = try waitForJSON(named: "cursor-repro-settings-closed.json", notBefore: closeAt - 0.5)
        let restoredComposer = closedReady.composerPoint.cgPoint
        try move(to: restoredComposer)
        try postClick(at: restoredComposer, clickState: 1)
        Thread.sleep(forTimeInterval: 0.15)
        try postKey(124) // Right arrow to guarantee caret sits after the typed character
        Thread.sleep(forTimeInterval: 0.03)
        try postKey(51)  // Delete
        Thread.sleep(forTimeInterval: 0.05)
    }

    private func runPopoverFlick(scenario: String, popover: PopoverReady) throws {
        guard let flickTarget = popover.rowPoints.last(where: { $0.y - popover.fieldPoint.y >= 120 }) else {
            throw DriverError(message: "\(scenario) has no row point at least 120pt below search field y=\(popover.fieldPoint.y)")
        }
        sampler.setPhase(scenario: scenario, phase: "field-hover-2")
        try move(to: popover.fieldPoint.cgPoint)
        Thread.sleep(forTimeInterval: 0.400)

        sampler.setPhase(scenario: scenario, phase: "popover-flick")
        try flick(to: flickTarget.cgPoint, hold: 0.800)
    }

    private func flick(to destination: CGPoint, hold: TimeInterval) throws {
        sampler.departing()
        try postMouse(type: .mouseMoved, at: destination)
        currentPoint = destination
        sampler.arrived()
        Thread.sleep(forTimeInterval: hold)
    }

    private func postDiscreteLineWheel(sign: Int32, at point: CGPoint, windowNumber: Int, pid: Int32) throws {
        guard targetWindowIsUnder(point: point, windowNumber: windowNumber, pid: pid) else {
            throw DriverError(message: "capture window \(windowNumber) of pid \(pid) is no longer under wheel point (\(Int(point.x)), \(Int(point.y)))")
        }
        try requireCaptureWindowOnTop(at: point)
        guard let source,
              let wheel = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .line,
                  wheelCount: 1,
                  wheel1: sign,
                  wheel2: 0,
                  wheel3: 0
              ) else {
            throw DriverError(message: "failed to create discrete line scrollWheel event")
        }
        wheel.location = point
        wheel.post(tap: .cghidEventTap)
    }

    private func waitForWheelState(seq: Int) throws -> SettingsWheelState {
        let stateURL = runDir.appendingPathComponent("cursor-repro-settings-wheel-state.json")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let reason = blockedReason() {
                throw DriverError(message: "capture app blocked: \(reason)")
            }
            if let data = try? Data(contentsOf: stateURL),
               let decoded = try? JSONDecoder().decode(SettingsWheelState.self, from: data),
               decoded.seq == seq {
                return decoded
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        throw DriverError(message: "timed out waiting for cursor-repro-settings-wheel-state.json seq=\(seq)")
    }

    private func runSettingsWheel() throws {
        let scenario = "settings-wheel"
        sampler.setPhase(scenario: scenario, phase: "prepare")
        let prepAt = Date().timeIntervalSince1970
        try writeControl("settings-wheel-prepare")
        let wheelReady: SettingsWheelReady = try waitForJSON(named: "cursor-repro-settings-wheel-ready.json", notBefore: prepAt - 0.5)
        guard wheelReady.wheelSign == 1 || wheelReady.wheelSign == -1 else {
            throw DriverError(message: "invalid wheelSign=\(wheelReady.wheelSign) in cursor-repro-settings-wheel-ready.json")
        }
        guard wheelReady.ticksToReach >= 1, wheelReady.ticksToClear > wheelReady.ticksToReach else {
            throw DriverError(message: "invalid tick counts ticksToReach=\(wheelReady.ticksToReach) ticksToClear=\(wheelReady.ticksToClear)")
        }
        let p = wheelReady.point.cgPoint
        log(
            "settings-wheel",
            "point=(\(Int(p.x)), \(Int(p.y))) wheelSign=\(wheelReady.wheelSign) ticksToReach=\(wheelReady.ticksToReach) ticksToClear=\(wheelReady.ticksToClear)"
        )

        try move(to: p)
        Thread.sleep(forTimeInterval: 0.15)

        var currentPhase = "wheel-approach"
        sampler.setPhase(scenario: scenario, phase: currentPhase)
        var sawFieldUnderPointer = false
        var clearedField = false
        let maxTicks = max(wheelReady.ticksToClear + 20, 40)
        let stateURL = runDir.appendingPathComponent("cursor-repro-settings-wheel-state.json")

        for tick in 1...maxTicks {
            try ensureAlive()
            let tickStart = Date()
            try? FileManager.default.removeItem(at: stateURL)
            try postDiscreteLineWheel(sign: wheelReady.wheelSign, at: p, windowNumber: wheelReady.windowNumber, pid: wheelReady.pid)
            Thread.sleep(forTimeInterval: 0.012)
            try Data("\(tick)".utf8).write(to: runDir.appendingPathComponent("settings-wheel-query"), options: .atomic)
            let state = try waitForWheelState(seq: tick)

            let fMinY = state.fieldFrame.y
            let fMaxY = state.fieldFrame.y + state.fieldFrame.height
            let underField = (fMinY <= Double(p.y) && Double(p.y) <= fMaxY) || state.textAtPoint
            let pastField = wheelReady.wheelSign < 0 ? (fMaxY < Double(p.y)) : (fMinY > Double(p.y))

            if underField {
                sawFieldUnderPointer = true
                if currentPhase != "wheel-over-field" {
                    currentPhase = "wheel-over-field"
                    sampler.setPhase(scenario: scenario, phase: currentPhase)
                    // Scrolling alone does not put the field's I-beam up under a still pointer;
                    // a hand resting on the mouse does, so nudge it before scrolling the field away.
                    try jiggle(around: p, seconds: 0.6)
                }
            } else if pastField {
                if !sawFieldUnderPointer {
                    sampler.setPhase(scenario: scenario, phase: "wheel-over-field")
                    Thread.sleep(forTimeInterval: 0.030)
                    sawFieldUnderPointer = true
                }
                let clearance = wheelReady.wheelSign < 0 ? (Double(p.y) - fMaxY) : (fMinY - Double(p.y))
                if clearance >= 12.0 && !state.textAtPoint {
                    clearedField = true
                    break
                } else if currentPhase != "wheel-clear" {
                    currentPhase = "wheel-clear"
                    sampler.setPhase(scenario: scenario, phase: currentPhase)
                }
            }

            let elapsed = Date().timeIntervalSince(tickStart)
            if elapsed < 0.060 {
                Thread.sleep(forTimeInterval: 0.060 - elapsed)
            }
        }

        guard clearedField else {
            throw DriverError(message: "settings-wheel did not clear the target TextField past P within \(maxTicks) discrete line ticks")
        }

        sampler.setPhase(scenario: scenario, phase: "wheel-still")
        sampler.arrived()
        Thread.sleep(forTimeInterval: 0.800)

        sampler.setPhase(scenario: scenario, phase: "wheel-moved")
        let movedPoint = CGPoint(x: p.x + 6, y: p.y)
        try flick(to: movedPoint, hold: 0.600)

        sampler.setPhase(scenario: scenario, phase: "close")
        let closeAt = Date().timeIntervalSince1970
        try writeControl("settings-wheel-close")
        let _: StepAck = try waitForJSON(named: "cursor-repro-settings-wheel-closed.json", notBefore: closeAt - 0.5)
    }

    private func runNewGroupKeyboard() throws {
        let scenario = "new-group-keyboard"
        sampler.setPhase(scenario: scenario, phase: "prepare")
        let prepAt = Date().timeIntervalSince1970
        try writeControl("new-group-keyboard-prepare")
        var buttonReady: ButtonReady = try waitForJSON(named: "cursor-repro-new-group-button-ready.json", notBefore: prepAt - 0.5)
        if buttonReady.skipped {
            let reason = buttonReady.skipReason ?? "New group button unavailable in Settings > Models"
            skippedScenarios[scenario] = reason
            log("new-group-keyboard-skip", reason)
            try closeNewGroupKeyboard()
            return
        }
        if !buttonReady.buttonResolved {
            do {
                try resolveButtonThroughAccessibility(&buttonReady, minX: buttonReady.windowFrame.x + 220)
            } catch {
                let reason = "could not deterministically locate New group button: \(error.localizedDescription)"
                skippedScenarios[scenario] = reason
                log("new-group-keyboard-skip", reason)
                try closeNewGroupKeyboard()
                return
            }
        }
        log("new-group-button", "resolved New group button at (\(Int(buttonReady.buttonPoint.x)), \(Int(buttonReady.buttonPoint.y)))")

        sampler.setPhase(scenario: scenario, phase: "open")
        try move(to: buttonReady.buttonPoint.cgPoint)
        try clickWindow(at: buttonReady.buttonPoint.cgPoint, windowNumber: buttonReady.windowNumber, pid: buttonReady.pid)
        let openAt = Date().timeIntervalSince1970
        try writeControl("new-group-keyboard-open")
        var fieldReady: NewGroupFieldReady = try waitForJSON(named: "cursor-repro-new-group-field-ready.json", notBefore: openAt - 0.5)
        if fieldReady.skipped {
            let reason = fieldReady.skipReason ?? "New group TextField did not appear in Settings > Models"
            skippedScenarios[scenario] = reason
            log("new-group-keyboard-skip", reason)
            try closeNewGroupKeyboard()
            return
        }
        if !fieldReady.fieldResolved {
            do {
                try resolveNewGroupFieldThroughAccessibility(&fieldReady)
            } catch {
                let reason = "could not deterministically locate New group TextField: \(error.localizedDescription)"
                skippedScenarios[scenario] = reason
                log("new-group-keyboard-skip", reason)
                try closeNewGroupKeyboard()
                return
            }
        }
        let fieldPoint = fieldReady.fieldPoint.cgPoint
        log("new-group-field", "resolved field at (\(Int(fieldPoint.x)), \(Int(fieldPoint.y))) hasCancelKey=\(fieldReady.hasCancelKey)")

        sampler.setPhase(scenario: scenario, phase: "field-hover")
        try move(to: fieldPoint)
        Thread.sleep(forTimeInterval: 0.800)
        // The field does not always take focus when it appears; click into it as a user would, so
        // the keys below reach it and Return really dismisses it.
        try clickWindow(at: fieldPoint, windowNumber: fieldReady.windowNumber, pid: fieldReady.pid)
        Thread.sleep(forTimeInterval: 0.200)

        sampler.setPhase(scenario: scenario, phase: "field-type")
        // Digits: a Pinyin or other composing input source turns letters into marked text, and
        // Return then only commits the letters, so the field would never be dismissed.
        try postKey(18) // '1'
        Thread.sleep(forTimeInterval: 0.060)
        try postKey(19) // '2'
        Thread.sleep(forTimeInterval: 0.060)
        try postKey(fieldReady.hasCancelKey ? 53 : 36) // Escape if a cancel key exists, else Return

        sampler.setPhase(scenario: scenario, phase: "after-field-still")
        sampler.arrived()
        Thread.sleep(forTimeInterval: 0.600)

        sampler.setPhase(scenario: scenario, phase: "after-field-moved")
        let movedPoint = CGPoint(x: fieldPoint.x + 6, y: fieldPoint.y)
        try flick(to: movedPoint, hold: 0.600)
        // The phase is measured only if the keyboard really took the field away; an I-beam over a
        // field still standing there is its own.

        sampler.setPhase(scenario: scenario, phase: "close")
        try closeNewGroupKeyboard()
        // The phase is measured only if the keyboard really took the field away: the typed name
        // committed and no live text field stands under the moved point (its I-beam is its own).
        let diagnosisURL = runDir.appendingPathComponent("cursor-repro-new-group-diagnosis.json")
        let failure: String?
        if let data = try? Data(contentsOf: diagnosisURL),
           let diagnosis = try? JSONDecoder().decode(NewGroupDiagnosis.self, from: data) {
            let standing = diagnosis.fields.first { !$0.hidden && $0.alpha > 0.01 && $0.frame.cgRect.contains(movedPoint) }
            if !fieldReady.hasCancelKey, !diagnosis.sectionNames.contains(where: { $0 == "12" || $0 == "\u{FF11}\u{FF12}" }) {
                failure = "the typed name did not commit (sections \(diagnosis.sectionNames), first responder \(diagnosis.firstResponder))"
            } else if let standing {
                failure = "\(standing.className) placeholder field still stands under the moved point (editing=\(standing.editing))"
            } else {
                failure = nil
            }
        } else {
            failure = "the app wrote no readable new-group diagnosis"
        }
        log("new-group-keyboard-postcondition", failure ?? "field dismissed; nothing editable under the moved point")
        if let failure { postconditionFailures[scenario] = failure }
    }

    private func closeNewGroupKeyboard() throws {
        let closeAt = Date().timeIntervalSince1970
        try writeControl("new-group-keyboard-close")
        let _: StepAck = try waitForJSON(named: "cursor-repro-new-group-closed.json", notBefore: closeAt - 0.5)
    }

    private func runSelectSwitch(ready: CursorReady) throws {
        let scenario = "select-switch"
        let text = ready.textPoint.cgPoint
        sampler.setPhase(scenario: scenario, phase: "text-hover")
        try move(to: text)
        try jiggle(around: text, seconds: 1.0)
        sampler.setPhase(scenario: scenario, phase: "select")
        // Double-click a word, then drag-select across the line.
        try postClick(at: text, clickState: 1)
        Thread.sleep(forTimeInterval: 0.08)
        try postClick(at: text, clickState: 2)
        Thread.sleep(forTimeInterval: 0.5)
        let start = text
        try move(to: start)
        try postMouse(type: .leftMouseDown, at: start, clickState: 1)
        var point = start
        for _ in 0..<20 {
            point.x += 6
            try postMouse(type: .leftMouseDragged, at: point, clickState: 1)
            Thread.sleep(forTimeInterval: 0.015)
        }
        try postMouse(type: .leftMouseUp, at: point, clickState: 1)
        currentPoint = point
        try jiggle(around: point, seconds: 0.8)
        sampler.setPhase(scenario: scenario, phase: "travel")
        try move(to: ready.sidebarRowB.cgPoint)
        try click(at: ready.sidebarRowB.cgPoint, ready: ready)
        try waitForSelection(ready.threadB)
        Thread.sleep(forTimeInterval: 1.0)
        try runInspectionPhases(scenario: scenario, ready: ready)
    }

    private func postClick(at point: CGPoint, clickState: Int64) throws {
        try postMouse(type: .leftMouseDown, at: point, clickState: clickState)
        Thread.sleep(forTimeInterval: 0.03)
        try postMouse(type: .leftMouseUp, at: point, clickState: clickState)
    }

    private func runProgrammaticSwitch(ready: CursorReady) throws {
        let scenario = "programmatic-switch"
        sampler.setPhase(scenario: scenario, phase: "text-hover")
        try move(to: ready.textPoint.cgPoint)
        try jiggle(around: ready.textPoint.cgPoint, seconds: 1.5)

        sampler.setPhase(scenario: scenario, phase: "text-after-switch")
        try writeControl("switch-programmatic")
        try waitForSelection(ready.threadB)
        try jiggle(around: ready.textPoint.cgPoint, seconds: 1.5)
        try runInspectionPhases(scenario: scenario, ready: ready)
    }

    private func runInspectionPhases(scenario: String, ready: CursorReady) throws {
        let phases = [
            ("empty-chat", ready.emptyChatPoints),
            ("sidebar-rows", ready.sidebarRows),
            ("project-headers", ready.projectHeaders),
            ("empty-chat-2", ready.emptyChatPoints),
        ]
        for (phase, points) in phases {
            sampler.setPhase(scenario: scenario, phase: phase)
            for point in points {
                try ensureAlive()
                try move(to: point.cgPoint)
                try jiggle(around: point.cgPoint, seconds: 1.0)
            }
        }
    }

    /// The app writes `selected-thread` on every switch; without thread B shown the
    /// inspection would judge the wrong chat, so a missing switch is inconclusive.
    private func waitForSelection(_ threadID: String) throws {
        let url = runDir.appendingPathComponent("selected-thread")
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(threadID) == .orderedSame {
                log("selected", threadID)
                return
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw DriverError(message: "thread B \(threadID) was not selected within 3s; inspection would be misleading")
    }

    private func move(to destination: CGPoint, step: CGFloat = 8, interval: TimeInterval = 0.010) throws {
        // Travel crosses legitimate text (the composer, replies); only arrival is judged.
        sampler.departing()
        let start = currentPoint
        let dx = destination.x - start.x
        let dy = destination.y - start.y
        let steps = max(1, Int(ceil(max(abs(dx), abs(dy)) / step)))
        for step in 1...steps {
            let fraction = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + dx * fraction, y: start.y + dy * fraction)
            try postMouse(type: .mouseMoved, at: point)
            currentPoint = point
            Thread.sleep(forTimeInterval: interval)
        }
        currentPoint = destination
        sampler.arrived()
    }

    private func jiggle(around center: CGPoint, seconds: TimeInterval) throws {
        let end = Date().addingTimeInterval(seconds)
        var toggle = false
        while Date() < end {
            let point = CGPoint(x: center.x + (toggle ? 3 : -3), y: center.y)
            try postMouse(type: .mouseMoved, at: point)
            currentPoint = point
            toggle.toggle()
            Thread.sleep(forTimeInterval: 0.010)
        }
        try postMouse(type: .mouseMoved, at: center)
        currentPoint = center
    }

    private func click(at point: CGPoint, ready: CursorReady) throws {
        guard targetIsUnder(point: point, ready: ready) else {
            throw DriverError(message: "capture window \(ready.windowNumber) of pid \(ready.pid) is no longer under the sidebar click point; refusing to click another app")
        }
        try postMouse(type: .leftMouseDown, at: point)
        Thread.sleep(forTimeInterval: 0.050)
        try postMouse(type: .leftMouseUp, at: point)
        currentPoint = point
    }

    private func postMouse(type: CGEventType, at point: CGPoint, clickState: Int64 = 1) throws {
        if type != .mouseMoved {
            try requireCaptureWindowOnTop(at: point)
        }
        guard let source,
              let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        else {
            throw DriverError(message: "failed to create \(type.rawValue) mouse event")
        }
        event.location = point
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: clickState) }
        event.post(tap: .cghidEventTap)
    }

    private func waitForReady(named name: String, notBefore: TimeInterval) throws -> CursorReady {
        let url = runDir.appendingPathComponent(name)
        log("wait-ready", "polling \(url.path) up to 60s")
        let waitDeadline = Date().addingTimeInterval(60)
        while Date() < waitDeadline {
            if let reason = blockedReason() {
                throw DriverError(message: "capture app blocked: \(reason)")
            }
            if let data = try? Data(contentsOf: url),
               var decoded = try? JSONDecoder().decode(CursorReady.self, from: data),
               decoded.readyAtWallClock >= notBefore {
                if decoded.rowsResolved == false { try resolveRowsThroughAccessibility(&decoded) }
                try validate(decoded, name: name)
                return decoded
            }
            Thread.sleep(forTimeInterval: 0.050)
        }
        throw DriverError(message: "timed out after 60s waiting for \(url.path)")
    }

    /// SwiftUI builds its accessibility tree only for an outside client, so the sidebar rows
    /// are found here by title through the system API (AXPosition is CG global top-left).
    private func resolveRowsThroughAccessibility(_ ready: inout CursorReady) throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "rows need the accessibility API but this process is not trusted")
        }
        guard let bTitle = ready.sidebarRowBTitle, let rowTitles = ready.sidebarRowTitles,
              let headerTitles = ready.projectHeaderTitles else {
            throw DriverError(message: "ready file lacks the sidebar titles needed for accessibility lookup")
        }
        let app = AXUIElementCreateApplication(ready.pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let sidebarMaxX = ready.windowFrame.x + 380
        let deadline = Date().addingTimeInterval(8)
        var lastMissing = ""
        while Date() < deadline {
            let found = scanAccessibility(app, maxX: sidebarMaxX)
            func center(_ title: String) -> DriverPoint? {
                // A row's label can carry its status first ("本轮完成、<title>").
                guard let rect = found[title]
                    ?? found.first(where: { $0.key.hasSuffix("、" + title) || $0.key.hasSuffix(", " + title) })?.value
                else { return nil }
                return DriverPoint(x: Double(rect.midX), y: Double(rect.midY))
            }
            // Thread B and both headers are required; other rows may sit below the fold or
            // in a collapsed list, so any of them that are on screen will do.
            let required = [bTitle] + headerTitles
            let missing = required.filter { center($0) == nil }
            let rows = rowTitles.compactMap { center($0) }
            if missing.isEmpty, !rows.isEmpty {
                ready.sidebarRowB = center(bTitle)!
                ready.sidebarRows = rows
                ready.projectHeaders = headerTitles.map { center($0)! }
                log("ax-rows", "resolved thread B, \(rows.count) of \(rowTitles.count) other rows and \(headerTitles.count) headers through accessibility")
                return
            }
            lastMissing = (missing + (rows.isEmpty ? rowTitles : [])).joined(separator: ", ")
                + " | sidebar texts seen: " + found.keys.sorted().prefix(40).joined(separator: " / ")
            Thread.sleep(forTimeInterval: 0.3)
        }
        throw DriverError(message: "accessibility lookup did not find: \(lastMissing)")
    }

    /// The tightest frame carrying each exact title text in the sidebar column.
    private func scanAccessibility(_ root: AXUIElement, maxX: Double) -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        var queue: [AXUIElement] = [root]
        var index = 0
        while index < queue.count, index < 20_000 {
            let element = queue[index]
            index += 1
            var frame = CGRect.null
            var positionRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
               AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let positionRef, let sizeRef {
                var point = CGPoint.zero
                var size = CGSize.zero
                AXValueGetValue(positionRef as! AXValue, .cgPoint, &point)
                AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
                frame = CGRect(origin: point, size: size)
            }
            if !frame.isNull, frame.width > 1, frame.height > 1, frame.height < 80, Double(frame.midX) < maxX {
                for attribute in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                    var value: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                          let text = value as? String, !text.isEmpty else { continue }
                    if let existing = result[text], existing.width * existing.height <= frame.width * frame.height { continue }
                    result[text] = frame
                }
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                queue.append(contentsOf: list)
            }
        }
        return result
    }

    private func validate(_ value: CursorReady, name: String) throws {
        guard (1...3).contains(value.sidebarRows.count) else {
            throw DriverError(message: "\(name) contains \(value.sidebarRows.count) sidebarRows; expected 1-3")
        }
        guard value.projectHeaders.count == 2 else {
            throw DriverError(message: "\(name) contains \(value.projectHeaders.count) projectHeaders; expected 2")
        }
        guard value.emptyChatPoints.count == 6 else {
            throw DriverError(message: "\(name) contains \(value.emptyChatPoints.count) emptyChatPoints; expected 6")
        }
    }

    private func blockedReason() -> String? {
        let url = runDir.appendingPathComponent("cursor-repro-blocked.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONDecoder().decode([String: String].self, from: data)
        else { return nil }
        return object["reason"]
    }

    private func ensureAlive() throws {
        guard let ready, kill(ready.pid, 0) == 0 else {
            throw DriverError(message: "capture app exited before the scenario finished")
        }
    }

    // MARK: Safety guards

    /// Synthetic HID events go to whichever app has keyboard focus (keys) or owns the window
    /// under the pointer (buttons, wheels). The Mac running this fixture can also be running
    /// Tivano with real chats, or the agent session driving the run, where a stray Return would
    /// send a message. So every key, button, and wheel event is posted only while the capture
    /// app owns its target, and the run stops as blocked otherwise. Pointer moves are not
    /// guarded: they only hover.
    private func requireCaptureFocused() throws {
        guard let pid = ready?.pid, kill(pid, 0) == 0 else {
            throw DriverError(message: "blocked: safety guard: no live capture app; refusing to post a key")
        }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 1)
        let deadline = Date().addingTimeInterval(2)
        var focusedPID: pid_t = -1
        while true {
            // Accessibility is queried live; NSWorkspace would need a spinning run loop to update.
            var value: CFTypeRef?
            focusedPID = -1
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
               let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                var owner: pid_t = -1
                if AXUIElementGetPid(value as! AXUIElement, &owner) == .success {
                    focusedPID = owner
                }
            }
            if focusedPID == pid { return }
            if Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let name = NSRunningApplication(processIdentifier: focusedPID)?.localizedName ?? "unknown"
        throw DriverError(message: "blocked: safety guard: keyboard focus is \(name) pid \(focusedPID), not capture pid \(pid); refusing to post a key")
    }

    private func requireCaptureWindowOnTop(at point: CGPoint) throws {
        guard let pid = ready?.pid, kill(pid, 0) == 0 else {
            throw DriverError(message: "blocked: safety guard: no live capture app; refusing to post a click or wheel")
        }
        let where_ = "(\(Int(point.x)), \(Int(point.y)))"
        // Accessibility hit testing routes like a click does, through click-through overlays.
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 1)
        let deadline = Date().addingTimeInterval(2)
        var hitPID: pid_t = -1
        while true {
            var element: AXUIElement?
            hitPID = -1
            if AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
               let element {
                var owner: pid_t = -1
                if AXUIElementGetPid(element, &owner) == .success { hitPID = owner }
            }
            if hitPID == pid || Date() >= deadline { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard hitPID == pid else {
            let name = NSRunningApplication(processIdentifier: hitPID)?.localizedName ?? "unknown"
            throw DriverError(message: "blocked: safety guard: accessibility hit test at \(where_) is \(name) pid \(hitPID), not capture pid \(pid); refusing to post a click or wheel")
        }
        // The window order must agree: the first visible window under the point is the capture
        // app's. The Dock's full-display overlay passes clicks through everywhere but the Dock
        // itself, which the hit test above has already ruled out, so it is the only one skipped.
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            throw DriverError(message: "blocked: safety guard: window list unavailable; refusing to post a click or wheel")
        }
        var displayID = CGDirectDisplayID()
        var displayCount: UInt32 = 0
        let display = CGGetDisplaysWithPoint(point, 1, &displayID, &displayCount) == .success && displayCount > 0
            ? CGDisplayBounds(displayID) : CGRect.null
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        for info in windows {
            guard let layer = info[kCGWindowLayer as String] as? Int, (0..<1000).contains(layer),
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0.01,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point)
            else { continue }
            let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
            if owner == pid { return }
            if layer == dockLevel, bounds == display,
               NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.dock" {
                continue
            }
            let name = info[kCGWindowOwnerName as String] as? String ?? "unknown"
            throw DriverError(message: "blocked: safety guard: topmost window at \(where_) belongs to \(name) pid \(owner) (layer \(layer)), not capture pid \(pid); refusing to post a click or wheel")
        }
        throw DriverError(message: "blocked: safety guard: no window under \(where_); refusing to post a click or wheel")
    }

    private func targetIsUnder(point: CGPoint, ready: CursorReady) -> Bool {
        targetWindowIsUnder(point: point, windowNumber: ready.windowNumber, pid: ready.pid)
    }

    private func targetWindowIsUnder(point: CGPoint, windowNumber: Int, pid: Int32) -> Bool {
        guard kill(pid, 0) == 0,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        for info in windows {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point)
            else { continue }
            return (info[kCGWindowNumber as String] as? Int) == windowNumber
                && (info[kCGWindowOwnerPID as String] as? Int32) == pid
        }
        return false
    }

    private func clickWindow(at point: CGPoint, windowNumber: Int, pid: Int32) throws {
        guard targetWindowIsUnder(point: point, windowNumber: windowNumber, pid: pid) else {
            throw DriverError(message: "capture window \(windowNumber) of pid \(pid) is no longer under click point (\(Int(point.x)), \(Int(point.y))); refusing to click another app")
        }
        try postMouse(type: .leftMouseDown, at: point)
        Thread.sleep(forTimeInterval: 0.050)
        try postMouse(type: .leftMouseUp, at: point)
        currentPoint = point
    }

    private func waitForJSON<Value: TimestampedReady>(named name: String, notBefore: TimeInterval) throws -> Value {
        let url = runDir.appendingPathComponent(name)
        log("wait-ready", "polling \(url.path) up to 60s")
        let waitDeadline = Date().addingTimeInterval(60)
        while Date() < waitDeadline {
            if let reason = blockedReason() {
                throw DriverError(message: "capture app blocked: \(reason)")
            }
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(Value.self, from: data),
               decoded.readyAtWallClock >= notBefore {
                return decoded
            }
            Thread.sleep(forTimeInterval: 0.050)
        }
        throw DriverError(message: "timed out after 60s waiting for \(url.path)")
    }

    private struct AXScannedElement {
        let role: String?
        let texts: [String]
        let frame: CGRect
    }

    private func scanAXTree(_ root: AXUIElement) -> [AXScannedElement] {
        var elements: [AXScannedElement] = []
        var queue: [AXUIElement] = [root]
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            for win in windows where !queue.contains(where: { CFEqual($0, win) }) {
                queue.append(win)
            }
        }
        var index = 0
        while index < queue.count, index < 30_000 {
            let element = queue[index]
            let isRoot = index == 0
            index += 1
            var frame = CGRect.null
            var positionRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
               AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let positionRef, let sizeRef {
                var point = CGPoint.zero
                var size = CGSize.zero
                AXValueGetValue(positionRef as! AXValue, .cgPoint, &point)
                AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
                frame = CGRect(origin: point, size: size)
            }
            var roleText: String?
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success {
                roleText = roleRef as? String
            }
            if !frame.isNull, frame.width > 1, frame.height > 1 {
                var texts: [String] = []
                for attribute in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
                    var value: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                       let text = value as? String, !text.isEmpty, !texts.contains(text) {
                        texts.append(text)
                    }
                }
                elements.append(AXScannedElement(role: roleText, texts: texts, frame: frame))
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                if isRoot {
                    for child in list where !queue.contains(where: { CFEqual($0, child) }) {
                        queue.append(child)
                    }
                } else {
                    queue.append(contentsOf: list)
                }
            }
        }
        return elements
    }

    private func resolveButtonThroughAccessibility(_ ready: inout ButtonReady, minX: Double) throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "button lookup needs accessibility trust")
        }
        let app = AXUIElementCreateApplication(ready.pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let windowBounds = ready.windowFrame.cgRect.insetBy(dx: -8, dy: -8)
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let elements = scanAXTree(app).filter {
                windowBounds.intersects($0.frame)
                    && Double($0.frame.midX) >= minX
                    && $0.frame.height < 80
            }
            let buttonMatches = elements.filter {
                $0.role == (kAXButtonRole as String)
                    && ($0.texts.contains(ready.buttonTitle) || $0.texts.contains(where: { $0.contains(ready.buttonTitle) }))
            }
            let anyMatches = elements.filter {
                $0.texts.contains(ready.buttonTitle) || $0.texts.contains(where: { $0.contains(ready.buttonTitle) })
            }
            if let match = (buttonMatches.isEmpty ? anyMatches : buttonMatches)
                .min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                ready.buttonPoint = DriverPoint(x: Double(match.frame.midX), y: Double(match.frame.midY))
                ready.buttonResolved = true
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw DriverError(message: "accessibility lookup did not find button '\(ready.buttonTitle)'")
    }

    private func resolvePopoverThroughAccessibility(_ popover: inout PopoverReady, scenario: String) throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "\(scenario) popover lookup needs accessibility trust")
        }
        let app = AXUIElementCreateApplication(popover.pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let bounds = popover.popoverFrame.cgRect.insetBy(dx: -12, dy: -12)
        let deadline = Date().addingTimeInterval(8)
        var lastSeen = ""
        while Date() < deadline {
            let elements = scanAXTree(app).filter {
                bounds.intersects($0.frame) && $0.frame.width <= bounds.width + 20
            }
            if !popover.fieldResolved {
                if let field = elements
                    .filter({ ($0.role == (kAXTextFieldRole as String) || $0.role == "AXSearchField") && $0.frame.width > 60 })
                    .min(by: { $0.frame.midY < $1.frame.midY }) {
                    popover.fieldPoint = DriverPoint(x: Double(field.frame.midX), y: Double(field.frame.midY))
                    popover.fieldResolved = true
                }
            }
            if popover.fieldResolved, !popover.rowsResolved {
                let minRowY = CGFloat(popover.fieldPoint.y + 16)
                var rowRects: [CGRect] = []
                for title in popover.rowTitles {
                    let candidates = elements.filter { element in
                        element.frame.midY > minRowY
                            && element.frame.height >= 16
                            && element.frame.height < 64
                            && (element.texts.contains(title)
                                || element.texts.contains(where: { $0.hasSuffix("、" + title) || $0.hasSuffix(", " + title) || $0.contains(title) }))
                    }
                    guard let best = candidates.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                        continue
                    }
                    if !rowRects.contains(where: { abs($0.midY - best.frame.midY) < 14 }) {
                        rowRects.append(best.frame)
                    }
                }
                if rowRects.count < 3 || !rowRects.contains(where: { Double($0.midY) - popover.fieldPoint.y >= 120 }) {
                    let buttonRows = elements
                        .filter {
                            $0.role == (kAXButtonRole as String)
                                && $0.frame.midY > CGFloat(popover.fieldPoint.y + 20)
                                && $0.frame.width >= 100
                                && $0.frame.height >= 20
                                && $0.frame.height <= 48
                        }
                        .sorted { $0.frame.midY < $1.frame.midY }
                    for row in buttonRows where !rowRects.contains(where: { abs($0.midY - row.frame.midY) < 18 }) {
                        rowRects.append(row.frame)
                    }
                }
                rowRects.sort { $0.midY < $1.midY }
                if rowRects.count >= 3, rowRects.contains(where: { Double($0.midY) - popover.fieldPoint.y >= 120 }) {
                    let targetX = min(
                        max(popover.fieldPoint.x, popover.popoverFrame.x + 36),
                        popover.popoverFrame.x + popover.popoverFrame.width - 36
                    )
                    var selectedRects = Array(rowRects.prefix(5))
                    if !selectedRects.contains(where: { Double($0.midY) - popover.fieldPoint.y >= 120 }),
                       let deep = rowRects.last(where: { Double($0.midY) - popover.fieldPoint.y >= 120 }) {
                        selectedRects.append(deep)
                    }
                    popover.rowPoints = selectedRects.map {
                        DriverPoint(x: targetX, y: Double($0.midY))
                    }
                    popover.rowsResolved = true
                    log("ax-popover", "\(scenario): resolved \(popover.rowPoints.count) rows below field")
                    return
                }
            }
            if popover.fieldResolved, popover.rowsResolved {
                return
            }
            let texts = elements.flatMap(\.texts)
            lastSeen = "fieldResolved=\(popover.fieldResolved) elements=\(elements.count) texts=\(texts.prefix(25).joined(separator: " / "))"
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw DriverError(message: "\(scenario) accessibility lookup failed: \(lastSeen)")
    }

    private func validatePopover(_ popover: PopoverReady, scenario: String) throws {
        guard popover.fieldResolved else {
            throw DriverError(message: "\(scenario) search field point was not resolved")
        }
        guard popover.rowPoints.count >= 3 else {
            throw DriverError(message: "\(scenario) resolved \(popover.rowPoints.count) popover rows; expected >= 3")
        }
        for row in popover.rowPoints where row.y <= popover.fieldPoint.y {
            throw DriverError(message: "\(scenario) row point y=\(row.y) is not below search field y=\(popover.fieldPoint.y)")
        }
        guard popover.rowPoints.contains(where: { $0.y - popover.fieldPoint.y >= 120 }) else {
            throw DriverError(message: "\(scenario) has no popover row point at least 120pt below search field y=\(popover.fieldPoint.y)")
        }
    }

    private func resolveNewGroupFieldThroughAccessibility(_ fieldReady: inout NewGroupFieldReady) throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "New group field lookup needs accessibility trust")
        }
        let app = AXUIElementCreateApplication(fieldReady.pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let windowBounds = fieldReady.windowFrame.cgRect
        let minX = fieldReady.windowFrame.x + 360
        let maxY = fieldReady.windowFrame.y + 420
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            let elements = scanAXTree(app).filter {
                windowBounds.intersects($0.frame)
                    && Double($0.frame.midX) >= minX
                    && Double($0.frame.midY) <= maxY
                    && $0.frame.width > 20
                    && $0.frame.height >= 10
                    && $0.frame.height < 60
            }
            let labeled = elements.filter {
                $0.role == (kAXTextFieldRole as String)
                    && ($0.texts.contains(fieldReady.fieldLabel) || $0.texts.contains("Group name") || $0.texts.contains("New group"))
            }
            let anyField = elements.filter { $0.role == (kAXTextFieldRole as String) }
            if let match = (labeled.isEmpty ? anyField : labeled)
                .min(by: { $0.frame.midY < $1.frame.midY }) {
                fieldReady.fieldFrame = DriverRect(
                    x: Double(match.frame.minX),
                    y: Double(match.frame.minY),
                    width: Double(match.frame.width),
                    height: Double(match.frame.height)
                )
                let targetX = Double(match.frame.minX) + min(24.0, max(8.0, Double(match.frame.width) * 0.35))
                fieldReady.fieldPoint = DriverPoint(x: targetX, y: Double(match.frame.midY))
                fieldReady.fieldResolved = true
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw DriverError(message: "accessibility lookup did not find New group TextField")
    }

    private func resolveSettingsLabelThroughAccessibility(_ body: inout SettingsBodyReady) throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(message: "Settings label lookup needs accessibility trust")
        }
        let app = AXUIElementCreateApplication(body.pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let windowBounds = body.windowFrame.cgRect
        let maxX = body.windowFrame.x + body.windowFrame.width - 140
        let minY = body.windowFrame.y + 80
        let maxY = body.windowFrame.y + body.windowFrame.height - 80
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let elements = scanAXTree(app).filter {
                windowBounds.intersects($0.frame)
                    && Double($0.frame.midX) >= body.minDetailX
                    && Double($0.frame.midX) <= maxX
                    && Double($0.frame.midY) >= minY
                    && Double($0.frame.midY) <= maxY
                    && $0.frame.height < 60
            }
            for title in body.labelTitles {
                let staticMatches = elements.filter { $0.role == (kAXStaticTextRole as String) && $0.texts.contains(title) }
                let anyMatches = elements.filter { $0.texts.contains(title) }
                if let match = (staticMatches.isEmpty ? anyMatches : staticMatches)
                    .min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                    body.rowLabelPoint = DriverPoint(x: Double(match.frame.midX), y: Double(match.frame.midY))
                    body.labelResolved = true
                    log("ax-settings", "resolved Settings row label '\(title)' at (\(Int(body.rowLabelPoint.x)), \(Int(body.rowLabelPoint.y)))")
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw DriverError(message: "accessibility lookup did not find any Settings row label in \(body.labelTitles)")
    }

    private enum SanityRule {
        case steadyFractionAtLeast(Double)
        case atLeastOneSample
    }

    private func evaluate(snapshot: (samples: [CursorSample], order: [(scenario: String, phase: String)])) -> DriverReport {
        var scenarioReports: [ScenarioReport] = []
        var sanityPassed = true
        var hoverSanityFailed = false
        var wheelSanityFailed = false
        var failureCount = 0
        var failingScenarios: [String] = []
        var inconclusiveScenarios: [String] = []
        var replyFlickFailed = false
        var replyFlickDetail = ""
        let measuredPhases = Set([
            "empty-chat",
            "sidebar-rows",
            "project-headers",
            "empty-chat-2",
            "sidebar-rows-2",
            "popover-rows",
            "popover-flick",
            "settings-body",
            "wheel-still",
            "wheel-moved",
            "after-field-moved",
        ])
        let scenarioSpecs: [(name: String, sanityPhase: String, rule: SanityRule)] = [
            ("composer-type", "text-hover", .steadyFractionAtLeast(0.50)),
            ("click-switch", "text-hover", .steadyFractionAtLeast(0.50)),
            ("programmatic-switch", "text-hover", .steadyFractionAtLeast(0.50)),
            ("select-switch", "text-hover", .steadyFractionAtLeast(0.50)),
            ("threads-popover", "field-hover", .steadyFractionAtLeast(0.50)),
            ("models-add-popover", "field-hover", .steadyFractionAtLeast(0.50)),
            ("settings-shortcut", "text-hover", .steadyFractionAtLeast(0.50)),
            ("settings-wheel", "wheel-over-field", .atLeastOneSample),
            ("new-group-keyboard", "field-hover", .steadyFractionAtLeast(0.50)),
        ]

        for spec in scenarioSpecs {
            let scenario = spec.name
            if let skipReason = skippedScenarios[scenario] {
                print("[\(scenario)] skipped reason=\(skipReason)")
                fflush(stdout)
                scenarioReports.append(ScenarioReport(
                    scenario: scenario,
                    sanityPhase: spec.sanityPhase,
                    textHoverIbeamFraction: 0,
                    textHoverSanityPassed: true,
                    skipped: true,
                    skipReason: skipReason,
                    phases: []
                ))
                continue
            }

            let scenarioSamples = snapshot.samples.filter { $0.scenario == scenario }
            let fraction: Double
            let scenarioSanity: Bool
            switch spec.rule {
            case .steadyFractionAtLeast(let minimum):
                let hover = scenarioSamples.filter { $0.phase == spec.sanityPhase && $0.region == "steady" }
                let hoverIbeam = hover.filter { $0.cursor == "ibeam" }.count
                fraction = hover.isEmpty ? 0 : Double(hoverIbeam) / Double(hover.count)
                scenarioSanity = fraction >= minimum
                if !scenarioSanity { hoverSanityFailed = true }
            case .atLeastOneSample:
                let overField = scenarioSamples.filter { $0.phase == spec.sanityPhase }
                let overFieldIbeam = overField.filter { $0.cursor == "ibeam" }.count
                fraction = overField.isEmpty ? 0 : Double(overFieldIbeam) / Double(overField.count)
                scenarioSanity = overFieldIbeam >= 1
                if !scenarioSanity { wheelSanityFailed = true }
            }
            let postconditionFailure = postconditionFailures[scenario]
            if let postconditionFailure {
                print("[\(scenario)] postcondition failed: \(postconditionFailure); measured phases are not counted")
                fflush(stdout)
            }
            let scenarioUsable = scenarioSanity && postconditionFailure == nil
            sanityPassed = sanityPassed && scenarioUsable
            if !scenarioUsable { inconclusiveScenarios.append(scenario) }

            var seenPhases = Set<String>()
            let orderedPhases = snapshot.order
                .filter { $0.scenario == scenario }
                .map(\.phase)
                .filter { seenPhases.insert($0).inserted }
            var phaseReports: [PhaseReport] = []
            for phase in orderedPhases {
                let samples = scenarioSamples.filter { $0.phase == phase }
                let steady = samples.filter { $0.region == "steady" }
                let transition = samples.filter { $0.region == "transition" }
                let counts = countsByCursor(steady)
                let transitionCounts = countsByCursor(transition)
                let measuredIbeam = measuredPhases.contains(phase) && postconditionFailures[scenario] == nil
                    ? counts["ibeam", default: 0] : 0
                failureCount += measuredIbeam
                if measuredIbeam > 0, !failingScenarios.contains(scenario) { failingScenarios.append(scenario) }
                var noteSuffix = ""
                if scenario == "composer-type", phase == "reply-flick" {
                    let ibeamCount = counts["ibeam", default: 0]
                    let replyFraction = steady.isEmpty ? 0.0 : Double(ibeamCount) / Double(steady.count)
                    let passed = !steady.isEmpty && replyFraction >= 0.80
                    noteSuffix = String(format: " invertedIbeamFraction=%.2f invertedPass=%@", replyFraction, passed ? "true" : "false")
                    if !passed {
                        replyFlickFailed = true
                        replyFlickDetail = "\(ibeamCount)/\(steady.count)"
                    }
                }
                printSummary(
                    scenario: scenario,
                    phase: phase,
                    total: samples.count,
                    counts: counts,
                    transitionCounts: transitionCounts,
                    measuredIbeam: measuredIbeam,
                    suffix: noteSuffix
                )
                phaseReports.append(PhaseReport(
                    phase: phase,
                    sampleCounts: counts,
                    transitionCounts: transitionCounts,
                    totalSamples: samples.count,
                    samples: samples
                ))
            }
            scenarioReports.append(ScenarioReport(
                scenario: scenario,
                sanityPhase: spec.sanityPhase,
                textHoverIbeamFraction: fraction,
                textHoverSanityPassed: scenarioSanity,
                skipped: nil,
                skipReason: nil,
                phases: phaseReports
            ))
        }

        let verdict: String
        var reason: String
        var inconclusiveParts: [String] = []
        if hoverSanityFailed {
            inconclusiveParts.append("a text-hover or field-hover sanity phase recorded fewer than 50% I-beam samples; cursor detection or text targeting is broken")
        }
        if wheelSanityFailed {
            inconclusiveParts.append("settings-wheel wheel-over-field recorded no I-beam samples; the system never put up the I-beam over the field")
        }
        for (scenario, failure) in postconditionFailures.sorted(by: { $0.key < $1.key }) {
            inconclusiveParts.append("\(scenario) postcondition: \(failure)")
        }
        let inconclusiveReason = inconclusiveParts.joined(separator: "; ")
        // A steady I-beam over non-text is the bug whatever else happened in the run, so a failure
        // outranks another scenario's unmet precondition; that one is still named in the reason.
        if failureCount > 0 || replyFlickFailed {
            verdict = "FAIL"
            if replyFlickFailed && failureCount == 0 {
                reason = "reply text lost its I-beam (\(replyFlickDetail) steady I-beam samples in reply-flick, expected >= 80%)"
            } else if failureCount > 0 && !replyFlickFailed {
                reason = "\(failureCount) steady I-beam samples occurred in measured non-text phases of \(failingScenarios.joined(separator: ", "))"
            } else {
                reason = "reply text lost its I-beam (\(replyFlickDetail) steady I-beam samples in reply-flick); and \(failureCount) steady I-beam samples occurred in measured non-text phases of \(failingScenarios.joined(separator: ", "))"
            }
            if !sanityPassed {
                reason += "; also inconclusive in \(inconclusiveScenarios.joined(separator: ", ")): \(inconclusiveReason)"
            }
        } else if !sanityPassed {
            verdict = "INCONCLUSIVE"
            reason = "\(inconclusiveScenarios.joined(separator: ", ")): \(inconclusiveReason)"
        } else {
            verdict = "PASS"
            reason = "all sanity checks passed, reply-flick kept >= 80% I-beam, and no steady I-beam occurred in a measured non-text phase"
        }
        log("verdict", "\(verdict): \(reason)")
        return DriverReport(
            startedAt: ISO8601DateFormatter().string(from: startedAt),
            verdict: verdict,
            reason: reason,
            scenarios: scenarioReports
        )
    }

    private func countsByCursor(_ samples: [CursorSample]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for sample in samples { counts[sample.cursor, default: 0] += 1 }
        return counts
    }

    private func printSummary(
        scenario: String,
        phase: String,
        total: Int,
        counts: [String: Int],
        transitionCounts: [String: Int],
        measuredIbeam: Int,
        suffix: String = ""
    ) {
        let steadyText = counts.keys.sorted().map { "\($0):\(counts[$0] ?? 0)" }.joined(separator: ",")
        let transitionText = transitionCounts.keys.sorted().map { "\($0):\(transitionCounts[$0] ?? 0)" }.joined(separator: ",")
        print("[\(scenario)] \(phase) samples=\(total) steady={\(steadyText)} transition={\(transitionText)} measuredIbeam=\(measuredIbeam)\(suffix)")
        fflush(stdout)
    }

    private func writeControl(_ name: String) throws {
        try Data().write(to: runDir.appendingPathComponent(name), options: .atomic)
    }

    private func writeJSON<Value: Encodable>(_ value: Value, named name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: runDir.appendingPathComponent(name), options: .atomic)
    }

    private func log(_ stage: String, _ detail: String = "") {
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("[\(ISO8601DateFormatter().string(from: Date()))] \(stage)\(suffix)")
        fflush(stdout)
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: cursor_driver <run-dir>\n", stderr)
    exit(2)
}

_ = NSApplication.shared
let runDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
private let driver = CursorDriver(runDir: runDir)
do {
    let result = try driver.run()
    exit(result)
} catch {
    fputs("ERROR: \(error.localizedDescription)\n", stderr)
    fflush(stderr)
    driver.finishAfterError()
    exit(2)
}
