#!/usr/bin/env python3
"""Offline guard: `agy acp` launch flags and ACP mode mapping stay aligned with Tivano modes.

Interactive Antigravity chats run over `agy acp` in `ACPSession` rather than
headless stream-json with `--settings` / `--mode` flags. `launchArguments(logFileURL:)` (via `antigravityLaunchArguments(logFileURL:)`)
launches `agy acp --add-dir <cwd> [--log-file <path>]` and appends
`--dangerously-skip-permissions` only for `.fullAccess`. Mode selection happens
over ACP in `updateAntigravitySelection`: `.plan` interaction selects `"plan"`,
otherwise `.supervised` -> `"default"`, `.autoAcceptEdits` -> `"accept-edits"`,
`.auto` -> `"auto"`, and `.fullAccess` -> `"default"`. The source assertions fail
loudly if markers drift or stream-json mode probes return, and the extracted
launch-argument and mode-mapping blocks are compiled and executed against every
`(RuntimeMode, InteractionMode)` combination.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
ACP_AGY = ROOT / 'Tivano/Services/Providers/ACPSession+Antigravity.swift'
ACP_CAP = ROOT / 'Tivano/Services/Providers/ACPCapabilities.swift'
SESSION = ROOT / 'Tivano/Services/Providers/AntigravitySession.swift'

LAUNCH_SIG = 'launchArguments(logFileURL: URL?) -> [String]'
AGY_LAUNCH_SIG = 'antigravityLaunchArguments(logFileURL: URL?) -> [String]'
START_SIG = 'start(applyingSelection: Bool) async throws -> String'
UPDATE_SELECTION_SIG = 'updateSelection('
AGY_SELECTION_SIG = 'updateAntigravitySelection('

SWIFT_TEMPLATE = r'''import Foundation

enum ProviderKind {
    case antigravity
    case other
}

enum RuntimeMode {
    case supervised
    case autoAcceptEdits
    case auto
    case fullAccess
}

enum InteractionMode {
    case build
    case plan
}

struct SessionConfiguration {
    var provider: ProviderKind = .antigravity
    var runtimeMode: RuntimeMode
    var additionalDirectories: [String] = []
}

struct LaunchHarness {
    var configuration: SessionConfiguration
    var workingDirectory: String

__AGY_LAUNCH_FN__

    func launchArguments(logFileURL: URL?) -> [String] {
        switch configuration.provider {
__LAUNCH_BRANCH__
        default:
            []
        }
    }
}

struct ModeHarness {
    func wantedMode(runtimeMode: RuntimeMode, interaction: InteractionMode) -> String {
__WANTED_MODE_BLOCK__
        return wantedMode
    }
}

func expectArgs(_ actual: [String], _ expected: [String], _ label: String) {
    precondition(actual == expected, "\(label): expected \(expected), got \(actual)")
}

func expectMode(_ actual: String, _ expected: String, _ label: String) {
    precondition(actual == expected, "\(label): expected \(expected), got \(actual)")
}

@main struct Checks {
    static func main() {
        let cwd = "/tmp/work"
        let logURL = URL(fileURLWithPath: "/tmp/agy.log")
        let baseWithLog = ["acp", "--add-dir", cwd, "--log-file", logURL.path]
        let baseWithoutLog = ["acp", "--add-dir", cwd]

        for mode in [RuntimeMode.supervised, .autoAcceptEdits, .auto] {
            let harness = LaunchHarness(configuration: SessionConfiguration(runtimeMode: mode), workingDirectory: cwd)
            expectArgs(harness.launchArguments(logFileURL: logURL), baseWithLog, "\(mode) + log")
            expectArgs(harness.launchArguments(logFileURL: nil), baseWithoutLog, "\(mode) + no log")
        }

        let fullAccessHarness = LaunchHarness(configuration: SessionConfiguration(runtimeMode: .fullAccess), workingDirectory: cwd)
        expectArgs(fullAccessHarness.launchArguments(logFileURL: logURL),
                   baseWithLog + ["--dangerously-skip-permissions"], "fullAccess + log")
        expectArgs(fullAccessHarness.launchArguments(logFileURL: nil),
                   baseWithoutLog + ["--dangerously-skip-permissions"], "fullAccess + no log")

        let extraDirsHarness = LaunchHarness(
            configuration: SessionConfiguration(
                runtimeMode: .autoAcceptEdits,
                additionalDirectories: ["/tmp/extra-a", cwd, "/tmp/extra-a", "/tmp/extra-b"]
            ),
            workingDirectory: cwd
        )
        expectArgs(
            extraDirsHarness.launchArguments(logFileURL: logURL),
            ["acp", "--add-dir", cwd, "--add-dir", "/tmp/extra-a", "--add-dir", "/tmp/extra-b", "--log-file", logURL.path],
            "additionalDirectories deduplicated + log"
        )

        let modeHarness = ModeHarness()
        expectMode(modeHarness.wantedMode(runtimeMode: .supervised, interaction: .build), "default", "supervised + build")
        expectMode(modeHarness.wantedMode(runtimeMode: .supervised, interaction: .plan), "plan", "supervised + plan")
        expectMode(modeHarness.wantedMode(runtimeMode: .autoAcceptEdits, interaction: .build), "accept-edits", "autoAcceptEdits + build")
        expectMode(modeHarness.wantedMode(runtimeMode: .autoAcceptEdits, interaction: .plan), "plan", "autoAcceptEdits + plan")
        expectMode(modeHarness.wantedMode(runtimeMode: .auto, interaction: .build), "auto", "auto + build")
        expectMode(modeHarness.wantedMode(runtimeMode: .auto, interaction: .plan), "plan", "auto + plan")
        expectMode(modeHarness.wantedMode(runtimeMode: .fullAccess, interaction: .build), "default", "fullAccess + build")
        expectMode(modeHarness.wantedMode(runtimeMode: .fullAccess, interaction: .plan), "plan", "fullAccess + plan")

        print("PASS: agy acp launch args and ACP mode mapping match supervised/accept-edits/auto/fullAccess/plan.")
    }
}
'''


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path):
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def label_for(path):
    return str(path.relative_to(ROOT)) if isinstance(path, Path) else str(path)


def between(text, start, end, path=ACP):
    for marker in (start, end):
        count = text.count(marker)
        if count != 1:
            fail(f'{label_for(path)}: marker {marker!r} found {count} times, expected 1')
    start_index = text.index(start)
    end_index = text.index(end)
    if end_index <= start_index:
        fail(f'{label_for(path)}: marker {end!r} appears before {start!r}')
    return text[start_index:end_index]


def extract_block_at(text, start, search_from, marker, path=ACP):
    opening = text.find('{', search_from)
    if opening < 0:
        fail(f'{label_for(path)}: no opening brace for {marker!r}')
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
    fail(f'{label_for(path)}: no closing brace for {marker!r}')


def extract_block(text, marker, path=ACP):
    count = text.count(marker)
    if count != 1:
        fail(f'{label_for(path)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    search_from = start + len(marker) - (1 if marker.endswith('{') else 0)
    return extract_block_at(text, start, search_from, marker, path=path)


def extract_func(text, signature, path=ACP, static=False):
    prefix = r'(?:(?:private|fileprivate|internal)\s+)?' + (r'static\s+' if static else '') + r'func\s+'
    pattern = re.compile(r'(?m)^[ \t]*' + prefix + re.escape(signature))
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        fail(f'{label_for(path)}: function {signature!r} found {len(matches)} times, expected 1')
    match = matches[0]
    search_from = match.end() - (1 if signature.endswith('{') else 0)
    return extract_block_at(text, match.start(), search_from, signature, path=path)


def require(snippet, tokens, label, path=ACP):
    for token in tokens:
        if token not in snippet:
            fail(f'{label_for(path)}: {label} is missing {token!r}')


def check_sources():
    acp = source(ACP)
    acp_agy = source(ACP_AGY) if ACP_AGY.is_file() else ''
    acp_all = acp + ('\n' + acp_agy if acp_agy else '')
    session = source(SESSION)

    start_fn = extract_func(acp, START_SIG, ACP)
    require(
        start_fn,
        [
            'launchArguments(logFileURL: logFileURL)',
            'try Task.checkCancellation()',
            'guard !isStopping else { throw ProviderError.notRunning }',
            'applySelection(',
        ],
        'start(applyingSelection:)',
    )

    launch_fn = extract_func(acp, LAUNCH_SIG, ACP)
    case_matches = list(re.finditer(r'(?m)^[ \t]*(?:case\b[^:]*:|default\s*:)', launch_fn))
    launch_branch = None
    for idx, match in enumerate(case_matches):
        if match.group(0).strip() == 'case .antigravity:':
            end = case_matches[idx + 1].start() if idx + 1 < len(case_matches) else launch_fn.rfind('}')
            launch_branch = launch_fn[match.start():end]
            break
    if launch_branch is None:
        fail(f'{ACP.relative_to(ROOT)}: launchArguments() is missing case .antigravity:')
    if 'antigravityLaunchArguments(logFileURL: logFileURL)' not in launch_branch:
        fail(f'{ACP.relative_to(ROOT)}: launchArguments() .antigravity branch must delegate to antigravityLaunchArguments(logFileURL:)')
    agy_launch_fn = extract_func(acp_all, AGY_LAUNCH_SIG, 'ACPSession(+Antigravity)')
    require(
        agy_launch_fn,
        [
            '"acp"',
            '"--add-dir"',
            'workingDirectory',
            '"--log-file"',
            'logFileURL.path',
            'configuration.runtimeMode == .fullAccess',
            '"--dangerously-skip-permissions"',
        ],
        'antigravityLaunchArguments()',
        path='ACPSession(+Antigravity)',
    )
    for forbidden in ('"--settings"', '"--mode"', 'agentMode'):
        if forbidden in agy_launch_fn:
            fail(f'antigravityLaunchArguments must not carry stream-json flag {forbidden!r}')

    update_selection_fn = extract_func(acp, UPDATE_SELECTION_SIG, ACP)
    require(
        update_selection_fn,
        [
            'if configuration.provider == .antigravity',
            'try await updateAntigravitySelection(',
        ],
        'updateSelection()',
    )

    agy_selection_fn = extract_func(acp_all, AGY_SELECTION_SIG, 'ACPSession(+Antigravity)')
    require(
        agy_selection_fn,
        [
            'if interaction == .plan',
            'wantedMode = "plan"',
            'case .supervised: "default"',
            'case .autoAcceptEdits: "accept-edits"',
            'case .auto: "auto"',
            'case .fullAccess: "default"',
            'guard availableModeIDs.contains(wantedMode) else {',
            'Antigravity did not offer the requested permission or plan mode.',
            'if wantedMode != currentMode',
            'setConfigOption(modeConfigID, value: wantedMode)',
            'deadlineRequest(connection, "session/set_mode"',
            'try checkSelectionActive(generation)',
        ],
        'updateAntigravitySelection()',
        path='ACPSession(+Antigravity)',
    )

    wanted_mode_block = between(
        agy_selection_fn,
        'let wantedMode: String',
        '// A missing mode would leave the turn',
        path='ACPSession(+Antigravity)',
    )

    for removed in ('supportsSettingsFlag', 'AntigravitySettingsFlagCache', 'modeArguments'):
        if removed in session:
            fail(f'{SESSION.relative_to(ROOT)}: removed stream-json mode helper {removed!r} must not return')

    return launch_branch, agy_launch_fn, wanted_mode_block


def check_behaviour(launch_branch, agy_launch_fn, wanted_mode_block):
    for placeholder in ('__LAUNCH_BRANCH__', '__AGY_LAUNCH_FN__', '__WANTED_MODE_BLOCK__'):
        if placeholder not in SWIFT_TEMPLATE:
            fail(f'SWIFT_TEMPLATE is missing {placeholder} placeholder')
    swift_source = (
        SWIFT_TEMPLATE
        .replace('__LAUNCH_BRANCH__', launch_branch)
        .replace('__AGY_LAUNCH_FN__', agy_launch_fn)
        .replace('__WANTED_MODE_BLOCK__', wanted_mode_block)
    )
    with tempfile.TemporaryDirectory(prefix='tivano-antigravity-mode-') as temp:
        directory = Path(temp)
        swift, binary = directory / 'Checks.swift', directory / 'checks'
        swift.write_text(swift_source, encoding='utf-8')
        build = subprocess.run(
            ['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library', str(swift), '-o', str(binary)],
            capture_output=True,
            text=True,
        )
        if build.returncode != 0:
            fail(f'extracted ACP mode mapping does not compile:\n{build.stderr.strip()}')
        run = subprocess.run([str(binary)], capture_output=True, text=True)
        if run.returncode != 0:
            fail(f'ACP mode mapping is wrong:\n{(run.stderr or run.stdout).strip()}')
        print(run.stdout.strip())


def main():
    launch_branch, agy_launch_fn, wanted_mode_block = check_sources()
    check_behaviour(launch_branch, agy_launch_fn, wanted_mode_block)


if __name__ == '__main__':
    main()
