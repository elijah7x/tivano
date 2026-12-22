#!/usr/bin/env python3
"""Offline static checks for switching columns without rebuilding or stalling.

Enforces eight invariants across the column-switch path:
(a) `Tivano/App/Window/WindowManager.swift`: `WindowLiveResize` defines
    `init(forwardingTo parent: WindowLiveResize)`, `func setActiveColumnProxy(_ proxy: WindowLiveResize?)`,
    and `private func syncMirroredState` guarding `self.isActive != isActive` and
    `self.isPaneResizing != isPaneResizing`; `HostedEnvironment` does not mention
    `isLayoutActive` or `inactiveResize`.
(b) `Tivano/App/Views/RootView.swift`: `ColumnHostState` defines `let liveResize: WindowLiveResize`;
    `HostedChatColumn.body` does not read `state.isShown` and passes `state.liveResize` to
    `HostedEnvironment`; `ThreadColumns.Coordinator` calls `setActiveColumnProxy(` in cover,
    show, drop, and stopRendering, guards `state.paneSize != pane.bounds.size` and
    `state.initialFrame` writes on cached show, and keeps `AppModel.columnThreadIDs` and
    `prebuildCooldowns` in step across prebuild, show, make, recycle, drop and stopRendering;
    prebuild lays a column out only once the reader is idle; `DetailView` asks for a candidate's
    runtime only after both tests; routine runtime eviction spares column threads; `RootView.body`
    does not read `model.selectedThreadID` (delegated to `RootSelectionReaction`).
(c) `Tivano/App/FloatingOrb/FloatingOrbPodView.swift`: does not pass `isLayoutActive` to
    `HostedEnvironment`.
(d) `Tivano/App/AppCommands.swift`: defines `existingRuntime` via `model.existingRuntime(for:)`
    and uses `existingRuntime` (not `runtime`) inside `.disabled(...)`.
(e) `Tivano/App/Views/Composer/ComposerView.swift`: `ColumnVisibilityReaction` defers
    `controller.focus()` inside `DispatchQueue.main.async` while guarding
    `columnVisibility.isShown` and `columnVisibility.ownsKeyboard(controller)`.
(f) `Tivano/App/Runtime/ThreadRuntime.swift`: `offscreenFlushMilliseconds` is an integer >= 5000.
(g) `Tivano/App/Views/Chat/ThreadTimeline.swift`: the `.onChange(of: runtime.isRunning)` turn-end
    branch gates `warmMarkdown()` and `scheduleBottomSnap()` inside `if columnVisibility.isShown`.
(h) `Tivano/App/Views/Chat/HydraPanel.swift`: declares
    `@Environment(\\.chatColumnVisibility) private var columnVisibility`, `handleStageChange`
    guards `columnVisibility.isShown`, and `HydraPanel.body` does not read
    `columnVisibility.isShown`.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

WINDOW_MANAGER = 'Tivano/App/Window/WindowManager.swift'
ROOT_VIEW = 'Tivano/App/Views/RootView.swift'
APP_MODEL = 'Tivano/App/AppModel.swift'
WINDOW_CHROME = 'Tivano/UI/Chrome/WindowChrome.swift'
APP_MODEL_PREBUILD = 'Tivano/App/AppModel+Prebuild.swift'
CHAT_VIEW = 'Tivano/App/Views/Chat/ChatView.swift'
SUBAGENT_PANEL = 'Tivano/App/Views/Chat/SubagentPanel.swift'
CHAT_COLUMN_VISIBILITY = 'Tivano/UI/Common/ChatColumnVisibility.swift'
FLOATING_ORB_POD = 'Tivano/App/FloatingOrb/FloatingOrbPodView.swift'
APP_COMMANDS = 'Tivano/App/AppCommands.swift'
COMPOSER_VIEW = 'Tivano/App/Views/Composer/ComposerView.swift'
THREAD_RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
THREAD_TIMELINE = 'Tivano/App/Views/Chat/ThreadTimeline.swift'
HYDRA_PANEL = 'Tivano/App/Views/Chat/HydraPanel.swift'


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return `(code, masked)` of identical length to `source`.

    `code` replaces `//` and `/* ... */` comments with spaces while preserving newlines
    and string literals. `masked` also replaces string literal interiors with spaces so
    brace/paren matching never trips on literal contents.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[list[object]] = []
    in_string: str | None = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i:i + 2]
            if two == '//':
                while i < n and source[i] != '\n':
                    code_chars.append(' ')
                    mask_chars.append(' ')
                    i += 1
                continue
            if two == '/*':
                depth = 1
                code_chars.extend((' ', ' '))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n and depth > 0:
                    pair = source[i:i + 2]
                    if pair == '/*':
                        depth += 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    elif pair == '*/':
                        depth -= 1
                        code_chars.extend((' ', ' '))
                        mask_chars.extend((' ', ' '))
                        i += 2
                    else:
                        ch = '\n' if source[i] == '\n' else ' '
                        code_chars.append(ch)
                        mask_chars.append(ch)
                        i += 1
                continue
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = 'multi'
                continue
            if source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = 'single'
                continue
            ch = source[i]
            if interp_stack:
                if ch == '(':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ')':
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if interp_stack[-1][1] == 0:
                        in_string = str(interp_stack.pop()[0])
                        code_chars.append(')')
                        mask_chars.append(' ')
                        i += 1
                        continue
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == 'multi' and source[i:i + 3] == '"""':
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                in_string = None
                continue
            if in_string == 'single' and source[i] == '"':
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                in_string = None
                continue
            if source[i] == '\\' and i + 1 < n:
                nxt = source[i + 1]
                if nxt == '(':
                    code_chars.extend(('\\', '('))
                    mask_chars.extend((' ', ' '))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                code_chars.extend(('\\', nxt))
                mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
                i += 2
                continue
            ch = source[i]
            if in_string == 'single' and ch == '\n':
                in_string = None
                code_chars.append(ch)
                mask_chars.append(ch)
            else:
                code_chars.append(ch)
                mask_chars.append('\n' if ch == '\n' else ' ')
            i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_ch:
        raise ValueError(f'expected {open_ch!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_ch}{close_ch} in {label}')


def find_block(code: str, masked: str, pattern: str, label: str) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if len(matches) != 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    start = matches[0].start()
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return start, close_idx, code[start:close_idx + 1], masked[start:close_idx + 1]


def locate_block(
    code: str,
    masked: str,
    pattern: str,
    label: str,
    rel: str,
    failures: list[str],
) -> tuple[int, int, str, str] | None:
    try:
        return find_block(code, masked, pattern, label)
    except ValueError as exc:
        failures.append(f'{rel}: {exc}')
        return None


def slice_block(code: str, masked: str, open_index: int, label: str) -> tuple[str, str]:
    close_index = find_matching_delim(masked, open_index, '{', '}', label)
    return code[open_index:close_index + 1], masked[open_index:close_index + 1]


def condition_guards_column_visibility(condition: str) -> bool:
    return bool(
        re.search(r'\bcolumnVisibility\s*\.\s*isShown\b', condition)
        and re.search(r'\bcolumnVisibility\s*\.\s*ownsKeyboard\s*\(\s*controller\s*\)', condition)
    )


def focus_is_guarded(masked: str, focus_start: int) -> bool:
    for match in re.finditer(r'\b(if|guard)\b', masked):
        if match.start() >= focus_start:
            break
        keyword = match.group(1)
        if keyword == 'guard':
            else_match = re.search(r'\belse\s*\{', masked[match.end():])
            if else_match is None:
                continue
            condition_end = match.end() + else_match.start()
            open_brace = match.end() + else_match.end() - 1
        else:
            open_brace = masked.find('{', match.end())
            if open_brace == -1:
                continue
            condition_end = open_brace
        condition = masked[match.end():condition_end]
        if not condition_guards_column_visibility(condition):
            continue
        try:
            close_brace = find_matching_delim(masked, open_brace, '{', '}', 'guarded controller.focus()')
        except ValueError:
            continue
        if keyword == 'if':
            if open_brace < focus_start < close_brace:
                return True
        elif focus_start > close_brace:
            return True
    return False


def check_window_manager(failures: list[str]) -> None:
    loaded = read_swift(WINDOW_MANAGER, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    resize = locate_block(
        code,
        masked,
        r'\bfinal\s+class\s+WindowLiveResize\b[^{]*\{',
        'final class WindowLiveResize',
        WINDOW_MANAGER,
        failures,
    )
    if resize is not None:
        _, _, resize_code, resize_masked = resize
        if not re.search(r'\binit\s*\(\s*forwardingTo\s+parent\s*:\s*WindowLiveResize\s*\)', resize_masked):
            failures.append(
                f'{WINDOW_MANAGER}: WindowLiveResize must define '
                '`init(forwardingTo parent: WindowLiveResize)`'
            )
        if not re.search(
            r'\bfunc\s+setActiveColumnProxy\s*\(\s*_\s+proxy\s*:\s*WindowLiveResize\s*\?\s*\)',
            resize_masked,
        ):
            failures.append(
                f'{WINDOW_MANAGER}: WindowLiveResize must define '
                '`func setActiveColumnProxy(_ proxy: WindowLiveResize?)`'
            )
        sync = locate_block(
            resize_code,
            resize_masked,
            r'\bprivate\s+func\s+syncMirroredState\s*\([^{]*\{',
            'WindowLiveResize.syncMirroredState',
            WINDOW_MANAGER,
            failures,
        )
        if sync is not None:
            _, _, sync_code, sync_masked = sync
            for label, condition, write in (
                (
                    'isActive',
                    r'\bif\s+self\s*\.\s*isActive\s*!=\s*isActive\s*\{',
                    r'\bself\s*\.\s*isActive\s*=\s*isActive\b',
                ),
                (
                    'isPaneResizing',
                    r'\bif\s+self\s*\.\s*isPaneResizing\s*!=\s*isPaneResizing\s*\{',
                    r'\bself\s*\.\s*isPaneResizing\s*=\s*isPaneResizing\b',
                ),
            ):
                if not re.search(condition, sync_masked) or not re.search(write, sync_masked):
                    failures.append(
                        f'{WINDOW_MANAGER}: WindowLiveResize.syncMirroredState must guard and mirror '
                        f'`self.{label}`'
                    )

    hosted = locate_block(
        code,
        masked,
        r'\bstruct\s+HostedEnvironment\s*:\s*ViewModifier\s*\{',
        'struct HostedEnvironment',
        WINDOW_MANAGER,
        failures,
    )
    if hosted is not None:
        _, _, env_code, env_masked = hosted
        for forbidden in ('isLayoutActive', 'inactiveResize'):
            if re.search(rf'\b{forbidden}\b', env_masked):
                failures.append(f'{WINDOW_MANAGER}: HostedEnvironment must not mention `{forbidden}`')


def check_root_view(failures: list[str]) -> None:
    loaded = read_swift(ROOT_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    host_state = locate_block(
        code,
        masked,
        r'\bfinal\s+class\s+ColumnHostState\b[^{]*\{',
        'final class ColumnHostState',
        ROOT_VIEW,
        failures,
    )
    if host_state is not None:
        _, _, host_code, host_masked = host_state
        if not re.search(r'\blet\s+liveResize\s*:\s*WindowLiveResize\b', host_masked):
            failures.append(
                f'{ROOT_VIEW}: ColumnHostState must define `let liveResize: WindowLiveResize`'
            )
        if not re.search(r'\blet\s+initialFrameState\s*:\s*ChatColumnInitialFrame\b', host_masked):
            failures.append(
                f'{ROOT_VIEW}: ColumnHostState must define `let initialFrameState: ChatColumnInitialFrame`'
            )

    hosted_column = locate_block(
        code,
        masked,
        r'\bstruct\s+HostedChatColumn\s*:\s*View\s*\{',
        'struct HostedChatColumn',
        ROOT_VIEW,
        failures,
    )
    if hosted_column is not None:
        _, _, column_code, column_masked = hosted_column
        body = locate_block(
            column_code,
            column_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'HostedChatColumn.body',
            ROOT_VIEW,
            failures,
        )
        if body is not None:
            _, _, body_code, body_masked = body
            if re.search(r'\bstate\s*\.\s*isShown\b', body_masked):
                failures.append(f'{ROOT_VIEW}: HostedChatColumn.body must not read `state.isShown`')
            if re.search(r'\bstate\s*\.\s*initialFrame\b', body_masked):
                failures.append(
                    f'{ROOT_VIEW}: HostedChatColumn.body must not read `state.initialFrame` '
                    '(pass constant `state.initialFrameState` instead)'
                )
            if not re.search(
                r'\.environment\s*\(\s*\\\.\s*chatColumnInitialFrame\s*,\s*(?:state\s*\.\s*)?initialFrameState\s*\)',
                body_masked,
            ):
                failures.append(
                    f'{ROOT_VIEW}: HostedChatColumn.body must pass constant `initialFrameState` to '
                    '`.environment(\\.chatColumnInitialFrame, ...)`'
                )
            if not re.search(
                r'\bHostedEnvironment\s*\(\s*model\s*:\s*model\s*,\s*liveResize\s*:\s*state\s*\.\s*liveResize\s*\)',
                body_masked,
            ):
                failures.append(
                    f'{ROOT_VIEW}: HostedChatColumn.body must pass `state.liveResize` to HostedEnvironment'
                )

    thread_columns = locate_block(
        code,
        masked,
        r'\bstruct\s+ThreadColumns\s*:\s*NSViewRepresentable\s*\{',
        'struct ThreadColumns',
        ROOT_VIEW,
        failures,
    )
    if thread_columns is not None:
        _, _, tc_code, tc_masked = thread_columns
        update_ns = locate_block(
            tc_code,
            tc_masked,
            r'\bfunc\s+updateNSView\s*\([^{]*\{',
            'ThreadColumns.updateNSView',
            ROOT_VIEW,
            failures,
        )
        if update_ns is not None:
            _, _, upd_code, upd_masked = update_ns
            if not re.search(r'\bcolumns\s*\.\s*noteColorScheme\s*\(\s*effectiveColorScheme\s*\)', upd_masked):
                failures.append(
                    f'{ROOT_VIEW}: ThreadColumns.updateNSView must call `columns.noteColorScheme(effectiveColorScheme)`'
                )
            drop_calls = list(re.finditer(r'\bcolumns\s*\.\s*dropHidden\s*\(\s*where\s*:\s*\{', upd_masked))
            if len(drop_calls) < 2:
                failures.append(
                    f'{ROOT_VIEW}: ThreadColumns.updateNSView must call `columns.dropHidden(where:)` '
                    f'both before and after show (found {len(drop_calls)})'
                )
            else:
                for idx, match in enumerate(drop_calls):
                    try:
                        _, drop_masked = slice_block(upd_code, upd_masked, match.end() - 1, f'dropHidden #{idx + 1}')
                    except ValueError as exc:
                        failures.append(f'{ROOT_VIEW}: {exc}')
                        continue
                    if not re.search(r'\bisArchived\b', drop_masked):
                        failures.append(
                            f'{ROOT_VIEW}: ThreadColumns.updateNSView dropHidden #{idx + 1} must test `isArchived`'
                        )

    coordinator = locate_block(
        code,
        masked,
        r'\bfinal\s+class\s+Coordinator\b[^{]*\{',
        'ThreadColumns.Coordinator',
        ROOT_VIEW,
        failures,
    )
    if coordinator is not None:
        _, _, coord_code, coord_masked = coordinator
        function_specs = (
            ('stopRendering', r'\bfunc\s+stopRendering\s*\([^{]*\{'),
            ('cover', r'\bfunc\s+cover\s*\([^{]*\{'),
            ('show', r'\bfunc\s+show\s*\([^{]*\{'),
            ('themeDidChange', r'\bfunc\s+themeDidChange\s*\([^{]*\{'),
            ('noteColorScheme', r'\bfunc\s+noteColorScheme\s*\([^{]*\{'),
            ('appearanceDidChange', r'\bfunc\s+appearanceDidChange\s*\([^{]*\{'),
            ('prebuild', r'\bfunc\s+prebuild\s*\([^{]*\{'),
            ('make', r'\bfunc\s+make\s*\([^{]*\{'),
            ('recycle', r'\bfunc\s+recycle\s*\([^{]*\{'),
            ('drop', r'\bfunc\s+drop\s*\([^{]*\{'),
        )
        functions: dict[str, tuple[str, str]] = {}
        for name, pattern in function_specs:
            located = locate_block(
                coord_code,
                coord_masked,
                pattern,
                f'ThreadColumns.Coordinator.{name}',
                ROOT_VIEW,
                failures,
            )
            if located is not None:
                functions[name] = (located[2], located[3])

        for name in ('cover', 'show', 'drop', 'stopRendering'):
            if name not in functions:
                continue
            _, fn_masked = functions[name]
            if not re.search(r'\bsetActiveColumnProxy\s*\(', fn_masked):
                failures.append(
                    f'{ROOT_VIEW}: ThreadColumns.Coordinator.{name} must call `setActiveColumnProxy(...)`'
                )

        expectations = {
            'prebuild': (
                ('prunePrebuildCooldowns()', r'\bprunePrebuildCooldowns\s*\('),
                ('isPrebuildCoolingDown(id)', r'\bisPrebuildCoolingDown\s*\('),
                ('while isReaderBusy … layoutSubtreeIfNeeded',
                 r'(?s)\bwhile\s+Self\s*\.\s*isReaderBusy\b.*\blayoutSubtreeIfNeeded\s*\('),
            ),
            'show': (
                ('prebuildCooldowns[id] = nil', r'\bprebuildCooldowns\s*\[\s*id\s*\]\s*=\s*nil\b'),
            ),
            'make': (
                ('columnThreadIDs.insert', r'\bcolumnThreadIDs\s*\.\s*insert\s*\('),
            ),
            'recycle': (
                ('noteColumnRemoved(victimID)', r'\bnoteColumnRemoved\s*\(\s*victimID\s*\)'),
                ('columnThreadIDs.insert', r'\bcolumnThreadIDs\s*\.\s*insert\s*\('),
            ),
            'drop': (
                ('noteColumnRemoved(id)', r'\bnoteColumnRemoved\s*\(\s*id\s*\)'),
            ),
            'stopRendering': (
                ('columnThreadIDs.subtract', r'\bcolumnThreadIDs\s*\.\s*subtract\s*\('),
                ('appearanceObservation?.invalidate()', r'\bappearanceObservation\?\.\s*invalidate\s*\('),
            ),
            'themeDidChange': (
                ('ThemeManager.style != lastThemeStyle', r'\bThemeManager\s*\.\s*style\s*!=\s*lastThemeStyle\b'),
                ('ThemeManager.current != lastTheme', r'\bThemeManager\s*\.\s*current\s*!=\s*lastTheme\b'),
                ('detachHiddenColumns()', r'\bdetachHiddenColumns\s*\(\s*\)'),
            ),
            'noteColorScheme': (
                ('detachHiddenColumns()', r'\bdetachHiddenColumns\s*\(\s*\)'),
            ),
            'appearanceDidChange': (
                ('detachHiddenColumns()', r'\bdetachHiddenColumns\s*\(\s*\)'),
            ),
        }
        if not re.search(r'\.observe\s*\(\s*\\\.\s*effectiveAppearance\b', coord_masked):
            failures.append(
                f'{ROOT_VIEW}: ThreadColumns.Coordinator must observe `NSApp.effectiveAppearance` '
                'to detach hidden columns on system appearance changes'
            )
        if not re.search(r'\bNSColor\s*\.\s*systemColorsDidChangeNotification\b', coord_masked):
            failures.append(
                f'{ROOT_VIEW}: ThreadColumns.Coordinator must observe `NSColor.systemColorsDidChangeNotification` '
                'to detach hidden columns on system accent changes'
            )
        for name, checks in expectations.items():
            if name not in functions:
                continue
            _, fn_masked = functions[name]
            for label, pattern in checks:
                if not re.search(pattern, fn_masked):
                    failures.append(
                        f'{ROOT_VIEW}: ThreadColumns.Coordinator.{name} must maintain `{label}`'
                    )

        if 'show' in functions:
            show_code, show_masked = functions['show']
            cached_match = re.search(
                r'\bif\s+let\s+kept\s*=\s*columns\s*\[\s*id\s*\]\s*\{',
                show_masked,
            )
            if cached_match is None:
                failures.append(
                    f'{ROOT_VIEW}: ThreadColumns.Coordinator.show must keep the cached '
                    '`if let kept = columns[id]` branch'
                )
            else:
                try:
                    _, cached_masked = slice_block(
                        show_code, show_masked, cached_match.end() - 1, 'cached show branch'
                    )
                except ValueError as exc:
                    failures.append(f'{ROOT_VIEW}: {exc}')
                else:
                    if not re.search(
                        r'\bif\s+state\s*\.\s*paneSize\s*!=\s*pane\s*\.\s*bounds\s*\.\s*size\s*\{'
                        r'\s*state\s*\.\s*paneSize\s*=\s*pane\s*\.\s*bounds\s*\.\s*size\s*\}',
                        cached_masked,
                    ):
                        failures.append(
                            f'{ROOT_VIEW}: cached show must guard `state.paneSize != pane.bounds.size` '
                            'before writing paneSize'
                        )
                    if not re.search(
                        r'\bif\s+state\s*\.\s*initialFrame\s*\{\s*state\s*\.\s*initialFrame\s*=\s*false\s*\}',
                        cached_masked,
                    ):
                        failures.append(
                            f'{ROOT_VIEW}: cached show must guard `state.initialFrame` before writing it'
                        )
                    if not re.search(
                        r'\blet\s+reattached\s*=\s*reattachIfNeeded\s*\(\s*id\s*,\s*in\s*:\s*pane\s*\)',
                        cached_masked,
                    ) or not re.search(
                        r'\blet\s+frameChanged\s*=\s*kept\s*\.\s*frame\s*!=\s*pane\s*\.\s*bounds\b',
                        cached_masked,
                    ):
                        failures.append(
                            f'{ROOT_VIEW}: cached show must track `reattached` and `frameChanged` '
                            'before updating frame and needsLayout'
                        )
                    if not re.search(
                        r'\bif\s+frameChanged\s*\|\|\s*reattached\s*\{\s*kept\s*\.\s*frame\s*=\s*pane\s*\.\s*bounds\s*\}',
                        cached_masked,
                    ):
                        failures.append(
                            f'{ROOT_VIEW}: cached show must set `kept.frame = pane.bounds` only when '
                            '`frameChanged || reattached`'
                        )
                    if not re.search(
                        r'\bif\s+frameChanged\s*\|\|\s*reattached\s*\{\s*kept\s*\.\s*needsLayout\s*=\s*true\s*\}',
                        cached_masked,
                    ):
                        failures.append(
                            f'{ROOT_VIEW}: cached show must set `kept.needsLayout = true` only when '
                            '`frameChanged || reattached`'
                        )

    root_block = locate_block(
        code,
        masked,
        r'\bstruct\s+RootView\s*:\s*View\s*\{',
        'struct RootView',
        ROOT_VIEW,
        failures,
    )
    if root_block is not None:
        _, _, root_code, root_masked = root_block
        body = locate_block(
            root_code,
            root_masked,
            r'\bvar\s+body\s*:\s*some\s+View\s*\{',
            'RootView.body',
            ROOT_VIEW,
            failures,
        )
        if body is not None:
            _, _, body_code, body_masked = body
            if re.search(r'\bmodel\s*\.\s*selectedThreadID\b', body_masked):
                failures.append(
                    f'{ROOT_VIEW}: RootView.body must not read `model.selectedThreadID` '
                    '(delegate to RootSelectionReaction)'
                )

    reaction = locate_block(
        code,
        masked,
        r'\bstruct\s+RootSelectionReaction\s*:\s*View\s*\{',
        'struct RootSelectionReaction',
        ROOT_VIEW,
        failures,
    )
    if reaction is not None:
        _, _, reaction_code, reaction_masked = reaction
        if not re.search(
            r'\.onChange\s*\(\s*of\s*:\s*model\s*\.\s*selectedThreadID\s*\)',
            reaction_masked,
        ):
            failures.append(
                f'{ROOT_VIEW}: RootSelectionReaction must observe `model.selectedThreadID`'
            )


def check_prebuild_churn(failures: list[str]) -> None:
    """A runtime made for, or taken from, a column that is only built again is pure churn."""
    root = read_swift(ROOT_VIEW, failures)
    if root is not None:
        _, code, masked = root
        detail = locate_block(code, masked, r'\bstruct\s+DetailView\b[^{]*\{', 'struct DetailView', ROOT_VIEW, failures)
        if detail is not None:
            asked = re.search(r'\bmodel\s*\.\s*runtime\s*\(\s*for\s*:\s*id\s*\)', detail[3])
            for name in ('columnThreadIDs', 'isPrebuildCoolingDown'):
                test = re.search(rf'\b{name}\b', detail[3])
                if asked is None or test is None or test.start() > asked.start():
                    failures.append(f'{ROOT_VIEW}: DetailView must test `{name}` before `model.runtime(for: id)`')
            if 'prebuildCandidates(around: threadID)' not in detail[3]:
                failures.append(f'{ROOT_VIEW}: DetailView must prebuild `model.prebuildCandidates(around:)`')
            if not re.search(r'prebuilt\.count\s*>=\s*ThreadColumns\.prebuiltLimit', detail[3]):
                failures.append(f'{ROOT_VIEW}: DetailView must keep `prebuilt` short of the column slots')
        kept = re.search(r'\bkeptLimit\s*=\s*(\d+)', code)
        listed = re.search(r'\bprebuiltLimit\s*=\s*(\d+)', code)
        if kept is None or listed is None or int(listed[1]) >= int(kept[1]):
            failures.append(f'{ROOT_VIEW}: `prebuiltLimit` must be below `keptLimit`, or a build evicts itself')
    prebuild = read_swift(APP_MODEL_PREBUILD, failures)
    if prebuild is not None and not all(
        name in prebuild[1] for name in ('neighbors(of: id)', 'archiveSuccessor(of: id)', '$0.hasUnread')
    ):
        failures.append(f'{APP_MODEL_PREBUILD}: candidates must cover the neighbours, the archive successor and unread chats')
    app = read_swift(APP_MODEL, failures)
    if app is not None:
        _, code, masked = app
        release = locate_block(
            code, masked, r'\bfunc\s+releaseExcessIdleRuntimes\s*\([^{]*\{',
            'AppModel.releaseExcessIdleRuntimes', APP_MODEL, failures,
        )
        if release is not None and (
            not re.search(r'\bsparesColumns\s*=\s*limit\s*>=\s*Self\.defaultRuntimeCapacityLimit', release[3])
            or not re.search(r'\bif\s+sparesColumns\s*,\s*columnThreadIDs\.contains\s*\(\s*id\s*\)\s*\{\s*continue', release[3])
        ):
            failures.append(f'{APP_MODEL}: routine runtime eviction must spare column threads, memory pressure must not')


def check_sidebar_glide(failures: list[str]) -> None:
    """The column's final width is laid out before anything the slide animates on changes: laid out
    in the same update, the conversation and the header controls were animated from the old width."""
    chrome = read_swift(WINDOW_CHROME, failures)
    if chrome is not None:
        _, code, masked = chrome
        toggle = locate_block(code, masked, r'\bfunc\s+toggle\s*\(\s*\)\s*\{', 'SidebarLayout.toggle', WINDOW_CHROME, failures)
        if toggle is not None:
            order = [toggle[3].find(name) for name in ('onSlideStart?(', 'width = restingWidth', 'beginSlide(', 'withAnimation(')]
            if -1 in order or order != sorted(order):
                failures.append(f'{WINDOW_CHROME}: toggle() must call onSlideStart before it changes any slide state')
    root = read_swift(ROOT_VIEW, failures)
    if root is None:
        return
    _, code, masked = root
    begin = locate_block(code, masked, r'\bfunc\s+beginGlide\s*\([^{]*\{', 'beginGlide', ROOT_VIEW, failures)
    if begin is not None:
        order = [begin[3].find(name) for name in ('requiredPaneWidth', 'glide.hold(at: distance)', 'layoutSubtreeIfNeeded()', 'glide.glide(')]
        if -1 in order or order != sorted(order):
            failures.append(f'{ROOT_VIEW}: beginGlide must hold, lay out, then glide')
    for name, pattern in (('show', r'\bfunc\s+show\s*\([^{]*\{'), ('cover', r'\bfunc\s+cover\s*\([^{]*\{')):
        found = locate_block(code, masked, pattern, name, ROOT_VIEW, failures)
        if found is not None and 'endGlide(in: pane)' not in found[3]:
            failures.append(f'{ROOT_VIEW}: {name}() must end a glide before it moves columns')


def check_floating_orb_pod(failures: list[str]) -> None:
    loaded = read_swift(FLOATING_ORB_POD, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    if not re.search(r'\bHostedEnvironment\s*\(', masked):
        failures.append(f'{FLOATING_ORB_POD}: `HostedEnvironment(...)` marker not found')
    if re.search(r'\bisLayoutActive\b', masked):
        failures.append(f'{FLOATING_ORB_POD}: must not pass `isLayoutActive` to HostedEnvironment')


def check_app_commands(failures: list[str]) -> None:
    loaded = read_swift(APP_COMMANDS, failures)
    if loaded is None:
        return
    raw, code, masked = loaded

    existing = re.search(r'\bvar\s+existingRuntime\s*:\s*ThreadRuntime\s*\?\s*\{', masked)
    if existing is None:
        failures.append(f'{APP_COMMANDS}: `existingRuntime` declaration not found')
    else:
        try:
            close = find_matching_delim(
                masked, existing.end() - 1, '{', '}', 'AppCommands.existingRuntime'
            )
        except ValueError as exc:
            failures.append(f'{APP_COMMANDS}: {exc}')
        else:
            body = masked[existing.end():close]
            if not re.search(r'\bmodel\s*\.\s*existingRuntime\s*\(\s*for\s*:', body):
                failures.append(
                    f'{APP_COMMANDS}: existingRuntime must be defined via `model.existingRuntime(for:)`'
                )

    disabled_calls = list(re.finditer(r'\.disabled\s*\(', masked))
    if not disabled_calls:
        failures.append(f'{APP_COMMANDS}: expected at least 1 `.disabled(...)` call')
        return
    used_existing = False
    for match in disabled_calls:
        try:
            close = find_matching_delim(
                masked, match.end() - 1, '(', ')', '.disabled(...)'
            )
        except ValueError as exc:
            failures.append(f'{APP_COMMANDS}: {exc}')
            continue
        arguments = masked[match.start():close + 1]
        line = raw[:match.start()].count('\n') + 1
        if re.search(r'(?<![A-Za-z0-9_])runtime\b', arguments):
            failures.append(
                f'{APP_COMMANDS}:{line}: `.disabled(...)` must use existingRuntime, not runtime'
            )
        if re.search(r'(?<![A-Za-z0-9_])existingRuntime\b', arguments):
            used_existing = True
    if not used_existing:
        failures.append(f'{APP_COMMANDS}: expected at least one `.disabled(...)` guarded by existingRuntime')


def check_composer_view(failures: list[str]) -> None:
    loaded = read_swift(COMPOSER_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    reaction_calls = list(re.finditer(r'\bColumnVisibilityReaction\s*\(', masked))
    if len(reaction_calls) != 1:
        failures.append(
            f'{COMPOSER_VIEW}: expected 1 ColumnVisibilityReaction(...) call site, '
            f'found {len(reaction_calls)}'
        )
        return
    match = reaction_calls[0]
    try:
        close_paren = find_matching_delim(
            masked, match.end() - 1, '(', ')', 'ColumnVisibilityReaction(...)'
        )
    except ValueError as exc:
        failures.append(f'{COMPOSER_VIEW}: {exc}')
        return
    pos = close_paren + 1
    while pos < len(masked) and masked[pos].isspace():
        pos += 1
    if pos >= len(masked) or masked[pos] != '{':
        failures.append(
            f'{COMPOSER_VIEW}: ColumnVisibilityReaction(...) call must have a trailing closure'
        )
        return
    try:
        _, closure_masked = slice_block(code, masked, pos, 'ColumnVisibilityReaction closure')
    except ValueError as exc:
        failures.append(f'{COMPOSER_VIEW}: {exc}')
        return

    focus_calls = list(re.finditer(r'\bcontroller\s*\.\s*focus\s*\(\s*\)', closure_masked))
    if not focus_calls:
        failures.append(
            f'{COMPOSER_VIEW}: ColumnVisibilityReaction must call `controller.focus()` '
            'inside DispatchQueue.main.async'
        )
        return

    async_matches = list(re.finditer(r'\bDispatchQueue\s*\.\s*main\s*\.\s*async\s*\{', closure_masked))
    if not async_matches:
        failures.append(
            f'{COMPOSER_VIEW}: ColumnVisibilityReaction must defer `controller.focus()` '
            'inside DispatchQueue.main.async'
        )
        return
    async_spans: list[tuple[int, int]] = []
    for async_match in async_matches:
        open_brace = async_match.end() - 1
        try:
            close_brace = find_matching_delim(
                closure_masked, open_brace, '{', '}', 'DispatchQueue.main.async'
            )
        except ValueError as exc:
            failures.append(f'{COMPOSER_VIEW}: {exc}')
            continue
        async_spans.append((open_brace, close_brace))

    for focus in focus_calls:
        if not any(open_brace <= focus.start() <= close_brace for open_brace, close_brace in async_spans):
            failures.append(
                f'{COMPOSER_VIEW}: `controller.focus()` must be deferred inside DispatchQueue.main.async'
            )


    for open_brace, close_brace in async_spans:
        async_masked = closure_masked[open_brace:close_brace + 1]
        for focus in re.finditer(r'\bcontroller\s*\.\s*focus\s*\(\s*\)', async_masked):
            if not focus_is_guarded(async_masked, focus.start()):
                failures.append(
                    f'{COMPOSER_VIEW}: deferred `controller.focus()` must guard '
                    '`columnVisibility.isShown` and `columnVisibility.ownsKeyboard(controller)`'
                )


def check_thread_runtime(failures: list[str]) -> None:
    loaded = read_swift(THREAD_RUNTIME, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    matches = list(re.finditer(
        r'\boffscreenFlushMilliseconds\b\s*(?::\s*([A-Za-z_][A-Za-z0-9_]*))?\s*=(?!=)\s*'
        r'([0-9][0-9_]*)(?![0-9A-Za-z_.])',
        masked,
    ))
    if len(matches) != 1:
        failures.append(
            f'{THREAD_RUNTIME}: expected 1 integer `offscreenFlushMilliseconds` assignment, '
            f'found {len(matches)}'
        )
        return
    type_name = matches[0].group(1)
    value = int(matches[0].group(2).replace('_', ''))
    if type_name is not None and type_name != 'Int':
        failures.append(
            f'{THREAD_RUNTIME}: `offscreenFlushMilliseconds` must be an Int (got `{type_name}`)'
        )
    if value < 5000:
        failures.append(
            f'{THREAD_RUNTIME}: `offscreenFlushMilliseconds` must be >= 5000 (got {value})'
        )

    threshold_matches = list(re.finditer(
        r'\bdeferredRevealFlushThresholdBytes\b\s*=\s*([0-9][0-9_]*)',
        masked,
    ))
    if len(threshold_matches) != 1 or int(threshold_matches[0].group(1).replace('_', '')) != 2048:
        failures.append(
            f'{THREAD_RUNTIME}: `deferredRevealFlushThresholdBytes` must be 2048'
        )
    note_timeline = locate_block(
        code,
        masked,
        r'\bfunc\s+noteTimeline\s*\(\s*shown\s*:\s*Bool\s*\)\s*\{',
        'ThreadRuntime.noteTimeline(shown:)',
        THREAD_RUNTIME,
        failures,
    )
    if note_timeline is not None:
        _, _, nt_code, nt_masked = note_timeline
        for label, pattern in (
            ('pendingBytes threshold guard', r'\bpendingBytes\s*>\s*Self\s*\.\s*deferredRevealFlushThresholdBytes\b'),
            ('deferred DispatchQueue.main.async flush', r'\bDispatchQueue\s*\.\s*main\s*\.\s*async\s*\{'),
            ('deferredRevealFlushPending check on hide', r'\bif\s+deferredRevealFlushPending\s*\{\s*flushDeltas\s*\(\s*\)\s*\}'),
        ):
            if not re.search(pattern, nt_masked):
                failures.append(f'{THREAD_RUNTIME}: noteTimeline(shown:) must implement `{label}`')
    flush_deltas = locate_block(
        code,
        masked,
        r'\bprivate\s+func\s+flushDeltas\s*\([^{]*\{',
        'ThreadRuntime.flushDeltas',
        THREAD_RUNTIME,
        failures,
    )
    if flush_deltas is not None and not re.search(r'\bdeferredRevealFlushPending\s*=\s*false\b', flush_deltas[3]):
        failures.append(f'{THREAD_RUNTIME}: flushDeltas must clear `deferredRevealFlushPending = false`')

    if not re.search(r'\bturnDiffsCostLimit\s*=\s*8\s*\*\s*1024\s*\*\s*1024\b', masked):
        failures.append(f'{THREAD_RUNTIME}: `turnDiffsCostLimit` must be `8 * 1024 * 1024`')
    if not re.search(r'\bturnDiffs\s*=\s*RecentCache<[^(\n]+>\s*\(\s*limit\s*:\s*64\s*,\s*costLimit\s*:\s*ThreadRuntime\s*\.\s*turnDiffsCostLimit\s*\)', masked):
        failures.append(f'{THREAD_RUNTIME}: `turnDiffs` must be bounded with `costLimit: ThreadRuntime.turnDiffsCostLimit`')
    if not re.search(r'\bforName\s*:\s*\.memoryPressure\b', masked) or not re.search(r'\bdeinit\b[^{]*\{[^}]*\bmemoryPressureObserver\b', masked):
        failures.append(f'{THREAD_RUNTIME}: must observe `.memoryPressure` to clear `turnDiffs` and remove observer in `deinit`')
    if not re.search(r'\bturnDiffs\s*\.\s*insert\s*\(\s*task\s*,\s*for\s*:\s*turn\s*,\s*cost\s*:\s*Self\s*\.\s*diffCost\s*\(\s*files\s*\)\s*\)', masked):
        failures.append(f'{THREAD_RUNTIME}: `parsedDiff` must record actual `diffCost(files)` in `turnDiffs`')


def check_chat_view_and_visibility(failures: list[str]) -> None:
    vis = read_swift(CHAT_COLUMN_VISIBILITY, failures)
    if vis is not None:
        _, _, vis_masked = vis
        for label, pattern in (
            ('final class ChatColumnInitialFrame', r'\bfinal\s+class\s+ChatColumnInitialFrame\b'),
            ('static let settled', r'\bstatic\s+let\s+settled\s*=\s*ChatColumnInitialFrame\s*\(\s*isActive\s*:\s*false\s*\)'),
            ('@Entry var chatColumnInitialFrame', r'@Entry\s+var\s+chatColumnInitialFrame\s*:\s*ChatColumnInitialFrame\s*=\s*\.settled\b'),
        ):
            if not re.search(pattern, vis_masked):
                failures.append(f'{CHAT_COLUMN_VISIBILITY}: missing `{label}`')

    chat = read_swift(CHAT_VIEW, failures)
    if chat is not None:
        _, chat_code, chat_masked = chat
        for forbidden in ('ColumnPanelsSnapModifier', r'@Entry\s+var\s+panelsSnap'):
            if re.search(forbidden, chat_masked):
                failures.append(f'{CHAT_VIEW}: must not keep `{forbidden}`')
        if not re.search(r'\bif\s+\w+\s*!=\s*effectivePaneSize\s*\{\s*paneSize\s*=', chat_masked):
            failures.append(f'{CHAT_VIEW}: paneSize geometry callback must write only when `!= effectivePaneSize`')
        if not re.search(r'\bif\s+\w+\s*!=\s*effectiveColumnHeight\s*\{\s*columnHeight\s*=', chat_masked):
            failures.append(f'{CHAT_VIEW}: columnHeight geometry callback must write only when `!= effectiveColumnHeight`')

        placed = locate_block(
            chat_code,
            chat_masked,
            r'\bstruct\s+ChatPlacedPanel\b[^{]*\{',
            'ChatView.ChatPlacedPanel',
            CHAT_VIEW,
            failures,
        )
        if placed is not None:
            if not re.search(
                r'\bthreadSwitching\s*\|\|\s*\(\s*visibility\s*\.\s*isShown\s*&&\s*!\s*reveal\s*\.\s*hasSettled\s*\)',
                placed[3],
            ) or not re.search(r'\bpanelsSnap\s*:\s*panelsSnap\b', placed[3]):
                failures.append(
                    f'{CHAT_VIEW}: ChatPlacedPanel must compute `panelsSnap` and pass it to `PlacedPanel`'
                )

        layout_mod = locate_block(
            chat_code,
            chat_masked,
            r'\bstruct\s+ReserveSlideLayout\s*:\s*ViewModifier\s*\{',
            'ReserveSlideLayout',
            CHAT_VIEW,
            failures,
        )
        if layout_mod is not None:
            _, _, lm_code, lm_masked = layout_mod
            for needle in (r'\.environment\s*\(\s*\\\.\s*reserveSlideLeading\b', r'\.environment\s*\(\s*\\\.\s*reserveSlideOffset\b', r'\.padding\s*\('):
                if not re.search(needle, lm_masked):
                    failures.append(f'{CHAT_VIEW}: ReserveSlideLayout must own `{needle}`')
            for forbidden in ('sidebar', 'panelResize', 'visibility', 'reveal', 'isTerminalResizing'):
                if re.search(rf'\b{forbidden}\b', lm_masked):
                    failures.append(f'{CHAT_VIEW}: ReserveSlideLayout must not read `{forbidden}`')

        reserve_mod = locate_block(
            chat_code,
            chat_masked,
            r'\bstruct\s+ReserveSlide\s*:\s*ViewModifier\s*\{',
            'ReserveSlide',
            CHAT_VIEW,
            failures,
        )
        if reserve_mod is not None:
            for forbidden in ('sidebar', 'panelResize.isActive', 'visibility.isShown', 'reveal.hasSettled', 'isTerminalResizing'):
                if forbidden in reserve_mod[3]:
                    failures.append(f'{CHAT_VIEW}: ReserveSlide.body must not directly read `{forbidden}`')

    sub = read_swift(SUBAGENT_PANEL, failures)
    if sub is not None:
        _, _, sub_masked = sub
        if re.search(r'@Environment\s*\(\s*\\\.\s*panelsSnap\s*\)', sub_masked):
            failures.append(f'{SUBAGENT_PANEL}: PanelPlacement must not read `@Environment(\\.panelsSnap)`')
        if not re.search(r'\bvar\s+panelsSnap\s*=\s*false\b', sub_masked) or not re.search(r'\blet\s+panelsSnap\s*:\s*Bool\b', sub_masked):
            failures.append(f'{SUBAGENT_PANEL}: PlacedPanel and PanelPlacement must accept `panelsSnap` as a plain parameter')


def check_thread_timeline(failures: list[str]) -> None:
    loaded = read_swift(THREAD_TIMELINE, failures)
    if loaded is None:
        return
    raw, code, masked = loaded

    change = locate_block(
        code,
        masked,
        r'\.onChange\s*\(\s*of\s*:\s*runtime\s*\.\s*isRunning\s*\)\s*\{',
        '.onChange(of: runtime.isRunning)',
        THREAD_TIMELINE,
        failures,
    )
    if change is None:
        return
    change_start, _, change_code, change_masked = change
    guard = locate_block(
        change_code,
        change_masked,
        r'\bguard\s+running\s+else\s*\{',
        'turn-end guard running else',
        THREAD_TIMELINE,
        failures,
    )
    if guard is None:
        return
    guard_start, _, guard_code, guard_masked = guard
    shown_spans: list[tuple[int, int]] = []
    for match in re.finditer(r'\bif\s+columnVisibility\s*\.\s*isShown\s*\{', guard_masked):
        open_brace = match.end() - 1
        try:
            close_brace = find_matching_delim(
                guard_masked, open_brace, '{', '}', 'if columnVisibility.isShown'
            )
        except ValueError as exc:
            failures.append(f'{THREAD_TIMELINE}: {exc}')
            continue
        shown_spans.append((open_brace, close_brace))
    if not shown_spans:
        failures.append(
            f'{THREAD_TIMELINE}: .onChange(of: runtime.isRunning) turn-end branch must use '
            '`if columnVisibility.isShown`'
        )
    for label, pattern in (
        ('warmMarkdown()', r'\bwarmMarkdown\s*\('),
        ('scheduleBottomSnap()', r'\bscheduleBottomSnap\s*\('),
    ):
        calls = list(re.finditer(pattern, guard_masked))
        if not calls:
            failures.append(
                f'{THREAD_TIMELINE}: turn-end branch must call {label} inside `if columnVisibility.isShown`'
            )
            continue
        for call in calls:
            if not any(open_brace < call.start() < close_brace for open_brace, close_brace in shown_spans):
                line = raw[:change_start + guard_start + call.start()].count('\n') + 1
                failures.append(
                    f'{THREAD_TIMELINE}:{line}: turn-end {label} must be gated inside '
                    '`if columnVisibility.isShown`'
                )


def check_hydra_panel(failures: list[str]) -> None:
    loaded = read_swift(HYDRA_PANEL, failures)
    if loaded is None:
        return
    _, code, masked = loaded

    panel = locate_block(
        code,
        masked,
        r'\bstruct\s+HydraPanel\s*:\s*View\s*\{',
        'struct HydraPanel',
        HYDRA_PANEL,
        failures,
    )
    if panel is None:
        return
    _, _, panel_code, panel_masked = panel
    if not re.search(
        r'@Environment\s*\(\s*\\\.\s*chatColumnVisibility\s*\)\s*private\s+var\s+columnVisibility\b',
        panel_masked,
    ):
        failures.append(
            f'{HYDRA_PANEL}: HydraPanel must declare '
            '`@Environment(\\.chatColumnVisibility) private var columnVisibility`'
        )
    stage_change = locate_block(
        panel_code,
        panel_masked,
        r'\bfunc\s+handleStageChange\s*\([^{]*\{',
        'HydraPanel.handleStageChange',
        HYDRA_PANEL,
        failures,
    )
    if stage_change is not None:
        _, _, stage_code, stage_masked = stage_change
        if not re.search(
            r'\bguard\s+columnVisibility\s*\.\s*isShown\s+else\s*\{\s*return\s*\}',
            stage_masked,
        ):
            failures.append(f'{HYDRA_PANEL}: HydraPanel.handleStageChange must guard `columnVisibility.isShown`')
    body = locate_block(
        panel_code,
        panel_masked,
        r'\bvar\s+body\s*:\s*some\s+View\s*\{',
        'HydraPanel.body',
        HYDRA_PANEL,
        failures,
    )
    if body is not None:
        _, _, body_code, body_masked = body
        if re.search(r'\bcolumnVisibility\s*\.\s*isShown\b', body_masked):
            failures.append(f'{HYDRA_PANEL}: HydraPanel.body must not read `columnVisibility.isShown`')

    stage = locate_block(
        code,
        masked,
        r'\bstruct\s+HydraHeadTimelineStage\s*:\s*View\s*\{',
        'HydraHeadTimelineStage',
        HYDRA_PANEL,
        failures,
    )
    if stage is not None:
        _, _, stage_code, stage_masked = stage
        if not re.search(r'\bChatColumnInitialFrame\s*\(\s*isActive\s*:\s*true\s*\)', stage_masked) or not re.search(
            r'\.environment\s*\(\s*\\\.\s*chatColumnInitialFrame\s*,\s*initialFrame\s*\)',
            stage_masked,
        ):
            failures.append(
                f'{HYDRA_PANEL}: HydraHeadTimelineStage must own its own `ChatColumnInitialFrame(isActive: true)` '
                'and pass it via `.environment(\\.chatColumnInitialFrame, initialFrame)`'
            )
    transcript = locate_block(
        code,
        masked,
        r'\bstruct\s+HydraHeadTranscript\s*:\s*View\s*\{',
        'HydraHeadTranscript',
        HYDRA_PANEL,
        failures,
    )
    if transcript is not None and re.search(r'\.environment\s*\(\s*\\\.\s*chatColumnInitialFrame\b', transcript[3]):
        failures.append(
            f'{HYDRA_PANEL}: HydraHeadTranscript must not flip `.environment(\\.chatColumnInitialFrame, ...)` directly'
        )


def main() -> int:
    failures: list[str] = []
    check_window_manager(failures)
    check_root_view(failures)
    check_prebuild_churn(failures)
    check_sidebar_glide(failures)
    check_chat_view_and_visibility(failures)
    check_floating_orb_pod(failures)
    check_app_commands(failures)
    check_composer_view(failures)
    check_thread_runtime(failures)
    check_thread_timeline(failures)
    check_hydra_panel(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: switch_column_checks '
        '(WindowLiveResize forwarding/proxy/mirror, HostedEnvironment without layout-active flags, '
        'ColumnHostState/HostedChatColumn liveResize, ThreadColumns proxy/prebuild/eviction state '
        'and cached-show guards, RootView selection reaction, FloatingOrbPodView without '
        'isLayoutActive, AppCommands existingRuntime guards, ComposerView deferred guarded focus, '
        'offscreenFlushMilliseconds >= 5000, turn-end visibility gating, HydraPanel stage-change '
        'visibility guard)'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
