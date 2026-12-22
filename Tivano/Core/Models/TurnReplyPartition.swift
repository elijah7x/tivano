import Foundation

/// Partitions a turn's assistant messages into intermediate narration (preceding tool work)
/// and final response, for default render-layer pre-tool narration folding.
enum TurnReplyPartition {
    static let substantiveNarrationMinVisibleChars = 280
    static let briefTrailingMaxVisibleChars = 280

    /// Returns true for tool calls that represent real agent work, excluding inline image
    /// pseudo-tool rows that only carry generated or returned images without tool details.
    static func isWorkBoundary(_ item: TimelineItem) -> Bool {
        guard case .tool(let call) = item.content else { return false }
        let isInlineImagePseudoTool = call.kind == .other
            && call.images?.isEmpty == false
            && (call.detail?.isEmpty ?? true)
            && call.output.isEmpty
            && call.edits.isEmpty
            && call.exitCode == nil
        return !isInlineImagePseudoTool
    }

    /// Returns true for tool calls that carry at least one picture.
    static func carriesImages(_ item: TimelineItem) -> Bool {
        guard case .tool(let call) = item.content else { return false }
        return call.images?.isEmpty == false
    }

    /// Returns true when the row's picture is itself the result: one the agent sent inline or
    /// generated. A picture beside a tool's own output (a browser screenshot) is a step of the
    /// work and folds with it. The provider says which; older rows are told by their shape.
    static func deliversPicture(_ item: TimelineItem) -> Bool {
        guard case .tool(let call) = item.content, call.images?.isEmpty == false else { return false }
        if let delivers = call.deliversImages { return delivers }
        return call.kind == .other
            && call.output.isEmpty
            && call.edits.isEmpty
            && call.exitCode == nil
    }

    /// Returns true for assistant messages containing at least one non-whitespace character.
    static func isSubstantiveAssistant(_ item: TimelineItem) -> Bool {
        guard case .assistant(let message) = item.content else { return false }
        return message.text.contains(where: { !$0.isWhitespace })
    }

    /// Returns true when `text` contains any Hydra or Chimera delegation opening fence line
    /// (`hydra`, `chimera`, or their `-sent` / `-leaving` variants).
    static func containsDelegationBlock(_ text: String) -> Bool {
        guard text.contains("```") else { return false }
        for line in splitLines(text) where isDelegationOpenerLine(line) {
            return true
        }
        return false
    }

    /// Returns true when `text` contains a dispatched Hydra or Chimera delegation opening fence
    /// line (`hydra-sent`, `chimera-sent`, `hydra-leaving`, or `chimera-leaving`).
    static func containsSentDelegationBlock(_ text: String) -> Bool {
        guard text.contains("```") else { return false }
        for line in splitLines(text) where isSentDelegationOpenerLine(line) {
            return true
        }
        return false
    }

    /// Visible character count of `text` after removing any fenced Hydra/Chimera delegation
    /// blocks, collapsing Markdown inline links `[label](destination)` to `label`, and
    /// trimming surrounding whitespace and newlines.
    static func visibleCharacterCount(_ text: String) -> Int {
        let withoutDelegations = withoutDelegationBlocks(text)
        let collapsed = collapsingMarkdownLinks(withoutDelegations)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    /// Returns true when `text` has at least three non-empty lines or contains a Markdown
    /// structural line (bullet, ordered list item, ATX heading `#`..`######`, or code fence).
    static func isStructuredOrMultiline(_ text: String) -> Bool {
        var nonEmptyLineCount = 0
        for line in splitLines(text) {
            let stripped = line.drop(while: isHorizontalWhitespace)
            if stripped.isEmpty { continue }
            if stripped.contains(where: { !$0.isWhitespace }) {
                nonEmptyLineCount += 1
                if nonEmptyLineCount >= 3 {
                    return true
                }
            }
            if stripped.hasPrefix("- ")
                || stripped.hasPrefix("* ")
                || stripped.hasPrefix("+ ")
                || stripped.hasPrefix("```")
                || hasOrderedListPrefix(stripped)
                || hasHeadingPrefix(stripped) {
                return true
            }
        }
        return false
    }

    /// Returns true when a pre-tool assistant message should stay visible instead of folding:
    /// always for dispatched delegation cards, never when a trailing plan card delivers the
    /// result, and otherwise when the pre-tool text is a substantive structured summary
    /// followed only by a much briefer trailing reply.
    static func shouldPreservePreToolAssistant(
        _ text: String,
        trailingVisibleChars: Int,
        hasTrailingPlan: Bool
    ) -> Bool {
        if containsSentDelegationBlock(text) {
            return true
        }
        if hasTrailingPlan {
            return false
        }
        let visible = visibleCharacterCount(text)
        return visible >= substantiveNarrationMinVisibleChars
            && isStructuredOrMultiline(text)
            && trailingVisibleChars < briefTrailingMaxVisibleChars
            && trailingVisibleChars * 2 < visible
    }

    /// Indices of intermediate narration assistant messages to fold behind a finished turn's
    /// steps disclosure as default render-layer behavior.
    static func foldedNarrationIndices(in items: [TimelineItem]) -> Set<Int> {
        guard let lastWorkIndex = items.lastIndex(where: isWorkBoundary) else {
            return []
        }
        let lastAssistantIndex = items.lastIndex(where: isSubstantiveAssistant)
        let lastPlanIndex = items.lastIndex {
            if case .plan = $0.content { return true }
            return false
        }
        let hasTrailingPlan = lastPlanIndex.map { $0 > lastWorkIndex } ?? false
        let hasTrailingResponse = (lastAssistantIndex.map { $0 > lastWorkIndex } ?? false)
            || hasTrailingPlan
        if hasTrailingResponse {
            var trailingVisibleChars = 0
            if lastWorkIndex + 1 < items.count {
                for index in (lastWorkIndex + 1)..<items.count {
                    guard case .assistant(let message) = items[index].content,
                          isSubstantiveAssistant(items[index]) else { continue }
                    trailingVisibleChars += visibleCharacterCount(message.text)
                }
            }
            var indices: Set<Int> = []
            for index in 0..<lastWorkIndex {
                guard case .assistant(let message) = items[index].content,
                      isSubstantiveAssistant(items[index]) else { continue }
                if !shouldPreservePreToolAssistant(
                    message.text,
                    trailingVisibleChars: trailingVisibleChars,
                    hasTrailingPlan: hasTrailingPlan
                ) {
                    indices.insert(index)
                }
            }
            return indices
        }
        guard let keep = lastAssistantIndex,
              let earlierWorkIndex = items[..<keep].lastIndex(where: isWorkBoundary),
              case .assistant(let keptMessage) = items[keep].content else {
            return []
        }
        let trailingVisibleChars = visibleCharacterCount(keptMessage.text)
        var indices: Set<Int> = []
        for index in 0..<earlierWorkIndex {
            guard case .assistant(let message) = items[index].content,
                  isSubstantiveAssistant(items[index]) else { continue }
            if !shouldPreservePreToolAssistant(
                message.text,
                trailingVisibleChars: trailingVisibleChars,
                hasTrailingPlan: false
            ) {
                indices.insert(index)
            }
        }
        return indices
    }

    /// Indices of assistant messages already superseded by a later work boundary in a running
    /// turn. Stays completely blind to items at or after the last work boundary so streaming
    /// tokens in the active reply never churn layout or partitioning, while protecting earlier
    /// assistant messages that contain a dispatched Hydra/Chimera delegation card.
    static func liveSupersededNarrationIndices(in items: [TimelineItem]) -> Set<Int> {
        guard let lastWorkIndex = items.lastIndex(where: isWorkBoundary) else {
            return []
        }
        var indices: Set<Int> = []
        for index in 0..<lastWorkIndex {
            if case .assistant(let message) = items[index].content,
               !containsSentDelegationBlock(message.text) {
                indices.insert(index)
            }
        }
        return indices
    }

    // MARK: - Helpers

    private static func splitLines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    private static func isHorizontalWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    private static func trimHorizontalWhitespace(_ line: Substring) -> Substring {
        let withoutLeading = line.drop(while: isHorizontalWhitespace)
        guard let lastNonSpace = withoutLeading.lastIndex(where: { !isHorizontalWhitespace($0) }) else {
            return withoutLeading[withoutLeading.endIndex...]
        }
        return withoutLeading[...lastNonSpace]
    }

    private static func delegationFenceInfo(_ line: Substring) -> String? {
        let trimmed = trimHorizontalWhitespace(line)
        guard trimmed.hasPrefix("```") else { return nil }
        let info = trimHorizontalWhitespace(trimmed.dropFirst(3))
        guard (5...15).contains(info.count) else { return nil }
        return info.lowercased()
    }

    private static func isDelegationOpenerLine(_ line: Substring) -> Bool {
        guard let info = delegationFenceInfo(line) else { return false }
        switch info {
        case "hydra", "chimera", "hydra-sent", "chimera-sent", "hydra-leaving", "chimera-leaving":
            return true
        default:
            return false
        }
    }

    private static func isSentDelegationOpenerLine(_ line: Substring) -> Bool {
        guard let info = delegationFenceInfo(line) else { return false }
        switch info {
        case "hydra-sent", "chimera-sent", "hydra-leaving", "chimera-leaving":
            return true
        default:
            return false
        }
    }

    private static func isClosingFenceLine(_ line: Substring) -> Bool {
        let trimmed = trimHorizontalWhitespace(line)
        guard trimmed.hasPrefix("```") else { return false }
        let tail = trimHorizontalWhitespace(trimmed.dropFirst(3))
        return tail.isEmpty || tail.allSatisfy { $0 == "`" }
    }

    private static func withoutDelegationBlocks(_ text: String) -> String {
        guard text.contains("```") else { return text }
        var kept: [Substring] = []
        var inDelegation = false
        var removedAny = false

        for line in splitLines(text) {
            if !inDelegation {
                if isDelegationOpenerLine(line) {
                    inDelegation = true
                    removedAny = true
                    continue
                }
                kept.append(line)
            } else if isClosingFenceLine(line) {
                inDelegation = false
            }
        }

        guard removedAny else { return text }
        return kept.joined(separator: "\n")
    }

    private static func collapsingMarkdownLinks(_ text: String) -> String {
        guard text.contains("](") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        let end = text.endIndex
        var noCloseParenBefore: String.Index?

        while index < end {
            if text[index] == "[" {
                let labelStart = text.index(after: index)
                var scan = labelStart
                var foundCloseBracket = false
                while scan < end {
                    let ch = text[scan]
                    if ch == "]" {
                        foundCloseBracket = true
                        break
                    }
                    if ch == "[" || ch.isNewline {
                        break
                    }
                    scan = text.index(after: scan)
                }
                if foundCloseBracket {
                    let afterBracket = text.index(after: scan)
                    if afterBracket < end, text[afterBracket] == "(" {
                        let destStart = text.index(after: afterBracket)
                        let skipScan = noCloseParenBefore.map { destStart < $0 } ?? false
                        if !skipScan {
                            var destScan = destStart
                            var depth = 1
                            var sawCloseParen = false
                            while destScan < end, depth > 0 {
                                let ch = text[destScan]
                                if ch.isNewline { break }
                                if ch == "(" {
                                    depth += 1
                                } else if ch == ")" {
                                    sawCloseParen = true
                                    depth -= 1
                                    if depth == 0 { break }
                                }
                                destScan = text.index(after: destScan)
                            }
                            if depth == 0 {
                                result.append(contentsOf: text[labelStart..<scan])
                                index = text.index(after: destScan)
                                continue
                            }
                            if !sawCloseParen {
                                noCloseParenBefore = destScan
                            }
                        }
                    }
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }

        return result
    }

    private static func hasOrderedListPrefix(_ line: Substring) -> Bool {
        let digits = line.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty else { return false }
        return line[digits.endIndex...].hasPrefix(". ")
    }

    private static func hasHeadingPrefix(_ line: Substring) -> Bool {
        let hashes = line.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return false }
        return line[hashes.endIndex...].hasPrefix(" ")
    }
}
