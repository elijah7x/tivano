#!/usr/bin/env python3
"""Hold the MCP proxy's saved port the way another copy of the app would, then check that the
proxy ends on a re-picked port it actually answers on, and that the port-change hook stays quiet
for an awaited start (its caller resolves against the new port) but fires once for a plain start.

MCPProxy compiles against a stub MCPPaths (the real one has no override and would reach the
user's library) pointed at a fresh temp directory per scenario; the harness talks to loopback
only, so the check never touches the network, Keychain or user data. MCPStore is checked
statically: it must await that start before resolving the OAuth routes it exports, and must
re-export and reload the hub when the port moves later.
"""
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
PROXY = ROOT / 'Tivano/Services/MCP/MCPProxy.swift'
STORE = ROOT / 'Tivano/Services/MCP/MCPStore.swift'
FRAMER = ROOT / 'Tivano/Core/Support/SSEByteFramer.swift'
DIRECTORY_VARIABLE = 'TIVANO_MCP_PROXY_CHECK_DIR'

PROXY_MARKERS = (
    'func startAndWait(timeout: Duration = .seconds(2)) async {',
    'var onPortChange: (@Sendable (UInt16) -> Void)? {',
    'private static let portFile = MCPPaths.directory.appendingPathComponent("proxy-port")',
    'self.listen(on: Self.repickPort(), canRepick: false)',
)
LOADER = 'nonisolated private static func loadConfigurationOffMain() async -> LoadOutcome {'
AWAITED_START = 'await MCPProxy.shared.startAndWait()'
ROUTE_RESOLUTION = 'resolveServer(entry, plainValues: connection.values)'
STORE_INIT = '    init() {'
HOOK = 'MCPProxy.shared.onPortChange = '
HANDLER = 'private func proxyPortChanged() async {'
HANDLER_STEPS = (
    'await ensureReady()',
    'exportAll(reloadHub: false)',
    'await persistence.waitForIdle()',
    'await MCPHub.shared.reload()',
)

STUBS_SWIFT = r'''
import Foundation

/// Stands in for the app's MCPPaths: the proxy's saved port lives in the check's temp directory.
enum MCPPaths {
    static let directory: URL = {
        guard let path = ProcessInfo.processInfo.environment["TIVANO_MCP_PROXY_CHECK_DIR"], path.hasPrefix("/") else {
            fatalError("TIVANO_MCP_PROXY_CHECK_DIR must name the check's temp directory")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    @discardableResult
    static func writePrivate(_ data: Data, to url: URL) -> Bool {
        precondition(url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
                     "write outside the check directory: \(url.path)")
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// No route is ever registered, so no upstream request or token is ever needed.
enum MCPOAuth {
    static func accessToken(serverID: String) async throws -> String {
        throw URLError(.userAuthenticationRequired)
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
'''

MAIN_SWIFT = r'''
import Foundation
import Synchronization

final class HookRecorder: Sendable {
    private let ports = Mutex<[UInt16]>([])
    func record(_ port: UInt16) { ports.withLock { $0.append(port) } }
    var recorded: [UInt16] { ports.withLock { $0 } }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

func loopbackAddress(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
}

/// Listens on a kernel-picked loopback port and never answers, the way another copy of the
/// app holding the saved port would. The socket stays open for the life of the process.
func holdLoopbackPort() -> UInt16 {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { fail("socket() failed: errno \(errno)") }
    var address = loopbackAddress(port: 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
        }
    }
    guard bound, Darwin.listen(descriptor, 8) == 0 else { fail("could not hold a loopback port: errno \(errno)") }
    return UInt16(bigEndian: address.sin_port)
}

/// Asks `port` for a route nobody registered and returns the status line that answers, or nil
/// when nothing there speaks HTTP.
func statusLine(port: UInt16) -> String? {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { Darwin.close(descriptor) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = loopbackAddress(port: port)
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard connected else { return nil }
    let request = Array("GET /mcp/port-check HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n".utf8)
    let sent = request.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
    guard sent == request.count else { return nil }
    var response: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while response.count < 65_536 {
        let count = buffer.withUnsafeMutableBytes { Darwin.recv(descriptor, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { break }
        response.append(contentsOf: buffer[0..<count])
    }
    let line = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
    return line.hasPrefix("HTTP/") ? line : nil
}

func savedPort(_ file: URL) -> String {
    (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "nothing"
}

@main
struct ProxyPortChecks {
    static func main() async {
        let scenario = CommandLine.arguments.dropFirst().first ?? ""
        guard ["taken-wait", "taken-start", "free"].contains(scenario) else {
            fail("usage: proxy-port-checks taken-wait|taken-start|free")
        }
        let portFile = MCPPaths.directory.appendingPathComponent("proxy-port")
        var held: UInt16?
        if scenario != "free" {
            let port = holdLoopbackPort()
            held = port
            // Saved before MCPProxy first reads its port, as an earlier launch would have left it.
            guard MCPPaths.writePrivate(Data("\(port)".utf8), to: portFile) else { fail("could not save the held port") }
        }
        let recorder = HookRecorder()
        MCPProxy.shared.onPortChange = { recorder.record($0) }
        if scenario == "taken-start" {
            // Nobody waits, so only the hook reports that the re-picked listener is ready.
            MCPProxy.shared.start()
            let deadline = ContinuousClock.now + .seconds(20)
            while recorder.recorded.isEmpty, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if recorder.recorded.isEmpty {
                fail("a plain start() moved off the held saved port but onPortChange never fired")
            }
        } else {
            await MCPProxy.shared.startAndWait(timeout: .seconds(20))
        }
        let port = MCPProxy.port

        if let held, port == held {
            fail("\(scenario): MCPProxy.port is still the held saved port \(held)")
        }
        if savedPort(portFile) != "\(port)" {
            fail("\(scenario): proxy-port holds \(savedPort(portFile)), not MCPProxy.port \(port)")
        }
        let answer = statusLine(port: port)
        guard answer?.hasPrefix("HTTP/1.1 502") == true else {
            fail("\(scenario): the proxy did not answer on MCPProxy.port \(port) (got \(answer ?? "no HTTP answer"))")
        }

        // Give a late or repeated hook a moment to show before judging it.
        try? await Task.sleep(for: .milliseconds(300))
        let hooks = recorder.recorded
        switch scenario {
        case "taken-wait" where !hooks.isEmpty:
            fail("taken-wait: onPortChange fired with \(hooks) though startAndWait was waiting for the re-pick")
        case "taken-start" where hooks != [port]:
            fail("taken-start: onPortChange fired with \(hooks) after a plain start() re-picked; expected exactly [\(port)]")
        case "free" where !hooks.isEmpty:
            fail("free: onPortChange fired with \(hooks) though the saved port was free")
        default:
            break
        }
        let moved = held.map { "moved off held port \($0) to \(port)" } ?? "stayed on free port \(port)"
        print("PASS \(scenario): \(moved); hook calls \(hooks); the proxy answers there")
    }
}
'''


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    sys.exit(1)


def declaration(text, marker, path):
    count = text.count(marker)
    if count != 1:
        return None, f'{path.name}: expected exactly one {marker.strip()!r}, found {count}'
    start = text.find(marker)
    depth = 0
    for index in range(text.find('{', start), len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1], None
    return None, f'{path.name}: unterminated declaration at {marker.strip()!r}'


def static_failures(proxy, store):
    failures = [f'{PROXY.name}: missing marker {marker!r}' for marker in PROXY_MARKERS if marker not in proxy]

    loader, problem = declaration(store, LOADER, STORE)
    if problem:
        failures.append(problem)
    elif AWAITED_START not in loader or ROUTE_RESOLUTION not in loader:
        failures.append(f'{STORE.name}: loadConfigurationOffMain must {AWAITED_START} before it resolves '
                        f'OAuth routes ({ROUTE_RESOLUTION}), or the exported routes keep a taken port')
    elif loader.find(AWAITED_START) > loader.find(ROUTE_RESOLUTION):
        failures.append(f'{STORE.name}: loadConfigurationOffMain resolves OAuth routes before {AWAITED_START}')
    if 'MCPProxy.shared.start()' in store:
        failures.append(f'{STORE.name}: still starts the proxy without waiting for its final port '
                        '(MCPProxy.shared.start())')

    initializer, problem = declaration(store, STORE_INIT, STORE)
    if problem:
        failures.append(problem)
    elif store.count(HOOK) != 1 or HOOK not in initializer:
        failures.append(f'{STORE.name}: init must set {HOOK.strip()} exactly once')
    handler, problem = declaration(store, HANDLER, STORE)
    if problem:
        failures.append(problem)
    else:
        positions = [handler.find(step) for step in HANDLER_STEPS]
        if -1 in positions or positions != sorted(positions):
            failures.append(f'{STORE.name}: proxyPortChanged must run, in order: ' + '; '.join(HANDLER_STEPS))
    return failures


def compile_harness(directory):
    try:
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate the macOS SDK via xcrun: {error}')
    stubs = directory / 'Stubs.swift'
    main = directory / 'Main.swift'
    binary = directory / 'proxy-port-checks'
    module_cache = directory / 'ModuleCache'
    module_cache.mkdir()
    stubs.write_text(STUBS_SWIFT, encoding='utf-8')
    main.write_text(MAIN_SWIFT, encoding='utf-8')
    command = [
        'xcrun', 'swiftc', '-swift-version', '6',
        '-enable-upcoming-feature', 'InferIsolatedConformances',
        '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
        '-parse-as-library',
        '-sdk', sdk, '-target', f'{platform.machine().strip()}-apple-macosx15.0',
        '-module-cache-path', str(module_cache),
        str(PROXY), str(FRAMER), str(stubs), str(main),
        '-o', str(binary),
    ]
    compiled = subprocess.run(command, cwd=directory, capture_output=True, text=True, timeout=180)
    if compiled.returncode != 0:
        fail(f'swiftc failed (exit {compiled.returncode}):\n{(compiled.stderr or compiled.stdout).strip()}')
    return binary


def run_scenario(binary, directory, scenario):
    root = directory / scenario
    data = root / 'mcp'
    home = root / 'home'
    data.mkdir(parents=True, mode=0o700)
    home.mkdir(mode=0o700)
    environment = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
    environment[DIRECTORY_VARIABLE] = str(data)
    result = subprocess.run([str(binary), scenario], cwd=root, env=environment,
                            capture_output=True, text=True, timeout=90)
    if result.stdout:
        print(result.stdout, end='')
    if result.returncode != 0:
        fail(f'{scenario} scenario exited with status {result.returncode}:\n{(result.stderr or result.stdout).strip()}')


def main():
    if sys.platform != 'darwin':
        fail('this check needs macOS (Network.framework and xcrun swiftc)')
    for path in (PROXY, STORE, FRAMER):
        if not path.is_file():
            fail(f'missing required source file: {path}')
    failures = static_failures(PROXY.read_text(encoding='utf-8'), STORE.read_text(encoding='utf-8'))
    if failures:
        fail('\n'.join(failures))
    with tempfile.TemporaryDirectory(prefix='tivano-mcp-proxy-port-') as folder:
        directory = Path(folder)
        binary = compile_harness(directory)
        for scenario in ('taken-wait', 'taken-start', 'free'):
            run_scenario(binary, directory, scenario)
    print('PASS: a taken saved port is re-picked to one the proxy answers on; an awaited start fires no '
          'port-change hook, a plain start fires it once; MCPStore awaits the start before resolving routes')
    return 0


if __name__ == '__main__':
    sys.exit(main())
