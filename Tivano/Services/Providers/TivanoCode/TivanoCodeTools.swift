import Foundation

/// Outcome of executing one tool call for the model transcript.
struct TivanoToolExecutionResult: Sendable {
    var callID: String
    var name: String
    var output: String
    var isError: Bool
    var images: [MCPImagePayload] = []
}

/// Local coding tools + progressive MCP hub tools for `TivanoCodeSession`.
///
/// Wraps `NativeFileTools`, `EditSnapshots` (so `write_file` records real before/after
/// diffs on existing files), `Shell.run`, and `MCPHub.shared` with strict output caps,
/// plan-mode approval enforcement, and concurrent batching for approval-free reads.
@MainActor
final class TivanoCodeTools {
    /// Maximum number of MCP tools exposed directly before switching to `mcp_search` + `mcp_call`.
    static let directMCPToolLimit = 8
    /// Maximum concurrent approval-free read-only tool calls per batch.
    static let maxConcurrentReads = 4
    /// Model-bound output caps (UTF-8 bytes / lines).
    static let readFileMaxBytes = 48_000
    static let commandOutputMaxBytes = 24_000
    static let commandOutputMaxLines = 500
    static let searchOutputMaxBytes = 24_000
    static let searchOutputMaxLines = 500
    static let mcpOutputMaxBytes = 24_000
    static let mcpOutputMaxLines = 500

    private let fileTools: NativeFileTools
    private let workingDirectory: String
    private let deniesShell: Bool
    private var editSnapshots = EditSnapshots()
    private var mcpTools: [MCPHub.Tool] = []
    private var didLoadMCPTools = false
    private var interrupted = false
    private var isStopping = false
    private var pendingApprovals: [String: CheckedContinuation<Bool, Never>] = [:]

    var runtimeMode: RuntimeMode
    var interactionMode: InteractionMode
    var approveAllRemaining = false

    private let emitEvent: (ProviderEvent) -> Void
    private let nextID: (String) -> String

    init(
        workingDirectory: String,
        additionalDirectories: [String],
        readOnlyFiles: [String] = [],
        deniesShell: Bool,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        emitEvent: @escaping (ProviderEvent) -> Void,
        nextID: @escaping (String) -> String
    ) {
        self.workingDirectory = workingDirectory
        self.deniesShell = deniesShell
        self.fileTools = NativeFileTools(
            workingDirectory: workingDirectory,
            additionalDirectories: additionalDirectories,
            readOnlyFiles: readOnlyFiles
        )
        self.runtimeMode = runtimeMode
        self.interactionMode = interactionMode
        self.emitEvent = emitEvent
        self.nextID = nextID
    }

    var usesProgressiveMCPExposure: Bool {
        mcpTools.count > Self.directMCPToolLimit
    }

    /// Summary line for the system prompt. Uses `MCPHub.configuredServerIDs()` without
    /// spawning MCP processes when discovery has not yet run.
    func mcpSummaryLine() -> String? {
        let serverIDs: [String]
        if didLoadMCPTools {
            serverIDs = Array(Set(mcpTools.map(\.server))).sorted()
        } else {
            serverIDs = MCPHub.configuredServerIDs()
        }
        return SystemPromptBuilder.mcpSummaryLine(
            serverIDs: serverIDs,
            progressive: didLoadMCPTools && usesProgressiveMCPExposure
        )
    }

    func ensureMCPToolsDiscovered(isCancelled: () -> Bool) async throws {
        interrupted = isCancelled()
        try Task.checkCancellation()
        guard !interrupted, !isStopping else { throw CancellationError() }
        try await discoverMCPTools()
        if isCancelled() {
            interrupted = true
            mcpTools = []
            didLoadMCPTools = false
            throw CancellationError()
        }
    }

    /// Cancellation-safe MCP tool discovery matching `DiscoveryHarness` in `runtime_audit_checks.py`.
    private func discoverMCPTools() async throws {
        guard !didLoadMCPTools else { return }
        let tools = try await MCPHub.shared.tools()
        try Task.checkCancellation()
        guard !interrupted, !isStopping else { throw CancellationError() }
        mcpTools = tools
        didLoadMCPTools = true
    }

    /// Deterministic tool definitions kept constant across every round of a turn.
    /// When `mcpTools.count <= 8`, MCP schemas are exposed directly (sorted by `callName`);
    /// when `> 8`, only the two fixed meta-tools `mcp_search` and `mcp_call` are exposed.
    func wireToolDefinitions() -> [WireToolDefinition] {
        var defs = deniesShell
            ? Self.builtInToolDefinitions.filter { $0.name != "run_command" }
            : Self.builtInToolDefinitions

        guard !mcpTools.isEmpty else { return defs }
        if mcpTools.count <= Self.directMCPToolLimit {
            defs.append(contentsOf: mcpTools.map { tool in
                WireToolDefinition(
                    name: tool.callName,
                    description: tool.description,
                    inputSchema: tool.inputSchema
                )
            })
        } else {
            defs.append(Self.mcpSearchDefinition)
            defs.append(Self.mcpCallDefinition)
        }
        return defs
    }

    // MARK: - Approvals

    func resetTurnApprovals() {
        approveAllRemaining = false
    }

    func resolveApproval(_ requestID: String, optionID: String) {
        guard let continuation = pendingApprovals.removeValue(forKey: requestID) else { return }
        if optionID == "always" { approveAllRemaining = true }
        continuation.resume(returning: optionID == "allow" || optionID == "always")
        emitEvent(.requestResolved(id: requestID))
    }

    func cancelPendingApprovals() {
        let waiting = pendingApprovals
        pendingApprovals.removeAll()
        for (_, continuation) in waiting {
            continuation.resume(returning: false)
        }
        editSnapshots.removeAll()
    }

    /// Plan mode is a hard safety promise: `.edit`, `.command`, and `.mcp` ALWAYS
    /// require explicit user approval even when `approveAllRemaining` is set.
    func requiresApproval(kind: ToolCall.Kind) -> Bool {
        let planBlocks = interactionMode == .plan && (kind == .edit || kind == .command || kind == .mcp)
        if planBlocks { return true }
        if approveAllRemaining { return false }
        switch runtimeMode {
        case .supervised:
            return true
        case .autoAcceptEdits, .auto:
            return kind == .command || kind == .mcp
        case .fullAccess:
            return false
        }
    }

    /// The read-only tool kinds eligible for concurrent batching when approval-free.
    nonisolated static func readOnlyKind(for name: String) -> ToolCall.Kind? {
        switch name {
        case "read_file": return .read
        case "list_files", "search_text", "mcp_search": return .search
        default: return nil
        }
    }

    // MARK: - Batch & Single Dispatch

    /// Dispatches a round's tool calls in model order. Up to 4 consecutive approval-free
    /// read-only calls (`read_file`, `list_files`, `search_text`, `mcp_search`) execute
    /// concurrently while preserving result order; every other call acts as a serial barrier.
    func executeBatch(
        _ calls: [WirePendingToolCall],
        isCancelled: @escaping @MainActor @Sendable () -> Bool,
        onToolAccounted: (WirePendingToolCall) -> Void,
        onResultCompleted: ((TivanoToolExecutionResult) async throws -> Void)? = nil
    ) async rethrows -> [TivanoToolExecutionResult] {
        var results: [TivanoToolExecutionResult] = []
        results.reserveCapacity(calls.count)

        func wasAbortedMidFlight(_ item: TivanoToolExecutionResult) -> Bool {
            item.isError && item.output == "Stopped." && (isCancelled() || Task.isCancelled)
        }

        var index = 0
        while index < calls.count {
            if isCancelled() || Task.isCancelled { break }
            let call = calls[index]
            if let kind = Self.readOnlyKind(for: call.name), !requiresApproval(kind: kind) {
                var end = index
                while end < calls.count,
                      let nextKind = Self.readOnlyKind(for: calls[end].name),
                      !requiresApproval(kind: nextKind) {
                    end += 1
                }
                let batch = Array(calls[index..<end])
                for item in batch { onToolAccounted(item) }
                let batchResults = await executeConcurrentReadBatch(batch, isCancelled: isCancelled)
                for item in batchResults where !wasAbortedMidFlight(item) {
                    try await onResultCompleted?(item)
                    results.append(item)
                }
                if isCancelled() || Task.isCancelled { break }
                index = end
                continue
            }

            onToolAccounted(call)
            let result = await executeSingle(call, isCancelled: isCancelled)
            if !wasAbortedMidFlight(result) {
                try await onResultCompleted?(result)
                results.append(result)
            }
            if isCancelled() || Task.isCancelled { break }
            index += 1
        }
        return results
    }

    private func executeConcurrentReadBatch(
        _ batch: [WirePendingToolCall],
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> [TivanoToolExecutionResult] {
        var ordered = [TivanoToolExecutionResult?](repeating: nil, count: batch.count)
        await withTaskGroup(of: (Int, TivanoToolExecutionResult).self) { group in
            let limit = min(Self.maxConcurrentReads, batch.count)
            var next = 0
            while next < limit {
                let slot = next
                let tool = batch[slot]
                group.addTask {
                    let result = await self.executeSingle(tool, isCancelled: isCancelled)
                    return (slot, result)
                }
                next += 1
            }
            while let (slot, result) = await group.next() {
                ordered[slot] = result
                if isCancelled() || Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if next < batch.count {
                    let nextSlot = next
                    let nextTool = batch[nextSlot]
                    group.addTask {
                        let nextResult = await self.executeSingle(nextTool, isCancelled: isCancelled)
                        return (nextSlot, nextResult)
                    }
                    next += 1
                }
            }
        }
        return ordered.compactMap { $0 }
    }

    func executeSingle(
        _ tool: WirePendingToolCall,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        guard !Task.isCancelled, !isCancelled() else {
            return TivanoToolExecutionResult(callID: tool.id, name: tool.name, output: "Stopped.", isError: true)
        }
        let args = JSONValue.parse(tool.argumentsJSON) ?? .object([:])
        let callID = tool.id

        // Direct MCP tool (`mcp__server__tool`).
        if let (server, name) = MCPHub.parse(callName: tool.name) {
            return await executeMCPCall(
                callID: callID,
                toolName: tool.name,
                server: server,
                mcpTool: name,
                arguments: args,
                isCancelled: isCancelled
            )
        }

        // Progressive MCP meta-tools.
        if tool.name == "mcp_search" {
            return await executeMCPSearch(callID: callID, args: args, isCancelled: isCancelled)
        }
        if tool.name == "mcp_call" {
            let server = args["server"]?.string?.trimmed ?? ""
            let mcpTool = args["tool"]?.string?.trimmed ?? ""
            let mcpArgs = args["arguments"] ?? .object([:])
            guard !server.isEmpty, !mcpTool.isEmpty else {
                let message = "Error: mcp_call requires non-empty `server` and `tool` arguments."
                emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .mcp, title: "MCP call")))
                emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: message, status: .failed)))
                return TivanoToolExecutionResult(callID: callID, name: tool.name, output: message, isError: true)
            }
            return await executeMCPCall(
                callID: callID,
                toolName: tool.name,
                server: server,
                mcpTool: mcpTool,
                arguments: mcpArgs,
                isCancelled: isCancelled
            )
        }

        // Validate path containment up front for all built-in filesystem tools.
        if ["read_file", "write_file", "edit_file", "list_files", "search_text"].contains(tool.name) {
            let path = args["path"]?.string ?? ""
            let acceptsRoot = tool.name == "list_files" || tool.name == "search_text"
            let isWrite = tool.name == "write_file" || tool.name == "edit_file"
            let allowsReadOnly = tool.name == "read_file" || tool.name == "search_text"
            do {
                _ = try fileTools.resolveURL(
                    acceptsRoot && path.trimmed.isEmpty ? "." : path,
                    forWriting: isWrite,
                    allowReadOnlyFiles: allowsReadOnly
                )
            } catch {
                guard !Task.isCancelled, !isCancelled() else {
                    return TivanoToolExecutionResult(callID: callID, name: tool.name, output: "Stopped.", isError: true)
                }
                let kind: ToolCall.Kind = (tool.name == "write_file" || tool.name == "edit_file")
                    ? .edit
                    : (acceptsRoot ? .search : .read)
                emitEvent(.toolStarted(id: callID, call: ToolCall(kind: kind, title: path)))
                emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
                return TivanoToolExecutionResult(callID: callID, name: tool.name, output: "Error: \(error.localizedDescription)", isError: true)
            }
        }

        switch tool.name {
        case "read_file":
            return await executeReadFile(callID: callID, args: args, isCancelled: isCancelled)
        case "list_files":
            return await executeListFiles(callID: callID, args: args, isCancelled: isCancelled)
        case "search_text":
            return await executeSearchText(callID: callID, args: args, isCancelled: isCancelled)
        case "write_file":
            return await executeWriteFile(callID: callID, args: args, isCancelled: isCancelled)
        case "edit_file":
            return await executeEditFile(callID: callID, args: args, isCancelled: isCancelled)
        case "run_command":
            return await executeRunCommand(callID: callID, args: args, isCancelled: isCancelled)
        default:
            emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .other, title: tool.name)))
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: "Unknown tool.", status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: tool.name, output: "Error: unknown tool \(tool.name).", isError: true)
        }
    }

    // MARK: - Individual Tool Implementations

    private func executeReadFile(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let path = args["path"]?.string ?? ""
        let display = fileTools.displayPath(path)
        emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .read, title: display)))
        guard await approveIfNeeded(
            kind: .read,
            title: String(format: AppText.localized("Read %@"), display),
            detail: path,
            isCancelled: isCancelled
        ) else {
            return declined(callID: callID, name: "read_file")
        }
        do {
            let text = try await fileTools.readFile(path, startLine: args["start_line"]?.int, lineCount: args["line_count"]?.int)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "read_file", output: "Stopped.", isError: true)
            }
            let capped = Self.truncateModelOutput(
                text,
                maxBytes: Self.readFileMaxBytes,
                maxLines: nil,
                hint: "use start_line and line_count to read a narrower range"
            )
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: Self.timelineSummary(text, limit: 4_000), status: .completed)))
            return TivanoToolExecutionResult(callID: callID, name: "read_file", output: capped, isError: false)
        } catch {
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "read_file", output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: "read_file", output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeListFiles(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let path = args["path"]?.string ?? ""
        let title = path.isEmpty ? (workingDirectory as NSString).lastPathComponent : fileTools.displayPath(path)
        emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .search, title: title)))
        guard await approveIfNeeded(kind: .search, title: title, detail: path, isCancelled: isCancelled) else {
            return declined(callID: callID, name: "list_files")
        }
        do {
            let text = try await fileTools.listFiles(path, recursive: args["recursive"]?.bool ?? false)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "list_files", output: "Stopped.", isError: true)
            }
            let capped = Self.truncateModelOutput(
                text,
                maxBytes: Self.searchOutputMaxBytes,
                maxLines: Self.searchOutputMaxLines,
                hint: "pass a subdirectory path"
            )
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: Self.timelineSummary(text, limit: 4_000), status: .completed)))
            return TivanoToolExecutionResult(callID: callID, name: "list_files", output: capped, isError: false)
        } catch {
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "list_files", output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: "list_files", output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeSearchText(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let pattern = args["pattern"]?.string ?? ""
        let path = args["path"]?.string ?? ""
        let call = ToolCall(
            kind: .search,
            title: pattern.isEmpty ? "Search" : pattern,
            detail: path.isEmpty ? nil : fileTools.displayPath(path)
        )
        emitEvent(.toolStarted(id: callID, call: call))
        guard await approveIfNeeded(
            kind: .search,
            title: String(format: AppText.localized("Search for “%@”"), pattern),
            detail: path.isEmpty ? nil : path,
            isCancelled: isCancelled
        ) else {
            return declined(callID: callID, name: "search_text")
        }
        do {
            let text = try await fileTools.searchText(pattern: pattern, path: path, regex: args["regex"]?.bool ?? false)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "search_text", output: "Stopped.", isError: true)
            }
            let capped = Self.truncateModelOutput(
                text,
                maxBytes: Self.searchOutputMaxBytes,
                maxLines: Self.searchOutputMaxLines,
                hint: "narrow the search pattern or path"
            )
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: Self.timelineSummary(text, limit: 6_000), status: .completed)))
            return TivanoToolExecutionResult(callID: callID, name: "search_text", output: capped, isError: false)
        } catch {
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "search_text", output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: "search_text", output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeWriteFile(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let path = args["path"]?.string ?? ""
        let content = args["content"]?.string ?? ""
        let display = fileTools.displayPath(path)
        let resolvedPath = (try? fileTools.resolveURL(path).path) ?? path

        // Capture real pre-write content so overwriting an existing file produces a true diff.
        editSnapshots.capture(callID, path: resolvedPath)
        let beforeText = editSnapshots.text(callID)

        var call = ToolCall(kind: .edit, title: display)
        call.edits = [FileEdit(path: display, old: beforeText, new: content)]
        emitEvent(.toolStarted(id: callID, call: call))

        guard await approveIfNeeded(
            kind: .edit,
            title: String(format: AppText.localized("Write %@"), display),
            detail: nil,
            isCancelled: isCancelled
        ) else {
            editSnapshots.discard(callID)
            return declined(callID: callID, name: "write_file")
        }
        do {
            try await fileTools.writeFile(path: path, content: content)
            guard !Task.isCancelled, !isCancelled() else {
                editSnapshots.discard(callID)
                return TivanoToolExecutionResult(callID: callID, name: "write_file", output: "Stopped.", isError: true)
            }
            let canonicalRoot = (try? fileTools.resolveURL(".").path) ?? workingDirectory
            let edits = editSnapshots.finish(callID, path: resolvedPath, relativeTo: canonicalRoot)
                ?? [FileEdit(path: display, old: beforeText, new: content)]
            let message = "Wrote \(display) (\(content.utf8.count) bytes)."
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(
                output: message,
                status: .completed,
                edits: edits
            )))
            return TivanoToolExecutionResult(callID: callID, name: "write_file", output: message, isError: false)
        } catch {
            editSnapshots.discard(callID)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "write_file", output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: "write_file", output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeEditFile(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let path = args["path"]?.string ?? ""
        let old = args["old_string"]?.string ?? args["old_text"]?.string ?? ""
        let new = args["new_string"]?.string ?? args["new_text"]?.string ?? ""
        let display = fileTools.displayPath(path)

        var call = ToolCall(kind: .edit, title: display)
        call.edits = [FileEdit(path: display, old: old, new: new)]
        emitEvent(.toolStarted(id: callID, call: call))

        guard await approveIfNeeded(
            kind: .edit,
            title: String(format: AppText.localized("Edit %@"), display),
            detail: nil,
            isCancelled: isCancelled
        ) else {
            return declined(callID: callID, name: "edit_file")
        }
        do {
            try await fileTools.editFile(path: path, old: old, new: new)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "edit_file", output: "Stopped.", isError: true)
            }
            let message = "Edited \(display)."
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(
                output: message,
                status: .completed,
                edits: [FileEdit(path: display, old: old, new: new)]
            )))
            return TivanoToolExecutionResult(callID: callID, name: "edit_file", output: message, isError: false)
        } catch {
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: "edit_file", output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: "edit_file", output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeRunCommand(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let command = ToolTitles.unwrapShell(args["command"]?.string ?? "")
        emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .command, title: command.isEmpty ? "Run command" : command)))
        if deniesShell {
            let message = "Shell command execution is disabled in this session."
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: message, status: .declined)))
            return TivanoToolExecutionResult(callID: callID, name: "run_command", output: "Error: \(message)", isError: true)
        }
        guard await approveIfNeeded(kind: .command, title: command, detail: nil, isCancelled: isCancelled) else {
            return declined(callID: callID, name: "run_command")
        }

        let result = await runShellCommand(command)
        guard !Task.isCancelled, !isCancelled() else {
            return TivanoToolExecutionResult(callID: callID, name: "run_command", output: "Stopped.", isError: true)
        }
        var update = ToolUpdate()
        update.output = result.output.isEmpty ? "" : Self.timelineSummary(result.output, limit: 12_000)
        update.exitCode = Int(result.exitCode)
        update.status = result.exitCode == 0 ? .completed : .failed
        emitEvent(.toolUpdated(id: callID, update: update))

        let modelBody = result.output.isEmpty
            ? "(exit \(result.exitCode), no output)"
            : "exit \(result.exitCode)\n" + Self.truncateModelOutput(
                result.output,
                maxBytes: Self.commandOutputMaxBytes,
                maxLines: Self.commandOutputMaxLines,
                hint: "narrow the command output if needed"
            )
        return TivanoToolExecutionResult(
            callID: callID,
            name: "run_command",
            output: modelBody,
            isError: result.exitCode != 0
        )
    }

    private func executeMCPSearch(
        callID: String,
        args: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let query = args["query"]?.string?.trimmed ?? ""
        let serverFilter = args["server"]?.string?.trimmed ?? ""
        let title = query.isEmpty
            ? (serverFilter.isEmpty ? "Search MCP tools" : "MCP tools · \(serverFilter)")
            : "MCP search · \(query)"
        emitEvent(.toolStarted(id: callID, call: ToolCall(kind: .search, title: title)))
        guard await approveIfNeeded(kind: .search, title: title, detail: query.isEmpty ? nil : query, isCancelled: isCancelled) else {
            return declined(callID: callID, name: "mcp_search")
        }

        let needle = query.lowercased()
        let serverNeedle = serverFilter.lowercased()
        let matches = mcpTools.filter { tool in
            if !serverNeedle.isEmpty, tool.server.lowercased() != serverNeedle {
                return false
            }
            guard !needle.isEmpty else { return true }
            return tool.server.lowercased().contains(needle)
                || tool.name.lowercased().contains(needle)
                || tool.callName.lowercased().contains(needle)
                || tool.description.lowercased().contains(needle)
        }

        let payload: String
        if matches.isEmpty {
            let servers = Array(Set(mcpTools.map(\.server))).sorted().joined(separator: ", ")
            payload = "No matching MCP tools found. Available servers: \(servers.isEmpty ? "(none)" : servers)."
        } else {
            let limited = Array(matches.prefix(20))
            let items: [JSONValue] = limited.map { tool in
                .object([
                    "server": .string(tool.server),
                    "tool": .string(tool.name),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema,
                ])
            }
            var body = JSONValue.object([
                "totalMatches": .int(matches.count),
                "shown": .int(limited.count),
                "tools": .array(items),
            ]).prettyString
            if matches.count > limited.count {
                body += "\n...(showing \(limited.count) of \(matches.count) matching MCP tools; narrow `query` or `server`)"
            }
            payload = Self.truncateModelOutput(
                body,
                maxBytes: Self.mcpOutputMaxBytes,
                maxLines: Self.mcpOutputMaxLines,
                hint: "narrow query or server"
            )
        }

        emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: Self.timelineSummary(payload, limit: 6_000), status: .completed)))
        return TivanoToolExecutionResult(callID: callID, name: "mcp_search", output: payload, isError: false)
    }

    private func executeMCPCall(
        callID: String,
        toolName: String,
        server: String,
        mcpTool: String,
        arguments: JSONValue,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> TivanoToolExecutionResult {
        let callName = "mcp__\(server)__\(mcpTool)"
        emitEvent(.toolStarted(
            id: callID,
            call: ToolCall(kind: .mcp, title: "\(server) · \(mcpTool)", detail: arguments.isNull ? nil : arguments.prettyString)
        ))
        guard await approveIfNeeded(
            kind: .mcp,
            title: String(format: AppText.localized("Call %@ %@"), server, mcpTool),
            detail: arguments.compactString,
            isCancelled: isCancelled
        ) else {
            return declined(callID: callID, name: toolName)
        }
        do {
            let result = try await MCPHub.shared.call(callName, arguments: arguments)
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: toolName, output: "Stopped.", isError: true)
            }
            let attachments: [Attachment]
            if result.images.isEmpty {
                attachments = []
            } else {
                let imageBlocks: [JSONValue] = result.images.map { image in
                    .object([
                        "type": .string("image"),
                        "data": .string(image.base64),
                        "mimeType": .string(image.mimeType),
                    ])
                }
                attachments = await ToolImages.blocks(JSONValue.array(imageBlocks))
                guard !Task.isCancelled, !isCancelled() else {
                    return TivanoToolExecutionResult(callID: callID, name: toolName, output: "Stopped.", isError: true)
                }
            }
            let capped = Self.truncateModelOutput(
                result.text,
                maxBytes: Self.mcpOutputMaxBytes,
                maxLines: Self.mcpOutputMaxLines
            )
            if result.isError {
                emitEvent(.toolUpdated(
                    id: callID,
                    update: ToolUpdate(
                        output: Self.timelineSummary(result.text, limit: 12_000),
                        status: .failed,
                        images: attachments.isEmpty ? nil : attachments
                    )
                ))
                let message = capped.isEmpty ? "Error: the MCP tool reported failure with no output." : capped
                return TivanoToolExecutionResult(
                    callID: callID,
                    name: toolName,
                    output: message,
                    isError: true,
                    images: result.images
                )
            }
            emitEvent(.toolUpdated(
                id: callID,
                update: ToolUpdate(
                    output: Self.timelineSummary(result.text, limit: 12_000),
                    status: .completed,
                    images: attachments.isEmpty ? nil : attachments
                )
            ))
            return TivanoToolExecutionResult(
                callID: callID,
                name: toolName,
                output: capped.isEmpty ? "(no output)" : capped,
                isError: false,
                images: result.images
            )
        } catch {
            guard !Task.isCancelled, !isCancelled() else {
                return TivanoToolExecutionResult(callID: callID, name: toolName, output: "Stopped.", isError: true)
            }
            emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: error.localizedDescription, status: .failed)))
            return TivanoToolExecutionResult(callID: callID, name: toolName, output: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    private func runShellCommand(_ command: String) async -> (output: String, exitCode: Int32) {
        let trimmed = command.trimmed
        guard !trimmed.isEmpty else { return ("Error: a command is required.", 1) }
        let shell = URL(fileURLWithPath: "/bin/zsh")
        let directory = URL(fileURLWithPath: workingDirectory)
        guard let result = try? await Shell.run(
            shell,
            ["-lc", trimmed],
            in: directory,
            environment: LoginEnvironment.current,
            timeout: 120,
            outputLimit: 64_000
        ) else {
            return ("The command could not start.", 1)
        }
        let combined = (result.output + (result.errorOutput.isEmpty ? "" : "\n" + result.errorOutput)).trimmed
        return (combined, result.status)
    }

    private func approveIfNeeded(
        kind: ToolCall.Kind,
        title: String,
        detail: String?,
        isCancelled: @escaping @MainActor @Sendable () -> Bool
    ) async -> Bool {
        if isCancelled() || Task.isCancelled { return false }
        guard requiresApproval(kind: kind) else { return true }

        let id = nextID("approval")
        let approvalKind: ApprovalRequest.Kind = switch kind {
        case .command: .command
        case .edit: .fileChange
        default: .tool
        }
        let options: [ApprovalRequest.Option] = [
            .init(id: "allow", title: "Approve", role: .approve),
            .init(id: "always", title: "Approve for turn", role: .approveAlways),
            .init(id: "decline", title: "Decline", role: .decline),
        ]
        emitEvent(.approval(ApprovalRequest(
            id: id,
            kind: approvalKind,
            title: title,
            detail: detail,
            options: options,
            toolItemID: nil
        )))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, !isCancelled() else {
                    continuation.resume(returning: false)
                    return
                }
                pendingApprovals[id] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pendingApprovals.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    private func declined(callID: String, name: String) -> TivanoToolExecutionResult {
        emitEvent(.toolUpdated(id: callID, update: ToolUpdate(output: "The user declined this action.", status: .declined)))
        return TivanoToolExecutionResult(
            callID: callID,
            name: name,
            output: "The user declined this action. Ask how to proceed instead of retrying it.",
            isError: true
        )
    }

    // MARK: - Output Caps

    /// Caps tool output returned to the model while preserving both head and tail
    /// along with a clear truncation hint.
    nonisolated static func truncateModelOutput(
        _ text: String,
        maxBytes: Int,
        maxLines: Int?,
        hint: String? = nil
    ) -> String {
        let originalBytes = text.utf8.count
        let hintSuffix = hint.map { "; \($0)" } ?? ""
        var working = text

        if let maxLines, maxLines >= 2 {
            let lines = working.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count > maxLines {
                let headCount = maxLines / 2
                let tailCount = maxLines - headCount
                let omitted = lines.count - maxLines
                let head = lines.prefix(headCount).joined(separator: "\n")
                let tail = lines.suffix(tailCount).joined(separator: "\n")
                working = "\(head)\n... [truncated \(omitted) lines (\(originalBytes) bytes total)\(hintSuffix)] ...\n\(tail)"
            }
        }

        guard working.utf8.count > maxBytes, maxBytes > 256 else { return working }

        let markerTemplate = "\n... [truncated \(working.utf8.count - maxBytes) bytes (\(originalBytes) bytes total)\(hintSuffix)] ...\n"
        let budget = max(64, maxBytes - markerTemplate.utf8.count - 32)
        let headBudget = budget / 2
        let tailBudget = budget - headBudget

        let head = utf8Prefix(working, maxBytes: headBudget)
        let tail = utf8Suffix(working, maxBytes: tailBudget)
        let omittedBytes = max(0, originalBytes - head.utf8.count - tail.utf8.count)
        let marker = "\n... [truncated \(omittedBytes) bytes (\(originalBytes) bytes total)\(hintSuffix)] ...\n"
        return head + marker + tail
    }

    private nonisolated static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var index = text.utf8.index(text.startIndex, offsetBy: maxBytes, limitedBy: text.endIndex) ?? text.endIndex
        while index > text.startIndex, String.Index(index, within: text) == nil {
            index = text.utf8.index(before: index)
        }
        let scalarIndex = String.Index(index, within: text) ?? text.startIndex
        let slice = text[..<scalarIndex]
        if let newline = slice.lastIndex(of: "\n"), slice.distance(from: newline, to: slice.endIndex) < 200 {
            return String(slice[..<newline])
        }
        return String(slice)
    }

    private nonisolated static func utf8Suffix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var index = text.utf8.index(text.endIndex, offsetBy: -maxBytes, limitedBy: text.startIndex) ?? text.startIndex
        while index < text.endIndex, String.Index(index, within: text) == nil {
            index = text.utf8.index(after: index)
        }
        let scalarIndex = String.Index(index, within: text) ?? text.endIndex
        let slice = text[scalarIndex...]
        if let newline = slice.firstIndex(of: "\n"), slice.distance(from: slice.startIndex, to: newline) < 200 {
            return String(slice[slice.index(after: newline)...])
        }
        return String(slice)
    }

    private nonisolated static func timelineSummary(_ text: String, limit: Int) -> String {
        guard text.utf8.count > limit, text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n...(truncated)"
    }

    // MARK: - Tool Schemas

    private static let builtInToolDefinitions: [WireToolDefinition] = [
        WireToolDefinition(
            name: "read_file",
            description: "Read a file inside the project. Path is relative to the project root. Reads the whole file by default; for large files pass start_line and line_count to read a specific slice.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("Relative file path")]),
                    "start_line": .object(["type": .string("integer"), "description": .string("First line to read, counted from 1")]),
                    "line_count": .object(["type": .string("integer"), "description": .string("How many lines to read from start_line")]),
                ]),
                "required": .array([.string("path")]),
            ])
        ),
        WireToolDefinition(
            name: "list_files",
            description: "List files in a directory inside the project.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string"), "description": .string("Relative directory, empty for the root")]),
                    "recursive": .object(["type": .string("boolean")]),
                ]),
            ])
        ),
        WireToolDefinition(
            name: "search_text",
            description: "Search file contents for a fixed string or regex.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "pattern": .object(["type": .string("string")]),
                    "path": .object(["type": .string("string"), "description": .string("Relative directory or file")]),
                    "regex": .object(["type": .string("boolean")]),
                ]),
                "required": .array([.string("pattern")]),
            ])
        ),
        WireToolDefinition(
            name: "write_file",
            description: "Create or overwrite a file inside the project with the full new content.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "content": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("path"), .string("content")]),
            ])
        ),
        WireToolDefinition(
            name: "edit_file",
            description: "Replace one exact block of text in a file with new text. old_string must appear exactly once.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "old_string": .object(["type": .string("string")]),
                    "new_string": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("path"), .string("old_string"), .string("new_string")]),
            ])
        ),
        WireToolDefinition(
            name: "run_command",
            description: "Run a shell command in the project root and capture its output.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("command")]),
            ])
        ),
    ]

    private static let mcpSearchDefinition = WireToolDefinition(
        name: "mcp_search",
        description: "Search configured MCP tools by optional keyword query and/or server name. Returns matching tool names, descriptions, and JSON input schemas.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object(["type": .string("string"), "description": .string("Optional keyword matching server, tool name, or description")]),
                "server": .object(["type": .string("string"), "description": .string("Optional MCP server ID filter")]),
            ]),
        ])
    )

    private static let mcpCallDefinition = WireToolDefinition(
        name: "mcp_call",
        description: "Invoke an MCP tool on a configured server using the server ID, tool name, and JSON arguments from mcp_search.",
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "server": .object(["type": .string("string"), "description": .string("MCP server ID")]),
                "tool": .object(["type": .string("string"), "description": .string("Tool name on that server")]),
                "arguments": .object(["type": .string("object"), "description": .string("JSON arguments object for the tool")]),
            ]),
            "required": .array([.string("server"), .string("tool")]),
        ])
    )
}
