#!/usr/bin/env python3
"""Offline checks for Tivano Code wire transports, WireCompat payloads, SSE streaming, and RetryPolicy.

Compiles the real Swift transport sources with `xcrun swiftc -swift-version 6 -parse-as-library`
in a temporary directory and exercises `OpenAIChatTransport`, `AnthropicMessagesTransport`,
`WireErrorClassifier`, and `RetryPolicy` against an in-process `127.0.0.1:0` loopback HTTP
server. Never touches external networks, Keychain, or user data.
"""
from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

SOURCES = [
    ROOT / "Tivano/Core/Support/Coding.swift",
    ROOT / "Tivano/Core/Support/JSONValue.swift",
    ROOT / "Tivano/Core/Support/SSEByteFramer.swift",
    ROOT / "Tivano/Core/Models/BYOKConfig.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AgentMessage.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/MessageTransformer.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/WireTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/OpenAIChatTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AnthropicMessagesTransport.swift",
]


class ServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.attempts = {}
        self.requests = {}

    def record(self, path: str, method: str, headers: dict, body_json) -> int:
        with self.lock:
            attempt = self.attempts.get(path, 0) + 1
            self.attempts[path] = attempt
            self.requests.setdefault(path, []).append(
                {
                    "method": method,
                    "path": path,
                    "headers": headers,
                    "body": body_json,
                    "attempt": attempt,
                }
            )
            return attempt


def sse_data_line(obj: dict) -> bytes:
    return ("data: " + json.dumps(obj, separators=(",", ":")) + "\n\n").encode("utf-8")


def anthropic_sse_event(event_type: str, obj: dict) -> bytes:
    return (
        f"event: {event_type}\n"
        + "data: "
        + json.dumps(obj, separators=(",", ":"))
        + "\n\n"
    ).encode("utf-8")


def split_chunks(raw: bytes, cut_points: tuple) -> list:
    chunks = []
    start = 0
    for cut in cut_points:
        if start < cut < len(raw):
            chunks.append(raw[start:cut])
            start = cut
    if start < len(raw):
        chunks.append(raw[start:])
    return chunks


def make_handler(state: ServerState):
    class LoopbackHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def _send_json(self, status: int, payload: dict, extra_headers=None) -> None:
            data = json.dumps(payload, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            if extra_headers:
                for key, value in extra_headers.items():
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            try:
                self.wfile.write(data)
                self.wfile.flush()
            except BrokenPipeError:
                pass

        def _send_sse(self, chunks: list) -> None:
            total = sum(len(chunk) for chunk in chunks)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(total))
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            try:
                for chunk in chunks:
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except BrokenPipeError:
                pass

        def do_POST(self) -> None:
            content_length = int(self.headers.get("Content-Length") or "0")
            raw_body = self.rfile.read(content_length) if content_length > 0 else b""
            body_json = json.loads(raw_body.decode("utf-8")) if raw_body else None
            headers = {key.lower(): value for key, value in self.headers.items()}
            attempt = state.record(self.path, "POST", headers, body_json)

            if self.path == "/openai-o3/chat/completions":
                # Stream reasoning_content, text content, interleaved multi-chunk tool_calls
                # across two indices, cached_tokens usage, and finish_reason=tool_calls.
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"reasoning_content": "Plan "}}]}),
                        sse_data_line({"choices": [{"delta": {"reasoning_content": "step 1"}}]}),
                        sse_data_line({"choices": [{"delta": {"content": "Checking "}}]}),
                        sse_data_line({"choices": [{"delta": {"content": "files."}}]}),
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_alpha",
                                                    "type": "function",
                                                    "function": {
                                                        "name": "read_file",
                                                        "arguments": '{"path":',
                                                    },
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 1,
                                                    "id": "call_beta",
                                                    "type": "function",
                                                    "function": {
                                                        "name": "list_files",
                                                        "arguments": '{"recursive":',
                                                    },
                                                },
                                                {
                                                    "index": 0,
                                                    "function": {"arguments": '"README.md"}'},
                                                },
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 1,
                                                    "function": {"arguments": "true}"},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        sse_data_line(
                            {
                                "choices": [],
                                "usage": {
                                    "prompt_tokens": 1200,
                                    "completion_tokens": 340,
                                    "prompt_tokens_details": {"cached_tokens": 900},
                                },
                            }
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                # Split across mid-line boundaries to exercise chunked SSE framing too.
                self._send_sse(split_chunks(body, (29, 117, 263, 419, 577)))
                return

            if self.path == "/openai-deepseek/chat/completions":
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"reasoning_content": "DeepSeek "}}]}),
                        sse_data_line({"choices": [{"delta": {"reasoning": "chain"}}]}),
                        sse_data_line({"choices": [{"delta": {"content": "Ready."}}]}),
                        sse_data_line(
                            {
                                "choices": [{"delta": {}, "finish_reason": "stop"}],
                                "usage": {
                                    "prompt_tokens": 600,
                                    "completion_tokens": 55,
                                    "prompt_cache_hit_tokens": 420,
                                },
                            }
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (37, 131)))
                return

            if self.path == "/openai-zai/chat/completions":
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"reasoning": "GLM reasoning"}}]}),
                        sse_data_line({"choices": [{"delta": {"content": "Z.ai ok."}}]}),
                        sse_data_line(
                            {
                                "choices": [{"delta": {}, "finish_reason": "stop"}],
                                "usage": {
                                    "prompt_tokens": 500,
                                    "completion_tokens": 40,
                                    "prompt_cache_hit_tokens": 350,
                                },
                            }
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (41, 149)))
                return

            if self.path == "/anthropic/v1/messages":
                body = b"".join(
                    [
                        anthropic_sse_event(
                            "message_start",
                            {
                                "type": "message_start",
                                "message": {
                                    "id": "msg_test_1",
                                    "usage": {
                                        "input_tokens": 100,
                                        "cache_creation_input_tokens": 250,
                                        "cache_read_input_tokens": 650,
                                        "output_tokens": 1,
                                    },
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_start",
                            {
                                "type": "content_block_start",
                                "index": 0,
                                "content_block": {"type": "thinking", "thinking": ""},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 0,
                                "delta": {"type": "thinking_delta", "thinking": "First "},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 0,
                                "delta": {"type": "thinking_delta", "thinking": "thought."},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 0,
                                "delta": {"type": "signature_delta", "signature": "sig_part_1"},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 0,
                                "delta": {"type": "signature_delta", "signature": "_part_2"},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_stop",
                            {"type": "content_block_stop", "index": 0},
                        ),
                        anthropic_sse_event(
                            "content_block_start",
                            {
                                "type": "content_block_start",
                                "index": 1,
                                "content_block": {
                                    "type": "redacted_thinking",
                                    "data": "opaque_redacted_payload_xyz",
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_stop",
                            {"type": "content_block_stop", "index": 1},
                        ),
                        anthropic_sse_event(
                            "content_block_start",
                            {
                                "type": "content_block_start",
                                "index": 2,
                                "content_block": {"type": "text", "text": ""},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 2,
                                "delta": {"type": "text_delta", "text": "Applying "},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 2,
                                "delta": {"type": "text_delta", "text": "edit."},
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_stop",
                            {"type": "content_block_stop", "index": 2},
                        ),
                        anthropic_sse_event(
                            "content_block_start",
                            {
                                "type": "content_block_start",
                                "index": 3,
                                "content_block": {
                                    "type": "tool_use",
                                    "id": "toolu_01abc",
                                    "name": "write_file",
                                    "input": {},
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 3,
                                "delta": {
                                    "type": "input_json_delta",
                                    "partial_json": '{"path":"a.txt",',
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 3,
                                "delta": {
                                    "type": "input_json_delta",
                                    "partial_json": '"content":"hello"}',
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_stop",
                            {"type": "content_block_stop", "index": 3},
                        ),
                        anthropic_sse_event(
                            "message_delta",
                            {
                                "type": "message_delta",
                                "delta": {"stop_reason": "tool_use"},
                                "usage": {"output_tokens": 88},
                            },
                        ),
                        anthropic_sse_event("message_stop", {"type": "message_stop"}),
                    ]
                )
                self._send_sse(split_chunks(body, (53, 199, 401, 683, 997)))
                return

            if self.path == "/retry-429/chat/completions":
                if attempt == 1:
                    self._send_json(
                        429,
                        {"error": {"message": "Rate limit reached, retry soon"}},
                        extra_headers={"Retry-After": "0"},
                    )
                    return
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"content": "recovered-429"}, "finish_reason": "stop"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse([body])
                return

            if self.path == "/retry-503/chat/completions":
                if attempt == 1:
                    self._send_json(503, {"error": {"message": "Temporarily unavailable"}})
                    return
                if attempt == 2:
                    self._send_json(503, {"error": {"message": "Server overloaded"}})
                    return
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"content": "recovered-503"}, "finish_reason": "stop"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse([body])
                return

            if self.path == "/fail-401/chat/completions":
                self._send_json(401, {"error": {"message": "Invalid API key"}})
                return

            if self.path == "/fail-zai-1308/chat/completions":
                self._send_json(
                    429,
                    {"error": {"code": "1308", "message": "Weekly quota reached"}},
                    extra_headers={"Retry-After": "0"},
                )
                return

            if self.path == "/fail-zai-1311/chat/completions":
                self._send_json(
                    429,
                    {"error": {"code": "1311", "message": "Model tier quota exceeded"}},
                )
                return

            if self.path == "/fail-context-400/chat/completions":
                self._send_json(
                    400,
                    {
                        "error": {
                            "code": "context_length_exceeded",
                            "message": "This model's maximum context length is 128000 tokens.",
                        }
                    },
                )
                return

            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

    return LoopbackHandler


SWIFT_HARNESS = r'''import Foundation

enum ProviderError: LocalizedError, Sendable {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct CheckFailure: Error, CustomStringConvertible {
    var description: String
    init(_ message: String) { self.description = message }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw CheckFailure(message)
    }
}

struct CollectedStream {
    var text = ""
    var thinking = ""
    var signature = ""
    var redactedThinking: [String] = []
    var toolCalls: [WirePendingToolCall] = []
    var usage: WireUsage?
    var stopReason: String?
    var completedCount = 0
}

func collectStream(_ stream: AsyncThrowingStream<WireStreamEvent, Error>) async throws -> CollectedStream {
    var collected = CollectedStream()
    for try await event in stream {
        switch event {
        case .textDelta(let delta):
            collected.text += delta
        case .thinkingDelta(let delta):
            collected.thinking += delta
        case .signatureDelta(let delta):
            collected.signature += delta
        case .redactedThinking(let data):
            collected.redactedThinking.append(data)
        case .toolCallCompleted(let call):
            collected.toolCalls.append(call)
        case .usage(let usage):
            collected.usage = usage
        case .completed(let reason):
            collected.stopReason = reason
            collected.completedCount += 1
        }
    }
    return collected
}

func runOpenAIChecks(baseURL: String) async throws {
    let fastRetry = RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.05)
    let transport = OpenAIChatTransport(retryPolicy: fastRetry)
    let sampleTools: [WireToolDefinition] = [
        WireToolDefinition(
            name: "read_file",
            description: "Read a file",
            inputSchema: [
                "type": "object",
                "properties": ["path": ["type": "string"]],
                "required": ["path"],
            ]
        ),
        WireToolDefinition(
            name: "list_files",
            description: "List files",
            inputSchema: [
                "type": "object",
                "properties": ["recursive": ["type": "boolean"]],
            ]
        ),
    ]

    // 1. OpenAI reasoning profile: max_completion_tokens + developer role + reasoning_effort
    let o3Compat = WireCompat(
        maxTokensField: .maxCompletionTokens,
        systemRole: .developer,
        supportsStreamUsage: true,
        thinkingFormat: .openAIReasoningEffort,
        reasoningReplay: .none,
        supportsToolStream: false,
        supportsPromptCache: true,
        requiresStrictToolOrdering: false,
        supportsParallelToolCalls: true,
        extraHeaders: ["X-Check-Profile": "openai-o3"]
    )
    let o3Request = WireRequest(
        baseURL: "\(baseURL)/openai-o3",
        apiKey: "sk-oai-test",
        model: ModelSpec(id: "o3-test", name: "o3 Test", maxOutputTokens: 4096),
        systemPrompt: "You are concise.",
        messages: [
            AgentMessage(role: .user, blocks: [.text("Inspect the repo.")]),
        ],
        tools: sampleTools,
        effort: "extra-high",
        compat: o3Compat
    )
    let o3Stream = try await collectStream(transport.stream(o3Request))
    try expect(o3Stream.thinking == "Plan step 1", "OpenAI thinkingDelta mismatch: \(o3Stream.thinking)")
    try expect(o3Stream.text == "Checking files.", "OpenAI textDelta mismatch: \(o3Stream.text)")
    try expect(o3Stream.toolCalls.count == 2, "Expected 2 assembled tool calls, got \(o3Stream.toolCalls.count)")
    try expect(
        o3Stream.toolCalls[0] == WirePendingToolCall(id: "call_alpha", name: "read_file", argumentsJSON: "{\"path\":\"README.md\"}"),
        "Tool call 0 mismatch: \(o3Stream.toolCalls[0])"
    )
    try expect(
        o3Stream.toolCalls[1] == WirePendingToolCall(id: "call_beta", name: "list_files", argumentsJSON: "{\"recursive\":true}"),
        "Tool call 1 mismatch: \(o3Stream.toolCalls[1])"
    )
    try expect(
        o3Stream.usage == WireUsage(inputTokens: 1200, outputTokens: 340, cachedInputTokens: 900),
        "OpenAI cached_tokens usage mismatch: \(String(describing: o3Stream.usage))"
    )
    try expect(o3Stream.stopReason == "tool_calls" && o3Stream.completedCount == 1, "OpenAI stopReason mismatch: \(String(describing: o3Stream.stopReason))")

    // 2. DeepSeek profile: max_tokens + system role + thinking object + reasoning_content replay
    let deepseekCompat = WireCompat(
        maxTokensField: .maxTokens,
        systemRole: .system,
        supportsStreamUsage: true,
        thinkingFormat: .deepseek,
        reasoningReplay: .reasoningContent,
        supportsToolStream: false,
        supportsPromptCache: true,
        requiresStrictToolOrdering: false,
        supportsParallelToolCalls: false
    )
    let deepseekRequest = WireRequest(
        baseURL: "\(baseURL)/openai-deepseek",
        apiKey: "sk-ds-test",
        model: ModelSpec(id: "deepseek-reasoner", name: "DeepSeek", maxOutputTokens: 8192),
        systemPrompt: "Be thorough.",
        messages: [
            AgentMessage(role: .user, blocks: [.text("First")]),
            AgentMessage(role: .assistant, blocks: [
                .thinking(text: "prior ds thought", signature: nil, redactedData: nil),
                .text("Acknowledged."),
            ]),
            AgentMessage(role: .user, blocks: [.text("Continue")]),
        ],
        tools: sampleTools,
        effort: "medium",
        compat: deepseekCompat
    )
    let dsStream = try await collectStream(transport.stream(deepseekRequest))
    try expect(dsStream.thinking == "DeepSeek chain", "DeepSeek reasoning_content+reasoning mismatch: \(dsStream.thinking)")
    try expect(dsStream.text == "Ready.", "DeepSeek text mismatch: \(dsStream.text)")
    try expect(
        dsStream.usage == WireUsage(inputTokens: 600, outputTokens: 55, cachedInputTokens: 420),
        "DeepSeek prompt_cache_hit_tokens usage mismatch: \(String(describing: dsStream.usage))"
    )
    try expect(dsStream.stopReason == "stop", "DeepSeek stopReason mismatch: \(String(describing: dsStream.stopReason))")

    // 3. Z.ai profile: thinking {type: enabled, clear_thinking: false} + reasoning replay + tool_stream
    let zaiCompat = WireCompat(
        maxTokensField: .maxTokens,
        systemRole: .system,
        supportsStreamUsage: true,
        thinkingFormat: .zai,
        reasoningReplay: .reasoning,
        supportsToolStream: true,
        supportsPromptCache: true
    )
    let zaiRequest = WireRequest(
        baseURL: "\(baseURL)/openai-zai",
        apiKey: "sk-zai-test",
        model: ModelSpec(id: "glm-5.3", name: "GLM 5.3", maxOutputTokens: 16384),
        systemPrompt: "Z.ai system.",
        messages: [
            AgentMessage(role: .user, blocks: [.text("Start")]),
            AgentMessage(role: .assistant, blocks: [
                .thinking(text: "prior zai thought", signature: nil, redactedData: nil),
                .text("On it."),
            ]),
            AgentMessage(role: .user, blocks: [.text("Finish")]),
        ],
        tools: sampleTools,
        effort: "xhigh",
        compat: zaiCompat
    )
    let zaiStream = try await collectStream(transport.stream(zaiRequest))
    try expect(zaiStream.thinking == "GLM reasoning", "Z.ai reasoning delta mismatch: \(zaiStream.thinking)")
    try expect(zaiStream.text == "Z.ai ok.", "Z.ai text mismatch: \(zaiStream.text)")
    try expect(
        zaiStream.usage == WireUsage(inputTokens: 500, outputTokens: 40, cachedInputTokens: 350),
        "Z.ai usage mismatch: \(String(describing: zaiStream.usage))"
    )
    try expect(zaiStream.stopReason == "stop", "Z.ai stopReason mismatch: \(String(describing: zaiStream.stopReason))")

    // 4. Direct payload assertions for .omit maxTokensField and explicit effort="off"
    var omitCompat = deepseekCompat
    omitCompat.maxTokensField = .omit
    let disabledPayload = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "\(baseURL)/unused",
        apiKey: "",
        model: ModelSpec(id: "deepseek-reasoner", name: "DeepSeek", maxOutputTokens: 8192),
        systemPrompt: "",
        messages: [AgentMessage(role: .user, blocks: [.text("hi")])],
        tools: [],
        effort: "off",
        compat: omitCompat
    ))
    try expect(disabledPayload["max_tokens"] == nil && disabledPayload["max_completion_tokens"] == nil, "Expected .omit maxTokensField to omit token cap")
    try expect(disabledPayload["thinking"]?["type"]?.string == "disabled", "Expected effort=off to disable deepseek thinking")
    try expect(disabledPayload["reasoning_effort"] == nil, "Expected effort=off to omit reasoning_effort")

    print("PASS: OpenAIChatTransport WireCompat payloads, SSE deltas, multi-chunk tool_calls, usage, and stopReason")
}

func runAnthropicChecks(baseURL: String) async throws {
    let fastRetry = RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.05)
    let transport = AnthropicMessagesTransport(retryPolicy: fastRetry)
    let tools: [WireToolDefinition] = [
        WireToolDefinition(
            name: "read_file",
            description: "Read a file",
            inputSchema: ["type": "object", "properties": ["path": ["type": "string"]]]
        ),
        WireToolDefinition(
            name: "write_file",
            description: "Write a file",
            inputSchema: ["type": "object", "properties": ["path": ["type": "string"], "content": ["type": "string"]]]
        ),
    ]
    let compat = WireCompat(
        maxTokensField: .maxTokens,
        systemRole: .system,
        supportsStreamUsage: true,
        thinkingFormat: .anthropic,
        reasoningReplay: .anthropicSignature,
        supportsToolStream: false,
        supportsPromptCache: true,
        requiresStrictToolOrdering: true
    )
    let request = WireRequest(
        baseURL: "\(baseURL)/anthropic",
        apiKey: "sk-ant-test-key",
        model: ModelSpec(id: "claude-sonnet-4-6", name: "Claude Sonnet", maxOutputTokens: 16384),
        systemPrompt: "You are a careful coding assistant.",
        messages: [
            AgentMessage(role: .user, blocks: [.text("Turn 1 prompt")]),
            AgentMessage(role: .assistant, blocks: [
                .thinking(text: "Signed prior thought", signature: "sig_prev", redactedData: nil),
                .text("Turn 1 answer"),
            ]),
            AgentMessage(role: .user, blocks: [.text("Turn 2 prompt")]),
        ],
        tools: tools,
        effort: "medium",
        compat: compat
    )

    let collected = try await collectStream(transport.stream(request))
    try expect(collected.thinking == "First thought.", "Anthropic thinking_delta mismatch: \(collected.thinking)")
    try expect(collected.signature == "sig_part_1_part_2", "Anthropic signature_delta mismatch: \(collected.signature)")
    try expect(
        collected.redactedThinking == ["opaque_redacted_payload_xyz"],
        "Anthropic redacted_thinking mismatch: \(collected.redactedThinking)"
    )
    try expect(collected.text == "Applying edit.", "Anthropic text_delta mismatch: \(collected.text)")
    try expect(collected.toolCalls.count == 1, "Expected 1 Anthropic tool_use, got \(collected.toolCalls.count)")
    try expect(
        collected.toolCalls[0] == WirePendingToolCall(
            id: "toolu_01abc",
            name: "write_file",
            argumentsJSON: "{\"path\":\"a.txt\",\"content\":\"hello\"}"
        ),
        "Anthropic tool_use assembly mismatch: \(collected.toolCalls[0])"
    )
    try expect(
        collected.usage == WireUsage(inputTokens: 1000, outputTokens: 88, cachedInputTokens: 650),
        "Anthropic normalized usage mismatch (expected 100+250+650=1000 input, 88 output, 650 cached): \(String(describing: collected.usage))"
    )
    try expect(collected.stopReason == "tool_use" && collected.completedCount == 1, "Anthropic stopReason mismatch: \(String(describing: collected.stopReason))")

    // Verify pre-turn cache breakpoint skips thinking-only pre-turn message and steps back to the earlier user message.
    let thinkingOnlyPayload = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "\(baseURL)/anthropic",
        apiKey: "sk-ant-test-key",
        model: ModelSpec(id: "claude-sonnet-4-6", name: "Claude Sonnet", maxOutputTokens: 8192),
        systemPrompt: "System",
        messages: [
            AgentMessage(role: .user, blocks: [.text("Earlier user message")]),
            AgentMessage(role: .assistant, blocks: [.thinking(text: "Only thinking", signature: "sig_only", redactedData: nil)]),
            AgentMessage(role: .user, blocks: [.text("Latest user message")]),
        ],
        tools: [],
        effort: "low",
        compat: compat
    ))
    let msgs = thinkingOnlyPayload["messages"]?.array ?? []
    try expect(msgs.count == 3, "Expected 3 wire messages")
    try expect(
        msgs[0]["content"]?[0]?["cache_control"]?["type"]?.string == "ephemeral",
        "Expected pre-turn cache breakpoint to step back over thinking-only message"
    )
    try expect(
        msgs[1]["content"]?[0]?["cache_control"] == nil,
        "Thinking block must never receive cache_control"
    )

    print("PASS: AnthropicMessagesTransport headers, cache breakpoints, SSE thinking/signature/redacted/tool_use, and normalized usage")
}

func runRetryAndErrorChecks(baseURL: String) async throws {
    let fastRetry = RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.05)
    let transport = OpenAIChatTransport(retryPolicy: fastRetry)
    let model = ModelSpec(id: "retry-test", name: "Retry Test", maxOutputTokens: 1024)
    let compat = WireCompat()

    func makeRequest(_ route: String) -> WireRequest {
        WireRequest(
            baseURL: "\(baseURL)\(route)",
            apiKey: "sk-retry",
            model: model,
            systemPrompt: "",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: nil,
            compat: compat
        )
    }

    // 1. Transient HTTP 429 (with Retry-After: 0) retries and succeeds
    let recovered429 = try await collectStream(transport.stream(makeRequest("/retry-429")))
    try expect(recovered429.text == "recovered-429", "Expected HTTP 429 retry to succeed, got \(recovered429.text)")

    // 2. Transient HTTP 503 (plain + overloaded) retries and succeeds
    let recovered503 = try await collectStream(transport.stream(makeRequest("/retry-503")))
    try expect(recovered503.text == "recovered-503", "Expected HTTP 503 retry to succeed, got \(recovered503.text)")

    // 3. HTTP 401 -> WireError.authFailed immediately without retrying
    do {
        _ = try await collectStream(transport.stream(makeRequest("/fail-401")))
        throw CheckFailure("Expected HTTP 401 to throw authFailed")
    } catch let error as WireError {
        guard case .authFailed(let statusCode, let message) = error else {
            throw CheckFailure("Expected .authFailed for HTTP 401, got \(error)")
        }
        try expect(statusCode == 401 && message.contains("Invalid API key"), "Unexpected authFailed payload: \(statusCode) \(message)")
        try expect(!RetryPolicy.default.isRetryable(error), "authFailed must not be retryable")
    }

    // 4. Z.ai business quota HTTP 429 ("1308") -> non-retryable, fails immediately
    do {
        _ = try await collectStream(transport.stream(makeRequest("/fail-zai-1308")))
        throw CheckFailure("Expected Z.ai 1308 HTTP 429 to fail")
    } catch let error as WireError {
        guard case .rateLimited(let retryAfter, let statusCode, let rawBody) = error else {
            throw CheckFailure("Expected .rateLimited for Z.ai 1308, got \(error)")
        }
        try expect(statusCode == 429 && retryAfter == 0, "Unexpected Z.ai 1308 rateLimited metadata: status=\(statusCode) retryAfter=\(String(describing: retryAfter))")
        try expect(rawBody.contains("1308"), "Expected rawBody to retain 1308 code")
        try expect(!RetryPolicy.default.isRetryable(error), "Z.ai 1308 quota error must not be retryable")
    }

    // 5. Z.ai business quota HTTP 429 ("1311") -> non-retryable, fails immediately
    do {
        _ = try await collectStream(transport.stream(makeRequest("/fail-zai-1311")))
        throw CheckFailure("Expected Z.ai 1311 HTTP 429 to fail")
    } catch let error as WireError {
        guard case .rateLimited(_, let statusCode, let rawBody) = error else {
            throw CheckFailure("Expected .rateLimited for Z.ai 1311, got \(error)")
        }
        try expect(statusCode == 429 && rawBody.contains("1311"), "Unexpected Z.ai 1311 error: \(statusCode) \(rawBody)")
        try expect(!RetryPolicy.default.isRetryable(error), "Z.ai 1311 quota error must not be retryable")
    }

    // 6. Context-length HTTP 400 -> WireError.contextLengthExceeded, fails immediately
    do {
        _ = try await collectStream(transport.stream(makeRequest("/fail-context-400")))
        throw CheckFailure("Expected context-length HTTP 400 to throw contextLengthExceeded")
    } catch let error as WireError {
        guard case .contextLengthExceeded(let message) = error else {
            throw CheckFailure("Expected .contextLengthExceeded for HTTP 400, got \(error)")
        }
        try expect(message.lowercased().contains("maximum context length"), "Unexpected contextLengthExceeded message: \(message)")
        try expect(!RetryPolicy.default.isRetryable(error), "contextLengthExceeded must not be retryable")
    }

    // 7. Direct RetryPolicy.parseRetryAfter check
    try expect(RetryPolicy.parseRetryAfter("0") == 0, "Expected Retry-After: 0 to parse as 0")
    try expect(RetryPolicy.parseRetryAfter("5") == 5, "Expected Retry-After: 5 to parse as 5")

    // 8. WireTransports registry sanity
    _ = try WireTransports.transport(for: .openAIChat)
    _ = try WireTransports.transport(for: .anthropicMessages)
    do {
        _ = try WireTransports.transport(for: .openAIResponses)
        throw CheckFailure("Expected .openAIResponses to throw unsupported error")
    } catch is ProviderError {}

    print("PASS: RetryPolicy retries transient 429/503 and fails immediately on 401, Z.ai 1308/1311, and context-length 400")
}

func runTruncatedStreamChecks() async throws {
    // 1. OpenAI SSE stream ending before [DONE] must fail and never emit accumulated tool calls.
    let openAILines = """
    data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_trunc","function":{"name":"write_file","arguments":"{\\"path\\":\\"a.txt\\",\\"content\\":\\"hi\\"}"}}]}}]}

    """
    let (openAISteam, openAICont) = AsyncThrowingStream<WireStreamEvent, Error>.makeStream()
    let openAICoalescer = StreamCoalescer(continuation: openAICont)
    let openAIChunks = AsyncThrowingStream<Data, Error> { cont in
        cont.yield(Data(openAILines.utf8))
        cont.finish()
    }
    Task {
        try? await OpenAIChatTransport.drainSSE(chunks: openAIChunks, into: openAICoalescer)
    }
    var openAITools = 0
    var openAIFailed = false
    do {
        for try await event in openAISteam {
            if case .toolCallCompleted = event { openAITools += 1 }
        }
    } catch {
        openAIFailed = true
    }
    try expect(openAIFailed && openAITools == 0, "Truncated OpenAI SSE stream before [DONE] must fail and dispatch 0 tool calls")

    // 2. Anthropic SSE stream ending before message_stop must fail and never emit tool_use blocks.
    let anthropicLines = """
    event: message_start
    data: {"type":"message_start","message":{"usage":{"input_tokens":10,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"write_file","input":{}}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\":\\"a.txt\\"}"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    """
    let (anthStream, anthCont) = AsyncThrowingStream<WireStreamEvent, Error>.makeStream()
    let anthCoalescer = StreamCoalescer(continuation: anthCont)
    let anthChunks = AsyncThrowingStream<Data, Error> { cont in
        cont.yield(Data(anthropicLines.utf8))
        cont.finish()
    }
    Task {
        try? await AnthropicMessagesTransport.drainSSE(chunks: anthChunks, into: anthCoalescer)
    }
    var anthTools = 0
    var anthFailed = false
    do {
        for try await event in anthStream {
            if case .toolCallCompleted = event { anthTools += 1 }
        }
    } catch {
        anthFailed = true
    }
    try expect(anthFailed && anthTools == 0, "Truncated Anthropic SSE stream before message_stop must fail and dispatch 0 tool calls")
}

@main
struct Checks {
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let baseURL = arguments.first, !baseURL.isEmpty else {
            throw CheckFailure("Missing loopback baseURL argument")
        }
        try await runOpenAIChecks(baseURL: baseURL)
        try await runAnthropicChecks(baseURL: baseURL)
        try await runRetryAndErrorChecks(baseURL: baseURL)
        try await runTruncatedStreamChecks()
    }
}
'''


def assert_eq(actual, expected, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def verify_server_observations(state: ServerState) -> None:
    # 1. OpenAI o3 profile request verification
    o3_reqs = state.requests.get("/openai-o3/chat/completions", [])
    assert_eq(len(o3_reqs), 1, "openai-o3 attempt count")
    o3_headers = o3_reqs[0]["headers"]
    o3_body = o3_reqs[0]["body"]
    assert_eq(o3_headers.get("authorization"), "Bearer sk-oai-test", "openai-o3 authorization")
    assert_eq(o3_headers.get("x-check-profile"), "openai-o3", "openai-o3 extra header")
    assert_eq(o3_body.get("model"), "o3-test", "openai-o3 model")
    assert_eq(o3_body.get("stream"), True, "openai-o3 stream")
    assert_eq(o3_body.get("stream_options"), {"include_usage": True}, "openai-o3 stream_options")
    assert_eq(o3_body.get("max_completion_tokens"), 4096, "openai-o3 max_completion_tokens")
    assert_eq("max_tokens" in o3_body, False, "openai-o3 must omit max_tokens")
    assert_eq(o3_body["messages"][0], {"role": "developer", "content": "You are concise."}, "openai-o3 developer system role")
    assert_eq(o3_body.get("reasoning_effort"), "xhigh", "openai-o3 reasoning_effort")
    assert_eq("thinking" in o3_body, False, "openai-o3 must omit thinking object")
    assert_eq(o3_body.get("tool_choice"), "auto", "openai-o3 tool_choice")
    assert_eq(len(o3_body.get("tools", [])), 2, "openai-o3 tools count")

    # 2. DeepSeek profile request verification
    ds_reqs = state.requests.get("/openai-deepseek/chat/completions", [])
    assert_eq(len(ds_reqs), 1, "openai-deepseek attempt count")
    ds_body = ds_reqs[0]["body"]
    assert_eq(ds_body.get("max_tokens"), 8192, "deepseek max_tokens")
    assert_eq("max_completion_tokens" in ds_body, False, "deepseek must omit max_completion_tokens")
    assert_eq(ds_body["messages"][0], {"role": "system", "content": "Be thorough."}, "deepseek system role")
    assert_eq(ds_body.get("thinking"), {"type": "enabled"}, "deepseek thinking object")
    assert_eq(ds_body.get("reasoning_effort"), "high", "deepseek mapped reasoning_effort")
    assert_eq(ds_body.get("parallel_tool_calls"), False, "deepseek parallel_tool_calls")
    assert_eq(ds_body["messages"][2].get("reasoning_content"), "prior ds thought", "deepseek reasoning_content replay")

    # 3. Z.ai profile request verification
    zai_reqs = state.requests.get("/openai-zai/chat/completions", [])
    assert_eq(len(zai_reqs), 1, "openai-zai attempt count")
    zai_body = zai_reqs[0]["body"]
    assert_eq(zai_body.get("max_tokens"), 16384, "zai max_tokens")
    assert_eq("max_completion_tokens" in zai_body, False, "zai must omit max_completion_tokens")
    assert_eq(zai_body["messages"][0], {"role": "system", "content": "Z.ai system."}, "zai system role")
    assert_eq(
        zai_body.get("thinking"),
        {"type": "enabled", "clear_thinking": False},
        "zai thinking object",
    )
    assert_eq(zai_body.get("reasoning_effort"), "max", "zai mapped reasoning_effort")
    assert_eq(zai_body.get("tool_stream"), True, "zai tool_stream")
    assert_eq(zai_body["messages"][2].get("reasoning"), "prior zai thought", "zai reasoning replay")

    # 4. Anthropic request headers + 3 ephemeral cache_control breakpoints + thinking budget
    ant_reqs = state.requests.get("/anthropic/v1/messages", [])
    assert_eq(len(ant_reqs), 1, "anthropic attempt count")
    ant_headers = ant_reqs[0]["headers"]
    ant_body = ant_reqs[0]["body"]
    assert_eq(ant_headers.get("x-api-key"), "sk-ant-test-key", "anthropic x-api-key header")
    assert_eq(ant_headers.get("anthropic-version"), "2023-06-01", "anthropic-version header")
    assert_eq(ant_body.get("max_tokens"), 16384, "anthropic max_tokens")
    assert_eq(ant_body.get("thinking"), {"type": "enabled", "budget_tokens": 8192}, "anthropic thinking budget")

    # Breakpoint 1: system prompt block
    assert_eq(
        ant_body.get("system"),
        [
            {
                "type": "text",
                "text": "You are a careful coding assistant.",
                "cache_control": {"type": "ephemeral"},
            }
        ],
        "anthropic system cache_control breakpoint",
    )

    # Breakpoint 2: last tool only
    ant_tools = ant_body.get("tools", [])
    assert_eq(len(ant_tools), 2, "anthropic tools count")
    assert_eq("cache_control" in ant_tools[0], False, "anthropic first tool must not have cache_control")
    assert_eq(
        ant_tools[1].get("cache_control"),
        {"type": "ephemeral"},
        "anthropic last tool cache_control breakpoint",
    )

    # Breakpoint 3: last non-thinking block on last pre-turn message (messages[-2])
    ant_messages = ant_body.get("messages", [])
    assert_eq(len(ant_messages), 3, "anthropic messages count")
    pre_turn_blocks = ant_messages[1]["content"]
    assert_eq(pre_turn_blocks[0].get("type"), "thinking", "anthropic pre-turn thinking block")
    assert_eq("cache_control" in pre_turn_blocks[0], False, "anthropic thinking block must not have cache_control")
    assert_eq(pre_turn_blocks[1].get("type"), "text", "anthropic pre-turn tail text block")
    assert_eq(
        pre_turn_blocks[1].get("cache_control"),
        {"type": "ephemeral"},
        "anthropic pre-turn tail message cache_control breakpoint",
    )
    assert_eq(
        "cache_control" in ant_messages[2]["content"][0],
        False,
        "anthropic current-turn user block should not carry pre-turn cache_control",
    )

    # 5. Retry attempt counts observed on the loopback server
    assert_eq(state.attempts.get("/retry-429/chat/completions"), 2, "transient 429 retry count")
    assert_eq(state.attempts.get("/retry-503/chat/completions"), 3, "transient 503 retry count")
    assert_eq(state.attempts.get("/fail-401/chat/completions"), 1, "401 must not retry")
    assert_eq(state.attempts.get("/fail-zai-1308/chat/completions"), 1, "Z.ai 1308 must not retry")
    assert_eq(state.attempts.get("/fail-zai-1311/chat/completions"), 1, "Z.ai 1311 must not retry")
    assert_eq(state.attempts.get("/fail-context-400/chat/completions"), 1, "context-length 400 must not retry")

    print("PASS: loopback server verified all wire headers, WireCompat JSON fields, cache_control breakpoints, and retry counts")


def main() -> int:
    for path in SOURCES:
        if not path.is_file():
            print(f"FAIL: missing required source file: {path}", file=sys.stderr)
            return 1

    state = ServerState()
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    server.daemon_threads = True
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()

    try:
        with tempfile.TemporaryDirectory(prefix="tivano-code-transport-checks-") as folder:
            out = Path(folder)
            harness = out / "Harness.swift"
            binary = out / "transport-checks"
            harness.write_text(SWIFT_HARNESS, encoding="utf-8")

            compile_cmd = [
                "xcrun",
                "swiftc",
                "-swift-version",
                "6",
                "-parse-as-library",
                "-j",
                "4",
                "-module-cache-path",
                str(out / "ModuleCache"),
                *[str(path) for path in SOURCES],
                str(harness),
                "-o",
                str(binary),
            ]
            compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
            if compiled.returncode != 0:
                detail = (compiled.stderr or compiled.stdout).strip()
                print(f"FAIL: swiftc failed (exit {compiled.returncode}):\n{detail}", file=sys.stderr)
                return 1

            env = os.environ.copy()
            for proxy_var in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
                env.pop(proxy_var, None)
            env["NO_PROXY"] = "127.0.0.1,localhost"
            env["HOME"] = str(out)
            env["TMPDIR"] = str(out)

            run = subprocess.run(
                [str(binary), f"http://127.0.0.1:{port}"],
                cwd=out,
                env=env,
                capture_output=True,
                text=True,
                timeout=90,
            )
            if run.stdout:
                print(run.stdout, end="")
            if run.stderr:
                print(run.stderr, end="", file=sys.stderr)
            if run.returncode != 0:
                print(f"FAIL: transport check binary exited {run.returncode}", file=sys.stderr)
                return 1

        verify_server_observations(state)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
