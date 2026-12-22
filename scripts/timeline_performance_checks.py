#!/usr/bin/env python3
"""Compile timeline helpers from production source; no app or provider is launched."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "Tivano/App/Views/Chat/ThreadTimeline.swift").read_text()
OUT = ROOT / "build.noindex/timeline-performance-checks"


def declaration(marker: str) -> str:
    try:
        start = SOURCE.index(marker)
        opening = SOURCE.index("{", start)
    except ValueError:
        raise SystemExit(f"FAIL: missing extraction marker {marker!r}") from None
    depth = 1
    end = opening + 1
    while depth:
        if end >= len(SOURCE):
            raise SystemExit(f"FAIL: unterminated declaration at {marker!r}")
        if SOURCE[end] == "{":
            depth += 1
        elif SOURCE[end] == "}":
            depth -= 1
        end += 1
    return SOURCE[start:end]


def scroll_geometry_source() -> str:
    return declaration("        .onScrollGeometryChange(for: ScrollMetrics.self, of: ScrollMetrics.init(geometry:)) {")


def require_source(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(f"FAIL: {message}")


wheel = declaration("    func noteWheelInput(")
navigation = declaration("    func noteUserNavigation(")
cancels_navigation = declaration("        if !preservingHistory {")
require_source("if !preservingHistory" in navigation, "navigation must distinguish continuous scrolling from explicit jumps")
require_source(
    "historyReaderDelta += offsetDelta" in wheel and "historyReaderDelta +=" not in scroll_geometry_source(),
    "a history load must take the reader's movement from wheel input, never from offset changes an anchor may have made",
)
require_source(
    "noteUserNavigation(preservingHistory: historyLoadPending)" in wheel,
    "wheel input must preserve an in-flight history request",
)
for marker in ("navigationGeneration += 1", "navigationAction()"):
    require_source(marker in cancels_navigation, f"wheel-preservable navigation must contain {marker!r} only in its cancellation branch")
for marker in ("placementTask?.cancel()", "placementToken = nil"):
    require_source(marker not in cancels_navigation and marker in navigation,
                   f"reader input must always cancel placement corrections ({marker!r})")
load_earlier = declaration("    private func loadEarlier(")
cancel_history = declaration("    private func cancelHistoryRequest() {")
settle_measurements = declaration("    private func settleMeasurements(")
scroll_geometry = declaration("        .onScrollGeometryChange(for: ScrollMetrics.self, of: ScrollMetrics.init(geometry:)) {")
scroll_view_probe = declaration("private struct ScrollViewProbe: NSViewRepresentable {")
probe_view = declaration("    fileprivate final class ProbeView: NSView {")
history_anchor_math = declaration("enum HistoryAnchorMath {")
for marker in (
    "let anchorBlock =",
    "measurements.viewportFrame",
    "anchorID: anchor?.id",
    "anchorOffset: anchor?.offset ?? 0",
    "historyReaderDelta = 0",
    "historySyncShift = 0",
):
    require_source(marker in load_earlier, f"loadEarlier must record the reader anchor ({marker!r})")
require_source("historyReaderDelta = 0" in cancel_history, "cancelHistoryRequest must reset historyReaderDelta")
require_source("historySyncShift = 0" in cancel_history, "cancelHistoryRequest must reset historySyncShift")
for forbidden in ("lastReaderMovement <= request.requestedAt", "lastReaderMovement", "keepAnchor("):
    require_source(
        forbidden not in settle_measurements,
        f"settleMeasurements must not gate or delegate history restoration through {forbidden!r}",
    )
for marker in (
    "historyRequest?.anchorRestored = true",
    "DispatchQueue.main.async",
    "HistoryAnchorMath.restoreDelta",
    "isRestoringHistory = true",
    "clip.scroll(",
    "reflectScrolledClipView",
    "resetDrift()",
    "historyLoadPending = false",
    "historyReaderDelta = 0",
    "historySyncShift = 0",
    "updateMountedWindow(",
):
    require_source(marker in settle_measurements, f"history measurement must restore its anchor once ({marker!r})")
require_source(
    settle_measurements.index("clip.scroll(") < settle_measurements.index("historyLoadPending = false"),
    "historyLoadPending = false must run after clip.scroll restores the anchor",
)
for marker in (
    "postsFrameChangedNotifications",
    "NSView.frameDidChangeNotification",
    "removeDocumentObserver()",
    "guard !isSyncShifting",
    "guard let tracking, tracking.historyLoadPending else { return }",
    "HistoryAnchorMath.syncShift(",
    "readerMovement: readerMovement",
    "isSyncShifting = true",
    "isSyncShiftingHistory = true",
    "clip.scroll(",
    "reflectScrolledClipView",
    "historySyncShift +=",
):
    require_source(marker in probe_view, f"ProbeView must synchronously compensate unanchored history growth ({marker!r})")
require_source(
    "removeDocumentObserver()" in scroll_view_probe,
    "ScrollViewProbe.dismantleNSView must remove the document frame observer",
)
# A trackpad flick keeps moving the clip between geometry callbacks: history anchoring
# must read the live clip, measure wheel movement over the same interval as the clip
# baseline, and keep counting a gesture whose pointer drifts off the timeline.
for marker in ("let liveOffset = tracking.liveOffset", "viewportFrame(block.id, offset: liveOffset)"):
    require_source(marker in load_earlier, f"loadEarlier must anchor on the live clip offset ({marker!r})")
for marker in ("let liveOffset = tracking.liveOffset", "viewportFrame(anchorID, offset: liveOffset)"):
    require_source(marker in settle_measurements, f"history restore must measure against the live clip ({marker!r})")
require_source(
    "viewportFrame(block.id, offset: tracking.offset" not in load_earlier
    and "viewportFrame(anchorID, offset: tracking.offset" not in settle_measurements,
    "history anchoring must not measure against the last reported geometry offset",
)
probe_baseline = declaration("        func syncDocumentBaseline() {")
require_source(
    "wheelSinceObservation = 0" in probe_baseline,
    "syncDocumentBaseline must reset wheel movement with the clip baseline",
)
require_source(
    "gestureRoutesToTimeline = Self.routesVerticalWheel" in probe_view
    and "routesToTimeline = gestureRoutesToTimeline" in probe_view,
    "a phased trackpad gesture must keep the routing it began with",
)
for marker in (
    "HistoryAnchorMath.readerDelta(",
    "isSyncShiftingHistory",
    "new.offset < old.offset || tracking.isUserScrolling || tracking.isCoasting",
    "warmMarkdown(for: blocks[target..<hidden])",
):
    require_source(marker in scroll_geometry, f"scroll geometry handler must preserve history tracking ({marker!r})")

scroll_tracking = declaration("final class TimelineScrollTracking: ScrollActivityReporter {")
reader_interacting = declaration("    var isReaderInteracting: Bool {")
for marker in ("isUserScrolling", "hasRecentWheelInput", "isTrackpadHeld", "lastWheelEventAt < 8"):
    require_source(marker in reader_interacting and "var isReaderInteracting" in scroll_tracking,
                   f"isReaderInteracting must cover drags, wheels and a bounded trackpad hold ({marker!r})")
require_source(
    "lastReaderMovementAt" in wheel,
    "noteWheelInput must refresh lastReaderMovementAt on non-zero wheel deltas",
)
for marker in ("event.phase", "event.momentumPhase", "isTrackpadHeld", "lastWheelEventAt"):
    require_source(marker in probe_view, f"ProbeView wheel monitor must track trackpad phase ({marker!r})")

note_phase = declaration("    func notePhase(_ phase: ScrollPhase) {")
interacting_branch = declaration("                if phase == .interacting {")
require_source(
    interacting_branch in note_phase,
    "notePhase must branch on .interacting in phaseWatch",
)
require_source(
    "phaseStartedAt >= 3.0" not in interacting_branch,
    "notePhase must not apply the 3.0s ceiling to .interacting",
)
require_source(
    "isTrackpadHeld" in interacting_branch and "lastWheelEventAt" in interacting_branch,
    "notePhase .interacting timeout must require !isTrackpadHeld or lastWheelEventAt fallback",
)
require_source(
    "phaseStartedAt >= 3.0" in note_phase,
    "notePhase must retain the 3.0s ceiling for coasting phases",
)

schedule_bottom_snap = declaration("    private func scheduleBottomSnap() {")
require_source(
    "!tracking.isReaderInteracting" in schedule_bottom_snap,
    "scheduleBottomSnap must guard on !tracking.isReaderInteracting",
)
last_entry_handler = declaration("        .onChange(of: lastEntryID) {")
require_source(
    "!tracking.isReaderInteracting" in last_entry_handler,
    "lastEntryID handler must guard on !tracking.isReaderInteracting",
)
area_growth_handler = declaration("        .onChange(of: scrollState.areaGrowthRequest) {")
require_source(
    "!tracking.isReaderInteracting" in area_growth_handler,
    "areaGrowthRequest handler must guard on !tracking.isReaderInteracting",
)

is_running_handler = declaration("        .onChange(of: runtime.isRunning) { _, running in")
note_phase_idle_guard = declaration("            if !tracking.isTrackpadHeld, !(tracking.isUserScrolling && !tracking.isCoasting) {")
require_source(
    "tracking.notePhase(.idle)" in note_phase_idle_guard and note_phase_idle_guard in is_running_handler,
    "isRunning handler must guard tracking.notePhase(.idle) with !tracking.isTrackpadHeld",
)
require_source(
    is_running_handler.count("tracking.notePhase(.idle)") == 1,
    "isRunning handler must not call tracking.notePhase(.idle) without an isTrackpadHeld guard",
)
require_source(
    "!tracking.isReaderInteracting" in is_running_handler,
    "isRunning handler must skip forced scroll/pin while the reader is interacting",
)
require_source(
    "tracking.animatedNavigation = true" in is_running_handler,
    "isRunning handler must set tracking.animatedNavigation before animated scrollTo",
)
follow_end = declaration("    private func followEnd() {")
require_source(
    "tracking.animatedNavigation = true" in follow_end,
    "followEnd must set tracking.animatedNavigation before scrollTo",
)

scrolled_pin_branch = declaration(
    "            } else if scrolled {\n                // Only the reader's own scrolling"
)
require_source(
    scrolled_pin_branch in scroll_geometry,
    "scroll geometry handler must contain the scrolled pin/unpin branch",
)
require_source(
    "delta < -0.1" in scrolled_pin_branch,
    "scrolled branch must unpin only on the reader's own upward motion",
)
for handler in (last_entry_handler, area_growth_handler):
    require_source("distanceFromBottom < 48" not in handler,
                   "new rows and area growth must not re-pin a reader who scrolled up within 48pt")
    require_source("tracking.distanceFromBottom <= 1" in handler and "distanceFromBottom <= 8" not in handler,
                   "new rows and area growth re-pin only a reader already at the end, never one who just scrolled up")
require_source(
    "lastReaderMovementAt) >= 8.0" in interacting_branch,
    "a continuously moving non-wheel drag must not hit the lost-event timeout",
)
require_source(
    "distanceFromBottom < 48" not in scrolled_pin_branch,
    "scrolled branch must not keep pinning within a 48pt band",
)
require_source(
    "tracking.isReaderInteracting" in scrolled_pin_branch and "distanceFromBottom <= 8" in scrolled_pin_branch,
    "scrolled branch must unpin on upward reader movement and re-pin only within 8pt",
)
print("PASS: wheel preserves history loading; history pages record and restore one reader anchor")

# Above-viewport height stability: per-row frozen estimates prevent meanHeight drift from
# moving top spacers, and row geometry changes strictly above the viewport synchronously
# compensate NSClipView without cancelling gestures or fighting history/placement/pinning.
measurements_class = declaration("private final class TimelineMeasurements")
row_height_fn = declaration("    func rowHeight(_ id: String) -> CGFloat {")
prefix_fn = declaration("    func prefix(_ blocks: [DisplayBlock]) -> [CGFloat] {")
invalidate_fn = declaration("    func invalidate(width: CGFloat) {")
restore_frames_fn = declaration("    func restoreFrames(_ restored: [String: CGRect]) {")
row_fn = declaration("    private func row(_ block: DisplayBlock,")
above_viewport_if_needed = declaration("    private func compensateAboveViewportIfNeeded(")
above_viewport_skip_reason = declaration("    private func aboveViewportSkipReason(")
tracking_compensate = declaration("    func compensateAboveViewport(delta: CGFloat, rowID: String) -> CGFloat {")
probe_compensate = declaration("        func compensateAboveViewport(delta: CGFloat, rowID: String) -> CGFloat {")

for marker in ("frozenEstimates", "func assumedHeight(_ id: String) -> CGFloat?"):
    require_source(marker in measurements_class, f"TimelineMeasurements must maintain frozen estimates ({marker!r})")
for marker in ("frames[id]?.height", "frozenEstimates[id]", "meanHeight"):
    require_source(marker in row_height_fn, f"rowHeight must read measured height, else freeze meanHeight ({marker!r})")
require_source("rowHeight(blocks[index].id)" in prefix_fn, "prefix must build sums through rowHeight")
require_source("frozenEstimates.removeAll()" in invalidate_fn, "invalidate(width:) must clear frozenEstimates")
require_source("frozenEstimates.removeAll()" in restore_frames_fn, "restoreFrames(_:) must clear frozenEstimates")

for marker in ("measurements.assumedHeight(block.id)", "compensateAboveViewportIfNeeded("):
    require_source(marker in row_fn, f"row geometry handler must query assumedHeight and compensate above-viewport changes ({marker!r})")
for marker in (
    "let liveOffset = tracking.liveOffset",
    "let viewportTop = liveOffset - Chrome.contentTopInset",
    "frame.minY + assumedHeight <= viewportTop",
    "abs(delta) > 0.5",
    "aboveViewportSkipReason(",
    "tracking.compensateAboveViewport(delta: delta, rowID: blockID)",
):
    require_source(marker in above_viewport_if_needed, f"compensateAboveViewportIfNeeded must check live above-viewport bounds ({marker!r})")
for marker in (
    "measurementGeneration != measurements.generation",
    "stackOwner != stackGeneration",
    "tracking.rebuildingStackGeneration != nil",
    "remeasurePending",
    "historyLoadPending",
    "tracking.historyLoadPending",
    "tracking.isRestoringHistory",
    "tracking.isSyncShiftingHistory",
    "tracking.placementToken != nil",
    "tracking.isPinnedToBottom",
    "anchorsBottomOnGrowth",
    "tracking.isNudging",
    "liveResize.isActive",
    "isReshaping",
):
    require_source(marker in above_viewport_skip_reason, f"above-viewport compensation must skip on {marker!r}")

require_source(
    "probeView.compensateAboveViewport(delta: delta, rowID: rowID)" in tracking_compensate,
    "TimelineScrollTracking.compensateAboveViewport must delegate synchronously to ProbeView",
)
for marker in (
    "clip.scroll(to: clip.constrainBoundsRect(target).origin)",
    "scrollView.reflectScrolledClipView(clip)",
    "lastDocumentHeight = documentView.frame.height",
    "lastClipMinY = afterY",
    "wheelSinceObservation = 0",
    "noteAboveViewportCompensation(",
):
    require_source(marker in probe_compensate, f"ProbeView.compensateAboveViewport must shift clip and update baselines ({marker!r})")
require_source(
    "noteUserNavigation" not in probe_compensate and "noteUserNavigation" not in tracking_compensate,
    "above-viewport compensation must never cancel reader gesture or momentum via noteUserNavigation",
)
print("PASS: frozen estimates and synchronous above-viewport compensation guards verified")

build_tail = declaration("    private func buildTail(")
for marker in (
    "built.blocks[..<built.stableCount]",
    ".headsWorking",
    ".turn(_, _, _, nil, _)",
    "return nil",
):
    require_source(
        marker in build_tail,
        f"buildTail must guard kept prefix against synthetic or unfinished blocks ({marker!r})",
    )
require_source(
    build_tail.index(".headsWorking") < build_tail.index("DisplayBlock.build(")
    and build_tail.index(".turn(_, _, _, nil, _)") < build_tail.index("DisplayBlock.build("),
    "buildTail must reject .headsWorking and unfinished .turn in kept prefix before calling DisplayBlock.build",
)
print("PASS: buildTail guards kept prefix against .headsWorking and unfinished .turn")

# Cached-column reveal without width or font changes must reconcile from recorded
# hidden-state frames instead of tearing down and rebuilding the entire row stack;
# never-shown prebuilt columns must not schedule a reveal remeasure on outlineIDs updates.
invalidate_measurements = declaration("    private func invalidateMeasurements(")
remeasure_only_branch = declaration(
    "        if !widthChanged, !fontsChanged, widthLayout.needsRemeasure, !remeasurePending {"
)
outline_ids_handler = declaration("        .onChange(of: outlineIDs) {")

require_source(
    remeasure_only_branch in invalidate_measurements,
    "invalidateMeasurements must contain a lightweight remeasure-only path when width and fonts are unchanged",
)
for marker in (
    "widthLayout.needsRemeasure = false",
    "if !tracking.isPinnedToBottom, let readerAnchor",
    "keepAnchor(readerAnchor.0, offset: readerAnchor.1, scrollFirst: false)",
    "updateMountedWindow(in: blocks, offset: tracking.offset, height: viewportHeight)",
    "tracking.requestMeasurementPass()",
    "return",
):
    require_source(
        marker in remeasure_only_branch,
        f"remeasure-only reveal path must reconcile in place ({marker!r})",
    )
for forbidden in (
    "measurements.invalidate(",
    "TableBlock.forgetMeasuredWidths()",
    "bumpStackGeneration()",
    "remeasurePending = true",
    "SwitchLatency.noteStackRebuild(",
):
    require_source(
        forbidden not in remeasure_only_branch,
        f"remeasure-only reveal path must not trigger a full stack rebuild ({forbidden!r})",
    )
require_source(
    invalidate_measurements.index(remeasure_only_branch)
    < invalidate_measurements.index("measurements.invalidate(width: width)")
    and invalidate_measurements.index(remeasure_only_branch)
    < invalidate_measurements.index("bumpStackGeneration()")
    and invalidate_measurements.index(remeasure_only_branch)
    < invalidate_measurements.index("SwitchLatency.noteStackRebuild("),
    "remeasure-only path must return before measurements.invalidate, bumpStackGeneration and SwitchLatency.noteStackRebuild",
)
require_source(
    "widthLayout.hasBeenShown" in outline_ids_handler
    and "!columnVisibility.isShown" in outline_ids_handler
    and "widthLayout.needsRemeasure = true" in outline_ids_handler,
    "outlineIDs handler must guard needsRemeasure with widthLayout.hasBeenShown",
)
print("PASS: cached-column reveal skips full stack rebuild on remeasure-only and guards outlineIDs with hasBeenShown")

# Window-occlusion changes (popovers, tooltips, menus, unrelated windows) must not
# invalidate every mounted ThreadTimeline via a global FrontMonitor revision counter.
# Return-to-front signals route per window through weak subscribers instead.
timeline_body = declaration("    var body: some View {")
timeline_scroll = declaration("    private func timelineScroll(")
FRONT_MONITOR_SOURCE = (ROOT / "Tivano/App/Views/Chat/FrontMonitor.swift").read_text()
require_source(
    "final class FrontMonitor" not in SOURCE,
    "FrontMonitor lives in FrontMonitor.swift, not the ThreadTimeline hotspot",
)
try:
    _front_start = FRONT_MONITOR_SOURCE.index("final class FrontMonitor {")
except ValueError:
    raise SystemExit("FAIL: missing extraction marker 'final class FrontMonitor {' in FrontMonitor.swift") from None
front_monitor = FRONT_MONITOR_SOURCE[_front_start:]
dismantle_probe = declaration("    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {")

require_source(
    "FrontMonitor.shared.revision" not in SOURCE
    and "FrontMonitor.shared.revision" not in FRONT_MONITOR_SOURCE
    and "FrontMonitor.shared.revision" not in timeline_body
    and "FrontMonitor.shared.revision" not in timeline_scroll,
    "ThreadTimeline must not observe FrontMonitor.shared.revision in body or .onChange",
)
require_source(
    "var revision" not in front_monitor,
    "FrontMonitor must not expose a global observed revision counter",
)
for marker in (
    "ObjectIdentifier(window)",
    "func register(",
    "func unregister(",
    "hasSubscribers(for: window)",
    "deliverReturnToFront(",
    "tracking.noteReturnToFront(",
):
    require_source(
        marker in front_monitor,
        f"FrontMonitor must filter and route occlusion notifications per window ({marker!r})",
    )
for marker in ("syncFrontSubscription()", "removeFrontSubscription()"):
    require_source(
        marker in probe_view,
        f"ProbeView must manage per-window FrontMonitor subscriptions ({marker!r})",
    )
require_source(
    "removeFrontSubscription()" in dismantle_probe,
    "ScrollViewProbe.dismantleNSView must remove the FrontMonitor subscription",
)
print("PASS: return-to-front routes per window without observing a global FrontMonitor revision")

# Viewport height seeds from initialPaneHeight in resizeStep increments and skips equal writes;
# ColumnShownReaction drops duplicate armViewportRefresh; reattach restores tracking closures
# and top fade; TimelinePresentationStore exposes internal remove(_:).
viewport_geom_handler = declaration("        .onGeometryChange(for: CGFloat.self, of: Self.visibleHeight) {")
column_shown_reaction = declaration("        .modifier(ColumnShownReaction(visibility: columnVisibility, initial: true) {")
timeline_on_appear = declaration("        .onAppear {\n            // A column taken out of the window")
probe_did_move = declaration("        override func viewDidMoveToWindow() {")
presentation_store = declaration("enum TimelinePresentationStore {")
initial_cold_window = declaration("    private func initialColdWindow(")
initial_frame_reaction = declaration("    private struct InitialFrameReaction: ViewModifier {")

require_source(
    "measuredViewportHeight ?? Self.steppedHeight(initialPaneHeight)" in SOURCE
    and "let stepped = Self.steppedHeight(height)" in viewport_geom_handler
    and "if stepped != viewportHeight { measuredViewportHeight = stepped }" in viewport_geom_handler,
    "ThreadTimeline must seed viewportHeight from initialPaneHeight in resizeStep steps and skip equal writes",
)
require_source(
    "armViewportRefresh" not in column_shown_reaction,
    "ColumnShownReaction must not duplicate armViewportRefresh already gated in setColumnShown/noteReturnToFront",
)
for marker in (
    "bindReveal()",
    "tracking.navigationAction = cancelHistoryRequest",
    "tracking.layoutAction = { settleMeasurements(in: blocks) }",
):
    require_source(
        marker in timeline_on_appear,
        f"ThreadTimeline.onAppear must rebind closures cleared in onDisappear ({marker!r})",
    )
require_source(
    "syncTopFade()" in probe_did_move,
    "ProbeView.viewDidMoveToWindow must reattach top fade via syncTopFade()",
)
require_source(
    "private enum TimelinePresentationStore" not in SOURCE
    and "static func remove(_ id: UUID)" in presentation_store
    and "entries.removeValue(forKey: id)" in presentation_store
    and "order.removeAll { $0 == id }" in presentation_store,
    "TimelinePresentationStore must expose internal static func remove(_ id: UUID)",
)
require_source(
    "initialFrame.isActive" in initial_cold_window and "initialFrame.isActive" in initial_frame_reaction,
    "ThreadTimeline must observe initialFrame via the constant ChatColumnInitialFrame object",
)
print("PASS: viewport height seeding, reattach closure restore, and TimelinePresentationStore.remove verified")


# Only unrelated dependencies are stubbed. The measured-height implementation and
# asynchronous visibility/repair methods below are the actual production code.
swift = r'''
import Foundation
import QuartzCore

struct DisplayBlock { let id: String }
enum Chrome { static let contentTopInset: CGFloat = 16 }
enum TimelineMetrics { static let rowSpacing: CGFloat = 12 }

/// Counts what the production tracking reports; the runtime's flush pacing reads the count.
@MainActor
final class ThreadRuntime {
    var shownTimelines = 0
    func noteTimeline(shown: Bool) { shownTimelines += shown ? 1 : -1 }
}
'''
swift += "\n" + history_anchor_math
swift += "\n@MainActor\n" + declaration("private final class TimelineMeasurements")
swift += r'''
@MainActor
private final class TrackingHarness {
    var columnIsShown = false
    weak var shownRuntime: ThreadRuntime?
    var blankWatch: Task<Void, Never>?
    var viewportRefreshTask: Task<Void, Never>?
    var refreshPending = false
    var refreshesInBurst = 0
    var burstStartedAt: CFTimeInterval = 0
    var drift: CGFloat = 0
    var blankRepairs = 0
    var checkRequest = 0
    var refreshRequest = 0
    var showsNothing = true
    var isPinnedToBottom = true
    var endUnseen = false
    var distanceFromBottom: CGFloat = 0
    var isNudging = false
    var endedActivity = 0
    func endActivity() { endedActivity += 1 }
    func trace(_ name: StaticString, _ source: StaticString, disposition: String = "") {}
'''
for name in ("setColumnShown", "armBlankWatch", "noteReturnToFront", "armViewportRefresh"):
    swift += "\n" + declaration(f"    func {name}(")
swift += "\n}\n"
swift += r'''
@main
struct Checks {
    /// The refresh fires after production's 300 ms wait; a fixed sleep with a small margin
    /// fails on a loaded host, so wait for the expected state (up to 5 s) instead.
    @MainActor static func eventually(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @MainActor static func main() async {
        let deltaH: CGFloat = 480
        precondition(HistoryAnchorMath.readerDelta(offsetChange: 0, growth: deltaH, anchorsBottom: true) == 0,
                     "uncompensated insertion frame must not count as reader movement")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: deltaH, growth: deltaH, anchorsBottom: true) == 0,
                     "bottom-anchored insertion frame must subtract growth")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: deltaH - 90, growth: deltaH, anchorsBottom: true) == -90,
                     "bottom-anchored insertion frame must preserve simultaneous upward reader scroll")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: -90, growth: deltaH, anchorsBottom: true) == -90,
                     "uncompensated insertion frame must preserve simultaneous upward reader scroll")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: -64, growth: 0, anchorsBottom: true) == -64,
                     "pure upward scroll frame must return offsetChange unchanged")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: 42, growth: 0, anchorsBottom: false) == 42,
                     "pure downward scroll frame must return offsetChange unchanged")
        precondition(HistoryAnchorMath.readerDelta(offsetChange: -64, growth: deltaH, anchorsBottom: false) == -64,
                     "top-anchored frame must return offsetChange unchanged")

        let anchorMeasure = TimelineMeasurements()
        anchorMeasure.restoreFrames(["anchor": CGRect(x: 0, y: 200, width: 720, height: 120)])
        let initialOffset: CGFloat = 150
        let anchorOffset = anchorMeasure.viewportFrame("anchor", offset: initialOffset)!.minY
        anchorMeasure.restoreFrames(["anchor": CGRect(x: 0, y: 200 + deltaH, width: 720, height: 120)])

        let stationaryMinY = anchorMeasure.viewportFrame("anchor", offset: initialOffset)!.minY
        let stationaryRestore = HistoryAnchorMath.restoreDelta(
            anchorMinY: stationaryMinY,
            anchorOffset: anchorOffset,
            readerDelta: 0
        )
        precondition(stationaryRestore == deltaH,
                     "stationary restoreDelta must equal inserted height deltaH, got \(stationaryRestore)")
        precondition(anchorMeasure.viewportFrame("anchor", offset: initialOffset + stationaryRestore)!.minY == anchorOffset,
                     "stationary restore must keep anchor at its original viewport minY")

        let upwardScroll: CGFloat = -120
        let uncompensatedOffset = initialOffset + upwardScroll
        let uncompensatedMinY = anchorMeasure.viewportFrame("anchor", offset: uncompensatedOffset)!.minY
        let movingRestore = HistoryAnchorMath.restoreDelta(
            anchorMinY: uncompensatedMinY,
            anchorOffset: anchorOffset,
            readerDelta: upwardScroll
        )
        precondition(movingRestore == deltaH,
                     "upward-scrolling restoreDelta must compensate only deltaH without pulling reader back, got \(movingRestore)")
        let restoredOffset = uncompensatedOffset + movingRestore
        precondition(restoredOffset == initialOffset + deltaH + upwardScroll,
                     "restored offset must preserve upward reader scroll")
        precondition(anchorMeasure.viewportFrame("anchor", offset: restoredOffset)!.minY == anchorOffset - upwardScroll,
                     "upward reader scroll must move anchor down in viewport rather than yanking reader back")

        let compensatedOffset = initialOffset + deltaH + upwardScroll
        let compensatedMinY = anchorMeasure.viewportFrame("anchor", offset: compensatedOffset)!.minY
        precondition(HistoryAnchorMath.restoreDelta(
            anchorMinY: compensatedMinY,
            anchorOffset: anchorOffset,
            readerDelta: upwardScroll
        ) == 0, "already-compensated upward scroll must have zero restoreDelta")

        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: 0
        ) == deltaH, "unanchored history growth must synchronously shift by growth")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: -90
        ) == deltaH, "unanchored history growth with upward reader scroll must still shift by growth")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: deltaH
        ) == 0, "bottom-anchored history growth must not double-shift")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: deltaH - 90
        ) == 0, "bottom-anchored history growth with upward reader scroll must not double-shift")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: 100,
            clipMinYChange: 20,
            readerMovement: -80
        ) == 0, "an anchor move hidden by coalesced upward wheel movement must not shift again")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: 100,
            clipMinYChange: -80,
            readerMovement: -80
        ) == 100, "upward wheel movement without an anchor move must still shift by growth")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: false,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: 0
        ) == 0, "non-history growth must never trigger sync shift")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: true,
            isNudging: false,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: 0
        ) == 0, "sync shift must not run while async restore is active")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: true,
            isPinnedToBottom: false,
            growth: deltaH,
            clipMinYChange: 0
        ) == 0, "sync shift must not run while nudging")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: true,
            growth: deltaH,
            clipMinYChange: 0
        ) == 0, "sync shift must not run when pinned to bottom")
        precondition(HistoryAnchorMath.syncShift(
            historyLoadPending: true,
            isRestoringHistory: false,
            isNudging: false,
            isPinnedToBottom: false,
            growth: 1,
            clipMinYChange: 0
        ) == 0, "sync shift must ignore growth <= 1")
        print("PASS: HistoryAnchorMath filters anchor growth and preserves upward reader scroll")

        let m = TimelineMeasurements()
        var reference: [String: CGRect] = [:]
        var fallback: CGFloat = 160
        func estimate() -> CGFloat {
            let heights = reference.values.map(\.height).filter { $0.isFinite && $0 > 0 }
            return heights.isEmpty ? fallback : min(1600, max(48, heights.reduce(0, +) / CGFloat(heights.count)))
        }
        var estimateProbe = 0
        func checkEstimate() {
            estimateProbe += 1
            precondition(abs(m.rowHeight("unknown-\(estimateProbe)") - estimate()) < 0.000001)
        }
        checkEstimate()
        // Repeated streaming growth, replacement, origin-only changes, zero and
        // non-finite values must agree with the original full-scan calculation.
        for index in 0..<20_000 {
            let id = "row-\(index % 173)"
            let height: CGFloat = index % 101 == 0 ? .infinity : (index % 79 == 0 ? 0 : CGFloat((index * 37) % 5000) / 4)
            let frame = CGRect(x: 0, y: CGFloat(index), width: 400, height: height)
            let expectedChange = reference[id]?.height != frame.height
            precondition(m.record(id, frame: frame, generation: m.generation) == expectedChange)
            reference[id] = frame
            checkEstimate()
        }
        let previousGeneration = m.generation
        fallback = estimate()
        m.invalidate(width: 720)
        reference.removeAll()
        checkEstimate()
        precondition(!m.record("stale", frame: CGRect(x: 0, y: 0, width: 400, height: 900), generation: previousGeneration))
        precondition(m.frames.isEmpty)
        reference = ["restored": CGRect(x: 0, y: 120, width: 720, height: 400)]
        m.restoreFrames(reference)
        checkEstimate()
        let moved = CGRect(x: 0, y: 240, width: 720, height: 400)
        precondition(!m.record("restored", frame: moved, generation: m.generation))
        reference["restored"] = moved
        checkEstimate()
        precondition(m.viewportFrame("restored", offset: 30)?.minY == 226)
        m.restoreFrames([:])
        reference.removeAll()
        checkEstimate()
        print("PASS: 20,000 height updates, restoration, invalidation and stale generations")

        // Frozen per-row estimates: measuring rows below the viewport must not shift
        // prefix sums of unmeasured rows above it, while measured rows keep exact heights.
        let frozen = TimelineMeasurements()
        let frozenBlocks = (0..<6).map { DisplayBlock(id: "b-\($0)") }
        let initialPrefix = frozen.prefix(frozenBlocks)
        let aboveBefore = initialPrefix[3]
        precondition(frozen.assumedHeight("b-0") == 160, "unmeasured row in prefix must freeze initial estimate")
        precondition(frozen.assumedHeight("unseen") == nil, "never-placed row must have nil assumedHeight")
        precondition(frozen.record("b-4", frame: CGRect(x: 0, y: 800, width: 720, height: 1200), generation: frozen.generation))
        precondition(frozen.record("b-5", frame: CGRect(x: 0, y: 2012, width: 720, height: 1400), generation: frozen.generation))
        let afterBelowPrefix = frozen.prefix(frozenBlocks)
        precondition(afterBelowPrefix[3] == aboveBefore,
                     "measuring rows below the window must not change the prefix sum of unmeasured rows above it")
        precondition(frozen.rowHeight("b-0") == 160 && frozen.rowHeight("b-1") == 160 && frozen.rowHeight("b-2") == 160,
                     "frozen estimates for unmeasured rows above the window must stay constant")
        precondition(frozen.rowHeight("brand-new") > 1000,
                     "meanHeight must still track measured heights for newly estimated rows")
        precondition(frozen.assumedHeight("b-1") == 160)
        precondition(frozen.record("b-1", frame: CGRect(x: 0, y: 172, width: 720, height: 240), generation: frozen.generation))
        precondition(frozen.assumedHeight("b-1") == 240 && frozen.rowHeight("b-1") == 240,
                     "a measured row must use its exact measured height for future layouts and spacers")
        frozen.invalidate(width: 680)
        precondition(frozen.assumedHeight("b-0") == nil, "invalidate(width:) must clear frozen estimates")
        _ = frozen.rowHeight("b-0")
        precondition(frozen.assumedHeight("b-0") != nil)
        frozen.restoreFrames(["b-4": CGRect(x: 0, y: 0, width: 680, height: 300)])
        precondition(frozen.assumedHeight("b-0") == nil, "restoreFrames(_:) must clear frozen estimates")
        print("PASS: frozen estimates keep prefix sums above the window stable")

        let t = TrackingHarness()
        let r = ThreadRuntime()
        t.armBlankWatch()
        t.armViewportRefresh()
        t.noteReturnToFront()
        precondition(t.blankWatch == nil && t.viewportRefreshTask == nil)
        precondition(t.checkRequest == 0 && t.refreshRequest == 0)

        t.setColumnShown(true, on: r)
        await eventually { t.checkRequest >= 2 && t.refreshRequest >= 1 }
        try? await Task.sleep(for: .milliseconds(380)) // no extra requests may follow
        precondition(t.checkRequest == 2 && t.refreshRequest == 1, "visible column: expected 2 checks and 1 refresh, got \(t.checkRequest)/\(t.refreshRequest)")
        let checked = t.checkRequest
        t.setColumnShown(true, on: r)
        precondition(t.checkRequest == checked, "repeated visibility must be inert") // repeated visibility is inert

        // Hide after a refresh has entered its asynchronous wait. Its canceled
        // continuation must not fire or clear the next visible column's task.
        t.isNudging = true
        t.armViewportRefresh()
        t.armBlankWatch()
        try? await Task.sleep(for: .milliseconds(25))
        t.setColumnShown(false, on: r)
        let hiddenChecks = t.checkRequest
        let hiddenRefreshes = t.refreshRequest
        t.armBlankWatch()
        t.armViewportRefresh()
        try? await Task.sleep(for: .milliseconds(380))
        precondition(t.checkRequest == hiddenChecks && t.refreshRequest == hiddenRefreshes, "hidden column must not check or refresh")
        await eventually { !t.refreshPending && t.endedActivity == 1 }
        precondition(!t.refreshPending && t.endedActivity == 1, "hiding must end the pending refresh once, got pending=\(t.refreshPending) ended=\(t.endedActivity)")

        t.setColumnShown(true, on: r)
        try? await Task.sleep(for: .milliseconds(25))
        t.setColumnShown(false, on: r)
        t.setColumnShown(true, on: r)
        let returnChecks = t.checkRequest
        await eventually { t.refreshRequest >= hiddenRefreshes + 1 && t.checkRequest >= returnChecks + 1 && !t.refreshPending }
        try? await Task.sleep(for: .milliseconds(380)) // no extra requests may follow
        precondition(t.refreshRequest == hiddenRefreshes + 1, "rapid return: expected exactly one refresh, got \(t.refreshRequest - hiddenRefreshes)")
        precondition(t.checkRequest == returnChecks + 1, "rapid return: expected exactly one check, got \(t.checkRequest - returnChecks)")
        precondition(!t.refreshPending, "rapid return left a refresh pending")
        t.setColumnShown(false, on: r)
        precondition(r.shownTimelines == 0, "hidden column must leave no visible count, got \(r.shownTimelines)")
        print("PASS: hidden/prebuilt suppression, visible repair, cancellation and rapid return")

        // The runtime's visible count: one per shown timeline, inert on repeats, moved
        // with a runtime swapped under a shown timeline, and never left behind on hide.
        let u = TrackingHarness()
        let first = ThreadRuntime()
        let second = ThreadRuntime()
        u.setColumnShown(true, on: first)
        u.setColumnShown(true, on: first)
        precondition(first.shownTimelines == 1, "repeated show must count once, got \(first.shownTimelines)")
        u.setColumnShown(true, on: second)
        precondition(first.shownTimelines == 0 && second.shownTimelines == 1, "swap must move the count, got \(first.shownTimelines)/\(second.shownTimelines)")
        u.setColumnShown(false, on: second)
        u.setColumnShown(false, on: second)
        precondition(second.shownTimelines == 0, "hide must take the count back once, got \(second.shownTimelines)")
        print("PASS: visible-timeline count pairs show and hide across runtime swaps")

        // Healthy cached reveal and return-to-front arm the blank watch but skip checkRequest
        // and viewport refresh; each repair trigger still bumps both.
        let healthy = TrackingHarness()
        healthy.showsNothing = false
        healthy.isPinnedToBottom = true
        healthy.endUnseen = false
        healthy.distanceFromBottom = 0
        healthy.setColumnShown(true, on: first)
        precondition(healthy.blankWatch != nil, "healthy reveal must still arm blankWatch")
        precondition(healthy.checkRequest == 0 && healthy.viewportRefreshTask == nil,
                     "healthy pinned reveal must not bump checkRequest or arm viewport refresh")
        healthy.noteReturnToFront()
        precondition(healthy.blankWatch != nil && healthy.checkRequest == 0 && healthy.viewportRefreshTask == nil,
                     "healthy pinned return-to-front must not bump checkRequest or arm viewport refresh")

        // Unpinned scrolled-up chat: last block is below fold (endUnseen = true), still healthy.
        healthy.isPinnedToBottom = false
        healthy.endUnseen = true
        healthy.distanceFromBottom = 400
        healthy.noteReturnToFront()
        precondition(healthy.blankWatch != nil && healthy.checkRequest == 0 && healthy.viewportRefreshTask == nil,
                     "healthy unpinned return-to-front must not bump checkRequest or arm viewport refresh")

        // Each repair condition triggers checkRequest and viewport refresh.
        healthy.isPinnedToBottom = true
        healthy.endUnseen = true
        healthy.distanceFromBottom = 0
        healthy.noteReturnToFront()
        precondition(healthy.checkRequest == 1 && healthy.viewportRefreshTask != nil,
                     "pinned unseen end must trigger repair and viewport refresh")
        healthy.viewportRefreshTask?.cancel()
        healthy.viewportRefreshTask = nil
        healthy.refreshPending = false

        healthy.isPinnedToBottom = false
        healthy.endUnseen = false
        healthy.distanceFromBottom = -4
        healthy.noteReturnToFront()
        precondition(healthy.checkRequest == 2 && healthy.viewportRefreshTask != nil,
                     "negative distance from bottom must trigger repair and viewport refresh")
        healthy.viewportRefreshTask?.cancel()
        healthy.viewportRefreshTask = nil
        healthy.refreshPending = false

        healthy.isPinnedToBottom = true
        healthy.endUnseen = false
        healthy.distanceFromBottom = 4
        healthy.noteReturnToFront()
        precondition(healthy.checkRequest == 3 && healthy.viewportRefreshTask != nil,
                     "pinned with distance > 1 pt must trigger repair and viewport refresh")
        healthy.setColumnShown(false, on: first)
        print("PASS: healthy reveal skips repair while blankWatch and all repair triggers stay intact")
    }
}
'''
OUT.mkdir(parents=True, exist_ok=True)
source = OUT / "Checks.swift"
source.write_text(swift)
binary = OUT / "checks"
subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", str(source), "-o", str(binary)], check=True, cwd=ROOT)
subprocess.run([str(binary)], check=True, cwd=ROOT)
