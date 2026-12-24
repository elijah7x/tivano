import Foundation
import Testing

@Suite("MCPHTTPSessionRecovery")
struct MCPHTTPSessionRecoveryTests {
    private struct MappedHTTPStatusError: Error, Equatable, CustomStringConvertible, Sendable {
        let status: Int
        var description: String { "The server answered \(status)." }
    }

    /// Deterministic in-process HTTP transport for driving `MCPHTTPSessionRecovery`.
    private actor MockTransport {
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

    @Test("Concurrent stale 404 recovery shares one initialize and late stale 404 preserves newer session")
    func concurrentStaleRecoveryAndLateStale404() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        let initial = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        #expect(initial == "warmup@s1")
        let initialInitCount = await transport.initializeCount
        #expect(initialInitCount == 1)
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

        #expect(listed == "tools/list@s2")
        #expect(called == "tools/call@s2")
        let initCountAfterConcurrent = await transport.initializeCount
        let generationAfterConcurrent = await recovery.currentGeneration
        let listAttempts = await transport.attempts(for: "tools/list")
        let callAttempts = await transport.attempts(for: "tools/call")
        #expect(
            initCountAfterConcurrent == 2,
            "two concurrent stale requests must share one re-initialize; got \(initCountAfterConcurrent)"
        )
        #expect(
            generationAfterConcurrent == generationBefore,
            "session recovery must not bump generation"
        )
        #expect(listAttempts == ["s1", "s2"])
        #expect(callAttempts == ["s1", "s2"])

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

        let fastReply: String
        do {
            let waitDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while await transport.attempts(for: "late/call").isEmpty, ContinuousClock.now < waitDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            let lateAttempts = await transport.attempts(for: "late/call")
            #expect(
                lateAttempts == ["s2"],
                "late request did not enter transport with stale s2"
            )

            fastReply = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "fast/list", sessionID: session) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
        } catch {
            await transport.releaseLateHold()
            lateTask.cancel()
            throw error
        }

        #expect(fastReply == "fast/list@s3")
        let initCountAfterFast = await transport.initializeCount
        #expect(initCountAfterFast == 3)

        await transport.releaseLateHold()
        let lateReply = try await lateTask.value
        let initCountAfterLate = await transport.initializeCount
        let generationAfterLate = await recovery.currentGeneration
        #expect(lateReply == "late/call@s3")
        #expect(
            initCountAfterLate == 3,
            "late stale 404 must not invalidate newer session s3; got \(initCountAfterLate) initializes"
        )
        #expect(
            generationAfterLate == generationBefore,
            "late stale 404 recovery must not bump generation"
        )
    }

    @Test("tools/list and tools/call are retried once after stale 404")
    func toolsListAndToolsCallRetriedOnce() async throws {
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
        #expect(listed == "tools/list@s2")
        let listAttempts = await transport.attempts(for: "tools/list")
        let listInitCount = await transport.initializeCount
        #expect(listAttempts == ["s1", "s2"])
        #expect(listInitCount == 2)

        await transport.dropSession()
        let called = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/call", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        #expect(called == "tools/call@s3")
        let callAttempts = await transport.attempts(for: "tools/call")
        let callInitCount = await transport.initializeCount
        #expect(callAttempts == ["s2", "s3"])
        #expect(callInitCount == 3)
    }

    @Test("Second 404 after re-initialize surfaces MappedHTTPStatusError without extra retry")
    func second404SurfacesError() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        _ = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )

        await transport.dropSession()
        await transport.setAlwaysRejectAfterInit(true)

        await #expect(throws: MappedHTTPStatusError(status: 404)) {
            _ = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
        }

        let secondAttempts = await transport.attempts(for: "tools/call")
        let secondInitCount = await transport.initializeCount
        #expect(secondAttempts == ["s1", "s2"])
        #expect(secondInitCount == 2)
    }

    @Test("Non-404 statuses surface unchanged and preserve cached session s1")
    func non404StatusesUnchanged() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()

        _ = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )

        for status in [400, 401, 403, 500, 502, 503] {
            #expect(
                !MCPHTTPSessionRecovery.isSessionExpired(status: status, sessionID: "s1"),
                "status \(status) must not be treated as session expiry"
            )
            await transport.clearAttempts(for: "tools/call")
            await transport.setForcedStatus(status)

            await #expect(throws: MappedHTTPStatusError(status: status)) {
                _ = try await recovery.perform(
                    initialize: { try await transport.initialize() },
                    send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                    mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
                )
            }

            let non404Attempts = await transport.attempts(for: "tools/call")
            let non404InitCount = await transport.initializeCount
            #expect(non404Attempts == ["s1"])
            #expect(non404InitCount == 1)
        }

        // Session s1 must still be intact after non-404 errors.
        await transport.setForcedStatus(nil)
        let afterReply = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "tools/list", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        #expect(afterReply == "tools/list@s1")
        let finalInitCount = await transport.initializeCount
        #expect(finalInitCount == 1)
    }

    @Test("404 without session ID surfaces unchanged and nil-session expired refuses retry")
    func status404WithoutSessionUnchanged() async throws {
        let recovery = MCPHTTPSessionRecovery()
        let transport = MockTransport()
        await transport.setIssueSessions(false)

        let warmup = try await recovery.perform(
            initialize: { try await transport.initialize() },
            send: { session in try await transport.send(method: "warmup", sessionID: session) },
            mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
        )
        #expect(warmup == "warmup@none")
        #expect(
            !MCPHTTPSessionRecovery.isSessionExpired(status: 404, sessionID: nil),
            "404 without a session must not classify as expired"
        )

        await transport.setForcedStatus(404)
        await #expect(throws: MappedHTTPStatusError(status: 404)) {
            _ = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { session in try await transport.send(method: "tools/call", sessionID: session) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
        }

        let noSessionAttempts = await transport.attempts(for: "tools/call")
        let noSessionInitCount = await transport.initializeCount
        #expect(noSessionAttempts == [nil])
        #expect(noSessionInitCount == 1)

        // Defense-in-depth: even if `.expired` were thrown with a nil session, perform refuses to retry.
        await #expect(throws: MappedHTTPStatusError(status: 404)) {
            let _: String = try await recovery.perform(
                initialize: { try await transport.initialize() },
                send: { _ in throw MCPHTTPSessionError.expired(status: 404) },
                mapExpiredStatus: { MappedHTTPStatusError(status: $0) }
            )
        }
        let defensiveInitCount = await transport.initializeCount
        #expect(defensiveInitCount == 1)
    }

    @Test("Structural wiring guards for MCPHTTPSessionRecovery and MCPClient")
    func structuralWiringGuards() throws {
        let recoveryText = try RepositorySource.read("Tivano/Services/MCP/MCPHTTPSessionRecovery.swift")
        let hubText = try RepositorySource.read("Tivano/Services/MCP/MCPHub.swift")

        let recoveryMarkers = [
            "enum MCPHTTPSessionError: Error, Sendable, Equatable",
            "actor MCPHTTPSessionRecovery",
            "nonisolated static func isSessionExpired(status: Int, sessionID: String?) -> Bool",
            "func invalidateIfCurrent(_ failedSession: String)",
            "func perform<Reply: Sendable>(",
        ]
        for marker in recoveryMarkers {
            #expect(recoveryText.contains(marker), "MCPHTTPSessionRecovery.swift missing marker: \(marker)")
        }

        let recoveryActor = try #require(
            RepositorySource.extractBracedBlock(in: recoveryText, marker: "actor MCPHTTPSessionRecovery")
        )
        for methodMarker in [
            "func ensureSession(",
            "private func runInitialize(",
            "func perform<Reply: Sendable>(",
        ] {
            let block = try #require(
                RepositorySource.extractBracedBlock(in: recoveryActor, marker: methodMarker),
                "MCPHTTPSessionRecovery.swift missing unique block for \(methodMarker)"
            )
            #expect(
                !block.contains("generation = UUID()"),
                "MCPHTTPSessionRecovery.swift: \(methodMarker) must not bump generation"
            )
        }

        let client = try #require(
            RepositorySource.extractBracedBlock(in: hubText, marker: "private actor MCPClient")
        )
        #expect(
            client.contains("private let httpSession = MCPHTTPSessionRecovery()"),
            "MCPClient must hold private let httpSession = MCPHTTPSessionRecovery()"
        )
        #expect(
            !client.contains("private func ensureHTTP("),
            "legacy ensureHTTP should be delegated to MCPHTTPSessionRecovery"
        )

        let stopBlock = try #require(
            RepositorySource.extractBracedBlock(in: client, marker: "func stop() async")
        )
        #expect(stopBlock.contains("await httpSession.stop()"))

        let httpRPC = try #require(
            RepositorySource.extractBracedBlock(in: client, marker: "private func httpRPC(")
        )
        #expect(httpRPC.contains("httpSession.perform("))
        #expect(!httpRPC.contains("generation = UUID()"))

        let initHTTP = try #require(
            RepositorySource.extractBracedBlock(in: client, marker: "private func initializeHTTP(")
        )
        #expect(initHTTP.contains("catch MCPHTTPSessionError.expired"))
        #expect(!initHTTP.contains("generation = UUID()"))

        let postBlock = try #require(
            RepositorySource.extractBracedBlock(in: client, marker: "private func post(")
        )
        for required in [
            "MCPHTTPSessionRecovery.isSessionExpired(status: status, sessionID: sessionID)",
            "throw MCPHTTPSessionError.expired(status: status)",
            "throw Self.httpStatusError(status)",
        ] {
            #expect(postBlock.contains(required), "MCPClient.post missing \(required)")
        }
        #expect(!postBlock.contains("generation = UUID()"))

        let statusError = try #require(
            RepositorySource.extractBracedBlock(in: client, marker: "private nonisolated static func httpStatusError(")
        )
        #expect(
            statusError.contains("\"The server answered %lld.\""),
            "httpStatusError must preserve \"The server answered %lld.\""
        )
    }
}
