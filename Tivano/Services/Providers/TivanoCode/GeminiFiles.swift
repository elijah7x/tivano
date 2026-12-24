import Foundation

/// A video uploaded to the Google Gemini Files API.
struct GeminiUploadedFile: Sendable, Hashable {
    var name: String
    var uri: String
    var mimeType: String
    var state: String?
}

/// Native Gemini video input: which endpoints and models take it, and the resumable Files API
/// upload that turns a local video into a `fileUri` the turn's request refers to. The turn itself
/// runs in the Tivano Code runtime on Gemini's own API (`TivanoCodePiModels.geminiModelConfig`).
enum GeminiFiles {
    struct APIRootComponents: Sendable, Hashable {
        var origin: String
        var pathPrefix: String
        var apiVersion: String
    }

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

    /// The base URL as Pi's Google client takes it: the API root with its version.
    nonisolated static func apiBaseURL(from baseURL: String) throws -> String {
        let root = try apiRootComponents(from: baseURL)
        return "\(root.origin)\(root.pathPrefix)/\(root.apiVersion)"
    }

    // MARK: - Files API

    static func uploadVideo(
        at fileURL: URL,
        mimeType: String,
        displayName: String,
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        session: URLSession = WireModelList.session,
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
            throw WireError.response(statusCode: startHTTP.statusCode, body: startData)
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
            throw WireError.response(statusCode: uploadHTTP.statusCode, body: uploadData)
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
                    await cleanupRemoteFileDetached()
                    throw WireError.response(statusCode: pollHTTP.statusCode, body: pollData)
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

    /// Removes a turn's videos in the background; they expire on their own if this fails.
    nonisolated static func deleteFiles(_ files: [GeminiUploadedFile], baseURL: String, apiKey: String, compat: WireCompat) {
        guard !files.isEmpty else { return }
        Task.detached(priority: .utility) {
            for file in files {
                await deleteFile(named: file.name, baseURL: baseURL, apiKey: apiKey, compat: compat)
            }
        }
    }

    static func deleteFile(
        named fileName: String,
        baseURL: String,
        apiKey: String,
        compat: WireCompat,
        session: URLSession = WireModelList.session
    ) async {
        guard let url = try? fileURL(from: baseURL, fileName: fileName) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "DELETE"
        applyAPIKeyAndExtraHeaders(baseURL: baseURL, apiKey: apiKey, compat: compat, to: &request)
        _ = try? await session.data(for: request)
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
