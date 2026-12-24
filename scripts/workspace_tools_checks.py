#!/usr/bin/env python3
"""Offline checks for WorkspaceToolCatalog and WorkspaceToolServer.

Compiles production `JSONValue.swift`, `Workspace.swift`, `RemoteMCP.swift`,
`RemoteMCPHTTPServer.swift`, `WorkspaceToolCatalog.swift`, and
`WorkspaceToolServer.swift` with a minimal shim for `AppInfo`/`ChimeraPick` and
exercises:
- MCP schema definitions and annotations for all 11 workspace tools
- Strict argument parsing for every tool and every invalid-argument class
- Loopback HTTP MCP server startup, restart after stop, and stable 256-bit tokens
- Bearer authentication (401 on missing/wrong/revoked token), workspace A/B isolation
- Host validation (only 127.0.0.1 and localhost) and Origin rejection (403)
- Method restriction (POST only, 405 otherwise) and path restriction (404)
- JSON-RPC initialize version negotiation, notifications (202), ping, tools/list, tools/call
- Concurrent HTTP calls, handler error propagation, and direct `call(...)`
- Loopback NO_PROXY / no_proxy environment merging

Offline only; uses loopback sockets only and cleans up its temporary directory.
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

SOURCES = (
    ROOT / 'Tivano/Core/Support/JSONValue.swift',
    ROOT / 'Tivano/Core/Models/Workspace.swift',
    ROOT / 'Tivano/Core/Models/RemoteMCP.swift',
    ROOT / 'Tivano/Services/RemoteMCP/RemoteMCPHTTPServer.swift',
    ROOT / 'Tivano/Services/Workspace/WorkspaceToolCatalog.swift',
    ROOT / 'Tivano/Services/Workspace/WorkspaceToolServer.swift',
)

MAIN_SWIFT = r'''import Darwin
import Foundation
import Synchronization

// Minimal shims for types referenced by Workspace.swift outside the tool stack.
enum AppEdition: String, Sendable { case release, dev, preview }

enum AppInfo {
    static let edition: AppEdition = .dev
    static func releaseVersion(in bundle: Bundle) -> String? { nil }
}

struct ChimeraPick: Codable, Hashable, Sendable {}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw CheckFailure(message)
    }
}

func expectParseError(_ name: String, _ arguments: JSONValue, contains needle: String, _ label: String) throws {
    do {
        let parsed = try WorkspaceToolCatalog.parse(name: name, arguments: arguments)
        throw CheckFailure("\(label): expected parse error, got \(parsed)")
    } catch let error as WorkspaceToolCatalog.ParseError {
        try expect(
            error.message.localizedCaseInsensitiveContains(needle),
            "\(label): error \(error.message) did not mention \(needle)"
        )
    }
}

struct RawHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
}

func buildHTTPRequest(
    method: String = "POST",
    path: String = "/mcp",
    host: String?,
    headers: [(String, String)] = [],
    body: Data = Data()
) -> Data {
    var head = "\(method) \(path) HTTP/1.1\r\n"
    if let host { head += "Host: \(host)\r\n" }
    for (name, value) in headers {
        head += "\(name): \(value)\r\n"
    }
    head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    var data = Data(head.utf8)
    data.append(body)
    return data
}

func sendRawHTTP(port: UInt16, request: Data) throws -> RawHTTPResponse {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw CheckFailure("socket() failed: \(errno)") }
    defer { Darwin.close(fd) }

    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    _ = withUnsafePointer(to: &timeout) { ptr in
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }
    _ = withUnsafePointer(to: &timeout) { ptr in
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
    }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
    guard connected else { throw CheckFailure("connect() failed on port \(port): \(errno)") }

    let bytes = Array(request)
    var sent = 0
    while sent < bytes.count {
        let n = bytes.withUnsafeBufferPointer { buf in
            Darwin.send(fd, buf.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
        }
        if n < 0 {
            if errno == EINTR { continue }
            throw CheckFailure("send() failed: \(errno)")
        }
        if n == 0 { throw CheckFailure("send() closed early") }
        sent += n
    }

    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = Darwin.recv(fd, &chunk, chunk.count, 0)
        if n < 0 {
            if errno == EINTR { continue }
            throw CheckFailure("recv() failed: \(errno) after \(received.count) bytes for: \(String(decoding: request.prefix(240), as: UTF8.self))")
        }
        if n == 0 { break }
        received.append(contentsOf: chunk[0..<n])
    }

    let divider = Data("\r\n\r\n".utf8)
    guard let range = received.range(of: divider) else {
        throw CheckFailure("HTTP response missing header divider (bytes=\(received.count))")
    }
    let headText = String(decoding: received[..<range.lowerBound], as: UTF8.self)
    let body = Data(received[range.upperBound...])
    let lines = headText.components(separatedBy: "\r\n")
    guard let statusLine = lines.first else {
        throw CheckFailure("HTTP response missing status line")
    }
    let parts = statusLine.split(separator: " ")
    guard parts.count >= 2, let status = Int(parts[1]) else {
        throw CheckFailure("Unparseable HTTP status line: \(statusLine)")
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        if let colon = line.firstIndex(of: ":") {
            let name = String(line[..<colon]).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
    }
    return RawHTTPResponse(status: status, headers: headers, body: body)
}

func rpcPost(
    port: UInt16,
    token: String?,
    payload: JSONValue,
    host: String? = nil,
    extraHeaders: [(String, String)] = []
) throws -> RawHTTPResponse {
    var headers = extraHeaders
    headers.append(("Content-Type", "application/json"))
    if let token {
        headers.append(("Authorization", "Bearer \(token)"))
    }
    let request = buildHTTPRequest(
        method: "POST",
        path: "/mcp",
        host: host ?? "127.0.0.1:\(port)",
        headers: headers,
        body: payload.data()
    )
    return try sendRawHTTP(port: port, request: request)
}

func checkCatalog() throws {
    let expectedNames = [
        "dispatch_task",
        "continue_task",
        "stop_task",
        "undo_task",
        "list_tasks",
        "read_task",
        "read_decisions",
        "answer_question",
        "ask_user",
        "propose_action",
        "remember",
    ]
    let readOnlyNames: Set<String> = ["list_tasks", "read_task", "read_decisions"]
    try expect(WorkspaceToolCatalog.tools.map(\.name) == expectedNames, "tool list order/names mismatch")
    try expect(WorkspaceToolCatalog.mcpToolsList.count == 11, "expected 11 MCP tools")
    try expect(WorkspaceToolCatalog.runtimeToolsList.count == 11, "expected 11 runtime tools")

    for entry in WorkspaceToolCatalog.mcpToolsList {
        guard let name = entry["name"]?.string else { throw CheckFailure("tool missing name") }
        try expect(!(entry["description"]?.string ?? "").isEmpty, "\(name) missing description")
        let schema = entry["inputSchema"]
        try expect(schema?["type"]?.string == "object", "\(name) inputSchema.type must be object")
        try expect(schema?["additionalProperties"]?.bool == false, "\(name) must set additionalProperties: false")
        try expect(schema?["required"]?.array != nil, "\(name) must include required array")
        let annotations = entry["annotations"]
        try expect(annotations?["readOnlyHint"]?.bool == readOnlyNames.contains(name), "\(name) readOnlyHint mismatch")
        try expect(annotations?["destructiveHint"]?.bool == false, "\(name) destructiveHint must be false")
        try expect(annotations?["openWorldHint"]?.bool == false, "\(name) openWorldHint must be false")
    }

    // Valid parse for every single tool (minimal and full optional forms).
    try expect(
        try WorkspaceToolCatalog.parse(name: "dispatch_task", arguments: [
            "title": "Add health route",
            "repo": "shop-api",
            "brief": "Add GET /health returning 200",
            "done_when": "curl returns 200",
        ]) == .dispatchTask(
            title: "Add health route",
            repo: "shop-api",
            brief: "Add GET /health returning 200",
            doneWhen: "curl returns 200",
            role: nil,
            after: []
        ),
        "dispatch_task minimal parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "dispatch_task", arguments: [
            "title": "  Wire UI  ",
            "repo": "shop-app",
            "brief": "Connect to /health",
            "done_when": "Indicator green",
            "role": "builder",
            "after": ["T1", "T2"],
        ]) == .dispatchTask(
            title: "Wire UI",
            repo: "shop-app",
            brief: "Connect to /health",
            doneWhen: "Indicator green",
            role: "builder",
            after: ["T1", "T2"]
        ),
        "dispatch_task full parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "continue_task", arguments: ["task_id": "T1", "message": "Also check error path"])
            == .continueTask(task: "T1", message: "Also check error path"),
        "continue_task parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "stop_task", arguments: ["task_id": "T2"]) == .stopTask(task: "T2"),
        "stop_task parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "undo_task", arguments: ["task_id": "T3"]) == .undoTask(task: "T3"),
        "undo_task parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "list_tasks", arguments: [:]) == .listTasks,
        "list_tasks parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "read_task", arguments: ["task_id": "T4"]) == .readTask(task: "T4"),
        "read_task parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "read_decisions", arguments: [:]) == .readDecisions(query: nil),
        "read_decisions empty parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "read_decisions", arguments: ["query": "auth"]) == .readDecisions(query: "auth"),
        "read_decisions query parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "answer_question", arguments: [
            "question_id": "Q1",
            "answer": "Use Postgres",
            "basis": "User said Postgres only",
        ]) == .answerQuestion(question: "Q1", answer: "Use Postgres", basis: "User said Postgres only"),
        "answer_question parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "ask_user", arguments: ["question": "Deploy tonight?"])
            == .askUser(question: "Deploy tonight?", options: []),
        "ask_user minimal parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "ask_user", arguments: ["question": "Which region?", "options": ["us-east", "eu-west"]])
            == .askUser(question: "Which region?", options: ["us-east", "eu-west"]),
        "ask_user options parse mismatch"
    )
    for kind in WorkspaceAction.Kind.allCases {
        try expect(
            try WorkspaceToolCatalog.parse(name: "propose_action", arguments: [
                "kind": .string(kind.rawValue),
                "repo": "shop-api",
                "summary": .string("Release \(kind.rawValue)"),
            ]) == .proposeAction(kind: kind, repo: "shop-api", summary: "Release \(kind.rawValue)", command: nil),
            "propose_action \(kind.rawValue) minimal parse mismatch"
        )
    }
    try expect(
        try WorkspaceToolCatalog.parse(name: "propose_action", arguments: [
            "kind": "deploy",
            "repo": "shop-api",
            "summary": "Deploy staging",
            "command": "./scripts/deploy.sh staging",
        ]) == .proposeAction(kind: .deploy, repo: "shop-api", summary: "Deploy staging", command: "./scripts/deploy.sh staging"),
        "propose_action with command parse mismatch"
    )
    try expect(
        try WorkspaceToolCatalog.parse(name: "remember", arguments: ["text": "Prefer concise commits"])
            == .remember(text: "Prefer concise commits"),
        "remember parse mismatch"
    )

    // Invalid arguments: unknown tool, non-object, missing, wrong type, unknown field, empty string, bad enum.
    try expectParseError("bogus_tool", [:], contains: "Unknown tool", "unknown tool")
    try expectParseError("list_tasks", .array([]), contains: "JSON object", "non-object arguments")
    try expectParseError("dispatch_task", ["title": "a", "repo": "b", "brief": "c"], contains: "done_when", "missing done_when")
    try expectParseError("continue_task", ["message": "hi"], contains: "task_id", "missing task_id")
    try expectParseError("answer_question", ["question_id": "Q1", "answer": "yes"], contains: "basis", "missing basis")
    try expectParseError("dispatch_task", ["title": 42, "repo": "r", "brief": "b", "done_when": "d"], contains: "string", "wrong type title")
    try expectParseError("dispatch_task", ["title": "t", "repo": "r", "brief": "b", "done_when": "d", "after": "T1"], contains: "array", "wrong type after")
    try expectParseError("dispatch_task", ["title": "t", "repo": "r", "brief": "b", "done_when": "d", "after": [123]], contains: "string", "wrong element type after")
    try expectParseError("dispatch_task", ["title": "t", "repo": "r", "brief": "b", "done_when": "d", "role": .null], contains: "string", "null optional role")
    try expectParseError("list_tasks", ["unexpected": "x"], contains: "unexpected", "unknown field on list_tasks")
    try expectParseError("remember", ["text": "ok", "extra": true], contains: "extra", "unknown field on remember")
    try expectParseError("remember", ["text": "   "], contains: "empty", "whitespace-only text")
    try expectParseError("read_decisions", ["query": ""], contains: "empty", "empty optional query")
    try expectParseError("ask_user", ["question": "Pick", "options": ["A", "  "]], contains: "empty", "empty option item")
    try expectParseError("propose_action", ["kind": "merge", "repo": "r", "summary": "s"], contains: "push, publish, send, deploy", "invalid action kind")
    try expectParseError("propose_action", ["kind": "deploy", "repo": "r", "summary": "s", "command": ""], contains: "empty", "empty command")
}

func checkNoProxyMerge() throws {
    let empty = WorkspaceToolServer.mergingLoopbackNoProxy([:])
    try expect(empty["NO_PROXY"] == "127.0.0.1,localhost", "empty NO_PROXY mismatch: \(empty)")
    try expect(empty["no_proxy"] == "127.0.0.1,localhost", "empty no_proxy mismatch: \(empty)")

    let existing = WorkspaceToolServer.mergingLoopbackNoProxy([
        "NO_PROXY": "corp.internal, localhost",
        "no_proxy": "staging.local,CORP.INTERNAL",
        "OTHER": "keep",
    ])
    try expect(existing["OTHER"] == "keep", "unrelated env lost")
    try expect(existing["NO_PROXY"] == "corp.internal,localhost,staging.local,127.0.0.1", "merged NO_PROXY mismatch: \(existing["NO_PROXY"] ?? "")")
    try expect(existing["no_proxy"] == existing["NO_PROXY"], "no_proxy must match NO_PROXY")
}

func checkServer() async throws {
    let server = WorkspaceToolServer()
    let workspaceA = UUID()
    let workspaceB = UUID()

    // Direct call before handler is set returns isError cleanly.
    let noHandlerReply = await server.call(workspaceID: workspaceA, name: "list_tasks", arguments: [:])
    try expect(noHandlerReply.isError, "call without handler must return isError=true")

    // Token properties: 256-bit hex (64 chars), stable per workspace, distinct across workspaces.
    let tokenA = server.token(for: workspaceA)
    let tokenA2 = server.token(for: workspaceA)
    let tokenB = server.token(for: workspaceB)
    try expect(tokenA.count == 64 && tokenA.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }, "tokenA is not 256-bit hex")
    try expect(tokenA == tokenA2, "token must be stable for the app run")
    try expect(tokenA != tokenB, "distinct workspaces must receive distinct tokens")

    struct RecordedCall: Sendable {
        let workspaceID: UUID
        let call: WorkspaceToolCall
    }
    final class CallRecorder: Sendable {
        let recorded = Mutex<[RecordedCall]>([])
        let inFlight = Mutex<(current: Int, peak: Int)>((0, 0))
    }
    let recorder = CallRecorder()

    server.setHandler { workspaceID, call in
        recorder.recorded.withLock { $0.append(RecordedCall(workspaceID: workspaceID, call: call)) }
        switch call {
        case .readTask(let task) where task.hasPrefix("CONCURRENT-"):
            recorder.inFlight.withLock { state in
                state.current += 1
                if state.current > state.peak { state.peak = state.current }
            }
            try? await Task.sleep(for: .milliseconds(60))
            recorder.inFlight.withLock { $0.current -= 1 }
            return WorkspaceToolReply(text: "\(workspaceID.uuidString):\(task)", isError: false)
        case .stopTask(let task) where task == "ERR":
            return WorkspaceToolReply(text: "Task ERR is not running.", isError: true)
        case .listTasks:
            return WorkspaceToolReply(text: "workspace=\(workspaceID.uuidString)", isError: false)
        default:
            return WorkspaceToolReply(text: "ok:\(workspaceID.uuidString)", isError: false)
        }
    }

    let endpoint = try await server.endpoint()
    let endpointAgain = try await server.endpoint()
    try expect(endpoint == endpointAgain, "endpoint() must return the same URL while running")
    try expect(endpoint.scheme == "http" && endpoint.host == "127.0.0.1" && endpoint.path == "/mcp", "unexpected endpoint URL: \(endpoint)")
    guard let rawPort = endpoint.port, let port = UInt16(exactly: rawPort) else {
        throw CheckFailure("endpoint missing valid port: \(endpoint)")
    }

    // 1. Auth failures: no Authorization, wrong token, prefix-similar token, wrong scheme.
    let pingBody: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "ping"]
    try expect(try rpcPost(port: port, token: nil, payload: pingBody).status == 401, "missing token must return 401")
    try expect(try rpcPost(port: port, token: "wrong-token", payload: pingBody).status == 401, "wrong token must return 401")
    let flipped = String(tokenA.dropLast()) + (tokenA.last == "0" ? "1" : "0")
    try expect(try rpcPost(port: port, token: flipped, payload: pingBody).status == 401, "1-char-off token must return 401")
    let badScheme = try sendRawHTTP(port: port, request: buildHTTPRequest(
        host: "127.0.0.1:\(port)",
        headers: [("Authorization", "Basic \(tokenA)"), ("Content-Type", "application/json")],
        body: pingBody.data()
    ))
    try expect(badScheme.status == 401, "non-Bearer Authorization must return 401")

    // 2. Foreign Host & Origin refused even with valid token.
    for badHost in ["evil.example", "evil.example:\(port)", "127.0.0.1.evil.example", "localhost.evil", "[::1]:\(port)"] {
        let res = try rpcPost(port: port, token: tokenA, payload: pingBody, host: badHost)
        try expect(res.status == 403, "foreign Host \(badHost) must be refused (got \(res.status))")
    }
    let missingHost = try sendRawHTTP(port: port, request: buildHTTPRequest(
        host: nil,
        headers: [("Authorization", "Bearer \(tokenA)"), ("Content-Type", "application/json")],
        body: pingBody.data()
    ))
    try expect(missingHost.status == 403, "missing Host must be refused (got \(missingHost.status))")

    for origin in ["https://evil.example", "http://127.0.0.1:\(port)", ""] {
        let res = try rpcPost(port: port, token: tokenA, payload: pingBody, extraHeaders: [("Origin", origin)])
        try expect(res.status == 403, "Origin '\(origin)' must be refused (got \(res.status))")
    }

    // 3. localhost Host accepted; GET/DELETE rejected with 405; wrong path rejected with 404.
    let localhostPing = try rpcPost(port: port, token: tokenA, payload: pingBody, host: "localhost:\(port)")
    try expect(localhostPing.status == 200, "localhost Host must be accepted (got \(localhostPing.status))")

    for method in ["GET", "DELETE", "PUT"] {
        let res = try sendRawHTTP(port: port, request: buildHTTPRequest(
            method: method,
            path: "/mcp",
            host: "127.0.0.1:\(port)",
            headers: [("Authorization", "Bearer \(tokenA)")]
        ))
        try expect(res.status == 405, "\(method) must return 405 (got \(res.status))")
        try expect(res.headers["allow"] == "POST", "\(method) 405 must send Allow: POST")
    }
    let wrongPath = try sendRawHTTP(port: port, request: buildHTTPRequest(
        method: "POST",
        path: "/other",
        host: "127.0.0.1:\(port)",
        headers: [("Authorization", "Bearer \(tokenA)")],
        body: pingBody.data()
    ))
    try expect(wrongPath.status == 404, "wrong path must return 404 (got \(wrongPath.status))")

    // 4. JSON-RPC initialize negotiation, notification (202), ping, tools/list.
    let initKnown = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": "init-1", "method": "initialize",
        "params": ["protocolVersion": "2025-06-18"],
    ])
    try expect(initKnown.status == 200, "initialize failed with \(initKnown.status)")
    let initKnownJSON = JSONValue.parse(initKnown.body)
    try expect(initKnownJSON?["result"]?["protocolVersion"]?.string == "2025-06-18", "supported version should negotiate verbatim")

    let initFallback = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": "init-2", "method": "initialize",
        "params": ["protocolVersion": "1999-01-01"],
    ])
    let initFallbackJSON = JSONValue.parse(initFallback.body)
    try expect(initFallbackJSON?["result"]?["protocolVersion"]?.string == RemoteMCP.protocolVersions[0], "unsupported version must fall back to latest")

    let notif = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "method": "notifications/initialized",
    ])
    try expect(notif.status == 202 && notif.body.isEmpty, "notification must return 202 with empty body")

    let listRes = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": 2, "method": "tools/list",
    ])
    try expect(listRes.status == 200, "tools/list failed with \(listRes.status)")
    let listedTools = JSONValue.parse(listRes.body)?["result"]?["tools"]?.array ?? []
    try expect(listedTools.count == 11, "tools/list must return 11 tools, got \(listedTools.count)")

    // 5. Workspace A token reaches only A; workspace B token reaches only B.
    let callA = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": 3, "method": "tools/call",
        "params": ["name": "list_tasks", "arguments": [:]],
    ])
    let textA = JSONValue.parse(callA.body)?["result"]?["content"]?[0]?["text"]?.string
    try expect(textA == "workspace=\(workspaceA.uuidString)", "tokenA routed to wrong workspace: \(String(describing: textA))")

    let callB = try rpcPost(port: port, token: tokenB, payload: [
        "jsonrpc": "2.0", "id": 4, "method": "tools/call",
        "params": ["name": "list_tasks", "arguments": [:]],
    ])
    let textB = JSONValue.parse(callB.body)?["result"]?["content"]?[0]?["text"]?.string
    try expect(textB == "workspace=\(workspaceB.uuidString)", "tokenB routed to wrong workspace: \(String(describing: textB))")

    // 6. Handler error and invalid arguments over HTTP.
    let errCall = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": 5, "method": "tools/call",
        "params": ["name": "stop_task", "arguments": ["task_id": "ERR"]],
    ])
    let errJSON = JSONValue.parse(errCall.body)?["result"]
    try expect(errJSON?["isError"]?.bool == true, "handler error must propagate isError=true")
    try expect(errJSON?["content"]?[0]?["text"]?.string == "Task ERR is not running.", "handler error text mismatch")

    let badArgCall = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": 6, "method": "tools/call",
        "params": ["name": "stop_task", "arguments": ["task_id": ""]],
    ])
    let badArgJSON = JSONValue.parse(badArgCall.body)?["result"]
    try expect(badArgJSON?["isError"]?.bool == true, "bad arguments must return tool isError=true")
    try expect((badArgJSON?["content"]?[0]?["text"]?.string ?? "").localizedCaseInsensitiveContains("empty"), "bad arguments must explain fix")

    let unknownToolCall = try rpcPost(port: port, token: tokenA, payload: [
        "jsonrpc": "2.0", "id": 7, "method": "tools/call",
        "params": ["name": "delete_everything", "arguments": [:]],
    ])
    try expect(JSONValue.parse(unknownToolCall.body)?["error"]?["code"]?.int == -32602, "unknown tool must return -32602")

    // 7. Concurrent calls across both workspaces run concurrently and preserve isolation.
    let concurrentResults = try await withThrowingTaskGroup(of: (Int, String).self) { group in
        for index in 0..<10 {
            let useA = index % 2 == 0
            let token = useA ? tokenA : tokenB
            let expectedWS = useA ? workspaceA : workspaceB
            let taskID = "CONCURRENT-\(index)"
            group.addTask {
                // The raw client blocks its thread. Ten of them on Swift's cooperative pool would
                // starve the server this process also hosts, so they get Dispatch threads.
                let res = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RawHTTPResponse, Error>) in
                    DispatchQueue.global().async {
                        continuation.resume(with: Result { try rpcPost(port: port, token: token, payload: [
                            "jsonrpc": "2.0", "id": .int(100 + index), "method": "tools/call",
                            "params": ["name": "read_task", "arguments": ["task_id": .string(taskID)]],
                        ]) })
                    }
                }
                guard res.status == 200,
                      let text = JSONValue.parse(res.body)?["result"]?["content"]?[0]?["text"]?.string else {
                    throw CheckFailure("concurrent call \(index) failed with status \(res.status)")
                }
                let expected = "\(expectedWS.uuidString):\(taskID)"
                guard text == expected else {
                    throw CheckFailure("concurrent call \(index) got \(text), expected \(expected)")
                }
                return (index, text)
            }
        }
        var results: [(Int, String)] = []
        for try await item in group { results.append(item) }
        return results
    }
    try expect(concurrentResults.count == 10, "expected 10 concurrent replies")
    let peak = recorder.inFlight.withLock { $0.peak }
    try expect(peak >= 2, "expected concurrent execution (peak in-flight=\(peak))")

    // 8. Revoke invalidates only workspace A; workspace B keeps working; re-issuing gives a fresh token.
    server.revoke(workspaceID: workspaceA)
    try expect(try rpcPost(port: port, token: tokenA, payload: pingBody).status == 401, "revoked tokenA must return 401")
    try expect(try rpcPost(port: port, token: tokenB, payload: pingBody).status == 200, "tokenB must keep working after revoking A")
    let newTokenA = server.token(for: workspaceA)
    try expect(newTokenA != tokenA, "token after revoke must differ from revoked token")
    try expect(try rpcPost(port: port, token: newTokenA, payload: pingBody).status == 200, "reissued tokenA must work")

    // 9. Direct in-process call (Tivano Code path).
    let directOK = await server.call(workspaceID: workspaceB, name: "remember", arguments: ["text": "Always run tests"])
    try expect(!directOK.isError && directOK.text == "ok:\(workspaceB.uuidString)", "direct call failed: \(directOK)")
    let directBad = await server.call(workspaceID: workspaceB, name: "remember", arguments: ["text": ""])
    try expect(directBad.isError && directBad.text.localizedCaseInsensitiveContains("empty"), "direct bad call must fail with fix hint")

    // 10. Stop and restart via endpoint().
    server.stop()
    let restarted = try await server.endpoint()
    guard let restartedRawPort = restarted.port, let restartedPort = UInt16(exactly: restartedRawPort) else {
        throw CheckFailure("restarted endpoint missing port")
    }
    try expect(try rpcPost(port: restartedPort, token: tokenB, payload: pingBody).status == 200, "restarted server must serve requests")
    server.stop()
}

@main
struct WorkspaceToolsChecks {
    static func main() async {
        do {
            try checkCatalog()
            try checkNoProxyMerge()
            try await checkServer()
            print("PASS: WorkspaceToolCatalog (11 tools, strict parser) and WorkspaceToolServer (auth, isolation, Host/Origin/method guards, revoke, concurrency, restart) passed.")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def fail(message: str) -> None:
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def main() -> int:
    if sys.flags.optimize:
        fail('run without -O or PYTHONOPTIMIZE; assertions must remain enabled')
    if sys.platform != 'darwin':
        fail('requires macOS and Xcode')

    for path in SOURCES:
        if not path.is_file():
            fail(f'{path.relative_to(ROOT)} is missing')

    try:
        swiftc = subprocess.check_output(['/usr/bin/xcrun', '--find', 'swiftc'], text=True, timeout=30).strip()
        sdk = subprocess.check_output(['/usr/bin/xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f'could not locate swiftc / macOS SDK via xcrun: {error}')
        return 1

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix='tivano-workspace-tools-checks-') as temp:
        directory = Path(temp).resolve()
        main_swift = directory / 'Main.swift'
        binary = directory / 'workspace-tools-checks'
        main_swift.write_text(MAIN_SWIFT, encoding='utf-8')

        compile_env = {
            'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
            'HOME': str(directory),
            'TMPDIR': str(directory) + '/',
            'CLANG_MODULE_CACHE_PATH': str(directory / 'module-cache'),
        }
        if 'DEVELOPER_DIR' in os.environ:
            compile_env['DEVELOPER_DIR'] = os.environ['DEVELOPER_DIR']

        compiled = subprocess.run(
            [
                swiftc,
                '-swift-version', '6',
                '-enable-upcoming-feature', 'InferIsolatedConformances',
                '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
                '-parse-as-library',
                '-sdk', sdk,
                '-target', f'{arch}-apple-macosx15.0',
                '-module-cache-path', str(directory / 'module-cache'),
                *(str(path) for path in SOURCES),
                str(main_swift),
                '-o', str(binary),
            ],
            cwd=ROOT,
            env=compile_env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if compiled.returncode != 0:
            fail(f'swiftc exited {compiled.returncode}:\n{(compiled.stderr or compiled.stdout).strip()}')

        ran = subprocess.run(
            [str(binary)],
            cwd=directory,
            env={
                'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                'HOME': str(directory),
                'TMPDIR': str(directory) + '/',
            },
            capture_output=True,
            text=True,
            timeout=60,
        )
        if ran.returncode != 0:
            fail(f'workspace-tools-checks exited {ran.returncode}:\n{(ran.stderr or ran.stdout).strip()}')
        print(ran.stdout.strip())
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
