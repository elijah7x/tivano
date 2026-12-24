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

    func dismiss() { isPresented = false }

    func select(_ id: UUID) {
        guard selectedID != id else { return }
        selectedID = id
        panel = nil
    }

    // MARK: Reading

    func repos(in workspace: UUID) -> [WorkspaceRepo] { ledger.repos.filter { $0.workspaceID == workspace } }
    func repo(_ id: UUID) -> WorkspaceRepo? { ledger.repos.first { $0.id == id } }
    /// Newest first.
    func tasks(in workspace: UUID) -> [WorkspaceTask] { ledger.tasks.filter { $0.workspaceID == workspace }.sorted { $0.number > $1.number } }
    func task(_ id: UUID) -> WorkspaceTask? { ledger.tasks.first { $0.id == id } }
    /// The latest landing of a task, if it ever got that far.
    func change(of task: UUID) -> WorkspaceChange? { ledger.changes.filter { $0.taskID == task }.max { $0.createdAt < $1.createdAt } }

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

    /// The main thread's rows, in order.
    func rows(in workspace: UUID) -> [WorkspaceStreamRow] { [] }

    /// The coordinator is working on a reply right now.
    func isThinking(_ workspace: UUID) -> Bool { false }

    /// When the main model's limit resets, for the model button only; nil when it can run.
    func mainModelResumesAt(_ workspace: UUID) -> Date? { nil }

    // MARK: Acting

    /// Creates a workspace on these folders. Throws with a message for the user when a folder
    /// cannot be used. The main thread starts on `pick`.
    func create(name: String, folders: [URL], pick: ChimeraPick) async throws {}

    /// Main models a workspace can run on: only agents the app can keep from writing.
    var mainProviders: [ProviderKind] { [.claude, .codex, .tivanoCode] }

    func rename(_ workspace: UUID, to name: String) {}
    func setArchived(_ workspace: UUID, _ archived: Bool) {}
    /// Deletes the workspace, its chats and its copies. Landed work stays in the projects.
    func delete(_ workspace: UUID) async {}
    func addFolder(_ url: URL, to workspace: UUID) async throws {}
    /// Refused with a message while the project still has open tasks.
    func removeRepo(_ repo: UUID) async throws {}

    /// Sends the main thread's composer draft: at once, stopping the coordinator's turn if one runs.
    /// Tasks are not affected.
    func send(in workspace: UUID) {}
    func stopCoordinator(in workspace: UUID) {}

    func answer(_ question: UUID, with text: String) {}
    /// Runs the actions. The click is the approval; nothing typed ever calls this.
    func approve(_ actions: [UUID]) {}
    func decline(_ actions: [UUID]) {}

    /// Sends the task chat's composer draft: it takes effect after the step in progress.
    func send(inTask task: UUID) {}
    func stop(_ task: UUID) {}
    /// Picks a stopped or failed task up again in its own copy.
    func resume(_ task: UUID) {}
    /// Takes a landed task back out of the target branch.
    func undo(_ task: UUID) {}
    /// Moves one task to another model, keeping its work.
    func setModel(_ pick: ChimeraPick, for task: UUID) {}
}
