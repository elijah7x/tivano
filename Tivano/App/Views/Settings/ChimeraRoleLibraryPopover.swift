import SwiftUI

/// Anchored popover listing disabled roles for quick re-enabling and additional built-in
/// adaptive roles grouped by category, letting the user choose a model before adding each role.
struct ChimeraRoleLibraryPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    private func reEnable(_ id: UUID) {
        guard let index = model.settings.chimeraPresets.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(Chrome.panelSlide) {
            model.settings.chimeraPresets[index].enabled = true
        }
    }

    var body: some View {
        let disabledPresets = model.settings.chimeraPresets.filter { !$0.enabled }
        let categories = ChimeraCategory.allCases.filter { !ChimeraBuiltin.libraryCases(in: $0).isEmpty }
        let disabledProviders = Array(Set(
            disabledPresets.compactMap { $0.pick?.provider }
                + disabledPresets.compactMap { $0.backup?.provider }
        ))

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: Chrome.localized("Role library"))
                        .font(.ui(.title3, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                    Text(verbatim: Chrome.localized("Prompts are tuned for lead routing. Pick a model to add a role to your roster."))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Done"))
                }
                .chromePillButton()
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !disabledPresets.isEmpty {
                        PopoverSectionHeader("Disabled roles")
                            .padding(.horizontal, 8)
                            .padding(.top, 6)
                        ForEach(disabledPresets) { preset in
                            ChimeraDisabledRoleRow(preset: preset) {
                                reEnable(preset.id)
                            }
                            if preset.id != disabledPresets.last?.id {
                                Divider().opacity(0.35).padding(.leading, 50)
                            }
                        }
                        if !categories.isEmpty {
                            Divider().opacity(0.45).padding(.top, 6)
                        }
                    }

                    ForEach(categories, id: \.self) { category in
                        let items = ChimeraBuiltin.libraryCases(in: category)
                        PopoverSectionHeader(category.title)
                            .padding(.horizontal, 8)
                            .padding(.top, (category == categories.first && disabledPresets.isEmpty) ? 6 : 10)
                        ForEach(items, id: \.self) { builtin in
                            ChimeraRoleLibraryRow(builtin: builtin) { id in
                                reEnable(id)
                            }
                            if builtin != items.last {
                                Divider().opacity(0.35).padding(.leading, 50)
                            }
                        }
                    }
                }
                .padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 468)
        .frame(idealHeight: 520, maxHeight: 520)
        .task(id: disabledProviders) {
            for provider in disabledProviders {
                guard !Task.isCancelled else { return }
                await model.providers.loadCatalog(provider)
            }
        }
    }
}

private struct ChimeraDisabledRoleRow: View {
    @Environment(AppModel.self) private var model
    let preset: ChimeraPreset
    let onReEnable: () -> Void

    private var displayTitle: String {
        if let custom = preset.name.trimmed.nilIfEmpty {
            return custom
        }
        if let builtin = preset.builtin {
            return Chrome.localized(builtin.title)
        }
        return Chrome.localized("Custom role")
    }

    private var promptSummary: String {
        let raw: String
        if let builtin = preset.builtin, preset.specialty.trimmed.isEmpty {
            raw = Chrome.localized(builtin.defaultPrompt)
        } else {
            raw = preset.effectivePrompt
        }
        return raw.replacingOccurrences(of: "\n", with: " ").trimmed
    }

    private func modelLabel(for pick: ChimeraPick) -> String {
        let registry = model.providers
        if let modelID = pick.model?.trimmed.nilIfEmpty {
            return registry.model(modelID, for: pick.provider)?.shortName ?? modelID
        }
        return registry.defaultModel(for: pick.provider)?.shortName ?? Chrome.localized("Default model")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: preset.systemImage)
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.85))
                .frame(width: 24, height: 24)
                .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: displayTitle)
                        .font(.ui(.body, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    preservedModelTag
                }
                if !promptSummary.isEmpty {
                    Text(verbatim: promptSummary)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 8)

            Button(action: onReEnable) {
                Text(verbatim: Chrome.localized("Re-enable"))
            }
            .chromePillButton()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var preservedModelTag: some View {
        HStack(spacing: 4) {
            if let pick = preset.pick {
                ProviderIcon(provider: pick.provider, size: 11)
                Text(verbatim: modelLabel(for: pick))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(verbatim: Chrome.localized("Follow the lead"))
                    .lineLimit(1)
            }
        }
        .font(.ui(size: 10.5, weight: .medium))
        .foregroundStyle(Chrome.secondaryText)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ChimeraRoleLibraryRow: View {
    @Environment(AppModel.self) private var model
    let builtin: ChimeraBuiltin
    let onReEnable: (UUID) -> Void

    @State private var isPickerPresented = false
    @State private var stagedPick: ChimeraPick?
    @State private var stagedBackup: ChimeraPick?
    /// Prevents `PopoverItem("Follow the lead")` inside the nested model picker from closing
    /// the outer anchored Role Library popover before the user clicks "Add role".
    @State private var keepPickerOpenBox = PopoverCloseBox {}

    var body: some View {
        let existingPreset = model.settings.chimeraPresets.first(where: { $0.builtin == builtin })

        HStack(alignment: .center, spacing: 10) {
            Image(systemName: builtin.systemImage)
                .font(.ui(size: 12, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.85))
                .frame(width: 24, height: 24)
                .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: Chrome.localized(builtin.title))
                        .font(.ui(.body, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                    Text(verbatim: Chrome.localized(builtin.difficulty.shortTitle))
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(verbatim: Chrome.localized(builtin.defaultPrompt))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 8)

            if let existingPreset {
                if existingPreset.enabled {
                    Label("In roster", systemImage: "checkmark")
                        .font(.ui(.callout, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 8)
                        .fixedSize()
                } else {
                    Button {
                        onReEnable(existingPreset.id)
                    } label: {
                        Text(verbatim: Chrome.localized("Re-enable"))
                    }
                    .chromePillButton()
                }
            } else {
                Button {
                    stagedPick = nil
                    stagedBackup = nil
                    isPickerPresented = true
                } label: {
                    Label("Pick model to add", systemImage: "plus")
                }
                .chromePillButton()
                .popover(isPresented: $isPickerPresented, arrowEdge: .trailing) {
                    modelSelectionPopover
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var modelSelectionPopover: some View {
        let registry = model.providers
        let providers = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = stagedPick.flatMap { pick in
            let known = pick.model.flatMap { registry.model($0, for: pick.provider) }
            return pick.model == nil ? registry.defaultModel(for: pick.provider) : known
        }
        let selection = stagedPick.map {
            NewThreadModelSelection(provider: $0.provider, modelID: $0.model ?? option?.id ?? "", effort: $0.effort)
        }

        return VStack(alignment: .leading, spacing: 0) {
            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: stagedPick?.provider ?? providers.first,
                automaticTitle: "Follow the lead",
                showsAutomaticChoice: true,
                allowedProviders: providers
            ) { chosen in
                if let chosen {
                    stagedPick = ChimeraPick(provider: chosen.provider, model: chosen.modelID, effort: chosen.effort)
                } else {
                    stagedPick = nil
                }
            }
            .environment(\.closePopoverBox, keepPickerOpenBox)

            if model.workspaces.isEnabled {
                Divider().opacity(0.5)
                    .padding(.horizontal, 14)

                ChimeraBackupModelRow(pick: $stagedBackup, maxWidth: 210)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }

            Divider().opacity(0.5)

            HStack(spacing: 8) {
                Spacer()
                Button {
                    let chosenBackup = stagedBackup
                    withAnimation(Chrome.panelSlide) {
                        model.settings.addLibraryChimeraRole(builtin, pick: stagedPick)
                        if let chosenBackup,
                           let index = model.settings.chimeraPresets.firstIndex(where: { $0.builtin == builtin }) {
                            model.settings.chimeraPresets[index].backup = chosenBackup
                        }
                    }
                    isPickerPresented = false
                } label: {
                    Text(verbatim: Chrome.localized("Add role"))
                }
                .chromePillButton(prominent: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 360)
        .presentedChrome()
    }
}
