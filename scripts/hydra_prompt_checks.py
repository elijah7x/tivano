#!/usr/bin/env python3
"""Offline checks for hoisted Hydra opener regexes, short per-message Chimera
delegation requests, Chimera report-note fencing, and Codex ordinary-thread copy.

Compiles the real Hydra/Chimera prompt Swift sources directly with
`xcrun swiftc -swift-version 6 -parse-as-library` inside a temporary directory;
no App launch, network, Keychain, or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

HYDRA_SOURCE = ROOT / "Tivano/Core/Models/Hydra.swift"
OTHER_SWIFT_SOURCES = (
    ROOT / "Tivano/Core/Models/Hydra2.swift",
    ROOT / "Tivano/Core/Models/HydraPrompts+V2.swift",
    ROOT / "Tivano/Core/Models/HydraDelegationStream.swift",
    ROOT / "Tivano/Core/Models/Chimera.swift",
    ROOT / "Tivano/Core/Support/Coding.swift",
    ROOT / "Tivano/Core/Support/JSONValue.swift",
    ROOT / "Tivano/Core/Support/Formatting.swift",
)
HYDRA_BUTTON_SOURCE = ROOT / "Tivano/App/Views/Chat/HydraButton.swift"
RUNTIME_SOURCE = ROOT / "Tivano/App/Runtime/ThreadRuntime.swift"
CODEX_SOURCE = ROOT / "Tivano/Services/Providers/CodexSession.swift"

ALL_REQUIRED_FILES = (
    HYDRA_SOURCE,
    *OTHER_SWIFT_SOURCES,
    HYDRA_BUTTON_SOURCE,
    RUNTIME_SOURCE,
    CODEX_SOURCE,
)

HYDRA_TEST_ACCESSOR_SWIFT = r'''
extension HydraPrompts {
    static func testDelegationOpener(in text: String) -> Range<String.Index>? {
        delegationOpener(in: text)
    }
}
'''

SHIMS_SWIFT = r'''import Foundation

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex
    case claude
    case grok
    case pi
    case antigravity

    init?(storedValue raw: String) { self.init(rawValue: raw) }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .grok: "Grok"
        case .pi: "Pi"
        case .antigravity: "Antigravity"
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

struct HydraMergeRecord: Codable, Hashable, Sendable {
    enum Outcome: String, Codable, Sendable { case merged, failed, stray, held, settled }
    var at: Date
    var outcome: Outcome
    var project: String?
    var label: String?
    var url: URL?
    var files: Int
    var detail: String?
    var retryable: Bool? = nil
}

enum TextCleanup {
    static func singleLine(_ text: String, limit: Int = 120) -> String { text }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
'''

CHECKS_MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

func testHydraDelegationRequests() throws {
    let expected: [(HydraTilt, String)] = [
        (
            .restrained,
            "[Hydra 2, restrained] Before you start, decide which parts go to heads: send heads only the parts that would crowd your context: audits, broad research, several parallel pieces. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .active,
            "[Hydra 2, proactive] Before you start, decide which parts go to heads: send heads any part you can brief that would take more than a few tool calls; keep short work and work you must judge while reading. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .aggressive,
            "[Hydra 2, aggressive] Before you start, decide which parts go to heads: send heads nearly everything you can brief; keep only quick answers, one-step edits and work you cannot brief. Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
        ),
    ]
    try require(HydraTilt.allCases.count == expected.count, "HydraTilt case count changed; update expected Hydra delegation requests")
    for (tilt, want) in expected {
        var launch = HydraLaunch(headsProvider: .codex)
        launch.tilt = tilt
        launch.isChimera = false
        let actual = HydraPrompts.v2DelegationRequest(launch)
        try require(
            actual == want,
            "Hydra v2DelegationRequest mismatch for \(tilt).\nExpected:\n\(want)\nActual:\n\(actual)"
        )
    }
    print("PASS Hydra v2DelegationRequest stays byte-identical across all tilts")
}

func testChimeraDelegationRequests() throws {
    let separator = "\n\n---\n\n"
    let expected: [(HydraTilt, String)] = [
        (
            .restrained,
            "[Chimera, restrained] Before you start, decide which parts go to heads: send heads only the parts that would crowd your context: audits, broad research, several parallel pieces. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .active,
            "[Chimera, proactive] Before you start, decide which parts go to heads: send heads any part you can brief that would take more than a few tool calls; keep short work and work you must judge while reading. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
        (
            .aggressive,
            "[Chimera, aggressive] Before you start, decide which parts go to heads: send heads nearly everything you can brief; keep only quick answers, one-step edits and work you cannot brief. Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        ),
    ]
    try require(HydraTilt.allCases.count == expected.count, "HydraTilt case count changed; update expected Chimera delegation requests")
    for (tilt, want) in expected {
        var launch = HydraLaunch(headsProvider: .codex)
        launch.tilt = tilt
        launch.isChimera = true
        launch.chimeraPresets = ["1. Scout: Fast codebase exploration, Haiku on Claude"]
        let actual = HydraPrompts.v2DelegationRequest(launch)
        let policy = ChimeraPrompts.policy(launch)

        try require(actual.hasPrefix("[Chimera, "), "Chimera v2DelegationRequest(\(tilt)) must start with [Chimera, ")
        try require(actual.hasSuffix(separator), "Chimera v2DelegationRequest(\(tilt)) must end with the standard separator")
        let body = String(actual.dropLast(separator.count))
        try require(!body.isEmpty && !body.contains("\n") && !body.contains("\r"), "Chimera v2DelegationRequest(\(tilt)) must be a single line before the separator")
        try require(!actual.contains(policy), "Chimera v2DelegationRequest(\(tilt)) must not repeat ChimeraPrompts.policy")
        try require(!actual.contains("This Chimera policy replaces"), "Chimera v2DelegationRequest(\(tilt)) must not contain Chimera policy footer")
        try require(!actual.contains("To delegate, end your reply"), "Chimera v2DelegationRequest(\(tilt)) must not contain delegation block instructions from policy")
        try require(!actual.contains("The user's sub-agent identities"), "Chimera v2DelegationRequest(\(tilt)) must not repeat Chimera preset list")
        try require(
            actual == want,
            "Chimera v2DelegationRequest mismatch for \(tilt).\nExpected:\n\(want)\nActual:\n\(actual)"
        )
    }
    print("PASS Chimera v2DelegationRequest is one line plus separator without policy text across all tilts")
}

func testReportNote() throws {
    let team = "Your heads on this request: Hank (done)."
    let merge = "Merge state: 1 file changed in this chat is not merged yet."

    let expectedDefault =
        "[Hydra] Your heads reported back below."
        + " Your heads on this request: Hank (done)."
        + " Merge state: 1 file changed in this chat is not merged yet."
        + " If the reports open up the next stage of the work, or a head failed, or a piece of the user's request is still undone, send heads out again for exactly that, with the same ```hydra block at the end of your reply; to rework the own part of a head of this request, prefer an entry with \"continue\": \"<head name>\" and the instruction in \"prompt\", which continues in its own session and copy."
        + " (2 rounds of heads remain for this request; plan to wrap up.)"
        + " (The last 2 rounds produced no file changes; one more round without file changes or lead edits/builds will close delegation for this request.)"
        + "\n\n---\n\n"

    let defaultNote = HydraPrompts.v2ReportNote(
        team: team,
        merge: merge,
        canDelegate: true,
        remainingRounds: 2,
        stalledByIdleRounds: false,
        nearIdleStall: true
    )
    try require(
        defaultNote == expectedDefault,
        "v2ReportNote default output changed.\nExpected:\n\(expectedDefault)\nActual:\n\(defaultNote)"
    )

    let expectedChimera = expectedDefault.replacingOccurrences(
        of: "with the same ```hydra block",
        with: "with the same ```chimera block"
    )
    let chimeraNote = HydraPrompts.v2ReportNote(
        team: team,
        merge: merge,
        canDelegate: true,
        remainingRounds: 2,
        stalledByIdleRounds: false,
        nearIdleStall: true,
        isChimera: true
    )
    try require(chimeraNote.contains("```chimera"), "v2ReportNote(isChimera: true) must name the ```chimera fence")
    try require(!chimeraNote.contains("```hydra"), "v2ReportNote(isChimera: true) must not name the ```hydra fence")
    try require(
        chimeraNote == expectedChimera,
        "v2ReportNote(isChimera: true) must change only the fence name.\nExpected:\n\(expectedChimera)\nActual:\n\(chimeraNote)"
    )

    let closedDefault = HydraPrompts.v2ReportNote(team: team, merge: nil, canDelegate: false, remainingRounds: 0, stalledByIdleRounds: true, nearIdleStall: false)
    let closedChimera = HydraPrompts.v2ReportNote(team: team, merge: nil, canDelegate: false, remainingRounds: 0, stalledByIdleRounds: true, nearIdleStall: false, isChimera: true)
    try require(closedChimera == closedDefault, "v2ReportNote(canDelegate: false) must stay unchanged when isChimera is true")

    print("PASS v2ReportNote keeps default text exact and switches only the fence name for Chimera")
}

struct OpenerSample {
    let label: String
    let text: String
    let hydraMatch: (offset: Int, matched: String)?
    let chimeraMatch: (offset: Int, matched: String)?
}

func assertOpener(_ sample: OpenerSample, acceptsChimera: Bool, expected: (offset: Int, matched: String)?) throws {
    HydraPrompts.acceptsChimeraFence = acceptsChimera
    let mode = acceptsChimera ? "acceptsChimeraFence=true" : "acceptsChimeraFence=false"
    let opener = HydraPrompts.testDelegationOpener(in: sample.text)
    let hasOpener = HydraPrompts.hasDelegationOpener(in: sample.text[...])

    if let expected {
        guard let opener else {
            throw CheckFailure("\(sample.label) (\(mode)): expected delegationOpener match \(expected.matched.debugDescription), got nil")
        }
        let actualOffset = sample.text.distance(from: sample.text.startIndex, to: opener.lowerBound)
        let actualMatched = String(sample.text[opener])
        try require(
            actualOffset == expected.offset && actualMatched == expected.matched,
            "\(sample.label) (\(mode)): expected offset \(expected.offset) matched \(expected.matched.debugDescription), got offset \(actualOffset) matched \(actualMatched.debugDescription)"
        )
        try require(hasOpener, "\(sample.label) (\(mode)): expected hasDelegationOpener == true")
    } else {
        if let opener {
            throw CheckFailure("\(sample.label) (\(mode)): expected delegationOpener == nil, got \(String(sample.text[opener]).debugDescription)")
        }
        try require(!hasOpener, "\(sample.label) (\(mode)): expected hasDelegationOpener == false")
    }
}

func testDelegationOpenerMatching() throws {
    let original = HydraPrompts.acceptsChimeraFence
    defer { HydraPrompts.acceptsChimeraFence = original }

    let samples: [OpenerSample] = [
        OpenerSample(
            label: "hydra fence at line start",
            text: "```hydra\n[{\"task\":\"t\",\"prompt\":\"p\"}]\n```\n",
            hydraMatch: (0, "```hydra\n"),
            chimeraMatch: (0, "```hydra\n")
        ),
        OpenerSample(
            label: "case-insensitive hydra-sent fence with spaces",
            text: "```  HYDRA-sent \n[]\n",
            hydraMatch: (0, "```  HYDRA-sent \n"),
            chimeraMatch: (0, "```  HYDRA-sent \n")
        ),
        // Unchanged from the per-call literals: a String keeps "\r\n" as one Character, which
        // `\r?\n` does not match, so a CRLF-terminated fence was never an opener.
        OpenerSample(
            label: "hydra-sent fence ending in CRLF",
            text: "```  HYDRA-sent \r\n[]\r\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "chimera fence at line start",
            text: "```chimera\n[{\"role\":\"Scout\",\"task\":\"t\",\"prompt\":\"p\"}]\n```\n",
            hydraMatch: nil,
            chimeraMatch: (0, "```chimera\n")
        ),
        OpenerSample(
            label: "indented hydra fence",
            text: "    ```hydra\n[]\n    ```\n",
            hydraMatch: (4, "```hydra\n"),
            chimeraMatch: (4, "```hydra\n")
        ),
        OpenerSample(
            label: "indented chimera fence",
            text: "\t```chimera\n[]\n",
            hydraMatch: nil,
            chimeraMatch: (1, "```chimera\n")
        ),
        OpenerSample(
            label: "hydra fence inline inside prose",
            text: "Send heads with a ```hydra block at the end of your reply.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "chimera fence inline inside prose",
            text: "Send heads with a ```chimera block at the end of your reply.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
        OpenerSample(
            label: "prose preceding unanchored hydra opener at end of line",
            text: "Prefix text ```hydra\n[]\n```\n",
            hydraMatch: (12, "```hydra\n"),
            chimeraMatch: (12, "```hydra\n")
        ),
        OpenerSample(
            label: "no fence",
            text: "Here is a normal reply with no delegation block at all.\n",
            hydraMatch: nil,
            chimeraMatch: nil
        ),
    ]

    for sample in samples {
        try assertOpener(sample, acceptsChimera: false, expected: sample.hydraMatch)
        try assertOpener(sample, acceptsChimera: true, expected: sample.chimeraMatch)
    }

    print("PASS delegationOpener(in:) and hasDelegationOpener(in:) match today's regex behavior")
}

@main
enum HydraPromptChecks {
    static func main() {
        do {
            try testHydraDelegationRequests()
            try testChimeraDelegationRequests()
            try testReportNote()
            try testDelegationOpenerMatching()
            print("OK: hydra prompt checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def function_body(text: str, marker: str) -> str | None:
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find("{", start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def call_expression(text: str, marker: str) -> str | None:
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find("(", start)
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        char = text[index]
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def all_call_expressions(text: str, marker: str) -> list[str]:
    calls: list[str] = []
    pos = 0
    while True:
        start = text.find(marker, pos)
        if start < 0:
            break
        expr = call_expression(text[start:], marker)
        if expr is None:
            break
        calls.append(expr)
        pos = start + len(expr)
    return calls


def strip_line_comments(code: str) -> str:
    return re.sub(r"//[^\n]*", "", code)


def contains_regex_literal(fn_text: str) -> bool:
    opening = fn_text.find("{")
    if opening < 0:
        return False
    body = strip_line_comments(fn_text[opening:])
    if "#/" in body or "Regex(" in body:
        return True
    return re.search(r"(?<!/)/(?![/*])[^\n/]+/", body) is not None


def check_static_markers(failures: list[str]) -> None:
    hydra_text = HYDRA_SOURCE.read_text(encoding="utf-8")
    prompts_enum = function_body(hydra_text, "enum HydraPrompts")
    if prompts_enum is None:
        failures.append("Tivano/Core/Models/Hydra.swift: missing marker 'enum HydraPrompts'")
    else:
        for label, marker in (
            ("delegationOpener(in:)", "private static func delegationOpener("),
            ("hasDelegationOpener(in:)", "static func hasDelegationOpener("),
        ):
            fn = function_body(prompts_enum, marker)
            if fn is None:
                failures.append(f"Tivano/Core/Models/Hydra.swift: missing marker {marker!r} for {label}")
            elif contains_regex_literal(fn):
                failures.append(f"Tivano/Core/Models/Hydra.swift: {label} must use hoisted regex constants, not a per-call regex literal")

        if "nonisolated(unsafe) private static let sentBlockOpener" not in prompts_enum:
            failures.append("Tivano/Core/Models/Hydra.swift: missing marker 'nonisolated(unsafe) private static let sentBlockOpener'")

        hoisted_hydra_re = re.compile(
            r"nonisolated\(unsafe\)\s+private\s+static\s+let\s+\w+\s*=\s*"
            + re.escape(r"#/```[ \t]*hydra(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()")
        )
        hoisted_chimera_re = re.compile(
            r"nonisolated\(unsafe\)\s+private\s+static\s+let\s+\w+\s*=\s*"
            + re.escape(r"#/```[ \t]*(?:hydra|chimera)(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()")
        )
        if hoisted_hydra_re.search(prompts_enum) is None:
            failures.append("Tivano/Core/Models/Hydra.swift: missing hoisted nonisolated(unsafe) private static let hydra opener regex")
        if hoisted_chimera_re.search(prompts_enum) is None:
            failures.append("Tivano/Core/Models/Hydra.swift: missing hoisted nonisolated(unsafe) private static let hydra-or-chimera opener regex")

    button_text = HYDRA_BUTTON_SOURCE.read_text(encoding="utf-8")
    for label, marker in (
        ("isLeadDelegating", "static func isLeadDelegating("),
        ("hasDelegationBlock", "private static func hasDelegationBlock("),
        ("hasDelegationBlockWhileStreaming", "private static func hasDelegationBlockWhileStreaming("),
    ):
        fn = function_body(button_text, marker)
        if fn is None:
            failures.append(f"Tivano/App/Views/Chat/HydraButton.swift: missing marker {marker!r} for {label}")
        elif contains_regex_literal(fn):
            failures.append(f"Tivano/App/Views/Chat/HydraButton.swift: {label} must not build a per-call regex literal")

    runtime_text = RUNTIME_SOURCE.read_text(encoding="utf-8")
    start_turn = function_body(runtime_text, "private func startTurn(")
    if start_turn is None:
        failures.append("Tivano/App/Runtime/ThreadRuntime.swift: missing marker 'private func startTurn('")
    else:
        report_note_calls = all_call_expressions(start_turn, "HydraPrompts.v2ReportNote(")
        if len(report_note_calls) < 2:
            failures.append(f"Tivano/App/Runtime/ThreadRuntime.swift: expected at least 2 HydraPrompts.v2ReportNote( calls in startTurn(), found {len(report_note_calls)}")
        for call in report_note_calls:
            if "isChimera: launch.isChimera" not in call:
                failures.append(f"Tivano/App/Runtime/ThreadRuntime.swift: startTurn() v2ReportNote call must pass isChimera: launch.isChimera: {call}")

    codex_text = CODEX_SOURCE.read_text(encoding="utf-8")
    codex_marker = "private static let ordinaryThreadInstructions ="
    if codex_marker not in codex_text:
        failures.append(f"Tivano/Services/Providers/CodexSession.swift: missing marker {codex_marker!r}")
    else:
        line_start = codex_text.index(codex_marker)
        line_end = codex_text.find("\n", line_start)
        line = codex_text[line_start:] if line_end < 0 else codex_text[line_start:line_end]
        if "with a hydra or chimera block" not in line:
            failures.append("Tivano/Services/Providers/CodexSession.swift: ordinaryThreadInstructions must say 'with a hydra or chimera block'")
        if "with a hydra block;" in line:
            failures.append("Tivano/Services/Providers/CodexSession.swift: ordinaryThreadInstructions still says 'with a hydra block;'")


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    with tempfile.TemporaryDirectory(prefix="tivano-hydra-prompt-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)

        hydra_copy_path = directory / "Hydra.swift"
        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "hydra-prompt-checks"

        hydra_copy_path.write_text(
            HYDRA_SOURCE.read_text(encoding="utf-8") + "\n" + HYDRA_TEST_ACCESSOR_SWIFT,
            encoding="utf-8",
        )
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-parse-as-library",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            str(hydra_copy_path),
            *[str(path) for path in OTHER_SWIFT_SOURCES],
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to invoke swiftc: {exc}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        try:
            run = subprocess.run(
                [str(binary)],
                cwd=directory,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute compiled hydra-prompt-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled hydra-prompt-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        print("FAIL: run without -O or PYTHONOPTIMIZE; assertions must remain enabled", file=sys.stderr)
        return 1

    failures: list[str] = []
    missing = [path for path in ALL_REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    check_static_markers(failures)
    run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
