import Foundation

/// The coordinator's tools. Every reply is for a model: what happened, and what to do now.
extension WorkspaceCenter {
    func handle(_ call: WorkspaceToolCall, in workspace: UUID) async -> WorkspaceToolReply {
        guard failure == nil, space(workspace) != nil else { return refuse("This workspace is not available.") }
        switch call {
        case .dispatchTask(let title, let repo, let brief, let doneWhen, let role, let after):
            return dispatch(title, repo: repo, brief: brief, doneWhen: doneWhen, role: role, after: after, in: workspace)
        case .continueTask(let key, let message):
            guard let task = find(key, in: workspace) else { return unknownTask(key, in: workspace) }
            return continueTask(task, message)
        case .stopTask(let key):
            guard let task = find(key, in: workspace) else { return unknownTask(key, in: workspace) }
            guard task.state.isOpen else { return refuse("\(task.key) is not running: \(WorkspacePrompts.state(task, ledger: ledger)).") }
            stop(task.id, note: Chrome.localized("Stopped"), byUser: false)
            return ok("\(task.key) is stopped. Its files stay in its own copy; continue_task picks it up again.")
        case .undoTask(let key):
            guard let task = find(key, in: workspace) else { return unknownTask(key, in: workspace) }
            if let problem = await takeBack(task.id, byUser: false) { return refuse("\(task.key) could not be undone: \(problem) If it touches later work, dispatch a task that removes it by hand.") }
            return ok("\(task.key)'s change is out of the project again. continue_task brings it back into its copy to rework it.")
        case .listTasks:
            let lines = tasks(in: workspace).map { WorkspacePrompts.line($0, repo: repo($0.repoID)?.name ?? "?", ledger: ledger) }
            let actions = ledger.actions.filter { $0.workspaceID == workspace && $0.state != .withdrawn }.suffix(10).map { "- \($0.key) \($0.kind.rawValue) \"\($0.summary)\": \($0.state.rawValue)" }
            return ok(lines.isEmpty && actions.isEmpty ? "No tasks yet." : (lines + actions).joined(separator: "\n"))
        case .readTask(let key):
            guard let task = find(key, in: workspace) else { return unknownTask(key, in: workspace) }
            return read(task)
        case .readDecisions(let query):
            return decisions(query, in: workspace)
        case .answerQuestion(let key, let answer, let basis):
            return answerWorker(key, answer: answer, basis: basis, in: workspace)
        case .askUser(let text, let options):
            if let open = ledger.questions.first(where: { $0.workspaceID == workspace && $0.isOpen && $0.audience == .user && $0.source == .coordinator }) {
                guard open.text != text else { return ok("\(open.key) is already in front of the user. End your turn.") }
                // One question at a time: the newer one says what still matters.
                withdrawQuestions { $0.id == open.id }
            }
            let question = WorkspaceQuestion(workspaceID: workspace, number: nextNumber(in: workspace), text: text, options: Array(options.prefix(5)), source: .coordinator, audience: .user)
            ask(question)
            return ok("\(question.key) is in front of the user, with its options. Do not repeat it in your reply. End your turn; the answer comes to you as news.")
        case .proposeAction(let kind, let repo, let summary, let command):
            return await propose(kind, repo: repo, summary: summary, command: command, in: workspace)
        case .remember(let text):
            if !ledger.notes.contains(where: { $0.workspaceID == workspace && $0.kind == .preference && $0.text == text }) {
                put(.note(WorkspaceNote(workspaceID: workspace, kind: .preference, text: text)))
            }
            return ok("Kept. Workers do not see it: put it into the briefs it matters for.")
        }
    }

    private func ok(_ text: String) -> WorkspaceToolReply { WorkspaceToolReply(text: text) }
    private func refuse(_ text: String) -> WorkspaceToolReply { WorkspaceToolReply(text: text, isError: true) }

    private func find(_ key: String, in workspace: UUID) -> WorkspaceTask? {
        let key = key.trimmed.trimmingCharacters(in: .init(charactersIn: "#\"")).uppercased()
        return ledger.tasks.first { $0.workspaceID == workspace && ($0.key == key || String($0.number) == key) }
    }

    private func unknownTask(_ key: String, in workspace: UUID) -> WorkspaceToolReply {
        let keys = tasks(in: workspace).prefix(20).map(\.key)
        return refuse("There is no task \(key). " + (keys.isEmpty ? "No task exists yet." : "Newest tasks: \(keys.joined(separator: ", "))."))
    }

    private func findRepo(_ name: String, in workspace: UUID) -> WorkspaceRepo? {
        repos(in: workspace).first { $0.name.caseInsensitiveCompare(name.trimmed) == .orderedSame }
    }

    private func unknownRepo(_ name: String, in workspace: UUID) -> WorkspaceToolReply {
        refuse("There is no project \"\(name)\" in this workspace. Projects: \(repos(in: workspace).map(\.name).joined(separator: ", ")).")
    }

    // MARK: Tasks

    private func dispatch(_ title: String, repo name: String, brief: String, doneWhen: String, role: String?, after: [String], in workspace: UUID) -> WorkspaceToolReply {
        guard let space = space(workspace), let main = mainPick(workspace), let app else { return refuse("This workspace is not available.") }
        guard let repo = findRepo(name, in: workspace) else { return unknownRepo(name, in: workspace) }
        guard space.dispatches < WorkspaceRules.maxDispatches else {
            return refuse("\(WorkspaceRules.maxDispatches) tasks have gone out since the user last spoke. Tell them where things stand and what is left, and end your turn.")
        }
        var preset: ChimeraPreset?
        if let role = role?.trimmed.nilIfEmpty {
            let roles = app.settings.chimeraPresets.filter { $0.isUsable && !$0.briefName.isEmpty }
            preset = roles.first { $0.briefName.caseInsensitiveCompare(role) == .orderedSame }
            guard preset != nil else { return refuse("There is no role \"\(role)\". Roles: \(roles.map(\.briefName).joined(separator: ", ")). Leave it out when none fits.") }
        }
        var numbers: [Int] = []
        for key in after {
            guard let task = find(key, in: workspace) else { return unknownTask(key, in: workspace) }
            numbers.append(task.number)
        }
        let task = WorkspaceTask(
            workspaceID: workspace, repoID: repo.id, number: nextNumber(in: workspace), title: TextCleanup.singleLine(title, limit: 80),
            brief: brief, doneWhen: doneWhen, roleID: preset?.id, roleName: preset?.briefName, rolePrompt: preset?.effectivePrompt,
            pick: preset?.pick ?? main, backup: preset?.backup, mainTurnID: app.existingRuntime(for: space.mainThreadID)?.turnIDForNewRows, after: numbers
        )
        updateSpace(workspace) { $0.dispatches += 1 }
        put(.task(task))
        schedule()
        let waits = WorkspaceRules.waitingFor(task, among: ledger.tasks).map(\.key)
        return ok("\(task.key) is dispatched to \(repo.name)\(waits.isEmpty ? "" : " and starts after \(waits.joined(separator: ", "))"). Tivano checks and lands it when the worker is done, and tells you. Do not wait for it.")
    }

    private func continueTask(_ task: WorkspaceTask, _ message: String) -> WorkspaceToolReply {
        // The user's word wins: an instruction from before it was read may contradict it.
        if task.directiveRevision > task.seenRevision {
            update(task.id) { $0.seenRevision = $0.directiveRevision }
            let words = ledger.notes.filter { $0.taskID == task.id && $0.kind == .userWord }.suffix(3).map { "- \"\(WorkspacePrompts.clip($0.text, 800))\"" }
            return refuse("Not sent. The user spoke to \(task.key) directly since you last looked, and their words win:\n\(words.joined(separator: "\n"))\nSend your message again only if it still fits with that.")
        }
        guard task.rounds < WorkspaceRules.maxRounds else {
            return refuse("You have sent \(task.key) on \(WorkspaceRules.maxRounds) times without a result. Tell the user what blocks it and let them decide.")
        }
        update(task.id) { $0.rounds += 1; $0.nudges = 0; $0.failures = 0 }
        guard task.threadID != nil else {
            update(task.id) {
                $0.brief += "\n\nAdded later: " + message
                if !$0.state.isOpen { $0.state = .queued; $0.note = nil; $0.finishedAt = nil }
            }
            schedule()
            return ok("Added to \(task.key)'s brief. It has not started yet.")
        }
        // A question nobody needs answered any more.
        withdrawQuestions { $0.taskID == task.id && $0.purpose == .answer }
        let wasRunning = task.state == .running
        tell(task.id, WorkspacePrompts.instruction(message))
        return ok(wasRunning ? "\(task.key) gets it as soon as its current step ends." : "\(task.key) is at work on it.")
    }

    private func read(_ task: WorkspaceTask) -> WorkspaceToolReply {
        update(task.id) { $0.seenRevision = $0.directiveRevision }
        var parts = [
            WorkspacePrompts.line(task, repo: repo(task.repoID)?.name ?? "?", ledger: ledger),
            "Model: \(label(task.pick))\(task.modelNote.map { ". \($0)" } ?? "")",
            "Brief: \(WorkspacePrompts.clip(task.brief, 4_000))", "Done when: \(task.doneWhen)",
        ]
        if let report = task.report { parts.append("Worker's report (its claim): \(WorkspacePrompts.clip(report, 4_000))") }
        if let change = change(of: task.id) {
            if !change.files.isEmpty { parts.append("Files changed (\(change.files.count)): \(change.files.prefix(60).joined(separator: ", "))") }
            if let command = change.checkCommand { parts.append("Check run by Tivano: \(command) → \(change.checkPassed.map { $0 ? "passed" : "failed" } ?? "not finished")") }
            if change.checkPassed == false, let output = change.checkOutput { parts.append("Its output: \(WorkspacePrompts.clip(output, 3_000))") }
        }
        for question in ledger.questions where question.taskID == task.id && question.isOpen { parts.append("Open question \(question.key): \(question.text)") }
        let words = ledger.notes.filter { $0.taskID == task.id && $0.kind == .userWord }.suffix(8)
        if !words.isEmpty { parts.append("The user's words to it:\n" + words.map { "- \"\(WorkspacePrompts.clip($0.text, 800))\"" }.joined(separator: "\n")) }
        return ok(parts.joined(separator: "\n\n"))
    }

    // MARK: Decisions

    private func decisions(_ query: String?, in workspace: UUID) -> WorkspaceToolReply {
        let notes = ledger.notes.filter { $0.workspaceID == workspace }.sorted { $0.createdAt > $1.createdAt }
        guard !notes.isEmpty else { return ok("Nothing is recorded yet.") }
        var found = notes
        if let query = query?.trimmed.nilIfEmpty {
            // Chinese has no spaces to split at, so a whole phrase or any of its pairs counts.
            let words = query.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map(String.init)
            let pieces = words.flatMap { word -> [String] in
                guard word.count > 2, word.unicodeScalars.contains(where: { $0.value > 0x2E80 }) else { return [word] }
                let characters = Array(word)
                return (0..<(characters.count - 1)).map { String(characters[$0...($0 + 1)]) }
            }
            let scored = notes.map { note in (note, pieces.count { note.text.localizedCaseInsensitiveContains($0) }) }.filter { $0.1 > 0 }
            found = scored.enumerated().sorted { ($1.element.1, $0.offset) < ($0.element.1, $1.offset) }.map(\.element.0)
        }
        guard !found.isEmpty else { return ok("Nothing matches \"\(query ?? "")\". The newest records:\n" + notes.prefix(10).map(record).joined(separator: "\n")) }
        return ok(found.prefix(20).map(record).joined(separator: "\n"))
    }

    private func record(_ note: WorkspaceNote) -> String {
        let who = switch note.kind {
        case .userWord: "User"
        case .preference: "User's lasting preference"
        case .coordinatorChoice: "Settled by you"
        }
        let about = note.taskID.flatMap { task($0)?.key }.map { ", about \($0)" } ?? ""
        return "- [\(note.createdAt.formatted(.iso8601.year().month().day()))] \(who)\(about): \(WorkspacePrompts.clip(note.text, 1_200))"
    }

    private func answerWorker(_ key: String, answer: String, basis: String, in workspace: UUID) -> WorkspaceToolReply {
        let key = key.trimmed.uppercased()
        guard let question = ledger.questions.first(where: { $0.workspaceID == workspace && ($0.key == key || String($0.number) == key) }) else { return refuse("There is no question \(key).") }
        guard question.isOpen else { return refuse("\(question.key) is already settled: \(question.answer ?? "it was withdrawn").") }
        guard question.audience == .coordinator, let taskID = question.taskID else { return refuse("\(question.key) is the user's to answer.") }
        settle(question, answer: answer, by: .coordinator, basis: basis)
        tell(taskID, WorkspacePrompts.answer(question.text, answer))
        return ok("The worker has the answer and goes on.")
    }

    // MARK: Actions that leave this Mac

    private func propose(_ kind: WorkspaceAction.Kind, repo name: String, summary: String, command: String?, in workspace: UUID) async -> WorkspaceToolReply {
        guard let repo = findRepo(name, in: workspace) else { return unknownRepo(name, in: workspace) }
        var commit: String?
        if kind == .push {
            guard let branch = repo.targetBranch else { return refuse("\(repo.name) has no Git, so there is nothing to push.") }
            guard let tip = try? await Git(repo.path).commitHash(of: "refs/heads/\(branch)") else { return refuse("The branch \(branch) of \(repo.name) cannot be read.") }
            commit = tip
        } else if command == nil {
            return refuse("Say the exact command to run in \(repo.name). If you do not know it, dispatch a task that finds out.")
        }
        let command = kind == .push ? nil : command
        for action in ledger.actions where action.workspaceID == workspace && action.repoID == repo.id && action.kind == kind && action.state == .proposed {
            if action.command == command, action.commit == commit { return ok("\(action.key) is already waiting for the user's click. End your turn.") }
            var old = action
            old.state = .withdrawn
            put(.action(old))
        }
        let action = WorkspaceAction(workspaceID: workspace, repoID: repo.id, number: nextNumber(in: workspace), kind: kind, summary: TextCleanup.singleLine(summary, limit: 200), command: command, commit: commit)
        put(.action(action))
        if let space = space(workspace) {
            if space.isArchived { updateSpace(workspace) { $0.isArchived = false } }
            if !isOnScreen(workspace) { notify(space, action.summary) }
        }
        return ok("\(action.key) waits for the user's click; nothing has run. Say in one sentence what it is for and end your turn. The result comes to you as news.")
    }

    /// Runs the actions. The click is the approval; nothing typed ever calls this.
    func approve(_ ids: [UUID]) {
        guard failure == nil else { return }
        let approved = ledger.actions.filter { ids.contains($0.id) && $0.state == .proposed }.sorted { $0.number < $1.number }
        for action in approved { set(action, .running) }
        Task {
            // Down before the first one runs: after a crash nobody runs one of them twice.
            guard await flush() else { return }
            for action in approved { await run(action) }
        }
    }

    func decline(_ ids: [UUID]) {
        for action in ledger.actions where ids.contains(action.id) && action.state == .proposed {
            set(action, .declined)
            raise(.actionResult, in: action.workspaceID, "The user declined \(action.key) (\(action.kind.rawValue): \(action.summary)). Do not propose it again unless they ask.", wakes: false)
        }
    }

    private func set(_ action: WorkspaceAction, _ state: WorkspaceAction.State, result: String? = nil) {
        var action = action
        action.state = state
        action.result = result
        action.updatedAt = .now
        put(.action(action))
    }

    private func run(_ action: WorkspaceAction) async {
        guard let repo = repo(action.repoID) else {
            set(action, .failed, result: Chrome.localized("This task's project is no longer in the workspace."))
            return
        }
        await LoginEnvironment.load()
        var environment = LoginEnvironment.current
        environment["GIT_TERMINAL_PROMPT"] = "0"
        var passed = false
        var output = ""
        do {
            let result: ShellResult
            if action.kind == .push {
                guard let branch = repo.targetBranch, let commit = action.commit else { throw ShellError("There is no branch to push.") }
                let git = Git(repo.path)
                let configured = try await git.run(["config", "--get", "branch.\(branch).remote"]).trimmedOutput
                let remote = configured.isEmpty || configured == "." ? "origin" : configured
                let upstream = try await git.run(["config", "--get", "branch.\(branch).merge"]).trimmedOutput
                let destination = upstream.isEmpty || configured == "." ? "refs/heads/\(branch)" : upstream
                result = try await git.run(["push", remote, "\(commit):\(destination)"], environment: environment, timeout: 15 * 60)
            } else {
                guard let command = action.command else { throw ShellError("There is no command to run.") }
                result = try await Shell.run(
                    URL(fileURLWithPath: "/bin/zsh"), ["-c", command], in: URL(fileURLWithPath: repo.path),
                    environment: environment, timeout: 60 * 60, outputLimit: 200_000
                )
            }
            passed = result.succeeded && !result.timedOut
            output = [result.output, result.errorOutput].map(\.trimmed).filter { !$0.isEmpty }.joined(separator: "\n")
        } catch {
            output = error.localizedDescription
        }
        let tail = WorkspaceRules.tail(output, limit: 3_000)
        set(action, passed ? .succeeded : .failed, result: tail)
        raise(.actionResult, in: action.workspaceID, "\(action.key) (\(action.kind.rawValue): \(action.summary)) \(passed ? "went through" : "failed"). Tell the user. Output:\n\(tail)")
    }
}
