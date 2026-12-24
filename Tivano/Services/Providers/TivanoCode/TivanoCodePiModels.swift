import Foundation

/// Maps a BYOK endpoint and model to the runtime's `ModelConfig` (wire protocol v1, see
/// `docs/architecture/tivano-code-runtime.md`): the Pi model the Tivano Code runtime
/// registers for the session, with Pi's per-API compat object derived from `WireCompat`.
enum TivanoCodePiModels {
    /// Pi's thinking levels, lowest first.
    nonisolated static let thinkingLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    nonisolated static func modelConfig(endpoint: BYOKEndpoint, spec: ModelSpec, sessionID: String? = nil) -> JSONValue {
        let wireProtocol = spec.wireProtocolOverride ?? endpoint.wireProtocol
        let compat = spec.compatOverride ?? endpoint.compat
        let reasoning = !spec.reasoningEfforts.isEmpty
        let id = spec.id.trimmed.lowercased()
        let bare = String(id.split(separator: "/").last ?? "")
        let host = URL(string: WireURL.normalizedBaseURL(endpoint.baseURL))?.host?.lowercased() ?? ""
        let messages = wireProtocol == .anthropicMessages
        let adaptive = messages && usesAdaptiveThinking(id)
        let gateway = messages && host != "api.anthropic.com"
        // OpenCode Go/Zen `/v1/messages` requires `x-api-key` and rejects Bearer-only auth,
        // even when an older saved endpoint persisted `useBearerAuth = true` on a Claude model.
        let bearer = (messages && WireURL.isOpenCodeHost(endpoint.baseURL)) ? false : compat.useBearerAuth
        let meta = wireProtocol == .openAIResponses && (host == "meta.ai" || host.hasSuffix(".meta.ai"))
        let format = compat.thinkingFormat
        // Images go to the model only where the catalogue says it can see them.
        let input: [JSONValue] = spec.supportsVision ? [.string("text"), .string("image")] : [.string("text")]

        var model: [String: JSONValue] = [
            "id": .string(spec.id),
            "name": .string(spec.name),
            "reasoning": .bool(reasoning),
            "input": .array(input),
            "contextWindow": .int(spec.contextWindow),
            "maxTokens": .int(spec.maxOutputTokens),
        ]
        // Without reasoning efforts there is nothing to map; Pi then offers no levels.
        if reasoning {
            var map: [String: JSONValue] = [:]
            for level in thinkingLevels {
                var effort = effortString(forLevel: level, efforts: spec.reasoningEfforts)
                if adaptive, effort == "minimal" {
                    effort = "low"
                } else if wireProtocol == .openAIChat, format == .zai || format == .deepseek {
                    switch effort {
                    case "minimal": effort = "low"
                    case "medium": effort = "high"
                    case "xhigh": effort = "max"
                    default: break
                    }
                } else if !messages, !meta, effort == "max", isOpenAI(bare), !bare.hasPrefix("gpt-6.3-astra") {
                    // OpenAIResponsesTransport.swift:645 and OpenAIChatTransport.swift:699
                    effort = "xhigh"
                }
                map[level] = .optional(effort)
            }
            model["thinkingLevelMap"] = .object(map)
        }

        // The standard headers Tivano sends itself, retaining the original extra header names and
        // values for the runtime even if URLRequest normalizes them.
        var request = URLRequest(url: URL(fileURLWithPath: "/"))
        WireURL.applyStandardHeaders(to: &request, baseURL: endpoint.baseURL, sessionID: sessionID, compat: compat)
        var headers = compat.extraHeaders
        for name in ["User-Agent", "x-opencode-session"] where !WireURL.hasHeader(name, in: headers) {
            headers[name] = request.value(forHTTPHeaderField: name)
        }

        let ownsAuthorization = WireURL.hasHeader("Authorization", in: headers)
        var wire: [String: JSONValue] = [:]
        if messages {
            if bearer || ownsAuthorization { wire["bearerOnly"] = true }
            if gateway { wire["stripMessageExtras"] = true }
            if reasoning {
                // AnthropicMessagesTransport.swift:619 — some models cannot turn thinking off.
                if ["opus-5-5", "opus-5.5", "fable-5", "mythos-5"].contains(where: id.contains) {
                    wire["reasoningOff"] = "adaptive"
                } else if id.contains("sonnet-5-5") || id.contains("sonnet-5.5") {
                    wire["reasoningOff"] = "between_tools"
                } else {
                    wire["reasoningOff"] = "omit"
                }
                if !adaptive {
                    wire["thinkingBudgets"] = [
                        "minimal": 1024, "low": 2048, "medium": 8192,
                        "high": 16384, "xhigh": 32768, "max": 32768,
                    ]
                }
            }
        } else {
            if !compat.supportsParallelToolCalls { wire["parallelToolCalls"] = false }
            if reasoning {
                wire["reasoningOff"] = .string(reasoningOff(bare, format: format, efforts: spec.reasoningEfforts))
            }
        }

        var config: [String: JSONValue] = [
            // One provider per endpoint, so two endpoints serving the same model id never collide.
            "provider": .string("tivano-" + endpoint.id),
            "api": .string(apiName(wireProtocol)),
            "baseUrl": .string(sdkBaseURL(endpoint.baseURL, for: wireProtocol)),
            "headers": .object(headers.mapValues(JSONValue.string)),
            // `useBearerAuth`: the key goes in `Authorization: Bearer` (Anthropic-style gateways that want it).
            "authHeader": .bool(bearer && !ownsAuthorization),
            "compat": compatObject(compat, for: wireProtocol, bare: bare, adaptive: adaptive, gateway: gateway),
            "model": .object(model),
        ]
        if !wire.isEmpty { config["wire"] = .object(wire) }
        if wireProtocol == .openAIChat, compat.maxTokensField == .omit {
            config["omitMaxTokens"] = .bool(true)
        }
        return .object(config)
    }

    /// The model on Gemini's own API, which takes the uploaded videos a prompt refers to
    /// (`GeminiFiles`); the endpoint itself speaks Gemini's OpenAI-compatible protocol.
    nonisolated static func geminiModelConfig(endpoint: BYOKEndpoint, spec: ModelSpec) throws -> JSONValue {
        let compat = spec.compatOverride ?? endpoint.compat
        let reasoning = !spec.reasoningEfforts.isEmpty
        var model: [String: JSONValue] = [
            "id": .string(spec.id),
            "name": .string(spec.name),
            "reasoning": .bool(reasoning),
            "input": .array([.string("text"), .string("image")]),
            "contextWindow": .int(spec.contextWindow),
            "maxTokens": .int(spec.maxOutputTokens),
        ]
        if reasoning {
            // Pi derives Gemini's level or budget from its own level names, so the map only hides
            // what the model does not take.
            model["thinkingLevelMap"] = .object(Dictionary(uniqueKeysWithValues: thinkingLevels.map { level in
                (level, effortString(forLevel: level, efforts: spec.reasoningEfforts) == nil ? .null : .string(level))
            }))
        }
        return [
            // Apart from the endpoint's own provider, whose models speak its configured protocol.
            "provider": .string("tivano-" + endpoint.id + "-gemini"),
            "api": .string("google-generative-ai"),
            "baseUrl": .string(try GeminiFiles.apiBaseURL(from: endpoint.baseURL)),
            "headers": .object(compat.extraHeaders.mapValues(JSONValue.string)),
            "authHeader": .bool(compat.useBearerAuth),
            "compat": .object([:]),
            "model": .object(model),
        ]
    }

    /// Keep the picker level even when multiple levels send the same effort.
    nonisolated static func thinkingLevel(forEffort effort: String?, spec: ModelSpec) -> String? {
        guard let effort, spec.reasoningEfforts.contains(effort) else { return nil }
        if ["none", "disabled"].contains(effort) { return "off" }
        if effort == "extra-high" { return "xhigh" }
        return thinkingLevels.contains(effort) ? effort : nil
    }

    private nonisolated static func effortString(forLevel level: String, efforts: [String]) -> String? {
        if efforts.contains(level) { return level }
        if level == "xhigh", efforts.contains("extra-high") { return "xhigh" }
        if level == "off" { return ["none", "disabled"].first { efforts.contains($0) } }
        return nil
    }

    private nonisolated static func isOpenAI(_ bare: String) -> Bool {
        ["gpt-", "o1", "o3", "o4", "codex-"].contains(where: bare.hasPrefix)
    }

    // OpenAIChatTransport.swift:640–739 — disabled, omitted and explicit none differ by route.
    private nonisolated static func reasoningOff(
        _ bare: String, format: WireCompat.ThinkingFormat, efforts: [String]
    ) -> String {
        switch format {
        case .openAIReasoningEffort:
            let acceptsNone = ["gpt-5.2", "gpt-5.4", "gpt-6-sol", "gpt-6-luna", "gpt-6.1-terra"]
            return efforts.contains("none") && !efforts.contains("off")
                && (!isOpenAI(bare) || acceptsNone.contains(where: bare.hasPrefix)) ? "none" : "omit"
        case .openRouterReasoning:
            let forced = ["opus-5-5", "opus-5.5", "fable-5", "mythos-5", "gemini-4",
                          "glm-5.3", "glm-5.4", "gpt-6-astra", "gpt-6.3-astra"]
            return forced.contains(where: bare.contains)
                || ["o1", "o3", "o4", "gpt-6.1-sol", "gpt-6.2"].contains(where: bare.hasPrefix)
                ? "omit" : "nestedNone"
        case .zai:
            let major = Int(bare.dropFirst(4).prefix(while: { $0.isNumber })) ?? 0
            return bare.hasPrefix("glm-") && major >= 5 ? "omit" : "disabled"
        case .deepseek: return "disabled"
        case .none, .anthropic: return "omit"
        }
    }

    // AnthropicMessagesTransport.swift:572,779 — aliases and versioned Claude ids.
    private nonisolated static func usesAdaptiveThinking(_ id: String) -> Bool {
        if ["4-7", "4.7", "4-8", "4.8", "sonnet-5", "opus-5", "haiku-5", "fable-5", "mythos-5"]
            .contains(where: id.contains) { return true }
        guard let bare = id.split(separator: "/").last, let range = bare.range(of: "claude") else { return false }
        let tokens = bare[range.upperBound...].split { "-_:@".contains($0) }
        func number(_ token: Substring) -> Int? {
            guard token.count <= 2, token.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(token)
        }
        for (index, token) in tokens.enumerated() {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard let major = number(parts[0]) else { continue }
            let minor: Int
            if parts.count == 1 {
                minor = index + 1 < tokens.count ? number(tokens[index + 1]) ?? 0 : 0
            } else if parts.count == 2, let value = number(parts[1]) {
                minor = value
            } else { continue }
            return major >= 5 || (major == 4 && minor >= 7)
        }
        return false
    }

    private nonisolated static func apiName(_ wireProtocol: WireProtocol) -> String {
        switch wireProtocol {
        case .openAIChat: "openai-completions"
        case .openAIResponses: "openai-responses"
        case .anthropicMessages: "anthropic-messages"
        }
    }

    /// The base URL as Pi's SDK clients take it: they append `/chat/completions`, `/responses`
    /// or `/v1/messages` themselves, while a Tivano endpoint may name the full path (the
    /// model list accepts both), so the request lands on the same URL either way.
    private nonisolated static func sdkBaseURL(_ raw: String, for wireProtocol: WireProtocol) -> String {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        func dropSuffix(_ suffix: String) {
            if url.hasSuffix(suffix) { url.removeLast(suffix.count) }
        }
        switch wireProtocol {
        case .openAIChat:
            dropSuffix("/chat/completions")
        case .openAIResponses:
            dropSuffix("/responses")
        case .anthropicMessages:
            dropSuffix("/messages")
            dropSuffix("/v1")
        }
        return url
    }

    private nonisolated static func compatObject(
        _ compat: WireCompat, for wireProtocol: WireProtocol, bare: String,
        adaptive: Bool, gateway: Bool
    ) -> JSONValue {
        var fields: [String: JSONValue] = [:]
        switch wireProtocol {
        case .openAIChat:
            fields["supportsStore"] = false
            fields["promptCacheKeyMode"] = "disabled"
            fields["zaiToolStream"] = .bool(compat.supportsToolStream)
            // `omit` sends no output cap at all; Pi's default field is left alone then.
            switch compat.maxTokensField {
            case .maxTokens:
                let modern = ["o1", "o3", "o4", "gpt-5", "gpt-6"].contains(where: bare.hasPrefix)
                fields["maxTokensField"] = modern ? "max_completion_tokens" : "max_tokens"
            case .maxCompletionTokens: fields["maxTokensField"] = .string("max_completion_tokens")
            case .omit: break
            }
            fields["supportsDeveloperRole"] = .bool(compat.systemRole == .developer)
            fields["supportsUsageInStreaming"] = .bool(compat.supportsStreamUsage)
            // Explicit, because Pi turns it off by host for Z.ai and Moonshot, which take the effort.
            fields["supportsReasoningEffort"] = .bool(compat.thinkingFormat != .none && compat.thinkingFormat != .anthropic)
            switch compat.thinkingFormat {
            case .openAIReasoningEffort: fields["thinkingFormat"] = "openai"
            case .openRouterReasoning: fields["thinkingFormat"] = "openrouter"
            case .deepseek: fields["thinkingFormat"] = "deepseek"
            case .zai: fields["thinkingFormat"] = "zai"
            case .none, .anthropic: fields["thinkingFormat"] = "openai"
            }
            // Providers that reject an assistant turn without its `reasoning_content` (DeepSeek, Kimi…).
            fields["requiresReasoningContentOnAssistantMessages"] = .bool(compat.reasoningReplay == .reasoningContent)
            // Providers that need an assistant message between a tool result and the next user message.
            fields["requiresAssistantAfterToolResult"] = .bool(compat.requiresStrictToolOrdering)
        case .openAIResponses:
            fields["supportsDeveloperRole"] = .bool(compat.systemRole == .developer)
            fields["promptCacheKeyMode"] = "disabled"
            fields["supportsMaxOutputTokens"] = .bool(compat.maxTokensField != .omit)
        case .anthropicMessages:
            fields["forceAdaptiveThinking"] = .bool(adaptive)
            fields["supportsEagerToolInputStreaming"] = .bool(!gateway)
            // Gateways without prompt caching reject `cache_control` on tool definitions.
            fields["supportsCacheControlOnTools"] = .bool(compat.supportsPromptCache)
        }
        return .object(fields)
    }
}
