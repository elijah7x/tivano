import Foundation

enum DecisionWireFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case googleDecisions
    case openRouterDecisions
    case typeSafeSystemOne
    case openAIDecisions

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .googleDecisions: "Google Decisions"
        case .openRouterDecisions: "OpenRouter Decisions"
        case .typeSafeSystemOne: "TypeSafe System One"
        case .openAIDecisions: "OpenAI Decisions"
        }
    }
}

enum DecisionProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case googleAIStudio
    case openRouter
    case typesafe
    case openAI
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .googleAIStudio: "Google AI Studio"
        case .openRouter: "OpenRouter"
        case .typesafe: "TypeSafe (Jev)"
        case .openAI: "OpenAI"
        case .custom: "Custom"
        }
    }

    var defaultModel: String {
        switch self {
        case .googleAIStudio: "gemini-decision-2"
        case .openRouter: "google/gemini-decision-2"
        case .typesafe: "jev-latest"
        case .openAI: "gpt-6-luna"
        case .custom: ""
        }
    }

    var presetModels: [String] {
        switch self {
        case .googleAIStudio: ["gemini-decision-2", "gemini-decision-1"]
        case .openRouter: ["google/gemini-decision-2", "typesafe/jev-1.14", "openai/gpt-6-luna-decisions"]
        case .typesafe: ["jev-latest", "jev-preview", "jev-1.14.0"]
        case .openAI: ["gpt-6-luna"]
        case .custom: []
        }
    }

    var keychainAccount: String {
        switch self {
        case .googleAIStudio: "Decision Model API Key (google)"
        case .openRouter: "Decision Model API Key (openrouter)"
        case .typesafe: "TypeSafe API Key"
        case .openAI: "Decision Model API Key (openai)"
        case .custom: "Decision Model API Key (custom)"
        }
    }

    var envVar: String? {
        switch self {
        case .googleAIStudio: "GEMINI_API_KEY"
        case .openRouter: "OPENROUTER_API_KEY"
        case .typesafe: "TYPESAFE_API_KEY"
        case .openAI: "OPENAI_API_KEY"
        case .custom: nil
        }
    }

    var defaultEndpointURL: String {
        switch self {
        case .googleAIStudio: "https://generativelanguage.googleapis.com/v1beta/decisions"
        case .openRouter: "https://openrouter.ai/api/v1/decisions"
        case .typesafe: "https://api.typesafe.ai/v1/systemone"
        case .openAI: "https://api.openai.com/v1/decisions"
        case .custom: ""
        }
    }

    var wireFormat: DecisionWireFormat {
        switch self {
        case .googleAIStudio: .googleDecisions
        case .openRouter: .openRouterDecisions
        case .typesafe: .typeSafeSystemOne
        case .openAI: .openAIDecisions
        case .custom: .googleDecisions
        }
    }
}

struct DecisionModelConfig: Equatable, Hashable, Codable, Sendable {
    var provider: DecisionProviderKind = .googleAIStudio
    var modelID: String = DecisionProviderKind.googleAIStudio.defaultModel
    var customBaseURL: String = ""
    var customWireFormat: DecisionWireFormat = .googleDecisions

    init(
        provider: DecisionProviderKind = .googleAIStudio,
        modelID: String = DecisionProviderKind.googleAIStudio.defaultModel,
        customBaseURL: String = "",
        customWireFormat: DecisionWireFormat = .googleDecisions
    ) {
        self.provider = provider
        self.modelID = modelID
        self.customBaseURL = customBaseURL
        self.customWireFormat = customWireFormat
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case modelID
        case customBaseURL
        case customWireFormat
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let provider = try container.decodeIfPresent(DecisionProviderKind.self, forKey: .provider) ?? .googleAIStudio
        self.provider = provider
        self.modelID = try container.decodeIfPresent(String.self, forKey: .modelID) ?? provider.defaultModel
        self.customBaseURL = try container.decodeIfPresent(String.self, forKey: .customBaseURL) ?? ""
        self.customWireFormat = try container.decodeIfPresent(DecisionWireFormat.self, forKey: .customWireFormat) ?? .googleDecisions
    }

    var effectiveWireFormat: DecisionWireFormat {
        provider == .custom ? customWireFormat : provider.wireFormat
    }

    var resolvedModelID: String {
        let trimmed = modelID.trimmed
        return trimmed.isEmpty ? provider.defaultModel : trimmed
    }

    var resolvedEndpointURL: URL? {
        let raw = provider == .custom ? customBaseURL.trimmed : provider.defaultEndpointURL
        guard !raw.isEmpty,
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }

    var supportsImageInput: Bool {
        true
    }

    var supportsVideoInput: Bool {
        effectiveWireFormat == .googleDecisions
            && resolvedModelID.lowercased().contains("gemini-decision")
    }

    func isConfigured(apiKey: String) -> Bool {
        resolvedEndpointURL != nil
            && !resolvedModelID.isEmpty
            && (provider == .custom || !apiKey.trimmed.isEmpty)
    }
}

struct DecisionResolvedRuntimeConfig: Equatable, Sendable {
    let config: DecisionModelConfig
    let apiKey: String
}

enum DecisionMediaPart: Equatable, Sendable {
    case image(mimeType: String, base64: String, resolution: String? = "low")
    case video(mimeType: String, base64: String, resolution: String? = "low")
    case document(mimeType: String, base64: String)
}

enum DecisionInputPart: Equatable, Sendable {
    case text(String)
    case media(DecisionMediaPart)
}

struct DecisionChoiceOption: Equatable, Sendable {
    let key: String
    let description: String
}

enum DecisionQuestion: Equatable, Sendable {
    case noul(instructions: String, trueDescription: String? = nil, falseDescription: String? = nil)
    case choice(instructions: String, options: [DecisionChoiceOption])
    case score(instructions: String, levels: [String])
}

struct DecisionNamedQuestion: Equatable, Sendable {
    let id: String
    let question: DecisionQuestion
}

enum DecisionAnswer: Equatable, Sendable {
    case noul(probability: Double, confidence: Double)
    case choice(choice: String, confidence: Double, probabilities: [String: Double])
    case score(score: Double, confidence: Double, probabilities: [String: Double])
    case refusal
}

struct DecisionResponse: Equatable, Sendable {
    let model: String
    let answers: [String: DecisionAnswer]
    let inputTokens: Int?
    let outputTokens: Int?
    let latencyMs: Int
}

enum DecisionFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case unconfigured
    case invalidEndpoint
    case captureIsolated
    case blocked(String)
    case http(Int, String)
    case network(String)
    case invalidResponse(String)

    var description: String {
        switch self {
        case .unconfigured:
            "Decision model is not configured."
        case .invalidEndpoint:
            "Decision model endpoint URL is invalid."
        case .captureIsolated:
            "Decision model requests are disabled in isolated capture runs."
        case .blocked(let reason):
            "Decision model blocked the request: \(reason)"
        case .http(let status, let message):
            message.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(message)"
        case .network(let message):
            "Network error: \(message)"
        case .invalidResponse(let message):
            "Invalid decision response: \(message)"
        }
    }
}
