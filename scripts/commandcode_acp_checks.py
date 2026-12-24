#!/usr/bin/env python3
"""Offline Command Code `cmd acp` adapter checks against `scripts/fixtures/commandcode_acp_peer.py`.

Compiles production `ACPSession.swift`, `ACPSession+CommandCode.swift`, and `ACPCapabilities.swift`
with fail-closed in-memory shims (isolated temp HOME/TMPDIR/storage, empty MCP server list) and
drives the scripted fake `cmd acp` peer over stdio across:
- a. Every `CommandCodeACP.modeMap` entry (`plan`, `supervised`, `autoAcceptEdits`,
  `autoAcceptEditsWithoutShell`, `auto`, `fullAccess`, and `plan` interaction), verifying
  `session/set_mode` is sent before `session/prompt` even when `currentModeId` already matches.
- b. `missing-mode`: fails with the missing-mode message and sends no `session/prompt`.
- c. `ACPSession.probeModels(provider: .commandcode, ...)`: sends neither `session/set_mode` nor
  `session/prompt` while walking model efforts.
- d. `model` and `effort` go out via `session/set_config_option` with string values only, and
  switching to `m2` updates effort choices from the response (`["low", "high"]`).
- e. Turn usage emits exactly one `.tokenSpend` with reported totals; `no-usage` emits none.
- f. `usage-limit` emits `.usageLimit(resetsAt:)` for `2026-12-05T08:00:00Z` before failing;
  `rate-limit-text` maps via `CommandCodeACP.isRateLimitMessage` and `mapCapabilityPromptError`.
- g. `unauthenticated` maps to `CommandCodeACP.unauthenticatedMessage`; `old-version` (`1.73.9`)
  fails start with the minimum-version message before any `session/new`.
- h. Existing `resumeID` sends `session/resume` (neither `session/new` nor `session/load`).
- i. In `.auto` mode, a read-only shell command auto-answers `allow_once` with no `.approval`
  event, while a writing command surfaces an `.approval` request, including one whose flag is
  quoted (`find . -type f '-delete'`).
- Self-running negative controls mutate temporary copies of the Swift sources and verify detection.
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
from typing import Any, Dict, List, Optional, Tuple

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get("TIVANO_CHECK_ROOT") or Path(__file__).resolve().parents[1]).resolve()
ACP = ROOT / "Tivano/Services/Providers/ACPSession.swift"
ACP_CMD = ROOT / "Tivano/Services/Providers/ACPSession+CommandCode.swift"
ACP_CAP = ROOT / "Tivano/Services/Providers/ACPCapabilities.swift"
PEER_SCRIPT = ROOT / "scripts/fixtures/commandcode_acp_peer.py"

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
    "Tivano/Core/Support/ShellReadOnlyApproval.swift",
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
        ProcessInfo.processInfo.environment["CMD_ACP_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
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
    // Stubbed to an empty server list; never reads user MCP files or launches MCP processes.
    static func acpServers(allowsHTTP: Bool) async -> (servers: JSONValue, skipped: [String]) {
        (.array([]), [])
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
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["CMD_ACP_ROOT"] ?? NSTemporaryDirectory(), isDirectory: true)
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
    var tokenSpends: [TokenSpend] = []
    var usageLimits: [Date?] = []
    var approvals: [ApprovalRequest] = []
    var resolvedIDs: [String] = []
    var modelSnapshots: [(models: [ModelOption], current: String?)] = []
    var messageText = ""
    var eventTags: [String] = []
    var onApproval: ((ApprovalRequest) -> Void)?

    func receive(_ event: ProviderEvent) {
        switch event {
        case .messageDelta(_, let text):
            messageText += text
        case .notice(let notice):
            notices.append(notice.message)
        case .tokenSpend(let spend):
            eventTags.append("tokenSpend")
            tokenSpends.append(spend)
        case .usageLimit(let resetsAt):
            eventTags.append("usageLimit")
            usageLimits.append(resetsAt)
        case .approval(let request):
            eventTags.append("approval")
            approvals.append(request)
            onApproval?(request)
        case .requestResolved(let id):
            eventTags.append("requestResolved")
            resolvedIDs.append(id)
        case .models(let models, let current):
            modelSnapshots.append((models, current))
        case .turnCompleted(let status, let error):
            eventTags.append("turnCompleted")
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
        let checkName = environment["CMD_ACP_CHECK"] ?? ""
        let root = URL(fileURLWithPath: environment["CMD_ACP_ROOT"]!, isDirectory: true)
        let peer = URL(fileURLWithPath: CommandLine.arguments[1])
        var failed = false
        var activeSession: ACPSession?

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }

        func makeSession(
            runtimeMode: RuntimeMode = .supervised,
            interactionMode: InteractionMode = .build,
            deniesShell: Bool = false,
            resumeID: String? = nil,
            model: String? = nil,
            effort: String? = nil
        ) -> (ACPSession, Recorder) {
            var configuration = SessionConfiguration(
                provider: .commandcode,
                executable: peer,
                workingDirectory: root,
                environment: environment,
                runtimeMode: runtimeMode,
                interactionMode: interactionMode
            )
            configuration.deniesShell = deniesShell
            configuration.resumeID = resumeID
            configuration.model = model
            configuration.effort = effort
            let session = ACPSession(configuration: configuration)
            activeSession = session
            let recorder = Recorder()
            session.onEvent = { recorder.receive($0) }
            return (session, recorder)
        }

        func awaitTurnCount(_ recorder: Recorder, _ count: Int) async throws {
            let deadline = Date.now.addingTimeInterval(8)
            while recorder.turns.count < count, Date.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(
                recorder.turns.count == count,
                "Expected \(count) turn completions, got \(recorder.turns.count): \(recorder.errors.joined(separator: "; "))"
            )
        }

        func sendCompletedTurn(
            _ session: ACPSession,
            recorder: Recorder,
            expectedCount: Int = 1,
            model: String? = nil,
            effort: String? = nil,
            runtimeMode: RuntimeMode = .supervised,
            interactionMode: InteractionMode = .build
        ) async throws {
            try await session.send(TurnInput(
                text: "fixture",
                images: [],
                model: model,
                effort: effort,
                fastMode: false,
                runtimeMode: runtimeMode,
                interactionMode: interactionMode
            ))
            try await awaitTurnCount(recorder, expectedCount)
            try require(
                recorder.turns[expectedCount - 1] == .completed,
                "Expected turn \(expectedCount) .completed, got \(recorder.turns[expectedCount - 1]): \(recorder.errors.joined(separator: "; "))"
            )
        }

        do {
            switch checkName {
            case "mode-plan-entry":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .plan)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .supervised, interactionMode: .plan)

            case "mode-supervised":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .supervised, interactionMode: .build)

            case "mode-supervised-already-current":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .supervised, interactionMode: .build)

            case "mode-auto-accept-edits":
                let (session, recorder) = makeSession(runtimeMode: .autoAcceptEdits, interactionMode: .build, deniesShell: false)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .autoAcceptEdits, interactionMode: .build)

            case "mode-auto-accept-no-shell":
                let (session, recorder) = makeSession(runtimeMode: .autoAcceptEdits, interactionMode: .build, deniesShell: true)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .autoAcceptEdits, interactionMode: .build)

            case "mode-auto":
                let (session, recorder) = makeSession(runtimeMode: .auto, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .auto, interactionMode: .build)

            case "mode-full-access":
                let (session, recorder) = makeSession(runtimeMode: .fullAccess, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .fullAccess, interactionMode: .build)

            case "mode-plan-interaction":
                let (session, recorder) = makeSession(runtimeMode: .fullAccess, interactionMode: .plan)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .fullAccess, interactionMode: .plan)

            case "missing-mode-start":
                let (session, _) = makeSession(runtimeMode: .autoAcceptEdits, interactionMode: .build)
                do {
                    _ = try await session.start()
                    throw Failure(message: "Expected start() to fail when auto-accept is missing")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription == "Command Code did not advertise the requested permission mode. No prompt was sent.",
                        "Unexpected missing-mode start error: \(error.localizedDescription)"
                    )
                }

            case "missing-mode-turn":
                let (session, _) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                do {
                    try await session.send(TurnInput(
                        text: "must not send",
                        images: [],
                        model: nil,
                        effort: nil,
                        fastMode: false,
                        runtimeMode: .auto,
                        interactionMode: .build
                    ))
                    throw Failure(message: "Expected send() to fail when auto-accept is missing")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription == "Command Code did not advertise the requested permission mode. No prompt was sent.",
                        "Unexpected missing-mode turn error: \(error.localizedDescription)"
                    )
                }

            case "probe-models":
                let models = try await ACPSession.probeModels(
                    provider: .commandcode,
                    executable: peer,
                    environment: environment
                )
                try require(models.map(\.id) == ["m1", "m2"], "Expected models [m1, m2], got \(models.map(\.id))")
                try require(models[0].isDefault && !models[1].isDefault, "Expected m1 to remain default after effort walk")
                try require(models[0].efforts == ["low", "medium", "high"], "Expected m1 efforts [low, medium, high], got \(models[0].efforts)")
                try require(models[1].efforts == ["low", "high"], "Expected m2 efforts [low, high], got \(models[1].efforts)")
                try await Task.sleep(for: .milliseconds(100))

            case "config-model-effort":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                let initialM1 = recorder.modelSnapshots.last?.models.first { $0.id == "m1" }
                try require(initialM1?.efforts == ["low", "medium", "high"], "Initial m1 efforts mismatch: \(String(describing: initialM1?.efforts))")

                try await sendCompletedTurn(
                    session,
                    recorder: recorder,
                    expectedCount: 1,
                    model: "m2",
                    effort: "high",
                    runtimeMode: .supervised,
                    interactionMode: .build
                )
                let switched = recorder.modelSnapshots.last { $0.current == "m2" }
                let m2Row = switched?.models.first { $0.id == "m2" }
                try require(m2Row?.efforts == ["low", "high"], "After switching to m2, expected efforts [low, high], got \(String(describing: m2Row?.efforts))")

                do {
                    try await session.send(TurnInput(
                        text: "bad effort",
                        images: [],
                        model: "m2",
                        effort: "x",
                        fastMode: false,
                        runtimeMode: .supervised,
                        interactionMode: .build
                    ))
                    throw Failure(message: "Expected unknown effort 'x' to fail")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription.contains("Unknown effort: x"),
                        "Expected 'Unknown effort: x', got \(error.localizedDescription)"
                    )
                }

            case "usage-reported":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder)
                try require(recorder.tokenSpends.count == 1, "Expected exactly 1 tokenSpend event, got \(recorder.tokenSpends.count)")
                let spend = recorder.tokenSpends[0]
                try require(spend.provider == .commandcode, "Expected provider .commandcode, got \(spend.provider)")
                try require(spend.totalTokens == 1500, "Expected totalTokens 1500, got \(spend.totalTokens)")
                try require(spend.inputTokens == 1200, "Expected inputTokens 1200, got \(String(describing: spend.inputTokens))")
                try require(spend.outputTokens == 300, "Expected outputTokens 300, got \(String(describing: spend.outputTokens))")
                try require(spend.cachedInputTokens == 100, "Expected cachedInputTokens 100, got \(String(describing: spend.cachedInputTokens))")
                try require(spend.model == "m1", "Expected spend model m1, got \(String(describing: spend.model))")

            case "no-usage":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder)
                try require(recorder.tokenSpends.isEmpty, "Expected no tokenSpend events when prompt omits usage, got \(recorder.tokenSpends)")

            case "usage-limit":
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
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
                try await awaitTurnCount(recorder, 1)
                let expectedReset = try Date.ISO8601FormatStyle().parse("2026-12-05T08:00:00Z")
                try require(recorder.turns == [.failed], "Expected failed turn on usage-limit, got \(recorder.turns)")
                try require(recorder.errors == ["Usage limit reached"], "Expected 'Usage limit reached', got \(recorder.errors)")
                try require(recorder.usageLimits.count == 1, "Expected 1 usageLimit event, got \(recorder.usageLimits.count)")
                try require(recorder.usageLimits[0] == expectedReset, "Expected resetsAt 2026-12-05T08:00:00Z, got \(String(describing: recorder.usageLimits[0]))")
                let limitIdx = recorder.eventTags.firstIndex(of: "usageLimit") ?? Int.max
                let doneIdx = recorder.eventTags.firstIndex(of: "turnCompleted") ?? -1
                try require(limitIdx < doneIdx, "Expected .usageLimit before .turnCompleted, got \(recorder.eventTags)")
                try require(recorder.tokenSpends.isEmpty, "Failed usage-limit turn must emit no tokenSpend")

            case "rate-limit-text":
                let expectedMessage = environment["CMD_ACP_RATE_LIMIT_MESSAGE"] ?? "Rate limit exceeded for the current window."
                try require(CommandCodeACP.isRateLimitMessage(expectedMessage), "CommandCodeACP.isRateLimitMessage must recognise \(expectedMessage)")
                try require(!CommandCodeACP.isRateLimitMessage("Ordinary syntax error"), "CommandCodeACP.isRateLimitMessage must not match unrelated text")

                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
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
                try await awaitTurnCount(recorder, 1)
                try require(recorder.turns == [.failed], "Expected failed turn on rate-limit-text, got \(recorder.turns)")
                try require(recorder.errors == [expectedMessage], "Expected \(expectedMessage), got \(recorder.errors)")
                try require(recorder.usageLimits.count == 1 && recorder.usageLimits[0] == nil, "Expected 1 usageLimit(resetsAt: nil), got \(recorder.usageLimits)")
                let limitIdx = recorder.eventTags.firstIndex(of: "usageLimit") ?? Int.max
                let doneIdx = recorder.eventTags.firstIndex(of: "turnCompleted") ?? -1
                try require(limitIdx < doneIdx, "Expected .usageLimit before .turnCompleted, got \(recorder.eventTags)")

                // Also verify generic-message fallback contract on mapCapabilityPromptError.
                let fallback = session.mapCapabilityPromptError(
                    RPCError(code: -32000, message: "Internal error", data: ["kind": "usage_limit"])
                )
                try require(
                    fallback == CommandCodeACP.rateLimitedFallbackMessage,
                    "Generic usage_limit RPC message must map to rateLimitedFallbackMessage, got \(String(describing: fallback))"
                )

            case "unauthenticated":
                let (session, _) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                do {
                    _ = try await session.start()
                    throw Failure(message: "Expected start() to fail when unauthenticated")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription == CommandCodeACP.unauthenticatedMessage,
                        "Expected CommandCodeACP.unauthenticatedMessage, got \(error.localizedDescription)"
                    )
                }

            case "old-version":
                let (session, _) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                do {
                    _ = try await session.start()
                    throw Failure(message: "Expected start() to fail on version 1.73.9")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription == CommandCodeACP.minimumVersion.message
                            && error.localizedDescription.contains("needs cmd 1.74.0 or later"),
                        "Expected minimumVersion message, got \(error.localizedDescription)"
                    )
                }
                try require(
                    ACPSession.isUnsupportedACPSubcommand("error: unknown command 'acp'"),
                    "isUnsupportedACPSubcommand must recognise unknown acp subcommand"
                )
                let mappedSubcommand = session.mapCapabilityStartError(
                    RPCError(code: -32000, message: "The agent process exited.", isLocalClose: true),
                    tail: "error: unknown command 'acp'"
                )
                try require(
                    mappedSubcommand?.localizedDescription == CommandCodeACP.minimumVersion.message,
                    "Unsupported acp subcommand must map to minimumVersion message"
                )

            case "resume-session":
                let (session, recorder) = makeSession(
                    runtimeMode: .supervised,
                    interactionMode: .build,
                    resumeID: "persisted-cmd-session-99"
                )
                let startedID = try await session.start()
                try require(startedID == "persisted-cmd-session-99", "Expected resumed ID persisted-cmd-session-99, got \(startedID)")
                try await sendCompletedTurn(session, recorder: recorder)

            case "permission-readonly":
                let (session, recorder) = makeSession(runtimeMode: .auto, interactionMode: .build)
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .auto, interactionMode: .build)
                try require(recorder.approvals.isEmpty, "Read-only shell in .auto mode must not emit approval: \(recorder.approvals)")

            case "permission-write", "permission-git-branch-delete", "permission-quoted-find-delete":
                let expectedTitle = ProcessInfo.processInfo.environment["CMD_ACP_COMMAND"] ?? "rm -rf build"
                let (session, recorder) = makeSession(runtimeMode: .auto, interactionMode: .build)
                recorder.onApproval = { request in
                    Task { @MainActor in
                        session.resolveApproval(request.id, optionID: "reject_once")
                    }
                }
                _ = try await session.start()
                try await sendCompletedTurn(session, recorder: recorder, runtimeMode: .auto, interactionMode: .build)
                try require(recorder.approvals.count == 1, "Writing shell in .auto mode must surface 1 approval, got \(recorder.approvals.count)")
                try require(recorder.approvals[0].kind == .command, "Expected .command approval kind, got \(recorder.approvals[0].kind)")
                try require(recorder.approvals[0].title == expectedTitle, "Expected command title '\(expectedTitle)', got \(recorder.approvals[0].title)")
                try require(recorder.resolvedIDs == [recorder.approvals[0].id], "Expected approval to resolve once, got \(recorder.resolvedIDs)")

            case "final-report-rejected":
                // A Hydra head's last report must stay tool-free; cmd acp cannot promise that,
                // so the turn is refused before anything reaches the agent.
                let (session, recorder) = makeSession(runtimeMode: .supervised, interactionMode: .build)
                _ = try await session.start()
                var report = TurnInput(
                    text: "fixture",
                    images: [],
                    model: nil,
                    effort: nil,
                    fastMode: false,
                    runtimeMode: .supervised,
                    interactionMode: .build
                )
                report.isFinalReport = true
                do {
                    try await session.send(report)
                    throw Failure(message: "Expected a Command Code final-report turn to be refused")
                } catch let err as Failure {
                    throw err
                } catch {
                    try require(
                        error.localizedDescription == "Tool-free reporting is not enabled for Command Code CLI in Tivano.",
                        "Unexpected final-report refusal: \(error.localizedDescription)"
                    )
                }
                try require(recorder.turns.isEmpty, "A refused final report must not start a turn, got \(recorder.turns)")

            default:
                throw Failure(message: "Unknown check case \(checkName)")
            }
        } catch {
            failed = true
            FileHandle.standardError.write(Data("FAIL [\(checkName)]: \(error)\n".utf8))
        }

        if let activeSession {
            await activeSession.stopAndWait(timeout: 5)
        }
        if !failed {
            print("PASS \(checkName)")
        }
        exit(failed ? 1 : 0)
    }
}
'''

MODE_CASES: Dict[str, str] = {
    "mode-plan-entry": "plan",
    "mode-supervised": "default",
    "mode-supervised-already-current": "default",
    "mode-auto-accept-edits": "auto-accept",
    "mode-auto-accept-no-shell": "default",
    "mode-auto": "auto-accept",
    "mode-full-access": "bypass",
    "mode-plan-interaction": "plan",
}

CASES: Tuple[Tuple[str, Dict[str, str]], ...] = (
    ("mode-plan-entry", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-supervised", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-supervised-already-current", {"CMD_ACP_INITIAL_MODE": "default"}),
    ("mode-auto-accept-edits", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-auto-accept-no-shell", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-auto", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-full-access", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("mode-plan-interaction", {"CMD_ACP_INITIAL_MODE": "plan"}),
    ("missing-mode-start", {"CMD_ACP_CASE": "missing-mode"}),
    ("missing-mode-turn", {"CMD_ACP_CASE": "missing-mode"}),
    ("probe-models", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("config-model-effort", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("usage-reported", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    ("no-usage", {"CMD_ACP_CASE": "no-usage"}),
    ("usage-limit", {"CMD_ACP_CASE": "usage-limit"}),
    (
        "rate-limit-text",
        {
            "CMD_ACP_CASE": "rate-limit-text",
            "CMD_ACP_RATE_LIMIT_MESSAGE": "Rate limit exceeded for the current window.",
        },
    ),
    ("unauthenticated", {"CMD_ACP_CASE": "unauthenticated"}),
    ("old-version", {"CMD_ACP_CASE": "old-version"}),
    ("resume-session", {"CMD_ACP_INITIAL_MODE": "bypass"}),
    (
        "permission-readonly",
        {
            "CMD_ACP_CASE": "permission",
            "CMD_ACP_COMMAND": "git status",
        },
    ),
    (
        "permission-write",
        {
            "CMD_ACP_CASE": "permission",
            "CMD_ACP_COMMAND": "rm -rf build",
        },
    ),
    (
        "permission-git-branch-delete",
        {
            "CMD_ACP_CASE": "permission",
            "CMD_ACP_COMMAND": "git branch -D feature",
        },
    ),
    (
        "permission-quoted-find-delete",
        {
            "CMD_ACP_CASE": "permission",
            "CMD_ACP_COMMAND": "find . -type f '-delete'",
        },
    ),
    ("final-report-rejected", {"CMD_ACP_INITIAL_MODE": "bypass"}),
)

CASE_ENV_BY_NAME: Dict[str, Dict[str, str]] = {name: env for name, env in CASES}

# Self-running negative controls: (label, relative_file, target_line, mutated_line, broken_case)
SELF_NEGATIVE_CONTROLS: Tuple[Tuple[str, str, str, str, str], ...] = (
    (
        "fullAccess-mode-mapping",
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        '        fullAccess: "bypass",',
        '        fullAccess: "default",',
        "mode-full-access",
    ),
    (
        "unconditional-first-set-mode",
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "        if !appliedSessionMode || wanted != currentMode {",
        "        if wanted != currentMode {",
        "mode-full-access",
    ),
    (
        "minimum-version-floor",
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "        minor: 74,",
        "        minor: 73,",
        "old-version",
    ),
    (
        "git-branch-listing-only",
        "Tivano/Core/Support/ShellReadOnlyApproval.swift",
        "            return options.allSatisfy { listing.contains($0) }",
        "            return true",
        "permission-git-branch-delete",
    ),
    (
        "shell-quote-removal",
        "Tivano/Core/Support/ShellReadOnlyApproval.swift",
        "                for quoted in scalars[index..<close] { append(quoted) }",
        "                for quoted in scalars[(index - 1)...close] { append(quoted) }",
        "permission-quoted-find-delete",
    ),
    (
        "final-report-refused",
        "Tivano/Services/Providers/ACPSession.swift",
        "        if configuration.provider.acpCapabilities.rejectsFinalReport, input.isFinalReport {",
        "        if configuration.provider == .minimaxCode, input.isFinalReport {",
        "final-report-rejected",
    ),
    (
        "auto-approves-readonly-shell-flag",
        "Tivano/Services/Providers/ACPCapabilities.swift",
        "                autoApprovesReadOnlyShell: true,",
        "                autoApprovesReadOnlyShell: false,",
        "permission-readonly",
    ),
)

DOCUMENTED_NEGATIVE_CONTROLS: Tuple[Tuple[str, str, str], ...] = (
    (
        "Tivano/Core/Support/ShellReadOnlyApproval.swift",
        "`for quoted in scalars[index..<close]` -> `scalars[(index - 1)...close]` (quotes stay in the word)",
        "permission-quoted-find-delete",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        '`fullAccess: "bypass",` -> `fullAccess: "default",`',
        "mode-full-access",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "`if !appliedSessionMode || wanted != currentMode {` -> `if wanted != currentMode {`",
        "mode-full-access / mode-supervised-already-current",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "`guard availableModeIDs.contains(wanted), modeConfigID != nil || hasModeAPI else {` -> `if false {`",
        "missing-mode-start / missing-mode-turn",
    ),
    (
        "Tivano/Services/Providers/ACPSession.swift",
        "`_ = try await session.start(applyingSelection: false)` -> `_ = try await session.start(applyingSelection: true)`",
        "probe-models",
    ),
    (
        "Tivano/Services/Providers/ACPSession.swift",
        "`if let options = result[\"configOptions\"]?.array { applyConfigOptions(options) }` -> `{}` in `setConfigOption`",
        "config-model-effort / probe-models",
    ),
    (
        "Tivano/Services/Providers/ACPCapabilities.swift",
        "`reportsTurnUsage: true,` -> `reportsTurnUsage: false,`",
        "usage-reported",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "`let resetsAt = parseUsageLimitResetDate(data)` -> `let resetsAt: Date? = nil`",
        "usage-limit",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        '`lowered.contains("rate limit")` -> `lowered.contains("never-matches-rate-limit")`',
        "rate-limit-text",
    ),
    (
        "Tivano/Services/Providers/ACPCapabilities.swift",
        "`unauthenticatedMessage: CommandCodeACP.unauthenticatedMessage` -> `unauthenticatedMessage: nil`",
        "unauthenticated",
    ),
    (
        "Tivano/Services/Providers/ACPSession+CommandCode.swift",
        "`minor: 74,` -> `minor: 73,`",
        "old-version",
    ),
    (
        "Tivano/Services/Providers/ACPCapabilities.swift",
        "`prefersSessionResume: true,` -> `prefersSessionResume: false,`",
        "resume-session",
    ),
    (
        "Tivano/Services/Providers/ACPCapabilities.swift",
        "`autoApprovesReadOnlyShell: true,` -> `autoApprovesReadOnlyShell: false,`",
        "permission-readonly",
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
    acp_cmd = read_text(ACP_CMD)
    acp_cap = read_text(ACP_CAP)
    if not PEER_SCRIPT.is_file():
        fail(f"{PEER_SCRIPT.relative_to(ROOT)} is missing")
    for rel in SWIFT_SOURCES:
        _ = read_text(ROOT / rel)
    for token in (
        "validateMinimumAgentVersion(initialized)",
        "applyMappedSessionMode(interaction: interaction, generation: generation)",
        "emitTurnTokenSpend(usage)",
        "mapCapabilityPromptError(error)",
        '"shell_command"',
        '"monitor_command"',
        '"read_directory"',
    ):
        if token not in acp:
            fail(f"ACPSession.swift is missing expected hook/token {token!r}")
    for token in (
        "enum CommandCodeACP",
        "func applyMappedSessionMode(",
        "func validateMinimumAgentVersion(",
        "func mapCapabilityStartError(",
        "func emitTurnTokenSpend(",
        "func mapCapabilityPromptError(",
        "static func parseUsageLimitResetDate(",
        "static func isUnsupportedACPSubcommand(",
    ):
        if token not in acp_cmd:
            fail(f"ACPSession+CommandCode.swift is missing expected declaration {token!r}")
    for token in (
        "case .commandcode:",
        "sessionModeMap: CommandCodeACP.modeMap",
        "autoApprovesReadOnlyShell: true",
        "reportsTurnUsage: true",
        "emitsUsageLimitErrors: true",
        "minimumVersion: CommandCodeACP.minimumVersion",
        "unauthenticatedMessage: CommandCodeACP.unauthenticatedMessage",
    ):
        if token not in acp_cap:
            fail(f"ACPCapabilities.swift is missing expected capability {token!r}")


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
        return False
    try:
        pid = int(pid_file.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return False
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return (case_dir / "peer.exited").is_file()
        except PermissionError:
            return False
        time.sleep(0.05)
    return False


def verify_wire(case_name: str, case_dir: Path, wire: List[Dict[str, Any]]) -> Optional[str]:
    argv_file = case_dir / "argv.json"
    if not argv_file.is_file():
        return f"[{case_name}] peer recorded no argv.json"
    argv = json.loads(argv_file.read_text(encoding="utf-8"))
    if argv != ["acp"]:
        return f"[{case_name}] expected `cmd` launched with ['acp'], got {argv!r}"

    methods = [m.get("method") for m in wire]
    inits = [m for m in wire if m.get("method") == "initialize"]
    auths = [m for m in wire if m.get("method") == "authenticate"]
    news = [m for m in wire if m.get("method") == "session/new"]
    loads = [m for m in wire if m.get("method") == "session/load"]
    resumes = [m for m in wire if m.get("method") == "session/resume"]
    set_modes = [m for m in wire if m.get("method") == "session/set_mode"]
    set_models = [m for m in wire if m.get("method") == "session/set_model"]
    set_opts = [m for m in wire if m.get("method") == "session/set_config_option"]
    prompts = [m for m in wire if m.get("method") == "session/prompt"]

    if len(inits) != 1:
        return f"[{case_name}] expected 1 initialize, got {len(inits)}"

    if case_name in MODE_CASES:
        expected_mode = MODE_CASES[case_name]
        if len(news) != 1:
            return f"[{case_name}] expected 1 session/new, got {len(news)}"
        if len(set_modes) < 1:
            return f"[{case_name}] expected session/set_mode ({expected_mode!r}), got none"
        actual_mode = set_modes[0].get("params", {}).get("modeId")
        if actual_mode != expected_mode:
            return f"[{case_name}] expected first session/set_mode {expected_mode!r}, got {actual_mode!r}"
        if len(prompts) != 1:
            return f"[{case_name}] expected 1 session/prompt, got {len(prompts)}"
        first_mode_idx = methods.index("session/set_mode")
        first_prompt_idx = methods.index("session/prompt")
        if first_mode_idx >= first_prompt_idx:
            return f"[{case_name}] session/set_mode (idx {first_mode_idx}) must precede session/prompt (idx {first_prompt_idx})"
        return None

    if case_name in ("missing-mode-start", "missing-mode-turn"):
        if len(prompts) != 0:
            return f"[{case_name}] expected 0 session/prompt calls when mode is missing, got {len(prompts)}"
        return None

    if case_name == "probe-models":
        if len(news) != 1:
            return f"[{case_name}] expected 1 session/new, got {len(news)}"
        if news[0].get("params", {}).get("mcpServers") != []:
            return f"[{case_name}] probe session/new must send empty mcpServers [], got {news[0]!r}"
        if len(set_modes) != 0:
            return f"[{case_name}] probeModels must send no session/set_mode, got {set_modes!r}"
        if len(prompts) != 0:
            return f"[{case_name}] probeModels must send no session/prompt, got {prompts!r}"
        opt_pairs = [(m.get("params", {}).get("configId"), m.get("params", {}).get("value")) for m in set_opts]
        if opt_pairs != [("model", "m2"), ("model", "m1")]:
            return f"[{case_name}] expected probe effort walk [('model', 'm2'), ('model', 'm1')], got {opt_pairs!r}"
        return None

    if case_name == "config-model-effort":
        if len(set_models) != 0:
            return f"[{case_name}] expected 0 session/set_model calls when model configOption exists, got {set_models!r}"
        for idx, call in enumerate(set_opts):
            params = call.get("params", {})
            val = params.get("value")
            if "type" in params or type(val) is not str:
                return f"[{case_name}] set_config_option[{idx}] must pass string value without type, got {params!r}"
        opt_pairs = [(m.get("params", {}).get("configId"), m.get("params", {}).get("value")) for m in set_opts]
        if opt_pairs != [("model", "m2"), ("effort", "high"), ("effort", "x")]:
            return f"[{case_name}] expected set_config_option sequence [('model', 'm2'), ('effort', 'high'), ('effort', 'x')], got {opt_pairs!r}"
        if len(prompts) != 1:
            return f"[{case_name}] expected 1 prompt (unknown effort 'x' must fail before prompt), got {len(prompts)}"
        return None

    if case_name in ("usage-reported", "no-usage", "usage-limit", "rate-limit-text"):
        if len(prompts) != 1:
            return f"[{case_name}] expected 1 session/prompt, got {len(prompts)}"
        return None

    if case_name == "unauthenticated":
        if len(news) != 1 or len(auths) != 0 or len(prompts) != 0:
            return f"[{case_name}] expected news=1 auths=0 prompts=0, got news={len(news)} auths={len(auths)} prompts={len(prompts)}"
        return None

    if case_name == "old-version":
        if len(news) != 0 or len(resumes) != 0 or len(loads) != 0 or len(prompts) != 0:
            return (
                f"[{case_name}] old-version must fail before opening any session, "
                f"got news={len(news)} resumes={len(resumes)} loads={len(loads)} prompts={len(prompts)}"
            )
        return None

    if case_name == "resume-session":
        if len(resumes) != 1 or len(news) != 0 or len(loads) != 0:
            return f"[{case_name}] expected resumes=1 news=0 loads=0, got resumes={len(resumes)} news={len(news)} loads={len(loads)}"
        if resumes[0].get("params", {}).get("sessionId") != "persisted-cmd-session-99":
            return f"[{case_name}] unexpected resume sessionId: {resumes[0]!r}"
        if len(prompts) != 1:
            return f"[{case_name}] expected 1 prompt on resumed session, got {len(prompts)}"
        return None

    if case_name == "final-report-rejected":
        if len(prompts) != 0:
            return f"[{case_name}] a refused final report must send no session/prompt, got {prompts!r}"
        return None

    if case_name in ("permission-readonly", "permission-write", "permission-git-branch-delete", "permission-quoted-find-delete"):
        if len(set_modes) < 1 or set_modes[0].get("params", {}).get("modeId") != "auto-accept":
            return f"[{case_name}] expected .auto mode to set 'auto-accept', got {set_modes!r}"
        perm_file = case_dir / "permission.json"
        if not perm_file.is_file():
            return f"[{case_name}] peer recorded no permission.json"
        perm = json.loads(perm_file.read_text(encoding="utf-8"))
        expected_opt = "allow_once" if case_name == "permission-readonly" else "reject_once"
        if perm.get("outcome") != "selected" or perm.get("optionId") != expected_opt or perm.get("cancelled") is not False:
            return f"[{case_name}] expected permission selected={expected_opt!r}, got {perm!r}"
        return None

    return f"Unhandled case {case_name!r}"


def compile_harness(
    compiler: str,
    sdk: str,
    arch: str,
    cache_dir: Path,
    temp_dir: Path,
    sources: List[str],
    binary: Path,
) -> Tuple[bool, str]:
    compile_home = temp_dir / "compile-home"
    compile_tmp = temp_dir / "compile-tmp"
    compile_home.mkdir(parents=True, exist_ok=True)
    compile_tmp.mkdir(parents=True, exist_ok=True)
    compile_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(compile_home),
        "TMPDIR": str(compile_tmp) + "/",
        "CLANG_MODULE_CACHE_PATH": str(cache_dir),
        "LANG": "en_US.UTF-8",
    }
    if "DEVELOPER_DIR" in os.environ:
        compile_env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

    build = subprocess.run(
        [
            compiler,
            "-swift-version",
            "5",
            "-parse-as-library",
            "-target",
            f"{arch}-apple-macos15.0",
            "-sdk",
            sdk,
            "-module-name",
            "CommandCodeACPChecks",
            "-module-cache-path",
            str(cache_dir),
            "-j",
            "4",
            "-o",
            str(binary),
            *sources,
        ],
        env=compile_env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if build.returncode != 0:
        return False, (build.stderr or build.stdout).strip()[-4000:]
    return True, ""


def run_single_case(
    binary: Path,
    peer_wrapper: Path,
    case_dir: Path,
    case_name: str,
    peer_env: Dict[str, str],
) -> Tuple[bool, str]:
    home_dir = case_dir / "home"
    tmp_dir = case_dir / "tmp"
    home_dir.mkdir(parents=True, exist_ok=True)
    tmp_dir.mkdir(parents=True, exist_ok=True)
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(tmp_dir) + "/",
        "CMD_ACP_ROOT": str(case_dir),
        "CMD_ACP_CHECK": case_name,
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
        return False, f"[{case_name}] harness exited {run.returncode}:\n{detail}"
    if not wait_peer_exited(case_dir):
        return False, f"[{case_name}] fake cmd acp peer process did not exit cleanly"
    wire_file = case_dir / "wire.jsonl"
    if not wire_file.is_file():
        return False, f"[{case_name}] fake cmd acp peer recorded no wire.jsonl"
    wire = [json.loads(line) for line in wire_file.read_text(encoding="utf-8").splitlines() if line.strip()]
    wire_err = verify_wire(case_name, case_dir, wire)
    if wire_err is not None:
        return False, wire_err
    return True, ""


def check_behaviour() -> None:
    if sys.platform != "darwin":
        fail("macOS with Xcode Swift compiler required")
    compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip()
    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    arch = platform.machine() or "arm64"

    with tempfile.TemporaryDirectory(prefix="tivano-commandcode-acp-") as temp:
        temp_dir = Path(temp).resolve()
        kit_dir = temp_dir / "kit"
        cache_env = (os.environ.get("TIVANO_SWIFT_MODULE_CACHE") or "").strip()
        cache_dir = Path(cache_env) if cache_env else temp_dir / "cache"
        kit_dir.mkdir(parents=True, exist_ok=True)
        cache_dir.mkdir(parents=True, exist_ok=True)

        extracted = kit_dir / "Extracted.swift"
        shims = kit_dir / "Shims.swift"
        harness = kit_dir / "Harness.swift"
        binary = kit_dir / "commandcode-acp-checks"
        build_extracted(extracted)
        shims.write_text(SHIMS_SWIFT, encoding="utf-8")
        harness.write_text(HARNESS_SWIFT, encoding="utf-8")

        peer_wrapper = kit_dir / "cmd"
        peer_wrapper.write_text(
            "#!/bin/sh\nexec "
            + shlex.quote(str(Path(sys.executable).resolve()))
            + " -B "
            + shlex.quote(str(PEER_SCRIPT))
            + ' "$@"\n',
            encoding="utf-8",
        )
        peer_wrapper.chmod(0o700)

        support_sources = [str(extracted), str(shims), str(harness)]
        base_sources = [str(ROOT / rel) for rel in SWIFT_SOURCES] + support_sources
        ok, err = compile_harness(compiler, sdk, arch, cache_dir, temp_dir, base_sources, binary)
        if not ok:
            fail(f"CommandCode ACP harness failed to compile:\n{err}")

        for case_name, peer_env in CASES:
            case_dir = temp_dir / case_name
            passed, detail = run_single_case(binary, peer_wrapper, case_dir, case_name, peer_env)
            if not passed:
                fail(detail)

        if os.environ.get("CMD_ACP_SKIP_NEGATIVES") != "1":
            for neg_label, rel_path, old_line, new_line, broken_case in SELF_NEGATIVE_CONTROLS:
                orig_text = read_text(ROOT / rel_path)
                occurrences = orig_text.count(old_line)
                if occurrences != 1:
                    fail(f"negative control {neg_label}: expected 1 occurrence of {old_line!r} in {rel_path}, found {occurrences}")
                mutated_text = orig_text.replace(old_line, new_line, 1)
                neg_dir = temp_dir / f"neg-{neg_label}"
                neg_dir.mkdir(parents=True, exist_ok=True)
                mutated_file = neg_dir / Path(rel_path).name
                mutated_file.write_text(mutated_text, encoding="utf-8")
                neg_sources = [
                    str(mutated_file) if rel == rel_path else str(ROOT / rel)
                    for rel in SWIFT_SOURCES
                ] + support_sources
                neg_binary = neg_dir / "commandcode-acp-checks-neg"
                ok, err = compile_harness(compiler, sdk, arch, cache_dir, neg_dir, neg_sources, neg_binary)
                if not ok:
                    fail(f"negative control {neg_label} failed to compile (expected valid Swift mutation):\n{err}")
                passed, _ = run_single_case(
                    neg_binary,
                    peer_wrapper,
                    neg_dir / broken_case,
                    broken_case,
                    CASE_ENV_BY_NAME[broken_case],
                )
                if passed:
                    fail(f"negative control {neg_label} ({rel_path}: {old_line!r} -> {new_line!r}) unexpectedly passed {broken_case}")

    print("NEGATIVE-CONTROL:")
    for rel_path, edit_desc, broken_case in DOCUMENTED_NEGATIVE_CONTROLS:
        print(f"  - {rel_path}: {edit_desc} => breaks {broken_case}")
    print(
        f"PASS: all {len(CASES)} Command Code ACP checks and {len(SELF_NEGATIVE_CONTROLS)} "
        "self-running negative controls passed."
    )


def main() -> int:
    check_sources()
    check_behaviour()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
