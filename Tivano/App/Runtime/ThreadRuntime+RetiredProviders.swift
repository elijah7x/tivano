import Foundation

extension ThreadRuntime {
    /// A chat of the retired Cursor CLI, now on Grok Build, cannot resume Cursor's session
    /// (`ChatThread.cursorChatHandoffPending`): its first send starts the new session from the
    /// history above, the way a staged provider switch does, unless that switch (or a handoff
    /// already waiting) takes the snapshot itself. Like every continuation, the history rides on
    /// the first ordinary message, so a slash command sent first runs without it.
    func handOffRetiredCursorChat() {
        guard let app, let thread, thread.cursorChatHandoffPending else { return }
        if thread.pendingProviderSwitch == nil, continuation?.isProviderHandoff != true,
           !thread.provider.restoresFromTextTranscript {
            rebuildProviderHandoff()
            appendNotice(.info, Chrome.localized("Cursor CLI is now part of Grok Build. This chat continues in Grok Build from the messages above."))
            saveRevision += 1
            saveNow()
        }
        app.updateThread(threadID) { $0.cursorChatHandoffPending = false }
    }
}
