import Foundation

/// Local control v1 is an opt-in, same-account capability, not a sandbox against the
/// owner's other processes. Wire identifiers and enum raw values are never localized.
enum LocalControl {
    static let version = 1
    static let maxFrame = 1_048_576
    static let maxRequest = 131_072
    static let maxText = 65_536
    /// Maximum attachments per message, matching `Storage.attachmentLimit`.
    static let maxDraftAttachments = 8
    /// Maximum byte size of a single draft image attachment (25 MiB).
    static let maxDraftAttachmentBytes = 26_214_400
    /// Maximum byte size of a single draft video attachment (50 MiB).
    static let maxDraftVideoAttachmentBytes = 52_428_800
    static let maxConnections = 8
    static let maxOperations = 256
    static let maxPendingOperations = 16
    static let retention: TimeInterval = 3_600
    static let methods = ["info", "providers", "projects", "threads", "thread", "history", "create", "branch", "submit", "interrupt", "operation", "settingsGet", "settingsSet", "agentModels", "agentRun", "draftAppend"]
    /// An agent run's prompt (BeRead block context included) may exceed `maxText`;
    /// its request frame is bounded by `maxFrame` instead of `maxRequest`.
    static let maxAgentPrompt = 900_000
    /// Maximum number of image attachments per `agent.run` request.
    static let maxAgentImages = 8
    /// Maximum number of video attachments per `agent.run` request.
    static let maxAgentVideos = 4
    /// Maximum byte size of a single `agent.run` image attachment (25 MiB).
    static let maxAgentImageBytes = 26_214_400
    /// Maximum byte size of a single `agent.run` video attachment (100 MiB).
    static let maxAgentVideoBytes = 104_857_600

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum ControlEdition: String, Codable, Sendable { case release, dev, preview }

struct ControlHello: Codable, Sendable {
    var version = LocalControl.version
    var edition: ControlEdition
    var expectedInstance: UUID? = nil
}

struct ControlWelcome: Codable, Sendable {
    var version = LocalControl.version
    var edition: ControlEdition
    var instance: UUID
    var methods = LocalControl.methods
    var maxFrame = LocalControl.maxFrame
    var maxRequest = LocalControl.maxRequest
    var maxText = LocalControl.maxText
    var maxDraftAttachments: Int? = LocalControl.maxDraftAttachments
    var maxConnections = LocalControl.maxConnections
    var maxPendingOperations = LocalControl.maxPendingOperations
    var maxListPage = 100
    var maxHistoryPage = 50
    var firstDeliverySeconds = 30
    var settings = ControlSettingKey.allCases
    var operationRetentionSeconds = Int(LocalControl.retention)
    var maxOperations = LocalControl.maxOperations
    /// No write receipt survives an App restart. An old ticket is never replayed.
    var restartSemantics = "unknown_after_restart_no_replay"
    var controlReplay: Bool? = nil
    var storageRoot: String? = nil
}

/// A write ticket is scoped to one App instance, including when copied between clients.
struct ControlTicket: Codable, Hashable, Sendable {
    var instance: UUID
    var id: UUID
    var issuedAtMilliseconds: Int64

    var string: String { "\(instance.uuidString)/\(id.uuidString)/\(issuedAtMilliseconds)" }
    var issuedAt: Date { Date(timeIntervalSince1970: Double(issuedAtMilliseconds) / 1_000) }
    init(instance: UUID, id: UUID = UUID(), issuedAt: Date = .now) {
        self.instance = instance
        self.id = id
        issuedAtMilliseconds = Int64(issuedAt.timeIntervalSince1970 * 1_000)
    }
    init?(_ string: String) {
        let parts = string.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let instance = UUID(uuidString: String(parts[0])), let id = UUID(uuidString: String(parts[1])),
              let milliseconds = Int64(parts[2]), milliseconds > 0 else { return nil }
        self.instance = instance
        self.id = id
        issuedAtMilliseconds = milliseconds
    }
}

struct ControlRequest: Codable, Sendable {
    var id = UUID()
    var instance: UUID
    var command: ControlCommand
}

#if DEBUG
struct ControlReplayPutBack: Codable, Sendable {
    var ticket: ControlTicket
    var threadID: UUID
    var text: String
}
#endif

enum ControlCommand: Codable, Sendable {
    case info
    case providers
    case projects(ControlPage)
    case threads(ControlThreadQuery)
    case thread(UUID)
    case history(ControlHistoryQuery)
    case create(ControlCreate)
    case branch(ControlBranch)
    case submit(ControlSubmit)
    case interrupt(ControlInterrupt)
    case operation(ControlTicket)
    case settingsGet
    case settingsSet(ControlSettingsWrite)
    /// Draft only; local socket only; answered without the Local control switch.
    case draftAppend(ControlDraftAppend)
    /// Agent commands are answered without the Local control switch. agentRun is the
    /// only streaming command: its connection carries agentEvent frames until a done or
    /// error event, and a client disconnect cancels the run.
    case agentModels
    case agentRun(ControlAgentRun)
    #if DEBUG
    case replayPutBack(ControlReplayPutBack)
    #endif

    var isAgent: Bool {
        switch self {
        case .agentModels, .agentRun: true
        default: false
        }
    }

    /// Answered whether or not the Local control switch is on: the agent bridge and draftAppend. All of them stay local-socket only; Remote MCP refuses them.
    var worksWithoutLocalControlSwitch: Bool {
        switch self {
        case .agentModels, .agentRun, .draftAppend: true
        default: false
        }
    }

    var ticket: ControlTicket? {
        switch self {
        case .create(let value): value.ticket
        case .branch(let value): value.ticket
        case .submit(let value): value.ticket
        case .interrupt(let value): value.ticket
        case .settingsSet(let value): value.ticket
        case .draftAppend(let value): value.ticket
        #if DEBUG
        case .replayPutBack(let value): value.ticket
        #endif
        default: nil
        }
    }
}

struct ControlPage: Codable, Sendable {
    var limit = 50
    var cursor: String? = nil
}

enum ControlArchiveFilter: String, Codable, Sendable { case active, archived, all }
enum ControlRoleFilter: String, Codable, Sendable { case normal, helper, head, all }
enum ControlAffiliationFilter: String, Codable, Sendable { case all, standalone, project, missing_project }

struct ControlThreadQuery: Codable, Sendable {
    var page = ControlPage()
    var archive: ControlArchiveFilter = .active
    var role: ControlRoleFilter = .normal
    var affiliation: ControlAffiliationFilter = .all
    var projectID: UUID? = nil
    /// Title only, case-insensitive; never a transcript search.
    var search: String? = nil
}

struct ControlHistoryQuery: Codable, Sendable {
    var threadID: UUID
    var page = ControlPage(limit: 25)
}

enum ControlWorkspaceMode: String, Codable, Sendable { case local, worktree }
enum ControlWorkspacePhase: String, Codable, Sendable { case preparing, ready, failed }

/// Persisted with externally-created threads. A failed/preparing worktree must never
/// inherit ChatThread's historical project-directory fallback, including after restart.
struct ControlWorkspace: Codable, Hashable, Sendable {
    var mode: ControlWorkspaceMode
    var phase: ControlWorkspacePhase
    var failure: ControlFailure? = nil
    /// External workspaces enforce readiness in the runtime too. UI terminal setup
    /// retains its existing UI workflow but cannot be represented as CLI-ready unless
    /// completion was observed; this flag is never writable through the protocol.
    var enforcesExecutionReadiness = true
}

struct ControlCreate: Codable, Sendable {
    var ticket: ControlTicket
    /// Nil explicitly means standalone; an unknown non-nil project is an error.
    var projectID: UUID?
    var workspace: ControlWorkspaceMode
    var provider: String
    var model: String? = nil
    /// Nil or false starts with Hydra off; true enables this chat's Hydra switch (requires app-wide Hydra).
    var hydra: Bool? = nil
}

/// Automatic chooses fresh for an unsent thread, transcript for API providers, and
/// providerSession otherwise. Exact providerSession never falls back to a new session.
enum ControlContinuation: String, Codable, Sendable { case automatic, fresh, providerSession, transcript }

struct ControlSubmit: Codable, Sendable {
    var ticket: ControlTicket
    var threadID: UUID
    var text: String
    var continuation: ControlContinuation = .automatic
}

struct ControlInterrupt: Codable, Sendable {
    var ticket: ControlTicket
    var threadID: UUID
    var turnID: UUID
}

enum ControlBranchMode: String, Codable, Sendable { case before, through }

struct ControlBranch: Codable, Sendable {
    var ticket: ControlTicket
    var threadID: UUID
    var turnID: UUID
    var mode: ControlBranchMode = .through
}

/// Appends text and media (image or video) attachments to a chat's composer draft for the
/// owner to review; never sends a message, creates a chat, or reads history. A nil `threadID`
/// targets the chat selected in the front window; `source` names the calling app (at most 256
/// UTF-8 bytes); when `activate` is nil or true, Tivano selects the chat, brings its window to
/// the front, and focuses the composer input.
struct ControlDraftAppend: Codable, Equatable, Sendable {
    var ticket: ControlTicket
    var threadID: UUID? = nil
    var text: String
    var attachments: [String]
    var source: String
    var activate: Bool? = nil
}

enum ControlSettingKey: String, Codable, CaseIterable, Sendable {
    case textGeneration, weatherWindow
}

enum ControlSettingValue: Codable, Equatable, Sendable {
    case bool(Bool)
    case textGeneration(ControlTextGeneration)
}

enum ControlTextGeneration: String, Codable, Sendable { case automatic, claude, codex, grok, pi, off }

struct ControlSettingsWrite: Codable, Sendable {
    var ticket: ControlTicket
    var key: ControlSettingKey
    var value: ControlSettingValue
}

struct ControlSetting: Codable, Sendable {
    var key: ControlSettingKey
    var preference: ControlSettingValue
    var effective: ControlSettingValue
}

struct ControlProject: Codable, Sendable {
    var id: UUID
    var name: String
    var path: String
}

struct ControlThread: Codable, Sendable {
    var id: UUID
    var title: String
    var projectID: UUID?
    var affiliation: ControlAffiliationFilter
    var role: ControlRoleFilter
    var archived: Bool
    var provider: String
    var model: String?
    var hydra: Bool
    var createdAt: Date
    var updatedAt: Date
    var lastStatus: String?
    var activeTurnID: UUID?
    var waitingForUI: Bool
    var workspace: ControlWorkspace
    var executionDirectory: String?
}

struct ControlProvider: Codable, Sendable {
    var id: String
    var enabled: Bool
    var installed: Bool
    /// unknown is not signedIn. Account names, executable paths and auth messages stay private.
    var authentication: String
    var models: [String]
    var freshSubmission: Bool
    var continuation: [ControlContinuation]
    var interrupt: Bool
    var capabilityScope = "provider_model_session_rechecked_on_submission"
}

struct ControlHistoryEntry: Codable, Sendable {
    var id: String
    var turnID: UUID?
    var turnStatus: String?
    var date: Date
    var kind: String
    /// Excerpts, never attachment bytes or paths. Long content is explicitly marked.
    var text: String
    var truncated: Bool
}

struct ControlHistoryPage: Codable, Sendable {
    var threadID: UUID
    var entries: [ControlHistoryEntry]
    var nextCursor: String?
    var snapshot: String
    var persistedOnly = true
}

struct ControlListPage<Item: Codable & Sendable>: Codable, Sendable {
    var items: [Item]
    var nextCursor: String?
    var snapshot: String
}

enum ControlOperationState: String, Codable, Sendable {
    case accepted, preparing, ready, started, waiting, ended, failed, unknown
}

struct ControlOutcome: Codable, Sendable {
    var ticket: ControlTicket
    var state: ControlOperationState
    var threadID: UUID? = nil
    var turnID: UUID? = nil
    var continuation: ControlContinuation? = nil
    /// completed means the provider reported completion, not proof of task correctness.
    var turnStatus: String? = nil
    var error: ControlFailure? = nil
    var setting: ControlSetting? = nil
    /// An ended runtime is not by itself proof that a provider process stopped.
    var stopEvidence: String? = nil
    var updatedAt = Date.now
    var expiresAt: Date? = nil

    var terminal: Bool { [.ready, .ended, .failed, .unknown].contains(state) }
}

struct ControlResponse: Codable, Sendable {
    var id: UUID?
    var result: ControlResult? = nil
    var error: ControlFailure? = nil
}

enum ControlResult: Codable, Sendable {
    case welcome(ControlWelcome)
    case info(ControlWelcome)
    case providers([ControlProvider])
    case projects(ControlListPage<ControlProject>)
    case threads(ControlListPage<ControlThread>)
    case thread(ControlThread)
    case history(ControlHistoryPage)
    case operation(ControlOutcome)
    case settings([ControlSetting])
    case agentModels(ControlAgentModels)
    case agentEvent(ControlAgentLine)
}

// MARK: - Agent bridge (headless CLI protocol)

struct ControlAgentCapabilities: Codable, Sendable, Equatable {
    var systemPrompt: Bool
    var strictSession: Bool
    var addDir: Bool
    var allowShell: Bool
    var images: Bool
    var videos: Bool

    private enum CodingKeys: String, CodingKey {
        case systemPrompt, strictSession, addDir, allowShell, images, videos
    }

    init(
        systemPrompt: Bool,
        strictSession: Bool,
        addDir: Bool,
        allowShell: Bool,
        images: Bool = false,
        videos: Bool = false
    ) {
        self.systemPrompt = systemPrompt
        self.strictSession = strictSession
        self.addDir = addDir
        self.allowShell = allowShell
        self.images = images
        self.videos = videos
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        systemPrompt = try container.decode(Bool.self, forKey: .systemPrompt)
        strictSession = try container.decode(Bool.self, forKey: .strictSession)
        addDir = try container.decode(Bool.self, forKey: .addDir)
        allowShell = try container.decode(Bool.self, forKey: .allowShell)
        images = try container.decodeIfPresent(Bool.self, forKey: .images) ?? false
        videos = try container.decodeIfPresent(Bool.self, forKey: .videos) ?? false
    }

    static let current = ControlAgentCapabilities(
        systemPrompt: true,
        strictSession: true,
        addDir: true,
        allowShell: true,
        images: true,
        videos: true
    )
}

struct ControlAgentModel: Codable, Sendable, Equatable {
    /// Opaque to clients: `ControlAgentModel.encode(provider:model:)`.
    var id: String
    var label: String
    var providerName: String
    var isDefault: Bool
    /// Provider identifier (e.g. `"claude"`, `"codex"`, `"antigravity"`).
    var provider: String? = nil
    /// Whether this model accepts image attachments over the agent bridge.
    var supportsImages: Bool? = nil
    /// Whether this model accepts video attachments over the agent bridge.
    var supportsVideo: Bool? = nil

    static func encode(provider: String, model: String?) -> String { model.map { provider + "/" + $0 } ?? provider }
    static func decode(_ id: String) -> (provider: String, model: String?) {
        guard let slash = id.firstIndex(of: "/") else { return (id, nil) }
        let model = String(id[id.index(after: slash)...])
        return (String(id[..<slash]), model.isEmpty ? nil : model)
    }
}

struct ControlAgentModels: Codable, Sendable {
    var version = 1
    var models: [ControlAgentModel]
    var capabilities: ControlAgentCapabilities? = nil
}

struct ControlAgentRun: Codable, Sendable {
    /// Absolute working directory.
    var cwd: String
    /// A `ControlAgentModel.id`; nil uses Tivano's default model.
    var model: String? = nil
    /// An earlier `session` event's value; unknown or expired starts a new session unless `strictSession` is true.
    var session: String? = nil
    var prompt: String
    /// Optional caller-supplied system instructions for this session.
    var systemPrompt: String? = nil
    /// Optional extra absolute directories the agent may access alongside `cwd`.
    var addDirs: [String]? = nil
    /// Whether shell command execution is permitted in this headless session (defaults to false).
    var allowShell: Bool? = nil
    /// When true, an expired/unknown/mismatched `session` fails with `session_expired` instead of starting a new session.
    var strictSession: Bool? = nil
    /// Optional absolute paths to local image files attached to this turn.
    var images: [String]? = nil
    /// Optional absolute paths to local video files attached to this turn.
    var videos: [String]? = nil
}

/// One NDJSON event line, already encoded as a single-line JSON object (no newline),
/// so tool inputs can carry arbitrary JSON. The CLI prints `json` verbatim.
struct ControlAgentLine: Codable, Sendable {
    var type: String
    var json: String
}

enum ControlAgentErrorCode: String, Sendable {
    case app_unavailable
    case model_unavailable
    case bad_request
    case `internal`
    case sessionExpired = "session_expired"
    case policyDenied = "policy_denied"
    case interrupted = "interrupted"
    case unsupportedVideoModality = "unsupported_video_modality"
}

enum ControlAgentEvent {
    case session(String, resumed: Bool? = nil)
    case text(String)
    case thinking(String)
    /// `input` must be a JSONSerialization-compatible value (dictionary, array, string, number, bool, NSNull).
    case toolStart(id: String, name: String, input: Any?)
    case toolEnd(id: String, ok: Bool, status: String? = nil, summary: String? = nil)
    case file(String)
    case done(stopReason: String? = nil)
    case error(ControlAgentErrorCode, String)

    static let maxToolSummaryLength = 500

    var line: ControlAgentLine {
        var object: [String: Any]
        switch self {
        case .session(let id, let resumed):
            object = ["type": "session", "session": id]
            if let resumed { object["resumed"] = resumed }
        case .text(let delta):
            object = ["type": "text", "delta": delta]
        case .thinking(let delta):
            object = ["type": "thinking", "delta": delta]
        case .toolStart(let id, let name, let input):
            object = ["type": "tool_start", "id": id, "name": name]
            if let input, JSONSerialization.isValidJSONObject(["input": input]) { object["input"] = input }
        case .toolEnd(let id, let ok, let status, let summary):
            object = ["type": "tool_end", "id": id, "ok": ok]
            if let status, !status.isEmpty { object["status"] = status }
            if let summary {
                let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let capped = trimmed.count > Self.maxToolSummaryLength
                        ? String(trimmed.prefix(Self.maxToolSummaryLength - 1)) + "…"
                        : trimmed
                    object["summary"] = capped
                }
            }
        case .file(let path):
            object = ["type": "file", "path": path]
        case .done(let stopReason):
            object = ["type": "done"]
            if let stopReason, !stopReason.isEmpty { object["stopReason"] = stopReason }
        case .error(let code, let message):
            object = ["type": "error", "code": code.rawValue, "message": message]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])) ?? Data(#"{"type":"error","code":"internal","message":"encoding"}"#.utf8)
        return ControlAgentLine(type: object["type"] as? String ?? "error", json: String(decoding: data, as: UTF8.self))
    }
}

struct ControlFailure: Error, Codable, Hashable, Sendable, LocalizedError {
    enum Code: String, Codable, Sendable {
        case disabled, unavailable, permission, protocolMismatch, editionMismatch, instanceMismatch
        case invalidRequest, bounds, busy, notFound, missingProject, unsupported, archived
        case workspacePreparing, workspaceFailed, directoryUnavailable, persistence, conflict
        case continuationUnavailable, shutdown, corruptHistory, cursorInvalid, providerFailure, internalError

        var message: String {
            switch self {
            case .disabled: "Local control is disabled."
            case .unavailable: "The requested local-control capability is unavailable."
            case .permission: "This local-control request is not permitted."
            case .protocolMismatch: "The local-control protocol versions do not match."
            case .editionMismatch: "The local-control editions do not match."
            case .instanceMismatch: "The Tivano instance changed. Query the old operation outcome before retrying."
            case .invalidRequest: "The local-control request is invalid."
            case .bounds: "The local-control request exceeds a supported limit."
            case .busy: "This thread or local-control service is busy."
            case .notFound: "The requested thread or operation was not found."
            case .missingProject: "This thread's project is unavailable."
            case .unsupported: "This thread or action is not supported by local control."
            case .archived: "Archived threads cannot be controlled externally."
            case .workspacePreparing: "This worktree is still being prepared."
            case .workspaceFailed: "This workspace could not be prepared. It will not fall back to the project directory."
            case .directoryUnavailable: "The thread's execution directory is unavailable."
            case .persistence: "Tivano could not persist the local-control operation."
            case .conflict: "The operation payload or thread configuration changed."
            case .continuationUnavailable: "The requested conversation continuation is unavailable."
            case .shutdown: "Tivano is preparing to quit or update. Local control is suspended."
            case .corruptHistory: "This thread's persisted history is missing or unreadable."
            case .cursorInvalid: "This page changed. Restart pagination without a cursor."
            case .providerFailure: "The provider reported a failure. Check the thread in Tivano."
            case .internalError: "The local-control request could not be completed."
            }
        }
    }
    var code: Code
    /// Diagnostic identifiers only; never a provider credential, environment or settings dump.
    var detail: String? = nil
    var errorDescription: String? {
        let message = Bundle.main.localizedString(forKey: code.message, value: code.message, table: "Localizable")
        return message + (detail.map { " [\(code.rawValue): \($0)]" } ?? "")
    }
}
