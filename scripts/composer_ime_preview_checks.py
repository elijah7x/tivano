#!/usr/bin/env python3
"""Composer IME marked text is committed before send/save/queue, and previews stay complete.

Chinese input methods keep the tail of a sentence as marked text. AppKit does not fire
`textDidChange` while marked text is active, so the SwiftUI `text` binding stays stale at the
already-committed prefix; sending, saving, or queueing read that stale draft and drop the
tail. Separately, `UserMessageRow.promptPreview` rewound to the last whitespace in the first
600 characters (a space at char 40 for Chinese prose) and could show a cached preview from
different text.

This check masks comments/strings and verifies the production source contract:
  1. `ComposerNSTextView.commitPendingText()` checks `hasMarkedText()`, calls `unmarkText()`
     strictly before `inputContext?.discardMarkedText()`, invokes `onSyncText?()`, and returns
     `modelText`; `onSyncText` is declared on the class.
  2. `ComposerController` defines `commitPendingText()` and `commitPendingTextInActiveWindow()`;
     `ComposerTextView.Coordinator` defines `syncTextIfNeeded()`, calls it in `doCommandBy`
     before `.steer`/`.submit`, and `makeNSView` wires `textView.onSyncText`.
  3. All seven call-site files invoke `commitPendingText()`/`commitPendingTextInActiveWindow()`
     before reading draft/edit text (and before `queueDraftAsFollowUp()` in AppCommands).
  4. `UserMessageRow.promptPreview(_:)` validates `cached.source == text` before returning
     `cached.preview` and produces previews through `makePromptPreview`.

It then extracts the real production `commitPendingText()` and `makePromptPreview` method
bodies into a standalone headless AppKit/Swift harness (prohibited activation policy, offscreen
window at (-10000, -10000) never ordered front, no real network/Keychain/user data) and checks:
  - Control 1: plain `NSTextView.setMarkedText` does not fire `textDidChange` (bound string
    stays stale, missing the marked tail).
  - Control 2: `inputContext?.discardMarkedText()` alone leaves `hasMarkedText()` true and
    does not fire `textDidChange`.
  - Production `commitPendingText()`: clears marked text, preserves the full string in
    storage, invokes `onSyncText`, and syncs the bound string.
  - Production `commitPendingText()` with `hasMarkedText() == false` after storage mutation
    without `textDidChange`: still syncs the bound string to `modelText`.
  - Production `makePromptPreview`: short Chinese text unchanged; >600-char Chinese text with
    a lone space at char 40 does not rewind below the 2/3 floor; English prose rewinds to a
    word boundary >= 400; 10 lines truncate to 8 lines + ellipsis.
"""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import traceback
from typing import List, Optional, Tuple

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

COMPOSER_TEXT_VIEW = "Tivano/App/Views/Composer/ComposerTextView.swift"
TIMELINE_ROWS = "Tivano/App/Views/Chat/TimelineRows.swift"

COMPOSER_NSTEXTVIEW_CLASS = "final class ComposerNSTextView: NSTextView {"
COMPOSER_CONTROLLER_CLASS = "final class ComposerController {"
COORDINATOR_CLASS = "final class Coordinator: NSObject, NSTextViewDelegate {"
USER_MESSAGE_ROW_CLASS = "struct UserMessageRow: View {"

HANDLE_KEY_PATTERN = (
    r"\bfunc\s+handleKey\s*\(\s*_\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*ComposerKey\s*\)\s*->\s*Bool\s*\{"
)
COMMIT_CALL_PATTERN = r"\bcommitPendingText(?:InActiveWindow)?\s*\(\s*\)"
MAKE_PROMPT_PREVIEW_PATTERN = (
    r"\bstatic\s+func\s+makePromptPreview\s*\(\s*_\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*String\s*,"
    r"\s*lineLimit\s*:\s*Int\s*=\s*8\s*,"
    r"\s*characterLimit\s*:\s*Int\s*=\s*600\s*\)\s*->\s*String\s*\{"
)
PROMPT_PREVIEW_PATTERN = (
    r"\bfunc\s+promptPreview\s*\(\s*_\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*String\s*\)\s*->\s*String\s*\{"
)


def mask_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string/regex literal interiors with spaces, preserving newlines."""
    mask_chars: List[str] = []
    interp_stack: List[List[object]] = []
    in_string: Optional[str] = None
    i = 0
    n = len(source)

    while i < n:
        if in_string is None:
            two = source[i : i + 2]
            if two == "//":
                while i < n and source[i] != "\n":
                    mask_chars.append(" ")
                    i += 1
                continue
            if two == "/*":
                depth = 1
                mask_chars.extend((" ", " "))
                i += 2
                while i < n and depth > 0:
                    pair = source[i : i + 2]
                    if pair == "/*":
                        depth += 1
                        mask_chars.extend((" ", " "))
                        i += 2
                    elif pair == "*/":
                        depth -= 1
                        mask_chars.extend((" ", " "))
                        i += 2
                    else:
                        mask_chars.append("\n" if source[i] == "\n" else " ")
                        i += 1
                continue
            if two == "#/":
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i : i + 2] == "/#":
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if source[i : i + 4] == '#"""':
                mask_chars.extend((" ", " ", " ", " "))
                i += 4
                while i < n:
                    if source[i : i + 4] == '"""#':
                        mask_chars.extend((" ", " ", " ", " "))
                        i += 4
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if two == '#"':
                mask_chars.extend((" ", " "))
                i += 2
                while i < n:
                    if source[i : i + 2] == '"#':
                        mask_chars.extend((" ", " "))
                        i += 2
                        break
                    mask_chars.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
            if source[i : i + 3] == '"""':
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = "multi"
                continue
            if source[i] == '"':
                mask_chars.append(" ")
                i += 1
                in_string = "single"
                continue
            ch = source[i]
            if interp_stack:
                if ch == "(":
                    interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
                elif ch == ")":
                    interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                    if int(interp_stack[-1][1]) == 0:
                        in_string = str(interp_stack.pop()[0])
                        mask_chars.append(" ")
                        i += 1
                        continue
            mask_chars.append(ch)
            i += 1
        else:
            if in_string == "multi" and source[i : i + 3] == '"""':
                mask_chars.extend((" ", " ", " "))
                i += 3
                in_string = None
                continue
            if in_string == "single" and source[i] == '"':
                mask_chars.append(" ")
                i += 1
                in_string = None
                continue
            if source[i] == "\\" and i + 1 < n:
                nxt = source[i + 1]
                if nxt == "(":
                    mask_chars.extend((" ", " "))
                    i += 2
                    interp_stack.append([in_string, 1])
                    in_string = None
                    continue
                mask_chars.extend((" ", "\n" if nxt == "\n" else " "))
                i += 2
                continue
            ch = source[i]
            if in_string == "single" and ch == "\n":
                in_string = None
                mask_chars.append(ch)
            else:
                mask_chars.append("\n" if ch == "\n" else " ")
            i += 1

    return "".join(mask_chars)


def load_masked(relative_path: str) -> Tuple[str, str]:
    path = ROOT / relative_path
    if not path.is_file():
        raise RuntimeError(f"missing source file: {relative_path}")
    source = path.read_text(encoding="utf-8")
    return source, mask_comments_and_strings(source)


def unique_index(
    source: str,
    marker: str,
    start: int = 0,
    end: Optional[int] = None,
    path: str = "",
) -> int:
    end = len(source) if end is None else end
    first = source.find(marker, start, end)
    if first < 0:
        raise RuntimeError(f"{path} missing marker: {marker!r}")
    if source.find(marker, first + len(marker), end) >= 0:
        raise RuntimeError(f"{path} marker is not unique: {marker!r}")
    return first


def block_end(masked: str, opening: int) -> int:
    depth = 0
    for pos in range(opening, len(masked)):
        if masked[pos] == "{":
            depth += 1
        elif masked[pos] == "}":
            depth -= 1
            if depth == 0:
                return pos + 1
    raise RuntimeError("unbalanced braces in an extracted declaration")


def find_matching_delim(
    masked: str,
    open_index: int,
    open_char: str,
    close_char: str,
    label: str,
) -> int:
    if open_index < 0 or open_index >= len(masked) or masked[open_index] != open_char:
        raise RuntimeError(f"expected {open_char!r} for {label}")
    depth = 0
    for pos in range(open_index, len(masked)):
        ch = masked[pos]
        if ch == open_char:
            depth += 1
        elif ch == close_char:
            depth -= 1
            if depth == 0:
                return pos
    raise RuntimeError(f"unbalanced {open_char}{close_char} in {label}")


def locate_unique_regex(
    masked: str,
    pattern: str,
    label: str,
    path: str,
    start: int = 0,
    end: Optional[int] = None,
) -> re.Match:
    end = len(masked) if end is None else end
    matches = list(re.compile(pattern).finditer(masked, start, end))
    if not matches:
        raise RuntimeError(f"{path} missing marker: {label}")
    if len(matches) != 1:
        raise RuntimeError(f"{path} marker is not unique: {label} (found {len(matches)})")
    return matches[0]


def extract_unique_block(
    source: str,
    masked: str,
    pattern: str,
    label: str,
    path: str,
    within: Optional[Tuple[int, int]] = None,
) -> Tuple[str, str, int, int]:
    match = locate_unique_regex(masked, pattern, label, path)
    opening = match.end() - 1
    if opening < 0 or masked[opening] != "{":
        raise RuntimeError(f"{path} marker does not end at '{{': {label}")
    close = find_matching_delim(masked, opening, "{", "}", f"{path} {label}")
    if within is not None:
        scope_start, scope_end = within
        if not (scope_start <= match.start() < close < scope_end):
            raise RuntimeError(f"{path} {label} is outside its expected enclosing declaration")
    if not masked[opening + 1 : close].strip():
        raise RuntimeError(f"{path} empty body for {label}")
    return source[match.start() : close + 1], masked[opening + 1 : close], match.start(), close + 1


def class_range(masked: str, marker: str, path: str) -> Tuple[int, int]:
    start = unique_index(masked, marker, path=path)
    opening = start + len(marker) - 1
    if masked[opening] != "{":
        raise RuntimeError(f"{path} marker does not end at '{{': {marker!r}")
    return start, block_end(masked, opening)


def verify_composer_nstext_view() -> str:
    source, masked = load_masked(COMPOSER_TEXT_VIEW)
    class_start, class_end = class_range(masked, COMPOSER_NSTEXTVIEW_CLASS, COMPOSER_TEXT_VIEW)

    prop_match = locate_unique_regex(
        masked,
        r"\bvar\s+onSyncText\s*:\s*\(\s*(?:@MainActor\s+)?\(\s*\)\s*->\s*Void\s*\)\s*\?",
        "ComposerNSTextView.onSyncText",
        COMPOSER_TEXT_VIEW,
    )
    if not (class_start <= prop_match.start() < class_end):
        raise RuntimeError(f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.onSyncText is outside ComposerNSTextView")

    decl, body, _, _ = extract_unique_block(
        source,
        masked,
        r"\bfunc\s+commitPendingText\s*\(\s*\)\s*->\s*String\s*\{",
        "ComposerNSTextView.commitPendingText()",
        COMPOSER_TEXT_VIEW,
        within=(class_start, class_end),
    )

    has_marked = re.search(r"\b(?:self\s*\.\s*)?hasMarkedText\s*\(\s*\)", body)
    unmark = re.search(r"\b(?:self\s*\.\s*)?unmarkText\s*\(\s*\)", body)
    discard = re.search(
        r"\b(?:self\s*\.\s*)?inputContext\s*\?\s*\.\s*discardMarkedText\s*\(\s*\)", body
    )
    sync = re.search(r"\b(?:self\s*\.\s*)?onSyncText\s*\?\s*\(\s*\)", body)
    ret = re.search(r"\breturn\s+(?:self\s*\.\s*)?modelText\b", body)

    if not has_marked:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must check hasMarkedText()"
        )
    if not unmark:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must call unmarkText()"
        )
    if not discard:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must call inputContext?.discardMarkedText()"
        )
    if unmark.start() >= discard.start():
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must call unmarkText() "
            "strictly before inputContext?.discardMarkedText()"
        )
    if not sync:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must invoke onSyncText?()"
        )
    if not ret:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerNSTextView.commitPendingText() must return modelText"
        )
    return decl


def verify_composer_controller_and_coordinator() -> None:
    source, masked = load_masked(COMPOSER_TEXT_VIEW)

    controller_start, controller_end = class_range(masked, COMPOSER_CONTROLLER_CLASS, COMPOSER_TEXT_VIEW)
    _, controller_commit_body, _, _ = extract_unique_block(
        source,
        masked,
        r"\bfunc\s+commitPendingText\s*\(\s*\)\s*->\s*String\?\s*\{",
        "ComposerController.commitPendingText()",
        COMPOSER_TEXT_VIEW,
        within=(controller_start, controller_end),
    )
    if not re.search(r"\bcommitPendingText\s*\(\s*\)", controller_commit_body):
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerController.commitPendingText() must forward to "
            "ComposerNSTextView.commitPendingText()"
        )
    _, controller_active_body, _, _ = extract_unique_block(
        source,
        masked,
        r"\bstatic\s+func\s+commitPendingTextInActiveWindow\s*\(\s*\)\s*\{",
        "ComposerController.commitPendingTextInActiveWindow()",
        COMPOSER_TEXT_VIEW,
        within=(controller_start, controller_end),
    )
    if not re.search(r"\bcommitPendingText\s*\(\s*\)", controller_active_body):
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerController.commitPendingTextInActiveWindow() must call "
            "commitPendingText() on the active window's composer text view"
        )

    coordinator_start, coordinator_end = class_range(masked, COORDINATOR_CLASS, COMPOSER_TEXT_VIEW)
    extract_unique_block(
        source,
        masked,
        r"\bfunc\s+syncTextIfNeeded\s*\(\s*\)\s*\{",
        "ComposerTextView.Coordinator.syncTextIfNeeded()",
        COMPOSER_TEXT_VIEW,
        within=(coordinator_start, coordinator_end),
    )
    _, do_command_body, _, _ = extract_unique_block(
        source,
        masked,
        r"\bfunc\s+textView\s*\([^)]*doCommandBy\s+[^)]*\)\s*->\s*Bool\s*\{",
        "ComposerTextView.Coordinator.textView(_:doCommandBy:)",
        COMPOSER_TEXT_VIEW,
        within=(coordinator_start, coordinator_end),
    )
    sync_calls = list(re.finditer(r"\bsyncTextIfNeeded\s*\(\s*\)", do_command_body))
    if not sync_calls:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerTextView.Coordinator doCommandBy must call syncTextIfNeeded()"
        )
    if "insertNewline" not in do_command_body:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerTextView.Coordinator doCommandBy no longer handles insertNewline"
        )
    steer = re.search(r"\.\s*steer\b", do_command_body)
    submit = re.search(r"\.\s*submit\b", do_command_body)
    if not steer or not submit:
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerTextView.Coordinator doCommandBy no longer returns .steer/.submit"
        )
    first_sync = sync_calls[0].start()
    if first_sync >= steer.start() or first_sync >= submit.start():
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerTextView.Coordinator doCommandBy must call syncTextIfNeeded() "
            "before .steer / .submit"
        )

    _, make_ns_view_body, _, _ = extract_unique_block(
        source,
        masked,
        r"\bfunc\s+makeNSView\s*\(\s*context\s*:\s*Context\s*\)\s*->\s*NSScrollView\s*\{",
        "ComposerTextView.makeNSView(context:)",
        COMPOSER_TEXT_VIEW,
    )
    if not re.search(r"\bonSyncText\s*=", make_ns_view_body):
        raise RuntimeError(
            f"{COMPOSER_TEXT_VIEW} ComposerTextView.makeNSView must wire textView.onSyncText"
        )


def verify_call_sites() -> None:
    scoped_sites = (
        (
            "Tivano/App/Views/Composer/ComposerView.swift",
            r"\bfunc\s+send\s*\(\s*\)\s*\{",
            "ComposerView.send()",
            r"\bruntime\s*\.\s*(?:draft\b|send\s*\(|interruptAndSend\s*\()",
            "before reading runtime.draft / sending",
        ),
        (
            "Tivano/App/QuickChat/QuickChatView.swift",
            r"\bfunc\s+send\s*\(\s*openAfter\s*:\s*Bool\s*\)\s*\{",
            "QuickChatView.send(openAfter:)",
            r"\bstate\b",
            "before reading state",
        ),
        (
            "Tivano/App/Views/Composer/PromptEditor.swift",
            HANDLE_KEY_PATTERN,
            "PromptEditor.handleKey(_:)",
            r"\bonSubmit\b",
            "before onSubmit()",
        ),
        (
            "Tivano/App/Views/Chat/MessageEditor.swift",
            r"\bfunc\s+send\s*\(\s*\)\s*\{",
            "MessageEditor.send()",
            r"\b(?:canSend|edit)\b",
            "before reading canSend / edit",
        ),
        (
            "Tivano/App/Views/Composer/FollowUpEditor.swift",
            r"\bfunc\s+save\s*\(\s*\)\s*\{",
            "FollowUpEditor.save()",
            r"\bedit\b",
            "before reading edit",
        ),
    )

    for relative_path, block_pattern, label, read_pattern, read_description in scoped_sites:
        source, masked = load_masked(relative_path)
        _, body, _, _ = extract_unique_block(source, masked, block_pattern, label, relative_path)
        commit = re.search(COMMIT_CALL_PATTERN, body)
        if not commit:
            raise RuntimeError(
                f"{relative_path} {label} must call commitPendingText() or commitPendingTextInActiveWindow()"
            )
        read = re.search(read_pattern, body)
        if not read:
            raise RuntimeError(
                f"{relative_path} {label} marker missing: expected {read_description} read ({read_pattern!r})"
            )
        if commit.start() >= read.start():
            raise RuntimeError(
                f"{relative_path} {label} must call commitPendingText() {read_description}"
            )

    floating_path = "Tivano/App/FloatingOrb/FloatingOrbPodView.swift"
    source, masked = load_masked(floating_path)
    _, handle_key_body, handle_key_start, handle_key_end = extract_unique_block(
        source, masked, HANDLE_KEY_PATTERN, "FloatingOrbPodView.handleKey(_:)", floating_path
    )
    handle_key_commit = re.search(COMMIT_CALL_PATTERN, handle_key_body)
    if not handle_key_commit:
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView.handleKey(.submit) must call "
            "commitPendingText() or commitPendingTextInActiveWindow()"
        )
    handle_key_send = re.search(r"\bsendFromEmptyState\s*\(\s*\)", handle_key_body)
    if not handle_key_send:
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView.handleKey(.submit) marker missing: expected sendFromEmptyState() call"
        )
    if handle_key_commit.start() >= handle_key_send.start():
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView.handleKey(.submit) must call commitPendingText() before sendFromEmptyState()"
        )
    handle_key_can_send = re.search(r"\bcanSend\b", handle_key_body)
    if handle_key_can_send and handle_key_commit.start() >= handle_key_can_send.start():
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView.handleKey(.submit) must call commitPendingText() before reading canSend"
        )

    commit_positions = [m.start() for m in re.finditer(COMMIT_CALL_PATTERN, masked)]
    outside_commits = [
        pos for pos in commit_positions if not (handle_key_start <= pos < handle_key_end)
    ]
    outside_sends = [
        m.start()
        for m in re.finditer(r"\bsendFromEmptyState\s*\(\s*\)", masked)
        if not (handle_key_start <= m.start() < handle_key_end)
    ]
    if not outside_sends:
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView marker missing: expected send button sendFromEmptyState() call"
        )
    if not any(pos < send_pos for pos in outside_commits for send_pos in outside_sends):
        raise RuntimeError(
            f"{floating_path} FloatingOrbPodView send button must call commitPendingText() "
            "before sendFromEmptyState()"
        )

    commands_path = "Tivano/App/AppCommands.swift"
    source, masked = load_masked(commands_path)
    queue_match = locate_unique_regex(
        masked,
        r"\bqueueDraftAsFollowUp\s*\(\s*\)",
        "AppCommands queueDraftAsFollowUp()",
        commands_path,
    )
    stack: List[int] = []
    for pos in range(queue_match.start()):
        ch = masked[pos]
        if ch == "{":
            stack.append(pos)
        elif ch == "}" and stack:
            stack.pop()
    if not stack:
        raise RuntimeError(
            f"{commands_path} could not locate the action block around queueDraftAsFollowUp()"
        )
    action_open = stack[-1]
    action_close = find_matching_delim(
        masked, action_open, "{", "}", f"{commands_path} Queue message action"
    )
    action_block = masked[action_open : action_close + 1]
    queue_local = queue_match.start() - action_open
    commit_matches = list(
        re.finditer(r"\bcommitPendingTextInActiveWindow\s*\(\s*\)", action_block)
    )
    if not commit_matches or min(m.start() for m in commit_matches) >= queue_local:
        raise RuntimeError(
            f"{commands_path} Queue message action must call "
            "ComposerController.commitPendingTextInActiveWindow() before queueDraftAsFollowUp()"
        )


def verify_timeline_preview() -> str:
    source, masked = load_masked(TIMELINE_ROWS)
    row_start = unique_index(masked, USER_MESSAGE_ROW_CLASS, path=TIMELINE_ROWS)
    row_end = block_end(masked, row_start + len(USER_MESSAGE_ROW_CLASS) - 1)

    make_decl, _, _, _ = extract_unique_block(
        source,
        masked,
        MAKE_PROMPT_PREVIEW_PATTERN,
        "UserMessageRow.makePromptPreview(_:lineLimit:characterLimit:)",
        TIMELINE_ROWS,
        within=(row_start, row_end),
    )

    _, prompt_body, _, _ = extract_unique_block(
        source,
        masked,
        PROMPT_PREVIEW_PATTERN,
        "UserMessageRow.promptPreview(_:)",
        TIMELINE_ROWS,
        within=(row_start, row_end),
    )

    cache_match = re.search(
        r"(?:if|guard)\s+let\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*[^;{}]*?\[\s*entry\s*\.\s*id\s*\]",
        prompt_body,
    )
    if not cache_match:
        raise RuntimeError(
            f"{TIMELINE_ROWS} UserMessageRow.promptPreview(_:) must read the cached preview "
            "keyed by entry.id"
        )
    cached_var = cache_match.group(1)
    source_matches = list(
        re.finditer(r"\b" + re.escape(cached_var) + r"\s*\.\s*source\s*==\s*text\b", prompt_body)
    )
    if not source_matches:
        raise RuntimeError(
            f"{TIMELINE_ROWS} UserMessageRow.promptPreview(_:) must validate "
            f"{cached_var}.source == text before returning {cached_var}.preview"
        )
    preview_returns = list(
        re.finditer(r"\breturn\s+" + re.escape(cached_var) + r"\s*\.\s*preview\b", prompt_body)
    )
    if not preview_returns:
        raise RuntimeError(
            f"{TIMELINE_ROWS} UserMessageRow.promptPreview(_:) must return {cached_var}.preview on a cache hit"
        )
    first_source_check = source_matches[0].start()
    if any(match.start() < first_source_check for match in preview_returns):
        raise RuntimeError(
            f"{TIMELINE_ROWS} UserMessageRow.promptPreview(_:) returns {cached_var}.preview "
            f"before validating {cached_var}.source == text"
        )
    if not re.search(r"\bmakePromptPreview\s*\(", prompt_body):
        raise RuntimeError(
            f"{TIMELINE_ROWS} UserMessageRow.promptPreview(_:) must produce previews via "
            "makePromptPreview(_:lineLimit:characterLimit:)"
        )
    return make_decl


HARNESS = r'''
import AppKit
import Foundation

final class SyncState {
    var bound = ""
    var syncCount = 0
}

@MainActor
final class ChangeCounter: NSObject, NSTextViewDelegate {
    var count = 0

    func textDidChange(_ notification: Notification) {
        count += 1
    }
}

final class SyncComposerFixture: NSTextView {
    var onSyncText: (() -> Void)?
    var modelText: String {
        if let storage = textStorage { return storage.string }
        return string
    }

    __COMMIT_PENDING_TEXT__
}

enum PromptPreviewFixture {
    __MAKE_PROMPT_PREVIEW__
}

@MainActor
func configureView(_ textView: NSTextView, text: String) {
    textView.isRichText = false
    textView.isEditable = true
    textView.isSelectable = true
    textView.allowsUndo = true
    textView.drawsBackground = false
    textView.string = text
    textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
}

@MainActor
func setMarkedTail(_ textView: NSTextView, _ marked: String) {
    textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
    textView.setMarkedText(
        marked,
        selectedRange: NSRange(location: (marked as NSString).length, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0)
    )
}

@MainActor
func storageString(_ textView: NSTextView) -> String {
    textView.textStorage?.string ?? textView.string
}

@main
struct Harness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 300),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        window.contentView = contentView

        let prefix = "今天天气"
        let markedTail = "很好"
        let combined = prefix + markedTail

        // Control 1: plain NSTextView.setMarkedText does not fire textDidChange.
        let c1Counter = ChangeCounter()
        let c1 = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        c1.delegate = c1Counter
        configureView(c1, text: prefix)
        contentView.addSubview(c1)
        _ = window.makeFirstResponder(c1)
        let c1Bound = c1.string
        c1Counter.count = 0
        setMarkedTail(c1, markedTail)
        let c1HasMarked = c1.hasMarkedText()
        let c1String = c1.string
        let c1DidChange = c1Counter.count
        let c1BoundStale = c1Bound == prefix && c1Bound != c1String && c1String.contains(markedTail)

        // Control 2: inputContext?.discardMarkedText() alone leaves marked text marked.
        let c2Counter = ChangeCounter()
        let c2 = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        c2.delegate = c2Counter
        configureView(c2, text: prefix)
        contentView.addSubview(c2)
        _ = window.makeFirstResponder(c2)
        c2Counter.count = 0
        setMarkedTail(c2, markedTail)
        let c2MarkedBefore = c2.hasMarkedText()
        let c2Context = c2.inputContext
        let c2HadContext = c2Context != nil
        let c2DidChangeBefore = c2Counter.count
        c2Context?.discardMarkedText()
        let c2MarkedAfter = c2.hasMarkedText()
        let c2DidChangeAfter = c2Counter.count

        // Production commitPendingText() with committed prefix + active marked tail.
        let p1State = SyncState()
        p1State.bound = prefix
        let p1 = SyncComposerFixture(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        configureView(p1, text: prefix)
        p1.onSyncText = { [weak p1] in
            MainActor.assumeIsolated {
                p1State.syncCount += 1
                if let p1 {
                    p1State.bound = p1.modelText
                }
            }
        }
        contentView.addSubview(p1)
        _ = window.makeFirstResponder(p1)
        let p1ContextNonNil = p1.inputContext != nil
        setMarkedTail(p1, markedTail)
        let p1HasMarkedBefore = p1.hasMarkedText()
        let p1StorageBefore = storageString(p1)
        let p1BoundStaleBefore = p1State.bound == prefix && p1State.bound != p1StorageBefore
        let p1Returned = p1.commitPendingText()
        let p1HasMarkedAfter = p1.hasMarkedText()
        let p1StorageAfter = storageString(p1)
        let p1ModelAfter = p1.modelText

        // Production commitPendingText() when hasMarkedText() == false after a storage mutation.
        let p2State = SyncState()
        p2State.bound = prefix
        let p2 = SyncComposerFixture(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        configureView(p2, text: prefix)
        p2.onSyncText = { [weak p2] in
            MainActor.assumeIsolated {
                p2State.syncCount += 1
                if let p2 {
                    p2State.bound = p2.modelText
                }
            }
        }
        contentView.addSubview(p2)
        _ = window.makeFirstResponder(p2)
        if let storage = p2.textStorage {
            storage.beginEditing()
            storage.append(NSAttributedString(string: "尾部"))
            storage.endEditing()
        }
        let p2HasMarkedBefore = p2.hasMarkedText()
        let p2ModelBefore = p2.modelText
        let p2BoundStaleBefore = p2State.bound == prefix && p2State.bound != p2ModelBefore
        let p2Returned = p2.commitPendingText()
        let p2HasMarkedAfter = p2.hasMarkedText()
        let p2ModelAfter = p2.modelText

        // Production makePromptPreview tests.
        let aText = String(repeating: "中", count: 40) + "\n" + String(repeating: "文", count: 42)
        let aPreview = PromptPreviewFixture.makePromptPreview(aText)
        let aUnchanged = aPreview == aText && aPreview.count == 83 && !aPreview.contains("…")

        let bText = String(repeating: "中", count: 40) + " " + String(repeating: "文", count: 600)
        let bPreview = PromptPreviewFixture.makePromptPreview(bText)
        let bPreviewCount = bPreview.count
        let bLongEnough = bPreview.count >= 400 + 1
        let bEndsWithEllipsis = bPreview.hasSuffix("…")

        let cText = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 14)
        let cPreview = PromptPreviewFixture.makePromptPreview(cText)
        let cEndsWithEllipsis = cPreview.hasSuffix("…")
        let cBody = cEndsWithEllipsis ? String(cPreview.dropLast()) : cPreview
        let cBodyCount = cBody.count
        let cBodyIsPrefix = cText.hasPrefix(cBody)
        var cBoundaryIsWhitespace = false
        if cBodyIsPrefix, cBodyCount < cText.count {
            let boundary = cText.index(cText.startIndex, offsetBy: cBodyCount)
            cBoundaryIsWhitespace = cText[boundary].isWhitespace
        }
        let cRewoundToWordBoundary = cEndsWithEllipsis && cBodyCount >= 400 && cBodyCount < 600
            && cBodyIsPrefix && cBoundaryIsWhitespace

        let dLines = (1...10).map { "Line \($0)" }
        let dText = dLines.joined(separator: "\n")
        let dExpected = dLines.prefix(8).joined(separator: "\n") + "…"
        let dPreview = PromptPreviewFixture.makePromptPreview(dText)
        let dMatchesExpected = dPreview == dExpected

        let report: [String: Any] = [
            "c1HasMarked": c1HasMarked,
            "c1String": c1String,
            "c1DidChangeCount": c1DidChange,
            "c1BoundStale": c1BoundStale,
            "c2HadInputContext": c2HadContext,
            "c2MarkedBefore": c2MarkedBefore,
            "c2MarkedAfter": c2MarkedAfter,
            "c2DidChangeBefore": c2DidChangeBefore,
            "c2DidChangeAfter": c2DidChangeAfter,
            "p1ContextNonNil": p1ContextNonNil,
            "p1HasMarkedBefore": p1HasMarkedBefore,
            "p1StorageBefore": p1StorageBefore,
            "p1BoundStaleBefore": p1BoundStaleBefore,
            "p1Returned": p1Returned,
            "p1HasMarkedAfter": p1HasMarkedAfter,
            "p1StorageAfter": p1StorageAfter,
            "p1ModelAfter": p1ModelAfter,
            "p1SyncCount": p1State.syncCount,
            "p1BoundAfter": p1State.bound,
            "p2HasMarkedBefore": p2HasMarkedBefore,
            "p2ModelBefore": p2ModelBefore,
            "p2BoundStaleBefore": p2BoundStaleBefore,
            "p2Returned": p2Returned,
            "p2HasMarkedAfter": p2HasMarkedAfter,
            "p2ModelAfter": p2ModelAfter,
            "p2SyncCount": p2State.syncCount,
            "p2BoundAfter": p2State.bound,
            "aUnchanged": aUnchanged,
            "aPreviewCount": aPreview.count,
            "bPreviewCount": bPreviewCount,
            "bLongEnough": bLongEnough,
            "bEndsWithEllipsis": bEndsWithEllipsis,
            "cPreviewCount": cPreview.count,
            "cBodyCount": cBodyCount,
            "cEndsWithEllipsis": cEndsWithEllipsis,
            "cRewoundToWordBoundary": cRewoundToWordBoundary,
            "dPreview": dPreview,
            "dExpected": dExpected,
            "dMatchesExpected": dMatchesExpected,
            "windowVisible": window.isVisible,
            "appActive": NSApp.isActive,
        ]
        let data = try! JSONSerialization.data(withJSONObject: report)
        print(String(data: data, encoding: .utf8)!)
    }
}
'''


def run_harness(binary: Path) -> dict[str, object]:
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60, check=True)
    lines = [line for line in result.stdout.splitlines() if line.startswith("{")]
    if len(lines) != 1:
        raise RuntimeError(f"harness printed no JSON report: {result.stdout!r} {result.stderr!r}")
    return json.loads(lines[0])


def main() -> int:
    failures: list[str] = []

    def check(condition: bool, label: str, fail_detail: Optional[str] = None) -> None:
        if condition:
            print(f"PASS {label}")
        else:
            message = f"{label}; {fail_detail}" if fail_detail else label
            print(f"FAIL {message}")
            failures.append(message)

    static_checks = (
        (
            "ComposerNSTextView.commitPendingText() unmarks before discarding and syncs",
            verify_composer_nstext_view,
        ),
        (
            "ComposerController/Coordinator commit plumbing and onSyncText wiring",
            verify_composer_controller_and_coordinator,
        ),
        (
            "7 call-site files commit pending IME text before send/save/queue",
            verify_call_sites,
        ),
        (
            "UserMessageRow.promptPreview validates cached.source and uses makePromptPreview",
            verify_timeline_preview,
        ),
    )

    extracted: dict[str, str] = {}
    for label, verifier in static_checks:
        try:
            extracted[verifier.__name__] = verifier()
        except RuntimeError as exc:
            check(False, f"static: {label}", str(exc))
        else:
            check(True, f"static: {label}")

    if failures:
        print(f"{len(failures)} composer IME preview static checks failed.")
        return 1

    swift = (
        HARNESS.replace(
            "__COMMIT_PENDING_TEXT__", extracted["verify_composer_nstext_view"], 1
        ).replace("__MAKE_PROMPT_PREVIEW__", extracted["verify_timeline_preview"], 1)
    )

    with tempfile.TemporaryDirectory(prefix="tivano-composer-ime-preview-") as directory:
        source_path = Path(directory) / "harness.swift"
        binary = Path(directory) / "harness"
        source_path.write_text(swift, encoding="utf-8")
        compile_res = subprocess.run(
            ["xcrun", "swiftc", "-parse-as-library", str(source_path), "-o", str(binary)],
            capture_output=True,
            text=True,
            timeout=120,
        )
        if compile_res.returncode != 0:
            detail = (compile_res.stderr or compile_res.stdout).strip()
            raise RuntimeError(f"swiftc failed (exit {compile_res.returncode}):\n{detail}")
        report = run_harness(binary)

    prefix = "今天天气"
    marked_tail = "很好"
    combined = prefix + marked_tail
    appended = prefix + "尾部"

    # Negative control 1.
    check(
        bool(report["c1HasMarked"]),
        "control 1: plain NSTextView.setMarkedText leaves hasMarkedText() true",
    )
    check(
        int(report["c1DidChangeCount"]) == 0
        and bool(report["c1BoundStale"])
        and report["c1String"] == combined,
        "control 1: setMarkedText does not fire textDidChange and the bound string stays stale",
        (
            f"didChange={report['c1DidChangeCount']}, "
            f"string={report['c1String']!r}, boundStale={report['c1BoundStale']}"
        ),
    )

    # Negative control 2.
    check(
        bool(report["c2HadInputContext"])
        and bool(report["c2MarkedBefore"])
        and bool(report["c2MarkedAfter"]),
        "control 2: inputContext?.discardMarkedText() alone leaves hasMarkedText() true",
        (
            f"context={report['c2HadInputContext']}, markedBefore={report['c2MarkedBefore']}, "
            f"markedAfter={report['c2MarkedAfter']}"
        ),
    )
    check(
        int(report["c2DidChangeAfter"]) == int(report["c2DidChangeBefore"]),
        "control 2: discardMarkedText() alone does not fire textDidChange",
        f"{report['c2DidChangeBefore']} -> {report['c2DidChangeAfter']}",
    )

    # Production commitPendingText() with marked CJK tail.
    check(
        bool(report["p1ContextNonNil"])
        and bool(report["p1HasMarkedBefore"])
        and report["p1StorageBefore"] == combined
        and bool(report["p1BoundStaleBefore"]),
        "production commit setup: marked CJK tail in storage with a stale bound string",
        (
            f"context={report['p1ContextNonNil']}, markedBefore={report['p1HasMarkedBefore']}, "
            f"storageBefore={report['p1StorageBefore']!r}"
        ),
    )
    check(
        not bool(report["p1HasMarkedAfter"])
        and report["p1StorageAfter"] == combined
        and report["p1Returned"] == combined
        and report["p1ModelAfter"] == combined,
        "production commitPendingText(): clears hasMarkedText() and preserves the full string in storage",
        (
            f"markedAfter={report['p1HasMarkedAfter']}, storageAfter={report['p1StorageAfter']!r}, "
            f"returned={report['p1Returned']!r}"
        ),
    )
    check(
        int(report["p1SyncCount"]) == 1 and report["p1BoundAfter"] == combined,
        "production commitPendingText(): invokes onSyncText and syncs the bound string",
        f"syncs={report['p1SyncCount']}, bound={report['p1BoundAfter']!r}",
    )

    # Production commitPendingText() with hasMarkedText() == false after storage mutation.
    check(
        not bool(report["p2HasMarkedBefore"])
        and report["p2ModelBefore"] == appended
        and bool(report["p2BoundStaleBefore"]),
        "production commit setup 2: storage mutated without textDidChange leaves the bound string stale",
        (
            f"hasMarkedBefore={report['p2HasMarkedBefore']}, "
            f"modelBefore={report['p2ModelBefore']!r}"
        ),
    )
    check(
        int(report["p2SyncCount"]) == 1
        and report["p2BoundAfter"] == report["p2ModelAfter"] == report["p2Returned"] == appended
        and not bool(report["p2HasMarkedAfter"]),
        "production commitPendingText(): syncs even when hasMarkedText() is false",
        (
            f"syncs={report['p2SyncCount']}, bound={report['p2BoundAfter']!r}, "
            f"model={report['p2ModelAfter']!r}, returned={report['p2Returned']!r}"
        ),
    )

    # Production makePromptPreview tests.
    check(
        bool(report["aUnchanged"]),
        "makePromptPreview (a): 83-char 2-line Chinese text stays unchanged with no ellipsis",
        f"count={report['aPreviewCount']}",
    )
    check(
        bool(report["bLongEnough"])
        and int(report["bPreviewCount"]) >= 400 + 1
        and bool(report["bEndsWithEllipsis"]),
        "makePromptPreview (b): >600-char Chinese text with a space at char 40 does not rewind below the floor",
        f"count={report['bPreviewCount']}",
    )
    check(
        bool(report["cEndsWithEllipsis"]) and bool(report["cRewoundToWordBoundary"]),
        "makePromptPreview (c): English prose rewinds to a word boundary >= 400 and ends with ellipsis",
        (
            f"bodyCount={report['cBodyCount']}, previewCount={report['cPreviewCount']}, "
            f"endsWithEllipsis={report['cEndsWithEllipsis']}"
        ),
    )
    check(
        bool(report["dMatchesExpected"]) and report["dPreview"] == report["dExpected"],
        "makePromptPreview (d): 10-line text truncates to first 8 lines + ellipsis",
        f"preview={report['dPreview']!r}",
    )
    check(
        not bool(report["windowVisible"]) and not bool(report["appActive"]),
        "harness: no window visible, app never active",
    )

    if failures:
        print(f"{len(failures)} composer IME preview checks failed.")
        return 1
    print("composer IME preview checks passed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        sys.stdout.flush()
        traceback.print_exc()
        raise SystemExit(1)
