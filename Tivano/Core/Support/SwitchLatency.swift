import Foundation
import os

/// Logs how long the main thread stays busy after a thread is selected, in every edition:
/// the span from the selection to the run loop's next sleep (what the click waits on), then
/// the busy total over the following second, with which path the switch took. Release lines
/// carry no titles or chat content, only short chat IDs. Archiving a thread opens a window
/// too, folding any neighbor switch inside it into the same label. Read with
/// `log show --predicate 'subsystem == "dev.tivano.Tivano" && category == "switch"'`.
/// Each switch or archive is also a point of interest, so an Instruments trace can be cut at it.
@MainActor
enum SwitchLatency {
    private static let log = Logger(subsystem: "dev.tivano.Tivano", category: "switch")
    private static let pointsOfInterest = OSLog(subsystem: "dev.tivano.Tivano", category: .pointsOfInterest)
    /// Only Dev and Preview include thread titles in switch logs; Release logs short IDs instead.
    static let showsTitles = AppInfo.isDevelopment || AppInfo.isPreview
    private static var switchStart: CFAbsoluteTime = 0
    private static var busySince: CFAbsoluteTime = 0
    private static var firstSpan: Double?
    private static var busyTotal: Double = 0
    private static var currentLabel = ""
    private static var targetRunning = false
    private static var runningCount = 0
    private static var columnBranch: String?
    private static var columnMS: String?
    private static var stackRebuildCount = 0
    private static var stackRebuildReasons: [String] = []
    private static var stackRebuildMaxRows = 0
    private static var actionOpen = false
    /// The switch whose one-second window a pending deadline belongs to.
    private static var windowToken = 0
    private static var observer: CFRunLoopObserver?

    static var isActive: Bool { observer != nil }

    static func ms(_ duration: Duration) -> String {
        let components = duration.components
        let value = Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }

    static func label(_ id: UUID?, title: @autoclosure () -> String?) -> String {
        if showsTitles {
            return String((title() ?? "none").prefix(24))
        }
        return id.map { "chat-" + $0.uuidString.prefix(8).lowercased() } ?? "none"
    }

    static func start() {
        guard observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting {
                busySince = now
                return
            }
            guard switchStart > 0 else { return }
            accrue(until: now)
            if now - switchStart >= 1 {
                emitSummary("in 1 s")
                switchStart = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// Adds the busy span ending `now` to the current switch, cut at its one-second window: a
    /// run loop that sleeps past the window must not bring later, unrelated work into the
    /// "in 1 s" total. The first span stays whole, since a click blocked past a second is
    /// exactly what the line is for.
    private static func accrue(until now: CFAbsoluteTime) {
        let start = max(busySince, switchStart)
        let deadline = switchStart + 1
        if firstSpan == nil { firstSpan = (now - start) * 1000 }
        if start < deadline { busyTotal += (min(now, deadline) - start) * 1000 }
    }

    /// Ends the window at its deadline when the run loop would otherwise sleep through it, so
    /// the last switch before the app goes idle still gets its line, on time. Fires inside a
    /// busy span (the run loop woke to run it), which is accrued up to the deadline.
    private static func closeWindow(_ token: Int) {
        guard token == windowToken, switchStart > 0 else { return }
        accrue(until: CFAbsoluteTimeGetCurrent())
        emitSummary("in 1 s")
        switchStart = 0
    }

    /// A content-free line beside the switch timings.
    static func note(_ message: String) {
        guard observer != nil else { return }
        log.notice("\(message, privacy: .public)")
    }

    /// The selection just changed: the next spans are its cost.
    static func noteSwitch(to id: UUID?, title: @autoclosure () -> String?, targetRunning: Bool, runningCount: Int) {
        guard observer != nil else { return }
        let nextLabel = label(id, title: title())
        if actionOpen {
            currentLabel = String((currentLabel + " → " + nextLabel).prefix(64))
            Self.targetRunning = targetRunning
            Self.runningCount = runningCount
            return
        }
        if switchStart > 0 { emitSummary("before the next switch") }
        os_signpost(.event, log: pointsOfInterest, name: "switch", "%{public}s", nextLabel)
        resetSwitch(label: nextLabel, targetRunning: targetRunning, runningCount: runningCount)
    }

    static func noteColumn(_ id: UUID, title: @autoclosure () -> String?, branch: String, elapsed: Duration) {
        guard observer != nil else { return }
        let entryLabel = label(id, title: title())
        let elapsedMS = ms(elapsed)
        columnBranch = branch
        columnMS = elapsedMS
        log.notice("column \(entryLabel, privacy: .public): \(branch, privacy: .public) in \(elapsedMS, privacy: .public) ms")
    }

    static func notePrebuilt(_ id: UUID, title: @autoclosure () -> String?, elapsed: Duration) {
        guard observer != nil else { return }
        let entryLabel = label(id, title: title())
        let elapsedMS = ms(elapsed)
        log.notice("prebuilt \(entryLabel, privacy: .public) in \(elapsedMS, privacy: .public) ms")
    }

    static func noteStackRebuild(reason: String, rows: Int) {
        guard observer != nil else { return }
        stackRebuildCount += 1
        if !stackRebuildReasons.contains(reason) {
            stackRebuildReasons.append(reason)
        }
        if rows > stackRebuildMaxRows {
            stackRebuildMaxRows = rows
        }
    }

    static func beginAction(_ kind: String, id: UUID?, title: @autoclosure () -> String?) {
        guard observer != nil else { return }
        if switchStart > 0 { emitSummary("before the next switch") }
        let actionLabel = String((kind + " " + label(id, title: title())).prefix(40))
        os_signpost(.event, log: pointsOfInterest, name: "archive", "%{public}s", actionLabel)
        resetSwitch(label: actionLabel, targetRunning: false, runningCount: 0)
        actionOpen = true
    }

    static func endAction() {
        actionOpen = false
    }

    private static func resetSwitch(label: String, targetRunning: Bool, runningCount: Int) {
        windowToken &+= 1
        let token = windowToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated { closeWindow(token) }
        }
        switchStart = CFAbsoluteTimeGetCurrent()
        busySince = switchStart
        firstSpan = nil
        busyTotal = 0
        currentLabel = label
        Self.targetRunning = targetRunning
        Self.runningCount = runningCount
        columnBranch = nil
        columnMS = nil
        stackRebuildCount = 0
        stackRebuildReasons.removeAll(keepingCapacity: true)
        stackRebuildMaxRows = 0
    }

    private static func emitSummary(_ horizon: String) {
        let blocked = Int(firstSpan ?? 0)
        let busy = Int(busyTotal)
        let branch = columnBranch ?? "none"
        let elapsed = columnMS ?? "-"
        let running = targetRunning ? "yes" : "no"
        let rebuilds = stackRebuildCount > 0
            ? " (\(stackRebuildReasons.joined(separator: "+")), rows max \(stackRebuildMaxRows))"
            : ""
        log.notice("switch to \(currentLabel, privacy: .public): blocked \(blocked) ms, busy \(busy) ms \(horizon, privacy: .public); column \(branch, privacy: .public) \(elapsed, privacy: .public) ms; target running \(running, privacy: .public); running chats \(runningCount); stack rebuilds \(stackRebuildCount)\(rebuilds, privacy: .public)")
    }
}
