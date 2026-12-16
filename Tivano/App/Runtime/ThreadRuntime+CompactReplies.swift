import Foundation

extension ThreadRuntime {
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
        thread: ChatThread,
        app: AppModel
    ) {
        compactReplyState.recordSent(reminder)
        if !thread.provider.isAPIKeyBased {
            app.updateThread(threadID) { $0.compactReplyTranscriptOverride = reminder.rawValue }
        }
    }

    func clearCompactReplyTranscriptOverride(app: AppModel) {
        app.updateThread(threadID) { $0.compactReplyTranscriptOverride = nil }
    }
}
