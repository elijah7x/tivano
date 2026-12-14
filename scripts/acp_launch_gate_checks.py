#!/usr/bin/env python3
"""Offline guard for per-provider ACP launch gating (`ACPCapabilities.launchSpacing` and `ACPLaunchGates`).

Verifies:
- Source guards: `ACPSession.swift` no longer declares a global static `launchGate` and instead
  calls `ACPLaunchGates.wait(for: configuration.provider)` before starting `StdioProcess`, while
  `ACPCapabilities.swift` defines `launchSpacing` and `ACPLaunchGates`.
- Compiled Swift behavioural checks against production `ACPCapabilities.swift`, `Provider.swift`,
  `JSONValue.swift`, and `enum CommandCodeACP` extracted verbatim from `ACPSession+CommandCode.swift`:
  - `ProviderKind.opencode.acpCapabilities.launchSpacing == 1.5`, while `.antigravity`, `.kimi`,
    `.grok`, `.dsh`, `.minimaxCode`, `.commandcode`, and `.devin` all equal `0`.
  - 20 concurrent `ACPLaunchGates.wait(for: .antigravity)` plus 20 concurrent
    `ACPLaunchGates.wait(for: .kimi)` complete in under `0.25s` total.
  - After `ACPLaunchGates.resetForTesting()`, 3 concurrent
    `ACPLaunchGates.wait(for: .opencode, spacing: 0.12)` span at least `0.20s`, while a
    concurrent `ACPLaunchGates.wait(for: .antigravity)` (and a concurrent first `.kimi` wait
    with `spacing: 0.12`) each finish in under `0.05s`.
  - `ACPLaunchGates.resetForTesting()` clears a previously booked `.opencode` slot.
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
ACP_CAPABILITIES = ROOT / "Tivano/Services/Providers/ACPCapabilities.swift"
ACP_SESSION = ROOT / "Tivano/Services/Providers/ACPSession.swift"
ACP_COMMANDCODE = ROOT / "Tivano/Services/Providers/ACPSession+CommandCode.swift"
PROVIDER_MODEL = ROOT / "Tivano/Core/Models/Provider.swift"
JSON_VALUE = ROOT / "Tivano/Core/Support/JSONValue.swift"

SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}
'''

HARNESS_SWIFT = r'''import Foundation
import Darwin

private struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private enum ProbeOutcome: Sendable {
    case opencode(ContinuousClock.Instant)
    case antigravity(Double)
    case kimi(Double)
}

private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message: message) }
}

private func elapsedSeconds(_ duration: Duration) -> Double {
    let (seconds, attoseconds) = duration.components
    return Double(seconds) + Double(attoseconds) / 1e18
}

@main struct Harness {
    static func main() async {
        do {
            // 1. Per-provider ACPCapabilities.launchSpacing defaults and overrides
            try require(
                ACPCapabilities().launchSpacing == 0,
                "Default ACPCapabilities.launchSpacing must be 0, got \(ACPCapabilities().launchSpacing)"
            )
            let opencodeSpacing = ProviderKind.opencode.acpCapabilities.launchSpacing
            try require(
                opencodeSpacing == 1.5,
                "ProviderKind.opencode.acpCapabilities.launchSpacing must be 1.5, got \(opencodeSpacing)"
            )
            let unthrottledProviders: [ProviderKind] = [
                .antigravity,
                .kimi,
                .grok,
                .dsh,
                .minimaxCode,
                .commandcode,
                .devin,
            ]
            for provider in unthrottledProviders {
                let spacing = provider.acpCapabilities.launchSpacing
                try require(
                    spacing == 0,
                    "ProviderKind.\(provider.rawValue).acpCapabilities.launchSpacing must be 0, got \(spacing)"
                )
            }

            // 2. 20 concurrent .antigravity + 20 concurrent .kimi waits complete in under 0.25s total
            await ACPLaunchGates.resetForTesting()
            let unthrottledStart = ContinuousClock.now
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<20 {
                    group.addTask {
                        await ACPLaunchGates.wait(for: .antigravity)
                    }
                    group.addTask {
                        await ACPLaunchGates.wait(for: .kimi)
                    }
                }
            }
            let unthrottledElapsed = elapsedSeconds(unthrottledStart.duration(to: ContinuousClock.now))
            try require(
                unthrottledElapsed < 0.25,
                "20 concurrent .antigravity + 20 concurrent .kimi waits took \(String(format: "%.3f", unthrottledElapsed))s, expected < 0.25s"
            )

            // 3. After resetForTesting(), 3 concurrent .opencode waits (spacing: 0.12) span >= 0.20s
            //    while concurrent .antigravity and .kimi waits finish in < 0.05s
            await ACPLaunchGates.resetForTesting()
            let opencodeStart = ContinuousClock.now
            let (opencodeFinishes, agyElapsed, kimiElapsed) = await withTaskGroup(
                of: ProbeOutcome.self
            ) { group -> ([ContinuousClock.Instant], Double, Double) in
                for _ in 0..<3 {
                    group.addTask {
                        await ACPLaunchGates.wait(for: .opencode, spacing: 0.12)
                        return .opencode(ContinuousClock.now)
                    }
                }
                group.addTask {
                    // Brief pause so .opencode tasks have already claimed their slots and entered sleep.
                    try? await Task.sleep(for: .milliseconds(20))
                    let start = ContinuousClock.now
                    await ACPLaunchGates.wait(for: .antigravity)
                    return .antigravity(elapsedSeconds(start.duration(to: ContinuousClock.now)))
                }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(20))
                    let start = ContinuousClock.now
                    await ACPLaunchGates.wait(for: .kimi, spacing: 0.12)
                    return .kimi(elapsedSeconds(start.duration(to: ContinuousClock.now)))
                }

                var finishes: [ContinuousClock.Instant] = []
                var agyDuration: Double = .infinity
                var kimiDuration: Double = .infinity
                for await outcome in group {
                    switch outcome {
                    case .opencode(let finishedAt):
                        finishes.append(finishedAt)
                    case .antigravity(let duration):
                        agyDuration = duration
                    case .kimi(let duration):
                        kimiDuration = duration
                    }
                }
                return (finishes, agyDuration, kimiDuration)
            }

            try require(
                opencodeFinishes.count == 3,
                "Expected 3 .opencode completions, got \(opencodeFinishes.count)"
            )
            let latestOpencode = opencodeFinishes.max()!
            let opencodeSpan = elapsedSeconds(opencodeStart.duration(to: latestOpencode))
            try require(
                opencodeSpan >= 0.20,
                "3 concurrent .opencode waits (spacing 0.12s) spanned \(String(format: "%.3f", opencodeSpan))s, expected >= 0.20s"
            )
            try require(
                agyElapsed < 0.05,
                "Concurrent .antigravity wait while .opencode gated took \(String(format: "%.3f", agyElapsed))s, expected < 0.05s"
            )
            try require(
                kimiElapsed < 0.05,
                "Concurrent .kimi wait (spacing 0.12s) while .opencode gated took \(String(format: "%.3f", kimiElapsed))s, expected < 0.05s"
            )

            // 4. resetForTesting() clears previously booked .opencode slots
            await ACPLaunchGates.resetForTesting()
            await ACPLaunchGates.wait(for: .opencode, spacing: 0.20)
            await ACPLaunchGates.resetForTesting()
            let afterResetStart = ContinuousClock.now
            await ACPLaunchGates.wait(for: .opencode, spacing: 0.20)
            let afterResetElapsed = elapsedSeconds(afterResetStart.duration(to: ContinuousClock.now))
            try require(
                afterResetElapsed < 0.05,
                "First .opencode wait after resetForTesting() took \(String(format: "%.3f", afterResetElapsed))s, expected < 0.05s"
            )

            print(
                "PASS: per-provider ACP launch gating verified "
                + "(unthrottled40=\(String(format: "%.3f", unthrottledElapsed))s, "
                + "opencode3=\(String(format: "%.3f", opencodeSpan))s, "
                + "agyConcurrent=\(String(format: "%.3f", agyElapsed))s, "
                + "kimiConcurrent=\(String(format: "%.3f", kimiElapsed))s, "
                + "postReset=\(String(format: "%.3f", afterResetElapsed))s)."
            )
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
            exit(1)
        }
    }
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_text(path: Path) -> str:
    if not path.is_file():
        fail(f"{path.relative_to(ROOT)} is missing")
    return path.read_text(encoding="utf-8")


def mask_swift_comments_and_strings(source: str, *, mask_strings: bool = True) -> str:
    """Replace Swift comments (and optionally string contents) with spaces, keeping newlines."""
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
    raise AssertionError("unreachable")


def extract_block(source: str, masked: str, pattern: str, label: str, path: Path) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{path.relative_to(ROOT)}: {label} matched {len(matches)} times, expected 1")
    match = matches[0]
    open_idx = masked.find("{", match.end())
    if open_idx < 0:
        fail(f"{path.relative_to(ROOT)}: {label} is missing opening brace")
    close_idx = find_matching_brace(masked, open_idx, f"{path.relative_to(ROOT)}:{label}")
    return source[match.start() : close_idx + 1]


def check_sources() -> str:
    acp_src = read_text(ACP_SESSION)
    cap_src = read_text(ACP_CAPABILITIES)
    cmd_src = read_text(ACP_COMMANDCODE)
    _ = read_text(PROVIDER_MODEL)
    _ = read_text(JSON_VALUE)

    acp_no_comments = mask_swift_comments_and_strings(acp_src, mask_strings=False)
    acp_masked = mask_swift_comments_and_strings(acp_src, mask_strings=True)

    if re.search(r"\bstatic\s+(?:let|var)\s+launchGate\b", acp_masked):
        fail("ACPSession.swift must no longer declare a global static launchGate")
    if re.search(r"\bSelf\.launchGate\b", acp_masked):
        fail("ACPSession.swift must no longer reference Self.launchGate")
    if re.search(r"\bactor\s+ACPLaunchGate\b", acp_masked):
        fail("ACPSession.swift must no longer declare a single-gate actor ACPLaunchGate")

    start_body = extract_block(
        acp_no_comments,
        acp_masked,
        r"^[ \t]*(?:(?:internal|private|fileprivate|public|@MainActor)[ \t]+)*func[ \t]+start\([ \t]*applyingSelection:[ \t]*Bool[ \t]*\)",
        "ACPSession.start(applyingSelection:)",
        ACP_SESSION,
    )
    wait_match = re.search(
        r"\bawait\s+ACPLaunchGates\.wait\(\s*for:\s*configuration\.provider\s*\)",
        start_body,
    )
    if wait_match is None:
        fail("ACPSession.start(applyingSelection:) must call `await ACPLaunchGates.wait(for: configuration.provider)`")
    stdio_match = re.search(r"\bStdioProcess\s*\(", start_body)
    if stdio_match is None:
        fail("ACPSession.start(applyingSelection:) is missing `StdioProcess(` launch site")
    if wait_match.start() >= stdio_match.start():
        fail("ACPSession.start(applyingSelection:) must call ACPLaunchGates.wait(for: configuration.provider) before StdioProcess(")

    cap_no_comments = mask_swift_comments_and_strings(cap_src, mask_strings=False)
    cap_masked = mask_swift_comments_and_strings(cap_src, mask_strings=True)

    cap_struct = extract_block(
        cap_no_comments,
        cap_masked,
        r"^[ \t]*(?:(?:internal|public)[ \t]+)*struct[ \t]+ACPCapabilities\b",
        "struct ACPCapabilities",
        ACP_CAPABILITIES,
    )
    if not re.search(r"\bvar\s+launchSpacing\b", cap_struct):
        fail("ACPCapabilities.swift: struct ACPCapabilities must define `launchSpacing`")
    if not re.search(r"\b(?:enum|actor|struct|class)\s+ACPLaunchGates\b", cap_masked):
        fail("ACPCapabilities.swift must define `ACPLaunchGates`")
    if not re.search(r"\bfunc\s+wait\s*\(\s*for\b", cap_masked):
        fail("ACPCapabilities.swift: ACPLaunchGates must define `wait(for:...)`")
    if not re.search(r"\bfunc\s+resetForTesting\s*\(\s*\)", cap_masked):
        fail("ACPCapabilities.swift: ACPLaunchGates must define `resetForTesting()`")

    cmd_masked = mask_swift_comments_and_strings(cmd_src, mask_strings=True)
    return extract_block(
        cmd_src,
        cmd_masked,
        r"^[ \t]*(?:(?:internal|public)[ \t]+)*enum[ \t]+CommandCodeACP\b",
        "enum CommandCodeACP",
        ACP_COMMANDCODE,
    )


def check_behaviour(commandcode_enum: str) -> None:
    if sys.platform != "darwin":
        fail("macOS with Xcode Swift compiler required")
    try:
        compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(
            ["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"failed to locate Xcode swiftc/SDK via xcrun: {error}")
    arch = platform.machine() or "arm64"

    with tempfile.TemporaryDirectory(prefix="tivano-acp-launch-gate-") as temp:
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

        extracted = kit_dir / "Extracted.swift"
        shims = kit_dir / "Shims.swift"
        harness = kit_dir / "Harness.swift"
        binary = kit_dir / "acp-launch-gate-checks"

        extracted.write_text("import Foundation\n\n" + commandcode_enum + "\n", encoding="utf-8")
        shims.write_text(SHIMS_SWIFT, encoding="utf-8")
        harness.write_text(HARNESS_SWIFT, encoding="utf-8")

        sources = [
            str(ACP_CAPABILITIES),
            str(PROVIDER_MODEL),
            str(JSON_VALUE),
            str(extracted),
            str(shims),
            str(harness),
        ]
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
                "-module-name", "ACPLaunchGateChecks",
                "-module-cache-path", str(cache_dir),
                "-o", str(binary),
                *sources,
            ],
            env=compile_env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if build.returncode != 0:
            fail(f"ACP launch gate harness failed to compile:\n{(build.stderr or build.stdout).strip()[-4000:]}")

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
            fail(f"ACP launch gate harness exited {run.returncode}:\n{detail}")
        print(run.stdout.strip())


def main() -> int:
    commandcode_enum = check_sources()
    check_behaviour(commandcode_enum)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
