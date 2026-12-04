#!/usr/bin/env python3
"""Offline guard: ACP probe MCP suppression, boolean fast config option, and DSH settings copy.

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
    "Tivano/Core/Support/StdioFramer.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/StoragePaths.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Models/BYOKConfig.swift",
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
    "Tivano/Core/Support/Shell.swift": ("ShellCommandKind",),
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
    static func acpServers(allowsHTTP: Bool) -> (servers: JSONValue, skipped: [String]) {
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

    func receive(_ event: ProviderEvent) {
        switch event {
        case .notice(let notice):
            notices.append(notice.message)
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
            fastMode: Bool = false
        ) -> (ACPSession, Recorder) {
            var configuration = SessionConfiguration(
                provider: provider,
                executable: peer,
                workingDirectory: root,
                environment: environment,
                runtimeMode: .supervised,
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
            wire_file = case_dir / "wire.jsonl"
            if not wire_file.is_file():
                fail(f"[{case_name}] fake ACP peer recorded no wire.jsonl")
            wire = [json.loads(line) for line in wire_file.read_text(encoding="utf-8").splitlines() if line.strip()]
            verify_wire(case_name, wire)

    print(
        f"PASS: all {len(CASES)} ACP session fix checks passed "
        "(probe MCP suppression, boolean/select fast config option, and DSH settings copy)."
    )


def main() -> int:
    check_sources()
    check_behaviour()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
