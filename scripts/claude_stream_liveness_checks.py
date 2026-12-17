#!/usr/bin/env python3
"""Offline fake-peer and invariant checks for Claude stream liveness, silent-thinking watchdog, and popover flags.

Verifies:
1. Production ClaudeSession stream handling + StdioProcess + StreamCoalescing.claudeStreamJSON
   against a real offline fake-peer child process speaking `--output-format stream-json`:
   - Redacted thinking_delta (empty thinking or omitted thinking + estimated_tokens),
     signature_delta, input_json_delta (with no blockIDs[index]), hidden tool_use,
     content_block_stop, message_delta, and non-error system/top-level estimated_tokens frames
     all emit ProviderEvent.streamActivity(thinkingTokens:).
   - Negative controls: api_retry, is_error, warning, and error-carrying frames never emit
     streamActivity.
   - ClaudeSession.lastOutputAt exposes process?.lastOutputAt once the child writes stdout.
   - StreamCoalescing.claudeStreamJSON preserves max(estimated_tokens) and sums
     estimated_tokens_delta across coalesced thinking_delta frames.
2. Runtime & HydraWatchdog decoupled liveness vs visible-idle clocks, 30-minute silent-thinking
   backstop, EphemeralAgentRunner exhaustiveness, HydraReportFlagsRows stopped/failed guard,
   and Localizable.xcstrings zh-Hans localization.

Offline only; touches no network, Keychain, or user data; cleans up temp dir and child processes.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get('TIVANO_CHECK_ROOT') or Path(__file__).resolve().parents[1]).resolve()

JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
STDIO_FRAMER = ROOT / 'Tivano/Core/Support/StdioFramer.swift'
STREAM_COALESCING = ROOT / 'Tivano/Core/Support/StreamCoalescing.swift'
STDIO_PROCESS = ROOT / 'Tivano/Core/Support/StdioProcess.swift'
PROVIDER_SESSION = ROOT / 'Tivano/Services/Providers/ProviderSession.swift'
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'
THREAD_RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
THREAD_RUNTIME_HYDRA = ROOT / 'Tivano/App/Runtime/ThreadRuntime+Hydra.swift'
APP_MODEL_HYDRA = ROOT / 'Tivano/App/AppModel+Hydra.swift'
EPHEMERAL_RUNNER = ROOT / 'Tivano/App/Control/EphemeralAgentRunner.swift'
HYDRA_POPOVER = ROOT / 'Tivano/App/Views/Chat/HydraReportsPopover.swift'
XCSTRINGS = ROOT / 'Tivano/Resources/Localizable.xcstrings'

SILENT_THINKING_NOTE = 'Stopped by Tivano: 30 minutes of thinking without any edits or tool calls.'


def block_body_at(text: str, start: int, search_from: int) -> str | None:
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


def extract_unique_declaration(text: str, marker: str, label: str, failures: list[str]) -> str | None:
    count = text.count(marker)
    if count != 1:
        failures.append(f'{label}: expected marker {marker!r} once, found {count}')
        return None
    pos = text.find(marker)
    start = text.rfind('\n', 0, pos) + 1
    body = block_body_at(text, start, pos + len(marker) - (1 if marker.endswith('{') else 0))
    if body is None:
        failures.append(f'{label}: unterminated block for {marker!r}')
        return None
    return body + '\n'


def fail_all(failures: list[str]) -> None:
    for failure in failures:
        print(f'FAIL: {failure}', file=sys.stderr)
    raise SystemExit(1)


FAKE_PEER_PY = r"""#!/usr/bin/env python3
import json
import sys

def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    if msg.get("type") == "user":
        frames = [
            {"type": "stream_event", "event": {"type": "message_start", "message": {"id": "msg_1"}}},
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "", "estimated_tokens": 1200, "estimated_tokens_delta": 1200}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "estimated_tokens": 4500}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sig_1"}}},
            {"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}},
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "redacted_thinking"}}},
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 2, "content_block": {"type": "tool_use", "id": "toolu_write", "name": "Write"}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 2, "delta": {"type": "input_json_delta", "partial_json": "{\"file_path\":\"hero.html\"}"}}},
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 3, "content_block": {"type": "tool_use", "id": "toolu_todo", "name": "TodoWrite"}}},
            {"type": "stream_event", "event": {"type": "message_delta", "delta": {"stop_reason": "tool_use"}}},
            {"type": "system", "subtype": "thinking_token_estimate", "estimated_tokens": 9800, "estimated_tokens_delta": 5300},
            {"type": "thinking_token_estimate", "estimated_tokens": 12000},
            # Negative controls: must NOT emit streamActivity
            {"type": "system", "subtype": "api_retry", "estimated_tokens": 99999},
            {"type": "system", "subtype": "error", "is_error": True, "estimated_tokens": 88888},
            {"type": "warning", "level": "warning", "estimated_tokens": 77777},
            {"type": "system", "subtype": "status", "error": "overloaded", "estimated_tokens": 66666},
            # Normal visible text must still flow as messageDelta
            {"type": "stream_event", "event": {"type": "content_block_start", "index": 4, "content_block": {"type": "text", "text": ""}}},
            {"type": "stream_event", "event": {"type": "content_block_delta", "index": 4, "delta": {"type": "text_delta", "text": "visible reply"}}},
            {"type": "result", "subtype": "success"},
        ]
        for frame in frames:
            emit(frame)
        break
"""


def build_swift_harness(claude_source: str, failures: list[str]) -> str | None:
    extracted = []
    for marker in (
        '    private struct StreamState {',
        '    var lastOutputAt: Date?',
        '    private func handle(_ message: JSONValue) async {',
        '    private func handleSystem(_ message: JSONValue, sink: (ProviderEvent) -> Void) {',
        '    private static func isErrorOrWarningFrame(_ message: JSONValue) -> Bool {',
        '    private func emitStreamActivityIfEstimatedTokens(_ message: JSONValue, sink: (ProviderEvent) -> Void) {',
        '    private func handleStreamEvent(_ event: JSONValue, stream: inout StreamState, sink: (ProviderEvent) -> Void) {',
    ):
        part = extract_unique_declaration(claude_source, marker, 'ClaudeSession.swift', failures)
        if part is None:
            return None
        extracted.append(part)

    methods_code = '\n'.join(extracted)
    return f"""import Foundation

enum AppText {{
    static func localized(_ key: String) -> String {{ key }}
}}

enum ProviderError: Error {{
    case failed(String)
}}

enum TurnStatus: Sendable {{
    case running, completed, failed, interrupted
}}

struct Notice: Sendable {{
    enum Level: Sendable {{ case info, warning, error }}
    var level: Level
    var message: String
}}

struct ToolCall: Sendable {{
    enum Kind: Sendable {{ case edit, other }}
    var kind: Kind
    var title: String
}}

enum UsageLimitSignal {{
    static func format(_ date: Date) -> String {{ "\\(Int(date.timeIntervalSince1970))" }}
}}

struct PendingReplies {{
    func resolve(_ id: String, _ value: JSONValue) {{}}
    func fail(_ id: String, _ error: Error) {{}}
}}

enum ProviderEvent: Sendable {{
    case sessionReady(sessionID: String)
    case turnStarted(providerTurnID: String?)
    case backgroundTasks([String])
    case messageDelta(id: String, text: String)
    case reasoningDelta(id: String, text: String)
    case streamActivity(thinkingTokens: Int?)
    case toolStarted(id: String, call: ToolCall)
    case requestResolved(id: String)
    case notice(Notice)
    case usageLimit(resetsAt: Date?)
    indirect case agentEvent(agentID: String, ProviderEvent)
    case agentProgress(agentID: String, summary: String?, lastTool: String?, tokens: Int?, toolCalls: Int?)
    case agentFinished(agentID: String, status: TurnStatus, summary: String?)
}}

@MainActor
final class ClaudeProbe {{
    var onEvent: ((ProviderEvent) -> Void)?
    var process: StdioProcess?
    var sessionID: String?
    var pendingControl = PendingReplies()
    var pendingTools: [String: String] = [:]
    var toolNames: [String: String] = [:]
    private var mainStream = StreamState()
    private var agentStreams: [String: StreamState] = [:]
    var agentsByTask: [String: String] = [:]
    var backgroundTasks: [(id: String, description: String)] = []
    var activeNativeTasks: Set<String> = []
    var turnActive = true
    var interruptRequested = false
    var isStarted = true
    var sawResult = false

    private lazy var leadSink: (ProviderEvent) -> Void = {{ [weak self] event in self?.onEvent?(event) }}
    private func agentSink(_ agentID: String) -> (ProviderEvent) -> Void {{
        {{ [weak self] event in self?.onEvent?(.agentEvent(agentID: agentID, event)) }}
    }}

    func handleControlRequest(_ message: JSONValue) {{}}
    private func handleAssistant(_ message: JSONValue, stream: inout StreamState, sink: (ProviderEvent) -> Void) {{}}
    func handleToolResults(_ message: JSONValue, sink: (ProviderEvent) -> Void) async {{}}
    func handleResult(_ message: JSONValue) {{ sawResult = true; turnActive = false }}
    func invalidateContextUsage() {{}}
    func handleTaskStarted(_ message: JSONValue) {{}}
    func toolCall(name: String, input: JSONValue) -> ToolCall? {{
        if name == "TodoWrite" {{ return nil }}
        return ToolCall(kind: name == "Write" ? .edit : .other, title: name)
    }}

{methods_code}

    func run(peer: URL) async throws {{
        let proc = StdioProcess(
            executable: peer,
            arguments: [],
            directory: peer.deletingLastPathComponent(),
            environment: ProcessInfo.processInfo.environment,
            coalescing: .claudeStreamJSON
        )
        self.process = proc
        if self.lastOutputAt != nil {{
            fputs("FAIL: lastOutputAt must be nil before process outputs\\n", stderr)
            exit(1)
        }}
        var activities: [Int?] = []
        var visibleTexts: [String] = []
        var startedTools: [String] = []
        self.onEvent = {{ event in
            switch event {{
            case .streamActivity(let tokens):
                activities.append(tokens)
            case .messageDelta(_, let text):
                if !text.isEmpty {{ visibleTexts.append(text) }}
            case .toolStarted(let id, _):
                startedTools.append(id)
            default:
                break
            }}
        }}
        try proc.start()
        proc.send(["type": "user", "message": ["role": "user", "content": "go"]])
        for await message in proc.messages {{
            await self.handle(message)
        }}
        proc.terminate()

        guard self.sawResult else {{
            fputs("FAIL: fake peer never reached result frame\\n", stderr)
            exit(1)
        }}
        guard self.lastOutputAt != nil else {{
            fputs("FAIL: ClaudeSession.lastOutputAt stayed nil after fake peer stdout\\n", stderr)
            exit(1)
        }}
        let nonNilTokens = activities.compactMap {{ $0 }}
        for expected in [1200, 4500, 9800, 12000] {{
            guard nonNilTokens.contains(expected) else {{
                fputs("FAIL: missing expected streamActivity token estimate \\(expected); got \\(nonNilTokens)\\n", stderr)
                exit(1)
            }}
        }}
        for forbidden in [99999, 88888, 77777, 66666] {{
            guard !nonNilTokens.contains(forbidden) else {{
                fputs("FAIL: negative-control error/retry frame leaked streamActivity \\(forbidden)\\n", stderr)
                exit(1)
            }}
        }}
        // Expected 13 activity signals: message_start, empty thinking start, 2 thinking_deltas,
        // signature_delta, content_block_stop, redacted_thinking start, input_json_delta,
        // hidden TodoWrite start, message_delta, system thinking_token_estimate,
        // top-level thinking_token_estimate, and empty text start.
        guard activities.count >= 12 else {{
            fputs("FAIL: expected at least 12 streamActivity events (including input_json_delta/signature_delta/hidden tool), got \\(activities.count): \\(activities)\\n", stderr)
            exit(1)
        }}
        guard startedTools == ["toolu_write"] else {{
            fputs("FAIL: unexpected startedTools: \\(startedTools)\\n", stderr)
            exit(1)
        }}
        guard visibleTexts == ["visible reply"] else {{
            fputs("FAIL: visible text delta broken: \\(visibleTexts)\\n", stderr)
            exit(1)
        }}
    }}
}}

func checkCoalescingEstimatedTokens() {{
    let rule = StreamCoalescing.claudeStreamJSON
    var lhs: JSONValue = [
        "type": "stream_event",
        "session_id": "s1",
        "event": [
            "type": "content_block_delta",
            "index": 0,
            "delta": [
                "type": "thinking_delta",
                "thinking": "",
                "estimated_tokens": 1200,
                "estimated_tokens_delta": 400,
            ],
        ],
    ]
    let rhs: JSONValue = [
        "type": "stream_event",
        "session_id": "s1",
        "event": [
            "type": "content_block_delta",
            "index": 0,
            "delta": [
                "type": "thinking_delta",
                "thinking": "",
                "estimated_tokens": 2500,
                "estimated_tokens_delta": 600,
            ],
        ],
    ]
    guard rule.key(lhs) != nil, rule.key(lhs) == rule.key(rhs) else {{
        fputs("FAIL: thinking_delta keys should match for coalescing\\n", stderr)
        exit(1)
    }}
    guard rule.mergeInto(&lhs, appending: rhs) else {{
        fputs("FAIL: mergeInto failed for adjacent empty thinking_delta frames\\n", stderr)
        exit(1)
    }}
    guard lhs["event"]?["delta"]?["estimated_tokens"]?.int == 2500 else {{
        fputs("FAIL: expected merged estimated_tokens == 2500, got \\(String(describing: lhs["event"]?["delta"]?["estimated_tokens"]))\\n", stderr)
        exit(1)
    }}
    guard lhs["event"]?["delta"]?["estimated_tokens_delta"]?.int == 1000 else {{
        fputs("FAIL: expected merged estimated_tokens_delta == 1000, got \\(String(describing: lhs["event"]?["delta"]?["estimated_tokens_delta"]))\\n", stderr)
        exit(1)
    }}

    // Lower rhs estimated_tokens must not regress max, and missing rhs estimated_tokens preserves lhs.
    let lower: JSONValue = [
        "type": "stream_event",
        "session_id": "s1",
        "event": [
            "type": "content_block_delta",
            "index": 0,
            "delta": [
                "type": "thinking_delta",
                "thinking": "",
                "estimated_tokens": 1800,
            ],
        ],
    ]
    guard rule.mergeInto(&lhs, appending: lower),
          lhs["event"]?["delta"]?["estimated_tokens"]?.int == 2500 else {{
        fputs("FAIL: lower estimated_tokens regressed max\\n", stderr)
        exit(1)
    }}
    let textOnly: JSONValue = [
        "type": "stream_event",
        "session_id": "s1",
        "event": [
            "type": "content_block_delta",
            "index": 0,
            "delta": [
                "type": "thinking_delta",
                "thinking": "summary",
            ],
        ],
    ]
    guard rule.mergeInto(&lhs, appending: textOnly),
          lhs["event"]?["delta"]?["estimated_tokens"]?.int == 2500,
          lhs["event"]?["delta"]?["thinking"]?.string == "summary" else {{
        fputs("FAIL: coalescing text-only thinking_delta lost prior estimated_tokens or text\\n", stderr)
        exit(1)
    }}
}}

@main
struct Main {{
    static func main() async {{
        checkCoalescingEstimatedTokens()
        guard CommandLine.arguments.count == 2 else {{
            fputs("FAIL: missing fake peer path argument\\n", stderr)
            exit(1)
        }}
        let peer = URL(fileURLWithPath: CommandLine.arguments[1])
        do {{
            let probe = await MainActor.run {{ ClaudeProbe() }}
            try await probe.run(peer: peer)
            print("PASS: fake-peer ClaudeSession streamActivity, lastOutputAt, negative controls, and StreamCoalescing estimated_tokens")
        }} catch {{
            fputs("FAIL: probe threw \\(error)\\n", stderr)
            exit(1)
        }}
    }}
}}
"""


def check_static_invariants(failures: list[str]) -> None:
    provider = PROVIDER_SESSION.read_text(encoding='utf-8')
    if 'case streamActivity(thinkingTokens: Int?)' not in provider:
        failures.append('ProviderSession.swift must declare `case streamActivity(thinkingTokens: Int?)`')

    runtime_hydra = THREAD_RUNTIME_HYDRA.read_text(encoding='utf-8')
    for marker in (
        'var hydraVisibleIdleSeconds: TimeInterval',
        'func resetHydraWatchdogClocks()',
        'func noteHydraStreamActivity(thinkingTokens: Int?)',
    ):
        if marker not in runtime_hydra:
            failures.append(f'ThreadRuntime+Hydra.swift is missing `{marker}`')

    stream_note_body = extract_unique_declaration(
        runtime_hydra, '    func noteHydraStreamActivity(thinkingTokens: Int?) {',
        'ThreadRuntime+Hydra.swift', failures,
    )
    if stream_note_body is not None:
        if 'hydraLastEventAt = .now' not in stream_note_body:
            failures.append('noteHydraStreamActivity must refresh hydraLastEventAt = .now')
        if 'hydraLastVisibleEventAt' in stream_note_body:
            failures.append('noteHydraStreamActivity must NOT modify hydraLastVisibleEventAt')

    head_event_body = extract_unique_declaration(
        runtime_hydra, '    func noteHydraHeadEvent(edits: Int = 0, tool: Bool = false) {',
        'ThreadRuntime+Hydra.swift', failures,
    )
    if head_event_body is not None and 'resetHydraWatchdogClocks()' not in head_event_body:
        failures.append('noteHydraHeadEvent must call resetHydraWatchdogClocks()')

    runtime = THREAD_RUNTIME.read_text(encoding='utf-8')
    if '@ObservationIgnored var hydraLastVisibleEventAt: Date?' not in runtime:
        failures.append('ThreadRuntime.swift must declare `@ObservationIgnored var hydraLastVisibleEventAt: Date?`')
    if 'case .streamActivity(let thinkingTokens):' not in runtime or 'noteHydraStreamActivity(thinkingTokens: thinkingTokens)' not in runtime:
        failures.append('ThreadRuntime.swift must route `.streamActivity` to `noteHydraStreamActivity(thinkingTokens:)`')
    if runtime.count('resetHydraWatchdogClocks()') < 3:
        failures.append('ThreadRuntime.swift must call `resetHydraWatchdogClocks()` across brief/turn resets')

    runner = EPHEMERAL_RUNNER.read_text(encoding='utf-8')
    if 'case .streamActivity:' not in runner:
        failures.append('EphemeralAgentRunner.swift must handle `case .streamActivity:`')

    hydra = APP_MODEL_HYDRA.read_text(encoding='utf-8')
    if not re.search(r'static\s+let\s+silentThinkingLimit\s*:\s*TimeInterval\s*=\s*1800\b', hydra):
        failures.append('AppModel+Hydra.swift must declare `static let silentThinkingLimit: TimeInterval = 1800`')
    if SILENT_THINKING_NOTE not in hydra:
        failures.append(f'AppModel+Hydra.swift stopNote is missing {SILENT_THINKING_NOTE!r}')
    if '!HydraWatchdog.silentThinkingHeadIDs.contains(head.id)' not in hydra:
        failures.append('AppModel+Hydra.swift must exclude silentThinkingHeadIDs from Antigravity 10-minute stall resume')

    watch_body = extract_unique_declaration(hydra, '    private func watchHydraHeads() {', 'AppModel+Hydra.swift', failures)
    if watch_body is not None:
        stall_pos = watch_body.find('if idle >= HydraWatchdog.stalledAfter')
        silent_pos = watch_body.find('visibleIdle >= HydraWatchdog.silentThinkingLimit')
        label_pos = watch_body.find('max(idle, visibleIdle)')
        if stall_pos < 0:
            failures.append('watchHydraHeads() missing 10-minute `idle >= HydraWatchdog.stalledAfter` guard')
        if silent_pos < 0:
            failures.append('watchHydraHeads() missing 30-minute `visibleIdle >= HydraWatchdog.silentThinkingLimit` guard')
        else:
            if stall_pos >= 0 and silent_pos <= stall_pos:
                failures.append('watchHydraHeads() must check `silentThinkingLimit` after `stalledAfter`')
            silent_line_end = watch_body.find('\n', silent_pos)
            silent_cond = watch_body[silent_pos:silent_line_end if silent_line_end >= 0 else len(watch_body)]
            if 'hydraEditCount == 0' in silent_cond:
                failures.append('watchHydraHeads() `silentThinkingLimit` must use time since last visible event/edit/tool, not `hydraEditCount == 0`')
        if label_pos < 0:
            failures.append('watchHydraHeads() must drive thinking label from `max(idle, visibleIdle)`')
        if 'headRuntime.resetHydraWatchdogClocks()' not in watch_body:
            failures.append('watchHydraHeads() must call `headRuntime.resetHydraWatchdogClocks()` while waiting on approvals/questions')

    popover = HYDRA_POPOVER.read_text(encoding='utf-8')
    flags_init = extract_unique_declaration(popover, '    init(head: HydraHeadInfo) {', 'HydraReportsPopover.swift', failures)
    if flags_init is not None:
        if 'head.status == .completed' not in flags_init:
            failures.append('HydraReportFlagsRows.init(head:) must require `head.status == .completed`')
        if 'head.isFinished' in flags_init:
            failures.append('HydraReportFlagsRows.init(head:) must not use `head.isFinished` (flags stopped/failed heads)')

    xcstrings = json.loads(XCSTRINGS.read_text(encoding='utf-8'))
    entry = (xcstrings.get('strings') or {}).get(SILENT_THINKING_NOTE)
    if not isinstance(entry, dict):
        failures.append(f'Localizable.xcstrings missing key {SILENT_THINKING_NOTE!r}')
    else:
        zh = (((entry.get('localizations') or {}).get('zh-Hans') or {}).get('stringUnit') or {}).get('value', '')
        if not zh.strip():
            failures.append(f'Localizable.xcstrings missing non-empty zh-Hans localization for {SILENT_THINKING_NOTE!r}')


def main() -> int:
    if sys.flags.optimize:
        raise SystemExit('run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled')
    failures: list[str] = []
    for path in (
        JSON_VALUE, STDIO_FRAMER, STREAM_COALESCING, STDIO_PROCESS,
        PROVIDER_SESSION, CLAUDE_SESSION, THREAD_RUNTIME, THREAD_RUNTIME_HYDRA,
        APP_MODEL_HYDRA, EPHEMERAL_RUNNER, HYDRA_POPOVER, XCSTRINGS,
    ):
        if not path.is_file():
            failures.append(f'missing required file {path.relative_to(ROOT)}')
    if failures:
        fail_all(failures)

    check_static_invariants(failures)

    claude_source = CLAUDE_SESSION.read_text(encoding='utf-8')
    harness_swift = build_swift_harness(claude_source, failures)
    if failures or harness_swift is None:
        fail_all(failures)

    deadline = time.monotonic() + 90.0
    with tempfile.TemporaryDirectory(prefix='tivano-claude-stream-liveness-') as temp:
        directory = Path(temp)
        main_swift = directory / 'main.swift'
        peer_py = directory / 'fake_claude.py'
        binary = directory / 'probe'
        main_swift.write_text(harness_swift, encoding='utf-8')
        peer_py.write_text(FAKE_PEER_PY, encoding='utf-8')
        peer_py.chmod(peer_py.stat().st_mode | stat.S_IXUSR)

        compile_timeout = max(5.0, deadline - time.monotonic())
        compiled = subprocess.run(
            [
                'xcrun', 'swiftc',
                '-swift-version', '5',
                '-parse-as-library',
                '-module-cache-path', str(directory / 'module-cache'),
                str(JSON_VALUE),
                str(STDIO_FRAMER),
                str(STREAM_COALESCING),
                str(STDIO_PROCESS),
                str(main_swift),
                '-o', str(binary),
            ],
            capture_output=True,
            text=True,
            timeout=compile_timeout,
        )
        if compiled.returncode != 0:
            failures.append(f'xcrun swiftc exited {compiled.returncode}:\n{(compiled.stderr or compiled.stdout).strip()}')
            fail_all(failures)

        run_timeout = max(5.0, deadline - time.monotonic())
        ran = subprocess.run(
            [str(binary), str(peer_py)],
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
        if ran.returncode != 0:
            failures.append(f'probe exited {ran.returncode}:\n{(ran.stderr or ran.stdout).strip()}')
            fail_all(failures)

        print(ran.stdout.strip())

    print('PASS: Claude stream liveness, silent-thinking watchdog, popover flag, and localization checks passed')
    return 0


if __name__ == '__main__':
    sys.exit(main())
