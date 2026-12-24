import Foundation

/// A Tivano Code session: one session of the shared Tivano Code runtime
/// (`TivanoCodeRuntimeHost`), which runs Pi's agent loop, tools and provider wire formats
/// with the thread's BYOK endpoint (wire protocol v1, `docs/architecture/tivano-code-runtime.md`).
///
/// The runtime speaks Pi's RPC events and asks through the same `tivano-gate` select, so
/// tool rows, approvals, usage and the `agent_*` turn handling are `PiSession`'s. This class
/// adds the runtime's session commands (`open_session`, `set_gate`, `set_model`,
/// `set_thinking_level`), the BYOK model and key, MCP calls answered from `MCPHub`, native
/// Gemini video, and token spend.
///
/// Session ids start with `pi-`. An id without the prefix was stored by the engine Tivano Code
/// had before 3.5, whose history the runtime cannot open: such a thread starts a new session
/// seeded with its earlier exchanges (`SessionConfiguration.transcript`).
@MainActor
final class TivanoCodeSession: PiSession {
    private static let tivanoCodeConfig = Config(
        displayName: "Tivano Code",
        approveValue: "Allow",
        approveAlwaysValue: "Allow for session",
        confirmYesLabel: { String(localized: "Yes") },
        confirmNoLabel: { String(localized: "No") },
        missingSessionError: { String(localized: "Tivano Code no longer has this conversation; starting a new one.") },
        startFailureError: { String(format: String(localized: "Tivano Code could not start: %@"), $0) },
        busyTurnError: { String(localized: "Tivano Code is still on the last turn.") },
        extensionErrorFallback: { String(localized: "Tivano Code reported an extension error.") },
        notificationFallback: { String(localized: "Tivano Code sent a notification.") },
        exitedError: { String(format: String(localized: "Tivano Code exited with status %d%@"), $0, $1) }
    )

    /// Request ids unique across every session the runtime hosts (one connection).
    private static var requestSequence = 0

    nonisolated static let sessionIDPrefix = "pi-"

    /// Where sessions keep their conversations (Pi's own JSONL format).
    nonisolated static var sessionsDirectory: URL {
        TivanoCodeRuntimeHost.storageDirectory.appendingPathComponent("pi-sessions", isDirectory: true)
    }

    nonisolated static func sessionFile(for id: String) -> URL {
        sessionsDirectory.appendingPathComponent("\(id).jsonl")
    }

    /// A session id this engine made: `pi-` and the characters of a UUID, so it is also a safe file name.
    nonisolated static func isSessionID(_ id: String) -> Bool {
        guard id.hasPrefix(sessionIDPrefix), id.count > sessionIDPrefix.count else { return false }
        return id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" } && id.allSatisfy(\.isASCII)
    }

    /// Removes the conversation files of a deleted or rewound thread's sessions, and the
    /// history the engine before 3.5 kept for the thread (`sessions/<thread or session id>*.jsonl`).
    nonisolated static func deleteSessionFiles(threadIDs: Set<UUID>, sessionIDs: Set<String>) {
        let files = FileManager.default
        for id in sessionIDs where isSessionID(id) {
            try? files.removeItem(at: sessionFile(for: id))
        }
        let legacy = TivanoCodeRuntimeHost.storageDirectory.appendingPathComponent("sessions", isDirectory: true)
        guard let entries = try? files.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil) else { return }
        let owners = threadIDs.map { $0.uuidString.lowercased() }
        for url in entries where url.pathExtension == "jsonl" {
            let name = url.deletingPathExtension().lastPathComponent
            let lower = name.lowercased()
            if sessionIDs.contains(name) || owners.contains(where: { lower == $0 || lower.hasPrefix($0 + "-") || lower.hasPrefix($0 + "_") }) {
                try? files.removeItem(at: url)
            }
        }
    }

    /// This session's id in the runtime and the thread's resume id.
    private let runtimeSessionID: String
    /// The `pi-` session this one resumes (or forks from), when it does.
    private let resumedSessionID: String?
    private var activeModel: (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef)?
    private var activeAPIKey = ""
    private var mcpCalls: [String: Task<Void, Never>] = [:]
    /// The running turn's videos on Gemini's Files API, removed there when the turn ends.
    private var turnVideos: [GeminiUploadedFile] = []
    private var removeVideos: (() -> Void)?
    private var videoUpload: Task<[GeminiUploadedFile], Error>?
    /// The runtime's model talks to Gemini's own API (a turn with videos), not to the
    /// endpoint's configured protocol.
    private var usesGeminiAPI = false
    /// Tool calls handled outside timeline tool rows (`todo` checklist updates and `ask_user` prompts).
    private var hiddenToolCalls: [String: String] = [:]

    override init(configuration: SessionConfiguration) {
        let resumeID = configuration.resumeID?.trimmed.nilIfEmpty
        let resumed = resumeID.flatMap { $0.hasPrefix(Self.sessionIDPrefix) ? $0 : nil }
        resumedSessionID = resumed
        if let resumed, !configuration.forkSession {
            runtimeSessionID = resumed
        } else {
            runtimeSessionID = Self.sessionIDPrefix + UUID().uuidString.lowercased()
        }
        var configuration = configuration
        configuration.executable = TivanoCodeRuntimeHost.executableURL
        super.init(config: Self.tivanoCodeConfig, configuration: configuration)
        sessionID = runtimeSessionID
    }

    /// The session's file, nil for an ephemeral session (kept in the runtime's memory only).
    private var sessionFileURL: URL? {
        configuration.isEphemeral ? nil : Self.sessionFile(for: runtimeSessionID)
    }

    // MARK: - Lifecycle Hooks

    override func start() async throws -> String {
        // PiRPCSession's own answer to a missing executable is "not installed".
        guard TivanoCodeRuntimeHost.isAvailable else {
            throw ProviderError.failed(AppText.localized("The Tivano Code runtime is missing from this copy of Tivano."))
        }
        return try await super.start()
    }

    override func validateStart() throws {
        let resolved = try resolveModel(preferred: configuration.model)
        let apiKey = resolveAPIKey(for: resolved.endpoint)
        try validateCredentials(for: resolved.endpoint, apiKey: apiKey)
        activeModel = resolved
        activeAPIKey = apiKey
    }

    override func validateResumeID() throws {
        guard let resumedSessionID else { return }
        guard !configuration.isEphemeral, Self.isSessionID(resumedSessionID),
              FileManager.default.fileExists(atPath: Self.sessionFile(for: resumedSessionID).path) else {
            throw ProviderError.failed(config.missingSessionError())
        }
    }

    override func prepareLaunch() throws -> (arguments: [String], environment: [String: String]) {
        if !configuration.isEphemeral {
            try FileManager.default.createDirectory(at: Self.sessionsDirectory, withIntermediateDirectories: true)
            // A fork starts from a copy of the source conversation under the new id.
            if configuration.forkSession, let source = resumedSessionID, source != runtimeSessionID {
                let target = Self.sessionFile(for: runtimeSessionID)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.copyItem(at: Self.sessionFile(for: source), to: target)
                }
            }
        }
        return ([], configuration.environment)
    }

    override func openChannel(launch: (arguments: [String], environment: [String: String])) async throws -> any RPCChannel {
        let channel: TivanoCodeRuntimeChannel
        do {
            channel = try await TivanoCodeRuntimeHost.shared.openChannel(sessionID: runtimeSessionID, environment: launch.environment)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProviderError.failed(config.startFailureError(error.localizedDescription))
        }
        // Stopped while the runtime launched: the channel is not kept.
        guard !stopped, !Task.isCancelled else {
            channel.terminate()
            throw CancellationError()
        }
        return channel
    }

    override func completeStartup(process: any RPCChannel) async throws {
        guard let activeModel else { throw ProviderError.notInstalled(.tivanoCode) }
        let isCoordinator = configuration.coordinator != nil
        let mcpTools = isCoordinator ? WorkspaceToolCatalog.runtimeToolsList : await loadMCPTools()
        guard !stopped, !Task.isCancelled else {
            stop()
            throw CancellationError()
        }

        var fields: [String: JSONValue] = [
            "type": .string("open_session"),
            "cwd": .string(workingDirectory),
            "sessionFile": .optional(sessionFileURL?.path),
            "model": TivanoCodePiModels.modelConfig(endpoint: activeModel.endpoint, spec: activeModel.spec, sessionID: runtimeSessionID),
            "apiKey": activeAPIKey.isEmpty ? .null : .string(activeAPIKey),
            "thinkingLevel": .optional(TivanoCodePiModels.thinkingLevel(
                forEffort: effort?.trimmed.nilIfEmpty ?? activeModel.spec.defaultEffort, spec: activeModel.spec
            )),
            "gate": gate(finalReport: false),
            "mcpTools": .array(mcpTools),
            "hydra": isCoordinator ? .null : (configuration.isHydraHead ? Self.hydraBudget : .null),
            "additionalDirectories": .array(configuration.additionalDirectories.map(JSONValue.string)),
            "readOnlyFiles": .array(configuration.readOnlyFiles.map(JSONValue.string)),
            "deniesShell": .bool(isCoordinator || configuration.deniesShell),
        ]
        if isCoordinator {
            fields["coordinator"] = .bool(true)
        }
        // The thread's earlier exchanges, for a session that starts without its own history
        // (the thread switched to Tivano Code mid-conversation, or was last used before 3.5);
        // a resumed one has its file.
        let seeds: [JSONValue] = resumedSessionID != nil ? [] : configuration.transcript.map { message -> JSONValue in
            [
                "role": .string(message.role == .user ? "user" : "assistant"),
                "text": .string(message.text),
            ]
        }
        fields["seedMessages"] = .array(seeds)

        let response = await request(fields, timeout: .seconds(60))
        guard !stopped, !Task.isCancelled else {
            stop()
            throw CancellationError()
        }
        guard response["success"]?.bool == true else {
            let reason = response["error"]?.string ?? String(localized: "The Tivano Code runtime did not open the session.")
            stop()
            throw ProviderError.failed(config.startFailureError(reason))
        }
        applyRuntimeState(response["data"] ?? .null)
        onEvent?(.sessionReady(sessionID: runtimeSessionID))
    }

    override func prepareTurn(_ input: TurnInput, preparation: UUID, process: any RPCChannel) async throws -> Bool {
        runtimeMode = input.runtimeMode
        interactionMode = input.interactionMode
        // The gate decides every tool call of the turn, so the turn does not start on a stale one.
        let gateResponse = await request(["type": .string("set_gate"), "gate": gate(finalReport: input.isFinalReport)])
        guard continuePreparation(preparation) else { return false }
        guard gateResponse["success"]?.bool == true else {
            throw ProviderError.failed(gateResponse["error"]?.string ?? String(localized: "Tivano Code could not apply the permission mode."))
        }

        var wantedEffort = input.effort?.trimmed.nilIfEmpty
        let wantedModel = input.model?.trimmed.nilIfEmpty ?? model
        let needsGeminiAPI = !input.videos.isEmpty
        if wantedModel != model || needsGeminiAPI || usesGeminiAPI {
            let resolved = try resolveModel(preferred: wantedModel)
            let apiKey = resolveAPIKey(for: resolved.endpoint)
            try validateCredentials(for: resolved.endpoint, apiKey: apiKey)
            if needsGeminiAPI {
                guard try await uploadVideos(input.videos, endpoint: resolved.endpoint, spec: resolved.spec, apiKey: apiKey) else { return false }
                guard continuePreparation(preparation) else { return false }
            }
            let level = TivanoCodePiModels.thinkingLevel(
                forEffort: wantedEffort ?? effort?.trimmed.nilIfEmpty ?? resolved.spec.defaultEffort, spec: resolved.spec
            )
            let response = await request([
                "type": .string("set_model"),
                "model": needsGeminiAPI
                    ? try TivanoCodePiModels.geminiModelConfig(endpoint: resolved.endpoint, spec: resolved.spec)
                    : TivanoCodePiModels.modelConfig(endpoint: resolved.endpoint, spec: resolved.spec, sessionID: runtimeSessionID),
                "apiKey": apiKey.isEmpty ? .null : .string(apiKey),
                "thinkingLevel": .optional(level),
            ])
            guard continuePreparation(preparation) else { return false }
            guard response["success"]?.bool == true else {
                if let reason = response["error"]?.string, !reason.isEmpty {
                    throw ProviderError.failed(String(format: String(localized: "Tivano Code could not switch to %@: %@"), resolved.spec.name, reason))
                }
                throw ProviderError.failed(String(format: String(localized: "Tivano Code could not switch to %@."), resolved.spec.name))
            }
            activeModel = resolved
            activeAPIKey = apiKey
            model = wantedModel
            usesGeminiAPI = needsGeminiAPI
            applyRuntimeState(response["data"] ?? .null)
            if level != nil, let applied = wantedEffort {
                effort = applied
                wantedEffort = nil
            }
        }
        if let wanted = wantedEffort, wanted != effort, let spec = activeModel?.spec,
           let level = TivanoCodePiModels.thinkingLevel(forEffort: wanted, spec: spec) {
            let response = await request(["type": .string("set_thinking_level"), "level": .string(level)])
            guard continuePreparation(preparation) else { return false }
            guard response["success"]?.bool == true else {
                throw ProviderError.failed(response["error"]?.string ?? String(localized: "Tivano Code could not change its thinking level."))
            }
            effort = wanted
        }
        return true
    }

    override func makePromptFields(for input: TurnInput, turnNumber: Int) -> (fields: [String: JSONValue], promptID: String?) {
        var prompt = super.makePromptFields(for: input, turnNumber: turnNumber)
        if activeModel?.spec.supportsVision != true {
            let images = Array(input.images.filter(\.isImage).prefix(8))
            if !images.isEmpty {
                let message = prompt.fields["message"]?.string ?? input.text
                let names = images.map(\.name).joined(separator: ", ")
                prompt.fields["message"] = .string(message + "\n\n[Attached images (model cannot see them): \(names)]")
            }
        }
        // With an id the runtime's refusal (a prompt while one is running) comes back to
        // `handleUnmatchedResponse` and fails the turn instead of leaving it open.
        prompt.fields["id"] = .string(nextRequestID())
        if !turnVideos.isEmpty {
            prompt.fields["videos"] = .array(turnVideos.map { video -> JSONValue in
                ["mimeType": .string(video.mimeType), "fileUri": .string(video.uri)]
            })
        }
        return prompt
    }

    override func promptImages(for input: TurnInput) -> [Attachment] {
        guard activeModel?.spec.supportsVision == true else { return [] }
        return Array(input.images.filter(\.isImage).prefix(8))
    }

    override func nextRequestID() -> String {
        Self.requestSequence += 1
        return "tc-\(Self.requestSequence)"
    }

    override func stop() {
        for task in mcpCalls.values { task.cancel() }
        mcpCalls.removeAll()
        hiddenToolCalls.removeAll()
        removeTurnVideos()
        super.stop()
    }

    override func willFinishTurn() {
        super.willFinishTurn()
        hiddenToolCalls.removeAll()
        removeTurnVideos()
    }

    override func willReportTurnError(_ error: String) {
        if UsageLimitSignal.matches(error) {
            onEvent?(.usageLimit(resetsAt: UsageLimitSignal.resetTime(in: error)))
        }
    }

    /// Rewinds Pi's session tree in place to right before the persisted user message `entryID`,
    /// keeping the same `pi-` session file and id.
    func rollback(to entryID: String) async throws -> String {
        guard isRunning else { throw ProviderError.notRunning }
        let trimmedID = entryID.trimmed
        guard !turnActive, !trimmedID.isEmpty else {
            throw ProviderError.failed(String(localized: "Tivano Code cannot rewind while busy or without a removed prompt."))
        }
        let branch = await request(["type": .string("branch"), "entryId": .string(trimmedID)])
        guard branch["success"]?.bool == true, branch["data"]?["cancelled"]?.bool != true else {
            throw ProviderError.failed(branch["error"]?.string ?? String(localized: "Tivano Code could not rewind the conversation. It was kept."))
        }
        if let state = branch["data"]?["state"] {
            applyRuntimeState(state)
        }
        onEvent?(.contextUsageCleared)
        return runtimeSessionID
    }

    /// Drops the conversation from the first of the removed prompts on by rewinding Pi's
    /// session tree in place, keeping the same `pi-` session file and id. Used when older
    /// turns predate persisted Pi entry IDs; `keptCount` bounds the lower index so kept turns
    /// are never removed, and `beforeEntryID` (when a later removed turn has a known Pi ID)
    /// bounds the upper index so earlier removed turns are never skipped.
    func rollback(removing prompts: [String], keptCount: Int? = nil, beforeEntryID: String? = nil) async throws -> String {
        guard isRunning else { throw ProviderError.notRunning }
        guard !turnActive, !prompts.isEmpty else {
            throw ProviderError.failed(String(localized: "Tivano Code cannot rewind while busy or without a removed prompt."))
        }
        let listing = await request(["type": .string("get_branch_messages")])
        guard listing["success"]?.bool == true else {
            throw ProviderError.failed(listing["error"]?.string ?? String(localized: "Tivano Code could not rewind the conversation. It was kept."))
        }
        let messages = ((listing["data"] ?? listing)["messages"]?.array ?? []).compactMap { entry -> (id: String, text: String)? in
            guard let id = entry["entryId"]?.string else { return nil }
            return (id, entry["text"]?.string ?? "")
        }
        let minStart = max(0, keptCount ?? 0)
        let maxStartExclusive: Int
        if let beforeEntryID = beforeEntryID?.trimmed.nilIfEmpty {
            guard let bound = messages.firstIndex(where: { $0.id == beforeEntryID }), bound > minStart else {
                throw ProviderError.failed(String(localized: "Tivano Code has no message matching the one to rewind to. The conversation was kept."))
            }
            maxStartExclusive = bound
        } else {
            maxStartExclusive = messages.count
        }
        let expected = messages.count - prompts.count
        guard expected >= minStart, messages.count > minStart else {
            throw ProviderError.failed(String(localized: "Tivano Code holds fewer messages than the conversation shows, so the point to rewind to is unclear. The conversation was kept."))
        }
        let trimmedPrompts = prompts.map(\.trimmed)
        func promptMatchRank(message: String, prompt: String) -> Int? {
            guard !prompt.isEmpty else { return 0 }
            let trimmedMessage = message.trimmed
            if trimmedMessage == prompt || trimmedMessage.contains(prompt) { return 2 }
            let probe = String(prompt.prefix(40))
            if prompt.count > 40, trimmedMessage.contains(probe) { return 1 }
            return nil
        }
        func evaluateCandidate(at start: Int) -> (fullSuffix: Bool, score: Int, distance: Int)? {
            guard start >= minStart, start < maxStartExclusive, messages.indices.contains(start), abs(start - expected) <= 3 else { return nil }
            guard let firstRank = promptMatchRank(message: messages[start].text, prompt: trimmedPrompts[0]) else {
                return nil
            }
            var totalScore = firstRank
            var fullSuffix = start + trimmedPrompts.count <= messages.count
            if fullSuffix {
                for offset in 1..<trimmedPrompts.count {
                    guard let rank = promptMatchRank(message: messages[start + offset].text, prompt: trimmedPrompts[offset]) else {
                        fullSuffix = false
                        break
                    }
                    totalScore += rank
                }
            }
            if !fullSuffix, trimmedPrompts.count > 1 {
                // Reject candidates where another prompt in the removed suffix contradicts this start.
                var searchFrom = start + 1
                for offset in 1..<trimmedPrompts.count {
                    let nextPrompt = trimmedPrompts[offset]
                    guard !nextPrompt.isEmpty else { continue }
                    if let matched = (searchFrom..<messages.count).first(where: { promptMatchRank(message: messages[$0].text, prompt: nextPrompt) != nil }) {
                        totalScore += promptMatchRank(message: messages[matched].text, prompt: nextPrompt) ?? 0
                        searchFrom = matched + 1
                    } else if start + offset < messages.count {
                        return nil
                    }
                }
            }
            return (fullSuffix, totalScore, abs(start - expected))
        }
        let candidates = messages.indices.compactMap { index -> (index: Int, fullSuffix: Bool, score: Int, distance: Int)? in
            guard let eval = evaluateCandidate(at: index) else { return nil }
            return (index, eval.fullSuffix, eval.score, eval.distance)
        }
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.fullSuffix != rhs.fullSuffix { return lhs.fullSuffix }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.distance < rhs.distance
        }
        let target: Int?
        if let best = ordered.first {
            let tied = ordered.dropFirst().first {
                $0.fullSuffix == best.fullSuffix && $0.score == best.score && $0.distance == best.distance
            }
            target = tied == nil ? best.index : nil
        } else {
            target = nil
        }
        guard let target else {
            throw ProviderError.failed(String(localized: "Tivano Code has no message matching the one to rewind to. The conversation was kept."))
        }
        let branch = await request(["type": .string("branch"), "entryId": .string(messages[target].id)])
        guard branch["success"]?.bool == true, branch["data"]?["cancelled"]?.bool != true else {
            throw ProviderError.failed(branch["error"]?.string ?? String(localized: "Tivano Code could not rewind the conversation. It was kept."))
        }
        if let state = branch["data"]?["state"] {
            applyRuntimeState(state)
        }
        onEvent?(.contextUsageCleared)
        return runtimeSessionID
    }

    // MARK: - Videos

    /// Uploads the turn's videos to the Gemini Files API, for the prompt to refer to; false when
    /// the session stopped meanwhile.
    private func uploadVideos(_ videos: [Attachment], endpoint: BYOKEndpoint, spec: ModelSpec, apiKey: String) async throws -> Bool {
        guard GeminiFiles.supportsNativeVideo(endpoint: endpoint, modelID: spec.id, supportsVision: spec.supportsVision) else {
            throw ProviderError.failed(String(
                format: AppText.localized("%@ (%@) does not support native video attachments."), endpoint.name, spec.name
            ))
        }
        removeTurnVideos()
        let compat = spec.compatOverride ?? endpoint.compat
        let upload = Task<[GeminiUploadedFile], Error> {
            var uploaded: [GeminiUploadedFile] = []
            do {
                for video in videos {
                    try Task.checkCancellation()
                    uploaded.append(try await GeminiFiles.uploadVideo(
                        at: video.url,
                        mimeType: video.mimeType.trimmed.nilIfEmpty ?? "video/mp4",
                        displayName: video.name,
                        baseURL: endpoint.baseURL,
                        apiKey: apiKey,
                        compat: compat
                    ))
                }
                try Task.checkCancellation()
                return uploaded
            } catch {
                GeminiFiles.deleteFiles(uploaded, baseURL: endpoint.baseURL, apiKey: apiKey, compat: compat)
                throw error
            }
        }
        videoUpload = upload
        do {
            let files = try await upload.value
            videoUpload = nil
            turnVideos = files
            removeVideos = { GeminiFiles.deleteFiles(files, baseURL: endpoint.baseURL, apiKey: apiKey, compat: compat) }
            guard !stopped else {
                removeTurnVideos()
                return false
            }
            return true
        } catch is CancellationError {
            videoUpload = nil
            return false
        } catch {
            videoUpload = nil
            throw ProviderError.failed(BYOKCatalog.friendlyError(endpoint: endpoint, error: error))
        }
    }

    private func removeTurnVideos() {
        videoUpload?.cancel()
        removeVideos?()
        removeVideos = nil
        turnVideos = []
    }

    // MARK: - Stream Hooks

    /// The event with its error put in Tivano's words for the endpoint: PiSession handles the
    /// event itself (retry, turn completion) and would show the provider's raw answer.
    private func withFriendlyError(_ message: JSONValue, key: String) -> JSONValue {
        guard var fields = message.object else { return message }
        let raw = message[key]?.string?.trimmed.nilIfEmpty
        fields[key] = .string(raw.map { raw in
            activeModel.map { BYOKCatalog.friendlyError(endpoint: $0.endpoint, runtimeError: raw) } ?? raw
        } ?? AppText.localized("Tivano Code reported an error."))
        return .object(fields)
    }

    override func handleUnmatchedResponse(id: String, message: JSONValue) {
        let failedPrompt = message["command"]?.string == "prompt" && message["success"]?.bool == false
        super.handleUnmatchedResponse(id: id, message: failedPrompt && message["message"]?.string == nil
            ? withFriendlyError(message, key: "error") : message)
    }

    override func handleProviderEvent(type: String, message: JSONValue) {
        switch type {
        case "auto_retry_start":
            let key = message["errorMessage"]?.string == nil ? "error" : "errorMessage"
            if message[key]?.string == nil {
                onEvent?(.notice(Notice(level: .warning, message: AppText.localized("Tivano Code is retrying."))))
            } else {
                super.handleProviderEvent(type: type, message: withFriendlyError(message, key: key))
            }
        case "auto_retry_end":
            super.handleProviderEvent(type: type, message: withFriendlyError(message, key: "finalError"))
        case "mcp_call":
            handleMCPCall(message)
        case "user_entry":
            if turnActive, let entryID = message["entryId"]?.string?.trimmed, !entryID.isEmpty {
                onEvent?(.turnStarted(providerTurnID: entryID))
            }
        case "runtime_error":
            onEvent?(.notice(Notice(level: .error, message: message["message"]?.string ?? String(localized: "The Tivano Code runtime reported an error."))))
        default:
            super.handleProviderEvent(type: type, message: message)
        }
    }

    /// Context usage is reported once per assistant message (below): a `.usage` per streamed
    /// delta redraws the context meter and drops the cached balance at token rate.
    override func reportUpdateUsage(message: JSONValue, event: JSONValue) {}

    override func isHiddenToolCall(_ id: String) -> Bool {
        hiddenToolCalls[id] != nil
    }

    override func willStartTool(id: String, name: String, args: JSONValue) -> Bool {
        if name == "todo" || (name == "ask_user" && configuration.coordinator == nil) {
            hiddenToolCalls[id] = name
            return false
        }
        return super.willStartTool(id: id, name: name, args: args)
    }

    override func consumeHiddenToolEnd(id: String, details: JSONValue, isError: Bool) -> Bool {
        guard let name = hiddenToolCalls.removeValue(forKey: id) else { return false }
        if name == "todo", !isError, let items = details["items"]?.array {
            let steps: [TodoStep] = items.compactMap { item in
                guard let text = item["text"]?.string?.trimmed, !text.isEmpty else { return nil }
                let status: TodoStep.Status = switch item["status"]?.string {
                case "in_progress", "active": .active
                case "done", "completed": .done
                default: .pending
                }
                return TodoStep(text: text, status: status)
            }
            onEvent?(.todos(steps))
        }
        return true
    }

    override func didFinishAssistantMessage(_ message: JSONValue) {
        super.didFinishAssistantMessage(message["stopReason"]?.string == "error"
            ? withFriendlyError(message, key: "errorMessage") : message)
        super.reportUpdateUsage(message: message, event: .null)
        let usage = message["usage"] ?? .null
        let input = usage["input"]?.int ?? 0
        let output = usage["output"]?.int ?? 0
        let cacheRead = usage["cacheRead"]?.int ?? 0
        let cacheWrite = usage["cacheWrite"]?.int ?? 0
        // Pi counts uncached input apart from cache reads and writes; Tivano's spend counts
        // every input token, with the cache reads as the cached part.
        let promptTokens = input.addingClamped(cacheRead).addingClamped(cacheWrite)
        let total = usage["totalTokens"]?.int ?? promptTokens.addingClamped(output)
        guard total > 0 || promptTokens > 0 || output > 0 else { return }
        onEvent?(.tokenSpend(TokenSpend(
            provider: .tivanoCode,
            totalTokens: total,
            inputTokens: promptTokens > 0 ? promptTokens : nil,
            outputTokens: output > 0 ? output : nil,
            cachedInputTokens: cacheRead > 0 ? cacheRead : nil,
            model: activeModel?.ref.rawValue
        )))
    }

    // MARK: - Runtime Session

    /// The gate the runtime's extension applies to every tool call.
    private func gate(finalReport: Bool) -> JSONValue {
        [
            "runtimeMode": .string(runtimeMode.rawValue),
            "interactionMode": .string(interactionMode.rawValue),
            "finalReport": .bool(finalReport),
            "systemPrompt": .string(systemPromptAddition),
        ]
    }

    /// What the runtime appends to Pi's system prompt: the lead's Hydra policy, the caller's instructions, and
    /// Tivano's writing guidance. Pi loads the project's AGENTS.md itself.
    private var systemPromptAddition: String {
        if let coordinator = configuration.coordinator {
            return [
                coordinator.prompt.trimmed,
                configuration.appendSystemPrompt?.trimmed,
                AntiSlopPolicy.instructions,
            ]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        }
        return [
            configuration.hydra.map(HydraPrompts.fallbackPolicy),
            configuration.appendSystemPrompt?.trimmed,
            AntiSlopPolicy.instructions,
        ]
        .compactMap { $0 }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    /// A Hydra head's budget.
    private static var hydraBudget: JSONValue {
        [
            "maxTools": .int(HydraBudget.maxTools),
            "maxSeconds": .int(Int(HydraBudget.maxSeconds)),
            "wrapUpTools": .int(HydraBudget.wrapUpTools),
            "wrapUpSeconds": .int(Int(HydraBudget.wrapUpSeconds)),
            "pacingTools": .int(HydraBudget.pacingTools),
            "finalNote": .string(HydraBudget.finalNote),
            "wrapUpNote": .string(HydraBudget.wrapUpNote),
            "pacingNote": .string(HydraBudget.pacingNote),
            "reportTrailer": .string(HydraBudget.v2ReportTrailer),
        ]
    }

    /// The runtime's State: the session's id stays the `pi-` one (not the file path, which
    /// `applySessionState` would take); only the context window is read.
    private func applyRuntimeState(_ state: JSONValue) {
        if let window = state["model"]?["contextWindow"]?.int, window > 0 {
            contextWindow = window
        } else {
            contextWindow = activeModel?.spec.contextWindow
        }
    }

    private func loadMCPTools() async -> [JSONValue] {
        guard configuration.attachesMCPServers else { return [] }
        do {
            return try await MCPHub.shared.tools().map { tool -> JSONValue in
                [
                    "name": .string(tool.callName),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema,
                ]
            }
        } catch {
            if !(error is CancellationError) {
                onEvent?(.notice(Notice(level: .warning, message: String(
                    format: String(localized: "Tivano Code started without MCP tools: %@"),
                    error.localizedDescription
                ))))
            }
            return []
        }
    }

    // MARK: - MCP

    /// Runs a tool call the runtime forwards and answers with `mcp_result`.
    private func handleMCPCall(_ message: JSONValue) {
        guard let id = message["id"]?.string else { return }
        let name = message["name"]?.string ?? ""
        let arguments = message["arguments"] ?? .object([:])
        let coordinatorWorkspaceID = configuration.coordinator?.workspaceID
        mcpCalls[id]?.cancel()
        mcpCalls[id] = Task { [weak self] in
            let content: [JSONValue]
            let isError: Bool
            if let workspaceID = coordinatorWorkspaceID {
                let reply = await WorkspaceToolServer.shared.call(workspaceID: workspaceID, name: name, arguments: arguments)
                if Task.isCancelled { return }
                content = [["type": .string("text"), "text": .string(reply.text)]]
                isError = reply.isError
            } else {
                do {
                    let result = try await MCPHub.shared.call(name, arguments: arguments)
                    var items: [JSONValue] = []
                    if !result.text.isEmpty || result.images.isEmpty {
                        items.append(["type": .string("text"), "text": .string(result.text)])
                    }
                    for image in result.images {
                        items.append(["type": .string("image"), "data": .string(image.base64), "mimeType": .string(image.mimeType)])
                    }
                    content = items
                    isError = result.isError
                } catch {
                    // Cancelled by `stop`: the session is gone, so is the call.
                    if Task.isCancelled { return }
                    let text = error is CancellationError
                        ? String(localized: "The MCP tool call was cancelled.")
                        : error.localizedDescription
                    content = [["type": .string("text"), "text": .string(text)]]
                    isError = true
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.mcpCalls[id] = nil
            self.process?.send([
                "type": .string("mcp_result"),
                "id": .string(id),
                "content": .array(content),
                "isError": .bool(isError),
            ], completion: nil)
        }
    }

    // MARK: - BYOK

    /// The endpoints the session may use: the configured ones, or the built-in defaults.
    private var activeEndpoints: [BYOKEndpoint] {
        configuration.byokEndpoints.isEmpty ? BYOKCatalog.defaultEndpoints() : configuration.byokEndpoints
    }

    /// The endpoint and model a BYOK reference names, or why it cannot be used.
    private func resolveModel(preferred: String?) throws -> (endpoint: BYOKEndpoint, spec: ModelSpec, ref: BYOKModelRef) {
        let candidates = activeEndpoints
        let resolver: (BYOKEndpoint) -> String = { [weak self] endpoint in
            self?.resolveAPIKey(for: endpoint) ?? ""
        }
        let catalog = configuration.modelCatalog
        if let raw = preferred?.trimmed.nilIfEmpty, let parsed = BYOKModelRef.parse(raw) {
            guard let resolved = BYOKCatalog.resolveModel(ref: raw, endpoints: candidates, catalog: catalog, keyResolver: resolver) else {
                if let disabled = candidates.first(where: { $0.id == parsed.endpointID && !$0.isEnabled }) {
                    throw ProviderError.failed(String(
                        format: AppText.localized("%@ is turned off in Settings › Provider management › Tivano Code. Turn it back on or choose another model."),
                        disabled.name
                    ))
                }
                throw ProviderError.failed(String(
                    format: AppText.localized("Endpoint “%@” is no longer configured in Settings › Provider management › Tivano Code. Choose another model."),
                    parsed.endpointID
                ))
            }
            return resolved
        }
        guard let resolved = BYOKCatalog.resolveModel(ref: preferred, endpoints: candidates, catalog: catalog, keyResolver: resolver) else {
            throw ProviderError.notInstalled(.tivanoCode)
        }
        return resolved
    }

    /// The endpoint's key: from Settings (Keychain) through the resolver, or its environment variable.
    private func resolveAPIKey(for endpoint: BYOKEndpoint) -> String {
        if endpoint.auth == .none { return "" }
        if let resolver = configuration.byokKeyResolver {
            return resolver(endpoint).trimmed
        }
        switch endpoint.auth {
        case .none, .keychain:
            return ""
        case .env(let variable):
            return (configuration.environment[variable] ?? LoginEnvironment.current[variable] ?? "").trimmed
        }
    }

    /// A key is required unless the endpoint takes none (a local Ollama).
    private func validateCredentials(for endpoint: BYOKEndpoint, apiKey: String) throws {
        guard endpoint.auth != .none else { return }
        guard !apiKey.trimmed.isEmpty else {
            throw ProviderError.failed(String(
                format: AppText.localized("%@ needs an API key. Add one in Settings › Provider management › Tivano Code."),
                endpoint.name
            ))
        }
    }
}
