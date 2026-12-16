import SwiftUI

struct ChimeraPickPicker: View {
    @Environment(AppModel.self) private var model
    @Binding private var pick: ChimeraPick?
    /// Off by default: the icon names the provider, so the button shows the model itself.
    private let showsProvider: Bool
    private let width: CGFloat?
    private let maxWidth: CGFloat
    /// Off where a concrete model is required (the casting card).
    private let allowsFollowLead: Bool
    @State private var isPresented = false

    init(
        pick: Binding<ChimeraPick?>,
        showsProvider: Bool = false,
        width: CGFloat? = nil,
        maxWidth: CGFloat = 220,
        allowsFollowLead: Bool = true
    ) {
        self.allowsFollowLead = allowsFollowLead
        _pick = pick
        self.showsProvider = showsProvider
        self.width = width
        self.maxWidth = maxWidth
    }

    var body: some View {
        let registry = model.providers
        let providers = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = pick.flatMap { pick in
            let known = pick.model.flatMap { registry.model($0, for: pick.provider) }
            return pick.model == nil ? registry.defaultModel(for: pick.provider) : known
        }
        let options: [ModelOption] = pick.map { pick in
            let kept = Set([pick.model, option?.id].compactMap { $0 })
            return model.pickerModels(for: pick.provider, keeping: kept)
        } ?? []
        let selection = pick.map {
            NewThreadModelSelection(provider: $0.provider, modelID: $0.model ?? option?.id ?? "", effort: $0.effort)
        }
        let effortTitle = option.flatMap { option in
            option.efforts.isEmpty ? nil : Chrome.localized(ModelOption.effortTitle(
                pick?.effort.flatMap { option.efforts.contains($0) ? $0 : nil } ?? option.defaultEffort ?? ""
            ))
        }
        let title = pick.map {
            [
                showsProvider ? $0.provider.displayName : nil,
                option?.label(among: options) ?? $0.model ?? Chrome.localized("Default model"),
                effortTitle,
            ]
            .compactMap { $0 }.joined(separator: " · ")
        } ?? Chrome.localized("Follow the lead")
        let rawHelpTitle = pick.map {
            let fullModelTitle: String = if let option {
                if let group = option.group?.trimmed.nilIfEmpty {
                    "\(option.shortName) · \(group)"
                } else {
                    option.shortName
                }
            } else {
                $0.model ?? Chrome.localized("Default model")
            }
            return [
                $0.provider.displayName,
                fullModelTitle,
                effortTitle,
            ]
            .compactMap { $0 }.joined(separator: " · ")
        } ?? Chrome.localized("Follow the lead")
        let available = pick.map { model.chimeraCanRun($0) } ?? true
        let displayedTitle = available ? title : String(format: Chrome.localized("%@ (unavailable)"), title)
        let helpTitle = available ? rawHelpTitle : String(format: Chrome.localized("%@ (unavailable)"), rawHelpTitle)
        ModelChoiceButton(
            title: displayedTitle,
            help: helpTitle,
            iconName: pick?.provider.iconName,
            accessibilityLabel: "Model",
            width: width,
            maxWidth: maxWidth,
            isPresented: $isPresented
        ) {
            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: pick?.provider ?? providers.first,
                automaticTitle: "Follow the lead",
                showsAutomaticChoice: allowsFollowLead,
                allowedProviders: providers
            ) { selection in
                if let selection {
                    pick = ChimeraPick(provider: selection.provider, model: selection.modelID, effort: selection.effort)
                } else {
                    pick = nil
                    isPresented = false
                }
            }
        }
        .task(id: pick?.provider) {
            if let provider = pick?.provider { await registry.loadCatalog(provider) }
        }
    }
}
