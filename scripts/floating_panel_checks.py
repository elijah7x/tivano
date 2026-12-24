#!/usr/bin/env python3
"""Offline source guards for floating panel Off mode and issue #56."""
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
TIMELINE = 'Tivano/App/Views/Chat/ThreadTimeline.swift'
SUBAGENT_PANEL = 'Tivano/App/Views/Chat/SubagentPanel.swift'
APP_SETTINGS = 'Tivano/App/AppSettings.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'
APP_MODEL_HYDRA = 'Tivano/App/AppModel+Hydra.swift'
CHAT_VIEW = 'Tivano/App/Views/Chat/ChatView.swift'
RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
PROGRESS_BAR = 'Tivano/App/Views/Chat/HydraProgressBar.swift'
ACTIVITY_TREE = 'Tivano/App/Views/Chat/ActivityTree.swift'
TIMELINE_ROWS = 'Tivano/App/Views/Chat/TimelineRows.swift'
WEATHER = 'Tivano/App/AppModel+Weather.swift'
COMPOSER_VIEW = 'Tivano/App/Views/Composer/ComposerView.swift'
HYDRA_PANEL = 'Tivano/App/Views/Chat/HydraPanel.swift'
HYDRA_SETTINGS = 'Tivano/App/Views/Settings/HydraSettingsPage.swift'
SOURCES = (
    TIMELINE,
    SUBAGENT_PANEL,
    APP_SETTINGS,
    APP_MODEL,
    APP_MODEL_HYDRA,
    CHAT_VIEW,
    RUNTIME,
    PROGRESS_BAR,
    ACTIVITY_TREE,
    TIMELINE_ROWS,
    WEATHER,
    COMPOSER_VIEW,
    HYDRA_PANEL,
    HYDRA_SETTINGS,
)


def block(source, marker, label):
    count = source.count(marker)
    if count != 1:
        raise ValueError(f'{label}: marker {marker!r} found {count} times, expected 1')
    start = source.index(marker)
    opening = source.find('{', start)
    if opening < 0:
        raise ValueError(f'{label}: no opening brace after {marker!r}')
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == '{':
            depth += 1
        elif source[index] == '}':
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise ValueError(f'{label}: no closing brace for {marker!r}')


def require(source, needle, label):
    if needle not in source:
        raise ValueError(f'{label}: missing {needle!r}')


def require_absent(source, needle, label):
    if needle in source:
        raise ValueError(f'{label}: unexpected {needle!r}')


def strip_line_comments(text):
    return '\n'.join(line.split('//', 1)[0] for line in text.splitlines())


def normalize_call(text):
    compact = ' '.join(text.split())
    compact = re.sub(r'\(\s+', '(', compact)
    compact = re.sub(r'\s+\)', ')', compact)
    compact = re.sub(r'\s*,\s*', ', ', compact)
    return compact


def check_working_indicator_max_width(sources):
    label = '#56 WorkingIndicator card width'
    indicator = block(sources[TIMELINE], 'private struct WorkingIndicator: View {', label)
    require(indicator, '.frame(maxWidth: showsCard ? Self.cardWidth : nil)', label)
    require_absent(indicator, 'width: showsCard', label)


def check_working_indicator_toggle_unanimated(sources):
    label = 'WorkingIndicator toggle is unanimated'
    indicator = block(sources[TIMELINE], 'private struct WorkingIndicator: View {', label)
    body = block(indicator, '    var body: some View {', label)
    require(body, 'disablesAnimations = true', label)
    require_absent(body, 'withAnimation(.snappy(duration: 0.24))', label)


def check_delegation_strip_unanimated(sources):
    label = 'delegation block strip is unanimated'
    hold = block(
        sources[RUNTIME],
        '    private func holdSentDelegationBlock(_ entryID: String, castsRoles: Bool = false) {',
        label,
    )
    require(hold, 'disablesAnimations = true', label)
    require_absent(hold, 'withAnimation(Chrome.panelSlide)', label)


def check_subagent_panel_top_fade(sources):
    label = '#56 SubagentPanel timeline fade'
    panel = block(sources[SUBAGENT_PANEL], 'struct SubagentPanel: View {', label)
    require(panel, 'usesTimelineTopFade: true', label)
    require_absent(panel, '.chromeEdgeFade', label)


def check_off_default_and_spawn(sources):
    label = 'Floating panels default on and auto-pop setting retired'
    settings_init = block(sources[APP_SETTINGS], '    init() {', label)
    require(settings_init, 'hydraAutoOpensPanels = true', label)
    require_absent(sources[APP_SETTINGS], 'hydraAutoPopsHeads', label)
    require_absent(sources[HYDRA_SETTINGS], 'Floating panel layout', label)
    require_absent(sources[HYDRA_SETTINGS], 'enum PanelLayout', label)


def check_off_hides_without_stopping(sources):
    label = 'Off setting hide handler'
    handler = block(
        sources[APP_MODEL],
        '        settings.onHydraAutoOpensPanelsChanged = { [weak self] in',
        label,
    )
    require(handler, '!self.settings.hydraAutoOpensPanels', label)
    require(handler, 'self.hideFloatingSubagentPanels()', label)
    hide = block(
        sources[APP_MODEL],
        '    private func hideFloatingSubagentPanels() {',
        label,
    )
    require(hide, 'updateThread(helper.id) { $0.isInPanel = false }', label)
    require(hide, 'runtime.isHydraPanelHidden = true', label)
    for source in (handler, hide):
        require_absent(source, 'closeSubagent(', label)
        require_absent(source, 'dismissHydraHeads(', label)


def check_hydra_unhide_respects_off(sources):
    label = 'Off setting insertHydraHead unhide'
    insert = block(sources[APP_MODEL_HYDRA], '    private func insertHydraHead(', label)
    unhide = 'leadRuntime.isHydraPanelHidden = false'
    if insert.count(unhide) != 1:
        raise ValueError(f'{label}: expected exactly one {unhide!r}')
    guard = block(insert, '        if settings.hydraAutoOpensPanels {', label)
    require(guard, unhide, label)


def check_single_right_column_and_multi_pop(sources):
    label = 'Single right-column floating panels, height-bounded multi-pop, and unclipped strip'
    geometry = block(
        sources[CHAT_VIEW],
        '    static func geometry(members: PanelMembers, runtime: ThreadRuntime, model: AppModel, paneSize: CGSize, composerAreaHeight: CGFloat, holdsHydra: Bool = false, preferredSize: CGSize? = nil) -> Geometry {',
        label,
    )
    require(geometry, 'let maxColumnPanels = single.maxColumnPanels', label)
    require(geometry, 'let orderedColumn = Array(orderedAll.prefix(maxColumnPanels))', label)
    require(geometry, 'let canPopOutMore = isHydraDocked && remainingHeads.count > 1 && totalPanels < maxColumnPanels', label)
    require(geometry, 'let reserve = PanelReserve(leading: 0, trailing: totalPanels > 0 ? layout.composerReserve : 0)', label)
    require(geometry, 'let dockedSides: [PanelDockSide] = totalPanels > 0 ? [.trailing] : []', label)
    require_absent(sources[CHAT_VIEW], 'hydraAutoPopsHeads', label)
    require_absent(sources[CHAT_VIEW], 'acrossTheColumn', label)

    layout = block(sources[SUBAGENT_PANEL], 'struct SubagentPanelLayout: Equatable {', label)
    require(layout, 'var maxColumnPanels: Int {', label)
    require(layout, 'func rightColumnOrigin(indexFromBottom: Int, reserve: PanelReserve) -> CGPoint {', label)
    dock_corner = block(layout, '    func dockCorner(nearest origin: CGPoint, keeping current: PanelDockCorner, docks: PanelDocks) -> PanelDockCorner {', label)
    require_absent(dock_corner, '.leading', label)
    require_absent(dock_corner, '.topLeading', label)
    require_absent(dock_corner, '.bottomLeading', label)

    strip = block(sources[HYDRA_PANEL], '    private func strip(selected: ChatThread?) -> some View {', label)
    require(strip, '.fixedSize(horizontal: false, vertical: true)', label)
    require(strip, '.layoutPriority(2)', label)
    require(strip, '.disabled(!canPopOut)', label)
    require(strip, 'Not enough vertical space for another panel', label)

    head_row = block(sources[HYDRA_PANEL], 'private struct HydraHeadRow: View {', label)
    require(head_row, 'HydraPopoverModelTag(badge: badge)', label)
    require_absent(head_row, 'HydraStatusText.long', label)

    progress_bar = block(sources[PROGRESS_BAR], 'struct HydraProgressBar: View {', label)
    require(progress_bar, 'var showsStatusRow = false', label)
    require(progress_bar, 'if showsStatusRow {', label)
    require(progress_bar, 'HydraElapsedTime(', label)
    require(progress_bar, 'HydraStatusText.short(status', label)
    head_progress = block(sources[PROGRESS_BAR], 'struct HydraHeadProgress: View {', label)
    require(head_progress, 'showsStatusRow: true', label)


def check_runtime_hidden_from_off(sources):
    label = 'Off setting ThreadRuntime initialization'
    runtime_init = block(sources[RUNTIME], '    init(threadID: UUID, app: AppModel) {', label)
    require(runtime_init, 'isHydraPanelHidden = !app.settings.hydraAutoOpensPanels', label)


def check_panel_stream_flush_floor(sources):
    label = '#56 visible in-panel stream flush floor'
    queue_delta = block(
        sources[RUNTIME],
        '    private func queueDelta(_ id: String, _ kind: DeltaKind, _ text: String) {',
        label,
    )
    require(
        queue_delta,
        'if !offscreen, app?.selectedThreadID != threadID, thread?.isInPanel == true { delay = max(delay, 90) }',
        label,
    )


def require_animation_floor(source, marker, label, floor):
    view = block(source, marker, label)
    matches = list(re.finditer(
        r'TimelineView\(\s*\.animation\(\s*minimumInterval:\s*'
        r'([0-9]+(?:\.[0-9]+)?)\s*/\s*([0-9]+(?:\.[0-9]+)?)',
        view,
    ))
    if len(matches) != 1:
        raise ValueError(f'{label}: expected one numeric animation interval, found {len(matches)}')
    numerator, denominator = (float(value) for value in matches[0].groups())
    if denominator == 0:
        raise ValueError(f'{label}: animation interval has a zero denominator')
    interval = numerator / denominator
    if interval + 1e-9 < floor:
        raise ValueError(f'{label}: {interval:g}s is faster than the {floor:g}s floor')


def check_working_title_animation_floor(sources):
    # The breathing title once ran a SwiftUI clock that re-rendered the whole window on
    # every tick (about 30% of a core while a chat ran). It must stay a Core Animation
    # layer animation drawn over the hidden original Text, which keeps the layout.
    label = 'working title Core Animation breath'
    body = block(sources[PROGRESS_BAR], 'struct HydraWorkingTitle: View {', label)
    require_absent(body, 'TimelineView', label)
    require(body, 'BreathingTitle(', label)
    require(body, '.hidden()', label)
    require(sources[PROGRESS_BAR], 'CAKeyframeAnimation(keyPath: "opacity")', label)


def check_activity_shimmer_animation_floor(sources):
    require_animation_floor(
        sources[ACTIVITY_TREE],
        'private struct ActivityShimmer: ViewModifier {',
        '#56 activity shimmer 1/30s floor',
        1.0 / 30.0,
    )


def check_close_folds_without_stopping(sources):
    label = 'panel close folds a working helper into the stream pill'
    close = block(sources[APP_MODEL], '    func closeSubagent(_ id: UUID) {', label)
    require_absent(close, 'interrupt(', label)
    require(close, 'updateThread(id) { $0.isInPanel = false }', label)
    stop_guard = block(close, '        if let runtime = existingRuntime(for: id),', label)
    stop_header = stop_guard.split('{', 1)[0]
    require(stop_header, 'runtime.backgroundTasks.isEmpty', label)
    require(stop_guard, 'runtime.stopSession()', label)
    working_helper = block(
        sources[APP_MODEL],
        '    private func isWorkingHelper(_ thread: ChatThread) -> Bool {',
        label,
    )
    require(working_helper, '!runtime.backgroundTasks.isEmpty', label)
    require_absent(sources[SUBAGENT_PANEL], 'ClosePanelPopover', label)
    require(sources[TIMELINE], 'let showsHelpersWorking = HelpersWorkingRow.shows(runtime: runtime, model: model)', label)
    require(sources[TIMELINE], 'if showsHelpersWorking {\n            full.append(.helpersWorking)', label)
    require(sources[TIMELINE_ROWS], 'return helper.isHydraHead ? runtime.isHydraPanelHidden : !helper.isInPanel', label)


def check_head_stop_reports_background_tasks(sources):
    label = 'hydraHeadTurnFinished reports stopped background commands'
    finished = block(
        sources[APP_MODEL_HYDRA],
        '    func hydraHeadTurnFinished(_ head: ChatThread, status: TurnStatus) {',
        label,
    )
    stop_branch = block(
        finished,
        '        if !head.provider.isAPIKeyBased, historySession == nil',
        label,
    )
    require(stop_branch, 'headRuntime.backgroundTasks', label)
    require(stop_branch, 'stopHeadSessionAfterProviderHistory()', label)
    if stop_branch.index('headRuntime.backgroundTasks') >= stop_branch.index('stopHeadSessionAfterProviderHistory()'):
        raise ValueError(f'{label}: must capture headRuntime.backgroundTasks before stopping the head session')
    require(finished, 'stoppedBackgroundTasks.isEmpty', label)
    require(
        finished,
        r'\n\n[Tivano] Background commands this sub-agent left running were stopped when it finished:',
        label,
    )
    require(finished, 'joined(separator: ", ")', label)
    require(finished, 'Their results are missing; rerun them if they matter.', label)


WEATHER_INSERT = 'workingParents.insert(parent)'
WEATHER_GUARD_TERMS = frozenset({'runtime.isRunning', '!runtime.backgroundTasks.isEmpty'})


def normalize_operand(text):
    """One boolean operand without line breaks or extra spaces (also around `!` and `.`)."""
    return re.sub(r'\s*([!.])\s*', r'\1', ' '.join(text.split()))


def split_alternatives(expression):
    """The operands of the top-level `||`s; a parenthesis hides the `||` it wraps."""
    operands = []
    depth = 0
    start = 0
    index = 0
    while index < len(expression):
        char = expression[index]
        if char == '(':
            depth += 1
        elif char == ')':
            depth -= 1
        elif depth == 0 and expression.startswith('||', index):
            operands.append(expression[start:index])
            index += 2
            start = index
            continue
        index += 1
    operands.append(expression[start:])
    return operands


def weather_parent_guard_problem(source):
    """Why the `if` guarding workingParents.insert(parent) is not exactly runtime.isRunning
    and !runtime.backgroundTasks.isEmpty joined by ||, whatever its line breaks; None when it
    is. Closing a helper's panel keeps one with background tasks out, so the sidebar weather
    must count them too or it runs on where nothing shows it."""
    normalized = ' '.join(source.split())
    count = normalized.count(WEATHER_INSERT)
    if count != 1:
        return f'expected one {WEATHER_INSERT} statement in {WEATHER}, found {count}'
    opening = normalized.rfind('{', 0, normalized.index(WEATHER_INSERT))
    guards = list(re.finditer(r'\bif\b', normalized[:opening])) if opening >= 0 else []
    if not guards:
        return f'{WEATHER_INSERT} must be the direct body of an if'
    condition = normalized[guards[-1].end():opening]
    if re.search(r'[{};]', condition):
        return f'{WEATHER_INSERT} must be the direct body of the if that guards it'
    terms = [normalize_operand(operand) for operand in split_alternatives(condition)]
    missing = sorted(WEATHER_GUARD_TERMS - set(terms))
    unexpected = sorted(set(terms) - WEATHER_GUARD_TERMS)
    if missing or unexpected:
        parts = []
        if missing:
            parts.append('missing ' + ' and '.join(repr(term) for term in missing))
        if unexpected:
            parts.append('unexpected ' + ' and '.join(repr(term) for term in unexpected))
        return (
            'its if condition must join exactly ' + ', '.join(sorted(WEATHER_GUARD_TERMS)) + ' with ||: '
            + '; '.join(parts) + f' (found {condition.strip()!r})'
        )
    return None


def check_helpers_working_agree(sources):
    """Closing a helper's panel keeps one with background tasks out (isWorkingHelper), so every
    other place a helper's work shows must count it too: the stream pill, the lead's own badge and
    the sidebar weather. Otherwise it runs on where nothing shows it."""
    label = 'every helper-at-work test counts background tasks'
    working_helper = block(sources[APP_MODEL], '    private func isWorkingHelper(_ thread: ChatThread) -> Bool {', label)
    require(working_helper, '!runtime.backgroundTasks.isEmpty', label)
    lead = block(sources[RUNTIME], '    var hasWorkingHelpers: Bool {', label)
    require(lead, '!runtime.backgroundTasks.isEmpty', label)
    hidden = block(sources[TIMELINE_ROWS], '    static func hidden(runtime: ThreadRuntime, model: AppModel) -> [ChatThread] {', label)
    require(hidden, '!helperRuntime.backgroundTasks.isEmpty', label)
    problem = weather_parent_guard_problem(sources[WEATHER])
    if problem:
        raise ValueError(f'{label}: {problem}')


def check_helpers_working_self_test(sources):
    """The weather guard matcher on the forms it must accept and the ones it must refuse."""
    label = 'every helper-at-work test counts background tasks (weather guard self-test)'
    leading = 'for thread in threadsUnobserved {\n    guard let runtime = existingRuntime(for: thread.id) else { continue }\n'
    cases = (
        (
            'one-line',
            leading + '    if runtime.isRunning || !runtime.backgroundTasks.isEmpty { workingParents.insert(parent) }\n}\n',
            True,
        ),
        (
            'two-line',
            leading + (
                '    if runtime.isRunning\n'
                '        || !runtime.backgroundTasks.isEmpty {\n'
                '        workingParents.insert(parent)\n'
                '    }\n'
                '}\n'
            ),
            True,
        ),
        (
            'without the background-task term',
            leading + '    if runtime.isRunning { workingParents.insert(parent) }\n}\n',
            False,
        ),
        (
            'with an unexpected term',
            leading + '    if runtime.isRunning || runtime.hasWorkingHelpers || !runtime.backgroundTasks.isEmpty { workingParents.insert(parent) }\n}\n',
            False,
        ),
    )
    for name, source, accepted in cases:
        problem = weather_parent_guard_problem(source)
        if accepted and problem is not None:
            raise ValueError(f'{label}: the {name} form must pass: {problem}')
        if not accepted and problem is None:
            raise ValueError(f'{label}: the {name} form must fail')


def check_timeline_width_releases_at_rest(sources):
    """At rest, TimelineWidthFrameModifier must release its fixed width instead of pinning on a
    stale paneGeometry.isShown; PaneGeometryModifier must capture isShown by value and sync it via
    onChange; ScrollFreeze must publish timelineHitTestingFrozen and notify CursorClaims."""
    timeline = sources[TIMELINE]

    width_label = 'TimelineWidthFrameModifier releases width at rest'
    width_frame = strip_line_comments(
        block(timeline, 'private struct TimelineWidthFrameModifier: ViewModifier {', width_label)
    )
    width_frame_norm = ' '.join(width_frame.split())
    require(width_frame_norm, 'isReshaping || !visibility.isShown', width_label)
    require_absent(width_frame_norm, '!paneGeometry.isShown', width_label)
    if re.search(r'!\s*paneGeometry\s*\.\s*isShown\b', width_frame):
        raise ValueError(f'{width_label}: unexpected !paneGeometry.isShown')

    geom_label = 'PaneGeometryModifier captures and syncs isShown'
    pane_geometry = strip_line_comments(
        block(timeline, 'private struct PaneGeometryModifier: ViewModifier {', geom_label)
    )
    require(pane_geometry, '[isShown]', geom_label)
    on_change = re.search(r'\.onChange\(\s*of:\s*isShown\s*(?:,|\))', pane_geometry)
    if not on_change:
        raise ValueError(f"{geom_label}: missing '.onChange(of: isShown)'")
    require(pane_geometry[on_change.start():], 'paneGeometry.isShown', geom_label)

    freeze_label = 'ScrollFreeze publishes freeze state and notifies CursorClaims'
    scroll_freeze = strip_line_comments(
        block(timeline, 'private struct ScrollFreeze: ViewModifier {', freeze_label)
    )
    require(scroll_freeze, 'timelineHitTestingFrozen', freeze_label)
    require(scroll_freeze, 'CursorClaims.noteTextFrozen()', freeze_label)


def check_pane_horizontal_containment(sources):
    """ChatView, ChatChromeRow, ThreadTimeline, TurnFileCard, and ComposerArea must cap
    horizontal growth with minWidth: 0 so rigid inner content + trailing panel reserve can
    never push the pane or top chrome bar past the window's edges."""
    # (a) ChatView.swift
    chat_label = 'ChatView pane horizontal containment'
    chat_view = block(sources[CHAT_VIEW], 'struct ChatView: View {', chat_label)
    chat_body = strip_line_comments(block(chat_view, '\n    var body: some View {', chat_label))

    timeline_marker = 'ThreadTimeline('
    safe_area_marker = '.safeAreaInset(edge: .bottom'
    if chat_body.count(timeline_marker) != 1:
        raise ValueError(
            f'{chat_label}: marker {timeline_marker!r} found {chat_body.count(timeline_marker)} times, expected 1'
        )
    if chat_body.count(safe_area_marker) != 1:
        raise ValueError(
            f'{chat_label}: marker {safe_area_marker!r} found {chat_body.count(safe_area_marker)} times, expected 1'
        )
    timeline_idx = chat_body.index(timeline_marker)
    safe_area_idx = chat_body.index(safe_area_marker)
    if safe_area_idx <= timeline_idx:
        raise ValueError(f'{chat_label}: {safe_area_marker!r} must follow {timeline_marker!r}')
    timeline_section = chat_body[timeline_idx:safe_area_idx]
    reserve_marker = '.modifier(ReserveSlide('
    if timeline_section.count(reserve_marker) != 1:
        raise ValueError(
            f'{chat_label}: marker {reserve_marker!r} found {timeline_section.count(reserve_marker)} times '
            f'between ThreadTimeline and safeAreaInset, expected 1'
        )
    after_timeline_reserve = timeline_section[timeline_section.index(reserve_marker):]
    require(
        normalize_call(after_timeline_reserve),
        '.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)',
        f'{chat_label} (ThreadTimeline ReserveSlide -> safeAreaInset)',
    )

    safe_area_block = block(chat_body, safe_area_marker, chat_label)
    safe_area_end = chat_body.index(safe_area_block) + len(safe_area_block)
    chrome_marker = 'ChatChromeRow('
    if chat_body.count(chrome_marker) != 1:
        raise ValueError(
            f'{chat_label}: marker {chrome_marker!r} found {chat_body.count(chrome_marker)} times, expected 1'
        )
    chrome_idx = chat_body.index(chrome_marker)
    if chrome_idx <= safe_area_end:
        raise ValueError(f'{chat_label}: {chrome_marker!r} must follow {safe_area_marker!r} block')
    overlay_top_matches = list(
        re.finditer(r'\.overlay\(\s*alignment:\s*\.top\s*\)\s*\{', chat_body[safe_area_end:chrome_idx])
    )
    if not overlay_top_matches:
        raise ValueError(f'{chat_label}: missing .overlay(alignment: .top) {{ before ChatChromeRow')
    chrome_overlay_start = safe_area_end + overlay_top_matches[-1].start()
    require(
        normalize_call(safe_area_block),
        '.frame(minWidth: 0, maxWidth: .infinity)',
        f'{chat_label} (composer safeAreaInset)',
    )
    after_safe_area = chat_body[safe_area_end:chrome_overlay_start]
    require(
        normalize_call(after_safe_area),
        '.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)',
        f'{chat_label} (outer pane after safeAreaInset)',
    )

    chrome_row_label = 'ChatChromeRow horizontal containment'
    chrome_row = block(sources[CHAT_VIEW], 'private struct ChatChromeRow: View {', chrome_row_label)
    chrome_row_body = strip_line_comments(block(chrome_row, '\n    var body: some View {', chrome_row_label))
    chrome_row_content = strip_line_comments(
        block(chrome_row, 'private func chromeRowContent(', chrome_row_label)
    )
    require(
        normalize_call(chrome_row_body),
        '.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)',
        f'{chrome_row_label} (body)',
    )
    require(
        normalize_call(chrome_row_content),
        '.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)',
        f'{chrome_row_label} (chromeRowContent)',
    )

    # (b) ThreadTimeline.swift
    timeline_label = 'ThreadTimeline timelineScroll horizontal containment'
    timeline_scroll = strip_line_comments(
        block(sources[TIMELINE], '    private func timelineScroll(', timeline_label)
    )
    timeline_scroll_norm = normalize_call(timeline_scroll)
    require(
        timeline_scroll_norm,
        '.frame(minWidth: 0, maxWidth: 820, alignment: .leading)',
        timeline_label,
    )
    require(
        timeline_scroll_norm,
        '.frame(minWidth: 0, maxWidth: .infinity, minHeight: viewportHeight, alignment: .top)',
        timeline_label,
    )
    scroll_view_block = block(timeline_scroll, 'return ScrollView {', timeline_label)
    scroll_view_end = timeline_scroll.index(scroll_view_block) + len(scroll_view_block)
    after_scroll = timeline_scroll[scroll_view_end:]
    pane_geom_marker = 'PaneGeometryModifier('
    if after_scroll.count(pane_geom_marker) != 1:
        raise ValueError(
            f'{timeline_label}: marker {pane_geom_marker!r} found {after_scroll.count(pane_geom_marker)} '
            f'times after ScrollView, expected 1'
        )
    before_pane_geom = after_scroll[:after_scroll.index(pane_geom_marker)]
    require(
        normalize_call(before_pane_geom),
        '.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)',
        f'{timeline_label} (ScrollView -> PaneGeometryModifier)',
    )

    # (c) TimelineRows.swift (TurnFileCard — the turn-changes card)
    turn_changes_label = 'TurnFileCard horizontal containment'
    turn_file_card = strip_line_comments(
        block(sources[TIMELINE_ROWS], 'private struct TurnFileCard: View {', turn_changes_label)
    )
    require(
        normalize_call(turn_file_card),
        '.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)',
        turn_changes_label,
    )

    # (d) ComposerView.swift
    composer_label = 'ComposerArea horizontal containment'
    composer_area = strip_line_comments(
        block(sources[COMPOSER_VIEW], 'struct ComposerArea: View {', composer_label)
    )
    composer_area_norm = normalize_call(composer_area)
    require(composer_area_norm, '.frame(minWidth: 0, maxWidth: 820)', composer_label)
    require(composer_area_norm, '.frame(minWidth: 0, maxWidth: .infinity)', composer_label)


def check_unified_panel_header_overflow_guard(sources):
    label = 'Unified HydraPanel stage capsule and SubagentPanel header overflow guard'
    hydra = sources[HYDRA_PANEL]
    subagent = sources[SUBAGENT_PANEL]

    require_absent(hydra, 'HydraSpokesMark', label)

    strip = block(hydra, '    private func strip(selected: ChatThread?) -> some View {', label)
    require(strip, 'let minDragGap: CGFloat = 16', label)
    require(strip, 'let rightButtonsWidth: CGFloat =', label)
    require(strip, 'CappedWidthLayout(maxWidth: capsuleMaxWidth)', label)
    require(strip, '.frame(minWidth: minDragGap, maxWidth: .infinity)', label)
    require(strip, '.fixedSize()', label)
    require(strip, '.layoutPriority(2)', label)

    button = block(hydra, 'private struct HydraHeadsButton: View {', label)
    require(button, 'HydraPopoverModelBadge.resolve(', label)
    require(button, 'CappedWidthLayout(maxWidth: nameMaxWidth)', label)
    require(button, 'let showsCount = !isPoppedOut && (heads.count > 1 || waiting > 0)', label)
    require(button, 'let showsCountChip = !isPoppedOut && (showsCount || selected == nil)', label)
    require(button, 'if showsCountChip {', label)
    require(button, '.padding(.trailing, showsCountChip ? 5 : Chrome.capsuleHorizontalPadding)', label)
    require(button, 'let showsDetails = model.settings.hydraShowsHeadDetails && panelWidth >= 380', label)
    require(button, '.anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent)', label)
    require(button, 'isOnStage: head.id == selected?.id', label)
    require_absent(button, '.popover(isPresented:', label)
    require_absent(button, 'MiniSpinner(', label)

    head_row = block(hydra, 'private struct HydraHeadRow: View {', label)
    require(head_row, 'let openChat: () -> Void', label)
    require(head_row, 'EnterChatMark()', label)
    require_absent(head_row, 'arrow.up.', label)
    require(head_row, 'Chrome.localized("Open %@\'s chat")', label)

    require(subagent, 'struct CappedWidthLayout: Layout {', label)
    sub_panel = block(subagent, 'struct SubagentPanel: View {', label)
    require(sub_panel, 'let minDragGap: CGFloat = 16', label)
    require(sub_panel, 'SubagentWorkingBox(title: thread.displayTitle, isRunning: runtime.isRunning, maxWidth: boxMaxWidth)', label)
    require(sub_panel, '.frame(minWidth: minDragGap, maxWidth: .infinity)', label)
    require(sub_panel, '.layoutPriority(2)', label)

    working_box = block(subagent, 'private struct SubagentWorkingBox: View {', label)
    require(working_box, 'CappedWidthLayout(maxWidth: maxWidth)', label)
    require(working_box, '.fixedSize(horizontal: false, vertical: true)', label)
    require(working_box, '.truncationMode(.tail)', label)


def check_compact_progress_title_single_line(sources):
    label = 'compact progress title single-line tail truncation and hover tooltip'
    working_title = block(sources[PROGRESS_BAR], 'struct HydraWorkingTitle: View {', label)
    require(working_title, 'var lineLimit: Int = 2', label)
    require(working_title, 'var fillsWidth: Bool = false', label)
    require(working_title, '.lineLimit(lineLimit)', label)
    require(working_title, '.truncationMode(.tail)', label)

    head_progress = block(sources[PROGRESS_BAR], 'struct HydraHeadProgress: View {', label)
    require(head_progress, 'lineLimit: 1', label)
    require(head_progress, 'fillsWidth: true', label)
    require(head_progress, '.help(Text(verbatim: title))', label)
    require(head_progress, '.padding(.bottom, 6)', label)

    transcript = block(sources[HYDRA_PANEL], 'private struct HydraHeadTranscript: View {', label)
    require(transcript, '.help(Text(verbatim: HydraHeadProgress.title(for: head)))', label)


def check_panels_snap_parameter(sources):
    label = 'panelsSnap passed as a plain parameter to PlacedPanel/PanelPlacement'
    require_absent(sources[CHAT_VIEW], 'ColumnPanelsSnapModifier', label)
    require_absent(sources[CHAT_VIEW], '@Entry var panelsSnap', label)
    placed_wrapper = block(sources[CHAT_VIEW], '    private struct ChatPlacedPanel<Content: View>: View {', label)
    require(placed_wrapper, 'threadSwitching || (visibility.isShown && !reveal.hasSettled)', label)
    require(placed_wrapper, 'panelsSnap: panelsSnap', label)

    placed = block(sources[SUBAGENT_PANEL], 'struct PlacedPanel<Content: View>: View {', label)
    require(placed, 'var panelsSnap = false', label)
    require(placed, 'panelsSnap: panelsSnap', label)
    placement = block(sources[SUBAGENT_PANEL], 'private struct PanelPlacement: ViewModifier {', label)
    require_absent(placement, '@Environment(\\.panelsSnap)', label)
    require(placement, 'let panelsSnap: Bool', label)


def check_transcript_panel_default_height(sources):
    label = 'transcript floating panel default height clears initial brief and working card'
    layout = strip_line_comments(
        block(sources[SUBAGENT_PANEL], 'struct SubagentPanelLayout: Equatable {', label)
    )

    def read_cgfloat(name):
        match = re.search(rf'\bstatic\s+let\s+{name}\s*:\s*CGFloat\s*=\s*([0-9]+(?:\.[0-9]+)?)\b', layout)
        if not match:
            raise ValueError(f'{label}: missing numeric CGFloat constant {name!r}')
        return float(match.group(1))

    compact = read_cgfloat('compactHeight')
    floor = read_cgfloat('defaultHeightFloor')
    ceiling = read_cgfloat('defaultHeightCeiling')
    fraction = read_cgfloat('defaultHeightFraction')

    if floor < 420:
        raise ValueError(f'{label}: defaultHeightFloor ({floor:g}) must be >= 420 to keep the initial brief below the top strip')
    if floor < compact + 140:
        raise ValueError(f'{label}: defaultHeightFloor ({floor:g}) must stay well above compactHeight ({compact:g})')
    if ceiling <= floor:
        raise ValueError(f'{label}: defaultHeightCeiling ({ceiling:g}) must exceed defaultHeightFloor ({floor:g})')
    if fraction < 0.55:
        raise ValueError(f'{label}: defaultHeightFraction ({fraction:g}) must be >= 0.55')

    default_fn = block(layout, '    static func defaultHeight(forPaneHeight paneHeight: CGFloat) -> CGFloat {', label)
    require(default_fn, 'min(defaultHeightCeiling, max(defaultHeightFloor, paneHeight * defaultHeightFraction))', label)

    panel_height = block(layout, '    var panelHeight: CGFloat {', label)
    require(panel_height, 'Self.defaultHeight(forPaneHeight: pane.height)', label)


CHECKS = (
    ('working_indicator_max_width', check_working_indicator_max_width),
    ('working_indicator_toggle_unanimated', check_working_indicator_toggle_unanimated),
    ('delegation_strip_unanimated', check_delegation_strip_unanimated),
    ('subagent_panel_top_fade', check_subagent_panel_top_fade),
    ('off_default_and_spawn', check_off_default_and_spawn),
    ('off_hides_without_stopping', check_off_hides_without_stopping),
    ('hydra_unhide_respects_off', check_hydra_unhide_respects_off),
    ('single_right_column_and_multi_pop', check_single_right_column_and_multi_pop),
    ('runtime_hidden_from_off', check_runtime_hidden_from_off),
    ('panel_stream_flush_floor', check_panel_stream_flush_floor),
    ('working_title_animation_floor', check_working_title_animation_floor),
    ('activity_shimmer_animation_floor', check_activity_shimmer_animation_floor),
    ('close_folds_without_stopping', check_close_folds_without_stopping),
    ('head_stop_reports_background_tasks', check_head_stop_reports_background_tasks),
    ('helpers_working_agree', check_helpers_working_agree),
    ('helpers_working_self_test', check_helpers_working_self_test),
    ('timeline_width_releases_at_rest', check_timeline_width_releases_at_rest),
    ('pane_horizontal_containment', check_pane_horizontal_containment),
    ('unified_panel_header_overflow_guard', check_unified_panel_header_overflow_guard),
    ('compact_progress_title_single_line', check_compact_progress_title_single_line),
    ('panels_snap_parameter', check_panels_snap_parameter),
    ('transcript_panel_default_height', check_transcript_panel_default_height),
)


def main():
    sources = {}
    for name in SOURCES:
        try:
            sources[name] = (ROOT / name).read_text(encoding='utf-8')
        except OSError as error:
            print(f'FAIL: floating panel Off/#56 could not read {name}: {error}', file=sys.stderr)
            return 1

    failures = []
    for name, check in CHECKS:
        try:
            check(sources)
        except ValueError as error:
            failures.append(f'{name}: {error}')
    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print(f'OK: {len(CHECKS)} floating panel Off/#56 source guards are intact')
    return 0


if __name__ == '__main__':
    sys.exit(main())
