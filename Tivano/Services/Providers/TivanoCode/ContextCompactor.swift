import Foundation

/// Builds the Tivano Code system prompt with a day-only static date so prompt
/// prefixes remain KV-cache stable across every round within the same day.
enum SystemPromptBuilder {
    private static let gregorian = Calendar(identifier: .gregorian)

    /// Static `YYYY-MM-DD` date string (never hours, minutes, or seconds).
    nonisolated static func dayString(from date: Date = .now, timeZone: TimeZone = .current) -> String {
        var calendar = gregorian
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Optional one-line summary of configured MCP servers for the system prompt.
    nonisolated static func mcpSummaryLine(serverIDs: [String], progressive: Bool = false) -> String? {
        let sorted = serverIDs.map(\.trimmed).filter { !$0.isEmpty }.sorted()
        guard !sorted.isEmpty else { return nil }
        let list = sorted.joined(separator: ", ")
        if progressive {
            return "- Configured MCP servers: \(list). Use `mcp_search` to discover their tools and schemas, then `mcp_call` to invoke them."
        }
        return "- Configured MCP servers: \(list)."
    }

    nonisolated static func build(
        configuration: SessionConfiguration,
        endpoint: BYOKEndpoint,
        model: ModelSpec,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        mcpSummaryLine: String?,
        guidanceBlock: String?,
        date: Date = .now
    ) -> String {
        let workingDirectory = configuration.workingDirectory.path
        let modeLine = modeInstructions(
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            deniesShell: configuration.deniesShell
        )
        let pathRule: String
        if !configuration.additionalDirectories.isEmpty && !configuration.readOnlyFiles.isEmpty {
            pathRule = "- Keep file edits inside \(workingDirectory) or the additional allowed directories (\(configuration.additionalDirectories.joined(separator: ", "))); you may also read referenced snapshot files (\(configuration.readOnlyFiles.joined(separator: ", "))) as read-only context."
        } else if !configuration.additionalDirectories.isEmpty {
            pathRule = "- Keep file paths inside \(workingDirectory) or the additional allowed directories (\(configuration.additionalDirectories.joined(separator: ", "))) and never touch paths outside them."
        } else if !configuration.readOnlyFiles.isEmpty {
            pathRule = "- Keep file edits relative to the project root; you may also read referenced snapshot files (\(configuration.readOnlyFiles.joined(separator: ", "))) as read-only context, and never touch other paths outside the project."
        } else {
            pathRule = "- Keep file paths relative to the project root and never touch paths outside it."
        }

        var rules: [String] = [
            "- Prefer the provided tools over asking the user to run things. Read files before editing them.",
            pathRule,
            "- Report the result and material limitations when the task is complete.",
            "- Never hard-wrap prose at a fixed column: write each paragraph of a reply as one unbroken line, however long, so a copied reply keeps its full line length wherever it is pasted. Lines inside a fenced code block keep their own breaks.",
            "- If a tool result shows the user declined an action, do not retry it: ask how to proceed.",
        ]
        if let mcpSummaryLine = mcpSummaryLine?.trimmed, !mcpSummaryLine.isEmpty {
            rules.append(mcpSummaryLine)
        }
        rules.append("- Today's date is \(dayString(from: date)).")

        let extraSystemPrompt = configuration.appendSystemPrompt?.trimmed
        let trimmedGuidance = guidanceBlock?.trimmed
        let policySections: [String] = [
            configuration.hydra.map(HydraPrompts.fallbackPolicy),
            extraSystemPrompt?.isEmpty == false ? extraSystemPrompt : nil,
            AntiSlopPolicy.instructions,
            trimmedGuidance?.isEmpty == false ? trimmedGuidance : nil,
        ].compactMap { $0 }

        var parts: [String] = [
            "You are Tivano Code (\(endpoint.name) / \(model.name)), working inside \(workingDirectory) on macOS.",
            modeLine,
            "Rules:\n" + rules.joined(separator: "\n"),
        ]
        if !policySections.isEmpty {
            parts.append(policySections.joined(separator: "\n\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    private nonisolated static func modeInstructions(
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        deniesShell: Bool
    ) -> String {
        switch (interactionMode, runtimeMode) {
        case (.plan, _):
            return "You are in PLAN mode: research the project, then write a clear step-by-step plan. Do not edit files, run commands that change anything, or invoke mutating MCP tools; reads, lists and searches are fine."
        case (.build, .supervised):
            return "You are in BUILD mode with supervised permissions: use tools freely but the user approves each one in Tivano."
        case (.build, .autoAcceptEdits), (.build, .auto):
            return deniesShell
                ? "You are in BUILD mode: read and edit files freely; shell commands are disabled in this session."
                : "You are in BUILD mode: read and edit files freely; the user approves shell commands and MCP calls in Tivano."
        case (.build, .fullAccess):
            return deniesShell
                ? "You are in BUILD mode: read and edit files freely; shell commands are disabled in this session."
                : "You are in BUILD mode with full access: use tools freely without asking."
        }
    }
}

/// Estimates context occupancy, applies non-destructive wire-only soft masking
/// of older tool results, and performs hard compaction into a `CompactionEntry`
/// without deleting raw history from `ThreadTranscriptStore`.
enum ContextCompactor {
    /// Conservative flat token budget per attached image.
    static let tokensPerImage = 1_600
    /// Conservative flat token budget per attached video.
    static let tokensPerVideo = 8_000
    /// Soft masking starts at 65% of the active model's context window.
    static let softMaskThresholdRatio = 0.65
    /// Recent tool results stay intact so edits can reference just-read content.
    static let softMaskKeepRecentToolResults = 8
    /// Target recent token budget preserved verbatim during hard compaction.
    static let recentKeepTokens = 20_000
    /// Maximum headroom reserved for the model's reply and tool schemas.
    static let maxReserveTokens = 20_000
    /// Minimum tool result size before soft masking replaces it with a placeholder.
    private static let softMaskMinBytes = 240
    /// Marker identifying an already-masked tool result in a wire copy.
    static let softMaskMarker = "[Tool output omitted for context budget:"
    /// Hard cap on the serialized transcript fed into the summarizer request.
    private static let summarizerInputMaxBytes = 48_000

    /// Returns the active tail of `messages` starting from `latestCompaction.firstKeptMessageID`.
    nonisolated static func activeMessages(
        from messages: [AgentMessage],
        latestCompaction: CompactionEntry?
    ) -> [AgentMessage] {
        guard let compaction = latestCompaction else { return messages }
        guard let firstKeptID = compaction.firstKeptMessageID else { return [] }
        guard let startIndex = messages.firstIndex(where: { $0.id == firstKeptID }) else {
            return messages
        }
        return Array(messages[startIndex...])
    }

    /// Builds the wire-input array by prepending a `.compactionSummary` message when
    /// `latestCompaction` is present.
    nonisolated static func withCompactionSummary(
        activeMessages: [AgentMessage],
        latestCompaction: CompactionEntry?
    ) -> [AgentMessage] {
        guard let compaction = latestCompaction else { return activeMessages }
        let summaryMessage = AgentMessage(
            id: compaction.id,
            timestamp: compaction.timestamp,
            role: .compactionSummary,
            blocks: [.text("[Earlier conversation summary]\n\n" + compaction.summary)]
        )
        return [summaryMessage] + activeMessages
    }

    nonisolated static func reserveTokens(for contextWindow: Int) -> Int {
        guard contextWindow > 0 else { return 0 }
        return min(maxReserveTokens, contextWindow / 5)
    }

    nonisolated static func estimateTokens(text: String) -> Int {
        let bytes = text.utf8.count
        guard bytes > 0 else { return 0 }
        return (bytes + 3) / 4
    }

    nonisolated static func estimateTokens(block: AgentContentBlock) -> Int {
        switch block {
        case .text(let text):
            return estimateTokens(text: text)
        case .thinking(let text, _, let redactedData):
            return estimateTokens(text: text) + (redactedData.map(estimateTokens(text:)) ?? 0)
        case .image:
            return tokensPerImage
        case .video:
            return tokensPerVideo
        case .toolCall(_, let name, let argumentsJSON):
            return estimateTokens(text: name) + estimateTokens(text: argumentsJSON) + 16
        case .toolResult(_, let name, let output, _):
            return estimateTokens(text: name) + estimateTokens(text: output) + 16
        }
    }

    nonisolated static func estimateTokens(message: AgentMessage) -> Int {
        message.blocks.reduce(8) { $0 + estimateTokens(block: $1) }
    }

    /// Estimates total prompt tokens from the last reported `inputTokens` plus
    /// the UTF-8/4 (and 1,600 per image) delta of messages added since that call.
    /// Falls back to a full local estimate when no prior usage has been reported.
    nonisolated static func estimateContextTokens(
        messages: [AgentMessage],
        systemPrompt: String,
        latestCompaction: CompactionEntry?,
        lastKnownInputTokens: Int? = nil,
        lastKnownAnchorID: UUID? = nil
    ) -> Int {
        if let anchorID = lastKnownAnchorID,
           let reportedInput = lastKnownInputTokens,
           reportedInput > 0,
           let anchorIndex = messages.lastIndex(where: { $0.id == anchorID }) {
            let delta = messages[anchorIndex...].reduce(0) { $0 + estimateTokens(message: $1) }
            return reportedInput + delta
        }

        if let anchorIndex = messages.lastIndex(where: { ($0.usage?.inputTokens ?? 0) > 0 }),
           let reportedInput = messages[anchorIndex].usage?.inputTokens {
            let delta = messages[anchorIndex...].reduce(0) { $0 + estimateTokens(message: $1) }
            return reportedInput + delta
        }

        let systemTokens = estimateTokens(text: systemPrompt)
        let compactionTokens = latestCompaction.map { estimateTokens(text: $0.summary) + 64 } ?? 0
        let historyTokens = messages.reduce(0) { $0 + estimateTokens(message: $1) }
        return systemTokens + compactionTokens + historyTokens
    }

    /// Collects maskable `.toolResult` blocks before the protected recent tail of
    /// `softMaskKeepRecentToolResults` (8), matching each `.toolResult`'s `callID`
    /// back to its corresponding `.toolCall` `argumentsJSON` when present.
    /// Each candidate's `index` is its 0-based position in `maskTargets`.
    nonisolated static func softMaskCandidates(
        in messages: [AgentMessage]
    ) -> [DecisionAssist.ToolMaskCandidate] {
        var argumentsByCallID: [String: String] = [:]
        var locations: [(messageIndex: Int, blockIndex: Int)] = []

        for (messageIndex, message) in messages.enumerated() {
            for (blockIndex, block) in message.blocks.enumerated() {
                switch block {
                case .toolCall(let id, _, let argumentsJSON):
                    if !id.isEmpty {
                        argumentsByCallID[id] = argumentsJSON
                    }
                case .toolResult:
                    locations.append((messageIndex, blockIndex))
                default:
                    break
                }
            }
        }

        guard locations.count > softMaskKeepRecentToolResults else { return [] }
        let maskTargets = locations.dropLast(softMaskKeepRecentToolResults)

        var candidates: [DecisionAssist.ToolMaskCandidate] = []
        candidates.reserveCapacity(maskTargets.count)
        for (candidatePosition, location) in maskTargets.enumerated() {
            let block = messages[location.messageIndex].blocks[location.blockIndex]
            guard case .toolResult(let callID, let name, let output, let isError) = block else { continue }
            guard output.utf8.count > softMaskMinBytes, !output.contains(softMaskMarker) else { continue }
            let args = argumentsByCallID[callID] ?? ""
            candidates.append(DecisionAssist.ToolMaskCandidate(
                index: candidatePosition,
                callID: callID,
                toolName: name,
                argumentsPreview: args,
                outputPreview: output,
                isError: isError
            ))
        }
        return candidates
    }

    /// Returns a wire-only copy of `messages` with toolResult outputs older than
    /// the most recent 8 masked once estimated tokens reach 65% of the model's
    /// context window. Indices in `preservedIndices` (0-based in `maskTargets`)
    /// stay verbatim. Never mutates persisted transcript history or `.toolCall` blocks.
    nonisolated static func applySoftMasking(
        to messages: [AgentMessage],
        estimatedTokens: Int,
        contextWindow: Int,
        force: Bool = false,
        preservedIndices: Set<Int> = []
    ) -> [AgentMessage] {
        guard force || (contextWindow > 0 && Double(estimatedTokens) >= Double(contextWindow) * softMaskThresholdRatio) else {
            return messages
        }

        var locations: [(messageIndex: Int, blockIndex: Int)] = []
        for (messageIndex, message) in messages.enumerated() {
            for (blockIndex, block) in message.blocks.enumerated() {
                if case .toolResult = block {
                    locations.append((messageIndex, blockIndex))
                }
            }
        }

        guard locations.count > softMaskKeepRecentToolResults else { return messages }
        let maskTargets = locations.dropLast(softMaskKeepRecentToolResults)
        var masked = messages

        for (candidatePosition, location) in maskTargets.enumerated() {
            if preservedIndices.contains(candidatePosition) { continue }
            let block = masked[location.messageIndex].blocks[location.blockIndex]
            guard case .toolResult(let callID, let name, let output, let isError) = block else { continue }
            guard output.utf8.count > softMaskMinBytes, !output.contains(softMaskMarker) else { continue }
            let preview = singleLinePreview(output, limit: 120)
            let suffix = preview.isEmpty ? "" : " Preview: \(preview)"
            let placeholder = "\(softMaskMarker) \(name), \(output.utf8.count) bytes. Re-run the tool if you need the full output.\(suffix)]"
            masked[location.messageIndex].blocks[location.blockIndex] = .toolResult(
                callID: callID,
                name: name,
                output: placeholder,
                isError: isError
            )
        }
        return masked
    }

    /// True when estimated prompt occupancy exceeds `contextWindow - reserveTokens`.
    nonisolated static func needsHardCompaction(estimatedTokens: Int, contextWindow: Int) -> Bool {
        guard contextWindow > 0 else { return false }
        let threshold = max(1, contextWindow - reserveTokens(for: contextWindow))
        return estimatedTokens > threshold
    }

    /// Walks backwards keeping roughly `recentKeepTokens` (~20,000) tokens and
    /// snaps `firstKeptMessageID` strictly to an `AgentMessage` with `role == .user`
    /// (never `.steering`, never splitting a `toolCall`/`toolResult` pair).
    /// Returns nil when no earlier messages can be compacted without breaking invariants.
    nonisolated static func findCutIndex(
        in activeMessages: [AgentMessage],
        contextWindow: Int,
        keepRecentTokens: Int = recentKeepTokens
    ) -> Int? {
        guard activeMessages.count >= 2 else { return nil }

        let validCandidates = activeMessages.indices.filter { index in
            index > 0
                && activeMessages[index].role == .user
                && !splitsToolPair(activeMessages, at: index)
        }
        guard !validCandidates.isEmpty else { return nil }

        let targetKeep = contextWindow > 0
            ? min(keepRecentTokens, max(4_000, contextWindow / 4))
            : keepRecentTokens

        var keptTokens = 0
        var targetIndex = activeMessages.count - 1
        for index in stride(from: activeMessages.count - 1, through: 0, by: -1) {
            keptTokens += estimateTokens(message: activeMessages[index])
            targetIndex = index
            if keptTokens >= targetKeep {
                break
            }
        }

        let maxKeptBudget = contextWindow > 0
            ? max(4_000, contextWindow - reserveTokens(for: contextWindow))
            : Int.max

        if let earlierOrEqual = validCandidates.last(where: { $0 <= targetIndex }) {
            let tailTokens = activeMessages[earlierOrEqual...].reduce(0) { $0 + estimateTokens(message: $1) }
            if tailTokens <= maxKeptBudget {
                return earlierOrEqual
            }
        }
        if let later = validCandidates.first(where: { $0 > targetIndex }) {
            return later
        }
        return validCandidates.last
    }

    /// Generates a concise `CompactionEntry` summarizing everything before
    /// `firstKeptMessageID`, using a toolless LLM request with a deterministic
    /// structured local fallback when the summary call fails.
    static func compact(
        activeMessages: [AgentMessage],
        previousCompaction: CompactionEntry?,
        endpoint: BYOKEndpoint,
        model: ModelSpec,
        apiKey: String,
        estimatedTokens: Int,
        sessionID: String? = nil
    ) async throws -> CompactionEntry? {
        guard let cutIndex = findCutIndex(in: activeMessages, contextWindow: model.contextWindow) else {
            return nil
        }

        let toSummarize = Array(activeMessages[..<cutIndex])
        let firstKeptMessageID = activeMessages[cutIndex].id
        guard !toSummarize.isEmpty else { return nil }

        let maxChunkBytes = max(8_000, summarizerInputMaxBytes - 6_000)
        let chunks = buildSummarizerChunks(messages: toSummarize, maxChunkBytes: maxChunkBytes)
        var runningSummary = previousCompaction?.summary

        for chunk in chunks {
            try Task.checkCancellation()
            do {
                let generated = try await summarizeWithModel(
                    messages: chunk,
                    previousSummary: runningSummary,
                    endpoint: endpoint,
                    model: model,
                    apiKey: apiKey,
                    sessionID: sessionID
                )
                let cleaned = generated.trimmed
                runningSummary = cleaned.isEmpty
                    ? deterministicFallbackSummary(previousSummary: runningSummary, messages: chunk)
                    : cleaned
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                runningSummary = deterministicFallbackSummary(previousSummary: runningSummary, messages: chunk)
            }
        }

        let summaryText = (runningSummary?.trimmed.isEmpty == false)
            ? runningSummary!.trimmed
            : deterministicFallbackSummary(previousSummary: previousCompaction?.summary, messages: toSummarize)

        return CompactionEntry(
            id: UUID(),
            timestamp: .now,
            firstKeptMessageID: firstKeptMessageID,
            summary: summaryText,
            tokensBefore: estimatedTokens
        )
    }

    // MARK: - Private helpers

    /// Verifies that cutting `messages` at `cutIndex` leaves no `toolCall` before
    /// `cutIndex` paired with a `toolResult` at or after `cutIndex`.
    private nonisolated static func splitsToolPair(_ messages: [AgentMessage], at cutIndex: Int) -> Bool {
        var earlierCallIDs = Set<String>()
        var earlierResultIDs = Set<String>()
        for message in messages[..<cutIndex] {
            for block in message.blocks {
                switch block {
                case .toolCall(let id, _, _):
                    if !id.isEmpty { earlierCallIDs.insert(id) }
                case .toolResult(let callID, _, _, _):
                    if !callID.isEmpty { earlierResultIDs.insert(callID) }
                default:
                    break
                }
            }
        }
        let openCallIDs = earlierCallIDs.subtracting(earlierResultIDs)
        for message in messages[cutIndex...] {
            for block in message.blocks {
                if case .toolResult(let callID, _, _, _) = block,
                   !callID.isEmpty,
                   earlierCallIDs.contains(callID) || openCallIDs.contains(callID) {
                    return true
                }
            }
        }
        return false
    }

    private static func summarizeWithModel(
        messages: [AgentMessage],
        previousSummary: String?,
        endpoint: BYOKEndpoint,
        model: ModelSpec,
        apiKey: String,
        sessionID: String? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let serialized = serializeForSummarizer(previousSummary: previousSummary, messages: messages)
        let systemPrompt = """
        You are summarizing an earlier section of a coding session so the agent can continue seamlessly.
        Write a concise, factual Markdown summary covering:
        1. Goal and user requirements
        2. Completed work and modified files (exact paths)
        3. Key decisions, constraints, and discoveries
        4. Open issues, errors, or remaining work
        Keep exact file paths, symbol names, commands, and error details. Do not invent facts or call tools.
        """
        let userMessage = AgentMessage(
            id: UUID(),
            timestamp: .now,
            role: .user,
            blocks: [.text("Summarize the conversation segment below:\n\n\(serialized)")]
        )
        var summaryModel = model
        summaryModel.maxOutputTokens = min(2_048, max(512, model.maxOutputTokens))
        let compat = endpoint.effectiveCompat(for: model)
        let request = WireRequest(
            baseURL: endpoint.baseURL,
            apiKey: apiKey,
            model: summaryModel,
            systemPrompt: systemPrompt,
            messages: [userMessage],
            tools: [],
            effort: nil,
            compat: compat,
            sessionID: sessionID
        )
        let transport = try WireTransports.transport(for: endpoint.effectiveWireProtocol(for: model))
        var output = ""
        for try await event in transport.stream(request) {
            try Task.checkCancellation()
            if case .textDelta(let delta) = event {
                output += delta
            }
        }
        return output
    }

    private nonisolated static func serializeMessageSection(_ message: AgentMessage) -> String? {
        let roleLabel: String = switch message.role {
        case .user: "USER"
        case .assistant: "ASSISTANT"
        case .toolResult: "TOOL"
        case .steering: "STEERING"
        case .compactionSummary: "SUMMARY"
        }
        var lines: [String] = []
        for block in message.blocks {
            switch block {
            case .text(let text):
                let trimmed = text.trimmed
                if !trimmed.isEmpty {
                    lines.append(truncateUTF8(trimmed, maxBytes: 2_400))
                }
            case .thinking:
                continue
            case .image(let mimeType, _, let name):
                lines.append("[attached image: \(name) (\(mimeType))]")
            case .video(let mimeType, _, let name):
                lines.append("[attached video: \(name) (\(mimeType))]")
            case .toolCall(_, let name, let argumentsJSON):
                lines.append("call \(name)(\(truncateUTF8(argumentsJSON, maxBytes: 400)))")
            case .toolResult(_, let name, let output, let isError):
                let prefix = isError ? "result(error) \(name): " : "result \(name): "
                lines.append(prefix + truncateUTF8(output, maxBytes: 800))
            }
        }
        guard !lines.isEmpty else { return nil }
        return "[\(roleLabel)]\n" + lines.joined(separator: "\n")
    }

    /// Partitions `messages` sequentially into bounded chunks so segments exceeding
    /// `summarizerInputMaxBytes` are summarized completely chunk-by-chunk without dropping
    /// later messages before `firstKeptMessageID`.
    private nonisolated static func buildSummarizerChunks(
        messages: [AgentMessage],
        maxChunkBytes: Int
    ) -> [[AgentMessage]] {
        var chunks: [[AgentMessage]] = []
        var current: [AgentMessage] = []
        var currentBytes = 0

        for message in messages {
            let sectionBytes = serializeMessageSection(message)?.utf8.count ?? 0
            if !current.isEmpty, currentBytes + sectionBytes + 2 > maxChunkBytes {
                chunks.append(current)
                current = [message]
                currentBytes = sectionBytes
            } else {
                current.append(message)
                currentBytes += (current.count > 1 ? 2 : 0) + sectionBytes
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks.isEmpty ? [messages] : chunks
    }

    private nonisolated static func serializeForSummarizer(
        previousSummary: String?,
        messages: [AgentMessage]
    ) -> String {
        var sections: [String] = []
        if let previous = previousSummary?.trimmed, !previous.isEmpty {
            sections.append("[Previous compaction summary]\n\(truncateUTF8(previous, maxBytes: 5_500))")
        }
        for message in messages {
            if let rendered = serializeMessageSection(message) {
                sections.append(rendered)
            }
        }
        let combined = sections.joined(separator: "\n\n")
        return truncateUTF8(combined, maxBytes: summarizerInputMaxBytes)
    }

    /// Deterministic local structured summary used when the LLM summary request fails.
    nonisolated static func deterministicFallbackSummary(
        previousSummary: String?,
        messages: [AgentMessage]
    ) -> String {
        var sections: [String] = ["## Compacted Conversation Summary (Local Fallback)"]

        if let previous = previousSummary?.trimmed, !previous.isEmpty {
            sections.append("### Prior Summary\n" + truncateUTF8(previous, maxBytes: 2_000))
        }

        var userRequests: [String] = []
        var toolActions: [String] = []
        var toolErrors: [String] = []
        var assistantNotes: [String] = []

        for message in messages {
            for block in message.blocks {
                switch block {
                case .text(let text):
                    let trimmed = text.trimmed
                    guard !trimmed.isEmpty else { continue }
                    if message.role == .user {
                        userRequests.append("- " + singleLinePreview(trimmed, limit: 220))
                    } else if message.role == .assistant {
                        assistantNotes.append("- " + singleLinePreview(trimmed, limit: 240))
                    }
                case .toolCall(_, let name, let argumentsJSON):
                    let argSummary = singleLinePreview(argumentsJSON, limit: 120)
                    toolActions.append("- `\(name)`" + (argSummary.isEmpty ? "" : ": \(argSummary)"))
                case .toolResult(_, let name, let output, let isError) where isError:
                    toolErrors.append("- `\(name)`: " + singleLinePreview(output, limit: 180))
                default:
                    break
                }
            }
        }

        if !userRequests.isEmpty {
            sections.append("### User Requests\n" + userRequests.suffix(8).joined(separator: "\n"))
        }
        if !toolActions.isEmpty {
            sections.append("### Tool Activity (\(toolActions.count) calls)\n" + toolActions.suffix(20).joined(separator: "\n"))
        }
        if !toolErrors.isEmpty {
            sections.append("### Notable Errors\n" + toolErrors.suffix(8).joined(separator: "\n"))
        }
        if !assistantNotes.isEmpty {
            sections.append("### Assistant Progress\n" + assistantNotes.suffix(6).joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    private nonisolated static func singleLinePreview(_ text: String, limit: Int) -> String {
        let first = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard first.count > limit else { return first }
        return String(first.prefix(limit)) + "..."
    }

    private nonisolated static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes, maxBytes > 32 else { return text }
        let suffix = "\n...(truncated)"
        let budget = max(0, maxBytes - suffix.utf8.count)
        var end = text.utf8.index(text.startIndex, offsetBy: budget, limitedBy: text.endIndex) ?? text.endIndex
        while end > text.startIndex, String.Index(end, within: text) == nil {
            end = text.utf8.index(before: end)
        }
        let validIndex = String.Index(end, within: text) ?? text.startIndex
        return String(text[..<validIndex]) + suffix
    }
}
