import Foundation

/// Prompt-level contract and reminder policy for Tivano's optional compact replies mode.
///
/// Native system-prompt providers receive `systemInstructions` once at session launch so toggling
/// the setting mid-session does not invalidate KV prompt caches or restart the session. Mid-session
/// toggles and non-system-prompt providers use lightweight bracketed turn reminders tracked by
/// `CompactReplySessionState`.
enum CompactReplyPolicy {
    enum PendingReminder: String, Codable, Equatable, Sendable {
        case turnOn = "on"
        case turnOff = "off"
    }

    static let systemInstructions = """
    [Tivano compact replies]
    Lead with the result, answer, or decision in the first sentence. Skip greetings, filler, transition phrases, restating the question, pre-tool step-by-step narration, repeated summaries, and unsolicited follow-up suggestions.
    Default to 1–4 short sentences or 3–5 tight bullets without multi-level headings or sprawling tables unless asked. Avoid large code blocks or full diffs unless requested; cite key file paths or symbols instead. When synthesizing sub-agent reports, give the combined conclusion directly rather than echoing reports verbatim.
    Never omit actionable errors and root causes, questions or approvals needing user input, blockers, affected files (a single compact line is fine), or key assumptions that change behavior. User requests for depth or code take precedence.
    """

    static let turnOnReminder = "[Compact replies enabled: Lead with the result, answer, or decision in the first sentence. Skip greetings, filler, transition phrases, restating the question, pre-tool step-by-step narration, repeated summaries, and unsolicited follow-up suggestions. Default to 1–4 short sentences or 3–5 tight bullets without multi-level headings or sprawling tables unless asked, and avoid large code blocks or full diffs unless requested (cite key file paths or symbols instead). When synthesizing sub-agent reports, give the combined conclusion directly rather than echoing reports verbatim. Never omit actionable errors and root causes, questions or approvals needing user input, blockers, affected files (a single compact line is fine), or key assumptions that change behavior. User requests for depth or code take precedence.]"

    static let turnOffReminder = "[Compact replies disabled: Return to normal detail and formatting for this and subsequent replies, overriding the earlier compact-reply instruction.]"

    static func supportsNativeSystemPrompt(_ provider: ProviderKind) -> Bool {
        switch provider {
        case .claude, .codex, .copilot, .omp, .pi, .tivanoCode:
            return true
        case .opencode, .grok, .devin, .antigravity, .kimi, .dsh, .minimaxCode, .commandcode, .zcode:
            return false
        }
    }

    static func combineAppendSystemPrompt(_ existing: String?, compactReplies: Bool) -> String? {
        guard compactReplies else { return existing }
        if let trimmed = existing?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed + "\n\n" + systemInstructions
        }
        return systemInstructions
    }

    static func reminderText(for reminder: PendingReminder) -> String {
        switch reminder {
        case .turnOn: turnOnReminder
        case .turnOff: turnOffReminder
        }
    }
}

/// Tracks the compact-reply system baseline and mid-session override state for one provider session.
struct CompactReplySessionState: Equatable, Sendable {
    typealias PendingReminder = CompactReplyPolicy.PendingReminder

    private(set) var systemBaseline: Bool
    private(set) var sentOnOverride = false
    private(set) var sentOffOverride = false

    init(systemBaseline: Bool = false, resumedTranscriptOverride: PendingReminder? = nil) {
        self.systemBaseline = systemBaseline
        switch resumedTranscriptOverride {
        case .turnOn:
            self.sentOnOverride = !systemBaseline
        case .turnOff:
            self.sentOffOverride = systemBaseline
        case nil:
            break
        }
    }

    func nextReminder(enabled: Bool) -> PendingReminder? {
        if enabled != systemBaseline {
            return enabled ? .turnOn : .turnOff
        }
        if enabled && sentOffOverride {
            return .turnOn
        }
        if !enabled && sentOnOverride {
            return .turnOff
        }
        return nil
    }

    mutating func recordSent(_ reminder: PendingReminder) {
        switch reminder {
        case .turnOn:
            if systemBaseline {
                sentOffOverride = false
            } else {
                sentOnOverride = true
            }
        case .turnOff:
            if systemBaseline {
                sentOffOverride = true
            } else {
                sentOnOverride = false
            }
        }
    }

    static func reminderText(for reminder: PendingReminder) -> String {
        CompactReplyPolicy.reminderText(for: reminder)
    }
}
