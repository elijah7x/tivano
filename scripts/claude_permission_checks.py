#!/usr/bin/env python3
"""Offline fake-peer check for Claude `can_use_tool` auto-approval under confirmed Full access.

Extracts the production PendingTool, sendToolResponse, shouldAutoApproveToolRequest,
handleControlRequest, and modeName declarations from ClaudeSession.swift, compiles them
with the real JSONValue, StdioFramer, StreamCoalescing, and StdioProcess sources, and runs
them against an offline Python fake-peer child process speaking Claude stream-json over
stdin/stdout. The fake peer emits control_request frames and echoes the exact
control_response lines written to its stdin.

Covers:
- Full access confirmed auto-approval for Bash (even with decision_reason) and non-command
  tools (Write, mcp tool) without requires_user_interaction, with no .approval event and
  pendingTools staying empty.
- Full access confirmed interactive exclusions: AskUserQuestion, ExitPlanMode, and a tool
  with requires_user_interaction.
- Mode/transition guards: supervised, autoAcceptEdits, auto, fullAccess+plan, and
  unconfirmed permission mode all stay gated.
- deniesShell guard: Bash stays gated while Write still auto-approves.
- Unsupported control_request subtypes answer with a control_response error subtype.

Offline only; touches no network, Keychain, or user data; cleans up temp dir and child processes.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import signal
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
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'

DECLARATION_MARKERS = (
    '    private struct PendingTool {',
    '    private func sendToolResponse(',
    '    private func shouldAutoApproveToolRequest(',
    '    private func handleControlRequest(',
    '    static func modeName(',
)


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

def text_content(message):
    content = (message.get("message") or {}).get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(
            block.get("text", "")
            for block in content
            if isinstance(block, dict) and block.get("type") == "text"
        )
    return ""

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    if msg.get("type") == "control_response":
        # Echo the exact raw control_response line written to stdin.
        emit({"type": "system", "subtype": "probe_echo", "line": line})
        continue
    if msg.get("type") != "user":
        continue
    text = text_content(msg)
    if text.startswith("PROBE_EMIT "):
        payload = json.loads(text[len("PROBE_EMIT "):])
        emit({
            "type": "control_request",
            "request_id": payload["request_id"],
            "request": payload["request"],
        })
    elif text.startswith("PROBE_BARRIER "):
        emit({
            "type": "system",
            "subtype": "probe_barrier",
            "probe_id": text[len("PROBE_BARRIER "):],
        })
    elif text == "PROBE_QUIT":
        break
"""


SWIFT_TEMPLATE = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

enum RuntimeMode: Sendable, Equatable {
    case supervised
    case autoAcceptEdits
    case auto
    case fullAccess
}

enum InteractionMode: Sendable, Equatable {
    case build
    case plan
}

enum ProviderKind: String, Sendable {
    case claude
}

struct WorkspaceCoordinatorLaunch: Hashable, Sendable {
    var workspaceID = UUID()
    var prompt = ""
    var endpoint = URL(fileURLWithPath: "/")
    var token = ""
}

struct SessionConfiguration: Sendable {
    var coordinator: WorkspaceCoordinatorLaunch? = nil
    var deniesShell: Bool = false
    var runtimeMode: RuntimeMode = .supervised
    var interactionMode: InteractionMode = .build
    var isEphemeral: Bool = false
    var additionalDirectories: [String] = []
    var workingDirectory: URL = URL(fileURLWithPath: "/tmp/tivano-claude-permission-check")
}

struct ToolCall: Sendable {
    enum Kind: String, Sendable, Equatable {
        case command
        case read
        case edit
        case search
        case web
        case mcp
        case agent
        case other
    }

    var kind: Kind
    var title: String
    var detail: String? = nil
}

struct ApprovalRequest: Sendable {
    enum Kind: Sendable, Equatable {
        case command
        case fileChange
        case tool
        case permissions
        case plan
    }

    struct Option: Sendable {
        enum Role: Sendable, Equatable {
            case approve
            case approveAlways
            case decline
            case cancel
        }

        var id: String
        var title: String
        var role: Role
    }

    var id: String
    var kind: Kind
    var title: String
    var detail: String? = nil
    var reason: String? = nil
    var options: [Option] = []
    var toolItemID: String? = nil
}

struct QuestionRequest: Sendable {
    struct Question: Sendable {
        var id: String
        var header: String
        var prompt: String
        var choices: [Choice]
        var allowsMultiple: Bool
        var allowsOther: Bool
        var isSecret: Bool
    }

    struct Choice: Sendable {
        var label: String
        var detail: String? = nil
    }

    var id: String
    var questions: [Question]
}

enum ProviderEvent: Sendable {
    case approval(ApprovalRequest)
    case question(QuestionRequest)
    case planCompleted(id: String, markdown: String)
    case requestResolved(id: String)
}

@MainActor
final class ClaudeProbe {
    var onEvent: ((ProviderEvent) -> Void)?
    var process: StdioProcess?
    private var configuration: SessionConfiguration
    private var runtimeMode: RuntimeMode
    private var permissionMode: String
    private var permissionModeIsConfirmed = true
    private var pendingTools: [String: PendingTool] = [:]
    private var interruptRequested = false
    private var hasClosed = false
    private var isStopping = false

    init(
        configuration: SessionConfiguration,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        permissionModeIsConfirmed: Bool = true,
        interruptRequested: Bool = false
    ) {
        self.configuration = configuration
        self.runtimeMode = runtimeMode
        self.permissionMode = Self.modeName(runtimeMode, interactionMode)
        self.permissionModeIsConfirmed = permissionModeIsConfirmed
        self.interruptRequested = interruptRequested
    }

    private var workingDirectory: String { configuration.workingDirectory.path }
    var isRunning: Bool { !isStopping && (process?.isRunning ?? false) }

__EXTRACTED_METHODS__

    private func toolCall(name: String, input: JSONValue, withEdits: Bool = true) -> ToolCall? {
        switch name {
        case "TodoWrite", "AskUserQuestion", "ExitPlanMode", "EnterPlanMode", "ToolSearch":
            return nil
        case "Bash":
            return ToolCall(
                kind: .command,
                title: input["command"]?.string ?? AppText.localized("Shell command"),
                detail: input["description"]?.string
            )
        case "Write":
            let path = input["file_path"]?.string ?? "file"
            return ToolCall(kind: .edit, title: workingDirectory + "/" + path)
        default:
            if name.hasPrefix("mcp__") {
                return ToolCall(kind: .mcp, title: name, detail: input.compactString)
            }
            return ToolCall(kind: .other, title: name)
        }
    }

    func didClose() {
        hasClosed = true
    }

    func setEventHandler(_ handler: ((ProviderEvent) -> Void)?) {
        onEvent = handler
    }

    func exerciseControlRequest(_ message: JSONValue) {
        handleControlRequest(message)
    }

    func pendingToolIDs() -> Set<String> {
        Set(pendingTools.keys)
    }
}

enum Fixtures {
    static let bashInput: JSONValue = [
        "command": .string("rm -rf build"),
        "description": .string("Remove build directory"),
    ]

    static let writeInput: JSONValue = [
        "file_path": .string("/tmp/tivano-claude-permission-check/Sources/App.swift"),
        "content": .string("print(\"hello\")\n"),
    ]

    static let mcpInput: JSONValue = [
        "query": .string("status"),
        "limit": 5,
    ]

    static func bashRequest(toolUseID: String) -> JSONValue {
        [
            "subtype": "can_use_tool",
            "tool_name": "Bash",
            "input": bashInput,
            "tool_use_id": .string(toolUseID),
            "decision_reason": "This shell -c script runs rm and could not be checked",
        ]
    }

    static func writeRequest(toolUseID: String) -> JSONValue {
        [
            "subtype": "can_use_tool",
            "tool_name": "Write",
            "input": writeInput,
            "tool_use_id": .string(toolUseID),
        ]
    }
}

struct CaseOutcome {
    var controlRequestCount = 0
    var controlResponses: [JSONValue] = []
    var approvals: [ApprovalRequest] = []
    var questions: [QuestionRequest] = []
    var planCompletions: [(id: String, markdown: String)] = []
    var resolvedIDs: [String] = []
    var pendingToolIDs: Set<String> = []
}

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func userProbeMessage(_ text: String) -> JSONValue {
    [
        "type": "user",
        "session_id": "",
        "message": [
            "role": "user",
            "content": [["type": "text", "text": .string(text)]],
        ],
        "parent_tool_use_id": .null,
    ]
}

@MainActor
func runCase(
    peer: URL,
    requestID: String,
    request: JSONValue,
    runtimeMode: RuntimeMode,
    interactionMode: InteractionMode,
    permissionModeIsConfirmed: Bool = true,
    deniesShell: Bool = false,
    interruptRequested: Bool = false
) async throws -> CaseOutcome {
    let probe = ClaudeProbe(
        configuration: SessionConfiguration(
            deniesShell: deniesShell,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode
        ),
        runtimeMode: runtimeMode,
        interactionMode: interactionMode,
        permissionModeIsConfirmed: permissionModeIsConfirmed,
        interruptRequested: interruptRequested
    )
    var outcome = CaseOutcome()
    probe.setEventHandler { event in
        switch event {
        case .approval(let approval):
            outcome.approvals.append(approval)
        case .question(let question):
            outcome.questions.append(question)
        case .planCompleted(let id, let markdown):
            outcome.planCompletions.append((id: id, markdown: markdown))
        case .requestResolved(let id):
            outcome.resolvedIDs.append(id)
        }
    }
    let proc = StdioProcess(
        executable: peer,
        arguments: [],
        directory: peer.deletingLastPathComponent(),
        environment: ProcessInfo.processInfo.environment,
        coalescing: .claudeStreamJSON
    )
    probe.process = proc
    try proc.start()
    defer { proc.terminate() }
    let emitPayload: JSONValue = [
        "request_id": .string(requestID),
        "request": request,
    ]
    proc.send(userProbeMessage("PROBE_EMIT " + emitPayload.compactString))
    var finished = false
    for await message in proc.messages {
        let type = message["type"]?.string
        if type == "control_request" {
            outcome.controlRequestCount += 1
            probe.exerciseControlRequest(message)
            proc.send(userProbeMessage("PROBE_BARRIER " + requestID))
        } else if type == "system", message["subtype"]?.string == "probe_echo" {
            guard let line = message["line"]?.string, let parsed = JSONValue.parse(line) else {
                fputs("FAIL: \(requestID): fake peer echoed an unparseable control_response\n", stderr)
                exit(1)
            }
            outcome.controlResponses.append(parsed)
        } else if type == "system", message["subtype"]?.string == "probe_barrier" {
            outcome.pendingToolIDs = probe.pendingToolIDs()
            finished = true
            break
        }
    }
    await proc.terminateAndWait(timeout: 5)
    expect(finished, "\(requestID): fake peer closed stdout before the probe barrier")
    expect(
        outcome.controlRequestCount == 1,
        "\(requestID): expected 1 control_request from fake peer, got \(outcome.controlRequestCount)"
    )
    return outcome
}

func expectAllowResponse(_ outcome: CaseOutcome, requestID: String, updatedInput: JSONValue, label: String) {
    expect(
        outcome.controlResponses.count == 1,
        "\(label): expected exactly 1 control_response, got \(outcome.controlResponses.count)"
    )
    let message = outcome.controlResponses[0]
    expect(message["type"]?.string == "control_response", "\(label): echoed frame type must be control_response")
    let response = message["response"]
    expect(
        response?["subtype"]?.string == "success",
        "\(label): control_response subtype must be success, got \(String(describing: response?["subtype"]))"
    )
    expect(
        response?["request_id"]?.string == requestID,
        "\(label): control_response request_id mismatch: \(String(describing: response?["request_id"]))"
    )
    let payload = response?["response"]
    expect(
        payload?["behavior"]?.string == "allow",
        "\(label): response.behavior must be allow, got \(String(describing: payload?["behavior"]))"
    )
    expect(
        payload?["updatedInput"] == updatedInput,
        "\(label): response.updatedInput mismatch: got \(String(describing: payload?["updatedInput"])) expected \(updatedInput.compactString)"
    )
}

func expectAutoApproved(_ outcome: CaseOutcome, requestID: String, updatedInput: JSONValue, label: String) {
    expectAllowResponse(outcome, requestID: requestID, updatedInput: updatedInput, label: label)
    expect(outcome.approvals.isEmpty, "\(label): must not emit .approval, got \(outcome.approvals.count)")
    expect(
        outcome.pendingToolIDs.isEmpty,
        "\(label): pendingTools must stay empty, got \(outcome.pendingToolIDs.sorted())"
    )
}

func expectGated(
    _ outcome: CaseOutcome,
    requestID: String,
    label: String,
    expectedKind: ApprovalRequest.Kind? = nil
) {
    let echoed = outcome.controlResponses.map { $0.compactString }.joined(separator: ", ")
    expect(
        outcome.controlResponses.isEmpty,
        "\(label): expected no auto control_response, got [\(echoed)]"
    )
    expect(outcome.approvals.count == 1, "\(label): expected exactly 1 .approval event, got \(outcome.approvals.count)")
    if let expectedKind {
        expect(
            outcome.approvals[0].kind == expectedKind,
            "\(label): expected approval kind \(expectedKind), got \(outcome.approvals[0].kind)"
        )
    }
    expect(
        outcome.pendingToolIDs.contains(requestID),
        "\(label): pendingTools must contain \(requestID), got \(outcome.pendingToolIDs.sorted())"
    )
}

@MainActor
func runAll() async throws {
    guard CommandLine.arguments.count == 2 else {
        fputs("FAIL: missing fake peer path argument\n", stderr)
        exit(1)
    }
    let peer = URL(fileURLWithPath: CommandLine.arguments[1])

    expect(ClaudeProbe.modeName(.supervised, .build) == "default", "modeName(.supervised, .build) must be default")
    expect(ClaudeProbe.modeName(.autoAcceptEdits, .build) == "acceptEdits", "modeName(.autoAcceptEdits, .build) must be acceptEdits")
    expect(ClaudeProbe.modeName(.auto, .build) == "auto", "modeName(.auto, .build) must be auto")
    expect(ClaudeProbe.modeName(.fullAccess, .build) == "bypassPermissions", "modeName(.fullAccess, .build) must be bypassPermissions")
    expect(ClaudeProbe.modeName(.fullAccess, .plan) == "plan", "modeName(.fullAccess, .plan) must be plan")
    expect(ClaudeProbe.modeName(.supervised, .plan) == "plan", "modeName(.supervised, .plan) must be plan")

    // (a) Full access confirmed: Bash with decision_reason auto-approves.
    let a = try await runCase(
        peer: peer,
        requestID: "req-a",
        request: Fixtures.bashRequest(toolUseID: "toolu_bash_a"),
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expectAutoApproved(a, requestID: "req-a", updatedInput: Fixtures.bashInput, label: "a fullAccess confirmed Bash with decision_reason")
    expect(a.questions.isEmpty && a.planCompletions.isEmpty, "a fullAccess Bash: unexpected question/plan events")

    // (b) Full access confirmed: non-command tools without requires_user_interaction auto-approve.
    let bWrite = try await runCase(
        peer: peer,
        requestID: "req-b-write",
        request: Fixtures.writeRequest(toolUseID: "toolu_write_b"),
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expectAutoApproved(bWrite, requestID: "req-b-write", updatedInput: Fixtures.writeInput, label: "b fullAccess confirmed Write")
    expect(bWrite.questions.isEmpty && bWrite.planCompletions.isEmpty, "b fullAccess Write: unexpected question/plan events")

    let bMcp = try await runCase(
        peer: peer,
        requestID: "req-b-mcp",
        request: [
            "subtype": "can_use_tool",
            "tool_name": "mcp__srv__op",
            "input": Fixtures.mcpInput,
            "tool_use_id": "toolu_mcp_b",
        ],
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expectAutoApproved(bMcp, requestID: "req-b-mcp", updatedInput: Fixtures.mcpInput, label: "b fullAccess confirmed mcp tool")
    expect(bMcp.questions.isEmpty && bMcp.planCompletions.isEmpty, "b fullAccess mcp: unexpected question/plan events")

    // (c) Full access confirmed interactive exclusions.
    let questionInput: JSONValue = [
        "questions": [
            [
                "question": "Which option?",
                "header": "Choice",
                "options": [
                    ["label": "Alpha", "description": "First option"],
                    ["label": "Beta"],
                ],
                "multiSelect": false,
            ],
        ],
    ]
    let cQuestion = try await runCase(
        peer: peer,
        requestID: "req-c-question",
        request: [
            "subtype": "can_use_tool",
            "tool_name": "AskUserQuestion",
            "input": questionInput,
            "tool_use_id": "toolu_question_c",
        ],
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expect(cQuestion.controlResponses.isEmpty, "c AskUserQuestion: expected no auto control_response")
    expect(cQuestion.questions.count == 1, "c AskUserQuestion: expected 1 .question event, got \(cQuestion.questions.count)")
    expect(cQuestion.questions[0].id == "req-c-question", "c AskUserQuestion: question id mismatch")
    expect(cQuestion.questions[0].questions.count == 1, "c AskUserQuestion: expected 1 parsed question")
    expect(cQuestion.questions[0].questions[0].prompt == "Which option?", "c AskUserQuestion: prompt mismatch")
    expect(cQuestion.questions[0].questions[0].choices.map(\.label) == ["Alpha", "Beta"], "c AskUserQuestion: choice labels mismatch")
    expect(cQuestion.approvals.isEmpty, "c AskUserQuestion: must not emit .approval")
    expect(cQuestion.planCompletions.isEmpty, "c AskUserQuestion: must not emit .planCompleted")
    expect(cQuestion.pendingToolIDs.contains("req-c-question"), "c AskUserQuestion: pendingTools must contain request")

    let planInput: JSONValue = ["plan": .string("# Plan\n\n1. Do the thing")]
    let cPlan = try await runCase(
        peer: peer,
        requestID: "req-c-plan",
        request: [
            "subtype": "can_use_tool",
            "tool_name": "ExitPlanMode",
            "input": planInput,
            "tool_use_id": "toolu_plan_c",
        ],
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expect(cPlan.controlResponses.isEmpty, "c ExitPlanMode: expected no auto control_response")
    expect(cPlan.planCompletions.count == 1, "c ExitPlanMode: expected 1 .planCompleted event, got \(cPlan.planCompletions.count)")
    expect(cPlan.planCompletions[0].id == "toolu_plan_c", "c ExitPlanMode: planCompleted id mismatch")
    expect(cPlan.planCompletions[0].markdown == "# Plan\n\n1. Do the thing", "c ExitPlanMode: planCompleted markdown mismatch")
    expect(cPlan.approvals.count == 1, "c ExitPlanMode: expected 1 .approval event, got \(cPlan.approvals.count)")
    expect(cPlan.approvals[0].kind == .plan, "c ExitPlanMode: expected approval kind .plan")
    expect(cPlan.approvals[0].id == "req-c-plan", "c ExitPlanMode: approval id mismatch")
    expect(cPlan.questions.isEmpty, "c ExitPlanMode: must not emit .question")
    expect(cPlan.pendingToolIDs.contains("req-c-plan"), "c ExitPlanMode: pendingTools must contain request")

    let interactiveInput: JSONValue = [
        "file_path": .string("/tmp/tivano-claude-permission-check/notes.md"),
        "content": .string("hello"),
    ]
    let cInteractive = try await runCase(
        peer: peer,
        requestID: "req-c-interactive",
        request: [
            "subtype": "can_use_tool",
            "tool_name": "Write",
            "input": interactiveInput,
            "tool_use_id": "toolu_interactive_c",
            "requires_user_interaction": true,
        ],
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expectGated(cInteractive, requestID: "req-c-interactive", label: "c requires_user_interaction tool")
    expect(cInteractive.questions.isEmpty, "c requires_user_interaction: must not emit .question")
    expect(cInteractive.planCompletions.isEmpty, "c requires_user_interaction: must not emit .planCompleted")

    // (d) Mode & transition guards (including Bash decision_reason in supervised mode).
    let dSupervisedBash = try await runCase(
        peer: peer,
        requestID: "req-d-supervised-bash",
        request: Fixtures.bashRequest(toolUseID: "toolu_bash_d"),
        runtimeMode: .supervised,
        interactionMode: .build
    )
    expectGated(dSupervisedBash, requestID: "req-d-supervised-bash", label: "d supervised Bash", expectedKind: .command)
    expect(
        dSupervisedBash.approvals[0].reason == "This shell -c script runs rm and could not be checked",
        "d supervised Bash: decision_reason must still reach ApprovalRequest.reason"
    )

    let guards: [(String, RuntimeMode, InteractionMode, Bool)] = [
        ("req-d-supervised", .supervised, .build, true),
        ("req-d-auto-accept-edits", .autoAcceptEdits, .build, true),
        ("req-d-auto", .auto, .build, true),
        ("req-d-plan", .fullAccess, .plan, true),
        ("req-d-unconfirmed", .fullAccess, .build, false),
    ]
    for (requestID, runtimeMode, interactionMode, confirmed) in guards {
        let outcome = try await runCase(
            peer: peer,
            requestID: requestID,
            request: Fixtures.writeRequest(toolUseID: "toolu_" + requestID),
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            permissionModeIsConfirmed: confirmed
        )
        expectGated(outcome, requestID: requestID, label: "d \(requestID)", expectedKind: .fileChange)
        expect(outcome.questions.isEmpty, "d \(requestID): must not emit .question")
        expect(outcome.planCompletions.isEmpty, "d \(requestID): must not emit .planCompleted")
    }

    // (e) deniesShell guard under confirmed full access.
    let eBash = try await runCase(
        peer: peer,
        requestID: "req-e-bash",
        request: Fixtures.bashRequest(toolUseID: "toolu_bash_e"),
        runtimeMode: .fullAccess,
        interactionMode: .build,
        deniesShell: true
    )
    expectGated(eBash, requestID: "req-e-bash", label: "e fullAccess deniesShell Bash", expectedKind: .command)
    expect(eBash.questions.isEmpty && eBash.planCompletions.isEmpty, "e fullAccess deniesShell Bash: unexpected question/plan events")

    let eWrite = try await runCase(
        peer: peer,
        requestID: "req-e-write",
        request: Fixtures.writeRequest(toolUseID: "toolu_write_e"),
        runtimeMode: .fullAccess,
        interactionMode: .build,
        deniesShell: true
    )
    expectAutoApproved(eWrite, requestID: "req-e-write", updatedInput: Fixtures.writeInput, label: "e fullAccess deniesShell Write")

    // (f) Unsupported control_request subtype returns an error control_response.
    let fUnsupported = try await runCase(
        peer: peer,
        requestID: "req-f",
        request: [
            "subtype": "set_permission_mode",
            "mode": "default",
        ],
        runtimeMode: .fullAccess,
        interactionMode: .build
    )
    expect(
        fUnsupported.controlResponses.count == 1,
        "f unsupported subtype: expected 1 control_response, got \(fUnsupported.controlResponses.count)"
    )
    let fMessage = fUnsupported.controlResponses[0]
    expect(fMessage["type"]?.string == "control_response", "f unsupported subtype: echoed frame type must be control_response")
    let fResponse = fMessage["response"]
    expect(
        fResponse?["subtype"]?.string == "error",
        "f unsupported subtype: expected error subtype, got \(String(describing: fResponse?["subtype"]))"
    )
    expect(fResponse?["request_id"]?.string == "req-f", "f unsupported subtype: request_id mismatch")
    expect((fResponse?["error"]?.string ?? "").isEmpty == false, "f unsupported subtype: error message must be non-empty")
    expect(
        fUnsupported.approvals.isEmpty && fUnsupported.questions.isEmpty && fUnsupported.planCompletions.isEmpty,
        "f unsupported subtype: must not emit approval/question/plan events"
    )
    expect(fUnsupported.pendingToolIDs.isEmpty, "f unsupported subtype: pendingTools must stay empty")

    // (g) Interruption guard: late can_use_tool requests after Stop are denied with interrupt: true, never auto-approved.
    let gInterrupted = try await runCase(
        peer: peer,
        requestID: "req-g-interrupted",
        request: Fixtures.bashRequest(toolUseID: "toolu_bash_g"),
        runtimeMode: .fullAccess,
        interactionMode: .build,
        interruptRequested: true
    )
    expect(
        gInterrupted.controlResponses.count == 1,
        "g interrupted fullAccess Bash: expected 1 control_response, got \(gInterrupted.controlResponses.count)"
    )
    let gResponse = gInterrupted.controlResponses[0]["response"]
    expect(gResponse?["subtype"]?.string == "success", "g interrupted: expected success control_response subtype")
    expect(gResponse?["request_id"]?.string == "req-g-interrupted", "g interrupted: request_id mismatch")
    let gPayload = gResponse?["response"]
    expect(gPayload?["behavior"]?.string == "deny", "g interrupted: expected behavior deny, got \(String(describing: gPayload?["behavior"]))")
    expect(gPayload?["interrupt"]?.bool == true, "g interrupted: expected interrupt == true")
    expect(gPayload?["message"]?.string == "The user stopped the turn.", "g interrupted: unexpected deny message")
    expect(
        gInterrupted.approvals.isEmpty && gInterrupted.questions.isEmpty && gInterrupted.planCompletions.isEmpty,
        "g interrupted: must not emit approval/question/plan events"
    )
    expect(gInterrupted.pendingToolIDs.isEmpty, "g interrupted: pendingTools must stay empty")

    print("PASS: Claude fullAccess auto-approval, interactive exclusions, mode/transition/deniesShell/interrupt guards, and unsupported control_request response")
}

@main
struct Main {
    static func main() async {
        do {
            try await runAll()
        } catch {
            fputs("FAIL: permission probe threw \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def check_static_dispatch(source: str, failures: list[str]) -> None:
    case_count = source.count('case "control_request":')
    if case_count != 1:
        failures.append(f'ClaudeSession.swift: expected `case "control_request":` once, found {case_count}')
    if not re.search(r'case\s+"control_request":\s*handleControlRequest\(message\)', source):
        failures.append('ClaudeSession.swift: `case "control_request":` must dispatch to `handleControlRequest(message)`')


def build_swift_harness(claude_source: str, failures: list[str]) -> str | None:
    extracted = []
    for marker in DECLARATION_MARKERS:
        part = extract_unique_declaration(claude_source, marker, 'ClaudeSession.swift', failures)
        if part is None:
            return None
        extracted.append(part.rstrip('\n'))
    methods_code = '\n\n'.join(extracted)
    return SWIFT_TEMPLATE.replace('__EXTRACTED_METHODS__', methods_code)


def kill_group(process: subprocess.Popen) -> None:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def run_probe(
    binary: Path,
    peer_py: Path,
    directory: Path,
    timeout: float,
    failures: list[str],
) -> tuple[int, str, str] | None:
    process = subprocess.Popen(
        [str(binary), str(peer_py)],
        cwd=directory,
        env={
            'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
            'HOME': str(directory),
            'TMPDIR': str(directory),
        },
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            kill_group(process)
            stdout, stderr = process.communicate()
            failures.append(f'probe timed out after {timeout:.0f}s:\n{(stderr or stdout).strip()}')
            return None
        return process.returncode, stdout, stderr
    finally:
        kill_group(process)
        if process.poll() is None:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def main() -> int:
    if sys.flags.optimize:
        raise SystemExit('run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled')
    failures: list[str] = []
    for path in (JSON_VALUE, STDIO_FRAMER, STREAM_COALESCING, STDIO_PROCESS, CLAUDE_SESSION):
        if not path.is_file():
            failures.append(f'missing required file {path.relative_to(ROOT)}')
    if failures:
        fail_all(failures)

    claude_source = CLAUDE_SESSION.read_text(encoding='utf-8')
    check_static_dispatch(claude_source, failures)
    harness_swift = build_swift_harness(claude_source, failures)
    if failures or harness_swift is None:
        fail_all(failures)

    deadline = time.monotonic() + 95.0
    with tempfile.TemporaryDirectory(prefix='tivano-claude-permission-') as temp:
        directory = Path(temp)
        main_swift = directory / 'main.swift'
        peer_py = directory / 'fake_claude.py'
        binary = directory / 'probe'
        main_swift.write_text(harness_swift, encoding='utf-8')
        peer_py.write_text(FAKE_PEER_PY, encoding='utf-8')
        peer_py.chmod(peer_py.stat().st_mode | stat.S_IXUSR)

        compile_timeout = max(5.0, deadline - time.monotonic())
        try:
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
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f'xcrun swiftc failed to finish within timeout: {error}')
            fail_all(failures)

        if compiled.returncode != 0:
            failures.append(f'xcrun swiftc exited {compiled.returncode}:\n{(compiled.stderr or compiled.stdout).strip()}')
            fail_all(failures)

        run_timeout = max(5.0, deadline - time.monotonic())
        ran = run_probe(binary, peer_py, directory, run_timeout, failures)
        if ran is None:
            fail_all(failures)
        returncode, stdout, stderr = ran
        if returncode != 0:
            failures.append(f'probe exited {returncode}:\n{(stderr or stdout).strip()}')
            fail_all(failures)

        print(stdout.strip())

    print('PASS: Claude fullAccess can_use_tool permission checks passed against offline fake peer')
    return 0


if __name__ == '__main__':
    sys.exit(main())
