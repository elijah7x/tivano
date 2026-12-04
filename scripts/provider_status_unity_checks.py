#!/usr/bin/env python3
"""Offline acceptance checks for unified provider detection, auth status, and install/login UI.

1. Compiles Tivano/Core/Support/JSONValue.swift, Tivano/Core/Models/Provider.swift, and
   Tivano/Core/Support/Shell.swift (with minimal offline shims) using `xcrun swiftc` and verifies:
   - `ProviderKind.supportsSignIn` (including `.dsh == true`, `.zcode == false`, `.tivanoCode == false`,
     and consistency with `loginCommand` and `isAPIKeyBased`)
   - `ProviderKind.installCommand` (non-empty CLI install commands, nil for `.tivanoCode`/`.zcode`)
   - `LoginEnvironment.which` invalidates stale cache entries and re-probes when a cached binary is
     deleted or loses execute permission
2. Verifies source-level invariants across providers, terminal launcher, settings, welcome screen,
   usage card, model picker, and new-thread fallback:
   - `Workspace.terminalExportedEnvironmentKeys` exports `GROK_HOME`, `PI_CODING_AGENT_DIR`,
     `GH_DATA_DIR` and never exports any `KEY`/`SECRET`/`TOKEN` variable
   - `CopilotSession.authentication` and `authStatus` map `no_access` to `.signedOut`
   - `CodexSession.readPlanLimits` classifies authentication errors with `problemKind: .authentication`
   - `OmpCLI` no longer passes `--no-extensions`
   - `SettingsView` uses `provider.supportsSignIn`, `!status.isChecking && !status.isInstalled`,
     `!status.isSignedIn`, `ProviderTerminalActions.shared.launchSignIn`, `DshCLI.installedDesktopApp()`,
     and the `.zcode` Tivano Code shortcut
   - `RootView` uses `status.isSignedIn`, `ProviderTerminalActions.shared.launchSignIn`, and `.dsh` sign-in
   - `UsageViews` gates the Login button on `isInstalled` + `supportsSignIn` and routes CLI login via
     `ProviderTerminalActions.shared.launchSignIn`
   - `EffortSlider` filters `modelList` pins against `available` (`registry.availableProviders`)
   - `ProviderTerminalActions`, `ProviderAccountsSection`, and `AppModel.makeThread` uphold unified status
3. Runs in-memory mutation negative controls to prove the checkers catch historical bugs.

No real network, Keychain, real HOME, or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
PROVIDER_MODEL = ROOT / 'Tivano/Core/Models/Provider.swift'
SHELL_SUPPORT = ROOT / 'Tivano/Core/Support/Shell.swift'
COMPONENTS = ROOT / 'Tivano/UI/Common/Components.swift'
COPILOT_SESSION = ROOT / 'Tivano/Services/Providers/CopilotSession.swift'
CODEX_SESSION = ROOT / 'Tivano/Services/Providers/CodexSession.swift'
OMP_CLI = ROOT / 'Tivano/Services/Providers/OmpCLI.swift'
PROVIDER_REGISTRY = ROOT / 'Tivano/Services/Providers/ProviderRegistry.swift'
PROVIDER_ACCOUNTS = ROOT / 'Tivano/Services/Providers/ProviderAccounts.swift'
PROVIDER_SESSION = ROOT / 'Tivano/Services/Providers/ProviderSession.swift'
ZCODE_CLI = ROOT / 'Tivano/Services/Providers/ZCodeCLI.swift'
DSH_CLI = ROOT / 'Tivano/Services/Providers/DshCLI.swift'
DSH_LOGIN = ROOT / 'Tivano/Services/Providers/DshLogin.swift'
ANTIGRAVITY_SESSION = ROOT / 'Tivano/Services/Providers/AntigravitySession.swift'
PI_CLI = ROOT / 'Tivano/Services/Providers/PiCLI.swift'
PI_CLI_SUPPORT = ROOT / 'Tivano/Services/Providers/PiCLISupport.swift'
CATALOG = ROOT / 'Tivano/Resources/Localizable.xcstrings'
TERMINAL_ACTIONS = ROOT / 'Tivano/App/ProviderTerminalActions.swift'
SETTINGS_VIEW = ROOT / 'Tivano/App/Views/Settings/SettingsView.swift'
ACCOUNTS_SECTION = ROOT / 'Tivano/App/Views/Settings/ProviderAccountsSection.swift'
ROOT_VIEW = ROOT / 'Tivano/App/Views/RootView.swift'
USAGE_VIEWS = ROOT / 'Tivano/App/Views/Usage/UsageViews.swift'
EFFORT_SLIDER = ROOT / 'Tivano/App/Views/Composer/EffortSlider.swift'
APP_MODEL = ROOT / 'Tivano/App/AppModel.swift'

SHIMS_SWIFT = r'''import Darwin
import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum StdioProcess {
    final class DescendantTracker: @unchecked Sendable {
        func start(_ pid: pid_t) {}
        func terminate() {}
    }
}
'''

MAIN_SWIFT = r'''import Darwin
import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func writeExecutable(at url: URL) throws {
    let data = Data("#!/bin/sh\nexit 0\n".utf8)
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

func canonicalPath(_ url: URL?) -> String? {
    url?.resolvingSymlinksInPath().path
}

func runChecks() throws {
    // 1. ProviderKind.supportsSignIn
    expect(ProviderKind.dsh.supportsSignIn == true, "ProviderKind.dsh.supportsSignIn must be true")
    expect(ProviderKind.zcode.supportsSignIn == false, "ProviderKind.zcode.supportsSignIn must be false")
    expect(ProviderKind.tivanoCode.supportsSignIn == false, "ProviderKind.tivanoCode.supportsSignIn must be false")

    for provider in ProviderKind.allCases {
        if !provider.loginCommand.isEmpty {
            expect(provider.supportsSignIn, "\(provider.rawValue) has loginCommand but supportsSignIn is false")
        }
        if provider.isAPIKeyBased {
            expect(!provider.supportsSignIn, "\(provider.rawValue) is API-key based so supportsSignIn must be false")
        }
    }

    // 2. ProviderKind.installCommand
    expect(ProviderKind.tivanoCode.installCommand == nil, "tivanoCode.installCommand must be nil")
    expect(ProviderKind.zcode.installCommand == nil, "zcode.installCommand must be nil")
    let codexInstall = ProviderKind.codex.installCommand?.trimmed ?? ""
    expect(!codexInstall.isEmpty, "codex.installCommand must be non-empty")
    let claudeInstall = ProviderKind.claude.installCommand?.trimmed ?? ""
    expect(!claudeInstall.isEmpty, "claude.installCommand must be non-empty")

    var installCommandCount = 0
    for provider in ProviderKind.allCases {
        if let cmd = provider.installCommand {
            installCommandCount += 1
            expect(!cmd.trimmed.isEmpty, "\(provider.rawValue).installCommand must not be blank")
            expect(!cmd.contains("\n"), "\(provider.rawValue).installCommand must be single-line")
        }
    }
    expect(installCommandCount >= 8, "expected at least 8 CLI providers to define installCommand, got \(installCommandCount)")

    // 3. LoginEnvironment.which cache invalidation on deletion & chmod -x
    guard let workPath = ProcessInfo.processInfo.environment["TIVANO_CHECK_DIR"], !workPath.isEmpty else {
        fputs("FAIL: TIVANO_CHECK_DIR must be set\n", stderr)
        exit(1)
    }
    let root = URL(fileURLWithPath: workPath, isDirectory: true)
    let bin1 = root.appendingPathComponent("bin1", isDirectory: true)
    let bin2 = root.appendingPathComponent("bin2", isDirectory: true)
    try FileManager.default.createDirectory(at: bin1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin2, withIntermediateDirectories: true)

    let toolName = "tivano-check-fake-cli"
    let first = bin1.appendingPathComponent(toolName)
    let second = bin2.appendingPathComponent(toolName)
    try writeExecutable(at: first)
    try writeExecutable(at: second)

    let env = ["PATH": "\(bin1.path):\(bin2.path)"]
    let resolved1 = LoginEnvironment.which(toolName, in: env)
    expect(
        canonicalPath(resolved1) == canonicalPath(first),
        "expected initial which to find \(first.path), got \(resolved1?.path ?? "nil")"
    )

    // Delete first binary: cached path must be invalidated and re-probed to second binary.
    try FileManager.default.removeItem(at: first)
    let resolved2 = LoginEnvironment.which(toolName, in: env)
    expect(
        canonicalPath(resolved2) == canonicalPath(second),
        "expected which after deletion to re-probe \(second.path), got \(resolved2?.path ?? "nil")"
    )

    // Remove execute permission from second binary: cached path must be invalidated and return nil.
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: second.path)
    let resolved3 = LoginEnvironment.which(toolName, in: env)
    expect(
        resolved3 == nil,
        "expected which after chmod 0644 to return nil, got \(resolved3?.path ?? "nil")"
    )

    // Restore execute permission on second binary: must resolve again.
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: second.path)
    let resolved4 = LoginEnvironment.which(toolName, in: env)
    expect(
        canonicalPath(resolved4) == canonicalPath(second),
        "expected which after restoring +x to find \(second.path), got \(resolved4?.path ?? "nil")"
    )
}

do {
    try runChecks()
    print("PASS_SWIFT_HARNESS")
} catch {
    fputs("FAIL: swift harness threw \(error)\n", stderr)
    exit(1)
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def strip_swift_comments_and_mask_strings(source: str) -> tuple[str, str]:
    """Return (code, masked) of identical length to source.

    `code` replaces // and nested /* ... */ comments with spaces (preserving newlines)
    while keeping string literals intact. `masked` also replaces string literal
    contents with spaces so delimiter matching ignores braces/brackets inside strings.
    """
    code_chars: list[str] = []
    mask_chars: list[str] = []
    interp_stack: list[tuple[str, int]] = []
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
            if source[i:i + 4] == '#"""':
                code_chars.extend(source[i:i + 4])
                mask_chars.extend((' ', ' ', ' ', ' '))
                i += 4
                while i < n:
                    if source[i:i + 4] == '"""#':
                        code_chars.extend(source[i:i + 4])
                        mask_chars.extend((' ', ' ', ' ', ' '))
                        i += 4
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if two == '#"':
                code_chars.extend(('#', '"'))
                mask_chars.extend((' ', ' '))
                i += 2
                while i < n:
                    if source[i:i + 2] == '"#':
                        code_chars.extend(('"', '#'))
                        mask_chars.extend((' ', ' '))
                        i += 2
                        break
                    ch = source[i]
                    code_chars.append(ch)
                    mask_chars.append('\n' if ch == '\n' else ' ')
                    i += 1
                continue
            if source[i:i + 3] == '"""':
                in_string = '"""'
                code_chars.extend(('"', '"', '"'))
                mask_chars.extend((' ', ' ', ' '))
                i += 3
                continue
            ch = source[i]
            if ch == '"':
                in_string = '"'
                code_chars.append('"')
                mask_chars.append(' ')
                i += 1
                continue
            if interp_stack:
                if ch == '(':
                    outer, depth = interp_stack[-1]
                    interp_stack[-1] = (outer, depth + 1)
                elif ch == ')':
                    outer, depth = interp_stack[-1]
                    depth -= 1
                    if depth == 0:
                        interp_stack.pop()
                        in_string = outer
                    else:
                        interp_stack[-1] = (outer, depth)
            code_chars.append(ch)
            mask_chars.append(ch)
            i += 1
            continue

        if source[i:i + 2] == r'\(':
            code_chars.extend(('\\', '('))
            mask_chars.extend((' ', ' '))
            interp_stack.append((in_string, 1))
            in_string = None
            i += 2
            continue
        if source[i] == '\\' and i + 1 < n:
            nxt = source[i + 1]
            code_chars.extend(('\\', nxt))
            mask_chars.extend((' ', '\n' if nxt == '\n' else ' '))
            i += 2
            continue
        if in_string == '"""' and source[i:i + 3] == '"""':
            code_chars.extend(('"', '"', '"'))
            mask_chars.extend((' ', ' ', ' '))
            in_string = None
            i += 3
            continue
        if in_string == '"' and source[i] == '"':
            code_chars.append('"')
            mask_chars.append(' ')
            in_string = None
            i += 1
            continue
        ch = source[i]
        code_chars.append(ch)
        mask_chars.append('\n' if ch == '\n' else ' ')
        i += 1

    return ''.join(code_chars), ''.join(mask_chars)


def extract_delimited_block(
    source: str,
    marker: str,
    open_ch: str,
    close_ch: str,
    label: str,
    start_after_equal: bool = False,
) -> str | None:
    code, masked = strip_swift_comments_and_mask_strings(source)
    idx = code.find(marker)
    if idx < 0:
        return None
    if code.find(marker, idx + len(marker)) >= 0:
        return None
    search_from = idx + len(marker)
    if start_after_equal:
        eq = masked.find('=', search_from)
        if eq < 0:
            return None
        search_from = eq + 1
    opening = masked.find(open_ch, search_from)
    if opening < 0:
        return None
    depth = 0
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return code[idx:pos + 1]
    return None


def extract_braced_from_index(code: str, masked: str, start_idx: int) -> tuple[int, int] | None:
    opening = masked.find('{', start_idx)
    if opening < 0:
        return None
    depth = 0
    for pos in range(opening, len(masked)):
        ch = masked[pos]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return opening, pos + 1
    return None


def run_swift_harness() -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    for path in (JSON_VALUE, PROVIDER_MODEL, SHELL_SUPPORT):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-provider-status-unity-') as temp:
        directory = Path(temp)
        shims_path = directory / 'Shims.swift'
        main_path = directory / 'main.swift'
        binary = directory / 'provider-status-unity-checks'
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
            '-enable-upcoming-feature', 'InferIsolatedConformances',
            '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
            '-target', f'{platform.machine()}-apple-macos15.0',
            '-sdk', sdk,
            '-j', '4',
            '-module-cache-path', str(directory / 'cache'),
            str(JSON_VALUE),
            str(PROVIDER_MODEL),
            str(SHELL_SUPPORT),
            str(shims_path),
            str(main_path),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        work_dir = directory / 'which-sandbox'
        work_dir.mkdir(parents=True)
        run_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(work_dir),
            'TMPDIR': str(work_dir) + '/',
            'TIVANO_CHECK_DIR': str(work_dir),
        }
        ran = subprocess.run([str(binary)], cwd=work_dir, env=run_env, capture_output=True, text=True, timeout=30)
        if ran.returncode != 0 or 'PASS_SWIFT_HARNESS' not in ran.stdout:
            detail = (ran.stderr or ran.stdout).strip()
            fail(f'swift harness failed (exit {ran.returncode}):\n{detail[-4000:]}')
    print('PASS: Swift harness verified ProviderKind.supportsSignIn, installCommand, and LoginEnvironment.which cache invalidation')


def check_workspace_exported_keys(text: str) -> list[str]:
    failures: list[str] = []
    block = extract_delimited_block(
        text,
        'private static let terminalExportedEnvironmentKeys',
        '[',
        ']',
        'Components.swift',
        start_after_equal=True,
    )
    if block is None:
        return ['Components.swift: missing unique Workspace.terminalExportedEnvironmentKeys array']
    keys = re.findall(r'"([^"]+)"', block)
    if not keys:
        return ['Components.swift: Workspace.terminalExportedEnvironmentKeys is empty']
    required = ('GROK_HOME', 'PI_CODING_AGENT_DIR', 'GH_DATA_DIR')
    for name in required:
        if name not in keys:
            failures.append(f'Components.swift: Workspace.terminalExportedEnvironmentKeys missing {name!r}')
    forbidden_tokens = ('KEY', 'SECRET', 'TOKEN')
    for key in keys:
        upper = key.upper()
        for forbidden in forbidden_tokens:
            if forbidden in upper:
                failures.append(
                    f'Components.swift: Workspace.terminalExportedEnvironmentKeys must not export secret-like key {key!r}'
                )
    return failures


def find_no_access_if_span(block: str) -> tuple[int, int] | None:
    code, masked = strip_swift_comments_and_mask_strings(block)
    needle = '"no_access"'
    pos = code.find(needle)
    if pos < 0:
        return None
    if not re.search(r'\bif\b', code[:pos]):
        return None
    span = extract_braced_from_index(code, masked, pos + len(needle))
    if span is None:
        return None
    return span


def check_copilot_no_access(text: str) -> list[str]:
    failures: list[str] = []
    auth_fn = extract_delimited_block(text, 'static func authentication(', '{', '}', 'CopilotSession.swift')
    status_fn = extract_delimited_block(text, 'static func authStatus(', '{', '}', 'CopilotSession.swift')
    parse_fn = extract_delimited_block(text, 'private static func parseAuthentication(', '{', '}', 'CopilotSession.swift')

    if auth_fn is None:
        failures.append('CopilotSession.swift: missing unique `static func authentication(`')
    if status_fn is None:
        failures.append('CopilotSession.swift: missing unique `static func authStatus(`')

    target = parse_fn if parse_fn is not None else auth_fn
    if target is not None:
        span = find_no_access_if_span(target)
        if span is None:
            failures.append('CopilotSession: missing `if` branch handling "no_access"')
        else:
            branch = target[span[0]:span[1]]
            if '.signedOut' not in branch or 'return' not in branch:
                failures.append('CopilotSession: "no_access" branch must return .signedOut')
            if '.signedIn(' in branch:
                failures.append('CopilotSession: "no_access" branch must not return .signedIn')

    if parse_fn is not None:
        if auth_fn is not None and 'parseAuthentication(' not in auth_fn:
            failures.append('CopilotSession.authentication: must call `parseAuthentication(`')
        if status_fn is not None and 'parseAuthentication(' not in status_fn:
            failures.append('CopilotSession.authStatus: must call `parseAuthentication(`')
    elif status_fn is not None:
        delegates = 'authentication(' in status_fn and '.signedIn(' not in status_fn
        if not delegates:
            span = find_no_access_if_span(status_fn)
            if span is None:
                failures.append('CopilotSession.authStatus: must delegate to authentication(...) or handle "no_access"')
            else:
                branch = status_fn[span[0]:span[1]]
                if '.signedOut' not in branch or 'return' not in branch or '.signedIn(' in branch:
                    failures.append('CopilotSession.authStatus: "no_access" branch must return .signedOut')
    return failures


def check_codex_read_plan_limits(text: str) -> list[str]:
    failures: list[str] = []
    read_fn = extract_delimited_block(text, 'static func readPlanLimits(', '{', '}', 'CodexSession.swift')
    if read_fn is None:
        return ['CodexSession.swift: missing unique `static func readPlanLimits(`']
    code, masked = strip_swift_comments_and_mask_strings(read_fn)
    catch_match = re.search(r'\bcatch\b', masked)
    if not catch_match:
        return ['CodexSession.readPlanLimits: missing catch block']
    catch_span = extract_braced_from_index(code, masked, catch_match.end())
    if catch_span is None:
        return ['CodexSession.readPlanLimits: unbalanced catch block']
    catch_block = code[catch_span[0]:catch_span[1]]
    full_code, _ = strip_swift_comments_and_mask_strings(text)
    if 'PlanLimits(' in catch_block and 'problemKind:' not in catch_block:
        failures.append('CodexSession.readPlanLimits: catch block constructing PlanLimits must set `problemKind:`')
    if 'PlanLimitsReader.failure(' not in catch_block and '.authentication' not in full_code:
        failures.append('CodexSession.readPlanLimits: authentication errors must classify `problemKind` as `.authentication`')
    return failures


def check_omp_cli(text: str) -> list[str]:
    code, _ = strip_swift_comments_and_mask_strings(text)
    if '"--no-extensions"' in code:
        return ['OmpCLI.swift: must no longer pass "--no-extensions"']
    return []


def check_settings_view(text: str) -> list[str]:
    failures: list[str] = []
    list_status = extract_delimited_block(
        text,
        'private func listStatus(_ provider: ProviderKind) -> ProviderListStatus',
        '{',
        '}',
        'SettingsView.swift',
    )
    if list_status is None:
        failures.append('SettingsView.swift: missing ProviderListColumn.listStatus')
    else:
        if '!status.isSignedIn' not in list_status:
            failures.append('SettingsView.swift: listStatus must check `!status.isSignedIn`')
        if '!provider.isAPIKeyBased && status.auth == .signedOut' in list_status:
            failures.append('SettingsView.swift: listStatus still uses legacy `!provider.isAPIKeyBased && status.auth == .signedOut`')

    section = extract_delimited_block(
        text,
        'private struct ProviderSettingsSection: View',
        '{',
        '}',
        'SettingsView.swift',
    )
    if section is None:
        return [*failures, 'SettingsView.swift: missing ProviderSettingsSection']
    if 'provider.supportsSignIn' not in section:
        failures.append('SettingsView.swift: ProviderSettingsSection must gate showsSignIn with `provider.supportsSignIn`')
    if '!provider.loginCommand.isEmpty' in section:
        failures.append('SettingsView.swift: ProviderSettingsSection must not gate showsSignIn on `!provider.loginCommand.isEmpty`')

    cli_rows = extract_delimited_block(section, 'private func cliManagementRows(', '{', '}', 'SettingsView.swift')
    if cli_rows is None:
        failures.append('SettingsView.swift: missing ProviderSettingsSection.cliManagementRows')
    else:
        if '!status.isChecking && !status.isInstalled' not in cli_rows:
            failures.append('SettingsView.swift: cliManagementRows must guard install row with `!status.isChecking && !status.isInstalled`')
        if 'ProviderTerminalActions.shared.launchSignIn(' not in cli_rows:
            failures.append('SettingsView.swift: cliManagementRows must call `ProviderTerminalActions.shared.launchSignIn(`')
        if 'provider == .zcode' not in cli_rows or 'onOpenTivanoCode' not in cli_rows:
            failures.append('SettingsView.swift: cliManagementRows must include `.zcode` sign-in row opening Tivano Code')

    sign_in_detail = extract_delimited_block(section, 'private func signInDetail(', '{', '}', 'SettingsView.swift')
    if sign_in_detail is None:
        failures.append('SettingsView.swift: missing ProviderSettingsSection.signInDetail')
    else:
        if 'DshCLI.installedDesktopApp()' not in sign_in_detail:
            failures.append('SettingsView.swift: signInDetail must check `DshCLI.installedDesktopApp()`')
        if '"/Applications/DeepSeek Harness.app"' in sign_in_detail:
            failures.append('SettingsView.swift: signInDetail must not hardcode "/Applications/DeepSeek Harness.app"')
    return failures


def check_root_view(text: str) -> list[str]:
    failures: list[str] = []
    ready = extract_delimited_block(text, 'private var readyProviders: [ProviderKind]', '{', '}', 'RootView.swift')
    if ready is None:
        failures.append('RootView.swift: missing WelcomeView.readyProviders')
    else:
        if 'status.isSignedIn' not in ready:
            failures.append('RootView.swift: readyProviders must require `status.isSignedIn`')
        if 'status.auth != .signedOut' in ready:
            failures.append('RootView.swift: readyProviders must not treat `.unknown` as ready via `status.auth != .signedOut`')

    row = extract_delimited_block(text, 'private struct ProviderStatusRow: View', '{', '}', 'RootView.swift')
    if row is None:
        failures.append('RootView.swift: missing ProviderStatusRow')
    else:
        if '!status.isSignedIn' not in row:
            failures.append('RootView.swift: ProviderStatusRow must branch on `!status.isSignedIn`')
        if 'ProviderTerminalActions.shared.launchSignIn(' not in row:
            failures.append('RootView.swift: ProviderStatusRow must call `ProviderTerminalActions.shared.launchSignIn(`')
        if 'provider == .dsh' not in row or '.signIn(.dsh)' not in row:
            failures.append('RootView.swift: ProviderStatusRow must handle `.dsh` sign-in')
        if 'provider == .claude' not in row or '.signIn(.claude)' not in row:
            failures.append('RootView.swift: ProviderStatusRow must route `.claude` through `signIn(.claude)`')
        if 'Workspace.openTerminal(running: provider.loginCommand)' in row:
            failures.append('RootView.swift: ProviderStatusRow must not call raw `Workspace.openTerminal(running: provider.loginCommand)`')
    return failures


def check_usage_views(text: str) -> list[str]:
    failures: list[str] = []
    block = extract_delimited_block(text, 'struct PlanLimitsView: View', '{', '}', 'UsageViews.swift')
    if block is None:
        return ['UsageViews.swift: missing PlanLimitsView']
    if 'registry.status(provider).isInstalled' not in block or 'provider.supportsSignIn' not in block:
        failures.append('UsageViews.swift: PlanLimitsView Login button must require `isInstalled` and `provider.supportsSignIn`')
    if 'ProviderTerminalActions.shared.launchSignIn(' not in block:
        failures.append('UsageViews.swift: PlanLimitsView Login must route CLI providers through `ProviderTerminalActions.shared.launchSignIn(`')
    return failures


def check_effort_slider(text: str) -> list[str]:
    failures: list[str] = []
    entries = extract_delimited_block(
        text,
        'static func entries(_ model: AppModel, including thread: ChatThread?) -> [Entry]',
        '{',
        '}',
        'EffortSlider.swift',
    )
    if entries is None:
        return ['EffortSlider.swift: missing ModelCatalog.entries']
    if 'Set(registry.availableProviders)' not in entries:
        failures.append('EffortSlider.swift: ModelCatalog.entries must compute `Set(registry.availableProviders)`')
    pin_block = extract_delimited_block(entries, 'model.settings.modelList.compactMap', '{', '}', 'EffortSlider.swift')
    if pin_block is None:
        failures.append('EffortSlider.swift: missing `model.settings.modelList.compactMap` block')
    elif 'available.contains(pin.provider)' not in pin_block:
        failures.append('EffortSlider.swift: modelList pins must check `available.contains(pin.provider)`')
    return failures


def check_provider_terminal_actions(text: str) -> list[str]:
    failures: list[str] = []
    sign_in = extract_delimited_block(text, 'func launchSignIn(', '{', '}', 'ProviderTerminalActions.swift')
    if sign_in is None:
        failures.append('ProviderTerminalActions.swift: missing `func launchSignIn(`')
    else:
        if 'ACPSession.miniMaxLoginCommand(' not in sign_in or 'includesMCP: false' not in sign_in:
            failures.append('ProviderTerminalActions.launchSignIn: must resolve MiniMax command with `includesMCP: false`')
        if 'launch(provider: provider, arguments: arguments, fallbackCommand: command, registry: registry)' not in sign_in:
            failures.append('ProviderTerminalActions.launchSignIn: must forward to `launch(...)`')

    refresh = extract_delimited_block(text, 'private static func refreshProvider(', '{', '}', 'ProviderTerminalActions.swift')
    if refresh is None:
        failures.append('ProviderTerminalActions.swift: missing `private static func refreshProvider(`')
    else:
        if 'await LoginEnvironment.load(force: true)' not in refresh:
            failures.append('ProviderTerminalActions.refreshProvider: must call `await LoginEnvironment.load(force: true)`')
        if 'registry.refreshPlanLimits(provider, force: true)' not in refresh or 'registry.refreshCredits(provider, force: true)' not in refresh:
            failures.append('ProviderTerminalActions.refreshProvider: must refresh plan limits and credits when signed in')
    return failures


def check_provider_accounts_section(text: str) -> list[str]:
    block = extract_delimited_block(text, 'private enum AccountSupport', '{', '}', 'ProviderAccountsSection.swift')
    if block is None:
        return ['ProviderAccountsSection.swift: missing AccountSupport']
    if 'account.isDefault' not in block or 'providerStatus.auth == .signedOut' not in block:
        return ['ProviderAccountsSection.swift: AccountSupport must fall back to confirmed registry `.signedOut` for default account when `state?.auth == nil`']
    return []


def check_app_model(text: str) -> list[str]:
    block = extract_delimited_block(text, 'private func makeThread(', '{', '}', 'AppModel.swift')
    if block is None:
        return ['AppModel.swift: missing makeThread']
    if 'status.isInstalled && status.isSignedIn' not in block or 'if !ready.isEmpty' not in block:
        return ['AppModel.swift: makeThread must prefer signed-in `ready` providers before falling back to `installed`']
    if 'providers.availableProviders.contains(pair.provider)' not in block:
        return ['AppModel.swift: makeThread `.pair` branch must check `providers.availableProviders.contains(pair.provider)`']
    return []


def check_provider_registry_and_adapters() -> list[str]:
    import json
    failures: list[str] = []
    reg_text = read_source(PROVIDER_REGISTRY)
    avail = extract_delimited_block(reg_text, 'var availableProviders: [ProviderKind]', '{', '}', 'ProviderRegistry.swift')
    if avail is None or 'statuses[provider]?.isSignedIn != true' not in avail or 'checkedProviders.contains(provider)' not in avail:
        failures.append('ProviderRegistry.availableProviders must exclude checked non-signed-in providers')
    exec_fn = extract_delimited_block(reg_text, 'func executable(for provider: ProviderKind) -> URL?', '{', '}', 'ProviderRegistry.swift')
    if exec_fn is None or 'ZCodeCLI.isValidEntry(' not in exec_fn or '"command-code"' not in exec_fn:
        failures.append('ProviderRegistry.executable(for:) must validate ZCode entries and prefer command-code over cmd')
    grok_fn = extract_delimited_block(reg_text, 'private nonisolated static func grokAuth(', '{', '}', 'ProviderRegistry.swift')
    if grok_fn is None or 'environment["GROK_HOME"]' not in grok_fn or 'hasAPIKey ? .signedIn(' not in grok_fn:
        failures.append('ProviderRegistry.grokAuth must honor GROK_HOME and map XAI_API_KEY fallback to .signedIn')
    tivano_fn = extract_delimited_block(reg_text, 'private func refreshTivanoCode() async', '{', '}', 'ProviderRegistry.swift')
    if tivano_fn is None or 'apiKeyConfigured: true' not in tivano_fn or 'rejectedIDs' not in tivano_fn:
        failures.append('ProviderRegistry.refreshTivanoCode must keep apiKeyConfigured: true and drop only explicitly rejected endpoints')
    codex_fn = extract_delimited_block(reg_text, 'private func codexAuthentication(', '{', '}', 'ProviderRegistry.swift')
    if codex_fn is None or 'CodexSession.readPlanLimits(' not in codex_fn:
        failures.append('ProviderRegistry.codexAuthentication must verify non-API-key Codex logins against readPlanLimits')

    finish_limits = extract_delimited_block(reg_text, 'private func finishPlanLimits(', '{', '}', 'ProviderRegistry.swift')
    if finish_limits is None or 'markAuthenticationExpired(' not in finish_limits:
        failures.append('ProviderRegistry.finishPlanLimits must downgrade expired authentication via markAuthenticationExpired')

    accounts_text = read_source(PROVIDER_ACCOUNTS)
    refresh_acc = extract_delimited_block(accounts_text, 'private func refreshAccount(', '{', '}', 'ProviderAccounts.swift')
    if refresh_acc is None or 'isCodexAuthenticationProblem(' not in refresh_acc or 'onAuthenticationExpired?(' not in refresh_acc:
        failures.append('ProviderAccounts.refreshAccount must directly notify onAuthenticationExpired when Codex authentication fails')

    zcode_text = read_source(ZCODE_CLI)
    if 'static func isValidEntry(' not in zcode_text or 'runtime(entry: entry) != nil' not in zcode_text:
        failures.append('ZCodeCLI.swift must validate runtime(entry:) inside isValidEntry')

    dsh_login_text = read_source(DSH_LOGIN)
    if 'DshCLI.installedDesktopApp()' not in dsh_login_text:
        failures.append('DshLogin.swift must use DshCLI.installedDesktopApp()')

    agy_text = read_source(ANTIGRAVITY_SESSION)
    agy_auth = extract_delimited_block(agy_text, 'static func authStatus(', '{', '}', 'AntigravitySession.swift')
    if agy_auth is None or 'result.succeeded ? .signedIn(nil) : .unknown' in agy_auth:
        failures.append('AntigravitySession.authStatus must not return .signedIn on empty model rows')

    ps_text = read_source(PROVIDER_SESSION)
    if 'ProviderKind.hasCodexDesktopArtifacts()' not in ps_text:
        failures.append('ProviderSession.swift must use ProviderKind.hasCodexDesktopArtifacts()')

    catalog = json.loads(read_source(CATALOG))
    strings = catalog.get('strings', {})
    required_keys = (
        'Signed in as %@ · no Copilot access',
        'API key could not be verified',
        'Open Tivano Code',
        'Add your GLM Coding Plan key to the Z.ai endpoint in Tivano Code.',
        'DeepSeek Harness is not installed. Install it from %@, then refresh in Settings › Provider management.',
    )
    for key in required_keys:
        zh = strings.get(key, {}).get('localizations', {}).get('zh-Hans', {}).get('stringUnit', {}).get('value', '')
        if not zh:
            failures.append(f'Localizable.xcstrings missing zh-Hans translation for {key!r}')
    return failures


def run_negative_controls(
    components_text: str,
    copilot_text: str,
    omp_text: str,
    effort_text: str,
    settings_text: str,
) -> None:
    # Negative control 1: secret-like env var injected into Workspace.terminalExportedEnvironmentKeys.
    components_code, _ = strip_swift_comments_and_mask_strings(components_text)
    key_anchor = components_code.find('private static let terminalExportedEnvironmentKeys')
    eq_pos = components_code.find('=', key_anchor) if key_anchor >= 0 else -1
    bracket_pos = components_code.find('[', eq_pos) if eq_pos >= 0 else -1
    if bracket_pos < 0:
        fail('negative control 1 setup failed: could not locate terminalExportedEnvironmentKeys array')
    mutated_components = (
        components_code[:bracket_pos + 1]
        + '\n        "OPENAI_API_KEY",'
        + components_code[bracket_pos + 1:]
    )
    if mutated_components == components_code or not check_workspace_exported_keys(mutated_components):
        fail('negative control 1 failed: check_workspace_exported_keys did not catch injected OPENAI_API_KEY')

    # Negative control 2: CopilotSession no_access falls back to .signedIn instead of .signedOut.
    copilot_code, _ = strip_swift_comments_and_mask_strings(copilot_text)
    parse_fn = extract_delimited_block(copilot_code, 'private static func parseAuthentication(', '{', '}', 'CopilotSession.swift')
    auth_fn = parse_fn if parse_fn is not None else extract_delimited_block(copilot_code, 'static func authentication(', '{', '}', 'CopilotSession.swift')
    if auth_fn is None:
        fail('negative control 2 setup failed: missing CopilotSession authentication parser')
    span = find_no_access_if_span(auth_fn)
    if span is None:
        fail('negative control 2 setup failed: missing no_access branch in CopilotSession')
    mutated_branch = auth_fn[span[0]:span[1]].replace('.signedOut', '.signedIn(nil)')
    if mutated_branch == auth_fn[span[0]:span[1]]:
        fail('negative control 2 setup failed: could not mutate .signedOut in no_access branch')
    mutated_auth_fn = auth_fn[:span[0]] + mutated_branch + auth_fn[span[1]:]
    mutated_copilot = copilot_code.replace(auth_fn, mutated_auth_fn, 1)
    if mutated_copilot == copilot_code or not check_copilot_no_access(mutated_copilot):
        fail('negative control 2 failed: check_copilot_no_access did not catch no_access returning .signedIn')

    # Negative control 3: OmpCLI re-introduces --no-extensions.
    omp_code, _ = strip_swift_comments_and_mask_strings(omp_text)
    if '"--json"' not in omp_code:
        fail('negative control 3 setup failed: missing "--json" in OmpCLI.swift')
    mutated_omp = omp_code.replace('"--json"', '"--json", "--no-extensions"', 1)
    if mutated_omp == omp_code or not check_omp_cli(mutated_omp):
        fail('negative control 3 failed: check_omp_cli did not catch re-introduced "--no-extensions"')

    # Negative control 4: EffortSlider drops available provider gate for modelList pins.
    pin_guard = 'guard model.settings.isEnabled(pin.provider), available.contains(pin.provider) else { return nil }'
    if pin_guard not in effort_text:
        fail('negative control 4 setup failed: missing modelList pin availability guard in EffortSlider.swift')
    mutated_effort = effort_text.replace(
        pin_guard,
        'guard model.settings.isEnabled(pin.provider) else { return nil }',
        1,
    )
    if mutated_effort == effort_text or not check_effort_slider(mutated_effort):
        fail('negative control 4 failed: check_effort_slider did not catch missing available check on modelList')

    # Negative control 5: SettingsView reverts checking guard on Install row.
    install_guard = 'if !status.isChecking && !status.isInstalled {'
    if install_guard not in settings_text:
        fail('negative control 5 setup failed: missing checking guard on Install row in SettingsView.swift')
    mutated_settings = settings_text.replace(install_guard, 'if !status.isInstalled {', 1)
    if mutated_settings == settings_text or not check_settings_view(mutated_settings):
        fail('negative control 5 failed: check_settings_view did not catch Install row flicker regression')

    print('PASS: 5 in-memory negative controls caught every injected regression')


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')

    run_swift_harness()

    components_text = read_source(COMPONENTS)
    copilot_text = read_source(COPILOT_SESSION)
    codex_text = read_source(CODEX_SESSION)
    omp_text = read_source(OMP_CLI)
    terminal_actions_text = read_source(TERMINAL_ACTIONS)
    settings_text = read_source(SETTINGS_VIEW)
    accounts_text = read_source(ACCOUNTS_SECTION)
    root_text = read_source(ROOT_VIEW)
    usage_text = read_source(USAGE_VIEWS)
    effort_text = read_source(EFFORT_SLIDER)
    app_model_text = read_source(APP_MODEL)

    failures: list[str] = []
    failures.extend(check_workspace_exported_keys(components_text))
    failures.extend(check_copilot_no_access(copilot_text))
    failures.extend(check_codex_read_plan_limits(codex_text))
    failures.extend(check_omp_cli(omp_text))
    failures.extend(check_settings_view(settings_text))
    failures.extend(check_root_view(root_text))
    failures.extend(check_usage_views(usage_text))
    failures.extend(check_effort_slider(effort_text))
    failures.extend(check_provider_terminal_actions(terminal_actions_text))
    failures.extend(check_provider_accounts_section(accounts_text))
    failures.extend(check_app_model(app_model_text))
    failures.extend(check_provider_registry_and_adapters())

    if failures:
        for item in failures:
            print(f'FAIL: {item}', file=sys.stderr)
        return 1

    run_negative_controls(components_text, copilot_text, omp_text, effort_text, settings_text)
    print('PASS: provider_status_unity_checks')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
