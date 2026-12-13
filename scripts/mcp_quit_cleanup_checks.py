#!/usr/bin/env python3
"""Offline checks for MCP server descendant cleanup on quit.

1. Static source guards verify:
   - `StdioProcess` and `DescendantTracker` in `Tivano/Core/Support/StdioProcess.swift`
     expose `killNow()` running synchronously on `Self.queue.sync` with postorder
     identity-checked `SIGKILL`, and unused `closeInput()` has been removed.
   - `MCPLiveProcesses` in `Tivano/Services/MCP/MCPHub.swift` selects `!$0.isFinished`
     in `hasLiveProcesses`, `terminateAndWait()`, and `terminateAll()`, does not sleep
     blindly for 3 seconds, and calls `killNow()` for synchronous quit and leftovers.
2. Compiles real `StdioProcess.swift`, `StdioFramer.swift`, `JSONValue.swift`, and
   the extracted `MCPLiveProcesses` class from `MCPHub.swift` with a small driver and
   runs `scripts/fixtures/mcp_descendant_peer.py`:
   - `sync-kill`: root spawns a `setsid()` child ignoring `SIGTERM`, waits >= 2s for
     the 1 Hz tracker to observe it, then exits. Asserts `isFinished` stays `false`
     and `hasLiveProcesses` stays `true` while the child lives, and `terminateAll()`
     synchronously kills the child and leaves no survivor.
   - `async-terminate-and-wait`: same exited-root detached child; asserts `isFinished`
     stays `false` and `hasLiveProcesses` stays `true`, and `terminateAndWait()`
     kills the child and leaves no survivor.
   - `async-early-finish`: root with no lingering children that obeys `SIGTERM`;
     asserts `terminateAndWait()` completes once `isFinished` is true well before the
     3-second cap instead of sleeping blindly for 3 seconds.

Offline only; cleans up every spawned process in a `finally` block.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]
STDIO_PROCESS = ROOT / 'Tivano/Core/Support/StdioProcess.swift'
STREAM_COALESCING = ROOT / 'Tivano/Core/Support/StreamCoalescing.swift'
STDIO_FRAMER = ROOT / 'Tivano/Core/Support/StdioFramer.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
MCP_HUB = ROOT / 'Tivano/Services/MCP/MCPHub.swift'
FIXTURE = ROOT / 'scripts/fixtures/mcp_descendant_peer.py'

SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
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

func readPID(_ url: URL) -> pid_t? {
    guard let text = try? String(contentsOf: url, encoding: .utf8),
          let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
          value > 1 else {
        return nil
    }
    return pid_t(value)
}

func isAlive(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

func waitForPID(_ url: URL, timeout: Duration) async -> pid_t? {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if let pid = readPID(url) { return pid }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return readPID(url)
}

func waitUntilDead(_ pid: pid_t, timeout: Duration) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if !isAlive(pid) { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return !isAlive(pid)
}

@main
struct MCPQuitCleanupDriver {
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

        var env = ProcessInfo.processInfo.environment
        env["MCP_QUIT_CHECK_ROOT"] = workDir

        do {
            switch scenario {
            case "sync-kill":
                try await runDetachedScenario(
                    mode: "sync-kill",
                    workDir: workDir,
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env,
                    cleanup: { live in
                        live.terminateAll()
                    }
                )
            case "async-terminate-and-wait":
                try await runDetachedScenario(
                    mode: "async-terminate-and-wait",
                    workDir: workDir,
                    workURL: workURL,
                    pythonURL: pythonURL,
                    fixturePath: fixturePath,
                    env: env,
                    cleanup: { live in
                        await live.terminateAndWait()
                    }
                )
            case "async-early-finish":
                try await runEarlyFinishScenario(
                    workDir: workDir,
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

    static func runDetachedScenario(
        mode: String,
        workDir: String,
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String],
        cleanup: (MCPLiveProcesses) async -> Void
    ) async throws {
        let live = MCPLiveProcesses()
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--mode", "detached-exit", "--root", workDir],
            directory: workURL,
            environment: env
        )
        try process.start()
        live.add(process)
        let rootPID = process.processIdentifier

        guard let childPID = await waitForPID(workURL.appendingPathComponent("child.pid"), timeout: .seconds(10)) else {
            throw CheckFailure(message: "\(mode): fake peer never wrote child.pid")
        }
        try require(isAlive(childPID), "\(mode): detached child \(childPID) died before root exited")
        let childPGID = getpgid(childPID)
        try require(
            childPGID == childPID && childPID != rootPID,
            "\(mode): child \(childPID) must be in its own setsid process group (pgid=\(childPGID), root=\(rootPID))"
        )

        let exitStatus = await process.waitForExit()
        try require(exitStatus == 0, "\(mode): fake root exited with unexpected status \(exitStatus)")

        // Allow terminationHandler -> descendants.terminate() and poll ticks to run.
        try? await Task.sleep(for: .milliseconds(250))

        try require(!process.isRunning, "\(mode): root process should no longer be running")
        try require(!process.isFinished, "\(mode): isFinished must stay false while tracked child \(childPID) lives")
        try require(live.hasLiveProcesses, "\(mode): hasLiveProcesses must stay true while tracked child \(childPID) lives")
        try require(isAlive(childPID), "\(mode): SIGTERM-ignoring child \(childPID) should still be alive before cleanup")

        await cleanup(live)

        try require(process.isFinished, "\(mode): isFinished must become true after cleanup")
        try require(!live.hasLiveProcesses, "\(mode): hasLiveProcesses must become false after cleanup")
        try require(
            await waitUntilDead(childPID, timeout: .seconds(3)),
            "\(mode): detached child \(childPID) survived cleanup"
        )
    }

    static func runEarlyFinishScenario(
        workDir: String,
        workURL: URL,
        pythonURL: URL,
        fixturePath: String,
        env: [String: String]
    ) async throws {
        let live = MCPLiveProcesses()
        let process = StdioProcess(
            executable: pythonURL,
            arguments: ["-B", fixturePath, "--mode", "clean-term", "--root", workDir],
            directory: workURL,
            environment: env
        )
        try process.start()
        live.add(process)

        guard let rootPID = await waitForPID(workURL.appendingPathComponent("root.pid"), timeout: .seconds(10)) else {
            throw CheckFailure(message: "async-early-finish: clean-term peer never wrote root.pid")
        }
        try require(process.isRunning, "async-early-finish: peer should be running")
        try require(!process.isFinished, "async-early-finish: isFinished must be false while running")
        try require(live.hasLiveProcesses, "async-early-finish: hasLiveProcesses must be true while running")

        let started = ContinuousClock.now
        await live.terminateAndWait()
        let elapsed = ContinuousClock.now - started

        try require(process.isFinished, "async-early-finish: isFinished must be true after terminateAndWait")
        try require(!live.hasLiveProcesses, "async-early-finish: hasLiveProcesses must be false after terminateAndWait")
        try require(
            await waitUntilDead(rootPID, timeout: .seconds(2)),
            "async-early-finish: root \(rootPID) still alive after terminateAndWait"
        )
        try require(
            elapsed < .milliseconds(2500),
            "async-early-finish: terminateAndWait took \(elapsed); expected prompt completion instead of blind 3s sleep"
        )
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


def check_sources() -> str:
    stdio_text = read_source(STDIO_PROCESS)
    hub_text = read_source(MCP_HUB)

    if 'func closeInput(' in stdio_text:
        fail(f'{STDIO_PROCESS.name}: unused closeInput() should be removed')

    tracker = extract_block(stdio_text, 'final class DescendantTracker: @unchecked Sendable', STDIO_PROCESS.name)
    tracker_kill = extract_block(tracker, 'func killNow()', f'{STDIO_PROCESS.name} DescendantTracker')
    for marker in ('Self.queue.sync', 'StdioProcess.signal(postorder(), SIGKILL)'):
        if marker not in tracker_kill:
            fail(f'{STDIO_PROCESS.name}: DescendantTracker.killNow() missing {marker!r}')

    stdio_kill = extract_block(stdio_text, '\n    func killNow()', STDIO_PROCESS.name)
    if 'descendants.killNow()' not in stdio_kill:
        fail(f'{STDIO_PROCESS.name}: StdioProcess.killNow() must call descendants.killNow()')

    live_class = extract_block(hub_text, 'private final class MCPLiveProcesses: Sendable', MCP_HUB.name)

    has_live = extract_block(live_class, 'var hasLiveProcesses: Bool', f'{MCP_HUB.name} MCPLiveProcesses')
    if '!$0.isFinished' not in has_live:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.hasLiveProcesses must select !$0.isFinished')
    if 'isRunning' in has_live:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.hasLiveProcesses must not use isRunning')

    term_wait = extract_block(live_class, 'func terminateAndWait() async', f'{MCP_HUB.name} MCPLiveProcesses')
    if '!$0.isFinished' not in term_wait:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAndWait() must select !$0.isFinished')
    if 'asyncAfter(deadline: .now() + 3)' in term_wait:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAndWait() must not sleep blindly for 3 seconds')
    if 'killNow()' not in term_wait:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAndWait() must killNow() leftovers')

    term_all = extract_block(live_class, 'func terminateAll()', f'{MCP_HUB.name} MCPLiveProcesses')
    if '!$0.isFinished' not in term_all:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAll() must select !$0.isFinished')
    if 'isRunning' in term_all:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAll() must not filter by isRunning')
    if 'killNow()' not in term_all:
        fail(f'{MCP_HUB.name}: MCPLiveProcesses.terminateAll() must call killNow()')

    print('PASS source guards for StdioProcess.killNow and MCPLiveProcesses !isFinished selection')
    return live_class


def read_pid_file(path: Path) -> int | None:
    if not path.is_file():
        return None
    try:
        pid = int(path.read_text(encoding='utf-8').strip())
    except (OSError, ValueError):
        return None
    return pid if pid > 1 and pid != os.getpid() else None


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def kill_recorded_pids(work_dir: Path) -> None:
    for name in ('child.pid', 'root.pid'):
        pid = read_pid_file(work_dir / name)
        if pid is None:
            continue
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def verify_no_survivors(work_dir: Path, scenario: str) -> None:
    for name in ('root.pid', 'child.pid'):
        pid = read_pid_file(work_dir / name)
        if pid is None:
            continue
        deadline = time.monotonic() + 2.0
        while pid_alive(pid) and time.monotonic() < deadline:
            time.sleep(0.05)
        if pid_alive(pid):
            fail(f'{scenario}: {name} (pid {pid}) is still alive after harness finished')


def run_swift_checks(live_class_source: str) -> None:
    if sys.platform != 'darwin':
        fail('this check requires macOS and xcrun swiftc')
    for path in (STDIO_PROCESS, STDIO_FRAMER, JSON_VALUE, FIXTURE):
        if not path.is_file():
            fail(f'missing required file: {path.relative_to(ROOT)}')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-mcp-quit-cleanup-') as temp:
        directory = Path(temp).resolve()
        module_cache = directory / 'ModuleCache'
        module_cache.mkdir()
        live_swift = directory / 'MCPLiveProcesses.swift'
        shims_swift = directory / 'Shims.swift'
        driver_swift = directory / 'Main.swift'
        binary = directory / 'mcp-quit-cleanup-checks'

        exposed_live = live_class_source.replace(
            'private final class MCPLiveProcesses: Sendable',
            'final class MCPLiveProcesses: Sendable',
            1,
        )
        live_swift.write_text(
            'import Darwin\nimport Foundation\nimport Synchronization\n\n' + exposed_live + '\n',
            encoding='utf-8',
        )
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
            str(live_swift),
            str(shims_swift),
            str(driver_swift),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        python_exe = str(Path(sys.executable).resolve())
        for scenario in ('sync-kill', 'async-terminate-and-wait', 'async-early-finish'):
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
                verify_no_survivors(work_dir, scenario)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                kill_recorded_pids(work_dir)


def main() -> int:
    live_class_source = check_sources()
    run_swift_checks(live_class_source)
    print('PASS all MCP quit cleanup checks')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
