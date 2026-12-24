#!/usr/bin/env python3
"""Offline checks for Tivano Code model lists, error bodies, endpoint validation, and Gemini file uploads.

Compiles the real `WireModelList.swift`, `GeminiFiles.swift`, `BYOKCatalog.swift`, and
`UsageLimitSignal.swift` (with the provider API helpers and `PlanLimits`/`ProviderCredits`
lifted verbatim from their production files) with `xcrun swiftc -swift-version 6
-parse-as-library` inside a temporary directory, and exercises them against an in-process
`127.0.0.1:0` loopback HTTP server:

- `WireModelList.fetch`/`modelsURL`/`models(in:wireProtocol:)` for OpenAI Chat, OpenAI
  Responses, and Anthropic model lists (context-window fallback chain, max-output precedence,
  ignoring values <= 0, reasoning hints, wrapper shapes), request headers (Bearer vs
  `x-api-key` including `useBearerAuth`, extra headers winning, `User-Agent`,
  `x-opencode-session`), and `WireError.response`/`WireErrorBody.message`/`isOverloaded`.
- `BYOKCatalog.checkEndpoint` classification (529 and overloaded 503 valid, plain 503
  unverifiable, 400/404 failed, 401 rejected) and `friendlyError(endpoint:runtimeError:)`
  formatting ("429: {json}", "401 Incorrect API key provided", bare Gemini JSON error bodies
  object and array-wrapped, Z.ai business code 1308 matching `UsageLimitSignal.matches`, and
  plain sentences left unchanged).
- `GeminiFiles` capability helpers, URL builders (including `apiBaseURL`), and the Files API
  resumable upload: headers, streamed bytes, PROCESSING -> ACTIVE polling, FAILED, timeout,
  cancellation with remote cleanup, and remote delete.

Never touches external networks, Keychain, or user data.
"""
from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import textwrap
import threading

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION_SOURCES = (
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/ZaiRegion.swift",
    "Tivano/Core/Support/CaptureRun.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/SSEByteFramer.swift",
    "Tivano/Services/Providers/OpenAICompatibleAPI.swift",
    "Tivano/Services/Providers/DeepSeekAPI.swift",
    "Tivano/Services/Providers/MetaAPI.swift",
    "Tivano/Services/Providers/ZaiAPI.swift",
    "Tivano/Services/Providers/UsageLimitSignal.swift",
    "Tivano/Services/Providers/TivanoCode/WireModelList.swift",
    "Tivano/Services/Providers/TivanoCode/GeminiFiles.swift",
    "Tivano/Services/Providers/TivanoCode/BYOKCatalog.swift",
)

PLAN_LIMITS_PATH = "Tivano/Services/Providers/PlanLimits.swift"
PROVIDER_CREDITS_PATH = "Tivano/Services/Providers/ProviderCredits.swift"

REQUIRED_MARKERS = (
    "enum WireModelList",
    "static func modelsURL",
    "static func models(in json: JSONValue, wireProtocol: WireProtocol)",
    "enum WireErrorBody",
    "static func isOverloaded",
    "static func message(in rawBody: String)",
    "static func response(statusCode: Int, body: Data)",
    "enum WireURL",
    "static func applyStandardHeaders",
    "isOpenCodeHost",
    "enum GeminiFiles",
    "static func uploadVideo",
    "static func deleteFile",
    "X-Goog-Upload-Protocol",
    "isGoogleGeminiEndpoint",
    "isMultimodalGeminiModel",
    "supportsNativeVideo",
    "apiRootComponents",
    "apiBaseURL",
    "static func checkEndpoint",
    "enum EndpointValidation",
    "friendlyError(endpoint: BYOKEndpoint, runtimeError: String)",
    "static func matches(_ text: String)",
)

# Gemini loopback fixtures shared by the handler and the server observations.
GEMINI_VIDEO_BYTE_COUNT = 4096
GEMINI_API_KEY = "gemini-test-key"
GEMINI_EXTRA_HEADER = {"x-check-profile": "gemini-native"}
GEMINI_DISPLAY_NAME = 'clip "draft".mp4'
GEMINI_OK_FILE_PATH = "/gemini-ok/v1beta/files/vid-ok-1"
GEMINI_FAIL_FILE_PATH = "/gemini-fail/v1beta/files/vid-fail-1"
GEMINI_FAIL_IMMEDIATE_FILE_PATH = "/gemini-fail-immediate/v1beta/files/vid-fail-immediate-1"
GEMINI_TIMEOUT_FILE_PATH = "/gemini-timeout/v1beta/files/vid-timeout-1"
GEMINI_CANCEL_FILE_PATH = "/gemini-cancel/v1beta/files/vid-cancel-1"
# Every file the server may be asked to DELETE; anything else is a stray cleanup request.
GEMINI_DELETABLE_FILE_PATHS = (
    GEMINI_OK_FILE_PATH,
    GEMINI_FAIL_FILE_PATH,
    GEMINI_FAIL_IMMEDIATE_FILE_PATH,
    GEMINI_TIMEOUT_FILE_PATH,
    GEMINI_CANCEL_FILE_PATH,
)

# Model-list fixtures (GET, server-observed below).
MODELS_LIMIT_CONTEXT_PATH = "/models-limit-context/v1/models"
MODELS_LIMIT_CONTEXT_API_KEY = "sk-models-test"
MODELS_MAX_OUTPUT_PATH = "/models-max-output/v1/models"
ANTHROPIC_MODELS_PATH = "/anthropic-models/v1/models"
RESPONSES_MODELS_PATH = "/responses-models/v1/models"
MODELS_REASONING_PATH = "/models-reasoning/v1/models"
MODELS_EXTRA_HEADERS_PATH = "/models-extra-headers/v1/models"
MODELS_EMPTY_KEY_PATH = "/openai-empty-key/v1/models"
MODELS_UNAUTHORIZED_PATH = "/models-unauthorized/v1/models"
FULL_PATH_CHAT_MODELS_PATH = "/full-path-chat/v1/models"
FULL_PATH_RESPONSES_MODELS_PATH = "/full-path-responses/v1/models"
FULL_PATH_ANTHROPIC_MODELS_PATH = "/full-path-anthropic/v1/models"
ANTHROPIC_BEARER_MODELS_PATH = "/anthropic-bearer/v1/models"
ANTHROPIC_OVERRIDE_MODELS_PATH = "/anthropic-override/v1/models"
EXPECTED_MODELS_PATHS = (
    MODELS_LIMIT_CONTEXT_PATH,
    MODELS_MAX_OUTPUT_PATH,
    ANTHROPIC_MODELS_PATH,
    RESPONSES_MODELS_PATH,
    MODELS_REASONING_PATH,
    MODELS_EXTRA_HEADERS_PATH,
    MODELS_EMPTY_KEY_PATH,
    MODELS_UNAUTHORIZED_PATH,
    FULL_PATH_CHAT_MODELS_PATH,
    FULL_PATH_RESPONSES_MODELS_PATH,
    FULL_PATH_ANTHROPIC_MODELS_PATH,
    ANTHROPIC_BEARER_MODELS_PATH,
    ANTHROPIC_OVERRIDE_MODELS_PATH,
)

# checkEndpoint routes.
CHECK_ROUTES = {
    "/check-529/v1/models": (529, {"error": {"message": "Overloaded"}}),
    "/check-503-overloaded/v1/models": (503, {"error": {"message": "Service temporarily overloaded"}}),
    "/check-503-plain/v1/models": (503, {"error": {"message": "Service temporarily unavailable"}}),
    "/check-400/v1/models": (400, {"error": {"message": "Bad request"}}),
    "/check-404/v1/models": (404, {"error": {"message": "Not found"}}),
    "/check-401/v1/models": (401, {"error": {"message": "Invalid API key"}}),
}
CHECK_EMPTY_KEY_PATH = "/check-empty-key/v1/models"


def simple_models_body() -> dict:
    return {"data": [{"id": "route/test", "display_name": "Route Test"}]}


def models_limit_context_body() -> dict:
    """`/models` listing walking the context-window fallback chain:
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
    """Max-output fallback precedence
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
    """Anthropic `/v1/models` listing (max_tokens -> max_output_tokens -> limit.output)."""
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
    """Responses `/v1/models` listing (max_output_tokens / limit.output)."""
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


def models_reasoning_body() -> dict:
    """Server-advertised reasoning hints across supported effort/parameter/variant forms."""
    return {
        "data": [
            {
                "id": "hint/explicit-efforts",
                "display_name": "Explicit Efforts",
                "reasoning": True,
                "supported_efforts": ["max", "high", "low", "invalid-tier"],
            },
            {
                "id": "hint/params-effort",
                "display_name": "Params Effort",
                "supported_parameters": ["temperature", "reasoning_effort"],
            },
            {
                "id": "hint/params-plain",
                "display_name": "Params Plain",
                "supported_parameters": ["temperature", "top_p"],
            },
            {
                "id": "hint/variants",
                "display_name": "Variants",
                "variants": {"medium": {}, "high": {}, "bogus": {}},
            },
            {
                "id": "hint/explicit-off",
                "display_name": "Explicit Off",
                "reasoning": False,
                "supported_efforts": ["high"],
            },
            {
                "id": "hint/capability-true",
                "display_name": "Capability True",
                "capabilities": {"reasoning": True},
            },
            {
                "id": "hint/efforts-key",
                "display_name": "Efforts Key",
                "reasoning_efforts": ["off", "minimal", "xhigh", "max"],
            },
            {"id": "hint/plain", "display_name": "Plain"},
        ]
    }


def gemini_video_bytes() -> bytes:
    """Deterministic pseudo-random payload; the Swift harness writes the identical bytes to a temp file."""
    return bytes(((index * 31 + 7) & 0xFF) for index in range(GEMINI_VIDEO_BYTE_COUNT))


def gemini_file(file_name: str, uri: str, state: str, error_message: str | None = None) -> dict:
    file: dict = {
        "name": file_name,
        "uri": uri,
        "mimeType": "video/mp4",
        "state": state,
    }
    if error_message is not None:
        file["error"] = {"message": error_message}
    return file


class ServerState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.attempts = {}
        self.requests = {}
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

        def _send_json(self, status: int, payload, extra_headers=None) -> None:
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

        def _handle_upload_start(self) -> bool:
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
                    "cancel": f"{origin}/gemini-upload-bytes/cancel",
                }
                if route in upload_locations:
                    self._send_json(200, {}, extra_headers={"X-Goog-Upload-URL": upload_locations[route]})
                    return True
                if route == "no-url":
                    # HTTP 200 without the resumable upload location header.
                    self._send_json(200, {})
                    return True
            return False

        def _handle_gemini_post(self) -> bool:
            path = self.path
            origin = state.origin
            if self._handle_upload_start():
                return True
            if path == "/gemini-upload-bytes/ok":
                self._send_json(200, {"file": gemini_file("files/vid-ok-1", origin + GEMINI_OK_FILE_PATH, "PROCESSING")})
                return True
            if path == "/gemini-upload-bytes/fail":
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-fail-1", origin + GEMINI_FAIL_FILE_PATH, "PROCESSING")},
                )
                return True
            if path == "/gemini-upload-bytes/fail-immediate":
                # Already FAILED in the upload response with no error message: exercises the fallback
                # reason and the remote cleanup that must happen before any polling.
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-fail-immediate-1",
                        origin + GEMINI_FAIL_IMMEDIATE_FILE_PATH,
                        "FAILED",
                    )},
                )
                return True
            if path == "/gemini-upload-bytes/timeout":
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-timeout-1", origin + GEMINI_TIMEOUT_FILE_PATH, "PROCESSING")},
                )
                return True
            if path == "/gemini-upload-bytes/cancel":
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-cancel-1", origin + GEMINI_CANCEL_FILE_PATH, "PROCESSING")},
                )
                return True
            return False

        def _handle_gemini_get(self, attempt: int) -> bool:
            origin = state.origin
            if self.path == GEMINI_OK_FILE_PATH:
                # First poll still PROCESSING, every later poll ACTIVE.
                poll_state = "PROCESSING" if attempt == 1 else "ACTIVE"
                self._send_json(200, {"file": gemini_file("files/vid-ok-1", origin + GEMINI_OK_FILE_PATH, poll_state)})
                return True
            if self.path == GEMINI_FAIL_FILE_PATH:
                self._send_json(
                    200,
                    {"file": gemini_file(
                        "files/vid-fail-1",
                        origin + GEMINI_FAIL_FILE_PATH,
                        "FAILED",
                        "Video processing failed: unsupported codec",
                    )},
                )
                return True
            if self.path == GEMINI_TIMEOUT_FILE_PATH:
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-timeout-1", origin + GEMINI_TIMEOUT_FILE_PATH, "PROCESSING")},
                )
                return True
            if self.path == GEMINI_CANCEL_FILE_PATH:
                # Never becomes ACTIVE; the Swift harness cancels while polling.
                self._send_json(
                    200,
                    {"file": gemini_file("files/vid-cancel-1", origin + GEMINI_CANCEL_FILE_PATH, "PROCESSING")},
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
            state.record(self.path, "POST", headers, body_json, raw_body=raw_body)
            if self._handle_gemini_post():
                return
            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

        def do_GET(self) -> None:
            attempt = state.record(self.path, "GET", self._lowercased_headers(), None)
            if self._handle_gemini_get(attempt):
                return
            routes = {
                MODELS_LIMIT_CONTEXT_PATH: models_limit_context_body,
                MODELS_MAX_OUTPUT_PATH: models_max_output_body,
                ANTHROPIC_MODELS_PATH: anthropic_models_body,
                RESPONSES_MODELS_PATH: responses_models_body,
                MODELS_REASONING_PATH: models_reasoning_body,
                MODELS_EXTRA_HEADERS_PATH: simple_models_body,
                MODELS_EMPTY_KEY_PATH: simple_models_body,
                FULL_PATH_CHAT_MODELS_PATH: simple_models_body,
                FULL_PATH_RESPONSES_MODELS_PATH: simple_models_body,
                FULL_PATH_ANTHROPIC_MODELS_PATH: simple_models_body,
                ANTHROPIC_BEARER_MODELS_PATH: simple_models_body,
                ANTHROPIC_OVERRIDE_MODELS_PATH: simple_models_body,
            }
            if self.path in routes:
                self._send_json(200, routes[self.path]())
                return
            if self.path == MODELS_UNAUTHORIZED_PATH:
                self._send_json(401, {"error": {"message": "Invalid API key"}})
                return
            if self.path in CHECK_ROUTES:
                status, payload = CHECK_ROUTES[self.path]
                self._send_json(status, payload)
                return
            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

        def do_DELETE(self) -> None:
            self._read_raw_body()
            state.record(self.path, "DELETE", self._lowercased_headers(), None)
            if self._handle_gemini_delete():
                return
            self._send_json(404, {"error": {"message": f"Unknown route: {self.path}"}})

    return LoopbackHandler


SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

enum ProviderError: LocalizedError, Sendable {
    case notRunning
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notRunning: "The agent session is not running."
        case .failed(let message): message
        }
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
'''

SWIFT_HARNESS = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if !(try condition()) { throw CheckFailure(message) }
}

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

// MARK: - WireError, WireErrorBody, WireURL

func testWireErrorAndErrorBody() throws {
    if case .authFailed(let status, let message) = WireError.response(
        statusCode: 401,
        body: Data(#"{"error":{"message":"Invalid API key"}}"#.utf8)
    ) {
        try expect(status == 401 && message == "Invalid API key", "401 must map to authFailed with body message")
    } else {
        throw CheckFailure("401 must map to WireError.authFailed")
    }
    if case .authFailed(let status, let message) = WireError.response(
        statusCode: 403,
        body: Data(#"{"error":{"message":"Forbidden"}}"#.utf8)
    ) {
        try expect(status == 403 && message == "Forbidden", "403 must map to authFailed with body message")
    } else {
        throw CheckFailure("403 must map to WireError.authFailed")
    }
    let rawBody = #"{"error":{"message":"Server exploded"}}"#
    if case .httpError(let status, let body) = WireError.response(statusCode: 500, body: Data(rawBody.utf8)) {
        try expect(status == 500 && body == rawBody, "500 must map to httpError with the raw body")
    } else {
        throw CheckFailure("500 must map to WireError.httpError")
    }
    let oversized = Data(repeating: 0x61, count: 20_000)
    if case .httpError(_, let truncated) = WireError.response(statusCode: 502, body: oversized) {
        try expect(truncated.count == 16_384, "error bodies must be capped at 16 KiB, got \(truncated.count)")
    } else {
        throw CheckFailure("502 must map to WireError.httpError")
    }

    let messageCases: [(String, String, String)] = [
        (#"{"response":{"error":{"message":"outer wrapped"}}}"#, "outer wrapped", "response error message"),
        (#"{"response":{"error":"string wrapped"}}"#, "string wrapped", "response error string"),
        (#"{"error":{"message":"Incorrect API key provided"}}"#, "Incorrect API key provided", "error message"),
        (#"{"error":"error string"}"#, "error string", "error string"),
        (#"{"message":"top message"}"#, "top message", "top-level message"),
        (#"[{"error":{"code":400,"message":"Input token count exceeds the maximum number of tokens"}}]"#, "Input token count exceeds the maximum number of tokens", "array-wrapped Gemini error"),
        ("   plain failure text  ", "plain failure text", "plain text"),
        ("   ", "", "whitespace body"),
    ]
    for (raw, expected, label) in messageCases {
        let actual = WireErrorBody.message(in: raw)
        try expect(actual == expected, "\(label): expected \(expected) got \(actual)")
    }
    let longPlain = String(repeating: "x", count: 600)
    try expect(WireErrorBody.message(in: longPlain).count == 500, "bare bodies must be capped at 500 characters")

    for marker in ["overloaded", "server_is_overloaded", "service_overloaded", "server_shutting_down", "backend_unavailable"] {
        try expect(WireErrorBody.isOverloaded("Error: \(marker)"), "\(marker) must classify as overloaded")
    }
    try expect(WireErrorBody.isOverloaded("SERVER_IS_OVERLOADED"), "overload markers must be case-insensitive")
    try expect(!WireErrorBody.isOverloaded("Temporarily unavailable"), "plain unavailable body must not classify as overloaded")
    try expect(!WireErrorBody.isOverloaded(""), "empty body must not classify as overloaded")

    try expect(WireURL.isOpenCodeHost("https://opencode.ai/zen/go/v1"), "opencode.ai must be an OpenCode host")
    try expect(WireURL.isOpenCodeHost("https://API.OPENCODE.AI/v1"), "OpenCode subdomain match must be case-insensitive")
    try expect(!WireURL.isOpenCodeHost("https://opencode.ai.evil.test/v1"), "look-alike OpenCode host must not match")
    try expect(!WireURL.isOpenCodeHost("https://opencode.ai.example.invalid/v1"), "suffix look-alike must not match")
    try expect(!WireURL.isOpenCodeHost("http://127.0.0.1:11434/v1"), "loopback host must not match OpenCode")
    try expect(!WireURL.isOpenCodeHost(""), "empty base URL must not match OpenCode")

    var openCodeRequest = URLRequest(url: URL(string: "https://opencode.ai/zen/go/v1/chat/completions")!)
    WireURL.applyStandardHeaders(
        to: &openCodeRequest,
        baseURL: "https://opencode.ai/zen/go/v1",
        sessionID: " ses_abc ",
        compat: WireCompat()
    )
    try expect(openCodeRequest.value(forHTTPHeaderField: "x-opencode-session") == "ses_abc", "OpenCode session id must be trimmed and sent")
    try expect(openCodeRequest.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Tivano/") == true, "standard headers must send a Tivano User-Agent")

    var fallbackSessionRequest = URLRequest(url: URL(string: "https://opencode.ai/zen/go/v1/chat/completions")!)
    WireURL.applyStandardHeaders(
        to: &fallbackSessionRequest,
        baseURL: "https://opencode.ai/zen/go/v1",
        sessionID: nil,
        compat: WireCompat()
    )
    let fallbackSession = fallbackSessionRequest.value(forHTTPHeaderField: "x-opencode-session") ?? ""
    try expect(fallbackSession.hasPrefix("tivano-") && fallbackSession.count > "tivano-".count, "missing OpenCode session id must use a tivano- fallback")

    var nonOpenCodeRequest = URLRequest(url: URL(string: "https://api.example.test/v1/chat/completions")!)
    WireURL.applyStandardHeaders(
        to: &nonOpenCodeRequest,
        baseURL: "https://api.example.test/v1",
        sessionID: "ses_abc",
        compat: WireCompat()
    )
    try expect(nonOpenCodeRequest.value(forHTTPHeaderField: "x-opencode-session") == nil, "non-OpenCode hosts must not send x-opencode-session")
    try expect(nonOpenCodeRequest.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("Tivano/") == true, "non-OpenCode hosts still send the Tivano User-Agent")

    var overrideCompat = WireCompat()
    overrideCompat.extraHeaders = [
        "user-agent": "Custom/2",
        "x-opencode-session": "extra-session",
        "X-Custom": "1",
    ]
    var overrideRequest = URLRequest(url: URL(string: "https://opencode.ai/zen/go/v1/chat/completions")!)
    WireURL.applyStandardHeaders(
        to: &overrideRequest,
        baseURL: "https://opencode.ai/zen/go/v1",
        sessionID: "ses_abc",
        compat: overrideCompat
    )
    try expect(overrideRequest.value(forHTTPHeaderField: "User-Agent") == "Custom/2", "extra User-Agent header must win over the default")
    try expect(overrideRequest.value(forHTTPHeaderField: "x-opencode-session") == "extra-session", "extra x-opencode-session header must win")
    try expect(overrideRequest.value(forHTTPHeaderField: "X-Custom") == "1", "extra headers must be applied")

    print("PASS: WireError.response, WireErrorBody.message/isOverloaded, WireURL opencode host and standard headers")
}

// MARK: - WireModelList.modelsURL

func testModelsURL() throws {
    func resolved(_ protocolKind: WireProtocol, _ baseURL: String) throws -> String {
        try WireModelList.modelsURL(protocolKind, baseURL: baseURL).absoluteString
    }
    let chatCases: [(String, String)] = [
        ("https://api.example.test/v1", "https://api.example.test/v1/models"),
        ("https://api.example.test/v1/", "https://api.example.test/v1/models"),
        ("https://api.example.test/v1/chat/completions", "https://api.example.test/v1/models"),
        ("https://api.example.test/v1/chat/completions/", "https://api.example.test/v1/models"),
    ]
    for (base, expected) in chatCases {
        try expect(try resolved(.openAIChat, base) == expected, "OpenAI Chat modelsURL(\(base)) mismatch")
    }
    let responseCases: [(String, String)] = [
        ("https://api.example.test/v1", "https://api.example.test/v1/models"),
        ("https://api.example.test/v1/responses", "https://api.example.test/v1/models"),
        ("https://api.example.test/v1/chat/completions", "https://api.example.test/v1/models"),
    ]
    for (base, expected) in responseCases {
        try expect(try resolved(.openAIResponses, base) == expected, "OpenAI Responses modelsURL(\(base)) mismatch")
    }
    let anthropicCases: [(String, String)] = [
        ("https://api.anthropic.com", "https://api.anthropic.com/v1/models"),
        ("https://api.anthropic.com/v1", "https://api.anthropic.com/v1/models"),
        ("https://api.anthropic.com/v1/", "https://api.anthropic.com/v1/models"),
        ("https://api.anthropic.com/v1/messages", "https://api.anthropic.com/v1/models"),
        ("https://api.anthropic.com/v1/messages/", "https://api.anthropic.com/v1/models"),
        ("https://api.anthropic.com/v1/models", "https://api.anthropic.com/v1/models"),
        ("https://gateway.example.test/anthropic", "https://gateway.example.test/anthropic/v1/models"),
        ("https://gateway.example.test/anthropic/v1/messages", "https://gateway.example.test/anthropic/v1/models"),
    ]
    for (base, expected) in anthropicCases {
        try expect(try resolved(.anthropicMessages, base) == expected, "Anthropic modelsURL(\(base)) mismatch")
    }
    try expectTransportThrow("empty base URL") { try WireModelList.modelsURL(.openAIChat, baseURL: "") }
    try expectTransportThrow("schemeless base URL") { try WireModelList.modelsURL(.openAIChat, baseURL: "no-scheme.example.test/v1") }

    print("PASS: WireModelList.modelsURL handles base URLs naming the full request path and rejects invalid URLs")
}

// MARK: - Loopback model list checks

func runModelListChecks(baseURL: String) async throws {
    let discoveredModels = try await WireModelList.fetch(
        .openAIChat,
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
        "model list limit.context fallback mismatch: \(discoveredModels)"
    )

    let maxOutputModels = try await WireModelList.fetch(
        .openAIChat,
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
        "maxOutputTokens fallback mismatch: \(maxOutputModels)"
    )

    let anthropicModels = try await WireModelList.fetch(
        .anthropicMessages,
        baseURL: "\(baseURL)/anthropic-models",
        apiKey: "sk-ant-test-key",
        compat: WireCompat()
    )
    try expect(
        anthropicModels == [
            DiscoveredWireModel(id: "claude-opus-4-7", displayName: "Claude Opus 4.7", contextWindow: 1_000_000, maxOutputTokens: 128_000),
            DiscoveredWireModel(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6", contextWindow: 200_000, maxOutputTokens: 64_000),
            DiscoveredWireModel(id: "claude-haiku-4-5", displayName: "Claude Haiku 4.5", contextWindow: nil, maxOutputTokens: 8_192),
            DiscoveredWireModel(id: "claude-zero", displayName: "Claude Zero", contextWindow: nil, maxOutputTokens: nil),
        ],
        "Anthropic maxOutputTokens mismatch: \(anthropicModels)"
    )

    let responsesModels = try await WireModelList.fetch(
        .openAIResponses,
        baseURL: "\(baseURL)/responses-models/v1",
        apiKey: "sk-meta-test",
        compat: WireCompat()
    )
    try expect(
        responsesModels == [
            DiscoveredWireModel(id: "gpt-5.4", displayName: "GPT-5.4", contextWindow: 400_000, maxOutputTokens: 128_000),
            DiscoveredWireModel(id: "muse-spark-1.3", displayName: "Spark 1.3", contextWindow: 1_048_576, maxOutputTokens: 65_536),
            DiscoveredWireModel(id: "responses-zero", displayName: "Responses Zero", contextWindow: nil, maxOutputTokens: nil),
        ],
        "Responses maxOutputTokens mismatch: \(responsesModels)"
    )

    let reasoningModels = try await WireModelList.fetch(
        .openAIChat,
        baseURL: "\(baseURL)/models-reasoning/v1",
        apiKey: "sk-reasoning-key",
        compat: WireCompat()
    )
    try expect(reasoningModels.count == 8, "reasoning fixture must yield 8 models, got \(reasoningModels.count)")
    let expectedReasoning: [(String, Bool?, [String]?)] = [
        ("hint/explicit-efforts", true, ["low", "high", "max"]),
        ("hint/params-effort", true, nil),
        ("hint/params-plain", false, nil),
        ("hint/variants", true, ["medium", "high"]),
        ("hint/explicit-off", false, nil),
        ("hint/capability-true", true, nil),
        ("hint/efforts-key", true, ["off", "minimal", "xhigh", "max"]),
        ("hint/plain", nil, nil),
    ]
    for (index, expected) in expectedReasoning.enumerated() {
        let model = reasoningModels[index]
        try expect(
            model.id == expected.0 && model.supportsReasoning == expected.1 && model.reasoningEfforts == expected.2,
            "reasoning hint mismatch for \(expected.0): got \(model)"
        )
    }

    // Base URLs naming the full request path reach the matching /models endpoint.
    for (protocolKind, path, apiKey) in [
        (WireProtocol.openAIChat, "/full-path-chat/v1/chat/completions", "sk-full"),
        (WireProtocol.openAIResponses, "/full-path-responses/v1/responses", "sk-meta-full"),
        (WireProtocol.anthropicMessages, "/full-path-anthropic/v1/messages", "sk-ant-full"),
    ] {
        let models = try await WireModelList.fetch(
            protocolKind,
            baseURL: "\(baseURL)\(path)",
            apiKey: apiKey,
            compat: WireCompat()
        )
        try expect(
            models == [DiscoveredWireModel(id: "route/test", displayName: "Route Test", contextWindow: nil, maxOutputTokens: nil)],
            "full-path \(protocolKind.rawValue) model fetch mismatch: \(models)"
        )
    }

    // Anthropic auth header variants: useBearerAuth, extra-header override, and plain x-api-key (above).
    var bearerCompat = WireCompat()
    bearerCompat.useBearerAuth = true
    let bearerModels = try await WireModelList.fetch(
        .anthropicMessages,
        baseURL: "\(baseURL)/anthropic-bearer/v1",
        apiKey: "  sk-ant-bearer-key  ",
        compat: bearerCompat
    )
    try expect(bearerModels.count == 1, "anthropic bearer fetch must return the route model")

    var overrideCompat = WireCompat()
    overrideCompat.useBearerAuth = true
    overrideCompat.extraHeaders = ["Authorization": "Bearer custom-gateway-token"]
    let overrideModels = try await WireModelList.fetch(
        .anthropicMessages,
        baseURL: "\(baseURL)/anthropic-override/v1",
        apiKey: "sk-ant-test-key",
        compat: overrideCompat
    )
    try expect(overrideModels.count == 1, "anthropic extra-header override fetch must return the route model")

    var extraHeadersCompat = WireCompat()
    extraHeadersCompat.extraHeaders = ["User-Agent": "CustomUA/9", "x-check-profile": "override"]
    let extraModels = try await WireModelList.fetch(
        .openAIChat,
        baseURL: "\(baseURL)/models-extra-headers/v1",
        apiKey: "sk-extra",
        compat: extraHeadersCompat
    )
    try expect(extraModels.count == 1, "extra-header model fetch must return the route model")

    let emptyKeyModels = try await WireModelList.fetch(
        .openAIChat,
        baseURL: "\(baseURL)/openai-empty-key/v1",
        apiKey: "   ",
        compat: WireCompat()
    )
    try expect(emptyKeyModels.count == 1, "empty-key model fetch must return the route model")

    let unauthorized = try await expectWireError("unauthorized model fetch") {
        try await WireModelList.fetch(
            .openAIChat,
            baseURL: "\(baseURL)/models-unauthorized/v1",
            apiKey: "sk-bad",
            compat: WireCompat()
        )
    }
    if case .authFailed(let status, let message) = unauthorized {
        try expect(status == 401 && message.contains("Invalid API key"), "401 model fetch must throw authFailed with the body message")
    } else {
        throw CheckFailure("401 model fetch must throw WireError.authFailed, got \(unauthorized)")
    }

    // Direct parse shapes: data/models/bare-array wrappers, duplicate/empty IDs, Anthropic id requirement.
    let wrapperItems: [JSONValue] = [
        .object(["id": .string("w/one"), "name": .string("One"), "display_name": .string("One Display")]),
        .object(["name": .string("w/name-only"), "display_name": .string("Name Only")]),
        .object(["id": .string("")]),
        .object(["id": .string("w/one")]),
    ]
    let wrappers: [JSONValue] = [
        .object(["data": .array(wrapperItems)]),
        .object(["models": .array(wrapperItems)]),
        .array(wrapperItems),
    ]
    for wrapper in wrappers {
        let parsed = WireModelList.models(in: wrapper, wireProtocol: .openAIChat)
        try expect(
            parsed == [
                DiscoveredWireModel(id: "w/one", displayName: "One Display", contextWindow: nil),
                DiscoveredWireModel(id: "w/name-only", displayName: "Name Only", contextWindow: nil),
            ],
            "OpenAI wrapper parse mismatch: \(parsed)"
        )
    }
    let anthropicNameOnly = WireModelList.models(
        in: .object(["data": .array([.object(["name": .string("claude-name-only"), "display_name": .string("Name Only")])])]),
        wireProtocol: .anthropicMessages
    )
    try expect(anthropicNameOnly.isEmpty, "Anthropic model items must require an id rather than falling back to name")

    print("PASS: loopback model lists (OpenAI Chat, Responses, Anthropic), reasoning hints, full-path URLs, and fetch error mapping")
}

// MARK: - BYOKCatalog.checkEndpoint

func testCheckEndpoint(baseURL: String) async throws {
    func endpoint(_ path: String) -> BYOKEndpoint {
        BYOKEndpoint(
            id: "check-\(path)",
            name: "Check",
            presetKind: nil,
            baseURL: "\(baseURL)\(path)",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Check API Key"),
            compat: WireCompat(),
            models: [],
            isEnabled: true,
            autoDiscoverModels: true
        )
    }

    let cases: [(String, BYOKCatalog.EndpointValidation, String)] = [
        ("/check-529/v1", .valid, "529"),
        ("/check-503-overloaded/v1", .valid, "overloaded 503"),
        ("/check-503-plain/v1", .unverifiable, "plain 503"),
        ("/check-400/v1", .failed, "400"),
        ("/check-404/v1", .failed, "404"),
        ("/check-401/v1", .rejected, "401"),
    ]
    for (path, expected, label) in cases {
        let result = await BYOKCatalog.checkEndpoint(endpoint(path), apiKey: "sk-check")
        try expect(result == expected, "checkEndpoint \(label): expected \(expected), got \(result)")
    }
    let emptyKeyResult = await BYOKCatalog.checkEndpoint(endpoint("/check-empty-key/v1"), apiKey: "   ")
    try expect(emptyKeyResult == .rejected, "checkEndpoint with empty key must be rejected without a request")

    print("PASS: BYOKCatalog.checkEndpoint classifies 529/overloaded 503/plain 503/400/404/401 and missing keys")
}

// MARK: - BYOKCatalog.friendlyError(endpoint:runtimeError:)

func testFriendlyErrorRuntime() throws {
    let openAI = BYOKCatalog.openAITemplate()
    let gemini = BYOKCatalog.geminiTemplate()
    let zai = BYOKCatalog.zaiEndpoint(region: .global)

    let rateLimited = BYOKCatalog.friendlyError(
        endpoint: openAI,
        runtimeError: #"429: {"error":{"message":"Rate limit reached"}}"#
    )
    try expect(
        rateLimited.contains(openAI.name) && rateLimited.contains("rate-limited"),
        "429: {json} must map to the rate-limit sentence, got \(rateLimited)"
    )

    let rejected = BYOKCatalog.friendlyError(endpoint: openAI, runtimeError: "401 Incorrect API key provided")
    try expect(
        rejected.contains(openAI.name) && rejected.contains("rejected the API key"),
        "401 sentence must map to the rejected-key sentence, got \(rejected)"
    )

    let geminiObjectBody = BYOKCatalog.friendlyError(
        endpoint: gemini,
        runtimeError: #"{"error":{"code":429,"message":"Quota exceeded","status":"RESOURCE_EXHAUSTED"}}"#
    )
    try expect(
        geminiObjectBody.contains(gemini.name) && geminiObjectBody.contains("rate-limited"),
        "bare Gemini JSON error object with error.code must map status, got \(geminiObjectBody)"
    )
    let geminiArrayBody = BYOKCatalog.friendlyError(
        endpoint: gemini,
        runtimeError: #"[{"error":{"code":429,"message":"Quota exceeded"}}]"#
    )
    try expect(
        geminiArrayBody.contains(gemini.name) && geminiArrayBody.contains("rate-limited"),
        "array-wrapped Gemini JSON error with error.code must map status, got \(geminiArrayBody)"
    )

    let zaiPlanLimit = BYOKCatalog.friendlyError(
        endpoint: zai,
        runtimeError: #"{"error":{"code":"1308","message":"Weekly quota reached"}}"#
    )
    try expect(
        zaiPlanLimit.contains("GLM Coding Plan usage limit") && UsageLimitSignal.matches(zaiPlanLimit),
        "Z.ai business code 1308 must produce the plan limit sentence matching UsageLimitSignal, got \(zaiPlanLimit)"
    )
    let zaiPlanLimitNumeric = BYOKCatalog.friendlyError(
        endpoint: zai,
        runtimeError: #"{"error":{"code":1308,"message":"Weekly quota reached"}}"#
    )
    try expect(
        zaiPlanLimitNumeric == zaiPlanLimit,
        "numeric Z.ai business code 1308 must produce the same plan limit sentence"
    )

    let plain = "Provider at capacity, try later"
    try expect(
        BYOKCatalog.friendlyError(endpoint: openAI, runtimeError: plain) == plain,
        "plain sentence without a status must pass through unchanged"
    )
    let leadingNumber = "200 models remain in this window"
    try expect(
        BYOKCatalog.friendlyError(endpoint: openAI, runtimeError: leadingNumber) == leadingNumber,
        "a leading number that is not an HTTP status must stay unchanged"
    )

    let meta = BYOKCatalog.metaEndpoint()
    // Neutral wording, so only the status in the prefix can pick the sentence.
    let rateLimitJSON = #"{"error":{"message":"Try again shortly"}}"#
    let responsesRateLimited = BYOKCatalog.friendlyError(
        endpoint: meta,
        runtimeError: "tivano-meta API error (429): \(rateLimitJSON)"
    )
    let chatRateLimited = BYOKCatalog.friendlyError(
        endpoint: meta,
        runtimeError: "429: \(rateLimitJSON)"
    )
    try expect(
        responsesRateLimited == chatRateLimited
            && responsesRateLimited.contains(meta.name)
            && responsesRateLimited.contains("rate-limited"),
        "Responses 429 prefix must match 429: {json}, got \(responsesRateLimited) vs \(chatRateLimited)"
    )

    let responsesUnauthorized = BYOKCatalog.friendlyError(
        endpoint: meta,
        runtimeError: #"tivano-meta API error (401): {"error":{"message":"Request refused"}}"#
    )
    try expect(
        responsesUnauthorized.contains(meta.name) && responsesUnauthorized.contains("rejected the API key"),
        "Responses 401 prefix must map to the rejected-key sentence, got \(responsesUnauthorized)"
    )

    let jsonWithMetadata = BYOKCatalog.friendlyError(
        endpoint: openAI,
        runtimeError: "{\"error\":{\"message\":\"Bad value {1}\"}}\nRequest ID: req_12345"
    )
    try expect(
        jsonWithMetadata == "Bad value {1}",
        "JSON body followed by a metadata line must extract the leading JSON message and ignore trailing lines, got \(jsonWithMetadata)"
    )

    let jsonStatusWithMetadata = BYOKCatalog.friendlyError(
        endpoint: gemini,
        runtimeError: "{\"error\":{\"code\":429,\"message\":\"Quota exceeded\"}}\nRequest ID: req_999"
    )
    try expect(
        jsonStatusWithMetadata == geminiObjectBody,
        "JSON body with status code followed by a metadata line must extract status from the leading JSON object, got \(jsonStatusWithMetadata)"
    )

    let unclosedJSON = "{not valid json\nRequest ID: req_1"
    let unclosedResult = BYOKCatalog.friendlyError(endpoint: openAI, runtimeError: unclosedJSON)
    try expect(
        unclosedResult == unclosedJSON,
        "unclosed JSON-like body must pass through unchanged, got \(unclosedResult)"
    )

    let invalidJSONPrefix = "{not: valid} trailing detail"
    let invalidPrefixResult = BYOKCatalog.friendlyError(endpoint: openAI, runtimeError: invalidJSONPrefix)
    try expect(
        invalidPrefixResult == invalidJSONPrefix,
        "invalid JSON-like prefix must not drop trailing text, got \(invalidPrefixResult)"
    )

    print("PASS: BYOKCatalog.friendlyError(endpoint:runtimeError:) formats wire statuses, Responses prefixes, Gemini/trailing-metadata JSON bodies, Z.ai 1308, and plain sentences")
}

// MARK: - GeminiFiles

func runGeminiChecks(baseURL: String) async throws {
    let geminiAPIKey = "gemini-test-key"
    var geminiCompat = WireCompat()
    geminiCompat.extraHeaders = ["X-Check-Profile": "gemini-native"]
    let geminiBaseURL = "\(baseURL)/gemini-ok/v1beta"

    // (a) Capability helpers
    let googleBaseURL = "https://generativelanguage.googleapis.com/v1beta"
    let googleEndpoint = makeEndpoint(nil, baseURL: googleBaseURL)
    let openAIEndpoint = makeEndpoint(.openai, baseURL: "https://api.openai.com/v1")

    try expect(GeminiFiles.isGoogleGeminiEndpoint(googleEndpoint), "Google host must be detected as a Gemini endpoint")
    try expect(
        GeminiFiles.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "https://GenerativeLanguage.googleapis.com/v1beta/openai/")),
        "Gemini host match must be case-insensitive and path-independent"
    )
    try expect(
        GeminiFiles.isGoogleGeminiEndpoint(makeEndpoint(.gemini, baseURL: "https://proxy.example.invalid/gemini")),
        "presetKind .gemini must match regardless of host"
    )
    try expect(
        GeminiFiles.isGoogleGeminiEndpoint(makeEndpoint(.openai, baseURL: "https://generativelanguage.googleapis.com/v1beta")),
        "Google host must match even with a foreign presetKind"
    )
    try expect(!GeminiFiles.isGoogleGeminiEndpoint(openAIEndpoint), "OpenAI endpoint must not match Gemini")
    try expect(
        !GeminiFiles.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "https://generativelanguage.googleapis.com.example.invalid/v1beta")),
        "Look-alike host must not match Gemini"
    )
    try expect(!GeminiFiles.isGoogleGeminiEndpoint(makeEndpoint(nil, baseURL: "")), "Empty baseURL must not match Gemini")

    let multimodalModels = ["gemini-2.5-pro", "models/gemini-2.5-flash", "  Gemini-2.5-Pro  ", "gemini-2.0-flash-exp", "gemini-2.5-flash-lite"]
    let nonMultimodalModels = [
        "gemini-embedding-001", "models/gemini-embedding-001", "embedding-gemini-001", "aqa-model",
        "imagen-4.0-generate-001", "veo-2.0-generate-001", "gemini-2.5-flash-preview-tts", "lyria-001",
        "whisper-1", "audio-only-gemini", "gpt-4o", "text-embedding-004", "", "   ",
    ]
    for modelID in multimodalModels {
        try expect(GeminiFiles.isMultimodalGeminiModel(modelID), "Expected multimodal Gemini model: \(modelID)")
    }
    for modelID in nonMultimodalModels {
        try expect(!GeminiFiles.isMultimodalGeminiModel(modelID), "Expected non-multimodal model: \(modelID)")
    }

    try expect(
        GeminiFiles.supportsNativeVideo(endpoint: googleEndpoint, modelID: "gemini-2.5-pro", supportsVision: nil),
        "Nil supportsVision must default to supporting native video"
    )
    try expect(
        GeminiFiles.supportsNativeVideo(endpoint: googleEndpoint, modelID: "models/gemini-2.5-pro", supportsVision: true),
        "Google endpoint + Gemini model must support native video"
    )
    try expect(
        !GeminiFiles.supportsNativeVideo(endpoint: googleEndpoint, modelID: "gemini-2.5-pro", supportsVision: false),
        "supportsVision == false must reject native video"
    )
    try expect(
        !GeminiFiles.supportsNativeVideo(endpoint: openAIEndpoint, modelID: "gemini-2.5-pro", supportsVision: true),
        "Non-Gemini endpoint must reject native video"
    )
    for modelID in ["gemini-embedding-001", "imagen-4.0-generate-001", "veo-2.0-generate-001", "gpt-4o"] {
        try expect(
            !GeminiFiles.supportsNativeVideo(endpoint: googleEndpoint, modelID: modelID, supportsVision: true),
            "Non-multimodal model must reject native video: \(modelID)"
        )
    }

    // (b) URL builders
    let googleRoot = try GeminiFiles.apiRootComponents(from: googleBaseURL)
    try expect(
        googleRoot == GeminiFiles.APIRootComponents(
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
        let root = try GeminiFiles.apiRootComponents(from: variant)
        try expect(root == googleRoot, "OpenAI-compatible URL \(variant) must collapse to the bare v1beta root, got \(root)")
    }
    let bareRoot = try GeminiFiles.apiRootComponents(from: "https://generativelanguage.googleapis.com/")
    try expect(bareRoot.apiVersion == "v1beta" && bareRoot.pathPrefix == "", "Bare origin must default to v1beta")
    let v1Root = try GeminiFiles.apiRootComponents(from: "https://generativelanguage.googleapis.com/v1")
    try expect(v1Root.apiVersion == "v1" && v1Root.pathPrefix == "", "Explicit v1 must be preserved")
    let alphaRoot = try GeminiFiles.apiRootComponents(from: "https://generativelanguage.googleapis.com/v1alpha")
    try expect(alphaRoot.apiVersion == "v1alpha", "Explicit v1alpha must be preserved")
    let proxyRoot = try GeminiFiles.apiRootComponents(from: "https://proxy.example.invalid/gemini/")
    try expect(
        proxyRoot == GeminiFiles.APIRootComponents(
            origin: "https://proxy.example.invalid", pathPrefix: "/gemini", apiVersion: "v1beta"
        ),
        "Path prefixes must be preserved with a default v1beta, got \(proxyRoot)"
    )
    let proxyV1Root = try GeminiFiles.apiRootComponents(from: "https://proxy.example.invalid/v1/openai/chat/completions")
    try expect(
        proxyV1Root == GeminiFiles.APIRootComponents(
            origin: "https://proxy.example.invalid", pathPrefix: "", apiVersion: "v1"
        ),
        "chat/completions and openai suffixes must be stripped, got \(proxyV1Root)"
    )
    try expectTransportThrow("empty baseURL") { try GeminiFiles.apiRootComponents(from: "") }
    try expectTransportThrow("schemeless baseURL") { try GeminiFiles.apiRootComponents(from: "no-scheme.example.invalid/v1beta") }

    let googleUploadURL = try GeminiFiles.uploadURL(from: googleBaseURL)
    try expect(
        googleUploadURL.absoluteString == "https://generativelanguage.googleapis.com/upload/v1beta/files",
        "Unexpected upload URL: \(googleUploadURL)"
    )
    let openAIUploadURL = try GeminiFiles.uploadURL(from: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions/")
    try expect(openAIUploadURL == googleUploadURL, "OpenAI-compatible base URL must yield the same upload URL, got \(openAIUploadURL)")
    let proxyUploadURL = try GeminiFiles.uploadURL(from: "https://proxy.example.invalid/gemini")
    try expect(
        proxyUploadURL.absoluteString == "https://proxy.example.invalid/upload/gemini/v1beta/files",
        "Unexpected proxied upload URL: \(proxyUploadURL)"
    )
    let loopbackUploadURL = try GeminiFiles.uploadURL(from: geminiBaseURL)
    try expect(
        loopbackUploadURL.absoluteString == "\(baseURL)/upload/gemini-ok/v1beta/files",
        "Loopback upload URL must match the server route, got \(loopbackUploadURL)"
    )

    let expectedFileURL = "https://generativelanguage.googleapis.com/v1beta/files/abc-123"
    for fileName in ["files/abc-123", "abc-123", "/files/abc-123", "/v1beta/files/abc-123", "v1/files/abc-123", "v1alpha/files/abc-123", " files/abc-123 "] {
        let statusURL = try GeminiFiles.fileURL(from: googleBaseURL, fileName: fileName)
        try expect(statusURL.absoluteString == expectedFileURL, "fileURL(\(fileName)) mismatch: \(statusURL)")
    }
    let proxiedFileURL = try GeminiFiles.fileURL(from: "https://proxy.example.invalid/gemini", fileName: "xyz")
    try expect(
        proxiedFileURL.absoluteString == "https://proxy.example.invalid/gemini/v1beta/files/xyz",
        "fileURL must keep the path prefix and add files/, got \(proxiedFileURL)"
    )
    let loopbackFileURL = try GeminiFiles.fileURL(from: geminiBaseURL, fileName: "files/vid-ok-1")
    try expect(
        loopbackFileURL.absoluteString == "\(baseURL)/gemini-ok/v1beta/files/vid-ok-1",
        "Loopback file URL must match the server poll route, got \(loopbackFileURL)"
    )
    try expectTransportThrow("empty file name") { try GeminiFiles.fileURL(from: googleBaseURL, fileName: "") }
    try expectTransportThrow("blank file name") { try GeminiFiles.fileURL(from: googleBaseURL, fileName: "   ") }
    try expectTransportThrow("slash-only file name") { try GeminiFiles.fileURL(from: googleBaseURL, fileName: "/") }
    try expectTransportThrow("version-only file name") { try GeminiFiles.fileURL(from: googleBaseURL, fileName: "/v1beta/") }

    try expect(try GeminiFiles.apiBaseURL(from: googleBaseURL) == googleBaseURL, "apiBaseURL must keep the Google v1beta root")
    try expect(
        try GeminiFiles.apiBaseURL(from: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions/")
            == "https://generativelanguage.googleapis.com/v1beta",
        "apiBaseURL must collapse an OpenAI-compatible base URL to the bare v1beta root"
    )
    try expect(
        try GeminiFiles.apiBaseURL(from: "https://proxy.example.invalid/v1/openai/chat/completions") == "https://proxy.example.invalid/v1",
        "apiBaseURL must collapse stripped suffixes and keep the version"
    )
    try expect(try GeminiFiles.apiBaseURL(from: geminiBaseURL) == geminiBaseURL, "apiBaseURL loopback mismatch")

    // (c) Resumable upload: headers, bytes, polling, cleanup, cancellation
    let videoBytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("model-list-check-\(UUID().uuidString).mp4")
    try videoBytes.write(to: videoURL)
    defer { try? FileManager.default.removeItem(at: videoURL) }

    func upload(_ route: String, displayName: String, maxPollAttempts: Int = 120) async throws -> GeminiUploadedFile {
        try await GeminiFiles.uploadVideo(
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
        try await GeminiFiles.uploadVideo(
            at: URL(fileURLWithPath: "/nonexistent/model-list-check-\(UUID().uuidString).mp4"),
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
        try await GeminiFiles.uploadVideo(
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

    // Remote delete: an invalid name is a no-op and the uploaded file is deleted by name.
    await GeminiFiles.deleteFile(named: "", baseURL: geminiBaseURL, apiKey: geminiAPIKey, compat: geminiCompat)
    await GeminiFiles.deleteFile(named: uploaded.name, baseURL: geminiBaseURL, apiKey: geminiAPIKey, compat: geminiCompat)

    // (d) Poll state FAILED -> httpError 422 + automatic remote DELETE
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

    // (e) Cancellation while polling must throw CancellationError and delete the remote file.
    let cancelTask = Task {
        try await GeminiFiles.uploadVideo(
            at: videoURL,
            mimeType: "video/mp4",
            displayName: "cancel.mp4",
            baseURL: "\(baseURL)/gemini-cancel/v1beta",
            apiKey: geminiAPIKey,
            compat: geminiCompat,
            pollInterval: .milliseconds(50),
            maxPollAttempts: 1000
        )
    }
    try await Task.sleep(for: .milliseconds(500))
    cancelTask.cancel()
    do {
        _ = try await cancelTask.value
        throw CheckFailure("cancelled Gemini upload must throw CancellationError")
    } catch is CancellationError {
        // Expected: cancellation ends polling and removes the uploaded file.
    }

    print("PASS: GeminiFiles capability helpers, URL builders, resumable upload headers/bytes/polling, FAILED/timeout cleanup, and cancellation")
}

@main
enum ModelListChecks {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let baseURL = arguments.first, !baseURL.isEmpty else {
                throw CheckFailure("Missing loopback baseURL argument")
            }
            try testWireErrorAndErrorBody()
            try testModelsURL()
            try await runModelListChecks(baseURL: baseURL)
            try await testCheckEndpoint(baseURL: baseURL)
            try testFriendlyErrorRuntime()
            try await runGeminiChecks(baseURL: baseURL)
            print("OK: tivano code model list checks passed")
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


def read_required(rel: str) -> str:
    path = ROOT / rel
    if not path.is_file():
        fail(f"missing required source file: {rel}")
    return path.read_text(encoding="utf-8")


def mask_swift(source: str) -> str:
    """Blank out comments and string-literal bodies at equal length, so brace matching sees code only."""
    out = list(source)
    length = len(source)
    i = 0
    stack: list[tuple[str, int]] = []

    def blank(start: int, end: int) -> None:
        for position in range(start, min(end, length)):
            if out[position] != "\n":
                out[position] = " "

    while i < length:
        top = stack[-1][0] if stack else "code"
        if top in ("code", "interp"):
            if source.startswith("//", i):
                end = source.find("\n", i)
                end = length if end < 0 else end
                blank(i, end)
                i = end
                continue
            if source.startswith("/*", i):
                end = source.find("*/", i + 2)
                end = length if end < 0 else end + 2
                blank(i, end)
                i = end
                continue
            if source[i] == "#":
                hashes = i
                while hashes < length and source[hashes] == "#":
                    hashes += 1
                if source.startswith('"""', hashes):
                    stack.append(("multiline", hashes - i))
                    blank(i, hashes + 3)
                    i = hashes + 3
                    continue
                if hashes < length and source[hashes] == '"':
                    stack.append(("string", hashes - i))
                    blank(i, hashes + 1)
                    i = hashes + 1
                    continue
                if hashes < length and source[hashes] == "/":
                    close = "/" + "#" * (hashes - i)
                    end = source.find(close, hashes + 1)
                    end = length if end < 0 else end + len(close)
                    blank(i, end)
                    i = end
                    continue
            if source.startswith('"""', i):
                stack.append(("multiline", 0))
                blank(i, i + 3)
                i += 3
                continue
            if source[i] == '"':
                stack.append(("string", 0))
                blank(i, i + 1)
                i += 1
                continue
            if top == "interp":
                if source[i] == "(":
                    stack[-1] = ("interp", stack[-1][1] + 1)
                elif source[i] == ")":
                    if stack[-1][1] == 0:
                        stack.pop()
                        blank(i, i + 1)
                    else:
                        stack[-1] = ("interp", stack[-1][1] - 1)
            i += 1
            continue

        escape = "\\" + "#" * stack[-1][1]
        if source.startswith(escape + "(", i):
            stack.append(("interp", 0))
            blank(i, i + len(escape) + 1)
            i += len(escape) + 1
            continue
        if source.startswith(escape, i):
            blank(i, i + len(escape) + 1)
            i += len(escape) + 1
            continue
        close = ('"""' if top == "multiline" else '"') + "#" * stack[-1][1]
        if source.startswith(close, i):
            stack.pop()
            blank(i, i + len(close))
            i += len(close)
            continue
        i += 1
    return "".join(out)


def extract_declaration(source: str, masked: str, pattern: str, label: str) -> str:
    """The verbatim text of the single declaration starting at `pattern`, brace-matched on the masked copy."""
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected exactly one declaration matching {pattern!r}, found {len(matches)}")
    start = matches[0].start()
    opened = masked.find("{", matches[0].end())
    if opened < 0:
        fail(f"{label}: declaration has no body")
    depth = 0
    for index in range(opened, len(masked)):
        if masked[index] == "{":
            depth += 1
        elif masked[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    fail(f"{label}: unterminated declaration")


def build_extracted_support() -> str:
    plan_limits = read_required(PLAN_LIMITS_PATH)
    plan_limits_masked = mask_swift(plan_limits)
    credits = read_required(PROVIDER_CREDITS_PATH)

    plan_struct = extract_declaration(plan_limits, plan_limits_masked, r"^struct PlanLimits\b", "PlanLimits.swift struct PlanLimits")
    reset_error = extract_declaration(plan_limits, plan_limits_masked, r"^enum ResetCreditError\b", "PlanLimits.swift enum ResetCreditError")
    window_title = extract_declaration(plan_limits, plan_limits_masked, r"^[ \t]*nonisolated static func windowTitle\(", "PlanLimitsReader.windowTitle")
    plan_name = extract_declaration(plan_limits, plan_limits_masked, r"^[ \t]*nonisolated static func planName\(", "PlanLimitsReader.planName")
    credits_struct = extract_declaration(credits, mask_swift(credits), r"^struct ProviderCredits\b", "ProviderCredits.swift struct ProviderCredits")

    extracted = "\n\n".join((plan_struct, reset_error, window_title, plan_name, credits_struct))
    for forbidden in ("URLSession", "ProviderAccountStore", "CodexSession", "ClaudeSession", "CommandCodeAPI", "CreditsReader"):
        if forbidden in mask_swift(extracted):
            fail(f"extracted PlanLimits/ProviderCredits declarations must not reference {forbidden!r}")

    return (
        "import Foundation\n"
        "import Synchronization\n\n"
        f"{plan_struct}\n\n"
        f"{reset_error}\n\n"
        "@MainActor\n"
        "enum PlanLimitsReader {\n"
        f"{textwrap.indent(textwrap.dedent(window_title), '    ')}\n\n"
        f"{textwrap.indent(textwrap.dedent(plan_name), '    ')}\n"
        "}\n\n"
        f"{credits_struct}\n"
    )


def assert_eq(actual, expected, label: str) -> None:
    if actual != expected:
        raise AssertionError(f"{label}: expected {expected!r}, got {actual!r}")


def verify_server_observations(state: ServerState) -> None:
    video_bytes = gemini_video_bytes()

    # 1. Model list GETs: headers, paths, and no stray requests.
    models_reqs = state.requests.get(MODELS_LIMIT_CONTEXT_PATH, [])
    assert_eq(len(models_reqs), 1, "models-limit-context GET attempt count")
    assert_eq(models_reqs[0]["method"], "GET", "models-limit-context method")
    models_headers = models_reqs[0]["headers"]
    assert_eq(models_headers.get("authorization"), f"Bearer {MODELS_LIMIT_CONTEXT_API_KEY}", "models-limit-context trimmed bearer key")
    assert_eq(models_headers.get("accept"), "application/json", "models-limit-context accept header")
    assert_eq(models_headers.get("x-check-profile"), "models-limit-context", "models-limit-context compat extra header")
    assert_eq(models_headers.get("user-agent", "").startswith("Tivano/"), True, "models-limit-context User-Agent")

    max_output_reqs = state.requests.get(MODELS_MAX_OUTPUT_PATH, [])
    assert_eq(len(max_output_reqs), 1, "models-max-output GET attempt count")
    assert_eq(max_output_reqs[0]["method"], "GET", "models-max-output method")
    assert_eq(max_output_reqs[0]["headers"].get("authorization"), f"Bearer {MODELS_LIMIT_CONTEXT_API_KEY}", "models-max-output bearer key")
    assert_eq(max_output_reqs[0]["headers"].get("user-agent", "").startswith("Tivano/"), True, "models-max-output User-Agent")

    anthropic_models_reqs = state.requests.get(ANTHROPIC_MODELS_PATH, [])
    assert_eq(len(anthropic_models_reqs), 1, "anthropic-models GET attempt count")
    assert_eq(anthropic_models_reqs[0]["method"], "GET", "anthropic-models method")
    assert_eq(anthropic_models_reqs[0]["headers"].get("x-api-key"), "sk-ant-test-key", "anthropic-models x-api-key")
    assert_eq(anthropic_models_reqs[0]["headers"].get("anthropic-version"), "2023-06-01", "anthropic-models anthropic-version")
    assert_eq(anthropic_models_reqs[0]["headers"].get("authorization"), None, "anthropic-models must omit Authorization")
    assert_eq(anthropic_models_reqs[0]["headers"].get("user-agent", "").startswith("Tivano/"), True, "anthropic-models User-Agent")

    responses_models_reqs = state.requests.get(RESPONSES_MODELS_PATH, [])
    assert_eq(len(responses_models_reqs), 1, "responses-models GET attempt count")
    assert_eq(responses_models_reqs[0]["method"], "GET", "responses-models method")
    assert_eq(responses_models_reqs[0]["headers"].get("authorization"), "Bearer sk-meta-test", "responses-models bearer key")
    assert_eq(responses_models_reqs[0]["headers"].get("user-agent", "").startswith("Tivano/"), True, "responses-models User-Agent")

    reasoning_reqs = state.requests.get(MODELS_REASONING_PATH, [])
    assert_eq(len(reasoning_reqs), 1, "models-reasoning GET attempt count")
    assert_eq(reasoning_reqs[0]["headers"].get("authorization"), "Bearer sk-reasoning-key", "models-reasoning bearer key")

    full_path_checks = [
        (FULL_PATH_CHAT_MODELS_PATH, "authorization", "Bearer sk-full"),
        (FULL_PATH_RESPONSES_MODELS_PATH, "authorization", "Bearer sk-meta-full"),
        (FULL_PATH_ANTHROPIC_MODELS_PATH, "x-api-key", "sk-ant-full"),
    ]
    for path, header, expected in full_path_checks:
        reqs = state.requests.get(path, [])
        assert_eq(len(reqs), 1, f"{path} GET attempt count")
        assert_eq(reqs[0]["method"], "GET", f"{path} method")
        assert_eq(reqs[0]["headers"].get(header), expected, f"{path} {header}")
    anthropic_full = state.requests.get(FULL_PATH_ANTHROPIC_MODELS_PATH, [])[0]["headers"]
    assert_eq(anthropic_full.get("anthropic-version"), "2023-06-01", "full-path anthropic version header")
    assert_eq(anthropic_full.get("authorization"), None, "full-path anthropic must omit Authorization")

    bearer_reqs = state.requests.get(ANTHROPIC_BEARER_MODELS_PATH, [])
    assert_eq(len(bearer_reqs), 1, "anthropic-bearer GET attempt count")
    assert_eq(bearer_reqs[0]["headers"].get("authorization"), "Bearer sk-ant-bearer-key", "anthropic-bearer trimmed bearer key")
    assert_eq(bearer_reqs[0]["headers"].get("x-api-key"), None, "anthropic-bearer must omit x-api-key")
    assert_eq(bearer_reqs[0]["headers"].get("anthropic-version"), "2023-06-01", "anthropic-bearer anthropic-version")

    override_reqs = state.requests.get(ANTHROPIC_OVERRIDE_MODELS_PATH, [])
    assert_eq(len(override_reqs), 1, "anthropic-override GET attempt count")
    assert_eq(override_reqs[0]["headers"].get("authorization"), "Bearer custom-gateway-token", "extra Authorization header must win")
    assert_eq(override_reqs[0]["headers"].get("x-api-key"), None, "extra Authorization header must suppress x-api-key")

    extra_reqs = state.requests.get(MODELS_EXTRA_HEADERS_PATH, [])
    assert_eq(len(extra_reqs), 1, "models-extra-headers GET attempt count")
    assert_eq(extra_reqs[0]["headers"].get("user-agent"), "CustomUA/9", "extra User-Agent header must win")
    assert_eq(extra_reqs[0]["headers"].get("x-check-profile"), "override", "extra profile header")
    assert_eq(extra_reqs[0]["headers"].get("authorization"), "Bearer sk-extra", "models-extra-headers bearer key")

    empty_key_reqs = state.requests.get(MODELS_EMPTY_KEY_PATH, [])
    assert_eq(len(empty_key_reqs), 1, "empty-key GET attempt count")
    assert_eq(empty_key_reqs[0]["headers"].get("authorization"), None, "empty API key must omit Authorization")
    assert_eq(empty_key_reqs[0]["headers"].get("x-api-key"), None, "empty API key must omit x-api-key")
    assert_eq(empty_key_reqs[0]["headers"].get("accept"), "application/json", "empty-key accept header")

    unauthorized_reqs = state.requests.get(MODELS_UNAUTHORIZED_PATH, [])
    assert_eq(len(unauthorized_reqs), 1, "models-unauthorized GET attempt count")
    assert_eq(unauthorized_reqs[0]["headers"].get("authorization"), "Bearer sk-bad", "models-unauthorized bearer key")

    # 2. checkEndpoint loopback requests
    for path in CHECK_ROUTES:
        reqs = state.requests.get(path, [])
        assert_eq(len(reqs), 1, f"{path} GET attempt count")
        assert_eq(reqs[0]["method"], "GET", f"{path} method")
        assert_eq(reqs[0]["headers"].get("authorization"), "Bearer sk-check", f"{path} bearer key")
    assert_eq(state.requests.get(CHECK_EMPTY_KEY_PATH, []), [], "empty-key checkEndpoint must not reach the network")

    assert_eq(
        sorted(path for path in state.requests if path.endswith("/models")),
        sorted([*EXPECTED_MODELS_PATHS, *CHECK_ROUTES.keys()]),
        "only configured /models fixtures may be reached (no stray model discovery)",
    )

    # 3. Gemini Files API: start headers/body, uploaded bytes, polling, cleanup.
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

    # Failure cleanup: FAILED poll, FAILED in the upload response, and poll timeout must each DELETE the remote file.
    assert_eq(len(state.requests.get("/upload/gemini-fail/v1beta/files", [])), 1, "gemini-fail upload start attempt count")
    fail_bytes_reqs = state.requests.get("/gemini-upload-bytes/fail", [])
    assert_eq(len(fail_bytes_reqs), 1, "gemini-fail upload bytes attempt count")
    assert_eq(fail_bytes_reqs[0]["raw_body"], video_bytes, "gemini-fail uploaded bytes must equal the file content")
    assert_eq(
        [req["method"] for req in state.requests.get(GEMINI_FAIL_FILE_PATH, [])],
        ["GET", "DELETE"],
        "gemini-fail FAILED poll must trigger exactly one automatic remote DELETE",
    )
    assert_eq(len(state.requests.get("/upload/gemini-fail-immediate/v1beta/files", [])), 1, "gemini-fail-immediate upload start attempt count")
    assert_eq(
        [req["method"] for req in state.requests.get(GEMINI_FAIL_IMMEDIATE_FILE_PATH, [])],
        ["DELETE"],
        "gemini-fail-immediate must DELETE without polling when the upload response is already FAILED",
    )
    assert_eq(len(state.requests.get("/upload/gemini-timeout/v1beta/files", [])), 1, "gemini-timeout upload start attempt count")
    assert_eq(len(state.requests.get("/gemini-upload-bytes/timeout", [])), 1, "relative X-Goog-Upload-URL must resolve against the start URL")
    assert_eq(
        [req["method"] for req in state.requests.get(GEMINI_TIMEOUT_FILE_PATH, [])],
        ["GET", "GET", "GET", "DELETE"],
        "gemini-timeout must poll maxPollAttempts times then DELETE the remote file",
    )

    # Cancellation cleanup: polling is interrupted and the uploaded file is deleted remotely.
    assert_eq(len(state.requests.get("/upload/gemini-cancel/v1beta/files", [])), 1, "gemini-cancel upload start attempt count")
    assert_eq(len(state.requests.get("/gemini-upload-bytes/cancel", [])), 1, "gemini-cancel upload bytes attempt count")
    cancel_file_reqs = state.requests.get(GEMINI_CANCEL_FILE_PATH, [])
    cancel_methods = [req["method"] for req in cancel_file_reqs]
    assert_eq(len(cancel_methods) >= 2 and cancel_methods.count("GET") >= 1, True, "gemini-cancel must poll before cancelling")
    assert_eq(cancel_methods[-1], "DELETE", "gemini-cancel cancellation must DELETE the remote file")
    assert_eq(all(method == "GET" for method in cancel_methods[:-1]), True, "gemini-cancel only polls before the final DELETE")
    assert_eq(cancel_file_reqs[-1]["headers"].get("x-goog-api-key"), GEMINI_API_KEY, "gemini-cancel DELETE x-goog-api-key")

    for deleted_path in GEMINI_DELETABLE_FILE_PATHS:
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

    expected_paths = {
        *EXPECTED_MODELS_PATHS,
        *CHECK_ROUTES.keys(),
        "/upload/gemini-ok/v1beta/files",
        "/upload/gemini-fail/v1beta/files",
        "/upload/gemini-fail-immediate/v1beta/files",
        "/upload/gemini-timeout/v1beta/files",
        "/upload/gemini-cancel/v1beta/files",
        "/upload/gemini-no-url/v1beta/files",
        "/gemini-upload-bytes/ok",
        "/gemini-upload-bytes/fail",
        "/gemini-upload-bytes/fail-immediate",
        "/gemini-upload-bytes/timeout",
        "/gemini-upload-bytes/cancel",
        *GEMINI_DELETABLE_FILE_PATHS,
    }
    unexpected = sorted(set(state.requests) - expected_paths)
    assert_eq(unexpected, [], "no unexpected routes may be reached")

    print("PASS: loopback server verified model list headers/paths, checkEndpoint status routes, and Gemini Files upload bytes, polling, cancellation, and cleanup")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")

    joined_sources = []
    for rel in PRODUCTION_SOURCES:
        text = read_required(rel)
        joined_sources.append(text)
    joined = "\n".join(joined_sources)
    for marker in REQUIRED_MARKERS:
        if marker not in joined:
            fail(f"missing required source marker: {marker}")
    extracted_support = build_extracted_support()

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    state = ServerState()
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    server.daemon_threads = True
    port = server.server_address[1]
    state.port = port
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()

    try:
        arch = platform.machine().strip() or "arm64"
        with tempfile.TemporaryDirectory(prefix="tivano-code-model-list-checks-") as folder:
            out = Path(folder)
            home_dir = out / "home"
            tmp_dir = out / "tmp"
            module_cache = out / "ModuleCache"
            for path in (home_dir, tmp_dir, module_cache):
                path.mkdir(mode=0o700)
            support_path = out / "ExtractedSupport.swift"
            shims_path = out / "Shims.swift"
            harness_path = out / "Harness.swift"
            binary = out / "model-list-checks"
            support_path.write_text(extracted_support, encoding="utf-8")
            shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
            harness_path.write_text(SWIFT_HARNESS, encoding="utf-8")

            compile_cmd = [
                swiftc,
                "-swift-version", "6",
                "-parse-as-library",
                "-enable-upcoming-feature", "InferIsolatedConformances",
                "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                "-sdk", sdk,
                "-target", f"{arch}-apple-macosx15.0",
                "-j", "4",
                "-module-cache-path", str(module_cache),
                *[str(ROOT / rel) for rel in PRODUCTION_SOURCES],
                str(support_path),
                str(shims_path),
                str(harness_path),
                "-o", str(binary),
            ]
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=240,
            )
            if compiled.returncode != 0:
                detail = (compiled.stderr or compiled.stdout).strip()
                fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

            env = os.environ.copy()
            for proxy_var in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "all_proxy"):
                env.pop(proxy_var, None)
            env["NO_PROXY"] = "127.0.0.1,localhost"
            env["HOME"] = str(home_dir)
            env["TMPDIR"] = str(tmp_dir)
            run = subprocess.run(
                [str(binary), f"http://127.0.0.1:{port}"],
                cwd=out,
                env=env,
                capture_output=True,
                text=True,
                timeout=120,
            )
            if run.stdout:
                print(run.stdout, end="")
            if run.stderr:
                print(run.stderr, end="", file=sys.stderr)
            if run.returncode != 0:
                fail(f"compiled model-list checks exited with status {run.returncode}")

        verify_server_observations(state)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
