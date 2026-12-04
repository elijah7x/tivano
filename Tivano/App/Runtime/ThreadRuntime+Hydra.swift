import Foundation

extension ThreadRuntime {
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
            // The inherited paths belong to the checkout the earlier head landed in.
            if delegation.project == nil, let target = earlier.hydra?.targetCheckout,
               target != app.hydraCheckout(of: thread) {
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

    func v2OwnershipCheckout(_ delegation: HydraDelegation, app: AppModel, thread: ChatThread) -> String? {
        guard let leadCheckout = app.hydraCheckout(of: thread) else { return nil }
        guard let project = delegation.project, !project.trimmed.isEmpty else { return leadCheckout }
        let expanded = (project as NSString).expandingTildeInPath
        if let target = app.projects.first(where: { $0.name.caseInsensitiveCompare(expanded) == .orderedSame }) {
            return target.id == thread.projectID ? leadCheckout : target.path
        }
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: leadCheckout, isDirectory: true)).standardizedFileURL.path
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

    static func v2OwnershipPath(_ file: String, checkout: String) -> String? {
        let file = (file.trimmed as NSString).expandingTildeInPath
        guard !file.isEmpty else { return nil }
        let root = URL(fileURLWithPath: checkout, isDirectory: true).standardizedFileURL.path
        let path = URL(fileURLWithPath: file, relativeTo: URL(fileURLWithPath: root, isDirectory: true)).standardizedFileURL.path
        guard path == root || path.hasPrefix(root == "/" ? root : root + "/") else { return nil }
        return path
    }

    static let hydraBackgroundSettleGrace: Duration = .seconds(15)

    func cancelHydraBackgroundSettle() {
        hydraBackgroundSettleTask?.cancel()
        hydraBackgroundSettleTask = nil
    }

    func scheduleHydraSettleAfterBackgroundTasks(delay: Duration = ThreadRuntime.hydraBackgroundSettleGrace, ending: HydraJobEnding? = nil) {
        cancelHydraBackgroundSettle()
        guard let app, let thread = app.thread(threadID), thread.hydra == nil,
              let jobID = hydraJobID, app.openHydraJob(of: threadID)?.id == jobID else { return }
        hydraBackgroundSettleTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let app = self.app else { return }
            hydraBackgroundSettleTask = nil
            guard phase == .idle, !isReverting,
                  currentTurnID == nil, finishingTurnID == nil,
                  !hydraHasOutstandingWork,
                  app.runningHydraHeads(of: threadID) == 0,
                  app.openHydraJob(of: threadID)?.id == jobID else { return }
            let resolved: HydraJobEnding = ending ?? (turns.last?.status == .completed ? .completed : .interrupted)
            await app.settleHydraJob(of: threadID, ending: resolved)
        }
    }

    func stampBackgroundHydraTurn(app: AppModel, thread: ChatThread, turnID: UUID) {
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
            return
        }
        guard app.hydraIsOn(thread) else {
            hydraJobID = nil
            hydraJobPacketRequest = nil
            hydraLedgerTurn = nil
            return
        }
        let request = hydraJobPacketRequest?.request
            ?? thread.hydraJobs.last?.request
            ?? turns.reversed().compactMap { $0.id != turnID ? userText(of: $0).trimmed.nilIfEmpty : nil }.first
            ?? ""
        hydraJobPacketRequest = HydraHandoffPacket(request: request)
        hydraClosedJobRefused = false
        hydraBudget.beginTurn(userAuthored: false)
        hydraLedgerTurn = .request
        hydraBackgroundStampTask = Task { @MainActor [weak self] in
            let id = await app.beginHydraJob(for: thread.id, turnID: turnID, request: request)
            guard !Task.isCancelled, let self, self.currentTurnID == turnID || self.finishingTurnID == turnID else { return }
            self.hydraJobID = id
        }
    }

    func awaitPendingHydraBackgroundStamp() async {
        guard let task = hydraBackgroundStampTask else { return }
        hydraBackgroundStampTask = nil
        await task.value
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
}
