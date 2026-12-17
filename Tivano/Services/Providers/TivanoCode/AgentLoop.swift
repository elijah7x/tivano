import Foundation

/// Outcome returned by `AgentLoop.run()` for one turn.
struct AgentLoopOutcome: Sendable {
    var finalText: String
    var hitRoundCeiling: Bool
    var rounds: Int
    var toolsUsed: Int
}

/// Shared in-memory transcript state for a `TivanoCodeSession`, persisted incrementally
/// to `ThreadTranscriptStore`.
@MainActor
final class TivanoTranscriptState {
    var messages: [AgentMessage] = []
    var latestCompaction: CompactionEntry?
    private let store: ThreadTranscriptStore

    init(store: ThreadTranscriptStore) {
        self.store = store
    }

    func load(fallbackTranscript: [TranscriptMessage]) async throws {
        let loaded = try await store.load(fallbackTranscript: fallbackTranscript)
        messages = loaded.messages
        latestCompaction = loaded.latestCompaction
    }

    func activeMessages() -> [AgentMessage] {
        ContextCompactor.activeMessages(from: messages, latestCompaction: latestCompaction)
    }

    func appendMessage(_ message: AgentMessage) async throws {
        try await store.appendMessage(Self.strippingVideoFileURIs(from: message))
        messages.append(message)
    }

    func clearVideoFileURIs() {
        for index in messages.indices {
            messages[index] = Self.strippingVideoFileURIs(from: messages[index])
        }
    }

    func appendCompaction(_ entry: CompactionEntry) async throws {
        try await store.appendCompaction(entry)
        latestCompaction = entry
    }

    private static func strippingVideoFileURIs(from message: AgentMessage) -> AgentMessage {
        var copy = message
        var changed = false
        for index in copy.blocks.indices {
            if case .video(let mimeType, let fileURI, let name) = copy.blocks[index], fileURI != nil {
                copy.blocks[index] = .video(mimeType: mimeType, fileURI: nil, name: name)
                changed = true
            }
        }
        return changed ? copy : message
    }
}

/// Turn state machine for `TivanoCodeSession`.
///
/// Coordinates Hydra head budgets (appending steering notes with `role == .steering`,
/// never `.user`, and switching to a toolless final report when spent), `ContextCompactor`
/// (soft wire-only masking + proactive hard compaction + single automatic recovery
/// compaction on `WireError.contextLengthExceeded`), `MessageTransformer`, wire
/// streaming via `WireTransports.transport(for:).stream(...)`, tool dispatch, and
/// structured cancellation.
@MainActor
final class AgentLoop {
    /// Runaway guard only; real work runs until the model replies without tools or the user stops.
    static let maxRoundsPerTurn = 200

    private static let maxTransportRetries = 2
    private static let maxTruncatedToolCallRecoveries = 2
    private static let transportRetryDelays: [Duration] = [.seconds(1), .seconds(2)]
    private static let softMaskKeepCount = 4
    private static let softMaskRecomputeGrowthThreshold = 4

    private struct StreamedRound {
        var text = ""
        var thinking = ""
        var thinkingSignature = ""
        var redactedThinking: [String] = []
        var toolCalls: [WirePendingToolCall] = []
        var usage: WireUsage?
        var stopReason: String?
    }

    private struct StreamAttemptFailure: Error {
        var underlying: Error
        var emittedOutput: Bool
    }

    private let transcript: TivanoTranscriptState
    private let tools: TivanoCodeTools
    private let endpoint: BYOKEndpoint
    private let model: ModelSpec
    private let apiKey: String
    private let fullModelID: String
    private let configuration: SessionConfiguration
    private let input: TurnInput
    let sessionID: String?
    private let usesGeminiNativeTransport: Bool
    private let decisionConfigProvider: (@MainActor @Sendable () -> DecisionResolvedRuntimeConfig?)?
    private let systemPromptProvider: () -> String
    private let emitEvent: (ProviderEvent) -> Void
    private let isCancelled: @MainActor @Sendable () -> Bool
    private let nextID: (String) -> String

    private var lastKnownInputTokens: Int?
    private var lastKnownAnchorID: UUID?
    private var cachedSoftMaskSignature: [String] = []
    private var cachedSoftMaskPreserved: Set<Int> = []

    init(
        transcript: TivanoTranscriptState,
        tools: TivanoCodeTools,
        endpoint: BYOKEndpoint,
        model: ModelSpec,
        apiKey: String,
        fullModelID: String,
        configuration: SessionConfiguration,
        input: TurnInput,
        sessionID: String? = nil,
        usesGeminiNativeTransport: Bool = false,
        decisionConfigProvider: (@MainActor @Sendable () -> DecisionResolvedRuntimeConfig?)? = nil,
        systemPromptProvider: @escaping () -> String,
        emitEvent: @escaping (ProviderEvent) -> Void,
        isCancelled: @escaping @MainActor @Sendable () -> Bool,
        nextID: @escaping (String) -> String
    ) {
        self.transcript = transcript
        self.tools = tools
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.fullModelID = fullModelID
        self.configuration = configuration
        self.input = input
        self.sessionID = sessionID
        self.usesGeminiNativeTransport = usesGeminiNativeTransport
        self.decisionConfigProvider = decisionConfigProvider
        self.systemPromptProvider = systemPromptProvider
        self.emitEvent = emitEvent
        self.isCancelled = isCancelled
        self.nextID = nextID
    }

    func run() async throws -> AgentLoopOutcome {
        var finalText = ""
        var rounds = 0
        var toolsSinceChange = 0
        var pacingAt = HydraBudget.pacingTools
        var toolsUsed = 0
        var wrapUpAsked = false
        let turnStartedAt = Date.now
        var hitCeiling = false

        while !isCancelled() {
            try Task.checkCancellation()
            guard rounds < Self.maxRoundsPerTurn else {
                hitCeiling = true
                break
            }
            rounds += 1

            let budgetSpent = configuration.isHydraHead && (
                toolsUsed >= HydraBudget.maxTools ||
                Date.now.timeIntervalSince(turnStartedAt) >= HydraBudget.maxSeconds
            )
            if input.isFinalReport || budgetSpent {
                if budgetSpent {
                    let finalSteering = HydraBudget.finalNote + "\n\n" + HydraBudget.v2ReportTrailer
                    try await appendSteering(finalSteering)
                }
                let last = try await executeModelRound(withTools: false)
                if !last.text.isEmpty {
                    finalText = last.text
                }
                break
            }

            if configuration.isHydraHead, !wrapUpAsked,
               toolsUsed >= HydraBudget.wrapUpTools || Date.now.timeIntervalSince(turnStartedAt) >= HydraBudget.wrapUpSeconds {
                wrapUpAsked = true
                let wrapUpSteering = HydraBudget.wrapUpNote + "\n\n" + HydraBudget.v2ReportTrailer
                try await appendSteering(wrapUpSteering)
            }

            if configuration.isHydraHead, toolsSinceChange >= pacingAt {
                try await appendSteering(HydraBudget.pacingNote)
                pacingAt = toolsSinceChange + HydraBudget.pacingTools
            }

            let round = try await executeModelRound(withTools: true)
            if !round.text.isEmpty {
                finalText = round.text
            }
            if round.toolCalls.isEmpty {
                break
            }

            let transcriptRef = transcript
            _ = try await tools.executeBatch(
                round.toolCalls,
                isCancelled: isCancelled,
                onToolAccounted: { call in
                    toolsUsed += 1
                    if call.name == "write_file" || call.name == "edit_file" {
                        toolsSinceChange = 0
                        pacingAt = HydraBudget.pacingTools
                    } else {
                        toolsSinceChange += 1
                    }
                },
                onResultCompleted: { result in
                    var output = result.output
                    if !result.images.isEmpty,
                       let decisionConfig = self.decisionConfigProvider?(),
                       decisionConfig.config.supportsImageInput,
                       !self.isCancelled(),
                       !Task.isCancelled {
                        let artifacts = result.images.prefix(3).map { img in
                            DecisionAssist.VisualArtifact(
                                label: result.name,
                                mimeType: img.mimeType,
                                base64: img.base64,
                                isVideo: false
                            )
                        }
                        if let outcome = await DecisionAssist.inspectVisualArtifacts(
                            runtime: decisionConfig,
                            taskContext: self.input.text,
                            artifacts: artifacts
                        ),
                           self.decisionConfigProvider?() != nil,
                           let note = outcome.formattedNote,
                           !note.isEmpty {
                            output = output.isEmpty ? note : output + "\n\n" + note
                        }
                    }
                    let message = AgentMessage(
                        id: UUID(),
                        timestamp: .now,
                        role: .toolResult,
                        blocks: [.toolResult(
                            callID: result.callID,
                            name: result.name,
                            output: output,
                            isError: result.isError
                        )]
                    )
                    try await transcriptRef.appendMessage(message)
                }
            )

            if isCancelled() || Task.isCancelled {
                throw CancellationError()
            }
        }

        return AgentLoopOutcome(
            finalText: finalText,
            hitRoundCeiling: hitCeiling,
            rounds: rounds,
            toolsUsed: toolsUsed
        )
    }

    // MARK: - Model Round Execution

    private func executeModelRound(withTools: Bool) async throws -> StreamedRound {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }

        if withTools {
            try await tools.ensureMCPToolsDiscovered(isCancelled: isCancelled)
        }

        let effectiveCompat = endpoint.effectiveCompat(for: model)
        let transformTarget = MessageTransformer.Target(
            endpointID: endpoint.id,
            model: model,
            wireProtocol: endpoint.effectiveWireProtocol(for: model),
            compat: effectiveCompat,
            supportsNativeVideo: usesGeminiNativeTransport
        )

        var didAttemptContextRecovery = false
        var truncatedToolCallRecoveries = 0
        while true {
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }

            let systemPrompt = systemPromptProvider()
            var activeMessages = transcript.activeMessages()
            var latestCompaction = transcript.latestCompaction

            var estimatedTokens = ContextCompactor.estimateContextTokens(
                messages: activeMessages,
                systemPrompt: systemPrompt,
                latestCompaction: latestCompaction,
                lastKnownInputTokens: lastKnownInputTokens,
                lastKnownAnchorID: lastKnownAnchorID
            )

            // Proactive hard compaction before overflowing the model's context window.
            if ContextCompactor.needsHardCompaction(estimatedTokens: estimatedTokens, contextWindow: model.contextWindow) {
                if let entry = try await ContextCompactor.compact(
                    activeMessages: activeMessages,
                    previousCompaction: latestCompaction,
                    endpoint: endpoint,
                    model: model,
                    apiKey: apiKey,
                    estimatedTokens: estimatedTokens,
                    sessionID: sessionID
                ) {
                    try await transcript.appendCompaction(entry)
                    lastKnownInputTokens = nil
                    lastKnownAnchorID = nil
                    resetSoftMaskCache()
                    latestCompaction = entry
                    activeMessages = transcript.activeMessages()
                    estimatedTokens = ContextCompactor.estimateContextTokens(
                        messages: activeMessages,
                        systemPrompt: systemPrompt,
                        latestCompaction: latestCompaction,
                        lastKnownInputTokens: nil,
                        lastKnownAnchorID: nil
                    )
                    emitEvent(.notice(Notice(level: .info, message: AppText.localized("Context compacted automatically."))))
                }
            }

            // Non-destructive wire-only soft masking of older tool results (never mutates transcript store).
            let preservedIndices = await resolveSoftMaskPreservedIndices(
                activeMessages: activeMessages,
                estimatedTokens: estimatedTokens,
                contextWindow: model.contextWindow,
                force: didAttemptContextRecovery
            )
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }
            let maskedActive = ContextCompactor.applySoftMasking(
                to: activeMessages,
                estimatedTokens: estimatedTokens,
                contextWindow: model.contextWindow,
                force: didAttemptContextRecovery,
                preservedIndices: preservedIndices
            )
            let wireInput = ContextCompactor.withCompactionSummary(
                activeMessages: maskedActive,
                latestCompaction: latestCompaction
            )
            let transformed = MessageTransformer.transform(wireInput, target: transformTarget)

            let request = WireRequest(
                baseURL: endpoint.baseURL,
                apiKey: apiKey,
                model: model,
                systemPrompt: systemPrompt,
                messages: transformed,
                tools: withTools ? tools.wireToolDefinitions() : [],
                effort: input.effort,
                compat: effectiveCompat,
                sessionID: sessionID
            )

            do {
                let round = try await streamWithTransientRetries(request)
                let assistantMessage = buildAssistantMessage(from: round)
                if let assistantMessage {
                    try await transcript.appendMessage(assistantMessage)
                }
                reportUsage(round.usage, anchorMessageID: assistantMessage?.id)
                return round
            } catch let error as WireError where isContextLengthExceeded(error) && !didAttemptContextRecovery {
                didAttemptContextRecovery = true
                let currentActive = transcript.activeMessages()
                let currentCompaction = transcript.latestCompaction
                let currentEstimate = ContextCompactor.estimateContextTokens(
                    messages: currentActive,
                    systemPrompt: systemPrompt,
                    latestCompaction: currentCompaction,
                    lastKnownInputTokens: lastKnownInputTokens,
                    lastKnownAnchorID: lastKnownAnchorID
                )
                if let entry = try await ContextCompactor.compact(
                    activeMessages: currentActive,
                    previousCompaction: currentCompaction,
                    endpoint: endpoint,
                    model: model,
                    apiKey: apiKey,
                    estimatedTokens: currentEstimate,
                    sessionID: sessionID
                ) {
                    try await transcript.appendCompaction(entry)
                    lastKnownInputTokens = nil
                    lastKnownAnchorID = nil
                    resetSoftMaskCache()
                    emitEvent(.notice(Notice(level: .info, message: AppText.localized("Context compacted automatically after hitting the context limit."))))
                    continue
                }
                let recoveryPreserved = await resolveSoftMaskPreservedIndices(
                    activeMessages: currentActive,
                    estimatedTokens: currentEstimate,
                    contextWindow: model.contextWindow,
                    force: true
                )
                try Task.checkCancellation()
                if isCancelled() { throw CancellationError() }
                let masked = ContextCompactor.applySoftMasking(
                    to: currentActive,
                    estimatedTokens: currentEstimate,
                    contextWindow: model.contextWindow,
                    force: true,
                    preservedIndices: recoveryPreserved
                )
                let maskedEstimate = ContextCompactor.estimateContextTokens(
                    messages: masked,
                    systemPrompt: systemPrompt,
                    latestCompaction: currentCompaction
                )
                if maskedEstimate < currentEstimate {
                    emitEvent(.notice(Notice(level: .info, message: AppText.localized("Older tool outputs were condensed to fit the context window."))))
                    continue
                }
                throw error
            } catch WireError.truncatedToolCall(let toolName, let stopReason)
                where truncatedToolCallRecoveries < Self.maxTruncatedToolCallRecoveries
            {
                truncatedToolCallRecoveries += 1
                let isLengthLimit = WireError.isLengthStopReason(stopReason)
                let noticeMessage = isLengthLimit
                    ? String(
                        format: AppText.localized("%@ hit its output token limit while generating arguments for %@. Retrying with smaller edits."),
                        endpoint.name,
                        toolName
                    )
                    : String(
                        format: AppText.localized("%@ returned incomplete arguments for %@. Retrying."),
                        endpoint.name,
                        toolName
                    )
                emitEvent(.notice(Notice(level: .warning, message: noticeMessage)))
                let steeringNote = isLengthLimit
                    ? "Your previous call to `\(toolName)` was truncated because the response hit the output token limit before its JSON arguments finished, so that incomplete tool call was discarded. Keep your reasoning brief and retry with smaller, targeted edits (for example, split large file writes or edits into smaller steps)."
                    : "Your previous call to `\(toolName)` ended with incomplete or malformed JSON arguments, so that incomplete tool call was discarded. Retry with a smaller, valid tool call."
                try await appendSteering(steeringNote)
                continue
            }
        }
    }

    private func streamWithTransientRetries(_ request: WireRequest) async throws -> StreamedRound {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            if isCancelled() { throw CancellationError() }
            do {
                let round = try await performSingleStream(request)
                try Task.checkCancellation()
                if isCancelled() { throw CancellationError() }
                return round
            } catch let failure as StreamAttemptFailure {
                try Task.checkCancellation()
                if isCancelled() { throw CancellationError() }
                guard Self.isTransientTransportFailure(failure.underlying) else {
                    throw failure.underlying
                }
                guard attempt < Self.maxTransportRetries else {
                    throw ProviderError.failed(terminalTransportMessage(failure.underlying))
                }
                if failure.emittedOutput {
                    emitEvent(.notice(Notice(
                        level: .warning,
                        message: String(format: AppText.localized("%@ lost the connection while answering. That reply was cut off, and this response is restarting."), endpoint.name)
                    )))
                }
                let delay = Self.transportRetryDelays[min(attempt, Self.transportRetryDelays.count - 1)]
                attempt += 1
                try await Task.sleep(for: delay)
            }
        }
    }

    private func performSingleStream(_ request: WireRequest) async throws -> StreamedRound {
        let transport: any WireTransport = usesGeminiNativeTransport
            ? GeminiNativeTransport()
            : try WireTransports.transport(for: endpoint.effectiveWireProtocol(for: model))
        let messageID = nextID("message")
        let thoughtID = nextID("thought")

        var round = StreamedRound()
        var sawText = false
        var sawThinking = false

        do {
            for try await event in transport.stream(request) {
                try Task.checkCancellation()
                if isCancelled() { throw CancellationError() }
                switch event {
                case .textDelta(let delta):
                    guard !delta.isEmpty else { continue }
                    round.text += delta
                    sawText = true
                    emitEvent(.messageDelta(id: messageID, text: delta))
                case .thinkingDelta(let delta):
                    guard !delta.isEmpty else { continue }
                    round.thinking += delta
                    sawThinking = true
                    emitEvent(.reasoningDelta(id: thoughtID, text: delta))
                case .signatureDelta(let delta):
                    if !delta.isEmpty {
                        round.thinkingSignature += delta
                    }
                case .redactedThinking(let redactedData):
                    if !redactedData.isEmpty {
                        round.redactedThinking.append(redactedData)
                    }
                case .toolCallCompleted(let call):
                    let normalizedID = call.id.isEmpty ? nextID("tool") : call.id
                    round.toolCalls.append(WirePendingToolCall(
                        id: normalizedID,
                        name: call.name,
                        argumentsJSON: call.argumentsJSON
                    ))
                case .usage(let usage):
                    round.usage = usage
                case .completed(let stopReason):
                    round.stopReason = stopReason
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if isCancelled() || Task.isCancelled { throw CancellationError() }
            if let wireError = error as? WireError, case .truncatedToolCall = wireError {
                if sawText || !round.text.isEmpty {
                    emitEvent(.messageCompleted(id: messageID, text: round.text))
                }
                if sawThinking || !round.thinking.isEmpty {
                    emitEvent(.reasoningCompleted(id: thoughtID, text: round.thinking))
                }
            }
            throw StreamAttemptFailure(underlying: error, emittedOutput: sawText || sawThinking)
        }

        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }

        if sawText || !round.text.isEmpty {
            emitEvent(.messageCompleted(id: messageID, text: round.text))
        }
        if sawThinking || !round.thinking.isEmpty {
            emitEvent(.reasoningCompleted(id: thoughtID, text: round.thinking))
        }
        return round
    }

    // MARK: - Transcript & Usage Helpers

    private func resetSoftMaskCache() {
        cachedSoftMaskSignature = []
        cachedSoftMaskPreserved = []
    }

    private func resolveSoftMaskPreservedIndices(
        activeMessages: [AgentMessage],
        estimatedTokens: Int,
        contextWindow: Int,
        force: Bool
    ) async -> Set<Int> {
        guard let decisionConfig = decisionConfigProvider?() else {
            resetSoftMaskCache()
            return []
        }
        let willMask = force || (
            contextWindow > 0
                && Double(estimatedTokens) >= Double(contextWindow) * ContextCompactor.softMaskThresholdRatio
        )
        guard willMask else { return [] }

        let candidates = ContextCompactor.softMaskCandidates(in: activeMessages)
        guard candidates.count > Self.softMaskKeepCount else {
            return []
        }

        let signature = candidates.map(\.callID)
        let isSameEpoch = !cachedSoftMaskSignature.isEmpty
            && signature.count >= cachedSoftMaskSignature.count
            && Array(signature.prefix(cachedSoftMaskSignature.count)) == cachedSoftMaskSignature
        let growth = signature.count - cachedSoftMaskSignature.count
        guard !isSameEpoch || growth >= Self.softMaskRecomputeGrowthThreshold else {
            return cachedSoftMaskPreserved
        }

        let selected = await DecisionAssist.selectSoftMaskPreservedIndices(
            runtime: decisionConfig,
            goalContext: softMaskGoalContext(from: activeMessages),
            candidates: candidates,
            keepCount: Self.softMaskKeepCount
        )
        guard decisionConfigProvider?() != nil else {
            resetSoftMaskCache()
            return []
        }
        cachedSoftMaskSignature = signature
        cachedSoftMaskPreserved = selected ?? []
        return cachedSoftMaskPreserved
    }

    private func softMaskGoalContext(from activeMessages: [AgentMessage]) -> String {
        let userTexts = activeMessages
            .filter { $0.role == .user }
            .suffix(2)
            .map { $0.textContent.trimmed }
            .filter { !$0.isEmpty }
        if !userTexts.isEmpty {
            return userTexts.joined(separator: "\n\n")
        }
        return input.text.trimmed
    }

    private func appendSteering(_ note: String) async throws {
        let message = AgentMessage(
            id: UUID(),
            timestamp: .now,
            role: .steering,
            blocks: [.text(note)]
        )
        try await transcript.appendMessage(message)
    }

    private func buildAssistantMessage(from round: StreamedRound) -> AgentMessage? {
        var blocks: [AgentContentBlock] = []
        let signature = round.thinkingSignature.isEmpty ? nil : round.thinkingSignature
        if !round.thinking.isEmpty || signature != nil {
            blocks.append(.thinking(text: round.thinking, signature: signature, redactedData: nil))
        }
        for redacted in round.redactedThinking {
            blocks.append(.thinking(text: "", signature: nil, redactedData: redacted))
        }
        if !round.text.isEmpty {
            blocks.append(.text(round.text))
        }
        for call in round.toolCalls {
            blocks.append(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON))
        }
        guard !blocks.isEmpty else { return nil }
        return AgentMessage(
            id: UUID(),
            timestamp: .now,
            role: .assistant,
            blocks: blocks,
            origin: MessageOrigin(
                endpointID: endpoint.id,
                modelID: model.id,
                wireProtocol: endpoint.effectiveWireProtocol(for: model)
            ),
            usage: round.usage,
            stopReason: round.stopReason
        )
    }

    private func reportUsage(_ usage: WireUsage?, anchorMessageID: UUID?) {
        guard let usage else { return }
        if usage.inputTokens > 0 {
            lastKnownInputTokens = usage.inputTokens
            lastKnownAnchorID = anchorMessageID
        }
        let total = usage.totalTokens
        if total > 0 {
            emitEvent(.usage(ContextUsage(usedTokens: total, windowTokens: model.contextWindow)))
        }
        let hasSpend = total > 0 || usage.inputTokens > 0 || usage.outputTokens > 0
        guard hasSpend else { return }
        emitEvent(.tokenSpend(TokenSpend(
            provider: .tivanoCode,
            totalTokens: total,
            inputTokens: usage.inputTokens > 0 ? usage.inputTokens : nil,
            outputTokens: usage.outputTokens > 0 ? usage.outputTokens : nil,
            cachedInputTokens: usage.cachedInputTokens > 0 ? usage.cachedInputTokens : nil,
            model: fullModelID
        )))
    }

    private func isContextLengthExceeded(_ error: WireError) -> Bool {
        if case .contextLengthExceeded = error { return true }
        return false
    }

    private nonisolated static func isTransientTransportFailure(_ error: Error) -> Bool {
        if let wireError = error as? WireError, case .transport(let inner) = wireError {
            return RetryPolicy.isTransientURLError(inner)
        }
        return RetryPolicy.isTransientURLError(error)
    }

    private func terminalTransportMessage(_ error: Error) -> String {
        let reason = error.localizedDescription
        let attempts = Self.maxTransportRetries + 1
        let base = String(
            format: AppText.localized("%@ could not reach the network after %lld attempts. Check the connection, then try again."),
            endpoint.name,
            attempts
        )
        return reason.isEmpty ? base : "\(base) (\(reason))"
    }
}
