#!/usr/bin/env python3
"""Offline static guards for AppModel incremental thread bookkeeping, finished-head
runtime release, TimelineBlockCache cleanup, applyPair default, ephemeral worktree
unmarking, the TIVANO_INDEX_AUDIT=1 self-audit path, and the unresolved Hydra report
startup warning (plus its Localizable.xcstrings entries).

Read-only over Tivano/App/AppModel.swift and Tivano/Resources/Localizable.xcstrings;
never touches network, Keychain, or user data.
"""
from __future__ import annotations

import copy
import json
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
APP_MODEL = ROOT / "Tivano/App/AppModel.swift"
CATALOG = ROOT / "Tivano/Resources/Localizable.xcstrings"

UNAVAILABLE_REPORTS_TITLE_KEY = "Some sub-agent reports are unavailable"
UNAVAILABLE_REPORTS_MESSAGE_KEY = (
    "Tivano couldn't load %lld sub-agent reports. Their references are saved. "
    "Restore the report database and restart Tivano to try again."
)
REQUIRED_LOCALES = ("fr", "ja", "ko", "zh-Hans", "zh-Hant")
FORMAT_LITERAL_RE = re.compile(r"%%|%#@[^@]*@")
FORMAT_SPECIFIER_RE = re.compile(
    r"%(?:\d+\$)?[-+ #0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGaAcCsSp]"
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(path: Path) -> str:
    if not path.is_file():
        fail(f"missing required source file: {path.relative_to(ROOT)}")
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


def find_matching_delim(masked: str, open_idx: int, open_ch: str, close_ch: str, label: str) -> int:
    if open_idx < 0 or open_idx >= len(masked) or masked[open_idx] != open_ch:
        raise ValueError(f"{label}: expected {open_ch!r} at index {open_idx}")
    depth = 0
    for pos in range(open_idx, len(masked)):
        ch = masked[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return pos
    raise ValueError(f"{label}: unbalanced {open_ch}{close_ch}")


def extract_function_body(no_comments: str, masked: str, pattern: str, label: str) -> str:
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        raise ValueError(f"{label}: expected 1 match for {pattern!r}, found {len(matches)}")
    match = matches[0]
    search_from = match.end()
    if masked[match.end() - 1 : match.end()] == "(":
        close_paren = find_matching_delim(masked, match.end() - 1, "(", ")", f"{label} signature")
        search_from = close_paren + 1
    open_idx = masked.find("{", search_from)
    if open_idx < 0:
        raise ValueError(f"{label}: missing opening brace")
    close_idx = find_matching_delim(masked, open_idx, "{", "}", label)
    return no_comments[open_idx : close_idx + 1]


def check_all(source: str) -> list[str]:
    failures: list[str] = []
    no_comments = mask_swift_comments_and_strings(source, mask_strings=False)
    masked = mask_swift_comments_and_strings(source, mask_strings=True)

    def extract(pattern: str, label: str) -> str | None:
        try:
            return extract_function_body(no_comments, masked, pattern, label)
        except ValueError as exc:
            failures.append(str(exc))
            return None

    # 1. Single insert does not call synchronizeThreads or threads.append
    insert_body = extract(r"^[ \t]*func[ \t]+insertThread\(", "AppModel.insertThread")
    if insert_body is not None:
        if "appendThreadIncrementally(" not in insert_body:
            failures.append("AppModel.insertThread: must delegate to appendThreadIncrementally(_:)")
        if "synchronizeThreads(" in insert_body:
            failures.append("AppModel.insertThread: must not call synchronizeThreads()")
        if "threads.append(" in insert_body:
            failures.append("AppModel.insertThread: must not call threads.append(_:)")

    append_body = extract(r"^[ \t]*private[ \t]+func[ \t]+appendThreadIncrementally\(", "AppModel.appendThreadIncrementally")
    if append_body is not None:
        if "synchronizeThreads(" in append_body:
            failures.append("AppModel.appendThreadIncrementally: must not call synchronizeThreads()")
        if "threads.append(" in append_body:
            failures.append("AppModel.appendThreadIncrementally: must not call threads.append(_:)")
        for required in (
            "threadStorage.append(thread)",
            "threadIndex.positions[thread.id]",
            "threadIndex.projects[thread.projectID",
            "threadCells[thread.id]",
            "childCells[parentID]",
            "dockBadgeUnreadCount",
            "shelvedUnreadCount",
            "parentsWithRunningHeads",
            "controlThreadMembershipRevision &+= 1",
            "sidebarPlacementRevision &+= 1",
            "threadsRevision &+= 1",
            "auditIncrementalStateIfEnabled(",
        ):
            if required not in append_body:
                failures.append(f"AppModel.appendThreadIncrementally: missing {required!r}")

    # 2. updateThread removes the all-threads scan and updates counters incrementally
    update_body = extract(r"^[ \t]*func[ \t]+updateThread\(", "AppModel.updateThread")
    if update_body is not None:
        if "threadStorage.contains(" in update_body:
            failures.append("AppModel.updateThread: must not scan all of threadStorage")
        if "refreshShelvedUnreadCount(" in update_body:
            failures.append("AppModel.updateThread: must update shelvedUnreadCount incrementally instead of calling refreshShelvedUnreadCount()")
        for required in (
            "parentHasRunningHead(parentID)",
            "dockBadgeUnreadCount",
            "shelvedUnreadCount",
            "auditIncrementalStateIfEnabled(",
        ):
            if required not in update_body:
                failures.append(f"AppModel.updateThread: missing {required!r}")

    # 3. placementChanged ignores updatedAt/activityOrder/activityOrderDay for Hydra heads
    placement_body = extract(r"^[ \t]*private[ \t]+static[ \t]+func[ \t]+placementChanged\(", "AppModel.placementChanged")
    if placement_body is not None:
        head_guard = re.search(r"\bif\s+thread\.isHydraHead\s*\{\s*return\s+false\s*\}", placement_body)
        if head_guard is None:
            failures.append("AppModel.placementChanged: must return false early for thread.isHydraHead before activity timestamp checks")
        else:
            for field in ("updatedAt", "activityOrder", "activityOrderDay"):
                pos = placement_body.find(f"previous.{field} != thread.{field}")
                if pos < 0:
                    failures.append(f"AppModel.placementChanged: missing {field} comparison for non-head threads")
                elif pos < head_guard.start():
                    failures.append(f"AppModel.placementChanged: {field} check must come after thread.isHydraHead early return")

    # 4. updateDockBadge has no full scan and coalesces badgeLabel writes one main-queue turn later
    dock_body = extract(r"^[ \t]*func[ \t]+updateDockBadge\(", "AppModel.updateDockBadge")
    if dock_body is not None:
        if "dockBadgeUnreadCount" not in dock_body:
            failures.append("AppModel.updateDockBadge: must read incremental dockBadgeUnreadCount")
        if "threadStorage" in dock_body or ".count {" in dock_body or re.search(r"\bfor\s+", dock_body):
            failures.append("AppModel.updateDockBadge: must not scan threadStorage")
        if "dockBadgeUpdateScheduled" not in dock_body:
            failures.append("AppModel.updateDockBadge: must coalesce updates via dockBadgeUpdateScheduled")
        async_pos = dock_body.find("DispatchQueue.main.async")
        badge_pos = dock_body.find("dockTile.badgeLabel =")
        latest_pos = dock_body.find("self.dockBadgeUnreadCount")
        if async_pos < 0:
            failures.append("AppModel.updateDockBadge: must dispatch dockTile.badgeLabel write via DispatchQueue.main.async")
        elif badge_pos < 0 or badge_pos < async_pos:
            failures.append("AppModel.updateDockBadge: dockTile.badgeLabel write must occur inside DispatchQueue.main.async")
        elif latest_pos < 0 or latest_pos < async_pos or latest_pos > badge_pos:
            failures.append("AppModel.updateDockBadge: must re-read self.dockBadgeUnreadCount inside DispatchQueue.main.async before writing badgeLabel")

    # 5. updateTaskSleepPrevention makes a single pass over runtimes
    sleep_body = extract(r"^[ \t]*func[ \t]+updateTaskSleepPrevention\(", "AppModel.updateTaskSleepPrevention")
    if sleep_body is not None:
        if "runtimes.values.contains" in sleep_body:
            failures.append("AppModel.updateTaskSleepPrevention: must not make extra runtimes.values.contains passes")
        if "for (id, runtime) in runtimes" not in sleep_body:
            failures.append("AppModel.updateTaskSleepPrevention: missing single-pass loop over runtimes")

    # 6. releaseExcessIdleRuntimes returns early under target and does not sort every runtime
    runtime_for_body = extract(r"^[ \t]*func[ \t]+runtime\(", "AppModel.runtime(for:)")
    if runtime_for_body is not None:
        if not re.search(r"\bruntimes\.count\s*>\s*Self\.defaultRuntimeCapacityLimit\b", runtime_for_body):
            failures.append("AppModel.runtime(for:): must skip scheduling releaseExcessIdleRuntimes while runtimes.count <= target")

    excess_body = extract(r"^[ \t]*private[ \t]+func[ \t]+releaseExcessIdleRuntimes\(", "AppModel.releaseExcessIdleRuntimes")
    if excess_body is not None:
        if not re.search(r"^\{\s*guard\s+runtimes\.count\s*>\s*limit\s+else\s*\{", excess_body):
            failures.append("AppModel.releaseExcessIdleRuntimes: must return early when runtimes.count <= limit")
        if ".sorted" in excess_body:
            failures.append("AppModel.releaseExcessIdleRuntimes: must not sort all runtimes on every call")
        if "canReleaseIdleRuntime(" not in excess_body:
            failures.append("AppModel.releaseExcessIdleRuntimes: must filter eligible victims with canReleaseIdleRuntime(_:)")

    # 7. releaseIdleRuntime allows finished head release, guards background tasks, clears TimelineBlockCache
    can_release_body = extract(r"^[ \t]*private[ \t]+func[ \t]+canReleaseIdleRuntime\(", "AppModel.canReleaseIdleRuntime")
    if can_release_body is not None:
        for required in (
            "thread.isHydraHead && thread.hydra?.status != .running",
            "!thread.isInPanel",
            "!runtime.isRunning",
            "runtime.backgroundTasks.isEmpty",
            "!Self.hasActiveTasks(runtime)",
            "runtime.approvals.isEmpty",
            "runtime.questions.isEmpty",
            "runtime.holdsOnlyPersistedState",
        ):
            if required not in can_release_body:
                failures.append(f"AppModel.canReleaseIdleRuntime: missing guard {required!r}")

    release_body = extract(r"^[ \t]*func[ \t]+releaseIdleRuntime\(", "AppModel.releaseIdleRuntime")
    if release_body is not None:
        for required in (
            "canReleaseIdleRuntime(id)",
            "runtime.unsavedSnapshot() != nil",
            "TimelineBlockCache.removeThread(id)",
        ):
            if required not in release_body:
                failures.append(f"AppModel.releaseIdleRuntime: missing {required!r}")

    memory_body = extract(r"^[ \t]*private[ \t]+func[ \t]+handleMemoryPressure\(", "AppModel.handleMemoryPressure")
    if memory_body is not None:
        if "TimelineBlockCache.removeAll()" not in memory_body:
            failures.append("AppModel.handleMemoryPressure: must call TimelineBlockCache.removeAll()")
        if "if cueSnapshots.count > 1" not in memory_body or "else if !cueSnapshots.isEmpty" not in memory_body:
            failures.append("AppModel.handleMemoryPressure: must guard cueSnapshots mutations so unchanged/empty dictionaries write nothing")

    # 8. applyPair respects settings.hydraDefaultEnabled
    apply_pair_body = extract(r"^[ \t]*private[ \t]+func[ \t]+applyPair\(", "AppModel.applyPair")
    if apply_pair_body is not None:
        if not re.search(r"\bthread\.hydraEnabled\s*=\s*settings\.hydraDefaultEnabled\b", apply_pair_body):
            failures.append("AppModel.applyPair: must set thread.hydraEnabled = settings.hydraDefaultEnabled")
        if re.search(r"\bthread\.hydraEnabled\s*=\s*true\b", apply_pair_body):
            failures.append("AppModel.applyPair: must not hardcode thread.hydraEnabled = true")

    # 9. completeThreadDeletion unmarks ephemeral worktree after removal
    deletion_body = extract(r"^[ \t]*private[ \t]+func[ \t]+completeThreadDeletion\(", "AppModel.completeThreadDeletion")
    if deletion_body is not None:
        remove_marker = "try await Git(root.path).removeWorktree(at: copy, force: item.patchBase != nil)"
        unmark_marker = "WorkingTreeWatch.unmarkEphemeral(URL(fileURLWithPath: copy))"
        remove_pos = deletion_body.find(remove_marker)
        unmark_pos = deletion_body.find(unmark_marker)
        if remove_pos < 0:
            failures.append(f"AppModel.completeThreadDeletion: missing {remove_marker!r}")
        if unmark_pos < 0:
            failures.append(f"AppModel.completeThreadDeletion: missing {unmark_marker!r}")
        elif remove_pos >= 0 and unmark_pos <= remove_pos:
            failures.append("AppModel.completeThreadDeletion: unmarkEphemeral must follow removeWorktree")
        if "CheckoutClaims.deactivate(owners:" not in deletion_body or "CheckoutClaims.deactivate(owner:" in deletion_body:
            failures.append("AppModel.completeThreadDeletion: must batch-deactivate owners via CheckoutClaims.deactivate(owners:)")

    # 9b. threads(in:) tests cheap fields on threadStorage in place instead of copying every project thread
    threads_in_body = extract(r"^[ \t]*func[ \t]+threads\(\s*in\s+affiliation\s*:\s*ThreadAffiliation\s*\)", "AppModel.threads(in:)")
    if threads_in_body is not None:
        if "_ = threadsRevision" not in threads_in_body:
            failures.append("AppModel.threads(in:): must read threadsRevision once for observation")
        if re.search(r"\bthreads\s*\[", threads_in_body):
            failures.append("AppModel.threads(in:): must not index `threads[...]` per project entry; inspect threadStorage in place")
        for required in (
            "!threadStorage[index].isArchived",
            "!threadStorage[index].isHydraHead",
            "!threadStorage[index].isInPanel",
            "!threadStorage[index].isHelper",
        ):
            if required not in threads_in_body:
                failures.append(f"AppModel.threads(in:): missing in-place field guard {required!r}")

    # 9c. archive batches CheckoutClaims, computes archived set once, avoids double cancelPendingThreadCue, and guards observable dictionary removals
    archivable_body = extract(r"^[ \t]*private[ \t]+func[ \t]+archivableThreadIDs\(", "AppModel.archivableThreadIDs")
    if archivable_body is not None:
        if "return (ordered, seen)" not in archivable_body:
            failures.append("AppModel.archivableThreadIDs: must return (ordered, seen) so archive computes the archived set once")

    archive_body = extract(r"^[ \t]*func[ \t]+archive\(", "AppModel.archive")
    if archive_body is not None:
        if "Set(orderedIDs)" in archive_body:
            failures.append("AppModel.archive: must reuse the archived set from archivableThreadIDs instead of recomputing Set(orderedIDs)")
        if "CheckoutClaims.deactivate(owners:" not in archive_body or "CheckoutClaims.deactivate(owner:" in archive_body:
            failures.append("AppModel.archive: must call CheckoutClaims.deactivate(owners:) once instead of per-thread deactivate(owner:)")
        if "cancelPendingThreadCue(" in archive_body:
            failures.append("AppModel.archive: must not call cancelPendingThreadCue() directly in addition to cue cleanup")
        if "clearThreadCueStateIfNeeded(" not in archive_body:
            failures.append("AppModel.archive: must clear cue state via clearThreadCueStateIfNeeded")
        if "if autoContinue.offers[threadID] != nil || autoContinue.resumesAt[threadID] != nil" not in archive_body:
            failures.append("AppModel.archive: must guard autoContinue.dismiss(threadID) on offers/resumesAt presence")

    clear_cue_body = extract(r"^[ \t]*private[ \t]+func[ \t]+clearThreadCueStateIfNeeded\(", "AppModel.clearThreadCueStateIfNeeded")
    if clear_cue_body is not None:
        if "if cueSnapshots[threadID] != nil" not in clear_cue_body:
            failures.append("AppModel.clearThreadCueStateIfNeeded: must guard cueSnapshots removal so missing keys write nothing")
        if clear_cue_body.count("cancelPendingThreadCue()") != 1:
            failures.append("AppModel.clearThreadCueStateIfNeeded: must call cancelPendingThreadCue() exactly once")

    # 9d. selectionCells is pruned alongside the other per-thread cells on deletion
    sync_body = extract(r"^[ \t]*private[ \t]+func[ \t]+synchronizeThreads\(", "AppModel.synchronizeThreads")
    if sync_body is not None:
        if "pruneSelectionCells()" not in sync_body:
            failures.append("AppModel.synchronizeThreads: must prune selectionCells for deleted threads")

    prune_sel_body = extract(r"^[ \t]*private[ \t]+func[ \t]+pruneSelectionCells\(", "AppModel.pruneSelectionCells")
    if prune_sel_body is not None:
        if "threadIndex.positions[id] == nil" not in prune_sel_body or "selectionCells[id] = nil" not in prune_sel_body:
            failures.append("AppModel.pruneSelectionCells: must remove selectionCells entries absent from threadIndex.positions")

    discard_body = extract(r"^[ \t]*private[ \t]+func[ \t]+discardThreadState\(", "AppModel.discardThreadState")
    if discard_body is not None:
        if "selectionCells[thread.id] = nil" not in discard_body:
            failures.append("AppModel.discardThreadState: must prune selectionCells for deleted thread")
        if "clearThreadCueStateIfNeeded(" not in discard_body:
            failures.append("AppModel.discardThreadState: must use clearThreadCueStateIfNeeded to avoid unguarded cueSnapshots writes")
        if "if autoContinue.offers[thread.id] != nil || autoContinue.resumesAt[thread.id] != nil" not in discard_body:
            failures.append("AppModel.discardThreadState: must guard autoContinue.dismiss on offers/resumesAt presence")

    # 10. TIVANO_INDEX_AUDIT=1 audit path exists
    if not re.search(r'CaptureRun\.isIsolated\s*&&\s*ProcessInfo\.processInfo\.environment\["TIVANO_INDEX_AUDIT"\]\s*==\s*"1"', no_comments):
        failures.append('AppModel.swift: missing CaptureRun.isIsolated && ProcessInfo.processInfo.environment["TIVANO_INDEX_AUDIT"] == "1" guard')

    audit_body = extract(r"^[ \t]*private[ \t]+func[ \t]+auditIncrementalStateIfEnabled\(", "AppModel.auditIncrementalStateIfEnabled")
    if audit_body is not None:
        for required in (
            "guard Self.indexAuditEnabled else { return }",
            "ThreadIndex(threadStorage)",
            "threadIndex.positions",
            "threadIndex.projects",
            "threadCells",
            "childCells",
            "dockBadgeUnreadCount",
            "shelvedUnreadCount",
            "parentsWithRunningHeads",
            "assertionFailure(",
        ):
            if required not in audit_body:
                failures.append(f"AppModel.auditIncrementalStateIfEnabled: missing {required!r}")

    # 11. bootstrap warns on unresolved Hydra report refs while preserving an existing recovery alert
    bootstrap_body = extract(r"^[ \t]*func[ \t]+bootstrap\(", "AppModel.bootstrap")
    if bootstrap_body is not None:
        bootstrap_masked = mask_swift_comments_and_strings(bootstrap_body, mask_strings=True)
        switch_match = re.search(r"\bswitch\s+loadResult\b", bootstrap_masked)
        mutate_match = re.search(r"\bvar\s+didMutateLibraryThreads\s*=\s*false\b", bootstrap_masked)
        if switch_match is None:
            failures.append("AppModel.bootstrap: missing switch loadResult")
        elif mutate_match is None:
            failures.append("AppModel.bootstrap: missing var didMutateLibraryThreads = false")
        else:
            switch_open = bootstrap_masked.find("{", switch_match.end())
            if switch_open < 0:
                failures.append("AppModel.bootstrap: missing opening brace for switch loadResult")
            else:
                try:
                    switch_close = find_matching_delim(
                        bootstrap_masked, switch_open, "{", "}", "AppModel.bootstrap switch loadResult"
                    )
                except ValueError as exc:
                    failures.append(str(exc))
                else:
                    if switch_close >= mutate_match.start():
                        failures.append(
                            "AppModel.bootstrap: switch loadResult must precede var didMutateLibraryThreads = false"
                        )
                    else:
                        between = bootstrap_body[switch_close + 1 : mutate_match.start()]
                        between_masked = bootstrap_masked[switch_close + 1 : mutate_match.start()]
                        count_match = re.search(
                            r"\blet\s+(\w+)\s*=\s*loadResult\.unresolvedReportRefs\.count\b",
                            between_masked,
                        )
                        if count_match is None:
                            failures.append(
                                "AppModel.bootstrap: missing loadResult.unresolvedReportRefs.count check between switch loadResult and didMutateLibraryThreads"
                            )
                        else:
                            count_var = count_match.group(1)
                            if not re.search(rf"\bif\s+{re.escape(count_var)}\s*>\s*0\s*\{{", between_masked):
                                failures.append(
                                    f"AppModel.bootstrap: missing `if {count_var} > 0` guard for unresolvedReportRefs"
                                )
                            if f"Int64({count_var})" not in between:
                                failures.append(
                                    f"AppModel.bootstrap: must pass Int64({count_var}) for %lld format specifier"
                                )
                        localized_message = f'Chrome.localized("{UNAVAILABLE_REPORTS_MESSAGE_KEY}")'
                        if localized_message not in between:
                            failures.append(
                                "AppModel.bootstrap: missing localized unresolved sub-agent reports warning format string"
                            )
                        alert_if = re.search(r"\bif\s+alert\s*!=\s*nil\s*\{", between_masked)
                        if alert_if is None:
                            failures.append(
                                "AppModel.bootstrap: must check `if alert != nil` so an existing recovery alert is preserved"
                            )
                        else:
                            then_open = alert_if.end() - 1
                            try:
                                then_close = find_matching_delim(
                                    between_masked, then_open, "{", "}", "AppModel.bootstrap if alert != nil"
                                )
                            except ValueError as exc:
                                failures.append(str(exc))
                            else:
                                then_branch = between[then_open : then_close + 1]
                                if 'alert?.message += "\\n\\n"' not in then_branch:
                                    failures.append(
                                        'AppModel.bootstrap: `if alert != nil` branch must append "\\n\\n" + warning to alert?.message'
                                    )
                                if "alert = AppAlert(" in then_branch:
                                    failures.append(
                                        "AppModel.bootstrap: `if alert != nil` branch must not overwrite existing alert"
                                    )
                                else_match = re.match(r"\s*else\s*\{", between_masked[then_close + 1 :])
                                if else_match is None:
                                    failures.append(
                                        "AppModel.bootstrap: missing `else` branch setting AppAlert when alert is nil"
                                    )
                                else:
                                    else_open = then_close + 1 + else_match.end() - 1
                                    try:
                                        else_close = find_matching_delim(
                                            between_masked, else_open, "{", "}", "AppModel.bootstrap else alert"
                                        )
                                    except ValueError as exc:
                                        failures.append(str(exc))
                                    else:
                                        else_branch = between[else_open : else_close + 1]
                                        expected_alert = f'alert = AppAlert(title: "{UNAVAILABLE_REPORTS_TITLE_KEY}", message:'
                                        if expected_alert not in else_branch:
                                            failures.append(
                                                f"AppModel.bootstrap: else branch must set {expected_alert!r}"
                                            )

    return failures


def format_specifiers(text: str) -> list[str]:
    return FORMAT_SPECIFIER_RE.findall(FORMAT_LITERAL_RE.sub("", text))


def check_catalog(catalog: object) -> list[str]:
    failures: list[str] = []
    if not isinstance(catalog, dict):
        return ["Localizable.xcstrings: root JSON value must be an object"]
    strings = catalog.get("strings")
    if not isinstance(strings, dict) or not strings:
        return ['Localizable.xcstrings: missing non-empty "strings" object']

    expected_keys = (
        (UNAVAILABLE_REPORTS_TITLE_KEY, []),
        (UNAVAILABLE_REPORTS_MESSAGE_KEY, ["%lld"]),
    )
    for key, expected_specs in expected_keys:
        if format_specifiers(key) != expected_specs:
            failures.append(
                f"Localizable.xcstrings: key {key!r} specifiers {format_specifiers(key)!r} != {expected_specs!r}"
            )
        entry = strings.get(key)
        if not isinstance(entry, dict):
            failures.append(f"Localizable.xcstrings: missing entry for {key!r}")
            continue
        if entry.get("extractionState") != "manual":
            failures.append(
                f'Localizable.xcstrings: {key!r} must set "extractionState": "manual"'
            )
        localizations = entry.get("localizations")
        if not isinstance(localizations, dict):
            failures.append(f"Localizable.xcstrings: {key!r} missing localizations object")
            continue
        for locale in REQUIRED_LOCALES:
            if locale not in localizations:
                failures.append(f"Localizable.xcstrings: {key!r} missing {locale!r} localization")
        for locale, localization in localizations.items():
            if not isinstance(localization, dict):
                failures.append(
                    f"Localizable.xcstrings: {key!r} localization {locale!r} must be an object"
                )
                continue
            unit = localization.get("stringUnit")
            if not isinstance(unit, dict):
                failures.append(
                    f"Localizable.xcstrings: {key!r} ({locale}) missing stringUnit"
                )
                continue
            if unit.get("state") != "translated":
                failures.append(
                    f'Localizable.xcstrings: {key!r} ({locale}) must have state "translated"'
                )
            value = unit.get("value")
            if not isinstance(value, str) or not value.strip():
                failures.append(
                    f"Localizable.xcstrings: {key!r} ({locale}) must have a non-empty translated value"
                )
                continue
            actual_specs = format_specifiers(value)
            if actual_specs != expected_specs:
                failures.append(
                    f"Localizable.xcstrings: {key!r} ({locale}) format specifiers {actual_specs!r} do not match {expected_specs!r}"
                )

    return failures


def load_catalog(path: Path) -> dict[str, object]:
    raw = read_required(path)
    try:
        parsed = json.loads(raw)
    except ValueError as exc:
        fail(f"{path.relative_to(ROOT)} is not valid JSON: {exc}")
    if not isinstance(parsed, dict):
        fail(f"{path.relative_to(ROOT)} root JSON value must be an object")
    return parsed


def mutate_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        fail(f"negative control {label}: expected 1 occurrence of {old!r}, found {count}")
    return text.replace(old, new, 1)


def run_negative_controls(source: str, catalog: dict[str, object]) -> None:
    controls = (
        (
            "insertThread calling threads.append",
            "    func insertThread(_ thread: ChatThread) {\n        appendThreadIncrementally(thread)\n        scheduleSave()\n    }",
            "    func insertThread(_ thread: ChatThread) {\n        threads.append(thread)\n        scheduleSave()\n    }",
        ),
        (
            "updateDockBadge scanning threadStorage",
            "        let unread = dockBadgeUnreadCount",
            "        let unread = threadStorage.count { $0.hasUnread && !$0.isArchived && !$0.isInPanel }",
        ),
        (
            "updateDockBadge writing badgeLabel synchronously",
            "        dockBadgeUpdateScheduled = true\n        DispatchQueue.main.async { [weak self] in\n            guard let self else { return }\n            self.dockBadgeUpdateScheduled = false\n            guard let dockTile = NSApp?.dockTile else { return }\n            let latest = self.dockBadgeUnreadCount\n            guard latest != self.lastDockBadgeUnread else { return }\n            self.lastDockBadgeUnread = latest\n            dockTile.badgeLabel = latest > 0 ? String(latest) : nil\n        }",
            "        lastDockBadgeUnread = unread\n        NSApp?.dockTile.badgeLabel = unread > 0 ? String(unread) : nil",
        ),
        (
            "threads(in:) copying every project thread via threads[$0]",
            "        for index in indices {\n            guard !threadStorage[index].isArchived,",
            "        let _ = indices.map { threads[$0] }\n        for index in indices {\n            guard !threadStorage[index].isArchived,",
        ),
        (
            "archive looping CheckoutClaims.deactivate(owner:)",
            "        CheckoutClaims.deactivate(owners: collectedSet)",
            "        for threadID in orderedIDs { CheckoutClaims.deactivate(owner: threadID) }",
        ),
        (
            "archive calling cancelPendingThreadCue twice",
            "            runtime?.stopSession()\n            clearThreadCueStateIfNeeded(threadID, runtime: runtime)",
            "            runtime?.cancelPendingThreadCue()\n            runtime?.stopSession()\n            clearThreadCueStateIfNeeded(threadID, runtime: runtime)",
        ),
        (
            "archive unguarded autoContinue.dismiss",
            "            if autoContinue.offers[threadID] != nil || autoContinue.resumesAt[threadID] != nil {\n                autoContinue.dismiss(threadID)\n            }",
            "            autoContinue.dismiss(threadID)",
        ),
        (
            "clearThreadCueStateIfNeeded unguarded cueSnapshots removal",
            "        if cueSnapshots[threadID] != nil {\n            cueSnapshots.removeValue(forKey: threadID)\n        }",
            "        cueSnapshots.removeValue(forKey: threadID)",
        ),
        (
            "handleMemoryPressure unguarded cueSnapshots.removeAll",
            "        } else if !cueSnapshots.isEmpty {\n            cueSnapshots.removeAll()\n        }",
            "        } else {\n            cueSnapshots.removeAll()\n        }",
        ),
        (
            "synchronizeThreads omitting pruneSelectionCells",
            "        syncChildCells()\n        pruneSelectionCells()",
            "        syncChildCells()",
        ),
        (
            "releaseExcessIdleRuntimes sorting all runtimes",
            "        for id in runtimes.keys where canReleaseIdleRuntime(id) {",
            "        let candidates = runtimes.keys.sorted { (runtimeLastAccess[$0] ?? fallback) < (runtimeLastAccess[$1] ?? fallback) }\n        for id in candidates where canReleaseIdleRuntime(id) {",
        ),
        (
            "applyPair forcing thread.hydraEnabled = true",
            "        thread.hydraEnabled = settings.hydraDefaultEnabled",
            "        thread.hydraEnabled = true",
        ),
        (
            "completeThreadDeletion omitting unmarkEphemeral",
            "                    WorkingTreeWatch.unmarkEphemeral(URL(fileURLWithPath: copy))\n",
            "",
        ),
        (
            "missing TIVANO_INDEX_AUDIT guard",
            'ProcessInfo.processInfo.environment["TIVANO_INDEX_AUDIT"] == "1"',
            "false",
        ),
        (
            "bootstrap omitting unresolvedReportRefs warning",
            "        let unavailable = loadResult.unresolvedReportRefs.count\n",
            "        let unavailable = 0\n",
        ),
        (
            "bootstrap overwriting existing recovery alert",
            '            if alert != nil {\n                alert?.message += "\\n\\n" + warning\n            } else {\n                alert = AppAlert(title: "Some sub-agent reports are unavailable", message: warning)\n            }',
            '            alert = AppAlert(title: "Some sub-agent reports are unavailable", message: warning)',
        ),
    )
    for label, old, new in controls:
        mutated = mutate_once(source, old, new, label)
        if not check_all(mutated):
            fail(f"negative control failed: did not catch {label}")

    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        fail("negative control setup: Localizable.xcstrings missing strings object")
    minimal_strings = {
        UNAVAILABLE_REPORTS_TITLE_KEY: copy.deepcopy(strings[UNAVAILABLE_REPORTS_TITLE_KEY]),
        UNAVAILABLE_REPORTS_MESSAGE_KEY: copy.deepcopy(strings[UNAVAILABLE_REPORTS_MESSAGE_KEY]),
    }

    missing_title = {
        "strings": {
            UNAVAILABLE_REPORTS_MESSAGE_KEY: copy.deepcopy(
                minimal_strings[UNAVAILABLE_REPORTS_MESSAGE_KEY]
            )
        }
    }
    if not check_catalog(missing_title):
        fail("negative control failed: did not catch missing unavailable reports title localization")

    missing_message = {
        "strings": {
            UNAVAILABLE_REPORTS_TITLE_KEY: copy.deepcopy(
                minimal_strings[UNAVAILABLE_REPORTS_TITLE_KEY]
            )
        }
    }
    if not check_catalog(missing_message):
        fail("negative control failed: did not catch missing unavailable reports message localization")

    wrong_specifier = {"strings": copy.deepcopy(minimal_strings)}
    zh_unit = wrong_specifier["strings"][UNAVAILABLE_REPORTS_MESSAGE_KEY]["localizations"]["zh-Hans"]["stringUnit"]
    zh_unit["value"] = zh_unit["value"].replace("%lld", "%d")
    if not check_catalog(wrong_specifier):
        fail("negative control failed: did not catch mismatched %lld format specifier in Localizable.xcstrings")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    source = read_required(APP_MODEL)
    catalog = load_catalog(CATALOG)
    failures = check_all(source) + check_catalog(catalog)
    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        return 1
    run_negative_controls(source, catalog)
    print(
        "OK: AppModel incremental bookkeeping, finished-head release, applyPair, "
        "unmarkEphemeral, index audit, and unresolved Hydra report startup warning checks passed"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
