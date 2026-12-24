import Foundation

/// Making and changing workspaces themselves.
extension WorkspaceCenter {
    /// Main models a workspace can run on: only agents the app can keep from writing.
    nonisolated static let mainProviders: [ProviderKind] = [.claude, .codex, .tivanoCode]
    var mainProviders: [ProviderKind] { Self.mainProviders }

    /// Creates a workspace on these folders. Throws with a message for the user when a folder
    /// cannot be used. The main thread starts on `pick`.
    func create(name: String, folders: [URL], pick: ChimeraPick) async throws {
        guard isLoaded, failure == nil, let app else { throw ShellError(failure ?? Chrome.localized("Workspaces are still loading. Try again in a moment.")) }
        guard mainProviders.contains(pick.provider) else {
            throw ShellError(String(format: Chrome.localized("%@ cannot run a workspace's main thread. Choose Claude Code, Codex or Tivano Code."), pick.provider.displayName))
        }
        guard !folders.isEmpty else { throw ShellError(Chrome.localized("Choose at least one folder.")) }
        var thread = ChatThread(projectID: nil, provider: pick.provider, model: pick.model, effort: pick.effort, runtimeMode: .fullAccess)
        let id = UUID()
        var rows: [WorkspaceRepo] = []
        for folder in folders { rows.append(try await row(for: folder, workspace: id, among: rows)) }
        let title = name.trimmed.nilIfEmpty ?? rows.map(\.name).joined(separator: " + ")
        thread.title = title
        thread.hasCustomTitle = true
        thread.hydraEnabled = false
        thread.workspaceRef = WorkspaceRef(workspaceID: id)
        app.insertWorkspaceThread(thread)
        put(.workspace(WorkspaceSpace(id: id, name: title, mainThreadID: thread.id)))
        for row in rows { put(.repo(row)) }
        select(id)
    }

    private func row(for folder: URL, workspace: UUID, among rows: [WorkspaceRepo]) async throws -> WorkspaceRepo {
        guard let app else { throw ShellError(Chrome.localized("This workspace is not available.")) }
        let path = folder.standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ShellError(String(format: Chrome.localized("%@ is not a folder."), folder.lastPathComponent))
        }
        guard !rows.contains(where: { PathIdentity.resolved($0.path) == PathIdentity.resolved(path) }) else {
            throw ShellError(String(format: Chrome.localized("%@ is already in this workspace."), folder.lastPathComponent))
        }
        let git = Git(path)
        var branch: String?
        if await git.isRepository() {
            // A copy is a copy of the whole repository, so the folder has to be all of it.
            guard let root = try? await git.repositoryRoot(), PathIdentity.resolved(root.path) == PathIdentity.resolved(path) else {
                throw ShellError(String(format: Chrome.localized("%@ is inside a Git project. Add the project's top folder instead."), folder.lastPathComponent))
            }
            branch = await WorkspaceLanding.targetBranch(of: path)
            guard branch != nil else {
                throw ShellError(String(format: Chrome.localized("%@ needs a branch with at least one commit before work can be added to it."), folder.lastPathComponent))
            }
        }
        let project = app.addProject(at: folder)
        return WorkspaceRepo(workspaceID: workspace, projectID: project.id, name: WorkspaceRules.repoName(for: path, taken: rows.map(\.name)), path: path, targetBranch: branch)
    }

    func rename(_ workspace: UUID, to name: String) {
        guard let name = name.trimmed.nilIfEmpty, let space = space(workspace) else { return }
        updateSpace(workspace) { $0.name = name }
        app?.updateThread(space.mainThreadID) { $0.title = name; $0.hasCustomTitle = true }
    }

    /// Work goes on in an archived workspace; it comes back when it needs the user.
    func setArchived(_ workspace: UUID, _ archived: Bool) {
        updateSpace(workspace) { $0.isArchived = archived; if !archived { $0.updatedAt = .now } }
        if archived, selectedID == workspace {
            panel = nil
            selectedID = active.first?.id
        }
    }

    /// Deletes the workspace, its chats and its copies. Landed work stays in the projects, and
    /// work that never landed stays on its Git branch.
    func delete(_ workspace: UUID) async {
        guard failure == nil, let space = space(workspace), let app else { return }
        // Deleting takes every row of the workspace with it, the unreadable ones too.
        guard ledger.unreadableRows == 0 else {
            app.alert = AppAlert(title: Chrome.localized("Some workspace records could not be read"), message: Chrome.localized("They are kept in the file, but tasks or messages may be missing here. Workspaces cannot be deleted until this is repaired."))
            return
        }
        let tasks = tasks(in: workspace)
        wakes.removeValue(forKey: workspace)?.task.cancel()
        for task in tasks where task.state.isOpen { stop(task.id, note: Chrome.localized("Stopped"), byUser: false) }
        for task in tasks { await cancelLanding(task.id) }
        let threads = tasks.compactMap(\.threadID) + [space.mainThreadID]
        for thread in threads { await settle(thread) }
        for task in tasks { await discardCopy(of: task.id, saving: true) }
        WorkspaceToolServer.shared.revoke(workspaceID: workspace)
        app.deleteWorkspaceThreads(threads)
        ledger.workspaces.removeAll { $0.id == workspace }
        ledger.repos.removeAll { $0.workspaceID == workspace }
        ledger.tasks.removeAll { $0.workspaceID == workspace }
        ledger.questions.removeAll { $0.workspaceID == workspace }
        ledger.notes.removeAll { $0.workspaceID == workspace }
        ledger.changes.removeAll { $0.workspaceID == workspace }
        ledger.events.removeAll { $0.workspaceID == workspace }
        ledger.actions.removeAll { $0.workspaceID == workspace }
        write([.deleteWorkspace(workspace)])
        if selectedID == workspace {
            panel = nil
            selectedID = active.first?.id
        }
    }

    func addFolder(_ url: URL, to workspace: UUID) async throws {
        guard failure == nil, space(workspace) != nil else { throw ShellError(failure ?? Chrome.localized("This workspace is not available.")) }
        put(.repo(try await row(for: url, workspace: workspace, among: repos(in: workspace))))
    }

    /// Refused with a message while the project still has open tasks.
    func removeRepo(_ id: UUID) async throws {
        guard let repo = repo(id) else { return }
        guard !ledger.tasks.contains(where: { $0.repoID == id && $0.state.isOpen }),
              !ledger.actions.contains(where: { $0.repoID == id && $0.state == .running }) else {
            throw ShellError(String(format: Chrome.localized("%@ still has open tasks. Stop them first."), repo.name))
        }
        for action in ledger.actions where action.repoID == id && action.state == .proposed {
            var action = action
            action.state = .withdrawn
            put(.action(action))
        }
        ledger.repos.removeAll { $0.id == id }
        write([.deleteRepo(id)])
    }

    /// The workspaces a project belongs to: it cannot leave the library while one uses it.
    func workspaces(using project: UUID) -> [WorkspaceSpace] {
        let ids = Set(ledger.repos.filter { $0.projectID == project }.map(\.workspaceID))
        return ledger.workspaces.filter { ids.contains($0.id) }
    }
}
