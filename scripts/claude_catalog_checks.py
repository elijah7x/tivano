#!/usr/bin/env python3
"""Offline checks that Claude's model list is read from the installed CLI, not only from chats.

1. Compiles the production ClaudeSession+Catalog.swift, `models(in:)`, `withDeadline` and
   StdioProcess and drives a fake `claude` that behaves like the real one: it runs the user's
   hooks and MCP servers unless told not to. The list must arrive with neither run, no prompt
   sent, and the peer gone afterwards; an error reply and a silent peer must yield no list.
2. Runs the production `claudeCatalogIsOutdated` against a replaced link, a file rewritten in
   place, and an aged list.
3. Verifies from sources that `loadCatalog` reaches the probe for Claude and that opening the
   composer's model list asks for it.

No network, Keychain, real HOME or user data is touched.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROVIDERS = ROOT / 'Tivano/Services/Providers'
SUPPORT = ROOT / 'Tivano/Core/Support'

FAKE = r'''#!/usr/bin/env python3
import json, os, sys, time
root = os.path.dirname(os.path.abspath(__file__))
def mark(name, text=""):
    with open(os.path.join(root, name), "a") as f: f.write(text)
mode = os.environ["FAKE_MODE"]
argv = sys.argv[1:]
settings = json.loads(argv[argv.index("--settings") + 1]) if "--settings" in argv else {}
if settings.get("disableAllHooks") is not True: mark("hook-ran")
if "--strict-mcp-config" not in argv: mark("mcp-ran")
if "user" not in argv[argv.index("--setting-sources") + 1].split(","): mark("user-settings-skipped")
if "--no-session-persistence" not in argv: mark("session-saved")
mark("pid-" + mode, str(os.getpid()))
def emit(value): print(json.dumps(value), flush=True)
for line in sys.stdin:
    message = json.loads(line)
    if message["type"] != "control_request": mark("prompt-sent"); continue
    if mode == "silent": time.sleep(60)
    emit({"type": "system", "subtype": "status"})
    emit({"type": "control_response", "response": {"subtype": "success", "request_id": "other", "response": {"models": [{"value": "wrong"}]}}})
    if mode == "error":
        emit({"type": "control_response", "response": {"subtype": "error", "request_id": message["request_id"], "error": "no"}})
        continue
    emit({"type": "control_response", "response": {"subtype": "success", "request_id": message["request_id"], "response": {"models": [
        {"value": "opus", "displayName": "Opus 9.9", "description": "d", "supportedEffortLevels": ["low", "max"], "supportsFastMode": True},
        {"displayName": "no value"},
        {"value": "claude-opus-9-8", "displayName": "Opus 9.8"}]}}})
'''

HARNESS = r'''import Foundation

enum AppText { static func localized(_ key: String) -> String { key } }
struct ModelOption: Equatable, Sendable {
    var id: String; var name: String; var detail: String? = nil
    var efforts: [String] = []; var isDefault = false; var fastTier: String? = nil
}
enum ProviderKind { case claude }

@MainActor final class ClaudeSession {
@MODELS@
}

@MainActor final class ProviderRegistry {
    static let catalogFreshness: TimeInterval = 6 * 3600
    var catalogFetchedAt: [ProviderKind: Date] = [:]
    var claudeCatalogBinary: String?
    var url: URL?
    func executable(for provider: ProviderKind) -> URL? { url }
@OUTDATED@
    var outdated: Bool { claudeCatalogIsOutdated() }
}

@DEADLINE@

func check(_ ok: Bool, _ label: String) {
    guard ok else { print("FAIL: \(label)"); exit(1) }
}

@main struct Main {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let peer = root.appendingPathComponent("claude")
        func env(_ mode: String) -> [String: String] {
            ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": root.path, "FAKE_MODE": mode]
        }
        let list = try await ClaudeSession.listModels(executable: peer, environment: env("ok"))
        check(list == [
            ModelOption(id: "opus", name: "Opus 9.9", detail: "d", efforts: ["low", "max"], fastTier: "fast"),
            ModelOption(id: "claude-opus-9-8", name: "Opus 9.8"),
        ], "the CLI's list is returned: \(list)")
        let refused = try await ClaudeSession.listModels(executable: peer, environment: env("error"))
        check(refused.isEmpty, "an error reply yields no list")
        let started = Date()
        do {
            _ = try await ClaudeSession.listModels(executable: peer, environment: env("silent"), seconds: 3)
            check(false, "a silent CLI must time out")
        } catch {}
        check(Date().timeIntervalSince(started) < 15, "a silent CLI is given up on at the deadline")

        let files = FileManager.default
        let first = root.appendingPathComponent("v1"), second = root.appendingPathComponent("v2"), link = root.appendingPathComponent("link")
        try Data("1".utf8).write(to: first); try Data("2".utf8).write(to: second)
        try files.createSymbolicLink(at: link, withDestinationURL: first)
        let registry = ProviderRegistry()
        registry.url = link
        check(registry.outdated, "a list never read is outdated")
        registry.catalogFetchedAt[.claude] = Date()
        registry.claudeCatalogBinary = ClaudeSession.binaryIdentity(link)
        check(!registry.outdated, "a list just read from this binary is current")
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: second)
        check(registry.outdated, "a link moved to a new version is outdated")
        registry.claudeCatalogBinary = ClaudeSession.binaryIdentity(link)
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 100)], ofItemAtPath: second.path)
        check(registry.outdated, "a binary rewritten in place is outdated")
        registry.claudeCatalogBinary = ClaudeSession.binaryIdentity(link)
        check(!registry.outdated, "re-reading settles it")
        registry.catalogFetchedAt[.claude] = Date(timeIntervalSinceNow: -7 * 3600)
        check(registry.outdated, "an old list is outdated")
        // Termination is asynchronous, SIGTERM and then SIGKILL after three seconds, and needs
        // this process alive: give it well past that before the caller looks for leftovers.
        let pids = try ["ok", "error", "silent"].map { try pid_t(String(contentsOf: root.appendingPathComponent("pid-\($0)"), encoding: .utf8)) ?? 0 }
        let grace = Date(timeIntervalSinceNow: 15)
        while pids.contains(where: { kill($0, 0) == 0 }), Date() < grace { try await Task.sleep(for: .milliseconds(50)) }
        print("PASS")
    }
}
'''


def fail(message):
    raise SystemExit(f'FAIL: {message}')


def block(text, marker, label):
    if text.count(marker) != 1:
        fail(f'{label}: expected {marker!r} once, found {text.count(marker)}')
    start = text.rfind('\n', 0, text.index(marker)) + 1
    depth, end = 1, text.index('{', text.index(marker)) + 1
    while depth and end < len(text):
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    if depth:
        fail(f'{label}: unterminated {marker!r}')
    return text[start:end]


def reaches_probe(load):
    """The Claude branch must fall through to the probe rather than return with the seed."""
    guard = re.search(r'\n        if provider == \.claude \{(.*?)\n        \}', load, re.S)
    return (not (guard and 'return' in guard[1])
            and 'case .claude: try? await ClaudeSession.listModels(' in load
            and 'provider == .claude && claudeCatalogIsOutdated()' in load)


def main():
    registry = (PROVIDERS / 'ProviderRegistry.swift').read_text()
    load = block(registry, 'func loadCatalog(_ provider: ProviderKind, force: Bool = false) async', 'ProviderRegistry')
    if not reaches_probe(load):
        fail('ProviderRegistry.loadCatalog must read the Claude list from the CLI')
    old = load.replace('if models(for: .claude).isEmpty { updateCatalog(Self.claudeSeed, for: .claude) }',
                       'if models(for: .claude).isEmpty { updateCatalog(Self.claudeSeed, for: .claude) }\n            return')
    if old == load or reaches_probe(old):
        fail('negative control: the seed-only early return is no longer caught')
    chip = (ROOT / 'Tivano/App/Views/Composer/EffortSlider.swift').read_text()
    if 'if presented { Task { await registry.loadCatalog(thread.provider) } }' not in chip:
        fail('opening the composer model list must ask for the catalog')

    # `throws -> Value {` opens the body; the generic signature holds no earlier brace.
    source = (HARNESS
              .replace('@MODELS@', block((PROVIDERS / 'ClaudeSession.swift').read_text(), 'static func models(in initialization: JSONValue)', 'ClaudeSession'))
              .replace('@OUTDATED@', block(registry, 'private func claudeCatalogIsOutdated() -> Bool', 'ProviderRegistry'))
              .replace('@DEADLINE@', block((PROVIDERS / 'SessionSupport.swift').read_text(), 'struct SessionDeadlineError: LocalizedError', 'SessionSupport')
                       + '\n\n@MainActor\n' + block((PROVIDERS / 'SessionSupport.swift').read_text(), 'func withDeadline<Value: Sendable>(', 'SessionSupport')))
    with tempfile.TemporaryDirectory(prefix='tivano-claude-catalog-') as temp:
        temp = Path(temp).resolve()
        (temp / 'Harness.swift').write_text(source)
        peer = temp / 'claude'
        peer.write_text(FAKE)
        peer.chmod(0o755)
        built = subprocess.run(
            ['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library', '-module-cache-path', str(temp / 'cache'),
             str(temp / 'Harness.swift'), str(PROVIDERS / 'ClaudeSession+Catalog.swift'),
             *(str(SUPPORT / f'{name}.swift') for name in ('JSONValue', 'StdioFramer', 'StreamCoalescing', 'StdioProcess')),
             '-o', str(temp / 'probe')], capture_output=True, text=True, timeout=100)
        if built.returncode:
            fail(f'harness did not compile:\n{built.stderr[-6000:]}')
        ran = subprocess.run([str(temp / 'probe'), str(temp)], capture_output=True, text=True, timeout=60)
        if ran.returncode or 'PASS' not in ran.stdout:
            fail(f'harness: {ran.stdout}{ran.stderr}')
        for marker in ('hook-ran', 'mcp-ran', 'user-settings-skipped', 'session-saved', 'prompt-sent'):
            if (temp / marker).exists():
                fail(f'the probe left {marker}')
        # Negative control: a chat's own arguments do run hooks and MCP in the fake CLI.
        subprocess.run([str(peer), '--setting-sources', 'user'], input='', text=True, timeout=10, check=True,
                       env={**os.environ, 'FAKE_MODE': 'control'})
        if not (temp / 'hook-ran').exists() or not (temp / 'mcp-ran').exists():
            fail('negative control: the fake CLI no longer runs hooks and MCP by default')
        for mode in ('ok', 'error', 'silent'):
            pid = int((temp / f'pid-{mode}').read_text())
            state = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
            if state and not state.startswith('Z'):
                os.kill(pid, 9)
                fail(f'the {mode} probe left its CLI running')
    print('PASS: Claude models are read from the installed CLI without hooks, MCP or a prompt, and again after a CLI update.')


if __name__ == '__main__':
    main()
