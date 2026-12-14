#!/usr/bin/env python3
"""Offline static checks for which composer takes the keyboard when a chat column is shown.

A recycled column (`ThreadColumns.Coordinator.recycle`) takes its new thread in the same
update that shows it. The timeline's `.id(runtime.threadID)` keys the whole stack item, so
that update builds a new chat box. SwiftUI also hands the box being replaced the new thread
before removing it, so both boxes see `isShown` flip for the same thread. When the outgoing
box took the keyboard, the new box took it again from its `makeNSView` task: two
input-method activations per recycled switch (Thor diagnostic, 56 of 56 recycles: the new
box is always built before the outgoing box's reaction runs).

Enforces three invariants:
1. `ChatColumnVisibility` keeps a weak, `@ObservationIgnored` `keyboardOwner`;
   `claimKeyboard(_:)` never writes the shared `alwaysShown`, and `ownsKeyboard(_:)` answers
   identity with the owner, or true once no owner is left.
2. `ComposerTextView.makeNSView` claims the column's keyboard for its controller when
   `takesFocusOnAppear`; no other place claims it (in particular not `updateNSView`, which
   runs once more on the box being replaced).
3. `ComposerView`'s `ColumnVisibilityReaction` focuses the box only when
   `columnVisibility.ownsKeyboard(controller)`, and every `controller.focus()` in that
   reaction is behind that guard.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

VISIBILITY = 'Tivano/UI/Common/ChatColumnVisibility.swift'
COMPOSER_TEXT_VIEW = 'Tivano/App/Views/Composer/ComposerTextView.swift'
COMPOSER_VIEW = 'Tivano/App/Views/Composer/ComposerView.swift'


def strip_comments(source: str) -> str:
    """Blank `//` and `/* */` comments (keeping newlines); string literals stay as they are."""
    out: list[str] = []
    i = 0
    n = len(source)
    in_string = False
    while i < n:
        ch = source[i]
        if in_string:
            out.append(ch)
            if ch == '\\' and i + 1 < n:
                out.append(source[i + 1])
                i += 2
                continue
            if ch == '"' or ch == '\n':
                in_string = False
            i += 1
            continue
        two = source[i:i + 2]
        if two == '//':
            while i < n and source[i] != '\n':
                out.append(' ')
                i += 1
            continue
        if two == '/*':
            depth = 1
            out.extend('  ')
            i += 2
            while i < n and depth > 0:
                pair = source[i:i + 2]
                if pair == '/*':
                    depth += 1
                    out.extend('  ')
                    i += 2
                elif pair == '*/':
                    depth -= 1
                    out.extend('  ')
                    i += 2
                else:
                    out.append('\n' if source[i] == '\n' else ' ')
                    i += 1
            continue
        if ch == '"':
            in_string = True
        out.append(ch)
        i += 1
    return ''.join(out)


def read_swift(rel: str, failures: list[str]) -> str | None:
    path = ROOT / rel
    if not path.is_file():
        failures.append(f'{rel}: file not found')
        return None
    return strip_comments(path.read_text(encoding='utf-8'))


def block_after(code: str, pattern: str, label: str, rel: str, failures: list[str]) -> str | None:
    """The brace-balanced block that opens at the first `{` after `pattern`."""
    matches = list(re.finditer(pattern, code))
    if len(matches) != 1:
        failures.append(f'{rel}: expected exactly one {label}, found {len(matches)}')
        return None
    start = code.find('{', matches[0].end())
    if start < 0:
        failures.append(f'{rel}: {label} has no body')
        return None
    depth = 0
    for index in range(start, len(code)):
        if code[index] == '{':
            depth += 1
        elif code[index] == '}':
            depth -= 1
            if depth == 0:
                return code[start:index + 1]
    failures.append(f'{rel}: {label} body is not closed')
    return None


def check_visibility(failures: list[str]) -> None:
    code = read_swift(VISIBILITY, failures)
    if code is None:
        return
    body = block_after(code, r'\bfinal\s+class\s+ChatColumnVisibility\b', 'ChatColumnVisibility class', VISIBILITY, failures)
    if body is None:
        return
    if not re.search(r'@ObservationIgnored\s+(?:private\s+)?weak\s+var\s+keyboardOwner\s*:\s*AnyObject\?', body):
        failures.append(f'{VISIBILITY}: ChatColumnVisibility must keep `@ObservationIgnored weak var keyboardOwner: AnyObject?` '
                        '(observed, a claim would re-evaluate every view that reads visibility; strong, a gone box would keep it)')
    claim = block_after(body, r'\bfunc\s+claimKeyboard\s*\(\s*_\s+owner\s*:\s*AnyObject\s*\)', 'claimKeyboard(_:)', VISIBILITY, failures)
    if claim is not None:
        guard = re.search(r'\bguard\s+self\s*!==\s*Self\.alwaysShown\s+else\s*\{\s*return\s*\}', claim)
        assign = re.search(r'\bkeyboardOwner\s*=\s*owner\b', claim)
        if guard is None or assign is None or guard.start() > assign.start():
            failures.append(f'{VISIBILITY}: claimKeyboard(_:) must return for `alwaysShown` before storing the owner')
    owns = block_after(body, r'\bfunc\s+ownsKeyboard\s*\(\s*_\s+owner\s*:\s*AnyObject\s*\)\s*->\s*Bool', 'ownsKeyboard(_:)', VISIBILITY, failures)
    if owns is not None:
        if not re.search(r'\$0\s*===\s*owner', owns) or not re.search(r'\?\?\s*true\b', owns):
            failures.append(f'{VISIBILITY}: ownsKeyboard(_:) must compare the owner by identity and answer true when none is left')


def check_composer_text_view(failures: list[str]) -> None:
    code = read_swift(COMPOSER_TEXT_VIEW, failures)
    if code is None:
        return
    claims = list(re.finditer(r'\bclaimKeyboard\s*\(', code))
    if len(claims) != 1:
        failures.append(f'{COMPOSER_TEXT_VIEW}: expected exactly one claimKeyboard( call, found {len(claims)} '
                        '(only makeNSView may claim the column keyboard)')
        return
    make = block_after(code, r'\bfunc\s+makeNSView\s*\(\s*context\s*:\s*Context\s*\)\s*->\s*NSScrollView', 'ComposerTextView.makeNSView', COMPOSER_TEXT_VIEW, failures)
    if make is None:
        return
    if not re.search(r'\bif\s+takesFocusOnAppear\s*\{\s*context\.environment\.chatColumnVisibility\.claimKeyboard\(\s*controller\s*\)\s*\}', make):
        failures.append(f'{COMPOSER_TEXT_VIEW}: makeNSView must claim the column keyboard with '
                        '`if takesFocusOnAppear {{ context.environment.chatColumnVisibility.claimKeyboard(controller) }}`')
    assign = re.search(r'\bcontroller\.textView\s*=\s*textView\b', make)
    claim = re.search(r'\bclaimKeyboard\s*\(', make)
    if assign is None or claim is None or claim.start() < assign.start():
        failures.append(f'{COMPOSER_TEXT_VIEW}: makeNSView must claim the keyboard after `controller.textView = textView`')


def check_composer(failures: list[str]) -> None:
    code = read_swift(COMPOSER_VIEW, failures)
    if code is None:
        return
    uses = list(re.finditer(r'\.modifier\(\s*ColumnVisibilityReaction\(\s*visibility\s*:\s*columnVisibility\s*\)', code))
    if len(uses) != 1:
        failures.append(f'{COMPOSER_VIEW}: expected exactly one ColumnVisibilityReaction use, found {len(uses)}')
        return
    reaction = block_after(code[uses[0].start():], r'ColumnVisibilityReaction\(\s*visibility\s*:\s*columnVisibility\s*\)',
                           'ColumnVisibilityReaction closure', COMPOSER_VIEW, failures)
    if reaction is None:
        return
    focuses = list(re.finditer(r'\bcontroller\.focus\(\s*\)', reaction))
    if not focuses:
        failures.append(f'{COMPOSER_VIEW}: the ColumnVisibilityReaction closure no longer focuses the box; '
                        'a column shown again must still take the keyboard back')
        return
    for focus in focuses:
        line_start = reaction.rfind('\n', 0, focus.start()) + 1
        guard_line = reaction[line_start:focus.start()]
        if not re.search(r'\bcolumnVisibility\.ownsKeyboard\(\s*controller\s*\)', guard_line):
            failures.append(f'{COMPOSER_VIEW}: ColumnVisibilityReaction focuses the box without '
                            '`columnVisibility.ownsKeyboard(controller)` on the same condition; a recycled '
                            "column's outgoing box would take the keyboard")


def main() -> int:
    failures: list[str] = []
    check_visibility(failures)
    check_composer_text_view(failures)
    check_composer(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print('PASS: column_focus_checks (weak unobserved keyboard owner on ChatColumnVisibility, claimed only in '
          'ComposerTextView.makeNSView; reveal focus only for the owning box)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
