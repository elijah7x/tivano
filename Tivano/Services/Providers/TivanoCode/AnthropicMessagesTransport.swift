import Foundation

/// Wire transport for the Anthropic Messages API (`/v1/messages`) and compatible gateways.
struct AnthropicMessagesTransport: WireTransport {
    private static let apiVersion = "2023-06-01"
    private static let defaultMaxTokens = 8_192
    private static let minimumThinkingBudget = 1_024

    private let retryPolicy: RetryPolicy

    init(retryPolicy: RetryPolicy = .default) {
        self.retryPolicy = retryPolicy
    }

    func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error> {
        let retryPolicy = self.retryPolicy
        return AsyncThrowingStream { continuation in
            let coalescer = StreamCoalescer(continuation: continuation)
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let urlRequest = try Self.buildMessagesRequest(request)
                    let chunked = try await retryPolicy.execute {
                        let response: SSEChunkedResponse
                        do {
                            response = try await SSEChunkReader.read(
                                for: urlRequest,
                                session: WireTransports.streamingSession
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw WireError.transport(error)
                        }

                        if let http = response.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                            defer { response.task.cancel() }
                            let rawBody = await WireErrorClassifier.readErrorBody(from: response.chunks)
                            throw WireErrorClassifier.classify(statusCode: http.statusCode, response: http, rawBody: rawBody)
                        }
                        return response
                    }
                    defer { chunked.task.cancel() }

                    try await Self.drainSSE(chunks: chunked.chunks, into: coalescer)
                } catch is CancellationError {
                    await coalescer.finish()
                } catch let wireError as WireError {
                    await coalescer.fail(wireError)
                } catch {
                    await coalescer.fail(WireError.transport(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels(baseURL: String, apiKey: String, compat: WireCompat) async throws -> [DiscoveredWireModel] {
        let url = try Self.modelsURL(from: baseURL)
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        WireURL.applyStandardHeaders(to: &request, baseURL: baseURL, sessionID: nil, compat: compat)
        Self.applyAuthAndVersionHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &request)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await WireTransports.streamingSession.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WireError.transport(error)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(decoding: data.prefix(16_384), as: UTF8.self)
            throw WireErrorClassifier.classify(statusCode: http.statusCode, response: http, rawBody: body)
        }

        guard let json = JSONValue.parse(data) else { return [] }
        let items = json["data"]?.array ?? []
        var seen = Set<String>()
        var discovered: [DiscoveredWireModel] = []
        discovered.reserveCapacity(items.count)

        for item in items {
            guard let id = item["id"]?.string, !id.isEmpty else { continue }
            guard seen.insert(id).inserted else { continue }
            let displayName = item["display_name"]?.string
            let contextWindow = item["context_window"]?.int ?? item["max_input_tokens"]?.int
            let maxOutputTokens = WireHelpers.optionalPositiveInt(item["max_tokens"]?.int)
                ?? WireHelpers.optionalPositiveInt(item["max_output_tokens"]?.int)
                ?? WireHelpers.optionalPositiveInt(item["limit"]?["output"]?.int)
            let reasoning = WireHelpers.parseDiscoveredReasoning(from: item)
            discovered.append(DiscoveredWireModel(
                id: id,
                displayName: displayName,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens,
                supportsReasoning: reasoning.supportsReasoning,
                reasoningEfforts: reasoning.reasoningEfforts
            ))
        }
        return discovered
    }

    // MARK: - SSE Parsing

    static func drainSSE(chunks: AsyncThrowingStream<Data, Error>, into coalescer: StreamCoalescer) async throws {
        struct ActiveToolBlock {
            var id: String
            var name: String
            var argumentsJSON: String = ""
            var initialNonEmptyInput: JSONValue?
        }

        struct FinishedToolBlock {
            var index: Int
            var tool: ActiveToolBlock
        }

        var toolBlocks: [Int: ActiveToolBlock] = [:]
        var finishedToolBlocks: [FinishedToolBlock] = []
        var rawInputTokens = 0
        var cacheCreationInputTokens = 0
        var cacheReadInputTokens = 0
        var outputTokens = 0
        var sawUsage = false
        var stopReason: String?
        var didComplete = false

        func resolvedArguments(_ tool: ActiveToolBlock) throws -> String {
            if !tool.argumentsJSON.trimmed.isEmpty {
                guard JSONValue.parse(tool.argumentsJSON)?.object != nil else {
                    let toolName = tool.name.trimmed.nilIfEmpty ?? "tool"
                    throw WireError.truncatedToolCall(toolName: toolName, stopReason: stopReason)
                }
                return tool.argumentsJSON
            }
            if let initial = tool.initialNonEmptyInput {
                return initial.compactString
            }
            return "{}"
        }

        func emitFinalUsageAndCompletion() async throws {
            guard !didComplete else { return }

            var completedTools: [WirePendingToolCall] = []
            completedTools.reserveCapacity(finishedToolBlocks.count)
            for finished in finishedToolBlocks {
                let resolvedID = finished.tool.id.isEmpty
                    ? "toolu_\(finished.index)_\(UUID().uuidString.prefix(8))"
                    : finished.tool.id
                let args = try resolvedArguments(finished.tool)
                completedTools.append(WirePendingToolCall(
                    id: resolvedID,
                    name: finished.tool.name,
                    argumentsJSON: args
                ))
            }

            if !toolBlocks.isEmpty {
                let firstUnclosed = toolBlocks.keys.sorted().first.flatMap { toolBlocks[$0] }
                let toolName = firstUnclosed?.name.trimmed.nilIfEmpty ?? "tool"
                throw WireError.truncatedToolCall(toolName: toolName, stopReason: stopReason)
            }

            didComplete = true

            for call in completedTools {
                await coalescer.emit(.toolCallCompleted(call))
            }
            if sawUsage {
                let normalizedInput = rawInputTokens + cacheCreationInputTokens + cacheReadInputTokens
                await coalescer.emit(.usage(WireUsage(
                    inputTokens: normalizedInput,
                    outputTokens: outputTokens,
                    cachedInputTokens: cacheReadInputTokens
                )))
            }
            await coalescer.emit(.completed(stopReason: stopReason))
        }

        func handleEvent(eventType: String?, json: JSONValue) async throws -> Bool {
            let resolvedType = json["type"]?.string ?? eventType ?? ""
            switch resolvedType {
            case "message_start":
                if let u = json["message"]?["usage"], !u.isNull {
                    sawUsage = true
                    if let v = u["input_tokens"]?.int { rawInputTokens = v }
                    if let v = u["cache_creation_input_tokens"]?.int { cacheCreationInputTokens = v }
                    if let v = u["cache_read_input_tokens"]?.int { cacheReadInputTokens = v }
                    if let v = u["output_tokens"]?.int { outputTokens = v }
                }
                return true

            case "content_block_start":
                let index = json["index"]?.int ?? 0
                let block = json["content_block"] ?? .null
                let blockType = block["type"]?.string ?? ""
                switch blockType {
                case "text":
                    if let text = block["text"]?.string, !text.isEmpty {
                        await coalescer.appendText(text)
                    }
                case "thinking":
                    if let thinking = block["thinking"]?.string, !thinking.isEmpty {
                        await coalescer.appendThinking(thinking)
                    }
                    if let signature = block["signature"]?.string, !signature.isEmpty {
                        await coalescer.emit(.signatureDelta(signature))
                    }
                case "redacted_thinking":
                    if let data = block["data"]?.string, !data.isEmpty {
                        await coalescer.emit(.redactedThinking(data))
                    }
                case "tool_use":
                    let id = block["id"]?.string ?? ""
                    let name = block["name"]?.string ?? ""
                    let initialInput: JSONValue? = if let obj = block["input"]?.object, !obj.isEmpty {
                        .object(obj)
                    } else {
                        nil
                    }
                    toolBlocks[index] = ActiveToolBlock(id: id, name: name, initialNonEmptyInput: initialInput)
                default:
                    break
                }
                return true

            case "content_block_delta":
                let index = json["index"]?.int ?? 0
                let delta = json["delta"] ?? .null
                let deltaType = delta["type"]?.string ?? ""
                switch deltaType {
                case "text_delta":
                    if let text = delta["text"]?.string, !text.isEmpty {
                        await coalescer.appendText(text)
                    }
                case "thinking_delta":
                    if let thinking = delta["thinking"]?.string, !thinking.isEmpty {
                        await coalescer.appendThinking(thinking)
                    }
                case "signature_delta":
                    if let signature = delta["signature"]?.string, !signature.isEmpty {
                        await coalescer.emit(.signatureDelta(signature))
                    }
                case "input_json_delta":
                    if let partial = delta["partial_json"]?.string, !partial.isEmpty {
                        toolBlocks[index]?.argumentsJSON += partial
                    }
                default:
                    break
                }
                return true

            case "content_block_stop":
                let index = json["index"]?.int ?? 0
                if let tool = toolBlocks.removeValue(forKey: index), !tool.name.isEmpty {
                    finishedToolBlocks.append(FinishedToolBlock(index: index, tool: tool))
                }
                return true

            case "message_delta":
                if let reason = json["delta"]?["stop_reason"]?.string, !reason.isEmpty {
                    stopReason = reason
                }
                if let u = json["usage"], !u.isNull {
                    sawUsage = true
                    if let v = u["input_tokens"]?.int { rawInputTokens = v }
                    if let v = u["cache_creation_input_tokens"]?.int { cacheCreationInputTokens = v }
                    if let v = u["cache_read_input_tokens"]?.int { cacheReadInputTokens = v }
                    if let v = u["output_tokens"]?.int { outputTokens = v }
                }
                return true

            case "message_stop":
                try await emitFinalUsageAndCompletion()
                return false

            case "error":
                let err = json["error"] ?? json
                let errType = err["type"]?.string ?? ""
                let message = err["message"]?.string ?? err.displayText
                let raw = json.compactString
                switch errType {
                case "authentication_error":
                    throw WireError.authFailed(statusCode: 401, message: message)
                case "permission_error":
                    throw WireError.authFailed(statusCode: 403, message: message)
                case "invalid_request_error":
                    if WireErrorClassifier.isContextLengthMessage(message) {
                        throw WireError.contextLengthExceeded(message: message)
                    }
                    throw WireError.httpError(statusCode: 400, rawBody: message)
                case "not_found_error":
                    throw WireError.httpError(statusCode: 404, rawBody: message)
                case "request_too_large":
                    if WireErrorClassifier.isContextLengthMessage(message) {
                        throw WireError.contextLengthExceeded(message: message)
                    }
                    throw WireError.httpError(statusCode: 413, rawBody: message)
                case "rate_limit_error":
                    throw WireError.rateLimited(retryAfter: nil, statusCode: 429, rawBody: raw)
                case "overloaded_error":
                    throw WireError.overloaded(retryAfter: nil, statusCode: 529, rawBody: raw)
                default:
                    if WireErrorClassifier.isContextLengthMessage(message) {
                        throw WireError.contextLengthExceeded(message: message)
                    }
                    throw WireError.httpError(statusCode: 500, rawBody: message)
                }

            default:
                return true
            }
        }

        var currentEventType: String?
        var pendingData = ""

        func dispatchPendingIfComplete() async throws -> Bool {
            guard !pendingData.isEmpty else { return true }
            let payload = pendingData
            let eventType = currentEventType
            pendingData = ""
            currentEventType = nil
            guard let json = JSONValue.parse(payload) else { return true }
            return try await handleEvent(eventType: eventType, json: json)
        }

        func handleLine(_ line: Data) async throws -> Bool {
            if Task.isCancelled { throw CancellationError() }
            var line = line
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let trimmed = String(decoding: line, as: UTF8.self).trimmed
            if trimmed.isEmpty {
                let shouldContinue = try await dispatchPendingIfComplete()
                currentEventType = nil
                return shouldContinue
            }
            if trimmed.hasPrefix("event:") {
                currentEventType = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
                return true
            }
            guard trimmed.hasPrefix("data:") else { return true }
            let data = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let json = JSONValue.parse(data) {
                pendingData = ""
                let eventType = currentEventType
                currentEventType = nil
                return try await handleEvent(eventType: eventType, json: json)
            }
            if pendingData.isEmpty {
                pendingData = data.utf8.count <= 16 * 1024 * 1024 ? data : ""
                return true
            }
            var combined = pendingData
            pendingData = ""
            combined += "\n"
            combined += data
            if let json = JSONValue.parse(combined) {
                let eventType = currentEventType
                currentEventType = nil
                return try await handleEvent(eventType: eventType, json: json)
            }
            pendingData = combined.utf8.count <= 16 * 1024 * 1024 ? combined : ""
            return true
        }

        do {
            var framer = SSEByteFramer(byteLimit: 16 * 1024 * 1024, newlineMode: .lf)
            for try await chunk in chunks {
                if Task.isCancelled { throw CancellationError() }
                for frame in try framer.append(chunk) {
                    guard case .line(let line) = frame else { continue }
                    guard try await handleLine(line.content) else {
                        await coalescer.finish()
                        return
                    }
                }
            }
            if let line = try framer.finish() {
                _ = try await handleLine(line.content)
            }
            _ = try await dispatchPendingIfComplete()
            guard didComplete, pendingData.trimmed.isEmpty else {
                throw WireError.httpError(statusCode: 200, rawBody: "The Anthropic event stream ended prematurely before message_stop.")
            }
            await coalescer.finish()
        } catch is CancellationError {
            await coalescer.finish()
            throw CancellationError()
        } catch is SSEByteFramer.Error {
            let error = WireError.httpError(statusCode: 200, rawBody: "The server sent a stream line larger than 16 MB.")
            await coalescer.fail(error)
        } catch let wireError as WireError {
            await coalescer.fail(wireError)
        } catch {
            await coalescer.fail(WireError.transport(error))
        }
    }

    // MARK: - Request Construction

    static func messagesURL(from baseURL: String) throws -> URL {
        let normalized = WireURL.normalizedBaseURL(baseURL)
        let target: String
        if normalized.hasSuffix("/v1/messages") {
            target = normalized
        } else if normalized.hasSuffix("/v1") {
            target = "\(normalized)/messages"
        } else {
            target = "\(normalized)/v1/messages"
        }
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func modelsURL(from baseURL: String) throws -> URL {
        var normalized = WireURL.normalizedBaseURL(baseURL)
        if normalized.hasSuffix("/v1/messages") {
            normalized = String(normalized.dropLast("/messages".count))
        }
        let target: String
        if normalized.hasSuffix("/v1/models") {
            target = normalized
        } else if normalized.hasSuffix("/v1") {
            target = "\(normalized)/models"
        } else {
            target = "\(normalized)/v1/models"
        }
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func buildMessagesRequest(_ request: WireRequest) throws -> URLRequest {
        let url = try messagesURL(from: request.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: 300)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "accept")
        WireURL.applyStandardHeaders(
            to: &urlRequest,
            baseURL: request.baseURL,
            sessionID: request.sessionID,
            compat: request.compat
        )
        applyAuthAndVersionHeaders(
            baseURL: request.baseURL,
            apiKey: request.apiKey,
            compat: request.compat,
            to: &urlRequest
        )

        let payload = buildPayload(request)
        urlRequest.httpBody = JSONValue.object(payload).data()
        return urlRequest
    }

    private static func applyAuthAndVersionHeaders(
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        to request: inout URLRequest
    ) {
        request.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        let trimmedKey = apiKey.trimmed
        if !trimmedKey.isEmpty && !WireURL.hasHeader("Authorization", in: compat.extraHeaders) {
            if compat.useBearerAuth || WireURL.isOpenCodeHost(baseURL) {
                request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(trimmedKey, forHTTPHeaderField: "x-api-key")
            }
        }
        WireURL.applyExtraHeaders(compat.extraHeaders, to: &request)
    }

    static func buildPayload(_ request: WireRequest) -> [String: JSONValue] {
        let maxTokens = WireHelpers.optionalPositiveInt(request.model.maxOutputTokens) ?? defaultMaxTokens
        let supportsCache = request.compat.supportsPromptCache
        let ephemeral: JSONValue = ["type": "ephemeral"]
        let generation = classifyModel(request.model.id)

        var wireMessages = buildWireMessages(
            from: request.messages,
            dropTrailingAssistant: generation.forbidsAssistantPrefill
        )

        // Breakpoint 3 (of up to 3): last cacheable block on the last pre-turn message.
        if supportsCache && wireMessages.count >= 2 {
            attachPreTurnCacheBreakpoint(to: &wireMessages, cacheControl: ephemeral)
        }

        var payload: [String: JSONValue] = [
            "model": .string(request.model.id),
            "max_tokens": .int(maxTokens),
            "stream": true,
            "messages": .array(wireMessages.map { entry in
                ["role": .string(entry.role), "content": .array(entry.blocks.map(JSONValue.object))]
            }),
        ]

        // Breakpoint 1: system prompt block.
        if !request.systemPrompt.trimmed.isEmpty {
            if supportsCache {
                payload["system"] = .array([[
                    "type": "text",
                    "text": .string(request.systemPrompt),
                    "cache_control": ephemeral,
                ]])
            } else {
                payload["system"] = .string(request.systemPrompt)
            }
        }

        // Breakpoint 2: last tool definition.
        if !request.tools.isEmpty {
            var toolObjects: [[String: JSONValue]] = request.tools.map { tool in
                [
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "input_schema": tool.inputSchema,
                ]
            }
            if supportsCache, !toolObjects.isEmpty {
                toolObjects[toolObjects.count - 1]["cache_control"] = ephemeral
            }
            payload["tools"] = .array(toolObjects.map(JSONValue.object))
        }

        // Adaptive thinking on Claude 4.7+/5+ (with mandatory-thinking guards on 5.5/fable/mythos);
        // extended thinking budget on earlier Claude models and Anthropic-compatible third-party models.
        if request.compat.thinkingFormat == .anthropic {
            applyThinkingConfig(
                to: &payload,
                modelID: request.model.id,
                generation: generation,
                effort: request.effort,
                maxTokens: maxTokens
            )
        }

        return payload
    }

    private enum AdaptiveOffMode {
        case alwaysOnAdaptiveLow
        case betweenToolsLow
        case disabled
    }

    private enum ClaudeGeneration {
        case adaptive47Plus(offMode: AdaptiveOffMode)
        case adaptive46
        case legacyBudget

        var forbidsAssistantPrefill: Bool {
            switch self {
            case .adaptive47Plus, .adaptive46:
                return true
            case .legacyBudget:
                return false
            }
        }
    }

    private static func classifyModel(_ modelID: String) -> ClaudeGeneration {
        let lower = modelID.trimmed.lowercased()
        let is47Or5x = lower.contains("4-7")
            || lower.contains("4.7")
            || lower.contains("4-8")
            || lower.contains("4.8")
            || lower.contains("sonnet-5")
            || lower.contains("opus-5")
            || lower.contains("haiku-5")
            || lower.contains("fable-5")
            || lower.contains("mythos-5")
        if is47Or5x {
            if lower.contains("opus-5-5")
                || lower.contains("opus-5.5")
                || lower.contains("fable-5")
                || lower.contains("mythos-5")
            {
                return .adaptive47Plus(offMode: .alwaysOnAdaptiveLow)
            }
            if lower.contains("sonnet-5-5") || lower.contains("sonnet-5.5") {
                return .adaptive47Plus(offMode: .betweenToolsLow)
            }
            return .adaptive47Plus(offMode: .disabled)
        }
        if lower.contains("4-6") || lower.contains("4.6") {
            return .adaptive46
        }
        return .legacyBudget
    }

    private static func applyThinkingConfig(
        to payload: inout [String: JSONValue],
        modelID: String,
        generation: ClaudeGeneration,
        effort: String?,
        maxTokens: Int
    ) {
        guard let rawEffort = effort?.trimmed.lowercased(), !rawEffort.isEmpty else {
            return
        }
        let isOff = rawEffort == "off" || rawEffort == "none"

        let isAdaptive = Self.usesAdaptiveThinking(for: modelID)
            || { if case .adaptive47Plus = generation { return true }; return false }()

        if isAdaptive {
            if isOff {
                if case .adaptive47Plus(let offMode) = generation {
                    switch offMode {
                    case .alwaysOnAdaptiveLow:
                        payload["thinking"] = ["type": "adaptive"]
                        payload["output_config"] = ["effort": "low"]
                    case .betweenToolsLow:
                        payload["thinking"] = ["type": "between_tools"]
                        payload["output_config"] = ["effort": "low"]
                    case .disabled:
                        break
                    }
                }
            } else if let mapped = Self.adaptiveThinkingEffort(for: rawEffort) {
                payload["thinking"] = ["type": "adaptive"]
                payload["output_config"] = ["effort": .string(mapped)]
            }
        } else if let budget = thinkingBudgetTokens(for: rawEffort, maxTokens: maxTokens) {
            payload["thinking"] = [
                "type": "enabled",
                "budget_tokens": .int(budget),
            ]
        }
    }

    private struct WireMessage {
        var role: String
        var blocks: [[String: JSONValue]]
    }

    private static func buildWireMessages(
        from messages: [AgentMessage],
        dropTrailingAssistant: Bool = false
    ) -> [WireMessage] {
        var result: [WireMessage] = []
        result.reserveCapacity(messages.count)

        for message in messages {
            let wireRole = message.role == .assistant ? "assistant" : "user"
            let blocks = serializeBlocks(message.blocks)
            guard !blocks.isEmpty else { continue }

            if var last = result.last, last.role == wireRole {
                last.blocks.append(contentsOf: blocks)
                if wireRole == "user" {
                    // Anthropic requires tool_result blocks to precede text/image blocks in a user message.
                    let toolResults = last.blocks.filter { $0["type"]?.string == "tool_result" }
                    let others = last.blocks.filter { $0["type"]?.string != "tool_result" }
                    last.blocks = toolResults + others
                }
                result[result.count - 1] = last
            } else {
                result.append(WireMessage(role: wireRole, blocks: blocks))
            }
        }
        if dropTrailingAssistant {
            while result.last?.role == "assistant" {
                result.removeLast()
            }
        }
        return result
    }

    private static func serializeBlocks(_ blocks: [AgentContentBlock]) -> [[String: JSONValue]] {
        var output: [[String: JSONValue]] = []
        output.reserveCapacity(blocks.count)

        for block in blocks {
            switch block {
            case .text(let text):
                guard !text.isEmpty else { continue }
                output.append([
                    "type": "text",
                    "text": .string(text),
                ])

            case .thinking(let text, let signature, let redactedData):
                if let redactedData, !redactedData.isEmpty {
                    output.append([
                        "type": "redacted_thinking",
                        "data": .string(redactedData),
                    ])
                } else if let signature, !signature.isEmpty {
                    output.append([
                        "type": "thinking",
                        "thinking": .string(text),
                        "signature": .string(signature),
                    ])
                } else if !text.isEmpty {
                    // Anthropic rejects unsigned thinking blocks; downgrade safely to text.
                    output.append([
                        "type": "text",
                        "text": .string("<thinking>\n\(text)\n</thinking>"),
                    ])
                }

            case .image(let mimeType, let base64, _):
                output.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": .string(mimeType),
                        "data": .string(base64),
                    ],
                ])

            case .video(_, _, let name):
                output.append([
                    "type": "text",
                    "text": .string("[Attached video: \(name)]"),
                ])

            case .toolCall(let id, let name, let argumentsJSON):
                let inputObject: JSONValue
                if let parsed = JSONValue.parse(argumentsJSON), case .object = parsed {
                    inputObject = parsed
                } else {
                    inputObject = .object([:])
                }
                output.append([
                    "type": "tool_use",
                    "id": .string(id),
                    "name": .string(name),
                    "input": inputObject,
                ])

            case .toolResult(let callID, _, let content, let isError):
                var item: [String: JSONValue] = [
                    "type": "tool_result",
                    "tool_use_id": .string(callID),
                    "content": .string(content),
                ]
                if isError {
                    item["is_error"] = true
                }
                output.append(item)
            }
        }
        return output
    }

    /// Places `cache_control` on the last non-thinking block of the last pre-turn message
    /// (stepping backward if a pre-turn message contains only thinking blocks, since Anthropic
    /// rejects `cache_control` on `thinking` / `redacted_thinking` blocks).
    private static func attachPreTurnCacheBreakpoint(
        to wireMessages: inout [WireMessage],
        cacheControl: JSONValue
    ) {
        var messageIndex = wireMessages.count - 2
        while messageIndex >= 0 {
            if let blockIndex = wireMessages[messageIndex].blocks.lastIndex(where: { block in
                let type = block["type"]?.string ?? ""
                return type != "thinking" && type != "redacted_thinking"
            }) {
                wireMessages[messageIndex].blocks[blockIndex]["cache_control"] = cacheControl
                return
            }
            messageIndex -= 1
        }
    }

    static func usesAdaptiveThinking(for modelID: String) -> Bool {
        var normalized = modelID.trimmed.lowercased()
        if let slash = normalized.lastIndex(of: "/") {
            normalized = String(normalized[normalized.index(after: slash)...])
        }
        guard let claudeRange = normalized.range(of: "claude") else { return false }

        let suffix = normalized[claudeRange.upperBound...]
        let tokens = suffix.split { $0 == "-" || $0 == "_" || $0 == ":" || $0 == "@" }

        func parseSmallInt(_ part: Substring) -> Int? {
            guard !part.isEmpty, part.count <= 2, part.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            return Int(part)
        }

        for index in tokens.indices {
            let token = tokens[index]
            if token.contains(".") {
                let parts = token.split(separator: ".", omittingEmptySubsequences: false)
                if parts.count == 2,
                   let major = parseSmallInt(parts[0]),
                   let minor = parseSmallInt(parts[1])
                {
                    return major >= 5 || (major == 4 && minor >= 7)
                }
            } else if let major = parseSmallInt(token) {
                let nextIndex = tokens.index(after: index)
                let minor = nextIndex < tokens.endIndex ? (parseSmallInt(tokens[nextIndex]) ?? 0) : 0
                return major >= 5 || (major == 4 && minor >= 7)
            }
        }
        return false
    }

    static func adaptiveThinkingEffort(for effort: String?) -> String? {
        guard let rawEffort = effort?.trimmed.lowercased(),
              !rawEffort.isEmpty,
              rawEffort != "off",
              rawEffort != "none" else {
            return nil
        }
        switch rawEffort {
        case "minimal", "low":
            return "low"
        case "medium":
            return "medium"
        case "high":
            return "high"
        case "xhigh", "extra-high":
            return "xhigh"
        case "max":
            return "max"
        default:
            return "medium"
        }
    }

    static func thinkingBudgetTokens(for effort: String?, maxTokens: Int) -> Int? {
        guard let rawEffort = effort?.trimmed.lowercased(),
              !rawEffort.isEmpty,
              rawEffort != "off",
              rawEffort != "none" else {
            return nil
        }
        // Anthropic requires budget_tokens >= 1024 and budget_tokens < max_tokens.
        guard maxTokens > minimumThinkingBudget else { return nil }

        let desired: Int
        switch rawEffort {
        case "minimal":
            desired = 1_024
        case "low":
            desired = 2_048
        case "medium":
            desired = 8_192
        case "high":
            desired = 16_384
        case "xhigh", "extra-high", "max":
            desired = 32_768
        default:
            desired = 8_192
        }
        return max(minimumThinkingBudget, min(desired, maxTokens - 1))
    }
}
