#!/usr/bin/env python3
"""Offline checks for Command Code shared billing credits fetch coalescing and invalidation.

Extracts CommandCodeAPI's SharedFetch, generation counter, invalidation helper, and
fetchCredits from Tivano/Services/Providers/CommandCodeAPI.swift and compiles them
with `xcrun swiftc -swift-version 6` against a counting fake fetch.
Also verifies CommandCodeAPI routes both planLimits(environment:) and credits(apiKey:)
through fetchCredits(key:), and that ProviderRegistry.invalidateCredits and
invalidatePlanLimits synchronously invalidate shared Command Code credits.
No network, Keychain, or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]
COMMAND_CODE_API = ROOT / "Tivano/Services/Providers/CommandCodeAPI.swift"
PROVIDER_REGISTRY = ROOT / "Tivano/Services/Providers/ProviderRegistry.swift"


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def mask_swift_comments_and_strings(source: str, *, mask_strings: bool = True) -> str:
    """Replace Swift comments (and optionally strings/regexes) with spaces, keeping indices."""
    out = list(source)
    length = len(source)
    i = 0
    # Stack entries: ("string", hash_count), ("multiline", hash_count), ("interp", paren_depth)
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

        # top == "multiline"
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


def extract_line(source: str, masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    start, end = matches[0].span()
    return source[start:end]


MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message) }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    @discardableResult
    func increment(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let next = (counts[key] ?? 0) + 1
        counts[key] = next
        return next
    }

    func count(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[key] ?? 0
    }
}

actor Gate {
    private var started = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func enterAndWait() async {
        started += 1
        var kept: [(Int, CheckedContinuation<Void, Never>)] = []
        for (target, continuation) in startWaiters {
            if started >= target {
                continuation.resume()
            } else {
                kept.append((target, continuation))
            }
        }
        startWaiters = kept
        if released { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitForStart(count: Int = 1) async {
        if started >= count { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

func runChecks() async throws {
    let counter = Counter()

    // 1. Two concurrent calls with the same key share one in-flight fetch and leave no per-key entries.
    let gateA = Gate()
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        await gateA.enterAndWait()
        return "resp-\(n)"
    }
    let first = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-a")
    }
    await gateA.waitForStart(count: 1)
    let second = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-a")
    }
    try? await Task.sleep(for: .milliseconds(20))
    try require(counter.count("key-a") == 1, "concurrent calls for same key must not start a second fetch")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 1, "expected 1 in-flight entry while fetch is active")
    await gateA.release()
    let r1 = await first.value
    let r2 = await second.value
    try require(r1 == "resp-1" && r2 == "resp-1", "concurrent callers must receive shared result, got \(String(describing: r1)) and \(String(describing: r2))")
    try require(counter.count("key-a") == 1, "expected 1 fetch for two concurrent callers, got \(counter.count("key-a"))")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "finished request must leave no per-key entries")
    print("PASS (1) two concurrent calls with one key fetch once and clear in-flight entry")

    // 2. A sequential second call fetches again (no TTL cache reuse).
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        return "resp-\(n)"
    }
    let sequential = await CommandCodeAPI.testFetchCredits(key: "key-a")
    try require(sequential == "resp-2", "sequential second call must fetch again, got \(String(describing: sequential))")
    try require(counter.count("key-a") == 2, "sequential second call must fetch again, got \(counter.count("key-a")) fetches")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "finished sequential request must leave no per-key entries")
    print("PASS (2) sequential second call fetches again without TTL reuse")

    // 3. After invalidateSharedCredits(), a call while an older request is still in flight starts a new fetch,
    //    and the older task finishing first must not evict the newer task's in-flight entry.
    let gateOld = Gate()
    let gateNew = Gate()
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        if n == 1 {
            await gateOld.enterAndWait()
            return "stale-\(n)"
        }
        await gateNew.enterAndWait()
        return "fresh-\(n)"
    }
    let oldTask = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-inv")
    }
    await gateOld.waitForStart(count: 1)
    try require(counter.count("key-inv") == 1, "expected initial in-flight fetch to start")

    CommandCodeAPI.invalidateSharedCredits()

    let newTask1 = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-inv")
    }
    await gateNew.waitForStart(count: 1)
    try require(counter.count("key-inv") == 2, "post-invalidation call while older fetch is in flight must start a new fetch")

    await gateOld.release()
    let oldResult = await oldTask.value
    try require(oldResult == "stale-1", "older task must finish with its own result, got \(String(describing: oldResult))")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 1, "older task finishing must not evict newer in-flight entry")

    let newTask2 = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-inv")
    }
    try? await Task.sleep(for: .milliseconds(20))
    try require(counter.count("key-inv") == 2, "caller in new generation must coalesce with newer in-flight fetch")

    await gateNew.release()
    let fresh1 = await newTask1.value
    let fresh2 = await newTask2.value
    try require(fresh1 == "fresh-2" && fresh2 == "fresh-2", "post-invalidation callers must receive fresh result, got \(String(describing: fresh1)) and \(String(describing: fresh2))")
    try require(counter.count("key-inv") == 2, "expected 2 fetches across invalidation scenario, got \(counter.count("key-inv"))")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "all finished tasks must leave no per-key entries")
    print("PASS (3) invalidateSharedCredits starts a new fetch while older is in flight and per-request token protects newer entry")

    // 4. Newer post-invalidation request finishing before the older request also leaves no per-key entries.
    let gateOld2 = Gate()
    let gateNew2 = Gate()
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        if n == 1 {
            await gateOld2.enterAndWait()
            return "stale-\(n)"
        }
        await gateNew2.enterAndWait()
        return "fresh-\(n)"
    }
    let oldTask2 = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-inv-rev")
    }
    await gateOld2.waitForStart(count: 1)
    CommandCodeAPI.invalidateSharedCredits()
    let newTaskRev = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-inv-rev")
    }
    await gateNew2.waitForStart(count: 1)
    await gateNew2.release()
    let revNew = await newTaskRev.value
    try require(revNew == "fresh-2", "expected fresh-2, got \(String(describing: revNew))")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "finishing newer task must clear per-key entry")
    await gateOld2.release()
    let revOld = await oldTask2.value
    try require(revOld == "stale-1", "expected stale-1, got \(String(describing: revOld))")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "late finishing older task must leave no per-key entries")
    print("PASS (4) newer request finishing before older leaves no per-key entries")

    // 5. Failures (nil) are never reused and leave no per-key entries.
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        if n == 1 { return nil }
        return "ok-\(n)"
    }
    let failInitial = await CommandCodeAPI.testFetchCredits(key: "key-fail")
    try require(failInitial == nil && counter.count("key-fail") == 1, "initial failure must return nil")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "failed request must leave no per-key entries")
    let afterFail = await CommandCodeAPI.testFetchCredits(key: "key-fail")
    try require(afterFail == "ok-2" && counter.count("key-fail") == 2, "call immediately after failure must fetch again")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "subsequent request must leave no per-key entries")
    print("PASS (5) failures are not reused and leave no entries")

    // 6. Different keys do not share in-flight requests, and finished keys never accumulate.
    let gateC = Gate()
    CommandCodeAPI.setMockFetch { path, key in
        if path != "/alpha/billing/credits" { return "wrong-path-\(path)" }
        let n = counter.increment(key)
        if key == "key-c" {
            await gateC.enterAndWait()
            return "c-\(n)"
        }
        return "\(key)-\(n)"
    }
    let taskC = Task {
        await CommandCodeAPI.testFetchCredits(key: "key-c")
    }
    await gateC.waitForStart(count: 1)
    let keyD = await CommandCodeAPI.testFetchCredits(key: "key-d")
    try require(keyD == "key-d-1" && counter.count("key-d") == 1 && counter.count("key-c") == 1, "different keys must not share in-flight requests")
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 1, "only still-in-flight key-c should remain")
    await gateC.release()
    let keyC = await taskC.value
    try require(keyC == "c-1" && counter.count("key-c") == 1, "in-flight key-c must finish with its own result")
    for index in 0..<20 {
        let value = await CommandCodeAPI.testFetchCredits(key: "ephemeral-\(index)")
        try require(value == "ephemeral-\(index)-1", "unexpected value for ephemeral key \(index): \(String(describing: value))")
    }
    try require(await CommandCodeAPI.testSharedCreditsInFlightCount() == 0, "finished requests across many keys must leave zero per-key entries")
    print("PASS (6) different keys are independent and finished requests leave no per-key entries")
}

do {
    try await runChecks()
    print("OK: Command Code billing checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")
    for required in (COMMAND_CODE_API, PROVIDER_REGISTRY):
        if not required.is_file():
            fail(f"missing required source file: {required.relative_to(ROOT)}")

    source = COMMAND_CODE_API.read_text(encoding="utf-8")
    masked = mask_swift_comments_and_strings(source, mask_strings=True)
    no_comments = mask_swift_comments_and_strings(source, mask_strings=False)

    # Verify both planLimits(environment:) and credits(apiKey:) share one /alpha/billing/credits fetch.
    raw_credits_fetches = no_comments.count('fetch("/alpha/billing/credits"')
    if raw_credits_fetches != 1:
        fail(
            f'CommandCodeAPI.swift: expected 1 direct fetch("/alpha/billing/credits", ...) call '
            f"(inside the shared helper), found {raw_credits_fetches}"
        )

    plan_limits_block = extract_declaration(
        source, masked, r"^[ \t]*static[ \t]+func[ \t]+planLimits\(", "CommandCodeAPI.planLimits"
    )
    credits_block = extract_declaration(
        source, masked, r"^[ \t]*static[ \t]+func[ \t]+credits\([ \t]*apiKey\b", "CommandCodeAPI.credits(apiKey:)"
    )
    for name, block in (("planLimits(environment:)", plan_limits_block), ("credits(apiKey:)", credits_block)):
        block_no_comments = mask_swift_comments_and_strings(block, mask_strings=False)
        if 'fetch("/alpha/billing/credits"' in block_no_comments:
            fail(f"CommandCodeAPI.{name} must not fetch /alpha/billing/credits directly")
        if "fetchCredits(key: key)" not in block_no_comments:
            fail(f"CommandCodeAPI.{name} must call fetchCredits(key: key)")
    print("PASS wiring: planLimits(environment:) and credits(apiKey:) share fetchCredits(key:)")

    # Verify both ProviderRegistry invalidation functions synchronously invalidate Command Code's shared credits.
    registry_source = PROVIDER_REGISTRY.read_text(encoding="utf-8")
    registry_masked = mask_swift_comments_and_strings(registry_source, mask_strings=True)
    for fn_name, pattern in (
        ("invalidateCredits", r"^[ \t]*func[ \t]+invalidateCredits\("),
        ("invalidatePlanLimits", r"^[ \t]*func[ \t]+invalidatePlanLimits\("),
    ):
        block = extract_declaration(
            registry_source, registry_masked, pattern, f"ProviderRegistry.{fn_name}"
        )
        block_masked = mask_swift_comments_and_strings(block, mask_strings=True)
        open_idx = block_masked.find("{")
        close_idx = find_matching_brace(block_masked, open_idx, f"ProviderRegistry.{fn_name}")
        body = block_masked[open_idx + 1 : close_idx].strip()
        if not re.match(
            r"^if\s+provider\s*==\s*\.commandcode\s*\{\s*CommandCodeAPI\.invalidateSharedCredits\(\)\s*\}",
            body,
        ):
            fail(
                f"ProviderRegistry.{fn_name} must call CommandCodeAPI.invalidateSharedCredits() "
                "synchronously for .commandcode before anything else"
            )
    print("PASS wiring: ProviderRegistry.invalidateCredits and invalidatePlanLimits invalidate shared Command Code credits")

    shared_fetch_block = extract_declaration(
        source, masked, r"^[ \t]*actor[ \t]+SharedFetch<", "CommandCodeAPI.SharedFetch"
    )
    credits_generation_line = extract_line(
        source, masked, r"^[ \t]*private[ \t]+static[ \t]+let[ \t]+creditsGeneration\b[^\n]*", "CommandCodeAPI.creditsGeneration"
    )
    shared_credits_line = extract_line(
        source, masked, r"^[ \t]*private[ \t]+static[ \t]+let[ \t]+sharedCredits\b[^\n]*", "CommandCodeAPI.sharedCredits"
    )
    invalidate_block = extract_declaration(
        source, masked, r"^[ \t]*static[ \t]+func[ \t]+invalidateSharedCredits\([ \t]*\)", "CommandCodeAPI.invalidateSharedCredits"
    )
    fetch_credits_block = extract_declaration(
        source, masked, r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+fetchCredits\(", "CommandCodeAPI.fetchCredits"
    )
    for label, snippet in (
        ("SharedFetch", shared_fetch_block),
        ("creditsGeneration", credits_generation_line),
        ("sharedCredits", shared_credits_line),
        ("invalidateSharedCredits", invalidate_block),
        ("fetchCredits", fetch_credits_block),
    ):
        if "URLSession" in snippet:
            fail(f"CommandCodeAPI.{label} must not reference URLSession")

    extracted_members = "\n\n".join(
        textwrap.indent(textwrap.dedent(snippet), "    ")
        for snippet in (
            shared_fetch_block,
            credits_generation_line,
            shared_credits_line,
            invalidate_block,
            fetch_credits_block,
        )
    )
    extracted_swift = (
        "import Foundation\n"
        "import Synchronization\n\n"
        "typealias JSONValue = String\n\n"
        "struct TestFetchBox: Sendable {\n"
        "    let run: @Sendable (String, String) async -> String?\n"
        "}\n\n"
        "enum CommandCodeAPI {\n"
        f"{extracted_members}\n"
        "}\n\n"
        "extension CommandCodeAPI {\n"
        "    static let mockFetch = Mutex<TestFetchBox?>(nil)\n\n"
        "    static func setMockFetch(_ handler: @escaping @Sendable (String, String) async -> String?) {\n"
        "        mockFetch.withLock { $0 = TestFetchBox(run: handler) }\n"
        "    }\n\n"
        "    static func fetch(_ path: String, key: String) async -> JSONValue? {\n"
        "        guard let box = mockFetch.withLock({ $0 }) else { return nil }\n"
        "        return await box.run(path, key)\n"
        "    }\n\n"
        "    static func testFetchCredits(key: String) async -> String? {\n"
        "        await fetchCredits(key: key)\n"
        "    }\n\n"
        "    static func testSharedCreditsInFlightCount() async -> Int {\n"
        "        await sharedCredits.inFlightCount\n"
        "    }\n"
        "}\n"
    )

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-commandcode-billing-checks-") as temp:
        directory = Path(temp)
        extracted_path = directory / "Extracted.swift"
        main_path = directory / "main.swift"
        binary = directory / "commandcode-billing-checks"
        module_cache = directory / "ModuleCache"

        extracted_path.write_text(extracted_swift, encoding="utf-8")
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": str(directory),
            "TMPDIR": str(directory) + "/",
            "CLANG_MODULE_CACHE_PATH": str(module_cache),
            "SWIFT_MODULECACHE_PATH": str(module_cache),
        }
        if "DEVELOPER_DIR" in os.environ:
            env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{platform.machine().strip()}-apple-macosx15.0",
            "-j", "4",
            "-module-cache-path", str(module_cache),
            str(extracted_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=directory, env=env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run = subprocess.run([str(binary)], cwd=directory, env=env, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled commandcode-billing-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
