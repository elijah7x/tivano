#!/usr/bin/env python3
"""Offline checks for Hydra recovery sweep skip decisions and memoization guards.

Compiles Tivano/Core/Models/HydraMergeSweep.swift directly with swiftc into a
temporary directory and inspects Tivano/App/AppModel+HydraMerge.swift for memo
lifecycle invariants; no App launch, network, Keychain or user data is touched.
"""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SWEEP_SOURCE = ROOT / "Tivano/Core/Models/HydraMergeSweep.swift"
MERGE_SOURCE = ROOT / "Tivano/App/AppModel+HydraMerge.swift"

MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func testSkipDecisions() throws {
    let t1 = Date(timeIntervalSince1970: 1_700_000_000)
    let t2 = t1.addingTimeInterval(60)
    let t0 = t1.addingTimeInterval(-60)

    // 1. An empty-ledger lead must load on the first sweep (no memo).
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: nil,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: true
        ),
        "empty-ledger lead must load on the first sweep"
    )
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: nil,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: true,
            allJobsSettled: true
        ),
        "empty-ledger lead must load on the first sweep even if allJobsSettled is vacuously true"
    )

    // 2. The same updatedAt with no unmerged head skips on a later sweep.
    try require(
        HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: t1,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: true
        ),
        "empty-ledger lead with matching memo and no unmerged head must skip"
    )

    // 3. A changed updatedAt loads.
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: t1,
            currentUpdatedAt: t2,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: true
        ),
        "lead with newer updatedAt must load"
    )
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: t1,
            currentUpdatedAt: t0,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: true
        ),
        "lead with different updatedAt must load"
    )

    // 4. An unmerged landed head loads despite a matching memo.
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: t1,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: true,
            ledgerIsEmpty: true
        ),
        "lead with unmerged landed head must load despite matching memo"
    )

    // 5. Non-empty settled ledger keeps skipping without a memo unless a head is unmerged.
    try require(
        HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: nil,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: false,
            allJobsSettled: true
        ),
        "settled non-empty ledger with no unmerged head should skip"
    )
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: nil,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: true,
            ledgerIsEmpty: false,
            allJobsSettled: true
        ),
        "settled non-empty ledger with unmerged landed head must load"
    )

    // 6. Non-empty unsettled ledger must load even if a stale memo matches updatedAt.
    try require(
        !HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: t1,
            currentUpdatedAt: t1,
            hasUnmergedLandedHead: false,
            ledgerIsEmpty: false,
            allJobsSettled: false
        ),
        "unsettled non-empty ledger must not skip via memo"
    )

    print("PASS HydraMergeSweep skip decisions")
}

do {
    try testSkipDecisions()
    print("OK: hydra merge sweep checks passed")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def extract_brace_block(source: str, marker: str, label: str) -> str:
    start = source.find(marker)
    if start == -1:
        fail(f"AppModel+HydraMerge.swift: missing required marker for {label}: {marker!r}")
    search_from = start + len(marker) - (1 if marker.endswith("{") else 0)
    brace_open = source.find("{", search_from)
    if brace_open == -1:
        fail(f"AppModel+HydraMerge.swift: missing opening '{{' for {label}")
    depth = 0
    i = brace_open
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            newline = source.find("\n", i + 2)
            i = n if newline == -1 else newline + 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            end_comment = source.find("*/", i + 2)
            i = n if end_comment == -1 else end_comment + 2
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[start:i + 1]
        i += 1
    fail(f"AppModel+HydraMerge.swift: unbalanced braces while scanning {label}")
    return ""


def check_merge_source(merge_text: str) -> None:
    for marker in (
        "private enum HydraMergeSweepMemo",
        "static var cleanUpdatedAt: [ObjectIdentifier: [UUID: Date]] = [:]",
    ):
        if marker not in merge_text:
            fail(f"AppModel+HydraMerge.swift: missing required marker {marker!r}")

    skip_fn = extract_brace_block(
        merge_text,
        "private func hydraRecoveryCanSkipHistoryLoad(_ lead: ChatThread) -> Bool {",
        "hydraRecoveryCanSkipHistoryLoad",
    )
    for marker in (
        "HydraMergeSweep.canSkipHistoryLoad(",
        "HydraMergeSweepMemo.cleanUpdatedAt[",
    ):
        if marker not in skip_fn:
            fail(f"hydraRecoveryCanSkipHistoryLoad: missing required marker {marker!r}")

    resume_fn = extract_brace_block(
        merge_text,
        "func resumeHydraMerges() async {",
        "resumeHydraMerges",
    )

    load_loop = extract_brace_block(
        resume_fn,
        "for lead in leads where !hydraRecoveryCanSkipHistoryLoad(lead) {",
        "load loop",
    )
    drop_marker = "dropHydraMergeSweepMemo(for: lead.id)"
    load_marker = "await runtime(for: lead.id).ensureLoaded()"
    drop_pos = load_loop.find(drop_marker)
    load_pos = load_loop.find(load_marker)
    if drop_pos == -1:
        fail(f"resumeHydraMerges load loop: missing required marker {drop_marker!r}")
    if load_pos == -1:
        fail(f"resumeHydraMerges load loop: missing required marker {load_marker!r}")
    if drop_pos >= load_pos:
        fail("resumeHydraMerges load loop: must drop changed lead memo before loading history")
    if resume_fn.count("ensureLoaded()") != 1:
        fail(f"resumeHydraMerges: expected exactly 1 ensureLoaded() call gated by hydraRecoveryCanSkipHistoryLoad, found {resume_fn.count('ensureLoaded()')}")

    eval_loop = extract_brace_block(
        resume_fn,
        "for lead in leads {",
        "evaluation loop",
    )
    load_loop_pos = resume_fn.find(load_loop)
    eval_loop_pos = resume_fn.find(eval_loop)
    if load_loop_pos == -1 or eval_loop_pos == -1 or eval_loop_pos <= load_loop_pos:
        fail("resumeHydraMerges: evaluation loop must follow load loop")
    if "hydraRecoveryCanSkipHistoryLoad(" in eval_loop:
        fail("resumeHydraMerges: evaluation loop must not exclude leads skipped during load")
    if "existingRuntime(for: lead.id)" not in eval_loop:
        fail("resumeHydraMerges: evaluation loop must pass over cold leads via existingRuntime(for: lead.id)")

    nothing_pending_block = extract_brace_block(
        eval_loop,
        "guard hasOwnWork else {",
        "guard hasOwnWork else",
    )
    append_marker = "cleanLeads.append("
    if append_marker not in nothing_pending_block:
        fail(f"resumeHydraMerges: nothing-pending branch missing {append_marker!r}")
    if "continue" not in nothing_pending_block:
        fail("resumeHydraMerges: nothing-pending branch must exit with continue")
    if merge_text.count(append_marker) != 1:
        fail(f"AppModel+HydraMerge.swift: expected exactly 1 {append_marker!r}, found {merge_text.count(append_marker)}")

    merge_call_marker = "await autoMergeHydraWork(of: lead.id, recovering: true)"
    merge_call_in_eval = eval_loop.find(merge_call_marker)
    if merge_call_in_eval == -1:
        fail(f"resumeHydraMerges evaluation loop: missing required marker {merge_call_marker!r}")
    nothing_pending_pos = eval_loop.find(nothing_pending_block)
    if nothing_pending_pos == -1 or nothing_pending_pos + len(nothing_pending_block) > merge_call_in_eval:
        fail("resumeHydraMerges: nothing-pending path must precede autoMergeHydraWork")

    merge_call_pos = resume_fn.find(merge_call_marker)
    record_marker = "HydraMergeSweepMemo.cleanUpdatedAt[owner, default: [:]]["
    if merge_text.count(record_marker) != 1:
        fail(f"AppModel+HydraMerge.swift: expected exactly 1 memo write {record_marker!r}, found {merge_text.count(record_marker)}")
    record_pos = resume_fn.find(record_marker)
    if record_pos == -1:
        fail("resumeHydraMerges: memo write must live inside resumeHydraMerges")
    if record_pos <= eval_loop_pos + len(eval_loop) - 1 or record_pos <= merge_call_pos:
        fail("resumeHydraMerges: memo write must run only after the sweep evaluation loop completes")

    cancel_guard = "guard settings.hydraAutoMerge, !Task.isCancelled else { return }"
    between_merge_and_record = resume_fn[merge_call_pos:record_pos]
    if cancel_guard not in between_merge_and_record:
        fail("resumeHydraMerges: must guard against auto-merge off / cancellation before recording memos")

    for marker, label in (
        ("func autoMergeHydraWork(", "autoMergeHydraWork"),
        ("private func mergeHydraProject(", "mergeHydraProject"),
        ("private func scheduleHydraMergeRetry(", "scheduleHydraMergeRetry"),
        ("private func recordHydraJobMerge(", "recordHydraJobMerge"),
    ):
        block = extract_brace_block(merge_text, marker, label)
        if "HydraMergeSweepMemo" in block or "cleanLeads" in block:
            fail(f"{label}: must never touch HydraMergeSweepMemo or cleanLeads on merge start/failure paths")

    print("PASS AppModel+HydraMerge memo source guards")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    if not SWEEP_SOURCE.is_file():
        fail(f"missing required source file: {SWEEP_SOURCE.relative_to(ROOT)}")
    if not MERGE_SOURCE.is_file():
        fail(f"missing required source file: {MERGE_SOURCE.relative_to(ROOT)}")

    check_merge_source(MERGE_SOURCE.read_text(encoding="utf-8"))

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    with tempfile.TemporaryDirectory(prefix="tivano-hydra-merge-sweep-checks-") as temp:
        directory = Path(temp)
        main_path = directory / "main.swift"
        binary = directory / "hydra-merge-sweep-checks"
        main_path.write_text(MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-sdk", sdk,
            "-j", "4",
            "-module-cache-path", str(directory / "ModuleCache"),
            str(SWEEP_SOURCE),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        run = subprocess.run([str(binary)], cwd=directory, capture_output=True, text=True, timeout=60)
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled hydra-merge-sweep-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
