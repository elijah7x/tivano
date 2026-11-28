import Foundation

/// Spaces out the starts of ACP agent processes. An agent keeps a store of its own on this
/// Mac (OpenCode's is SQLite), and several starting in the same instant, as a team of heads
/// does, trip over its lock: "database is locked", and a head's first turn is over before
/// it began. A lone start never waits; a batch starts one every `spacing` seconds.
private actor ACPLaunchGate {
    private let spacing: TimeInterval
    private var nextSlot = Date.distantPast

    init(spacing: TimeInterval) {
        self.spacing = spacing
    }

    func wait() async {
        let now = Date.now
        let slot = max(now, nextSlot)
        nextSlot = slot.addingTimeInterval(spacing)
        if slot > now { try? await Task.sleep(for: .seconds(slot.timeIntervalSince(now))) }
    }
}

struct ACPSelectionError: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

/// mcode's `session/set_config_option` for `permissionMode` persists the value into the
/// user's global ~/.minimax/config.yaml, and the CLI has no per-process flag: whatever a
/// Tivano thread last set becomes the terminal mcode default. The guard records the mode
/// mcode reported before Tivano first wrote it — the record survives a crash — and has the
/// last live MiniMax session write it back before its process closes.
@MainActor
private enum MiniMaxPermissionGuard {
    private static let defaultsKey = "miniMaxOriginalPermissionMode"
    private static var live: Set<ObjectIdentifier> = []
    private static var defaults: UserDefaults { CaptureRun.defaults ?? .standard }

    /// The user's mode recorded before Tivano's first write; nil while nothing is owed.
    static var recordedOriginal: String? { defaults.string(forKey: defaultsKey) }

    /// A session's first permission write files the mode mcode reported at session start —
    /// unless a record already exists: a live sibling's original or a dead session's
    /// unrestored one, both still the user's own value.
    static func begin(_ session: ACPSession, reported current: String?) {
        if recordedOriginal == nil, let current {
            defaults.set(current, forKey: defaultsKey)
        }
        live.insert(ObjectIdentifier(session))
    }

    /// Deregisters the session and returns the recorded mode when it was the last live
    /// one; the caller restores it while the connection still answers. When it cannot,
    /// the record stays on file for the next session's write.
    static func end(_ session: ACPSession) -> String? {
        live.remove(ObjectIdentifier(session))
        return live.isEmpty ? recordedOriginal : nil
    }

    static func clear() {
        defaults.removeObject(forKey: defaultsKey)
    }
}

/// Drives Agent Client Protocol agents, including MiniMax Code's independent `mcode acp` CLI.
@MainActor
final class ACPSession: ProviderSession {
    private static let launchGate = ACPLaunchGate(spacing: 1.5)

    var onEvent: ((ProviderEvent) -> Void)?

    private let configuration: SessionConfiguration
    private var process: StdioProcess?
    private var connection: JSONRPCConnection?
    private var eventTask: Task<Void, Never>?
    private var eventQueue: [(@MainActor () async -> Void)?] = []
    private var eventQueueHead = 0
    private var antigravityLogURL: URL?
    private var antigravityLogTailer: AntigravityLogTailer?
    private var antigravityEmittedRetryAttempts: Set<Int> = []
    private var antigravityModelValues: Set<String> = []
    /// Suffixed ids from session/new's `models` (`gemini-4-neon-high`), for session/set_model.
    private var antigravityModelIDs: Set<String> = []
    private var antigravityReportedModels: Set<String> = []
    private var antigravityEffortValues: Set<String> = []
    private var kimiWireTailer: KimiWireTailer?
    private var kimiWireTailerActive = false
    private var kimiWireObserved = false
    private var kimiActiveTasks: [(id: String, description: String)] = [] {
        didSet { updateKimiWireTailerActivity() }
    }
    private var kimiCanAttachNormalTurn = false
    private var kimiUncommittedUserPrompts = 0
    private var kimiActiveWireTurnID: Int? {
        didSet { updateKimiWireTailerActivity() }
    }
    private var kimiStdioTurnIDs: Set<String> = []
    private var kimiDetachedTurnIDs: Set<String> = []
    private var kimiDetachedToolTurns: [String: String] = [:]
    private var kimiDetachedToolLocations: [String: JSONValue] = [:]
    private var kimiAwaitingDetachedTurn = false {
        didSet { updateKimiWireTailerActivity() }
    }
    private var kimiSuppressEmptyTurnFailure = false
    private var kimiLastContinuation: String?
    private var kimiLastTurnReason: String?
    private var kimiLastTurnStopReason: String?
    private var kimiLastTurnErrorCode: String?
    private var kimiLastTurnError: String?
    private var kimiStaleUncommittedTask: Task<Void, Never>?
    private var sessionID: String?
    private var expectedSessionID: String?
    private var isStarting = false
    private var isReady = false
    private var authMethods: [String] = []
    private var canLoadSessions = false
    private var canResumeSessions = false
    private var supportsHTTPMCP = false
    private var isReplaying = false
    private var isStopping = false
    private var runtimeMode: RuntimeMode
    private var messageID: String?
    private var thoughtID: String?
    // Kimi Code answers a failed non-auth turn (quota, rate limit, API or network error)
    // with a bare end_turn and no content, so an empty turn is the only failure signal.
    private var promptProducedOutput = false
    private var counter = 0
    private var pendingPermissions: [String: RPCID] = [:]
    private struct PendingPermissionOptions {
        var validIDs: Set<String>
        var rejectOnceID: String?
        var rejectAlwaysID: String?
    }
    private var pendingPermissionOptions: [String: PendingPermissionOptions] = [:]
    private struct PendingQuestion {
        var rpcID: RPCID
        var form: ACPQuestionForm?
        var permissionOptions: [String: String] = [:]
    }
    private var pendingQuestions: [String: PendingQuestion] = [:]
    private var toolKinds: [String: ToolCall.Kind] = [:]
    private var toolInputs: [String: (title: String, rawInput: JSONValue)] = [:]
    private var promptActive = false {
        didSet {
            updateKimiWireTailerActivity()
            pruneKimiDetachedToolStateIfIdle()
        }
    }
    private var promptPreparing = false
    private var promptGeneration: UUID?
    private var cancelRequested = false
    private var cancelDeadline: Task<Void, Never>?
    private var miniMaxPermissionConfigID: String?
    private var miniMaxPermissionValues: Set<String> = []
    private var currentMiniMaxPermission: String?
    private var miniMaxEffortValues: Set<String> = []
    private var miniMaxHasEmptyVariantBug = false
    /// Probe sessions (catalog/effort discovery) never send prompts and never touch
    /// the persisted permission mode.
    private var appliesMiniMaxPermission = false
    private var miniMaxPermissionGuarded = false
    private var miniMaxRestoreTask: Task<Void, Never>?
    /// Tool calls already routed to the checklist (opencode `todowrite` arrives as a
    /// generic tool_call, not a plan update). Their later updates keep feeding the
    /// same checklist instead of opening new tool rows.
    private var todoToolCallIDs: Set<String> = []

    private var models: [ModelOption] = []
    private var modelConfigID: String?
    private var modeConfigID: String?
    private var effortConfigID: String?
    /// Cursor's Fast toggle (`model_config` / `fast`), when the parameterized picker is on.
    private var fastConfigID: String?
    private var hasModeAPI = false
    private var availableModeIDs: Set<String> = []
    private var planMode: String?
    private var buildMode: String?
    private var currentMode: String?
    private var currentModel: String?
    private var initialDSHModel: String?
    private var dshReportGuardReady = false
    private var dshDegradationWarningSent = false
    private var currentEffort: String?
    private var currentFast: String?
    /// Cursor only exposes effort/fast selectors when the client opts into its parameterized picker.
    private var usesParameterizedModels: Bool { configuration.provider == .cursor }

    init(configuration: SessionConfiguration) {
        self.configuration = configuration
        runtimeMode = configuration.runtimeMode
        models = configuration.modelCatalog
    }

    isolated deinit {
        antigravityLogTailer?.shutDown()
        kimiWireTailer?.shutDown()
        kimiStaleUncommittedTask?.cancel()
        eventQueue.removeAll()
        eventQueueHead = 0
        eventTask?.cancel()
        eventTask = nil
    }

    var isRunning: Bool {
        guard let connection else { return false }
        return !isStopping && !connection.isClosed
    }

    var lastOutputAt: Date? {
        configuration.provider == .antigravity ? process?.lastOutputAt : nil
    }

    private var workingDirectory: String { configuration.workingDirectory.path }

    private func launchArguments(logFileURL: URL?) -> [String] {
        switch configuration.provider {
        case .antigravity:
            antigravityLaunchArguments(logFileURL: logFileURL)
        case .cursor:
            switch configuration.runtimeMode {
            case .auto: ["--auto-review", "acp"]
            case .fullAccess: ["--force", "acp"]
            default: ["acp"]
            }
        case .grok:
            grokLaunchArguments()
        case .dsh:
            [] // Prepared asynchronously through DshCLI.prepareLaunch.
        case .devin:
            // Devin's modes at a glance: auto approves read-only tools, accept-edits
            // adds workspace edits, smart adds model-judged-safe actions, dangerous
            // approves everything. Passed before the subcommand, like its CLI expects.
            switch configuration.runtimeMode {
            case .supervised: ["--permission-mode", "auto", "acp"]
            case .autoAcceptEdits:
                configuration.deniesShell
                    ? ["--permission-mode", "auto", "acp"]
                    : ["--permission-mode", "accept-edits", "acp"]
            case .auto: ["--permission-mode", "smart", "acp"]
            case .fullAccess: ["--permission-mode", "dangerous", "acp"]
            }
        default:
            ["acp"]
        }
    }

    private func grokLaunchArguments() -> [String] {
        var extraDirs: [String] = []
        var seenDirs: Set<String> = [workingDirectory]
        for directory in configuration.additionalDirectories where !directory.isEmpty && seenDirs.insert(directory).inserted {
            extraDirs += ["--add-dir", directory]
        }
        return switch configuration.runtimeMode {
        case .supervised: ["--permission-mode", "default"] + extraDirs + ["agent", "stdio"]
        case .autoAcceptEdits:
            (configuration.deniesShell
                ? ["--permission-mode", "default"]
                : ["--permission-mode", "acceptEdits"]) + extraDirs + ["agent", "stdio"]
        case .auto: ["--permission-mode", "auto"] + extraDirs + ["agent", "stdio"]
        case .fullAccess: extraDirs + ["agent", "--always-approve", "stdio"]
        }
    }

    /// `agy acp` ignores the launch directory without `--add-dir`; Full access is a
    /// launch flag, every other mode is a session mode set after session/new.
    private func antigravityLaunchArguments(logFileURL: URL?) -> [String] {
        var arguments = ["acp", "--add-dir", workingDirectory]
        var seenDirs: Set<String> = [workingDirectory]
        for directory in configuration.additionalDirectories where !directory.isEmpty && seenDirs.insert(directory).inserted {
            arguments += ["--add-dir", directory]
        }
        if let logFileURL {
            arguments += ["--log-file", logFileURL.path]
        }
        if configuration.runtimeMode == .fullAccess {
            arguments.append("--dangerously-skip-permissions")
        }
        return arguments
    }

    func start() async throws -> String {
        try await start(applyingSelection: true)
    }

    private func start(applyingSelection: Bool) async throws -> String {
        if isReady, !isStopping, let connection, !connection.isClosed, let sessionID { return sessionID }
        guard !isStarting, connection == nil, !isStopping else { throw ProviderError.notRunning }
        isStarting = true
        defer { isStarting = false }
        appliesMiniMaxPermission = applyingSelection
        guard var executable = configuration.executable else { throw ProviderError.notInstalled(configuration.provider) }
        let logFileURL = configuration.provider == .antigravity ? AntigravitySession.makeLogFileURL() : nil
        antigravityLogURL = logFileURL
        var arguments = launchArguments(logFileURL: logFileURL)
        var environment = configuration.environment
        var launchPlan: DshLaunchPlan?
        var processStarted = false
        defer { if !processStarted { launchPlan?.cleanup() } }
        if configuration.provider == .dsh {
            if applyingSelection {
                environment["DSH_PERMISSION_MODE"] = DshCLI.permissionMode(for: configuration.runtimeMode)
            }
            let plan = try await DshCLI.prepareLaunch(executable: executable, mode: configuration.dshMode, delegationOff: configuration.hydra != nil || configuration.isHydraHead, environment: environment, finalReport: configuration.dshFinalReport)
            launchPlan = plan
            executable = plan.executable
            arguments = plan.arguments
            environment = plan.environment
        }
        await Self.launchGate.wait()
        try Task.checkCancellation()
        guard !isStopping else { throw ProviderError.notRunning }
        let process = StdioProcess(
            executable: executable,
            arguments: arguments,
            directory: configuration.workingDirectory,
            environment: environment,
            rejectsInvalidJSON: configuration.provider == .minimaxCode
        )
        let connection = JSONRPCConnection(process: process, sendsVersion: true, strictResponses: configuration.provider == .minimaxCode)
        connection.onNotification = { [weak self] method, params in
            self?.enqueueEvent { [weak self] in
                await self?.handleNotification(method, params)
            }
        }
        connection.onRequest = { [weak self] id, method, params in
            self?.enqueueEvent { [weak self] in
                self?.handleRequest(id, method, params)
            }
        }
        connection.onClose = { [weak self] tail in
            self?.enqueueEvent { [weak self] in
                self?.handleClose(tail)
            }
        }
        self.process = process
        self.connection = connection
        defer {
            if !isReady {
                antigravityLogTailer?.shutDown()
                antigravityLogTailer = nil
                kimiWireTailer?.shutDown()
                kimiWireTailer = nil
                connection.onNotification = nil
                connection.onRequest = nil
                connection.onClose = nil
                connection.close()
                sessionID = nil
                expectedSessionID = nil
            }
        }
        try connection.start()
        processStarted = true
        launchPlan?.releaseAfterExit(of: process)
        if configuration.provider == .antigravity, let logFileURL {
            antigravityLogTailer?.shutDown()
            antigravityLogTailer = AntigravityLogTailer(url: logFileURL) { [weak self] line in
                guard let retry = AntigravitySession.parseRetryDetails(line) else { return }
                Task { @MainActor [weak self] in
                    self?.emitAntigravityRetryNotice(attempt: retry.attempt, reason: retry.reason, labelKey: retry.labelKey)
                }
            }
        }

        let initialized: JSONValue
        do {
            initialized = try await deadlineRequest(connection, "initialize", [
                "protocolVersion": 1,
                "clientCapabilities": clientCapabilities,
                "clientInfo": ["name": "tivano", "title": "Tivano", "version": .string(AppInfo.version)],
            ])
        } catch {
            if configuration.provider == .antigravity, !(error is CancellationError) {
                throw Self.antigravityStartError(error, tail: process.errorTail)
            }
            throw error
        }
        if configuration.provider == .minimaxCode {
            guard initialized["protocolVersion"]?.int == 1,
                  initialized["agentInfo"]?["name"]?.string == "minimax-code" else {
                throw ProviderError.failed(AppText.localized("MiniMax Code returned an unsupported ACP handshake."))
            }
            // 0.6.12's Token Plan route rejects advertised empty variants with
            // "Invalid model reasoning"; its API-key route accepts them.
            if initialized["agentInfo"]?["version"]?.string == "0.6.12",
               let snapshot = try? await Shell.run(executable, ["provider", "list", "--json"], environment: environment, timeout: 20),
               snapshot.succeeded, let root = JSONValue.parse(snapshot.stdout) {
                miniMaxHasEmptyVariantBug = root["minimaxModelSource"]?.string == "token_plan"
            }
        }
        canLoadSessions = initialized["agentCapabilities"]?["loadSession"]?.bool ?? false
        canResumeSessions = initialized["agentCapabilities"]?["sessionCapabilities"]?["resume"]
            .map { !$0.isNull && $0.bool != false } ?? false
        supportsHTTPMCP = initialized["agentCapabilities"]?["mcpCapabilities"]?["http"]?.bool ?? false
        authMethods = (initialized["authMethods"]?.array ?? []).compactMap { $0["id"]?.string }
        if let state = initialized["_meta"]?["modelState"] { applyModels(state) }

        let session: JSONValue
        do {
            session = try await openSession(connection)
        } catch let error as RPCError where configuration.provider != .minimaxCode
            && error.message.localizedCaseInsensitiveContains("auth") && !authMethods.isEmpty
            && !(configuration.provider == .dsh && configuration.resumeID != nil) {
            if configuration.provider == .kimi { throw Self.kimiLoginRequired }
            // Their authenticate opens a browser sign-in: a model probe or warm-up must not
            // pop one up unasked. The user signs in from Settings when they choose to.
            if configuration.provider == .cursor || configuration.provider == .grok {
                throw Self.browserLoginRequired(configuration.provider)
            }
            if configuration.provider == .antigravity {
                let methodID = authMethods.contains("oauth-personal") ? "oauth-personal" : authMethods[0]
                do {
                    _ = try await deadlineRequest(connection, "authenticate", ["methodId": .string(methodID)])
                } catch {
                    if error is CancellationError { throw error }
                    // Map startup deadlines to the retryable timeout message while keeping loginHint inline.
                    if error is SessionDeadlineError {
                        throw Self.antigravityStartError(error, tail: process.errorTail)
                    }
                    let evidence = Self.antigravityErrorText(error, tail: process.errorTail)
                    throw ProviderError.failed(AntigravitySession.loginHint(in: evidence) ?? error.localizedDescription)
                }
                do {
                    session = try await openSession(connection)
                } catch {
                    if error is CancellationError { throw error }
                    throw Self.antigravityStartError(error, tail: process.errorTail)
                }
            } else {
                _ = try await deadlineRequest(connection, "authenticate", ["methodId": .string(authMethods[0])])
                session = try await openSession(connection)
            }
        } catch {
            if configuration.provider == .antigravity, !(error is CancellationError) {
                throw Self.antigravityStartError(error, tail: process.errorTail)
            }
            throw error
        }
        applySessionState(session)
        if configuration.provider == .minimaxCode {
            // The CLI can inherit auto/bypass from its own config. Never send a prompt
            // until this process has acknowledged the permission mode Tivano selected.
            try await applyMiniMaxPermissions()
        }
        if applyingSelection {
            try await applySelection(
                model: configuration.model,
                effort: configuration.effort,
                fastMode: configuration.fastMode,
                interaction: configuration.interactionMode
            )
        }
        guard let sessionID else {
            throw ProviderError.failed(String(format: AppText.localized("%@ did not start a session."), configuration.provider.displayName))
        }
        if configuration.provider == .kimi, applyingSelection {
            startKimiWireTailer(sessionID: sessionID, environment: environment)
        }
        try Task.checkCancellation()
        guard !isStopping, !connection.isClosed else { throw ProviderError.notRunning }
        isReady = true
        if let warning = launchPlan?.warning, !dshDegradationWarningSent {
            dshDegradationWarningSent = true
            onEvent?(.notice(Notice(level: .warning, message: warning)))
        }
        return sessionID
    }

    /// Cursor hides effort and Fast behind an undocumented `_meta` flag; without it the
    /// agent only returns one baked-in variant per model and rejects any other effort.
    private var clientCapabilities: JSONValue {
        var capabilities: [String: JSONValue] = [
            "fs": ["readTextFile": false, "writeTextFile": false],
            "terminal": false,
        ]
        if usesParameterizedModels {
            capabilities["_meta"] = ["parameterizedModelPicker": true]
        }
        if configuration.provider == .kimi || configuration.provider == .minimaxCode || configuration.provider == .antigravity {
            capabilities["elicitation"] = ["form": [:]]
        }
        return .object(capabilities)
    }

    func send(_ input: TurnInput) async throws {
        if configuration.provider == .minimaxCode {
            guard !promptActive else { throw ProviderError.failed(AppText.localized("MiniMax Code already has an active turn.")) }
            guard input.images.isEmpty else {
                throw ProviderError.failed(AppText.localized("Image attachments are not enabled for MiniMax Code in Tivano."))
            }
            guard !input.isFinalReport else {
                throw ProviderError.failed(AppText.localized("Tool-free reporting is not enabled for MiniMax Code in Tivano."))
            }
        }
        if configuration.provider == .dsh, input.isFinalReport || configuration.dshFinalReport {
            guard input.isFinalReport, configuration.dshFinalReport, dshReportGuardReady else {
                throw ProviderError.failed(AppText.localized("DeepSeek Harness could not enable tool-free reporting. Update DeepSeek Harness and try again."))
            }
        }
        guard isReady, !isStopping else { throw ProviderError.notRunning }
        guard let connection, !connection.isClosed, let sessionID else { throw ProviderError.notRunning }
        guard !promptActive else { throw ProviderError.notRunning }
        let generation = UUID()
        promptGeneration = generation
        promptActive = true
        promptPreparing = true
        cancelRequested = false
        runtimeMode = input.runtimeMode
        guard continuePromptPreparation(generation) else { return }
        do {
            try await applySelection(
                model: input.model,
                effort: input.effort,
                fastMode: input.fastMode,
                interaction: input.interactionMode,
                generation: generation
            )
        } catch {
            guard continuePromptPreparation(generation) else { return }
            promptActive = false
            promptPreparing = false
            promptGeneration = nil
            throw error
        }
        guard continuePromptPreparation(generation) else { return }
        let images = await Attachment.base64Images(input.images)
        guard continuePromptPreparation(generation) else { return }
        var prompt: [JSONValue] = [["type": "text", "text": .string(input.text)]]
        for (image, base64) in images {
            prompt.append(["type": "image", "mimeType": .string(image.mimeType), "data": .string(base64)])
        }
        messageID = nil
        thoughtID = nil
        promptProducedOutput = false
        promptPreparing = false
        antigravityEmittedRetryAttempts.removeAll()
        antigravityLogTailer?.setTurnActive(true)
        beginKimiPrompt()
        onEvent?(.turnStarted(providerTurnID: nil))
        Task { [weak self] in
            guard let self, self.promptGeneration == generation, self.promptActive, !self.isStopping else { return }
            if self.cancelRequested {
                self.finishPrompt("cancelled", error: nil, generation: generation)
                return
            }
            do {
                let result = try await connection.request("session/prompt", [
                    "sessionId": .string(sessionID),
                    "prompt": .array(prompt),
                ])
                // Updates sent before the reply are still queued; drain them so the
                // empty-turn check sees the turn's output.
                await self.eventTask?.value
                if await self.deferKimiPromptCompletion(stopReason: result["stopReason"]?.string, generation: generation) {
                    return
                }
                self.finishPrompt(result["stopReason"]?.string, error: nil, generation: generation, usage: result["usage"])
            } catch {
                self.noteKimiPromptError()
                self.finishPrompt(nil, error: error, generation: generation)
            }
        }
    }

    private func continuePromptPreparation(_ generation: UUID) -> Bool {
        guard promptGeneration == generation, promptActive, !isStopping else { return false }
        if Task.isCancelled || cancelRequested {
            stop()
            onEvent?(.turnCompleted(status: .interrupted, error: nil))
            return false
        }
        return true
    }

    func interrupt() async {
        guard promptActive, let connection, let sessionID else { return }
        cancelRequested = true
        if promptPreparing {
            // Selection RPCs may still be changing the CLI. Retire it before another
            // turn can start, and let the stale preparation unwind without events.
            stop()
            onEvent?(.turnCompleted(status: .interrupted, error: nil))
            return
        }
        let generation = promptGeneration
        for (key, id) in pendingPermissions {
            connection.respond(to: id, result: ["outcome": ["outcome": "cancelled"]])
            onEvent?(.requestResolved(id: key))
        }
        pendingPermissions.removeAll()
        cancelQuestions(connection)
        connection.notify("session/cancel", ["sessionId": .string(sessionID)])
        if interruptKimiDetachedTurn(generation: generation) { return }
        cancelDeadline?.cancel()
        cancelDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.promptGeneration == generation, self.promptActive, self.cancelRequested else { return }
            // A silent agent must not leave this task's process tree behind.
            self.connection?.close()
        }
    }

    func compact() async throws {
        throw ProviderError.failed(String(format: AppText.localized("%@ compacts its own context."), configuration.provider.displayName))
    }

    func resolveApproval(_ requestID: String, optionID: String) {
        resolveApproval(requestID, optionID: optionID, delivered: { _ in })
    }

    func resolveApproval(_ requestID: String, optionID: String, delivered: @escaping @MainActor (Bool) -> Void) {
        guard !isStopping, let connection, !connection.isClosed, let id = pendingPermissions[requestID] else {
            delivered(false)
            return
        }
        let advertised = pendingPermissionOptions[requestID] ?? PendingPermissionOptions(validIDs: [], rejectOnceID: nil, rejectAlwaysID: nil)
        guard let outcome = Self.permissionOutcome(for: optionID, advertised: advertised) else {
            delivered(false)
            return
        }
        connection.respond(to: id, result: outcome) { [weak self] succeeded in
            if succeeded, let self, self.pendingPermissions.removeValue(forKey: requestID) != nil {
                self.pendingPermissionOptions.removeValue(forKey: requestID)
                self.onEvent?(.requestResolved(id: requestID))
            }
            delivered(succeeded)
        }
    }

    private static func isDeclineSentinel(_ optionID: String) -> Bool {
        switch optionID.lowercased() {
        case "decline", "deny", "cancel", "reject", "reject_once": true
        default: false
        }
    }

    private static func permissionOutcome(
        for optionID: String,
        advertised: PendingPermissionOptions
    ) -> JSONValue? {
        if advertised.validIDs.contains(optionID) {
            let selected: JSONValue = ["outcome": ["outcome": "selected", "optionId": .string(optionID)]]
            return selected
        }
        if isDeclineSentinel(optionID) {
            if let rejectID = advertised.rejectOnceID ?? advertised.rejectAlwaysID {
                let rejected: JSONValue = ["outcome": ["outcome": "selected", "optionId": .string(rejectID)]]
                return rejected
            }
            let cancelled: JSONValue = ["outcome": ["outcome": "cancelled"]]
            return cancelled
        }
        return nil
    }

    func answerQuestion(_ requestID: String, answers: [String: [String]]) {
        answerQuestion(requestID, answers: answers, delivered: { _ in })
    }

    func answerQuestion(_ requestID: String, answers: [String: [String]], delivered: @escaping @MainActor (Bool) -> Void) {
        guard !isStopping, let connection, !connection.isClosed, let pending = pendingQuestions[requestID] else {
            delivered(false)
            return
        }
        let response: JSONValue
        if answers.values.allSatisfy({ $0.isEmpty }) {
            response = pending.form == nil ? ["outcome": ["outcome": "cancelled"]] : ["action": "cancel"]
        } else if let form = pending.form {
            guard let accepted = form.response(answers: answers) else { delivered(false); return }
            response = accepted
        } else {
            guard let selected = answers["q0"]?.first, let optionID = pending.permissionOptions[selected] else {
                delivered(false)
                return
            }
            response = ["outcome": ["outcome": "selected", "optionId": .string(optionID)]]
        }
        connection.respond(to: pending.rpcID, result: response) { [weak self] succeeded in
            if succeeded, self?.pendingQuestions.removeValue(forKey: requestID) != nil {
                self?.onEvent?(.requestResolved(id: requestID))
            }
            delivered(succeeded)
        }
    }

    private func cancelQuestions(_ connection: JSONRPCConnection) {
        for (key, pending) in pendingQuestions {
            let response: JSONValue = pending.form == nil
                ? ["outcome": ["outcome": "cancelled"]] : ["action": "cancel"]
            connection.respond(to: pending.rpcID, result: response)
            onEvent?(.requestResolved(id: key))
        }
        pendingQuestions.removeAll()
    }

    func stopAndWait(timeout: TimeInterval) async {
        let connection = connection
        stop()
        await miniMaxRestoreTask?.value
        miniMaxRestoreTask = nil
        await connection?.closeAndWait(timeout: timeout)
        await eventTask?.value
    }

    func stop() {
        isStopping = true
        promptGeneration = nil
        promptActive = false
        promptPreparing = false
        cancelDeadline?.cancel()
        cancelDeadline = nil
        antigravityLogTailer?.shutDown()
        antigravityLogTailer = nil
        antigravityEmittedRetryAttempts.removeAll()
        shutDownKimiWire(clearBackgroundTasks: true)
        if miniMaxPermissionGuarded {
            miniMaxPermissionGuarded = false
            if let original = MiniMaxPermissionGuard.end(self) {
                if original == currentMiniMaxPermission {
                    MiniMaxPermissionGuard.clear()
                } else if let connection, !connection.isClosed {
                    // The last live session puts the user's mode back while its CLI
                    // still answers; a dead one keeps the record for the next session.
                    miniMaxRestoreTask = Task { [weak self] in
                        await self?.restoreMiniMaxPermission(original)
                        connection.close()
                    }
                }
            }
        }
        // An in-flight restore owns the close, so a repeated stop leaves it to finish.
        guard miniMaxRestoreTask == nil else { return }
        connection?.close()
    }

    private func emitAntigravityRetryNotice(attempt: Int, reason: String, labelKey: String) {
        guard promptActive, !isStopping else { return }
        guard antigravityEmittedRetryAttempts.insert(attempt).inserted else { return }
        onEvent?(.notice(AntigravitySession.retryNotice(attempt: attempt, reason: reason, labelKey: labelKey)))
    }

    private static func antigravityErrorText(_ error: Error, tail: String = "") -> String {
        var candidates: [String] = [error.localizedDescription]
        if let rpc = error as? RPCError, let data = rpc.data {
            candidates.append(contentsOf: [
                data.string,
                data["details"]?.string,
                data["detail"]?.string,
                data["message"]?.string,
                data.compactString,
            ].compactMap { $0 })
        }
        candidates.append(tail)
        // RPCError.data fields often repeat error.localizedDescription; drop blanks and duplicates before joining.
        var seen = Set<String>()
        var parts: [String] = []
        for raw in candidates {
            let trimmed = raw.trimmed
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            parts.append(trimmed)
        }
        return parts.joined(separator: "\n")
    }

    private static func isUnsupportedOldAgy(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("unknown command") || lowered.contains("unknown subcommand") || lowered.contains("unrecognized command") {
            return lowered.contains("acp") || lowered.contains("agy") || lowered.contains("usage")
        }
        if lowered.contains("invalid command") && lowered.contains("acp") {
            return true
        }
        if lowered.contains("usage:") && (lowered.contains("agy") || lowered.contains("available commands") || lowered.contains("--input-format")) {
            return true
        }
        if lowered.contains("run 'agy --help'") || lowered.contains("run \"agy --help\"") {
            return true
        }
        return false
    }

    private static func antigravityStartError(_ error: Error, tail: String) -> Error {
        // Reuse the localized timeout key recognized by isTransientFailure so slow starts retry.
        if error is SessionDeadlineError {
            return ProviderError.failed(AppText.localized("Antigravity did not finish starting in time."))
        }
        let evidence = antigravityErrorText(error, tail: tail)
        if isUnsupportedOldAgy(evidence) {
            return ProviderError.failed(AppText.localized("Antigravity needs agy 1.5.0 or later for Tivano chats. Update the Antigravity CLI and try again."))
        }
        if let hint = AntigravitySession.loginHint(in: evidence) {
            return ProviderError.failed(hint)
        }
        return error
    }

    /// Best-effort write of the user's own mode before the session's process closes,
    /// bounded so a stuck CLI cannot hold stop. Cleared only when mcode confirms it;
    /// a failure keeps the record for the next session to restore.
    private func restoreMiniMaxPermission(_ original: String) async {
        guard let id = miniMaxPermissionConfigID, miniMaxPermissionValues.contains(original) else { return }
        if (try? await withDeadline(seconds: 2, provider: configuration.provider.displayName, operation: "session/set_config_option") {
            try await self.setConfigOption(id, value: original)
        }) != nil {
            MiniMaxPermissionGuard.clear()
        }
    }

    private static func browserLoginRequired(_ provider: ProviderKind) -> ProviderError {
        .failed(String(format: AppText.localized("Sign in to %@ in Settings › Provider management, then try again."), provider.displayName))
    }

    private static var kimiLoginRequired: ProviderError {
        .failed(AppText.localized("Sign in to Kimi Code with `kimi login`, then try again."))
    }

    private static var dshAPIKeyRequired: ProviderError {
        .failed(AppText.localized("DeepSeek Harness needs a signed-in DeepSeek account or a DeepSeek API key. Sign in with the DeepSeek Harness app, or add a key in Settings › Provider management › DeepSeek."))
    }

    private static var miniMaxAuthenticationRequired: ProviderError {
        .failed(AppText.localized("MiniMax Code requires authentication for its selected route. Check the MiniMax Code authentication status in Settings."))
    }

    /// dsh's ACP bridge reports failures as -32603 "Internal error": a bridge-known
    /// cause trails the prefix in `message`, and the SDK's generic `errorToResult`
    /// leaves bare "Internal error" with the real reason in `error.data.details`.
    private static func dshFailure(_ error: Error) -> String {
        guard let rpc = error as? RPCError else { return error.localizedDescription }
        if rpc.message.localizedCaseInsensitiveContains("no API key for provider route") {
            return dshAPIKeyRequired.localizedDescription
        }
        guard rpc.message == "Internal error", let data = rpc.data else { return error.localizedDescription }
        let candidates = [data.string, data["details"]?.string, data["detail"]?.string,
                          data["message"]?.string, data.compactString]
        if let detail = candidates.compactMap({ $0?.trimmed }).first(where: { !["", "{}", "[]", "null", "\"\""].contains($0) }) {
            return "Internal error: \(detail)"
        }
        return error.localizedDescription
    }

    // dsh can dispose its ACP plugin while the process and pipe stay alive; only a new process recovers.
    private static func isDshBridgeDisposed(_ error: Error) -> Bool {
        guard let rpc = error as? RPCError else { return false }
        return [rpc.message, rpc.data?.string, rpc.data?["details"]?.string,
                rpc.data?["detail"]?.string, rpc.data?["message"]?.string]
            .compactMap { $0 }
            .contains { $0.localizedCaseInsensitiveContains("ACP bridge has been disposed") }
    }

    /// The installed 0.6.12 ACP authenticate method checks the CLI's selected route,
    /// including BYOK; passing that gate is not proof that a model accepted the key.
    static func minimaxCodeAuthentication(executable: URL, environment: [String: String]) async -> (auth: ProviderStatus.Auth, message: String) {
        let process = StdioProcess(executable: executable, arguments: ["acp"], directory: FileManager.default.temporaryDirectory,
                                   environment: environment, rejectsInvalidJSON: true)
        let connection = JSONRPCConnection(process: process, sendsVersion: true, strictResponses: true)
        defer { connection.close() }
        do {
            // The documented snapshot exposes credential-presence metadata, not raw keys.
            // An unsigned OAuth route must not override a configured BYOK route.
            let snapshot = try await Shell.run(executable, ["provider", "list", "--json"], environment: environment, timeout: 20)
            guard snapshot.succeeded, let root = JSONValue.parse(snapshot.stdout),
                  let providers = root["providers"]?.array else {
                return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
            }
            let active = providers.first { $0["kind"]?.string == "custom" && $0["active"]?.bool == true }
                ?? providers.first { $0["active"]?.bool == true }
            if active?["kind"]?.string == "minimax-api-key" || active?["kind"]?.string == "custom" {
                guard let hasKey = active?["hasApiKey"]?.bool else {
                    return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
                }
                return hasKey
                    ? (.unknown, AppText.localized("API-key route selected in mcode · key present, server authentication not verified"))
                    : (.signedOut, AppText.localized("The selected API-key route has no key. Configure it with mcode provider set-minimax-key; mcode login is for the separate Token Plan route."))
            }
            guard active?["kind"]?.string == "minimax-oauth" else {
                return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
            }
            try connection.start()
            return try await withDeadline(seconds: 30, provider: "MiniMax Code", operation: "authenticate") {
                let initialized = try await connection.request("initialize", ["protocolVersion": 1, "clientCapabilities": [:]])
                guard initialized["protocolVersion"]?.int == 1,
                      initialized["agentInfo"]?["name"]?.string == "minimax-code" else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an unsupported ACP handshake."))
                }
                let result = try await connection.request("authenticate", ["methodId": "minimax-code-login"])
                guard result.object != nil else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                }
                return (.unknown, AppText.localized("Token Plan route selected in mcode · local sign-in available, server authentication not verified"))
            }
        } catch let error as RPCError where error.code == -32000 && error.message.localizedCaseInsensitiveContains("authentication required") {
            return (.signedOut, AppText.localized("The selected Token Plan route needs sign-in. Run mcode login; Global accounts use mcode login --region global."))
        } catch {
            return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
        }
    }

    static func authStatus(provider: ProviderKind, executable: URL, environment: [String: String]) async -> ProviderStatus.Auth {
        var launchPlan: DshLaunchPlan?
        var processStarted = false
        defer { if !processStarted { launchPlan?.cleanup() } }
        do {
            let plan: DshLaunchPlan
            if provider == .dsh {
                plan = try await DshCLI.prepareLaunch(executable: executable, mode: .standard, delegationOff: false, environment: environment)
            } else {
                plan = DshLaunchPlan(executable: executable, arguments: ["acp"], environment: environment, ownedDirectory: nil)
            }
            launchPlan = plan
            let process = StdioProcess(executable: plan.executable, arguments: plan.arguments, directory: FileManager.default.temporaryDirectory, environment: plan.environment)
            let connection = JSONRPCConnection(process: process, sendsVersion: true)
            defer { connection.close() }
            try connection.start()
            processStarted = true
            plan.releaseAfterExit(of: process)
            _ = try await withDeadline(seconds: 20, provider: provider.displayName, operation: "authenticate") {
                _ = try await connection.request("initialize", ["protocolVersion": 1, "clientCapabilities": [:]])
                return try await connection.request("authenticate", ["methodId": "login"])
            }
            return .signedIn(nil)
        } catch let error as RPCError where error.code == -32000 && error.message.localizedCaseInsensitiveContains("auth") {
            return .signedOut
        } catch {
            return .unknown
        }
    }

    // MARK: - Catalog

    static func probeModels(provider: ProviderKind, executable: URL, environment: [String: String]) async throws -> [ModelOption] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tivano-catalog", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let session = ACPSession(configuration: SessionConfiguration(
            provider: provider,
            executable: executable,
            workingDirectory: directory,
            environment: environment,
            runtimeMode: .supervised,
            interactionMode: .build
        ))
        defer { session.stop() }
        return try await withDeadline(seconds: 180, provider: provider.displayName, operation: "probeModels") {
            _ = try await session.start(applyingSelection: false)
            if provider == .minimaxCode {
                try await session.probeMiniMaxModelEfforts()
            } else {
                try await session.probeModelEfforts()
            }
            let models = session.models
            if provider == .minimaxCode { await session.stopAndWait(timeout: 5) }
            return models
        }
    }

    // MARK: - Session state

    private func deadlineRequest(_ connection: JSONRPCConnection, _ method: String, _ params: JSONValue) async throws -> JSONValue {
        let timeout: Int
        if configuration.provider == .antigravity,
           ["initialize", "authenticate", "session/new", "session/resume"].contains(method) {
            timeout = 90
        } else {
            timeout = 45
        }
        do {
            return try await withDeadline(seconds: timeout, provider: configuration.provider.displayName, operation: method) {
                try await connection.request(method, params)
            }
        } catch let error as RPCError where configuration.provider == .minimaxCode {
            throw ProviderError.failed(Self.miniMaxFailure(error, operation: method))
        } catch let error as RPCError where configuration.provider == .dsh {
            if Self.isDshBridgeDisposed(error) { stop() }
            throw ProviderError.failed(Self.dshFailure(error))
        }
    }

    // 0.6.12 wraps ordinary exceptions in error.data.details. Never display that
    // arbitrary text (or stderr); only classify known causes into fixed messages.
    private static func miniMaxFailure(_ error: RPCError, operation: String) -> String {
        let evidence = [error.message, error.data?["details"]?.string,
                        error.data?["message"]?.string, error.data?["code"]?.string]
            .compactMap { $0 }.joined(separator: "\n").lowercased()
        let reason: String
        if error.code == -32000 && error.message.localizedCaseInsensitiveContains("authentication required") {
            reason = miniMaxAuthenticationRequired.localizedDescription
        } else if evidence.contains("auth.login_required") {
            reason = AppText.localized("MiniMax Code requires authentication for its selected route. Check the MiniMax Code authentication status in Settings.")
        } else if error.data?["details"]?.string == "Invalid model reasoning" {
            reason = AppText.localized("This MiniMax Code version rejected the model variant. Choose a thinking variant, or update MiniMax Code.")
        } else if evidence.contains("econnrefused") || evidence.contains("enotfound")
                    || evidence.contains("fetch failed") || evidence.contains("etimedout") {
            reason = AppText.localized("MiniMax Code could not reach its service. Check the CLI network and proxy settings.")
        } else {
            reason = AppText.localized("MiniMax Code could not complete this operation. This error does not establish that you are signed out. Check the CLI diagnostics for details.")
        }
        return String(format: AppText.localized("MiniMax Code failed during %@ (ACP %d). %@"), operation, error.code, reason)
    }

    private func openSession(_ connection: JSONRPCConnection) async throws -> JSONValue {
        // The connected servers ride into every new session through ACP's own field,
        // HTTP ones directly where the agent says it speaks HTTP MCP, else through `mcp-remote`.
        let (servers, skipped) = MCPProviderConfig.acpServers(allowsHTTP: supportsHTTPMCP)
        if !skipped.isEmpty {
            onEvent?(.notice(Notice(level: .warning, message: String(format: AppText.localized("MCP servers skipped for this session because their command was not found on PATH: %@"), skipped.joined(separator: ", ")))))
        }
        return try await openSession(connection, servers: servers)
    }

    private func openSession(_ connection: JSONRPCConnection, servers: JSONValue) async throws -> JSONValue {
        let base: [String: JSONValue] = ["cwd": .string(workingDirectory), "mcpServers": servers]
        if let resumeID = configuration.resumeID {
            expectedSessionID = resumeID
            defer { expectedSessionID = nil }
            var params = base
            params["sessionId"] = .string(resumeID)
            if configuration.provider == .dsh || configuration.provider == .antigravity {
                guard canResumeSessions else {
                    throw ProviderError.failed(AppText.localized("This ACP agent cannot resume the original session."))
                }
                let result = try await deadlineRequest(connection, "session/resume", .object(params))
                sessionID = result["sessionId"]?.string ?? resumeID
                return result
            } else {
                guard canLoadSessions else {
                    throw ProviderError.failed(AppText.localized("This ACP agent cannot resume the original session."))
                }
                isReplaying = true
                defer { isReplaying = false }
                let result = try await deadlineRequest(connection, "session/load", .object(params))
                sessionID = resumeID
                return result
            }
        }
        let result = try await deadlineRequest(connection, "session/new", .object(base))
        sessionID = result["sessionId"]?.string
        return result
    }

    private func applySessionState(_ state: JSONValue) {
        if configuration.provider != .dsh, let modes = state["modes"], !modes.isNull {
            hasModeAPI = true
            currentMode = modes["currentModeId"]?.string
            resolveModes((modes["availableModes"]?.array ?? []).compactMap { $0["id"]?.string })
        }
        if let modelState = state["models"], !modelState.isNull { applyModels(modelState) }
        if let options = state["configOptions"]?.array { applyConfigOptions(options) }
    }

    private func probeMiniMaxModelEfforts() async throws {
        guard let original = currentModel else { return }
        var discovered = models
        // 0.6.12 carries the previous model's effort into a new selection, which
        // can hide the next model's control. Probe each in a fresh session.
        for index in discovered.indices where discovered[index].id != original {
            try Task.checkCancellation()
            let probe = ACPSession(configuration: configuration)
            do {
                _ = try await probe.start(applyingSelection: false)
                guard let configID = probe.modelConfigID else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                }
                let id = discovered[index].id
                try await probe.setConfigOption(configID, value: id)
                guard probe.currentModel == id, let option = probe.models.first(where: { $0.id == id }) else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                }
                discovered[index].efforts = option.efforts
                discovered[index].defaultEffort = option.defaultEffort
                await probe.stopAndWait(timeout: 5)
            } catch {
                await probe.stopAndWait(timeout: 5)
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                NSLog("MiniMax effort probe failed for %@: %@", discovered[index].id, error.localizedDescription)
            }
        }
        models = discovered
    }

    /// Cursor and OpenCode report the effort scale of the current model only (the
    /// `thought_level` config option in each reply), so the catalog probe walks the
    /// list: each model without a scale yet is made current in turn and its scale
    /// read off the reply, and the model the session started on is put back. Models
    /// that arrived with a scale (Grok lists them in `_meta.reasoningEfforts`) are
    /// skipped by the `where` filter. A provider that names its variants (Devin) has its
    /// scale in the names and no effort option to read, so it is not walked at all.
    private func probeModelEfforts() async throws {
        guard let modelConfigID, !configuration.provider.namesModelVariants,
              let original = configuration.provider == .dsh ? (models.first(where: \.isDefault)?.id ?? currentModel) : currentModel else { return }
        for model in models where model.efforts.isEmpty {
            try Task.checkCancellation()
            do {
                try await setConfigOption(modelConfigID, value: model.id)
                currentModel = model.id
            } catch {
                // The scale walk refines a list already reported: a switch the agent
                // rejects or times out loses one model's levels, never the list.
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                NSLog("%@ effort probe failed for %@: %@", configuration.provider.displayName, model.id, error.localizedDescription)
                continue
            }
        }
        if !sameSelectedModel(original, currentModel) {
            // The probe session is discarded right after, so a rejected restore costs
            // nothing but the models already listed must not be thrown away with it.
            do {
                try await setConfigOption(modelConfigID, value: original)
                currentModel = original
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                NSLog("%@ effort probe could not restore %@: %@", configuration.provider.displayName, original, error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        if configuration.provider != .dsh {
            models = models.map { model in
                var model = model
                model.isDefault = sameSelectedModel(model.id, original)
                return model
            }
        }
        onEvent?(.models(models, current: currentModel))
    }

    private func resolveModes(_ ids: [String]) {
        availableModeIDs = Set(ids)
        planMode = ids.first { $0 == "plan" }
        buildMode = ids.first { ["agent", "build", "code", "default"].contains($0) }
            ?? ids.first { $0 != "plan" && $0 != "ask" }
    }

    private func applyModels(_ state: JSONValue) {
        let current = state["currentModelId"]?.string.map { configuration.provider == .minimaxCode ? $0 : Self.baseModelID($0) }
        currentModel = current ?? currentModel
        if configuration.provider == .antigravity {
            antigravityModelIDs = Set((state["availableModels"]?.array ?? []).compactMap { $0["modelId"]?.string })
            return
        }
        let list = (state["availableModels"]?.array ?? []).compactMap { entry -> ModelOption? in
            guard let rawID = entry["modelId"]?.string else { return nil }
            let id = usesParameterizedModels ? Self.baseModelID(rawID) : rawID
            let efforts = entry["_meta"]?["reasoningEfforts"]?.array ?? []
            return ModelOption(
                id: id,
                name: entry["name"]?.string ?? id,
                detail: entry["description"]?.string,
                efforts: ModelOption.orderedEfforts(efforts.compactMap { $0["value"]?.string }),
                defaultEffort: efforts.first { $0["default"]?.bool == true }?["value"]?.string,
                isDefault: id == current
            )
        }
        guard !list.isEmpty else { return }
        models = configuration.provider.namesModelVariants ? ModelFamilies.collapsed(list) : list
        onEvent?(.models(models, current: currentModel))
    }

    private func applyConfigOptions(_ options: [JSONValue]) {
        var efforts: [String] = []
        var hasFast = false
        let previousModels = models
        if configuration.provider == .minimaxCode {
            // ACP config_option_update replaces the complete option list.
            modelConfigID = nil
            currentModel = nil
            currentEffort = nil
            models = []
            miniMaxPermissionConfigID = nil
            miniMaxPermissionValues = []
            currentMiniMaxPermission = nil
            miniMaxEffortValues = []
        }
        if configuration.provider == .antigravity {
            antigravityEffortValues = []
            currentEffort = nil
        }
        effortConfigID = nil
        fastConfigID = nil
        for option in options {
            guard let id = option["id"]?.string else { continue }
            if configuration.provider == .minimaxCode, option["type"]?.string != "select" { continue }
            let values = Self.flatten(option["options"]?.array ?? [])
            let current = option["currentValue"]?.string
            let category = id == "model" || id == "reasoning_effort" ? id : option["category"]?.string ?? id
            switch category {
            case "_permission" where configuration.provider == .minimaxCode && id == "permissionMode":
                miniMaxPermissionConfigID = id
                miniMaxPermissionValues = Set(values.compactMap { $0["value"]?.string })
                currentMiniMaxPermission = current
            case "model":
                modelConfigID = id
                currentModel = current.map { usesParameterizedModels ? Self.baseModelID($0) : $0 } ?? currentModel
                if configuration.provider == .antigravity {
                    antigravityModelValues = Set(values.compactMap { $0["value"]?.string })
                    break
                }
                // One lookup per value: the walk over OpenCode's four hundred models replies
                // four hundred times, and a linear search per value on each reply stalled the
                // main actor.
                let knownByID = Dictionary(previousModels.map { (configuration.provider == .dsh || configuration.provider == .minimaxCode ? $0.id : Self.baseModelID($0.id), $0) }, uniquingKeysWith: { first, _ in first })
                let list = configuration.provider == .dsh ? dshModels(option, known: knownByID) : values.compactMap { value -> ModelOption? in
                    guard let rawID = value["value"]?.string else { return nil }
                    if miniMaxHasEmptyVariantBug, rawID.hasSuffix(":v:"), rawID != currentModel { return nil }
                    let valueID = usesParameterizedModels ? Self.baseModelID(rawID) : rawID
                    // A rebuilt list keeps what earlier passes learned about each model (its
                    // scale, its Fast tier): Cursor reports them for the current model only,
                    // one pass at a time.
                    let known = knownByID[configuration.provider == .dsh || configuration.provider == .minimaxCode ? valueID : Self.baseModelID(valueID)]
                    var option = ModelOption(
                        id: valueID,
                        name: value["name"]?.string ?? valueID,
                        detail: value["description"]?.string,
                        efforts: known?.efforts ?? [],
                        defaultEffort: known?.defaultEffort,
                        isDefault: valueID == currentModel
                    )
                    option.fastTier = known?.fastTier
                    return option
                }
                if !list.isEmpty { models = configuration.provider.namesModelVariants ? ModelFamilies.collapsed(list) : list }
            case "mode":
                guard configuration.provider != .dsh else { break }
                modeConfigID = id
                currentMode = current ?? currentMode
                resolveModes(values.compactMap { $0["value"]?.string })
            case "thought_level", "effort", "reasoning_effort":
                // Cursor also advertises a boolean `thinking` thought_level; only the
                // scale (low/medium/high/…) drives the effort slider.
                let scale = values.compactMap { $0["value"]?.string }
                guard configuration.provider == .minimaxCode ? !scale.isEmpty : Self.isEffortScale(scale) else { break }
                effortConfigID = id
                currentEffort = configuration.provider == .minimaxCode
                    ? current.flatMap { scale.contains($0) ? $0 : nil } : current
                if configuration.provider == .minimaxCode { miniMaxEffortValues = Set(scale) }
                if configuration.provider == .antigravity { antigravityEffortValues = Set(scale) }
                efforts = configuration.provider == .minimaxCode || id == "reasoning_effort" ? scale : ModelOption.orderedEfforts(scale)
            case "model_config":
                if id == "fast" {
                    fastConfigID = id
                    currentFast = current
                    hasFast = true
                }
            default:
                break
            }
        }
        guard configuration.provider != .antigravity else { return }
        models = models.map { model in
            var model = model
            let isCurrent = sameSelectedModel(model.id, currentModel)
            if isCurrent, configuration.provider == .minimaxCode {
                model.efforts = efforts
                model.defaultEffort = currentEffort
            } else if isCurrent, !efforts.isEmpty {
                model.efforts = efforts
                model.defaultEffort = currentEffort ?? model.defaultEffort
            }
            // A row of variants takes Fast from its variants, not from an option.
            if isCurrent, model.variants.isEmpty {
                model.fastTier = hasFast ? "true" : nil
            }
            return model
        }
        if !models.isEmpty || configuration.provider == .minimaxCode { onEvent?(.models(models, current: currentModel)) }
    }

    /// dsh groups its models by route: `deepseek-official` takes an API key, `deepseek-account`
    /// the signed-in DeepSeek account, and lists the account route only when one is signed in.
    /// With no key the official route cannot answer, so only the account's models are offered;
    /// with both, each model carries its route as its group, the account's first, as the
    /// DeepSeek Harness app lists them. Preserve the initial current model
    /// when its route is usable, including while probing other models.
    private func dshModels(_ option: JSONValue, known: [String: ModelOption]) -> [ModelOption] {
        struct Row {
            var route: String
            var group: String
            var value: String
            var name: String
            var detail: String?
        }
        var rows: [Row] = []
        for entry in option["options"]?.array ?? [] {
            for value in entry["options"]?.array ?? [entry] {
                guard let id = value["value"]?.string else { continue }
                let route = entry["group"]?.string ?? DshCLI.modelRoute(for: id)?.route ?? ""
                let group: String = switch route {
                case "deepseek-account": AppText.localized("DeepSeek account")
                case "deepseek-official": AppText.localized("API key")
                default: entry["name"]?.string ?? DshCLI.displayName(forModelID: route)
                }
                let suppliedName = value["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = DshCLI.knownName(forModelID: id)
                    ?? suppliedName.flatMap { $0.isEmpty || $0.hasPrefix("[") || $0 == id ? nil : $0 }
                    ?? DshCLI.displayName(forModelID: id)
                rows.append(Row(route: route, group: group, value: id, name: name, detail: value["description"]?.string))
            }
        }
        let hasKey = !(configuration.environment["DEEPSEEK_API_KEY"] ?? "").isEmpty
        let hasAccount = rows.contains { $0.route == "deepseek-account" }
        if !hasKey, hasAccount { rows.removeAll { $0.route == "deepseek-official" } }
        let preferred = hasKey || !hasAccount ? "deepseek-official" : "deepseek-account"
        let usable = rows.filter { $0.route == preferred }
        if initialDSHModel == nil, let current = option["currentValue"]?.string {
            if rows.contains(where: { $0.value == current }) {
                initialDSHModel = current
            } else if let selected = try? JSONDecoder().decode([String].self, from: Data(current.utf8)), selected.count == 2 {
                // dsh can initially name the official route even when only the account is
                // usable. Preserve the model (e.g. Flash), not an unavailable credential route.
                initialDSHModel = usable.first { row in
                    guard let route = try? JSONDecoder().decode([String].self, from: Data(row.value.utf8)) else { return false }
                    return route.count == 2 && route[1] == selected[1]
                }?.value
            }
        }
        let fallback = rows.first { $0.value == initialDSHModel }?.value ?? usable.first?.value ?? rows.first?.value
        let routeRank = { (route: String) in route == "deepseek-account" ? 0 : route == "deepseek-official" ? 1 : 2 }
        rows = rows.enumerated().sorted { (routeRank($0.element.route), $0.offset) < (routeRank($1.element.route), $1.offset) }.map(\.element)
        let knownModels = Array(known.values)
        return rows.map { row in
            let kept = known[row.value] ?? known[DshCLI.resolvedModelID(row.value, in: knownModels)]
            var model = ModelOption(
                id: row.value,
                name: row.name,
                detail: row.detail,
                efforts: kept?.efforts ?? [],
                defaultEffort: kept?.defaultEffort,
                isDefault: row.value == fallback,
                // Every row keeps its route, whichever routes this listing happened to hold:
                // what is shown with it is decided where it is shown (`ModelOption.label`).
                group: row.group.isEmpty ? nil : row.group
            )
            model.fastTier = kept?.fastTier
            return model
        }
    }

    private static func flatten(_ values: [JSONValue]) -> [JSONValue] {
        values.flatMap { value -> [JSONValue] in
            if let nested = value["options"]?.array { return flatten(nested) }
            return [value]
        }
    }

    /// Values that belong on the effort slider, as opposed to a boolean thinking toggle.
    private static func isEffortScale(_ values: [String]) -> Bool {
        let known: Set<String> = ["off", "none", "low", "medium", "high", "xhigh", "max", "extra-high"]
        return values.contains { known.contains($0.lowercased()) }
    }

    /// Cursor's parameterized IDs are `model[effort=high,…]`; the picker stores the base name.
    private static func baseModelID(_ id: String) -> String {
        guard let bracket = id.firstIndex(of: "[") else { return id }
        return String(id[..<bracket])
    }

    /// The id the agent takes for a model at an effort and speed. A row of variants
    /// (see `ModelFamilies`) resolves to the variant that matches; an id a thread kept
    /// from before its provider's variants were merged runs as it was until the effort
    /// or Fast is changed, and then moves within its family.
    private func providerID(for model: String, effort: String?, fastMode: Bool) -> String {
        if configuration.provider == .minimaxCode { return model }
        guard configuration.provider != .dsh else { return DshCLI.resolvedModelID(model, in: models) }
        if let family = models.first(where: { $0.id == model }) {
            return family.providerID(effort: effort, fastMode: fastMode)
        }
        guard let family = models.first(where: { $0.variant(model) != nil }), let variant = family.variant(model) else { return model }
        if effort == nil, !fastMode { return model }
        return family.providerID(effort: effort ?? variant.effort, fastMode: fastMode)
    }

    private static func sameModel(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        return baseModelID(lhs) == baseModelID(rhs)
    }

    private func sameSelectedModel(_ lhs: String?, _ rhs: String?) -> Bool {
        if configuration.provider == .dsh || configuration.provider == .minimaxCode { return lhs != nil && lhs == rhs }
        return Self.sameModel(lhs, rhs)
    }

    private func applySelection(model: String?, effort: String?, fastMode: Bool, interaction: InteractionMode, generation: UUID? = nil) async throws {
        do {
            try await updateSelection(model: model, effort: effort, fastMode: fastMode, interaction: interaction, generation: generation)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ACPSelectionError(underlying: error)
        }
    }

    private func updateSelection(model: String?, effort: String?, fastMode: Bool, interaction: InteractionMode, generation: UUID? = nil) async throws {
        try checkSelectionActive(generation)
        guard let connection, let sessionID else { throw ProviderError.notRunning }
        if configuration.provider == .antigravity {
            try await updateAntigravitySelection(
                model: model,
                effort: effort,
                interaction: interaction,
                generation: generation
            )
            return
        }
        if configuration.provider == .minimaxCode { try await applyMiniMaxPermissions() }
        try checkSelectionActive(generation)
        if let model, !model.isEmpty {
            if miniMaxHasEmptyVariantBug, model.hasSuffix(":v:"), model != currentModel {
                throw ProviderError.failed(AppText.localized("This MiniMax Code version rejected the model variant. Choose a thinking variant, or update MiniMax Code."))
            }
            if configuration.provider == .minimaxCode,
               modelConfigID == nil || !models.contains(where: { $0.id == model }) {
                throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested model. Refresh its models and choose one again."))
            }
            let wireID = usesParameterizedModels ? Self.baseModelID(model) : providerID(for: model, effort: effort, fastMode: fastMode)
            if !sameSelectedModel(wireID, currentModel) {
                if let modelConfigID {
                    try await setConfigOption(modelConfigID, value: wireID)
                    try checkSelectionActive(generation)
                    if configuration.provider == .minimaxCode, !sameSelectedModel(wireID, currentModel) {
                        throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                    }
                } else {
                    _ = try await deadlineRequest(connection, "session/set_model", ["sessionId": .string(sessionID), "modelId": .string(wireID)])
                    try checkSelectionActive(generation)
                }
                currentModel = wireID
            }
        }
        if configuration.provider == .minimaxCode, let effort, !effort.isEmpty,
           effortConfigID == nil || !miniMaxEffortValues.contains(effort) {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested reasoning effort."))
        }
        if let effort, !effort.isEmpty, let effortConfigID, effort != currentEffort {
            try await setConfigOption(effortConfigID, value: effort)
            try checkSelectionActive(generation)
            if configuration.provider == .minimaxCode, currentEffort != effort {
                throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
            }
            currentEffort = effort
        }
        if let fastConfigID {
            let wanted = fastMode ? "true" : "false"
            if wanted != currentFast {
                try await setConfigOption(fastConfigID, value: wanted)
                try checkSelectionActive(generation)
                currentFast = wanted
            }
        }
        guard configuration.provider != .dsh else { return }
        let wantedMode: String?
        if configuration.provider == .kimi, interaction != .plan {
            wantedMode = switch runtimeMode {
            case .supervised, .autoAcceptEdits: "default"
            case .auto: "auto"
            case .fullAccess: "yolo"
            }
        } else {
            wantedMode = interaction == .plan ? planMode : buildMode
        }
        if configuration.provider == .kimi,
           wantedMode == nil || !availableModeIDs.contains(wantedMode ?? "") {
            throw ProviderError.failed(AppText.localized("Kimi Code did not advertise the requested permission or interaction mode. Choose a supported mode and try again."))
        }
        if configuration.provider == .minimaxCode,
           wantedMode == nil || !availableModeIDs.contains(wantedMode ?? "") {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested interaction mode."))
        }
        if let mode = wantedMode, mode != currentMode {
            if let modeConfigID {
                try await setConfigOption(modeConfigID, value: mode)
            } else if hasModeAPI {
                _ = try await deadlineRequest(connection, "session/set_mode", ["sessionId": .string(sessionID), "modeId": .string(mode)])
            }
            try checkSelectionActive(generation)
            currentMode = mode
        }
    }

    private func checkSelectionActive(_ generation: UUID?) throws {
        try Task.checkCancellation()
        guard !isStopping, generation == nil || promptGeneration == generation else { throw CancellationError() }
    }

    private func updateAntigravitySelection(
        model: String?,
        effort: String?,
        interaction: InteractionMode,
        generation: UUID?
    ) async throws {
        guard let connection, let sessionID else { throw ProviderError.notRunning }
        let catalog = AntigravitySession.addingSeedRows(configuration.modelCatalog, seed: ProviderRegistry.antigravitySeed)
        let normalized = AntigravitySession.normalize(model: model, effort: effort, catalog: catalog)
        var targetModel = normalized.model
        var targetEffort = normalized.effort
        if let resolved = targetModel {
            // Longest suffix first so `-xhigh` is not matched as `-high`.
            for knownEffort in AntigravitySession.efforts.sorted(by: { $0.count > $1.count }) {
                let suffix = "-\(knownEffort)"
                if resolved.hasSuffix(suffix) {
                    let base = String(resolved.dropLast(suffix.count))
                    if antigravityModelValues.contains(base) {
                        targetModel = base
                        if targetEffort == nil {
                            targetEffort = knownEffort
                        }
                        break
                    }
                }
            }
        }
        // Normalizing leaves out an effort equal to the model's default, which suits the
        // CLI's `--effort` but not a live session: there the previous model's level would
        // carry over. The session is always told a level, the model's default included.
        let modelRow = catalog.first { $0.id == (targetModel ?? model) }
        let effortCandidates = [targetEffort, effort, modelRow?.defaultEffort].compactMap { $0 }.filter { !$0.isEmpty }
        if let targetModel, !targetModel.isEmpty, targetModel != currentModel {
            let suffixed = effortCandidates.first.map { "\(targetModel)-\($0)" }
            if let modelConfigID, antigravityModelValues.contains(targetModel) {
                try await setConfigOption(modelConfigID, value: targetModel)
                try checkSelectionActive(generation)
                currentModel = targetModel
            } else if let wireID = [suffixed, normalized.model, targetModel].compactMap({ $0 }).first(where: antigravityModelIDs.contains) {
                // Agents that list models only through ACP's model API take the full variant id.
                _ = try await deadlineRequest(connection, "session/set_model", ["sessionId": .string(sessionID), "modelId": .string(wireID)])
                try checkSelectionActive(generation)
                currentModel = wireID
            } else if antigravityReportedModels.insert(targetModel).inserted {
                // The catalog can name a model this agy no longer offers; say so instead of
                // letting the turn run on another model unannounced.
                onEvent?(.notice(Notice(level: .warning, message: String(
                    format: AppText.localized("Antigravity does not offer %@ right now, so this turn uses %@. Refresh Antigravity's models in Settings and choose one again."),
                    targetModel, currentModel ?? AppText.localized("its default model")))))
            }
        }
        if let effortConfigID,
           let wantedEffort = effortCandidates.first(where: antigravityEffortValues.contains),
           wantedEffort != currentEffort {
            try await setConfigOption(effortConfigID, value: wantedEffort)
            try checkSelectionActive(generation)
            currentEffort = wantedEffort
        }
        let wantedMode: String
        if interaction == .plan {
            wantedMode = "plan"
        } else {
            wantedMode = switch runtimeMode {
            case .supervised: "default"
            case .autoAcceptEdits: "accept-edits"
            case .auto: "auto"
            case .fullAccess: "default"
            }
        }
        // A missing mode would leave the turn in whatever mode the session already has,
        // which can be more permissive than the one asked for.
        guard availableModeIDs.contains(wantedMode) else {
            throw ProviderError.failed(AppText.localized("Antigravity did not offer the requested permission or plan mode. Update the Antigravity CLI and try again."))
        }
        if wantedMode != currentMode {
            if let modeConfigID {
                try await setConfigOption(modeConfigID, value: wantedMode)
            } else if hasModeAPI {
                _ = try await deadlineRequest(connection, "session/set_mode", ["sessionId": .string(sessionID), "modeId": .string(wantedMode)])
            }
            try checkSelectionActive(generation)
            currentMode = wantedMode
        }
    }

    private func applyMiniMaxPermissions() async throws {
        // Catalog and effort probes never send prompts and must not touch the
        // persisted mode either.
        guard appliesMiniMaxPermission else { return }
        let wanted: String = switch runtimeMode {
        case .supervised, .autoAcceptEdits: "default"
        case .auto: "auto"
        case .fullAccess: "bypassPermissions"
        }
        guard let id = miniMaxPermissionConfigID, miniMaxPermissionValues.contains(wanted) else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested permission mode. No prompt was sent."))
        }
        if !miniMaxPermissionGuarded {
            miniMaxPermissionGuarded = true
            MiniMaxPermissionGuard.begin(self, reported: currentMiniMaxPermission)
        }
        // The setter writes ~/.minimax/config.yaml, so it runs only when mcode does not
        // already report the wanted mode — or when an earlier run still owes the file a
        // restore and writing the wanted mode itself returns the file to the user.
        let original = MiniMaxPermissionGuard.recordedOriginal
        if currentMiniMaxPermission != wanted || (original != nil && original != currentMiniMaxPermission) {
            try await setConfigOption(id, value: wanted)
        }
        guard currentMiniMaxPermission == wanted else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not confirm the requested permission mode. No prompt was sent."))
        }
    }

    private func setConfigOption(_ configID: String, value: String) async throws {
        guard let connection, let sessionID else { throw ProviderError.notRunning }
        let result = try await deadlineRequest(connection, "session/set_config_option", [
            "sessionId": .string(sessionID),
            "configId": .string(configID),
            "value": .string(value),
        ])
        if configuration.provider == .minimaxCode, result["configOptions"]?.array == nil {
            throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
        }
        if let options = result["configOptions"]?.array { applyConfigOptions(options) }
    }

    // MARK: - Updates

    private func acceptsSession(_ params: JSONValue) -> Bool {
        guard !isStopping, let expected = sessionID ?? expectedSessionID else { return false }
        return params["sessionId"]?.string == expected
    }

    private static func requestKey(_ id: RPCID) -> String {
        switch id {
        case .int(let value): "int:\(value)"
        case .string(let value): "string:\(value)"
        }
    }

    private func enqueueEvent(_ operation: @escaping @MainActor () async -> Void) {
        eventQueue.append(operation)
        guard eventTask == nil else { return }
        eventTask = Task { [weak self] in
            await self?.drainEvents()
        }
    }

    private func drainEvents() async {
        defer {
            eventTask = nil
        }
        while eventQueueHead < eventQueue.count {
            let operation = eventQueue[eventQueueHead]
            eventQueue[eventQueueHead] = nil
            eventQueueHead += 1
            if eventQueueHead == eventQueue.count {
                eventQueue.removeAll(keepingCapacity: eventQueue.capacity <= 256)
                eventQueueHead = 0
            } else if eventQueueHead >= 64, eventQueueHead * 2 >= eventQueue.count {
                eventQueue.removeFirst(eventQueueHead)
                eventQueueHead = 0
            }
            await operation?()
        }
    }

    private func handleNotification(_ method: String, _ params: JSONValue) async {
        if method == "tivano/report_guard_ready", configuration.provider == .dsh,
           configuration.dshFinalReport, !isStopping, params["version"]?.int == 1 {
            dshReportGuardReady = true
            return
        }
        // Before session/new replies there is no trusted ID; its response supplies state.
        guard method == "session/update", acceptsSession(params), !isReplaying, let update = params["update"] else { return }
        switch update["sessionUpdate"]?.string {
        case "agent_message_chunk":
            if let content = update["content"], content["type"]?.string == "image",
               let image = await ToolImages.attachment(block: content) {
                promptProducedOutput = true
                messageID = nil
                thoughtID = nil
                onEvent?(.toolUpdated(id: nextID("image"), update: ToolUpdate(title: AppText.localized("Image"), status: .completed, images: [image], kind: .other)))
                return
            }
            guard let text = update["content"]?["text"]?.string else { return }
            if !text.isEmpty { promptProducedOutput = true }
            thoughtID = nil
            let id = update["messageId"]?.string.map { "message-\($0)" } ?? messageID ?? nextID("message")
            messageID = id
            onEvent?(.messageDelta(id: id, text: text))
        case "agent_thought_chunk":
            guard let text = update["content"]?["text"]?.string else { return }
            if !text.isEmpty { promptProducedOutput = true }
            let id = thoughtID ?? nextID("thought")
            thoughtID = id
            onEvent?(.reasoningDelta(id: id, text: text))
        case "tool_call":
            guard let id = update["toolCallId"]?.string else { return }
            promptProducedOutput = true
            messageID = nil
            thoughtID = nil
            let update = mergeToolDetails(update)
            if Self.isTodoCall(update) {
                todoToolCallIDs.insert(id)
                let steps = Self.todoSteps(update)
                if !steps.isEmpty { onEvent?(.todos(steps)) }
                return
            }
            let call = makeToolCall(update)
            toolKinds[id] = call.kind
            onEvent?(.toolStarted(id: id, call: call))
            let initial = await makeToolUpdate(update)
            if initial.output != nil || initial.status != nil || initial.images != nil { onEvent?(.toolUpdated(id: id, update: initial)) }
        case "tool_call_update":
            guard let id = update["toolCallId"]?.string else { return }
            promptProducedOutput = true
            let update = mergeToolDetails(update)
            if todoToolCallIDs.contains(id) || Self.isTodoCall(update) {
                todoToolCallIDs.insert(id)
                let steps = Self.todoSteps(update)
                if !steps.isEmpty { onEvent?(.todos(steps)) }
                return
            }
            let result = await makeToolUpdate(update)
            onEvent?(.toolUpdated(id: id, update: result))
        case "plan":
            let steps = Self.parseTodoItems(update["entries"])
            onEvent?(.todos(steps))
        case "available_commands_update":
            let commands = (update["availableCommands"]?.array ?? []).compactMap { command -> SlashCommand? in
                guard let name = command["name"]?.string else { return nil }
                return SlashCommand(name: name, detail: command["description"]?.string ?? "")
            }
            onEvent?(.commands(commands))
        case "current_mode_update":
            currentMode = update["currentModeId"]?.string
            if let planMode { onEvent?(.modeChanged(currentMode == planMode ? .plan : .build)) }
        case "config_option_update":
            if let options = update["configOptions"]?.array {
                // OpenCode reports agent-initiated mode switches only here, not via current_mode_update.
                let previousMode = currentMode
                applyConfigOptions(options)
                if let planMode, currentMode != previousMode {
                    onEvent?(.modeChanged(currentMode == planMode ? .plan : .build))
                }
            }
        case "session_info_update":
            if let title = update["title"]?.string, !title.isEmpty { onEvent?(.title(title)) }
        case "usage_update":
            if let used = update["used"]?.int, used >= 0,
               let size = update["size"]?.int, size > 0 {
                // Occupancy, not spend: `used` of `size` is how full the context
                // window is, so it feeds the context meter and nothing else. The
                // deltas a session total would give are the growth of that meter,
                // and a compaction or a new request drops them; charging the
                // ledger here would bill the context, not the tokens.
                onEvent?(.usage(ContextUsage(usedTokens: used, windowTokens: size)))
            }
        default:
            break
        }
    }

    private func handleRequest(_ id: RPCID, _ method: String, _ params: JSONValue) {
        let key = Self.requestKey(id)
        if method == "elicitation/create",
           configuration.provider == .kimi || configuration.provider == .minimaxCode || configuration.provider == .antigravity {
            guard !isStopping, sessionID != nil,
                  params["sessionId"] == nil || acceptsSession(params) else {
                connection?.respond(to: id, result: ["action": "cancel"])
                return
            }
            guard let form = ACPQuestionForm(params, usesOptionTitles: configuration.provider == .minimaxCode) else {
                let message = switch configuration.provider {
                case .minimaxCode:
                    "MiniMax Code asked a question in a form Tivano cannot display. The request was declined."
                case .antigravity:
                    "Antigravity asked a question in a form Tivano cannot display. The request was declined."
                default:
                    "Kimi Code asked a question in a form Tivano cannot display. The request was declined."
                }
                onEvent?(.notice(Notice(level: .warning, message: AppText.localized(message))))
                connection?.respond(to: id, errorCode: -32602, message: "Unsupported question form")
                return
            }
            pendingQuestions[key] = PendingQuestion(rpcID: id, form: form)
            onEvent?(.question(QuestionRequest(id: key, questions: form.questions)))
            return
        }
        guard method == "session/request_permission" else {
            connection?.respond(to: id, errorCode: -32601, message: "Method not found")
            return
        }
        guard acceptsSession(params), !isReplaying else {
            connection?.respond(to: id, result: ["outcome": ["outcome": "cancelled"]])
            return
        }
        let options = params["options"]?.array ?? []
        let toolCall = mergeToolDetails(params["toolCall"] ?? .null)
        let call = makeToolCall(toolCall)
        let isQuestion = configuration.provider == .kimi && (toolCall["title"]?.string == "AskUserQuestion"
            || options.contains { $0["optionId"]?.string?.hasPrefix("q0_") == true })
        let isPlan = configuration.provider == .kimi && options.contains { $0["optionId"]?.string?.hasPrefix("plan_") == true }
        if isQuestion {
            var choices: [QuestionRequest.Choice] = []
            var optionIDs: [String: String] = [:]
            for option in options where option["kind"]?.string == "allow_once" {
                guard let optionID = option["optionId"]?.string, let label = option["name"]?.string else { continue }
                choices.append(.init(label: label, detail: nil))
                optionIDs[label] = optionID
            }
            if !choices.isEmpty, Set(choices.map(\.label)).count == choices.count {
                pendingQuestions[key] = PendingQuestion(rpcID: id, form: nil, permissionOptions: optionIDs)
                onEvent?(.question(QuestionRequest(id: key, questions: [
                    .init(id: "q0", header: call.title, prompt: permissionDetail(toolCall) ?? call.title,
                          choices: choices, allowsMultiple: false, allowsOther: false, isSecret: false)
                ])))
                return
            }
        }
        if !isPlan, !isQuestion, let optionID = automaticOption(for: call.kind, toolCall: toolCall, options: options) {
            connection?.respond(to: id, result: ["outcome": ["outcome": "selected", "optionId": .string(optionID)]])
            return
        }
        var otherOptions: [ApprovalRequest.Option] = []
        var rejectOnceOptions: [ApprovalRequest.Option] = []
        var rejectAlwaysOptions: [ApprovalRequest.Option] = []
        var validIDs: Set<String> = []
        var rejectOnceID: String?
        var rejectAlwaysID: String?
        for option in options {
            guard let optionID = option["optionId"]?.string else { continue }
            validIDs.insert(optionID)
            let title = option["name"]?.string ?? optionID
            switch option["kind"]?.string {
            case "allow_always":
                otherOptions.append(.init(id: optionID, title: title, role: .approveAlways))
            case "reject_once":
                if rejectOnceID == nil { rejectOnceID = optionID }
                rejectOnceOptions.append(.init(id: optionID, title: title, role: .decline))
            case "reject_always":
                if rejectAlwaysID == nil { rejectAlwaysID = optionID }
                rejectAlwaysOptions.append(.init(id: optionID, title: title, role: .decline))
            default:
                otherOptions.append(.init(id: optionID, title: title, role: .approve))
            }
        }
        let mapped = otherOptions + rejectOnceOptions + rejectAlwaysOptions
        pendingPermissions[key] = id
        pendingPermissionOptions = pendingPermissionOptions.filter { pendingPermissions[$0.key] != nil }
        pendingPermissionOptions[key] = PendingPermissionOptions(
            validIDs: validIDs,
            rejectOnceID: rejectOnceID,
            rejectAlwaysID: rejectAlwaysID
        )
        let kind: ApprovalRequest.Kind
        if isPlan {
            kind = .plan
        } else {
            kind = switch call.kind {
            case .command: .command
            case .edit: .fileChange
            default: .tool
            }
        }
        onEvent?(.approval(ApprovalRequest(
            id: key,
            kind: kind,
            title: call.title,
            detail: call.detail ?? permissionDetail(toolCall),
            options: mapped,
            toolItemID: toolCall["toolCallId"]?.string
        )))
    }

    private func permissionDetail(_ toolCall: JSONValue) -> String? {
        let text = (toolCall["content"]?.array ?? []).compactMap { $0["content"]?["text"]?.string }.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }

    private static let permissionPathKeys = [
        "filePath", "file_path", "path", "file", "notebook_path", "target_file", "targetFile",
        "directory", "dir", "root", "cwd", "search_path", "searchPath", "target_dir", "targetDir",
        "AbsolutePath", "SearchPath", "TargetFile", "DirectoryPath",
    ]

    private static func canonicalPathURL(for rawPath: String, baseDirectory: String) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: URL
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            candidate = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            candidate = URL(fileURLWithPath: baseDirectory).appendingPathComponent(trimmed).standardizedFileURL
        }
        var ancestor = candidate
        var suffix: [String] = []
        while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        let resolvedAncestor = ancestor.resolvingSymlinksInPath().standardizedFileURL
        return suffix.reduce(resolvedAncestor) { $0.appendingPathComponent($1) }.standardizedFileURL
    }

    private func toolCallPaths(in toolCall: JSONValue?) -> [String] {
        guard let toolCall else { return [] }
        var paths: [String] = []
        for location in toolCall["locations"]?.array ?? [] {
            if let path = location["path"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                paths.append(path)
            }
        }
        if let rawInput = toolCall["rawInput"] {
            for key in Self.permissionPathKeys {
                if let path = rawInput[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                    paths.append(path)
                }
            }
        }
        return paths
    }

    private func areToolPathsAllowed(_ toolCall: JSONValue?) -> Bool {
        let paths = toolCallPaths(in: toolCall)
        guard !paths.isEmpty else { return true }
        let allowedRoots = ([workingDirectory] + configuration.additionalDirectories)
            .filter { !$0.isEmpty }
            .map { Self.canonicalPathURL(for: $0, baseDirectory: workingDirectory) }
        guard !allowedRoots.isEmpty else { return false }
        return paths.allSatisfy { rawPath in
            let target = Self.canonicalPathURL(for: rawPath, baseDirectory: workingDirectory)
            return allowedRoots.contains { root in
                target.pathComponents.starts(with: root.pathComponents)
            }
        }
    }

    private func automaticOption(for kind: ToolCall.Kind, toolCall: JSONValue? = nil, options: [JSONValue]) -> String? {
        if configuration.deniesShell, kind == .command { return nil }
        let automatic: Bool
        switch runtimeMode {
        case .fullAccess:
            automatic = true
        case .autoAcceptEdits:
            automatic = (kind == .edit || kind == .read || kind == .search) && areToolPathsAllowed(toolCall)
        default:
            automatic = false
        }
        guard automatic else { return nil }
        let allowOnce = options.first { $0["kind"]?.string == "allow_once" }
        let allowAlways = options.first { $0["kind"]?.string == "allow_always" }
        return (allowOnce ?? allowAlways)?["optionId"]?.string
    }

    private func finishPrompt(_ stopReason: String?, error: Error?, generation: UUID? = nil, usage: JSONValue? = nil) {
        guard promptActive, generation == nil || promptGeneration == generation else { return }
        promptActive = false
        promptPreparing = false
        promptGeneration = nil
        cancelDeadline?.cancel()
        cancelDeadline = nil
        antigravityLogTailer?.setTurnActive(false)
        antigravityEmittedRetryAttempts.removeAll()
        let suppressKimiEmpty = kimiSuppressEmptyTurnFailure
        let kimiFailureOutcome = kimiTurnFailureOutcome()
        resetKimiTurnTracking()
        todoToolCallIDs.removeAll()
        toolKinds.removeAll()
        toolInputs.removeAll()
        if let connection, !connection.isClosed {
            cancelQuestions(connection)
            for (_, id) in pendingPermissions {
                connection.respond(to: id, result: ["outcome": ["outcome": "cancelled"]])
            }
        }
        let resolved = Array(pendingPermissions.keys) + Array(pendingQuestions.keys)
        pendingPermissions.removeAll()
        pendingQuestions.removeAll()
        for key in resolved { onEvent?(.requestResolved(id: key)) }
        if configuration.provider == .antigravity, let usage, !usage.isNull {
            let reportedTotal = usage["totalTokens"]?.int
            let total = (reportedTotal ?? 0) > 0
                ? (reportedTotal ?? 0)
                : ((usage["inputTokens"]?.int ?? 0) + (usage["outputTokens"]?.int ?? 0))
            if total > 0 {
                onEvent?(.tokenSpend(TokenSpend(
                    provider: .antigravity,
                    totalTokens: total,
                    model: (currentModel?.isEmpty == false ? currentModel : nil) ?? configuration.model
                )))
            }
        }
        if cancelRequested || stopReason == "cancelled" {
            onEvent?(.turnCompleted(status: .interrupted, error: nil))
        } else if let error {
            let detail: String
            if configuration.provider == .minimaxCode, let rpc = error as? RPCError {
                detail = Self.miniMaxFailure(rpc, operation: "session/prompt")
            } else if configuration.provider == .dsh {
                detail = Self.dshFailure(error)
            } else if configuration.provider == .kimi, let rpc = error as? RPCError,
                      rpc.code == -32000, rpc.message.localizedCaseInsensitiveContains("auth") {
                detail = Self.kimiLoginRequired.localizedDescription
            } else if configuration.provider == .antigravity {
                let evidence = Self.antigravityErrorText(error)
                // Keep RPCError.data details in the failure text so isTransientFailure can classify retryable turns.
                detail = AntigravitySession.loginHint(in: evidence) ?? evidence
            } else {
                detail = error.localizedDescription
            }
            onEvent?(.turnCompleted(status: .failed, error: detail))
        } else if stopReason == "refusal" {
            onEvent?(.turnCompleted(status: .failed, error: AppText.localized("The agent declined this request.")))
        } else if configuration.provider == .minimaxCode, stopReason != "end_turn" {
            let message = stopReason == "max_tokens" || stopReason == "max_turn_requests"
                ? "MiniMax Code stopped at a limit before completing the turn."
                : "MiniMax Code returned an invalid ACP result."
            onEvent?(.turnCompleted(status: .failed, error: AppText.localized(message)))
        } else if configuration.provider == .antigravity, stopReason == "max_tokens" || stopReason == "max_turn_requests" {
            onEvent?(.turnCompleted(status: .failed, error: AppText.localized("Antigravity stopped at a limit before completing the turn.")))
        } else if configuration.provider == .kimi, let kimiFailureOutcome {
            onEvent?(.turnCompleted(status: .failed, error: kimiFailureOutcome))
        } else if configuration.provider == .kimi, !promptProducedOutput, !suppressKimiEmpty {
            onEvent?(.turnCompleted(status: .failed, error: kimiEmptyOrFailedTurnMessage()))
        } else {
            onEvent?(.turnCompleted(status: .completed, error: nil))
        }
        if configuration.provider == .dsh, let error, Self.isDshBridgeDisposed(error) {
            stop()
        }
        if configuration.provider == .minimaxCode, cancelRequested || error != nil || stopReason != "end_turn" {
            // Cancelled and failed runs cannot retain an idle CLI or lingering tools.
            // A successful ACP session stays open for its next prompt.
            stop()
        }
        cancelRequested = false
    }

    private func handleClose(_ tail: String) {
        if configuration.provider == .antigravity {
            antigravityLogTailer?.shutDown()
            antigravityLogTailer = nil
        }
        if configuration.provider == .kimi {
            // Leave ThreadRuntime's last reported backgroundTasks intact on unexpected exit
            // so its `.exited` handler surfaces lost background tasks rather than clearing them silently.
            shutDownKimiWire(clearBackgroundTasks: false)
        }
        if configuration.provider == .minimaxCode {
            connection?.close()
            if miniMaxPermissionGuarded {
                // The process is gone before any restore write could run; the recorded
                // mode stays on file for the next session to put back.
                miniMaxPermissionGuarded = false
                _ = MiniMaxPermissionGuard.end(self)
            }
            // start() owns its thrown error; an explicit stop has no second failure.
            guard !isStarting, !isStopping else { return }
            let detail = AppText.localized("MiniMax Code exited before completing the operation. Check the CLI diagnostics for details.")
            if promptActive {
                finishPrompt(nil, error: ProviderError.failed(detail))
            } else {
                onEvent?(.exited(error: detail))
            }
            return
        }
        if configuration.provider == .antigravity {
            let detail: String?
            if Self.isUnsupportedOldAgy(tail) {
                detail = AppText.localized("Antigravity needs agy 1.5.0 or later for Tivano chats. Update the Antigravity CLI and try again.")
            } else if let hint = AntigravitySession.loginHint(in: tail) {
                detail = hint
            } else {
                detail = TextCleanup.lastLines(tail)
            }
            if promptActive {
                finishPrompt(nil, error: ProviderError.failed(detail ?? AppText.localized("The agent exited.")))
            }
            guard !isStopping else { return }
            onEvent?(.exited(error: detail))
            return
        }
        if promptActive {
            finishPrompt(nil, error: ProviderError.failed(TextCleanup.lastLines(tail) ?? AppText.localized("The agent exited.")))
        }
        guard !isStopping else { return }
        onEvent?(.exited(error: TextCleanup.lastLines(tail)))
    }

    // MARK: - Mapping

    /// True when a tool_call update belongs to a todo-list tool. opencode's `todowrite`
    /// reports itself with a count title ("3 todos") and the JSON list as its output,
    /// never as a plan update, so it is detected here instead of in `makeToolCall`.
    private static func isTodoCall(_ update: JSONValue) -> Bool {
        if update["rawInput"]?["todos"] != nil { return true }
        if let title = update["title"]?.string, isTodoTitle(title) { return true }
        return false
    }

    private static func isTodoTitle(_ title: String) -> Bool {
        let text = title.trimmed.lowercased()
        switch text {
        case "todo", "todos", "todowrite", "todo_write", "todo write", "write todos":
            return true
        default:
            break
        }
        // opencode titles the call "<n> todos", e.g. "3 todos".
        for suffix in [" todos", " todo"] {
            guard text.hasSuffix(suffix) else { continue }
            let count = text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            if !count.isEmpty, count.allSatisfy(\.isNumber) { return true }
        }
        return false
    }

    /// The checklist carried by a todo tool call: structured input first, then the
    /// JSON list the tool reports back as its result text.
    private static func todoSteps(_ update: JSONValue) -> [TodoStep] {
        var steps = parseTodoItems(update["rawInput"]?["todos"])
        if !steps.isEmpty { return steps }
        steps = parseTodoItems(update["rawOutput"]?["todos"])
        if !steps.isEmpty { return steps }
        for block in update["content"]?.array ?? [] {
            guard block["type"]?.string == "content",
                  let text = block["content"]?["text"]?.string,
                  let json = JSONValue.parse(text) else { continue }
            steps = parseTodoItems(json["todos"] ?? json)
            if !steps.isEmpty { return steps }
        }
        if let raw = update["rawOutput"], !raw.isNull {
            for key in ["output", "stdout", "text"] {
                guard let text = raw[key]?.string, let json = JSONValue.parse(text) else { continue }
                steps = parseTodoItems(json["todos"] ?? json)
                if !steps.isEmpty { return steps }
            }
        }
        return []
    }

    /// Todo items across provider shapes: ACP plan entries (`content`), Claude's
    /// TodoWrite (`content`) and Codex-style steps (`step`). Unknown statuses stay
    /// pending so a new provider state never drops an item.
    static func parseTodoItems(_ value: JSONValue?) -> [TodoStep] {
        let items: [JSONValue] = value?.array ?? []
        return items.compactMap { (item: JSONValue) -> TodoStep? in
            let text: String?
            if let direct: String = item.string {
                text = direct
            } else if let content: String = item["content"]?.string {
                text = content
            } else if let plainText: String = item["text"]?.string {
                text = plainText
            } else if let step: String = item["step"]?.string {
                text = step
            } else if let title: String = item["title"]?.string {
                text = title
            } else if let task: String = item["task"]?.string {
                text = task
            } else {
                text = item["description"]?.string
            }
            guard let text, !text.trimmed.isEmpty else { return nil }
            let rawStatus: String? = item["status"]?.string?.lowercased()
            let status: TodoStep.Status = switch rawStatus {
            case "completed", "complete", "done": .done
            case "in_progress", "inprogress", "in-progress", "active": .active
            default: .pending
            }
            return TodoStep(text: text, status: status)
        }
    }

    private func nextID(_ prefix: String) -> String {
        counter += 1
        return "\(prefix)-\(counter)-\(UUID().uuidString.prefix(8))"
    }

    /// Same row shapes as Claude's: the subject is the command, the path, the
    /// pattern or the URL, and the detail only qualifies it. ACP agents title
    /// calls freely ("Fetched https://…", "Search for 'x'", a bare "read"), so
    /// the subject comes from `rawInput` and `locations` first and the title
    /// is the fallback, with its leading verb dropped.
    private func makeToolCall(_ update: JSONValue) -> ToolCall {
        let kind = toolKind(update)
        let raw = update["rawInput"] ?? .null
        let location = update["locations"]?.array?.first?["path"]?.string.map { ToolTitles.relativePath($0, to: workingDirectory) }
        let path = Self.string(in: raw, keys: Self.pathKeys).map { ToolTitles.relativePath($0, to: workingDirectory) } ?? location
        let title = Self.subject(from: update["title"]?.string, kind: kind)
        var call = ToolCall(kind: kind, title: "")
        switch kind {
        case .command:
            call.title = raw["command"]?.string.map(ToolTitles.unwrapShell) ?? title
        case .read, .edit:
            call.title = path ?? title
        case .search:
            let pattern = Self.string(in: raw, keys: ["pattern", "query", "glob", "regex", "search"])
            call.title = pattern ?? title.nilIfEmpty ?? path ?? ""
            if pattern != nil || !title.isEmpty, let path, path != workingDirectory, path != call.title { call.detail = path }
        case .web:
            call.title = Self.string(in: raw, keys: ["url", "query", "prompt"]) ?? title
        case .mcp, .agent, .other:
            call.title = title
            if let path, path != workingDirectory, path != call.title { call.detail = path }
        }
        if call.title.isEmpty { call.title = path ?? Self.fallbackTitle(kind) }
        call.edits = diffs(update["content"])
        if let status = update["status"]?.string { call.status = Self.status(status) }
        return call
    }

    private func makeToolUpdate(_ update: JSONValue) async -> ToolUpdate {
        var result = ToolUpdate()
        result.kind = toolKind(update)
        let kind = result.kind ?? toolKinds[update["toolCallId"]?.string ?? ""] ?? .other
        let title = Self.subject(from: update["title"]?.string, kind: kind)
        // A bare tool-name title ("Edit file") must not overwrite a real path.
        if !title.isEmpty, !Self.isFallbackTitle(title) { result.title = title }
        if let command = update["rawInput"]?["command"]?.string { result.title = ToolTitles.unwrapShell(command) }
        // A path that only arrives with the update still names the row.
        if kind == .read || kind == .edit, result.title == nil,
           let path = update["locations"]?.array?.first?["path"]?.string {
            let relative = ToolTitles.relativePath(path, to: workingDirectory)
            if relative != workingDirectory { result.title = relative }
        }
        if let status = update["status"]?.string { result.status = Self.status(status) }
        let edits = diffs(update["content"])
        if !edits.isEmpty { result.edits = edits }
        var output = (update["content"]?.array ?? [])
            .compactMap { block -> String? in
                switch block["type"]?.string {
                case "content": block["content"]?["text"]?.string
                case "text": block["text"]?.string
                default: nil
                }
            }
            .joined(separator: "\n")
        if let raw = update["rawOutput"], !raw.isNull {
            if output.isEmpty {
                output = [raw["stdout"]?.string, raw["stderr"]?.string, raw["output"]?.string]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            }
            if configuration.provider == .minimaxCode, output.isEmpty {
                // MiniMax's ACP projector carries tool.output directly in rawOutput;
                // not every tool produces a structuredPreview or stdout dictionary.
                output = raw.string ?? String(decoding: raw.data(), as: UTF8.self)
            }
            result.exitCode = raw["exitCode"]?.int ?? raw["metadata"]?["exit"]?.int
        }
        // DSH ACP omits bash exit metadata; its desktop terminal uses this trailing marker too.
        // Scope it to bash presentation, never PTC output or authorization/edit evidence.
        if configuration.provider == .dsh, update["title"]?.string == "bash",
           result.exitCode == nil, result.status == .completed,
           let line = output.split(whereSeparator: \.isNewline).last, line.hasSuffix("]"),
           let prefix = ["[exit code: ", "[Command finished with exit code "].first(where: { line.hasPrefix($0) }) {
            // tool-bash prints the first form; tool-bash-persistent (minimal profile) the second.
            result.exitCode = Int(line.dropFirst(prefix.count).dropLast())
        }
        if !output.isEmpty, output != "(no output)" { result.output = output }
        let images: [Attachment]
        if kind == .read {
            images = []
        } else {
            images = await ToolImages.blocks(update["content"])
        }
        if !images.isEmpty { result.images = images }
        if let exitCode = result.exitCode, exitCode != 0, result.status == .completed { result.status = .failed }
        return result
    }

    private static let pathKeys = ["filePath", "file_path", "path", "file", "notebook_path", "target_file", "targetFile"]

    private static func string(in value: JSONValue, keys: [String]) -> String? {
        for key in keys {
            if let text = value[key]?.string?.trimmed, !text.isEmpty { return text }
        }
        return nil
    }

    /// The title without the verb an agent prefixed it with, so the row reads
    /// "Browsed https://…" rather than "Browsed Fetched https://…". Verbs are
    /// only dropped when something remains; a bare tool name ("read", "glob")
    /// becomes empty so a path or pattern takes its place.
    /// Longest phrases first, so "searched the web for" wins over "searched for". Each
    /// carries its trailing space, matched as is against the lowercased title.
    private static let subjectPhrases = [
        "searched web for ", "search web for ", "searching web for ", "searched the web for ", "search the web for ",
        "searched for ", "searching for ", "search for ", "reading file ", "read file ", "listed directory ",
        "listing directory ", "list directory ", "listed files in ", "list files in ", "listing files in ",
    ]
    private static let subjectVerbs: Set<String> = [
        "read", "reading", "viewed", "viewing", "view", "fetched", "fetching", "fetch", "browsed", "browsing",
        "searched", "searching", "search", "grep", "glob", "listed", "listing", "list", "wrote", "writing",
        "write", "edited", "editing", "edit", "modified", "modifying", "modify", "updated", "updating", "update",
        "created", "creating", "create", "deleted", "deleting", "delete", "ran", "running", "run", "executed",
        "executing", "execute", "called", "calling", "call", "opened", "opening", "open",
    ]

    private static func subject(from title: String?, kind: ToolCall.Kind) -> String {
        var text = cleanTitle(title)
        guard !text.isEmpty else { return "" }
        if isBareToolName(text) { return "" }
        let phrases = subjectPhrases
        let verbs = subjectVerbs
        let lowered = text.lowercased()
        var stripped = false
        for phrase in phrases where [.read, .edit, .search, .web].contains(kind) && lowered.hasPrefix(phrase) {
            text = String(text.dropFirst(phrase.count))
            stripped = true
            break
        }
        let rowHasVerb = [.read, .edit, .search, .web].contains(kind)
        if !stripped, rowHasVerb, let head = lowered.split(separator: " ", maxSplits: 1).first, verbs.contains(String(head)) {
            let rest = text.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { text = rest }
        }
        text = text.trimmed
        // "'devin'" / "“x”" → x
        for (open, close) in [("'", "'"), ("\"", "\""), ("“", "”"), ("`", "`")]
        where text.count >= 2 && text.hasPrefix(open) && text.hasSuffix(close) {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    /// A title that is just the tool's identifier: one lowercase token like
    /// "read", "webfetch" or "todowrite".
    private static func isBareToolName(_ title: String) -> Bool {
        let bare: Set<String> = [
            "read", "write", "edit", "multiedit", "patch", "bash", "shell", "list", "ls", "glob", "grep", "search",
            "webfetch", "websearch", "fetch", "todowrite", "todoread", "task", "tool", "apply_patch", "read_file",
            "write_file", "edit_file", "list_files", "search_files", "run_command", "run_terminal_cmd", "web_search",
            "web_fetch", "codebase_search", "file_search", "grep_search", "list_dir", "view_file", "replace_file_content",
            "read_image", "run_code", "todo_write",
        ]
        return bare.contains(title.lowercased())
    }

    private func diffs(_ content: JSONValue?) -> [FileEdit] {
        (content?.array ?? []).compactMap { block -> FileEdit? in
            guard block["type"]?.string == "diff", let path = block["path"]?.string else { return nil }
            return FileEdit(
                path: ToolTitles.relativePath(path, to: workingDirectory),
                old: block["oldText"]?.string ?? "",
                new: block["newText"]?.string ?? ""
            )
        }
    }

    private func mergeToolDetails(_ update: JSONValue) -> JSONValue {
        guard let id = update["toolCallId"]?.string, var fields = update.object else { return update }
        let known = toolInputs[id]
        if fields["title"]?.string?.isEmpty != false, let known { fields["title"] = .string(known.title) }
        if let incoming = fields["rawInput"]?.object, var raw = known?.rawInput.object {
            raw.merge(incoming) { _, new in new }
            fields["rawInput"] = .object(raw)
        } else if fields["rawInput"] == nil || fields["rawInput"]?.isNull == true {
            fields["rawInput"] = known?.rawInput
        }
        let merged = JSONValue.object(fields)
        toolKinds[id] = toolKind(merged)
        toolInputs[id] = (title: fields["title"]?.string ?? "", rawInput: fields["rawInput"] ?? .null)
        return merged
    }

    private func toolKind(_ update: JSONValue) -> ToolCall.Kind {
        let explicit = Self.kind(update["kind"]?.string)
        if explicit != .other { return explicit }
        let id = update["toolCallId"]?.string
        if let cached = id.flatMap({ toolKinds[$0] }), cached != .other {
            return cached
        }
        let title = update["title"]?.string ?? id.flatMap { toolInputs[$0]?.title }
        let inferred = Self.inferredToolKind(title)
        if inferred != .other { return inferred }
        if let name = update["name"]?.string {
            let inferredFromName = Self.inferredToolKind(name)
            if inferredFromName != .other { return inferredFromName }
        }
        return .other
    }

    private static func dshKind(_ title: String?) -> ToolCall.Kind {
        inferredToolKind(title)
    }

    private static func inferredToolKind(_ title: String?) -> ToolCall.Kind {
        let raw = cleanTitle(title).lowercased()
        guard !raw.isEmpty else { return .other }
        // Check web tools before search/read so web_search and read_url_content stay .web.
        switch raw {
        case "web_fetch", "webfetch", "web_search", "websearch", "search_web",
             "fetch", "fetch_url", "read_url_content", "fetch_page", "browse":
            return .web
        case "bash", "shell", "run_code", "run_command", "run_terminal_cmd",
             "execute_command", "terminal", "powershell", "run command", "shell command":
            return .command
        case "read", "read_file", "read_image", "view_file", "view_file_outline",
             "view_code_item", "view", "cat", "open_file", "read file", "view file":
            return .read
        case "write", "edit", "write_file", "edit_file", "write_to_file", "create_file",
             "replace_file_content", "multi_replace_file_content", "multiedit", "multi_edit",
             "patch", "apply_patch", "str_replace_editor", "delete_file", "remove_file",
             "move_file", "rename_file", "edit file", "write file", "create file", "apply file changes":
            return .edit
        case "glob", "grep", "search", "find", "find_by_name", "find_files", "grep_search",
             "ripgrep", "codebase_search", "file_search", "search_files", "search_text",
             "list", "ls", "list_dir", "list_directory", "list_files",
             "find files", "list files", "list directory":
            return .search
        default:
            break
        }
        let webPrefixes = [
            "searched web for ", "search web for ", "searching web for ",
            "searched the web for ", "search the web for ",
            "web search", "web fetch", "fetch ", "fetching ", "fetched ",
            "browse ", "browsing ", "browsed ",
        ]
        if webPrefixes.contains(where: { raw.hasPrefix($0) }) { return .web }
        let commandPrefixes = [
            "run command", "running command", "run shell", "execute command", "executing command",
        ]
        if commandPrefixes.contains(where: { raw.hasPrefix($0) }) { return .command }
        let readPrefixes = [
            "read file ", "reading file ", "read ", "reading ",
            "view file ", "viewing file ", "view ", "viewing ",
        ]
        if readPrefixes.contains(where: { raw.hasPrefix($0) }) { return .read }
        let editPrefixes = [
            "edit file ", "editing file ", "write file ", "writing file ",
            "create file ", "creating file ", "replace in ",
            "patch ", "patching ", "edit ", "editing ",
            "write ", "writing ", "modify ", "modifying ",
        ]
        if editPrefixes.contains(where: { raw.hasPrefix($0) }) { return .edit }
        let searchPrefixes = [
            "search for ", "searching for ", "searched for ",
            "find files", "finding files",
            "list files", "listing files", "listed files",
            "list directory", "listing directory", "listed directory",
            "grep ", "glob ",
        ]
        if searchPrefixes.contains(where: { raw.hasPrefix($0) }) { return .search }
        return .other
    }

    private static func cleanTitle(_ title: String?) -> String {
        (title ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "` \n"))
    }

    private static func kind(_ raw: String?) -> ToolCall.Kind {
        switch raw {
        case "read": .read
        case "edit", "delete", "move": .edit
        case "search": .search
        case "execute": .command
        case "fetch": .web
        default: .other
        }
    }

    private static func fallbackTitle(_ kind: ToolCall.Kind) -> String {
        switch kind {
        case .command: AppText.localized("Run command")
        case .read: AppText.localized("Read file")
        case .edit: AppText.localized("Edit file")
        case .search: AppText.localized("Search")
        case .web: AppText.localized("Fetch")
        case .mcp: AppText.localized("Tool")
        case .agent: AppText.localized("Agent")
        case .other: AppText.localized("Tool")
        }
    }

    /// True when a call's title is just the tool's display name — no subject.
    private static func isFallbackTitle(_ title: String) -> Bool {
        switch title.lowercased() {
        case "run command", "read file", "edit file", "write file", "search", "fetch", "tool", "agent", "file", "files":
            true
        default:
            isBareToolName(title)
        }
    }

    private static func status(_ raw: String) -> ToolCall.Status {
        switch raw {
        case "completed": .completed
        case "failed": .failed
        default: .running
        }
    }

    // MARK: - Kimi Code wire continuation bridge

    private static let kimiAuthErrorCodes: Set<String> = [
        "provider.auth_error", "auth.login_required", "auth.token_missing",
        "auth.token_unauthorized", "auth.provisioning_required", "auth.model_not_resolved",
    ]
    private static let kimiFileToolNames: Set<String> = ["Read", "Write", "Edit", "Glob", "Grep"]

    private func startKimiWireTailer(sessionID: String, environment: [String: String]) {
        kimiWireTailer?.shutDown()
        kimiWireTailerActive = false
        let homeURL = Self.kimiHomeDirectory(environment: environment)
        kimiWireTailer = KimiWireTailer(
            kimiHome: homeURL,
            sessionID: sessionID,
            skipExistingOnFirstOpen: configuration.resumeID != nil
        ) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.flushKimiWire()
            }
        }
        updateKimiWireTailerActivity()
    }

    private func updateKimiWireTailerActivity() {
        guard let kimiWireTailer else {
            kimiWireTailerActive = false
            return
        }
        let active = promptActive
            || !kimiActiveTasks.isEmpty
            || kimiAwaitingDetachedTurn
            || kimiActiveWireTurnID != nil
        guard active != kimiWireTailerActive else { return }
        kimiWireTailerActive = active
        kimiWireTailer.setActive(active)
    }

    private func pruneKimiDetachedToolStateIfIdle() {
        guard kimiDetachedTurnIDs.isEmpty, !promptActive else { return }
        kimiDetachedToolTurns.removeAll(keepingCapacity: false)
        kimiDetachedToolLocations.removeAll(keepingCapacity: false)
    }

    private static func kimiHomeDirectory(environment: [String: String]) -> URL {
        if let custom = environment["KIMI_CODE_HOME"]?.trimmed.nilIfEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let userHome = environment["HOME"]?.trimmed.nilIfEmpty
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: userHome, isDirectory: true).appendingPathComponent(".kimi-code", isDirectory: true)
    }

    func beginKimiPrompt() {
        guard configuration.provider == .kimi else { return }
        kimiStaleUncommittedTask?.cancel()
        kimiStaleUncommittedTask = nil
        kimiAwaitingDetachedTurn = false
        kimiSuppressEmptyTurnFailure = false
        kimiLastTurnReason = nil
        kimiLastTurnStopReason = nil
        kimiLastTurnErrorCode = nil
        kimiLastTurnError = nil
        kimiUncommittedUserPrompts += 1
        if kimiActiveWireTurnID == nil, kimiLastContinuation != "turn" {
            kimiCanAttachNormalTurn = true
        }
    }

    func noteKimiPromptError() {
        guard configuration.provider == .kimi else { return }
        kimiCanAttachNormalTurn = false
        kimiUncommittedUserPrompts = max(0, kimiUncommittedUserPrompts - 1)
    }

    func interruptKimiDetachedTurn(generation: UUID?) -> Bool {
        guard configuration.provider == .kimi, kimiAwaitingDetachedTurn else { return false }
        // Kimi 2.8.1's AcpSession.cancel() drops session/cancel whenever `this.driver`
        // is already settled (all notify/continuation turns). Retire the process so the
        // detached turn stops immediately; the next message resumes via session/load.
        finishPrompt("cancelled", error: nil, generation: generation)
        stop()
        return true
    }

    func shutDownKimiWire(clearBackgroundTasks: Bool) {
        kimiStaleUncommittedTask?.cancel()
        kimiStaleUncommittedTask = nil
        kimiWireTailer?.shutDown()
        kimiWireTailer = nil
        kimiWireTailerActive = false
        kimiAwaitingDetachedTurn = false
        kimiCanAttachNormalTurn = false
        kimiUncommittedUserPrompts = 0
        kimiActiveWireTurnID = nil
        kimiStdioTurnIDs.removeAll()
        kimiDetachedTurnIDs.removeAll()
        kimiDetachedToolTurns.removeAll()
        kimiDetachedToolLocations.removeAll()
        if !kimiActiveTasks.isEmpty {
            kimiActiveTasks.removeAll()
            if clearBackgroundTasks {
                onEvent?(.backgroundTasks([]))
            }
        }
    }

    func resetKimiTurnTracking() {
        kimiStaleUncommittedTask?.cancel()
        kimiStaleUncommittedTask = nil
        kimiAwaitingDetachedTurn = false
        kimiSuppressEmptyTurnFailure = false
        kimiLastTurnReason = nil
        kimiLastTurnStopReason = nil
        kimiLastTurnErrorCode = nil
        kimiLastTurnError = nil
        pruneKimiDetachedToolStateIfIdle()
        updateKimiWireTailerActivity()
    }

    func kimiTurnFailureOutcome() -> String? {
        guard configuration.provider == .kimi else { return nil }
        if kimiLastTurnReason == "blocked" || kimiLastTurnErrorCode == "provider.filtered" {
            return AppText.localized("The agent declined this request.")
        }
        guard kimiLastTurnReason == "failed" else { return nil }
        if let code = kimiLastTurnErrorCode, Self.kimiAuthErrorCodes.contains(code) {
            return Self.kimiLoginRequired.localizedDescription
        }
        return kimiEmptyOrFailedTurnMessage()
    }

    func kimiEmptyOrFailedTurnMessage() -> String {
        let base = AppText.localized("Kimi Code ended the turn without a reply. This usually means a usage limit, an expired membership or a network error. Run `kimi` in a terminal to see the cause.")
        if let detail = kimiLastTurnError?.trimmed.nilIfEmpty {
            return "\(base)\n\(detail)"
        }
        return base
    }

    private func flushKimiWire() async {
        guard let tailer = kimiWireTailer else { return }
        let lines = await tailer.takeLines()
        for line in lines {
            enqueueEvent { [weak self] in
                await self?.handleKimiWireLine(line)
            }
        }
        await eventTask?.value
    }

    func deferKimiPromptCompletion(stopReason: String?, generation: UUID) async -> Bool {
        guard configuration.provider == .kimi else { return false }
        guard promptActive, promptGeneration == generation, !isStopping, !cancelRequested, stopReason != "cancelled" else {
            kimiCanAttachNormalTurn = false
            kimiUncommittedUserPrompts = 0
            return false
        }
        await flushKimiWire()
        if !promptProducedOutput,
           kimiActiveWireTurnID == nil,
           kimiLastContinuation != "turn",
           stopReason != "prompt_only",
           kimiLastTurnStopReason != "prompt_only",
           kimiUncommittedUserPrompts > 0,
           let tailer = kimiWireTailer,
           await tailer.hasSessionDirectory() {
            // Allow a brief flush window when Kimi's session directory exists on disk
            // and session/prompt returned right as an unattached turn was starting.
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(50))
                guard promptActive, promptGeneration == generation, !isStopping, !cancelRequested else { return false }
                await flushKimiWire()
                if kimiActiveWireTurnID != nil || kimiLastContinuation == "turn"
                    || kimiLastTurnStopReason == "prompt_only" || kimiLastTurnReason != nil {
                    break
                }
            }
        }
        let awaitingChain = kimiActiveWireTurnID != nil
            || kimiLastContinuation == "turn"
            || (kimiWireObserved && (stopReason == "prompt_only" || kimiLastTurnStopReason == "prompt_only"))
        if awaitingChain {
            if !promptProducedOutput {
                kimiCanAttachNormalTurn = false
            }
            kimiAwaitingDetachedTurn = true
            return true
        }
        if !kimiWireObserved, stopReason == "prompt_only" {
            kimiSuppressEmptyTurnFailure = true
        }
        kimiCanAttachNormalTurn = false
        kimiUncommittedUserPrompts = 0
        return false
    }

    private func handleKimiWireLine(_ line: String) async {
        guard configuration.provider == .kimi, !isStopping,
              let record = JSONValue.parse(line),
              let type = record["type"]?.string else { return }
        kimiWireObserved = true
        let agentID = record["agentId"]?.string
        guard agentID == nil || agentID == "main" else { return }
        switch type {
        case "task.started":
            guard let info = record["info"], let taskID = info["taskId"]?.string else { return }
            let description = info["description"]?.string?.trimmed.nilIfEmpty ?? AppText.localized("a background command")
            if let index = kimiActiveTasks.firstIndex(where: { $0.id == taskID }) {
                kimiActiveTasks[index].description = description
            } else {
                kimiActiveTasks.append((id: taskID, description: description))
            }
            onEvent?(.backgroundTasks(kimiActiveTasks.map(\.description)))

        case "task.terminated":
            guard let taskID = record["info"]?["taskId"]?.string else { return }
            if kimiActiveTasks.contains(where: { $0.id == taskID }) {
                kimiActiveTasks.removeAll { $0.id == taskID }
                onEvent?(.backgroundTasks(kimiActiveTasks.map(\.description)))
            }

        case "turn.prompt":
            guard let turnID = Self.kimiIntTurnID(record["turnId"]) else { return }
            kimiStaleUncommittedTask?.cancel()
            kimiStaleUncommittedTask = nil
            let trigger = record["trigger"]?.string ?? "normal"
            kimiActiveWireTurnID = turnID
            kimiLastContinuation = nil
            kimiLastTurnReason = nil
            kimiLastTurnStopReason = nil
            kimiLastTurnErrorCode = nil
            kimiLastTurnError = nil
            if trigger == "normal" {
                kimiUncommittedUserPrompts = max(0, kimiUncommittedUserPrompts - 1)
            }
            let key = String(turnID)
            if trigger == "normal", kimiCanAttachNormalTurn {
                kimiCanAttachNormalTurn = false
                kimiStdioTurnIDs.insert(key)
            } else {
                kimiCanAttachNormalTurn = false
                kimiDetachedTurnIDs.insert(key)
                messageID = nil
                thoughtID = nil
                if !promptActive, !isStopping {
                    let generation = UUID()
                    promptGeneration = generation
                    promptActive = true
                    promptPreparing = false
                    cancelRequested = false
                    kimiAwaitingDetachedTurn = true
                    kimiSuppressEmptyTurnFailure = false
                    promptProducedOutput = false
                    onEvent?(.turnStarted(providerTurnID: key))
                }
            }

        case "context.append_loop_event":
            guard let event = record["event"], let eventType = event["type"]?.string else { return }
            await handleKimiDetachedLoopEvent(eventType, event: event)

        case "turn.ended":
            let turnID = Self.kimiIntTurnID(record["turnId"])
            if turnID == nil || kimiActiveWireTurnID == turnID {
                kimiActiveWireTurnID = nil
            }
            kimiLastTurnReason = record["reason"]?.string
            kimiLastTurnStopReason = record["stopReason"]?.string
            kimiLastContinuation = record["continuation"]?.string
            kimiLastTurnErrorCode = record["error"]?["code"]?.string
            kimiLastTurnError = record["error"]?["message"]?.string
            if let turnID {
                kimiStdioTurnIDs.remove(String(turnID))
                kimiDetachedTurnIDs.remove(String(turnID))
            }
            settleKimiDetachedTurnIfIdle()
            pruneKimiDetachedToolStateIfIdle()

        default:
            break
        }
    }

    private func settleKimiDetachedTurnIfIdle() {
        guard kimiAwaitingDetachedTurn, promptActive, !isStopping, let generation = promptGeneration else { return }
        guard kimiActiveWireTurnID == nil,
              kimiLastContinuation != "turn",
              kimiLastTurnStopReason != "prompt_only" else { return }
        if kimiUncommittedUserPrompts > 0 {
            kimiStaleUncommittedTask?.cancel()
            kimiStaleUncommittedTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                await self.flushKimiWire()
                guard self.kimiAwaitingDetachedTurn, self.promptActive, self.promptGeneration == generation,
                      !self.isStopping, self.kimiActiveWireTurnID == nil,
                      self.kimiLastContinuation != "turn", self.kimiLastTurnStopReason != "prompt_only" else { return }
                self.kimiUncommittedUserPrompts = 0
                self.completeKimiDetachedChain(generation: generation)
            }
            return
        }
        completeKimiDetachedChain(generation: generation)
    }

    private func completeKimiDetachedChain(generation: UUID) {
        guard kimiAwaitingDetachedTurn, promptActive, promptGeneration == generation, !isStopping else { return }
        kimiAwaitingDetachedTurn = false
        if cancelRequested || kimiLastTurnReason == "cancelled" {
            finishPrompt("cancelled", error: nil, generation: generation)
        } else {
            finishPrompt("end_turn", error: nil, generation: generation)
        }
    }

    private func handleKimiDetachedLoopEvent(_ eventType: String, event: JSONValue) async {
        switch eventType {
        case "step.begin":
            guard let turnKey = Self.kimiTurnKey(event["turnId"]), kimiDetachedTurnIDs.contains(turnKey) else { return }
            messageID = nil
            thoughtID = nil

        case "content.part":
            guard let turnKey = Self.kimiTurnKey(event["turnId"]),
                  kimiDetachedTurnIDs.contains(turnKey),
                  let sessionID,
                  let part = event["part"],
                  let partType = part["type"]?.string else { return }
            switch partType {
            case "text":
                guard let text = part["text"]?.string, !text.isEmpty else { return }
                await handleNotification("session/update", [
                    "sessionId": .string(sessionID),
                    "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]],
                ])
            case "think":
                guard part["hidden"]?.bool != true, let text = part["think"]?.string, !text.isEmpty else { return }
                await handleNotification("session/update", [
                    "sessionId": .string(sessionID),
                    "update": ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": .string(text)]],
                ])
            default:
                break
            }

        case "tool.call":
            guard let turnKey = Self.kimiTurnKey(event["turnId"]),
                  kimiDetachedTurnIDs.contains(turnKey),
                  let rawID = event["toolCallId"]?.string,
                  let sessionID else { return }
            let acpID = "\(turnKey):\(rawID)"
            kimiDetachedToolTurns[rawID] = turnKey
            let name = event["name"]?.string ?? "tool"
            let title = event["description"]?.string?.trimmed.nilIfEmpty ?? name
            let args = event["args"] ?? .object([:])
            let display = event["display"]
            let locations = Self.kimiToolLocations(name: name, args: args, display: display)
            if let locations { kimiDetachedToolLocations[rawID] = locations }
            var content: [JSONValue] = []
            if let diff = Self.kimiDisplayContent(display) {
                content.append(diff)
            }
            content.append(["type": "content", "content": ["type": "text", "text": .string(args.compactString)]])
            var update: [String: JSONValue] = [
                "sessionUpdate": "tool_call",
                "toolCallId": .string(acpID),
                "title": .string(title),
                "kind": .string(Self.kimiToolKind(name)),
                "status": "in_progress",
                "rawInput": args,
                "content": .array(content),
            ]
            if let locations { update["locations"] = locations }
            await handleNotification("session/update", ["sessionId": .string(sessionID), "update": .object(update)])

        case "tool.result":
            guard let rawID = event["toolCallId"]?.string,
                  let turnKey = kimiDetachedToolTurns.removeValue(forKey: rawID),
                  let sessionID else { return }
            let locations = kimiDetachedToolLocations.removeValue(forKey: rawID)
            let acpID = "\(turnKey):\(rawID)"
            let payload = event["result"] ?? event
            let isError = payload["isError"]?.bool == true
            let output = Self.kimiToolOutputText(payload["output"])
            let content: [JSONValue] = output.isEmpty
                ? []
                : [["type": "content", "content": ["type": "text", "text": .string(output)]]]
            var update: [String: JSONValue] = [
                "sessionUpdate": "tool_call_update",
                "toolCallId": .string(acpID),
                "status": .string(isError ? "failed" : "completed"),
                "content": .array(content),
            ]
            if let rawOutput = payload["output"], !rawOutput.isNull {
                update["rawOutput"] = rawOutput
            }
            if let locations { update["locations"] = locations }
            await handleNotification("session/update", ["sessionId": .string(sessionID), "update": .object(update)])

        default:
            break
        }
    }

    private static func kimiIntTurnID(_ value: JSONValue?) -> Int? {
        if let int = value?.int { return int }
        if let text = value?.string { return Int(text) }
        return nil
    }

    private static func kimiTurnKey(_ value: JSONValue?) -> String? {
        if let text = value?.string, !text.isEmpty { return text }
        if let int = value?.int { return String(int) }
        return nil
    }

    private static func kimiToolKind(_ name: String) -> String {
        switch name {
        case "Read", "Glob", "Grep": "read"
        case "Write", "Edit": "edit"
        case "Bash", "Terminal": "execute"
        case "WebFetch", "WebSearch": "fetch"
        case "Think": "think"
        default: "other"
        }
    }

    private static func kimiToolLocations(name: String, args: JSONValue, display: JSONValue?) -> JSONValue? {
        var candidates: [String] = []
        if let display, let kind = display["kind"]?.string, kind == "diff" || kind == "file_io",
           let path = display["path"]?.string, path.hasPrefix("/") {
            candidates.append(path)
        }
        if kimiFileToolNames.contains(name) {
            for key in ["file_path", "path"] {
                if let path = args[key]?.string, path.hasPrefix("/") {
                    candidates.append(path)
                    break
                }
            }
        }
        guard let first = candidates.first else { return nil }
        return .array([["path": .string(first)]])
    }

    private static func kimiDisplayContent(_ display: JSONValue?) -> JSONValue? {
        guard let display, let kind = display["kind"]?.string else { return nil }
        if kind == "diff" || kind == "file_io",
           let path = display["path"]?.string,
           let before = display["before"]?.string,
           let after = display["after"]?.string {
            return ["type": "diff", "path": .string(path), "oldText": .string(before), "newText": .string(after)]
        }
        if kind == "plan_review", let plan = display["plan"]?.string?.trimmed.nilIfEmpty {
            let text = display["path"]?.string.map { "Plan saved to: \($0)\n\n\(plan)" } ?? plan
            return ["type": "content", "content": ["type": "text", "text": .string(text)]]
        }
        return nil
    }

    private static func kimiToolOutputText(_ output: JSONValue?) -> String {
        guard let output, !output.isNull else { return "" }
        if let text = output.string { return text }
        if let blocks = output.array {
            let joined = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        return output.compactString
    }
}

/// Tails `<sessionDir>/agents/main/wire.jsonl` for an active Kimi Code ACP session so
/// Tivano receives background task status and `notify` continuation turns that Kimi 2.8.1's
/// `acp-server` drops once its initial `session/prompt` driver settles.
private final class KimiWireTailer: @unchecked Sendable {
    private static let activePollInterval: DispatchTimeInterval = .milliseconds(80)
    private static let activePollLeeway: DispatchTimeInterval = .milliseconds(20)
    private static let idlePollInterval: DispatchTimeInterval = .milliseconds(1000)
    private static let idlePollLeeway: DispatchTimeInterval = .milliseconds(250)
    private static let sessionsScanThrottle: Duration = .seconds(1)
    private static let maxRemainderBytes = 8 * 1_048_576

    private struct FileStamp: Equatable {
        var modificationDate: Date?
        var fileSize: UInt64?
    }

    private struct UncheckedHandle: @unchecked Sendable {
        let handle: FileHandle
    }

    private let kimiHome: URL
    private let sessionID: String
    private let onAvailable: @Sendable () -> Void
    private let queue = DispatchQueue(label: "dev.tivano.kimi-wire-tailer", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var fileSource: DispatchSourceFileSystemObject?
    private var sessionDirURL: URL?
    private var pendingIndexedDirURL: URL?
    private var lastIndexStamp: FileStamp?
    private var lastSessionsScan: ContinuousClock.Instant?
    private var handle: FileHandle?
    private var offset: UInt64 = 0
    private var skipExistingOnFirstOpen: Bool
    private var remainder = Data()
    private var pendingLines: [String] = []
    private var notifyScheduled = false
    private var isActive = false
    private var closed = false

    init(kimiHome: URL, sessionID: String, skipExistingOnFirstOpen: Bool, onAvailable: @escaping @Sendable () -> Void) {
        self.kimiHome = kimiHome
        self.sessionID = sessionID
        self.skipExistingOnFirstOpen = skipExistingOnFirstOpen
        self.onAvailable = onAvailable
        queue.async { [weak self] in
            self?.startTimer()
        }
    }

    deinit {
        timer?.cancel()
        if let fileSource {
            fileSource.cancel()
        } else {
            try? handle?.close()
        }
    }

    func setActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self, !self.closed, self.isActive != active else { return }
            self.isActive = active
            self.rescheduleTimer()
            if active {
                self.poll(notifyIfNeeded: true)
            }
        }
    }

    func takeLines() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async {
                self.poll(notifyIfNeeded: false)
                self.notifyScheduled = false
                let drained = self.pendingLines
                self.pendingLines.removeAll(keepingCapacity: drained.count <= 64)
                continuation.resume(returning: drained)
            }
        }
    }

    func hasSessionDirectory() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.resolveSessionDirectory() != nil)
            }
        }
    }

    func shutDown() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.timer?.cancel()
            self.timer = nil
            self.closeHandle()
            self.remainder.removeAll(keepingCapacity: false)
            self.pendingLines.removeAll(keepingCapacity: false)
        }
    }

    private func startTimer() {
        guard !closed else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler { [weak self] in
            self?.poll(notifyIfNeeded: true)
        }
        timer = source
        rescheduleTimer()
        source.resume()
        poll(notifyIfNeeded: true)
    }

    private func rescheduleTimer() {
        guard !closed, let timer else { return }
        let interval = isActive ? Self.activePollInterval : Self.idlePollInterval
        let leeway = isActive ? Self.activePollLeeway : Self.idlePollLeeway
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    }

    private func attachFileSource(for handle: FileHandle) {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: handle.fileDescriptor,
            eventMask: [.write, .extend, .delete, .rename, .attrib],
            queue: queue
        )
        let boxed = UncheckedHandle(handle: handle)
        source.setEventHandler { [weak self] in
            guard let self, !self.closed, let current = self.fileSource else { return }
            let flags = current.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.poll(notifyIfNeeded: true)
                self.closeHandle()
                self.offset = 0
                self.remainder.removeAll(keepingCapacity: false)
                self.poll(notifyIfNeeded: true)
            } else {
                self.poll(notifyIfNeeded: true)
            }
        }
        source.setCancelHandler {
            try? boxed.handle.close()
        }
        fileSource = source
        source.resume()
    }

    private func closeHandle() {
        if let source = fileSource {
            fileSource = nil
            handle = nil
            source.cancel()
        } else if let existing = handle {
            handle = nil
            try? existing.close()
        }
    }

    private func resolveSessionDirectory() -> URL? {
        if let sessionDirURL { return sessionDirURL }
        let fm = FileManager.default
        let direct = kimiHome.appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
        if fm.fileExists(atPath: direct.path) {
            sessionDirURL = direct
            return direct
        }
        if let pending = pendingIndexedDirURL, fm.fileExists(atPath: pending.path) {
            sessionDirURL = pending
            pendingIndexedDirURL = nil
            return pending
        }
        let indexURL = kimiHome.appendingPathComponent("session_index.jsonl", isDirectory: false)
        if let attrs = try? fm.attributesOfItem(atPath: indexURL.path) {
            let stamp = FileStamp(
                modificationDate: attrs[.modificationDate] as? Date,
                fileSize: (attrs[.size] as? NSNumber)?.uint64Value
            )
            if stamp != lastIndexStamp {
                lastIndexStamp = stamp
                if let data = try? Data(contentsOf: indexURL), !data.isEmpty {
                    let content = String(decoding: data, as: UTF8.self)
                    for line in content.split(whereSeparator: \.isNewline).reversed() where line.contains(sessionID) {
                        guard let entry = JSONValue.parse(String(line)),
                              entry["sessionId"]?.string == sessionID,
                              let dirPath = entry["sessionDir"]?.string else { continue }
                        let url = URL(fileURLWithPath: dirPath, isDirectory: true)
                        if fm.fileExists(atPath: url.path) {
                            sessionDirURL = url
                            pendingIndexedDirURL = nil
                            return url
                        }
                        pendingIndexedDirURL = url
                    }
                }
            }
        }
        let now = ContinuousClock.now
        if lastSessionsScan.map({ now - $0 >= Self.sessionsScanThrottle }) ?? true {
            lastSessionsScan = now
            let sessionsRoot = kimiHome.appendingPathComponent("sessions", isDirectory: true)
            if let buckets = try? fm.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for bucket in buckets {
                    let candidate = bucket.appendingPathComponent(sessionID, isDirectory: true)
                    if fm.fileExists(atPath: candidate.path) {
                        sessionDirURL = candidate
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    private func poll(notifyIfNeeded: Bool) {
        guard !closed else { return }
        if handle == nil {
            guard let sessionDir = resolveSessionDirectory() else { return }
            let wireURL = sessionDir.appendingPathComponent("agents/main/wire.jsonl", isDirectory: false)
            guard let opened = try? FileHandle(forReadingFrom: wireURL) else { return }
            if skipExistingOnFirstOpen {
                offset = (try? opened.seekToEnd()) ?? 0
                skipExistingOnFirstOpen = false
            }
            handle = opened
            attachFileSource(for: opened)
        }
        guard let handle else { return }
        do {
            let endOffset = try handle.seekToEnd()
            if endOffset < offset {
                offset = 0
                remainder.removeAll(keepingCapacity: false)
            }
            guard endOffset > offset else { return }
            try handle.seek(toOffset: offset)
            while !closed {
                guard let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty else { break }
                offset += UInt64(chunk.count)
                consume(chunk)
            }
            if notifyIfNeeded, !pendingLines.isEmpty, !notifyScheduled {
                notifyScheduled = true
                onAvailable()
            }
        } catch {
            closeHandle()
        }
    }

    private func consume(_ chunk: Data) {
        remainder.append(chunk)
        var cursor = remainder.startIndex
        while let newline = remainder[cursor...].firstIndex(of: 0x0A) {
            let slice = remainder[cursor..<newline]
            cursor = remainder.index(after: newline)
            guard !slice.isEmpty else { continue }
            var line = String(decoding: slice, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if !line.isEmpty { pendingLines.append(line) }
        }
        if cursor > remainder.startIndex {
            remainder = Data(remainder[cursor...])
        }
        if remainder.count > Self.maxRemainderBytes {
            remainder.removeAll(keepingCapacity: false)
        }
    }
}

extension SessionConfiguration {
    init(
        provider: ProviderKind,
        executable: URL,
        workingDirectory: URL,
        environment: [String: String],
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode,
        dshMode: DshAgentMode = .standard
    ) {
        self.init(
            provider: provider,
            executable: executable,
            workingDirectory: workingDirectory,
            environment: environment,
            resumeID: nil,
            resumeAt: nil,
            forkSession: false,
            model: nil,
            effort: nil,
            runtimeMode: runtimeMode,
            interactionMode: interactionMode,
            dshMode: dshMode
        )
    }
}
