import Foundation

extension ThreadRuntime {
    /// Says yes for a head whose lead has full access. The head already runs with full
    /// access itself, but an extension of the user's own (a Pi command guard) can still ask
    /// whether to go ahead, and nobody sits at a head's chat to answer. A lead on a
    /// stricter mode, and any question that is not a plain go-ahead, still reach the user.
    /// The head's chat keeps a line saying what was approved, and an answer that could not be
    /// delivered leaves the question open and tells the lead's chat the head is waiting.
    func approveForHydraHead(_ request: QuestionRequest) -> Bool {
        guard let approval = request.approval,
              let head = thread, head.isHydraHead,
              let leadID = head.parentThreadID, app?.thread(leadID)?.runtimeMode == .fullAccess else { return false }
        let asked = TextCleanup.singleLine(request.questions.first?.prompt ?? "", limit: 200)
        appendNotice(.info, String(format: Chrome.localized("Approved under full access: %@"), asked))
        answer(request, answers: approval, undelivered: { [weak self] in
            guard let self else { return }
            app?.hydraHeadStartedWaiting(threadID)
            app?.threadNeedsAttention(threadID)
        })
        return true
    }
}
