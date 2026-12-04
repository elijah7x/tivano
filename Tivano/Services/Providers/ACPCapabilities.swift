import Foundation

/// Maps Tivano's runtime and interaction modes onto an ACP agent's session mode IDs.
struct ACPSessionModeMap: Sendable, Equatable {
    var plan: String
    var supervised: String
    var autoAcceptEdits: String
    var autoAcceptEditsWithoutShell: String
    var auto: String
    var fullAccess: String
    var missingModeMessage: String

    func modeID(runtimeMode: RuntimeMode, interaction: InteractionMode, deniesShell: Bool) -> String {
        if interaction == .plan { return plan }
        return switch runtimeMode {
        case .supervised: supervised
        case .autoAcceptEdits: deniesShell ? autoAcceptEditsWithoutShell : autoAcceptEdits
        case .auto: auto
        case .fullAccess: fullAccess
        }
    }
}

/// Minimum `major.minor.patch` CLI version required for a provider's ACP subcommand.
struct ACPMinimumVersion: Sendable, Equatable {
    var major: Int
    var minor: Int
    var patch: Int
    var message: String
}

/// Per-provider ACP protocol capabilities and quirks shared across multiple providers.
struct ACPCapabilities: Sendable {
    /// Cursor's agent harness only exposes effort/fast selectors when the client opts into its
    /// parameterized picker. No provider opts in today: Grok Build 2.x runs that harness
    /// behind Grok's own ACP front, which lists each model's efforts in `_meta.reasoningEfforts`.
    var usesParameterizedModels = false
    /// Rejects non-JSON stdout noise and requires strict JSON-RPC response framing.
    var usesStrictJSONRPC = false
    /// Skipping automatic `authenticate` prevents unasked browser sign-in windows during probes.
    var suppressesAutoAuthenticate = false
    /// Resumes existing sessions via `session/resume` instead of `session/load`.
    var resumesViaSessionResume = false
    /// Uses `session/resume` when the agent advertises `sessionCapabilities.resume`,
    /// otherwise falls back to `session/load` when `loadSession` is advertised.
    var prefersSessionResume = false
    /// Model IDs are opaque exact strings (never strip `[...]` parameter suffixes).
    var usesExactModelIDs = false
    /// Supports ACP session modes (`modes` in session state and `mode` config options).
    var usesSessionModes = true
    /// Supports ACP `elicitation/create` form prompts.
    var supportsFormElicitation = false
    /// Maps form elicitation option values using human-readable titles.
    var elicitationUsesOptionTitles = false
    /// Image prompts go only to an agent whose `initialize` advertises `promptCapabilities.image`
    /// (Grok Build 1.0.92 and 2.x, MiniMax Code 0.8.2+, Command Code 1.74.0+); a build that does not fails the turn before it starts.
    var requiresAdvertisedImages = false
    /// Rejects `TurnInput.isFinalReport` before sending a prompt: the agent offers no way to keep a report turn tool-free.
    var rejectsFinalReport = false
    /// Explicit runtime/interaction mode table always applied via `session/set_mode` before the first prompt and on mode changes.
    var sessionModeMap: ACPSessionModeMap? = nil
    /// Auto-approves `allow_once` for `.auto` shell-command permission requests whose command passes `ShellReadOnlyApproval.allows`.
    var autoApprovesReadOnlyShell = false
    /// Emits per-turn `TokenSpend` from `session/prompt` result `usage` (`totalTokens`, `inputTokens`, `outputTokens`, `cachedReadTokens`).
    var reportsTurnUsage = false
    /// Emits `.usageLimit(resetsAt:)` before `.turnCompleted` when a prompt fails with `data.kind == "usage_limit"`.
    var emitsUsageLimitErrors = false
    /// Minimum CLI version required for ACP chats; older builds or unknown-subcommand failures report `message`.
    var minimumVersion: ACPMinimumVersion? = nil
    /// Localized sign-in hint shown when the agent answers `-32000` `Not authenticated`.
    var unauthenticatedMessage: String? = nil
    /// The `data.code` an agent answers `session/load` with for a session it no longer stores
    /// when its message does not say so: Grok Build sends `-32603 "Path not found."` with
    /// `FS_NOT_FOUND` (1.0.92). That resume throws `ACPSessionLostError`, so the chat starts over.
    var lostSessionErrorCode: String? = nil
    /// Localized key shown when an unsupported elicitation form is declined.
    var declinedFormElicitationMessage: String = "Kimi Code asked a question in a form Tivano cannot display. The request was declined."
}

extension ProviderKind {
    var acpCapabilities: ACPCapabilities {
        switch self {
        case .grok:
            ACPCapabilities(
                suppressesAutoAuthenticate: true,
                requiresAdvertisedImages: true,
                lostSessionErrorCode: "FS_NOT_FOUND"
            )
        case .dsh:
            ACPCapabilities(
                resumesViaSessionResume: true,
                usesExactModelIDs: true,
                usesSessionModes: false
            )
        case .antigravity:
            ACPCapabilities(
                resumesViaSessionResume: true,
                supportsFormElicitation: true,
                declinedFormElicitationMessage: "Antigravity asked a question in a form Tivano cannot display. The request was declined."
            )
        case .kimi:
            ACPCapabilities(
                supportsFormElicitation: true,
                declinedFormElicitationMessage: "Kimi Code asked a question in a form Tivano cannot display. The request was declined."
            )
        case .minimaxCode:
            ACPCapabilities(
                usesStrictJSONRPC: true,
                prefersSessionResume: true,
                usesExactModelIDs: true,
                supportsFormElicitation: true,
                elicitationUsesOptionTitles: true,
                requiresAdvertisedImages: true,
                rejectsFinalReport: true,
                declinedFormElicitationMessage: "MiniMax Code asked a question in a form Tivano cannot display. The request was declined."
            )
        case .commandcode:
            ACPCapabilities(
                prefersSessionResume: true,
                usesExactModelIDs: true,
                requiresAdvertisedImages: true,
                rejectsFinalReport: true,
                sessionModeMap: CommandCodeACP.modeMap,
                autoApprovesReadOnlyShell: true,
                reportsTurnUsage: true,
                emitsUsageLimitErrors: true,
                minimumVersion: CommandCodeACP.minimumVersion,
                unauthenticatedMessage: CommandCodeACP.unauthenticatedMessage
            )
        default:
            ACPCapabilities()
        }
    }
}
