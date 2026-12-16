#!/usr/bin/env python3
"""Offline checks for TivanoCodeTools safety, progressive MCP exposure, output caps, and EditSnapshots diffs.

Compiles the real Swift sources (`TivanoCodeTools.swift`, `NativeFileTools.swift`,
`SessionSupport.swift`, `Text.swift`, `WireTransport.swift`, etc.) with
`xcrun swiftc -swift-version 6 -parse-as-library` in a temporary directory and exercises:
- Plan-mode hard safety promise in `TivanoCodeTools.requiresApproval(kind:)`.
- Progressive MCP tool exposure in `wireToolDefinitions()` (<= 8 direct vs > 8 meta-tools)
  and `deniesShell` omission of `run_command`.
- `TivanoCodeTools.truncateModelOutput` byte/line caps, head+tail+hint preservation, and
  valid UTF-8 boundaries across multi-byte CJK and emoji text.
- `write_file` overwriting an existing file inside a temporary `workingDirectory` and
  emitting `.toolUpdated` with a non-empty unified diff via `EditSnapshots`.

Never touches external networks, Keychain, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[1]

SOURCES = [
    ROOT / "Tivano/Core/Support/Coding.swift",
    ROOT / "Tivano/Core/Support/JSONValue.swift",
    ROOT / "Tivano/Core/Support/SSEByteFramer.swift",
    ROOT / "Tivano/Core/Support/Text.swift",
    ROOT / "Tivano/Core/Models/BYOKConfig.swift",
    ROOT / "Tivano/Core/Models/Requests.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AgentMessage.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/WireTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/OpenAIChatTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/OpenAIResponsesTransport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/AnthropicMessagesTransport.swift",
    ROOT / "Tivano/Services/Providers/NativeFileTools.swift",
    ROOT / "Tivano/Services/Providers/SessionSupport.swift",
    ROOT / "Tivano/Services/Providers/TivanoCode/TivanoCodeTools.swift",
]

SWIFT_SHIMS_AND_HARNESS = r'''import Foundation

// MARK: - Isolated offline shims for external Tivano types outside the compiled subset

enum ProviderError: LocalizedError, Sendable {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

enum RuntimeMode: String, Codable, CaseIterable, Sendable {
    case supervised
    case autoAcceptEdits
    case auto
    case fullAccess
}

enum InteractionMode: String, Codable, Sendable {
    case build
    case plan
}

struct FileEdit: Codable, Hashable, Sendable {
    var path: String
    var diff: String? = nil
    var additions = 0
    var deletions = 0
}

struct ToolCall: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case command
        case read
        case edit
        case search
        case web
        case mcp
        case agent
        case other
    }

    enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case declined
    }

    var kind: Kind
    var title: String
    var detail: String? = nil
    var output = ""
    var status: Status = .running
    var exitCode: Int? = nil
    var edits: [FileEdit] = []
}

struct Attachment: Codable, Hashable, Sendable {
    var path: String
    var name: String
    var mimeType: String
}

enum ToolImages {
    nonisolated static func blocks(_ value: JSONValue?) async -> [Attachment] {
        guard let items = value?.array else { return [] }
        return items.enumerated().compactMap { index, item in
            guard item["type"]?.string == "image",
                  let mimeType = item["mimeType"]?.string,
                  let data = item["data"]?.string,
                  !data.isEmpty else { return nil }
            return Attachment(path: "/tmp/stub-image-\(index).png", name: "Image.png", mimeType: mimeType)
        }
    }
}

struct ToolUpdate: Sendable {
    var title: String? = nil
    var detail: String? = nil
    var output: String? = nil
    var status: ToolCall.Status? = nil
    var exitCode: Int? = nil
    var edits: [FileEdit]? = nil
    var images: [Attachment]? = nil
    var kind: ToolCall.Kind? = nil
}

enum ProviderEvent: Sendable {
    case toolStarted(id: String, call: ToolCall)
    case toolUpdated(id: String, update: ToolUpdate)
    case approval(ApprovalRequest)
    case requestResolved(id: String)
}

enum ToolTitles {
    static func unwrapShell(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/bin/zsh -lc ", "/bin/bash -lc ", "bash -lc ", "zsh -lc ", "/bin/sh -c ", "sh -c "] {
            guard trimmed.hasPrefix(prefix) else { continue }
            var rest = String(trimmed.dropFirst(prefix.count))
            if rest.count >= 2, let first = rest.first, first == "'" || first == "\"", rest.last == first {
                rest = String(rest.dropFirst().dropLast())
                if first == "'" { rest = rest.replacingOccurrences(of: "'\\''", with: "'") }
            }
            return rest
        }
        return trimmed
    }

    static func relativePath(_ path: String, to root: String) -> String {
        let normalizedRoot = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(normalizedRoot) ? String(path.dropFirst(normalizedRoot.count)) : path
    }
}

struct ShellResult: Sendable {
    var status: Int32
    var output: String
    var errorOutput: String
}

enum LoginEnvironment {
    static let current: [String: String] = [:]
}

enum Shell {
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = 120,
        outputLimit: Int? = nil
    ) async throws -> ShellResult {
        ShellResult(status: 0, output: "", errorOutput: "")
    }
}

enum SystemPromptBuilder {
    nonisolated static func mcpSummaryLine(serverIDs: [String], progressive: Bool = false) -> String? {
        let sorted = serverIDs.map(\.trimmed).filter { !$0.isEmpty }.sorted()
        guard !sorted.isEmpty else { return nil }
        let list = sorted.joined(separator: ", ")
        if progressive {
            return "- Configured MCP servers: \(list). Use `mcp_search` to discover their tools and schemas, then `mcp_call` to invoke them."
        }
        return "- Configured MCP servers: \(list)."
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

struct MCPImagePayload: Equatable, Sendable {
    let mimeType: String
    let base64: String
}

actor MCPHub {
    static let shared = MCPHub()

    struct Tool: Sendable, Hashable {
        let server: String
        let name: String
        let description: String
        let inputSchema: JSONValue

        var callName: String { "mcp__" + server + "__" + name }
    }

    struct Result: Sendable {
        let text: String
        let isError: Bool
        var images: [MCPImagePayload] = []
    }

    private static let configuredIDsBox = LockedBox<[String]>([])
    private var stubTools: [Tool] = []
    private var stubCallResult: Result? = nil

    nonisolated static func setConfiguredServerIDs(_ ids: [String]) {
        configuredIDsBox.set(ids)
    }

    nonisolated static func configuredServerIDs() -> [String] {
        configuredIDsBox.get().sorted()
    }

    nonisolated static func parse(callName: String) -> (server: String, tool: String)? {
        guard callName.hasPrefix("mcp__") else { return nil }
        let rest = callName.dropFirst("mcp__".count)
        guard let separator = rest.range(of: "__") else { return nil }
        let server = String(rest[..<separator.lowerBound])
        let tool = String(rest[separator.upperBound...])
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        return (server, tool)
    }

    func setStubTools(_ tools: [Tool]) {
        stubTools = tools
    }

    func setStubCallResult(_ result: Result?) {
        stubCallResult = result
    }

    func tools() async throws -> [Tool] {
        stubTools
    }

    func call(_ callName: String, arguments: JSONValue) async throws -> Result {
        if let stubCallResult { return stubCallResult }
        return Result(text: "stub:\(callName)", isError: false)
    }
}

// MARK: - Test Helpers

struct CheckFailure: Error, CustomStringConvertible {
    var description: String
    init(_ message: String) { self.description = message }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw CheckFailure(message)
    }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ProviderEvent] = []

    func append(_ event: ProviderEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }

    var events: [ProviderEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class IDCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next(_ prefix: String) -> String {
        lock.lock()
        value += 1
        let n = value
        lock.unlock()
        return "\(prefix)-\(n)"
    }
}

// MARK: - Check Suites

@MainActor
func checkPlanModeSafetyPromise(workDir: String) throws {
    let recorder = EventRecorder()
    let counter = IDCounter()
    let tools = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .plan,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )

    // Plan mode hard safety promise: .edit, .command, and .mcp ALWAYS require approval
    // across every RuntimeMode and regardless of approveAllRemaining.
    for mode in RuntimeMode.allCases {
        tools.runtimeMode = mode
        tools.interactionMode = .plan
        for approveAll in [false, true] {
            tools.approveAllRemaining = approveAll
            for guardedKind in [ToolCall.Kind.edit, .command, .mcp] {
                try expect(
                    tools.requiresApproval(kind: guardedKind),
                    "Plan mode must require approval for \(guardedKind) in mode=\(mode) approveAll=\(approveAll)"
                )
            }
        }
    }

    // Read-only operations (.read, .search) do NOT require approval in .autoAcceptEdits / .fullAccess
    // even when interactionMode == .plan (and also in .build).
    for interaction in [InteractionMode.plan, .build] {
        tools.interactionMode = interaction
        tools.approveAllRemaining = false
        for mode in [RuntimeMode.autoAcceptEdits, .fullAccess] {
            tools.runtimeMode = mode
            try expect(
                !tools.requiresApproval(kind: .read),
                ".read should not require approval in interaction=\(interaction) mode=\(mode)"
            )
            try expect(
                !tools.requiresApproval(kind: .search),
                ".search should not require approval in interaction=\(interaction) mode=\(mode)"
            )
        }
    }

    // Contrast with .build mode semantics
    tools.interactionMode = .build
    tools.approveAllRemaining = false

    tools.runtimeMode = .supervised
    for kind in [ToolCall.Kind.read, .search, .edit, .command, .mcp] {
        try expect(tools.requiresApproval(kind: kind), "Supervised build mode must require approval for \(kind)")
    }

    tools.runtimeMode = .autoAcceptEdits
    try expect(!tools.requiresApproval(kind: .edit), "autoAcceptEdits build mode allows .edit")
    try expect(tools.requiresApproval(kind: .command), "autoAcceptEdits build mode requires approval for .command")
    try expect(tools.requiresApproval(kind: .mcp), "autoAcceptEdits build mode requires approval for .mcp")

    tools.runtimeMode = .fullAccess
    for kind in [ToolCall.Kind.read, .search, .edit, .command, .mcp] {
        try expect(!tools.requiresApproval(kind: kind), "fullAccess build mode should allow \(kind)")
    }

    tools.approveAllRemaining = true
    tools.resetTurnApprovals()
    try expect(!tools.approveAllRemaining, "resetTurnApprovals must clear approveAllRemaining")

    print("PASS: TivanoCodeTools.requiresApproval enforces Plan-mode hard safety promise across all modes")
}

func makeStubMCPTools(count: Int) -> [MCPHub.Tool] {
    (1...count).map { idx in
        let server = idx <= 5 ? "alpha" : "beta"
        return MCPHub.Tool(
            server: server,
            name: "tool_\(idx)",
            description: "Synthetic MCP tool \(idx)",
            inputSchema: ["type": "object", "properties": ["arg": ["type": "string"]]]
        )
    }
}

@MainActor
func checkProgressiveMCPExposure(workDir: String) async throws {
    let recorder = EventRecorder()
    let counter = IDCounter()

    let builtInAll = ["read_file", "list_files", "search_text", "write_file", "edit_file", "run_command"]
    let builtInNoShell = ["read_file", "list_files", "search_text", "write_file", "edit_file"]

    // 1. 0 MCP tools, shell allowed vs denied
    await MCPHub.shared.setStubTools([])
    let toolsZero = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsZero.ensureMCPToolsDiscovered(isCancelled: { false })
    try expect(!toolsZero.usesProgressiveMCPExposure, "0 MCP tools must not trigger progressive mode")
    try expect(toolsZero.wireToolDefinitions().map(\.name) == builtInAll, "Expected 6 built-in tools with 0 MCP tools")

    let toolsZeroNoShell = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: true,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsZeroNoShell.ensureMCPToolsDiscovered(isCancelled: { false })
    try expect(
        toolsZeroNoShell.wireToolDefinitions().map(\.name) == builtInNoShell,
        "deniesShell=true must omit run_command"
    )

    // 2. Exactly 8 MCP tools (<= directMCPToolLimit): expose direct mcp__<server>__<tool> definitions
    let eightTools = makeStubMCPTools(count: 8)
    await MCPHub.shared.setStubTools(eightTools)
    let toolsDirect = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsDirect.ensureMCPToolsDiscovered(isCancelled: { false })
    try expect(!toolsDirect.usesProgressiveMCPExposure, "8 MCP tools must stay in direct exposure mode")
    let directNames = toolsDirect.wireToolDefinitions().map(\.name)
    let expectedDirectMCP = eightTools.map(\.callName)
    try expect(directNames == builtInAll + expectedDirectMCP, "Expected 6 built-ins + 8 direct mcp__<server>__<tool> definitions, got \(directNames)")
    try expect(!directNames.contains("mcp_search") && !directNames.contains("mcp_call"), "Direct mode must not expose mcp_search/mcp_call")

    // Verify deniesShell=true with <= 8 MCP tools still omits run_command while keeping direct MCP tools
    let toolsDirectNoShell = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: true,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsDirectNoShell.ensureMCPToolsDiscovered(isCancelled: { false })
    let directNoShellNames = toolsDirectNoShell.wireToolDefinitions().map(\.name)
    try expect(directNoShellNames == builtInNoShell + expectedDirectMCP, "deniesShell=true direct mode mismatch: \(directNoShellNames)")
    try expect(!directNoShellNames.contains("run_command"), "deniesShell=true must omit run_command")

    // 3. 9 MCP tools (> directMCPToolLimit): expose ONLY mcp_search + mcp_call alongside built-ins
    let nineTools = makeStubMCPTools(count: 9)
    await MCPHub.shared.setStubTools(nineTools)
    let toolsProgressive = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsProgressive.ensureMCPToolsDiscovered(isCancelled: { false })
    try expect(toolsProgressive.usesProgressiveMCPExposure, "9 MCP tools must enable progressive MCP exposure")
    let progNames = toolsProgressive.wireToolDefinitions().map(\.name)
    try expect(
        progNames == builtInAll + ["mcp_search", "mcp_call"],
        "Progressive mode must expose ONLY built-ins + mcp_search + mcp_call, got \(progNames)"
    )
    try expect(
        !progNames.contains(where: { $0.hasPrefix("mcp__") }),
        "Progressive mode must not expose any direct mcp__ definitions"
    )
    let summary = toolsProgressive.mcpSummaryLine() ?? ""
    try expect(
        summary.contains("alpha") && summary.contains("beta") && summary.contains("mcp_search") && summary.contains("mcp_call"),
        "Progressive mcpSummaryLine missing expected guidance: \(summary)"
    )

    // Verify deniesShell=true with > 8 MCP tools omits run_command AND exposes only mcp_search + mcp_call
    let toolsProgressiveNoShell = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: true,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )
    try await toolsProgressiveNoShell.ensureMCPToolsDiscovered(isCancelled: { false })
    let progNoShellNames = toolsProgressiveNoShell.wireToolDefinitions().map(\.name)
    try expect(
        progNoShellNames == builtInNoShell + ["mcp_search", "mcp_call"],
        "deniesShell=true progressive mode mismatch: \(progNoShellNames)"
    )
    try expect(!progNoShellNames.contains("run_command"), "deniesShell=true must omit run_command in progressive mode")

    print("PASS: TivanoCodeTools.wireToolDefinitions progressive MCP exposure (<=8 direct, >8 mcp_search/mcp_call) and deniesShell")
}

func checkTruncateModelOutput() throws {
    // 1. Short input passes through untouched
    let shortText = "alpha\nbeta\ngamma"
    let unchanged = TivanoCodeTools.truncateModelOutput(shortText, maxBytes: 1024, maxLines: 10, hint: "narrow")
    try expect(unchanged == shortText, "Short output must not be modified")

    // 2. Line cap preserves head + tail + hint and omits middle
    let hundredLines = (1...100).map { idx -> String in
        let padded = idx < 10 ? "00\(idx)" : (idx < 100 ? "0\(idx)" : "\(idx)")
        return "line-\(padded)"
    }.joined(separator: "\n")
    let lineCapped = TivanoCodeTools.truncateModelOutput(
        hundredLines,
        maxBytes: 100_000,
        maxLines: 10,
        hint: "narrow the search"
    )
    let lineCappedLines = lineCapped.split(separator: "\n", omittingEmptySubsequences: false)
    try expect(lineCappedLines.count == 11, "Expected 5 head + 1 marker + 5 tail = 11 lines, got \(lineCappedLines.count)")
    try expect(lineCapped.contains("line-001") && lineCapped.contains("line-005"), "Line-capped output must preserve head lines")
    try expect(lineCapped.contains("line-096") && lineCapped.contains("line-100"), "Line-capped output must preserve tail lines")
    try expect(!lineCapped.contains("line-050"), "Line-capped output must omit middle lines")
    try expect(
        lineCapped.contains("... [truncated 90 lines (") && lineCapped.contains("; narrow the search] ..."),
        "Line-capped output missing truncation hint: \(lineCapped)"
    )

    // 3. Byte cap enforces maxBytes while preserving head + tail + hint (ASCII)
    let longASCII = "HEAD_SENTINEL_" + String(repeating: "abcdef0123456789", count: 300) + "_TAIL_SENTINEL"
    let byteCapped = TivanoCodeTools.truncateModelOutput(
        longASCII,
        maxBytes: 600,
        maxLines: nil,
        hint: "use start_line"
    )
    try expect(byteCapped.utf8.count <= 600, "ASCII byte-capped output exceeded 600 bytes: \(byteCapped.utf8.count)")
    try expect(byteCapped.hasPrefix("HEAD_SENTINEL_"), "Byte-capped output must preserve head")
    try expect(byteCapped.hasSuffix("_TAIL_SENTINEL"), "Byte-capped output must preserve tail")
    try expect(
        byteCapped.contains("... [truncated ") && byteCapped.contains("; use start_line] ..."),
        "Byte-capped output missing marker/hint"
    )

    // 4. Multi-byte CJK + emoji UTF-8 boundary stress across consecutive byte caps (no newlines,
    //    forcing utf8Prefix/utf8Suffix to back off / advance cleanly to valid scalar boundaries)
    let multibyte = "中文头部🚀" + String(repeating: "汉字🌟测", count: 400) + "🎉尾部结束"
    for cap in 512...524 {
        let out = TivanoCodeTools.truncateModelOutput(
            multibyte,
            maxBytes: cap,
            maxLines: nil,
            hint: "slice narrower"
        )
        try expect(out.utf8.count <= cap, "Multi-byte output exceeded cap \(cap): \(out.utf8.count)")
        try expect(out.hasPrefix("中文头部🚀"), "Multi-byte output lost CJK+emoji head at cap=\(cap)")
        try expect(out.hasSuffix("🎉尾部结束"), "Multi-byte output lost emoji+CJK tail at cap=\(cap)")
        try expect(
            out.contains("... [truncated ") && out.contains("; slice narrower] ..."),
            "Multi-byte output missing truncation hint at cap=\(cap)"
        )
        let roundTrip = String(data: Data(out.utf8), encoding: .utf8)
        try expect(roundTrip == out, "Multi-byte output failed UTF-8 round-trip at cap=\(cap)")
        try expect(!out.unicodeScalars.contains("\u{FFFD}"), "Multi-byte output contains replacement scalar U+FFFD at cap=\(cap)")
    }

    // 5. Combined line + byte cap (both trigger)
    let manyLongLines = (1...40).map { idx in
        "row-\(idx):" + String(repeating: "数据✨", count: 25)
    }.joined(separator: "\n")
    let bothCapped = TivanoCodeTools.truncateModelOutput(
        manyLongLines,
        maxBytes: 512,
        maxLines: 8,
        hint: "narrow range"
    )
    try expect(bothCapped.utf8.count <= 512, "Combined line+byte cap exceeded 512 bytes: \(bothCapped.utf8.count)")
    try expect(bothCapped.hasPrefix("row-1:"), "Combined cap lost head")
    try expect(bothCapped.contains("... [truncated ") && bothCapped.contains("; narrow range] ..."), "Combined cap missing hint")
    try expect(String(data: Data(bothCapped.utf8), encoding: .utf8) == bothCapped, "Combined cap invalid UTF-8")

    print("PASS: TivanoCodeTools.truncateModelOutput enforces byte/line caps, head+tail+hint, and UTF-8 boundaries")
}

@MainActor
func checkWriteFileEditSnapshotsDiff(workDir: String) async throws {
    let fileURL = URL(fileURLWithPath: workDir).appendingPathComponent("sample.txt")
    let initialContent = """
    line 1: alpha
    line 2: old beta
    line 3: gamma
    """
    let updatedContent = """
    line 1: alpha
    line 2: new beta
    line 3: gamma
    line 4: delta
    """
    try initialContent.write(to: fileURL, atomically: true, encoding: .utf8)

    let recorder = EventRecorder()
    let counter = IDCounter()
    let tools = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { counter.next($0) }
    )

    let argsJSON = JSONValue.object([
        "path": .string("sample.txt"),
        "content": .string(updatedContent),
    ]).compactString
    let call = WirePendingToolCall(id: "call_write_1", name: "write_file", argumentsJSON: argsJSON)
    let result = await tools.executeSingle(call, isCancelled: { false })
    try expect(!result.isError, "write_file returned error: \(result.output)")
    try expect(result.callID == "call_write_1" && result.name == "write_file", "Unexpected tool result metadata")

    let onDisk = try String(contentsOf: fileURL, encoding: .utf8)
    try expect(onDisk == updatedContent, "Expected sample.txt on disk to match updated content")

    var matchedUpdate: ToolUpdate?
    for event in recorder.events {
        if case .toolUpdated(let id, let update) = event, id == "call_write_1" {
            matchedUpdate = update
        }
    }
    guard let update = matchedUpdate else {
        throw CheckFailure("Expected toolUpdated event for call_write_1")
    }
    try expect(update.status == .completed, "Expected toolUpdated status .completed, got \(String(describing: update.status))")
    guard let edits = update.edits, edits.count == 1 else {
        throw CheckFailure("Expected 1 FileEdit in toolUpdated, got \(String(describing: update.edits))")
    }
    let edit = edits[0]
    try expect(edit.path == "sample.txt", "Expected relative edit path sample.txt, got \(edit.path)")
    guard let diff = edit.diff, !diff.isEmpty else {
        throw CheckFailure("Expected non-empty unified diff from EditSnapshots")
    }
    try expect(diff.contains("@@"), "Expected unified diff hunk header in diff:\n\(diff)")
    try expect(diff.contains("-line 2: old beta"), "Expected deletion of old line in diff:\n\(diff)")
    try expect(diff.contains("+line 2: new beta"), "Expected addition of new line in diff:\n\(diff)")
    try expect(diff.contains("+line 4: delta"), "Expected addition of line 4 in diff:\n\(diff)")
    try expect(edit.deletions == 1 && edit.additions == 2, "Expected 1 deletion and 2 additions, got -\(edit.deletions) +\(edit.additions)")

    // Also verify end-to-end that write_file in Plan mode with fullAccess + approveAllRemaining
    // still emits an .approval request and leaves the file untouched when declined.
    let planRecorder = EventRecorder()
    let planToolsBox = LockedBox<TivanoCodeTools?>(nil)
    let planTools = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .plan,
        emitEvent: { event in
            planRecorder.append(event)
            if case .approval(let request) = event {
                Task { @MainActor in
                    planToolsBox.get()?.resolveApproval(request.id, optionID: "decline")
                }
            }
        },
        nextID: { counter.next($0) }
    )
    planToolsBox.set(planTools)
    planTools.approveAllRemaining = true

    let blockedArgs = JSONValue.object([
        "path": .string("sample.txt"),
        "content": .string("SHOULD NOT BE WRITTEN"),
    ]).compactString
    let blockedResult = await planTools.executeSingle(
        WirePendingToolCall(id: "call_write_plan", name: "write_file", argumentsJSON: blockedArgs),
        isCancelled: { false }
    )
    try expect(blockedResult.isError, "Declined write_file in Plan mode must return isError=true")
    let sawApproval = planRecorder.events.contains { event in
        if case .approval(let req) = event { return req.kind == .fileChange }
        return false
    }
    try expect(sawApproval, "write_file in Plan mode must emit a .fileChange approval request even under fullAccess+approveAllRemaining")
    let afterPlan = try String(contentsOf: fileURL, encoding: .utf8)
    try expect(afterPlan == updatedContent, "Declined Plan-mode write_file must not modify sample.txt")

    // Verify incremental per-call persistence in executeBatch when cancelled after first tool completes.
    let cancelAfterFirstBox = LockedBox(false)
    let persistedIDsBox = LockedBox<[String]>([])
    let batchCalls = [
        WirePendingToolCall(
            id: "call_batch_1",
            name: "write_file",
            argumentsJSON: JSONValue.object(["path": .string("batch1.txt"), "content": .string("one")]).compactString
        ),
        WirePendingToolCall(
            id: "call_batch_2",
            name: "write_file",
            argumentsJSON: JSONValue.object(["path": .string("batch2.txt"), "content": .string("two")]).compactString
        ),
    ]
    let batchResults = await tools.executeBatch(
        batchCalls,
        isCancelled: { cancelAfterFirstBox.get() },
        onToolAccounted: { _ in },
        onResultCompleted: { completed in
            var list = persistedIDsBox.get()
            list.append(completed.callID)
            persistedIDsBox.set(list)
            cancelAfterFirstBox.set(true)
        }
    )
    try expect(persistedIDsBox.get() == ["call_batch_1"] && batchResults.count == 1, "Completed tool result must be persisted before subsequent cancelled tool")

    print("PASS: write_file emits toolUpdated with unified diff via EditSnapshots and respects Plan-mode approval gate")
}

@MainActor
func runAll() async throws {
    let tempWorkDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("tivano-code-tools-work-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempWorkDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempWorkDir) }

    let resolvedWorkDir = tempWorkDir.resolvingSymlinksInPath().path

    try checkPlanModeSafetyPromise(workDir: resolvedWorkDir)
    try await checkProgressiveMCPExposure(workDir: resolvedWorkDir)
    try checkTruncateModelOutput()
    try await checkWriteFileEditSnapshotsDiff(workDir: resolvedWorkDir)
    try await checkMCPImagePreservation(workDir: resolvedWorkDir)
}

@MainActor
func checkMCPImagePreservation(workDir: String) async throws {
    let recorder = EventRecorder()
    let stubTool = MCPHub.Tool(
        server: "browser",
        name: "screenshot",
        description: "Capture screenshot",
        inputSchema: .object(["type": .string("object")])
    )
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    await MCPHub.shared.setStubTools([stubTool])
    await MCPHub.shared.setStubCallResult(
        MCPHub.Result(
            text: "[image]",
            isError: false,
            images: [MCPImagePayload(mimeType: "image/png", base64: pngBase64)]
        )
    )
    defer {
        Task { await MCPHub.shared.setStubCallResult(nil) }
    }

    let ids = IDCounter()
    let tools = TivanoCodeTools(
        workingDirectory: workDir,
        additionalDirectories: [],
        readOnlyFiles: [],
        deniesShell: false,
        runtimeMode: .fullAccess,
        interactionMode: .build,
        emitEvent: { recorder.append($0) },
        nextID: { ids.next($0) }
    )
    try await tools.ensureMCPToolsDiscovered(isCancelled: { false })
    let results = await tools.executeBatch(
        [WirePendingToolCall(id: "call_mcp_img", name: "mcp__browser__screenshot", argumentsJSON: "{}")],
        isCancelled: { false },
        onToolAccounted: { _ in }
    )
    try expect(results.count == 1, "Expected 1 MCP tool result")
    try expect(results[0].images.count == 1, "Expected MCP image payload preserved on TivanoToolExecutionResult")
    try expect(results[0].images[0].mimeType == "image/png" && results[0].images[0].base64 == pngBase64, "Preserved MCP image payload mismatch")
    let updatedImages = recorder.events.compactMap { event -> [Attachment]? in
        guard case .toolUpdated(let id, let update) = event, id == "call_mcp_img" else { return nil }
        return update.images
    }.flatMap { $0 }
    try expect(updatedImages.count == 1 && updatedImages[0].mimeType == "image/png", "Expected ToolUpdate.images attachment for MCP screenshot")
    print("PASS: MCP image payloads preserved on TivanoToolExecutionResult and ToolUpdate.images")
}

@main
struct Checks {
    static func main() async throws {
        try await runAll()
    }
}
'''


def main() -> int:
    for path in SOURCES:
        if not path.is_file():
            print(f"FAIL: missing required source file: {path}", file=sys.stderr)
            return 1

    with tempfile.TemporaryDirectory(prefix="tivano-code-tools-checks-") as folder:
        out = Path(folder)
        harness = out / "Harness.swift"
        binary = out / "tools-checks"
        harness.write_text(SWIFT_SHIMS_AND_HARNESS, encoding="utf-8")

        compile_cmd = [
            "xcrun",
            "swiftc",
            "-swift-version",
            "6",
            "-parse-as-library",
            "-j",
            "4",
            "-module-cache-path",
            str(out / "ModuleCache"),
            *[str(path) for path in SOURCES],
            str(harness),
            "-o",
            str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            print(f"FAIL: swiftc failed (exit {compiled.returncode}):\n{detail}", file=sys.stderr)
            return 1

        env = os.environ.copy()
        env["HOME"] = str(out)
        env["TMPDIR"] = str(out)

        run = subprocess.run(
            [str(binary)],
            cwd=out,
            env=env,
            capture_output=True,
            text=True,
            timeout=90,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            print(f"FAIL: tools check binary exited {run.returncode}", file=sys.stderr)
            return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
