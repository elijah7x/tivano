import Darwin
import Foundation
import Security
import Synchronization

/// Serves the workspace coordinator's 11 tools over loopback HTTP MCP and direct in-process calls.
final class WorkspaceToolServer: @unchecked Sendable {
    static let shared = WorkspaceToolServer()

    private struct State {
        var handler: WorkspaceToolHandler?
        var server: RemoteMCPHTTPServer?
        var port: UInt16 = 0
        var startingTask: Task<URL, Error>?
        var generation: UInt64 = 0
        var tokens: [UUID: String] = [:]
    }

    private let state = Mutex(State())

    init() {}

    func setHandler(_ handler: @escaping WorkspaceToolHandler) {
        state.withLock { $0.handler = handler }
    }

    /// Starts the loopback HTTP MCP server on first use (or restarts it if it died) and returns its URL.
    func endpoint() async throws -> URL {
        enum Action {
            case ready(URL)
            case wait(Task<URL, Error>)
        }

        let (action, deadServer): (Action, RemoteMCPHTTPServer?) = state.withLock { state in
            if let server = state.server, server.isRunning, state.port != 0,
               let url = Self.endpointURL(port: state.port) {
                return (.ready(url), nil)
            }
            if let existing = state.startingTask {
                return (.wait(existing), nil)
            }
            let dead = state.server
            state.server = nil
            state.port = 0
            let generation = state.generation
            let task = Task<URL, Error> { [self] in
                try await self.startServer(generation: generation)
            }
            state.startingTask = task
            return (.wait(task), dead)
        }
        deadServer?.stop()

        switch action {
        case .ready(let url):
            return url
        case .wait(let task):
            return try await task.value
        }
    }

    /// Returns a random 256-bit bearer token for `workspaceID`, stable until revoked or app exit.
    func token(for workspaceID: UUID) -> String {
        if let existing = state.withLock({ $0.tokens[workspaceID] }) {
            return existing
        }
        let generated = Self.generateToken()
        return state.withLock { state in
            if let existing = state.tokens[workspaceID] {
                return existing
            }
            state.tokens[workspaceID] = generated
            return generated
        }
    }

    func revoke(workspaceID: UUID) {
        _ = state.withLock { $0.tokens.removeValue(forKey: workspaceID) }
    }

    func call(workspaceID: UUID, name: String, arguments: JSONValue) async -> WorkspaceToolReply {
        let parsed: WorkspaceToolCall
        do {
            parsed = try WorkspaceToolCatalog.parse(name: name, arguments: arguments)
        } catch {
            return WorkspaceToolReply(text: error.localizedDescription, isError: true)
        }
        guard let handler = state.withLock({ $0.handler }) else {
            return WorkspaceToolReply(text: "Workspace tool handler is not configured.", isError: true)
        }
        return await handler(workspaceID, parsed)
    }

    func stop() {
        let stopped: (server: RemoteMCPHTTPServer?, starting: Task<URL, Error>?) = state.withLock { state in
            state.generation &+= 1
            let result = (state.server, state.startingTask)
            state.server = nil
            state.port = 0
            state.startingTask = nil
            return result
        }
        stopped.starting?.cancel()
        stopped.server?.stop()
    }

    /// Ensures loopback traffic bypasses system proxies in both `NO_PROXY` and `no_proxy`.
    static func mergingLoopbackNoProxy(_ environment: [String: String]) -> [String: String] {
        var merged = environment
        var entries: [String] = []
        var seen: Set<String> = []
        for key in ["NO_PROXY", "no_proxy"] {
            for raw in (environment[key] ?? "").split(separator: ",") {
                let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty else { continue }
                if seen.insert(item.lowercased()).inserted {
                    entries.append(item)
                }
            }
        }
        for host in ["127.0.0.1", "localhost"] where seen.insert(host).inserted {
            entries.append(host)
        }
        let value = entries.joined(separator: ",")
        merged["NO_PROXY"] = value
        merged["no_proxy"] = value
        return merged
    }

    // MARK: - Server lifecycle

    private func startServer(generation: UInt64) async throws -> URL {
        var lastError: Error = POSIXError(.EADDRNOTAVAIL)
        for _ in 0..<5 {
            if Task.isCancelled {
                clearStartingTask(generation: generation)
                throw CancellationError()
            }
            let port = RemoteMCPHTTPServer.pickFreePort()
            guard port != 0, let url = Self.endpointURL(port: port) else {
                lastError = POSIXError(.EADDRNOTAVAIL)
                continue
            }
            let server = RemoteMCPHTTPServer(port: port) { [weak self] request in
                guard let self else { return .empty(503) }
                return await self.handleHTTP(request)
            }
            do {
                try await server.start()
                let installed: Bool = state.withLock { state in
                    guard state.generation == generation else { return false }
                    state.server = server
                    state.port = port
                    state.startingTask = nil
                    return true
                }
                guard installed else {
                    server.stop()
                    throw CancellationError()
                }
                return url
            } catch {
                server.stop()
                if Task.isCancelled || error is CancellationError {
                    clearStartingTask(generation: generation)
                    throw CancellationError()
                }
                lastError = error
            }
        }
        clearStartingTask(generation: generation)
        throw lastError
    }

    private func clearStartingTask(generation: UInt64) {
        state.withLock { state in
            if state.generation == generation {
                state.startingTask = nil
            }
        }
    }

    private static func endpointURL(port: UInt16) -> URL? {
        URL(string: "http://127.0.0.1:\(port)\(RemoteMCP.mcpPath)")
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            arc4random_buf(&bytes, bytes.count)
        }
        let hex = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            output.append(hex[Int(byte >> 4)])
            output.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - HTTP & JSON-RPC

    private func handleHTTP(_ request: RemoteHTTPRequest) async -> RemoteHTTPResponse {
        guard Self.isAllowedHost(request.header("host")) else {
            return .empty(403)
        }
        if request.header("origin") != nil {
            return .empty(403)
        }
        guard request.method == "POST" else {
            return .empty(405, headers: ["Allow": "POST"])
        }
        guard request.path == RemoteMCP.mcpPath else {
            return .empty(404)
        }
        guard let workspaceID = authenticate(request.header("authorization")) else {
            return .empty(401, headers: ["WWW-Authenticate": "Bearer"])
        }

        guard let message = JSONValue.parse(request.body) else {
            return Self.rpcError(-32700, "Parse error")
        }
        guard let object = message.object,
              object["jsonrpc"]?.string == "2.0",
              let method = object["method"]?.string else {
            return Self.rpcError(-32600, "Invalid Request; batching is unsupported")
        }
        if let id = object["id"] {
            switch id {
            case .string, .int, .double, .null:
                break
            default:
                return Self.rpcError(-32600, "Invalid request id")
            }
        }
        guard let id = object["id"] else {
            return .empty(202)
        }
        if let rawParams = object["params"], !rawParams.isNull, rawParams.object == nil {
            return Self.rpcError(-32602, "Expected object params", id: id)
        }
        let params = object["params"]?.object ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string ?? ""
            let version = RemoteMCP.protocolVersions.contains(requested) ? requested : RemoteMCP.protocolVersions[0]
            return Self.reply([
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": [
                    "name": .string(RemoteMCP.serverName),
                    "title": "Tivano",
                    "version": .string(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"),
                ],
            ], id: id)

        case "ping":
            return Self.reply([:], id: id)

        case "tools/list":
            return Self.reply(["tools": .array(WorkspaceToolCatalog.mcpToolsList)], id: id)

        case "tools/call":
            guard let name = params["name"]?.string else {
                return Self.rpcError(-32602, "Missing tool name", id: id)
            }
            guard WorkspaceToolCatalog.toolNames.contains(name) else {
                return Self.rpcError(-32602, "Unknown tool name", id: id)
            }
            let arguments: JSONValue
            if let rawArguments = params["arguments"] {
                arguments = rawArguments.isNull ? .object([:]) : rawArguments
            } else {
                arguments = .object([:])
            }
            let result = await call(workspaceID: workspaceID, name: name, arguments: arguments)
            return Self.reply([
                "content": [["type": "text", "text": .string(result.text)]],
                "isError": .bool(result.isError),
            ], id: id)

        default:
            return Self.rpcError(-32601, "Method not found", id: id)
        }
    }

    private func authenticate(_ authorization: String?) -> UUID? {
        guard let authorization,
              let space = authorization.firstIndex(of: " "),
              authorization[..<space].lowercased() == "bearer" else {
            return nil
        }
        let candidate = String(authorization[authorization.index(after: space)...])
        guard !candidate.isEmpty else { return nil }
        let snapshot = state.withLock { Array($0.tokens) }
        var matched: UUID?
        for (workspaceID, expected) in snapshot {
            if Self.constantTimeEqual(candidate, expected) {
                matched = workspaceID
            }
        }
        return matched
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let count = max(a.count, b.count)
        for index in 0..<count {
            let x: UInt8 = index < a.count ? a[index] : 0
            let y: UInt8 = index < b.count ? b[index] : 0
            diff |= x ^ y
        }
        return diff == 0
    }

    private static func isAllowedHost(_ rawHost: String?) -> Bool {
        guard let rawHost, !rawHost.isEmpty else { return false }
        let parts = rawHost.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0]).lowercased()
        guard host == "127.0.0.1" || host == "localhost" else { return false }
        if parts.count == 2 {
            let portText = String(parts[1])
            guard !portText.isEmpty, portText.utf8.allSatisfy({ (48...57).contains($0) }),
                  UInt16(portText) != nil else { return false }
        }
        return true
    }

    private static func reply(_ result: JSONValue, id: JSONValue) -> RemoteHTTPResponse {
        .json(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func rpcError(_ code: Int, _ message: String, id: JSONValue = .null) -> RemoteHTTPResponse {
        .json(["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]])
    }
}
