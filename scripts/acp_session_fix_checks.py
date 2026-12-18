#!/usr/bin/env python3
"""Offline guard: ACP probe MCP suppression, boolean fast config option, form elicitation, and DSH settings copy.

Compiles production `ACPSession.swift` and `ProviderSession.swift` with fail-closed in-memory
shims (injecting an MCP server and a skipped MCP server without ever reading user MCP files)
and drives a scripted fake ACP peer (`scripts/fixtures/acp_config_peer.py`) over stdio:
- `probeModels` sends an empty `mcpServers` array on `session/new`.
- `attachesMCPServers = false` sends an empty `mcpServers` array on `session/load` and
  `session/resume` and emits no skipped-servers warning notice.
- A normal session (`attachesMCPServers = true`, default) sends the injected MCP server and
  emits the skipped-servers warning notice.
- A peer advertising `fast` (`category: "model_config"`) with `type: "boolean"` receives
  `{"type": "boolean", "value": true|false}` (JSON boolean) and parses `currentValue` from
  both JSON booleans and `"true"`/`"false"` strings.
- A peer advertising `fast` with `type: "select"` receives the string value id `"true"`/`"false"`
  without `"type": "boolean"` and parses `currentValue` from both strings and JSON booleans.
- `ACPQuestionForm` parses Antigravity multi/single `qN`+`qN_other` forms, standalone `q1_other`,
  Kimi multi-question forms, and `enum`+`enumNames`, and maps choice/free-form answers back to wire values.
- `.antigravity` sessions advertise `clientCapabilities.elicitation.form`, present human-readable
  elicitation questions, and reply with `accept` wire content or `cancel` on skip.
- Recycled `messageId`/`toolCallId` values across prompts and ACPSession instances emit distinct
  scoped IDs while keeping prompt-local delta/tool/approval correlation intact.
- `ACPSession.dshAPIKeyRequired` points to `Settings › Provider management › Tivano Code`.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import platform
import re
import shlex
import subprocess
import sys
import tempfile
import time
from typing import Any, Dict, List, Tuple

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get("TIVANO_CHECK_ROOT") or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / "Tivano/Services/Providers/ACPSession.swift"
PROVIDER_SESSION = ROOT / "Tivano/Services/Providers/ProviderSession.swift"
PEER_SCRIPT = ROOT / "scripts/fixtures/acp_config_peer.py"

EXPECTED_DSH_COPY = (
    "DeepSeek Harness needs a signed-in DeepSeek account or a DeepSeek API key. "
    "Sign in with the DeepSeek Harness app, or add a key to the DeepSeek endpoint "
    "in Settings › Provider management › Tivano Code."
)
STALE_DSH_COPY = "Settings › Provider management › DeepSeek."

SWIFT_SOURCES: Tuple[str, ...] = (
    "Tivano/Services/Providers/ACPCapabilities.swift",
    "Tivano/Services/Providers/ACPSession.swift",
    "Tivano/Services/Providers/ACPSession+Antigravity.swift",
    "Tivano/Services/Providers/ACPSession+CommandCode.swift",
    "Tivano/Services/Providers/ACPSession+Kimi.swift",
    "Tivano/Services/Providers/ACPSession+MiniMax.swift",
    "Tivano/Services/Providers/DshCLI.swift",
    "Tivano/Services/Providers/DshPatches.swift",
    "Tivano/Services/Providers/DshReportGuard.swift",
    "Tivano/Services/Providers/DshMarketplace.swift",
    "Tivano/Services/Providers/DshMarketplaceBootstrap.swift",
    "Tivano/Services/Providers/ACPQuestionForm.swift",
    "Tivano/Services/Providers/ProviderSession.swift",
    "Tivano/Services/Providers/SessionSupport.swift",
    "Tivano/Core/Support/JSONRPC.swift",
    "Tivano/Core/Support/StdioProcess.swift",
    "Tivano/Core/Support/StreamCoalescing.swift",
    "Tivano/Core/Support/StdioFramer.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/StoragePaths.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Core/Support/ShellReadOnlyApproval.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/DecisionModel.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/ProviderAccount.swift",
    "Tivano/Core/Models/ModelFamilies.swift",
    "Tivano/Core/Models/DshAgentMode.swift",
    "Tivano/Core/Models/Voice.swift",
    "Tivano/Core/Models/ZaiRegion.swift",
    "Tivano/Core/Models/Requests.swift",
    "Tivano/Core/Models/TokenSpend.swift",
)

EXTRACTED_TYPES: Dict[str, Tuple[str, ...]] = {
    "Tivano/Core/Models/Timeline.swift": (
        "Attachment",
        "ToolCall",
        "FileEdit",
        "TodoStep",
        "Notice",
        "LimitNotice",
        "TurnStatus",
        "ContextUsage",
    ),
    "Tivano/Services/Providers/ProviderRegistry.swift": ("ProviderStatus",),
}

SHIMS_SWIFT = r'''import Foundation

enum CaptureRun {
    static var storageRoot: URL? {
        ProcessInfo.processInfo.environment["ACP_FIX_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    static var defaults: UserDefaults? { nil }
}
struct HydraLaunch: Sendable {}
enum LoginEnvironment {
    static var homeDirectory: String { ProcessInfo.processInfo.environment["HOME"] ?? NSTemporaryDirectory() }
    static var current: [String: String] { ProcessInfo.processInfo.environment }
    static func load() async {}
}
struct ShellResult: Sendable {
    var succeeded = false
    var status: Int32 { succeeded ? 0 : 1 }
    var output = ""
    var stdout: Data { Data(output.utf8) }
    var errorOutput = ""
}
enum Shell {
    static func run(_ executable: URL, _ arguments: [String], in directory: URL? = nil, environment: [String: String], timeout: Double) async throws -> ShellResult {
        throw ProviderError.failed("Fixture does not exercise Shell preflight")
    }
}
enum Storage {
    static func importAttachment(from url: URL) throws -> Attachment { throw ProviderError.failed("No fixture images") }
    static func importAttachment(data: Data, name: String, fileExtension: String) throws -> Attachment { throw ProviderError.failed("No fixture images") }
}
enum MCPProviderConfig {
    // Static injected fixture: never reads the user's real MCP config or launches real MCP servers.
    static func acpServers(allowsHTTP: Bool) async -> (servers: JSONValue, skipped: [String]) {
        let server: JSONValue = allowsHTTP
            ? ["type": "http", "name": "injected-mcp", "url": "https://fixture.invalid/mcp", "headers": []]
            : ["name": "injected-mcp", "command": "/not-executed/mcp", "args": [], "env": []]
        return (.array([server]), ["missing-mcp"])
    }
}
@MainActor final class TokenLedger {
    static let shared = TokenLedger()
    func record(spend: Int, on date: Date = Date()) {}
}
enum ProviderRegistry { static let antigravitySeed: [ModelOption] = [] }
final class AntigravityLogTailer {
    init(url: URL, onLine: @escaping @Sendable (String) -> Void) {}
    func setTurnActive(_ active: Bool) {}
    func shutDown() {}
}
@MainActor enum AntigravitySession {
    static let efforts = ["low", "medium", "high", "xhigh", "max"]
    static func makeLogFileURL() -> URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["ACP_FIX_ROOT"] ?? NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("antigravity.log")
    }
    nonisolated static func parseRetryDetails(_ line: String) -> (attempt: Int, reason: String, labelKey: String)? { nil }
    static func retryNotice(attempt: Int, reason: String, labelKey: String) -> Notice { Notice(level: .warning, message: reason) }
    static func loginHint(in text: String) -> String? { nil }
    static func addingSeedRows(_ catalog: [ModelOption], seed: [ModelOption]) -> [ModelOption] { catalog }
    static func normalize(model: String?, effort: String?, catalog: [ModelOption]) -> (model: String?, effort: String?) { (model, effort) }
}
'''

HARNESS_SWIFT = r'''import Foundation
import Darwin

struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

@MainActor final class Recorder {
    var notices: [String] = []
    var turns: [TurnStatus] = []
    var errors: [String] = []
    var questions: [QuestionRequest] = []
    var messageDeltaIDs: [String] = []
    var messageCompletedIDs: [String] = []
    var toolStartedIDs: [String] = []
    var toolUpdatedIDs: [String] = []
    var approvals: [ApprovalRequest] = []

    func receive(_ event: ProviderEvent) {
        switch event {
        case .notice(let notice):
            notices.append(notice.message)
        case .question(let request):
            questions.append(request)
        case .messageDelta(let id, _):
            messageDeltaIDs.append(id)
        case .messageCompleted(let id, _):
            messageCompletedIDs.append(id)
        case .toolStarted(let id, _):
            toolStartedIDs.append(id)
        case .toolUpdated(let id, _):
            toolUpdatedIDs.append(id)
        case .approval(let request):
            approvals.append(request)
        case .turnCompleted(let status, let error):
            turns.append(status)
            if let error { errors.append(error) }
        default:
            break
        }
    }
}

@main struct Harness {
    @MainActor static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["ACP_FIX_CASE"] ?? ""
        let root = URL(fileURLWithPath: environment["ACP_FIX_ROOT"]!, isDirectory: true)
        let peer = URL(fileURLWithPath: CommandLine.arguments[1])
        var failed = false
        var activeSession: ACPSession?

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }

        func makeSession(
            provider: ProviderKind = .opencode,
            resumeID: String? = nil,
            attachesMCPServers: Bool = true,
            fastMode: Bool = false,
            runtimeMode: RuntimeMode = .supervised
        ) -> (ACPSession, Recorder) {
            var configuration = SessionConfiguration(
                provider: provider,
                executable: peer,
                workingDirectory: root,
                environment: environment,
                runtimeMode: runtimeMode,
                interactionMode: .build
            )
            configuration.resumeID = resumeID
            configuration.attachesMCPServers = attachesMCPServers
            configuration.fastMode = fastMode
            let session = ACPSession(configuration: configuration)
            activeSession = session
            let recorder = Recorder()
            session.onEvent = { recorder.receive($0) }
            return (session, recorder)
        }

        func parseJSON(_ raw: String) throws -> JSONValue {
            guard let value = JSONValue.parse(raw) else {
                throw Failure(message: "Invalid fixture JSON")
            }
            return value
        }

        func expectResponse(
            _ form: ACPQuestionForm,
            answers: [String: [String]],
            written: [String: String] = [:],
            equals expected: JSONValue,
            _ label: String
        ) throws {
            let actual = form.response(answers: answers, written: written)
            try require(
                actual == expected,
                "\(label): expected \(expected.compactString), got \(actual?.compactString ?? "nil")"
            )
        }

        func waitForQuestion(
            _ recorder: Recorder,
            expectedCount: Int = 1
        ) async throws -> QuestionRequest {
            let deadline = Date.now.addingTimeInterval(8)
            while recorder.questions.count < expectedCount, recorder.turns.isEmpty, Date.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(
                recorder.questions.count >= expectedCount,
                "Expected \(expectedCount) question request(s), got \(recorder.questions.count) (turns=\(recorder.turns), notices=\(recorder.notices), errors=\(recorder.errors))"
            )
            return recorder.questions[expectedCount - 1]
        }

        func waitForApproval(
            _ recorder: Recorder,
            expectedCount: Int = 1
        ) async throws -> ApprovalRequest {
            let deadline = Date.now.addingTimeInterval(8)
            while recorder.approvals.count < expectedCount, Date.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(
                recorder.approvals.count >= expectedCount,
                "Expected \(expectedCount) approval request(s), got \(recorder.approvals.count) (turns=\(recorder.turns), notices=\(recorder.notices), errors=\(recorder.errors))"
            )
            return recorder.approvals[expectedCount - 1]
        }

        func approve(
            _ session: ACPSession,
            _ approval: ApprovalRequest
        ) async throws {
            guard let option = approval.options.first(where: { $0.role == .approve }) else {
                throw Failure(message: "Approval \(approval.id) had no approve option: \(approval.options)")
            }
            let delivered: Bool = await withCheckedContinuation { continuation in
                session.resolveApproval(approval.id, optionID: option.id) { ok in
                    continuation.resume(returning: ok)
                }
            }
            try require(delivered, "resolveApproval was not delivered for \(approval.id)")
        }

        func waitForCompletedTurn(
            _ recorder: Recorder,
            expectedCount: Int
        ) async throws {
            let deadline = Date.now.addingTimeInterval(8)
            while recorder.turns.count < expectedCount, Date.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(
                recorder.turns.count == expectedCount,
                "Expected \(expectedCount) completed turns, got \(recorder.turns.count): \(recorder.errors.joined(separator: "; "))"
            )
            try require(
                recorder.turns[expectedCount - 1] == .completed,
                "Turn \(expectedCount) ended with \(recorder.turns[expectedCount - 1]): \(recorder.errors.joined(separator: "; "))"
            )
        }

        func answerQuestion(
            _ session: ACPSession,
            requestID: String,
            answers: [String: [String]]
        ) async throws {
            let delivered: Bool = await withCheckedContinuation { continuation in
                session.answerQuestion(requestID, answers: answers) { ok in
                    continuation.resume(returning: ok)
                }
            }
            try require(delivered, "answerQuestion was not delivered for \(requestID)")
        }

        func sendTurn(
            _ session: ACPSession,
            fastMode: Bool,
            recorder: Recorder,
            expectedCount: Int
        ) async throws {
            try await session.send(TurnInput(
                text: "fixture",
                images: [],
                model: nil,
                effort: nil,
                fastMode: fastMode,
                runtimeMode: .supervised,
                interactionMode: .build
            ))
            try await waitForCompletedTurn(recorder, expectedCount: expectedCount)
        }

        do {
            switch name {
            case "probe-models":
                let models = try await ACPSession.probeModels(
                    provider: .opencode,
                    executable: peer,
                    environment: environment
                )
                try require(
                    models.map(\.id) == ["fixture-model"],
                    "Expected probed models [\"fixture-model\"], got \(models.map(\.id))"
                )

            case "probe-load-no-mcp":
                let (session, recorder) = makeSession(
                    provider: .opencode,
                    resumeID: "saved-session",
                    attachesMCPServers: false
                )
                let startedID = try await session.start()
                try require(startedID == "saved-session", "Expected saved-session, got \(startedID)")
                try require(recorder.notices.isEmpty, "Unexpected skipped-MCP notice on probe load: \(recorder.notices)")

            case "probe-resume-no-mcp":
                let (session, recorder) = makeSession(
                    provider: .antigravity,
                    resumeID: "saved-session",
                    attachesMCPServers: false
                )
                let startedID = try await session.start()
                try require(startedID == "saved-session", "Expected saved-session, got \(startedID)")
                try require(recorder.notices.isEmpty, "Unexpected skipped-MCP notice on probe resume: \(recorder.notices)")

            case "normal-session-mcp":
                let (session, recorder) = makeSession(provider: .opencode)
                try require(session.configuration.attachesMCPServers, "Default attachesMCPServers must be true")
                _ = try await session.start()
                try require(
                    recorder.notices.contains { $0.contains("missing-mcp") },
                    "Normal session must post skipped-MCP notice, got \(recorder.notices)"
                )

            case "fast-boolean-toggle":
                let (session, recorder) = makeSession(provider: .opencode, fastMode: false)
                _ = try await session.start()
                try await sendTurn(session, fastMode: true, recorder: recorder, expectedCount: 1)
                try await sendTurn(session, fastMode: true, recorder: recorder, expectedCount: 2)
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 3)

            case "fast-boolean-initial-true":
                let (session, recorder) = makeSession(provider: .opencode, fastMode: true)
                _ = try await session.start()
                try await sendTurn(session, fastMode: true, recorder: recorder, expectedCount: 1)
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 2)

            case "fast-boolean-string-current":
                let (session, recorder) = makeSession(provider: .opencode, fastMode: true)
                _ = try await session.start()
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 1)
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 2)

            case "fast-select-toggle":
                let (session, recorder) = makeSession(provider: .opencode, fastMode: false)
                _ = try await session.start()
                try await sendTurn(session, fastMode: true, recorder: recorder, expectedCount: 1)
                try await sendTurn(session, fastMode: true, recorder: recorder, expectedCount: 2)
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 3)

            case "fast-select-bool-current":
                let (session, recorder) = makeSession(provider: .opencode, fastMode: true)
                _ = try await session.start()
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 1)
                try await sendTurn(session, fastMode: false, recorder: recorder, expectedCount: 2)

            case "form-unit":
                // 1. Antigravity 2-question q1+q1_other & q2+q2_other
                let agyMultiParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "The agent has 2 questions.",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "q1": {
                        "type": "string",
                        "title": "你要留档的「两套方案」具体指哪两组？",
                        "oneOf": [
                          {"const": "1", "title": "方案 A (Recommended)"},
                          {"const": "2", "title": "方案 B"},
                          {"const": "3", "title": "方案 C"}
                        ]
                      },
                      "q1_other": {
                        "type": "string",
                        "title": "Other",
                        "description": "Optional free-form answer to: 你要留档的「两套方案」具体指哪两组？"
                      },
                      "q2": {
                        "type": "array",
                        "title": "你希望采用哪种留档方式？",
                        "items": {
                          "anyOf": [
                            {"const": "1", "title": "写入文档"},
                            {"const": "2", "title": "写入记忆"}
                          ]
                        }
                      },
                      "q2_other": {
                        "type": "string",
                        "title": "Other",
                        "description": "Optional free-form answer to: 你希望采用哪种留档方式？"
                      }
                    }
                  }
                }
                """#)
                guard let agyMulti = ACPQuestionForm(agyMultiParams) else {
                    throw Failure(message: "Failed to parse Antigravity 2-question form")
                }
                try require(agyMulti.questions.count == 2, "Expected 2 Antigravity questions, got \(agyMulti.questions.count)")
                try require(agyMulti.required.isEmpty, "Expected no required keys on Antigravity form, got \(agyMulti.required)")
                let aq1 = agyMulti.questions[0]
                let aq2 = agyMulti.questions[1]
                try require(aq1.id == "q1", "Expected aq1.id == q1, got \(aq1.id)")
                try require(aq1.header == "", "Expected empty header for aq1, got \(aq1.header)")
                try require(aq1.prompt == "你要留档的「两套方案」具体指哪两组？", "Unexpected aq1.prompt: \(aq1.prompt)")
                try require(
                    aq1.choices.map(\.label) == ["方案 A (Recommended)", "方案 B", "方案 C"],
                    "Unexpected aq1 choices: \(aq1.choices.map(\.label))"
                )
                try require(!aq1.allowsMultiple && aq1.allowsOther, "Expected aq1 single-select with allowsOther=true")
                try require(aq2.id == "q2", "Expected aq2.id == q2, got \(aq2.id)")
                try require(aq2.header == "", "Expected empty header for aq2, got \(aq2.header)")
                try require(aq2.prompt == "你希望采用哪种留档方式？", "Unexpected aq2.prompt: \(aq2.prompt)")
                try require(
                    aq2.choices.map(\.label) == ["写入文档", "写入记忆"],
                    "Unexpected aq2 choices: \(aq2.choices.map(\.label))"
                )
                try require(aq2.allowsMultiple && aq2.allowsOther, "Expected aq2 multi-select with allowsOther=true")
                try expectResponse(
                    agyMulti,
                    answers: ["q1": ["方案 A (Recommended)"], "q2": ["写入文档", "写入记忆"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1":"1","q2":["1","2"]}}"#),
                    "Antigravity choice-only"
                )
                try expectResponse(
                    agyMulti,
                    answers: ["q1": ["自定义两组"], "q2": ["仅记入日志"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1_other":"自定义两组","q2_other":"仅记入日志"}}"#),
                    "Antigravity free-form-only"
                )
                try expectResponse(
                    agyMulti,
                    answers: ["q1": ["方案 B"], "q2": ["写入文档", "保留历史"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1":"2","q2":["1"],"q2_other":"保留历史"}}"#),
                    "Antigravity choice+free-form"
                )

                // 2. Antigravity 1-question ("The agent has a question.")
                let agySingleParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "The agent has a question.",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "q1": {
                        "type": "string",
                        "title": "是否继续执行迁移？",
                        "oneOf": [
                          {"const": "1", "title": "继续 (Recommended)"},
                          {"const": "2", "title": "先暂停"}
                        ]
                      },
                      "q1_other": {
                        "type": "string",
                        "title": "Other",
                        "description": "Optional free-form answer to: 是否继续执行迁移？"
                      }
                    }
                  }
                }
                """#)
                guard let agySingle = ACPQuestionForm(agySingleParams) else {
                    throw Failure(message: "Failed to parse Antigravity 1-question form")
                }
                try require(agySingle.questions.count == 1, "Expected 1 Antigravity question, got \(agySingle.questions.count)")
                let single = agySingle.questions[0]
                try require(single.id == "q1", "Expected single.id == q1, got \(single.id)")
                try require(single.header == "", "Expected empty header for Antigravity 1-question, got \(single.header)")
                try require(single.prompt == "是否继续执行迁移？", "Unexpected single.prompt: \(single.prompt)")
                try require(
                    single.choices.map(\.label) == ["继续 (Recommended)", "先暂停"],
                    "Unexpected single choices: \(single.choices.map(\.label))"
                )
                try require(!single.allowsMultiple && single.allowsOther, "Expected single-select with allowsOther=true")
                try expectResponse(
                    agySingle,
                    answers: ["q1": ["先暂停"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1":"2"}}"#),
                    "Antigravity 1-question choice"
                )
                try expectResponse(
                    agySingle,
                    answers: ["q1": ["稍后再说"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1_other":"稍后再说"}}"#),
                    "Antigravity 1-question free-form"
                )

                // 3. Standalone q1_other with no q1
                let standaloneOtherParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "The agent has a question.",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "q1_other": {
                        "type": "string",
                        "title": "请补充具体说明"
                      }
                    }
                  }
                }
                """#)
                guard let standaloneOther = ACPQuestionForm(standaloneOtherParams) else {
                    throw Failure(message: "Failed to parse standalone q1_other form")
                }
                try require(standaloneOther.questions.count == 1, "Expected 1 standalone question, got \(standaloneOther.questions.count)")
                let solo = standaloneOther.questions[0]
                try require(solo.id == "q1_other", "Expected solo.id == q1_other, got \(solo.id)")
                try require(solo.header == "", "Expected empty header for standalone q1_other, got \(solo.header)")
                try require(solo.prompt == "请补充具体说明", "Expected solo.prompt == title, got \(solo.prompt)")
                try require(solo.choices.isEmpty && !solo.allowsMultiple && solo.allowsOther, "Expected standalone free-form question")
                try expectResponse(
                    standaloneOther,
                    answers: ["q1_other": ["补充内容"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1_other":"补充内容"}}"#),
                    "Standalone q1_other response"
                )

                // 4. Kimi 2-question (q0/q1)
                let kimiParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "Which auth?\nWhich style?",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "q0": {
                        "type": "string",
                        "title": "Auth",
                        "oneOf": [
                          {"const": "OAuth", "title": "OAuth", "description": "Browser sign-in"},
                          {"const": "API Key", "title": "API Key", "description": "Static token"}
                        ]
                      },
                      "q1": {
                        "type": "array",
                        "title": "Style",
                        "items": {
                          "anyOf": [
                            {"const": "Compact", "title": "Compact"},
                            {"const": "Verbose", "title": "Verbose"}
                          ]
                        }
                      }
                    },
                    "required": ["q0", "q1"]
                  }
                }
                """#)
                guard let kimiForm = ACPQuestionForm(kimiParams) else {
                    throw Failure(message: "Failed to parse Kimi 2-question form")
                }
                try require(kimiForm.questions.count == 2, "Expected 2 Kimi questions, got \(kimiForm.questions.count)")
                try require(kimiForm.required == ["q0", "q1"], "Expected Kimi required [q0, q1], got \(kimiForm.required)")
                let kq0 = kimiForm.questions[0]
                let kq1 = kimiForm.questions[1]
                try require(kq0.id == "q0" && kq0.header == "Auth" && kq0.prompt == "Which auth?", "Unexpected Kimi q0: \(kq0)")
                try require(!kq0.allowsMultiple && !kq0.allowsOther, "Expected Kimi q0 single-select with allowsOther=false")
                try require(kq0.choices.map(\.label) == ["OAuth", "API Key"], "Unexpected Kimi q0 choices: \(kq0.choices.map(\.label))")
                try require(kq1.id == "q1" && kq1.header == "Style" && kq1.prompt == "Which style?", "Unexpected Kimi q1: \(kq1)")
                try require(kq1.allowsMultiple && !kq1.allowsOther, "Expected Kimi q1 multi-select with allowsOther=false")
                try require(kq1.choices.map(\.label) == ["Compact", "Verbose"], "Unexpected Kimi q1 choices: \(kq1.choices.map(\.label))")
                try require(kimiForm.response(answers: ["q0": ["OAuth"]]) == nil, "Kimi form must reject missing required q1")
                try require(kimiForm.response(answers: ["q0": ["Custom"], "q1": ["Compact"]]) == nil, "Kimi form must reject free-form when allowsOther=false")
                try expectResponse(
                    kimiForm,
                    answers: ["q0": ["OAuth"], "q1": ["Compact", "Verbose"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"q0":"OAuth","q1":["Compact","Verbose"]}}"#),
                    "Kimi 2-question response"
                )

                // 5. enum + enumNames
                let enumParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "Pick a priority.",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "choice": {
                        "type": "string",
                        "title": "Priority",
                        "enum": ["1", "2"],
                        "enumNames": ["First", "Second"]
                      }
                    },
                    "required": ["choice"]
                  }
                }
                """#)
                guard let enumForm = ACPQuestionForm(enumParams) else {
                    throw Failure(message: "Failed to parse enum+enumNames form")
                }
                try require(enumForm.questions.count == 1, "Expected 1 enum question, got \(enumForm.questions.count)")
                let eq = enumForm.questions[0]
                try require(eq.id == "choice", "Expected eq.id == choice, got \(eq.id)")
                try require(eq.choices.map(\.label) == ["First", "Second"], "Expected enumNames labels [First, Second], got \(eq.choices.map(\.label))")
                try require(!eq.allowsOther, "Expected enum question allowsOther=false")
                try expectResponse(
                    enumForm,
                    answers: ["choice": ["First"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"choice":"1"}}"#),
                    "enum+enumNames First -> 1"
                )
                try expectResponse(
                    enumForm,
                    answers: ["choice": ["Second"]],
                    equals: try parseJSON(#"{"action":"accept","content":{"choice":"2"}}"#),
                    "enum+enumNames Second -> 2"
                )

                // 6. Written Other text matching an unselected choice label stays in _other
                try expectResponse(
                    agyMulti,
                    answers: ["q1": ["方案 B"], "q2": ["写入文档", "写入记忆"]],
                    written: ["q1": "方案 B", "q2": "写入记忆"],
                    equals: try parseJSON(#"{"action":"accept","content":{"q1_other":"方案 B","q2":["1"],"q2_other":"写入记忆"}}"#),
                    "Antigravity written Other matching unselected choice label"
                )

                // 7. Multi-field form without title/description keeps shared single-line message
                let untitledMultiParams = try parseJSON(#"""
                {
                  "mode": "form",
                  "message": "Sign in to continue.",
                  "requestedSchema": {
                    "type": "object",
                    "properties": {
                      "q1": {"type": "string"},
                      "q2": {"type": "string", "format": "password"}
                    },
                    "required": ["q1", "q2"]
                  }
                }
                """#)
                guard let untitledMulti = ACPQuestionForm(untitledMultiParams) else {
                    throw Failure(message: "Failed to parse untitled multi-field form")
                }
                try require(untitledMulti.questions.count == 2, "Expected 2 untitled questions, got \(untitledMulti.questions.count)")
                try require(
                    untitledMulti.questions[0].header == "q1" && untitledMulti.questions[0].prompt == "Sign in to continue."
                        && untitledMulti.questions[1].header == "q2" && untitledMulti.questions[1].prompt == "Sign in to continue.",
                    "Expected shared single-line message with key headers on untitled fields, got \(untitledMulti.questions)"
                )

            case "recycled-item-ids":
                func sendPrompt(_ session: ACPSession) async throws {
                    try await session.send(TurnInput(
                        text: "fixture",
                        images: [],
                        model: nil,
                        effort: nil,
                        fastMode: false,
                        runtimeMode: .supervised,
                        interactionMode: .build
                    ))
                }

                let (session1, recorder1) = makeSession(provider: .opencode)
                _ = try await session1.start()

                // Prompt 1 on session instance #1.
                try await sendPrompt(session1)
                let approval1 = try await waitForApproval(recorder1, expectedCount: 1)
                try await approve(session1, approval1)
                try await waitForCompletedTurn(recorder1, expectedCount: 1)
                try require(
                    recorder1.messageDeltaIDs.count == 2,
                    "Prompt 1: expected 2 messageDelta events, got \(recorder1.messageDeltaIDs)"
                )
                try require(
                    recorder1.messageDeltaIDs[0] == recorder1.messageDeltaIDs[1],
                    "Prompt 1: both step-257 chunks must share one identical messageDelta id, got \(recorder1.messageDeltaIDs)"
                )
                try require(
                    recorder1.toolStartedIDs.count == 1,
                    "Prompt 1: expected 1 toolStarted event, got \(recorder1.toolStartedIDs)"
                )
                let toolID1 = recorder1.toolStartedIDs[0]
                try require(
                    !recorder1.toolUpdatedIDs.isEmpty && recorder1.toolUpdatedIDs.allSatisfy { $0 == toolID1 },
                    "Prompt 1: toolUpdated ids must all equal toolStarted id \(toolID1), got \(recorder1.toolUpdatedIDs)"
                )
                try require(
                    approval1.toolItemID == toolID1,
                    "Prompt 1: ApprovalRequest.toolItemID \(approval1.toolItemID ?? "nil") must equal toolStarted id \(toolID1)"
                )
                let messageID1 = recorder1.messageDeltaIDs[0]

                // Prompt 2 on the same session instance recycles both raw IDs.
                let updatesBeforePrompt2 = recorder1.toolUpdatedIDs.count
                try await sendPrompt(session1)
                let approval2 = try await waitForApproval(recorder1, expectedCount: 2)
                try await approve(session1, approval2)
                try await waitForCompletedTurn(recorder1, expectedCount: 2)
                let prompt2Messages = Array(recorder1.messageDeltaIDs.dropFirst(2))
                try require(
                    prompt2Messages.count == 2 && prompt2Messages[0] == prompt2Messages[1],
                    "Prompt 2: both recycled step-257 chunks must share one messageDelta id, got \(prompt2Messages)"
                )
                let prompt2Tools = Array(recorder1.toolStartedIDs.dropFirst(1))
                try require(
                    prompt2Tools.count == 1,
                    "Prompt 2: expected 1 toolStarted event, got \(prompt2Tools)"
                )
                let toolID2 = prompt2Tools[0]
                try require(
                    approval2.toolItemID == toolID2,
                    "Prompt 2: ApprovalRequest.toolItemID \(approval2.toolItemID ?? "nil") must equal toolStarted id \(toolID2)"
                )
                let prompt2Updates = Array(recorder1.toolUpdatedIDs.dropFirst(updatesBeforePrompt2))
                try require(
                    !prompt2Updates.isEmpty && prompt2Updates.allSatisfy { $0 == toolID2 },
                    "Prompt 2: toolUpdated ids must all equal toolStarted id \(toolID2), got \(prompt2Updates)"
                )
                let messageID2 = prompt2Messages[0]

                // A fresh ACPSession instance (#2) recycles the same raw IDs again.
                await session1.stopAndWait(timeout: 5)
                activeSession = nil
                let (session2, recorder2) = makeSession(provider: .opencode)
                _ = try await session2.start()
                try await sendPrompt(session2)
                let approval3 = try await waitForApproval(recorder2, expectedCount: 1)
                try await approve(session2, approval3)
                try await waitForCompletedTurn(recorder2, expectedCount: 1)
                try require(
                    recorder2.messageDeltaIDs.count == 2
                        && recorder2.messageDeltaIDs[0] == recorder2.messageDeltaIDs[1],
                    "Instance #2: both recycled step-257 chunks must share one messageDelta id, got \(recorder2.messageDeltaIDs)"
                )
                try require(
                    recorder2.toolStartedIDs.count == 1,
                    "Instance #2: expected 1 toolStarted event, got \(recorder2.toolStartedIDs)"
                )
                let toolID3 = recorder2.toolStartedIDs[0]
                try require(
                    approval3.toolItemID == toolID3,
                    "Instance #2: ApprovalRequest.toolItemID \(approval3.toolItemID ?? "nil") must equal toolStarted id \(toolID3)"
                )
                try require(
                    !recorder2.toolUpdatedIDs.isEmpty && recorder2.toolUpdatedIDs.allSatisfy { $0 == toolID3 },
                    "Instance #2: toolUpdated ids must all equal toolStarted id \(toolID3), got \(recorder2.toolUpdatedIDs)"
                )
                let messageID3 = recorder2.messageDeltaIDs[0]

                let messageIDs = [messageID1, messageID2, messageID3]
                try require(
                    Set(messageIDs).count == 3,
                    "Message ids across prompt 1, prompt 2, and instance #2 must be mutually distinct, got \(messageIDs)"
                )
                try require(
                    !messageIDs.contains("message-step-257") && !messageIDs.contains("step-257"),
                    "Message ids must not reuse the bare raw step-257 id, got \(messageIDs)"
                )
                try require(
                    toolID1 == "call-1" && toolID2 == "call-1" && toolID3 == "call-1",
                    "Tool ids stay wire-matched at the ACP session boundary (ThreadRuntime isolates across turns), got \([toolID1, toolID2, toolID3])"
                )

            case "recycled-tool-cache-isolation":
                let (session, recorder) = makeSession(provider: .opencode, runtimeMode: .autoAcceptEdits)
                _ = try await session.start()
                try await session.send(TurnInput(
                    text: "fixture",
                    images: [],
                    model: nil,
                    effort: nil,
                    fastMode: false,
                    runtimeMode: .autoAcceptEdits,
                    interactionMode: .build
                ))
                // Tool 2 recycles call-1 omitting kind/rawInput after a completed .read call-1.
                // Under .autoAcceptEdits, stale .read + safe.txt MUST NOT auto-approve Tool 2.
                let approval = try await waitForApproval(recorder, expectedCount: 1)
                try require(
                    approval.kind == .tool && approval.title == "External action",
                    "Recycled toolCallId inherited stale kind/title: kind=\(approval.kind) title=\(approval.title)"
                )
                try require(
                    !(approval.detail ?? "").contains("safe.txt"),
                    "Recycled toolCallId inherited stale input path: \(approval.detail ?? "nil")"
                )
                try await approve(session, approval)
                try await waitForCompletedTurn(recorder, expectedCount: 1)

            case "antigravity-elicitation-answer":
                let (session, recorder) = makeSession(provider: .antigravity)
                _ = try await session.start()
                try await session.send(TurnInput(
                    text: "fixture",
                    images: [],
                    model: nil,
                    effort: nil,
                    fastMode: false,
                    runtimeMode: .supervised,
                    interactionMode: .build
                ))
                let request = try await waitForQuestion(recorder)
                try require(request.questions.count == 2, "Expected 2 elicitation questions, got \(request.questions.count)")
                let q1 = request.questions[0]
                let q2 = request.questions[1]
                try require(q1.id == "q1" && q1.header == "", "Expected q1 with empty header, got id=\(q1.id) header=\(q1.header)")
                try require(q1.prompt == "你要留档的「两套方案」具体指哪两组？", "Unexpected q1.prompt: \(q1.prompt)")
                try require(
                    q1.choices.map(\.label) == ["方案 A (Recommended)", "方案 B", "方案 C"],
                    "Unexpected q1 labels: \(q1.choices.map(\.label))"
                )
                try require(!q1.allowsMultiple && q1.allowsOther, "Expected q1 single-select with allowsOther=true")
                try require(q2.id == "q2" && q2.header == "", "Expected q2 with empty header, got id=\(q2.id) header=\(q2.header)")
                try require(q2.prompt == "你希望采用哪种留档方式？", "Unexpected q2.prompt: \(q2.prompt)")
                try require(
                    q2.choices.map(\.label) == ["写入文档", "写入记忆"],
                    "Unexpected q2 labels: \(q2.choices.map(\.label))"
                )
                try require(q2.allowsMultiple && q2.allowsOther, "Expected q2 multi-select with allowsOther=true")
                try await answerQuestion(
                    session,
                    requestID: request.id,
                    answers: ["q1": ["方案 B"], "q2": ["写入文档", "保留历史"]]
                )
                try await waitForCompletedTurn(recorder, expectedCount: 1)

            case "antigravity-elicitation-skip":
                let (session, recorder) = makeSession(provider: .antigravity)
                _ = try await session.start()
                try await session.send(TurnInput(
                    text: "fixture",
                    images: [],
                    model: nil,
                    effort: nil,
                    fastMode: false,
                    runtimeMode: .supervised,
                    interactionMode: .build
                ))
                let request = try await waitForQuestion(recorder)
                try require(request.questions.count == 2, "Expected 2 elicitation questions, got \(request.questions.count)")
                try await answerQuestion(session, requestID: request.id, answers: [:])
                try await waitForCompletedTurn(recorder, expectedCount: 1)

            default:
                throw Failure(message: "Unknown case \(name)")
            }
        } catch {
            failed = true
            FileHandle.standardError.write(Data("FAIL [\(name)]: \(error)\n".utf8))
        }

        if let activeSession {
            await activeSession.stopAndWait(timeout: 5)
        }
        if !failed {
            print("PASS \(name)")
        }
        exit(failed ? 1 : 0)
    }
}
'''

# Case name -> peer environment overrides
CASES: Tuple[Tuple[str, Dict[str, str]], ...] = (
    ("probe-models", {"ACP_FIX_FAST_TYPE": "none"}),
    ("probe-load-no-mcp", {"ACP_FIX_FAST_TYPE": "none"}),
    ("probe-resume-no-mcp", {"ACP_FIX_FAST_TYPE": "none"}),
    ("normal-session-mcp", {"ACP_FIX_FAST_TYPE": "none"}),
    (
        "fast-boolean-toggle",
        {
            "ACP_FIX_FAST_TYPE": "boolean",
            "ACP_FIX_FAST_CURRENT": "bool:false",
            "ACP_FIX_FAST_ECHO_FORM": "bool",
        },
    ),
    (
        "fast-boolean-initial-true",
        {
            "ACP_FIX_FAST_TYPE": "boolean",
            "ACP_FIX_FAST_CURRENT": "bool:true",
            "ACP_FIX_FAST_ECHO_FORM": "bool",
        },
    ),
    (
        "fast-boolean-string-current",
        {
            "ACP_FIX_FAST_TYPE": "boolean",
            "ACP_FIX_FAST_CURRENT": "str:true",
            "ACP_FIX_FAST_ECHO_FORM": "str",
        },
    ),
    (
        "fast-select-toggle",
        {
            "ACP_FIX_FAST_TYPE": "select",
            "ACP_FIX_FAST_CURRENT": "str:false",
            "ACP_FIX_FAST_ECHO_FORM": "str",
        },
    ),
    (
        "fast-select-bool-current",
        {
            "ACP_FIX_FAST_TYPE": "select",
            "ACP_FIX_FAST_CURRENT": "bool:true",
            "ACP_FIX_FAST_ECHO_FORM": "bool",
        },
    ),
    ("form-unit", {}),
    (
        "recycled-item-ids",
        {
            "ACP_FIX_FAST_TYPE": "none",
            "ACP_FIX_RECYCLED_IDS": "1",
        },
    ),
    (
        "recycled-tool-cache-isolation",
        {
            "ACP_FIX_FAST_TYPE": "none",
            "ACP_FIX_RECYCLED_TOOL_CACHE": "1",
        },
    ),
    (
        "antigravity-elicitation-answer",
        {
            "ACP_FIX_FAST_TYPE": "none",
            "ACP_FIX_ELICITATION": "antigravity-multi",
        },
    ),
    (
        "antigravity-elicitation-skip",
        {
            "ACP_FIX_FAST_TYPE": "none",
            "ACP_FIX_ELICITATION": "antigravity-multi",
        },
    ),
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_text(path: Path) -> str:
    if not path.is_file():
        fail(f"{path.relative_to(ROOT)} is missing")
    return path.read_text(encoding="utf-8")


def check_sources() -> None:
    acp = read_text(ACP)
    provider_session = read_text(PROVIDER_SESSION)

    if not PEER_SCRIPT.is_file():
        fail(f"{PEER_SCRIPT.relative_to(ROOT)} is missing")
    if "var attachesMCPServers = true" not in provider_session:
        fail("ProviderSession.swift: SessionConfiguration is missing `var attachesMCPServers = true`")
    if "func setConfigOption(_ configID: String, value: String) async throws" not in acp:
        fail("ACPSession.swift: setConfigOption(_:value: String) signature must remain intact")
    if EXPECTED_DSH_COPY not in acp:
        fail(f"ACPSession.swift: dshAPIKeyRequired copy does not match expected string: {EXPECTED_DSH_COPY!r}")
    if STALE_DSH_COPY in acp:
        fail(f"ACPSession.swift: stale settings path {STALE_DSH_COPY!r} is still present")


def build_extracted(output: Path) -> None:
    declarations: List[str] = []
    for rel_path, names in EXTRACTED_TYPES.items():
        text = read_text(ROOT / rel_path)
        for name in names:
            match = re.search(r"^(?:struct|enum) " + name + r"\b.*?^}", text, re.M | re.S)
            if not match:
                fail(f"{rel_path}: missing declaration for {name!r}")
            declarations.append(match.group())
    output.write_text("import Foundation\nimport ImageIO\n\n" + "\n\n".join(declarations) + "\n", encoding="utf-8")


def wait_peer_exited(case_dir: Path) -> bool:
    pid_file = case_dir / "peer.pid"
    if not pid_file.is_file():
        return True
    try:
        pid = int(pid_file.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return True
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.05)
    return False


def verify_wire(case_name: str, wire: List[Dict[str, Any]]) -> None:
    news = [m for m in wire if m.get("method") == "session/new"]
    loads = [m for m in wire if m.get("method") == "session/load"]
    resumes = [m for m in wire if m.get("method") == "session/resume"]
    set_opts = [m for m in wire if m.get("method") == "session/set_config_option"]

    if case_name == "probe-models":
        if len(news) != 1:
            fail(f"[{case_name}] expected 1 session/new, got {len(news)}")
        servers = news[0].get("params", {}).get("mcpServers")
        if servers != []:
            fail(f"[{case_name}] probe session/new must carry empty mcpServers [], got {servers!r}")
        return

    if case_name == "probe-load-no-mcp":
        if len(loads) != 1 or len(news) != 0:
            fail(f"[{case_name}] expected 1 session/load and 0 session/new, got loads={len(loads)} news={len(news)}")
        servers = loads[0].get("params", {}).get("mcpServers")
        if servers != []:
            fail(f"[{case_name}] session/load with attachesMCPServers=false must carry [], got {servers!r}")
        return

    if case_name == "probe-resume-no-mcp":
        if len(resumes) != 1 or len(news) != 0:
            fail(f"[{case_name}] expected 1 session/resume and 0 session/new, got resumes={len(resumes)} news={len(news)}")
        servers = resumes[0].get("params", {}).get("mcpServers")
        if servers != []:
            fail(f"[{case_name}] session/resume with attachesMCPServers=false must carry [], got {servers!r}")
        return

    if case_name == "normal-session-mcp":
        if len(news) != 1:
            fail(f"[{case_name}] expected 1 session/new, got {len(news)}")
        servers = news[0].get("params", {}).get("mcpServers")
        if not isinstance(servers, list) or len(servers) != 1 or servers[0].get("name") != "injected-mcp":
            fail(f"[{case_name}] normal session/new must carry injected-mcp server, got {servers!r}")
        return

    def expect_boolean_calls(expected_values: List[bool]) -> None:
        if len(set_opts) != len(expected_values):
            fail(f"[{case_name}] expected {len(expected_values)} set_config_option calls, got {len(set_opts)}: {set_opts!r}")
        for idx, expected in enumerate(expected_values):
            params = set_opts[idx].get("params", {})
            val = params.get("value")
            if (
                params.get("configId") != "fast"
                or params.get("type") != "boolean"
                or not isinstance(val, bool)
                or val is not expected
                or not isinstance(params.get("sessionId"), str)
            ):
                fail(f"[{case_name}] call {idx} expected boolean fast={expected!r} with type='boolean', got {params!r}")

    def expect_select_calls(expected_values: List[str]) -> None:
        if len(set_opts) != len(expected_values):
            fail(f"[{case_name}] expected {len(expected_values)} set_config_option calls, got {len(set_opts)}: {set_opts!r}")
        for idx, expected in enumerate(expected_values):
            params = set_opts[idx].get("params", {})
            val = params.get("value")
            if (
                params.get("configId") != "fast"
                or "type" in params
                or type(val) is not str
                or val != expected
                or not isinstance(params.get("sessionId"), str)
            ):
                fail(f"[{case_name}] call {idx} expected select fast={expected!r} without type, got {params!r}")

    if case_name == "fast-boolean-toggle":
        expect_boolean_calls([True, False])
    elif case_name == "fast-boolean-initial-true":
        expect_boolean_calls([False])
    elif case_name == "fast-boolean-string-current":
        expect_boolean_calls([False])
    elif case_name == "fast-select-toggle":
        expect_select_calls(["true", "false"])
    elif case_name == "fast-select-bool-current":
        expect_select_calls(["false"])
    elif case_name == "recycled-item-ids":
        prompts = [m for m in wire if m.get("method") == "session/prompt"]
        if len(prompts) != 3:
            fail(f"[{case_name}] expected 3 session/prompt calls, got {len(prompts)}")
        if len(news) != 2:
            fail(f"[{case_name}] expected 2 session/new calls (two instances), got {len(news)}")
        replies = [m for m in wire if m.get("method") is None and m.get("id") == "perm-recycled-1"]
        if len(replies) != 3:
            fail(f"[{case_name}] expected 3 replies to perm-recycled-1, got {len(replies)}: {replies!r}")
        for reply in replies:
            if reply.get("result", {}).get("outcome", {}).get("optionId") != "allow-once":
                fail(f"[{case_name}] expected approval outcome allow-once, got {reply.get('result')!r}")
    elif case_name == "recycled-tool-cache-isolation":
        replies = [m for m in wire if m.get("method") is None and m.get("id") == "perm-recycled-cache"]
        if len(replies) != 1:
            fail(f"[{case_name}] expected 1 reply to perm-recycled-cache, got {len(replies)}: {replies!r}")
        if replies[0].get("result", {}).get("outcome", {}).get("optionId") != "allow-once":
            fail(f"[{case_name}] expected explicit approval allow-once, got {replies[0].get('result')!r}")
    elif case_name in ("antigravity-elicitation-answer", "antigravity-elicitation-skip"):
        inits = [m for m in wire if m.get("method") == "initialize"]
        if len(inits) != 1:
            fail(f"[{case_name}] expected 1 initialize, got {len(inits)}")
        client_caps = inits[0].get("params", {}).get("clientCapabilities", {})
        elicitation_cap = client_caps.get("elicitation") if isinstance(client_caps, dict) else None
        if not isinstance(elicitation_cap, dict) or not isinstance(elicitation_cap.get("form"), dict):
            fail(f"[{case_name}] initialize must advertise clientCapabilities.elicitation.form, got {client_caps!r}")
        replies = [m for m in wire if m.get("method") is None and m.get("id") == "elicit-agy-1"]
        if len(replies) != 1:
            fail(f"[{case_name}] expected 1 client reply to elicit-agy-1, got {len(replies)}: {replies!r}")
        actual = replies[0].get("result")
        if case_name == "antigravity-elicitation-answer":
            expected: Dict[str, Any] = {
                "action": "accept",
                "content": {
                    "q1": "2",
                    "q2": ["1"],
                    "q2_other": "保留历史",
                },
            }
        else:
            expected = {"action": "cancel"}
        if actual != expected:
            fail(f"[{case_name}] expected elicit-agy-1 result {expected!r}, got {actual!r}")
    else:
        fail(f"Unhandled case {case_name!r}")


def check_behaviour() -> None:
    if sys.platform != "darwin":
        fail("macOS with Xcode Swift compiler required")
    compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip()
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    arch = platform.machine() or "arm64"

    with tempfile.TemporaryDirectory(prefix="tivano-acp-session-fix-") as temp:
        temp_dir = Path(temp).resolve()
        kit_dir = temp_dir / "kit"
        cache_dir = temp_dir / "cache"
        kit_dir.mkdir(parents=True, exist_ok=True)
        cache_dir.mkdir(parents=True, exist_ok=True)

        extracted = kit_dir / "Extracted.swift"
        shims = kit_dir / "Shims.swift"
        harness = kit_dir / "Harness.swift"
        binary = kit_dir / "acp-session-fix-checks"
        build_extracted(extracted)
        shims.write_text(SHIMS_SWIFT, encoding="utf-8")
        harness.write_text(HARNESS_SWIFT, encoding="utf-8")

        peer_wrapper = kit_dir / "acp-config-peer"
        peer_wrapper.write_text(
            "#!/bin/sh\nexec "
            + shlex.quote(str(Path(sys.executable).resolve()))
            + " -B "
            + shlex.quote(str(PEER_SCRIPT))
            + ' "$@"\n',
            encoding="utf-8",
        )
        peer_wrapper.chmod(0o700)

        sources = [str(ROOT / rel) for rel in SWIFT_SOURCES] + [str(extracted), str(shims), str(harness)]
        compile_env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(temp_dir / "compile-home"),
            "TMPDIR": str(temp_dir / "compile-tmp") + "/",
            "CLANG_MODULE_CACHE_PATH": str(cache_dir),
            "LANG": "en_US.UTF-8",
        }
        (temp_dir / "compile-home").mkdir(parents=True, exist_ok=True)
        (temp_dir / "compile-tmp").mkdir(parents=True, exist_ok=True)
        if "DEVELOPER_DIR" in os.environ:
            compile_env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

        build = subprocess.run(
            [
                compiler,
                "-swift-version", "5",
                "-parse-as-library",
                "-target", f"{arch}-apple-macos15.0",
                "-sdk", sdk,
                "-module-name", "ACPSessionFixChecks",
                "-module-cache-path", str(cache_dir),
                "-o", str(binary),
                *sources,
            ],
            env=compile_env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if build.returncode != 0:
            fail(f"ACPSession harness failed to compile:\n{(build.stderr or build.stdout).strip()[-4000:]}")

        for case_name, peer_env in CASES:
            case_dir = temp_dir / case_name
            home_dir = case_dir / "home"
            tmp_dir = case_dir / "tmp"
            home_dir.mkdir(parents=True, exist_ok=True)
            tmp_dir.mkdir(parents=True, exist_ok=True)
            env = {
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": str(home_dir),
                "TMPDIR": str(tmp_dir) + "/",
                "ACP_FIX_ROOT": str(case_dir),
                "ACP_FIX_CASE": case_name,
                "PYTHONDONTWRITEBYTECODE": "1",
                "LANG": "en_US.UTF-8",
                **peer_env,
            }
            run = subprocess.run(
                [str(binary), str(peer_wrapper)],
                cwd=str(case_dir),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            if run.returncode != 0:
                detail = (run.stderr or run.stdout).strip()
                fail(f"[{case_name}] harness exited {run.returncode}:\n{detail}")
            if not wait_peer_exited(case_dir):
                fail(f"[{case_name}] fake ACP peer process stayed alive after session stopped")
            if case_name == "form-unit":
                continue
            wire_file = case_dir / "wire.jsonl"
            if not wire_file.is_file():
                fail(f"[{case_name}] fake ACP peer recorded no wire.jsonl")
            wire = [json.loads(line) for line in wire_file.read_text(encoding="utf-8").splitlines() if line.strip()]
            verify_wire(case_name, wire)

    print(
        f"PASS: all {len(CASES)} ACP session fix checks passed "
        "(probe MCP suppression, boolean/select fast config option, Antigravity/ACP form elicitation, recycled item ID scoping, and DSH settings copy)."
    )


def main() -> int:
    check_sources()
    check_behaviour()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
