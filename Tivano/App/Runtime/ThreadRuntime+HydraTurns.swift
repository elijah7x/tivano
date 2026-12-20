import Foundation

// A lead's Hydra job across its turns, its session and a revert: the stamp a turn gets, a
// settle carried past the session being let go or a revert, a review claimed before its first
// wait, and the background commands a stop killed with a head's turn. Kept out of
// `ThreadRuntime.swift`, which must not grow.
extension ThreadRuntime {
    /// The state behind the above, one stored field of the runtime (`hydraLifecycle`).
    struct HydraLifecycleState {
        /// A settle waiting to run and the ending it settles with (nil: the last turn's).
        struct PendingSettle { var ending: HydraJobEnding? }
        /// Kept from its scheduling until it runs or a new turn, new background tasks or a
        /// stopped queue cancel it: letting the session go schedules it again
        /// (`releaseSession`), and a revert it ran into runs it once done
        /// (`resumeHydraSettleAfterRevert`).
        var pendingSettle: PendingSettle?
        /// A review of the lead's job is claimed and has not returned yet
        /// (`AppModel.reviewHydraJob`).
        var reviewClaimed = false
        /// Background commands a stop killed with the session while a head's turn ran, with
        /// that turn, until the head's report takes them (`AppModel.hydraHeadTurnFinished`).
        var stoppedTasks: [(turnID: UUID, tasks: [String])] = []
        /// Whether the live transcript still carries Hydra/Chimera policy and whether the
        /// disabled notice has been delivered after sub-agents were switched off.
        var disabledNotice = HydraDisabledNoticeState()
        /// Turn whose provider emitted `.turnCompleted(status: .failed, ...)`, so `startTurn`
        /// does not commit disabled-notice delivery if `session.send` returns normally.
        var failedTurnID: UUID?
        /// Turn that most recently committed `recordDisabledNoticeSent()`, rolled back if that
        /// turn later fails asynchronously.
        var disabledNoticeCommitTurnID: UUID?
    }

    // MARK: - Sub-agents turned off mid-chat

    func threadHasPriorHydraHistory(app: AppModel, thread: ChatThread) -> Bool {
        hydraLifecycle.disabledNotice.transcriptHasPolicy
            || hydraJobID != nil
            || !thread.hydraJobs.isEmpty
            || !app.hydraTeam(of: threadID).isEmpty
    }

    func installHydraDisabledNoticeState(thread: ChatThread, app: AppModel, hasPriorTranscript: Bool) {
        guard !thread.isHelper else { return }
        let hasHistory = !thread.hydraJobs.isEmpty || !app.hydraTeam(of: threadID).isEmpty
        hydraLifecycle.disabledNotice.sessionInstalled(hasPriorTranscript: hasPriorTranscript, threadHasHydraHistory: hasHistory)
    }

    func prependHydraDisabledNoticeIfNeeded(
        to promptBody: inout String,
        addedContextOrPrefix: inout Bool,
        thread: ChatThread,
        hydraOn: Bool,
        text: String,
        isFinalReport: Bool,
        hydraHeads: [Int]?
    ) -> Bool {
        guard !thread.isHelper, !isFinalReport, hydraHeads == nil,
              SlashCommand.name(in: text) == nil,
              hydraLifecycle.disabledNotice.shouldPrependNotice(hydraOn: hydraOn) else { return false }
        promptBody = HydraPrompts.v2DisabledNotice + promptBody
        addedContextOrPrefix = true
        return true
    }

    func commitHydraDisabledNoticeState(
        sentWithHydra: Bool,
        sentDisabledNotice: Bool,
        text: String,
        hydraHeads: [Int]?,
        turnID: UUID
    ) {
        guard hydraLifecycle.failedTurnID != turnID else { return }
        if sentWithHydra {
            hydraLifecycle.disabledNotice.recordHydraTurnSent()
            hydraLifecycle.disabledNoticeCommitTurnID = nil
        } else if sentDisabledNotice || (hydraHeads?.isEmpty == true && text == HydraPrompts.v2DisabledRefusal) {
            hydraLifecycle.disabledNotice.recordDisabledNoticeSent()
            hydraLifecycle.disabledNoticeCommitTurnID = turnID
            deferredRefusals.removeAll { $0 == HydraPrompts.v2DisabledRefusal }
        }
    }

    func noteHydraTurnFailed(_ turnID: UUID?) {
        guard let turnID else { return }
        hydraLifecycle.failedTurnID = turnID
        if hydraLifecycle.disabledNoticeCommitTurnID == turnID {
            hydraLifecycle.disabledNotice.revertFailedDisabledNotice()
            hydraLifecycle.disabledNoticeCommitTurnID = nil
        }
    }

    func reconcileHydraDisabledNoticeAfterRevert(app: AppModel) {
        hydraLifecycle.disabledNotice.resetForRevert()
        hydraLifecycle.disabledNoticeCommitTurnID = nil
        guard let thread = app.thread(threadID), !thread.isHelper, !turns.isEmpty else { return }
        let hasHistory = !thread.hydraJobs.isEmpty || !app.hydraTeam(of: threadID).isEmpty
        hydraLifecycle.disabledNotice.sessionInstalled(hasPriorTranscript: true, threadHasHydraHistory: hasHistory)
    }

    func replaceAssistantMessage(_ entry: TimelineEntry, _ message: AssistantMessage, text: String) {
        var updated = message
        updated.text = text
        entry.item.content = .assistant(updated)
        saveRevision += 1
        scheduleSave()
    }

    /// The reports an idle lead can hear now: every one waiting. A delegation's reports
    /// only get here once its whole batch is back (see `settleBatches`), and a head the
    /// user queued or sent out directly has nothing to do with a batch; neither waits on
    /// another delegation still out, which can mean waiting out a job of twenty minutes.
    func flushableHydraReports() -> [HydraReport] {
        hydraPendingReports.sorted { $0.headIndex < $1.headIndex }
    }

    // MARK: - Stamping a turn into its job

    /// Stamps a lead's turn into its Hydra job before the turn goes on. The user's own words,
    /// queued ones included, join the open job as a follow-up or open a job with them as its
    /// request. A turn Tivano started (an auto-continuation, a scheduled limit resume, a queued
    /// automatic prompt, a lost background task's wake) is no follow-up from the user: it joins
    /// the open job as it is, or opens one on the request before it, never on its own prompt,
    /// awaiting `beginHydraJob` directly so `releaseSession` cannot cancel the stamp mid-start.
    /// Head reports, reviews, refusals, briefs and heads' own turns are not stamped.
    func stampHydraTurn(app: AppModel, thread: ChatThread, turnID: UUID, text: String, attachments: [Attachment],
                        hydraHeads: [Int]?, hydraBrief: Bool, userAuthored: Bool) async {
        guard hydraHeads == nil, !hydraBrief, thread.hydra == nil else { return }
        let continuesJob = hydraJobID != nil && app.openHydraJob(of: threadID)?.id == hydraJobID
        guard continuesJob || app.hydraIsOn(thread) else { return }
        if userAuthored {
            await stampHydraUserTurn(app: app, turnID: turnID, text: text, attachments: attachments.map(\.path))
        } else {
            if let request = prepareBackgroundHydraStamp(app: app, thread: thread, turnID: turnID) {
                let id = await app.beginHydraJob(for: thread.id, turnID: turnID, request: request, ownedByTurn: { self.currentTurnID == turnID })
                if currentTurnID == turnID { hydraJobID = id }
            }
        }
    }

    /// Ledger kind for a lead turn starting in `startTurn`: nil outside a lead job, `.review`
    /// for reviews/refusals (`[]`), `.report` for head reports or an internal turn continuing a
    /// job whose heads have already worked (matching `prepareBackgroundHydraStamp`), else `.request`.
    func hydraLedgerTurnKind(app: AppModel, thread: ChatThread, hydraHeads: [Int]?, hydraBrief: Bool, userInitiated: Bool) -> HydraLedgerTurn? {
        guard hydraJobID != nil, !hydraBrief, thread.hydra == nil else { return nil }
        if let hydraHeads { return hydraHeads.isEmpty ? .review : .report }
        if !userInitiated, let open = app.openHydraJob(of: threadID), open.id == hydraJobID, !open.heads.isEmpty {
            return .report
        }
        return .request
    }

    /// The request a job opened by a turn Tivano started stands for: the last message the user
    /// wrote in a turn other than `turnID`. Hydra's own messages (reports, reviews, refusals,
    /// briefs), Tivano's canned continuations and a lost background task's wake are no request
    /// of the user's.
    func lastUserRequest(before turnID: UUID) -> String? {
        let canned: Set<String> = [AutoContinue.continueMessage, AutoContinue.failedTurnContinueMessage]
        let wake = Self.lostBackgroundWakeMessage.components(separatedBy: "%@").first ?? Self.lostBackgroundWakeMessage
        for entry in entries.reversed() where entry.item.turnID != turnID {
            guard case .user(let message) = entry.item.content, !message.isFromHydra, !message.isHydraBrief else { continue }
            let text = message.text.trimmed
            if !text.isEmpty, !canned.contains(text), !text.hasPrefix(wake) { return text }
        }
        return nil
    }

    // MARK: - A settle the session or a revert stood in the way of

    /// A settle a revert ran into (the revert let the session go, or the grace ran out while
    /// files were being restored) runs once the revert is done: nothing else comes back for it,
    /// and the job would stay open with no turn to close it.
    func resumeHydraSettleAfterRevert() {
        guard let pending = hydraLifecycle.pendingSettle, hydraBackgroundSettleTask == nil else { return }
        scheduleHydraSettleAfterBackgroundTasks(delay: .zero, ending: pending.ending)
    }

    /// A pending settle whose job's own request turn was just reverted must not review or
    /// auto-merge that job once `resumeHydraSettleAfterRevert` runs it.
    func interruptPendingHydraSettleIfReverted(_ removedIDs: Set<UUID>, app: AppModel) {
        guard hydraLifecycle.pendingSettle != nil,
              let jobTurnID = app.openHydraJob(of: threadID)?.turnID,
              removedIDs.contains(jobTurnID) else { return }
        // Drop any settle task already queued with the old ending so the defer re-schedules it
        // as `.interrupted`.
        hydraBackgroundSettleTask?.cancel()
        hydraBackgroundSettleTask = nil
        hydraLifecycle.pendingSettle?.ending = .interrupted
    }

    // MARK: - One review at a time

    /// Whether a review of this lead's job is claimed (see `AppModel.reviewHydraJob`).
    var hydraReviewClaimed: Bool { hydraLifecycle.reviewClaimed }

    /// Claims the review of this lead's job before its first wait; false when one is claimed
    /// already, and the second settle then leaves the review to the first.
    func claimHydraReview() -> Bool {
        guard !hydraLifecycle.reviewClaimed else { return false }
        hydraLifecycle.reviewClaimed = true
        return true
    }

    func releaseHydraReviewClaim() {
        hydraLifecycle.reviewClaimed = false
    }

    // MARK: - Background commands a stop killed with a head's turn

    /// The session was let go with background commands still running while a head's turn ran
    /// or was being finalized. The interrupt watchdog does so before the turn is finalized,
    /// which empties `backgroundTasks` before the head's report reads it: the names go with
    /// the turn instead.
    func noteBackgroundTasksStopped(_ tasks: [String]) {
        guard !tasks.isEmpty, thread?.hydra?.kind == .tivano,
              let turnID = currentTurnID ?? finishingTurnID else { return }
        hydraLifecycle.stoppedTasks.append((turnID: turnID, tasks: tasks))
    }

    /// The commands a stop killed with this head's turns since its last report, for the report
    /// now going out: the turn that just ended, and an earlier one whose report rides on a later
    /// turn (a head stopped for its budget reports in its next turn).
    func takeBackgroundTasksStopped() -> [String] {
        var names: [String] = []
        for record in hydraLifecycle.stoppedTasks {
            for task in record.tasks where !names.contains(task) { names.append(task) }
        }
        hydraLifecycle.stoppedTasks.removeAll()
        return names
    }
}
