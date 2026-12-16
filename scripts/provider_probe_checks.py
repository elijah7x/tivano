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
6. Compiles `CopilotSession.swift` with real `JSONRPCConnection` / `StdioProcess` /
   `SessionSupport` and drives `scripts/fixtures/fake_copilot_silent.py` (a silent
   `Content-Length`-framed peer that stays alive and never answers `ping`) to verify
   `CopilotSession.connect` terminates the peer and suppresses `onClose` on both
   handshake timeout and cancellation.

No network, Keychain, real HOME or user data is touched.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import re
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
MCP_CONFIG = ROOT / 'Tivano/Services/MCP/MCPProviderConfig.swift'
MCP_SNAPSHOT = ROOT / 'Tivano/Services/MCP/MCPServerSnapshot.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
COPILOT_SESSION = ROOT / 'Tivano/Services/Providers/CopilotSession.swift'
PROVIDER_REGISTRY = ROOT / 'Tivano/Services/Providers/ProviderRegistry.swift'
THREAD_RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
FAKE_COPILOT_SILENT = ROOT / 'scripts/fixtures/fake_copilot_silent.py'

COPILOT_HARNESS_SOURCES: tuple[str, ...] = (
    'Tivano/Services/Providers/CopilotSession.swift',
    'Tivano/Services/Providers/ProviderSession.swift',
    'Tivano/Services/Providers/SessionSupport.swift',
    'Tivano/Core/Support/JSONRPC.swift',
    'Tivano/Core/Support/StdioProcess.swift',
    'Tivano/Core/Support/StreamCoalescing.swift',
    'Tivano/Core/Support/StdioFramer.swift',
    'Tivano/Core/Support/JSONValue.swift',
    'Tivano/Core/Support/ISO8601.swift',
    'Tivano/Core/Support/Text.swift',
    'Tivano/Core/Support/Coding.swift',
    'Tivano/Core/Models/BYOKConfig.swift',
    'Tivano/Core/Models/DecisionModel.swift',
    'Tivano/Core/Models/Provider.swift',
    'Tivano/Core/Models/ProviderAccount.swift',
    'Tivano/Core/Models/DshAgentMode.swift',
    'Tivano/Core/Models/Voice.swift',
    'Tivano/Core/Models/Requests.swift',
    'Tivano/Core/Models/TokenSpend.swift',
)

COPILOT_EXTRACTED_TYPES: dict[str, tuple[str, ...]] = {
    'Tivano/Core/Models/Timeline.swift': (
        'Attachment',
        'ToolCall',
        'FileEdit',
        'TodoStep',
        'Notice',
        'LimitNotice',
        'TurnStatus',
        'ContextUsage',
    ),
    'Tivano/Services/Providers/ProviderRegistry.swift': ('ProviderStatus',),
}

COPILOT_SHIMS_SWIFT = r'''import Foundation

struct HydraLaunch: Sendable {}

enum HydraPrompts {
    static func fallbackPolicy(_ launch: HydraLaunch) -> String { "" }
}

enum MCPStore {
    static func waitUntilReady() async {}
}

enum MCPProviderConfig {
    static func copilotArguments() -> [String] { ["--disable-builtin-mcps"] }
    static func copilotProbeArguments() -> [String] { ["--disable-builtin-mcps"] }
}

enum Storage {
    static func importAttachment(from url: URL) throws -> Attachment {
        throw ProviderError.failed("No fixture images")
    }
    static func importAttachment(data: Data, name: String, fileExtension: String) throws -> Attachment {
        throw ProviderError.failed("No fixture images")
    }
}

enum ProviderRegistry {
    static let copilotAuto = ModelOption(id: "", name: "Auto")
}

struct PlanLimits: Sendable, Equatable {
    struct Window: Sendable, Equatable, Identifiable {
        enum Kind: Sendable, Equatable { case quota; case credits(remaining: Int) }
        var id: String
        var title: String
        var percent: Double
        var resetsAt: Date?
        var detail: String? = nil
        var kind: Kind = .quota
    }

    var planName: String?
    var windows: [Window]
}

@MainActor
enum PlanLimitsReader {
    static func planName(_ raw: String?) -> String? { raw }
}
'''

COPILOT_HARNESS_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

@MainActor
final class CloseFlag {
    var fired = false
}

@main
struct CopilotSilentHarness {
    @MainActor
    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let caseName = environment["COPILOT_SILENT_CASE"] ?? ""
        guard let rootPath = environment["COPILOT_SILENT_ROOT"], !rootPath.isEmpty else {
            fputs("FAIL: COPILOT_SILENT_ROOT must be set\n", stderr)
            exit(1)
        }
        guard CommandLine.arguments.count >= 2 else {
            fputs("FAIL: missing fake peer path argument\n", stderr)
            exit(1)
        }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let peer = URL(fileURLWithPath: CommandLine.arguments[1])

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw CheckFailure(message: message) }
        }

        func readPeerPID() -> pid_t? {
            let pidURL = root.appendingPathComponent("peer.pid")
            guard let text = try? String(contentsOf: pidURL, encoding: .utf8),
                  let raw = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  raw > 1 else {
                return nil
            }
            return pid_t(raw)
        }

        func waitForSignalDrain() async {
            let deadline = Date.now.addingTimeInterval(1.0)
            while Date.now < deadline {
                if let pid = readPeerPID(), kill(pid, 0) != 0, errno == ESRCH {
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }

        do {
            switch caseName {
            case "silent-timeout":
                let closeFlag = CloseFlag()
                var caughtError: Error?
                do {
                    let connection = try await CopilotSession.connect(
                        executable: peer,
                        directory: root,
                        environment: environment,
                        attachesMCPServers: false,
                        handshakeTimeoutSeconds: 1
                    ) { connection in
                        connection.onClose = { _ in
                            closeFlag.fired = true
                        }
                    }
                    connection.close()
                    throw CheckFailure(message: "CopilotSession.connect unexpectedly succeeded against silent peer")
                } catch let failure as CheckFailure {
                    throw failure
                } catch {
                    caughtError = error
                }
                guard let caughtError else {
                    throw CheckFailure(message: "Expected timeout error from CopilotSession.connect")
                }
                try require(
                    caughtError is SessionDeadlineError,
                    "Expected SessionDeadlineError, got \(type(of: caughtError)): \(caughtError.localizedDescription)"
                )
                let expectedMessage = "Copilot didn't answer ping within 1 seconds"
                try require(
                    caughtError.localizedDescription == expectedMessage,
                    "Expected timeout message \(expectedMessage), got \(caughtError.localizedDescription)"
                )
                try require(!closeFlag.fired, "connection.onClose must not fire when connect fails on timeout")
                await waitForSignalDrain()

            case "silent-cancel":
                let closeFlag = CloseFlag()
                let wireURL = root.appendingPathComponent("wire.jsonl")
                let task = Task { @MainActor in
                    try await CopilotSession.connect(
                        executable: peer,
                        directory: root,
                        environment: environment,
                        attachesMCPServers: false,
                        handshakeTimeoutSeconds: 45
                    ) { connection in
                        connection.onClose = { _ in
                            closeFlag.fired = true
                        }
                    }
                }
                var sawWire = false
                let wireDeadline = Date.now.addingTimeInterval(5.0)
                while Date.now < wireDeadline {
                    if let content = try? String(contentsOf: wireURL, encoding: .utf8),
                       !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        sawWire = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                try require(sawWire, "Fake silent peer never received ping before cancellation")
                task.cancel()
                var caughtError: Error?
                do {
                    let connection = try await task.value
                    connection.close()
                    throw CheckFailure(message: "CopilotSession.connect unexpectedly succeeded after cancellation")
                } catch let failure as CheckFailure {
                    throw failure
                } catch {
                    caughtError = error
                }
                guard let caughtError else {
                    throw CheckFailure(message: "Expected cancellation error from CopilotSession.connect")
                }
                try require(
                    caughtError is CancellationError,
                    "Expected CancellationError, got \(type(of: caughtError)): \(caughtError.localizedDescription)"
                )
                try require(!closeFlag.fired, "connection.onClose must not fire when connect is cancelled")
                await waitForSignalDrain()

            default:
                throw CheckFailure(message: "Unknown case \(caseName)")
            }
            print("PASS \(caseName)")
            exit(0)
        } catch {
            fputs("FAIL [\(caseName)]: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''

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


def build_copilot_extracted(output: Path) -> None:
    declarations: list[str] = []
    for rel_path, names in COPILOT_EXTRACTED_TYPES.items():
        text = source(ROOT / rel_path)
        for name in names:
            match = re.search(r'^(?:struct|enum) ' + name + r'\b.*?^}', text, re.M | re.S)
            if not match:
                fail(f'{rel_path}: missing declaration for {name!r}')
            declarations.append(match.group())
    output.write_text('import Foundation\nimport ImageIO\n\n' + '\n\n'.join(declarations) + '\n', encoding='utf-8')


def wait_peer_exited(pid: int, timeout: float = 2.0) -> bool:
    if pid <= 1 or pid == os.getpid():
        return False
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.05)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def kill_peer_if_alive(pid_file: Path) -> None:
    if not pid_file.is_file():
        return
    try:
        pid = int(pid_file.read_text(encoding='utf-8').strip())
    except (OSError, ValueError):
        return
    if pid <= 1 or pid == os.getpid():
        return
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass


def run_copilot_silent_check() -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    if not FAKE_COPILOT_SILENT.is_file():
        fail(f'{FAKE_COPILOT_SILENT.relative_to(ROOT)} is missing')
    source_paths = [ROOT / rel for rel in COPILOT_HARNESS_SOURCES]
    for path in source_paths:
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-copilot-silent-checks-') as temp:
        directory = Path(temp).resolve()
        kit_dir = directory / 'kit'
        cache_dir = directory / 'cache'
        compile_home = directory / 'compile-home'
        compile_tmp = directory / 'compile-tmp'
        for path in (kit_dir, cache_dir, compile_home, compile_tmp):
            path.mkdir(parents=True, exist_ok=True)

        extracted_path = kit_dir / 'Extracted.swift'
        shims_path = kit_dir / 'CopilotShims.swift'
        harness_path = kit_dir / 'CopilotHarness.swift'
        binary = kit_dir / 'copilot-silent-checks'
        build_copilot_extracted(extracted_path)
        shims_path.write_text(COPILOT_SHIMS_SWIFT, encoding='utf-8')
        harness_path.write_text(COPILOT_HARNESS_SWIFT, encoding='utf-8')

        peer_wrapper = kit_dir / 'fake-copilot-silent'
        peer_wrapper.write_text(
            '#!/bin/sh\nexec '
            + shlex.quote(str(Path(sys.executable).resolve()))
            + ' -B '
            + shlex.quote(str(FAKE_COPILOT_SILENT))
            + ' "$@"\n',
            encoding='utf-8',
        )
        peer_wrapper.chmod(0o700)

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(compile_home),
            'TMPDIR': str(compile_tmp) + '/',
            'CLANG_MODULE_CACHE_PATH': str(cache_dir),
            'LANG': 'en_US.UTF-8',
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        arch = platform.machine() or 'arm64'
        compile_cmd = [
            compiler,
            '-swift-version', '5',
            '-parse-as-library',
            '-target', f'{arch}-apple-macos15.0',
            '-sdk', sdk,
            '-module-name', 'CopilotSilentConnectChecks',
            '-j', '4',
            '-module-cache-path', str(cache_dir),
            '-o', str(binary),
            *(str(path) for path in source_paths),
            str(extracted_path),
            str(shims_path),
            str(harness_path),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'Copilot silent harness failed to compile (exit {compiled.returncode}):\n{detail[-4000:]}')

        for case_name in ('silent-timeout', 'silent-cancel'):
            case_dir = directory / case_name
            case_home = case_dir / 'home'
            case_tmp = case_dir / 'tmp'
            case_home.mkdir(parents=True, exist_ok=True)
            case_tmp.mkdir(parents=True, exist_ok=True)
            pid_file = case_dir / 'peer.pid'
            run_env = {
                'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                'HOME': str(case_home),
                'TMPDIR': str(case_tmp) + '/',
                'COPILOT_SILENT_ROOT': str(case_dir),
                'COPILOT_SILENT_CASE': case_name,
                'PYTHONDONTWRITEBYTECODE': '1',
                'LANG': 'en_US.UTF-8',
            }
            peer_exited = False
            try:
                ran = subprocess.run(
                    [str(binary), str(peer_wrapper)],
                    cwd=case_dir,
                    env=run_env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                if ran.returncode != 0:
                    detail = (ran.stderr or ran.stdout).strip()
                    fail(f'Copilot silent harness ({case_name}) exited {ran.returncode}:\n{detail[-4000:]}')
                if not pid_file.is_file():
                    fail(f'Copilot silent harness ({case_name}): fake peer did not write {pid_file.name}')
                try:
                    peer_pid = int(pid_file.read_text(encoding='utf-8').strip())
                except (OSError, ValueError) as error:
                    fail(f'Copilot silent harness ({case_name}): invalid peer PID file: {error}')
                if not wait_peer_exited(peer_pid, timeout=2.0):
                    fail(f'Copilot silent harness ({case_name}): peer process (pid {peer_pid}) stayed alive after connect failure')
                peer_exited = True
                wire_file = case_dir / 'wire.jsonl'
                if not wire_file.is_file():
                    fail(f'Copilot silent harness ({case_name}): fake peer recorded no wire.jsonl')
                wire = [
                    json.loads(line)
                    for line in wire_file.read_text(encoding='utf-8').splitlines()
                    if line.strip()
                ]
                pings = [msg for msg in wire if msg.get('method') == 'ping']
                if len(pings) != 1:
                    fail(
                        f'Copilot silent harness ({case_name}): expected 1 Content-Length ping request, '
                        f'got {len(pings)}: {wire!r}'
                    )
            finally:
                if not peer_exited:
                    kill_peer_if_alive(pid_file)


def check_copilot_session(failures: list[str]) -> None:
    text = source(COPILOT_SESSION)
    connect_block = extract_block(text, 'static func connect(', COPILOT_SESSION)
    if 'attachesMCPServers: Bool = true' not in connect_block:
        failures.append('CopilotSession.connect must default attachesMCPServers: Bool = true')
    if 'handshakeTimeoutSeconds: Int = 45' not in connect_block:
        failures.append('CopilotSession.connect must default handshakeTimeoutSeconds: Int = 45')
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

    catch_block = extract_block(connect_block, 'catch', COPILOT_SESSION)
    if 'connection.onClose = nil' not in catch_block or 'connection.close()' not in catch_block:
        failures.append('CopilotSession.connect catch block must clear connection.onClose and call connection.close()')
    elif catch_block.index('connection.onClose = nil') > catch_block.index('connection.close()'):
        failures.append('CopilotSession.connect catch block must clear connection.onClose before calling connection.close()')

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
    run_copilot_silent_check()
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
        'CopilotSession.connect cleans up silent peers on timeout/cancellation; '
        'CopilotSession and ProviderRegistry gate MCP on probes; '
        'refreshEverything excludes .tivanoCode; no stale Z.ai/DeepSeek settings paths.'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
