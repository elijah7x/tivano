import Foundation
import Synchronization
import Testing

@Suite("MCPOAuthSignOut", .serialized)
struct MCPOAuthSignOutTests {
    private struct HarnessFailure: Error, CustomStringConvertible, Sendable {
        let description: String
        init(_ message: String) { self.description = message }
    }

    private struct TokenReply: Sendable {
        var data: Data
        var statusCode: Int
    }

    private final class InMemoryStore: Sendable {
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

    private final class PausableTokenEndpoint: Sendable {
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
            throw HarnessFailure("Timed out waiting for token endpoint request #\(index) (seen \(requestCount))")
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

        func cancelAllPending() {
            let waiters: [CheckedContinuation<TokenReply, Error>] = state.withLock { state in
                let pending = Array(state.responseWaiters.values)
                state.responseWaiters.removeAll()
                return pending
            }
            for waiter in waiters {
                waiter.resume(throwing: CancellationError())
            }
        }

        var requestCount: Int {
            state.withLock { $0.bodies.count }
        }
    }

    private func resetHarness() -> (InMemoryStore, PausableTokenEndpoint) {
        let store = InMemoryStore()
        let endpoint = PausableTokenEndpoint()
        MCPOAuth.configureForTesting(
            credentialStore: store.makeCredentialStore(),
            tokenEndpoint: { try await endpoint.handle($0) }
        )
        return (store, endpoint)
    }

    /// Leaves MCPOAuth pinned to an inert in-memory store and throwing fake endpoint so a
    /// cancelled/orphan Task from an early test failure can never reach real Keychain or network.
    private func tearDownFailClosed(_ endpoint: PausableTokenEndpoint) {
        endpoint.cancelAllPending()
        MCPOAuth.configureForTesting(
            credentialStore: MCPOAuth.CredentialStore(
                read: { _, _ in nil },
                write: { _, _, _ in },
                delete: { _, _ in }
            ),
            tokenEndpoint: { _ in
                throw HarnessFailure("MCPOAuth token endpoint invoked after test teardown")
            }
        )
    }

    private func makeSessionJSON(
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
            throw HarnessFailure("Failed to encode session JSON")
        }
        return string
    }

    private func expectSignedOut(_ task: Task<String, Error>, _ label: String) async {
        do {
            let token = try await task.value
            Issue.record("\(label): expected MCPOAuthError.signedOut, got token \(token)")
        } catch MCPOAuthError.signedOut {
            return
        } catch {
            Issue.record("\(label): expected MCPOAuthError.signedOut, got \(error)")
        }
    }

    private func occurrenceCount(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    @Test("Case (a): refresh in flight -> signOut -> stale refresh fails signedOut and store stays empty")
    func caseA_refreshInFlightThenSignOut() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

        let serverID = "srv-a"
        let expired = try makeSessionJSON(
            accessToken: "old-access-a",
            refreshToken: "rt-old-a",
            expiresAt: Date().timeIntervalSince1970 - 600
        )
        store.set(expired, serverID: serverID, field: "oauth")
        store.set("{\"client_id\":\"client-1\"}", serverID: serverID, field: "oauth-client")
        #expect(MCPOAuth.isSignedIn(serverID: serverID))

        let caller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let body = try await endpoint.waitForRequest(index: 0)
        #expect(body.contains("refresh_token=rt-old-a"))

        MCPOAuth.signOut(serverID: serverID)
        #expect(store.isEmpty(serverID: serverID))
        #expect(!MCPOAuth.isSignedIn(serverID: serverID))

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-a",
            "refresh_token": "rt-stale-a2",
            "expires_in": 3600,
        ])

        await expectSignedOut(caller, "(a) in-flight refresh after signOut")
        #expect(store.isEmpty(serverID: serverID))
        #expect(!MCPOAuth.isSignedIn(serverID: serverID))
        #expect(endpoint.requestCount == 1)

        let afterSignOut = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        await expectSignedOut(afterSignOut, "(a) subsequent accessToken after signOut")
        #expect(endpoint.requestCount == 1)
    }

    @Test("Case (b1): signOut + new sign-in while old refresh in flight preserves new credentials")
    func caseB1_signOutAndNewSignInWhileOldRefreshInFlight() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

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
        #expect(body.contains("refresh_token=rt-old-b"))

        MCPOAuth.signOut(serverID: serverID)
        #expect(store.isEmpty(serverID: serverID))

        let newSession = try makeSessionJSON(
            accessToken: "new-signin-access-b",
            refreshToken: "rt-new-b",
            expiresAt: now + 3600
        )
        store.set(newSession, serverID: serverID, field: "oauth")
        #expect(MCPOAuth.isSignedIn(serverID: serverID))

        let immediateToken = try await MCPOAuth.accessToken(serverID: serverID)
        #expect(immediateToken == "new-signin-access-b")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-b",
            "refresh_token": "rt-stale-b2",
            "expires_in": 3600,
        ])

        await expectSignedOut(oldCaller, "(b1) old refresh finishing after signOut + new sign-in")
        #expect(store.value(serverID: serverID, field: "oauth") == newSession)
        let survivingToken = try await MCPOAuth.accessToken(serverID: serverID)
        #expect(survivingToken == "new-signin-access-b")
    }

    @Test("Case (b2): same-generation credential replacement blocks stale overwrite")
    func caseB2_sameGenerationCredentialReplacement() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

        let serverID = "srv-b2"
        let now = Date().timeIntervalSince1970
        let oldSession = try makeSessionJSON(
            accessToken: "old-access-b2",
            refreshToken: "rt-old-b2",
            expiresAt: now - 600
        )
        store.set(oldSession, serverID: serverID, field: "oauth")

        let oldCaller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        _ = try await endpoint.waitForRequest(index: 0)

        let replacementSession = try makeSessionJSON(
            accessToken: "direct-new-signin-b2",
            refreshToken: "rt-direct-b2",
            expiresAt: now + 3600
        )
        store.set(replacementSession, serverID: serverID, field: "oauth")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-refreshed-b2",
            "refresh_token": "rt-stale-b2-next",
            "expires_in": 3600,
        ])

        await expectSignedOut(oldCaller, "(b2) old refresh finishing after credential replacement")
        #expect(store.value(serverID: serverID, field: "oauth") == replacementSession)
    }

    @Test("Case (b3): per-server isolation when another server signs out")
    func caseB3_perServerIsolation() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

        let serverID = "srv-b3"
        let otherServer = "srv-other"
        let now = Date().timeIntervalSince1970
        let session = try makeSessionJSON(
            accessToken: "old-access-b3",
            refreshToken: "rt-old-b3",
            expiresAt: now - 600
        )
        store.set(session, serverID: serverID, field: "oauth")
        store.set(session, serverID: otherServer, field: "oauth")

        let caller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        _ = try await endpoint.waitForRequest(index: 0)
        MCPOAuth.signOut(serverID: otherServer)
        #expect(store.isEmpty(serverID: otherServer))

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "fresh-access-b3",
            "refresh_token": "rt-fresh-b3",
            "expires_in": 3600,
        ])
        let token = try await caller.value
        #expect(token == "fresh-access-b3")
    }

    @Test("Case (c1): concurrent callers share one refresh request")
    func caseC1_concurrentCallersShareOneRefresh() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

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
        #expect(body0.contains("refresh_token=rt-c1"))

        let caller2 = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(endpoint.requestCount == 1)

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "shared-fresh-c1",
            "refresh_token": "rt-c1-next",
            "expires_in": 3600,
        ])

        let token1 = try await caller1.value
        let token2 = try await caller2.value
        #expect(token1 == "shared-fresh-c1")
        #expect(token2 == "shared-fresh-c1")
        #expect(endpoint.requestCount == 1)

        let storedAfterC1 = store.value(serverID: serverID, field: "oauth").flatMap { JSONValue.parse($0) }
        #expect(storedAfterC1?["access_token"]?.string == "shared-fresh-c1")
        #expect(storedAfterC1?["refresh_token"]?.string == "rt-c1-next")
    }

    @Test("Case (c2): concurrent shared refresh fails both callers on signOut")
    func caseC2_concurrentSharedRefreshFailsBothOnSignOut() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

        let serverID = "srv-c2"
        let now = Date().timeIntervalSince1970
        store.set(
            try makeSessionJSON(accessToken: "exp-c2", refreshToken: "rt-c2", expiresAt: now - 600),
            serverID: serverID,
            field: "oauth"
        )

        let sharedA = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        _ = try await endpoint.waitForRequest(index: 0)
        let sharedB = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(endpoint.requestCount == 1)

        MCPOAuth.signOut(serverID: serverID)
        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-shared-c2",
            "refresh_token": "rt-c2-stale",
            "expires_in": 3600,
        ])

        await expectSignedOut(sharedA, "(c2) first coalesced caller after signOut")
        await expectSignedOut(sharedB, "(c2) second coalesced caller after signOut")
        #expect(store.isEmpty(serverID: serverID))
    }

    @Test("Case (c3): generation-scoped coalescing across gen0 and gen1")
    func caseC3_generationScopedCoalescing() async throws {
        let (store, endpoint) = resetHarness()
        defer {
            tearDownFailClosed(endpoint)
        }

        let serverID = "srv-c3"
        let now = Date().timeIntervalSince1970
        store.set(
            try makeSessionJSON(accessToken: "exp-gen0", refreshToken: "rt-gen0", expiresAt: now - 600),
            serverID: serverID,
            field: "oauth"
        )

        let gen0Caller = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let gen0Body = try await endpoint.waitForRequest(index: 0)
        #expect(gen0Body.contains("refresh_token=rt-gen0"))

        MCPOAuth.signOut(serverID: serverID)
        store.set(
            try makeSessionJSON(accessToken: "exp-gen1", refreshToken: "rt-gen1", expiresAt: now - 600),
            serverID: serverID,
            field: "oauth"
        )

        let gen1CallerA = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        let gen1Body = try await endpoint.waitForRequest(index: 1)
        #expect(gen1Body.contains("refresh_token=rt-gen1"))

        let gen1CallerB = Task { try await MCPOAuth.accessToken(serverID: serverID) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(endpoint.requestCount == 2)

        try endpoint.respond(index: 1, statusCode: 200, jsonObject: [
            "access_token": "fresh-gen1",
            "refresh_token": "rt-gen1-next",
            "expires_in": 3600,
        ])
        let gen1TokenA = try await gen1CallerA.value
        let gen1TokenB = try await gen1CallerB.value
        #expect(gen1TokenA == "fresh-gen1")
        #expect(gen1TokenB == "fresh-gen1")

        try endpoint.respond(index: 0, statusCode: 200, jsonObject: [
            "access_token": "stale-gen0",
            "refresh_token": "rt-gen0-next",
            "expires_in": 3600,
        ])
        await expectSignedOut(gen0Caller, "(c3) stale gen0 refresh finishing after gen1 refresh")

        let storedAfterC3 = store.value(serverID: serverID, field: "oauth").flatMap { JSONValue.parse($0) }
        #expect(storedAfterC3?["access_token"]?.string == "fresh-gen1")
        #expect(storedAfterC3?["refresh_token"]?.string == "rt-gen1-next")
    }

    @Test("Structural invariants in MCPOAuth.swift")
    func structuralInvariants() throws {
        defer { MCPOAuth.configureForTesting() }

        let oauthText = try RepositorySource.read("Tivano/Services/MCP/MCPOAuth.swift")

        #expect(
            !oauthText.contains("private actor OAuthRefreshGate"),
            "legacy OAuthRefreshGate must be replaced by generation-scoped lock state"
        )
        #expect(oauthText.contains("private static let state = Mutex<SessionState>(SessionState())"))
        #expect(oauthText.contains("static let keychain = CredentialStore("))

        let existingNonPrivateSignatures = [
            "static func signIn(serverID: String, serverName: String, url: String) async throws",
            "static func accessToken(serverID: String) async throws -> String",
            "static func isSignedIn(serverID: String) -> Bool",
            "static func signOut(serverID: String)",
            "static func successPage(serverName: String) -> String",
            "static func failurePage(serverName: String, message: String) -> String",
        ]
        for signature in existingNonPrivateSignatures {
            #expect(
                occurrenceCount(of: signature, in: oauthText) == 1,
                "MCPOAuth.swift: expected unchanged signature \(signature) exactly once"
            )
        }

        let signOutBlock = try #require(
            RepositorySource.extractBracedBlock(in: oauthText, marker: "static func signOut(serverID: String)")
        )
        for marker in [
            "state.withLock",
            "state.generations[serverID]",
            "state.removeRefreshes(for: serverID)",
            "state.credentialStore.delete(serverID, \"oauth\")",
            "state.credentialStore.delete(serverID, \"oauth-client\")",
        ] {
            #expect(signOutBlock.contains(marker), "MCPOAuth.signOut missing \(marker)")
        }

        let accessTokenBlock = try #require(
            RepositorySource.extractBracedBlock(
                in: oauthText,
                marker: "static func accessToken(serverID: String) async throws -> String"
            )
        )
        for marker in [
            "state.withLock",
            "state.credentialStore.read(serverID, \"oauth\")",
            "let generation = state.generations[serverID] ?? 0",
            "RefreshKey(serverID: serverID, generation: generation)",
        ] {
            #expect(accessTokenBlock.contains(marker), "MCPOAuth.accessToken missing \(marker)")
        }

        let performRefreshBlock = try #require(
            RepositorySource.extractBracedBlock(in: oauthText, marker: "private static func performRefresh(")
        )
        for marker in [
            "state.withLock",
            "(state.generations[serverID] ?? 0) == expectedGeneration",
            "state.credentialStore.read(serverID, \"oauth\") == expectedStored",
            "throw MCPOAuthError.signedOut",
        ] {
            #expect(performRefreshBlock.contains(marker), "MCPOAuth.performRefresh missing \(marker)")
        }

        let postFormBlock = try #require(
            RepositorySource.extractBracedBlock(in: oauthText, marker: "private static func postForm(")
        )
        #expect(postFormBlock.contains("URLSession.shared.data(for: request)"))
    }
}
