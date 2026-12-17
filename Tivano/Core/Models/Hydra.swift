import Foundation
import SwiftUI

// Hydra: one chat, many heads. With Hydra on, the chat's agent leads a team of helper
// agents ("heads") that it sends out on the parts of a big job, in parallel. Every head is
// Tivano-run, whatever the lead's provider: the lead asks for heads with the delegation
// block, each head is a thread of its own in the app with the model and effort from the
// pair the user set up, and its report goes back to the lead as the next message. The
// lead's own sub-agent tools (Claude's Agent, Codex's collab agents, Copilot's task) are
// switched off while it leads, so no head ever runs inside the provider instead. A pair
// may send the heads out on another provider than the lead's (a Claude lead over Gemini
// heads, say).

/// A purpose-tuned head configuration on a pair ("quick", "deep"): the lead routes a
/// delegation to it by name and that head runs on the profile's model and effort instead
/// of the pair's shared worker fields. A nil field inherits the pair's: no provider keeps
/// the head on the pair's heads provider, no model or effort takes the pair's own.
struct HydraHeadProfile: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    /// The name the lead writes in a delegation's `profile` field; free-form, so the
    /// name itself carries the purpose ("quick", "visual", "docs").
    var name: String
    var provider: ProviderKind?
    var model: String?
    var effort: String?

    init(name: String) {
        id = UUID()
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        name = container.value(.name, default: "")
        let rawProvider = try? container.decodeIfPresent(String.self, forKey: .provider)
        provider = container.value(.provider, default: nil)
        let decodedModel: String? = container.value(.model, default: nil)
        model = ProviderKind.migratedTivanoCodeModel(decodedModel, fromRawProvider: rawProvider, fillDefault: false)
        effort = container.value(.effort, default: nil)
    }

    /// The profile in words for the lead's brief: "deep (claude-opus-5 on Anthropic)".
    var briefLabel: String {
        let on = [model, provider?.displayName].compactMap { $0 }.joined(separator: " on ")
        return on.isEmpty ? name : "\(name) (\(on))"
    }

    /// The name as it appears in agent names ("Deep Work" gives "deep-work"), so a
    /// profile named in that form still matches whatever the spacing or case.
    var agentSlug: String {
        String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    }

    /// Whether a delegation's `profile` names this one: case-insensitive, and blind to
    /// the whitespace a name typed in Settings or written in a lead's JSON can carry. An
    /// agent slug ("deep-work" from a spawned agent's name) matches the same way.
    func matches(_ name: String) -> Bool {
        let wanted = name.trimmed
        return self.name.trimmed.caseInsensitiveCompare(wanted) == .orderedSame
            || agentSlug == wanted
    }
}

/// How aggressively a lead may fan out parallel sub-agents.
enum HydraConcurrencyTier: String, Codable, CaseIterable, Hashable, Sendable {
    case conservative
    case relaxed
    case unlimited

    var title: String {
        switch self {
        case .conservative: "Conservative"
        case .relaxed: "Relaxed"
        case .unlimited: "Unlimited"
        }
    }

    var rangeBadge: String {
        switch self {
        case .conservative: "1–4"
        case .relaxed: "4–8"
        case .unlimited: "Unlimited"
        }
    }

    var detail: String {
        switch self {
        case .conservative:
            "The lead keeps parallel sub-agents small (1–4) and picks only what the task needs."
        case .relaxed:
            "The lead uses fewer sub-agents for small tasks and runs 4–8 in parallel when work splits cleanly."
        case .unlimited:
            "The lead decides how many sub-agents to run from the task's independent parts, with no fixed cap."
        }
    }

    var maxConcurrentHeads: Int? {
        switch self {
        case .conservative: 4
        case .relaxed: 8
        case .unlimited: nil
        }
    }

    static func fromLegacyMaxHeads(_ count: Int?) -> HydraConcurrencyTier {
        guard let count else { return .unlimited }
        return count <= 4 ? .conservative : .relaxed
    }

    static func stricter(_ lhs: HydraConcurrencyTier, _ rhs: HydraConcurrencyTier) -> HydraConcurrencyTier {
        func rank(_ tier: HydraConcurrencyTier) -> Int {
            switch tier {
            case .conservative: 0
            case .relaxed: 1
            case .unlimited: 2
            }
        }
        return rank(lhs) <= rank(rhs) ? lhs : rhs
    }
}

/// A lead-and-heads pairing: which model runs the heads when a chat on this provider leads.
/// `orchestratorModel` nil means any model on the provider; a nil worker field means the
/// heads inherit the chat's own model or effort. `workerProvider` nil keeps the heads on
/// the lead's provider; set, they run there instead, on `workerModel` or that provider's
/// default model, with `workerEffort` from that provider's own efforts.
struct HydraPair: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var provider: ProviderKind
    var orchestratorModel: String?
    var orchestratorEffort: String?
    var workerProvider: ProviderKind?
    var workerModel: String?
    var workerEffort: String?
    /// DeepSeek Harness's agent mode a chat takes on entering the pair as its lead; nil is the standard one.
    var orchestratorDshMode: DshAgentMode?
    /// DeepSeek Harness's agent mode for heads on it; nil runs them in the standard mode.
    var workerDshMode: DshAgentMode?
    /// Concurrency tier for parallel heads on this pair; unlimited puts no pair-specific cap on them.
    var concurrencyTier: HydraConcurrencyTier = .unlimited
    /// The name the user gave the pair, shown wherever the pair is named in place of its models; nil or blank is none.
    var name: String?
    /// The purpose-tuned heads of the pair's advanced mode; empty, every head runs on the
    /// shared worker fields above, as before.
    var headProfiles: [HydraHeadProfile]
    /// What the pair's heads are good at, in the user's words ("fast, for mechanical
    /// edits", "front-end"). Hydra 2 puts it in the lead's policy; nil or blank is none.
    var headsNote: String?

    init(provider: ProviderKind) {
        id = UUID()
        self.provider = provider
        headProfiles = []
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case provider
        case orchestratorModel
        case orchestratorEffort
        case workerProvider
        case workerModel
        case workerEffort
        case orchestratorDshMode
        case workerDshMode
        case concurrencyTier
        case maxHeads
        case name
        case headProfiles
        case headsNote
    }

    private struct RawHeadProfileProvider: Decodable {
        var provider: String?

        private enum CodingKeys: String, CodingKey { case provider }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            provider = container.value(.provider, default: nil)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        let rawProvider = try? container.decodeIfPresent(String.self, forKey: .provider)
        let rawWorkerProvider = try? container.decodeIfPresent(String.self, forKey: .workerProvider)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        let decodedOrchestratorModel: String? = container.value(.orchestratorModel, default: nil)
        orchestratorModel = ProviderKind.migratedTivanoCodeModel(
            decodedOrchestratorModel,
            fromRawProvider: rawProvider,
            fillDefault: false
        )
        orchestratorEffort = container.value(.orchestratorEffort, default: nil)
        workerProvider = container.value(.workerProvider, default: nil)
        let effectiveRawWorkerProvider = rawWorkerProvider ?? rawProvider
        let decodedWorkerModel: String? = container.value(.workerModel, default: nil)
        workerModel = ProviderKind.migratedTivanoCodeModel(
            decodedWorkerModel,
            fromRawProvider: effectiveRawWorkerProvider,
            fillDefault: rawWorkerProvider != nil && rawWorkerProvider != rawProvider
        )
        workerEffort = container.value(.workerEffort, default: nil)
        orchestratorDshMode = container.value(.orchestratorDshMode, default: nil)
        workerDshMode = container.value(.workerDshMode, default: nil)
        name = container.value(.name, default: nil)
        if let decodedTier: HydraConcurrencyTier = container.value(.concurrencyTier, default: nil) {
            concurrencyTier = decodedTier
        } else {
            let legacyMaxHeads: Int? = container.value(.maxHeads, default: nil)
            concurrencyTier = HydraConcurrencyTier.fromLegacyMaxHeads(legacyMaxHeads)
        }
        var decodedProfiles: [HydraHeadProfile] = container.value(.headProfiles, default: [])
        let rawProfileProviders: [RawHeadProfileProvider] = container.value(.headProfiles, default: [])
        for index in decodedProfiles.indices {
            let rawProfileProvider = index < rawProfileProviders.count ? rawProfileProviders[index].provider : nil
            let effectiveRawProfileProvider = rawProfileProvider ?? effectiveRawWorkerProvider
            let shouldFillDefault = rawProfileProvider != nil
                && rawProfileProvider != effectiveRawWorkerProvider
                && rawProfileProvider.flatMap { ProviderKind.retiredTivanoCodeDefaults[$0] } != nil
            let currentModel = decodedProfiles[index].model
            if let currentModel, BYOKModelRef.parse(currentModel) != nil {
                continue
            }
            decodedProfiles[index].model = ProviderKind.migratedTivanoCodeModel(
                currentModel,
                fromRawProvider: effectiveRawProfileProvider,
                fillDefault: shouldFillDefault
            )
        }
        headProfiles = decodedProfiles
        headsNote = container.value(.headsNote, default: nil)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(orchestratorModel, forKey: .orchestratorModel)
        try container.encodeIfPresent(orchestratorEffort, forKey: .orchestratorEffort)
        try container.encodeIfPresent(workerProvider, forKey: .workerProvider)
        try container.encodeIfPresent(workerModel, forKey: .workerModel)
        try container.encodeIfPresent(workerEffort, forKey: .workerEffort)
        try container.encodeIfPresent(orchestratorDshMode, forKey: .orchestratorDshMode)
        try container.encodeIfPresent(workerDshMode, forKey: .workerDshMode)
        try container.encode(concurrencyTier, forKey: .concurrencyTier)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encode(headProfiles, forKey: .headProfiles)
        try container.encodeIfPresent(headsNote, forKey: .headsNote)
    }

    /// The provider the heads run on: the lead's, unless the pair sends them elsewhere.
    var headsProvider: ProviderKind { workerProvider ?? provider }

    /// Whether the heads run on another provider than the lead.
    var sendsHeadsElsewhere: Bool { workerProvider.map { $0 != provider } ?? false }

    /// The user's name for the pair, trimmed, or nil when there is none.
    var customName: String? {
        let trimmed = (name ?? "").trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The pair a project's new chats start on when the project names a pair that is in
    /// `available` (the pairs the model picker can offer now). In every other case the
    /// result is nil and the caller uses its own fallback.
    static func projectPair(_ id: UUID?, in available: [HydraPair]) -> HydraPair? {
        guard let id else { return nil }
        return available.first { $0.id == id }
    }
}

/// What a session launches with while Hydra is on: where the heads run and on what,
/// resolved from the pair, and how many may run at once.
struct HydraLaunch: Hashable, Sendable {
    /// The provider the heads run on: the lead's own, unless the pair sends them out on
    /// another one (see `HydraPair.workerProvider`).
    var headsProvider: ProviderKind
    /// The heads' model and provider in words, for the lead's brief, when they run on
    /// another provider than the lead: "Gemini 3.8 Flash on Antigravity".
    var headsLabel: String?
    /// The heads' provider's own model id for the heads, or nil to inherit the lead's model
    /// (on the lead's provider) or take the heads' provider's default (elsewhere).
    var workerModel: String?
    var workerEffort: String?
    /// The agent mode heads on DeepSeek Harness start in; nil is the standard one.
    var workerDshMode: DshAgentMode?
    /// The effective concurrency tier for this launch (stricter of pair and global setting).
    var concurrencyTier: HydraConcurrencyTier = .unlimited
    /// Runtime concurrency cap derived from `AppSettings.resolvedMaxConcurrentHeads(pairTier:)`;
    /// nil lets the lead decide the parallel count with no runtime cap.
    var maxHeads: Int?
    /// The pair's purpose-tuned heads (its advanced mode): a delegation naming one runs
    /// on that profile's model and effort. Empty, every head takes the worker fields.
    var headProfiles: [HydraHeadProfile] = []
    /// Whether Tivano-run heads get copies of the checkout of their own.
    var isolatesHeads = true
    /// The projects in the sidebar, the chat's own first: the lead may send a head to any
    /// of them by name, and its work lands there.
    var projects: [HydraProjectRef] = []
    /// The pair's note on what its heads are good at.
    var headsNote: String?
    /// Whether the heads run on exactly the lead's provider and model: no pair, or a
    /// pair that changes nothing. The lead then delegates only for parallel or
    /// context-isolating work.
    var headsMatchLead = true
    /// The delegation tilt, from Settings › Hydra.
    var tilt: HydraTilt = .active
    var isChimera = false
    var chimeraPresets: [String] = []
    /// The presets those numbered lines were written from, in Settings order: the lead's
    /// "preset" numbers resolve against this copy, not against Settings edited since.
    var chimeraPresetList: [ChimeraPreset] = []
    var chimeraDisabledRoles: [String] = []
    var chimeraAutoDispatch: Bool = false

    /// Whether one more head may go out with `running` already at work.
    /// `nil` (`HydraConcurrencyTier.unlimited`) places no artificial runtime cap.
    func hasRoom(running: Int) -> Bool {
        guard let maxHeads else { return true }
        return running < maxHeads
    }

    /// The profile a delegation asked for; nil when the name matches none, and the head
    /// then runs on the worker fields like any unrouted one.
    func profile(named name: String) -> HydraHeadProfile? {
        headProfiles.first { $0.matches(name) }
    }
}

/// How much a Tivano-run head gets for one turn, on any provider: a nudge when it only
/// reads, a word to wrap up, then a stop and one more turn for its report, so the lead
/// always hears back. The API sessions pace themselves with these from inside the turn;
/// every other provider gets the stop from the head's runtime.
enum HydraBudget {
    /// Tools without a change before the head is asked to act.
    static let pacingTools = 24
    /// The wrap-up and the hard stop are wide enough for a real piece of work: a head cut
    /// off in the middle of a refactor costs the lead more than a slow head does.
    static let wrapUpTools = 120
    static let maxTools = 160
    static let wrapUpSeconds: TimeInterval = 25 * 60
    static let maxSeconds: TimeInterval = 35 * 60
    /// What a stopped head gets to write its report in.
    static let reportSeconds: TimeInterval = 3 * 60

    static let pacingNote = "[Tivano] You have run \(pacingTools) tools without changing a file. If the task is research, reply with your findings now. Otherwise act on what you know: make the change, or reply with what blocks you."
    static let wrapUpNote = "[Tivano] Your budget is nearly spent. Finish now: complete the smallest correct version of the task, then reply with your report."
    /// What a v2 head's report must end with, appended to every budget note a v2 head
    /// gets, so a head cut short still reports in the format the lead reads.
    static let v2ReportTrailer = "End your report with exactly these three lines, each `none` when empty:\nDeviations: ...\nUnfinished: ...\nUncertain: ..."
    static let finalNote = "[Tivano] Your budget is spent and your tools are gone. Reply now with your report: what you changed, how far it got, and what is left."
}

/// A head's identity: its name, its colour and the dragon head that is its glyph.
struct HydraPersona: Hashable, Sendable {
    let name: String
    /// The asset with the head's own dragon: one of twenty-five, drawn as a template so
    /// it takes the head's colour.
    let asset: String
    /// The colour as 0xRRGGBB.
    let hex: UInt32

    init(_ name: String, _ asset: String, _ hex: UInt32) {
        self.name = name
        self.asset = asset
        self.hex = hex
    }

    var color: Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

}

/// The names heads are given, in the order they are sent out, each with a dragon head
/// of its own. Past twenty-five the roster starts over with a number after the name.
enum HydraRoster {
    static let personas: [HydraPersona] = [
        HydraPersona("Hank", "hydra-head-01", 0xFF8A3D),
        HydraPersona("Walter", "hydra-head-02", 0x3D8BFF),
        HydraPersona("Ada", "hydra-head-03", 0x34C46A),
        HydraPersona("Otto", "hydra-head-04", 0xA35BE0),
        HydraPersona("Nova", "hydra-head-05", 0xF25C9A),
        HydraPersona("Remy", "hydra-head-06", 0x2BB5B0),
        HydraPersona("Iris", "hydra-head-07", 0xE8B430),
        HydraPersona("Milo", "hydra-head-08", 0xE84F4F),
        HydraPersona("Juno", "hydra-head-09", 0x6A5CFF),
        HydraPersona("Ezra", "hydra-head-10", 0x4FD1A1),
        HydraPersona("Lena", "hydra-head-11", 0x2FB8E6),
        HydraPersona("Bo", "hydra-head-12", 0xB0784A),
        HydraPersona("Kai", "hydra-head-13", 0x8FD14F),
        HydraPersona("Vera", "hydra-head-14", 0xD946EF),
        HydraPersona("Finn", "hydra-head-15", 0xF97316),
        HydraPersona("Mira", "hydra-head-16", 0xC084FC),
        HydraPersona("Odin", "hydra-head-17", 0xB45309),
        HydraPersona("Suki", "hydra-head-18", 0xF472B6),
        HydraPersona("Rex", "hydra-head-19", 0x2563EB),
        HydraPersona("Zola", "hydra-head-20", 0x65A30D),
        HydraPersona("Pip", "hydra-head-21", 0x94A3B8),
        HydraPersona("Ivo", "hydra-head-22", 0x0D9488),
        HydraPersona("Lux", "hydra-head-23", 0xFACC15),
        HydraPersona("Tova", "hydra-head-24", 0x059669),
        HydraPersona("Gus", "hydra-head-25", 0x7DD3FC),
    ]

    static func persona(at index: Int) -> HydraPersona {
        let count = personas.count
        let base = personas[((index % count) + count) % count]
        let round = max(0, index) / count
        guard round > 0 else { return base }
        return HydraPersona("\(base.name) \(round + 1)", base.asset, base.hex)
    }

    /// The roster index for an announced head name, case-insensitive, without any
    /// round suffix ("otto", "Otto 2"). Nil when the name is not on the roster (a
    /// lead inventing names says "Ives", say, which is nobody: the nearest roster
    /// name is "Ivo"). Only exact roster names are authoritative; anything else
    /// falls back to the next sequential head so an announcement never renames a
    /// stranger into the team.
    static func index(named name: String) -> Int? {
        var bare = name.trimmed
        // A trailing round number ("Otto 2") is the display suffix, not the name.
        if let space = bare.lastIndex(of: " "), Int(bare[bare.index(after: space)...]) != nil {
            bare = String(bare[..<space]).trimmed
        }
        return personas.firstIndex { $0.name.compare(bare, options: .caseInsensitive) == .orderedSame }
    }

    /// The roster persona for an announced head name, its round kept: "Nova 3" is the
    /// third Nova, "otto" the first Otto. Nil when the name is not on the roster.
    static func persona(named name: String) -> HydraPersona? {
        guard let index = index(named: name) else { return nil }
        let bare = name.trimmed
        if let space = bare.lastIndex(of: " "),
           let round = Int(bare[bare.index(after: space)...]), round > 1 {
            return persona(at: index + (round - 1) * personas.count)
        }
        return persona(at: index)
    }
}

/// A head thread's place in its lead's team: who it is, what it was sent to do, how it
/// runs and how far it has got.
struct HydraHeadInfo: Codable, Hashable, Sendable {
    /// Tivano-run heads are sessions of their own that Tivano starts and reports
    /// back for. Native heads ran inside the lead's own provider session; no lead spawns
    /// them any more, and the case stays so older records still decode.
    enum Kind: String, Codable, Sendable {
        case native
        case tivano
    }

    /// Delegated by the lead. Queued and sent origins are kept for records from older
    /// versions, which let the user route messages directly to heads.
    enum Origin: String, Codable, Sendable {
        case delegated
        case queued
        case sent
    }

    enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case stopped

        var isFinished: Bool { self != .running }
    }

    enum StopReason: String, Codable, Hashable, Sendable {
        case stalled
        case budget
    }

    /// The head's place in the roster: its name, colour and shape.
    var index: Int
    var task: String
    var kind: Kind
    var origin: Origin
    var status: Status = .running
    var stopReason: StopReason?
    /// The head's report, once it has one: the provider's summary for a native head, the
    /// final reply for a Tivano-run one.
    var summary: String? {
        didSet { if summary != nil { unresolvedSummaryRef = nil } }
    }
    /// Only populated until a referenced report resolves. Never infer a ref from a thread ID.
    var unresolvedSummaryRef: String?
    /// The provider's one-line progress note, or the last tool the head used.
    var activity: String?
    var toolCalls = 0
    var tokens = 0
    var startedAt = Date.now
    var finishedAt: Date?
    /// When the task was put in the queue that holds work for a head which cannot start
    /// yet, before anyone dispatched it. Nil for native heads and older records.
    var queuedAt: Date?
    /// When the head's brief was handed to its session, before its first turn ran. Kept
    /// apart from `queuedAt` so the time a task spent waiting for a slot is not counted as
    /// work, and apart from `startedAt`, which a native head gets from its provider's
    /// events. Nil for a native head, whose timing is its provider's to report.
    var executionStartedAt: Date?
    /// When that turn finished, however it ended. Nil while the head is at work, and for a
    /// native head.
    var executionFinishedAt: Date?
    /// When the head's work started going into the lead's checkout: after the patch was
    /// prepared and after any wait behind another head's landing, so it measures the write
    /// itself and not the queue. Nil when nothing was ever applied.
    var landingStartedAt: Date?
    /// When that ended, cleanly, in conflict markers or as a kept patch. Nil until it has,
    /// and for a landing that never began.
    var landingFinishedAt: Date?
    /// The provider's id for a native head: Claude's spawning tool call, Codex's child
    /// thread, Copilot's agent id.
    var nativeID: String?
    /// Claude's task id, which is what stops a running head.
    var nativeTaskID: String?
    /// The tool row in the lead's timeline that stands for this head.
    var toolUseID: String?
    /// The delegation a Tivano-run head belongs to: its report waits for the others.
    var batchID: UUID?
    /// The head profile the delegation routed this head to, when the pair has profiles:
    /// shown with the head and consulted again if the head is steered on.
    var profile: String?
    /// Whether Tivano can stop this head where it runs.
    var canStop = true
    /// A native head whose spawning tool call returned at once: only the provider's own
    /// word ends it, never the tool result.
    var isBackground = true
    /// Set on a Tivano-run head with a copy of the checkout of its own: the tree the copy
    /// started from, which its work is measured against when it lands. Moves on with
    /// every landing, so a head steered on afterwards lands only what is new.
    var baseTree: String?
    /// The landing checkout, kept after the head's temporary copy is released. Nil on
    /// older records, which keep the previous project and lead checkout rules.
    var targetCheckout: String?
    var filesBase: String?
    var isNonGitCheckout: Bool?
    var backupPath: String?
    var backupOwnedPaths: [String]?
    var backedUpFiles: [String]?
    var newFiles: [String]?
    var notBackedUpFiles: [String]?
    /// Kept until an explicit route succeeds, so a failed or stopped route cannot
    /// resume in the lead's project after its runtime is reloaded.
    var pendingProjectReference: String?
    /// Where the head's work went the last time it reported.
    var landing: HydraLanding?
    /// The three lines its last report ended with; nil on older heads.
    var reportNotes: HydraReportNotes?
    /// Hydra 2: the job in the lead's `hydraJobs` this head belongs to.
    var jobID: UUID?
    /// Chimera preset identity that spawned this head, checked before continuations.
    var chimeraPresetID: UUID? = nil

    /// Explicit provenance for heads created by this version. Older/imported heads
    /// decode false; persona names or prompt text never establish ownership.
    var tracksProviderHistory = false
    var ownedCodexSessionID: String?
    var ownedCodexWorkingDirectory: String?
    /// An archive was dispatched; reconcile before resume even if its reply was lost.
    var codexHistoryArchived = false
    var providerHistoryIssue: String?

    var persona: HydraPersona { HydraRoster.persona(at: index) }
    /// The name the panel shows.
    var displayName: String { persona.name }
    var isFinished: Bool { status.isFinished }
    /// Whether the head works in a copy of the checkout that Tivano made for it.
    var hasOwnCopy: Bool { baseTree != nil }

    init(index: Int, task: String, kind: Kind, origin: Origin) {
        self.index = index
        self.task = task
        self.kind = kind
        self.origin = origin
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = container.value(.index, default: 0)
        task = container.value(.task, default: "")
        kind = container.value(.kind, default: .tivano)
        origin = container.value(.origin, default: .delegated)
        // A status that cannot be read (a record from a newer build, say) reads as
        // stopped, never as completed: a lead told a head is done when nobody knows what
        // became of it would answer the user for a team that never came back.
        status = container.value(.status, default: .stopped)
        stopReason = container.value(.stopReason, default: nil)
        let inline: String? = container.value(.summary, default: nil)
        summary = inline
        unresolvedSummaryRef = inline == nil ? container.value(.summaryRef, default: nil) : nil
        activity = container.value(.activity, default: nil)
        toolCalls = container.value(.toolCalls, default: 0)
        tokens = container.value(.tokens, default: 0)
        startedAt = container.value(.startedAt, default: .now)
        finishedAt = container.value(.finishedAt, default: nil)
        // A head from a build before these existed has none of them, and reads as one
        // whose timing nobody recorded rather than one that has not begun.
        queuedAt = container.value(.queuedAt, default: nil)
        executionStartedAt = container.value(.executionStartedAt, default: nil)
        executionFinishedAt = container.value(.executionFinishedAt, default: nil)
        landingStartedAt = container.value(.landingStartedAt, default: nil)
        landingFinishedAt = container.value(.landingFinishedAt, default: nil)
        nativeID = container.value(.nativeID, default: nil)
        nativeTaskID = container.value(.nativeTaskID, default: nil)
        toolUseID = container.value(.toolUseID, default: nil)
        batchID = container.value(.batchID, default: nil)
        profile = container.value(.profile, default: nil)
        // Tivano owns a Tivano-run head's turn, so it can always stop one; only a
        // native head depends on the provider having said so.
        canStop = container.value(.canStop, default: kind == .tivano)
        isBackground = container.value(.isBackground, default: true)
        baseTree = container.value(.baseTree, default: nil)
        // Missing on a library saved before explicit checkouts: nil keeps the old rules.
        targetCheckout = container.value(.targetCheckout, default: nil)
        filesBase = container.value(.filesBase, default: nil)
        isNonGitCheckout = container.value(.isNonGitCheckout, default: nil)
        backupPath = container.value(.backupPath, default: nil)
        backupOwnedPaths = container.value(.backupOwnedPaths, default: nil)
        backedUpFiles = container.value(.backedUpFiles, default: nil)
        newFiles = container.value(.newFiles, default: nil)
        notBackedUpFiles = container.value(.notBackedUpFiles, default: nil)
        pendingProjectReference = container.value(.pendingProjectReference, default: nil)
        landing = container.value(.landing, default: nil)
        reportNotes = container.value(.reportNotes, default: nil)
        jobID = container.value(.jobID, default: nil)
        chimeraPresetID = container.value(.chimeraPresetID, default: nil)
        tracksProviderHistory = container.value(.tracksProviderHistory, default: false)
        ownedCodexSessionID = container.value(.ownedCodexSessionID, default: nil)
        ownedCodexWorkingDirectory = container.value(.ownedCodexWorkingDirectory, default: nil)
        codexHistoryArchived = container.value(.codexHistoryArchived, default: false)
        providerHistoryIssue = container.value(.providerHistoryIssue, default: nil)
    }

    private enum CodingKeys: String, CodingKey {
        case index, task, kind, origin
        case status, stopReason, summary, summaryRef, activity
        case toolCalls, tokens, startedAt, finishedAt
        case queuedAt, executionStartedAt, executionFinishedAt, landingStartedAt
        case landingFinishedAt, nativeID, nativeTaskID, toolUseID
        case batchID, profile, canStop, isBackground
        case baseTree, targetCheckout, filesBase, isNonGitCheckout
        case backupPath, backupOwnedPaths, backedUpFiles, newFiles
        case notBackedUpFiles, pendingProjectReference, landing, reportNotes
        case jobID, chimeraPresetID, tracksProviderHistory, ownedCodexSessionID, ownedCodexWorkingDirectory
        case codexHistoryArchived, providerHistoryIssue
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(task, forKey: .task)
        try container.encode(kind, forKey: .kind)
        try container.encode(origin, forKey: .origin)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(stopReason, forKey: .stopReason)
        try container.encodeIfPresent(summary, forKey: .summary)
        if summary == nil { try container.encodeIfPresent(unresolvedSummaryRef, forKey: .summaryRef) }
        try container.encodeIfPresent(activity, forKey: .activity)
        try container.encode(toolCalls, forKey: .toolCalls)
        try container.encode(tokens, forKey: .tokens)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encodeIfPresent(finishedAt, forKey: .finishedAt)
        try container.encodeIfPresent(queuedAt, forKey: .queuedAt)
        try container.encodeIfPresent(executionStartedAt, forKey: .executionStartedAt)
        try container.encodeIfPresent(executionFinishedAt, forKey: .executionFinishedAt)
        try container.encodeIfPresent(landingStartedAt, forKey: .landingStartedAt)
        try container.encodeIfPresent(landingFinishedAt, forKey: .landingFinishedAt)
        try container.encodeIfPresent(nativeID, forKey: .nativeID)
        try container.encodeIfPresent(nativeTaskID, forKey: .nativeTaskID)
        try container.encodeIfPresent(toolUseID, forKey: .toolUseID)
        try container.encodeIfPresent(batchID, forKey: .batchID)
        try container.encodeIfPresent(profile, forKey: .profile)
        try container.encode(canStop, forKey: .canStop)
        try container.encode(isBackground, forKey: .isBackground)
        try container.encodeIfPresent(baseTree, forKey: .baseTree)
        try container.encodeIfPresent(targetCheckout, forKey: .targetCheckout)
        try container.encodeIfPresent(filesBase, forKey: .filesBase)
        try container.encodeIfPresent(isNonGitCheckout, forKey: .isNonGitCheckout)
        try container.encodeIfPresent(backupPath, forKey: .backupPath)
        try container.encodeIfPresent(backupOwnedPaths, forKey: .backupOwnedPaths)
        try container.encodeIfPresent(backedUpFiles, forKey: .backedUpFiles)
        try container.encodeIfPresent(newFiles, forKey: .newFiles)
        try container.encodeIfPresent(notBackedUpFiles, forKey: .notBackedUpFiles)
        try container.encodeIfPresent(pendingProjectReference, forKey: .pendingProjectReference)
        try container.encodeIfPresent(landing, forKey: .landing)
        try container.encodeIfPresent(reportNotes, forKey: .reportNotes)
        try container.encodeIfPresent(jobID, forKey: .jobID)
        try container.encodeIfPresent(chimeraPresetID, forKey: .chimeraPresetID)
        try container.encode(tracksProviderHistory, forKey: .tracksProviderHistory)
        try container.encodeIfPresent(ownedCodexSessionID, forKey: .ownedCodexSessionID)
        try container.encodeIfPresent(ownedCodexWorkingDirectory, forKey: .ownedCodexWorkingDirectory)
        try container.encode(codexHistoryArchived, forKey: .codexHistoryArchived)
        try container.encodeIfPresent(providerHistoryIssue, forKey: .providerHistoryIssue)
    }
}

/// Where a head named in a lead's prose leads: its own chat, and what it was sent to do,
/// so the name in the text can be hovered and opened. Keyed by persona name in the
/// timeline's environment.
struct HydraMentionTarget: Hashable, Sendable {
    var threadID: UUID
    var task: String
    var status: HydraHeadInfo.Status
    /// The link a mention carries; the timeline opens it as the head's chat.
    static let scheme = "tivano-head"
    var url: URL { URL(string: "\(Self.scheme)://\(threadID.uuidString)") ?? URL(fileURLWithPath: "/") }
    /// The head a mention link points at, or nil for any other URL.
    static func threadID(in url: URL) -> UUID? {
        guard url.scheme == scheme, let host = url.host() else { return nil }
        return UUID(uuidString: host)
    }
}

/// Where a Tivano-run head's work went when it reported: into the lead's checkout, into
/// it with conflicts left to settle, or into a patch file when it would not apply.
struct HydraLanding: Codable, Hashable, Sendable {
    struct File: Codable, Hashable, Sendable {
        var path: String
        var additions: Int
        var deletions: Int
    }

    /// The files the head changed, with what the change amounted to.
    var files: [File] = []
    /// Files the three-way merge left conflict markers in.
    var conflicts: [String] = []
    /// Build-output diff sections left out before the patch was parsed.
    var droppedBuildOutputFiles = 0
    /// Where the patch went when none of it could be applied.
    var patchPath: String?
    var error: String?

    /// The head changed nothing.
    var isEmpty: Bool { files.isEmpty && patchPath == nil && error == nil }
    /// The work is in the checkout, conflict markers or not.
    var landed: Bool { !files.isEmpty && patchPath == nil && error == nil }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        files = container.value(.files, default: [])
        conflicts = container.value(.conflicts, default: [])
        droppedBuildOutputFiles = container.value(.droppedBuildOutputFiles, default: 0)
        patchPath = container.value(.patchPath, default: nil)
        error = container.value(.error, default: nil)
    }

    init() {}
}

/// A head the lead asked for through the delegation block.
/// `name` is the head's announced name when the lead gave one: it is
/// authoritative, so the spawned head carries exactly that roster name instead of the
/// next sequential one. Nil means the lead did not name it and the roster order decides.
struct HydraDelegation: Hashable, Sendable {
    var role: String? = nil
    var preset: Int? = nil
    var task: String
    var prompt: String
    var name: String?
    /// The project the head works in when the lead named one ("project": a sidebar
    /// project's name, or an absolute path). A worktree of a repository already in the
    /// sidebar reuses that project and keeps the named checkout; only a new repository
    /// is added. Nil keeps the head in the chat's own project.
    var project: String?
    /// The head profile the lead routed the task to (`"profile"` in the block); nil runs
    /// the head on the pair's shared worker model and effort.
    var profile: String?
    /// Hydra 2: the paths this head owns (`"files"`). Two entries of one block may not
    /// share a path.
    var files: [String] = []
    /// Whether the entry carried `"files"` at all: an empty list is a read-only head,
    /// a missing one is a mistake the lead is told about.
    var filesGiven = false
    /// Hydra 2: the name of a finished head of this lead's job to send back to its part
    /// in its own session (`"continue"`), instead of a new head.
    var continueHead: String?
}

/// A project the lead may send heads to: its name in the sidebar and its folder.
struct HydraProjectRef: Hashable, Sendable {
    var name: String
    var path: String
}

/// What a head sends back to its lead.
struct HydraReport: Hashable, Sendable {
    var headIndex: Int
    var task: String
    var origin: HydraHeadInfo.Origin
    var status: HydraHeadInfo.Status
    var stopReason: HydraHeadInfo.StopReason?
    var text: String
    /// Where a Tivano-run head's work went; nil for a head that changed nothing or has
    /// no copy of its own.
    var landing: HydraLanding?
    /// The head's own copy of the checkout, for work that did not land.
    var copyPath: String?
    var elapsed: TimeInterval?
    var toolCalls = 0
    /// The head's provider, as the user knows it.
    var provider: String?
    /// The head failed with an error before a tool ran or a word was said: its provider's
    /// environment (install, sign-in, configuration, MCP servers) is at fault, not its task.
    var startupFailure = false
    /// Hydra 2: the three lines the head's report ended with, when it wrote them.
    var notes: HydraReportNotes?
    /// Whether the head was asked to end its report with the three Hydra 2 notes.
    var expectsNotes = false
    /// Whether this head was dispatched as read-only (`"files": []`), sharing the checkout without making edits.
    var readOnly = false
    /// Whether a writable head working in place actually modified files on disk.
    var changedInPlace = false
    /// Snapshot of the reporting head's provider raw value, model id, and thread id
    /// so persisted report messages keep accurate provenance after archive or roster reuse.
    var headProviderID: String? = nil
    var headModelID: String? = nil
    var headThreadID: UUID? = nil
}

extension HydraReport {
    /// A head that failed or was stopped and provably changed nothing: nothing landed from
    /// its own copy, it was read-only, or it failed before a tool ran. A writable head
    /// working in place may have left edits in the checkout whatever its status, so it
    /// never counts as having done nothing.
    var producedNothing: Bool {
        (status == .failed || status == .stopped) && landing == nil && (copyPath != nil || readOnly || startupFailure)
    }
}

/// The per-request budgets behind a lead's delegation blocks: how many rounds of heads
/// have gone out for the user's current request, how many failed rounds have been
/// refunded, how many consecutive rounds finished without file changes or lead progress,
/// and how many times the lead has been told in a turn of its own that a block sent no
/// heads out. A turn the user actually sent resets the budgets even while a job is open;
/// automatic turns (head reports, reviews, refusals, auto-continuations, background
/// wakes) continue the same request while a job is open and do not.
struct HydraDelegationBudget {
    /// Rounds of heads gone out for the current request.
    private(set) var rounds = 0
    /// Refusals given a turn of their own in the current request.
    private(set) var refusals = 0
    /// Bumped on every reset, so a batch sent for an earlier request cannot refund the
    /// new one.
    private(set) var generation = 0
    /// Failed rounds already refunded for the current request.
    private(set) var refunds = 0
    /// Consecutive non-refunded rounds that finished without file changes and without
    /// intervening lead edits or builds.
    private(set) var idleRounds = 0
    /// A dropped block's notice, waiting to ride on the front of the lead's next turn:
    /// past `maxRefusals` no turn of its own is spent on a refusal, and a turn that
    /// ended before its block's heads went out spent none to begin with, but the lead
    /// still hears that its heads never went out. A drop is never quieter than a refusal.
    private(set) var dropNotice: String?

    /// Whether consecutive idle rounds have closed delegation for this request.
    var stalledByIdleRounds: Bool { idleRounds >= Self.maxIdleRounds }

    /// How many rounds of heads remain for this request; 0 once closed by idle rounds.
    var remainingRounds: Int { stalledByIdleRounds ? 0 : max(0, HydraPrompts.maxDelegationRounds - rounds) }

    /// Whether one more idle round without lead progress will close delegation.
    var nearIdleStall: Bool { !stalledByIdleRounds && idleRounds >= Self.maxIdleRounds - 1 }

    /// Whether another round of heads may still go out for this request.
    var canDelegate: Bool { rounds < HydraPrompts.maxDelegationRounds && !stalledByIdleRounds }

    /// What a new turn does to the budget: `userAuthored` is true for any turn whose
    /// words the user actually sent (even while a Hydra job is open) and for non-head
    /// turns when no job is open; automatic turns while a job is open leave the budget
    /// intact. Resets bump `generation` so a batch from an earlier request cannot refund
    /// the new one. The drop notice is not a turn start's to clear: `takeDropNotice`
    /// spends it when it actually reaches the lead.
    mutating func beginTurn(userAuthored: Bool) {
        guard userAuthored else { return }
        rounds = 0
        refusals = 0
        refunds = 0
        idleRounds = 0
        generation &+= 1
    }

    /// A round of heads went out. Returns the budget generation that was charged so the
    /// batch can only refund this request if every head comes back with nothing.
    @discardableResult
    mutating func chargeRound() -> Int {
        rounds += 1
        return generation
    }

    /// Gives back one charged round when every head in that batch came back with nothing.
    /// Refuses stale batches from an earlier budget generation and caps refunds per request.
    mutating func refundRound(generation charged: Int) -> Bool {
        guard charged == generation, rounds > 0, refunds < Self.maxRefundedRounds else { return false }
        rounds -= 1
        refunds += 1
        return true
    }

    /// Cancels a round charge when a batch dispatched zero heads, without consuming a refund slot.
    @discardableResult
    mutating func cancelCharge(generation charged: Int) -> Bool {
        guard charged == generation, rounds > 0 else { return false }
        rounds -= 1
        return true
    }

    /// Records whether a settled round produced file changes, resetting or advancing the
    /// consecutive idle-round counter for the matching budget generation.
    mutating func recordRoundOutcome(generation charged: Int, progressed: Bool) {
        guard charged == generation else { return }
        if progressed {
            idleRounds = 0
        } else {
            idleRounds += 1
        }
    }

    /// Resets the consecutive idle-round counter when the lead edits files or runs builds.
    mutating func recordLeadProgress() {
        idleRounds = 0
    }

    /// A block sent no heads out. Returns whether the refusal gets a turn of its own;
    /// past the cap the notice waits for the lead's next turn instead, so a reply that
    /// still ends in a block ends as a plain reply, but never in silence.
    mutating func refuse(_ message: String) -> Bool {
        guard refusals < Self.maxRefusals else {
            noteDropped(message)
            return false
        }
        refusals += 1
        return true
    }

    /// A block dropped without a refusal of its own: the lead hears it on its next
    /// turn all the same.
    mutating func noteDropped(_ message: String) {
        dropNotice = HydraPrompts.droppedBlockNotice(message)
    }

    /// The notice waiting for the lead, spent: it rides on the front of one turn, once.
    mutating func takeDropNotice() -> String? {
        defer { dropNotice = nil }
        return dropNotice
    }

    /// How many times one request may tell the lead that its block was unreadable or held
    /// back, each in a turn of its own. Enough for a lead to fix a malformed block and to
    /// hear once that its rounds are spent; past it a reply that still ends in a block is
    /// treated as a plain reply, so no chat ever loops turn after turn on the same refusal.
    static let maxRefusals = 3

    /// A round in which every head failed gives its round back, at most this many times
    /// per request, so a provider that stays down cannot keep a lead sending heads
    /// forever (hard ceiling `maxDelegationRounds + maxRefundedRounds`).
    static let maxRefundedRounds = 4

    /// Consecutive non-refunded rounds without file changes (and without intervening
    /// lead edits or builds) before delegation closes early for this request.
    static let maxIdleRounds = 3

    /// Warn the lead to plan its wrap-up once this many rounds (or fewer) remain.
    static let lowRemainingWarningThreshold = 2
}

/// The words Hydra puts in front of the lead and the heads, per provider.
enum HydraPrompts {
    /// Whether a `chimera` fence opens a delegation block too. Set from Settings on the main
    /// thread: with Chimera off for the app, such a fence stays ordinary reply text.
    nonisolated(unsafe) static var acceptsChimeraFence = false

    /// Where a Tivano-run head works: a copy of the checkout made for it, or the checkout
    /// itself when the project cannot be copied (no git, no commits yet) or the user
    /// prefers it so.
    enum Workplace {
        case ownCopy(path: String)
        case shared(path: String, filesBase: String? = nil, isNonGit: Bool = false)
    }

    static let sharedFolderRule = "This folder is not a Git repository, so you change files in place. Tivano backed up the files you own before you started and shows the lead their diff. Change only the files you own. If you need to change any other file, stop before changing it and report under Unfinished which file, what change and why; the lead decides whether to send you back to do it."

    /// What a head is told about the checkout it works in and what it may do to it. The
    /// shared case is a head's lot when its project cannot be copied or the user turned
    /// the copies off.
    static func workplaceRules(_ workplace: Workplace) -> String {
        switch workplace {
        case .ownCopy(let path):
            """
            You have your own copy of the project at \(path): a git worktree Tivano made for you from the project's checkout as it was when you were sent out, uncommitted work included. Work in it directly, on the files as they are; your tools already run there. When you report, Tivano carries your changes into that checkout itself. So never commit, branch, stash, push, check out, reset, restore or clean anything, and never make or remove worktrees, whatever the project's own guidelines say about agents and worktrees: this copy already is yours. Do not use git to check your work either.
            Never build, test or verify anything in your copy: the lead runs every check itself, in its own checkout. Anything under the project folder that git does not ignore lands in the lead's checkout, so leave no build output there.
            """
        case .shared(let path, let filesBase, let isNonGit):
            """
            \(filesBase.map { "Paths in your file list and the team split are relative to \($0); you work in \(path)." } ?? "")
            \(isNonGit ? sharedFolderRule : "")
            You work in the lead's checkout at \(path), alongside the lead and the other heads, who are changing other files at the same time. Changes you did not make are expected there: leave every one of them alone, never stash, check out, reset, restore or clean anything, and never move work into a branch or worktree, whatever the project's own guidelines say about agents and worktrees. Do not use git status or git diff to check your work: they show everyone's changes, and the lead does the verifying.
            """
        }
    }

    /// How the lead tells the user what the heads did: one short human sentence per
    /// head, head's name first, everyday words for what changed for the user, file
    /// details on one short second line only, no audit-speak, no icons.
    static let reportStyleRule = "For each head, give one plain sentence starting with its name and describing the user-visible result; add the file details only when useful, and keep the whole account bounded to a line or two per head. Omit repeated summaries, audit jargon and decorative symbols. Say plainly what you still need from the user and what you settled or fixed yourself. \"Head\" is this prompt's jargon, not the user's: refer to a head by its name, or in another language by that language's ordinary word for a sub-agent (子代理 in Chinese), never a literal translation of \"head\"."

    /// Compact variant of `reportStyleRule`: synthesizes the combined outcome first instead
    /// of listing each head separately, naming a head only when flagging a problem.
    static let compactReportStyleRule = "Synthesize the combined outcome first in 1–4 short sentences or 3–5 tight bullets instead of writing a separate sentence or section for each head; name a head only when flagging its failure, blocker, conflict, or unresolved risk. Finish any local file reads, edits, or checks before writing your summary so you do not post a long interim update before tools followed by a short status fragment. Keep file paths to one compact line only when useful, omit repeated summaries, audit jargon and decorative symbols, and say plainly what you still need from the user and what you settled or fixed yourself. \"Head\" is this prompt's jargon, not the user's: refer to a head by its name, or in another language by that language's ordinary word for a sub-agent (子代理 in Chinese), never a literal translation of \"head\"."

    // MARK: - Tivano-run heads

    /// How many rounds of heads a lead may send out for one request of the user's: large
    /// multi-stage jobs need room for scouts, parallel workers, rework rounds, and staged
    /// integration while still keeping a hard ceiling (alongside consecutive idle-round
    /// stall detection) so no request chains heads without end.
    static let maxDelegationRounds = 20

    /// A round whose every head came back with nothing does not count against the request.
    static func refundsRound(_ reports: [HydraReport]) -> Bool {
        !reports.isEmpty && reports.allSatisfy(\.producedNothing)
    }

    /// Whether a settled round produced concrete file changes (either landed from a copy
    /// or verified on disk for a writable head working in place).
    static func roundProgressed(_ reports: [HydraReport]) -> Bool {
        reports.contains { report in
            if let landing = report.landing, landing.landed { return true }
            return report.status == .completed && report.copyPath == nil && !report.readOnly && report.changedInPlace
        }
    }

    /// The current request's heads and any still running, in one line, with earlier
    /// finished heads counted separately so the lead knows they cannot be sent back.
    static func teamStatus(_ heads: [HydraHeadInfo], currentJobID: UUID?, now: Date = .now) -> String? {
        guard !heads.isEmpty else { return nil }
        let current = heads.filter { ($0.jobID == currentJobID && currentJobID != nil) || $0.status == .running }
        let earlierCount = heads.count - current.count
        guard !current.isEmpty else {
            return "No heads on this request yet; \(earlierCount == 1 ? "1 head" : "\(earlierCount) heads") finished on earlier requests and cannot be sent back: send a new head for their part."
        }
        let parts = current.map { info -> String in
            let name = info.persona.name
            switch info.status {
            case .running:
                let minutes = Int(now.timeIntervalSince(info.startedAt) / 60)
                return "\(name) (working\(minutes > 0 ? " for \(minutes)m" : ""))"
            case .completed:
                if let landing = info.landing {
                    if landing.isEmpty { return "\(name) (done, changed nothing)" }
                    if landing.landed { return "\(name) (done, landed \(landing.files.count == 1 ? "1 file" : "\(landing.files.count) files"))" }
                    return "\(name) (done, patch kept)"
                }
                return "\(name) (done)"
            case .failed: return "\(name) (failed)"
            case .stopped: return "\(name) (stopped)"
            }
        }
        let earlier = earlierCount > 0 ? " \(earlierCount) more finished on earlier requests; they cannot be sent back." : ""
        return "Your heads on this request: " + parts.joined(separator: ", ") + "." + earlier
    }

    /// The policy for a lead whose session keeps it in its system prompt: the API
    /// providers, and Claude, Codex and Copilot, which define it at launch.
    static func fallbackPolicy(_ launch: HydraLaunch) -> String {
        return v2Policy(launch)
    }

    /// In front of the user's own message: the team so far, when there is one.
    static func fallbackTurnNote(team: String?, merge: String? = nil) -> String {
        let parts = [team, merge].compactMap { $0 }
        guard !parts.isEmpty else { return "" }
        return "[Hydra] " + parts.joined(separator: " ") + "\n\n---\n\n"
    }

    /// What the lead hears when its delegation block is refused: the request has hit its
    /// round cap or stalled without file changes, and the rest is the lead's own.
    static func heldBackMessage(count: Int, stalledByIdleRounds: Bool = false) -> String {
        let reason = stalledByIdleRounds
            ? "None of the heads you asked for went out: the last \(HydraDelegationBudget.maxIdleRounds) rounds of heads produced no file changes. Do the rest yourself now, without git status or git diff on the heads' work, and answer the user."
            : "None of the heads you asked for went out: this request has had all \(maxDelegationRounds) of its rounds of heads already. Do the rest yourself now, without git status or git diff on the heads' work, and answer the user."
        return """
        Hydra held back \(count == 1 ? "a head" : "\(count) heads").
        \(reason)
        """
    }

    /// What the lead hears when its reply ended before the block's heads could go out:
    /// the block was dropped, and none of that work was delegated.
    static func interruptedBlockMessage(stopped: Bool) -> String {
        """
        No heads went out.
        Your reply's delegation block was dropped: the turn \(stopped ? "was stopped" : "failed") before the heads could go out, and none of that work was delegated. Do it yourself, or send the block again.
        """
    }

    /// A dropped block's message, riding on the front of the lead's next turn: past the
    /// refusal cap no turn of its own is spent on it, but the lead still hears that its
    /// heads never went out. Opens with [Hydra], which the policy tells the lead is
    /// Tivano speaking, not the user.
    static func droppedBlockNotice(_ message: String) -> String {
        "[Hydra] " + message + "\n\n---\n\n"
    }

    private static func isLineStart(_ index: String.Index, in text: String) -> Bool {
        index == text.startIndex || text[text.index(before: index)].isNewline
    }

    /// Whether `line` (without its trailing newline) is a bare closing fence: optional
    /// horizontal whitespace, three or more backticks, and optional horizontal whitespace.
    private static func isBareClosingFenceLine(_ line: Substring) -> Bool {
        var cursor = line.startIndex
        while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
            cursor = line.index(after: cursor)
        }
        var backticks = 0
        while cursor < line.endIndex, line[cursor] == "`" {
            backticks += 1
            cursor = line.index(after: cursor)
        }
        guard backticks >= 3 else { return false }
        while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
            cursor = line.index(after: cursor)
        }
        return cursor == line.endIndex
    }

    /// Whether `line` opens a CommonMark non-delegation fenced code block (0–3 leading
    /// spaces followed by 3+ backticks with no backtick in the info string, or 3+ tildes).
    private static func nonDelegationFenceOpener(_ line: Substring) -> (char: Character, length: Int)? {
        var cursor = line.startIndex
        var leadingSpaces = 0
        while cursor < line.endIndex, line[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = line.index(after: cursor)
        }
        guard cursor < line.endIndex else { return nil }
        let marker = line[cursor]
        guard marker == "`" || marker == "~" else { return nil }
        var length = 0
        while cursor < line.endIndex, line[cursor] == marker {
            length += 1
            cursor = line.index(after: cursor)
        }
        guard length >= 3 else { return nil }
        if marker == "`", line[cursor...].contains("`") { return nil }
        return (marker, length)
    }

    /// Whether `line` closes `outer` (0–3 leading spaces, at least `outer.length` fence
    /// characters, and only optional horizontal whitespace after).
    private static func closesOuterFence(_ line: Substring, outer: (char: Character, length: Int)) -> Bool {
        var cursor = line.startIndex
        var leadingSpaces = 0
        while cursor < line.endIndex, line[cursor] == " ", leadingSpaces < 3 {
            leadingSpaces += 1
            cursor = line.index(after: cursor)
        }
        var length = 0
        while cursor < line.endIndex, line[cursor] == outer.char {
            length += 1
            cursor = line.index(after: cursor)
        }
        guard length >= outer.length else { return false }
        while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
            cursor = line.index(after: cursor)
        }
        return cursor == line.endIndex
    }

    private static func delegationOpenerMatch(at lineStart: String.Index, in text: String) -> Range<String.Index>? {
        acceptsChimeraFence
            ? text[lineStart...].prefixMatch(of: chimeraBlockOpener)?.range
            : text[lineStart...].prefixMatch(of: hydraBlockOpener)?.range
    }

    /// Every top-level line-start opening fence of a delegation block in `text`, in order,
    /// ignoring fences nested inside ordinary fenced code blocks.
    private static func delegationOpeners(in text: String) -> [Range<String.Index>] {
        guard mayOpenDelegationFence(text) else { return [] }
        var openers: [Range<String.Index>] = []
        var outerFence: (char: Character, length: Int)?
        var lineStart = text.startIndex

        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[lineStart..<lineEnd]
            let nextLineStart = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex

            if let outer = outerFence {
                if closesOuterFence(line, outer: outer) {
                    outerFence = nil
                }
                lineStart = nextLineStart
                continue
            }

            if let opener = delegationOpenerMatch(at: lineStart, in: text) {
                openers.append(opener)
                let fences = lineStartFences(in: text, from: opener.upperBound, before: text.endIndex)
                let end = parsedDelegationBlock(in: text, opener: opener, fences: fences, limit: text.endIndex)?.end
                    ?? fallbackDelegationBlockEnd(in: text, fences: fences, limit: text.endIndex)
                if end <= opener.upperBound {
                    lineStart = nextLineStart
                } else if end >= text.endIndex {
                    lineStart = text.endIndex
                } else if isLineStart(end, in: text) {
                    lineStart = end
                } else if let nl = text[end...].firstIndex(where: \.isNewline) {
                    lineStart = text.index(after: nl)
                } else {
                    lineStart = text.endIndex
                }
                continue
            }

            if let fence = nonDelegationFenceOpener(line) {
                outerFence = fence
            }
            lineStart = nextLineStart
        }
        return openers
    }

    /// The first top-level line-start opening fence of a delegation block.
    private static func delegationOpener(in text: String) -> Range<String.Index>? {
        delegationOpeners(in: text).first
    }

    /// Every three backticks that open a line in `start..<limit`, in order. A fence with an
    /// info string after it counts too: inside a prompt that is what a quoted snippet
    /// looks like, and the parser needs those to know where not to cut.
    private static func lineStartFences(
        in text: String,
        from start: String.Index,
        before limit: String.Index
    ) -> [Range<String.Index>] {
        var fences: [Range<String.Index>] = []
        var cursor = start
        while cursor < limit, let fence = text[cursor..<limit].firstRange(of: "```") {
            if isLineStart(fence.lowerBound, in: text) {
                fences.append(fence)
            }
            cursor = fence.upperBound
        }
        return fences
    }

    /// Fallback end index for an unreadable delegation block: walks `fences` in order with a
    /// single-level nesting flag for quoted snippets. A fence whose remaining line is empty or
    /// whitespace is bare; any other fence carries an info string (`bash`, `swift`, ...). At
    /// depth 0, a bare fence ends the block (returning its `upperBound`), a new delegation
    /// opener stops immediately before it (returning its `lowerBound`), and any other
    /// info-string fence opens a quoted snippet (depth 1). At depth 1, a bare fence closes
    /// the snippet (back to depth 0) and an info-string fence is snippet content. Returns
    /// `limit` if nothing closes the block at depth 0, so it never swallows past a
    /// subsequent opener.
    private static func fallbackDelegationBlockEnd(
        in text: String,
        fences: [Range<String.Index>],
        limit: String.Index
    ) -> String.Index {
        var insideQuotedSnippet = false
        for fence in fences {
            let lineTail = text[fence.upperBound..<limit]
            let lineEnd = lineTail.firstIndex { $0.isNewline } ?? lineTail.endIndex
            let isBare = lineTail[..<lineEnd].allSatisfy { $0.isWhitespace }
            if insideQuotedSnippet {
                if isBare { insideQuotedSnippet = false }
            } else if isBare {
                return fence.upperBound
            } else if delegationOpenerMatch(at: fence.lowerBound, in: text) != nil {
                return fence.lowerBound
            } else {
                insideQuotedSnippet = true
            }
        }
        return limit
    }

    /// Parses the delegation block starting at `opener`, trying each line-start fence from
    /// the last back and finally `limit`, returning both the parsed delegations and the
    /// exclusive end index of the matched block (the closing fence line's end, advancing past
    /// an immediately following bare closing fence line when the matched closer had trailing
    /// non-whitespace text on the same line, or `limit` when no closing fence was used).
    /// Returns `nil` when no candidate body parses, leaving `delegationBlockRange(in:)` to
    /// fall back to `fallbackDelegationBlockEnd(in:fences:limit:)`.
    private static func parsedDelegationBlock(
        in text: String,
        opener: Range<String.Index>,
        fences: [Range<String.Index>],
        limit: String.Index
    ) -> (delegations: [HydraDelegation], end: String.Index)? {
        let bodyStart = opener.upperBound
        for fence in fences.reversed() {
            if let parsed = delegations(fromBody: String(text[bodyStart..<fence.lowerBound])) {
                let lineTail = text[fence.upperBound..<limit]
                let lineEnd = lineTail.firstIndex { $0.isNewline } ?? lineTail.endIndex
                var closingEnd = lineEnd
                let hadDirtyTail = text[fence.upperBound..<lineEnd].contains { !$0.isWhitespace }
                if hadDirtyTail, lineEnd < limit {
                    let newline = text[lineEnd]
                    if newline == "\n" || newline == "\r\n" {
                        let nextLineStart = text.index(after: lineEnd)
                        let nextLineTail = text[nextLineStart..<limit]
                        let nextLineEnd = nextLineTail.firstIndex { $0.isNewline } ?? nextLineTail.endIndex
                        if isBareClosingFenceLine(text[nextLineStart..<nextLineEnd]) {
                            closingEnd = nextLineEnd
                        }
                    }
                }
                return (parsed, closingEnd)
            }
        }
        if let parsed = delegations(fromBody: String(text[bodyStart..<limit])) {
            return (parsed, limit)
        }
        return nil
    }

    /// Where the first delegation block sits in a reply: from its opening fence up to and
    /// including the closing fence that yields a valid delegation parse, so prose or
    /// fenced snippets written after the block are kept. Candidate fences are capped before
    /// any subsequent delegation opener so an unreadable earlier block falls back to
    /// `fallbackDelegationBlockEnd(in:fences:limit:)` without swallowing later blocks.
    static func delegationBlockRange(in text: String) -> Range<String.Index>? {
        let openers = delegationOpeners(in: text)
        guard let opener = openers.first else { return nil }
        let limit = openers.count > 1 ? openers[1].lowerBound : text.endIndex
        let fences = lineStartFences(in: text, from: opener.upperBound, before: limit)
        let end = parsedDelegationBlock(in: text, opener: opener, fences: fences, limit: limit)?.end
            ?? fallbackDelegationBlockEnd(in: text, fences: fences, limit: limit)
        return opener.lowerBound..<end
    }

    /// Whether the reply has a delegation block at all, readable or not.
    static func hasDelegationBlock(in text: String) -> Bool { delegationOpener(in: text) != nil }

    /// The same test over a tail of a reply still streaming: a block is there once its
    /// opening fence is, so a reader that has scanned the text up to some point only
    /// needs to scan what arrived since (see `HydraButton`). Ignores fences nested inside
    /// ordinary fenced code blocks within `tail`.
    static func hasDelegationOpener(in tail: Substring) -> Bool {
        let base = tail.base
        var outerFence: (char: Character, length: Int)?
        var lineStart = tail.startIndex
        if lineStart < tail.endIndex, !isLineStart(lineStart, in: base) {
            guard let nl = tail[lineStart...].firstIndex(where: \.isNewline) else { return false }
            lineStart = tail.index(after: nl)
        }
        while lineStart < tail.endIndex {
            let lineEnd = tail[lineStart...].firstIndex(where: \.isNewline) ?? tail.endIndex
            let line = tail[lineStart..<lineEnd]
            let nextLineStart = lineEnd < tail.endIndex ? tail.index(after: lineEnd) : tail.endIndex
            if let outer = outerFence {
                if closesOuterFence(line, outer: outer) { outerFence = nil }
                lineStart = nextLineStart
                continue
            }
            let opener = acceptsChimeraFence
                ? tail[lineStart...].prefixMatch(of: chimeraBlockOpener)
                : tail[lineStart...].prefixMatch(of: hydraBlockOpener)
            if opener != nil {
                return true
            }
            if let fence = nonDelegationFenceOpener(line) {
                outerFence = fence
            }
            lineStart = nextLineStart
        }
        return false
    }

    /// The delegation block at the end of a reply, if the lead wrote one. When multiple
    /// top-level delegation openers appear in the same reply, only the last one is parsed:
    /// a valid trailing correction supersedes earlier drafts, while an unreadable final
    /// block returns nil instead of silently dispatching an obsolete earlier block.
    /// Openers nested inside ordinary fenced code blocks are ignored.
    /// Within the final block, the body up to the last fence is tried first; when that does
    /// not parse, every earlier fence is tried in turn, and lastly the end of the text for
    /// a block whose closer never came. An empty array is a block that asks for no heads
    /// (the lead did the work itself) and comes back as an empty list, not as nil.
    /// While the reply streams, `streamedDelegations(in:)` reads the same block entry by entry.
    static func delegations(in text: String) -> [HydraDelegation]? {
        guard let opener = delegationOpeners(in: text).last else { return nil }
        let fences = lineStartFences(in: text, from: opener.upperBound, before: text.endIndex)
        return parsedDelegationBlock(in: text, opener: opener, fences: fences, limit: text.endIndex)?.delegations
    }

    /// The heads a block body asks for: a JSON array of entries (or one bare entry),
    /// read by `delegation(fromEntry:)`, which holds the rules for which entries are kept
    /// and how they are titled and named.
    /// An empty array is read as asking for nothing; entries with nothing usable in them
    /// are not read at all.
    private static func delegations(fromBody body: String) -> [HydraDelegation]? {
        guard let json = JSONValue.parse(body) else { return nil }
        if let array = json.array, array.isEmpty { return [] }
        let entries: [JSONValue] = json.array ?? (json.object == nil ? [] : [json])
        let parsed = entries.compactMap(delegation(fromEntry:))
        return parsed.isEmpty ? nil : parsed
    }

    /// The reply with all delegation blocks taken out, for what the lead said to the user.
    static func withoutDelegationBlock(_ text: String) -> String {
        var kept = text
        while let range = delegationBlockRange(in: kept), range.lowerBound < range.upperBound {
            kept.removeSubrange(range)
        }
        return kept.trimmed
    }

    /// How long the delegation card stays once its heads are out, wearing its done wave,
    /// before it leaves the reply.
    static let delegationSentHold: Duration = .seconds(3.2)

    /// How long the card takes to fade out in place, still holding its room in the reply,
    /// before the block goes and the text below closes up (see `markingDelegationBlockLeaving`).
    static let delegationLeaveFade: Duration = .milliseconds(450)

    /// Whether the reply holds a delegation block already marked sent or on its way out
    /// (see `markingDelegationBlockSent` and `markingDelegationBlockLeaving`).
    static func hasSentDelegationBlock(in text: String) -> Bool {
        guard mayOpenDelegationFence(text) else { return false }
        return text.matches(of: sentBlockOpener).contains { isLineStart($0.range.lowerBound, in: text) }
    }

    /// Whether the reply's delegation block is fading out (its info string is `hydra-leaving`).
    static func hasLeavingDelegationBlock(in text: String) -> Bool {
        guard mayOpenDelegationFence(text) else { return false }
        return text.matches(of: leavingBlockOpener).contains { isLineStart($0.range.lowerBound, in: text) }
    }

    // Built once: a regex literal is parsed and compiled again on every call, which was
    // most of installing a long history (one check per reply). `Regex` is not marked
    // Sendable, but a built one is only read when matching, so sharing it is safe.
    nonisolated(unsafe) private static let hydraBlockOpener = #/```[ \t]*hydra(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()
    nonisolated(unsafe) private static let chimeraBlockOpener = #/```[ \t]*(?:hydra|chimera)(?:-sent|-leaving)?[ \t]*\r?\n/#.ignoresCase()
    nonisolated(unsafe) private static let sentBlockOpener = #/```[ \t]*(?:hydra|chimera)-(?:sent|leaving)[ \t]*\r?\n/#.ignoresCase()
    nonisolated(unsafe) private static let leavingBlockOpener = #/```[ \t]*(?:hydra|chimera)-leaving[ \t]*\r?\n/#.ignoresCase()

    /// Whether some fence's info string starts with an h or c, after spaces or tabs: every
    /// delegation opener does, so a reply without one skips the regex.
    private static func mayOpenDelegationFence(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            let backtick = UInt8(ascii: "`")
            var index = 0
            while index + 3 < bytes.count {
                if bytes[index] == backtick, bytes[index + 1] == backtick, bytes[index + 2] == backtick {
                    var after = index + 3
                    while after < bytes.count, bytes[after] == UInt8(ascii: " ") || bytes[after] == UInt8(ascii: "\t") { after += 1 }
                    if after < bytes.count {
                        let initial = bytes[after] | 0x20
                        if initial == UInt8(ascii: "h") || initial == UInt8(ascii: "c") { return true }
                    }
                }
                index += 1
            }
            return false
        }
    }

    private static func replacingDelegationOpeners(
        in text: String,
        with replacement: String,
        where shouldReplace: (Substring) -> Bool
    ) -> String {
        let openers = delegationOpeners(in: text)
        guard !openers.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        var changed = false
        for opener in openers where shouldReplace(text[opener]) {
            if !changed { result.reserveCapacity(text.utf8.count) }
            result.append(contentsOf: text[cursor..<opener.lowerBound])
            result.append(replacement)
            cursor = opener.upperBound
            changed = true
        }
        guard changed else { return text }
        result.append(contentsOf: text[cursor...])
        return result
    }

    /// The reply with its sent blocks' info strings turned into `hydra-leaving`: each card
    /// fades where it stands, still taking up its room, so nothing below slides up under it.
    /// A removal that glided the card over the closing text read as a ghost of the card.
    static func markingDelegationBlockLeaving(_ text: String) -> String {
        guard hasSentDelegationBlock(in: text) else { return text }
        return replacingDelegationOpeners(in: text, with: "```hydra-leaving\n") { opener in
            opener.firstMatch(of: leavingBlockOpener) == nil
        }
    }

    /// The reply with its delegation blocks' info strings turned from `hydra` into
    /// `hydra-sent`, so the timeline draws the card in its done state for a moment before
    /// the blocks go and no raw unsent block stays behind when multiple openers exist.
    static func markingDelegationBlockSent(_ text: String) -> String {
        replacingDelegationOpeners(in: text, with: "```hydra-sent\n") { opener in
            opener.firstMatch(of: sentBlockOpener) == nil
        }
    }

    /// What the lead hears when its block was there but could not be read: no heads went
    /// out, how to write the block so it can be read, and that the attempt cost it nothing.
    static func unreadableBlockMessage(reason: String?) -> String {
        var message = "[Hydra] Your delegation block could not be read, so no heads went out."
        if let reason = reason?.trimmed, !reason.isEmpty {
            message += " " + reason + (reason.last.map { ".!?".contains($0) } == true ? "" : ".")
        }
        return message + " Write the block again at the end of your reply: one fenced block whose info string is hydra, holding a JSON array of objects with a task string and a prompt string. Inside a prompt never open a fenced code block of your own (no three backticks): describe code in words, quote identifiers with single backticks, or indent snippets. This does not count as a round of heads."
    }

    // MARK: - Verification step filter

    private static let codeSignatureTokens: [String] = [
        " = ", ": [", "-> ", " == ",
    ]

    private static let englishNegationPattern =
        #"\b(?:do\s+not|don't|dont|never|without|skip|avoid|refrain|neither|nor|instead\s+of|no\s+need|not\s+run|not\s+to\s+run|must\s+not|should\s+not|shouldn't|cannot|can't)\b"#

    private static let chineseNegationTokens: [String] = [
        "不要", "禁止", "切勿", "请勿", "不用", "无需", "无须", "不必", "不得",
        "不运行", "不执行", "不跑", "别跑", "别运行", "别执行", "不做", "勿运行", "勿执行",
    ]

    private static let englishCompoundEditPattern =
        #"(?:(?:\band\b(?:\s+then)?|\bthen\b)\s+|(?:;|&&)\s*(?:then\s+)?)(?:also\s+)?\b(?:edit|update|modify|change|replace|add|remove|delete|write|fix|document|inspect|compare|extract|search|grep|read|parse|collect|list|summarize|report\s+(?:available|which|what|how|whether|the\s+(?:available|configured|listed|discovered|schemes|targets|flags|options|paths|settings|output)))\b"#

    private static let chineseCompoundEditPattern =
        #"(?:(?:并|然后|再)[，,\s]*|[;；]\s*)(?:修改|编辑|更新|写入|替换|新增|添加|删除|修复|排查|对比|提取|解析|读取|统计|列出|汇总|(?:汇报|报告)(?:哪些|可用|当前|配置|列表|路径|字段))"#

    private static let listOrStepPrefixPattern =
        #"^(?:-\s+\[[ x]\]\s+|[-*•·]\s+|\d+[.)]\s+|\d+、\s*|[（(]\d+[）)]\s*|step\s+\d+(?:\s*[:：.\-—]\s*|\s+)|(?:步骤\s*\d+|第\s*\d+\s*步)\s*[:：.\-—、]?\s*)"#

    private static let inlineMultiStepPattern =
        #"\S[\s;；,，。]+(?:\d+[.)]\s+|\d+、|\(\d+\)\s+\S|step\s+\d+\s*[:：]|步骤\s*\d+\s*[:：])"#

    private static let transitionalPrefixPattern =
        #"^(?:(?:finally|lastly|then|afterwards?|next|also|once\s+(?:done|finished|complete|completed)|when\s+(?:done|finished)|before\s+(?:reporting|finishing)|after\s+(?:editing|that|changes|making\s+(?:the\s+)?(?:edits|changes)))(?:\s*[,:]\s*|\s+)|(?:修改完成后|编辑完成后|完成后|修改后|改动后|改完后|汇报前|最后|最终|然后|接着)[，,：:\s]*)"#

    private static let imperativeVerbPattern =
        #"^(?:(?:please,?\s+)?(?:run|execute|invoke|perform)\s+|(?:请\s*)?(?:运行一下|运行一遍|执行一下|执行一遍|跑一下|跑一遍|运行|执行|跑)\s*)"#

    private static let execRunnerPatterns: [String] = [
        #"^(?:npx|bunx|pnpx)\s+"#,
        #"^(?:uv\s+run|poetry\s+run|bundle\s+exec)\s+"#,
        #"^(?:python3|python)\s+(?:-m\s+)?"#,
        #"^(?:sh|bash)\s+"#,
        #"^\./"#,
    ]

    private static let multiWordCLICommandPattern =
        ##"^(?:swift\s+(?:build|test)|npm\s+(?:test|run\s+(?:build|test|lint))|(?:yarn|pnpm)\s+(?:run\s+)?(?:build|test|lint)|cargo\s+(?:build|test|check)|go\s+(?:build|test))(?=$|[\s.,;:!?)\]'"`，。；！？）】&|])"##

    private static let singleWordCLIToolPattern =
        ##"^(?:xcodebuild|swiftlint|pytest|gradlew?|eslint|tsc|verify\.py)(?=$|[\s.,;:!?)\]'"`，。；！？）】&|])"##

    private static let singleWordCLIToolWithArgPatterns: [String] = [
        #"^xcodebuild\s+(?:-[a-z0-9]|(?:build|test|clean|analyze|archive|build-for-testing|test-without-building)(?=$|[\s.,;)])|[a-z_][a-z0-9_]*=)"#,
        #"^swiftlint\s+(?:-[a-z0-9]|(?:lint|analyze|autocorrect)(?=$|[\s.,;)]))"#,
        #"^pytest\s+(?:-[a-z0-9]|[^\s]*[/\\][^\s]*|[^\s]*\.py(?=$|[\s.,;)])|\.(?=$|[\s/]))"#,
        #"^gradlew?\s+(?:-[a-z0-9]|:[a-z0-9:_-]+|(?:build|test|check|clean|assemble|lint|verify)[a-z0-9_-]*(?=$|[\s.,;)]))"#,
        #"^eslint\s+(?:-[a-z0-9]|[^\s]*[/\\][^\s]*|[^\s]*\.(?:[cm]?[jt]sx?|mjs|cjs)(?=$|[\s.,;)])|\.(?=$|[\s/]))"#,
        #"^tsc\s+-[a-z0-9]"#,
        #"^verify\.py\s+-[a-z0-9]"#,
    ]

    private static let inspectionCLIFlagPattern =
        #"(?:^|\s)(?:-list|-showbuildsettings|-showdestinations|-showsdks|-version|--version|-h|--help|--list|--list-tests|--listtests|--collect-only|--dry-run|--print-config)(?=$|[\s.,;:!?)\]'"`，。；！？）】])|^gradlew?\s+(?:tasks|projects|properties|dependencies|help)(?=$|[\s.,;:!?)\]'"`，。；！？）】])"#

    private static let snippetIntroducerPattern =
        #"[:：]\s*$"#

    private static let snippetIntroducerKeywordPattern =
        #"(?:\b(?:add|write|insert|append|include|put|replace|update|keep|document|example|examples|snippet|snippets|block|lines?|text|content|markdown|readme|contributing|changelog|following|below)\b|(?:新增|添加|写入|加入|附上|插入|替换|更新|补充|文档|示例|代码|内容|文本|片段|如下|以下))"#

    private static let pureCheckObjectPattern =
        ##"^(?:(?:(?:the|a)\s+(?:full\s+)?build|the\s+(?:full\s+)?test\s+suite|the\s+suite|the\s+tests|the\s+unit\s+tests|unit\s+tests|all\s+tests|tests|build\s+verification)(?=$|[\s.,;:!?)\]'"`，。；！？）】])|(?:全部|所有|完整|本地)?(?:单元测试|单测|测试|编译检查|构建)(?=$|[\s.,;:!?)\]'"`，。；！？）】]|(?:以|来)?(?:确认|验证|确保|检查)))"##

    private static let pureBuildVerificationPhrasePattern =
        #"^(?:(?:please,?\s+)?(?:build\s+and\s+prove|prove\s+it\s+(?:builds|compiles)|check\s+(?:that\s+it\s+(?:builds|compiles)|it\s+(?:still\s+)?(?:builds|compiles))|make\s+sure\s+(?:it\s+(?:builds|compiles)|the\s+build\s+(?:succeeds|passes|works|is\s+green)|nothing\s+else\s+broke)|confirm\s+(?:the\s+build|(?:that\s+)?it\s+(?:builds|compiles))|verify\s+(?:the\s+build|(?:that\s+)?it\s+(?:builds|compiles)|that\s+the\s+build\s+(?:succeeds|passes|works|is\s+green))|ensure\s+(?:(?:that\s+)?it\s+(?:builds|compiles)|the\s+build\s+(?:succeeds|passes|works|is\s+green))|build\s+verification)\b|(?:请\s*)?(?:确保|确认|验证|保证)(?:编译|构建)通过)"#

    private static let declarativeContinuationPattern =
        #"^(?:[:：]|(?:is|was|are|were|fails?|failed|failing|broke|broken|breaks?|currently|now|reports?|returns?|outputs?|exits?|shows?|throws?|errors?|crashes?|hangs?|needs?|requires?|uses?|does|doesn't|did|has|had|can|will|should|must|may|might)\b|(?:失败|报错|挂了|崩溃|崩了|出错|异常|问题|错误|目前|现在|已经|会|需要|用于|用来|包含|负责|定义))"#

    /// Drops standalone lines of a brief that ask the head to build, test, lint or otherwise
    /// verify, while preserving task instructions, negations, compound edit/investigation steps,
    /// quoted/indented snippets, and single-line briefs. A prompt with no removable line comes
    /// back unchanged.
    static func withoutVerificationSteps(_ prompt: String) -> String {
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false)
        let nonBlankCount = lines.reduce(into: 0) { count, line in
            if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                count += 1
            }
        }
        guard nonBlankCount > 1 else { return prompt }

        var kept: [Substring] = []
        kept.reserveCapacity(lines.count)
        var inFencedBlock = false
        var snippetBaseIndent: Int?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFencedBlock.toggle()
                kept.append(line)
                continue
            }
            if inFencedBlock {
                kept.append(line)
                continue
            }
            if trimmed.isEmpty {
                kept.append(line)
                continue
            }
            let indent = leadingIndentWidth(line)
            if let base = snippetBaseIndent {
                if indent > base {
                    kept.append(line)
                    continue
                }
                snippetBaseIndent = nil
            }
            if isStandaloneVerificationStep(line) {
                continue
            }
            kept.append(line)
            if isSnippetIntroducer(trimmed) {
                snippetBaseIndent = indent
            }
        }
        guard kept.count < lines.count else { return prompt }

        let remainingNonBlankCount = kept.reduce(into: 0) { count, line in
            if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                count += 1
            }
        }
        guard remainingNonBlankCount > 0 else { return prompt }

        return kept.joined(separator: "\n")
            + "\nMake the assigned edits and report; the lead handles all validation."
    }

    /// Returns true only when `rawLine` is a standalone verification/build/test step that
    /// should be stripped from a head's brief.
    static func isStandaloneVerificationStep(_ rawLine: Substring) -> Bool {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { return false }
        if trimmed.hasPrefix(">") { return false }

        if codeSignatureTokens.contains(where: { trimmed.contains($0) }) {
            return false
        }

        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")

        if leadingIndentWidth(rawLine) >= 4,
           normalized.range(of: listOrStepPrefixPattern, options: .regularExpression) == nil {
            return false
        }

        if normalized.range(of: englishNegationPattern, options: .regularExpression) != nil {
            return false
        }
        if chineseNegationTokens.contains(where: { normalized.contains($0) }) {
            return false
        }
        if normalized.range(of: englishCompoundEditPattern, options: .regularExpression) != nil
            || normalized.range(of: chineseCompoundEditPattern, options: .regularExpression) != nil {
            return false
        }

        let withoutListPrefix = stripListOrStepPrefixes(from: normalized)
        guard !withoutListPrefix.isEmpty else { return false }

        if withoutListPrefix.range(of: inlineMultiStepPattern, options: .regularExpression) != nil {
            return false
        }

        let clause = stripTransitionalPrefixes(from: withoutListPrefix)
        guard !clause.isEmpty else { return false }

        if matchesImperativeVerification(clause) { return true }
        if matchesDirectCLICommand(clause) { return true }
        if clause.range(of: pureBuildVerificationPhrasePattern, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func stripListOrStepPrefixes(from text: String) -> String {
        var current = text
        for _ in 0..<2 {
            guard let range = current.range(of: listOrStepPrefixPattern, options: .regularExpression) else {
                break
            }
            current = String(current[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return current
    }

    private static func stripTransitionalPrefixes(from text: String) -> String {
        var current = text
        for _ in 0..<2 {
            guard let range = current.range(of: transitionalPrefixPattern, options: .regularExpression) else {
                break
            }
            current = String(current[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return current
    }

    private static func stripRunners(from text: String) -> (remainder: String, hadExecRunner: Bool) {
        var current = text
        var hadExecRunner = false
        for _ in 0..<4 {
            var matched = false
            for pattern in execRunnerPatterns {
                if let range = current.range(of: pattern, options: .regularExpression) {
                    current = String(current[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    hadExecRunner = true
                    matched = true
                    break
                }
            }
            if !matched, current.hasPrefix("scripts/") {
                current = String(current.dropFirst("scripts/".count))
                matched = true
            }
            if !matched { break }
        }
        return (current, hadExecRunner)
    }

    private static func leadingIndentWidth(_ rawLine: Substring) -> Int {
        var width = 0
        for ch in rawLine {
            if ch == " " {
                width += 1
            } else if ch == "\t" {
                width += 4
            } else {
                break
            }
        }
        return width
    }

    private static func isSnippetIntroducer(_ trimmedLine: String) -> Bool {
        let lowered = trimmedLine.lowercased()
        guard lowered.range(of: snippetIntroducerPattern, options: .regularExpression) != nil else {
            return false
        }
        return lowered.range(of: snippetIntroducerKeywordPattern, options: .regularExpression) != nil
    }

    private static func matchesImperativeVerification(_ clause: String) -> Bool {
        guard let verbRange = clause.range(of: imperativeVerbPattern, options: .regularExpression) else {
            return false
        }
        var target = String(clause[verbRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = target.first, "`\"'“‘「".contains(first) {
            target = String(target.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !target.isEmpty else { return false }

        if target.range(of: pureCheckObjectPattern, options: .regularExpression) != nil {
            return true
        }
        let (afterRunners, _) = stripRunners(from: target)
        if afterRunners.range(of: inspectionCLIFlagPattern, options: .regularExpression) != nil {
            return false
        }
        return afterRunners.range(of: multiWordCLICommandPattern, options: .regularExpression) != nil
            || afterRunners.range(of: singleWordCLIToolPattern, options: .regularExpression) != nil
    }

    private static func matchesDirectCLICommand(_ clause: String) -> Bool {
        let trimmedEnding = trimTrailingSentencePunctuation(clause)
        if trimmedEnding.hasPrefix("`") {
            let afterOpen = trimmedEnding.dropFirst()
            guard let closeIndex = afterOpen.firstIndex(of: "`") else { return false }
            let inner = String(afterOpen[..<closeIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let trailing = String(afterOpen[afterOpen.index(after: closeIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return false }
            if trailing.isEmpty {
                return matchesCLICommandText(inner, allowBareSingleWord: true)
            }
            if hasDeclarativeContinuation(trailing) { return false }
            return matchesCLICommandText(inner, allowBareSingleWord: false)
        }
        return matchesCLICommandText(clause, allowBareSingleWord: false)
    }

    private static func matchesCLICommandText(_ text: String, allowBareSingleWord: Bool) -> Bool {
        let (afterRunners, hadExecRunner) = stripRunners(from: text)
        guard !afterRunners.isEmpty else { return false }
        if afterRunners.range(of: inspectionCLIFlagPattern, options: .regularExpression) != nil {
            return false
        }

        if let match = afterRunners.range(of: multiWordCLICommandPattern, options: .regularExpression) {
            let trailing = String(afterRunners[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return trailing.isEmpty || !hasDeclarativeContinuation(trailing)
        }

        if allowBareSingleWord || hadExecRunner {
            if let match = afterRunners.range(of: singleWordCLIToolPattern, options: .regularExpression) {
                let trailing = String(afterRunners[match.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return trailing.isEmpty || !hasDeclarativeContinuation(trailing)
            }
        }

        for pattern in singleWordCLIToolWithArgPatterns {
            if afterRunners.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }

        return false
    }

    private static func hasDeclarativeContinuation(_ text: String) -> Bool {
        text.range(of: declarativeContinuationPattern, options: .regularExpression) != nil
    }

    private static func trimTrailingSentencePunctuation(_ text: String) -> String {
        var result = text
        while let last = result.last, ".。!！".contains(last) {
            result.removeLast()
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One line on where a head's work went, for its section of the report. Nothing for
    /// a head that worked in the checkout itself: its changes are simply there.
    static func landingLine(for report: HydraReport) -> String? {
        guard let landing = report.landing else {
            guard let path = report.copyPath else { return nil }
            return report.status == .completed ? "Changed nothing." : "Nothing landed; its unfinished work is in its copy at \(path)."
        }
        if landing.isEmpty { return "Changed nothing." }
        let files = landing.files.prefix(25).map { file -> String in
            var line = "\(file.path) (+\(file.additions) −\(file.deletions))"
            if landing.conflicts.contains(file.path) { line += " with conflicts" }
            return line
        }
        let listed = files.joined(separator: ", ")
            + (landing.files.count > 25 ? ", and \(landing.files.count - 25) more" : "")
        let omitted = landing.droppedBuildOutputFiles == 0 ? "" : "; \(landing.droppedBuildOutputFiles) build-output file\(landing.droppedBuildOutputFiles == 1 ? " was" : "s were") left out"
        if landing.patchPath != nil { return "Did not land: \(listed)\(omitted)." }
        if let error = landing.error { return "Did not land (\(error)): \(listed)\(omitted)." }
        return "Landed in your checkout: \(listed)\(omitted)."
    }

    static func duration(_ seconds: TimeInterval) -> String {
        AppFormatting.duration(seconds: Int(seconds), allowed: [.seconds, .minutes])
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

}
