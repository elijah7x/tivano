#!/usr/bin/env python3
"""Offline checks for StdioProcess queue coalescing and JSONRPCConnection batch delivery.

1. Static source guards verify:
   - `Tivano/Core/Support/StreamCoalescing.swift` imports Foundation only and exposes
     `.acpSessionUpdate`, `.codexAppServer`, and `.claudeStreamJSON` plus the 1 MB cap.
   - `Tivano/Core/Support/StdioProcess.swift` replaces `AsyncStream` with a lock-protected
     FIFO (`coalescing: StreamCoalescing? = nil`, `nextBatch`, `BacklogHold.absorb`, and
     default 256 MB `outputBacklogLimit`).
   - `Tivano/Core/Support/JSONRPC.swift` drains batches via `nextBatch(maxCount:` with
     a 256-frame / 4 ms cap and `Task.yield()`.
   - `ClaudeSession.swift`, `CodexSession.swift`, and `ACPSession.swift` pass their
     respective `StreamCoalescing` rules at process construction.
2. Compiles production `StdioProcess.swift`, `StdioFramer.swift`, `JSONValue.swift`, and
   `StreamCoalescing.swift` with minimal stubs and `CoalescingHarness.swift`, driving a
   real child process across:
   - `rule-keys`: positive and negative key/merge cases for all three rules.
   - `no-merge-while-draining`: zero merges while consumer keeps up.
   - `merges-while-blocked`: behavioral negative control (`coalescing: nil`) plus ACP,
     Codex, and Claude coalescing while blocked, verifying exact concatenation and
     exactly-once `BacklogHold` release with byte totals intact.
   - `barriers-order-taken`: barriers never merge, order preserved, taken entries untouched.
   - `one-mb-split`: merged text caps at 1 MB and starts a new entry.
   - `messages-and-batch`: `messages` releases holds on take; `nextBatch` caps at 256.
   - `backlog-limit-fails`: raw-byte `outputBacklogLimit` still fails with 256 MB message.
   - `eof-drains-then-finishes`: EOF drains queued entries in order before finishing.
   - `cancellation-releases-holds`: task cancellation and early iterator exit release holds.
   - `main-actor-isolation`: `next(isolation:)` / `nextBatch` stay on `@MainActor`.

Negative control: fails on `3ad69add4` both statically (missing `StreamCoalescing.swift`,
`coalescing:` parameter, FIFO replacement, and provider call sites) and at compilation;
within the harness, `merges-while-blocked` also runs an uncoalesced (`coalescing: nil`)
control proving the same burst delivers all 200 frames separately without coalescing.

Offline only; touches no network, Keychain, or user data; cleans up child processes.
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
STDIO_PROCESS = ROOT / 'Tivano/Core/Support/StdioProcess.swift'
STDIO_FRAMER = ROOT / 'Tivano/Core/Support/StdioFramer.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'
STREAM_COALESCING = ROOT / 'Tivano/Core/Support/StreamCoalescing.swift'
JSON_RPC = ROOT / 'Tivano/Core/Support/JSONRPC.swift'
ACP_SESSION = ROOT / 'Tivano/Services/Providers/ACPSession.swift'
CODEX_SESSION = ROOT / 'Tivano/Services/Providers/CodexSession.swift'
CLAUDE_SESSION = ROOT / 'Tivano/Services/Providers/ClaudeSession.swift'
HARNESS = ROOT / 'scripts/fixtures/stream_coalescing/CoalescingHarness.swift'

SHIMS_SWIFT = """import Foundation

enum AppText {
    static func localized(_ text: String) -> String { text }
}
"""

PEER_PY = r'''#!/usr/bin/env python3
"""Deterministic stdio child process for stream_coalescing_checks.py."""
from __future__ import annotations

import json
import signal
import sys


def _handle_term(signum: int, frame: object) -> None:
    raise SystemExit(0)


signal.signal(signal.SIGTERM, _handle_term)


def main() -> int:
    if len(sys.argv) < 2:
        return 2
    mode = sys.argv[1]
    if mode == "interactive-acp":
        count = int(sys.argv[2])
        for index in range(count):
            msg = {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"tok-{index}|"},
                    },
                },
            }
            sys.stdout.write(json.dumps(msg, separators=(",", ":")) + "\n")
            sys.stdout.flush()
            if not sys.stdin.readline():
                break
        return 0

    if mode == "burst-file":
        path = sys.argv[2]
        stay_open = "--stay-open" in sys.argv[3:]
        with open(path, "rb") as handle:
            data = handle.read()
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
        if stay_open:
            sys.stdin.readline()
        return 0

    if mode == "two-stage":
        first_path, second_path = sys.argv[2], sys.argv[3]
        with open(first_path, "rb") as handle:
            sys.stdout.buffer.write(handle.read())
        sys.stdout.buffer.flush()
        if not sys.stdin.readline():
            return 0
        with open(second_path, "rb") as handle:
            sys.stdout.buffer.write(handle.read())
        sys.stdout.buffer.flush()
        return 0

    if mode == "flood-acp":
        count = int(sys.argv[2])
        payload_bytes = int(sys.argv[3])
        stay_open = "--stay-open" in sys.argv[4:]
        body = "a" * payload_bytes
        for _ in range(count):
            msg = {
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": "sess-1",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": body},
                    },
                },
            }
            sys.stdout.write(json.dumps(msg, separators=(",", ":")) + "\n")
        sys.stdout.flush()
        if stay_open:
            sys.stdin.readline()
        return 0

    return 2


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except BrokenPipeError:
        raise SystemExit(0)
'''

SCENARIOS = (
    'rule-keys',
    'no-merge-while-draining',
    'merges-while-blocked',
    'barriers-order-taken',
    'one-mb-split',
    'messages-and-batch',
    'backlog-limit-fails',
    'eof-drains-then-finishes',
    'cancellation-releases-holds',
    'main-actor-isolation',
)


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_required(path: Path) -> str:
    if not path.is_file():
        fail(f'missing required file: {path.relative_to(ROOT)}')
    return path.read_text(encoding='utf-8')


def check_sources() -> None:
    coalescing_src = read_required(STREAM_COALESCING)
    imports = re.findall(r'^[ \t]*import[ \t]+([A-Za-z_][A-Za-z0-9_]*)', coalescing_src, re.MULTILINE)
    if imports != ['Foundation']:
        fail(f'StreamCoalescing.swift must import Foundation only, found {imports!r}')
    for marker in (
        'struct StreamCoalescing: Sendable',
        'static let defaultMaxMergedTextBytes = 1024 * 1024',
        'static let acpSessionUpdate',
        'static let codexAppServer',
        'static let claudeStreamJSON',
        '"item/agentMessage/delta"',
        '"item/reasoning/summaryTextDelta"',
        '"item/reasoning/textDelta"',
        '"item/commandExecution/outputDelta"',
        '"item/plan/delta"',
        '"text_delta"',
        '"thinking_delta"',
        '"input_json_delta"',
    ):
        if marker not in coalescing_src:
            fail(f'StreamCoalescing.swift: missing expected marker {marker!r}')

    stdio_src = read_required(STDIO_PROCESS)
    if 'AsyncStream' in stdio_src:
        fail('StdioProcess.swift: unbounded AsyncStream must be replaced by the lock-protected FIFO')
    for marker in (
        'outputBacklogLimit: Int = 256 * 1024 * 1024',
        'coalescing: StreamCoalescing? = nil',
        'final class BacklogHold: Sendable',
        'func nextBatch(',
        '"The agent output backlog exceeded 256 MB."',
    ):
        if marker not in stdio_src:
            fail(f'StdioProcess.swift: missing expected marker {marker!r}')

    jsonrpc_src = read_required(JSON_RPC)
    for marker in (
        'process.messages.frames',
        'maxBatchFrames = 256',
        '.milliseconds(4)',
        'nextBatch(maxCount:',
        'await Task.yield()',
    ):
        if marker not in jsonrpc_src:
            fail(f'JSONRPC.swift: missing expected marker {marker!r}')

    for path, expected in (
        (CLAUDE_SESSION, 'coalescing: .claudeStreamJSON'),
        (CODEX_SESSION, 'coalescing: .codexAppServer'),
        (ACP_SESSION, 'coalescing: .acpSessionUpdate'),
    ):
        src = read_required(path)
        count = src.count(expected)
        if count != 1:
            fail(f'{path.name}: expected {expected!r} once, found {count}')

    print('PASS source guards for StreamCoalescing, StdioProcess, JSONRPC, and provider call sites')


def run_swift_checks() -> None:
    if sys.platform != 'darwin':
        fail('this check requires macOS and xcrun swiftc')
    if not HARNESS.is_file():
        fail(f'missing harness: {HARNESS.relative_to(ROOT)}')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-stream-coalescing-') as temp:
        directory = Path(temp).resolve()
        module_cache = directory / 'ModuleCache'
        module_cache.mkdir()
        shims_swift = directory / 'Shims.swift'
        peer_script = directory / 'peer.py'
        binary = directory / 'stream-coalescing-checks'

        shims_swift.write_text(SHIMS_SWIFT, encoding='utf-8')
        peer_script.write_text(PEER_PY, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(module_cache),
            'SWIFT_MODULECACHE_PATH': str(module_cache),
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
            str(STDIO_FRAMER),
            str(JSON_VALUE),
            str(STREAM_COALESCING),
            str(shims_swift),
            str(HARNESS),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        python_exe = str(Path(sys.executable).resolve())
        for scenario in SCENARIOS:
            work_dir = directory / scenario
            work_dir.mkdir(parents=True, mode=0o700)
            proc = subprocess.Popen(
                [str(binary), scenario, str(work_dir), python_exe, str(peer_script)],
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
    print('PASS all stream coalescing checks')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
