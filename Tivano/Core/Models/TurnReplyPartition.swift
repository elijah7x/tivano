import Foundation

/// Partitions a turn's assistant messages into intermediate narration (preceding tool work)
/// and final response, for default render-layer pre-tool narration folding.
enum TurnReplyPartition {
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

    /// Returns true for assistant messages containing at least one non-whitespace character.
    static func isSubstantiveAssistant(_ item: TimelineItem) -> Bool {
        guard case .assistant(let message) = item.content else { return false }
        return message.text.contains(where: { !$0.isWhitespace })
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
        let hasTrailingResponse = (lastAssistantIndex.map { $0 > lastWorkIndex } ?? false)
            || (lastPlanIndex.map { $0 > lastWorkIndex } ?? false)
        if hasTrailingResponse {
            var indices: Set<Int> = []
            for index in 0..<lastWorkIndex where isSubstantiveAssistant(items[index]) {
                indices.insert(index)
            }
            return indices
        }
        guard let keep = lastAssistantIndex,
              let earlierWorkIndex = items[..<keep].lastIndex(where: isWorkBoundary) else {
            return []
        }
        var indices: Set<Int> = []
        for index in 0..<earlierWorkIndex where isSubstantiveAssistant(items[index]) {
            indices.insert(index)
        }
        return indices
    }

    /// Indices of assistant messages already superseded by a later work boundary in a running
    /// turn. Inspects item content cases only, never `message.text`, so streaming tokens do
    /// not churn layout or partitioning.
    static func liveSupersededNarrationIndices(in items: [TimelineItem]) -> Set<Int> {
        guard let lastWorkIndex = items.lastIndex(where: isWorkBoundary) else {
            return []
        }
        var indices: Set<Int> = []
        for index in 0..<lastWorkIndex {
            if case .assistant = items[index].content {
                indices.insert(index)
            }
        }
        return indices
    }
}
