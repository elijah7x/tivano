#!/usr/bin/env python3
"""Offline guard for the Hydra per-request round budget, idle-stall guard, read-only heads, and protected path exemptions."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODELS = ROOT / 'Tivano/Core/Models/Hydra.swift'
PROMPTS_V2 = ROOT / 'Tivano/Core/Models/HydraPrompts+V2.swift'
RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
APP_HYDRA = ROOT / 'Tivano/App/AppModel+Hydra.swift'
APP_HYDRA2 = ROOT / 'Tivano/App/AppModel+Hydra2.swift'
APP_HYDRA_BACKUP = ROOT / 'Tivano/App/AppModel+HydraBackup.swift'


def function_body(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('{', start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def call_expression(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('(', start)
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '(':
            depth += 1
        elif text[index] == ')':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def all_call_expressions(text, marker):
    calls = []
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


def require_markers(body, markers, scope, failures):
    for name, marker in markers.items():
        if marker not in body:
            failures.append(f'{scope} is missing the {name} marker: {marker}')


def returns_bool(fn_body):
    if fn_body is None:
        return False
    opening = fn_body.find('{')
    if opening < 0:
        return False
    return re.search(r'->\s*Bool\b', fn_body[:opening]) is not None


def extract_protection_slice(backup_text):
    roots_pos = backup_text.find('func hydraProtectedRoots(')
    protected_struct = function_body(backup_text, 'struct HydraProtectedPaths')
    if roots_pos < 0 or protected_struct is None:
        return None
    start = backup_text.rfind('\n', 0, roots_pos)
    start = 0 if start < 0 else start + 1
    end = backup_text.index(protected_struct) + len(protected_struct)

    extra_blocks = []
    owned_fn = function_body(backup_text, 'func hydraOwnedFiles(')
    owned_end = (backup_text.index(owned_fn) + len(owned_fn)) if owned_fn is not None else 0
    listing_pos = backup_text.find('func hydraFileListing(')
    listing_start = backup_text.rfind('\n', 0, listing_pos) if listing_pos >= 0 else len(backup_text)

    for region in (backup_text[owned_end:start], backup_text[end:listing_start]):
        for match in re.finditer(r'^[ \t]*nonisolated\s+static\s+func\b', region, re.MULTILINE):
            block = function_body(region[match.start():], match.group(0))
            if block is not None:
                extra_blocks.append(block)

    core = backup_text[start:end]
    if extra_blocks:
        return '\n\n'.join([core, *extra_blocks])
    return core


def resolve_swiftc_command():
    try:
        probe = subprocess.run(
            ['xcrun', '--find', 'swiftc'],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except FileNotFoundError:
        probe = None
    except subprocess.TimeoutExpired:
        return None, 'timed out locating swiftc via xcrun'
    if probe is not None and probe.returncode == 0 and probe.stdout.strip():
        return ['xcrun', 'swiftc'], None
    fallback = shutil.which('swiftc')
    if fallback:
        return [fallback], None
    detail = f' ({probe.stderr.strip()})' if probe is not None and probe.stderr.strip() else ''
    return None, f'swiftc is required for behavioural round-budget checks but was not found{detail}'


REPORT_STUBS = r'''
struct HydraHeadInfo {
    enum Status: Equatable {
        case running
        case completed
        case failed
        case stopped
    }

    enum StopReason: Equatable {
        case stalled
        case budget
    }
}

struct HydraLanding: Equatable {
    struct File: Equatable {
        var path: String
        var additions: Int = 0
        var deletions: Int = 0
    }

    var files: [File] = []
    var conflicts: [String] = []
    var droppedBuildOutputFiles = 0
    var patchPath: String? = nil
    var error: String? = nil

    var isEmpty: Bool { files.isEmpty && patchPath == nil && error == nil }
    var landed: Bool { !files.isEmpty && patchPath == nil && error == nil }
}

struct HydraReport {
    var status: HydraHeadInfo.Status
    var stopReason: HydraHeadInfo.StopReason? = nil
    var landing: HydraLanding? = nil
    var copyPath: String? = "/copy"
    var startupFailure = false
    var readOnly = false
    var changedInPlace = false
    var toolCalls = 0
    var text = ""
}
'''

REPORT_CHECKS = r'''
        let landedWork = HydraLanding(files: [HydraLanding.File(path: "Tivano/Core/Models/Hydra.swift", additions: 5, deletions: 2)])
        let failedEmpty = HydraReport(status: .failed, landing: nil)
        let stoppedEmpty = HydraReport(status: .stopped, landing: nil)
        let completedEmpty = HydraReport(status: .completed, landing: nil)
        let runningEmpty = HydraReport(status: .running, landing: nil)
        let failedLanded = HydraReport(status: .failed, landing: landedWork)
        let stoppedLanded = HydraReport(status: .stopped, landing: landedWork)

        precondition(failedEmpty.producedNothing, "failed head with nil landing must count as producedNothing")
        precondition(stoppedEmpty.producedNothing, "stopped head with nil landing must count as producedNothing")
        precondition(!completedEmpty.producedNothing, "completed head must not count as producedNothing")
        precondition(!runningEmpty.producedNothing, "running head must not count as producedNothing")
        precondition(!failedLanded.producedNothing, "failed head with a landing must not count as producedNothing")
        precondition(!stoppedLanded.producedNothing, "stopped head with a landing must not count as producedNothing")

        let inPlaceFailed = HydraReport(status: .failed, landing: nil, copyPath: nil)
        let inPlaceStopped = HydraReport(status: .stopped, landing: nil, copyPath: nil)
        let inPlaceStartupFailure = HydraReport(status: .failed, landing: nil, copyPath: nil, startupFailure: true)
        precondition(!inPlaceFailed.producedNothing, "an in-place head may have edited the checkout: it must not count as producedNothing")
        precondition(!inPlaceStopped.producedNothing, "a stopped in-place head must not count as producedNothing")
        precondition(inPlaceStartupFailure.producedNothing, "an in-place head that failed before any tool ran changed nothing")
        precondition(!HydraPrompts.refundsRound([failedEmpty, inPlaceFailed]), "a round with an in-place failed head must not refund")

        let readOnlyFailed = HydraReport(status: .failed, landing: nil, copyPath: nil, readOnly: true)
        let readOnlyStopped = HydraReport(status: .stopped, landing: nil, copyPath: nil, readOnly: true)
        let readOnlyCompleted = HydraReport(status: .completed, landing: nil, copyPath: nil, readOnly: true)
        precondition(readOnlyFailed.producedNothing, "failed read-only head with copyPath == nil must count as producedNothing")
        precondition(readOnlyStopped.producedNothing, "stopped read-only head with copyPath == nil must count as producedNothing")
        precondition(!readOnlyCompleted.producedNothing, "completed read-only head must not count as producedNothing")
        precondition(HydraPrompts.refundsRound([readOnlyFailed, readOnlyStopped]), "all failed/stopped read-only heads must refund")
        precondition(!HydraPrompts.refundsRound([readOnlyFailed, inPlaceFailed]), "mixing read-only failure with in-place write failure must not refund")

        precondition(!HydraPrompts.refundsRound([]), "empty report list must not refund a round")
        precondition(HydraPrompts.refundsRound([failedEmpty]), "single failed empty report must refund")
        precondition(HydraPrompts.refundsRound([failedEmpty, stoppedEmpty]), "all failed/stopped empty reports must refund")
        precondition(!HydraPrompts.refundsRound([failedEmpty, completedEmpty]), "any completed report must prevent refund")
        precondition(!HydraPrompts.refundsRound([failedEmpty, failedLanded]), "any landed report must prevent refund")

        let completedLanded = HydraReport(status: .completed, landing: landedWork, copyPath: "/copy")
        let unappliedPatchLanding = HydraReport(
            status: .completed,
            landing: HydraLanding(files: [HydraLanding.File(path: "a.swift", additions: 1, deletions: 0)], patchPath: "/tmp/a.patch"),
            copyPath: "/copy"
        )
        let erroredLanding = HydraReport(
            status: .completed,
            landing: HydraLanding(error: "git apply failed"),
            copyPath: "/copy"
        )
        let inPlaceWriteCompleted = HydraReport(status: .completed, landing: nil, copyPath: nil, readOnly: false, changedInPlace: true)
        let inPlaceNoChangeCompleted = HydraReport(status: .completed, landing: nil, copyPath: nil, readOnly: false, changedInPlace: false)
        let readOnlyCopyCompleted = HydraReport(status: .completed, landing: nil, copyPath: "/copy", readOnly: true)
        let isolatedEmptyLanding = HydraReport(status: .completed, landing: HydraLanding(), copyPath: "/copy")
        let isolatedNilLanding = HydraReport(status: .completed, landing: nil, copyPath: "/copy")

        precondition(HydraPrompts.roundProgressed([completedLanded]), "landed changes must count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([unappliedPatchLanding]), "unapplied patch landing must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([erroredLanding]), "errored landing must not count as roundProgressed")
        precondition(HydraPrompts.roundProgressed([inPlaceWriteCompleted]), "completed in-place write head that changed files must count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([inPlaceNoChangeCompleted]), "completed in-place write head with no disk changes must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([readOnlyCompleted]), "completed read-only head must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([readOnlyCopyCompleted]), "completed read-only head with copy must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([isolatedEmptyLanding]), "isolated head with empty landing must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([isolatedNilLanding]), "isolated head with nil landing must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([inPlaceFailed]), "failed in-place head must not count as roundProgressed")
        precondition(!HydraPrompts.roundProgressed([]), "empty report list must not count as roundProgressed")
        precondition(HydraPrompts.roundProgressed([readOnlyCompleted, completedLanded]), "batch with read-only plus landed changes must count as roundProgressed")
        precondition(HydraPrompts.roundProgressed([isolatedEmptyLanding, inPlaceWriteCompleted]), "batch with empty isolated head plus completed in-place writer must count as roundProgressed")
'''

HARNESS_MAIN = r'''
@main
enum HydraRoundBudgetChecks {
    static func main() {
        var budget = HydraDelegationBudget()
        precondition(HydraPrompts.maxDelegationRounds == 20, "expected maxDelegationRounds == 20")
        precondition(HydraDelegationBudget.maxRefundedRounds == 4, "expected maxRefundedRounds == 4")
        precondition(HydraDelegationBudget.maxIdleRounds == 3, "expected maxIdleRounds == 3")
        precondition(budget.remainingRounds == 20, "fresh budget must start with 20 remaining rounds")
        precondition(budget.idleRounds == 0 && !budget.stalledByIdleRounds && !budget.nearIdleStall, "fresh budget must have zero idle rounds")

        var chargedGeneration = budget.generation
        for round in 0..<HydraPrompts.maxDelegationRounds {
            precondition(budget.canDelegate, "fresh budget must allow delegation before charge \(round + 1)")
            precondition(budget.remainingRounds == 20 - round, "remainingRounds must be \(20 - round) before charge \(round + 1)")
            chargedGeneration = budget.chargeRound()
            precondition(budget.rounds == round + 1, "rounds must be \(round + 1) after charge, got \(budget.rounds)")
            precondition(budget.remainingRounds == 20 - (round + 1), "remainingRounds must decrement after charge \(round + 1)")
            precondition(chargedGeneration == budget.generation, "chargeRound must return current generation")
        }
        precondition(budget.rounds == 20 && budget.remainingRounds == 0, "expected 20 charged rounds and 0 remaining")
        precondition(!budget.canDelegate, "budget must refuse delegation after 20 charges")

        for refundIndex in 1...HydraDelegationBudget.maxRefundedRounds {
            precondition(budget.refundRound(generation: chargedGeneration), "refund #\(refundIndex) with current generation must succeed")
            precondition(budget.rounds == 19 && budget.refunds == refundIndex, "refund #\(refundIndex) must set rounds=19 and refunds=\(refundIndex)")
            precondition(budget.remainingRounds == 1 && budget.canDelegate, "refund #\(refundIndex) must restore 1 remaining round")
            precondition(budget.chargeRound() == chargedGeneration, "charge after refund #\(refundIndex) must keep current generation")
            precondition(budget.rounds == 20 && budget.remainingRounds == 0 && !budget.canDelegate, "charging after refund #\(refundIndex) must hit cap again")
        }

        precondition(!budget.refundRound(generation: chargedGeneration), "fifth refund in the same request must be refused (max 4)")
        precondition(budget.rounds == 20 && budget.refunds == 4 && !budget.canDelegate && budget.remainingRounds == 0, "refused fifth refund must leave state unchanged")

        _ = budget.refuse("blocked")
        __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: chargedGeneration, progressed: false)
        let generationBeforeNonUser = budget.generation
        budget.beginTurn(userAuthored: false)
        precondition(budget.rounds == 20, "beginTurn(userAuthored: false) must keep rounds")
        precondition(budget.refunds == 4, "beginTurn(userAuthored: false) must keep refunds")
        precondition(budget.refusals == 1, "beginTurn(userAuthored: false) must keep refusals")
        precondition(budget.idleRounds == 1, "beginTurn(userAuthored: false) must keep idleRounds")
        precondition(budget.generation == generationBeforeNonUser, "beginTurn(userAuthored: false) must keep generation")
        precondition(!budget.canDelegate, "beginTurn(userAuthored: false) must not re-enable delegation at cap")

        let staleGeneration = chargedGeneration
        budget.beginTurn(userAuthored: true)
        precondition(budget.rounds == 0, "beginTurn(userAuthored: true) must reset rounds")
        precondition(budget.refunds == 0, "beginTurn(userAuthored: true) must reset refunds")
        precondition(budget.refusals == 0, "beginTurn(userAuthored: true) must reset refusals")
        precondition(budget.idleRounds == 0, "beginTurn(userAuthored: true) must reset idleRounds")
        precondition(!budget.stalledByIdleRounds && !budget.nearIdleStall, "beginTurn(userAuthored: true) must clear idle stall flags")
        precondition(budget.generation != staleGeneration, "beginTurn(userAuthored: true) must advance generation")
        precondition(budget.canDelegate && budget.remainingRounds == 20, "beginTurn(userAuthored: true) must restore full delegation budget")

        precondition(!budget.refundRound(generation: budget.generation), "refund with 0 rounds must be refused")
        precondition(budget.rounds == 0 && budget.refunds == 0, "refused zero-round refund must leave state unchanged")

        let freshGeneration = budget.chargeRound()
        precondition(freshGeneration == budget.generation && freshGeneration != staleGeneration, "charge after reset must carry new generation")
        precondition(!budget.refundRound(generation: staleGeneration), "refund with stale generation must be refused")
        precondition(budget.rounds == 1 && budget.refunds == 0, "stale refund must not mutate rounds or refunds")
        precondition(budget.refundRound(generation: freshGeneration), "refund with fresh generation must succeed")
        precondition(budget.rounds == 0 && budget.refunds == 1, "fresh refund must decrement rounds and increment refunds")

        // cancelCharge(generation:) returns rounds without spending refunds and rejects 0 rounds or stale generations
        let beforeCancelResetGen = budget.generation
        budget.beginTurn(userAuthored: true)
        __CANCEL_ZERO__
        precondition(budget.rounds == 0 && budget.refunds == 0, "cancelCharge at 0 rounds must leave state unchanged")

        let cancelGen = budget.chargeRound()
        precondition(budget.rounds == 1 && budget.refunds == 0, "charge before cancelCharge must set rounds=1")
        __CANCEL_STALE__
        precondition(budget.rounds == 1 && budget.refunds == 0, "cancelCharge with stale generation must leave rounds and refunds unchanged")
        __CANCEL_VALID__
        precondition(budget.rounds == 0 && budget.refunds == 0 && budget.remainingRounds == 20, "cancelCharge must decrement rounds without incrementing refunds")

        for _ in 0..<6 {
            let gen = budget.chargeRound()
            __CANCEL_LOOP_VALID__
        }
        precondition(budget.rounds == 0 && budget.refunds == 0 && budget.remainingRounds == 20 && budget.canDelegate, "repeated cancelCharge must never consume refund quota")

        // Consecutive idle rounds: 2 -> nearIdleStall, 3 -> stalledByIdleRounds + !canDelegate + remainingRounds == 0
        let prevGen = budget.generation
        budget.beginTurn(userAuthored: true)
        __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: prevGen, progressed: false)
        precondition(budget.idleRounds == 0 && !budget.nearIdleStall && !budget.stalledByIdleRounds, "stale generation recordRoundOutcome must be ignored")

        let idleGen1 = budget.chargeRound()
        __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: idleGen1, progressed: false)
        precondition(budget.idleRounds == 1 && !budget.nearIdleStall && !budget.stalledByIdleRounds && budget.canDelegate && budget.remainingRounds == 19, "1 idle round must not stall or warn")

        let idleGen2 = budget.chargeRound()
        __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: idleGen2, progressed: false)
        precondition(budget.idleRounds == 2 && budget.nearIdleStall && !budget.stalledByIdleRounds && budget.canDelegate && budget.remainingRounds == 18, "2 consecutive idle rounds must set nearIdleStall == true while still allowing delegation")

        let idleGen3 = budget.chargeRound()
        __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: idleGen3, progressed: false)
        precondition(budget.idleRounds == 3 && budget.stalledByIdleRounds && !budget.canDelegate && budget.remainingRounds == 0, "3 consecutive idle rounds must trigger stalledByIdleRounds, block delegation, and zero remainingRounds")

        budget.beginTurn(userAuthored: false)
        precondition(budget.stalledByIdleRounds && !budget.canDelegate && budget.remainingRounds == 0, "non-user turn must not clear idle stall")

        // Multi-stage progression (> 10 rounds) via progressed: true and recordLeadProgress()
        budget.beginTurn(userAuthored: true)
        for stage in 0..<5 {
            let g1 = budget.chargeRound()
            __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: g1, progressed: false)
            precondition(budget.idleRounds == 1 && !budget.nearIdleStall && budget.canDelegate, "stage \(stage) idle 1")

            let g2 = budget.chargeRound()
            __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: g2, progressed: false)
            precondition(budget.idleRounds == 2 && budget.nearIdleStall && budget.canDelegate, "stage \(stage) idle 2 must set nearIdleStall")

            if stage % 2 == 0 {
                let g3 = budget.chargeRound()
                __OUTCOME_PREFIX__budget.recordRoundOutcome(generation: g3, progressed: true)
            } else {
                budget.recordLeadProgress()
            }
            precondition(budget.idleRounds == 0 && !budget.nearIdleStall && !budget.stalledByIdleRounds && budget.canDelegate, "progress in stage \(stage) must reset idleRounds to 0")
        }
        precondition(budget.rounds == 13 && budget.remainingRounds == 7 && budget.canDelegate && !budget.stalledByIdleRounds, "interleaved progress must allow > 10 rounds of multi-stage delegation")
__REPORT_CHECKS__
    }
}
'''

PATH_HARNESS_TEMPLATE = r'''
import Foundation

enum StoragePaths {
    static let root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Tivano", isDirectory: true)
    }()

    static let taskWorkspacesRoot: URL = root.appendingPathComponent("task-workspaces", isDirectory: true)
}

enum Storage {
    static let worktreesDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tivano", isDirectory: true)
        .appendingPathComponent("worktrees", isDirectory: true)

    static let patchesDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tivano", isDirectory: true)
        .appendingPathComponent("patches", isDirectory: true)
}

enum LoginEnvironment {
    static let homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
}

enum AppInfo {
    static let libraryName = "Tivano"
    static let stateDirectoryName = ".tivano"
}

__HYDRA_PATHS__

@MainActor
final class AppModel {}

extension AppModel {
__PROTECTION_SLICE__
}

@main
enum HydraPathProtectionChecks {
    static func main() {
        let home = HydraPaths.canonical(FileManager.default.homeDirectoryForCurrentUser.path)
        let support = HydraPaths.canonical(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        )
        let taskWorkspaces = HydraPaths.canonical(StoragePaths.taskWorkspacesRoot.path)
        let protected = AppModel.HydraProtectedPaths()

        // Allowed: chat worktree and its subfiles
        precondition(
            !protected.isProtected("\(home)/.tivano/worktrees/novis-82060d83", allowingHome: false),
            "~/.tivano/worktrees/novis-82060d83 must return false (allowed)"
        )
        precondition(
            !protected.isProtected("\(home)/.tivano/worktrees/novis-82060d83/Tivano/Core/Models/Hydra.swift", allowingHome: false),
            "subfile under ~/.tivano/worktrees/novis-82060d83 must return false (allowed)"
        )
        precondition(
            !protected.isProtected("~/.tivano/worktrees/novis-82060d83", allowingHome: false),
            "tilde path ~/.tivano/worktrees/novis-82060d83 must return false (allowed)"
        )
        precondition(
            !protected.isProtected("~/.tivano/worktrees/novis-82060d83/README.md", allowingHome: false),
            "tilde subfile under ~/.tivano/worktrees/novis-82060d83 must return false (allowed)"
        )
        precondition(
            !protected.isProtected("\(home)/.tivano/worktrees/novis-82060d83", allowingHome: true, includeSystemRoots: true),
            "~/.tivano/worktrees/novis-82060d83 must be allowed with routeHydraHead flags"
        )

        // Allowed: task-workspaces subpaths
        precondition(
            !protected.isProtected("\(taskWorkspaces)/thread-123", allowingHome: false),
            "task-workspaces child folder must return false (allowed)"
        )
        precondition(
            !protected.isProtected("\(taskWorkspaces)/thread-123/notes.md", allowingHome: false),
            "task-workspaces subfile must return false (allowed)"
        )

        // Protected: ~/.tivano, ~/.tivano/worktrees itself, ~/.tivano/patches, ~/.tivano-dev, ~/.tivano-preview
        precondition(
            protected.isProtected("\(home)/.tivano", allowingHome: false),
            "~/.tivano must return true (protected)"
        )
        precondition(
            protected.isProtected("~/.tivano", allowingHome: false),
            "tilde ~/.tivano must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano/worktrees", allowingHome: false),
            "~/.tivano/worktrees itself must return true (protected)"
        )
        precondition(
            protected.isProtected("~/.tivano/worktrees", allowingHome: false),
            "tilde ~/.tivano/worktrees itself must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano/worktrees/novis-82060d83/..", allowingHome: false),
            "parent traversal back to ~/.tivano/worktrees must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano/patches", allowingHome: false),
            "~/.tivano/patches must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano/patches/fix.patch", allowingHome: false),
            "subfile under ~/.tivano/patches must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano-dev", allowingHome: false),
            "~/.tivano-dev must return true (protected)"
        )
        precondition(
            protected.isProtected("\(home)/.tivano-preview", allowingHome: false),
            "~/.tivano-preview must return true (protected)"
        )

        // Protected: ~/Library/Application Support/Tivano and ancestor directories
        precondition(
            protected.isProtected("\(support)/Tivano", allowingHome: false),
            "~/Library/Application Support/Tivano must return true (protected)"
        )
        precondition(
            protected.isProtected("\(support)/Tivano/library.json", allowingHome: false),
            "subfile under ~/Library/Application Support/Tivano must return true (protected)"
        )
        precondition(
            protected.isProtected(support, allowingHome: false),
            "parent ~/Library/Application Support must return true (protected)"
        )
        precondition(
            protected.isProtected(URL(fileURLWithPath: support).deletingLastPathComponent().path, allowingHome: false),
            "ancestor ~/Library must return true (protected)"
        )
        precondition(
            protected.isProtected(home, allowingHome: false),
            "home directory must return true when allowingHome is false"
        )
        precondition(
            protected.isProtected(URL(fileURLWithPath: home).deletingLastPathComponent().path, allowingHome: false),
            "parent of home directory must return true (protected)"
        )
    }
}
'''


def build_swift_harness(budget_body, max_rounds, report_ext, refunds_round_fn, round_progressed_fn,
                        cancel_returns_bool, outcome_returns_bool):
    include_reports = report_ext is not None and refunds_round_fn is not None and round_progressed_fn is not None
    parts = []
    if include_reports:
        parts.append(REPORT_STUBS)
        parts.append(report_ext)
    prompts_lines = [
        'enum HydraPrompts {',
        f'    static let maxDelegationRounds = {max_rounds}',
        '    static func droppedBlockNotice(_ message: String) -> String { message }',
    ]
    if include_reports:
        prompts_lines.append('    ' + refunds_round_fn)
        prompts_lines.append('    ' + round_progressed_fn)
    prompts_lines.append('}')
    parts.append('\n'.join(prompts_lines))
    parts.append(budget_body)

    if cancel_returns_bool:
        cancel_zero = 'precondition(!budget.cancelCharge(generation: budget.generation), "cancelCharge with 0 rounds must be refused")'
        cancel_stale = 'precondition(!budget.cancelCharge(generation: beforeCancelResetGen), "cancelCharge with stale generation must be refused")'
        cancel_valid = 'precondition(budget.cancelCharge(generation: cancelGen), "cancelCharge with current generation must succeed")'
        cancel_loop = 'precondition(budget.cancelCharge(generation: gen), "cancelCharge in repeated zero-dispatch loop must succeed")'
    else:
        cancel_zero = 'budget.cancelCharge(generation: budget.generation)'
        cancel_stale = 'budget.cancelCharge(generation: beforeCancelResetGen)'
        cancel_valid = 'budget.cancelCharge(generation: cancelGen)'
        cancel_loop = 'budget.cancelCharge(generation: gen)'

    main_source = (
        HARNESS_MAIN
        .replace('__REPORT_CHECKS__', REPORT_CHECKS if include_reports else '')
        .replace('__OUTCOME_PREFIX__', '_ = ' if outcome_returns_bool else '')
        .replace('__CANCEL_ZERO__', cancel_zero)
        .replace('__CANCEL_STALE__', cancel_stale)
        .replace('__CANCEL_VALID__', cancel_valid)
        .replace('__CANCEL_LOOP_VALID__', cancel_loop)
    )
    parts.append(main_source)
    return '\n\n'.join(parts) + '\n'


def compile_and_run_swift(swiftc_cmd, source, label, prefix, failures):
    with tempfile.TemporaryDirectory(prefix=prefix) as temp:
        directory = Path(temp)
        swift_file = directory / 'Checks.swift'
        binary = directory / 'checks'
        swift_file.write_text(source, encoding='utf-8')
        try:
            build = subprocess.run(
                [*swiftc_cmd, '-swift-version', '6', '-parse-as-library', str(swift_file), '-o', str(binary)],
                capture_output=True,
                text=True,
                timeout=90,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f'failed to invoke swiftc for {label}: {exc}')
            return
        if build.returncode != 0:
            detail = (build.stderr or build.stdout).strip()
            failures.append(f'extracted {label} harness failed to compile:\n{detail}')
            return
        try:
            run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f'failed to execute compiled {label} harness: {exc}')
            return
        if run.returncode != 0:
            detail = (run.stderr or run.stdout).strip()
            failures.append(f'{label} behavioural assertions failed:\n{detail}')


def run_behavioural_checks(swiftc_cmd, budget_body, max_rounds, report_ext, refunds_round_fn,
                           round_progressed_fn, cancel_returns_bool, outcome_returns_bool, failures):
    source = build_swift_harness(
        budget_body, max_rounds, report_ext, refunds_round_fn, round_progressed_fn,
        cancel_returns_bool, outcome_returns_bool,
    )
    compile_and_run_swift(swiftc_cmd, source, 'HydraDelegationBudget', 'tivano-hydra-round-budget-', failures)


def run_path_protection_checks(swiftc_cmd, hydra_paths_enum, protection_slice, failures):
    source = (
        PATH_HARNESS_TEMPLATE
        .replace('__HYDRA_PATHS__', hydra_paths_enum)
        .replace('__PROTECTION_SLICE__', protection_slice)
    )
    compile_and_run_swift(swiftc_cmd, source, 'HydraPathProtection', 'tivano-hydra-path-protection-', failures)


def main():
    failures = []
    models = MODELS.read_text(encoding='utf-8')
    prompts_v2 = PROMPTS_V2.read_text(encoding='utf-8')
    runtime = RUNTIME.read_text(encoding='utf-8')
    app_hydra = APP_HYDRA.read_text(encoding='utf-8')
    app_hydra2 = APP_HYDRA2.read_text(encoding='utf-8')
    app_hydra_backup = APP_HYDRA_BACKUP.read_text(encoding='utf-8')

    max_rounds = None
    refunds_round_fn = None
    round_progressed_fn = None
    prompts_body = function_body(models, 'enum HydraPrompts')
    if prompts_body is None:
        failures.append('could not extract enum HydraPrompts; update the extraction marker')
    else:
        rounds_match = re.search(r'\bstatic\s+let\s+maxDelegationRounds\s*=\s*(\d+)\b', prompts_body)
        if rounds_match is None:
            failures.append('enum HydraPrompts is missing static let maxDelegationRounds = <int>')
        else:
            max_rounds = int(rounds_match.group(1))
            if max_rounds != 20:
                failures.append(f'HydraPrompts.maxDelegationRounds must be 20, got {max_rounds}')
        refunds_round_fn = function_body(prompts_body, 'static func refundsRound(')
        if refunds_round_fn is None:
            failures.append('could not extract HydraPrompts.refundsRound(); update the extraction marker')
        else:
            require_markers(refunds_round_fn, {
                'non-empty reports guard': '!reports.isEmpty',
                'producedNothing predicate': r'allSatisfy(\.producedNothing)',
            }, 'HydraPrompts.refundsRound()', failures)
        round_progressed_fn = function_body(prompts_body, 'static func roundProgressed(')
        if round_progressed_fn is None:
            failures.append('could not extract HydraPrompts.roundProgressed(_:); update the extraction marker')
        else:
            if re.search(r'static\s+func\s+roundProgressed\(\s*_\s+\w+\s*:\s*\[HydraReport\]\s*\)\s*->\s*Bool', round_progressed_fn) is None:
                failures.append('HydraPrompts.roundProgressed(_:) must have signature (_ reports: [HydraReport]) -> Bool')
            require_markers(round_progressed_fn, {
                'landing check': 'landing',
                'in-place copyPath check': 'copyPath',
                'readOnly exclusion': 'readOnly',
                'completed status check': '.completed',
            }, 'HydraPrompts.roundProgressed(_:)', failures)

    report_struct = function_body(models, 'struct HydraReport')
    if report_struct is None:
        failures.append('could not extract struct HydraReport; update the extraction marker')
    elif re.search(r'\bvar\s+readOnly\b', report_struct) is None:
        failures.append('struct HydraReport must carry a readOnly property')

    report_ext = function_body(models, 'extension HydraReport')
    if report_ext is None:
        failures.append('could not extract extension HydraReport; update the extraction marker')
    else:
        require_markers(report_ext, {
            'producedNothing property': 'var producedNothing: Bool',
            'failed status check': 'status == .failed',
            'stopped status check': 'status == .stopped',
            'nil landing check': 'landing == nil',
            'readOnly check': 'readOnly',
        }, 'extension HydraReport', failures)

    cancel_returns_bool = False
    outcome_returns_bool = False
    budget_body = function_body(models, 'struct HydraDelegationBudget')
    if budget_body is None:
        failures.append('could not extract struct HydraDelegationBudget; update the extraction marker')
    else:
        refunds_match = re.search(r'\bstatic\s+let\s+maxRefundedRounds\s*=\s*(\d+)\b', budget_body)
        if refunds_match is None:
            failures.append('struct HydraDelegationBudget is missing static let maxRefundedRounds = <int>')
        else:
            max_refunds = int(refunds_match.group(1))
            if max_refunds != 4:
                failures.append(f'HydraDelegationBudget.maxRefundedRounds must be 4, got {max_refunds}')
        idle_match = re.search(r'\bstatic\s+let\s+maxIdleRounds\s*=\s*(\d+)\b', budget_body)
        if idle_match is None:
            failures.append('struct HydraDelegationBudget is missing static let maxIdleRounds = <int>')
        else:
            max_idle = int(idle_match.group(1))
            if max_idle != 3:
                failures.append(f'HydraDelegationBudget.maxIdleRounds must be 3, got {max_idle}')

        require_markers(budget_body, {
            'generation counter': 'private(set) var generation = 0',
            'refunds counter': 'private(set) var refunds = 0',
            'stalledByIdleRounds property': 'var stalledByIdleRounds: Bool',
            'remainingRounds property': 'var remainingRounds: Int',
            'nearIdleStall property': 'var nearIdleStall: Bool',
        }, 'struct HydraDelegationBudget', failures)
        if re.search(r'\bprivate\(set\)\s+var\s+idleRounds(?:\s*:\s*Int)?\s*=\s*0\b', budget_body) is None:
            failures.append('struct HydraDelegationBudget is missing private(set) var idleRounds = 0')
        if re.search(r'@discardableResult\s+mutating\s+func\s+chargeRound\(\)\s*->\s*Int', budget_body) is None:
            failures.append('struct HydraDelegationBudget is missing @discardableResult mutating func chargeRound() -> Int')

        begin_turn = function_body(budget_body, 'mutating func beginTurn(userAuthored: Bool)')
        if begin_turn is None:
            failures.append('could not extract HydraDelegationBudget.beginTurn(userAuthored:); update the extraction marker')
        else:
            require_markers(begin_turn, {
                'rounds reset': 'rounds = 0',
                'refunds reset': 'refunds = 0',
                'refusals reset': 'refusals = 0',
                'idleRounds reset': 'idleRounds = 0',
                'generation bump': 'generation &+= 1',
            }, 'HydraDelegationBudget.beginTurn()', failures)

        charge_round = function_body(budget_body, 'mutating func chargeRound() -> Int')
        if charge_round is None:
            failures.append('could not extract HydraDelegationBudget.chargeRound(); update the extraction marker')
        else:
            require_markers(charge_round, {
                'rounds increment': 'rounds += 1',
                'generation return': 'return generation',
            }, 'HydraDelegationBudget.chargeRound()', failures)

        cancel_charge = function_body(budget_body, 'func cancelCharge(')
        if cancel_charge is None:
            failures.append('could not extract HydraDelegationBudget.cancelCharge(generation:); update the extraction marker')
        else:
            cancel_returns_bool = returns_bool(cancel_charge)
            if re.search(r'func\s+cancelCharge\(\s*generation\b[^)]*:\s*Int\s*\)', cancel_charge) is None:
                failures.append('HydraDelegationBudget.cancelCharge(generation:) must accept generation: Int')
            require_markers(cancel_charge, {
                'generation match guard': '== generation',
                'positive rounds guard': 'rounds > 0',
                'rounds decrement': 'rounds -= 1',
            }, 'HydraDelegationBudget.cancelCharge(generation:)', failures)
            if 'refunds += 1' in cancel_charge:
                failures.append('HydraDelegationBudget.cancelCharge(generation:) must not increment refunds')

        refund_round = function_body(budget_body, 'func refundRound(')
        if refund_round is None:
            failures.append('could not extract HydraDelegationBudget.refundRound(); update the extraction marker')
        else:
            require_markers(refund_round, {
                'charged generation signature': 'generation charged: Int) -> Bool',
                'generation match guard': 'charged == generation',
                'positive rounds guard': 'rounds > 0',
                'refund cap guard': 'refunds < Self.maxRefundedRounds',
                'guard false return': 'return false',
                'rounds decrement': 'rounds -= 1',
                'refunds increment': 'refunds += 1',
                'success return': 'return true',
            }, 'HydraDelegationBudget.refundRound()', failures)

        record_outcome = function_body(budget_body, 'func recordRoundOutcome(')
        if record_outcome is None:
            failures.append('could not extract HydraDelegationBudget.recordRoundOutcome(generation:progressed:); update the extraction marker')
        else:
            outcome_returns_bool = returns_bool(record_outcome)
            if re.search(r'func\s+recordRoundOutcome\(\s*generation\b[^)]*:\s*Int\s*,\s*progressed\b[^)]*:\s*Bool\s*\)', record_outcome) is None:
                failures.append('HydraDelegationBudget.recordRoundOutcome(generation:progressed:) must accept (generation: Int, progressed: Bool)')
            require_markers(record_outcome, {
                'generation match guard': '== generation',
                'idleRounds update': 'idleRounds',
            }, 'HydraDelegationBudget.recordRoundOutcome(generation:progressed:)', failures)

        record_lead = function_body(budget_body, 'func recordLeadProgress(')
        if record_lead is None:
            failures.append('could not extract HydraDelegationBudget.recordLeadProgress(); update the extraction marker')
        else:
            require_markers(record_lead, {
                'idleRounds reset': 'idleRounds = 0',
            }, 'HydraDelegationBudget.recordLeadProgress()', failures)

    # HydraPrompts+V2.swift markers
    v2_report_note = function_body(prompts_v2, 'static func v2ReportNote(')
    if v2_report_note is None:
        failures.append('could not extract HydraPrompts.v2ReportNote(); update the extraction marker')
    else:
        opening = v2_report_note.find('{')
        note_header = v2_report_note[:opening] if opening >= 0 else ''
        note_body = v2_report_note[opening:] if opening >= 0 else ''
        if re.search(r'\bremainingRounds\s*:\s*Int\b', note_header) is None:
            failures.append('HydraPrompts.v2ReportNote() must accept remainingRounds: Int')
        if 'remainingRounds' not in note_body:
            failures.append('HydraPrompts.v2ReportNote() body must use remainingRounds for remaining-rounds guidance')

    v2_continue = function_body(prompts_v2, 'static func v2ContinuePrompt(')
    if v2_continue is None:
        failures.append('could not extract HydraPrompts.v2ContinuePrompt(); update the extraction marker')
    else:
        require_markers(v2_continue, {
            'freshCopy parameter': 'freshCopy: Bool = false',
            'freshCopy ownCopy workplaceRules': 'workplaceRules(.ownCopy(path: path))',
            'explicit owned files rule': 'delegation.filesGiven',
        }, 'HydraPrompts.v2ContinuePrompt()', failures)

    v2_report_message = function_body(prompts_v2, 'static func v2ReportMessage(')
    if v2_report_message is None:
        failures.append('could not extract HydraPrompts.v2ReportMessage(); update the extraction marker')
    else:
        require_markers(v2_report_message, {
            'read-only head exclusion from in-place change notice': '!$0.readOnly',
        }, 'HydraPrompts.v2ReportMessage()', failures)
        if '{ $0.copyPath == nil && $0.status == .completed }' in v2_report_message:
            failures.append('HydraPrompts.v2ReportMessage() must not treat completed read-only heads as in-place editors')

    # ThreadRuntime.swift markers
    batch_struct = function_body(runtime, 'private struct HydraBatch')
    if batch_struct is None:
        failures.append('could not extract HydraBatch; update the extraction marker')
    else:
        require_markers(batch_struct, {
            'budgetGeneration property': 'var budgetGeneration: Int? = nil',
        }, 'HydraBatch', failures)

    spawn_v2 = function_body(runtime, 'private func spawnV2DelegatedHeads(')
    if spawn_v2 is None:
        failures.append('could not extract spawnV2DelegatedHeads(); update the extraction marker')
    else:
        require_markers(spawn_v2, {
            'chargeRound generation capture': 'let budgetGeneration = hydraBudget.chargeRound()',
        }, 'spawnV2DelegatedHeads()', failures)
        batch_call = call_expression(spawn_v2, 'HydraBatch(')
        if batch_call is None:
            failures.append('spawnV2DelegatedHeads() is missing the HydraBatch( construction call')
        elif 'budgetGeneration: budgetGeneration' not in batch_call:
            failures.append('spawnV2DelegatedHeads() must pass budgetGeneration: budgetGeneration into HydraBatch(')

    spawn_waiting = function_body(runtime, 'private func spawnWaitingHeads(')
    if spawn_waiting is None:
        failures.append('could not extract spawnWaitingHeads(); update the extraction marker')
    else:
        require_markers(spawn_waiting, {
            'preserve owned files unless continuation explicitly supplied files': 'if delegation.filesGiven',
        }, 'spawnWaitingHeads()', failures)

    spawn_delegated = function_body(runtime, 'private func spawnDelegatedHeads(')
    if spawn_delegated is None:
        failures.append('could not extract spawnDelegatedHeads(); update the extraction marker')
    else:
        lead_pos = spawn_delegated.find('hydraBudget.recordLeadProgress()')
        guard_pos = spawn_delegated.find('guard hydraBudget.canDelegate')
        if lead_pos < 0 or guard_pos < 0 or lead_pos > guard_pos:
            failures.append('spawnDelegatedHeads() must record same-turn lead progress before checking hydraBudget.canDelegate')

    settle_batches = function_body(runtime, 'private func settleBatches(')
    if settle_batches is None:
        failures.append('could not extract settleBatches(); update the extraction marker')
    else:
        require_markers(settle_batches, {
            'empty-batch check': 'batch.reports.isEmpty',
            'zero-dispatch charge cancellation': 'hydraBudget.cancelCharge(generation:',
            'failed-round refund guard': 'HydraPrompts.refundsRound(batch.reports), hydraBudget.refundRound(generation: generation)',
            'round outcome recording': 'hydraBudget.recordRoundOutcome(generation:',
            'round progress predicate': 'HydraPrompts.roundProgressed(',
        }, 'settleBatches()', failures)

    if re.search(r'(?m)^[ \t]*(?!//).*hydraBudget\.recordLeadProgress\(\)', runtime) is None:
        failures.append('ThreadRuntime.swift must call hydraBudget.recordLeadProgress() when the lead makes progress')

    start_turn = function_body(runtime, 'private func startTurn(')
    if start_turn is None:
        failures.append('could not extract startTurn(); update the extraction marker')
    else:
        require_markers(start_turn, {
            'userInitiated parameter': 'userInitiated: Bool = false',
            'user-authored budget reset': 'hydraBudget.beginTurn(userAuthored: hydraHeads == nil && userInitiated)',
            'remainingRounds lookup': 'hydraBudget.remainingRounds',
        }, 'startTurn()', failures)
        report_note_calls = all_call_expressions(start_turn, 'HydraPrompts.v2ReportNote(')
        if not report_note_calls:
            failures.append('startTurn() is missing HydraPrompts.v2ReportNote( call')
        else:
            for call in report_note_calls:
                if 'remainingRounds:' not in call:
                    failures.append(f'startTurn() HydraPrompts.v2ReportNote call must pass remainingRounds:: {call}')

    open_bg = function_body(runtime, 'private func openBackgroundTurn(')
    if open_bg is None:
        failures.append('could not extract openBackgroundTurn(); update the extraction marker')
    else:
        require_markers(open_bg, {
            'voice user-authored budget reset': 'hydraBudget.beginTurn(userAuthored: true)',
        }, 'openBackgroundTurn()', failures)

    if 'userAuthored: hydraHeads == nil && !continuesHydraJob)' in runtime:
        failures.append('ThreadRuntime.swift still contains the old expression userAuthored: hydraHeads == nil && !continuesHydraJob)')
    if 'userAuthored: !continuesJob)' in runtime:
        failures.append('ThreadRuntime.swift still contains the old expression userAuthored: !continuesJob)')

    send_fn = function_body(runtime, 'func send(preservesHeadTiming: Bool = false)')
    if send_fn is None:
        failures.append('could not extract send(preservesHeadTiming:); update the extraction marker')
    else:
        composer_call = call_expression(send_fn, 'startTurn(text: outgoing, attachments: attachments')
        if composer_call is None:
            failures.append('send() is missing the startTurn(text: outgoing, attachments: attachments call')
        elif 'userInitiated: true' not in composer_call:
            failures.append('send() composer startTurn call must pass userInitiated: true')

    send_cont = function_body(runtime, 'func sendContinuation(')
    if send_cont is None:
        failures.append('could not extract sendContinuation(); update the extraction marker')
    else:
        cont_call = call_expression(send_cont, 'startTurn(')
        if cont_call is None:
            failures.append('sendContinuation() is missing its startTurn( call')
        elif 'userInitiated: true' in cont_call:
            failures.append('sendContinuation() startTurn call must not pass userInitiated: true')

    wake_bg = function_body(runtime, 'private func wakeAfterLostBackgroundTasks(')
    if wake_bg is None:
        failures.append('could not extract wakeAfterLostBackgroundTasks(); update the extraction marker')
    else:
        wake_call = call_expression(wake_bg, 'startTurn(')
        if wake_call is None or 'backgroundWake: true' not in wake_call:
            failures.append('wakeAfterLostBackgroundTasks() is missing its backgroundWake: true startTurn call')
        elif 'userInitiated: true' in wake_call:
            failures.append('wakeAfterLostBackgroundTasks() backgroundWake startTurn call must not pass userInitiated: true')

    if 'userInitiated || !continuesHydraJob' in runtime:
        failures.append('automatic turns must not reset the budget when a job has closed: drop "userInitiated || !continuesHydraJob"')
    for marker, scope in (('enqueueFollowUp(text: text, attachments: attachments, flushesIfIdle: false, automatic: !userInitiated)', 'startTurn() race re-queue keeps provenance'),
                          ('merged.automatic = members.allSatisfy { $0.automatic == true } ? true : nil', 'mergedBundle() provenance'),
                          ('startTurn(text: next.text, attachments: next.attachments, userInitiated: next.automatic != true)', 'drainFollowUps() provenance'),
                          ('sendContinuation(after: turnID, text: text, userInitiated: userInitiated)', 'sendLimitContinuation() forwards userInitiated')):
        if marker not in runtime:
            failures.append(f'{scope}: missing marker {marker}')
    auto_continue = (ROOT / 'Tivano/App/Runtime/AutoContinue.swift').read_text(encoding='utf-8')
    now_body = function_body(auto_continue, 'func continueNow(')
    if now_body is None or 'sendLimitContinuation(Self.continueMessage, userInitiated: true)' not in now_body:
        failures.append('AutoContinue.continueNow() (the usage-limit Continue button) must pass userInitiated: true')
    if 'var automatic: Bool? = nil' not in (ROOT / 'Tivano/Core/Models/Timeline.swift').read_text(encoding='utf-8'):
        failures.append('FollowUpPrompt must carry an optional automatic provenance field')

    # AppModel+Hydra.swift & AppModel+Hydra2.swift markers
    if re.search(r'\bfunc\s+isReadOnlyV2Head\b', app_hydra + '\n' + app_hydra2 + '\n' + app_hydra_backup) is None:
        failures.append('AppModel+Hydra*.swift must define isReadOnlyV2Head')

    start_tivano = function_body(app_hydra, 'func startTivanoHead(')
    if start_tivano is None:
        failures.append('could not extract startTivanoHead(); update the extraction marker')
    else:
        require_markers(start_tivano, {
            'read-only head skip guard': 'isReadOnlyV2Head',
            'isolated copy creation': 'makeHydraCopy(',
        }, 'startTivanoHead()', failures)
        ro_pos = start_tivano.find('isReadOnlyV2Head')
        copy_pos = start_tivano.find('makeHydraCopy(')
        if ro_pos >= 0 and copy_pos >= 0 and ro_pos > copy_pos:
            failures.append('startTivanoHead() must check isReadOnlyV2Head before calling makeHydraCopy(')

    continue_head = function_body(app_hydra2, 'func continueHydraHead(')
    if continue_head is None:
        failures.append('could not extract continueHydraHead(); update the extraction marker')
    else:
        require_markers(continue_head, {
            'on-demand copy creation': 'makeHydraCopy(',
            'isolation setting check': 'settings.hydraIsolateHeads',
            'delegation files check': 'delegation.files',
            'worktreePath assignment': '.worktreePath =',
            'baseTree assignment': '.baseTree =',
        }, 'continueHydraHead()', failures)

    # AppModel+HydraBackup.swift protected path extraction & markers
    hydra_paths_enum = function_body(app_hydra, 'enum HydraPaths')
    if hydra_paths_enum is None:
        failures.append('could not extract enum HydraPaths from AppModel+Hydra.swift')

    touches_fn = function_body(app_hydra_backup, 'func hydraPathTouchesProtectedRoot(')
    if touches_fn is None:
        failures.append('could not extract hydraPathTouchesProtectedRoot() from AppModel+HydraBackup.swift')

    protection_slice = extract_protection_slice(app_hydra_backup)
    if protection_slice is None:
        failures.append('could not extract protected path logic from AppModel+HydraBackup.swift')
    else:
        require_markers(protection_slice, {
            'hydraPathTouchesProtectedRoot delegation': 'hydraPathTouchesProtectedRoot(',
            'worktrees exemption reference': 'worktrees',
        }, 'AppModel+HydraBackup protected paths', failures)

    swiftc_cmd, swiftc_error = resolve_swiftc_command()
    if swiftc_cmd is None:
        failures.append(swiftc_error)
    else:
        if budget_body is not None and max_rounds is not None:
            run_behavioural_checks(
                swiftc_cmd, budget_body, max_rounds, report_ext, refunds_round_fn,
                round_progressed_fn, cancel_returns_bool, outcome_returns_bool, failures,
            )
        if hydra_paths_enum is not None and protection_slice is not None:
            run_path_protection_checks(swiftc_cmd, hydra_paths_enum, protection_slice, failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: Hydra round budget enforces 20-round cap, 4 refunds, 3-round idle stall, zero-dispatch cancellation, read-only handling, and worktree path exemptions')
    return 0


if __name__ == '__main__':
    sys.exit(main())
