import Foundation
import OSLog

// Hydra's heads are threads: each one has a timeline of its own, sits in its lead's
// floating panel while it works, and drops under the lead in the sidebar once dismissed,
// like any helper. Every head is Tivano-run, whatever the lead's provider: it has a
// session of its own, in a copy of the checkout it was sent to, and its work lands in
// that checkout the moment it reports. No head runs inside the lead's provider session.

/// What a head changed in its copy since the tree it started from: the patch itself, the
/// files it touches, and the tree the copy holds now, which becomes the head's new base
/// once the patch lands.
private struct HydraPatch: Sendable {
    var text: String
    var files: [HydraLanding.File]
    var droppedBuildOutputFiles: Int
    var after: String
}

@MainActor
private enum HydraLandingTasks {
    static var latest: [ObjectIdentifier: UUID] = [:]
}

@MainActor
enum HydraSharedBaselines {
    enum Baseline {
        case ownedFiles(base: String, digest: [String: Data])
        case gitTree(checkout: String, tree: String)
    }

    static var baselines: [UUID: Baseline] = [:]
}

/// Absolute checkout paths compared the same way a repository lease is: standardized,
/// symlinks resolved. Shared with the merge, which groups work by the same identity.
enum HydraPaths {
    static func canonical(_ path: String) -> String {
        PathIdentity.resolved(path)
    }

    static func same(_ lhs: String, _ rhs: String) -> Bool {
        canonical(lhs) == canonical(rhs)
    }
}

/// The git checkout an explicit path belongs to. `common` is `git rev-parse
/// --path-format=absolute --git-common-dir`, resolved like the merge's repository lease.
private enum HydraGitIdentityReader {
    struct Identity: Sendable {
        var checkout: String
        var common: String
        var mainCheckout: String
    }

    static func read(at path: String) async -> Identity? {
        let git = Git(path)
        guard await git.isRepository() else { return nil }
        guard let top = try? await git.output(["rev-parse", "--path-format=absolute", "--show-toplevel"]).trimmed.nilIfEmpty,
              let commonRaw = try? await git.output(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed.nilIfEmpty else { return nil }
        let checkout = HydraPaths.canonical(top)
        let commonURL = commonRaw.hasPrefix("/")
            ? URL(fileURLWithPath: commonRaw)
            : URL(fileURLWithPath: checkout).appendingPathComponent(commonRaw)
        let common = HydraPaths.canonical(commonURL.path)
        let main = (common as NSString).lastPathComponent == ".git"
            ? HydraPaths.canonical(URL(fileURLWithPath: common).deletingLastPathComponent().path)
            : checkout
        return Identity(checkout: checkout, common: common, mainCheckout: main)
    }
}

/// One capture of a checkout's working tree, shared by the heads sent out together.
/// The heads of one delegation block ask for it within milliseconds of each other:
/// without this each head would pay for its own capture and the last one would start
/// half a minute after the first. The capture is `Git.currentTree`, so after the first
/// head of a session the tree is the checkout's watch snapshot, walked only where git
/// saw it change rather than over the whole project. A capture stands for a few seconds
/// only, and a landing into the checkout throws it away, so no head ever starts from a
/// stale tree.
@MainActor
private enum HydraTreeCache {
    private struct Capture {
        var tree: String
        var commit: String
        var capturedAt: Date
        /// The generation the checkout was in when this was taken: a capture from before
        /// a landing stands for nothing now, however recently it was made.
        var generation: UInt64
    }

    /// How long a capture stands in for the checkout: long enough for one batch to go out
    /// on it, short enough that the next head sees the checkout as it is.
    private static let lifetime: TimeInterval = 3

    private static var captures: [String: Capture] = [:]
    /// Bumped by every invalidation: a capture that began in an earlier generation is
    /// neither stored nor joined, so a landing cannot be undone in the cache by a walk
    /// that was already under way when it happened.
    private static var generations: [String: UInt64] = [:]
    /// Captures under way with the generation they began in, so heads asking at the same
    /// moment wait for the one running rather than each starting another.
    private static var inFlight: [String: (generation: UInt64, task: Task<(tree: String, commit: String), any Error>)] = [:]

    static func capture(of checkout: String, with git: Git) async throws -> (tree: String, commit: String) {
        while true {
            try Task.checkCancellation()
            let generation = generations[checkout] ?? 0
            if let ready = captures[checkout], ready.generation == generation, Date.now.timeIntervalSince(ready.capturedAt) < lifetime {
                let current = try await git.currentTree()
                try Task.checkCancellation()
                guard (generations[checkout] ?? 0) == generation else { continue }
                if current == ready.tree { return (ready.tree, ready.commit) }
            }
            if let running = inFlight[checkout], running.generation == generation {
                let made = try await running.task.value
                try Task.checkCancellation()
                guard (generations[checkout] ?? 0) == generation else { continue }
                return made
            }
            let task = Task { () async throws -> (tree: String, commit: String) in
                // The incremental snapshot path: the watch hands back the tree already
                // captured when nothing was written since, and otherwise walks only the
                // directories that changed, with the event fence and the full-walk
                // fallback it keeps (see `WorkingTreeWatch`). It is the same tree a full
                // `captureTree` makes — untracked files, deletions, index changes and
                // worktree roots included — for a fraction of the cost on a big checkout.
                let tree = try await git.currentTree()
                // The commit is the heads' starting point and no branch ever sees it, so it
                // carries no head's name: several heads share this one.
                let commit = try await git.commitTree(tree, message: "Tivano: a Hydra head's starting point")
                return (tree, commit)
            }
            inFlight[checkout] = (generation, task)
            let made: (tree: String, commit: String)
            do {
                made = try await task.value
            } catch {
                // A capture that failed or was cancelled leaves nothing behind: the next
                // head starts one of its own rather than waiting on a dead task.
                if inFlight[checkout]?.task == task { inFlight[checkout] = nil }
                throw error
            }
            if inFlight[checkout]?.task == task { inFlight[checkout] = nil }
            // A landing moved the checkout on while this walked: the tree is not the one
            // the head was sent for, so it is neither stored nor returned and the walk is
            // simply made again. Landings are one at a time, so this does not spin.
            guard (generations[checkout] ?? 0) == generation else { continue }
            captures[checkout] = Capture(tree: made.tree, commit: made.commit, capturedAt: .now, generation: generation)
            // Stored first, so a caller cancelled meanwhile still leaves the capture for the next head.
            try Task.checkCancellation()
            return made
        }
    }

    /// The checkout changed under the capture: the next head captures it afresh, and a
    /// capture already under way is not trusted, whatever it comes back with.
    static func invalidate(_ checkout: String) {
        captures[checkout] = nil
        generations[checkout] = (generations[checkout] ?? 0) + 1
    }
}

/// What the watchdog over the Tivano-run heads remembers between looks (see
/// `AppModel.startHydraWatchdog`): its one loop, each head's tool count at the last
/// look, the heads it has labelled as thinking, and the heads it stopped, whose reports
/// open with why.
/// Heads waiting for a user answer or approval do not count toward idle time.
@MainActor
private enum HydraWatchdog {
    /// How often it looks. A head is thinking after 3 minutes without events, stalled
    /// after 10 minutes with no edits and no new tools. An Antigravity head is also
    /// abandoned after 30 minutes of complete silence, even with edits or a tool that never
    /// returns: `agy` runs without its whole-turn cap, which used to end such a turn.
    static let tick: Duration = .seconds(30)
    static let thinkingAfter: TimeInterval = 180
    static let stalledAfter: TimeInterval = 600
    static let silentThinkingLimit: TimeInterval = 1800
    static let abandonedAfter: TimeInterval = 1800

    static var loop: Task<Void, Never>?
    static var toolCounts: [UUID: Int] = [:]
    static var labelled: Set<UUID> = []
    static var stalledHeadIDs: Set<UUID> = []
    static var silentThinkingHeadIDs: Set<UUID> = []
    static var abandonedHeadIDs: Set<UUID> = []
    static var stalledLastOutput: [UUID: Date] = [:]
    static var stalledLastWarning: [UUID: String] = [:]
    /// Antigravity heads already started again after a stall: each gets that once, ever.
    static var resumedHeadIDs: Set<UUID> = []
    /// Transient-failure retries are independent of launch retries and the one-time stall resume.
    static var transientRetries: [UUID: Int] = [:]
    static var transientRetryTasks: [UUID: Task<Void, Never>] = [:]
    static let log = Logger(subsystem: "dev.tivano.Tivano", category: "hydra")

    /// Said in a head's report when the watchdog stopped it for sitting still.
    static func stopNote(lastOutput: Date?, lastWarning: String?, abandoned: Bool, silentThinking: Bool = false) -> String {
        var note: String
        if abandoned {
            note = Chrome.localized("Abandoned: no activity for 30 minutes; stopped by Tivano.")
        } else if silentThinking {
            note = Chrome.localized("Stopped by Tivano: 30 minutes of thinking without any edits or tool calls.")
        } else {
            note = Chrome.localized("Stalled: no edits or tool calls for 10 minutes; stopped by Tivano.")
        }
        if let lastOutput {
            let minutes = Int64(max(0, Date.now.timeIntervalSince(lastOutput)) / 60)
            note += " " + String(format: Chrome.localized("Last output from the provider: %lld min before the stop."), minutes)
        }
        if let lastWarning, !lastWarning.isEmpty {
            note += " " + String(format: Chrome.localized("Last message from the provider: %@"), lastWarning)
        }
        return note
    }
}

extension AppModel {
    /// Whether a chat leads a team right now: per-chat Hydra or Chimera on.
    /// Helpers lead no team of their own.
    func hydraIsOn(_ thread: ChatThread) -> Bool {
        (thread.hydraEnabled || chimeraIsOn(thread)) && !thread.isHelper
    }

    /// Whether the provider defines the lead's Hydra policy at launch, in its system
    /// prompt, and switches its own sub-agent tool off there (Claude's Agent, Codex's
    /// collab agents, Copilot's task), so a lead never runs heads inside its session.
    /// Every head is Tivano-run all the same; the other CLIs take the policy per message.
    static func hydraDefinesPolicyAtLaunch(_ provider: ProviderKind) -> Bool {
        provider == .claude || provider == .codex || provider == .copilot || provider == .omp
    }

    /// The pair a chat leads with: the one picked for it in the composer's model picker,
    /// for as long as the chat stays on that pair's provider. A chat with none leads its
    /// heads on its own model and effort; no pair applies to a chat on its own.
    func hydraPair(for thread: ChatThread) -> HydraPair? {
        if chimeraIsOn(thread) { return nil }
        if let temporary = thread.temporaryHydraPair, temporary.id == thread.hydraPairID {
            return temporary.provider == thread.provider ? temporary : nil
        }
        guard let pair = settings.hydraPair(thread.hydraPairID), pair.provider == thread.provider else { return nil }
        return pair
    }

    /// The provider a pair's heads go out on, as far as this Mac can run it: a heads'
    /// provider that is not installed or is switched off would only fail every head, so the
    /// heads stay on the lead's provider until it is.
    func hydraHeadsProvider(of pair: HydraPair) -> ProviderKind {
        guard let provider = pair.workerProvider, provider != pair.provider,
              providers.countsAsInstalled(provider), settings.isEnabled(provider) else { return pair.provider }
        return provider
    }

    /// Why a pair's heads are not on the provider the pair names, in a sentence for the
    /// lead's timeline, or nil when they are. Read when heads go out, so the user hears
    /// once per job rather than never (the fallback used to be silent).
    func hydraHeadsFallbackNote(of pair: HydraPair) -> String? {
        guard let provider = pair.workerProvider, provider != pair.provider, hydraHeadsProvider(of: pair) == pair.provider else { return nil }
        // Two whole sentences, so a translation is never a verb stitched onto a fragment.
        guard providers.status(provider).isInstalled else {
            return String(format: Chrome.localized("The combo's sub-agents run on %@ for now: %@ is not installed on this Mac."), pair.provider.displayName, provider.displayName)
        }
        return String(format: Chrome.localized("The combo's sub-agents run on %@ for now: %@ is switched off in Settings."), pair.provider.displayName, provider.displayName)
    }

    /// The effort heads inherit from a lead when the pair leaves it open: a working
    /// effort when the lead thinks above it, since a head's brief is a bounded task and
    /// the lead keeps the judgement; the lead's own effort at the working rung or below,
    /// or on a scale the lead's word is not on; nil when the lead has none. The working
    /// rung is a literal medium when the model's scale has one, else the scale's own
    /// middle rung — Z.ai's low/high/max works out at high, which its API counts as the
    /// medium effort (see `ZaiSession.reasoningEffort`).
    static func hydraHeadsEffort(leadEffort: String?, scale: [String]) -> String? {
        guard let leadEffort, !leadEffort.isEmpty else { return nil }
        guard let lead = scale.firstIndex(of: leadEffort) else { return leadEffort }
        let working = scale.firstIndex(of: "medium") ?? (scale.isEmpty ? nil : (scale.count - 1) / 2)
        guard let working else { return leadEffort }
        return lead > working ? scale[working] : leadEffort
    }

    /// The effort chosen for this chat's same-model heads, while the model's scale has it.
    func sameModelCrewEffort(for thread: ChatThread) -> String? {
        guard let effort = thread.sameModelEffort,
              providers.model(thread.model, for: thread.provider)?.efforts.contains(effort) == true else { return nil }
        return effort
    }

    /// Starts a chat's same-model heads on the effort last chosen for its model, unless
    /// this chat has already chosen one.
    func seedSameModelEffort(_ thread: inout ChatThread) {
        guard let model = thread.model, thread.sameModelEfforts[ModelPin(provider: thread.provider, modelID: model).id] == nil,
              let effort = settings.preference(for: thread.provider, model: model).crewEffort else { return }
        thread.setSameModelEffort(effort, provider: thread.provider, model: model)
    }

    /// The effort heads inherit from this chat's lead on a scale, or nil to leave it to the
    /// provider. A lead whose effort nobody named counts as medium where the scale has one,
    /// as its slider shows it.
    func inheritedHeadsEffort(for thread: ChatThread, scale: [String]) -> String? {
        let option = providers.model(thread.model, for: thread.provider)
        let lead = thread.effort ?? option?.defaultEffort ?? (option?.efforts.contains("medium") == true ? "medium" : nil)
        return Self.hydraHeadsEffort(leadEffort: lead, scale: scale)
    }

    /// What the heads run on while the chat leads, or nil with Hydra off. Without a pair
    /// the heads inherit the chat's own model, and the effort as `hydraHeadsEffort`
    /// tempers it, and go out without a cap.
    func hydraLaunch(for thread: ChatThread) -> HydraLaunch? {
        guard hydraIsOn(thread) else { return nil }
        let refs = projects.map { HydraProjectRef(name: $0.name, path: $0.path) }
        let ownRefs = refs.filter { $0.path == project(thread.projectID)?.path } + refs.filter { $0.path != project(thread.projectID)?.path }
        let pair = hydraPair(for: thread)
        let headsProvider = pair.map(hydraHeadsProvider) ?? thread.provider
        let elsewhere = headsProvider != thread.provider
        // A pair's heads' model and effort are its heads' provider's words: with the heads
        // kept on the lead's provider because that one cannot run here, they mean nothing,
        // and the heads inherit the chat's own model and effort instead.
        let keepsModel = pair.map { !$0.sendsHeadsElsewhere || elsewhere } ?? true
        var label: String?
        if elsewhere {
            let model = providers.model(pair?.workerModel, for: headsProvider) ?? providers.defaultModel(for: headsProvider)
            label = "\(model?.shortName ?? pair?.workerModel ?? "the default model") on \(headsProvider.displayName)"
        }
        let workerModel = keepsModel ? pair?.workerModel : nil
        let resolvedWorkerModelID = workerModel ?? (elsewhere ? providers.defaultModel(for: headsProvider)?.id : thread.model)
        let resolvedWorkerOption = providers.model(resolvedWorkerModelID, for: headsProvider)
        let pairEffort = keepsModel ? pair?.workerEffort : nil
        let rawWorkerEffort: String?
        if let pairEffort {
            rawWorkerEffort = pairEffort
        } else if pair == nil, !chimeraIsOn(thread), let chosen = sameModelCrewEffort(for: thread) {
            rawWorkerEffort = chosen
        } else if !elsewhere {
            let leadOption = providers.model(thread.model, for: thread.provider)
            let scale = resolvedWorkerOption?.efforts ?? leadOption?.efforts ?? []
            rawWorkerEffort = inheritedHeadsEffort(for: thread, scale: scale)
        } else {
            rawWorkerEffort = nil
        }
        let workerEffort: String? = if let candidate = rawWorkerEffort, let resolvedWorkerOption {
            resolvedWorkerOption.efforts.contains(candidate) ? candidate : nil
        } else {
            rawWorkerEffort
        }
        let headsMatchLead = headsProvider == thread.provider
            && (workerModel ?? thread.model) == thread.model
        let effectiveTier = pair.map { HydraConcurrencyTier.stricter($0.concurrencyTier, settings.hydraConcurrencyTier) }
            ?? settings.hydraConcurrencyTier
        let isChimera = chimeraIsOn(thread)
        let usableChimeraPresets = isChimera ? ChimeraPrompts.usablePresets(from: settings.chimeraPresets) : []
        return HydraLaunch(
            headsProvider: headsProvider,
            headsLabel: label,
            workerModel: workerModel,
            workerEffort: workerEffort,
            workerDshMode: keepsModel && headsProvider == .dsh ? pair?.workerDshMode : nil,
            concurrencyTier: effectiveTier,
            maxHeads: settings.resolvedMaxConcurrentHeads(pairTier: pair?.concurrencyTier),
            // Head profiles are withdrawn: saved ones stay in the pair but route nothing.
            headProfiles: [],
            isolatesHeads: settings.hydraIsolateHeads,
            projects: ownRefs,
            headsNote: keepsModel ? pair?.headsNote?.trimmed.nilIfEmpty : nil,
            headsMatchLead: headsMatchLead,
            tilt: settings.hydraTilt,
            isChimera: isChimera,
            chimeraPresets: isChimera ? ChimeraPrompts.identityLines(from: settings.chimeraPresets) : [],
            chimeraPresetList: usableChimeraPresets,
            chimeraDisabledRoles: isChimera ? ChimeraPrompts.disabledRoleNames(from: settings.chimeraPresets) : [],
            chimeraAutoDispatch: isChimera && settings.chimeraAutoDispatch
        )
    }

    /// The per-chat Hydra switch: off stops any open job for this chat; on enables
    /// same-model sub-agents on the chat's current model without silently switching into
    /// a saved combo pair. Syncs `settings.hydraDefaultEnabled` only while the chat has
    /// sent no user messages yet (an empty new chat).
    func setHydra(_ on: Bool, for id: UUID) {
        guard let thread = thread(id) else { return }
        let isEmptyNewChat: Bool = {
            guard !thread.hasStartedTurn, thread.lastStatus == nil else { return false }
            if let runtime = existingRuntime(for: id) {
                return runtime.turns.isEmpty && !runtime.hasSentPrompts
            }
            return true
        }()
        guard on else {
            updateThread(id) { $0.hydraEnabled = false }
            if isEmptyNewChat {
                settings.hydraDefaultEnabled = false
                settings.chimeraDefaultEnabled = false
            }
            if openHydraJob(of: id) != nil {
                endHydraJobsForHydraOff(of: id)
            }
            return
        }
        // Out of Chimera only between turns, as its own switch allows.
        if thread.chimeraEnabled, !canSwitchChimeraMode(id) { return }
        // Hydra turned on from a Chimera chat that had it on before goes back to exactly
        // that Hydra, its pair and model included, as turning Chimera off does.
        if thread.chimeraEnabled, thread.chimeraHydraSnapshot?.hydraEnabled == true {
            setChimera(false, for: id)
            if isEmptyNewChat {
                settings.hydraDefaultEnabled = true
            }
            return
        }
        updateThread(id) {
            $0.hydraEnabled = true
            $0.chimeraEnabled = false
            $0.chimeraHydraSnapshot = nil
            $0.hydraPairID = nil
            $0.temporaryHydraPair = nil
        }
        settings.lastHydraPairID = nil
        settings.chimeraDefaultEnabled = false
        if isEmptyNewChat {
            settings.hydraDefaultEnabled = true
        }
    }

    /// The heads a lead still shows in its panel, in the order they were sent out. Read
    /// through the parent index and the heads' own cells, so the chat showing them is left
    /// alone when any other thread changes.
    func hydraHeads(of parentID: UUID) -> [ChatThread] {
        panelHeads(of: parentID)
    }

    enum HydraHeadStatusFilter {
        case running
        case finished
        case status(HydraHeadInfo.Status)

        func matches(_ info: HydraHeadInfo) -> Bool {
            switch self {
            case .running: info.status == .running
            case .finished: info.isFinished
            case .status(let status): info.status == status
            }
        }
    }

    /// Heads of a lead's team matching the optional job, status and kind filters,
    /// in the order they were sent out.
    func hydraHeads(
        of leadID: UUID,
        jobID: UUID?,
        status: HydraHeadStatusFilter? = nil,
        kind: HydraHeadInfo.Kind? = nil
    ) -> [ChatThread] {
        hydraTeam(of: leadID).filter { head in
            guard let info = head.hydra else { return false }
            if let jobID, info.jobID != jobID { return false }
            if let status, !status.matches(info) { return false }
            if let kind, info.kind != kind { return false }
            return true
        }
    }

    /// How many of a lead's Tivano-run heads are still at work.
    func runningTivanoHeads(of parentID: UUID) -> Int {
        hydraHeads(of: parentID, jobID: nil, status: .running, kind: .tivano).count
    }

    /// How many of a lead's heads are still at work, whatever their kind.
    func runningHydraHeads(of parentID: UUID) -> Int {
        hydraTeam(of: parentID).count { $0.hydra?.status == .running }
    }

    /// Every head a lead has sent out, in the panel or not, in the order they went.
    func hydraTeam(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { !$0.isArchived && $0.isHydraHead }
            .sorted { ($0.hydra?.index ?? 0) < ($1.hydra?.index ?? 0) }
    }

    /// The names of a lead's Tivano-run heads still at work, other than `excluding`.
    func workingHydraHeadNames(of parentID: UUID, excluding: Set<Int> = []) -> [String] {
        hydraHeads(of: parentID)
            .filter { $0.hydra?.kind == .tivano && $0.hydra?.status == .running && !excluding.contains($0.hydra?.index ?? -1) }
            .compactMap { $0.hydra?.persona.name }
    }

    /// The checkout a lead works in: its worktree, else the project folder.
    func hydraCheckout(of lead: ChatThread) -> String? {
        try? executionDirectory(for: lead)
    }

    /// A sidebar project whose name equals the reference, case-insensitive, after a
    /// tilde is expanded. A path that is not itself a project's name is routed later.
    private func hydraNamedProject(_ reference: String) -> Project? {
        let expanded = (reference as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return nil }
        return projects.first { $0.name.caseInsensitiveCompare(expanded) == .orderedSame }
    }

    /// An explicit reference that is not a sidebar name. Nil means insert already applied
    /// the old rules: no reference, or a name that hit.
    private func hydraRouteReference(_ reference: String?) -> String? {
        guard let reference, !reference.trimmed.isEmpty, hydraNamedProject(reference) == nil else { return nil }
        return reference
    }

    /// The checkout a head's copy is made from and its work lands in. An explicit
    /// checkout wins. Older records leave it nil and keep the previous rule: the lead's
    /// own checkout for a head in the lead's project, else the head's project folder.
    private func hydraCheckout(of head: ChatThread, lead: ChatThread) -> String? {
        if let target = head.hydra?.targetCheckout, !target.isEmpty { return target }
        return head.projectID == lead.projectID ? hydraCheckout(of: lead) : (try? executionDirectory(for: head))
    }

    /// Whether a head is still allowed to start. A stop or a delete during routing leaves
    /// it finished or gone; routing must not bring it back or launch its provider.
    func recordSharedHydraBaseline(for id: UUID, checkout: String, files: [String]) async {
        let base = thread(id)?.hydra?.filesBase ?? checkout
        if !files.isEmpty {
            let digest = await Self.hydraOwnedFilesDigest(files: files, base: base)
            HydraSharedBaselines.baselines[id] = .ownedFiles(base: base, digest: digest)
        } else if let tree = try? await Git(checkout).currentTree() {
            HydraSharedBaselines.baselines[id] = .gitTree(checkout: checkout, tree: tree)
        } else {
            HydraSharedBaselines.baselines[id] = nil
        }
    }

    private func sharedHydraChangedInPlace(_ id: UUID) async -> Bool {
        guard let baseline = HydraSharedBaselines.baselines.removeValue(forKey: id) else { return false }
        switch baseline {
        case .ownedFiles(let base, let before):
            let currentFiles = hydraOwnedFiles(id)
            let paths = currentFiles.isEmpty ? Array(before.keys) : currentFiles
            let after = await Self.hydraOwnedFilesDigest(files: paths, base: base)
            return after != before
        case .gitTree(let checkout, let before):
            guard let after = try? await Git(checkout).currentTree() else { return false }
            return after != before
        }
    }

    private func isReadOnlyV2Head(_ id: UUID, jobID: UUID?) -> Bool {
        jobID != nil && hydraOwnedFiles(id).isEmpty
    }

    private func hydraHeadCanStart(_ id: UUID) -> Bool {
        thread(id)?.hydra?.status == .running
    }

    /// Ends a head whose explicit project could not be routed, and tells its lead why.
    /// Does nothing when the head was already stopped or removed.
    @discardableResult
    private func failHydraRoute(_ id: UUID, _ message: String) -> Bool {
        guard hydraHeadCanStart(id), let parentID = thread(id)?.parentThreadID else { return false }
        runtime(for: parentID).appendHydraNote(message, endsStreaming: false)
        finishHydraHead(id, status: .failed, summary: message)
        return false
    }

    /// Same-repo choice: the lead's project, else the project on the repository's main
    /// checkout, else the one added first.
    private func hydraPreferredProject(_ matches: [Project], lead: ChatThread, mainCheckout: String) -> Project? {
        guard !matches.isEmpty else { return nil }
        if let leadProject = matches.first(where: { $0.id == lead.projectID }) { return leadProject }
        if let main = matches.first(where: { HydraPaths.same($0.path, mainCheckout) }) { return main }
        return matches.min { $0.addedAt < $1.addedAt }
    }

    /// The sidebar project an explicit path belongs to, read from the project list after
    /// the git calls return. An unmatched repository stays under the lead’s project.
    private func hydraProject(for identity: HydraGitIdentityReader.Identity, lead: ChatThread, headID: UUID) async -> Project? {
        func choose(from list: [Project], commons: [UUID: String]) -> Project? {
            let exact = list.filter { HydraPaths.same($0.path, identity.checkout) }
            if let chosen = hydraPreferredProject(exact, lead: lead, mainCheckout: identity.mainCheckout) { return chosen }
            let same = list.filter { commons[$0.id] == identity.common }
            return hydraPreferredProject(same, lead: lead, mainCheckout: identity.mainCheckout)
        }

        var commons: [UUID: String] = [:]
        var examined = Set<UUID>()
        while true {
            let unread = projects.filter { !examined.contains($0.id) }
            for project in unread {
                guard hydraHeadCanStart(headID) else { return nil }
                examined.insert(project.id)
                if let common = await HydraGitIdentityReader.read(at: project.path)?.common {
                    commons[project.id] = common
                }
            }
            guard hydraHeadCanStart(headID) else { return nil }
            // New projects can arrive during any git read, including the last one.
            guard projects.allSatisfy({ examined.contains($0.id) }) else { continue }
            if let chosen = choose(from: projects, commons: commons) { return chosen }
            return project(lead.projectID)
        }
    }

    /// Points a head at the project and checkout an explicit path resolved to, before
    /// any copy or provider starts. The landing checkout remains after a copy is released;
    /// a head sent somewhere else does not inherit the parent's worktree.
    private func applyHydraRoute(_ id: UUID, project chosen: Project?, checkout: String, lead: ChatThread) {
        guard let head = thread(id), let parentID = head.parentThreadID, let parent = thread(parentID) else { return }
        let sameProject = chosen?.id == parent.projectID
        let inherited: String?
        if sameProject {
            inherited = hydraCheckout(of: parent)
        } else {
            inherited = chosen?.path
        }
        let differs = inherited.map { !HydraPaths.same($0, checkout) } ?? true
        updateThread(id) { thread in
            thread.projectID = chosen?.id
            if differs {
                thread.worktreePath = nil
                thread.branch = nil
            } else if sameProject {
                thread.worktreePath = parent.worktreePath
                thread.branch = parent.branch
            } else {
                thread.worktreePath = nil
                thread.branch = nil
            }
            if !sameProject || differs, let info = head.hydra, !info.task.isEmpty {
                let folder = sameProject ? URL(fileURLWithPath: checkout).lastPathComponent : (chosen?.name ?? URL(fileURLWithPath: checkout).lastPathComponent)
                var title = "\(info.persona.name) · \(TextCleanup.singleLine(info.task, limit: 60)) · \(folder)"
                if let profile = info.profile { title += " · \(profile)" }
                thread.title = title
            }
        }
        updateHydraHead(id) {
            $0.targetCheckout = checkout
            $0.pendingProjectReference = nil
        }
    }

    /// Resolves an explicit absolute path onto a sidebar project and a working folder.
    /// Missing folders are created only when their parent exists. System folders and the
    /// folders Tivano keeps its own data in (except task-workspaces) are refused. Linked
    /// Git worktrees reuse their repository's project; paths outside every sidebar project
    /// stay under the lead's project and work in place at that path. Home is allowed; owned
    /// files narrow its workplace to their deepest common existing directory.
    private func routeHydraHead(_ id: UUID, reference: String) async -> Bool {
        guard hydraHeadCanStart(id), let head = thread(id), let parentID = head.parentThreadID, let lead = thread(parentID) else { return false }
        let name = head.hydra?.persona.name ?? Chrome.localized("The sub-agent")
        let expanded = (reference as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: no project named %@ is in the sidebar, so %@ did not start."), reference, name))
        }
        var canonical = HydraPaths.canonical(expanded)
        let protected = HydraProtectedPaths()
        let home = protected.home
        // Home holds every protected folder, so it never matches the "contains" rule here;
        // it is judged one owned file at a time below.
        if protected.isProtected(canonical, allowingHome: true, includeSystemRoots: true) {
            return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is a system folder, so %@ did not start."), reference, name))
        }
        if canonical == home {
            let files = hydraOwnedFiles(id)
            for file in files where !Self.hydraOwnedPathIsSafe(file, base: home) {
                return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ lists files outside %@, so %@ did not start."), file, home, name))
            }
            // Each owned path is checked on its own: two files can share home as their
            // folder while one sits in, or contains, a protected folder.
            for file in files {
                let path = URL(fileURLWithPath: home).appendingPathComponent(file).path
                if protected.isProtected(path, allowingHome: false) {
                    return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is a system folder, so %@ did not start."), file, name))
                }
            }
            if let narrowed = Self.hydraOwnedDirectory(files, base: home), narrowed != home {
                canonical = narrowed
                updateHydraHead(id) { $0.filesBase = home }
            }
        }
        if protected.isProtected(canonical, allowingHome: true, includeSystemRoots: true) {
            return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is a system folder, so %@ did not start."), canonical, name))
        }
        let manager = FileManager.default
        var isDir: ObjCBool = false
        if !manager.fileExists(atPath: canonical, isDirectory: &isDir) {
            let parent = URL(fileURLWithPath: canonical).deletingLastPathComponent().path
            var parentIsDir: ObjCBool = false
            guard manager.fileExists(atPath: parent, isDirectory: &parentIsDir), parentIsDir.boolValue else {
                return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is not a folder on this Mac, so %@ did not start."), reference, name))
            }
            do {
                try manager.createDirectory(atPath: canonical, withIntermediateDirectories: false)
                isDir = true
            } catch {
                return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is not a folder on this Mac, so %@ did not start."), reference, name))
            }
        }
        guard isDir.boolValue else {
            return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is not a folder on this Mac, so %@ did not start."), reference, name))
        }
        guard let identity = await HydraGitIdentityReader.read(at: canonical) else {
            guard hydraHeadCanStart(id) else { return false }
            // Git metadata git cannot read is a broken repository, not a plain folder to edit in place.
            var ancestor = URL(fileURLWithPath: canonical, isDirectory: true)
            while true {
                if FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) {
                    return failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ is not a Git checkout Tivano can read, so %@ did not start."), reference, name))
                }
                let parent = ancestor.deletingLastPathComponent()
                if parent.path == ancestor.path { break }
                ancestor = parent
            }
            let listed = projects.filter { HydraPaths.same($0.path, canonical) }
            let chosen = hydraPreferredProject(listed, lead: lead, mainCheckout: canonical)
                ?? project(lead.projectID)
            updateHydraHead(id) { $0.isNonGitCheckout = true }
            applyHydraRoute(id, project: chosen, checkout: canonical, lead: lead)
            return true
        }
        guard hydraHeadCanStart(id) else { return false }
        let chosen = await hydraProject(for: identity, lead: lead, headID: id)
        guard hydraHeadCanStart(id) else { return false }
        updateHydraHead(id) { $0.isNonGitCheckout = false }
        // Preserve the subfolder the head's file list was admitted relative to, without
        // overriding a home-narrowed base set earlier.
        if !HydraPaths.same(canonical, identity.checkout), thread(id)?.hydra?.filesBase == nil {
            updateHydraHead(id) { $0.filesBase = canonical }
        }
        applyHydraRoute(id, project: chosen, checkout: identity.checkout, lead: lead)
        return true
    }

    // MARK: - Sending heads out

    /// Sends out a head with a session of its own, on the pair's model and effort. With
    /// isolation on and a git repository to copy, the head first gets a worktree of its
    /// own, made as it is from the checkout of the project the delegation names (the
    /// lead's own when it names none); otherwise it works in that checkout itself.
    /// `brief` writes the prompt once it is known where the head works. A `profile`
    /// naming one of the pair's head profiles runs the head on that profile's model,
    /// effort and provider instead of the pair's shared worker fields.
    @discardableResult
    func spawnTivanoHead(
        from parentID: UUID,
        task: String,
        origin: HydraHeadInfo.Origin,
        attachments: [Attachment] = [],
        batchID: UUID? = nil,
        preferredIndex: Int? = nil,
        project: String? = nil,
        profile: String? = nil,
        castProfile: HydraHeadProfile? = nil,
        chimeraPresetID: UUID? = nil,
        job: HydraJobStamp? = nil,
        brief: @escaping @Sendable (HydraPersona, HydraPrompts.Workplace) -> String
    ) -> ChatThread? {
        guard let head = insertHydraHead(from: parentID, task: task, origin: origin, batchID: batchID, preferredIndex: preferredIndex, project: project, profile: profile, castProfile: castProfile, chimeraPresetID: chimeraPresetID, job: job) else { return nil }
        startHydraWatchdog()
        let route = hydraRouteReference(project)
        Task { await startTivanoHead(head.id, route: route, attachments: attachments, brief: brief) }
        return head
    }

    private func insertHydraHead(
        from parentID: UUID,
        task: String,
        origin: HydraHeadInfo.Origin,
        batchID: UUID?,
        preferredIndex: Int? = nil,
        project: String? = nil,
        profile: String? = nil,
        castProfile: HydraHeadProfile? = nil,
        chimeraPresetID: UUID? = nil,
        job: HydraJobStamp? = nil
    ) -> ChatThread? {
        guard let parent = thread(parentID), beginThreadTurn(parentID) else { return nil }
        // A lead with no heads left starts the roster over. The count would otherwise
        // climb for the life of the chat, and a lead that has sent out twenty-five heads
        // over a morning would name its next one "Hank 2" with one head in the panel.
        let team = hydraTeam(of: parentID)
        let sequential = team.isEmpty ? 0 : parent.hydraSpawnCount
        // A delegation that announced its head by name is authoritative: the spawned head
        // carries exactly the announced roster name, so "Sent Gus" never spawns Otto.
        // Two heads sharing one index would merge each other's reports, so a name a
        // finished head of the team already carries goes to the next round of that name
        // ("Tova" is done, so this one is "Tova 2"), and a name a head still at work
        // carries, or an unknown one, falls back to the next free head in order. The team
        // counts finished heads too, so the fallback skips every index a pinned head ever
        // took: the counter alone would name a second Tova. The spawn count moves past
        // the index the fallback used, and by one for a pin, so ordering and future
        // names never shift for a pin: "Gus" on a fresh team does not make the next head
        // "Ezra 2".
        let taken = Set(team.compactMap { $0.hydra?.index })
        let rounds = HydraRoster.personas.count
        var pinned: Int?
        if let base = preferredIndex, base >= 0 {
            var candidate = base
            while taken.contains(candidate), team.contains(where: { $0.hydra?.index == candidate && $0.hydra?.isFinished == true }) {
                candidate += rounds
            }
            if !taken.contains(candidate) { pinned = candidate }
        }
        var fallback = sequential
        while taken.contains(fallback) { fallback += 1 }
        let index = pinned ?? fallback
        let nextSpawnCount = max((pinned == nil ? index : sequential) + 1, parent.hydraSpawnCount + 1)
        let launch = hydraLaunch(for: parent)
        // A delegation routed to one of the pair's head profiles runs on that profile's
        // model, effort and provider instead of the pair's shared worker fields; an
        // unknown profile name falls back to the shared fields, like an unrouted one.
        let routed = castProfile ?? profile.flatMap { launch?.profile(named: $0) }
        let persona = HydraRoster.persona(at: index)
        // A name hits now. An absolute path, or a name that hits nothing, waits for the
        // startup task: git has to say which checkout it is before the head is given a
        // project, and the parent's worktree must not be copied on ahead of that.
        let named = project.flatMap(hydraNamedProject)
        let needsRoute = hydraRouteReference(project) != nil
        let target = named ?? self.project(parent.projectID)
        let sameProject = target?.id == parent.projectID

        // A head goes out on the pair's heads' provider, which may not be the lead's: there
        // it runs the pair's model or that provider's default, and the lead's model and
        // effort mean nothing to it.
        let headsProvider = routed?.provider ?? launch?.headsProvider ?? parent.provider
        let elsewhere = headsProvider != parent.provider
        let resolvedModel: String? = castProfile != nil ? (routed?.model ?? providers.defaultModel(for: headsProvider)?.id)
            : routed?.model ?? launch?.workerModel ?? (elsewhere ? providers.defaultModel(for: headsProvider)?.id : parent.model)
        let rawEffort: String? = castProfile != nil ? routed?.effort
            : routed?.effort ?? launch?.workerEffort ?? (elsewhere ? nil : parent.effort)
        let resolvedEffort: String? = if let candidate = rawEffort, let option = providers.model(resolvedModel, for: headsProvider) {
            option.efforts.contains(candidate) ? candidate : nil
        } else {
            rawEffort
        }
        var head = ChatThread(
            projectID: target?.id ?? parent.projectID,
            provider: headsProvider,
            // A Chimera pick left on the default means the provider's default, not the pair's or the lead's.
            model: resolvedModel,
            effort: resolvedEffort,
            // A Tivano-run head works in its own copy under a brief that forbids git and
            // build-output work, and its landing is a patch the lead reviews: nobody sits
            // at its chat to answer a permission prompt, so it runs with full access. Left
            // on the lead's supervised mode, a head stalled on its first gated tool until
            // the watchdog stopped it.
            runtimeMode: .fullAccess,
            fastMode: false
        )
        if headsProvider == launch?.headsProvider { head.dshMode = launch?.workerDshMode }
        head.parentThreadID = parentID
        head.isInPanel = true
        head.worktreePath = needsRoute ? nil : (sameProject ? parent.worktreePath : nil)
        head.branch = needsRoute ? nil : (sameProject ? parent.branch : nil)
        if task.isEmpty {
            head.title = persona.name
        } else if !sameProject, let target {
            head.title = "\(persona.name) · \(TextCleanup.singleLine(task, limit: 60)) · \(target.name)"
        } else {
            head.title = "\(persona.name) · \(TextCleanup.singleLine(task, limit: 60))"
        }
        // A routed head wears its profile in the title: "Hank · audit the parser · deep".
        if let routed { head.title += " · \(routed.name)" }
        head.hasCustomTitle = true
        var info = HydraHeadInfo(index: index, task: task, kind: .tivano, origin: origin)
        info.tracksProviderHistory = true
        info.profile = routed?.name
        info.chimeraPresetID = chimeraPresetID
        info.batchID = batchID
        info.pendingProjectReference = needsRoute ? project : nil
        info.canStop = true
        if let job {
            info.jobID = job.jobID
        } else if let job = openHydraJob(of: parentID) {
            info.jobID = job.id
        }
        head.hydra = info
        insertThread(head)
        updateThread(parentID) { parent in
            parent.hydraSpawnCount = nextSpawnCount
            if let jobID = info.jobID,
               let jobIndex = parent.hydraJobs.firstIndex(where: { $0.id == jobID }) {
                parent.hydraJobs[jobIndex].heads.append(HydraJobHeadRecord(
                    headID: head.id,
                    name: info.persona.name,
                    provider: head.provider.rawValue,
                    model: head.model,
                    effort: head.effort
                ))
            }
        }
        runtime(for: head.id).hydraStartupPending = true

        // A new head takes the stage and, unless panels are off, brings the panel back.
        let leadRuntime = runtime(for: parentID)
        if settings.hydraAutoOpensPanels {
            leadRuntime.isHydraPanelHidden = false
        }
        leadRuntime.hydraSelectedHeadID = head.id
        return head
    }

    /// Gives a Tivano-run head its copy of the checkout, then its brief. An explicit
    /// path is routed here, before the copy and before the provider, so a stop or a
    /// delete during that read never starts the head.
    private func startTivanoHead(_ id: UUID, route: String?, attachments: [Attachment], brief: @Sendable (HydraPersona, HydraPrompts.Workplace) -> String) async {
        var briefSent = false
        defer {
            if !briefSent { existingRuntime(for: id)?.hydraStartupPending = false }
        }
        if let route {
            guard await routeHydraHead(id, reference: route) else { return }
        }
        guard let head = thread(id), let info = head.hydra, info.status == .running,
              let parentID = head.parentThreadID, let lead = thread(parentID) else { return }
        guard let checkout = hydraCheckout(of: head, lead: lead) else {
            failHydraRoute(id, String(format: Chrome.localized("Sub-agents: %@ did not start because its checkout could not be read."), info.persona.name))
            return
        }
        do {
            _ = try ensureExecutionDirectory(for: lead)
        } catch {
            failHydraRoute(id, error.localizedDescription)
            return
        }
        updateHydraHead(id) { $0.targetCheckout = checkout }
        // A v2 head working in a checkout the job has no base for yet records that base
        // before any work goes in, so the review diffs only what the job did there.
        if let jobID = info.jobID, let leadID = head.parentThreadID,
           thread(leadID)?.hydraJobs.first(where: { $0.id == jobID })?.baseTrees?[checkout] == nil,
           let tree = try? await Git(checkout).currentTree() {
            updateHydraJob(jobID, of: leadID) { job in
                if job.baseTrees?[checkout] == nil { job.baseTrees = (job.baseTrees ?? [:]).merging([checkout: tree]) { old, _ in old } }
            }
        }
        // A head on another provider than its lead, with no model chosen for it, runs that
        // provider's default: the catalogue it comes from may not have loaded yet.
        if head.provider != lead.provider, head.model == nil {
            await providers.loadCatalog(head.provider)
            if let model = providers.defaultModel(for: head.provider)?.id {
                updateThread(id) { $0.model = model }
            }
        }
        guard thread(id)?.hydra?.status == .running else { return }
        if thread(id)?.hydra?.isNonGitCheckout == nil {
            let identity = await HydraGitIdentityReader.read(at: checkout)
            updateHydraHead(id) { $0.isNonGitCheckout = identity == nil }
        }
        let readOnlyHead = isReadOnlyV2Head(id, jobID: info.jobID)
        if !readOnlyHead, thread(id)?.hydra?.isNonGitCheckout == true {
            await prepareHydraBackup(id, checkout: checkout)
        }
        guard hydraHeadCanStart(id) else { return }
        var workplace = HydraPrompts.Workplace.shared(path: checkout, filesBase: thread(id)?.hydra?.filesBase, isNonGit: thread(id)?.hydra?.isNonGitCheckout == true)
        if !readOnlyHead, thread(id)?.hydra?.isNonGitCheckout != true, settings.hydraIsolateHeads, let copy = await makeHydraCopy(for: head, of: checkout) {
            updateThread(id) {
                $0.worktreePath = copy.path
                $0.branch = nil
            }
            updateHydraHead(id) { $0.baseTree = copy.tree }
            workplace = .ownCopy(path: copy.path)
        } else if !readOnlyHead, thread(id)?.hydra?.isNonGitCheckout != true {
            await recordSharedHydraBaseline(for: id, checkout: checkout, files: hydraOwnedFiles(id))
        }
        // Stopped while its copy was being made: it never starts.
        guard thread(id)?.hydra?.status == .running else { return }
        let headRuntime = runtime(for: id)
        // The brief goes out now, so the head's execution begins now: whatever it waited
        // for before this (a slot, a queue, a copy of the checkout) is not its work. An
        // earlier interval is cleared, so a head steered on for another turn is timed on
        // this one.
        updateHydraHead(id) {
            $0.executionStartedAt = .now
            $0.executionFinishedAt = nil
        }
        var headBrief = brief(info.persona, workplace)
        if case .ownCopy(let path) = workplace, let filesBase = thread(id)?.hydra?.filesBase {
            headBrief += "\n\nPaths in your file list and the team split are relative to \(filesBase). Your copy at \(path) corresponds to \(checkout): resolve each listed path against \(filesBase), then use its path relative to \(checkout) inside your copy. Change files only inside your copy."
        }
        if let jobID = info.jobID {
            updateHydraJob(jobID, of: parentID) { job in
                guard let index = job.heads.firstIndex(where: { $0.headID == id }) else { return }
                job.heads[index].briefChars = headBrief.count
            }
        }
        headRuntime.sendHydraBrief(headBrief, attachments: attachments)
        briefSent = true
    }

    /// A worktree for `head` holding the checkout exactly as it is, uncommitted and
    /// untracked work included: a tree of the working files, committed on top of HEAD
    /// where no branch will ever see it, and checked out detached. Nil where the project
    /// cannot be copied (no git, no commits yet) or git refuses; the head then works in
    /// the checkout itself.
    func makeHydraCopy(for head: ChatThread, of checkout: String) async -> (path: String, tree: String)? {
        guard let info = head.hydra else { return nil }
        // A head's work landing in the checkout right now finishes first, so the copy
        // starts from the checkout whole rather than half-way through a patch.
        if let parentID = head.parentThreadID { await existingRuntime(for: parentID)?.hydraLanding?.value }
        let git = Git(checkout)
        guard await git.isRepository(), await git.hasCommits() else { return nil }
        let folder = (project(head.projectID)?.name ?? "task").replacingOccurrences(of: " ", with: "-").lowercased()
        let name = info.persona.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let suffix = String(head.id.uuidString.lowercased().prefix(8))
        let path = Storage.worktreesDirectory.appendingPathComponent("\(folder)-\(name)-\(suffix)").path
        do {
            // Another chat's head may be landing in this checkout: landings hold the lease
            // exclusively, so a copy never starts from half-applied files. Copies only read
            // the checkout and add their own worktree, so they share the lease.
            let lease = try await git.repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            // The heads of one delegation block start within milliseconds of each other
            // and want the same checkout, so they share one capture of it (see
            // `HydraTreeCache`); only the worktree itself is made per head.
            let capture = try await HydraTreeCache.capture(of: checkout, with: git)
            // A head's copy is short-lived: it gets no file watch of its own and its tree
            // is captured on demand, so a hundred copies don't evict the user's checkouts.
            WorkingTreeWatch.markEphemeral(URL(fileURLWithPath: path))
            try await git.addDetachedWorktree(at: path, commit: capture.commit)
            return (path, capture.tree)
        } catch {
            WorkingTreeWatch.unmarkEphemeral(URL(fileURLWithPath: path))
            try? FileManager.default.removeItem(atPath: path)
            return nil
        }
    }

    func updateHydraHead(_ id: UUID, _ change: (inout HydraHeadInfo) -> Void) {
        var startedRunning = false
        updateThread(id) { thread in
            guard var info = thread.hydra else { return }
            change(&info)
            if info.status == .running { info.stopReason = nil }
            thread.hydra = info
            if info.kind == .tivano && info.status == .running { startedRunning = true }
        }
        if startedRunning { startHydraWatchdog() }
    }

    // MARK: - Reporting back

    func hydraHeadStartedWaiting(_ id: UUID) {
        guard let head = thread(id), head.isHydraHead, let info = head.hydra,
              let parentID = head.parentThreadID,
              let leadRuntime = existingRuntime(for: parentID) else { return }
        let name = info.persona.name
        leadRuntime.appendHydraNote(String(
            format: AppText.localized("%@ is waiting for your answer. Open it from the sub-agents panel to reply."),
            name
        ), endsStreaming: false)
    }

    /// Lets a finished head's runtime go, in the panel or out of it. The first try comes as
    /// the panel clears; a save still being written or a session still stopping refuses
    /// it, so it is tried again a few times. What is held longer than that falls to the
    /// capacity sweep. Finishing again starts over, with one task per head.
    private func scheduleFinishedHeadRelease(_ id: UUID) {
        finishedHeadReleases[id]?.cancel()
        finishedHeadReleases[id] = Task { @MainActor [weak self] in
            for delay in [HydraPanel.finishHold + 0.2, 2, 5, 15, 60] {
                try? await Task.sleep(for: .seconds(delay))
                // Cancelled means replaced or deleted: the entry is no longer this task's.
                guard !Task.isCancelled else { return }
                guard let self, self.existingRuntime(for: id) != nil,
                      self.thread(id)?.hydra?.isFinished == true else { break }
                if self.releaseIdleRuntime(id) { break }
            }
            self?.finishedHeadReleases[id] = nil
        }
    }

    /// A head is done: its status and report land on it, and its lead hears about it. The
    /// report is relayed by the lead's runtime, which waits for the rest of a batch.
    func finishHydraHead(_ id: UUID, status: TurnStatus, summary: String?, landing: HydraLanding? = nil, startupFailure: Bool = false, changedInPlace: Bool = false, preparsedNotes: HydraReportNotes?? = nil) {
        guard let head = thread(id), let info = head.hydra, !info.isFinished else { return }
        HydraSharedBaselines.baselines[id] = nil
        // A head the watchdog stopped tells its lead why, ahead of whatever it had said.
        var summary = summary
        let abandoned = HydraWatchdog.abandonedHeadIDs.remove(id) != nil
        let silentThinking = HydraWatchdog.silentThinkingHeadIDs.remove(id) != nil
        let stalled = HydraWatchdog.stalledHeadIDs.remove(id) != nil && status == .interrupted
        let lastOutput = HydraWatchdog.stalledLastOutput.removeValue(forKey: id)
        let lastWarning = HydraWatchdog.stalledLastWarning.removeValue(forKey: id)
        if stalled {
            summary = [HydraWatchdog.stopNote(lastOutput: lastOutput, lastWarning: lastWarning, abandoned: abandoned, silentThinking: silentThinking), summary ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        if status != .running { hydraHeadRetries[id] = nil }
        if status == .completed { HydraWatchdog.transientRetries[id] = nil }
        let live = existingRuntime(for: id)
        let budget = (live?.consumeHeadBudgetStop() ?? false) && !stalled && status == .interrupted
        let outcome: HydraHeadInfo.Status = switch status {
        case .completed: .completed
        case .failed: .failed
        case .interrupted: .stopped
        case .running: .running
        }
        HydraWatchdog.labelled.remove(id)
        if status != .completed {
            live?.hydraActivity = nil
            live?.hydraThinkingLabel = nil
        } else if let live, live.hydraThinking {
            live.hydraActivity = nil
            live.hydraThinkingLabel = nil
        }
        let reportNotes: HydraReportNotes?
        if info.jobID != nil && status == .completed {
            if let preparsedNotes {
                reportNotes = preparsedNotes
            } else {
                reportNotes = HydraReportNotes.parse(summary ?? "")
            }
        } else {
            reportNotes = nil
        }
        // The progress the head reported while it ran lands on the record now, once.
        updateHydraHead(id) {
            $0.status = outcome
            $0.stopReason = stalled ? .stalled : (budget ? .budget : nil)
            $0.summary = summary ?? $0.summary
            $0.finishedAt = .now
            if info.jobID != nil { $0.reportNotes = reportNotes }
            if let landing { $0.landing = landing }
            if status != .completed { $0.activity = nil }
            if let live {
                if let activity = live.hydraActivity { $0.activity = activity }
                $0.toolCalls = max($0.toolCalls, live.hydraToolCalls)
                $0.tokens = max($0.tokens, live.hydraTokens)
            }
        }
        // Keep the finish visible briefly, then clear the panel only if the head is
        // still finished. Running heads stay put.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(HydraPanel.finishHold + 0.2))
            guard let self, let head = self.thread(id), head.isInPanel, head.hydra?.isFinished == true else { return }
            self.updateThread(id) { $0.isInPanel = false }
            if let parentID = head.parentThreadID {
                let leadRuntime = self.runtime(for: parentID)
                if leadRuntime.hydraSelectedHeadID == id { leadRuntime.hydraSelectedHeadID = nil }
                leadRuntime.hydraPoppedHeadIDs.removeAll { $0 == id }
                leadRuntime.panelStackOrder.removeAll { $0 == .popped(id) }
            }
        }
        scheduleFinishedHeadRelease(id)
        guard let parentID = head.parentThreadID, let finished = thread(id)?.hydra else { return }
        if let jobID = finished.jobID {
            let seconds = finished.executionStartedAt.flatMap { started in
                finished.executionFinishedAt.map { $0.timeIntervalSince(started) }
            }
            updateHydraJob(jobID, of: parentID) { job in
                guard let index = job.heads.firstIndex(where: { $0.headID == id }) else { return }
                job.heads[index].status = outcome
                job.heads[index].seconds = seconds
                if let landing {
                    job.heads[index].landedFiles = landing.landed ? landing.files.count : 0
                    job.heads[index].conflicts = landing.conflicts.count
                }
                job.heads[index].notes = reportNotes
                job.heads[index].followedReportFormat = status == .completed ? reportNotes != nil : nil
            }
        }
        let leadRuntime = runtime(for: parentID)
        let copyPath = finished.hasOwnCopy ? thread(id)?.worktreePath : nil
        let readOnly = finished.jobID != nil && !finished.hasOwnCopy && finished.backupPath == nil && hydraOwnedFiles(id).isEmpty
        if copyPath == nil, finished.backupPath != nil {
            // Reading the diff of an in-place head's backed-up files is disk work, so its
            // report reaches the lead once that is done.
            let spoken = summary
            Task {
                let backup = await Self.hydraBackupOutcome(finished)
                let report = [spoken, backup.report].compactMap { $0 }.joined(separator: "\n\n")
                leadRuntime.hydraHeadFinished(head.id, info: finished, status: outcome, summary: report, landing: landing, copyPath: copyPath,
                                               provider: head.provider.displayName, startupFailure: outcome == .failed && startupFailure,
                                               readOnly: readOnly, changedInPlace: outcome == .completed && backup.changedFiles)
            }
        } else {
            leadRuntime.hydraHeadFinished(head.id, info: finished, status: outcome, summary: summary, landing: landing, copyPath: copyPath,
                                           provider: head.provider.displayName, startupFailure: outcome == .failed && startupFailure,
                                           readOnly: readOnly, changedInPlace: outcome == .completed && changedInPlace)
        }
        // A completed v1 copy goes back once the lead has the report; a v2 copy stays for
        // continuations until its job settles. Late heads of a closed job release now,
        // since no settlement remains to release them. Other stopped or failed heads keep
        // their copies until cleared by hand or steered on for another turn.
        let jobAlreadyClosed = finished.jobID.map { jobID in
            thread(parentID)?.hydraJobs.contains { $0.id == jobID && $0.finishedAt != nil } == true
        } == true
        if (outcome == .completed && finished.jobID == nil) || (finished.isFinished && jobAlreadyClosed) {
            releaseHydraCopy(of: id)
        }
    }

    /// A Tivano-run head's turn ended: its last reply is its report, and the work in its
    /// copy lands in the lead's checkout before the lead hears of it.
    func hydraHeadTurnFinished(_ head: ChatThread, status: TurnStatus) {
        guard let info = head.hydra, info.kind == .tivano else { return }
        // The turn is over, whatever it did: the time its execution took is readable now,
        // apart from the wait in front of the landing that follows.
        updateHydraHead(head.id) { $0.executionFinishedAt = .now }
        let headRuntime = existingRuntime(for: head.id)
        // The turn that just closed. A failure is read against it alone, so an error an
        // earlier turn left behind can never be reported as this one's cause.
        let turnID = headRuntime?.turns.last(where: { $0.completedAt != nil })?.id
        // The error this turn itself recorded. Only an error-level notice in the current
        // turn counts: a warning, a note, or tool output is no failure cause.
        let error: String? = if let headRuntime, let turnID {
            headRuntime.entries.last(where: { entry in
                guard entry.turnID == turnID, case .notice(let note) = entry.item.content else { return false }
                return note.level == .error
            }).flatMap { entry -> String? in
                guard case .notice(let note) = entry.item.content else { return nil }
                return note.message
            }
        } else { nil }
        // A failed turn's prose and a completed job report come from this turn alone;
        // heads without a job keep the previous last-reply behavior.
        let spoken = headRuntime?.entries.last(where: { entry in
            guard case .assistant(let message) = entry.item.content else { return false }
            if status == .failed || (info.jobID != nil && status == .completed) {
                return turnID != nil && entry.turnID == turnID && message.text.contains(where: { !$0.isWhitespace })
            }
            return true
        })
            .flatMap { entry -> String? in
                guard case .assistant(let message) = entry.item.content else { return nil }
                return message.text
            } ?? ""
        let baseReport = status == .failed ? Self.failedTurnReport(error: error, partial: spoken) : spoken
        // Failed with an error of its own before a tool ran or a word was said, in this turn
        // or a retried one: nothing about the brief was reached, so the provider is at fault.
        let startupFailure = status == .failed && error != nil && !Self.isTransientFailure(error ?? "")
            && !spoken.contains(where: { !$0.isWhitespace }) && headRuntime?.entries.contains(where: { entry in
                if entry.kind == .tool { return true }
                guard case .assistant(let message) = entry.item.content else { return false }
                return message.text.contains(where: { !$0.isWhitespace })
            }) == false
        if let headRuntime {
            let tools = headRuntime.entries.count { $0.kind == .tool }
            updateHydraHead(head.id) { $0.toolCalls = tools }
        }
        // An API session is memory only, and keeping it is what lets the head be steered
        // on with its brief and its work still in mind. Normally a process goes now;
        // an eligible Codex completion keeps its exact session through landing/archive.
        // Setting off, failed turns and retry paths retain the immediate-stop behavior.
        let historySession = status == .completed ? headRuntime?.retainCodexHeadSessionForHistory() : nil
        // Commands a stop already killed with the session are this report's too: the interrupt
        // watchdog lets the session go before the turn is finalized, emptying the list below.
        let stoppedWithTurn = headRuntime?.takeBackgroundTasksStopped() ?? []
        let stoppedBackgroundTasks: [String]
        if !head.provider.isAPIKeyBased, historySession == nil, let headRuntime {
            stoppedBackgroundTasks = stoppedWithTurn + headRuntime.backgroundTasks.filter { !stoppedWithTurn.contains($0) }
            headRuntime.stopHeadSessionAfterProviderHistory()
        } else {
            stoppedBackgroundTasks = stoppedWithTurn
        }
        // A Tivano Code head resumes from its session file, so its session goes too (it reports no background commands).
        if head.provider.isAPIKeyBased, historySession == nil { headRuntime?.stopHeadSessionAfterProviderHistory() }
        let report = stoppedBackgroundTasks.isEmpty
            ? baseReport
            : baseReport + "\n\n[Tivano] Background commands this sub-agent left running were stopped when it finished: \(stoppedBackgroundTasks.joined(separator: ", ")). Their results are missing; rerun them if they matter."
        // A transient agy failure keeps the head and its batch pending while the same provider
        // conversation resumes. Only exhaustion or a refused continuation reports the failure.
        if status == .failed, head.provider == .antigravity, info.status == .running,
           let error, AntigravitySession.isTransientFailure(error),
           let sessionID = head.providerSessionID, !sessionID.trimmed.isEmpty,
           !HydraWatchdog.abandonedHeadIDs.contains(head.id),
           let headRuntime, let turnID,
           HydraWatchdog.transientRetries[head.id, default: 0] < AutoContinue.transientRetryLimit {
            let attempt = HydraWatchdog.transientRetries[head.id, default: 0] + 1
            HydraWatchdog.transientRetries[head.id] = attempt
            let delay = attempt == 1 ? 3 : 9
            updateHydraHead(head.id) {
                $0.status = .running
                $0.finishedAt = nil
            }
            headRuntime.appendNotice(.info, String(
                format: Chrome.localized("Antigravity sub-agent %@ lost its connection; continuing the same conversation in %lld s (attempt %lld of %lld)…"),
                info.displayName, Int64(delay), Int64(attempt), Int64(AutoContinue.transientRetryLimit)
            ))
            HydraWatchdog.stalledHeadIDs.remove(head.id)
            HydraWatchdog.silentThinkingHeadIDs.remove(head.id)
            HydraWatchdog.stalledLastOutput[head.id] = nil
            HydraWatchdog.stalledLastWarning[head.id] = nil
            if headRuntime.hydraThinking {
                headRuntime.hydraActivity = nil
                headRuntime.hydraThinkingLabel = nil
            }
            headRuntime.resetHydraWatchdogClocks()
            HydraWatchdog.log.info("Retrying transient Antigravity failure for head \(head.id.uuidString, privacy: .public), attempt \(attempt)")
            let retryTask = Task { @MainActor [weak self] in
                defer { HydraWatchdog.transientRetryTasks[head.id] = nil }
                guard let self else { return }
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled {
                    // Closing a job cancels its waits; a head not already stopped or released
                    // still owes its lead the failure that could not be retried.
                    if let current = self.thread(head.id), current.hydra?.status == .running,
                       let parentID = current.parentThreadID, let jobID = current.hydra?.jobID,
                       self.openHydraJob(of: parentID)?.id != jobID {
                        self.finishHydraHead(head.id, status: .failed, summary: report, startupFailure: startupFailure)
                    }
                    return
                }
                guard let current = self.thread(head.id), let currentInfo = current.hydra,
                      currentInfo.status == .running,
                      current.providerSessionID?.trimmed.isEmpty == false,
                      !HydraWatchdog.abandonedHeadIDs.contains(head.id),
                      !self.hydraCopiesReleasing.contains(head.id),
                      !currentInfo.hasOwnCopy || current.worktreePath != nil,
                      let currentRuntime = self.existingRuntime(for: head.id), !currentRuntime.isRunning else { return }
                if let jobID = currentInfo.jobID {
                    guard let parentID = current.parentThreadID,
                          self.openHydraJob(of: parentID)?.id == jobID else {
                        self.finishHydraHead(head.id, status: .failed, summary: report, startupFailure: startupFailure)
                        return
                    }
                }
                currentRuntime.resetHydraWatchdogClocks()
                guard currentRuntime.sendContinuation(after: turnID, text: AutoContinue.failedTurnContinueMessage, preservesHeadTiming: true) else {
                    self.finishHydraHead(head.id, status: .failed, summary: report, startupFailure: startupFailure)
                    return
                }
                self.updateHydraHead(head.id) { $0.executionFinishedAt = nil }
            }
            HydraWatchdog.transientRetryTasks[head.id] = retryTask
            return
        }
        // A head that died at the door, before a tool ran (the agent's own store locked
        // while several started at once, or its process gone before a word), is started
        // again on its brief after a short jittered pause rather than reported as failed:
        // the lead never hears of a head that only stumbled on the way out. Four more goes,
        // then it reports the failure.
        // Classified on the turn's error, never on the prose it left behind: a head that
        // did say something before it fell over is past the door, and partial output is
        // no launch failure.
        if status == .failed, Self.isLaunchFailure(error ?? ""), let headRuntime,
           headRuntime.entries.contains(where: { $0.kind == .tool }) == false,
           hydraHeadRetries[head.id, default: 0] < 4,
           let brief = headRuntime.entries.first(where: { $0.kind == .user }).flatMap({ entry -> String? in
               guard case .user(let message) = entry.item.content else { return nil }
               return message.text
           }) {
            hydraHeadRetries[head.id, default: 0] += 1
            let attempt = hydraHeadRetries[head.id, default: 0]
            let jitter = Double.random(in: 0.15...0.75)
            let pause = Double(attempt) * 1.5 + Double(info.index % 6) * 0.45 + jitter
            Task {
                try? await Task.sleep(for: .seconds(pause))
                // Stopped from the panel, or steered on by hand, meanwhile: leave it.
                guard let headRuntime = existingRuntime(for: head.id), !headRuntime.isRunning,
                      thread(head.id)?.hydra?.status == .running else { return }
                headRuntime.draft = ComposerDraft(text: brief, attachments: [])
                headRuntime.send(preservesHeadTiming: true)
            }
            return
        }
        // An Antigravity head the watchdog stopped has a model stream that went quiet
        // (`agy` retries on its own after "stream idle timeout" and may never answer): it
        // is asked to carry on, once, rather than reported as stalled. The session itself
        // is gone by now, but the conversation id stays on the thread, so the next launch
        // resumes the same conversation with `--conversation`. A stop from the panel never
        // gets here (`stopHydraHead` drops the stall mark), and a second stall is final.
        // An abandoned stop is final too, rather than resumed with the 10-minute message.
        if status == .interrupted, head.provider == .antigravity, let headRuntime, headRuntime.hydraEditCount == 0,
           HydraWatchdog.stalledHeadIDs.contains(head.id), !HydraWatchdog.abandonedHeadIDs.contains(head.id),
           !HydraWatchdog.silentThinkingHeadIDs.contains(head.id),
           !HydraWatchdog.resumedHeadIDs.contains(head.id) {
            HydraWatchdog.resumedHeadIDs.insert(head.id)
            HydraWatchdog.stalledHeadIDs.remove(head.id)
            HydraWatchdog.silentThinkingHeadIDs.remove(head.id)
            HydraWatchdog.stalledLastOutput[head.id] = nil
            HydraWatchdog.stalledLastWarning[head.id] = nil
            if headRuntime.hydraThinking {
                headRuntime.hydraActivity = nil
                headRuntime.hydraThinkingLabel = nil
            }
            HydraWatchdog.log.info("Resuming stalled head \(head.id.uuidString, privacy: .public) once")
            let pause = 3 + Double(info.index % 4) * 0.5
            Task {
                try? await Task.sleep(for: .seconds(pause))
                // Stopped from the panel, or steered on by hand, meanwhile: leave it.
                guard let headRuntime = existingRuntime(for: head.id), !headRuntime.isRunning,
                      thread(head.id)?.hydra?.status == .running else { return }
                // Whatever the user had begun typing in the head's box stays theirs.
                let typed = headRuntime.draft
                headRuntime.draft = ComposerDraft(text: Chrome.localized("Your last request got no answer from the model and was stopped after 10 minutes. Continue the task from where you were."), attachments: [])
                // The quiet that got it stopped is over: without this the next look sees
                // the old idle time and stops the resumed turn at once.
                headRuntime.resetHydraWatchdogClocks()
                headRuntime.send(preservesHeadTiming: true)
                // `send()` empties the draft once it takes the message. Still there means it
                // turned the message away, so the head reports its stall now rather than
                // sitting "running" with no turn.
                let refused = !headRuntime.draft.isEmpty
                headRuntime.draft = typed
                if refused, let stopped = thread(head.id) {
                    HydraWatchdog.stalledHeadIDs.insert(head.id)
                    hydraHeadTurnFinished(stopped, status: .interrupted)
                }
            }
            return
        }
        Task {
            defer {
                if let headRuntime, let historySession {
                    Task { await headRuntime.stopCompletedCodexHeadSession(historySession) }
                }
            }
            // Only finished work lands: a stopped or failed head keeps its half-done edits
            // in its copy, where a later turn can carry on from them.
            var landing: HydraLanding?
            var changedInPlace = false
            if status == .completed, thread(head.id)?.hydra?.hasOwnCopy == true {
                landing = await landHydraHead(head.id)
            } else if status == .completed {
                changedInPlace = await sharedHydraChangedInPlace(head.id)
            }
            var preparsedNotes: HydraReportNotes?? = nil
            if status == .completed, info.jobID != nil, !Task.isCancelled {
                let parsed: HydraReportNotes?
                if report.utf8.count > 4096 {
                    parsed = await Task.detached(priority: .utility) {
                        HydraReportNotes.parse(report)
                    }.value
                } else {
                    parsed = HydraReportNotes.parse(report)
                }
                preparsedNotes = .some(parsed)
            }
            // Landing takes seconds, and minutes behind a queue or a lead mid-turn. The
            // user may have steered the head on from the panel in that time: it is at work
            // again, so it is not finished. Marking it so would hand the lead a report for
            // a turn still running and give back the copy the head's tools are writing
            // into. It reports again when this new turn ends.
            guard !Task.isCancelled, existingRuntime(for: head.id)?.isRunning != true else { return }
            // The head reported; a report arriving on an already-finished head (the user
            // steered it on from the panel) goes to the lead as a fresh one.
            if thread(head.id)?.hydra?.isFinished == true { updateHydraHead(head.id) { $0.status = .running } }
            finishHydraHead(head.id, status: status, summary: report, landing: landing, startupFailure: startupFailure, changedInPlace: changedInPlace, preparsedNotes: preparsedNotes)
            if let headRuntime, let historySession {
                headRuntime.archiveCodexHeadHistory(completion: historySession)
            }
        }
    }

    /// What the lead hears of a head's failed turn: the error the turn recorded, ahead of
    /// anything the head managed to say. Its prose is named as partial output rather than
    /// passed off as the finished report, and a turn that recorded no error says so.
    private static func failedTurnReport(error: String?, partial: String) -> String {
        var parts = [error ?? Chrome.localized("The turn failed without a recorded error.")]
        let partial = partial.trimmed
        if !partial.isEmpty { parts.append(String(format: Chrome.localized("Partial output before the failure:\n\n%@"), partial)) }
        return parts.joined(separator: "\n\n")
    }

    /// Whether a head's failure report is the agent failing to get going at all, rather
    /// than anything about the task: its store locked, no session, or the process gone.
    private static func isLaunchFailure(_ report: String) -> Bool {
        let text = report.lowercased()
        return ["database is locked", "database locked", "sqlite_busy", "did not start a session", "the agent exited", "stopped unexpectedly"]
            .contains { text.contains($0) }
    }

    /// Whether a failure is likely to clear on its own, rather than showing that the
    /// provider cannot start the head at all.
    private static func isTransientFailure(_ error: String) -> Bool {
        let text = error.lowercased()
        return [
            "rate limit", "rate-limit", "ratelimit", "429", "too many requests", "overloaded",
            "try again", "timed out", "timeout", "network", "connection", "offline",
            "503", "502", "500", "504", "service unavailable", "bad gateway",
            "temporarily", "usage limit", "quota", "econnreset", "enotfound", "socket",
        ].contains { text.contains($0) }
    }

    /// Carries what changed in a head's copy since its base into the lead's checkout: the
    /// patch between the two trees, applied there, three-way where the checkout has moved
    /// on. What lands moves the base forward, so a head steered on later lands only what
    /// is new; a patch that will not apply is kept as a file and the base stays.
    ///
    /// The patch is read from the head's own copy, which nothing else is touching, so
    /// heads finishing together prepare theirs side by side. Writing into the checkout is
    /// the part that goes one at a time: two patches at once would leave the later one
    /// judged against files the earlier was still changing. A patch over a file the lead
    /// is editing this very turn waits for the lead to come to rest first (see
    /// `waitForSettledCheckout`); the others do not wait for it.
    private func landHydraHead(_ id: UUID) async -> HydraLanding {
        guard let parentID = thread(id)?.parentThreadID else { return HydraLanding() }
        var landing = HydraLanding()
        let prepared: HydraPatch
        do {
            guard let made = try await prepareHydraPatch(id) else { return landing }
            prepared = made
        } catch {
            landing.error = error.localizedDescription
            return landing
        }
        landing.files = prepared.files
        landing.droppedBuildOutputFiles = prepared.droppedBuildOutputFiles
        let sharesCheckout: Bool
        if let head = thread(id), let lead = thread(parentID),
           let target = hydraCheckout(of: head, lead: lead), let leadCheckout = hydraCheckout(of: lead) {
            sharesCheckout = HydraPaths.same(target, leadCheckout)
        } else {
            sharesCheckout = true
        }
        await waitForSettledCheckout(parentID, paths: sharesCheckout ? prepared.files.map(\.path) : [])
        let leadRuntime = runtime(for: parentID)
        let previous = leadRuntime.hydraLanding
        let owner = ObjectIdentifier(leadRuntime)
        let token = UUID()
        HydraLandingTasks.latest[owner] = token
        let applied = Task<HydraLanding, Never> {
            await previous?.value
            defer {
                if HydraLandingTasks.latest[owner] == token {
                    HydraLandingTasks.latest[owner] = nil
                    leadRuntime.hydraLanding = nil
                }
            }
            return await self.applyHydraHead(id, landing: landing, patch: prepared)
        }
        leadRuntime.hydraLanding = Task { _ = await applied.value }
        return await applied.value
    }

    /// A head's work as a patch against the tree its copy started from, with the files it
    /// touches. Nil where the head changed nothing or has no copy to compare.
    private func prepareHydraPatch(_ id: UUID) async throws -> HydraPatch? {
        guard let head = thread(id), let info = head.hydra, let base = info.baseTree, let copy = head.worktreePath else { return nil }
        let copyGit = Git(copy)
        let after = try await copyGit.captureTree()
        guard after != base else { return nil }
        let work = try await Self.hydraWork(in: copyGit, from: base, to: after)
        guard !work.paths.isEmpty else { return nil }
        let text = try await copyGit.diff(from: base, to: after, binary: true, paths: work.paths)
        guard !text.isEmpty else { return nil }
        // A binary patch runs to megabytes, and parsing it counts every line: off the
        // main actor, so the chat keeps streaming while a head lands.
        return await Task.detached(priority: .utility) {
            let files = DiffParser.parse(text).map {
                HydraLanding.File(path: $0.path, additions: $0.additions, deletions: $0.deletions)
            }
            return HydraPatch(
                text: text,
                files: files,
                droppedBuildOutputFiles: work.droppedBuildOutputFiles,
                after: after
            )
        }.value
    }

    /// The files a head changed in its copy between two trees that are its work: build
    /// output and tool caches (see `TouchedPaths.isBuildOutput`) are left out, and
    /// counted. They are cut from the list before any patch is made rather than from the
    /// patch afterwards: a copy that built the app holds hundreds of megabytes of them
    /// where the project's .gitignore missed them, which was minutes of git, and as much
    /// memory, for a patch of a few source files. A Command Code head writes its taste
    /// file into its copy on every run, so without this every one of them "changed
    /// something".
    private static func hydraWork(in copyGit: Git, from base: String, to after: String) async throws -> (paths: [String], droppedBuildOutputFiles: Int) {
        let changed = try await copyGit.changedPaths(from: base, to: after)
        // A tracked project file remains work even under a cache-looking directory.
        // Include the base too: deleted tracked files no longer exist in `after`.
        var tracked = try await copyGit.presentPaths(among: changed, in: base)
        tracked.formUnion(try await copyGit.trackedPaths(among: changed))
        let paths = changed.filter { tracked.contains($0) || !TouchedPaths.isBuildOutput($0) }
        return (paths, changed.count - paths.count)
    }

    /// Waits for the lead's checkout to be a safe place to write: the lead is not in the
    /// middle of a turn that has already edited one of `paths` (a three-way merge would
    /// leave conflict markers in a file the lead is still writing). Gives up after half an
    /// hour and lands anyway, so a head's work is never lost to a lead that never comes to rest.
    private func waitForSettledCheckout(_ parentID: UUID, paths: [String]) async {
        guard let leadRuntime = existingRuntime(for: parentID) else { return }
        // The runtime keeps the files the lead's current turn has touched, so the check is
        // a set intersection rather than a walk of the turn's timeline on every look: the
        // landing waits here up to half an hour, at four looks a second.
        let wanted = Set(paths)
        let deadline = Date.now.addingTimeInterval(30 * 60)
        while Date.now < deadline {
            let busy = leadRuntime.phase != .idle && !wanted.isEmpty
                && !wanted.isDisjoint(with: leadRuntime.hydraCurrentTurnTouchedPaths)
            guard busy else { return }
            // A cancelled task's sleep throws at once, without suspending: swallowing
            // that would turn this into a tight loop on the main actor for the rest of
            // the half hour, with the whole app frozen behind it. The landing goes ahead
            // instead, as it does at the deadline.
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
        }
    }

    private func applyHydraHead(_ id: UUID, landing: HydraLanding, patch: HydraPatch) async -> HydraLanding {
        var landing = landing
        guard let head = thread(id), let info = head.hydra,
              let parentID = head.parentThreadID, let lead = thread(parentID), let checkout = hydraCheckout(of: head, lead: lead) else { return landing }
        // The application begins here, after the queue in front of it has cleared (the
        // caller waits for the previous landing first), and ends when this returns, however
        // it goes. A landing that never got this far keeps neither stamp, so an unreadable
        // interval is not mistaken for a fast one.
        updateHydraHead(id) { $0.landingStartedAt = .now; $0.landingFinishedAt = nil }
        defer { updateHydraHead(id) { $0.landingFinishedAt = .now } }
        let checkoutGit = Git(checkout)
        let repoLease: SharedLibraryLease
        do {
            repoLease = try await checkoutGit.repositoryWriteLease(wait: true)
            try Task.checkCancellation()
        } catch {
            landing.patchPath = await keepHydraPatch(patch.text, of: info, headID: head.id)
            landing.error = error.localizedDescription
            noteHydraLanding(landing, of: info, to: parentID)
            return landing
        }
        defer { withExtendedLifetime(repoLease) {} }
        guard thread(id)?.worktreePath == head.worktreePath,
              thread(id)?.hydra?.baseTree == info.baseTree,
              thread(id)?.hydra?.targetCheckout == info.targetCheckout else {
            landing.patchPath = await keepHydraPatch(patch.text, of: info, headID: head.id)
            landing.error = landing.patchPath == nil
                ? AppText.localized("The sub-agent's recovery patch could not be saved; its copy was kept.")
                : AppText.localized("The sub-agent changed while its landing was waiting; its patch was kept.")
            noteHydraLanding(landing, of: info, to: parentID)
            return landing
        }
        // A rebase or a merge is half done in the checkout: a patch laid on top of that
        // would be impossible to tell from the operation's own conflicts, and resolving
        // either would lose the other. The work waits as a patch file instead.
        guard !(await checkoutGit.hasOperationInProgress()) else {
            landing.patchPath = await keepHydraPatch(patch.text, of: info, headID: head.id)
            landing.error = AppText.localized("A rebase or merge is underway in the checkout, or its Git state could not be read.")
            noteHydraLanding(landing, of: info, to: parentID)
            return landing
        }
        guard let recovery = await keepHydraPatch(patch.text, of: info, headID: head.id) else {
            landing.error = AppText.localized("The sub-agent's recovery patch could not be saved; its copy was kept.")
            noteHydraLanding(landing, of: info, to: parentID)
            return landing
        }
        do {
            landing.conflicts = try await checkoutGit.apply(patch.text)
            // Only a clean landing moves the base. With conflict markers in the checkout
            // the work is not settled, so the head keeps its whole diff: steered on, it
            // offers all of it again rather than leaving the unresolved part to nobody.
            if landing.conflicts.isEmpty {
                updateHydraHead(id) { $0.baseTree = patch.after }
                try? FileManager.default.removeItem(atPath: recovery)
            } else {
                landing.patchPath = recovery
            }
        } catch {
            landing.patchPath = recovery
            landing.error = error.localizedDescription
        }
        // The checkout has moved, so the next head captures it afresh rather than starting
        // from the tree this patch just changed.
        HydraTreeCache.invalidate(checkout)
        // The lead's changes tab and diff panel now show the head's work too.
        existingRuntime(for: parentID)?.noteDiffChanged()
        noteHydraLanding(landing, of: info, to: parentID)
        return landing
    }

    /// Keeps a patch that could not be applied as a file beside the others, and hands back
    /// where it went; nil when even that failed.
    private func keepHydraPatch(_ text: String, of info: HydraHeadInfo, headID: UUID) async -> String? {
        let slug = info.persona.name.replacingOccurrences(of: " ", with: "-").lowercased()
        let filename = "\(slug)-\(headID.uuidString.lowercased().prefix(8))-\(UUID().uuidString.lowercased()).patch"
        return await Self.writeHydraPatch(text, filename: filename)
    }

    @concurrent
    private static func writeHydraPatch(_ text: String, filename: String) async -> String? {
        let url = Storage.patchesDirectory.appendingPathComponent(filename)
        guard (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        return url.path
    }

    /// A landing that did not go cleanly says so in the lead's timeline: conflict markers
    /// and kept patches are otherwise only a few words in a head's row, and the lead is
    /// told not to look at git status, so nobody would see them.
    private func noteHydraLanding(_ landing: HydraLanding, of info: HydraHeadInfo, to parentID: UUID) {
        guard let leadRuntime = existingRuntime(for: parentID) else { return }
        let name = info.persona.name
        if !landing.conflicts.isEmpty {
            let files = landing.conflicts.map { "`\($0)`" }.joined(separator: ", ")
            // Worded as what happens next, not as damage: the lead settles the markers
            // before anything goes out, so the reader has nothing to do.
            leadRuntime.appendHydraNote(landing.conflicts.count == 1
                ? String(format: Chrome.localized("%@'s work landed; the lead is settling a conflict in 1 file.\n%@\n\nThe checkout had moved on where %@ was working, so the merge was three-way and left markers in this file. The lead resolves them before the work goes out; nothing to do on your side."), name, files, name)
                : String(format: Chrome.localized("%@'s work landed; the lead is settling a conflict in %d files.\n%@\n\nThe checkout had moved on where %@ was working, so the merge was three-way and left markers in these files. The lead resolves them before the work goes out; nothing to do on your side."), name, landing.conflicts.count, files, name))
        }
        if let path = landing.patchPath {
            let files = landing.files.map { "`\($0.path)`" }.joined(separator: ", ")
            let why = landing.error.map { String(format: Chrome.localized("Why it did not land: %@.\n\n"), $0) } ?? ""
            leadRuntime.appendHydraNote(String(format: Chrome.localized("%@'s work did not land and was kept as a patch.\n%@\n\n%@Apply it with `git apply --3way %@` and settle what conflicts."), name, files, why, path))
        }
    }

    // MARK: - Stopping and clearing

    /// Stops a head where it runs: its own turn. A native head from an older version is
    /// long gone with the session it ran in, and is only marked stopped. Only the watchdog
    /// stops a head as `stalled`: any other stop is the user's, and takes back the stop
    /// reason the watchdog set an instant before.
    func stopHydraHead(_ id: UUID, stalled: Bool = false) {
        guard let head = thread(id), let info = head.hydra, !info.isFinished else { return }
        HydraWatchdog.transientRetryTasks.removeValue(forKey: id)?.cancel()
        if !stalled {
            HydraWatchdog.stalledHeadIDs.remove(id)
            HydraWatchdog.silentThinkingHeadIDs.remove(id)
            HydraWatchdog.abandonedHeadIDs.remove(id)
            existingRuntime(for: id)?.clearHeadBudgetStop()
        }
        switch info.kind {
        case .tivano:
            if let headRuntime = existingRuntime(for: id), headRuntime.isRunning {
                headRuntime.interrupt()
            } else {
                // Not started yet, its copy still being made: it never will.
                finishHydraHead(id, status: .interrupted, summary: nil)
            }
        case .native:
            finishHydraHead(id, status: .interrupted, summary: nil)
        }
    }

    /// Stops every head of a lead's still at work.
    func stopAllHydraHeads(of parentID: UUID) {
        existingRuntime(for: parentID)?.clearQueuedHydraHeads()
        for head in hydraHeads(of: parentID, jobID: nil, status: .running) {
            stopHydraHead(head.id)
        }
    }

    /// Clears the panel: finished heads move under the lead in the sidebar, and the panel
    /// stays out of the way until the next head starts. Running heads keep working.
    func dismissHydraHeads(of parentID: UUID) {
        clearFinishedHydraHeads(of: parentID)
        let leadRuntime = runtime(for: parentID)
        leadRuntime.isHydraPanelHidden = true
        leadRuntime.hydraSelectedHeadID = nil
        leadRuntime.hydraPoppedHeadIDs.removeAll()
        leadRuntime.panelStackOrder.removeAll { if case .popped = $0 { return true }; return false }
    }

    /// Clears finished heads from the panel and gives their copies back.
    func clearFinishedHydraHeads(of parentID: UUID) {
        let leadRuntime = existingRuntime(for: parentID)
        for head in hydraHeads(of: parentID) where head.hydra?.isFinished == true {
            updateThread(head.id) { $0.isInPanel = false }
            leadRuntime?.hydraPoppedHeadIDs.removeAll { $0 == head.id }
            leadRuntime?.panelStackOrder.removeAll { $0 == .popped(head.id) }
            if !hydraHeadIsInOpenJob(head) {
                releaseHydraCopy(of: head.id)
            }
        }
    }

    /// Removes the copy of the checkout a head worked in. Its work has landed, or its
    /// patch is kept; a head talked to afterwards works in the checkout itself.
    /// `targetCheckout` is that checkout when the head was sent to one, and is not a
    /// copy, so it stays after the copy path and `baseTree` are cleared.
    func releaseHydraCopy(of id: UUID) {
        HydraWatchdog.transientRetries[id] = nil
        HydraWatchdog.transientRetryTasks.removeValue(forKey: id)?.cancel()
        guard !libraryWritesBlocked, let head = thread(id), let info = head.hydra, info.hasOwnCopy,
              let copy = head.worktreePath else { return }
        let runtime = existingRuntime(for: id)
        Task { [weak self] in
            guard let self else { return }
            await runtime?.waitForProviderHistory()
            guard !libraryWritesBlocked, thread(id)?.hydra == info, thread(id)?.worktreePath == copy,
                  existingRuntime(for: id) === runtime else { return }
            await releaseHydraCopyAfterHistory(of: id, info: info, copy: copy)
        }
    }

    func cancelTransientHydraRetries(of leadID: UUID, jobID: UUID) {
        for head in hydraHeads(of: leadID, jobID: jobID) {
            HydraWatchdog.transientRetryTasks.removeValue(forKey: head.id)?.cancel()
        }
    }

    private func releaseHydraCopyAfterHistory(of id: UUID, info: HydraHeadInfo, copy: String) async {
        guard !libraryWritesBlocked, let head = thread(id), head.hydra == info, head.worktreePath == copy,
              info.hasOwnCopy, info.isFinished,
              let directory = try? executionDirectory(for: head),
              existingRuntime(for: id)?.isRunning != true else { return }
        let canonicalCopy = HydraPaths.canonical(copy)
        let managed = HydraPaths.canonical(Storage.worktreesDirectory.path)
        guard canonicalCopy != managed,
              PathIdentity.isInside(canonicalCopy, managed),
              !projects.contains(where: {
                  PathIdentity.isInside(HydraPaths.canonical($0.path), canonicalCopy)
              }),
              info.targetCheckout.map({ HydraPaths.canonical($0) == canonicalCopy }) != true,
              !threads.contains(where: { $0.id == head.parentThreadID && $0.worktreePath.map(HydraPaths.canonical) == canonicalCopy }) else { return }
        guard hydraCopiesReleasing.insert(id).inserted else { return }
        defer { hydraCopiesReleasing.remove(id) }
        let runtime = existingRuntime(for: id)
        do {
            let git = Git(directory)
            // Keeping the copy's work reads only the copy, and removing it touches only its
            // own worktree, so this shares the lease with other copies; landings exclude it.
            let lease = try await git.repositorySharedLease(wait: true)
            defer { withExtendedLifetime(lease) {} }
            // A previous successful landing does not prove that the copy is unchanged
            // now. Preserve current work first; once it is kept, the copy's uncommitted
            // edits are expected and it is removed with force.
            guard let base = info.baseTree,
                  await keepHydraCopyAsPatch(id, name: info.persona.name, copy: copy, base: base) else {
                throw ShellError(AppText.localized("The sub-agent's unfinished work could not be preserved. Its copy was kept so you can retry."))
            }
            let root = try await git.repositoryRoot()
            guard !libraryWritesBlocked, thread(id)?.hydra == info, thread(id)?.worktreePath == copy,
                  existingRuntime(for: id) === runtime,
                  runtime?.isRunning != true else { return }
            runtime?.stopSession()
            try await Git(root.path).removeWorktree(at: copy, force: true)
            WorkingTreeWatch.unmarkEphemeral(URL(fileURLWithPath: copy))
            // A restarted head may now own another copy, even on the same thread.
            guard !libraryWritesBlocked, thread(id)?.hydra == info, thread(id)?.worktreePath == copy,
                  existingRuntime(for: id) === runtime,
                  runtime?.isRunning != true else { return }
            updateThread(id) {
                $0.worktreePath = nil
                $0.branch = nil
                $0.hydra?.baseTree = nil
            }
        } catch {
            alert = AppAlert(title: "Could not remove worktree", message: error.localizedDescription)
        }
    }

    /// Writes what a head changed in its copy but never landed to a patch file, and tells
    /// the lead where it went. Nothing to keep where the copy holds no changes of its own.
    func keepHydraCopyAsPatch(_ id: UUID, name: String, copy: String, base: String) async -> Bool {
        let copyGit = Git(copy)
        // A copy that differs from its base only by build output, or by the cache the
        // head's own tool wrote there, holds no work of the head's: nothing to keep, and
        // nothing to tell the lead. Sixteen heads cleared together once put sixteen of
        // these notes into the lead's chat over five minutes, for 4 GB of build output.
        guard let after = try? await copyGit.captureTree() else { return false }
        if after == base { return true }
        guard let work = try? await Self.hydraWork(in: copyGit, from: base, to: after) else { return false }
        if work.paths.isEmpty { return true }
        guard let patch = try? await copyGit.diff(from: base, to: after, binary: true, paths: work.paths), !patch.isEmpty else { return false }
        let slug = name.replacingOccurrences(of: " ", with: "-").lowercased()
        let filename = "\(slug)-\(id.uuidString.lowercased().prefix(8))-\(base)-\(after)-unlanded.patch"
        switch await Self.keepHydraPatchFile(patch, filename: filename) {
        case .matchedExisting:
            return true
        case .failed:
            return false
        case .wrote(let path):
            guard let parentID = thread(id)?.parentThreadID, let leadRuntime = existingRuntime(for: parentID) else { return true }
            leadRuntime.appendHydraNote(String(format: AppText.localized("%@'s unfinished work was kept as a recovery patch.\n%@\n\nIts copy is then removed. Review the patch against your checkout before applying it with `git apply --3way %@`."), name, path, path))
            return true
        }
    }

    private enum HydraPatchKeepResult: Sendable {
        case wrote(String)
        case matchedExisting
        case failed
    }

    @concurrent
    private static func keepHydraPatchFile(_ text: String, filename: String) async -> HydraPatchKeepResult {
        let url = Storage.patchesDirectory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: url.path) {
            return (try? String(contentsOf: url, encoding: .utf8)) == text ? .matchedExisting : .failed
        }
        return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil ? .wrote(url.path) : .failed
    }

    // MARK: - Watchdog

    private var hasRunningTivanoHead: Bool {
        parentsWithRunningHeads.contains { parentID in
            children(of: parentID).contains {
                !$0.isArchived && $0.isHydraHead && $0.hydra?.kind == .tivano && $0.hydra?.status == .running
            }
        }
    }

    /// Keeps an eye on the Tivano-run heads at work, every half minute. One quiet for
    /// three minutes (no tool, no word of a reply) says so in its row, "Thinking for 3
    /// min…", rather than sitting on its last tool; one quiet for ten with nothing edited
    /// and no tool since the last look has stalled. Thirty minutes of complete silence
    /// stops any head, even one with edits or a running tool. Both stops work like the
    /// panel's Stop, with a report that opens by telling the lead why (see
    /// `finishHydraHead`). One loop for the app; calling this again does nothing.
    func startHydraWatchdog() {
        guard HydraWatchdog.loop == nil else { return }
        guard !CaptureRun.isEnabled, hasRunningTivanoHead else { return }
        HydraWatchdog.loop = Task { [weak self] in
            defer { HydraWatchdog.loop = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: HydraWatchdog.tick)
                guard !Task.isCancelled, let self else { return }
                self.watchHydraHeads()
                guard self.hasRunningTivanoHead else { return }
            }
        }
    }

    /// One look at the heads: the label goes on and comes off, a stalled or abandoned head is stopped.
    private func watchHydraHeads() {
        var toolCounts: [UUID: Int] = [:]
        for parentID in parentsWithRunningHeads {
            for head in children(of: parentID) where !head.isArchived && head.isHydraHead && head.hydra?.kind == .tivano && head.hydra?.status == .running {
                guard let headRuntime = existingRuntime(for: head.id), headRuntime.isRunning else { continue }
                if !headRuntime.approvals.isEmpty || !headRuntime.questions.isEmpty {
                    headRuntime.resetHydraWatchdogClocks()
                    toolCounts[head.id] = headRuntime.hydraToolCalls
                    if HydraWatchdog.labelled.remove(head.id) != nil, headRuntime.hydraThinking {
                        headRuntime.hydraActivity = nil
                        headRuntime.hydraThinkingLabel = nil
                    }
                    continue
                }
                let idle = headRuntime.hydraIdleSeconds
                let tools = headRuntime.hydraToolCalls
                toolCounts[head.id] = tools
                if head.provider == .antigravity, idle >= HydraWatchdog.abandonedAfter {
                    stopIdleHydraHead(head, runtime: headRuntime, idle: idle, abandoned: true)
                    continue
                }
                let hasRunningTool = headRuntime.entries.contains {
                    if case .tool(let tool) = $0.item.content { return tool.status == .running }
                    return false
                }
                if hasRunningTool {
                    if HydraWatchdog.labelled.remove(head.id) != nil, headRuntime.hydraThinking {
                        headRuntime.hydraActivity = nil
                        headRuntime.hydraThinkingLabel = nil
                    }
                    continue
                }
                if idle >= HydraWatchdog.stalledAfter, headRuntime.hydraEditCount == 0, HydraWatchdog.toolCounts[head.id] == tools {
                    stopIdleHydraHead(head, runtime: headRuntime, idle: idle, abandoned: false)
                    continue
                }
                let visibleIdle = headRuntime.hydraVisibleIdleSeconds
                if visibleIdle >= HydraWatchdog.silentThinkingLimit, HydraWatchdog.toolCounts[head.id] == tools {
                    stopIdleHydraHead(head, runtime: headRuntime, idle: visibleIdle, abandoned: false, silentThinking: true)
                    continue
                }
                let quietForLabel = max(idle, visibleIdle)
                if quietForLabel >= HydraWatchdog.thinkingAfter {
                    // Written only when the minute changes, so the row is not redrawn each look.
                    let label = String(format: Chrome.localized("Thinking for %lld min…"), Int64(quietForLabel / 60))
                    if headRuntime.hydraActivity != label { headRuntime.hydraActivity = label }
                    // Remembered, not matched by its words: they are localized (see `hydraThinkingLabel`).
                    headRuntime.hydraThinkingLabel = label
                    HydraWatchdog.labelled.insert(head.id)
                } else if HydraWatchdog.labelled.remove(head.id) != nil, headRuntime.hydraThinking {
                    // Back at work: the label comes off, and the row says "working" again.
                    headRuntime.hydraActivity = nil
                    headRuntime.hydraThinkingLabel = nil
                }
            }
        }
        HydraWatchdog.toolCounts = toolCounts
        HydraWatchdog.labelled.formIntersection(toolCounts.keys)
    }

    private func stopIdleHydraHead(_ head: ChatThread, runtime: ThreadRuntime, idle: TimeInterval, abandoned: Bool, silentThinking: Bool = false) {
        let lastOutput = runtime.providerLastOutputAt
        HydraWatchdog.stalledHeadIDs.insert(head.id)
        if abandoned {
            HydraWatchdog.abandonedHeadIDs.insert(head.id)
        } else {
            HydraWatchdog.abandonedHeadIDs.remove(head.id)
        }
        if silentThinking {
            HydraWatchdog.silentThinkingHeadIDs.insert(head.id)
        } else {
            HydraWatchdog.silentThinkingHeadIDs.remove(head.id)
        }
        HydraWatchdog.stalledLastOutput[head.id] = lastOutput
        HydraWatchdog.stalledLastWarning[head.id] = runtime.providerLastWarning
        let outputAge = lastOutput.map { "\(max(0, Date.now.timeIntervalSince($0)))s" } ?? "unknown"
        let reason = abandoned ? "abandoned" : (silentThinking ? "silent-thinking" : "stalled")
        HydraWatchdog.log.info("Stopped \(reason, privacy: .public) head \(head.id.uuidString, privacy: .public): idle=\(idle)s lastOutputAge=\(outputAge, privacy: .public)")
        HydraWatchdog.labelled.remove(head.id)
        stopHydraHead(head.id, stalled: true)
    }

    /// Heads whose copies are gone from disk (deleted by hand, say) work in the checkout
    /// from now on, instead of failing every tool call. The copy path and `baseTree` are
    /// cleared; an explicit `targetCheckout` stays, so the next turn does not fall back
    /// to the project folder. Unclaimed copies remain in Storage.worktreesDirectory for
    /// recovery: missing chat metadata cannot prove that a copy's work landed, even when
    /// its working directory is clean.
    func sweepHydraCopies() async {
        // Copies deleted from disk still hold their names in the registry until pruned:
        // only the projects that ever had a copy, one git process at a time.
        let checkouts = Set(threads.filter { $0.hydra?.hasOwnCopy == true }.compactMap { head in
            head.hydra?.targetCheckout ?? project(head.projectID)?.path
        })
        let candidates: [(id: UUID, copy: String)] = threads.compactMap { head in
            guard head.hydra?.hasOwnCopy == true, let copy = head.worktreePath else { return nil }
            return (head.id, copy)
        }
        Task {
            for checkout in checkouts { await Git(checkout).pruneWorktrees() }
        }
        // Awaited by bootstrap, so stale copy paths are cleared before jobs are settled or resumed.
        if !candidates.isEmpty {
            let missing = await Self.missingHydraCopies(candidates)
            // Copies that survived a relaunch stay off the file-watch budget, as when made.
            let missingCopies = Set(missing.map(\.copy))
            for item in candidates where !missingCopies.contains(item.copy) {
                WorkingTreeWatch.markEphemeral(URL(fileURLWithPath: item.copy))
            }
            let missingIDs = missing.compactMap { item -> UUID? in
                guard !libraryWritesBlocked, let head = thread(item.id),
                      head.hydra?.hasOwnCopy == true,
                      head.worktreePath == item.copy else { return nil }
                return item.id
            }
            if !missingIDs.isEmpty {
                updateEachThread(missingIDs) {
                    $0.worktreePath = nil
                    $0.branch = nil
                    $0.hydra?.baseTree = nil
                }
            }
        }
        startHydraWatchdog()
    }

    @concurrent
    private static func missingHydraCopies(_ candidates: [(id: UUID, copy: String)]) async -> [(id: UUID, copy: String)] {
        let manager = FileManager.default
        return candidates.filter { !manager.fileExists(atPath: $0.copy) }
    }
}

extension ChatThread {
    /// This chat's own choice for heads on its current model; nil is the default.
    var sameModelEffort: String? {
        guard let model else { return nil }
        return sameModelEfforts[ModelPin(provider: provider, modelID: model).id]?.nilIfEmpty
    }

    mutating func setSameModelEffort(_ effort: String?, provider: ProviderKind, model: String) {
        sameModelEfforts[ModelPin(provider: provider, modelID: model).id] = effort ?? ""
    }
}
