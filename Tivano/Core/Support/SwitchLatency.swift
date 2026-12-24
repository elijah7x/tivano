import Darwin
import Foundation
import os

/// Logs how long the main thread stays busy after a thread is selected, in every edition:
/// the span from the selection to the run loop's next sleep (what the click waits on), then
/// the busy total over the following second, with which path the switch took. Release lines
/// carry no titles or chat content, only short chat IDs. Archiving a thread opens a window
/// too, folding any neighbor switch inside it into the same label. Read with
/// `log show --predicate 'subsystem == "dev.tivano.Tivano" && category == "switch"'`.
/// The line ends with the process's memory footprint, the pages it decompressed and read back
/// during the window (a slow switch in a swapped-out app shows there) and its live runtimes.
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
    /// Nil for a window opened by an archive, which counts no runtimes.
    private static var liveRuntimes: Int?
    private static var memoryAtStart: MemorySample?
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
    static func noteSwitch(to id: UUID?, title: @autoclosure () -> String?, targetRunning: Bool, runningCount: Int, liveRuntimes: Int) {
        guard observer != nil else { return }
        let nextLabel = label(id, title: title())
        if actionOpen {
            currentLabel = String((currentLabel + " → " + nextLabel).prefix(64))
            Self.targetRunning = targetRunning
            Self.runningCount = runningCount
            Self.liveRuntimes = liveRuntimes
            return
        }
        if switchStart > 0 { emitSummary("before the next switch") }
        os_signpost(.event, log: pointsOfInterest, name: "switch", "%{public}s", nextLabel)
        resetSwitch(label: nextLabel, targetRunning: targetRunning, runningCount: runningCount, liveRuntimes: liveRuntimes)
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
        resetSwitch(label: actionLabel, targetRunning: false, runningCount: 0, liveRuntimes: nil)
        actionOpen = true
    }

    static func endAction() {
        actionOpen = false
    }

    private static func resetSwitch(label: String, targetRunning: Bool, runningCount: Int, liveRuntimes: Int?) {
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
        Self.liveRuntimes = liveRuntimes
        memoryAtStart = sampleMemory()
        columnBranch = nil
        columnMS = nil
        stackRebuildCount = 0
        stackRebuildReasons.removeAll(keepingCapacity: true)
        stackRebuildMaxRows = 0
    }

    private struct MemorySample {
        let footprint: UInt64
        let decompressions: Int32
        let pageins: Int32
    }

    /// Two `task_info` calls about this process: no walk of its memory.
    private static func sampleMemory() -> MemorySample? {
        // A send right on the task port comes with each trap, and is given back below.
        let task = task_self_trap()
        defer { mach_port_deallocate(task, task) }
        var memory = task_vm_info_data_t()
        var memoryCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let memoryResult = withUnsafeMutablePointer(to: &memory) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(memoryCount)) {
                task_info(task, task_flavor_t(TASK_VM_INFO), $0, &memoryCount)
            }
        }
        var events = task_events_info_data_t()
        var eventsCount = mach_msg_type_number_t(MemoryLayout<task_events_info_data_t>.size / MemoryLayout<natural_t>.size)
        let eventsResult = withUnsafeMutablePointer(to: &events) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(eventsCount)) {
                task_info(task, task_flavor_t(TASK_EVENTS_INFO), $0, &eventsCount)
            }
        }
        guard memoryResult == KERN_SUCCESS, eventsResult == KERN_SUCCESS else { return nil }
        return MemorySample(footprint: memory.phys_footprint, decompressions: memory.decompressions, pageins: events.pageins)
    }

    /// The summary's memory fields; a dash stands for a value that could not be read.
    private static func memoryFields() -> String {
        let runtimes = liveRuntimes.map(String.init) ?? "-"
        guard let start = memoryAtStart, let end = sampleMemory() else {
            return "footprint - MB; decompressions -; pageins -; live runtimes \(runtimes)"
        }
        let footprint = end.footprint / 1_048_576
        let decompressions = end.decompressions &- start.decompressions
        let pageins = end.pageins &- start.pageins
        return "footprint \(footprint) MB; decompressions \(decompressions); pageins \(pageins); live runtimes \(runtimes)"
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
        let memory = memoryFields()
        log.notice("switch to \(currentLabel, privacy: .public): blocked \(blocked) ms, busy \(busy) ms \(horizon, privacy: .public); column \(branch, privacy: .public) \(elapsed, privacy: .public) ms; target running \(running, privacy: .public); running chats \(runningCount); stack rebuilds \(stackRebuildCount)\(rebuilds, privacy: .public); \(memory, privacy: .public)")
    }
}
