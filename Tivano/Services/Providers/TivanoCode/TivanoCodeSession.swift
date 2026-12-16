import Foundation

/// Native BYOK coding agent session for `ProviderKind.tivanoCode`.
///
/// Resolves the active `BYOKModelRef` per turn, persists canonical history in
/// `ThreadTranscriptStore`, adapts history across mid-thread model or endpoint
/// switches via `MessageTransformer`, and drives `AgentLoop` + `TivanoCodeTools`.
@MainActor
final class TivanoCodeSession: ProviderSession {
    var onEvent: ((ProviderEvent) -> Void)?

    let configuration: SessionConfiguration
    private let initialSessionID: String
    private let transcript: TivanoTranscriptState
    private var tools: TivanoCodeTools!
    private var guidance: ProjectGuidance

    private var sessionID: String?
    private var currentModelRef: String?
    private var runtimeMode: RuntimeMode
    private var interactionMode: InteractionMode
    private var interrupted = false
    private var isStopping = false
    private var sendTask: Task<Void, Error>?
    private var counter = 0

    init(configuration: SessionConfiguration) {
        self.configuration = configuration
        let resumeID = configuration.resumeID?.trimmed.nilIfEmpty
        let sid: String
        if let resumeID, !configuration.forkSession {
            sid = resumeID
        } else if let threadID = configuration.threadID {
            sid = "\(threadID.uuidString.lowercased())-\(UUID().uuidString.lowercased())"
        } else {
            sid = UUID().uuidString.lowercased()
        }
        self.initialSessionID = sid
        let store = ThreadTranscriptStore(
            sessionID: sid,
            isEphemeral: configuration.isEphemeral
        )
        self.transcript = TivanoTranscriptState(store: store)
        self.guidance = ProjectGuidance(workingDirectory: configuration.workingDirectory.path)
        self.runtimeMode = configuration.runtimeMode
        self.interactionMode = configuration.interactionMode
        self.currentModelRef = configuration.model
        self.tools = TivanoCodeTools(
            workingDirectory: configuration.workingDirectory.path,
            additionalDirectories: configuration.additionalDirectories,
            readOnlyFiles: configuration.readOnlyFiles,
            deniesShell: configuration.deniesShell,
            runtimeMode: configuration.runtimeMode,
            interactionMode: configuration.interactionMode,
            emitEvent: { [weak self] event in
                self?.onEvent?(event)
            },
            nextID: { [weak self] prefix in
                self?.nextID(prefix) ?? "\(prefix)-\(UUID().uuidString.prefix(8))"
            }
        )
    }

    var isRunning: Bool { sessionID != nil && !isStopping }

    // MARK: - ProviderSession Lifecycle

    func start() async throws -> String {
        let resolved = try resolveActiveModel(preferred: currentModelRef ?? configuration.model)
        let apiKey = resolveAPIKey(for: resolved.endpoint)
        try validateCredentials(for: resolved.endpoint, apiKey: apiKey)

        currentModelRef = resolved.ref.rawValue
        do {
            if !configuration.isEphemeral, configuration.forkSession,
               let sourceID = configuration.resumeID?.trimmed.nilIfEmpty {
                try ThreadTranscriptStore.copyIfPresent(fromSessionID: sourceID, toSessionID: initialSessionID)
            }
            try await transcript.load(fallbackTranscript: configuration.transcript)
        } catch {
            throw ProviderError.failed(String(
                format: AppText.localized("Could not access Tivano Code conversation history: %@"),
                error.localizedDescription
            ))
        }

        sessionID = initialSessionID
        interrupted = false
        isStopping = false
        return initialSessionID
    }

    func send(_ input: TurnInput) async throws {
        guard sendTask == nil, sessionID != nil, !isStopping else { throw ProviderError.notRunning }
        let task = Task {
            defer { self.sendTask = nil }
            try await self.performTurn(input)
        }
        sendTask = task
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func interrupt() async {
        interrupted = true
        sendTask?.cancel()
        tools.cancelPendingApprovals()
    }

    func resolveApproval(_ requestID: String, optionID: String) {
        tools.resolveApproval(requestID, optionID: optionID)
    }

    func answerQuestion(_ requestID: String, answers: [String: [String]]) {}

    func compact() async throws {
        guard sessionID != nil, !isStopping else { throw ProviderError.notRunning }
        let resolved = try resolveActiveModel(preferred: currentModelRef ?? configuration.model)
        let apiKey = resolveAPIKey(for: resolved.endpoint)
        try validateCredentials(for: resolved.endpoint, apiKey: apiKey)

        let activeMessages = transcript.activeMessages()
        let latestCompaction = transcript.latestCompaction
        let systemPrompt = buildSystemPrompt(endpoint: resolved.endpoint, model: resolved.spec)
        let estimatedTokens = ContextCompactor.estimateContextTokens(
            messages: activeMessages,
            systemPrompt: systemPrompt,
            latestCompaction: latestCompaction
        )

        guard let entry = try await ContextCompactor.compact(
            activeMessages: activeMessages,
            previousCompaction: latestCompaction,
            endpoint: resolved.endpoint,
            model: resolved.spec,
            apiKey: apiKey,
            estimatedTokens: estimatedTokens,
            sessionID: initialSessionID
        ) else {
            onEvent?(.notice(Notice(level: .info, message: AppText.localized("Nothing to compact yet."))))
            return
        }

        do {
            try await transcript.appendCompaction(entry)
        } catch {
            throw ProviderError.failed(String(
                format: AppText.localized("Could not save Tivano Code conversation history: %@"),
                error.localizedDescription
            ))
        }
        onEvent?(.notice(Notice(level: .info, message: AppText.localized("Context compacted."))))
    }

    func stop() {
        isStopping = true
        interrupted = true
        sendTask?.cancel()
        tools.cancelPendingApprovals()
        sessionID = nil
    }

    // MARK: - Turn Execution

    private func performTurn(_ input: TurnInput) async throws {
        guard !Task.isCancelled else {
            finishInterrupted()
            return
        }
        guard sessionID != nil, !isStopping else { throw ProviderError.notRunning }

        runtimeMode = input.runtimeMode
        interactionMode = input.interactionMode
        tools.runtimeMode = input.runtimeMode
        tools.interactionMode = input.interactionMode
        tools.resetTurnApprovals()
        interrupted = false

        let resolved: (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef)
        let apiKey: String
        do {
            resolved = try resolveActiveModel(preferred: input.model ?? currentModelRef ?? configuration.model)
            apiKey = resolveAPIKey(for: resolved.endpoint)
            try validateCredentials(for: resolved.endpoint, apiKey: apiKey)
        } catch {
            onEvent?(.turnCompleted(status: .failed, error: error.localizedDescription))
            return
        }

        currentModelRef = resolved.ref.rawValue

        var uploadedVideos: [(attachment: Attachment, file: GeminiUploadedFile)] = []
        let effectiveCompat = resolved.spec.compatOverride ?? resolved.endpoint.compat

        if !input.videos.isEmpty {
            guard GeminiNativeTransport.supportsNativeVideo(
                endpoint: resolved.endpoint,
                modelID: resolved.spec.id,
                supportsVision: resolved.spec.supportsVision
            ) else {
                let message = String(
                    format: AppText.localized("%@ (%@) does not support native video attachments."),
                    resolved.endpoint.name,
                    resolved.spec.name
                )
                onEvent?(.turnCompleted(status: .failed, error: message))
                return
            }

            do {
                for video in input.videos {
                    try Task.checkCancellation()
                    if interrupted || isStopping { throw CancellationError() }
                    let mimeType = video.mimeType.trimmed.nilIfEmpty ?? "video/mp4"
                    let uploaded = try await GeminiNativeTransport.uploadVideo(
                        at: video.url,
                        mimeType: mimeType,
                        displayName: video.name,
                        baseURL: resolved.endpoint.baseURL,
                        apiKey: apiKey,
                        compat: effectiveCompat
                    )
                    uploadedVideos.append((attachment: video, file: uploaded))
                }
            } catch is CancellationError {
                await cleanupUploadedVideos(
                    uploadedVideos.map(\.file.name),
                    baseURL: resolved.endpoint.baseURL,
                    apiKey: apiKey,
                    compat: effectiveCompat
                )
                finishInterrupted()
                return
            } catch {
                await cleanupUploadedVideos(
                    uploadedVideos.map(\.file.name),
                    baseURL: resolved.endpoint.baseURL,
                    apiKey: apiKey,
                    compat: effectiveCompat
                )
                if interrupted || isStopping || Task.isCancelled {
                    finishInterrupted()
                } else {
                    let message = BYOKCatalog.friendlyError(endpoint: resolved.endpoint, error: error)
                    onEvent?(.turnCompleted(status: .failed, error: message))
                }
                return
            }
        }

        let userMessage = await buildUserMessage(
            text: input.text,
            images: input.images,
            videos: uploadedVideos,
            supportsVision: resolved.spec.supportsVision
        )
        do {
            try await transcript.appendMessage(userMessage)
        } catch {
            await cleanupUploadedVideos(
                uploadedVideos.map(\.file.name),
                baseURL: resolved.endpoint.baseURL,
                apiKey: apiKey,
                compat: effectiveCompat
            )
            let message = String(
                format: AppText.localized("Could not save Tivano Code conversation history: %@"),
                error.localizedDescription
            )
            onEvent?(.turnCompleted(status: .failed, error: message))
            return
        }
        onEvent?(.turnStarted(providerTurnID: nil))

        let loop = AgentLoop(
            transcript: transcript,
            tools: tools,
            endpoint: resolved.endpoint,
            model: resolved.spec,
            apiKey: apiKey,
            fullModelID: resolved.ref.rawValue,
            configuration: configuration,
            input: input,
            sessionID: initialSessionID,
            usesGeminiNativeTransport: !uploadedVideos.isEmpty,
            decisionConfigProvider: configuration.decisionConfigProvider,
            systemPromptProvider: { [weak self] in
                guard let self else { return "" }
                return self.buildSystemPrompt(endpoint: resolved.endpoint, model: resolved.spec)
            },
            emitEvent: { [weak self] event in
                self?.onEvent?(event)
            },
            isCancelled: { [weak self] in
                guard let self else { return true }
                return self.interrupted || self.isStopping || Task.isCancelled
            },
            nextID: { [weak self] prefix in
                self?.nextID(prefix) ?? "\(prefix)-\(UUID().uuidString.prefix(8))"
            }
        )

        let outcome: AgentLoopOutcome
        do {
            outcome = try await loop.run()
        } catch is CancellationError {
            await cleanupUploadedVideos(
                uploadedVideos.map(\.file.name),
                baseURL: resolved.endpoint.baseURL,
                apiKey: apiKey,
                compat: effectiveCompat
            )
            finishInterrupted()
            return
        } catch let error as ProviderError {
            await cleanupUploadedVideos(
                uploadedVideos.map(\.file.name),
                baseURL: resolved.endpoint.baseURL,
                apiKey: apiKey,
                compat: effectiveCompat
            )
            onEvent?(.turnCompleted(status: .failed, error: error.localizedDescription))
            return
        } catch {
            await cleanupUploadedVideos(
                uploadedVideos.map(\.file.name),
                baseURL: resolved.endpoint.baseURL,
                apiKey: apiKey,
                compat: effectiveCompat
            )
            if interrupted || isStopping || Task.isCancelled {
                finishInterrupted()
            } else {
                let message = BYOKCatalog.friendlyError(endpoint: resolved.endpoint, error: error)
                onEvent?(.turnCompleted(status: .failed, error: message))
            }
            return
        }

        await cleanupUploadedVideos(
            uploadedVideos.map(\.file.name),
            baseURL: resolved.endpoint.baseURL,
            apiKey: apiKey,
            compat: effectiveCompat
        )

        if interrupted || isStopping || Task.isCancelled {
            finishInterrupted()
            return
        }

        if outcome.hitRoundCeiling {
            onEvent?(.notice(Notice(
                level: .warning,
                message: String(
                    format: AppText.localized("%@ paused after %lld rounds of tool calls in one turn. Say “continue” to pick up where it left off."),
                    resolved.endpoint.name,
                    AgentLoop.maxRoundsPerTurn
                )
            )))
            onEvent?(.turnCompleted(status: .interrupted, error: nil))
            return
        }

        if interactionMode == .plan, !outcome.finalText.trimmed.isEmpty {
            onEvent?(.planCompleted(id: nextID("plan"), markdown: outcome.finalText))
        }
        onEvent?(.turnCompleted(status: .completed, error: nil))
    }

    // MARK: - Helpers

    private var activeEndpoints: [BYOKEndpoint] {
        configuration.byokEndpoints.isEmpty ? BYOKCatalog.defaultEndpoints() : configuration.byokEndpoints
    }

    private func resolveActiveModel(preferred: String?) throws -> (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef) {
        let candidates = activeEndpoints
        let resolver: (BYOKEndpoint) -> String = { [weak self] endpoint in
            self?.resolveAPIKey(for: endpoint) ?? ""
        }
        let catalog = configuration.modelCatalog
        if let raw = preferred?.trimmed.nilIfEmpty, let parsed = BYOKModelRef.parse(raw) {
            guard let resolved = BYOKCatalog.resolveModel(ref: raw, endpoints: candidates, catalog: catalog, keyResolver: resolver) else {
                if let disabled = candidates.first(where: { $0.id == parsed.endpointID && !$0.isEnabled }) {
                    throw ProviderError.failed(String(
                        format: AppText.localized("%@ is turned off in Settings › Provider management › Tivano Code. Turn it back on or choose another model."),
                        disabled.name
                    ))
                }
                throw ProviderError.failed(String(
                    format: AppText.localized("Endpoint “%@” is no longer configured in Settings › Provider management › Tivano Code. Choose another model."),
                    parsed.endpointID
                ))
            }
            return resolved
        }
        guard let resolved = BYOKCatalog.resolveModel(ref: preferred, endpoints: candidates, catalog: catalog, keyResolver: resolver) else {
            throw ProviderError.notInstalled(.tivanoCode)
        }
        return resolved
    }

    func resolveAPIKey(for endpoint: BYOKEndpoint) -> String {
        if endpoint.auth == .none { return "" }
        if let resolver = configuration.byokKeyResolver {
            return resolver(endpoint).trimmed
        }
        switch endpoint.auth {
        case .none, .keychain:
            return ""
        case .env(let variable):
            return (configuration.environment[variable] ?? LoginEnvironment.current[variable] ?? "").trimmed
        }
    }

    /// Validates non-empty credentials ONLY when `endpoint.auth != .none` (so local
    /// endpoints like Ollama run cleanly without a key).
    private func validateCredentials(for endpoint: BYOKEndpoint, apiKey: String) throws {
        guard endpoint.auth != .none else { return }
        guard !apiKey.trimmed.isEmpty else {
            throw ProviderError.failed(String(
                format: AppText.localized("%@ needs an API key. Add one in Settings › Provider management › Tivano Code."),
                endpoint.name
            ))
        }
    }

    private func buildSystemPrompt(endpoint: BYOKEndpoint, model: ModelSpec) -> String {
        SystemPromptBuilder.build(
            configuration: configuration,
            endpoint: endpoint,
            model: model,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            mcpSummaryLine: tools.mcpSummaryLine(),
            guidanceBlock: guidance.systemPromptBlock()
        )
    }

    private func buildUserMessage(
        text: String,
        images: [Attachment],
        videos: [(attachment: Attachment, file: GeminiUploadedFile)],
        supportsVision: Bool
    ) async -> AgentMessage {
        var blocks: [AgentContentBlock] = [.text(text)]
        let usableImages = Array(images.filter(\.isImage).prefix(8))
        if !usableImages.isEmpty {
            if supportsVision {
                for (image, base64) in await Attachment.base64Images(usableImages) {
                    blocks.append(.image(mimeType: image.mimeType, base64: base64, name: image.name))
                }
            } else {
                let names = usableImages.map(\.name).joined(separator: ", ")
                blocks = [.text(text + "\n\n[Attached images (model cannot see them): \(names)]")]
            }
        }
        for entry in videos {
            blocks.append(.video(
                mimeType: entry.file.mimeType,
                fileURI: entry.file.uri,
                name: entry.attachment.name
            ))
        }
        return AgentMessage(id: UUID(), timestamp: .now, role: .user, blocks: blocks)
    }

    private func cleanupUploadedVideos(
        _ fileNames: [String],
        baseURL: String,
        apiKey: String,
        compat: WireCompat
    ) async {
        transcript.clearVideoFileURIs()
        guard !fileNames.isEmpty else { return }
        await Task.detached(priority: .utility) {
            for fileName in fileNames {
                await GeminiNativeTransport.deleteFile(
                    named: fileName,
                    baseURL: baseURL,
                    apiKey: apiKey,
                    compat: compat
                )
            }
        }.value
    }

    private func finishInterrupted() {
        tools.cancelPendingApprovals()
        onEvent?(.turnCompleted(status: .interrupted, error: nil))
    }

    private func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)-\(UUID().uuidString.prefix(8))"
    }
}
