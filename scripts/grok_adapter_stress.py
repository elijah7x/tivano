#!/usr/bin/env python3
"""Exercise the production Grok Build ACP adapter against an offline fault peer. No app launch, installed provider, credentials or network."""
import base64
import json
import os
from pathlib import Path
import runpy
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import zlib


def _png_chunk(tag, body):
    return (struct.pack('>I', len(body)) + tag + body
            + struct.pack('>I', zlib.crc32(tag + body) & 0xffffffff))


PNG_BYTES = (
    b'\x89PNG\r\n\x1a\n'
    + _png_chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0))
    + _png_chunk(b'IDAT', zlib.compress(b'\x00\xff\x00\x00'))
    + _png_chunk(b'IEND', b'')
)

CASES = (
    'image-advertised',
    'image-unadvertised',
    'lost-session',
    'load-other-error',
    'lost-session-generic-provider',
    'resume-ok',
)

PEER = r'''
import json, os, pathlib, sys
case = os.environ['DSH_TEST_CASE']
root = pathlib.Path(os.environ['DSH_TEST_ROOT'])
(root / 'peer.pid').write_text(str(os.getpid()))
def send(value):
    print(json.dumps({'jsonrpc': '2.0', **value}), flush=True)
for line in sys.stdin:
    message = json.loads(line)
    with (root / 'wire.jsonl').open('a') as log:
        log.write(json.dumps(message) + '\n')
    method = message.get('method')
    ident = message.get('id')
    if method == 'initialize':
        prompt_caps = {'embeddedContext': True} if case == 'image-unadvertised' else {'image': True, 'embeddedContext': True}
        send({'id': ident, 'result': {
            'protocolVersion': 1,
            'agentCapabilities': {'loadSession': True, 'promptCapabilities': prompt_caps},
            'authMethods': [],
        }})
    elif method == 'session/new':
        send({'id': ident, 'result': {'sessionId': 'grok-fixture-new'}})
    elif method == 'session/load':
        if case in ('lost-session', 'lost-session-generic-provider'):
            send({'id': ident, 'error': {
                'code': -32603,
                'message': 'Path not found.',
                'data': {'detail': 'No such file or directory (os error 2)', 'code': 'FS_NOT_FOUND'},
            }})
        elif case == 'load-other-error':
            send({'id': ident, 'error': {
                'code': -32603,
                'message': 'Permission denied.',
                'data': {'detail': 'Permission denied (os error 13)', 'code': 'FS_PERMISSION_DENIED'},
            }})
        else:
            send({'id': ident, 'result': {}})
    elif method == 'session/prompt':
        session_id = message.get('params', {}).get('sessionId')
        send({'method': 'session/update', 'params': {
            'sessionId': session_id,
            'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'ok'}},
        }})
        send({'id': ident, 'result': {'stopReason': 'end_turn'}})
    elif ident is not None:
        send({'id': ident, 'result': {}})
'''

HARNESS = r'''
import Foundation
import Darwin

struct Failure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

@main struct Harness {
    @MainActor static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["DSH_TEST_CASE"]!
        let root = URL(fileURLWithPath: environment["DSH_TEST_ROOT"]!)
        let tmpDir = URL(fileURLWithPath: environment["TMPDIR"]!, isDirectory: true)
        let provider: ProviderKind = name == "lost-session-generic-provider" ? .devin : .grok
        var configuration = SessionConfiguration(
            provider: provider,
            executable: URL(fileURLWithPath: CommandLine.arguments[1]),
            workingDirectory: root,
            environment: environment,
            runtimeMode: .supervised,
            interactionMode: .build
        )
        let savedSessionID = "grok-fixture-saved"
        if ["lost-session", "load-other-error", "lost-session-generic-provider", "resume-ok"].contains(name) {
            configuration.resumeID = savedSessionID
        }
        let session = ACPSession(configuration: configuration)
        var ends: [TurnStatus] = []
        var failureDetails: [String] = []
        var text = ""
        var failed = false
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }
        func makeImageAttachment() throws -> Attachment {
            let pngData = Data([UInt8]([__PNG_BYTES__]))
            let fileURL = tmpDir.appendingPathComponent("fixture.png")
            try pngData.write(to: fileURL)
            return Attachment(name: "fixture.png", path: fileURL.path, mimeType: "image/png")
        }
        func waitForTurn(_ turn: Int) async throws {
            let deadline = Date.now.addingTimeInterval(8)
            while ends.count < turn, Date.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try require(ends.count == turn, "Missing or duplicate completion (\(ends.count), expected \(turn))")
            try require(String(describing: ends[turn - 1]) == "completed",
                        "Wrong turn status \(ends[turn - 1]): \(failureDetails.joined(separator: "; "))")
        }
        session.onEvent = { event in
            switch event {
            case .turnCompleted(let status, let error):
                ends.append(status)
                if let error { failureDetails.append(error) }
            case .messageDelta(_, let value):
                text += value
            default:
                break
            }
        }
        do {
            switch name {
            case "image-advertised":
                _ = try await session.start()
                let it = try makeImageAttachment()
                try await session.send(TurnInput(text: "offline fixture", images: [it], model: nil,
                    effort: nil, runtimeMode: .supervised, interactionMode: .build))
                try await waitForTurn(1)
                try require(text == "ok", "Unexpected reply text '\(text)'")
            case "image-unadvertised":
                _ = try await session.start()
                let it = try makeImageAttachment()
                var imageError: Error?
                do {
                    try await session.send(TurnInput(text: "offline fixture", images: [it], model: nil,
                        effort: nil, runtimeMode: .supervised, interactionMode: .build))
                } catch {
                    imageError = error
                }
                let expected = "This version of Grok Build CLI does not accept images. Update Grok Build CLI to send images."
                try require(imageError?.localizedDescription == expected,
                            "Expected image rejection '\(expected)', got '\(imageError?.localizedDescription ?? "nil")'")
                try require(ends.isEmpty, "Rejected image input completed a turn")
                try await session.send(TurnInput(text: "offline fixture", images: [], model: nil,
                    effort: nil, runtimeMode: .supervised, interactionMode: .build))
                try await waitForTurn(1)
                try require(text == "ok", "Unexpected reply text '\(text)'")
            case "lost-session":
                var startError: Error?
                do { _ = try await session.start() } catch { startError = error }
                try require(startError != nil, "start() must throw on FS_NOT_FOUND")
                try require(startError is ACPSessionLostError,
                            "Expected ACPSessionLostError, got \(String(describing: startError))")
                if let lost = startError as? ACPSessionLostError {
                    try require(lost.underlying.code == -32603,
                                "Expected underlying.code -32603, got \(lost.underlying.code)")
                    try require(lost.underlying.data?["code"]?.string == "FS_NOT_FOUND",
                                "Expected underlying.data.code FS_NOT_FOUND, got \(String(describing: lost.underlying.data))")
                }
                try require(!session.isRunning, "Failed startup retained its connection")
            case "load-other-error", "lost-session-generic-provider":
                var startError: Error?
                do { _ = try await session.start() } catch { startError = error }
                try require(startError != nil, "start() must throw on session/load error")
                try require(!(startError is ACPSessionLostError), "Unexpected ACPSessionLostError")
                try require(startError is RPCError,
                            "Expected RPCError, got \(String(describing: startError))")
                if let rpc = startError as? RPCError {
                    let expectedCode = name == "load-other-error" ? "FS_PERMISSION_DENIED" : "FS_NOT_FOUND"
                    try require(rpc.code == -32603, "Expected code -32603, got \(rpc.code)")
                    try require(rpc.data?["code"]?.string == expectedCode,
                                "Expected data.code \(expectedCode), got \(String(describing: rpc.data))")
                }
                try require(!session.isRunning, "Failed startup retained its connection")
            case "resume-ok":
                let startedID = try await session.start()
                try require(startedID == savedSessionID && session.sessionID == savedSessionID,
                            "Expected session id \(savedSessionID), got \(startedID)")
                try await session.send(TurnInput(text: "offline fixture", images: [], model: nil,
                    effort: nil, runtimeMode: .supervised, interactionMode: .build))
                try await waitForTurn(1)
                try require(text == "ok", "Unexpected reply text '\(text)'")
            default:
                throw Failure(message: "Unknown case \(name)")
            }
        } catch {
            failed = true
            FileHandle.standardError.write(Data("FAIL [\(name)]: \(error)\n".utf8))
        }
        await session.stopAndWait(timeout: 5)
        if !failed {
            print("PASS \(name)")
        }
        exit(failed ? 1 : 0)
    }
}
'''


def main():
    if sys.platform != 'darwin':
        raise SystemExit('Requires macOS and Xcode')
    if not Path('/usr/bin/sandbox-exec').exists():
        raise SystemExit('sandbox-exec required; refusing an unsandboxed run')
    root = Path(__file__).resolve().parents[1]
    parent = root / 'build.noindex/grok-build'
    parent.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix='offline-', dir=parent))
    kit = out / 'kit'
    kit.mkdir()
    shutil.copy(root / 'scripts/fixtures/dsh_adapter/Shims.swift', kit)
    png_literal = ', '.join(f'0x{b:02x}' for b in PNG_BYTES)
    (kit / 'Harness.swift').write_text(HARNESS.replace('__PNG_BYTES__', png_literal))
    (kit / 'peer.py').write_text(PEER)
    peer = kit / 'grok-fixture'
    peer.write_text('#!/bin/sh\nexec ' + shlex.quote(str(Path(sys.executable).resolve()))
                    + ' ' + shlex.quote(str(kit / 'peer.py')) + '\n')
    peer.chmod(0o700)
    policy = out / 'offline.sb'
    policy.write_text(runpy.run_path(str(root / 'scripts/dsh_adapter_stress.py'))['sandbox_policy'](out))
    sources = runpy.run_path(str(root / 'scripts/fixtures/dsh_adapter/prepare.py'))['prepare'](root, kit)
    results = []

    def run(args, name, timeout):
        directory = out / name
        directory.mkdir()
        for child in ('home', 'tmp', 'cache'):
            (directory / child).mkdir()
        env = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin', 'HOME': str(directory / 'home'),
               'TMPDIR': str(directory / 'tmp') + '/', 'DSH_TEST_ROOT': str(directory),
               'DSH_TEST_CASE': name, 'LANG': 'en_US.UTF-8', 'PYTHONDONTWRITEBYTECODE': '1',
               'CLANG_MODULE_CACHE_PATH': str(directory / 'cache')}
        if 'DEVELOPER_DIR' in os.environ:
            env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        with (directory / 'process.log').open('w') as log:
            process = subprocess.Popen(['/usr/bin/sandbox-exec', '-f', str(policy), *args],
                                       cwd=directory, env=env, start_new_session=True,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()
                return None
        return process.returncode

    compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True).strip()
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    status = run([compiler, '-swift-version', '5', '-parse-as-library',
                  '-target', 'arm64-apple-macos15.0', '-sdk', sdk, '-module-name', 'GrokAdapterStress',
                  '-module-cache-path', str(out / 'compile/cache'), '-o', str(kit / 'adapter'), *sources], 'compile', 180)
    expected_b64 = base64.b64encode(PNG_BYTES).decode('ascii')
    if status != 0:
        log_file = out / 'compile/process.log'
        if log_file.exists():
            print(log_file.read_text()[-4000:], file=sys.stderr)
    else:
        for case in CASES:
            status = run([str(kit / 'adapter'), str(peer)], case, 30)
            wire_file = out / case / 'wire.jsonl'
            has_wire = wire_file.exists()
            wire = [json.loads(line) for line in wire_file.read_text().splitlines()] if has_wire else []
            pid_file = out / case / 'peer.pid'
            alive = False
            if pid_file.exists():
                try:
                    os.kill(int(pid_file.read_text()), 0)
                    alive = True
                except ProcessLookupError:
                    pass
                except PermissionError:
                    alive = True
            loads = [(i, event) for i, event in enumerate(wire) if event.get('method') == 'session/load']
            news = [(i, event) for i, event in enumerate(wire) if event.get('method') == 'session/new']
            prompts = [(i, event) for i, event in enumerate(wire) if event.get('method') == 'session/prompt']
            wire_ok = False
            if has_wire:
                if case == 'image-advertised':
                    if len(prompts) == 1:
                        blocks = prompts[0][1].get('params', {}).get('prompt')
                        if isinstance(blocks, list):
                            images = [b for b in blocks if isinstance(b, dict) and b.get('type') == 'image']
                            wire_ok = (len(images) == 1
                                       and images[0].get('mimeType') == 'image/png'
                                       and images[0].get('data') == expected_b64)
                elif case == 'image-unadvertised':
                    if len(prompts) == 1:
                        blocks = prompts[0][1].get('params', {}).get('prompt')
                        wire_ok = (isinstance(blocks, list)
                                   and not any(isinstance(b, dict) and b.get('type') == 'image' for b in blocks))
                elif case in ('lost-session', 'load-other-error', 'lost-session-generic-provider'):
                    wire_ok = (any(e.get('params', {}).get('sessionId') == 'grok-fixture-saved' for _, e in loads)
                               and len(news) == 0
                               and len(prompts) == 0)
                elif case == 'resume-ok':
                    saved_loads = [i for i, e in loads if e.get('params', {}).get('sessionId') == 'grok-fixture-saved']
                    wire_ok = (len(saved_loads) >= 1
                               and len(prompts) == 1
                               and prompts[0][1].get('params', {}).get('sessionId') == 'grok-fixture-saved'
                               and saved_loads[0] < prompts[0][0]
                               and len(news) == 0)
            passed = status == 0 and not alive and has_wire and wire_ok
            if not passed:
                log_file = out / case / 'process.log'
                if log_file.exists():
                    print(log_file.read_text()[-2000:], file=sys.stderr)
            results.append({'case': case, 'exit': status, 'passed': passed, 'peerAlive': alive})
    summary = {
        'artifacts': str(out),
        'passed': len(results) == len(CASES) and all(r['passed'] for r in results),
        'results': results,
        'providerEvidence': 'simulated ACP peer; Grok Build 1.0.92 session/load error shape; no authenticated model calls',
    }
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2))
    return 0 if summary['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
