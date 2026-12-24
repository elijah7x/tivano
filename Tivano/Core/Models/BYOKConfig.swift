import Foundation

enum WireProtocol: String, Codable, CaseIterable, Hashable, Sendable {
    case openAIChat
    case anthropicMessages
    case openAIResponses
}

enum BuiltInPresetKind: String, Codable, CaseIterable, Hashable, Sendable {
    case deepseek
    case meta
    case zai
    case zaiStandard
    case anthropic
    case openai
    case openrouter
    case gemini
    case xai
    case moonshot
    case kimiCode
    case minimax
    case qwen
    case qwenCoding
    case opencodeGo
    case opencodeZen
    case commandCode
    case ollamaCloud
    case ollama
}

enum AuthSource: Codable, Hashable, Sendable {
    case keychain(account: String)
    case env(variable: String)
    case none

    private enum CodingKeys: String, CodingKey {
        case kind
        case account
        case variable
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "keychain":
            self = .keychain(account: try container.decode(String.self, forKey: .account))
        case "env":
            self = .env(variable: try container.decode(String.self, forKey: .variable))
        case "none":
            self = .none
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown auth source kind: \(kind)"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .keychain(let account):
            try container.encode("keychain", forKey: .kind)
            try container.encode(account, forKey: .account)
        case .env(let variable):
            try container.encode("env", forKey: .kind)
            try container.encode(variable, forKey: .variable)
        case .none:
            try container.encode("none", forKey: .kind)
        }
    }
}

struct WireCompat: Codable, Hashable, Sendable {
    enum MaxTokensField: String, Codable, Hashable, Sendable {
        case maxTokens
        case maxCompletionTokens
        case omit
    }

    enum SystemRole: String, Codable, Hashable, Sendable {
        case system
        case developer
    }

    enum ThinkingFormat: String, Codable, Hashable, Sendable {
        case none
        case openAIReasoningEffort
        case openRouterReasoning
        case deepseek
        case zai
        case anthropic

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            self = Self(rawValue: raw) ?? .none
        }
    }

    enum ReasoningReplay: String, Codable, Hashable, Sendable {
        case none
        case reasoningContent
        case reasoning
        case anthropicSignature
        case openAIEncrypted

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            self = Self(rawValue: raw) ?? .none
        }
    }

    var maxTokensField: MaxTokensField = .maxTokens
    var systemRole: SystemRole = .system
    var supportsStreamUsage: Bool = true
    var thinkingFormat: ThinkingFormat = .openAIReasoningEffort
    var reasoningReplay: ReasoningReplay = .none
    var supportsToolStream: Bool = false
    var supportsPromptCache: Bool = true
    var requiresStrictToolOrdering: Bool = false
    var supportsParallelToolCalls: Bool = true
    var extraHeaders: [String: String] = [:]
    var useBearerAuth: Bool = false

    init(
        maxTokensField: MaxTokensField = .maxTokens,
        systemRole: SystemRole = .system,
        supportsStreamUsage: Bool = true,
        thinkingFormat: ThinkingFormat = .openAIReasoningEffort,
        reasoningReplay: ReasoningReplay = .none,
        supportsToolStream: Bool = false,
        supportsPromptCache: Bool = true,
        requiresStrictToolOrdering: Bool = false,
        supportsParallelToolCalls: Bool = true,
        extraHeaders: [String: String] = [:],
        useBearerAuth: Bool = false
    ) {
        self.maxTokensField = maxTokensField
        self.systemRole = systemRole
        self.supportsStreamUsage = supportsStreamUsage
        self.thinkingFormat = thinkingFormat
        self.reasoningReplay = reasoningReplay
        self.supportsToolStream = supportsToolStream
        self.supportsPromptCache = supportsPromptCache
        self.requiresStrictToolOrdering = requiresStrictToolOrdering
        self.supportsParallelToolCalls = supportsParallelToolCalls
        self.extraHeaders = extraHeaders
        self.useBearerAuth = useBearerAuth
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maxTokensField = container.value(.maxTokensField, default: .maxTokens)
        systemRole = container.value(.systemRole, default: .system)
        supportsStreamUsage = container.value(.supportsStreamUsage, default: true)
        thinkingFormat = container.value(.thinkingFormat, default: .openAIReasoningEffort)
        reasoningReplay = container.value(.reasoningReplay, default: .none)
        supportsToolStream = container.value(.supportsToolStream, default: false)
        supportsPromptCache = container.value(.supportsPromptCache, default: true)
        requiresStrictToolOrdering = container.value(.requiresStrictToolOrdering, default: false)
        supportsParallelToolCalls = container.value(.supportsParallelToolCalls, default: true)
        extraHeaders = container.value(.extraHeaders, default: [:])
        useBearerAuth = container.value(.useBearerAuth, default: false)
    }
}

struct ModelSpec: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var detail: String? = nil
    var contextWindow: Int = 128_000
    var maxOutputTokens: Int = 16_384
    var maxOutputTokensSource: String? = nil
    var supportsVision: Bool = false
    var reasoningEfforts: [String] = []
    var defaultEffort: String? = nil
    var reasoningEffortSource: String? = nil
    var isDefault: Bool = false
    var isCustom: Bool = false
    var compatOverride: WireCompat? = nil
    var wireProtocolOverride: WireProtocol? = nil

    init(
        id: String,
        name: String,
        detail: String? = nil,
        contextWindow: Int = 128_000,
        maxOutputTokens: Int = 16_384,
        maxOutputTokensSource: String? = nil,
        supportsVision: Bool = false,
        reasoningEfforts: [String] = [],
        defaultEffort: String? = nil,
        reasoningEffortSource: String? = nil,
        isDefault: Bool = false,
        isCustom: Bool = false,
        compatOverride: WireCompat? = nil,
        wireProtocolOverride: WireProtocol? = nil
    ) {
        self.id = id
        self.name = name
        self.detail = detail
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.maxOutputTokensSource = maxOutputTokensSource
        self.supportsVision = supportsVision
        self.reasoningEfforts = reasoningEfforts
        self.defaultEffort = defaultEffort
        self.reasoningEffortSource = reasoningEffortSource
        self.isDefault = isDefault
        self.isCustom = isCustom
        self.compatOverride = compatOverride
        self.wireProtocolOverride = wireProtocolOverride
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = container.value(.name, default: id)
        detail = container.value(.detail, default: nil)
        contextWindow = container.value(.contextWindow, default: 128_000)
        maxOutputTokens = container.value(.maxOutputTokens, default: 16_384)
        maxOutputTokensSource = container.value(.maxOutputTokensSource, default: nil)
        supportsVision = container.value(.supportsVision, default: false)
        reasoningEfforts = container.value(.reasoningEfforts, default: [])
        defaultEffort = container.value(.defaultEffort, default: nil)
        reasoningEffortSource = container.value(.reasoningEffortSource, default: nil)
        isDefault = container.value(.isDefault, default: false)
        isCustom = container.value(.isCustom, default: false)
        compatOverride = container.value(.compatOverride, default: nil)
        wireProtocolOverride = container.value(.wireProtocolOverride, default: nil)
    }
}

struct BYOKEndpoint: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var presetKind: BuiltInPresetKind? = nil
    var baseURL: String
    var wireProtocol: WireProtocol
    var autoRouteProtocol: Bool = false
    var auth: AuthSource
    var compat: WireCompat = .init()
    var models: [ModelSpec] = []
    var isEnabled: Bool = true
    var autoDiscoverModels: Bool = true

    init(
        id: String,
        name: String,
        presetKind: BuiltInPresetKind? = nil,
        baseURL: String,
        wireProtocol: WireProtocol,
        autoRouteProtocol: Bool = false,
        auth: AuthSource,
        compat: WireCompat = .init(),
        models: [ModelSpec] = [],
        isEnabled: Bool = true,
        autoDiscoverModels: Bool = true
    ) {
        self.id = id
        self.name = name
        self.presetKind = presetKind
        self.baseURL = baseURL
        self.wireProtocol = wireProtocol
        self.autoRouteProtocol = autoRouteProtocol
        self.auth = auth
        self.compat = compat
        self.models = models
        self.isEnabled = isEnabled
        self.autoDiscoverModels = autoDiscoverModels
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = container.value(.name, default: id)
        presetKind = container.value(.presetKind, default: nil)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        wireProtocol = container.value(.wireProtocol, default: .openAIChat)
        autoRouteProtocol = container.value(.autoRouteProtocol, default: false)
        auth = container.value(.auth, default: .none)
        compat = container.value(.compat, default: .init())
        models = container.value(.models, default: [Lenient<ModelSpec>]()).compactMap(\.value)
        isEnabled = container.value(.isEnabled, default: true)
        autoDiscoverModels = container.value(.autoDiscoverModels, default: true)
    }

    /// One-time forward migration bringing persisted built-in presets in line with updated
    /// template `WireCompat` defaults while leaving custom endpoints and user overrides intact.
    @discardableResult
    static func migrateBuiltInPresetCompat(_ endpoints: inout [BYOKEndpoint]) -> Bool {
        var changed = false
        for index in endpoints.indices {
            let endpoint = endpoints[index]
            guard endpoint.wireProtocol == .openAIChat,
                  let host = URL(string: endpoint.baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?
                    .host?
                    .lowercased() else {
                continue
            }
            switch endpoint.presetKind {
            case .openrouter:
                let isOpenRouterHost = host == "openrouter.ai" || host.hasSuffix(".openrouter.ai")
                if isOpenRouterHost, endpoint.compat.thinkingFormat == .none {
                    endpoints[index].compat.thinkingFormat = .openRouterReasoning
                    changed = true
                }
            case .openai:
                if host == "api.openai.com", endpoint.compat.maxTokensField == .maxTokens {
                    endpoints[index].compat.maxTokensField = .maxCompletionTokens
                    changed = true
                }
            default:
                break
            }
        }
        return changed
    }

    nonisolated func effectiveWireProtocol(for model: ModelSpec) -> WireProtocol {
        model.wireProtocolOverride ?? wireProtocol
    }

    nonisolated func effectiveCompat(for model: ModelSpec) -> WireCompat {
        model.compatOverride ?? compat
    }
}

struct BYOKModelRef: Hashable, Sendable {
    var endpointID: String
    var modelID: String

    var rawValue: String { endpointID + "/" + modelID }

    static func parse(_ raw: String?) -> BYOKModelRef? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let slash = trimmed.firstIndex(of: "/") else { return nil }
        let endpointID = String(trimmed[..<slash])
        let modelID = String(trimmed[trimmed.index(after: slash)...])
        guard !endpointID.isEmpty, !modelID.isEmpty else { return nil }
        return BYOKModelRef(endpointID: endpointID, modelID: modelID)
    }
}
