#!/usr/bin/env python3
"""Offline checks for MCPOAuth sign-out / refresh race safety and coalescing.

Compiles production `Tivano/Services/MCP/MCPOAuth.swift` and
`Tivano/Core/Support/JSONValue.swift` with fail-closed `MCPKeychain` and `AppText`
shims plus an async Swift 6 driver. Installs an in-memory `MCPOAuth.CredentialStore`
and a pausable fake `MCPOAuth.TokenEndpoint` via `MCPOAuth.configureForTesting`, so
the check never touches the real Keychain or the network.

Verifies:
1. Structural invariants in `MCPOAuth.swift`: lock-protected `Mutex<SessionState>`
   replaces `OAuthRefreshGate`, `signOut` increments generation and deletes credentials
   under the lock, `accessToken` captures credentials and generation under the lock and
   coalesces per `(serverID, generation)`, `performRefresh` validates generation and
   credential snapshot under the lock before writing (dropping stale refreshes with
   `MCPOAuthError.signedOut`), default paths stay on `MCPKeychain` and `URLSession`,
   and all existing non-private `MCPOAuth` signatures remain unchanged.
2. Case (a): refresh in flight -> `signOut` -> token endpoint returns success:
   store stays empty, `isSignedIn` stays false, and caller fails with
   `MCPOAuthError.signedOut`.
3. Case (b): refresh in flight -> `signOut` -> new sign-in -> old refresh finishes:
   new credentials survive untouched and old caller gets `MCPOAuthError.signedOut`;
   also verifies same-generation credential replacement without `signOut` and
   per-server isolation when another server signs out.
4. Case (c): two concurrent `accessToken` calls share one refresh request; signing
   out during a shared refresh fails both coalesced callers with
   `MCPOAuthError.signedOut` and leaves the store empty; concurrent post-`signOut`
   re-sign-in callers do not join a stale pre-signout flight and instead share one
   new refresh for the new generation.

Never touches networks, Keychain, real HOME, or user data.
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
MCP_OAUTH = ROOT / 'Tivano/Services/MCP/MCPOAuth.swift'
JSON_VALUE = ROOT / 'Tivano/Core/Support/JSONValue.swift'

EXISTING_NON_PRIVATE_SIGNATURES = (
    'static func signIn(serverID: String, serverName: String, url: String) async throws',
    'static func accessToken(serverID: String) async throws -> String',
    'static func isSignedIn(serverID: String) -> Bool',
    'static func signOut(serverID: String)',
    'static func successPage(serverName: String) -> String',
    'static func failurePage(serverName: String, message: String) -> String',
)

SHIMS_SWIFT = r'''import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

/// Fail-closed Keychain stub: offline checks must swap in an in-memory CredentialStore
/// and never fall back to the real macOS Keychain.
enum MCPKeychain {
    static func value(server: String, field: String) -> String? {
        fatalError("MCPOAuth check must never touch real MCPKeychain (read \(server)/\(field))")
    }

    @discardableResult
    static func set(_ value: String, server: String, field: String) -> Bool {
        fatalError("MCPOAuth check must never touch real MCPKeychain (write \(server)/\(field))")
    }

    static func delete(server: String, field: String) {
        fatalError("MCPOAuth check must never touch real MCPKeychain (delete \(server)/\(field))")
    }
}
'''

MAIN_SWIFT = r'''import Darwin
import Foundation
import Synchronization

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

struct TokenReply: Sendable {
    var data: Data
    var statusCode: Int
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw CheckFailure(message)
    }
}

func expectSignedOut(_ task: Task<String, Error>, _ label: String) async throws {
    do {
        let token = try await task.value
        throw CheckFailure("\(label): expected MCPOAuthError.signedOut, got token \(token)")
    } catch MCPOAuthError.signedOut {
        return
    } catch let failure as CheckFailure {
        throw failure
    } catch {
        throw CheckFailure("\(label): expected MCPOAuthError.signedOut, got \(error)")
    }
}

func makeSessionJSON(
    accessToken: String,
    refreshToken: String,
    expiresAt: TimeInterval,
    tokenEndpoint: String = "https://auth.example.invalid/token",
    clientID: String = "client-1"
) throws -> String {
    let payload: [String: Any] = [
        "access_token": accessToken,
        "refresh_token": refreshToken,
        "expires_at": expiresAt,
        "token_endpoint": tokenEndpoint,
        "client_id": clientID,
    ]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    guard let string = String(data: data, encoding: .utf8) else {
        throw CheckFailure("Failed to encode session JSON")
    }
    return string
}

final class InMemoryStore: Sendable {
    private struct Key: Hashable, Sendable {
        var serverID: String
        var field: String
    }

    private let items = Mutex<[Key: String]>([:])

    func makeCredentialStore() -> MCPOAuth.CredentialStore {
        MCPOAuth.CredentialStore(
            read: { [self] serverID, field in
                items.withLock { $0[Key(serverID: serverID, field: field)] }
            },
            write: { [self] value, serverID, field in
                items.withLock { $0[Key(serverID: serverID, field: field)] = value }
            },
            delete: { [self] serverID, field in
                items.withLock { _ = $0.removeValue(forKey: Key(serverID: serverID, field: field)) }
            }
        )
    }

    func value(serverID: String, field: String) -> String? {
        items.withLock { $0[Key(serverID: serverID, field: field)] }
    }

    func set(_ value: String, serverID: String, field: String) {
        items.withLock { $0[Key(serverID: serverID, field: field)] = value }
    }

    func isEmpty(serverID: String) -> Bool {
        items.withLock { dict in
            dict[Key(serverID: serverID, field: "oauth")] == nil
                && dict[Key(serverID: serverID, field: "oauth-client")] == nil
        }
    }
}

final class PausableTokenEndpoint: Sendable {
    private struct State: Sendable {
        var bodies: [String] = []
        var responseWaiters: [Int: CheckedContinuation<TokenReply, Error>] = [:]
        var preloadedResponses: [Int: Result<TokenReply, Error>] = [:]
    }

    private let state = Mutex<State>(State())

    func handle(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let reply: TokenReply = try await withCheckedThrowingContinuation { continuation in
            let preloaded: Result<TokenReply, Error>? = state.withLock { state in
                let index = state.bodies.count
                state.bodies.append(body)
                if let ready = state.preloadedResponses.removeValue(forKey: index) {
                    return ready
                }
                state.responseWaiters[index] = continuation
                return nil
            }
            if let preloaded {
                continuation.resume(with: preloaded)
            }
        }
        return (reply.data, reply.statusCode)
    }

    func waitForRequest(index: Int, timeoutSeconds: Double = 3.0) async throws -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let body = state.withLock({ index < $0.bodies.count ? $0.bodies[index] : nil }) {
                return body
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure("Timed out waiting for token endpoint request #\(index) (seen \(requestCount))")
    }

    func respond(index: Int, statusCode: Int, jsonObject: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
        let result: Result<TokenReply, Error> = .success(TokenReply(data: data, statusCode: statusCode))
        let waiter: CheckedContinuation<TokenReply, Error>? = state.withLock { state in
            if let waiter = state.responseWaiters.removeValue(forKey: index) {
                return waiter
            }
            state.preloadedResponses[index] = result
            return nil
        }
        waiter?.resume(with: result)
    }

    var requestCount: Int {
        state.withLock { $0.bodies.count }
    }
}

func resetHarness() -> (InMemoryStore, PausableTokenEndpoint) {
    let store = InMemoryStore()
    let endpoint = PausableTokenEndpoint()
    MCPOAuth.configureForTesting(
        credentialStore: store.makeCredentialStore(),
        tokenEndpoint: { try await endpoint.handle($0) }
    )
    return (store, endpoint)
}

@main
struct MCPOAuthSignOutChecks {
    static func main() async {
        do {
            try await runCaseA()
            try await runCaseB()
            try await runCaseC()
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    /// (a) Refresh in flight, then signOut, then endpoint returns success:
    ///     store stays empty and caller gets MCPOAuthError.signedOut.
    static func runCaseA() async throws {
        let (store, endpoint) = resetHarness()
        let serverID = "srv-a"
        let expired = try makeSessionJSON(
            accessToken: "old-access-a",
            refreshToken: "rt-old-a",
            expiresAt: Date().timeIntervalSince1970 - 600
        )
        store.set(expired, serverID: serverID, field: "oauth")
        store.set("{\"client_id\":\"client-1\"}", serverID: serverID, field: "oauth-client")
        try expect(MCPOAuth.isSignedIn(serverID: serverID), "(a) expected signed in before refresh")

        let caller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let body = try await endpoint.waitForRequest(index: 0)
        try expect(body.contains("refresh_token=rt-old-a"), "(a) unexpected refresh body: \(body)")

        MCPOAuth.signOut(serverID: serverID)
        try expect(store.isEmpty(serverID: serverID), "(a) store must be empty right after signOut")
        try expect(!MCPOAuth.isSignedIn(serverID: serverID), "(a) isSignedIn must be false after signOut")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-a",
            "refresh_token": "rt-stale-a2",
            "expires_in": 3600,
        ])

        try await expectSignedOut(caller, "(a) in-flight refresh after signOut")
        try expect(store.isEmpty(serverID: serverID), "(a) stale refresh must not repopulate credential store")
        try expect(!MCPOAuth.isSignedIn(serverID: serverID), "(a) isSignedIn must remain false after stale refresh completes")
        try expect(endpoint.requestCount == 1, "(a) expected exactly 1 token request, got \(endpoint.requestCount)")

        let afterSignOut = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        try await expectSignedOut(afterSignOut, "(a) subsequent accessToken after signOut")
        try expect(endpoint.requestCount == 1, "(a) subsequent signed-out accessToken must not hit token endpoint")
    }

    /// (b) Refresh in flight, signOut, new sign-in, then old refresh finishes:
    ///     new credentials survive and old refresh fails with MCPOAuthError.signedOut.
    static func runCaseB() async throws {
        // (b1) signOut + new sign-in while old refresh is in flight.
        let (store, endpoint) = resetHarness()
        let serverID = "srv-b"
        let now = Date().timeIntervalSince1970
        let oldSession = try makeSessionJSON(
            accessToken: "old-access-b",
            refreshToken: "rt-old-b",
            expiresAt: now - 600
        )
        store.set(oldSession, serverID: serverID, field: "oauth")

        let oldCaller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let body = try await endpoint.waitForRequest(index: 0)
        try expect(body.contains("refresh_token=rt-old-b"), "(b1) unexpected refresh body: \(body)")

        MCPOAuth.signOut(serverID: serverID)
        try expect(store.isEmpty(serverID: serverID), "(b1) store must be empty after signOut")

        let newSession = try makeSessionJSON(
            accessToken: "new-signin-access-b",
            refreshToken: "rt-new-b",
            expiresAt: now + 3600
        )
        store.set(newSession, serverID: serverID, field: "oauth")
        try expect(MCPOAuth.isSignedIn(serverID: serverID), "(b1) expected signed in after new sign-in")

        let immediateToken = try await MCPOAuth.accessToken(serverID: serverID)
        try expect(immediateToken == "new-signin-access-b", "(b1) expected new token immediately, got \(immediateToken)")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-b",
            "refresh_token": "rt-stale-b2",
            "expires_in": 3600,
        ])

        try await expectSignedOut(oldCaller, "(b1) old refresh finishing after signOut + new sign-in")
        try expect(
            store.value(serverID: serverID, field: "oauth") == newSession,
            "(b1) old refresh must not overwrite new sign-in credentials"
        )
        let survivingToken = try await MCPOAuth.accessToken(serverID: serverID)
        try expect(survivingToken == "new-signin-access-b", "(b1) surviving token mismatch: \(survivingToken)")

        // (b2) Same-generation credential replacement without signOut: stored-snapshot check still blocks overwrite.
        let (store2, endpoint2) = resetHarness()
        let server2 = "srv-b2"
        let oldSession2 = try makeSessionJSON(
            accessToken: "old-access-b2",
            refreshToken: "rt-old-b2",
            expiresAt: now - 600
        )
        store2.set(oldSession2, serverID: server2, field: "oauth")

        let oldCaller2 = Task { try await MCPOAuth.accessToken(serverID: server2) }
        _ = try await endpoint2.waitForRequest(index: 0)

        let replacementSession = try makeSessionJSON(
            accessToken: "direct-new-signin-b2",
            refreshToken: "rt-direct-b2",
            expiresAt: now + 3600
        )
        store2.set(replacementSession, serverID: server2, field: "oauth")

        try endpoint2.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-b2",
            "refresh_token": "rt-stale-b2-next",
            "expires_in": 3600,
        ])

        try await expectSignedOut(oldCaller2, "(b2) old refresh finishing after credential replacement")
        try expect(
            store2.value(serverID: server2, field: "oauth") == replacementSession,
            "(b2) old refresh must not overwrite replaced credentials even at same generation"
        )

        // (b3) Per-server isolation: signing out another server does not invalidate this server's refresh.
        let (store3, endpoint3) = resetHarness()
        let server3 = "srv-b3"
        let otherServer = "srv-other"
        let session3 = try makeSessionJSON(
            accessToken: "old-access-b3",
            refreshToken: "rt-old-b3",
            expiresAt: now - 600
        )
        store3.set(session3, serverID: server3, field: "oauth")
        store3.set(session3, serverID: otherServer, field: "oauth")

        let caller3 = Task { try await MCPOAuth.accessToken(serverID: server3) }
        _ = try await endpoint3.waitForRequest(index: 0)
        MCPOAuth.signOut(serverID: otherServer)
        try expect(store3.isEmpty(serverID: otherServer), "(b3) other server must be signed out")

        try endpoint3.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "fresh-access-b3",
            "refresh_token": "rt-fresh-b3",
            "expires_in": 3600,
        ])
        let token3 = try await caller3.value
        try expect(token3 == "fresh-access-b3", "(b3) unrelated server signOut must not fail refresh, got \(token3)")
    }

    /// (c) Two concurrent accessToken calls share one refresh, and coalescing is scoped
    ///     per (serverID, generation).
    static func runCaseC() async throws {
        // (c1) Two concurrent accessToken calls in the same generation share one refresh request.
        let (store, endpoint) = resetHarness()
        let serverID = "srv-c1"
        let now = Date().timeIntervalSince1970
        let expired = try makeSessionJSON(
            accessToken: "exp-c1",
            refreshToken: "rt-c1",
            expiresAt: now - 600
        )
        store.set(expired, serverID: serverID, field: "oauth")

        let caller1 = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let body0 = try await endpoint.waitForRequest(index: 0)
        try expect(body0.contains("refresh_token=rt-c1"), "(c1) unexpected refresh body: \(body0)")

        let caller2 = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        try await Task.sleep(for: .milliseconds(40))
        try expect(endpoint.requestCount == 1, "(c1) concurrent callers must share one refresh, got \(endpoint.requestCount)")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "shared-fresh-c1",
            "refresh_token": "rt-c1-next",
            "expires_in": 3600,
        ])

        let token1 = try await caller1.value
        let token2 = try await caller2.value
        try expect(token1 == "shared-fresh-c1" && token2 == "shared-fresh-c1", "(c1) unexpected tokens: \(token1), \(token2)")
        try expect(endpoint.requestCount == 1, "(c1) expected 1 total token request, got \(endpoint.requestCount)")
        let storedAfterC1 = store.value(serverID: serverID, field: "oauth").flatMap { JSONValue.parse($0) }
        try expect(storedAfterC1?["access_token"]?.string == "shared-fresh-c1", "(c1) stored access_token mismatch")
        try expect(storedAfterC1?["refresh_token"]?.string == "rt-c1-next", "(c1) stored refresh_token mismatch")

        // (c2) Two concurrent callers sharing a refresh when signOut happens mid-flight:
        //      both callers get MCPOAuthError.signedOut and store stays empty.
        let (store2, endpoint2) = resetHarness()
        let server2 = "srv-c2"
        store2.set(
            try makeSessionJSON(accessToken: "exp-c2", refreshToken: "rt-c2", expiresAt: now - 600),
            serverID: server2,
            field: "oauth"
        )
        let sharedA = Task { try await MCPOAuth.accessToken(serverID: server2) }
        _ = try await endpoint2.waitForRequest(index: 0)
        let sharedB = Task { try await MCPOAuth.accessToken(serverID: server2) }
        try await Task.sleep(for: .milliseconds(40))
        try expect(endpoint2.requestCount == 1, "(c2) expected 1 shared refresh before signOut, got \(endpoint2.requestCount)")

        MCPOAuth.signOut(serverID: server2)
        try endpoint2.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-shared-c2",
            "refresh_token": "rt-c2-stale",
            "expires_in": 3600,
        ])
        try await expectSignedOut(sharedA, "(c2) first coalesced caller after signOut")
        try await expectSignedOut(sharedB, "(c2) second coalesced caller after signOut")
        try expect(store2.isEmpty(serverID: server2), "(c2) store must stay empty after signed-out shared refresh")

        // (c3) Generation-scoped coalescing: while generation-0 refresh is paused, signOut +
        //      new sign-in (expired) -> two concurrent generation-1 callers do NOT join
        //      generation-0's stale flight; they share one new refresh for generation 1.
        let (store3, endpoint3) = resetHarness()
        let server3 = "srv-c3"
        store3.set(
            try makeSessionJSON(accessToken: "exp-gen0", refreshToken: "rt-gen0", expiresAt: now - 600),
            serverID: server3,
            field: "oauth"
        )

        let gen0Caller = Task { try await MCPOAuth.accessToken(serverID: server3) }
        let gen0Body = try await endpoint3.waitForRequest(index: 0)
        try expect(gen0Body.contains("refresh_token=rt-gen0"), "(c3) unexpected gen0 body: \(gen0Body)")

        MCPOAuth.signOut(serverID: server3)
        store3.set(
            try makeSessionJSON(accessToken: "exp-gen1", refreshToken: "rt-gen1", expiresAt: now - 600),
            serverID: server3,
            field: "oauth"
        )

        let gen1CallerA = Task { try await MCPOAuth.accessToken(serverID: server3) }
        let gen1Body = try await endpoint3.waitForRequest(index: 1)
        try expect(gen1Body.contains("refresh_token=rt-gen1"), "(c3) gen1 must start its own refresh, got: \(gen1Body)")

        let gen1CallerB = Task { try await MCPOAuth.accessToken(serverID: server3) }
        try await Task.sleep(for: .milliseconds(40))
        try expect(endpoint3.requestCount == 2, "(c3) gen1 concurrent callers must coalesce to 1 gen1 request (2 total), got \(endpoint3.requestCount)")

        try endpoint3.respond(index: 1, statusCode: 200, jsonObject: [
            "access_token": "fresh-gen1",
            "refresh_token": "rt-gen1-next",
            "expires_in": 3600,
        ])
        let gen1TokenA = try await gen1CallerA.value
        let gen1TokenB = try await gen1CallerB.value
        try expect(gen1TokenA == "fresh-gen1" && gen1TokenB == "fresh-gen1", "(c3) gen1 tokens mismatch: \(gen1TokenA), \(gen1TokenB)")

        try endpoint3.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-gen0",
            "refresh_token": "rt-gen0-next",
            "expires_in": 3600,
        ])
        try await expectSignedOut(gen0Caller, "(c3) stale gen0 refresh finishing after gen1 refresh")

        let storedAfterC3 = store3.value(serverID: server3, field: "oauth").flatMap { JSONValue.parse($0) }
        try expect(storedAfterC3?["access_token"]?.string == "fresh-gen1", "(c3) stale gen0 refresh overwrote gen1 token")
        try expect(storedAfterC3?["refresh_token"]?.string == "rt-gen1-next", "(c3) stale gen0 refresh overwrote gen1 refresh_token")
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def read_source(path: Path) -> str:
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def extract_block(text: str, marker: str, path: Path) -> str:
    count = text.count(marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{path.relative_to(ROOT)}: no opening brace for {marker!r}')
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
    fail(f'{path.relative_to(ROOT)}: no closing brace for {marker!r}')
    return ''


def require_marker(block: str, marker: str, label: str) -> None:
    if marker not in block:
        fail(f'{label}: missing required marker {marker!r}')


def check_structural() -> None:
    oauth_text = read_source(MCP_OAUTH)
    _ = read_source(JSON_VALUE)

    if 'private actor OAuthRefreshGate' in oauth_text:
        fail('MCPOAuth.swift: legacy OAuthRefreshGate must be replaced by generation-scoped lock state')
    require_marker(
        oauth_text,
        'private static let state = Mutex<SessionState>(SessionState())',
        'MCPOAuth.swift',
    )
    require_marker(oauth_text, 'static let keychain = CredentialStore(', 'MCPOAuth.swift')

    for signature in EXISTING_NON_PRIVATE_SIGNATURES:
        if oauth_text.count(signature) != 1:
            fail(f'MCPOAuth.swift: expected unchanged signature {signature!r} exactly once')

    sign_out_block = extract_block(oauth_text, 'static func signOut(serverID: String)', MCP_OAUTH)
    for marker in (
        'state.withLock',
        'state.generations[serverID]',
        'state.removeRefreshes(for: serverID)',
        'state.credentialStore.delete(serverID, "oauth")',
        'state.credentialStore.delete(serverID, "oauth-client")',
    ):
        require_marker(sign_out_block, marker, 'MCPOAuth.signOut')

    access_token_block = extract_block(
        oauth_text,
        'static func accessToken(serverID: String) async throws -> String',
        MCP_OAUTH,
    )
    for marker in (
        'state.withLock',
        'state.credentialStore.read(serverID, "oauth")',
        'let generation = state.generations[serverID] ?? 0',
        'RefreshKey(serverID: serverID, generation: generation)',
    ):
        require_marker(access_token_block, marker, 'MCPOAuth.accessToken')

    perform_refresh_block = extract_block(oauth_text, 'private static func performRefresh(', MCP_OAUTH)
    for marker in (
        'state.withLock',
        '(state.generations[serverID] ?? 0) == expectedGeneration',
        'state.credentialStore.read(serverID, "oauth") == expectedStored',
        'throw MCPOAuthError.signedOut',
    ):
        require_marker(perform_refresh_block, marker, 'MCPOAuth.performRefresh')

    post_form_block = extract_block(oauth_text, 'private static func postForm(', MCP_OAUTH)
    require_marker(post_form_block, 'URLSession.shared.data(for: request)', 'MCPOAuth.postForm')


def run_swift_harness() -> None:
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')
    for path in (JSON_VALUE, MCP_OAUTH):
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')
    try:
        compiler = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')

    with tempfile.TemporaryDirectory(prefix='tivano-mcp-oauth-signout-checks-') as temp:
        directory = Path(temp).resolve()
        shims_path = directory / 'Shims.swift'
        main_path = directory / 'Main.swift'
        binary = directory / 'mcp-oauth-signout-checks'

        shims_path.write_text(SHIMS_SWIFT, encoding='utf-8')
        main_path.write_text(MAIN_SWIFT, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(directory / 'cache'),
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']
        compile_cmd = [
            compiler,
            '-swift-version', '6',
            '-enable-upcoming-feature', 'InferIsolatedConformances',
            '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
            '-parse-as-library',
            '-target', f'{platform.machine()}-apple-macos15.0',
            '-sdk', sdk,
            '-j', '4',
            '-module-cache-path', str(directory / 'cache'),
            str(JSON_VALUE),
            str(MCP_OAUTH),
            str(shims_path),
            str(main_path),
            '-o', str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, env=compile_env, capture_output=True, text=True, timeout=120)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f'swiftc failed (exit {compiled.returncode}):\n{detail[-4000:]}')

        run_root = directory / 'run'
        run_home = run_root / 'home'
        run_home.mkdir(parents=True, mode=0o700)
        run_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(run_home),
            'CFFIXED_USER_HOME': str(run_home),
            'TMPDIR': str(run_root) + '/',
        }
        ran = subprocess.run([str(binary)], cwd=run_root, env=run_env, capture_output=True, text=True, timeout=60)
        if ran.returncode != 0:
            detail = (ran.stderr or ran.stdout).strip()
            fail(f'mcp-oauth-signout-checks exited {ran.returncode}:\n{detail[-4000:]}')


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')
    check_structural()
    run_swift_harness()
    print(
        'PASS: MCPOAuth sign-out stays signed out across in-flight refreshes, '
        'new sign-in credentials survive stale refreshes, and concurrent refreshes coalesce per generation.'
    )
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

# NEGATIVE-CONTROL:
# - Case (a) on pre-fix code (with seam only, no generation/validate-and-store):
#   performRefresh unconditionally calls storeSession(...) and returns "stale-refreshed-a",
#   so caller succeeds instead of throwing MCPOAuthError.signedOut and the store is repopulated.
# - Case (b) on pre-fix code:
#   (b1) performRefresh unconditionally calls storeSession(...), overwriting newSession in the store
#   with "stale-refreshed-b" and returning it instead of failing with MCPOAuthError.signedOut.
#   (b2) Dropping the `state.credentialStore.read(serverID, "oauth") == expectedStored` guard lets
#   a same-generation stale refresh overwrite replacementSession.
# - Case (c) on pre-fix code:
#   (c1) Guards against regressing same-generation coalescing (fails if RefreshKey lookup is dropped:
#   endpoint.requestCount becomes 2 instead of 1).
#   (c2) Fails on pre-fix code because both coalesced callers receive "stale-shared-c2" and the
#   store is repopulated after signOut.
#   (c3) Fails on pre-fix OAuthRefreshGate (which keyed only by serverID) because gen1CallerA and
#   gen1CallerB join gen0Caller's stale flight instead of issuing request #1 for rt-gen1
#   (waitForRequest(index: 1) times out with seen 1).
