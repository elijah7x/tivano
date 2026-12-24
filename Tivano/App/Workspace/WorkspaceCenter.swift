import Foundation
import Observation

/// What the panel on the right shows. One at a time; the main thread stays beside it.
enum WorkspacePanel: Hashable {
    case tasks
    case task(UUID)
}

/// A row of the main thread. It shows three kinds of content and nothing else: what the user
/// said, what the coordinator said, and tasks.
enum WorkspaceStreamRow: Identifiable, Hashable {
    /// The id of the `TimelineEntry` in the main thread's runtime.
    case user(entryID: String)
    case coordinator(entryID: String)
    case tasks(id: String, taskIDs: [UUID])
    var id: String {
        switch self {
        case .user(let id), .coordinator(let id): id
        case .tasks(let id, _): id
        }
    }
}

/// Everything the workspace screen reads and every action it can take. The ledger behind it is
/// the truth; views never write it, and never decide what a state means.
@MainActor
@Observable
final class WorkspaceCenter {
    @ObservationIgnored weak var app: AppModel?
    var ledger = WorkspaceLedgerSnapshot()
    /// The ledger has been read; until then the screen shows nothing rather than "empty".
    var isLoaded = false
    /// Why the ledger cannot be used. Workspace chats are read-only while this is set.
    var failure: String?

    // MARK: Screen

    /// The workspace screen covers the window, sidebar included.
    var isPresented = false
    var selectedID: UUID?
    var panel: WorkspacePanel?

    // MARK: Engine state that needs no memory

    @ObservationIgnored var store: WorkspaceLedgerStore?
    @ObservationIgnored var lastWrite: Task<Void, Never>?
    /// Events in front of the turn a main thread is sending, until the provider has taken it.
    @ObservationIgnored var riding: [UUID: [UUID]] = [:]
    /// The last turn of each chat whose end was dealt with.
    @ObservationIgnored var handledTurns: [UUID: UUID] = [:]
    @ObservationIgnored var wakes: [UUID: (at: Date, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var starting: Set<UUID> = []
    /// Tasks whose undone work went back into their copy, until their worker has been told.
    @ObservationIgnored var restored: Set<UUID> = []
    /// How often each task was stopped: a start that was under way meanwhile gives up.
    @ObservationIgnored var halts: [UUID: Int] = [:]
    /// Tasks between two models. The end of their old model's turn means nothing.
    @ObservationIgnored var moving: Set<UUID> = []
    /// Landings whose turn at the project has come.
    @ObservationIgnored var activeLandings: Set<UUID> = []
    @ObservationIgnored var landings: [UUID: (run: UUID, task: Task<Void, Never>)] = [:] {
        didSet { if landings.isEmpty != oldValue.isEmpty { app?.updateTaskSleepPrevention() } }
    }
    @ObservationIgnored var repoQueues: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var ticker: Task<Void, Never>?
    @ObservationIgnored var mainFailures: [UUID: Int] = [:]

    init(app: AppModel) { self.app = app }

    /// Whether the sidebar has the row at all.
    var isEnabled: Bool { WorkspaceFeature.isAvailable }

    var active: [WorkspaceSpace] { ledger.workspaces.filter { !$0.isArchived }.sorted { $0.updatedAt > $1.updatedAt } }
    var archived: [WorkspaceSpace] { ledger.workspaces.filter(\.isArchived).sorted { $0.updatedAt > $1.updatedAt } }
    var selected: WorkspaceSpace? { ledger.workspaces.first { $0.id == selectedID } }

    func present() {
        isPresented = true
        if selected == nil { selectedID = active.first?.id }
    }

    /// Opens the workspace a chat belongs to, and its task when it is one's.
    func present(_ ref: WorkspaceRef) {
        select(ref.workspaceID)
        panel = ref.taskID.map(WorkspacePanel.task)
        isPresented = true
    }

    func dismiss() { isPresented = false }

    func select(_ id: UUID) {
        guard selectedID != id else { return }
        selectedID = id
        panel = nil
    }

    // MARK: Reading

    func space(_ id: UUID) -> WorkspaceSpace? { ledger.workspaces.first { $0.id == id } }
    func repos(in workspace: UUID) -> [WorkspaceRepo] { ledger.repos.filter { $0.workspaceID == workspace } }
    func repo(_ id: UUID) -> WorkspaceRepo? { ledger.repos.first { $0.id == id } }
    /// Newest first.
    func tasks(in workspace: UUID) -> [WorkspaceTask] { ledger.tasks.filter { $0.workspaceID == workspace }.sorted { $0.number > $1.number } }
    func task(_ id: UUID) -> WorkspaceTask? { ledger.tasks.first { $0.id == id } }
    /// The latest landing of a task, if it ever got that far.
    func change(of task: UUID) -> WorkspaceChange? { ledger.change(of: task) }

    func look(of task: WorkspaceTask) -> WorkspaceTaskLook {
        if question(for: task.id) != nil { return .needsYou }
        return switch task.state {
        case .queued: .notStarted
        case .running, .waiting, .landing: .working
        case .done: .done
        case .failed, .stopped: .notDone
        }
    }

    /// The user's open question on a task. Shown in the panel while that task is open there.
    func question(for task: UUID) -> WorkspaceQuestion? {
        ledger.questions.first { $0.taskID == task && $0.isOpen && $0.audience == .user }
    }

    /// The one question above the composer: the oldest open one that the panel is not showing.
    func pendingQuestion(in workspace: UUID) -> WorkspaceQuestion? {
        ledger.questions.filter { question in
            guard question.workspaceID == workspace, question.isOpen, question.audience == .user else { return false }
            if case .task(let shown) = panel, question.taskID == shown { return false }
            return true
        }.min { $0.createdAt < $1.createdAt }
    }

    /// Actions that wait for the user's click, oldest first. One click may release several.
    func proposedActions(in workspace: UUID) -> [WorkspaceAction] {
        ledger.actions.filter { $0.workspaceID == workspace && $0.state == .proposed }.sorted { $0.number < $1.number }
    }

    /// Whether the row in the sidebar, or a workspace in the switcher, carries the "needs you" mark.
    func needsUser(_ workspace: UUID) -> Bool {
        ledger.questions.contains { $0.workspaceID == workspace && $0.isOpen && $0.audience == .user }
            || !proposedActions(in: workspace).isEmpty
    }

    var needsUser: Bool { active.contains { needsUser($0.id) } }
}
