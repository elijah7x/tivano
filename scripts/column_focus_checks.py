#!/usr/bin/env python3
"""Offline static checks for which composer takes the keyboard when a chat column is shown.

A recycled column (`ThreadColumns.Coordinator.recycle`) takes its new thread in the same
update that shows it. That update rebuilds the column's chat box for the new thread (the
timeline's `.id(runtime.threadID)` keys the whole stack item). The box built for the old
thread still sees `isShown` flip on its way out. When it took the keyboard, the switch paid
two input-method activations, and keys typed before the new box focused itself could reach
the old thread's draft.

Enforces three invariants:
1. `ChatColumnVisibility` carries the column's thread as an `@ObservationIgnored`
   `threadID` and answers `holds(_:)`; `nil` (outside a hosted column) holds every thread.
2. `ThreadColumns` sets that thread when it builds a column (`ColumnHostState.init` passes
   `threadID: runtime.threadID`) and when it recycles one (`state.visibility.threadID = id`
   right after `state.runtime = ...`).
3. `ComposerView`'s `ColumnVisibilityReaction` focuses the box only when
   `columnVisibility.holds(runtime.threadID)`, and every `controller.focus()` in that
   reaction is behind that guard.
"""
from __future__ import annotations

from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

VISIBILITY = 'Tivano/UI/Common/ChatColumnVisibility.swift'
ROOT_VIEW = 'Tivano/App/Views/RootView.swift'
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
    if not re.search(r'@ObservationIgnored\s+var\s+threadID\s*:\s*UUID\?', body):
        failures.append(f'{VISIBILITY}: ChatColumnVisibility must declare `@ObservationIgnored var threadID: UUID?` '
                        '(observed, a recycle would re-evaluate every view that reads visibility)')
    holds = block_after(body, r'\bfunc\s+holds\s*\(\s*_\s+threadID\s*:\s*UUID\s*\)\s*->\s*Bool', 'holds(_:)', VISIBILITY, failures)
    if holds is not None:
        if not re.search(r'\$0\s*==\s*threadID', holds) or not re.search(r'\?\?\s*true\b', holds):
            failures.append(f'{VISIBILITY}: holds(_:) must compare the column thread with the given one '
                            'and answer true when the column has none')
    init = block_after(body, r'\binit\s*\(\s*isShown\s*:\s*Bool\s*,\s*threadID\s*:\s*UUID\?\s*=\s*nil\s*\)', 'init(isShown:threadID:)', VISIBILITY, failures)
    if init is not None and not re.search(r'self\.threadID\s*=\s*threadID', init):
        failures.append(f'{VISIBILITY}: init(isShown:threadID:) must store threadID')


def check_root_view(failures: list[str]) -> None:
    code = read_swift(ROOT_VIEW, failures)
    if code is None:
        return
    recycle = block_after(code, r'\bprivate\s+func\s+recycle\s*\(\s*from\s+victimID\s*:', 'recycle(from:to:...)', ROOT_VIEW, failures)
    if recycle is not None:
        runtime_set = re.search(r'\bstate\.runtime\s*=\s*model\.runtime\(\s*for\s*:\s*id\s*\)', recycle)
        thread_set = re.search(r'\bstate\.visibility\.threadID\s*=\s*id\b', recycle)
        shown_set = re.search(r'\bstate\.isShown\s*=', recycle)
        if runtime_set is None or thread_set is None:
            failures.append(f'{ROOT_VIEW}: recycle must set `state.visibility.threadID = id` along with '
                            '`state.runtime = model.runtime(for: id)`')
        elif shown_set is None or not (runtime_set.start() < thread_set.start() < shown_set.start()):
            failures.append(f'{ROOT_VIEW}: recycle must set the column thread after its runtime and before `state.isShown`')
    host = block_after(code, r'\bfinal\s+class\s+ColumnHostState\b', 'ColumnHostState class', ROOT_VIEW, failures)
    if host is not None and not re.search(
            r'ChatColumnVisibility\(\s*isShown\s*:\s*isShown\s*,\s*threadID\s*:\s*runtime\.threadID\s*\)', host):
        failures.append(f'{ROOT_VIEW}: ColumnHostState.init must build its visibility with '
                        '`threadID: runtime.threadID`')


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
        if not re.search(r'\bcolumnVisibility\.holds\(\s*runtime\.threadID\s*\)', guard_line):
            failures.append(f'{COMPOSER_VIEW}: ColumnVisibilityReaction focuses the box without '
                            '`columnVisibility.holds(runtime.threadID)` on the same condition; a recycled '
                            "column's outgoing box would take the keyboard")


def main() -> int:
    failures: list[str] = []
    check_visibility(failures)
    check_root_view(failures)
    check_composer(failures)

    if failures:
        for failure in failures:
            print('FAIL: ' + failure, file=sys.stderr)
        return 1

    print('PASS: column_focus_checks (column thread on ChatColumnVisibility, set on build and recycle; '
          'reveal focus only for the box built for that thread)')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
