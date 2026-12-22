import Foundation

/// What an endpoint's HTTP API can fail with outside a turn: listing its models and, for
/// Gemini, uploading a video (`GeminiFiles`). Turns run in the Tivano Code runtime, whose
/// errors `BYOKCatalog.friendlyError(endpoint:runtimeError:)` reads.
enum WireError: Error, Sendable, LocalizedError {
    case authFailed(statusCode: Int, message: String)
    case httpError(statusCode: Int, rawBody: String)
    case transport(Error)

    var errorDescription: String? {
        switch self {
        case .authFailed(let statusCode, let message):
            return message.isEmpty ? "Authentication failed (HTTP \(statusCode))." : message
        case .httpError(let statusCode, let rawBody):
            let summary = WireErrorBody.message(in: rawBody)
            return summary.isEmpty ? "Request failed with HTTP \(statusCode)." : summary
        case .transport(let error):
            return error.localizedDescription
        }
    }

    /// The error for a non-2xx response.
    static func response(statusCode: Int, body: Data) -> WireError {
        let rawBody = String(decoding: body.prefix(16_384), as: UTF8.self)
        if statusCode == 401 || statusCode == 403 {
            return .authFailed(statusCode: statusCode, message: WireErrorBody.message(in: rawBody))
        }
        return .httpError(statusCode: statusCode, rawBody: rawBody)
    }
}

enum WireErrorBody {
    static func isOverloaded(_ rawBody: String) -> Bool {
        let markers = [
            "overloaded",
            "server_is_overloaded",
            "service_overloaded",
            "server_shutting_down",
            "backend_unavailable",
        ]
        return markers.contains { rawBody.localizedCaseInsensitiveContains($0) }
    }

    /// The provider's own sentence in an error body, or the start of the body itself.
    static func message(in rawBody: String) -> String {
        if let parsed = JSONValue.parse(rawBody) {
            let root = parsed.array?.first ?? parsed
            if let message = root["response"]?["error"]?["message"]?.string, !message.isEmpty {
                return message
            }
            if let message = root["response"]?["error"]?.string, !message.isEmpty {
                return message
            }
            if let message = root["error"]?["message"]?.string, !message.isEmpty {
                return message
            }
            if let message = root["error"]?.string, !message.isEmpty {
                return message
            }
            if let message = root["message"]?.string, !message.isEmpty {
                return message
            }
        }
        let trimmed = rawBody.trimmed
        return trimmed.isEmpty ? "" : String(trimmed.prefix(500))
    }
}

enum WireURL {
    private nonisolated static let defaultUserAgent: String = {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?.trimmed ?? ""
        let version = raw.isEmpty ? "1.0" : raw
        return "Tivano/\(version)"
    }()

    private nonisolated static let fallbackOpenCodeSessionID = "tivano-\(UUID().uuidString.lowercased())"

    static func normalizedBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmed
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    static func hasHeader(_ name: String, in headers: [String: String]) -> Bool {
        headers.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func applyExtraHeaders(_ extraHeaders: [String: String], to request: inout URLRequest) {
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    nonisolated static func isOpenCodeHost(_ baseURL: String) -> Bool {
        guard let host = URL(string: normalizedBaseURL(baseURL))?.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return host == "opencode.ai" || host.hasSuffix(".opencode.ai")
    }

    nonisolated static func applyStandardHeaders(
        to request: inout URLRequest,
        baseURL: String,
        sessionID: String?,
        compat: WireCompat
    ) {
        if !hasHeader("User-Agent", in: compat.extraHeaders) {
            request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if isOpenCodeHost(baseURL), !hasHeader("x-opencode-session", in: compat.extraHeaders) {
            let trimmedSessionID = sessionID?.trimmed ?? ""
            let resolvedSessionID = trimmedSessionID.isEmpty ? fallbackOpenCodeSessionID : trimmedSessionID
            request.setValue(resolvedSessionID, forHTTPHeaderField: "x-opencode-session")
        }
        applyExtraHeaders(compat.extraHeaders, to: &request)
    }
}

/// One model discovered dynamically from an endpoint's `/models` API.
struct DiscoveredWireModel: Sendable, Hashable {
    var id: String
    var displayName: String?
    var contextWindow: Int?
    var maxOutputTokens: Int? = nil
    var supportsReasoning: Bool? = nil
    var reasoningEfforts: [String]? = nil
}

/// Reads an endpoint's model list (`GET /models`) for the wire protocol it speaks.
enum WireModelList {
    /// Shared by model lists and Gemini video uploads.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.timeoutIntervalForRequest = 300
        return URLSession(configuration: configuration)
    }()

    static func fetch(
        _ wireProtocol: WireProtocol,
        baseURL: String,
        apiKey: String,
        compat: WireCompat
    ) async throws -> [DiscoveredWireModel] {
        var request = URLRequest(url: try modelsURL(wireProtocol, baseURL: baseURL), timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyHeaders(wireProtocol, baseURL: baseURL, apiKey: apiKey, compat: compat, to: &request)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WireError.transport(error)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw WireError.response(statusCode: http.statusCode, body: data)
        }
        return JSONValue.parse(data).map { models(in: $0, wireProtocol: wireProtocol) } ?? []
    }

    /// The list's address, from a base URL that may name the full request path.
    static func modelsURL(_ wireProtocol: WireProtocol, baseURL: String) throws -> URL {
        var normalized = WireURL.normalizedBaseURL(baseURL)
        func dropSuffix(_ suffix: String) -> Bool {
            guard normalized.hasSuffix(suffix) else { return false }
            normalized.removeLast(suffix.count)
            return true
        }
        switch wireProtocol {
        case .openAIChat:
            _ = dropSuffix("/chat/completions")
        case .openAIResponses:
            _ = dropSuffix("/responses") || dropSuffix("/chat/completions")
        case .anthropicMessages:
            if normalized.hasSuffix("/v1/messages") { _ = dropSuffix("/messages") }
            if !normalized.hasSuffix("/v1"), !normalized.hasSuffix("/v1/models") { normalized += "/v1" }
        }
        let target = normalized.hasSuffix("/models") ? normalized : "\(normalized)/models"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    private static func applyHeaders(
        _ wireProtocol: WireProtocol,
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        to request: inout URLRequest
    ) {
        let key = apiKey.trimmed
        let usesAnthropicKey = wireProtocol == .anthropicMessages && (WireURL.isOpenCodeHost(baseURL) || !compat.useBearerAuth)
        if wireProtocol == .anthropicMessages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }
        if !key.isEmpty, !WireURL.hasHeader("Authorization", in: compat.extraHeaders) {
            request.setValue(usesAnthropicKey ? key : "Bearer \(key)", forHTTPHeaderField: usesAnthropicKey ? "x-api-key" : "Authorization")
        }
        // Last, so the endpoint's own headers win.
        WireURL.applyStandardHeaders(to: &request, baseURL: baseURL, sessionID: nil, compat: compat)
    }

    static func models(in json: JSONValue, wireProtocol: WireProtocol) -> [DiscoveredWireModel] {
        let isAnthropic = wireProtocol == .anthropicMessages
        let items = json["data"]?.array ?? (isAnthropic ? nil : json["models"]?.array ?? json.array) ?? []
        var seen = Set<String>()
        var models: [DiscoveredWireModel] = []
        models.reserveCapacity(items.count)
        for item in items {
            guard let id = item["id"]?.string ?? (isAnthropic ? nil : item["name"]?.string), !id.isEmpty,
                  seen.insert(id).inserted else { continue }
            let reasoning = parseReasoning(from: item)
            models.append(DiscoveredWireModel(
                id: id,
                displayName: item["display_name"]?.string ?? (isAnthropic ? nil : item["name"]?.string),
                contextWindow: isAnthropic
                    ? item["context_window"]?.int ?? item["max_input_tokens"]?.int
                    : item["context_length"]?.int
                        ?? item["context_window"]?.int
                        ?? item["max_context_length"]?.int
                        ?? item["max_model_len"]?.int
                        ?? item["limit"]?["context"]?.int,
                maxOutputTokens: (isAnthropic ? positive(item["max_tokens"]?.int) : nil)
                    ?? positive(item["max_output_tokens"]?.int)
                    ?? positive(item["max_completion_tokens"]?.int)
                    ?? positive(item["top_provider"]?["max_completion_tokens"]?.int)
                    ?? positive(item["limit"]?["output"]?.int),
                supportsReasoning: reasoning.supportsReasoning,
                reasoningEfforts: reasoning.reasoningEfforts
            ))
        }
        return models
    }

    private static func positive(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static let validEffortRanks: [String: Int] = [
        "off": -1,
        "none": 0,
        "minimal": 1,
        "low": 2,
        "medium": 3,
        "high": 4,
        "xhigh": 5,
        "extra-high": 5,
        "max": 6,
    ]

    /// Parses optional server-advertised reasoning hints from a `/models` JSON item.
    /// Effort ordering matches `ModelOption.orderedEfforts`.
    private static func parseReasoning(
        from item: JSONValue
    ) -> (supportsReasoning: Bool?, reasoningEfforts: [String]?) {
        var rawCandidates: [String] = []
        if let array = item["supported_efforts"]?.array
            ?? item["reasoning_efforts"]?.array
            ?? item["efforts"]?.array
        {
            rawCandidates.append(contentsOf: array.compactMap(\.string))
        }
        if let variants = item["variants"]?.object {
            rawCandidates.append(contentsOf: variants.keys.sorted())
        }

        var seen = Set<String>()
        var filtered: [(token: String, rank: Int, offset: Int)] = []
        for candidate in rawCandidates {
            let token = candidate.trimmed.lowercased()
            guard let rank = validEffortRanks[token], seen.insert(token).inserted else { continue }
            filtered.append((token: token, rank: rank, offset: filtered.count))
        }

        var orderedEfforts: [String]?
        if filtered.isEmpty {
            orderedEfforts = nil
        } else {
            orderedEfforts = filtered.sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.offset < rhs.offset
            }.map(\.token)
        }

        // Explicit capability booleans and advertised effort lists take precedence over
        // `supported_parameters`, which gateways sometimes emit incompletely.
        let supportsReasoning: Bool?
        if let explicit = item["reasoning"]?.bool ?? item["capabilities"]?["reasoning"]?.bool {
            supportsReasoning = explicit
            if !explicit {
                orderedEfforts = nil
            }
        } else if orderedEfforts != nil {
            supportsReasoning = true
        } else if let supportedParams = item["supported_parameters"]?.array, !supportedParams.isEmpty {
            let params = Set(supportedParams.compactMap { $0.string?.trimmed.lowercased() })
            supportsReasoning = params.contains("reasoning")
                || params.contains("include_reasoning")
                || params.contains("reasoning_effort")
                || params.contains("thinking")
        } else {
            supportsReasoning = nil
        }

        return (supportsReasoning, orderedEfforts)
    }
}
