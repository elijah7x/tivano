#!/usr/bin/env python3
"""Offline source guards for deterministic shortcut archive requests (Defect B8).

Read-only check enforcing three sets of invariants:
1. AppModel.askToArchiveSelectedThread in AppModel.swift contains no Task and no sleep,
   archives directly when the sidebar or main window cannot show a row (sidebar.isVisible,
   SettingsNavigation.shared.isPresented, WindowManager.shared.isMainVisible), and keeps
   the empty-thread delete(id) fast path gated on !runtime.isSubmitting.
2. SidebarView's archiveRequest handler in SidebarView.swift is gated on inPopover, sits
   inside the ScrollViewReader block, checks the open Shelf popover (isShelfPresented,
   shelfRevealThreadID, pendingArchiveID) before the main-list lookup, calls proxy.scrollTo
   before setting pendingArchiveID in the main-list branch, and falls back to model.archive.
3. ThreadRuntime.send in ThreadRuntime.swift clears `draft = ComposerDraft()` and starts the
   sent prompt's turn only inside `beginSubmission { ... await startTurn( ... }`; the extension
   in ThreadRuntime+Submission.swift counts the thread in SubmissionsInFlight before its Task
   starts, awaits ensureLoaded() then start(), and counts down only after start() returns, and
   isSubmitting reads SubmissionsInFlight.counts[threadID].
4. The interactive previews in WebsiteCaptures.swift (--blank-home, --mention-demo,
   --review-demo) hand their capture window to WindowManager.adoptPreviewWindow, which makes it
   the main window, so the question shows on the row there as it does in the app.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
APP_MODEL = 'Tivano/App/AppModel.swift'
SIDEBAR_VIEW = 'Tivano/App/Views/Sidebar/SidebarView.swift'
THREAD_RUNTIME = 'Tivano/App/Runtime/ThreadRuntime.swift'
THREAD_SUBMISSION = 'Tivano/App/Runtime/ThreadRuntime+Submission.swift'
WINDOW_MANAGER = 'Tivano/App/Window/WindowManager.swift'
WEBSITE_CAPTURES = 'Tivano/App/Captures/WebsiteCaptures.swift'
PREVIEW_FLAGS = ('--blank-home', '--mention-demo', '--review-demo')


def strip_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string and regex
    literal interiors with spaces so delimiter matching ignores literal contents.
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
            if two == '#/':
                code_chars.extend(('#', '/'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '/#':
                        code_chars.extend(('/', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i] == '#':
                hashes = 0
                while i + hashes < n and source[i + hashes] == '#':
                    hashes += 1
                if i + hashes < n and source[i + hashes] == '"':
                    quote_len = 3 if source[i + hashes:i + hashes + 3] == '"""' else 1
                    open_len = hashes + quote_len
                    closer = ('"' * quote_len) + ('#' * hashes)
                    esc = '\\' + ('#' * hashes)
                    code_chars.extend(source[i:i + open_len])
                    mask_chars.extend(' ' * open_len)
                    i += open_len
                    while i < n:
                        if source.startswith(esc, i) and i + len(esc) < n:
                            nxt = source[i + len(esc)]
                            code_chars.extend(source[i:i + len(esc) + 1])
                            mask_chars.extend(' ' * len(esc))
                            mask_chars.append('\n' if nxt == '\n' else ' ')
                            i += len(esc) + 1
                            continue
                        if source.startswith(closer, i):
                            code_chars.extend(closer)
                            mask_chars.extend(' ' * len(closer))
                            i += len(closer)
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
                top = interp_stack[-1]
                depth_val = int(top[1])  # type: ignore[arg-type]
                if ch == '(':
                    top[1] = depth_val + 1
                elif ch == ')':
                    depth_val -= 1
                    top[1] = depth_val
                    if depth_val == 0:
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

    code = ''.join(code_chars)
    masked = ''.join(mask_chars)
    if len(code) != n or len(masked) != n:
        raise RuntimeError(f'scanner length mismatch: source={n}, code={len(code)}, masked={len(masked)}')
    return code, masked


def read_swift(rel: str, failures: list[str]) -> tuple[str, str, str] | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    raw = path.read_text(encoding='utf-8')
    code, masked = strip_comments_and_mask_strings(raw)
    return raw, code, masked


def find_matching_delim(masked: str, open_index: int, open_char: str, close_char: str, label: str) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise ValueError(f'expected {open_char!r} for {label}')
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f'unbalanced {open_char}{close_char} in {label}')


def find_block_by_pattern(
    code: str, masked: str, pattern: str, label: str
) -> tuple[int, int, str, str]:
    matches = list(re.finditer(pattern, masked))
    if not matches:
        raise ValueError(f'{label} not found')
    if len(matches) > 1:
        raise ValueError(f'expected 1 {label}, found {len(matches)}')
    open_idx = matches[0].end() - 1
    close_idx = find_matching_delim(masked, open_idx, '{', '}', label)
    return open_idx, close_idx, code[open_idx:close_idx + 1], masked[open_idx:close_idx + 1]


def check_app_model(failures: list[str]) -> None:
    loaded = read_swift(APP_MODEL, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, model_code, model_masked = find_block_by_pattern(
            code, masked, r'\bfinal\s+class\s+AppModel\b[^{]*\{', 'final class AppModel'
        )
        _, _, _, ask_masked = find_block_by_pattern(
            model_code,
            model_masked,
            r'\bfunc\s+askToArchiveSelectedThread\s*\(\s*\)\s*\{',
            'func askToArchiveSelectedThread()',
        )
    except ValueError as exc:
        failures.append(f'{APP_MODEL}: {exc}')
        return

    if re.search(r'\bTask\b', ask_masked):
        failures.append(f'{APP_MODEL}: askToArchiveSelectedThread must not contain Task')
    if re.search(r'\bsleep\b', ask_masked):
        failures.append(f'{APP_MODEL}: askToArchiveSelectedThread must not contain sleep')

    runtime_match = re.search(r'\bexistingRuntime\s*\(\s*for\s*:\s*id\s*\)', ask_masked)
    submitting_match = re.search(r'!\s*runtime\s*\.\s*isSubmitting\b', ask_masked)
    turns_empty_match = re.search(r'\bturns\s*\.\s*isEmpty\b', ask_masked)
    delete_match = re.search(r'\bdelete\s*\(\s*id\s*\)', ask_masked)
    if runtime_match is None or turns_empty_match is None or delete_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must keep the empty-thread delete(id) fast path'
        )
    if submitting_match is None or (
        delete_match is not None and submitting_match.start() >= delete_match.start()
    ):
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread empty-thread fast path must require '
            '!runtime.isSubmitting'
        )

    vis_match = re.search(r'!\s*sidebar\s*\.\s*isVisible\b', ask_masked)
    settings_match = re.search(r'\bSettingsNavigation\s*\.\s*shared\s*\.\s*isPresented\b', ask_masked)
    main_vis_match = re.search(r'!\s*WindowManager\s*\.\s*shared\s*\.\s*isMainVisible\b', ask_masked)
    archive_match = re.search(r'\barchive\s*\(\s*id\s*\)', ask_masked)
    post_match = re.search(
        r'\barchiveRequest\s*=\s*ArchiveRequest\s*\(\s*threadID\s*:\s*id\s*\)', ask_masked
    )
    if vis_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must reference sidebar.isVisible '
            '(!sidebar.isVisible) to archive directly when the sidebar is hidden'
        )
    if settings_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must check SettingsNavigation.shared.isPresented'
        )
    if main_vis_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread direct path must reference '
            '!WindowManager.shared.isMainVisible'
        )
    if archive_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must call archive(id) directly when hidden'
        )
    if post_match is None:
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must set archiveRequest = ArchiveRequest(threadID: id)'
        )
    if (
        delete_match is not None
        and vis_match is not None
        and main_vis_match is not None
        and archive_match is not None
        and post_match is not None
        and not (
            delete_match.start() < vis_match.start() < archive_match.start() < post_match.start()
            and delete_match.start() < main_vis_match.start() < archive_match.start()
        )
    ):
        failures.append(
            f'{APP_MODEL}: askToArchiveSelectedThread must run delete(id) fast path, '
            'then direct archive(id) on hidden sidebar/window, then post archiveRequest'
        )


def check_sidebar_view(failures: list[str]) -> None:
    loaded = read_swift(SIDEBAR_VIEW, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, sidebar_code, sidebar_masked = find_block_by_pattern(
            code, masked, r'\bstruct\s+SidebarView\s*:\s*View\s*\{', 'struct SidebarView'
        )
        reader_open, reader_close, _, _ = find_block_by_pattern(
            sidebar_code, sidebar_masked, r'\bScrollViewReader\s*\{', 'SidebarView ScrollViewReader'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
        return

    if re.search(r'@State\b[^\n]*\b(?:placements|helpers)\b', sidebar_masked):
        failures.append(f'{SIDEBAR_VIEW}: must not cache placements or helpers in @State')

    onchange_hits: list[tuple[int, int, int, str]] = []
    for match in re.finditer(r'\.\s*onChange\s*\(', sidebar_masked):
        paren_open = match.end() - 1
        try:
            paren_close = find_matching_delim(
                sidebar_masked, paren_open, '(', ')', 'SidebarView .onChange(...)'
            )
        except ValueError as exc:
            failures.append(f'{SIDEBAR_VIEW}: {exc}')
            return
        arg_masked = sidebar_masked[paren_open + 1:paren_close]
        if re.search(r'\barchiveRequest\b', arg_masked):
            onchange_hits.append((match.start(), paren_open, paren_close, arg_masked))

    if len(onchange_hits) != 1:
        failures.append(
            f'{SIDEBAR_VIEW}: expected 1 archiveRequest .onChange handler in SidebarView, '
            f'found {len(onchange_hits)}'
        )
        return

    call_start, _, paren_close, arg_masked = onchange_hits[0]
    brace_open = paren_close + 1
    while brace_open < len(sidebar_masked) and sidebar_masked[brace_open].isspace():
        brace_open += 1
    if brace_open >= len(sidebar_masked) or sidebar_masked[brace_open] != '{':
        failures.append(f'{SIDEBAR_VIEW}: expected trailing closure after archiveRequest .onChange(...)')
        return
    try:
        brace_close = find_matching_delim(
            sidebar_masked, brace_open, '{', '}', 'SidebarView archiveRequest .onChange closure'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
        return

    handler_masked = sidebar_masked[brace_open:brace_close + 1]

    if not re.search(r'^\s*of\s*:\s*inPopover\s*\?\s*nil\s*:\s*model\s*\.\s*archiveRequest\s*$', arg_masked):
        failures.append(
            f'{SIDEBAR_VIEW}: archiveRequest .onChange must be gated on inPopover '
            '(of: inPopover ? nil : model.archiveRequest)'
        )

    if not (reader_open < call_start and brace_close < reader_close):
        failures.append(
            f'{SIDEBAR_VIEW}: archiveRequest .onChange handler must sit inside the ScrollViewReader block'
        )

    lookup_match = re.search(r'\barchiveQuestionRowID\s*\(', handler_masked)
    if lookup_match is None:
        failures.append(f'{SIDEBAR_VIEW}: archiveRequest handler must call archiveQuestionRowID')
        return

    before_lookup = handler_masked[:lookup_match.start()]
    after_lookup = handler_masked[lookup_match.start():]

    claim_match = re.search(r'\bmodel\s*\.\s*archiveRequest\s*=\s*nil\b', before_lookup)
    shelf_presented = re.search(r'\bisShelfPresented\b', before_lookup)
    shelf_flag = re.search(r'\.\s*isShelved\b', before_lookup)
    shelf_threads = re.search(r'\bmodel\s*\.\s*threads\s*\(\s*in\s*:', before_lookup)
    shelf_expand = re.search(r'\bisExpanded\s*=\s*true\b', before_lookup)
    shelf_reveal = re.search(r'\bshelfRevealThreadID\s*=', before_lookup)
    shelf_pending = re.search(r'\bpendingArchiveID\s*=', before_lookup)

    if claim_match is None:
        failures.append(
            f'{SIDEBAR_VIEW}: archiveRequest handler must claim request with model.archiveRequest = nil '
            'before lookups'
        )
    if shelf_presented is None or shelf_reveal is None or shelf_pending is None:
        failures.append(
            f'{SIDEBAR_VIEW}: archiveRequest handler must handle the open Shelf '
            '(isShelfPresented, shelfRevealThreadID, pendingArchiveID) before the main-list lookup'
        )
    else:
        if not (shelf_presented.start() < shelf_reveal.start() < shelf_pending.start()):
            failures.append(
                f'{SIDEBAR_VIEW}: Shelf branch must check isShelfPresented, then set '
                'shelfRevealThreadID, then set pendingArchiveID'
            )
        if not re.search(r'\breturn\b', before_lookup[shelf_pending.end():]):
            failures.append(f'{SIDEBAR_VIEW}: Shelf branch must return after setting pendingArchiveID')
    if shelf_flag is None or shelf_threads is None:
        failures.append(
            f'{SIDEBAR_VIEW}: Shelf branch must check project.isShelved and model.threads(in:)'
        )
    if shelf_expand is None or (
        shelf_reveal is not None and shelf_expand.start() >= shelf_reveal.start()
    ):
        failures.append(
            f'{SIDEBAR_VIEW}: Shelf branch must expand a collapsed shelved project before revealing'
        )

    scroll_match = re.search(r'\bproxy\s*\.\s*scrollTo\s*\(', after_lookup)
    pending_match = re.search(r'\bpendingArchiveID\s*=', after_lookup)
    fallback_match = re.search(r'\bmodel\s*\.\s*archive\s*\(', after_lookup)

    if scroll_match is None:
        failures.append(f'{SIDEBAR_VIEW}: archiveRequest main-list branch must call proxy.scrollTo')
    if pending_match is None:
        failures.append(f'{SIDEBAR_VIEW}: archiveRequest main-list branch must set pendingArchiveID')
    if (
        scroll_match is not None
        and pending_match is not None
        and scroll_match.start() >= pending_match.start()
    ):
        failures.append(
            f'{SIDEBAR_VIEW}: archiveRequest main-list branch must call proxy.scrollTo '
            'before setting pendingArchiveID'
        )
    if fallback_match is None:
        failures.append(f'{SIDEBAR_VIEW}: archiveRequest handler must fall back to model.archive')

    helper_matches = list(re.finditer(r'\bprivate\s+func\s+archiveQuestionRowID\s*\(', sidebar_masked))
    if len(helper_matches) != 1:
        failures.append(
            f'{SIDEBAR_VIEW}: expected 1 private func archiveQuestionRowID(...) in SidebarView, '
            f'found {len(helper_matches)}'
        )
        return

    params_open = helper_matches[0].end() - 1
    try:
        params_close = find_matching_delim(
            sidebar_masked, params_open, '(', ')', 'archiveQuestionRowID params'
        )
        body_open = sidebar_masked.find('{', params_close + 1)
        if body_open < 0:
            raise ValueError('archiveQuestionRowID has no opening brace')
        body_close = find_matching_delim(
            sidebar_masked, body_open, '{', '}', 'archiveQuestionRowID body'
        )
    except ValueError as exc:
        failures.append(f'{SIDEBAR_VIEW}: {exc}')
        return

    helper_masked = sidebar_masked[body_open:body_close + 1]
    for marker, pattern in (
        ('query.isEmpty', r'\bquery\s*\.\s*isEmpty\b'),
        ('listItems(placements:helpers:)', r'\blistItems\s*\(\s*placements\s*:'),
        ('.thread', r'\.\s*thread\b'),
        ('.helper', r'\.\s*helper\b'),
        ('searchResults(helpers:)', r'\bsearchResults\s*\(\s*helpers\s*:'),
        ('sidebarTasksCollapsed', r'\bsidebarTasksCollapsed\b'),
        ('isHelper', r'\bisHelper\b'),
        ('isHydraHead', r'\bisHydraHead\b'),
    ):
        if not re.search(pattern, helper_masked):
            failures.append(f'{SIDEBAR_VIEW}: archiveQuestionRowID missing {marker}')


def check_thread_runtime(failures: list[str]) -> None:
    loaded = read_swift(THREAD_RUNTIME, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    try:
        _, _, _, runtime_masked = find_block_by_pattern(
            code, masked, r'\bfinal\s+class\s+ThreadRuntime\b[^{]*\{', 'final class ThreadRuntime'
        )
    except ValueError as exc:
        failures.append(f'{THREAD_RUNTIME}: {exc}')
        return

    send_matches = list(re.finditer(r'\bfunc\s+send\s*\(', runtime_masked))
    if len(send_matches) != 1:
        failures.append(
            f'{THREAD_RUNTIME}: expected 1 func send(...) in ThreadRuntime, found {len(send_matches)}'
        )
        return

    params_open = send_matches[0].end() - 1
    try:
        params_close = find_matching_delim(
            runtime_masked, params_open, '(', ')', 'ThreadRuntime.send params'
        )
        body_open = runtime_masked.find('{', params_close + 1)
        if body_open < 0:
            raise ValueError('ThreadRuntime.send has no opening brace')
        body_close = find_matching_delim(
            runtime_masked, body_open, '{', '}', 'ThreadRuntime.send body'
        )
    except ValueError as exc:
        failures.append(f'{THREAD_RUNTIME}: {exc}')
        return

    send_masked = runtime_masked[body_open:body_close + 1]
    if not re.search(r'\bdraft\s*=\s*ComposerDraft\s*\(\s*\)', send_masked):
        failures.append(f'{THREAD_RUNTIME}: send() missing draft = ComposerDraft()')
    begin_matches = list(re.finditer(r'\bbeginSubmission\s*\{', send_masked))
    if len(begin_matches) != 1:
        failures.append(
            f'{THREAD_RUNTIME}: send() must start the sent prompt through exactly one '
            f'beginSubmission {{ ... }}, found {len(begin_matches)}'
        )
        return
    try:
        closure_open = begin_matches[0].end() - 1
        closure_close = find_matching_delim(
            send_masked, closure_open, '{', '}', 'ThreadRuntime.send beginSubmission closure'
        )
    except ValueError as exc:
        failures.append(f'{THREAD_RUNTIME}: {exc}')
        return
    closure = send_masked[closure_open:closure_close + 1]
    if not re.search(r'\bawait\s+(?:self\s*\??\.\s*)?startTurn\s*\(', closure):
        failures.append(f'{THREAD_RUNTIME}: send() beginSubmission closure must await startTurn(...)')
    for match in re.finditer(r'\bstartTurn\s*\(', send_masked):
        if not closure_open < match.start() < closure_close:
            failures.append(
                f'{THREAD_RUNTIME}: send() must not start a turn outside beginSubmission; '
                'an untracked first message looks like an empty thread to the archive shortcut'
            )
            break


def check_submission_extension(failures: list[str]) -> None:
    loaded = read_swift(THREAD_SUBMISSION, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    if not re.search(r'\benum\s+SubmissionsInFlight\b', masked):
        failures.append(f'{THREAD_SUBMISSION}: missing enum SubmissionsInFlight')
    try:
        _, _, ext_code, ext_masked = find_block_by_pattern(
            code, masked, r'\bextension\s+ThreadRuntime\b[^{]*\{', 'extension ThreadRuntime'
        )
    except ValueError as exc:
        failures.append(f'{THREAD_SUBMISSION}: {exc}')
        return

    getter = re.search(r'\bvar\s+isSubmitting\s*:\s*Bool\s*\{', ext_masked)
    if getter is None:
        failures.append(f'{THREAD_SUBMISSION}: extension ThreadRuntime must declare var isSubmitting: Bool {{ ... }}')
    else:
        try:
            getter_close = find_matching_delim(ext_masked, getter.end() - 1, '{', '}', 'isSubmitting getter')
        except ValueError as exc:
            failures.append(f'{THREAD_SUBMISSION}: {exc}')
            return
        if not re.search(
            r'\bSubmissionsInFlight\s*\.\s*counts\s*\[\s*threadID\s*\]', ext_masked[getter.end() - 1:getter_close + 1]
        ):
            failures.append(f'{THREAD_SUBMISSION}: isSubmitting must read SubmissionsInFlight.counts[threadID]')

    try:
        _, _, _, begin_masked = find_block_by_pattern(
            ext_code, ext_masked, r'\bfunc\s+beginSubmission\s*\([^{]*\{', 'func beginSubmission(...)'
        )
    except ValueError as exc:
        failures.append(f'{THREAD_SUBMISSION}: {exc}')
        return
    task = re.search(r'\bTask\s*\{', begin_masked)
    count_up = re.search(
        r'\bSubmissionsInFlight\s*\.\s*counts\s*\[\s*id\s*,\s*default\s*:\s*0\s*\]\s*\+=\s*1\b', begin_masked
    )
    if task is None:
        failures.append(f'{THREAD_SUBMISSION}: beginSubmission must start the turn in a Task')
        return
    if count_up is None or count_up.start() > task.start():
        failures.append(
            f'{THREAD_SUBMISSION}: beginSubmission must count the thread in SubmissionsInFlight '
            'before its Task starts'
        )
    try:
        task_close = find_matching_delim(begin_masked, task.end() - 1, '{', '}', 'beginSubmission Task')
    except ValueError as exc:
        failures.append(f'{THREAD_SUBMISSION}: {exc}')
        return
    body = begin_masked[task.end() - 1:task_close + 1]
    loaded_call = re.search(r'\bawait\s+(?:self\s*\.\s*)?ensureLoaded\s*\(\s*\)', body)
    start_call = re.search(r'\bawait\s+start\s*\(\s*\)', body)
    count_down = list(re.finditer(r'\bSubmissionsInFlight\s*\.\s*counts\s*\[\s*id\s*\]\s*=(?!=)', body))
    if loaded_call is None or start_call is None or loaded_call.start() > start_call.start():
        failures.append(f'{THREAD_SUBMISSION}: beginSubmission Task must await ensureLoaded() before await start()')
    if not count_down or start_call is None or any(m.start() < start_call.end() for m in count_down):
        failures.append(
            f'{THREAD_SUBMISSION}: beginSubmission must count the thread down only after await start() returns'
        )


def check_preview_windows(failures: list[str]) -> None:
    loaded = read_swift(WINDOW_MANAGER, failures)
    if loaded is not None:
        _, code, masked = loaded
        try:
            _, _, _, adopt_masked = find_block_by_pattern(
                code, masked, r'\bfunc\s+adoptPreviewWindow\s*\(\s*_\s+window\s*:\s*NSWindow\s*\)\s*\{',
                'func adoptPreviewWindow(_ window: NSWindow)'
            )
            if not re.search(r'\bmainWindow\s*=\s*window\b', adopt_masked):
                failures.append(f'{WINDOW_MANAGER}: adoptPreviewWindow must make the window the main window')
        except ValueError as exc:
            failures.append(f'{WINDOW_MANAGER}: {exc}')

    loaded = read_swift(WEBSITE_CAPTURES, failures)
    if loaded is None:
        return
    _, code, masked = loaded
    for flag in PREVIEW_FLAGS:
        opener = (
            r'\bif\s+CaptureRun\s*\.\s*isEnabled\s*,\s*CommandLine\s*\.\s*arguments\s*\.\s*contains\s*\(\s*"'
            + re.escape(flag) + r'"\s*\)\s*\{'
        )
        matches = list(re.finditer(opener, code))
        if len(matches) != 1:
            failures.append(f'{WEBSITE_CAPTURES}: expected 1 interactive {flag} branch, found {len(matches)}')
            continue
        try:
            close = find_matching_delim(masked, matches[0].end() - 1, '{', '}', f'{flag} branch')
        except ValueError as exc:
            failures.append(f'{WEBSITE_CAPTURES}: {exc}')
            continue
        branch = masked[matches[0].end() - 1:close + 1]
        made = re.search(r'\blet\s+window\s*=\s*WindowManager\s*\.\s*shared\s*\.\s*makeCaptureWindow\s*\(', branch)
        adopted = re.search(r'\bWindowManager\s*\.\s*shared\s*\.\s*adoptPreviewWindow\s*\(\s*window\s*\)', branch)
        if made is None or adopted is None or adopted.start() < made.start():
            failures.append(
                f'{WEBSITE_CAPTURES}: the {flag} preview must hand its capture window to '
                'WindowManager.shared.adoptPreviewWindow(window), or Archive thread… archives without asking there'
            )


def main() -> int:
    failures: list[str] = []
    check_app_model(failures)
    check_sidebar_view(failures)
    check_thread_runtime(failures)
    check_submission_extension(failures)
    check_preview_windows(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print(
        'PASS: archive_request_checks '
        '(AppModel deterministic askToArchiveSelectedThread + isMainVisible + !isSubmitting, '
        'SidebarView Shelf + ScrollViewReader archiveRequest handler, '
        'ThreadRuntime.send beginSubmission + SubmissionsInFlight count, '
        'interactive previews adopted as the main window)'
    )
    return 0


if __name__ == '__main__':
    sys.exit(main())
