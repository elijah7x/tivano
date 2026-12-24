import Foundation

/// Reading and writing the ledger, and picking work up after a restart.
extension WorkspaceCenter {
    /// Loads the ledger once the library is there. Without it nothing in a workspace runs.
    func load() async {
        guard isEnabled, !isLoaded, let app else { return }
        guard !app.libraryWritesBlocked else {
            failure = Chrome.localized("Workspaces are read-only because the library cannot be saved.")
            return
        }
        let store = WorkspaceLedgerStore(root: Storage.root)
        do {
            ledger = try await store.load()
            self.store = store
            isLoaded = true
            if ledger.unreadableRows > 0 {
                app.alert = AppAlert(title: Chrome.localized("Some workspace records could not be read"), message: Chrome.localized("They are kept in the file, but tasks or messages may be missing here. Workspaces cannot be deleted until this is repaired."))
            }
        } catch {
            failure = error.localizedDescription
            return
        }
        WorkspaceToolServer.shared.setHandler { [weak self] workspace, call in
            guard let self else { return WorkspaceToolReply(text: "Tivano is quitting.", isError: true) }
            return await self.handle(call, in: workspace)
        }
        if !CaptureRun.isEnabled { await recover() }
    }

    /// Nothing here guesses what happened while the app was away: turns are asked to continue,
    /// landings look at Git first, and an action that may have run is never run again.
    private func recover() async {
        // Workers need the user's PATH and the providers' sign-in state.
        await LoginEnvironment.load()
        for action in ledger.actions where action.state == .running {
            var action = action
            action.state = .unknown
            action.updatedAt = .now
            action.result = Chrome.localized("Tivano quit while this ran. Check whether it went through before trying again.")
            put(.action(action))
            raise(.actionResult, in: action.workspaceID, "\(action.key) (\(action.kind.rawValue): \(action.summary)) was running when Tivano quit. Nobody knows whether it went through. Do not propose it again before that is clear.")
        }
        for task in ledger.tasks {
            switch task.state {
            case .running where task.threadID == nil: update(task.id) { $0.state = .queued }
            case .running: tell(task.id, WorkspacePrompts.restarted)
            case .landing: land(task.id)
            case .waiting: if isStranded(task) { pickUp(task) }
            default: break
            }
        }
        for space in ledger.workspaces where app?.thread(space.mainThreadID) == nil { replaceMainThread(of: space) }
        for change in ledger.changes where change.state == .undoing {
            var change = change
            change.state = .landed
            put(.change(change))
            // Undoing twice changes nothing the second time, so this is safe either way.
            undo(change.taskID)
        }
        for space in ledger.workspaces {
            if let resumesAt = space.resumesAt, resumesAt > .now { continue }
            if space.isAnswering {
                tellCoordinator(space.id, WorkspacePrompts.restartResume)
            } else if hasNews(space.id) {
                scheduleWake(space.id, after: 3)
            }
        }
        schedule()
        keepTicking()
    }

    /// Waits for nothing that will ever come: the app stopped between two steps.
    private func isStranded(_ task: WorkspaceTask) -> Bool {
        task.state == .waiting && task.resumesAt == nil && change(of: task.id)?.state != .blocked && !moving.contains(task.id)
            && !ledger.questions.contains { $0.taskID == task.id && $0.isOpen }
    }

    private func pickUp(_ task: WorkspaceTask) {
        if change(of: task.id)?.state == .checking {
            update(task.id) { $0.state = .landing }
            land(task.id)
        } else if task.threadID == nil {
            update(task.id) { $0.state = .queued }
        } else {
            tell(task.id, WorkspacePrompts.restarted)
        }
    }

    // MARK: Writing

    /// Changes the ledger in memory at once and on disk in the same order.
    func put(_ records: WorkspaceRecord...) {
        for record in records {
            switch record {
            case .workspace(let row): Self.upsert(row, in: &ledger.workspaces)
            case .repo(let row): Self.upsert(row, in: &ledger.repos)
            case .task(let row): Self.upsert(row, in: &ledger.tasks)
            case .question(let row): Self.upsert(row, in: &ledger.questions)
            case .note(let row): Self.upsert(row, in: &ledger.notes)
            case .change(let row): Self.upsert(row, in: &ledger.changes)
            case .event(let row): Self.upsert(row, in: &ledger.events)
            case .action(let row): Self.upsert(row, in: &ledger.actions)
            }
        }
        write(records.map(WorkspaceLedgerMutation.put))
    }

    private static func upsert<Row: Identifiable & Equatable>(_ row: Row, in rows: inout [Row]) {
        if let index = rows.firstIndex(where: { $0.id == row.id }) {
            if rows[index] != row { rows[index] = row }
        } else {
            rows.append(row)
        }
    }

    func write(_ mutations: [WorkspaceLedgerMutation]) {
        guard let store else { return }
        let previous = lastWrite
        lastWrite = Task { [weak self] in
            await previous?.value
            do { try await store.apply(mutations) } catch {
                // The screen would go on showing what the disk does not hold. Stop instead.
                self?.failure = error.localizedDescription
            }
        }
    }

    /// Waits until everything decided so far is on disk: always before an act that Git or the
    /// outside world cannot take back.
    func flush() async -> Bool {
        await lastWrite?.value
        return failure == nil
    }

    func update(_ id: UUID, _ change: (inout WorkspaceTask) -> Void) {
        guard var task = task(id) else { return }
        let before = task
        change(&task)
        guard task != before else { return }
        task.updatedAt = .now
        put(.task(task))
    }

    func updateSpace(_ id: UUID, _ change: (inout WorkspaceSpace) -> Void) {
        guard var space = space(id) else { return }
        let before = space
        change(&space)
        if space != before { put(.workspace(space)) }
    }

    func nextNumber(in workspace: UUID) -> Int {
        updateSpace(workspace) { $0.lastNumber += 1 }
        return space(workspace)?.lastNumber ?? 1
    }

    // MARK: News for the coordinator

    /// Records something the coordinator has to be told. `wakes` false waits for the next turn.
    func raise(_ kind: WorkspaceEvent.Kind, in workspace: UUID, task: UUID? = nil, _ text: String, wakes: Bool = true) {
        put(.event(WorkspaceEvent(workspaceID: workspace, taskID: task, kind: kind, text: text, wakes: wakes)))
        guard wakes else { return }
        let others = ledger.tasks.contains { $0.workspaceID == workspace && $0.id != task && ($0.state == .running || $0.state == .landing) }
        scheduleWake(workspace, after: WorkspaceRules.wakeDelay(for: kind, othersAtWork: others))
    }

    func news(_ workspace: UUID) -> [WorkspaceEvent] {
        ledger.events.filter { $0.workspaceID == workspace && $0.deliveredAt == nil }.sorted { $0.createdAt < $1.createdAt }
    }

    func hasNews(_ workspace: UUID) -> Bool { news(workspace).contains(where: \.wakes) }

    // MARK: The clock

    /// A slow heartbeat while anything is open. It retries landings that had to wait, lets paused
    /// work go on after a limit, and notices a worker that went quiet without its end being heard.
    func keepTicking() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self, !Task.isCancelled else { return }
                guard self.failure == nil, self.hasOpenWork else { self.ticker = nil; return }
                self.tick()
            }
        }
    }

    private var hasOpenWork: Bool {
        ledger.tasks.contains(where: \.state.isOpen) || ledger.workspaces.contains { $0.resumesAt != nil || hasNews($0.id) }
    }

    private func tick() {
        guard let app else { return }
        let now = Date.now
        for task in ledger.tasks {
            switch task.state {
            case .waiting:
                if let resumesAt = task.resumesAt, resumesAt <= now {
                    tell(task.id, WorkspacePrompts.limitReset)
                } else if let change = change(of: task.id), change.state == .blocked, now.timeIntervalSince(change.updatedAt) > 15 {
                    land(task.id)
                } else if isStranded(task), now.timeIntervalSince(task.updatedAt) > 90 {
                    pickUp(task)
                }
            case .landing:
                if landings[task.id] == nil { land(task.id) }
            case .running:
                guard !starting.contains(task.id), !moving.contains(task.id), let threadID = task.threadID, let runtime = app.existingRuntime(for: threadID),
                      runtime.phase == .idle, let turn = runtime.turns.last, let ended = turn.completedAt,
                      now.timeIntervalSince(ended) > (runtime.backgroundTasks.isEmpty ? 60 : 900),
                      now.timeIntervalSince(task.updatedAt) > 60 else { continue }
                // Its end was never heard, or what it left in the background never ends.
                taskTurnFinished(task.id, turnID: turn.id, status: turn.status, userStopped: false, waitsForBackground: false)
            default: break
            }
        }
        for space in ledger.workspaces {
            if let resumesAt = space.resumesAt, resumesAt <= now {
                updateSpace(space.id) { $0.resumesAt = nil }
                tellCoordinator(space.id, WorkspacePrompts.limitResume)
            } else if wakes[space.id] == nil, hasNews(space.id) {
                scheduleWake(space.id, after: 1)
            }
        }
        schedule()
    }
}
