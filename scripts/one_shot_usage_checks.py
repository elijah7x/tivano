#!/usr/bin/env python3
"""Offline checks: OneShotUsageLedger folds Codex, Claude and Pi one-shot CLI output into disjoint token buckets and appends a private JSONL ledger; TextGeneration one-shot calls request JSON usage output and only the Claude, Codex and Pi branches record it."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
LEDGER = ROOT / 'Tivano/Services/Providers/OneShotUsageLedger.swift'
TEXT_GENERATION = ROOT / 'Tivano/Services/Providers/TextGeneration.swift'
SHELL_SOURCE = ROOT / 'Tivano/Core/Support/Shell.swift'
RELATIVE_LEDGER = 'Tivano/Services/Providers/OneShotUsageLedger.swift'
RELATIVE_TEXT_GENERATION = 'Tivano/Services/Providers/TextGeneration.swift'

# The parser clock and id generator are injected, so every ledger row is reproducible.
NOW = 1_700_000_000
NOW_ISO = '2023-11-14T22:13:20Z'
CONCURRENT_APPENDS = 20
BUCKETS = ('input', 'cacheRead', 'cacheWrite', 'cacheWrite1h', 'output', 'reasoning')
TOTAL_BUCKETS = ('input', 'cacheRead', 'cacheWrite', 'output', 'reasoning')
ENTRY_FIELDS = ('schemaVersion', 'id', 'timestamp', 'source', 'model', 'kind', *BUCKETS, 'reasoningKnown', 'totalTokens')
# Memberwise-init arguments for a zero-token row; the call is rebuilt from the real property order.
INIT_VALUES = {
    'schemaVersion': '1', 'id': '"zero-token"', 'timestamp': '"2023-11-14T22:13:20Z"', 'source': '"codex"', 'model': '"fixture-model"',
    'kind': '"title"', 'input': '0', 'cacheRead': '0', 'cacheWrite': '0', 'cacheWrite1h': '0', 'output': '0',
    'reasoning': '0', 'reasoningKnown': 'false', 'totalTokens': '0',
}
# A ledger row carries token counts and model identity only.
LEAK_KEY_MARKERS = ('prompt', 'path', 'cwd', 'directory', 'text', 'content', 'message', 'stdout', 'stderr',
                    'session', 'environment')
SENTINEL_PROMPT = 'PROMPT-SENTINEL-7f3a review the diff of src/secret-module.ts'
SENTINEL_CWD = '/tmp/PATH-SENTINEL-7f3a/private-project'

NEXT_FUNCTION = re.compile(r'\b(?:static func |func )')
ENGINE_CASE = re.compile(r'(?m)^[ \t]*case[ \t]+\.(claude|codex|grok|pi|antigravity)\b')
SWITCH_CATCH = re.compile(r'(?m)^[ \t]*\}[ \t]*catch\b')
WHITESPACE = re.compile(r'\s+')
STRUCT_DECLARATION = re.compile(r'\bstruct\s+OneShotUsageEntry\b[^{]*\{')
PROPERTY_LINE = re.compile(r'^\s*(?:(?:nonisolated|private|public|internal|fileprivate)\s+)*(let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b')
INIT_DECLARATION = re.compile(r'^\s*(?:(?:nonisolated|public|internal|private|fileprivate)\s+)*init\b')
LEDGER_REFERENCE = 'OneShotUsageLedger'
FUNCTION_MARKERS = (('review', 'static func review('), ('runDetailed', 'private static func runDetailed('))
REQUIRED_BRANCH_LITERALS = (
    ('codex', ('"--ephemeral"', '"--json"', 'onCancellation:')),
    ('claude', ('"--no-session-persistence"', '"--output-format", "json"', 'onCancellation:')),
    ('pi', ('"--no-session"', '"--mode", "json"', 'onCancellation:')),
)
UNRECORDED_ENGINES = ('grok', 'antigravity')

STORAGE_PATHS_STUB = (
    'import Foundation\n\n'
    'enum StoragePaths {\n'
    '    nonisolated static var oneShotUsageLedgerURL: URL { URL(fileURLWithPath: "/nonexistent") }\n'
    '}\n'
)

SHELL_CANCEL_STUB = r'''
import Darwin
import Foundation
import Synchronization

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum StdioProcess {
    final class DescendantTracker: Sendable {
        private let pid = Mutex<Int32?>(nil)
        func start(_ processID: Int32) {
            pid.withLock { $0 = processID }
        }
        func terminate() {
            if let processID = pid.withLock({ $0 }) {
                kill(processID, SIGTERM)
            }
        }
    }
}
'''

SHELL_CANCEL_DRIVER = r'''
import Foundation

@main
struct ShellCancelProbe {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count == 3 else {
            fputs("usage: cancel-probe <dir> <payload-file>\n", stderr)
            exit(2)
        }
        let dir = URL(fileURLWithPath: args[1], isDirectory: true)
        let payloadPath = args[2]
        let ready = dir.appendingPathComponent("ready")
        let ledger = dir.appendingPathComponent("cancelled.jsonl")
        let script = """
        cat "$1"
        : > "$2"
        exec sleep 30
        """
        let task = Task<ShellResult, Error> {
            try await Shell.run(
                URL(fileURLWithPath: "/bin/sh"),
                ["-c", script, "_", payloadPath, ready.path],
                in: dir,
                timeout: 15,
                onCancellation: { partial in
                    let parsed = OneShotUsageLedger.parsePiJSONL(
                        partial.output,
                        fallbackModel: "cancel-model",
                        kind: .review,
                        now: Date(timeIntervalSince1970: 1_700_000_000),
                        idGenerator: { "cancel-id-1" }
                    )
                    OneShotUsageLedger.append(parsed.entries, to: ledger)
                }
            )
        }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        do {
            _ = try await task.value
            fputs("FAIL: Shell.run returned normally after cancellation\n", stderr)
            exit(1)
        } catch is CancellationError {
            guard let raw = try? String(contentsOf: ledger, encoding: .utf8) else {
                fputs("FAIL: cancelled ledger file was not written\n", stderr)
                exit(1)
            }
            print(raw, terminator: "")
        } catch {
            fputs("FAIL: unexpected error after cancellation: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''

# The driver only reports what the production parser and ledger produce; every assertion lives in Python.
# `try` and `try?` stay in front of the production calls so a throwing or non-throwing signature both compile.
DRIVER = r'''
import Foundation
import Dispatch

enum Probe {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static var generated = 0

    static func nextID() -> String {
        generated += 1
        return "id-\(generated)"
    }

    static func count<T: BinaryInteger>(_ value: T) -> Int {
        Int(value)
    }

    static func usageKind(_ name: String) -> OneShotUsageKind? {
        switch name {
        case "review": return .review
        case "title": return .title
        case "prediction": return .prediction
        case "cue": return .cue
        case "commit": return .commit
        default: return nil
        }
    }

    static func null(_ value: Any?) -> Any {
        guard let value = value else { return NSNull() }
        return value
    }

    static func entryObject(_ entry: OneShotUsageEntry) -> [String: Any] {
        [
            "schemaVersion": count(entry.schemaVersion),
            "id": entry.id,
            "timestamp": entry.timestamp,
            "source": String(describing: entry.source),
            "model": String(describing: entry.model),
            "kind": String(describing: entry.kind),
            "input": count(entry.input),
            "cacheRead": count(entry.cacheRead),
            "cacheWrite": count(entry.cacheWrite),
            "cacheWrite1h": count(entry.cacheWrite1h),
            "output": count(entry.output),
            "reasoning": count(entry.reasoning),
            "reasoningKnown": entry.reasoningKnown,
            "totalTokens": count(entry.totalTokens),
        ]
    }

    static func emit(_ object: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            fputs("FAIL: driver cannot encode a report line\n", stderr)
            return false
        }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
        return true
    }

    static func fileReport(_ name: String, _ url: URL, extra: [String: Any]) -> [String: Any] {
        var report: [String: Any] = ["append": name]
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        report["exists"] = attributes != nil
        if let permissions = attributes?[.posixPermissions] as? NSNumber {
            report["mode"] = permissions.intValue
        }
        let data = (try? Data(contentsOf: url)) ?? Data()
        report["bytes"] = data.count
        report["raw"] = String(decoding: data, as: UTF8.self)
        return report.merging(extra) { current, _ in current }
    }

    static func zeroEntry() -> OneShotUsageEntry {
        __ZERO_ENTRY__
    }

    static func fixtures(_ container: [String: Any], _ key: String) -> [[String: Any]] {
        (container[key] as? [[String: Any]]) ?? []
    }

    static func named(_ list: [[String: Any]], _ name: String) -> [String: Any]? {
        list.first { ($0["name"] as? String) == name }
    }

    static func usage(_ fixture: [String: Any]) -> OneShotUsageKind? {
        usageKind(fixture["kind"] as? String ?? "")
    }

    static func run() throws -> Int {
        let arguments = CommandLine.arguments
        guard arguments.count == 3,
              let fixtureData = FileManager.default.contents(atPath: arguments[1]),
              let container = try? JSONSerialization.jsonObject(with: fixtureData) as? [String: Any] else {
            fputs("FAIL: driver cannot read the fixture file\n", stderr)
            return 2
        }
        var ok = true
        let codexFixtures = fixtures(container, "codex")
        let claudeFixtures = fixtures(container, "claude")
        let piFixtures = fixtures(container, "pi")

        for fixture in codexFixtures {
            let name = fixture["name"] as? String ?? ""
            guard let stdout = fixture["stdout"] as? String,
                  let requestedModel = fixture["requestedModel"] as? String,
                  let kind = usage(fixture) else {
                ok = emit(["parser": "codex", "fixture": name, "driverError": "fixture lacks stdout, requestedModel or kind"]) && ok
                continue
            }
            let parsed = try OneShotUsageLedger.parseCodexJSONL(stdout, requestedModel: requestedModel, kind: kind, now: now, idGenerator: nextID)
            ok = emit(["parser": "codex", "fixture": name, "entries": parsed.entries.map(entryObject), "fallbackText": null(parsed.fallbackText)]) && ok
        }

        for fixture in claudeFixtures {
            let name = fixture["name"] as? String ?? ""
            guard let stdout = fixture["stdout"] as? String,
                  let fallbackModel = fixture["fallbackModel"] as? String,
                  let kind = usage(fixture) else {
                ok = emit(["parser": "claude", "fixture": name, "driverError": "fixture lacks stdout, fallbackModel or kind"]) && ok
                continue
            }
            let parsed = try OneShotUsageLedger.parseClaudeJSON(stdout, fallbackModel: fallbackModel, kind: kind, now: now, idGenerator: nextID)
            ok = emit([
                "parser": "claude", "fixture": name, "entries": parsed.entries.map(entryObject),
                "text": null(parsed.text), "isError": parsed.isError, "errorMessage": null(parsed.errorMessage),
            ]) && ok
        }

        for fixture in piFixtures {
            let name = fixture["name"] as? String ?? ""
            guard let stdout = fixture["stdout"] as? String, let kind = usage(fixture) else {
                ok = emit(["parser": "pi", "fixture": name, "driverError": "fixture lacks stdout or kind"]) && ok
                continue
            }
            let parsed = try OneShotUsageLedger.parsePiJSONL(stdout, fallbackModel: fixture["fallbackModel"] as? String, kind: kind, now: now, idGenerator: nextID)
            ok = emit([
                "parser": "pi", "fixture": name, "entries": parsed.entries.map(entryObject),
                "text": null(parsed.text), "terminalFailure": null(parsed.terminalFailure),
            ]) && ok
        }

        let ledgerDirectory = URL(fileURLWithPath: arguments[2], isDirectory: true).appendingPathComponent("ledger", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: ledgerDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            fputs("FAIL: driver cannot create \(ledgerDirectory.path): \(error)\n", stderr)
            return 2
        }
        let samples = container["appendSamples"] as? [String: String] ?? [:]
        guard let claudeSample = named(claudeFixtures, samples["claude"] ?? ""),
              let claudeStdout = claudeSample["stdout"] as? String,
              let claudeFallback = claudeSample["fallbackModel"] as? String,
              let claudeKind = usage(claudeSample),
              let concurrentSample = named(claudeFixtures, samples["concurrent"] ?? ""),
              let concurrentStdout = concurrentSample["stdout"] as? String,
              let concurrentFallback = concurrentSample["fallbackModel"] as? String,
              let concurrentKind = usage(concurrentSample),
              let piSample = named(piFixtures, samples["pi"] ?? ""),
              let piStdout = piSample["stdout"] as? String,
              let piKind = usage(piSample) else {
            fputs("FAIL: driver cannot find the append sample fixtures\n", stderr)
            return 2
        }
        let claudeEntries = try OneShotUsageLedger.parseClaudeJSON(claudeStdout, fallbackModel: claudeFallback, kind: claudeKind, now: now, idGenerator: nextID).entries
        let piEntries = try OneShotUsageLedger.parsePiJSONL(piStdout, fallbackModel: piSample["fallbackModel"] as? String, kind: piKind, now: now, idGenerator: nextID).entries
        guard let sample = claudeEntries.first, !piEntries.isEmpty else {
            fputs("FAIL: append sample fixtures produced no entries\n", stderr)
            return 2
        }

        let fresh = ledgerDirectory.appendingPathComponent("fresh.jsonl")
        _ = try? OneShotUsageLedger.append(claudeEntries, to: fresh)
        ok = emit(fileReport("fresh", fresh, extra: ["entries": claudeEntries.map(entryObject)])) && ok
        _ = try? OneShotUsageLedger.append(claudeEntries, to: fresh)
        ok = emit(fileReport("append_twice", fresh, extra: ["entries": claudeEntries.map(entryObject)])) && ok

        let zero = zeroEntry()
        let skip = ledgerDirectory.appendingPathComponent("skip.jsonl")
        _ = try? OneShotUsageLedger.append([zero, sample], to: skip)
        ok = emit(fileReport("skip_zero_token", skip, extra: ["keptId": sample.id, "skippedId": zero.id])) && ok

        let onlyZero = ledgerDirectory.appendingPathComponent("only-zero.jsonl")
        _ = try? OneShotUsageLedger.append([zero], to: onlyZero)
        ok = emit(fileReport("only_zero_token", onlyZero, extra: [:])) && ok

        // One single-row fixture per writer: __CONCURRENT_APPENDS__ appends must leave __CONCURRENT_APPENDS__ intact rows.
        let concurrent = try (0..<__CONCURRENT_APPENDS__).flatMap { _ in
            try OneShotUsageLedger.parseClaudeJSON(concurrentStdout, fallbackModel: concurrentFallback, kind: concurrentKind, now: now, idGenerator: nextID).entries
        }
        let concurrentURL = ledgerDirectory.appendingPathComponent("concurrent.jsonl")
        DispatchQueue.concurrentPerform(iterations: concurrent.count) { index in
            let row = concurrent[index]
            _ = try? OneShotUsageLedger.append([row], to: concurrentURL)
        }
        ok = emit(fileReport("concurrent", concurrentURL, extra: ["entries": concurrent.map(entryObject)])) && ok

        let leak = ledgerDirectory.appendingPathComponent("leak.jsonl")
        _ = try? OneShotUsageLedger.append(piEntries, to: leak)
        ok = emit(fileReport("no_leak", leak, extra: ["entries": piEntries.map(entryObject)])) && ok
        return ok ? 0 : 1
    }
}

do {
    exit(Int32(try Probe.run()))
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
'''


def fail_all(failures):
    for failure in failures:
        print(f'FAIL: {failure}', file=sys.stderr)
    raise SystemExit(1)


# ---------------------------------------------------------------- fixtures

def jsonl(*records, separator='\n'):
    lines = [record if isinstance(record, str) else json.dumps(record, ensure_ascii=False) for record in records]
    return separator.join(lines) + (separator if lines else '')


def codex_event(event, **fields):
    return dict(type=event, **fields)


def codex_usage(input_tokens, cached, output, reasoning=None, cache_write=None):
    usage = {'input_tokens': input_tokens, 'cached_input_tokens': cached}
    if cache_write is not None:
        usage['cache_write_input_tokens'] = cache_write
    usage['output_tokens'] = output
    if reasoning is not None:
        usage['reasoning_output_tokens'] = reasoning
    usage['total_tokens'] = input_tokens + output
    return usage


def claude_model_usage(input, output, cache_read, cache_creation, ephemeral_1h=None, ephemeral_5m=None):
    usage = {'inputTokens': input, 'outputTokens': output, 'cacheReadInputTokens': cache_read, 'cacheCreationInputTokens': cache_creation}
    if ephemeral_5m is not None:
        usage['cacheCreationEphemeral5mInputTokens'] = ephemeral_5m
    if ephemeral_1h is not None:
        usage['cacheCreationEphemeral1hInputTokens'] = ephemeral_1h
    usage['serviceTier'] = 'standard'
    usage['webSearchRequests'] = 0
    return usage


def claude_result(result='LGTM', subtype='success', is_error=False, usage=None, model_usage=None):
    payload = {
        'type': 'result', 'subtype': subtype, 'is_error': is_error, 'duration_ms': 2500, 'duration_api_ms': 2000,
        'num_turns': 1, 'result': result, 'session_id': 'fixture-session', 'total_cost_usd': 0.003,
        'permission_denials': [],
    }
    if usage is not None:
        payload['usage'] = usage
    if model_usage is not None:
        payload['modelUsage'] = model_usage
    return json.dumps(payload)


def pi_event(event, **fields):
    return dict(type=event, **fields)


def pi_usage(input=0, output=0, cache_read=0, cache_write=0, cache_write_1h=None, reasoning=None):
    usage = {'input': input, 'output': output, 'cacheRead': cache_read, 'cacheWrite': cache_write}
    if cache_write_1h is not None:
        usage['cacheWrite1h'] = cache_write_1h
    if reasoning is not None:
        usage['reasoning'] = reasoning
    usage['totalTokens'] = input + output + cache_read + cache_write
    usage['cost'] = {'input': 0.0, 'output': 0.0, 'cacheRead': 0.0, 'cacheWrite': 0.0, 'total': 0.0}
    return usage


def pi_assistant(text='Done', usage=None, stop='stop', model='fixture-model', provider='fixture-provider',
                 error=None, timestamp=1765777202000):
    message = {
        'role': 'assistant',
        'content': [{'type': 'text', 'text': text}] if text is not None else [],
        'api': 'messages',
        'usage': usage if usage is not None else pi_usage(),
        'stopReason': stop,
        'timestamp': timestamp,
    }
    if provider is not None:
        message['provider'] = provider
    if model is not None:
        message['model'] = model
    if error is not None:
        message['errorMessage'] = error
    return message


CODEX_MODEL = 'gpt-5.1-codex-fix'
CLAUDE_FALLBACK = 'claude-haiku-4-5-fallback'
PI_FALLBACK = 'fallback-model'
CODEX_TURN_FIRST = {'input': 150, 'cacheRead': 800, 'cacheWrite': 50, 'cacheWrite1h': 0, 'output': 200, 'reasoning': 100, 'totalTokens': 1300}
CODEX_TURN_SECOND = {'input': 300, 'cacheRead': 100, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 100, 'reasoning': 50, 'totalTokens': 550}
CLAUDE_HAIKU = {'model': 'claude-haiku-4-5', 'input': 100, 'cacheRead': 0, 'cacheWrite': 300, 'cacheWrite1h': 300, 'output': 50, 'reasoning': 0, 'totalTokens': 450}
CLAUDE_SONNET = {'model': 'claude-sonnet-4-5', 'input': 10, 'cacheRead': 1200, 'cacheWrite': 300, 'cacheWrite1h': 120, 'output': 400, 'reasoning': 0, 'totalTokens': 1910}
PI_REASONING_EVENT = {'input': 100, 'cacheRead': 1000, 'cacheWrite': 300, 'cacheWrite1h': 120, 'output': 300, 'reasoning': 200, 'totalTokens': 1900}
PI_STOP_SUMS = {'input': 50, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 100, 'reasoning': 20, 'totalTokens': 170}


def codex_fixtures():
    return [
        {'name': 'codex_single_turn', 'requestedModel': CODEX_MODEL, 'kind': 'title', 'stdout': jsonl(
            codex_event('thread.started', thread_id='thr_fixture'),
            codex_event('turn.started'),
            codex_event('item.started', item={'id': 'item_0', 'type': 'reasoning'}),
            codex_event('item.completed', item={'id': 'item_0', 'type': 'reasoning', 'text': 'Weighing the request'}),
            codex_event('item.completed', item={'id': 'item_1', 'type': 'command_execution', 'command': 'git diff',
                                                'aggregated_output': '', 'exit_code': 0, 'status': 'completed'}),
            codex_event('item.completed', item={'id': 'item_2', 'type': 'agent_message', 'text': 'Fix ledger row ordering'}),
            codex_event('turn.completed', usage=codex_usage(1000, 800, 300, reasoning=100, cache_write=50)),
        )},
        {'name': 'codex_two_turns', 'requestedModel': CODEX_MODEL, 'kind': 'commit', 'stdout': jsonl(
            codex_event('turn.started'),
            codex_event('item.completed', item={'id': 'item_0', 'type': 'agent_message', 'text': 'First'}),
            codex_event('turn.completed', usage=codex_usage(1000, 800, 300, reasoning=100, cache_write=50)),
            codex_event('turn.started'),
            codex_event('item.completed', item={'id': 'item_1', 'type': 'agent_message', 'text': 'Second'}),
            codex_event('turn.completed', usage=codex_usage(400, 100, 150, reasoning=50)),
        )},
        # Older Codex builds omit reasoning_output_tokens and cache_write_input_tokens.
        {'name': 'codex_older_without_reasoning', 'requestedModel': CODEX_MODEL, 'kind': 'title', 'stdout': jsonl(
            codex_event('turn.started'),
            codex_event('turn.completed', usage=codex_usage(1000, 800, 300)),
        )},
        {'name': 'codex_zero_tokens', 'requestedModel': CODEX_MODEL, 'kind': 'title', 'stdout': jsonl(
            codex_event('turn.started'),
            codex_event('turn.completed', usage=codex_usage(0, 0, 0, reasoning=0, cache_write=0)),
        )},
        {'name': 'codex_fallback_last_agent_message', 'requestedModel': CODEX_MODEL, 'kind': 'cue', 'stdout': jsonl(
            codex_event('agent_message', message='streamed delta'),
            codex_event('item.completed', item={'id': 'item_0', 'type': 'agent_message', 'text': 'First answer'}),
            codex_event('item.completed', item={'id': 'item_1', 'type': 'agent_message', 'text': 'Final answer'}),
            codex_event('item.completed', item={'id': 'item_2', 'type': 'reasoning', 'text': 'Trailing thought'}),
            codex_event('turn.completed', usage=codex_usage(400, 100, 150, reasoning=50)),
        )},
        {'name': 'codex_malformed_lines', 'requestedModel': CODEX_MODEL, 'kind': 'review', 'stdout': jsonl(
            'not json', '{', '', '[]', 'null',
            json.dumps(codex_event('turn.completed', usage=codex_usage(400, 100, 150, reasoning=50)), ensure_ascii=False),
        )},
        {'name': 'codex_empty_stdout', 'requestedModel': CODEX_MODEL, 'kind': 'review', 'stdout': ''},
    ]


def claude_fixtures():
    common = {'fallbackModel': CLAUDE_FALLBACK, 'kind': 'review'}
    return [
        dict(name='claude_two_models', **common, stdout=claude_result(
            result='LGTM',
            usage={'input_tokens': 10, 'cache_creation_input_tokens': 300, 'cache_read_input_tokens': 1200, 'output_tokens': 400,
                   'service_tier': 'standard', 'cache_creation': {'ephemeral_1h_input_tokens': 120, 'ephemeral_5m_input_tokens': 180}},
            # JSON order is deliberately reverse-alphabetical; rows must come out in a deterministic order.
            model_usage={
                'claude-sonnet-4-5': claude_model_usage(10, 400, 1200, 300, ephemeral_1h=120, ephemeral_5m=180),
                'claude-haiku-4-5': claude_model_usage(100, 50, 0, 300, ephemeral_1h=500, ephemeral_5m=0),
            },
        )),
        dict(name='claude_top_level_usage', **common, stdout=claude_result(
            result='Done',
            usage={'input_tokens': 7, 'cache_creation_input_tokens': 200, 'cache_read_input_tokens': 1000, 'output_tokens': 300,
                   'service_tier': 'standard', 'cache_creation': {'ephemeral_1h_input_tokens': 90, 'ephemeral_5m_input_tokens': 110}},
        )),
        dict(name='claude_is_error', **common, stdout=claude_result(
            result='Not logged in', is_error=True,
            usage={'input_tokens': 12, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0, 'output_tokens': 34},
        )),
        dict(name='claude_non_success_subtype', **common, stdout=claude_result(
            result='Reached the maximum number of turns', subtype='error_max_turns',
            usage={'input_tokens': 100, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0, 'output_tokens': 20},
        )),
        dict(name='claude_zero_tokens', **common, stdout=claude_result(
            result='ok',
            usage={'input_tokens': 0, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0, 'output_tokens': 0},
        )),
        # Real Claude CLI responses often omit per-model 1h cache breakdown while reporting it in top-level usage.
        dict(name='claude_model_usage_top_level_1h_single', **common, stdout=claude_result(
            result='Reviewed',
            usage={'input_tokens': 25, 'cache_creation_input_tokens': 300, 'cache_read_input_tokens': 500, 'output_tokens': 80,
                   'cache_creation': {'ephemeral_1h_input_tokens': 180, 'ephemeral_5m_input_tokens': 120}},
            model_usage={
                'claude-sonnet-4-5': claude_model_usage(25, 80, 500, 300),
            },
        )),
        dict(name='claude_model_usage_top_level_1h_ambiguous', **common, stdout=claude_result(
            result='Reviewed',
            usage={'input_tokens': 30, 'cache_creation_input_tokens': 600, 'cache_read_input_tokens': 0, 'output_tokens': 90,
                   'cache_creation': {'ephemeral_1h_input_tokens': 180, 'ephemeral_5m_input_tokens': 420}},
            model_usage={
                'claude-haiku-4-5': claude_model_usage(10, 40, 0, 300),
                'claude-sonnet-4-5': claude_model_usage(20, 50, 0, 300),
            },
        )),
        dict(name='claude_model_usage_top_level_1h_all_1h', **common, stdout=claude_result(
            result='Reviewed',
            usage={'input_tokens': 30, 'cache_creation_input_tokens': 500, 'cache_read_input_tokens': 0, 'output_tokens': 90,
                   'cache_creation': {'ephemeral_1h_input_tokens': 500, 'ephemeral_5m_input_tokens': 0}},
            model_usage={
                'claude-haiku-4-5': claude_model_usage(10, 40, 0, 200),
                'claude-sonnet-4-5': claude_model_usage(20, 50, 0, 300),
            },
        )),
    ]


def pi_fixtures():
    session = pi_event('session', version=3, id='fixture-session', timestamp='2026-12-15T07:00:00.000Z', cwd=SENTINEL_CWD)
    user = {'role': 'user', 'content': SENTINEL_PROMPT, 'timestamp': 1765777200000}
    first_usage = pi_usage(input=100, output=500, cache_read=1000, cache_write=300, cache_write_1h=120, reasoning=200)
    first = pi_assistant(text='Hello', usage=first_usage, stop='toolUse', model='claude-sonnet-4-5', provider='anthropic')
    tool = {'role': 'toolResult', 'toolCallId': 'call_1', 'toolName': 'bash', 'content': [{'type': 'text', 'text': 'ok'}],
            'usage': pi_usage(input=10, output=40, reasoning=10), 'nestedCalls': {'calls': [], 'complete': True},
            'isError': False, 'timestamp': 1765777203000}
    second = pi_assistant(text='Done', usage=pi_usage(input=50, output=100, cache_read=200, reasoning=0), stop='stop',
                          model='claude-sonnet-4-5', provider='anthropic', timestamp=1765777204000)
    compaction_usage = pi_usage(input=8000, output=300, reasoning=100)
    # message_update usage is a cumulative snapshot, and turn_end / agent_end replay the same messages: neither may add tokens.
    multi_event = [
        session,
        pi_event('model_change', provider='anthropic', model_id='claude-sonnet-4-5'),
        pi_event('agent_start'),
        pi_event('turn_start'),
        pi_event('message_start', message=user),
        pi_event('message_end', message=user),
        pi_event('message_start', message=pi_assistant(text=None, stop='pending', model='claude-sonnet-4-5', provider='anthropic')),
        pi_event('message_update', usage=first_usage,
                 assistantMessageEvent={'type': 'text_delta', 'contentIndex': 0, 'delta': 'Hello'}),
        pi_event('message_end', message=first),
        pi_event('tool_execution_start', toolCallId='call_1', toolName='bash', args={'command': 'ls'}),
        pi_event('tool_execution_end', toolCallId='call_1', toolName='bash',
                 result={'content': [{'type': 'text', 'text': 'ok'}], 'details': {}}, isError=False, durationMs=12),
        pi_event('message_start', message={key: value for key, value in tool.items() if key != 'usage'}),
        pi_event('message_end', message=tool),
        pi_event('message_end', message=second),
        pi_event('turn_end', message=second, toolResults=[tool]),
        pi_event('agent_end', messages=[first, tool, second], willRetry=False),
        pi_event('compaction_start', reason='threshold'),
        pi_event('compaction_end', reason='threshold', aborted=False, willRetry=False,
                 result={'summary': 'Earlier work', 'firstKeptEntryId': 'entry_1', 'tokensBefore': 50000,
                         'estimatedTokensAfter': 9000, 'usage': compaction_usage, 'details': {}}),
        pi_event('agent_settled', aborted=False),
    ]
    unicode_text = 'Line one\u2028Line two\u2029Paragraph'
    unicode_assistant = pi_assistant(text=unicode_text, usage=first_usage, stop='stop')
    unicode_separators = [
        session,
        pi_event('message_start', message=user),
        pi_event('message_end', message=user),
        pi_event('message_start', message=pi_assistant(text=None, stop='pending')),
        pi_event('message_update', usage=first_usage,
                 assistantMessageEvent={'type': 'text_delta', 'contentIndex': 0, 'delta': 'Line one\u2028'}),
        pi_event('message_update', usage=first_usage,
                 assistantMessageEvent={'type': 'text_end', 'contentIndex': 0, 'content': unicode_text}),
        pi_event('message_end', message=unicode_assistant),
        pi_event('agent_end', messages=[unicode_assistant], willRetry=False),
        pi_event('agent_settled', aborted=False),
    ]
    fixtures = [
        {'name': 'pi_multi_event', 'fallbackModel': PI_FALLBACK, 'kind': 'prediction', 'stdout': jsonl(*multi_event)},
        {'name': 'pi_output_subtracts_reasoning', 'fallbackModel': PI_FALLBACK, 'kind': 'cue', 'stdout': jsonl(
            session,
            pi_event('message_start', message=pi_assistant(text=None, stop='pending')),
            pi_event('message_end', message=pi_assistant(text='Done', usage=first_usage, stop='stop')),
            pi_event('agent_end', messages=[pi_assistant(text='Done', usage=first_usage, stop='stop')], willRetry=False),
        )},
        {'name': 'pi_without_reasoning', 'fallbackModel': PI_FALLBACK, 'kind': 'prediction', 'stdout': jsonl(
            session,
            pi_event('message_end', message=pi_assistant(text='Done', usage=pi_usage(input=10, output=50), stop='stop')),
        )},
        {'name': 'pi_unicode_separators', 'fallbackModel': PI_FALLBACK, 'kind': 'commit', 'stdout': jsonl(*unicode_separators, separator='\r\n')},
        {'name': 'pi_fallback_model', 'fallbackModel': PI_FALLBACK, 'kind': 'title', 'stdout': jsonl(
            session,
            pi_event('message_end', message=pi_assistant(text='Done', usage=pi_usage(input=30, output=40), stop='stop',
                                                         model=None, provider=None)),
        )},
        {'name': 'pi_zero_tokens', 'fallbackModel': PI_FALLBACK, 'kind': 'review', 'stdout': jsonl(
            session,
            pi_event('message_end', message=pi_assistant(text='Done', stop='stop')),
        )},
        {'name': 'pi_header_only', 'fallbackModel': PI_FALLBACK, 'kind': 'review', 'stdout': jsonl(
            session, pi_event('agent_start'), pi_event('agent_end', messages=[], willRetry=False),
        )},
    ]
    for stop in ('error', 'aborted', 'length'):
        usage = pi_usage(input=50, output=120, reasoning=20)
        message = pi_assistant(text='Partial', usage=usage, stop=stop, error='401 invalid api key' if stop == 'error' else None)
        fixtures.append({'name': f'pi_stop_{stop}', 'fallbackModel': PI_FALLBACK, 'kind': 'commit', 'stdout': jsonl(
            session,
            pi_event('message_start', message=pi_assistant(text=None, stop='pending')),
            pi_event('message_end', message=message),
            pi_event('agent_end', messages=[message], willRetry=False),
            pi_event('agent_settled', aborted=stop == 'aborted'),
        )})
    alias_usage = {
        'inputTokens': 110, 'outputTokens': 260, 'cacheReadTokens': 400, 'cacheWriteTokens': 150,
        'cacheWrite1hTokens': 90, 'reasoningTokens': 60, 'totalTokens': 920,
    }
    fixtures.append({'name': 'pi_token_key_aliases', 'fallbackModel': PI_FALLBACK, 'kind': 'review', 'stdout': jsonl(
        session,
        pi_event('message_end', message=pi_assistant(text='Alias OK', usage=alias_usage, model='alias-model')),
    )})
    return fixtures


# ------------------------------------------------- TextGeneration source inspection

def function_body(source, marker, relative, failures):
    count = source.count(marker)
    if count != 1:
        failures.append(f'{relative}: starting marker {marker!r} found {count} times, expected 1')
        return None
    start = source.index(marker)
    next_function = NEXT_FUNCTION.search(source, start + len(marker))
    end = next_function.start() if next_function else len(source)
    return source[start:end]


def switch_branches(body):
    """Map each engine to its `case .engine` branch text inside the function's `switch engine`."""
    matches = list(ENGINE_CASE.finditer(body))
    branches = {}
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(body)
        tail = body[match.start():end]
        cut = SWITCH_CATCH.search(tail)
        branches.setdefault(match.group(1), []).append(tail[:cut.start()] if cut else tail)
    return branches


def missing_literals(branch, literals):
    compact = WHITESPACE.sub('', branch)
    return [literal for literal in literals if WHITESPACE.sub('', literal) not in compact]


def check_text_generation(source, relative):
    failures = []
    for name, marker in FUNCTION_MARKERS:
        body = function_body(source, marker, relative, failures)
        if body is None:
            continue
        branches = switch_branches(body)
        for engine, literals in REQUIRED_BRANCH_LITERALS:
            found = branches.get(engine, [])
            if len(found) != 1:
                failures.append(f'{relative}: {name} has case .{engine} {len(found)} times, expected 1')
                continue
            missing = missing_literals(found[0], literals)
            if missing:
                failures.append(f'{relative}: {name} .{engine} branch is missing {missing}')
        for engine in UNRECORDED_ENGINES:
            found = branches.get(engine, [])
            if len(found) == 1 and LEDGER_REFERENCE in found[0]:
                failures.append(f'{relative}: {name} .{engine} branch must not reference {LEDGER_REFERENCE}')
    return failures


def source_inspection_negative_controls():
    """Branch extraction must still reject text-output arguments, keep the two --no-session flags apart and
    attribute a ledger call to the right branch (never to Antigravity through the trailing catch)."""
    failures = []
    sample = (
        '    static func review(_ prompt: String) async -> Result<String, ReviewFailure> {\n'
        '        do {\n'
        '            switch engine {\n'
        '            case .claude:\n'
        '                var arguments = ["-p", "--output-format", "json"]\n'
        '            case .codex:\n'
        '                var arguments = ["exec", "--json"]\n'
        '            case .grok(let executable, let environment, let model, let effort):\n'
        '                _ = OneShotUsageLedger.append([], to: url)\n'
        '            case .pi:\n'
        '                var arguments = ["-p",\n'
        '                                 "--no-session", "--mode", "json"]\n'
        '                let _ = Shell.run(onCancellation: { _ in })\n'
        '            case .antigravity:\n'
        '                return .failure(.launchFailed)\n'
        '            }\n'
        '        } catch is CancellationError {\n'
        '            return .failure(.cancelled)\n'
        '        } catch {\n'
        '            _ = OneShotUsageLedger.append([], to: url)\n'
        '            return .failure(.launchFailed)\n'
        '        }\n'
        '    }\n'
    )
    produced = check_text_generation(sample, 'sample.swift')
    joined = '\n'.join(produced)
    if '.grok branch must not reference OneShotUsageLedger' not in joined:
        failures.append('negative control: branch extraction no longer attributes a Grok-branch ledger call to Grok')
    if 'antigravity' in joined:
        failures.append(f'negative control: Antigravity was flagged although only the trailing catch touches the ledger: {produced!r}')
    if 'review .claude branch is missing' not in joined or 'review .codex branch is missing' not in joined:
        failures.append('negative control: missing --no-session-persistence / --ephemeral ordering was not reported')
    if 'review .pi branch is missing' in joined:
        failures.append('negative control: a correctly split Pi --mode json argument pair was reported missing')
    if not missing_literals('case .claude:\n    ["--output-format", "text", "--no-session-persistence"]', ('"--output-format", "json"',)):
        failures.append('negative control: literal search no longer rejects "--output-format", "text"')
    if not missing_literals('case .claude:\n    ["--no-session-persistence"]', ('"--no-session"',)):
        failures.append('negative control: --no-session-persistence must not satisfy the Pi --no-session flag')
    return failures


# ------------------------------------------------------- OneShotUsageEntry shape

def entry_struct_facts(source, failures):
    """Property declarations (keyword, name, has default) in declaration order, plus whether an explicit init exists."""
    fallback = [('let', name, False) for name in ENTRY_FIELDS]
    match = STRUCT_DECLARATION.search(source)
    if match is None:
        failures.append(f'{RELATIVE_LEDGER}: struct OneShotUsageEntry is missing')
        return fallback, False
    properties, custom_init, depth = [], False, 1
    for line in source[match.end():].splitlines():
        stripped = line.split('//', 1)[0]
        if depth == 1:
            if INIT_DECLARATION.match(stripped):
                custom_init = True
            property_match = PROPERTY_LINE.match(stripped)
            if property_match and '{' not in stripped:
                properties.append((property_match.group(1), property_match.group(2), '=' in stripped))
        depth += stripped.count('{') - stripped.count('}')
        if depth <= 0:
            break
    return (properties or fallback), custom_init


def zero_entry_expression(source, failures):
    properties, custom_init = entry_struct_facts(source, failures)
    if custom_init:
        failures.append(f'{RELATIVE_LEDGER}: OneShotUsageEntry declares its own init; update INIT_VALUES and the driver zero-entry construction')
        return 'OneShotUsageEntry()'
    unknown = [name for _, name, _ in properties if name not in INIT_VALUES]
    if unknown:
        failures.append(f'{RELATIVE_LEDGER}: OneShotUsageEntry gained {unknown}; extend one_shot_usage_checks INIT_VALUES')
    # A `let` with an initial value is not a memberwise-init parameter.
    arguments = [
        f'{name}: {INIT_VALUES[name]}'
        for keyword, name, has_default in properties
        if name in INIT_VALUES and not (keyword == 'let' and has_default)
    ]
    return 'OneShotUsageEntry(' + ', '.join(arguments) + ')'


# --------------------------------------------------------------- result checks

def check_entries(failures, label, entries, kind, source, models=(), model_contains=(), count=None, sums=None,
                  per_entry=None, reasoning_known=None):
    if not isinstance(entries, list):
        failures.append(f'{label}: driver reported no entry list')
        return
    if count is not None and len(entries) != count:
        failures.append(f'{label}: returned {len(entries)} entries, expected {count}')
    seen = set()
    for index, entry in enumerate(entries):
        tag = f'{label}[{index}]'
        missing = [name for name in ENTRY_FIELDS if name not in entry]
        if missing:
            failures.append(f'{tag}: driver report lacks {missing}')
            continue
        if entry['schemaVersion'] < 1:
            failures.append(f'{tag}: schemaVersion {entry["schemaVersion"]} must be at least 1')
        if not entry['id'] or entry['id'] in seen:
            failures.append(f'{tag}: id {entry["id"]!r} is empty or duplicated')
        seen.add(entry['id'])
        if entry['timestamp'] != NOW_ISO:
            failures.append(f'{tag}: timestamp {entry["timestamp"]!r} must come from the injected clock {NOW_ISO!r}')
        if source not in str(entry['source']).lower():
            failures.append(f'{tag}: source {entry["source"]!r} must name {source}')
        if entry['kind'] != kind:
            failures.append(f'{tag}: kind {entry["kind"]!r}, expected {kind!r}')
        if not entry['model'] or not (entry['model'] in models or any(part in entry['model'] for part in model_contains)):
            failures.append(f'{tag}: model {entry["model"]!r} does not match {sorted(models) + sorted(model_contains)}')
        total = sum(entry[name] for name in TOTAL_BUCKETS)
        if entry['totalTokens'] != total:
            failures.append(f'{tag}: totalTokens {entry["totalTokens"]} != disjoint bucket sum {total}')
        if entry['cacheWrite1h'] > entry['cacheWrite']:
            failures.append(f'{tag}: cacheWrite1h {entry["cacheWrite1h"]} exceeds cacheWrite {entry["cacheWrite"]}')
        if reasoning_known is not None and entry['reasoningKnown'] != reasoning_known:
            failures.append(f'{tag}: reasoningKnown {entry["reasoningKnown"]}, expected {reasoning_known}')
        if per_entry is not None and index < len(per_entry):
            for name, value in per_entry[index].items():
                if entry[name] != value:
                    failures.append(f'{tag}: {name} {entry[name]}, expected {value}')
    if per_entry is not None and len(per_entry) != len(entries):
        failures.append(f'{label}: returned {len(entries)} entries, expected {len(per_entry)}')
    if sums is not None:
        for name, value in sums.items():
            actual = sum(entry[name] for entry in entries if name in entry)
            if actual != value:
                failures.append(f'{label}: summed {name} {actual}, expected {value}')


def check_field(failures, label, report, field, expected):
    if report.get(field) != expected:
        failures.append(f'{label}: {field} {report.get(field)!r}, expected {expected!r}')


def check_text_contains(failures, label, report, parts):
    text = report.get('text')
    if not isinstance(text, str):
        failures.append(f'{label}: text {text!r} must be a string')
        return
    for part in parts:
        if part not in text:
            failures.append(f'{label}: text {text!r} lacks {part!r}')
    if SENTINEL_PROMPT in text:
        failures.append(f'{label}: text echoes the prompt sentinel')


def verify_parse_reports(failures, reports):
    def result(parser, name):
        report = reports.get((parser, name))
        if report is None:
            failures.append(f'{parser} {name}: driver produced no report')
            return None
        if 'driverError' in report:
            failures.append(f'{parser} {name}: driver error: {report["driverError"]}')
            return None
        return report

    single = result('codex', 'codex_single_turn')
    if single is not None:
        check_entries(failures, 'codex_single_turn', single.get('entries'), 'title', 'codex', models=(CODEX_MODEL,), count=1,
                      reasoning_known=True, per_entry=[CODEX_TURN_FIRST])
        check_field(failures, 'codex_single_turn', single, 'fallbackText', 'Fix ledger row ordering')
    two = result('codex', 'codex_two_turns')
    if two is not None:
        entries = two.get('entries')
        check_entries(failures, 'codex_two_turns', entries, 'commit', 'codex', models=(CODEX_MODEL,), reasoning_known=True,
                      sums={name: CODEX_TURN_FIRST[name] + CODEX_TURN_SECOND[name] for name in (*BUCKETS, 'totalTokens')})
        if isinstance(entries, list) and len(entries) == 2:
            check_entries(failures, 'codex_two_turns', entries, 'commit', 'codex', models=(CODEX_MODEL,),
                          per_entry=[CODEX_TURN_FIRST, CODEX_TURN_SECOND])
        elif isinstance(entries, list) and len(entries) != 1:
            failures.append(f'codex_two_turns: returned {len(entries)} entries, expected one summed row or one row per turn')
        check_field(failures, 'codex_two_turns', two, 'fallbackText', 'Second')
    older = result('codex', 'codex_older_without_reasoning')
    if older is not None:
        check_entries(failures, 'codex_older_without_reasoning', older.get('entries'), 'title', 'codex', models=(CODEX_MODEL,),
                      count=1, reasoning_known=False,
                      per_entry=[{'input': 200, 'cacheRead': 800, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 300, 'reasoning': 0, 'totalTokens': 1300}])
        check_field(failures, 'codex_older_without_reasoning', older, 'fallbackText', None)
    zero = result('codex', 'codex_zero_tokens')
    if zero is not None:
        check_entries(failures, 'codex_zero_tokens', zero.get('entries'), 'title', 'codex', count=0)
        check_field(failures, 'codex_zero_tokens', zero, 'fallbackText', None)
    fallback = result('codex', 'codex_fallback_last_agent_message')
    if fallback is not None:
        check_entries(failures, 'codex_fallback_last_agent_message', fallback.get('entries'), 'cue', 'codex', models=(CODEX_MODEL,),
                      count=1, per_entry=[CODEX_TURN_SECOND])
        check_field(failures, 'codex_fallback_last_agent_message', fallback, 'fallbackText', 'Final answer')
    malformed = result('codex', 'codex_malformed_lines')
    if malformed is not None:
        check_entries(failures, 'codex_malformed_lines', malformed.get('entries'), 'review', 'codex', models=(CODEX_MODEL,), count=1,
                      per_entry=[CODEX_TURN_SECOND])
        check_field(failures, 'codex_malformed_lines', malformed, 'fallbackText', None)
    empty = result('codex', 'codex_empty_stdout')
    if empty is not None:
        check_entries(failures, 'codex_empty_stdout', empty.get('entries'), 'review', 'codex', count=0)
        check_field(failures, 'codex_empty_stdout', empty, 'fallbackText', None)

    two_models = result('claude', 'claude_two_models')
    if two_models is not None:
        check_entries(failures, 'claude_two_models', two_models.get('entries'), 'review', 'claude', count=2, reasoning_known=False,
                      models=(CLAUDE_HAIKU['model'], CLAUDE_SONNET['model']), per_entry=[CLAUDE_HAIKU, CLAUDE_SONNET])
        check_field(failures, 'claude_two_models', two_models, 'text', 'LGTM')
        check_field(failures, 'claude_two_models', two_models, 'isError', False)
        check_field(failures, 'claude_two_models', two_models, 'errorMessage', None)
    top_level = result('claude', 'claude_top_level_usage')
    if top_level is not None:
        check_entries(failures, 'claude_top_level_usage', top_level.get('entries'), 'review', 'claude', models=(CLAUDE_FALLBACK,),
                      count=1, reasoning_known=False,
                      per_entry=[{'input': 7, 'cacheRead': 1000, 'cacheWrite': 200, 'cacheWrite1h': 90, 'output': 300, 'reasoning': 0, 'totalTokens': 1507}])
        check_field(failures, 'claude_top_level_usage', top_level, 'text', 'Done')
        check_field(failures, 'claude_top_level_usage', top_level, 'isError', False)
    is_error = result('claude', 'claude_is_error')
    if is_error is not None:
        check_field(failures, 'claude_is_error', is_error, 'isError', True)
        if not is_error.get('errorMessage'):
            failures.append(f'claude_is_error: errorMessage {is_error.get("errorMessage")!r} must describe the failure')
        check_entries(failures, 'claude_is_error', is_error.get('entries'), 'review', 'claude', models=(CLAUDE_FALLBACK,), count=1,
                      sums={'input': 12, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 34, 'reasoning': 0, 'totalTokens': 46})
    subtype = result('claude', 'claude_non_success_subtype')
    if subtype is not None:
        check_field(failures, 'claude_non_success_subtype', subtype, 'isError', True)
    claude_zero = result('claude', 'claude_zero_tokens')
    if claude_zero is not None:
        check_entries(failures, 'claude_zero_tokens', claude_zero.get('entries'), 'review', 'claude', count=0)
        check_field(failures, 'claude_zero_tokens', claude_zero, 'isError', False)
        check_field(failures, 'claude_zero_tokens', claude_zero, 'text', 'ok')
    claude_top1h_single = result('claude', 'claude_model_usage_top_level_1h_single')
    if claude_top1h_single is not None:
        check_entries(failures, 'claude_model_usage_top_level_1h_single', claude_top1h_single.get('entries'), 'review', 'claude',
                      models=('claude-sonnet-4-5',), count=1, reasoning_known=False,
                      per_entry=[{'model': 'claude-sonnet-4-5', 'input': 25, 'cacheRead': 500, 'cacheWrite': 300,
                                  'cacheWrite1h': 180, 'output': 80, 'reasoning': 0, 'totalTokens': 905}])
    claude_top1h_ambig = result('claude', 'claude_model_usage_top_level_1h_ambiguous')
    if claude_top1h_ambig is not None:
        check_entries(failures, 'claude_model_usage_top_level_1h_ambiguous', claude_top1h_ambig.get('entries'), 'review', 'claude',
                      models=('claude-haiku-4-5', 'claude-sonnet-4-5'), count=2, reasoning_known=False,
                      per_entry=[
                          {'model': 'claude-haiku-4-5', 'input': 10, 'cacheRead': 0, 'cacheWrite': 300, 'cacheWrite1h': 0, 'output': 40, 'reasoning': 0, 'totalTokens': 350},
                          {'model': 'claude-sonnet-4-5', 'input': 20, 'cacheRead': 0, 'cacheWrite': 300, 'cacheWrite1h': 0, 'output': 50, 'reasoning': 0, 'totalTokens': 370},
                      ])
    claude_top1h_all = result('claude', 'claude_model_usage_top_level_1h_all_1h')
    if claude_top1h_all is not None:
        check_entries(failures, 'claude_model_usage_top_level_1h_all_1h', claude_top1h_all.get('entries'), 'review', 'claude',
                      models=('claude-haiku-4-5', 'claude-sonnet-4-5'), count=2, reasoning_known=False,
                      per_entry=[
                          {'model': 'claude-haiku-4-5', 'input': 10, 'cacheRead': 0, 'cacheWrite': 200, 'cacheWrite1h': 200, 'output': 40, 'reasoning': 0, 'totalTokens': 250},
                          {'model': 'claude-sonnet-4-5', 'input': 20, 'cacheRead': 0, 'cacheWrite': 300, 'cacheWrite1h': 300, 'output': 50, 'reasoning': 0, 'totalTokens': 370},
                      ])

    multi = result('pi', 'pi_multi_event')
    if multi is not None:
        check_entries(failures, 'pi_multi_event', multi.get('entries'), 'prediction', 'pi', models=(PI_FALLBACK,),
                      model_contains=('claude-sonnet-4-5',), reasoning_known=True,
                      sums={'input': 8160, 'cacheRead': 1200, 'cacheWrite': 300, 'cacheWrite1h': 120, 'output': 630, 'reasoning': 310, 'totalTokens': 10600})
        check_text_contains(failures, 'pi_multi_event', multi, ('Done',))
        check_field(failures, 'pi_multi_event', multi, 'terminalFailure', None)
    subtracts = result('pi', 'pi_output_subtracts_reasoning')
    if subtracts is not None:
        check_entries(failures, 'pi_output_subtracts_reasoning', subtracts.get('entries'), 'cue', 'pi', model_contains=('fixture-model',),
                      count=1, reasoning_known=True, per_entry=[PI_REASONING_EVENT])
        check_text_contains(failures, 'pi_output_subtracts_reasoning', subtracts, ('Done',))
        check_field(failures, 'pi_output_subtracts_reasoning', subtracts, 'terminalFailure', None)
    without = result('pi', 'pi_without_reasoning')
    if without is not None:
        check_entries(failures, 'pi_without_reasoning', without.get('entries'), 'prediction', 'pi', model_contains=('fixture-model',),
                      count=1, reasoning_known=False,
                      per_entry=[{'input': 10, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 50, 'reasoning': 0, 'totalTokens': 60}])
    unicode_report = result('pi', 'pi_unicode_separators')
    if unicode_report is not None:
        check_entries(failures, 'pi_unicode_separators', unicode_report.get('entries'), 'commit', 'pi', model_contains=('fixture-model',),
                      count=1, reasoning_known=True, per_entry=[PI_REASONING_EVENT])
        check_text_contains(failures, 'pi_unicode_separators', unicode_report, ('\u2028', '\u2029', 'Line one', 'Paragraph'))
        check_field(failures, 'pi_unicode_separators', unicode_report, 'terminalFailure', None)
    pi_fallback = result('pi', 'pi_fallback_model')
    if pi_fallback is not None:
        check_entries(failures, 'pi_fallback_model', pi_fallback.get('entries'), 'title', 'pi', models=(PI_FALLBACK,), count=1,
                      per_entry=[{'input': 30, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 0, 'output': 40, 'reasoning': 0, 'totalTokens': 70}])
    pi_zero = result('pi', 'pi_zero_tokens')
    if pi_zero is not None:
        check_entries(failures, 'pi_zero_tokens', pi_zero.get('entries'), 'review', 'pi', count=0)
        check_field(failures, 'pi_zero_tokens', pi_zero, 'terminalFailure', None)
    header_only = result('pi', 'pi_header_only')
    if header_only is not None:
        check_entries(failures, 'pi_header_only', header_only.get('entries'), 'review', 'pi', count=0)
        if header_only.get('text'):
            failures.append(f'pi_header_only: text {header_only.get("text")!r} must be empty without an assistant message')
        check_field(failures, 'pi_header_only', header_only, 'terminalFailure', None)
    for stop in ('error', 'aborted', 'length'):
        stopped = result('pi', f'pi_stop_{stop}')
        if stopped is None:
            continue
        if not stopped.get('terminalFailure'):
            failures.append(f'pi_stop_{stop}: terminalFailure {stopped.get("terminalFailure")!r} must report stopReason {stop!r}')
        check_entries(failures, f'pi_stop_{stop}', stopped.get('entries'), 'commit', 'pi', model_contains=('fixture-model',),
                      reasoning_known=True, sums=PI_STOP_SUMS)
    alias_report = result('pi', 'pi_token_key_aliases')
    if alias_report is not None:
        check_entries(failures, 'pi_token_key_aliases', alias_report.get('entries'), 'review', 'pi',
                      models=('alias-model',), count=1, reasoning_known=True,
                      per_entry=[{'input': 110, 'cacheRead': 400, 'cacheWrite': 150, 'cacheWrite1h': 90,
                                  'output': 200, 'reasoning': 60, 'totalTokens': 920}])
        check_text_contains(failures, 'pi_token_key_aliases', alias_report, ('Alias OK',))
        check_field(failures, 'pi_token_key_aliases', alias_report, 'terminalFailure', None)


def ledger_lines(failures, label, report, key_count):
    raw = report.get('raw', '')
    lines = raw.split('\n')
    if lines and lines[-1] == '':
        lines.pop()
    rows = []
    for index, line in enumerate(lines):
        if not line.strip():
            failures.append(f'{label}: row {index} is empty')
            continue
        try:
            row = json.loads(line)
        except ValueError as error:
            failures.append(f'{label}: row {index} is not intact JSON ({error}): {line[:160]!r}')
            continue
        if not isinstance(row, dict):
            failures.append(f'{label}: row {index} is {type(row).__name__}, expected a JSON object')
            continue
        if len(row) != key_count:
            failures.append(f'{label}: row {index} has {len(row)} keys, expected {key_count} entry properties')
        leaks = [key for key in row if any(marker in key.lower() for marker in LEAK_KEY_MARKERS)]
        if leaks:
            failures.append(f'{label}: row {index} leaks fields {leaks}')
        for key, value in row.items():
            if isinstance(value, str) and (SENTINEL_PROMPT in value or SENTINEL_CWD in value):
                failures.append(f'{label}: row {index} {key} carries prompt or path text')
        rows.append(row)
    return rows, raw


def string_values(rows):
    values = set()
    for row in rows:
        values.update(value for value in row.values() if isinstance(value, str))
    return values


def check_mode(failures, label, report):
    mode = report.get('mode')
    if isinstance(mode, int) and mode & 0o777 == 0o600:
        return
    shown = oct(mode) if isinstance(mode, int) else repr(mode)
    failures.append(f'{label}: POSIX mode {shown}, expected 0o600')


def verify_append_reports(failures, reports, key_count):
    def report(name):
        found = reports.get(name)
        if found is None:
            failures.append(f'append {name}: driver produced no report')
        return found

    fresh = report('fresh')
    if fresh is not None:
        rows, _ = ledger_lines(failures, 'fresh', fresh, key_count)
        expected = fresh.get('entries') or []
        if not expected:
            failures.append('fresh: driver had no sample entries')
        if len(rows) != len(expected):
            failures.append(f'fresh: wrote {len(rows)} rows, expected {len(expected)}')
        check_mode(failures, 'fresh', fresh)
    twice = report('append_twice')
    if twice is not None and fresh is not None:
        rows, raw = ledger_lines(failures, 'append_twice', twice, key_count)
        expected = twice.get('entries') or []
        if len(rows) != 2 * len(expected):
            failures.append(f'append_twice: wrote {len(rows)} rows, expected {2 * len(expected)}')
        if not raw.startswith(fresh.get('raw', '\0')):
            failures.append('append_twice: appending again rewrote or reordered the existing rows')
    skip = report('skip_zero_token')
    if skip is not None:
        rows, raw = ledger_lines(failures, 'skip_zero_token', skip, key_count)
        if len(rows) != 1:
            failures.append(f'skip_zero_token: wrote {len(rows)} rows, expected 1 (zero-token rows are skipped)')
        if skip.get('skippedId') and skip['skippedId'] in raw:
            failures.append('skip_zero_token: the zero-token row reached the ledger')
        if skip.get('keptId') and skip['keptId'] not in string_values(rows):
            failures.append('skip_zero_token: the counted row is missing')
    only_zero = report('only_zero_token')
    if only_zero is not None:
        if only_zero.get('exists') and only_zero.get('raw'):
            failures.append(f'only_zero_token: a ledger with only zero-token rows must stay empty: {only_zero.get("raw")!r}')
    concurrent = report('concurrent')
    if concurrent is not None:
        rows, _ = ledger_lines(failures, 'concurrent', concurrent, key_count)
        expected = concurrent.get('entries') or []
        if len(expected) != CONCURRENT_APPENDS:
            failures.append(f'concurrent: driver prepared {len(expected)} entries, expected {CONCURRENT_APPENDS} single-row writers')
        if len(rows) != len(expected):
            failures.append(f'concurrent: wrote {len(rows)} intact rows, expected {len(expected)}')
        expected_ids = {entry['id'] for entry in expected if isinstance(entry, dict) and 'id' in entry}
        missing = sorted(expected_ids - string_values(rows))
        if missing:
            failures.append(f'concurrent: rows for ids {missing} were lost or interleaved')
        off = sum(1 for row in rows if len(set(value for value in row.values() if isinstance(value, str)) & expected_ids) != 1)
        if off:
            failures.append(f'concurrent: {off} rows do not carry exactly one prepared id')
        check_mode(failures, 'concurrent', concurrent)
    leak = report('no_leak')
    if leak is not None:
        rows, raw = ledger_lines(failures, 'no_leak', leak, key_count)
        expected = leak.get('entries') or []
        if len(rows) != len(expected) or not rows:
            failures.append(f'no_leak: wrote {len(rows)} rows, expected {len(expected)}')
        for sentinel in (SENTINEL_PROMPT, SENTINEL_CWD):
            if sentinel in raw:
                failures.append(f'no_leak: ledger content contains {sentinel!r}')


# ------------------------------------------------------------------- driver

def compile_and_run(directory, sources, probe_arguments, failures):
    binary = directory / 'probe'
    try:
        compiled = subprocess.run(
            ['xcrun', 'swiftc', '-swift-version', '5', '-module-cache-path', str(directory / 'module-cache'),
             *(str(source) for source in sources), '-o', str(binary)],
            capture_output=True, text=True, timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        failures.append(f'xcrun swiftc did not finish: {error}')
        return None
    if compiled.returncode != 0:
        detail = (compiled.stderr or compiled.stdout).strip()
        failures.append(
            f'xcrun swiftc exited {compiled.returncode} (if OneShotUsageLedger.swift gained Core or app dependencies, '
            f'compile the real source or a stub next to STORAGE_PATHS_STUB):\n{detail}'
        )
        return None
    try:
        ran = subprocess.run(
            [str(binary), *probe_arguments], cwd=directory,
            env={'PATH': os.environ.get('PATH', '/usr/bin:/bin'), 'HOME': str(directory), 'TMPDIR': str(directory)},
            capture_output=True, text=True, timeout=45,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        failures.append(f'probe run did not finish: {error}')
        return None
    if ran.returncode != 0:
        detail = (ran.stderr or ran.stdout).strip()
        failures.append(f'probe exited {ran.returncode}:\n{detail[:4000]}')
        return None
    return ran.stdout


def parse_reports(stdout, failures):
    reports = {}
    for number, line in enumerate(stdout.split('\n'), start=1):
        if not line:
            continue
        if not line.strip():
            continue
        try:
            report = json.loads(line)
        except ValueError as error:
            failures.append(f'probe output line {number} is not JSON ({error}): {line[:160]!r}')
            continue
        if not isinstance(report, dict):
            failures.append(f'probe output line {number} is not a report object: {line[:160]!r}')
            continue
        if 'append' in report:
            reports[report['append']] = report
        else:
            reports[(report.get('parser'), report.get('fixture'))] = report
    return reports


def run_shell_cancellation_check(directory, ledger_copy, stub, failures):
    if not SHELL_SOURCE.is_file():
        failures.append('Tivano/Core/Support/Shell.swift is missing')
        return
    cancel_dir = directory / 'shell-cancel'
    cancel_dir.mkdir(exist_ok=True)
    cancel_stub = cancel_dir / 'ShellCancelStub.swift'
    cancel_driver = cancel_dir / 'ShellCancelProbe.swift'
    payload_file = cancel_dir / 'payload.jsonl'
    binary = cancel_dir / 'cancel-probe'
    cancel_stub.write_text(SHELL_CANCEL_STUB, encoding='utf-8')
    cancel_driver.write_text(SHELL_CANCEL_DRIVER, encoding='utf-8')
    payload = jsonl(
        pi_event('message_end', message=pi_assistant(
            text='Mid-review note',
            usage=pi_usage(input=120, output=80, reasoning=20),
            stop='toolUse',
            model='cancel-model',
        )),
    )
    payload_file.write_text(payload, encoding='utf-8')
    try:
        compiled = subprocess.run(
            ['xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library',
             '-module-cache-path', str(directory / 'module-cache'),
             str(stub), str(cancel_stub), str(SHELL_SOURCE), str(ledger_copy), str(cancel_driver),
             '-o', str(binary)],
            capture_output=True, text=True, timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        failures.append(f'shell cancel check swiftc did not finish: {error}')
        return
    if compiled.returncode != 0:
        detail = (compiled.stderr or compiled.stdout).strip()
        failures.append(f'shell cancel check swiftc exited {compiled.returncode}:\n{detail[:4000]}')
        return
    try:
        ran = subprocess.run(
            [str(binary), str(cancel_dir), str(payload_file)],
            cwd=cancel_dir,
            env={'PATH': os.environ.get('PATH', '/usr/bin:/bin'), 'HOME': str(cancel_dir), 'TMPDIR': str(cancel_dir)},
            capture_output=True, text=True, timeout=20,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        failures.append(f'shell cancel probe did not finish: {error}')
        return
    if ran.returncode != 0:
        detail = (ran.stderr or ran.stdout).strip()
        failures.append(f'shell cancel probe exited {ran.returncode}:\n{detail[:4000]}')
        return
    lines = [line for line in ran.stdout.split('\n') if line.strip()]
    if len(lines) != 1:
        failures.append(f'shell cancel probe wrote {len(lines)} rows, expected 1: {ran.stdout!r}')
        return
    try:
        row = json.loads(lines[0])
    except ValueError as error:
        failures.append(f'shell cancel probe row is not valid JSON ({error}): {lines[0]!r}')
        return
    expected = {'source': 'pi', 'model': 'cancel-model', 'kind': 'review',
                'input': 120, 'cacheRead': 0, 'cacheWrite': 0, 'cacheWrite1h': 0,
                'output': 60, 'reasoning': 20, 'reasoningKnown': True}
    for key, value in expected.items():
        if row.get(key) != value:
            failures.append(f'shell cancel probe row[{key!r}] = {row.get(key)!r}, expected {value!r}')


def main():
    started = time.monotonic()
    if sys.flags.optimize:
        raise SystemExit('run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled')
    failures = []
    ledger_source = None
    if LEDGER.is_file():
        ledger_source = LEDGER.read_text(encoding='utf-8')
    else:
        failures.append(f'{RELATIVE_LEDGER} is missing')
    if not TEXT_GENERATION.is_file():
        failures.append(f'{RELATIVE_TEXT_GENERATION} is missing')
    else:
        failures.extend(check_text_generation(TEXT_GENERATION.read_text(encoding='utf-8'), RELATIVE_TEXT_GENERATION))
    failures.extend(source_inspection_negative_controls())
    if ledger_source is None:
        fail_all(failures)

    zero_entry = zero_entry_expression(ledger_source, failures)
    properties, _ = entry_struct_facts(ledger_source, failures)
    key_count = len({name for _, name, _ in properties})
    codex, claude, pi = codex_fixtures(), claude_fixtures(), pi_fixtures()
    fixtures = {
        'codex': codex, 'claude': claude, 'pi': pi,
        'appendSamples': {'claude': 'claude_two_models', 'concurrent': 'claude_top_level_usage', 'pi': 'pi_multi_event'},
    }

    with tempfile.TemporaryDirectory(prefix='tivano-one-shot-usage-') as temp:
        directory = Path(temp)
        driver = directory / 'main.swift'
        stub = directory / 'StoragePathsStub.swift'
        ledger_copy = directory / 'OneShotUsageLedger.swift'
        fixture_file = directory / 'fixtures.json'
        driver.write_text(
            DRIVER.replace('__ZERO_ENTRY__', zero_entry).replace('__CONCURRENT_APPENDS__', str(CONCURRENT_APPENDS)),
            encoding='utf-8',
        )
        stub.write_text(STORAGE_PATHS_STUB, encoding='utf-8')
        ledger_copy.write_text(ledger_source, encoding='utf-8')
        fixture_file.write_text(json.dumps(fixtures), encoding='utf-8')
        stdout = compile_and_run(directory, [stub, ledger_copy, driver], [str(fixture_file), str(directory)], failures)
        reports = parse_reports(stdout, failures) if stdout is not None else {}
        run_shell_cancellation_check(directory, ledger_copy, stub, failures)
    if stdout is not None:
        verify_parse_reports(failures, reports)
        verify_append_reports(failures, reports, key_count)
    if failures:
        fail_all(failures)
    elapsed = time.monotonic() - started
    print(
        'PASS: OneShotUsageLedger folds Codex, Claude and Pi one-shot output into disjoint token buckets '
        f'({len(codex)} Codex, {len(claude)} Claude and {len(pi)} Pi fixtures: turn and event summation, reasoning split, '
        'ephemeral-1h clamp, sorted model rows, LF-only framing, terminal stop reasons) and appends a 0o600 JSONL ledger '
        f'that skips zero-token rows, leaks nothing and stays intact under {CONCURRENT_APPENDS} concurrent writers; '
        'TextGeneration one-shot calls for Codex, Claude and Pi request JSON usage output while Grok and Antigravity '
        f'never record usage ({elapsed:.1f}s).'
    )


if __name__ == '__main__':
    main()
