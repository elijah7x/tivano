#!/usr/bin/env python3
"""Offline checks for bounded ACP/Codex session event backlog and SessionEventQueue.

1. Static source guards verify:
   - `StdioProcess` exposes `outputBacklogLimit: Int = 256 * 1024 * 1024`,
     `BacklogHold`, `MessageStream.frames` (while keeping `Element == JSONValue`),
     and `outputBacklogBytes`.
   - `JSONRPC.swift` defines `@MainActor final class SessionEventQueue` and wires
     `JSONRPCConnection` over `process.messages.frames` with `holdCurrentFrame()`
     and `.outputBacklog` close classification.
   - `ACPSession.swift` and `CodexSession.swift` use `SessionEventQueue`, take a
     backlog hold for notification and request frames without strong connection
     captures, enqueue `onClose` without a hold, cancel the queue in `isolated deinit`,
     and no longer carry their duplicated `drainEvents()` / `eventQueueHead` copies.
   - No production `StdioProcess(...)` call site under `Tivano/` passes `outputBacklogLimit:`.
2. Compiles real `StdioProcess.swift`, `StdioFramer.swift`, `JSONValue.swift`, and
   `JSONRPC.swift` with small shims and drives `scripts/fixtures/event_flood_peer.py`:
   - `queue-order`: `SessionEventQueue` runs operations in arrival order, one at a time,
     holding back later operations while an earlier operation awaits, and preserves order
     across queue compaction.
   - `held-bytes-accounting`: while a notification handler is held back, `StdioProcess`
     counts all queued frames' bytes in `outputBacklogBytes`, returns to 0 once drained,
     and releases dropped operations' holds on `cancel()`.
   - `backlog-overflow-closes`: with a small `outputBacklogLimit`, continued notifications
     while the handler is held back fail `StdioProcess` with the existing 256 MB backlog
     text, close `JSONRPCConnection` with `.outputBacklog`, and still run the queued
     `onClose` event once prior work unwinds.
   - `stop-drops-queued`: `stop()` while events are queued delivers nothing afterwards
     and returns `outputBacklogBytes` to 0.
   - `fatal-close-drains-turn`: fatal close during a turn (peer exit or backlog overflow)
     and RPC error after queued deltas deliver all queued deltas before failed turn
     completion and none after it.
   - `request-and-unclaimed-frames`: a held `onRequest` frame and unclaimed request,
     notification, matched response, and unmatched response frames each return
     `outputBacklogBytes` to 0.
   - `cancel-then-enqueue`: `cancel()` permanently cancels the queue so late enqueues
     release their holds at once, never run, and never overlap an in-flight operation.

Offline only; cleans up any spawned harness process in a `finally` block.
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

ROOT = Path(__file__).resolve().parents[1]
TIVANO_DIR = ROOT / 'Tivano'
STDIO_PROCESS = ROOT / 'Tivano/Core/Support/StdioProcess.swift'
STREAM_COALESCING = ROOT / 'Tivano/Core/Support/StreamCoalescing.swift'
STDIO_FRAMER = ROOT / 'Tivano/Core/Support/StdioFramer.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
JSON_RPC = ROOT / 'Tivano/Core/Support/JSONRPC.swift'
ACP_SESSION = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
CODEX_SESSION = ROOT / 'Tivano/Services/Providers/CodexSession.swift'
FIXTURE = ROOT / 'scripts/fixtures/event_flood_peer.py'

SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
'''

DRIVER_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message: message) }
}

@MainActor
final class Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@MainActor
func waitUntil(timeout: Duration, _ predicate: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return predicate()
}

@MainActor
final class OrderState {
    var events: [String] = []
    var active = 0
    var maxActive = 0
    var compactionOrder: [Int] = []
}

@MainActor
final class HeldBytesState {
    var received = 0
    var handledSeqs: [Int] = []
    var closed = false
}

@MainActor
final class OverflowState {
    var received = 0
    var handledCount = 0
    var closeTails: [String] = []
}

@MainActor
final class StopState {
    var received = 0
    var isStopping = false
    var delivered: [String] = []
    var ranQueuedAfterStop = 0
    var closeCount = 0
}

@MainActor
final class TurnCloseState {
    var received = 0
    var promptActive = true
    var holdsClose = false
    var heldCloseTail: String?
    var deliveredBeforeEnd: [Int] = []
    var deliveredAfterEnd: [Int] = []
    var turnEndErrors: [String] = []
    var exitedTails: [String] = []
    var timeline: [String] = []
    var caughtError: Error?

    func finishPrompt(_ error: String) {
        guard promptActive else { return }
        promptActive = false
        turnEndErrors.append(error)
        timeline.append("end")
    }
}

@MainActor
final class MixedFrameState {
    var handledHeldRequests: [String] = []
    var unclaimedRequests: [String] = []
    var unclaimedNotifications = 0
    var sawMarker = false
}

@MainActor
final class LateHoldState {
    var received = 0
    var active = 0
    var maxActive = 0
    var handledSeqs: [Int] = []
    var lateRan = 0
    var stashedLateHold: StdioProcess.BacklogHold?
}

@main
struct SessionEventQueueDriver {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 5 else {
            fputs("FAIL: usage: driver <scenario> <workDir> <pythonPath> <fixturePath>\n", stderr)
            exit(1)
        }
        let scenario = args[1]
        let workDir = args[2]
        let pythonPath = args[3]
        let fixturePath = args[4]
        let workURL = URL(fileURLWithPath: workDir, isDirectory: true)
        let pythonURL = URL(fileURLWithPath: pythonPath)
        let env = ProcessInfo.processInfo.environment

        do {
            switch scenario {
            case "queue-order":
                try await runQueueOrderScenario()
            case "held-bytes-accounting":
                try await runHeldBytesScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            case "backlog-overflow-closes":
                try await runBacklogOverflowScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            case "stop-drops-queued":
                try await runStopDropsQueuedScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            case "fatal-close-drains-turn":
                try await runFatalCloseDrainsTurnScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            case "request-and-unclaimed-frames":
                try await runRequestAndUnclaimedFramesScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            case "cancel-then-enqueue":
                try await runCancelThenEnqueueScenario(
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env
                )
            default:
                throw CheckFailure(message: "unknown scenario: \(scenario)")
            }
            print("PASS \(scenario)")
            exit(0)
        } catch {
            fputs("FAIL [\(scenario)]: \(error)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    static func runQueueOrderScenario() async throws {
        let queue = SessionEventQueue()
        let state = OrderState()
        let enteredFirst = Gate()
        let releaseFirst = Gate()

        queue.enqueue {
            state.active += 1
            state.maxActive = max(state.maxActive, state.active)
            state.events.append("start-1")
            enteredFirst.open()
            await releaseFirst.wait()
            state.events.append("end-1")
            state.active -= 1
        }
        queue.enqueue {
            state.active += 1
            state.maxActive = max(state.maxActive, state.active)
            state.events.append("start-2")
            await Task.yield()
            state.events.append("end-2")
            state.active -= 1
        }
        queue.enqueue {
            state.active += 1
            state.maxActive = max(state.maxActive, state.active)
            state.events.append("start-3")
            state.events.append("end-3")
            state.active -= 1
        }

        await enteredFirst.wait()
        try? await Task.sleep(for: .milliseconds(30))
        try require(
            state.events == ["start-1"],
            "queue-order: operation 2 started before awaiting operation 1 finished: \(state.events)"
        )
        try require(state.active == 1, "queue-order: expected active == 1 while blocked, got \(state.active)")

        releaseFirst.open()
        await queue.drainCurrent()

        try require(
            state.events == ["start-1", "end-1", "start-2", "end-2", "start-3", "end-3"],
            "queue-order: unexpected execution order \(state.events)"
        )
        try require(state.maxActive == 1, "queue-order: expected maxActive == 1, got \(state.maxActive)")
        try require(state.active == 0, "queue-order: expected active == 0, got \(state.active)")
        try require(queue.task == nil, "queue-order: expected queue.task == nil after drain")

        for index in 0..<150 {
            queue.enqueue {
                state.compactionOrder.append(index)
            }
        }
        await queue.drainCurrent()
        try require(
            state.compactionOrder == Array(0..<150),
            "queue-order: compaction broke arrival order (count=\(state.compactionOrder.count))"
        )
        try require(queue.task == nil, "queue-order: expected queue.task == nil after compaction drain")
    }

    @MainActor
    static func runHeldBytesScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        let frameSize = 512
        let frameCount = 6
        let expectedBytes = frameSize * frameCount

        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--size", "\(frameSize)", "--count", "\(frameCount)", "--stay-open"],
            directory: workURL,
            environment: env,
            outputBacklogLimit: 64 * 1024
        )
        let connection = JSONRPCConnection(process: process, sendsVersion: true)
        let queue = SessionEventQueue()
        let state = HeldBytesState()
        let enteredFirst = Gate()
        let releaseFirst = Gate()

        connection.onNotification = { [weak connection] method, params in
            guard method == "fixture/flood" else { return }
            let hold = connection?.holdCurrentFrame()
            state.received += 1
            let seq = params["seq"]?.int ?? -1
            queue.enqueue(hold: hold) {
                if seq == 0 {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                state.handledSeqs.append(seq)
            }
        }
        connection.onClose = { _ in
            queue.enqueue {
                state.closed = true
            }
        }

        try connection.start()
        await enteredFirst.wait()
        let arrived = await waitUntil(timeout: .seconds(5)) { state.received == frameCount }
        try require(arrived, "held-bytes-accounting: expected \(frameCount) notifications, got \(state.received)")
        try require(state.handledSeqs.isEmpty, "held-bytes-accounting: handler 0 should still be held back")
        try require(!connection.isClosed, "held-bytes-accounting: connection closed unexpectedly")
        try require(process.failureReason == nil, "held-bytes-accounting: unexpected failureReason \(process.failureReason ?? "")")
        try require(
            process.outputBacklogBytes == expectedBytes,
            "held-bytes-accounting: expected \(expectedBytes) held bytes while queued, got \(process.outputBacklogBytes)"
        )

        releaseFirst.open()
        await queue.drainCurrent()

        try require(
            state.handledSeqs == Array(0..<frameCount),
            "held-bytes-accounting: unexpected handled sequence \(state.handledSeqs)"
        )
        try require(
            process.outputBacklogBytes == 0,
            "held-bytes-accounting: expected 0 held bytes after drain, got \(process.outputBacklogBytes)"
        )

        await connection.closeAndWait(timeout: 5)
        await queue.drainCurrent()
        try require(state.closed, "held-bytes-accounting: expected close event after closeAndWait")

        // Verify cancel() releases holds for dropped queued operations.
        let dropCount = 4
        let dropExpected = frameSize * dropCount
        let dropProcess = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--size", "\(frameSize)", "--count", "\(dropCount)", "--stay-open"],
            directory: workURL,
            environment: env,
            outputBacklogLimit: 64 * 1024
        )
        let dropConnection = JSONRPCConnection(process: dropProcess, sendsVersion: true)
        let dropQueue = SessionEventQueue()
        let dropState = HeldBytesState()
        let dropEntered = Gate()
        let dropRelease = Gate()

        dropConnection.onNotification = { [weak dropConnection] method, params in
            guard method == "fixture/flood" else { return }
            let hold = dropConnection?.holdCurrentFrame()
            dropState.received += 1
            let seq = params["seq"]?.int ?? -1
            dropQueue.enqueue(hold: hold) {
                if seq == 0 {
                    dropEntered.open()
                    await dropRelease.wait()
                }
                dropState.handledSeqs.append(seq)
            }
        }

        try dropConnection.start()
        await dropEntered.wait()
        let dropArrived = await waitUntil(timeout: .seconds(5)) { dropState.received == dropCount }
        try require(dropArrived, "held-bytes-accounting: drop subcase expected \(dropCount) notifications, got \(dropState.received)")
        try require(
            dropProcess.outputBacklogBytes == dropExpected,
            "held-bytes-accounting: drop subcase expected \(dropExpected) held bytes before cancel, got \(dropProcess.outputBacklogBytes)"
        )

        dropQueue.cancel()
        try require(
            dropProcess.outputBacklogBytes == frameSize,
            "held-bytes-accounting: expected \(frameSize) bytes held by in-flight op after cancel, got \(dropProcess.outputBacklogBytes)"
        )

        dropRelease.open()
        let zeroAfterCancel = await waitUntil(timeout: .seconds(5)) { dropProcess.outputBacklogBytes == 0 }
        try require(
            zeroAfterCancel,
            "held-bytes-accounting: expected 0 held bytes after cancelled op unwound, got \(dropProcess.outputBacklogBytes)"
        )
        try require(
            dropState.handledSeqs == [0],
            "held-bytes-accounting: dropped queued ops should not run, got \(dropState.handledSeqs)"
        )
        await dropConnection.closeAndWait(timeout: 5)
    }

    @MainActor
    static func runBacklogOverflowScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        let cap = 4096
        let frameSize = 512
        let frameCount = 64
        let expectedReason = "The agent output backlog exceeded 256 MB."

        let process = StdioProcess(
            executable: pythonURL,
            arguments: [
                "-B", fixturePath,
                "--size", "\(frameSize)",
                "--count", "\(frameCount)",
                "--delay-ms", "5",
                "--stay-open",
            ],
            directory: workURL,
            environment: env,
            outputBacklogLimit: cap
        )
        let connection = JSONRPCConnection(process: process, sendsVersion: true)
        let queue = SessionEventQueue()
        let state = OverflowState()
        let enteredFirst = Gate()
        let releaseFirst = Gate()

        connection.onNotification = { [weak connection] method, params in
            guard method == "fixture/flood" else { return }
            let hold = connection?.holdCurrentFrame()
            state.received += 1
            let seq = params["seq"]?.int ?? -1
            queue.enqueue(hold: hold) {
                if seq == 0 {
                    enteredFirst.open()
                    await releaseFirst.wait()
                }
                state.handledCount += 1
            }
        }
        connection.onClose = { tail in
            queue.enqueue {
                state.closeTails.append(tail)
            }
        }

        try connection.start()
        let pendingRequest: Task<Error?, Never> = Task { @MainActor in
            do {
                _ = try await connection.request("fixture/pending")
                return nil
            } catch {
                return error
            }
        }

        await enteredFirst.wait()
        let closed = await waitUntil(timeout: .seconds(10)) { connection.isClosed }
        try require(
            closed,
            "backlog-overflow-closes: connection did not close on overflow (received=\(state.received), backlog=\(process.outputBacklogBytes), failureReason=\(process.failureReason ?? "nil"))"
        )
        try require(
            process.failureReason == expectedReason,
            "backlog-overflow-closes: expected failureReason \(expectedReason), got \(process.failureReason ?? "nil")"
        )
        try require(
            state.received >= 1 && state.received < frameCount,
            "backlog-overflow-closes: expected cap to stop flood before \(frameCount) frames, received \(state.received)"
        )
        try require(
            state.closeTails.isEmpty,
            "backlog-overflow-closes: close event ran ahead of blocked queue entry"
        )

        let pendingError = await pendingRequest.value
        guard let rpcError = pendingError as? RPCError else {
            throw CheckFailure(message: "backlog-overflow-closes: expected RPCError for pending request, got \(String(describing: pendingError))")
        }
        try require(rpcError.isLocalClose, "backlog-overflow-closes: expected isLocalClose == true")
        try require(
            rpcError.localCloseKind == .outputBacklog,
            "backlog-overflow-closes: expected localCloseKind == .outputBacklog, got \(String(describing: rpcError.localCloseKind))"
        )
        try require(
            rpcError.message == expectedReason,
            "backlog-overflow-closes: expected RPCError message \(expectedReason), got \(rpcError.message)"
        )

        releaseFirst.open()
        await queue.drainCurrent()
        let closeRan = await waitUntil(timeout: .seconds(5)) { state.closeTails.count == 1 }
        try require(closeRan, "backlog-overflow-closes: close event did not run after overflow")
        try require(
            state.closeTails == [expectedReason],
            "backlog-overflow-closes: expected close tail [\(expectedReason)], got \(state.closeTails)"
        )
        try require(
            state.handledCount == state.received,
            "backlog-overflow-closes: expected all \(state.received) queued notifications to finish before close, handled \(state.handledCount)"
        )

        await connection.closeAndWait(timeout: 5)
    }

    @MainActor
    static func runStopDropsQueuedScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        let frameSize = 512
        let frameCount = 10
        let expectedBytes = frameSize * frameCount

        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--mode", "flood", "--size", "\(frameSize)", "--count", "\(frameCount)", "--stay-open"],
            directory: workURL,
            environment: env,
            outputBacklogLimit: 64 * 1024
        )
        let connection = JSONRPCConnection(process: process, sendsVersion: true)
        let queue = SessionEventQueue()
        let state = StopState()
        let enteredFirst = Gate()
        let releaseFirst = Gate()

        connection.onNotification = { [weak connection] method, params in
            guard method == "fixture/flood" else { return }
            let hold = connection?.holdCurrentFrame()
            state.received += 1
            let seq = params["seq"]?.int ?? -1
            queue.enqueue(hold: hold) {
                if seq == 0 {
                    enteredFirst.open()
                    await releaseFirst.wait()
                    guard !state.isStopping else { return }
                    state.delivered.append("delta-0")
                    return
                }
                if state.isStopping {
                    state.ranQueuedAfterStop += 1
                }
                state.delivered.append("delta-\(seq)")
            }
        }
        connection.onClose = { _ in
            queue.enqueue {
                state.closeCount += 1
            }
        }

        try connection.start()
        await enteredFirst.wait()
        let arrived = await waitUntil(timeout: .seconds(5)) { state.received == frameCount }
        try require(arrived, "stop-drops-queued: expected \(frameCount) notifications, got \(state.received)")
        try require(
            process.outputBacklogBytes == expectedBytes,
            "stop-drops-queued: expected \(expectedBytes) held bytes before stop, got \(process.outputBacklogBytes)"
        )

        // Mirrors ACPSession.stop() / CodexSession.stop(): close connection then cancel queue.
        state.isStopping = true
        connection.close()
        queue.cancel()

        try require(
            process.outputBacklogBytes == frameSize,
            "stop-drops-queued: expected \(frameSize) bytes held by in-flight op right after stop, got \(process.outputBacklogBytes)"
        )
        try require(state.delivered.isEmpty, "stop-drops-queued: unexpected delivery before unwind: \(state.delivered)")
        try require(state.closeCount == 0, "stop-drops-queued: onClose should be dropped on stop, got \(state.closeCount)")

        // Late enqueue after stop must never execute.
        queue.enqueue {
            state.ranQueuedAfterStop += 1
            state.delivered.append("late")
        }

        releaseFirst.open()
        await queue.drainCurrent()
        await connection.closeAndWait(timeout: 5)

        try require(
            state.delivered.isEmpty,
            "stop-drops-queued: expected zero events delivered after stop, got \(state.delivered)"
        )
        try require(
            state.ranQueuedAfterStop == 0,
            "stop-drops-queued: queued or late ops ran after stop (count=\(state.ranQueuedAfterStop))"
        )
        try require(
            state.closeCount == 0,
            "stop-drops-queued: expected onClose not to run after stop, got \(state.closeCount)"
        )
        try require(
            process.outputBacklogBytes == 0,
            "stop-drops-queued: expected 0 backlog bytes after stop unwind, got \(process.outputBacklogBytes)"
        )
        try require(queue.task == nil, "stop-drops-queued: expected queue.task == nil after stop unwind")
    }

    @MainActor
    static func runFatalCloseDrainsTurnScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        // Subcase 1: peer exits mid-turn while deltas are still queued.
        do {
            let frameSize = 512
            let frameCount = 6
            let process = StdioProcess(
                executable: pythonURL,
                arguments: ["-B", fixturePath, "--mode", "turn-exit", "--size", "\(frameSize)", "--count", "\(frameCount)"],
                directory: workURL,
                environment: env,
                outputBacklogLimit: 64 * 1024
            )
            let connection = JSONRPCConnection(process: process, sendsVersion: true)
            let queue = SessionEventQueue()
            let state = TurnCloseState()
            let enteredFirst = Gate()
            let releaseFirst = Gate()

            let completeClose: @MainActor (String) -> Void = { tail in
                if state.promptActive {
                    state.finishPrompt(tail.isEmpty ? "The agent exited." : tail)
                }
                state.exitedTails.append(tail)
                state.timeline.append("exited")
            }

            connection.onNotification = { [weak connection] method, params in
                guard method == "fixture/delta" else { return }
                let hold = connection?.holdCurrentFrame()
                state.received += 1
                let seq = params["seq"]?.int ?? -1
                queue.enqueue(hold: hold) {
                    if seq == 0 {
                        enteredFirst.open()
                        await releaseFirst.wait()
                    }
                    state.timeline.append("delta-\(seq)")
                    if state.promptActive {
                        state.deliveredBeforeEnd.append(seq)
                    } else {
                        state.deliveredAfterEnd.append(seq)
                    }
                }
            }
            connection.onClose = { tail in
                queue.enqueue {
                    if state.holdsClose {
                        state.heldCloseTail = tail
                        return
                    }
                    completeClose(tail)
                }
            }

            try connection.start()
            let turnTask = Task { @MainActor in
                do {
                    _ = try await connection.request("session/prompt", ["seq": 1])
                    await queue.drainCurrent()
                    state.finishPrompt("unexpected-success")
                } catch {
                    state.caughtError = error
                    state.holdsClose = true
                    await queue.drainCurrent()
                    state.holdsClose = false
                    state.finishPrompt(error.localizedDescription)
                    if let tail = state.heldCloseTail {
                        state.heldCloseTail = nil
                        completeClose(tail)
                    }
                }
            }

            await enteredFirst.wait()
            let closedAndCaught = await waitUntil(timeout: .seconds(5)) {
                connection.isClosed && state.caughtError != nil && state.received == frameCount
            }
            try require(
                closedAndCaught,
                "fatal-close-drains-turn(exit): expected closed+caught+received=\(frameCount), got closed=\(connection.isClosed) caught=\(state.caughtError != nil) received=\(state.received)"
            )
            try require(
                state.turnEndErrors.isEmpty,
                "fatal-close-drains-turn(exit): failed turn ended before queued deltas drained: \(state.turnEndErrors)"
            )

            releaseFirst.open()
            await turnTask.value
            await queue.drainCurrent()

            try require(
                state.deliveredBeforeEnd == Array(0..<frameCount),
                "fatal-close-drains-turn(exit): expected all \(frameCount) deltas before turn end, got \(state.deliveredBeforeEnd)"
            )
            try require(
                state.deliveredAfterEnd.isEmpty,
                "fatal-close-drains-turn(exit): deltas arrived after failed turn ended: \(state.deliveredAfterEnd)"
            )
            try require(
                state.turnEndErrors.count == 1,
                "fatal-close-drains-turn(exit): expected exactly 1 failed turn completion, got \(state.turnEndErrors)"
            )
            try require(
                !state.turnEndErrors[0].isEmpty,
                "fatal-close-drains-turn(exit): expected non-empty failure description"
            )
            guard let exitRPCError = state.caughtError as? RPCError, exitRPCError.isLocalClose else {
                throw CheckFailure(message: "fatal-close-drains-turn(exit): expected local-close RPCError, got \(String(describing: state.caughtError))")
            }
            if case .some(.exited) = exitRPCError.localCloseKind {
                // Expected local close kind for peer exit.
            } else {
                throw CheckFailure(message: "fatal-close-drains-turn(exit): expected .exited localCloseKind, got \(String(describing: exitRPCError.localCloseKind))")
            }
            try require(
                state.turnEndErrors == [exitRPCError.localizedDescription],
                "fatal-close-drains-turn(exit): expected turnEndErrors == [\(exitRPCError.localizedDescription)], got \(state.turnEndErrors)"
            )
            let endIndices = state.timeline.indices.filter { state.timeline[$0] == "end" }
            let exitedIndices = state.timeline.indices.filter { state.timeline[$0] == "exited" }
            try require(
                endIndices.count == 1,
                "fatal-close-drains-turn(exit): expected exactly 1 end in timeline, got \(state.timeline)"
            )
            try require(
                exitedIndices.count == 1,
                "fatal-close-drains-turn(exit): expected exactly 1 exited in timeline, got \(state.timeline)"
            )
            let endIndex = endIndices[0]
            let exitedIndex = exitedIndices[0]
            try require(
                exitedIndex > endIndex,
                "fatal-close-drains-turn(exit): expected exited after end in timeline, got \(state.timeline)"
            )
            let deltaIndices = state.timeline.indices.filter { state.timeline[$0].hasPrefix("delta-") }
            try require(
                deltaIndices.count == frameCount && deltaIndices.allSatisfy { $0 < endIndex },
                "fatal-close-drains-turn(exit): expected all \(frameCount) delta-* entries before end in timeline, got \(state.timeline)"
            )
            try require(
                state.exitedTails.count == 1,
                "fatal-close-drains-turn(exit): expected 1 close tail, got \(state.exitedTails)"
            )
            try require(
                process.outputBacklogBytes == 0,
                "fatal-close-drains-turn(exit): expected 0 backlog bytes after drain, got \(process.outputBacklogBytes)"
            )
            try require(queue.task == nil, "fatal-close-drains-turn(exit): expected queue.task == nil")
            await connection.closeAndWait(timeout: 5)
        }

        // Subcase 2: output backlog limit trips mid-turn while deltas are queued.
        do {
            let cap = 4096
            let frameSize = 512
            let frameCount = 64
            let expectedReason = "The agent output backlog exceeded 256 MB."
            let process = StdioProcess(
                executable: pythonURL,
                arguments: [
                    "-B", fixturePath,
                    "--mode", "turn-overflow",
                    "--size", "\(frameSize)",
                    "--count", "\(frameCount)",
                    "--delay-ms", "5",
                ],
                directory: workURL,
                environment: env,
                outputBacklogLimit: cap
            )
            let connection = JSONRPCConnection(process: process, sendsVersion: true)
            let queue = SessionEventQueue()
            let state = TurnCloseState()
            let enteredFirst = Gate()
            let releaseFirst = Gate()
            let completeClose: @MainActor (String) -> Void = { tail in
                if state.promptActive {
                    state.finishPrompt(tail.isEmpty ? "The agent exited." : tail)
                }
                state.exitedTails.append(tail)
                state.timeline.append("exited")
            }

            connection.onNotification = { [weak connection] method, params in
                guard method == "fixture/delta" else { return }
                let hold = connection?.holdCurrentFrame()
                state.received += 1
                let seq = params["seq"]?.int ?? -1
                queue.enqueue(hold: hold) {
                    if seq == 0 {
                        enteredFirst.open()
                        await releaseFirst.wait()
                    }
                    state.timeline.append("delta-\(seq)")
                    if state.promptActive {
                        state.deliveredBeforeEnd.append(seq)
                    } else {
                        state.deliveredAfterEnd.append(seq)
                    }
                }
            }
            connection.onClose = { tail in
                queue.enqueue {
                    if state.holdsClose {
                        state.heldCloseTail = tail
                        return
                    }
                    completeClose(tail)
                }
            }

            try connection.start()
            let turnTask = Task { @MainActor in
                do {
                    _ = try await connection.request("session/prompt", ["seq": 1])
                    await queue.drainCurrent()
                    state.finishPrompt("unexpected-success")
                } catch {
                    state.caughtError = error
                    state.holdsClose = true
                    await queue.drainCurrent()
                    state.holdsClose = false
                    state.finishPrompt(error.localizedDescription)
                    if let tail = state.heldCloseTail {
                        state.heldCloseTail = nil
                        completeClose(tail)
                    }
                }
            }

            await enteredFirst.wait()
            let overflowed = await waitUntil(timeout: .seconds(10)) {
                connection.isClosed && state.caughtError != nil
            }
            try require(
                overflowed,
                "fatal-close-drains-turn(overflow): expected backlog overflow close, closed=\(connection.isClosed) caught=\(state.caughtError != nil) received=\(state.received)"
            )
            try require(
                process.failureReason == expectedReason,
                "fatal-close-drains-turn(overflow): expected failureReason \(expectedReason), got \(process.failureReason ?? "nil")"
            )
            guard let rpcError = state.caughtError as? RPCError else {
                throw CheckFailure(message: "fatal-close-drains-turn(overflow): expected RPCError, got \(String(describing: state.caughtError))")
            }
            try require(
                rpcError.localCloseKind == .outputBacklog,
                "fatal-close-drains-turn(overflow): expected .outputBacklog, got \(String(describing: rpcError.localCloseKind))"
            )
            try require(
                state.received >= 1 && state.received < frameCount,
                "fatal-close-drains-turn(overflow): expected overflow before \(frameCount) frames, received \(state.received)"
            )
            try require(
                state.turnEndErrors.isEmpty,
                "fatal-close-drains-turn(overflow): failed turn ended before queued deltas drained: \(state.turnEndErrors)"
            )

            releaseFirst.open()
            await turnTask.value
            await queue.drainCurrent()

            try require(
                state.deliveredBeforeEnd == Array(0..<state.received),
                "fatal-close-drains-turn(overflow): expected all \(state.received) queued deltas before turn end, got \(state.deliveredBeforeEnd)"
            )
            try require(
                state.deliveredAfterEnd.isEmpty,
                "fatal-close-drains-turn(overflow): deltas arrived after failed turn ended: \(state.deliveredAfterEnd)"
            )
            try require(
                state.turnEndErrors == [expectedReason],
                "fatal-close-drains-turn(overflow): expected [\(expectedReason)], got \(state.turnEndErrors)"
            )
            try require(
                state.turnEndErrors == [rpcError.localizedDescription],
                "fatal-close-drains-turn(overflow): expected turnEndErrors == [\(rpcError.localizedDescription)], got \(state.turnEndErrors)"
            )
            let endIndices = state.timeline.indices.filter { state.timeline[$0] == "end" }
            let exitedIndices = state.timeline.indices.filter { state.timeline[$0] == "exited" }
            try require(
                endIndices.count == 1,
                "fatal-close-drains-turn(overflow): expected exactly 1 end in timeline, got \(state.timeline)"
            )
            try require(
                exitedIndices.count == 1,
                "fatal-close-drains-turn(overflow): expected exactly 1 exited in timeline, got \(state.timeline)"
            )
            let endIndex = endIndices[0]
            let exitedIndex = exitedIndices[0]
            try require(
                exitedIndex > endIndex,
                "fatal-close-drains-turn(overflow): expected exited after end in timeline, got \(state.timeline)"
            )
            let deltaIndices = state.timeline.indices.filter { state.timeline[$0].hasPrefix("delta-") }
            try require(
                deltaIndices.count == state.received && deltaIndices.allSatisfy { $0 < endIndex },
                "fatal-close-drains-turn(overflow): expected all \(state.received) delta-* entries before end in timeline, got \(state.timeline)"
            )
            try require(
                state.exitedTails == [expectedReason],
                "fatal-close-drains-turn(overflow): expected close tail [\(expectedReason)], got \(state.exitedTails)"
            )
            try require(
                process.outputBacklogBytes == 0,
                "fatal-close-drains-turn(overflow): expected 0 backlog bytes after drain, got \(process.outputBacklogBytes)"
            )
            try require(queue.task == nil, "fatal-close-drains-turn(overflow): expected queue.task == nil")
            await connection.closeAndWait(timeout: 5)
        }

        // Subcase 3: non-close RPC error after queued deltas still drains deltas before finishing the failed turn.
        do {
            let frameSize = 512
            let frameCount = 5
            let process = StdioProcess(
                executable: pythonURL,
                arguments: ["-B", fixturePath, "--mode", "turn-rpc-error", "--size", "\(frameSize)", "--count", "\(frameCount)"],
                directory: workURL,
                environment: env,
                outputBacklogLimit: 64 * 1024
            )
            let connection = JSONRPCConnection(process: process, sendsVersion: true)
            let queue = SessionEventQueue()
            let state = TurnCloseState()
            let enteredFirst = Gate()
            let releaseFirst = Gate()
            let completeClose: @MainActor (String) -> Void = { tail in
                if state.promptActive {
                    state.finishPrompt(tail.isEmpty ? "The agent exited." : tail)
                }
                state.exitedTails.append(tail)
                state.timeline.append("exited")
            }

            connection.onNotification = { [weak connection] method, params in
                guard method == "fixture/delta" else { return }
                let hold = connection?.holdCurrentFrame()
                state.received += 1
                let seq = params["seq"]?.int ?? -1
                queue.enqueue(hold: hold) {
                    if seq == 0 {
                        enteredFirst.open()
                        await releaseFirst.wait()
                    }
                    state.timeline.append("delta-\(seq)")
                    if state.promptActive {
                        state.deliveredBeforeEnd.append(seq)
                    } else {
                        state.deliveredAfterEnd.append(seq)
                    }
                }
            }
            connection.onClose = { tail in
                queue.enqueue {
                    if state.holdsClose {
                        state.heldCloseTail = tail
                        return
                    }
                    completeClose(tail)
                }
            }

            try connection.start()
            let turnTask = Task { @MainActor in
                do {
                    _ = try await connection.request("session/prompt", ["seq": 1])
                    await queue.drainCurrent()
                    state.finishPrompt("unexpected-success")
                } catch {
                    state.caughtError = error
                    state.holdsClose = true
                    await queue.drainCurrent()
                    state.holdsClose = false
                    state.finishPrompt(error.localizedDescription)
                    if let tail = state.heldCloseTail {
                        state.heldCloseTail = nil
                        completeClose(tail)
                    }
                }
            }

            await enteredFirst.wait()
            let caught = await waitUntil(timeout: .seconds(5)) {
                state.caughtError != nil && state.received == frameCount
            }
            try require(
                caught,
                "fatal-close-drains-turn(rpc-error): expected caught error and \(frameCount) deltas, got caught=\(state.caughtError != nil) received=\(state.received)"
            )
            try require(!connection.isClosed, "fatal-close-drains-turn(rpc-error): connection closed unexpectedly")
            try require(
                state.turnEndErrors.isEmpty,
                "fatal-close-drains-turn(rpc-error): failed turn ended before queued deltas drained: \(state.turnEndErrors)"
            )

            releaseFirst.open()
            await turnTask.value
            await queue.drainCurrent()

            try require(
                state.deliveredBeforeEnd == Array(0..<frameCount),
                "fatal-close-drains-turn(rpc-error): expected all \(frameCount) deltas before turn end, got \(state.deliveredBeforeEnd)"
            )
            try require(
                state.deliveredAfterEnd.isEmpty,
                "fatal-close-drains-turn(rpc-error): deltas arrived after failed turn ended: \(state.deliveredAfterEnd)"
            )
            try require(
                state.turnEndErrors == ["fixture turn error"],
                "fatal-close-drains-turn(rpc-error): expected [fixture turn error], got \(state.turnEndErrors)"
            )
            try require(
                process.outputBacklogBytes == 0,
                "fatal-close-drains-turn(rpc-error): expected 0 backlog bytes after drain, got \(process.outputBacklogBytes)"
            )
            try require(queue.task == nil, "fatal-close-drains-turn(rpc-error): expected queue.task == nil")
            await connection.closeAndWait(timeout: 5)
        }
    }

    @MainActor
    static func runRequestAndUnclaimedFramesScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        let frameSize = 512
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--mode", "mixed-frames", "--size", "\(frameSize)"],
            directory: workURL,
            environment: env,
            outputBacklogLimit: 64 * 1024
        )
        let connection = JSONRPCConnection(process: process, sendsVersion: true)
        let queue = SessionEventQueue()
        let state = MixedFrameState()
        let enteredRequest = Gate()
        let releaseRequest = Gate()

        connection.onRequest = { [weak connection] id, method, _ in
            if method == "fixture/held_request" {
                let hold = connection?.holdCurrentFrame()
                queue.enqueue(hold: hold) {
                    enteredRequest.open()
                    await releaseRequest.wait()
                    state.handledHeldRequests.append(id.key)
                }
            } else if method == "fixture/unclaimed_request" {
                state.unclaimedRequests.append(id.key)
            }
        }
        connection.onNotification = { method, _ in
            if method == "fixture/unclaimed_notification" {
                state.unclaimedNotifications += 1
            } else if method == "fixture/marker" {
                state.sawMarker = true
            }
        }

        try connection.start()
        let triggerResult = try await connection.request("fixture/trigger")
        try require(
            triggerResult["pad"]?.string != nil,
            "request-and-unclaimed-frames: missing pad in matched response"
        )
        await enteredRequest.wait()
        let sawAll = await waitUntil(timeout: .seconds(5)) { state.sawMarker }
        try require(sawAll, "request-and-unclaimed-frames: did not receive trailing marker notification")
        try require(
            state.unclaimedRequests == ["srv-unclaimed"],
            "request-and-unclaimed-frames: expected unclaimed request [srv-unclaimed], got \(state.unclaimedRequests)"
        )
        try require(
            state.unclaimedNotifications == 1,
            "request-and-unclaimed-frames: expected 1 unclaimed notification, got \(state.unclaimedNotifications)"
        )
        try require(
            state.handledHeldRequests.isEmpty,
            "request-and-unclaimed-frames: held onRequest should still be blocked"
        )
        // Only the held onRequest frame may remain counted; unclaimed request, unclaimed notification,
        // matched response, unmatched response, and marker notification must all have released to 0.
        try require(
            process.outputBacklogBytes == frameSize,
            "request-and-unclaimed-frames: expected only held onRequest (\(frameSize) bytes) counted, got \(process.outputBacklogBytes)"
        )

        releaseRequest.open()
        await queue.drainCurrent()
        try require(
            state.handledHeldRequests == ["srv-held"],
            "request-and-unclaimed-frames: expected held request [srv-held] handled, got \(state.handledHeldRequests)"
        )
        try require(
            process.outputBacklogBytes == 0,
            "request-and-unclaimed-frames: expected 0 backlog bytes after held onRequest completed, got \(process.outputBacklogBytes)"
        )
        try require(queue.task == nil, "request-and-unclaimed-frames: expected queue.task == nil")
        await connection.closeAndWait(timeout: 5)
    }

    @MainActor
    static func runCancelThenEnqueueScenario(
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        // Part 1: permanent cancel prevents late enqueue from running or overlapping suspended op.
        do {
            let queue = SessionEventQueue()
            let state = OrderState()
            let enteredFirst = Gate()
            let releaseFirst = Gate()

            queue.enqueue {
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.events.append("start-1")
                enteredFirst.open()
                await releaseFirst.wait()
                state.events.append("end-1")
                state.active -= 1
            }
            queue.enqueue {
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.events.append("start-2")
                state.active -= 1
            }

            await enteredFirst.wait()
            queue.cancel()

            queue.enqueue {
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.events.append("late-during-suspend")
                state.active -= 1
            }
            try? await Task.sleep(for: .milliseconds(30))
            try require(
                state.events == ["start-1"],
                "cancel-then-enqueue: late op ran while suspended op was still active: \(state.events)"
            )
            try require(state.active == 1, "cancel-then-enqueue: expected active == 1, got \(state.active)")
            try require(state.maxActive == 1, "cancel-then-enqueue: operations overlapped (maxActive=\(state.maxActive))")

            releaseFirst.open()
            await queue.drainCurrent()
            try require(
                state.events == ["start-1", "end-1"],
                "cancel-then-enqueue: unexpected events after unwind: \(state.events)"
            )
            try require(state.active == 0, "cancel-then-enqueue: expected active == 0, got \(state.active)")
            try require(state.maxActive == 1, "cancel-then-enqueue: expected maxActive == 1, got \(state.maxActive)")
            try require(queue.task == nil, "cancel-then-enqueue: expected queue.task == nil after unwind")

            queue.enqueue {
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.events.append("late-after-unwind")
                state.active -= 1
            }
            try? await Task.sleep(for: .milliseconds(30))
            await queue.drainCurrent()
            try require(
                state.events == ["start-1", "end-1"],
                "cancel-then-enqueue: cancel was not permanent; late op ran after unwind: \(state.events)"
            )
            try require(queue.task == nil, "cancel-then-enqueue: expected queue.task == nil after late enqueue")
        }

        // Part 2: late enqueue with a real StdioProcess.BacklogHold releases its hold immediately.
        do {
            let frameSize = 512
            let frameCount = 4
            let process = StdioProcess(
                executable: pythonURL,
                arguments: ["-B", fixturePath, "--mode", "flood", "--size", "\(frameSize)", "--count", "\(frameCount)", "--stay-open"],
                directory: workURL,
                environment: env,
                outputBacklogLimit: 64 * 1024
            )
            let connection = JSONRPCConnection(process: process, sendsVersion: true)
            let queue = SessionEventQueue()
            let state = LateHoldState()
            let enteredFirst = Gate()
            let releaseFirst = Gate()

            connection.onNotification = { [weak connection] method, params in
                guard method == "fixture/flood" else { return }
                let hold = connection?.holdCurrentFrame()
                state.received += 1
                let seq = params["seq"]?.int ?? -1
                if seq == frameCount - 1 {
                    state.stashedLateHold = hold
                    return
                }
                queue.enqueue(hold: hold) {
                    state.active += 1
                    state.maxActive = max(state.maxActive, state.active)
                    if seq == 0 {
                        enteredFirst.open()
                        await releaseFirst.wait()
                    }
                    state.handledSeqs.append(seq)
                    state.active -= 1
                }
            }

            try connection.start()
            await enteredFirst.wait()
            let arrived = await waitUntil(timeout: .seconds(5)) {
                state.received == frameCount && state.stashedLateHold != nil
            }
            try require(arrived, "cancel-then-enqueue(hold): expected \(frameCount) frames, got \(state.received)")
            try require(
                process.outputBacklogBytes == frameSize * frameCount,
                "cancel-then-enqueue(hold): expected \(frameSize * frameCount) bytes before cancel, got \(process.outputBacklogBytes)"
            )

            queue.cancel()
            try require(
                process.outputBacklogBytes == frameSize * 2,
                "cancel-then-enqueue(hold): expected \(frameSize * 2) bytes (in-flight + stashed hold) after cancel, got \(process.outputBacklogBytes)"
            )

            let lateHold = state.stashedLateHold
            state.stashedLateHold = nil
            queue.enqueue(hold: lateHold) {
                state.active += 1
                state.maxActive = max(state.maxActive, state.active)
                state.lateRan += 1
                state.active -= 1
            }
            try require(
                process.outputBacklogBytes == frameSize,
                "cancel-then-enqueue(hold): late enqueue on cancelled queue did not release hold immediately, got \(process.outputBacklogBytes)"
            )

            try? await Task.sleep(for: .milliseconds(30))
            try require(state.lateRan == 0, "cancel-then-enqueue(hold): late op ran while cancelled")
            try require(state.maxActive == 1, "cancel-then-enqueue(hold): operations overlapped (maxActive=\(state.maxActive))")

            releaseFirst.open()
            await queue.drainCurrent()
            try require(
                process.outputBacklogBytes == 0,
                "cancel-then-enqueue(hold): expected 0 bytes after unwind, got \(process.outputBacklogBytes)"
            )
            try require(
                state.handledSeqs == [0],
                "cancel-then-enqueue(hold): expected only [0] handled, got \(state.handledSeqs)"
            )
            try require(state.lateRan == 0, "cancel-then-enqueue(hold): late op ran after unwind")
            try require(state.maxActive == 1, "cancel-then-enqueue(hold): expected maxActive == 1, got \(state.maxActive)")
            try require(queue.task == nil, "cancel-then-enqueue(hold): expected queue.task == nil")
            await connection.closeAndWait(timeout: 5)
        }
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'missing required file: {path.relative_to(ROOT)}')
    return path.read_text(encoding='utf-8')


def strip_comments_and_strings(text: str, keep_strings: bool = False) -> str:
    out: list[str] = []
    index = 0
    length = len(text)
    in_line_comment = False
    block_comment_depth = 0
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
                out.append('\n')
            else:
                out.append(' ')
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                out.append('  ')
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                out.append('  ')
                index += 2
                continue
            out.append('\n' if ch == '\n' else ' ')
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            out.append('  ')
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            out.append('  ')
            index += 2
            continue
        # Handle raw and regular Swift string literals (#"..."#, #"""..."""#, """...""", "...").
        if ch == '#' or ch == '"':
            hashes = 0
            probe = index
            while probe < length and text[probe] == '#':
                hashes += 1
                probe += 1
            if probe < length and text[probe] == '"':
                is_multiline = text[probe:probe + 3] == '"""'
                delim = ('"""' if is_multiline else '"') + ('#' * hashes)
                open_len = hashes + (3 if is_multiline else 1)
                if keep_strings:
                    out.append(text[index:index + open_len])
                else:
                    out.append(' ' * open_len)
                index += open_len
                escape = '\\' + ('#' * hashes)
                while index < length:
                    if text.startswith(delim, index):
                        if keep_strings:
                            out.append(delim)
                        else:
                            out.append(' ' * len(delim))
                        index += len(delim)
                        break
                    if text.startswith(escape, index) and index + len(escape) < length:
                        step = len(escape) + 1
                        chunk = text[index:index + step]
                        out.append(chunk if keep_strings else ''.join('\n' if c == '\n' else ' ' for c in chunk))
                        index += step
                        continue
                    cur = text[index]
                    out.append(cur if keep_strings else ('\n' if cur == '\n' else ' '))
                    index += 1
                continue
        out.append(ch)
        index += 1
    return ''.join(out)


def extract_block_from(text: str, start: int, opening: int, marker: str, label: str) -> str:
    depth = 0
    in_string = False
    in_line_comment = False
    block_comment_depth = 0
    index = opening
    length = len(text)
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if ch == '\\':
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            index += 2
            continue
        if ch == '"':
            in_string = True
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    fail(f'{label}: no closing brace for {marker!r}')
    return ''


def extract_block(text: str, marker: str, label: str) -> str:
    count = text.count(marker)
    if count != 1:
        fail(f'{label}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{label}: no opening brace for {marker!r}')
    return extract_block_from(text, start, opening, marker, label)


def extract_assignment_closure(text: str, lhs: str, label: str) -> str:
    pattern = f'{lhs} {{'
    count = text.count(pattern)
    if count != 1:
        fail(f'{label}: marker {pattern!r} found {count} times, expected 1')
    start = text.index(pattern)
    opening = start + len(pattern) - 1
    return extract_block_from(text, start, opening, pattern, label)


def check_stdio_production_call_sites() -> None:
    pattern = re.compile(r'\bStdioProcess\s*\(')
    matched_files: set[str] = set()
    for swift_file in sorted(TIVANO_DIR.rglob('*.swift')):
        rel = str(swift_file.relative_to(ROOT))
        code = strip_comments_and_strings(read_source(swift_file), keep_strings=False)
        for match in pattern.finditer(code):
            matched_files.add(rel)
            open_idx = match.end() - 1
            depth = 0
            end_idx = -1
            for idx in range(open_idx, len(code)):
                ch = code[idx]
                if ch == '(':
                    depth += 1
                elif ch == ')':
                    depth -= 1
                    if depth == 0:
                        end_idx = idx
                        break
            if end_idx < 0:
                fail(f'{rel}: unterminated StdioProcess(...) call')
            args_text = code[open_idx:end_idx + 1]
            if 'outputBacklogLimit:' in args_text:
                fail(f'{rel}: production StdioProcess call must not pass outputBacklogLimit: {args_text.strip()}')

    for required in (
        'Tivano/Services/Providers/ACPSession.swift',
        'Tivano/Services/Providers/CodexSession.swift',
    ):
        if required not in matched_files:
            fail(f'expected StdioProcess(...) call site in {required}, matched={sorted(matched_files)}')


def check_session_wiring(path: Path, start_marker: str) -> None:
    label = path.name
    raw = read_source(path)
    code = strip_comments_and_strings(raw, keep_strings=True)

    if 'private let eventQueue = SessionEventQueue()' not in code:
        fail(f'{label}: must hold a SessionEventQueue instance')
    if 'func drainEvents' in code:
        fail(f'{label}: old drainEvents() copy must be removed')
    if 'eventQueueHead' in code:
        fail(f'{label}: old eventQueueHead state must be removed')

    deinit_block = extract_block(code, 'isolated deinit', label)
    if 'eventQueue.cancel()' not in deinit_block:
        fail(f'{label}: isolated deinit must call eventQueue.cancel()')

    start_block = extract_block(code, start_marker, label)
    notif_block = extract_assignment_closure(start_block, 'connection.onNotification =', f'{label} start')
    req_block = extract_assignment_closure(start_block, 'connection.onRequest =', f'{label} start')
    close_block = extract_assignment_closure(start_block, 'connection.onClose =', f'{label} start')

    for name, block in (('onNotification', notif_block), ('onRequest', req_block)):
        if '[weak self, weak connection]' not in block:
            fail(f'{label}: {name} must capture [weak self, weak connection] to avoid retain cycles')
        if 'connection?.holdCurrentFrame()' not in block:
            fail(f'{label}: {name} must take a hold via connection?.holdCurrentFrame()')
        if 'hold:' not in block:
            fail(f'{label}: {name} must pass the frame hold when enqueuing')

    if 'holdCurrentFrame' in close_block or 'hold:' in close_block:
        fail(f'{label}: onClose must not take a backlog hold')
    if 'handleClose(' not in close_block:
        fail(f'{label}: onClose must still enqueue handleClose')

    stop_block = extract_block(code, 'func stop()', label)
    if 'eventQueue.cancel()' not in stop_block:
        fail(f'{label}: stop() must call eventQueue.cancel()')
    if 'connection?.close()' not in stop_block:
        fail(f'{label}: stop() must close connection')
    if stop_block.index('connection?.close()') > stop_block.index('eventQueue.cancel()'):
        fail(f'{label}: stop() must call eventQueue.cancel() after connection?.close()')
    if 'if stopMiniMaxPermissionGuard() { return }' in stop_block:
        fail(f'{label}: stop() must not return early from stopMiniMaxPermissionGuard() before eventQueue.cancel()')

    failure_marker = 'if !isReady' if label == 'ACPSession.swift' else 'if !started'
    failure_block = extract_block(start_block, failure_marker, f'{label} start failure defer')
    if 'eventQueue.cancel()' not in failure_block:
        fail(f'{label}: start() failure defer ({failure_marker}) must call eventQueue.cancel()')

    send_block = extract_block(code, 'func send(_ input: TurnInput) async throws', label)
    close_fn = extract_block(code, 'private func handleClose(_ tail: String)', label)
    close_body = close_fn[close_fn.index('{') + 1:].lstrip()
    hold_match = re.match(r'if\s+holdsClose\s*\{\s*heldCloseTail\s*=\s*tail\s+return\s*\}', close_body)
    if not hold_match:
        fail(f'{label}: handleClose(_:) body must start with an `if holdsClose` hold setting heldCloseTail = tail and returning')

    if label == 'ACPSession.swift':
        agy_marker = 'handleAntigravityClose(tail)'
        if agy_marker not in close_body:
            fail(f'{label}: handleClose(_:) missing {agy_marker!r}')
        if hold_match.end() > close_body.index(agy_marker):
            fail(f'{label}: handleClose(_:) must hold close before {agy_marker!r}')

        if '"session/prompt"' not in send_block:
            fail(f'{label}: send(_:) missing "session/prompt"')
        prompt_tail = send_block[send_block.index('"session/prompt"'):]
        if '} catch {' not in prompt_tail:
            fail(f'{label}: send(_:) missing session/prompt catch branch')
        catch_block = extract_block(prompt_tail, '} catch', f'{label} send(_:) catch')
        ordered_markers = (
            'self.holdsClose = true',
            'await self.eventTask?.value',
            'self.holdsClose = false',
            'self.finishPrompt(nil, error: error, generation: generation)',
            'self.handleClose(tail)',
        )
        for marker in ordered_markers:
            if marker not in catch_block:
                fail(f'{label}: send(_:) catch branch missing {marker!r}')
        positions = [catch_block.index(marker) for marker in ordered_markers]
        for (first, first_pos), (second, second_pos) in zip(
            zip(ordered_markers, positions),
            zip(ordered_markers[1:], positions[1:]),
        ):
            if first_pos > second_pos:
                fail(f'{label}: send(_:) catch branch must place {first!r} before {second!r}')
    else:
        if '"turn/start"' not in send_block:
            fail(f'{label}: send(_:) missing "turn/start"')
        turn_tail = send_block[send_block.index('"turn/start"'):]
        if '} catch {' not in turn_tail:
            fail(f'{label}: send(_:) must wrap turn/start in do/catch to drain queued events on failure')
        catch_block = extract_block(turn_tail, '} catch', f'{label} send(_:) catch')
        ordered_markers = (
            'holdsClose = true',
            'await eventQueue.drainCurrent()',
            'holdsClose = false',
            'eventQueue.enqueue',
            'handleClose(tail)',
            'throw error',
        )
        for marker in ordered_markers:
            if marker not in catch_block:
                fail(f'{label}: send(_:) catch branch missing {marker!r}')
        positions = [catch_block.index(marker) for marker in ordered_markers]
        for (first, first_pos), (second, second_pos) in zip(
            zip(ordered_markers, positions),
            zip(ordered_markers[1:], positions[1:]),
        ):
            if first_pos > second_pos:
                fail(f'{label}: send(_:) catch branch must place {first!r} before {second!r}')


def check_sources() -> None:
    for path in (STDIO_PROCESS, STDIO_FRAMER, JSON_VALUE, JSON_RPC, ACP_SESSION, CODEX_SESSION, FIXTURE):
        if not path.is_file():
            fail(f'missing required file: {path.relative_to(ROOT)}')

    stdio_code = strip_comments_and_strings(read_source(STDIO_PROCESS), keep_strings=True)
    if 'outputBacklogLimit: Int = 256 * 1024 * 1024' not in stdio_code:
        fail('StdioProcess.swift: init must default outputBacklogLimit to 256 * 1024 * 1024')
    for marker in (
        'final class BacklogHold: Sendable',
        'typealias Element = JSONValue',
        'struct Frame: Sendable',
        'struct Frames: AsyncSequence, Sendable',
        'var frames: Frames',
        'var outputBacklogBytes: Int',
        '"The agent output backlog exceeded 256 MB."',
    ):
        if marker not in stdio_code:
            fail(f'StdioProcess.swift: missing expected marker {marker!r}')

    jsonrpc_code = strip_comments_and_strings(read_source(JSON_RPC), keep_strings=True)
    for marker in (
        '@MainActor\nfinal class SessionEventQueue',
        'process.messages.frames',
        'func holdCurrentFrame() -> StdioProcess.BacklogHold?',
        'localCloseKind = .outputBacklog',
    ):
        if marker not in jsonrpc_code:
            fail(f'JSONRPC.swift: missing expected marker {marker!r}')

    queue_block = extract_block(jsonrpc_code, 'final class SessionEventQueue', 'JSONRPC.swift')
    for marker in ('isolated deinit', 'func enqueue(', 'func cancel()', 'hold?.release()', 'isCancelled'):
        if marker not in queue_block:
            fail(f'JSONRPC.swift: SessionEventQueue missing {marker!r}')
    enqueue_block = extract_block(queue_block, 'func enqueue(', 'JSONRPC.swift SessionEventQueue')
    if 'guard !isCancelled else' not in enqueue_block or 'hold?.release()' not in enqueue_block:
        fail('JSONRPC.swift: SessionEventQueue.enqueue must check !isCancelled and release hold immediately when cancelled')
    cancel_block = extract_block(queue_block, 'func cancel()', 'JSONRPC.swift SessionEventQueue')
    if 'isCancelled = true' not in cancel_block:
        fail('JSONRPC.swift: SessionEventQueue.cancel() must mark isCancelled = true permanently')
    if 'task = nil' in cancel_block:
        fail('JSONRPC.swift: SessionEventQueue.cancel() must not nil task while a cancelled drain may still be suspended')

    check_session_wiring(ACP_SESSION, 'func start(applyingSelection: Bool) async throws -> String')
    check_session_wiring(CODEX_SESSION, 'func start() async throws -> String')
    check_stdio_production_call_sites()
    print('PASS source guards for SessionEventQueue, ACPSession, CodexSession, and StdioProcess call sites')


def run_swift_checks() -> None:
    if sys.platform != 'darwin':
        fail('this check requires macOS and xcrun swiftc')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-session-event-queue-') as temp:
        directory = Path(temp).resolve()
        module_cache = directory / 'ModuleCache'
        module_cache.mkdir()
        shims_swift = directory / 'Shims.swift'
        driver_swift = directory / 'Main.swift'
        binary = directory / 'session-event-queue-checks'

        shims_swift.write_text(SHIMS_SWIFT, encoding='utf-8')
        driver_swift.write_text(DRIVER_SWIFT, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(module_cache),
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']

        compile_cmd = [
            compiler,
            '-swift-version', '6',
            '-enable-upcoming-feature', 'InferIsolatedConformances',
            '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
            '-parse-as-library',
            '-sdk', sdk,
            '-target', f'{platform.machine().strip()}-apple-macosx15.0',
            '-module-cache-path', str(module_cache),
            str(STDIO_PROCESS),
            str(STREAM_COALESCING),
            str(STDIO_FRAMER),
            str(JSON_VALUE),
            str(JSON_RPC),
            str(shims_swift),
            str(driver_swift),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        python_exe = str(Path(sys.executable).resolve())
        for scenario in (
            'queue-order',
            'held-bytes-accounting',
            'backlog-overflow-closes',
            'stop-drops-queued',
            'fatal-close-drains-turn',
            'request-and-unclaimed-frames',
            'cancel-then-enqueue',
        ):
            work_dir = directory / scenario
            work_dir.mkdir(parents=True, mode=0o700)
            proc = subprocess.Popen(
                [str(binary), scenario, str(work_dir), python_exe, str(FIXTURE)],
                cwd=work_dir,
                env={
                    'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                    'HOME': str(work_dir),
                    'TMPDIR': str(work_dir) + '/',
                },
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                try:
                    stdout, stderr = proc.communicate(timeout=45)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                    fail(f'{scenario}: harness timed out')
                if stdout:
                    print(stdout, end='')
                if proc.returncode != 0:
                    detail = (stderr or stdout).strip()
                    fail(f'{scenario}: harness exited with status {proc.returncode}:\n{detail[-4000:]}')
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()


def main() -> int:
    check_sources()
    run_swift_checks()
    print('PASS all session event queue checks')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
