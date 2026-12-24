import Foundation

/// Workspaces belong to the 4.0 beta line only. A stable build never shows them, even if the
/// code were ever merged there by mistake (`scripts/release_line_checks.py` refuses that too).
enum WorkspaceFeature {
    static let isAvailable = isAvailable(edition: AppInfo.edition, version: AppInfo.releaseVersion(in: .main) ?? "")

    static func isAvailable(edition: AppEdition, version: String) -> Bool {
        edition != .release || version.contains("-beta.")
    }
}

/// Set on a chat that belongs to a workspace: its main thread (`taskID` nil) or one task's.
struct WorkspaceRef: Codable, Hashable, Sendable {
    var workspaceID: UUID
    var taskID: UUID?
    var isMainThread: Bool { taskID == nil }
}

struct WorkspaceSpace: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var mainThreadID: UUID
    var createdAt = Date.now
    var updatedAt = Date.now
    var isArchived = false
    /// The last number handed to a task, question or action, so numbers are never reused.
    var lastNumber = 0
    /// The provider session that has been handed the ledger. Any other one gets it first.
    var handedSessionID: String?
    /// The coordinator owes an answer: a turn started and has not ended. Survives a restart.
    var isAnswering = false
    /// When the main model's limit resets.
    var resumesAt: Date?
    /// Tasks dispatched since the user last spoke, so a coordinator cannot keep itself busy.
    var dispatches = 0
}

struct WorkspaceRepo: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var workspaceID: UUID
    var projectID: UUID
    /// Unique in its workspace: the coordinator names projects by it.
    var name: String
    var path: String
    /// The local branch finished work lands on; nil for a folder without Git.
    var targetBranch: String?
    var isGit: Bool { targetBranch != nil }
}

/// The five looks a task has on screen are fewer than its states: see `WorkspaceTaskLook`.
enum WorkspaceTaskState: String, Codable, Sendable, CaseIterable {
    case queued, running, waiting, landing, done, failed, stopped
    var isOpen: Bool { self == .queued || self == .running || self == .waiting || self == .landing }
}

enum WorkspaceTaskLook: Sendable { case notStarted, working, needsYou, done, notDone }

struct WorkspaceTask: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var workspaceID: UUID
    var repoID: UUID
    var number: Int
    /// What the coordinator calls it: `T12`.
    var key: String { "T\(number)" }
    var title: String
    var brief: String
    var doneWhen: String
    /// The role as it was when the task went out; later settings changes never rewrite it.
    var roleID: UUID?
    var roleName: String?
    var rolePrompt: String?
    var pick: ChimeraPick
    var backup: ChimeraPick?
    /// Why the task runs on another model than first chosen. Shown inside the task only.
    var modelNote: String?
    var threadID: UUID?
    /// The main thread's turn that dispatched it: its row stands under that reply.
    var mainTurnID: UUID?
    /// Numbers of the tasks that must be done first.
    var after: [Int] = []
    var state: WorkspaceTaskState = .queued
    /// One short line under the title: what it waits for, or why it is not done.
    var note: String?
    /// The worker's own last words. Its claim, never the app's finding.
    var report: String?
    var copyPath: String?
    var branch: String?
    var baseCommit: String?
    /// Rises with every word the user says about this task; an instruction written against an
    /// older value is refused, which is what makes the user's word win.
    var directiveRevision = 0
    /// The value the coordinator has been told about.
    var seenRevision = 0
    /// Automatic nudges since a person or the coordinator last spoke to it.
    var nudges = 0
    /// Turns in a row its model could not finish. Two mean the model cannot do it now.
    var failures = 0
    /// Times the coordinator sent it on since the user last spoke or its work landed.
    var rounds = 0
    /// When a limit resets, for a task paused by one.
    var resumesAt: Date?
    /// The provider session that has read the brief. Another one gets it again.
    var handedSessionID: String?
    var createdAt = Date.now
    var updatedAt = Date.now
    var startedAt: Date?
    var finishedAt: Date?
}

/// A question somebody asked. It is shown in one place only, and only once it is the user's.
struct WorkspaceQuestion: Codable, Identifiable, Hashable, Sendable {
    enum Audience: String, Codable, Sendable { case coordinator, user }
    enum Source: String, Codable, Sendable { case worker, coordinator, app }
    enum Answerer: String, Codable, Sendable { case user, coordinator, app }
    var id = UUID()
    var workspaceID: UUID
    var taskID: UUID?
    var number: Int
    var key: String { "Q\(number)" }
    var text: String
    var options: [String] = []
    var source: Source
    var audience: Audience
    /// What the app does with the answer itself, instead of handing it to an agent.
    var purpose: Purpose = .answer
    var answer: String?
    var answeredBy: Answerer?
    /// What the coordinator based its answer on.
    var basis: String?
    var withdrawn = false
    var delivered = false
    var createdAt = Date.now
    var answeredAt: Date?
    var isOpen: Bool { answer == nil && !withdrawn }

    enum Purpose: String, Codable, Sendable {
        case answer
        /// Land work that no check could cover.
        case landUnchecked
        /// The role's model cannot run and there is no backup.
        case pickModel
        /// The main model could not reply.
        case retryReply
    }
}

/// Words that outlive any provider session.
struct WorkspaceNote: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// The user's own words, verbatim.
        case userWord
        /// A lasting preference the user stated.
        case preference
        /// Something the coordinator settled on the user's behalf.
        case coordinatorChoice
    }
    var id = UUID()
    var workspaceID: UUID
    var taskID: UUID?
    var kind: Kind
    var text: String
    var createdAt = Date.now
}

/// One landing of one task. The app writes these from what Git and the check really said.
struct WorkspaceChange: Codable, Identifiable, Hashable, Sendable {
    enum State: String, Codable, Sendable { case checking, blocked, landing, landed, undoing, undone, abandoned }
    var id = UUID()
    var workspaceID: UUID
    var taskID: UUID
    var repoID: UUID
    var state: State
    var checkCommand: String?
    var checkPassed: Bool?
    /// The user said to land it although nothing could check it.
    var acceptedUnchecked = false
    /// The end of the check's output, for the task panel and for the worker when it fails.
    var checkOutput: String?
    var files: [String] = []
    var headCommit: String?
    var targetBranch: String?
    var landedCommit: String?
    var undoCommit: String?
    var reason: String?
    var createdAt = Date.now
    var updatedAt = Date.now
}

/// Something the coordinator still has to be told. It counts as delivered only once a turn took it.
struct WorkspaceEvent: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case question, finished, failed, stopped, landed, undone, userSpokeInTask, answered, actionResult, modelChanged }
    var id = UUID()
    var workspaceID: UUID
    var taskID: UUID?
    var kind: Kind
    var text: String
    /// False for news that waits for the next turn instead of starting one.
    var wakes: Bool
    var createdAt = Date.now
    var deliveredAt: Date?
}

/// Something that leaves this Mac. Only the user's click runs it, and only the app does.
struct WorkspaceAction: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable { case push, publish, send, deploy }
    enum State: String, Codable, Sendable {
        case proposed, running, succeeded, failed, declined, withdrawn
        /// The app stopped while it ran. Nothing is retried until somebody has looked.
        case unknown
    }
    var id = UUID()
    var workspaceID: UUID
    var repoID: UUID
    var number: Int
    var key: String { "A\(number)" }
    var kind: Kind
    var summary: String
    /// What runs in the project's folder on approval. Nil for a push, which the app does itself.
    var command: String?
    /// For a push: the commit the user was shown. A newer one needs a new click.
    var commit: String?
    var state: State = .proposed
    var result: String?
    var createdAt = Date.now
    var updatedAt = Date.now
}

/// Everything the ledger holds, loaded once and then kept in step by `WorkspaceLedgerStore`.
struct WorkspaceLedgerSnapshot: Hashable, Sendable {
    var workspaces: [WorkspaceSpace] = []
    var repos: [WorkspaceRepo] = []
    var tasks: [WorkspaceTask] = []
    var questions: [WorkspaceQuestion] = []
    var notes: [WorkspaceNote] = []
    var changes: [WorkspaceChange] = []
    var events: [WorkspaceEvent] = []
    var actions: [WorkspaceAction] = []
    /// Rows that could not be read. They stay in the file untouched.
    var unreadableRows = 0

    /// The change that tells where a task's work is. A round that ended without touching a file
    /// says nothing about the work before it.
    func change(of task: UUID) -> WorkspaceChange? {
        let own = changes.filter { $0.taskID == task }.sorted { $0.createdAt < $1.createdAt }
        return own.last { $0.state != .abandoned || $0.landedCommit != nil || !$0.files.isEmpty } ?? own.last
    }

    /// Everything a task has in the project now, oldest first.
    func landed(by task: UUID) -> [WorkspaceChange] {
        changes.filter { $0.taskID == task && $0.state == .landed && $0.landedCommit != nil }.sorted { $0.createdAt < $1.createdAt }
    }
}

enum WorkspaceRecord: Hashable, Sendable {
    case workspace(WorkspaceSpace)
    case repo(WorkspaceRepo)
    case task(WorkspaceTask)
    case question(WorkspaceQuestion)
    case note(WorkspaceNote)
    case change(WorkspaceChange)
    case event(WorkspaceEvent)
    case action(WorkspaceAction)
}

enum WorkspaceLedgerMutation: Hashable, Sendable {
    /// Inserts or replaces by id.
    case put(WorkspaceRecord)
    case deleteRepo(UUID)
    /// Removes the workspace and every row that belongs to it.
    case deleteWorkspace(UUID)
}

// MARK: - The coordinator's tools

/// What a coordinator's session launches with on top of an ordinary chat. Its presence is what
/// locks the session: no file edits, no shell, no servers or plugins of the user's.
struct WorkspaceCoordinatorLaunch: Hashable, Sendable {
    var workspaceID: UUID
    var prompt: String
    /// Loopback MCP endpoint, for providers that connect over HTTP.
    var endpoint: URL
    /// Names the workspace to the endpoint. Never logged.
    var token: String
}

enum WorkspaceToolCall: Hashable, Sendable {
    case dispatchTask(title: String, repo: String, brief: String, doneWhen: String, role: String?, after: [String])
    case continueTask(task: String, message: String)
    case stopTask(task: String)
    case undoTask(task: String)
    case listTasks
    case readTask(task: String)
    case readDecisions(query: String?)
    case answerQuestion(question: String, answer: String, basis: String)
    case askUser(question: String, options: [String])
    case proposeAction(kind: WorkspaceAction.Kind, repo: String, summary: String, command: String?)
    case remember(text: String)
}

struct WorkspaceToolReply: Hashable, Sendable {
    var text: String
    var isError = false
}

typealias WorkspaceToolHandler = @Sendable (_ workspaceID: UUID, _ call: WorkspaceToolCall) async -> WorkspaceToolReply
