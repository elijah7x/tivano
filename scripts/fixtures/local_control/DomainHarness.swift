import Foundation
import Observation
import UniformTypeIdentifiers

// Only surrounding framework/provider/storage dependencies are synthetic. Selected
// production declarations are injected verbatim by local_control_domain_checks.py.
// No App entry point, real Store, account, process, UI or user defaults is initialized.
enum RuntimeMode: String, Codable, Sendable { case supervised, fullAccess, autoAcceptEdits }
enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case codex, claude, opencode, grok, tivanoCode, minimaxCode, zcode, devin, antigravity, copilot, commandcode, pi, kimi, omp, dsh
    static let retiredCursorRawValue = "cursor"
    static let retiredTivanoCodeDefaults: [String: String] = [
        "deepseek": "deepseek-v4-pro",
        "meta": "muse-spark-1.3",
        "zai": "glm-5.3",
    ]
    static let retiredRawValues = [
        "opencodeGo": "opencode",
        Self.retiredCursorRawValue: "grok",
        "deepseek": "tivanoCode",
        "meta": "tivanoCode",
        "zai": "tivanoCode",
    ]
    init?(storedValue raw: String) {
        self.init(rawValue: Self.retiredRawValues[raw] ?? raw)
    }
    static func migratedTivanoCodeModel(_ model: String?, fromRawProvider raw: String?, fillDefault: Bool) -> String? {
        guard let raw, let defaultModel = retiredTivanoCodeDefaults[raw] else { return model }
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return fillDefault ? "\(raw)/\(defaultModel)" : nil
        }
        let prefix = "\(raw)/"
        if trimmed.hasPrefix(prefix) { return trimmed }
        return "\(prefix)\(trimmed)"
    }
    var isAPIKeyBased: Bool { self == .tivanoCode }
    func supports(_ mode: RuntimeMode) -> Bool { self != .dsh || mode != .supervised }
    func supported(_ mode: RuntimeMode) -> RuntimeMode { supports(mode) ? mode : .autoAcceptEdits }
}
enum DshAgentMode: String, Codable, Sendable { case standard }
enum InteractionMode: String, Codable, Sendable { case build, plan }
enum TurnStatus: String, Codable, Sendable { case running, completed, interrupted, failed }
struct HydraPair: Codable, Hashable, Sendable {
    var id = UUID()
    var provider: ProviderKind
    var orchestratorModel: String?
    var orchestratorEffort: String?
}
struct HydraHeadInfo: Codable, Hashable, Sendable {
    var targetCheckout: String?
    var index = 0
    var status: Status = .running
}
enum PermissionLowering { static func note(provider: ProviderKind, from: RuntimeMode, to: RuntimeMode) {} }
struct EmptyDefaults: Sendable {
    static let standard = EmptyDefaults()
    func object(forKey: String) -> Any? { nil }
}
enum CaptureRun {
    static let isEnabled = false
    static let defaults: EmptyDefaults? = .standard
    static let storageRoot: URL? = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
}
enum AppInfo { static let libraryName = "Synthetic Local Control" }
enum Chrome { static func localized(_ key: String) -> String { key } }
enum SyntheticTheme { case system }
struct SyntheticThemeSpec: Sendable { var serif = false, handDrawnIcons = false }
enum ThemeManager {
    nonisolated(unsafe) static var style: ThemeStyle = .liquidGlass
    static func apply(theme: SyntheticTheme, style: ThemeStyle) { self.style = style }
    static var spec: SyntheticThemeSpec { .init(serif: style == .create, handDrawnIcons: style == .create) }
}
@MainActor final class TypeScale { static let shared = TypeScale(); var serif = false, handDrawnIcons = false }
@MainActor final class SyntheticWorkspace { var accessibilityDisplayShouldReduceMotion = false }
@MainActor enum NSWorkspace { static let shared = SyntheticWorkspace() }
enum AppIconChoice { case automatic }
@MainActor final class AppIconManager { static let shared = AppIconManager(); var applied: [ThemeStyle] = []
    func apply(choice: AppIconChoice, style: ThemeStyle) { applied.append(style) }
    func applyAfterThemeSwitch(choice: AppIconChoice, style: ThemeStyle) { applied.append(style) }
}
enum ProviderError: LocalizedError { case failed(String), notRunning, notInstalled(ProviderKind)
    var errorDescription: String? { if case .failed(let value) = self { return value }; return "synthetic_not_running" }
}

/* TEXT_GENERATION_PRODUCTION */

@MainActor final class MemoryDefaults {
    var values: [String: Any] = [:]
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

@MainActor final class Settings {
    enum Key {
        static let externalControlEnabled = "externalControlEnabled"
        static let themeStyle = "themeStyle", weatherWindow = "weatherWindow", textGeneration = "textGeneration"
        static let cliInstallationTarget = "cliInstallationTarget"
    }
    let defaults = MemoryDefaults()
    var appIconChoice: AppIconChoice = .automatic
    var onExternalControlChanged: (() -> Void)?
    var disabled: Set<ProviderKind> = []
    var hydraPairs: [HydraPair] = []
    func isEnabled(_ provider: ProviderKind) -> Bool { !disabled.contains(provider) }
    /* SETTINGS_PRODUCTION */
    init() {
        externalControlEnabled = false; themeStyle = .liquidGlass
        weatherWindowEnabled = true; textGeneration = .automatic
        cliInstallationTarget = nil
    }
}

struct ProviderStatus: Sendable {
    enum Auth: Sendable { case unknown, signedOut, signedIn(String?) }
    var auth: Auth = .signedIn(nil)
    var isInstalled = true
}
struct ModelOption: Sendable { var id: String; var defaultEffort: String? }
@MainActor final class Registry {
    var statuses: [ProviderKind: ProviderStatus] = [:]
    var catalog = [ModelOption(id: "synthetic-model", defaultEffort: nil)]
    func status(_ provider: ProviderKind) -> ProviderStatus { statuses[provider] ?? ProviderStatus() }
    func models(for provider: ProviderKind) -> [ModelOption] { catalog }
    // Synthetic catalog IDs are exact; provider alias resolution is outside this harness.
    func model(_ id: String?, for provider: ProviderKind) -> ModelOption? { models(for: provider).first { $0.id == id } }
}

@MainActor enum Setup {
    static var isRepository = true
    static var failAdd = false
    static var deletedBranches: [String] = []
    static var afterAdd: (@MainActor () -> Void)?
    static var scriptStarted = false
    static var scriptContinuation: CheckedContinuation<ShellResult, Never>?
}
struct ShellResult: Sendable { var status: Int32; var succeeded: Bool { status == 0 } }
struct Git: Sendable {
    var path: String
    init(_ path: String) { self.path = path }
    @MainActor func isRepository() async -> Bool { Setup.isRepository }
    func hasCommits() async -> Bool { true }
    @MainActor func addWorktree(at path: String, branch: String, base: String?) async throws {
        if Setup.failAdd { throw ProviderError.failed("synthetic_git_failure") }
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        Setup.afterAdd?()
    }
    func removeWorktree(at path: String, force: Bool = false) async throws {
        try FileManager.default.removeItem(atPath: path)
    }
    @MainActor func deleteBranch(_ branch: String) async throws { Setup.deletedBranches.append(branch) }
}
@MainActor enum Shell {
    static func run(_ executable: URL, _ args: [String], in directory: URL, timeout: TimeInterval, outputLimit: Int?) async throws -> ShellResult {
        Setup.scriptStarted = true
        return await withCheckedContinuation { Setup.scriptContinuation = $0 }
    }
}
enum Storage {
    static let worktreesDirectory = CaptureRun.storageRoot!.appendingPathComponent("worktrees", isDirectory: true)
}
@MainActor final class DiskWriter {
    static let shared = DiskWriter()
    var succeeds = true
    func writeThreadSynchronously(_ snapshot: Int) -> Bool { succeeds }
}

/* TURN_UPDATE_PRODUCTION */

@MainActor final class AppModel {
    var projectsRevision: UInt64 = 0
    var threadsRevision: UInt64 = 0
    var controlThreadMembershipRevision: UInt64 = 0
    var projects: [Project] = [] { didSet { projectsRevision &+= 1 } }
    var threads: [ChatThread] = [] { didSet { threadsRevision &+= 1; controlThreadMembershipRevision &+= 1 } }
    var creatingWorktrees: Set<UUID> = []
    var isLibraryLoaded = true
    var persistenceEnabled = true
    var libraryWritesBlocked = false
    var commitSucceeds = true
    var committed: Library?
    var selectedThreadID: UUID?
    var uiDraft = "untouched UI draft"
    let settings = Settings()
    let providers = Registry()
    var localControl = AppControlService()
    var runtimes: [UUID: ThreadRuntime] = [:]
    func project(_ id: UUID?) -> Project? { projects.first { $0.id == id } }
    func thread(_ id: UUID) -> ChatThread? { threads.first { $0.id == id } }
    var existingRuntimeReads = 0
    func existingRuntime(for id: UUID) -> ThreadRuntime? { existingRuntimeReads += 1; return runtimes[id] }
    func children(of id: UUID) -> [ChatThread] { threads.filter { $0.parentThreadID == id } }
    func hydraIsOn(_ thread: ChatThread) -> Bool { thread.hydraEnabled }
    func updateThread(_ id: UUID, _ change: (inout ChatThread) -> Void) { if let index = threads.firstIndex(where: { $0.id == id }) { change(&threads[index]) } }
    func currentLibrary() -> Library { var library = Library(); library.projects = projects; library.threads = threads; return library }
    func commitLibrary(_ library: Library) -> Bool { if commitSucceeds { committed = library }; return commitSucceeds }
    enum Engine { case claude, codex, grok, pi, antigravity }
    func textEngine(preferring: ProviderKind?) -> Engine? {
        switch settings.textGeneration {
        case .off: nil
        case .codex: .codex
        case .grok: .grok
        case .pi: .pi
        case .claude, .automatic: .claude
        }
    }
    /// The seeding itself reads model settings outside this harness; here it only marks the chat.
    func seedSameModelEffort(_ thread: inout ChatThread) { thread.sameModelEfforts = ["seeded": "low"] }
    /* APPMODEL_PRODUCTION */
    /* HYDRA_PRODUCTION */
}

@MainActor final class AppControlService {
    let instance = UUID()
    var isShuttingDown = false
    /* THREAD_CACHE_PRODUCTION */
    /* SERVICE_PRODUCTION */
    /* DRAFT_PRODUCTION */
    func continuation(_ mode: ControlContinuation, _ thread: ChatThread) throws -> ControlContinuation { try resolveContinuation(mode, thread: thread) }
    func settings(_ app: AppModel) -> [ControlSetting] { settingsSnapshot(app) }
    func set(_ write: ControlSettingsWrite, _ app: AppModel) throws { try applySetting(write, app: app) }
    func summaries(_ app: AppModel) -> [ControlProvider] { providerSummaries(app) }
    func query(_ query: ControlThreadQuery, _ app: AppModel) throws -> ControlListPage<ControlThread> { try listThreads(query, app: app) }
}

enum RuntimePhase { case idle, starting, running }
enum ProviderEvent { case turnStarted(providerTurnID: String?), turnCompleted(status: TurnStatus, error: String?), approval }
@MainActor final class ThreadRuntime {
    let threadID: UUID
    let app: AppModel?
    var thread: ChatThread? { app?.thread(threadID) }
    var phase = RuntimePhase.idle
    var isReverting = false, isVoiceOrchestrator = false, hydraStartupPending = false
    var hasWorkingHelpers = false, isWaitingForLimit = false, hydraFlushScheduled = false, isStartingSession = false
    var backgroundTasks: [String] = [], followUps: [Int] = [], hydraPendingReports: [Int] = [], turns: [Int] = []
    var approvals: [String] = [], questions: [String] = []
    var chimeraCasting: Int?
    var pendingSend: Int?
    var providerHistoryOperation: Task<Void, Never>?, hydraLanding: Task<Void, Never>?
    var finishingTurnID: UUID?, closingTurnID: UUID?, currentTurnID: UUID?
    var hasSentPrompts = false
    var beforeLoaded: (() -> Void)?
    var sent: [(text: String, id: UUID?)] = []
    var draft = "reader's untouched draft"
    var interruptRequested = false
    var persistenceEnabled = true
    /* RUNTIME_STATE_PRODUCTION */
    init(_ app: AppModel, _ threadID: UUID) { self.app = app; self.threadID = threadID }
    func ensureLoaded() async { await Task.yield(); beforeLoaded?() }
    func startTurn(text: String, attachments: [Int], externalTurnID: UUID?, userInitiated: Bool = false) async { sent.append((text, externalTurnID)); currentTurnID = externalTurnID; phase = .starting }
    func interrupt() { interruptRequested = true }
    func flushFollowUpsIfIdle() {}
    func snapshotForSave() -> Int { 1 }
    /* RUNTIME_PRODUCTION */
    func event(_ event: ProviderEvent) { publishControlEvent(event) }
    func finish(_ turnID: UUID, _ status: TurnStatus) { finishControlTurn(turnID, status: status) }
    func holdSubmission(_ turnID: UUID) { controlSendingTurns.insert(turnID) }
    func unwindSubmission(_ turnID: UUID) { completeControlSubmission(turnID) }
}

@main @MainActor struct DomainChecks {
    static var passed: [String] = []
    static func check(_ condition: @autoclosure () throws -> Bool, _ name: String) throws {
        guard try condition() else { throw Failure(name: name) }; passed.append(name); print("PASS \(name)")
    }
    struct Failure: Error { var name: String }
    static func rejects(_ code: ControlFailure.Code, _ name: String, detail: String? = nil, _ action: () throws -> Void) throws {
        do { try action() } catch let error as ControlFailure {
            try check(error.code == code && (detail == nil || error.detail == detail), name); return
        }
        throw Failure(name: "Expected \(code): \(name)")
    }

    static func checkHydra() async throws {
        let app = AppModel()
        app.selectedThreadID = UUID()
        let selected = app.selectedThreadID
        var request = ControlCreate(ticket: ControlTicket(instance: app.localControl.instance), projectID: nil,
                                    workspace: .local, provider: "codex", hydra: false)
        let disabledPerChat = try app.createExternalThread(request, provider: .codex)
        try check(!disabledPerChat.hydraEnabled && disabledPerChat.hydraPairID == nil && disabledPerChat.runtimeMode == .supervised
                  && app.committed?.threads.contains(where: { $0.id == disabledPerChat.id && !$0.hydraEnabled }) == true,
                  "per-chat --hydra off creates a supervised thread with sub-agents disabled")
        request.hydra = true
        let unpaired = try app.createExternalThread(request, provider: .codex)
        try check(unpaired.sameModelEfforts == ["seeded": "low"], "an external chat starts its same-model sub-agents like any new chat")
        try check(unpaired.hydraEnabled && unpaired.hydraPairID == nil && unpaired.runtimeMode == .supervised
                  && app.committed?.threads.contains(where: { $0.id == unpaired.id && $0.hydraEnabled }) == true,
                  "per-chat --hydra on works directly without a global switch or configured pair and stays supervised")
        let pair = HydraPair(provider: .codex, orchestratorModel: "synthetic-model", orchestratorEffort: "high")
        app.settings.hydraPairs = [pair]
        let lead = try app.createExternalThread(request, provider: .codex)
        try check(lead.hydraEnabled && lead.hydraPairID == pair.id && lead.model == pair.orchestratorModel && lead.effort == pair.orchestratorEffort,
                  "Hydra creation inherits an available pair lead model and effort when no model is requested")
        try check(lead.runtimeMode == .supervised && lead.temporaryHydraPair == nil
                  && app.committed?.threads.contains(where: { $0.id == lead.id && $0.hydraEnabled }) == true,
                  "Hydra creation persists its explicit configuration without granting full access")
        try check(app.selectedThreadID == selected && app.uiDraft == "untouched UI draft",
                  "Hydra creation leaves selection and the UI draft untouched")
        app.providers.catalog.append(ModelOption(id: "explicit-model", defaultEffort: nil))
        request.model = "explicit-model"
        let explicit = try app.createExternalThread(request, provider: .codex)
        try check(explicit.hydraPairID == pair.id && explicit.model == request.model && explicit.effort == nil,
                  "an explicit Hydra model is not overwritten by pair model or effort")
        request.model = nil
        app.settings.hydraPairs[0].orchestratorModel = "unavailable-model"
        let unavailable = try app.createExternalThread(request, provider: .codex)
        try check(unavailable.model == nil && unavailable.effort == pair.orchestratorEffort,
                  "an unavailable pair model is not selected but its effort is retained")
        request.hydra = false
        let ordinary = try app.createExternalThread(request, provider: .codex)
        try check(!ordinary.hydraEnabled && ordinary.hydraPairID == nil && ordinary.model == nil && ordinary.effort == nil,
                  "explicit Hydra off does not inherit a configured pair")
        let metadata = try app.localControl.query(ControlThreadQuery(), app)
        try check(metadata.items.first(where: { $0.id == lead.id })?.hydra == true,
                  "thread metadata advertises Hydra on the lead")
        try check(metadata.items.first(where: { $0.id == ordinary.id })?.hydra == false
                  && metadata.items.first(where: { $0.id == disabledPerChat.id })?.hydra == false,
                  "thread metadata reports Hydra off for threads created with --hydra off")

        var head = lead
        head.id = UUID(); head.parentThreadID = lead.id; head.hydra = HydraHeadInfo()
        app.threads.append(head)
        try check(try app.localControl.requireOrdinaryThread(lead.id, app: app).id == lead.id,
                  "a Hydra lead with only heads remains eligible for local control")
        try rejects(.unsupported, "local control cannot submit directly to a Hydra head") {
            _ = try app.localControl.requireOrdinaryThread(head.id, app: app)
        }
        let runtime = ThreadRuntime(app, lead.id)
        try rejects(.busy, "a running Hydra head blocks external reservation on its lead") {
            try runtime.reserveExternalSubmission(turnID: UUID(), continuation: .fresh) { _ in }
        }
        try check(runtime.sent.isEmpty && runtime.followUps.isEmpty, "busy Hydra reservation neither sends nor queues")
        app.updateThread(head.id) { $0.hydra?.status = .completed }
        let turnID = UUID()
        try runtime.reserveExternalSubmission(turnID: turnID, continuation: .fresh) { _ in }
        await runtime.submitExternal(text: "drive Hydra lead", turnID: turnID)
        try check(runtime.sent.count == 1 && runtime.sent[0].id == turnID && runtime.sent[0].text == "drive Hydra lead",
                  "completed heads allow an external turn through the Hydra lead front door")
        try check(runtime.draft == "reader's untouched draft" && runtime.followUps.isEmpty,
                  "Hydra lead submission neither consumes the draft nor queues")
        runtime.finish(turnID, .completed)

        let race = ThreadRuntime(app, lead.id)
        let raceID = UUID()
        var failure: ControlFailure?
        try race.reserveExternalSubmission(turnID: raceID, continuation: .fresh) { failure = $0.failure }
        race.beforeLoaded = { app.updateThread(head.id) { $0.hydra?.status = .running } }
        await race.submitExternal(text: "must not race a head", turnID: raceID)
        try check(failure?.code == .busy && race.sent.isEmpty && race.followUps.isEmpty,
                  "a head starting during history load rejects the accepted submission as busy without queueing")
    }

    static func checkFailureClassification() async throws {
        let messages: [(category: String, samples: [String])] = [
            ("authentication", [
                "Sign in to continue.",
                "请登录后继续。",
                "請登入後繼續。",
                "続行するにはサインインしてください。",
                "계속하려면 로그인하세요.",
                "Connectez-vous pour continuer.",
                "Impossible de se connecter au compte Claude.",
            ]),
            ("continuation", [
                "Context window exceeded.",
                "上下文窗口已超出。",
                "已超出上下文視窗。",
                "コンテキストウィンドウの上限を超えました。",
                "컨텍스트 창을 초과했습니다.",
                "La fenêtre de contexte est dépassée.",
                "Ce fil est introuvable.",
            ]),
            ("usage_limit", [
                "Usage quota exceeded.",
                "用量配额已超出。",
                "已超出使用量配額。",
                "使用量の上限を超えました。",
                "사용량 할당량을 초과했습니다.",
                "Le quota d'utilisation est dépassé.",
            ]),
            ("not_installed", [
                "CLI is not installed.",
                "尚未安装 CLI。",
                "尚未安裝 CLI。",
                "CLI がインストールされていません。",
                "CLI가 설치되어 있지 않습니다.",
                "La CLI n'est pas installée.",
            ]),
            ("permission", [
                "Permission denied.",
                "权限被拒绝。",
                "權限被拒絕。",
                "権限が拒否されました。",
                "권한이 거부되었습니다.",
                "Autorisation refusée.",
            ]),
            ("provider_or_transport", [
                "Connection closed.",
                "连接已关闭。",
                "連線已關閉。",
                "接続が閉じられました。",
                "연결이 닫혔습니다.",
                "Connexion fermée.",
                "Configuration file not found.",
                "Profil introuvable.",
                "Impossible de se connecter au serveur.",
            ]),
        ]
        let app = AppModel()
        let request = ControlCreate(ticket: ControlTicket(instance: app.localControl.instance), projectID: nil,
                                    workspace: .local, provider: "codex")
        let thread = try app.createExternalThread(request, provider: .codex)
        for message in messages {
            let expected = ControlFailure(code: message.category == "continuation" ? .continuationUnavailable : .providerFailure,
                                          detail: message.category)
            for text in message.samples {
                let classified = ControlFailureClassifier.classify(ProviderError.failed(text))
                try check(classified == expected,
                          "localized provider message retains \(message.category) failure: \(text)")
                let runtime = ThreadRuntime(app, thread.id)
                let turnID = UUID()
                var completion: ControlTurnUpdate?
                try runtime.reserveExternalSubmission(turnID: turnID, continuation: .fresh) { completion = $0 }
                await runtime.submitExternal(text: "synthetic classification turn", turnID: turnID)
                runtime.event(.turnCompleted(status: .failed, error: text))
                runtime.finish(turnID, .failed)
                try check(completion?.state == .failed && completion?.failure == expected,
                          "runtime completion preserves \(message.category): \(text)")
            }
        }
        let typed: [(error: any Error, category: String)] = [
            (ProviderError.notInstalled(.codex), "not_installed"),
            (ProviderError.notInstalled(.tivanoCode), "authentication"),
            (ProviderError.notRunning, "provider_or_transport"),
            (ResetCreditError.codexUnavailable, "not_installed"),
            (ClaudeCredentialError.invalidCredential, "authentication")
        ]
        for value in typed {
            try check(ControlFailureClassifier.classify(value.error) == ControlFailure(code: .providerFailure, detail: value.category),
                      "typed \(String(describing: value.error)) failure is \(value.category)")
        }
        let original = ControlFailure(code: .busy, detail: "synthetic_busy")
        try check(ControlFailureClassifier.classify(original) == original, "existing control failure retains its code and diagnostic detail")
    }

    static func checkDraftAppend(root: URL) throws {
        let trimmed = try AppControlService.validatedDraftText("  \n hello\nworld \t\n ")
        try check(trimmed == "hello\nworld", "validatedDraftText trims leading and trailing whitespace and newlines")
        try rejects(.invalidRequest, "validatedDraftText rejects empty text", detail: "empty_text") {
            _ = try AppControlService.validatedDraftText("")
        }
        try rejects(.invalidRequest, "validatedDraftText rejects whitespace-only text", detail: "empty_text") {
            _ = try AppControlService.validatedDraftText("  \n")
        }
        try rejects(.invalidRequest, "validatedDraftText rejects leading slash command", detail: "slash_command") {
            _ = try AppControlService.validatedDraftText("/compact")
        }
        try rejects(.invalidRequest, "validatedDraftText rejects slash command after leading whitespace", detail: "slash_command") {
            _ = try AppControlService.validatedDraftText("  /plan")
        }
        let exactASCII = String(repeating: "a", count: LocalControl.maxText)
        let validatedASCII = try AppControlService.validatedDraftText(exactASCII)
        try check(validatedASCII == exactASCII, "validatedDraftText accepts exact maxText ASCII bytes")
        try rejects(.bounds, "validatedDraftText rejects maxText plus one ASCII byte", detail: "text_too_long") {
            _ = try AppControlService.validatedDraftText(exactASCII + "a")
        }
        let exactUTF8 = String(repeating: "界", count: LocalControl.maxText / 3) + String(repeating: "a", count: LocalControl.maxText % 3)
        let validatedUTF8 = try AppControlService.validatedDraftText(exactUTF8)
        try check(exactUTF8.utf8.count == LocalControl.maxText && validatedUTF8 == exactUTF8,
                  "validatedDraftText accepts multibyte text at exact maxText UTF-8 byte boundary")
        let overUTF8 = String(repeating: "界", count: LocalControl.maxText / 3 + 1)
        try check(overUTF8.count < LocalControl.maxText && overUTF8.utf8.count > LocalControl.maxText,
                  "multibyte overflow fixture has fewer characters than maxText but exceeds UTF-8 byte limit")
        try rejects(.bounds, "validatedDraftText counts UTF-8 bytes rather than characters", detail: "text_too_long") {
            _ = try AppControlService.validatedDraftText(overUTF8)
        }

        try check(AppControlService.joinedDraftText("", "new") == "new\n",
                  "joinedDraftText replaces empty existing draft and ends with a newline")
        try check(AppControlService.joinedDraftText(" \n", "new") == "new\n",
                  "joinedDraftText replaces whitespace-only existing draft and ends with a newline")
        try check(AppControlService.joinedDraftText("Existing", "new") == "Existing\n\nnew\n",
                  "joinedDraftText appends after blank line and ends with a newline")
        try check(AppControlService.joinedDraftText("Existing\n", "new") == "Existing\n\nnew\n",
                  "joinedDraftText strips trailing whitespace before separating repeated appends")

        let directory = root.appendingPathComponent("draft-append", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let firstPNG = directory.appendingPathComponent("one.png")
        let secondPNG = directory.appendingPathComponent("two.png")
        let thirdPNG = directory.appendingPathComponent("three.png")
        try pngHeader.write(to: firstPNG)
        try pngHeader.write(to: secondPNG)
        try pngHeader.write(to: thirdPNG)

        let twoResolved = try AppControlService.validatedDraftAttachments([firstPNG.path, secondPNG.path], room: 2)
        try check(twoResolved.map { $0.resolvingSymlinksInPath() } == [
            URL(fileURLWithPath: firstPNG.path).resolvingSymlinksInPath(),
            URL(fileURLWithPath: secondPNG.path).resolvingSymlinksInPath(),
        ], "validatedDraftAttachments accepts PNG files within room and preserves order")
        try rejects(.bounds, "validatedDraftAttachments rejects excess attachments with attachment_room", detail: "attachment_room=2") {
            _ = try AppControlService.validatedDraftAttachments([firstPNG.path, secondPNG.path, thirdPNG.path], room: 2)
        }
        try rejects(.bounds, "validatedDraftAttachments checks attachment room before touching the filesystem", detail: "attachment_room=2") {
            _ = try AppControlService.validatedDraftAttachments([
                directory.appendingPathComponent("absent-1.png").path,
                directory.appendingPathComponent("absent-2.png").path,
                directory.appendingPathComponent("absent-3.png").path,
            ], room: 2)
        }
        let emptyResolved = try AppControlService.validatedDraftAttachments([], room: 0)
        try check(emptyResolved.isEmpty, "validatedDraftAttachments accepts empty attachment list when room is zero")
        try rejects(.invalidRequest, "validatedDraftAttachments rejects relative path", detail: "attachment_not_absolute") {
            _ = try AppControlService.validatedDraftAttachments(["relative/one.png"], room: 1)
        }
        try rejects(.invalidRequest, "validatedDraftAttachments rejects missing file", detail: "attachment_missing") {
            _ = try AppControlService.validatedDraftAttachments([directory.appendingPathComponent("missing.png").path], room: 1)
        }
        let folderPNG = directory.appendingPathComponent("folder.png", isDirectory: true)
        try FileManager.default.createDirectory(at: folderPNG, withIntermediateDirectories: true)
        try rejects(.invalidRequest, "validatedDraftAttachments rejects directory named folder.png", detail: "attachment_not_file") {
            _ = try AppControlService.validatedDraftAttachments([folderPNG.path], room: 1)
        }
        let notesTXT = directory.appendingPathComponent("notes.txt")
        try Data("plain text".utf8).write(to: notesTXT)
        try rejects(.invalidRequest, "validatedDraftAttachments rejects non-image file notes.txt", detail: "attachment_not_image") {
            _ = try AppControlService.validatedDraftAttachments([notesTXT.path], room: 1)
        }
        let linkPNG = directory.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: linkPNG, withDestinationURL: notesTXT)
        try rejects(.invalidRequest, "validatedDraftAttachments rejects link.png symlink pointing to notes.txt", detail: "attachment_not_image") {
            _ = try AppControlService.validatedDraftAttachments([linkPNG.path], room: 1)
        }
        let aliasTXT = directory.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: aliasTXT, withDestinationURL: firstPNG)
        let aliasResolved = try AppControlService.validatedDraftAttachments([aliasTXT.path], room: 1)
        // The returned URL itself must name the target: Storage.attach copies exactly what it is handed.
        try check(aliasResolved.map(\.lastPathComponent) == ["one.png"]
                  && aliasResolved.map { $0.resolvingSymlinksInPath() } == [URL(fileURLWithPath: firstPNG.path).resolvingSymlinksInPath()],
                  "validatedDraftAttachments accepts alias.txt symlink to PNG and returns resolved target URL")

        let exactPNG = directory.appendingPathComponent("exact.png")
        try pngHeader.write(to: exactPNG)
        let exactHandle = try FileHandle(forWritingTo: exactPNG)
        try exactHandle.truncate(atOffset: UInt64(LocalControl.maxDraftAttachmentBytes))
        try exactHandle.close()
        let exactResolved = try AppControlService.validatedDraftAttachments([exactPNG.path], room: 1)
        try check(exactResolved.map { $0.resolvingSymlinksInPath() } == [URL(fileURLWithPath: exactPNG.path).resolvingSymlinksInPath()],
                  "validatedDraftAttachments accepts sparse PNG at exact maxDraftAttachmentBytes")

        let bigPNG = directory.appendingPathComponent("big.png")
        try pngHeader.write(to: bigPNG)
        let bigHandle = try FileHandle(forWritingTo: bigPNG)
        try bigHandle.truncate(atOffset: UInt64(LocalControl.maxDraftAttachmentBytes + 1))
        try bigHandle.close()
        try rejects(.bounds, "validatedDraftAttachments rejects sparse PNG exceeding maxDraftAttachmentBytes", detail: "attachment_too_large") {
            _ = try AppControlService.validatedDraftAttachments([bigPNG.path], room: 1)
        }

        // Videos (UTType.movie) share the image path with their own 50 MiB bound; a minimal
        // ftyp box is enough because the type comes from the resolved file extension.
        let mp4Header = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x70, 0x34, 0x32])
        let movHeader = Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74, 0x20, 0x20])
        let m4vHeader = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x56, 0x20])
        let clipMP4 = directory.appendingPathComponent("clip.mp4")
        let clipMOV = directory.appendingPathComponent("clip.mov")
        let clipM4V = directory.appendingPathComponent("clip.m4v")
        try mp4Header.write(to: clipMP4)
        try movHeader.write(to: clipMOV)
        try m4vHeader.write(to: clipM4V)
        let videosResolved = try AppControlService.validatedDraftAttachments([clipMP4.path, clipMOV.path, clipM4V.path], room: 3)
        try check(videosResolved.map { $0.resolvingSymlinksInPath() } == [clipMP4, clipMOV, clipM4V].map { $0.resolvingSymlinksInPath() },
                  "validatedDraftAttachments accepts .mp4, .mov, and .m4v files within room and preserves order")
        let singleMOV = try AppControlService.validatedDraftAttachments([clipMOV.path], room: 1)
        try check(singleMOV.map { $0.resolvingSymlinksInPath() } == [clipMOV.resolvingSymlinksInPath()],
                  "validatedDraftAttachments accepts a lone .mov file when room is one")
        let mixedResolved = try AppControlService.validatedDraftAttachments([firstPNG.path, clipMP4.path, secondPNG.path, clipMOV.path], room: 4)
        try check(mixedResolved.map { $0.resolvingSymlinksInPath() } == [firstPNG, clipMP4, secondPNG, clipMOV].map { $0.resolvingSymlinksInPath() },
                  "validatedDraftAttachments accepts videos mixed with PNGs within room")
        try rejects(.bounds, "validatedDraftAttachments rejects mixed videos and images beyond room", detail: "attachment_room=3") {
            _ = try AppControlService.validatedDraftAttachments([firstPNG.path, clipMP4.path, clipMOV.path, clipM4V.path], room: 3)
        }
        let aliasVideoTXT = directory.appendingPathComponent("alias-video.txt")
        try FileManager.default.createSymbolicLink(at: aliasVideoTXT, withDestinationURL: clipMP4)
        let aliasVideoResolved = try AppControlService.validatedDraftAttachments([aliasVideoTXT.path], room: 1)
        // Like the image alias, the returned URL names the target so Storage.importSource copies the video.
        try check(aliasVideoResolved.map(\.lastPathComponent) == ["clip.mp4"]
                  && aliasVideoResolved.map { $0.resolvingSymlinksInPath() } == [clipMP4.resolvingSymlinksInPath()],
                  "validatedDraftAttachments accepts alias-video.txt symlink to clip.mp4 and returns resolved target URL")
        let fakeMP4 = directory.appendingPathComponent("fake.mp4")
        try FileManager.default.createSymbolicLink(at: fakeMP4, withDestinationURL: notesTXT)
        try rejects(.invalidRequest, "validatedDraftAttachments rejects fake.mp4 symlink pointing to notes.txt", detail: "attachment_not_image") {
            _ = try AppControlService.validatedDraftAttachments([fakeMP4.path], room: 1)
        }
        let folderMP4 = directory.appendingPathComponent("folder.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: folderMP4, withIntermediateDirectories: true)
        try rejects(.invalidRequest, "validatedDraftAttachments rejects directory named folder.mp4", detail: "attachment_not_file") {
            _ = try AppControlService.validatedDraftAttachments([folderMP4.path], room: 1)
        }
        try rejects(.invalidRequest, "validatedDraftAttachments rejects relative video path", detail: "attachment_not_absolute") {
            _ = try AppControlService.validatedDraftAttachments(["relative/clip.mp4"], room: 1)
        }
        try rejects(.invalidRequest, "validatedDraftAttachments rejects missing video", detail: "attachment_missing") {
            _ = try AppControlService.validatedDraftAttachments([directory.appendingPathComponent("missing.mp4").path], room: 1)
        }
        try check(LocalControl.maxDraftVideoAttachmentBytes == 52_428_800 && LocalControl.maxDraftVideoAttachmentBytes > LocalControl.maxDraftAttachmentBytes,
                  "video attachment bound is 50 MiB, larger than the 25 MiB image bound")
        let exactMP4 = directory.appendingPathComponent("exact.mp4")
        try mp4Header.write(to: exactMP4)
        let exactMP4Handle = try FileHandle(forWritingTo: exactMP4)
        try exactMP4Handle.truncate(atOffset: UInt64(LocalControl.maxDraftVideoAttachmentBytes))
        try exactMP4Handle.close()
        let exactMP4Resolved = try AppControlService.validatedDraftAttachments([exactMP4.path], room: 1)
        try check(exactMP4Resolved.map { $0.resolvingSymlinksInPath() } == [exactMP4.resolvingSymlinksInPath()],
                  "validatedDraftAttachments accepts sparse .mp4 at exact maxDraftVideoAttachmentBytes")
        let bigMP4 = directory.appendingPathComponent("big.mp4")
        try mp4Header.write(to: bigMP4)
        let bigMP4Handle = try FileHandle(forWritingTo: bigMP4)
        try bigMP4Handle.truncate(atOffset: UInt64(LocalControl.maxDraftVideoAttachmentBytes + 1))
        try bigMP4Handle.close()
        try rejects(.bounds, "validatedDraftAttachments rejects sparse .mp4 exceeding maxDraftVideoAttachmentBytes", detail: "attachment_too_large") {
            _ = try AppControlService.validatedDraftAttachments([bigMP4.path], room: 1)
        }
        let videoSizedPNG = directory.appendingPathComponent("video-sized.png")
        try pngHeader.write(to: videoSizedPNG)
        let videoSizedHandle = try FileHandle(forWritingTo: videoSizedPNG)
        try videoSizedHandle.truncate(atOffset: UInt64(LocalControl.maxDraftVideoAttachmentBytes))
        try videoSizedHandle.close()
        try rejects(.bounds, "validatedDraftAttachments still rejects a PNG at the video bound: images keep the 25 MiB limit", detail: "attachment_too_large") {
            _ = try AppControlService.validatedDraftAttachments([videoSizedPNG.path], room: 1)
        }
    }

    static func main() async throws {
        let root = CaptureRun.storageRoot!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppModel()
        let ticket = ControlTicket(instance: app.localControl.instance)
        app.selectedThreadID = UUID()
        let selected = app.selectedThreadID
        var request = ControlCreate(ticket: ticket, projectID: nil, workspace: .local, provider: "codex")
        let standalone = try app.createExternalThread(request, provider: .codex)
        try check(standalone.projectID == nil && !standalone.hydraEnabled && standalone.runtimeMode == .supervised, "external creation is standalone, supervised and Hydra-off")
        try check(app.selectedThreadID == selected && app.uiDraft == "untouched UI draft", "external creation does not select or consume draft")
        try check(app.committed?.threads.contains(where: { $0.id == standalone.id }) == true, "creation crosses persistence boundary before publication")
        let taskPath = try app.executionDirectory(for: standalone)
        try check(taskPath == StoragePaths.taskWorkspace(standalone.id).path && !FileManager.default.fileExists(atPath: taskPath), "standalone execution uses owned workspace but query does not create it")
        request.projectID = UUID()
        try rejects(.missingProject, "missing project never becomes standalone") { _ = try app.createExternalThread(request, provider: .codex) }
        app.commitSucceeds = false
        request.projectID = nil
        let count = app.threads.count
        try rejects(.persistence, "creation persistence failure rejects without publication") { _ = try app.createExternalThread(request, provider: .codex) }
        try check(app.threads.count == count, "failed creation leaves thread index unchanged")
        app.commitSucceeds = true
        let projectPath = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectPath, withIntermediateDirectories: true)
        var project = Project(name: "Synthetic project", path: projectPath.path)
        project.scripts = [ProjectScript(name: "setup", command: "never executed by this harness", runOnWorktreeCreate: true)]
        app.projects.append(project)
        let unavailable = Project(name: "Unavailable", path: root.appendingPathComponent("missing-project-directory").path)
        app.projects.append(unavailable)
        request.projectID = unavailable.id
        try rejects(.directoryUnavailable, "unavailable project directory fails without cwd fallback") { _ = try app.createExternalThread(request, provider: .codex) }
        request.projectID = project.id; request.workspace = .worktree
        let worktree = try app.createExternalThread(request, provider: .codex)
        try rejects(.workspacePreparing, "send/directory resolution rejects preparing worktree") { _ = try app.executionDirectory(for: worktree) }
        let preparation = Task { try await app.prepareExternalWorktree(worktree.id) }
        for _ in 0..<1_000 where !Setup.scriptStarted { await Task.yield() }
        try check(Setup.scriptStarted && app.thread(worktree.id)?.controlWorkspace?.phase == .preparing, "spawned setup script is not ready")
        Setup.scriptContinuation?.resume(returning: ShellResult(status: 0)); Setup.scriptContinuation = nil
        try await preparation.value
        try check(app.thread(worktree.id)?.controlWorkspace?.phase == .ready, "successful script completion marks worktree ready")
        try check(try app.executionDirectory(for: app.thread(worktree.id)!) != project.path, "worktree uses explicit checkout, not project fallback")
        Setup.failAdd = true
        let failed = try app.createExternalThread(request, provider: .codex)
        do { try await app.prepareExternalWorktree(failed.id) } catch {}
        try check(app.thread(failed.id)?.controlWorkspace?.phase == .failed, "worktree creation failure is retained explicitly")
        try rejects(.workspaceFailed, "failed worktree never falls back to project directory") { _ = try app.executionDirectory(for: app.thread(failed.id)!) }
        Setup.failAdd = false
        let archivedDuringAdd = try app.createExternalThread(request, provider: .codex)
        Setup.afterAdd = { app.updateThread(archivedDuringAdd.id) { $0.isArchived = true } }
        do { try await app.prepareExternalWorktree(archivedDuringAdd.id) } catch {}
        Setup.afterAdd = nil
        let orphanPath = Storage.worktreesDirectory.appendingPathComponent("control-\(archivedDuringAdd.id.uuidString.lowercased())").path
        try check(!FileManager.default.fileExists(atPath: orphanPath) && app.thread(archivedDuringAdd.id)?.worktreePath == nil
                  && Setup.deletedBranches.contains("tivano/control-\(archivedDuringAdd.id.uuidString.lowercased())"),
                  "archiving while Git adds the worktree removes the unrecorded copy and its branch")
        app.updateThread(archivedDuringAdd.id) { $0.isArchived = false }
        Setup.scriptStarted = false
        let setupFailure = try app.createExternalThread(request, provider: .codex)
        let unsuccessfulSetup = Task { try await app.prepareExternalWorktree(setupFailure.id) }
        for _ in 0..<1_000 where !Setup.scriptStarted { await Task.yield() }
        Setup.scriptContinuation?.resume(returning: ShellResult(status: 1)); Setup.scriptContinuation = nil
        do { try await unsuccessfulSetup.value } catch {}
        try check(app.thread(setupFailure.id)?.controlWorkspace?.phase == .failed && app.thread(setupFailure.id)?.worktreePath != nil, "failed setup keeps checkout but does not mark ready")
        try rejects(.workspaceFailed, "failed setup cannot send in project or worktree") { _ = try app.executionDirectory(for: app.thread(setupFailure.id)!) }
        Setup.scriptStarted = false
        let changedProject = try app.createExternalThread(request, provider: .codex)
        let changedPreparation = Task { try await app.prepareExternalWorktree(changedProject.id) }
        for _ in 0..<1_000 where !Setup.scriptStarted { await Task.yield() }
        let projectIndex = app.projects.firstIndex { $0.id == project.id }!
        app.projects[projectIndex].path = root.appendingPathComponent("changed-project-path").path
        Setup.scriptContinuation?.resume(returning: ShellResult(status: 0)); Setup.scriptContinuation = nil
        do { try await changedPreparation.value } catch {}
        try check(app.thread(changedProject.id)?.controlWorkspace?.phase == .failed, "project path mutation during setup fails rather than switching directories")
        app.projects[projectIndex].path = project.path
        request.workspace = .local
        let local = try app.createExternalThread(request, provider: .codex)
        try check(try app.executionDirectory(for: local) == project.path, "local project directory is explicit")
        app.creatingWorktrees.insert(local.id)
        try rejects(.workspacePreparing, "UI worktree preparation overrides a previously-ready local workspace for CLI admission") { _ = try app.localControl.requireOrdinaryThread(local.id, app: app) }
        app.creatingWorktrees.remove(local.id)
        var legacyUI = local; legacyUI.id = UUID(); legacyUI.worktreePath = root.appendingPathComponent("legacy-worktree").path; legacyUI.controlWorkspace = nil
        app.threads.append(legacyUI)
        try rejects(.unsupported, "unobserved UI terminal setup cannot be advertised CLI-ready") { _ = try app.localControl.requireOrdinaryThread(legacyUI.id, app: app) }
        var failedUI = local; failedUI.id = UUID()
        failedUI.controlWorkspace = ControlWorkspace(mode: .worktree, phase: .failed, failure: ControlFailure(code: .workspaceFailed), enforcesExecutionReadiness: false)
        app.threads.append(failedUI)
        try rejects(.workspaceFailed, "UI worktree failure never authorizes CLI project-directory fallback") { _ = try app.localControl.requireOrdinaryThread(failedUI.id, app: app) }

        var callbacks = 0
        app.settings.onExternalControlChanged = { callbacks += 1 }
        try check(!app.settings.externalControlEnabled && !app.settings.isExternalControlEnabled, "dedicated control permission defaults false")
        app.settings.externalControlEnabled = true
        try check(app.settings.isExternalControlEnabled && callbacks == 1, "dedicated control permission enables admission")
        app.settings.externalControlEnabled = false
        try check(!app.settings.isExternalControlEnabled && callbacks == 2, "closing dedicated control permission invokes revocation callback")
        app.settings.externalControlEnabled = true
        app.settings.themeStyle = .texture
        try check(ThemeManager.style == .texture, "themeStyle setter mirrors into ThemeManager.style")
        try check(AppIconManager.shared.applied.last == .texture, "themeStyle setter re-applies the app icon")
        let weather = app.localControl.settings(app).first { $0.key == .weatherWindow }!
        try check(weather.preference == .bool(true) && weather.effective == .bool(false), "weatherWindow preference survives non-Liquid Glass suppression")
        try rejects(.invalidRequest, "invalid typed setting pair rejects before changes") { try app.localControl.set(ControlSettingsWrite(ticket: ticket, key: .weatherWindow, value: .textGeneration(.off)), app) }
        try check(app.settings.weatherWindowEnabled && !app.settings.showsWeatherNow, "invalid settings have no partial effects")
        app.settings.themeStyle = .liquidGlass
        try check(app.settings.showsWeatherNow, "Liquid Glass restores preferred weatherWindow visibility")
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion = true
        try check(app.settings.weatherWindowEnabled && !app.settings.showsWeatherNow, "Reduce Motion suppresses effective weatherWindow visibility")
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion = false
        try app.localControl.set(ControlSettingsWrite(ticket: ticket, key: .weatherWindow, value: .bool(false)), app)
        try check(!app.settings.weatherWindowEnabled && !app.settings.showsWeatherNow, "weatherWindow setter updates stored preference and effective value")
        try app.localControl.set(ControlSettingsWrite(ticket: ticket, key: .weatherWindow, value: .bool(true)), app)
        try check(app.settings.weatherWindowEnabled && app.settings.showsWeatherNow, "weatherWindow setter restores visibility")
        for (value, expectedChoice, expectedEffective) in [
            (ControlTextGeneration.grok, TextGenerationChoice.grok, ControlTextGeneration.grok),
            (.pi, .pi, .pi),
            (.codex, .codex, .codex),
            (.claude, .claude, .claude),
            (.off, .off, .off),
            (.automatic, .automatic, .claude),
        ] {
            try app.localControl.set(ControlSettingsWrite(ticket: ticket, key: .textGeneration, value: .textGeneration(value)), app)
            let snapshot = app.localControl.settings(app).first { $0.key == .textGeneration }!
            try check(app.settings.textGeneration == expectedChoice
                      && snapshot.preference == .textGeneration(value)
                      && snapshot.effective == .textGeneration(expectedEffective),
                      "textGeneration \(value.rawValue) applies and reports preference/effective")
        }
        app.providers.statuses[.codex] = ProviderStatus(auth: .unknown)
        let codex = app.localControl.summaries(app).first { $0.id == "codex" }!
        try check(codex.authentication == "unknown" && !codex.freshSubmission, "authentication unknown is not advertised authenticated")
        try rejects(.unavailable, "unknown authentication does not authorize submission") { try app.localControl.requireAvailableProvider(standalone, app: app) }
        app.providers.statuses[.codex] = ProviderStatus(auth: .signedOut)
        try rejects(.permission, "signed-out provider requires owner UI authentication") { try app.localControl.requireAvailableProvider(standalone, app: app) }
        app.providers.statuses[.codex] = ProviderStatus()
        try check(try app.localControl.continuation(.automatic, standalone) == .fresh, "unsent automatic continuation is fresh")
        var resumed = standalone; resumed.hasStartedTurn = true
        try rejects(.continuationUnavailable, "exact continuation without session fails") { _ = try app.localControl.continuation(.providerSession, resumed) }
        resumed.provider = .tivanoCode
        try check(try app.localControl.continuation(.automatic, resumed) == .transcript, "API automatic continuation explicitly reconstructs transcript")
        try rejects(.continuationUnavailable, "API exact provider continuation fails explicitly") { _ = try app.localControl.continuation(.providerSession, resumed) }
        resumed.provider = .commandcode; resumed.providerSessionID = "synthetic"
        try check(try app.localControl.continuation(.providerSession, resumed) == .providerSession, "Command Code resumes through cmd acp session/resume, an acknowledged boundary")
        resumed.provider = .antigravity
        try check(try app.localControl.continuation(.providerSession, resumed) == .providerSession, "Antigravity resumes through ACP session/resume, an acknowledged boundary")

        var missing = standalone; missing.id = UUID(); missing.projectID = UUID(); missing.title = "Missing project"
        app.threads.append(missing)
        let queried = try app.localControl.query(ControlThreadQuery(affiliation: .missing_project), app)
        try check(queried.items.map(\.id) == [missing.id] && queried.items[0].executionDirectory == nil, "metadata distinguishes missing_project without fallback")
        try check(app.runtimes.isEmpty && !FileManager.default.fileExists(atPath: taskPath), "metadata queries instantiate no runtime and create no task directories")
        for number in 0..<1_000 {
            var value = standalone; value.id = UUID(); value.title = "Page fixture \(number)"; app.threads.append(value)
        }
        app.existingRuntimeReads = 0
        var query = ControlThreadQuery(page: ControlPage(limit: 3), search: "Page fixture")
        let small = try app.localControl.query(query, app)
        try check(small.items.count == 3 && app.existingRuntimeReads == 3, "metadata projects DTOs only for bounded requested window")
        query.page.cursor = small.nextCursor
        let next = try app.localControl.query(query, app)
        try check(Set(small.items.map(\.id)).isDisjoint(with: next.items.map(\.id)), "cached metadata pages do not overlap")
        app.updateThread(standalone.id) { $0.title = "metadata mutation" }
        try rejects(.cursorInvalid, "App index revision invalidates old metadata cursor") { _ = try app.localControl.query(query, app) }
        var helper = standalone; helper.id = UUID(); helper.parentThreadID = UUID(); app.threads.append(helper)
        var head = helper; head.id = UUID(); head.hydra = HydraHeadInfo(); app.threads.append(head)
        var archived = standalone; archived.id = UUID(); archived.isArchived = true; app.threads.append(archived)
        try check(try app.localControl.query(ControlThreadQuery(role: .helper), app).items.map(\.id) == [helper.id], "helper filter excludes heads")
        try check(try app.localControl.query(ControlThreadQuery(role: .head), app).items.map(\.id) == [head.id], "head filter is explicit")
        try check(try app.localControl.query(ControlThreadQuery(archive: .archived), app).items.map(\.id) == [archived.id], "archived filter is explicit")
        let runtime = ThreadRuntime(app, standalone.id)
        var events: [ControlTurnUpdate] = []
        let turnID = UUID()
        try runtime.reserveExternalSubmission(turnID: turnID, continuation: .fresh) { events.append($0) }
        await runtime.submitExternal(text: "external synthetic text", turnID: turnID)
        try check(runtime.sent.count == 1 && runtime.sent[0].text == "external synthetic text", "parameterized external front door delivers explicit text")
        try check(runtime.draft == "reader's untouched draft" && runtime.followUps.isEmpty, "external front door neither consumes draft nor queues")
        runtime.event(.turnStarted(providerTurnID: nil))
        try check(events.last?.state == .started, "adapter turn event is distinct from acceptance")
        runtime.approvals = ["synthetic approval"]
        runtime.event(.approval)
        try check(events.last?.state == .waiting, "pending approval stays in UI with observable waiting state")
        runtime.approvals = []
        var stopped: [ControlTurnUpdate] = []
        try runtime.interruptExternal(turnID: turnID, operationID: UUID()) { stopped.append($0) }
        try check(runtime.interruptRequested && stopped.isEmpty, "interrupt request is not proof of stopped turn")
        runtime.holdSubmission(turnID)
        runtime.finish(turnID, .interrupted)
        try check(stopped.isEmpty, "completion event waits for submission stack to unwind before flush barrier opens")
        runtime.unwindSubmission(turnID)
        try check(stopped.last?.state == .ended && stopped.last?.stopEvidence == "runtime_ended_only", "runtime-only interruption does not claim provider stop proof")
        let race = ThreadRuntime(app, standalone.id)
        var raceFailure: ControlFailure?
        let raceID = UUID()
        try race.reserveExternalSubmission(turnID: raceID, continuation: .fresh) { raceFailure = $0.failure }
        race.beforeLoaded = { race.phase = .running }
        await race.submitExternal(text: "must not queue", turnID: raceID)
        try check(raceFailure?.code == .busy && race.sent.isEmpty && race.followUps.isEmpty, "eligibility is rechecked after history await; busy rejects without queue")
        let archiveRace = ThreadRuntime(app, standalone.id)
        var archiveFailure: ControlFailure?
        let archiveID = UUID()
        try archiveRace.reserveExternalSubmission(turnID: archiveID, continuation: .fresh) { archiveFailure = $0.failure }
        archiveRace.beforeLoaded = { app.updateThread(standalone.id) { $0.isArchived = true } }
        await archiveRace.submitExternal(text: "must not send", turnID: archiveID)
        try check(archiveFailure?.code == .archived && archiveRace.sent.isEmpty, "archive during await rejects submission")
        app.updateThread(standalone.id) { $0.isArchived = false }
        let revoked = ThreadRuntime(app, standalone.id)
        let revokedID = UUID()
        try revoked.reserveExternalSubmission(turnID: revokedID, continuation: .fresh) { _ in }
        revoked.beforeLoaded = { app.settings.externalControlEnabled = false }
        await revoked.submitExternal(text: "already accepted", turnID: revokedID)
        try check(revoked.sent.count == 1, "permission revocation does not silently cancel an accepted turn")
        revoked.finish(revokedID, .completed)
        let persistence = ThreadRuntime(app, standalone.id)
        var final: ControlTurnUpdate?
        let persistenceID = UUID()
        try persistence.reserveExternalSubmission(turnID: persistenceID, continuation: .fresh) { final = $0 }
        await persistence.submitExternal(text: "synthetic", turnID: persistenceID)
        DiskWriter.shared.succeeds = false
        persistence.finish(persistenceID, .completed)
        try check(final?.state == .failed && final?.failure?.code == .persistence, "completion persistence failure cannot report successful receipt")
        DiskWriter.shared.succeeds = true
        try await checkHydra()
        try await checkFailureClassification()
        try checkDraftAppend(root: root)
        let data = try JSONSerialization.data(withJSONObject: ["checks": passed, "count": passed.count, "scope": "extracted production domain declarations with synthetic framework/provider/storage dependencies; no provider execution or App end-to-end proof"], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: root.appendingPathComponent("domain-results.json"))
        print("DOMAIN CHECKS COMPLETE: \(passed.count)")
    }
}

extension Settings {
    /// The real settings switch to the Creation theme here; the harness has no theme.
    func syncCreationTheme(previousStyle: ThemeStyle) {}
    func applyStockBackdropIfUnset() {}
    var theme: SyntheticTheme { .system }
    func syncTypeScaleWithTheme() {
        TypeScale.shared.serif = ThemeManager.spec.serif
        TypeScale.shared.handDrawnIcons = ThemeManager.spec.handDrawnIcons
    }
}
