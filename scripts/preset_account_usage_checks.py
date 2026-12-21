#!/usr/bin/env python3
"""Offline fake-peer and static checks for preset-backed account keys and shared usage reads.

Covers:
1. ProviderSettings.presetAPIKey(_:) preference order (enabled preset endpoint -> disabled
   preset endpoint -> BYOKCatalog default/template endpoint with env-var fallback via stub).
2. PlanLimitsReader.limitsPreset / exposesLimits and CreditsReader.creditsPreset / exposesCredits
   endpoint presetKind resolution without model-name prefix matching.
3. ZaiAPI and DeepSeekAPI SharedFetch in-flight coalescing and invalidation against a loopback
   ThreadingHTTPServer on 127.0.0.1:0 (compiled from verbatim extracts with URL constants
   substituted to the loopback origin, since neither type exposes a runtime base-URL seam).
4. Static guards on TivanoCodeSession.swift, ProviderRegistry.swift, and AutoContinue.swift
   plus runtime checks on TivanoCodeSession.resolveAPIKey(for:).
5. Standalone extracted ProviderRegistry.enabledConsumers(of:) across Z.ai/ZCode and DeepSeek/dsh.

Never touches real network, Keychain, or user HOME.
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
import urllib.parse

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

DIRECT_PRODUCTION_SOURCES = (
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/ProviderSettings.swift",
    "Tivano/Core/Models/ZaiRegion.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Services/Providers/OpenAICompatibleAPI.swift",
    "Tivano/Services/Providers/ProviderCredits.swift",
    "Tivano/Services/Providers/ProviderSettings+PresetKey.swift",
)

PLAN_LIMITS_PATH = ROOT / "Tivano/Services/Providers/PlanLimits.swift"
ZAI_API_PATH = ROOT / "Tivano/Services/Providers/ZaiAPI.swift"
DEEPSEEK_API_PATH = ROOT / "Tivano/Services/Providers/DeepSeekAPI.swift"
PROVIDER_REGISTRY_PATH = ROOT / "Tivano/Services/Providers/ProviderRegistry.swift"
TIVANO_CODE_SESSION_PATH = ROOT / "Tivano/Services/Providers/TivanoCode/TivanoCodeSession.swift"
AUTO_CONTINUE_PATH = ROOT / "Tivano/App/Runtime/AutoContinue.swift"

ZAI_QUOTA_ROUTE = "/api/monitor/usage/quota/limit"
ZAI_RESETS_ROUTE = "/api/biz/customer-package-reset/list?targetType=PERSONAL"
DEEPSEEK_BALANCE_ROUTE = "/user/balance"
KNOWN_API_ROUTES = frozenset({ZAI_QUOTA_ROUTE, ZAI_RESETS_ROUTE, DEEPSEEK_BALANCE_ROUTE})


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(path: Path) -> str:
    if not path.is_file():
        fail(f"missing required source file: {path.relative_to(ROOT)}")
    return path.read_text(encoding="utf-8")


def mask_swift_comments_and_strings(source: str, *, mask_strings: bool = True) -> str:
    """Replace Swift comments (and optionally strings/regexes) with spaces, keeping indices."""
    out = list(source)
    length = len(source)
    i = 0
    stack: list[tuple[str, int]] = []

    def blank(start: int, end: int) -> None:
        for pos in range(start, end):
            if out[pos] != "\n":
                out[pos] = " "

    while i < length:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < length else ""
        top = stack[-1][0] if stack else "code"

        if top in ("code", "interp"):
            if ch == "/" and nxt == "/":
                start = i
                i += 2
                while i < length and source[i] != "\n":
                    i += 1
                blank(start, i)
                continue
            if ch == "/" and nxt == "*":
                start = i
                depth = 1
                i += 2
                while i < length and depth > 0:
                    if source[i] == "/" and i + 1 < length and source[i + 1] == "*":
                        depth += 1
                        i += 2
                    elif source[i] == "*" and i + 1 < length and source[i + 1] == "/":
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                blank(start, i)
                continue
            if ch == "#":
                j = i
                while j < length and source[j] == "#":
                    j += 1
                hashes = j - i
                if source[j : j + 3] == '"""':
                    if mask_strings:
                        blank(i, j + 3)
                    stack.append(("multiline", hashes))
                    i = j + 3
                    continue
                if j < length and source[j] == '"':
                    if mask_strings:
                        blank(i, j + 1)
                    stack.append(("string", hashes))
                    i = j + 1
                    continue
                if j < length and source[j] == "/":
                    close_token = "/" + ("#" * hashes)
                    end = source.find(close_token, j + 1)
                    if end >= 0:
                        if mask_strings:
                            blank(i, end + len(close_token))
                        i = end + len(close_token)
                        continue
            if source[i : i + 3] == '"""':
                if mask_strings:
                    blank(i, i + 3)
                stack.append(("multiline", 0))
                i += 3
                continue
            if ch == '"':
                if mask_strings:
                    blank(i, i + 1)
                stack.append(("string", 0))
                i += 1
                continue
            if top == "interp":
                if ch == "(":
                    stack[-1] = ("interp", stack[-1][1] + 1)
                elif ch == ")":
                    if stack[-1][1] == 0:
                        stack.pop()
                        if mask_strings:
                            blank(i, i + 1)
                    else:
                        stack[-1] = ("interp", stack[-1][1] - 1)
            i += 1
            continue

        hashes = stack[-1][1]
        escape_prefix = "\\" + ("#" * hashes)

        if top == "string":
            if source[i : i + len(escape_prefix) + 1] == escape_prefix + "(":
                if mask_strings:
                    blank(i, i + len(escape_prefix) + 1)
                stack.append(("interp", 0))
                i += len(escape_prefix) + 1
                continue
            if source[i : i + len(escape_prefix)] == escape_prefix:
                end = min(i + len(escape_prefix) + 1, length)
                if mask_strings:
                    blank(i, end)
                i = end
                continue
            close_token = '"' + ("#" * hashes)
            if source[i : i + len(close_token)] == close_token:
                if mask_strings:
                    blank(i, i + len(close_token))
                stack.pop()
                i += len(close_token)
                continue
            if mask_strings:
                blank(i, i + 1)
            i += 1
            continue

        if source[i : i + len(escape_prefix) + 1] == escape_prefix + "(":
            if mask_strings:
                blank(i, i + len(escape_prefix) + 1)
            stack.append(("interp", 0))
            i += len(escape_prefix) + 1
            continue
        if source[i : i + len(escape_prefix)] == escape_prefix:
            end = min(i + len(escape_prefix) + 1, length)
            if mask_strings:
                blank(i, end)
            i = end
            continue
        close_token = '"""' + ("#" * hashes)
        if source[i : i + len(close_token)] == close_token:
            if mask_strings:
                blank(i, i + len(close_token))
            stack.pop()
            i += len(close_token)
            continue
        if mask_strings:
            blank(i, i + 1)
        i += 1

    return "".join(out)


def find_matching_brace(masked: str, open_idx: int, label: str) -> int:
    if open_idx < 0 or open_idx >= len(masked) or masked[open_idx] != "{":
        fail(f"{label}: expected '{{' at index {open_idx}")
    depth = 0
    for pos in range(open_idx, len(masked)):
        ch = masked[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return pos
    fail(f"{label}: unbalanced braces")
    return -1


def extract_declaration(source: str, masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    start = matches[0].start()
    open_idx = masked.find("{", matches[0].end())
    if open_idx < 0:
        fail(f"{label}: missing opening brace after {pattern!r}")
    close_idx = find_matching_brace(masked, open_idx, label)
    return source[start : close_idx + 1]


def require_single_declaration(masked: str, pattern: str, label: str) -> None:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")


def replace_exact_count(source: str, needle: str, replacement: str, expected: int, label: str) -> str:
    actual = source.count(needle)
    if actual != expected:
        fail(f"{label}: expected {expected} occurrence(s) of {needle!r}, found {actual}")
    return source.replace(needle, replacement)


class GateSlot:
    def __init__(self, gate_id: str) -> None:
        self.gate_id = gate_id
        self.entered = threading.Event()
        self.release = threading.Event()


class UsagePeerServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self) -> None:
        super().__init__(("127.0.0.1", 0), UsagePeerHandler)
        self.lock = threading.Lock()
        self.hits: dict[str, int] = {}
        self.auth: dict[str, list[str]] = {}
        self.unexpected_paths: list[str] = []
        self.pending_gates: dict[str, list[GateSlot]] = {}
        self.gates_by_id: dict[str, GateSlot] = {}
        self.total_api_hits = 0


class UsagePeerHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        return

    def _send_json(self, status: int, payload: object) -> None:
        body = json.dumps(payload).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
        except BrokenPipeError:
            pass

    def do_GET(self) -> None:  # noqa: N802
        server: UsagePeerServer = self.server  # type: ignore[assignment]
        parsed = urllib.parse.urlsplit(self.path)
        params = urllib.parse.parse_qs(parsed.query)

        if parsed.path.startswith("/__control/"):
            if parsed.path == "/__control/reset":
                with server.lock:
                    server.hits.clear()
                    server.auth.clear()
                    server.unexpected_paths.clear()
                    server.pending_gates.clear()
                    server.gates_by_id.clear()
                self._send_json(200, {"ok": True})
                return

            if parsed.path == "/__control/arm":
                route = (params.get("route") or [""])[0]
                gate_id = (params.get("id") or [""])[0]
                if not route or not gate_id:
                    self._send_json(400, {"error": "missing route or id"})
                    return
                with server.lock:
                    slot = GateSlot(gate_id)
                    server.pending_gates.setdefault(route, []).append(slot)
                    server.gates_by_id[gate_id] = slot
                self._send_json(200, {"ok": True})
                return

            if parsed.path == "/__control/wait_entered":
                gate_id = (params.get("id") or [""])[0]
                with server.lock:
                    slot = server.gates_by_id.get(gate_id)
                if slot is None:
                    self._send_json(400, {"error": "unknown gate"})
                    return
                if not slot.entered.wait(timeout=15.0):
                    self._send_json(504, {"error": "timed out waiting for gate entry"})
                    return
                self._send_json(200, {"ok": True})
                return

            if parsed.path == "/__control/release":
                gate_id = (params.get("id") or [""])[0]
                with server.lock:
                    slot = server.gates_by_id.get(gate_id)
                if slot is None:
                    self._send_json(400, {"error": "unknown gate"})
                    return
                slot.release.set()
                self._send_json(200, {"ok": True})
                return

            if parsed.path == "/__control/stats":
                with server.lock:
                    snapshot = {
                        "hits": dict(server.hits),
                        "auth": {k: list(v) for k, v in server.auth.items()},
                        "unexpected": list(server.unexpected_paths),
                    }
                self._send_json(200, snapshot)
                return

            self._send_json(404, {"error": "unknown control endpoint"})
            return

        route_key = self.path
        if route_key not in KNOWN_API_ROUTES:
            with server.lock:
                server.unexpected_paths.append(route_key)
            self._send_json(404, {"error": f"unexpected route {route_key}"})
            return

        auth_header = self.headers.get("Authorization", "")
        with server.lock:
            server.total_api_hits += 1
            hit_num = server.hits.get(route_key, 0) + 1
            server.hits[route_key] = hit_num
            server.auth.setdefault(route_key, []).append(auth_header)
            queue = server.pending_gates.get(route_key)
            slot = queue.pop(0) if queue else None
            if slot is not None:
                slot.entered.set()

        if slot is not None and not slot.release.wait(timeout=15.0):
            self._send_json(504, {"error": "timed out waiting for gate release"})
            return

        if not auth_header.startswith("Bearer ") or not auth_header[7:].strip():
            self._send_json(401, {"error": "missing bearer token"})
            return

        if route_key == ZAI_QUOTA_ROUTE:
            percent = 20 + hit_num
            self._send_json(
                200,
                {
                    "code": 200,
                    "success": True,
                    "data": {
                        "level": "pro",
                        "limits": [
                            {
                                "type": "TOKENS_LIMIT",
                                "unit": 3,
                                "number": 5,
                                "usage": 100,
                                "currentValue": percent,
                                "percentage": percent,
                                "nextResetTime": 1893456000000,
                            }
                        ],
                    },
                },
            )
            return

        if route_key == ZAI_RESETS_ROUTE:
            self._send_json(
                200,
                {
                    "code": 200,
                    "data": {
                        "fiveHourResets": [{"available": True, "recordId": 100 + hit_num}],
                        "weekResets": [],
                    },
                },
            )
            return

        total_str = f"{10 + hit_num}.50"
        granted_str = f"{hit_num}.50"
        self._send_json(
            200,
            {
                "is_available": True,
                "balance_infos": [
                    {
                        "currency": "USD",
                        "total_balance": total_str,
                        "granted_balance": granted_str,
                        "topped_up_balance": "10.00",
                    }
                ],
            },
        )


GENERATED_HARNESS_SWIFT = r'''import Foundation

enum LoopbackConfig {
    nonisolated static let origin: String = {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_LOOPBACK_ORIGIN"],
              raw.hasPrefix("http://127.0.0.1:") else {
            fatalError("TIVANO_LOOPBACK_ORIGIN must point to http://127.0.0.1:<port>")
        }
        return raw
    }()

    nonisolated static let defaultsSuitePath: String = {
        guard let raw = ProcessInfo.processInfo.environment["TIVANO_CHECK_DEFAULTS_SUITE"],
              raw.hasPrefix("/") else {
            fatalError("TIVANO_CHECK_DEFAULTS_SUITE must be an absolute temp path")
        }
        return raw
    }()

    nonisolated static func zaiOrigin(for region: ZaiRegion) -> String {
        _ = region
        return origin
    }
}

struct FileEdit: Codable, Hashable, Sendable {
    var path: String
    var diff: String?
    var additions = 0
    var deletions = 0
}

enum CaptureRun {
    nonisolated static let isEnabled = false
    nonisolated static let isIsolated = true
    nonisolated static var defaults: UserDefaults? {
        UserDefaults(suiteName: LoopbackConfig.defaultsSuitePath)
    }
}

enum CommandCodeAPI {
    nonisolated static let billingURL = URL(string: "http://127.0.0.1:0/billing")!
    static func credits(apiKey: String) async -> ProviderCredits? { nil }
}

enum BYOKCatalog {
    nonisolated static func defaultEndpoints() -> [BYOKEndpoint] {
        [
            BYOKEndpoint(
                id: "deepseek",
                name: "DeepSeek",
                presetKind: .deepseek,
                baseURL: "http://127.0.0.1:0/deepseek",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "DeepSeek API Key"),
                isEnabled: true
            ),
            BYOKEndpoint(
                id: "meta",
                name: "Meta",
                presetKind: .meta,
                baseURL: "http://127.0.0.1:0/meta",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "Meta API Key"),
                isEnabled: true
            ),
            BYOKEndpoint(
                id: "zai",
                name: "Z.ai",
                presetKind: .zai,
                baseURL: "http://127.0.0.1:0/zai",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "Z.ai API Key"),
                isEnabled: true
            ),
        ]
    }

    nonisolated static func endpointTemplates() -> [BYOKEndpoint] {
        [
            BYOKEndpoint(
                id: "anthropic",
                name: "Anthropic",
                presetKind: .anthropic,
                baseURL: "http://127.0.0.1:0/anthropic",
                wireProtocol: .anthropicMessages,
                auth: .keychain(account: "Anthropic API Key"),
                isEnabled: false
            ),
            BYOKEndpoint(
                id: "openai",
                name: "OpenAI",
                presetKind: .openai,
                baseURL: "http://127.0.0.1:0/openai",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "OpenAI API Key"),
                isEnabled: false
            ),
            BYOKEndpoint(
                id: "openrouter",
                name: "OpenRouter",
                presetKind: .openrouter,
                baseURL: "http://127.0.0.1:0/openrouter",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "OpenRouter API Key"),
                isEnabled: false
            ),
            BYOKEndpoint(
                id: "gemini",
                name: "Gemini",
                presetKind: .gemini,
                baseURL: "http://127.0.0.1:0/gemini",
                wireProtocol: .openAIChat,
                auth: .keychain(account: "Gemini API Key"),
                isEnabled: false
            ),
            BYOKEndpoint(
                id: "ollama",
                name: "Ollama",
                presetKind: .ollama,
                baseURL: "http://127.0.0.1:0/ollama",
                wireProtocol: .openAIChat,
                auth: .none,
                isEnabled: false
            ),
        ]
    }
}
'''

CHECKS_MAIN_SWIFT = r'''import Darwin
import Foundation
import Synchronization

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

@MainActor
final class CheckTracker {
    private(set) var groups = 0
    private(set) var assertions = 0

    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        assertions += 1
        if !condition {
            throw CheckFailure(message())
        }
    }

    func finishGroup() {
        groups += 1
    }
}

@MainActor
final class StubProviderSettings: ProviderSettings {
    var enabledProviders: Set<ProviderKind> = []
    var byokEndpoints: [BYOKEndpoint] = []
    var keysByEndpointID: [String: String] = [:]
    var keysByAccount: [String: String] = [:]
    var envVars: [String: String] = [:]
    var resolvedEndpoints: [BYOKEndpoint] = []

    func isEnabled(_ provider: ProviderKind) -> Bool {
        enabledProviders.contains(provider)
    }

    func binaryPath(for provider: ProviderKind) -> String { "" }
    func lastModel(for provider: ProviderKind) -> String? { nil }
    func apiKey(for provider: ProviderKind) -> String { "" }
    func adoptModelFamilies(_ families: [ModelOption], for provider: ProviderKind) {}

    func byokAPIKey(for endpoint: BYOKEndpoint) -> String {
        resolvedEndpoints.append(endpoint)
        switch endpoint.auth {
        case .none:
            return ""
        case .env(let variable):
            return envVars[variable] ?? ""
        case .keychain(let account):
            if let explicit = keysByEndpointID[endpoint.id], !explicit.trimmed.isEmpty {
                return explicit
            }
            if let stored = keysByAccount[account], !stored.trimmed.isEmpty {
                return stored
            }
            switch endpoint.presetKind {
            case .deepseek: return envVars["DEEPSEEK_API_KEY"] ?? ""
            case .zai: return envVars["ZAI_API_KEY"] ?? ""
            case .anthropic: return envVars["ANTHROPIC_API_KEY"] ?? ""
            case .openai: return envVars["OPENAI_API_KEY"] ?? ""
            case .openrouter: return envVars["OPENROUTER_API_KEY"] ?? ""
            case .gemini: return envVars["GEMINI_API_KEY"] ?? ""
            default: return ""
            }
        }
    }
}

struct LoopbackControl: Sendable {
    let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private func get(_ path: String, query: [(String, String)] = []) async throws -> JSONValue {
        var components = URLComponents(string: LoopbackConfig.origin + path)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        guard let url = components.url else {
            throw CheckFailure("invalid control URL for \(path)")
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = JSONValue.parse(data) else {
            throw CheckFailure("control request failed for \(url.absoluteString)")
        }
        return json
    }

    func reset() async throws {
        _ = try await get("/__control/reset")
    }

    func armGate(route: String, id: String) async throws {
        _ = try await get("/__control/arm", query: [("route", route), ("id", id)])
    }

    func waitEntered(id: String) async throws {
        _ = try await get("/__control/wait_entered", query: [("id", id)])
    }

    func releaseGate(id: String) async throws {
        _ = try await get("/__control/release", query: [("id", id)])
    }

    func stats() async throws -> JSONValue {
        try await get("/__control/stats")
    }

    func hits(for route: String) async throws -> Int {
        let root = try await stats()
        return root["hits"]?[route]?.int ?? 0
    }

    func authHeaders(for route: String) async throws -> [String] {
        let root = try await stats()
        return (root["auth"]?[route]?.array ?? []).compactMap(\.string)
    }

    func unexpectedPaths() async throws -> [String] {
        let root = try await stats()
        return (root["unexpected"]?.array ?? []).compactMap(\.string)
    }
}

@MainActor
func testPresetAPIKeyPreference(_ t: CheckTracker) throws {
    let settings = StubProviderSettings()
    settings.envVars["ZAI_API_KEY"] = "  env-zai-fallback  "
    settings.envVars["DEEPSEEK_API_KEY"] = "  env-deepseek-fallback\n"
    settings.envVars["ANTHROPIC_API_KEY"] = "  env-anthropic-template  "

    let disabledZai = BYOKEndpoint(
        id: "zai-disabled",
        name: "Disabled Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/zai-disabled",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Disabled Z.ai Key"),
        isEnabled: false
    )
    let enabledZai = BYOKEndpoint(
        id: "corp-zai",
        name: "Corp Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/corp-zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Corp Z.ai Key"),
        isEnabled: true
    )
    settings.keysByEndpointID["zai-disabled"] = "  disabled-zai-key  "
    settings.keysByEndpointID["corp-zai"] = "  enabled-zai-key  "

    // 1a. Enabled endpoint of the preset wins even when a disabled endpoint precedes it.
    settings.byokEndpoints = [disabledZai, enabledZai]
    try t.require(
        settings.presetAPIKey(.zai) == "enabled-zai-key",
        "presetAPIKey(.zai) must prefer enabled endpoint over earlier disabled endpoint"
    )
    try t.require(
        settings.resolvedEndpoints.last?.id == "corp-zai",
        "presetAPIKey(.zai) must resolve against corp-zai"
    )

    // 1b. When no enabled endpoint matches, falls back to the disabled configured endpoint before defaultEndpoints().
    settings.byokEndpoints = [disabledZai]
    try t.require(
        settings.presetAPIKey(.zai) == "disabled-zai-key",
        "presetAPIKey(.zai) must fall back to disabled configured endpoint of the preset"
    )
    try t.require(
        settings.resolvedEndpoints.last?.id == "zai-disabled",
        "presetAPIKey(.zai) must pass disabled endpoint to byokAPIKey"
    )

    // 1c. When no configured endpoint matches, falls back to BYOKCatalog.defaultEndpoints() (env var fallback via stub byokAPIKey).
    let unrelated = BYOKEndpoint(
        id: "openrouter",
        name: "OpenRouter",
        presetKind: .openrouter,
        baseURL: "http://127.0.0.1:0/openrouter",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "OpenRouter API Key"),
        isEnabled: true
    )
    settings.byokEndpoints = [unrelated]
    try t.require(
        settings.presetAPIKey(.deepseek) == "env-deepseek-fallback",
        "presetAPIKey(.deepseek) must fall back to default endpoint and env var via byokAPIKey"
    )
    try t.require(
        settings.resolvedEndpoints.last?.id == "deepseek" && settings.resolvedEndpoints.last?.presetKind == .deepseek,
        "presetAPIKey(.deepseek) must resolve default deepseek endpoint"
    )
    try t.require(
        settings.presetAPIKey(.zai) == "env-zai-fallback",
        "presetAPIKey(.zai) must fall back to default endpoint and env var via byokAPIKey"
    )

    // 1d. Template-only preset falls back to BYOKCatalog.endpointTemplates() when absent from byokEndpoints.
    try t.require(
        settings.presetAPIKey(.anthropic) == "env-anthropic-template",
        "presetAPIKey(.anthropic) must fall back to endpointTemplates()"
    )

    // 1e. Legacy endpoint with id == preset.rawValue and presetKind == nil gets presetKind stamped before byokAPIKey.
    let legacyDeepSeek = BYOKEndpoint(
        id: "deepseek",
        name: "DeepSeek Legacy",
        presetKind: nil,
        baseURL: "http://127.0.0.1:0/deepseek-legacy",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Unset Legacy Account"),
        isEnabled: true
    )
    settings.byokEndpoints = [legacyDeepSeek]
    try t.require(
        settings.presetAPIKey(.deepseek) == "env-deepseek-fallback",
        "presetAPIKey(.deepseek) must stamp presetKind on id-matched endpoint so env fallback works"
    )
    try t.require(
        settings.resolvedEndpoints.last?.presetKind == .deepseek,
        "presetAPIKey must set endpoint.presetKind when nil"
    )

    t.finishGroup()
}

@MainActor
func testLimitsAndCreditsPresetResolution(_ t: CheckTracker) throws {
    let corpZai = BYOKEndpoint(
        id: "corp-zai",
        name: "Corp Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/corp-zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Corp Z.ai"),
        isEnabled: true
    )
    let corpDeepSeek = BYOKEndpoint(
        id: "corp-ds",
        name: "Corp DeepSeek",
        presetKind: .deepseek,
        baseURL: "http://127.0.0.1:0/corp-ds",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Corp DeepSeek"),
        isEnabled: true
    )
    let openRouter = BYOKEndpoint(
        id: "openrouter",
        name: "OpenRouter",
        presetKind: .openrouter,
        baseURL: "http://127.0.0.1:0/openrouter",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "OpenRouter"),
        isEnabled: true
    )
    let customProxy = BYOKEndpoint(
        id: "proxy",
        name: "Custom Proxy",
        presetKind: nil,
        baseURL: "http://127.0.0.1:0/proxy",
        wireProtocol: .openAIChat,
        auth: .none,
        isEnabled: true
    )
    let disabledZai = BYOKEndpoint(
        id: "zai",
        name: "Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Z.ai API Key"),
        isEnabled: false
    )
    let disabledDeepSeek = BYOKEndpoint(
        id: "deepseek",
        name: "DeepSeek",
        presetKind: .deepseek,
        baseURL: "http://127.0.0.1:0/deepseek",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "DeepSeek API Key"),
        isEnabled: false
    )

    // Direct CLI consumers map to their account preset regardless of BYOK endpoint state.
    try t.require(
        PlanLimitsReader.limitsPreset(for: .zcode, model: nil, endpoints: [disabledZai]) == .zai,
        ".zcode must resolve limitsPreset to .zai even when BYOK zai endpoint is disabled"
    )
    try t.require(
        PlanLimitsReader.exposesLimits(.zcode, model: nil, endpoints: [disabledZai]),
        ".zcode must expose plan limits"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .zcode, model: nil, endpoints: [corpZai, corpDeepSeek]) == nil,
        ".zcode must not resolve creditsPreset"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .dsh, model: nil, endpoints: [disabledDeepSeek]) == .deepseek,
        ".dsh must resolve creditsPreset to .deepseek even when BYOK deepseek endpoint is disabled"
    )
    try t.require(
        CreditsReader.exposesCredits(.dsh, model: nil, endpoints: [disabledDeepSeek]),
        ".dsh must expose credits"
    )
    try t.require(
        PlanLimitsReader.limitsPreset(for: .dsh, model: nil, endpoints: [corpZai, corpDeepSeek]) == nil,
        ".dsh must not resolve limitsPreset"
    )

    // .tivanoCode resolves the model's endpoint presetKind from endpoints (including custom IDs).
    let mixedEndpoints = [corpZai, corpDeepSeek, openRouter, customProxy]
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "corp-zai/glm-5.4", endpoints: mixedEndpoints) == .zai,
        "custom endpoint corp-zai with presetKind .zai must resolve limitsPreset to .zai"
    )
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "corp-zai/custom-internal-model", endpoints: mixedEndpoints) == .zai,
        "corp-zai must resolve by endpoint presetKind regardless of model name"
    )
    try t.require(
        PlanLimitsReader.exposesLimits(.tivanoCode, model: "corp-zai/glm-5.4", endpoints: mixedEndpoints),
        "corp-zai must expose limits on .tivanoCode"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "corp-ds/deepseek-v4-pro", endpoints: mixedEndpoints) == .deepseek,
        "custom endpoint corp-ds with presetKind .deepseek must resolve creditsPreset to .deepseek"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "corp-ds/custom-coder", endpoints: mixedEndpoints) == .deepseek,
        "corp-ds must resolve by endpoint presetKind regardless of model name"
    )
    try t.require(
        CreditsReader.exposesCredits(.tivanoCode, model: "corp-ds/deepseek-v4-pro", endpoints: mixedEndpoints),
        "corp-ds must expose credits on .tivanoCode"
    )

    // OpenRouter or custom proxy serving glm-* or deepseek-* model names must return nil (no model-name prefix matching).
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "openrouter/glm-5.4", endpoints: mixedEndpoints) == nil,
        "openrouter/glm-5.4 must not match .zai limitsPreset"
    )
    try t.require(
        !PlanLimitsReader.exposesLimits(.tivanoCode, model: "openrouter/glm-5.4", endpoints: mixedEndpoints),
        "openrouter/glm-5.4 must not expose limits"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "openrouter/deepseek-v4-pro", endpoints: mixedEndpoints) == nil,
        "openrouter/deepseek-v4-pro must not match .deepseek creditsPreset"
    )
    try t.require(
        !CreditsReader.exposesCredits(.tivanoCode, model: "openrouter/deepseek-v4-pro", endpoints: mixedEndpoints),
        "openrouter/deepseek-v4-pro must not expose credits"
    )
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "proxy/glm-5.4", endpoints: mixedEndpoints) == nil,
        "custom endpoint with nil presetKind serving glm-5.4 must return nil"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "proxy/deepseek-v4-pro", endpoints: mixedEndpoints) == nil,
        "custom endpoint with nil presetKind serving deepseek-v4-pro must return nil"
    )
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "glm-5.4", endpoints: mixedEndpoints) == nil,
        "bare glm-5.4 model string without endpoint prefix must not match via prefix"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "deepseek-v4-pro", endpoints: mixedEndpoints) == nil,
        "bare deepseek-v4-pro model string without endpoint prefix must not match via prefix"
    )

    // Disabled .zai / .deepseek endpoints must return nil for both explicit and nil models.
    let disabledPool = [disabledZai, disabledDeepSeek, openRouter]
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: "zai/glm-5.4", endpoints: disabledPool) == nil,
        "disabled .zai endpoint must return nil for zai/glm-5.4"
    )
    try t.require(
        PlanLimitsReader.limitsPreset(for: .tivanoCode, model: nil, endpoints: disabledPool) == nil,
        "disabled .zai endpoint must return nil when model is nil"
    )
    try t.require(
        !PlanLimitsReader.exposesLimits(.tivanoCode, model: "zai/glm-5.4", endpoints: disabledPool),
        "disabled .zai endpoint must not expose limits"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: "deepseek/deepseek-v4-pro", endpoints: disabledPool) == nil,
        "disabled .deepseek endpoint must return nil for deepseek/deepseek-v4-pro"
    )
    try t.require(
        CreditsReader.creditsPreset(for: .tivanoCode, model: nil, endpoints: disabledPool) == nil,
        "disabled .deepseek endpoint must return nil when model is nil"
    )
    try t.require(
        !CreditsReader.exposesCredits(.tivanoCode, model: "deepseek/deepseek-v4-pro", endpoints: disabledPool),
        "disabled .deepseek endpoint must not expose credits"
    )

    t.finishGroup()
}

@MainActor
func testZaiSharedFetchLoopback(_ t: CheckTracker, control: LoopbackControl) async throws {
    let quotaRoute = "/api/monitor/usage/quota/limit"
    let resetsRoute = "/api/biz/customer-package-reset/list?targetType=PERSONAL"
    try await control.reset()

    // Concurrent reads with the same key hit the loopback server once and both callers get the result.
    try await control.armGate(route: quotaRoute, id: "zai-coalesce")
    let first = Task {
        await PlanLimitsReader.read(preset: .zai, apiKey: "  zai-shared-key  ")
    }
    try await control.waitEntered(id: "zai-coalesce")

    let secondEntered = Mutex(false)
    let second = Task {
        secondEntered.withLock { $0 = true }
        return await PlanLimitsReader.read(preset: .zai, apiKey: "zai-shared-key")
    }
    while !secondEntered.withLock({ $0 }) {
        await Task.yield()
    }
    try await Task.sleep(for: .milliseconds(80))

    let midFlightHits = try await control.hits(for: quotaRoute)
    try t.require(
        midFlightHits == 1,
        "concurrent ZaiAPI reads with same key must coalesce into 1 quota HTTP request while in flight (got \(midFlightHits))"
    )
    let awaited14 = await ZaiAPI.testSharedPlanLimitsInFlightCount()
    try t.require(
        awaited14 == 1,
        "expected 1 ZaiAPI SharedFetch entry while coalesced request is active"
    )

    try await control.releaseGate(id: "zai-coalesce")
    let r1 = await first.value
    let r2 = await second.value

    try t.require(r1 != nil && r1 == r2, "both concurrent ZaiAPI callers must receive identical PlanLimits")
    try t.require(r1?.planName == "Coding Plan Pro", "unexpected ZaiAPI planName: \(String(describing: r1?.planName))")
    try t.require(r1?.windows.first?.percent == 21, "expected percent 21 from first quota hit, got \(String(describing: r1?.windows.first?.percent))")
    try t.require(r1?.resetCredits?.availableCount == 1, "expected 1 parsed Z.ai reset credit")
    let awaited1 = try await control.hits(for: quotaRoute) == 1
    try t.require(awaited1, "expected 1 quota hit after both concurrent ZaiAPI callers finished")
    let awaited2 = try await control.hits(for: resetsRoute) == 1
    try t.require(awaited2, "expected 1 reset-list hit after both concurrent ZaiAPI callers finished")
    let awaited3 = try await control.authHeaders(for: quotaRoute) == ["Bearer zai-shared-key"]
    try t.require(awaited3, "ZaiAPI must trim key and send Bearer auth")
    let awaited4 = await ZaiAPI.testSharedPlanLimitsInFlightCount() == 0
    try t.require(awaited4, "finished ZaiAPI request must clear in-flight table")

    // Read after invalidation hits the loopback server again; also prove invalidation bumps generation while a read is in flight.
    ZaiAPI.invalidateSharedPlanLimits()
    let afterIdleInvalidation = await PlanLimitsReader.read(preset: .zai, apiKey: "zai-shared-key")
    try t.require(afterIdleInvalidation?.windows.first?.percent == 22, "post-invalidation ZaiAPI read must fetch fresh payload (22)")
    let awaited5 = try await control.hits(for: quotaRoute) == 2
    try t.require(awaited5, "post-invalidation ZaiAPI read must hit loopback server again (2)")

    try await control.armGate(route: quotaRoute, id: "zai-stale")
    let staleTask = Task {
        await PlanLimitsReader.read(preset: .zai, apiKey: "zai-shared-key")
    }
    try await control.waitEntered(id: "zai-stale")
    ZaiAPI.invalidateSharedPlanLimits()

    let freshWhileStaleBlocked = await PlanLimitsReader.read(preset: .zai, apiKey: "zai-shared-key")
    try t.require(
        freshWhileStaleBlocked?.windows.first?.percent == 24,
        "read after invalidateSharedPlanLimits while older read is blocked must hit server again immediately (expected 24, got \(String(describing: freshWhileStaleBlocked?.windows.first?.percent)))"
    )
    let awaited6 = try await control.hits(for: quotaRoute) == 4
    try t.require(awaited6, "in-flight invalidation must issue a new HTTP request (expected 4 hits)")

    try await control.releaseGate(id: "zai-stale")
    let staleResult = await staleTask.value
    try t.require(staleResult?.windows.first?.percent == 23, "older in-flight ZaiAPI read must finish with its own payload (23)")
    let awaited7 = await ZaiAPI.testSharedPlanLimitsInFlightCount() == 0
    try t.require(awaited7, "all ZaiAPI in-flight entries must clear")
    try t.require((try await control.unexpectedPaths()).isEmpty, "unexpected ZaiAPI HTTP paths recorded")

    t.finishGroup()
}

@MainActor
func testDeepSeekSharedFetchLoopback(_ t: CheckTracker, control: LoopbackControl) async throws {
    let balanceRoute = "/user/balance"
    try await control.reset()

    // Concurrent reads with the same key hit the loopback server once and both callers get the result.
    try await control.armGate(route: balanceRoute, id: "ds-coalesce")
    let first = Task {
        await CreditsReader.read(preset: .deepseek, apiKey: "  ds-shared-key\n")
    }
    try await control.waitEntered(id: "ds-coalesce")

    let secondEntered = Mutex(false)
    let second = Task {
        secondEntered.withLock { $0 = true }
        return await CreditsReader.read(preset: .deepseek, apiKey: "ds-shared-key")
    }
    while !secondEntered.withLock({ $0 }) {
        await Task.yield()
    }
    try await Task.sleep(for: .milliseconds(80))

    let midFlightHits = try await control.hits(for: balanceRoute)
    try t.require(
        midFlightHits == 1,
        "concurrent DeepSeekAPI reads with same key must coalesce into 1 balance HTTP request while in flight (got \(midFlightHits))"
    )
    let awaited15 = await DeepSeekAPI.testSharedBalanceInFlightCount()
    try t.require(
        awaited15 == 1,
        "expected 1 DeepSeekAPI SharedFetch entry while coalesced request is active"
    )

    try await control.releaseGate(id: "ds-coalesce")
    let c1 = await first.value
    let c2 = await second.value

    try t.require(c1 != nil && c1 == c2, "both concurrent DeepSeekAPI callers must receive identical ProviderCredits")
    try t.require(c1?.total == 11.50 && c1?.currency == "USD", "expected $11.50 USD on first balance hit, got \(String(describing: c1))")
    try t.require(c1?.toppedUp == 10.00 && c1?.granted == 1.50 && c1?.isUsable == true, "unexpected DeepSeek balance breakdown")
    let awaited8 = try await control.hits(for: balanceRoute) == 1
    try t.require(awaited8, "expected 1 balance hit after both concurrent DeepSeekAPI callers finished")
    let awaited9 = try await control.authHeaders(for: balanceRoute) == ["Bearer ds-shared-key"]
    try t.require(awaited9, "DeepSeekAPI must trim key and send Bearer auth")
    let awaited10 = await DeepSeekAPI.testSharedBalanceInFlightCount() == 0
    try t.require(awaited10, "finished DeepSeekAPI request must clear in-flight table")

    // Read after invalidation hits the loopback server again (both idle and while an older read is still in flight).
    DeepSeekAPI.invalidateSharedBalance()
    let afterIdleInvalidation = await CreditsReader.read(preset: .deepseek, apiKey: "ds-shared-key")
    try t.require(afterIdleInvalidation?.total == 12.50, "post-invalidation DeepSeekAPI read must fetch fresh balance (12.50)")
    let awaited11 = try await control.hits(for: balanceRoute) == 2
    try t.require(awaited11, "post-invalidation DeepSeekAPI read must hit loopback server again (2)")

    try await control.armGate(route: balanceRoute, id: "ds-stale")
    let staleTask = Task {
        await CreditsReader.read(preset: .deepseek, apiKey: "ds-shared-key")
    }
    try await control.waitEntered(id: "ds-stale")
    DeepSeekAPI.invalidateSharedBalance()

    let freshWhileStaleBlocked = await CreditsReader.read(preset: .deepseek, apiKey: "ds-shared-key")
    try t.require(
        freshWhileStaleBlocked?.total == 14.50,
        "read after invalidateSharedBalance while older read is blocked must hit server again immediately (expected 14.50, got \(String(describing: freshWhileStaleBlocked?.total)))"
    )
    let awaited12 = try await control.hits(for: balanceRoute) == 4
    try t.require(awaited12, "in-flight DeepSeek invalidation must issue a new HTTP request (expected 4 hits)")

    // Distinct keys must not coalesce onto another key's in-flight entry.
    try await control.armGate(route: balanceRoute, id: "ds-key-a")
    let keyATask = Task {
        await CreditsReader.read(preset: .deepseek, apiKey: "ds-key-a")
    }
    try await control.waitEntered(id: "ds-key-a")
    let keyBResult = await CreditsReader.read(preset: .deepseek, apiKey: "ds-key-b")
    try t.require(keyBResult?.total == 16.50, "distinct DeepSeek key must not coalesce with ds-key-a")

    try await control.releaseGate(id: "ds-stale")
    try await control.releaseGate(id: "ds-key-a")
    let staleResult = await staleTask.value
    let keyAResult = await keyATask.value
    try t.require(staleResult?.total == 13.50, "older DeepSeek read must finish with its own payload (13.50)")
    try t.require(keyAResult?.total == 15.50, "ds-key-a read must finish with its own payload (15.50)")
    let awaited13 = await DeepSeekAPI.testSharedBalanceInFlightCount() == 0
    try t.require(awaited13, "all DeepSeekAPI in-flight entries must clear")
    try t.require((try await control.unexpectedPaths()).isEmpty, "unexpected DeepSeekAPI HTTP paths recorded")

    t.finishGroup()
}

@MainActor
func testEnabledConsumers(_ t: CheckTracker) throws {
    let settings = StubProviderSettings()
    let registry = ProviderRegistryConsumerHarness(settings: settings)

    let zaiOff = BYOKEndpoint(
        id: "zai",
        name: "Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Z.ai API Key"),
        isEnabled: false
    )
    let zaiOn = BYOKEndpoint(
        id: "corp-zai",
        name: "Corp Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/corp-zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Corp Z.ai"),
        isEnabled: true
    )
    let dsOff = BYOKEndpoint(
        id: "deepseek",
        name: "DeepSeek",
        presetKind: .deepseek,
        baseURL: "http://127.0.0.1:0/deepseek",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "DeepSeek API Key"),
        isEnabled: false
    )
    let dsOn = BYOKEndpoint(
        id: "deepseek",
        name: "DeepSeek",
        presetKind: .deepseek,
        baseURL: "http://127.0.0.1:0/deepseek",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "DeepSeek API Key"),
        isEnabled: true
    )

    // Z.ai endpoint off + ZCode on -> [.zcode]
    settings.byokEndpoints = [zaiOff, dsOff]
    settings.enabledProviders = [.tivanoCode, .zcode]
    try t.require(
        registry.testEnabledConsumers(of: .zai) == [.zcode],
        "Z.ai endpoint off + ZCode on must yield [.zcode], got \(registry.testEnabledConsumers(of: .zai))"
    )

    // Both on -> [.tivanoCode, .zcode]
    settings.byokEndpoints = [zaiOn, dsOn]
    settings.enabledProviders = [.tivanoCode, .zcode, .dsh]
    try t.require(
        registry.testEnabledConsumers(of: .zai) == [.tivanoCode, .zcode],
        "Z.ai endpoint on + Tivano Code on + ZCode on must yield [.tivanoCode, .zcode]"
    )
    try t.require(
        registry.testEnabledConsumers(of: .deepseek) == [.tivanoCode, .dsh],
        "DeepSeek endpoint on + Tivano Code on + dsh on must yield [.tivanoCode, .dsh]"
    )

    // Tivano Code off + ZCode on -> [.zcode] even if endpoint isEnabled == true
    settings.enabledProviders = [.zcode, .dsh]
    try t.require(
        registry.testEnabledConsumers(of: .zai) == [.zcode],
        "disabled .tivanoCode provider must not count as Z.ai consumer"
    )
    try t.require(
        registry.testEnabledConsumers(of: .deepseek) == [.dsh],
        "disabled .tivanoCode provider must not count as DeepSeek consumer"
    )

    // Z.ai endpoint on + Tivano Code on + ZCode off -> [.tivanoCode]
    settings.enabledProviders = [.tivanoCode]
    try t.require(
        registry.testEnabledConsumers(of: .zai) == [.tivanoCode],
        "Z.ai endpoint on + ZCode off must yield [.tivanoCode]"
    )
    try t.require(
        registry.testEnabledConsumers(of: .deepseek) == [.tivanoCode],
        "DeepSeek endpoint on + dsh off must yield [.tivanoCode]"
    )

    // None -> empty
    settings.byokEndpoints = [zaiOff, dsOff]
    settings.enabledProviders = [.tivanoCode]
    try t.require(
        registry.testEnabledConsumers(of: .zai).isEmpty,
        "Z.ai endpoint off + ZCode off must yield []"
    )
    try t.require(
        registry.testEnabledConsumers(of: .deepseek).isEmpty,
        "DeepSeek endpoint off + dsh off must yield []"
    )
    settings.enabledProviders = []
    try t.require(
        registry.testEnabledConsumers(of: .zai).isEmpty && registry.testEnabledConsumers(of: .deepseek).isEmpty,
        "all providers disabled must yield []"
    )
    try t.require(
        registry.testEnabledConsumers(of: .openrouter).isEmpty,
        "non-account-usage presets must yield []"
    )

    t.finishGroup()
}

@MainActor
func testTivanoCodeSessionResolveAPIKey(_ t: CheckTracker) throws {
    let noAuthEndpoint = BYOKEndpoint(
        id: "ollama",
        name: "Ollama",
        presetKind: .ollama,
        baseURL: "http://127.0.0.1:0/ollama",
        wireProtocol: .openAIChat,
        auth: .none,
        isEnabled: true
    )
    let keychainEndpoint = BYOKEndpoint(
        id: "zai",
        name: "Z.ai",
        presetKind: .zai,
        baseURL: "http://127.0.0.1:0/zai",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "Z.ai API Key"),
        isEnabled: true
    )
    let envEndpoint = BYOKEndpoint(
        id: "custom-env",
        name: "Custom Env",
        presetKind: nil,
        baseURL: "http://127.0.0.1:0/env",
        wireProtocol: .openAIChat,
        auth: .env(variable: "CUSTOM_BYOK_TOKEN"),
        isEnabled: true
    )

    let withResolver = TivanoCodeSessionKeyHarness(
        configuration: SessionKeyConfigurationStub(
            byokKeyResolver: { ep in "  resolved-\(ep.id)  " },
            environment: ["CUSTOM_BYOK_TOKEN": "ignored"]
        )
    )
    try t.require(
        withResolver.resolveAPIKey(for: noAuthEndpoint) == "",
        "auth == .none must always return empty key even when byokKeyResolver is set"
    )
    try t.require(
        withResolver.resolveAPIKey(for: keychainEndpoint) == "resolved-zai",
        "resolveAPIKey must delegate to configuration.byokKeyResolver and trim"
    )

    LoginEnvironment.current = ["CUSTOM_BYOK_TOKEN": "  login-env-token  "]
    let withoutResolver = TivanoCodeSessionKeyHarness(
        configuration: SessionKeyConfigurationStub(
            byokKeyResolver: nil,
            environment: [:]
        )
    )
    try t.require(
        withoutResolver.resolveAPIKey(for: keychainEndpoint) == "",
        "without byokKeyResolver, .keychain auth must return empty string without touching Keychain"
    )
    try t.require(
        withoutResolver.resolveAPIKey(for: envEndpoint) == "login-env-token",
        "without byokKeyResolver, .env auth must fall back to LoginEnvironment.current"
    )

    let configEnvWins = TivanoCodeSessionKeyHarness(
        configuration: SessionKeyConfigurationStub(
            byokKeyResolver: nil,
            environment: ["CUSTOM_BYOK_TOKEN": "  config-env-token  "]
        )
    )
    try t.require(
        configEnvWins.resolveAPIKey(for: envEndpoint) == "config-env-token",
        "configuration.environment must take precedence over LoginEnvironment.current"
    )

    t.finishGroup()
}

@main
enum PresetAccountUsageChecks {
    @MainActor
    static func main() async {
        let tracker = CheckTracker()
        let control = LoopbackControl()
        do {
            try testPresetAPIKeyPreference(tracker)
            try testLimitsAndCreditsPresetResolution(tracker)
            try await testZaiSharedFetchLoopback(tracker, control: control)
            try await testDeepSeekSharedFetchLoopback(tracker, control: control)
            try testEnabledConsumers(tracker)
            try testTivanoCodeSessionResolveAPIKey(tracker)
            print("SWIFT_OK groups=\(tracker.groups) assertions=\(tracker.assertions)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def build_extracted_plan_limits(source: str, masked: str) -> str:
    plan_limits_struct = extract_declaration(
        source, masked, r"^[ \t]*struct[ \t]+PlanLimits\b", "PlanLimits"
    )
    reset_credit_error = extract_declaration(
        source, masked, r"^[ \t]*enum[ \t]+ResetCreditError\b", "ResetCreditError"
    )
    reader_members = [
        extract_declaration(source, masked, pattern, label)
        for label, pattern in (
            ("PlanLimitsReader.limitsPreset", r"^[ \t]*static[ \t]+func[ \t]+limitsPreset\("),
            ("PlanLimitsReader.exposesLimits", r"^[ \t]*static[ \t]+func[ \t]+exposesLimits\("),
            ("PlanLimitsReader.tivanoCodeMatchesPreset", r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+tivanoCodeMatchesPreset\("),
            ("PlanLimitsReader.read(preset:apiKey:)", r"^[ \t]*static[ \t]+func[ \t]+read\([ \t]*preset\s*:"),
            ("PlanLimitsReader.read(_:apiKey:)", r"^[ \t]*static[ \t]+func[ \t]+read\([ \t]*_[ \t]+provider\s*:[ \t]*ProviderKind[ \t]*,[ \t]*apiKey\s*:"),
            ("PlanLimitsReader.failure", r"^[ \t]*static[ \t]+func[ \t]+failure\("),
            ("PlanLimitsReader.classified", r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+classified\("),
            ("PlanLimitsReader.windowTitle", r"^[ \t]*nonisolated[ \t]+static[ \t]+func[ \t]+windowTitle\("),
            ("PlanLimitsReader.planName", r"^[ \t]*nonisolated[ \t]+static[ \t]+func[ \t]+planName\("),
        )
    ]
    indented_members = "\n\n".join(
        textwrap.indent(textwrap.dedent(member), "    ") for member in reader_members
    )
    extracted = (
        "import Foundation\n\n"
        f"{plan_limits_struct}\n\n"
        f"{reset_credit_error}\n\n"
        "@MainActor\n"
        "enum PlanLimitsReader {\n"
        f"{indented_members}\n"
        "}\n"
    )
    if "URLSession" in mask_swift_comments_and_strings(extracted, mask_strings=False):
        fail("ExtractedPlanLimits.swift must not reference URLSession directly")
    return extracted


def build_extracted_zai_api(source: str, masked: str) -> str:
    for label, pattern in (
        ("ZaiAPI.SharedFetch", r"^[ \t]*actor[ \t]+SharedFetch<"),
        ("ZaiAPI.invalidateSharedPlanLimits", r"^[ \t]*static[ \t]+func[ \t]+invalidateSharedPlanLimits\([ \t]*\)"),
        ("ZaiAPI.fetchPlanLimitsPayload", r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+fetchPlanLimitsPayload\("),
        ("ZaiAPI.planLimits(apiKey:)", r"^[ \t]*static[ \t]+func[ \t]+planLimits\([ \t]*apiKey\s*:"),
    ):
        require_single_declaration(masked, pattern, label)

    rewritten = replace_exact_count(
        source,
        "https://\\(ZaiRegion.current.host)",
        "\\(LoopbackConfig.zaiOrigin(for: ZaiRegion.current))",
        4,
        "ZaiAPI.swift current.host URLs",
    )
    rewritten = replace_exact_count(
        rewritten,
        "https://\\(region.host)",
        "\\(LoopbackConfig.zaiOrigin(for: region))",
        2,
        "ZaiAPI.swift region.host URLs",
    )
    no_comments = mask_swift_comments_and_strings(rewritten, mask_strings=False)
    for forbidden in ("https://", "api.z.ai", "open.bigmodel.cn"):
        if forbidden in no_comments:
            fail(f"ZaiAPI extract still contains live host token {forbidden!r}")

    return (
        rewritten
        + "\n\nextension ZaiAPI {\n"
        + "    static func testSharedPlanLimitsInFlightCount() async -> Int {\n"
        + "        await sharedPlanLimits.inFlightCount\n"
        + "    }\n"
        + "}\n"
    )


def build_extracted_deepseek_api(source: str, masked: str) -> str:
    for label, pattern in (
        ("DeepSeekAPI.SharedFetch", r"^[ \t]*actor[ \t]+SharedFetch<"),
        ("DeepSeekAPI.invalidateSharedBalance", r"^[ \t]*static[ \t]+func[ \t]+invalidateSharedBalance\([ \t]*\)"),
        ("DeepSeekAPI.fetchBalance", r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+fetchBalance\("),
        ("DeepSeekAPI.balance(apiKey:)", r"^[ \t]*static[ \t]+func[ \t]+balance\([ \t]*apiKey\s*:"),
    ):
        require_single_declaration(masked, pattern, label)

    if source.count("https://api.deepseek.com/user/balance") != 1:
        fail("DeepSeekAPI.swift: expected 1 https://api.deepseek.com/user/balance constant")
    rewritten = replace_exact_count(
        source,
        "https://api.deepseek.com",
        "\\(LoopbackConfig.origin)",
        3,
        "DeepSeekAPI.swift base/endpoint URLs",
    )
    no_comments = mask_swift_comments_and_strings(rewritten, mask_strings=False)
    for forbidden in ("https://", "api.deepseek.com"):
        if forbidden in no_comments:
            fail(f"DeepSeekAPI extract still contains live host token {forbidden!r}")

    return (
        rewritten
        + "\n\nextension DeepSeekAPI {\n"
        + "    static func testSharedBalanceInFlightCount() async -> Int {\n"
        + "        await sharedBalance.inFlightCount\n"
        + "    }\n"
        + "}\n"
    )


def verify_static_and_extract_consumers(
    registry_source: str,
    registry_masked: str,
    session_source: str,
    session_masked: str,
    autocontinue_source: str,
    autocontinue_masked: str,
) -> tuple[str, int]:
    static_checks = 0

    session_no_comments = mask_swift_comments_and_strings(session_source, mask_strings=False)
    if re.search(r"\bAPIKeychain\b", session_no_comments):
        fail("TivanoCodeSession.swift must not reference APIKeychain")
    static_checks += 1
    if re.search(r"\bconfiguration\s*\.\s*apiKey\b", session_no_comments):
        fail("TivanoCodeSession.swift must not reference configuration.apiKey")
    static_checks += 1

    resolve_key_block = extract_declaration(
        session_source,
        session_masked,
        r"^[ \t]*(?:private[ \t]+)?func[ \t]+resolveAPIKey\([ \t]*for[ \t]+endpoint\s*:",
        "TivanoCodeSession.resolveAPIKey",
    )
    resolve_key_block = resolve_key_block.replace("private func", "func", 1)
    if "configuration.byokKeyResolver" not in mask_swift_comments_and_strings(resolve_key_block, mask_strings=False):
        fail("TivanoCodeSession.resolveAPIKey must consult configuration.byokKeyResolver")
    static_checks += 1

    registry_no_comments = mask_swift_comments_and_strings(registry_source, mask_strings=False)
    if re.search(r"\benabledPresetAPIKey\b", registry_no_comments):
        fail("ProviderRegistry.swift must not reference enabledPresetAPIKey")
    static_checks += 1

    observe_block = mask_swift_comments_and_strings(
        extract_declaration(
            registry_source,
            registry_masked,
            r"^[ \t]*private[ \t]+func[ \t]+observeAccountUsageConsumers\([ \t]*\)",
            "ProviderRegistry.observeAccountUsageConsumers",
        ),
        mask_strings=False,
    )
    for token in ("enabledConsumers(of: .zai)", "enabledConsumers(of: .deepseek)", "refreshZaiPlanLimits(", "refreshDeepSeekCredits("):
        if token not in observe_block:
            fail(f"ProviderRegistry.observeAccountUsageConsumers missing {token!r}")
        static_checks += 1

    refresh_zai_block = mask_swift_comments_and_strings(
        extract_declaration(
            registry_source,
            registry_masked,
            r"^[ \t]*private[ \t]+func[ \t]+refreshZaiPlanLimits\(",
            "ProviderRegistry.refreshZaiPlanLimits",
        ),
        mask_strings=False,
    )
    for token in (
        "enabledConsumers(of: .zai)",
        "settings.presetAPIKey(.zai)",
        "ZaiAPI.invalidateSharedPlanLimits()",
        "PlanLimitsReader.read(preset: .zai, apiKey: apiKey)",
    ):
        if token not in refresh_zai_block:
            fail(f"ProviderRegistry.refreshZaiPlanLimits missing {token!r}")
        static_checks += 1

    refresh_ds_block = mask_swift_comments_and_strings(
        extract_declaration(
            registry_source,
            registry_masked,
            r"^[ \t]*private[ \t]+func[ \t]+refreshDeepSeekCredits\(",
            "ProviderRegistry.refreshDeepSeekCredits",
        ),
        mask_strings=False,
    )
    for token in (
        "enabledConsumers(of: .deepseek)",
        "settings.presetAPIKey(.deepseek)",
        "DeepSeekAPI.invalidateSharedBalance()",
        "CreditsReader.read(preset: .deepseek, apiKey: apiKey)",
    ):
        if token not in refresh_ds_block:
            fail(f"ProviderRegistry.refreshDeepSeekCredits missing {token!r}")
        static_checks += 1

    autocontinue_no_comments = mask_swift_comments_and_strings(autocontinue_source, mask_strings=False)
    if re.search(r"\bzaiAPIKey\b", autocontinue_no_comments):
        fail("AutoContinue.swift must not reference zaiAPIKey")
    static_checks += 1

    reset_time_block = mask_swift_comments_and_strings(
        extract_declaration(
            autocontinue_source,
            autocontinue_masked,
            r"^[ \t]*private[ \t]+func[ \t]+readResetTime\(",
            "AutoContinue.readResetTime",
        ),
        mask_strings=False,
    )
    for token in (
        "PlanLimitsReader.limitsPreset(for: provider, model: model, endpoints: endpoints)",
        "app.settings.presetAPIKey(preset)",
        "PlanLimitsReader.read(preset: preset, apiKey: apiKey)",
    ):
        if token not in reset_time_block:
            fail(f"AutoContinue.readResetTime missing {token!r}")
        static_checks += 1

    active_byok_block = extract_declaration(
        registry_source,
        registry_masked,
        r"^[ \t]*private[ \t]+func[ \t]+activeBYOKEndpoints\([ \t]*\)",
        "ProviderRegistry.activeBYOKEndpoints",
    )
    is_preset_enabled_block = extract_declaration(
        registry_source,
        registry_masked,
        r"^[ \t]*private[ \t]+func[ \t]+isTivanoCodePresetEnabled\(",
        "ProviderRegistry.isTivanoCodePresetEnabled",
    )
    enabled_consumers_block = extract_declaration(
        registry_source,
        registry_masked,
        r"^[ \t]*private[ \t]+func[ \t]+enabledConsumers\([ \t]*of\b",
        "ProviderRegistry.enabledConsumers",
    )

    consumer_members = "\n\n".join(
        textwrap.indent(textwrap.dedent(snippet), "    ")
        for snippet in (active_byok_block, is_preset_enabled_block, enabled_consumers_block)
    )
    indented_resolve_key = textwrap.indent(textwrap.dedent(resolve_key_block), "    ")

    extracted_swift = (
        "import Foundation\n"
        "import Synchronization\n\n"
        "enum LoginEnvironment {\n"
        "    private static let storage = Mutex<[String: String]>([:])\n"
        "    nonisolated static var current: [String: String] {\n"
        "        get { storage.withLock { $0 } }\n"
        "        set { storage.withLock { $0 = newValue } }\n"
        "    }\n"
        "}\n\n"
        "struct SessionKeyConfigurationStub: Sendable {\n"
        "    var byokKeyResolver: (@Sendable (BYOKEndpoint) -> String)? = nil\n"
        "    var environment: [String: String] = [:]\n"
        "}\n\n"
        "@MainActor\n"
        "final class TivanoCodeSessionKeyHarness {\n"
        "    let configuration: SessionKeyConfigurationStub\n\n"
        "    init(configuration: SessionKeyConfigurationStub) {\n"
        "        self.configuration = configuration\n"
        "    }\n\n"
        f"{indented_resolve_key}\n"
        "}\n\n"
        "@MainActor\n"
        "final class ProviderRegistryConsumerHarness {\n"
        "    let settings: any ProviderSettings\n\n"
        "    init(settings: any ProviderSettings) {\n"
        "        self.settings = settings\n"
        "    }\n\n"
        f"{consumer_members}\n\n"
        "    func testEnabledConsumers(of preset: BuiltInPresetKind) -> [ProviderKind] {\n"
        "        enabledConsumers(of: preset)\n"
        "    }\n"
        "}\n"
    )
    return extracted_swift, static_checks


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")

    for rel in DIRECT_PRODUCTION_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required source file: {rel}")

    plan_limits_src = read_required(PLAN_LIMITS_PATH)
    zai_src = read_required(ZAI_API_PATH)
    deepseek_src = read_required(DEEPSEEK_API_PATH)
    registry_src = read_required(PROVIDER_REGISTRY_PATH)
    session_src = read_required(TIVANO_CODE_SESSION_PATH)
    autocontinue_src = read_required(AUTO_CONTINUE_PATH)

    plan_limits_masked = mask_swift_comments_and_strings(plan_limits_src, mask_strings=True)
    zai_masked = mask_swift_comments_and_strings(zai_src, mask_strings=True)
    deepseek_masked = mask_swift_comments_and_strings(deepseek_src, mask_strings=True)
    registry_masked = mask_swift_comments_and_strings(registry_src, mask_strings=True)
    session_masked = mask_swift_comments_and_strings(session_src, mask_strings=True)
    autocontinue_masked = mask_swift_comments_and_strings(autocontinue_src, mask_strings=True)

    extracted_plan_limits = build_extracted_plan_limits(plan_limits_src, plan_limits_masked)
    extracted_zai = build_extracted_zai_api(zai_src, zai_masked)
    extracted_deepseek = build_extracted_deepseek_api(deepseek_src, deepseek_masked)
    extracted_consumers, static_checks = verify_static_and_extract_consumers(
        registry_src,
        registry_masked,
        session_src,
        session_masked,
        autocontinue_src,
        autocontinue_masked,
    )

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return 1

    arch = platform.machine().strip()
    server = UsagePeerServer()
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()

    try:
        port = server.server_address[1]
        origin = f"http://127.0.0.1:{port}"

        with tempfile.TemporaryDirectory(prefix="tivano-preset-account-usage-") as temp:
            directory = Path(temp)
            home_dir = directory / "home"
            tmp_dir = directory / "tmp"
            prefs_dir = directory / "prefs"
            module_cache = directory / "ModuleCache"
            for folder in (home_dir, tmp_dir, prefs_dir, module_cache):
                folder.mkdir(mode=0o700)

            plan_limits_out = directory / "ExtractedPlanLimits.swift"
            zai_out = directory / "ExtractedZaiAPI.swift"
            deepseek_out = directory / "ExtractedDeepSeekAPI.swift"
            consumers_out = directory / "ExtractedRegistryAndSession.swift"
            harness_out = directory / "GeneratedHarness.swift"
            main_out = directory / "ChecksMain.swift"
            binary = directory / "preset-account-usage-checks"

            plan_limits_out.write_text(extracted_plan_limits, encoding="utf-8")
            zai_out.write_text(extracted_zai, encoding="utf-8")
            deepseek_out.write_text(extracted_deepseek, encoding="utf-8")
            consumers_out.write_text(extracted_consumers, encoding="utf-8")
            harness_out.write_text(GENERATED_HARNESS_SWIFT, encoding="utf-8")
            main_out.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

            env = {
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": str(home_dir),
                "TMPDIR": str(tmp_dir) + "/",
                "CLANG_MODULE_CACHE_PATH": str(module_cache),
                "SWIFT_MODULECACHE_PATH": str(module_cache),
                "NO_PROXY": "127.0.0.1,localhost",
                "no_proxy": "127.0.0.1,localhost",
                "TIVANO_LOOPBACK_ORIGIN": origin,
                "TIVANO_CHECK_DEFAULTS_SUITE": str(prefs_dir / "suite"),
            }
            if "DEVELOPER_DIR" in os.environ:
                env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

            compile_cmd = [
                swiftc,
                "-parse-as-library",
                "-swift-version", "6",
                "-enable-upcoming-feature", "InferIsolatedConformances",
                "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                "-D", "DEBUG",
                "-sdk", sdk,
                "-target", f"{arch}-apple-macosx15.0",
                "-j", "4",
                "-module-cache-path", str(module_cache),
                *[str(ROOT / rel) for rel in DIRECT_PRODUCTION_SOURCES],
                str(plan_limits_out),
                str(zai_out),
                str(deepseek_out),
                str(consumers_out),
                str(harness_out),
                str(main_out),
                "-o", str(binary),
            ]
            compiled = subprocess.run(
                compile_cmd,
                cwd=directory,
                env=env,
                capture_output=True,
                text=True,
                timeout=120,
            )
            if compiled.returncode != 0:
                detail = (compiled.stderr or compiled.stdout).strip()
                fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

            run = subprocess.run(
                [str(binary)],
                cwd=directory,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            if run.returncode != 0:
                if run.stdout:
                    print(run.stdout, end="", file=sys.stderr)
                if run.stderr:
                    print(run.stderr, end="", file=sys.stderr)
                fail(f"preset-account-usage-checks binary exited with status {run.returncode}")

            match = re.search(r"^SWIFT_OK groups=(\d+) assertions=(\d+)\s*$", run.stdout, re.MULTILINE)
            if not match:
                fail(f"unexpected Swift runner output: {run.stdout!r}")
            groups = int(match.group(1))
            assertions = int(match.group(2))
            if groups != 6 or assertions < 50:
                fail(f"unexpected Swift check counts: groups={groups}, assertions={assertions}")
    finally:
        server.shutdown()
        server.server_close()

    with server.lock:
        total_http_hits = server.total_api_hits
        unexpected = list(server.unexpected_paths)
    if unexpected:
        fail(f"loopback server saw unexpected paths: {unexpected}")
    if total_http_hits != 14:
        fail(f"expected 14 loopback API HTTP hits across Z.ai and DeepSeek checks, got {total_http_hits}")

    print(
        f"PASS: preset account usage checks passed "
        f"({groups} runtime groups, {assertions} Swift assertions, "
        f"{static_checks} static checks, {total_http_hits} loopback HTTP hits)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
