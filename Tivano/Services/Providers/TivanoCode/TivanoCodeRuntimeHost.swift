import Foundation
import OSLog
import Synchronization

/// Why the Tivano Code runtime could not take a session.
enum TivanoCodeRuntimeError: LocalizedError {
    case unavailable
    case handshakeFailed(String?)
    case unsupportedProtocol(Int?)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            String(localized: "The Tivano Code runtime is missing from this copy of Tivano.")
        case .handshakeFailed(let detail):
            [String(localized: "The Tivano Code runtime did not answer when it started."), detail]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        case .unsupportedProtocol:
            String(localized: "The Tivano Code runtime does not match this version of Tivano.")
        }
    }
}

/// The one `tivano-code-runtime` process that hosts every Tivano Code session of
/// the app (see `docs/architecture/tivano-code-runtime.md`).
///
/// Launched on the first session and checked with a `hello` handshake; each session talks
/// to it through a `TivanoCodeRuntimeChannel`, and the host routes every line the runtime
/// writes by its `session` field. The process ends five minutes after its last session
/// closes, or when the app quits; when it exits on its own every open channel closes with
/// its status, and the next session launches a new one.
@MainActor
final class TivanoCodeRuntimeHost {
    static let shared = TivanoCodeRuntimeHost()

    nonisolated static let protocolVersion = 1
    nonisolated static let handshakeTimeout: Duration = .seconds(15)
    nonisolated static let idleTimeout: Duration = .seconds(300)
    private nonisolated static let log = Logger(subsystem: "dev.tivano.Tivano", category: "tivano-code-runtime")

    /// The runtime binary: `TIVANO_CODE_RUNTIME` when it names an absolute executable path
    /// (checks and development), else the copy in the app bundle's `Contents/Helpers`.
    nonisolated static var executableURL: URL? {
        let fileManager = FileManager.default
        if let override = ProcessInfo.processInfo.environment["TIVANO_CODE_RUNTIME"],
           override.hasPrefix("/"), fileManager.isExecutableFile(atPath: override) {
            return URL(fileURLWithPath: override)
        }
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("tivano-code-runtime")
        return fileManager.isExecutableFile(atPath: bundled.path) ? bundled : nil
    }

    nonisolated static var isAvailable: Bool { executableURL != nil }

    /// Everything Tivano Code keeps on disk.
    nonisolated static var storageDirectory: URL {
        StoragePaths.root.appendingPathComponent("tivano-code", isDirectory: true)
    }

    /// Pi's agent directory (`PI_CODING_AGENT_DIR`), apart from the user's own `~/.pi/agent`.
    nonisolated static var agentDirectory: URL {
        storageDirectory.appendingPathComponent("pi-agent", isDirectory: true)
    }

    /// One launch of the runtime: its process, its open channels by session id, and the
    /// host-level requests waiting for their response.
    @MainActor
    private final class Connection {
        let id = UUID()
        let process: StdioProcess
        let pending = PendingReplies()
        var channels: [String: TivanoCodeRuntimeChannel] = [:]
        var readTask: Task<Void, Never>?
        var exited = false

        init(process: StdioProcess) {
            self.process = process
        }

        var isAlive: Bool { !exited && process.isRunning }
    }

    private var connection: Connection?
    private var launching: Task<Connection, Error>?
    /// The process of a launch still in its handshake, so a quit can end it too.
    private var launchingProcess: StdioProcess?
    private var idleTask: Task<Void, Never>?
    private var requestCounter = 0

    private init() {}

    /// Opens a channel for one session, launching the runtime first when none is running.
    /// `environment` is the provider environment of the session that launches it; the
    /// runtime's own variables are added here.
    func openChannel(sessionID: String, environment: [String: String]) async throws -> TivanoCodeRuntimeChannel {
        let connection = try await connect(environment: environment)
        guard connection.isAlive else {
            throw TivanoCodeRuntimeError.handshakeFailed(TextCleanup.lastLines(connection.process.errorTail))
        }
        idleTask?.cancel()
        idleTask = nil
        // A channel still registered under this id belongs to a session that was never
        // stopped: it is closed here (without a `close_session`, which would close the new one).
        connection.channels[sessionID]?.finish(exitStatus: 0)
        let connectionID = connection.id
        let channel = TivanoCodeRuntimeChannel(sessionID: sessionID, process: connection.process) { closed in
            Task { @MainActor in
                TivanoCodeRuntimeHost.shared.channelDidClose(closed, connectionID: connectionID)
            }
        }
        connection.channels[sessionID] = channel
        return channel
    }

    /// Ends the runtime now (the app is quitting).
    func shutdown() {
        idleTask?.cancel()
        idleTask = nil
        launching?.cancel()
        launching = nil
        let processes = [connection?.process, launchingProcess].compactMap { $0 }
        connection = nil
        launchingProcess = nil
        for process in processes {
            process.terminate()
            // `terminate` closes stdin and signals on queues that may not run before the app
            // exits; the runtime itself gets its SIGTERM now.
            let pid = process.processIdentifier
            if process.isRunning, pid > 1 { kill(pid, SIGTERM) }
        }
    }

    // MARK: - Launch

    private func connect(environment: [String: String]) async throws -> Connection {
        if let connection, connection.isAlive { return connection }
        if let launching { return try await launching.value }
        let task = Task { try await self.launch(environment: environment) }
        launching = task
        defer {
            if launching == task { launching = nil }
        }
        return try await task.value
    }

    private func launch(environment: [String: String]) async throws -> Connection {
        guard let executable = Self.executableURL else { throw TivanoCodeRuntimeError.unavailable }
        let agentDirectory = Self.agentDirectory
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)

        var environment = environment
        environment["PI_OFFLINE"] = "1"
        environment["PI_SKIP_VERSION_CHECK"] = "1"
        environment["PI_CODING_AGENT_DIR"] = agentDirectory.path
        let process = StdioProcess(
            executable: executable,
            arguments: [],
            directory: Self.storageDirectory,
            environment: environment,
            framing: .lines
        )
        try process.start()
        launchingProcess = process
        defer {
            if launchingProcess === process { launchingProcess = nil }
        }

        let connection = Connection(process: process)
        let messages = process.messages
        connection.readTask = Task {
            for await message in messages {
                self.route(message, on: connection)
            }
            let status = await process.waitForExit()
            self.connectionDidExit(connection, status: status)
        }

        requestCounter += 1
        let helloID = "host-\(requestCounter)"
        let reply = (try? await connection.pending.register(helloID, timeout: Self.handshakeTimeout, timeoutValue: .null) {
            process.send(["type": .string("hello"), "id": .string(helloID)], completion: nil)
        }) ?? .null
        let answered = connection.isAlive && !Task.isCancelled && reply["success"]?.bool == true
        let version = reply["data"]?["protocol"]?.int
        guard answered, version == Self.protocolVersion else {
            process.terminate()
            if answered {
                Self.log.error("Tivano Code runtime speaks protocol \(version ?? -1, privacy: .public), not \(Self.protocolVersion, privacy: .public)")
                throw TivanoCodeRuntimeError.unsupportedProtocol(version)
            }
            throw TivanoCodeRuntimeError.handshakeFailed(TextCleanup.lastLines(process.errorTail))
        }

        // An earlier runtime that died without its exit being handled yet is cleaned up by its
        // own read task (`connectionDidExit`), which leaves this one alone.
        self.connection = connection
        return connection
    }

    // MARK: - Routing

    private func route(_ message: JSONValue, on connection: Connection) {
        if let session = message["session"]?.string {
            // Lines for a session that already closed (its `close_session` response) are dropped.
            connection.channels[session]?.deliver(message)
            return
        }
        switch message["type"]?.string {
        case "response":
            if let id = message["id"]?.string { connection.pending.resolve(id, message) }
        case "runtime_error":
            Self.log.error("Tivano Code runtime: \(message["message"]?.string ?? "error", privacy: .public)")
        default:
            break
        }
    }

    private func connectionDidExit(_ connection: Connection, status: Int32) {
        connection.exited = true
        connection.pending.resolveAll(.null)
        let channels = Array(connection.channels.values)
        connection.channels.removeAll()
        for channel in channels { channel.finish(exitStatus: status) }
        guard self.connection === connection else { return }
        self.connection = nil
        idleTask?.cancel()
        idleTask = nil
    }

    private func channelDidClose(_ channel: TivanoCodeRuntimeChannel, connectionID: UUID) {
        guard let connection, connection.id == connectionID,
              connection.channels[channel.sessionID] === channel else { return }
        connection.channels.removeValue(forKey: channel.sessionID)
        if connection.channels.isEmpty { scheduleIdleStop(connection) }
    }

    /// Ends the runtime once it has had no session for `idleTimeout`, unless one opens.
    private func scheduleIdleStop(_ connection: Connection) {
        idleTask?.cancel()
        let connectionID = connection.id
        idleTask = Task {
            try? await Task.sleep(for: Self.idleTimeout)
            guard !Task.isCancelled else { return }
            guard let current = self.connection, current.id == connectionID, current.channels.isEmpty else { return }
            self.idleTask = nil
            self.connection = nil
            current.process.terminate()
        }
    }
}

/// One session's channel to the shared Tivano Code runtime.
///
/// Every line it sends carries the session's id; the host hands it the lines the runtime
/// writes for that id. Closing it sends `close_session` once; the runtime exiting closes it
/// with the runtime's exit status.
final class TivanoCodeRuntimeChannel: RPCChannel {
    private struct State {
        var closed = false
        var exitStatus: Int32?
        var failureReason: String?
        var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    }

    let sessionID: String
    let messages: AsyncStream<JSONValue>
    private let continuation: AsyncStream<JSONValue>.Continuation
    private let process: StdioProcess
    private let onClose: @Sendable (TivanoCodeRuntimeChannel) -> Void
    private let state = Mutex(State())

    init(sessionID: String, process: StdioProcess, onClose: @escaping @Sendable (TivanoCodeRuntimeChannel) -> Void) {
        self.sessionID = sessionID
        self.process = process
        self.onClose = onClose
        let stream = AsyncStream.makeStream(of: JSONValue.self)
        messages = stream.stream
        continuation = stream.continuation
    }

    var isRunning: Bool { !isClosed && process.isRunning }

    /// This channel's failure reason (when it failed locally) followed by the shared
    /// runtime's diagnostics.
    var errorTail: String {
        let sharedTail = process.errorTail
        guard let reason = state.withLock({ $0.failureReason }) else { return sharedTail }
        return sharedTail.isEmpty ? reason : "\(reason)\n\(sharedTail)"
    }

    private var isClosed: Bool { state.withLock { $0.closed } }

    func send(_ message: JSONValue, completion: ((Bool) -> Void)?) {
        guard !isClosed, case .object(var fields) = message else {
            completion?(false)
            return
        }
        fields["session"] = .string(sessionID)
        writeLine(JSONValue.object(fields).data() + Data([0x0A]), completion: completion)
    }

    func write(_ data: Data, completion: ((Bool) -> Void)?) {
        guard !isClosed, let line = Self.line(data, injectingSession: sessionID) else {
            completion?(false)
            return
        }
        writeLine(line, completion: completion)
    }

    func terminate() {
        closeChannel(status: 0, notifyRuntime: true, notifyHost: true)
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { waiter in
            let status: Int32? = state.withLock { state in
                if let status = state.exitStatus { return status }
                state.exitWaiters.append(waiter)
                return nil
            }
            if let status { waiter.resume(returning: status) }
        }
    }

    /// A line the runtime wrote for this session.
    func deliver(_ message: JSONValue) {
        continuation.yield(message)
    }

    /// Closes the channel from the host's side (the runtime exited): no `close_session`.
    func finish(exitStatus: Int32) {
        closeChannel(status: exitStatus, notifyRuntime: false, notifyHost: false)
    }

    private func writeLine(_ line: Data, completion: ((Bool) -> Void)?) {
        guard !process.tryWrite(line, completion: completion) else { return }
        guard process.isRunning else { return }
        closeChannel(
            status: 1,
            failureReason: AppText.localized("The agent input queue exceeded 32 MB or the connection closed."),
            notifyRuntime: true,
            notifyHost: true
        )
    }

    private func closeChannel(
        status: Int32,
        failureReason: String? = nil,
        notifyRuntime: Bool,
        notifyHost: Bool
    ) {
        guard let waiters = close(status: status, failureReason: failureReason) else { return }
        if notifyRuntime, process.isRunning {
            sendCloseSession()
        }
        continuation.finish()
        for waiter in waiters { waiter.resume(returning: status) }
        if notifyHost { onClose(self) }
    }

    private func sendCloseSession() {
        let message: JSONValue = [
            "type": .string("close_session"),
            "id": .string("close-" + UUID().uuidString.lowercased()),
            "session": .string(sessionID),
        ]
        _ = process.tryWrite(message.data() + Data([0x0A]), completion: nil)
    }

    /// Marks the channel closed with `status`; nil when it already was.
    private func close(status: Int32, failureReason: String? = nil) -> [CheckedContinuation<Int32, Never>]? {
        state.withLock { state in
            guard !state.closed else { return nil }
            state.closed = true
            state.exitStatus = status
            state.failureReason = failureReason
            let waiters = state.exitWaiters
            state.exitWaiters = []
            return waiters
        }
    }

    /// The encoded line with `"session"` added as its first field. A prompt line can hold
    /// megabytes of base64 images, encoded off the main actor; it is spliced rather than
    /// parsed and encoded again. Anything other than one JSON object is parsed instead.
    static func line(_ data: Data, injectingSession sessionID: String) -> Data? {
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
        var start = data.startIndex
        var end = data.endIndex
        while start < end, isSpace(data[start]) { start += 1 }
        while end > start, isSpace(data[end - 1]) { end -= 1 }
        guard end - start >= 2, data[start] == UInt8(ascii: "{"), data[end - 1] == UInt8(ascii: "}") else {
            guard case .object(var fields)? = JSONValue.parse(data) else { return nil }
            fields["session"] = .string(sessionID)
            return JSONValue.object(fields).data() + Data([0x0A])
        }
        var body = start + 1
        while body < end - 1, isSpace(data[body]) { body += 1 }
        var line = Data()
        line.reserveCapacity(end - start + sessionID.utf8.count + 16)
        line.append(UInt8(ascii: "{"))
        line.append(contentsOf: Array("\"session\":".utf8))
        line.append(JSONValue.string(sessionID).data())
        if body < end - 1 { line.append(UInt8(ascii: ",")) }
        line.append(data[body..<end])
        line.append(0x0A)
        return line
    }
}
