import Foundation

/// What the thread says when the quiet watchdog stops a turn (see `watchQuiet`).
extension ThreadRuntime {
    func quietStopNotice(toolRunning: Bool) -> (level: Notice.Level, message: String) {
        let name = thread?.provider.displayName ?? Chrome.localized("The agent")
        if toolRunning, turnEndsWithReply {
            return (.warning, String(format: Chrome.localized("A tool %@ started never finished, so Tivano stopped the turn after 30 quiet minutes. Check that the reply above is complete."), name))
        }
        let message = toolRunning
            ? Chrome.localized("%@ sent nothing for 30 minutes while a tool ran, so Tivano stopped the turn.")
            : Chrome.localized("%@ sent nothing for 10 minutes, so Tivano stopped the turn.")
        return (.error, String(format: message, name))
    }

    /// Whether the running turn's latest entry, notices aside, is a written reply. A tool
    /// still at work then was probably left behind by it, such as a background command that
    /// hung. ACP agents never mark a reply complete, so the notice must not claim it is.
    private var turnEndsWithReply: Bool {
        guard let turnID = currentTurnID else { return false }
        for entry in entries.reversed() {
            guard let entryTurn = entry.item.turnID else { continue }
            guard entryTurn == turnID else { return false }
            switch entry.item.content {
            case .notice: continue
            case .assistant(let message): return !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default: return false
            }
        }
        return false
    }
}
