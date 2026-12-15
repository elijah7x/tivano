import Foundation

/// Transforms stored provider-agnostic `AgentMessage` history into wire-safe messages
/// tailored to a specific target endpoint, model, protocol, and compatibility profile.
enum MessageTransformer {
    struct Target: Sendable {
        var endpointID: String
        var model: ModelSpec
        var wireProtocol: WireProtocol
        var compat: WireCompat
        var supportsNativeVideo: Bool = false
    }

    private static let interruptedToolOutput = "[Interrupted before tool completed]"

    static func transform(_ messages: [AgentMessage], target: Target) -> [AgentMessage] {
        // 1. Normalize synthetic roles, thinking/signature replay, and vision attachments.
        let adapted = messages.compactMap { adaptMessage($0, target: target) }

        // 2. Repair orphaned tool calls with synthetic error results and drop orphaned tool results.
        let repaired = repairToolChains(adapted)

        // 3. Bijectively normalize tool call IDs and matching tool result callIDs for the target wire protocol.
        let normalized = normalizeToolIDs(repaired, wireProtocol: target.wireProtocol)

        // 4. Drop any message left empty after filtering.
        let nonEmpty = normalized.filter { !$0.blocks.isEmpty }

        // 5. Merge adjacent same-role messages when strict alternation/ordering is required.
        let requiresAlternation = target.compat.requiresStrictToolOrdering || target.wireProtocol == .anthropicMessages
        return requiresAlternation ? mergeAdjacentSameRole(nonEmpty) : nonEmpty
    }

    // MARK: - Step 1: Per-message adaptation

    private static func adaptMessage(_ message: AgentMessage, target: Target) -> AgentMessage? {
        var copy = message
        switch message.role {
        case .compactionSummary, .steering:
            copy.role = .user
        case .user, .assistant, .toolResult:
            break
        }

        let originMatches = originMatchesTarget(message.origin, target: target)
        var outputBlocks: [AgentContentBlock] = []
        outputBlocks.reserveCapacity(message.blocks.count)

        for block in message.blocks {
            switch block {
            case .text:
                outputBlocks.append(block)

            case .thinking(let text, let signature, let redactedData):
                if originMatches {
                    switch target.compat.reasoningReplay {
                    case .none:
                        break
                    case .reasoningContent, .reasoning, .anthropicSignature, .openAIEncrypted:
                        if !text.isEmpty || signature != nil || redactedData != nil {
                            outputBlocks.append(.thinking(text: text, signature: signature, redactedData: redactedData))
                        }
                    }
                } else {
                    // Foreign origin: always strip signatures and opaque redacted payloads,
                    // then downgrade according to the target's reasoning replay capability.
                    guard !text.isEmpty else { continue }
                    switch target.compat.reasoningReplay {
                    case .none, .openAIEncrypted:
                        break
                    case .reasoningContent, .reasoning:
                        outputBlocks.append(.thinking(text: text, signature: nil, redactedData: nil))
                    case .anthropicSignature:
                        outputBlocks.append(.text("<thinking>\n\(text)\n</thinking>"))
                    }
                }

            case .image(_, _, let name):
                if target.model.supportsVision {
                    outputBlocks.append(block)
                } else {
                    outputBlocks.append(.text("[Attached image (model cannot see it): \(name)]"))
                }

            case .video(_, let fileURI, let name):
                if target.supportsNativeVideo, let fileURI, !fileURI.isEmpty {
                    outputBlocks.append(block)
                } else {
                    outputBlocks.append(.text("[Attached video: \(name)]"))
                }

            case .toolCall, .toolResult:
                outputBlocks.append(block)
            }
        }

        guard !outputBlocks.isEmpty else { return nil }
        copy.blocks = outputBlocks
        return copy
    }

    private static func originMatchesTarget(_ origin: MessageOrigin?, target: Target) -> Bool {
        guard let origin else { return false }
        return origin.endpointID == target.endpointID
            && origin.modelID == target.model.id
            && origin.wireProtocol == target.wireProtocol
    }

    // MARK: - Step 2: Orphaned toolCall / toolResult repair

    private static func repairToolChains(_ messages: [AgentMessage]) -> [AgentMessage] {
        var result: [AgentMessage] = []
        result.reserveCapacity(messages.count)

        var pendingCalls: [(id: String, name: String)] = []
        var lastTimestamp = Date()

        func flushPendingAsErrors() {
            guard !pendingCalls.isEmpty else { return }
            for call in pendingCalls {
                result.append(AgentMessage(
                    id: UUID(),
                    timestamp: lastTimestamp,
                    role: .toolResult,
                    blocks: [.toolResult(
                        callID: call.id,
                        name: call.name,
                        output: interruptedToolOutput,
                        isError: true
                    )]
                ))
            }
            pendingCalls.removeAll()
        }

        for message in messages {
            lastTimestamp = message.timestamp

            if message.role == .toolResult {
                guard !pendingCalls.isEmpty else { continue }
                var keptBlocks: [AgentContentBlock] = []
                for block in message.blocks {
                    if case .toolResult(let callID, _, _, _) = block {
                        if let matchIndex = pendingCalls.firstIndex(where: { $0.id == callID }) {
                            pendingCalls.remove(at: matchIndex)
                            keptBlocks.append(block)
                        }
                    } else {
                        keptBlocks.append(block)
                    }
                }
                if !keptBlocks.isEmpty {
                    var copy = message
                    copy.blocks = keptBlocks
                    result.append(copy)
                }
                continue
            }

            // Any non-toolResult message closes the previous open tool call batch.
            flushPendingAsErrors()
            result.append(message)

            if message.role == .assistant {
                for call in message.toolCalls {
                    pendingCalls.append((id: call.id, name: call.name))
                }
            }
        }

        flushPendingAsErrors()
        return result
    }

    // MARK: - Step 3: Bijective toolCall ID normalization

    private static func normalizeToolIDs(_ messages: [AgentMessage], wireProtocol: WireProtocol) -> [AgentMessage] {
        var originalIDs: [String] = []
        var seenOriginals = Set<String>()

        for message in messages {
            for block in message.blocks {
                switch block {
                case .toolCall(let id, _, _):
                    if seenOriginals.insert(id).inserted { originalIDs.append(id) }
                case .toolResult(let callID, _, _, _):
                    if seenOriginals.insert(callID).inserted { originalIDs.append(callID) }
                default:
                    break
                }
            }
        }

        guard !originalIDs.isEmpty else { return messages }

        var mapping: [String: String] = [:]
        var used = Set<String>()

        // Pass 1: preserve IDs that are already valid for the target protocol.
        for id in originalIDs where isValidToolID(id, wireProtocol: wireProtocol) {
            mapping[id] = id
            used.insert(id)
        }

        // Fast path: every ID is already valid.
        if mapping.count == originalIDs.count {
            return messages
        }

        // Pass 2: assign deterministic, bijective normalized IDs for invalid originals.
        let maxLength = wireProtocol == .anthropicMessages ? 64 : 40
        let fallbackPrefix = wireProtocol == .anthropicMessages ? "toolu" : "call"
        var counter = 1

        for id in originalIDs where mapping[id] == nil {
            let base = sanitizedToolIDBase(id, fallbackPrefix: fallbackPrefix, maxLength: maxLength)
            let candidate: String
            if isValidToolID(base, wireProtocol: wireProtocol), !used.contains(base) {
                candidate = base
            } else {
                var assigned = ""
                while true {
                    let suffix = "_\(counter)"
                    counter += 1
                    let prefixBudget = max(1, maxLength - suffix.count)
                    let trimmedBase = String(base.prefix(prefixBudget))
                    let attempt = trimmedBase + suffix
                    if isValidToolID(attempt, wireProtocol: wireProtocol), !used.contains(attempt) {
                        assigned = attempt
                        break
                    }
                }
                candidate = assigned
            }
            mapping[id] = candidate
            used.insert(candidate)
        }

        return messages.map { message in
            var copy = message
            copy.blocks = message.blocks.map { block in
                switch block {
                case .toolCall(let id, let name, let argumentsJSON):
                    return .toolCall(id: mapping[id] ?? id, name: name, argumentsJSON: argumentsJSON)
                case .toolResult(let callID, let name, let output, let isError):
                    return .toolResult(callID: mapping[callID] ?? callID, name: name, output: output, isError: isError)
                default:
                    return block
                }
            }
            return copy
        }
    }

    private static func isValidToolID(_ id: String, wireProtocol: WireProtocol) -> Bool {
        guard !id.isEmpty else { return false }
        switch wireProtocol {
        case .anthropicMessages:
            guard id.count <= 64 else { return false }
            return id.utf8.allSatisfy(isSafeToolIDByte)
        case .openAIChat, .openAIResponses:
            guard id.count <= 40 else { return false }
            return id.unicodeScalars.allSatisfy { scalar in
                scalar.value >= 0x21 && scalar.value <= 0x7E
            }
        }
    }

    private static func sanitizedToolIDBase(_ id: String, fallbackPrefix: String, maxLength: Int) -> String {
        let mapped = String(id.unicodeScalars.map { scalar -> Character in
            if scalar.isASCII, isSafeToolIDByte(UInt8(scalar.value)) {
                return Character(scalar)
            }
            return "_"
        })
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let candidate = trimmed.isEmpty ? fallbackPrefix : trimmed
        return String(candidate.prefix(maxLength))
    }

    private static func isSafeToolIDByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) // 0-9
            || (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || byte == 0x5F // _
            || byte == 0x2D // -
    }

    // MARK: - Step 5: Merge adjacent same-role messages

    private static func mergeAdjacentSameRole(_ messages: [AgentMessage]) -> [AgentMessage] {
        var merged: [AgentMessage] = []
        merged.reserveCapacity(messages.count)

        for message in messages {
            if var last = merged.last, last.role == message.role {
                last.blocks.append(contentsOf: message.blocks)
                if let origin = message.origin { last.origin = origin }
                if let usage = message.usage { last.usage = usage }
                if let stopReason = message.stopReason { last.stopReason = stopReason }
                merged[merged.count - 1] = last
            } else {
                merged.append(message)
            }
        }
        return merged
    }
}
