import Foundation

/// Wire transport for the OpenAI Responses API (`/v1/responses`) and compatible endpoints
/// (Meta Muse, OpenAI Responses, and custom Responses gateways).
struct OpenAIResponsesTransport: WireTransport {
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
                    let urlRequest = try Self.buildResponsesRequest(request)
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

    /// Drains an OpenAI Responses SSE byte stream off the main actor and forwards
    /// coalesced `WireStreamEvent`s into `coalescer`.
    static func drainSSE(chunks: AsyncThrowingStream<Data, Error>, into coalescer: StreamCoalescer) async throws {
        struct TrackedFunctionCall {
            var outputIndex: Int?
            var itemID: String
            var callID: String
            var name: String
            var arguments: String
            var isFinished: Bool = false
            var isValid: Bool = false
        }

        var trackedCalls: [TrackedFunctionCall] = []
        var bufferedTools: [WirePendingToolCall] = []
        var didComplete = false

        func indexOfTrackedCall(itemID: String, callID: String = "", outputIndex: Int?) -> Int? {
            if !itemID.isEmpty, let idx = trackedCalls.firstIndex(where: { $0.itemID == itemID }) {
                return idx
            }
            if !callID.isEmpty, let idx = trackedCalls.firstIndex(where: { $0.callID == callID }) {
                return idx
            }
            if !itemID.isEmpty, let idx = trackedCalls.firstIndex(where: { $0.callID == itemID }) {
                return idx
            }
            if let outputIndex, let idx = trackedCalls.firstIndex(where: { $0.outputIndex == outputIndex }) {
                return idx
            }
            return nil
        }

        func classifyStreamFailure(_ json: JSONValue) -> WireError {
            let errObj: JSONValue = if let respErr = json["response"]?["error"], !respErr.isNull {
                respErr
            } else if let nestedErr = json["error"], nestedErr.object != nil {
                nestedErr
            } else {
                json
            }

            let code = (errObj["code"]?.string ?? json["code"]?.string ?? "").lowercased()
            let errType = (errObj["type"]?.string ?? "").lowercased()
            let message = errObj["message"]?.string
                ?? json["message"]?.string
                ?? json["error"]?.string
                ?? errObj.displayText
            let rawBody = json.compactString

            if code == "rate_limit_exceeded"
                || code == "rate_limit_error"
                || errType == "rate_limit_exceeded"
                || errType == "rate_limit_error"
            {
                return .rateLimited(retryAfter: nil, statusCode: 429, rawBody: rawBody)
            }

            let overloadCodes: Set<String> = [
                "server_shutting_down",
                "service_overloaded",
                "backend_unavailable",
                "server_is_overloaded",
            ]
            if overloadCodes.contains(code)
                || overloadCodes.contains(errType)
                || overloadCodes.contains(where: { message.localizedCaseInsensitiveContains($0) })
            {
                return .overloaded(retryAfter: nil, statusCode: 503, rawBody: rawBody)
            }

            if WireErrorClassifier.isContextLengthMessage(message)
                || WireErrorClassifier.isContextLengthMessage(code)
                || WireErrorClassifier.isContextLengthMessage(rawBody)
            {
                return .contextLengthExceeded(message: message.isEmpty ? rawBody : message)
            }

            if code == "authentication_error"
                || code == "invalid_api_key"
                || errType == "authentication_error"
                || errType == "invalid_api_key"
            {
                return .authFailed(statusCode: 401, message: message)
            }

            let statusCode = (code == "server_error" || errType == "server_error") ? 500 : 400
            return .httpError(statusCode: statusCode, rawBody: rawBody)
        }

        func handleTerminalEvent(isIncomplete: Bool, json: JSONValue) async throws -> Bool {
            guard !didComplete else { return false }
            let responseObj = json["response"] ?? json

            let stopReason: String
            if isIncomplete {
                let incompleteDetails = responseObj["incomplete_details"] ?? json["incomplete_details"]
                let reason = (incompleteDetails?["reason"]?.string).flatMap { $0.isEmpty ? nil : $0 } ?? "incomplete"
                // An incomplete response never runs tools: a filtered or truncated turn
                // must not act on calls the model did not finish deciding.
                let unfinishedCall = trackedCalls.first(where: { !$0.isFinished || !$0.isValid })
                if !bufferedTools.isEmpty || unfinishedCall != nil {
                    if reason == "max_output_tokens" {
                        let toolName = unfinishedCall?.name.trimmed.nilIfEmpty
                            ?? bufferedTools.first?.name.trimmed.nilIfEmpty
                            ?? "tool"
                        throw WireError.truncatedToolCall(toolName: toolName, stopReason: "length")
                    }
                    throw WireError.httpError(
                        statusCode: 200,
                        rawBody: "The response stopped early (\(reason)) while making a tool call."
                    )
                }
                stopReason = reason == "max_output_tokens" ? "length" : reason
            } else {
                if let unfinishedCall = trackedCalls.first(where: { !$0.isFinished || !$0.isValid }) {
                    let toolName = unfinishedCall.name.trimmed.nilIfEmpty ?? "tool"
                    throw WireError.truncatedToolCall(toolName: toolName, stopReason: nil)
                }
                stopReason = bufferedTools.isEmpty ? "stop" : "tool_calls"
            }

            var finalUsage: WireUsage?
            if let u = (responseObj["usage"] ?? json["usage"]), u.object != nil {
                let input = u["input_tokens"]?.int ?? 0
                let output = u["output_tokens"]?.int ?? 0
                let cached = u["input_tokens_details"]?["cached_tokens"]?.int ?? 0
                finalUsage = WireUsage(
                    inputTokens: input,
                    outputTokens: output,
                    cachedInputTokens: cached
                )
            }

            didComplete = true
            for call in bufferedTools {
                await coalescer.emit(.toolCallCompleted(call))
            }
            if let finalUsage {
                await coalescer.emit(.usage(finalUsage))
            }
            await coalescer.emit(.completed(stopReason: stopReason))
            return false
        }

        func handleEvent(eventType: String?, json: JSONValue) async throws -> Bool {
            let resolvedType = json["type"]?.string ?? eventType ?? ""
            switch resolvedType {
            case "response.output_item.added", "output_item.added":
                let item = json["item"] ?? .null
                guard item["type"]?.string == "function_call" else { return true }
                let outputIndex = json["output_index"]?.int
                let itemID = item["id"]?.string ?? ""
                let callID = item["call_id"]?.string ?? ""
                let name = item["name"]?.string ?? ""
                let initialArgs = item["arguments"]?.string ?? ""
                if let idx = indexOfTrackedCall(itemID: itemID, callID: callID, outputIndex: outputIndex) {
                    if let outputIndex { trackedCalls[idx].outputIndex = outputIndex }
                    if !itemID.isEmpty { trackedCalls[idx].itemID = itemID }
                    if !callID.isEmpty { trackedCalls[idx].callID = callID }
                    if !name.isEmpty { trackedCalls[idx].name = name }
                    if !initialArgs.isEmpty { trackedCalls[idx].arguments = initialArgs }
                } else {
                    trackedCalls.append(TrackedFunctionCall(
                        outputIndex: outputIndex,
                        itemID: itemID,
                        callID: callID,
                        name: name,
                        arguments: initialArgs
                    ))
                }
                return true

            case "response.output_text.delta", "output_text.delta":
                if let delta = json["delta"]?.string, !delta.isEmpty {
                    await coalescer.appendText(delta)
                }
                return true

            case "response.reasoning_summary_part.added", "reasoning_summary_part.added":
                if let summaryIndex = json["summary_index"]?.int, summaryIndex > 0 {
                    await coalescer.appendThinking("\n\n")
                }
                return true

            case "response.reasoning_summary_text.delta", "reasoning_summary_text.delta",
                 "response.reasoning_text.delta", "reasoning_text.delta":
                if let delta = json["delta"]?.string, !delta.isEmpty {
                    await coalescer.appendThinking(delta)
                }
                return true

            case "response.function_call_arguments.delta", "function_call_arguments.delta":
                let delta = json["delta"]?.string ?? ""
                guard !delta.isEmpty else { return true }
                let itemID = json["item_id"]?.string ?? ""
                let outputIndex = json["output_index"]?.int
                if let idx = indexOfTrackedCall(itemID: itemID, outputIndex: outputIndex) {
                    trackedCalls[idx].arguments += delta
                } else {
                    trackedCalls.append(TrackedFunctionCall(
                        outputIndex: outputIndex,
                        itemID: itemID,
                        callID: "",
                        name: "",
                        arguments: delta
                    ))
                }
                return true

            case "response.function_call_arguments.done", "function_call_arguments.done":
                let itemID = json["item_id"]?.string ?? ""
                let outputIndex = json["output_index"]?.int
                let name = json["name"]?.string ?? ""
                if let idx = indexOfTrackedCall(itemID: itemID, outputIndex: outputIndex) {
                    if let args = json["arguments"]?.string {
                        trackedCalls[idx].arguments = args
                    }
                    if !name.isEmpty {
                        trackedCalls[idx].name = name
                    }
                } else if let args = json["arguments"]?.string {
                    trackedCalls.append(TrackedFunctionCall(
                        outputIndex: outputIndex,
                        itemID: itemID,
                        callID: "",
                        name: name,
                        arguments: args
                    ))
                }
                return true

            case "response.output_item.done", "output_item.done":
                let item = json["item"] ?? .null
                let itemType = item["type"]?.string ?? ""
                switch itemType {
                case "reasoning":
                    if let encrypted = item["encrypted_content"]?.string, !encrypted.isEmpty {
                        let summary: JSONValue = if let arr = item["summary"]?.array {
                            .array(arr)
                        } else {
                            .array([])
                        }
                        var replayObject: [String: JSONValue] = [
                            "type": "reasoning",
                            "summary": summary,
                            "encrypted_content": .string(encrypted),
                        ]
                        if let id = item["id"]?.string {
                            replayObject["id"] = .string(id)
                        }
                        await coalescer.emit(.redactedThinking(JSONValue.object(replayObject).compactString))
                    }

                case "function_call":
                    let outputIndex = json["output_index"]?.int
                    let itemID = item["id"]?.string ?? ""
                    let itemCallID = item["call_id"]?.string ?? ""
                    let idx = indexOfTrackedCall(itemID: itemID, callID: itemCallID, outputIndex: outputIndex)
                    let tracked = idx.map { trackedCalls[$0] }

                    let resolvedName = (item["name"]?.string).flatMap { $0.isEmpty ? nil : $0 }
                        ?? tracked.flatMap { $0.name.isEmpty ? nil : $0.name }
                        ?? ""
                    guard !resolvedName.isEmpty else {
                        if let idx {
                            trackedCalls[idx].isFinished = true
                            trackedCalls[idx].isValid = false
                        }
                        throw WireError.httpError(
                            statusCode: 200,
                            rawBody: "The response stream sent a function_call item without a name."
                        )
                    }

                    let idCandidates: [String?] = [
                        item["call_id"]?.string, tracked?.callID, item["id"]?.string, tracked?.itemID,
                    ]
                    let fallbackID = "call_\(outputIndex ?? bufferedTools.count)_\(UUID().uuidString.prefix(8))"
                    let resolvedID: String = idCandidates.compactMap { $0 }.first { !$0.isEmpty } ?? fallbackID

                    let rawArgs: String
                    if let itemArgs = item["arguments"]?.string, !itemArgs.isEmpty {
                        rawArgs = itemArgs
                    } else {
                        rawArgs = tracked?.arguments ?? ""
                    }
                    let argsJSON = rawArgs.trimmed.isEmpty ? "{}" : rawArgs

                    guard JSONValue.parse(argsJSON)?.object != nil else {
                        if let idx {
                            trackedCalls[idx].isFinished = true
                            trackedCalls[idx].isValid = false
                        }
                        throw WireError.truncatedToolCall(toolName: resolvedName, stopReason: nil)
                    }

                    if let idx {
                        trackedCalls[idx].callID = resolvedID
                        trackedCalls[idx].name = resolvedName
                        trackedCalls[idx].arguments = argsJSON
                        trackedCalls[idx].isFinished = true
                        trackedCalls[idx].isValid = true
                    } else {
                        trackedCalls.append(TrackedFunctionCall(
                            outputIndex: outputIndex,
                            itemID: itemID,
                            callID: resolvedID,
                            name: resolvedName,
                            arguments: argsJSON,
                            isFinished: true,
                            isValid: true
                        ))
                    }
                    bufferedTools.append(WirePendingToolCall(
                        id: resolvedID,
                        name: resolvedName,
                        argumentsJSON: argsJSON
                    ))

                default:
                    break
                }
                return true

            case "response.completed":
                return try await handleTerminalEvent(isIncomplete: false, json: json)

            case "response.incomplete":
                return try await handleTerminalEvent(isIncomplete: true, json: json)

            case "response.failed", "error":
                throw classifyStreamFailure(json)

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
            if data == "[DONE]" {
                pendingData = ""
                currentEventType = nil
                return true
            }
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
                throw WireError.httpError(
                    statusCode: 200,
                    rawBody: "The response stream ended prematurely before a terminal response event."
                )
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

    static func responsesURL(from baseURL: String) throws -> URL {
        let normalized = WireURL.normalizedBaseURL(baseURL)
        let target = normalized.hasSuffix("/responses") ? normalized : "\(normalized)/responses"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func modelsURL(from baseURL: String) throws -> URL {
        var normalized = WireURL.normalizedBaseURL(baseURL)
        if normalized.hasSuffix("/responses") {
            normalized = String(normalized.dropLast("/responses".count))
        } else if normalized.hasSuffix("/chat/completions") {
            normalized = String(normalized.dropLast("/chat/completions".count))
        }
        let target = normalized.hasSuffix("/models") ? normalized : "\(normalized)/models"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    static func buildResponsesRequest(_ request: WireRequest) throws -> URLRequest {
        let url = try responsesURL(from: request.baseURL)
        var urlRequest = URLRequest(url: url, timeoutInterval: 300)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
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
        var inputItems: [JSONValue] = []
        var seenReasoningIDs = Set<String>()
        var seenMessageIDs = Set<String>()
        var imageCount = 0
        var imageBase64Bytes = 0

        for message in request.messages {
            let serialized = serializeMessage(
                message,
                compat: request.compat,
                seenReasoningIDs: &seenReasoningIDs,
                seenMessageIDs: &seenMessageIDs,
                imageCount: &imageCount,
                imageBase64Bytes: &imageBase64Bytes
            )
            inputItems.append(contentsOf: serialized)
        }

        var payload: [String: JSONValue] = [
            "model": .string(request.model.id),
            "input": .array(inputItems),
            "stream": true,
            "store": false,
        ]

        if !request.systemPrompt.trimmed.isEmpty {
            payload["instructions"] = .string(request.systemPrompt)
        }

        let normalizedEffort = request.effort?.trimmed.lowercased()
        let isExplicitOff = normalizedEffort == "off" || normalizedEffort == "none"
        let bare = Self.bareModelID(request.model.id)
        let sendsExplicitNone = request.compat.thinkingFormat == .openAIReasoningEffort
            && normalizedEffort == "none"
            && request.model.reasoningEfforts.contains("none")
            && (!Self.isOpenAIModel(bare) || Self.supportsNoneEffort(bare))

        if request.compat.reasoningReplay == .openAIEncrypted
            || request.compat.thinkingFormat == .openAIReasoningEffort
        {
            payload["include"] = ["reasoning.encrypted_content"]
        }

        if request.compat.thinkingFormat == .openAIReasoningEffort {
            var reasoning: [String: JSONValue] = ["summary": "auto"]
            if sendsExplicitNone {
                reasoning["effort"] = "none"
            } else if let normalizedEffort, !normalizedEffort.isEmpty, !isExplicitOff {
                var mapped = normalizedEffort == "extra-high" ? "xhigh" : normalizedEffort
                if mapped == "max",
                   !Self.isMetaEndpoint(request.baseURL),
                   Self.isOpenAIModel(bare),
                   !bare.hasPrefix("gpt-6.3-astra")
                {
                    mapped = "xhigh"
                }
                reasoning["effort"] = .string(mapped)
            }
            payload["reasoning"] = .object(reasoning)
        }

        if !request.tools.isEmpty {
            payload["tools"] = .array(request.tools.map { tool in
                [
                    "type": "function",
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": tool.inputSchema,
                    "strict": false,
                ]
            })
            payload["tool_choice"] = "auto"
            if !request.compat.supportsParallelToolCalls {
                payload["parallel_tool_calls"] = false
            }
        }

        if request.compat.maxTokensField != .omit,
           let maxOutput = WireHelpers.optionalPositiveInt(request.model.maxOutputTokens)
        {
            let contextWindow = request.model.contextWindow
            if contextWindow > maxOutput {
                let payloadBytes = JSONValue.object(payload).data().count
                let nonImageBytes = max(0, payloadBytes - imageBase64Bytes)
                let estimatedInputTokens = WireHelpers.estimateTokens(utf8ByteCount: nonImageBytes)
                    + (imageCount * WireHelpers.tokensPerImage)
                let clamped = max(16, min(maxOutput, contextWindow - estimatedInputTokens - 256))
                payload["max_output_tokens"] = .int(clamped)
            } else {
                payload["max_output_tokens"] = .int(maxOutput)
            }
        }

        return payload
    }

    private static func bareModelID(_ modelID: String) -> String {
        let lower = modelID.trimmed.lowercased()
        if let slash = lower.lastIndex(of: "/") {
            return String(lower[lower.index(after: slash)...])
        }
        return lower
    }

    private static func isOpenAIModel(_ bare: String) -> Bool {
        bare.hasPrefix("gpt-")
            || bare.hasPrefix("o1")
            || bare.hasPrefix("o3")
            || bare.hasPrefix("o4")
            || bare.hasPrefix("codex-")
    }

    private static func isMetaEndpoint(_ baseURL: String) -> Bool {
        guard let host = URL(string: WireURL.normalizedBaseURL(baseURL))?.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return host == "meta.ai" || host.hasSuffix(".meta.ai")
    }

    private static func supportsNoneEffort(_ bare: String) -> Bool {
        bare.hasPrefix("gpt-5.2")
            || bare.hasPrefix("gpt-5.4")
            || bare.hasPrefix("gpt-6-sol")
            || bare.hasPrefix("gpt-6-luna")
            || bare.hasPrefix("gpt-6.1-terra")
    }

    private static func serializeMessage(
        _ message: AgentMessage,
        compat: WireCompat,
        seenReasoningIDs: inout Set<String>,
        seenMessageIDs: inout Set<String>,
        imageCount: inout Int,
        imageBase64Bytes: inout Int
    ) -> [JSONValue] {
        switch message.role {
        case .user, .compactionSummary, .steering:
            var parts: [JSONValue] = []
            for block in message.blocks {
                switch block {
                case .text(let text):
                    guard !text.isEmpty else { continue }
                    parts.append([
                        "type": "input_text",
                        "text": .string(text),
                    ])
                case .image(let mimeType, let base64, _):
                    imageCount += 1
                    imageBase64Bytes += base64.utf8.count
                    let dataURL = "data:\(mimeType);base64,\(base64)"
                    parts.append([
                        "type": "input_image",
                        "image_url": .string(dataURL),
                        "detail": "auto",
                    ])
                default:
                    break
                }
            }
            guard !parts.isEmpty else { return [] }
            return [[
                "type": "message",
                "role": "user",
                "content": .array(parts),
            ]]

        case .assistant:
            var reasoningItems: [JSONValue] = []
            var turnReasoningIDs = Set<String>()

            if compat.reasoningReplay == .openAIEncrypted {
                for block in message.blocks {
                    guard case .thinking(_, _, let redactedData) = block,
                          let redactedData, !redactedData.isEmpty,
                          let parsed = JSONValue.parse(redactedData),
                          var reasoningObj = parsed.object,
                          reasoningObj["type"]?.string == "reasoning",
                          let encrypted = reasoningObj["encrypted_content"]?.string,
                          !encrypted.isEmpty
                    else { continue }

                    if let id = reasoningObj["id"]?.string, !id.isEmpty {
                        guard !seenReasoningIDs.contains(id), !turnReasoningIDs.contains(id) else { continue }
                        turnReasoningIDs.insert(id)
                    }
                    if reasoningObj["summary"]?.array == nil {
                        reasoningObj["summary"] = .array([])
                    }
                    reasoningItems.append(.object(reasoningObj))
                }
            }

            let text = message.textContent
            let toolCalls = message.toolCalls
            var followItems: [JSONValue] = []

            if !text.isEmpty {
                let rawUUID = message.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                var msgID = "msg_\(rawUUID)"
                if !seenMessageIDs.insert(msgID).inserted {
                    let fallbackUUID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                    msgID = "msg_\(fallbackUUID)"
                    seenMessageIDs.insert(msgID)
                }
                var messageItem: [String: JSONValue] = [
                    "type": "message",
                    "id": .string(msgID),
                    "role": "assistant",
                    "status": "completed",
                    "content": [
                        [
                            "type": "output_text",
                            "text": .string(text),
                            "annotations": [],
                        ]
                    ],
                ]
                if !toolCalls.isEmpty {
                    messageItem["phase"] = "commentary"
                }
                followItems.append(.object(messageItem))
            }

            for call in toolCalls {
                followItems.append([
                    "type": "function_call",
                    "call_id": .string(call.id),
                    "name": .string(call.name),
                    "arguments": .string(call.argumentsJSON),
                ])
            }

            guard !followItems.isEmpty else { return [] }
            seenReasoningIDs.formUnion(turnReasoningIDs)
            return reasoningItems + followItems

        case .toolResult:
            var outputs: [JSONValue] = []
            for block in message.blocks {
                if case .toolResult(let callID, _, let output, _) = block {
                    outputs.append([
                        "type": "function_call_output",
                        "call_id": .string(callID),
                        "output": .string(output),
                    ])
                }
            }
            return outputs
        }
    }
}
