import Foundation
import OSLog

/// Drives `codex app-server` over JSON-RPC.
///
/// With Hydra on, the thread starts with `multi_agent` and `multi_agent_v2` switched off and
/// with developer instructions that carry the lead's delegation-block policy: every head is
/// a thread Tivano runs, never a child thread of this app-server.
@MainActor
final class CodexSession: ProviderSession {
    private static let log = Logger(subsystem: "dev.tivano.Tivano", category: "codex")
    /// Overrides for one-shot Codex runs that need no plugins, apps or telemetry. Without them every cold start downloads the remote plugin catalog (35–65 MB on Codex 0.165).
    nonisolated static let oneShotConfigArguments = ["-c", "features.plugins=false", "-c", "features.apps=false", "-c", "analytics.enabled=false", "-c", "otel.metrics_exporter=\"none\""]
    var onEvent: ((ProviderEvent) -> Void)?

    /// Whose transcript a notification belongs to.
    private enum Target {
        case lead
        case head(String)
    }

    private enum PendingRequest {
        case decision(RPCID, payloads: [String: JSONValue])
        case permissions(RPCID, requested: JSONValue)
        case question(RPCID)
    }

    private struct PolicySettings {
        var approvalPolicy: JSONValue
        var sandbox: JSONValue
        var sandboxPolicy: JSONValue
        var reviewer: JSONValue
    }

    private let configuration: SessionConfiguration
    private var connection: JSONRPCConnection?
    private let eventQueue = SessionEventQueue()
    /// Set while a failed `turn/start` drains the events queued before the failure: a close
    /// queued behind them is held, then queued again once the caller has the request's own
    /// error.
    private var holdsClose = false
    private var heldCloseTail: String?
    private var threadID: String?
    private var turnID: String?
    private var completionFallback: Task<Void, Never>?
    private var finalErrors: [String: String] = [:]
    private var lastAgentMessage: (id: String, text: String)?
    private var activeModel: String?
    private var pendingRequests: [String: PendingRequest] = [:]
    private var isStopping = false
    private var historyArchived = false
    private var historyDirectory: String
    private var archiveConfirmed = false
    private static let historySources: JSONValue = .array([
        "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
        "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown",
    ].map(JSONValue.string))
    /// Resolves the cumulative thread total into per-event spend for the ledger.
    private var spendTracker = TokenSpendTracker()
    /// The heads' threads, spawned under this one, with each one's running turn (for
    /// stopping it) and its own spend tracker.
    private var headThreads: Set<String> = []
    private var headTurns: [String: String] = [:]
    private var headSpend: [String: TokenSpendTracker] = [:]
    /// The model each head runs on, as its thread reported it, so its spend can
    /// name it. A head that never reported one leaves its spend with no model.
    private var headModels: [String: String] = [:]
    /// The lead's event sink, made once rather than once per notification.
    private lazy var leadSink: (ProviderEvent) -> Void = { [weak self] event in self?.onEvent?(event) }

    init(configuration: SessionConfiguration) {
        self.configuration = configuration
        historyArchived = configuration.codexHistoryArchived
        historyDirectory = configuration.codexHistoryDirectory ?? configuration.workingDirectory.path
    }

    isolated deinit {
        eventQueue.cancel()
    }

    var isRunning: Bool {
        guard let connection else { return false }
        return !connection.isClosed
    }

    private var workingDirectory: String { configuration.workingDirectory.path }

    // Realtime attaches to this chat's own app-server, independent of chat selection.
    var onVoiceNotification: ((String, JSONValue) -> Void)?
    var onVoiceClosed: (() -> Void)?
    var executableURL: URL? { configuration.executable }
    var voiceThreadID: String? { threadID }
    var voiceInstructions: String? {
        configuration.voiceContext.map { VoiceCatalog.orchestratorInstructions(context: $0) }
    }

    func voiceRequest(_ method: String, _ params: JSONValue = .null, seconds: Int = 30) async throws -> JSONValue {
        guard let connection, !connection.isClosed else { throw ProviderError.notRunning }
        return try await Self.deadlineRequest(connection, method, params, seconds: seconds)
    }

    func start() async throws -> String {
        guard let executable = configuration.executable else { throw ProviderError.notInstalled(configuration.provider) }
        var started = false
        defer {
            if !started {
                self.connection?.onNotification = nil
                self.connection?.onRequest = nil
                self.connection?.onClose = nil
                self.connection?.close()
                self.connection = nil
                eventQueue.cancel()
            }
        }
        let environment = configuration.coordinator != nil
            ? WorkspaceToolServer.mergingLoopbackNoProxy(configuration.environment)
            : configuration.environment
        let connection = try await Self.connect(
            executable: executable,
            directory: configuration.workingDirectory,
            environment: environment
        ) { [weak self] connection in
            connection.onNotification = { [weak self, weak connection] method, params in
                guard let self else { return }
                self.eventQueue.enqueue(hold: connection?.holdCurrentFrame()) { [weak self] in
                    await self?.handleNotification(method, params)
                }
            }
            connection.onRequest = { [weak self, weak connection] id, method, params in
                guard let self else { return }
                self.eventQueue.enqueue(hold: connection?.holdCurrentFrame()) { [weak self] in
                    self?.handleRequest(id, method, params)
                }
            }
            connection.onClose = { [weak self] tail in
                self?.eventQueue.enqueue { [weak self] in
                    self?.handleClose(tail)
                }
            }
        }
        self.connection = connection
        if configuration.coordinator == nil {
            await MCPStore.waitUntilReady()
        }
        let params = threadParameters

        if let resumeID = configuration.resumeID {
            if configuration.managesCodexHeadHistory, historyArchived {
                try await unarchiveIfNeeded(resumeID, connection: connection)
                historyArchived = false
            }
            var resume = params
            resume["threadId"] = .string(resumeID)
            resume["excludeTurns"] = true
            let result = try await requestThread(connection, "thread/resume", resume)
            guard let id = result["thread"]?["id"]?.string, id == resumeID else {
                throw ProviderError.failed(AppText.localized("Codex could not resume the original conversation."))
            }
            threadID = id
            historyDirectory = workingDirectory
            activeModel = result["model"]?.string
            started = true
            return id
        }
        let result = try await requestThread(connection, "thread/start", params)
        guard let id = result["thread"]?["id"]?.string else {
            throw ProviderError.failed(AppText.localized("Codex did not start a thread."))
        }
        threadID = id
        activeModel = result["model"]?.string
        started = true
        return id
    }

    private func requestThread(_ connection: JSONRPCConnection, _ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        do {
            return try await Self.deadlineRequest(connection, method, .object(params), seconds: 90, mutating: true)
        } catch let error as RPCError where configuration.coordinator == nil && (error.message.contains("failed to load configuration") || error.message.contains("invalid transport")) && params["config"]?["mcp_servers"] != nil {
            var retried = params
            if case .object(var config) = retried["config"] {
                config["mcp_servers"] = nil
                if config.isEmpty {
                    retried["config"] = nil
                } else {
                    retried["config"] = .object(config)
                }
            }
            let result = try await Self.deadlineRequest(connection, method, .object(retried), seconds: 90, mutating: true)
            onEvent?(.notice(Notice(level: .warning, message: AppText.localized("Codex refused the MCP server configuration, so this session runs without MCP servers. Check MCP in Settings."))))
            return result
        }
    }

    func send(_ input: TurnInput) async throws {
        guard let connection, !connection.isClosed, let threadID else { throw ProviderError.notRunning }
        try await restoreHeadHistory()
        var content: [JSONValue] = input.command?.codexInput(for: input.text) ?? [["type": "text", "text": .string(input.text)]]
        for image in input.images where image.isImage {
            content.append(["type": "localImage", "path": .string(image.path)])
        }
        let policy = policySettings(input.runtimeMode)
        var params: [String: JSONValue] = [
            "threadId": .string(threadID),
            "input": .array(content),
            "approvalPolicy": policy.approvalPolicy,
            "approvalsReviewer": policy.reviewer,
            "sandboxPolicy": policy.sandboxPolicy,
            "summary": "auto",
        ]
        let effort = input.effort.flatMap { $0.isEmpty ? nil : $0 }
        if let effort { params["effort"] = .string(effort) }
        if let tier = input.serviceTier { params["serviceTierForTurn"] = .string(tier) }
        if let model = input.model ?? activeModel {
            // A turn can switch the thread's model; the spend it reports is this turn's model's.
            activeModel = model
            params["model"] = .string(model)
            params["collaborationMode"] = [
                "mode": configuration.coordinator != nil ? "default" : (input.interactionMode == .plan ? "plan" : "default"),
                "settings": [
                    "model": .string(model),
                    "reasoning_effort": .optional(effort),
                    "developer_instructions": .null,
                ],
            ]
        }
        let result: JSONValue
        do {
            result = try await Self.deadlineRequest(connection, "turn/start", .object(params), seconds: 90, mutating: true)
        } catch {
            // Drain events queued before turn/start failed so they land before the turn ends;
            // a close queued behind them waits until the caller has handled the thrown error.
            holdsClose = true
            await eventQueue.drainCurrent()
            holdsClose = false
            if let tail = heldCloseTail {
                heldCloseTail = nil
                eventQueue.enqueue { [weak self] in self?.handleClose(tail) }
            }
            throw error
        }
        if let id = result["turn"]?["id"]?.string { turnID = id }
    }

    func interrupt() async {
        completionFallback?.cancel()
        completionFallback = nil
        guard let connection, let threadID, let turnID else { return }
        _ = try? await Self.deadlineRequest(connection, "turn/interrupt", [
            "threadId": .string(threadID),
            "turnId": .string(turnID),
        ], seconds: 10, mutating: true)
    }

    func compact() async throws {
        guard let connection, let threadID else { throw ProviderError.notRunning }
        _ = try await Self.deadlineRequest(connection, "thread/compact/start", ["threadId": .string(threadID)], seconds: 120)
    }

    func rollback(from targetID: String) async throws -> String? {
        guard let connection, let threadID else { throw ProviderError.notRunning }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        var cursor: String?
        var found = false
        var previousID: String?
        repeat {
            let page = try await Self.deadlineRequest(connection, "thread/turns/list", [
                "threadId": .string(threadID), "cursor": .optional(cursor),
                "limit": 100, "sortDirection": "desc", "itemsView": "notLoaded",
            ])
            guard let turns = page["data"]?.array else {
                throw ProviderError.failed(AppText.localized("Codex did not return its conversation history."))
            }
            for turn in turns {
                guard let id = turn["id"]?.string else { throw ProviderError.failed(AppText.localized("Codex returned a turn without an ID.")) }
                if found { previousID = id; break }
                if id == targetID { found = true }
            }
            let next = page["nextCursor"]?.string
            guard next == nil || next != cursor else { throw ProviderError.failed(AppText.localized("Codex could not page its conversation history.")) }
            cursor = next
        } while cursor != nil && previousID == nil
        guard found else { throw ProviderError.failed(AppText.localized("Codex could not find the selected turn. The conversation was kept.")) }
        // app-server removed thread/rollback (0.165+); thread/revert replaces it for paginated
        // threads and returns no turns. Threads it cannot revert fall back to a fork.
        let result: JSONValue
        do {
            result = try await Self.deadlineRequest(connection, "thread/revert", [
                "threadId": .string(threadID),
                "beforeTurnId": .string(targetID),
            ], seconds: 60)
        } catch is RPCError {
            return try await forkHistory(before: targetID, keeping: previousID, connection: connection, originalID: threadID)
        }
        guard result["thread"]?["id"]?.string == threadID else {
            throw ProviderError.failed(AppText.localized("Codex did not confirm the requested conversation rollback."))
        }
        turnID = nil
        return threadID
    }

    /// Forks `originalID` through `lastTurnID` into a new Codex thread for a branched chat,
    /// leaving the original as it is. The fork runs in an app-server of its own that exits
    /// before this returns: the server that forks a thread holds it as its writer, so a fork
    /// made in the source chat's server could not be resumed by the branch's own session.
    func fork(thread originalID: String, through lastTurnID: String) async throws -> String {
        guard let executable = configuration.executable else { throw ProviderError.notInstalled(configuration.provider) }
        let environment = configuration.coordinator != nil
            ? WorkspaceToolServer.mergingLoopbackNoProxy(configuration.environment)
            : configuration.environment
        let connection = try await Self.connect(
            executable: executable,
            directory: configuration.workingDirectory,
            environment: environment,
            configure: { _ in }
        )
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        var params = threadParameters
        params["threadId"] = .string(originalID)
        params["lastTurnId"] = .string(lastTurnID)
        params["excludeTurns"] = true
        let id: String
        do {
            let result = try await Self.deadlineRequest(connection, "thread/fork", .object(params))
            guard let forked = result["thread"]?["id"]?.string, forked != originalID else {
                throw ProviderError.failed(AppText.localized("Codex did not create a branched conversation."))
            }
            id = forked
            do {
                let page = try await Self.deadlineRequest(connection, "thread/turns/list", [
                    "threadId": .string(id), "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded",
                ])
                guard let turns = page["data"]?.array,
                      turns.first?["id"]?.string == lastTurnID else {
                    throw ProviderError.failed(AppText.localized("Codex did not confirm the branched conversation history."))
                }
            } catch {
                _ = try? await Self.deadlineRequest(connection, "thread/archive", ["threadId": .string(id)])
                throw error
            }
        } catch {
            await connection.closeAndWait(timeout: 5)
            throw error
        }
        // The branch resumes this thread in its own server; this one must be gone first.
        await connection.closeAndWait(timeout: 5)
        return id
    }

    private static let ordinaryThreadInstructions = "Tivano's helper agents (heads) are off for this conversation. Disregard any earlier instructions about delegating work with a hydra or chimera block; do the work and answer directly."
    private static let shellDisabledInstructions = "Shell command execution is disabled in this session. Do not attempt to run shell commands; complete the task using the available file tools."

    private func mergedDeveloperInstructions(base: String) -> String {
        var parts: [String] = [base]
        if configuration.deniesShell {
            parts.append(Self.shellDisabledInstructions)
        }
        if let extra = configuration.appendSystemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !extra.isEmpty {
            parts.append(extra)
        }
        return parts.joined(separator: "\n\n")
    }

    // Every thread sends developer instructions so a resumed thread cannot keep an earlier Hydra or voice policy alive.
    private var threadParameters: [String: JSONValue] {
        let policy = policySettings(configuration.runtimeMode)
        var params: [String: JSONValue] = [
            "cwd": .string(workingDirectory),
            "approvalPolicy": policy.approvalPolicy,
            "sandbox": policy.sandbox,
            "approvalsReviewer": policy.reviewer,
        ]
        if let model = configuration.model { params["model"] = .string(model) }
        var config: [String: JSONValue] = [:]
        if let coordinator = configuration.coordinator {
            config["features"] = [
                "multi_agent": false,
                "multi_agent_v2": false,
                "apps": false,
                "plugins": false,
                "hooks": false,
                "image_generation": false,
                "browser_use": false,
                "computer_use": false,
                "in_app_browser": false,
            ]
            params["developerInstructions"] = .string(mergedDeveloperInstructions(base: coordinator.prompt))
            var servers: [String: JSONValue] = [:]
            for name in MCPProviderConfig.codexUserServerNames() {
                servers[name] = ["enabled": false]
            }
            servers["tivano"] = [
                "url": .string(coordinator.endpoint.absoluteString),
                "http_headers": ["Authorization": .string("Bearer \(coordinator.token)")],
            ]
            config["mcp_servers"] = .object(servers)
        } else if let instructions = voiceInstructions {
            config["features"] = ["multi_agent": false, "multi_agent_v2": false]
            params["developerInstructions"] = .string(mergedDeveloperInstructions(base: instructions))
        } else if let hydra = configuration.hydra {
            // The heads are Tivano-run: the lead asks for them with the delegation block,
            // and Codex's own agents are switched off for the thread, whatever the user's
            // config enables. Told only in words, a lead still reached for spawn_agent and
            // ran its heads inside its own session, out of the app's sight.
            config["features"] = ["multi_agent": .bool(false), "multi_agent_v2": .bool(false)]
            params["developerInstructions"] = .string(mergedDeveloperInstructions(base: HydraPrompts.fallbackPolicy(hydra)))
        } else {
            params["developerInstructions"] = .string(mergedDeveloperInstructions(base: Self.ordinaryThreadInstructions))
        }
        if !config.isEmpty { params["config"] = .object(config) }
        // Connected MCP servers from Settings ride along at launch; no file means none.
        // Merged into whatever config is already there, never replacing it.
        if configuration.coordinator == nil, let servers = MCPProviderConfig.codexOverrides() {
            var config = params["config"]?.object ?? [:]
            config["mcp_servers"] = servers
            params["config"] = .object(config)
        }
        return params
    }

    private func forkHistory(before targetID: String, keeping previousID: String?, connection: JSONRPCConnection, originalID: String) async throws -> String? {
        guard let previousID else {
            _ = try await Self.deadlineRequest(connection, "thread/archive", ["threadId": .string(originalID)])
            threadID = nil
            turnID = nil
            return nil
        }
        var params = threadParameters
        params["threadId"] = .string(originalID)
        params["lastTurnId"] = .string(previousID)
        params["excludeTurns"] = true
        let result = try await Self.deadlineRequest(connection, "thread/fork", .object(params))
        guard let id = result["thread"]?["id"]?.string, id != originalID else {
            throw ProviderError.failed(AppText.localized("Codex did not create a conversation at the revert point."))
        }
        do {
            let page = try await Self.deadlineRequest(connection, "thread/turns/list", [
                "threadId": .string(id), "limit": 1, "sortDirection": "desc", "itemsView": "notLoaded",
            ])
            guard let turns = page["data"]?.array,
                  turns.first?["id"]?.string == previousID,
                  turns.first?["id"]?.string != targetID else {
                throw ProviderError.failed(AppText.localized("Codex did not confirm the reverted conversation history."))
            }
            _ = try await Self.deadlineRequest(connection, "thread/archive", ["threadId": .string(originalID)])
        } catch {
            _ = try? await Self.deadlineRequest(connection, "thread/archive", ["threadId": .string(id)])
            throw error
        }
        threadID = id
        turnID = nil
        activeModel = result["model"]?.string ?? activeModel
        return id
    }

    func readTurn(_ turnID: String) async throws -> (status: TurnStatus, lastAgentMessage: String?)? {
        guard let connection, let threadID else { throw ProviderError.notRunning }
        let result = try await Self.deadlineRequest(connection, "thread/read", [
            "threadId": .string(threadID), "includeTurns": true,
        ])
        guard let turn = result["thread"]?["turns"]?.array?.first(where: { $0["id"]?.string == turnID }) else { return nil }
        // Read back after a crash, an unknown or in-progress status is not an ending: only
        // a turn Codex says completed may be closed as completed.
        let status: TurnStatus = switch turn["status"]?.string {
        case "completed": .completed
        case "interrupted": .interrupted
        case "failed": .failed
        default: .running
        }
        let message = turn["items"]?.array?.last(where: { $0["type"]?.string == "agentMessage" })?["text"]?.string
        return (status, message)
    }

    func resolveApproval(_ requestID: String, optionID: String) {
        resolveApproval(requestID, optionID: optionID, delivered: { _ in })
    }

    func resolveApproval(_ requestID: String, optionID: String, delivered: @escaping @MainActor (Bool) -> Void) {
        guard !isStopping, let connection, !connection.isClosed, let pending = pendingRequests[requestID] else {
            delivered(false)
            return
        }
        let id: RPCID
        let result: JSONValue
        switch pending {
        case .decision(let request, let payloads):
            id = request
            result = ["decision": payloads[optionID] ?? "cancel"]
        case .permissions(let request, let requested):
            id = request
            if optionID == "turn" || optionID == "session" {
                result = ["permissions": requested, "scope": .string(optionID)]
            } else {
                result = ["permissions": [:], "scope": "turn"]
            }
        case .question(let request):
            id = request
            result = ["answers": [:]]
        }
        connection.respond(to: id, result: result) { [weak self] succeeded in
            if succeeded, let self, self.pendingRequests.removeValue(forKey: requestID) != nil {
                self.onEvent?(.requestResolved(id: requestID))
            }
            delivered(succeeded)
        }
    }

    func answerQuestion(_ requestID: String, answers: [String: [String]]) {
        answerQuestion(requestID, answers: answers, delivered: { _ in })
    }

    func answerQuestion(_ requestID: String, answers: [String: [String]], delivered: @escaping @MainActor (Bool) -> Void) {
        guard !isStopping, let connection, !connection.isClosed, case .question(let id)? = pendingRequests[requestID] else {
            delivered(false)
            return
        }
        var payload: [String: JSONValue] = [:]
        for (questionID, values) in answers {
            payload[questionID] = ["answers": .array(values.map(JSONValue.string))]
        }
        connection.respond(to: id, result: ["answers": .object(payload)]) { [weak self] succeeded in
            if succeeded, let self, self.pendingRequests.removeValue(forKey: requestID) != nil {
                self.onEvent?(.requestResolved(id: requestID))
            }
            delivered(succeeded)
        }
    }

    func stopAndWait(timeout: TimeInterval) async {
        let connection = connection
        stop()
        await connection?.closeAndWait(timeout: timeout)
        await eventQueue.drainCurrent()
    }

    func stop() {
        completionFallback?.cancel()
        completionFallback = nil
        isStopping = true
        connection?.close()
        eventQueue.cancel()
    }

    /// Archive only the exact owned, idle leaf session. Archive cascades in Codex, so
    /// even a completed descendant prevents it. Never infer ownership from a title.
    /// Official contract: https://developers.openai.com/codex/app-server
    func archiveHeadHistory(expectedID: String, stillEligible: () -> Bool, willArchive: () async throws -> Void) async throws {
        guard configuration.managesCodexHeadHistory, configuration.isHydraHead,
              let connection, !connection.isClosed, threadID == expectedID,
              turnID == nil, headThreads.isEmpty, !isStopping, !historyArchived,
              stillEligible() else { throw ProviderError.failed(AppText.localized("The sub-agent is no longer eligible for archiving.")) }
        // Keep the local connection as the authority. No second process, auth lookup,
        // provider filesystem edits or account-wide history scan is needed.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        for archived in [false, true] {
            let descendants = try await Self.deadlineRequest(connection, "thread/list", [
                "ancestorThreadId": .string(expectedID), "archived": .bool(archived),
                "sourceKinds": Self.historySources, "limit": 1,
            ])
            guard let rows = descendants["data"]?.array, rows.isEmpty,
                  descendants["nextCursor"]?.string == nil else {
                throw ProviderError.failed(AppText.localized("Codex history stays visible because this sub-agent has descendants or their state could not be confirmed."))
            }
        }
        let read = try await Self.deadlineRequest(connection, "thread/read", ["threadId": .string(expectedID), "includeTurns": false])
        guard read["thread"]?["id"]?.string == expectedID,
              read["thread"]?["ephemeral"]?.bool == false,
              read["thread"]?["parentThreadId"]?.isNull == true,
              read["thread"]?["forkedFromId"]?.isNull == true,
              read["thread"]?["originator"]?.string == "tivano",
              read["thread"]?["status"]?["type"]?.string == "idle",
              threadID == expectedID, turnID == nil, headThreads.isEmpty,
              !isStopping, stillEligible() else {
            throw ProviderError.failed(AppText.localized("Codex history stays visible because the sub-agent is active or its idle state could not be confirmed."))
        }
        // Save the need to reconcile BEFORE dispatch: a lost response or process exit
        // must not strand an archived session or silently start a replacement.
        archiveConfirmed = false
        try await willArchive()
        // The save suspended: the head may have resumed, stopped or lost eligibility since.
        guard !Task.isCancelled, !connection.isClosed, threadID == expectedID,
              turnID == nil, headThreads.isEmpty, !isStopping, stillEligible() else {
            throw ProviderError.failed(AppText.localized("The sub-agent is no longer eligible for archiving."))
        }
        historyArchived = true
        _ = try await Self.deadlineRequest(connection, "thread/archive", ["threadId": .string(expectedID)])
        // Read-only round trip also drains the target's archive notification. Never
        // claim success just from a cascading request's empty result.
        _ = try await Self.deadlineRequest(connection, "thread/read", ["threadId": .string(expectedID), "includeTurns": false])
        guard archiveConfirmed else {
            throw ProviderError.failed(AppText.localized("Codex did not confirm that this exact sub-agent was archived. Its state will be reconciled before a follow-up."))
        }
    }

    /// A later message restores the same session, preserving its identifier and history.
    func restoreHeadHistory() async throws {
        guard historyArchived else { return }
        guard configuration.managesCodexHeadHistory, let connection, !connection.isClosed,
              let threadID, !isStopping else { throw ProviderError.notRunning }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        try await unarchiveIfNeeded(threadID, connection: connection)
        var params = threadParameters
        params["threadId"] = .string(threadID)
        params["excludeTurns"] = true
        let result = try await requestThread(connection, "thread/resume", params)
        guard result["thread"]?["id"]?.string == threadID else {
            throw ProviderError.failed(AppText.localized("Codex could not restore the original sub-agent's history."))
        }
        historyArchived = false
    }

    /// Reconcile acknowledged and uncertain archives, including a manual unarchive
    /// outside Tivano. Read only this working directory, with bounded pagination.
    private func unarchiveIfNeeded(_ id: String, connection: JSONRPCConnection) async throws {
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0..<64 {
            let page = try await Self.deadlineRequest(connection, "thread/list", [
                "archived": true, "cwd": .string(historyDirectory),
                "sourceKinds": Self.historySources, "limit": 100, "cursor": .optional(cursor),
            ])
            guard let rows = page["data"]?.array,
                  rows.allSatisfy({ $0["id"]?.string != nil }) else {
                throw ProviderError.failed(AppText.localized("Codex did not report its archived sessions. The sub-agent's history was kept."))
            }
            if rows.contains(where: { $0["id"]?.string == id }) {
                let restored = try await Self.deadlineRequest(connection, "thread/unarchive", ["threadId": .string(id)])
                guard restored["thread"]?["id"]?.string == id else {
                    throw ProviderError.failed(AppText.localized("Codex did not confirm restoration of the original sub-agent."))
                }
                return
            }
            guard let next = page["nextCursor"]?.string else { return }
            guard seen.insert(next).inserted else { break }
            cursor = next
        }
        throw ProviderError.failed(AppText.localized("Codex history could not be reconciled within the page limit. No replacement session was created."))
    }

    // MARK: - Catalog

    static func listCommands(executable: URL, directory: URL, environment: [String: String]) async throws -> [SlashCommand] {
        let connection = try await connect(executable: executable, directory: directory, environment: environment, configure: { _ in })
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel(); connection.close() }
        return SlashCommand.codexSkills(try await Self.deadlineRequest(connection, "skills/list", ["cwds": [.string(directory.path)], "forceReload": true]))
    }

    static func listModels(executable: URL, environment: [String: String]) async throws -> [ModelOption] {
        let connection = try await connect(
            executable: executable,
            directory: FileManager.default.temporaryDirectory,
            environment: environment,
            oneShot: true,
            configure: { _ in }
        )
        defer { connection.close() }
        var models: [ModelOption] = []
        var cursor: JSONValue = .null
        for _ in 0..<10 {
            var params: [String: JSONValue] = [:]
            if !cursor.isNull { params["cursor"] = cursor }
            let result = try await Self.deadlineRequest(connection, "model/list", .object(params))
            for model in result["data"]?.array ?? [] where model["hidden"]?.bool != true {
                guard let id = model["id"]?.string else { continue }
                models.append(ModelOption(
                    id: id,
                    name: model["displayName"]?.string ?? id,
                    detail: model["description"]?.string,
                    efforts: (model["supportedReasoningEfforts"]?.array ?? []).compactMap { $0["reasoningEffort"]?.string },
                    defaultEffort: model["defaultReasoningEffort"]?.string,
                    isDefault: model["isDefault"]?.bool ?? false,
                    fastTier: fastTier(in: model["serviceTiers"]?.array ?? [])
                ))
            }
            cursor = result["nextCursor"] ?? .null
            if cursor.isNull { break }
        }
        return models
    }

    /// The account's rate-limit windows, such as the 5-hour and weekly limits, or a monthly one on some plans.
    static func readPlanLimits(executable: URL, environment: [String: String]) async throws -> PlanLimits? {
        let connection = try await connect(
            executable: executable,
            directory: FileManager.default.temporaryDirectory,
            environment: environment,
            oneShot: true,
            configure: { _ in }
        )
        defer { connection.close() }
        let result: JSONValue
        do {
            result = try await Self.deadlineRequest(connection, "account/rateLimits/read")
        } catch {
            return PlanLimits(
                planName: nil,
                windows: [],
                problem: Self.plainProblem(error),
                problemKind: Self.isAuthenticationProblem(error) ? .authentication : nil
            )
        }
        var resetCredits = parseResetCredits(result["rateLimitResetCredits"] ?? result["rate_limit_reset_credits"])
        // The app-server sometimes answers with the banked count but none of the credits behind it
        // (about one read in four); a second read on the same connection nearly always lists them.
        if let partial = resetCredits, partial.credits.count < partial.availableCount,
           let again = try? await Self.deadlineRequest(connection, "account/rateLimits/read", seconds: 15),
           let retried = parseResetCredits(again["rateLimitResetCredits"] ?? again["rate_limit_reset_credits"]),
           retried.credits.count > partial.credits.count {
            resetCredits = retried
        }
        var snapshots: [JSONValue] = []
        if let byID = result["rateLimitsByLimitId"]?.object, !byID.isEmpty {
            snapshots = byID.keys.sorted().compactMap { byID[$0] }
        } else if let snapshot = result["rateLimits"], !snapshot.isNull {
            snapshots = [snapshot]
        }
        var plan: String?
        var windows: [PlanLimits.Window] = []
        for snapshot in snapshots {
            plan = plan ?? snapshot["planType"]?.string
            let name = snapshots.count > 1 ? snapshot["limitName"]?.string : nil
            for key in ["primary", "secondary"] {
                guard let window = snapshot[key], let percent = window["usedPercent"]?.double else { continue }
                var title = PlanLimitsReader.windowTitle(minutes: window["windowDurationMins"]?.int)
                if let name { title += " · \(name)" }
                windows.append(PlanLimits.Window(
                    id: "\(snapshot["limitId"]?.string ?? "codex")-\(key)",
                    title: title,
                    percent: percent,
                    resetsAt: window["resetsAt"]?.double.map { Date(timeIntervalSince1970: $0) }
                ))
            }
        }
        guard !windows.isEmpty else {
            return PlanLimits(
                planName: PlanLimitsReader.codexPlanName(plan),
                windows: [],
                resetCredits: resetCredits,
                problem: "Codex reported no usage windows for this account.", // PlanLimits matches these words
                problemKind: .noWindows
            )
        }
        return PlanLimits(planName: PlanLimitsReader.codexPlanName(plan), windows: windows, resetCredits: resetCredits)
    }

    nonisolated static func hasDesktopArtifacts(home: String = LoginEnvironment.homeDirectory) -> Bool {
        ProviderKind.hasCodexDesktopArtifacts(home: home)
    }

    static func isAuthenticationProblem(_ error: Error) -> Bool {
        let lowered = TextCleanup.singleLine(error.localizedDescription, limit: 300).lowercased()
        return lowered.contains("token_expired")
            || lowered.contains("401")
            || lowered.contains("unauthenticated")
            || lowered.contains("not logged in")
            || lowered.contains("not authenticated")
            || lowered.contains("authentication required")
    }

    static func plainProblem(_ error: Error) -> String {
        if isAuthenticationProblem(error) {
            return AppText.localized("Codex's stored login has expired. Run `codex login` in a terminal, then check again.")
        }
        let text = TextCleanup.singleLine(error.localizedDescription, limit: 300)
        return text.isEmpty ? AppText.localized("Codex could not be asked for its usage.") : text
    }

    /// The banked resets in a rate-limits answer: a count, plus the credits it described that are still spendable.
    private static func parseResetCredits(_ raw: JSONValue?) -> PlanLimits.ResetCredits? {
        guard let raw, let count = raw["availableCount"]?.int ?? raw["available_count"]?.int else { return nil }
        let credits = (raw["credits"]?.array ?? []).compactMap { credit -> PlanLimits.ResetCredit? in
            guard let id = credit["id"]?.string, !id.isEmpty else { return nil }
            let status = credit["status"]?.string
            guard status == nil || status == "available" || status == "unknown" else { return nil }
            return PlanLimits.ResetCredit(
                id: id,
                title: credit["title"]?.string,
                detail: credit["description"]?.string,
                expiresAt: resetDate(credit["expiresAt"] ?? credit["expires_at"])
            )
        }
        return PlanLimits.ResetCredits(availableCount: max(0, count), credits: credits)
    }

    /// Epoch seconds or milliseconds (anything above 1e10 is milliseconds), or an ISO 8601 string.
    private static func resetDate(_ value: JSONValue?) -> Date? {
        guard let value else { return nil }
        if let number = value.double ?? value.string.flatMap(Double.init) {
            guard number > 0 else { return nil }
            return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1_000 : number)
        }
        guard let text = value.string else { return nil }
        return ISO8601.date(from: text)
    }

    /// Spends one of the account's banked resets. Without a credit id the app-server picks one.
    static func consumeResetCredit(executable: URL, environment: [String: String], creditID: String?) async throws -> PlanLimits.ResetOutcome {
        let connection = try await connect(
            executable: executable,
            directory: FileManager.default.temporaryDirectory,
            environment: environment,
            oneShot: true,
            configure: { _ in }
        )
        defer { connection.close() }
        var params: [String: JSONValue] = ["idempotencyKey": .string(UUID().uuidString.lowercased())]
        if let creditID { params["creditId"] = .string(creditID) }
        let result = try await Self.deadlineRequest(connection, "account/rateLimitResetCredit/consume", .object(params))
        guard let outcome = result["outcome"]?.string.flatMap(PlanLimits.ResetOutcome.init(rawValue:)) else {
            throw ResetCreditError.unknownOutcome
        }
        return outcome
    }

    /// Reads the account's Codex realtime voice settings and preview URLs.
    static func readVoiceSettings(
        executable: URL,
        environment: [String: String],
        spokenLanguage: String?
    ) async throws -> CodexVoiceSettings? {
        let connection = try await connect(
            executable: executable,
            directory: FileManager.default.temporaryDirectory,
            environment: environment,
            oneShot: true,
            configure: { _ in }
        )
        defer { connection.close() }
        let params: JSONValue = if let language = spokenLanguage?.trimmed.nilIfEmpty {
            ["spokenLanguage": .string(language)]
        } else {
            .object([:])
        }
        let result = try await Self.deadlineRequest(connection, "account/voiceSettings/read", params, seconds: 20)
        return CodexVoiceSettings.parseAccountVoiceSettings(result)
    }

    /// Saves the selected realtime voice preference to the signed-in Codex account.
    static func writeVoiceSetting(
        executable: URL,
        environment: [String: String],
        voice: String
    ) async throws {
        let connection = try await connect(
            executable: executable,
            directory: FileManager.default.temporaryDirectory,
            environment: environment,
            oneShot: true,
            configure: { _ in }
        )
        defer { connection.close() }
        _ = try await Self.deadlineRequest(
            connection,
            "account/voiceSettings/write",
            ["voice": .string(voice)],
            seconds: 20,
            mutating: true
        )
    }

    /// The tier Codex offers for faster responses on a model, if any.
    private static func fastTier(in tiers: [JSONValue]) -> String? {
        tiers.lazy.compactMap { tier -> String? in
            guard let id = tier["id"]?.string else { return nil }
            let label = "\(id) \(tier["name"]?.string ?? "")".lowercased()
            return label.contains("fast") || label.contains("priority") ? id : nil
        }.first
    }

    private static func connect(
        executable: URL,
        directory: URL,
        environment: [String: String],
        oneShot: Bool = false,
        configure: (JSONRPCConnection) -> Void
    ) async throws -> JSONRPCConnection {
        let process = StdioProcess(executable: executable, arguments: oneShot ? ["app-server"] + oneShotConfigArguments : ["app-server"], directory: directory, environment: environment, coalescing: .codexAppServer)
        let connection = JSONRPCConnection(process: process, sendsVersion: false)
        configure(connection)
        try connection.start()
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connection.close() }
        }
        defer { watchdog.cancel() }
        do {
            _ = try await connection.request("initialize", [
                "clientInfo": ["name": "tivano", "title": "Tivano", "version": .string(AppInfo.version)],
                "capabilities": ["experimentalApi": true],
            ])
        } catch {
            connection.close()
            throw error
        }
        connection.notify("initialized")
        return connection
    }

    // MARK: - Notifications

    private func handleNotification(_ method: String, _ params: JSONValue) async {
        guard !isStopping else { return }
        if method.hasPrefix("thread/realtime/") || method == "account/updated" {
            onVoiceNotification?(method, params)
            return
        }
        if method == "thread/archived", params["threadId"]?.string == threadID {
            archiveConfirmed = true
        }
        if method == "thread/started" {
            headStarted(params["thread"] ?? .null)
            return
        }
        // Whose notification: the lead's, a head's, or some other thread's on the same server.
        var target = Target.lead
        if let eventThread = params["threadId"]?.string, let threadID, eventThread != threadID {
            guard headThreads.contains(eventThread) else { return }
            target = .head(eventThread)
        }
        let sink: (ProviderEvent) -> Void = switch target {
        case .lead: leadSink
        case .head(let id): { [weak self] event in self?.onEvent?(.agentEvent(agentID: id, event)) }
        }
        switch method {
        case "turn/started":
            let id = params["turn"]?["id"]?.string
            switch target {
            case .lead:
                completionFallback?.cancel()
                completionFallback = nil
                lastAgentMessage = nil
                turnID = id
            case .head(let head):
                headTurns[head] = id
            }
            sink(.turnStarted(providerTurnID: id))
        case "item/started":
            if let item = params["item"] { itemStarted(item, target: target, sink: sink) }
        case "item/completed":
            if let item = params["item"] { await itemCompleted(item, target: target, sink: sink) }
        case "item/agentMessage/delta":
            if let id = params["itemId"]?.string, let delta = params["delta"]?.string {
                if case .lead = target {
                    if var current = lastAgentMessage.take(), current.id == id {
                        current.text += delta
                        lastAgentMessage = current
                    } else {
                        lastAgentMessage = (id, delta)
                    }
                }
                sink(.messageDelta(id: id, text: delta))
            }
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
            if let id = params["itemId"]?.string, let delta = params["delta"]?.string {
                sink(.reasoningDelta(id: id, text: delta))
            }
        case "item/reasoning/summaryPartAdded":
            if let id = params["itemId"]?.string, let index = params["summaryIndex"]?.int, index > 0 {
                sink(.reasoningDelta(id: id, text: "\n\n"))
            }
        case "item/commandExecution/outputDelta":
            if let id = params["itemId"]?.string, let delta = params["delta"]?.string {
                sink(.toolOutput(id: id, text: delta))
            }
        case "item/plan/delta":
            if let id = params["itemId"]?.string, let delta = params["delta"]?.string {
                sink(.planDelta(id: id, text: delta))
            }
        case "turn/plan/updated":
            let steps = (params["plan"]?.array ?? []).compactMap { step -> TodoStep? in
                guard let text = step["step"]?.string else { return nil }
                let status: TodoStep.Status = switch step["status"]?.string {
                case "completed": .done
                case "inProgress": .active
                default: .pending
                }
                return TodoStep(text: text, status: status)
            }
            sink(.todos(steps))
        case "turn/diff/updated":
            if let diff = params["diff"]?.string { sink(.diff(diff)) }
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"], let last = usage["last"] else { break }
            let used = last["totalTokens"]?.int ?? 0
            switch target {
            case .lead:
                onEvent?(.usage(ContextUsage(usedTokens: used, windowTokens: usage["modelContextWindow"]?.int)))
                // The thread total only ever grows within a session, so its
                // positive deltas are exact spend no matter how often this
                // event fires. The per-update `last` value is the fallback
                // for servers that omit the total. On the first update of a
                // resumed thread the total already holds its history, so the
                // tracker starts from the total less the last request rather
                // than from zero.
                if let total = usage["total"]?["totalTokens"]?.int, total > 0 {
                    let spend = spendTracker.spend(total: total, before: max(0, total - used))
                    recordCodexSpend(spend, model: activeModel)
                } else {
                    recordCodexSpend(used, model: activeModel)
                }
            case .head(let head):
                // A head's spend is the account's spend too; its total lives on its own thread.
                let total = usage["total"]?["totalTokens"]?.int ?? 0
                let headModel = headModels[head]
                if total > 0 {
                    var tracker = headSpend[head] ?? TokenSpendTracker()
                    let spend = tracker.spend(total: total, before: max(0, total - used))
                    headSpend[head] = tracker
                    recordCodexSpend(spend, model: headModel, agentID: head)
                } else {
                    recordCodexSpend(used, model: headModel, agentID: head)
                }
                onEvent?(.agentProgress(agentID: head, summary: nil, lastTool: nil, tokens: total > 0 ? total : used, toolCalls: nil))
            }
        case "error":
            let message = Self.errorMessage(params["error"])
            // A final error is kept for the turn it ends, which reports it once: as the turn's
            // failure, or as a notice when the turn still completes.
            if params["willRetry"]?.bool == false, let id = params["turnId"]?.string {
                finalErrors[id] = message
            }
            if case .lead = target, params["willRetry"]?.bool == true {
                sink(.notice(Notice(level: .warning, message: String(format: AppText.localized("%@ Retrying."), message))))
            }
        case "codex/event/task_complete":
            let event = params["msg"] ?? params
            guard case .lead = target,
                  params["conversationId"]?.string == threadID || params["threadId"]?.string == threadID || event["thread_id"]?.string == threadID,
                  let id = event["turn_id"]?.string ?? params["turnId"]?.string ?? params["id"]?.string,
                  id == turnID else { return }
            if let text = event["last_agent_message"]?.string, lastAgentMessage == nil {
                lastAgentMessage = ("codex-final-\(id)", text)
            }
            guard completionFallback == nil else { return }
            completionFallback = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                await self.eventQueue.drainCurrent()
                guard !self.isStopping, self.turnID == id else { return }
                if let message = self.lastAgentMessage {
                    self.onEvent?(.messageCompleted(id: message.id, text: message.text))
                }
                self.finishTurn(id: id, status: .completed, error: self.finalErrors[id], target: .lead)
            }
        case "turn/completed":
            let turn = params["turn"]
            let status: TurnStatus = switch turn?["status"]?.string {
            case "interrupted": .interrupted
            case "failed": .failed
            default: .completed
            }
            guard let id = turn?["id"]?.string else { return }
            let error = turn?["error"].flatMap { $0.isNull ? nil : Self.errorMessage($0) }
            if status != .failed, let final = finalErrors[id] {
                sink(.notice(Notice(level: .warning, message: final)))
            }
            finishTurn(id: id, status: status, error: error ?? (status == .failed ? finalErrors[id] : nil), target: target)
        case "serverRequest/resolved":
            if let raw = params["requestId"], let id = RPCID(raw), pendingRequests.removeValue(forKey: id.key) != nil {
                onEvent?(.requestResolved(id: id.key))
            }
        case "thread/compacted":
            sink(.notice(Notice(level: .info, message: AppText.localized("Context compacted."))))
        default:
            break
        }
    }

    private func finishTurn(id: String, status: TurnStatus, error: String?, target: Target) {
        switch target {
        case .lead:
            guard turnID == id else { return }
            completionFallback?.cancel()
            completionFallback = nil
            turnID = nil
            lastAgentMessage = nil
            if status == .failed, let error, UsageLimitSignal.matches(error) {
                onEvent?(.usageLimit(resetsAt: UsageLimitSignal.resetTime(in: error)))
            }
            onEvent?(.turnCompleted(status: status, error: error))
        case .head(let head):
            guard headTurns[head] == id else { return }
            headTurns[head] = nil
            onEvent?(.agentFinished(agentID: head, status: status, summary: error))
        }
        finalErrors[id] = nil
    }

    private static func deadlineRequest(_ connection: JSONRPCConnection, _ method: String, _ params: JSONValue = .null, seconds: Int = 30, mutating: Bool = false) async throws -> JSONValue {
        do {
            return try await withDeadline(seconds: seconds, provider: "Codex", operation: method) {
                try await connection.request(method, params)
            }
        } catch let error as SessionDeadlineError {
            if mutating || ["thread/compact/start", "thread/revert", "thread/archive", "thread/fork", "thread/unarchive", "account/rateLimitResetCredit/consume"].contains(method) {
                connection.close()
            }
            throw error
        }
    }

    /// Emits spend observed on one Codex thread.
    private func recordCodexSpend(_ spend: Int, model: String?, agentID: String? = nil) {
        guard spend > 0 else { return }
        onEvent?(.tokenSpend(TokenSpend(provider: .codex, totalTokens: spend, model: model, agentID: agentID)))
    }

    /// A thread the server started: a head, when the lead's thread is its parent.
    private func headStarted(_ thread: JSONValue) {
        guard let id = thread["id"]?.string, let threadID,
              id != threadID, !headThreads.contains(id) else { return }
        guard thread["parentThreadId"]?.string == threadID else {
            // Another thread on the same server, unless it is a spawned agent whose parent
            // the server names otherwise (a resumed lead whose id rotated): a thread with
            // an agent nickname or role is a head of this session's team and is taken in,
            // logged, so a team that never shows in the panel can be traced.
            let nickname = thread["agentNickname"]?.string, role = thread["agentRole"]?.string
            guard nickname != nil || role != nil else { return }
            Self.log.notice("thread/started \(id, privacy: .public) names parent \(thread["parentThreadId"]?.string ?? "none", privacy: .public), not this lead \(threadID, privacy: .public); taken as a head by its agent nickname")
            headThreads.insert(id)
            headModels[id] = thread["model"]?.string
            let preview = thread["preview"]?.string?.trimmed ?? ""
            let description = !preview.isEmpty ? TextCleanup.singleLine(preview, limit: 80) : ([nickname, role].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "Subagent")
            onEvent?(.agentStarted(AgentSpawn(id: id, taskID: nil, toolUseID: nil, description: description, prompt: preview.nilIfEmpty, model: thread["model"]?.string)))
            return
        }
        headThreads.insert(id)
        headModels[id] = thread["model"]?.string
        let nickname = thread["agentNickname"]?.string
        let role = thread["agentRole"]?.string
        let preview = thread["preview"]?.string?.trimmed ?? ""
        let description = !preview.isEmpty ? TextCleanup.singleLine(preview, limit: 80) : ([nickname, role].compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "Subagent")
        onEvent?(.agentStarted(AgentSpawn(id: id, taskID: nil, toolUseID: nil, description: description, prompt: preview.nilIfEmpty, model: thread["model"]?.string)))
    }

    private func itemStarted(_ item: JSONValue, target: Target, sink: (ProviderEvent) -> Void) {
        guard let id = item["id"]?.string else { return }
        switch item["type"]?.string {
        case "agentMessage":
            sink(.messageDelta(id: id, text: item["text"]?.string ?? ""))
        case "reasoning":
            sink(.reasoningDelta(id: id, text: ""))
        case "plan":
            sink(.planDelta(id: id, text: item["text"]?.string ?? ""))
        case "userMessage":
            // A head's brief arrives as its first user message.
            if case .head(let head) = target, let text = Self.userText(item) {
                onEvent?(.agentStarted(AgentSpawn(id: head, taskID: nil, toolUseID: nil, description: TextCleanup.singleLine(text, limit: 80), prompt: text, model: nil)))
            }
        case "hookPrompt", "functionCallOutput", "contextCompaction":
            break
        default:
            if let call = toolCall(from: item) { sink(.toolStarted(id: id, call: call)) }
            // A spawn that already names its heads registers them as it starts, so a
            // completion lost to compaction never leaves them unknown.
            if item["type"]?.string == "collabAgentToolCall" { describeHeads(from: item) }
        }
    }

    private func itemCompleted(_ item: JSONValue, target: Target, sink: (ProviderEvent) -> Void) async {
        guard let id = item["id"]?.string else { return }
        switch item["type"]?.string {
        case "agentMessage":
            let text = item["text"]?.string ?? ""
            if case .lead = target { lastAgentMessage = (id, text) }
            sink(.messageCompleted(id: id, text: text))
        case "reasoning":
            let summary = (item["summary"]?.array ?? []).compactMap(\.string).joined(separator: "\n\n")
            let content = (item["content"]?.array ?? []).compactMap(\.string).joined(separator: "\n\n")
            sink(.reasoningCompleted(id: id, text: summary.isEmpty ? content : summary))
        case "plan":
            sink(.planCompleted(id: id, markdown: item["text"]?.string ?? ""))
        case "userMessage", "hookPrompt", "functionCallOutput", "contextCompaction":
            break
        default:
            if let call = toolCall(from: item) {
                sink(.toolStarted(id: id, call: call))
                let update = await toolUpdate(from: item)
                guard !isStopping else { return }
                sink(.toolUpdated(id: id, update: update))
            }
            // On either target: the payload says whose head it is, whatever thread the
            // server filed the notice under.
            describeHeads(from: item)
        }
    }

    /// A finished collab call names the heads it reached: a spawn carries the brief the
    /// head was given, which is a better task line than its nickname. The lead's
    /// sub-agent activity items bracket a head's life too, so a head whose own thread
    /// stays quiet still ends.
    private func describeHeads(from item: JSONValue) {
        guard let threadID else { return }
        switch item["type"]?.string {
        case "collabAgentToolCall":
            // A spawn names the heads it reached; the brief is the best task line when it
            // carries one, and a spawn without one still registers its heads.
            guard item["tool"]?.string == "spawnAgent" else { return }
            let prompt = item["prompt"]?.string?.trimmed ?? ""
            for receiver in (item["receiverThreadIds"]?.array ?? []).compactMap(\.string) {
                guard receiver != threadID else { continue }
                if !headThreads.contains(receiver) { headThreads.insert(receiver) }
                onEvent?(.agentStarted(AgentSpawn(id: receiver, taskID: nil, toolUseID: item["id"]?.string, description: prompt.isEmpty ? AppText.localized("Sub-agent") : TextCleanup.singleLine(prompt, limit: 80), prompt: prompt.nilIfEmpty, model: item["model"]?.string)))
            }
        case "subAgentActivity":
            guard let agentThread = item["agentThreadId"]?.string,
                  agentThread != threadID else { return }
            if !headThreads.contains(agentThread) {
                // A head the app-server announced only through the lead's activity note:
                // no `thread/started` naming the lead as parent and no receiver id on the
                // spawn (older app-servers). It is registered from here, so it still gets
                // its face in the panel and its report in the chat rather than passing as
                // a bare "Head started" line; its own thread's events are heard from now on.
                headThreads.insert(agentThread)
                let nickname = item["agentPath"]?.string?.split(separator: "/").last.map(String.init) ?? "Head"
                Self.log.notice("head \(agentThread, privacy: .public) registered from a subAgentActivity note (\(nickname, privacy: .public)); no thread/started or spawn receiver id preceded it")
                onEvent?(.agentStarted(AgentSpawn(id: agentThread, taskID: nil, toolUseID: nil, description: nickname.replacingOccurrences(of: "_", with: " "), prompt: nil, model: nil)))
            }
            switch item["kind"]?.string {
            case "completed":
                headTurns[agentThread] = nil
                onEvent?(.agentFinished(agentID: agentThread, status: .completed, summary: nil))
            case "interrupted":
                headTurns[agentThread] = nil
                onEvent?(.agentFinished(agentID: agentThread, status: .interrupted, summary: nil))
            default:
                break
            }
        default:
            break
        }
    }

    /// The text of a user message item.
    private static func userText(_ item: JSONValue) -> String? {
        let parts = (item["content"]?.array ?? []).compactMap { part -> String? in
            part["text"]?.string ?? (part["type"]?.string == "text" ? part["value"]?.string : nil)
        }
        let text = parts.joined(separator: "\n").trimmed
        return text.isEmpty ? nil : text
    }

    private func toolCall(from item: JSONValue) -> ToolCall? {
        switch item["type"]?.string {
        case "commandExecution":
            let command = ToolTitles.unwrapShell(item["command"]?.string ?? "")
            let actions = item["commandActions"]?.array ?? []
            let kinds = Set(actions.compactMap { $0["type"]?.string })
            if kinds == ["read"], let path = actions.first?["path"]?.string {
                return ToolCall(kind: .read, title: ToolTitles.relativePath(path, to: workingDirectory), detail: command)
            }
            if !kinds.isEmpty, kinds.isSubset(of: ["search", "listFiles"]) {
                return ToolCall(kind: .search, title: command)
            }
            return ToolCall(kind: .command, title: command)
        case "fileChange":
            let paths = (item["changes"]?.array ?? []).compactMap { $0["path"]?.string }
            let title = paths.count == 1 ? ToolTitles.relativePath(paths[0], to: workingDirectory) : String(format: AppText.localized("Edit %d files"), paths.count)
            return ToolCall(kind: .edit, title: title)
        case "mcpToolCall":
            let server = item["server"]?.string ?? "MCP"
            let tool = item["tool"]?.string ?? AppText.localized("tool")
            let arguments = item["arguments"].map(\.compactString)
            return ToolCall(kind: .mcp, title: "\(server) · \(tool)", detail: arguments == "null" ? nil : arguments)
        case "dynamicToolCall":
            return ToolCall(kind: .other, title: item["tool"]?.string ?? AppText.localized("Tool"))
        case "webSearch":
            return ToolCall(kind: .web, title: item["query"]?.string ?? AppText.localized("Web search"))
        case "collabAgentToolCall":
            let verb = switch item["tool"]?.string {
            case "spawnAgent": AppText.localized("Send out a sub-agent")
            case "sendInput", "sendMessage", "followupTask": AppText.localized("Brief a sub-agent")
            case "wait": AppText.localized("Wait for sub-agents")
            case "closeAgent", "interruptAgent": AppText.localized("Recall a sub-agent")
            case "resumeAgent": AppText.localized("Resume a sub-agent")
            case "listAgents": AppText.localized("List sub-agents")
            default: AppText.localized("Agent")
            }
            let brief = item["prompt"]?.string.map { TextCleanup.singleLine($0, limit: 90) }
            return ToolCall(kind: .agent, title: brief ?? verb, detail: brief == nil ? nil : verb)
        case "subAgentActivity":
            // The lead's notes on a head starting, finishing or being stopped drive the
            // head's own status (see `describeHeads`); as rows they only doubled the
            // head's report pill as "Delegated Head finished", so they draw nothing.
            return nil
        case "imageView":
            return ToolCall(kind: .read, title: ToolTitles.relativePath(item["path"]?.string ?? AppText.localized("Image"), to: workingDirectory))
        case "imageGeneration":
            // The prompt is a paragraph; as the title it would sit over the picture as a caption.
            return ToolCall(kind: .other, title: AppText.localized("Generate image"), detail: item["revisedPrompt"]?.string)
        case "enteredReviewMode", "exitedReviewMode":
            return ToolCall(kind: .other, title: AppText.localized("Review"), detail: item["review"]?.string)
        default:
            return nil
        }
    }

    private func toolUpdate(from item: JSONValue) async -> ToolUpdate {
        var update = ToolUpdate()
        let rawStatus = item["status"]?.string
        switch item["type"]?.string {
        case "commandExecution":
            update.output = item["aggregatedOutput"]?.string
            update.exitCode = item["exitCode"]?.int
            update.status = Self.toolStatus(rawStatus, exitCode: update.exitCode)
        case "fileChange":
            let changes: [JSONValue] = item["changes"]?.array ?? []
            let edits = changes.map { (change: JSONValue) -> FileEdit in
                let diff: String? = change["diff"]?.string
                let stats = ToolTitles.diffStats(diff ?? "")
                let path = ToolTitles.relativePath(change["path"]?.string ?? "", to: workingDirectory)
                return FileEdit(path: path, diff: diff, additions: stats.additions, deletions: stats.deletions)
            }
            update.edits = edits
            update.status = Self.toolStatus(rawStatus, exitCode: nil)
        case "mcpToolCall":
            if let message = item["error"]?["message"]?.string {
                update.output = message
            } else if let content = item["result"]?["content"]?.array {
                update.output = content.compactMap { $0["text"]?.string }.joined(separator: "\n")
            }
            let images = await ToolImages.blocks(item["result"]?["content"])
            if !images.isEmpty { update.images = images }
            update.status = Self.toolStatus(rawStatus, exitCode: nil)
        case "webSearch", "imageView", "enteredReviewMode", "exitedReviewMode":
            update.status = .completed
        case "imageGeneration":
            update.status = Self.toolStatus(rawStatus, exitCode: nil)
            update.deliversImages = true
            if let path = item["savedPath"]?.string, !path.isEmpty,
               let attachment = await ToolImages.file(at: path) {
                update.images = [attachment]
            } else if let result = item["result"]?.string, !result.isEmpty,
                      let attachment = await ToolImages.attachment(block: ["type": "image", "data": .string(result), "mimeType": "image/png"]) {
                update.images = [attachment]
            }
        default:
            update.status = Self.toolStatus(rawStatus, exitCode: nil)
        }
        return update
    }

    private static func toolStatus(_ raw: String?, exitCode: Int?) -> ToolCall.Status {
        switch raw {
        case "inProgress": return .running
        case "failed", "interrupted": return .failed
        case "declined": return .declined
        default:
            if let exitCode, exitCode != 0 { return .failed }
            return .completed
        }
    }

    static func errorMessage(_ error: JSONValue?) -> String {
        guard let error else { return AppText.localized("Codex reported an error.") }
        let raw = error["message"]?.string ?? error.displayText
        if let nested = JSONValue.parse(raw),
           let message = nested["error"]?["message"]?.string ?? nested["message"]?.string {
            return message
        }
        return raw
    }

    // MARK: - Requests

    private func handleRequest(_ id: RPCID, _ method: String, _ params: JSONValue) {
        guard !isStopping else { return }
        if configuration.coordinator != nil {
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                connection?.respond(to: id, result: ["decision": "decline"])
            case "item/permissions/requestApproval":
                connection?.respond(to: id, result: ["permissions": [:], "scope": "turn"])
            case "item/tool/requestUserInput":
                connection?.respond(to: id, result: ["answers": [:]])
            case "mcpServer/elicitation/request":
                connection?.respond(to: id, result: ["action": "decline"])
            default:
                connection?.respond(to: id, errorCode: -32601, message: "Tivano does not support \(method).")
            }
            return
        }
        switch method {
        case "item/commandExecution/requestApproval":
            let (options, payloads) = decisionOptions(params["availableDecisions"]?.array, command: true)
            pendingRequests[id.key] = .decision(id, payloads: payloads)
            let command = params["command"]?.string.map(ToolTitles.unwrapShell) ?? "Command"
            onEvent?(.approval(ApprovalRequest(
                id: id.key,
                kind: .command,
                title: command,
                detail: params["cwd"]?.string.map { ToolTitles.relativePath($0, to: workingDirectory) },
                reason: params["reason"]?.string,
                options: options,
                toolItemID: params["itemId"]?.string
            )))
        case "item/fileChange/requestApproval":
            let (options, payloads) = decisionOptions(nil, command: false)
            pendingRequests[id.key] = .decision(id, payloads: payloads)
            onEvent?(.approval(ApprovalRequest(
                id: id.key,
                kind: .fileChange,
                title: AppText.localized("Apply file changes"),
                detail: params["grantRoot"]?.string,
                reason: params["reason"]?.string,
                options: options,
                toolItemID: params["itemId"]?.string
            )))
        case "item/permissions/requestApproval":
            let requested = params["permissions"] ?? [:]
            pendingRequests[id.key] = .permissions(id, requested: requested)
            onEvent?(.approval(ApprovalRequest(
                id: id.key,
                kind: .permissions,
                title: Self.describePermissions(requested),
                detail: nil,
                reason: params["reason"]?.string,
                options: [
                    .init(id: "turn", title: "Allow once", role: .approve),
                    .init(id: "session", title: "Allow for session", role: .approveAlways),
                    .init(id: "decline", title: "Decline", role: .decline),
                ],
                toolItemID: params["itemId"]?.string
            )))
        case "item/tool/requestUserInput":
            let questions = (params["questions"]?.array ?? []).compactMap { question -> QuestionRequest.Question? in
                guard let questionID = question["id"]?.string else { return nil }
                return QuestionRequest.Question(
                    id: questionID,
                    header: question["header"]?.string ?? "",
                    prompt: question["question"]?.string ?? "",
                    choices: (question["options"]?.array ?? []).compactMap { option in
                        option["label"]?.string.map { QuestionRequest.Choice(label: $0, detail: option["description"]?.string) }
                    },
                    allowsMultiple: false,
                    allowsOther: question["isOther"]?.bool ?? false,
                    isSecret: question["isSecret"]?.bool ?? false
                )
            }
            pendingRequests[id.key] = .question(id)
            onEvent?(.question(QuestionRequest(id: id.key, questions: questions)))
        case "mcpServer/elicitation/request":
            connection?.respond(to: id, result: ["action": "decline"])
            let server = params["serverName"]?.string ?? AppText.localized("An MCP server")
            onEvent?(.notice(Notice(level: .warning, message: String(format: AppText.localized("%@ asked for input, which Tivano cannot show yet."), server))))
        default:
            connection?.respond(to: id, errorCode: -32601, message: "Tivano does not support \(method).")
        }
    }

    private func decisionOptions(_ available: [JSONValue]?, command: Bool) -> ([ApprovalRequest.Option], [String: JSONValue]) {
        let decisions = available ?? ["accept", "acceptForSession", "decline", "cancel"]
        var options: [ApprovalRequest.Option] = []
        var payloads: [String: JSONValue] = [:]
        for decision in decisions {
            if let name = decision.string {
                let option: ApprovalRequest.Option? = switch name {
                case "accept": .init(id: name, title: "Approve", role: .approve)
                case "acceptForSession": .init(id: name, title: "Approve for session", role: .approveAlways)
                case "decline": .init(id: name, title: "Decline", role: .decline)
                case "cancel": .init(id: name, title: "Stop turn", role: .cancel)
                default: nil
                }
                if let option {
                    options.append(option)
                    payloads[name] = decision
                }
            } else if command, decision["acceptWithExecpolicyAmendment"] != nil {
                options.append(.init(id: "amend", title: "Always allow", role: .approveAlways))
                payloads["amend"] = decision
            }
        }
        let order: [ApprovalRequest.Option.Role] = [.approve, .approveAlways, .decline, .cancel]
        options.sort { (order.firstIndex(of: $0.role) ?? 0) < (order.firstIndex(of: $1.role) ?? 0) }
        return (options, payloads)
    }

    private static func describePermissions(_ permissions: JSONValue) -> String {
        var parts: [String] = []
        if let write = permissions["fileSystem"]?["write"]?.array, !write.isEmpty {
            parts.append(String(format: AppText.localized("Write to %@"), write.compactMap(\.string).joined(separator: ", ")))
        }
        if let read = permissions["fileSystem"]?["read"]?.array, !read.isEmpty {
            parts.append(String(format: AppText.localized("Read %@"), read.compactMap(\.string).joined(separator: ", ")))
        }
        if permissions["network"]?["enabled"]?.bool == true {
            parts.append(AppText.localized("Network access"))
        }
        return parts.isEmpty ? AppText.localized("Additional permissions") : parts.joined(separator: " · ")
    }

    private func handleClose(_ tail: String) {
        if holdsClose {
            heldCloseTail = tail
            return
        }
        onVoiceClosed?()
        completionFallback?.cancel()
        completionFallback = nil
        finalErrors.removeAll()
        lastAgentMessage = nil
        turnID = nil
        let resolved = Array(pendingRequests.keys)
        pendingRequests.removeAll()
        for key in resolved { onEvent?(.requestResolved(id: key)) }
        guard !isStopping else { return }
        onEvent?(.exited(error: TextCleanup.lastLines(tail)))
    }

    private func policySettings(_ mode: RuntimeMode) -> PolicySettings {
        if configuration.coordinator != nil {
            return PolicySettings(approvalPolicy: "never", sandbox: "read-only", sandboxPolicy: ["type": "readOnly"], reviewer: "user")
        }
        switch mode {
        case .supervised:
            return PolicySettings(approvalPolicy: "untrusted", sandbox: "read-only", sandboxPolicy: ["type": "readOnly"], reviewer: "user")
        case .autoAcceptEdits:
            return PolicySettings(approvalPolicy: "on-request", sandbox: "workspace-write", sandboxPolicy: ["type": "workspaceWrite"], reviewer: "user")
        case .auto:
            return PolicySettings(approvalPolicy: "on-request", sandbox: "workspace-write", sandboxPolicy: ["type": "workspaceWrite"], reviewer: "auto_review")
        case .fullAccess:
            return PolicySettings(approvalPolicy: "never", sandbox: "danger-full-access", sandboxPolicy: ["type": "dangerFullAccess"], reviewer: "user")
        }
    }
}
