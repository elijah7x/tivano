import AppKit
import Foundation

/// The main thread: what it shows, what it is told, and when it is woken.
extension WorkspaceCenter {
    // MARK: Reading

    /// The main thread's rows: the user's words, the reply that ended each turn, and under it the
    /// tasks it sent out. Turns nobody typed show only their reply, once it is whole. Reads no
    /// message text of a running turn, so streaming redraws one row and not the list.
    func rows(in workspace: UUID) -> [WorkspaceStreamRow] {
        guard let space = space(workspace), let app else { return [] }
        let runtime = app.runtime(for: space.mainThreadID)
        var users: [UUID: TimelineEntry] = [:]
        var replies: [UUID: TimelineEntry] = [:]
        for entry in runtime.entries {
            guard let turnID = entry.unobservedItem.turnID else { continue }
            switch entry.unobservedItem.content {
            case .user: users[turnID] = entry
            case .assistant: replies[turnID] = entry
            default: break
            }
        }
        let dispatched = Dictionary(grouping: ledger.tasks.filter { $0.workspaceID == workspace }.sorted { $0.number < $1.number }, by: \.mainTurnID)
        var rows: [WorkspaceStreamRow] = []
        var shown: Set<UUID> = []
        for turn in runtime.turns {
            var isAppTurn = false
            if let entry = users[turn.id], case .user(let message) = entry.unobservedItem.content {
                isAppTurn = WorkspacePrompts.isAppTurn(message.text)
                if !isAppTurn { rows.append(.user(entryID: entry.id)) }
            }
            if let entry = replies[turn.id], !isAppTurn || turn.status != .running {
                var silent = false
                if turn.status != .running, case .assistant(let message) = entry.unobservedItem.content {
                    silent = message.text.trimmed.isEmpty || WorkspacePrompts.isSilent(message.text)
                }
                if !silent { rows.append(.coordinator(entryID: entry.id)) }
            }
            if let tasks = dispatched[turn.id] {
                rows.append(.tasks(id: "tasks-\(turn.id.uuidString)", taskIDs: tasks.map(\.id)))
                shown.formUnion(tasks.map(\.id))
            }
        }
        let rest = ledger.tasks.filter { $0.workspaceID == workspace && !shown.contains($0.id) && runtime.turns.isEmpty == false }.sorted { $0.number < $1.number }
        if !rest.isEmpty { rows.append(.tasks(id: "tasks-other", taskIDs: rest.map(\.id))) }
        // A message on its way in shows before its turn exists.
        rows += runtime.outgoing.map { .user(entryID: $0.id) }
        return rows
    }

    /// The coordinator is working on a reply right now.
    func isThinking(_ workspace: UUID) -> Bool {
        guard let space = space(workspace), let runtime = app?.runtime(for: space.mainThreadID) else { return false }
        return runtime.phase != .idle || !runtime.outgoing.isEmpty
    }

    /// When the main model's limit resets, for the model button only; nil when it can run.
    func mainModelResumesAt(_ workspace: UUID) -> Date? { space(workspace)?.resumesAt }

    func isOnScreen(_ workspace: UUID) -> Bool {
        isPresented && selectedID == workspace && NSApp?.isActive == true
    }

    // MARK: The user speaks

    /// Sends the main thread's composer draft: at once, stopping the coordinator's turn if one runs.
    /// Tasks are not affected.
    func send(in workspace: UUID) {
        guard failure == nil, let space = space(workspace), let runtime = app?.runtime(for: space.mainThreadID) else { return }
        if runtime.phase == .idle { runtime.send() } else { runtime.interruptAndSend() }
    }

    func stopCoordinator(in workspace: UUID) {
        guard let space = space(workspace) else { return }
        app?.runtime(for: space.mainThreadID).interrupt()
    }

    // MARK: Turns

    /// Every turn of a workspace chat passes here before anything is resolved or sent. Throwing
    /// keeps the message and says why.
    func prepareTurn(_ thread: ChatThread, text: String, userInitiated: Bool) async throws {
        guard let ref = thread.workspaceRef else { return }
        guard isLoaded, failure == nil, let space = space(ref.workspaceID) else {
            throw ShellError(failure ?? Chrome.localized("This workspace is not available."))
        }
        if let taskID = ref.taskID {
            try await prepareTaskTurn(taskID, thread: thread, text: text, userInitiated: userInitiated)
            return
        }
        guard mainProviders.contains(thread.provider) else {
            throw ShellError(String(format: Chrome.localized("%@ cannot run a workspace's main thread. Choose Claude Code, Codex or Tivano Code."), thread.provider.displayName))
        }
        if userInitiated {
            put(.note(WorkspaceNote(workspaceID: space.id, kind: .userWord, text: WorkspacePrompts.clip(text, 8_000))))
            withdrawQuestions { $0.workspaceID == space.id && $0.purpose == .retryReply }
            mainFailures[space.id] = nil
        }
        updateSpace(space.id) {
            $0.isAnswering = true
            $0.resumesAt = nil
            $0.updatedAt = .now
            if userInitiated { $0.dispatches = 0 }
        }
    }

    /// A turn that never began, so no end of it will be heard. The main thread shows no notices:
    /// the reason has to reach the user another way.
    func turnCouldNotStart(_ threadID: UUID, reason: String, userInitiated: Bool) {
        guard let app, let ref = app.thread(threadID)?.workspaceRef, app.runtime(for: threadID).phase == .idle else { return }
        if let taskID = ref.taskID {
            // One that was stopped meanwhile is where the user wants it.
            if failure == nil, let task = task(taskID), task.state != .stopped, !(userInitiated && !task.state.isOpen) { fail(taskID, note: sentence(reason)) }
            return
        }
        updateSpace(ref.workspaceID) { $0.isAnswering = false }
        if userInitiated || failure != nil {
            app.alert = AppAlert(title: Chrome.localized("Could not send"), message: sentence(reason))
        } else {
            askToRetry(ref.workspaceID, threadID: threadID, reason: reason)
        }
    }

    private func askToRetry(_ id: UUID, threadID: UUID, reason: String?) {
        guard let app, let thread = app.thread(threadID),
              !ledger.questions.contains(where: { $0.workspaceID == id && $0.isOpen && $0.purpose == .retryReply }) else { return }
        ask(WorkspaceQuestion(
            workspaceID: id, number: nextNumber(in: id),
            text: String(format: Chrome.localized("%@ could not reply: %@ You can also switch the main model below."), app.modelLabel(provider: thread.provider, model: thread.model), sentence(reason)),
            options: [Chrome.localized("Try again")], source: .app, audience: .user, purpose: .retryReply
        ))
    }

    /// A workspace without its main thread cannot be spoken to. The ledger has what matters.
    func replaceMainThread(of space: WorkspaceSpace) {
        guard let app else { return }
        let provider = mainProviders.first { $0 == app.settings.defaultProvider } ?? mainProviders.first { app.providers.status($0).isInstalled } ?? .claude
        var thread = ChatThread(projectID: nil, provider: provider, model: nil, effort: nil, runtimeMode: .fullAccess)
        thread.title = space.name
        thread.hasCustomTitle = true
        thread.hydraEnabled = false
        thread.workspaceRef = WorkspaceRef(workspaceID: space.id)
        app.insertWorkspaceThread(thread)
        updateSpace(space.id) { $0.mainThreadID = thread.id; $0.handedSessionID = nil; $0.isAnswering = false }
    }

    /// What goes in front of a turn's words: the record, for a session that has never read it, and
    /// the news. Shown nowhere.
    func preamble(for thread: ChatThread) -> String? {
        guard let ref = thread.workspaceRef, let space = space(ref.workspaceID) else { return nil }
        if let taskID = ref.taskID { return taskPreamble(taskID, thread: thread) }
        var blocks: [String] = []
        if thread.providerSessionID == nil || thread.providerSessionID != space.handedSessionID,
           let block = WorkspacePrompts.handover(ledger, workspace: space.id, recent: recentWords(space)) {
            blocks.append(block)
        }
        let news = news(space.id)
        riding[thread.id] = news.map(\.id)
        if let block = WorkspacePrompts.updates(news.map { "- \($0.text)" }) { blocks.append(block) }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    /// The provider took the turn. Only now has the coordinator been told.
    func turnDelivered(_ threadID: UUID) {
        guard let thread = app?.thread(threadID), let ref = thread.workspaceRef else { return }
        if let taskID = ref.taskID {
            update(taskID) { $0.handedSessionID = thread.providerSessionID }
            restored.remove(taskID)
            return
        }
        updateSpace(ref.workspaceID) { $0.handedSessionID = thread.providerSessionID }
        let taken = Set(riding.removeValue(forKey: threadID) ?? [])
        for event in ledger.events where taken.contains(event.id) {
            var event = event
            event.deliveredAt = .now
            put(.event(event))
        }
    }

    /// The end of the conversation, for a session that has not seen it. The turn on its way is
    /// left out: it follows in its own words.
    private func recentWords(_ space: WorkspaceSpace) -> [(user: Bool, text: String)] {
        guard let runtime = app?.runtime(for: space.mainThreadID) else { return [] }
        let past = Set(runtime.turns.filter { $0.status != .running }.suffix(8).map(\.id))
        var result: [(user: Bool, text: String)] = []
        for entry in runtime.entries {
            guard let turnID = entry.unobservedItem.turnID, past.contains(turnID) else { continue }
            switch entry.unobservedItem.content {
            case .user(let message) where !WorkspacePrompts.isAppTurn(message.text): result.append((true, message.text))
            case .assistant(let message) where !WorkspacePrompts.isSilent(message.text): result.append((false, message.text))
            default: break
            }
        }
        return result
    }

    /// A turn of a workspace chat ended for good. Called once or more for the same turn.
    func turnFinished(_ thread: ChatThread, status: TurnStatus, turnID: UUID, userStopped: Bool) {
        guard let ref = thread.workspaceRef, handledTurns[thread.id] != turnID, isLoaded else { return }
        if let taskID = ref.taskID {
            taskTurnFinished(taskID, turnID: turnID, status: status, userStopped: userStopped, waitsForBackground: true)
            return
        }
        handledTurns[thread.id] = turnID
        riding[thread.id] = nil
        let id = ref.workspaceID
        guard status != .completed else {
            mainFailures[id] = nil
            updateSpace(id) { $0.isAnswering = false; $0.updatedAt = .now }
            coordinatorReplied(id, thread: thread, turnID: turnID)
            return
        }
        updateSpace(id) { $0.isAnswering = false }
        guard !userStopped, status == .failed || status == .interrupted else {
            if userStopped { passOnQuestions(id) }
            return
        }
        Task { await recoverReply(id, thread: thread, turnID: turnID) }
    }

    /// A worker's question the coordinator heard and left open goes to the user as it is, unless
    /// the coordinator has just asked them something itself.
    private func passOnQuestions(_ id: UUID) {
        guard !ledger.questions.contains(where: { $0.workspaceID == id && $0.isOpen && $0.audience == .user && $0.source == .coordinator }) else { return }
        let unheard = Set(news(id).filter { $0.kind == .question }.compactMap(\.taskID))
        for question in ledger.questions where question.workspaceID == id && question.isOpen && question.audience == .coordinator {
            if let taskID = question.taskID, !unheard.contains(taskID) { ask(question) }
        }
    }

    private func coordinatorReplied(_ id: UUID, thread: ChatThread, turnID: UUID) {
        guard let space = space(id), let app else { return }
        let runtime = app.runtime(for: thread.id)
        passOnQuestions(id)
        // A conversation near its end is replaced while nothing runs. The ledger carries it over.
        if thread.provider != .tivanoCode, let used = runtime.usage?.fraction, used > 0.8 {
            app.updateThread(thread.id) { $0.providerSessionID = nil; $0.providerResumeAt = nil }
            runtime.stopSession()
        }
        if let reply = runtime.workspaceReply(turnID), !WorkspacePrompts.isSilent(reply.text), !isOnScreen(id),
           let asked = runtime.entries.first(where: { $0.unobservedItem.turnID == turnID && $0.kind == .user }),
           case .user(let message) = asked.unobservedItem.content, WorkspacePrompts.isAppTurn(message.text) {
            notify(space, TextCleanup.singleLine(reply.text, limit: 180))
        }
        if hasNews(id) { scheduleWake(id, after: 1) }
    }

    /// The main model could not reply. A limit waits, anything else is tried once more; then the
    /// user has to know, in the one place where things wait for them.
    private func recoverReply(_ id: UUID, thread: ChatThread, turnID: UUID) async {
        guard let app, let runtime = app.existingRuntime(for: thread.id) else { return }
        let reason = runtime.workspaceError(turnID)
        let limit = await app.autoContinue.takeLimit(thread.id)
        guard runtime.phase == .idle, runtime.turns.last?.id == turnID, space(id) != nil else { return }
        if limit.hit, let resetsAt = limit.resetsAt {
            updateSpace(id) { $0.resumesAt = resetsAt.addingTimeInterval(AutoContinue.margin); $0.isAnswering = true }
            keepTicking()
            return
        }
        let failures = (mainFailures[id] ?? 0) + 1
        mainFailures[id] = failures
        if failures < 2, !limit.hit {
            try? await Task.sleep(for: .seconds(3))
            guard runtime.phase == .idle, runtime.turns.last?.id == turnID else { return }
            tellCoordinator(id, WorkspacePrompts.updateTurn + "\nYour last turn ended with an error. Finish answering the user's last message; check list_tasks first, because part of it may be done.")
            return
        }
        askToRetry(id, threadID: thread.id, reason: reason)
    }

    func sentence(_ reason: String?) -> String {
        let text = TextCleanup.singleLine(reason ?? Chrome.localized("It gave no reason."), limit: 240)
        return text.last.map { ".!?。！？…".contains($0) } == true ? text : text + "."
    }

    // MARK: Waking

    /// Starts a turn nobody typed.
    func tellCoordinator(_ workspace: UUID, _ text: String = WorkspacePrompts.updateTurn) {
        guard failure == nil, let space = space(workspace), let app, app.thread(space.mainThreadID) != nil else { return }
        app.runtime(for: space.mainThreadID).sendWorkspaceTurn(text)
    }

    /// Tells the coordinator the news after a pause, or sooner when an earlier wake is due.
    func scheduleWake(_ workspace: UUID, after delay: TimeInterval) {
        let at = Date.now.addingTimeInterval(delay)
        if let wake = wakes[workspace], wake.at <= at { return }
        wakes[workspace]?.task.cancel()
        wakes[workspace] = (at, Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.wakes[workspace] = nil
            self.wake(workspace)
        })
        keepTicking()
    }

    private func wake(_ workspace: UUID) {
        guard hasNews(workspace), let space = space(workspace), space.resumesAt == nil, let app,
              !ledger.questions.contains(where: { $0.workspaceID == workspace && $0.isOpen && $0.purpose == .retryReply }),
              app.runtime(for: space.mainThreadID).phase == .idle else { return }
        tellCoordinator(workspace)
    }

    // MARK: Session

    /// What a workspace chat's session starts with on top of an ordinary one. Part of the
    /// session's identity: a new project or role restarts it, and the conversation resumes.
    struct Launch: Equatable {
        var coordinator: WorkspaceCoordinatorLaunch?
        var directories: [String] = []
        var environment: [String: String] = [:]

        func apply(to configuration: inout SessionConfiguration) {
            configuration.environment.merge(environment) { _, new in new }
            guard let coordinator else { return }
            configuration.coordinator = coordinator
            configuration.additionalDirectories += directories
            configuration.runtimeMode = .fullAccess
        }
    }

    func launch(for thread: ChatThread) async throws -> Launch? {
        guard let ref = thread.workspaceRef, let app else { return nil }
        guard ref.isMainThread else { return Launch(environment: Self.withoutPush) }
        guard isLoaded, failure == nil, let space = space(ref.workspaceID), mainProviders.contains(thread.provider) else {
            // Never an ordinary session in its place: that one could write.
            throw ShellError(failure ?? Chrome.localized("This workspace is not available."))
        }
        let repos = repos(in: space.id)
        let roles = app.settings.chimeraPresets.filter(\.isUsable).map {
            (name: $0.briefName, about: TextCleanup.singleLine($0.effectivePrompt, limit: 160))
        }.filter { !$0.name.isEmpty }
        return Launch(
            coordinator: WorkspaceCoordinatorLaunch(
                workspaceID: space.id,
                prompt: WorkspacePrompts.coordinator(name: space.name, repos: repos, roles: roles),
                endpoint: try await WorkspaceToolServer.shared.endpoint(),
                token: WorkspaceToolServer.shared.token(for: space.id)
            ),
            directories: repos.map(\.path)
        )
    }

    // MARK: Telling the user

    /// Puts a question in front of the user. An archived workspace comes back for it.
    func ask(_ question: WorkspaceQuestion) {
        var question = question
        question.audience = .user
        put(.question(question))
        guard let space = space(question.workspaceID) else { return }
        if space.isArchived { updateSpace(space.id) { $0.isArchived = false } }
        if !isOnScreen(space.id) { notify(space, question.text) }
    }

    func notify(_ space: WorkspaceSpace, _ text: String) {
        app?.notify(threadID: space.mainThreadID, title: space.name, body: text)
    }

    func withdrawQuestions(where matches: (WorkspaceQuestion) -> Bool) {
        for question in ledger.questions where question.isOpen && matches(question) {
            var question = question
            question.withdrawn = true
            put(.question(question))
        }
    }
}
