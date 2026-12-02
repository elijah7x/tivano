#!/usr/bin/env python3
"""Verify Claude --disallowedTools single-argument formatting and 2.1.333+ fake-peer launch check."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'

LIST_FLAGS = frozenset((
    '--disallowedTools',
    '--disallowed-tools',
    '--allowedTools',
    '--allowed-tools',
    '--tools',
))

CASES = (
    ([], '[]', []),
    (['Agent', 'Task'], '["--disallowedTools","Agent,Task"]', ['--disallowedTools', 'Agent,Task']),
    (
        ['Agent', 'Task', 'Bash', 'BashOutput', 'KillShell'],
        '["--disallowedTools","Agent,Task,Bash,BashOutput,KillShell"]',
        ['--disallowedTools', 'Agent,Task,Bash,BashOutput,KillShell'],
    ),
    (
        ['Bash', 'BashOutput', 'KillShell', 'Agent', 'Task'],
        '["--disallowedTools","Bash,BashOutput,KillShell,Agent,Task"]',
        ['--disallowedTools', 'Bash,BashOutput,KillShell,Agent,Task'],
    ),
)


def declaration(source, marker):
    pos = source.index(marker)
    start = source.rfind('\n', 0, pos) + 1
    opening = source.index('{', pos)
    depth, end = 1, opening + 1
    while depth and end < len(source):
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    if depth:
        raise SystemExit(f'ClaudeSession.swift: unterminated declaration for {marker!r}')
    return source[start:end] + '\n'


def fake_claude_check(argv):
    """Model Claude Code 2.1.333+ list-flag strictness without touching a real CLI."""
    index = 0
    total = len(argv)
    while index < total:
        arg = argv[index]
        if arg in LIST_FLAGS:
            values = []
            cursor = index + 1
            while cursor < total and not argv[cursor].startswith('--'):
                values.append(argv[cursor])
                cursor += 1
            if len(values) == 0:
                return False, f'{arg} missing non-option value before next --option or end'
            if len(values) >= 2:
                return False, f'{arg} given {len(values)} values {values!r}: stops the launch'
            if not values[0]:
                return False, f'{arg} given empty value'
            index = cursor
        else:
            index += 1
    return True, 'ok'


def fake_claude_accepts(argv):
    accepted, _ = fake_claude_check(argv)
    return accepted


def fail_all(failures):
    for failure in failures:
        print(f'FAIL: {failure}', file=sys.stderr)
    raise SystemExit(1)


def main():
    if sys.flags.optimize:
        raise SystemExit('run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled')
    if not CLAUDE_SESSION.is_file():
        raise SystemExit('FAIL: Tivano/Services/Providers/ClaudeSession.swift is missing')

    failures = []
    production = CLAUDE_SESSION.read_text(encoding='utf-8')

    marker = 'static func disallowedToolsArguments('
    marker_count = production.count(marker)
    if marker_count != 1:
        failures.append(f'ClaudeSession.swift: marker {marker!r} found {marker_count} times, expected 1')

    line_marker = 'nonisolated static func disallowedToolsArguments('
    line_count = production.count(line_marker)
    if marker_count == 1 and line_count != 1:
        failures.append(f'ClaudeSession.swift: marker {line_marker!r} found {line_count} times, expected 1')

    flag_literal = '"--disallowedTools"'
    flag_count = production.count(flag_literal)
    if flag_count != 1:
        failures.append(f'ClaudeSession.swift: literal {flag_literal} found {flag_count} times, expected 1')

    spread_pattern = '["--disallowedTools"] +'
    for swift_path in sorted((ROOT / 'Tivano').rglob('*.swift')):
        if spread_pattern in swift_path.read_text(encoding='utf-8'):
            failures.append(f'{swift_path.relative_to(ROOT)}: contains old multi-value pattern {spread_pattern!r}')

    # Negative control: ensure fake peer catches the pre-fix multi-value argv form.
    old_argv = ['--disallowedTools', 'Agent', 'Task', '--session-id', 'x']
    old_accepted, old_reason = fake_claude_check(old_argv)
    if old_accepted or fake_claude_accepts(old_argv) or 'stops the launch' not in old_reason:
        failures.append('negative control: fake peer no longer catches the multi-value form')

    if marker_count != 1 or line_count != 1:
        fail_all(failures)

    helper = declaration(production, line_marker)
    if not helper.lstrip().startswith(line_marker):
        failures.append('ClaudeSession.swift: extracted helper line does not start with nonisolated static func')
        fail_all(failures)

    main_swift = (
        'import Foundation\n\n'
        'enum Probe {\n'
        + helper
        + '}\n\n'
        'func run() throws {\n'
        '    let encoder = JSONEncoder()\n'
        '    let inputs: [[String]] = [\n'
        '        [],\n'
        '        ["Agent", "Task"],\n'
        '        ["Agent", "Task", "Bash", "BashOutput", "KillShell"],\n'
        '        ["Bash", "BashOutput", "KillShell", "Agent", "Task"],\n'
        '    ]\n'
        '    for tools in inputs {\n'
        '        let data = try encoder.encode(Probe.disallowedToolsArguments(tools))\n'
        '        print(String(decoding: data, as: UTF8.self))\n'
        '    }\n'
        '}\n\n'
        'do {\n'
        '    try run()\n'
        '} catch {\n'
        '    fputs("FAIL: \\(error)\\n", stderr)\n'
        '    exit(1)\n'
        '}\n'
    )

    deadline = time.monotonic() + 60.0
    produced_lists = []
    with tempfile.TemporaryDirectory(prefix='tivano-claude-launch-args-') as temp:
        directory = Path(temp)
        swift_file = directory / 'main.swift'
        binary = directory / 'probe'
        swift_file.write_text(main_swift, encoding='utf-8')

        compile_timeout = max(1.0, deadline - time.monotonic())
        try:
            compiled = subprocess.run(
                [
                    'xcrun', 'swiftc',
                    '-swift-version', '5',
                    '-module-cache-path', str(directory / 'module-cache'),
                    str(swift_file),
                    '-o', str(binary),
                ],
                capture_output=True,
                text=True,
                timeout=compile_timeout,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f'xcrun swiftc failed to finish within timeout: {error}')
            fail_all(failures)

        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f'xcrun swiftc exited {compiled.returncode}:\n{detail}')
            fail_all(failures)

        run_timeout = max(1.0, deadline - time.monotonic())
        try:
            ran = subprocess.run(
                [str(binary)],
                cwd=directory,
                env={
                    'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                    'HOME': str(directory),
                    'TMPDIR': str(directory),
                },
                capture_output=True,
                text=True,
                timeout=run_timeout,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f'probe run failed to finish within timeout: {error}')
            fail_all(failures)

        if ran.returncode != 0:
            detail = (ran.stderr or ran.stdout).strip()
            failures.append(f'probe exited {ran.returncode}:\n{detail}')
            fail_all(failures)

        lines = ran.stdout.splitlines()
        if len(lines) != len(CASES):
            failures.append(f'probe printed {len(lines)} lines, expected {len(CASES)}: {lines!r}')
        else:
            for (tools, expected_json, expected_list), raw_line in zip(CASES, lines):
                if raw_line != expected_json:
                    failures.append(f'Probe.disallowedToolsArguments({tools!r}) printed {raw_line!r}, expected {expected_json!r}')
                try:
                    parsed = json.loads(raw_line)
                except ValueError as error:
                    failures.append(f'Probe.disallowedToolsArguments({tools!r}) output is not valid JSON ({error}): {raw_line!r}')
                    continue
                if parsed != expected_list:
                    failures.append(f'Probe.disallowedToolsArguments({tools!r}) returned {parsed!r}, expected {expected_list!r}')
                produced_lists.append((tools, parsed))

    for tools, produced in produced_lists:
        for tail in (
            ['--session-id', '00000000-0000-0000-0000-000000000000'],
            ['--resume', 'abc'],
        ):
            argv = list(produced) + tail
            if not fake_claude_accepts(argv):
                _, reason = fake_claude_check(argv)
                failures.append(f'fake peer rejected {argv!r} (tools={tools!r}): {reason}')

    if failures:
        fail_all(failures)

    print('PASS: Claude --disallowedTools uses one comma-joined value across 4 tool-list shapes; fake peer accepted --session-id/--resume and rejected multi-value negative control.')


if __name__ == '__main__':
    main()
