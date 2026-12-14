import AppKit
import Darwin
import Foundation
import os

/// Capture-only runtime probe and windowed-mode driver for the offline Hydra scale benchmark.
///
/// Active only in Debug builds when `CaptureRun.isIsolated` is true:
/// - `TIVANO_SCALE_PROBE_OUTPUT=<file>`: samples main-thread dispatch latency every 5 ms
///   from a dedicated background thread and appends 1 Hz NDJSON snapshots (memory footprint,
///   resident size, open file descriptors, thread count, latency histogram/stall counters,
///   per-stall events >= 33 ms, and lead-rotation timestamps) from a background serial queue,
///   plus a header recording `RLIMIT_NOFILE` and a final summary line flushing pending events
///   on termination.
/// - `TIVANO_SCALE_WINDOW=1` (control-replay only): keeps `.regular` activation policy,
///   opens the normal main window at a fixed `1600 x 1000` frame with the sidebar expanded
///   (brought to front once at launch), and rotates selection across lead threads every
///   `TIVANO_SCALE_ROTATE_SECONDS` seconds (default 5 s) so streaming timelines, sub-agent
///   cards, sidebar rows, and weather render during the run.
@MainActor
enum ScaleProbe {
    #if DEBUG
    private static let fixedWindowSize = NSSize(width: 1600, height: 1000)
    private static let defaultRotateSeconds: Double = 5.0

    nonisolated private static let activeEngine = OSAllocatedUnfairLock<ScaleProbeEngine?>(initialState: nil)
    private static var hasAttemptedStart = false
    private static var hasConfiguredWindow = false
    private static var willTerminateObserver: (any NSObjectProtocol)?
    private static var rotationTask: Task<Void, Never>?

    static var isWindowRequested: Bool {
        guard CaptureRun.isControlReplay else { return false }
        let raw = ProcessInfo.processInfo.environment["TIVANO_SCALE_WINDOW"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return raw == "1" || raw == "true" || raw == "yes"
    }

    static var configuredRotateSeconds: Double? {
        guard isWindowRequested else { return nil }
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_SCALE_ROTATE_SECONDS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return defaultRotateSeconds
        }
        guard let parsed = Double(raw) else { return defaultRotateSeconds }
        return parsed > 0 ? parsed : nil
    }

    static func startIfRequested() {
        guard !hasAttemptedStart else { return }
        guard CaptureRun.isIsolated else { return }
        guard let rawPath = ProcessInfo.processInfo.environment["TIVANO_SCALE_PROBE_OUTPUT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else { return }

        hasAttemptedStart = true
        let outputURL = URL(fileURLWithPath: rawPath)
        guard let engine = ScaleProbeEngine(
            outputURL: outputURL,
            windowed: isWindowRequested,
            rotateSeconds: configuredRotateSeconds
        ) else { return }

        activeEngine.withLock { $0 = engine }
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task { @MainActor in
                ScaleProbe.stopLeadRotation()
            }
            engine.finish(reason: "willTerminate")
        }
        _ = Darwin.atexit {
            ScaleProbe.flushOnProcessExit()
        }
        engine.start()
    }

    /// Configures windowed mode for a `--control-replay` scale run when `TIVANO_SCALE_WINDOW=1`.
    /// Returns `true` when windowed mode was configured (caller keeps `.regular` policy),
    /// or `false` to leave existing headless `.accessory` replay behavior unchanged.
    @discardableResult
    static func configureControlReplayWindow(windows: WindowManager) -> Bool {
        guard isWindowRequested else { return false }
        guard !hasConfiguredWindow else { return true }
        hasConfiguredWindow = true

        _ = NSApp.setActivationPolicy(.regular)
        let model = windows.model
        if !model.sidebar.isVisible {
            model.sidebar.toggle()
        }
        // Reuse the normal launch path to create and present the standard ThreadWindow + RootView.
        windows.showMain(activating: true)
        windows.model.openThreadOnLaunch()

        if let window = mainScaleWindow() {
            _ = window.setFrameAutosaveName("")
            applyFixedWindowFrame(to: window, size: fixedWindowSize)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }

        if let interval = configuredRotateSeconds {
            startLeadRotation(model: model, intervalSeconds: interval)
        }
        return true
    }

    private static func mainScaleWindow() -> NSWindow? {
        NSApp.windows.first(where: { $0 is ThreadWindow })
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

    private static func startLeadRotation(model: AppModel, intervalSeconds: Double) {
        stopLeadRotation()
        let interval = max(0.5, intervalSeconds)
        rotationTask = Task { @MainActor in
            while !Task.isCancelled {
                let waitSeconds: Double = selectNextLeadThread(in: model) ? interval : 1.0
                do {
                    try await Task.sleep(for: .seconds(waitSeconds))
                } catch {
                    break
                }
            }
        }
    }

    private static func stopLeadRotation() {
        rotationTask?.cancel()
        rotationTask = nil
    }

    /// Selects the next lead thread in rotation. Returns `true` when at least one lead exists.
    private static func selectNextLeadThread(in model: AppModel) -> Bool {
        if !model.sidebar.isVisible {
            model.sidebar.toggle()
        }
        for project in model.projects where !project.isExpanded && !project.isShelved {
            model.updateProject(project.id) { $0.isExpanded = true }
        }

        let leads = model.threads.filter { !$0.isArchived && !$0.isHydraHead && !$0.isHelper }
        guard !leads.isEmpty else { return false }

        let parentsWithActiveHeads = Set(
            model.threads.compactMap { thread -> UUID? in
                guard !thread.isArchived, thread.isHydraHead, thread.hydra?.status == .running else { return nil }
                return thread.parentThreadID
            }
        )
        let activeLeads = leads.filter { lead in
            lead.lastStatus == .running
                || parentsWithActiveHeads.contains(lead.id)
                || model.existingRuntime(for: lead.id)?.isRunning == true
        }
        let pool = activeLeads.isEmpty ? leads : activeLeads

        let target: ChatThread
        if let currentID = model.selectedThreadID,
           let currentIndex = pool.firstIndex(where: { $0.id == currentID }) {
            target = pool[(currentIndex + 1) % pool.count]
        } else {
            target = pool[0]
        }
        if model.selectedThreadID != target.id {
            recordLeadRotation()
            model.openThread(target.id)
        }
        return true
    }

    private static func recordLeadRotation() {
        let engine = activeEngine.withLock { $0 }
        engine?.recordRotation()
    }

    nonisolated private static func flushOnProcessExit() {
        let engine = activeEngine.withLock { $0 }
        engine?.finish(reason: "atexit")
    }
    #else
    static func startIfRequested() {}

    @discardableResult
    static func configureControlReplayWindow(windows: WindowManager) -> Bool {
        false
    }
    #endif
}

#if DEBUG
private final class ScaleProbeEngine: @unchecked Sendable {
    private static let pingIntervalNs: UInt64 = 5_000_000
    private static let sampleIntervalNs: UInt64 = 1_000_000_000
    private static let stallThresholdNs: UInt64 = 33_000_000
    private static let maxStallsPerSample: Int = 64
    private static let maxRotationsPerSample: Int = 16
    private static let fineBucketMs: Double = 0.5
    private static let fineBucketCount: Int = 100 // [0, 50) ms at 0.5 ms steps
    private static let coarseUpperBoundsMs: [Double] = [
        60, 75, 100, 150, 250, 500, 1_000, 2_000, 5_000,
    ]
    private static let coarseBucketCount: Int = coarseUpperBoundsMs.count + 1 // +1 for >= 5000 ms

    private struct Histogram: Sendable {
        var count: UInt64 = 0
        var sumNs: UInt64 = 0
        var maxNs: UInt64 = 0
        var fine: [UInt64] = Array(repeating: 0, count: ScaleProbeEngine.fineBucketCount)
        var coarse: [UInt64] = Array(repeating: 0, count: ScaleProbeEngine.coarseBucketCount)
        var ge16: UInt64 = 0
        var ge33: UInt64 = 0
        var ge50: UInt64 = 0
        var ge100: UInt64 = 0
        var ge250: UInt64 = 0
        var ge1000: UInt64 = 0

        mutating func record(latencyNs: UInt64) {
            count &+= 1
            sumNs &+= latencyNs
            if latencyNs > maxNs {
                maxNs = latencyNs
            }

            if latencyNs >= 16_000_000 { ge16 &+= 1 }
            if latencyNs >= 33_000_000 { ge33 &+= 1 }
            if latencyNs >= 50_000_000 { ge50 &+= 1 }
            if latencyNs >= 100_000_000 { ge100 &+= 1 }
            if latencyNs >= 250_000_000 { ge250 &+= 1 }
            if latencyNs >= 1_000_000_000 { ge1000 &+= 1 }

            let ms = Double(latencyNs) / 1_000_000.0
            if ms < 50.0 {
                let index = min(ScaleProbeEngine.fineBucketCount - 1, max(0, Int(ms * 2.0)))
                fine[index] &+= 1
            } else {
                var placed = false
                for (index, bound) in ScaleProbeEngine.coarseUpperBoundsMs.enumerated() {
                    if ms < bound {
                        coarse[index] &+= 1
                        placed = true
                        break
                    }
                }
                if !placed {
                    coarse[ScaleProbeEngine.coarseBucketCount - 1] &+= 1
                }
            }
        }
    }

    private struct StallEvent: Encodable, Sendable {
        var sentMs: Double
        var latencyMs: Double

        enum CodingKeys: String, CodingKey {
            case sentMs = "sent_ms"
            case latencyMs = "latency_ms"
        }
    }

    private struct LatencyState: Sendable {
        var interval = Histogram()
        var total = Histogram()
        var stalls: [StallEvent] = []
        var stallsDropped: UInt64 = 0
        var rotations: [Double] = []
        var rotationsDropped: UInt64 = 0
        var inFlightSentNs: UInt64?
        var stopRequested = false
        var summaryWritten = false
        var sampleIndex: UInt64 = 0
        var peakPhysFootprintBytes: UInt64 = 0
        var peakResidentBytes: UInt64 = 0
        var peakOpenFDs: Int = 0
        var peakThreadCount: Int = 0

        init() {
            stalls.reserveCapacity(ScaleProbeEngine.maxStallsPerSample)
            rotations.reserveCapacity(ScaleProbeEngine.maxRotationsPerSample)
        }
    }

    private struct ProcessMetrics: Sendable {
        var physFootprintBytes: UInt64?
        var residentBytes: UInt64?
        var openFDs: Int?
        var threadCount: Int?
    }

    private struct HistogramPayload: Encodable, Sendable {
        var count: UInt64
        var meanMs: Double
        var maxMs: Double
        var fine: [UInt64]
        var coarse: [UInt64]
        var ge16Ms: UInt64
        var ge33Ms: UInt64
        var ge50Ms: UInt64
        var ge100Ms: UInt64
        var ge250Ms: UInt64
        var ge1000Ms: UInt64

        enum CodingKeys: String, CodingKey {
            case count
            case meanMs = "mean_ms"
            case maxMs = "max_ms"
            case fine
            case coarse
            case ge16Ms = "ge_16_ms"
            case ge33Ms = "ge_33_ms"
            case ge50Ms = "ge_50_ms"
            case ge100Ms = "ge_100_ms"
            case ge250Ms = "ge_250_ms"
            case ge1000Ms = "ge_1000_ms"
        }

        init(_ histogram: Histogram) {
            self.count = histogram.count
            self.meanMs = histogram.count > 0
                ? (Double(histogram.sumNs) / Double(histogram.count)) / 1_000_000.0
                : 0.0
            self.maxMs = Double(histogram.maxNs) / 1_000_000.0
            self.fine = histogram.fine
            self.coarse = histogram.coarse
            self.ge16Ms = histogram.ge16
            self.ge33Ms = histogram.ge33
            self.ge50Ms = histogram.ge50
            self.ge100Ms = histogram.ge100
            self.ge250Ms = histogram.ge250
            self.ge1000Ms = histogram.ge1000
        }
    }

    private struct HeaderRecord: Encodable, Sendable {
        var kind = "header"
        var pid: Int32
        var startedAtUnix: Double
        var pingIntervalMs: Double
        var sampleIntervalMs: Double
        var fineBucketMs: Double
        var fineBucketCount: Int
        var coarseUpperBoundsMs: [Double]
        var rlimitNofileSoft: UInt64?
        var rlimitNofileHard: UInt64?
        var windowed: Bool
        var rotateSeconds: Double?

        enum CodingKeys: String, CodingKey {
            case kind
            case pid
            case startedAtUnix = "started_at_unix"
            case pingIntervalMs = "ping_interval_ms"
            case sampleIntervalMs = "sample_interval_ms"
            case fineBucketMs = "fine_bucket_ms"
            case fineBucketCount = "fine_bucket_count"
            case coarseUpperBoundsMs = "coarse_upper_bounds_ms"
            case rlimitNofileSoft = "rlimit_nofile_soft"
            case rlimitNofileHard = "rlimit_nofile_hard"
            case windowed
            case rotateSeconds = "rotate_seconds"
        }
    }

    private struct SampleRecord: Encodable, Sendable {
        var kind = "sample"
        var seq: UInt64
        var pid: Int32
        var tsUnix: Double
        var elapsedSec: Double
        var physFootprintBytes: UInt64?
        var residentBytes: UInt64?
        var openFDs: Int?
        var threadCount: Int?
        var inFlightMs: Double?
        var latency: HistogramPayload
        var stalls: [StallEvent]
        var stallsDropped: UInt64
        var rotationsMs: [Double]
        var rotationsDropped: UInt64

        enum CodingKeys: String, CodingKey {
            case kind
            case seq
            case pid
            case tsUnix = "ts_unix"
            case elapsedSec = "elapsed_sec"
            case physFootprintBytes = "phys_footprint_bytes"
            case residentBytes = "resident_bytes"
            case openFDs = "open_fds"
            case threadCount = "thread_count"
            case inFlightMs = "in_flight_ms"
            case latency
            case stalls
            case stallsDropped = "stalls_dropped"
            case rotationsMs = "rotations_ms"
            case rotationsDropped = "rotations_dropped"
        }
    }

    private struct SummaryRecord: Encodable, Sendable {
        var kind = "summary"
        var reason: String
        var pid: Int32
        var tsUnix: Double
        var elapsedSec: Double
        var sampleCount: UInt64
        var fineBucketMs: Double
        var fineBucketCount: Int
        var coarseUpperBoundsMs: [Double]
        var finalPhysFootprintBytes: UInt64?
        var finalResidentBytes: UInt64?
        var finalOpenFDs: Int?
        var finalThreadCount: Int?
        var peakPhysFootprintBytes: UInt64
        var peakResidentBytes: UInt64
        var peakOpenFDs: Int
        var peakThreadCount: Int
        var unansweredPingMs: Double?
        var latency: HistogramPayload
        var stalls: [StallEvent]
        var stallsDropped: UInt64
        var rotationsMs: [Double]
        var rotationsDropped: UInt64

        enum CodingKeys: String, CodingKey {
            case kind
            case reason
            case pid
            case tsUnix = "ts_unix"
            case elapsedSec = "elapsed_sec"
            case sampleCount = "sample_count"
            case fineBucketMs = "fine_bucket_ms"
            case fineBucketCount = "fine_bucket_count"
            case coarseUpperBoundsMs = "coarse_upper_bounds_ms"
            case finalPhysFootprintBytes = "final_phys_footprint_bytes"
            case finalResidentBytes = "final_resident_bytes"
            case finalOpenFDs = "final_open_fds"
            case finalThreadCount = "final_thread_count"
            case peakPhysFootprintBytes = "peak_phys_footprint_bytes"
            case peakResidentBytes = "peak_resident_bytes"
            case peakOpenFDs = "peak_open_fds"
            case peakThreadCount = "peak_thread_count"
            case unansweredPingMs = "unanswered_ping_ms"
            case latency
            case stalls
            case stallsDropped = "stalls_dropped"
            case rotationsMs = "rotations_ms"
            case rotationsDropped = "rotations_dropped"
        }
    }

    private let pid: pid_t
    private let selfTask: task_t
    private let startedAtNs: UInt64
    private let startedAtUnix: Double
    private let rlimitNofileSoft: UInt64?
    private let rlimitNofileHard: UInt64?
    private let windowed: Bool
    private let rotateSeconds: Double?
    private let writerQueue = DispatchQueue(label: "dev.tivano.scale-probe.writer", qos: .utility)
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()
    private let state = OSAllocatedUnfairLock(initialState: LatencyState())
    private var fileDescriptor: Int32
    private var fdBuffer: [proc_fdinfo] = []
    private var termSignalSource: DispatchSourceSignal?

    init?(outputURL: URL, windowed: Bool, rotateSeconds: Double?) {
        let parent = outputURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            NSLog("ScaleProbe: failed to create output directory %@: %@", parent.path, error.localizedDescription)
            return nil
        }
        let fd = Darwin.open(
            outputURL.path,
            O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC,
            mode_t(0o644)
        )
        guard fd >= 0 else {
            NSLog("ScaleProbe: failed to open %@ (errno=%d)", outputURL.path, errno)
            return nil
        }
        self.fileDescriptor = fd
        self.pid = Darwin.getpid()
        self.selfTask = task_self_trap()
        self.startedAtNs = Self.uptimeNanos()
        self.startedAtUnix = Date().timeIntervalSince1970
        let limits = Self.readNofileLimits()
        self.rlimitNofileSoft = limits.soft
        self.rlimitNofileHard = limits.hard
        self.windowed = windowed
        self.rotateSeconds = rotateSeconds
    }

    func start() {
        let header = HeaderRecord(
            pid: pid,
            startedAtUnix: startedAtUnix,
            pingIntervalMs: Double(Self.pingIntervalNs) / 1_000_000.0,
            sampleIntervalMs: Double(Self.sampleIntervalNs) / 1_000_000.0,
            fineBucketMs: Self.fineBucketMs,
            fineBucketCount: Self.fineBucketCount,
            coarseUpperBoundsMs: Self.coarseUpperBoundsMs,
            rlimitNofileSoft: rlimitNofileSoft,
            rlimitNofileHard: rlimitNofileHard,
            windowed: windowed,
            rotateSeconds: rotateSeconds
        )
        writerQueue.async { [self] in
            writeRecordLocked(header)
        }

        // Capture SIGTERM so abrupt benchmark stops still flush a final summary line,
        // then restore default disposition and re-raise SIGTERM.
        _ = Darwin.signal(SIGTERM, SIG_IGN)
        let sigSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: writerQueue)
        sigSource.setEventHandler { [self] in
            finish(reason: "SIGTERM", onWriterQueue: true)
            _ = Darwin.signal(SIGTERM, SIG_DFL)
            _ = Darwin.kill(pid, SIGTERM)
        }
        termSignalSource = sigSource
        sigSource.resume()

        let thread = Thread { [self] in
            runLoop()
        }
        thread.name = "tivano-scale-probe"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func recordRotation() {
        let nowNs = Self.uptimeNanos()
        let offsetMs = Double(nowNs >= startedAtNs ? (nowNs - startedAtNs) : 0) / 1_000_000.0
        state.withLock { s in
            guard !s.stopRequested else { return }
            if s.rotations.count < Self.maxRotationsPerSample {
                s.rotations.append(offsetMs)
            } else {
                s.rotationsDropped &+= 1
            }
        }
    }

    func finish(reason: String, onWriterQueue: Bool = false) {
        let nowNs = Self.uptimeNanos()
        let snapshot: (
            total: Histogram,
            sampleCount: UInt64,
            inFlightSentNs: UInt64?,
            peakPhys: UInt64,
            peakRes: UInt64,
            peakFDs: Int,
            peakThreads: Int,
            stalls: [StallEvent],
            stallsDropped: UInt64,
            rotations: [Double],
            rotationsDropped: UInt64
        )? = state.withLock { s in
            guard !s.summaryWritten else { return nil }
            s.summaryWritten = true
            s.stopRequested = true
            let pendingStalls = s.stalls
            s.stalls = []
            let stallsDropped = s.stallsDropped
            s.stallsDropped = 0
            let pendingRotations = s.rotations
            s.rotations = []
            let rotationsDropped = s.rotationsDropped
            s.rotationsDropped = 0
            return (
                s.total,
                s.sampleIndex,
                s.inFlightSentNs,
                s.peakPhysFootprintBytes,
                s.peakResidentBytes,
                s.peakOpenFDs,
                s.peakThreadCount,
                pendingStalls,
                stallsDropped,
                pendingRotations,
                rotationsDropped
            )
        }
        guard let snapshot else { return }

        let finalMetrics = sampleProcessMetricsStandalone()
        let unansweredMs = snapshot.inFlightSentNs.map { sent -> Double in
            let delta = nowNs >= sent ? nowNs - sent : 0
            return Double(delta) / 1_000_000.0
        }
        let peakPhys = max(snapshot.peakPhys, finalMetrics.physFootprintBytes ?? 0)
        let peakRes = max(snapshot.peakRes, finalMetrics.residentBytes ?? 0)
        let peakFDs = max(snapshot.peakFDs, finalMetrics.openFDs ?? 0)
        let peakThreads = max(snapshot.peakThreads, finalMetrics.threadCount ?? 0)

        let summary = SummaryRecord(
            reason: reason,
            pid: pid,
            tsUnix: Date().timeIntervalSince1970,
            elapsedSec: Double(nowNs >= startedAtNs ? nowNs - startedAtNs : 0) / 1_000_000_000.0,
            sampleCount: snapshot.sampleCount,
            fineBucketMs: Self.fineBucketMs,
            fineBucketCount: Self.fineBucketCount,
            coarseUpperBoundsMs: Self.coarseUpperBoundsMs,
            finalPhysFootprintBytes: finalMetrics.physFootprintBytes,
            finalResidentBytes: finalMetrics.residentBytes,
            finalOpenFDs: finalMetrics.openFDs,
            finalThreadCount: finalMetrics.threadCount,
            peakPhysFootprintBytes: peakPhys,
            peakResidentBytes: peakRes,
            peakOpenFDs: peakFDs,
            peakThreadCount: peakThreads,
            unansweredPingMs: unansweredMs,
            latency: HistogramPayload(snapshot.total),
            stalls: snapshot.stalls,
            stallsDropped: snapshot.stallsDropped,
            rotationsMs: snapshot.rotations,
            rotationsDropped: snapshot.rotationsDropped
        )

        let flushBlock = { [self] in
            writeRecordLocked(summary)
            if fileDescriptor >= 0 {
                _ = Darwin.fsync(fileDescriptor)
                _ = Darwin.close(fileDescriptor)
                fileDescriptor = -1
            }
        }
        if onWriterQueue {
            flushBlock()
        } else {
            writerQueue.sync(execute: flushBlock)
        }
    }

    private func runLoop() {
        var nextPingNs = Self.uptimeNanos()
        var nextSampleNs = nextPingNs &+ Self.sampleIntervalNs

        while true {
            let stopped = state.withLock { $0.stopRequested }
            if stopped { break }

            let nowNs = Self.uptimeNanos()

            if nowNs >= nextPingNs {
                dispatchPingIfIdle(nowNs: nowNs)
                nextPingNs = nextPingNs &+ Self.pingIntervalNs
                if nextPingNs <= nowNs {
                    nextPingNs = nowNs &+ Self.pingIntervalNs
                }
            }

            if nowNs >= nextSampleNs {
                emitOneSecondSample(nowNs: nowNs)
                nextSampleNs = nextSampleNs &+ Self.sampleIntervalNs
                if nextSampleNs <= nowNs {
                    nextSampleNs = nowNs &+ Self.sampleIntervalNs
                }
            }

            let targetNs = min(nextPingNs, nextSampleNs)
            let afterNs = Self.uptimeNanos()
            if targetNs > afterNs {
                let waitNs = min(targetNs - afterNs, Self.pingIntervalNs)
                var req = timespec(
                    tv_sec: Int(waitNs / 1_000_000_000),
                    tv_nsec: Int(waitNs % 1_000_000_000)
                )
                _ = Darwin.nanosleep(&req, nil)
            }
        }
    }

    private func dispatchPingIfIdle(nowNs: UInt64) {
        let shouldDispatch = state.withLock { s -> Bool in
            guard !s.stopRequested, s.inFlightSentNs == nil else { return false }
            s.inFlightSentNs = nowNs
            return true
        }
        guard shouldDispatch else { return }

        // Main-thread work is strictly this single closure: one monotonic clock read
        // and one unfair-lock update into pre-reserved histogram + fixed-capacity stall
        // storage (dropping on overflow) with zero heap allocations.
        DispatchQueue.main.async { [weak self] in
            let ranNs = Self.uptimeNanos()
            self?.recordPingCompletion(sentNs: nowNs, ranNs: ranNs)
        }
    }

    private func recordPingCompletion(sentNs: UInt64, ranNs: UInt64) {
        let latencyNs = ranNs >= sentNs ? (ranNs - sentNs) : 0
        let stallEvent: StallEvent? = latencyNs >= Self.stallThresholdNs
            ? StallEvent(
                sentMs: Double(sentNs >= startedAtNs ? (sentNs - startedAtNs) : 0) / 1_000_000.0,
                latencyMs: Double(latencyNs) / 1_000_000.0
            )
            : nil
        state.withLock { s in
            s.inFlightSentNs = nil
            guard !s.stopRequested else { return }
            s.interval.record(latencyNs: latencyNs)
            s.total.record(latencyNs: latencyNs)
            if let stallEvent {
                if s.stalls.count < Self.maxStallsPerSample {
                    s.stalls.append(stallEvent)
                } else {
                    s.stallsDropped &+= 1
                }
            }
        }
    }

    private func emitOneSecondSample(nowNs: UInt64) {
        let metrics = sampleProcessMetricsOnSamplerThread()
        // Swap out the completed interval buffers on the sampler thread and re-reserve
        // uniquely-referenced capacity so main-thread appends stay allocation-free.
        let taken: (
            seq: UInt64,
            interval: Histogram,
            inFlightSentNs: UInt64?,
            stalls: [StallEvent],
            stallsDropped: UInt64,
            rotations: [Double],
            rotationsDropped: UInt64
        )? = state.withLock { s in
            guard !s.stopRequested else { return nil }
            s.sampleIndex &+= 1
            if let phys = metrics.physFootprintBytes, phys > s.peakPhysFootprintBytes {
                s.peakPhysFootprintBytes = phys
            }
            if let res = metrics.residentBytes, res > s.peakResidentBytes {
                s.peakResidentBytes = res
            }
            if let fds = metrics.openFDs, fds > s.peakOpenFDs {
                s.peakOpenFDs = fds
            }
            if let threads = metrics.threadCount, threads > s.peakThreadCount {
                s.peakThreadCount = threads
            }
            let interval = s.interval
            s.interval = Histogram()
            let stalls = s.stalls
            s.stalls = []
            s.stalls.reserveCapacity(Self.maxStallsPerSample)
            let stallsDropped = s.stallsDropped
            s.stallsDropped = 0
            let rotations = s.rotations
            s.rotations = []
            s.rotations.reserveCapacity(Self.maxRotationsPerSample)
            let rotationsDropped = s.rotationsDropped
            s.rotationsDropped = 0
            return (s.sampleIndex, interval, s.inFlightSentNs, stalls, stallsDropped, rotations, rotationsDropped)
        }
        guard let taken else { return }

        let inFlightMs = taken.inFlightSentNs.map { sent -> Double in
            let delta = nowNs >= sent ? nowNs - sent : 0
            return Double(delta) / 1_000_000.0
        }
        let record = SampleRecord(
            seq: taken.seq,
            pid: pid,
            tsUnix: Date().timeIntervalSince1970,
            elapsedSec: Double(nowNs >= startedAtNs ? nowNs - startedAtNs : 0) / 1_000_000_000.0,
            physFootprintBytes: metrics.physFootprintBytes,
            residentBytes: metrics.residentBytes,
            openFDs: metrics.openFDs,
            threadCount: metrics.threadCount,
            inFlightMs: inFlightMs,
            latency: HistogramPayload(taken.interval),
            stalls: taken.stalls,
            stallsDropped: taken.stallsDropped,
            rotationsMs: taken.rotations,
            rotationsDropped: taken.rotationsDropped
        )
        writerQueue.async { [self] in
            writeRecordLocked(record)
        }
    }

    private func sampleProcessMetricsOnSamplerThread() -> ProcessMetrics {
        let vm = sampleVMInfo()
        let openFDs = sampleOpenFDCount(reusing: &fdBuffer)
        let threads = sampleThreadCount()
        return ProcessMetrics(
            physFootprintBytes: vm?.physFootprint,
            residentBytes: vm?.residentSize,
            openFDs: openFDs,
            threadCount: threads
        )
    }

    private func sampleProcessMetricsStandalone() -> ProcessMetrics {
        var tempBuffer: [proc_fdinfo] = []
        let vm = sampleVMInfo()
        let openFDs = sampleOpenFDCount(reusing: &tempBuffer)
        let threads = sampleThreadCount()
        return ProcessMetrics(
            physFootprintBytes: vm?.physFootprint,
            residentBytes: vm?.residentSize,
            openFDs: openFDs,
            threadCount: threads
        )
    }

    private func sampleVMInfo() -> (physFootprint: UInt64, residentSize: UInt64)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(selfTask, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (info.phys_footprint, info.resident_size)
    }

    private func sampleOpenFDCount(reusing buffer: inout [proc_fdinfo]) -> Int? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard stride > 0 else { return nil }

        let estimatedBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimatedBytes >= 0 else { return nil }
        let estimatedSlots = Int(estimatedBytes) / stride
        var capacity = max(64, estimatedSlots + 64)

        for _ in 0..<2 {
            if buffer.count < capacity {
                buffer = Array(repeating: proc_fdinfo(), count: capacity)
            }
            let byteCapacity = Int32(min(Int(Int32.max), buffer.count * stride))
            let written = buffer.withUnsafeMutableBytes { raw -> Int32 in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, byteCapacity)
            }
            guard written >= 0 else { return nil }
            let count = Int(written) / stride
            if count < buffer.count {
                return count
            }
            capacity = buffer.count * 2
        }
        return buffer.count
    }

    private func sampleThreadCount() -> Int? {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let result = task_threads(selfTask, &threadList, &threadCount)
        guard result == KERN_SUCCESS else { return nil }
        let count = Int(threadCount)
        if let threadList {
            for index in 0..<count {
                mach_port_deallocate(selfTask, threadList[index])
            }
            let bytes = vm_size_t(count) * vm_size_t(MemoryLayout<thread_act_t>.stride)
            vm_deallocate(selfTask, vm_address_t(bitPattern: threadList), bytes)
        }
        return count
    }

    private func writeRecordLocked<T: Encodable>(_ record: T) {
        guard fileDescriptor >= 0 else { return }
        guard var data = try? encoder.encode(record) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var writtenTotal = 0
            let total = raw.count
            while writtenTotal < total {
                let n = Darwin.write(fileDescriptor, base.advanced(by: writtenTotal), total - writtenTotal)
                if n > 0 {
                    writtenTotal += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private static func readNofileLimits() -> (soft: UInt64?, hard: UInt64?) {
        var limit = rlimit()
        guard Darwin.getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return (nil, nil) }
        return (UInt64(limit.rlim_cur), UInt64(limit.rlim_max))
    }

    private static func uptimeNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }
}
#endif
