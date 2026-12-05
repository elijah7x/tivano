#!/usr/bin/env python3
"""Exercise the production Kimi Code ACP turn handling against an offline fault peer.

No app launch, installed provider, credentials or network. Reuses the existing
ACP source extraction and fail-closed service shims; never rewrites source code.
"""
import json
import os
from pathlib import Path
import runpy
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

# Case -> number of session/prompt requests the harness sends.
CASES = {'reply': 1, 'empty-end-turn': 1, 'thought-only': 1, 'tool-only': 1,
         'empty-after-reply': 2, 'prompt-auth': 1, 'start-auth': 0,
         'continuation-turn': 1, 'queued-during-notify': 2,
         'background-wakeup': 1, 'interrupt-detached': 1, 'detached-failed': 1,
         'wire-preexisting-large': 0, 'wire-burst': 1,
         'wire-half-line': 1, 'wire-rotation-burst': 1}

PEER = r'''
import json, os, pathlib, sys, threading, time
case = os.environ['DSH_TEST_CASE']
root = pathlib.Path(os.environ['DSH_TEST_ROOT'])
home = pathlib.Path(os.environ['HOME'])
(root / 'peer.pid').write_text(str(os.getpid()))
auth = {'code': -32000, 'message': 'Authentication required: token expired'}
prompts = 0

kimi_home = home / '.kimi-code'
session_dir = kimi_home / 'sessions' / 'wd_fixture_0123456789ab' / 'fixture-session'
kimi_wire = session_dir / 'agents' / 'main' / 'wire.jsonl'
wire_lock = threading.Lock()

def init_kimi_wire():
    (session_dir / 'agents' / 'main').mkdir(parents=True, exist_ok=True)
    with (kimi_home / 'session_index.jsonl').open('a') as idx:
        idx.write(json.dumps({
            'sessionId': 'fixture-session',
            'sessionDir': str(session_dir),
            'workDir': str(root),
        }) + '\n')
    kimi_wire.touch()

def encode_wire_line(record):
    return json.dumps(record, separators=(',', ':')) + '\n'

def append_wire(record):
    with wire_lock:
        with kimi_wire.open('a', encoding='utf-8') as wf:
            wf.write(encode_wire_line(record))
            wf.flush()

def append_wire_lines(records):
    payload = ''.join(encode_wire_line(r) for r in records)
    with wire_lock:
        with kimi_wire.open('a', encoding='utf-8') as wf:
            wf.write(payload)
            wf.flush()

def make_text_record(turn_id, text):
    return {
        'type': 'context.append_loop_event',
        'agentId': 'main',
        'event': {
            'type': 'content.part',
            'turnId': str(turn_id),
            'step': 1,
            'part': {'type': 'text', 'text': text},
        },
    }

def make_padded_line(turn_id, prefix, suffix, target_bytes):
    base = encode_wire_line(make_text_record(turn_id, prefix + suffix))
    pad_len = max(0, target_bytes - len(base.encode('utf-8')))
    return encode_wire_line(make_text_record(turn_id, prefix + ('p' * pad_len) + suffix))

def send(value):
    print(json.dumps({'jsonrpc': '2.0', **value}), flush=True)
def update(body):
    send({'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': body}})

WIRE_CASES = {'continuation-turn', 'queued-during-notify', 'background-wakeup',
              'interrupt-detached', 'detached-failed',
              'wire-preexisting-large', 'wire-burst', 'wire-half-line', 'wire-rotation-burst'}

for line in sys.stdin:
    message = json.loads(line)
    with (root / 'wire.jsonl').open('a') as log:
        log.write(json.dumps(message) + '\n')
    method = message.get('method')
    ident = message.get('id')
    if method == 'initialize':
        # Kimi advertises a login method; ACPSession only maps an auth error to
        # `kimi login` when authMethods is non-empty.
        send({'id': ident, 'result': {'protocolVersion': 1,
              'agentInfo': {'name': 'kimi', 'version': 'offline'},
              'agentCapabilities': {'loadSession': True},
              'authMethods': [{'id': 'login', 'name': 'Login'}]}})
    elif method == 'session/new':
        if case == 'start-auth':
            send({'id': ident, 'error': auth})
        else:
            if case in WIRE_CASES:
                init_kimi_wire()
            if case == 'wire-preexisting-large':
                # Populate >1 MiB of complete lines before session/new returns so a fresh
                # tailer (skipExistingOnFirstOpen == false) encounters a large pre-existing log.
                lines = [encode_wire_line({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})]
                for i in range(1400):
                    lines.append(make_padded_line(1, 'P:%d:' % i, ';', 1000))
                lines.append(encode_wire_line({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                                               'reason': 'completed', 'continuation': 'none'}))
                with wire_lock:
                    with kimi_wire.open('a', encoding='utf-8') as wf:
                        wf.write(''.join(lines))
                        wf.flush()
            # Supervised + build asks Kimi for its `default` mode; it must be advertised.
            send({'id': ident, 'result': {'sessionId': 'fixture-session', 'modes': {
                'currentModeId': 'default',
                'availableModes': [{'id': v, 'name': v} for v in ['default', 'auto', 'yolo', 'plan']]}}})
    elif method == 'session/cancel':
        # Kimi 2.8.1 ignores session/cancel when `this.driver` is undefined (detached turns).
        continue
    elif method == 'session/prompt':
        prompts += 1
        if case == 'prompt-auth':
            send({'id': ident, 'error': auth})
            continue
        if case == 'continuation-turn':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            append_wire({'type': 'task.started', 'agentId': 'main',
                         'info': {'taskId': 'bash-1', 'description': 'Build fixture target', 'detached': True}})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'starting build; '}})
            append_wire({'type': 'task.terminated', 'agentId': 'main',
                         'info': {'taskId': 'bash-1', 'status': 'completed'}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def run_notify():
                time.sleep(0.12)
                append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'step.begin', 'turnId': '1', 'step': 1}})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'content.part', 'turnId': '1', 'step': 1,
                                       'part': {'type': 'think', 'think': 'inspecting build log'}}})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'tool.call', 'turnId': '1', 'step': 1,
                                       'toolCallId': 'tool_1', 'name': 'Edit',
                                       'args': {'path': str(root / 'fixture.txt')},
                                       'display': {'kind': 'file_io', 'path': str(root / 'fixture.txt'),
                                                   'before': 'old', 'after': 'new'}}})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'tool.result', 'toolCallId': 'tool_1',
                                       'result': {'output': 'Edited fixture.txt', 'isError': False}}})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'step.begin', 'turnId': '1', 'step': 2}})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'content.part', 'turnId': '1', 'step': 2,
                                       'part': {'type': 'text', 'text': 'continued reply'}}})
                append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                             'reason': 'completed', 'continuation': 'none'})
            threading.Thread(target=run_notify, daemon=True).start()
            continue
        if case == 'queued-during-notify':
            if prompts == 1:
                append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
                update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'turn0; '}})
                append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                             'reason': 'completed', 'continuation': 'background'})
                send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            else:
                # Simulate a notify turn beating the user's prompt to Kimi's loop so
                # session/prompt queues the user message and returns an empty end_turn after 0.4s
                # (longer than 0.25s, proving no brittle time threshold is used).
                append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})
                time.sleep(0.4)
                send({'id': ident, 'result': {'stopReason': 'end_turn'}})
                def drain_queue():
                    time.sleep(0.1)
                    append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                                 'event': {'type': 'content.part', 'turnId': '1', 'step': 1,
                                           'part': {'type': 'text', 'text': 'notify; '}}})
                    append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                                 'reason': 'completed', 'continuation': 'turn'})
                    append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 2, 'trigger': 'normal'})
                    append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 2,
                                 'reason': 'completed', 'stopReason': 'prompt_only', 'continuation': 'turn'})
                    append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 3, 'trigger': 'notify'})
                    append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                                 'event': {'type': 'content.part', 'turnId': '3', 'step': 1,
                                           'part': {'type': 'text', 'text': 'queued reply'}}})
                    append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 3,
                                 'reason': 'completed', 'continuation': 'none'})
                threading.Thread(target=drain_queue, daemon=True).start()
            continue
        if case == 'background-wakeup':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            append_wire({'type': 'task.started', 'agentId': 'main',
                         'info': {'taskId': 'bash-bg', 'description': 'Long verify', 'detached': True}})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'initial; '}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'background'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def finish_bg():
                time.sleep(0.25)
                append_wire({'type': 'task.terminated', 'agentId': 'main',
                             'info': {'taskId': 'bash-bg', 'status': 'completed'}})
                append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})
                append_wire({'type': 'context.append_loop_event', 'agentId': 'main',
                             'event': {'type': 'content.part', 'turnId': '1', 'step': 1,
                                       'part': {'type': 'text', 'text': 'wakeup reply'}}})
                append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                             'reason': 'completed', 'continuation': 'none'})
            threading.Thread(target=finish_bg, daemon=True).start()
            continue
        if case == 'interrupt-detached':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            continue
        if case == 'detached-failed':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'partial; '}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def fail_notify():
                time.sleep(0.1)
                append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})
                append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                             'reason': 'failed',
                             'error': {'code': 'provider.rate_limit', 'message': 'Quota exhausted on notify'},
                             'continuation': 'none'})
            threading.Thread(target=fail_notify, daemon=True).start()
            continue
        if case == 'wire-burst':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'burst-start;'}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def run_burst():
                time.sleep(0.15)
                records = [{'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'}]
                for i in range(4500):
                    records.append(make_text_record(1, 'B:%d;' % i))
                records.append({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                                'reason': 'completed', 'continuation': 'none'})
                append_wire_lines(records)
            threading.Thread(target=run_burst, daemon=True).start()
            continue
        if case == 'wire-half-line':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'half-start;'}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def run_half_line():
                time.sleep(0.15)
                part1 = [encode_wire_line({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'})]
                for i in range(1040):
                    part1.append(make_padded_line(1, 'H:%d:' % i, ';', 1000))
                # 20 KiB line straddling the 1 MiB batch boundary, split across two writes.
                boundary_a = make_padded_line(1, 'H:1040:HEAD:', ':TAIL;', 20000).encode('utf-8')
                split_at = 10000
                with wire_lock:
                    with kimi_wire.open('ab') as wf:
                        wf.write(''.join(part1).encode('utf-8'))
                        wf.write(boundary_a[:split_at])
                        wf.flush()
                time.sleep(0.18)
                # Finish boundary_a, then fill 1,020 KiB so a second 20 KiB line (H:2061)
                # straddles the next 1 MiB batch boundary within a single contiguous write.
                part2 = []
                for i in range(1041, 2061):
                    part2.append(make_padded_line(1, 'H:%d:' % i, ';', 1000))
                part2.append(make_padded_line(1, 'H:2061:HEAD:', ':TAIL;', 20000))
                for i in range(2062, 2200):
                    part2.append(make_padded_line(1, 'H:%d:' % i, ';', 1000))
                part2.append(encode_wire_line({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                                               'reason': 'completed', 'continuation': 'none'}))
                with wire_lock:
                    with kimi_wire.open('ab') as wf:
                        wf.write(boundary_a[split_at:])
                        wf.write(''.join(part2).encode('utf-8'))
                        wf.flush()
            threading.Thread(target=run_half_line, daemon=True).start()
            continue
        if case == 'wire-rotation-burst':
            append_wire({'type': 'turn.prompt', 'agentId': 'main', 'turnId': 0, 'trigger': 'normal'})
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'rot-start;'}})
            append_wire({'type': 'turn.ended', 'agentId': 'main', 'turnId': 0,
                         'reason': 'completed', 'continuation': 'turn'})
            send({'id': ident, 'result': {'stopReason': 'end_turn'}})
            def run_rotation_burst():
                time.sleep(0.15)
                old_records = [{'type': 'turn.prompt', 'agentId': 'main', 'turnId': 1, 'trigger': 'notify'}]
                for i in range(3200):
                    old_records.append(make_text_record(1, 'R:old:%d;' % i))
                new_records = []
                for i in range(2500):
                    new_records.append(make_text_record(1, 'R:new:%d;' % i))
                new_records.append({'type': 'turn.ended', 'agentId': 'main', 'turnId': 1,
                                    'reason': 'completed', 'continuation': 'none'})
                old_payload = ''.join(encode_wire_line(r) for r in old_records)
                new_payload = ''.join(encode_wire_line(r) for r in new_records)
                with wire_lock:
                    with kimi_wire.open('a', encoding='utf-8') as wf:
                        wf.write(old_payload)
                        wf.flush()
                    os.rename(str(kimi_wire), str(kimi_wire) + '.1')
                    with kimi_wire.open('w', encoding='utf-8') as wf:
                        wf.write(new_payload)
                        wf.flush()
            threading.Thread(target=run_rotation_burst, daemon=True).start()
            continue
        if case == 'reply' or (case == 'empty-after-reply' and prompts == 1):
            update({'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'fixture reply'}})
        elif case == 'thought-only':
            update({'sessionUpdate': 'agent_thought_chunk', 'content': {'type': 'text', 'text': 'fixture thought'}})
        elif case == 'tool-only':
            update({'sessionUpdate': 'tool_call', 'toolCallId': 'fixture-tool', 'title': 'Read file',
                    'kind': 'read', 'status': 'pending', 'rawInput': {'path': 'fixture.txt'}})
            update({'sessionUpdate': 'tool_call_update', 'toolCallId': 'fixture-tool', 'status': 'completed'})
        send({'id': ident, 'result': {'stopReason': 'end_turn'}})
'''

HARNESS = r'''
import Foundation
import Darwin

struct Failure: Error { let message: String }
@main struct Harness {
    @MainActor static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let name = environment["DSH_TEST_CASE"]!
        let root = URL(fileURLWithPath: environment["DSH_TEST_ROOT"]!)
        let configuration = SessionConfiguration(provider: .kimi,
            executable: URL(fileURLWithPath: CommandLine.arguments[1]), workingDirectory: root,
            environment: environment, runtimeMode: .supervised, interactionMode: .build)
        let session = ACPSession(configuration: configuration)
        var starts = 0
        var ends: [(status: String, error: String?)] = []
        var text = ""
        var thoughts = ""
        var completedTools: [String] = []
        var bgTaskHistory: [[String]] = []
        var wireBatches: [(lines: Int, bytes: Int)] = []
        var failed = false
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }
        func requireBoundedBatches(minBatches: Int) throws {
            try require(wireBatches.count >= minBatches,
                        "Expected at least \(minBatches) wire batches, got \(wireBatches.count): \(wireBatches)")
            for (index, batch) in wireBatches.enumerated() {
                try require(batch.lines > 0 && batch.lines <= KimiWireTailer.maxBatchLines,
                            "Batch \(index) exceeded line limit: \(batch.lines) > \(KimiWireTailer.maxBatchLines)")
                try require(batch.bytes > 0 && batch.bytes <= KimiWireTailer.maxBatchBytes,
                            "Batch \(index) exceeded byte limit: \(batch.bytes) > \(KimiWireTailer.maxBatchBytes)")
            }
        }
        session.kimiState.onWireBatch = { lineCount, byteCount in
            wireBatches.append((lines: lineCount, bytes: byteCount))
        }
        session.onEvent = { event in
            switch event {
            case .turnStarted: starts += 1
            case .turnCompleted(let status, let error): ends.append((String(describing: status), error))
            case .messageDelta(_, let value): text += value
            case .reasoningDelta(_, let value): thoughts += value
            case .toolUpdated(let id, let update) where update.status == .completed: completedTools.append(id)
            case .backgroundTasks(let list): bgTaskHistory.append(list)
            default: break
            }
        }
        do {
            // Per turn: expected status and a substring its error must contain (nil = no error).
            let turns: [(status: String, error: String?)]
            switch name {
            case "reply", "thought-only", "tool-only", "continuation-turn",
                 "wire-burst", "wire-half-line", "wire-rotation-burst":
                turns = [("completed", nil)]
            case "queued-during-notify":
                turns = [("completed", nil), ("completed", nil)]
            case "background-wakeup":
                turns = [("completed", nil)]
            case "interrupt-detached":
                turns = [("interrupted", nil)]
            case "detached-failed":
                turns = [("failed", "Quota exhausted on notify")]
            case "empty-end-turn": turns = [("failed", "without a reply")]
            case "empty-after-reply": turns = [("completed", nil), ("failed", "without a reply")]
            case "prompt-auth": turns = [("failed", "kimi login")]
            case "start-auth", "wire-preexisting-large": turns = []
            default: throw Failure(message: "Unknown case")
            }
            var startError: Error?
            do { _ = try await session.start() } catch { startError = error }
            if name == "start-auth" {
                try require(startError != nil, "Auth failure on session/new did not fail start()")
                try require((startError?.localizedDescription ?? "").contains("kimi login"),
                            "start() error lost the kimi login guidance: \(startError?.localizedDescription ?? "nil")")
                try require(!session.isRunning, "Failed startup retained its connection")
                try require(ends.isEmpty, "Startup failure also completed a turn")
            } else {
                if let startError { throw startError }
                for (index, expected) in turns.enumerated() {
                    let turn = index + 1
                    try await session.send(TurnInput(text: "offline fixture", images: [], model: nil,
                        effort: nil, runtimeMode: .supervised, interactionMode: .build))
                    if name == "interrupt-detached" {
                        try await Task.sleep(for: .milliseconds(180))
                        await session.interrupt()
                    }
                    let deadline = Date.now.addingTimeInterval(15)
                    while ends.count < turn, Date.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try require(ends.count == turn, "Turn \(turn): missing or duplicate completion (\(ends.count) ends)")
                    let end = ends[index]
                    try require(end.status == expected.status, "Turn \(turn): status \(end.status), expected \(expected.status): \(end.error ?? "no error")")
                    if let needle = expected.error {
                        try require((end.error ?? "").contains(needle), "Turn \(turn): error lacks '\(needle)': \(end.error ?? "nil")")
                    } else {
                        try require(end.error == nil, "Turn \(turn): unexpected error \(end.error ?? "")")
                    }
                }
                if name == "wire-preexisting-large" {
                    let deadline = Date.now.addingTimeInterval(15)
                    while ends.count < 1, Date.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try require(starts == 1 && ends.count == 1, "Expected preexisting wire turn (starts=\(starts), ends=\(ends.count))")
                    try require(ends[0].status == "completed" && ends[0].error == nil, "Preexisting wire turn failed: \(ends[0])")
                } else if name == "background-wakeup" {
                    let deadline = Date.now.addingTimeInterval(8)
                    while ends.count < 2, Date.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try require(starts == 2 && ends.count == 2, "Expected spontaneous background wakeup turn (starts=\(starts), ends=\(ends.count))")
                    try require(ends[1].status == "completed" && ends[1].error == nil, "Background wakeup turn failed: \(ends[1])")
                    try require(bgTaskHistory == [["Long verify"], []], "Unexpected background task transitions: \(bgTaskHistory)")
                } else {
                    try require(starts == turns.count, "Turn starts \(starts), expected \(turns.count)")
                }
                if name == "continuation-turn" {
                    try require(thoughts == "inspecting build log", "Detached thought missing: '\(thoughts)'")
                    try require(completedTools == ["1:tool_1"], "Detached tool missing: \(completedTools)")
                    try require(bgTaskHistory == [["Build fixture target"], []], "Background tasks missing: \(bgTaskHistory)")
                }
                if name == "wire-preexisting-large" {
                    try requireBoundedBatches(minBatches: 2)
                    try require(text.hasSuffix(";"), "Preexisting wire output missing trailing delimiter")
                    let tokens = text.dropLast().split(separator: ";", omittingEmptySubsequences: false)
                    try require(tokens.count == 1400, "Expected 1400 preexisting tokens, got \(tokens.count)")
                    var seen: Set<Int> = []
                    for (idx, token) in tokens.enumerated() {
                        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
                        try require(parts.count == 3 && parts[0] == "P" && Int(parts[1]) == idx && !parts[2].isEmpty,
                                    "Out-of-order or corrupt preexisting token at \(idx): \(token.prefix(40))")
                        try require(seen.insert(idx).inserted, "Duplicate preexisting token \(idx)")
                    }
                } else if name == "wire-burst" {
                    try requireBoundedBatches(minBatches: 3)
                    try require(text.hasPrefix("burst-start;") && text.hasSuffix(";"), "Missing burst markers")
                    let body = text.dropFirst("burst-start;".count).dropLast()
                    let tokens = body.split(separator: ";", omittingEmptySubsequences: false)
                    try require(tokens.count == 4500, "Expected 4500 burst tokens, got \(tokens.count)")
                    var seen: Set<Int> = []
                    for (idx, token) in tokens.enumerated() {
                        try require(String(token) == "B:\(idx)", "Out-of-order or corrupt burst token at \(idx): \(token)")
                        try require(seen.insert(idx).inserted, "Duplicate burst token \(idx)")
                    }
                } else if name == "wire-half-line" {
                    try requireBoundedBatches(minBatches: 3)
                    try require(text.hasPrefix("half-start;") && text.hasSuffix(";"), "Missing half-line markers")
                    let body = text.dropFirst("half-start;".count).dropLast()
                    let tokens = body.split(separator: ";", omittingEmptySubsequences: false)
                    try require(tokens.count == 2200, "Expected 2200 half-line tokens, got \(tokens.count)")
                    var seen: Set<Int> = []
                    for (idx, token) in tokens.enumerated() {
                        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
                        if idx == 1040 || idx == 2061 {
                            try require(parts.count == 5 && parts[0] == "H" && Int(parts[1]) == idx
                                        && parts[2] == "HEAD" && parts[4] == "TAIL" && parts[3].count > 19000,
                                        "Boundary line \(idx) damaged or split: count=\(token.count) prefix=\(token.prefix(32))")
                        } else {
                            try require(parts.count == 3 && parts[0] == "H" && Int(parts[1]) == idx && !parts[2].isEmpty,
                                        "Out-of-order or corrupt half-line token at \(idx): \(token.prefix(40))")
                        }
                        try require(seen.insert(idx).inserted, "Duplicate half-line token \(idx)")
                    }
                } else if name == "wire-rotation-burst" {
                    try requireBoundedBatches(minBatches: 4)
                    try require(text.hasPrefix("rot-start;") && text.hasSuffix(";"), "Missing rotation markers")
                    let body = text.dropFirst("rot-start;".count).dropLast()
                    let tokens = body.split(separator: ";", omittingEmptySubsequences: false)
                    try require(tokens.count == 5700, "Expected 5700 rotation tokens, got \(tokens.count)")
                    var seen: Set<String> = []
                    for (idx, token) in tokens.enumerated() {
                        let expected = idx < 3200 ? "R:old:\(idx)" : "R:new:\(idx - 3200)"
                        let value = String(token)
                        try require(value == expected, "Rotation order/completeness error at \(idx): got '\(value)', expected '\(expected)'")
                        try require(seen.insert(value).inserted, "Duplicate rotation token '\(value)'")
                    }
                } else {
                    for (index, batch) in wireBatches.enumerated() {
                        try require(batch.lines > 0 && batch.lines <= KimiWireTailer.maxBatchLines,
                                    "Batch \(index) exceeded line limit: \(batch.lines) > \(KimiWireTailer.maxBatchLines)")
                        try require(batch.bytes > 0 && batch.bytes <= KimiWireTailer.maxBatchBytes,
                                    "Batch \(index) exceeded byte limit: \(batch.bytes) > \(KimiWireTailer.maxBatchBytes)")
                    }
                    let expectedText: String = switch name {
                    case "reply", "empty-after-reply": "fixture reply"
                    case "continuation-turn": "starting build; continued reply"
                    case "queued-during-notify": "turn0; notify; queued reply"
                    case "background-wakeup": "initial; wakeup reply"
                    case "detached-failed": "partial; "
                    default: ""
                    }
                    try require(text == expectedText, "Message text '\(text)', expected '\(expectedText)'")
                }
            }
        } catch {
            failed = true
            print("FAIL \(name): \(error)")
        }
        await session.stopAndWait(timeout: 5)
        print("\(failed ? "FAIL" : "PASS") \(name)")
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
    parent = root / 'build.noindex/kimi-code'
    parent.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix='offline-', dir=parent))
    kit = out / 'kit'
    kit.mkdir()
    shutil.copy(root / 'scripts/fixtures/dsh_adapter/Shims.swift', kit)
    (kit / 'Harness.swift').write_text(HARNESS)
    (kit / 'peer.py').write_text(PEER)
    peer = kit / 'kimi-fixture'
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
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                return None
        return process.returncode

    compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True).strip()
    sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    status = run([compiler, '-swift-version', '5', '-parse-as-library',
                  '-target', 'arm64-apple-macos15.0', '-sdk', sdk, '-module-name', 'KimiAdapterStress',
                  '-module-cache-path', str(out / 'compile/cache'), '-o', str(kit / 'adapter'), *sources], 'compile', 180)
    if status != 0:
        print((out / 'compile/process.log').read_text()[-4000:], file=sys.stderr)
    else:
        for case, prompt_count in CASES.items():
            status = run([str(kit / 'adapter'), str(peer)], case, 30)
            problems = []
            if status != 0:
                problems.append('harness exit ' + str(status))
            log_file = out / case / 'process.log'
            log = log_file.read_text() if log_file.exists() else ''
            if ('PASS ' + case) not in log or 'FAIL' in log:
                problems.append('missing PASS marker or FAIL reported')
            wire_file = out / case / 'wire.jsonl'
            wire = [json.loads(line) for line in wire_file.read_text().splitlines()] if wire_file.exists() else []
            methods = [event.get('method') for event in wire]
            if methods[:2] != ['initialize', 'session/new']:
                problems.append('unexpected handshake: ' + ', '.join(map(str, methods[:2])))
            if methods.count('session/prompt') != prompt_count:
                problems.append('prompt count %d, expected %d' % (methods.count('session/prompt'), prompt_count))
            pid_file = out / case / 'peer.pid'
            alive = False
            if pid_file.exists():
                try:
                    os.kill(int(pid_file.read_text()), 0)
                    alive = True
                except ProcessLookupError:
                    pass
            if alive:
                problems.append('peer still alive')
            results.append({'case': case, 'exit': status, 'passed': not problems, 'problems': problems})
    summary = {'artifacts': str(out), 'passed': len(results) == len(CASES) and all(r['passed'] for r in results),
               'results': results, 'providerEvidence': 'simulated ACP peer; no authenticated model calls'}
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary, indent=2))
    return 0 if summary['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
