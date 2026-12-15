import Foundation

/// Token accounting reported by a wire transport for one API response.
struct WireUsage: Codable, Hashable, Sendable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedInputTokens: Int = 0

    var totalTokens: Int { inputTokens + outputTokens }
}

/// Identifies the endpoint, model, and wire protocol that originally produced a message.
/// Used to decide whether provider-specific thinking signatures and redacted payloads
/// may be replayed verbatim on subsequent turns.
struct MessageOrigin: Codable, Hashable, Sendable {
    var endpointID: String
    var modelID: String
    var wireProtocol: WireProtocol
}

/// One typed content block inside an `AgentMessage`.
enum AgentContentBlock: Codable, Hashable, Sendable {
    case text(String)
    case thinking(text: String, signature: String?, redactedData: String?)
    case image(mimeType: String, base64: String, name: String)
    case video(mimeType: String, fileURI: String?, name: String)
    case toolCall(id: String, name: String, argumentsJSON: String)
    case toolResult(callID: String, name: String, output: String, isError: Bool)
}

/// Provider-agnostic conversation turn stored in a Tivano Code session transcript
/// and transformed onto the active wire protocol before each request.
struct AgentMessage: Codable, Hashable, Identifiable, Sendable {
    enum Role: String, Codable, Hashable, Sendable {
        case user
        case assistant
        case toolResult
        case compactionSummary
        case steering
    }

    var id: UUID = UUID()
    var timestamp: Date = Date()
    var role: Role
    var blocks: [AgentContentBlock]
    var origin: MessageOrigin? = nil
    var usage: WireUsage? = nil
    var stopReason: String? = nil

    /// All `.text` blocks joined in order.
    var textContent: String {
        blocks.compactMap { block -> String? in
            guard case .text(let value) = block else { return nil }
            return value
        }
        .joined(separator: "\n")
    }

    /// All non-empty `.thinking` text blocks joined in order.
    var thinkingText: String {
        blocks.compactMap { block -> String? in
            guard case .thinking(let text, _, _) = block, !text.isEmpty else { return nil }
            return text
        }
        .joined(separator: "\n")
    }

    /// Every `.toolCall` block in this message, preserving declaration order.
    var toolCalls: [(id: String, name: String, argumentsJSON: String)] {
        blocks.compactMap { block in
            guard case .toolCall(let id, let name, let argumentsJSON) = block else { return nil }
            return (id: id, name: name, argumentsJSON: argumentsJSON)
        }
    }
}

/// Persisted record of a context compaction pass over a session transcript.
struct CompactionEntry: Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var firstKeptMessageID: UUID?
    var summary: String
    var tokensBefore: Int
}
