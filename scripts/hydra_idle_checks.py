#!/usr/bin/env python3
"""Offline guard for agy ACP turn-timeout absence, output visibility, and Hydra's silent-head backstop.

agy's old headless print timeout was a whole-turn cap that killed a working head.
Under `agy acp`, `ACPSession` must not add a whole-turn timeout flag to
Antigravity's launch arguments or wrap `session/prompt` in a turn deadline, and
it must expose `lastOutputAt` from the child process for `.antigravity` so
HydraWatchdog can see liveness. Meanwhile, Hydra's watchdog must still stop a
completely silent Antigravity head at `abandonedAfter` (1800 s) even when edits
or a running tool make the stalled-head branch skip it.
"""
import os
from pathlib import Path
import re
import sys

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
ACP_AGY = ROOT / 'Tivano/Services/Providers/ACPSession+Antigravity.swift'
ACP_CAP = ROOT / 'Tivano/Services/Providers/ACPCapabilities.swift'
HYDRA = ROOT / 'Tivano/App/AppModel+Hydra.swift'


def block_body_at(text, start, search_from):
    opening = text.find('{', search_from)
    if opening < 0:
        return None
    depth = 0
    in_string = False
    in_line_comment = False
    block_comment_depth = 0
    index = opening
    length = len(text)
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if ch == '\\':
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            index += 2
            continue
        if ch == '"':
            in_string = True
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    return None


def function_body(text, marker):
    if text.count(marker) != 1:
        return None
    start = text.find(marker)
    search_from = start + len(marker) - (1 if marker.endswith('{') else 0)
    return block_body_at(text, start, search_from)


def func_body(text, signature, static=False):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?' + (r'static\s+' if static else '') + r'func\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        return None
    match = matches[0]
    search_from = match.end() - (1 if signature.endswith('{') else 0)
    return block_body_at(text, match.start(), search_from)


def main():
    failures = []
    for path in (ACP, HYDRA):
        if not path.is_file():
            failures.append(f'{path.relative_to(ROOT)} is missing')
    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1

    acp = ACP.read_text(encoding='utf-8')
    acp_agy = ACP_AGY.read_text(encoding='utf-8') if ACP_AGY.is_file() else ''
    acp_all = acp + ('\n' + acp_agy if acp_agy else '')
    hydra = HYDRA.read_text(encoding='utf-8')

    launch_body = func_body(acp, 'launchArguments(logFileURL: URL?) -> [String]')
    if launch_body is None:
        failures.append('could not extract ACPSession.launchArguments(logFileURL:); update the extraction marker')
    else:
        case_matches = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:]*:|default\s*:)', launch_body))
        agy_branch = None
        for idx, match in enumerate(case_matches):
            if match.group(0).strip() == 'case .antigravity:':
                end = case_matches[idx + 1].start() if idx + 1 < len(case_matches) else launch_body.rfind('}')
                agy_branch = launch_body[match.start():end]
                break
        if agy_branch is None:
            failures.append('could not extract .antigravity branch in ACPSession.launchArguments(logFileURL:)')
        else:
            agy_launch = func_body(acp_all, 'antigravityLaunchArguments(logFileURL: URL?) -> [String]') or ''
            if 'antigravityLaunchArguments(logFileURL: logFileURL)' not in agy_branch or not agy_launch:
                failures.append('ACPSession .antigravity launchArguments must delegate to antigravityLaunchArguments(logFileURL:)')
            if '"acp"' not in agy_launch or '"--add-dir"' not in agy_launch:
                failures.append('ACPSession .antigravity launchArguments must launch `acp --add-dir`')
            if re.search(r'"--[a-z-]*timeout', agy_launch):
                failures.append('ACPSession .antigravity launchArguments must not pass a whole-turn timeout flag')
    if '"--print-timeout"' in acp_all:
        failures.append('ACPSession must not pass `--print-timeout`')

    last_output = function_body(acp, 'var lastOutputAt: Date?')
    if last_output is None:
        failures.append('could not extract ACPSession.lastOutputAt; update the extraction marker')
    else:
        if 'configuration.provider == .antigravity' not in last_output or 'process?.lastOutputAt' not in last_output:
            failures.append('ACPSession.lastOutputAt must expose process?.lastOutputAt for .antigravity so HydraWatchdog sees output')

    send_body = func_body(acp, 'send(_ input: TurnInput) async throws')
    if send_body is None:
        failures.append('could not extract ACPSession.send(_:); update the extraction marker')
    else:
        if 'connection.request("session/prompt"' not in send_body:
            failures.append('ACPSession.send(_:) must invoke connection.request("session/prompt", ...) directly without a whole-turn deadline')
        if 'deadlineRequest(connection, "session/prompt"' in send_body:
            failures.append('ACPSession.send(_:) must not wrap session/prompt in deadlineRequest')

    if not re.search(r'static\s+let\s+abandonedAfter\s*:\s*TimeInterval\s*=\s*1800\b', hydra):
        failures.append('HydraWatchdog must declare abandonedAfter as 1800 seconds')

    body = function_body(hydra, 'private func watchHydraHeads()')
    if body is None:
        failures.append('could not extract watchHydraHeads(); update the extraction marker')
    else:
        markers = {
            'abandoned': 'if head.provider == .antigravity, idle >= HydraWatchdog.abandonedAfter',
            'running tool skip': 'if hasRunningTool {',
            'no-edit stall condition': 'headRuntime.hydraEditCount == 0',
        }
        positions = {}
        for name, marker in markers.items():
            position = body.find(marker)
            positions[name] = position
            if position < 0:
                failures.append(f'watchHydraHeads() is missing the {name} marker: {marker}')
        if positions['abandoned'] >= 0:
            for name in ('running tool skip', 'no-edit stall condition'):
                if positions[name] >= 0 and positions['abandoned'] > positions[name]:
                    failures.append(f'the abandonedAfter check must appear before the {name}')

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: agy ACP has no whole-turn cap, exposes lastOutputAt, and Hydra stops silent heads before its running-tool/edit skips')
    return 0


if __name__ == '__main__':
    sys.exit(main())
