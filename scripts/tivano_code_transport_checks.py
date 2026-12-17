#!/usr/bin/env python3
"""Offline checks for Tivano Code wire transports, WireCompat payloads, SSE streaming, and RetryPolicy.

Compiles the real Swift transport and AgentLoop sources with `xcrun swiftc -swift-version 6 -parse-as-library`
in a temporary directory and exercises `OpenAIChatTransport`, `OpenAIResponsesTransport`,
`AnthropicMessagesTransport`, `GeminiNativeTransport` (Files API resumable video upload, polling,
remote cleanup, and `streamGenerateContent?alt=sse`), `MessageTransformer` `.video` handling,
`WireErrorClassifier`, `RetryPolicy`, and `AgentLoop` truncated-tool-call recovery against an in-process
`127.0.0.1:0` loopback HTTP server.
Also pins the reasoning-effort wire shapes per thinking format (OpenRouter `reasoning.effort`, OpenAI
`reasoning_effort`/`reasoning.effort` "none" gating, Z.ai GLM-5 `thinking` omission, Anthropic adaptive vs
`budget_tokens` thinking, Gemini `thinkingConfig`), Anthropic bearer vs `x-api-key` auth, `listModels`
`limit.context` and `maxOutputTokens` discovery across all four transports, SSE tool-call hardening,
`OpenAIChatTransport.buildPayload` max-token clamping, and `WireError.truncatedToolCall`.
Never touches external networks, Keychain, or user data.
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
    ROOT / "Tivano/Services/Providers/TivanoCode/ThreadTranscriptStore.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/MessageTransformer.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/ContextCompactor.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/WireTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/OpenAIChatTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/OpenAIResponsesTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AnthropicMessagesTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/GeminiNativeTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AgentLoop.swift",
]

REQUIRED_MARKERS = (
    "OpenAIResponsesTransport",
    "openAIEncrypted",
    "reasoning.encrypted_content",
    "response.completed",
    "response.incomplete",
    "response.failed",
    "commentary",
    "credit_balance_exhausted",
    "GeminiNativeTransport",
    "streamGenerateContent",
    "X-Goog-Upload-Protocol",
    "fileData",
    "truncatedToolCall",
    "isLengthStopReason",
    "maxTruncatedToolCallRecoveries",
)

# Gemini loopback fixtures shared by the handler, the Swift harness, and the server observations.
GEMINI_VIDEO_BYTE_COUNT = 4096
GEMINI_API_KEY = "gemini-test-key"
GEMINI_EXTRA_HEADER = {"x-check-profile": "gemini-native"}
GEMINI_DISPLAY_NAME = 'clip "draft".mp4'
GEMINI_SYSTEM_PROMPT = "You are a concise Gemini assistant."
GEMINI_OK_FILE_PATH = "/gemini-ok/v1beta/files/vid-ok-1"
GEMINI_OK_STREAM_PATH = "/gemini-ok/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
GEMINI_FLASH_STREAM_PATH = "/gemini-{route}/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
# Every file the server may be asked to DELETE; anything else is a stray cleanup request.
GEMINI_DELETABLE_FILE_PATHS = (
    GEMINI_OK_FILE_PATH,
    "/gemini-fail/v1beta/files/vid-fail-1",
    "/gemini-fail-immediate/v1beta/files/vid-fail-immediate-1",
    "/gemini-timeout/v1beta/files/vid-timeout-1",
)

# OpenCode-style /models listing fixture for OpenAIChatTransport.listModels (GET, server-observed below).
MODELS_LIMIT_CONTEXT_PATH = "/models-limit-context/v1/models"
MODELS_LIMIT_CONTEXT_API_KEY = "sk-models-test"
MODELS_MAX_OUTPUT_PATH = "/models-max-output/v1/models"
ANTHROPIC_MODELS_PATH = "/anthropic-models/v1/models"
RESPONSES_MODELS_PATH = "/responses-models/v1/models"
GEMINI_MODELS_PATH = "/gemini-models/v1beta/models"
EXPECTED_MODELS_PATHS = (
    MODELS_LIMIT_CONTEXT_PATH,
    MODELS_MAX_OUTPUT_PATH,
    ANTHROPIC_MODELS_PATH,
    RESPONSES_MODELS_PATH,
    GEMINI_MODELS_PATH,
)


class ServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.attempts = {}
        self.requests = {}
        # Bound loopback port, set once the server starts so Gemini responses can advertise
        # absolute loopback upload URLs and file URIs back to the Swift harness.
        self.port = 0

    @property
    def origin(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def record(self, path: str, method: str, headers: dict, body_json, raw_body: bytes | None = None) -> int:
        with self.lock:
            attempt = self.attempts.get(path, 0) + 1
            self.attempts[path] = attempt
            self.requests.setdefault(path, []).append(
                {
                    "method": method,
                    "path": path,
                    "headers": headers,
                    "body": body_json,
                    "raw_body": raw_body,
                    "attempt": attempt,
                }
            )
            return attempt


def gemini_video_bytes() -> bytes:
    """Deterministic pseudo-random payload; the Swift harness writes the identical bytes to a temp file."""
    return bytes(((index * 31 + 7) & 0xFF) for index in range(GEMINI_VIDEO_BYTE_COUNT))


def gemini_file(
    file_name: str,
    uri: str,
    state: str,
    error_message: str | None = None,
) -> dict:
    file: dict = {
        "name": file_name,
        "uri": uri,
        "mimeType": "video/mp4",
        "state": state,
    }
    if error_message is not None:
        file["error"] = {"message": error_message}
    return file


def even_cuts(raw: bytes, count: int) -> tuple:
    """`count` evenly spaced split offsets inside `raw` for chunked SSE framing exercises."""
    return tuple(max(1, len(raw) * index // (count + 1)) for index in range(1, count + 1))


def sse_data_line(obj: dict) -> bytes:
    return ("data: " + json.dumps(obj, separators=(",", ":")) + "\n\n").encode("utf-8")


def anthropic_sse_event(event_type: str, obj: dict) -> bytes:
    return (
        f"event: {event_type}\n"
        + "data: "
        + json.dumps(obj, separators=(",", ":"))
        + "\n\n"
    ).encode("utf-8")


def responses_sse_event(event_type: str, obj: dict) -> bytes:
    payload = dict(obj)
    payload.setdefault("type", event_type)
    return (
        f"event: {event_type}\n"
        + "data: "
        + json.dumps(payload, separators=(",", ":"))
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


def gemini_stream_body() -> bytes:
    """Gemini `streamGenerateContent?alt=sse` frames: thought + signature deltas, text deltas,
    one functionCall, partial then final usageMetadata, finishReason STOP, and no `[DONE]` sentinel."""
    usage_partial = {
        "promptTokenCount": 1500,
        "candidatesTokenCount": 10,
        "thoughtsTokenCount": 5,
        "cachedContentTokenCount": 700,
    }
    usage_final = {
        "promptTokenCount": 1500,
        "candidatesTokenCount": 120,
        "thoughtsTokenCount": 80,
        "cachedContentTokenCount": 700,
    }
    # One JSON object carried across two `data:` lines (joined by the transport's pending buffer).
    # The seam sits between `}` and `]` so neither half parses alone and the join is valid JSON.
    split_prefix = '{"candidates":[{"content":{"parts":[{"text":"shows a design."}],"role":"model"}'
    split_suffix = '}]}'
    return b"".join(
        [
            sse_data_line(
                {
                    "candidates": [
                        {
                            "content": {
                                "role": "model",
                                "parts": [
                                    {"text": "Analyzing ", "thought": True, "thoughtSignature": "sig_think_1"},
                                ],
                            },
                        }
                    ]
                }
            ),
            sse_data_line(
                {
                    "candidates": [
                        {"content": {"role": "model", "parts": [{"text": "video.", "thought": True}]}},
                    ],
                    "usageMetadata": usage_partial,
                }
            ),
            sse_data_line(
                {"candidates": [{"content": {"role": "model", "parts": [{"text": "The video "}]}}]}
            ),
            b"data: " + split_prefix.encode("utf-8") + b"\ndata: " + split_suffix.encode("utf-8") + b"\n\n",
            sse_data_line(
                {
                    "candidates": [
                        {
                            "content": {
                                "role": "model",
                                "parts": [
                                    {"functionCall": {"id": "call_g1", "name": "read_file", "args": {"path": "clip.mp4"}}},
                                ],
                            },
                            "finishReason": "STOP",
                        }
                    ],
                    "usageMetadata": usage_final,
                }
            ),
        ]
    )


def gemini_error_stream_body(code: int, status: str, message: str) -> bytes:
    """Text + a buffered functionCall followed by a mid-stream `error` frame; the tool must never dispatch."""
    return b"".join(
        [
            sse_data_line({"candidates": [{"content": {"role": "model", "parts": [{"text": "Partial "}]}}]}),
            sse_data_line(
                {
                    "candidates": [
                        {
                            "content": {
                                "role": "model",
                                "parts": [
                                    {"functionCall": {"id": "call_err", "name": "write_file", "args": {"path": "x"}}},
                                ],
                            },
                        }
                    ]
                }
            ),
            sse_data_line({"error": {"code": code, "message": message, "status": status}}),
        ]
    )


def models_limit_context_body() -> dict:
    """`/models` listing whose context-window hints walk the fallback chain in order:
    context_length -> context_window -> max_context_length -> max_model_len -> limit.context."""
    return {
        "data": [
            # `limit.context` is the only context-window hint.
            {"id": "opencode/glm-5.4", "display_name": "GLM 5.4", "limit": {"context": 200_000, "output": 65_536}},
            {"id": "opencode/kimi-k2.5", "display_name": "Kimi K2.5", "limit": {"context": 262_144}},
            # An explicit context_length wins over limit.context.
            {"id": "opencode/gpt-5.4", "display_name": "GPT-5.4", "context_length": 400_000, "limit": {"context": 128_000}},
            # No context hint, or a non-integer one, leaves contextWindow nil.
            {"id": "opencode/no-limit", "display_name": "No Limit", "limit": {"output": 8_192}},
            {"id": "opencode/bad-limit", "display_name": "Bad Limit", "limit": {"context": "two hundred thousand"}},
            # `name` is the id fallback when `id` is missing.
            {"name": "opencode/minimax-m2.5", "display_name": "MiniMax M2.5", "limit": {"context": 204_800}},
            # Empty and duplicate ids are dropped.
            {"id": "", "display_name": "Empty id", "limit": {"context": 1_000_000}},
            {"id": "opencode/glm-5.4", "display_name": "Duplicate GLM", "limit": {"context": 1}},
        ]
    }


def models_max_output_body() -> dict:
    """`/models` listing for OpenAIChatTransport.listModels exercising maxOutputTokens fallback precedence
    (max_output_tokens -> max_completion_tokens -> top_provider.max_completion_tokens -> limit.output)
    and ignoring <= 0 values."""
    return {
        "data": [
            {
                "id": "chat/max-output",
                "display_name": "Max Output",
                "max_output_tokens": 131_072,
                "max_completion_tokens": 32_768,
                "top_provider": {"max_completion_tokens": 16_384},
                "limit": {"output": 8_192},
            },
            {
                "id": "chat/max-completion",
                "display_name": "Max Completion",
                "max_output_tokens": 0,
                "max_completion_tokens": 64_000,
                "top_provider": {"max_completion_tokens": 16_384},
                "limit": {"output": 8_192},
            },
            {
                "id": "chat/top-provider",
                "display_name": "Top Provider",
                "max_output_tokens": -1,
                "max_completion_tokens": 0,
                "top_provider": {"max_completion_tokens": 32_768},
                "limit": {"output": 8_192},
            },
            {
                "id": "chat/limit-output",
                "display_name": "Limit Output",
                "top_provider": {"max_completion_tokens": -100},
                "limit": {"output": 16_384},
            },
            {
                "id": "chat/non-positive",
                "display_name": "Non Positive",
                "max_output_tokens": 0,
                "max_completion_tokens": -4_096,
                "top_provider": {"max_completion_tokens": 0},
                "limit": {"output": -1},
            },
        ]
    }


def anthropic_models_body() -> dict:
    """`/v1/models` listing for AnthropicMessagesTransport.listModels (max_tokens -> max_output_tokens -> limit.output)."""
    return {
        "data": [
            {
                "id": "claude-opus-4-7",
                "display_name": "Claude Opus 4.7",
                "max_input_tokens": 1_000_000,
                "max_tokens": 128_000,
                "max_output_tokens": 64_000,
                "limit": {"output": 32_000},
            },
            {
                "id": "claude-sonnet-4-6",
                "display_name": "Claude Sonnet 4.6",
                "context_window": 200_000,
                "max_tokens": 0,
                "max_output_tokens": 64_000,
                "limit": {"output": 16_384},
            },
            {
                "id": "claude-haiku-4-5",
                "display_name": "Claude Haiku 4.5",
                "max_tokens": -1,
                "limit": {"output": 8_192},
            },
            {
                "id": "claude-zero",
                "display_name": "Claude Zero",
                "max_tokens": 0,
                "max_output_tokens": -5,
                "limit": {"output": 0},
            },
        ]
    }


def responses_models_body() -> dict:
    """`/v1/models` listing for OpenAIResponsesTransport.listModels (max_output_tokens / limit.output)."""
    return {
        "data": [
            {
                "id": "gpt-5.4",
                "display_name": "GPT-5.4",
                "context_length": 400_000,
                "max_output_tokens": 128_000,
                "limit": {"output": 32_768},
            },
            {
                "id": "muse-spark-1.3",
                "display_name": "Spark 1.3",
                "context_window": 1_048_576,
                "max_output_tokens": 0,
                "limit": {"output": 65_536},
            },
            {
                "id": "responses-zero",
                "display_name": "Responses Zero",
                "max_output_tokens": -1,
                "limit": {"output": 0},
            },
        ]
    }


def gemini_models_body() -> dict:
    """`/v1beta/models` listing for GeminiNativeTransport.listModels (outputTokenLimit)."""
    return {
        "models": [
            {
                "name": "models/gemini-2.5-pro",
                "displayName": "Gemini 2.5 Pro",
                "inputTokenLimit": 1_048_576,
                "outputTokenLimit": 65_536,
            },
            {
                "name": "models/gemini-zero",
                "displayName": "Gemini Zero",
                "inputTokenLimit": 0,
                "outputTokenLimit": -1,
            },
        ]
    }


def make_handler(state: ServerState):
    class LoopbackHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            return

        def _read_raw_body(self) -> bytes:
            content_length = int(self.headers.get("Content-Length") or "0")
            return self.rfile.read(content_length) if content_length > 0 else b""

        def _lowercased_headers(self) -> dict:
            return {key.lower(): value for key, value in self.headers.items()}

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

        # Gemini native routes (Files API resumable upload, polling, cleanup, streamGenerateContent).

        def _handle_gemini_post(self) -> bool:
            path = self.path
            origin = state.origin
            if path.startswith("/upload/gemini-") and path.endswith("/v1beta/files"):
                route = path[len("/upload/gemini-"):-len("/v1beta/files")]
                # Step 1 of the resumable protocol: metadata-only POST whose reply advertises the
                # byte-upload location (absolute like Google; one relative to exercise URL resolution).
                upload_locations = {
                    "ok": f"{origin}/gemini-upload-bytes/ok",
                    "fail": f"{origin}/gemini-upload-bytes/fail",
                    "fail-immediate": f"{origin}/gemini-upload-bytes/fail-immediate",
                    "timeout": "/gemini-upload-bytes/timeout",
                }
                if route in upload_locations:
                    self._send_json(200, {}, extra_headers={"X-Goog-Upload-URL": upload_locations[route]})
                    return True
                if route == "no-url":
                    # HTTP 200 without the resumable upload location header.
                    self._send_json(200, {})
                    return True
                return False

            if path == "/gemini-upload-bytes/ok":
                self._send_json(200, {"file": gemini_file("files/vid-ok-1", origin + GEMINI_OK_FILE_PATH, "PROCESSING")})
                return True
            if path == "/gemini-upload-bytes/fail":
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-fail-1", origin + "/gemini-fail/v1beta/files/vid-fail-1", "PROCESSING")},
                )
                return True
            if path == "/gemini-upload-bytes/fail-immediate":
                # Already FAILED in the upload response with no error message: exercises the fallback
                # reason and the remote cleanup that must happen before any polling.
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-fail-immediate-1",
                        origin + "/gemini-fail-immediate/v1beta/files/vid-fail-immediate-1",
                        "FAILED",
                    )},
                )
                return True
            if path == "/gemini-upload-bytes/timeout":
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-timeout-1",
                        origin + "/gemini-timeout/v1beta/files/vid-timeout-1",
                        "PROCESSING",
                    )},
                )
                return True

            if path == GEMINI_OK_STREAM_PATH:
                body = gemini_stream_body()
                self._send_sse(split_chunks(body, even_cuts(body, 7)))
                return True
            if path == GEMINI_FLASH_STREAM_PATH.format(route="empty"):
                # HTTP 200 with zero SSE bytes: the transport must fail rather than complete silently.
                self._send_sse([])
                return True
            if path == GEMINI_FLASH_STREAM_PATH.format(route="error-429"):
                body = gemini_error_stream_body(429, "RESOURCE_EXHAUSTED", "Quota exceeded for video.")
                self._send_sse(split_chunks(body, even_cuts(body, 3)))
                return True
            if path == GEMINI_FLASH_STREAM_PATH.format(route="error-400"):
                body = gemini_error_stream_body(400, "INVALID_ARGUMENT", "Invalid video: unsupported codec.")
                self._send_sse([body])
                return True
            return False

        def _handle_gemini_get(self, attempt: int) -> bool:
            origin = state.origin
            if self.path == GEMINI_OK_FILE_PATH:
                # First poll still PROCESSING, every later poll ACTIVE (URI refreshed like the real API).
                poll_state = "PROCESSING" if attempt == 1 else "ACTIVE"
                self._send_json(200, {"file": gemini_file("files/vid-ok-1", origin + GEMINI_OK_FILE_PATH, poll_state)})
                return True
            if self.path == "/gemini-fail/v1beta/files/vid-fail-1":
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-fail-1",
                        origin + "/gemini-fail/v1beta/files/vid-fail-1",
                        "FAILED",
                        "Video processing failed: unsupported codec",
                    )},
                )
                return True
            if self.path == "/gemini-timeout/v1beta/files/vid-timeout-1":
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-timeout-1",
                        origin + "/gemini-timeout/v1beta/files/vid-timeout-1",
                        "PROCESSING",
                    )},
                )
                return True
            return False

        def _handle_gemini_delete(self) -> bool:
            if self.path in GEMINI_DELETABLE_FILE_PATHS:
                self._send_json(200, {})
                return True
            return False

        def do_POST(self) -> None:
            raw_body = self._read_raw_body()
            headers = self._lowercased_headers()
            # Gemini resumable byte uploads carry raw video, not JSON; every other route sends JSON.
            body_json = None
            if not self.path.startswith("/gemini-upload-bytes/"):
                body_json = json.loads(raw_body.decode("utf-8")) if raw_body else None
            attempt = state.record(self.path, "POST", headers, body_json, raw_body=raw_body)

            if self._handle_gemini_post():
                return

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

            if self.path == "/responses-r1/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_meta_r1",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "rs_meta_1",
                                    "type": "reasoning",
                                    "summary": [],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.reasoning_summary_text.delta",
                            {
                                "item_id": "rs_meta_1",
                                "output_index": 0,
                                "summary_index": 0,
                                "delta": "Inspecting ",
                            },
                        ),
                        responses_sse_event(
                            "response.reasoning_summary_text.delta",
                            {
                                "item_id": "rs_meta_1",
                                "output_index": 0,
                                "summary_index": 0,
                                "delta": "README first.",
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "rs_meta_1",
                                    "type": "reasoning",
                                    "summary": [
                                        {
                                            "type": "summary_text",
                                            "text": "Inspecting README first.",
                                        }
                                    ],
                                    "encrypted_content": "enc_blob_1",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 1,
                                "item": {
                                    "id": "msg_meta_1",
                                    "type": "message",
                                    "status": "in_progress",
                                    "role": "assistant",
                                    "phase": "commentary",
                                    "content": [],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_meta_1",
                                "output_index": 1,
                                "content_index": 0,
                                "delta": "Checking ",
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_meta_1",
                                "output_index": 1,
                                "content_index": 0,
                                "delta": "README.md.",
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 1,
                                "item": {
                                    "id": "msg_meta_1",
                                    "type": "message",
                                    "status": "completed",
                                    "role": "assistant",
                                    "phase": "commentary",
                                    "content": [
                                        {
                                            "type": "output_text",
                                            "text": "Checking README.md.",
                                        }
                                    ],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 2,
                                "item": {
                                    "id": "fc_1",
                                    "type": "function_call",
                                    "status": "in_progress",
                                    "call_id": "call_r1",
                                    "name": "read_file",
                                    "arguments": "",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_1",
                                "output_index": 2,
                                "call_id": "call_r1",
                                "delta": '{"path":',
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_1",
                                "output_index": 2,
                                "call_id": "call_r1",
                                "delta": '"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.done",
                            {
                                "item_id": "fc_1",
                                "output_index": 2,
                                "call_id": "call_r1",
                                "name": "read_file",
                                "arguments": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 2,
                                "item": {
                                    "id": "fc_1",
                                    "type": "function_call",
                                    "status": "completed",
                                    "call_id": "call_r1",
                                    "name": "read_file",
                                    "arguments": '{"path":"README.md"}',
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.completed",
                            {
                                "response": {
                                    "id": "resp_meta_r1",
                                    "object": "response",
                                    "status": "completed",
                                    "output": [
                                        {
                                            "id": "rs_meta_1",
                                            "type": "reasoning",
                                            "summary": [
                                                {
                                                    "type": "summary_text",
                                                    "text": "Inspecting README first.",
                                                }
                                            ],
                                            "encrypted_content": "enc_blob_1",
                                        },
                                        {
                                            "id": "msg_meta_1",
                                            "type": "message",
                                            "status": "completed",
                                            "role": "assistant",
                                            "phase": "commentary",
                                            "content": [
                                                {
                                                    "type": "output_text",
                                                    "text": "Checking README.md.",
                                                }
                                            ],
                                        },
                                        {
                                            "id": "fc_1",
                                            "type": "function_call",
                                            "status": "completed",
                                            "call_id": "call_r1",
                                            "name": "read_file",
                                            "arguments": '{"path":"README.md"}',
                                        },
                                    ],
                                    "usage": {
                                        "input_tokens": 1500,
                                        "input_tokens_details": {"cached_tokens": 1000},
                                        "output_tokens": 280,
                                        "output_tokens_details": {"reasoning_tokens": 190},
                                        "total_tokens": 1780,
                                    },
                                }
                            },
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (31, 149, 337, 593, 887, 1201, 1613)))
                return

            if self.path == "/responses-r2/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_meta_r2",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_meta_2",
                                    "type": "message",
                                    "status": "in_progress",
                                    "role": "assistant",
                                    "content": [],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_meta_2",
                                "output_index": 0,
                                "content_index": 0,
                                "delta": "README ",
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_meta_2",
                                "output_index": 0,
                                "content_index": 0,
                                "delta": "verified.",
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_meta_2",
                                    "type": "message",
                                    "status": "completed",
                                    "role": "assistant",
                                    "content": [
                                        {
                                            "type": "output_text",
                                            "text": "README verified.",
                                        }
                                    ],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.completed",
                            {
                                "response": {
                                    "id": "resp_meta_r2",
                                    "object": "response",
                                    "status": "completed",
                                    "output": [
                                        {
                                            "id": "msg_meta_2",
                                            "type": "message",
                                            "status": "completed",
                                            "role": "assistant",
                                            "content": [
                                                {
                                                    "type": "output_text",
                                                    "text": "README verified.",
                                                }
                                            ],
                                        }
                                    ],
                                    "usage": {
                                        "input_tokens": 2100,
                                        "input_tokens_details": {"cached_tokens": 1500},
                                        "output_tokens": 45,
                                        "total_tokens": 2145,
                                    },
                                }
                            },
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (37, 163, 311, 509)))
                return

            if self.path == "/responses-foreign/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_foreign",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_foreign",
                                    "type": "message",
                                    "status": "in_progress",
                                    "role": "assistant",
                                    "content": [],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_foreign",
                                "output_index": 0,
                                "content_index": 0,
                                "delta": "Foreign stripped ok.",
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_foreign",
                                    "type": "message",
                                    "status": "completed",
                                    "role": "assistant",
                                    "content": [
                                        {
                                            "type": "output_text",
                                            "text": "Foreign stripped ok.",
                                        }
                                    ],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.completed",
                            {
                                "response": {
                                    "id": "resp_foreign",
                                    "object": "response",
                                    "status": "completed",
                                    "output": [
                                        {
                                            "id": "msg_foreign",
                                            "type": "message",
                                            "status": "completed",
                                            "role": "assistant",
                                            "content": [
                                                {
                                                    "type": "output_text",
                                                    "text": "Foreign stripped ok.",
                                                }
                                            ],
                                        }
                                    ],
                                    "usage": {
                                        "input_tokens": 400,
                                        "input_tokens_details": {"cached_tokens": 0},
                                        "output_tokens": 12,
                                        "total_tokens": 412,
                                    },
                                }
                            },
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (43, 179, 347)))
                return

            if self.path == "/responses-failed/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_failed",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_fail",
                                    "type": "function_call",
                                    "status": "in_progress",
                                    "call_id": "call_fail",
                                    "name": "read_file",
                                    "arguments": "",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_fail",
                                "output_index": 0,
                                "call_id": "call_fail",
                                "delta": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.done",
                            {
                                "item_id": "fc_fail",
                                "output_index": 0,
                                "call_id": "call_fail",
                                "name": "read_file",
                                "arguments": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_fail",
                                    "type": "function_call",
                                    "status": "completed",
                                    "call_id": "call_fail",
                                    "name": "read_file",
                                    "arguments": '{"path":"README.md"}',
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.failed",
                            {
                                "response": {
                                    "id": "resp_failed",
                                    "object": "response",
                                    "status": "failed",
                                    "error": {
                                        "code": "server_error",
                                        "message": "Upstream server_error mid-stream",
                                    },
                                }
                            },
                        ),
                    ]
                )
                self._send_sse(split_chunks(body, (41, 197, 389, 577)))
                return

            if self.path == "/responses-error-event/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_err_evt",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_err",
                                    "type": "function_call",
                                    "status": "in_progress",
                                    "call_id": "call_err",
                                    "name": "read_file",
                                    "arguments": "",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_err",
                                "output_index": 0,
                                "call_id": "call_err",
                                "delta": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.done",
                            {
                                "item_id": "fc_err",
                                "output_index": 0,
                                "call_id": "call_err",
                                "name": "read_file",
                                "arguments": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_err",
                                    "type": "function_call",
                                    "status": "completed",
                                    "call_id": "call_err",
                                    "name": "read_file",
                                    "arguments": '{"path":"README.md"}',
                                },
                            },
                        ),
                        responses_sse_event(
                            "error",
                            {
                                "code": "server_shutting_down",
                                "message": "The server is shutting down.",
                                "error": {
                                    "type": "server_error",
                                    "code": "server_shutting_down",
                                    "message": "The server is shutting down.",
                                },
                            },
                        ),
                    ]
                )
                self._send_sse(split_chunks(body, (47, 211, 401, 599)))
                return

            if self.path == "/responses-eof/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_eof",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_eof",
                                    "type": "function_call",
                                    "status": "in_progress",
                                    "call_id": "call_eof",
                                    "name": "read_file",
                                    "arguments": "",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_eof",
                                "output_index": 0,
                                "call_id": "call_eof",
                                "delta": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.done",
                            {
                                "item_id": "fc_eof",
                                "output_index": 0,
                                "call_id": "call_eof",
                                "name": "read_file",
                                "arguments": '{"path":"README.md"}',
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_eof",
                                    "type": "function_call",
                                    "status": "completed",
                                    "call_id": "call_eof",
                                    "name": "read_file",
                                    "arguments": '{"path":"README.md"}',
                                },
                            },
                        ),
                    ]
                )
                self._send_sse(split_chunks(body, (39, 181, 353)))
                return

            if self.path == "/responses-retry-429/v1/responses":
                if attempt == 1:
                    self._send_json(
                        429,
                        {
                            "error": {
                                "message": "Rate limit exceeded, retry soon",
                                "type": "rate_limit_error",
                                "code": "rate_limit_exceeded",
                            }
                        },
                        extra_headers={"Retry-After": "0"},
                    )
                    return
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_429_ok",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_429_ok",
                                    "type": "message",
                                    "status": "in_progress",
                                    "role": "assistant",
                                    "content": [],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.output_text.delta",
                            {
                                "item_id": "msg_429_ok",
                                "output_index": 0,
                                "content_index": 0,
                                "delta": "recovered-responses-429",
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "msg_429_ok",
                                    "type": "message",
                                    "status": "completed",
                                    "role": "assistant",
                                    "content": [
                                        {
                                            "type": "output_text",
                                            "text": "recovered-responses-429",
                                        }
                                    ],
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.completed",
                            {
                                "response": {
                                    "id": "resp_429_ok",
                                    "object": "response",
                                    "status": "completed",
                                    "output": [
                                        {
                                            "id": "msg_429_ok",
                                            "type": "message",
                                            "status": "completed",
                                            "role": "assistant",
                                            "content": [
                                                {
                                                    "type": "output_text",
                                                    "text": "recovered-responses-429",
                                                }
                                            ],
                                        }
                                    ],
                                    "usage": {
                                        "input_tokens": 120,
                                        "input_tokens_details": {"cached_tokens": 0},
                                        "output_tokens": 10,
                                        "total_tokens": 130,
                                    },
                                }
                            },
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (43, 191, 367)))
                return

            if self.path == "/responses-credit-429/v1/responses":
                self._send_json(
                    429,
                    {
                        "error": {
                            "message": "Credit balance exhausted for this account",
                            "type": "rate_limit_error",
                            "code": "credit_balance_exhausted",
                        }
                    },
                    extra_headers={"Retry-After": "0"},
                )
                return

            if self.path == "/responses-filtered-tool/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.output_item.added",
                            {"output_index": 0, "item": {"id": "fc_flt_1", "type": "function_call", "status": "in_progress",
                                                          "call_id": "call_flt_1", "name": "write_file", "arguments": ""}},
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.done",
                            {"item_id": "fc_flt_1", "output_index": 0, "arguments": '{"path":"done.txt","content":"x"}'},
                        ),
                        responses_sse_event(
                            "response.output_item.done",
                            {"output_index": 0, "item": {"id": "fc_flt_1", "type": "function_call", "status": "completed",
                                                          "call_id": "call_flt_1", "name": "write_file",
                                                          "arguments": '{"path":"done.txt","content":"x"}'}},
                        ),
                        responses_sse_event(
                            "response.incomplete",
                            {"response": {"id": "resp_flt_1", "object": "response", "status": "incomplete",
                                          "incomplete_details": {"reason": "content_filter"},
                                          "usage": {"input_tokens": 50, "output_tokens": 20, "total_tokens": 70}}},
                        ),
                    ]
                )
                self._send_sse(split_chunks(body, (61, 199)))
                return

            if self.path == "/responses-incomplete-tool/v1/responses":
                body = b"".join(
                    [
                        responses_sse_event(
                            "response.created",
                            {
                                "response": {
                                    "id": "resp_inc_1",
                                    "object": "response",
                                    "status": "in_progress",
                                    "output": [],
                                }
                            },
                        ),
                        responses_sse_event(
                            "response.output_item.added",
                            {
                                "output_index": 0,
                                "item": {
                                    "id": "fc_inc_1",
                                    "type": "function_call",
                                    "status": "in_progress",
                                    "call_id": "call_inc_1",
                                    "name": "write_file",
                                    "arguments": "",
                                },
                            },
                        ),
                        responses_sse_event(
                            "response.function_call_arguments.delta",
                            {
                                "item_id": "fc_inc_1",
                                "output_index": 0,
                                "call_id": "call_inc_1",
                                "delta": '{"path":"unfinished.txt","content":"cut off',
                            },
                        ),
                        responses_sse_event(
                            "response.incomplete",
                            {
                                "response": {
                                    "id": "resp_inc_1",
                                    "object": "response",
                                    "status": "incomplete",
                                    "incomplete_details": {"reason": "max_output_tokens"},
                                    "output": [
                                        {
                                            "id": "fc_inc_1",
                                            "type": "function_call",
                                            "status": "incomplete",
                                            "call_id": "call_inc_1",
                                            "name": "write_file",
                                            "arguments": '{"path":"unfinished.txt","content":"cut off',
                                        }
                                    ],
                                    "usage": {
                                        "input_tokens": 900,
                                        "input_tokens_details": {"cached_tokens": 400},
                                        "output_tokens": 512,
                                        "total_tokens": 1412,
                                    },
                                }
                            },
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, (53, 223, 431)))
                return

            if self.path == "/openai-truncated-length/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_trunc_len",
                                                    "type": "function",
                                                    "function": {
                                                        "name": "edit_file",
                                                        "arguments": '{"path":"App.swift","old_string":"let a = 1","new_string":"cut off',
                                                    },
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "length"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 3)))
                return

            if self.path == "/openai-truncated-tool-calls/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_trunc_tc",
                                                    "type": "function",
                                                    "function": {
                                                        "name": "write_file",
                                                        "arguments": '{"path":"foo.txt","content":"unterminated',
                                                    },
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 2)))
                return

            if self.path == "/openai-length-empty-args/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_empty_args",
                                                    "type": "function",
                                                    "function": {"name": "edit_file", "arguments": ""},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "length"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 2)))
                return

            if self.path == "/openai-length-unnamed-tool/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_unnamed",
                                                    "type": "function",
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "length"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 2)))
                return

            if self.path == "/openai-late-index/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "id": "call_late_1",
                                                    "type": "function",
                                                    "function": {"name": "edit_file", "arguments": '{"path":'},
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
                                                    "index": 0,
                                                    "function": {"arguments": '"App.swift"}'},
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
                                                    "id": "call_late_2",
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "id": "call_late_2",
                                                    "function": {"arguments": '"B.swift"}'},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 4)))
                return

            if self.path == "/openai-no-index-distinct-ids/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "id": "call_no_idx_1",
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "id": "call_no_idx_2",
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "id": "call_no_idx_1",
                                                    "function": {"arguments": '"a.swift"}'},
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
                                                    "id": "call_no_idx_2",
                                                    "function": {"arguments": '"b.swift"}'},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 4)))
                return

            if self.path == "/openai-no-index-distinct-names/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "function": {"arguments": '"a.swift"}'},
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
                                                    "type": "function",
                                                    "function": {"name": "list_files", "arguments": '{"recursive":'},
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
                                                    "function": {"arguments": "true}"},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 4)))
                return

            if self.path == "/openai-no-index-repeated-name/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "type": "function",
                                                    "function": {"name": "edit_file", "arguments": '{"path":"a.swift",'},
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
                                                    "type": "function",
                                                    "function": {"name": "edit_file", "arguments": '"old_string":"x",'},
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
                                                    "type": "function",
                                                    "function": {"name": "edit_file", "arguments": '"new_string":"y"}'},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 3)))
                return

            if self.path == "/openai-reused-index/chat/completions":
                body = b"".join(
                    [
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": "call_reuse_1",
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "index": 0,
                                                    "function": {"arguments": '"first.swift"}'},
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
                                                    "index": 0,
                                                    "id": "call_reuse_2",
                                                    "type": "function",
                                                    "function": {"name": "read_file", "arguments": '{"path":'},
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
                                                    "index": 0,
                                                    "function": {"arguments": '"second.swift"}'},
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "tool_calls"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 4)))
                return

            if self.path == "/anthropic-truncated-tool/v1/messages":
                body = b"".join(
                    [
                        anthropic_sse_event(
                            "message_start",
                            {
                                "type": "message_start",
                                "message": {
                                    "id": "msg_trunc_1",
                                    "usage": {"input_tokens": 120, "output_tokens": 1},
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_start",
                            {
                                "type": "content_block_start",
                                "index": 0,
                                "content_block": {
                                    "type": "tool_use",
                                    "id": "toolu_trunc_1",
                                    "name": "edit_file",
                                    "input": {},
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_delta",
                            {
                                "type": "content_block_delta",
                                "index": 0,
                                "delta": {
                                    "type": "input_json_delta",
                                    "partial_json": '{"path":"App.swift","old_string":"a","new_string":"cut off',
                                },
                            },
                        ),
                        anthropic_sse_event(
                            "content_block_stop",
                            {"type": "content_block_stop", "index": 0},
                        ),
                        anthropic_sse_event(
                            "message_delta",
                            {
                                "type": "message_delta",
                                "delta": {"stop_reason": "max_tokens"},
                                "usage": {"output_tokens": 128},
                            },
                        ),
                        anthropic_sse_event("message_stop", {"type": "message_stop"}),
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 4)))
                return

            if self.path == "/agentloop-recover/chat/completions":
                if attempt == 1:
                    body = b"".join(
                        [
                            sse_data_line({"choices": [{"delta": {"reasoning_content": "Planning edit "}}]}),
                            sse_data_line({"choices": [{"delta": {"reasoning_content": "for App.swift..."}}]}),
                            sse_data_line(
                                {
                                    "choices": [
                                        {
                                            "delta": {
                                                "tool_calls": [
                                                    {
                                                        "index": 0,
                                                        "id": "call_loop_trunc_1",
                                                        "type": "function",
                                                        "function": {
                                                            "name": "edit_file",
                                                            "arguments": '{"path":"App.swift","old_string":"old","new_string":"cut off',
                                                        },
                                                    }
                                                ]
                                            }
                                        }
                                    ]
                                }
                            ),
                            sse_data_line({"choices": [{"delta": {}, "finish_reason": "length"}]}),
                            b"data: [DONE]\n\n",
                        ]
                    )
                    self._send_sse(split_chunks(body, even_cuts(body, 3)))
                    return
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"content": "Recovered with smaller edits."}}]}),
                        sse_data_line(
                            {
                                "choices": [{"delta": {}, "finish_reason": "stop"}],
                                "usage": {"prompt_tokens": 320, "completion_tokens": 24},
                            }
                        ),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 2)))
                return

            if self.path == "/agentloop-exhaust/chat/completions":
                body = b"".join(
                    [
                        sse_data_line({"choices": [{"delta": {"reasoning_content": f"Attempt {attempt} reasoning."}}]}),
                        sse_data_line(
                            {
                                "choices": [
                                    {
                                        "delta": {
                                            "tool_calls": [
                                                {
                                                    "index": 0,
                                                    "id": f"call_exhaust_{attempt}",
                                                    "type": "function",
                                                    "function": {
                                                        "name": "edit_file",
                                                        "arguments": '{"path":"Big.swift","new_string":"cut off',
                                                    },
                                                }
                                            ]
                                        }
                                    }
                                ]
                            }
                        ),
                        sse_data_line({"choices": [{"delta": {}, "finish_reason": "length"}]}),
                        b"data: [DONE]\n\n",
                    ]
                )
                self._send_sse(split_chunks(body, even_cuts(body, 3)))
                return

            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

        def do_GET(self) -> None:
            attempt = state.record(self.path, "GET", self._lowercased_headers(), None)
            if self._handle_gemini_get(attempt):
                return
            if self.path == MODELS_LIMIT_CONTEXT_PATH:
                self._send_json(200, models_limit_context_body())
                return
            if self.path == MODELS_MAX_OUTPUT_PATH:
                self._send_json(200, models_max_output_body())
                return
            if self.path == ANTHROPIC_MODELS_PATH:
                self._send_json(200, anthropic_models_body())
                return
            if self.path == RESPONSES_MODELS_PATH:
                self._send_json(200, responses_models_body())
                return
            if self.path == GEMINI_MODELS_PATH:
                self._send_json(200, gemini_models_body())
                return
            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

        def do_DELETE(self) -> None:
            self._read_raw_body()
            state.record(self.path, "DELETE", self._lowercased_headers(), None)
            if self._handle_gemini_delete():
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
    nonisolated var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    nonisolated var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Isolated shims for AgentLoop / ContextCompactor / ThreadTranscriptStore

enum AppText {
    nonisolated static func localized(_ key: String) -> String { key }
}

enum StoragePaths {
    nonisolated static let root: URL = {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tivano-code-transport-isolated-storage", isDirectory: true)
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

enum RuntimeMode: String, Codable, CaseIterable, Sendable {
    case supervised
    case autoAcceptEdits
    case auto
    case fullAccess
}

enum InteractionMode: String, Codable, Sendable {
    case build
    case plan
}

enum ProviderKind: String, Codable, Hashable, Sendable {
    case tivanoCode
}

struct HydraLaunch: Sendable {}

enum HydraPrompts {
    nonisolated static func fallbackPolicy(_ launch: HydraLaunch) -> String { "[Hydra policy]" }
}

enum HydraBudget {
    static let pacingTools = 10
    static let wrapUpTools = 20
    static let maxTools = 30
    static let wrapUpSeconds: TimeInterval = 300
    static let maxSeconds: TimeInterval = 600
    static let pacingNote = "[Hydra pacing]"
    static let wrapUpNote = "[Hydra wrap up]"
    static let finalNote = "[Hydra final]"
    static let v2ReportTrailer = "[Hydra report trailer]"
}

enum AntiSlopPolicy {
    nonisolated static let instructions = ""
}

struct SessionConfiguration: Sendable {
    var workingDirectory: URL = URL(fileURLWithPath: "/tmp/tivano-transport-check")
    var deniesShell: Bool = false
    var additionalDirectories: [String] = []
    var readOnlyFiles: [String] = []
    var appendSystemPrompt: String? = nil
    var hydra: HydraLaunch? = nil
    var isHydraHead: Bool = false
}

struct TurnInput: Sendable {
    var text: String
    var effort: String? = nil
    var isFinalReport: Bool = false
}

struct Notice: Hashable, Sendable {
    enum Level: String, Hashable, Sendable {
        case info
        case warning
        case error
    }

    var level: Level
    var message: String
}

struct ContextUsage: Hashable, Sendable {
    var usedTokens: Int
    var windowTokens: Int?
}

struct TokenSpend: Hashable, Sendable {
    var provider: ProviderKind
    var totalTokens: Int
    var inputTokens: Int? = nil
    var outputTokens: Int? = nil
    var cachedInputTokens: Int? = nil
    var model: String? = nil
}

enum ProviderEvent: Sendable {
    case messageDelta(id: String, text: String)
    case messageCompleted(id: String, text: String)
    case reasoningDelta(id: String, text: String)
    case reasoningCompleted(id: String, text: String)
    case usage(ContextUsage)
    case tokenSpend(TokenSpend)
    case notice(Notice)
}

struct DecisionModelConfig: Sendable {
    var supportsImageInput: Bool = false
}

struct DecisionResolvedRuntimeConfig: Sendable {
    var config: DecisionModelConfig = DecisionModelConfig()
}

enum DecisionAssist {
    struct ToolMaskCandidate: Equatable, Sendable {
        let index: Int
        let callID: String
        let toolName: String
        let argumentsPreview: String
        let outputPreview: String
        let isError: Bool
    }

    struct VisualArtifact: Equatable, Sendable {
        let label: String
        let mimeType: String
        let base64: String
        let isVideo: Bool
    }

    struct VisualCheckOutcome: Equatable, Sendable {
        var formattedNote: String? = nil
    }

    nonisolated static func inspectVisualArtifacts(
        runtime: DecisionResolvedRuntimeConfig,
        taskContext: String,
        artifacts: [VisualArtifact]
    ) async -> VisualCheckOutcome? {
        nil
    }

    nonisolated static func selectSoftMaskPreservedIndices(
        runtime: DecisionResolvedRuntimeConfig,
        goalContext: String,
        candidates: [ToolMaskCandidate],
        keepCount: Int
    ) async -> Set<Int>? {
        nil
    }
}

struct MCPImagePayload: Equatable, Sendable {
    let mimeType: String
    let base64: String
}

struct TivanoToolExecutionResult: Sendable {
    var callID: String
    var name: String
    var output: String
    var isError: Bool
    var images: [MCPImagePayload] = []
}

@MainActor
final class TivanoCodeTools {
    var definitions: [WireToolDefinition]
    var onExecute: ((WirePendingToolCall) -> TivanoToolExecutionResult)?

    init(
        definitions: [WireToolDefinition] = [],
        onExecute: ((WirePendingToolCall) -> TivanoToolExecutionResult)? = nil
    ) {
        self.definitions = definitions
        self.onExecute = onExecute
    }

    func ensureMCPToolsDiscovered(isCancelled: @escaping @MainActor @Sendable () -> Bool) async throws {}

    func wireToolDefinitions() -> [WireToolDefinition] {
        definitions
    }

    func executeBatch(
        _ calls: [WirePendingToolCall],
        isCancelled: @escaping @MainActor @Sendable () -> Bool,
        onToolAccounted: (WirePendingToolCall) -> Void,
        onResultCompleted: (@MainActor (TivanoToolExecutionResult) async throws -> Void)? = nil
    ) async throws -> [TivanoToolExecutionResult] {
        var results: [TivanoToolExecutionResult] = []
        for call in calls {
            if isCancelled() || Task.isCancelled { break }
            onToolAccounted(call)
            let result = onExecute?(call) ?? TivanoToolExecutionResult(
                callID: call.id,
                name: call.name,
                output: "ok",
                isError: false
            )
            try await onResultCompleted?(result)
            results.append(result)
        }
        return results
    }
}

final class AgentLoopRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [ProviderEvent] = []
    private var counter = 0

    func record(_ event: ProviderEvent) {
        lock.lock()
        storedEvents.append(event)
        lock.unlock()
    }

    func nextID(_ prefix: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return "\(prefix)-\(counter)"
    }

    var events: [ProviderEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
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

/// `payload[key]` with a missing key normalized to `.null`, so `field(payload, "x") == .null` asserts absence
/// and `field(payload, "x") == ["a": "b"]` asserts the exact wire value (extra keys such as budget_tokens fail).
func field(_ payload: [String: JSONValue], _ key: String) -> JSONValue {
    payload[key] ?? .null
}

func eventKind(_ event: WireStreamEvent) -> String {
    switch event {
    case .textDelta: return "text"
    case .thinkingDelta: return "thinking"
    case .signatureDelta: return "signature"
    case .redactedThinking: return "redacted"
    case .toolCallCompleted: return "tool"
    case .usage: return "usage"
    case .completed: return "completed"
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
    var eventKinds: [String] = []
}

func collectStream(_ stream: AsyncThrowingStream<WireStreamEvent, Error>) async throws -> CollectedStream {
    var collected = CollectedStream()
    for try await event in stream {
        collected.eventKinds.append(eventKind(event))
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

@discardableResult
func collectExpectingWireError(
    _ stream: AsyncThrowingStream<WireStreamEvent, Error>,
    label: String
) async throws -> WireError {
    var toolCalls = 0
    do {
        for try await event in stream {
            if case .toolCallCompleted = event {
                toolCalls += 1
            }
        }
        throw CheckFailure("\(label): expected WireError, but stream finished cleanly (toolCalls=\(toolCalls))")
    } catch let failure as CheckFailure {
        throw failure
    } catch let wireError as WireError {
        try expect(toolCalls == 0, "\(label): expected 0 tool calls on failed stream, got \(toolCalls)")
        return wireError
    } catch {
        throw CheckFailure("\(label): expected WireError, got \(error)")
    }
}

/// Runs a throwing synchronous builder and requires it to fail with `WireError.transport`.
func expectTransportThrow<T>(_ label: String, _ body: () throws -> T) throws {
    do {
        _ = try body()
        throw CheckFailure("\(label): expected WireError.transport, but the call succeeded")
    } catch let error as WireError {
        guard case .transport = error else {
            throw CheckFailure("\(label): expected WireError.transport, got \(error)")
        }
    }
}

/// Runs an async operation and requires it to fail with a `WireError`, returning it for payload checks.
func expectWireError<T>(_ label: String, _ body: () async throws -> T) async throws -> WireError {
    do {
        _ = try await body()
    } catch let error as WireError {
        return error
    } catch {
        throw CheckFailure("\(label): expected WireError, got \(error)")
    }
    throw CheckFailure("\(label): expected WireError, but the call succeeded")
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

    // 5. Thinking-format payloads under effort "high" / "off" / "none":
    //    (a) OpenRouter `reasoning: {effort}` object and never a top-level reasoning_effort,
    //    (b) OpenAI reasoning_effort "none" only when the model advertises "none" in reasoningEfforts,
    //    (c) Z.ai effort off omits `thinking` for GLM 5.x (glm-5.3/5.4 reject `thinking.type = disabled` with HTTP 400)
    //        while GLM 4.x keeps `thinking.type = disabled`.
    func thinkingPayload(
        modelID: String,
        reasoningEfforts: [String] = [],
        effort: String?,
        thinkingFormat: WireCompat.ThinkingFormat
    ) -> [String: JSONValue] {
        OpenAIChatTransport.buildPayload(WireRequest(
            baseURL: "\(baseURL)/unused",
            apiKey: "",
            model: ModelSpec(id: modelID, name: modelID, maxOutputTokens: 8192, reasoningEfforts: reasoningEfforts),
            systemPrompt: "",
            messages: [AgentMessage(role: .user, blocks: [.text("hi")])],
            tools: [],
            effort: effort,
            compat: WireCompat(thinkingFormat: thinkingFormat)
        ))
    }

    // (a) OpenRouter reasoning object
    let openRouterHigh = thinkingPayload(modelID: "anthropic/claude-sonnet-4.7", effort: "high", thinkingFormat: .openRouterReasoning)
    try expect(
        field(openRouterHigh, "reasoning") == ["effort": "high"],
        "OpenRouter effort=high must emit reasoning.effort=high, got \(field(openRouterHigh, "reasoning"))"
    )
    try expect(
        field(openRouterHigh, "reasoning_effort") == .null,
        "OpenRouter must not emit a top-level reasoning_effort, got \(field(openRouterHigh, "reasoning_effort"))"
    )
    for offEffort in ["off", "none"] {
        let offPayload = thinkingPayload(modelID: "anthropic/claude-sonnet-4.7", effort: offEffort, thinkingFormat: .openRouterReasoning)
        try expect(
            field(offPayload, "reasoning") == ["effort": "none"],
            "OpenRouter effort=\(offEffort) must emit reasoning.effort=none, got \(field(offPayload, "reasoning"))"
        )
        try expect(
            field(offPayload, "reasoning_effort") == .null,
            "OpenRouter effort=\(offEffort) must not emit a top-level reasoning_effort, got \(field(offPayload, "reasoning_effort"))"
        )
    }
    let openRouterNoEffort = thinkingPayload(modelID: "anthropic/claude-sonnet-4.7", effort: nil, thinkingFormat: .openRouterReasoning)
    try expect(
        field(openRouterNoEffort, "reasoning") == .null && field(openRouterNoEffort, "reasoning_effort") == .null,
        "OpenRouter without an effort must omit reasoning so the model default applies, got \(field(openRouterNoEffort, "reasoning"))"
    )

    // (b) OpenAI reasoning_effort "none" is model-gated; "off" never sends one
    let openAINoneAdvertised = thinkingPayload(modelID: "gpt-5.4", reasoningEfforts: ["none", "low", "medium", "high"], effort: "none", thinkingFormat: .openAIReasoningEffort)
    try expect(
        field(openAINoneAdvertised, "reasoning_effort") == "none",
        "openAIReasoningEffort must emit reasoning_effort=none when the model advertises none, got \(field(openAINoneAdvertised, "reasoning_effort"))"
    )
    try expect(field(openAINoneAdvertised, "reasoning") == .null, "openAIReasoningEffort must never emit a `reasoning` object")
    let openAIHigh = thinkingPayload(modelID: "gpt-5.4", reasoningEfforts: ["none", "high"], effort: "high", thinkingFormat: .openAIReasoningEffort)
    try expect(
        field(openAIHigh, "reasoning_effort") == "high",
        "openAIReasoningEffort effort=high must emit reasoning_effort=high, got \(field(openAIHigh, "reasoning_effort"))"
    )
    let openAISilentCases: [(reasoningEfforts: [String], effort: String)] = [
        (["none", "low", "high"], "off"),
        (["minimal", "low", "medium", "high"], "none"),
        ([], "none"),
        ([], "off"),
    ]
    for silentCase in openAISilentCases {
        let silentPayload = thinkingPayload(modelID: "gpt-5.4", reasoningEfforts: silentCase.reasoningEfforts, effort: silentCase.effort, thinkingFormat: .openAIReasoningEffort)
        try expect(
            field(silentPayload, "reasoning_effort") == .null && field(silentPayload, "reasoning") == .null,
            "openAIReasoningEffort must omit reasoning_effort for effort=\(silentCase.effort) when reasoningEfforts=\(silentCase.reasoningEfforts), got \(field(silentPayload, "reasoning_effort"))"
        )
    }

    // (c) Z.ai: GLM 5.x omits `thinking` when off; GLM 4.x still disables it
    for glm5ID in ["glm-5.3", "glm-5.4", "zai/GLM-5.4"] {
        for offEffort in ["off", "none"] {
            let glm5Off = thinkingPayload(modelID: glm5ID, effort: offEffort, thinkingFormat: .zai)
            try expect(
                field(glm5Off, "thinking") == .null && field(glm5Off, "reasoning_effort") == .null,
                "Z.ai effort=\(offEffort) must omit thinking for \(glm5ID) (thinking.type=disabled is rejected with HTTP 400), got \(field(glm5Off, "thinking"))"
            )
        }
        let glm5High = thinkingPayload(modelID: glm5ID, effort: "high", thinkingFormat: .zai)
        try expect(
            field(glm5High, "thinking") == ["type": "enabled", "clear_thinking": false] && field(glm5High, "reasoning_effort") == "high",
            "Z.ai effort=high must still enable thinking for \(glm5ID), got \(field(glm5High, "thinking")) \(field(glm5High, "reasoning_effort"))"
        )
    }
    for offEffort in ["off", "none"] {
        let glm4Off = thinkingPayload(modelID: "glm-4.7", effort: offEffort, thinkingFormat: .zai)
        try expect(
            field(glm4Off, "thinking") == ["type": "disabled"] && field(glm4Off, "reasoning_effort") == .null,
            "Z.ai effort=\(offEffort) must still disable thinking for glm-4.7, got \(field(glm4Off, "thinking")) \(field(glm4Off, "reasoning_effort"))"
        )
    }

    // 6. listModels: `limit.context` is the last-resort context-window fallback (OpenCode-style /models), tried only
    //    after context_length / context_window / max_context_length / max_model_len; `maxOutputTokens` walks
    //    max_output_tokens -> max_completion_tokens -> top_provider.max_completion_tokens -> limit.output (ignoring <= 0).
    let discoveredModels = try await transport.listModels(
        baseURL: "\(baseURL)/models-limit-context/v1",
        apiKey: "  sk-models-test  ",
        compat: WireCompat(extraHeaders: ["X-Check-Profile": "models-limit-context"])
    )
    try expect(
        discoveredModels == [
            DiscoveredWireModel(id: "opencode/glm-5.4", displayName: "GLM 5.4", contextWindow: 200_000, maxOutputTokens: 65_536),
            DiscoveredWireModel(id: "opencode/kimi-k2.5", displayName: "Kimi K2.5", contextWindow: 262_144, maxOutputTokens: nil),
            DiscoveredWireModel(id: "opencode/gpt-5.4", displayName: "GPT-5.4", contextWindow: 400_000, maxOutputTokens: nil),
            DiscoveredWireModel(id: "opencode/no-limit", displayName: "No Limit", contextWindow: nil, maxOutputTokens: 8_192),
            DiscoveredWireModel(id: "opencode/bad-limit", displayName: "Bad Limit", contextWindow: nil, maxOutputTokens: nil),
            DiscoveredWireModel(id: "opencode/minimax-m2.5", displayName: "MiniMax M2.5", contextWindow: 204_800, maxOutputTokens: nil),
        ],
        "listModels limit.context fallback mismatch: \(discoveredModels)"
    )

    let maxOutputModels = try await transport.listModels(
        baseURL: "\(baseURL)/models-max-output/v1",
        apiKey: "sk-models-test",
        compat: WireCompat()
    )
    try expect(
        maxOutputModels == [
            DiscoveredWireModel(id: "chat/max-output", displayName: "Max Output", contextWindow: nil, maxOutputTokens: 131_072),
            DiscoveredWireModel(id: "chat/max-completion", displayName: "Max Completion", contextWindow: nil, maxOutputTokens: 64_000),
            DiscoveredWireModel(id: "chat/top-provider", displayName: "Top Provider", contextWindow: nil, maxOutputTokens: 32_768),
            DiscoveredWireModel(id: "chat/limit-output", displayName: "Limit Output", contextWindow: nil, maxOutputTokens: 16_384),
            DiscoveredWireModel(id: "chat/non-positive", displayName: "Non Positive", contextWindow: nil, maxOutputTokens: nil),
        ],
        "OpenAIChatTransport.listModels maxOutputTokens fallback mismatch: \(maxOutputModels)"
    )

    // 7. Truncated tool-call JSON detection and WireError.truncatedToolCall classification
    func makeOpenAIRouteRequest(_ route: String) -> WireRequest {
        WireRequest(
            baseURL: "\(baseURL)\(route)",
            apiKey: "sk-oai-test",
            model: ModelSpec(id: "glm-5.4", name: "GLM 5.4", maxOutputTokens: 8_192),
            systemPrompt: "System",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: sampleTools,
            effort: nil,
            compat: WireCompat()
        )
    }

    let truncLengthErr = try await collectExpectingWireError(
        transport.stream(makeOpenAIRouteRequest("/openai-truncated-length")),
        label: "OpenAI truncated edit_file with finish_reason=length"
    )
    guard case .truncatedToolCall(let truncLenTool, let truncLenStop) = truncLengthErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for finish_reason=length, got \(truncLengthErr)")
    }
    try expect(
        truncLenTool == "edit_file" && truncLenStop == "length",
        "Unexpected truncatedToolCall(length) payload: tool=\(truncLenTool) stop=\(String(describing: truncLenStop))"
    )
    try expect(WireError.isLengthStopReason("length"), "WireError.isLengthStopReason(\"length\") must be true")
    try expect(WireError.isLengthStopReason(truncLenStop), "stopReason length must classify as length stop reason")
    try expect(!RetryPolicy.default.isRetryable(truncLengthErr), "WireError.truncatedToolCall must not be retryable")

    let truncToolCallsErr = try await collectExpectingWireError(
        transport.stream(makeOpenAIRouteRequest("/openai-truncated-tool-calls")),
        label: "OpenAI truncated tool call with finish_reason=tool_calls"
    )
    guard case .truncatedToolCall(let truncTCTool, let truncTCStop) = truncToolCallsErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for finish_reason=tool_calls, got \(truncToolCallsErr)")
    }
    try expect(
        truncTCTool == "write_file" && truncTCStop == "tool_calls",
        "Unexpected truncatedToolCall(tool_calls) payload: tool=\(truncTCTool) stop=\(String(describing: truncTCStop))"
    )
    try expect(!WireError.isLengthStopReason(truncTCStop), "stopReason tool_calls must not classify as length stop reason")
    try expect(!RetryPolicy.default.isRetryable(truncToolCallsErr), "WireError.truncatedToolCall(tool_calls) must not be retryable")

    let emptyArgsLengthErr = try await collectExpectingWireError(
        transport.stream(makeOpenAIRouteRequest("/openai-length-empty-args")),
        label: "OpenAI length-truncated tool call with empty arguments"
    )
    guard case .truncatedToolCall(let emptyTool, let emptyStop) = emptyArgsLengthErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for length + empty args, got \(emptyArgsLengthErr)")
    }
    try expect(emptyTool == "edit_file" && emptyStop == "length", "Unexpected empty-args length error: \(emptyArgsLengthErr)")

    let unnamedLengthErr = try await collectExpectingWireError(
        transport.stream(makeOpenAIRouteRequest("/openai-length-unnamed-tool")),
        label: "OpenAI length-truncated unnamed tool call"
    )
    guard case .truncatedToolCall(let unnamedTool, let unnamedStop) = unnamedLengthErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for length + unnamed call, got \(unnamedLengthErr)")
    }
    try expect(unnamedTool == "tool" && unnamedStop == "length", "Unexpected unnamed length error: \(unnamedLengthErr)")

    // 8. SSE tool-call hardening: omitted index (distinct ids, distinct names without id,
    //    repeated name continuation with incomplete JSON) and reused index with a new id.
    let noIndexDistinctIDs = try await collectStream(transport.stream(makeOpenAIRouteRequest("/openai-no-index-distinct-ids")))
    try expect(
        noIndexDistinctIDs.toolCalls == [
            WirePendingToolCall(id: "call_no_idx_1", name: "read_file", argumentsJSON: "{\"path\":\"a.swift\"}"),
            WirePendingToolCall(id: "call_no_idx_2", name: "read_file", argumentsJSON: "{\"path\":\"b.swift\"}"),
        ],
        "Omitted index with distinct ids mismatch: \(noIndexDistinctIDs.toolCalls)"
    )
    for call in noIndexDistinctIDs.toolCalls {
        try expect(JSONValue.parse(call.argumentsJSON)?.object != nil, "Expected valid JSON for \(call)")
    }

    let noIndexDistinctNames = try await collectStream(transport.stream(makeOpenAIRouteRequest("/openai-no-index-distinct-names")))
    try expect(noIndexDistinctNames.toolCalls.count == 2, "Expected 2 tool calls for distinct names without id, got \(noIndexDistinctNames.toolCalls.count)")
    try expect(
        !noIndexDistinctNames.toolCalls[0].id.isEmpty
            && !noIndexDistinctNames.toolCalls[1].id.isEmpty
            && noIndexDistinctNames.toolCalls[0].id != noIndexDistinctNames.toolCalls[1].id,
        "Omitted index+id distinct-name calls must get distinct non-empty IDs: \(noIndexDistinctNames.toolCalls)"
    )
    try expect(
        noIndexDistinctNames.toolCalls[0].name == "read_file"
            && noIndexDistinctNames.toolCalls[0].argumentsJSON == "{\"path\":\"a.swift\"}"
            && noIndexDistinctNames.toolCalls[1].name == "list_files"
            && noIndexDistinctNames.toolCalls[1].argumentsJSON == "{\"recursive\":true}",
        "Omitted index+id distinct-name payloads mismatch: \(noIndexDistinctNames.toolCalls)"
    )
    for call in noIndexDistinctNames.toolCalls {
        try expect(JSONValue.parse(call.argumentsJSON)?.object != nil, "Expected valid JSON for \(call)")
    }

    let noIndexRepeatedName = try await collectStream(transport.stream(makeOpenAIRouteRequest("/openai-no-index-repeated-name")))
    try expect(noIndexRepeatedName.toolCalls.count == 1, "Repeated name while JSON incomplete must stay 1 tool call, got \(noIndexRepeatedName.toolCalls)")
    try expect(
        !noIndexRepeatedName.toolCalls[0].id.isEmpty
            && noIndexRepeatedName.toolCalls[0].name == "edit_file"
            && noIndexRepeatedName.toolCalls[0].argumentsJSON == "{\"path\":\"a.swift\",\"old_string\":\"x\",\"new_string\":\"y\"}",
        "Repeated name continuation mismatch: \(noIndexRepeatedName.toolCalls)"
    )
    try expect(JSONValue.parse(noIndexRepeatedName.toolCalls[0].argumentsJSON)?.object != nil, "Repeated name continuation JSON must parse cleanly")

    let reusedIndex = try await collectStream(transport.stream(makeOpenAIRouteRequest("/openai-reused-index")))
    try expect(
        reusedIndex.toolCalls == [
            WirePendingToolCall(id: "call_reuse_1", name: "read_file", argumentsJSON: "{\"path\":\"first.swift\"}"),
            WirePendingToolCall(id: "call_reuse_2", name: "read_file", argumentsJSON: "{\"path\":\"second.swift\"}"),
        ],
        "Reused index with new id mismatch: \(reusedIndex.toolCalls)"
    )
    for call in reusedIndex.toolCalls {
        try expect(JSONValue.parse(call.argumentsJSON)?.object != nil, "Expected valid JSON for \(call)")
    }

    let lateIndex = try await collectStream(transport.stream(makeOpenAIRouteRequest("/openai-late-index")))
    try expect(
        lateIndex.toolCalls == [
            WirePendingToolCall(id: "call_late_1", name: "edit_file", argumentsJSON: "{\"path\":\"App.swift\"}"),
            WirePendingToolCall(id: "call_late_2", name: "read_file", argumentsJSON: "{\"path\":\"B.swift\"}"),
        ],
        "Late-index tool call adoption mismatch: \(lateIndex.toolCalls)"
    )

    // 9. OpenAIChatTransport.buildPayload: preserve large maxOutputTokens (131_072) when it fits
    //    contextWindow, and clamp safely below contextWindow - estimatedInputTokens - 256 when it would overflow.
    let fitsMaxPayload = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "\(baseURL)/unused",
        apiKey: "",
        model: ModelSpec(id: "glm-5.4", name: "GLM 5.4", contextWindow: 200_000, maxOutputTokens: 131_072),
        systemPrompt: "System",
        messages: [AgentMessage(role: .user, blocks: [.text("hi")])],
        tools: [],
        effort: nil,
        compat: WireCompat()
    ))
    try expect(
        fitsMaxPayload["max_tokens"]?.int == 131_072,
        "Expected large maxOutputTokens (131_072) to be preserved when fitting contextWindow, got \(String(describing: fitsMaxPayload["max_tokens"]))"
    )

    let largePrompt = String(repeating: "a", count: 200_000)
    let clampedPayload = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "\(baseURL)/unused",
        apiKey: "",
        model: ModelSpec(id: "glm-5.4", name: "GLM 5.4", contextWindow: 150_000, maxOutputTokens: 131_072),
        systemPrompt: "System",
        messages: [AgentMessage(role: .user, blocks: [.text(largePrompt)])],
        tools: [],
        effort: nil,
        compat: WireCompat()
    ))
    var strippedForEstimate = clampedPayload
    strippedForEstimate.removeValue(forKey: "max_tokens")
    let estimatedInputTokens = WireHelpers.estimateTokens(utf8ByteCount: JSONValue.object(strippedForEstimate).data().count)
    let maxAllowedOutput = 150_000 - estimatedInputTokens - 256
    guard let clampedMaxTokens = clampedPayload["max_tokens"]?.int else {
        throw CheckFailure("Expected clamped max_tokens in buildPayload, got \(String(describing: clampedPayload["max_tokens"]))")
    }
    try expect(
        estimatedInputTokens + 131_072 > 150_000
            && clampedMaxTokens == maxAllowedOutput
            && clampedMaxTokens < 131_072
            && clampedMaxTokens <= maxAllowedOutput
            && clampedMaxTokens >= 16,
        "Expected max_tokens to clamp safely to contextWindow - estimatedInputTokens - 256 (\(maxAllowedOutput)), got \(clampedMaxTokens) (estimatedInput=\(estimatedInputTokens))"
    )

    print("PASS: OpenAIChatTransport reasoning/openRouter/zai thinking payloads, listModels maxOutputTokens, SSE tool-call hardening, truncatedToolCall, and buildPayload clamping")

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

    // Auth header selection: compat.useBearerAuth switches x-api-key to `Authorization: Bearer <trimmed key>`;
    // an Authorization supplied through compat.extraHeaders wins over both.
    func makeAuthRequest(_ wireCompat: WireCompat, apiKey: String = "  sk-ant-test-key  ") throws -> URLRequest {
        try AnthropicMessagesTransport.buildMessagesRequest(WireRequest(
            baseURL: "\(baseURL)/anthropic-unused",
            apiKey: apiKey,
            model: ModelSpec(id: "claude-sonnet-4-6", name: "Claude Sonnet", maxOutputTokens: 8192),
            systemPrompt: "System",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: "low",
            compat: wireCompat
        ))
    }
    var bearerCompat = compat
    bearerCompat.useBearerAuth = true
    let bearerRequest = try makeAuthRequest(bearerCompat)
    try expect(
        bearerRequest.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-test-key",
        "useBearerAuth must set Authorization: Bearer <trimmed key>, got \(String(describing: bearerRequest.value(forHTTPHeaderField: "Authorization")))"
    )
    try expect(bearerRequest.value(forHTTPHeaderField: "x-api-key") == nil, "useBearerAuth must omit x-api-key")
    try expect(bearerRequest.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01", "useBearerAuth must keep anthropic-version")

    let apiKeyRequest = try makeAuthRequest(compat)
    try expect(
        apiKeyRequest.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test-key",
        "useBearerAuth == false must set x-api-key to the trimmed key, got \(String(describing: apiKeyRequest.value(forHTTPHeaderField: "x-api-key")))"
    )
    try expect(apiKeyRequest.value(forHTTPHeaderField: "Authorization") == nil, "useBearerAuth == false must omit Authorization")
    try expect(apiKeyRequest.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01", "useBearerAuth == false must keep anthropic-version")

    var overrideCompat = compat
    overrideCompat.useBearerAuth = true
    overrideCompat.extraHeaders = ["Authorization": "Bearer custom-gateway-token"]
    let overrideRequest = try makeAuthRequest(overrideCompat)
    try expect(
        overrideRequest.value(forHTTPHeaderField: "Authorization") == "Bearer custom-gateway-token",
        "compat.extraHeaders Authorization must win over useBearerAuth, got \(String(describing: overrideRequest.value(forHTTPHeaderField: "Authorization")))"
    )
    try expect(overrideRequest.value(forHTTPHeaderField: "x-api-key") == nil, "compat.extraHeaders Authorization must suppress x-api-key")

    // Thinking payloads: Claude 4.7 / 5+ use adaptive thinking (thinking.type = adaptive + output_config.effort,
    // no budget_tokens); older Claude and non-Anthropic models keep budget_tokens thinking and never send output_config.
    func anthropicThinkingPayload(modelID: String, effort: String?, maxOutputTokens: Int = 16_384) -> [String: JSONValue] {
        AnthropicMessagesTransport.buildPayload(WireRequest(
            baseURL: "\(baseURL)/anthropic",
            apiKey: "",
            model: ModelSpec(id: modelID, name: modelID, maxOutputTokens: maxOutputTokens),
            systemPrompt: "System",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: effort,
            compat: compat
        ))
    }
    let adaptiveEfforts: [(effort: String, mapped: String)] = [
        ("minimal", "low"),
        ("low", "low"),
        ("medium", "medium"),
        ("high", "high"),
        ("xhigh", "xhigh"),
        ("extra-high", "xhigh"),
        ("max", "max"),
    ]
    for modelID in ["claude-opus-4-7", "claude-sonnet-4.7", "claude-sonnet-5-0"] {
        for adaptive in adaptiveEfforts {
            let payload = anthropicThinkingPayload(modelID: modelID, effort: adaptive.effort)
            try expect(
                field(payload, "thinking") == ["type": "adaptive"],
                "\(modelID) effort=\(adaptive.effort) must emit thinking.type=adaptive without budget_tokens, got \(field(payload, "thinking"))"
            )
            try expect(
                field(payload, "output_config") == ["effort": .string(adaptive.mapped)],
                "\(modelID) effort=\(adaptive.effort) must emit output_config.effort=\(adaptive.mapped), got \(field(payload, "output_config"))"
            )
        }
        for offEffort in ["off", "none"] {
            let payload = anthropicThinkingPayload(modelID: modelID, effort: offEffort)
            try expect(
                field(payload, "thinking") == .null && field(payload, "output_config") == .null,
                "\(modelID) effort=\(offEffort) must omit thinking and output_config, got \(field(payload, "thinking")) \(field(payload, "output_config"))"
            )
        }
        let noEffortPayload = anthropicThinkingPayload(modelID: modelID, effort: nil)
        try expect(
            field(noEffortPayload, "thinking") == .null && field(noEffortPayload, "output_config") == .null,
            "\(modelID) without an effort must omit thinking and output_config, got \(field(noEffortPayload, "thinking")) \(field(noEffortPayload, "output_config"))"
        )
    }

    let budgetCases: [(modelID: String, effort: String, maxOutputTokens: Int, budget: Int)] = [
        ("claude-sonnet-4-6", "medium", 16_384, 8_192),
        ("claude-sonnet-4-5", "high", 32_768, 16_384),
        ("kimi-for-coding", "medium", 16_384, 8_192),
        ("MiniMax-M2.5", "high", 32_768, 16_384),
        // budget_tokens is clamped strictly below max_tokens.
        ("claude-sonnet-4-6", "xhigh", 8_192, 8_191),
    ]
    for budgetCase in budgetCases {
        let payload = anthropicThinkingPayload(modelID: budgetCase.modelID, effort: budgetCase.effort, maxOutputTokens: budgetCase.maxOutputTokens)
        try expect(
            field(payload, "thinking") == ["type": "enabled", "budget_tokens": .int(budgetCase.budget)],
            "\(budgetCase.modelID) effort=\(budgetCase.effort) must keep thinking.type=enabled with budget_tokens=\(budgetCase.budget), got \(field(payload, "thinking"))"
        )
        try expect(
            field(payload, "output_config") == .null,
            "\(budgetCase.modelID) must not emit output_config alongside budget_tokens thinking, got \(field(payload, "output_config"))"
        )
        try expect(field(payload, "max_tokens") == .int(budgetCase.maxOutputTokens), "\(budgetCase.modelID) max_tokens mismatch, got \(field(payload, "max_tokens"))")
    }
    for modelID in ["claude-sonnet-4-6", "kimi-for-coding", "MiniMax-M2.5"] {
        for offEffort in ["off", "none"] {
            let payload = anthropicThinkingPayload(modelID: modelID, effort: offEffort)
            try expect(
                field(payload, "thinking") == .null && field(payload, "output_config") == .null,
                "\(modelID) effort=\(offEffort) must omit thinking and output_config, got \(field(payload, "thinking")) \(field(payload, "output_config"))"
            )
        }
    }

    // Classifier behind the payload branch: only Claude 4.7+ / 5+ is adaptive.
    let adaptiveClassifierCases: [(modelID: String, adaptive: Bool)] = [
        ("claude-opus-4-7", true),
        ("claude-sonnet-4.7", true),
        ("claude-sonnet-5-0", true),
        ("Claude-Opus-5", true),
        ("us.anthropic.claude-sonnet-4-7-20261101", true),
        ("claude-sonnet-4-6", false),
        ("claude-sonnet-4-5-20250929", false),
        ("claude-opus-4-1", false),
        ("claude-3-7-sonnet-latest", false),
        ("claude-haiku-4-5", false),
        ("kimi-for-coding", false),
        ("MiniMax-M2.5", false),
        ("", false),
    ]
    for classifierCase in adaptiveClassifierCases {
        try expect(
            AnthropicMessagesTransport.usesAdaptiveThinking(for: classifierCase.modelID) == classifierCase.adaptive,
            "usesAdaptiveThinking(\(classifierCase.modelID)) must be \(classifierCase.adaptive)"
        )
    }

    // listModels: max_tokens -> max_output_tokens -> limit.output (ignoring <= 0).
    let anthropicModels = try await transport.listModels(
        baseURL: "\(baseURL)/anthropic-models",
        apiKey: "sk-ant-test-key",
        compat: compat
    )
    try expect(
        anthropicModels == [
            DiscoveredWireModel(id: "claude-opus-4-7", displayName: "Claude Opus 4.7", contextWindow: 1_000_000, maxOutputTokens: 128_000),
            DiscoveredWireModel(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6", contextWindow: 200_000, maxOutputTokens: 64_000),
            DiscoveredWireModel(id: "claude-haiku-4-5", displayName: "Claude Haiku 4.5", contextWindow: nil, maxOutputTokens: 8_192),
            DiscoveredWireModel(id: "claude-zero", displayName: "Claude Zero", contextWindow: nil, maxOutputTokens: nil),
        ],
        "AnthropicMessagesTransport.listModels maxOutputTokens mismatch: \(anthropicModels)"
    )

    // Truncated tool_use closed by content_block_stop followed by message_delta(stop_reason=max_tokens) + message_stop:
    // deferred validation must preserve stopReason == "max_tokens" on WireError.truncatedToolCall.
    let truncatedAnthropicErr = try await collectExpectingWireError(
        transport.stream(WireRequest(
            baseURL: "\(baseURL)/anthropic-truncated-tool",
            apiKey: "sk-ant-test-key",
            model: ModelSpec(id: "claude-sonnet-4-6", name: "Claude Sonnet", maxOutputTokens: 16_384),
            systemPrompt: "System",
            messages: [AgentMessage(role: .user, blocks: [.text("Edit App.swift")])],
            tools: tools,
            effort: "low",
            compat: compat
        )),
        label: "Anthropic truncated tool_use with max_tokens"
    )
    guard case .truncatedToolCall(let antTruncTool, let antTruncStop) = truncatedAnthropicErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for Anthropic max_tokens truncated tool_use, got \(truncatedAnthropicErr)")
    }
    try expect(
        antTruncTool == "edit_file" && antTruncStop == "max_tokens",
        "Anthropic truncatedToolCall mismatch: tool=\(antTruncTool) stop=\(String(describing: antTruncStop))"
    )
    try expect(WireError.isLengthStopReason(antTruncStop), "Anthropic max_tokens stopReason must classify as length stop reason")
    try expect(!RetryPolicy.default.isRetryable(truncatedAnthropicErr), "Anthropic truncatedToolCall must not be retryable")

    print("PASS: AnthropicMessagesTransport bearer vs x-api-key auth headers, adaptive vs budget_tokens thinking, listModels maxOutputTokens, and deferred truncatedToolCall(max_tokens)")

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
    let responsesTransport = try WireTransports.transport(for: .openAIResponses)
    try expect(
        responsesTransport is OpenAIResponsesTransport,
        "Expected WireTransports.transport(for: .openAIResponses) to return OpenAIResponsesTransport"
    )

    print("PASS: RetryPolicy retries transient 429/503 and fails immediately on 401, Z.ai 1308/1311, and context-length 400")
}

func runOpenAIResponsesChecks(baseURL: String) async throws {
    let transport = try WireTransports.transport(for: .openAIResponses)
    try expect(
        transport is OpenAIResponsesTransport,
        "Expected .openAIResponses transport to be OpenAIResponsesTransport"
    )

    let model = ModelSpec(
        id: "muse-spark-1.3",
        name: "Spark 1.3",
        contextWindow: 1_048_576,
        maxOutputTokens: 16_384,
        supportsVision: true,
        reasoningEfforts: ["minimal", "low", "medium", "high", "xhigh", "max"],
        defaultEffort: "high"
    )
    let compat = WireCompat(
        thinkingFormat: .openAIReasoningEffort,
        reasoningReplay: .openAIEncrypted,
        extraHeaders: ["X-Check-Profile": "openai-responses"]
    )
    let tools: [WireToolDefinition] = [
        WireToolDefinition(
            name: "read_file",
            description: "Read a file",
            inputSchema: [
                "type": "object",
                "properties": ["path": ["type": "string"]],
                "required": ["path"],
            ]
        ),
    ]

    // (a) Round 1: encrypted reasoning + commentary text + multi-chunk function_call + usage + tool_calls stopReason
    let round1User = AgentMessage(
        role: .user,
        blocks: [
            .text("Inspect README.md and this screenshot."),
            .image(mimeType: "image/png", base64: "iVBORw0KGgo=", name: "screen.png"),
        ]
    )
    let r1Request = WireRequest(
        baseURL: "\(baseURL)/responses-r1/v1",
        apiKey: "sk-meta-test",
        model: model,
        systemPrompt: "You are a concise Meta coding assistant.",
        messages: [round1User],
        tools: tools,
        effort: "high",
        compat: compat
    )
    let r1 = try await collectStream(transport.stream(r1Request))
    try expect(r1.thinking == "Inspecting README first.", "Responses r1 thinkingDelta mismatch: \(r1.thinking)")
    try expect(r1.redactedThinking.count == 1, "Expected 1 redactedThinking item, got \(r1.redactedThinking.count)")
    let rawRedacted = r1.redactedThinking[0]
    try expect(!rawRedacted.contains("\n"), "Expected compact JSON in redactedThinking, got: \(rawRedacted)")
    guard let redactedJSON = JSONValue.parse(rawRedacted) else {
        throw CheckFailure("Expected valid JSON in redactedThinking, got: \(rawRedacted)")
    }
    try expect(redactedJSON["type"]?.string == "reasoning", "redactedThinking type mismatch: \(rawRedacted)")
    try expect(redactedJSON["id"]?.string == "rs_meta_1", "redactedThinking id mismatch: \(rawRedacted)")
    try expect(redactedJSON["encrypted_content"]?.string == "enc_blob_1", "redactedThinking encrypted_content mismatch: \(rawRedacted)")
    let summaryItems = redactedJSON["summary"]?.array ?? []
    try expect(
        summaryItems.count == 1
            && summaryItems[0]["type"]?.string == "summary_text"
            && summaryItems[0]["text"]?.string == "Inspecting README first.",
        "redactedThinking summary mismatch: \(rawRedacted)"
    )
    try expect(r1.text == "Checking README.md.", "Responses r1 textDelta mismatch: \(r1.text)")
    try expect(r1.toolCalls.count == 1, "Expected 1 Responses toolCallCompleted, got \(r1.toolCalls.count)")
    try expect(
        r1.toolCalls[0] == WirePendingToolCall(
            id: "call_r1",
            name: "read_file",
            argumentsJSON: "{\"path\":\"README.md\"}"
        ),
        "Responses r1 toolCallCompleted mismatch: \(r1.toolCalls[0])"
    )
    try expect(
        r1.usage == WireUsage(inputTokens: 1500, outputTokens: 280, cachedInputTokens: 1000),
        "Responses r1 usage mismatch: \(String(describing: r1.usage))"
    )
    try expect(
        r1.stopReason == "tool_calls" && r1.completedCount == 1,
        "Responses r1 stopReason mismatch: \(String(describing: r1.stopReason)) completedCount=\(r1.completedCount)"
    )

    // (b) Round 2: same-origin encrypted reasoning replay + commentary phase + function_call + function_call_output,
    // and foreign-origin reasoning stripping via MessageTransformer.
    let metaOrigin = MessageOrigin(
        endpointID: "meta",
        modelID: model.id,
        wireProtocol: .openAIResponses
    )
    let round1Assistant = AgentMessage(
        role: .assistant,
        blocks: [
            .thinking(text: r1.thinking, signature: nil, redactedData: rawRedacted),
            .text(r1.text),
            .toolCall(
                id: r1.toolCalls[0].id,
                name: r1.toolCalls[0].name,
                argumentsJSON: r1.toolCalls[0].argumentsJSON
            ),
        ],
        origin: metaOrigin,
        usage: r1.usage,
        stopReason: r1.stopReason
    )
    let round1ToolResult = AgentMessage(
        role: .toolResult,
        blocks: [
            .toolResult(
                callID: "call_r1",
                name: "read_file",
                output: "# Tivano\nREADME body",
                isError: false
            ),
        ]
    )
    let responsesTarget = MessageTransformer.Target(
        endpointID: "meta",
        model: model,
        wireProtocol: .openAIResponses,
        compat: compat
    )
    let transformedR2 = MessageTransformer.transform(
        [round1User, round1Assistant, round1ToolResult],
        target: responsesTarget
    )
    let keptSameOriginRedacted = transformedR2.flatMap(\.blocks).contains { block in
        if case .thinking(_, _, let redacted) = block, redacted == rawRedacted { return true }
        return false
    }
    try expect(keptSameOriginRedacted, "MessageTransformer must keep same-origin openAIEncrypted redactedData")

    let r2Request = WireRequest(
        baseURL: "\(baseURL)/responses-r2/v1",
        apiKey: "sk-meta-test",
        model: model,
        systemPrompt: "You are a concise Meta coding assistant.",
        messages: transformedR2,
        tools: tools,
        effort: "high",
        compat: compat
    )
    let r2 = try await collectStream(transport.stream(r2Request))
    try expect(r2.text == "README verified.", "Responses r2 text mismatch: \(r2.text)")
    try expect(r2.toolCalls.isEmpty && r2.completedCount == 1, "Responses r2 unexpected tool calls or completion count")

    let foreignAnthropicAssistant = AgentMessage(
        role: .assistant,
        blocks: [
            .thinking(text: "Foreign anthropic thought", signature: "sig_foreign", redactedData: rawRedacted),
            .text("Earlier answer from Anthropic."),
        ],
        origin: MessageOrigin(
            endpointID: "anthropic",
            modelID: "claude-sonnet-4-6",
            wireProtocol: .anthropicMessages
        )
    )
    let foreignResponsesAssistant = AgentMessage(
        role: .assistant,
        blocks: [
            .thinking(text: "Foreign responses model thought", signature: nil, redactedData: rawRedacted),
            .text("Earlier answer from another Responses model."),
        ],
        origin: MessageOrigin(
            endpointID: "openai",
            modelID: "gpt-5.4",
            wireProtocol: .openAIResponses
        )
    )
    let transformedForeign = MessageTransformer.transform(
        [
            AgentMessage(role: .user, blocks: [.text("First question")]),
            foreignAnthropicAssistant,
            AgentMessage(role: .user, blocks: [.text("Second question")]),
            foreignResponsesAssistant,
            AgentMessage(role: .user, blocks: [.text("Now Meta")]),
        ],
        target: responsesTarget
    )
    let leakedForeignRedacted = transformedForeign.flatMap(\.blocks).contains { block in
        if case .thinking(_, _, let redacted) = block, redacted != nil { return true }
        return false
    }
    try expect(!leakedForeignRedacted, "MessageTransformer must strip foreign-origin redactedData")
    let foreignStream = try await collectStream(transport.stream(WireRequest(
        baseURL: "\(baseURL)/responses-foreign/v1",
        apiKey: "sk-meta-test",
        model: model,
        systemPrompt: "You are a concise Meta coding assistant.",
        messages: transformedForeign,
        tools: [],
        effort: "medium",
        compat: compat
    )))
    try expect(foreignStream.text == "Foreign stripped ok.", "Responses foreign stream text mismatch: \(foreignStream.text)")

    func makeRouteRequest(_ route: String, withTools: Bool = true) -> WireRequest {
        WireRequest(
            baseURL: "\(baseURL)\(route)/v1",
            apiKey: "sk-meta-test",
            model: model,
            systemPrompt: "System",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: withTools ? tools : [],
            effort: "low",
            compat: compat
        )
    }

    // (c) Mid-stream response.failed, mid-stream error event, and EOF before terminal event:
    // each throws WireError and emits zero tool calls.
    _ = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-failed")),
        label: "mid-stream response.failed"
    )
    _ = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-error-event")),
        label: "mid-stream error event"
    )
    _ = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-eof")),
        label: "EOF before terminal event"
    )

    // (d) 429 rate_limit_exceeded with Retry-After: 0 retries; 429 credit_balance_exhausted fails immediately.
    let recovered429 = try await collectStream(
        transport.stream(makeRouteRequest("/responses-retry-429", withTools: false))
    )
    try expect(
        recovered429.text == "recovered-responses-429" && recovered429.completedCount == 1,
        "Expected Responses 429 rate_limit_exceeded retry to succeed, got \(recovered429.text)"
    )

    let creditErr = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-credit-429", withTools: false)),
        label: "429 credit_balance_exhausted"
    )
    try expect(!RetryPolicy.default.isRetryable(creditErr), "429 credit_balance_exhausted must not be retryable")

    // (e) response.incomplete with reason max_output_tokens while a function call is unfinished throws truncatedToolCall.
    let incompleteToolErr = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-incomplete-tool")),
        label: "response.incomplete max_output_tokens with unfinished function_call"
    )
    guard case .truncatedToolCall(let incompleteToolName, let incompleteStopReason) = incompleteToolErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall for response.incomplete max_output_tokens, got \(incompleteToolErr)")
    }
    try expect(
        incompleteToolName == "write_file" && incompleteStopReason == "length",
        "Unexpected Responses truncatedToolCall payload: tool=\(incompleteToolName) stop=\(String(describing: incompleteStopReason))"
    )
    try expect(WireError.isLengthStopReason(incompleteStopReason), "Responses max_output_tokens must map to a length stopReason")
    try expect(!RetryPolicy.default.isRetryable(incompleteToolErr), "Responses truncatedToolCall must not be retryable")

    // (f) response.incomplete (content_filter) after a finished function_call throws httpError (not truncatedToolCall) and never runs the tool.
    let filteredToolErr = try await collectExpectingWireError(
        transport.stream(makeRouteRequest("/responses-filtered-tool")),
        label: "response.incomplete content_filter with a finished function_call"
    )
    guard case .httpError(let filteredStatus, let filteredBody) = filteredToolErr else {
        throw CheckFailure("Expected WireError.httpError (and not .truncatedToolCall) for response.incomplete content_filter, got \(filteredToolErr)")
    }
    try expect(
        filteredStatus == 200 && filteredBody.contains("content_filter"),
        "Unexpected Responses content_filter httpError payload: status=\(filteredStatus) body=\(filteredBody)"
    )

    // (g) reasoning.effort "none" is sent only when the model advertises "none" in reasoningEfforts; "off" never sends one.
    func responsesReasoning(reasoningEfforts: [String], effort: String?) -> JSONValue {
        var spec = model
        spec.reasoningEfforts = reasoningEfforts
        return field(OpenAIResponsesTransport.buildPayload(WireRequest(
            baseURL: "\(baseURL)/unused",
            apiKey: "",
            model: spec,
            systemPrompt: "",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: effort,
            compat: compat
        )), "reasoning")
    }
    let noneAdvertised = responsesReasoning(reasoningEfforts: ["none", "low", "medium", "high"], effort: "none")
    try expect(
        noneAdvertised == ["summary": "auto", "effort": "none"],
        "Responses effort=none must send reasoning.effort=none when the model advertises none, got \(noneAdvertised)"
    )
    let responsesSilentCases: [(reasoningEfforts: [String], effort: String)] = [
        (["minimal", "low", "medium", "high"], "none"),
        ([], "none"),
        (["none", "low", "high"], "off"),
    ]
    for silentCase in responsesSilentCases {
        let silentReasoning = responsesReasoning(reasoningEfforts: silentCase.reasoningEfforts, effort: silentCase.effort)
        try expect(
            silentReasoning == ["summary": "auto"],
            "Responses must omit reasoning.effort for effort=\(silentCase.effort) when reasoningEfforts=\(silentCase.reasoningEfforts), got \(silentReasoning)"
        )
    }
    let responsesHigh = responsesReasoning(reasoningEfforts: ["none", "high"], effort: "high")
    try expect(
        responsesHigh == ["summary": "auto", "effort": "high"],
        "Responses effort=high must send reasoning.effort=high, got \(responsesHigh)"
    )
    print("PASS: OpenAIResponsesTransport reasoning.effort=none is model-gated and off/none-without-support omits the effort")

    // (h) listModels: max_output_tokens / limit.output discovery (ignoring <= 0).
    let responsesModels = try await transport.listModels(
        baseURL: "\(baseURL)/responses-models/v1",
        apiKey: "sk-meta-test",
        compat: compat
    )
    try expect(
        responsesModels == [
            DiscoveredWireModel(id: "gpt-5.4", displayName: "GPT-5.4", contextWindow: 400_000, maxOutputTokens: 128_000),
            DiscoveredWireModel(id: "muse-spark-1.3", displayName: "Spark 1.3", contextWindow: 1_048_576, maxOutputTokens: 65_536),
            DiscoveredWireModel(id: "responses-zero", displayName: "Responses Zero", contextWindow: nil, maxOutputTokens: nil),
        ],
        "OpenAIResponsesTransport.listModels maxOutputTokens mismatch: \(responsesModels)"
    )

    print("PASS: OpenAIResponsesTransport encrypted reasoning replay, commentary phase, terminal-gated tools, SSE errors/EOF/incomplete, listModels maxOutputTokens, and 429 retry rules")
}

func runGeminiChecks(baseURL: String) async throws {
    let fastRetry = RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.05)
    let transport = GeminiNativeTransport(retryPolicy: fastRetry)
    let geminiAPIKey = "gemini-test-key"
    let geminiSystemPrompt = "You are a concise Gemini assistant."
    let geminiCompat = WireCompat(extraHeaders: ["X-Check-Profile": "gemini-native"])
    let geminiModel = ModelSpec(id: "gemini-2.5-pro", name: "Gemini 2.5 Pro", maxOutputTokens: 8192, supportsVision: true)
    let geminiBaseURL = "\(baseURL)/gemini-ok/v1beta"

    // (a) Capability helpers
    func makeEndpoint(_ presetKind: BuiltInPresetKind?, baseURL: String) -> BYOKEndpoint {
        BYOKEndpoint(
            id: "endpoint-check",
            name: "Endpoint Check",
            presetKind: presetKind,
            baseURL: baseURL,
            wireProtocol: .openAIChat,
            auth: .none
        )
    }
    let googleBaseURL = "https://generativelanguage.googleapis.com/v1beta"
    let googleEndpoint = makeEndpoint(nil, baseURL: googleBaseURL)
    let openAIEndpoint = makeEndpoint(.openai, baseURL: "https://api.openai.com/v1")

    try expect(GeminiNativeTransport.isGoogleGeminiEndpoint(googleEndpoint), "Google host must be detected as a Gemini endpoint")
    try expect(
        GeminiNativeTransport.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "https://GenerativeLanguage.googleapis.com/v1beta/openai/")),
        "Gemini host match must be case-insensitive and path-independent"
    )
    try expect(
        GeminiNativeTransport.isGoogleGeminiEndpoint(makeEndpoint(.gemini, baseURL: "https://proxy.example.invalid/gemini")),
        "presetKind .gemini must match regardless of host"
    )
    try expect(
        GeminiNativeTransport.isGoogleGeminiEndpoint(makeEndpoint(.openai, baseURL: "https://generativelanguage.googleapis.com/v1beta")),
        "Google host must match even with a foreign presetKind"
    )
    try expect(!GeminiNativeTransport.isGoogleGeminiEndpoint(openAIEndpoint), "OpenAI endpoint must not match Gemini")
    try expect(
        !GeminiNativeTransport.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "https://generativelanguage.googleapis.com.example.invalid/v1beta")),
        "Look-alike host must not match Gemini"
    )
    try expect(!GeminiNativeTransport.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "")), "Empty baseURL must not match Gemini")

    let multimodalModels = ["gemini-2.5-pro", "models/gemini-2.5-flash", "  Gemini-2.5-Pro  ", "gemini-2.0-flash-exp", "gemini-2.5-flash-lite"]
    let nonMultimodalModels = [
        "gemini-embedding-001", "models/gemini-embedding-001", "embedding-gemini-001", "aqa-model",
        "imagen-4.0-generate-001", "veo-2.0-generate-001", "gemini-2.5-flash-preview-tts", "lyria-001",
        "whisper-1", "audio-only-gemini", "gpt-4o", "text-embedding-004", "", "   ",
    ]
    for modelID in multimodalModels {
        try expect(GeminiNativeTransport.isMultimodalGeminiModel(modelID), "Expected multimodal Gemini model: \(modelID)")
    }
    for modelID in nonMultimodalModels {
        try expect(!GeminiNativeTransport.isMultimodalGeminiModel(modelID), "Expected non-multimodal model: \(modelID)")
    }

    try expect(
        GeminiNativeTransport.supportsNativeVideo(endpoint: googleEndpoint, modelID: "gemini-2.5-pro", supportsVision: nil),
        "Nil supportsVision must default to supporting native video"
    )
    try expect(
        GeminiNativeTransport.supportsNativeVideo(endpoint: googleEndpoint, modelID: "models/gemini-2.5-pro", supportsVision: true),
        "Google endpoint + Gemini model must support native video"
    )
    try expect(
        !GeminiNativeTransport.supportsNativeVideo(endpoint: googleEndpoint, modelID: "gemini-2.5-pro", supportsVision: false),
        "supportsVision == false must reject native video"
    )
    try expect(
        !GeminiNativeTransport.supportsNativeVideo(endpoint: openAIEndpoint, modelID: "gemini-2.5-pro", supportsVision: true),
        "Non-Gemini endpoint must reject native video"
    )
    for modelID in ["gemini-embedding-001", "imagen-4.0-generate-001", "veo-2.0-generate-001", "gpt-4o"] {
        try expect(
            !GeminiNativeTransport.supportsNativeVideo(endpoint: googleEndpoint, modelID: modelID, supportsVision: true),
            "Non-multimodal model must reject native video: \(modelID)"
        )
    }

    // (b) URL builders
    let googleRoot = try GeminiNativeTransport.apiRootComponents(from: googleBaseURL)
    try expect(
        googleRoot == GeminiNativeTransport.APIRootComponents(
            origin: "https://generativelanguage.googleapis.com", pathPrefix: "", apiVersion: "v1beta"
        ),
        "Unexpected Gemini API root: \(googleRoot)"
    )
    for variant in [
        "https://generativelanguage.googleapis.com/v1beta/openai",
        "https://generativelanguage.googleapis.com/v1beta/openai/",
        "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
        "https://generativelanguage.googleapis.com/v1beta/chat/completions/",
    ] {
        let root = try GeminiNativeTransport.apiRootComponents(from: variant)
        try expect(root == googleRoot, "OpenAI-compatible URL \(variant) must collapse to the bare v1beta root, got \(root)")
    }
    let bareRoot = try GeminiNativeTransport.apiRootComponents(from: "https://generativelanguage.googleapis.com/")
    try expect(bareRoot.apiVersion == "v1beta" && bareRoot.pathPrefix == "", "Bare origin must default to v1beta")
    let v1Root = try GeminiNativeTransport.apiRootComponents(from: "https://generativelanguage.googleapis.com/v1")
    try expect(v1Root.apiVersion == "v1" && v1Root.pathPrefix == "", "Explicit v1 must be preserved")
    let alphaRoot = try GeminiNativeTransport.apiRootComponents(from: "https://generativelanguage.googleapis.com/v1alpha")
    try expect(alphaRoot.apiVersion == "v1alpha", "Explicit v1alpha must be preserved")
    let proxyRoot = try GeminiNativeTransport.apiRootComponents(from: "https://proxy.example.invalid/gemini/")
    try expect(
        proxyRoot == GeminiNativeTransport.APIRootComponents(
            origin: "https://proxy.example.invalid", pathPrefix: "/gemini", apiVersion: "v1beta"
        ),
        "Path prefixes must be preserved with a default v1beta, got \(proxyRoot)"
    )
    let proxyV1Root = try GeminiNativeTransport.apiRootComponents(from: "https://proxy.example.invalid/v1/openai/chat/completions")
    try expect(
        proxyV1Root == GeminiNativeTransport.APIRootComponents(
            origin: "https://proxy.example.invalid", pathPrefix: "", apiVersion: "v1"
        ),
        "chat/completions and openai suffixes must be stripped, got \(proxyV1Root)"
    )
    try expectTransportThrow("empty baseURL") { try GeminiNativeTransport.apiRootComponents(from: "") }
    try expectTransportThrow("schemeless baseURL") { try GeminiNativeTransport.apiRootComponents(from: "no-scheme.example.invalid/v1beta") }

    let googleUploadURL = try GeminiNativeTransport.uploadURL(from: googleBaseURL)
    try expect(
        googleUploadURL.absoluteString == "https://generativelanguage.googleapis.com/upload/v1beta/files",
        "Unexpected upload URL: \(googleUploadURL)"
    )
    let openAIUploadURL = try GeminiNativeTransport.uploadURL(from: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions/")
    try expect(openAIUploadURL == googleUploadURL, "OpenAI-compatible base URL must yield the same upload URL, got \(openAIUploadURL)")
    let proxyUploadURL = try GeminiNativeTransport.uploadURL(from: "https://proxy.example.invalid/gemini")
    try expect(
        proxyUploadURL.absoluteString == "https://proxy.example.invalid/upload/gemini/v1beta/files",
        "Unexpected proxied upload URL: \(proxyUploadURL)"
    )
    let loopbackUploadURL = try GeminiNativeTransport.uploadURL(from: geminiBaseURL)
    try expect(
        loopbackUploadURL.absoluteString == "\(baseURL)/upload/gemini-ok/v1beta/files",
        "Loopback upload URL must match the server route, got \(loopbackUploadURL)"
    )

    let expectedFileURL = "https://generativelanguage.googleapis.com/v1beta/files/abc-123"
    for fileName in ["files/abc-123", "abc-123", "/files/abc-123", "/v1beta/files/abc-123", "v1/files/abc-123", "v1alpha/files/abc-123", " files/abc-123 "] {
        let statusURL = try GeminiNativeTransport.fileURL(from: googleBaseURL, fileName: fileName)
        try expect(statusURL.absoluteString == expectedFileURL, "fileURL(\(fileName)) mismatch: \(statusURL)")
    }
    let proxiedFileURL = try GeminiNativeTransport.fileURL(from: "https://proxy.example.invalid/gemini", fileName: "xyz")
    try expect(
        proxiedFileURL.absoluteString == "https://proxy.example.invalid/gemini/v1beta/files/xyz",
        "fileURL must keep the path prefix and add files/, got \(proxiedFileURL)"
    )
    let loopbackFileURL = try GeminiNativeTransport.fileURL(from: geminiBaseURL, fileName: "files/vid-ok-1")
    try expect(
        loopbackFileURL.absoluteString == "\(baseURL)/gemini-ok/v1beta/files/vid-ok-1",
        "Loopback file URL must match the server poll route, got \(loopbackFileURL)"
    )
    try expectTransportThrow("empty file name") { try GeminiNativeTransport.fileURL(from: googleBaseURL, fileName: "") }
    try expectTransportThrow("blank file name") { try GeminiNativeTransport.fileURL(from: googleBaseURL, fileName: "   ") }
    try expectTransportThrow("slash-only file name") { try GeminiNativeTransport.fileURL(from: googleBaseURL, fileName: "/") }
    try expectTransportThrow("version-only file name") { try GeminiNativeTransport.fileURL(from: googleBaseURL, fileName: "/v1beta/") }

    let expectedStreamURL = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse"
    for modelID in ["gemini-2.5-pro", "models/gemini-2.5-pro", "Models/gemini-2.5-pro", "  models/gemini-2.5-pro  "] {
        let streamURL = try GeminiNativeTransport.generateContentURL(from: googleBaseURL, modelID: modelID)
        try expect(streamURL.absoluteString == expectedStreamURL, "generateContentURL(\(modelID)) mismatch: \(streamURL)")
    }
    let openAIStreamURL = try GeminiNativeTransport.generateContentURL(from: "https://generativelanguage.googleapis.com/v1beta/openai", modelID: "gemini-2.5-pro")
    try expect(openAIStreamURL.absoluteString == expectedStreamURL, "OpenAI-compatible base URL must yield the same stream URL, got \(openAIStreamURL)")
    let encodedStreamURL = try GeminiNativeTransport.generateContentURL(from: googleBaseURL, modelID: "gemini 2.5 pro")
    try expect(
        encodedStreamURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini%202.5%20pro:streamGenerateContent?alt=sse",
        "Model IDs must be percent-encoded in the path, got \(encodedStreamURL)"
    )
    let loopbackStreamURL = try GeminiNativeTransport.generateContentURL(from: geminiBaseURL, modelID: geminiModel.id)
    try expect(
        loopbackStreamURL.absoluteString == "\(baseURL)/gemini-ok/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
        "Loopback stream URL must match the server route, got \(loopbackStreamURL)"
    )
    try expectTransportThrow("empty model ID") { try GeminiNativeTransport.generateContentURL(from: googleBaseURL, modelID: "") }
    try expectTransportThrow("models/ prefix only") { try GeminiNativeTransport.generateContentURL(from: googleBaseURL, modelID: "models/") }

    // (c) sanitizeSchema strips $schema and additionalProperties at every depth
    let rawSchema: JSONValue = [
        "type": "object",
        "$schema": "http://json-schema.org/draft-07/schema#",
        "additionalProperties": false,
        "properties": [
            "path": ["type": "string", "$schema": "nested", "additionalProperties": true],
            "options": [
                "type": "object",
                "additionalProperties": ["type": "string"],
                "properties": [
                    "tags": [
                        "type": "array",
                        "$schema": "deeper",
                        "items": [
                            "type": "object",
                            "additionalProperties": ["type": "number"],
                            "properties": ["id": ["type": "integer"]],
                        ],
                    ],
                ],
            ],
        ],
        "required": ["path"],
    ]
    let sanitizedSchema: JSONValue = [
        "type": "object",
        "properties": [
            "path": ["type": "string"],
            "options": [
                "type": "object",
                "properties": [
                    "tags": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": ["id": ["type": "integer"]],
                        ],
                    ],
                ],
            ],
        ],
        "required": ["path"],
    ]
    try expect(
        GeminiNativeTransport.sanitizeSchema(rawSchema) == sanitizedSchema,
        "sanitizeSchema must strip $schema and additionalProperties recursively: \(GeminiNativeTransport.sanitizeSchema(rawSchema))"
    )
    try expect(
        GeminiNativeTransport.sanitizeSchema(.string("additionalProperties")) == .string("additionalProperties"),
        "sanitizeSchema must leave non-object values untouched"
    )
    try expect(
        GeminiNativeTransport.sanitizeSchema(.array([.int(1), .string("$schema"), .null])) == .array([.int(1), .string("$schema"), .null]),
        "sanitizeSchema must only strip object keys, not array string elements"
    )
    try expect(GeminiNativeTransport.sanitizeSchema(.null) == .null, "sanitizeSchema must pass through null")

    // (d) MessageTransformer keeps .video only when native video is supported and a file URI exists
    var geminiTarget = MessageTransformer.Target(
        endpointID: "gemini-check",
        model: geminiModel,
        wireProtocol: .openAIChat,
        compat: geminiCompat,
        supportsNativeVideo: true
    )
    let imageBlock = AgentContentBlock.image(mimeType: "image/png", base64: "iVBORw0KGgo=", name: "frame.png")
    let nativeVideoBlock = AgentContentBlock.video(mimeType: "video/mp4", fileURI: "\(baseURL)/gemini-ok/v1beta/files/vid-ok-1", name: "clip.mp4")
    let videoMessage = AgentMessage(role: .user, blocks: [.text("Describe it."), nativeVideoBlock, imageBlock])
    let keptVideo = MessageTransformer.transform([videoMessage], target: geminiTarget)
    try expect(
        keptVideo.count == 1 && keptVideo[0].blocks == [.text("Describe it."), nativeVideoBlock, imageBlock],
        "supportsNativeVideo must preserve .video with a non-empty fileURI, got \(keptVideo.flatMap(\.blocks))"
    )
    geminiTarget.supportsNativeVideo = false
    let downgradedVideo = MessageTransformer.transform([videoMessage], target: geminiTarget)
    try expect(
        downgradedVideo.count == 1 && downgradedVideo[0].blocks == [.text("Describe it."), .text("[Attached video: clip.mp4]"), imageBlock],
        "!supportsNativeVideo must downgrade .video to a text placeholder, got \(downgradedVideo.flatMap(\.blocks))"
    )
    geminiTarget.supportsNativeVideo = true
    for missingURI in [nil, ""] as [String?] {
        let missingVideo = AgentMessage(role: .user, blocks: [.video(mimeType: "video/mp4", fileURI: missingURI, name: "clip.mp4")])
        let downgraded = MessageTransformer.transform([missingVideo], target: geminiTarget)
        try expect(
            downgraded.count == 1 && downgraded[0].blocks == [.text("[Attached video: clip.mp4]")],
            "Missing or empty fileURI must downgrade .video even when native video is supported, got \(downgraded.flatMap(\.blocks))"
        )
    }

    // Request construction: fileData video, inlineData image, model role, same-role merging, and replay rules.
    func makePayload(
        _ messages: [AgentMessage],
        systemPrompt: String = "You are a concise Gemini assistant.",
        tools: [WireToolDefinition] = [],
        compat: WireCompat
    ) -> [String: JSONValue] {
        GeminiNativeTransport.buildPayload(WireRequest(
            baseURL: geminiBaseURL,
            apiKey: geminiAPIKey,
            model: geminiModel,
            systemPrompt: systemPrompt,
            messages: messages,
            tools: tools,
            effort: nil,
            compat: compat
        ))
    }
    let payloadWithVideo = makePayload([videoMessage], compat: geminiCompat)
    let payloadParts = payloadWithVideo["contents"]?[0]?["parts"]?.array ?? []
    try expect(
        payloadWithVideo["contents"]?.array?.count == 1 && payloadWithVideo["contents"]?[0]?["role"]?.string == "user",
        "Gemini contents must carry the user role once, got \(String(describing: payloadWithVideo["contents"]))"
    )
    try expect(payloadParts.count == 3, "Expected text + fileData + inlineData parts, got \(payloadParts)")
    try expect(payloadParts[0] == ["text": "Describe it."], "Gemini text part mismatch: \(payloadParts[0])")
    try expect(
        payloadParts[1] == ["fileData": ["mimeType": "video/mp4", "fileUri": .string("\(baseURL)/gemini-ok/v1beta/files/vid-ok-1")]],
        "Gemini .video must serialize as fileData with fileUri, got \(payloadParts[1])"
    )
    try expect(
        payloadParts[2] == ["inlineData": ["mimeType": "image/png", "data": "iVBORw0KGgo="]],
        "Gemini .image must serialize as inlineData, got \(payloadParts[2])"
    )
    let payloadSystem = payloadWithVideo["systemInstruction"] ?? .null
    try expect(
        payloadSystem == ["parts": [["text": "You are a concise Gemini assistant."]]],
        "Gemini systemInstruction mismatch: \(payloadSystem)"
    )
    let payloadGenerationConfig = payloadWithVideo["generationConfig"] ?? .null
    try expect(
        payloadWithVideo["tools"] == nil && payloadGenerationConfig == ["maxOutputTokens": 8192],
        "Gemini payload must omit empty tools and cap maxOutputTokens, got \(payloadGenerationConfig)"
    )
    var omitCompat = geminiCompat
    omitCompat.maxTokensField = .omit
    let omittedTokens = makePayload([videoMessage], compat: omitCompat)
    try expect(omittedTokens["generationConfig"] == nil, "maxTokensField .omit must drop Gemini generationConfig")
    let payloadWithoutURI = makePayload(
        [AgentMessage(role: .user, blocks: [.video(mimeType: "video/mp4", fileURI: nil, name: "clip.mp4")])],
        compat: geminiCompat
    )
    let placeholderParts = payloadWithoutURI["contents"]?[0]?["parts"]?.array ?? []
    try expect(
        placeholderParts == [["text": "[Attached video: clip.mp4]"]],
        "A .video block without a file URI must serialize as a single text placeholder, got \(placeholderParts)"
    )
    let mergedPayload = makePayload(
        [
            AgentMessage(role: .user, blocks: [.text("a")]),
            AgentMessage(role: .user, blocks: [.text("b")]),
            AgentMessage(
                role: .assistant,
                blocks: [
                    .text("c"),
                    .thinking(text: "unsigned", signature: nil, redactedData: nil),
                    .thinking(text: "signed", signature: "sig_replay", redactedData: nil)
                ]
            ),
            AgentMessage(role: .user, blocks: [.text("")]),
        ],
        systemPrompt: "   ",
        compat: geminiCompat
    )
    let mergedContents = mergedPayload["contents"]?.array ?? []
    try expect(mergedContents.count == 2, "Adjacent same-role messages must merge and empty messages must drop, got \(mergedContents)")
    let mergedUserParts = mergedContents[0]["parts"]?.array ?? []
    let mergedModelParts = mergedContents[1]["parts"]?.array ?? []
    try expect(
        mergedContents[0]["role"]?.string == "user" && mergedUserParts == [["text": "a"], ["text": "b"]],
        "Gemini user merge mismatch: \(mergedContents[0])"
    )
    try expect(
        mergedContents[1]["role"]?.string == "model"
            && mergedModelParts == [["text": "c"], ["thought": true, "thoughtSignature": "sig_replay", "text": "signed"]],
        "Assistant must map to model role and only replay signed thinking, got \(mergedContents[1])"
    )
    try expect(mergedPayload["systemInstruction"] == nil, "Blank system prompt must omit systemInstruction")

    // thinkingConfig by model family and effort, gated on the .openAIReasoningEffort thinking format: Gemini 3 sends
    // thinkingLevel + includeThoughts, Gemini 2.5 sends thinkingBudget + includeThoughts, and "off"/"none" means
    // thinkingBudget 0 on 2.5 flash/lite but no thinkingConfig at all on 2.5 Pro and Gemini 3.
    func geminiGenerationConfig(
        modelID: String,
        effort: String?,
        thinkingFormat: WireCompat.ThinkingFormat = .openAIReasoningEffort
    ) -> JSONValue {
        field(GeminiNativeTransport.buildPayload(WireRequest(
            baseURL: geminiBaseURL,
            apiKey: geminiAPIKey,
            model: ModelSpec(id: modelID, name: modelID, maxOutputTokens: 8192, supportsVision: true),
            systemPrompt: "",
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: effort,
            compat: WireCompat(thinkingFormat: thinkingFormat)
        )), "generationConfig")
    }
    let gemini3High = geminiGenerationConfig(modelID: "gemini-3-pro", effort: "high")
    try expect(
        gemini3High == ["maxOutputTokens": 8192, "thinkingConfig": ["thinkingLevel": "HIGH", "includeThoughts": true]],
        "gemini-3-pro effort=high must set thinkingConfig.thinkingLevel=HIGH with includeThoughts, got \(gemini3High)"
    )
    let gemini3Low = geminiGenerationConfig(modelID: "gemini-3-pro", effort: "low")
    try expect(
        gemini3Low == ["maxOutputTokens": 8192, "thinkingConfig": ["thinkingLevel": "LOW", "includeThoughts": true]],
        "gemini-3-pro effort=low must set thinkingConfig.thinkingLevel=LOW with includeThoughts, got \(gemini3Low)"
    )
    for offEffort in ["off", "none"] {
        let gemini3Off = geminiGenerationConfig(modelID: "gemini-3-pro", effort: offEffort)
        try expect(gemini3Off == ["maxOutputTokens": 8192], "gemini-3-pro effort=\(offEffort) must omit thinkingConfig, got \(gemini3Off)")
        let flashOff = geminiGenerationConfig(modelID: "gemini-2.5-flash", effort: offEffort)
        try expect(
            flashOff == ["maxOutputTokens": 8192, "thinkingConfig": ["thinkingBudget": 0]],
            "gemini-2.5-flash effort=\(offEffort) must set thinkingBudget=0, got \(flashOff)"
        )
        let proOff = geminiGenerationConfig(modelID: "gemini-2.5-pro", effort: offEffort)
        try expect(proOff == ["maxOutputTokens": 8192], "gemini-2.5-pro effort=\(offEffort) must omit thinkingConfig, got \(proOff)")
    }
    let proHigh = geminiGenerationConfig(modelID: "gemini-2.5-pro", effort: "high")
    try expect(
        proHigh == ["maxOutputTokens": 8192, "thinkingConfig": ["thinkingBudget": 16_384, "includeThoughts": true]],
        "gemini-2.5-pro effort=high must set thinkingBudget=16384 with includeThoughts, got \(proHigh)"
    )
    // thinkingFormat .none suppresses thinkingConfig even with an effort set, leaving only maxOutputTokens.
    let suppressedThinkingCases: [(modelID: String, effort: String)] = [
        ("gemini-3-pro", "high"),
        ("gemini-2.5-flash", "off"),
        ("gemini-2.5-pro", "high"),
    ]
    for suppressedCase in suppressedThinkingCases {
        let suppressed = geminiGenerationConfig(modelID: suppressedCase.modelID, effort: suppressedCase.effort, thinkingFormat: .none)
        try expect(
            suppressed == ["maxOutputTokens": 8192],
            "thinkingFormat .none must omit thinkingConfig for \(suppressedCase.modelID) effort=\(suppressedCase.effort), got \(suppressed)"
        )
    }
    print("PASS: GeminiNativeTransport thinkingConfig thinkingLevel/thinkingBudget shapes, off handling per model family, and thinkingFormat gate")

    let streamRequest = try GeminiNativeTransport.buildGenerateContentRequest(WireRequest(
        baseURL: geminiBaseURL,
        apiKey: geminiAPIKey,
        model: geminiModel,
        systemPrompt: geminiSystemPrompt,
        messages: [videoMessage],
        tools: [WireToolDefinition(name: "read_file", description: "Read a file", inputSchema: rawSchema)],
        effort: "high",
        compat: geminiCompat
    ))
    try expect(streamRequest.httpMethod == "POST", "Gemini generateContent request must be POST")
    try expect(
        streamRequest.url?.absoluteString == "\(baseURL)/gemini-ok/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
        "Gemini request URL mismatch: \(String(describing: streamRequest.url))"
    )
    try expect(streamRequest.value(forHTTPHeaderField: "x-goog-api-key") == geminiAPIKey, "Gemini request must carry x-goog-api-key")
    try expect(streamRequest.value(forHTTPHeaderField: "Content-Type") == "application/json", "Gemini request Content-Type mismatch")
    try expect(streamRequest.value(forHTTPHeaderField: "Accept") == "text/event-stream", "Gemini request Accept mismatch")
    try expect(streamRequest.value(forHTTPHeaderField: "X-Check-Profile") == "gemini-native", "Gemini request must apply compat extra headers")
    try expect(
        JSONValue.parse(streamRequest.httpBody ?? Data())?["tools"]?[0]?["functionDeclarations"]?[0]?["parameters"] == sanitizedSchema,
        "Gemini wire body must carry the sanitized tool schema"
    )

    // (e) Full loopback flow: resumable upload -> PROCESSING/ACTIVE polling -> native stream -> remote DELETE
    let videoBytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("transport-check-\(UUID().uuidString).mp4")
    try videoBytes.write(to: videoURL)
    defer { try? FileManager.default.removeItem(at: videoURL) }

    func upload(_ route: String, displayName: String, maxPollAttempts: Int = 120) async throws -> GeminiUploadedFile {
        try await GeminiNativeTransport.uploadVideo(
            at: videoURL,
            mimeType: "video/mp4",
            displayName: displayName,
            baseURL: "\(baseURL)\(route)",
            apiKey: geminiAPIKey,
            compat: geminiCompat,
            pollInterval: .milliseconds(10),
            maxPollAttempts: maxPollAttempts
        )
    }

    let missingFileError = try await expectWireError("missing video file") {
        try await GeminiNativeTransport.uploadVideo(
            at: URL(fileURLWithPath: "/nonexistent/transport-check-\(UUID().uuidString).mp4"),
            mimeType: "video/mp4",
            displayName: "missing.mp4",
            baseURL: geminiBaseURL,
            apiKey: geminiAPIKey,
            compat: geminiCompat
        )
    }
    guard case .transport = missingFileError else {
        throw CheckFailure("Expected .transport for a missing video file, got \(missingFileError)")
    }
    let directoryError = try await expectWireError("directory as video") {
        try await GeminiNativeTransport.uploadVideo(
            at: FileManager.default.temporaryDirectory,
            mimeType: "video/mp4",
            displayName: "folder.mp4",
            baseURL: geminiBaseURL,
            apiKey: geminiAPIKey,
            compat: geminiCompat
        )
    }
    guard case .httpError(let directoryStatus, let directoryBody) = directoryError,
          directoryStatus == 400, directoryBody.contains("Video file is unreadable") else {
        throw CheckFailure("Expected httpError 400 for a directory path, got \(directoryError)")
    }
    let noURLError = try await expectWireError("missing X-Goog-Upload-URL") {
        try await upload("/gemini-no-url/v1beta", displayName: "clip.mp4")
    }
    guard case .httpError(let noURLStatus, let noURLBody) = noURLError,
          noURLStatus == 200, noURLBody.contains("X-Goog-Upload-URL") else {
        throw CheckFailure("Expected httpError for a missing X-Goog-Upload-URL header, got \(noURLError)")
    }

    let uploaded = try await upload("/gemini-ok/v1beta", displayName: "clip \"draft\".mp4")
    try expect(
        uploaded == GeminiUploadedFile(
            name: "files/vid-ok-1",
            uri: "\(baseURL)/gemini-ok/v1beta/files/vid-ok-1",
            mimeType: "video/mp4",
            state: "ACTIVE"
        ),
        "Uploaded video metadata mismatch after PROCESSING -> ACTIVE polling: \(uploaded)"
    )

    let streamMessages = MessageTransformer.transform(
        [
            AgentMessage(
                role: .user,
                blocks: [
                    .text("Describe this clip and screenshot."),
                    .image(mimeType: "image/png", base64: "iVBORw0KGgo=", name: "frame.png"),
                    .video(mimeType: uploaded.mimeType, fileURI: uploaded.uri, name: "clip.mp4"),
                ]
            ),
        ],
        target: geminiTarget
    )
    let geminiStream = try await collectStream(transport.stream(WireRequest(
        baseURL: geminiBaseURL,
        apiKey: geminiAPIKey,
        model: geminiModel,
        systemPrompt: geminiSystemPrompt,
        messages: streamMessages,
        tools: [WireToolDefinition(name: "read_file", description: "Read a file", inputSchema: rawSchema)],
        effort: "high",
        compat: geminiCompat
    )))
    try expect(geminiStream.thinking == "Analyzing video.", "Gemini thinkingDelta mismatch: \(geminiStream.thinking)")
    try expect(geminiStream.signature == "sig_think_1", "Gemini thoughtSignature mismatch: \(geminiStream.signature)")
    try expect(geminiStream.redactedThinking.isEmpty, "Gemini must not emit redactedThinking")
    try expect(geminiStream.text == "The video shows a design.", "Gemini textDelta mismatch: \(geminiStream.text)")
    try expect(
        geminiStream.toolCalls == [WirePendingToolCall(id: "call_g1", name: "read_file", argumentsJSON: "{\"path\":\"clip.mp4\"}")],
        "Gemini toolCallCompleted mismatch: \(geminiStream.toolCalls)"
    )
    try expect(
        geminiStream.usage == WireUsage(inputTokens: 1500, outputTokens: 200, cachedInputTokens: 700),
        "Gemini usageMetadata mismatch (expected candidates 120 + thoughts 80 output, 700 cached): \(String(describing: geminiStream.usage))"
    )
    try expect(geminiStream.stopReason == "STOP" && geminiStream.completedCount == 1, "Gemini stopReason mismatch: \(String(describing: geminiStream.stopReason))")
    try expect(geminiStream.eventKinds.first == "thinking", "Gemini must emit thinking deltas first, got \(geminiStream.eventKinds)")
    try expect(
        Array(geminiStream.eventKinds.suffix(3)) == ["tool", "usage", "completed"],
        "Gemini must emit tool, usage, completed exactly once at the end in order, got \(geminiStream.eventKinds)"
    )
    try expect(
        geminiStream.eventKinds.dropLast(3).allSatisfy { $0 == "thinking" || $0 == "signature" || $0 == "text" },
        "Gemini must stream only thinking/signature/text deltas before the terminal events, got \(geminiStream.eventKinds)"
    )

    // Remote cleanup: an invalid name is a no-op and the uploaded file is deleted by name.
    await GeminiNativeTransport.deleteFile(named: "", baseURL: geminiBaseURL, apiKey: geminiAPIKey, compat: geminiCompat)
    await GeminiNativeTransport.deleteFile(named: uploaded.name, baseURL: geminiBaseURL, apiKey: geminiAPIKey, compat: geminiCompat)

    // (f) Poll state FAILED -> httpError 422 + automatic remote DELETE (server-verified below)
    let failedPollError = try await expectWireError("FAILED poll state") {
        try await upload("/gemini-fail/v1beta", displayName: "broken.mp4")
    }
    guard case .httpError(let failedStatus, let failedBody) = failedPollError,
          failedStatus == 422, failedBody.contains("Video processing failed: unsupported codec") else {
        throw CheckFailure("Expected httpError 422 with the API message for a FAILED poll, got \(failedPollError)")
    }
    // Upload response already FAILED: fallback message, no polling, remote DELETE.
    let immediateError = try await expectWireError("upload response FAILED") {
        try await upload("/gemini-fail-immediate/v1beta", displayName: "broken-immediate.mp4")
    }
    guard case .httpError(let immediateStatus, let immediateBody) = immediateError,
          immediateStatus == 422, immediateBody == "Gemini failed to process uploaded video broken-immediate.mp4." else {
        throw CheckFailure("Expected fallback httpError 422 when the upload response is already FAILED, got \(immediateError)")
    }
    // Polling never reaches ACTIVE within maxPollAttempts -> httpError 504 + remote DELETE.
    let timeoutError = try await expectWireError("poll timeout") {
        try await upload("/gemini-timeout/v1beta", displayName: "slow.mp4", maxPollAttempts: 3)
    }
    guard case .httpError(let timeoutStatus, let timeoutBody) = timeoutError,
          timeoutStatus == 504, timeoutBody.contains("Timed out waiting for Gemini") else {
        throw CheckFailure("Expected httpError 504 after exhausting poll attempts, got \(timeoutError)")
    }

    // (g) HTTP 200 with an empty SSE body must fail with WireError.httpError rather than complete silently
    func makeGeminiStreamRequest(_ route: String) -> WireRequest {
        WireRequest(
            baseURL: "\(baseURL)\(route)",
            apiKey: geminiAPIKey,
            model: ModelSpec(id: "gemini-2.5-flash", name: "Gemini 2.5 Flash", maxOutputTokens: 8192, supportsVision: true),
            systemPrompt: geminiSystemPrompt,
            messages: [AgentMessage(role: .user, blocks: [.text("ping")])],
            tools: [],
            effort: nil,
            compat: geminiCompat
        )
    }
    let emptyError = try await collectExpectingWireError(
        transport.stream(makeGeminiStreamRequest("/gemini-empty/v1beta")),
        label: "empty Gemini SSE stream"
    )
    guard case .httpError(let emptyStatus, let emptyBody) = emptyError,
          emptyStatus == 200, emptyBody.contains("without any events") else {
        throw CheckFailure("Expected httpError(200, no events) for an empty Gemini SSE stream, got \(emptyError)")
    }
    // Mid-stream error frames classify like HTTP statuses and never dispatch buffered tool calls.
    let quotaError = try await collectExpectingWireError(
        transport.stream(makeGeminiStreamRequest("/gemini-error-429/v1beta")),
        label: "mid-stream RESOURCE_EXHAUSTED"
    )
    guard case .rateLimited(let retryAfter, let quotaStatus, _) = quotaError,
          retryAfter == nil, quotaStatus == 429 else {
        throw CheckFailure("Expected .rateLimited(429) for a mid-stream RESOURCE_EXHAUSTED error, got \(quotaError)")
    }
    let badRequestError = try await collectExpectingWireError(
        transport.stream(makeGeminiStreamRequest("/gemini-error-400/v1beta")),
        label: "mid-stream INVALID_ARGUMENT"
    )
    guard case .httpError(let badRequestStatus, let badRequestBody) = badRequestError,
          badRequestStatus == 400, badRequestBody.contains("Invalid video: unsupported codec") else {
        throw CheckFailure("Expected .httpError(400) with the API message for INVALID_ARGUMENT, got \(badRequestError)")
    }

    // (h) listModels: outputTokenLimit discovery (ignoring <= 0).
    let geminiModels = try await transport.listModels(
        baseURL: "\(baseURL)/gemini-models/v1beta",
        apiKey: geminiAPIKey,
        compat: geminiCompat
    )
    try expect(
        geminiModels == [
            DiscoveredWireModel(id: "gemini-2.5-pro", displayName: "Gemini 2.5 Pro", contextWindow: 1_048_576, maxOutputTokens: 65_536),
            DiscoveredWireModel(id: "gemini-zero", displayName: "Gemini Zero", contextWindow: nil, maxOutputTokens: nil),
        ],
        "GeminiNativeTransport.listModels outputTokenLimit mismatch: \(geminiModels)"
    )

    print("PASS: GeminiNativeTransport capability helpers, URL builders, schema sanitization, .video preservation, Files API upload/poll/cleanup, listModels outputTokenLimit, and native SSE streaming")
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

func runUpstreamCompatibilityChecks() throws {
    let userMsg = [AgentMessage(role: .user, blocks: [.text("hello")])]

    // 1. OpenCode Go standard headers (x-opencode-session + User-Agent + Bearer on Anthropic/Gemini)
    let ocSessionID = "ses_opencode_test_123"
    let ocChatReq = try OpenAIChatTransport.buildChatRequest(WireRequest(
        baseURL: "https://opencode.ai/inference/go/openai/v1",
        apiKey: "oc_sk_test",
        model: ModelSpec(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", maxOutputTokens: 8192),
        systemPrompt: "sys",
        messages: userMsg,
        tools: [],
        effort: "high",
        compat: WireCompat(),
        sessionID: ocSessionID
    ))
    try expect(ocChatReq.value(forHTTPHeaderField: "x-opencode-session") == ocSessionID, "OpenCode Chat must send x-opencode-session")
    try expect(ocChatReq.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Tivano/") == true, "OpenCode Chat must send Tivano User-Agent")

    let ocRespReq = try OpenAIResponsesTransport.buildResponsesRequest(WireRequest(
        baseURL: "https://opencode.ai/inference/go/openai/v1",
        apiKey: "oc_sk_test",
        model: ModelSpec(id: "gpt-5.4", name: "GPT-5.4", maxOutputTokens: 8192),
        systemPrompt: "sys",
        messages: userMsg,
        tools: [],
        effort: "off",
        compat: WireCompat(thinkingFormat: .openAIReasoningEffort),
        sessionID: ocSessionID
    ))
    try expect(ocRespReq.value(forHTTPHeaderField: "x-opencode-session") == ocSessionID, "OpenCode Responses must send x-opencode-session")
    try expect(ocRespReq.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Tivano/") == true, "OpenCode Responses must send Tivano User-Agent")

    let ocAnthReq = try AnthropicMessagesTransport.buildMessagesRequest(WireRequest(
        baseURL: "https://opencode.ai/inference/go/anthropic/v1",
        apiKey: "oc_sk_test",
        model: ModelSpec(id: "claude-opus-4-7", name: "Claude Opus 4.7", maxOutputTokens: 16384),
        systemPrompt: "sys",
        messages: userMsg,
        tools: [],
        effort: "xhigh",
        compat: WireCompat(thinkingFormat: .anthropic),
        sessionID: ocSessionID
    ))
    try expect(ocAnthReq.value(forHTTPHeaderField: "x-opencode-session") == ocSessionID, "OpenCode Anthropic must send x-opencode-session")
    try expect(ocAnthReq.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_test", "OpenCode Anthropic must use Bearer auth")
    try expect(ocAnthReq.value(forHTTPHeaderField: "x-api-key") == nil, "OpenCode Anthropic must not send x-api-key when using Bearer")

    let ocGemReq = try GeminiNativeTransport.buildGenerateContentRequest(WireRequest(
        baseURL: "https://opencode.ai/inference/go/google/v1beta",
        apiKey: "oc_sk_test",
        model: ModelSpec(id: "gemini-4-neon", name: "Gemini 4 Neon", maxOutputTokens: 8192),
        systemPrompt: "sys",
        messages: userMsg,
        tools: [],
        effort: "xhigh",
        compat: WireCompat(),
        sessionID: ocSessionID
    ))
    try expect(ocGemReq.value(forHTTPHeaderField: "x-opencode-session") == ocSessionID, "OpenCode Gemini must send x-opencode-session")
    try expect(ocGemReq.value(forHTTPHeaderField: "Authorization") == "Bearer oc_sk_test", "OpenCode Gemini must use Bearer auth")

    // 2. Anthropic Claude 4.5 / 4.6 / 4.7+ / 5.5 thinking & prefill rules
    let anth45 = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "https://api.anthropic.com/v1", apiKey: "k",
        model: ModelSpec(id: "claude-sonnet-4-5", name: "Sonnet 4.5", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "medium",
        compat: WireCompat(thinkingFormat: .anthropic)
    ))
    try expect(anth45["thinking"]?["type"]?.string == "enabled" && anth45["thinking"]?["budget_tokens"]?.int == 8192, "Claude 4.5 must keep legacy budget_tokens")

    let anth46 = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "https://api.anthropic.com/v1", apiKey: "k",
        model: ModelSpec(id: "claude-sonnet-4-6", name: "Sonnet 4.6", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "medium",
        compat: WireCompat(thinkingFormat: .anthropic)
    ))
    try expect(anth46["thinking"]?["type"]?.string == "enabled" && anth46["thinking"]?["budget_tokens"]?.int == 8192, "Claude 4.6 must keep extended thinking budget_tokens")

    let anth47 = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "https://api.anthropic.com/v1", apiKey: "k",
        model: ModelSpec(id: "claude-opus-4-7", name: "Opus 4.7", maxOutputTokens: 16384),
        systemPrompt: "sys",
        messages: [
            AgentMessage(role: .user, blocks: [.text("q")]),
            AgentMessage(role: .assistant, blocks: [.text("trailing prefill")]),
        ],
        tools: [], effort: "xhigh",
        compat: WireCompat(thinkingFormat: .anthropic)
    ))
    try expect(anth47["thinking"]?["type"]?.string == "adaptive" && anth47["thinking"]?["budget_tokens"] == nil, "Claude 4.7 must never emit budget_tokens")
    try expect(anth47["output_config"]?["effort"]?.string == "xhigh", "Claude 4.7 must emit output_config.effort xhigh")
    try expect(anth47["messages"]?.array?.last?["role"]?.string == "user", "Claude 4.6+/5.x must drop trailing assistant prefill")

    let anthOpus55Off = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "https://api.anthropic.com/v1", apiKey: "k",
        model: ModelSpec(id: "claude-opus-5-5", name: "Opus 5.5", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "off",
        compat: WireCompat(thinkingFormat: .anthropic)
    ))
    try expect(anthOpus55Off["thinking"]?["type"]?.string == "adaptive" && anthOpus55Off["output_config"]?["effort"]?.string == "low", "Claude Opus 5.5 must never emit disabled")

    let anthSonnet55Off = AnthropicMessagesTransport.buildPayload(WireRequest(
        baseURL: "https://api.anthropic.com/v1", apiKey: "k",
        model: ModelSpec(id: "claude-sonnet-5-5", name: "Sonnet 5.5", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "off",
        compat: WireCompat(thinkingFormat: .anthropic)
    ))
    try expect(anthSonnet55Off["thinking"]?["type"]?.string == "between_tools" && anthSonnet55Off["output_config"]?["effort"]?.string == "low", "Claude Sonnet 5.5 off must emit between_tools")

    // 3. OpenAI Chat auto max_completion_tokens, reasoning_effort guards, OpenRouter, and Z.ai GLM-5.4 off handling
    let gpt54Chat = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "https://api.openai.com/v1", apiKey: "k",
        model: ModelSpec(id: "gpt-5.4", name: "GPT-5.4", maxOutputTokens: 16384, reasoningEfforts: ["none", "low", "medium", "high"]),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "none",
        compat: WireCompat(maxTokensField: .maxTokens, thinkingFormat: .openAIReasoningEffort)
    ))
    try expect(gpt54Chat["max_completion_tokens"]?.int == 16384 && gpt54Chat["max_tokens"] == nil, "GPT-5.4 must auto-upgrade max_tokens to max_completion_tokens")
    try expect(gpt54Chat["reasoning_effort"]?.string == "none", "GPT-5.4 none (advertised) must emit reasoning_effort none")

    let gpt6AstraOff = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "https://api.openai.com/v1", apiKey: "k",
        model: ModelSpec(id: "gpt-6-astra", name: "GPT-6 Astra", maxOutputTokens: 16384, reasoningEfforts: ["none", "high"]),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "none",
        compat: WireCompat(thinkingFormat: .openAIReasoningEffort)
    ))
    try expect(gpt6AstraOff["reasoning_effort"] == nil, "GPT-6 Astra must never emit reasoning_effort none")

    let gpt54RespNone = OpenAIResponsesTransport.buildPayload(WireRequest(
        baseURL: "https://api.openai.com/v1", apiKey: "k",
        model: ModelSpec(id: "gpt-5.4", name: "GPT-5.4", maxOutputTokens: 16384, reasoningEfforts: ["none", "low", "high"]),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "none",
        compat: WireCompat(thinkingFormat: .openAIReasoningEffort)
    ))
    try expect(gpt54RespNone["reasoning"]?["effort"]?.string == "none", "GPT-5.4 Responses none (advertised) must emit reasoning.effort none")

    let orMandatoryOff = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "https://openrouter.ai/api/v1", apiKey: "k",
        model: ModelSpec(id: "anthropic/claude-opus-5-5", name: "Opus 5.5", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "off",
        compat: WireCompat(thinkingFormat: .openRouterReasoning)
    ))
    try expect(orMandatoryOff["reasoning"] == nil, "OpenRouter mandatory-reasoning model must omit reasoning none")

    let zai54Off = OpenAIChatTransport.buildPayload(WireRequest(
        baseURL: "https://api.z.ai/api/paas/v4", apiKey: "k",
        model: ModelSpec(id: "glm-5.4", name: "GLM-5.4", maxOutputTokens: 16384),
        systemPrompt: "sys", messages: userMsg, tools: [], effort: "off",
        compat: WireCompat(thinkingFormat: .zai)
    ))
    try expect(zai54Off["thinking"] == nil && zai54Off["reasoning_effort"] == nil, "GLM-5.4 off must omit thinking and reasoning_effort rather than sending disabled")

    // 4. Gemini 3/4 thoughtSignature on functionCall + thinkingLevel + schema sanitization
    let gem4Payload = GeminiNativeTransport.buildPayload(WireRequest(
        baseURL: "https://generativelanguage.googleapis.com/v1beta", apiKey: "k",
        model: ModelSpec(id: "gemini-4-neon", name: "Gemini 4 Neon", maxOutputTokens: 8192),
        systemPrompt: "sys",
        messages: [
            AgentMessage(role: .user, blocks: [.text("run tool")]),
            AgentMessage(role: .assistant, blocks: [
                .toolCall(id: "c1", name: "read_file", argumentsJSON: "{\"path\":\"a.swift\"}"),
                .toolCall(id: "c2", name: "read_file", argumentsJSON: "{\"path\":\"b.swift\"}"),
            ]),
            AgentMessage(role: .toolResult, blocks: [
                .toolResult(callID: "c1", name: "read_file", output: "ok1", isError: false),
                .toolResult(callID: "c2", name: "read_file", output: "ok2", isError: false),
            ]),
        ],
        tools: [], effort: "xhigh", compat: WireCompat()
    ))
    try expect(gem4Payload["generationConfig"]?["thinkingConfig"]?["thinkingLevel"]?.string == "XHIGH", "Gemini 4 Neon must emit thinkingLevel XHIGH")
    try expect(gem4Payload["generationConfig"]?["thinkingConfig"]?["thinkingBudget"] == nil, "Gemini 4 must never send thinkingBudget with thinkingLevel")
    let modelParts = gem4Payload["contents"]?.array?[1]["parts"]?.array ?? []
    try expect(modelParts.first?["thoughtSignature"]?.string == "skip_thought_signature_validator", "Gemini 4 functionCall without captured signature must carry fallback thoughtSignature sentinel")

    let sanitized = GeminiNativeTransport.sanitizeSchema(.object([
        "$defs": .object([
            "Mode": .object([
                "const": .string("strict"),
                "description": .string("Default mode"),
            ]),
            "Chained": .object([
                "$ref": .string("#/$defs/Mode"),
            ]),
            "Node": .object([
                "type": .string("object"),
                "properties": .object([
                    "label": .object(["type": .string("string")]),
                    "next": .object([
                        "$ref": .string("#/$defs/Node"),
                        "description": .string("Next node"),
                    ]),
                ]),
                "required": .array([.string("label")]),
            ]),
            "a/b~c": .object([
                "type": .string("string"),
            ]),
        ]),
        "definitions": .object([
            "LegacyTag": .object([
                "type": .string("string"),
                "default": .string("v1"),
            ]),
        ]),
        "type": .string("object"),
        "properties": .object([
            "default": .object(["type": .string("string"), "default": .string("abc"), "const": .string("abc")]),
            "modePrimary": .object(["$ref": .string("#/$defs/Chained"), "description": .string("Override mode")]),
            "modeSecondary": .object(["$ref": .string("#/$defs/Mode")]),
            "tree": .object(["$ref": .string("#/$defs/Node")]),
            "escaped": .object(["$ref": .string("#/$defs/a~1b~0c")]),
            "legacy": .object(["$ref": .string("#/definitions/LegacyTag")]),
            "external": .object(["$ref": .string("https://example.com/schema.json"), "description": .string("External ref")]),
            "version": .object(["const": .int(2)]),
            "ratio": .object(["const": .double(1.5)]),
            "enabled": .object(["const": .bool(true), "description": .string("Feature flag")]),
            "empty": .object(["const": .null]),
        ]),
    ]))
    try expect(sanitized["$defs"] == nil && sanitized["definitions"] == nil, "Gemini sanitizeSchema must strip $defs and definitions")
    try expect(sanitized["properties"]?["default"]?["type"]?.string == "string", "Gemini sanitizeSchema must preserve property named default")
    try expect(sanitized["properties"]?["default"]?["default"] == nil && sanitized["properties"]?["default"]?["const"] == nil, "Gemini sanitizeSchema must strip default/const keywords inside property schema")
    try expect(sanitized["properties"]?["default"]?["enum"] == .array([.string("abc")]), "Gemini sanitizeSchema must convert string const to single-value enum")

    // Chained $ref + sibling description override + repeated sibling expansion
    let modePrimary = sanitized["properties"]?["modePrimary"]
    try expect(modePrimary?["type"]?.string == "string" && modePrimary?["enum"] == .array([.string("strict")]), "Gemini sanitizeSchema must inline chained $ref and convert its const to enum")
    try expect(modePrimary?["description"]?.string == "Override mode", "Gemini sanitizeSchema must preserve sibling description override on $ref")
    let modeSecondary = sanitized["properties"]?["modeSecondary"]
    try expect(modeSecondary?["enum"] == .array([.string("strict")]) && modeSecondary?["description"]?.string == "Default mode", "Gemini sanitizeSchema must expand repeated sibling $ref independently")

    // Cyclic $ref termination, escaped pointer, legacy definitions, and unresolvable external $ref
    let tree = sanitized["properties"]?["tree"]
    try expect(tree?["type"]?.string == "object" && tree?["properties"]?["label"]?["type"]?.string == "string", "Gemini sanitizeSchema must expand first level of cyclic $ref")
    let treeNext = tree?["properties"]?["next"]
    try expect(treeNext?["$ref"] == nil && treeNext?["type"]?.string == "object" && treeNext?["description"]?.string == "Next node", "Gemini sanitizeSchema must terminate cyclic $ref without dangling $ref")
    try expect(sanitized["properties"]?["escaped"]?["type"]?.string == "string", "Gemini sanitizeSchema must unescape RFC 6901 ~1/~0 JSON Pointer tokens")
    try expect(sanitized["properties"]?["legacy"]?["type"]?.string == "string" && sanitized["properties"]?["legacy"]?["default"] == nil, "Gemini sanitizeSchema must resolve #/definitions refs and sanitize resolved targets")
    let external = sanitized["properties"]?["external"]
    try expect(external?["$ref"] == nil && external?["type"]?.string == "object" && external?["description"]?.string == "External ref", "Gemini sanitizeSchema must drop unresolvable $ref cleanly")

    // Non-string const conversions
    let version = sanitized["properties"]?["version"]
    try expect(version?["type"]?.string == "integer" && version?["minimum"]?.int == 2 && version?["maximum"]?.int == 2 && version?["const"] == nil, "Gemini sanitizeSchema must convert int const to integer min/max bounds")
    let ratio = sanitized["properties"]?["ratio"]
    try expect(ratio?["type"]?.string == "number" && ratio?["minimum"]?.double == 1.5 && ratio?["maximum"]?.double == 1.5 && ratio?["const"] == nil, "Gemini sanitizeSchema must convert double const to number min/max bounds")
    let enabled = sanitized["properties"]?["enabled"]
    try expect(enabled?["type"]?.string == "boolean" && enabled?["const"] == nil && enabled?["description"]?.string?.contains("true") == true, "Gemini sanitizeSchema must convert bool const to boolean + description constraint")
    let empty = sanitized["properties"]?["empty"]
    try expect(empty?["nullable"]?.bool == true && empty?["const"] == nil && empty?["description"]?.string?.contains("null") == true, "Gemini sanitizeSchema must convert null const to nullable + description constraint")

    let sanitizedJSON = sanitized.compactString
    try expect(!sanitizedJSON.contains("\"$ref\"") && !sanitizedJSON.contains("\"$defs\"") && !sanitizedJSON.contains("\"definitions\"") && !sanitizedJSON.contains("\"const\""), "Gemini sanitized schema must contain no dangling $ref, $defs, definitions, or const keywords")

    // 5. WireErrorClassifier array-wrapped Gemini error and context length strings
    let arrMsg = WireErrorClassifier.extractMessage(from: #"[{"error":{"code":400,"message":"Input token count exceeds the maximum number of tokens"}}]"#)
    try expect(arrMsg.contains("exceeds the maximum number of tokens"), "WireErrorClassifier must unwrap array Gemini errors")
    try expect(WireErrorClassifier.isContextLengthMessage(arrMsg), "WireErrorClassifier must recognize Gemini max-token context overflow")

    print("PASS: Upstream P0 compatibility checks (OpenCode Go headers, Anthropic 4.5-5.5 adaptive/between_tools, OpenAI max_completion_tokens/reasoning, OpenRouter, Z.ai GLM-5.4, Gemini 4 thoughtSignature/thinkingLevel, WireErrorClassifier)")
}

@MainActor
func runAgentLoopChecks(baseURL: String) async throws {
    let editTool = WireToolDefinition(
        name: "edit_file",
        description: "Edit a file",
        inputSchema: [
            "type": "object",
            "properties": [
                "path": ["type": "string"],
                "old_string": ["type": "string"],
                "new_string": ["type": "string"],
            ],
            "required": ["path", "old_string", "new_string"],
        ]
    )
    let model = ModelSpec(
        id: "glm-5.4",
        name: "GLM 5.4",
        contextWindow: 200_000,
        maxOutputTokens: 16_384
    )

    // 1. Round 1 streams partial thinking + truncated edit_file JSON with finish_reason="length",
    //    then round 2 succeeds: AgentLoop closes the partial reasoning block, emits a warning
    //    Notice, appends a .steering recovery message, and completes the turn cleanly.
    let recoverEndpoint = BYOKEndpoint(
        id: "loop-recover",
        name: "Loopback",
        baseURL: "\(baseURL)/agentloop-recover",
        wireProtocol: .openAIChat,
        auth: .none
    )
    let recoverStore = ThreadTranscriptStore(sessionID: "agentloop-recover", isEphemeral: true)
    let recoverTranscript = TivanoTranscriptState(store: recoverStore)
    try await recoverTranscript.appendMessage(AgentMessage(role: .user, blocks: [.text("Update App.swift")]))
    let recoverTools = TivanoCodeTools(definitions: [editTool])
    let recoverRecorder = AgentLoopRecorder()

    let recoverLoop = AgentLoop(
        transcript: recoverTranscript,
        tools: recoverTools,
        endpoint: recoverEndpoint,
        model: model,
        apiKey: "sk-loop-test",
        fullModelID: "loop-recover/glm-5.4",
        configuration: SessionConfiguration(),
        input: TurnInput(text: "Update App.swift"),
        sessionID: "agentloop-recover",
        systemPromptProvider: { "You are a concise coding assistant." },
        emitEvent: { recoverRecorder.record($0) },
        isCancelled: { false },
        nextID: { recoverRecorder.nextID($0) }
    )

    let recoverOutcome = try await recoverLoop.run()
    try expect(
        recoverOutcome.finalText == "Recovered with smaller edits."
            && !recoverOutcome.hitRoundCeiling
            && recoverOutcome.rounds == 1
            && recoverOutcome.toolsUsed == 0,
        "AgentLoop recovery outcome mismatch: \(recoverOutcome)"
    )

    let recoverEvents = recoverRecorder.events
    var startedThoughtID: String?
    var completedReasoning: (index: Int, id: String, text: String)?
    var warningNotices: [(index: Int, notice: Notice)] = []
    var completedMessageText: String?
    for (index, event) in recoverEvents.enumerated() {
        switch event {
        case .reasoningDelta(let id, _):
            if startedThoughtID == nil { startedThoughtID = id }
        case .reasoningCompleted(let id, let text):
            if completedReasoning == nil { completedReasoning = (index, id, text) }
        case .notice(let notice) where notice.level == .warning:
            warningNotices.append((index, notice))
        case .messageCompleted(_, let text):
            completedMessageText = text
        default:
            break
        }
    }
    try expect(
        startedThoughtID != nil && completedReasoning?.id == startedThoughtID,
        "AgentLoop must close partial reasoning with the matching thought ID: started=\(String(describing: startedThoughtID)) completed=\(String(describing: completedReasoning))"
    )
    try expect(
        completedReasoning?.text == "Planning edit for App.swift...",
        "AgentLoop reasoningCompleted text mismatch: \(String(describing: completedReasoning?.text))"
    )
    try expect(
        warningNotices.count == 1
            && warningNotices[0].notice.message.contains("edit_file")
            && warningNotices[0].notice.message.contains("output token limit"),
        "AgentLoop must emit 1 warning Notice mentioning edit_file and output token limit, got \(warningNotices)"
    )
    if let completedReasoning, let firstWarning = warningNotices.first {
        try expect(
            completedReasoning.index < firstWarning.index,
            "AgentLoop must emit reasoningCompleted before the recovery warning Notice"
        )
    }
    try expect(
        completedMessageText == "Recovered with smaller edits.",
        "AgentLoop must complete the recovered round message cleanly, got \(String(describing: completedMessageText))"
    )

    let steeringMessages = recoverTranscript.messages.filter { $0.role == .steering }
    try expect(
        steeringMessages.count == 1
            && steeringMessages[0].textContent.contains("edit_file")
            && steeringMessages[0].textContent.contains("output token limit"),
        "AgentLoop must append 1 .steering recovery message mentioning edit_file and output token limit, got \(steeringMessages)"
    )
    let assistantMessages = recoverTranscript.messages.filter { $0.role == .assistant }
    try expect(
        assistantMessages.count == 1 && assistantMessages[0].textContent == "Recovered with smaller edits.",
        "AgentLoop must discard the truncated attempt and persist only the recovered assistant reply, got \(assistantMessages)"
    )

    // 2. 3 consecutive truncated tool calls exhaust maxTruncatedToolCallRecoveries (2)
    //    and fail with WireError.truncatedToolCall.
    let exhaustEndpoint = BYOKEndpoint(
        id: "loop-exhaust",
        name: "Loopback",
        baseURL: "\(baseURL)/agentloop-exhaust",
        wireProtocol: .openAIChat,
        auth: .none
    )
    let exhaustStore = ThreadTranscriptStore(sessionID: "agentloop-exhaust", isEphemeral: true)
    let exhaustTranscript = TivanoTranscriptState(store: exhaustStore)
    try await exhaustTranscript.appendMessage(AgentMessage(role: .user, blocks: [.text("Rewrite Big.swift")]))
    let exhaustTools = TivanoCodeTools(definitions: [editTool])
    let exhaustRecorder = AgentLoopRecorder()

    let exhaustLoop = AgentLoop(
        transcript: exhaustTranscript,
        tools: exhaustTools,
        endpoint: exhaustEndpoint,
        model: model,
        apiKey: "sk-loop-test",
        fullModelID: "loop-exhaust/glm-5.4",
        configuration: SessionConfiguration(),
        input: TurnInput(text: "Rewrite Big.swift"),
        sessionID: "agentloop-exhaust",
        systemPromptProvider: { "You are a concise coding assistant." },
        emitEvent: { exhaustRecorder.record($0) },
        isCancelled: { false },
        nextID: { exhaustRecorder.nextID($0) }
    )

    let exhaustErr: WireError
    do {
        _ = try await exhaustLoop.run()
        throw CheckFailure("AgentLoop 3 consecutive truncated tool calls: expected WireError.truncatedToolCall, but run() succeeded")
    } catch let failure as CheckFailure {
        throw failure
    } catch let error as WireError {
        exhaustErr = error
    } catch {
        throw CheckFailure("AgentLoop 3 consecutive truncated tool calls: expected WireError.truncatedToolCall, got \(error)")
    }
    guard case .truncatedToolCall(let exhaustTool, let exhaustStop) = exhaustErr else {
        throw CheckFailure("Expected WireError.truncatedToolCall after exhausting recoveries, got \(exhaustErr)")
    }
    try expect(
        exhaustTool == "edit_file" && exhaustStop == "length",
        "Unexpected exhausted truncatedToolCall payload: tool=\(exhaustTool) stop=\(String(describing: exhaustStop))"
    )

    let exhaustEvents = exhaustRecorder.events
    let exhaustWarnings = exhaustEvents.compactMap { event -> Notice? in
        guard case .notice(let notice) = event, notice.level == .warning else { return nil }
        return notice
    }
    try expect(
        exhaustWarnings.count == 2,
        "Expected 2 warning notices before exhausting maxTruncatedToolCallRecoveries (2), got \(exhaustWarnings.count)"
    )
    let exhaustCompletedReasonings = exhaustEvents.compactMap { event -> String? in
        guard case .reasoningCompleted(_, let text) = event else { return nil }
        return text
    }
    try expect(
        exhaustCompletedReasonings == [
            "Attempt 1 reasoning.",
            "Attempt 2 reasoning.",
            "Attempt 3 reasoning.",
        ],
        "Expected all 3 partial reasoning blocks to close cleanly, got \(exhaustCompletedReasonings)"
    )
    let exhaustSteering = exhaustTranscript.messages.filter { $0.role == .steering }
    try expect(
        exhaustSteering.count == 2,
        "Expected 2 .steering recovery messages before failing on attempt 3, got \(exhaustSteering.count)"
    )

    print("PASS: AgentLoop truncated tool-call recovery closes reasoning, emits warning Notice, appends .steering, and exhausts maxTruncatedToolCallRecoveries (2)")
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
        try await runOpenAIResponsesChecks(baseURL: baseURL)
        try await runRetryAndErrorChecks(baseURL: baseURL)
        try await runTruncatedStreamChecks()
        try await runGeminiChecks(baseURL: baseURL)
        try runUpstreamCompatibilityChecks()
        try await runAgentLoopChecks(baseURL: baseURL)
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
    assert_eq(
        ant_body.get("thinking"),
        {"type": "enabled", "budget_tokens": 8192},
        "anthropic claude-4.6 thinking budget",
    )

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

    # 6. OpenAI Responses round 1 request body & headers verification
    r1_reqs = state.requests.get("/responses-r1/v1/responses", [])
    assert_eq(len(r1_reqs), 1, "responses-r1 attempt count")
    r1_headers = r1_reqs[0]["headers"]
    r1_body = r1_reqs[0]["body"]
    assert_eq(r1_headers.get("authorization"), "Bearer sk-meta-test", "responses-r1 authorization")
    assert_eq(r1_headers.get("x-check-profile"), "openai-responses", "responses-r1 extra header")
    assert_eq(r1_body.get("model"), "muse-spark-1.3", "responses-r1 model")
    assert_eq(r1_body.get("stream"), True, "responses-r1 stream")
    assert_eq(r1_body.get("store"), False, "responses-r1 store false")
    assert_eq(
        r1_body.get("instructions"),
        "You are a concise Meta coding assistant.",
        "responses-r1 instructions",
    )
    assert_eq(
        r1_body.get("include"),
        ["reasoning.encrypted_content"],
        "responses-r1 include reasoning.encrypted_content",
    )
    assert_eq(
        r1_body.get("reasoning"),
        {"effort": "high", "summary": "auto"},
        "responses-r1 reasoning effort and summary auto",
    )
    assert_eq("stream_options" in r1_body, False, "responses-r1 must omit stream_options")
    assert_eq("messages" in r1_body, False, "responses-r1 must send input rather than messages")
    assert_eq(r1_body.get("tool_choice"), "auto", "responses-r1 tool_choice auto")

    r1_tools = r1_body.get("tools", [])
    assert_eq(len(r1_tools), 1, "responses-r1 tools count")
    assert_eq("function" in r1_tools[0], False, "responses-r1 tool must be flat, not nested under function")
    assert_eq(
        r1_tools[0],
        {
            "type": "function",
            "name": "read_file",
            "description": "Read a file",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string"}},
                "required": ["path"],
            },
            "strict": False,
        },
        "responses-r1 flat tool definition with strict false",
    )

    r1_input = r1_body.get("input", [])
    assert_eq(len(r1_input), 1, "responses-r1 input count")
    assert_eq(r1_input[0].get("type", "message"), "message", "responses-r1 user item type")
    assert_eq(r1_input[0].get("role"), "user", "responses-r1 user item role")
    r1_user_content = r1_input[0].get("content", [])
    assert_eq(len(r1_user_content), 2, "responses-r1 user content parts count")
    assert_eq(
        r1_user_content[0],
        {"type": "input_text", "text": "Inspect README.md and this screenshot."},
        "responses-r1 input_text part",
    )
    assert_eq(r1_user_content[1].get("type"), "input_image", "responses-r1 input_image part type")
    assert_eq(
        r1_user_content[1].get("image_url"),
        "data:image/png;base64,iVBORw0KGgo=",
        "responses-r1 input_image data URL",
    )

    # 7. OpenAI Responses round 2 replay order + foreign-origin reasoning stripping
    r2_reqs = state.requests.get("/responses-r2/v1/responses", [])
    assert_eq(len(r2_reqs), 1, "responses-r2 attempt count")
    r2_body = r2_reqs[0]["body"]
    assert_eq(r2_body.get("store"), False, "responses-r2 store false")
    assert_eq(r2_body.get("include"), ["reasoning.encrypted_content"], "responses-r2 include")
    assert_eq("stream_options" in r2_body, False, "responses-r2 must omit stream_options")

    r2_input = r2_body.get("input", [])
    assert_eq(
        len(r2_input),
        5,
        "responses-r2 input order count (user -> reasoning -> assistant -> function_call -> function_call_output)",
    )
    assert_eq(r2_input[0].get("role"), "user", "responses-r2 input[0] user role")

    assert_eq(r2_input[1].get("type"), "reasoning", "responses-r2 input[1] reasoning type")
    assert_eq(r2_input[1].get("id"), "rs_meta_1", "responses-r2 input[1] reasoning id")
    assert_eq(
        r2_input[1].get("encrypted_content"),
        "enc_blob_1",
        "responses-r2 input[1] encrypted_content",
    )
    assert_eq(
        r2_input[1].get("summary"),
        [{"type": "summary_text", "text": "Inspecting README first."}],
        "responses-r2 input[1] reasoning summary",
    )

    assert_eq(r2_input[2].get("type", "message"), "message", "responses-r2 input[2] message type")
    assert_eq(r2_input[2].get("role"), "assistant", "responses-r2 input[2] assistant role")
    assert_eq(r2_input[2].get("phase"), "commentary", "responses-r2 input[2] phase commentary")
    r2_asst_content = r2_input[2].get("content")
    if isinstance(r2_asst_content, list):
        assert_eq(len(r2_asst_content), 1, "responses-r2 input[2] content array length")
        assert_eq(r2_asst_content[0].get("type"), "output_text", "responses-r2 input[2] output_text type")
        assert_eq(
            r2_asst_content[0].get("text"),
            "Checking README.md.",
            "responses-r2 input[2] output_text value",
        )
    else:
        assert_eq(r2_asst_content, "Checking README.md.", "responses-r2 input[2] assistant text")

    assert_eq(r2_input[3].get("type"), "function_call", "responses-r2 input[3] function_call type")
    assert_eq(r2_input[3].get("call_id"), "call_r1", "responses-r2 input[3] call_id")
    assert_eq(r2_input[3].get("name"), "read_file", "responses-r2 input[3] function name")
    assert_eq(
        json.loads(r2_input[3].get("arguments", "")),
        {"path": "README.md"},
        "responses-r2 input[3] function arguments",
    )

    assert_eq(
        r2_input[4].get("type"),
        "function_call_output",
        "responses-r2 input[4] function_call_output type",
    )
    assert_eq(r2_input[4].get("call_id"), "call_r1", "responses-r2 input[4] call_id")
    assert_eq(r2_input[4].get("output"), "# Tivano\nREADME body", "responses-r2 input[4] output")

    foreign_reqs = state.requests.get("/responses-foreign/v1/responses", [])
    assert_eq(len(foreign_reqs), 1, "responses-foreign attempt count")
    foreign_input = foreign_reqs[0]["body"].get("input", [])
    foreign_reasoning = [item for item in foreign_input if item.get("type") == "reasoning"]
    assert_eq(foreign_reasoning, [], "foreign-origin assistant reasoning must not be sent")
    foreign_serialized = json.dumps(foreign_input)
    assert_eq("enc_blob_1" in foreign_serialized, False, "foreign encrypted_content must not leak")
    assert_eq("rs_meta_1" in foreign_serialized, False, "foreign reasoning id must not leak")
    assert_eq("Foreign anthropic thought" in foreign_serialized, False, "foreign anthropic thinking text must not be sent")
    assert_eq("Foreign responses model thought" in foreign_serialized, False, "foreign responses thinking text must not be sent")
    foreign_assistants = [item for item in foreign_input if item.get("role") == "assistant"]
    assert_eq(len(foreign_assistants), 2, "responses-foreign assistant messages preserved")
    for asst_item in foreign_assistants:
        assert_eq(
            asst_item.get("phase") == "commentary",
            False,
            "assistant message without following tool calls must not set phase commentary",
        )

    # 8. OpenAI Responses SSE failures, retryable 429 vs non-retryable credit_balance_exhausted, and incomplete tool call
    assert_eq(state.attempts.get("/responses-failed/v1/responses"), 1, "responses.failed must not retry")
    assert_eq(state.attempts.get("/responses-error-event/v1/responses"), 1, "responses error event must not retry")
    assert_eq(state.attempts.get("/responses-eof/v1/responses"), 1, "responses EOF before terminal must not retry")
    assert_eq(state.attempts.get("/responses-retry-429/v1/responses"), 2, "responses 429 rate_limit_exceeded retry count")
    assert_eq(state.attempts.get("/responses-credit-429/v1/responses"), 1, "responses 429 credit_balance_exhausted must not retry")
    assert_eq(state.attempts.get("/responses-incomplete-tool/v1/responses"), 1, "responses.incomplete unfinished tool must not retry")
    assert_eq(state.attempts.get("/responses-filtered-tool/v1/responses"), 1, "responses.incomplete content_filter tool must not retry")

    # OpenAI Chat & Anthropic truncated tool calls and SSE tool-call hardening routes (no retries)
    assert_eq(state.attempts.get("/openai-truncated-length/chat/completions"), 1, "openai truncated length tool call must hit server exactly once")
    assert_eq(state.attempts.get("/openai-truncated-tool-calls/chat/completions"), 1, "openai truncated tool_calls must hit server exactly once")
    assert_eq(state.attempts.get("/openai-no-index-distinct-ids/chat/completions"), 1, "openai no-index distinct-ids attempt count")
    assert_eq(state.attempts.get("/openai-no-index-distinct-names/chat/completions"), 1, "openai no-index distinct-names attempt count")
    assert_eq(state.attempts.get("/openai-no-index-repeated-name/chat/completions"), 1, "openai no-index repeated-name attempt count")
    assert_eq(state.attempts.get("/openai-reused-index/chat/completions"), 1, "openai reused-index attempt count")
    assert_eq(state.attempts.get("/anthropic-truncated-tool/v1/messages"), 1, "anthropic truncated tool_use must not retry")

    # AgentLoop truncated tool-call recovery and exhaustion
    loop_recover_reqs = state.requests.get("/agentloop-recover/chat/completions", [])
    assert_eq(len(loop_recover_reqs), 2, "agentloop-recover must make exactly 2 requests (truncated + recovered)")
    recover_r2_messages = loop_recover_reqs[1]["body"].get("messages", [])
    assert_eq(len(recover_r2_messages), 3, "agentloop-recover round 2 must include system + user + steering message")
    assert_eq(recover_r2_messages[2].get("role"), "user", "agentloop-recover steering message must serialize as user role")
    recover_steering_text = recover_r2_messages[2].get("content", "")
    assert_eq(
        "edit_file" in recover_steering_text and "output token limit" in recover_steering_text,
        True,
        "agentloop-recover round 2 steering content must reference edit_file and output token limit",
    )

    loop_exhaust_reqs = state.requests.get("/agentloop-exhaust/chat/completions", [])
    assert_eq(len(loop_exhaust_reqs), 3, "agentloop-exhaust must stop after 1 initial + 2 recovery attempts")
    assert_eq(
        len(loop_exhaust_reqs[2]["body"].get("messages", [])),
        4,
        "agentloop-exhaust attempt 3 must carry system + user + 2 steering messages",
    )

    print("PASS: loopback server verified all wire headers, WireCompat/Responses JSON fields, cache_control breakpoints, and retry counts")

    # 9. Gemini Files API resumable upload (start -> bytes -> poll -> DELETE) and native streamGenerateContent
    loopback_origin = state.origin
    video_bytes = gemini_video_bytes()

    start_reqs = state.requests.get("/upload/gemini-ok/v1beta/files", [])
    assert_eq(len(start_reqs), 1, "gemini-ok upload start attempt count")
    start_headers = start_reqs[0]["headers"]
    assert_eq(start_headers.get("x-goog-api-key"), GEMINI_API_KEY, "gemini-ok upload start x-goog-api-key")
    for header_name, header_value in GEMINI_EXTRA_HEADER.items():
        assert_eq(start_headers.get(header_name), header_value, f"gemini-ok upload start extra header {header_name}")
    assert_eq(start_headers.get("x-goog-upload-protocol"), "resumable", "gemini-ok X-Goog-Upload-Protocol")
    assert_eq(start_headers.get("x-goog-upload-command"), "start", "gemini-ok X-Goog-Upload-Command")
    assert_eq(start_headers.get("x-goog-upload-header-content-length"), str(len(video_bytes)), "gemini-ok declared content length")
    assert_eq(start_headers.get("x-goog-upload-header-content-type"), "video/mp4", "gemini-ok declared content type")
    assert_eq(start_headers.get("content-type"), "application/json", "gemini-ok metadata body content type")
    assert_eq(start_reqs[0]["body"], {"file": {"display_name": GEMINI_DISPLAY_NAME}}, "gemini-ok metadata body")

    bytes_reqs = state.requests.get("/gemini-upload-bytes/ok", [])
    assert_eq(len(bytes_reqs), 1, "gemini-ok upload bytes attempt count")
    bytes_headers = bytes_reqs[0]["headers"]
    assert_eq(bytes_headers.get("x-goog-upload-offset"), "0", "gemini-ok X-Goog-Upload-Offset")
    assert_eq(bytes_headers.get("x-goog-upload-command"), "upload, finalize", "gemini-ok bytes X-Goog-Upload-Command")
    assert_eq(bytes_headers.get("content-type"), "video/mp4", "gemini-ok upload bytes content type")
    assert_eq(bytes_headers.get("content-length"), str(len(video_bytes)), "gemini-ok upload bytes content length")
    assert_eq(bytes_reqs[0]["body"], None, "gemini-ok upload bytes must not be parsed as JSON")
    assert_eq(bytes_reqs[0]["raw_body"], video_bytes, "gemini-ok uploaded bytes must equal the file content exactly")

    ok_file_reqs = state.requests.get(GEMINI_OK_FILE_PATH, [])
    assert_eq(
        [req["method"] for req in ok_file_reqs],
        ["GET", "GET", "DELETE"],
        "gemini-ok file request sequence (PROCESSING poll, ACTIVE poll, remote DELETE)",
    )
    for req in ok_file_reqs:
        assert_eq(req["headers"].get("x-goog-api-key"), GEMINI_API_KEY, f"gemini-ok {req['method']} x-goog-api-key")
        for header_name, header_value in GEMINI_EXTRA_HEADER.items():
            assert_eq(req["headers"].get(header_name), header_value, f"gemini-ok {req['method']} extra header {header_name}")
    assert_eq(ok_file_reqs[0]["headers"].get("accept"), "application/json", "gemini-ok poll accept header")

    assert_eq(state.attempts.get(GEMINI_OK_STREAM_PATH), 1, "gemini streamGenerateContent attempt count")
    stream_reqs = state.requests.get(GEMINI_OK_STREAM_PATH, [])
    stream_headers = stream_reqs[0]["headers"]
    assert_eq(stream_headers.get("x-goog-api-key"), GEMINI_API_KEY, "gemini stream x-goog-api-key")
    for header_name, header_value in GEMINI_EXTRA_HEADER.items():
        assert_eq(stream_headers.get(header_name), header_value, f"gemini stream extra header {header_name}")
    assert_eq(stream_headers.get("content-type"), "application/json", "gemini stream content type")
    assert_eq(stream_headers.get("accept"), "text/event-stream", "gemini stream accept header")
    stream_body = stream_reqs[0]["body"]
    assert_eq(stream_body.get("systemInstruction"), {"parts": [{"text": GEMINI_SYSTEM_PROMPT}]}, "gemini systemInstruction")
    assert_eq(
        stream_body.get("contents"),
        [
            {
                "role": "user",
                "parts": [
                    {"text": "Describe this clip and screenshot."},
                    {"inlineData": {"mimeType": "image/png", "data": "iVBORw0KGgo="}},
                    {"fileData": {"mimeType": "video/mp4", "fileUri": loopback_origin + GEMINI_OK_FILE_PATH}},
                ],
            }
        ],
        "gemini contents must carry text + inlineData image + fileData video in order",
    )
    assert_eq(
        stream_body.get("tools"),
        [
            {
                "functionDeclarations": [
                    {
                        "name": "read_file",
                        "description": "Read a file",
                        "parameters": {
                            "type": "object",
                            "properties": {
                                "path": {"type": "string"},
                                "options": {
                                    "type": "object",
                                    "properties": {
                                        "tags": {
                                            "type": "array",
                                            "items": {"type": "object", "properties": {"id": {"type": "integer"}}},
                                        }
                                    },
                                },
                            },
                            "required": ["path"],
                        },
                    }
                ]
            }
        ],
        "gemini functionDeclarations must carry the sanitized tool schema",
    )
    # The stream request sends effort "high" under the default .openAIReasoningEffort thinking format, so
    # gemini-2.5-pro also carries its thinkingBudget (16384) with includeThoughts inside generationConfig.
    assert_eq(
        stream_body.get("generationConfig"),
        {"maxOutputTokens": 8192, "thinkingConfig": {"thinkingBudget": 16384, "includeThoughts": True}},
        "gemini generationConfig maxOutputTokens + effort=high thinkingConfig",
    )
    stream_serialized = json.dumps(stream_body)
    for forbidden in ("$schema", "additionalProperties", '"stream"', "max_tokens", "max_completion_tokens", "tool_choice", '"messages"'):
        assert_eq(forbidden in stream_serialized, False, f"gemini payload must not contain {forbidden}")

    # Failure cleanup: FAILED poll, FAILED in the upload response, and poll timeout must each DELETE the remote file.
    assert_eq(len(state.requests.get("/upload/gemini-fail/v1beta/files", [])), 1, "gemini-fail upload start attempt count")
    fail_bytes_reqs = state.requests.get("/gemini-upload-bytes/fail", [])
    assert_eq(len(fail_bytes_reqs), 1, "gemini-fail upload bytes attempt count")
    assert_eq(fail_bytes_reqs[0]["raw_body"], video_bytes, "gemini-fail uploaded bytes must equal the file content")
    assert_eq(
        [req["method"] for req in state.requests.get("/gemini-fail/v1beta/files/vid-fail-1", [])],
        ["GET", "DELETE"],
        "gemini-fail FAILED poll must trigger exactly one automatic remote DELETE",
    )
    assert_eq(len(state.requests.get("/upload/gemini-fail-immediate/v1beta/files", [])), 1, "gemini-fail-immediate upload start attempt count")
    assert_eq(
        [req["method"] for req in state.requests.get("/gemini-fail-immediate/v1beta/files/vid-fail-immediate-1", [])],
        ["DELETE"],
        "gemini-fail-immediate must DELETE without polling when the upload response is already FAILED",
    )
    assert_eq(len(state.requests.get("/upload/gemini-timeout/v1beta/files", [])), 1, "gemini-timeout upload start attempt count")
    assert_eq(len(state.requests.get("/gemini-upload-bytes/timeout", [])), 1, "relative X-Goog-Upload-URL must resolve against the start URL")
    assert_eq(
        [req["method"] for req in state.requests.get("/gemini-timeout/v1beta/files/vid-timeout-1", [])],
        ["GET", "GET", "GET", "DELETE"],
        "gemini-timeout must poll maxPollAttempts times then DELETE the remote file",
    )
    for deleted_path in GEMINI_DELETABLE_FILE_PATHS[1:]:
        delete_headers = state.requests[deleted_path][-1]["headers"]
        assert_eq(delete_headers.get("x-goog-api-key"), GEMINI_API_KEY, f"{deleted_path} DELETE x-goog-api-key")
    assert_eq(
        sorted(path for path, reqs in state.requests.items() for req in reqs if req["method"] == "DELETE"),
        sorted(GEMINI_DELETABLE_FILE_PATHS),
        "only uploaded Gemini files may be deleted remotely (no stray DELETE for invalid names)",
    )

    # Missing X-Goog-Upload-URL aborts before any byte upload or cleanup.
    no_url_reqs = state.requests.get("/upload/gemini-no-url/v1beta/files", [])
    assert_eq(len(no_url_reqs), 1, "gemini-no-url upload start attempt count")
    assert_eq(no_url_reqs[0]["headers"].get("x-goog-upload-header-content-length"), str(len(video_bytes)), "gemini-no-url declared content length")
    assert_eq(
        [path for path in state.requests if "gemini-no-url" in path],
        ["/upload/gemini-no-url/v1beta/files"],
        "missing X-Goog-Upload-URL must abort before uploading bytes",
    )

    # Empty SSE body and mid-stream error frames fail without replaying the request.
    for route, label in (("empty", "empty SSE stream"), ("error-429", "mid-stream RESOURCE_EXHAUSTED"), ("error-400", "mid-stream INVALID_ARGUMENT")):
        assert_eq(state.attempts.get(GEMINI_FLASH_STREAM_PATH.format(route=route)), 1, f"gemini {label} must not retry")
    assert_eq(
        [path for path in state.requests if "gemini" in path and "chat/completions" in path],
        [],
        "Gemini native transport must never call chat/completions",
    )

    print("PASS: loopback server verified Gemini Files API upload headers/bytes, poll + DELETE cleanup ordering, and native streamGenerateContent payload")

    # 10. listModels loopback GETs across all four transports: expected headers and no stray /models requests
    models_reqs = state.requests.get(MODELS_LIMIT_CONTEXT_PATH, [])
    assert_eq(len(models_reqs), 1, "models-limit-context GET attempt count")
    assert_eq(models_reqs[0]["method"], "GET", "models-limit-context method")
    models_headers = models_reqs[0]["headers"]
    assert_eq(models_headers.get("authorization"), f"Bearer {MODELS_LIMIT_CONTEXT_API_KEY}", "models-limit-context trimmed bearer key")
    assert_eq(models_headers.get("accept"), "application/json", "models-limit-context accept header")
    assert_eq(models_headers.get("x-check-profile"), "models-limit-context", "models-limit-context compat extra header")

    max_output_reqs = state.requests.get(MODELS_MAX_OUTPUT_PATH, [])
    assert_eq(len(max_output_reqs), 1, "models-max-output GET attempt count")
    assert_eq(max_output_reqs[0]["method"], "GET", "models-max-output method")
    assert_eq(max_output_reqs[0]["headers"].get("authorization"), f"Bearer {MODELS_LIMIT_CONTEXT_API_KEY}", "models-max-output bearer key")

    anthropic_models_reqs = state.requests.get(ANTHROPIC_MODELS_PATH, [])
    assert_eq(len(anthropic_models_reqs), 1, "anthropic-models GET attempt count")
    assert_eq(anthropic_models_reqs[0]["method"], "GET", "anthropic-models method")
    assert_eq(anthropic_models_reqs[0]["headers"].get("x-api-key"), "sk-ant-test-key", "anthropic-models x-api-key")
    assert_eq(anthropic_models_reqs[0]["headers"].get("anthropic-version"), "2023-06-01", "anthropic-models anthropic-version")

    responses_models_reqs = state.requests.get(RESPONSES_MODELS_PATH, [])
    assert_eq(len(responses_models_reqs), 1, "responses-models GET attempt count")
    assert_eq(responses_models_reqs[0]["method"], "GET", "responses-models method")
    assert_eq(responses_models_reqs[0]["headers"].get("authorization"), "Bearer sk-meta-test", "responses-models bearer key")

    gemini_models_reqs = state.requests.get(GEMINI_MODELS_PATH, [])
    assert_eq(len(gemini_models_reqs), 1, "gemini-models GET attempt count")
    assert_eq(gemini_models_reqs[0]["method"], "GET", "gemini-models method")
    assert_eq(gemini_models_reqs[0]["headers"].get("x-goog-api-key"), GEMINI_API_KEY, "gemini-models x-goog-api-key")

    assert_eq(
        sorted(path for path in state.requests if path.endswith("/models")),
        sorted(EXPECTED_MODELS_PATHS),
        "only the configured /models fixtures may be reached (no stray model discovery)",
    )

    print("PASS: loopback server verified /models listings across all transports, truncated tool calls, SSE hardening, and AgentLoop recovery/exhaustion")


def main() -> int:
    combined_sources = []
    for path in SOURCES:
        if not path.is_file():
            print(f"FAIL: missing required source file: {path}", file=sys.stderr)
            return 1
        combined_sources.append(path.read_text(encoding="utf-8"))

    joined_sources = "\n".join(combined_sources)
    for marker in REQUIRED_MARKERS:
        if marker not in joined_sources:
            print(f"FAIL: missing required source marker: {marker}", file=sys.stderr)
            return 1

    state = ServerState()
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    server.daemon_threads = True
    port = server.server_address[1]
    state.port = port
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
