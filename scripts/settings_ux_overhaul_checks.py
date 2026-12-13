#!/usr/bin/env python3
"""Offline fast regression checks for the settings UX overhaul.

Covers four self-contained suites (no real network, Keychain, or user HOME access):
- Case A (Codex voice settings & preview fake-peer check):
  Compiles production StdioProcess, StdioFramer, JSONValue, JSONRPC, Voice,
  SessionSupport (SessionDeadlineError/withDeadline), CodexSession voice methods,
  and CodexVoicePreviewController.isUnsupportedError with `xcrun swiftc -swift-version 6`
  inside a TemporaryDirectory, and drives a local Python fake `codex app-server`:
  * `CodexSession.readVoiceSettings` with `spokenLanguage: "zh"` parses `selected`,
    camelCase `previewUrl`, snake_case `preview_url`, rejects non-http(s) URLs, and
    sends the exact JSON-RPC request over stdio.
  * `CodexSession.writeVoiceSetting` sends `"account/voiceSettings/write"` with the
    exact `"voice"` parameter.
  * JSON-RPC `-32601 Method not found` is surfaced as a remote `RPCError` recognized
    by `CodexVoicePreviewController.isUnsupportedError` for legacy fallback.
- Case B (Three-tier concurrency & legacy migration check):
  Compiles real Hydra/Hydra2/HydraPrompts+V2/HydraFileClaims/HydraDelegationStream/
  Chimera/CaptureRun sources with `xcrun swiftc -swift-version 6` and verifies
  `HydraConcurrencyTier.fromLegacyMaxHeads`, legacy `HydraPair` JSON migration,
  `stricter(_:_:)`, uncapped `hasRoom(running:)` behavior, and `HydraPrompts.v2Policy`
  guidance across all three tiers without removed auto-commit/auto-merge text.
- Case C (Settings, design-contract, saved binary paths, applyPair, & MCPProxy static assertions):
  Verifies `Chrome.swift` spacing & `.ui(.title3, weight: .semibold)` section headers,
  `ShortcutsSettingsPage.swift` `ShortcutSectionHeader`, removal of retired properties
  from `AppSettings.swift` and settings views, `CONTRACT.md` 44pt spacing sync,
  `AppSettings` preservation of `Key.binaryPaths`, `ProviderRegistry` saved-path fallback
  structure, `AppModel.applyPair` respecting `settings.hydraDefaultEnabled`, and
  `MCPProxy.connectionLimit >= 1024`, plus in-memory negative controls.
- Case D (ProviderRegistry saved binaryPath fallback runtime check):
  Compiles the real extracted `ProviderRegistry.executable(for:)` with
  `xcrun swiftc -swift-version 6` inside a TemporaryDirectory and verifies that normal
  runs prefer PATH and built-in fallback directories, fall back to a saved path only
  after discovery fails and only when executable, and capture runs keep override-first.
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
from typing import Any

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

# Case A sources
STDIO_PROCESS = ROOT / "Tivano/Core/Support/StdioProcess.swift"
STREAM_COALESCING = ROOT / "Tivano/Core/Support/StreamCoalescing.swift"
STDIO_FRAMER = ROOT / "Tivano/Core/Support/StdioFramer.swift"
JSON_VALUE = ROOT / "Tivano/Core/Support/JSONValue.swift"
JSON_RPC = ROOT / "Tivano/Core/Support/JSONRPC.swift"
VOICE_MODEL = ROOT / "Tivano/Core/Models/Voice.swift"
CODEX_SESSION = ROOT / "Tivano/Services/Providers/CodexSession.swift"
SESSION_SUPPORT = ROOT / "Tivano/Services/Providers/SessionSupport.swift"
CODEX_VOICE_PREVIEW = ROOT / "Tivano/App/Runtime/CodexVoicePreview.swift"

# Case B sources
HYDRA_B_SOURCES = (
    ROOT / "Tivano/Core/Models/Hydra.swift",
    ROOT / "Tivano/Core/Models/Hydra2.swift",
    ROOT / "Tivano/Core/Models/HydraPrompts+V2.swift",
    ROOT / "Tivano/Core/Models/HydraFileClaims.swift",
    ROOT / "Tivano/Core/Models/HydraDelegationStream.swift",
    ROOT / "Tivano/Core/Models/Chimera.swift",
    ROOT / "Tivano/Core/Support/Coding.swift",
    ROOT / "Tivano/Core/Support/JSONValue.swift",
    ROOT / "Tivano/Core/Support/Formatting.swift",
    ROOT / "Tivano/Core/Support/PathIdentity.swift",
    ROOT / "Tivano/Core/Support/CaptureRun.swift",
)

# Case C sources
CHROME_SWIFT = ROOT / "Tivano/UI/Chrome/Chrome.swift"
SHORTCUTS_PAGE = ROOT / "Tivano/App/Views/Settings/ShortcutsSettingsPage.swift"
CONVERSATION_PAGE = ROOT / "Tivano/App/Views/Settings/ConversationSettingsPage.swift"
PROVIDER_SELECTION = ROOT / "Tivano/App/Views/Settings/ProviderSelectionSection.swift"
HYDRA_PAGE = ROOT / "Tivano/App/Views/Settings/HydraSettingsPage.swift"
COMBO_SECTION = ROOT / "Tivano/App/Views/Settings/ComboSettingsSection.swift"
APP_SETTINGS = ROOT / "Tivano/App/AppSettings.swift"
DESIGN_CONTRACT = ROOT / "docs/design/CONTRACT.md"
PROVIDER_REGISTRY = ROOT / "Tivano/Services/Providers/ProviderRegistry.swift"
APP_MODEL = ROOT / "Tivano/App/AppModel.swift"
MCP_PROXY = ROOT / "Tivano/Services/MCP/MCPProxy.swift"

RETIRED_APP_SETTINGS_PROPERTIES = (
    "showReasoning",
    "showsWorkingCard",
    "checksCLIUpdates",
    "showsProviderBinaryPaths",
    "hydraAutoMerge",
    "alphaChimeraEnabled",
    "isChimeraEnabled",
    "hydraEnabled",
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(path: Path) -> str:
    if not path.is_file():
        fail(f"missing required source file: {path.relative_to(ROOT)}")
    return path.read_text(encoding="utf-8")


def mask_swift_comments_and_strings(source: str, *, mask_strings: bool = True) -> str:
    """Replace Swift comments (and optionally string contents) with spaces, keeping length and newlines."""
    out = list(source)
    length = len(source)
    i = 0
    # Stack entries: ("string", hashes), ("multiline", hashes), or ("interp", paren_depth)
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
                    if source[i : i + 2] == "/*":
                        depth += 1
                        i += 2
                    elif source[i : i + 2] == "*/":
                        depth -= 1
                        i += 2
                    else:
                        i += 1
                blank(start, i)
                continue
            if ch == "#":
                hashes = 0
                while i + hashes < length and source[i + hashes] == "#":
                    hashes += 1
                if source[i + hashes : i + hashes + 3] == '"""':
                    if mask_strings:
                        blank(i, i + hashes + 3)
                    stack.append(("multiline", hashes))
                    i += hashes + 3
                    continue
                if i + hashes < length and source[i + hashes] == '"':
                    if mask_strings:
                        blank(i, i + hashes + 1)
                    stack.append(("string", hashes))
                    i += hashes + 1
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
        escape = "\\" + ("#" * hashes)
        if source.startswith(escape + "(", i):
            if mask_strings:
                blank(i, i + len(escape) + 1)
            stack.append(("interp", 0))
            i += len(escape) + 1
            continue
        if source.startswith(escape, i):
            end = min(i + len(escape) + 1, length)
            if mask_strings:
                blank(i, end)
            i = end
            continue
        closing = ('"""' if top == "multiline" else '"') + ("#" * hashes)
        if source.startswith(closing, i):
            if mask_strings:
                blank(i, i + len(closing))
            stack.pop()
            i += len(closing)
            continue
        if mask_strings:
            blank(i, i + 1)
        i += 1

    return "".join(out)


def find_matching_delim(masked: str, open_idx: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_idx < 0 or open_idx >= len(masked) or masked[open_idx] != open_ch:
        fail(f"{label}: expected {open_ch!r} at index {open_idx}")
    depth = 0
    for pos in range(open_idx, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    fail(f"{label}: unbalanced {open_ch}{close_ch}")
    return -1


def extract_braced_declaration(
    source: str,
    masked: str,
    pattern: str,
    label: str,
    *,
    strip_private_header: bool = False,
) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    match = matches[0]
    start = match.start()
    search_from = match.end()
    if masked[match.end() - 1 : match.end()] == "(":
        close_paren = find_matching_delim(masked, match.end() - 1, "(", ")", f"{label} signature")
        search_from = close_paren + 1
    open_idx = masked.find("{", search_from)
    if open_idx < 0:
        fail(f"{label}: missing opening brace after {pattern!r}")
    close_idx = find_matching_delim(masked, open_idx, "{", "}", label)
    block = source[start : close_idx + 1]
    if strip_private_header:
        rel_open = open_idx - start
        header = re.sub(r"\b(?:private|fileprivate)\s+", "", block[:rel_open])
        block = header + block[rel_open:]
    return block


def extract_single_line_declaration(source: str, masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    return source[matches[0].start() : matches[0].end()]


def locate_swift_toolchain() -> tuple[str, str, str]:
    if sys.platform != "darwin":
        fail("macOS and xcrun swiftc are required")
    try:
        compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")
    if not compiler or not sdk:
        fail("xcrun returned an empty swiftc or macosx SDK path")
    arch = platform.machine().strip() or "arm64"
    return compiler, sdk, arch


def compile_swift6(
    compiler: str,
    sdk: str,
    arch: str,
    temp_dir: Path,
    module_name: str,
    sources: list[Path],
    output_binary: Path,
    label: str,
) -> None:
    cache_dir = temp_dir / f"cache-{module_name}"
    home_dir = temp_dir / f"compile-home-{module_name}"
    tmp_dir = temp_dir / f"compile-tmp-{module_name}"
    cache_dir.mkdir(parents=True, exist_ok=True)
    home_dir.mkdir(parents=True, exist_ok=True)
    tmp_dir.mkdir(parents=True, exist_ok=True)

    compile_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(tmp_dir) + "/",
        "CLANG_MODULE_CACHE_PATH": str(cache_dir),
        "SWIFT_MODULECACHE_PATH": str(cache_dir),
        "LANG": "en_US.UTF-8",
    }
    if "DEVELOPER_DIR" in os.environ:
        compile_env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

    cmd = [
        compiler,
        "-swift-version", "6",
        "-enable-upcoming-feature", "InferIsolatedConformances",
        "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
        "-parse-as-library",
        "-sdk", sdk,
        "-target", f"{arch}-apple-macosx15.0",
        "-module-name", module_name,
        "-j", "4",
        "-module-cache-path", str(cache_dir),
        *[str(src) for src in sources],
        "-o", str(output_binary),
    ]
    compiled = subprocess.run(cmd, cwd=temp_dir, env=compile_env, capture_output=True, text=True, timeout=120)
    if compiled.returncode != 0:
        detail = (compiled.stderr or compiled.stdout).strip()
        fail(f"{label}: swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}")


# ---------------------------------------------------------------------------
# Case A: Codex voice settings & preview fake-peer checks
# ---------------------------------------------------------------------------

FAKE_CODEX_PEER_PY = r'''#!/usr/bin/env python3
"""Offline fake codex app-server for CodexSession voice settings JSON-RPC checks."""
from __future__ import annotations

import json
import os
import signal
import sys

sys.dont_write_bytecode = True


def _handle_term(signum: int, frame: object) -> None:
    raise SystemExit(0)


signal.signal(signal.SIGTERM, _handle_term)


def _record(log_path: str, message: object) -> None:
    if not log_path:
        return
    entry = {"argv": sys.argv[1:], "message": message}
    with open(log_path, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry, separators=(",", ":")) + "\n")


def _send(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def main() -> int:
    mode = os.environ.get("FAKE_CODEX_MODE", "ok")
    log_path = os.environ.get("FAKE_CODEX_LOG", "")
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except ValueError:
            continue
        _record(log_path, message)
        if not isinstance(message, dict) or "id" not in message:
            continue
        req_id = message["id"]
        method = message.get("method")
        params = message.get("params") if isinstance(message.get("params"), dict) else {}

        if method == "initialize":
            _send({"id": req_id, "result": {"userAgent": "fake-codex/0.176.0"}})
            continue

        if method == "account/voiceSettings/read":
            if mode == "unsupported":
                _send({"id": req_id, "error": {"code": -32601, "message": "Method not found"}})
            else:
                _send({
                    "id": req_id,
                    "result": {
                        "selected": "maple",
                        "voices": [
                            {
                                "voice": "juniper",
                                "name": "Juniper",
                                "description": "Warm and steady",
                                "accent": "American",
                                "previewUrl": "https://cdn.example.invalid/voices/zh/juniper.mp3",
                            },
                            {
                                "id": "maple",
                                "display_name": "Maple",
                                "description": "Clear and bright",
                                "preview_url": "https://cdn.example.invalid/voices/zh/maple.mp3",
                            },
                            {
                                "voice": "spruce",
                                "name": "Spruce",
                                "previewUrl": "file:///etc/passwd",
                            },
                        ],
                    },
                })
            continue

        if method == "account/voiceSettings/write":
            if mode == "unsupported":
                _send({"id": req_id, "error": {"code": -32601, "message": "Method not found"}})
            else:
                _send({"id": req_id, "result": {"voice": params.get("voice")}})
            continue

        _send({"id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}})
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BrokenPipeError:
        raise SystemExit(0)
'''

CASE_A_MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

@main
struct CodexVoicePeerChecks {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func run() async throws {
        let args = CommandLine.arguments
        try require(args.count == 3, "usage: codex-voice-checks <peerExecutable> <workDir>")
        let peer = URL(fileURLWithPath: args[1])
        let workDir = URL(fileURLWithPath: args[2], isDirectory: true)
        let homeDir = workDir.appendingPathComponent("home", isDirectory: true)
        let tmpDir = workDir.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        func makeEnv(mode: String, logFile: String) -> [String: String] {
            [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": homeDir.path,
                "TMPDIR": tmpDir.path + "/",
                "PYTHONDONTWRITEBYTECODE": "1",
                "FAKE_CODEX_MODE": mode,
                "FAKE_CODEX_LOG": workDir.appendingPathComponent(logFile).path,
            ]
        }

        // 1. readVoiceSettings with spokenLanguage: "zh" parses selected, camelCase previewUrl,
        //    snake_case preview_url, and rejects non-http(s) preview URLs.
        guard let settings = try await CodexSession.readVoiceSettings(
            executable: peer,
            environment: makeEnv(mode: "ok", logFile: "read-ok.jsonl"),
            spokenLanguage: "zh"
        ) else {
            throw CheckFailure("CodexSession.readVoiceSettings returned nil for valid fake peer payload")
        }
        try require(
            settings.selected == "maple",
            "expected selected == 'maple', got \(String(describing: settings.selected))"
        )
        try require(settings.voices.count == 3, "expected 3 voices, got \(settings.voices.count)")

        let juniper = settings.voices[0]
        try require(juniper.id == "juniper", "expected first voice id 'juniper', got \(juniper.id)")
        try require(juniper.name == "Juniper", "expected first voice name 'Juniper', got \(juniper.name)")
        try require(juniper.description == "Warm and steady", "expected first voice description")
        try require(juniper.accent == "American", "expected first voice accent")
        try require(
            juniper.previewURL == URL(string: "https://cdn.example.invalid/voices/zh/juniper.mp3"),
            "camelCase previewUrl mismatch: \(String(describing: juniper.previewURL))"
        )

        let maple = settings.voices[1]
        try require(maple.id == "maple", "expected second voice id 'maple', got \(maple.id)")
        try require(maple.name == "Maple", "expected second voice display_name 'Maple', got \(maple.name)")
        try require(
            maple.previewURL == URL(string: "https://cdn.example.invalid/voices/zh/maple.mp3"),
            "snake_case preview_url mismatch: \(String(describing: maple.previewURL))"
        )

        let spruce = settings.voices[2]
        try require(spruce.id == "spruce", "expected third voice id 'spruce', got \(spruce.id)")
        try require(
            spruce.previewURL == nil,
            "non-http(s) preview URL must be rejected, got \(String(describing: spruce.previewURL))"
        )

        // Nested envelope and spokenLanguage helper checks.
        let nestedJSON = JSONValue.object([
            "voice_settings": .object([
                "selected_voice": .string("ember"),
                "voices": .array([
                    .object([
                        "voice": .string("ember"),
                        "preview_url": .string("https://cdn.example.invalid/voices/ember.mp3"),
                    ]),
                ]),
            ]),
        ])
        let nested = CodexVoiceSettings.parseAccountVoiceSettings(nestedJSON)
        try require(nested?.selected == "ember", "nested voice_settings selected_voice parse failed")
        try require(
            nested?.voices.first?.previewURL == URL(string: "https://cdn.example.invalid/voices/ember.mp3"),
            "nested voice_settings preview_url parse failed"
        )
        try require(CodexVoiceSettings.spokenLanguage(for: ["zh-Hans-CN"]) == "zh", "zh-Hans-CN must map to zh")
        try require(CodexVoiceSettings.spokenLanguage(for: ["en-US"]) == "en", "en-US must map to en")
        try require(CodexVoiceSettings.spokenLanguage(for: []) == nil, "empty languages must map to nil")

        // 2. writeVoiceSetting sends account/voiceSettings/write with exact voice parameter.
        try await CodexSession.writeVoiceSetting(
            executable: peer,
            environment: makeEnv(mode: "ok", logFile: "write-ok.jsonl"),
            voice: "juniper"
        )

        // 3. JSON-RPC -32601 Method not found throws RPCError recognized as legacy unsupported.
        var caughtReadUnsupported = false
        do {
            _ = try await CodexSession.readVoiceSettings(
                executable: peer,
                environment: makeEnv(mode: "unsupported", logFile: "read-unsupported.jsonl"),
                spokenLanguage: "zh"
            )
        } catch let rpc as RPCError {
            try require(rpc.code == -32601, "readVoiceSettings expected RPCError code -32601, got \(rpc.code)")
            try require(!rpc.isLocalClose, "readVoiceSettings expected remote RPCError, not local close")
            try require(
                rpc.message.lowercased().contains("method not found"),
                "readVoiceSettings RPCError message mismatch: \(rpc.message)"
            )
            try require(
                CodexVoicePreviewProbe.isUnsupportedError(rpc),
                "CodexVoicePreviewController.isUnsupportedError must classify -32601 as unsupported"
            )
            caughtReadUnsupported = true
        }
        try require(
            caughtReadUnsupported,
            "readVoiceSettings must throw RPCError(-32601) when fake peer responds Method not found"
        )

        var caughtWriteUnsupported = false
        do {
            try await CodexSession.writeVoiceSetting(
                executable: peer,
                environment: makeEnv(mode: "unsupported", logFile: "write-unsupported.jsonl"),
                voice: "juniper"
            )
        } catch let rpc as RPCError {
            try require(rpc.code == -32601, "writeVoiceSetting expected RPCError code -32601, got \(rpc.code)")
            try require(!rpc.isLocalClose, "writeVoiceSetting expected remote RPCError, not local close")
            try require(
                CodexVoicePreviewProbe.isUnsupportedError(rpc),
                "CodexVoicePreviewController.isUnsupportedError must classify write -32601 as unsupported"
            )
            caughtWriteUnsupported = true
        }
        try require(
            caughtWriteUnsupported,
            "writeVoiceSetting must throw RPCError(-32601) when fake peer responds Method not found"
        )

        let authError = RPCError(code: -32001, message: "ChatGPT authentication required")
        try require(
            !CodexVoicePreviewProbe.isUnsupportedError(authError),
            "isUnsupportedError must not misclassify auth errors as unsupported"
        )

        print("PASS Case A: CodexSession voice settings fake-peer checks")
    }
}
'''


def build_case_a_extracted_swift() -> str:
    codex_text = read_required(CODEX_SESSION)
    codex_masked = mask_swift_comments_and_strings(codex_text)
    session_support_text = read_required(SESSION_SUPPORT)
    session_support_masked = mask_swift_comments_and_strings(session_support_text)
    preview_text = read_required(CODEX_VOICE_PREVIEW)
    preview_masked = mask_swift_comments_and_strings(preview_text)

    one_shot_args = extract_single_line_declaration(
        codex_text,
        codex_masked,
        r"^[ \t]*nonisolated[ \t]+static[ \t]+let[ \t]+oneShotConfigArguments[ \t]*=[^\n]+",
        "CodexSession.swift oneShotConfigArguments",
    )
    read_voice = extract_braced_declaration(
        codex_text,
        codex_masked,
        r"^[ \t]*static[ \t]+func[ \t]+readVoiceSettings\(",
        "CodexSession.swift readVoiceSettings",
    )
    write_voice = extract_braced_declaration(
        codex_text,
        codex_masked,
        r"^[ \t]*static[ \t]+func[ \t]+writeVoiceSetting\(",
        "CodexSession.swift writeVoiceSetting",
    )
    connect_fn = extract_braced_declaration(
        codex_text,
        codex_masked,
        r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+connect\(",
        "CodexSession.swift connect",
    )
    deadline_request = extract_braced_declaration(
        codex_text,
        codex_masked,
        r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+deadlineRequest\(",
        "CodexSession.swift deadlineRequest",
    )
    deadline_error = extract_braced_declaration(
        session_support_text,
        session_support_masked,
        r"^[ \t]*struct[ \t]+SessionDeadlineError:[ \t]*LocalizedError\b",
        "SessionSupport.swift SessionDeadlineError",
    )
    with_deadline = extract_braced_declaration(
        session_support_text,
        session_support_masked,
        r"^[ \t]*@MainActor\s+func[ \t]+withDeadline<Value:[ \t]*Sendable>\(",
        "SessionSupport.swift withDeadline",
    )
    is_unsupported = extract_braced_declaration(
        preview_text,
        preview_masked,
        r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+isUnsupportedError\(",
        "CodexVoicePreview.swift isUnsupportedError",
        strip_private_header=True,
    )

    return "\n\n".join([
        "import Foundation",
        "enum AppText {\n    static func localized(_ key: String) -> String { key }\n}",
        'enum AppInfo {\n    static let version = "test-0.0.1"\n}',
        (
            "extension String {\n"
            "    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }\n"
            "    var nilIfEmpty: String? { isEmpty ? nil : self }\n"
            "}"
        ),
        deadline_error,
        with_deadline,
        (
            "@MainActor\n"
            "final class CodexSession {\n"
            f"{one_shot_args}\n\n"
            f"{read_voice}\n\n"
            f"{write_voice}\n\n"
            f"{connect_fn}\n\n"
            f"{deadline_request}\n"
            "}"
        ),
        (
            "enum CodexVoicePreviewProbe {\n"
            f"{is_unsupported}\n"
            "}"
        ),
    ]) + "\n"


def load_wire_log(path: Path, label: str) -> list[dict[str, Any]]:
    if not path.is_file():
        fail(f"Case A ({label}): fake peer produced no wire log at {path.name}")
    entries: list[dict[str, Any]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        if raw.strip():
            entries.append(json.loads(raw))
    if not entries:
        fail(f"Case A ({label}): fake peer wire log {path.name} is empty")
    return entries


def verify_case_a_wire_logs(work_dir: Path) -> None:
    read_entries = load_wire_log(work_dir / "read-ok.jsonl", "read-ok")
    argv = read_entries[0].get("argv", [])
    if not argv or argv[0] != "app-server" or "features.plugins=false" not in argv:
        fail(f"Case A (read-ok): expected one-shot app-server args, got {argv!r}")
    read_messages = [entry["message"] for entry in read_entries]
    read_reqs = [m for m in read_messages if m.get("method") == "account/voiceSettings/read"]
    if len(read_reqs) != 1:
        fail(f"Case A (read-ok): expected 1 account/voiceSettings/read request, got {read_reqs!r}")
    if read_reqs[0].get("params") != {"spokenLanguage": "zh"}:
        fail(
            "Case A (read-ok): account/voiceSettings/read params mismatch: "
            f"expected {{'spokenLanguage': 'zh'}}, got {read_reqs[0].get('params')!r}"
        )
    if not any(m.get("method") == "initialize" for m in read_messages):
        fail("Case A (read-ok): missing initialize handshake")
    if not any(m.get("method") == "initialized" for m in read_messages):
        fail("Case A (read-ok): missing initialized notification")

    write_entries = load_wire_log(work_dir / "write-ok.jsonl", "write-ok")
    write_messages = [entry["message"] for entry in write_entries]
    write_reqs = [m for m in write_messages if m.get("method") == "account/voiceSettings/write"]
    if len(write_reqs) != 1:
        fail(f"Case A (write-ok): expected 1 account/voiceSettings/write request, got {write_reqs!r}")
    if write_reqs[0].get("params") != {"voice": "juniper"}:
        fail(
            "Case A (write-ok): account/voiceSettings/write params mismatch: "
            f"expected {{'voice': 'juniper'}}, got {write_reqs[0].get('params')!r}"
        )

    read_unsup = [e["message"] for e in load_wire_log(work_dir / "read-unsupported.jsonl", "read-unsupported")]
    if not any(m.get("method") == "account/voiceSettings/read" for m in read_unsup):
        fail("Case A (read-unsupported): missing account/voiceSettings/read request")

    write_unsup = [e["message"] for e in load_wire_log(work_dir / "write-unsupported.jsonl", "write-unsupported")]
    if not any(m.get("method") == "account/voiceSettings/write" for m in write_unsup):
        fail("Case A (write-unsupported): missing account/voiceSettings/write request")

    print("PASS Case A wire audit: initialize, account/voiceSettings/read (zh), account/voiceSettings/write (juniper), and -32601 fallback")


def run_case_a(compiler: str, sdk: str, arch: str, temp_dir: Path) -> None:
    for path in (STDIO_PROCESS, STREAM_COALESCING, STDIO_FRAMER, JSON_VALUE, JSON_RPC, VOICE_MODEL):
        if not path.is_file():
            fail(f"Case A missing required source: {path.relative_to(ROOT)}")

    case_dir = temp_dir / "case-a"
    case_dir.mkdir(parents=True, mode=0o700)

    extracted_swift = case_dir / "CaseAExtracted.swift"
    main_swift = case_dir / "CaseAMain.swift"
    binary = case_dir / "codex-voice-checks"
    extracted_swift.write_text(build_case_a_extracted_swift(), encoding="utf-8")
    main_swift.write_text(CASE_A_MAIN_SWIFT, encoding="utf-8")

    peer_script = case_dir / "fake_codex_peer.py"
    peer_script.write_text(FAKE_CODEX_PEER_PY, encoding="utf-8")
    peer_script.chmod(0o700)

    peer_wrapper = case_dir / "fake-codex"
    peer_wrapper.write_text(
        "#!/bin/sh\nexec "
        + shlex.quote(str(Path(sys.executable).resolve()))
        + " -B "
        + shlex.quote(str(peer_script))
        + ' "$@"\n',
        encoding="utf-8",
    )
    peer_wrapper.chmod(0o700)

    compile_swift6(
        compiler,
        sdk,
        arch,
        temp_dir,
        "SettingsOverhaulCaseA",
        [STDIO_PROCESS, STREAM_COALESCING, STDIO_FRAMER, JSON_VALUE, JSON_RPC, VOICE_MODEL, extracted_swift, main_swift],
        binary,
        "Case A",
    )

    work_dir = case_dir / "work"
    home_dir = work_dir / "home"
    tmp_dir = work_dir / "tmp"
    home_dir.mkdir(parents=True, mode=0o700)
    tmp_dir.mkdir(parents=True, mode=0o700)
    run_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(tmp_dir) + "/",
        "PYTHONDONTWRITEBYTECODE": "1",
        "LANG": "en_US.UTF-8",
    }
    ran = subprocess.run(
        [str(binary), str(peer_wrapper), str(work_dir)],
        cwd=work_dir,
        env=run_env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if ran.stdout:
        print(ran.stdout, end="")
    if ran.returncode != 0:
        detail = (ran.stderr or ran.stdout).strip()
        fail(f"Case A binary failed (exit {ran.returncode}):\n{detail[-4000:]}")

    verify_case_a_wire_logs(work_dir)


# ---------------------------------------------------------------------------
# Case B: Three-tier concurrency & legacy migration + v2Policy checks
# ---------------------------------------------------------------------------

CASE_B_SHIMS_SWIFT = r'''import Foundation

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex
    case claude
    case grok
    case pi
    case antigravity
    case tivanoCode

    init?(storedValue raw: String) { self.init(rawValue: raw) }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .grok: "Grok"
        case .pi: "Pi"
        case .antigravity: "Antigravity"
        case .tivanoCode: "Tivano Code"
        }
    }

    static let retiredTivanoCodeDefaults: [String: String] = [:]

    static func migratedTivanoCodeModel(
        _ model: String?,
        fromRawProvider raw: String?,
        fillDefault: Bool
    ) -> String? {
        model
    }
}

enum DshAgentMode: String, Codable, Hashable, Sendable {
    case standard
}

struct BYOKModelRef: Hashable, Sendable {
    static func parse(_ raw: String) -> BYOKModelRef? { nil }
}

enum TextCleanup {
    static func singleLine(_ text: String, limit: Int = 120) -> String { text }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
'''

CASE_B_MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

func decodePair(_ json: String) throws -> HydraPair {
    try JSONDecoder().decode(HydraPair.self, from: Data(json.utf8))
}

@main
struct HydraConcurrencyTierChecks {
    static func main() {
        do {
            try run()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func run() throws {
        // 1. HydraConcurrencyTier.fromLegacyMaxHeads mapping & maxConcurrentHeads values.
        try require(
            HydraConcurrencyTier.fromLegacyMaxHeads(nil) == .unlimited,
            "fromLegacyMaxHeads(nil) must map to .unlimited"
        )
        for count in 1...4 {
            try require(
                HydraConcurrencyTier.fromLegacyMaxHeads(count) == .conservative,
                "fromLegacyMaxHeads(\(count)) must map to .conservative"
            )
        }
        for count in 5...8 {
            try require(
                HydraConcurrencyTier.fromLegacyMaxHeads(count) == .relaxed,
                "fromLegacyMaxHeads(\(count)) must map to .relaxed"
            )
        }
        try require(HydraConcurrencyTier.conservative.maxConcurrentHeads == 4, "conservative cap must be 4")
        try require(HydraConcurrencyTier.relaxed.maxConcurrentHeads == 8, "relaxed cap must be 8")
        try require(HydraConcurrencyTier.unlimited.maxConcurrentHeads == nil, "unlimited cap must be nil")

        // 2. Legacy HydraPair JSON decoding & migration to concurrencyTier.
        let legacy3 = try decodePair(#"{"provider":"codex","maxHeads":3}"#)
        try require(
            legacy3.concurrencyTier == .conservative,
            "legacy JSON maxHeads: 3 must decode to .conservative, got \(legacy3.concurrencyTier)"
        )
        let legacy6 = try decodePair(#"{"provider":"codex","maxHeads":6}"#)
        try require(
            legacy6.concurrencyTier == .relaxed,
            "legacy JSON maxHeads: 6 must decode to .relaxed, got \(legacy6.concurrencyTier)"
        )
        let absent = try decodePair(#"{"provider":"codex"}"#)
        try require(
            absent.concurrencyTier == .unlimited,
            "legacy JSON without maxHeads/concurrencyTier must decode to .unlimited, got \(absent.concurrencyTier)"
        )
        let explicitWins = try decodePair(#"{"provider":"codex","concurrencyTier":"relaxed","maxHeads":2}"#)
        try require(
            explicitWins.concurrencyTier == .relaxed,
            "explicit concurrencyTier must win over legacy maxHeads"
        )
        let encoded = try JSONEncoder().encode(legacy3)
        let encodedObject = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        try require(
            encodedObject?["concurrencyTier"] as? String == "conservative",
            "re-encoded HydraPair must persist concurrencyTier"
        )
        try require(
            encodedObject?["maxHeads"] == nil,
            "re-encoded HydraPair must not write retired maxHeads key"
        )

        // 3. stricter(_:_:) total ordering: conservative < relaxed < unlimited.
        let stricterMatrix: [(HydraConcurrencyTier, HydraConcurrencyTier, HydraConcurrencyTier)] = [
            (.conservative, .conservative, .conservative),
            (.conservative, .relaxed, .conservative),
            (.relaxed, .conservative, .conservative),
            (.conservative, .unlimited, .conservative),
            (.unlimited, .conservative, .conservative),
            (.relaxed, .relaxed, .relaxed),
            (.relaxed, .unlimited, .relaxed),
            (.unlimited, .relaxed, .relaxed),
            (.unlimited, .unlimited, .unlimited),
        ]
        for (lhs, rhs, expected) in stricterMatrix {
            let actual = HydraConcurrencyTier.stricter(lhs, rhs)
            try require(
                actual == expected,
                "stricter(\(lhs), \(rhs)) expected \(expected), got \(actual)"
            )
        }

        // 4. Uncapped hasRoom(running:) behavior: Unlimited places no artificial runtime cap.
        var uncapped = HydraLaunch(headsProvider: .codex)
        uncapped.maxHeads = nil
        try require(uncapped.hasRoom(running: 11), "uncapped launch must allow 11 running heads")
        try require(uncapped.hasRoom(running: 12), "uncapped launch must allow 12 running heads")
        try require(uncapped.hasRoom(running: 24), "uncapped launch must remain uncapped at runtime")

        var capped = HydraLaunch(headsProvider: .codex)
        capped.concurrencyTier = .conservative
        capped.maxHeads = HydraConcurrencyTier.conservative.maxConcurrentHeads
        try require(capped.hasRoom(running: 3), "conservative launch must allow 3 running heads")
        try require(!capped.hasRoom(running: 4), "conservative launch must stop at 4 running heads")

        // 5. HydraPrompts.v2Policy across all three tiers: expected autonomous concurrency
        //    guidance and complete absence of removed auto-commit/auto-merge text.
        let forbiddenAutoMergePhrases = [
            "auto-merge",
            "auto merge",
            "auto-commit",
            "automatically commit",
            "commits and merges",
            "commit and merge",
            "merge sweep",
        ]
        let tierPolicies: [(HydraConcurrencyTier, String, [String])] = [
            (
                .conservative,
                "up to 4 helper agents (1–4 at once; decide the smallest count the task needs)",
                ["up to 8 helper agents", "no fixed cap"]
            ),
            (
                .relaxed,
                "up to 8 helper agents (decide the count yourself: fewer for small tasks, 4–8 in parallel when work splits cleanly)",
                ["up to 4 helper agents", "no fixed cap"]
            ),
            (
                .unlimited,
                "helper agents (decide the parallel count yourself from how many genuinely independent parts the task has, with no fixed cap)",
                ["up to 4 helper agents", "up to 8 helper agents"]
            ),
        ]
        for (tier, expectedPhrase, forbiddenTierPhrases) in tierPolicies {
            var launch = HydraLaunch(headsProvider: .codex)
            launch.concurrencyTier = tier
            launch.maxHeads = tier.maxConcurrentHeads
            let policy = HydraPrompts.v2Policy(launch)
            try require(
                policy.contains(expectedPhrase),
                "v2Policy(\(tier)) missing expected concurrency guidance: \(expectedPhrase)"
            )
            for other in forbiddenTierPhrases {
                try require(!policy.contains(other), "v2Policy(\(tier)) must not contain \(other)")
            }
            let lowered = policy.lowercased()
            for forbidden in forbiddenAutoMergePhrases {
                try require(
                    !lowered.contains(forbidden),
                    "v2Policy(\(tier)) must not contain removed auto-commit/merge phrase: \(forbidden)"
                )
            }
        }

        print("PASS Case B: HydraConcurrencyTier migration, stricter ordering, uncapped hasRoom, and v2Policy checks")
    }
}
'''


def run_case_b(compiler: str, sdk: str, arch: str, temp_dir: Path) -> None:
    for path in HYDRA_B_SOURCES:
        if not path.is_file():
            fail(f"Case B missing required source: {path.relative_to(ROOT)}")

    case_dir = temp_dir / "case-b"
    home_dir = case_dir / "home"
    tmp_dir = case_dir / "tmp"
    home_dir.mkdir(parents=True, mode=0o700)
    tmp_dir.mkdir(parents=True, mode=0o700)

    shims_swift = case_dir / "CaseBShims.swift"
    main_swift = case_dir / "CaseBMain.swift"
    binary = case_dir / "hydra-concurrency-checks"
    shims_swift.write_text(CASE_B_SHIMS_SWIFT, encoding="utf-8")
    main_swift.write_text(CASE_B_MAIN_SWIFT, encoding="utf-8")

    compile_swift6(
        compiler,
        sdk,
        arch,
        temp_dir,
        "SettingsOverhaulCaseB",
        [*HYDRA_B_SOURCES, shims_swift, main_swift],
        binary,
        "Case B",
    )

    run_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(tmp_dir) + "/",
        "LANG": "en_US.UTF-8",
    }
    ran = subprocess.run([str(binary)], cwd=case_dir, env=run_env, capture_output=True, text=True, timeout=60)
    if ran.stdout:
        print(ran.stdout, end="")
    if ran.returncode != 0:
        detail = (ran.stderr or ran.stdout).strip()
        fail(f"Case B binary failed (exit {ran.returncode}):\n{detail[-4000:]}")


# ---------------------------------------------------------------------------
# Case C: Settings & design-contract static assertions (with negative controls)
# ---------------------------------------------------------------------------

def check_chrome_tokens_and_section(chrome_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(chrome_text, mask_strings=False)
    masked = mask_swift_comments_and_strings(chrome_text, mask_strings=True)

    if not re.search(r"\bstatic\s+let\s+pageSectionSpacing\s*:\s*CGFloat\s*=\s*44(?:\.0)?\b", no_comments):
        failures.append("Chrome.swift: static let pageSectionSpacing: CGFloat must equal 44")
    if not re.search(r"\bstatic\s+let\s+pageSectionHeaderSpacing\s*:\s*CGFloat\s*=\s*14(?:\.0)?\b", no_comments):
        failures.append("Chrome.swift: static let pageSectionHeaderSpacing: CGFloat must equal 14")

    matches = list(re.finditer(r"^[ \t]*struct[ \t]+ChromeSection<[^>]+>:[ \t]*View\b", masked, re.MULTILINE))
    if len(matches) != 1:
        failures.append(f"Chrome.swift: expected 1 struct ChromeSection declaration, found {len(matches)}")
    else:
        open_idx = masked.find("{", matches[0].end())
        close_idx = find_matching_delim(masked, open_idx, "{", "}", "Chrome.swift ChromeSection") if open_idx >= 0 else -1
        section_code = no_comments[matches[0].start() : close_idx + 1] if close_idx >= 0 else ""
        if not re.search(r"\.font\(\s*\.ui\(\s*\.title3\s*,\s*weight:\s*\.semibold\s*\)\s*\)", section_code):
            failures.append("Chrome.swift: ChromeSection title must use .font(.ui(.title3, weight: .semibold))")
    return failures


def check_shortcut_section_header(shortcuts_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(shortcuts_text, mask_strings=False)
    masked = mask_swift_comments_and_strings(shortcuts_text, mask_strings=True)

    matches = list(
        re.finditer(r"^[ \t]*(?:private[ \t]+)?struct[ \t]+ShortcutSectionHeader<[^>]+>:[ \t]*View\b", masked, re.MULTILINE)
    )
    if len(matches) != 1:
        failures.append(f"ShortcutsSettingsPage.swift: expected 1 ShortcutSectionHeader declaration, found {len(matches)}")
    else:
        open_idx = masked.find("{", matches[0].end())
        close_idx = (
            find_matching_delim(masked, open_idx, "{", "}", "ShortcutsSettingsPage.swift ShortcutSectionHeader")
            if open_idx >= 0
            else -1
        )
        header_code = no_comments[matches[0].start() : close_idx + 1] if close_idx >= 0 else ""
        if not re.search(r"\.font\(\s*\.ui\(\s*\.title3\s*,\s*weight:\s*\.semibold\s*\)\s*\)", header_code):
            failures.append(
                "ShortcutsSettingsPage.swift: ShortcutSectionHeader title must use .font(.ui(.title3, weight: .semibold))"
            )
    return failures


def check_app_settings_surface(settings_text: str) -> list[str]:
    failures: list[str] = []
    masked = mask_swift_comments_and_strings(settings_text, mask_strings=True)

    for prop in RETIRED_APP_SETTINGS_PROPERTIES:
        if re.search(r"\b(?:var|let)\s+" + re.escape(prop) + r"\b", masked):
            failures.append(f"AppSettings.swift: retired property {prop!r} must not be declared")

    if not re.search(r"\bvar\s+hydraConcurrencyTier\s*:\s*HydraConcurrencyTier\b", masked):
        failures.append("AppSettings.swift: missing var hydraConcurrencyTier: HydraConcurrencyTier")
    if not re.search(r"\bfunc\s+resolvedMaxConcurrentHeads\s*\(", masked):
        failures.append("AppSettings.swift: missing func resolvedMaxConcurrentHeads(")
    return failures


def check_design_contract(contract_text: str) -> list[str]:
    failures: list[str] = []
    if "设置页功能板块之间的间距为 44pt" not in contract_text:
        failures.append("docs/design/CONTRACT.md: must record '设置页功能板块之间的间距为 44pt'")
    if "设置页功能板块之间的间距为 36pt" in contract_text:
        failures.append("docs/design/CONTRACT.md: still contains retired 36pt section spacing")
    return failures


def check_settings_pages_hygiene() -> list[str]:
    failures: list[str] = []

    conv_text = read_required(CONVERSATION_PAGE)
    conv_no_comments = mask_swift_comments_and_strings(conv_text, mask_strings=False)
    conv_masked = mask_swift_comments_and_strings(conv_text, mask_strings=True)
    for retired in ("showReasoning", "showsWorkingCard"):
        if re.search(r"\b" + re.escape(retired) + r"\b", conv_masked):
            failures.append(f"ConversationSettingsPage.swift: must not reference retired {retired!r}")
    if "CodexVoicePreviewController" not in conv_masked:
        failures.append("ConversationSettingsPage.swift: must wire CodexVoicePreviewController for voice preview")
    if "0.159" in conv_no_comments:
        failures.append("ConversationSettingsPage.swift: Codex realtime voice description must not cite CLI version numbers")

    provider_sel_masked = mask_swift_comments_and_strings(read_required(PROVIDER_SELECTION), mask_strings=True)
    for retired in ("checksCLIUpdates", "showsProviderBinaryPaths"):
        if re.search(r"\b" + re.escape(retired) + r"\b", provider_sel_masked):
            failures.append(f"ProviderSelectionSection.swift: must not reference retired {retired!r}")

    hydra_page_masked = mask_swift_comments_and_strings(read_required(HYDRA_PAGE), mask_strings=True)
    for retired in ("hydraEnabled", "alphaChimeraEnabled", "isChimeraEnabled", "hydraAutoMerge"):
        if re.search(r"\b" + re.escape(retired) + r"\b", hydra_page_masked):
            failures.append(f"HydraSettingsPage.swift: must not reference retired {retired!r}")
    if "hydraConcurrencyTier" not in hydra_page_masked:
        failures.append("HydraSettingsPage.swift: must bind settings.hydraConcurrencyTier")

    combo_masked = mask_swift_comments_and_strings(read_required(COMBO_SECTION), mask_strings=True)
    for retired in ("hydraMaxHeads", "pair.maxHeads"):
        if retired in combo_masked:
            failures.append(f"ComboSettingsSection.swift: must not reference retired {retired!r}")
    if "pair.concurrencyTier" not in combo_masked or "hydraConcurrencyTier" not in combo_masked:
        failures.append("ComboSettingsSection.swift: must read pair.concurrencyTier and settings.hydraConcurrencyTier")

    return failures


def check_app_settings_binary_paths(settings_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(settings_text, mask_strings=False)
    masked = mask_swift_comments_and_strings(settings_text, mask_strings=True)

    if re.search(
        r'\bremoveObject\s*\(\s*forKey\s*:\s*(?:Key\.binaryPaths|"providerBinaryPaths")\s*\)',
        no_comments,
    ):
        failures.append("AppSettings.swift: must never remove Key.binaryPaths from UserDefaults")

    init_matches = list(re.finditer(r"^[ \t]*init\(\)(?=[ \t]*\{)", masked, re.MULTILINE))
    if len(init_matches) != 1:
        failures.append(f"AppSettings.swift: expected 1 init() declaration, found {len(init_matches)}")
    else:
        open_idx = masked.find("{", init_matches[0].end())
        close_idx = find_matching_delim(masked, open_idx, "{", "}", "AppSettings.swift init()") if open_idx >= 0 else -1
        init_code = no_comments[open_idx : close_idx + 1] if close_idx >= 0 else ""
        if not re.search(r"\bbinaryPaths\s*=\s*defaults\.dictionary\s*\(\s*forKey\s*:\s*Key\.binaryPaths\s*\)", init_code):
            failures.append("AppSettings.swift: init() must load binaryPaths from defaults for Key.binaryPaths")
        if re.search(r"\bbinaryPaths\s*=\s*\[\s*:\s*\]", init_code):
            failures.append("AppSettings.swift: init() must not clear binaryPaths outside capture runs")

    getter_matches = list(re.finditer(r"^[ \t]*func[ \t]+binaryPath\(", masked, re.MULTILINE))
    if len(getter_matches) != 1:
        failures.append(f"AppSettings.swift: expected 1 func binaryPath( declaration, found {len(getter_matches)}")
    else:
        close_paren = find_matching_delim(
            masked, getter_matches[0].end() - 1, "(", ")", "AppSettings.swift binaryPath signature"
        )
        open_idx = masked.find("{", close_paren + 1)
        close_idx = find_matching_delim(masked, open_idx, "{", "}", "AppSettings.swift binaryPath") if open_idx >= 0 else -1
        getter_code = no_comments[open_idx : close_idx + 1] if close_idx >= 0 else ""
        if re.search(r"\bCaptureRun\b", getter_code):
            failures.append("AppSettings.swift: binaryPath(for:) must return saved paths in normal runs, not only capture/replay")
        if not re.search(r"\bbinaryPaths\s*\[\s*provider\.rawValue\s*\]", getter_code):
            failures.append("AppSettings.swift: binaryPath(for:) must read binaryPaths[provider.rawValue]")

    prop_matches = list(re.finditer(r"^[ \t]*private\(set\)[ \t]+var[ \t]+binaryPaths\s*:", masked, re.MULTILINE))
    if len(prop_matches) != 1:
        failures.append(f"AppSettings.swift: expected 1 binaryPaths property declaration, found {len(prop_matches)}")
    else:
        open_idx = masked.find("{", prop_matches[0].end())
        close_idx = find_matching_delim(masked, open_idx, "{", "}", "AppSettings.swift binaryPaths") if open_idx >= 0 else -1
        prop_code = no_comments[open_idx : close_idx + 1] if close_idx >= 0 else ""
        if not re.search(r"\bguard\s+CaptureRun\.isControlReplay\s*\|\|\s*CaptureRun\.isEnabled\b", prop_code):
            failures.append("AppSettings.swift: binaryPaths didSet must keep capture/replay persistence guard")

    return failures


def check_provider_registry_saved_fallback(registry_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(registry_text, mask_strings=False)
    masked = mask_swift_comments_and_strings(registry_text, mask_strings=True)

    matches = list(re.finditer(r"^[ \t]*func[ \t]+executable\(", masked, re.MULTILINE))
    if len(matches) != 1:
        failures.append(f"ProviderRegistry.swift: expected 1 func executable( declaration, found {len(matches)}")
        return failures
    close_paren = find_matching_delim(
        masked, matches[0].end() - 1, "(", ")", "ProviderRegistry.swift executable signature"
    )
    open_idx = masked.find("{", close_paren + 1)
    if open_idx < 0:
        failures.append("ProviderRegistry.swift: missing opening brace for executable(for:)")
        return failures
    close_idx = find_matching_delim(masked, open_idx, "{", "}", "ProviderRegistry.swift executable(for:)")
    body = no_comments[open_idx : close_idx + 1]

    if re.search(
        r"CaptureRun\.isControlReplay\s*\|\|\s*CaptureRun\.isEnabled\s*\)\s*\?\s*settings\.binaryPath\(",
        body,
    ):
        failures.append(
            "ProviderRegistry.swift: executable(for:) must read settings.binaryPath(for: provider) for normal-run fallback"
        )
    if not re.search(r"\bsettings\.binaryPath\s*\(\s*for\s*:\s*provider\s*\)", body):
        failures.append("ProviderRegistry.swift: executable(for:) missing settings.binaryPath(for: provider)")

    fallback_matches = list(re.finditer(r"\bSelf\.fallbackExecutables\s*\(\s*for\s*:\s*provider\s*\)", body))
    if not fallback_matches:
        failures.append("ProviderRegistry.swift: executable(for:) missing Self.fallbackExecutables(for: provider)")
        return failures
    tail = body[fallback_matches[-1].end() :]
    exec_checks = re.findall(r"\bFileManager\.default\.isExecutableFile\s*\(\s*atPath\s*:", tail)
    if len(exec_checks) < 2:
        failures.append(
            "ProviderRegistry.swift: executable(for:) must fall back to saved path with FileManager.default.isExecutableFile(atPath:) after fallbackExecutables"
        )
    return failures


def check_app_model_apply_pair(app_model_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(app_model_text, mask_strings=False)
    masked = mask_swift_comments_and_strings(app_model_text, mask_strings=True)

    matches = list(re.finditer(r"^[ \t]*(?:private[ \t]+)?func[ \t]+applyPair\(", masked, re.MULTILINE))
    if len(matches) != 1:
        failures.append(f"AppModel.swift: expected 1 func applyPair( declaration, found {len(matches)}")
        return failures
    close_paren = find_matching_delim(
        masked, matches[0].end() - 1, "(", ")", "AppModel.swift applyPair signature"
    )
    open_idx = masked.find("{", close_paren + 1)
    if open_idx < 0:
        failures.append("AppModel.swift: missing opening brace for applyPair")
        return failures
    close_idx = find_matching_delim(masked, open_idx, "{", "}", "AppModel.swift applyPair")
    body = no_comments[open_idx : close_idx + 1]

    if not re.search(r"\bthread\.hydraEnabled\s*=\s*settings\.hydraDefaultEnabled\b", body):
        failures.append("AppModel.swift: applyPair must set thread.hydraEnabled = settings.hydraDefaultEnabled")
    if re.search(r"\bthread\.hydraEnabled\s*=\s*true\b", body):
        failures.append("AppModel.swift: applyPair must not hardcode thread.hydraEnabled = true")
    return failures


def check_mcp_proxy_connection_limit(proxy_text: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(proxy_text, mask_strings=False)
    matches = list(
        re.finditer(
            r"\b(?:private\s+)?static\s+let\s+connectionLimit(?:\s*:\s*Int)?\s*=\s*([0-9][0-9_]*)\b",
            no_comments,
        )
    )
    if len(matches) != 1:
        failures.append(f"MCPProxy.swift: expected 1 static let connectionLimit integer literal, found {len(matches)}")
        return failures
    limit = int(matches[0].group(1).replace("_", ""))
    if limit < 1024:
        failures.append(f"MCPProxy.swift: connectionLimit must be at least 1024, found {limit}")
    return failures


def run_case_c_negative_controls(
    chrome_text: str,
    shortcuts_text: str,
    settings_text: str,
    contract_text: str,
    registry_text: str,
    app_model_text: str,
    proxy_text: str,
) -> None:
    def mutate_once(text: str, old: str, new: str, label: str) -> str:
        mutated = text.replace(old, new, 1)
        if mutated == text:
            fail(f"Case C negative control setup failed ({label}): missing {old!r}")
        return mutated

    def mutate_regex_once(text: str, pattern: str, replacement: str, label: str) -> str:
        mutated, count = re.subn(pattern, replacement, text, count=1)
        if count != 1 or mutated == text:
            fail(f"Case C negative control setup failed ({label}): pattern {pattern!r} did not match")
        return mutated

    if not check_chrome_tokens_and_section(
        mutate_once(chrome_text, "pageSectionSpacing: CGFloat = 44", "pageSectionSpacing: CGFloat = 36", "pageSectionSpacing")
    ):
        fail("Case C negative control failed: did not catch pageSectionSpacing regression")
    if not check_chrome_tokens_and_section(
        mutate_once(chrome_text, ".font(.ui(.title3, weight: .semibold))", ".font(.ui(.headline, weight: .semibold))", "ChromeSection font")
    ):
        fail("Case C negative control failed: did not catch ChromeSection title font regression")
    if not check_shortcut_section_header(
        mutate_once(shortcuts_text, ".font(.ui(.title3, weight: .semibold))", ".font(.ui(.headline, weight: .semibold))", "ShortcutSectionHeader font")
    ):
        fail("Case C negative control failed: did not catch ShortcutSectionHeader title font regression")
    if not check_app_settings_surface(settings_text + "\n    var showReasoning: Bool = false\n"):
        fail("Case C negative control failed: did not catch re-introduced AppSettings.showReasoning")
    if not check_design_contract(mutate_once(contract_text, "44pt", "36pt", "CONTRACT.md spacing")):
        fail("Case C negative control failed: did not catch stale CONTRACT.md spacing")
    if not check_app_settings_binary_paths(
        mutate_once(
            settings_text,
            "binaryPaths = defaults.dictionary(forKey: Key.binaryPaths) as? [String: String] ?? [:]",
            "if CaptureRun.isControlReplay || CaptureRun.isEnabled { binaryPaths = defaults.dictionary(forKey: Key.binaryPaths) as? [String: String] ?? [:] } else { defaults.removeObject(forKey: Key.binaryPaths); binaryPaths = [:] }",
            "AppSettings Key.binaryPaths removal",
        )
    ):
        fail("Case C negative control failed: did not catch AppSettings removing Key.binaryPaths outside capture runs")
    if not check_app_settings_binary_paths(
        mutate_once(
            settings_text,
            'binaryPaths[provider.rawValue] ?? ""',
            'guard CaptureRun.isControlReplay || CaptureRun.isEnabled else { return "" }\n        return binaryPaths[provider.rawValue] ?? ""',
            "AppSettings binaryPath capture guard",
        )
    ):
        fail("Case C negative control failed: did not catch AppSettings.binaryPath(for:) gating on CaptureRun")
    if not check_provider_registry_saved_fallback(
        mutate_once(
            registry_text,
            'let saved = settings.binaryPath(for: provider)\n        let custom = (CaptureRun.isControlReplay || CaptureRun.isEnabled) ? saved : ""',
            'let custom = (CaptureRun.isControlReplay || CaptureRun.isEnabled) ? settings.binaryPath(for: provider) : ""',
            "ProviderRegistry capture-gated binaryPath",
        )
    ):
        fail("Case C negative control failed: did not catch ProviderRegistry capture-gated binaryPath regression")
    if not check_provider_registry_saved_fallback(
        mutate_once(
            registry_text,
            "return FileManager.default.isExecutableFile(atPath: expanded) ? URL(fileURLWithPath: expanded) : nil",
            "return nil",
            "ProviderRegistry missing saved-path executable check",
        )
    ):
        fail("Case C negative control failed: did not catch ProviderRegistry dropping saved-path fallback executable check")
    if not check_app_model_apply_pair(
        mutate_regex_once(
            app_model_text,
            r"\bthread\.hydraEnabled\s*=\s*settings\.hydraDefaultEnabled\b",
            "thread.hydraEnabled = true",
            "AppModel applyPair hydraEnabled",
        )
    ):
        fail("Case C negative control failed: did not catch AppModel.applyPair forcing thread.hydraEnabled = true")
    if not check_mcp_proxy_connection_limit(
        mutate_regex_once(
            proxy_text,
            r"(\b(?:private\s+)?static\s+let\s+connectionLimit(?:\s*:\s*Int)?\s*=\s*)[0-9][0-9_]*",
            r"\g<1>128",
            "MCPProxy connectionLimit",
        )
    ):
        fail("Case C negative control failed: did not catch MCPProxy.connectionLimit regression to 128")


def run_case_c() -> None:
    chrome_text = read_required(CHROME_SWIFT)
    shortcuts_text = read_required(SHORTCUTS_PAGE)
    settings_text = read_required(APP_SETTINGS)
    contract_text = read_required(DESIGN_CONTRACT)
    registry_text = read_required(PROVIDER_REGISTRY)
    app_model_text = read_required(APP_MODEL)
    proxy_text = read_required(MCP_PROXY)

    failures: list[str] = []
    failures.extend(check_chrome_tokens_and_section(chrome_text))
    failures.extend(check_shortcut_section_header(shortcuts_text))
    failures.extend(check_app_settings_surface(settings_text))
    failures.extend(check_design_contract(contract_text))
    failures.extend(check_settings_pages_hygiene())
    failures.extend(check_app_settings_binary_paths(settings_text))
    failures.extend(check_provider_registry_saved_fallback(registry_text))
    failures.extend(check_app_model_apply_pair(app_model_text))
    failures.extend(check_mcp_proxy_connection_limit(proxy_text))

    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        raise SystemExit(1)

    run_case_c_negative_controls(
        chrome_text,
        shortcuts_text,
        settings_text,
        contract_text,
        registry_text,
        app_model_text,
        proxy_text,
    )
    print(
        "PASS Case C: Chrome spacing/title3 tokens, retired AppSettings removal, settings pages hygiene, "
        "CONTRACT.md 44pt sync, saved binaryPaths preservation, ProviderRegistry fallback, applyPair, and MCPProxy cap"
    )


# ---------------------------------------------------------------------------
# Case D: ProviderRegistry saved binaryPath fallback & override-first checks
# ---------------------------------------------------------------------------

CASE_D_MAIN_SWIFT = r'''
@main
struct ProviderExecutableFallbackChecks {
    @MainActor
    static func main() async {
        do {
            try run()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func run() throws {
        let args = CommandLine.arguments
        try require(args.count == 2, "usage: provider-executable-checks <workDir>")
        let workDir = URL(fileURLWithPath: args[1], isDirectory: true)

        @MainActor
        func makeFile(_ relativePath: String, permissions: Int) throws -> URL {
            let url = workDir.appendingPathComponent(relativePath)
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = Data("#!/bin/sh\nexit 0\n".utf8)
            try data.write(to: url)
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            return url
        }

        let pathBin = try makeFile("path-bin/codex", permissions: 0o700)
        let fallbackBin = try makeFile("fallback-bin/codex", permissions: 0o700)
        let savedExec = try makeFile("saved-exec/codex", permissions: 0o700)
        let savedNonExec = try makeFile("saved-nonexec/codex", permissions: 0o600)
        let savedMissing = workDir.appendingPathComponent("saved-missing/codex")

        let settings = StubProviderSettings()
        let probe = ProviderRegistryProbe(settings: settings)
        LoginEnvironment.homeDirectory = workDir.appendingPathComponent("empty-home").path

        // 1. Normal run: PATH discovery beats saved executable override.
        CaptureRun.isControlReplay = false
        CaptureRun.isEnabled = false
        LoginEnvironment.whichMap = ["codex": pathBin]
        ProviderRegistryProbe.stubFallbacks = [.codex: [fallbackBin]]
        settings.paths = [.codex: savedExec.path]
        let fromPath = probe.executable(for: .codex)
        try require(
            fromPath?.path == pathBin.path,
            "normal run must prefer PATH discovery over saved override, got \(String(describing: fromPath?.path))"
        )

        // 2. Normal run: built-in fallback directory beats saved executable override.
        LoginEnvironment.whichMap = [:]
        ProviderRegistryProbe.stubFallbacks = [.codex: [fallbackBin]]
        settings.paths = [.codex: savedExec.path]
        let fromBuiltinFallback = probe.executable(for: .codex)
        try require(
            fromBuiltinFallback?.path == fallbackBin.path,
            "normal run must prefer built-in fallback directories over saved override, got \(String(describing: fromBuiltinFallback?.path))"
        )

        // 3. Normal run: falls back to saved executable path only after discovery finds nothing.
        LoginEnvironment.whichMap = [:]
        ProviderRegistryProbe.stubFallbacks = [:]
        settings.paths = [.codex: savedExec.path]
        let fromSavedFallback = probe.executable(for: .codex)
        try require(
            fromSavedFallback?.path == savedExec.path,
            "normal run must fall back to saved executable path when discovery fails, got \(String(describing: fromSavedFallback?.path))"
        )

        // 4. Normal run: non-executable saved path is rejected.
        settings.paths = [.codex: savedNonExec.path]
        let rejectedNonExec = probe.executable(for: .codex)
        try require(
            rejectedNonExec == nil,
            "normal run must ignore non-executable saved path, got \(String(describing: rejectedNonExec?.path))"
        )

        // 5. Normal run: missing saved path is rejected.
        settings.paths = [.codex: savedMissing.path]
        let rejectedMissing = probe.executable(for: .codex)
        try require(
            rejectedMissing == nil,
            "normal run must ignore missing saved path, got \(String(describing: rejectedMissing?.path))"
        )

        // 6. Normal run: whitespace-only saved path returns nil.
        settings.paths = [.codex: "   "]
        let rejectedBlank = probe.executable(for: .codex)
        try require(
            rejectedBlank == nil,
            "normal run must return nil for blank saved path, got \(String(describing: rejectedBlank?.path))"
        )

        // 7. Capture run: override-first wins even when PATH has a binary.
        CaptureRun.isEnabled = true
        CaptureRun.isControlReplay = false
        LoginEnvironment.whichMap = ["codex": pathBin]
        ProviderRegistryProbe.stubFallbacks = [.codex: [fallbackBin]]
        settings.paths = [.codex: savedExec.path]
        let captureOverride = probe.executable(for: .codex)
        try require(
            captureOverride?.path == savedExec.path,
            "capture run must keep override-first behavior, got \(String(describing: captureOverride?.path))"
        )

        // 8. Capture run: non-executable override returns nil instead of falling back to built-in discovery.
        LoginEnvironment.whichMap = [:]
        ProviderRegistryProbe.stubFallbacks = [.codex: [fallbackBin]]
        settings.paths = [.codex: savedNonExec.path]
        let captureRejected = probe.executable(for: .codex)
        try require(
            captureRejected == nil,
            "capture run must not fall back to discovery when override is non-executable, got \(String(describing: captureRejected?.path))"
        )

        print("PASS Case D: ProviderRegistry saved binaryPath fallback & capture override-first checks")
    }
}
'''


def build_case_d_swift() -> str:
    registry_text = read_required(PROVIDER_REGISTRY)
    registry_masked = mask_swift_comments_and_strings(registry_text)
    executable_fn = extract_braced_declaration(
        registry_text,
        registry_masked,
        r"^[ \t]*func[ \t]+executable\(",
        "ProviderRegistry.swift executable(for:)",
    )

    return "\n\n".join([
        "import Darwin\nimport Foundation",
        (
            "struct CheckFailure: Error, CustomStringConvertible {\n"
            "    let description: String\n"
            "    init(_ message: String) { description = message }\n"
            "}\n\n"
            "func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {\n"
            "    if !condition() { throw CheckFailure(message()) }\n"
            "}"
        ),
        (
            "enum ProviderKind: String, Hashable, Sendable {\n"
            "    case codex\n"
            "    case zcode\n"
            "    case dsh\n"
            "    case commandcode\n"
            "    case tivanoCode\n\n"
            "    var isAPIKeyBased: Bool { self == .tivanoCode }\n\n"
            "    var executableName: String {\n"
            "        switch self {\n"
            '        case .codex: "codex"\n'
            '        case .zcode: "zcode"\n'
            '        case .dsh: "dsh"\n'
            '        case .commandcode: "command-code"\n'
            '        case .tivanoCode: ""\n'
            "        }\n"
            "    }\n"
            "}"
        ),
        (
            "@MainActor\n"
            "enum CaptureRun {\n"
            "    static var isControlReplay = false\n"
            "    static var isEnabled = false\n"
            "}"
        ),
        (
            "@MainActor\n"
            "enum ZCodeCLI {\n"
            "    static var validEntries: Set<String> = []\n"
            "    static func isValidEntry(_ entry: URL) -> Bool {\n"
            "        validEntries.contains(entry.path)\n"
            "    }\n"
            "}"
        ),
        (
            "@MainActor\n"
            "enum LoginEnvironment {\n"
            '    static var homeDirectory = "/nonexistent-home"\n'
            "    static var whichMap: [String: URL] = [:]\n\n"
            "    static func which(_ name: String) -> URL? {\n"
            "        if let mapped = whichMap[name] { return mapped }\n"
            '        if name.contains("/") {\n'
            "            let expanded = (name as NSString).expandingTildeInPath\n"
            "            return FileManager.default.isExecutableFile(atPath: expanded) ? URL(fileURLWithPath: expanded) : nil\n"
            "        }\n"
            "        return nil\n"
            "    }\n"
            "}"
        ),
        (
            "@MainActor\n"
            "final class StubProviderSettings {\n"
            "    var paths: [ProviderKind: String] = [:]\n"
            "    func binaryPath(for provider: ProviderKind) -> String {\n"
            '        paths[provider] ?? ""\n'
            "    }\n"
            "}"
        ),
        (
            "@MainActor\n"
            "final class ProviderRegistryProbe {\n"
            "    let settings: StubProviderSettings\n"
            "    static var stubFallbacks: [ProviderKind: [URL]] = [:]\n\n"
            "    init(settings: StubProviderSettings) {\n"
            "        self.settings = settings\n"
            "    }\n\n"
            "    private static func fallbackExecutables(for provider: ProviderKind) -> [URL] {\n"
            "        stubFallbacks[provider] ?? []\n"
            "    }\n\n"
            f"{executable_fn}\n"
            "}"
        ),
        CASE_D_MAIN_SWIFT,
    ]) + "\n"


def run_case_d(compiler: str, sdk: str, arch: str, temp_dir: Path) -> None:
    case_dir = temp_dir / "case-d"
    work_dir = case_dir / "work"
    home_dir = case_dir / "home"
    tmp_dir = case_dir / "tmp"
    work_dir.mkdir(parents=True, mode=0o700)
    home_dir.mkdir(parents=True, mode=0o700)
    tmp_dir.mkdir(parents=True, mode=0o700)

    source_swift = case_dir / "CaseDMain.swift"
    binary = case_dir / "provider-executable-checks"
    source_swift.write_text(build_case_d_swift(), encoding="utf-8")

    compile_swift6(
        compiler,
        sdk,
        arch,
        temp_dir,
        "SettingsOverhaulCaseD",
        [source_swift],
        binary,
        "Case D",
    )

    run_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home_dir),
        "TMPDIR": str(tmp_dir) + "/",
        "LANG": "en_US.UTF-8",
    }
    ran = subprocess.run(
        [str(binary), str(work_dir)],
        cwd=case_dir,
        env=run_env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if ran.stdout:
        print(ran.stdout, end="")
    if ran.returncode != 0:
        detail = (ran.stderr or ran.stdout).strip()
        fail(f"Case D binary failed (exit {ran.returncode}):\n{detail[-4000:]}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    run_case_c()
    compiler, sdk, arch = locate_swift_toolchain()
    with tempfile.TemporaryDirectory(prefix="tivano-settings-ux-overhaul-") as temp:
        temp_dir = Path(temp).resolve()
        run_case_a(compiler, sdk, arch, temp_dir)
        run_case_b(compiler, sdk, arch, temp_dir)
        run_case_d(compiler, sdk, arch, temp_dir)

    print("OK: settings_ux_overhaul_checks passed (Cases A, B, C, D)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
