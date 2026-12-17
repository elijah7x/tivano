import Foundation

/// Metadata returned by the Google Gemini Files API for an uploaded media file.
struct GeminiUploadedFile: Sendable, Hashable {
    var name: String
    var uri: String
    var mimeType: String
    var state: String?
}

/// Native Google Gemini wire transport using `generateContent` SSE streaming
/// (`:streamGenerateContent?alt=sse`) and the resumable Gemini Files API for video uploads.
struct GeminiNativeTransport: WireTransport {
    struct APIRootComponents: Sendable, Hashable {
        var origin: String
        var pathPrefix: String
        var apiVersion: String
    }

    private let retryPolicy: RetryPolicy

    init(retryPolicy: RetryPolicy = .default) {
        self.retryPolicy = retryPolicy
    }

    // MARK: - WireTransport

    func stream(_ request: WireRequest) -> AsyncThrowingStream<WireStreamEvent, Error> {
        let retryPolicy = self.retryPolicy
        return AsyncThrowingStream { continuation in
            let coalescer = StreamCoalescer(continuation: continuation)
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let urlRequest = try Self.buildGenerateContentRequest(request)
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
        Self.applyAPIKeyAndExtraHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &request)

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
        let items = json["models"]?.array ?? []
        var seen = Set<String>()
        var discovered: [DiscoveredWireModel] = []
        discovered.reserveCapacity(items.count)

        for item in items {
            guard var id = item["name"]?.string?.trimmed, !id.isEmpty else { continue }
            if id.lowercased().hasPrefix("models/") {
                id = String(id.dropFirst("models/".count))
            }
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let displayName = item["displayName"]?.string?.trimmed.nilIfEmpty
            let contextWindow = WireHelpers.optionalPositiveInt(item["inputTokenLimit"]?.int)
            let maxOutputTokens = WireHelpers.optionalPositiveInt(item["outputTokenLimit"]?.int)
            discovered.append(DiscoveredWireModel(
                id: id,
                displayName: displayName,
                contextWindow: contextWindow,
                maxOutputTokens: maxOutputTokens
            ))
        }
        return discovered
    }

    // MARK: - Capability Helpers

    nonisolated static func isGoogleGeminiEndpoint(_ endpoint: BYOKEndpoint) -> Bool {
        if endpoint.presetKind == .gemini {
            return true
        }
        let normalized = WireURL.normalizedBaseURL(endpoint.baseURL)
        guard let host = URL(string: normalized)?.host?.lowercased() else {
            return false
        }
        return host == "generativelanguage.googleapis.com"
    }

    nonisolated static func isMultimodalGeminiModel(_ modelID: String) -> Bool {
        var normalized = modelID.trimmed.lowercased()
        if normalized.hasPrefix("models/") {
            normalized = String(normalized.dropFirst("models/".count))
        }
        guard normalized.contains("gemini") else { return false }
        let excludedMarkers = [
            "embedding",
            "aqa",
            "imagen",
            "veo",
            "tts",
            "lyria",
            "whisper",
            "audio-only",
        ]
        return !excludedMarkers.contains { normalized.contains($0) }
    }

    nonisolated static func supportsNativeVideo(
        endpoint: BYOKEndpoint,
        modelID: String,
        supportsVision: Bool?
    ) -> Bool {
        isGoogleGeminiEndpoint(endpoint)
            && isMultimodalGeminiModel(modelID)
            && (supportsVision ?? true)
    }

    // MARK: - URL Builders

    nonisolated static func apiRootComponents(from baseURL: String) throws -> APIRootComponents {
        let normalized = WireURL.normalizedBaseURL(baseURL)
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme, !scheme.isEmpty,
              let host = components.host, !host.isEmpty else {
            throw WireError.transport(URLError(.badURL))
        }

        var originComponents = URLComponents()
        originComponents.scheme = scheme
        originComponents.host = host
        originComponents.port = components.port
        guard let origin = originComponents.string, !origin.isEmpty else {
            throw WireError.transport(URLError(.badURL))
        }

        var segments = components.path
            .split(separator: "/")
            .map(String.init)

        if segments.count >= 2,
           segments[segments.count - 2].lowercased() == "chat",
           segments[segments.count - 1].lowercased() == "completions" {
            segments.removeLast(2)
        }
        if segments.last?.lowercased() == "openai" {
            segments.removeLast()
        }

        let knownVersions: Set<String> = ["v1beta", "v1", "v1alpha"]
        let apiVersion: String
        if let last = segments.last?.lowercased(), knownVersions.contains(last) {
            apiVersion = last
            segments.removeLast()
        } else {
            apiVersion = "v1beta"
        }

        let pathPrefix = segments.isEmpty ? "" : "/" + segments.joined(separator: "/")
        return APIRootComponents(origin: origin, pathPrefix: pathPrefix, apiVersion: apiVersion)
    }

    nonisolated static func uploadURL(from baseURL: String) throws -> URL {
        let root = try apiRootComponents(from: baseURL)
        let target = "\(root.origin)/upload\(root.pathPrefix)/\(root.apiVersion)/files"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    nonisolated static func fileURL(from baseURL: String, fileName: String) throws -> URL {
        let root = try apiRootComponents(from: baseURL)
        var normalizedName = fileName.trimmed
        while normalizedName.hasPrefix("/") {
            normalizedName.removeFirst()
        }
        for versionPrefix in ["\(root.apiVersion)/", "v1beta/", "v1/", "v1alpha/"] {
            if normalizedName.lowercased().hasPrefix(versionPrefix) {
                normalizedName = String(normalizedName.dropFirst(versionPrefix.count))
                break
            }
        }
        if !normalizedName.isEmpty && !normalizedName.hasPrefix("files/") {
            normalizedName = "files/\(normalizedName)"
        }
        guard !normalizedName.isEmpty else {
            throw WireError.transport(URLError(.badURL))
        }
        let target = "\(root.origin)\(root.pathPrefix)/\(root.apiVersion)/\(normalizedName)"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    nonisolated static func modelsURL(from baseURL: String) throws -> URL {
        var normalized = WireURL.normalizedBaseURL(baseURL)
        if normalized.lowercased().hasSuffix("/models") {
            normalized = String(normalized.dropLast("/models".count))
        }
        let root = try apiRootComponents(from: normalized)
        let target = "\(root.origin)\(root.pathPrefix)/\(root.apiVersion)/models"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    nonisolated static func generateContentURL(from baseURL: String, modelID: String) throws -> URL {
        let root = try apiRootComponents(from: baseURL)
        var cleanModelID = modelID.trimmed
        if cleanModelID.lowercased().hasPrefix("models/") {
            cleanModelID = String(cleanModelID.dropFirst("models/".count))
        }
        guard !cleanModelID.isEmpty else {
            throw WireError.transport(URLError(.badURL))
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:"))
        let encodedModelID = cleanModelID.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanModelID
        let target = "\(root.origin)\(root.pathPrefix)/\(root.apiVersion)/models/\(encodedModelID):streamGenerateContent?alt=sse"
        guard let url = URL(string: target), url.scheme != nil else {
            throw WireError.transport(URLError(.badURL))
        }
        return url
    }

    // MARK: - Files API

    static func uploadVideo(
        at fileURL: URL,
        mimeType: String,
        displayName: String,
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        session: URLSession = WireTransports.streamingSession,
        pollInterval: Duration = .seconds(1),
        maxPollAttempts: Int = 120
    ) async throws -> GeminiUploadedFile {
        try Task.checkCancellation()

        let resolvedFileURL = fileURL.resolvingSymlinksInPath()
        let fileSize: Int
        do {
            let values = try resolvedFileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile != false, let size = values.fileSize else {
                throw WireError.httpError(statusCode: 400, rawBody: "Video file is unreadable: \(displayName).")
            }
            fileSize = size
        } catch let wireError as WireError {
            throw wireError
        } catch {
            throw WireError.transport(error)
        }

        // Step 1: Initiate resumable upload session.
        let startURL = try uploadURL(from: baseURL)
        var startRequest = URLRequest(url: startURL, timeoutInterval: 60)
        startRequest.httpMethod = "POST"
        startRequest.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        startRequest.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        startRequest.setValue(String(fileSize), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        startRequest.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        startRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAPIKeyAndExtraHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &startRequest)
        let metadataPayload: JSONValue = ["file": ["display_name": .string(displayName)]]
        startRequest.httpBody = metadataPayload.data()

        let (startData, startResponse): (Data, URLResponse)
        do {
            (startData, startResponse) = try await session.data(for: startRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw WireError.transport(error)
        }

        guard let startHTTP = startResponse as? HTTPURLResponse else {
            throw WireError.transport(URLError(.badServerResponse))
        }
        guard (200...299).contains(startHTTP.statusCode) else {
            let body = String(decoding: startData.prefix(16_384), as: UTF8.self)
            throw WireErrorClassifier.classify(statusCode: startHTTP.statusCode, response: startHTTP, rawBody: body)
        }
        guard let rawUploadLocation = startHTTP.value(forHTTPHeaderField: "X-Goog-Upload-URL")?.trimmed,
              !rawUploadLocation.isEmpty,
              let resumableUploadURL = URL(string: rawUploadLocation, relativeTo: startURL)?.absoluteURL,
              resumableUploadURL.scheme != nil else {
            throw WireError.httpError(
                statusCode: startHTTP.statusCode,
                rawBody: "Gemini Files API did not return an X-Goog-Upload-URL header."
            )
        }

        // Step 2: Stream file bytes directly from disk without loading the file into memory.
        try Task.checkCancellation()
        var uploadRequest = URLRequest(url: resumableUploadURL, timeoutInterval: 300)
        uploadRequest.httpMethod = "POST"
        uploadRequest.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        uploadRequest.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        uploadRequest.setValue(mimeType, forHTTPHeaderField: "Content-Type")

        let (uploadData, uploadResponse): (Data, URLResponse)
        do {
            (uploadData, uploadResponse) = try await session.upload(for: uploadRequest, fromFile: resolvedFileURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw WireError.transport(error)
        }

        guard let uploadHTTP = uploadResponse as? HTTPURLResponse else {
            throw WireError.transport(URLError(.badServerResponse))
        }
        guard (200...299).contains(uploadHTTP.statusCode) else {
            let body = String(decoding: uploadData.prefix(16_384), as: UTF8.self)
            throw WireErrorClassifier.classify(statusCode: uploadHTTP.statusCode, response: uploadHTTP, rawBody: body)
        }

        guard let uploadJSON = JSONValue.parse(uploadData) else {
            throw WireError.httpError(
                statusCode: uploadHTTP.statusCode,
                rawBody: "Gemini Files API returned invalid JSON after video upload."
            )
        }
        let fileObj = uploadJSON["file"] ?? uploadJSON
        guard let uploadedName = fileObj["name"]?.string?.trimmed, !uploadedName.isEmpty,
              let uploadedURI = fileObj["uri"]?.string?.trimmed, !uploadedURI.isEmpty else {
            throw WireError.httpError(
                statusCode: uploadHTTP.statusCode,
                rawBody: "Gemini Files API upload response was missing file.name or file.uri."
            )
        }

        var uploaded = GeminiUploadedFile(
            name: uploadedName,
            uri: uploadedURI,
            mimeType: fileObj["mimeType"]?.string?.trimmed.nilIfEmpty ?? mimeType,
            state: fileObj["state"]?.string?.trimmed.nilIfEmpty
        )

        func cleanupRemoteFileDetached() async {
            await Task.detached(priority: .utility) {
                await Self.deleteFile(
                    named: uploadedName,
                    baseURL: baseURL,
                    apiKey: apiKey,
                    compat: compat,
                    session: session
                )
            }.value
        }

        if Task.isCancelled {
            await cleanupRemoteFileDetached()
            throw CancellationError()
        }

        // Step 3: Verify processing state, polling until ACTIVE and deleting remotely on any failure.
        let initialState = uploaded.state?.uppercased() ?? ""
        if initialState == "FAILED" {
            let reason = fileObj["error"]?["message"]?.string
                ?? "Gemini failed to process uploaded video \(displayName)."
            await cleanupRemoteFileDetached()
            throw WireError.httpError(statusCode: 422, rawBody: reason)
        }

        if initialState == "PROCESSING" {
            let statusURL = try Self.fileURL(from: baseURL, fileName: uploadedName)
            let attempts = max(0, maxPollAttempts)
            var isActive = false

            for _ in 0..<attempts {
                do {
                    try await Task.sleep(for: pollInterval)
                } catch is CancellationError {
                    await cleanupRemoteFileDetached()
                    throw CancellationError()
                }

                var pollRequest = URLRequest(url: statusURL, timeoutInterval: 30)
                pollRequest.httpMethod = "GET"
                pollRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                applyAPIKeyAndExtraHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &pollRequest)

                let (pollData, pollResponse): (Data, URLResponse)
                do {
                    (pollData, pollResponse) = try await session.data(for: pollRequest)
                } catch is CancellationError {
                    await cleanupRemoteFileDetached()
                    throw CancellationError()
                } catch {
                    await cleanupRemoteFileDetached()
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                        throw CancellationError()
                    }
                    throw WireError.transport(error)
                }

                guard let pollHTTP = pollResponse as? HTTPURLResponse else {
                    await cleanupRemoteFileDetached()
                    throw WireError.transport(URLError(.badServerResponse))
                }
                guard (200...299).contains(pollHTTP.statusCode) else {
                    let body = String(decoding: pollData.prefix(16_384), as: UTF8.self)
                    await cleanupRemoteFileDetached()
                    throw WireErrorClassifier.classify(statusCode: pollHTTP.statusCode, response: pollHTTP, rawBody: body)
                }

                let pollJSON = JSONValue.parse(pollData)
                let polledFile = pollJSON?["file"] ?? pollJSON
                let polledState = polledFile?["state"]?.string?.trimmed.nilIfEmpty
                uploaded.state = polledState
                if let refreshedURI = polledFile?["uri"]?.string?.trimmed.nilIfEmpty {
                    uploaded.uri = refreshedURI
                }
                if let refreshedMime = polledFile?["mimeType"]?.string?.trimmed.nilIfEmpty {
                    uploaded.mimeType = refreshedMime
                }

                let normalizedState = polledState?.uppercased() ?? ""
                if normalizedState.isEmpty || normalizedState == "ACTIVE" {
                    isActive = true
                    break
                }
                if normalizedState == "FAILED" {
                    let reason = polledFile?["error"]?["message"]?.string
                        ?? "Gemini failed to process uploaded video \(displayName)."
                    await cleanupRemoteFileDetached()
                    throw WireError.httpError(statusCode: 422, rawBody: reason)
                }
            }

            if !isActive {
                await cleanupRemoteFileDetached()
                throw WireError.httpError(
                    statusCode: 504,
                    rawBody: "Timed out waiting for Gemini to process uploaded video \(displayName)."
                )
            }
        }

        return uploaded
    }

    static func deleteFile(
        named fileName: String,
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        session: URLSession = WireTransports.streamingSession
    ) async {
        guard let url = try? fileURL(from: baseURL, fileName: fileName) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "DELETE"
        applyAPIKeyAndExtraHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &request)
        _ = try? await session.data(for: request)
    }

    // MARK: - SSE Framing & Parsing

    static func drainSSE(chunks: AsyncThrowingStream<Data, Error>, into coalescer: StreamCoalescer) async throws {
        var completedTools: [WirePendingToolCall] = []
        var toolCallCounter = 0
        var latestUsage: WireUsage?
        var stopReason: String?
        var sawEvent = false

        func classifyStreamError(_ err: JSONValue, raw: String) -> WireError {
            let code = err["code"]?.int
            let status = err["status"]?.string?.uppercased() ?? ""
            let message = err["message"]?.string ?? err.displayText

            if code == 401 || code == 403 || status == "UNAUTHENTICATED" || status == "PERMISSION_DENIED" {
                return .authFailed(statusCode: code ?? 401, message: message)
            }
            if code == 429 || status == "RESOURCE_EXHAUSTED" {
                return .rateLimited(retryAfter: nil, statusCode: 429, rawBody: raw)
            }
            if code == 503 || status == "UNAVAILABLE" {
                return .overloaded(retryAfter: nil, statusCode: 503, rawBody: raw)
            }
            if WireErrorClassifier.isContextLengthMessage(message) {
                return .contextLengthExceeded(message: message)
            }
            return .httpError(statusCode: code ?? 500, rawBody: message.isEmpty ? raw : message)
        }

        func handleJSON(_ json: JSONValue) async throws {
            sawEvent = true
            if let err = json["error"], !err.isNull {
                throw classifyStreamError(err, raw: json.compactString)
            }

            if let u = json["usageMetadata"], u.object != nil {
                let promptTokens = u["promptTokenCount"]?.int ?? 0
                let candidatesTokens = u["candidatesTokenCount"]?.int ?? 0
                let thoughtsTokens = u["thoughtsTokenCount"]?.int ?? 0
                let cachedTokens = u["cachedContentTokenCount"]?.int ?? 0
                let outputTokens = candidatesTokens + thoughtsTokens
                if promptTokens > 0 || outputTokens > 0 || cachedTokens > 0 {
                    latestUsage = WireUsage(
                        inputTokens: promptTokens,
                        outputTokens: outputTokens,
                        cachedInputTokens: cachedTokens
                    )
                }
            }

            if let candidate = json["candidates"]?.array?.first {
                if let reason = candidate["finishReason"]?.string, !reason.isEmpty {
                    stopReason = reason
                }
                for part in candidate["content"]?["parts"]?.array ?? [] {
                    let isThought = part["thought"]?.bool == true
                    if isThought {
                        if let text = part["text"]?.string, !text.isEmpty {
                            await coalescer.appendThinking(text)
                        }
                        if let signature = part["thoughtSignature"]?.string, !signature.isEmpty {
                            await coalescer.emit(.signatureDelta(signature))
                        }
                    } else {
                        if let signature = part["thoughtSignature"]?.string, !signature.isEmpty {
                            await coalescer.emit(.signatureDelta(signature))
                        }
                        if let text = part["text"]?.string, !text.isEmpty {
                            await coalescer.appendText(text)
                        }
                        if let call = part["functionCall"], call.object != nil {
                            let name = call["name"]?.string?.trimmed ?? ""
                            guard !name.isEmpty else { continue }
                            toolCallCounter += 1
                            let callID = call["id"]?.string?.trimmed.nilIfEmpty
                                ?? "call_\(toolCallCounter)_\(UUID().uuidString.prefix(8))"
                            let argsJSON: String
                            if let args = call["args"], case .object = args {
                                argsJSON = args.compactString
                            } else if let argsString = call["args"]?.string?.trimmed,
                                      !argsString.isEmpty,
                                      JSONValue.parse(argsString)?.object != nil {
                                argsJSON = argsString
                            } else {
                                argsJSON = "{}"
                            }
                            completedTools.append(WirePendingToolCall(
                                id: callID,
                                name: name,
                                argumentsJSON: argsJSON
                            ))
                        }
                    }
                }
            } else if stopReason == nil,
                      let blockReason = json["promptFeedback"]?["blockReason"]?.string,
                      !blockReason.isEmpty {
                stopReason = blockReason
            }
        }

        func emitFinalState() async {
            for call in completedTools {
                await coalescer.emit(.toolCallCompleted(call))
            }
            if let latestUsage {
                await coalescer.emit(.usage(latestUsage))
            }
            await coalescer.emit(.completed(stopReason: stopReason))
        }

        var pending = ""

        func dispatchPendingIfComplete() async throws {
            guard !pending.isEmpty else { return }
            let payload = pending
            pending = ""
            guard let json = JSONValue.parse(payload) else {
                pending = payload
                return
            }
            try await handleJSON(json)
        }

        func handleLine(_ line: Data) async throws -> Bool {
            if Task.isCancelled { throw CancellationError() }
            var line = line
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            let trimmed = String(decoding: line, as: UTF8.self).trimmed
            if trimmed.isEmpty {
                try await dispatchPendingIfComplete()
                pending = ""
                return true
            }
            guard trimmed.hasPrefix("data:") else { return true }
            let data = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" {
                pending = ""
                return false
            }
            if let json = JSONValue.parse(data) {
                pending = ""
                try await handleJSON(json)
                return true
            }
            if pending.isEmpty {
                pending = data.utf8.count <= 16 * 1024 * 1024 ? data : ""
                return true
            }
            var combined = pending
            pending = ""
            combined += "\n"
            combined += data
            if let json = JSONValue.parse(combined) {
                try await handleJSON(json)
                return true
            }
            pending = combined.utf8.count <= 16 * 1024 * 1024 ? combined : ""
            return true
        }

        do {
            var framer = SSEByteFramer(byteLimit: 16 * 1024 * 1024, newlineMode: .lf)
            for try await chunk in chunks {
                if Task.isCancelled { throw CancellationError() }
                for frame in try framer.append(chunk) {
                    guard case .line(let line) = frame else { continue }
                    guard try await handleLine(line.content) else {
                        await emitFinalState()
                        await coalescer.finish()
                        return
                    }
                }
            }
            if let line = try framer.finish() {
                _ = try await handleLine(line.content)
            }
            try await dispatchPendingIfComplete()
            guard pending.trimmed.isEmpty else {
                throw WireError.httpError(
                    statusCode: 200,
                    rawBody: "The Gemini event stream ended with incomplete JSON data."
                )
            }
            guard sawEvent else {
                throw WireError.httpError(
                    statusCode: 200,
                    rawBody: "The Gemini response stream ended without any events."
                )
            }
            await emitFinalState()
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

    static func buildGenerateContentRequest(_ request: WireRequest) throws -> URLRequest {
        let url = try generateContentURL(from: request.baseURL, modelID: request.model.id)
        var urlRequest = URLRequest(url: url, timeoutInterval: 300)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        WireURL.applyStandardHeaders(
            to: &urlRequest,
            baseURL: request.baseURL,
            sessionID: request.sessionID,
            compat: request.compat
        )
        applyAPIKeyAndExtraHeaders(
            baseURL: request.baseURL,
            apiKey: request.apiKey,
            compat: request.compat,
            to: &urlRequest
        )

        let payload = buildPayload(request)
        urlRequest.httpBody = JSONValue.object(payload).data()
        return urlRequest
    }

    static func buildPayload(_ request: WireRequest) -> [String: JSONValue] {
        var payload: [String: JSONValue] = [:]

        if !request.systemPrompt.trimmed.isEmpty {
            payload["systemInstruction"] = [
                "parts": [
                    ["text": .string(request.systemPrompt)],
                ],
            ]
        }

        let wireContents = buildWireContents(from: request.messages, modelID: request.model.id)
        payload["contents"] = .array(wireContents.map { entry in
            [
                "role": .string(entry.role),
                "parts": .array(entry.parts),
            ]
        })

        if !request.tools.isEmpty {
            let declarations: [JSONValue] = request.tools.map { tool in
                [
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": sanitizeSchema(tool.inputSchema),
                ]
            }
            payload["tools"] = [
                [
                    "functionDeclarations": .array(declarations),
                ],
            ]
        }

        var generationConfig: [String: JSONValue] = [:]
        if request.compat.maxTokensField != .omit,
           let maxTokens = WireHelpers.optionalPositiveInt(request.model.maxOutputTokens)
        {
            generationConfig["maxOutputTokens"] = .int(maxTokens)
        }
        if request.compat.thinkingFormat == .openAIReasoningEffort,
           let thinking = Self.thinkingConfig(for: request.effort, modelID: request.model.id)
        {
            generationConfig["thinkingConfig"] = thinking
        }
        if !generationConfig.isEmpty {
            payload["generationConfig"] = .object(generationConfig)
        }

        return payload
    }

    static func thinkingConfig(for effort: String?, modelID: String) -> JSONValue? {
        guard let normalizedEffort = effort?.trimmed.lowercased(), !normalizedEffort.isEmpty else {
            return nil
        }
        var normalizedModel = modelID.trimmed.lowercased()
        if let slash = normalizedModel.lastIndex(of: "/") {
            normalizedModel = String(normalizedModel[normalizedModel.index(after: slash)...])
        }

        let gemini3PlusMarkers = ["gemini-3", "gemini-4", "hy4", "hy-4", "argon", "hydrogen", "carbon", "neon"]
        if gemini3PlusMarkers.contains(where: { normalizedModel.contains($0) }) {
            if normalizedEffort == "off" || normalizedEffort == "none" {
                return nil
            }
            let supportsXHigh = normalizedModel.contains("gemini-4-neon") || normalizedModel.contains("gemini-4-hydrogen")
            let level: String
            switch normalizedEffort {
            case "minimal", "low":
                level = "LOW"
            case "medium":
                level = "MEDIUM"
            case "high":
                level = "HIGH"
            case "xhigh", "extra-high", "max":
                level = supportsXHigh ? "XHIGH" : "HIGH"
            default:
                return nil
            }
            return [
                "thinkingLevel": .string(level),
                "includeThoughts": true,
            ]
        }

        if normalizedModel.contains("gemini-2.5")
            || normalizedModel.contains("gemini-2-5")
            || normalizedModel.contains("thinking")
        {
            if normalizedEffort == "off" || normalizedEffort == "none" {
                return (normalizedModel.contains("flash") || normalizedModel.contains("lite"))
                    ? ["thinkingBudget": .int(0)]
                    : nil
            }
            let budget: Int
            switch normalizedEffort {
            case "minimal":
                budget = 1_024
            case "low":
                budget = 2_048
            case "medium":
                budget = 8_192
            case "high":
                budget = 16_384
            case "xhigh", "extra-high", "max":
                budget = 24_576
            default:
                return nil
            }
            return [
                "thinkingBudget": .int(budget),
                "includeThoughts": true,
            ]
        }

        return nil
    }

    private static let unsupportedSchemaKeys: Set<String> = [
        "$schema",
        "$defs",
        "definitions",
        "$ref",
        "additionalProperties",
        "const",
        "default",
        "patternProperties",
    ]

    private static let maxSchemaRefDepth = 16

    static func sanitizeSchema(_ value: JSONValue) -> JSONValue {
        sanitizeSchema(value, root: value, visitedRefs: [], refDepth: 0)
    }

    private static func sanitizeSchema(
        _ value: JSONValue,
        root: JSONValue,
        visitedRefs: Set<String>,
        refDepth: Int
    ) -> JSONValue {
        switch value {
        case .object(let dictionary):
            var hadUnresolvedRef = false
            if let ref = dictionary["$ref"]?.string {
                if refDepth < maxSchemaRefDepth,
                   !visitedRefs.contains(ref),
                   case .object(let resolved) = resolveJSONPointer(ref, in: root) {
                    var merged = resolved
                    for (key, nested) in dictionary where key != "$ref" {
                        merged[key] = nested
                    }
                    var nextVisited = visitedRefs
                    nextVisited.insert(ref)
                    return sanitizeSchema(
                        .object(merged),
                        root: root,
                        visitedRefs: nextVisited,
                        refDepth: refDepth + 1
                    )
                }
                hadUnresolvedRef = true
            }

            var result: [String: JSONValue] = [:]
            result.reserveCapacity(dictionary.count)
            for (key, nested) in dictionary {
                if unsupportedSchemaKeys.contains(key) {
                    continue
                }
                if key == "properties", case .object(let properties) = nested {
                    var sanitizedProperties: [String: JSONValue] = [:]
                    sanitizedProperties.reserveCapacity(properties.count)
                    for (propName, propSchema) in properties {
                        sanitizedProperties[propName] = sanitizeSchema(
                            propSchema,
                            root: root,
                            visitedRefs: visitedRefs,
                            refDepth: refDepth
                        )
                    }
                    result[key] = .object(sanitizedProperties)
                } else {
                    result[key] = sanitizeSchema(
                        nested,
                        root: root,
                        visitedRefs: visitedRefs,
                        refDepth: refDepth
                    )
                }
            }

            if let constValue = dictionary["const"] {
                applyConstConstraint(constValue, to: &result)
            }

            if hadUnresolvedRef,
               result["type"] == nil,
               result["anyOf"] == nil,
               result["oneOf"] == nil,
               result["allOf"] == nil {
                result["type"] = .string("object")
            }

            return .object(result)
        case .array(let items):
            return .array(items.map {
                sanitizeSchema($0, root: root, visitedRefs: visitedRefs, refDepth: refDepth)
            })
        default:
            return value
        }
    }

    private static func resolveJSONPointer(_ ref: String, in root: JSONValue) -> JSONValue? {
        guard ref == "#" || ref.hasPrefix("#/") else { return nil }
        if ref == "#" { return root }
        let rawSegments = ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
        var current = root
        for rawSegment in rawSegments {
            let percentDecoded = String(rawSegment).removingPercentEncoding ?? String(rawSegment)
            let segment = percentDecoded
                .replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            switch current {
            case .object(let dict):
                guard let next = dict[segment] else { return nil }
                current = next
            case .array(let array):
                guard let index = Int(segment), array.indices.contains(index) else { return nil }
                current = array[index]
            default:
                return nil
            }
        }
        return current
    }

    private static func appendConstraintDescription(_ note: String, to result: inout [String: JSONValue]) {
        if let existing = result["description"]?.string?.trimmed, !existing.isEmpty {
            result["description"] = .string("\(existing) (\(note))")
        } else {
            result["description"] = .string(note)
        }
    }

    private static func applyConstConstraint(_ constValue: JSONValue, to result: inout [String: JSONValue]) {
        switch constValue {
        case .string(let value):
            result["type"] = .string("string")
            result["enum"] = .array([.string(value)])
        case .int(let value):
            if result["type"] == nil {
                result["type"] = .string("integer")
            }
            result["minimum"] = .int(value)
            result["maximum"] = .int(value)
        case .double(let value):
            if result["type"] == nil {
                result["type"] = .string("number")
            }
            result["minimum"] = .double(value)
            result["maximum"] = .double(value)
        case .bool(let value):
            if result["type"] == nil {
                result["type"] = .string("boolean")
            }
            appendConstraintDescription("Must be \(value ? "true" : "false").", to: &result)
        case .null:
            if result["type"] == nil {
                result["type"] = .string("string")
            }
            result["nullable"] = .bool(true)
            appendConstraintDescription("Must be null.", to: &result)
        case .array:
            if result["type"] == nil {
                result["type"] = .string("array")
            }
            appendConstraintDescription("Must equal \(constValue.compactString).", to: &result)
        case .object:
            if result["type"] == nil {
                result["type"] = .string("object")
            }
            appendConstraintDescription("Must equal \(constValue.compactString).", to: &result)
        }
    }

    // MARK: - Private Helpers

    private static let fallbackThoughtSignature = "skip_thought_signature_validator"

    private struct WireContent {
        var role: String
        var parts: [JSONValue]
    }

    private static func normalizedModelID(_ modelID: String) -> String {
        var normalized = modelID.trimmed.lowercased()
        if normalized.hasPrefix("models/") {
            normalized = String(normalized.dropFirst("models/".count))
        }
        return normalized
    }

    private static func isGemini3Or4Model(_ modelID: String) -> Bool {
        let lower = normalizedModelID(modelID)
        return lower.contains("gemini-3") || lower.contains("gemini-4")
    }

    private static func buildWireContents(from messages: [AgentMessage], modelID: String) -> [WireContent] {
        var result: [WireContent] = []
        result.reserveCapacity(messages.count)
        let requiresFunctionCallSignature = isGemini3Or4Model(modelID)

        for message in messages {
            let wireRole = message.role == .assistant ? "model" : "user"
            let parts = serializeParts(
                message.blocks,
                isAssistant: message.role == .assistant,
                requiresFunctionCallSignature: requiresFunctionCallSignature
            )
            guard !parts.isEmpty else { continue }

            if var last = result.last, last.role == wireRole {
                last.parts.append(contentsOf: parts)
                result[result.count - 1] = last
            } else {
                result.append(WireContent(role: wireRole, parts: parts))
            }
        }
        return result
    }

    private static func serializeParts(
        _ blocks: [AgentContentBlock],
        isAssistant: Bool,
        requiresFunctionCallSignature: Bool
    ) -> [JSONValue] {
        var parts: [JSONValue] = []
        parts.reserveCapacity(blocks.count)

        let capturedSignature: String? = blocks.compactMap { block -> String? in
            guard case .thinking(_, let signature, _) = block,
                  let trimmed = signature?.trimmed,
                  !trimmed.isEmpty else { return nil }
            return trimmed
        }.first
        let functionCallSignature: String? = (isAssistant && requiresFunctionCallSignature)
            ? (capturedSignature ?? fallbackThoughtSignature)
            : nil
        var attachedFunctionCallSignature = false

        for block in blocks {
            switch block {
            case .text(let text):
                guard !text.isEmpty else { continue }
                parts.append(["text": .string(text)])

            case .thinking(let text, let signature, _):
                guard let signature, !signature.isEmpty else { continue }
                var thoughtPart: [String: JSONValue] = [
                    "thought": true,
                    "thoughtSignature": .string(signature),
                ]
                if !text.isEmpty {
                    thoughtPart["text"] = .string(text)
                }
                parts.append(.object(thoughtPart))

            case .image(let mimeType, let base64, _):
                parts.append([
                    "inlineData": [
                        "mimeType": .string(mimeType),
                        "data": .string(base64),
                    ],
                ])

            case .video(let mimeType, let fileURI, let name):
                if let fileURI, !fileURI.isEmpty {
                    parts.append([
                        "fileData": [
                            "mimeType": .string(mimeType),
                            "fileUri": .string(fileURI),
                        ],
                    ])
                } else {
                    parts.append(["text": .string("[Attached video: \(name)]")])
                }

            case .toolCall(let id, let name, let argumentsJSON):
                let argsObject: JSONValue
                if let parsed = JSONValue.parse(argumentsJSON), case .object = parsed {
                    argsObject = parsed
                } else {
                    argsObject = .object([:])
                }
                var callObject: [String: JSONValue] = [
                    "name": .string(name),
                    "args": argsObject,
                ]
                if !id.isEmpty {
                    callObject["id"] = .string(id)
                }
                var part: [String: JSONValue] = ["functionCall": .object(callObject)]
                if !attachedFunctionCallSignature, let signature = functionCallSignature {
                    part["thoughtSignature"] = .string(signature)
                    attachedFunctionCallSignature = true
                }
                parts.append(.object(part))

            case .toolResult(let callID, let name, let output, let isError):
                var responseObject: [String: JSONValue] = [
                    "name": .string(name),
                    "response": [
                        "output": .string(output),
                        "is_error": .bool(isError),
                    ],
                ]
                if !callID.isEmpty {
                    responseObject["id"] = .string(callID)
                }
                parts.append(["functionResponse": .object(responseObject)])
            }
        }
        return parts
    }

    private static func applyAPIKeyAndExtraHeaders(
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        to request: inout URLRequest
    ) {
        let trimmedKey = apiKey.trimmed
        if !trimmedKey.isEmpty {
            if compat.useBearerAuth || WireURL.isOpenCodeHost(baseURL) {
                if !WireURL.hasHeader("Authorization", in: compat.extraHeaders) {
                    request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
                }
            } else if !WireURL.hasHeader("x-goog-api-key", in: compat.extraHeaders) {
                request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
            }
        }
        WireURL.applyExtraHeaders(compat.extraHeaders, to: &request)
    }
}
