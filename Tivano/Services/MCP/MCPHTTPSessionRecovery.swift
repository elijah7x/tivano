import Foundation
import Synchronization

/// Cancels only this waiter, leaving a shared initialization task owned by its client.
final class MCPInitializationWaiter<Value: Sendable>: Sendable {
    private struct State {
        var cancelled = false
        var continuation: CheckedContinuation<Value, Error>?
    }
    private let state = Mutex(State())

    func value(of task: Task<Value, Error>) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { state in
                    guard !state.cancelled else { return true }
                    state.continuation = continuation
                    return false
                }
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                Task {
                    let result = await task.result
                    let waiting = self.state.withLock { state in
                        let waiting = state.continuation
                        state.continuation = nil
                        return waiting
                    }
                    waiting?.resume(with: result)
                }
            }
        } onCancel: {
            let waiting = self.state.withLock { state in
                state.cancelled = true
                let waiting = state.continuation
                state.continuation = nil
                return waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }
}

/// Internal signal that an HTTP MCP request carrying an `Mcp-Session-Id` header
/// received HTTP 404, meaning the server dropped the session before dispatching.
enum MCPHTTPSessionError: Error, Sendable, Equatable {
    case expired(status: Int)
}

/// Manages Streamable HTTP session state and single-retry recovery after an expired
/// session (HTTP 404 while carrying `Mcp-Session-Id`).
///
/// Concurrent requests that hit a stale session invalidate it only if it is still the
/// cached session, then share one `initialize` handshake through `initialization` without
/// bumping `generation` (which is reserved for `stop()`).
actor MCPHTTPSessionRecovery {
    private var initialized = false
    private var sessionID: String?
    private var generation = UUID()
    private var stopped = false
    private var initialization: Task<String?, Error>?

    /// Per MCP Streamable HTTP, status 404 on a request carrying `Mcp-Session-Id`
    /// indicates the session expired and the request was not dispatched.
    nonisolated static func isSessionExpired(status: Int, sessionID: String?) -> Bool {
        status == 404 && sessionID != nil
    }

    var currentGeneration: UUID { generation }

    func stop() {
        stopped = true
        generation = UUID()
        initialization?.cancel()
        initialization = nil
        initialized = false
        sessionID = nil
    }

    func ensureSession(
        initialize: @escaping @Sendable () async throws -> String?
    ) async throws -> String? {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
        if initialized { return sessionID }
        let task: Task<String?, Error>
        let epoch = generation
        if let existing = initialization {
            task = existing
        } else {
            task = Task { try await self.runInitialize(generation: epoch, initialize: initialize) }
            initialization = task
        }
        let session = try await MCPInitializationWaiter<String?>().value(of: task)
        try Task.checkCancellation()
        guard !stopped, generation == epoch else { throw CancellationError() }
        return session
    }

    private func runInitialize(
        generation epoch: UUID,
        initialize: @escaping @Sendable () async throws -> String?
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            guard !stopped, generation == epoch else { throw CancellationError() }
            let session = try await initialize()
            try Task.checkCancellation()
            guard !stopped, generation == epoch else { throw CancellationError() }
            sessionID = session
            initialized = true
            initialization = nil
            return session
        } catch {
            if generation == epoch {
                initialized = false
                sessionID = nil
                initialization = nil
            }
            throw error
        }
    }

    /// Drops the cached session only if it is still the session that failed.
    func invalidateIfCurrent(_ failedSession: String) {
        guard initialized, sessionID == failedSession else { return }
        initialized = false
        sessionID = nil
    }

    /// Runs an HTTP RPC with a single re-initialization retry when `send` throws
    /// `MCPHTTPSessionError.expired` while carrying a session ID.
    func perform<Reply: Sendable>(
        initialize: @escaping @Sendable () async throws -> String?,
        send: @escaping @Sendable (_ sessionID: String?) async throws -> Reply,
        mapExpiredStatus: @Sendable (Int) -> Error
    ) async throws -> Reply {
        var retried = false
        while true {
            let session = try await ensureSession(initialize: initialize)
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            let epoch = generation
            do {
                let reply = try await send(session)
                try Task.checkCancellation()
                guard !stopped, generation == epoch else { throw CancellationError() }
                return reply
            } catch MCPHTTPSessionError.expired(let status) {
                try Task.checkCancellation()
                guard !stopped, generation == epoch else { throw CancellationError() }
                guard !retried, let expiredSession = session else {
                    throw mapExpiredStatus(status)
                }
                retried = true
                invalidateIfCurrent(expiredSession)
            }
        }
    }
}
