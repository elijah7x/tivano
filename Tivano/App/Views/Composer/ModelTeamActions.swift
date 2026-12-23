import Foundation

/// What the model panel does to a chat: who leads it, and who its sub-agents are. Each
/// side changes without touching the other, so a chat moves between a saved combo, a
/// combo of its own and no combo at all by plain choices of a model.
@MainActor
struct ModelTeamActions {
    let model: AppModel
    let threadID: UUID
    let hasHistory: Bool

    enum CrewMode: Hashable {
        case same, chosen, adaptive
    }

    /// The model a pair's sub-agents run on, as a row of the model list names it.
    struct Crew: Hashable {
        var provider: ProviderKind
        var modelID: String?
        var effort: String?
    }

    var thread: ChatThread? { model.thread(threadID) }

    // MARK: - Reading

    /// Nil while sub-agents are off.
    func crewMode(of thread: ChatThread) -> CrewMode? {
        if model.chimeraIsOn(thread) { return .adaptive }
        guard model.hydraModeIsOn(thread) else { return nil }
        return model.hydraPair(for: thread) == nil ? .same : .chosen
    }

    /// Sub-agents at work keep their side as it is until they finish.
    func crewIsLocked(_ thread: ChatThread) -> Bool {
        if model.existingRuntime(for: thread.id)?.hasWorkingHeads == true { return true }
        return model.chimeraIsOn(thread) && !model.canSwitchChimeraMode(thread.id)
    }

    /// Why a lead on this provider cannot be chosen right now, or nil when it can.
    func leadBlocker(_ provider: ProviderKind, for thread: ChatThread) -> String? {
        guard hasHistory, provider != thread.provider else { return nil }
        return model.existingRuntime(for: thread.id)?.providerSwitchBlocker
    }

    /// The sub-agents a pair names, with what it leaves open filled in.
    func crew(of pair: HydraPair, lead: String?) -> Crew {
        let provider = pair.headsProvider
        let modelID = pair.workerModel ?? (pair.sendsHeadsElsewhere ? model.providers.defaultModel(for: provider)?.id : lead)
        return Crew(provider: provider, modelID: canonical(modelID, for: provider), effort: pair.workerEffort)
    }

    private func canonical(_ modelID: String?, for provider: ProviderKind) -> String? {
        model.providers.model(modelID, for: provider)?.id ?? modelID
    }

    /// The saved combo of this lead and exactly these sub-agents, their effort included.
    private func savedPair(leadProvider: ProviderKind, lead: String?, crew: Crew, where fits: (HydraPair) -> Bool = { _ in true }) -> HydraPair? {
        model.hydraPickerPairs.first { pair in
            guard pair.provider == leadProvider, let pairLead = pair.orchestratorModel,
                  canonical(pairLead, for: leadProvider) == canonical(lead, for: leadProvider) else { return false }
            return settled(self.crew(of: pair, lead: lead), leadProvider: leadProvider) == settled(crew, leadProvider: leadProvider) && fits(pair)
        }
    }

    /// The saved combo the chat is in once its sub-agents are these, its lead untouched.
    private func savedPair(keepingLeadOf thread: ChatThread, crew: Crew) -> HydraPair? {
        let effort = thread.effort ?? model.providers.model(thread.model, for: thread.provider)?.defaultEffort
        return savedPair(leadProvider: thread.provider, lead: thread.model, crew: crew) {
            $0.orchestratorEffort == nil || $0.orchestratorEffort == effort
        }
    }

    /// Sub-agents on another provider with no effort of their own run at their model's
    /// default, so naming that default is the same choice. On the lead's provider an open
    /// effort follows the lead instead and stays open.
    private func settled(_ crew: Crew, leadProvider: ProviderKind) -> Crew {
        guard crew.effort == nil, crew.provider != leadProvider else { return crew }
        var crew = crew
        crew.effort = model.providers.model(crew.modelID, for: crew.provider)?.defaultEffort
        return crew
    }

    // MARK: - The lead

    func chooseLead(_ entry: ModelCatalog.Entry) {
        guard let thread, leadBlocker(entry.provider, for: thread) == nil else { return }
        guard model.hydraModeIsOn(thread), let pair = model.hydraPair(for: thread) else {
            setLead(entry, leavesPair: true)
            return
        }
        guard entry.provider != thread.provider || entry.option.id != canonical(thread.model, for: thread.provider) else { return }
        // Sub-agents at work keep the combo they went out with, whatever it now matches.
        let isLocked = crewIsLocked(thread)
        // What the combo leaves open follows the lead, which would move them with it.
        let followsLead = !pair.sendsHeadsElsewhere && (pair.workerModel == nil || pair.workerEffort == nil)
        // A combo open to any lead on its provider already covers this one.
        if pair.orchestratorModel == nil, !(isLocked && followsLead), entry.provider == thread.provider, thread.pendingProviderSwitch == nil {
            setLead(entry, leavesPair: false)
            return
        }
        var crew = crew(of: pair, lead: thread.model)
        if isLocked, crew.effort == nil { crew.effort = model.hydraLaunch(for: thread)?.workerEffort }
        if !isLocked, let saved = savedPair(leadProvider: entry.provider, lead: entry.option.id, crew: crew) {
            enter(saved, temporary: false)
        } else if !isLocked, crew.provider == entry.provider, crew.modelID == entry.option.id {
            setLead(entry, leavesPair: true)
            if let effort = crew.effort {
                model.updateThread(threadID) { $0.setSameModelEffort(effort, provider: entry.provider, model: entry.option.id) }
            }
        } else {
            var next = draft(from: pair)
            next.provider = entry.provider
            next.orchestratorModel = entry.option.id
            next.orchestratorEffort = nil
            next.orchestratorDshMode = nil
            setCrew(crew, of: &next)
            enter(next, temporary: true)
        }
    }

    /// Puts the chat on this model alone, sub-agents off.
    func useAlone(_ entry: ModelCatalog.Entry) {
        guard let thread, leadBlocker(entry.provider, for: thread) == nil, !crewIsLocked(thread) else { return }
        turnCrewOff()
        setLead(entry, leavesPair: true)
    }

    private func setLead(_ entry: ModelCatalog.Entry, leavesPair: Bool) {
        guard let thread else { return }
        if !hasHistory, leavesPair {
            model.settings.noteNewChatChoice(.model(ModelPin(provider: entry.provider, modelID: entry.option.id)))
        }
        let provider = entry.provider
        let option = entry.option
        let switchesProvider = provider != thread.provider
        let preference = model.settings.preference(for: provider, model: option.id)
        let effort = preference.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
        if (hasHistory && switchesProvider) || thread.pendingProviderSwitch != nil {
            model.stageProviderSwitch(threadID) { thread in
                thread.provider = provider
                thread.model = option.id
                thread.effort = effort
                thread.fastMode = option.supportsFast && preference.fastMode
                thread.hydraPairID = nil
                thread.temporaryHydraPair = nil
                model.seedSameModelEffort(&thread)
            }
            return
        }
        model.updateThread(threadID) { thread in
            if switchesProvider {
                thread.provider = provider
                thread.providerSessionID = nil
                thread.providerResumeAt = nil
            }
            thread.model = option.id
            thread.effort = effort
            thread.fastMode = option.supportsFast && preference.fastMode
            model.seedSameModelEffort(&thread)
        }
        if leavesPair { model.leaveHydraPair(for: threadID) }
        if switchesProvider { model.existingRuntime(for: threadID)?.stopSession() }
        model.settings.remember(model: option.id, effort: effort, for: provider)
        model.settings.defaultProvider = provider
    }

    /// A choice made in a chat becomes that model's setting for every future chat.
    func rememberLeadSettings() {
        guard let thread, let modelID = thread.model else { return }
        var preference = model.settings.preference(for: thread.provider, model: modelID)
        preference.effort = thread.effort
        preference.fastMode = thread.fastMode
        model.settings.setPreference(preference, for: thread.provider, model: modelID)
        model.settings.remember(model: modelID, effort: thread.effort, for: thread.provider)
    }

    // MARK: - The sub-agents

    func turnCrewOff() {
        guard let thread, !crewIsLocked(thread) else { return }
        model.setChimera(false, for: threadID)
        model.setHydra(false, for: threadID)
    }

    /// Sub-agents on the lead's own model. Leaving Adaptive brings the chat's earlier combo
    /// back, lead included, so the lead the chat is on now is put back after it.
    func useSameModel() {
        guard let thread, !crewIsLocked(thread) else { return }
        model.setChimera(false, for: threadID)
        model.setHydra(true, for: threadID)
        model.leaveHydraPair(for: threadID)
        if let refreshed = self.thread, refreshed.model != thread.model || refreshed.effort != thread.effort {
            model.updateThread(threadID) {
                $0.model = thread.model
                $0.effort = thread.effort
            }
        }
        model.updateThread(threadID) { model.seedSameModelEffort(&$0) }
        if !hasHistory, let modelID = thread.model {
            model.settings.noteNewChatChoice(.model(ModelPin(provider: thread.provider, modelID: modelID)))
        }
    }

    func useAdaptive() {
        guard let thread, model.canSwitchChimeraMode(thread.id) else { return }
        model.setChimera(true, for: thread.id)
        if !hasHistory, let modelID = thread.model {
            model.settings.noteNewChatChoice(.model(ModelPin(provider: thread.provider, modelID: modelID)))
        }
    }

    /// Sub-agents on a model of their own: the ones the chat last had, else those of a
    /// saved combo with this lead, else of any combo, else the first other model listed.
    func useChosenModel(remembered: HydraPair?) {
        guard let thread, !crewIsLocked(thread) else { return }
        let pairs = model.hydraPickerPairs
        let source = remembered
            ?? pairs.first { $0.provider == thread.provider && canonical($0.orchestratorModel, for: $0.provider) == thread.model }
            ?? pairs.first
        // Back to the combo the chat was just in, its lead as the user left it.
        if let remembered, model.settings.hydraPair(remembered.id) == remembered, remembered.provider == thread.provider,
           remembered.orchestratorModel == nil || canonical(remembered.orchestratorModel, for: thread.provider) == thread.model {
            enterKeepingLead(remembered, temporary: false)
            return
        }
        if let source {
            chooseCrew(crew(of: source, lead: thread.model))
            return
        }
        let entries = ModelCatalog.entries(model, including: thread)
        let entry = entries.first { $0.provider != thread.provider || $0.option.id != thread.model } ?? entries.first
        guard let entry else { return }
        chooseCrew(entry)
    }

    func chooseCrew(_ entry: ModelCatalog.Entry) {
        chooseCrew(Crew(provider: entry.provider, modelID: entry.option.id, effort: entry.option.defaultEffort))
    }

    private func chooseCrew(_ crew: Crew) {
        guard let thread, !crewIsLocked(thread) else { return }
        if let saved = savedPair(keepingLeadOf: thread, crew: crew) {
            enterKeepingLead(saved, temporary: false)
            return
        }
        var next = draft(from: model.temporaryHydraPair(for: thread))
        takeLead(of: thread, into: &next)
        setCrew(crew, of: &next)
        next.headsNote = nil
        enterKeepingLead(next, temporary: true)
    }

    /// Nil goes back to the default, a working effort under the lead's. This chat's own
    /// choice, which new chats on the model start from.
    func setSameModelEffort(_ effort: String?) {
        guard let thread, !crewIsLocked(thread), let modelID = thread.model else { return }
        var preference = model.settings.preference(for: thread.provider, model: modelID)
        preference.crewEffort = effort
        model.settings.setPreference(preference, for: thread.provider, model: modelID)
        model.updateThread(threadID) { $0.setSameModelEffort(effort, provider: thread.provider, model: modelID) }
    }

    func setCrewEffort(_ effort: String) {
        guard let thread, !crewIsLocked(thread), let pair = model.hydraPair(for: thread) else { return }
        var crew = crew(of: pair, lead: thread.model)
        guard crew.effort != effort else { return }
        crew.effort = effort
        if let saved = savedPair(keepingLeadOf: thread, crew: crew) {
            enterKeepingLead(saved, temporary: false)
            return
        }
        var next = draft(from: pair)
        takeLead(of: thread, into: &next)
        setCrew(crew, of: &next)
        enterKeepingLead(next, temporary: true)
    }

    // MARK: - Combos

    func enter(_ pair: HydraPair, temporary: Bool) {
        if let thread, model.chimeraIsOn(thread), !model.canSwitchChimeraMode(threadID) { return }
        if !hasHistory { model.settings.noteNewChatChoice(.pair(pair)) }
        model.enterHydraPair(pair, for: threadID, temporary: temporary)
    }

    /// Enters a combo for its sub-agents alone: the chat's lead is already the combo's, and
    /// keeps the effort and speed the user has it at.
    private func enterKeepingLead(_ pair: HydraPair, temporary: Bool) {
        guard let before = thread else { return }
        enter(pair, temporary: temporary)
        model.updateThread(threadID) {
            guard $0.provider == before.provider, $0.model == before.model else { return }
            $0.effort = before.effort
            $0.fastMode = before.fastMode
            $0.dshMode = before.dshMode
        }
        model.settings.remember(model: before.model, effort: before.effort, for: before.provider)
    }

    /// Keeps the chat's own combo in Settings, at the efforts it runs at now.
    func saveTemporaryPair() {
        guard let thread, var pair = model.temporaryHydraPair(for: thread) else { return }
        pair.id = UUID()
        takeLead(of: thread, into: &pair)
        model.settings.addHydraPair(pair)
        enter(pair, temporary: false)
    }

    /// The chat's own combo to edit: itself when it has one, else a copy that is not the saved one.
    private func draft(from pair: HydraPair?) -> HydraPair {
        guard var pair else { return HydraPair(provider: thread?.provider ?? .claude) }
        if model.settings.hydraPair(pair.id) != nil {
            pair.id = UUID()
            pair.name = nil
        }
        return pair
    }

    private func takeLead(of thread: ChatThread, into pair: inout HydraPair) {
        pair.provider = thread.provider
        pair.orchestratorModel = thread.model
        pair.orchestratorEffort = thread.effort
        pair.orchestratorDshMode = thread.dshMode
    }

    private func setCrew(_ crew: Crew, of pair: inout HydraPair) {
        if pair.headsProvider != crew.provider { pair.workerDshMode = nil }
        pair.workerProvider = crew.provider == pair.provider ? nil : crew.provider
        pair.workerModel = crew.modelID
        pair.workerEffort = crew.effort
    }
}
