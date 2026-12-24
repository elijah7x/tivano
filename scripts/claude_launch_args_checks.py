#!/usr/bin/env python3
"""Verify Claude --disallowedTools formatting, 2.1.333+ fake-peer launch rules, and coordinator launch lock."""
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'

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
    count = source.count(marker)
    if count != 1:
        raise SystemExit(f'ClaudeSession.swift: marker {marker!r} found {count} times, expected 1')
    pos = source.index(marker)
    start = source.rfind('\n', 0, pos) + 1
    opening = source.index('{', pos)
    depth = 0
    in_string = False
    raw_hashes = 0
    in_line_comment = False
    block_comment = 0
    index = opening
    length = len(source)
    while index < length:
        ch = source[index]
        nxt = source[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment > 0:
            if ch == '/' and nxt == '*':
                block_comment += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if raw_hashes == 0 and ch == '\\':
                index += 2
                continue
            if ch == '"':
                if raw_hashes == 0:
                    in_string = False
                    index += 1
                    continue
                if source[index + 1:index + 1 + raw_hashes] == '#' * raw_hashes:
                    in_string = False
                    index += 1 + raw_hashes
                    raw_hashes = 0
                    continue
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment = 1
            index += 2
            continue
        if ch == '#':
            cursor = index
            while cursor < length and source[cursor] == '#':
                cursor += 1
            if cursor < length and source[cursor] == '"':
                in_string = True
                raw_hashes = cursor - index
                index = cursor + 1
                continue
        if ch == '"':
            in_string = True
            raw_hashes = 0
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return source[start:index + 1] + '\n'
        index += 1
    raise SystemExit(f'ClaudeSession.swift: unterminated declaration for {marker!r}')


def extract_line(source, marker):
    matches = [line for line in source.splitlines() if marker in line]
    if len(matches) != 1:
        raise SystemExit(f'ClaudeSession.swift: line marker {marker!r} found {len(matches)} times, expected 1')
    return matches[0] + '\n'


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
    for required_file in (CLAUDE_SESSION, JSON_VALUE):
        if not required_file.is_file():
            raise SystemExit(f'FAIL: {required_file.relative_to(ROOT)} is missing')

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

    # Static guards for coordinator cleanup, loopback NO_PROXY, and permission denial.
    for required_snippet in (
        'WorkspaceToolServer.mergingLoopbackNoProxy(',
        'removeCoordinatorMCPConfig()',
        'if configuration.coordinator != nil {',
    ):
        if required_snippet not in production:
            failures.append(f'ClaudeSession.swift: missing {required_snippet!r}')

    # Negative control: ensure fake peer catches the pre-fix multi-value argv form.
    old_argv = ['--disallowedTools', 'Agent', 'Task', '--session-id', 'x']
    old_accepted, old_reason = fake_claude_check(old_argv)
    if old_accepted or fake_claude_accepts(old_argv) or 'stops the launch' not in old_reason:
        failures.append('negative control: fake peer no longer catches the multi-value form')

    if marker_count != 1 or line_count != 1:
        fail_all(failures)

    extracted_probe = (
        declaration(production, line_marker)
        + extract_line(production, 'nonisolated static let coordinatorTools =')
        + extract_line(production, 'nonisolated static let coordinatorAllowedTools =')
        + declaration(production, 'nonisolated static func coordinatorMCPConfigJSON(')
        + declaration(production, 'nonisolated static func writeCoordinatorMCPConfig(')
        + declaration(production, 'nonisolated static func buildLaunchArguments(')
    )

    main_swift = (
        'import Foundation\n\n'
        'enum Probe {\n'
        + extracted_probe
        + '}\n\n'
        '@main\n'
        'struct LaunchArgsProbe {\n'
        '    static func main() {\n'
        '        do {\n'
        '            try run()\n'
        '        } catch {\n'
        '            fputs("FAIL: \\(error)\\n", stderr)\n'
        '            exit(1)\n'
        '        }\n'
        '    }\n\n'
        '    static func run() throws {\n'
        '        let encoder = JSONEncoder()\n'
        '        let inputs: [[String]] = [\n'
        '            [],\n'
        '            ["Agent", "Task"],\n'
        '            ["Agent", "Task", "Bash", "BashOutput", "KillShell"],\n'
        '            ["Bash", "BashOutput", "KillShell", "Agent", "Task"],\n'
        '        ]\n'
        '        for tools in inputs {\n'
        '            let data = try encoder.encode(Probe.disallowedToolsArguments(tools))\n'
        '            print(String(decoding: data, as: UTF8.self))\n'
        '        }\n'
        '        let tempDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)\n'
        '        let secretToken = "deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567"\n'
        '        let endpoint = URL(string: "http://127.0.0.1:47911/mcp")!\n'
        '        let cfgURL = try Probe.writeCoordinatorMCPConfig(endpoint: endpoint, token: secretToken, in: tempDir)\n'
        '        let attrs = try FileManager.default.attributesOfItem(atPath: cfgURL.path)\n'
        '        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1\n'
        '        let cfgText = try String(contentsOf: cfgURL, encoding: .utf8)\n'
        '        let coordArgs = Probe.buildLaunchArguments(\n'
        '            id: "coord-session-1",\n'
        '            permissionMode: "bypassPermissions",\n'
        '            model: "claude-opus-4-6",\n'
        '            effort: "high",\n'
        '            fastMode: false,\n'
        '            userMCPConfigPath: "/tmp/user-mcp-should-not-appear.json",\n'
        '            coordinatorMCPConfigPath: cfgURL.path,\n'
        '            coordinatorPrompt: "COORDINATOR_PROMPT_ONLY",\n'
        '            supportsSystemPromptSnapshot: true,\n'
        '            hydraPolicy: "HYDRA_POLICY_FORBIDDEN",\n'
        '            appendSystemPrompt: nil,\n'
        '            workingDirectory: "/tmp/ws-root",\n'
        '            additionalDirectories: ["/tmp/shop-api", "/tmp/shop-app"],\n'
        '            deniesShell: true,\n'
        '            isEphemeral: false,\n'
        '            resumeID: nil,\n'
        '            resumeAt: nil,\n'
        '            forkSession: false\n'
        '        )\n'
        '        let normalArgs = Probe.buildLaunchArguments(\n'
        '            id: "normal-session-1",\n'
        '            permissionMode: "bypassPermissions",\n'
        '            model: "claude-opus-4-6",\n'
        '            effort: nil,\n'
        '            fastMode: false,\n'
        '            userMCPConfigPath: "/tmp/user-mcp.json",\n'
        '            coordinatorMCPConfigPath: nil,\n'
        '            coordinatorPrompt: nil,\n'
        '            supportsSystemPromptSnapshot: false,\n'
        '            hydraPolicy: "HYDRA_POLICY_OK",\n'
        '            appendSystemPrompt: nil,\n'
        '            workingDirectory: "/tmp/ws-root",\n'
        '            additionalDirectories: [],\n'
        '            deniesShell: false,\n'
        '            isEphemeral: false,\n'
        '            resumeID: nil,\n'
        '            resumeAt: nil,\n'
        '            forkSession: false\n'
        '        )\n'
        '        let summary: JSONValue = [\n'
        '            "coordArgs": .array(coordArgs.map(JSONValue.string)),\n'
        '            "normalArgs": .array(normalArgs.map(JSONValue.string)),\n'
        '            "configPath": .string(cfgURL.path),\n'
        '            "configMode": .int(mode & 0o777),\n'
        '            "configJSON": JSONValue.parse(cfgText) ?? .null,\n'
        '        ]\n'
        '        print(summary.compactString)\n'
        '    }\n'
        '}\n'
    )

    deadline = time.monotonic() + 60.0
    produced_lists = []
    coord_summary = None
    with tempfile.TemporaryDirectory(prefix='tivano-claude-launch-args-') as temp:
        directory = Path(temp)
        swift_file = directory / 'Main.swift'
        binary = directory / 'probe'
        swift_file.write_text(main_swift, encoding='utf-8')

        compile_timeout = max(1.0, deadline - time.monotonic())
        try:
            swiftc = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
            sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
            arch = platform.machine().strip()
            compiled = subprocess.run(
                [
                    swiftc,
                    '-swift-version', '6',
                    '-enable-upcoming-feature', 'InferIsolatedConformances',
                    '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
                    '-parse-as-library',
                    '-sdk', sdk,
                    '-target', f'{arch}-apple-macosx15.0',
                    '-module-cache-path', str(directory / 'module-cache'),
                    str(JSON_VALUE),
                    str(swift_file),
                    '-o', str(binary),
                ],
                capture_output=True,
                text=True,
                timeout=compile_timeout,
            )
        except (OSError, subprocess.SubprocessError) as error:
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
        if len(lines) != len(CASES) + 1:
            failures.append(f'probe printed {len(lines)} lines, expected {len(CASES) + 1}: {lines!r}')
        else:
            for (tools, expected_json, expected_list), raw_line in zip(CASES, lines[:len(CASES)]):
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
            try:
                coord_summary = json.loads(lines[-1])
            except ValueError as error:
                failures.append(f'coordinator probe summary is not valid JSON ({error}): {lines[-1]!r}')

    for tools, produced in produced_lists:
        for tail in (
            ['--session-id', '00000000-0000-0000-0000-000000000000'],
            ['--resume', 'abc'],
        ):
            argv = list(produced) + tail
            if not fake_claude_accepts(argv):
                _, reason = fake_claude_check(argv)
                failures.append(f'fake peer rejected {argv!r} (tools={tools!r}): {reason}')

    if coord_summary is not None:
        coord_args = coord_summary['coordArgs']
        normal_args = coord_summary['normalArgs']
        cfg_path = coord_summary['configPath']
        cfg_mode = coord_summary['configMode']
        cfg_json = coord_summary['configJSON']
        secret_token = 'deadbeef0123456789abcdef0123456789abcdef0123456789abcdef01234567'

        def flag_value(argv, flag):
            if flag not in argv:
                return None
            idx = argv.index(flag)
            return argv[idx + 1] if idx + 1 < len(argv) else None

        if not fake_claude_accepts(coord_args):
            _, reason = fake_claude_check(coord_args)
            failures.append(f'fake peer rejected coordinator argv: {reason}')
        if flag_value(coord_args, '--tools') != 'Read,Grep,Glob,WebSearch,WebFetch':
            failures.append(f'coordinator --tools mismatch: {flag_value(coord_args, "--tools")!r}')
        if flag_value(coord_args, '--allowedTools') != 'mcp__tivano,Read,Grep,Glob,WebSearch,WebFetch':
            failures.append(f'coordinator --allowedTools mismatch: {flag_value(coord_args, "--allowedTools")!r}')
        if flag_value(coord_args, '--mcp-config') != cfg_path:
            failures.append(f'coordinator --mcp-config must point to temp file {cfg_path!r}, got {flag_value(coord_args, "--mcp-config")!r}')
        if '--strict-mcp-config' not in coord_args:
            failures.append('coordinator argv missing --strict-mcp-config')
        if any('user-mcp-should-not-appear' in item for item in coord_args):
            failures.append('coordinator argv leaked user MCP config')
        if any(secret_token in item for item in coord_args):
            failures.append('coordinator bearer token leaked into argv')
        if '--allow-dangerously-skip-permissions' in coord_args:
            failures.append('coordinator argv must not include --allow-dangerously-skip-permissions')
        if flag_value(coord_args, '--permission-mode') != 'default':
            failures.append(f'coordinator --permission-mode must be default, got {flag_value(coord_args, "--permission-mode")!r}')
        appended = flag_value(coord_args, '--append-system-prompt') or ''
        if 'COORDINATOR_PROMPT_ONLY' not in appended or 'HYDRA_POLICY_FORBIDDEN' in appended:
            failures.append(f'coordinator --append-system-prompt mismatch: {appended!r}')
        if cfg_mode != 0o600:
            failures.append(f'coordinator MCP config file permissions must be 0600, got {oct(cfg_mode)}')
        expected_cfg = {
            'mcpServers': {
                'tivano': {
                    'type': 'http',
                    'url': 'http://127.0.0.1:47911/mcp',
                    'headers': {'Authorization': 'Bearer ' + secret_token},
                }
            }
        }
        if cfg_json != expected_cfg:
            failures.append(f'coordinator MCP config JSON mismatch: {cfg_json!r}')

        # Non-coordinator baseline remains unchanged.
        if '--allow-dangerously-skip-permissions' not in normal_args:
            failures.append('normal argv missing --allow-dangerously-skip-permissions')
        if flag_value(normal_args, '--mcp-config') != '/tmp/user-mcp.json':
            failures.append('normal argv missing user --mcp-config')
        if flag_value(normal_args, '--disallowedTools') != 'Agent,Task':
            failures.append('normal Hydra argv missing --disallowedTools Agent,Task')

    if failures:
        fail_all(failures)

    print('PASS: Claude --disallowedTools formatting and coordinator launch lock (0600 MCP config, tools/allowedTools lists, no token in argv, no skip-permissions, default mode) passed.')


if __name__ == '__main__':
    main()
