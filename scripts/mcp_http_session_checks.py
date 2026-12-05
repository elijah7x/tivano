#!/usr/bin/env python3
"""Offline checks for MCP Streamable HTTP stale-session recovery.

1. Static source guards verify that `MCPClient` in `Tivano/Services/MCP/MCPHub.swift`
   wires `MCPHTTPSessionRecovery` into `httpRPC`, `stop`, `initializeHTTP`, and `post`,
   classifies HTTP 404 with a session via `MCPHTTPSessionRecovery.isSessionExpired`,
   maps non-recovery statuses via `"The server answered %lld."`, and never bumps
   `generation` during HTTP session initialization or recovery.
2. Compiles `Tivano/Services/MCP/MCPHTTPSessionRecovery.swift` standalone with an
   injectable in-process transport and verifies:
   - Two concurrent requests hitting a stale session trigger exactly one `initialize`,
     do not bump `generation` or cancel each other, and both succeed.
   - A late-arriving 404 for an older session does not invalidate a newer session or
     trigger an extra `initialize`.
   - Both `tools/list` and `tools/call` are retried once after a stale 404.
   - A second 404 after re-initializing surfaces the HTTP 404 error without retrying again.
   - Non-404 statuses (400, 401, 403, 500, 502, 503) and a 404 without a session ID
     are surfaced unchanged with no retry and no re-initialization.

Offline only; touches no network, Keychain, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
RECOVERY = ROOT / 'Tivano/Services/MCP/MCPHTTPSessionRecovery.swift'
MCP_HUB = ROOT / 'Tivano/Services/MCP/MCPHub.swift'

RECOVERY_MARKERS = (
    'enum MCPHTTPSessionError: Error, Sendable, Equatable',
    'actor MCPHTTPSessionRecovery',
    'nonisolated static func isSessionExpired(status: Int, sessionID: String?) -> Bool',
    'func invalidateIfCurrent(_ failedSession: String)',
    'func perform<Reply: Sendable>(',
)

MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct MappedHTTPStatusError: Error, Equatable, CustomStringConvertible {
    let status: Int
    var description: String { "The server answered \(status)." }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure(message: message) }
}

/// Deterministic in-process HTTP transport for driving `MCPHTTPSessionRecovery`.
actor MockTransport {
    private var activeSession: String?
    private var nextSessionNumber = 1
    private var issueSessions = true
    private(set) var initializeCount = 0
    private var initializeDelay: Duration = .zero
    private var sentSessionsByMethod: [String: [String?]] = [:]
    private var forcedStatus: Int?
    private var alwaysRejectAfterInit = false

    private var barrierTarget = 0
    private var barrierWaiters: [CheckedContinuation<Void, Never>] = []

    private var lateHoldActive = false
    private var lateHoldWaiters: [CheckedContinuation<Void, Never>] = []

    func armBarrier(count: Int) {
        barrierTarget = count
        barrierWaiters.removeAll()
    }

    func armLateHold() {
        lateHoldActive = true
        lateHoldWaiters.removeAll()
    }

    func releaseLateHold() {
        lateHoldActive = false
        let waiters = lateHoldWaiters
        lateHoldWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func dropSession() {
        activeSession = nil
    }

    func setInitializeDelay(_ delay: Duration) {
        initializeDelay = delay
    }

    func setIssueSessions(_ flag: Bool) {
        issueSessions = flag
    }

    func setForcedStatus(_ status: Int?) {
        forcedStatus = status
    }

    func setAlwaysRejectAfterInit(_ flag: Bool) {
        alwaysRejectAfterInit = flag
    }

    func attempts(for method: String) -> [String?] {
        sentSessionsByMethod[method] ?? []
    }

    func clearAttempts(for method: String) {
        sentSessionsByMethod[method] = []
    }

    func initialize() async throws -> String? {
        initializeCount += 1
        if initializeDelay > .zero {
            try await Task.sleep(for: initializeDelay)
        }
        if !issueSessions {
            activeSession = nil
            return nil
        }
        let session = "s\(nextSessionNumber)"
        nextSessionNumber += 1
        activeSession = alwaysRejectAfterInit ? nil : session
        return session
    }

    func send(method: String, sessionID: String?, holdLate: Bool = false) async throws -> String {
        sentSessionsByMethod[method, default: []].append(sessionID)

        if barrierTarget > 0 {
            if barrierWaiters.count + 1 >= barrierTarget {
                barrierTarget = 0
                let waiters = barrierWaiters
                barrierWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            } else {
                await withCheckedContinuation { continuation in
                    barrierWaiters.append(continuation)
                }
            }
        }

        if holdLate && lateHoldActive {
            await withCheckedContinuation { continuation in
                lateHoldWaiters.append(continuation)
            }
        }

        if let forcedStatus {
            if MCPHTTPSessionRecovery.isSessionExpired(status: forcedStatus, sessionID: sessionID) {
                throw MCPHTTPSessionError.expired(status: forcedStatus)
            }
            throw MappedHTTPStatusError(status: forcedStatus)
        }

        if let sessionID {
            if activeSession != sessionID {
                if MCPHTTPSessionRecovery.isSessionExpired(status: 404, sessionID: sessionID) {
                    throw MCPHTTPSessionError.expired(status: 404)
                }
                throw MappedHTTPStatusError(status: 404)
            }
            return "\(method)@\(sessionID)"
        }

        return "\(method)@none"
    }
}

@main
struct MCPHTTPSessionChecks {
    static func main() async {
        do {
            try await testConcurrentStaleRecoveryAndLateStale404()
            try await testToolsListAndToolsCallRetriedOnce()
            try await testSecond404SurfacesError()
            try await testNon404StatusesUnchanged()
            try await test404WithoutSessionUnchanged()
            print("PASS all MCP HTTP session recovery checks")
            exit(0)
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    static func testConcurrentStaleRecoveryAndLateStale404() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        let initial = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(initial == "warmup@s1", "expected initial warmup@s1, got \(initial)")
        try require(await transport.initializeCount == 1, "expected 1 initial initialize")
        let generationBefore = await recovery.currentGeneration

        // Drop s1 and synchronize two concurrent requests so both hit 404 with s1.
        await transport.dropSession()
        await transport.setInitializeDelay(.milliseconds(150))
        await transport.armBarrier(count: 2)

        async let listReply = recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/list", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        async let callReply = recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/call", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        let (listed, called) = try await (listReply, callReply)

        try require(listed == "tools/list@s2", "concurrent tools/list expected s2, got \(listed)")
        try require(called == "tools/call@s2", "concurrent tools/call expected s2, got \(called)")
        let initCountAfterConcurrent = await transport.initializeCount
        let generationAfterConcurrent = await recovery.currentGeneration
        let listAttempts = await transport.attempts(for: "tools/list")
        let callAttempts = await transport.attempts(for: "tools/call")
        try require(
            initCountAfterConcurrent == 2,
            "two concurrent stale requests must share one re-initialize; got \(initCountAfterConcurrent)"
        )
        try require(
            generationAfterConcurrent == generationBefore,
            "session recovery must not bump generation"
        )
        try require(
            listAttempts == ["s1", "s2"],
            "tools/list attempts mismatch: \(listAttempts)"
        )
        try require(
            callAttempts == ["s1", "s2"],
            "tools/call attempts mismatch: \(callAttempts)"
        )

        // Late-arriving 404 for s2 after another request has already recovered to s3
        // must not drop s3 or trigger another initialize.
        await transport.dropSession()
        await transport.setInitializeDelay(.zero)
        await transport.armLateHold()

        let lateTask = Task<String, Error> {
            try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "late/call", sessionID: session, holdLate: true) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
        }

        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await transport.attempts(for: "late/call").isEmpty, ContinuousClock.now < waitDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try require(
            await transport.attempts(for: "late/call") == ["s2"],
            "late request did not enter transport with stale s2"
        )

        let fastReply = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "fast/list", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(fastReply == "fast/list@s3", "fast request expected s3, got \(fastReply)")
        try require(await transport.initializeCount == 3, "expected 3 initializes after fast recovery")

        await transport.releaseLateHold()
        let lateReply = try await lateTask.value
        let initCountAfterLate = await transport.initializeCount
        let generationAfterLate = await recovery.currentGeneration
        try require(lateReply == "late/call@s3", "late request expected s3, got \(lateReply)")
        try require(
            initCountAfterLate == 3,
            "late stale 404 must not invalidate newer session s3; got \(initCountAfterLate) initializes"
        )
        try require(
            generationAfterLate == generationBefore,
            "late stale 404 recovery must not bump generation"
        )
        print("PASS concurrent stale recovery + late 404")
    }

    static func testToolsListAndToolsCallRetriedOnce() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        _ = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )

        await transport.dropSession()
        let listed = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/list", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(listed == "tools/list@s2", "tools/list expected s2, got \(listed)")
        try require(await transport.attempts(for: "tools/list") == ["s1", "s2"], "tools/list must retry once")
        try require(await transport.initializeCount == 2, "tools/list recovery must initialize once")

        await transport.dropSession()
        let called = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/call", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(called == "tools/call@s3", "tools/call expected s3, got \(called)")
        try require(await transport.attempts(for: "tools/call") == ["s2", "s3"], "tools/call must retry once")
        try require(await transport.initializeCount == 3, "tools/call recovery must initialize once")
        print("PASS tools/list and tools/call single retry")
    }

    static func testSecond404SurfacesError() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        _ = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )

        await transport.dropSession()
        await transport.setAlwaysRejectAfterInit(true)

        var caught: Error?
        do {
            _ = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
            throw CheckFailure(message: "second 404 unexpectedly succeeded")
        } catch let failure as CheckFailure {
            throw failure
        } catch {
            caught = error
        }

        let secondAttempts = await transport.attempts(for: "tools/call")
        let secondInitCount = await transport.initializeCount
        try require(
            (caught as? MappedHTTPStatusError) == MappedHTTPStatusError(status: 404),
            "second 404 must surface MappedHTTPStatusError(404), got \(String(describing: caught))"
        )
        try require(
            secondAttempts == ["s1", "s2"],
            "second 404 must stop after one retry; got \(secondAttempts)"
        )
        try require(
            secondInitCount == 2,
            "second 404 must not initialize more than once; got \(secondInitCount)"
        )
        print("PASS second 404 surfaces error")
    }

    static func testNon404StatusesUnchanged() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        _ = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )

        for status in [400, 401, 403, 500, 502, 503] {
            try require(
                !MCPHTTPSessionRecovery.isSessionExpired(status: status, sessionID: "s1"),
                "status \(status) must not be treated as session expiry"
            )
            await transport.clearAttempts(for: "tools/call")
            await transport.setForcedStatus(status)
            var caught: Error?
            do {
                _ = try await recovery.perform(
                    initialize: { try await transport.initialize() },
                    send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                    mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
                )
                throw CheckFailure(message: "status \(status) unexpectedly succeeded")
            } catch let failure as CheckFailure {
                throw failure
            } catch {
                caught = error
            }
            let non404Attempts = await transport.attempts(for: "tools/call")
            let non404InitCount = await transport.initializeCount
            try require(
                (caught as? MappedHTTPStatusError) == MappedHTTPStatusError(status: status),
                "status \(status) must surface unchanged, got \(String(describing: caught))"
            )
            try require(
                non404Attempts == ["s1"],
                "status \(status) must not retry; got \(non404Attempts)"
            )
            try require(
                non404InitCount == 1,
                "status \(status) must not re-initialize; got \(non404InitCount)"
            )
        }

        // Session s1 must still be intact after non-404 errors.
        await transport.setForcedStatus(nil)
        let afterReply = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/list", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(afterReply == "tools/list@s1", "non-404 errors must keep s1 cached, got \(afterReply)")
        try require(await transport.initializeCount == 1, "s1 reuse must not re-initialize")
        print("PASS non-404 statuses unchanged")
    }

    static func test404WithoutSessionUnchanged() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()
        await transport.setIssueSessions(false)

        let warmup = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        try require(warmup == "warmup@none", "expected stateless warmup@none, got \(warmup)")
        try require(
            !MCPHTTPSessionRecovery.isSessionExpired(status: 404, sessionID: nil),
            "404 without a session must not classify as expired"
        )

        await transport.setForcedStatus(404)
        var caught: Error?
        do {
            _ = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
            throw CheckFailure(message: "404 without session unexpectedly succeeded")
        } catch let failure as CheckFailure {
            throw failure
        } catch {
            caught = error
        }
        let noSessionAttempts = await transport.attempts(for: "tools/call")
        let noSessionInitCount = await transport.initializeCount
        try require(
            (caught as? MappedHTTPStatusError) == MappedHTTPStatusError(status: 404),
            "404 without session must surface unchanged, got \(String(describing: caught))"
        )
        try require(
            noSessionAttempts == [nil],
            "404 without session must not retry; got \(noSessionAttempts)"
        )
        try require(
            noSessionInitCount == 1,
            "404 without session must not re-initialize; got \(noSessionInitCount)"
        )

        // Defense-in-depth: even if `.expired` were thrown with a nil session, perform refuses to retry.
        var defensiveCaught: Error?
        do {
            let _: String = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { _ in throw MCPHTTPSessionError.expired(status: 404) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
            throw CheckFailure(message: "defensive nil-session expired unexpectedly succeeded")
        } catch let failure as CheckFailure {
            throw failure
        } catch {
            defensiveCaught = error
        }
        try require(
            (defensiveCaught as? MappedHTTPStatusError) == MappedHTTPStatusError(status: 404),
            "defensive nil-session expired must map to 404, got \(String(describing: defensiveCaught))"
        )
        try require(await transport.initializeCount == 1, "defensive nil-session must not re-initialize")
        print("PASS 404 without session unchanged")
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'missing required source file: {path.relative_to(ROOT)}')
    return path.read_text(encoding='utf-8')


def extract_block(text: str, marker: str, label: str) -> str:
    count = text.count(marker)
    if count != 1:
        fail(f'{label}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{label}: no opening brace for {marker!r}')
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


def check_sources() -> None:
    recovery_text = read_source(RECOVERY)
    hub_text = read_source(MCP_HUB)

    for marker in RECOVERY_MARKERS:
        if marker not in recovery_text:
            fail(f'{RECOVERY.name}: missing marker {marker!r}')

    recovery_actor = extract_block(recovery_text, 'actor MCPHTTPSessionRecovery', RECOVERY.name)
    for method_marker in (
        'func ensureSession(',
        'private func runInitialize(',
        'func perform<Reply: Sendable>(',
    ):
        block = extract_block(recovery_actor, method_marker, f'{RECOVERY.name} ({method_marker})')
        if 'generation = UUID()' in block:
            fail(f'{RECOVERY.name}: {method_marker} must not bump generation')

    client = extract_block(hub_text, 'private actor MCPClient', MCP_HUB.name)
    if 'private let httpSession = MCPHTTPSessionRecovery()' not in client:
        fail(f'{MCP_HUB.name}: MCPClient must hold private let httpSession = MCPHTTPSessionRecovery()')
    if 'private func ensureHTTP(' in client:
        fail(f'{MCP_HUB.name}: legacy ensureHTTP should be delegated to MCPHTTPSessionRecovery')

    stop_block = extract_block(client, 'func stop() async', f'{MCP_HUB.name} MCPClient')
    if 'await httpSession.stop()' not in stop_block:
        fail(f'{MCP_HUB.name}: MCPClient.stop() must call await httpSession.stop()')

    http_rpc = extract_block(client, 'private func httpRPC(', f'{MCP_HUB.name} MCPClient')
    if 'httpSession.perform(' not in http_rpc:
        fail(f'{MCP_HUB.name}: MCPClient.httpRPC must delegate to httpSession.perform(')
    if 'generation = UUID()' in http_rpc:
        fail(f'{MCP_HUB.name}: MCPClient.httpRPC must not bump generation')

    init_http = extract_block(client, 'private func initializeHTTP(', f'{MCP_HUB.name} MCPClient')
    if 'catch MCPHTTPSessionError.expired' not in init_http:
        fail(f'{MCP_HUB.name}: MCPClient.initializeHTTP must translate MCPHTTPSessionError.expired on notifications/initialized')
    if 'generation = UUID()' in init_http:
        fail(f'{MCP_HUB.name}: MCPClient.initializeHTTP must not bump generation')

    post_block = extract_block(client, 'private func post(', f'{MCP_HUB.name} MCPClient')
    for required in (
        'MCPHTTPSessionRecovery.isSessionExpired(status: status, sessionID: sessionID)',
        'throw MCPHTTPSessionError.expired(status: status)',
        'throw Self.httpStatusError(status)',
    ):
        if required not in post_block:
            fail(f'{MCP_HUB.name}: MCPClient.post missing {required!r}')
    if 'generation = UUID()' in post_block:
        fail(f'{MCP_HUB.name}: MCPClient.post must not bump generation')

    status_error = extract_block(client, 'private nonisolated static func httpStatusError(', f'{MCP_HUB.name} MCPClient')
    if '"The server answered %lld."' not in status_error:
        fail(f'{MCP_HUB.name}: httpStatusError must preserve "The server answered %lld."')

    print('PASS source guards for MCPHTTPSessionRecovery and MCPClient wiring')


def run_swift_checks() -> None:
    if sys.platform != 'darwin':
        fail('this check requires macOS and xcrun swiftc')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-mcp-http-session-') as temp:
        directory = Path(temp)
        module_cache = directory / 'ModuleCache'
        module_cache.mkdir()
        main_swift = directory / 'Main.swift'
        binary = directory / 'mcp-http-session-checks'
        main_swift.write_text(MAIN_SWIFT, encoding='utf-8')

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
            str(RECOVERY),
            str(main_swift),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        proc = subprocess.Popen(
            [str(binary)],
            cwd=directory,
            env={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(directory), 'TMPDIR': str(directory) + '/'},
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            stdout, stderr = proc.communicate(timeout=60)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            fail('compiled MCP HTTP session harness timed out')
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()

        if stdout:
            print(stdout, end='')
        if proc.returncode != 0:
            detail = (stderr or stdout).strip()
            fail(f'MCP HTTP session harness exited with status {proc.returncode}:\n{detail[-4000:]}')


def main() -> int:
    check_sources()
    run_swift_checks()
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
