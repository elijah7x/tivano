#!/usr/bin/env python3
"""Offline regression checks for Experimental Decision Model infrastructure and A/B/C features.

Covers:
- Suite 1 (SecretMask): redacts PEM keys, sk-/sk-ant-/ghp_/AIza tokens, Bearer & x-goog-api-key
  headers across strings and nested JSONValue, leaving safe text intact.
- Suite 2 (DecisionClient): buildURLRequest & parseResponse across all 4 wire formats
  (Google Decisions AI Studio + Vertex Bearer + prompt_feedback block + HTTP 400; TypeSafe
  System One Danger-Zone headers + assets + derived noul confidence + 422; OpenAI Decisions
  predicate + array questions/answers + refusal; OpenRouter Decisions state media + answers +
  HTTP 402), outbound secret masking, and CaptureRun.isIsolated fail-closed guard.
- Suite 3 (Feature A - Relevance-ranked soft masking): compiles real ContextCompactor.swift
  and verifies softMaskCandidates matches callID arguments, applySoftMasking preserves ranked
  indices verbatim, masks unranked older results with softMaskMarker, and never drops toolCall.
- Suite 4 (Feature B - Diff risk prioritization & semantic audit): compiles real
  DecisionAssist.swift and verifies assemblePrioritizedPatch keeps higher-risk slices first
  inside maxChars with omitted-files footer, and filterSemanticAuditFindings enforces >= 0.85.
- Suite 5 (Feature C - Multimodal visual verification): verifies evaluateVisualAnswers across
  clean, uncertain inspection, and high-confidence warning bands.
- Suite 6 (Settings, UI, and zh-Hans i18n static invariants + negative controls): verifies
  default-OFF experimental flags, Extensions/SettingsView/ExperimentalSettingsPage wiring,
  absence of debug telemetry/ledgers, and non-empty zh-Hans translations.

Never touches real network, Keychain, or user HOME data.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION_SOURCES = (
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Core/Support/CaptureRun.swift",
    "Tivano/Core/Support/SecretMask.swift",
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/AntiSlopPolicy.swift",
    "Tivano/Core/Models/DecisionModel.swift",
    "Tivano/Services/Providers/DecisionClient.swift",
    "Tivano/Services/Providers/DecisionAssist.swift",
    "Tivano/Services/Providers/TivanoCode/AgentMessage.swift",
    "Tivano/Services/Providers/TivanoCode/ThreadTranscriptStore.swift",
    "Tivano/Services/Providers/TivanoCode/MessageTransformer.swift",
    "Tivano/Services/Providers/TivanoCode/ContextCompactor.swift",
)

REQUIRED_ZH_HANS_KEYS = (
    "Experimental",
    "Early capabilities in active evaluation, including background decision-model assistance.",
    "Try early capabilities on your terms",
    "Experimental features stay off by default and may evolve or be removed. Turning off Experimental in Extensions pauses them immediately without erasing your settings.",
    "Decision model",
    "Enable decision model",
    "Silently assists across long sessions, large reviews, and visual checks using your configured decision model.",
    "Preset models",
    "Endpoint URL",
    "Base URL used for custom decision requests.",
    "Wire format used to send decision requests.",
    "Using %@ from environment",
    "Verify",
    "Verified · %d ms",
    "Enter a model ID first.",
    "Enter an endpoint URL first.",
    "Enter an API key first.",
    "Check the endpoint URL, model ID, and API key.",
    "Verification failed. Check your settings and API key.",
    "How it helps & risks",
    "What it helps with",
    "Risks to keep in mind",
    "Redacted conversation snippets and change diffs, plus unredacted interface screenshots, are sent to your configured decision provider; some preview endpoints may temporarily cache image inputs.",
)

SWIFT_SHIMS_AND_HARNESS = r'''import Foundation

struct FileEdit: Codable, Hashable, Sendable {
    var path: String = ""
    var diff: String? = nil
    var additions = 0
    var deletions = 0
}

enum StoragePaths {
    nonisolated static let root: URL = {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("decision-model-checks-isolated-storage", isDirectory: true)
    }()
}

struct TranscriptMessage: Sendable {
    enum Role: Sendable { case user, assistant }
    var role: Role
    var text: String
}

struct HydraLaunch: Sendable {}

enum HydraPrompts {
    nonisolated static func fallbackPolicy(_ launch: HydraLaunch) -> String { "[Hydra policy]" }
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

enum WireTransports {
    private struct NoopTransport: WireTransport {
        func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.yield(.completed(stopReason: "stop"))
                continuation.finish()
            }
        }
    }
    static func transport(for wireProtocol: WireProtocol) throws -> any WireTransport { NoopTransport() }
}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func runSecretMaskSuite() throws {
    let sample = """
    Authorization: Bearer secret_bearer_token_987654321
    x-goog-api-key: AIzaSyDemoKey1234567890ABCDEFGHIJKL
    openai=sk-proj-abcdefghijklmnopqrstuvwxyz123456
    claude=sk-ant-api03-abcdefghijklmnopqrstuvwxyz
    github=ghp_1234567890abcdef1234567890abcdef1234
    PASSWORD=super_secret_pw
    DB_API_KEY="raw_env_key_value"
    {"client_secret": "json_secret_999", "normal": "keep_me"}
    -----BEGIN PRIVATE KEY-----
    MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj
    -----END PRIVATE KEY-----
    safe_value=hello-world
    """
    let masked = SecretMask.masked(sample)
    try expect(!masked.contains("secret_bearer_token_987654321"), "Bearer token must be redacted")
    try expect(!masked.contains("AIzaSyDemoKey1234567890ABCDEFGHIJKL"), "AIza key must be redacted")
    try expect(!masked.contains("sk-proj-abcdefghijklmnopqrstuvwxyz123456"), "sk- token must be redacted")
    try expect(!masked.contains("sk-ant-api03-abcdefghijklmnopqrstuvwxyz"), "sk-ant- token must be redacted")
    try expect(!masked.contains("ghp_1234567890abcdef1234567890abcdef1234"), "ghp_ token must be redacted")
    try expect(!masked.contains("super_secret_pw"), "PASSWORD assignment must be redacted")
    try expect(!masked.contains("raw_env_key_value"), "API_KEY assignment must be redacted")
    try expect(!masked.contains("json_secret_999"), "JSON secret field must be redacted")
    try expect(masked.contains("\"normal\": \"keep_me\""), "Non-secret JSON field must stay intact")
    try expect(!masked.contains("MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj"), "PEM block must be redacted")
    try expect(masked.contains("safe_value=hello-world"), "Non-secret content must remain intact")

    let json = JSONValue.object([
        "nested": .array([.string("Bearer tok_nested_1234567890"), .string("ok")]),
        "password": .string("top_secret_pw"),
        "api_key": .string("plain_api_key_val"),
    ])
    let maskedJSON = SecretMask.masked(json)
    let serialized = maskedJSON.compactString
    try expect(!serialized.contains("tok_nested_1234567890"), "Nested JSONValue secret must be redacted")
    try expect(!serialized.contains("top_secret_pw"), "JSONValue password key must be redacted")
    try expect(!serialized.contains("plain_api_key_val"), "JSONValue api_key key must be redacted")
    try expect(serialized.contains("\"ok\""), "Nested safe JSON string must stay intact")
    print("PASS: Suite 1 SecretMask")
}

func runDecisionClientSuite() async throws {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    let questions: [DecisionNamedQuestion] = [
        DecisionNamedQuestion(
            id: "q_bool",
            question: .noul(instructions: "Is sk-123456789012345678901234 leaked?", trueDescription: "Yes", falseDescription: "No")
        ),
        DecisionNamedQuestion(
            id: "q_choice",
            question: .choice(
                instructions: "Pick route",
                options: [
                    DecisionChoiceOption(key: "a", description: "Option A"),
                    DecisionChoiceOption(key: "b", description: "Option B"),
                ]
            )
        ),
        DecisionNamedQuestion(
            id: "q_score",
            question: .score(instructions: "Severity", levels: ["Low", "Med", "High"])
        ),
    ]

    // 2a. Google AI Studio Decisions
    let googleRuntime = DecisionResolvedRuntimeConfig(
        config: DecisionModelConfig(provider: .googleAIStudio, modelID: "gemini-decision-2"),
        apiKey: "AIzaSyRealKey1234567890123456789012"
    )
    let googleReq = try DecisionClient.buildURLRequest(
        runtime: googleRuntime,
        inputs: [
            .text("Inspect screenshot with Bearer leaked_tok_99999999"),
            .media(.image(mimeType: "image/png", base64: pngBase64, resolution: "low")),
            .media(.video(mimeType: "video/mp4", base64: pngBase64, resolution: "low")),
        ],
        questions: questions
    )
    try expect(googleReq.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/decisions", "Google AI Studio URL mismatch")
    try expect(googleReq.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSyRealKey1234567890123456789012", "Google AI Studio x-goog-api-key missing")
    let googleBodyStr = String(data: googleReq.httpBody ?? Data(), encoding: .utf8) ?? ""
    try expect(!googleBodyStr.contains("leaked_tok_99999999"), "Outbound text secret must be masked")
    try expect(!googleBodyStr.contains("sk-123456789012345678901234"), "Outbound question secret must be masked")
    let googleBody = JSONValue.parse(googleReq.httpBody ?? Data())
    try expect(googleBody?["model"]?.string == "gemini-decision-2", "Google model mismatch")
    try expect(googleBody?["input"]?.array?.count == 3, "Google multimodal input count mismatch")
    try expect(googleBody?["questions"]?["q_bool"]?["criteria"]?["true_description"]?.string == "Yes", "Google noul true_description mismatch")

    // Vertex AI Bearer auth
    let vertexRuntime = DecisionResolvedRuntimeConfig(
        config: DecisionModelConfig(
            provider: .custom,
            modelID: "gemini-decision-2",
            customBaseURL: "https://aiplatform.googleapis.com/v1beta1/projects/demo/locations/global/decisions",
            customWireFormat: .googleDecisions
        ),
        apiKey: "ya29.vertex_oauth_token"
    )
    let vertexReq = try DecisionClient.buildURLRequest(runtime: vertexRuntime, inputs: [.text("hi")], questions: [questions[0]])
    try expect(vertexReq.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.vertex_oauth_token", "Vertex must use Authorization Bearer")
    try expect(vertexReq.value(forHTTPHeaderField: "x-goog-api-key") == nil, "Vertex must not send x-goog-api-key")

    // Google response parsing + HTTP 200 prompt_feedback block + HTTP 400 error
    let googleOK = Data(#"{"answers":{"q_bool":{"type":"noul","noul":0.92,"confidence":0.92},"q_choice":{"type":"choice","choice":"b","probabilities":{"a":0.1,"b":0.9},"confidence":0.9},"q_score":{"type":"score","score":1.8,"probabilities":{"0":0.05,"1":0.15,"2":0.8},"confidence":0.78}},"usage":{"total_input_tokens":310,"total_output_tokens":0}}"#.utf8)
    let googleParsed = try DecisionClient.parseResponse(wireFormat: .googleDecisions, data: googleOK, statusCode: 200, questionOrder: ["q_bool", "q_choice", "q_score"], latencyMs: 123)
    try expect(googleParsed.inputTokens == 310 && googleParsed.outputTokens == 0, "Google usage parse mismatch")
    if case .noul(let p, let c) = googleParsed.answers["q_bool"] {
        try expect(abs(p - 0.92) < 0.001 && abs(c - 0.92) < 0.001, "Google noul parse mismatch")
    } else { throw CheckFailure("Expected Google noul answer") }

    let googleBlocked = Data(#"{"prompt_feedback":{"block_reason":"safety"}}"#.utf8)
    do {
        _ = try DecisionClient.parseResponse(wireFormat: .googleDecisions, data: googleBlocked, statusCode: 200, questionOrder: ["q_bool"], latencyMs: 50)
        throw CheckFailure("Expected Google HTTP 200 prompt_feedback block to throw")
    } catch DecisionFailure.blocked(let reason) {
        try expect(reason == "safety", "Unexpected block reason: \(reason)")
    }

    let google400 = Data(#"{"error":{"code":"prohibited_content","message":"Blocked input"}}"#.utf8)
    do {
        _ = try DecisionClient.parseResponse(wireFormat: .googleDecisions, data: google400, statusCode: 400, questionOrder: ["q_bool"], latencyMs: 50)
        throw CheckFailure("Expected Google HTTP 400 to throw")
    } catch DecisionFailure.http(let status, let msg) {
        try expect(status == 400 && msg.contains("Blocked input"), "Unexpected Google 400 error: \(status) \(msg)")
    }

    // 2b. TypeSafe System One (Jev)
    let tsRuntime = DecisionResolvedRuntimeConfig(
        config: DecisionModelConfig(provider: .typesafe, modelID: "jev-latest"),
        apiKey: "ts_key_123"
    )
    let longText = String(repeating: "a", count: 100_050)
    let tsReq = try DecisionClient.buildURLRequest(
        runtime: tsRuntime,
        inputs: [.text(longText), .media(.image(mimeType: "image/png", base64: pngBase64))],
        questions: questions
    )
    try expect(tsReq.value(forHTTPHeaderField: "Authorization") == "Bearer ts_key_123", "TypeSafe Bearer missing")
    try expect(tsReq.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == "true", "TypeSafe Danger-Zone-Images header missing")
    try expect(tsReq.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Long-Context") == "true", "TypeSafe Danger-Zone-Long-Context header missing")
    let tsBody = JSONValue.parse(tsReq.httpBody ?? Data())
    try expect(tsBody?["assets"]?.object?.count == 1, "TypeSafe assets map missing")
    try expect(tsBody?["questions"]?["q_bool"]?["criteria"]?["true"]?.string == "Yes", "TypeSafe noul criteria.true mismatch")

    let tsOK = Data(#"{"model":"jev-1.14.0","answers":{"q_bool":{"type":"noul","noul":0.15}},"usage":{"input_tokens":80,"output_tokens":4}}"#.utf8)
    let tsParsed = try DecisionClient.parseResponse(wireFormat: .typeSafeSystemOne, data: tsOK, statusCode: 200, questionOrder: ["q_bool"], latencyMs: 92)
    if case .noul(let p, let c) = tsParsed.answers["q_bool"] {
        try expect(abs(p - 0.15) < 0.001 && abs(c - 0.85) < 0.001, "TypeSafe derived confidence mismatch")
    } else { throw CheckFailure("Expected TypeSafe noul answer") }

    let ts422 = Data(#"{"detail":[{"loc":["body","state"],"msg":"field required","type":"missing"}]}"#.utf8)
    do {
        _ = try DecisionClient.parseResponse(wireFormat: .typeSafeSystemOne, data: ts422, statusCode: 422, questionOrder: ["q_bool"], latencyMs: 40)
        throw CheckFailure("Expected TypeSafe 422 to throw")
    } catch DecisionFailure.http(let status, let msg) {
        try expect(status == 422 && msg.contains("field required"), "Unexpected TypeSafe 422 error")
    }

    // 2c. OpenAI Decisions (predicate + array questions/answers + refusal)
    let oaRuntime = DecisionResolvedRuntimeConfig(
        config: DecisionModelConfig(provider: .openAI, modelID: "gpt-6-luna"),
        apiKey: "oa_key_123"
    )
    let oaReq = try DecisionClient.buildURLRequest(
        runtime: oaRuntime,
        inputs: [.text("Check UI"), .media(.image(mimeType: "image/png", base64: pngBase64))],
        questions: questions
    )
    let oaBody = JSONValue.parse(oaReq.httpBody ?? Data())
    try expect(oaBody?["questions"]?.array?.count == 3, "OpenAI questions must be array of 3")
    try expect(oaBody?["questions"]?.array?[0]["type"]?.string == "predicate", "OpenAI noul must serialize as predicate")
    try expect(oaBody?["questions"]?.array?[0]["name"]?.string == "q_bool", "OpenAI question name mismatch")

    let oaOK = Data(#"{"model":"gpt-6-luna","answers":[{"type":"predicate","name":"q_bool","probability":0.88},{"type":"choice","name":"q_choice","choice":"a","confidence":0.9,"probabilities":[{"value":"a","probability":0.9},{"value":"b","probability":0.1}]},{"type":"refusal","name":"q_score"}],"usage":{"input_tokens":142,"output_tokens":0}}"#.utf8)
    let oaParsed = try DecisionClient.parseResponse(wireFormat: .openAIDecisions, data: oaOK, statusCode: 200, questionOrder: ["q_bool", "q_choice", "q_score"], latencyMs: 180)
    if case .noul(let p, let c) = oaParsed.answers["q_bool"] {
        try expect(abs(p - 0.88) < 0.001 && abs(c - 0.88) < 0.001, "OpenAI predicate parse mismatch")
    } else { throw CheckFailure("Expected OpenAI predicate answer") }
    try expect(oaParsed.answers["q_score"] == .refusal, "OpenAI refusal parse mismatch")

    // 2d. OpenRouter Decisions
    let orRuntime = DecisionResolvedRuntimeConfig(
        config: DecisionModelConfig(provider: .openRouter, modelID: "google/gemini-decision-2"),
        apiKey: "or_key_123"
    )
    let orReq = try DecisionClient.buildURLRequest(
        runtime: orRuntime,
        inputs: [.text("Inspect"), .media(.image(mimeType: "image/png", base64: pngBase64))],
        questions: [questions[0]]
    )
    let orBody = JSONValue.parse(orReq.httpBody ?? Data())
    try expect(orBody?["state"]?.array?.count == 2, "OpenRouter multimodal state must be array")
    try expect(orBody?["state"]?.array?[1]["type"]?.string == "image_url", "OpenRouter image_url part missing")
    let orOK = Data(#"{"model":"google/gemini-decision-2","answers":{"q_bool":{"type":"refusal"}},"usage":{"input_tokens":99,"output_tokens":0}}"#.utf8)
    let orParsed = try DecisionClient.parseResponse(wireFormat: .openRouterDecisions, data: orOK, statusCode: 200, questionOrder: ["q_bool"], latencyMs: 110)
    try expect(orParsed.answers["q_bool"] == .refusal, "OpenRouter refusal parse mismatch")

    let or402 = Data(#"{"error":{"code":402,"message":"Insufficient credits"}}"#.utf8)
    do {
        _ = try DecisionClient.parseResponse(wireFormat: .openRouterDecisions, data: or402, statusCode: 402, questionOrder: ["q_bool"], latencyMs: 40)
        throw CheckFailure("Expected OpenRouter 402 to throw")
    } catch DecisionFailure.http(let status, let msg) {
        try expect(status == 402 && msg.contains("Insufficient credits"), "Unexpected OpenRouter 402 error")
    }

    // 2e. CaptureRun.isIsolated fail-closed check (run only when isolated flag passed)
    if CaptureRun.isIsolated {
        let verifyRes = await DecisionClient.verifyConnection(runtime: googleRuntime)
        try expect(verifyRes == .failure(.captureIsolated), "CaptureRun.isIsolated must reject verifyConnection")
        do {
            _ = try await DecisionClient.ask(runtime: googleRuntime, inputs: [.text("x")], questions: [questions[0]])
            throw CheckFailure("CaptureRun.isIsolated must reject ask")
        } catch DecisionFailure.captureIsolated {
            // Expected
        }
    }

    print("PASS: Suite 2 DecisionClient (4 wire formats + SecretMask + CaptureRun isolation)")
}

func runFeatureASuite() throws {
    // 12 tool call/result pairs, each > 240 bytes -> 4 maskable older candidates + 8 protected tail
    var messages: [AgentMessage] = [
        AgentMessage(id: UUID(), timestamp: .now, role: .user, blocks: [.text("Fix auth race")])
    ]
    for i in 0..<12 {
        let callID = "call_\(i)"
        let payload = "RESULT_\(i)_" + String(repeating: "x", count: 320)
        messages.append(AgentMessage(
            id: UUID(), timestamp: .now, role: .assistant,
            blocks: [.toolCall(id: callID, name: "read_file", argumentsJSON: "{\"path\":\"file_\(i).swift\"}")]
        ))
        messages.append(AgentMessage(
            id: UUID(), timestamp: .now, role: .toolResult,
            blocks: [.toolResult(callID: callID, name: "read_file", output: payload, isError: i == 1)]
        ))
    }

    let candidates = ContextCompactor.softMaskCandidates(in: messages)
    try expect(candidates.count == 4, "Expected 4 older candidates before tail of 8, got \(candidates.count)")
    try expect(candidates[1].index == 1 && candidates[1].callID == "call_1" && candidates[1].isError, "Candidate 1 metadata mismatch")
    try expect(candidates[1].argumentsPreview.contains("file_1.swift"), "Candidate 1 must resolve toolCall argumentsJSON")

    let masked = ContextCompactor.applySoftMasking(
        to: messages,
        estimatedTokens: 80_000,
        contextWindow: 100_000,
        force: false,
        preservedIndices: [1, 3]
    )

    var toolCallCount = 0
    var outputsByCall: [String: String] = [:]
    for msg in masked {
        for block in msg.blocks {
            switch block {
            case .toolCall: toolCallCount += 1
            case .toolResult(let callID, _, let output, _): outputsByCall[callID] = output
            default: break
            }
        }
    }
    try expect(toolCallCount == 12, "Soft masking must NEVER drop toolCall blocks")
    try expect(outputsByCall["call_0"]?.contains(ContextCompactor.softMaskMarker) == true, "Unpreserved index 0 must be masked")
    try expect(outputsByCall["call_1"]?.hasPrefix("RESULT_1_") == true && outputsByCall["call_1"]?.contains(ContextCompactor.softMaskMarker) == false, "Preserved index 1 must stay verbatim")
    try expect(outputsByCall["call_2"]?.contains(ContextCompactor.softMaskMarker) == true, "Unpreserved index 2 must be masked")
    try expect(outputsByCall["call_3"]?.hasPrefix("RESULT_3_") == true && outputsByCall["call_3"]?.contains(ContextCompactor.softMaskMarker) == false, "Preserved index 3 must stay verbatim")
    try expect(outputsByCall["call_4"]?.hasPrefix("RESULT_4_") == true, "Protected tail index 4 must stay verbatim")
    print("PASS: Suite 3 Feature A (ContextCompactor relevance-ranked soft masking)")
}

func runFeatureBSuite() throws {
    let slices = [
        ReviewDiffSlice(path: "a_docs.md", diffText: "diff --git a/a_docs.md b/a_docs.md\n" + String(repeating: "+doc\n", count: 40), churn: 40),
        ReviewDiffSlice(path: "b_auth.swift", diffText: "diff --git a/b_auth.swift b/b_auth.swift\n+guard verifyToken() else { throw AuthError.denied }\n", churn: 10),
        ReviewDiffSlice(path: "c_utils.swift", diffText: "diff --git a/c_utils.swift b/c_utils.swift\n" + String(repeating: "+util\n", count: 35), churn: 35),
    ]
    let prioritized = DecisionAssist.assemblePrioritizedPatch(
        slices: slices,
        riskScores: ["a_docs.md": 0.2, "b_auth.swift": 2.9, "c_utils.swift": 1.4],
        maxChars: 360
    )
    try expect(prioritized.prioritized, "Expected prioritized == true")
    try expect(prioritized.patch.contains("b_auth.swift"), "High-risk b_auth.swift must be kept inside maxChars")
    try expect(prioritized.patch.count <= 360, "Assembled patch must respect maxChars budget")
    try expect(prioritized.omittedPaths.contains("a_docs.md"), "Lowest-risk a_docs.md should be omitted first")
    try expect(prioritized.patch.contains("[Omitted"), "Omitted files footer expected")

    // Oversized highest-risk file must still be included (truncated) before packing smaller files.
    let oversizedTop = [
        ReviewDiffSlice(path: "critical_core.swift", diffText: "diff --git a/critical_core.swift b/critical_core.swift\n" + String(repeating: "+critical_change_line\n", count: 40), churn: 40),
        ReviewDiffSlice(path: "tiny_readme.md", diffText: "diff --git a/tiny_readme.md b/tiny_readme.md\n+note\n", churn: 1),
    ]
    let oversizedResult = DecisionAssist.assemblePrioritizedPatch(
        slices: oversizedTop,
        riskScores: ["critical_core.swift": 3.0, "tiny_readme.md": 0.1],
        maxChars: 360
    )
    try expect(oversizedResult.patch.contains("critical_core.swift"), "Oversized highest-risk file must NOT be omitted when a smaller file fits")
    try expect(oversizedResult.patch.contains("[truncated]"), "Oversized highest-risk file must include truncation marker")
    try expect(oversizedResult.patch.contains("tiny_readme.md"), "Remaining budget should pack smaller follow-up file")
    try expect(oversizedResult.patch.count <= 360, "Oversized prioritized patch must stay within maxChars")

    // Semantic audit high-bar filter (>= 0.85 prob AND >= 0.85 conf)
    let lowNoise = DecisionAssist.filterSemanticAuditFindings(answers: [
        "swallowed_errors": .noul(probability: 0.72, confidence: 0.72),
        "weakened_verification": .noul(probability: 0.84, confidence: 0.95),
        "scope_drift_or_shortcuts": .noul(probability: 0.92, confidence: 0.70),
    ])
    try expect(lowNoise.isEmpty, "Sub-threshold (<0.85) scores must produce zero alerts, got \(lowNoise)")

    let realAlerts = DecisionAssist.filterSemanticAuditFindings(answers: [
        "swallowed_errors": .noul(probability: 0.91, confidence: 0.91),
        "weakened_verification": .noul(probability: 0.86, confidence: 0.86),
        "missing_edge_handling": .noul(probability: 0.40, confidence: 0.60),
    ])
    try expect(realAlerts.count == 2, "Expected 2 high-confidence semantic alerts, got \(realAlerts.count)")
    print("PASS: Suite 4 Feature B (Diff risk prioritization + semantic audit filter)")
}

func runFeatureCSuite() throws {
    let clean = DecisionAssist.evaluateVisualAnswers([
        "blank_or_broken_render": .noul(probability: 0.02, confidence: 0.98),
        "clipping_or_overlap": .noul(probability: 0.05, confidence: 0.95),
        "low_contrast_or_unreadable": .noul(probability: 0.04, confidence: 0.96),
        "layout_spacing_defect": .noul(probability: 0.08, confidence: 0.92),
        "matches_task_intent": .noul(probability: 0.96, confidence: 0.96),
    ])
    try expect(clean.warnings.isEmpty && !clean.needsCloserInspection && clean.formattedNote == nil, "Clean visual check must stay silent")

    let uncertain = DecisionAssist.evaluateVisualAnswers([
        "blank_or_broken_render": .noul(probability: 0.05, confidence: 0.95),
        "clipping_or_overlap": .noul(probability: 0.62, confidence: 0.62),
        "low_contrast_or_unreadable": .noul(probability: 0.10, confidence: 0.90),
        "matches_task_intent": .noul(probability: 0.90, confidence: 0.90),
    ])
    try expect(uncertain.warnings.isEmpty && uncertain.needsCloserInspection && uncertain.formattedNote != nil, "Uncertain critical visual check must request closer inspection")

    let flagged = DecisionAssist.evaluateVisualAnswers([
        "blank_or_broken_render": .noul(probability: 0.05, confidence: 0.95),
        "low_contrast_or_unreadable": .noul(probability: 0.91, confidence: 0.91),
        "matches_task_intent": .noul(probability: 0.12, confidence: 0.88),
    ])
    try expect(flagged.warnings.count == 2 && flagged.formattedNote != nil, "High-confidence visual defects must emit warnings")
    print("PASS: Suite 5 Feature C (Multimodal visual rubric evaluation)")
}

@main
struct DecisionModelChecksMain {
    static func main() async throws {
        try runSecretMaskSuite()
        try await runDecisionClientSuite()
        try runFeatureASuite()
        try runFeatureBSuite()
        try runFeatureCSuite()
    }
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def check_static_invariants(
    app_settings: str,
    extensions_page: str,
    settings_view: str,
    experimental_page: str,
    xcstrings: dict,
) -> list[str]:
    failures: list[str] = []

    if not re.search(r"\bextensionsExperimentalEnabled\s*=\s*defaults\.bool\s*\(\s*forKey:\s*Key\.extensionsExperimentalEnabled\s*\)", app_settings):
        failures.append("AppSettings.swift: extensionsExperimentalEnabled must initialize default-OFF from defaults.bool(forKey:)")
    if not re.search(r"\bexperimentalDecisionModelEnabled\s*=\s*defaults\.bool\s*\(\s*forKey:\s*Key\.experimentalDecisionModelEnabled\s*\)", app_settings):
        failures.append("AppSettings.swift: experimentalDecisionModelEnabled must initialize default-OFF from defaults.bool(forKey:)")
    if not re.search(r"activeDecisionRuntimeConfig[\s\S]{0,300}!CaptureRun\.isEnabled[\s\S]{0,120}extensionsExperimentalEnabled[\s\S]{0,120}experimentalDecisionModelEnabled", app_settings):
        failures.append("AppSettings.swift: activeDecisionRuntimeConfig must gate on !CaptureRun.isEnabled, extensionsExperimentalEnabled, and experimentalDecisionModelEnabled")

    if "$settings.extensionsExperimentalEnabled" not in extensions_page:
        failures.append("ExtensionsSettingsPage.swift: missing $settings.extensionsExperimentalEnabled binding")
    if '"Experimental"' not in extensions_page:
        failures.append('ExtensionsSettingsPage.swift: missing "Experimental" row')

    if not re.search(r"\bcase\s+experimental\s+case\s+extensions\s+case\s+about\b", settings_view):
        failures.append("SettingsView.swift: case experimental must sit directly before case extensions and case about")
    if not re.search(r"\bcase\s+\.experimental\s*:[^\n]*\bextensionsExperimentalEnabled\b", settings_view):
        failures.append("SettingsView.swift: visiblePages must gate .experimental on extensionsExperimentalEnabled")
    if "ExperimentalSettingsPage()" not in settings_view:
        failures.append("SettingsView.swift: must render ExperimentalSettingsPage()")

    for required in ("Decision model", "Enable decision model", "What it helps with", "Risks to keep in mind"):
        if f'"{required}"' not in experimental_page:
            failures.append(f"ExperimentalSettingsPage.swift: missing {required!r}")
    for forbidden in ("DecisionLedger", "ledger.jsonl", "hydra_eval.py"):
        if forbidden in experimental_page:
            failures.append(f"ExperimentalSettingsPage.swift: must not expose debug artifact {forbidden!r}")

    strings = xcstrings.get("strings", {})
    for key in REQUIRED_ZH_HANS_KEYS:
        entry = strings.get(key)
        zh = (entry or {}).get("localizations", {}).get("zh-Hans", {}).get("stringUnit", {}).get("value", "")
        if not isinstance(zh, str) or not zh.strip():
            failures.append(f"Localizable.xcstrings: missing non-empty zh-Hans entry for {key!r}")

    return failures


def run_static_and_negative_controls() -> None:
    app_settings = (ROOT / "Tivano/App/AppSettings.swift").read_text(encoding="utf-8")
    extensions_page = (ROOT / "Tivano/App/Views/Settings/ExtensionsSettingsPage.swift").read_text(encoding="utf-8")
    settings_view = (ROOT / "Tivano/App/Views/Settings/SettingsView.swift").read_text(encoding="utf-8")
    experimental_page = (ROOT / "Tivano/App/Views/Settings/ExperimentalSettingsPage.swift").read_text(encoding="utf-8")
    xcstrings = json.loads((ROOT / "Tivano/Resources/Localizable.xcstrings").read_text(encoding="utf-8"))

    failures = check_static_invariants(app_settings, extensions_page, settings_view, experimental_page, xcstrings)
    if failures:
        fail("static invariants failed:\n  - " + "\n  - ".join(failures))

    # Negative controls: prove each guard fails loudly on regressions
    bad_default = app_settings.replace(
        "extensionsExperimentalEnabled = defaults.bool(forKey: Key.extensionsExperimentalEnabled)",
        "extensionsExperimentalEnabled = true",
        1,
    )
    if bad_default == app_settings or not check_static_invariants(bad_default, extensions_page, settings_view, experimental_page, xcstrings):
        fail("Negative control failed: did not catch default-ON extensionsExperimentalEnabled")

    bad_debug = experimental_page + '\nprivate let leaked = "DecisionLedger"\n'
    if not check_static_invariants(app_settings, extensions_page, settings_view, bad_debug, xcstrings):
        fail("Negative control failed: did not catch leaked DecisionLedger debug UI")

    bad_i18n = json.loads(json.dumps(xcstrings))
    bad_i18n["strings"].pop("Enable decision model", None)
    if not check_static_invariants(app_settings, extensions_page, settings_view, experimental_page, bad_i18n):
        fail("Negative control failed: did not catch missing zh-Hans localization")

    print("PASS: Suite 6 Settings, UI, i18n invariants + negative controls")


def run_swift_suites() -> None:
    sources = [ROOT / rel for rel in PRODUCTION_SOURCES]
    for src in sources:
        if not src.is_file():
            fail(f"missing required source file: {src.relative_to(ROOT)}")

    with tempfile.TemporaryDirectory(prefix="decision-model-checks-") as tmp:
        out = Path(tmp)
        harness = out / "Harness.swift"
        binary = out / "decision-checks"
        harness.write_text(SWIFT_SHIMS_AND_HARNESS, encoding="utf-8")

        cmd = [
            "xcrun", "swiftc",
            "-swift-version", "6",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-parse-as-library",
            "-j", "4",
            "-module-cache-path", str(out / "ModuleCache"),
            *[str(s) for s in sources],
            str(harness),
            "-o", str(binary),
        ]
        compiled = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}")

        env = os.environ.copy()
        env["HOME"] = str(out)
        env["TMPDIR"] = str(out) + "/"

        # Normal run
        normal = subprocess.run([str(binary)], cwd=out, env=env, capture_output=True, text=True, timeout=60)
        if normal.stdout:
            print(normal.stdout, end="")
        if normal.stderr:
            print(normal.stderr, end="", file=sys.stderr)
        if normal.returncode != 0:
            fail(f"decision-checks exited {normal.returncode}")

        # Isolated capture-run mode check
        iso = subprocess.run([str(binary), "--website-captures"], cwd=out, env=env, capture_output=True, text=True, timeout=60)
        if iso.returncode != 0:
            detail = (iso.stderr or iso.stdout).strip()
            fail(f"decision-checks --website-captures exited {iso.returncode}:\n{detail[-2000:]}")
        print("PASS: CaptureRun.isIsolated fail-closed check")


def main() -> int:
    run_static_and_negative_controls()
    run_swift_suites()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
