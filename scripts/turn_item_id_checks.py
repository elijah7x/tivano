#!/usr/bin/env python3
"""Offline guard for turn-scoped provider item ID resolution.

Compiles `Tivano/Core/Support/TurnItemIDResolver.swift` directly with `xcrun swiftc`
and runs a Swift harness covering:
- non-colliding IDs pass through unchanged;
- cross-turn collisions allocate a turn-scoped alias and reuse it for later deltas,
  completions and `mappedID(for:)` without touching the prior turn's entry;
- same-turn dual `toolStarted` on an in-flight running tool keeps its ID;
- same-turn `toolStarted` after the previous tool with the same raw ID finished allocates
  a fresh distinct alias;
- out-of-turn (`activeTurnID == nil`) updates on a running tool keep its ID, while an
  out-of-turn delta on a completed row allocates a fresh nonce alias;
- `reset()` clears aliases between turns;
- repeated collisions append `-2`, `-3` cleanly.

Also checks source invariants: `ThreadRuntime.swift` routes every provider item event through
`TurnItemIDResolver` / `resolveProviderItemID` and resets the resolver on turn lifecycle
boundaries, and provider files keep their scoped ID helpers.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(os.environ.get("TIVANO_CHECK_ROOT") or Path(__file__).resolve().parents[1]).resolve()
RESOLVER = ROOT / "Tivano/Core/Support/TurnItemIDResolver.swift"
RUNTIME = ROOT / "Tivano/App/Runtime/ThreadRuntime.swift"
RUNTIME_TURN_IDS = ROOT / "Tivano/App/Runtime/ThreadRuntime+TurnItemIDs.swift"
ACP = ROOT / "Tivano/Services/Providers/ACPSession.swift"
COPILOT = ROOT / "Tivano/Services/Providers/CopilotSession.swift"
CLAUDE = ROOT / "Tivano/Services/Providers/ClaudeSession.swift"
OMP = ROOT / "Tivano/Services/Providers/OmpSession.swift"

HARNESS_SWIFT = r'''import Foundation
import Darwin

struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message: message) }
}

func scopedBase(_ rawID: String, turnID: UUID) -> String {
    "\(rawID)#\(String(turnID.uuidString.prefix(8)).lowercased())"
}

@main struct Harness {
    static func main() throws {
        do {
            // 1. Even when older turns are unloaded (partial history load: existing returns nil),
            //    every active-turn provider ID is unconditionally turn-scoped so loading older
            //    turns from disk later can never collide in entryIndex or itemPositions.
            var resolver = TurnItemIDResolver()
            let turnA = UUID()
            let turnB = UUID()
            let turnAScoped = resolver.resolve("message-step-552", activeTurnID: turnA) { _ in nil }
            try require(
                turnAScoped == scopedBase("message-step-552", turnID: turnA),
                "Active-turn ID must be unconditionally turn-scoped even with unloaded history, got \(turnAScoped)"
            )
            try require(
                resolver.mappedID(for: "message-step-552") == turnAScoped,
                "mappedID(for:) must expose turn-scoped ID \(turnAScoped)"
            )
            resolver.reset()
            let turnBUnloaded = resolver.resolve("message-step-552", activeTurnID: turnB) { _ in nil }
            try require(
                turnBUnloaded == scopedBase("message-step-552", turnID: turnB) && turnBUnloaded != turnAScoped,
                "Subsequent turn with unloaded history must produce a distinct turn-scoped ID, got \(turnBUnloaded)"
            )
            resolver.reset()

            // 2. Cross-turn collision with an in-memory historical turn allocates a turn-scoped alias and reuses it.
            var store: [String: TurnItemIDResolver.ExistingEntryInfo] = [
                "message-step-257": .init(turnID: turnA, isRunningTool: false),
            ]
            let crossAlias = resolver.resolve("message-step-257", activeTurnID: turnB) { store[$0] }
            try require(
                crossAlias != "message-step-257",
                "Cross-turn collision must allocate an alias, got \(crossAlias)"
            )
            try require(
                crossAlias == scopedBase("message-step-257", turnID: turnB),
                "Cross-turn alias must be scoped to the active turn, got \(crossAlias)"
            )
            try require(
                store["message-step-257"]?.turnID == turnA,
                "Cross-turn resolution must leave the prior turn's entry untouched"
            )
            store[crossAlias] = .init(turnID: turnB, isRunningTool: false)
            let deltaAgain = resolver.resolve("message-step-257", activeTurnID: turnB) { store[$0] }
            let completionAgain = resolver.resolve("message-step-257", activeTurnID: turnB) { store[$0] }
            try require(
                deltaAgain == crossAlias && completionAgain == crossAlias,
                "Subsequent deltas/completions must reuse alias \(crossAlias), got \(deltaAgain) and \(completionAgain)"
            )
            try require(
                resolver.mappedID(for: "message-step-257") == crossAlias,
                "mappedID(for:) must return alias \(crossAlias), got \(resolver.mappedID(for: "message-step-257"))"
            )

            // 3. Same-turn dual toolStarted on an in-flight running tool keeps its ID (both fresh-scoped and pre-existing).
            var runningStart = TurnItemIDResolver()
            let turnC = UUID()
            var storeC: [String: TurnItemIDResolver.ExistingEntryInfo] = [:]
            let firstStarted = runningStart.resolve(
                "call-1", activeTurnID: turnC, isFreshToolStart: true
            ) { storeC[$0] }
            storeC[firstStarted] = .init(turnID: turnC, isRunningTool: true)
            let secondStarted = runningStart.resolve(
                "call-1", activeTurnID: turnC, isFreshToolStart: true
            ) { storeC[$0] }
            try require(
                firstStarted == scopedBase("call-1", turnID: turnC) && secondStarted == firstStarted,
                "Same-turn dual toolStarted on a running tool must keep its scoped ID, got \(firstStarted), \(secondStarted)"
            )
            try require(
                runningStart.mappedID(for: "call-1") == firstStarted,
                "Running tool mappedID must match its scoped ID"
            )

            // 4. Same-turn toolStarted after prior tool finished allocates a fresh alias (-2).
            var finishedStart = TurnItemIDResolver()
            let turnD = UUID()
            var storeD: [String: TurnItemIDResolver.ExistingEntryInfo] = [:]
            let round1 = finishedStart.resolve("call-1", activeTurnID: turnD, isFreshToolStart: true) { storeD[$0] }
            storeD[round1] = .init(turnID: turnD, isRunningTool: false)
            let freshAlias = finishedStart.resolve(
                "call-1", activeTurnID: turnD, isFreshToolStart: true
            ) { storeD[$0] }
            try require(
                freshAlias == scopedBase("call-1", turnID: turnD) + "-2" && freshAlias != round1,
                "Same-turn toolStarted after a finished tool must allocate a distinct alias, got \(freshAlias)"
            )
            storeD[freshAlias] = .init(turnID: turnD, isRunningTool: true)
            try require(
                finishedStart.resolve("call-1", activeTurnID: turnD) { storeD[$0] } == freshAlias,
                "Later updates for the recycled raw call-1 must resolve to fresh alias \(freshAlias)"
            )

            // 4b. Two consecutive toolStarted calls already in completed status allocate distinct rows.
            var directCompleted = TurnItemIDResolver()
            let turnD2 = UUID()
            var storeD2: [String: TurnItemIDResolver.ExistingEntryInfo] = [:]
            let done1 = directCompleted.resolve("call-done", activeTurnID: turnD2, isFreshToolStart: true) { storeD2[$0] }
            storeD2[done1] = .init(turnID: turnD2, isRunningTool: false)
            let done2 = directCompleted.resolve("call-done", activeTurnID: turnD2, isFreshToolStart: true) { storeD2[$0] }
            try require(
                done1 == scopedBase("call-done", turnID: turnD2)
                    && done2 == scopedBase("call-done", turnID: turnD2) + "-2",
                "Two direct-completed toolStarted calls with same ID must get distinct rows, got \(done1), \(done2)"
            )

            // 5. Out-of-turn running update keeps ID; out-of-turn non-running delta allocates unique launch-scoped nonce alias.
            var outOfTurn = TurnItemIDResolver()
            let turnE = UUID()
            let storeRunning: [String: TurnItemIDResolver.ExistingEntryInfo] = [
                "call-2": .init(turnID: turnE, isRunningTool: true),
            ]
            let runningUpdate = outOfTurn.resolve("call-2", activeTurnID: nil) { storeRunning[$0] }
            try require(
                runningUpdate == "call-2",
                "Out-of-turn update on a running tool must keep call-2, got \(runningUpdate)"
            )
            let storeCompleted: [String: TurnItemIDResolver.ExistingEntryInfo] = [
                "message-step-257": .init(turnID: turnE, isRunningTool: false),
                "call-3": .init(turnID: turnE, isRunningTool: false),
            ]
            let nonceAlias = outOfTurn.resolve("message-step-257", activeTurnID: nil) { storeCompleted[$0] }
            try require(
                nonceAlias.hasPrefix("message-step-257#c1-"),
                "Out-of-turn delta on a completed row must allocate launch-scoped nonce alias, got \(nonceAlias)"
            )
            try require(
                outOfTurn.mappedID(for: "message-step-257") == nonceAlias,
                "Out-of-turn nonce alias must be exposed through mappedID(for:)"
            )
            let secondNonce = outOfTurn.resolve("call-3", activeTurnID: nil) { storeCompleted[$0] }
            try require(
                secondNonce.hasPrefix("call-3#c2-") && secondNonce != nonceAlias,
                "Next out-of-turn collision must allocate distinct nonce alias, got \(secondNonce)"
            )

            // 6. reset() clears aliases between turns.
            outOfTurn.reset()
            try require(
                outOfTurn.mappedID(for: "message-step-257") == "message-step-257",
                "reset() must clear the message-step-257 alias"
            )
            try require(
                outOfTurn.mappedID(for: "call-3") == "call-3",
                "reset() must clear the call-3 alias"
            )
            let postResetIdle = outOfTurn.resolve("message-step-257", activeTurnID: nil) { _ in nil }
            try require(
                postResetIdle.hasPrefix("message-step-257#c3-"),
                "After reset(), an idle non-running delta still gets a fresh nonce to avoid unloaded history collisions, got \(postResetIdle)"
            )
            resolver.reset()
            try require(
                resolver.mappedID(for: "message-step-257") == "message-step-257",
                "reset() must clear cross-turn aliases"
            )

            // 7. Repeated collisions append -2, -3 cleanly.
            // 7a. Pre-occupied base and base-2 reserve base-3.
            var preOccupied = TurnItemIDResolver()
            let turnF = UUID()
            let baseF = scopedBase("call-9", turnID: turnF)
            let storeF: [String: TurnItemIDResolver.ExistingEntryInfo] = [
                "call-9": .init(turnID: turnF, isRunningTool: false),
                baseF: .init(turnID: turnF, isRunningTool: false),
                baseF + "-2": .init(turnID: turnF, isRunningTool: false),
            ]
            let aliasF = preOccupied.resolve("call-9", activeTurnID: turnF, isFreshToolStart: true) { storeF[$0] }
            try require(
                aliasF == baseF + "-3",
                "Pre-occupied base and base-2 must allocate base-3 (\(baseF)-3), got \(aliasF)"
            )

            // 7b. Sequential recycled fresh starts append -2 then -3 and update mappedID.
            var sequential = TurnItemIDResolver()
            let turnG = UUID()
            let baseG = scopedBase("call-7", turnID: turnG)
            var storeG: [String: TurnItemIDResolver.ExistingEntryInfo] = [
                "call-7": .init(turnID: turnG, isRunningTool: false),
            ]
            let first = sequential.resolve("call-7", activeTurnID: turnG, isFreshToolStart: true) { storeG[$0] }
            try require(first == baseG, "First recycled fresh tool start must allocate \(baseG), got \(first)")
            storeG[first] = .init(turnID: turnG, isRunningTool: false)
            let second = sequential.resolve("call-7", activeTurnID: turnG, isFreshToolStart: true) { storeG[$0] }
            try require(
                second == baseG + "-2",
                "Second recycled fresh tool start must append -2, got \(second)"
            )
            try require(
                sequential.mappedID(for: "call-7") == second,
                "mappedID(for:) must follow the -2 alias, got \(sequential.mappedID(for: "call-7"))"
            )
            storeG[second] = .init(turnID: turnG, isRunningTool: false)
            let third = sequential.resolve("call-7", activeTurnID: turnG, isFreshToolStart: true) { storeG[$0] }
            try require(
                third == baseG + "-3",
                "Third recycled fresh tool start must append -3, got \(third)"
            )
            try require(
                sequential.mappedID(for: "call-7") == third,
                "mappedID(for:) must follow the -3 alias, got \(sequential.mappedID(for: "call-7"))"
            )
            try require(
                Set([first, second, third]).count == 3,
                "Repeated collision aliases must stay distinct, got \([first, second, third])"
            )

            print("PASS: TurnItemIDResolver ability checks passed")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }
}
'''


def read_text(path: Path) -> str:
    if not path.is_file():
        raise SystemExit(f"FAIL: {path.relative_to(ROOT)} is missing")
    return path.read_text(encoding="utf-8")


def swift_block(source: str, marker: str, label: str) -> str:
    start = source.find(marker)
    if start < 0:
        raise ValueError(f"missing {label!r}")
    opening = source.find("{", start)
    if opening < 0:
        raise ValueError(f"missing opening brace for {label!r}")
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise ValueError(f"unterminated declaration for {label!r}")


def event_case_block(source: str, case_name: str) -> str | None:
    marker = f"case .{case_name}"
    start = source.find(marker)
    if start < 0:
        return None
    end = source.find("\n        case .", start + len(marker))
    if end < 0:
        end = len(source)
    return source[start:end]


def require_marker(source: str, marker: str, label: str, failures: list[str]) -> None:
    if marker not in source:
        failures.append(f"{label}: missing {marker!r}")


def require_block_marker(source: str, marker: str, block_marker: str, marker_text: str, failures: list[str]) -> None:
    if marker not in source:
        failures.append(f"{marker_text}: missing {marker!r}")
        return
    try:
        body = swift_block(source, marker, marker_text)
    except ValueError as error:
        failures.append(f"{marker_text}: {error}")
        return
    if block_marker not in body:
        failures.append(f"{marker_text}: block missing {block_marker!r}")


def check_sources() -> None:
    failures: list[str] = []
    runtime = read_text(RUNTIME)
    runtime_turn_ids = read_text(RUNTIME_TURN_IDS)
    acp = read_text(ACP)
    copilot = read_text(COPILOT)
    claude = read_text(CLAUDE)
    omp = read_text(OMP)
    resolver_source = read_text(RESOLVER)

    require_marker(
        resolver_source,
        "struct TurnItemIDResolver: Sendable",
        "TurnItemIDResolver.swift",
        failures,
    )
    require_marker(
        resolver_source,
        "func mappedID(for rawID: String) -> String",
        "TurnItemIDResolver.swift",
        failures,
    )

    require_marker(
        runtime,
        "itemPositions.merge(document.itemPositions ?? [:]) { current, _ in current }",
        "ThreadRuntime.swift",
        failures,
    )
    require_marker(
        runtime,
        "if entryIndex[entry.id] == nil { entryIndex[entry.id] = entry }",
        "ThreadRuntime.swift",
        failures,
    )
    require_marker(
        runtime,
        "@ObservationIgnored var turnItemIDResolver = TurnItemIDResolver()",
        "ThreadRuntime.swift",
        failures,
    )
    require_marker(
        runtime_turn_ids,
        "func resolveProviderItemID(_ rawID: String, isFreshToolStart: Bool = false) -> String",
        "ThreadRuntime+TurnItemIDs.swift",
        failures,
    )
    require_block_marker(
        runtime_turn_ids,
        "func resolveProviderItemID(_ rawID: String, isFreshToolStart: Bool = false) -> String",
        "turnItemIDResolver.resolve(",
        "ThreadRuntime+TurnItemIDs.swift",
        failures,
    )
    require_marker(runtime_turn_ids, "activeTurnID: turnIDForNewRows", "ThreadRuntime+TurnItemIDs.swift", failures)
    require_marker(runtime_turn_ids, "TurnItemIDResolver.ExistingEntryInfo(", "ThreadRuntime+TurnItemIDs.swift", failures)
    require_marker(runtime_turn_ids, "isRunningTool = call.status == .running", "ThreadRuntime+TurnItemIDs.swift", failures)
    require_block_marker(
        runtime_turn_ids,
        "func resolveVoiceItemID(_ id: String) -> String",
        "if let existing = entryIndex[id], existing.item.turnID == turnIDForNewRows",
        "ThreadRuntime+TurnItemIDs.swift resolveVoiceItemID",
        failures,
    )

    event_expectations = (
        ("messageDelta", "queueDelta(resolveProviderItemID(id), .message, text)"),
        ("messageCompleted", "completeMessage(resolveProviderItemID(id), text: text)"),
        ("reasoningDelta", "queueDelta(resolveProviderItemID(id), .reasoning, text)"),
        ("reasoningCompleted", "completeReasoning(resolveProviderItemID(id), text: text)"),
        ("toolStarted", "resolveProviderItemID(id, isFreshToolStart: true)"),
        ("toolOutput", "queueDelta(resolveProviderItemID(id), .toolOutput, text)"),
        ("toolUpdated", "let resolvedID = resolveProviderItemID(id)"),
        ("planDelta", "queueDelta(resolveProviderItemID(id), .plan, text)"),
        ("planCompleted", "completePlan(resolveProviderItemID(id), markdown: markdown)"),
    )
    for case_name, expected in event_expectations:
        body = event_case_block(runtime, case_name)
        if body is None:
            failures.append(f"ThreadRuntime.swift: missing event case .{case_name}")
            continue
        if expected not in body:
            failures.append(f"ThreadRuntime.swift: case .{case_name} missing {expected!r}")

    require_block_marker(
        runtime,
        "func recordVoiceTranscript(itemID: String, role: VoiceRole, text: String)",
        "let entryID = resolveVoiceItemID(id)",
        "ThreadRuntime.swift recordVoiceTranscript",
        failures,
    )
    require_block_marker(
        runtime,
        "func resolve(_ request: ApprovalRequest, option: ApprovalRequest.Option)",
        "turnItemIDResolver.mappedID(for: itemID)",
        "ThreadRuntime.swift resolve(_:option:)",
        failures,
    )

    reset_count = runtime.count("turnItemIDResolver.reset()")
    if reset_count < 8:
        failures.append(
            f"ThreadRuntime.swift: expected at least 8 turnItemIDResolver.reset() calls on turn lifecycle boundaries, found {reset_count}"
        )
    if not re.search(r"currentTurnID\s*=\s*turn\.id\s*\n\s*turnItemIDResolver\.reset\(\)", runtime):
        failures.append("ThreadRuntime.swift: opening a turn must reset turnItemIDResolver right after currentTurnID = turn.id")
    if not re.search(r"closingTurnID\s*=\s*nil\s*\n\s*turnItemIDResolver\.reset\(\)", runtime):
        failures.append("ThreadRuntime.swift: finalizing a turn must reset turnItemIDResolver when clearing closingTurnID")

    # Provider-scoped ID helpers.
    require_marker(
        acp,
        "private let instanceID = String(UUID().uuidString.prefix(8))",
        "ACPSession.swift",
        failures,
    )
    require_marker(acp, "private var promptSequence = 0", "ACPSession.swift", failures)
    require_marker(acp, "promptSequence += 1", "ACPSession.swift", failures)
    require_block_marker(
        acp,
        "private func scopedMessageID(from rawMessageID: String) -> String",
        '"message-\\(instanceID)-\\(promptSequence)-\\(rawMessageID)"',
        "ACPSession.swift scopedMessageID",
        failures,
    )
    require_marker(
        acp,
        'update["messageId"]?.string.map { scopedMessageID(from: $0) }',
        "ACPSession.swift",
        failures,
    )
    require_marker(acp, "private func clearToolCache(for id: String)", "ACPSession.swift", failures)
    require_marker(acp, "clearToolCache(for: id)", "ACPSession.swift", failures)

    require_marker(
        copilot,
        "private let launchID = String(UUID().uuidString.prefix(8))",
        "CopilotSession.swift",
        failures,
    )
    require_marker(copilot, "private var planSequence = 0", "CopilotSession.swift", failures)
    require_marker(copilot, "planSequence += 1", "CopilotSession.swift", failures)
    require_marker(
        copilot,
        'let key = "plan-\\(launchID)-\\(planSequence)-\\(id.key)"',
        "CopilotSession.swift",
        failures,
    )

    require_marker(claude, "private struct StreamState {", "ClaudeSession.swift", failures)
    require_marker(claude, "var currentMessageID: String?", "ClaudeSession.swift", failures)
    require_marker(claude, "var blockIDs: [Int: String] = [:]", "ClaudeSession.swift", failures)
    require_marker(claude, 'let id = "\\(messageID)-\\(index)"', "ClaudeSession.swift", failures)
    require_marker(claude, 'stream.openText[messageID]?.isEmpty == false', "ClaudeSession.swift", failures)
    require_marker(claude, 'stream.openThinking[messageID]?.isEmpty == false', "ClaudeSession.swift", failures)
    require_marker(claude, "let generated = UUID().uuidString", "ClaudeSession.swift", failures)
    require_marker(claude, "stream.currentMessageID = generated", "ClaudeSession.swift", failures)

    require_marker(omp, 'let id = "tivano-turn-\\(turnNumber)"', "OmpSession.swift", failures)
    require_marker(omp, '"id": .string(id), "message": .string(text)', "OmpSession.swift", failures)
    require_marker(
        omp,
        'let id = "\\(launchID)-c-\\(turnCounter)-\\(commandOutputCounter)"',
        "OmpSession.swift",
        failures,
    )
    require_marker(omp, "self.promptID = promptID", "OmpSession.swift", failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        raise SystemExit(1)


def check_behaviour() -> None:
    if sys.platform != "darwin":
        raise SystemExit("FAIL: macOS with Xcode Swift compiler required")
    try:
        compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(
            ["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"FAIL: failed to locate Xcode swiftc/SDK via xcrun: {error}")
    arch = platform.machine() or "arm64"

    with tempfile.TemporaryDirectory(prefix="tivano-turn-item-id-") as temp:
        temp_dir = Path(temp).resolve()
        kit_dir = temp_dir / "kit"
        cache_dir = temp_dir / "cache"
        compile_home = temp_dir / "compile-home"
        compile_tmp = temp_dir / "compile-tmp"
        run_dir = temp_dir / "run"
        run_home = run_dir / "home"
        run_tmp = run_dir / "tmp"
        for directory in (kit_dir, cache_dir, compile_home, compile_tmp, run_dir, run_home, run_tmp):
            directory.mkdir(parents=True, exist_ok=True)

        harness = kit_dir / "Harness.swift"
        binary = kit_dir / "turn-item-id-checks"
        harness.write_text(HARNESS_SWIFT, encoding="utf-8")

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
                "-swift-version", "5",
                "-parse-as-library",
                "-target", f"{arch}-apple-macos15.0",
                "-sdk", sdk,
                "-module-name", "TurnItemIDChecks",
                "-module-cache-path", str(cache_dir),
                "-o", str(binary),
                str(RESOLVER),
                str(harness),
            ],
            env=compile_env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()[-4000:]
            raise SystemExit(f"FAIL: TurnItemIDResolver harness failed to compile:\n{detail}")

        run_env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(run_home),
            "TMPDIR": str(run_tmp) + "/",
            "LANG": "en_US.UTF-8",
        }
        run = subprocess.run(
            [str(binary)],
            cwd=str(run_dir),
            env=run_env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            raise SystemExit(f"FAIL: TurnItemIDResolver harness exited {run.returncode}:\n{detail}")
        print(run.stdout.strip())


def main() -> int:
    check_sources()
    check_behaviour()
    print("PASS: turn-scoped item ID source invariants and TurnItemIDResolver checks passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
