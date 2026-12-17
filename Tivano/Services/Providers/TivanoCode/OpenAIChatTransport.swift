import Foundation

/// Wire transport for OpenAI Chat Completions (`/chat/completions`) and compatible endpoints
/// (OpenAI, DeepSeek, Z.ai, Meta, OpenRouter, Ollama, vLLM, and custom gateways).
struct OpenAIChatTransport: WireTransport {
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
                    let urlRequest = try Self.buildChatRequest(request)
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
        let trimmedKey = apiKey.trimmed
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        WireURL.applyStandardHeaders(
            to: &request,
            baseURL: baseURL,
            sessionID: nil,
            compat: compat
        )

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
        let items = json["data"]?.array ?? json["models"]?.array ?? json.array ?? []
        var seen = Set<String>()
        var discovered: [DiscoveredWireModel] = []
        discovered.reserveCapacity(items.count)

        for item in items {
            guard let id = item["id"]?.string ?? item["name"]?.string, !id.isEmpty else { continue }
            guard seen.insert(id).inserted else { continue }
            let displayName = item["display_name"]?.string ?? item["name"]?.string
            let contextWindow = item["context_length"]?.int
                ?? item["context_window"]?.int
                ?? item["max_context_length"]?.int
                ?? item["max_model_len"]?.int
                ?? item["limit"]?["context"]?.int
            let maxOutputTokens = WireHelpers.optionalPositiveInt(item["max_output_tokens"]?.int)
                ?? WireHelpers.optionalPositiveInt(item["max_completion_tokens"]?.int)
                ?? WireHelpers.optionalPositiveInt(item["top_provider"]?["max_completion_tokens"]?.int)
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

    // MARK: - SSE Framing & Parsing

    /// Drains an OpenAI Chat Completions SSE byte stream off the main actor and forwards
    /// coalesced `WireStreamEvent`s into `coalescer`.
    static func drainSSE(chunks: AsyncThrowingStream<Data, Error>, into coalescer: StreamCoalescer) async throws {
        struct ToolCallAccumulator {
            var wireIndex: Int?
            var order: Int
            var id = ""
            var name = ""
            var arguments = ""
        }

        var accumulators: [ToolCallAccumulator] = []
        var stopReason: String?
        var sawDone = false

        func handleJSON(_ json: JSONValue) async throws {
            if let err = json["error"], !err.isNull {
                throw Self.classifyStreamError(err, envelope: json)
            }
            if let u = json["usage"], !u.isNull {
                let input = u["prompt_tokens"]?.int ?? u["input_tokens"]?.int ?? 0
                let output = u["completion_tokens"]?.int ?? u["output_tokens"]?.int ?? 0
                let cached = u["prompt_tokens_details"]?["cached_tokens"]?.int
                    ?? u["input_tokens_details"]?["cached_tokens"]?.int
                    ?? u["prompt_cache_hit_tokens"]?.int
                    ?? 0
                if input > 0 || output > 0 || cached > 0 {
                    await coalescer.emit(.usage(WireUsage(
                        inputTokens: input,
                        outputTokens: output,
                        cachedInputTokens: cached
                    )))
                }
            }
            guard let choice = json["choices"]?.array?.first else { return }
            if let finishReason = choice["finish_reason"]?.string, !finishReason.isEmpty {
                stopReason = finishReason
            }
            let delta = choice["delta"] ?? .null
            if let text = delta["content"]?.string, !text.isEmpty {
                await coalescer.appendText(text)
            }
            if let think = (delta["reasoning_content"]?.string ?? delta["reasoning"]?.string), !think.isEmpty {
                await coalescer.appendThinking(think)
            }
            for call in delta["tool_calls"]?.array ?? [] {
                let wireIndex = call["index"]?.int
                let callID = call["id"]?.string ?? ""
                let callName = call["function"]?["name"]?.string ?? ""
                let callArgs = call["function"]?["arguments"]?.string ?? ""

                let slotIndex: Int
                if let wireIndex {
                    if let existing = accumulators.lastIndex(where: { $0.wireIndex == wireIndex }) {
                        let existingID = accumulators[existing].id
                        if !callID.isEmpty, !existingID.isEmpty, callID != existingID {
                            accumulators.append(ToolCallAccumulator(wireIndex: wireIndex, order: accumulators.count))
                            slotIndex = accumulators.count - 1
                        } else {
                            slotIndex = existing
                        }
                    } else if !callID.isEmpty,
                              let matchedByID = accumulators.lastIndex(where: { $0.id == callID })
                    {
                        if accumulators[matchedByID].wireIndex == nil {
                            accumulators[matchedByID].wireIndex = wireIndex
                        }
                        slotIndex = matchedByID
                    } else if callID.isEmpty,
                              let lastIndex = accumulators.indices.last,
                              accumulators[lastIndex].wireIndex == nil,
                              (callName.isEmpty
                                  || (accumulators[lastIndex].name == callName
                                      && (accumulators[lastIndex].arguments.trimmed.isEmpty
                                          || JSONValue.parse(accumulators[lastIndex].arguments)?.object == nil)))
                    {
                        accumulators[lastIndex].wireIndex = wireIndex
                        slotIndex = lastIndex
                    } else {
                        accumulators.append(ToolCallAccumulator(wireIndex: wireIndex, order: accumulators.count))
                        slotIndex = accumulators.count - 1
                    }
                } else {
                    if !callID.isEmpty, let existing = accumulators.lastIndex(where: { $0.id == callID }) {
                        slotIndex = existing
                    } else if !callID.isEmpty,
                              let last = accumulators.last,
                              !last.id.isEmpty,
                              last.id != callID
                    {
                        accumulators.append(ToolCallAccumulator(wireIndex: nil, order: accumulators.count))
                        slotIndex = accumulators.count - 1
                    } else if !callName.isEmpty,
                              let last = accumulators.last,
                              !last.name.isEmpty,
                              (callName != last.name
                                  || (!last.arguments.trimmed.isEmpty && JSONValue.parse(last.arguments)?.object != nil))
                    {
                        accumulators.append(ToolCallAccumulator(wireIndex: nil, order: accumulators.count))
                        slotIndex = accumulators.count - 1
                    } else if let lastIndex = accumulators.indices.last {
                        slotIndex = lastIndex
                    } else {
                        accumulators.append(ToolCallAccumulator(wireIndex: nil, order: accumulators.count))
                        slotIndex = accumulators.count - 1
                    }
                }

                if !callID.isEmpty { accumulators[slotIndex].id = callID }
                if !callName.isEmpty { accumulators[slotIndex].name = callName }
                if !callArgs.isEmpty { accumulators[slotIndex].arguments += callArgs }
            }
        }

        func emitCompletedState() async throws {
            let ordered = accumulators.sorted { lhs, rhs in
                let lhsKey = lhs.wireIndex ?? Int.max
                let rhsKey = rhs.wireIndex ?? Int.max
                if lhsKey != rhsKey { return lhsKey < rhsKey }
                return lhs.order < rhs.order
            }
            let hitLengthLimit = WireError.isLengthStopReason(stopReason)
            var completedCalls: [WirePendingToolCall] = []
            completedCalls.reserveCapacity(ordered.count)
            for acc in ordered {
                if acc.name.trimmed.isEmpty {
                    if hitLengthLimit {
                        throw WireError.truncatedToolCall(toolName: "tool", stopReason: stopReason)
                    }
                    continue
                }
                let trimmedArgs = acc.arguments.trimmed
                if hitLengthLimit && trimmedArgs.isEmpty {
                    throw WireError.truncatedToolCall(toolName: acc.name, stopReason: stopReason)
                }
                let argsJSON = trimmedArgs.isEmpty ? "{}" : acc.arguments
                guard JSONValue.parse(argsJSON)?.object != nil else {
                    throw WireError.truncatedToolCall(toolName: acc.name, stopReason: stopReason)
                }
                let fallbackIndex = acc.wireIndex ?? acc.order
                let resolvedID = acc.id.isEmpty ? "call_\(fallbackIndex)_\(UUID().uuidString.prefix(8))" : acc.id
                completedCalls.append(WirePendingToolCall(
                    id: resolvedID,
                    name: acc.name,
                    argumentsJSON: argsJSON
                ))
            }
            for call in completedCalls {
                await coalescer.emit(.toolCallCompleted(call))
            }
            await coalescer.emit(.completed(stopReason: stopReason))
        }

        var pending = ""
        func handleLine(_ line: Data) async throws -> Bool {
            if Task.isCancelled { throw CancellationError() }
            var line = line
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let trimmed = String(decoding: line, as: UTF8.self).trimmed
            if trimmed.isEmpty {
                pending = ""
                return true
            }
            guard trimmed.hasPrefix("data:") else { return true }
            let data = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" {
                sawDone = true
                return false
            }
            // A complete value on its own line wins, so one stray non-JSON line cannot
            // swallow every later event of a server that sends no blank lines.
            if let json = JSONValue.parse(data) {
                pending = ""
                try await handleJSON(json)
                return true
            }
            if pending.isEmpty {
                pending = data.utf8.count <= 16 * 1024 * 1024 ? data : ""
                return true
            }
            var payload = pending
            pending = ""
            payload += "\n"
            payload += data
            guard let json = JSONValue.parse(payload) else {
                pending = payload.utf8.count <= 16 * 1024 * 1024 ? payload : ""
                return true
            }
            try await handleJSON(json)
            return true
        }

        do {
            var framer = SSEByteFramer(byteLimit: 16 * 1024 * 1024, newlineMode: .lf)
            for try await chunk in chunks {
                if Task.isCancelled { throw CancellationError() }
                for frame in try framer.append(chunk) {
                    guard case .line(let line) = frame else { continue }
                    guard try await handleLine(line.content) else {
                        try await emitCompletedState()
                        await coalescer.finish()
                        return
                    }
                }
            }
            if let line = try framer.finish() {
                _ = try await handleLine(line.content)
            }
            guard sawDone, pending.trimmed.isEmpty else {
                throw WireError.httpError(statusCode: 200, rawBody: "The response stream ended prematurely before [DONE].")
            }
            try await emitCompletedState()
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

    static func chatURL(from baseURL: String) throws -> URL {
        let normalized = WireURL.normalizedBaseURL(baseURL)
        let target = normalized.hasSuffix("/chat/completions") ? normalized : "\(normalized)/chat/completions"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func modelsURL(from baseURL: String) throws -> URL {
        var normalized = WireURL.normalizedBaseURL(baseURL)
        if normalized.hasSuffix("/chat/completions") {
            normalized = String(normalized.dropLast("/chat/completions".count))
        }
        let target = normalized.hasSuffix("/models") ? normalized : "\(normalized)/models"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func buildChatRequest(_ request: WireRequest) throws -> URLRequest {
        let url = try chatURL(from: request.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: 300)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let trimmedKey = request.apiKey.trimmed
        if !trimmedKey.isEmpty {
            urlRequest.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }
        WireURL.applyStandardHeaders(
            to: &urlRequest,
            baseURL: request.baseURL,
            sessionID: request.sessionID,
            compat: request.compat
        )

        let payload = buildPayload(request)
        urlRequest.httpBody = JSONValue.object(payload).data()
        return urlRequest
    }

    static func buildPayload(_ request: WireRequest) -> [String: JSONValue] {
        var wireMessages: [JSONValue] = []
        var imageCount = 0
        var imageBase64Bytes = 0
        if !request.systemPrompt.trimmed.isEmpty {
            let roleName = request.compat.systemRole == .developer ? "developer" : "system"
            wireMessages.append(["role": .string(roleName), "content": .string(request.systemPrompt)])
        }

        for message in request.messages {
            wireMessages.append(contentsOf: serializeMessage(
                message,
                compat: request.compat,
                imageCount: &imageCount,
                imageBase64Bytes: &imageBase64Bytes
            ))
        }

        var payload: [String: JSONValue] = [
            "model": .string(request.model.id),
            "messages": .array(wireMessages),
            "stream": true,
        ]

        if request.compat.supportsStreamUsage {
            payload["stream_options"] = ["include_usage": true]
        }

        applyThinkingConfig(&payload, model: request.model, compat: request.compat, effort: request.effort)

        if !request.tools.isEmpty {
            payload["tools"] = .array(request.tools.map { tool in
                [
                    "type": "function",
                    "function": [
                        "name": .string(tool.name),
                        "description": .string(tool.description),
                        "parameters": tool.inputSchema,
                    ],
                ]
            })
            payload["tool_choice"] = "auto"
            if request.compat.supportsToolStream {
                payload["tool_stream"] = true
            }
            if !request.compat.supportsParallelToolCalls {
                payload["parallel_tool_calls"] = false
            }
        }

        if request.compat.maxTokensField != .omit,
           let maxTokens = WireHelpers.optionalPositiveInt(request.model.maxOutputTokens)
        {
            var resolvedMaxTokens = maxTokens
            let contextWindow = request.model.contextWindow
            if contextWindow > 0 {
                let payloadBytes = JSONValue.object(payload).data().count
                let nonImageBytes = max(0, payloadBytes - imageBase64Bytes)
                let estimatedInputTokens = WireHelpers.estimateTokens(utf8ByteCount: nonImageBytes)
                    + (imageCount * WireHelpers.tokensPerImage)
                if estimatedInputTokens + maxTokens > contextWindow,
                   contextWindow > estimatedInputTokens + 256
                {
                    resolvedMaxTokens = min(maxTokens, max(16, contextWindow - estimatedInputTokens - 256))
                }
            }
            switch request.compat.maxTokensField {
            case .maxTokens:
                let fieldName = Self.requiresMaxCompletionTokens(request.model.id)
                    ? "max_completion_tokens"
                    : "max_tokens"
                payload[fieldName] = .int(resolvedMaxTokens)
            case .maxCompletionTokens:
                payload["max_completion_tokens"] = .int(resolvedMaxTokens)
            case .omit:
                break
            }
        }

        return payload
    }

    private static func serializeMessage(
        _ message: AgentMessage,
        compat: WireCompat,
        imageCount: inout Int,
        imageBase64Bytes: inout Int
    ) -> [JSONValue] {
        switch message.role {
        case .user, .compactionSummary, .steering:
            let hasImage = message.blocks.contains { block in
                if case .image = block { return true }
                return false
            }
            if hasImage {
                var parts: [JSONValue] = []
                for block in message.blocks {
                    switch block {
                    case .text(let text):
                        parts.append(["type": "text", "text": .string(text)])
                    case .image(let mimeType, let base64, _):
                        imageCount += 1
                        imageBase64Bytes += base64.utf8.count
                        let dataURL = "data:\(mimeType);base64,\(base64)"
                        parts.append(["type": "image_url", "image_url": ["url": .string(dataURL)]])
                    default:
                        break
                    }
                }
                guard !parts.isEmpty else { return [] }
                return [["role": "user", "content": .array(parts)]]
            } else {
                return [["role": "user", "content": .string(message.textContent)]]
            }

        case .assistant:
            var object: [String: JSONValue] = [
                "role": "assistant",
                "content": .string(message.textContent),
            ]
            let thinking = message.thinkingText
            switch compat.reasoningReplay {
            case .reasoningContent:
                object["reasoning_content"] = .string(thinking)
            case .reasoning:
                if !thinking.isEmpty || !message.toolCalls.isEmpty {
                    object["reasoning"] = .string(thinking)
                }
            case .none, .anthropicSignature, .openAIEncrypted:
                break
            }
            let toolCalls = message.toolCalls
            if !toolCalls.isEmpty {
                object["tool_calls"] = .array(toolCalls.map { call in
                    [
                        "id": .string(call.id),
                        "type": "function",
                        "function": [
                            "name": .string(call.name),
                            "arguments": .string(call.argumentsJSON),
                        ],
                    ]
                })
            }
            return [.object(object)]

        case .toolResult:
            var results: [JSONValue] = []
            for block in message.blocks {
                if case .toolResult(let callID, _, let output, _) = block {
                    results.append([
                        "role": "tool",
                        "tool_call_id": .string(callID),
                        "content": .string(output),
                    ])
                }
            }
            return results
        }
    }

    private static func classifyStreamError(_ err: JSONValue, envelope: JSONValue) -> WireError {
        let message = err["message"]?.string ?? err.string ?? err.displayText
        let rawBody = envelope.compactString
        let numericCode = err["code"]?.int ?? err["status"]?.int ?? envelope["status"]?.int
        let codeString = (err["code"]?.string ?? "").lowercased()
        let statusString = (err["status"]?.string ?? "").lowercased()
        let typeString = (err["type"]?.string ?? "").lowercased()

        if numericCode == 401 || numericCode == 403 {
            return .authFailed(statusCode: numericCode ?? 401, message: message)
        }
        if codeString == "authentication_error"
            || codeString == "invalid_api_key"
            || codeString == "unauthorized"
            || typeString == "authentication_error"
            || typeString == "invalid_api_key"
            || statusString == "unauthenticated"
            || statusString == "permission_denied"
        {
            let status = statusString == "permission_denied" ? 403 : 401
            return .authFailed(statusCode: status, message: message)
        }

        if WireErrorClassifier.isContextLengthMessage(message)
            || WireErrorClassifier.isContextLengthMessage(codeString)
            || WireErrorClassifier.isContextLengthMessage(rawBody)
        {
            return .contextLengthExceeded(message: message.isEmpty ? rawBody : message)
        }

        if numericCode == 429
            || codeString == "rate_limit_exceeded"
            || codeString == "rate_limit_error"
            || typeString == "rate_limit_exceeded"
            || typeString == "rate_limit_error"
            || statusString == "resource_exhausted"
        {
            return .rateLimited(retryAfter: nil, statusCode: 429, rawBody: rawBody)
        }

        let overloadCodes: Set<String> = [
            "overloaded",
            "overloaded_error",
            "service_overloaded",
            "server_is_overloaded",
            "backend_unavailable",
            "server_shutting_down",
        ]
        if numericCode == 529
            || numericCode == 503
            || statusString == "unavailable"
            || overloadCodes.contains(codeString)
            || overloadCodes.contains(typeString)
            || WireErrorClassifier.isOverloadedBody(message)
        {
            let status = (numericCode == 529 || numericCode == 503) ? (numericCode ?? 503) : 503
            return .overloaded(retryAfter: nil, statusCode: status, rawBody: rawBody)
        }

        if let numericCode, (400...599).contains(numericCode) {
            return .httpError(statusCode: numericCode, rawBody: rawBody)
        }
        return .httpError(statusCode: 200, rawBody: message)
    }

    private static func bareModelID(_ modelID: String) -> String {
        let lower = modelID.trimmed.lowercased()
        if let slash = lower.lastIndex(of: "/") {
            return String(lower[lower.index(after: slash)...])
        }
        return lower
    }

    private static func requiresMaxCompletionTokens(_ modelID: String) -> Bool {
        let bare = bareModelID(modelID)
        return bare.hasPrefix("o1")
            || bare.hasPrefix("o3")
            || bare.hasPrefix("o4")
            || bare.hasPrefix("gpt-5")
            || bare.hasPrefix("gpt-6")
    }

    private static func isOpenAIModel(_ bare: String) -> Bool {
        bare.hasPrefix("gpt-")
            || bare.hasPrefix("o1")
            || bare.hasPrefix("o3")
            || bare.hasPrefix("o4")
            || bare.hasPrefix("codex-")
    }

    private static func openAIModelSupportsNoneEffort(_ bare: String) -> Bool {
        bare.hasPrefix("gpt-5.2")
            || bare.hasPrefix("gpt-5.4")
            || bare.hasPrefix("gpt-6-sol")
            || bare.hasPrefix("gpt-6-luna")
            || bare.hasPrefix("gpt-6.1-terra")
    }

    private static func isGPT5MinimalFallbackModel(_ bare: String) -> Bool {
        bare == "gpt-5"
            || bare.hasPrefix("gpt-5-mini")
            || bare.hasPrefix("gpt-5-nano")
            || bare.hasPrefix("gpt-5-20")
    }

    private static func isOpenRouterMandatoryReasoningModel(_ bare: String) -> Bool {
        bare.contains("opus-5-5")
            || bare.contains("opus-5.5")
            || bare.contains("fable-5")
            || bare.contains("mythos-5")
            || bare.contains("gemini-4")
            || bare.contains("glm-5.3")
            || bare.contains("glm-5.4")
            || bare.contains("gpt-6-astra")
            || bare.contains("gpt-6.3-astra")
            || bare.hasPrefix("o1")
            || bare.hasPrefix("o3")
            || bare.hasPrefix("o4")
            || bare.hasPrefix("gpt-6.1-sol")
            || bare.hasPrefix("gpt-6.2")
    }

    private static func isZaiForcedThinkingModel(_ bare: String) -> Bool {
        bare.hasPrefix("glm-5.3") || bare.hasPrefix("glm-5.4")
    }

    private static func applyThinkingConfig(
        _ payload: inout [String: JSONValue],
        model: ModelSpec,
        compat: WireCompat,
        effort: String?
    ) {
        let normalizedEffort = effort?.trimmed.lowercased()
        let isExplicitOff = normalizedEffort == "off" || normalizedEffort == "none"
        let bare = bareModelID(model.id)

        switch compat.thinkingFormat {
        case .none, .anthropic:
            break

        case .openAIReasoningEffort:
            if normalizedEffort == "none"
                && model.reasoningEfforts.contains("none")
                && (!isOpenAIModel(bare) || openAIModelSupportsNoneEffort(bare))
            {
                payload["reasoning_effort"] = .string("none")
                return
            }
            guard !isExplicitOff, var mapped = openAIReasoningEffort(normalizedEffort) else { return }
            if mapped == "max", isOpenAIModel(bare), !bare.hasPrefix("gpt-6.3-astra") {
                mapped = "xhigh"
            }
            payload["reasoning_effort"] = .string(mapped)

        case .openRouterReasoning:
            if isExplicitOff {
                guard !isOpenRouterMandatoryReasoningModel(bare) else { return }
                payload["reasoning"] = ["effort": "none"]
                return
            }
            guard var mapped = openAIReasoningEffort(normalizedEffort) else { return }
            if mapped == "max", isOpenAIModel(bare), !bare.hasPrefix("gpt-6.3-astra") {
                mapped = "xhigh"
            }
            payload["reasoning"] = ["effort": .string(mapped)]

        case .deepseek:
            if isExplicitOff {
                payload["thinking"] = ["type": "disabled"]
                return
            }
            payload["thinking"] = ["type": "enabled"]
            if let mapped = deepseekReasoningEffort(normalizedEffort) {
                payload["reasoning_effort"] = .string(mapped)
            }

        case .zai:
            if isExplicitOff {
                // GLM-5.3/5.4 return HTTP 400 on `thinking.type = "disabled"`; omit `thinking` for GLM 5+.
                if (glmMajorVersion(model.id) ?? 0) >= 5 {
                    return
                }
                payload["thinking"] = ["type": "disabled"]
                return
            }
            payload["thinking"] = ["type": "enabled", "clear_thinking": false]
            if let mapped = zaiReasoningEffort(normalizedEffort, mapOffToLow: false) {
                payload["reasoning_effort"] = .string(mapped)
            }
        }
    }

    /// Parses the major version from `glm-<major>.<minor>` or `glm-<major>` model IDs (with optional
    /// provider prefix or `-<suffix>`). Kept self-contained so standalone transport checks compile without `ZaiAPI`.
    private static func glmMajorVersion(_ id: String) -> Int? {
        var normalized = id.trimmed.lowercased()
        if let slash = normalized.lastIndex(of: "/") {
            normalized = String(normalized[normalized.index(after: slash)...])
        }
        guard normalized.hasPrefix("glm-") else { return nil }
        let body = normalized.dropFirst(4)
        let pieces = body.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if pieces.count == 2 && pieces[1].isEmpty { return nil }
        let parts = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (parts.count == 1 || parts.count == 2),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let major = Int(parts[0]) else { return nil }
        return major
    }

    private static func openAIReasoningEffort(_ effort: String?) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        switch effort {
        case "minimal", "low", "medium", "high", "xhigh", "max":
            return effort
        case "extra-high":
            return "xhigh"
        default:
            return nil
        }
    }

    private static func deepseekReasoningEffort(_ effort: String?) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        switch effort {
        case "minimal", "low":
            return "low"
        case "medium", "high":
            return "high"
        case "xhigh", "extra-high", "max":
            return "max"
        default:
            return nil
        }
    }

    private static func zaiReasoningEffort(_ effort: String?, mapOffToLow: Bool) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        switch effort {
        case "off", "none":
            return mapOffToLow ? "low" : nil
        case "minimal", "low":
            return "low"
        case "medium", "high":
            return "high"
        case "xhigh", "extra-high", "max":
            return "max"
        default:
            return nil
        }
    }
}
