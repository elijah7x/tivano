#if DEBUG
import AppKit
import Darwin
import Foundation
import os
import SwiftUI

/// When the bubble of a message the bench sent reached the screen.
@MainActor
enum SendProbe {
    private static var expected: String?
    private(set) static var shownAt: Double?

    static func expect(_ text: String) {
        expected = text
        shownAt = nil
    }

    /// From the bubble's `onAppear`: the time the frame that holds it was surely handed over,
    /// up to two display beats late.
    static func appeared(_ text: String) {
        guard text == expected else { return }
        expected = nil
        Task {
            await DrawnFrame.next()
            shownAt = ProcessInfo.processInfo.systemUptime
        }
    }
}

/// Repeatable, isolated benchmark of common UI interactions in Tivano.
///
/// Active only in Debug builds when `CaptureRun.isEnabled` and `--interaction-bench`
/// are both present. Runs against a synthetic library copied from `TIVANO_INTERACTION_LIB`,
/// never starts a provider session; the `send` scenario rehearses its replies. Writes `results.json`
/// atomically into the capture output folder after each scenario, sets `done: true`,
/// and terminates the app.
@MainActor
enum InteractionBench {
    private static let fixedWindowSize = NSSize(width: 1600, height: 1000)
    private static let signpostLog = OSLog(subsystem: "dev.tivano.Tivano", category: "interaction-bench")
    private static let measurementWindowSeconds: Double = 1.0
    private static let launchQuietMinSeconds: Double = 1.0
    private static let launchQuietMaxSeconds: Double = 10.0
    private static let actionQuietMinSeconds: Double = 0.3
    private static let actionQuietMaxSeconds: Double = 3.0
    private static let paletteQuery = "list diffi"
    private static let composerPhrase = "Check sidebar latency on cached switches"
    private static let openManyWaitSeconds: Double = 70.0
    private static let terminalSkipReason =
        "Opening the terminal unconditionally starts LoginEnvironment.userShell() via TerminalSession.init / LocalProcessTerminalView.startProcess with no CaptureRun isolation hook."

    // MARK: - Scenarios

    private enum Scenario: String, CaseIterable {
        case switchCached = "switch_cached"
        case switchColdMedium = "switch_cold_medium"
        case switchColdLong = "switch_cold_long"
        case switchRapid = "switch_rapid"
        case focusOn = "focus_on"
        case focusOff = "focus_off"
        case archiveSelected = "archive_selected"
        case archiveUnselected = "archive_unselected"
        case unarchive = "unarchive"
        case projectCollapse = "project_collapse"
        case projectExpand = "project_expand"
        case helpersExpand = "helpers_expand"
        case helpersFold = "helpers_fold"
        case sidebarHide = "sidebar_hide"
        case sidebarShow = "sidebar_show"
        case settingsOpen = "settings_open"
        case settingsClose = "settings_close"
        case settingsPage = "settings_page"
        case paletteOpen = "palette_open"
        case paletteType = "palette_type"
        case paletteClose = "palette_close"
        case terminalOpen = "terminal_open"
        case terminalClose = "terminal_close"
        case composerType = "composer_type"
        case send = "send"
        case themeToggle = "theme_toggle"
        case openMany = "open_many"

        var signpostName: StaticString {
            switch self {
            case .switchCached: "switch_cached"
            case .switchColdMedium: "switch_cold_medium"
            case .switchColdLong: "switch_cold_long"
            case .switchRapid: "switch_rapid"
            case .focusOn: "focus_on"
            case .focusOff: "focus_off"
            case .archiveSelected: "archive_selected"
            case .archiveUnselected: "archive_unselected"
            case .unarchive: "unarchive"
            case .projectCollapse: "project_collapse"
            case .projectExpand: "project_expand"
            case .helpersExpand: "helpers_expand"
            case .helpersFold: "helpers_fold"
            case .sidebarHide: "sidebar_hide"
            case .sidebarShow: "sidebar_show"
            case .settingsOpen: "settings_open"
            case .settingsClose: "settings_close"
            case .settingsPage: "settings_page"
            case .paletteOpen: "palette_open"
            case .paletteType: "palette_type"
            case .paletteClose: "palette_close"
            case .terminalOpen: "terminal_open"
            case .terminalClose: "terminal_close"
            case .composerType: "composer_type"
            case .send: "send"
            case .themeToggle: "theme_toggle"
            case .openMany: "open_many"
            }
        }
    }

    // MARK: - Output schema

    private struct BenchManifest: Decodable {
        var short: [UUID]?
        var medium: [UUID]?
        var mediumBuffer: [UUID]?
        var long: [UUID]?
        var tiny: [UUID]?
        var helpersLead: UUID?
        var projects: [UUID]?
    }

    private struct ActionSample: Encodable {
        let index: Int
        let detail: String
        let blockedMs: Double
        let longestSpanMs: Double
        let busyMs: Double
        let over33Ms: Int
        let over50Ms: Int
        let over100Ms: Int
        let windowMs: Double
        let verified: Bool

        enum CodingKeys: String, CodingKey {
            case index
            case detail
            case blockedMs = "blocked_ms"
            case longestSpanMs = "longest_span_ms"
            case busyMs = "busy_ms"
            case over33Ms = "over_33_ms"
            case over50Ms = "over_50_ms"
            case over100Ms = "over_100_ms"
            case windowMs = "window_ms"
            case verified
        }
    }

    private struct MemoryPoint: Encodable {
        let physFootprintBytes: UInt64?
        let liveRuntimes: Int

        enum CodingKeys: String, CodingKey {
            case physFootprintBytes = "phys_footprint_bytes"
            case liveRuntimes = "live_runtimes"
        }
    }

    private struct OpenManyMemory: Encodable {
        let before: MemoryPoint
        let after: MemoryPoint
        let end: MemoryPoint
        let waitSeconds: Double
        let openedCount: Int

        enum CodingKeys: String, CodingKey {
            case before
            case after
            case end
            case waitSeconds = "wait_seconds"
            case openedCount = "opened_count"
        }
    }

    private struct ScenarioResult: Encodable {
        let name: String
        var skipped: Bool
        var skipReason: String?
        var samples: [ActionSample]
        var memory: OpenManyMemory?

        enum CodingKeys: String, CodingKey {
            case name
            case skipped
            case skipReason = "skip_reason"
            case samples
            case memory
        }
    }

    private struct LibraryCounts: Encodable {
        let projects: Int
        let threads: Int
        let liveLeads: Int
        let archivedThreads: Int

        enum CodingKeys: String, CodingKey {
            case projects
            case threads
            case liveLeads = "live_leads"
            case archivedThreads = "archived_threads"
        }
    }

    private struct BenchReport: Encodable {
        let schemaVersion = 1
        var done: Bool
        let startedAtUnix: Double
        var finishedAtUnix: Double?
        let pid: Int32
        let windowWidth: Int
        let windowHeight: Int
        let repeatScale: Double
        let requestedScenarios: [String]?
        let libraryCounts: LibraryCounts
        var scenarios: [ScenarioResult]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case done
            case startedAtUnix = "started_at_unix"
            case finishedAtUnix = "finished_at_unix"
            case pid
            case windowWidth = "window_width"
            case windowHeight = "window_height"
            case repeatScale = "repeat_scale"
            case requestedScenarios = "requested_scenarios"
            case libraryCounts = "library_counts"
            case scenarios
        }
    }

    // MARK: - Main run-loop span observer

    private struct BusySpan {
        let start: Double
        let end: Double
    }

    private static var observer: CFRunLoopObserver?
    private static var currentSpanStart: Double?
    private static var spans: [BusySpan] = []

    private static func monotonicSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
    }

    private static func startRunLoopObserver() {
        guard observer == nil else { return }
        spans.removeAll(keepingCapacity: true)
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let created = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated {
                InteractionBench.recordRunLoopActivity(activity)
            }
        }
        observer = created
        if let created {
            CFRunLoopAddObserver(CFRunLoopGetMain(), created, .commonModes)
        }
        currentSpanStart = monotonicSeconds()
    }

    private static func stopRunLoopObserver() {
        if let created = observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), created, .commonModes)
            observer = nil
        }
        currentSpanStart = nil
    }

    private static func recordRunLoopActivity(_ activity: CFRunLoopActivity) {
        let now = monotonicSeconds()
        if activity == .afterWaiting {
            currentSpanStart = now
        } else if activity == .beforeWaiting {
            if let start = currentSpanStart, now >= start {
                spans.append(BusySpan(start: start, end: now))
            }
            currentSpanStart = nil
        }
    }

    private static func pruneOldSpans(olderThan cutoff: Double) {
        guard spans.count > 2048 else { return }
        if let firstKept = spans.firstIndex(where: { $0.end >= cutoff }) {
            if firstKept > 0 {
                spans.removeFirst(firstKept)
            }
        } else {
            spans.removeAll(keepingCapacity: true)
        }
    }

    private static func waitForQuiet(
        model: AppModel,
        minSeconds: Double,
        maxSeconds: Double
    ) async {
        let start = monotonicSeconds()
        let deadline = start + max(minSeconds, maxSeconds)
        let quietSpanLimitMs = 8.0
        let quietBusyBudgetMs = 20.0 * minSeconds

        while true {
            try? await Task.sleep(for: .milliseconds(50))
            let now = monotonicSeconds()
            if now >= deadline { break }
            guard now - start >= minSeconds else { continue }
            if !model.isLibraryLoaded { continue }
            if let selectedID = model.selectedThreadID,
               model.existingRuntime(for: selectedID)?.isLoadingHistory == true {
                continue
            }
            let windowStart = now - minSeconds
            var maxSpanMs = 0.0
            var busyMs = 0.0
            for span in spans where span.end > windowStart && span.start < now {
                let s = max(span.start, windowStart)
                let e = min(span.end, now)
                busyMs += max(0.0, (e - s) * 1000.0)
                let fullMs = (span.end - span.start) * 1000.0
                if fullMs > maxSpanMs { maxSpanMs = fullMs }
            }
            if maxSpanMs < quietSpanLimitMs && busyMs < quietBusyBudgetMs {
                break
            }
        }
        pruneOldSpans(olderThan: monotonicSeconds() - 10.0)
    }

    private static func measureSingleAction(
        scenario: Scenario,
        index: Int,
        detail: String,
        verify: () -> Bool = { true },
        action: () -> Void
    ) async -> ActionSample {
        let signpostID = OSSignpostID(log: signpostLog)
        os_signpost(.begin, log: signpostLog, name: scenario.signpostName, signpostID: signpostID, "%{public}s", detail)
        let t0 = monotonicSeconds()
        action()
        let t1 = monotonicSeconds()
        let windowEnd = t0 + measurementWindowSeconds
        while true {
            let remaining = windowEnd - monotonicSeconds()
            if remaining <= 0 { break }
            let sleepMs = max(5, Int((remaining * 1000.0).rounded(.up)) + 5)
            try? await Task.sleep(for: .milliseconds(sleepMs))
        }
        os_signpost(.end, log: signpostLog, name: scenario.signpostName, signpostID: signpostID)
        let verified = verify()
        return computeSample(
            index: index,
            detail: detail,
            steps: [(start: t0, end: t1)],
            windowStart: t0,
            windowEnd: windowEnd,
            verified: verified
        )
    }

    private static func measureMultiStepAction(
        scenario: Scenario,
        index: Int,
        detail: String,
        steps count: Int,
        intervalMilliseconds: Int,
        verify: () -> Bool,
        step: (Int) -> Void
    ) async -> ActionSample {
        let signpostID = OSSignpostID(log: signpostLog)
        os_signpost(.begin, log: signpostLog, name: scenario.signpostName, signpostID: signpostID, "%{public}s", detail)
        var stepTimes: [(start: Double, end: Double)] = []
        stepTimes.reserveCapacity(count)
        let firstStart = monotonicSeconds()
        for i in 0..<count {
            let s0 = monotonicSeconds()
            step(i)
            let s1 = monotonicSeconds()
            stepTimes.append((start: s0, end: s1))
            if i + 1 < count, intervalMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(intervalMilliseconds))
            }
        }
        let lastStart = stepTimes.last?.start ?? firstStart
        let windowEnd = lastStart + measurementWindowSeconds
        while true {
            let remaining = windowEnd - monotonicSeconds()
            if remaining <= 0 { break }
            let sleepMs = max(5, Int((remaining * 1000.0).rounded(.up)) + 5)
            try? await Task.sleep(for: .milliseconds(sleepMs))
        }
        os_signpost(.end, log: signpostLog, name: scenario.signpostName, signpostID: signpostID)
        let verified = verify()
        return computeSample(
            index: index,
            detail: detail,
            steps: stepTimes,
            windowStart: firstStart,
            windowEnd: windowEnd,
            verified: verified
        )
    }

    private static func computeSample(
        index: Int,
        detail: String,
        steps: [(start: Double, end: Double)],
        windowStart: Double,
        windowEnd: Double,
        verified: Bool
    ) -> ActionSample {
        var blockedMs = 0.0
        for step in steps {
            let syncMs = max(0.0, (step.end - step.start) * 1000.0)
            var stepSpanMs = syncMs
            if let containing = spans.first(where: { $0.start <= step.start && $0.end >= step.start })
                ?? spans.first(where: { $0.end >= step.start }) {
                let effectiveStart = max(containing.start, step.start)
                stepSpanMs = max(syncMs, (containing.end - effectiveStart) * 1000.0)
            }
            if stepSpanMs > blockedMs {
                blockedMs = stepSpanMs
            }
        }

        var longestMs = blockedMs
        var busyMs = 0.0
        var over33 = 0
        var over50 = 0
        var over100 = 0
        var matchedAny = false

        for span in spans where span.end >= windowStart && span.start < windowEnd {
            matchedAny = true
            let effectiveStart = max(span.start, windowStart)
            let fullMs = max(0.0, (span.end - effectiveStart) * 1000.0)
            let clippedEnd = min(span.end, windowEnd)
            busyMs += max(0.0, (clippedEnd - effectiveStart) * 1000.0)
            if fullMs > longestMs { longestMs = fullMs }
            if fullMs > 33.0 { over33 += 1 }
            if fullMs > 50.0 { over50 += 1 }
            if fullMs > 100.0 { over100 += 1 }
        }
        if !matchedAny {
            if blockedMs > 33.0 { over33 += 1 }
            if blockedMs > 50.0 { over50 += 1 }
            if blockedMs > 100.0 { over100 += 1 }
        }

        return ActionSample(
            index: index,
            detail: detail,
            blockedMs: roundMs(blockedMs),
            longestSpanMs: roundMs(longestMs),
            busyMs: roundMs(busyMs),
            over33Ms: over33,
            over50Ms: over50,
            over100Ms: over100,
            windowMs: roundMs(max(0.0, (windowEnd - windowStart) * 1000.0)),
            verified: verified
        )
    }

    private static func roundMs(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    // MARK: - Environment & manifest helpers

    private static func parsedRequestedScenarios() -> Set<Scenario>? {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_INTERACTION_SCENARIOS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        var selected = Set<Scenario>()
        for token in raw.split(separator: ",") {
            let name = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { continue }
            if let scenario = Scenario(rawValue: name) {
                selected.insert(scenario)
            } else {
                WebsiteCaptures.log("interaction-bench: unknown scenario '\(name)'")
            }
        }
        return selected
    }

    private static func parsedRepeatScale() -> Double {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_INTERACTION_REPEATS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite,
              parsed > 0 else {
            return 1.0
        }
        return parsed
    }

    private static func scaledCount(_ base: Int, scale: Double, maxCap: Int? = nil) -> Int {
        let scaled = max(1, Int((Double(base) * scale).rounded()))
        if let maxCap {
            return min(maxCap, scaled)
        }
        return scaled
    }

    private static func loadManifest() -> BenchManifest? {
        guard let root = CaptureRun.storageRoot else { return nil }
        let url = root.appendingPathComponent("bench-manifest.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BenchManifest.self, from: data)
    }

    // MARK: - Window & process metrics helpers

    private static func configureMainWindow(model: AppModel, initialThreadID: UUID?) -> NSWindow? {
        _ = NSApp.setActivationPolicy(.regular)
        let windows = WindowManager.shared
        if !model.sidebar.isVisible {
            model.sidebar.toggle()
        }
        windows.showMain(activating: true)
        if let initialThreadID, model.thread(initialThreadID) != nil {
            model.openThread(initialThreadID)
        } else {
            model.openThreadOnLaunch()
        }
        guard let window = mainBenchWindow() else { return nil }
        _ = window.setFrameAutosaveName("")
        applyFixedWindowFrame(to: window, size: fixedWindowSize)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private static func mainBenchWindow() -> NSWindow? {
        WindowManager.shared.mainWindowRef
            ?? NSApp.windows.first(where: { $0 is ThreadWindow })
            ?? NSApp.mainWindow
            ?? NSApp.windows.first
    }

    private static func applyFixedWindowFrame(to window: NSWindow, size: NSSize) {
        if let screen = window.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            let x = max(visible.minX, (visible.midX - size.width / 2).rounded())
            let y = max(visible.minY, (visible.midY - size.height / 2).rounded())
            window.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
        } else {
            window.setFrame(NSRect(origin: .zero, size: size), display: true)
            window.center()
        }
    }

    private static func samplePhysFootprintBytes() -> UInt64? {
        let task = task_self_trap()
        defer { mach_port_deallocate(task, task) }
        var memory = task_vm_info_data_t()
        var memoryCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &memory) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(memoryCount)) {
                task_info(task, task_flavor_t(TASK_VM_INFO), $0, &memoryCount)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return memory.phys_footprint
    }

    private static func findVisibleViews<V: NSView>(ofType type: V.Type, in root: NSView?) -> [V] {
        guard let root, !root.isHidden else { return [] }
        var matches: [V] = []
        if let match = root as? V {
            matches.append(match)
        }
        for child in root.subviews {
            matches.append(contentsOf: findVisibleViews(ofType: type, in: child))
        }
        return matches
    }

    private static func resolvePaletteEditor(in window: NSWindow) -> NSTextView? {
        if let editor = window.firstResponder as? NSTextView,
           editor.isFieldEditor,
           !(editor is ComposerNSTextView) {
            return editor
        }
        let fields = findVisibleViews(ofType: NSTextField.self, in: window.contentView)
            .filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        let preferred = fields.first {
            let placeholder = $0.placeholderString ?? ""
            return placeholder.localizedCaseInsensitiveContains("Search") || placeholder.contains("搜索")
        } ?? fields.last
        guard let field = preferred else { return nil }
        _ = window.makeFirstResponder(field)
        return (window.firstResponder as? NSTextView) ?? (field.currentEditor() as? NSTextView)
    }

    private static func resolveVisibleComposer(in window: NSWindow) -> ComposerNSTextView? {
        findVisibleViews(ofType: ComposerNSTextView.self, in: window.contentView)
            .filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
            .max { $0.bounds.width < $1.bounds.width }
    }

    // MARK: - Persistence

    private static func writeReport(_ report: BenchReport, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(report)
            try data.write(to: url, options: .atomic)
        } catch {
            WebsiteCaptures.log("interaction-bench: failed writing results.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Entry point

    static func run(model: AppModel) async {
        guard CaptureRun.isEnabled,
              CommandLine.arguments.contains("--interaction-bench"),
              let outputDirectory = CaptureRun.outputDirectory else {
            return
        }

        WebsiteCaptures.log("interaction-bench: starting")
        let startedAtUnix = Date().timeIntervalSince1970
        let resultsURL = outputDirectory.appendingPathComponent("results.json")
        let requested = parsedRequestedScenarios()
        let repeatScale = parsedRepeatScale()

        func isEnabled(_ scenario: Scenario) -> Bool {
            requested?.contains(scenario) ?? true
        }

        await model.bootstrap()
        let loadDeadline = Date.now.addingTimeInterval(30)
        while !model.isLibraryLoaded, Date.now < loadDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }

        let manifest = loadManifest()
        let liveLeads = model.threads.filter { !$0.isArchived && !$0.isHelper && !$0.isHydraHead }
        let shortLeads = (manifest?.short ?? []).filter { model.thread($0)?.isArchived == false }
        let mediumLeads = (manifest?.medium ?? []).filter { model.thread($0)?.isArchived == false }
        let mediumBufferLeads = (manifest?.mediumBuffer ?? []).filter { model.thread($0)?.isArchived == false }
        let longLeads = (manifest?.long ?? []).filter { model.thread($0)?.isArchived == false }

        let initialThreadID = shortLeads.first ?? liveLeads.first?.id
        let window = configureMainWindow(model: model, initialThreadID: initialThreadID)
        var openedThreadIDs = Set<UUID>()
        if let selected = model.selectedThreadID {
            openedThreadIDs.insert(selected)
        }

        LayerWaitProbe.installIfAsked()
        startRunLoopObserver()
        await waitForQuiet(model: model, minSeconds: launchQuietMinSeconds, maxSeconds: launchQuietMaxSeconds)

        let counts = LibraryCounts(
            projects: model.projects.count,
            threads: model.threads.count,
            liveLeads: liveLeads.count,
            archivedThreads: model.archivedThreads.count
        )
        var report = BenchReport(
            done: false,
            startedAtUnix: startedAtUnix,
            finishedAtUnix: nil,
            pid: Darwin.getpid(),
            windowWidth: Int(fixedWindowSize.width),
            windowHeight: Int(fixedWindowSize.height),
            repeatScale: repeatScale,
            requestedScenarios: requested.map { set in
                Scenario.allCases.filter { set.contains($0) }.map(\.rawValue)
            },
            libraryCounts: counts,
            scenarios: []
        )
        writeReport(report, to: resultsURL)

        func commit(_ result: ScenarioResult) {
            if let existing = report.scenarios.firstIndex(where: { $0.name == result.name }) {
                report.scenarios[existing] = result
            } else {
                report.scenarios.append(result)
            }
            writeReport(report, to: resultsURL)
        }

        // 1. switch_cached: visit 5 leads once, then 20 switches among them.
        let cachedPool: [UUID] = {
            if shortLeads.count >= 5 { return Array(shortLeads.prefix(5)) }
            return Array(liveLeads.prefix(5).map(\.id))
        }()
        if isEnabled(.switchCached) {
            WebsiteCaptures.log("interaction-bench: switch_cached")
            if cachedPool.count < 2 {
                commit(ScenarioResult(name: Scenario.switchCached.rawValue, skipped: true, skipReason: "Fewer than 2 live leads available.", samples: [], memory: nil))
            } else {
                // Warmup: visit each of the 5 leads once so all 5 columns are cached.
                for id in cachedPool {
                    SidebarCuePeekController.shared.interruptAndHide()
                    model.openThread(id)
                    openedThreadIDs.insert(id)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                let repeats = scaledCount(20, scale: repeatScale)
                var samples: [ActionSample] = []
                var cursor = cachedPool.firstIndex(where: { $0 == model.selectedThreadID }) ?? 0
                for i in 0..<repeats {
                    cursor = (cursor + 1) % cachedPool.count
                    let target = cachedPool[cursor]
                    let title = model.thread(target)?.title ?? target.uuidString
                    let sample = await measureSingleAction(
                        scenario: .switchCached,
                        index: i,
                        detail: title,
                        verify: { model.selectedThreadID == target }
                    ) {
                        SidebarCuePeekController.shared.interruptAndHide()
                        model.openThread(target)
                    }
                    samples.append(sample)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                commit(ScenarioResult(name: Scenario.switchCached.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
            }
        }

        // 2. switch_cold_medium: first visit of a medium chat never opened in this run (at most 6).
        if isEnabled(.switchColdMedium) {
            WebsiteCaptures.log("interaction-bench: switch_cold_medium")
            let candidates = (mediumLeads.isEmpty ? liveLeads.map(\.id) : mediumLeads).filter {
                !openedThreadIDs.contains($0) && model.existingRuntime(for: $0) == nil && !model.columnThreadIDs.contains($0)
            }
            let repeats = min(scaledCount(6, scale: repeatScale, maxCap: 6), candidates.count)
            if repeats == 0 {
                commit(ScenarioResult(name: Scenario.switchColdMedium.rawValue, skipped: true, skipReason: "No unopened medium chats available.", samples: [], memory: nil))
            } else {
                var samples: [ActionSample] = []
                for i in 0..<repeats {
                    let target = candidates[i]
                    openedThreadIDs.insert(target)
                    let title = model.thread(target)?.title ?? target.uuidString
                    let sample = await measureSingleAction(
                        scenario: .switchColdMedium,
                        index: i,
                        detail: title,
                        verify: { model.selectedThreadID == target }
                    ) {
                        SidebarCuePeekController.shared.interruptAndHide()
                        model.openThread(target)
                    }
                    samples.append(sample)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                commit(ScenarioResult(name: Scenario.switchColdMedium.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
            }
        }

        // 3. switch_cold_long: first visit of a long chat never opened in this run (at most 6).
        if isEnabled(.switchColdLong) {
            WebsiteCaptures.log("interaction-bench: switch_cold_long")
            let candidates = (longLeads.isEmpty ? liveLeads.map(\.id) : longLeads).filter {
                !openedThreadIDs.contains($0) && model.existingRuntime(for: $0) == nil && !model.columnThreadIDs.contains($0)
            }
            let repeats = min(scaledCount(6, scale: repeatScale, maxCap: 6), candidates.count)
            if repeats == 0 {
                commit(ScenarioResult(name: Scenario.switchColdLong.rawValue, skipped: true, skipReason: "No unopened long chats available.", samples: [], memory: nil))
            } else {
                var samples: [ActionSample] = []
                for i in 0..<repeats {
                    let target = candidates[i]
                    openedThreadIDs.insert(target)
                    let title = model.thread(target)?.title ?? target.uuidString
                    let sample = await measureSingleAction(
                        scenario: .switchColdLong,
                        index: i,
                        detail: title,
                        verify: { model.selectedThreadID == target }
                    ) {
                        SidebarCuePeekController.shared.interruptAndHide()
                        model.openThread(target)
                    }
                    samples.append(sample)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                commit(ScenarioResult(name: Scenario.switchColdLong.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
            }
        }

        // 4. switch_rapid: 10 switches 120 ms apart, one record for the whole.
        if isEnabled(.switchRapid) {
            WebsiteCaptures.log("interaction-bench: switch_rapid")
            var rapidPool = cachedPool + Array(mediumLeads.prefix(3)) + Array(longLeads.prefix(2))
            rapidPool = rapidPool.filter { model.thread($0)?.isArchived == false }
            if rapidPool.count < 2 {
                rapidPool = liveLeads.prefix(10).map(\.id)
            }
            if rapidPool.count < 2 {
                commit(ScenarioResult(name: Scenario.switchRapid.rawValue, skipped: true, skipReason: "Fewer than 2 live leads available.", samples: [], memory: nil))
            } else {
                let bursts = scaledCount(1, scale: repeatScale)
                var samples: [ActionSample] = []
                for b in 0..<bursts {
                    var lastTarget: UUID?
                    var cursor = rapidPool.firstIndex(where: { $0 == model.selectedThreadID }) ?? 0
                    let sample = await measureMultiStepAction(
                        scenario: .switchRapid,
                        index: b,
                        detail: "10 switches @ 120ms",
                        steps: 10,
                        intervalMilliseconds: 120,
                        verify: { lastTarget != nil && model.selectedThreadID == lastTarget }
                    ) { _ in
                        cursor = (cursor + 1) % rapidPool.count
                        let target = rapidPool[cursor]
                        lastTarget = target
                        openedThreadIDs.insert(target)
                        SidebarCuePeekController.shared.interruptAndHide()
                        model.openThread(target)
                    }
                    samples.append(sample)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                commit(ScenarioResult(name: Scenario.switchRapid.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
            }
        }

        // 5. focus_on and focus_off (10 each, alternating).
        if isEnabled(.focusOn) || isEnabled(.focusOff) {
            WebsiteCaptures.log("interaction-bench: focus_on / focus_off")
            if model.settings.sidebarActivityView {
                model.settings.sidebarActivityView = false
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let repeats = scaledCount(10, scale: repeatScale)
            var onSamples: [ActionSample] = []
            var offSamples: [ActionSample] = []
            for i in 0..<repeats {
                if isEnabled(.focusOn) {
                    let sample = await measureSingleAction(
                        scenario: .focusOn,
                        index: i,
                        detail: "sidebarActivityView -> true",
                        verify: { model.settings.sidebarActivityView == true }
                    ) {
                        withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
                    }
                    onSamples.append(sample)
                } else {
                    withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                if isEnabled(.focusOff) {
                    let sample = await measureSingleAction(
                        scenario: .focusOff,
                        index: i,
                        detail: "sidebarActivityView -> false",
                        verify: { model.settings.sidebarActivityView == false }
                    ) {
                        withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
                    }
                    offSamples.append(sample)
                } else {
                    withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            if isEnabled(.focusOn) {
                commit(ScenarioResult(name: Scenario.focusOn.rawValue, skipped: false, skipReason: nil, samples: onSamples, memory: nil))
            }
            if isEnabled(.focusOff) {
                commit(ScenarioResult(name: Scenario.focusOff.rawValue, skipped: false, skipReason: nil, samples: offSamples, memory: nil))
            }
        }

        // 6. archive_selected (6), archive_unselected (6), unarchive (6).
        let helpersLeadID = manifest?.helpersLead ?? liveLeads.first(where: {
            model.children(of: $0.id).filter { !$0.isArchived && $0.isHydraHead }.count >= 20
        })?.id
        var archivedDuringBench: [UUID] = []

        func nextLiveLeadWithHeads(excluding excluded: Set<UUID>) -> UUID? {
            let candidates = model.threads.filter { thread in
                !thread.isArchived
                    && !thread.isHelper
                    && !thread.isHydraHead
                    && !excluded.contains(thread.id)
                    && thread.id != helpersLeadID
                    && thread.projectID.flatMap { model.project($0)?.isExpanded } != false
                    && !model.children(of: thread.id).filter({ !$0.isArchived && $0.isHydraHead }).isEmpty
            }
            return candidates.first?.id
        }

        if isEnabled(.archiveSelected) {
            WebsiteCaptures.log("interaction-bench: archive_selected")
            let repeats = scaledCount(6, scale: repeatScale)
            var samples: [ActionSample] = []
            for i in 0..<repeats {
                if nextLiveLeadWithHeads(excluding: []) == nil, !archivedDuringBench.isEmpty {
                    let restored = archivedDuringBench.removeFirst()
                    model.unarchive(restored)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                guard let target = nextLiveLeadWithHeads(excluding: []) else { break }
                if model.selectedThreadID != target {
                    SidebarCuePeekController.shared.interruptAndHide()
                    model.openThread(target)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                let headCount = model.children(of: target).filter { !$0.isArchived && $0.isHydraHead }.count
                let sample = await measureSingleAction(
                    scenario: .archiveSelected,
                    index: i,
                    detail: "heads=\(headCount)",
                    verify: { model.thread(target)?.isArchived == true && model.selectedThreadID != target }
                ) {
                    SidebarCuePeekController.shared.interruptAndHide()
                    withAnimation(Chrome.panelSlide) { model.archive(target) }
                }
                archivedDuringBench.append(target)
                samples.append(sample)
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            commit(ScenarioResult(
                name: Scenario.archiveSelected.rawValue,
                skipped: samples.isEmpty,
                skipReason: samples.isEmpty ? "No live lead with heads available." : nil,
                samples: samples,
                memory: nil
            ))
        }

        if isEnabled(.archiveUnselected) {
            WebsiteCaptures.log("interaction-bench: archive_unselected")
            let repeats = scaledCount(6, scale: repeatScale)
            var samples: [ActionSample] = []
            for i in 0..<repeats {
                let anchor = shortLeads.first(where: { model.thread($0)?.isArchived == false })
                    ?? model.threads.first(where: { !$0.isArchived && !$0.isHelper && !$0.isHydraHead })?.id
                if let anchor, model.selectedThreadID != anchor {
                    SidebarCuePeekController.shared.interruptAndHide()
                    model.openThread(anchor)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                let excluded: Set<UUID> = model.selectedThreadID.map { [$0] } ?? []
                if nextLiveLeadWithHeads(excluding: excluded) == nil, !archivedDuringBench.isEmpty {
                    let restored = archivedDuringBench.removeFirst()
                    model.unarchive(restored)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                guard let target = nextLiveLeadWithHeads(excluding: excluded) else { break }
                let headCount = model.children(of: target).filter { !$0.isArchived && $0.isHydraHead }.count
                let previousSelection = model.selectedThreadID
                let sample = await measureSingleAction(
                    scenario: .archiveUnselected,
                    index: i,
                    detail: "heads=\(headCount)",
                    verify: { model.thread(target)?.isArchived == true && model.selectedThreadID == previousSelection }
                ) {
                    SidebarCuePeekController.shared.interruptAndHide()
                    withAnimation(Chrome.panelSlide) { model.archive(target) }
                }
                archivedDuringBench.append(target)
                samples.append(sample)
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            commit(ScenarioResult(
                name: Scenario.archiveUnselected.rawValue,
                skipped: samples.isEmpty,
                skipReason: samples.isEmpty ? "No unselected live lead with heads available." : nil,
                samples: samples,
                memory: nil
            ))
        }

        if isEnabled(.unarchive) {
            WebsiteCaptures.log("interaction-bench: unarchive")
            let repeats = scaledCount(6, scale: repeatScale)
            var samples: [ActionSample] = []
            for i in 0..<repeats {
                let target: UUID?
                if !archivedDuringBench.isEmpty {
                    target = archivedDuringBench.removeFirst()
                } else {
                    target = model.archivedThreads.first(where: { !$0.isHelper && !$0.isHydraHead })?.id
                }
                guard let target else { break }
                let headCount = model.children(of: target).filter(\.isHydraHead).count
                let sample = await measureSingleAction(
                    scenario: .unarchive,
                    index: i,
                    detail: "heads=\(headCount)",
                    verify: { model.thread(target)?.isArchived == false }
                ) {
                    model.unarchive(target)
                }
                samples.append(sample)
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            commit(ScenarioResult(
                name: Scenario.unarchive.rawValue,
                skipped: samples.isEmpty,
                skipReason: samples.isEmpty ? "No archived lead available." : nil,
                samples: samples,
                memory: nil
            ))
        }

        // Restore any remaining threads archived during this benchmark so later scenarios see the full live library.
        if !archivedDuringBench.isEmpty {
            for id in archivedDuringBench where model.thread(id)?.isArchived == true {
                model.unarchive(id)
            }
            archivedDuringBench.removeAll()
            await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
        }

        // 7. project_collapse and project_expand (8 each, alternating).
        if isEnabled(.projectCollapse) || isEnabled(.projectExpand) {
            WebsiteCaptures.log("interaction-bench: project_collapse / project_expand")
            if model.settings.sidebarActivityView {
                model.settings.sidebarActivityView = false
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let expandedProjects = model.projects.filter { $0.isExpanded && !$0.isShelved }
            if expandedProjects.isEmpty {
                if isEnabled(.projectCollapse) {
                    commit(ScenarioResult(name: Scenario.projectCollapse.rawValue, skipped: true, skipReason: "No expanded projects available.", samples: [], memory: nil))
                }
                if isEnabled(.projectExpand) {
                    commit(ScenarioResult(name: Scenario.projectExpand.rawValue, skipped: true, skipReason: "No expanded projects available.", samples: [], memory: nil))
                }
            } else {
                let repeats = scaledCount(8, scale: repeatScale)
                var collapseSamples: [ActionSample] = []
                var expandSamples: [ActionSample] = []
                for i in 0..<repeats {
                    let project = expandedProjects[i % expandedProjects.count]
                    let projectID = project.id
                    if model.project(projectID)?.isExpanded == false {
                        model.updateProject(projectID) { $0.isExpanded = true }
                        await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                    }
                    if isEnabled(.projectCollapse) {
                        let sample = await measureSingleAction(
                            scenario: .projectCollapse,
                            index: i,
                            detail: project.name,
                            verify: { model.project(projectID)?.isExpanded == false }
                        ) {
                            withAnimation(Chrome.panelSlide) {
                                model.updateProject(projectID) { $0.isExpanded.toggle() }
                            }
                        }
                        collapseSamples.append(sample)
                    } else {
                        withAnimation(Chrome.panelSlide) {
                            model.updateProject(projectID) { $0.isExpanded.toggle() }
                        }
                    }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                    if isEnabled(.projectExpand) {
                        let sample = await measureSingleAction(
                            scenario: .projectExpand,
                            index: i,
                            detail: project.name,
                            verify: { model.project(projectID)?.isExpanded == true }
                        ) {
                            withAnimation(Chrome.panelSlide) {
                                model.updateProject(projectID) { $0.isExpanded.toggle() }
                            }
                        }
                        expandSamples.append(sample)
                    } else {
                        withAnimation(Chrome.panelSlide) {
                            model.updateProject(projectID) { $0.isExpanded.toggle() }
                        }
                    }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                if isEnabled(.projectCollapse) {
                    commit(ScenarioResult(name: Scenario.projectCollapse.rawValue, skipped: false, skipReason: nil, samples: collapseSamples, memory: nil))
                }
                if isEnabled(.projectExpand) {
                    commit(ScenarioResult(name: Scenario.projectExpand.rawValue, skipped: false, skipReason: nil, samples: expandSamples, memory: nil))
                }
            }
        }

        // 8. helpers_expand and helpers_fold (8 each, on a lead with >= 20 heads, alternating).
        if isEnabled(.helpersExpand) || isEnabled(.helpersFold) {
            WebsiteCaptures.log("interaction-bench: helpers_expand / helpers_fold")
            let targetLead: UUID? = {
                if let helpersLeadID,
                   model.thread(helpersLeadID)?.isArchived == false,
                   model.children(of: helpersLeadID).filter({ !$0.isArchived && $0.isHydraHead }).count >= 20 {
                    return helpersLeadID
                }
                return model.threads.first(where: { thread in
                    !thread.isArchived && !thread.isHelper && !thread.isHydraHead
                        && model.children(of: thread.id).filter({ !$0.isArchived && $0.isHydraHead }).count >= 20
                })?.id
            }()
            if let leadID = targetLead {
                let headCount = model.children(of: leadID).filter { !$0.isArchived && $0.isHydraHead }.count
                if model.thread(leadID)?.foldsHelpers == false {
                    model.toggleHelpersFold(leadID)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                let repeats = scaledCount(8, scale: repeatScale)
                var expandSamples: [ActionSample] = []
                var foldSamples: [ActionSample] = []
                for i in 0..<repeats {
                    if isEnabled(.helpersExpand) {
                        let sample = await measureSingleAction(
                            scenario: .helpersExpand,
                            index: i,
                            detail: "heads=\(headCount)",
                            verify: { model.thread(leadID)?.foldsHelpers == false }
                        ) {
                            SidebarCuePeekController.shared.interruptAndHide()
                            withAnimation(Chrome.panelSlide) { model.toggleHelpersFold(leadID) }
                        }
                        expandSamples.append(sample)
                    } else {
                        withAnimation(Chrome.panelSlide) { model.toggleHelpersFold(leadID) }
                    }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                    if isEnabled(.helpersFold) {
                        let sample = await measureSingleAction(
                            scenario: .helpersFold,
                            index: i,
                            detail: "heads=\(headCount)",
                            verify: { model.thread(leadID)?.foldsHelpers == true }
                        ) {
                            SidebarCuePeekController.shared.interruptAndHide()
                            withAnimation(Chrome.panelSlide) { model.toggleHelpersFold(leadID) }
                        }
                        foldSamples.append(sample)
                    } else {
                        withAnimation(Chrome.panelSlide) { model.toggleHelpersFold(leadID) }
                    }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                if isEnabled(.helpersExpand) {
                    commit(ScenarioResult(name: Scenario.helpersExpand.rawValue, skipped: false, skipReason: nil, samples: expandSamples, memory: nil))
                }
                if isEnabled(.helpersFold) {
                    commit(ScenarioResult(name: Scenario.helpersFold.rawValue, skipped: false, skipReason: nil, samples: foldSamples, memory: nil))
                }
            } else {
                let reason = "No live lead with at least 20 Hydra heads found."
                if isEnabled(.helpersExpand) {
                    commit(ScenarioResult(name: Scenario.helpersExpand.rawValue, skipped: true, skipReason: reason, samples: [], memory: nil))
                }
                if isEnabled(.helpersFold) {
                    commit(ScenarioResult(name: Scenario.helpersFold.rawValue, skipped: true, skipReason: reason, samples: [], memory: nil))
                }
            }
        }

        // 9. sidebar_hide and sidebar_show (8 each, alternating).
        if isEnabled(.sidebarHide) || isEnabled(.sidebarShow) {
            WebsiteCaptures.log("interaction-bench: sidebar_hide / sidebar_show")
            if !model.sidebar.isVisible {
                model.sidebar.toggle()
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let repeats = scaledCount(8, scale: repeatScale)
            var hideSamples: [ActionSample] = []
            var showSamples: [ActionSample] = []
            for i in 0..<repeats {
                if isEnabled(.sidebarHide) {
                    let sample = await measureSingleAction(
                        scenario: .sidebarHide,
                        index: i,
                        detail: "sidebar -> hidden",
                        verify: { model.sidebar.isVisible == false }
                    ) {
                        model.sidebar.toggle()
                    }
                    hideSamples.append(sample)
                } else {
                    model.sidebar.toggle()
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                if isEnabled(.sidebarShow) {
                    let sample = await measureSingleAction(
                        scenario: .sidebarShow,
                        index: i,
                        detail: "sidebar -> visible",
                        verify: { model.sidebar.isVisible == true }
                    ) {
                        model.sidebar.toggle()
                    }
                    showSamples.append(sample)
                } else {
                    model.sidebar.toggle()
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            if isEnabled(.sidebarHide) {
                commit(ScenarioResult(name: Scenario.sidebarHide.rawValue, skipped: false, skipReason: nil, samples: hideSamples, memory: nil))
            }
            if isEnabled(.sidebarShow) {
                commit(ScenarioResult(name: Scenario.sidebarShow.rawValue, skipped: false, skipReason: nil, samples: showSamples, memory: nil))
            }
        }

        // 10. settings_open and settings_close (6 each, alternating).
        if isEnabled(.settingsOpen) || isEnabled(.settingsClose) {
            WebsiteCaptures.log("interaction-bench: settings_open / settings_close")
            if SettingsNavigation.shared.isPresented {
                WindowManager.shared.hideSettings()
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            SettingsNavigation.shared.page = .appearance
            let repeats = scaledCount(6, scale: repeatScale)
            var openSamples: [ActionSample] = []
            var closeSamples: [ActionSample] = []
            for i in 0..<repeats {
                if isEnabled(.settingsOpen) {
                    let sample = await measureSingleAction(
                        scenario: .settingsOpen,
                        index: i,
                        detail: "showSettings",
                        verify: { SettingsNavigation.shared.isPresented == true }
                    ) {
                        WindowManager.shared.showSettings()
                    }
                    openSamples.append(sample)
                } else {
                    WindowManager.shared.showSettings()
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                if isEnabled(.settingsClose) {
                    let sample = await measureSingleAction(
                        scenario: .settingsClose,
                        index: i,
                        detail: "hideSettings",
                        verify: { SettingsNavigation.shared.isPresented == false }
                    ) {
                        WindowManager.shared.hideSettings()
                    }
                    closeSamples.append(sample)
                } else {
                    WindowManager.shared.hideSettings()
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            if isEnabled(.settingsOpen) {
                commit(ScenarioResult(name: Scenario.settingsOpen.rawValue, skipped: false, skipReason: nil, samples: openSamples, memory: nil))
            }
            if isEnabled(.settingsClose) {
                commit(ScenarioResult(name: Scenario.settingsClose.rawValue, skipped: false, skipReason: nil, samples: closeSamples, memory: nil))
            }
        }

        // 11. settings_page: every page once, then once again.
        if isEnabled(.settingsPage) {
            WebsiteCaptures.log("interaction-bench: settings_page")
            let savedConnections = model.settings.extensionsConnectionsEnabled
            let savedTokenUsage = model.settings.extensionsTokenUsageEnabled
            let savedExperimental = model.settings.extensionsExperimentalEnabled
            model.settings.extensionsConnectionsEnabled = true
            model.settings.extensionsTokenUsageEnabled = true
            model.settings.extensionsExperimentalEnabled = true

            // Open on the last page so the first measured transition to `.appearance` is a real switch.
            WindowManager.shared.showSettings(page: .hushwood)
            await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

            let passes = scaledCount(2, scale: repeatScale)
            let pages = SettingsPage.allCases
            var samples: [ActionSample] = []
            var sampleIndex = 0
            for pass in 0..<passes {
                for page in pages {
                    let sample = await measureSingleAction(
                        scenario: .settingsPage,
                        index: sampleIndex,
                        detail: "\(page.rawValue)#\(pass + 1)",
                        verify: { SettingsNavigation.shared.page == page }
                    ) {
                        SettingsNavigation.shared.page = page
                    }
                    samples.append(sample)
                    sampleIndex += 1
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
            }
            WindowManager.shared.hideSettings()
            model.settings.extensionsConnectionsEnabled = savedConnections
            model.settings.extensionsTokenUsageEnabled = savedTokenUsage
            model.settings.extensionsExperimentalEnabled = savedExperimental
            await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            commit(ScenarioResult(name: Scenario.settingsPage.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
        }

        // 12. palette_open, palette_type (10-char query one char at a time), palette_close (6 each).
        if isEnabled(.paletteOpen) || isEnabled(.paletteType) || isEnabled(.paletteClose) {
            WebsiteCaptures.log("interaction-bench: palette_open / palette_type / palette_close")
            if model.isCommandPalettePresented {
                model.isCommandPalettePresented = false
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let repeats = scaledCount(6, scale: repeatScale)
            let queryChars = Array(paletteQuery)
            var openSamples: [ActionSample] = []
            var typeSamples: [ActionSample] = []
            var closeSamples: [ActionSample] = []

            for i in 0..<repeats {
                if isEnabled(.paletteOpen) {
                    let sample = await measureSingleAction(
                        scenario: .paletteOpen,
                        index: i,
                        detail: "palette -> open",
                        verify: { model.isCommandPalettePresented == true }
                    ) {
                        model.isCommandPalettePresented = true
                    }
                    openSamples.append(sample)
                } else {
                    model.isCommandPalettePresented = true
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                if isEnabled(.paletteType) {
                    let activeWindow = window ?? mainBenchWindow()
                    let editor = activeWindow.flatMap { resolvePaletteEditor(in: $0) }
                    if let editor {
                        let sample = await measureMultiStepAction(
                            scenario: .paletteType,
                            index: i,
                            detail: paletteQuery,
                            steps: queryChars.count,
                            intervalMilliseconds: 40,
                            verify: { editor.string == paletteQuery }
                        ) { charIndex in
                            let ch = String(queryChars[charIndex])
                            editor.insertText(ch, replacementRange: editor.selectedRange())
                        }
                        typeSamples.append(sample)
                    } else {
                        WebsiteCaptures.log("interaction-bench: palette_type could not locate field editor")
                        typeSamples.append(ActionSample(
                            index: i,
                            detail: "missing-editor",
                            blockedMs: 0,
                            longestSpanMs: 0,
                            busyMs: 0,
                            over33Ms: 0,
                            over50Ms: 0,
                            over100Ms: 0,
                            windowMs: 0,
                            verified: false
                        ))
                    }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }

                if isEnabled(.paletteClose) {
                    let sample = await measureSingleAction(
                        scenario: .paletteClose,
                        index: i,
                        detail: "palette -> close",
                        verify: { model.isCommandPalettePresented == false }
                    ) {
                        model.isCommandPalettePresented = false
                    }
                    closeSamples.append(sample)
                } else {
                    model.isCommandPalettePresented = false
                }
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            if isEnabled(.paletteOpen) {
                commit(ScenarioResult(name: Scenario.paletteOpen.rawValue, skipped: false, skipReason: nil, samples: openSamples, memory: nil))
            }
            if isEnabled(.paletteType) {
                commit(ScenarioResult(name: Scenario.paletteType.rawValue, skipped: false, skipReason: nil, samples: typeSamples, memory: nil))
            }
            if isEnabled(.paletteClose) {
                commit(ScenarioResult(name: Scenario.paletteClose.rawValue, skipped: false, skipReason: nil, samples: closeSamples, memory: nil))
            }
        }

        // 13. terminal_open and terminal_close: skipped because TerminalPanel starts a real login shell.
        if isEnabled(.terminalOpen) {
            WebsiteCaptures.log("interaction-bench: terminal_open skipped (\(terminalSkipReason))")
            commit(ScenarioResult(
                name: Scenario.terminalOpen.rawValue,
                skipped: true,
                skipReason: terminalSkipReason,
                samples: [],
                memory: nil
            ))
        }
        if isEnabled(.terminalClose) {
            WebsiteCaptures.log("interaction-bench: terminal_close skipped (\(terminalSkipReason))")
            commit(ScenarioResult(
                name: Scenario.terminalClose.rawValue,
                skipped: true,
                skipReason: terminalSkipReason,
                samples: [],
                memory: nil
            ))
        }

        // 14. composer_type: insert 40 characters one at a time into the shown chat's composer text view.
        if isEnabled(.composerType) {
            WebsiteCaptures.log("interaction-bench: composer_type")
            // Use a tivanoCode (API-key) short chat so `ThreadRuntime.warmSession()` never spawns a CLI.
            if let safeThreadID = shortLeads.first(where: { model.thread($0)?.provider.isAPIKeyBased == true })
                ?? liveLeads.first(where: { $0.provider.isAPIKeyBased })?.id {
                if model.selectedThreadID != safeThreadID {
                    SidebarCuePeekController.shared.interruptAndHide()
                    model.openThread(safeThreadID)
                    openedThreadIDs.insert(safeThreadID)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
                let runtime = model.existingRuntime(for: safeThreadID)
                runtime?.draft.text = ""
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)

                let activeWindow = window ?? mainBenchWindow()
                if let activeWindow, let textView = resolveVisibleComposer(in: activeWindow) {
                    _ = activeWindow.makeFirstResponder(textView)
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                    let phraseChars = Array(composerPhrase)
                    let totalChars = scaledCount(40, scale: repeatScale)
                    var samples: [ActionSample] = []
                    for i in 0..<totalChars {
                        let ch = String(phraseChars[i % phraseChars.count])
                        let expectedLen = i + 1
                        let sample = await measureSingleAction(
                            scenario: .composerType,
                            index: i,
                            detail: "char \(i + 1)/\(totalChars)",
                            verify: { textView.string.count == expectedLen && (runtime?.draft.text.count ?? expectedLen) == expectedLen }
                        ) {
                            textView.insertText(ch, replacementRange: textView.selectedRange())
                        }
                        samples.append(sample)
                        await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                    }
                    // Clear draft unmeasured so the runtime stays evictable in open_many.
                    runtime?.draft.text = ""
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                    commit(ScenarioResult(name: Scenario.composerType.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
                } else {
                    commit(ScenarioResult(
                        name: Scenario.composerType.rawValue,
                        skipped: true,
                        skipReason: "Could not locate visible ComposerNSTextView in main window.",
                        samples: [],
                        memory: nil
                    ))
                }
            } else {
                commit(ScenarioResult(
                    name: Scenario.composerType.rawValue,
                    skipped: true,
                    skipReason: "No API-key-based chat available for session-free composer typing.",
                    samples: [],
                    memory: nil
                ))
            }
        }

        // send: a message sent to an idle chat, then one sent over its running turn. Replies are
        // rehearsed after `TIVANO_SEND_PREP_MS`, which stands in for a turn slow to open.
        if isEnabled(.send), !CaptureRun.rehearsesSends {
            commit(ScenarioResult(name: Scenario.send.rawValue, skipped: true, skipReason: "Needs --rehearse-sends.", samples: [], memory: nil))
        } else if isEnabled(.send), let threadID = shortLeads.first ?? liveLeads.first?.id {
            WebsiteCaptures.log("interaction-bench: send")
            model.openThread(threadID)
            await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            let runtime = model.runtime(for: threadID)
            var samples: [ActionSample] = []
            for i in 0..<scaledCount(6, scale: repeatScale) {
                let running = runtime.isRunning
                let text = "\(composerPhrase) \(i)"
                SendProbe.expect(text)
                let start = monotonicSeconds()
                let sample = await measureSingleAction(
                    scenario: .send,
                    index: i,
                    detail: running ? "over a running turn" : "idle",
                    verify: { SendProbe.shownAt != nil && runtime.sentPrompts.filter { $0 == text }.count + runtime.outgoing.count == 1 }
                ) {
                    runtime.draft.text = text
                    if running { runtime.interruptAndSend() } else { runtime.send() }
                }
                let shown = SendProbe.shownAt.map { String(format: "%.0f ms", ($0 - start) * 1000) } ?? "never"
                WebsiteCaptures.log("interaction-bench: send \(i) \(sample.detail): bubble on screen after \(shown), longest \(Int(sample.longestSpanMs)) ms")
                samples.append(sample)
                while !runtime.outgoing.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
                if !i.isMultiple(of: 2) {
                    while runtime.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                    await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
                }
            }
            // Sent before a long chat just opened has read its history.
            for (i, id) in longLeads.filter({ model.existingRuntime(for: $0) == nil }).suffix(2).enumerated() {
                let text = "\(composerPhrase) early \(i)"
                SendProbe.expect(text)
                let start = monotonicSeconds()
                var wasLoading = false
                let sample = await measureSingleAction(scenario: .send, index: samples.count, detail: "history still loading", verify: {
                    let opened = model.runtime(for: id)
                    return SendProbe.shownAt != nil && wasLoading && !opened.isLoadingHistory && opened.turns.count > 1
                        && opened.sentPrompts.filter { $0 == text }.count + opened.outgoing.count == 1
                }) {
                    model.openThread(id)
                    let opened = model.runtime(for: id)
                    wasLoading = opened.isLoadingHistory
                    opened.draft.text = text
                    opened.send()
                }
                let shown = SendProbe.shownAt.map { String(format: "%.0f ms", ($0 - start) * 1000) } ?? "never"
                WebsiteCaptures.log("interaction-bench: send early \(i) loading \(wasLoading): bubble on screen after \(shown), longest \(Int(sample.longestSpanMs)) ms")
                samples.append(sample)
                while model.runtime(for: id).isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            }
            commit(ScenarioResult(name: Scenario.send.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
        }

        // 15. theme_toggle between light and dark (4).
        if isEnabled(.themeToggle) {
            WebsiteCaptures.log("interaction-bench: theme_toggle")
            if model.settings.appearanceMode != .dark {
                model.settings.appearanceMode = .dark
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let repeats = scaledCount(4, scale: repeatScale)
            var samples: [ActionSample] = []
            for i in 0..<repeats {
                let targetMode: AppearanceMode = (i % 2 == 0) ? .light : .dark
                let sample = await measureSingleAction(
                    scenario: .themeToggle,
                    index: i,
                    detail: targetMode.rawValue,
                    verify: { model.settings.appearanceMode == targetMode }
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        model.settings.appearanceMode = targetMode
                    }
                }
                samples.append(sample)
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            if model.settings.appearanceMode != .dark {
                model.settings.appearanceMode = .dark
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            commit(ScenarioResult(name: Scenario.themeToggle.rawValue, skipped: false, skipReason: nil, samples: samples, memory: nil))
        }

        // 16. open_many: open 24 chats in turn, then wait 70 s; record footprint and live runtimes.
        if isEnabled(.openMany) {
            WebsiteCaptures.log("interaction-bench: open_many")
            var orderedTargets: [UUID] = []
            for id in shortLeads + mediumLeads + mediumBufferLeads + longLeads where model.thread(id)?.isArchived == false {
                if !orderedTargets.contains(id) { orderedTargets.append(id) }
            }
            if orderedTargets.count < 24 {
                for thread in model.threads where !thread.isArchived && !thread.isHelper && !thread.isHydraHead {
                    if !orderedTargets.contains(thread.id) { orderedTargets.append(thread.id) }
                    if orderedTargets.count >= 24 { break }
                }
            }
            let targets = Array(orderedTargets.prefix(24))
            let before = MemoryPoint(
                physFootprintBytes: samplePhysFootprintBytes(),
                liveRuntimes: model.runtimes.count
            )
            var samples: [ActionSample] = []
            for (index, target) in targets.enumerated() {
                let title = model.thread(target)?.title ?? target.uuidString
                let sample = await measureSingleAction(
                    scenario: .openMany,
                    index: index,
                    detail: title,
                    verify: { model.selectedThreadID == target }
                ) {
                    SidebarCuePeekController.shared.interruptAndHide()
                    model.openThread(target)
                }
                samples.append(sample)
                await waitForQuiet(model: model, minSeconds: actionQuietMinSeconds, maxSeconds: actionQuietMaxSeconds)
            }
            let after = MemoryPoint(
                physFootprintBytes: samplePhysFootprintBytes(),
                liveRuntimes: model.runtimes.count
            )
            WebsiteCaptures.log("interaction-bench: open_many waiting \(Int(openManyWaitSeconds))s for runtime sweep")
            try? await Task.sleep(for: .seconds(openManyWaitSeconds))
            let end = MemoryPoint(
                physFootprintBytes: samplePhysFootprintBytes(),
                liveRuntimes: model.runtimes.count
            )
            let memory = OpenManyMemory(
                before: before,
                after: after,
                end: end,
                waitSeconds: openManyWaitSeconds,
                openedCount: targets.count
            )
            commit(ScenarioResult(
                name: Scenario.openMany.rawValue,
                skipped: false,
                skipReason: nil,
                samples: samples,
                memory: memory
            ))
        }

        stopRunLoopObserver()
        report.done = true
        report.finishedAtUnix = Date().timeIntervalSince1970
        writeReport(report, to: resultsURL)
        WebsiteCaptures.log("interaction-bench: done")

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            Darwin.exit(0)
        }
        NSApp.terminate(nil)
    }
}
#endif
