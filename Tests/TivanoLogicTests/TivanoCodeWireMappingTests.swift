import Foundation
import Testing

@Suite("TivanoCodeWireMapping")
struct TivanoCodeWireMappingTests {
    private static func config(_ endpoint: BYOKEndpoint, _ model: ModelSpec) -> JSONValue {
        TivanoCodePiModels.modelConfig(endpoint: endpoint, spec: model, sessionID: "offline")
    }

    private static func preset(_ endpoint: BYOKEndpoint, _ id: String) throws -> ModelSpec {
        try #require(
            endpoint.models.first(where: { $0.id == id }),
            "Missing preset \(endpoint.id)/\(id)"
        )
    }

    private static func model(_ id: String) -> ModelSpec {
        ModelSpec(id: id, name: id, reasoningEfforts: TivanoCodePiModels.thinkingLevels)
    }

    @Test("Anthropic, MiniMax, and Kimi Code preset models use non-adaptive thinking budgets")
    func anthropicMiniMaxKimiNonAdaptiveThinkingBudgets() {
        let anthropic = BYOKCatalog.anthropicTemplate()
        let budgets: JSONValue = [
            "minimal": 1024,
            "low": 2048,
            "medium": 8192,
            "high": 16384,
            "xhigh": 32768,
            "max": 32768,
        ]
        for endpoint in [anthropic, BYOKCatalog.minimaxTemplate(), BYOKCatalog.kimiCodeTemplate()] {
            #expect(!endpoint.models.isEmpty, "Expected preset models for \(endpoint.id)")
            for spec in endpoint.models {
                let c = Self.config(endpoint, spec)
                #expect(c["compat"]?["forceAdaptiveThinking"]?.bool == false, "\(endpoint.id)/\(spec.id)")
                #expect(c["wire"]?["thinkingBudgets"] == budgets, "\(endpoint.id)/\(spec.id)")
            }
        }
    }

    @Test("Anthropic, OpenCode Go/Zen, and Command Code map adaptive Claude models and reasoningOff modes")
    func adaptiveThinkingAndReasoningOffModesAcrossGateways() {
        let anthropic = BYOKCatalog.anthropicTemplate()
        let claudeModels: [(id: String, mode: String)] = [
            ("claude-opus-4-7", "omit"),
            ("claude-opus-4.8", "omit"),
            ("claude-sonnet-5", "omit"),
            ("claude-opus-5-5", "adaptive"),
            ("claude-sonnet-5.5", "between_tools"),
            ("claude-fable-5", "adaptive"),
            ("claude-mythos-5", "adaptive"),
            ("claude-5.1", "omit"),
        ]
        let endpoints = [
            anthropic,
            BYOKCatalog.opencodeGoTemplate(),
            BYOKCatalog.opencodeZenTemplate(),
            BYOKCatalog.commandCodeTemplate(),
        ]
        for endpoint in endpoints {
            for (id, mode) in claudeModels {
                var spec = Self.model("vendor/" + id)
                spec.wireProtocolOverride = .anthropicMessages
                let c = Self.config(endpoint, spec)
                #expect(c["compat"]?["forceAdaptiveThinking"]?.bool == true, "\(endpoint.id)/\(id)")
                #expect(c["wire"]?["thinkingBudgets"] == Optional<JSONValue>.none, "\(endpoint.id)/\(id)")
                #expect(c["wire"]?["reasoningOff"]?.string == mode, "\(endpoint.id)/\(id)")
                #expect(
                    c["compat"]?["supportsEagerToolInputStreaming"]?.bool == (endpoint.id == anthropic.id),
                    "\(endpoint.id)/\(id)"
                )
                #expect(c["authHeader"]?.bool == false, "\(endpoint.id)/\(id)")
                #expect(c["wire"]?["bearerOnly"] == Optional<JSONValue>.none, "\(endpoint.id)/\(id)")
            }
        }
    }

    @Test("Stale persisted useBearerAuth keeps OpenCode Go/Zen on x-api-key while Command Code keeps Bearer")
    func staleUseBearerAuthOverrideBehavior() {
        // Even if an older saved OpenCode Go/Zen endpoint persisted `useBearerAuth = true` on a Claude model,
        // OpenCode `/v1/messages` requires `x-api-key` (never Bearer-only), while Command Code GOAT keeps Bearer.
        let endpoints = [
            BYOKCatalog.opencodeGoTemplate(),
            BYOKCatalog.opencodeZenTemplate(),
            BYOKCatalog.commandCodeTemplate(),
        ]
        for var endpoint in endpoints {
            var spec = Self.model("claude-haiku-5-5")
            spec.wireProtocolOverride = .anthropicMessages
            var staleCompat = WireCompat()
            staleCompat.useBearerAuth = true
            spec.compatOverride = staleCompat
            let c = Self.config(endpoint, spec)
            let isCommandCode = endpoint.presetKind == .commandCode
            #expect(c["authHeader"]?.bool == isCommandCode, "\(endpoint.id)")
            #expect((c["wire"]?["bearerOnly"]?.bool == true) == isCommandCode, "\(endpoint.id)")

            endpoint.wireProtocol = .anthropicMessages
            endpoint.compat.useBearerAuth = true
            let fixed = Self.config(endpoint, Self.model("claude-haiku-5-5"))
            #expect(fixed["authHeader"]?.bool == isCommandCode, "\(endpoint.id)-fixed")
            #expect((fixed["wire"]?["bearerOnly"]?.bool == true) == isCommandCode, "\(endpoint.id)-fixed")
        }
    }

    @Test("Kimi Code gateway honors useBearerAuth and case-insensitive extraHeaders Authorization precedence")
    func kimiGatewayBearerAndExtraHeadersAuthorizationPrecedence() throws {
        var gateway = BYOKCatalog.kimiCodeTemplate()
        gateway.compat.useBearerAuth = true
        let kimi = try Self.preset(gateway, "kimi-for-coding")
        #expect(Self.config(gateway, kimi)["authHeader"]?.bool == true)

        gateway.compat.extraHeaders["aUtHoRiZaTiOn"] = "fixture"
        let owned = Self.config(gateway, kimi)
        #expect(owned["authHeader"]?.bool == false)
        #expect(owned["wire"]?["bearerOnly"]?.bool == true)
    }

    @Test("OpenAI chat wire mapping sets maxTokensField, compat flags, reasoningOff, and thinkingLevelMap")
    func openAIChatWireMapping() throws {
        var chat = BYOKCatalog.openAITemplate()
        chat.compat.maxTokensField = .maxTokens
        chat.compat.supportsParallelToolCalls = false
        chat.compat.supportsToolStream = true

        for id in ["o1", "o3-mini", "o4-mini", "gpt-5", "gpt-6-sol", "gpt-6.3-astra"] {
            let c = Self.config(chat, Self.model("vendor/" + id))
            #expect(c["compat"]?["maxTokensField"]?.string == "max_completion_tokens", "\(id)")
            #expect(c["compat"]?["supportsStore"]?.bool == false, "\(id)")
            #expect(c["compat"]?["promptCacheKeyMode"]?.string == "disabled", "\(id)")
            #expect(c["compat"]?["zaiToolStream"]?.bool == true, "\(id)")
            #expect(c["wire"]?["parallelToolCalls"]?.bool == false, "\(id)")
            #expect(c["wire"]?["reasoningOff"]?.string == "omit", "\(id)")
            #expect(
                c["model"]?["thinkingLevelMap"]?["max"]?.string == (id == "gpt-6.3-astra" ? "max" : "xhigh"),
                "\(id)"
            )
        }

        #expect(Self.config(chat, Self.model("other"))["compat"]?["maxTokensField"]?.string == "max_tokens")

        chat.compat.maxTokensField = .omit
        #expect(Self.config(chat, Self.model("gpt-5"))["omitMaxTokens"]?.bool == true)

        var explicit = try Self.preset(chat, "gpt-5.4")
        explicit.reasoningEfforts.append("none")
        #expect(Self.config(chat, explicit)["wire"]?["reasoningOff"]?.string == "none")

        explicit.id = "gpt-5"
        #expect(Self.config(chat, explicit)["wire"]?["reasoningOff"]?.string == "omit")

        for format in [WireCompat.ThinkingFormat.none, .anthropic] {
            chat.compat.thinkingFormat = format
            #expect(Self.config(chat, explicit)["compat"]?["supportsReasoningEffort"]?.bool == false, "\(format.rawValue)")
        }
    }

    @Test("OpenRouter maps forced reasoning models to omit and others to nestedNone")
    func openRouterReasoningOff() {
        let router = BYOKCatalog.openRouterTemplate()
        #expect(Self.config(router, Self.model("vendor/o3"))["wire"]?["reasoningOff"]?.string == "omit")
        #expect(Self.config(router, Self.model("vendor/other"))["wire"]?["reasoningOff"]?.string == "nestedNone")
    }

    @Test("Z.ai, Z.ai Standard, and DeepSeek map supportsReasoningEffort, reasoningOff, and thinkingLevelMap")
    func zaiAndDeepSeekReasoningMapping() throws {
        let endpoints = [
            BYOKCatalog.zaiEndpoint(region: .global),
            BYOKCatalog.zaiStandardTemplate(),
            BYOKCatalog.deepSeekEndpoint(),
        ]
        for endpoint in endpoints {
            let deep = endpoint.id == "deepseek"
            var spec = try Self.preset(endpoint, deep ? "deepseek-v4-pro" : "glm-5.3")
            spec.reasoningEfforts = TivanoCodePiModels.thinkingLevels
            let c = Self.config(endpoint, spec)
            #expect(c["compat"]?["supportsReasoningEffort"]?.bool == true, "\(endpoint.id)")
            #expect(c["wire"]?["reasoningOff"]?.string == (deep ? "disabled" : "omit"), "\(endpoint.id)")
            let map = c["model"]?["thinkingLevelMap"]
            #expect(map?["minimal"]?.string == "low", "\(endpoint.id)")
            #expect(map?["medium"]?.string == "high", "\(endpoint.id)")
            #expect(map?["xhigh"]?.string == "max", "\(endpoint.id)")
        }
    }

    @Test("Moonshot kimi-k2.5 uses openai thinkingFormat with supportsReasoningEffort")
    func moonshotKimiK25ThinkingFormat() throws {
        let moon = BYOKCatalog.moonshotTemplate()
        let moonConfig = Self.config(moon, try Self.preset(moon, "kimi-k2.5"))
        #expect(moonConfig["compat"]?["supportsReasoningEffort"]?.bool == true)
        // OpenAIChatTransport.swift:690 sent Moonshot only `reasoning_effort`, no `thinking` object.
        #expect(moonConfig["compat"]?["thinkingFormat"]?.string == "openai")
    }

    @Test("Meta muse-ember-1.0 and muse-wonder-1.0 disable promptCacheKeyMode and preserve xhigh/max thinking levels")
    func metaMuseEmberAndWonderMapping() throws {
        let meta = BYOKCatalog.metaEndpoint()
        for id in ["muse-ember-1.0", "muse-wonder-1.0"] {
            let spec = try Self.preset(meta, id)
            let c = Self.config(meta, spec)
            #expect(c["compat"]?["promptCacheKeyMode"]?.string == "disabled", "\(id)")
            for level in ["xhigh", "max"] {
                #expect(TivanoCodePiModels.thinkingLevel(forEffort: level, spec: spec) == level, "\(id)/\(level)")
                #expect(c["model"]?["thinkingLevelMap"]?[level]?.string == level, "\(id)/\(level)")
            }
        }
    }
}
