#!/usr/bin/env python3
"""Offline guard: headless agent CLI protocol v1.1 models, EphemeralAgentRunner policy, and recovery contracts.

Compiles production `Tivano/Core/Models/LocalControl.swift` together with verbatim extracted
helpers from `Tivano/App/Control/EphemeralAgentRunner.swift` and verifies:
- `ControlAgentCapabilities` and `ControlAgentModels` v1.0/v1.1 Codable compatibility.
- `ControlAgentRun` v1.1 optional fields (`systemPrompt`, `addDirs`, `allowShell`, `strictSession`).
- `ControlAgentEvent` v1.1 encoding (`session.resumed`, `tool_end.status`/`summary` with 500-char cap,
  `done.stopReason`, and `session_expired`/`policy_denied`/`interrupted` error codes).
- `EphemeralAgentRunner` directory canonicalization, effective system prompt construction,
  non-native provider `<system_instructions>` prompt prepending, strict-session & post-start
  `session` emission guards, tool summary/status capture, and single-retry policy-denial recovery
  with truthful `policy_denied` termination.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LOCAL_CONTROL = ROOT / 'Tivano/Core/Models/LocalControl.swift'
APP_CONTROL = ROOT / 'Tivano/App/Control/AppControlService.swift'
APP_MODEL = ROOT / 'Tivano/App/AppModel.swift'
RUNNER = ROOT / 'Tivano/App/Control/EphemeralAgentRunner.swift'

CANONICALIZE_MARKER = 'private static func canonicalizeDirectories(_ rawDirs: [String]?, cwdPath: String) -> Result<[String], ResolutionFailure>'
EFFECTIVE_PROMPT_MARKER = 'private static func buildEffectiveSystemPrompt(deniesShell: Bool, requested: String?) -> String?'
NATIVE_PROMPT_MARKER = 'private static func supportsNativeAppendSystemPrompt(_ provider: ProviderKind) -> Bool'
INITIAL_PROMPT_MARKER = 'private static func initialTurnPrompt('
WIRE_STATUS_MARKER = 'private static func wireToolStatus(for status: ToolCall.Status) -> String'
RECOVERY_PROMPT_MARKER = 'private static func policyRecoveryPrompt(declinedTitles: [String], allowShell: Bool) -> String'
POLICY_MSG_MARKER = 'private static func policyDeniedMessage(titles: [String], detail: String? = nil) -> String'
RESOLVE_APPROVAL_MARKER = 'private static func resolveApprovalDecision(for request: ApprovalRequest, allowShell: Bool) -> (optionID: String, approved: Bool)'
APPROVAL_OPTION_MARKER = 'private static func approvalOptionID(for request: ApprovalRequest) -> String'

SWIFT_TEMPLATE = r'''import Foundation

enum ProviderKind: String, CaseIterable, Sendable {
    case codex, claude, copilot, commandcode, pi, omp, zcode
    case opencode, grok, devin, antigravity, kimi, dsh, minimaxCode
    case tivanoCode
}

struct ToolCall: Sendable {
    enum Status: Sendable {
        case running
        case completed
        case failed
        case declined
    }
}

struct ApprovalRequest: Sendable {
    enum Kind: Sendable {
        case command
        case fileChange
        case tool
        case permissions
        case plan
    }

    struct Option: Sendable {
        enum Role: Sendable {
            case approve
            case approveAlways
            case decline
            case cancel
        }

        var id: String
        var title: String
        var role: Role
    }

    var kind: Kind
    var options: [Option]
}

enum RunnerHarness {
    struct ResolutionFailure: Error {
        var code: ControlAgentErrorCode
        var message: String
    }

    __HEADLESS_POLICY_LINE__
    __POLICY_TOOL_SUMMARY_LINE__
    __SECRET_REGEXES_DECL__

__CANONICALIZE_FN__

__EFFECTIVE_PROMPT_FN__

__NATIVE_PROMPT_FN__

__INITIAL_PROMPT_FN__

__WIRE_STATUS_FN__

__RECOVERY_PROMPT_FN__

__POLICY_MSG_FN__

__RESOLVE_APPROVAL_FN__

__APPROVAL_OPTION_FN__

    static func testCanonicalize(_ dirs: [String]?, cwd: String) -> Result<[String], ResolutionFailure> {
        canonicalizeDirectories(dirs, cwdPath: cwd)
    }

    static func testEffectivePrompt(deniesShell: Bool, requested: String?) -> String? {
        buildEffectiveSystemPrompt(deniesShell: deniesShell, requested: requested)
    }

    static func testInitialPrompt(_ prompt: String, provider: ProviderKind, effective: String?, resumed: Bool) -> String {
        initialTurnPrompt(prompt, provider: provider, effectiveSystemPrompt: effective, isResumed: resumed)
    }

    static func testWireStatus(_ status: ToolCall.Status) -> String {
        wireToolStatus(for: status)
    }

    static func testRecoveryPrompt(titles: [String], allowShell: Bool) -> String {
        policyRecoveryPrompt(declinedTitles: titles, allowShell: allowShell)
    }

    static func testPolicyMessage(titles: [String], detail: String? = nil) -> String {
        policyDeniedMessage(titles: titles, detail: detail)
    }

    static func testApprovalDecision(request: ApprovalRequest, allowShell: Bool) -> (optionID: String, approved: Bool) {
        resolveApprovalDecision(for: request, allowShell: allowShell)
    }

    static func testSecretRegexCount() -> Int {
        secretRegexes.count
    }

    static func testRedactSecrets(_ raw: String) -> String {
        var cleaned = raw
        for regex in secretRegexes {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "[redacted]")
        }
        return cleaned
    }
}

func jsonObject(_ line: ControlAgentLine) throws -> [String: Any] {
    guard let obj = try JSONSerialization.jsonObject(with: Data(line.json.utf8)) as? [String: Any] else {
        fatalError("Expected JSON object in \(line.json)")
    }
    return obj
}

@main struct EphemeralAgentChecks {
    static func main() throws {
        // 1. ControlAgentCapabilities & ControlAgentModels v1.0 / v1.1 round-trip
        precondition(
            ControlAgentCapabilities.current.systemPrompt
                && ControlAgentCapabilities.current.strictSession
                && ControlAgentCapabilities.current.addDir
                && ControlAgentCapabilities.current.allowShell,
            "ControlAgentCapabilities.current must enable all v1.1 flags"
        )
        let modelsV11 = ControlAgentModels(models: [], capabilities: .current)
        let encodedModels = try LocalControl.encoder().encode(modelsV11)
        let decodedModelsV11 = try LocalControl.decoder().decode(ControlAgentModels.self, from: encodedModels)
        precondition(decodedModelsV11.capabilities == .current, "ControlAgentModels v1.1 capabilities round-trip failed")

        let decodedModelsV10 = try LocalControl.decoder().decode(
            ControlAgentModels.self,
            from: Data(#"{"version":1,"models":[]}"#.utf8)
        )
        precondition(decodedModelsV10.capabilities == nil, "ControlAgentModels v1.0 decoding must leave capabilities nil")

        // 2. ControlAgentRun v1.0 / v1.1 Codable compatibility
        let decodedRunV10 = try LocalControl.decoder().decode(
            ControlAgentRun.self,
            from: Data(#"{"cwd":"/tmp","prompt":"hello"}"#.utf8)
        )
        precondition(
            decodedRunV10.cwd == "/tmp"
                && decodedRunV10.prompt == "hello"
                && decodedRunV10.systemPrompt == nil
                && decodedRunV10.addDirs == nil
                && decodedRunV10.allowShell == nil
                && decodedRunV10.strictSession == nil,
            "ControlAgentRun v1.0 decoding failed"
        )
        let runV11 = ControlAgentRun(
            cwd: "/tmp",
            model: "claude/sonnet",
            session: "sid-1",
            prompt: "edit file",
            systemPrompt: "Be concise.",
            addDirs: ["/tmp/extra"],
            allowShell: true,
            strictSession: true
        )
        let decodedRunV11 = try LocalControl.decoder().decode(
            ControlAgentRun.self,
            from: try LocalControl.encoder().encode(runV11)
        )
        precondition(
            decodedRunV11.systemPrompt == "Be concise."
                && decodedRunV11.addDirs == ["/tmp/extra"]
                && decodedRunV11.allowShell == true
                && decodedRunV11.strictSession == true,
            "ControlAgentRun v1.1 round-trip failed"
        )

        // 3. ControlAgentEvent v1.1 encoding & backwards compatibility
        let sessionBare = try jsonObject(ControlAgentEvent.session("s-1").line)
        precondition(Set(sessionBare.keys) == Set(["type", "session"]), "session without resumed must omit resumed")
        let sessionResumedTrue = try jsonObject(ControlAgentEvent.session("s-1", resumed: true).line)
        precondition(sessionResumedTrue["resumed"] as? Bool == true, "session(resumed: true) must encode resumed=true")
        let sessionResumedFalse = try jsonObject(ControlAgentEvent.session("s-2", resumed: false).line)
        precondition(sessionResumedFalse["resumed"] as? Bool == false, "session(resumed: false) must encode resumed=false")

        let toolEndBare = try jsonObject(ControlAgentEvent.toolEnd(id: "t-1", ok: true).line)
        precondition(Set(toolEndBare.keys) == Set(["type", "id", "ok"]), "toolEnd without status/summary must omit them")

        let toolEndTrimmed = try jsonObject(ControlAgentEvent.toolEnd(id: "t-2", ok: false, status: "declined", summary: "  Denied by policy  ").line)
        precondition(
            toolEndTrimmed["status"] as? String == "declined"
                && toolEndTrimmed["summary"] as? String == "Denied by policy",
            "toolEnd must encode status and trimmed summary"
        )

        let toolEndBlankSummary = try jsonObject(ControlAgentEvent.toolEnd(id: "t-3", ok: false, status: "failed", summary: "  \n\t ").line)
        precondition(toolEndBlankSummary["summary"] == nil, "toolEnd must omit whitespace-only summary")

        let longSummary = String(repeating: "z", count: 700)
        let toolEndCapped = try jsonObject(ControlAgentEvent.toolEnd(id: "t-4", ok: false, status: "failed", summary: longSummary).line)
        let cappedText = toolEndCapped["summary"] as? String ?? ""
        precondition(cappedText.count == ControlAgentEvent.maxToolSummaryLength && cappedText.hasSuffix("…"), "toolEnd summary must cap at 500 chars")

        let doneBare = try jsonObject(ControlAgentEvent.done().line)
        precondition(Set(doneBare.keys) == Set(["type"]), "done without stopReason must omit stopReason")
        let doneWithReason = try jsonObject(ControlAgentEvent.done(stopReason: "end_turn").line)
        precondition(doneWithReason["stopReason"] as? String == "end_turn", "done(stopReason:) must encode stopReason")

        for (code, raw) in [
            (ControlAgentErrorCode.sessionExpired, "session_expired"),
            (.policyDenied, "policy_denied"),
            (.interrupted, "interrupted"),
        ] {
            let errObj = try jsonObject(ControlAgentEvent.error(code, "detail").line)
            precondition(errObj["code"] as? String == raw, "error code \(raw) mismatch")
        }

        // 4. Effective system prompt & non-native prompt prepending
        let noShellDefault = RunnerHarness.testEffectivePrompt(deniesShell: true, requested: nil)
        precondition(noShellDefault?.contains("Shell command execution and interactive user prompts are disabled") == true, "deniesShell must inject headless policy")
        let noShellCombined = RunnerHarness.testEffectivePrompt(deniesShell: true, requested: "Stay brief.")
        precondition(noShellCombined?.hasSuffix("Stay brief.") == true && noShellCombined?.contains("Shell command execution") == true, "deniesShell + custom prompt must combine")
        precondition(RunnerHarness.testEffectivePrompt(deniesShell: false, requested: nil) == nil, "allowShell + nil requested must produce nil")
        precondition(RunnerHarness.testEffectivePrompt(deniesShell: false, requested: "Custom") == "Custom", "allowShell + custom must preserve custom")

        let nonNativePrompt = RunnerHarness.testInitialPrompt("Do task", provider: .antigravity, effective: "Rules here", resumed: false)
        precondition(nonNativePrompt == "<system_instructions>\nRules here\n</system_instructions>\n\nDo task", "non-native provider initial turn must prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .antigravity, effective: "Rules here", resumed: true) == "Do task", "resumed turn must not re-prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .commandcode, effective: "Rules here", resumed: false).hasPrefix("<system_instructions>\n"), "commandcode must prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .zcode, effective: "Rules here", resumed: false).hasPrefix("<system_instructions>\n"), "zcode must prepend <system_instructions>")
        for native in [ProviderKind.claude, .codex, .copilot, .omp, .pi, .tivanoCode] {
            precondition(
                RunnerHarness.testInitialPrompt("Do task", provider: native, effective: "Rules here", resumed: false) == "Do task",
                "native provider \(native.rawValue) must not prepend <system_instructions>"
            )
        }

        // 5. Directory validation & canonicalization
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("tivano-ephemeral-dirs-\(UUID().uuidString)", isDirectory: true)
        let cwdDir = tempBase.appendingPathComponent("cwd", isDirectory: true)
        let extraDir = tempBase.appendingPathComponent("extra", isDirectory: true)
        let regularFile = tempBase.appendingPathComponent("file.txt")
        try fm.createDirectory(at: cwdDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: extraDir, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: regularFile)
        defer { try? fm.removeItem(at: tempBase) }

        if case .success(let canonical) = RunnerHarness.testCanonicalize([cwdDir.path, extraDir.path, extraDir.path], cwd: cwdDir.path) {
            precondition(canonical == [extraDir.resolvingSymlinksInPath().path], "canonicalizeDirectories must dedupe and exclude cwd")
        } else {
            fatalError("canonicalizeDirectories failed on valid dirs")
        }
        if case .failure(let relErr) = RunnerHarness.testCanonicalize(["relative/path"], cwd: cwdDir.path) {
            precondition(relErr.code == .bad_request, "relative addDir must fail with bad_request")
        } else {
            fatalError("relative addDir must fail")
        }
        if case .failure(let missingErr) = RunnerHarness.testCanonicalize([tempBase.appendingPathComponent("missing").path], cwd: cwdDir.path) {
            precondition(missingErr.code == .bad_request, "missing addDir must fail with bad_request")
        } else {
            fatalError("missing addDir must fail")
        }
        if case .failure(let fileErr) = RunnerHarness.testCanonicalize([regularFile.path], cwd: cwdDir.path) {
            precondition(fileErr.code == .bad_request, "regular file addDir must fail with bad_request")
        } else {
            fatalError("regular file addDir must fail")
        }

        // 6. Tool status mapping, approval decisions & policy recovery messaging
        precondition(RunnerHarness.testWireStatus(.completed) == "completed")
        precondition(RunnerHarness.testWireStatus(.declined) == "declined")
        precondition(RunnerHarness.testWireStatus(.failed) == "failed")
        let cmdReq = ApprovalRequest(kind: .command, options: [
            .init(id: "allow", title: "Allow", role: .approve),
            .init(id: "deny", title: "Deny", role: .decline),
        ])
        let deniedCmd = RunnerHarness.testApprovalDecision(request: cmdReq, allowShell: false)
        precondition(!deniedCmd.approved && deniedCmd.optionID == "deny", "command must be declined when allowShell=false")
        let allowedCmd = RunnerHarness.testApprovalDecision(request: cmdReq, allowShell: true)
        precondition(allowedCmd.approved && allowedCmd.optionID == "allow", "command must be approved when allowShell=true")
        let recoveryPrompt = RunnerHarness.testRecoveryPrompt(titles: ["ls -la"], allowShell: false)
        precondition(recoveryPrompt.contains("ls -la") && recoveryPrompt.contains("headless session policy"), "recovery prompt must explain policy denial")
        let policyMsg = RunnerHarness.testPolicyMessage(titles: ["ls -la"])
        precondition(policyMsg.contains("ls -la") && policyMsg.contains("headless session policy"), "policyDenied message must mention denied action")

        // 7. Precompiled secret redaction regexes
        precondition(RunnerHarness.testSecretRegexCount() == 3, "secretRegexes must precompile all 3 redaction patterns")
        precondition(RunnerHarness.testRedactSecrets("Header: Bearer abcdef1234567890") == "Header: [redacted]", "Bearer token must be redacted")
        precondition(RunnerHarness.testRedactSecrets("api_key=supersecret123") == "[redacted]", "api_key assignment must be redacted")
        precondition(RunnerHarness.testRedactSecrets("failed with sk-1234567890abcdef") == "failed with [redacted]", "sk- token must be redacted")
        precondition(RunnerHarness.testRedactSecrets("Regular provider error") == "Regular provider error", "non-secret text must not be altered")

        print("PASS: Headless agent protocol v1.1 models, strictSession/resumed, tool_end summary, policy_denied, redaction, and idle/memory-pressure guards passed.")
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


def require(snippet, tokens, label, path):
    for token in tokens:
        if token not in snippet:
            fail(f'{path.relative_to(ROOT)}: {label} is missing {token!r}')


def check_sources():
    runner = source(RUNNER)
    control = source(APP_CONTROL)

    require(
        control,
        ['case .agentModels:', 'if response.capabilities == nil { response.capabilities = .current }'],
        'AppControlService.handle(.agentModels)',
        APP_CONTROL,
    )

    models_fn = extract_block(runner, 'func models() async -> ControlAgentModels', RUNNER)
    require(models_fn, ['capabilities: .current'], 'EphemeralAgentRunner.models()', RUNNER)

    run_fn = extract_block(runner, 'func run(_ request: ControlAgentRun, emit: @escaping @MainActor (ControlAgentEvent) -> Void) async', RUNNER)
    require(
        run_fn,
        [
            'existing.systemPrompt == normalizedSystemPrompt',
            'existing.addDirs == addDirs',
            'existing.allowShell == allowShell',
            'if reusedEntry == nil, requestedSession != nil, request.strictSession == true',
            'emit(.error(.sessionExpired, "Session expired or configuration changed"))',
            'emit(.session(existing.id, resumed: true))',
            'guard let started = await startEntry(',
            'emit(.session(entry.id, resumed: false))',
            'allowRecovery: true',
            'if case .needsPolicyRecovery(let declinedTitles) = firstResult.outcome',
            'allowRecovery: false',
            'emit(.error(.policyDenied, Self.policyDeniedMessage(titles: declinedTitles)))',
        ],
        'EphemeralAgentRunner.run()',
        RUNNER,
    )
    if run_fn.index('guard let started = await startEntry(') > run_fn.index('emit(.session(entry.id, resumed: false))'):
        fail('EphemeralAgentRunner.run() must emit .session(..., resumed: false) ONLY AFTER startEntry succeeds')

    turn_state = extract_block(runner, 'private final class TurnState', RUNNER)
    require(
        turn_state,
        [
            'case .toolOutput(let id, let text):',
            'declinedApprovals.append(',
            'emitEvent(.toolEnd(id: id, ok: ok, status: wireStatus, summary: summary))',
            'outcome = .needsPolicyRecovery(declinedTitles: allDeclinedTitles)',
            'finish(with: .error(.policyDenied,',
            'finish(with: .error(.interrupted,',
            'finish(with: .done(stopReason: "end_turn"))',
        ],
        'EphemeralAgentRunner.TurnState',
        RUNNER,
    )

    sanitize_fn = extract_block(
        runner,
        'private func sanitizeText(_ raw: String, maxLength: Int, fallback: String) -> String',
        RUNNER,
    )
    if 'NSRegularExpression' in sanitize_fn:
        fail('EphemeralAgentRunner.sanitizeText() must not compile NSRegularExpression per call')
    require(sanitize_fn, ['Self.secretRegexes'], 'EphemeralAgentRunner.sanitizeText()', RUNNER)

    finish_entry_fn = extract_block(runner, 'private func finishEntry(_ entry: Entry)', RUNNER)
    if 'evictIdleEntries(' in finish_entry_fn:
        fail('EphemeralAgentRunner.finishEntry() must retain sessions for their 30-minute idleTTL unless memory pressure occurs')

    evict_fn = extract_block(runner, 'private func evictIdleEntries(keeping maxIdle: Int)', RUNNER)
    require(
        evict_fn,
        ['!$0.isBusy', '$0.lastUsed < $1.lastUsed', 'entry.session.onEvent = nil', 'entry.session.stop()'],
        'EphemeralAgentRunner.evictIdleEntries()',
        RUNNER,
    )

    mem_fn = extract_block(runner, 'func handleMemoryPressure(critical: Bool)', RUNNER)
    require(
        mem_fn,
        ['evictIdleEntries(keeping: critical ? 0 : 2)'],
        'EphemeralAgentRunner.handleMemoryPressure()',
        RUNNER,
    )
    require(runner, ['forName: .memoryPressure'], 'EphemeralAgentRunner memoryPressure subscription', RUNNER)

    control_mem_fn = extract_block(control, 'func handleMemoryPressure(critical: Bool)', APP_CONTROL)
    require(
        control_mem_fn,
        ['agentRunner.handleMemoryPressure(critical: critical)'],
        'AppControlService.handleMemoryPressure()',
        APP_CONTROL,
    )

    app_model = source(APP_MODEL)
    app_mem_fn = extract_block(app_model, 'private func handleMemoryPressure(critical: Bool)', APP_MODEL)
    require(
        app_mem_fn,
        ['localControl.handleMemoryPressure(critical: critical)'],
        'AppModel.handleMemoryPressure()',
        APP_MODEL,
    )

    sync_shutdown_fn = extract_block(runner, 'func shutdownSynchronously()', RUNNER)
    require(
        sync_shutdown_fn,
        ['session.onEvent = nil', 'session.stop()'],
        'EphemeralAgentRunner.shutdownSynchronously()',
        RUNNER,
    )
    if 'Task {' in sync_shutdown_fn:
        fail('EphemeralAgentRunner.shutdownSynchronously() must stop sessions synchronously without spawning a Task')

    suspend_fn = extract_block(control, 'func suspendForShutdown()', APP_CONTROL)
    require(
        suspend_fn,
        ['agentRunner.shutdownSynchronously()'],
        'AppControlService.suspendForShutdown()',
        APP_CONTROL,
    )

    return {
        '__HEADLESS_POLICY_LINE__': extract_line(runner, 'private static let headlessNoShellPolicy =', RUNNER),
        '__POLICY_TOOL_SUMMARY_LINE__': extract_line(runner, 'private static let policyDeniedToolSummary =', RUNNER),
        '__SECRET_REGEXES_DECL__': extract_between(
            runner,
            'private static let secretRegexes: [NSRegularExpression] = [',
            '].compactMap { try? NSRegularExpression(pattern: $0) }',
            RUNNER,
        ),
        '__CANONICALIZE_FN__': extract_block(runner, CANONICALIZE_MARKER, RUNNER),
        '__EFFECTIVE_PROMPT_FN__': extract_block(runner, EFFECTIVE_PROMPT_MARKER, RUNNER),
        '__NATIVE_PROMPT_FN__': extract_block(runner, NATIVE_PROMPT_MARKER, RUNNER),
        '__INITIAL_PROMPT_FN__': extract_block(runner, INITIAL_PROMPT_MARKER, RUNNER),
        '__WIRE_STATUS_FN__': extract_block(runner, WIRE_STATUS_MARKER, RUNNER),
        '__RECOVERY_PROMPT_FN__': extract_block(runner, RECOVERY_PROMPT_MARKER, RUNNER),
        '__POLICY_MSG_FN__': extract_block(runner, POLICY_MSG_MARKER, RUNNER),
        '__RESOLVE_APPROVAL_FN__': extract_block(runner, RESOLVE_APPROVAL_MARKER, RUNNER),
        '__APPROVAL_OPTION_FN__': extract_block(runner, APPROVAL_OPTION_MARKER, RUNNER),
    }


def check_behaviour(replacements):
    swift_source = SWIFT_TEMPLATE
    for placeholder, snippet in replacements.items():
        if placeholder not in swift_source:
            fail(f'SWIFT_TEMPLATE is missing {placeholder} placeholder')
        swift_source = swift_source.replace(placeholder, snippet)
    with tempfile.TemporaryDirectory(prefix='tivano-ephemeral-agent-') as temp:
        directory = Path(temp)
        swift, binary = directory / 'Checks.swift', directory / 'checks'
        swift.write_text(swift_source, encoding='utf-8')
        build = subprocess.run(
            [
                'xcrun', 'swiftc',
                '-swift-version', '6',
                '-strict-concurrency=complete',
                '-parse-as-library',
                str(LOCAL_CONTROL),
                str(ROOT / 'Tivano/Core/Support/PathIdentity.swift'),
                str(swift),
                '-o', str(binary),
            ],
            capture_output=True,
            text=True,
        )
        if build.returncode != 0:
            fail(f'ephemeral agent checks do not compile:\n{build.stderr.strip()}')
        run = subprocess.run([str(binary)], capture_output=True, text=True)
        if run.returncode != 0:
            fail(f'ephemeral agent checks failed:\n{(run.stderr or run.stdout).strip()}')
        print(run.stdout.strip())


def main():
    replacements = check_sources()
    check_behaviour(replacements)


if __name__ == '__main__':
    main()
