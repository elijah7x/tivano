import Foundation

/// From "I am done" to the project's branch. The app runs the worker's check itself on exactly the
/// tree that lands, and every step is written down before it is taken.
extension WorkspaceCenter {
    nonisolated static let checkTimeout: TimeInterval = 30 * 60

    /// Work of the app's own that a relaunch would cut short: checks, landings, approved actions.
    var isActing: Bool { !landings.isEmpty || ledger.actions.contains { $0.state == .running } }

    func beginLanding(_ id: UUID, check: String?) {
        guard let task = task(id), let repo = repo(task.repoID) else { return }
        put(.change(WorkspaceChange(workspaceID: task.workspaceID, taskID: id, repoID: repo.id, state: .checking, checkCommand: check, targetBranch: repo.targetBranch)))
        update(id) { $0.state = .landing; $0.note = nil }
        land(id)
    }

    /// Runs, or runs again, the landing of a task's latest change. One at a time per project.
    func land(_ id: UUID) {
        guard failure == nil, landings[id] == nil, let task = task(id), let repo = repo(task.repoID) else { return }
        let run = UUID()
        landings[id] = (run, Task { [weak self] in
            guard let self else { return }
            await self.inTurn(for: repo.path) { await self.runLanding(id, run: run) }
            if self.landings[id]?.run == run { self.landings[id] = nil }
            self.schedule()
        })
        keepTicking()
    }

    /// Stops a landing and waits for it. One that has reached Git is not torn apart: it finishes.
    func cancelLanding(_ id: UUID) async {
        guard let landing = landings.removeValue(forKey: id) else { return }
        landing.task.cancel()
        // One still in line behind another task's check just never begins.
        if activeLandings.contains(landing.run) { await landing.task.value }
    }

    private func inTurn(for path: String, _ body: @escaping @MainActor () async -> Void) async {
        let key = PathIdentity.resolved(path)
        let previous = repoQueues[key]
        let mine = Task {
            await previous?.value
            await body()
        }
        repoQueues[key] = mine
        await withTaskCancellationHandler { await mine.value } onCancel: { mine.cancel() }
    }

    private func runLanding(_ id: UUID, run: UUID) async {
        func isCurrent() -> Bool { !Task.isCancelled && landings[id]?.run == run && failure == nil }
        guard isCurrent(), let task = task(id), let repo = repo(task.repoID) else { return }
        activeLandings.insert(run)
        defer { activeLandings.remove(run) }
        guard var change = change(of: id), [.checking, .blocked, .landing].contains(change.state) else {
            // The app stopped between the change's end and the task's.
            if self.change(of: id)?.state == .landed { done(id) } else { tell(id, WorkspacePrompts.restarted) }
            return
        }
        guard let branch = repo.targetBranch else {
            await finishInPlace(id, change: change, folder: repo.path, isCurrent: isCurrent)
            return
        }
        guard let copy = copy(of: task) else {
            fail(id, note: Chrome.localized("This task has no copy of the project."))
            return
        }
        let landing = WorkspaceLanding(repository: repo.path, targetBranch: branch)
        let git = Git(copy.path)
        let message = [task.title, task.report ?? ""].map(\.trimmed).filter { !$0.isEmpty }.joined(separator: "\n\n")
        do {
            // The app stopped right after Git had taken it.
            if change.state == .landing, let head = change.headCommit, let landed = await landedCommit(matching: head, in: git, branch: branch) {
                recordLanding(id, change: change, commit: landed, files: change.files)
                return
            }
            for _ in 0..<4 {
                guard isCurrent() else { return }
                if await git.hasOperationInProgress() {
                    let files = try await landing.changedFiles(copy)
                    guard isCurrent() else { return }
                    sendBack(id, WorkspacePrompts.conflict(files: files, branch: branch), giveUp: Chrome.localized("Its merge with the project was never finished."))
                    return
                }
                _ = try await landing.save(copy, message: message)
                switch try await landing.bringUpToDate(copy) {
                case .done, .nothing: break
                case .conflict(let files):
                    guard isCurrent() else { return }
                    sendBack(id, WorkspacePrompts.conflict(files: files, branch: branch), giveUp: Chrome.localized("Its changes and the project's could not be combined."))
                    return
                case .blocked(let reason):
                    guard isCurrent() else { return }
                    hold(id, change: change, reason, repo: repo)
                    return
                case .failed(let reason): throw ShellError(reason)
                }
                let files = try await landing.changedFiles(copy)
                guard isCurrent() else { return }
                guard !files.isEmpty else {
                    finishWithoutChanges(id, change: change)
                    return
                }
                change.files = files
                let head = try await git.commitHash()
                if let command = change.checkCommand {
                    if change.headCommit != head || change.checkPassed != true {
                        change.state = .checking
                        update(id) { $0.state = .landing; $0.note = nil }
                        put(.change(touched(change)))
                        let result = await Self.runCheck(command, in: copy.path)
                        guard isCurrent() else { return }
                        change.headCommit = head
                        change.checkPassed = result.passed
                        change.checkOutput = WorkspaceRules.tail(result.output)
                        put(.change(touched(change)))
                        guard result.passed else {
                            change.state = .abandoned
                            put(.change(touched(change)))
                            sendBack(id, WorkspacePrompts.checkFailed(command, output: result.output), giveUp: String(format: Chrome.localized("Its check keeps failing: %@"), command))
                            return
                        }
                        // Somebody committed meanwhile: that was not checked, so it goes round again.
                        guard try await git.commitHash() == head else { continue }
                        let extra = try await landing.unsavedFiles(copy)
                        if !extra.isEmpty {
                            guard let note = try await setAside(extra, in: git, head: head, task: id) else { continue }
                            change.checkOutput = [change.checkOutput, note].compactMap { $0 }.joined(separator: "\n")
                            put(.change(touched(change)))
                        }
                        guard isCurrent() else { return }
                    }
                } else if !change.acceptedUnchecked, !WorkspaceRules.isTextOnly(files) {
                    put(.change(touched(change)))
                    askToLandUnchecked(task, files: files)
                    return
                }
                change.state = .landing
                change.headCommit = head
                change.targetBranch = branch
                put(.change(touched(change)))
                guard await flush(), isCurrent() else { return }
                if let threadID = task.threadID, app?.isLocalCheckoutBusy(projectPath: repo.path, excluding: threadID) == true {
                    hold(id, change: change, nil, repo: repo)
                    return
                }
                // Detached: stopping the task must not kill Git half way.
                let outcome = await Task.detached { await landing.land(copy, expectedHead: head, message: message) }.value
                guard isCurrent() else {
                    // The user stopped it or spoke while Git was at it. What landed is on record and
                    // can be undone, but the task is where they put it.
                    if case .done(let commit, let files) = outcome { recordLanding(id, change: change, commit: commit, files: files, closes: false) }
                    return
                }
                switch outcome {
                case .done(let commit, let files): recordLanding(id, change: change, commit: commit, files: files); return
                case .nothing: finishWithoutChanges(id, change: change); return
                case .blocked(.targetMoved): continue
                case .blocked(let reason): hold(id, change: change, reason, repo: repo); return
                case .conflict(let files):
                    sendBack(id, WorkspacePrompts.conflict(files: files, branch: branch), giveUp: Chrome.localized("Its changes and the project's could not be combined."))
                    return
                case .failed(let reason): throw ShellError(reason)
                }
            }
            hold(id, change: change, .targetMoved, repo: repo)
        } catch {
            guard isCurrent() else { return }
            change.state = .abandoned
            change.reason = error.localizedDescription
            put(.change(touched(change)))
            fail(id, note: String(format: Chrome.localized("Could not be added to the project: %@"), sentence(error.localizedDescription)))
        }
    }

    private func touched(_ change: WorkspaceChange) -> WorkspaceChange {
        var change = change
        change.updatedAt = .now
        return change
    }

    /// The commit on the target branch that holds exactly the tree of `head`. `head` contains the
    /// branch as it was before landing, so only newer commits count: an older one with the same
    /// files is not this landing.
    private func landedCommit(matching head: String, in git: Git, branch: String) async -> String? {
        guard let tree = try? await git.treeHash(of: head),
              let log = try? await git.run(["log", "-n", "200", "--first-parent", "--format=%H %T", "\(head)..refs/heads/\(branch)"]), log.succeeded else { return nil }
        for line in log.output.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[1] == tree { return String(parts[0]) }
        }
        return nil
    }

    // MARK: Checks

    /// Runs the worker's command in its copy, as the worker would have.
    nonisolated static func runCheck(_ command: String, in folder: String) async -> (passed: Bool, output: String) {
        await LoginEnvironment.load()
        let environment = LoginEnvironment.current.merging(withoutPush) { _, new in new }
        do {
            let result = try await Shell.run(
                URL(fileURLWithPath: "/bin/zsh"), ["-c", command], in: URL(fileURLWithPath: folder),
                environment: environment, timeout: checkTimeout, outputLimit: 200_000
            )
            let output = [result.output, result.errorOutput].map(\.trimmed).filter { !$0.isEmpty }.joined(separator: "\n")
            if result.timedOut { return (false, output + "\nIt did not end within \(Int(checkTimeout / 60)) minutes. Use a check that ends.") }
            return (result.succeeded, output.isEmpty ? "exit code \(result.status)" : output)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: Outcomes

    /// Back to the worker with what went wrong, a few times.
    private func sendBack(_ id: UUID, _ words: String, giveUp: String) {
        guard let task = task(id) else { return }
        guard task.nudges < WorkspaceRules.maxNudges else {
            fail(id, note: giveUp)
            return
        }
        update(id) { $0.nudges += 1 }
        tell(id, words)
    }

    /// Something in the user's folder is in the way. Nothing of theirs is touched; the clock tries
    /// again until the way is free. The user hears of it once.
    private func hold(_ id: UUID, change: WorkspaceChange, _ reason: WorkspaceLanding.Blocked?, repo: WorkspaceRepo) {
        guard let task = task(id) else { return }
        var change = change
        let first = change.reason == nil
        let note: String
        switch reason {
        case nil: note = String(format: Chrome.localized("Waits for another chat in %@"), repo.name)
        case .dirtyFiles(let files): note = String(format: Chrome.localized("Waits for your unsaved edits in %@"), files.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
        case .operationInProgress: note = String(format: Chrome.localized("Waits for a merge or rebase in %@"), repo.name)
        case .repositoryBusy, .targetMoved: note = String(format: Chrome.localized("Waits until %@ is free"), repo.name)
        case .targetMissing:
            change.state = .abandoned
            put(.change(touched(change)))
            fail(id, note: String(format: Chrome.localized("The branch %@ no longer exists."), repo.targetBranch ?? ""))
            return
        }
        change.state = .blocked
        change.reason = note
        put(.change(touched(change)))
        update(id) { $0.state = .waiting; $0.note = note }
        if first, case .dirtyFiles(let files) = reason {
            raise(.failed, in: task.workspaceID, task: id, "\(WorkspacePrompts.describe(task, repo: repo.name)) is finished and checked, but cannot land: the user has uncommitted edits in the same files (\(files.prefix(8).joined(separator: ", "))). Tivano lands it by itself once they commit or undo those edits. Tell them in one sentence.")
        }
        keepTicking()
    }

    private func askToLandUnchecked(_ task: WorkspaceTask, files: [String]) {
        update(task.id) { $0.state = .waiting; $0.note = nil }
        ask(WorkspaceQuestion(
            workspaceID: task.workspaceID, taskID: task.id, number: nextNumber(in: task.workspaceID),
            text: String(format: Chrome.localized("Nothing could check “%@” automatically (%lld files changed). Add it to the project anyway?"), task.title, Int64(files.count)),
            options: [Chrome.localized("Add it"), Chrome.localized("Don’t add it")], source: .app, audience: .user, purpose: .landUnchecked
        ))
        schedule()
    }

    func landUnchecked(_ id: UUID) {
        guard var change = change(of: id), change.state == .checking || change.state == .blocked else { return }
        change.acceptedUnchecked = true
        put(.change(touched(change)))
        update(id) { $0.state = .landing }
        land(id)
    }

    private func recordLanding(_ id: UUID, change: WorkspaceChange, commit: String, files: [String], closes: Bool = true) {
        guard let task = task(id), let repo = repo(task.repoID) else { return }
        var change = change
        change.state = .landed
        change.landedCommit = commit
        change.files = files
        change.reason = nil
        put(.change(touched(change)))
        if closes { done(id) }
        let proof = change.checkPassed == true ? "Its check passed: \(change.checkCommand ?? "")." : "No check covered it."
        raise(.landed, in: task.workspaceID, task: id, "\(WorkspacePrompts.describe(task, repo: repo.name)) landed on \(repo.targetBranch ?? "") (\(files.count) file(s)). \(proof) Worker's report: \(WorkspacePrompts.clip(task.report ?? "none", 1_200))", wakes: closes)
        Task { await trimCopies(of: task.workspaceID) }
    }

    private func finishWithoutChanges(_ id: UUID, change: WorkspaceChange) {
        guard let task = task(id), let repo = repo(task.repoID) else { return }
        var change = change
        change.state = .abandoned
        put(.change(touched(change)))
        done(id)
        raise(.finished, in: task.workspaceID, task: id, "\(WorkspacePrompts.describe(task, repo: repo.name)) finished without changing files. Worker's report: \(WorkspacePrompts.clip(task.report ?? "none", 2_500))")
    }

    /// A folder without Git: the work is already in place, so the check is all there is.
    private func finishInPlace(_ id: UUID, change: WorkspaceChange, folder: String, isCurrent: () -> Bool) async {
        guard let task = task(id), let repo = repo(task.repoID) else { return }
        var change = change
        if let command = change.checkCommand {
            let result = await Self.runCheck(command, in: folder)
            guard isCurrent() else { return }
            change.checkPassed = result.passed
            change.checkOutput = WorkspaceRules.tail(result.output)
            put(.change(touched(change)))
            guard result.passed else {
                sendBack(id, WorkspacePrompts.checkFailed(command, output: result.output), giveUp: String(format: Chrome.localized("Its check keeps failing: %@"), command))
                return
            }
        }
        change.state = .landed
        put(.change(touched(change)))
        done(id)
        raise(.finished, in: task.workspaceID, task: id, "\(WorkspacePrompts.describe(task, repo: repo.name)) finished in the folder itself (no Git, so it cannot be undone). \(change.checkPassed == true ? "Its check passed." : "Nothing checked it: say so.") Worker's report: \(WorkspacePrompts.clip(task.report ?? "none", 1_200))")
    }

    private func done(_ id: UUID) {
        update(id) { $0.state = .done; $0.note = nil; $0.nudges = 0; $0.rounds = 0; $0.finishedAt = .now }
        releaseSession(of: id)
        schedule()
    }

    /// What changed while a check ran was not checked, so it does not land. It may be the check's
    /// own output or somebody's edit: a ref keeps it, then the copy goes back to the checked tree.
    /// Nil when a file changed again meanwhile; then nothing was taken away.
    private func setAside(_ files: [String], in git: Git, head: String, task: UUID) async throws -> String? {
        let tree = try await git.captureTree(paths: files)
        let commit = try await git.output(["commit-tree", tree, "-p", head, "-m", "Changed while a check ran"]).trimmed
        let ref = "refs/tivano/set-aside/\(task.uuidString.lowercased())/\(commit.prefix(12))"
        try Git.check(await git.run(["update-ref", ref, commit]))
        // The index takes what the ref holds, and Git walks the files back from there. It refuses
        // when a file is newer than the ref.
        try Git.check(await git.run(["read-tree", commit]))
        _ = try await git.run(["update-index", "-q", "--refresh"])
        guard try await git.run(["read-tree", "-m", "-u", commit, head]).succeeded else {
            try Git.check(await git.run(["read-tree", head]))
            return nil
        }
        return "Not landed, because it changed while the check ran: \(files.prefix(8).joined(separator: ", ")). Kept in \(ref)."
    }

    // MARK: Undoing

    func undo(_ id: UUID) {
        Task {
            if let problem = await takeBack(id, byUser: true) {
                app?.alert = AppAlert(title: Chrome.localized("Could not undo"), message: problem)
            }
        }
    }

    /// Takes a landed change back out with a new commit. Returns why it could not.
    func takeBack(_ id: UUID, byUser: Bool) async -> String? {
        guard failure == nil, let task = task(id), let repo = repo(task.repoID), let branch = repo.targetBranch, !ledger.landed(by: id).isEmpty else {
            return Chrome.localized("This task has nothing in the project to undo.")
        }
        if task.state.isOpen {
            stop(id, note: Chrome.localized("Stopped"), byUser: false)
            if let threadID = task.threadID { await settle(threadID) }
        }
        var problem: String?
        await inTurn(for: repo.path) {
            let landing = WorkspaceLanding(repository: repo.path, targetBranch: branch)
            // A task that landed more than once leaves as it came, the newest first.
            for var change in self.ledger.landed(by: id).reversed() {
                guard problem == nil, let commit = change.landedCommit else { return }
                change.state = .undoing
                self.put(.change(self.touched(change)))
                guard await self.flush() else {
                    change.state = .landed
                    self.put(.change(change))
                    problem = self.failure ?? Chrome.localized("This workspace cannot be saved right now.")
                    return
                }
                let outcome = await Task.detached { await landing.undo(landedCommit: commit, message: "Undo: \(task.title)") }.value
                change.state = .landed
                switch outcome {
                case .done(let undo, _):
                    change.state = .undone
                    change.undoCommit = undo
                case .nothing: change.state = .undone
                case .conflict(let files): problem = String(format: Chrome.localized("Later changes touch the same lines in %@. Ask for it in the workspace instead."), files.prefix(3).joined(separator: ", "))
                case .blocked(.dirtyFiles(let files)): problem = String(format: Chrome.localized("You have uncommitted edits in %@."), files.prefix(3).joined(separator: ", "))
                case .blocked: problem = String(format: Chrome.localized("%@ is busy. Try again in a moment."), repo.name)
                case .failed(let reason): problem = reason
                }
                self.put(.change(self.touched(change)))
            }
        }
        guard problem == nil else { return problem }
        update(id) { $0.state = .stopped; $0.note = Chrome.localized("Taken back out") }
        if byUser {
            raise(.undone, in: task.workspaceID, task: id, "The user took the change of \(WorkspacePrompts.describe(task, repo: repo.name)) back out of the project.", wakes: false)
        }
        return nil
    }

    // MARK: Copies

    /// Landed work needs no copy. The latest few stay, because people ask for one more thing.
    private func trimCopies(of workspace: UUID, keeping count: Int = 6) async {
        let old = ledger.tasks
            .filter { $0.workspaceID == workspace && $0.state == .done && $0.copyPath.map { FileManager.default.fileExists(atPath: $0) } == true }
            .sorted { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
            .dropFirst(count)
        for task in old { await discardCopy(of: task.id, saving: false) }
    }

    /// Removes a task's copy. Work that never landed stays on its branch when `saving`; a copy
    /// that still holds unsaved files is left alone.
    func discardCopy(of id: UUID, saving: Bool) async {
        guard let task = task(id), let copy = copy(of: task), let repo = repo(task.repoID), let branch = repo.targetBranch else { return }
        if let threadID = task.threadID, let runtime = app?.existingRuntime(for: threadID) {
            guard runtime.phase == .idle else { return }
            await runtime.stopSessionAndWait()
        }
        let landing = WorkspaceLanding(repository: repo.path, targetBranch: branch)
        if saving { _ = try? await landing.save(copy, message: "\(task.title)\n\nUnfinished work, kept when its workspace was removed.") }
        try? await landing.discard(copy)
    }
}
