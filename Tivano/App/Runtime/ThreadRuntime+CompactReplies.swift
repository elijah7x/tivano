import Foundation

extension ThreadRuntime {
    func usesCompactReportStyle(for thread: ChatThread?, app: AppModel) -> Bool {
        thread.map { !$0.isHelper && app.settings.compactReplies } ?? false
    }

    func compactReplyLaunchPrompt(
        for thread: ChatThread,
        app: AppModel
    ) -> (baseline: Bool, appendSystemPrompt: String?) {
        let baseline = !thread.isHelper
            && CompactReplyPolicy.supportsNativeSystemPrompt(thread.provider)
            && app.settings.compactReplies
        let appendSystemPrompt = CompactReplyPolicy.combineAppendSystemPrompt(
            nil,
            compactReplies: baseline
        )
        return (baseline, appendSystemPrompt)
    }

    func installCompactReplyState(
        baseline: Bool,
        thread: ChatThread,
        resumedID: String? = nil
    ) {
        let resumedOverride: CompactReplyPolicy.PendingReminder? = (resumedID != nil && !thread.isHelper)
            ? thread.compactReplyTranscriptOverride.flatMap(CompactReplyPolicy.PendingReminder.init(rawValue:))
            : nil
        compactReplyState = CompactReplySessionState(
            systemBaseline: baseline,
            resumedTranscriptOverride: resumedOverride
        )
    }

    func prependCompactReplyReminder(
        to promptBody: inout String,
        addedContextOrPrefix: inout Bool,
        thread: ChatThread,
        app: AppModel,
        text: String,
        isFinalReport: Bool,
        hydraHeads: [Int]?
    ) -> CompactReplyPolicy.PendingReminder? {
        guard !thread.isHelper && !isFinalReport && hydraHeads?.isEmpty != true
            && SlashCommand.name(in: text) == nil,
            let reminder = compactReplyState.nextReminder(enabled: app.settings.compactReplies) else {
            return nil
        }
        let reminderText = CompactReplyPolicy.reminderText(for: reminder)
        promptBody = promptBody.isEmpty ? reminderText : reminderText + "\n\n" + promptBody
        addedContextOrPrefix = true
        return reminder
    }

    func commitCompactReplyReminder(
        _ reminder: CompactReplyPolicy.PendingReminder,
        turnID: UUID? = nil,
        thread: ChatThread,
        app: AppModel
    ) {
        let currentThread = app.thread(threadID)
        let previousOverride = currentThread?.compactReplyTranscriptOverride
        let activeSessionID = currentThread?.providerSessionID ?? unsentSessionID
        compactReplyState.recordSent(reminder)
        app.updateThread(threadID) { $0.compactReplyTranscriptOverride = reminder.rawValue }
        if let targetTurnID = turnID ?? currentTurnID {
            updateTurn(targetTurnID) {
                $0.compactReplyReminder = reminder.rawValue
                $0.compactReplyPreviousOverride = previousOverride
                $0.compactReplyReminderSessionID = activeSessionID
            }
        }
    }

    func clearCompactReplyTranscriptOverride(app: AppModel) {
        app.updateThread(threadID) { $0.compactReplyTranscriptOverride = nil }
    }

    func reconcileCompactReplyOverrideAfterRevert(removed: [TurnRecord], app: AppModel) {
        guard let currentSessionID = app.thread(threadID)?.providerSessionID, !turns.isEmpty else {
            clearCompactReplyTranscriptOverride(app: app)
            return
        }
        guard let firstRemoved = removed.first(where: { turn in
            turn.compactReplyReminder != nil
                && (turn.compactReplyReminderSessionID == nil || turn.compactReplyReminderSessionID == currentSessionID)
        }) else {
            return
        }
        let restored = firstRemoved.compactReplyPreviousOverride
            ?? turns.last(where: {
                $0.compactReplyReminder != nil && $0.compactReplyReminderSessionID == currentSessionID
            })?.compactReplyReminder
        app.updateThread(threadID) { $0.compactReplyTranscriptOverride = restored }
    }
}
