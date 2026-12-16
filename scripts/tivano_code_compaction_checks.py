#!/usr/bin/env python3
"""Offline checks for Tivano Code system prompt stability, message transformation,
JSONL transcript persistence, wire-only soft masking, and hard compaction cut boundaries.

Compiles real production Tivano Code and Core Swift sources directly with
`xcrun swiftc -swift-version 6 -parse-as-library` inside a temporary directory;
no App launch, network, Keychain, or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION_SOURCES = (
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/AntiSlopPolicy.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Services/Providers/TivanoCode/AgentMessage.swift",
    "Tivano/Services/Providers/TivanoCode/ThreadTranscriptStore.swift",
    "Tivano/Services/Providers/TivanoCode/MessageTransformer.swift",
    "Tivano/Services/Providers/TivanoCode/ContextCompactor.swift",
)

SHIMS_SWIFT = r'''import Foundation

enum AppText {
    nonisolated static func localized(_ key: String) -> String { key }
}

extension String {
    nonisolated var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum StoragePaths {
    nonisolated static let root: URL = {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tivano-code-compaction-isolated-storage", isDirectory: true)
    }()
}

struct TranscriptMessage: Sendable {
    enum Role: Sendable {
        case user
        case assistant
    }

    var role: Role
    var text: String
}

struct HydraLaunch: Sendable {}

enum DecisionAssist {
    struct ToolMaskCandidate: Equatable, Sendable {
        let index: Int
        let callID: String
        let toolName: String
        let argumentsPreview: String
        let outputPreview: String
        let isError: Bool
    }
}

enum HydraPrompts {
    nonisolated static func fallbackPolicy(_ launch: HydraLaunch) -> String {
        "[Hydra policy]"
    }
}

struct SessionConfiguration: Sendable {
    var workingDirectory: URL
    var deniesShell: Bool = false
    var additionalDirectories: [String] = []
    var readOnlyFiles: [String] = []
    var appendSystemPrompt: String? = nil
    var hydra: HydraLaunch? = nil
}

struct WireToolDefinition: Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
}

struct WireRequest: Sendable {
    var baseURL: String
    var apiKey: String
    var model: ModelSpec
    var systemPrompt: String
    var messages: [AgentMessage]
    var tools: [WireToolDefinition]
    var effort: String?
    var compat: WireCompat
    var sessionID: String? = nil
}

enum WireStreamEvent: Sendable {
    case textDelta(String)
    case completed(stopReason: String?)
}

protocol WireTransport: Sendable {
    func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error>
}

final class FakeWireControl: @unchecked Sendable {
    enum Mode: Sendable {
        case summary(String)
        case fail(String)
    }

    static let shared = FakeWireControl()
    private let lock = NSLock()
    private var _mode: Mode = .summary("Compact summary of earlier conversation.")
    private var _requestCount: Int = 0

    func setMode(_ mode: Mode) {
        lock.lock()
        _mode = mode
        lock.unlock()
    }

    func resetCount() {
        lock.lock()
        _requestCount = 0
        lock.unlock()
    }

    func requestCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    func nextMode() -> Mode {
        lock.lock()
        defer { lock.unlock() }
        _requestCount += 1
        return _mode
    }
}

struct FakeWireTransportError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

struct FakeWireTransport: WireTransport {
    func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error> {
        let mode = FakeWireControl.shared.nextMode()
        return AsyncThrowingStream { continuation in
            switch mode {
            case .summary(let text):
                continuation.yield(.textDelta(text))
                continuation.yield(.completed(stopReason: "stop"))
                continuation.finish()
            case .fail(let message):
                continuation.finish(throwing: FakeWireTransportError(message: message))
            }
        }
    }
}

enum WireTransports {
    nonisolated static func transport(for wireProtocol: WireProtocol) throws -> any WireTransport {
        FakeWireTransport()
    }
}
'''

CHECKS_MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, timeZone: TimeZone = .current) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let components = DateComponents(
        timeZone: timeZone,
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: minute,
        second: second
    )
    guard let date = calendar.date(from: components) else {
        throw CheckFailure("failed to build Date for \(year)-\(month)-\(day) \(hour):\(minute):\(second)")
    }
    return date
}

func makeEndpoint(
    id: String = "deepseek",
    name: String = "DeepSeek",
    wireProtocol: WireProtocol = .openAIChat,
    compat: WireCompat = WireCompat()
) -> BYOKEndpoint {
    BYOKEndpoint(
        id: id,
        name: name,
        baseURL: "https://example.invalid/v1",
        wireProtocol: wireProtocol,
        auth: .none,
        compat: compat
    )
}

func makeModel(
    id: String = "deepseek-v4-pro",
    name: String = "DeepSeek V4 Pro",
    contextWindow: Int = 128_000,
    supportsVision: Bool = false
) -> ModelSpec {
    ModelSpec(
        id: id,
        name: name,
        contextWindow: contextWindow,
        maxOutputTokens: 8_192,
        supportsVision: supportsVision
    )
}

func testSystemPromptBuilder() throws {
    let morningLocal = try makeDate(year: 2026, month: 6, day: 15, hour: 8, minute: 15, second: 30)
    let eveningLocal = try makeDate(year: 2026, month: 6, day: 15, hour: 22, minute: 47, second: 59)
    let nextDayLocal = try makeDate(year: 2026, month: 6, day: 16, hour: 0, minute: 5, second: 0)

    try require(
        SystemPromptBuilder.dayString(from: morningLocal) == "2026-06-15",
        "morning local dayString must be YYYY-MM-DD"
    )
    try require(
        SystemPromptBuilder.dayString(from: eveningLocal) == "2026-06-15",
        "evening local dayString must equal morning dayString"
    )
    let utc = TimeZone(secondsFromGMT: 0)!
    let utcEarly = try makeDate(year: 2026, month: 6, day: 15, hour: 0, minute: 1, second: 2, timeZone: utc)
    let utcLate = try makeDate(year: 2026, month: 6, day: 15, hour: 23, minute: 59, second: 58, timeZone: utc)
    try require(
        SystemPromptBuilder.dayString(from: utcEarly, timeZone: utc) == "2026-06-15"
            && SystemPromptBuilder.dayString(from: utcLate, timeZone: utc) == "2026-06-15",
        "UTC dayString must ignore wall-clock time-of-day"
    )

    // Deterministic MCP server ID sorting
    let mcpOrderA = SystemPromptBuilder.mcpSummaryLine(serverIDs: ["zeta", " alpha ", "", "beta", "gamma"], progressive: false)
    let mcpOrderB = SystemPromptBuilder.mcpSummaryLine(serverIDs: ["gamma", "zeta", "beta", "alpha"], progressive: false)
    try require(
        mcpOrderA == "- Configured MCP servers: alpha, beta, gamma, zeta.",
        "mcpSummaryLine must trim, drop blanks, and sort server IDs deterministically"
    )
    try require(mcpOrderA == mcpOrderB, "mcpSummaryLine must be invariant under server ID permutation")

    let mcpProgressiveA = SystemPromptBuilder.mcpSummaryLine(serverIDs: ["zebra", "apple"], progressive: true)
    let mcpProgressiveB = SystemPromptBuilder.mcpSummaryLine(serverIDs: ["apple", "zebra"], progressive: true)
    try require(
        mcpProgressiveA == "- Configured MCP servers: apple, zebra. Use `mcp_search` to discover their tools and schemas, then `mcp_call` to invoke them."
            && mcpProgressiveA == mcpProgressiveB,
        "progressive mcpSummaryLine must sort server IDs deterministically"
    )
    try require(
        SystemPromptBuilder.mcpSummaryLine(serverIDs: ["", "   \n "], progressive: false) == nil,
        "blank MCP server list must yield nil summary line"
    )

    let config = SessionConfiguration(
        workingDirectory: URL(fileURLWithPath: "/tmp/tivano-project"),
        deniesShell: false,
        additionalDirectories: ["/tmp/extra"],
        appendSystemPrompt: "Custom extra instructions."
    )
    let endpoint = makeEndpoint()
    let model = makeModel()

    let promptMorning = SystemPromptBuilder.build(
        configuration: config,
        endpoint: endpoint,
        model: model,
        runtimeMode: .supervised,
        interactionMode: .build,
        mcpSummaryLine: mcpOrderA,
        guidanceBlock: "Project AGENTS guidance.",
        date: morningLocal
    )
    let promptEvening = SystemPromptBuilder.build(
        configuration: config,
        endpoint: endpoint,
        model: model,
        runtimeMode: .supervised,
        interactionMode: .build,
        mcpSummaryLine: mcpOrderB,
        guidanceBlock: "Project AGENTS guidance.",
        date: eveningLocal
    )
    try require(
        Data(promptMorning.utf8) == Data(promptEvening.utf8),
        "SystemPromptBuilder.build must produce byte-identical prompts across same-day calls"
    )
    try require(
        promptMorning.contains("- Today's date is 2026-06-15."),
        "SystemPromptBuilder must embed YYYY-MM-DD date"
    )
    for forbiddenTime in ["08:15", "22:47", "08:15:30", "22:47:59", "T08:", "T22:"] {
        try require(
            !promptMorning.contains(forbiddenTime),
            "SystemPromptBuilder must not embed wall-clock time-of-day (\(forbiddenTime))"
        )
    }

    let promptNextDay = SystemPromptBuilder.build(
        configuration: config,
        endpoint: endpoint,
        model: model,
        runtimeMode: .supervised,
        interactionMode: .build,
        mcpSummaryLine: mcpOrderA,
        guidanceBlock: "Project AGENTS guidance.",
        date: nextDayLocal
    )
    try require(
        promptNextDay.contains("- Today's date is 2026-06-16.") && promptNextDay != promptMorning,
        "SystemPromptBuilder date line must advance on the next calendar day"
    )

    print("PASS SystemPromptBuilder same-day byte stability (YYYY-MM-DD only) and deterministic MCP sorting")
}

func testMessageTransformer() throws {
    let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Steering messages become standalone user-role messages without slicing real .user messages
    let openAITarget = MessageTransformer.Target(
        endpointID: "deepseek",
        model: makeModel(id: "deepseek-v4-pro", supportsVision: false),
        wireProtocol: .openAIChat,
        compat: WireCompat(reasoningReplay: .reasoningContent, requiresStrictToolOrdering: false)
    )
    let steeringHistory: [AgentMessage] = [
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(1), role: .user, blocks: [.text("Initial prompt")]),
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(2), role: .assistant, blocks: [.text("Working on it")]),
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(3), role: .steering, blocks: [.text("[Tivano] Focus on tests now")]),
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(4), role: .user, blocks: [.text("Follow-up prompt")]),
    ]
    let transformedSteering = MessageTransformer.transform(steeringHistory, target: openAITarget)
    try require(
        transformedSteering.count == 4,
        "steering message on non-strict OpenAI target must stay standalone alongside real user messages (got \(transformedSteering.count))"
    )
    try require(
        transformedSteering.map(\.role) == [.user, .assistant, .user, .user],
        "steering role must normalize to .user without altering adjacent roles"
    )
    try require(
        transformedSteering[0].textContent == "Initial prompt"
            && transformedSteering[2].textContent == "[Tivano] Focus on tests now"
            && transformedSteering[3].textContent == "Follow-up prompt",
        "real .user messages and .steering message text must remain intact without slicing"
    )

    // Strict alternation target merges consecutive user-role messages while keeping all text blocks
    let anthropicTarget = MessageTransformer.Target(
        endpointID: "anthropic",
        model: makeModel(id: "claude-sonnet-4-6", supportsVision: true),
        wireProtocol: .anthropicMessages,
        compat: WireCompat(reasoningReplay: .anthropicSignature, requiresStrictToolOrdering: true)
    )
    let mergedAnthropic = MessageTransformer.transform(steeringHistory, target: anthropicTarget)
    try require(
        mergedAnthropic.map(\.role) == [.user, .assistant, .user],
        "Anthropic strict alternation merges consecutive .user messages"
    )
    try require(
        mergedAnthropic[2].blocks == [.text("[Tivano] Focus on tests now"), .text("Follow-up prompt")],
        "merged user message must preserve both steering and real user text blocks in order"
    )

    // 2. Orphaned toolCall repair + orphaned toolResult drop + bijective tool ID normalization
    let toolHistory: [AgentMessage] = [
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(1), role: .user, blocks: [.text("Run tools")]),
        AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(2),
            role: .assistant,
            blocks: [
                .toolCall(id: "bad:call/1!", name: "read_file", argumentsJSON: "{\"path\":\"a.swift\"}"),
                .toolCall(id: "orphan:call/2!", name: "run_shell", argumentsJSON: "{\"cmd\":\"pwd\"}"),
            ]
        ),
        AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(3),
            role: .toolResult,
            blocks: [.toolResult(callID: "bad:call/1!", name: "read_file", output: "file contents", isError: false)]
        ),
        AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(4),
            role: .toolResult,
            blocks: [.toolResult(callID: "stray_never_called", name: "ghost", output: "ignored", isError: false)]
        ),
        AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(5), role: .user, blocks: [.text("Next turn")]),
        AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(6),
            role: .assistant,
            blocks: [.toolCall(id: "tail_orphan", name: "edit_file", argumentsJSON: "{}")]
        ),
    ]
    let repairedOpenAI = MessageTransformer.transform(toolHistory, target: openAITarget)
    // Expected order: user, assistant, toolResult(bad:call/1!), synthetic toolResult(orphan:call/2!), user, assistant, synthetic toolResult(tail_orphan)
    try require(
        repairedOpenAI.count == 7,
        "expected 7 messages after repairing 2 orphaned toolCalls and dropping 1 stray toolResult, got \(repairedOpenAI.count)"
    )
    try require(
        repairedOpenAI.map(\.role) == [.user, .assistant, .toolResult, .toolResult, .user, .assistant, .toolResult],
        "unexpected role sequence after tool chain repair"
    )
    guard case .toolResult(let okID, let okName, let okOut, let okErr) = repairedOpenAI[2].blocks.first,
          case .toolResult(let midID, let midName, let midOut, let midErr) = repairedOpenAI[3].blocks.first,
          case .toolResult(let tailID, let tailName, let tailOut, let tailErr) = repairedOpenAI[6].blocks.first else {
        throw CheckFailure("expected toolResult blocks at indices 2, 3, and 6")
    }
    try require(okID == "bad:call/1!" && okName == "read_file" && okOut == "file contents" && !okErr, "matched toolResult preserved")
    try require(
        midID == "orphan:call/2!" && midName == "run_shell" && midErr && midOut == "[Interrupted before tool completed]",
        "mid-history orphaned toolCall must get synthetic error toolResult before next user turn"
    )
    try require(
        tailID == "tail_orphan" && tailName == "edit_file" && tailErr && tailOut == "[Interrupted before tool completed]",
        "trailing orphaned toolCall must get synthetic error toolResult"
    )

    // Verify Anthropic bijective ID sanitization matches toolCall and toolResult IDs
    let repairedAnthropic = MessageTransformer.transform(toolHistory, target: anthropicTarget)
    let anthropicCalls = repairedAnthropic.flatMap(\.toolCalls)
    let anthropicResults: [(id: String, isError: Bool)] = repairedAnthropic.flatMap { msg in
        msg.blocks.compactMap { block in
            guard case .toolResult(let callID, _, _, let isError) = block else { return nil }
            return (id: callID, isError: isError)
        }
    }
    try require(anthropicCalls.count == 3 && anthropicResults.count == 3, "every toolCall must pair with a toolResult")
    try require(
        anthropicCalls.map(\.id) == anthropicResults.map(\.id),
        "normalized toolCall IDs must bijectively match toolResult callIDs"
    )
    for callID in anthropicCalls.map(\.id) {
        try require(!callID.isEmpty && callID.count <= 64, "Anthropic tool ID length must be 1...64")
        let validChars = callID.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x5F || scalar.value == 0x2D
        }
        try require(validChars, "Anthropic normalized tool ID must only contain [A-Za-z0-9_-], got \(callID)")
    }

    // 3. Cross-vendor thinking signature stripping vs same-origin replay
    let anthropicOrigin = MessageOrigin(
        endpointID: "anthropic",
        modelID: "claude-sonnet-4-6",
        wireProtocol: .anthropicMessages
    )
    let thinkingMessage = AgentMessage(
        id: UUID(),
        timestamp: baseDate,
        role: .assistant,
        blocks: [
            .thinking(text: "step-by-step", signature: "sig-anthropic-secret", redactedData: "opaque-redacted"),
            .thinking(text: "", signature: nil, redactedData: "redacted-only-blob"),
            .text("Final answer"),
        ],
        origin: anthropicOrigin
    )

    // Same origin preserves signature and redactedData
    let sameOriginOut = MessageTransformer.transform([thinkingMessage], target: anthropicTarget)
    try require(sameOriginOut.count == 1, "same-origin thinking message preserved")
    if case .thinking(let text, let sig, let redacted) = sameOriginOut[0].blocks.first {
        try require(
            text == "step-by-step" && sig == "sig-anthropic-secret" && redacted == "opaque-redacted",
            "same-origin replay must keep thinking signature and redactedData"
        )
    } else {
        throw CheckFailure("expected preserved .thinking block for same origin")
    }

    // Cross-vendor to DeepSeek (.reasoningContent) strips signature and redactedData and drops redacted-only block
    let crossToDeepseek = MessageTransformer.transform([thinkingMessage], target: openAITarget)
    try require(crossToDeepseek.count == 1, "cross-vendor deepseek thinking message count")
    try require(
        crossToDeepseek[0].blocks == [
            .thinking(text: "step-by-step", signature: nil, redactedData: nil),
            .text("Final answer"),
        ],
        "cross-vendor .reasoningContent must strip signature/redactedData and drop empty-text redacted blocks"
    )

    // Cross-vendor to another Anthropic-protocol endpoint downgrades thinking to text without foreign signature
    let otherAnthropicTarget = MessageTransformer.Target(
        endpointID: "openrouter",
        model: makeModel(id: "claude-sonnet-4-6", supportsVision: true),
        wireProtocol: .anthropicMessages,
        compat: WireCompat(reasoningReplay: .anthropicSignature, requiresStrictToolOrdering: true)
    )
    let crossToOtherAnthropic = MessageTransformer.transform([thinkingMessage], target: otherAnthropicTarget)
    try require(
        crossToOtherAnthropic.count == 1
            && crossToOtherAnthropic[0].blocks == [.text("<thinking>\nstep-by-step\n</thinking>"), .text("Final answer")],
        "cross-vendor .anthropicSignature target must strip signature and downgrade thinking text"
    )

    // Cross-vendor with .none replay strips thinking completely
    let noReasoningTarget = MessageTransformer.Target(
        endpointID: "ollama",
        model: makeModel(id: "qwen3-coder", supportsVision: false),
        wireProtocol: .openAIChat,
        compat: WireCompat(reasoningReplay: .none)
    )
    let crossToNoReasoning = MessageTransformer.transform([thinkingMessage], target: noReasoningTarget)
    try require(
        crossToNoReasoning.count == 1 && crossToNoReasoning[0].blocks == [.text("Final answer")],
        "target with reasoningReplay == .none must omit thinking blocks"
    )

    // 4. Image replacement when supportsVision is false vs preservation when true
    let imageMessage = AgentMessage(
        id: UUID(),
        timestamp: baseDate,
        role: .user,
        blocks: [
            .text("Inspect screenshot"),
            .image(mimeType: "image/png", base64: "iVBORw0KGgo=", name: "diagram.png"),
        ]
    )
    let noVisionOut = MessageTransformer.transform([imageMessage], target: openAITarget)
    try require(noVisionOut.count == 1, "non-vision message preserved")
    try require(
        noVisionOut[0].blocks == [
            .text("Inspect screenshot"),
            .text("[Attached image (model cannot see it): diagram.png]"),
        ],
        "supportsVision == false must replace .image block with text fallback note"
    )

    let visionOut = MessageTransformer.transform([imageMessage], target: anthropicTarget)
    try require(
        visionOut.count == 1 && visionOut[0].blocks == imageMessage.blocks,
        "supportsVision == true must preserve .image block verbatim"
    )

    print("PASS MessageTransformer steering conversion, orphan tool repair, cross-vendor thinking strip, and non-vision image fallback")
}

func testThreadTranscriptStore() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("tivano-transcript-store-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
    let sessionID = "thread/with spaces:01"
    let store = ThreadTranscriptStore(sessionID: sessionID, isEphemeral: false, rootDirectory: tempRoot)

    try require(
        store.fileURL.deletingLastPathComponent().standardizedFileURL == tempRoot.standardizedFileURL,
        "ThreadTranscriptStore must stay inside isolated temp directory"
    )
    try require(
        !store.fileURL.lastPathComponent.contains("/") && !store.fileURL.lastPathComponent.contains(" "),
        "sanitized JSONL filename must contain no slashes or spaces"
    )

    let m1 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(1),
        role: .user,
        blocks: [.text("Explain compaction"), .image(mimeType: "image/png", base64: "AAAA", name: "shot.png")]
    )
    let m2 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(2),
        role: .assistant,
        blocks: [
            .thinking(text: "plan", signature: "sig-1", redactedData: nil),
            .text("Checking files."),
            .toolCall(id: "call_1", name: "read_file", argumentsJSON: "{\"path\":\"README.md\"}"),
        ],
        origin: MessageOrigin(endpointID: "anthropic", modelID: "claude-sonnet-4-6", wireProtocol: .anthropicMessages),
        usage: WireUsage(inputTokens: 120, outputTokens: 45, cachedInputTokens: 30),
        stopReason: "tool_use"
    )
    let m3 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(3),
        role: .toolResult,
        blocks: [.toolResult(callID: "call_1", name: "read_file", output: "README contents", isError: false)]
    )
    let m4 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(4),
        role: .steering,
        blocks: [.text("[Tivano] Wrap up now")]
    )
    let c1 = CompactionEntry(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(5),
        firstKeptMessageID: m1.id,
        summary: "Earlier summary",
        tokensBefore: 40_000
    )
    let c2 = CompactionEntry(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(6),
        firstKeptMessageID: m4.id,
        summary: "Latest summary",
        tokensBefore: 85_000
    )

    try await store.appendMessage(m1)
    try await store.appendMessage(m2)
    try await store.appendMessage(m3)
    try await store.appendCompaction(c1)
    try await store.appendMessage(m4)
    try await store.appendCompaction(c2)

    try require(FileManager.default.fileExists(atPath: store.fileURL.path), "JSONL file must be created in temp dir")

    let reloadedStore = ThreadTranscriptStore(sessionID: sessionID, isEphemeral: false, rootDirectory: tempRoot)
    let loaded = try await reloadedStore.load()
    try require(loaded.messages == [m1, m2, m3, m4], "all AgentMessage records must round-trip identically")
    try require(loaded.latestCompaction == c2, "latestCompaction must equal the most recent CompactionEntry")

    // Truncated trailing line recovery drops only the partial tail and truncates before appending
    var rawBytes = try Data(contentsOf: store.fileURL)
    rawBytes.append(Data("{\"message\":{\"id\":\"truncated-tail".utf8))
    try rawBytes.write(to: store.fileURL)
    let recovered = try await reloadedStore.load()
    try require(
        recovered.messages == [m1, m2, m3, m4] && recovered.latestCompaction == c2,
        "truncated final JSONL line must be dropped cleanly without losing prior records"
    )
    let m5 = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(35), role: .user, blocks: [.text("After tail recovery")])
    try await reloadedStore.appendMessage(m5)
    let afterAppend = try await ThreadTranscriptStore(sessionID: sessionID, isEphemeral: false, rootDirectory: tempRoot).load()
    try require(
        afterAppend.messages == [m1, m2, m3, m4, m5],
        "appending after truncated tail recovery must rewrite valid tail first and reload cleanly"
    )

    let deletedThreadID = UUID()
    let orphanStore = ThreadTranscriptStore(
        sessionID: "\(deletedThreadID.uuidString.lowercased())-\(UUID().uuidString.lowercased())",
        isEphemeral: false,
        rootDirectory: tempRoot
    )
    try await orphanStore.appendMessage(m1)
    try require(FileManager.default.fileExists(atPath: orphanStore.fileURL.path), "thread-scoped transcript must exist before deletion")
    ThreadTranscriptStore.deleteTranscripts(threadIDs: [deletedThreadID], rootDirectory: tempRoot)
    try require(!FileManager.default.fileExists(atPath: orphanStore.fileURL.path), "deleteTranscripts must remove thread-scoped JSONL files")

    // Corrupt middle record quarantines the original file and salvages surrounding valid records
    let midStore = ThreadTranscriptStore(sessionID: "mid-corrupt-session", isEphemeral: false, rootDirectory: tempRoot)
    try await midStore.appendMessage(m1)
    var midBytes = try Data(contentsOf: midStore.fileURL)
    midBytes.append(Data("{\"corrupt_middle\":\n".utf8))
    try midBytes.write(to: midStore.fileURL)
    try await midStore.appendMessage(m2)
    let salvaged = try await ThreadTranscriptStore(sessionID: "mid-corrupt-session", isEphemeral: false, rootDirectory: tempRoot).load()
    try require(salvaged.messages == [m1, m2], "corrupt middle line must salvage all valid surrounding messages")
    let tempFiles = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
    try require(tempFiles.contains(where: { $0.hasPrefix("mid-corrupt-session.corrupt-") }), "corrupt middle line must preserve quarantined original file")

    // Fallback seeding from [TranscriptMessage]
    let fallbackStore = ThreadTranscriptStore(sessionID: "seeded-session", isEphemeral: false, rootDirectory: tempRoot)
    let seeded = try await fallbackStore.load(fallbackTranscript: [
        TranscriptMessage(role: .user, text: "First question"),
        TranscriptMessage(role: .assistant, text: "First answer"),
    ])
    try require(seeded.messages.count == 2 && seeded.latestCompaction == nil, "fallback seeding count and nil compaction")
    try require(
        seeded.messages.map(\.role) == [.user, .assistant]
            && seeded.messages.map(\.textContent) == ["First question", "First answer"],
        "fallback seeding must map roles and text cleanly"
    )
    let seededReload = try await ThreadTranscriptStore(
        sessionID: "seeded-session",
        isEphemeral: false,
        rootDirectory: tempRoot
    ).load()
    try require(
        seededReload.messages.map(\.id) == seeded.messages.map(\.id)
            && seededReload.messages.map(\.textContent) == ["First question", "First answer"],
        "fallback seeded transcript must persist to disk for subsequent reloads"
    )

    // Ephemeral store keeps records in memory without touching disk
    let ephemeralStore = ThreadTranscriptStore(sessionID: "ephemeral-only", isEphemeral: true, rootDirectory: tempRoot)
    let ephemeralSeeded = try await ephemeralStore.load(fallbackTranscript: [
        TranscriptMessage(role: .user, text: "In memory only"),
    ])
    try await ephemeralStore.appendMessage(m4)
    let ephemeralLoaded = try await ephemeralStore.load()
    try require(
        ephemeralSeeded.messages.count == 1 && ephemeralLoaded.messages.count == 2,
        "ephemeral store must retain seeded and appended messages in memory"
    )
    try require(
        !FileManager.default.fileExists(atPath: ephemeralStore.fileURL.path),
        "ephemeral store must not write JSONL files to disk"
    )

    print("PASS ThreadTranscriptStore JSONL round-trip, tail recovery, fallback seeding, and ephemeral isolation")
}

func testContextCompactor() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("tivano-compactor-checks-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Soft wire-only masking truncates old large toolResult outputs while leaving persisted JSONL untouched
    let softStore = ThreadTranscriptStore(sessionID: "soft-mask-session", isEphemeral: false, rootDirectory: tempRoot)
    let totalToolTurns = 12 // > softMaskKeepRecentToolResults (8), so oldest 4 should be masked
    let largePayloadPrefix = "LARGE_TOOL_OUTPUT_"
    var originalOutputs: [String] = []

    try await softStore.appendMessage(AgentMessage(
        id: UUID(),
        timestamp: baseDate,
        role: .user,
        blocks: [.text("Read 12 large files")]
    ))
    for idx in 0..<totalToolTurns {
        let callID = "call_\(idx)"
        let output = "\(largePayloadPrefix)\(idx)_" + String(repeating: "A", count: 600)
        originalOutputs.append(output)
        try await softStore.appendMessage(AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(Double(idx * 2 + 1)),
            role: .assistant,
            blocks: [.toolCall(id: callID, name: "read_file", argumentsJSON: "{\"i\":\(idx)}")]
        ))
        try await softStore.appendMessage(AgentMessage(
            id: UUID(),
            timestamp: baseDate.addingTimeInterval(Double(idx * 2 + 2)),
            role: .toolResult,
            blocks: [.toolResult(callID: callID, name: "read_file", output: output, isError: false)]
        ))
    }

    let persistedBytesBefore = try Data(contentsOf: softStore.fileURL)
    let loadedForSoft = try await softStore.load()

    // Below 65% threshold -> unchanged
    let unmaskedBelow = ContextCompactor.applySoftMasking(
        to: loadedForSoft.messages,
        estimatedTokens: 60_000,
        contextWindow: 100_000
    )
    try require(unmaskedBelow == loadedForSoft.messages, "soft masking must not activate below 65% threshold")

    // At 70% threshold -> masks oldest 4 tool results, preserves newest 8 verbatim
    let maskedWire = ContextCompactor.applySoftMasking(
        to: loadedForSoft.messages,
        estimatedTokens: 70_000,
        contextWindow: 100_000
    )
    let maskedToolOutputs: [String] = maskedWire.flatMap { msg in
        msg.blocks.compactMap { block in
            guard case .toolResult(_, _, let output, _) = block else { return nil }
            return output
        }
    }
    try require(maskedToolOutputs.count == totalToolTurns, "expected \(totalToolTurns) toolResult outputs after soft masking")
    for idx in 0..<4 {
        try require(
            maskedToolOutputs[idx].contains(ContextCompactor.softMaskMarker)
                && maskedToolOutputs[idx].utf8.count < originalOutputs[idx].utf8.count,
            "old toolResult #\(idx) must be truncated with softMaskMarker in wire copy"
        )
    }
    for idx in 4..<totalToolTurns {
        try require(
            maskedToolOutputs[idx] == originalOutputs[idx],
            "recent toolResult #\(idx) (within last 8) must remain intact"
        )
    }

    // Persisted JSONL file must remain byte-identical and reload full original outputs
    let persistedBytesAfter = try Data(contentsOf: softStore.fileURL)
    try require(
        persistedBytesAfter == persistedBytesBefore,
        "soft wire-only masking must leave persisted ThreadTranscriptStore JSONL file untouched"
    )
    let reloadedAfterSoft = try await ThreadTranscriptStore(
        sessionID: "soft-mask-session",
        isEphemeral: false,
        rootDirectory: tempRoot
    ).load()
    let reloadedOutputs: [String] = reloadedAfterSoft.messages.flatMap { msg in
        msg.blocks.compactMap { block in
            guard case .toolResult(_, _, let output, _) = block else { return nil }
            return output
        }
    }
    try require(
        reloadedOutputs == originalOutputs,
        "reloaded transcript must still hold full unmasked toolResult outputs"
    )

    // 2. Hard compaction snaps firstKeptMessageID strictly to a real .user boundary
    let u0 = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(1), role: .user, blocks: [.text("Turn 0 request")])
    let a0 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(2),
        role: .assistant,
        blocks: [
            .text(String(repeating: "a", count: 8_000)),
            .toolCall(id: "c0", name: "read_file", argumentsJSON: "{}"),
        ]
    )
    let r0 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(3),
        role: .toolResult,
        blocks: [.toolResult(callID: "c0", name: "read_file", output: String(repeating: "r", count: 8_000), isError: false)]
    )
    let s0 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(4),
        role: .steering,
        blocks: [.text("[Tivano] pacing note 0 " + String(repeating: "s", count: 8_000))]
    )
    let u1 = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(5), role: .user, blocks: [.text("Turn 1 real user message")])
    let a1 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(6),
        role: .assistant,
        blocks: [.toolCall(id: "c1", name: "run_shell", argumentsJSON: "{}")]
    )
    let r1 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(7),
        role: .toolResult,
        blocks: [.toolResult(callID: "c1", name: "run_shell", output: String(repeating: "o", count: 8_000), isError: false)]
    )
    let s1 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(8),
        role: .steering,
        blocks: [.text("[Tivano] wrap up " + String(repeating: "w", count: 8_000))]
    )
    let a2 = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(9),
        role: .assistant,
        blocks: [.text("Final reply " + String(repeating: "z", count: 8_000))]
    )

    // Backward walk (~4,000 tokens) lands on s1 (.steering); must snap strictly to u1 (.user)
    let historyLandingOnSteering = [u0, a0, r0, s0, u1, a1, r1, s1, a2]
    guard let steeringCut = ContextCompactor.findCutIndex(
        in: historyLandingOnSteering,
        contextWindow: 32_000,
        keepRecentTokens: 4_000
    ) else {
        throw CheckFailure("expected non-nil cut index for multi-turn history")
    }
    try require(
        steeringCut == 4 && historyLandingOnSteering[steeringCut].id == u1.id && historyLandingOnSteering[steeringCut].role == .user,
        "findCutIndex landing on .steering must snap strictly to real .user message u1 (got index \(steeringCut))"
    )

    // Backward walk (~4,500 tokens) lands on r1 (.toolResult); must snap strictly to u1 (.user) without splitting c1/r1
    let u2 = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(10), role: .user, blocks: [.text("Turn 2 real user message")])
    let a3 = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(11), role: .assistant, blocks: [.text("Short reply")])
    let historyLandingOnToolResult = [u0, a0, r0, s0, u1, a1, r1, s1, a2, u2, a3]
    guard let toolResultCut = ContextCompactor.findCutIndex(
        in: historyLandingOnToolResult,
        contextWindow: 32_000,
        keepRecentTokens: 4_500
    ) else {
        throw CheckFailure("expected non-nil cut index when walk lands on toolResult")
    }
    try require(
        toolResultCut == 4 && historyLandingOnToolResult[toolResultCut].id == u1.id && historyLandingOnToolResult[toolResultCut].role == .user,
        "findCutIndex landing on .toolResult must snap strictly to real .user message u1 (got index \(toolResultCut))"
    )

    // History with only one .user message at index 0 (followed only by assistant/toolResult/steering) must return nil
    let noSecondUser = [u0, a0, r0, s0, a2]
    try require(
        ContextCompactor.findCutIndex(in: noSecondUser, contextWindow: 32_000, keepRecentTokens: 4_000) == nil,
        "findCutIndex must return nil instead of snapping to .steering or .toolResult when no later .user exists"
    )

    // Never snap to a .user message that sits between an open toolCall and its matching toolResult
    let uMid = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(20), role: .user, blocks: [.text("Mid-pair user")])
    let openCall = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(19),
        role: .assistant,
        blocks: [.toolCall(id: "open_pair", name: "run_shell", argumentsJSON: "{}")]
    )
    let lateResult = AgentMessage(
        id: UUID(),
        timestamp: baseDate.addingTimeInterval(21),
        role: .toolResult,
        blocks: [.toolResult(callID: "open_pair", name: "run_shell", output: String(repeating: "p", count: 8_000), isError: false)]
    )
    let uSafe = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(22), role: .user, blocks: [.text("Safe user boundary")])
    let pairGuardHistory = [u0, openCall, uMid, lateResult, uSafe, a3]
    guard let safeCut = ContextCompactor.findCutIndex(
        in: pairGuardHistory,
        contextWindow: 32_000,
        keepRecentTokens: 4_000
    ) else {
        throw CheckFailure("expected safe cut index after tool pair closes")
    }
    try require(
        safeCut == 4 && pairGuardHistory[safeCut].id == uSafe.id,
        "findCutIndex must skip .user index that splits an open toolCall/toolResult pair"
    )

    // 3. End-to-end ContextCompactor.compact(...) (model summary + deterministic fallback)
    let endpoint = makeEndpoint()
    let model = makeModel(contextWindow: 32_000)

    FakeWireControl.shared.resetCount()
    FakeWireControl.shared.setMode(.summary("Summarized earlier work cleanly."))
    guard let entry = try await ContextCompactor.compact(
        activeMessages: historyLandingOnSteering,
        previousCompaction: nil,
        endpoint: endpoint,
        model: model,
        apiKey: "",
        estimatedTokens: 29_000
    ) else {
        throw CheckFailure("expected non-nil CompactionEntry from ContextCompactor.compact")
    }
    try require(entry.firstKeptMessageID == u1.id, "CompactionEntry.firstKeptMessageID must snap to real .user u1")
    try require(entry.summary == "Summarized earlier work cleanly.", "CompactionEntry must store streamed model summary")
    try require(entry.tokensBefore == 29_000, "CompactionEntry must record tokensBefore")
    try require(FakeWireControl.shared.requestCount() == 1, "expected exactly 1 offline fake summarizer call")

    // Active slice & compaction summary wire prepending
    let activeTail = ContextCompactor.activeMessages(from: historyLandingOnSteering, latestCompaction: entry)
    try require(activeTail.first?.id == u1.id && activeTail.count == 5, "activeMessages must start at firstKeptMessageID")
    let withSummary = ContextCompactor.withCompactionSummary(activeMessages: activeTail, latestCompaction: entry)
    try require(
        withSummary.first?.role == .compactionSummary
            && withSummary.first?.textContent.contains("Summarized earlier work cleanly.") == true
            && withSummary.count == 6,
        "withCompactionSummary must prepend .compactionSummary message before active tail"
    )

    // Deterministic fallback summary when transport fails
    FakeWireControl.shared.setMode(.fail("simulated offline error"))
    guard let fallbackEntry = try await ContextCompactor.compact(
        activeMessages: historyLandingOnSteering,
        previousCompaction: entry,
        endpoint: endpoint,
        model: model,
        apiKey: "",
        estimatedTokens: 30_000
    ) else {
        throw CheckFailure("expected non-nil fallback CompactionEntry when summarizer transport fails")
    }
    try require(
        fallbackEntry.firstKeptMessageID == u1.id
            && fallbackEntry.summary.contains("Compacted Conversation Summary (Local Fallback)")
            && fallbackEntry.summary.contains("Turn 0 request"),
        "fallback compaction must snap to real .user boundary and emit deterministic structured summary"
    )

    // Large (>48 KB) compaction segment summarizes across multiple bounded chunks before advancing boundary
    FakeWireControl.shared.resetCount()
    FakeWireControl.shared.setMode(.summary("Rolling summary chunk output."))
    var hugeHistory: [AgentMessage] = []
    let filler = String(repeating: "x", count: 2_300)
    for i in 0..<28 {
        hugeHistory.append(AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(Double(i * 2)), role: .user, blocks: [.text("Req \(i) \(filler)")]))
        hugeHistory.append(AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(Double(i * 2 + 1)), role: .assistant, blocks: [.text("Ans \(i) \(filler)")]))
    }
    let keptTailUser = AgentMessage(id: UUID(), timestamp: baseDate.addingTimeInterval(999), role: .user, blocks: [.text("Recent kept turn")])
    hugeHistory.append(keptTailUser)
    let hugeCompacted = try await ContextCompactor.compact(
        activeMessages: hugeHistory,
        previousCompaction: nil,
        endpoint: endpoint,
        model: ModelSpec(id: "small", name: "Small", contextWindow: 16_000),
        apiKey: "",
        estimatedTokens: 40_000
    )
    try require(hugeCompacted != nil && FakeWireControl.shared.requestCount() >= 2, "segments exceeding 48 KB must summarize across multiple chunks")

    print("PASS ContextCompactor soft wire-only masking, JSONL preservation, and hard compaction .user boundary snapping")
}

@main
enum TivanoCodeCompactionChecks {
    static func main() async {
        do {
            try testSystemPromptBuilder()
            try testMessageTransformer()
            try await testThreadTranscriptStore()
            try await testContextCompactor()
            print("OK: tivano code compaction checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    for rel in PRODUCTION_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required source file: {rel}")

    try:
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-code-compaction-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "tivano-code-compaction-checks"
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            "xcrun",
            "swiftc",
            "-swift-version", "6",
            "-parse-as-library",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            *[str(ROOT / rel) for rel in PRODUCTION_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(
            compile_cmd,
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        run = subprocess.run(
            [str(binary)],
            cwd=directory,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled tivano-code-compaction-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
