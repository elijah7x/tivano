import Foundation
import Darwin

struct KimiWireState {
    fileprivate var wireTailer: KimiWireTailer?
    var wireTailerActive = false
    var wireObserved = false
    var activeTasks: [(id: String, description: String)] = []
    var canAttachNormalTurn = false
    var uncommittedUserPrompts = 0
    var activeWireTurnID: Int?
    var stdioTurnIDs: Set<String> = []
    var detachedTurnIDs: Set<String> = []
    var detachedToolTurns: [String: String] = [:]
    var detachedToolLocations: [String: JSONValue] = [:]
    var awaitingDetachedTurn = false
    var suppressEmptyTurnFailure = false
    var lastContinuation: String?
    var lastTurnReason: String?
    var lastTurnStopReason: String?
    var lastTurnErrorCode: String?
    var lastTurnError: String?
    var staleUncommittedTask: Task<Void, Never>?
    var wireFlushTask: Task<Void, Never>?
    var wireFlushNeeded = false
    var onWireBatch: ((_ lineCount: Int, _ byteCount: Int) -> Void)?

    init() {}

    mutating func shutDownForDeinit() {
        wireTailer?.shutDown()
        wireFlushTask?.cancel()
        staleUncommittedTask?.cancel()
    }
}

@MainActor
extension ACPSession {
    static var kimiLoginRequired: ProviderError {
        .failed(AppText.localized("Sign in to Kimi Code with `kimi login`, then try again."))
    }

    private var kimiWireTailer: KimiWireTailer? {
        get { kimiState.wireTailer }
        set { kimiState.wireTailer = newValue }
    }

    private var kimiWireTailerActive: Bool {
        get { kimiState.wireTailerActive }
        set { kimiState.wireTailerActive = newValue }
    }

    private var kimiWireObserved: Bool {
        get { kimiState.wireObserved }
        set { kimiState.wireObserved = newValue }
    }

    private var kimiActiveTasks: [(id: String, description: String)] {
        get { kimiState.activeTasks }
        set {
            kimiState.activeTasks = newValue
            updateKimiWireTailerActivity()
        }
    }

    private var kimiCanAttachNormalTurn: Bool {
        get { kimiState.canAttachNormalTurn }
        set { kimiState.canAttachNormalTurn = newValue }
    }

    private var kimiUncommittedUserPrompts: Int {
        get { kimiState.uncommittedUserPrompts }
        set { kimiState.uncommittedUserPrompts = newValue }
    }

    private var kimiActiveWireTurnID: Int? {
        get { kimiState.activeWireTurnID }
        set {
            kimiState.activeWireTurnID = newValue
            updateKimiWireTailerActivity()
        }
    }

    private var kimiStdioTurnIDs: Set<String> {
        get { kimiState.stdioTurnIDs }
        set { kimiState.stdioTurnIDs = newValue }
    }

    private var kimiDetachedTurnIDs: Set<String> {
        get { kimiState.detachedTurnIDs }
        set { kimiState.detachedTurnIDs = newValue }
    }

    private var kimiDetachedToolTurns: [String: String] {
        get { kimiState.detachedToolTurns }
        set { kimiState.detachedToolTurns = newValue }
    }

    private var kimiDetachedToolLocations: [String: JSONValue] {
        get { kimiState.detachedToolLocations }
        set { kimiState.detachedToolLocations = newValue }
    }

    private var kimiAwaitingDetachedTurn: Bool {
        get { kimiState.awaitingDetachedTurn }
        set {
            kimiState.awaitingDetachedTurn = newValue
            updateKimiWireTailerActivity()
        }
    }

    var kimiSuppressEmptyTurnFailure: Bool {
        get { kimiState.suppressEmptyTurnFailure }
        set { kimiState.suppressEmptyTurnFailure = newValue }
    }

    private var kimiLastContinuation: String? {
        get { kimiState.lastContinuation }
        set { kimiState.lastContinuation = newValue }
    }

    private var kimiLastTurnReason: String? {
        get { kimiState.lastTurnReason }
        set { kimiState.lastTurnReason = newValue }
    }

    private var kimiLastTurnStopReason: String? {
        get { kimiState.lastTurnStopReason }
        set { kimiState.lastTurnStopReason = newValue }
    }

    private var kimiLastTurnErrorCode: String? {
        get { kimiState.lastTurnErrorCode }
        set { kimiState.lastTurnErrorCode = newValue }
    }

    private var kimiLastTurnError: String? {
        get { kimiState.lastTurnError }
        set { kimiState.lastTurnError = newValue }
    }

    private var kimiStaleUncommittedTask: Task<Void, Never>? {
        get { kimiState.staleUncommittedTask }
        set { kimiState.staleUncommittedTask = newValue }
    }

    func shutDownKimiStartFailure() {
        kimiState.wireTailer?.shutDown()
        kimiState.wireTailer = nil
    }

    func resolveKimiWantedMode(interaction: InteractionMode, defaultMode: String?) throws -> String? {
        guard configuration.provider == .kimi else { return defaultMode }
        let wantedMode: String?
        if interaction != .plan {
            wantedMode = switch runtimeMode {
            case .supervised, .autoAcceptEdits: "default"
            case .auto: "auto"
            case .fullAccess: "yolo"
            }
        } else {
            wantedMode = defaultMode
        }
        if wantedMode == nil || !availableModeIDs.contains(wantedMode ?? "") {
            throw ProviderError.failed(AppText.localized("Kimi Code did not advertise the requested permission or interaction mode. Choose a supported mode and try again."))
        }
        return wantedMode
    }

    func isKimiPermissionQuestion(toolCall: JSONValue, options: [JSONValue]) -> Bool {
        configuration.provider == .kimi && (toolCall["title"]?.string == "AskUserQuestion"
            || options.contains { $0["optionId"]?.string?.hasPrefix("q0_") == true })
    }

    func isKimiPermissionPlan(options: [JSONValue]) -> Bool {
        configuration.provider == .kimi && options.contains { $0["optionId"]?.string?.hasPrefix("plan_") == true }
    }

    func makeKimiPermissionQuestion(
        key: String,
        call: ToolCall,
        toolCall: JSONValue,
        options: [JSONValue]
    ) -> (request: QuestionRequest, optionIDs: [String: String])? {
        var choices: [QuestionRequest.Choice] = []
        var optionIDs: [String: String] = [:]
        for option in options where option["kind"]?.string == "allow_once" {
            guard let optionID = option["optionId"]?.string, let label = option["name"]?.string else { continue }
            choices.append(.init(label: label, detail: nil))
            optionIDs[label] = optionID
        }
        guard !choices.isEmpty, Set(choices.map(\.label)).count == choices.count else { return nil }
        let request = QuestionRequest(id: key, questions: [
            .init(id: "q0", header: call.title, prompt: permissionDetail(toolCall) ?? call.title,
                  choices: choices, allowsMultiple: false, allowsOther: false, isSecret: false)
        ])
        return (request: request, optionIDs: optionIDs)
    }

    // MARK: - Kimi Code wire continuation bridge

    private static let kimiAuthErrorCodes: Set<String> = [
        "provider.auth_error", "auth.login_required", "auth.token_missing",
        "auth.token_unauthorized", "auth.provisioning_required", "auth.model_not_resolved",
    ]
    private static let kimiFileToolNames: Set<String> = ["Read", "Write", "Edit", "Glob", "Grep"]

    func startKimiWireTailer(sessionID: String, environment: [String: String]) {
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

    func updateKimiWireTailerActivity() {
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

    func pruneKimiDetachedToolStateIfIdle() {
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
        finishKimiPrompt("cancelled", error: nil, generation: generation)
        stop()
        return true
    }

    func shutDownKimiWire(clearBackgroundTasks: Bool) {
        kimiStaleUncommittedTask?.cancel()
        kimiStaleUncommittedTask = nil
        kimiState.wireFlushNeeded = false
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
        kimiState.wireFlushNeeded = true
        if let existing = kimiState.wireFlushTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.kimiState.wireFlushTask = nil
                self.kimiState.wireFlushNeeded = false
            }
            while self.kimiState.wireFlushNeeded, !self.isStopping, let tailer = self.kimiWireTailer {
                self.kimiState.wireFlushNeeded = false
                while !self.isStopping, self.kimiWireTailer === tailer {
                    let batch = await tailer.takeLines()
                    if !batch.lines.isEmpty {
                        self.kimiState.onWireBatch?(batch.lines.count, batch.byteCount)
                        for line in batch.lines {
                            self.enqueueEvent { [weak self] in
                                await self?.handleKimiWireLine(line)
                            }
                        }
                        await self.eventTask?.value
                    }
                    if !batch.hasMore { break }
                }
            }
        }
        kimiState.wireFlushTask = task
        await task.value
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
            finishKimiPrompt("cancelled", error: nil, generation: generation)
        } else {
            finishKimiPrompt("end_turn", error: nil, generation: generation)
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
final class KimiWireTailer: @unchecked Sendable {
    static let maxBatchBytes = 1_048_576
    static let maxBatchLines = 2_000

    struct Batch: Sendable {
        let lines: [String]
        let byteCount: Int
        let hasMore: Bool
    }

    private static let activePollInterval: DispatchTimeInterval = .milliseconds(80)
    private static let activePollLeeway: DispatchTimeInterval = .milliseconds(20)
    private static let idlePollInterval: DispatchTimeInterval = .milliseconds(1000)
    private static let idlePollLeeway: DispatchTimeInterval = .milliseconds(250)
    private static let sessionsScanThrottle: Duration = .seconds(1)
    private static let readChunkSize = 65_536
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
    private var fileSourceGeneration: UInt64 = 0
    private var sessionDirURL: URL?
    private var pendingIndexedDirURL: URL?
    private var lastIndexStamp: FileStamp?
    private var lastSessionsScan: ContinuousClock.Instant?
    private var handle: FileHandle?
    private var offset: UInt64 = 0
    private var skipExistingOnFirstOpen: Bool
    private var remainder = Data()
    private var pendingLines: [String] = []
    private var pendingBytes = 0
    private var rotationPending = false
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

    func takeLines() async -> Batch {
        await withCheckedContinuation { continuation in
            queue.async {
                self.poll(notifyIfNeeded: false)
                let drained = self.pendingLines
                let drainedBytes = self.pendingBytes
                self.pendingLines.removeAll(keepingCapacity: drained.count <= 64)
                self.pendingBytes = 0
                let more = self.hasUnreadData()
                self.notifyScheduled = more
                continuation.resume(returning: Batch(lines: drained, byteCount: drainedBytes, hasMore: more))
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
            self.pendingBytes = 0
        }
    }

    private var isBatchFull: Bool {
        !pendingLines.isEmpty && (pendingLines.count >= Self.maxBatchLines || pendingBytes >= Self.maxBatchBytes)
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
        fileSourceGeneration &+= 1
        let generation = fileSourceGeneration
        let boxed = UncheckedHandle(handle: handle)
        source.setEventHandler { [weak self] in
            guard let self, !self.closed, self.fileSourceGeneration == generation,
                  let current = self.fileSource else { return }
            let flags = current.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.rotationPending = true
            }
            self.poll(notifyIfNeeded: true)
        }
        source.setCancelHandler {
            try? boxed.handle.close()
        }
        fileSource = source
        source.resume()
    }

    private func closeHandle() {
        fileSourceGeneration &+= 1
        rotationPending = false
        if let source = fileSource {
            fileSource = nil
            handle = nil
            source.cancel()
        } else if let existing = handle {
            handle = nil
            try? existing.close()
        }
    }

    private func wireFileURL() -> URL? {
        resolveSessionDirectory()?.appendingPathComponent("agents/main/wire.jsonl", isDirectory: false)
    }

    @discardableResult
    private func openHandleIfNeeded() -> Bool {
        if handle != nil { return true }
        guard let wireURL = wireFileURL(),
              let opened = try? FileHandle(forReadingFrom: wireURL) else { return false }
        if skipExistingOnFirstOpen {
            offset = (try? opened.seekToEnd()) ?? 0
            skipExistingOnFirstOpen = false
        }
        handle = opened
        rotationPending = false
        attachFileSource(for: opened)
        return true
    }

    private func isHandleRotated(_ handle: FileHandle, wireURL: URL) -> Bool {
        var fdStat = stat()
        guard Darwin.fstat(handle.fileDescriptor, &fdStat) == 0 else { return false }
        var pathStat = stat()
        if stat(wireURL.path, &pathStat) != 0 {
            return errno == ENOENT
        }
        return fdStat.st_dev != pathStat.st_dev || fdStat.st_ino != pathStat.st_ino
    }

    private func hasUnreadData() -> Bool {
        guard !closed else { return false }
        if !pendingLines.isEmpty { return true }
        guard let handle else { return false }
        if let endOffset = try? handle.seekToEnd(), endOffset != offset {
            return true
        }
        if rotationPending { return true }
        if let wireURL = wireFileURL(), isHandleRotated(handle, wireURL: wireURL) {
            rotationPending = true
            return true
        }
        return false
    }

    private func rewindUnconsumedRemainder() {
        guard !remainder.isEmpty else { return }
        let unconsumed = UInt64(remainder.count)
        offset = offset >= unconsumed ? offset - unconsumed : 0
        remainder.removeAll(keepingCapacity: false)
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
        if isBatchFull {
            if notifyIfNeeded, !notifyScheduled {
                notifyScheduled = true
                onAvailable()
            }
            return
        }

        // Allow at most one switch from a drained rotated file to its replacement per poll.
        var switchedAfterRotation = false
        while !closed && !isBatchFull {
            guard openHandleIfNeeded(), let handle else { break }
            do {
                let endOffset = try handle.seekToEnd()
                if endOffset < offset {
                    offset = 0
                    remainder.removeAll(keepingCapacity: false)
                }

                if endOffset > offset {
                    try handle.seek(toOffset: offset)
                    var bytesReadThisPoll = 0
                    while !closed && !isBatchFull && offset < endOffset {
                        let remainingReadBudget: Int
                        if pendingLines.isEmpty {
                            remainingReadBudget = Self.maxBatchBytes - bytesReadThisPoll
                        } else {
                            let batchRemaining = Self.maxBatchBytes - pendingBytes - remainder.count
                            let pollRemaining = Self.maxBatchBytes - bytesReadThisPoll
                            remainingReadBudget = min(batchRemaining, pollRemaining)
                        }
                        if remainingReadBudget <= 0 {
                            if !pendingLines.isEmpty {
                                rewindUnconsumedRemainder()
                            }
                            break
                        }
                        let toRead = min(Self.readChunkSize, remainingReadBudget)
                        guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else { break }
                        offset += UInt64(chunk.count)
                        bytesReadThisPoll += chunk.count
                        if consume(chunk) {
                            break
                        }
                        if !pendingLines.isEmpty && pendingBytes + remainder.count >= Self.maxBatchBytes {
                            rewindUnconsumedRemainder()
                            break
                        }
                    }
                }

                if offset >= endOffset {
                    let latestEndOffset = (try? handle.seekToEnd()) ?? endOffset
                    if offset >= latestEndOffset {
                        if !rotationPending, let wireURL = wireFileURL(), isHandleRotated(handle, wireURL: wireURL) {
                            rotationPending = true
                        }
                        if rotationPending {
                            closeHandle()
                            offset = 0
                            remainder.removeAll(keepingCapacity: false)
                            if !switchedAfterRotation {
                                switchedAfterRotation = true
                                _ = openHandleIfNeeded()
                                if pendingLines.isEmpty {
                                    continue
                                }
                            }
                        }
                    }
                }
                break
            } catch {
                closeHandle()
                break
            }
        }

        if notifyIfNeeded, !pendingLines.isEmpty, !notifyScheduled {
            notifyScheduled = true
            onAvailable()
        }
    }

    /// Appends `chunk` to `remainder` and extracts complete lines within the batch limits.
    /// Returns `true` if a batch limit was hit and unconsumed bytes were rewound.
    private func consume(_ chunk: Data) -> Bool {
        remainder.append(chunk)
        var cursor = remainder.startIndex
        var hitLimit = false
        while let newline = remainder[cursor...].firstIndex(of: 0x0A) {
            let nextCursor = remainder.index(after: newline)
            let rawLineBytes = remainder.distance(from: cursor, to: nextCursor)
            let slice = remainder[cursor..<newline]
            if slice.isEmpty {
                cursor = nextCursor
                continue
            }
            var line = String(decoding: slice, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty {
                cursor = nextCursor
                continue
            }
            if !pendingLines.isEmpty && (pendingLines.count >= Self.maxBatchLines || pendingBytes + rawLineBytes > Self.maxBatchBytes) {
                hitLimit = true
                break
            }
            pendingLines.append(line)
            pendingBytes += rawLineBytes
            cursor = nextCursor
            if pendingLines.count >= Self.maxBatchLines || pendingBytes >= Self.maxBatchBytes {
                hitLimit = true
                break
            }
        }
        if cursor > remainder.startIndex {
            remainder = Data(remainder[cursor...])
        }
        if hitLimit {
            rewindUnconsumedRemainder()
            return true
        }
        if remainder.count > Self.maxRemainderBytes {
            remainder.removeAll(keepingCapacity: false)
        }
        return false
    }
}
