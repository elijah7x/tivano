import Foundation

extension ThreadRuntime {
    func byokSignatureFingerprint(for thread: ChatThread, app: AppModel) -> Int? {
        guard thread.provider == .tivanoCode else { return nil }
        let endpoints = app.settings.byokEndpoints
        let catalog = app.providers.models(for: .tivanoCode)
        let resolver: (BYOKEndpoint) -> String = { app.settings.byokAPIKey(for: $0) }
        var hasher = Hasher()
        hasher.combine(endpoints)
        for endpoint in endpoints where endpoint.isEnabled {
            hasher.combine(endpoint.id)
            hasher.combine(resolver(endpoint))
        }
        if let resolved = BYOKCatalog.resolveModel(ref: thread.model, endpoints: endpoints, catalog: catalog, keyResolver: resolver) {
            hasher.combine(resolved.endpoint)
            hasher.combine(resolved.spec)
            hasher.combine(resolver(resolved.endpoint))
        } else {
            hasher.combine(thread.model)
        }
        return hasher.finalize()
    }

    func validateTivanoCodeReady(for thread: ChatThread, app: AppModel) throws {
        if thread.provider == .tivanoCode {
            let endpoints = app.settings.byokEndpoints
            guard app.providers.status(.tivanoCode).isInstalled
                || endpoints.contains(where: { BYOKCatalog.isUsable($0, keyResolver: { app.settings.byokAPIKey(for: $0) }) }) else {
                throw ProviderError.notInstalled(.tivanoCode)
            }
        } else {
            guard !app.settings.apiKey(for: thread.provider).isEmpty else {
                throw ProviderError.notInstalled(thread.provider)
            }
        }
    }

    func makeTivanoCodeConfiguration(
        for thread: ChatThread,
        app: AppModel,
        directory: String,
        hydra: HydraLaunch?,
        transcript: [TranscriptMessage],
        resumeID: String?,
        readOnlyFiles: [String] = [],
        appendSystemPrompt: String? = nil
    ) -> SessionConfiguration {
        let configuredEndpoints = app.settings.byokEndpoints
        let byokEndpoints = configuredEndpoints.isEmpty ? BYOKCatalog.defaultEndpoints() : configuredEndpoints
        let byokKeys = Dictionary(
            byokEndpoints.map { ($0.id, app.settings.byokAPIKey(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        let byokKeyResolver: @Sendable (BYOKEndpoint) -> String = { endpoint in
            byokKeys[endpoint.id] ?? ""
        }
        var configuration = SessionConfiguration(
            provider: thread.provider,
            executable: nil,
            workingDirectory: URL(fileURLWithPath: directory),
            environment: app.providers.environment(for: thread.provider),
            resumeID: resumeID,
            resumeAt: resumeID == nil ? nil : thread.providerResumeAt,
            model: thread.model,
            effort: thread.effort,
            fastMode: thread.fastMode,
            runtimeMode: thread.runtimeMode,
            interactionMode: thread.interactionMode,
            apiKey: nil,
            hydra: hydra,
            transcript: transcript,
            isHydraHead: thread.hydra?.kind == .tivano,
            modelCatalog: app.providers.models(for: .tivanoCode),
            appendSystemPrompt: appendSystemPrompt,
            readOnlyFiles: readOnlyFiles,
            threadID: thread.id,
            byokEndpoints: byokEndpoints,
            byokKeyResolver: byokKeyResolver
        )
        configuration.forkSession = resumeID != nil && thread.providerForkPending
        return configuration
    }

    func revertTivanoCodeSession(index: Int, turns: [TurnRecord], thread: ChatThread, app: AppModel, removed: [TurnRecord]) async throws {
        if index == 0 || thread.providerSessionID.map(TivanoCodeSession.isSessionID) != true {
            releaseSession(stop: true)
            TivanoCodeSession.deleteSessionFiles(threadIDs: [thread.id], sessionIDs: Set([thread.providerSessionID].compactMap { $0 }))
            app.updateThread(threadID) {
                $0.providerSessionID = nil
                $0.providerResumeAt = nil
                $0.providerForkPending = false
            }
            return
        }
        let firstWithIDIndex = removed.firstIndex(where: { $0.providerTurnID != nil })
        let hasTrackedIDsBefore = turns[..<index].contains(where: { $0.providerTurnID != nil })
        if let firstWithIDIndex,
           let targetID = removed[firstWithIDIndex].providerTurnID,
           firstWithIDIndex == 0
            || (hasTrackedIDsBefore && removed[..<firstWithIDIndex].allSatisfy({ $0.status == .failed })) {
            guard let tivanoCode = try await ensureSession(allowNewSession: false) as? TivanoCodeSession else {
                throw ProviderError.failed(Chrome.localized("The original Tivano Code conversation is unavailable."))
            }
            let keptID = try await tivanoCode.rollback(to: targetID)
            app.updateThread(threadID) {
                $0.providerSessionID = keptID
                $0.providerResumeAt = nil
                $0.providerForkPending = false
            }
            stopSession()
        } else if firstWithIDIndex == nil && removed.allSatisfy({ $0.status == .failed }) && hasTrackedIDsBefore {
            // Every removed turn failed before the runtime persisted a user entry; the active branch
            // still ends at the kept turns, so there is nothing to rewind on the provider side.
            stopSession()
        } else {
            guard let tivanoCode = try await ensureSession(allowNewSession: false) as? TivanoCodeSession else {
                throw ProviderError.failed(Chrome.localized("The original Tivano Code conversation is unavailable."))
            }
            let laterKnownID = firstWithIDIndex.flatMap { removed[$0].providerTurnID }
            let keptID = try await tivanoCode.rollback(
                removing: removed.map(userText(of:)),
                keptCount: index,
                beforeEntryID: laterKnownID
            )
            app.updateThread(threadID) {
                $0.providerSessionID = keptID
                $0.providerResumeAt = nil
                $0.providerForkPending = false
            }
            stopSession()
        }
    }
}
