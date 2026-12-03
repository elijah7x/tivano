import Foundation

/// Builds read-only markdown snapshots and compact inline digests for cross-thread `@` references.
enum ThreadReferenceSnapshot {
    static let maxFullMarkdownBytes = 512_000
    static let shortInlineThreshold = 2_400
    static let maxModifiedFiles = 12

    struct Metadata: Equatable, Sendable {
        var id: UUID
        var title: String
        var projectName: String? = nil
        var workingDirectory: String? = nil
        var branch: String? = nil
        var isRunning: Bool = false
        var cueGoal: String? = nil
        var cueStage: String? = nil
    }

    struct Rendered: Equatable, Sendable {
        var inlineDigest: String
        var fullMarkdown: String
    }

    nonisolated(unsafe) private static let threadMentionPattern =
        #/@\[((?:\\.|[^\]\r\n])+)\]\(tivano://thread/([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\)/#

    /// Replaces inline `@[title](tivano://thread/<uuid>)` tokens with readable `「title」` labels
    /// after checking `FileMentions.extractThreadMentions(from:)`.
    nonisolated static func sanitizingThreadMentions(in text: String) -> String {
        let mentions = FileMentions.extractThreadMentions(from: text).mentions
        guard !mentions.isEmpty else { return text }

        var titlesByID: [UUID: String] = [:]
        titlesByID.reserveCapacity(mentions.count)
        for mention in mentions where titlesByID[mention.threadID] == nil {
            titlesByID[mention.threadID] = mention.title
        }

        return text.replacing(threadMentionPattern) { match in
            guard let id = UUID(uuidString: String(match.output.2)) else {
                return String(match.0)
            }
            let fallbackTitle = String(match.output.1)
                .replacingOccurrences(of: "\\]", with: "]")
                .replacingOccurrences(of: "\\\\", with: "\\")
            let title = (titlesByID[id] ?? fallbackTitle).trimmed
            return "「\(title.isEmpty ? fallbackTitle : title)」"
        }
    }

    nonisolated static func xmlAttributeEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    nonisolated static func render(
        document: ThreadDocument,
        metadata: Metadata,
        currentDirectory: String?,
        capturedAt: Date = .now,
        digestBudget: Int = 3_600,
        maxSnapshotBytes: Int = maxFullMarkdownBytes
    ) -> Rendered {
        let title = metadata.title.trimmed.nilIfEmpty ?? "Untitled"
        let projectName = metadata.projectName?.trimmed.nilIfEmpty
        let workingDirectory = metadata.workingDirectory?.trimmed.nilIfEmpty
        let branch = metadata.branch?.trimmed.nilIfEmpty
        let cueGoal = metadata.cueGoal?.trimmed.nilIfEmpty
        let cueStage = metadata.cueStage?.trimmed.nilIfEmpty
        let normalizedCurrentDir = currentDirectory?.trimmed.nilIfEmpty
        let isCrossProject = workingDirectory != nil && workingDirectory != normalizedCurrentDir

        let extracted = extractConversation(from: document)
        let statusLine = metadata.isRunning
            ? "in_progress (streaming snapshot captured at \(ISO8601.string(from: capturedAt)); latest turn may be incomplete)"
            : "completed"

        let fullMarkdown = buildFullMarkdown(
            title: title,
            metadata: metadata,
            projectName: projectName,
            workingDirectory: workingDirectory,
            branch: branch,
            statusLine: statusLine,
            cueGoal: cueGoal,
            cueStage: cueStage,
            isCrossProject: isCrossProject,
            turns: extracted.turns,
            maxBytes: maxSnapshotBytes
        )

        let inlineDigest = buildInlineDigest(
            title: title,
            projectName: projectName,
            workingDirectory: workingDirectory,
            branch: branch,
            statusLine: statusLine,
            cueGoal: cueGoal,
            cueStage: cueStage,
            isCrossProject: isCrossProject,
            extracted: extracted,
            digestBudget: digestBudget
        )

        return Rendered(inlineDigest: inlineDigest, fullMarkdown: fullMarkdown)
    }

    // MARK: - Extraction

    private enum TurnEntry {
        case user(String)
        case assistant(String)
        case plan(state: ProposedPlan.State, markdown: String)
        case tool(String)

        var markdown: String {
            switch self {
            case .user(let text):
                return "### User\n\(text)"
            case .assistant(let text):
                return "### Assistant\n\(text)"
            case .plan(let state, let markdown):
                return "### Plan (\(state.rawValue))\n\(markdown)"
            case .tool(let summary):
                return summary
            }
        }
    }

    private struct CleanedTurn {
        var number: Int
        var entries: [TurnEntry]

        var markdown: String {
            var blocks: [String] = ["## Turn \(number)"]
            var pendingTools: [String] = []
            func flushTools() {
                guard !pendingTools.isEmpty else { return }
                blocks.append("### Tool Activity\n" + pendingTools.joined(separator: "\n"))
                pendingTools.removeAll()
            }
            for entry in entries {
                if case .tool(let summary) = entry {
                    pendingTools.append(summary)
                } else {
                    flushTools()
                    blocks.append(entry.markdown)
                }
            }
            flushTools()
            return blocks.joined(separator: "\n\n")
        }
    }

    private struct ExtractedConversation {
        var turns: [CleanedTurn]
        var firstUserRequest: String?
        var latestAssistantConclusion: String?
        var modifiedFiles: [String]

        var combinedTurnsMarkdown: String {
            turns.map(\.markdown).joined(separator: "\n\n")
        }
    }

    private nonisolated static func extractConversation(from document: ThreadDocument) -> ExtractedConversation {
        struct Bucket {
            var turnID: UUID?
            var entries: [TurnEntry] = []
        }

        var buckets: [Bucket] = []
        var bucketIndexByTurnID: [UUID: Int] = [:]
        var firstUserRequest: String?
        var latestAssistantConclusion: String?
        var latestPlanFallback: String?
        var toolEditedPaths: [String] = []

        func appendEntry(_ entry: TurnEntry, turnID: UUID?, startsNewWhenUnassigned: Bool = false) {
            if let turnID {
                if let existing = bucketIndexByTurnID[turnID] {
                    buckets[existing].entries.append(entry)
                } else {
                    let index = buckets.count
                    bucketIndexByTurnID[turnID] = index
                    buckets.append(Bucket(turnID: turnID, entries: [entry]))
                }
            } else if startsNewWhenUnassigned || buckets.isEmpty || buckets[buckets.count - 1].turnID != nil {
                buckets.append(Bucket(turnID: nil, entries: [entry]))
            } else {
                buckets[buckets.count - 1].entries.append(entry)
            }
        }

        for item in document.items {
            switch item.content {
            case .user(let message):
                guard !message.isFromHydra, !message.isHydraBrief else { continue }
                let cleaned = sanitizingThreadMentions(in: message.text).trimmed
                let attachmentsNote: String
                if message.attachments.isEmpty {
                    attachmentsNote = ""
                } else {
                    let names = message.attachments.map(\.name).joined(separator: ", ")
                    attachmentsNote = "Attachments: \(names)"
                }
                let combined = [cleaned, attachmentsNote].filter { !$0.isEmpty }.joined(separator: "\n")
                guard !combined.isEmpty else { continue }
                if firstUserRequest == nil {
                    firstUserRequest = combined
                }
                appendEntry(.user(combined), turnID: item.turnID, startsNewWhenUnassigned: true)

            case .assistant(let message):
                let cleaned = HydraPrompts.withoutDelegationBlock(message.text).trimmed
                guard !cleaned.isEmpty else { continue }
                latestAssistantConclusion = cleaned
                appendEntry(.assistant(cleaned), turnID: item.turnID)

            case .plan(let plan):
                let cleaned = plan.markdown.trimmed
                guard !cleaned.isEmpty else { continue }
                latestPlanFallback = cleaned
                appendEntry(.plan(state: plan.state, markdown: cleaned), turnID: item.turnID)

            case .tool(let call):
                let editPaths = uniqueNonEmpty(call.edits.map(\.path))
                if !editPaths.isEmpty {
                    toolEditedPaths.append(contentsOf: editPaths)
                }
                guard let summary = toolSummary(for: call, editPaths: editPaths) else { continue }
                appendEntry(.tool(summary), turnID: item.turnID)

            case .reasoning, .todos, .notice, .turnEnd:
                continue
            }
        }

        let turns = buckets.enumerated().map { offset, bucket in
            CleanedTurn(number: offset + 1, entries: bucket.entries)
        }

        var modifiedFiles: [String] = []
        var seenPaths = Set<String>()
        for path in document.turns.compactMap(\.touchedPaths).flatMap({ $0 }) {
            let trimmed = path.trimmed
            guard !trimmed.isEmpty, seenPaths.insert(trimmed).inserted else { continue }
            modifiedFiles.append(trimmed)
            if modifiedFiles.count >= maxModifiedFiles { break }
        }
        if modifiedFiles.count < maxModifiedFiles {
            for path in toolEditedPaths {
                guard seenPaths.insert(path).inserted else { continue }
                modifiedFiles.append(path)
                if modifiedFiles.count >= maxModifiedFiles { break }
            }
        }

        return ExtractedConversation(
            turns: turns,
            firstUserRequest: firstUserRequest,
            latestAssistantConclusion: latestAssistantConclusion ?? latestPlanFallback,
            modifiedFiles: modifiedFiles
        )
    }

    private nonisolated static func toolSummary(for call: ToolCall, editPaths: [String]) -> String? {
        let isError = call.status == .failed || call.status == .declined || (call.exitCode ?? 0) != 0
        let hasExitCode = call.exitCode != nil
        guard !editPaths.isEmpty || hasExitCode || isError else { return nil }

        let title = TextCleanup.singleLine(call.title, limit: 120)
        var badges: [String] = []
        if let exitCode = call.exitCode {
            badges.append("exit \(exitCode)")
        }
        if call.status == .failed || call.status == .declined {
            badges.append(call.status.rawValue)
        }
        let badgeText = badges.isEmpty ? "" : " (\(badges.joined(separator: ", ")))"

        var parts: [String] = ["- [\(call.kind.rawValue)] \(title)\(badgeText)"]
        if !editPaths.isEmpty {
            let shown = editPaths.prefix(maxModifiedFiles).joined(separator: ", ")
            let extra = editPaths.count > maxModifiedFiles ? " (+\(editPaths.count - maxModifiedFiles) more)" : ""
            parts.append("files: \(shown)\(extra)")
        }
        if isError, let errorTail = TextCleanup.lastLines(call.output, count: 4)?.trimmed, !errorTail.isEmpty {
            let compactError = truncateCharacters(errorTail.replacingOccurrences(of: "\n", with: " | "), limit: 280)
            parts.append("error: \(compactError)")
        }
        return parts.joined(separator: " - ")
    }

    // MARK: - Full Markdown

    private nonisolated static func buildFullMarkdown(
        title: String,
        metadata: Metadata,
        projectName: String?,
        workingDirectory: String?,
        branch: String?,
        statusLine: String,
        cueGoal: String?,
        cueStage: String?,
        isCrossProject: Bool,
        turns: [CleanedTurn],
        maxBytes: Int = maxFullMarkdownBytes
    ) -> String {
        var headerLines: [String] = [
            "# Referenced Conversation: \(title)",
            "- Thread-ID: \(metadata.id.uuidString)",
        ]
        if let projectName {
            headerLines.append("- Project: \(projectName)")
        }
        if let workingDirectory {
            headerLines.append("- Working-Directory: \(workingDirectory)")
        }
        if let branch {
            headerLines.append("- Branch: \(branch)")
        }
        headerLines.append("- Status: \(statusLine)")
        if let cueGoal {
            headerLines.append("- Cue-Goal: \(cueGoal)")
        }
        if let cueStage {
            headerLines.append("- Cue-Stage: \(cueStage)")
        }
        if isCrossProject, let workingDirectory {
            headerLines.append("")
            headerLines.append("> Note: Relative file paths in this referenced conversation belong to its source working directory (`\(workingDirectory)`), not the current working directory.")
        }

        let budget = max(256, maxBytes)
        let header = headerLines.joined(separator: "\n")
        guard !turns.isEmpty else {
            return truncateUTF8(header + "\n\n_No conversation messages recorded yet._", maxBytes: budget)
        }

        let turnBlocks = turns.map(\.markdown)
        let full = header + "\n\n" + turnBlocks.joined(separator: "\n\n")
        if full.utf8.count <= budget {
            return full
        }

        let separatorBytes = 2
        if turnBlocks.count == 1 {
            return truncateUTF8(
                header + "\n\n" + turnBlocks[0],
                maxBytes: budget,
                suffix: "\n\n… [Turn 1 truncated to fit snapshot limit]"
            )
        }

        let worstMiddleMarker = "… [\(turnBlocks.count - 2) middle turns omitted to fit snapshot limit] …"
        let reservedMarkerBytes = turnBlocks.count > 2 ? (worstMiddleMarker.utf8.count + separatorBytes) : 0
        let totalTurnBudget = max(0, budget - header.utf8.count - separatorBytes - reservedMarkerBytes)
        let tailTotalBytes = turnBlocks.dropFirst().reduce(0) { $0 + separatorBytes + $1.utf8.count }

        let firstSection: String
        if turnBlocks[0].utf8.count + separatorBytes <= totalTurnBudget - min(tailTotalBytes, totalTurnBudget / 2) {
            firstSection = turnBlocks[0]
        } else {
            let firstCap = max(0, totalTurnBudget / 2 - separatorBytes)
            firstSection = truncateUTF8(
                turnBlocks[0],
                maxBytes: firstCap,
                suffix: "\n\n… [Turn 1 truncated to fit snapshot limit]"
            )
        }

        var availableForTail = max(
            0,
            budget - header.utf8.count - separatorBytes - firstSection.utf8.count - reservedMarkerBytes
        )
        var tailIndices: [Int] = []
        for index in turnBlocks.indices.reversed() where index != 0 {
            let needed = separatorBytes + turnBlocks[index].utf8.count
            guard needed <= availableForTail else { break }
            tailIndices.append(index)
            availableForTail -= needed
        }
        tailIndices.reverse()

        let firstIncludedTailIndex = tailIndices.first ?? (turnBlocks.count - 1)
        let omittedMiddleCount = max(0, firstIncludedTailIndex - 1)

        var sections: [String] = [header]
        if !firstSection.isEmpty {
            sections.append(firstSection)
        }
        if omittedMiddleCount == 1 {
            sections.append("… [1 middle turn omitted to fit snapshot limit] …")
        } else if omittedMiddleCount > 1 {
            sections.append("… [\(omittedMiddleCount) middle turns omitted to fit snapshot limit] …")
        }

        if !tailIndices.isEmpty {
            for index in tailIndices {
                sections.append(turnBlocks[index])
            }
        } else {
            let usedBytes = sections.joined(separator: "\n\n").utf8.count + separatorBytes
            let latestBudget = max(0, budget - usedBytes)
            let truncatedLatest = truncateUTF8(
                turnBlocks[turnBlocks.count - 1],
                maxBytes: latestBudget,
                suffix: "\n\n… [Latest turn truncated to fit snapshot limit]"
            )
            if !truncatedLatest.isEmpty {
                sections.append(truncatedLatest)
            }
        }

        return truncateUTF8(
            sections.joined(separator: "\n\n"),
            maxBytes: budget,
            suffix: "\n\n[Snapshot truncated to fit limit]"
        )
    }

    // MARK: - Inline Digest

    private nonisolated static func buildInlineDigest(
        title: String,
        projectName: String?,
        workingDirectory: String?,
        branch: String?,
        statusLine: String,
        cueGoal: String?,
        cueStage: String?,
        isCrossProject: Bool,
        extracted: ExtractedConversation,
        digestBudget: Int
    ) -> String {
        let budget = max(256, digestBudget)

        var metaLines: [String] = ["Title: \(title)"]
        var locationParts: [String] = []
        if let projectName { locationParts.append("Project: \(projectName)") }
        if let workingDirectory { locationParts.append("Working-Directory: \(workingDirectory)") }
        if let branch { locationParts.append("Branch: \(branch)") }
        if !locationParts.isEmpty {
            metaLines.append(locationParts.joined(separator: " | "))
        }
        metaLines.append("Status: \(statusLine)")
        if isCrossProject, let workingDirectory {
            metaLines.append("Path note: Relative paths refer to source directory `\(workingDirectory)`.")
        }
        if let cueGoal {
            metaLines.append("Goal: \(cueGoal)")
        }
        if let cueStage {
            metaLines.append("Stage: \(cueStage)")
        }
        if !extracted.modifiedFiles.isEmpty {
            metaLines.append("Modified files: \(extracted.modifiedFiles.joined(separator: ", "))")
        }

        let headerBlock = metaLines.joined(separator: "\n")
        let fullTurns = extracted.combinedTurnsMarkdown
        guard !fullTurns.isEmpty else {
            return truncateCharacters(headerBlock + "\n\nNo conversation messages recorded yet.", limit: budget)
        }

        // Short conversations are inlined completely so the agent does not need an extra file read.
        let inlineThreshold = min(shortInlineThreshold, budget)
        if fullTurns.count <= inlineThreshold {
            let notice = "Complete cleaned conversation is inlined below; no need to read the external snapshot file."
            let candidate = [headerBlock, notice, fullTurns].joined(separator: "\n\n")
            if candidate.count <= budget {
                return candidate
            }
        }

        var sections: [String] = [headerBlock]
        let footer = "For full turn-by-turn details, read the snapshot file at `snapshot_path`."
        let reserved = headerBlock.count + footer.count + 4
        let available = max(0, budget - reserved)

        if available > 60 {
            let hasRequest = extracted.firstUserRequest != nil
            let hasConclusion = extracted.latestAssistantConclusion != nil
            let requestBudget: Int
            let conclusionBudget: Int
            if hasRequest && hasConclusion {
                requestBudget = min(800, max(120, available * 35 / 100))
                conclusionBudget = max(120, available - requestBudget - 4)
            } else if hasRequest {
                requestBudget = available
                conclusionBudget = 0
            } else {
                requestBudget = 0
                conclusionBudget = available
            }

            if let request = extracted.firstUserRequest, requestBudget > 32 {
                let prefix = "Initial user request:\n"
                let snippet = truncateCharacters(request, limit: max(16, requestBudget - prefix.count))
                sections.append(prefix + snippet)
            }
            if let conclusion = extracted.latestAssistantConclusion, conclusionBudget > 32 {
                let prefix = "Latest key assistant conclusion:\n"
                let snippet = truncateCharacters(conclusion, limit: max(16, conclusionBudget - prefix.count))
                sections.append(prefix + snippet)
            }
        }

        sections.append(footer)
        return truncateCharacters(sections.joined(separator: "\n\n"), limit: budget)
    }

    // MARK: - Utilities

    private nonisolated static func uniqueNonEmpty(_ values: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for value in values {
            let trimmed = value.trimmed
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private nonisolated static func truncateCharacters(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        guard limit > 1 else { return "…" }
        var clipped = String(text.prefix(limit - 1))
        if let boundary = clipped.lastIndex(where: \.isWhitespace),
           clipped.distance(from: clipped.startIndex, to: boundary) >= (limit * 2 / 3) {
            clipped = String(clipped[..<boundary])
        }
        return clipped.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private nonisolated static func truncateUTF8(_ text: String, maxBytes: Int, suffix: String = "") -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffixBytes = suffix.utf8.count
        guard maxBytes > suffixBytes else {
            return truncateUTF8Raw(text, maxBytes: maxBytes)
        }
        return truncateUTF8Raw(text, maxBytes: maxBytes - suffixBytes) + suffix
    }

    private nonisolated static func truncateUTF8Raw(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        var byteCount = 0
        var endIndex = text.unicodeScalars.startIndex
        for scalar in text.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            byteCount += scalarBytes
            endIndex = text.unicodeScalars.index(after: endIndex)
        }
        return String(text.unicodeScalars[..<endIndex])
    }
}
