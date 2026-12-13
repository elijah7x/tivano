#if DEBUG
import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

/// External-HID repro for an I-beam left behind by a streaming, hidden chat column.
///
///     open -n -W "Tivano.app" --args --website-captures <folder> --cursor-repro
///
/// All replies are rehearsed in the isolated capture library; no provider session starts.
@MainActor
enum CursorRepro {
    nonisolated private static let budgetSeconds: TimeInterval = 360
    private static let windowSize = NSSize(width: 1320, height: 860)
    private static let projectAName = "Cursor repro primary"
    private static let projectBName = "Cursor repro secondary"
    private static let threadATitle = "Cursor repro streaming"
    private static let threadBTitle = "Cursor repro empty"
    private static let otherThreadTitles = [
        "Cursor repro notes",
        "Cursor repro layout",
        "Cursor repro review",
    ]
    private static let secondaryThreadTitles = [
        "Cursor repro secondary one",
        "Cursor repro secondary two",
    ]
    private static let lastReplyMarker = "Cursor glyph target stays on this line"
    private static let streamID = "cursor-repro-stream"

    private static var deadline = Date.now
    private static var loggedSidebarEntries = false
    private static var report = Report()
    private static var trace: TraceLog?
    private static var streamTask: Task<Void, Never>?
    private static var streamingRuntime: ThreadRuntime?
    private static var lastSelectedThreadID: UUID?
    private static weak var settingsWheelScroll: NSScrollView?
    private static weak var settingsWheelField: NSTextField?
    private static var settingsWheelPointScreen: NSPoint = .zero
    private static var settingsWheelActive = false
    private static var settingsWheelSavedProviders: [ProviderKind: Bool] = [:]
    private static var settingsWheelSavedUsage = false

    private struct Point: Codable, Sendable {
        let x: Double
        let y: Double
    }

    private struct Rect: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private struct Ready: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let textPoint: Point
        let sidebarRowB: Point
        let sidebarRows: [Point]
        let projectHeaders: [Point]
        let emptyChatPoints: [Point]
        let composerPoint: Point
        let readyAt: Double
        let readyAtWallClock: Double
        let threadA: String
        let threadB: String
        let coordinateSpace: String
        /// SwiftUI builds its accessibility tree only for an outside client, so when the app
        /// cannot place the sidebar rows itself the driver finds them by these titles.
        let rowsResolved: Bool
        let sidebarRowBTitle: String
        let sidebarRowTitles: [String]
        let projectHeaderTitles: [String]
    }

    private struct ButtonReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let buttonPoint: Point
        let buttonResolved: Bool
        let buttonTitle: String
        let skipped: Bool
        let skipReason: String?
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct PopoverReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let parentWindowNumber: Int
        let popoverFrame: Rect
        let fieldPoint: Point
        let fieldResolved: Bool
        let rowPoints: [Point]
        let rowsResolved: Bool
        let rowTitles: [String]
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct ComposerReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let composerPoint: Point
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct SettingsBodyReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let leftMarginPoint: Point
        let lowerLeftMarginPoint: Point
        let rightMarginPoint: Point
        let rowLabelPoint: Point
        let labelResolved: Bool
        let labelTitles: [String]
        let minDetailX: Double
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct SettingsWheelReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let scrollFrame: Rect
        let point: Point
        let fieldFrame: Rect
        let wheelSign: Int32
        let lineScroll: Double
        let ticksToReach: Int
        let ticksToClear: Int
        let clipMinY: Double
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct SettingsWheelState: Encodable, Sendable {
        let seq: Int
        let fieldFrame: Rect
        let textAtPoint: Bool
        let clipMinY: Double
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct NewGroupFieldReady: Encodable, Sendable {
        let pid: Int32
        let windowNumber: Int
        let windowFrame: Rect
        let fieldFrame: Rect
        let fieldPoint: Point
        let fieldResolved: Bool
        let fieldLabel: String
        let hasCancelKey: Bool
        let skipped: Bool
        let skipReason: String?
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct StepAck: Encodable, Sendable {
        let ok: Bool
        let readyAt: Double
        let readyAtWallClock: Double
    }

    private struct Report: Encodable {
        var startedAt = ISO8601DateFormatter().string(from: .now)
        var budgetSeconds = 360
        var status = "running"
        var blockedReason: String?
        var cursorReclaimerOff = CommandLine.arguments.contains("--cursor-reclaimer-off")
        var reclaimCount = 0
        var reclaimerStats = CursorReclaimer.Stats()
        var threadA: String?
        var threadB: String?
        var sidebarRows: [String] = []
        var projectHeaders: [String] = []
        var acceptsMouseMovedEvents: Bool?
        var readyFiles: [String] = []
        var skippedScenarios: [[String: String]] = []
        var notes: [[String: String]] = []
        var files: [String]?
    }

    private struct HarnessError: Error, LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    private struct TraceRecord: Encodable {
        let t: Double
        let event: String
        let windowNumber: Int?
        let location: Point?
        let hitChain: [String]
        let selectedThreadID: String?
        let cursor: String?
        let reclaimerClassification: String?
        let from: String?
        let to: String?
        let source: String?
    }

    @MainActor
    private final class TraceLog {
        private let handle: FileHandle?
        private let encoder = JSONEncoder()

        init(url: URL) {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
        }

        func input(_ event: NSEvent, model: AppModel) {
            let eventWindow = event.window
            let locInWindow: NSPoint
            if event.type == .keyDown {
                locInWindow = eventWindow.map { $0.convertPoint(fromScreen: NSEvent.mouseLocation) } ?? .zero
            } else {
                locInWindow = event.locationInWindow
            }
            var chain: [String] = []
            if let content = eventWindow?.contentView {
                var view = content.hitTest(locInWindow)
                while let current = view, chain.count < 4 {
                    chain.append(String(describing: type(of: current)))
                    view = current.superview
                }
            }
            append(TraceRecord(
                t: CACurrentMediaTime(),
                event: event.type.traceName,
                windowNumber: eventWindow?.windowNumber ?? event.windowNumber,
                location: Point(x: Double(locInWindow.x), y: Double(locInWindow.y)),
                hitChain: chain,
                selectedThreadID: model.selectedThreadID?.uuidString,
                cursor: Self.classify(NSCursor.current),
                reclaimerClassification: CursorReclaimer.debugLastClassification,
                from: nil,
                to: nil,
                source: nil
            ))
        }

        func threadSwitch(from: UUID?, to: UUID?, source: String) {
            append(TraceRecord(
                t: CACurrentMediaTime(),
                event: "thread-switch",
                windowNumber: nil,
                location: nil,
                hitChain: [],
                selectedThreadID: to?.uuidString,
                cursor: Self.classify(NSCursor.current),
                reclaimerClassification: nil,
                from: from?.uuidString,
                to: to?.uuidString,
                source: source
            ))
        }

        private func append(_ record: TraceRecord) {
            guard var data = try? encoder.encode(record) else { return }
            data.append(0x0A)
            try? handle?.write(contentsOf: data)
        }

        private static func classify(_ cursor: NSCursor) -> String {
            if cursor === NSCursor.iBeam { return "ibeam" }
            if cursor === NSCursor.arrow { return "arrow" }
            if cursor === NSCursor.pointingHand { return "hand" }
            if matches(cursor, NSCursor.iBeam) { return "ibeam" }
            if matches(cursor, NSCursor.arrow) { return "arrow" }
            if matches(cursor, NSCursor.pointingHand) { return "hand" }
            return "other"
        }

        private static func matches(_ cursor: NSCursor, _ reference: NSCursor) -> Bool {
            guard let expected = reference.image.tiffRepresentation,
                  let actual = cursor.image.tiffRepresentation else { return false }
            return cursor.hotSpot == reference.hotSpot && actual == expected
        }
    }

    static func run(model: AppModel) async {
        guard CaptureRun.isEnabled, let output = CaptureRun.outputDirectory else { return }
        report = Report()
        trace = nil
        streamTask = nil
        streamingRuntime = nil
        deadline = Date.now.addingTimeInterval(budgetSeconds)
        saveReport(to: output)
        await model.bootstrap()
        guard model.isLibraryLoaded,
              let projectA: Project = model.projects.first(where: { (project: Project) -> Bool in project.name == projectAName }),
              let projectB: Project = model.projects.first(where: { (project: Project) -> Bool in project.name == projectBName }),
              let threadA: ChatThread = model.threads.first(where: { (thread: ChatThread) -> Bool in thread.title == threadATitle }),
              let threadB: ChatThread = model.threads.first(where: { (thread: ChatThread) -> Bool in thread.title == threadBTitle })
        else {
            blocked("cursor capture library or seeded rows failed to load", output: output)
        }
        let otherThreads: [ChatThread] = otherThreadTitles.compactMap { (title: String) -> ChatThread? in
            model.threads.first(where: { (thread: ChatThread) -> Bool in thread.title == title })
        }
        guard otherThreads.count == otherThreadTitles.count else {
            blocked("one or more sidebar thread fixtures are missing", output: output)
        }
        report.threadA = threadA.id.uuidString
        report.threadB = threadB.id.uuidString
        report.sidebarRows = otherThreads.map(\.id.uuidString)
        report.projectHeaders = [projectA.id.uuidString, projectB.id.uuidString]
        model.settings.hasSeenHydraIntro = true
        model.settings.hydraDefaultEnabled = false
        for thread in model.threads where thread.hydraEnabled {
            model.updateThread(thread.id) { $0.hydraEnabled = false }
        }
        model.settings.sidebarActivityView = false
        model.updateProject(projectA.id) { (project: inout Project) in project.isExpanded = true }
        model.updateProject(projectB.id) { (project: inout Project) in project.isExpanded = true }

        guard await seedFinishedThreads(model: model, threadA: threadA, otherThreads: otherThreads) else {
            blocked("a rehearsed finished turn did not complete", output: output)
        }

        WindowManager.shared.showMain()
        guard let window: NSWindow = appWindow() else {
            blocked("production main window unavailable", output: output)
        }
        window.setContentSize(windowSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        await ensureActive(window)
        guard NSApp.isActive, window.isKeyWindow else {
            blocked("foreground desktop or production main window unavailable; unlock the host before running", output: output)
        }
        if !model.sidebar.isVisible {
            model.sidebar.toggle()
            try? await Task.sleep(for: .milliseconds(500))
        }
        report.acceptsMouseMovedEvents = window.acceptsMouseMovedEvents
        let traceLog: TraceLog = TraceLog(url: output.appendingPathComponent("cursor-trace.jsonl"))
        trace = traceLog
        let monitor: Any? = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .scrollWheel, .keyDown]) { (event: NSEvent) -> NSEvent? in
            traceLog.input(event, model: model)
            return event
        }
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        select(threadA.id, model: model, source: "initial")
        guard await pinAtBottom(window: window) else {
            blocked("thread A did not lay out pinned at the bottom", output: output)
        }

        let runtime: ThreadRuntime = model.runtime(for: threadA.id)
        streamingRuntime = runtime
        let prompt: String = "Continue the plain-prose reply while the cursor moves between chats."
        runtime.rehearseTurn(prompt)
        note("stream-start", "thread=\(threadA.id.uuidString) running=\(runtime.isRunning) intervalMs=150 loop=true")
        let pieces: [String] = streamPieces()
        streamTask = Task { @MainActor in
            var index: Int = 0
            while !Task.isCancelled, Date.now < deadline {
                let piece: String = pieces[index % pieces.count]
                runtime.rehearse(.messageDelta(id: streamID, text: piece))
                index += 1
                try? await Task.sleep(for: .milliseconds(150))
            }
        }

        do {
            let ready = try await resolveReady(
                window: window,
                model: model,
                threadA: threadA.id,
                threadB: threadB.id,
                otherThreads: otherThreads.map(\.id),
                projects: [projectA.id, projectB.id]
            )
            try write(ready, named: "cursor-repro-ready.json", output: output)
            report.readyFiles.append("cursor-repro-ready.json")
            note("ready", "cursor-repro-ready.json; all points use CG global top-left coordinates")
            saveReport(to: output)
        } catch {
            blocked("could not resolve ready points: \(error.localizedDescription)", output: output)
        }

        while Date.now < deadline {
            if FileManager.default.fileExists(atPath: output.appendingPathComponent("cursor-repro-done").path) {
                note("done", "driver requested completion")
                stopStreaming()
                let finishDeadline = Date.now.addingTimeInterval(5)
                while runtime.isRunning, Date.now < finishDeadline {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                report.status = runtime.isRunning ? "completed-stream-still-running" : "completed"
                saveReport(to: output, listFiles: true)
                exit(0)
            }

            observeSelection(model: model, source: "event")

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("reset").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("reset"))
                await ensureActive(window)
                select(threadA.id, model: model, source: "reset")
                try? await Task.sleep(for: .milliseconds(100))
                do {
                    let ready = try await resolveReady(
                        window: window,
                        model: model,
                        threadA: threadA.id,
                        threadB: threadB.id,
                        otherThreads: otherThreads.map(\.id),
                        projects: [projectA.id, projectB.id]
                    )
                    guard runtime.isRunning else {
                        throw HarnessError(description: "thread A stopped streaming before ready2")
                    }
                    try write(ready, named: "cursor-repro-ready2.json", output: output)
                    report.readyFiles.append("cursor-repro-ready2.json")
                    note("ready2", "thread A shown and streaming; fresh points written")
                    saveReport(to: output)
                } catch {
                    blocked("reset could not resolve ready2: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("switch-programmatic").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("switch-programmatic"))
                select(threadB.id, model: model, source: "switch-programmatic")
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("threads-popover-prepare").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("threads-popover-prepare"))
                await ensureActive(window)
                if SettingsNavigation.shared.isPresented { WindowManager.shared.hideSettings() }
                do {
                    let buttonReady = try await resolveThreadsButtonReady(window: window, model: model)
                    try write(buttonReady, named: "cursor-repro-threads-button-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-threads-button-ready.json")
                    note("threads-popover-prepare", "sidebar collapsed; resolved=\(buttonReady.buttonResolved)")
                    saveReport(to: output)
                } catch {
                    blocked("threads-popover-prepare failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("threads-popover-open").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("threads-popover-open"))
                do {
                    let titles = [threadATitle, threadBTitle] + otherThreadTitles + secondaryThreadTitles
                    let popoverReady = try await resolvePopoverReady(
                        parent: window,
                        rowTitles: titles,
                        minHeight: 280
                    )
                    try write(popoverReady, named: "cursor-repro-threads-popover-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-threads-popover-ready.json")
                    note("threads-popover-open", "window=\(popoverReady.windowNumber) fieldResolved=\(popoverReady.fieldResolved) rowsResolved=\(popoverReady.rowsResolved) rows=\(popoverReady.rowPoints.count)")
                    saveReport(to: output)
                } catch {
                    blocked("threads-popover-open failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("threads-popover-close").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("threads-popover-close"))
                await closeActivePopover(parent: window)
                await restoreSidebar(window: window, model: model)
                await ensureActive(window)
                do {
                    let ack = StepAck(ok: true, readyAt: CACurrentMediaTime(), readyAtWallClock: Date.now.timeIntervalSince1970)
                    try write(ack, named: "cursor-repro-threads-popover-closed.json", output: output)
                    report.readyFiles.append("cursor-repro-threads-popover-closed.json")
                    note("threads-popover-close", "popover closed and sidebar restored")
                    saveReport(to: output)
                } catch {
                    blocked("threads-popover-close failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("models-popover-prepare").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("models-popover-prepare"))
                await ensureActive(window)
                do {
                    let buttonReady = try await resolveModelsAddButtonReady(window: window, model: model)
                    if buttonReady.skipped, let skipReason = buttonReady.skipReason {
                        report.skippedScenarios.append(["scenario": "models-add-popover", "reason": skipReason])
                        note("models-popover-skip", skipReason)
                    } else {
                        note("models-popover-prepare", "Settings > Models shown; resolved=\(buttonReady.buttonResolved)")
                    }
                    try write(buttonReady, named: "cursor-repro-models-button-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-models-button-ready.json")
                    saveReport(to: output)
                } catch {
                    blocked("models-popover-prepare failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("models-popover-open").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("models-popover-open"))
                do {
                    let titles = modelAddPopoverRowTitles(model: model)
                    let popoverReady = try await resolvePopoverReady(
                        parent: window,
                        rowTitles: titles,
                        minHeight: 180
                    )
                    try write(popoverReady, named: "cursor-repro-models-popover-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-models-popover-ready.json")
                    note("models-popover-open", "window=\(popoverReady.windowNumber) fieldResolved=\(popoverReady.fieldResolved) rowsResolved=\(popoverReady.rowsResolved) rows=\(popoverReady.rowPoints.count)")
                    saveReport(to: output)
                } catch {
                    blocked("models-popover-open failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("models-popover-close").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("models-popover-close"))
                await closeActivePopover(parent: window)
                await dismissSettingsToChat(window: window)
                SettingsNavigation.shared.page = .appearance
                await ensureActive(window)
                do {
                    let ack = StepAck(ok: true, readyAt: CACurrentMediaTime(), readyAtWallClock: Date.now.timeIntervalSince1970)
                    try write(ack, named: "cursor-repro-models-popover-closed.json", output: output)
                    report.readyFiles.append("cursor-repro-models-popover-closed.json")
                    note("models-popover-close", "popover closed and Settings hidden")
                    saveReport(to: output)
                } catch {
                    blocked("models-popover-close failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("settings-shortcut-prepare").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("settings-shortcut-prepare"))
                if SettingsNavigation.shared.isPresented {
                    await dismissSettingsToChat(window: window)
                }
                SettingsNavigation.shared.page = .appearance
                await ensureActive(window)
                do {
                    let composerReady = try await resolveComposerReady(window: window)
                    try write(composerReady, named: "cursor-repro-settings-composer-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-settings-composer-ready.json")
                    note("settings-shortcut-prepare", "composer point resolved")
                    saveReport(to: output)
                } catch {
                    blocked("settings-shortcut-prepare failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("settings-shortcut-open").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("settings-shortcut-open"))
                do {
                    let bodyReady = try await resolveSettingsBodyReady(window: window, model: model)
                    try write(bodyReady, named: "cursor-repro-settings-body-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-settings-body-ready.json")
                    note("settings-shortcut-open", "Settings confirmed shown; labelResolved=\(bodyReady.labelResolved)")
                    saveReport(to: output)
                } catch {
                    blocked("settings-shortcut-open failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("settings-shortcut-close").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("settings-shortcut-close"))
                await dismissSettingsToChat(window: window)
                await ensureActive(window)
                do {
                    let composerReady = try await resolveComposerReady(window: window)
                    try write(composerReady, named: "cursor-repro-settings-closed.json", output: output)
                    report.readyFiles.append("cursor-repro-settings-closed.json")
                    note("settings-shortcut-close", "Settings hidden; composer point resolved for cleanup")
                    saveReport(to: output)
                } catch {
                    blocked("settings-shortcut-close failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("settings-wheel-prepare").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("settings-wheel-prepare"))
                await ensureActive(window)
                do {
                    let wheelReady = try await resolveSettingsWheelReady(window: window, model: model)
                    try write(wheelReady, named: "cursor-repro-settings-wheel-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-settings-wheel-ready.json")
                    note("settings-wheel-prepare", "Settings > Providers shown; wheelSign=\(wheelReady.wheelSign) ticksToReach=\(wheelReady.ticksToReach) ticksToClear=\(wheelReady.ticksToClear)")
                    saveReport(to: output)
                } catch {
                    blocked("settings-wheel-prepare failed: \(error.localizedDescription)", output: output)
                }
            }

            let wheelQueryURL = output.appendingPathComponent("settings-wheel-query")
            if FileManager.default.fileExists(atPath: wheelQueryURL.path) {
                let rawSeq = (try? String(contentsOf: wheelQueryURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let seq = Int(rawSeq) ?? 0
                try? FileManager.default.removeItem(at: wheelQueryURL)
                do {
                    let state = try resolveSettingsWheelState(window: window, seq: seq)
                    try write(state, named: "cursor-repro-settings-wheel-state.json", output: output)
                    if !report.readyFiles.contains("cursor-repro-settings-wheel-state.json") {
                        report.readyFiles.append("cursor-repro-settings-wheel-state.json")
                    }
                } catch {
                    blocked("settings-wheel-query failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("settings-wheel-close").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("settings-wheel-close"))
                await closeSettingsWheel(window: window, model: model)
                await ensureActive(window)
                do {
                    let ack = StepAck(ok: true, readyAt: CACurrentMediaTime(), readyAtWallClock: Date.now.timeIntervalSince1970)
                    try write(ack, named: "cursor-repro-settings-wheel-closed.json", output: output)
                    report.readyFiles.append("cursor-repro-settings-wheel-closed.json")
                    note("settings-wheel-close", "Settings > Providers hidden and capture settings restored")
                    saveReport(to: output)
                } catch {
                    blocked("settings-wheel-close failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("new-group-keyboard-prepare").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("new-group-keyboard-prepare"))
                await ensureActive(window)
                do {
                    let buttonReady = try await resolveNewGroupButtonReady(window: window, model: model)
                    if buttonReady.skipped, let skipReason = buttonReady.skipReason {
                        report.skippedScenarios.append(["scenario": "new-group-keyboard", "reason": skipReason])
                        note("new-group-keyboard-skip", skipReason)
                    } else {
                        note("new-group-keyboard-prepare", "Settings > Models shown; resolved=\(buttonReady.buttonResolved)")
                    }
                    try write(buttonReady, named: "cursor-repro-new-group-button-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-new-group-button-ready.json")
                    saveReport(to: output)
                } catch {
                    blocked("new-group-keyboard-prepare failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("new-group-keyboard-open").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("new-group-keyboard-open"))
                do {
                    let fieldReady = try await resolveNewGroupFieldReady(window: window, model: model)
                    if fieldReady.skipped, let skipReason = fieldReady.skipReason {
                        report.skippedScenarios.append(["scenario": "new-group-keyboard", "reason": skipReason])
                        note("new-group-keyboard-skip", skipReason)
                    } else {
                        note("new-group-keyboard-open", "New group field shown; resolved=\(fieldReady.fieldResolved) hasCancelKey=\(fieldReady.hasCancelKey)")
                    }
                    try write(fieldReady, named: "cursor-repro-new-group-field-ready.json", output: output)
                    report.readyFiles.append("cursor-repro-new-group-field-ready.json")
                    saveReport(to: output)
                } catch {
                    blocked("new-group-keyboard-open failed: \(error.localizedDescription)", output: output)
                }
            }

            if FileManager.default.fileExists(atPath: output.appendingPathComponent("new-group-keyboard-close").path) {
                try? FileManager.default.removeItem(at: output.appendingPathComponent("new-group-keyboard-close"))
                let diagnosis = newGroupDiagnosis(window: window, model: model)
                note("new-group-keyboard-diagnose", diagnosis.summary)
                try? write(diagnosis, named: "cursor-repro-new-group-diagnosis.json", output: output)
                await closeNewGroupKeyboard(window: window, model: model)
                await ensureActive(window)
                do {
                    let ack = StepAck(ok: true, readyAt: CACurrentMediaTime(), readyAtWallClock: Date.now.timeIntervalSince1970)
                    try write(ack, named: "cursor-repro-new-group-closed.json", output: output)
                    report.readyFiles.append("cursor-repro-new-group-closed.json")
                    note("new-group-keyboard-close", "New group cleaned up and Settings hidden")
                    saveReport(to: output)
                } catch {
                    blocked("new-group-keyboard-close failed: \(error.localizedDescription)", output: output)
                }
            }

            try? await Task.sleep(for: .milliseconds(settingsWheelActive ? 5 : 25))
        }
        blocked("exceeded \(Int(budgetSeconds))s overall timeout", output: output)
    }

    private static func seedFinishedThreads(model: AppModel, threadA: ChatThread, otherThreads: [ChatThread]) async -> Bool {
        let runtimeA = model.runtime(for: threadA.id)
        await runtimeA.ensureLoaded()
        for (index, answer) in finishedReplies.enumerated() {
            guard await finishTurn(runtime: runtimeA, id: "cursor-seed-a-\(index)", user: "Give me a clear project update for section \(index + 1).", answer: answer) else {
                return false
            }
        }
        for (index, thread) in otherThreads.enumerated() {
            let runtime = model.runtime(for: thread.id)
            await runtime.ensureLoaded()
            guard await finishTurn(
                runtime: runtime,
                id: "cursor-seed-short-\(index)",
                user: "Summarize the small follow-up.",
                answer: "The short review is complete. The wording is plain, the spacing is settled, and the follow-up is recorded."
            ) else { return false }
        }
        let secondaryThreads = model.threads.filter { $0.projectID.map({ model.project($0)?.name == projectBName }) == true }
        for (index, thread) in secondaryThreads.enumerated() {
            let runtime = model.runtime(for: thread.id)
            await runtime.ensureLoaded()
            guard await finishTurn(
                runtime: runtime,
                id: "cursor-seed-secondary-\(index)",
                user: "Leave a brief status note.",
                answer: "The secondary project has a complete note and no work is still running."
            ) else { return false }
        }
        return true
    }

    private static func finishTurn(runtime: ThreadRuntime, id: String, user: String, answer: String) async -> Bool {
        runtime.rehearseTurn(user)
        runtime.rehearse(.messageDelta(id: id, text: answer))
        runtime.rehearse(.messageCompleted(id: id, text: ""))
        runtime.rehearse(.turnCompleted(status: .completed, error: nil))
        let finishDeadline = Date.now.addingTimeInterval(8)
        while runtime.isRunning, Date.now < finishDeadline {
            try? await Task.sleep(for: .milliseconds(40))
        }
        return !runtime.isRunning
    }

    private static let finishedReplies = [
        """
        The first review found a small spacing issue near the reply card. The text remains readable while the window changes size, and the controls keep their usual order.

        We compared the behavior with the [layout notes](https://example.com/cursor/layout) and kept the simplest arrangement. No provider work or repository changes are needed for this fixture.

        The paragraph wraps into several ordinary lines so the hover path visits real glyphs rather than an empty part of the view.
        """,
        """
        The second pass checked the sidebar and the conversation together. Selecting another chat leaves the current runtime alive, while the visible controls still respond in the usual way.

        A short link to the [interaction checklist](https://example.com/cursor/interaction) keeps the Markdown path represented without making the reply depend on it.

        This closing paragraph adds enough settled prose to make the later glyph measurement stable.
        """,
        """
        The third reply is deliberately plain. It has several sentences, a calm cadence, and no code blocks or tool results that could distract from the pointer measurement.

        The [capture notes](https://example.com/cursor/capture) describe the same screen-coordinate convention used by the external driver.

        A final line keeps this finished turn visibly separate from the next one.
        """,
        """
        The fourth reply is the hover target for this run. Its first paragraph stays close to the bottom of the finished history while the next turn starts below it.

        The text mentions the [cursor reference](https://example.com/cursor/reference) but this sentence remains ordinary prose, so the expected pointer is the I-beam rather than the hand.

        \(lastReplyMarker) while the surrounding words wrap naturally across the available chat width. This last paragraph gives the layout manager a clear used line fragment to measure.
        """,
    ]

    private static func streamPieces() -> [String] {
        (1...24).map { index in
            let paragraphBreak = index.isMultiple(of: 4) ? "\n\n" : " "
            return "Streaming passage \(index) adds more plain prose to the running reply while the hidden column stays mounted and its finished paragraphs remain available for layout. The sentence keeps moving without starting any provider work.\(paragraphBreak)"
        }
    }

    private static func ensureActive(_ window: NSWindow) async {
        for _ in 0..<24 {
            if NSApp.isActive, window.isKeyWindow { break }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(250))
        }
        try? await Task.sleep(for: .milliseconds(450))
    }

    private static func appWindow() -> NSWindow? {
        NSApp.windows
            .filter { $0.styleMask.contains(.titled) && $0.isVisible }
            .first(where: { $0.title == AppInfo.name })
    }

    private static func pinAtBottom(window: NSWindow) async -> Bool {
        let settleDeadline = Date.now.addingTimeInterval(8)
        var stableChecks = 0
        while Date.now < settleDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let scroll = timelineScroll(in: window), let document = scroll.documentView {
                let clip = scroll.contentView
                let bottom = NSRect(
                    x: clip.bounds.minX,
                    y: max(0, document.bounds.height - clip.bounds.height),
                    width: clip.bounds.width,
                    height: clip.bounds.height
                )
                clip.scroll(to: clip.constrainBoundsRect(bottom).origin)
                scroll.reflectScrolledClipView(clip)
                let gap = document.bounds.height - scroll.documentVisibleRect.maxY
                if gap <= 4 {
                    stableChecks += 1
                    if stableChecks >= 3 { return true }
                } else {
                    stableChecks = 0
                }
            } else {
                stableChecks = 0
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func timelineScroll(in window: NSWindow) -> NSScrollView? {
        findAll(NSScrollView.self, in: window.contentView)
            .filter {
                !$0.isHiddenOrHasHiddenAncestor
                    && $0.enclosingScrollView == nil
                    && !($0.documentView is ComposerNSTextView)
                    && $0.bounds.height > 120
                    && $0.bounds.width > 200
            }
            .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    private static func resolveReady(
        window: NSWindow,
        model: AppModel,
        threadA: UUID,
        threadB: UUID,
        otherThreads: [UUID],
        projects: [UUID]
    ) async throws -> Ready {
        var lastError = "view hierarchy is not laid out"
        let resolveDeadline = Date.now.addingTimeInterval(8)
        while Date.now < resolveDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            do {
                return try resolveReadyNow(
                    window: window,
                    model: model,
                    threadA: threadA,
                    threadB: threadB,
                    otherThreads: otherThreads,
                    projects: projects
                )
            } catch {
                lastError = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        throw HarnessError(description: lastError)
    }

    private static func resolveReadyNow(
        window: NSWindow,
        model: AppModel,
        threadA: UUID,
        threadB: UUID,
        otherThreads: [UUID],
        projects: [UUID]
    ) throws -> Ready {
        guard model.selectedThreadID == threadA else {
            throw HarnessError(description: "thread A is not selected")
        }
        guard model.runtime(for: threadA).isRunning else {
            throw HarnessError(description: "thread A is not streaming")
        }
        guard let scroll = timelineScroll(in: window) else {
            throw HarnessError(description: "visible chat timeline scroll view not found")
        }
        let textPoint = try renderedTextPoint(in: window)
        let accessibility = accessibilityEntries(in: window)
        let threadBTitle = try require(model.thread(threadB)?.title, "thread B title missing")
        let otherTitles = try otherThreads.map { id in
            try require(model.thread(id)?.title, "sidebar thread title missing for \(id.uuidString)")
        }
        let projectNames = try projects.map { id in
            try require(model.project(id)?.name, "project title missing for \(id.uuidString)")
        }
        var rowB = NSRect.zero
        var otherRows: [NSRect] = []
        var headers: [NSRect] = []
        var rowsResolved = true
        do {
            rowB = try rowFrame(title: threadBTitle, entries: accessibility, window: window)
            otherRows = try otherTitles.map { try rowFrame(title: $0, entries: accessibility, window: window) }
            headers = try projectNames.map { try projectTitleFrame(name: $0, entries: accessibility, window: window) }
        } catch {
            rowsResolved = false
            otherRows = []
            headers = []
            note("rows-unresolved", "\(error.localizedDescription); the driver resolves them through the system accessibility API")
        }
        guard let composer = findAll(ComposerNSTextView.self, in: window.contentView)
            .filter({ !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 20 && $0.bounds.height > 10 })
            .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        else {
            throw HarnessError(description: "visible composer text view not found")
        }

        let chatRect = scroll.convert(scroll.bounds, to: nil)
        let usable = NSRect(
            x: chatRect.minX + 36,
            y: chatRect.minY + 30,
            width: chatRect.width - 72,
            height: chatRect.height - 126
        )
        guard usable.width > 240, usable.height > 180 else {
            throw HarnessError(description: "chat pane is too small for six empty-chat points")
        }
        var emptyPoints: [Point] = []
        for y in [0.28, 0.76] as [CGFloat] {
            for x in [0.18, 0.5, 0.82] as [CGFloat] {
                let windowPoint = NSPoint(x: usable.minX + usable.width * x, y: usable.minY + usable.height * y)
                emptyPoints.append(cgPoint(windowPoint, window: window))
            }
        }
        let frame = window.frame
        return Ready(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: Rect(
                x: Double(frame.minX),
                y: Double(CGDisplayBounds(CGMainDisplayID()).height - frame.maxY),
                width: Double(frame.width),
                height: Double(frame.height)
            ),
            textPoint: textPoint,
            sidebarRowB: cgPoint(NSPoint(x: rowB.midX, y: rowB.midY)),
            sidebarRows: otherRows.map { cgPoint(NSPoint(x: $0.midX, y: $0.midY)) },
            projectHeaders: headers.map { cgPoint(NSPoint(x: $0.midX, y: $0.midY)) },
            emptyChatPoints: emptyPoints,
            composerPoint: cgPoint(composer.convert(composer.bounds.center, to: nil), window: window),
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970,
            threadA: threadA.uuidString,
            threadB: threadB.uuidString,
            coordinateSpace: "CG global top-left; y = CGMainDisplayID height - AppKit screen y",
            rowsResolved: rowsResolved,
            sidebarRowBTitle: threadBTitle,
            sidebarRowTitles: otherTitles,
            projectHeaderTitles: projectNames
        )
    }

    private static func renderedTextPoint(in window: NSWindow) throws -> Point {
        let views = findAll(LinkTextView.self, in: window.contentView).filter {
            !$0.isHiddenOrHasHiddenAncestor
                && $0.window === window
                && ($0.textStorage?.string ?? $0.string).contains(lastReplyMarker)
                && $0.bounds.width > 20
                && $0.bounds.height > 8
        }
        for view in views {
            guard let layoutManager = view.layoutManager,
                  let textContainer = view.textContainer,
                  view.textStorage != nil else { continue }
            layoutManager.ensureLayout(for: textContainer)
            let markerRange = (view.string as NSString).range(of: lastReplyMarker)
            guard markerRange.location != NSNotFound else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: markerRange, actualCharacterRange: nil)
            // The pinned thread keeps streaming, so the finished reply may have scrolled
            // away by the time ready2 is resolved; bring its first marker line back.
            var firstLine: NSRect?
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, stop in
                if usedRect.width > 8, usedRect.height > 4 { firstLine = usedRect; stop.pointee = true }
            }
            // Once continuous streaming scrolls the marker reply out of the unobstructed
            // viewport, calling scrollToVisible fights the 150ms pinned bottom stream; fall
            // through to a visible reply line near the bottom instead.
            guard let firstLine, view.visibleRect.insetBy(dx: 0, dy: 20).contains(firstLine) else { continue }
            var lines: [NSRect] = []
            layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, _ in
                if usedRect.width > 8, usedRect.height > 4, view.visibleRect.intersects(usedRect) {
                    lines.append(usedRect)
                }
            }
            for line in lines {
                let local = NSPoint(x: line.midX, y: line.midY)
                guard view.isOverText(at: local), !view.hasLink(at: local), view.headMention(at: local) == nil else { continue }
                let windowRect = view.convert(line, to: nil)
                guard let content = window.contentView else { continue }
                let unobstructedBounds = content.convert(content.bounds, to: nil).insetBy(dx: 0, dy: 80)
                guard unobstructedBounds.contains(NSPoint(x: windowRect.midX, y: windowRect.midY)) else { continue }
                return cgPoint(NSPoint(x: windowRect.midX, y: windowRect.midY), window: window)
            }
        }
        // The streaming reply can push the marked reply out of the mounted window; any visible
        // line of reply text in the shown column exercises the same hover path.
        let fallback = findAll(LinkTextView.self, in: window.contentView).filter {
            !$0.isHiddenOrHasHiddenAncestor && $0.window === window && $0.isSelectable
                && $0.bounds.width > 20 && $0.bounds.height > 8
        }
        for view in fallback {
            guard let layoutManager = view.layoutManager, let textContainer = view.textContainer,
                  let content = window.contentView,
                  (view.textStorage?.length ?? 0) > 0 else { continue }
            let unobstructedBounds = content.convert(content.bounds, to: nil).insetBy(dx: 0, dy: 80)
            layoutManager.ensureLayout(for: textContainer)
            var found: NSRect?
            let all = layoutManager.glyphRange(for: textContainer)
            layoutManager.enumerateLineFragments(forGlyphRange: all) { _, usedRect, _, _, stop in
                guard usedRect.width > 60, usedRect.height > 4,
                      view.visibleRect.insetBy(dx: 0, dy: 10).contains(usedRect) else { return }
                let probeLocal = NSPoint(x: usedRect.minX + 16, y: usedRect.midY)
                let probeWindow = view.convert(probeLocal, to: nil)
                if unobstructedBounds.contains(probeWindow),
                   view.isOverText(at: probeLocal),
                   !view.hasLink(at: probeLocal),
                   view.headMention(at: probeLocal) == nil {
                    found = usedRect
                    stop.pointee = true
                }
            }
            guard let line = found else { continue }
            let windowRect = view.convert(line, to: nil)
            WebsiteCaptures.log("cursor-repro text-point: marker line not visible; using a visible reply line")
            return cgPoint(NSPoint(x: windowRect.minX + 16, y: windowRect.midY), window: window)
        }
        throw HarnessError(description: "no visible rendered glyph line of reply text in thread A")
    }

    private struct AccessibilityEntry {
        let texts: [String]
        let role: NSAccessibility.Role?
        let frame: NSRect
    }

    private static func accessibilityEntries(in window: NSWindow) -> [AccessibilityEntry] {
        guard let root = window.contentView else { return [] }
        var entries: [AccessibilityEntry] = []
        var queue: [AnyObject] = [root]
        var visited = Set<ObjectIdentifier>()
        var cursor = 0
        while cursor < queue.count, cursor < 16_384 {
            let node = queue[cursor]
            cursor += 1
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            if let object = node as? NSObject {
                let texts = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"].compactMap { key in
                    (axValue(object, key) as? String).flatMap { $0.isEmpty ? nil : $0 }
                }
                let role = axValue(object, "accessibilityRole")
                    .flatMap { ($0 as? String).map(NSAccessibility.Role.init(rawValue:)) }
                var frame = (axValue(object, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
                if frame.width <= 1 || frame.height <= 1, let view = node as? NSView {
                    frame = window.convertToScreen(view.convert(view.bounds, to: nil))
                }
                if frame.width > 1, frame.height > 1, frame.intersects(window.frame) {
                    entries.append(AccessibilityEntry(texts: texts, role: role, frame: frame))
                }
                if let children = axValue(object, "accessibilityChildren") as? [Any] {
                    for child in children { queue.append(child as AnyObject) }
                }
            }
            if let view = node as? NSView {
                for subview in view.subviews { queue.append(subview) }
            }
        }
        return entries
    }

    private static func axValue(_ object: NSObject, _ key: String) -> Any? {
        guard object.responds(to: Selector(key)) else { return nil }
        return object.value(forKey: key)
    }

    private static func rowFrame(title: String, entries: [AccessibilityEntry], window: NSWindow) throws -> NSRect {
        let sidebarMaxX = window.frame.minX + SidebarLayout.defaultWidth + 40
        let inSidebar = entries.filter { $0.frame.midX < sidebarMaxX && $0.frame.height < 80 }
        // SwiftUI exposes a row as a button on some systems and as a group or cell holding the
        // title text on others; take the tightest element carrying the title.
        let tiers: [(AccessibilityEntry) -> Bool] = [
            { $0.role == .button && $0.texts.contains(title) },
            { $0.texts.contains(title) },
            { $0.texts.contains { $0.contains(title) } },
        ]
        for tier in tiers {
            let matches = inSidebar.filter(tier)
            if let row = matches.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                return row.frame
            }
        }
        let sample = inSidebar.prefix(60).map { "\($0.role?.rawValue ?? "-"):\($0.texts.joined(separator: "|"))" }
        if !loggedSidebarEntries { loggedSidebarEntries = true } else { throw HarnessError(description: "accessibility row not found for '\(title)'") }
        WebsiteCaptures.log("cursor-repro sidebar entries (\(inSidebar.count) of \(entries.count)): \(sample.joined(separator: " ; "))")
        throw HarnessError(description: "accessibility row not found for '\(title)'")
    }

    private static func projectTitleFrame(name: String, entries: [AccessibilityEntry], window: NSWindow) throws -> NSRect {
        let row = try rowFrame(title: name, entries: entries, window: window)
        let titles = entries.filter {
            $0.role == .staticText
                && $0.texts.contains(name)
                && $0.frame.intersects(row)
                && $0.frame.width < row.width
                && $0.frame.height <= row.height
        }
        // When the row itself was matched by its title text, that text is the target.
        return titles.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })?.frame ?? row
    }

    // CGEvent.location and the driver use global display coordinates with a top-left origin.
    private static func cgPoint(_ point: NSPoint, window: NSWindow) -> Point {
        let screen = window.convertToScreen(NSRect(origin: point, size: .zero)).origin
        return cgPoint(screen)
    }

    private static func cgPoint(_ appKitScreenPoint: NSPoint) -> Point {
        Point(
            x: Double(appKitScreenPoint.x),
            y: Double(CGDisplayBounds(CGMainDisplayID()).height - appKitScreenPoint.y)
        )
    }

    private static func findAll<View: NSView>(_ type: View.Type, in root: NSView?) -> [View] {
        guard let root else { return [] }
        var found: [View] = []
        if let match = root as? View { found.append(match) }
        for child in root.subviews { found.append(contentsOf: findAll(type, in: child)) }
        return found
    }

    private static func require(_ value: String?, _ message: String) throws -> String {
        guard let value, !value.isEmpty else { throw HarnessError(description: message) }
        return value
    }

    private static func select(_ id: UUID, model: AppModel, source: String) {
        let previous = model.selectedThreadID
        guard previous != id else {
            lastSelectedThreadID = id
            return
        }
        model.selectedThreadID = id
        lastSelectedThreadID = id
        trace?.threadSwitch(from: previous, to: id, source: source)
        note("thread-switch", "\(previous?.uuidString ?? "none") -> \(id.uuidString) source=\(source)")
    }

    private static func observeSelection(model: AppModel, source: String) {
        guard model.selectedThreadID != lastSelectedThreadID else { return }
        let previous = lastSelectedThreadID
        lastSelectedThreadID = model.selectedThreadID
        trace?.threadSwitch(from: previous, to: model.selectedThreadID, source: source)
        if let output = CaptureRun.outputDirectory {
            try? (model.selectedThreadID?.uuidString ?? "none").write(
                to: output.appendingPathComponent("selected-thread"), atomically: true, encoding: .utf8)
        }
        note("thread-switch", "\(previous?.uuidString ?? "none") -> \(model.selectedThreadID?.uuidString ?? "none") source=\(source)")
    }

    private static func cgRect(_ appKitScreenRect: NSRect) -> Rect {
        Rect(
            x: Double(appKitScreenRect.minX),
            y: Double(CGDisplayBounds(CGMainDisplayID()).height - appKitScreenRect.maxY),
            width: Double(appKitScreenRect.width),
            height: Double(appKitScreenRect.height)
        )
    }

    private static func screenRectFromGlobal(_ frame: CGRect, in window: NSWindow) -> NSRect? {
        guard let content = window.contentView, frame.width > 8, frame.height > 8 else { return nil }
        let local = content.isFlipped
            ? frame
            : NSRect(
                x: frame.minX,
                y: content.bounds.height - frame.maxY,
                width: frame.width,
                height: frame.height
            )
        return window.convertToScreen(content.convert(local, to: nil))
    }

    private static func resolveThreadsButtonReady(window: NSWindow, model: AppModel) async throws -> ButtonReady {
        WebsiteCaptures.threadsButtonFrame = nil
        if model.sidebar.isVisible {
            model.sidebar.toggle()
        }
        let buttonTitle = Chrome.localized("Threads")
        let settleDeadline = Date.now.addingTimeInterval(8)
        var previousGlobal: CGRect?
        var collapsedSince: Date?
        while Date.now < settleDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if !model.sidebar.isVisible, !model.sidebar.holdsTrafficLights, !model.sidebar.isSliding {
                if collapsedSince == nil { collapsedSince = .now }
                if let globalFrame = WebsiteCaptures.threadsButtonFrame,
                   globalFrame.width > 8, globalFrame.height > 8 {
                    if let prev = previousGlobal,
                       abs(globalFrame.midX - prev.midX) <= 0.5,
                       abs(globalFrame.midY - prev.midY) <= 0.5 {
                        // Let `.softAppear` finish before clicking the Threads button.
                        try? await Task.sleep(for: .milliseconds(350))
                        window.contentView?.layoutSubtreeIfNeeded()
                        let finalGlobal = WebsiteCaptures.threadsButtonFrame ?? globalFrame
                        if let screenRect = screenRectFromGlobal(finalGlobal, in: window) {
                            return ButtonReady(
                                pid: getpid(),
                                windowNumber: window.windowNumber,
                                windowFrame: cgRect(window.frame),
                                buttonPoint: cgPoint(screenRect.center),
                                buttonResolved: true,
                                buttonTitle: buttonTitle,
                                skipped: false,
                                skipReason: nil,
                                readyAt: CACurrentMediaTime(),
                                readyAtWallClock: Date.now.timeIntervalSince1970
                            )
                        }
                    }
                    previousGlobal = globalFrame
                } else if let collapsedSince, Date.now.timeIntervalSince(collapsedSince) >= 0.6 {
                    let entries = accessibilityEntries(in: window)
                    if let entry = entries.first(where: {
                        ($0.role == .button || $0.role == nil)
                            && ($0.texts.contains(buttonTitle) || $0.texts.contains("Threads"))
                    }) {
                        return ButtonReady(
                            pid: getpid(),
                            windowNumber: window.windowNumber,
                            windowFrame: cgRect(window.frame),
                            buttonPoint: cgPoint(entry.frame.center),
                            buttonResolved: true,
                            buttonTitle: buttonTitle,
                            skipped: false,
                            skipReason: nil,
                            readyAt: CACurrentMediaTime(),
                            readyAtWallClock: Date.now.timeIntervalSince1970
                        )
                    }
                    return ButtonReady(
                        pid: getpid(),
                        windowNumber: window.windowNumber,
                        windowFrame: cgRect(window.frame),
                        buttonPoint: Point(x: 0, y: 0),
                        buttonResolved: false,
                        buttonTitle: buttonTitle,
                        skipped: false,
                        skipReason: nil,
                        readyAt: CACurrentMediaTime(),
                        readyAtWallClock: Date.now.timeIntervalSince1970
                    )
                }
            } else {
                collapsedSince = nil
                previousGlobal = nil
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        throw HarnessError(description: "sidebar did not finish collapsing to show Threads button within 8s")
    }

    private static func restoreSidebar(window: NSWindow, model: AppModel) async {
        if !model.sidebar.isVisible {
            model.sidebar.toggle()
        }
        let restoreDeadline = Date.now.addingTimeInterval(6)
        while Date.now < restoreDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if model.sidebar.isVisible, model.sidebar.holdsTrafficLights, !model.sidebar.isSliding {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    private static func activePopoverWindow(parent: NSWindow) -> NSWindow? {
        let children = (parent.childWindows ?? []).filter { $0 !== parent && $0.isVisible }
        if let match = children.first(where: {
            $0.frame.width >= 180 && $0.frame.height >= 160
                && String(describing: type(of: $0)).localizedCaseInsensitiveContains("popover")
        }) {
            return match
        }
        if let match = children.first(where: { $0.frame.width >= 180 && $0.frame.height >= 160 }) {
            return match
        }
        return NSApp.windows.first { candidate in
            candidate !== parent
                && candidate.isVisible
                && candidate.frame.width >= 180
                && candidate.frame.height >= 160
                && (candidate.parent === parent || String(describing: type(of: candidate)).localizedCaseInsensitiveContains("popover"))
        }
    }

    private static func resolvePopoverReady(
        parent: NSWindow,
        rowTitles: [String],
        minHeight: CGFloat
    ) async throws -> PopoverReady {
        let openDeadline = Date.now.addingTimeInterval(8)
        var settledPopover: NSWindow?
        var previousFrame: NSRect?
        while Date.now < openDeadline {
            if let candidate = activePopoverWindow(parent: parent),
               candidate.frame.width >= 200,
               candidate.frame.height >= minHeight {
                candidate.contentView?.layoutSubtreeIfNeeded()
                if let prev = previousFrame,
                   abs(candidate.frame.width - prev.width) <= 0.5,
                   abs(candidate.frame.height - prev.height) <= 0.5 {
                    settledPopover = candidate
                    break
                }
                previousFrame = candidate.frame
            } else {
                previousFrame = nil
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard let popover = settledPopover else {
            throw HarnessError(description: "NSPopover window did not appear within 8s")
        }
        try? await Task.sleep(for: .milliseconds(250))
        popover.contentView?.layoutSubtreeIfNeeded()

        var fieldPoint = Point(x: 0, y: 0)
        var fieldResolved = false
        let textFields = findAll(NSTextField.self, in: popover.contentView).filter {
            !$0.isHiddenOrHasHiddenAncestor
                && $0.isEditable
                && $0.bounds.width > 60
                && $0.bounds.height > 10
        }
        if let topField = textFields.max(by: {
            popover.convertToScreen($0.convert($0.bounds, to: nil)).midY
                < popover.convertToScreen($1.convert($1.bounds, to: nil)).midY
        }) {
            let screenRect = popover.convertToScreen(topField.convert(topField.bounds, to: nil))
            fieldPoint = cgPoint(screenRect.center)
            fieldResolved = true
        }

        let entries = accessibilityEntries(in: popover)
        if !fieldResolved {
            if let axField = entries.first(where: {
                ($0.role == .textField || $0.role == NSAccessibility.Role(rawValue: "AXSearchField"))
                    && $0.frame.width > 60
            }) {
                fieldPoint = cgPoint(axField.frame.center)
                fieldResolved = true
            }
        }

        let popoverCGRect = cgRect(popover.frame)
        var rowPoints: [Point] = []
        var rowsResolved = false
        if fieldResolved {
            var matchedCGRects: [Rect] = []
            for title in rowTitles {
                let candidates = entries.filter { entry in
                    entry.frame.height >= 16 && entry.frame.height < 64
                        && (entry.texts.contains(title)
                            || entry.texts.contains(where: { $0.hasSuffix("、" + title) || $0.hasSuffix(", " + title) || $0.contains(title) }))
                }
                guard let tightest = candidates.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                    continue
                }
                let cg = cgRect(tightest.frame)
                let midY = cg.y + cg.height / 2
                guard midY > fieldPoint.y + 16 else { continue }
                if !matchedCGRects.contains(where: { abs(($0.y + $0.height / 2) - midY) < 14 }) {
                    matchedCGRects.append(cg)
                }
            }
            matchedCGRects.sort { ($0.y + $0.height / 2) < ($1.y + $1.height / 2) }
            if matchedCGRects.count >= 3 {
                let targetX = min(max(fieldPoint.x, popoverCGRect.x + 36), popoverCGRect.x + popoverCGRect.width - 36)
                var selected = Array(matchedCGRects.prefix(5))
                if !selected.contains(where: { ($0.y + $0.height / 2) - fieldPoint.y >= 120 }),
                   let deep = matchedCGRects.last(where: { ($0.y + $0.height / 2) - fieldPoint.y >= 120 }) {
                    selected.append(deep)
                }
                rowPoints = selected.map { rect in
                    Point(x: targetX, y: rect.y + rect.height / 2)
                }
                rowsResolved = rowPoints.contains { $0.y - fieldPoint.y >= 120 }
            }
        }

        return PopoverReady(
            pid: getpid(),
            windowNumber: popover.windowNumber,
            parentWindowNumber: parent.windowNumber,
            popoverFrame: popoverCGRect,
            fieldPoint: fieldPoint,
            fieldResolved: fieldResolved,
            rowPoints: rowPoints,
            rowsResolved: rowsResolved,
            rowTitles: rowTitles,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func closeActivePopover(parent: NSWindow) async {
        let naturalCloseDeadline = Date.now.addingTimeInterval(0.35)
        while Date.now < naturalCloseDeadline {
            if activePopoverWindow(parent: parent) == nil { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let popover = activePopoverWindow(parent: parent) {
            popover.makeFirstResponder(nil)
            popover.performClose(nil)
            if popover.isVisible { popover.close() }
        }
        let forceDeadline = Date.now.addingTimeInterval(2)
        while Date.now < forceDeadline {
            if activePopoverWindow(parent: parent) == nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func modelAddPopoverRowTitles(model: AppModel) -> [String] {
        let pinned = Set(model.settings.modelList)
        let available = Set(model.providers.availableProviders)
        let providers = ProviderKind.alphabetical.filter { available.contains($0) }
        var titles: [String] = []
        for provider in providers {
            let options = model.pickerModels(for: provider)
            guard !options.isEmpty else { continue }
            for option in options {
                let displayName = option.label(among: options)
                let pin = ModelPin(provider: provider, modelID: option.id)
                let axLabel = pinned.contains(pin)
                    ? "\(displayName), \(Chrome.localized("Already in the model picker"))"
                    : String(format: Chrome.localized("Add %@ to the model picker"), displayName)
                titles.append(axLabel)
                if !titles.contains(displayName) {
                    titles.append(displayName)
                }
                if titles.count >= 24 { return titles }
            }
        }
        return titles
    }

    private static func resolveModelsAddButtonReady(window: NSWindow, model: AppModel) async throws -> ButtonReady {
        let buttonTitle = Chrome.localized("Add a model")
        let available = Set(model.providers.availableProviders)
        let providers = ProviderKind.alphabetical.filter { available.contains($0) }
        let totalRows = providers.reduce(0) { $0 + model.pickerModels(for: $1).count }
        guard !providers.isEmpty, totalRows >= 3 else {
            return ButtonReady(
                pid: getpid(),
                windowNumber: window.windowNumber,
                windowFrame: cgRect(window.frame),
                buttonPoint: Point(x: 0, y: 0),
                buttonResolved: false,
                buttonTitle: buttonTitle,
                skipped: true,
                skipReason: "capture library has fewer than 3 provider catalog models available",
                readyAt: CACurrentMediaTime(),
                readyAtWallClock: Date.now.timeIntervalSince1970
            )
        }
        if model.settings.modelList.isEmpty,
           let firstProvider = providers.first,
           let firstModel = model.pickerModels(for: firstProvider).first {
            model.settings.addToModelList(ModelPin(provider: firstProvider, modelID: firstModel.id))
        }

        WindowManager.shared.showSettings(page: .models)
        let showDeadline = Date.now.addingTimeInterval(6)
        while Date.now < showDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if SettingsNavigation.shared.isPresented, SettingsNavigation.shared.page == .models {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard SettingsNavigation.shared.isPresented, SettingsNavigation.shared.page == .models else {
            throw HarnessError(description: "Settings > Models did not present within 6s")
        }
        try? await Task.sleep(for: .milliseconds(350))
        window.contentView?.layoutSubtreeIfNeeded()

        let detailMinX = window.frame.minX + max(model.sidebar.width, 212) + Chrome.sidebarTrayInset
        let entries = accessibilityEntries(in: window).filter { $0.frame.midX > detailMinX }
        if let button = entries.first(where: {
            $0.role == .button && ($0.texts.contains(buttonTitle) || $0.texts.contains("Add a model"))
        }) ?? entries.first(where: {
            $0.texts.contains(buttonTitle) || $0.texts.contains("Add a model")
        }) {
            return ButtonReady(
                pid: getpid(),
                windowNumber: window.windowNumber,
                windowFrame: cgRect(window.frame),
                buttonPoint: cgPoint(button.frame.center),
                buttonResolved: true,
                buttonTitle: buttonTitle,
                skipped: false,
                skipReason: nil,
                readyAt: CACurrentMediaTime(),
                readyAtWallClock: Date.now.timeIntervalSince1970
            )
        }

        return ButtonReady(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: cgRect(window.frame),
            buttonPoint: Point(x: 0, y: 0),
            buttonResolved: false,
            buttonTitle: buttonTitle,
            skipped: false,
            skipReason: nil,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func dismissSettingsToChat(window: NSWindow) async {
        WindowManager.shared.hideSettings()
        let dismissDeadline = Date.now.addingTimeInterval(4)
        while Date.now < dismissDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if !SettingsNavigation.shared.isPresented { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    private static func resolveComposerReady(window: NSWindow) async throws -> ComposerReady {
        let resolveDeadline = Date.now.addingTimeInterval(6)
        while Date.now < resolveDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if let composer = findAll(ComposerNSTextView.self, in: window.contentView)
                .filter({ !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 20 && $0.bounds.height > 10 })
                .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) {
                return ComposerReady(
                    pid: getpid(),
                    windowNumber: window.windowNumber,
                    windowFrame: cgRect(window.frame),
                    composerPoint: cgPoint(composer.convert(composer.bounds.center, to: nil), window: window),
                    readyAt: CACurrentMediaTime(),
                    readyAtWallClock: Date.now.timeIntervalSince1970
                )
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        throw HarnessError(description: "visible composer text view not found")
    }

    private static func resolveSettingsBodyReady(window: NSWindow, model: AppModel) async throws -> SettingsBodyReady {
        let openDeadline = Date.now.addingTimeInterval(5)
        while Date.now < openDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if SettingsNavigation.shared.isPresented { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        guard SettingsNavigation.shared.isPresented else {
            throw HarnessError(description: "Cmd+, did not open Settings within 5s")
        }
        try? await Task.sleep(for: .milliseconds(350))
        window.contentView?.layoutSubtreeIfNeeded()

        let sidebarRight = max(model.sidebar.width, 212) + Chrome.sidebarTrayInset
        let detailWidth = window.frame.width - sidebarRight
        let detailMidX = sidebarRight + detailWidth / 2
        let contentHalfWidth: CGFloat = 340
        let leftMarginX = (sidebarRight + max(sidebarRight + 36, detailMidX - contentHalfWidth)) / 2
        let rightMarginX = (min(window.frame.width - 36, detailMidX + contentHalfWidth) + window.frame.width) / 2
        let upperWindowPoint = NSPoint(x: leftMarginX, y: window.frame.height * 0.62)
        let lowerWindowPoint = NSPoint(x: leftMarginX, y: window.frame.height * 0.40)
        let rightWindowPoint = NSPoint(x: rightMarginX, y: window.frame.height * 0.52)

        for candidate in [upperWindowPoint, lowerWindowPoint, rightWindowPoint] {
            if let hit = window.contentView?.hitTest(candidate),
               hit is NSTextField || hit is NSTextView {
                throw HarnessError(description: "Settings margin point \(candidate) unexpectedly hit a text control")
            }
        }

        let labelTitles = [
            Chrome.localized("App language"),
            Chrome.localized("Theme"),
            Chrome.localized("App icon"),
            Chrome.localized("Transparency"),
        ]
        let minScreenDetailX = window.frame.minX + sidebarRight + 24
        let entries = accessibilityEntries(in: window).filter {
            $0.frame.midX > minScreenDetailX
                && $0.frame.midX < window.frame.maxX - 160
                && $0.frame.midY > window.frame.minY + 120
                && $0.frame.midY < window.frame.maxY - 80
        }
        var rowLabelPoint = Point(x: 0, y: 0)
        var labelResolved = false
        for title in labelTitles {
            if let match = entries.first(where: { $0.role == .staticText && $0.texts.contains(title) })
                ?? entries.first(where: { $0.texts.contains(title) }) {
                rowLabelPoint = cgPoint(match.frame.center)
                labelResolved = true
                break
            }
        }

        return SettingsBodyReady(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: cgRect(window.frame),
            leftMarginPoint: cgPoint(upperWindowPoint, window: window),
            lowerLeftMarginPoint: cgPoint(lowerWindowPoint, window: window),
            rightMarginPoint: cgPoint(rightWindowPoint, window: window),
            rowLabelPoint: rowLabelPoint,
            labelResolved: labelResolved,
            labelTitles: labelTitles,
            minDetailX: Double(minScreenDetailX),
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func appKitScreenPoint(_ cg: Point) -> NSPoint {
        NSPoint(
            x: cg.x,
            y: Double(CGDisplayBounds(CGMainDisplayID()).height) - cg.y
        )
    }

    private static func settingsDetailScrollView(in window: NSWindow, model: AppModel) -> NSScrollView? {
        let detailMinX = max(model.sidebar.width, 212) + Chrome.sidebarTrayInset
        let candidates = findAll(NSScrollView.self, in: window.contentView).filter {
            !$0.isHiddenOrHasHiddenAncestor
                && $0.enclosingScrollView == nil
                && !($0.documentView is ComposerNSTextView)
                && $0.bounds.width > 360
                && $0.bounds.height > 280
                && $0.convert($0.bounds, to: nil).midX > detailMinX
                && findAll(LinkTextView.self, in: $0.documentView).isEmpty
        }
        if let withEditableField = candidates.last(where: {
            !findAll(NSTextField.self, in: $0.documentView).filter({ !$0.isHiddenOrHasHiddenAncestor && $0.isEditable }).isEmpty
        }) {
            return withEditableField
        }
        return candidates.last
    }

    private static func resolveSettingsWheelReady(window: NSWindow, model: AppModel) async throws -> SettingsWheelReady {
        // Without binary-path fields, Command Code is the provider card with an always-visible
        // editable API key NSTextField. Temporarily disable Codex and Claude so Command Code sits
        // inside the initial scroll viewport below Antigravity, while keeping enough providers
        // enabled below it for ample scroll travel; restore all changed providers on close.
        let disableForWheel: [ProviderKind] = [.codex, .claude]
        let enableForWheel: [ProviderKind] = [.antigravity, .commandcode, .copilot, .devin, .grok, .opencode, .pi]
        settingsWheelSavedProviders = [:]
        for provider in disableForWheel + enableForWheel {
            settingsWheelSavedProviders[provider] = model.settings.isEnabled(provider)
        }
        settingsWheelSavedUsage = model.settings.showsProviderUsage
        model.settings.showsProviderUsage = false
        for provider in disableForWheel where model.settings.isEnabled(provider) {
            model.settings.setEnabled(false, for: provider)
        }
        for provider in enableForWheel where !model.settings.isEnabled(provider) {
            model.settings.setEnabled(true, for: provider)
        }

        WindowManager.shared.showSettings(page: .providers)
        let settleDeadline = Date.now.addingTimeInterval(8)
        var previousFieldMidY: Double?
        var settledScroll: NSScrollView?
        var settledField: NSTextField?
        var settledFieldCG = Rect(x: 0, y: 0, width: 0, height: 0)
        var settledScrollCG = Rect(x: 0, y: 0, width: 0, height: 0)

        while Date.now < settleDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if SettingsNavigation.shared.isPresented,
               SettingsNavigation.shared.page == .providers,
               let scroll = settingsDetailScrollView(in: window, model: model),
               let document = scroll.documentView {
                scroll.layoutSubtreeIfNeeded()
                let clipHeight = scroll.contentView.bounds.height
                let docHeight = document.bounds.height
                let scrollCG = cgRect(window.convertToScreen(scroll.convert(scroll.bounds, to: nil)))
                let fields = findAll(NSTextField.self, in: document).filter {
                    !$0.isHiddenOrHasHiddenAncestor
                        && $0.isEditable
                        && $0.bounds.width >= 80
                        && $0.bounds.height >= 12
                }
                let ranked: [(field: NSTextField, cg: Rect)] = fields.map { field in
                    (field, cgRect(window.convertToScreen(field.convert(field.bounds, to: nil))))
                }.sorted { $0.cg.y < $1.cg.y }

                if docHeight > clipHeight + 240,
                   let match = ranked.first(where: {
                       $0.cg.y >= scrollCG.y + 120 && $0.cg.y + $0.cg.height <= scrollCG.y + scrollCG.height - 40
                   }) {
                    let midY = match.cg.y + match.cg.height / 2
                    if let prev = previousFieldMidY, abs(midY - prev) <= 0.5 {
                        settledScroll = scroll
                        settledField = match.field
                        settledFieldCG = match.cg
                        settledScrollCG = scrollCG
                        break
                    }
                    previousFieldMidY = midY
                } else {
                    previousFieldMidY = nil
                }
            } else {
                previousFieldMidY = nil
            }
            try? await Task.sleep(for: .milliseconds(80))
        }

        guard let scroll = settledScroll, let targetField = settledField else {
            throw HarnessError(description: "Settings > Providers did not lay out a scrollable TextField within 8s")
        }

        if scroll.verticalLineScroll > 14 {
            scroll.verticalLineScroll = 10
        }
        let lineScroll = Double(max(8, scroll.verticalLineScroll))
        let offsetAbove = max(20.0, min(42.0, (lineScroll * 2.4).rounded()))
        let candidateX = settledFieldCG.x + settledFieldCG.width / 2
        var chosenPoint: Point?
        for step in 0..<5 {
            let candidateY = settledFieldCG.y - offsetAbove - Double(step * 8)
            guard candidateY >= settledScrollCG.y + 84 else { break }
            let primary = Point(x: candidateX, y: candidateY)
            let shifted = Point(x: candidateX + 6, y: candidateY)
            if CursorReclaimer.textOwner(in: window, atScreenPoint: appKitScreenPoint(primary)) == nil,
               CursorReclaimer.textOwner(in: window, atScreenPoint: appKitScreenPoint(shifted)) == nil {
                chosenPoint = primary
                break
            }
        }
        guard let point = chosenPoint else {
            throw HarnessError(description: "could not find a non-text pointer point above the Settings > Providers TextField")
        }

        let clipMinY = Double(scroll.contentView.bounds.minY)
        let maxClipY = Double((scroll.documentView?.bounds.height ?? 0) - scroll.contentView.bounds.height)
        let clearTravel = (settledFieldCG.y + settledFieldCG.height + 20.0) - point.y
        guard maxClipY - clipMinY >= clearTravel + 40 else {
            throw HarnessError(description: "Settings > Providers scroll content lacks room (\(maxClipY - clipMinY)pt) to clear the TextField")
        }

        let wheelSign: Int32 = -1
        let ticksToReach = max(1, Int(ceil((settledFieldCG.y - point.y) / lineScroll)))
        let ticksToClear = max(ticksToReach + 1, Int(ceil(((settledFieldCG.y + settledFieldCG.height + 16.0) - point.y) / lineScroll)))

        settingsWheelScroll = scroll
        settingsWheelField = targetField
        settingsWheelPointScreen = appKitScreenPoint(point)
        settingsWheelActive = true

        return SettingsWheelReady(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: cgRect(window.frame),
            scrollFrame: settledScrollCG,
            point: point,
            fieldFrame: settledFieldCG,
            wheelSign: wheelSign,
            lineScroll: lineScroll,
            ticksToReach: ticksToReach,
            ticksToClear: ticksToClear,
            clipMinY: clipMinY,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func resolveSettingsWheelState(window: NSWindow, seq: Int) throws -> SettingsWheelState {
        window.contentView?.layoutSubtreeIfNeeded()
        guard let scroll = settingsWheelScroll else {
            throw HarnessError(description: "settings-wheel scroll view is no longer mounted")
        }
        scroll.layoutSubtreeIfNeeded()
        let activeField: NSTextField
        if let cached = settingsWheelField, !cached.isHiddenOrHasHiddenAncestor, cached.window === window {
            activeField = cached
        } else if let fallback = findAll(NSTextField.self, in: scroll.documentView)
            .filter({ !$0.isHiddenOrHasHiddenAncestor && $0.isEditable && $0.bounds.width >= 80 && $0.bounds.height >= 12 })
            .min(by: {
                cgRect(window.convertToScreen($0.convert($0.bounds, to: nil))).y
                    < cgRect(window.convertToScreen($1.convert($1.bounds, to: nil))).y
            }) {
            settingsWheelField = fallback
            activeField = fallback
        } else {
            throw HarnessError(description: "settings-wheel target TextField is no longer mounted")
        }

        let fieldCG = cgRect(window.convertToScreen(activeField.convert(activeField.bounds, to: nil)))
        let textAtPoint = CursorReclaimer.textOwner(in: window, atScreenPoint: settingsWheelPointScreen) != nil
        let clipMinY = Double(scroll.contentView.bounds.minY)
        return SettingsWheelState(
            seq: seq,
            fieldFrame: fieldCG,
            textAtPoint: textAtPoint,
            clipMinY: clipMinY,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func closeSettingsWheel(window: NSWindow, model: AppModel) async {
        settingsWheelActive = false
        settingsWheelScroll = nil
        settingsWheelField = nil
        for (provider, wasEnabled) in settingsWheelSavedProviders where model.settings.isEnabled(provider) != wasEnabled {
            model.settings.setEnabled(wasEnabled, for: provider)
        }
        settingsWheelSavedProviders = [:]
        if model.settings.showsProviderUsage != settingsWheelSavedUsage {
            model.settings.showsProviderUsage = settingsWheelSavedUsage
        }
        await dismissSettingsToChat(window: window)
        SettingsNavigation.shared.page = .appearance
    }

    private static func resolveNewGroupButtonReady(window: NSWindow, model: AppModel) async throws -> ButtonReady {
        let buttonTitle = Chrome.localized("New group")
        for section in model.settings.modelSections {
            model.settings.removeModelSection(section.id)
        }
        CaptureRun.defaults?.set("all", forKey: "modelsSettingsSelectedGroup")
        if model.settings.modelList.isEmpty {
            model.settings.addToModelList(ModelPin(provider: .claude, modelID: "opus"))
        }

        WindowManager.shared.showSettings(page: .models)
        let showDeadline = Date.now.addingTimeInterval(6)
        while Date.now < showDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if SettingsNavigation.shared.isPresented, SettingsNavigation.shared.page == .models {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard SettingsNavigation.shared.isPresented, SettingsNavigation.shared.page == .models else {
            throw HarnessError(description: "Settings > Models did not present within 6s for new-group-keyboard")
        }
        try? await Task.sleep(for: .milliseconds(350))
        window.contentView?.layoutSubtreeIfNeeded()

        let detailMinX = window.frame.minX + max(model.sidebar.width, 212) + Chrome.sidebarTrayInset
        let entries = accessibilityEntries(in: window).filter {
            $0.frame.midX > detailMinX && $0.frame.height < 80
        }
        if let button = entries.first(where: {
            $0.role == .button && ($0.texts.contains(buttonTitle) || $0.texts.contains("New group"))
        }) ?? entries.first(where: {
            $0.texts.contains(buttonTitle) || $0.texts.contains("New group")
        }) {
            return ButtonReady(
                pid: getpid(),
                windowNumber: window.windowNumber,
                windowFrame: cgRect(window.frame),
                buttonPoint: cgPoint(button.frame.center),
                buttonResolved: true,
                buttonTitle: buttonTitle,
                skipped: false,
                skipReason: nil,
                readyAt: CACurrentMediaTime(),
                readyAtWallClock: Date.now.timeIntervalSince1970
            )
        }

        return ButtonReady(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: cgRect(window.frame),
            buttonPoint: Point(x: 0, y: 0),
            buttonResolved: false,
            buttonTitle: buttonTitle,
            skipped: false,
            skipReason: nil,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func resolveNewGroupFieldReady(window: NSWindow, model: AppModel) async throws -> NewGroupFieldReady {
        let fieldLabel = Chrome.localized("Group name")
        let detailMinX = window.frame.minX + max(model.sidebar.width, 212) + Chrome.sidebarTrayInset
        let settleDeadline = Date.now.addingTimeInterval(5)
        var previousScreenRect: NSRect?

        while Date.now < settleDeadline {
            window.contentView?.layoutSubtreeIfNeeded()
            let responderField = (window.firstResponder as? NSTextView)?.delegate as? NSTextField
            let scrollRoot = settingsDetailScrollView(in: window, model: model)?.documentView ?? window.contentView
            let candidateField = [responderField].compactMap { $0 }.first(where: {
                !$0.isHiddenOrHasHiddenAncestor
                    && $0.window === window
                    && $0.bounds.width > 20
                    && $0.bounds.height > 10
                    && window.convertToScreen($0.convert($0.bounds, to: nil)).midX > detailMinX
            }) ?? findAll(NSTextField.self, in: scrollRoot).first(where: {
                !$0.isHiddenOrHasHiddenAncestor
                    && $0.isEditable
                    && $0.window === window
                    && $0.bounds.width > 20
                    && $0.bounds.height > 10
                    && window.convertToScreen($0.convert($0.bounds, to: nil)).midX > detailMinX
            })

            if let field = candidateField {
                let screenRect = window.convertToScreen(field.convert(field.bounds, to: nil))
                if let prev = previousScreenRect,
                   abs(screenRect.midX - prev.midX) <= 0.5,
                   abs(screenRect.midY - prev.midY) <= 0.5 {
                    let fieldCG = cgRect(screenRect)
                    let targetX = fieldCG.x + min(24.0, max(8.0, fieldCG.width * 0.35))
                    let targetPoint = Point(x: targetX, y: fieldCG.y + fieldCG.height / 2)
                    return NewGroupFieldReady(
                        pid: getpid(),
                        windowNumber: window.windowNumber,
                        windowFrame: cgRect(window.frame),
                        fieldFrame: fieldCG,
                        fieldPoint: targetPoint,
                        fieldResolved: true,
                        fieldLabel: fieldLabel,
                        hasCancelKey: false,
                        skipped: false,
                        skipReason: nil,
                        readyAt: CACurrentMediaTime(),
                        readyAtWallClock: Date.now.timeIntervalSince1970
                    )
                }
                previousScreenRect = screenRect
            } else {
                previousScreenRect = nil
            }
            try? await Task.sleep(for: .milliseconds(80))
        }

        if model.settings.modelSections.isEmpty {
            return NewGroupFieldReady(
                pid: getpid(),
                windowNumber: window.windowNumber,
                windowFrame: cgRect(window.frame),
                fieldFrame: Rect(x: 0, y: 0, width: 0, height: 0),
                fieldPoint: Point(x: 0, y: 0),
                fieldResolved: false,
                fieldLabel: fieldLabel,
                hasCancelKey: false,
                skipped: true,
                skipReason: "clicking New group did not create a model group section in Settings > Models",
                readyAt: CACurrentMediaTime(),
                readyAtWallClock: Date.now.timeIntervalSince1970
            )
        }

        return NewGroupFieldReady(
            pid: getpid(),
            windowNumber: window.windowNumber,
            windowFrame: cgRect(window.frame),
            fieldFrame: Rect(x: 0, y: 0, width: 0, height: 0),
            fieldPoint: Point(x: 0, y: 0),
            fieldResolved: false,
            fieldLabel: fieldLabel,
            hasCancelKey: false,
            skipped: false,
            skipReason: nil,
            readyAt: CACurrentMediaTime(),
            readyAtWallClock: Date.now.timeIntervalSince1970
        )
    }

    private static func closeNewGroupKeyboard(window: NSWindow, model: AppModel) async {
        for section in model.settings.modelSections {
            model.settings.removeModelSection(section.id)
        }
        CaptureRun.defaults?.set("all", forKey: "modelsSettingsSelectedGroup")
        await dismissSettingsToChat(window: window)
        SettingsNavigation.shared.page = .appearance
    }

    /// What stands at the field point after the keyboard step: whether the rename committed and
    /// every live AppKit text field in the window, so a field the keyboard did not take away (or one
    /// SwiftUI left behind) is told apart from a cursor nobody took down.
    private struct NewGroupDiagnosis: Encodable {
        struct Field: Encodable {
            let className: String
            let value: String
            let placeholder: String
            let editable: Bool
            let hidden: Bool
            let alpha: Double
            let editing: Bool
            /// CG global top-left coordinates, like every point the driver uses.
            let frame: Rect
        }

        let sectionNames: [String]
        let firstResponder: String
        let fields: [Field]

        var summary: String {
            let described = fields.map { field in
                "\(field.className) value='\(field.value)' placeholder='\(field.placeholder)' editable=\(field.editable) "
                    + "hidden=\(field.hidden) alpha=\(String(format: "%.2f", field.alpha)) editing=\(field.editing) "
                    + "cg=(\(Int(field.frame.x)),\(Int(field.frame.y)) \(Int(field.frame.width))x\(Int(field.frame.height)))"
            }
            return "sections=\(sectionNames) firstResponder=\(firstResponder) fields=[\(described.joined(separator: " | "))]"
        }
    }

    private static func newGroupDiagnosis(window: NSWindow, model: AppModel) -> NewGroupDiagnosis {
        let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
        var fields: [NewGroupDiagnosis.Field] = []
        func walk(_ view: NSView, depth: Int) {
            guard depth < 64 else { return }
            if let field = view as? NSTextField, field.isEditable || field.isSelectable {
                let rect = window.convertToScreen(field.convert(field.bounds, to: nil))
                var alpha = field.alphaValue
                var ancestor = field.superview
                while let next = ancestor {
                    alpha *= next.alphaValue
                    ancestor = next.superview
                }
                fields.append(NewGroupDiagnosis.Field(
                    className: String(describing: type(of: field)),
                    value: field.stringValue,
                    placeholder: field.placeholderString ?? "",
                    editable: field.isEditable,
                    hidden: field.isHiddenOrHasHiddenAncestor,
                    alpha: Double(alpha),
                    editing: field.currentEditor() != nil,
                    frame: Rect(x: Double(rect.minX), y: Double(screenTop - rect.maxY), width: Double(rect.width), height: Double(rect.height))
                ))
            }
            for subview in view.subviews { walk(subview, depth: depth + 1) }
        }
        if let root = window.contentView?.superview ?? window.contentView { walk(root, depth: 0) }
        return NewGroupDiagnosis(
            sectionNames: model.settings.modelSections.map(\.name),
            firstResponder: window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
            fields: fields
        )
    }

    private static func stopStreaming() {
        streamTask?.cancel()
        streamTask = nil
        guard let runtime = streamingRuntime, runtime.isRunning else { return }
        runtime.rehearse(.messageCompleted(id: streamID, text: ""))
        runtime.rehearse(.turnCompleted(status: .completed, error: nil))
    }

    private static func write<Value: Encodable>(_ value: Value, named name: String, output: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: output.appendingPathComponent(name), options: .atomic)
    }

    private static func note(_ name: String, _ detail: String) {
        WebsiteCaptures.log("cursor-repro \(name): \(detail)")
        report.notes.append(["name": name, "detail": detail])
    }

    private static func saveReport(to output: URL, listFiles: Bool = false) {
        report.reclaimCount = CursorReclaimer.reclaimCount
        report.reclaimerStats = CursorReclaimer.debugStats
        if listFiles {
            report.files = ((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? []).sorted()
        }
        try? write(report, named: "cursor-repro.json", output: output)
    }

    private static func blocked(_ reason: String, output: URL) -> Never {
        stopStreaming()
        report.status = "blocked"
        report.blockedReason = reason
        note("blocked", reason)
        saveReport(to: output, listFiles: true)
        try? write(["reason": reason], named: "cursor-repro-blocked.json", output: output)
        WebsiteCaptures.log("cursor-repro blocked: \(reason)")
        exit(2)
    }
}

private extension NSEvent.EventType {
    var traceName: String {
        switch self {
        case .mouseMoved: "mouseMoved"
        case .leftMouseDown: "leftMouseDown"
        case .leftMouseUp: "leftMouseUp"
        case .scrollWheel: "scrollWheel"
        case .keyDown: "keyDown"
        default: "other"
        }
    }
}

private extension NSRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }
}
#endif
