import Foundation

/// Built-in BYOK endpoint presets, provider templates, model catalog builder,
/// endpoint validator, model reference resolver, and user-facing error formatter
/// for Tivano Code.
enum BYOKCatalog {
    static let defaultFallbackContextWindow = 128_000
    static let defaultFallbackMaxOutputTokens = 16_384

    // MARK: - (a) Built-in Endpoints & Templates

    /// Ready-to-use built-in presets for DeepSeek, Meta, and Z.ai.
    nonisolated static func defaultEndpoints(zaiRegion: ZaiRegion = .current) -> [BYOKEndpoint] {
        [
            deepSeekEndpoint(),
            metaEndpoint(),
            zaiEndpoint(region: zaiRegion),
        ]
    }

    /// Optional starter templates users can add in Settings › Tivano Code.
    nonisolated static func endpointTemplates() -> [BYOKEndpoint] {
        [
            anthropicTemplate(),
            openAITemplate(),
            openRouterTemplate(),
            geminiTemplate(),
            ollamaTemplate(),
        ]
    }

    nonisolated static func deepSeekEndpoint() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .deepseek
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "deepseek",
            name: "DeepSeek",
            presetKind: .deepseek,
            baseURL: "https://api.deepseek.com",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "DeepSeek API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "deepseek-v4-pro",
                    name: "V4 Pro",
                    detail: "Best reasoning and coding quality",
                    contextWindow: DeepSeekAPI.contextWindow,
                    maxOutputTokens: defaultFallbackMaxOutputTokens,
                    supportsVision: DeepSeekAPI.isVisionModel("deepseek-v4-pro"),
                    reasoningEfforts: DeepSeekAPI.deepseekEfforts,
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "deepseek-flash",
                    name: "V4.1 Flash",
                    detail: "Newest, fast, reads images",
                    contextWindow: DeepSeekAPI.contextWindow,
                    maxOutputTokens: defaultFallbackMaxOutputTokens,
                    supportsVision: DeepSeekAPI.isVisionModel("deepseek-flash"),
                    reasoningEfforts: DeepSeekAPI.deepseekEfforts,
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: true,
            autoDiscoverModels: true
        )
    }

    nonisolated static func metaEndpoint() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .openAIEncrypted
        return BYOKEndpoint(
            id: "meta",
            name: "Meta",
            presetKind: .meta,
            baseURL: "https://api.meta.ai/v1",
            wireProtocol: .openAIResponses,
            auth: .keychain(account: "Meta API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "muse-spark-1.3",
                    name: "Spark 1.3",
                    detail: "Latest Muse Spark · best agentic coding · 1M context",
                    contextWindow: MetaAPI.contextWindow,
                    maxOutputTokens: MetaAPI.maxOutputTokens,
                    supportsVision: MetaAPI.isVisionModel("muse-spark-1.3"),
                    reasoningEfforts: MetaAPI.efforts(for: "muse-spark-1.3"),
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "muse-spark-1.3-contributor",
                    name: "Spark 1.3 Contributor",
                    detail: "Cheaper 1.3 · Meta may train on your chats · no max effort",
                    contextWindow: MetaAPI.contextWindow,
                    maxOutputTokens: MetaAPI.maxOutputTokens,
                    supportsVision: MetaAPI.isVisionModel("muse-spark-1.3-contributor"),
                    reasoningEfforts: MetaAPI.efforts(for: "muse-spark-1.3-contributor"),
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "muse-wonder-1.0",
                    name: "Muse Wonder 1.0",
                    detail: "Muse Wonder · max effort default",
                    contextWindow: MetaAPI.contextWindow,
                    maxOutputTokens: MetaAPI.maxOutputTokens,
                    supportsVision: MetaAPI.isVisionModel("muse-wonder-1.0"),
                    reasoningEfforts: MetaAPI.efforts(for: "muse-wonder-1.0"),
                    defaultEffort: "max",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "muse-ember-1.0",
                    name: "Muse Ember 1.0",
                    detail: "Muse Ember · max effort default · 524,288 max output",
                    contextWindow: MetaAPI.contextWindow,
                    maxOutputTokens: 524_288,
                    supportsVision: MetaAPI.isVisionModel("muse-ember-1.0"),
                    reasoningEfforts: MetaAPI.efforts(for: "muse-ember-1.0"),
                    defaultEffort: "max",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: true,
            autoDiscoverModels: true
        )
    }

    nonisolated static func zaiEndpoint(region: ZaiRegion = .current) -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .zai
        compat.reasoningReplay = .reasoningContent
        compat.supportsToolStream = true
        return BYOKEndpoint(
            id: "zai",
            name: "Z.ai",
            presetKind: .zai,
            baseURL: "https://\(region.host)/api/coding/paas/v4",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Z.ai API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "glm-5.3",
                    name: "GLM-5.3",
                    detail: "Best reasoning and coding · 1M context",
                    contextWindow: ZaiAPI.contextWindow,
                    maxOutputTokens: ZaiAPI.maxOutputTokens,
                    supportsVision: ZaiAPI.isVisionModel("glm-5.3"),
                    reasoningEfforts: ZaiAPI.zaiEfforts,
                    defaultEffort: "max",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "glm-5.3-flash",
                    name: "GLM-5.3 Flash",
                    detail: "Fast, reads images · 1M context",
                    contextWindow: ZaiAPI.contextWindow,
                    maxOutputTokens: ZaiAPI.maxOutputTokens,
                    supportsVision: ZaiAPI.isVisionModel("glm-5.3-flash"),
                    reasoningEfforts: ZaiAPI.zaiEfforts,
                    defaultEffort: "max",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: true,
            autoDiscoverModels: true
        )
    }

    nonisolated static func anthropicTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.supportsPromptCache = true
        compat.thinkingFormat = .anthropic
        compat.reasoningReplay = .anthropicSignature
        return BYOKEndpoint(
            id: "anthropic",
            name: "Anthropic",
            presetKind: .anthropic,
            baseURL: "https://api.anthropic.com",
            wireProtocol: .anthropicMessages,
            auth: .keychain(account: "Anthropic API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "claude-sonnet-4-6",
                    name: "Claude Sonnet 4.6",
                    detail: "Balanced coding and reasoning · 200k context",
                    contextWindow: 200_000,
                    maxOutputTokens: 64_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high", "max"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "claude-opus-4-6",
                    name: "Claude Opus 4.6",
                    detail: "Deepest reasoning · 200k context",
                    contextWindow: 200_000,
                    maxOutputTokens: 64_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high", "max"],
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "claude-haiku-4-5",
                    name: "Claude Haiku 4.5",
                    detail: "Fast and lightweight · 200k context",
                    contextWindow: 200_000,
                    maxOutputTokens: 32_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func openAITemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.maxTokensField = .maxCompletionTokens
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .none
        return BYOKEndpoint(
            id: "openai",
            name: "OpenAI",
            presetKind: .openai,
            baseURL: "https://api.openai.com/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "OpenAI API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "gpt-5.4",
                    name: "GPT-5.4",
                    detail: "Flagship coding and reasoning",
                    contextWindow: 400_000,
                    maxOutputTokens: 128_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "gpt-5.4-mini",
                    name: "GPT-5.4 Mini",
                    detail: "Fast, lower-cost coding",
                    contextWindow: 400_000,
                    maxOutputTokens: 128_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func openRouterTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openRouterReasoning
        compat.reasoningReplay = .none
        return BYOKEndpoint(
            id: "openrouter",
            name: "OpenRouter",
            presetKind: .openrouter,
            baseURL: "https://openrouter.ai/api/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "OpenRouter API Key"),
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func geminiTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .none
        return BYOKEndpoint(
            id: "gemini",
            name: "Gemini",
            presetKind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Gemini API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "gemini-2.5-pro",
                    name: "Gemini 2.5 Pro",
                    detail: "1M context · multimodal coding",
                    contextWindow: 1_048_576,
                    maxOutputTokens: 65_536,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "gemini-2.5-flash",
                    name: "Gemini 2.5 Flash",
                    detail: "Fast · 1M context · multimodal",
                    contextWindow: 1_048_576,
                    maxOutputTokens: 65_536,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func ollamaTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .none
        compat.reasoningReplay = .none
        return BYOKEndpoint(
            id: "ollama",
            name: "Ollama",
            presetKind: .ollama,
            baseURL: "http://127.0.0.1:11434/v1",
            wireProtocol: .openAIChat,
            auth: .none,
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    /// Creates a starter custom endpoint for OpenAI Chat, Anthropic Messages, or OpenAI Responses.
    nonisolated static func customEndpoint(
        wireProtocol: WireProtocol,
        id: String? = nil,
        name: String? = nil,
        baseURL: String = ""
    ) -> BYOKEndpoint {
        let trimmedID = id?.trimmed ?? ""
        let slug = trimmedID.isEmpty ? "custom-\(UUID().uuidString.prefix(8).lowercased())" : trimmedID
        let trimmedName = name?.trimmed ?? ""
        var compat = WireCompat()
        let defaultName: String
        switch wireProtocol {
        case .anthropicMessages:
            compat.supportsPromptCache = true
            compat.thinkingFormat = .anthropic
            compat.reasoningReplay = .anthropicSignature
            defaultName = "Custom Anthropic"
        case .openAIChat:
            compat.thinkingFormat = .none
            compat.reasoningReplay = .none
            defaultName = "Custom OpenAI"
        case .openAIResponses:
            compat.thinkingFormat = .openAIReasoningEffort
            compat.reasoningReplay = .openAIEncrypted
            defaultName = "Custom OpenAI Responses"
        }
        return BYOKEndpoint(
            id: slug,
            name: trimmedName.isEmpty ? defaultName : trimmedName,
            presetKind: nil,
            baseURL: baseURL,
            wireProtocol: wireProtocol,
            auth: .keychain(account: "BYOK API Key (\(slug))"),
            compat: compat,
            models: [],
            isEnabled: true,
            autoDiscoverModels: true
        )
    }

    // MARK: - (b) Validation, Catalog Builder & Model Resolution

    enum EndpointValidation: Equatable, Sendable {
        case valid
        case rejected
        case failed
        case unverifiable
    }

    /// Validates an endpoint's credentials/reachability.
    static func validateEndpoint(_ endpoint: BYOKEndpoint, apiKey: String) async -> Bool {
        await checkEndpoint(endpoint, apiKey: apiKey) == .valid
    }

    /// Classifies an endpoint's credentials so transient network errors never drop configured models.
    static func checkEndpoint(_ endpoint: BYOKEndpoint, apiKey: String) async -> EndpointValidation {
        let key = apiKey.trimmed
        if endpoint.auth == .none && !endpoint.autoDiscoverModels {
            return .valid
        }
        if endpoint.auth != .none && key.isEmpty {
            return .rejected
        }
        switch endpoint.presetKind {
        case .deepseek:
            let result = await OpenAICompatibleAPI.checkCredentials(modelsURL: DeepSeekAPI.modelsURL, key: key)
            return result.valid ? .valid : (result.rejected ? .rejected : .unverifiable)
        case .meta:
            let result = await OpenAICompatibleAPI.checkCredentials(modelsURL: MetaAPI.modelsURL, key: key)
            return result.valid ? .valid : (result.rejected ? .rejected : .unverifiable)
        case .zai:
            let result = await OpenAICompatibleAPI.checkCredentials(modelsURL: ZaiAPI.modelsURL, key: key)
            return result.valid ? .valid : (result.rejected ? .rejected : .unverifiable)
        default:
            break
        }
        do {
            let transport = try WireTransports.transport(for: endpoint.wireProtocol)
            _ = try await transport.listModels(
                baseURL: endpoint.baseURL,
                apiKey: key,
                compat: endpoint.compat
            )
            return .valid
        } catch let wireError as WireError {
            switch wireError {
            case .authFailed:
                return .rejected
            case .transport:
                return .unverifiable
            case .httpError(let statusCode, _):
                if statusCode == 401 || statusCode == 403 { return .rejected }
                if statusCode == 400 || statusCode == 404 { return .failed }
                if statusCode == 405 || (500...599).contains(statusCode) { return .unverifiable }
                return .valid
            case .rateLimited, .overloaded, .contextLengthExceeded:
                return .valid
            }
        } catch {
            return .unverifiable
        }
    }

    /// True when an endpoint is enabled and either requires no authentication or has a non-empty credential.
    nonisolated static func isUsable(_ endpoint: BYOKEndpoint, keyResolver: (BYOKEndpoint) -> String) -> Bool {
        guard endpoint.isEnabled else { return false }
        if endpoint.auth == .none { return true }
        return !keyResolver(endpoint).trimmed.isEmpty
    }

    /// Converts enabled usable endpoints (plus any live-discovered models) into `[ModelOption]`
    /// with composite IDs `"\(endpoint.id)/\(spec.id)"` and full BYOK metadata.
    nonisolated static func buildCatalog(
        endpoints: [BYOKEndpoint],
        keyResolver: (BYOKEndpoint) -> String,
        discoveredByEndpoint: [String: [DiscoveredWireModel]] = [:]
    ) -> [ModelOption] {
        var result: [ModelOption] = []
        var assignedGlobalDefault = false

        for endpoint in endpoints where isUsable(endpoint, keyResolver: keyResolver) {
            let discovered = discoveredByEndpoint[endpoint.id] ?? []
            let specs = mergedSpecs(for: endpoint, discovered: discovered)
            var options = specs.compactMap { option(for: $0, in: endpoint) }

            if endpoint.presetKind == .zai {
                options = sortZaiOptions(options, endpointID: endpoint.id)
            }

            for index in options.indices {
                if options[index].isDefault {
                    if assignedGlobalDefault {
                        options[index].isDefault = false
                    } else {
                        assignedGlobalDefault = true
                    }
                }
            }
            result.append(contentsOf: options)
        }

        if !assignedGlobalDefault, !result.isEmpty {
            result[0].isDefault = true
        }
        return result
    }

    /// Queries live model lists in parallel for enabled usable endpoints with
    /// `autoDiscoverModels == true`, falling back to configured `endpoint.models`
    /// whenever discovery is disabled, fails, or returns empty.
    static func discoverAndBuildCatalog(
        endpoints: [BYOKEndpoint],
        keyResolver: @escaping @Sendable (BYOKEndpoint) -> String
    ) async -> [ModelOption] {
        let discoverable = endpoints.filter { $0.autoDiscoverModels && isUsable($0, keyResolver: keyResolver) }
        let discovered: [String: [DiscoveredWireModel]] = await withTaskGroup(
            of: (String, [DiscoveredWireModel]).self
        ) { group in
            for endpoint in discoverable {
                let key = endpoint.auth == .none ? "" : keyResolver(endpoint).trimmed
                group.addTask {
                    let models = (try? await discoverModels(for: endpoint, apiKey: key)) ?? []
                    return (endpoint.id, models)
                }
            }
            var collected: [String: [DiscoveredWireModel]] = [:]
            for await (endpointID, models) in group {
                if !models.isEmpty {
                    collected[endpointID] = models
                }
            }
            return collected
        }
        return buildCatalog(endpoints: endpoints, keyResolver: keyResolver, discoveredByEndpoint: discovered)
    }

    /// Discovers live models for one endpoint, reusing `ZaiAPI.listModels` for the built-in
    /// Z.ai preset and `WireTransports` for every other endpoint.
    static func discoverModels(for endpoint: BYOKEndpoint, apiKey: String) async throws -> [DiscoveredWireModel] {
        if endpoint.presetKind == .zai {
            let zaiOptions = try await ZaiAPI.listModels(apiKey: apiKey)
            return zaiOptions.map { option in
                DiscoveredWireModel(
                    id: option.id,
                    displayName: option.name,
                    contextWindow: ZaiAPI.contextWindow
                )
            }
        }
        let transport = try WireTransports.transport(for: endpoint.wireProtocol)
        return try await transport.listModels(
            baseURL: endpoint.baseURL,
            apiKey: apiKey,
            compat: endpoint.compat
        )
    }

    /// Resolves a model reference (`"endpoint/model"` or a legacy bare model ID) against
    /// the configured endpoints, falling back to the first enabled usable endpoint's default model.
    nonisolated static func resolveModel(
        ref rawRef: String?,
        endpoints: [BYOKEndpoint],
        catalog: [ModelOption] = [],
        keyResolver: (BYOKEndpoint) -> String
    ) -> (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef)? {
        let trimmedRef = rawRef?.trimmed ?? ""

        if !trimmedRef.isEmpty {
            // 1. Composite "endpointID/modelID" reference: never fall through to another endpoint
            // when the explicitly selected endpoint is disabled or removed.
            if let parsed = BYOKModelRef.parse(trimmedRef) {
                guard let endpoint = endpoints.first(where: { $0.id == parsed.endpointID && $0.isEnabled }) else {
                    return nil
                }
                let spec = resolvedSpec(modelID: parsed.modelID, in: endpoint, catalog: catalog)
                return (endpoint, spec, BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
            }

            // 2. Legacy bare model ID (e.g. "deepseek-v4-pro", "muse-spark-1.3", "glm-5.3").
            for endpoint in endpoints where endpoint.isEnabled {
                if endpoint.models.contains(where: { $0.id == trimmedRef }) {
                    let spec = resolvedSpec(modelID: trimmedRef, in: endpoint, catalog: catalog)
                    return (endpoint, spec, BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
                }
            }
            for endpoint in endpoints where endpoint.isEnabled {
                switch endpoint.presetKind {
                case .deepseek where DeepSeekAPI.option(for: trimmedRef) != nil && trimmedRef.hasPrefix("deepseek"):
                    let spec = resolvedSpec(modelID: trimmedRef, in: endpoint, catalog: catalog)
                    return (endpoint, spec, BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
                case .meta where MetaAPI.option(for: trimmedRef) != nil:
                    let spec = resolvedSpec(modelID: trimmedRef, in: endpoint, catalog: catalog)
                    return (endpoint, spec, BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
                case .zai where ZaiAPI.glmVersion(trimmedRef) != nil:
                    let spec = resolvedSpec(modelID: trimmedRef, in: endpoint, catalog: catalog)
                    return (endpoint, spec, BYOKModelRef(endpointID: endpoint.id, modelID: spec.id))
                default:
                    continue
                }
            }
        }

        // 3. Fallback: first enabled usable endpoint's default model (including catalog-discovered models).
        for usable in endpoints where isUsable(usable, keyResolver: keyResolver) {
            if let spec = defaultSpec(in: usable) {
                return (usable, resolvedSpec(modelID: spec.id, in: usable, catalog: catalog), BYOKModelRef(endpointID: usable.id, modelID: spec.id))
            }
            let prefix = "\(usable.id)/"
            if let catDefault = catalog.first(where: { $0.id.hasPrefix(prefix) && $0.isDefault }) ?? catalog.first(where: { $0.id.hasPrefix(prefix) }) {
                let rawID = String(catDefault.id.dropFirst(prefix.count))
                let spec = resolvedSpec(modelID: rawID, in: usable, catalog: catalog)
                return (usable, spec, BYOKModelRef(endpointID: usable.id, modelID: spec.id))
            }
        }

        // 4. Last resort: first enabled endpoint with a model (so key validation produces a helpful error).
        if let enabled = endpoints.first(where: { $0.isEnabled && !$0.models.isEmpty }),
           let spec = defaultSpec(in: enabled) {
            return (enabled, resolvedSpec(modelID: spec.id, in: enabled, catalog: catalog), BYOKModelRef(endpointID: enabled.id, modelID: spec.id))
        }
        return nil
    }

    private nonisolated static func defaultSpec(in endpoint: BYOKEndpoint) -> ModelSpec? {
        if endpoint.presetKind == .zai {
            let bestPlain = endpoint.models
                .compactMap { spec -> (spec: ModelSpec, major: Int, minor: Int)? in
                    guard let version = ZaiAPI.glmVersion(spec.id), version.suffix.isEmpty else { return nil }
                    return (spec, version.major, version.minor)
                }
                .max { ($0.major, $0.minor) < ($1.major, $1.minor) }?
                .spec
            if let bestPlain { return bestPlain }
        }
        return endpoint.models.first(where: \.isDefault) ?? endpoint.models.first
    }

    private nonisolated static func mergedSpecs(
        for endpoint: BYOKEndpoint,
        discovered: [DiscoveredWireModel]
    ) -> [ModelSpec] {
        var byID: [String: ModelSpec] = [:]
        var order: [String] = []

        func upsert(_ spec: ModelSpec) {
            if byID[spec.id] == nil {
                order.append(spec.id)
            }
            byID[spec.id] = spec
        }

        if discovered.isEmpty {
            for spec in endpoint.models {
                upsert(spec)
            }
        } else {
            for item in discovered {
                if let spec = specFromDiscovered(item, in: endpoint) {
                    upsert(spec)
                }
            }
            for spec in endpoint.models where spec.isCustom {
                upsert(spec)
            }
            if order.isEmpty {
                for spec in endpoint.models {
                    upsert(spec)
                }
            }
        }

        return order.compactMap { byID[$0] }
    }

    nonisolated static func specFromDiscovered(
        _ item: DiscoveredWireModel,
        in endpoint: BYOKEndpoint
    ) -> ModelSpec? {
        let existing = endpoint.models.first { $0.id == item.id }
        switch endpoint.presetKind {
        case .deepseek:
            guard let mapped = DeepSeekAPI.option(for: item.id) else { return nil }
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? DeepSeekAPI.contextWindow,
                maxOutputTokens: existing?.maxOutputTokens ?? defaultFallbackMaxOutputTokens,
                supportsVision: DeepSeekAPI.isVisionModel(item.id),
                reasoningEfforts: mapped.efforts,
                defaultEffort: mapped.defaultEffort,
                isDefault: mapped.isDefault,
                isCustom: false,
                compatOverride: existing?.compatOverride
            )
        case .meta:
            guard let mapped = MetaAPI.option(for: item.id) else { return nil }
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? MetaAPI.contextWindow,
                maxOutputTokens: existing?.maxOutputTokens ?? MetaAPI.maxOutputTokens,
                supportsVision: MetaAPI.isVisionModel(item.id),
                reasoningEfforts: MetaAPI.efforts(for: item.id),
                defaultEffort: mapped.defaultEffort,
                isDefault: mapped.isDefault,
                isCustom: false,
                compatOverride: existing?.compatOverride
            )
        case .zai:
            guard let mapped = ZaiAPI.option(for: item.id) else { return nil }
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? ZaiAPI.contextWindow,
                maxOutputTokens: existing?.maxOutputTokens ?? ZaiAPI.maxOutputTokens,
                supportsVision: ZaiAPI.isVisionModel(item.id),
                reasoningEfforts: mapped.efforts,
                defaultEffort: mapped.defaultEffort,
                isDefault: mapped.isDefault,
                isCustom: false,
                compatOverride: existing?.compatOverride
            )
        case .gemini:
            let strippedID = item.id.lowercased().hasPrefix("models/")
                ? String(item.id.dropFirst("models/".count))
                : item.id
            let matchedExisting = existing ?? endpoint.models.first { $0.id == strippedID }
            let trimmedDisplayName = item.displayName?.trimmed ?? ""
            let resolvedName = matchedExisting?.name ?? (trimmedDisplayName.isEmpty ? strippedID : trimmedDisplayName)
            return ModelSpec(
                id: item.id,
                name: resolvedName,
                detail: matchedExisting?.detail,
                contextWindow: item.contextWindow ?? matchedExisting?.contextWindow ?? 1_048_576,
                maxOutputTokens: matchedExisting?.maxOutputTokens ?? 65_536,
                supportsVision: matchedExisting?.supportsVision ?? GeminiNativeTransport.isMultimodalGeminiModel(item.id),
                reasoningEfforts: matchedExisting?.reasoningEfforts ?? [],
                defaultEffort: matchedExisting?.defaultEffort,
                isDefault: matchedExisting?.isDefault ?? false,
                isCustom: matchedExisting?.isCustom ?? false,
                compatOverride: matchedExisting?.compatOverride
            )
        default:
            let trimmedDisplayName = item.displayName?.trimmed ?? ""
            let resolvedName = existing?.name ?? (trimmedDisplayName.isEmpty ? item.id : trimmedDisplayName)
            return ModelSpec(
                id: item.id,
                name: resolvedName,
                detail: existing?.detail,
                contextWindow: item.contextWindow ?? existing?.contextWindow ?? defaultFallbackContextWindow,
                maxOutputTokens: existing?.maxOutputTokens ?? defaultFallbackMaxOutputTokens,
                supportsVision: existing?.supportsVision ?? false,
                reasoningEfforts: existing?.reasoningEfforts ?? [],
                defaultEffort: existing?.defaultEffort,
                isDefault: existing?.isDefault ?? false,
                isCustom: existing?.isCustom ?? false,
                compatOverride: existing?.compatOverride
            )
        }
    }

    private nonisolated static func resolvedSpec(
        modelID: String,
        in endpoint: BYOKEndpoint,
        catalog: [ModelOption] = []
    ) -> ModelSpec {
        let compositeID = "\(endpoint.id)/\(modelID)"
        let catalogMatch = catalog.first { $0.id == compositeID || $0.variants.contains(where: { $0.id == compositeID }) }

        if var configured = endpoint.models.first(where: { $0.id == modelID }) {
            if !configured.isCustom, let liveWindow = catalogMatch?.contextWindow, liveWindow > 0 {
                configured.contextWindow = liveWindow
            }
            return configured
        }

        let discovered = DiscoveredWireModel(
            id: modelID,
            displayName: catalogMatch?.name,
            contextWindow: catalogMatch?.contextWindow
        )
        switch endpoint.presetKind {
        case .deepseek, .meta, .zai:
            if let presetSpec = specFromDiscovered(discovered, in: endpoint) {
                return presetSpec
            }
        default:
            break
        }
        if let catalogMatch {
            return ModelSpec(
                id: modelID,
                name: catalogMatch.name,
                detail: catalogMatch.detail,
                contextWindow: catalogMatch.contextWindow ?? defaultFallbackContextWindow,
                maxOutputTokens: catalogMatch.maxOutputTokens ?? defaultFallbackMaxOutputTokens,
                supportsVision: catalogMatch.supportsVision ?? false,
                reasoningEfforts: catalogMatch.efforts,
                defaultEffort: catalogMatch.defaultEffort,
                isDefault: catalogMatch.isDefault,
                isCustom: catalogMatch.isCustom
            )
        }
        if let presetSpec = specFromDiscovered(discovered, in: endpoint) {
            return presetSpec
        }
        return ModelSpec(
            id: modelID,
            name: modelID,
            detail: nil,
            contextWindow: defaultFallbackContextWindow,
            maxOutputTokens: defaultFallbackMaxOutputTokens,
            supportsVision: false,
            reasoningEfforts: [],
            defaultEffort: nil,
            isDefault: false,
            isCustom: true,
            compatOverride: nil
        )
    }

    private nonisolated static func option(for spec: ModelSpec, in endpoint: BYOKEndpoint) -> ModelOption? {
        var base: ModelOption
        if !spec.isCustom {
            switch endpoint.presetKind {
            case .deepseek:
                guard let mapped = DeepSeekAPI.option(for: spec.id) else { return nil }
                base = mapped
            case .meta:
                guard let mapped = MetaAPI.option(for: spec.id) else { return nil }
                base = mapped
                base.efforts = MetaAPI.efforts(for: spec.id)
            case .zai:
                guard let mapped = ZaiAPI.option(for: spec.id) else { return nil }
                base = mapped
            default:
                base = ModelOption(
                    id: spec.id,
                    name: spec.name,
                    detail: spec.detail,
                    efforts: spec.reasoningEfforts,
                    defaultEffort: spec.defaultEffort,
                    isDefault: spec.isDefault
                )
            }
        } else {
            base = ModelOption(
                id: spec.id,
                name: spec.name,
                detail: spec.detail,
                efforts: spec.reasoningEfforts,
                defaultEffort: spec.defaultEffort,
                isDefault: spec.isDefault
            )
        }

        base.id = "\(endpoint.id)/\(spec.id)"
        base.group = endpoint.name
        base.contextWindow = spec.contextWindow
        base.maxOutputTokens = spec.maxOutputTokens
        base.supportsVision = spec.supportsVision
        base.isCustom = spec.isCustom
        return base
    }

    private nonisolated static func sortZaiOptions(_ options: [ModelOption], endpointID: String) -> [ModelOption] {
        let prefix = "\(endpointID)/"
        func rawID(_ option: ModelOption) -> String {
            option.id.hasPrefix(prefix) ? String(option.id.dropFirst(prefix.count)) : option.id
        }
        let bestIndex = options.indices
            .compactMap { index -> (index: Int, major: Int, minor: Int)? in
                guard let version = ZaiAPI.glmVersion(rawID(options[index])), version.suffix.isEmpty else { return nil }
                return (index, version.major, version.minor)
            }
            .max { ($0.major, $0.minor) < ($1.major, $1.minor) }?
            .index
        var marked = options.enumerated().map { index, option in
            var copy = option
            copy.isDefault = (index == bestIndex)
            return copy
        }
        marked.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            switch (ZaiAPI.glmVersion(rawID(lhs)), ZaiAPI.glmVersion(rawID(rhs))) {
            case let (l?, r?):
                if (l.major, l.minor) != (r.major, r.minor) {
                    return (l.major, l.minor) > (r.major, r.minor)
                }
                if l.suffix.isEmpty != r.suffix.isEmpty { return l.suffix.isEmpty }
                return lhs.id < rhs.id
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.id < rhs.id
            }
        }
        return marked
    }

    // MARK: - (c) Friendly Error Formatter

    nonisolated static func friendlyError(endpoint: BYOKEndpoint, error: Error) -> String {
        if let providerError = error as? ProviderError {
            return providerError.localizedDescription
        }
        if let wireError = error as? WireError {
            switch wireError {
            case .contextLengthExceeded:
                return AppText.localized("The conversation no longer fits the model's context window. Start a new thread or compact first.")
            case .authFailed(let statusCode, let message):
                return friendlyError(endpoint: endpoint, message: message, statusCode: statusCode, businessCode: nil)
            case .rateLimited(_, let statusCode, let rawBody):
                let summary = WireErrorClassifier.extractMessage(from: rawBody)
                let code = extractBusinessCode(from: rawBody)
                return friendlyError(endpoint: endpoint, message: summary.isEmpty ? rawBody : summary, statusCode: statusCode, businessCode: code)
            case .overloaded(_, let statusCode, let rawBody):
                let summary = WireErrorClassifier.extractMessage(from: rawBody)
                let code = extractBusinessCode(from: rawBody)
                return friendlyError(endpoint: endpoint, message: summary.isEmpty ? rawBody : summary, statusCode: statusCode, businessCode: code)
            case .httpError(let statusCode, let rawBody):
                let summary = WireErrorClassifier.extractMessage(from: rawBody)
                let code = extractBusinessCode(from: rawBody)
                return friendlyError(endpoint: endpoint, message: summary.isEmpty ? rawBody : summary, statusCode: statusCode, businessCode: code)
            case .transport(let inner):
                return friendlyError(endpoint: endpoint, message: inner.localizedDescription, statusCode: 0, businessCode: nil)
            }
        }
        return friendlyError(endpoint: endpoint, message: error.localizedDescription, statusCode: 0, businessCode: nil)
    }

    /// Formats HTTP 401/402/403/429/5xx errors and Z.ai business codes
    /// (1113, 1302, 1305, 1308-1311, 1316-1321) into clear, actionable guidance.
    nonisolated static func friendlyError(
        endpoint: BYOKEndpoint,
        message: String,
        statusCode: Int,
        businessCode: Int? = nil
    ) -> String {
        let lower = message.lowercased()

        // Context-length refusals come first because their bodies often also contain "limit".
        if (lower.contains("context") && (lower.contains("length") || lower.contains("window") || lower.contains("token")))
            || lower.contains("prompt too long")
            || lower.contains("maximum context") {
            return AppText.localized("The conversation no longer fits the model's context window. Start a new thread or compact first.")
        }

        // Z.ai business codes (often returned inside HTTP 429 or 400/401 payloads).
        if endpoint.presetKind == .zai || businessCode != nil {
            if let zaiMessage = zaiFriendlyError(message: message, lower: lower, statusCode: statusCode, businessCode: businessCode) {
                return zaiMessage
            }
        }

        // Preset-specific hints for DeepSeek and Meta.
        if endpoint.presetKind == .deepseek {
            if lower.contains("balance") || lower.contains("insufficient") {
                return AppText.localized("DeepSeek has no balance left. Top up at platform.deepseek.com, then try again.")
            }
            if lower.contains("model") && lower.contains("not exist") {
                return AppText.localized("DeepSeek no longer offers that model. Pick V4 Pro or V4.1 Flash in the model picker.")
            }
        }
        if endpoint.presetKind == .meta {
            if lower.contains("reasoning_effort") && lower.contains("none") {
                return AppText.localized("Muse Spark always reasons; \"none\" is rejected. Pick Minimal or higher in the model picker.")
            }
            if statusCode == 404 || lower.contains("model_not_found") || (lower.contains("model") && lower.contains("not exist")) {
                return AppText.localized("Meta no longer offers that model. Pick Muse Spark 1.3 in the model picker.")
            }
            if lower.contains("balance") || lower.contains("insufficient") || lower.contains("quota") || lower.contains("billing") {
                return AppText.localized("Meta reported a billing/quota problem. Check your Model API balance at dev.meta.ai, then try again.")
            }
        }

        // Standard HTTP status mappings.
        switch statusCode {
        case 401:
            return String(
                format: AppText.localized("%@ rejected the API key. Check it in Settings › Provider management › Tivano Code."),
                endpoint.name
            )
        case 402:
            return String(
                format: AppText.localized("%@ reported insufficient balance or billing required (HTTP 402). Check your account credits and try again."),
                endpoint.name
            )
        case 403:
            return String(
                format: AppText.localized("%@ denied access to this request or model (HTTP 403). Check your key permissions and plan tier."),
                endpoint.name
            )
        case 429:
            return String(
                format: AppText.localized("%@ is rate-limited right now. Wait a moment and try again."),
                endpoint.name
            )
        case 504:
            return String(
                format: AppText.localized("%@ timed out before finishing (HTTP 504). Try again in a moment."),
                endpoint.name
            )
        case 502, 503, 529:
            return String(
                format: AppText.localized("%@ is temporarily overloaded or unavailable (HTTP %lld). Try again in a moment."),
                endpoint.name,
                statusCode
            )
        case 500...599:
            return String(
                format: AppText.localized("%@ returned a server error (HTTP %lld). Try again in a moment."),
                endpoint.name,
                statusCode
            )
        default:
            break
        }

        if (lower.contains("invalid") && lower.contains("key"))
            || lower.contains("invalid_api_key")
            || lower.contains("authentication_error") {
            return String(
                format: AppText.localized("%@ rejected the API key. Check it in Settings › Provider management › Tivano Code."),
                endpoint.name
            )
        }
        if lower.contains("rate limit") || lower.contains("rate_limit_exceeded") || lower.contains("too many requests") {
            return String(
                format: AppText.localized("%@ is rate-limited right now. Wait a moment and try again."),
                endpoint.name
            )
        }
        return message.isEmpty
            ? String(format: AppText.localized("%@ stopped before finishing."), endpoint.name)
            : message
    }

    private nonisolated static func extractBusinessCode(from rawBody: String) -> Int? {
        if let json = JSONValue.parse(rawBody) {
            if let code = json["error"]?["code"]?.int ?? json["code"]?.int {
                return code
            }
            if let codeText = json["error"]?["code"]?.string ?? json["code"]?.string,
               let parsed = Int(codeText) {
                return parsed
            }
        }
        return detectedZaiBusinessCode(in: rawBody.lowercased())
    }

    private nonisolated static func zaiFriendlyError(
        message: String,
        lower: String,
        statusCode: Int,
        businessCode: Int?
    ) -> String? {
        let code = businessCode ?? detectedZaiBusinessCode(in: lower)

        if code == 1113 || lower.contains("insufficient balance") || lower.contains("no resource package") {
            return AppText.localized("This Z.ai key has no active GLM Coding Plan. The plan may have expired. Check your plan and key type at z.ai/subscribe; a Standard API key will not work here. This endpoint does not fall back to pay-as-you-go.")
        }
        if code == 1311 || lower.contains("does not yet include access") {
            return String(
                format: AppText.localized("Your Z.ai Coding Plan does not include %@. Pick another GLM model, or move up a plan tier."),
                planRefusedModel(in: message)
            )
        }
        if code == 1302 || lower.contains("rate limit reached") || lower.contains("too many requests") {
            return AppText.localized("Z.ai is throttling requests right now - its plans cap how many run at once. Wait a moment and send again; fewer at a time get through.")
        }
        if code == 1305 || lower.contains("temporarily overloaded") {
            return AppText.localized("Z.ai is overloaded right now, which says nothing about your plan. Send the message again in a moment.")
        }
        if code == 1309 || lower.contains("package has expired") {
            return AppText.localized("Your GLM Coding Plan has expired. Renew it at z.ai/subscribe, then try again. This endpoint does not fall back to pay-as-you-go; a Standard API key cannot substitute for a GLM Coding Plan key.")
        }
        if code == 1308 || code == 1310 || (code.map { (1316...1321).contains($0) } ?? false)
            || lower.contains("usage limit") || lower.contains("limit exhausted") || lower.contains("extra usage") {
            return AppText.localized("Your GLM Coding Plan usage limit is reached for this window. It refreshes on its own; the usage ring shows when. Details at z.ai/manage-apikey/subscription.")
        }
        if code == 1313 || lower.contains("fair usage") {
            return AppText.localized("Z.ai has paused this account's requests under its Fair Usage Policy. It lifts on its own; details at z.ai/devpack/usage-policy.")
        }
        if code == 1314 || code == 1315 || lower.contains("enterprise") {
            return AppText.localized("This Z.ai key belongs to an enterprise coding package. Use the personal Coding Plan key from z.ai/manage-apikey/subscription.")
        }
        if code == 1211 || lower.contains("unknown model") || (lower.contains("model") && lower.contains("not exist")) {
            return AppText.localized("Z.ai does not offer that model. Pick another GLM model in the model picker.")
        }
        if statusCode == 401 || lower.contains("token expired") || lower.contains("incorrect") || lower.contains("authentication") {
            return AppText.localized("Z.ai rejected the API key. Check your GLM Coding Plan key in Settings › Provider management › Tivano Code. Your plan may have expired; a Standard API key will not work here.")
        }
        return nil
    }

    private nonisolated static func detectedZaiBusinessCode(in lower: String) -> Int? {
        let knownCodes = [1113, 1211, 1302, 1305, 1308, 1309, 1310, 1311, 1313, 1314, 1315, 1316, 1317, 1318, 1319, 1320, 1321]
        for code in knownCodes {
            if containsWordBoundedCode("\(code)", in: lower) { return code }
        }
        return nil
    }

    private nonisolated static func containsWordBoundedCode(_ code: String, in text: String) -> Bool {
        func isASCIIWordCharacter(_ character: Character) -> Bool {
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == "_"
        }

        var searchStart = text.startIndex
        while let range = text.range(of: code, range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                beforeOK = !isASCIIWordCharacter(text[text.index(before: range.lowerBound)])
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                afterOK = !isASCIIWordCharacter(text[range.upperBound])
            }
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private nonisolated static func planRefusedModel(in message: String) -> String {
        guard let range = message.range(of: "access to ", options: .caseInsensitive) else {
            return AppText.localized("that model")
        }
        let named = message[range.upperBound...].trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".`\"'"))
        )
        return named.isEmpty ? AppText.localized("that model") : named
    }
}
