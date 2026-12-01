#!/usr/bin/env python3
"""Offline checks for Grok Build after the Cursor CLI merged into it (Grok Build 2.x).

Compiles verbatim extracts of production code with stub probes and runs fixed fixtures:
- `CLIUpdates.grokReleaseChannel`: `~/.grok/config.toml` for 1.x (`stable`) and 2.x (`unified`
  with the curl installer's `[cli.channels.unified]` table or as the channel alone after
  `grok update --channel unified`); every other shape stays unmanaged.
- `CLIUpdates.grokNativeChannel`: 1.x `grok-*` and 2.x `agent-host-*` downloads behind the
  installer's and CLI-switched launchers; generation mismatches, foreign homes and stray links
  stay unmanaged.
- `ProviderRegistry.isGrokBuildUnified` / `isLegacyGrokBuild` / `grokWhoami`: `grok --version`
  majors and `grok whoami` JSON / plain-text sign-in output.
- `AppSettings.uniquePins` / `movingRetiredPreferences`: retired `cursor` pins and per-pin
  preferences fold into Grok Build without duplicate ids or overwriting Grok's own.
- `AppSettings.enablingGrokForCursorUser`: only someone who used Cursor, and left it on, gets
  a switched-off Grok back.
A negative control drops the installer's trailing-comma normalization and must be caught.
No network, Keychain, real HOME or installed CLI is touched.
"""
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CLI_UPDATES = ROOT / 'Tivano/Services/Providers/CLIUpdates.swift'
REGISTRY = ROOT / 'Tivano/Services/Providers/ProviderRegistry.swift'
SETTINGS = ROOT / 'Tivano/App/AppSettings.swift'
PROVIDER = ROOT / 'Tivano/Core/Models/Provider.swift'

TRAILING_COMMA = '.replacingOccurrences(of: ",]", with: "]")'
TRAILING_COMMA_MUTATION = '.replacingOccurrences(of: ",]", with: ",]")'
NEGATIVE_CONTROL_CASES = ('release-unified-installer', 'native-2x-local-bin-grok')

SWIFT_TEMPLATE = r'''import Foundation

enum ProviderKind: String {
    case grok, devin
    __RETIRED_CURSOR_RAW_VALUE__
    __RETIRED_RAW_VALUES__
}

enum CLIInstallChannel: Equatable {
    case selfUpdate(executable: String, arguments: [String], environment: [String: String])
}

struct CLIProbe {
    var home: () -> String
    var standardize: (String) -> String
    var resolve: (URL) -> URL
    var isExecutable: (String) -> Bool
    var readFile: (String) -> Data?
}

enum GrokChannel {
    __CHANNEL_TABLE__

    __RELEASE_FN__

    __NATIVE_FN__

    __IS_WITHIN_FN__

    __SAME_FN__

    __COMPONENTS_FN__

    static func release(environment: [String: String], probe: CLIProbe) -> String? {
        grokReleaseChannel(environment: environment, probe: probe)
    }

    static func native(_ provider: ProviderKind, original: String, resolved: String, environment: [String: String], probe: CLIProbe) -> CLIInstallChannel? {
        grokNativeChannel(provider, original: original, resolved: resolved, environment: environment, probe: probe)
    }
}

enum GrokVersion {
    __IS_UNIFIED_FN__

    __IS_LEGACY_FN__

    __WHOAMI_FN__
}

struct ModelPin: Equatable {
    var provider: String
    var modelID: String
    var id: String { "\(provider)/\(modelID)" }
}

struct ModelSection: Equatable {
    var name: String
    var position: Int
}

struct ModelPreference: Equatable {
    var effort: String?
    var fastMode = false
}

enum SettingsMigration {
    __UNIQUE_PINS_FN__

    __MOVING_PREFERENCES_FN__

    __ENABLING_GROK_FN__
}

/// Files, symlinks and executable bits of one fixture; nothing reaches the real file system.
final class FakeFileSystem {
    let files: [String: String]
    let links: [String: String]
    let executables: Set<String>

    init(_ spec: [String: Any]) {
        files = spec["files"] as? [String: String] ?? [:]
        links = spec["links"] as? [String: String] ?? [:]
        executables = Set(spec["executables"] as? [String] ?? [])
    }

    func resolved(_ path: String) -> String {
        var current = (path as NSString).standardizingPath
        var hops = 0
        while let next = links[current], hops < 16 {
            current = (next as NSString).standardizingPath
            hops += 1
        }
        return current
    }

    var probe: CLIProbe {
        CLIProbe(
            home: { "/Users/fixture" },
            standardize: { ($0 as NSString).standardizingPath },
            resolve: { URL(fileURLWithPath: self.resolved($0.path)) },
            isExecutable: { self.executables.contains($0) },
            readFile: { self.files[$0].map { Data($0.utf8) } }
        )
    }
}

@main
struct GrokBuildChecks {
    static func main() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        guard let cases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            fatalError("cases file is not a JSON array of objects")
        }
        var results: [[String: Any]] = []
        for spec in cases {
            let name = spec["name"] as! String
            let environment = spec["environment"] as? [String: String] ?? [:]
            var actual: Any = NSNull()
            switch spec["kind"] as! String {
            case "release":
                if let channel = GrokChannel.release(environment: environment, probe: FakeFileSystem(spec).probe) {
                    actual = channel
                }
            case "native":
                let provider = ProviderKind(rawValue: spec["provider"] as? String ?? "grok")!
                let channel = GrokChannel.native(provider, original: spec["original"] as! String,
                                                 resolved: spec["resolved"] as! String,
                                                 environment: environment, probe: FakeFileSystem(spec).probe)
                if case .selfUpdate(let executable, let arguments, let variables)? = channel {
                    actual = ["executable": executable, "arguments": arguments, "environment": variables] as [String: Any]
                }
            case "version":
                actual = GrokVersion.isGrokBuildUnified(version: spec["text"] as! String)
            case "legacy-version":
                actual = GrokVersion.isLegacyGrokBuild(version: spec["version"] as? String)
            case "whoami":
                if let decided = GrokVersion.grokWhoami(spec["text"] as! String) {
                    let account: Any = decided.account.map { $0 as Any } ?? NSNull()
                    actual = [decided.signedIn, account] as [Any]
                }
            case "enable-grok":
                actual = SettingsMigration.enablingGrokForCursorUser(
                    spec["disabled"] as! [String], defaultProvider: spec["defaultProvider"] as? String,
                    lastModelProviders: spec["lastModelProviders"] as! [String], pinProviders: spec["pinProviders"] as! [String])
            case "pins":
                let pins = (spec["pins"] as! [[String]]).map { ModelPin(provider: $0[0], modelID: $0[1]) }
                let sections = (spec["sections"] as! [[Any]]).map { ModelSection(name: $0[0] as! String, position: $0[1] as! Int) }
                let (kept, moved) = SettingsMigration.uniquePins(pins, sections: sections)
                actual = ["pins": kept.map { [$0.provider, $0.modelID] },
                          "sections": moved.map { [$0.name, $0.position] as [Any] }] as [String: Any]
            case "preferences":
                var input: [String: ModelPreference] = [:]
                for (key, value) in spec["preferences"] as! [String: [Any]] {
                    input[key] = ModelPreference(effort: value[0] as? String, fastMode: value[1] as! Bool)
                }
                actual = SettingsMigration.movingRetiredPreferences(input).mapValues { preference -> [Any] in
                    let effort: Any = preference.effort.map { $0 as Any } ?? NSNull()
                    return [effort, preference.fastMode]
                }
            case let kind:
                fatalError("unknown fixture kind \(kind)")
            }
            results.append(["name": name, "actual": actual])
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: results, options: [.sortedKeys]))
    }
}
'''

HOME = '/Users/fixture'
GROK = HOME + '/.grok'
CONFIG = GROK + '/config.toml'
BIN_1X = GROK + '/downloads/grok-1.0.92-macos-aarch64'
BIN_1X_97 = GROK + '/downloads/grok-1.0.97-macos-aarch64'
BIN_2X = GROK + '/downloads/agent-host-2.0.6-macos-aarch64'

STABLE_MINIMAL = '[cli]\ninstaller = "internal"\n'
STABLE_FULL = '# Grok Build\n[cli]\ninstaller = "internal"\nchannel = "stable"\nauto_update = true\n'
UNIFIED_TABLE_SOURCES = (
    'sources = [\n'
    '    { url = "https://x.ai/cli/unified", auth = "anonymous" },\n'
    '    { url = "https://storage.googleapis.com/grok-build-public-artifacts/cli/unified", auth = "anonymous" },\n'
    ']\n'
)
# Exactly what https://x.ai/cli/unified/install.sh writes (multi-line sources, trailing comma).
UNIFIED_INSTALLER = (
    '[cli]\nchannel = "unified"\ninstaller = "internal"\n\n'
    '[cli.channels.unified]\nbinary = "agent-host"\n' + UNIFIED_TABLE_SOURCES
)
UNIFIED_ONE_LINE = (
    '[cli]\nchannel = "unified"\ninstaller = "internal"\n\n[cli.channels.unified]\nbinary = "agent-host"\n'
    'sources = [{ url = "https://x.ai/cli/unified", auth = "anonymous" }, '
    '{ url = "https://storage.googleapis.com/grok-build-public-artifacts/cli/unified", auth = "anonymous" }]\n'
)
UNIFIED_SOURCES_FIRST = (
    '[cli]\ninstaller = "internal"\nchannel = "unified"\n\n[cli.channels.unified]\n'
    + UNIFIED_TABLE_SOURCES + 'binary = "agent-host"\n'
)
# Exactly what `grok update --channel unified` from 1.x leaves in ~/.grok/config.toml.
UNIFIED_CLI_SWITCH = (
    '[cli]\n'
    'installer = "internal"\n'
    'auto_update = true\n'
    'channel = "unified"\n\n'
    '[marketplace]\n'
    'default_skills_installs_purged = true\n'
    'official_marketplace_auto_installed = true\n\n'
    '[[marketplace.sources]]\n'
    'name = "xAI Official"\n'
    'git = "https://github.com/xai-org/plugin-marketplace.git"\n\n'
    '[ui]\n'
    'max_thoughts_width = 120\n'
    'fork_secondary_model = "grok-4.5"\n'
    'yolo = false\n'
    'compact_mode = false\n'
    'permission_mode = "always-approve"\n\n'
    '[plugins]\n'
    'enabled = ["nowledge-mem"]\n\n'
    '[privacy]\n'
    'privacy_banner_acked = "2026-09-01T08:33:11Z"\n'
)
MCP_TABLE = '[mcp_servers.omp]\ncommand = "omp"\nargs = ["mcp"]\n'
WHOAMI_2X_SIGNED_OUT_JSON = (
    '{\n'
    '  "status": "unauthenticated",\n'
    '  "isAuthenticated": false,\n'
    '  "hasAccessToken": false,\n'
    '  "hasRefreshToken": false,\n'
    '  "message": "Not logged in"\n'
    '}\n'
)

LAYOUT_1X = {
    'links': {GROK + '/bin/grok': BIN_1X, HOME + '/.local/bin/grok': GROK + '/bin/grok'},
    'executables': [GROK + '/bin/grok', HOME + '/.local/bin/grok', BIN_1X],
}
LAYOUT_2X = {
    'links': {
        GROK + '/bin/agent-host': BIN_2X,
        GROK + '/bin/grok': GROK + '/bin/agent-host',
        GROK + '/bin/agent': GROK + '/bin/agent-host',
        HOME + '/.local/bin/grok': GROK + '/bin/grok',
        HOME + '/.local/bin/agent-host': GROK + '/bin/agent-host',
    },
    'executables': [GROK + '/bin/agent-host', GROK + '/bin/grok', GROK + '/bin/agent',
                    HOME + '/.local/bin/grok', HOME + '/.local/bin/agent-host', BIN_2X],
}
LAYOUT_2X_CLI_SWITCH = {
    'links': {
        GROK + '/bin/agent-host': BIN_2X,
        GROK + '/bin/grok': GROK + '/bin/agent-host',
        GROK + '/bin/agent': GROK + '/bin/agent-host',
        HOME + '/.local/bin/grok': GROK + '/bin/grok',
    },
    'executables': [GROK + '/bin/agent-host', GROK + '/bin/grok', GROK + '/bin/agent',
                    HOME + '/.local/bin/grok', BIN_2X, BIN_1X, BIN_1X_97],
}


def update(executable):
    return {'executable': executable, 'arguments': ['update'], 'environment': {}}


def release(name, files, expected):
    return {'name': name, 'kind': 'release', 'files': files, 'expected': expected}


def whoami(name, text, expected):
    return {'name': name, 'kind': 'whoami', 'text': text, 'expected': expected}


def enable(name, disabled, default_provider, last_model_providers, pin_providers, expected):
    return {'name': name, 'kind': 'enable-grok', 'disabled': disabled, 'defaultProvider': default_provider,
            'lastModelProviders': last_model_providers, 'pinProviders': pin_providers, 'expected': expected}


def native(name, config, layout, original, resolved, expected, **extra):
    return {'name': name, 'kind': 'native', 'files': {CONFIG: config}, **layout,
            'original': original, 'resolved': resolved, 'expected': expected, **extra}


CASES = [
    release('release-1x-minimal', {CONFIG: STABLE_MINIMAL}, 'stable'),
    release('release-1x-explicit-stable', {CONFIG: STABLE_FULL}, 'stable'),
    release('release-unified-installer', {CONFIG: UNIFIED_INSTALLER}, 'unified'),
    release('release-unified-one-line', {CONFIG: UNIFIED_ONE_LINE}, 'unified'),
    release('release-unified-sources-first', {CONFIG: UNIFIED_SOURCES_FIRST}, 'unified'),
    release('release-unified-beside-mcp', {CONFIG: MCP_TABLE + '\n' + UNIFIED_INSTALLER + '\n' + MCP_TABLE.replace('omp', 'notes')}, 'unified'),
    release('release-missing-config', {}, None),
    release('release-unified-without-table', {CONFIG: '[cli]\nchannel = "unified"\ninstaller = "internal"\n'}, 'unified'),
    release('release-unified-cli-switch', {CONFIG: UNIFIED_CLI_SWITCH}, 'unified'),
    release('release-unified-alpha', {CONFIG: UNIFIED_INSTALLER.replace('unified', 'unified-alpha')}, None),
    release('release-stable-with-unified-table', {CONFIG: STABLE_MINIMAL + '\n[cli.channels.unified]\nbinary = "agent-host"\n' + UNIFIED_TABLE_SOURCES}, None),
    release('release-legacy-rollback', {CONFIG: '[cli]\nchannel = "stable"\nbuild = "legacy"\ninstaller = "internal"\n'}, None),
    release('release-no-installer-marker', {CONFIG: UNIFIED_INSTALLER.replace('installer = "internal"\n', '')}, None),
    release('release-extra-source', {CONFIG: UNIFIED_INSTALLER.removesuffix(']\n') + '    { url = "https://example.com/cli", auth = "anonymous" },\n]\n'}, None),
    release('release-other-binary', {CONFIG: UNIFIED_INSTALLER.replace('binary = "agent-host"', 'binary = "grok"')}, None),
    release('release-duplicate-cli-header', {CONFIG: STABLE_MINIMAL + '\n[cli]\nchannel = "stable"\n'}, None),
    release('release-dotted-cli-key', {CONFIG: 'cli.channel = "unified"\n' + STABLE_MINIMAL}, None),
    release('release-managed-config', {CONFIG: STABLE_MINIMAL, GROK + '/managed_config.toml': '[cli]\n'}, None),
    release('release-system-requirements', {CONFIG: UNIFIED_INSTALLER, '/etc/grok/requirements.toml': '\n'}, None),

    native('native-1x-grok-bin', STABLE_MINIMAL, LAYOUT_1X, GROK + '/bin/grok', BIN_1X, update(GROK + '/bin/grok')),
    native('native-1x-local-bin', STABLE_MINIMAL, LAYOUT_1X, HOME + '/.local/bin/grok', BIN_1X, update(HOME + '/.local/bin/grok')),
    native('native-2x-local-bin-grok', UNIFIED_INSTALLER, LAYOUT_2X, HOME + '/.local/bin/grok', BIN_2X, update(HOME + '/.local/bin/grok')),
    native('native-2x-agent-host', UNIFIED_INSTALLER, LAYOUT_2X, GROK + '/bin/agent-host', BIN_2X, update(GROK + '/bin/agent-host')),
    native('native-2x-grok-home-env', UNIFIED_INSTALLER, LAYOUT_2X, GROK + '/bin/grok', BIN_2X, update(GROK + '/bin/grok'),
           environment={'GROK_HOME': GROK + '/', 'GROK_BIN_DIR': ''}),
    native('native-2x-cli-switch', UNIFIED_CLI_SWITCH, LAYOUT_2X_CLI_SWITCH, GROK + '/bin/grok', BIN_2X, update(GROK + '/bin/grok')),
    native('native-2x-cli-switch-local-bin', UNIFIED_CLI_SWITCH, LAYOUT_2X_CLI_SWITCH, HOME + '/.local/bin/grok', BIN_2X, update(HOME + '/.local/bin/grok')),
    native('native-unified-config-1x-binary', UNIFIED_INSTALLER, LAYOUT_1X, GROK + '/bin/grok', BIN_1X, None),
    native('native-stable-config-2x-binary', STABLE_MINIMAL, LAYOUT_2X, HOME + '/.local/bin/grok', BIN_2X, None),
    native('native-foreign-grok-home', UNIFIED_INSTALLER, LAYOUT_2X, GROK + '/bin/grok', BIN_2X, None,
           environment={'GROK_HOME': HOME + '/other-grok'}),
    native('native-foreign-bin-dir', UNIFIED_INSTALLER, LAYOUT_2X, GROK + '/bin/grok', BIN_2X, None,
           environment={'GROK_BIN_DIR': '/opt/grok/bin'}),
    native('native-nested-download', UNIFIED_INSTALLER,
           {'links': {GROK + '/bin/grok': GROK + '/downloads/cache/agent-host-2.0.6-macos-aarch64'},
            'executables': [GROK + '/bin/grok']},
           GROK + '/bin/grok', GROK + '/downloads/cache/agent-host-2.0.6-macos-aarch64', None),
    native('native-unlisted-launcher', UNIFIED_INSTALLER,
           {'links': {'/opt/homebrew/bin/grok': BIN_2X}, 'executables': ['/opt/homebrew/bin/grok']},
           '/opt/homebrew/bin/grok', BIN_2X, None),
    native('native-launcher-resolves-elsewhere', UNIFIED_INSTALLER,
           {'links': {HOME + '/.local/bin/grok': '/opt/other/agent-host-2.0.6-macos-aarch64'},
            'executables': [HOME + '/.local/bin/grok']},
           HOME + '/.local/bin/grok', BIN_2X, None),
    native('native-launcher-not-executable', UNIFIED_INSTALLER,
           {'links': LAYOUT_2X['links'], 'executables': [GROK + '/bin/agent-host', BIN_2X]},
           HOME + '/.local/bin/grok', BIN_2X, None),
    native('native-devin-provider', UNIFIED_INSTALLER, LAYOUT_2X, HOME + '/.local/bin/grok', BIN_2X, None, provider='devin'),

    {'name': 'version-2x', 'kind': 'version', 'text': 'grok 2.0.6 (945b2101f8a1, public 1.0.97) [unified]', 'expected': True},
    {'name': 'version-1x', 'kind': 'version', 'text': 'grok 1.0.92', 'expected': False},
    {'name': 'version-1x-build', 'kind': 'version', 'text': 'grok 1.0.92 (4c1f0e2)', 'expected': False},
    {'name': 'version-future-major', 'kind': 'version', 'text': 'grok 10.1.0', 'expected': True},
    {'name': 'version-empty', 'kind': 'version', 'text': '', 'expected': False},
    {'name': 'version-unrelated', 'kind': 'version', 'text': 'Not logged in', 'expected': False},

    {'name': 'legacy-1x', 'kind': 'legacy-version', 'version': '1.0.92', 'expected': True},
    {'name': 'legacy-0x', 'kind': 'legacy-version', 'version': '0.9.4', 'expected': True},
    {'name': 'legacy-2x', 'kind': 'legacy-version', 'version': '2.0.6', 'expected': False},
    {'name': 'legacy-future-major', 'kind': 'legacy-version', 'version': '10.0.1', 'expected': False},
    {'name': 'legacy-unknown', 'kind': 'legacy-version', 'version': None, 'expected': False},

    whoami('whoami-2x-json-signed-out', WHOAMI_2X_SIGNED_OUT_JSON, [False, None]),
    whoami('whoami-plain-signed-out', 'Not logged in', [False, None]),
    whoami('whoami-plain-signed-out-reason', 'Not logged in: session expired', [False, None]),
    whoami('whoami-plain-signed-in', '\u2713 Logged in as dev@example.com', [True, 'dev@example.com']),
    whoami('whoami-2x-json-signed-in',
           '{\n  "status": "authenticated",\n  "isAuthenticated": true,\n  "hasAccessToken": true,\n  "hasRefreshToken": true,\n  "userInfo": {\n    "email": "dev@example.com",\n    "userId": 1,\n    "firstName": "Dev",\n    "lastName": "Example",\n    "createdAt": "2026-03-27T01:43:45.026Z"\n  }\n}\n',
           [True, 'dev@example.com']),
    whoami('whoami-json-email',
           '{"status":"authenticated","isAuthenticated":true,"hasAccessToken":true,"hasRefreshToken":true,"email":"dev@example.com","message":"Logged in as dev@example.com"}',
           [True, 'dev@example.com']),
    whoami('whoami-json-message-fallback',
           '{"isAuthenticated":true,"message":"Logged in as dev@example.com"}',
           [True, 'dev@example.com']),
    whoami('whoami-unexpected-flag', "error: unexpected argument '--format' found", None),

    enable('enable-cursor-last-model', ['grok', 'kimi'], None, ['cursor', 'codex'], [], ['kimi']),
    enable('enable-cursor-default', ['grok'], 'cursor', [], [], []),
    enable('enable-cursor-pin', ['kimi', 'grok'], 'codex', [], ['codex', 'cursor'], ['kimi']),
    enable('keep-grok-off-without-cursor-use', ['grok', 'kimi'], 'codex', ['codex', 'grok'], ['grok'], ['grok', 'kimi']),
    enable('keep-grok-off-cursor-disabled', ['cursor', 'grok'], 'cursor', ['cursor'], ['cursor'], ['cursor', 'grok']),
    enable('keep-list-grok-already-on', ['kimi'], 'cursor', ['cursor'], [], ['kimi']),

    {'name': 'pins-retired-duplicate', 'kind': 'pins',
     'pins': [['grok', 'grok-4'], ['grok', 'sonnet-4.5'], ['grok', 'grok-4'], ['codex', 'gpt-5']],
     'sections': [['Fast', 0], ['Mid', 2], ['Deep', 3], ['End', 4], ['Stray', -1]],
     'expected': {'pins': [['grok', 'grok-4'], ['grok', 'sonnet-4.5'], ['codex', 'gpt-5']],
                  'sections': [['Fast', 0], ['Mid', 2], ['Deep', 2], ['End', 3], ['Stray', 0]]}},
    {'name': 'pins-unique-unchanged', 'kind': 'pins',
     'pins': [['grok', 'grok-4'], ['codex', 'gpt-5']], 'sections': [['Mid', 1], ['Far', 9]],
     'expected': {'pins': [['grok', 'grok-4'], ['codex', 'gpt-5']], 'sections': [['Mid', 1], ['Far', 9]]}},

    {'name': 'preferences-retired-move', 'kind': 'preferences',
     'preferences': {'cursor/grok-4': ['high', True], 'grok/grok-4': ['low', False],
                     'cursor/sonnet-4.5': [None, True], 'opencodeGo/kimi-k2': ['medium', False],
                     'codex/gpt-5': ['xhigh', False], 'cursorx/model': ['low', True], 'cursor': ['high', False]},
     'expected': {'grok/grok-4': ['low', False], 'grok/sonnet-4.5': [None, True], 'opencode/kimi-k2': ['medium', False],
                  'codex/gpt-5': ['xhigh', False], 'cursorx/model': ['low', True], 'cursor': ['high', False]}},
]


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path):
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def extract_line(text, prefix, path):
    matches = [line for line in text.splitlines() if line.strip().startswith(prefix)]
    if len(matches) != 1:
        fail(f'{path.relative_to(ROOT)}: line prefix {prefix!r} found {len(matches)} times, expected 1')
    return matches[0].strip()


def extract_between(text, start_marker, end_marker, path):
    count = text.count(start_marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {start_marker!r} found {count} times, expected 1')
    start = text.index(start_marker)
    end = text.find(end_marker, start + len(start_marker))
    if end < 0:
        fail(f'{path.relative_to(ROOT)}: end marker {end_marker!r} not found after {start_marker!r}')
    return text[start:end + len(end_marker)]


def extract_block(text, marker, path):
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


def harness_source():
    updates = source(CLI_UPDATES)
    registry = source(REGISTRY)
    settings = source(SETTINGS)
    provider = source(PROVIDER)
    release_fn = extract_block(updates, 'private static func grokReleaseChannel(', CLI_UPDATES)
    if release_fn.count(TRAILING_COMMA) != 1:
        fail(f'{CLI_UPDATES.relative_to(ROOT)}: grokReleaseChannel no longer normalizes the installer\'s trailing comma '
             f'with {TRAILING_COMMA!r}; update the negative control')
    replacements = {
        '__RETIRED_CURSOR_RAW_VALUE__': extract_line(provider, 'static let retiredCursorRawValue =', PROVIDER),
        '__RETIRED_RAW_VALUES__': extract_line(provider, 'static let retiredRawValues =', PROVIDER),
        '__CHANNEL_TABLE__': extract_between(updates, 'private static let grokUnifiedChannelTable = [', '\n    ]', CLI_UPDATES),
        '__RELEASE_FN__': release_fn,
        '__NATIVE_FN__': extract_block(updates, 'private static func grokNativeChannel(', CLI_UPDATES),
        '__IS_WITHIN_FN__': extract_block(updates, 'private static func isWithin(', CLI_UPDATES),
        '__SAME_FN__': extract_block(updates, 'private static func same(', CLI_UPDATES),
        '__COMPONENTS_FN__': extract_block(updates, 'private static func components(', CLI_UPDATES),
        '__IS_UNIFIED_FN__': extract_block(registry, 'static func isGrokBuildUnified(version output: String) -> Bool', REGISTRY),
        '__IS_LEGACY_FN__': extract_block(registry, 'static func isLegacyGrokBuild(version: String?) -> Bool', REGISTRY),
        '__WHOAMI_FN__': extract_block(registry, 'static func grokWhoami(', REGISTRY),
        '__UNIQUE_PINS_FN__': extract_block(settings, 'static func uniquePins(', SETTINGS),
        '__MOVING_PREFERENCES_FN__': extract_block(settings, 'static func movingRetiredPreferences(', SETTINGS),
        '__ENABLING_GROK_FN__': extract_block(settings, 'static func enablingGrokForCursorUser(', SETTINGS),
    }
    text = SWIFT_TEMPLATE
    for placeholder, snippet in replacements.items():
        if text.count(placeholder) != 1:
            fail(f'template placeholder {placeholder} found {text.count(placeholder)} times, expected 1')
        text = text.replace(placeholder, snippet)
    return text


def compile_and_run(swift_text, directory, cases_path):
    directory.mkdir()
    swift_file = directory / 'GrokBuildChecks.swift'
    swift_file.write_text(swift_text, encoding='utf-8')
    binary = directory / 'grok-build-checks'
    compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True).strip()
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(directory), 'TMPDIR': str(directory) + '/',
           'CLANG_MODULE_CACHE_PATH': str(directory / 'cache')}
    if 'DEVELOPER_DIR' in os.environ:
        env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
    built = subprocess.run([compiler, '-swift-version', '5', '-parse-as-library',
                            '-target', f'{platform.machine()}-apple-macos15.0', '-sdk', sdk,
                            '-module-cache-path', str(directory / 'cache'), '-o', str(binary), str(swift_file)],
                           env=env, capture_output=True, text=True, timeout=180)
    if built.returncode != 0:
        fail(f'compile failed for {directory.name}:\n{built.stderr[-4000:]}')
    ran = subprocess.run([str(binary), str(cases_path)], env=env, capture_output=True, text=True, timeout=30)
    if ran.returncode != 0:
        fail(f'{directory.name} harness exited {ran.returncode}:\n{ran.stderr[-4000:]}')
    try:
        results = json.loads(ran.stdout)
    except json.JSONDecodeError as error:
        fail(f'{directory.name} harness printed invalid JSON: {error}')
    return {result['name']: result['actual'] for result in results}


def mismatches(results):
    found = []
    for case in CASES:
        if case['name'] not in results:
            found.append(f"{case['name']}: no result")
        elif results[case['name']] != case['expected']:
            found.append(f"{case['name']}: expected {case['expected']!r}, got {results[case['name']]!r}")
    return found


def main():
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    names = [case['name'] for case in CASES]
    if len(names) != len(set(names)):
        fail('duplicate fixture names')
    harness = harness_source()
    with tempfile.TemporaryDirectory(prefix='grok-build-checks-') as temporary:
        temporary = Path(temporary)
        cases_path = temporary / 'cases.json'
        cases_path.write_text(json.dumps([{k: v for k, v in case.items() if k != 'expected'} for case in CASES]))
        problems = mismatches(compile_and_run(harness, temporary / 'production', cases_path))
        if problems:
            fail('Grok Build checks failed:\n  ' + '\n  '.join(problems))
        mutated = harness.replace(TRAILING_COMMA, TRAILING_COMMA_MUTATION)
        control = compile_and_run(mutated, temporary / 'negative-control', cases_path)
        caught = [name for name in NEGATIVE_CONTROL_CASES
                  if control.get(name) != next(case['expected'] for case in CASES if case['name'] == name)]
        if caught != list(NEGATIVE_CONTROL_CASES):
            fail('negative control not caught: dropping the trailing-comma normalization left '
                 f'{sorted(set(NEGATIVE_CONTROL_CASES) - set(caught))} passing')
    print(f'PASS: {len(CASES)} Grok Build fixtures; negative control caught {", ".join(NEGATIVE_CONTROL_CASES)}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
