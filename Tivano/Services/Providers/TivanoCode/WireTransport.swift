import Foundation

/// A tool schema sent on the wire to an LLM endpoint.
struct WireToolDefinition: Sendable {
    var name: String
    var description: String
    var inputSchema: JSONValue
}

/// One normalized request sent through a `WireTransport`.
struct WireRequest: Sendable {
    var baseURL: String
    var apiKey: String
    var model: ModelSpec
    var systemPrompt: String
    var messages: [AgentMessage]
    var tools: [WireToolDefinition]
    var effort: String?
    var compat: WireCompat
    var sessionID: String? = nil

    init(
        baseURL: String,
        apiKey: String,
        model: ModelSpec,
        systemPrompt: String,
        messages: [AgentMessage],
        tools: [WireToolDefinition],
        effort: String?,
        compat: WireCompat,
        sessionID: String? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.tools = tools
        self.effort = effort
        self.compat = compat
        self.sessionID = sessionID
    }
}

/// A fully assembled tool invocation emitted by a streaming wire transport.
struct WirePendingToolCall: Sendable, Hashable {
    var id: String
    var name: String
    var argumentsJSON: String
}

/// Incremental events emitted by a `WireTransport.stream(_:)` call.
enum WireStreamEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    case signatureDelta(String)
    case redactedThinking(String)
    case toolCallCompleted(WirePendingToolCall)
    case usage(WireUsage)
    case completed(stopReason: String?)
}

/// Normalized failure modes thrown by wire transports.
enum WireError: Error, Sendable, LocalizedError {
    case authFailed(statusCode: Int, message: String)
    case rateLimited(retryAfter: TimeInterval?, statusCode: Int, rawBody: String)
    case overloaded(retryAfter: TimeInterval?, statusCode: Int, rawBody: String)
    case contextLengthExceeded(message: String)
    case truncatedToolCall(toolName: String, stopReason: String?)
    case httpError(statusCode: Int, rawBody: String)
    case transport(Error)

    nonisolated static func isLengthStopReason(_ reason: String?) -> Bool {
        guard let normalized = reason?.trimmed.lowercased(), !normalized.isEmpty else {
            return false
        }
        return normalized == "length"
            || normalized == "max_tokens"
            || normalized == "max_output_tokens"
    }

    var errorDescription: String? {
        switch self {
        case .authFailed(let statusCode, let message):
            return message.isEmpty ? "Authentication failed (HTTP \(statusCode))." : message
        case .rateLimited(_, let statusCode, let rawBody):
            let summary = WireErrorClassifier.extractMessage(from: rawBody)
            return summary.isEmpty ? "Rate limited (HTTP \(statusCode))." : summary
        case .overloaded(_, let statusCode, let rawBody):
            let summary = WireErrorClassifier.extractMessage(from: rawBody)
            return summary.isEmpty ? "Service overloaded (HTTP \(statusCode))." : summary
        case .contextLengthExceeded(let message):
            return message.isEmpty ? "The conversation exceeded the model's context window." : message
        case .truncatedToolCall(let toolName, let stopReason):
            if Self.isLengthStopReason(stopReason) {
                return "The model hit its output token limit while generating arguments for \(toolName)."
            }
            return "The response stream ended with truncated tool call arguments for \(toolName)."
        case .httpError(let statusCode, let rawBody):
            let summary = WireErrorClassifier.extractMessage(from: rawBody)
            return summary.isEmpty ? "Request failed with HTTP \(statusCode)." : summary
        case .transport(let error):
            return error.localizedDescription
        }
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

/// Wire protocol adapter for streaming completions and discovering models.
protocol WireTransport: Sendable {
    func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error>
    func listModels(baseURL: String, apiKey: String, compat: WireCompat) async throws -> [DiscoveredWireModel]
}

/// Registry and shared `URLSession` for wire transports.
enum WireTransports {
    static let streamingSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.timeoutIntervalForRequest = 300
        return URLSession(configuration: configuration)
    }()

    static func transport(for wireProtocol: WireProtocol) throws -> any WireTransport {
        switch wireProtocol {
        case .openAIChat:
            return OpenAIChatTransport()
        case .anthropicMessages:
            return AnthropicMessagesTransport()
        case .openAIResponses:
            return OpenAIResponsesTransport()
        }
    }
}

// MARK: - RetryPolicy

/// Retry policy for transient network errors and retryable HTTP statuses (429/500/502/503/504/529).
struct RetryPolicy: Sendable {
    static let `default` = RetryPolicy()

    /// Maximum number of retry attempts after the initial request fails (delays: ~1s, ~2s, ~4s).
    var maxAttempts: Int = 3
    var baseDelay: TimeInterval = 1.0
    var maxDelay: TimeInterval = 30.0

    private static let retryableHTTPStatuses: Set<Int> = [429, 500, 502, 503, 504, 529]
    private static let nonRetryableZaiQuotaCodes: [String] = [
        "1113", "1308", "1309", "1310", "1311",
        "1316", "1317", "1318", "1319", "1320", "1321",
    ]

    func execute<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < maxAttempts, isRetryable(error) else {
                    throw error
                }
                let waitSeconds = delay(forAttempt: attempt, retryAfter: retryAfter(from: error))
                attempt += 1
                if waitSeconds > 0 {
                    try await Task.sleep(for: .milliseconds(Int64((waitSeconds * 1_000).rounded())))
                }
            }
        }
    }

    func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let wireError = error as? WireError {
            switch wireError {
            case .authFailed, .contextLengthExceeded, .truncatedToolCall:
                return false
            case .rateLimited(_, _, let rawBody):
                return !Self.isNonRetryableQuotaBody(rawBody)
            case .overloaded:
                return true
            case .httpError(let statusCode, let rawBody):
                guard Self.retryableHTTPStatuses.contains(statusCode) else { return false }
                if statusCode == 429 && Self.isNonRetryableQuotaBody(rawBody) {
                    return false
                }
                return true
            case .transport(let underlying):
                return Self.isTransientURLError(underlying)
            }
        }
        return Self.isTransientURLError(error)
    }

    func retryAfter(from error: Error) -> TimeInterval? {
        guard let wireError = error as? WireError else { return nil }
        switch wireError {
        case .rateLimited(let retryAfter, _, _), .overloaded(let retryAfter, _, _):
            return retryAfter
        default:
            return nil
        }
    }

    /// Computes delay for retry `attempt` (0-indexed: 1s, 2s, 4s with jitter, capped at `maxDelay`).
    /// Honors a valid positive `retryAfter` hint when supplied by the server, also capped at `maxDelay`.
    func delay(forAttempt attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
            return min(retryAfter, maxDelay)
        }
        let exponential = baseDelay * pow(2.0, Double(max(0, attempt)))
        let jitterFactor = Double.random(in: 0.8...1.2)
        return min(exponential * jitterFactor, maxDelay)
    }

    static func isTransientURLError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .resourceUnavailable,
             .internationalRoamingOff,
             .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    static func isNonRetryableQuotaBody(_ body: String) -> Bool {
        guard !body.isEmpty else { return false }
        if body.localizedCaseInsensitiveContains("insufficient_quota")
            || body.localizedCaseInsensitiveContains("credit_balance_exhausted")
            || body.localizedCaseInsensitiveContains("billing_not_configured")
        {
            return true
        }
        if let json = JSONValue.parse(body) {
            let candidates = [
                json["error"]?["code"]?.string,
                json["error"]?["code"]?.int.map(String.init),
                json["code"]?.string,
                json["code"]?.int.map(String.init),
            ].compactMap { $0 }
            for candidate in candidates where nonRetryableZaiQuotaCodes.contains(candidate) {
                return true
            }
        }
        for code in nonRetryableZaiQuotaCodes where containsStandaloneCode(code, in: body) {
            return true
        }
        return false
    }

    static func parseRetryAfter(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        return parseRetryAfter(header, now: now)
    }

    static func parseRetryAfter(_ headerValue: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = headerValue.trimmed
        guard !trimmed.isEmpty else { return nil }

        if let seconds = TimeInterval(trimmed), seconds.isFinite {
            return max(0, seconds)
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz", // IMF-fixdate (RFC 7231)
            "EEEE, dd-MMM-yy HH:mm:ss zzz",  // RFC 850
            "EEE MMM d HH:mm:ss yyyy",       // ANSI C asctime()
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }

    private static func containsStandaloneCode(_ code: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: code, range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                beforeOK = !prev.isASCII || !prev.isNumber
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let next = text[range.upperBound]
                afterOK = !next.isASCII || !next.isNumber
            }
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }
}

// MARK: - StreamCoalescer

/// Coalesces consecutive text or thinking deltas for up to 30 ms before yielding to the
/// stream consumer, cutting actor-hop overhead while preserving strict event ordering.
actor StreamCoalescer {
    private let continuation: AsyncThrowingStream<WireStreamEvent, Error>.Continuation
    private let flushInterval: Duration
    private var pendingText = ""
    private var pendingThinking = ""
    private var flushTask: Task<Void, Never>?
    private var finished = false

    init(
        continuation: AsyncThrowingStream<WireStreamEvent, Error>.Continuation,
        flushInterval: Duration = .milliseconds(30)
    ) {
        self.continuation = continuation
        self.flushInterval = flushInterval
    }

    func appendText(_ delta: String) {
        guard !finished, !delta.isEmpty else { return }
        if !pendingThinking.isEmpty { flush() }
        let wasIdle = pendingText.isEmpty
        pendingText += delta
        if wasIdle { scheduleFlush() }
    }

    func appendThinking(_ delta: String) {
        guard !finished, !delta.isEmpty else { return }
        if !pendingText.isEmpty { flush() }
        let wasIdle = pendingThinking.isEmpty
        pendingThinking += delta
        if wasIdle { scheduleFlush() }
    }

    func emit(_ event: WireStreamEvent) {
        guard !finished else { return }
        switch event {
        case .textDelta(let delta):
            appendText(delta)
        case .thinkingDelta(let delta):
            appendThinking(delta)
        default:
            flush()
            continuation.yield(event)
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        flushTask?.cancel()
        flushTask = nil
        flush()
        continuation.finish()
    }

    func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        flushTask?.cancel()
        flushTask = nil
        flush()
        continuation.finish(throwing: error)
    }

    private func flush() {
        if !pendingText.isEmpty {
            continuation.yield(.textDelta(pendingText))
            pendingText = ""
        }
        if !pendingThinking.isEmpty {
            continuation.yield(.thinkingDelta(pendingThinking))
            pendingThinking = ""
        }
    }

    private func scheduleFlush() {
        flushTask?.cancel()
        let interval = flushInterval
        flushTask = Task.detached { [weak self] in
            try? await Task.sleep(for: interval)
            await self?.flush()
        }
    }
}

// MARK: - Shared Transport Helpers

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

enum WireErrorClassifier {
    static func readErrorBody(from chunks: AsyncThrowingStream<Data, Error>, limit: Int = 16_384) async -> String {
        var bodyData = Data()
        do {
            for try await chunk in chunks {
                let remaining = limit - bodyData.count
                guard remaining > 0 else { break }
                bodyData.append(chunk.prefix(remaining))
                if bodyData.count >= limit { break }
            }
        } catch {
            // Best-effort read of the error response body.
        }
        return String(decoding: bodyData, as: UTF8.self)
    }

    static func classify(statusCode: Int, response: HTTPURLResponse, rawBody: String) -> WireError {
        let retryAfter = RetryPolicy.parseRetryAfter(from: response)
        let message = extractMessage(from: rawBody)

        if statusCode == 401 || statusCode == 403 {
            return .authFailed(statusCode: statusCode, message: message)
        }
        if isContextLengthMessage(message) || isContextLengthMessage(rawBody) {
            return .contextLengthExceeded(message: message.isEmpty ? rawBody : message)
        }
        if statusCode == 429 {
            return .rateLimited(retryAfter: retryAfter, statusCode: statusCode, rawBody: rawBody)
        }
        if statusCode == 529 || (statusCode == 503 && isOverloadedBody(rawBody)) {
            return .overloaded(retryAfter: retryAfter, statusCode: statusCode, rawBody: rawBody)
        }
        return .httpError(statusCode: statusCode, rawBody: rawBody)
    }

    static func isOverloadedBody(_ rawBody: String) -> Bool {
        let markers = [
            "overloaded",
            "server_is_overloaded",
            "service_overloaded",
            "server_shutting_down",
            "backend_unavailable",
        ]
        return markers.contains { rawBody.localizedCaseInsensitiveContains($0) }
    }

    static func extractMessage(from rawBody: String) -> String {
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

    static func isContextLengthMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("context_length_exceeded")
            || lower.contains("prompt is too long")
            || lower.contains("prompt too long")
            || lower.contains("input is too long")
            || lower.contains("maximum context length")
            || lower.contains("exceeds the context")
            || lower.contains("context window exceeded")
            || lower.contains("exceeds the maximum number of tokens")
            || lower.contains("too many tokens")
            || lower.contains("maximum number of tokens")
        {
            return true
        }
        return lower.contains("context")
            && (lower.contains("length") || lower.contains("window") || lower.contains("token"))
            && (lower.contains("exceed") || lower.contains("too long") || lower.contains("limit") || lower.contains("maximum"))
    }
}

enum WireHelpers {
    static let tokensPerImage = 1_600

    static func estimateTokens(utf8ByteCount: Int) -> Int {
        utf8ByteCount > 0 ? (utf8ByteCount + 3) / 4 : 0
    }

    static func optionalPositiveInt(_ value: Int) -> Int? {
        value > 0 ? value : nil
    }

    static func optionalPositiveInt(_ value: Int?) -> Int? {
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
    /// Effort ordering matches `ModelOption.orderedEfforts` while staying self-contained so
    /// standalone transport checks compile without `Provider.swift`.
    static func parseDiscoveredReasoning(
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
