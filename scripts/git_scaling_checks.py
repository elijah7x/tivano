#!/usr/bin/env python3
"""Offline checks for Git lane scaling, shared/exclusive repository leases, and ephemeral watches.

Checks required source markers in Git.swift and WorkingTreeWatch.swift, then compiles the real
Git.swift, WorkingTreeWatch.swift, PathIdentity.swift, and SharedLibraryLease.swift with `swiftc -O`
over minimal shims inside a temporary directory and runs behavioral checks against a temporary Git
repository. Never touches real repositories, network, Keychain, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]
GIT_SOURCE = ROOT / "Tivano/Services/Git/Git.swift"
WATCH_SOURCE = ROOT / "Tivano/Services/Git/WorkingTreeWatch.swift"
PATH_IDENTITY_SOURCE = ROOT / "Tivano/Core/Support/PathIdentity.swift"
SHARED_LEASE_SOURCE = ROOT / "Tivano/Core/Support/SharedLibraryLease.swift"
REQUIRED_FILES = (
    GIT_SOURCE,
    WATCH_SOURCE,
    PATH_IDENTITY_SOURCE,
    SHARED_LEASE_SOURCE,
)

CHECKS_MAIN_SWIFT = r'''import Foundation
import Synchronization
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

/// Reference-type Sendable wrapper over `Mutex` so Swift 6 escaping `Task` closures can share state.
final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ initial: Value) { self.mutex = Mutex(initial) }
    func withLock<R: Sendable>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
    var value: Value { mutex.withLock { $0 } }
}

actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !opened else { return }
        opened = true
        let ready = waiters
        waiters.removeAll()
        for waiter in ready { waiter.resume() }
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

func waitWithTimeout(_ gate: Gate, seconds: Double = 5, label: String) async throws {
    let ok = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            await gate.wait()
            return true
        }
        group.addTask {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        if !first { await gate.open() }
        return first
    }
    try require(ok, "timed out waiting for \(label)")
}

func waitForCondition(seconds: Double = 5, label: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
    while !condition() {
        if ContinuousClock.now >= deadline {
            throw CheckFailure("timed out waiting for \(label)")
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

func makeTemporaryDirectory(_ label: String) throws -> URL {
    let manager = FileManager.default
    let url = manager.temporaryDirectory
        .appendingPathComponent("tivano-git-scaling-\(label)-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func runGit(_ arguments: [String], in directory: URL) async throws -> String {
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_ATTR_NOSYSTEM"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    let result = try await Shell.run(LoginEnvironment.git, arguments, in: directory, environment: environment, timeout: 60)
    try require(result.status == 0, "git \(arguments.joined(separator: " ")) failed with status \(result.status): \(result.failureMessage)")
    return result.output
}

func seedRepository(at root: URL) async throws -> (repo: URL, linked: URL, head: String) {
    let manager = FileManager.default
    let repo = root.appendingPathComponent("repo", isDirectory: true)
    try manager.createDirectory(at: repo, withIntermediateDirectories: true)
    let identity = [
        "-c", "user.name=Tivano Check", "-c", "user.email=tivano-check@example.invalid",
        "-c", "commit.gpgsign=false",
    ]
    _ = try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repo)
    try Data("initial\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
    _ = try await runGit(["add", "file.txt"], in: repo)
    _ = try await runGit(identity + ["commit", "--quiet", "-m", "initial"], in: repo)
    let head = try await runGit(["rev-parse", "HEAD"], in: repo).trimmed
    let linked = root.appendingPathComponent("linked", isDirectory: true)
    _ = try await runGit(["worktree", "add", "--detach", linked.path, head], in: repo)
    return (repo, linked, head)
}

func repositoryLockURL(for repo: URL) async throws -> URL {
    let common = try await Git(repo.path).output(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed
    return SharedResourceLock.url(resource: URL(fileURLWithPath: common).resolvingSymlinksInPath().path)
}

func assertWouldBlock(_ label: String, _ operation: () async throws -> Void) async throws {
    do {
        try await operation()
        throw CheckFailure("\(label): expected EWOULDBLOCK, but acquisition succeeded")
    } catch let error as POSIXError where error.code == .EWOULDBLOCK {
        return
    }
}

func waitForExit(_ process: Process, timeoutSeconds: Double = 10) async throws -> Int32 {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1000)))
    while process.isRunning {
        if ContinuousClock.now >= deadline {
            process.terminate()
            throw CheckFailure("child lease holder did not exit in time")
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    // `isRunning == false` means Foundation already reaped the child; `waitUntilExit()` here would spin a
    // cooperative thread's run loop for a termination message that was already delivered elsewhere.
    return process.terminationStatus
}

func runLeaseHolderChild(mode: String, repoPath: String, readyPath: String, releasePath: String) async throws {
    let git = Git(repoPath)
    let hold: Any
    if mode == "exclusive" {
        hold = try await git.repositoryWriteLease(wait: false)
    } else if mode == "shared" {
        hold = try await git.repositorySharedLease(wait: false)
    } else {
        throw CheckFailure("unknown lease holder mode: \(mode)")
    }
    defer { withExtendedLifetime(hold) {} }
    try Data("ready\n".utf8).write(to: URL(fileURLWithPath: readyPath), options: .atomic)
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while !FileManager.default.fileExists(atPath: releasePath) {
        if ContinuousClock.now >= deadline {
            throw CheckFailure("lease holder timed out waiting for release signal")
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

// MARK: - 1 & 2. Shared and exclusive repository leases

func testSharedLeasesOverlap(repo: URL, linked: URL, lockURL: URL) async throws {
    do {
        let first = try await Git(repo.path).repositorySharedLease(wait: false)
        defer { withExtendedLifetime(first) {} }
        let second = try await Git(linked.path).repositorySharedLease(wait: false)
        defer { withExtendedLifetime(second) {} }
        try require(first.mode == .shared && second.mode == .shared, "expected both leases to report .shared mode")
    }
    let counts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
    try require(counts.shared == 0 && !counts.exclusive && counts.waiters == 0, "gate leaked slot after shared overlap: \(counts)")
    print("PASS shared repository leases overlap across main checkout and linked worktree")
}

func testExclusiveExcludesSharedAndWaitersWake(repo: URL, linked: URL, lockURL: URL) async throws {
    // Exclusive excludes shared (and vice versa) across main checkout and linked worktree.
    do {
        let exclusive = try await Git(repo.path).repositoryWriteLease(wait: false)
        defer { withExtendedLifetime(exclusive) {} }
        // The gate token rides on the returned lease as an associated object; it must stay bound while held.
        let heldCounts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
        try require(
            heldCounts.exclusive && heldCounts.shared == 0,
            "write lease must keep its exclusive gate slot while held, got \(heldCounts)"
        )
        try await assertWouldBlock("shared while exclusive held") {
            _ = try await Git(linked.path).repositorySharedLease(wait: false)
        }
        try await assertWouldBlock("exclusive while exclusive held") {
            _ = try await Git(linked.path).repositoryWriteLease(wait: false)
        }
    }
    do {
        let shared = try await Git(repo.path).repositorySharedLease(wait: false)
        defer { withExtendedLifetime(shared) {} }
        try await assertWouldBlock("exclusive while shared held") {
            _ = try await Git(linked.path).repositoryWriteLease(wait: false)
        }
    }

    // Waiting exclusive lease blocks while shared lease is held, then wakes after release.
    do {
        let held = Gate()
        let release = Gate()
        let acquiredExclusive = Locked(false)
        let holder = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: false)
            defer { withExtendedLifetime(lease) {} }
            await held.open()
            await release.wait()
        }
        try await waitWithTimeout(held, label: "shared lease holder")
        let waiter = Task {
            let lease = try await Git(linked.path).repositoryWriteLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            acquiredExclusive.withLock { $0 = true }
        }
        try await waitForCondition(label: "exclusive waiter queued") {
            RepositoryLeaseGate.shared.hasWaitingExclusive(for: lockURL)
        }
        try require(!acquiredExclusive.value, "waiting exclusive lease acquired while shared lease was held")
        await release.open()
        try await holder.value
        try await waiter.value
        try require(acquiredExclusive.value, "waiting exclusive lease did not acquire after shared lease released")
    }

    // Waiting shared lease blocks while exclusive lease is held, then wakes after release.
    do {
        let held = Gate()
        let release = Gate()
        let acquiredShared = Locked(false)
        let holder = Task {
            let lease = try await Git(repo.path).repositoryWriteLease(wait: false)
            defer { withExtendedLifetime(lease) {} }
            await held.open()
            await release.wait()
        }
        try await waitWithTimeout(held, label: "exclusive lease holder")
        let waiter = Task {
            let lease = try await Git(linked.path).repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            acquiredShared.withLock { $0 = true }
        }
        try await waitForCondition(label: "shared waiter queued behind exclusive holder") {
            RepositoryLeaseGate.shared.activeCounts(for: lockURL).waiters == 1
        }
        try require(!acquiredShared.value, "waiting shared lease acquired while exclusive lease was held")
        await release.open()
        try await holder.value
        try await waiter.value
        try require(acquiredShared.value, "waiting shared lease did not acquire after exclusive lease released")
    }

    let counts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
    try require(counts.shared == 0 && !counts.exclusive && counts.waiters == 0, "gate leaked slot after wakeups: \(counts)")
    print("PASS exclusive lease excludes shared (and vice versa), and waiters wake cleanly on release")
}

func testWriterPreferenceAndStarvationFreedom(repo: URL, linked: URL, lockURL: URL) async throws {
    // (a) A writer arriving while readers keep arriving acquires within a tight bound, and
    //     readers arriving after the waiting writer wait until the writer completes.
    do {
        let initialHeld = Gate()
        let releaseInitial = Gate()
        let writerAcquired = Gate()
        let events = Locked<[String]>([])

        let initialReader = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: false)
            defer { withExtendedLifetime(lease) {} }
            await initialHeld.open()
            await releaseInitial.wait()
        }
        try await waitWithTimeout(initialHeld, label: "initial shared holder")

        let writerStart = ContinuousClock.now
        let writerTask = Task {
            let lease = try await Git(linked.path).repositoryWriteLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            events.withLock { $0.append("writer-acquired") }
            await writerAcquired.open()
            try await Task.sleep(for: .milliseconds(30))
            events.withLock { $0.append("writer-releasing") }
            withExtendedLifetime(lease) {}
        }
        try await waitForCondition(label: "writer queued in gate") {
            RepositoryLeaseGate.shared.hasWaitingExclusive(for: lockURL)
        }

        // Launch a steady stream of 12 readers after the writer is waiting; none may bypass it.
        var readerTasks: [Task<Void, Error>] = []
        for index in 0..<12 {
            let task = Task {
                if index >= 6 {
                    try await Task.sleep(for: .milliseconds((index - 5) * 8))
                }
                let lease = try await Git(repo.path).repositorySharedLease(wait: true)
                defer { withExtendedLifetime(lease) {} }
                events.withLock { $0.append("reader-\(index)") }
                try await Task.sleep(for: .milliseconds(25))
            }
            readerTasks.append(task)
        }

        // Wait until at least the first wave of late readers is queued behind the writer.
        try await waitForCondition(label: "late readers queued behind writer") {
            RepositoryLeaseGate.shared.activeCounts(for: lockURL).waiters >= 7
        }
        try require(events.value.isEmpty, "a late reader bypassed the waiting writer: \(events.value)")

        // Release the initial reader: the writer must acquire immediately without starvation.
        await releaseInitial.open()
        try await waitWithTimeout(writerAcquired, seconds: 2.0, label: "writer acquisition under reader stream")
        let elapsed = ContinuousClock.now - writerStart
        try require(elapsed < .seconds(2), "writer took too long (\(elapsed)) under continuous readers")

        try await initialReader.value
        try await writerTask.value
        for task in readerTasks { try await task.value }

        let log = events.value
        try require(
            log.count == 14 && log[0] == "writer-acquired" && log[1] == "writer-releasing",
            "expected writer to run before all 12 late readers, got: \(log)"
        )
    }

    // (b) Readers arriving after a waiting writer (both wait: false and wait: true) wait for it.
    do {
        let r0Held = Gate()
        let releaseR0 = Gate()
        let writerIn = Gate()
        let releaseWriter = Gate()
        let lateReaderEntered = Locked(false)

        let r0 = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: false)
            defer { withExtendedLifetime(lease) {} }
            await r0Held.open()
            await releaseR0.wait()
        }
        try await waitWithTimeout(r0Held, label: "r0 shared holder")

        let writer = Task {
            let lease = try await Git(linked.path).repositoryWriteLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            await writerIn.open()
            await releaseWriter.wait()
        }
        try await waitForCondition(label: "writer queued") {
            RepositoryLeaseGate.shared.hasWaitingExclusive(for: lockURL)
        }

        // wait: false shared lease must fail fast rather than jumping ahead of the waiting writer.
        try await assertWouldBlock("wait:false reader behind waiting writer") {
            _ = try await Git(repo.path).repositorySharedLease(wait: false)
        }

        let lateReader = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            lateReaderEntered.withLock { $0 = true }
        }
        try await waitForCondition(label: "lateReader queued behind writer") {
            RepositoryLeaseGate.shared.activeCounts(for: lockURL).waiters == 2
        }
        try require(!lateReaderEntered.value, "late reader entered before r0 released")

        await releaseR0.open()
        try await waitWithTimeout(writerIn, label: "writer entering after r0")
        try await Task.sleep(for: .milliseconds(30))
        try require(!lateReaderEntered.value, "late reader entered while writer still held SharedLibraryLease")

        await releaseWriter.open()
        try await r0.value
        try await writer.value
        try await lateReader.value
        try require(lateReaderEntered.value, "late reader did not wake after writer released SharedLibraryLease")
    }

    // (c) Cancelling a waiting writer lets readers queued behind it proceed immediately without leaking a slot.
    do {
        let r0Held = Gate()
        let releaseR0 = Gate()
        let reader1Entered = Gate()
        let reader2Entered = Gate()
        let releaseReaders = Gate()

        let r0 = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: false)
            defer { withExtendedLifetime(lease) {} }
            await r0Held.open()
            await releaseR0.wait()
        }
        try await waitWithTimeout(r0Held, label: "r0 for cancellation test")

        let writer = Task {
            _ = try await Git(linked.path).repositoryWriteLease(wait: true)
        }
        try await waitForCondition(label: "cancellable writer queued") {
            RepositoryLeaseGate.shared.hasWaitingExclusive(for: lockURL)
        }

        let reader1 = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            await reader1Entered.open()
            await releaseReaders.wait()
        }
        let reader2 = Task {
            let lease = try await Git(repo.path).repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            await reader2Entered.open()
            await releaseReaders.wait()
        }
        try await waitForCondition(label: "2 readers queued behind cancellable writer") {
            RepositoryLeaseGate.shared.activeCounts(for: lockURL).waiters == 3
        }

        writer.cancel()
        var writerCancelled = false
        do {
            try await writer.value
        } catch is CancellationError {
            writerCancelled = true
        }
        try require(writerCancelled, "cancelled waiting writer must throw CancellationError")

        // Both readers must now enter concurrently even while r0 is still held.
        try await waitWithTimeout(reader1Entered, label: "reader1 unblocked after writer cancel")
        try await waitWithTimeout(reader2Entered, label: "reader2 unblocked after writer cancel")
        let midCounts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
        try require(
            midCounts.shared == 3 && !midCounts.exclusive && midCounts.waiters == 0,
            "expected 3 concurrent shared holders after writer cancel, got \(midCounts)"
        )

        await releaseReaders.open()
        await releaseR0.open()
        try await r0.value
        try await reader1.value
        try await reader2.value
    }

    let finalCounts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
    try require(
        finalCounts.shared == 0 && !finalCounts.exclusive && finalCounts.waiters == 0,
        "gate leaked slot after writer-preference tests: \(finalCounts)"
    )
    print("PASS writer preference prevents reader starvation, late readers wait, and cancelling a waiting writer unblocks readers")
}

func testCrossProcessExclusion(repo: URL, linked: URL, root: URL, lockURL: URL) async throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])

    // (a) Child process holds exclusive LOCK_EX -> parent shared/exclusive wait:false fail fast;
    //     parent wait:true blocks until child releases and then acquires cleanly.
    do {
        let ready = root.appendingPathComponent("xproc-ex-ready")
        let release = root.appendingPathComponent("xproc-ex-release")
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--hold-lease", "exclusive", repo.path, ready.path, release.path]
        child.environment = ProcessInfo.processInfo.environment
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
        }

        try await waitForCondition(label: "child exclusive flock holder") {
            FileManager.default.fileExists(atPath: ready.path) || !child.isRunning
        }
        try require(FileManager.default.fileExists(atPath: ready.path), "child exclusive lease holder exited before signaling ready")

        try await assertWouldBlock("cross-process shared while child holds exclusive") {
            _ = try await Git(linked.path).repositorySharedLease(wait: false)
        }
        try await assertWouldBlock("cross-process exclusive while child holds exclusive") {
            _ = try await Git(linked.path).repositoryWriteLease(wait: false)
        }
        let afterFailFast = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
        try require(
            afterFailFast.shared == 0 && !afterFailFast.exclusive && afterFailFast.waiters == 0,
            "gate leaked slot after cross-process EWOULDBLOCK: \(afterFailFast)"
        )

        let acquired = Locked(false)
        let waiter = Task {
            let lease = try await Git(linked.path).repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            acquired.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        try require(!acquired.value, "parent acquired shared lease while child process held exclusive flock")

        try Data("go\n".utf8).write(to: release, options: .atomic)
        let status = try await waitForExit(child)
        try require(status == 0, "child exclusive lease holder exited with status \(status)")
        try await waiter.value
        try require(acquired.value, "parent shared waiter did not acquire after child released exclusive flock")
    }

    // (b) Child process holds shared LOCK_SH -> parent shared overlaps across processes;
    //     parent exclusive wait:false fails fast; parent exclusive wait:true wakes after release.
    do {
        let ready = root.appendingPathComponent("xproc-sh-ready")
        let release = root.appendingPathComponent("xproc-sh-release")
        let child = Process()
        child.executableURL = executable
        child.arguments = ["--hold-lease", "shared", repo.path, ready.path, release.path]
        child.environment = ProcessInfo.processInfo.environment
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
        }

        try await waitForCondition(label: "child shared flock holder") {
            FileManager.default.fileExists(atPath: ready.path) || !child.isRunning
        }
        try require(FileManager.default.fileExists(atPath: ready.path), "child shared lease holder exited before signaling ready")

        // Cross-process shared overlap must succeed.
        do {
            let parentShared = try await Git(linked.path).repositorySharedLease(wait: false)
            defer { withExtendedLifetime(parentShared) {} }
            try require(parentShared.mode == .shared, "expected cross-process shared lease")
        }

        // Cross-process exclusive must be excluded while child holds LOCK_SH.
        try await assertWouldBlock("cross-process exclusive while child holds shared") {
            _ = try await Git(linked.path).repositoryWriteLease(wait: false)
        }

        let acquired = Locked(false)
        let waiter = Task {
            let lease = try await Git(linked.path).repositoryWriteLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            acquired.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        try require(!acquired.value, "parent acquired exclusive lease while child process held shared flock")

        try Data("go\n".utf8).write(to: release, options: .atomic)
        let status = try await waitForExit(child)
        try require(status == 0, "child shared lease holder exited with status \(status)")
        try await waiter.value
        try require(acquired.value, "parent exclusive waiter did not acquire after child released shared flock")
    }

    let finalCounts = RepositoryLeaseGate.shared.activeCounts(for: lockURL)
    try require(
        finalCounts.shared == 0 && !finalCounts.exclusive && finalCounts.waiters == 0,
        "gate leaked slot after cross-process checks: \(finalCounts)"
    )
    print("PASS cross-process flock exclusion and shared overlap hold cleanly across separate OS processes")
}

// MARK: - 3. Worktree lane vs network lane & worktree subcommand barrier

func testLanesAndWorktreeBarrier(repo: URL, root: URL, head: String) async throws {
    try require(GitLane.inferred(command: "worktree") == .worktree, "git worktree must infer .worktree lane")
    for networkCmd in ["fetch", "push", "pull", "clone"] {
        try require(GitLane.inferred(command: networkCmd) == .long, "git \(networkCmd) must stay on .long lane")
    }
    try require(GitLane.capacity(for: .read) == 12, "read lane capacity must stay 12")
    try require(GitLane.capacity(for: .checkpoint) == 3, "checkpoint lane capacity must stay 3")
    try require(GitLane.capacity(for: .long) == 2, "network (.long) lane capacity must stay 2")

    let expectedWorktreeCaps: [(Int, Int)] = [(2, 3), (4, 3), (6, 3), (8, 4), (10, 5), (12, 6), (16, 6)]
    for (cores, expected) in expectedWorktreeCaps {
        let actual = GitLane.worktreeCapacity(activeProcessorCount: cores)
        try require(actual == expected, "worktreeCapacity(\(cores)) expected \(expected), got \(actual)")
    }

    // Exercise real GitAdmission concurrency with 8 simulated cores -> worktree=4 (>2), long=2.
    let admission = GitAdmission(activeProcessorCount: 8)
    do {
        let state = Locked((current: 0, peak: 0))
        let reachedExpected = Gate()
        let releaseAll = Gate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await admission.perform(lane: .worktree) {
                        let current = state.withLock { value -> Int in
                            value.current += 1
                            value.peak = max(value.peak, value.current)
                            return value.current
                        }
                        if current == 4 { await reachedExpected.open() }
                        await releaseAll.wait()
                        state.withLock { $0.current -= 1 }
                    }
                }
            }
            try await waitWithTimeout(reachedExpected, label: "4 concurrent worktree slots")
            try await Task.sleep(for: .milliseconds(40))
            let midPeak = state.withLock { $0.peak }
            try require(midPeak == 4, "worktree lane peak expected 4 (> 2), got \(midPeak)")
            await releaseAll.open()
            try await group.waitForAll()
        }
        let final = state.value
        try require(final.current == 0 && final.peak == 4, "worktree lane final state unexpected: \(final)")
    }

    do {
        let state = Locked((current: 0, peak: 0))
        let reachedExpected = Gate()
        let releaseAll = Gate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await admission.perform(lane: .long) {
                        let current = state.withLock { value -> Int in
                            value.current += 1
                            value.peak = max(value.peak, value.current)
                            return value.current
                        }
                        if current == 2 { await reachedExpected.open() }
                        await releaseAll.wait()
                        state.withLock { $0.current -= 1 }
                    }
                }
            }
            try await waitWithTimeout(reachedExpected, label: "2 concurrent network (.long) slots")
            try await Task.sleep(for: .milliseconds(40))
            let midPeak = state.withLock { $0.peak }
            try require(midPeak == 2, "network (.long) lane peak must stay 2, got \(midPeak)")
            await releaseAll.open()
            try await group.waitForAll()
        }
        let final = state.value
        try require(final.current == 0 && final.peak == 2, "network (.long) lane final state unexpected: \(final)")
    }

    // Verify worktree subcommand classification and WorktreeBarrier exclusion rules.
    let parsedPrune = Git.parsedCommand(in: ["-c", "gc.auto=0", "worktree", "prune"])
    try require(parsedPrune.command == "worktree" && parsedPrune.worktreeSubcommand == "prune", "parsedCommand failed for worktree prune")
    try require(Git.isExclusiveWorktreeSubcommand(parsedPrune.worktreeSubcommand), "worktree prune must be exclusive")
    let parsedAdd = Git.parsedCommand(in: ["worktree", "add", "--detach", "/tmp/x", "HEAD"])
    try require(parsedAdd.command == "worktree" && parsedAdd.worktreeSubcommand == "add", "parsedCommand failed for worktree add")
    try require(!Git.isExclusiveWorktreeSubcommand(parsedAdd.worktreeSubcommand), "worktree add must be shared")
    let parsedRemove = Git.parsedCommand(in: ["worktree", "remove", "--force", "/tmp/x"])
    try require(parsedRemove.command == "worktree" && parsedRemove.worktreeSubcommand == "remove", "parsedCommand failed for worktree remove")
    try require(!Git.isExclusiveWorktreeSubcommand(parsedRemove.worktreeSubcommand), "worktree remove must be shared")

    let barrier = WorktreeBarrier()
    // (a) Shared worktree ops (add/remove) overlap in the same repo.
    do {
        let state = Locked((current: 0, peak: 0))
        let bothIn = Gate()
        let release = Gate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    try await barrier.perform(repository: "repo-a", exclusive: false) {
                        let current = state.withLock { value -> Int in
                            value.current += 1
                            value.peak = max(value.peak, value.current)
                            return value.current
                        }
                        if current == 2 { await bothIn.open() }
                        await release.wait()
                        state.withLock { $0.current -= 1 }
                    }
                }
            }
            try await waitWithTimeout(bothIn, label: "concurrent shared worktree ops in same repo")
            await release.open()
            try await group.waitForAll()
        }
        try require(state.value.peak == 2, "shared worktree ops in same repo must overlap")
    }

    // (b) Exclusive op (prune) never overlaps shared op (add/remove) in the same repo,
    //     while a different repository proceeds concurrently.
    do {
        let exclusiveActive = Locked(false)
        let overlapDetected = Locked(false)
        let exclusiveIn = Gate()
        let releaseExclusive = Gate()
        let otherRepoDone = Gate()
        let sameRepoEntered = Locked(false)

        let pruneTask = Task {
            try await barrier.perform(repository: "repo-a", exclusive: true) {
                exclusiveActive.withLock { $0 = true }
                await exclusiveIn.open()
                await releaseExclusive.wait()
                exclusiveActive.withLock { $0 = false }
            }
        }
        try await waitWithTimeout(exclusiveIn, label: "exclusive prune entering repo-a")

        let sameRepoAdd = Task {
            try await barrier.perform(repository: "repo-a", exclusive: false) {
                if exclusiveActive.value { overlapDetected.withLock { $0 = true } }
                sameRepoEntered.withLock { $0 = true }
            }
        }
        let otherRepoAdd = Task {
            try await barrier.perform(repository: "repo-b", exclusive: false) {
                await otherRepoDone.open()
            }
        }

        try await waitWithTimeout(otherRepoDone, label: "repo-b shared op during repo-a exclusive")
        try await Task.sleep(for: .milliseconds(40))
        try require(!sameRepoEntered.value, "same-repo add entered while prune held exclusive barrier")
        await releaseExclusive.open()
        try await pruneTask.value
        try await sameRepoAdd.value
        try await otherRepoAdd.value
        try require(!overlapDetected.value && sameRepoEntered.value, "exclusive/shared worktree barrier check failed")
    }

    // End-to-end against real temporary git repository.
    let wtPath = root.appendingPathComponent("wt-real").path
    try await Git(repo.path).addDetachedWorktree(at: wtPath, commit: head)
    try require(FileManager.default.fileExists(atPath: wtPath + "/file.txt"), "addDetachedWorktree did not populate worktree")
    await Git(repo.path).pruneWorktrees()
    try await Git(repo.path).removeWorktree(at: wtPath, force: true)
    try require(!FileManager.default.fileExists(atPath: wtPath), "removeWorktree did not remove worktree")

    print("PASS worktree lane scales past 2, network lane stays at 2, and WorktreeBarrier isolates exclusive subcommands")
}

// MARK: - 4. Ephemeral WorkingTreeWatch roots

func testEphemeralRootsTakeNoLRUSlot(repo: URL, root: URL, head: String) async throws {
    let gitDir = repo.appendingPathComponent(".git").path
    guard let realWatch = WorkingTreeWatch.shared(for: repo.path, gitDirectory: gitDir) else {
        throw CheckFailure("expected non-ephemeral repository to obtain a WorkingTreeWatch")
    }
    let baselineCount = WorkingTreeWatch.activeWatchCount
    try require(baselineCount == 1, "expected activeWatchCount == 1 for real checkout, got \(baselineCount)")

    // Mark more than `WorkingTreeWatch.limit` (32) ephemeral roots and request watches for each.
    let ephemeralCount = WorkingTreeWatch.limit + 8
    var ephemeralDirs: [URL] = []
    for index in 0..<ephemeralCount {
        let dir = root.appendingPathComponent("ephemeral-\(index)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        WorkingTreeWatch.markEphemeral(dir)
        ephemeralDirs.append(dir)
        try require(WorkingTreeWatch.isEphemeral(dir), "marked root must report isEphemeral == true")
        let watch = WorkingTreeWatch.shared(for: dir.path, gitDirectory: gitDir)
        try require(watch == nil, "ephemeral root \(dir.lastPathComponent) must not obtain an FSEvents watch")
    }

    // Subdirectories inside an ephemeral root also skip watches.
    let nested = ephemeralDirs[0].appendingPathComponent("Sources/Sub", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try require(WorkingTreeWatch.shared(for: nested.path, gitDirectory: gitDir) == nil, "subdirectory of ephemeral root must not obtain a watch")

    // Zero LRU slots consumed, and the real checkout's watch was never evicted.
    try require(
        WorkingTreeWatch.activeWatchCount == baselineCount,
        "ephemeral roots consumed LRU slots: expected \(baselineCount), got \(WorkingTreeWatch.activeWatchCount)"
    )
    let retained = WorkingTreeWatch.shared(for: repo.path, gitDirectory: gitDir)
    try require(retained === realWatch, "real checkout watch was evicted by ephemeral roots")

    // Real detached worktree marked ephemeral computes trees on demand without taking a watch slot.
    let ephemeralWT = root.appendingPathComponent("wt-ephemeral", isDirectory: true)
    WorkingTreeWatch.markEphemeral(ephemeralWT)
    try await Git(repo.path).addDetachedWorktree(at: ephemeralWT.path, commit: head)
    let treeBefore = try await Git(ephemeralWT.path).currentTree()
    try Data("modified in ephemeral copy\n".utf8).write(to: ephemeralWT.appendingPathComponent("file.txt"))
    let treeAfter = try await Git(ephemeralWT.path).currentTree()
    try require(!treeBefore.isEmpty && !treeAfter.isEmpty && treeBefore != treeAfter, "ephemeral worktree on-demand currentTree() did not reflect file edit")
    try require(WorkingTreeWatch.activeWatchCount == baselineCount, "ephemeral worktree currentTree() consumed an LRU slot")

    // Marking an already-watched directory ephemeral evicts its watch immediately.
    let watchedOther = root.appendingPathComponent("watched-other", isDirectory: true)
    try FileManager.default.createDirectory(at: watchedOther, withIntermediateDirectories: true)
    let otherWatch = WorkingTreeWatch.shared(for: watchedOther.path, gitDirectory: gitDir)
    try require(otherWatch != nil && WorkingTreeWatch.activeWatchCount == baselineCount + 1, "expected second non-ephemeral watch to register")
    WorkingTreeWatch.markEphemeral(watchedOther)
    try require(WorkingTreeWatch.activeWatchCount == baselineCount, "markEphemeral did not evict pre-existing watch")
    try require(WorkingTreeWatch.shared(for: watchedOther.path, gitDirectory: gitDir) == nil, "watch was recreated after markEphemeral")
    WorkingTreeWatch.unmarkEphemeral(watchedOther)

    // unmarkEphemeral matches cleanly even after the worktree directory is deleted from disk.
    try await Git(repo.path).removeWorktree(at: ephemeralWT.path, force: true)
    try require(!FileManager.default.fileExists(atPath: ephemeralWT.path), "expected ephemeralWT to be deleted before unmarkEphemeral")
    WorkingTreeWatch.unmarkEphemeral(ephemeralWT)
    try require(!WorkingTreeWatch.isEphemeral(ephemeralWT), "unmarkEphemeral failed to clear deleted worktree root")
    for dir in ephemeralDirs { WorkingTreeWatch.unmarkEphemeral(dir) }

    print("PASS ephemeral roots take no LRU slot, preserve live watches, capture trees on demand, and unmark cleanly after deletion")
}

@main
enum GitScalingChecks {
    static func main() async {
        if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--hold-lease" {
            do {
                try await runLeaseHolderChild(
                    mode: CommandLine.arguments[2],
                    repoPath: CommandLine.arguments[3],
                    readyPath: CommandLine.arguments[4],
                    releasePath: CommandLine.arguments[5]
                )
                return
            } catch {
                fputs("CHILD FAIL: \(error)\n", stderr)
                exit(1)
            }
        }
        do {
            let root = try makeTemporaryDirectory("suite")
            defer { try? FileManager.default.removeItem(at: root) }
            let seeded = try await seedRepository(at: root)
            let lockURL = try await repositoryLockURL(for: seeded.repo)
            try await testSharedLeasesOverlap(repo: seeded.repo, linked: seeded.linked, lockURL: lockURL)
            try await testExclusiveExcludesSharedAndWaitersWake(repo: seeded.repo, linked: seeded.linked, lockURL: lockURL)
            try await testWriterPreferenceAndStarvationFreedom(repo: seeded.repo, linked: seeded.linked, lockURL: lockURL)
            try await testCrossProcessExclusion(repo: seeded.repo, linked: seeded.linked, root: root, lockURL: lockURL)
            try await testLanesAndWorktreeBarrier(repo: seeded.repo, root: root, head: seeded.head)
            try await testEphemeralRootsTakeNoLRUSlot(repo: seeded.repo, root: root, head: seeded.head)
            print("OK: git scaling checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''

SHIMS_SWIFT = r'''import CryptoKit
import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct ShellResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
    var timedOut: Bool = false

    var succeeded: Bool { status == 0 }
    var output: String { String(decoding: stdout, as: UTF8.self) }
    var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    var trimmedOutput: String { output.trimmed }
    var failureMessage: String {
        let error = errorOutput.trimmed
        let message = error.isEmpty ? trimmedOutput : error
        return message.isEmpty ? "The command failed with exit code \(status)." : message
    }
}

struct ShellError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum LoginEnvironment {
    static var git: URL {
        if let path = ProcessInfo.processInfo.environment["TIVANO_CHECK_GIT"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }
    static var current: [String: String] { ProcessInfo.processInfo.environment }
    static func which(_ name: String, in environment: [String: String]? = nil) -> URL? { nil }
}

enum Shell {
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory
            .appendingPathComponent("tivano-git-scaling-cmd-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let stdinURL = scratch.appendingPathComponent("stdin")
        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        try (input ?? Data()).write(to: stdinURL)
        manager.createFile(atPath: stdoutURL.path, contents: nil)
        manager.createFile(atPath: stderrURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: stdinURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.environment = environment ?? LoginEnvironment.current
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in
                continuation.resume()
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        return ShellResult(
            status: process.terminationStatus,
            stdout: try Data(contentsOf: stdoutURL),
            stderr: try Data(contentsOf: stderrURL)
        )
    }

    static func run(
        tool name: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        guard let executable = LoginEnvironment.which(name) else {
            throw ShellError("\(name) was not found on your PATH.")
        }
        return try await run(executable, arguments, in: directory, environment: environment, input: input, timeout: timeout)
    }
}

/// Isolated lock directory inside the check's temporary folder so real Application Support is never touched.
enum SharedResourceLock {
    static func url(resource: String) -> URL {
        let hash = SHA256.hash(data: Data(resource.utf8)).map { String(format: "%02x", $0) }.joined()
        let base = ProcessInfo.processInfo.environment["TIVANO_CHECK_LOCKS_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("tivano-check-locks", isDirectory: true)
        return base.appendingPathComponent("\(hash).lock")
    }
}

struct CursorOriginRemote: Equatable, Sendable {
    let owner: String
    let repo: String
    var fullName: String { "\(owner)/\(repo)" }
    var webURL: URL {
        URL(string: "https://cursor.com/codebase")!.appendingPathComponent(owner).appendingPathComponent(repo)
    }
    init?(remote: String) { nil }
}

struct MergeRequestLink: Equatable, Sendable {
    enum Forge: Equatable, Sendable { case gitlab, github, cursorOrigin, gitea }
    var url: URL
    var forge: Forge
    var number: Int
    var originRepository: String? { nil }
    init?(url: URL) { nil }
}

enum CodeHostID {
    static func remoteHost(from remote: String) -> String? { nil }
    static func resolveForge(remote: String, configuredHosts: [String: MergeRequestLink.Forge]) -> MergeRequestLink.Forge { .gitea }
}

enum CodeHostCLI {
    static func configuredHostsSnapshot() -> [String: MergeRequestLink.Forge] { [:] }
    static func resolveConfiguredHosts() async -> [String: MergeRequestLink.Forge] { [:] }
}

struct RevertPreview: Sendable {
    struct File: Identifiable, Sendable {
        let path: String
        let additions: Int
        let deletions: Int
        let isBinary: Bool
        var isKept = false
        var id: String { path }
    }
    var files: [File]
    init(files: [File]) { self.files = files }
    init(numstat text: String) throws { files = [] }
}
'''


def require_exact_count(text: str, pattern: str, expected: int, label: str, failures: list[str], flags: int = 0) -> None:
    count = len(re.findall(pattern, text, flags=flags))
    if count != expected:
        failures.append(f"{label}: expected {expected} match(es) for /{pattern}/, found {count}")


def check_static_markers(failures: list[str]) -> None:
    git_text = GIT_SOURCE.read_text(encoding="utf-8")
    watch_text = WATCH_SOURCE.read_text(encoding="utf-8")

    # 1. Worktree lane split from network (.long) lane with activeProcessorCount/2 sizing.
    require_exact_count(
        git_text,
        r"\bcase\s+read,\s*checkpoint,\s*worktree,\s*long\b",
        1,
        "Git.swift GitLane cases",
        failures,
    )
    require_exact_count(
        git_text,
        r'case\s+"fetch",\s*"push",\s*"pull",\s*"clone":\s*\.long\b',
        1,
        "Git.swift network lane routing",
        failures,
    )
    require_exact_count(
        git_text,
        r'case\s+"worktree":\s*\.worktree\b',
        1,
        "Git.swift worktree lane routing",
        failures,
    )
    require_exact_count(
        git_text,
        r"^\s*min\(6,\s*max\(3,\s*activeProcessorCount\s*/\s*2\)\)\s*$",
        1,
        "Git.swift worktree lane capacity formula",
        failures,
        flags=re.MULTILINE,
    )

    # 2. Per-repository WorktreeBarrier serializing exclusive subcommands like prune.
    require_exact_count(git_text, r"\bactor\s+WorktreeBarrier\b", 1, "Git.swift WorktreeBarrier", failures)
    require_exact_count(
        git_text,
        r"\bstatic\s+func\s+isExclusiveWorktreeSubcommand\s*\(",
        1,
        "Git.swift isExclusiveWorktreeSubcommand",
        failures,
    )
    if '"prune"' not in git_text:
        failures.append("Git.swift: exclusive worktree subcommands must cover \"prune\"")

    # 3. In-process FIFO writer-preferring RepositoryLeaseGate + flock RepositoryLease + adaptive backoff.
    require_exact_count(
        git_text,
        r"\bfinal\s+class\s+RepositoryLeaseGate\b",
        1,
        "Git.swift RepositoryLeaseGate",
        failures,
    )
    require_exact_count(
        git_text,
        r"RepositoryLeaseGate\.shared\.acquire\(",
        2,
        "Git.swift RepositoryLeaseGate.shared.acquire in write and shared/mode lease paths",
        failures,
    )
    require_exact_count(
        git_text,
        r"RepositoryLeaseGate\.attach\(",
        1,
        "Git.swift RepositoryLeaseGate.attach for SharedLibraryLease release",
        failures,
    )
    require_exact_count(git_text, r"\bfinal\s+class\s+RepositoryLease\b", 1, "Git.swift RepositoryLease", failures)
    if "LOCK_SH" not in git_text or "LOCK_EX" not in git_text:
        failures.append("Git.swift: RepositoryLease must use flock LOCK_SH and LOCK_EX")
    require_exact_count(
        git_text,
        r"\bfunc\s+repositoryWriteLease\s*\(\s*wait:\s*Bool\s*=\s*false\s*\)",
        1,
        "Git.swift repositoryWriteLease",
        failures,
    )
    require_exact_count(
        git_text,
        r"\bfunc\s+repositorySharedLease\s*\(\s*wait:\s*Bool\s*=\s*false\s*\)",
        1,
        "Git.swift repositorySharedLease",
        failures,
    )
    if "Task.sleep(for: .milliseconds(150))" in git_text:
        failures.append("Git.swift: fixed 150 ms lease poll must be replaced with adaptive backoff")
    require_exact_count(
        git_text,
        r"min\(backoffMilliseconds\s*\*\s*2,\s*150\)",
        2,
        "Git.swift adaptive backoff doubling up to 150 ms",
        failures,
    )

    # 4. WorkingTreeWatch ephemeral mode markers.
    require_exact_count(
        watch_text,
        r"\bstatic\s+func\s+markEphemeral\s*\(\s*_\s+root:\s*URL\s*\)",
        1,
        "WorkingTreeWatch.swift markEphemeral(_:)",
        failures,
    )
    require_exact_count(
        watch_text,
        r"\bstatic\s+func\s+unmarkEphemeral\s*\(\s*_\s+root:\s*URL\s*\)",
        1,
        "WorkingTreeWatch.swift unmarkEphemeral(_:)",
        failures,
    )
    require_exact_count(
        watch_text,
        r"\bprivate\s+static\s+let\s+ephemeralRoots\b",
        1,
        "WorkingTreeWatch.swift ephemeralRoots set",
        failures,
    )


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-git-scaling-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        locks_dir = directory / "locks"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)
        locks_dir.mkdir(mode=0o700)

        main_path = directory / "ChecksMain.swift"
        shims_path = directory / "Shims.swift"
        binary = directory / "git-scaling-checks"
        module_cache = directory / "ModuleCache"

        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(PATH_IDENTITY_SOURCE),
            str(SHARED_LEASE_SOURCE),
            str(WATCH_SOURCE),
            str(GIT_SOURCE),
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
                timeout=150,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to invoke swiftc: {exc}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        git = shutil.which("git") or "/usr/bin/git"
        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_ATTR_NOSYSTEM"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["TIVANO_CHECK_GIT"] = git
        env["TIVANO_CHECK_LOCKS_DIR"] = str(locks_dir)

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
            failures.append(f"failed to execute compiled git-scaling-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled git-scaling-checks exited with status {run.returncode}")


def main() -> int:
    failures: list[str] = []
    missing = [path for path in REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    check_static_markers(failures)
    if not failures:
        run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
