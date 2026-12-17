import Foundation

extension ThreadRuntime {
    /// Prefix carried by historical merge outcome notes saved by earlier versions.
    static let hydraMergeNotePrefix = "hydra-merge-"

    /// Whether any head of this lead is still at work. A turn with heads at work is never
    /// interrupted on the user's behalf by a new message: only the Stop button and
    /// Escape stop it, and those are the user stopping the lead on purpose.
    var hasWorkingHeads: Bool {
        (app?.runningHydraHeads(of: threadID) ?? 0) > 0
    }

    /// How long the head has been quiet, in seconds; zero before it has done anything.
    var hydraIdleSeconds: TimeInterval { hydraLastEventAt.map { Date.now.timeIntervalSince($0) } ?? 0 }

    /// How long the head has gone without visible progress (text, reasoning, tools, or edits).
    var hydraVisibleIdleSeconds: TimeInterval { hydraLastVisibleEventAt.map { Date.now.timeIntervalSince($0) } ?? hydraIdleSeconds }

    /// Resets both watchdog clocks when a head starts a turn or produces visible output.
    func resetHydraWatchdogClocks() {
        let now = Date.now
        hydraLastEventAt = now
        hydraLastVisibleEventAt = now
        hydraStreamThinkingTokens = nil
    }

    /// Something happened on this runtime's own timeline, and it is a head's: its
    /// watchdog clocks restart and the edits that landed count (see
    /// `AppModel.startHydraWatchdog`). A head counts its tools here, where its own
    /// session reports them.
    func noteHydraHeadEvent(edits: Int = 0, tool: Bool = false) {
        guard let info = thread?.hydra else { return }
        resetHydraWatchdogClocks()
        hydraEditCount += edits
        if tool, info.kind == .tivano { hydraToolCalls += 1 }
    }

    /// Records stream-level liveness without clearing visible-idle time.
    func noteHydraStreamActivity(thinkingTokens: Int?) {
        guard thread?.hydra != nil else { return }
        hydraLastEventAt = .now
        if let thinkingTokens {
            hydraStreamThinkingTokens = hydraStreamThinkingTokens.map { max($0, thinkingTokens) } ?? thinkingTokens
        }
    }

    func v2ConvertingEarlierHeads(_ delegations: [HydraDelegation], app: AppModel, thread: ChatThread, jobID: UUID) -> [HydraDelegation] {
        let team = app.hydraTeam(of: threadID)
        return delegations.map { delegation in
            guard let name = delegation.continueHead,
                  !team.contains(where: {
                      $0.hydra?.kind == .tivano && $0.hydra?.jobID == jobID
                          && $0.hydra?.persona.name.caseInsensitiveCompare(name.trimmed) == .orderedSame
                  }),
                  let earlier = team.last(where: {
                      $0.hydra?.kind == .tivano && $0.hydra?.jobID != jobID
                          && $0.hydra?.isFinished == true
                          && $0.hydra?.persona.name.caseInsensitiveCompare(name.trimmed) == .orderedSame
                  }), let earlierName = earlier.hydra?.persona.name else { return delegation }
            let recordedFiles = thread.hydraJobs.compactMap {
                $0.heads.first { $0.headID == earlier.id }?.files
            }.last
            guard let files = delegation.filesGiven ? delegation.files : recordedFiles else { return delegation }
            var fresh = delegation
            fresh.continueHead = nil
            fresh.name = nil
            fresh.files = files
            fresh.filesGiven = true
            // The inherited paths belong to the folder the earlier head's files were given in.
            if delegation.project == nil, let target = earlier.hydra?.filesBase ?? earlier.hydra?.targetCheckout,
               app.hydraCheckout(of: thread).map({ !HydraPaths.same(target, $0) }) ?? true {
                fresh.project = target
            }
            fresh.task = delegation.task.trimmed.isEmpty ? "\(earlierName)'s part" : delegation.task
            fresh.prompt = HydraPrompts.v2EarlierHeadBrief(name: earlierName, prompt: delegation.prompt)
            return fresh
        }
    }

    /// Resolves the roster names before any head goes out, so the packet can name the whole
    /// block. This mirrors the spawner's pin/fallback order without creating the heads.
    func v2DelegationsWithRosterNames(_ delegations: [HydraDelegation], app: AppModel, thread: ChatThread) -> [HydraDelegation] {
        let team = app.hydraTeam(of: threadID)
        var taken = Set(team.compactMap { $0.hydra?.index })
        let finished = Set(team.filter { $0.hydra?.isFinished == true }.compactMap { $0.hydra?.index })
        let rosterCount = HydraRoster.personas.count
        var spawnCount = thread.hydraSpawnCount
        var sequential = team.isEmpty ? 0 : spawnCount
        return delegations.map { delegation in
            guard delegation.continueHead == nil else { return delegation }
            var pinned: Int?
            if let base = delegation.name.flatMap(HydraRoster.index(named:)) {
                var candidate = base
                while taken.contains(candidate), finished.contains(candidate) { candidate += rosterCount }
                if !taken.contains(candidate) { pinned = candidate }
            }
            var fallback = sequential
            while taken.contains(fallback) { fallback += 1 }
            let index = pinned ?? fallback
            taken.insert(index)
            spawnCount = max((pinned == nil ? index : sequential) + 1, spawnCount + 1)
            sequential = spawnCount
            var planned = delegation
            planned.name = HydraRoster.persona(at: index).name
            return planned
        }
    }

    static let hydraLeadBuildCommands = [
        "xcodebuild", "swift build", "npm run build", "pnpm build", "yarn build",
        "cargo build", "go build", "make", "gradle", "package_local.sh", "quick_run.sh",
    ]

    static let hydraLeadCheckCommands = [
        "swift test", "pytest", "cargo test", "go test", "npm test", "pnpm test",
        "yarn test", "verify.py", "_checks.py",
    ]

    static func hydraTurnActivity(calls: [ToolCall]) -> (built: Bool, verified: Bool, edits: Int) {
        let built = calls.contains { call in
            guard call.kind == .command else { return false }
            let text = call.title + " " + (call.detail ?? "")
            return hydraLeadBuildCommands.contains { text.contains($0) }
        }
        let verified = calls.contains { call in
            guard call.kind == .command else { return false }
            let text = call.title + " " + (call.detail ?? "")
            return hydraLeadCheckCommands.contains { text.contains($0) }
        }
        let edits = calls.count { $0.status == .completed && ($0.kind == .edit || !$0.edits.isEmpty) }
        return (built, verified, edits)
    }

    func turnMadeLeadProgress(turnID: UUID, isPostReportTurn: Bool) -> Bool {
        guard isPostReportTurn else { return false }
        let calls: [ToolCall] = entries.compactMap { entry in
            guard entry.item.turnID == turnID, case .tool(let call) = entry.item.content else { return nil }
            return call
        }
        let activity = Self.hydraTurnActivity(calls: calls)
        return activity.built || activity.verified || activity.edits > 0
    }

    static let hydraBackgroundSettleGrace: Duration = .seconds(15)

    /// Drops the settle waiting to run, its record with it: a new turn, new background tasks or
    /// a stopped queue supersede it. Letting the session go carries it instead (`releaseSession`).
    func cancelHydraBackgroundSettle() {
        hydraBackgroundSettleTask?.cancel()
        hydraBackgroundSettleTask = nil
        hydraLifecycle.pendingSettle = nil
    }

    func scheduleHydraSettleAfterBackgroundTasks(delay: Duration = ThreadRuntime.hydraBackgroundSettleGrace, ending: HydraJobEnding? = nil) {
        cancelHydraBackgroundSettle()
        guard let app, let thread = app.thread(threadID), thread.hydra == nil,
              let jobID = hydraJobID, app.openHydraJob(of: threadID)?.id == jobID else { return }
        hydraLifecycle.pendingSettle = HydraLifecycleState.PendingSettle(ending: ending)
        // Held strongly: a runtime let go once its session stopped idle must still close its job.
        hydraBackgroundSettleTask = Task { @MainActor [self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let app = self.app else { return }
            hydraBackgroundSettleTask = nil
            // Files are being restored and turns rewound: the revert runs this once it is done.
            guard !isReverting else { return }
            hydraLifecycle.pendingSettle = nil
            // A runtime opened afresh for the thread meanwhile owns the job from here.
            guard app.existingRuntime(for: threadID).map({ $0 === self }) ?? true,
                  phase == .idle,
                  currentTurnID == nil, finishingTurnID == nil,
                  !hydraHasOutstandingWork,
                  app.runningHydraHeads(of: threadID) == 0,
                  app.openHydraJob(of: threadID)?.id == jobID else { return }
            let resolved: HydraJobEnding = ending ?? (turns.last?.status == .completed ? .completed : .interrupted)
            await app.settleHydraJob(of: threadID, ending: resolved)
        }
    }

    /// How long background tasks alone may hold a lead's open job once its turn is over.
    /// Claude reports every task it starts, a dev server or a `tail -f` included, and one that
    /// never ends held the job and its review open for good.
    static let hydraBackgroundHoldLimit: Duration = .seconds(30 * 60)

    /// Whether background tasks are all that keep this lead's job open: no report, batch or
    /// queued delegation, no background turn on its way and no settle already scheduled.
    var hydraHeldOnlyByBackgroundTasks: Bool {
        !backgroundTasks.isEmpty && !hydraHasHeadWork && !opensTurnAfterFinish && hydraBackgroundSettleTask == nil
    }

    /// Whether the current job already waited out its hold: its background tasks no longer count
    /// as outstanding work, and its later turns, the review the wrap-up starts among them, do not
    /// hold it a second time. A new job starts a hold of its own.
    var hydraBackgroundHoldExpired: Bool {
        hydraBackgroundHoldExpiredJob != nil && hydraBackgroundHoldExpiredJob == hydraJobID
    }

    /// Ends the hold below: a new turn starts, the tasks are all gone, or the session is let go.
    /// A job whose hold already ran out stays released (`hydraBackgroundHoldExpired`).
    func cancelHydraBackgroundHold() {
        hydraBackgroundHoldTask?.cancel()
        hydraBackgroundHoldTask = nil
    }

    /// A lead turn ended with its job open, no head at work and nothing but background tasks
    /// out. Past `hydraBackgroundHoldLimit` the job wraps up without them, saying which still
    /// run, and they stop counting as its outstanding work. The hold keeps a timer of its own:
    /// every change to the task list cancels `hydraBackgroundSettleTask`. `ending` is the one
    /// the turn itself would have settled with.
    func holdHydraJobForBackgroundTasks(ending: HydraJobEnding) {
        cancelHydraBackgroundHold()
        guard let app, let thread = app.thread(threadID), thread.hydra == nil,
              let jobID = hydraJobID, hydraBackgroundHoldExpiredJob != jobID,
              app.openHydraJob(of: threadID)?.id == jobID,
              app.runningHydraHeads(of: threadID) == 0, hydraHeldOnlyByBackgroundTasks else { return }
        hydraBackgroundHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ThreadRuntime.hydraBackgroundHoldLimit)
            guard !Task.isCancelled, let self, let app = self.app else { return }
            hydraBackgroundHoldTask = nil
            guard app.existingRuntime(for: threadID) === self,
                  phase == .idle, !isReverting,
                  currentTurnID == nil, finishingTurnID == nil,
                  app.runningHydraHeads(of: threadID) == 0,
                  app.openHydraJob(of: threadID)?.id == jobID,
                  hydraHeldOnlyByBackgroundTasks else { return }
            hydraBackgroundHoldExpiredJob = jobID
            appendHydraNote(String(format: Chrome.localized("This Hydra job wrapped up while background tasks are still running: %@."), backgroundTasks.joined(separator: ", ")))
            await app.settleHydraJob(of: threadID, ending: ending)
        }
    }

    /// Synchronous preparation for stamping a non-user lead turn into its Hydra job: clears any
    /// waiting settle or earlier background stamp, binds an open job (or clears Hydra state when
    /// Hydra is off), and prepares the request and budget. Returns the request to pass to
    /// `app.beginHydraJob` when a new job must be opened, or nil otherwise.
    func prepareBackgroundHydraStamp(app: AppModel, thread: ChatThread, turnID: UUID) -> String? {
        cancelHydraBackgroundSettle()
        hydraBackgroundStampTask?.cancel()
        hydraBackgroundStampTask = nil
        if let open = app.openHydraJob(of: threadID) {
            hydraJobID = open.id
            if hydraJobPacketRequest == nil {
                hydraJobPacketRequest = HydraHandoffPacket(request: open.request)
            }
            hydraClosedJobRefused = false
            hydraBudget.beginTurn(userAuthored: false)
            hydraLedgerTurn = open.heads.isEmpty ? .request : .report
            return nil
        }
        guard app.hydraIsOn(thread) else {
            hydraJobID = nil
            hydraJobPacketRequest = nil
            hydraLedgerTurn = nil
            return nil
        }
        let request = hydraJobPacketRequest?.request
            ?? thread.hydraJobs.last?.request
            ?? lastUserRequest(before: turnID)
            ?? ""
        hydraJobPacketRequest = HydraHandoffPacket(request: request)
        hydraClosedJobRefused = false
        hydraBudget.beginTurn(userAuthored: false)
        hydraLedgerTurn = .request
        return request
    }

    /// Stamps a provider-opened background turn (`openBackgroundTurn`) via `hydraBackgroundStampTask`,
    /// which `finalizeTurn` waits for and `releaseSession` cancels if the session goes away.
    func stampBackgroundHydraTurn(app: AppModel, thread: ChatThread, turnID: UUID) {
        guard let request = prepareBackgroundHydraStamp(app: app, thread: thread, turnID: turnID) else { return }
        hydraBackgroundStampTask = Task { @MainActor [weak self] in
            // The turn owns its job while it runs or its finalizer waits for this stamp; a turn
            // finalized meanwhile appends none, or the job stays open for the next request.
            let id = await app.beginHydraJob(for: thread.id, turnID: turnID, request: request,
                                             ownedByTurn: { self?.currentTurnID == turnID || self?.finishingTurnID == turnID })
            guard !Task.isCancelled, let self, self.currentTurnID == turnID || self.finishingTurnID == turnID else { return }
            self.hydraJobID = id
        }
    }

    /// Waits for a provider-opened background turn's stamp while `finalizeTurn` runs. The task stays in
    /// `hydraBackgroundStampTask` while it is waited for, so letting the session go still cancels
    /// it (`releaseSession`); only that same task is cleared afterwards, never a newer turn's.
    func awaitPendingHydraBackgroundStamp() async {
        guard let task = hydraBackgroundStampTask else { return }
        await task.value
        if hydraBackgroundStampTask == task { hydraBackgroundStampTask = nil }
    }

    /// Folds a finished v2 lead turn into its job's ledger: whether it ran a build, the
    /// edits it made once reports or a review were in, and the review findings it took.
    func recordHydraLedger(app: AppModel, turnID: UUID, kind: HydraLedgerTurn) {
        // Non-review turns with `hydraHeads: []` (such as block refusals) are also tagged
        // `.review`; only a turn opened with `hydraReviewJobID` may update `reviewAccepted`.
        let isReview = kind == .review && hydraReviewJobID != nil
        guard let jobID = (isReview ? hydraReviewJobID : nil) ?? hydraJobID else { return }
        var calls: [ToolCall] = []
        var replies: [String] = []
        for entry in entries where entry.item.turnID == turnID {
            switch entry.item.content {
            case .tool(let call): calls.append(call)
            case .assistant(let message): replies.append(message.text)
            default: break
            }
        }
        let reply = replies.joined(separator: "\n")
        let activity = Self.hydraTurnActivity(calls: calls)
        let built = activity.built
        let verified = activity.verified
        let edits = activity.edits
        let accepted: Set<Int>
        if isReview {
            let verdicts = HydraReviewVerdicts.parse(reply)
            accepted = Set(verdicts.filter(\.value).keys)
        } else {
            accepted = []
        }
        app.updateHydraJob(jobID, of: threadID) { job in
            if built { job.leadBuilt = true }
            if kind != .request { job.leadEditsAfterReports += edits }
            if isReview {
                let count = job.reviewFindings.map { min(accepted.count, $0) } ?? accepted.count
                job.reviewAccepted = (job.reviewAccepted ?? 0) + count
                if let findings = job.reviewFindings {
                    job.reviewAccepted = min(job.reviewAccepted ?? 0, findings)
                }
            }
        }
        if kind != .request && (built || verified || edits > 0) {
            hydraBudget.recordLeadProgress()
        }
        if kind == .review { hydraReviewJobID = nil }
    }

    /// A reply row of a turn that did not finish, holding a block: the block leaves it,
    /// and the timeline says the heads never went out.
    func dropDelegationBlock(for turnID: UUID, status: TurnStatus) {
        guard let entry = entries.last(where: { $0.turnID == turnID && $0.kind == .assistant && Self.holdsDelegationBlock($0) }),
              case .assistant(var message) = entry.item.content else { return }
        message.text = HydraPrompts.withoutDelegationBlock(message.text)
        if message.text.isEmpty { message.text = Chrome.localized("Asked for sub-agents.") }
        entry.item.content = .assistant(message)
        saveRevision += 1
        scheduleSave()
        appendHydraNote(status == .interrupted
            ? Chrome.localized("No sub-agents went out: the turn was stopped before they could start. Ask again to send them.")
            : Chrome.localized("No sub-agents went out: the turn failed before they could start. Ask again to send them."))
        // The timeline note is for the UI; the lead hears it too, on its next turn.
        hydraBudget.noteDropped(HydraPrompts.interruptedBlockMessage(stopped: status == .interrupted))
    }

    static func holdsDelegationBlock(_ entry: TimelineEntry) -> Bool {
        guard case .assistant(let message) = entry.item.content else { return false }
        return HydraPrompts.hasDelegationBlock(in: message.text)
    }

    /// Resolves the provider a queued Hydra head will run on so global admission applies the
    /// right per-provider budget class and memory estimate before spawning or continuing it.
    func hydraAdmissionProvider(
        continueHeadID: UUID?,
        hasContinuePacket: Bool,
        castProfile: HydraHeadProfile?,
        launch: HydraLaunch?,
        thread: ChatThread,
        app: AppModel
    ) -> ProviderKind {
        if let headID = continueHeadID, hasContinuePacket {
            return app.thread(headID)?.provider ?? launch?.headsProvider ?? thread.provider
        }
        return castProfile?.provider ?? launch?.headsProvider ?? thread.provider
    }

    func v2ApplyLeadWorktreeTarget(
        admitted: inout [(delegation: HydraDelegation, continueHeadID: UUID?, castID: UUID?, profile: HydraHeadProfile?)],
        app: AppModel,
        thread: ChatThread
    ) -> String? {
        let needsTarget = admitted.contains {
            $0.continueHeadID == nil && !$0.delegation.files.isEmpty
                && ($0.delegation.project?.trimmed.isEmpty ?? true)
        }
        guard needsTarget, let target = app.hydraLeadWorktree(of: thread, runtime: self) else { return nil }
        for index in admitted.indices where admitted[index].continueHeadID == nil
            && !admitted[index].delegation.files.isEmpty
            && (admitted[index].delegation.project?.trimmed.isEmpty ?? true) {
            admitted[index].delegation.project = target
        }
        return "Heads that change files work in \(target), the worktree you are working in, not in \(app.hydraCheckout(of: thread) ?? "your checkout"). Set \"project\" to choose another checkout."
    }

    func chimeraAutoDispatchPicks(rows: [ChimeraCastingRow], thread: ChatThread, app: AppModel) -> [UUID: ChimeraPick] {
        let leadCandidate = ChimeraPick(provider: thread.provider, model: thread.model, effort: thread.effort)
        let leadPick = app.chimeraCanRun(leadCandidate) ? leadCandidate : nil
        return Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (UUID, ChimeraPick)? in
            let pick = row.prefill.flatMap { app.chimeraCanRun($0) ? $0 : nil } ?? leadPick
            guard let pick else { return nil }
            return (row.id, pick)
        })
    }

    static func hydraCapacityWaitMessage(
        waitingCount: Int,
        ownRunning: Int,
        otherRunning: Int,
        reason: HydraAdmissionPolicy.WaitReason
    ) -> String {
        switch reason {
        case .memoryLimit:
            if otherRunning == 0 {
                if waitingCount == 1 {
                    return String(
                        format: Chrome.localized("Sub-agents: pausing 1 task while memory is tight (%d running; starts automatically when memory frees up)"),
                        ownRunning
                    )
                }
                return String(
                    format: Chrome.localized("Sub-agents: pausing %d tasks while memory is tight (%d running; they start automatically when memory frees up)"),
                    waitingCount,
                    ownRunning
                )
            }
            if waitingCount == 1 {
                return String(
                    format: Chrome.localized("Sub-agents: pausing 1 task while memory is tight (%d running here, %d in other chats; starts automatically when memory frees up)"),
                    ownRunning,
                    otherRunning
                )
            }
            return String(
                format: Chrome.localized("Sub-agents: pausing %d tasks while memory is tight (%d running here, %d in other chats; they start automatically when memory frees up)"),
                waitingCount,
                ownRunning,
                otherRunning
            )
        case .globalCap:
            if waitingCount == 1 {
                return String(
                    format: Chrome.localized("Sub-agents: 1 task queued at the global concurrency limit (%d running across all chats; starts automatically as one finishes)"),
                    ownRunning + otherRunning
                )
            }
            return String(
                format: Chrome.localized("Sub-agents: %d tasks queued at the global concurrency limit (%d running across all chats; they start automatically as running ones finish)"),
                waitingCount,
                ownRunning + otherRunning
            )
        }
    }

    /// Updates the live capacity-wait notice while delegated heads wait for global sub-agent capacity.
    func noteHydraCapacityWaitIfNeeded(jobID: UUID?, batchID: UUID, waitingCount: Int) {
        _ = (jobID, batchID)
        guard chimeraCasting == nil, waitingCount > 0 else {
            hydraCapacityWaitNotice = nil
            return
        }
        let ownRunning = HydraAdmission.shared.activeCount(forLead: threadID)
        let snap = HydraAdmission.shared.snapshot()
        let totalRunning = max(ownRunning, snap.running + snap.reserved)
        let otherRunning = max(0, totalRunning - ownRunning)
        let reason = HydraAdmission.shared.waitReason(for: threadID) ?? .memoryLimit
        hydraCapacityWaitNotice = Self.hydraCapacityWaitMessage(
            waitingCount: waitingCount,
            ownRunning: ownRunning,
            otherRunning: otherRunning,
            reason: reason
        )
    }

    func syncHydraCapacityWaitNotice() {
        if hydraWaitingCount == 0 || chimeraCasting != nil {
            hydraCapacityWaitNotice = nil
            return
        }
        guard hydraCapacityWaitNotice != nil,
              let reason = HydraAdmission.shared.waitReason(for: threadID) else {
            hydraCapacityWaitNotice = nil
            return
        }
        let ownRunning = HydraAdmission.shared.activeCount(forLead: threadID)
        let snap = HydraAdmission.shared.snapshot()
        let totalRunning = max(ownRunning, snap.running + snap.reserved)
        let otherRunning = max(0, totalRunning - ownRunning)
        hydraCapacityWaitNotice = Self.hydraCapacityWaitMessage(
            waitingCount: hydraWaitingCount,
            ownRunning: ownRunning,
            otherRunning: otherRunning,
            reason: reason
        )
    }

    func makeTivanoHydraReport(
        headID: UUID,
        info: HydraHeadInfo,
        status: HydraHeadInfo.Status,
        summary: String?,
        landing: HydraLanding?,
        copyPath: String?,
        provider: String?,
        startupFailure: Bool,
        readOnly: Bool,
        changedInPlace: Bool
    ) -> HydraReport {
        let headThread = app?.thread(headID)
        return HydraReport(
            headIndex: info.index, task: info.task, origin: info.origin, status: status, stopReason: info.stopReason, text: summary ?? "",
            landing: landing, copyPath: copyPath, elapsed: Date.now.timeIntervalSince(info.startedAt), toolCalls: info.toolCalls,
            provider: provider, startupFailure: startupFailure, notes: info.reportNotes,
            expectsNotes: info.jobID != nil, readOnly: readOnly, changedInPlace: changedInPlace,
            headProviderID: headThread?.provider.rawValue, headModelID: headThread?.model, headThreadID: headID
        )
    }

    static func hydraReportProvenance(
        from reports: [HydraReport]
    ) -> (models: [String: HydraHeadModelSnapshot]?, threadIDs: [String: UUID]?) {
        var models: [String: HydraHeadModelSnapshot] = [:]
        var threadIDs: [String: UUID] = [:]
        for report in reports {
            let name = HydraRoster.persona(at: report.headIndex).name
            if let providerID = report.headProviderID {
                models[name] = HydraHeadModelSnapshot(provider: providerID, model: report.headModelID)
            }
            if let threadID = report.headThreadID {
                threadIDs[name] = threadID
            }
        }
        return (models.isEmpty ? nil : models, threadIDs.isEmpty ? nil : threadIDs)
    }

    func prepareChimeraCastingRows(
        batchID: UUID,
        sessionLaunch: HydraLaunch,
        thread: ChatThread,
        app: AppModel
    ) -> (rows: [ChimeraCastingRow], refusals: [String], rejectedNames: [String]) {
        // The numbers the lead wrote came from the presets its session launched with;
        // live Settings decide whether those presets are still enabled.
        let sessionPresets = sessionLaunch.chimeraPresetList
        let livePresets = app.settings.chimeraPresets
        let leadCandidate = ChimeraPick(provider: thread.provider, model: thread.model, effort: thread.effort)
        let leadPick = app.chimeraCanRun(leadCandidate) ? leadCandidate : nil
        let localizedBuiltinTitle: (ChimeraBuiltin) -> String = { Chrome.localized($0.title) }
        var rows: [ChimeraCastingRow] = []
        var refusals: [String] = []
        var rejectedNames: [String] = []
        var rejectedIndices: [Int] = []
        for index in hydraWaiting.indices where hydraWaiting[index].batchID == batchID {
            let item = hydraWaiting[index]
            guard let id = item.castID else { continue }
            let role = item.delegation.role?.trimmed.nilIfEmpty ?? item.delegation.task
            switch ChimeraPrompts.resolveDelegation(
                identityNumber: item.delegation.preset,
                role: role,
                sessionPresets: sessionPresets,
                livePresets: livePresets,
                localizedBuiltinTitle: localizedBuiltinTitle
            ) {
            case .disabled(let disabledName):
                rejectedIndices.append(index)
                rejectedNames.append(item.delegation.name ?? item.delegation.task)
                refusals.append("[Hydra] Refused sub-agent role \"\(disabledName)\": this role is disabled in Settings. Choose an enabled identity from your current list, omit identity with a different role to run on your own model, or do the work yourself.")
            case .enabled(let livePreset):
                hydraWaiting[index].rolePrompt = livePreset.effectivePrompt
                hydraWaiting[index].chimeraPresetID = livePreset.id
                let remembered: ChimeraPick? = ChimeraPrompts.isDisabledRole(
                    role,
                    presetID: livePreset.id,
                    livePresets: livePresets,
                    localizedBuiltinTitle: localizedBuiltinTitle
                ) ? nil : thread.chimeraLastPicks[ChimeraPrompts.roleKey(role)]
                    .flatMap { app.chimeraCanRun($0) ? $0 : nil }
                let presetPick = livePreset.pick.flatMap { app.chimeraCanRun($0) ? $0 : nil }
                rows.append(ChimeraCastingRow(
                    id: id,
                    role: role,
                    task: item.delegation.task,
                    prefill: remembered ?? presetPick ?? leadPick,
                    presetID: livePreset.id
                ))
            case .adHoc:
                hydraWaiting[index].rolePrompt = nil
                hydraWaiting[index].chimeraPresetID = nil
                let remembered = thread.chimeraLastPicks[ChimeraPrompts.roleKey(role)]
                    .flatMap { app.chimeraCanRun($0) ? $0 : nil }
                rows.append(ChimeraCastingRow(
                    id: id,
                    role: role,
                    task: item.delegation.task,
                    prefill: remembered ?? leadPick,
                    presetID: nil
                ))
            }
        }
        for index in rejectedIndices.reversed() {
            hydraWaiting.remove(at: index)
        }
        return (rows, refusals, rejectedNames)
    }

    func isChimeraCastingRowDisabled(_ row: ChimeraCastingRow, app: AppModel) -> Bool {
        ChimeraPrompts.isDisabledRole(
            row.role,
            presetID: row.presetID,
            livePresets: app.settings.chimeraPresets,
            localizedBuiltinTitle: { Chrome.localized($0.title) }
        )
    }

    func queuedChimeraDisabledRefusal(
        delegation: HydraDelegation,
        continueHeadID: UUID?,
        castProfile: HydraHeadProfile?,
        presetID: UUID?,
        launch: HydraLaunch?,
        app: AppModel
    ) -> String? {
        guard launch?.isChimera == true else { return nil }
        if let headID = continueHeadID, let name = delegation.continueHead {
            guard let info = app.thread(headID)?.hydra,
                  let reason = app.disabledChimeraHeadReason(info) else {
                return nil
            }
            return HydraPrompts.v2ContinueRefusal(name: name, reason: reason)
        }
        let role = castProfile?.name ?? delegation.role?.trimmed.nilIfEmpty ?? ""
        guard presetID != nil || !role.isEmpty else { return nil }
        guard ChimeraPrompts.isDisabledRole(
            role,
            presetID: presetID,
            livePresets: app.settings.chimeraPresets,
            localizedBuiltinTitle: { Chrome.localized($0.title) }
        ) else {
            return nil
        }
        let display = presetID.flatMap { id in
            app.settings.chimeraPresets.first(where: { $0.id == id })?.briefName.nilIfEmpty
        } ?? role.nilIfEmpty ?? delegation.task
        return "[Hydra] Refused sub-agent role \"\(display)\": this role is disabled in Settings. Choose an enabled identity from your current list, omit identity with a different role to run on your own model, or do the work yourself."
    }

    func chimeraEmptyCastingRefusalMessage(disabledRoles: [String], deferred: [String]) -> String {
        var parts = deferred
        if disabledRoles.isEmpty {
            parts.append("[Hydra] The user skipped every helper in that Chimera casting. Do the work yourself or ask again.")
        } else {
            let names = disabledRoles.joined(separator: ", ")
            parts.append("[Hydra] No helpers were sent from that Chimera casting because disabled sub-agent role(s) (\(names)) are turned off in Settings or were skipped. Choose only enabled identities from your current list, or do the work yourself.")
        }
        return parts.joined(separator: "\n\n")
    }
}
