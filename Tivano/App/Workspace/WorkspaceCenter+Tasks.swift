import Foundation

/// One task from its brief to its worker's last word. What happens to the work then is in
/// `WorkspaceCenter+Landing.swift`.
extension WorkspaceCenter {
    /// Makes an accidental push from a worker fail before it reaches the network. Publishing is
    /// the user's click (see `approve`). Git reads these after every config file.
    nonisolated static let withoutPush: [String: String] = {
        let prefixes = ["https://", "http://", "ssh://", "git://", "git@"]
        var environment = ["GIT_CONFIG_COUNT": String(prefixes.count), "GIT_TERMINAL_PROMPT": "0"]
        for (index, prefix) in prefixes.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = "url.tivano-needs-approval://\(prefix).pushInsteadOf"
            environment["GIT_CONFIG_VALUE_\(index)"] = prefix
        }
        return environment
    }()

    // MARK: Starting

    /// Starts every queued task that can start.
    func schedule() {
        guard failure == nil, isLoaded else { return }
        for id in WorkspaceRules.startable(ledger.tasks, repos: ledger.repos) where !starting.contains(id) {
            starting.insert(id)
            update(id) { $0.state = .running; $0.startedAt = $0.startedAt ?? .now; $0.finishedAt = nil; $0.note = nil }
            Task {
                await start(id)
                starting.remove(id)
            }
        }
        if ledger.tasks.contains(where: \.state.isOpen) { keepTicking() }
    }

    private func start(_ id: UUID) async {
        guard let app, let task = task(id), let repo = repo(task.repoID) else { return }
        if task.threadID != nil {
            tell(id, WorkspacePrompts.continueWork)
            return
        }
        var pick = task.pick
        var note: String?
        if await !canRun(pick, in: task.workspaceID) {
            var backup = task.backup
            if let candidate = backup, await !canRun(candidate, in: task.workspaceID) { backup = nil }
            guard self.task(id)?.state == .running else { return }
            guard let backup else {
                await askForModel(id, why: String(format: Chrome.localized("%@ is not available."), label(pick)))
                return
            }
            note = switchNote(from: pick, to: backup, why: Chrome.localized("it is not available"))
            pick = backup
        }
        guard self.task(id)?.state == .running else { return }
        do {
            var copy: WorkspaceLanding.Copy?
            if let branch = repo.targetBranch, task.copyPath != nil {
                copy = try await openCopy(id, landing: WorkspaceLanding(repository: repo.path, targetBranch: branch))
            } else if let branch = repo.targetBranch {
                copy = try await WorkspaceLanding(repository: repo.path, targetBranch: branch)
                    .makeCopy(taskKey: task.key, title: task.title, workspaceSlug: space(task.workspaceID)?.name ?? "", in: Storage.worktreesDirectory)
            }
            // Kept even when it was stopped meanwhile, so the copy is found again.
            update(id) { $0.copyPath = copy?.path; $0.branch = copy?.branch; $0.baseCommit = copy?.baseCommit }
            guard self.task(id)?.state == .running else { return }
            var thread = ChatThread(projectID: repo.projectID, provider: pick.provider, model: pick.model, effort: pick.effort, runtimeMode: .fullAccess)
            thread.title = task.title
            thread.hasCustomTitle = true
            thread.hydraEnabled = false
            thread.workspaceRef = WorkspaceRef(workspaceID: task.workspaceID, taskID: id)
            thread.worktreePath = copy?.path
            thread.branch = copy?.branch
            app.insertWorkspaceThread(thread)
            update(id) {
                $0.threadID = thread.id
                $0.pick = pick
                $0.modelNote = note ?? $0.modelNote
            }
            guard let task = self.task(id) else { return }
            tell(id, brief(of: task, repo: repo))
        } catch {
            fail(id, note: sentence(error.localizedDescription))
        }
    }

    func brief(of task: WorkspaceTask, repo: WorkspaceRepo) -> String {
        let setup = repo.isGit ? (app?.project(repo.projectID)?.scripts.filter(\.runOnWorktreeCreate).map(\.command) ?? []) : []
        let before = ledger.tasks.filter { $0.workspaceID == task.workspaceID && task.after.contains($0.number) }
        return WorkspacePrompts.brief(task, repo: repo, setup: setup, predecessors: before)
    }

    /// Sends a worker words of the app's. Behind a running turn they wait for its end.
    func tell(_ id: UUID, _ text: String) {
        guard failure == nil, let app, let task = task(id), let threadID = task.threadID else { return }
        guard app.thread(threadID) != nil else {
            // Its chat was never saved. The copy and the record are enough to start a new one.
            update(id) { $0.threadID = nil; $0.handedSessionID = nil; $0.state = .queued; $0.note = nil; $0.finishedAt = nil }
            schedule()
            return
        }
        update(id) { $0.state = .running; $0.resumesAt = nil; $0.finishedAt = nil; $0.note = nil }
        app.runtime(for: threadID).sendWorkspaceTurn(text)
        keepTicking()
    }

    // MARK: A turn begins

    /// The user's word wins: it stops a landing in progress, takes back open questions and makes
    /// every older instruction stale. The copy is there before anything runs, or nothing runs: a
    /// task never falls back to the user's own folder.
    func prepareTaskTurn(_ id: UUID, thread: ChatThread, text: String, userInitiated: Bool) async throws {
        guard let task = task(id), let repo = repo(task.repoID) else {
            throw ShellError(Chrome.localized("This task's project is no longer in the workspace."))
        }
        // Words of the app's that waited in line are void once the task was stopped.
        let halts = halts[id] ?? 0
        func checkNotStopped() throws {
            if self.halts[id] ?? 0 != halts || !userInitiated && self.task(id)?.state != .running { throw ShellError(Chrome.localized("Stopped by you")) }
        }
        try checkNotStopped()
        if userInitiated {
            put(.note(WorkspaceNote(workspaceID: task.workspaceID, taskID: id, kind: .userWord, text: WorkspacePrompts.clip(text, 8_000))))
            withdrawQuestions { $0.taskID == id }
            raise(.userSpokeInTask, in: task.workspaceID, task: id, "The user told \(WorkspacePrompts.describe(task, repo: repo.name)) directly: \"\(WorkspacePrompts.clip(text, 1_000))\"", wakes: false)
            update(id) { $0.directiveRevision += 1; $0.nudges = 0; $0.rounds = 0; $0.failures = 0 }
        }
        await cancelLanding(id)
        try checkNotStopped()
        // Whatever was checked before is about to change.
        if var change = change(of: id), [.checking, .blocked, .landing].contains(change.state) {
            change.state = .abandoned
            put(.change(change))
        }
        if let branch = repo.targetBranch {
            let copy = try await openCopy(id, landing: WorkspaceLanding(repository: repo.path, targetBranch: branch))
            app?.updateThread(thread.id) { $0.worktreePath = copy.path; $0.branch = copy.branch }
            try checkNotStopped()
        }
        update(id) {
            // The model button in the task's chat changes the chat itself.
            $0.pick = ChimeraPick(provider: thread.provider, model: thread.model, effort: thread.effort)
            $0.state = .running
            $0.startedAt = $0.startedAt ?? .now
            $0.finishedAt = nil
            $0.resumesAt = nil
            $0.note = nil
        }
        keepTicking()
    }

    private func openCopy(_ id: UUID, landing: WorkspaceLanding) async throws -> WorkspaceLanding.Copy {
        guard let task = task(id) else { throw ShellError(Chrome.localized("This task no longer exists.")) }
        var copy: WorkspaceLanding.Copy
        do {
            guard let known = self.copy(of: task) else { throw ShellError(Chrome.localized("This task has no copy of the project.")) }
            copy = try await landing.reopenCopy(known)
        } catch {
            // Landed work is in the project, so a fresh copy has all of it. Unlanded work is not
            // anywhere else: then the reason is told instead.
            guard change(of: id)?.landedCommit != nil else { throw error }
            copy = try await landing.makeCopy(taskKey: task.key, title: task.title, workspaceSlug: space(task.workspaceID)?.name ?? "", in: Storage.worktreesDirectory)
        }
        update(id) { $0.copyPath = copy.path; $0.branch = copy.branch; $0.baseCommit = copy.baseCommit }
        // Work taken back out of the project is still wanted here: put it back as edits.
        let undone = ledger.changes.filter { $0.taskID == id && $0.state == .undone && $0.landedCommit != nil }.sorted { $0.createdAt < $1.createdAt }
        if !undone.isEmpty {
            _ = try await landing.save(copy, message: task.title)
            // Everything is saved by now, so going back to HEAD loses nothing. The records stay
            // until the work is really back.
            let git = Git(copy.path), noFit = ShellError(Chrome.localized("Its undone work no longer fits the project. Ask for it again in the workspace."))
            switch try await landing.bringUpToDate(copy) {
            case .done, .nothing: break
            case .conflict:
                try Git.check(await git.run(["merge", "--abort"]))
                throw noFit
            case .blocked: throw ShellError(String(format: Chrome.localized("%@ is busy. Try again in a moment."), repo(task.repoID)?.name ?? ""))
            case .failed(let reason): throw ShellError(reason)
            }
            let picked = try await git.run(["-c", "core.hooksPath=/dev/null", "cherry-pick", "--no-commit"] + undone.compactMap(\.landedCommit))
            guard picked.succeeded else {
                try Git.check(await git.run(["-c", "core.hooksPath=/dev/null", "reset", "--hard", "HEAD"]))
                throw noFit
            }
            for var change in undone {
                change.state = .abandoned
                put(.change(change))
            }
            restored.insert(id)
        }
        return copy
    }

    func copy(of task: WorkspaceTask) -> WorkspaceLanding.Copy? {
        guard let path = task.copyPath, let branch = task.branch, let base = task.baseCommit else { return nil }
        return WorkspaceLanding.Copy(path: path, branch: branch, baseCommit: base)
    }

    /// A provider that lost or replaced the conversation gets the brief again.
    func taskPreamble(_ id: UUID, thread: ChatThread) -> String? {
        guard let task = task(id), let repo = repo(task.repoID) else { return nil }
        var blocks: [String] = []
        if let handed = task.handedSessionID, thread.providerSessionID != handed { blocks.append(WorkspacePrompts.handedOver(brief: brief(of: task, repo: repo))) }
        if restored.contains(id) { blocks.append(WorkspacePrompts.restoredWork) }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    // MARK: A turn ends

    func taskTurnFinished(_ id: UUID, turnID: UUID, status: TurnStatus, userStopped: Bool, waitsForBackground: Bool) {
        guard let app, let task = task(id), let threadID = task.threadID, task.state == .running, let repo = repo(task.repoID) else { return }
        guard !moving.contains(id) else {
            handledTurns[threadID] = turnID
            return
        }
        let runtime = app.runtime(for: threadID)
        let reply = runtime.workspaceReply(turnID)
        let reading = WorkspacePrompts.read(reply?.text ?? "")
        // The worker left something running and will be woken by it: its last word is still to come.
        if status == .completed, waitsForBackground, reading == .missing, !runtime.backgroundTasks.isEmpty { return }
        handledTurns[threadID] = turnID
        if userStopped {
            runtime.dropWorkspaceTurns()
            update(id) { $0.state = .stopped; $0.note = Chrome.localized("Stopped by you"); $0.finishedAt = .now }
            raise(.stopped, in: task.workspaceID, task: id, "The user stopped \(WorkspacePrompts.describe(task, repo: repo.name)). Leave it alone unless they ask for it.", wakes: false)
            schedule()
            return
        }
        guard status == .completed else {
            Task { await recoverTurn(id, threadID: threadID, turnID: turnID) }
            return
        }
        update(id) { $0.failures = 0 }
        switch reading {
        case .missing, .broken:
            let words = reading == .missing ? WorkspacePrompts.missingResult : WorkspacePrompts.brokenResult
            guard task.nudges >= 1 else {
                update(id) { $0.nudges += 1 }
                tell(id, words)
                return
            }
            // It will not say so in the agreed form. Its words are its report, and since it named
            // no check, nothing of it lands without the user's yes.
            update(id) { $0.report = WorkspacePrompts.clip(reply?.text ?? "", 2_000) }
            beginLanding(id, check: nil)
        case .result(let result):
            if let reply { runtime.replaceWorkspaceReply(reply.entry, with: WorkspacePrompts.withoutResult(reply.text, result: result)) }
            update(id) { $0.report = result.summary.nilIfEmpty ?? $0.report }
            switch result.status {
            case .done: beginLanding(id, check: WorkspaceRules.realCheck(result.check))
            case .blocked: fail(id, note: result.summary.nilIfEmpty ?? Chrome.localized("The worker could not finish it."))
            case .ask:
                let question = WorkspaceQuestion(
                    workspaceID: task.workspaceID, taskID: id, number: nextNumber(in: task.workspaceID),
                    text: result.question ?? result.summary, options: Array(result.options.prefix(5)), source: .worker, audience: .coordinator
                )
                put(.question(question))
                update(id) { $0.state = .waiting; $0.note = nil }
                raise(.question, in: task.workspaceID, task: id, "\(question.key) from \(WorkspacePrompts.describe(task, repo: repo.name)): \(question.text)\(question.options.isEmpty ? "" : " Options: " + question.options.joined(separator: " | ")). Answer it with answer_question if the user's words settle it. If you do nothing, the user is asked.")
                schedule()
            }
        }
    }

    /// A turn ended with the next one already in line, so only that one's result counts. The block
    /// for the app still leaves the chat.
    func turnPassed(_ thread: ChatThread, turnID: UUID) {
        guard thread.workspaceRef?.taskID != nil, let runtime = app?.runtime(for: thread.id), let reply = runtime.workspaceReply(turnID),
              case .result(let result) = WorkspacePrompts.read(reply.text) else { return }
        runtime.replaceWorkspaceReply(reply.entry, with: WorkspacePrompts.withoutResult(reply.text, result: result))
    }

    /// Ends a task that is not done. Its files stay in its copy.
    func fail(_ id: UUID, note: String, kind: WorkspaceEvent.Kind = .failed) {
        guard let task = task(id), let repo = repo(task.repoID) else { return }
        update(id) { $0.state = .failed; $0.note = TextCleanup.singleLine(note, limit: 200); $0.finishedAt = .now; $0.resumesAt = nil }
        raise(kind, in: task.workspaceID, task: id, "\(WorkspacePrompts.describe(task, repo: repo.name)) is not finished: \(WorkspacePrompts.clip(note, 1_200)) Its files are kept in its own copy. Tasks that wait for it have not started.")
        releaseSession(of: id)
        schedule()
    }

    /// Lets the worker's process go. Its conversation resumes when somebody speaks to it.
    func releaseSession(of id: UUID) {
        guard let threadID = task(id)?.threadID, let runtime = app?.existingRuntime(for: threadID) else { return }
        Task {
            // The turn that has just ended is still closing its books.
            try? await Task.sleep(for: .seconds(2))
            guard runtime.phase == .idle, task(id)?.state != .running else { return }
            runtime.stopSession()
        }
    }

    // MARK: Models

    func label(_ pick: ChimeraPick) -> String { app?.modelLabel(provider: pick.provider, model: pick.model) ?? pick.briefLabel }

    func switchNote(from old: ChimeraPick, to new: ChimeraPick, why: String) -> String {
        String(format: Chrome.localized("Runs on %@ instead of %@: %@."), label(new), label(old), why)
    }

    func canRun(_ pick: ChimeraPick, in workspace: UUID?) async -> Bool {
        guard let app, app.settings.isEnabled(pick.provider) else { return false }
        await app.providers.loadCatalog(pick.provider)
        // The main thread's own model works even when the provider's list leaves it out.
        let isMain = workspace.flatMap(mainPick).map { $0.provider == pick.provider && $0.model == pick.model } ?? false
        return (isMain && app.providers.status(pick.provider).isInstalled || app.chimeraCanRun(pick)) && app.providers.status(pick.provider).auth != .signedOut
    }

    func mainPick(_ workspace: UUID) -> ChimeraPick? {
        guard let space = space(workspace), let thread = app?.thread(space.mainThreadID) else { return nil }
        return ChimeraPick(provider: thread.provider, model: thread.model, effort: thread.effort)
    }

    /// A worker's model could not finish its turn. Only the backup the user set takes over by
    /// itself; without one the task stops and asks.
    private func recoverTurn(_ id: UUID, threadID: UUID, turnID: UUID) async {
        guard let app, let runtime = app.existingRuntime(for: threadID) else { return }
        let reason = runtime.workspaceError(turnID)
        let limit = await app.autoContinue.takeLimit(threadID)
        guard let task = task(id), task.state == .running, runtime.phase == .idle, runtime.turns.last?.id == turnID else { return }
        let backup = task.backup.flatMap { $0.provider == task.pick.provider && $0.model == task.pick.model ? nil : $0 }
        if limit.hit {
            if let backup, await canRun(backup, in: task.workspaceID) {
                move(id, to: backup, note: switchNote(from: task.pick, to: backup, why: Chrome.localized("its usage limit is spent")))
            } else if let resetsAt = limit.resetsAt {
                let resumesAt = resetsAt.addingTimeInterval(AutoContinue.margin)
                update(id) {
                    $0.state = .waiting
                    $0.resumesAt = resumesAt
                    $0.note = String(format: Chrome.localized("Usage limit, resumes %@"), AutoContinue.format(resumesAt))
                }
                keepTicking()
            } else {
                await askForModel(id, why: String(format: Chrome.localized("%@ has used up its limit."), label(task.pick)))
            }
            schedule()
            return
        }
        update(id) { $0.failures += 1 }
        guard task.failures >= 1 else {
            try? await Task.sleep(for: .seconds(4))
            guard self.task(id)?.state == .running, runtime.phase == .idle, runtime.turns.last?.id == turnID else { return }
            tell(id, WorkspacePrompts.failedTurn)
            return
        }
        if let backup, await canRun(backup, in: task.workspaceID) {
            move(id, to: backup, note: switchNote(from: task.pick, to: backup, why: sentence(reason).trimmingCharacters(in: .punctuationCharacters)))
        } else {
            await askForModel(id, why: String(format: Chrome.localized("%@ stopped with an error: %@"), label(task.pick), sentence(reason)))
        }
    }

    /// The models offered when one cannot go on: itself, the main one, and the roles'.
    private func alternatives(for task: WorkspaceTask) -> [ChimeraPick] {
        var seen: Set<String> = []
        let roles = app?.settings.chimeraPresets.filter(\.isUsable).compactMap(\.pick) ?? []
        return ([task.pick] + [task.backup, mainPick(task.workspaceID)].compactMap { $0 } + roles).filter { seen.insert(label($0)).inserted }
    }

    private func askForModel(_ id: UUID, why: String) async {
        guard let offered = task(id).map(alternatives) else { return }
        var able: [ChimeraPick] = []
        for pick in offered where await canRun(pick, in: task(id)?.workspaceID) { able.append(pick) }
        guard let task = task(id), task.state == .running else { return }
        update(id) { $0.state = .waiting; $0.note = nil }
        ask(WorkspaceQuestion(
            workspaceID: task.workspaceID, taskID: id, number: nextNumber(in: task.workspaceID),
            text: why + " " + Chrome.localized("Which model should do this task?"),
            options: (able.isEmpty ? offered : able).prefix(4).map(label), source: .app, audience: .user, purpose: .pickModel
        ))
    }

    /// Moves one task to another model, keeping its work.
    func setModel(_ pick: ChimeraPick, for id: UUID) {
        guard let task = task(id) else { return }
        let changes = pick.provider != task.pick.provider || pick.model != task.pick.model
        move(id, to: pick, note: changes ? String(format: Chrome.localized("You moved it from %@."), label(task.pick)) : task.modelNote)
    }

    private func move(_ id: UUID, to pick: ChimeraPick, note: String?) {
        guard let app, let task = task(id) else { return }
        let goesOn = task.state == .running || task.state == .waiting && change(of: id)?.state != .blocked
            && !ledger.questions.contains { $0.taskID == id && $0.isOpen && $0.purpose != .pickModel }
        withdrawQuestions { $0.taskID == id && $0.purpose == .pickModel }
        update(id) { $0.pick = pick; $0.modelNote = note; $0.failures = 0; $0.resumesAt = nil }
        guard let threadID = task.threadID else {
            // It never started: it gets its turn again.
            if task.state == .waiting { update(id) { $0.state = .queued; $0.note = nil } }
            schedule()
            return
        }
        if goesOn { moving.insert(id) }
        Task {
            await settle(threadID)
            app.stageProviderSwitch(threadID) {
                $0.provider = pick.provider
                $0.model = pick.model
                $0.effort = pick.effort
                $0.runtimeMode = .fullAccess
            }
            // Stopped meanwhile: the new model waits until somebody speaks to it.
            if goesOn, moving.remove(id) != nil { tell(id, WorkspacePrompts.continueWork) }
        }
    }

    /// Stops a chat's turn and waits until it has ended.
    func settle(_ threadID: UUID) async {
        guard let runtime = app?.existingRuntime(for: threadID) else { return }
        runtime.interrupt()
        let deadline = ContinuousClock.now + .seconds(20)
        while runtime.phase != .idle, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(80)) }
    }

    // MARK: The user's buttons

    func stop(_ id: UUID) { stop(id, note: Chrome.localized("Stopped by you"), byUser: true) }

    func stop(_ id: UUID, note: String, byUser: Bool) {
        guard let task = task(id), task.state.isOpen, let repo = repo(task.repoID) else { return }
        halts[id, default: 0] += 1
        moving.remove(id)
        update(id) { $0.state = .stopped; $0.note = note; $0.finishedAt = .now; $0.resumesAt = nil }
        withdrawQuestions { $0.taskID == id }
        Task { await cancelLanding(id) }
        if let threadID = task.threadID, let runtime = app?.existingRuntime(for: threadID) {
            runtime.dropWorkspaceTurns()
            runtime.interrupt()
        }
        if byUser {
            raise(.stopped, in: task.workspaceID, task: id, "The user stopped \(WorkspacePrompts.describe(task, repo: repo.name)). Leave it alone unless they ask for it.", wakes: false)
        }
        releaseSession(of: id)
        schedule()
    }

    /// Picks a stopped or failed task up again in its own copy.
    func resume(_ id: UUID) {
        guard let task = task(id), !task.state.isOpen, let repo = repo(task.repoID) else { return }
        raise(.userSpokeInTask, in: task.workspaceID, task: id, "The user let \(WorkspacePrompts.describe(task, repo: repo.name)) go on.", wakes: false)
        update(id) { $0.nudges = 0; $0.failures = 0; $0.rounds = 0; $0.directiveRevision += 1 }
        if task.threadID == nil {
            update(id) { $0.state = .queued; $0.note = nil; $0.finishedAt = nil }
            schedule()
        } else {
            tell(id, WorkspacePrompts.continueWork)
        }
    }

    // MARK: Answers

    func answer(_ id: UUID, with text: String) {
        guard failure == nil, let question = ledger.questions.first(where: { $0.id == id }), question.isOpen, let text = text.trimmed.nilIfEmpty else { return }
        if question.purpose == .pickModel, let taskID = question.taskID, let task = task(taskID) {
            let wanted = text.lowercased()
            let picks = alternatives(for: task)
            let near = picks.filter { label($0).lowercased().contains(wanted) }
            guard let pick = picks.first(where: { label($0).lowercased() == wanted }) ?? (near.count == 1 ? near.first : nil) else {
                app?.alert = AppAlert(title: Chrome.localized("No such model here"), message: Chrome.localized("Pick one of the models listed, or change the model in the task."))
                return
            }
            // One answer settles it for every task the same model left waiting.
            let failed = task.pick
            for same in ledger.questions where same.workspaceID == question.workspaceID && same.isOpen && same.purpose == .pickModel {
                guard let id = same.taskID, let stuck = self.task(id), stuck.pick.provider == failed.provider, stuck.pick.model == failed.model else { continue }
                settle(same, answer: text, by: .user)
                if pick == stuck.pick { move(id, to: pick, note: stuck.modelNote) } else { setModel(pick, for: id) }
            }
            return
        }
        settle(question, answer: text, by: .user)
        switch question.purpose {
        case .pickModel: break
        case .retryReply:
            mainFailures[question.workspaceID] = nil
            tellCoordinator(question.workspaceID, WorkspacePrompts.limitResume)
        case .landUnchecked:
            guard let taskID = question.taskID else { return }
            if text == question.options.first {
                landUnchecked(taskID)
            } else if text == question.options.last {
                stop(taskID, note: Chrome.localized("Not added to the project"), byUser: true)
            } else {
                userInstruction(taskID, text)
            }
        case .answer:
            if question.source == .worker, let taskID = question.taskID, let task = task(taskID) {
                update(taskID) { $0.directiveRevision += 1; $0.seenRevision = $0.directiveRevision; $0.nudges = 0; $0.rounds = 0 }
                raise(.answered, in: question.workspaceID, task: taskID, "The user answered \(question.key) of \(task.key) (\"\(WorkspacePrompts.clip(question.text, 300))\"): \"\(text)\". The worker has the answer.", wakes: false)
                tell(taskID, WorkspacePrompts.answer(question.text, text))
            } else {
                raise(.answered, in: question.workspaceID, task: question.taskID, "The user answered your question \(question.key) (\"\(WorkspacePrompts.clip(question.text, 600))\"): \"\(text)\"")
            }
        }
    }

    /// Records an answer. The user's answers are their words, and outlive every session.
    func settle(_ question: WorkspaceQuestion, answer: String, by answerer: WorkspaceQuestion.Answerer, basis: String? = nil) {
        var question = question
        question.answer = answer
        question.answeredBy = answerer
        question.answeredAt = .now
        question.basis = basis
        put(.question(question))
        guard question.purpose == .answer else { return }
        put(.note(WorkspaceNote(
            workspaceID: question.workspaceID, taskID: question.taskID, kind: answerer == .user ? .userWord : .coordinatorChoice,
            text: "Asked \"\(WorkspacePrompts.clip(question.text, 600))\", answered: \(answer)\(basis.map { " (based on: \($0))" } ?? "")"
        )))
    }

    /// Words the user gave a task outside its chat.
    private func userInstruction(_ id: UUID, _ text: String) {
        guard let task = task(id) else { return }
        put(.note(WorkspaceNote(workspaceID: task.workspaceID, taskID: id, kind: .userWord, text: text)))
        update(id) { $0.directiveRevision += 1; $0.seenRevision = $0.directiveRevision; $0.nudges = 0; $0.rounds = 0 }
        raise(.userSpokeInTask, in: task.workspaceID, task: id, "The user told \(task.key) directly: \"\(WorkspacePrompts.clip(text, 1_000))\"", wakes: false)
        tell(id, WorkspacePrompts.instruction(text))
    }
}
