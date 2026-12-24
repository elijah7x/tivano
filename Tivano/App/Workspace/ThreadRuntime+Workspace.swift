import Foundation

/// What the workspace engine reads from a chat, and the little it changes there.
extension ThreadRuntime {
    /// The words a turn ended with.
    func workspaceReply(_ turnID: UUID) -> (entry: TimelineEntry, text: String)? {
        for entry in entries.reversed() where entry.unobservedItem.turnID == turnID {
            if case .assistant(let message) = entry.unobservedItem.content, !message.text.trimmed.isEmpty { return (entry, message.text) }
        }
        return nil
    }

    /// Why a turn failed, as the chat says it.
    func workspaceError(_ turnID: UUID) -> String? {
        for entry in entries.reversed() where entry.unobservedItem.turnID == turnID {
            if case .notice(let notice) = entry.unobservedItem.content, notice.level != .info { return notice.message.trimmed.nilIfEmpty }
        }
        return nil
    }

    func replaceWorkspaceReply(_ entry: TimelineEntry, with text: String) {
        guard case .assistant(var message) = entry.item.content, message.text != text else { return }
        message.text = text
        entry.item.content = .assistant(message)
        saveRevision += 1
        scheduleSave()
    }

    /// Nobody sits at a workspace's chats to answer a provider's own prompt. A worker has full
    /// access and asks in its last words instead; a coordinator has tools of the app's for it.
    func answerForWorkspace(_ request: QuestionRequest) -> Bool {
        guard let ref = thread?.workspaceRef else { return false }
        if ref.taskID != nil, let approval = request.approval {
            answer(request, answers: approval)
            return true
        }
        let words = ref.isMainThread
            ? "Nobody can answer here. Use ask_user for a choice only the user can make, otherwise decide yourself."
            : "Nobody can answer here. Decide yourself; if the decision is not yours, end your turn with status \"ask\"."
        answer(request, answers: Dictionary(request.questions.map { ($0.id, [words]) }, uniquingKeysWith: { a, _ in a }))
        return true
    }

    func answerForWorkspace(_ request: ApprovalRequest) -> Bool {
        guard let ref = thread?.workspaceRef else { return false }
        let wanted: [ApprovalRequest.Option.Role] = ref.isMainThread ? [.decline, .cancel] : [.approve, .approveAlways]
        guard let option = wanted.lazy.compactMap({ role in request.options.first { $0.role == role } }).first else { return false }
        resolve(request, option: option)
        return true
    }
}
