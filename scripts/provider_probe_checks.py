#!/usr/bin/env python3
"""Offline checks for provider probes, stale settings paths and Z.ai quota refresh.

1. Compiles Tivano/Services/MCP/MCPProviderConfig.swift and MCPServerSnapshot.swift
   (with JSONValue.swift and isolated temp-directory shims) and verifies
   `copilotProbeArguments()` never emits `--additional-mcp-config`, creates no session
   config file, disables every user server from `~/.copilot/mcp-config.json`, and
   appends `--disable-builtin-mcps`, while `copilotArguments()`, `opencodeEnvironment()`,
   and `claudeConfigPath()` keep chat-session behavior unchanged from `MCPServerSnapshot`.
2. Verifies from sources that `CopilotSession` probes (`listModels`, `authStatus`,
   `readPlanLimits`) connect with `attachesMCPServers: false` while `start()` keeps
   the default `true`.
3. Verifies from sources that `ProviderRegistry` gates `opencodeEnvironment()` with
   `includesMCP`, probe callers pass `includesMCP: false`, and session launches keep
   MCP enabled.
4. Verifies `ProviderRegistry.refreshEverything()` excludes `.tivanoCode` from its
   `refreshPlanLimits` loop so Z.ai plan limits are not forced twice.
5. Verifies no Swift file under `Tivano/` still references stale
   `Provider management › Z.ai` or `Provider management › DeepSeek` paths.

No network, Keychain, real HOME or user data is touched.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import re
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MCP_CONFIG = ROOT / 'Tivano/Services/MCP/MCPProviderConfig.swift'
MCP_SNAPSHOT = ROOT / 'Tivano/Services/MCP/MCPServerSnapshot.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
COPILOT_SESSION = ROOT / 'Tivano/Services/Providers/CopilotSession.swift'
PROVIDER_REGISTRY = ROOT / 'Tivano/Services/Providers/ProviderRegistry.swift'
THREAD_RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'

ZCODE_SETTINGS_COPY = (
    'ZCode signs in with your GLM Coding Plan key. '
    'Add it to the Z.ai endpoint in Settings › Provider management › Tivano Code.'
)
DSH_SETTINGS_COPY = (
    'DeepSeek Harness needs a signed-in DeepSeek account or a DeepSeek API key. '
    'Sign in with the DeepSeek Harness app, or add a key to the DeepSeek endpoint '
    'in Settings › Provider management › Tivano Code.'
)
STALE_ZAI_PATH = 'Provider management › Z.ai'
STALE_DEEPSEEK_RE = re.compile(r'Provider management › DeepSeek(?!\s+Harness)')

SHIMS_SWIFT = r'''import Foundation

struct MCPResolvedServer: Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    var command: String?
    var args: [String] = []
    var env: [String: String] = [:]
    var url: String?
    var headers: [String: String] = [:]
    var oauthUpstream: String?

    var isRemote: Bool { url != nil }
}

enum MCPStore {
    static func waitUntilReady() async {}
}

enum MCPPaths {
    static let directory: URL = {
        guard let path = ProcessInfo.processInfo.environment["TIVANO_CHECK_MCP_DIR"], !path.isEmpty else {
            fatalError("TIVANO_CHECK_MCP_DIR must be set")
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let claudeConfigURL = directory.appendingPathComponent("claude.json")

    @discardableResult
    static func writePrivate(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            try? FileManager.default.removeItem(at: url)
            return false
        }
    }
}

enum LoginEnvironment {
    static let homeDirectory: String = {
        guard let path = ProcessInfo.processInfo.environment["TIVANO_CHECK_HOME"], !path.isEmpty else {
            fatalError("TIVANO_CHECK_HOME must be set")
        }
        return path
    }()

    static func which(_ command: String) -> URL? { nil }
}
'''

MAIN_SWIFT = r'''import Darwin
import Foundation

func runHarness() {
    let envMap = ProcessInfo.processInfo.environment
    if let raw = envMap["TIVANO_CHECK_SERVERS"], !raw.isEmpty {
        guard let parsed = JSONValue.parse(raw), let items = parsed.array else {
            fputs("FAIL: invalid TIVANO_CHECK_SERVERS JSON\n", stderr)
            exit(1)
        }
        let servers: [MCPResolvedServer] = items.map { item in
            let args = (item["args"]?.array ?? []).compactMap(\.string)
            var env: [String: String] = [:]
            for (key, value) in item["env"]?.object ?? [:] {
                if let text = value.string { env[key] = text }
            }
            var headers: [String: String] = [:]
            for (key, value) in item["headers"]?.object ?? [:] {
                if let text = value.string { headers[key] = text }
            }
            return MCPResolvedServer(
                id: item["id"]?.string ?? "",
                name: item["name"]?.string ?? "",
                command: item["command"]?.string,
                args: args,
                env: env,
                url: item["url"]?.string,
                headers: headers,
                oauthUpstream: item["oauthUpstream"]?.string
            )
        }
        MCPServerSnapshot.publish(servers)
    }

    let userServers = MCPProviderConfig.copilotUserServerNames()
    let probeArguments = MCPProviderConfig.copilotProbeArguments()
    let filesAfterProbe = ((try? FileManager.default.contentsOfDirectory(atPath: MCPPaths.directory.path)) ?? []).sorted()
    if envMap["TIVANO_CHECK_SEED_STALE_SESSION"] == "1" {
        let staleURL = MCPPaths.directory.appendingPathComponent("copilot-session-0.json")
        _ = MCPPaths.writePrivate(Data("{}".utf8), to: staleURL)
    }
    let sessionArguments = MCPProviderConfig.copilotArguments()
    let filesAfterSession = ((try? FileManager.default.contentsOfDirectory(atPath: MCPPaths.directory.path)) ?? []).sorted()
    let opencodeEnvironment = MCPProviderConfig.opencodeEnvironment()
    let claudeConfigPath = MCPProviderConfig.claudeConfigPath()

    var payload: [String: Any] = [
        "userServers": userServers,
        "probeArguments": probeArguments,
        "filesAfterProbe": filesAfterProbe,
        "sessionArguments": sessionArguments,
        "filesAfterSession": filesAfterSession,
        "opencodeEnvironment": opencodeEnvironment,
    ]
    if let claudeConfigPath {
        payload["claudeConfigPath"] = claudeConfigPath
    }
    do {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
    } catch {
        fputs("FAIL: \(error)\n", stderr)
        exit(1)
    }
}

runHarness()
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path: Path) -> str:
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def extract_block(text: str, marker: str, path: Path) -> str:
    count = text.count(marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{path.relative_to(ROOT)}: no opening brace for {marker!r}')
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
    fail(f'{path.relative_to(ROOT)}: no closing brace for {marker!r}')
    return ''


def disabled_servers(args: list[str]) -> list[str]:
    found = []
    index = 0
    while index < len(args):
        if args[index] == '--disable-mcp-server':
            if index + 1 >= len(args):
                fail(f'dangling --disable-mcp-server flag in {args!r}')
            found.append(args[index + 1])
            index += 2
        else:
            index += 1
    return found


def run_mcp_harness() -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    for path in (MCP_CONFIG, MCP_SNAPSHOT, JSON_VALUE):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-provider-probe-checks-') as temp:
        directory = Path(temp)
        shims_path = directory / 'Shims.swift'
        main_path = directory / 'main.swift'
        binary = directory / 'provider-probe-checks'
        shims_path.write_text(SHIMS_SWIFT, encoding='utf-8')
        main_path.write_text(MAIN_SWIFT, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(directory / 'cache'),
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        compile_cmd = [
            compiler,
            '-swift-version', '6',
            '-target', f'{platform.machine()}-apple-macos15.0',
            '-sdk', sdk,
            '-j', '4',
            '-module-cache-path', str(directory / 'cache'),
            str(JSON_VALUE),
            str(MCP_SNAPSHOT),
            str(MCP_CONFIG),
            str(shims_path),
            str(main_path),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        def run_case(
            name: str,
            user_servers: dict | None,
            published_servers: list[dict] | None,
            claude_servers: dict | None = None,
            seed_stale_session: bool = False,
        ) -> tuple[dict, Path]:
            case_dir = directory / name
            case_home = case_dir / 'home'
            case_mcp = case_dir / 'mcp'
            case_home.mkdir(parents=True)
            case_mcp.mkdir(parents=True)
            if user_servers is not None:
                copilot_dir = case_home / '.copilot'
                copilot_dir.mkdir(parents=True)
                (copilot_dir / 'mcp-config.json').write_text(
                    json.dumps({'mcpServers': user_servers}), encoding='utf-8'
                )
            if claude_servers is not None:
                (case_mcp / 'claude.json').write_text(
                    json.dumps({'mcpServers': claude_servers}), encoding='utf-8'
                )
            run_env = {
                'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                'HOME': str(case_home),
                'TMPDIR': str(case_dir) + '/',
                'TIVANO_CHECK_HOME': str(case_home),
                'TIVANO_CHECK_MCP_DIR': str(case_mcp),
            }
            if published_servers is not None:
                run_env['TIVANO_CHECK_SERVERS'] = json.dumps(published_servers)
            if seed_stale_session:
                run_env['TIVANO_CHECK_SEED_STALE_SESSION'] = '1'
            ran = subprocess.run([str(binary)], cwd=case_dir, env=run_env, capture_output=True, text=True, timeout=30)
            if ran.returncode != 0:
                detail = (ran.stderr or ran.stdout).strip()
                fail(f'MCPProviderConfig harness ({name}) exited {ran.returncode}:\n{detail[-4000:]}')
            try:
                return json.loads(ran.stdout), case_mcp
            except ValueError as error:
                fail(f'MCPProviderConfig harness ({name}) returned invalid JSON: {error}')
                return {}, case_mcp

        # Case 1: user has servers in ~/.copilot/mcp-config.json and Tivano has published servers.
        populated, populated_mcp = run_case(
            'populated',
            user_servers={
                'zebra-tools': {'command': 'echo'},
                'github': {'command': 'echo'},
                'linear': {'type': 'http', 'url': 'https://example.invalid/linear'},
            },
            published_servers=[
                {'id': 'github', 'name': 'GitHub', 'command': 'echo', 'args': [], 'env': {}},
                {'id': 'notion', 'name': 'Notion', 'url': 'https://example.invalid/notion', 'headers': {}},
            ],
            claude_servers={
                'notion': {'type': 'http', 'url': 'https://example.invalid/notion'},
            },
            seed_stale_session=True,
        )
        expected_users = ['github', 'linear', 'zebra-tools']
        if populated.get('userServers') != expected_users:
            fail(f"copilotUserServerNames() returned {populated.get('userServers')!r}, expected {expected_users!r}")
        probe_args = populated.get('probeArguments', [])
        if '--additional-mcp-config' in probe_args or any(arg.startswith('@') for arg in probe_args):
            fail(f'copilotProbeArguments() must not pass --additional-mcp-config: {probe_args!r}')
        if any(name.startswith('copilot-session-') for name in populated.get('filesAfterProbe', [])):
            fail(f"copilotProbeArguments() created a session config file: {populated.get('filesAfterProbe')!r}")
        if disabled_servers(probe_args) != expected_users:
            fail(f'copilotProbeArguments() did not disable every user server: got {disabled_servers(probe_args)!r}, expected {expected_users!r}')
        if '--disable-builtin-mcps' not in probe_args:
            fail(f'copilotProbeArguments() missing --disable-builtin-mcps: {probe_args!r}')
        expected_probe = [
            '--disable-mcp-server', 'github',
            '--disable-mcp-server', 'linear',
            '--disable-mcp-server', 'zebra-tools',
            '--disable-builtin-mcps',
        ]
        if probe_args != expected_probe:
            fail(f'copilotProbeArguments() returned {probe_args!r}, expected {expected_probe!r}')

        session_args = populated.get('sessionArguments', [])
        if len(session_args) < 2 or session_args[0] != '--additional-mcp-config' or not session_args[1].startswith('@'):
            fail(f'copilotArguments() should keep --additional-mcp-config for chat sessions: {session_args!r}')
        if disabled_servers(session_args) != ['linear', 'zebra-tools']:
            fail(f'copilotArguments() disabled wrong user servers: {session_args!r}')
        if '--disable-builtin-mcps' not in session_args:
            fail(f'copilotArguments() should keep --disable-builtin-mcps when github is configured: {session_args!r}')
        expected_session_args = [
            '--additional-mcp-config', session_args[1],
            '--disable-mcp-server', 'linear',
            '--disable-mcp-server', 'zebra-tools',
            '--disable-builtin-mcps',
        ]
        if session_args != expected_session_args:
            fail(f'copilotArguments() returned {session_args!r}, expected {expected_session_args!r}')
        session_file = Path(session_args[1][1:])
        if not session_file.is_file():
            fail(f'copilotArguments() session file is missing: {session_file}')
        session_mode = stat.S_IMODE(session_file.stat().st_mode)
        if session_mode != 0o600:
            fail(f'copilotArguments() session file mode is {oct(session_mode)}, expected 0o600')
        files_after_session = populated.get('filesAfterSession', [])
        if 'copilot-session-0.json' in files_after_session:
            fail(f'copilotArguments() did not clean up stale session file: {files_after_session!r}')

        opencode_env = populated.get('opencodeEnvironment', {})
        if 'OPENCODE_CONFIG_CONTENT' not in opencode_env:
            fail('opencodeEnvironment() did not produce OPENCODE_CONFIG_CONTENT for published servers')
        opencode_parsed = json.loads(opencode_env['OPENCODE_CONFIG_CONTENT'])
        expected_opencode = {
            '$schema': 'https://opencode.ai/config.json',
            'mcp': {
                'github': {'type': 'local', 'command': ['echo'], 'enabled': True},
                'notion': {'type': 'remote', 'url': 'https://example.invalid/notion', 'enabled': True},
            },
        }
        if opencode_parsed != expected_opencode:
            fail(f'opencodeEnvironment() returned {opencode_parsed!r}, expected {expected_opencode!r}')
        if populated.get('claudeConfigPath') != str(populated_mcp / 'claude.json'):
            fail(f"claudeConfigPath() returned {populated.get('claudeConfigPath')!r}, expected {str(populated_mcp / 'claude.json')!r}")

        # Case 2: no user ~/.copilot/mcp-config.json, Tivano still has published servers (no claude.json).
        empty_user, _ = run_case(
            'no-user-servers',
            user_servers=None,
            published_servers=[
                {'id': 'notion', 'name': 'Notion', 'url': 'https://example.invalid/notion', 'headers': {}},
            ],
            claude_servers=None,
        )
        empty_probe = empty_user.get('probeArguments', [])
        if '--additional-mcp-config' in empty_probe or '--disable-mcp-server' in empty_probe:
            fail(f'copilotProbeArguments() with no user servers had unexpected flags: {empty_probe!r}')
        if empty_probe != ['--disable-builtin-mcps']:
            fail(f'copilotProbeArguments() with no user servers returned {empty_probe!r}, expected ["--disable-builtin-mcps"]')
        if any(name.startswith('copilot-session-') for name in empty_user.get('filesAfterProbe', [])):
            fail(f"copilotProbeArguments() created a session config file: {empty_user.get('filesAfterProbe')!r}")
        if empty_user.get('claudeConfigPath') is not None:
            fail(f"claudeConfigPath() without claude.json returned {empty_user.get('claudeConfigPath')!r}, expected None")


def check_copilot_session(failures: list[str]) -> None:
    text = source(COPILOT_SESSION)
    connect_block = extract_block(text, 'private static func connect(', COPILOT_SESSION)
    if 'attachesMCPServers: Bool = true' not in connect_block:
        failures.append('CopilotSession.connect must default attachesMCPServers: Bool = true')
    if 'if attachesMCPServers {' not in connect_block:
        failures.append('CopilotSession.connect must branch on `if attachesMCPServers {`')
    else:
        branch_pos = connect_block.index('if attachesMCPServers {')
        for marker in ('await MCPStore.waitUntilReady()', 'MCPProviderConfig.copilotArguments()'):
            if marker not in connect_block:
                failures.append(f'CopilotSession.connect missing {marker!r}')
            elif connect_block.index(marker) < branch_pos:
                failures.append(f'CopilotSession.connect runs {marker!r} before `if attachesMCPServers`')
        if 'MCPProviderConfig.copilotProbeArguments()' not in connect_block:
            failures.append('CopilotSession.connect must append MCPProviderConfig.copilotProbeArguments() when attachesMCPServers is false')

    for marker in ('static func listModels(', 'static func authStatus(', 'static func readPlanLimits('):
        block = extract_block(text, marker, COPILOT_SESSION)
        if 'connect(' not in block or 'attachesMCPServers: false' not in block:
            failures.append(f'CopilotSession.{marker} must call connect with attachesMCPServers: false')

    start_block = extract_block(text, 'func start() async throws -> String', COPILOT_SESSION)
    if 'Self.connect(' not in start_block:
        failures.append('CopilotSession.start must call Self.connect(')
    if 'attachesMCPServers: false' in start_block:
        failures.append('CopilotSession.start must keep attachesMCPServers enabled for chat sessions')


def check_provider_registry(failures: list[str]) -> None:
    text = source(PROVIDER_REGISTRY)

    env_single = extract_block(
        text,
        'func environment(for provider: ProviderKind, includesMCP: Bool = true) -> [String: String]',
        PROVIDER_REGISTRY,
    )
    if 'includesMCP: includesMCP' not in env_single:
        failures.append('ProviderRegistry.environment(for:includesMCP:) must forward includesMCP')

    env_account = extract_block(
        text,
        'func environment(for provider: ProviderKind, account: ProviderAccount?, includesMCP: Bool = true) -> [String: String]',
        PROVIDER_REGISTRY,
    )
    if 'baseEnvironment(for: provider, includesMCP: includesMCP)' not in env_account:
        failures.append('ProviderRegistry.environment(for:account:includesMCP:) must forward includesMCP to baseEnvironment')

    base_env = extract_block(
        text,
        'func baseEnvironment(for provider: ProviderKind, includesMCP: Bool = true) -> [String: String]',
        PROVIDER_REGISTRY,
    )
    if 'if provider == .opencode, includesMCP' not in base_env or 'MCPProviderConfig.opencodeEnvironment()' not in base_env:
        failures.append('ProviderRegistry.baseEnvironment must gate MCPProviderConfig.opencodeEnvironment() on includesMCP')

    probe_callers = (
        ('func signIn(_ provider: ProviderKind) async -> String?', 'environment(for: provider, includesMCP: false)'),
        ('func refresh(_ provider: ProviderKind) async', 'environment(for: provider, includesMCP: false)'),
        ('func loadCatalog(_ provider: ProviderKind, force: Bool = false) async', 'environment(for: provider, includesMCP: false)'),
        ('private func loadDshCatalog(force: Bool) async', 'environment(for: .dsh, includesMCP: false)'),
    )
    for marker, expected_call in probe_callers:
        block = extract_block(text, marker, PROVIDER_REGISTRY)
        if expected_call not in block:
            failures.append(f'ProviderRegistry {marker!r} must pass {expected_call!r}')

    refresh_limits = extract_block(text, 'func refreshPlanLimits(_ provider: ProviderKind,', PROVIDER_REGISTRY)
    if 'environment(for: provider, account: requestedAccount)' not in refresh_limits or 'includesMCP: false' in refresh_limits:
        failures.append('ProviderRegistry.refreshPlanLimits must keep default includesMCP on environment(for:account:)')

    runtime_text = source(THREAD_RUNTIME)
    session_env_call = 'environment: app.providers.environment(for: thread.provider, account: launchAccount)'
    if session_env_call not in runtime_text:
        failures.append(f'ThreadRuntime.swift session launch must keep MCP enabled via {session_env_call!r}')

    refresh_everything = extract_block(text, 'func refreshEverything() async', PROVIDER_REGISTRY)
    loop_match = re.search(r'for\s+provider\s+in\s+ProviderKind\.allCases\s+where\s+([^\n{]+)', refresh_everything)
    if not loop_match:
        failures.append('ProviderRegistry.refreshEverything missing ProviderKind.allCases plan-limits loop')
    elif 'provider != .tivanoCode' not in loop_match.group(1):
        failures.append(
            f'ProviderRegistry.refreshEverything plan-limits loop must exclude .tivanoCode: got {loop_match.group(0)!r}'
        )
    if 'refreshPlanLimits(provider, force: true)' not in refresh_everything:
        failures.append('ProviderRegistry.refreshEverything missing refreshPlanLimits(provider, force: true)')

    if ZCODE_SETTINGS_COPY not in text:
        failures.append(f'ProviderRegistry.swift missing updated ZCode settings copy: {ZCODE_SETTINGS_COPY!r}')
    if DSH_SETTINGS_COPY not in text:
        failures.append(f'ProviderRegistry.swift missing updated DeepSeek Harness settings copy: {DSH_SETTINGS_COPY!r}')


def check_no_stale_settings_paths(failures: list[str]) -> None:
    swift_files = sorted((ROOT / 'Tivano').rglob('*.swift'))
    if not swift_files:
        fail('no Swift files found under Tivano/')
    for path in swift_files:
        text = path.read_text(encoding='utf-8')
        rel = path.relative_to(ROOT)
        for lineno, line in enumerate(text.splitlines(), start=1):
            if STALE_ZAI_PATH in line:
                failures.append(f'{rel}:{lineno}: stale settings path {STALE_ZAI_PATH!r}')
            if STALE_DEEPSEEK_RE.search(line):
                failures.append(f'{rel}:{lineno}: stale settings path \'Provider management › DeepSeek\'')


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')
    run_mcp_harness()
    failures: list[str] = []
    check_copilot_session(failures)
    check_provider_registry(failures)
    check_no_stale_settings_paths(failures)
    if failures:
        for item in failures:
            print(f'FAIL: {item}', file=sys.stderr)
        return 1
    print(
        'PASS: MCPProviderConfig.copilotProbeArguments isolates probes; '
        'CopilotSession and ProviderRegistry gate MCP on probes; '
        'refreshEverything excludes .tivanoCode; no stale Z.ai/DeepSeek settings paths.'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
