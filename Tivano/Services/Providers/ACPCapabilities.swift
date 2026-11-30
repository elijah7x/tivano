import Foundation

/// Per-provider ACP protocol capabilities and quirks shared across multiple providers.
struct ACPCapabilities: Sendable {
    /// Cursor only exposes effort/fast selectors when the client opts into its parameterized picker.
    var usesParameterizedModels = false
    /// Rejects non-JSON stdout noise and requires strict JSON-RPC response framing.
    var usesStrictJSONRPC = false
    /// Skipping automatic `authenticate` prevents unasked browser sign-in windows during probes.
    var suppressesAutoAuthenticate = false
    /// Resumes existing sessions via `session/resume` instead of `session/load`.
    var resumesViaSessionResume = false
    /// Model IDs are opaque exact strings (never strip `[...]` parameter suffixes).
    var usesExactModelIDs = false
    /// Supports ACP session modes (`modes` in session state and `mode` config options).
    var usesSessionModes = true
    /// Supports ACP `elicitation/create` form prompts.
    var supportsFormElicitation = false
    /// Maps form elicitation option values using human-readable titles.
    var elicitationUsesOptionTitles = false
    /// Localized key shown when an unsupported elicitation form is declined.
    var declinedFormElicitationMessage: String = "Kimi Code asked a question in a form Tivano cannot display. The request was declined."
}

extension ProviderKind {
    var acpCapabilities: ACPCapabilities {
        switch self {
        case .cursor:
            ACPCapabilities(
                usesParameterizedModels: true,
                suppressesAutoAuthenticate: true
            )
        case .grok:
            ACPCapabilities(
                suppressesAutoAuthenticate: true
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
                usesExactModelIDs: true,
                supportsFormElicitation: true,
                elicitationUsesOptionTitles: true,
                declinedFormElicitationMessage: "MiniMax Code asked a question in a form Tivano cannot display. The request was declined."
            )
        default:
            ACPCapabilities()
        }
    }
}
