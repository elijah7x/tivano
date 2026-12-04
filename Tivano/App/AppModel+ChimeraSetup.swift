import Foundation

/// Setup and proposal actions for Adaptive Roles (Chimera).
extension AppModel {
    /// Opens a new standalone chat prefilled with a read-only 30-day role analysis prompt.
    func startChimeraRoleAnalysis() {
        guard let thread = newThread(affiliation: .standalone, workspace: .local) else { return }
        runtime(for: thread.id).draft.text = chimeraRoleAnalysisPrompt()
        openThread(thread.id)
        WindowManager.shared.showMain()
        WindowManager.shared.hideSettings()
    }

    /// Applies enabled role recommendations from an in-chat `chimera-roles` proposal to settings.
    /// Returns the number of valid role items actually applied.
    @discardableResult
    func applyChimeraRoleProposal(_ items: [ChimeraRoleProposalItem]) -> Int {
        let selected = items.filter { $0.enabled && $0.isApplicable }
        guard !selected.isEmpty else { return 0 }

        var updated = settings.chimeraPresets
        var appliedCount = 0
        for item in selected {
            let pick = validatedPick(item.pick)
            let trimmedPrompt = item.prompt.trimmed
            if let builtin = item.builtin {
                let customSpecialty = (!trimmedPrompt.isEmpty && trimmedPrompt != builtin.defaultPrompt) ? trimmedPrompt : ""
                if let idx = updated.firstIndex(where: { $0.builtin == builtin }) {
                    updated[idx].pick = ChimeraPreset.mergedPick(existing: updated[idx].pick, proposed: item.pick, validated: pick)
                    updated[idx].enabled = true
                    if !customSpecialty.isEmpty {
                        updated[idx].specialty = customSpecialty
                    }
                } else {
                    updated.append(ChimeraPreset(specialty: customSpecialty, pick: pick, builtin: builtin, enabled: true))
                }
                appliedCount += 1
            } else {
                let trimmedName = item.name.trimmed
                guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { continue }
                if let idx = updated.firstIndex(where: {
                    $0.builtin == nil && $0.name.trimmed.caseInsensitiveCompare(trimmedName) == .orderedSame
                }) {
                    updated[idx].specialty = trimmedPrompt
                    updated[idx].pick = ChimeraPreset.mergedPick(existing: updated[idx].pick, proposed: item.pick, validated: pick)
                    updated[idx].enabled = true
                } else {
                    updated.append(ChimeraPreset(name: trimmedName, specialty: trimmedPrompt, pick: pick, enabled: true))
                }
                appliedCount += 1
            }
        }
        guard appliedCount > 0 else { return 0 }
        if !settings.hydraEnabled { settings.hydraEnabled = true }
        if !settings.alphaChimeraEnabled { settings.alphaChimeraEnabled = true }
        settings.chimeraPresets = ChimeraPreset.ordered(updated)
        return appliedCount
    }

    private func validatedPick(_ raw: ChimeraPick?) -> ChimeraPick? {
        guard let raw else { return nil }
        guard settings.isEnabled(raw.provider), providers.status(raw.provider).isInstalled else { return nil }
        let rawEffort = raw.effort?.trimmed.nilIfEmpty
        let catalog = providers.models(for: raw.provider)
        func validatedEffort(for option: ModelOption?) -> String? {
            guard let rawEffort else { return nil }
            guard let option else { return catalog.isEmpty ? rawEffort : nil }
            return option.efforts.contains(rawEffort) ? rawEffort : nil
        }
        if let modelID = raw.model?.trimmed.nilIfEmpty {
            if let option = providers.model(modelID, for: raw.provider) {
                return ChimeraPick(provider: raw.provider, model: modelID, effort: validatedEffort(for: option))
            }
            if catalog.isEmpty {
                return ChimeraPick(provider: raw.provider, model: modelID, effort: rawEffort)
            }
            return ChimeraPick(provider: raw.provider, model: nil, effort: nil)
        }
        return ChimeraPick(
            provider: raw.provider,
            model: nil,
            effort: validatedEffort(for: providers.defaultModel(for: raw.provider))
        )
    }
}
