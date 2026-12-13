import Foundation

enum RPCID: Hashable, Sendable {
    case int(Int)
    case string(String)

    init?(_ value: JSONValue) {
        switch value {
        case .int(let id): self = .int(id)
        case .double(let id):
            guard let integer = Int(exactly: id) else { return nil }
            self = .int(integer)
        case .string(let id): self = .string(id)
        default: return nil
        }
    }

    var json: JSONValue {
        switch self {
        case .int(let id): .int(id)
        case .string(let id): .string(id)
        }
    }

    var key: String {
        switch self {
        case .int(let id): String(id)
        case .string(let id): id
        }
    }
}

struct RPCError: LocalizedError, Sendable {
    enum LocalCloseKind: Equatable, Sendable {
        case invalidJSON
        case invalidEnvelope
        case outputBacklog
        case exited(Int32?)
        case notRunning
    }

    var code: Int
    var message: String
    var data: JSONValue?
    var isLocalClose: Bool = false
    var localCloseKind: LocalCloseKind? = nil

    init(
        code: Int,
        message: String,
        data: JSONValue? = nil,
        isLocalClose: Bool = false,
        localCloseKind: LocalCloseKind? = nil
    ) {
        self.code = code
        self.message = message
        self.data = data
        self.isLocalClose = isLocalClose
        self.localCloseKind = localCloseKind
    }

    var errorDescription: String? { message }
}

/// JSON-RPC 2.0 over a stdio process. Codex omits the `jsonrpc` member, ACP agents require it.
@MainActor
final class JSONRPCConnection {
    var onNotification: ((String, JSONValue) -> Void)?
    var onRequest: ((RPCID, String, JSONValue) -> Void)?
    var onClose: ((String) -> Void)?

    private(set) var isClosed = false
    private let process: StdioProcess
    private let sendsVersion: Bool
    private let strictResponses: Bool
    private var protocolFailure: String?
    private var nextID = 1
    private var pending: [RPCID: CheckedContinuation<JSONValue, Error>] = [:]
    private var readTask: Task<Void, Never>?
    private var currentFrameHold: StdioProcess.BacklogHold?

    init(process: StdioProcess, sendsVersion: Bool, strictResponses: Bool = false) {
        self.process = process
        self.sendsVersion = sendsVersion
        self.strictResponses = strictResponses
    }

    private nonisolated static let maxBatchFrames = 256
    private nonisolated static let maxBatchDuration: Duration = .milliseconds(4)

    func start() throws {
        try process.start()
        let frames = process.messages.frames
        readTask = Task { [weak self] in
            var iterator = frames.makeAsyncIterator()
            var sliceStart = ContinuousClock.now
            var sliceCount = 0
            while let batch = await iterator.nextBatch(maxCount: Self.maxBatchFrames) {
                if batch.didSuspend {
                    sliceStart = ContinuousClock.now
                    sliceCount = 0
                }
                for index in batch.frames.indices {
                    let frame = batch.frames[index]
                    guard let self else {
                        for remaining in batch.frames[index...] { remaining.release() }
                        return
                    }
                    if self.isClosed || self.process.failureReason != nil {
                        for remaining in batch.frames[index...] { remaining.release() }
                        self.didClose()
                        return
                    }
                    self.handle(frame)
                    sliceCount += 1
                    if index + 1 < batch.frames.count, !self.isClosed, self.process.failureReason == nil, ContinuousClock.now - sliceStart >= Self.maxBatchDuration {
                        await Task.yield()
                        sliceStart = ContinuousClock.now
                        sliceCount = 0
                    }
                }
                if let self, self.isClosed || self.process.failureReason != nil {
                    self.didClose()
                    return
                }
                if batch.hasMore || sliceCount >= Self.maxBatchFrames || ContinuousClock.now - sliceStart >= Self.maxBatchDuration {
                    await Task.yield()
                    sliceStart = ContinuousClock.now
                    sliceCount = 0
                }
            }
            self?.didClose()
        }
    }

    /// Transfers the current notification or request frame's backlog hold to the caller.
    /// Valid only synchronously inside `onNotification` or `onRequest`.
    func holdCurrentFrame() -> StdioProcess.BacklogHold? {
        let hold = currentFrameHold
        currentFrameHold = nil
        return hold
    }

    func request(_ method: String, _ params: JSONValue = .null) async throws -> JSONValue {
        if isClosed {
            throw RPCError(
                code: -32000,
                message: AppText.localized("The agent process is not running."),
                isLocalClose: true,
                localCloseKind: .notRunning
            )
        }
        let id = RPCID.int(nextID)
        nextID += 1
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                write(["id": id.json, "method": .string(method), "params": params])
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    func notify(_ method: String, _ params: JSONValue = .null) {
        write(["method": .string(method), "params": params])
    }

    func respond(to id: RPCID, result: JSONValue, completion: (@MainActor (Bool) -> Void)? = nil) {
        write(["id": id.json, "result": result], completion: completion)
    }

    func respond(to id: RPCID, errorCode code: Int, message: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        write(["id": id.json, "error": ["code": .int(code), "message": .string(message)]], completion: completion)
    }

    func close() {
        process.terminate()
        didClose()
    }

    func closeAndWait(timeout: TimeInterval) async {
        close()
        await process.terminateAndWait(timeout: timeout)
    }

    private func write(_ message: [String: JSONValue], completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !isClosed else { completion?(false); return }
        var message = message
        if message["params"] == .null { message.removeValue(forKey: "params") }
        if sendsVersion { message["jsonrpc"] = "2.0" }
        process.send(.object(message)) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                if !succeeded { self?.didClose() }
                completion?(succeeded)
            }
        }
    }

    private func handle(_ frame: StdioProcess.MessageStream.Frame) {
        var unclaimedHold: StdioProcess.BacklogHold? = frame.hold
        defer { unclaimedHold?.release() }

        let message = frame.value
        if strictResponses, !Self.isValidEnvelope(message) {
            unclaimedHold?.release()
            unclaimedHold = nil
            protocolFailure = AppText.localized("The agent sent an invalid JSON-RPC message.")
            process.terminate()
            didClose()
            return
        }
        guard let object = message.object else { return }
        if let method = object["method"]?.string {
            let params = object["params"] ?? .null
            if let rawID = object["id"], let id = RPCID(rawID) {
                if let onRequest {
                    currentFrameHold = unclaimedHold
                    unclaimedHold = nil
                    defer {
                        currentFrameHold?.release()
                        currentFrameHold = nil
                    }
                    onRequest(id, method, params)
                } else {
                    respond(to: id, errorCode: -32601, message: "Method not found")
                }
            } else if let onNotification {
                currentFrameHold = unclaimedHold
                unclaimedHold = nil
                defer {
                    currentFrameHold?.release()
                    currentFrameHold = nil
                }
                onNotification(method, params)
            }
            return
        }
        guard let rawID = object["id"] else { return }
        if rawID == .null {
            // A server that never read the request's id answers an error with `"id":
            // null`. With one request in flight it can only be that request's answer.
            guard let error = object["error"], !error.isNull else { return }
            let failure = Self.rpcError(error)
            if pending.count == 1, let only = pending.first {
                pending.removeValue(forKey: only.key)
                only.value.resume(throwing: failure)
            } else {
                NSLog("Tivano ignored a JSON-RPC error with a null response id (code %d): %@", failure.code, failure.message)
            }
            return
        }
        guard let id = RPCID(rawID), let continuation = pending.removeValue(forKey: id) else { return }
        if let error = object["error"], !error.isNull {
            continuation.resume(throwing: Self.rpcError(error))
        } else {
            continuation.resume(returning: object["result"] ?? .null)
        }
    }

    /// Opt-in validation leaves legacy CLI dialects unchanged. Unknown methods and late
    /// responses remain forward-compatible; malformed envelopes do not become null results.
    private static func isValidEnvelope(_ message: JSONValue) -> Bool {
        guard let object = message.object, object["jsonrpc"]?.string == "2.0" else { return false }
        if let method = object["method"]?.string {
            guard !method.isEmpty, object["result"] == nil, object["error"] == nil else { return false }
            return object["id"].map { RPCID($0) != nil } ?? true
        }
        let hasResult = object["result"] != nil
        let error = object["error"]
        let hasError = error != nil && error != .null
        // An error may answer with `"id": null` when the request's own id was never read.
        guard let id = object["id"], RPCID(id) != nil || (id == .null && hasError) else { return false }
        guard hasResult != hasError else { return false }
        return !hasError || (error?["code"]?.int != nil && error?["message"]?.string != nil)
    }

    private static func rpcError(_ error: JSONValue) -> RPCError {
        RPCError(
            code: error["code"]?.int ?? -32603,
            message: error["message"]?.string ?? "The agent returned an error.",
            data: error["data"]
        )
    }

    private func didClose() {
        guard !isClosed else { return }
        isClosed = true
        let localCloseKind: RPCError.LocalCloseKind
        if protocolFailure != nil {
            localCloseKind = .invalidEnvelope
        } else if process.failureReason == AppText.localized("The agent sent invalid JSON on its protocol output.") {
            localCloseKind = .invalidJSON
        } else if process.failureReason == AppText.localized("The agent output backlog exceeded 256 MB.") {
            localCloseKind = .outputBacklog
        } else {
            localCloseKind = .exited(process.exitStatus)
        }
        var tail = protocolFailure ?? process.failureReason ?? process.errorTail.trimmed
        if strictResponses, tail.isEmpty, let status = process.exitStatus, status != 0 {
            tail = String(format: AppText.localized("The agent exited with status %d."), status)
        }
        let failure = RPCError(
            code: -32000,
            message: tail.isEmpty ? AppText.localized("The agent process exited.") : tail,
            isLocalClose: true,
            localCloseKind: localCloseKind
        )
        let waiting = Array(pending.values)
        pending.removeAll()
        for continuation in waiting { continuation.resume(throwing: failure) }
        onClose?(tail)
    }
}

extension RPCError {
    init(code: Int, message: String) {
        self.init(code: code, message: message, data: nil)
    }
}

/// Runs a session's incoming protocol events on the main actor one at a time in arrival order,
/// releasing each operation's backlog hold once it finishes or is dropped.
@MainActor
final class SessionEventQueue {
    private struct Entry {
        let operation: @MainActor () async -> Void
        let hold: StdioProcess.BacklogHold?
    }

    private var entries: [Entry?] = []
    private var head = 0
    private var isCancelled = false
    private(set) var task: Task<Void, Never>?

    isolated deinit {
        cancel()
    }

    func enqueue(
        hold: StdioProcess.BacklogHold? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) {
        guard !isCancelled else {
            hold?.release()
            return
        }
        entries.append(Entry(operation: operation, hold: hold))
        guard task == nil else { return }
        task = Task { [weak self] in
            await self?.drain()
        }
    }

    /// Waits for the currently draining queue task to finish.
    func drainCurrent() async {
        await task?.value
    }

    /// Permanently cancels the queue, drops queued operations, releases their holds,
    /// and cancels any running drain task. Later enqueues release their holds at once
    /// and never run.
    func cancel() {
        isCancelled = true
        for index in head..<entries.count {
            entries[index]?.hold?.release()
        }
        entries.removeAll()
        head = 0
        task?.cancel()
    }

    private func drain() async {
        defer { task = nil }
        while !isCancelled, !Task.isCancelled, head < entries.count {
            let entry = entries[head]
            entries[head] = nil
            head += 1
            if head == entries.count {
                entries.removeAll(keepingCapacity: entries.capacity <= 256)
                head = 0
            } else if head >= 64, head * 2 >= entries.count {
                entries.removeFirst(head)
                head = 0
            }
            guard let entry else { continue }
            defer { entry.hold?.release() }
            await entry.operation()
        }
    }
}
