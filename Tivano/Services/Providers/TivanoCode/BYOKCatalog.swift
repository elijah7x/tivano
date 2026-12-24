import Foundation

struct BYOKPresetRegionOption: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let baseURL: String
}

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

    /// Official model provider starter templates users can add in Settings › Tivano Code.
    nonisolated static func modelProviderTemplates() -> [BYOKEndpoint] {
        [
            anthropicTemplate(),
            openAITemplate(),
            geminiTemplate(),
            xaiTemplate(),
            deepSeekTemplate(),
            metaTemplate(),
            zaiStandardTemplate(),
            moonshotTemplate(),
            kimiCodeTemplate(),
            minimaxTemplate(),
            qwenTemplate(),
            qwenCodingTemplate(),
        ]
    }

    /// Third-party gateway, subscription, and local-runtime starter templates.
    nonisolated static func thirdPartyTemplates() -> [BYOKEndpoint] {
        [
            opencodeGoTemplate(),
            opencodeZenTemplate(),
            commandCodeTemplate(),
            ollamaCloudTemplate(),
            openRouterTemplate(),
            ollamaTemplate(),
        ]
    }

    /// Optional starter templates users can add in Settings › Tivano Code.
    nonisolated static func endpointTemplates() -> [BYOKEndpoint] {
        modelProviderTemplates() + thirdPartyTemplates()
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
                    maxOutputTokens: DeepSeekAPI.maxOutputTokens,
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
                    maxOutputTokens: DeepSeekAPI.maxOutputTokens,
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
                    reasoningEfforts: ["low", "medium", "high", "xhigh"],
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
        compat.reasoningReplay = .reasoning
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
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoning
        return BYOKEndpoint(
            id: "ollama",
            name: "Ollama (Local)",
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

    nonisolated static func deepSeekTemplate() -> BYOKEndpoint {
        var endpoint = deepSeekEndpoint()
        endpoint.isEnabled = false
        return endpoint
    }

    nonisolated static func metaTemplate() -> BYOKEndpoint {
        var endpoint = metaEndpoint()
        endpoint.isEnabled = false
        return endpoint
    }

    nonisolated static func zaiStandardTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .zai
        compat.reasoningReplay = .reasoningContent
        compat.supportsToolStream = true
        return BYOKEndpoint(
            id: "zai-api",
            name: "Z.ai API",
            presetKind: .zaiStandard,
            baseURL: "https://api.z.ai/api/paas/v4",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Z.ai Standard API Key"),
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
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func xaiTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .openAIEncrypted
        return BYOKEndpoint(
            id: "xai",
            name: "xAI (Grok)",
            presetKind: .xai,
            baseURL: "https://api.x.ai/v1",
            wireProtocol: .openAIResponses,
            auth: .keychain(account: "xAI API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "grok-4",
                    name: "Grok 4",
                    detail: "Flagship reasoning and coding · 256k context",
                    contextWindow: 256_000,
                    maxOutputTokens: 64_000,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "grok-code-fast-1",
                    name: "Grok Code Fast 1",
                    detail: "Fast agentic coding · 256k context",
                    contextWindow: 256_000,
                    maxOutputTokens: 64_000,
                    supportsVision: false,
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

    nonisolated static func moonshotTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "moonshot",
            name: "Moonshot (Kimi)",
            presetKind: .moonshot,
            baseURL: "https://api.moonshot.ai/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Moonshot API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "kimi-k2.5",
                    name: "Kimi K2.5",
                    detail: "Flagship multimodal reasoning · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: true,
                    reasoningEfforts: ["low", "high", "max"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "kimi-k2-thinking",
                    name: "Kimi K2 Thinking",
                    detail: "Deep step-by-step reasoning · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "high", "max"],
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func kimiCodeTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.supportsPromptCache = true
        compat.thinkingFormat = .anthropic
        compat.reasoningReplay = .anthropicSignature
        return BYOKEndpoint(
            id: "kimi-code",
            name: "Kimi Code",
            presetKind: .kimiCode,
            baseURL: "https://api.kimi.com/coding",
            wireProtocol: .anthropicMessages,
            auth: .keychain(account: "Kimi Code API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "kimi-for-coding",
                    name: "Kimi for Coding",
                    detail: "Dedicated coding plan model · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: true,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func minimaxTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.supportsPromptCache = true
        compat.thinkingFormat = .anthropic
        compat.reasoningReplay = .anthropicSignature
        return BYOKEndpoint(
            id: "minimax",
            name: "MiniMax",
            presetKind: .minimax,
            baseURL: "https://api.minimax.io/anthropic",
            wireProtocol: .anthropicMessages,
            auth: .keychain(account: "MiniMax API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "MiniMax-M2.5",
                    name: "MiniMax M2.5",
                    detail: "Flagship coding and reasoning · 204k context",
                    contextWindow: 204_800,
                    maxOutputTokens: 64_000,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high", "max"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "MiniMax-M2.5-highspeed",
                    name: "MiniMax M2.5 Highspeed",
                    detail: "Fast coding and reasoning · 204k context",
                    contextWindow: 204_800,
                    maxOutputTokens: 64_000,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high", "max"],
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

    nonisolated static func qwenTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "qwen",
            name: "Qwen (DashScope)",
            presetKind: .qwen,
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "DashScope API Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "qwen3-coder-plus",
                    name: "Qwen3 Coder Plus",
                    detail: "Agentic coding · 1M context",
                    contextWindow: 1_000_000,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "qwen3-max",
                    name: "Qwen3 Max",
                    detail: "Flagship reasoning · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "qwen-plus",
                    name: "Qwen Plus",
                    detail: "Balanced coding and chat · 1M context",
                    contextWindow: 1_000_000,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: false
        )
    }

    nonisolated static func qwenCodingTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "qwen-coding",
            name: "Qwen Coding Plan",
            presetKind: .qwenCoding,
            baseURL: "https://coding.dashscope.aliyuncs.com/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "DashScope Coding Plan Key"),
            compat: compat,
            models: [
                ModelSpec(
                    id: "qwen3-coder-plus",
                    name: "Qwen3 Coder Plus",
                    detail: "Agentic coding · 1M context",
                    contextWindow: 1_000_000,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: true,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "qwen3-max",
                    name: "Qwen3 Max",
                    detail: "Flagship reasoning · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "high",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
                ModelSpec(
                    id: "qwen3-coder-next",
                    name: "Qwen3 Coder Next",
                    detail: "Fast coding model · 256k context",
                    contextWindow: 262_144,
                    maxOutputTokens: 32_768,
                    supportsVision: false,
                    reasoningEfforts: ["low", "medium", "high"],
                    defaultEffort: "medium",
                    isDefault: false,
                    isCustom: false,
                    compatOverride: nil
                ),
            ],
            isEnabled: false,
            autoDiscoverModels: false
        )
    }

    nonisolated static func opencodeGoTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "opencode-go",
            name: "OpenCode Go / Plus",
            presetKind: .opencodeGo,
            baseURL: "https://opencode.ai/zen/go/v1",
            wireProtocol: .openAIChat,
            autoRouteProtocol: true,
            auth: .keychain(account: "OpenCode API Key"),
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func opencodeZenTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "opencode-zen",
            name: "OpenCode Zen",
            presetKind: .opencodeZen,
            baseURL: "https://opencode.ai/zen/v1",
            wireProtocol: .openAIChat,
            autoRouteProtocol: true,
            auth: .keychain(account: "OpenCode API Key"),
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func commandCodeTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoningContent
        return BYOKEndpoint(
            id: "commandcode-goat",
            name: "Command Code GOAT",
            presetKind: .commandCode,
            baseURL: "https://api.commandcode.ai/provider/v1",
            wireProtocol: .openAIChat,
            autoRouteProtocol: true,
            auth: .keychain(account: "Command Code Provider Key"),
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func ollamaCloudTemplate() -> BYOKEndpoint {
        var compat = WireCompat()
        compat.thinkingFormat = .openAIReasoningEffort
        compat.reasoningReplay = .reasoning
        return BYOKEndpoint(
            id: "ollama-cloud",
            name: "Ollama Cloud / Pro",
            presetKind: .ollamaCloud,
            baseURL: "https://ollama.com/v1",
            wireProtocol: .openAIChat,
            auth: .keychain(account: "Ollama Cloud API Key"),
            compat: compat,
            models: [],
            isEnabled: false,
            autoDiscoverModels: true
        )
    }

    nonisolated static func regionOptions(for presetKind: BuiltInPresetKind?) -> [BYOKPresetRegionOption] {
        switch presetKind {
        case .zaiStandard:
            return [
                BYOKPresetRegionOption(id: "global", title: "Global", baseURL: "https://api.z.ai/api/paas/v4"),
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://open.bigmodel.cn/api/paas/v4"),
            ]
        case .moonshot:
            return [
                BYOKPresetRegionOption(id: "global", title: "Global", baseURL: "https://api.moonshot.ai/v1"),
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://api.moonshot.cn/v1"),
            ]
        case .kimiCode:
            return [
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://api.kimi.com/coding"),
                BYOKPresetRegionOption(id: "global", title: "Global", baseURL: "https://api.kimi.ai/coding"),
            ]
        case .minimax:
            return [
                BYOKPresetRegionOption(id: "global", title: "Global", baseURL: "https://api.minimax.io/anthropic"),
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://api.minimaxi.com/anthropic"),
            ]
        case .qwen:
            return [
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
                BYOKPresetRegionOption(id: "international", title: "International", baseURL: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
                BYOKPresetRegionOption(id: "us", title: "US", baseURL: "https://dashscope-us.aliyuncs.com/compatible-mode/v1"),
            ]
        case .qwenCoding:
            return [
                BYOKPresetRegionOption(id: "china", title: "China", baseURL: "https://coding.dashscope.aliyuncs.com/v1"),
                BYOKPresetRegionOption(id: "international", title: "International", baseURL: "https://coding-intl.dashscope.aliyuncs.com/v1"),
            ]
        default:
            return []
        }
    }

    nonisolated static func templateDetail(for endpoint: BYOKEndpoint) -> String {
        let trimmed = endpoint.baseURL.trimmed
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return trimmed
        }
        switch endpoint.presetKind {
        case .opencodeGo, .opencodeZen, .commandCode, .kimiCode, .zaiStandard:
            var path = url.path
            while path.hasSuffix("/") {
                path.removeLast()
            }
            if path.hasSuffix("/v1") {
                path = String(path.dropLast("/v1".count))
            }
            return path.isEmpty ? host : "\(host)\(path)"
        default:
            return host
        }
    }

    private nonisolated static func normalizedBaseModelID(_ modelID: String) -> String {
        let lower = modelID.trimmed.lowercased()
        if let slash = lower.firstIndex(of: "/") {
            let remainder = String(lower[lower.index(after: slash)...])
            if !remainder.isEmpty {
                return remainder
            }
        }
        return lower
    }

    private nonisolated static func isOpenAIReasoningOSeries(_ base: String) -> Bool {
        for prefix in ["o1", "o3", "o4"] {
            if base == prefix || base.hasPrefix(prefix + "-") || base.hasPrefix(prefix + ".") {
                return true
            }
        }
        return false
    }

    nonisolated static let advertisedEffortSource = "advertised"
    nonisolated static let inferredEffortSource = "inferred"
    nonisolated static let advertisedMaxOutputSource = "advertised"
    nonisolated static let inferredMaxOutputSource = "inferred"
    private nonisolated static let legacyNarrowInferredEfforts = ["low", "medium", "high"]

    private nonisolated static func shouldInferReasoningEfforts(
        existingEfforts: [String],
        isCustom: Bool,
        source: String?
    ) -> Bool {
        if source == Self.advertisedEffortSource {
            return false
        }
        if existingEfforts.isEmpty {
            return true
        }
        return !isCustom && source == nil && existingEfforts == legacyNarrowInferredEfforts
    }

    private nonisolated static func normalizedDisplayName(_ displayName: String?) -> String {
        guard let displayName else { return "" }
        let parts = displayName.trimmed.lowercased().split(whereSeparator: \.isWhitespace)
        return parts.joined(separator: "-")
    }

    nonisolated static func inferredReasoningProfile(
        for modelID: String,
        displayName: String? = nil,
        in endpoint: BYOKEndpoint,
        discoveredSupportsReasoning: Bool? = nil,
        discoveredEfforts: [String]? = nil
    ) -> (efforts: [String], defaultEffort: String?) {
        let base = normalizedBaseModelID(modelID)
        guard !base.isEmpty else { return ([], nil) }
        let normalizedDisplay = normalizedDisplayName(displayName)
        let candidates = normalizedDisplay.isEmpty ? [base] : [base, normalizedDisplay]

        func matches(_ marker: String) -> Bool {
            candidates.contains { $0.contains(marker) }
        }
        func matchesAny(_ markers: [String]) -> Bool {
            markers.contains { matches($0) }
        }

        let nonChatMarkers = [
            "embed", "rerank", "whisper", "tts", "dall-e",
            "moderation", "audio", "realtime", "transcribe",
            "imagen", "veo",
        ]
        if matchesAny(nonChatMarkers) {
            return ([], nil)
        }

        if discoveredSupportsReasoning == false {
            return ([], nil)
        }

        if let discoveredEfforts, !discoveredEfforts.isEmpty {
            let ordered = ModelOption.orderedEfforts(discoveredEfforts)
            let preferredDefault: String? = if ordered.contains("high") {
                "high"
            } else if ordered.contains("medium") {
                "medium"
            } else {
                ordered.last(where: { $0 != "off" && $0 != "none" }) ?? ordered.first
            }
            return (ordered, preferredDefault)
        }

        let nonReasoningMarkers = [
            "gpt-4o", "gpt-4.1", "gpt-4-turbo", "gpt-3.5",
            "gemini-1.5", "gemini-2.0",
            "claude-3-haiku", "claude-3-sonnet", "claude-3-opus",
            "claude-3-5", "claude-3.5",
        ]
        if !matches("thinking"), matchesAny(nonReasoningMarkers) {
            return ([], nil)
        }

        let effectiveThinking = (inferredProtocolOverride(for: modelID, in: endpoint)?.compat ?? endpoint.compat).thinkingFormat
        // Only expose "off" when the active wire format actually encodes an explicit disable
        // distinct from omitting the parameter (Default).
        let supportsExplicitOff: Bool = switch effectiveThinking {
        case .anthropic, .openRouterReasoning, .deepseek:
            true
        case .openAIReasoningEffort, .zai, .none:
            false
        }
        func withOptionalOff(_ levels: [String]) -> [String] {
            supportsExplicitOff ? ["off"] + levels : levels
        }

        if endpoint.presetKind == .zaiStandard, matches("glm") {
            return (ZaiAPI.zaiEfforts, "max")
        }
        if endpoint.presetKind == .moonshot, matches("kimi") {
            return (["low", "high", "max"], matches("k3") ? "max" : "high")
        }
        if endpoint.presetKind == .xai,
           matches("grok-4") || matches("grok-3-mini") || matches("grok-code") {
            return (["low", "medium", "high", "max"], (matches("fast") || matches("mini")) ? "medium" : "high")
        }
        if endpoint.presetKind == .qwen || endpoint.presetKind == .qwenCoding {
            let qwenMarkers = ["qwen3", "qwen-3", "qwq", "qwen-plus", "qwen-max", "qwen-flash"]
            if matchesAny(qwenMarkers) {
                return (withOptionalOff(["low", "medium", "high", "max"]), (matches("flash") || matches("mini")) ? "medium" : "high")
            }
        }
        if endpoint.presetKind == .kimiCode {
            return (["low", "medium", "high", "max"], "high")
        }
        if endpoint.presetKind == .minimax {
            return (["low", "medium", "high", "max"], matches("highspeed") ? "medium" : "high")
        }

        let claudeReasoningMarkers = [
            "claude-opus-4", "claude-sonnet-4", "claude-haiku-4",
            "claude-opus-5", "claude-sonnet-5", "claude-haiku-5",
            "claude-4", "claude-5", "claude-3-7", "claude-3.7",
        ]
        if matchesAny(claudeReasoningMarkers) {
            if matches("haiku") || matches("3-7") || matches("3.7") {
                return (withOptionalOff(["low", "medium", "high", "max"]), "medium")
            }
            return (withOptionalOff(["low", "medium", "high", "xhigh", "max"]), "high")
        }

        if matches("gpt-5") || matches("gpt-6") || matches("codex") || matches("luna") {
            return (["low", "medium", "high", "xhigh", "max"], (matches("mini") || matches("nano")) ? "medium" : "high")
        }
        if candidates.contains(where: { isOpenAIReasoningOSeries($0) }) {
            return (["low", "medium", "high"], "high")
        }

        let geminiMarkers = [
            "gemini-2.5", "gemini-2-5", "gemini-3", "gemini-4", "gemini-thinking",
            "hy4", "hy-4", "hydrogen", "argon", "carbon", "neon",
        ]
        if matchesAny(geminiMarkers) {
            let isFastVariant = matches("flash") || matches("lite")
            if endpoint.presetKind == .gemini {
                // Gemini takes distinct budgets for 2.5 (with off=0 on flash/lite only)
                // and distinct thinkingLevel values LOW/MEDIUM/HIGH for Gemini 3/4.
                if matches("gemini-2.5") || matches("gemini-2-5") || matches("gemini-thinking") {
                    let levels = isFastVariant
                        ? ["off", "low", "medium", "high", "max"]
                        : ["low", "medium", "high", "max"]
                    return (levels, isFastVariant ? "medium" : "high")
                }
                return (["low", "medium", "high"], isFastVariant ? "medium" : "high")
            }
            return (
                withOptionalOff(["low", "medium", "high", "xhigh", "max"]),
                isFastVariant ? "medium" : "high"
            )
        }

        let metaReasoningMarkers = ["muse", "spark", "beam", "iceman"]
        if matchesAny(metaReasoningMarkers) {
            return (["minimal", "low", "medium", "high", "xhigh", "max"], "high")
        }

        let deepSeekMarkers = [
            "deepseek-r1", "deepseek-reasoner", "deepseek-v3", "deepseek-v4",
            "deepseek-chat", "deepseek-flash", "deepseek-speciale",
        ]
        if matchesAny(deepSeekMarkers) {
            return (withOptionalOff(["low", "medium", "high", "max"]), "high")
        }

        let glmMarkers = ["glm-5", "glm-4.5", "glm-4.6", "glm-4.7", "glm-z1"]
        if matchesAny(glmMarkers) {
            return (withOptionalOff(["low", "high", "max"]), "high")
        }

        let kimiMarkers = ["kimi-k2", "kimi-k3", "kimi-for-coding", "kimi-thinking"]
        if matchesAny(kimiMarkers) {
            return (["low", "medium", "high", "max"], "high")
        }

        if matches("minimax-m2") || matches("minimax-m1") {
            return (["low", "medium", "high", "max"], matches("highspeed") ? "medium" : "high")
        }

        if matches("grok-4") || matches("grok-3-mini") || matches("grok-code") {
            return (["low", "medium", "high", "max"], (matches("fast") || matches("mini")) ? "medium" : "high")
        }

        if matches("qwen3") || matches("qwen-3") || matches("qwq") {
            return (withOptionalOff(["low", "medium", "high", "max"]), (matches("flash") || matches("mini")) ? "medium" : "high")
        }

        let genericReasoningMarkers = [
            "gpt-oss", "nemotron", "cogito", "magistral",
            "mirothinker", "mimo-v2", "seed-thinking",
            "jev", "-r1", "reasoner", "thinking",
        ]
        if matchesAny(genericReasoningMarkers) {
            return (["low", "medium", "high", "max"], "high")
        }

        let isMultiModelGateway: Bool = switch endpoint.presetKind {
        case .opencodeGo, .opencodeZen, .commandCode, .openrouter, .ollamaCloud:
            true
        default:
            false
        }
        if isMultiModelGateway || discoveredSupportsReasoning == true {
            return (["low", "medium", "high", "max"], "high")
        }

        return ([], nil)
    }

    nonisolated static func inferredSupportsVision(for modelID: String) -> Bool {
        let base = normalizedBaseModelID(modelID)
        guard !base.isEmpty else { return false }

        let nonChatMarkers = [
            "embed", "rerank", "whisper", "tts", "dall-e",
            "moderation", "transcribe", "imagen", "veo",
        ]
        if nonChatMarkers.contains(where: { base.contains($0) }) {
            return false
        }

        if base == "o3" || base.hasPrefix("o3-") || base.hasPrefix("o3.")
            || base == "o4" || base.hasPrefix("o4-") || base.hasPrefix("o4.") {
            return true
        }

        let visionMarkers = [
            "claude-3", "claude-4", "claude-5",
            "claude-opus-4", "claude-sonnet-4", "claude-haiku-4",
            "claude-opus-5", "claude-sonnet-5", "claude-haiku-5",
            "gpt-4o", "gpt-4.1", "gpt-5",
            "gemini-2", "gemini-3",
            "grok-4",
            "kimi-k2.5", "kimi-k3", "kimi-for-coding",
            "glm-4.5v", "glm-4.6v", "glm-5",
            "qwen3-vl", "qwen-vl", "qwen2.5-vl", "qwen2-vl",
            "pixtral",
            "llama-4",
        ]
        return visionMarkers.contains(where: { base.contains($0) })
    }

    nonisolated static func inferredProtocolOverride(
        for modelID: String,
        in endpoint: BYOKEndpoint
    ) -> (wireProtocol: WireProtocol, compat: WireCompat)? {
        guard endpoint.autoRouteProtocol,
              let preset = endpoint.presetKind,
              preset == .opencodeGo || preset == .opencodeZen || preset == .commandCode else {
            return nil
        }
        let base = normalizedBaseModelID(modelID)
        guard !base.isEmpty else { return nil }

        if base.contains("claude") {
            var compat = WireCompat()
            compat.supportsPromptCache = true
            compat.thinkingFormat = .anthropic
            compat.reasoningReplay = .anthropicSignature
            // OpenCode Go/Zen `/v1/messages` requires `x-api-key` and rejects Bearer-only auth;
            // Command Code GOAT expects Bearer auth.
            compat.useBearerAuth = (preset == .commandCode)
            compat.extraHeaders = endpoint.compat.extraHeaders
            return (.anthropicMessages, compat)
        }

        if (preset == .opencodeZen || preset == .commandCode),
           (base.hasPrefix("gpt-5")
               || base.contains("codex")
               || base == "o1" || base.hasPrefix("o1-")
               || base == "o3" || base.hasPrefix("o3-")
               || base == "o4" || base.hasPrefix("o4-")) {
            var compat = WireCompat()
            compat.maxTokensField = .maxCompletionTokens
            compat.thinkingFormat = .openAIReasoningEffort
            compat.reasoningReplay = .openAIEncrypted
            compat.extraHeaders = endpoint.compat.extraHeaders
            return (.openAIResponses, compat)
        }

        return nil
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
            compat.thinkingFormat = .openAIReasoningEffort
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
            _ = try await WireModelList.fetch(
                endpoint.wireProtocol,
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
            case .httpError(let statusCode, let rawBody):
                // Overloaded is an answer: the endpoint and its key work.
                if statusCode == 529 || (statusCode == 503 && WireErrorBody.isOverloaded(rawBody)) { return .valid }
                if statusCode == 400 || statusCode == 404 { return .failed }
                if statusCode == 405 || (500...599).contains(statusCode) { return .unverifiable }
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
    /// Z.ai preset and `WireModelList` for every other endpoint.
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
        return try await WireModelList.fetch(
            endpoint.wireProtocol,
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

    nonisolated static func defaultMaxOutputTokens(
        for endpoint: BYOKEndpoint,
        effectiveProtocol: WireProtocol
    ) -> Int {
        if endpoint.presetKind == .kimiCode {
            return 32_768
        }
        if effectiveProtocol == .anthropicMessages {
            return 64_000
        }
        return defaultFallbackMaxOutputTokens
    }

    nonisolated static func inferredMaxOutputTokens(
        for modelID: String,
        endpoint: BYOKEndpoint,
        effectiveProtocol: WireProtocol,
        supportsReasoning: Bool = false
    ) -> Int {
        switch endpoint.presetKind {
        case .kimiCode:
            return 32_768
        case .deepseek:
            return DeepSeekAPI.maxOutputTokens
        case .meta:
            return MetaAPI.maxOutputTokens
        case .zai, .zaiStandard:
            return ZaiAPI.maxOutputTokens
        case .gemini:
            return 65_536
        case .minimax:
            return 64_000
        default:
            break
        }

        if effectiveProtocol == .anthropicMessages {
            return 64_000
        }

        let base = normalizedBaseModelID(modelID)
        if !base.isEmpty {
            if base.hasPrefix("deepseek-v4")
                || base == "deepseek-flash"
                || base.hasPrefix("deepseek-flash-")
                || base.hasPrefix("deepseek-flash:") {
                return DeepSeekAPI.maxOutputTokens
            }
            if base.hasPrefix("deepseek-") {
                return 65_536
            }
            if base.hasPrefix("gpt-5") || base.hasPrefix("gpt-6") || isOpenAIReasoningOSeries(base) {
                return 128_000
            }
            if base.hasPrefix("gemini-2.5") || base.hasPrefix("gemini-3") || base.hasPrefix("gemini-4") {
                return 65_536
            }
            if base.hasPrefix("claude") {
                return 64_000
            }
            if base.hasPrefix("glm-5") || base.hasPrefix("glm-4.7") {
                return 128_000
            }
            if base.hasPrefix("grok-4") || base.hasPrefix("grok-code") {
                return 64_000
            }
            if base.hasPrefix("minimax-m2") {
                return 64_000
            }
            if base.hasPrefix("kimi-") || base.hasPrefix("qwen3") || base.hasPrefix("qwen-plus") {
                return 32_768
            }
        }

        switch endpoint.presetKind {
        case .opencodeGo, .opencodeZen, .commandCode, .openrouter, .ollamaCloud:
            if supportsReasoning {
                return 32_768
            }
        default:
            break
        }

        return defaultMaxOutputTokens(for: endpoint, effectiveProtocol: effectiveProtocol)
    }

    nonisolated static func resolvedMaxOutputTokens(
        existing: ModelSpec?,
        discovered: Int?,
        modelID: String,
        endpoint: BYOKEndpoint,
        effectiveProtocol: WireProtocol,
        supportsReasoning: Bool
    ) -> Int {
        resolvedMaxOutputProfile(
            existing: existing,
            discovered: discovered,
            modelID: modelID,
            endpoint: endpoint,
            effectiveProtocol: effectiveProtocol,
            supportsReasoning: supportsReasoning
        ).tokens
    }

    nonisolated static func resolvedMaxOutputProfile(
        existing: ModelSpec?,
        discovered: Int?,
        modelID: String,
        endpoint: BYOKEndpoint,
        effectiveProtocol: WireProtocol,
        supportsReasoning: Bool
    ) -> (tokens: Int, source: String?) {
        if let existing, existing.isCustom {
            return (existing.maxOutputTokens, existing.maxOutputTokensSource)
        }
        if let discovered, discovered > 0 {
            return (discovered, Self.advertisedMaxOutputSource)
        }
        if let existing,
           existing.maxOutputTokensSource == Self.advertisedMaxOutputSource,
           existing.maxOutputTokens > 0 {
            return (existing.maxOutputTokens, Self.advertisedMaxOutputSource)
        }
        if let existingMax = existing?.maxOutputTokens,
           existingMax > 0,
           existingMax != defaultFallbackMaxOutputTokens {
            return (existingMax, existing?.maxOutputTokensSource)
        }
        let inferred = inferredMaxOutputTokens(
            for: modelID,
            endpoint: endpoint,
            effectiveProtocol: effectiveProtocol,
            supportsReasoning: supportsReasoning
        )
        return (inferred, Self.inferredMaxOutputSource)
    }

    /// One-time forward migration upgrading persisted non-custom models stuck on the legacy
    /// 16,384 fallback `maxOutputTokens` to the current preset and model-family inference while
    /// leaving custom models, server-advertised limits, and explicit limits untouched.
    @discardableResult
    nonisolated static func migrateStaleFallbackMaxOutputTokens(_ endpoints: inout [BYOKEndpoint]) -> Bool {
        var changed = false
        for endpointIndex in endpoints.indices {
            let endpoint = endpoints[endpointIndex]
            for modelIndex in endpoint.models.indices {
                let model = endpoint.models[modelIndex]
                guard !model.isCustom,
                      model.maxOutputTokensSource != Self.advertisedMaxOutputSource,
                      model.maxOutputTokens == defaultFallbackMaxOutputTokens else {
                    continue
                }
                let effectiveProtocol = model.wireProtocolOverride
                    ?? inferredProtocolOverride(for: model.id, in: endpoint)?.wireProtocol
                    ?? endpoint.wireProtocol
                let inferred = inferredMaxOutputTokens(
                    for: model.id,
                    endpoint: endpoint,
                    effectiveProtocol: effectiveProtocol,
                    supportsReasoning: !model.reasoningEfforts.isEmpty
                )
                if inferred > model.maxOutputTokens {
                    endpoints[endpointIndex].models[modelIndex].maxOutputTokens = inferred
                    endpoints[endpointIndex].models[modelIndex].maxOutputTokensSource = Self.inferredMaxOutputSource
                    changed = true
                }
            }
        }
        return changed
    }

    /// Refreshes cached `.tivanoCode` model options whose effort lists are empty or stuck on
    /// the legacy narrow `["low", "medium", "high"]` scale without altering user-custom options
    /// that already carry explicit efforts.
    nonisolated static func upgradedCachedCatalog(
        _ options: [ModelOption],
        endpoints: [BYOKEndpoint]
    ) -> [ModelOption] {
        guard !options.isEmpty, !endpoints.isEmpty else { return options }
        let endpointsByID = Dictionary(endpoints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return options.map { option in
            guard !option.variants.contains(where: { $0.effort != nil }) else { return option }
            guard let ref = BYOKModelRef.parse(option.id)
                ?? option.variants.first.flatMap({ BYOKModelRef.parse($0.id) }),
                let endpoint = endpointsByID[ref.endpointID]
            else {
                return option
            }
            let configuredSpec = endpoint.models.first { $0.id == ref.modelID }
            if configuredSpec?.isCustom == true, !(configuredSpec?.reasoningEfforts.isEmpty ?? true) {
                return option
            }
            let effectiveSource = configuredSpec?.reasoningEffortSource ?? option.reasoningEffortSource
            guard shouldInferReasoningEfforts(
                existingEfforts: option.efforts,
                isCustom: option.isCustom,
                source: effectiveSource
            ) else {
                return option
            }
            let protoOverride = inferredProtocolOverride(for: ref.modelID, in: endpoint)
            let effectiveThinking = (configuredSpec?.compatOverride ?? protoOverride?.compat ?? endpoint.compat).thinkingFormat
            guard effectiveThinking != .none || protoOverride != nil else { return option }

            let inferred = inferredReasoningProfile(
                for: ref.modelID,
                displayName: option.name,
                in: endpoint
            )
            guard !inferred.efforts.isEmpty else { return option }

            var updated = option
            updated.efforts = inferred.efforts
            updated.reasoningEffortSource = Self.inferredEffortSource
            if let currentDefault = option.defaultEffort, inferred.efforts.contains(currentDefault) {
                updated.defaultEffort = currentDefault
            } else {
                updated.defaultEffort = inferred.defaultEffort
            }
            return updated
        }
    }

    private nonisolated static func enrichedSpec(_ spec: ModelSpec, in endpoint: BYOKEndpoint) -> ModelSpec {
        var enriched = spec
        let protoOverride = inferredProtocolOverride(for: spec.id, in: endpoint)
        if enriched.wireProtocolOverride == nil, let wireOverride = protoOverride?.wireProtocol {
            enriched.wireProtocolOverride = wireOverride
        }
        if enriched.compatOverride == nil, let compatOverride = protoOverride?.compat {
            enriched.compatOverride = compatOverride
        }
        let effectiveThinking = (enriched.compatOverride ?? endpoint.compat).thinkingFormat
        if shouldInferReasoningEfforts(
            existingEfforts: enriched.reasoningEfforts,
            isCustom: enriched.isCustom,
            source: enriched.reasoningEffortSource
        ),
           (effectiveThinking != .none || protoOverride != nil) {
            let inferred = inferredReasoningProfile(for: spec.id, displayName: spec.name, in: endpoint)
            if !inferred.efforts.isEmpty {
                enriched.reasoningEfforts = inferred.efforts
                enriched.reasoningEffortSource = Self.inferredEffortSource
                if let currentDefault = enriched.defaultEffort, inferred.efforts.contains(currentDefault) {
                    enriched.defaultEffort = currentDefault
                } else {
                    enriched.defaultEffort = inferred.defaultEffort
                }
            }
        }
        if !enriched.isCustom,
           enriched.maxOutputTokensSource != Self.advertisedMaxOutputSource,
           enriched.maxOutputTokens == defaultFallbackMaxOutputTokens {
            let inferred = inferredMaxOutputTokens(
                for: enriched.id,
                endpoint: endpoint,
                effectiveProtocol: endpoint.effectiveWireProtocol(for: enriched),
                supportsReasoning: !enriched.reasoningEfforts.isEmpty
            )
            if inferred > enriched.maxOutputTokens {
                enriched.maxOutputTokens = inferred
                enriched.maxOutputTokensSource = Self.inferredMaxOutputSource
            }
        }
        return enriched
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
                upsert(enrichedSpec(spec, in: endpoint))
            }
        } else {
            for item in discovered {
                if let spec = specFromDiscovered(item, in: endpoint) {
                    upsert(spec)
                }
            }
            for spec in endpoint.models where spec.isCustom {
                upsert(enrichedSpec(spec, in: endpoint))
            }
            if order.isEmpty {
                for spec in endpoint.models {
                    upsert(enrichedSpec(spec, in: endpoint))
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
            let effectiveProtocol = existing?.wireProtocolOverride ?? endpoint.wireProtocol
            let maxOutput = resolvedMaxOutputProfile(
                existing: existing,
                discovered: item.maxOutputTokens,
                modelID: mapped.id,
                endpoint: endpoint,
                effectiveProtocol: effectiveProtocol,
                supportsReasoning: !mapped.efforts.isEmpty
            )
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? DeepSeekAPI.contextWindow,
                maxOutputTokens: maxOutput.tokens,
                maxOutputTokensSource: maxOutput.source,
                supportsVision: DeepSeekAPI.isVisionModel(item.id),
                reasoningEfforts: mapped.efforts,
                defaultEffort: mapped.defaultEffort,
                isDefault: mapped.isDefault,
                isCustom: false,
                compatOverride: existing?.compatOverride
            )
        case .meta:
            guard let mapped = MetaAPI.option(for: item.id) else { return nil }
            let effectiveProtocol = existing?.wireProtocolOverride ?? endpoint.wireProtocol
            let resolvedEfforts = MetaAPI.efforts(for: item.id)
            let maxOutput = resolvedMaxOutputProfile(
                existing: existing,
                discovered: item.maxOutputTokens,
                modelID: mapped.id,
                endpoint: endpoint,
                effectiveProtocol: effectiveProtocol,
                supportsReasoning: !resolvedEfforts.isEmpty
            )
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? MetaAPI.contextWindow,
                maxOutputTokens: maxOutput.tokens,
                maxOutputTokensSource: maxOutput.source,
                supportsVision: MetaAPI.isVisionModel(item.id),
                reasoningEfforts: resolvedEfforts,
                defaultEffort: mapped.defaultEffort,
                isDefault: mapped.isDefault,
                isCustom: false,
                compatOverride: existing?.compatOverride
            )
        case .zai:
            guard let mapped = ZaiAPI.option(for: item.id) else { return nil }
            let effectiveProtocol = existing?.wireProtocolOverride ?? endpoint.wireProtocol
            let maxOutput = resolvedMaxOutputProfile(
                existing: existing,
                discovered: item.maxOutputTokens,
                modelID: mapped.id,
                endpoint: endpoint,
                effectiveProtocol: effectiveProtocol,
                supportsReasoning: !mapped.efforts.isEmpty
            )
            return ModelSpec(
                id: mapped.id,
                name: mapped.name,
                detail: mapped.detail,
                contextWindow: item.contextWindow ?? ZaiAPI.contextWindow,
                maxOutputTokens: maxOutput.tokens,
                maxOutputTokensSource: maxOutput.source,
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
            let protoOverride = inferredProtocolOverride(for: item.id, in: endpoint)
            let effectiveThinking = (matchedExisting?.compatOverride ?? protoOverride?.compat ?? endpoint.compat).thinkingFormat
            let effectiveProtocol = matchedExisting?.wireProtocolOverride ?? protoOverride?.wireProtocol ?? endpoint.wireProtocol
            let hasAdvertisedMetadata = item.supportsReasoning == false || !(item.reasoningEfforts?.isEmpty ?? true)
            let shouldInferEfforts = effectiveThinking != .none
                && (matchedExisting == nil
                    || (hasAdvertisedMetadata && matchedExisting!.isCustom == false)
                    || shouldInferReasoningEfforts(
                        existingEfforts: matchedExisting!.reasoningEfforts,
                        isCustom: matchedExisting!.isCustom,
                        source: matchedExisting!.reasoningEffortSource
                    ))
            let resolvedEfforts: [String]
            let resolvedDefault: String?
            let resolvedSource: String?
            if shouldInferEfforts {
                let inferred = inferredReasoningProfile(
                    for: item.id,
                    displayName: item.displayName ?? matchedExisting?.name,
                    in: endpoint,
                    discoveredSupportsReasoning: item.supportsReasoning,
                    discoveredEfforts: item.reasoningEfforts
                )
                if item.supportsReasoning == false {
                    resolvedEfforts = []
                    resolvedDefault = nil
                    resolvedSource = Self.advertisedEffortSource
                } else if !inferred.efforts.isEmpty {
                    resolvedEfforts = inferred.efforts
                    resolvedSource = !(item.reasoningEfforts?.isEmpty ?? true)
                        ? Self.advertisedEffortSource
                        : Self.inferredEffortSource
                    if let currentDefault = matchedExisting?.defaultEffort, inferred.efforts.contains(currentDefault) {
                        resolvedDefault = currentDefault
                    } else {
                        resolvedDefault = inferred.defaultEffort
                    }
                } else {
                    resolvedEfforts = matchedExisting?.reasoningEfforts ?? []
                    resolvedDefault = matchedExisting?.defaultEffort
                    resolvedSource = matchedExisting?.reasoningEffortSource
                }
            } else {
                resolvedEfforts = matchedExisting?.reasoningEfforts ?? []
                resolvedDefault = matchedExisting?.defaultEffort
                resolvedSource = matchedExisting?.reasoningEffortSource
            }
            let geminiMaxOutput = resolvedMaxOutputProfile(
                existing: matchedExisting,
                discovered: item.maxOutputTokens,
                modelID: item.id,
                endpoint: endpoint,
                effectiveProtocol: effectiveProtocol,
                supportsReasoning: !resolvedEfforts.isEmpty
            )
            return ModelSpec(
                id: item.id,
                name: resolvedName,
                detail: matchedExisting?.detail,
                contextWindow: item.contextWindow ?? matchedExisting?.contextWindow ?? 1_048_576,
                maxOutputTokens: geminiMaxOutput.tokens,
                maxOutputTokensSource: geminiMaxOutput.source,
                supportsVision: matchedExisting?.supportsVision
                    ?? (GeminiFiles.isMultimodalGeminiModel(item.id) || inferredSupportsVision(for: item.id)),
                reasoningEfforts: resolvedEfforts,
                defaultEffort: resolvedDefault,
                reasoningEffortSource: resolvedSource,
                isDefault: matchedExisting?.isDefault ?? false,
                isCustom: matchedExisting?.isCustom ?? false,
                compatOverride: matchedExisting?.compatOverride ?? protoOverride?.compat,
                wireProtocolOverride: matchedExisting?.wireProtocolOverride ?? protoOverride?.wireProtocol
            )
        default:
            let trimmedDisplayName = item.displayName?.trimmed ?? ""
            let resolvedName = existing?.name ?? (trimmedDisplayName.isEmpty ? item.id : trimmedDisplayName)
            let protoOverride = inferredProtocolOverride(for: item.id, in: endpoint)
            let effectiveThinking = (existing?.compatOverride ?? protoOverride?.compat ?? endpoint.compat).thinkingFormat
            let effectiveProtocol = existing?.wireProtocolOverride ?? protoOverride?.wireProtocol ?? endpoint.wireProtocol
            let hasAdvertisedMetadata = item.supportsReasoning == false || !(item.reasoningEfforts?.isEmpty ?? true)
            let shouldInferEfforts = effectiveThinking != .none
                && (existing == nil
                    || (hasAdvertisedMetadata && existing!.isCustom == false)
                    || shouldInferReasoningEfforts(
                        existingEfforts: existing!.reasoningEfforts,
                        isCustom: existing!.isCustom,
                        source: existing!.reasoningEffortSource
                    ))
            let resolvedEfforts: [String]
            let resolvedDefault: String?
            let resolvedSource: String?
            if shouldInferEfforts {
                let inferred = inferredReasoningProfile(
                    for: item.id,
                    displayName: item.displayName ?? existing?.name,
                    in: endpoint,
                    discoveredSupportsReasoning: item.supportsReasoning,
                    discoveredEfforts: item.reasoningEfforts
                )
                if item.supportsReasoning == false {
                    resolvedEfforts = []
                    resolvedDefault = nil
                    resolvedSource = Self.advertisedEffortSource
                } else if !inferred.efforts.isEmpty {
                    resolvedEfforts = inferred.efforts
                    resolvedSource = !(item.reasoningEfforts?.isEmpty ?? true)
                        ? Self.advertisedEffortSource
                        : Self.inferredEffortSource
                    if let currentDefault = existing?.defaultEffort, inferred.efforts.contains(currentDefault) {
                        resolvedDefault = currentDefault
                    } else {
                        resolvedDefault = inferred.defaultEffort
                    }
                } else {
                    resolvedEfforts = existing?.reasoningEfforts ?? []
                    resolvedDefault = existing?.defaultEffort
                    resolvedSource = existing?.reasoningEffortSource
                }
            } else {
                resolvedEfforts = existing?.reasoningEfforts ?? []
                resolvedDefault = existing?.defaultEffort
                resolvedSource = existing?.reasoningEffortSource
            }
            let resolvedMaxOutput = resolvedMaxOutputProfile(
                existing: existing,
                discovered: item.maxOutputTokens,
                modelID: item.id,
                endpoint: endpoint,
                effectiveProtocol: effectiveProtocol,
                supportsReasoning: !resolvedEfforts.isEmpty
            )
            return ModelSpec(
                id: item.id,
                name: resolvedName,
                detail: existing?.detail,
                contextWindow: item.contextWindow ?? existing?.contextWindow ?? defaultFallbackContextWindow,
                maxOutputTokens: resolvedMaxOutput.tokens,
                maxOutputTokensSource: resolvedMaxOutput.source,
                supportsVision: existing?.supportsVision ?? inferredSupportsVision(for: item.id),
                reasoningEfforts: resolvedEfforts,
                defaultEffort: resolvedDefault,
                reasoningEffortSource: resolvedSource,
                isDefault: existing?.isDefault ?? false,
                isCustom: existing?.isCustom ?? false,
                compatOverride: existing?.compatOverride ?? protoOverride?.compat,
                wireProtocolOverride: existing?.wireProtocolOverride ?? protoOverride?.wireProtocol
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
            if !configured.isCustom {
                if let liveWindow = catalogMatch?.contextWindow, liveWindow > 0 {
                    configured.contextWindow = liveWindow
                }
                if let liveMaxOutput = catalogMatch?.maxOutputTokens, liveMaxOutput > 0 {
                    let isAdvertised = catalogMatch?.maxOutputTokensSource == Self.advertisedMaxOutputSource
                    if isAdvertised || liveMaxOutput != defaultFallbackMaxOutputTokens {
                        configured.maxOutputTokens = liveMaxOutput
                        if isAdvertised {
                            configured.maxOutputTokensSource = Self.advertisedMaxOutputSource
                        }
                    }
                }
            }
            return enrichedSpec(configured, in: endpoint)
        }

        var discovered = DiscoveredWireModel(
            id: modelID,
            displayName: catalogMatch?.name,
            contextWindow: catalogMatch?.contextWindow
        )
        let catalogAdvertisedMaxOutput = catalogMatch?.maxOutputTokensSource == Self.advertisedMaxOutputSource
        if let catalogMax = catalogMatch?.maxOutputTokens,
           catalogMax > 0,
           (catalogAdvertisedMaxOutput || catalogMax != defaultFallbackMaxOutputTokens) {
            discovered.maxOutputTokens = catalogMax
        }
        switch endpoint.presetKind {
        case .deepseek, .meta, .zai:
            if let presetSpec = specFromDiscovered(discovered, in: endpoint) {
                return presetSpec
            }
        default:
            break
        }
        if let catalogMatch {
            let protoOverride = inferredProtocolOverride(for: modelID, in: endpoint)
            let effectiveProtocol = protoOverride?.wireProtocol ?? endpoint.wireProtocol
            let maxOutput: (tokens: Int, source: String?)
            if catalogMatch.isCustom, let customMax = catalogMatch.maxOutputTokens, customMax > 0 {
                maxOutput = (customMax, catalogMatch.maxOutputTokensSource)
            } else {
                let discoveredMax = catalogMatch.maxOutputTokens.flatMap {
                    $0 > 0 && (catalogAdvertisedMaxOutput || $0 != defaultFallbackMaxOutputTokens) ? $0 : nil
                }
                maxOutput = resolvedMaxOutputProfile(
                    existing: nil,
                    discovered: discoveredMax,
                    modelID: modelID,
                    endpoint: endpoint,
                    effectiveProtocol: effectiveProtocol,
                    supportsReasoning: !catalogMatch.efforts.isEmpty
                )
            }
            return enrichedSpec(
                ModelSpec(
                    id: modelID,
                    name: catalogMatch.name,
                    detail: catalogMatch.detail,
                    contextWindow: catalogMatch.contextWindow ?? defaultFallbackContextWindow,
                    maxOutputTokens: maxOutput.tokens,
                    maxOutputTokensSource: maxOutput.source,
                    supportsVision: catalogMatch.supportsVision ?? inferredSupportsVision(for: modelID),
                    reasoningEfforts: catalogMatch.efforts,
                    defaultEffort: catalogMatch.defaultEffort,
                    reasoningEffortSource: catalogMatch.reasoningEffortSource,
                    isDefault: catalogMatch.isDefault,
                    isCustom: catalogMatch.isCustom
                ),
                in: endpoint
            )
        }
        if let presetSpec = specFromDiscovered(discovered, in: endpoint) {
            return enrichedSpec(presetSpec, in: endpoint)
        }
        let protoOverride = inferredProtocolOverride(for: modelID, in: endpoint)
        let effectiveProtocol = protoOverride?.wireProtocol ?? endpoint.wireProtocol
        let inferredEfforts = inferredReasoningProfile(for: modelID, in: endpoint).efforts
        return enrichedSpec(
            ModelSpec(
                id: modelID,
                name: modelID,
                detail: nil,
                contextWindow: defaultFallbackContextWindow,
                maxOutputTokens: resolvedMaxOutputTokens(
                    existing: nil,
                    discovered: nil,
                    modelID: modelID,
                    endpoint: endpoint,
                    effectiveProtocol: effectiveProtocol,
                    supportsReasoning: !inferredEfforts.isEmpty
                ),
                supportsVision: inferredSupportsVision(for: modelID),
                reasoningEfforts: [],
                defaultEffort: nil,
                isDefault: false,
                isCustom: true,
                compatOverride: nil
            ),
            in: endpoint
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
        base.maxOutputTokensSource = spec.maxOutputTokensSource
        base.supportsVision = spec.supportsVision
        base.isCustom = spec.isCustom
        base.reasoningEffortSource = spec.reasoningEffortSource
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
            case .authFailed(let statusCode, let message):
                return friendlyError(endpoint: endpoint, message: message, statusCode: statusCode, businessCode: nil)
            case .httpError(let statusCode, let rawBody):
                return friendlyError(endpoint: endpoint, rawBody: rawBody, statusCode: statusCode)
            case .transport(let inner):
                return friendlyError(endpoint: endpoint, message: inner.localizedDescription, statusCode: 0, businessCode: nil)
            }
        }
        return friendlyError(endpoint: endpoint, message: error.localizedDescription, statusCode: 0, businessCode: nil)
    }

    /// A turn's error as the Tivano Code runtime reports it. Pi passes on what its provider clients
    /// throw: the status and the body ("429: {…}", "401 Incorrect API key provided", or OpenAI
    /// Responses' "<provider> API error (<status>): {…}"), a bare JSON body (Gemini, with the
    /// status inside), a JSON body followed by metadata lines, or a sentence without either.
    nonisolated static func friendlyError(endpoint: BYOKEndpoint, runtimeError: String) -> String {
        let trimmed = runtimeError.trimmed
        var body = trimmed[...]
        var statusCode = 0
        if let match = trimmed.prefixMatch(of: #/^.+? API error \(([45]\d{2})\):\s*/#),
           let status = Int(match.1) {
            statusCode = status
            body = trimmed[match.range.upperBound...]
        } else {
            let digits = body.prefix(while: \.isNumber)
            if digits.count == 3, let status = Int(digits), (400...599).contains(status),
               let next = body.dropFirst(3).first, next == ":" || next == " " {
                statusCode = status
                body = body.dropFirst(4)
            }
        }
        var rawBody = String(body).trimmed
        var parsedJSON = JSONValue.parse(rawBody)
        if parsedJSON == nil, let leading = leadingJSONObject(in: rawBody) {
            rawBody = leading.body
            parsedJSON = leading.json
        }
        if statusCode == 0, let json = parsedJSON,
           let status = (json.array?.first ?? json)["error"]?["code"]?.int, (400...599).contains(status) {
            statusCode = status
        }
        return friendlyError(endpoint: endpoint, rawBody: rawBody, statusCode: statusCode)
    }

    /// The first complete JSON object `raw` starts with, when trailing metadata keeps the whole
    /// body from parsing as one JSON value.
    private nonisolated static func leadingJSONObject(in raw: String) -> (body: String, json: JSONValue)? {
        let bytes = raw.utf8
        guard bytes.first == UInt8(ascii: "{") else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        for index in bytes.indices {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") {
                depth += 1
            } else if byte == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 {
                    let candidate = String(decoding: bytes[...index], as: UTF8.self)
                    guard let json = JSONValue.parse(candidate), case .object = json else { return nil }
                    return (candidate, json)
                }
            }
        }
        return nil
    }

    private nonisolated static func friendlyError(endpoint: BYOKEndpoint, rawBody: String, statusCode: Int) -> String {
        let summary = WireErrorBody.message(in: rawBody)
        return friendlyError(
            endpoint: endpoint,
            message: summary.isEmpty ? rawBody : summary,
            statusCode: statusCode,
            businessCode: extractBusinessCode(from: rawBody)
        )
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

        // Z.ai Coding Plan business codes (often returned inside HTTP 429 or 400/401 payloads).
        if endpoint.presetKind == .zai {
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
