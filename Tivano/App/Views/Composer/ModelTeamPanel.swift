import SwiftUI

/// The popover behind the composer's model chip: who leads this chat and who its
/// sub-agents are, one card each, with the saved combos beside them. Choosing a model
/// opens its list inside its own card while the other card folds to one line, so the
/// two sides are never mistaken for each other.
struct ModelTeamPanel: View {
    enum Side: Hashable {
        case lead, crew
    }

    @Environment(AppModel.self) private var model
    let threadID: UUID
    let hasHistory: Bool

    @State private var openSide: Side?
    /// The combo the chat last had while this panel was open, so stepping through the
    /// sub-agent modes and back lands on the same model.
    @State private var rememberedPair: HydraPair?
    @State private var isIntroShown = false

    static let cardsWidth: CGFloat = 328
    static let railWidth: CGFloat = 148
    private static let spacing: CGFloat = 8

    /// `openSide` starts the panel with that side's list open.
    init(threadID: UUID, hasHistory: Bool, openSide: Side? = nil) {
        self.threadID = threadID
        self.hasHistory = hasHistory
        _openSide = State(initialValue: openSide)
    }

    static func width(_ model: AppModel) -> CGFloat {
        cardsWidth + spacing * 2 + (model.hydraPickerPairs.isEmpty ? 0 : railWidth + spacing)
    }

    var body: some View {
        if let thread = model.thread(threadID) {
            let actions = ModelTeamActions(model: model, threadID: threadID, hasHistory: hasHistory)
            let pairs = thread.isHelper ? [] : model.hydraPickerPairs
            let activePair = model.hydraModeIsOn(thread) ? model.hydraPair(for: thread) : nil
            let isTemporary = model.temporaryHydraPair(for: thread) != nil

            VStack(alignment: .leading, spacing: Self.spacing) {
                if isTemporary {
                    temporaryBar(actions)
                }
                ModelLeadCard(
                    thread: thread,
                    actions: actions,
                    fold: openSide == .lead ? .open : (openSide == .crew ? .folded : .resting),
                    toggle: { toggle(.lead) },
                    close: { openSide = nil }
                )
                if !thread.isHelper {
                    ModelCrewCard(
                        thread: thread,
                        actions: actions,
                        rememberedPair: rememberedPair,
                        fold: openSide == .crew ? .open : (openSide == .lead ? .folded : .resting),
                        toggle: { toggle(.crew) },
                        close: { openSide = nil },
                        didTurnOn: presentIntroIfNeeded
                    )
                    .anchoredPopover(isPresented: $isIntroShown, arrowEdge: .bottom) {
                        HydraIntroPopover {
                            model.settings.hasSeenHydraIntro = true
                            isIntroShown = false
                        }
                    }
                }
            }
            .frame(width: Self.cardsWidth)
            .padding(.leading, pairs.isEmpty ? 0 : Self.railWidth + Self.spacing)
            // The cards set the panel's height and the combos scroll inside it.
            .overlay(alignment: .topLeading) {
                if !pairs.isEmpty {
                    ModelComboRail(pairs: pairs, activeID: isTemporary ? nil : activePair?.id, thread: thread, actions: actions) {
                        openSide = nil
                        presentIntroIfNeeded()
                    }
                    .frame(width: Self.railWidth)
                }
            }
            .padding(Self.spacing)
            .onChange(of: activePair, initial: true) { _, pair in
                if let pair { rememberedPair = pair }
            }
            .task {
                // A combo names its models from its providers' catalogues, which this chat
                // may never have loaded.
                for provider in Set(pairs.flatMap { [$0.provider, $0.headsProvider] }) where provider != thread.provider {
                    await model.providers.loadCatalog(provider)
                }
            }
        }
    }

    private func toggle(_ side: Side) {
        openSide = openSide == side ? nil : side
    }

    private func presentIntroIfNeeded() {
        if !model.settings.hasSeenHydraIntro { isIntroShown = true }
    }

    private func temporaryBar(_ actions: ModelTeamActions) -> some View {
        HStack(spacing: 8) {
            Text("Temporary combo")
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
            Spacer(minLength: 8)
            Button {
                actions.saveTemporaryPair()
            } label: {
                Text("Save combo")
            }
            .chromePillButton(.compact)
            .help(Text("Keep this combo in Settings › Sub-agent Modes."))
        }
        .padding(.leading, 12)
        .frame(height: 28)
    }
}

/// How much of a card shows: all of it, its model list too, or one line while the other
/// card's list is open.
private enum ModelTeamFold {
    case resting, open, folded
}

private extension View {
    func modelTeamCard(_ fold: ModelTeamFold = .resting) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Chrome.overlay(0.05))
            }
    }
}

@MainActor
private func effortText(_ effort: String) -> String {
    String(format: Chrome.localized("%@ effort"), Chrome.localizedLowercased(ModelOption.effortTitle(effort)))
}

// MARK: - Combos

private struct ModelComboRail: View {
    @Environment(AppModel.self) private var model
    let pairs: [HydraPair]
    let activeID: UUID?
    let thread: ChatThread
    let actions: ModelTeamActions
    let didEnter: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Combos")
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.leading, 10)
                .frame(height: 28)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(pairs) { pair in
                            let blocker = blocker(pair)
                            ModelComboRow(
                                pair: pair,
                                title: HydraPairSummary.title(pair, registry: model.providers),
                                help: blocker ?? summary(pair),
                                isSelected: pair.id == activeID,
                                isEnabled: blocker == nil
                            ) {
                                actions.enter(pair, temporary: false)
                                didEnter()
                            }
                            .id(pair.id)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.never)
                .onAppear {
                    if let activeID { proxy.scrollTo(activeID) }
                }
                .onChange(of: activeID) { _, id in
                    // A combo just saved lands at the end, which may be out of sight.
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func blocker(_ pair: HydraPair) -> String? {
        if actions.crewIsLocked(thread) { return Chrome.localized("Switch when no sub-agents are at work.") }
        return actions.leadBlocker(pair.provider, for: thread)
    }

    /// "Opus 5.6 + 6.3 Astra · Lead medium, sub-agents high effort".
    private func summary(_ pair: HydraPair) -> String {
        [HydraPairSummary.modelsTitle(pair, registry: model.providers), HydraPairSummary.efforts(pair)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

private struct ModelComboRow: View {
    let pair: HydraPair
    let title: String
    let help: String
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                HydraFusedPairIcon(lead: pair.provider, heads: pair.headsProvider, size: 15, animates: false)
                Text(verbatim: title)
                    .font(.ui(size: 13, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minHeight: max(34, TypeScale.shared.ui(34)))
            .background { ModelTeamRowFill(isSelected: isSelected, isHighlighted: false, isHovering: isHovering && isEnabled) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .opacity(isEnabled || isSelected ? 1 : 0.45)
        .onHover { isHovering = $0 }
        .help(Text(verbatim: help))
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text(verbatim: help))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ModelTeamRowFill: View {
    let isSelected: Bool
    let isHighlighted: Bool
    let isHovering: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(isSelected ? Chrome.accent.opacity(isHighlighted ? 0.2 : 0.14) : Chrome.overlay(isHighlighted ? 0.1 : (isHovering ? 0.06 : 0)))
            .animation(Chrome.hover, value: isHovering)
    }
}

// MARK: - The lead

private struct ModelLeadCard: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    let actions: ModelTeamActions
    let fold: ModelTeamFold
    let toggle: () -> Void
    let close: () -> Void

    var body: some View {
        let option = model.providers.model(thread.model, for: thread.provider)
        let name = option?.shortName
            ?? thread.model.map { ModelPin(provider: thread.provider, modelID: $0).displayName }
            ?? thread.provider.displayName
        let efforts = option?.efforts ?? []
        let index = Self.effortIndex(thread.effort, option: option)

        if fold == .folded {
            ModelFoldedCard(title: "Lead", action: toggle) {
                ProviderIcon(provider: thread.provider, size: 14)
                Text(verbatim: name)
            } trailing: {
                if !efforts.isEmpty { Text(verbatim: effortText(efforts[index])) }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text("Lead")
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(height: 20)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    ModelNameButton(
                        provider: thread.provider,
                        name: name,
                        detail: ModelTeamList.source(of: option, on: thread.provider),
                        isOpen: fold == .open,
                        action: toggle
                    )
                    Spacer(minLength: 0)
                    if option?.supportsFast == true {
                        FastModeButton(isOn: Binding(
                            get: { thread.fastMode },
                            set: { isOn in
                                model.updateThread(thread.id) { $0.fastMode = isOn }
                                actions.rememberLeadSettings()
                            }
                        ))
                    }
                }
                .frame(height: 34)

                if fold == .open {
                    ModelTeamList(
                        thread: thread,
                        selected: ModelPin(provider: thread.provider, modelID: option?.id ?? thread.model ?? ""),
                        blocker: { actions.leadBlocker($0, for: thread) },
                        useAlone: actions.crewMode(of: thread) == nil || actions.crewIsLocked(thread) ? nil : { entry in
                            actions.useAlone(entry)
                            close()
                        },
                        choose: { entry in
                            actions.chooseLead(entry)
                            close()
                        }
                    )
                    .padding(.horizontal, -7)
                } else {
                    effort(option: option, efforts: efforts, index: index)
                    if thread.provider == .dsh {
                        agentMode
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, fold == .open ? 5 : 12)
            .modelTeamCard()
        }
    }

    static func effortIndex(_ effort: String?, option: ModelOption?) -> Int {
        let efforts = option?.efforts ?? []
        return effort.flatMap(efforts.firstIndex(of:))
            ?? option?.defaultEffort.flatMap(efforts.firstIndex(of:))
            ?? efforts.firstIndex(of: "medium")
            ?? 0
    }

    @ViewBuilder
    private func effort(option: ModelOption?, efforts: [String], index: Int) -> some View {
        if efforts.isEmpty {
            Text(verbatim: Chrome.localized(thread.provider == .minimaxCode
                ? "MiniMax Code has not advertised adjustable reasoning for this model."
                : "This model has one reasoning level."))
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.vertical, 6)
        } else {
            let title = Chrome.localized(ModelOption.effortTitle(efforts[index]))
            let pair = model.hydraModeIsOn(thread) ? model.hydraPair(for: thread) : nil
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("Reasoning effort")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                Text(verbatim: title)
                    .font(.ui(size: 14, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .contentTransition(.numericText())
            }
            .padding(.top, 4)
            .padding(.bottom, 5)
            .accessibilityHidden(true)
            EffortSlider(
                count: efforts.count,
                index: Binding(
                    get: { index },
                    set: { index in
                        withAnimation(.snappy(duration: 0.2)) {
                            model.updateThread(thread.id) { $0.effort = efforts[index] }
                        }
                        actions.rememberLeadSettings()
                    }
                ),
                fastMode: option?.supportsFast == true && thread.fastMode,
                brand: EffortBrand(provider: thread.provider, model: thread.model),
                pair: pair.map(EffortPairBrand.init),
                accessibilityTitle: title
            )
        }
    }

    private var agentMode: some View {
        HStack(spacing: 8) {
            Text("Agent mode")
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
            Spacer(minLength: 8)
            GlassPickerButton(
                options: DshAgentMode.allCases.map { ($0, $0.title) },
                selection: Binding(
                    get: { thread.dshMode ?? .standard },
                    set: { mode in model.updateThread(thread.id) { $0.dshMode = mode == .standard ? nil : mode } }
                )
            )
            .accessibilityLabel(Text("Agent mode"))
        }
        .padding(.top, 8)
    }
}

/// The model a card is on, which opens the card's list.
private struct ModelNameButton: View {
    let provider: ProviderKind
    let name: String
    let detail: String
    let isOpen: Bool
    var isEnabled = true
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ProviderIcon(provider: provider, size: 15)
                Text(verbatim: name)
                    .font(.ui(size: 15, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(verbatim: detail)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, 7)
            .frame(height: 30)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Chrome.overlay(isHovering && isEnabled ? 0.08 : 0))
                    .animation(Chrome.hover, value: isHovering)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .padding(.leading, -7)
        .onHover { isHovering = $0 }
        .help(Text("Choose a model"))
        .accessibilityLabel(Text(verbatim: "\(name), \(detail)"))
        .accessibilityHint(Text("Choose a model"))
        .accessibilityValue(Text(verbatim: Chrome.localized(isOpen ? "Expanded" : "Collapsed")))
    }
}

/// One line in a card's place while the other card's list is open.
private struct ModelFoldedCard<Content: View, Trailing: View>: View {
    let title: LocalizedStringKey
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @ViewBuilder let trailing: () -> Trailing

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.trailing, 4)
                content()
                    .font(.ui(size: 13, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                trailing()
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .modelTeamCard()
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Chrome.overlay(isHovering ? 0.04 : 0))
                    .animation(Chrome.hover, value: isHovering)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - The sub-agents

private struct ModelCrewCard: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    let actions: ModelTeamActions
    let rememberedPair: HydraPair?
    let fold: ModelTeamFold
    let toggle: () -> Void
    let close: () -> Void
    let didTurnOn: () -> Void

    @State private var isEffortMenuShown = false

    var body: some View {
        let mode = actions.crewMode(of: thread)
        let isLocked = actions.crewIsLocked(thread)
        let pair = mode == .chosen ? model.hydraPair(for: thread) : nil
        let crew = pair.map { actions.crew(of: $0, lead: thread.model) }
        let option = crew.flatMap { model.providers.model($0.modelID, for: $0.provider) }
        let name = option?.shortName
            ?? crew?.modelID.map { id in ModelPin(provider: crew?.provider ?? thread.provider, modelID: id).displayName }
            ?? crew?.provider.displayName ?? ""

        if fold == .folded {
            ModelFoldedCard(title: "Sub-agents", action: mode == .chosen && !isLocked ? toggle : close) {
                foldedContent(mode, crew: crew, name: name)
            } trailing: {
                if let crew, let effort = crewEffort(crew, option: option) { Text(verbatim: effortText(effort)) }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                header(isOn: mode != nil, isLocked: isLocked)
                ModelCrewModePicker(
                    mode: mode,
                    isEnabled: { !isLocked && ($0 != .adaptive || mode == .adaptive || model.canSwitchChimeraMode(thread.id)) },
                    choose: { choose($0, from: mode) }
                )
                .padding(.top, 6)

                HStack(spacing: 8) {
                    switch mode {
                    case nil:
                        note("Off. The lead works alone.")
                    case .same:
                        sameModelRow(isLocked: isLocked)
                    case .chosen:
                        if let crew { chosenModelRow(crew, option: option, name: name, isLocked: isLocked) }
                    case .adaptive:
                        note("Splits the work into roles, each on a model that suits it.")
                        switchRow("Auto-dispatch", isOn: Binding(
                            get: { model.settings.chimeraAutoDispatch },
                            set: { model.settings.chimeraAutoDispatch = $0 }
                        ))
                        .help(Text("Send sub-agents out as soon as the lead picks them, without waiting for you."))
                    }
                }
                .frame(minHeight: 36)
                .padding(.top, 6)

                if let pair, let fallback = model.hydraHeadsFallbackNote(of: pair) {
                    note(verbatim: fallback)
                        .padding(.bottom, 4)
                }

                if fold == .open, let crew {
                    ModelTeamList(
                        thread: thread,
                        selected: ModelPin(provider: crew.provider, modelID: crew.modelID ?? ""),
                        blocker: { _ in isLocked ? Chrome.localized("Switch when no sub-agents are at work.") : nil },
                        useAlone: nil,
                        choose: { entry in
                            if entry.provider != crew.provider || entry.option.id != crew.modelID { actions.chooseCrew(entry) }
                            close()
                        }
                    )
                    .padding(.horizontal, -7)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, fold == .open ? 5 : 8)
            .modelTeamCard()
        }
    }

    private func choose(_ next: ModelTeamActions.CrewMode, from mode: ModelTeamActions.CrewMode?) {
        guard next != mode else { return }
        close()
        switch next {
        case .same: actions.useSameModel()
        case .chosen: actions.useChosenModel(remembered: rememberedPair)
        case .adaptive: actions.useAdaptive()
        }
        if mode == nil { didTurnOn() }
    }

    private func header(isOn: Bool, isLocked: Bool) -> some View {
        HStack(spacing: 8) {
            Text("Sub-agents")
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if isLocked {
                Text("At work, switch when they finish")
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
            SettingsSwitch(isOn: Binding(
                get: { isOn },
                set: { on in
                    close()
                    if on {
                        actions.useSameModel()
                        didTurnOn()
                    } else {
                        actions.turnCrewOff()
                    }
                }
            ))
            .disabled(isLocked)
            .accessibilityLabel(Text("Sub-agents"))
        }
        .frame(height: 20)
    }

    @ViewBuilder
    private func foldedContent(_ mode: ModelTeamActions.CrewMode?, crew: ModelTeamActions.Crew?, name: String) -> some View {
        switch mode {
        case nil:
            Text("Off")
        case .same:
            Text("Same model")
        case .chosen:
            if let crew { ProviderIcon(provider: crew.provider, size: 14) }
            Text(verbatim: name)
        case .adaptive:
            Text("Adaptive")
        }
    }

    // MARK: Same model

    @ViewBuilder
    private func sameModelRow(isLocked: Bool) -> some View {
        let option = model.providers.model(thread.model, for: thread.provider)
        note(verbatim: String(format: Chrome.localized("Also %@"), option?.shortName ?? thread.provider.displayName))
        if let option, !option.efforts.isEmpty {
            let standard = model.inheritedHeadsEffort(for: thread, scale: option.efforts)
            effortMenu(
                option.efforts,
                current: model.sameModelCrewEffort(for: thread),
                standard: standard ?? "",
                isLocked: isLocked
            ) { actions.setSameModelEffort($0) }
        }
    }

    // MARK: Specific model

    @ViewBuilder
    private func chosenModelRow(_ crew: ModelTeamActions.Crew, option: ModelOption?, name: String, isLocked: Bool) -> some View {
        ModelNameButton(
            provider: crew.provider,
            name: name,
            detail: ModelTeamList.source(of: option, on: crew.provider),
            isOpen: fold == .open,
            isEnabled: !isLocked,
            action: toggle
        )
        Spacer(minLength: 0)
        if let efforts = option?.efforts, !efforts.isEmpty {
            effortMenu(efforts, current: crewEffort(crew, option: option), standard: nil, isLocked: isLocked) { value in
                if let value { actions.setCrewEffort(value) }
            }
        }
    }

    /// The sub-agents' effort in words, which opens the model's scale. With a `standard`
    /// the menu starts with it as the default, in force while nothing is chosen; empty
    /// text is a default only the provider knows.
    private func effortMenu(
        _ efforts: [String],
        current: String?,
        standard: String?,
        isLocked: Bool,
        choose: @escaping (String?) -> Void
    ) -> some View {
        let shown = current ?? standard ?? ""
        return Button {
            isEffortMenuShown.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: effortText(shown))
                    .font(.ui(.callout))
                Image(systemName: "chevron.down")
                    .font(Chrome.chevronFont)
            }
            .foregroundStyle(Chrome.secondaryText)
            .frame(height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(isLocked)
        .fixedSize()
        .help(Text("Sub-agent reasoning effort"))
        .accessibilityLabel(Text("Sub-agent reasoning effort"))
        .accessibilityValue(Text(verbatim: Chrome.localized(ModelOption.effortTitle(shown))))
        .anchoredPopover(isPresented: $isEffortMenuShown, arrowEdge: .bottom) {
            PopoverMenu(scrolls: false) {
                if let standard {
                    PopoverItem(
                        standard.isEmpty ? Chrome.localized("Default") : String(format: Chrome.localized("Default (%@)"), Chrome.localizedLowercased(ModelOption.effortTitle(standard))),
                        isChecked: current == nil,
                        localizesTitle: false
                    ) { choose(nil) }
                }
                ForEach(efforts, id: \.self) { value in
                    PopoverItem(ModelOption.effortTitle(value), isChecked: value == current) { choose(value) }
                }
            }
        }
    }

    /// What the sub-agents run at: the combo's own effort, else what the launch works out,
    /// else the model's default.
    private func crewEffort(_ crew: ModelTeamActions.Crew, option: ModelOption?) -> String? {
        guard let option, !option.efforts.isEmpty else { return nil }
        let effort = crew.effort ?? model.hydraLaunch(for: thread)?.workerEffort
        return effort.flatMap { option.efforts.contains($0) ? $0 : nil } ?? option.defaultEffort
    }

    // MARK: Parts

    private func note(_ text: String) -> some View {
        note(verbatim: Chrome.localized(text))
    }

    private func note(verbatim text: String) -> some View {
        Text(verbatim: text)
            .font(.ui(.callout))
            .foregroundStyle(Chrome.secondaryText)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func switchRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 7) {
            Text(verbatim: Chrome.localized(title))
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
            SettingsSwitch(isOn: isOn)
                .accessibilityLabel(Text(verbatim: Chrome.localized(title)))
        }
        .fixedSize()
    }
}

/// The three ways to run sub-agents, in equal parts across the card. Nothing is chosen
/// while they are off, and choosing one turns them on.
private struct ModelCrewModePicker: View {
    let mode: ModelTeamActions.CrewMode?
    let isEnabled: (ModelTeamActions.CrewMode) -> Bool
    let choose: (ModelTeamActions.CrewMode) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var knob

    var body: some View {
        HStack(spacing: 0) {
            segment(.same, title: "Same model")
            segment(.chosen, title: "Specific model")
            segment(.adaptive, title: "Adaptive")
        }
        .padding(3)
        .background { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Chrome.overlay(0.07)) }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: mode)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Sub-agents"))
    }

    private func segment(_ value: ModelTeamActions.CrewMode, title: String) -> some View {
        let isSelected = value == mode
        let isEnabled = isEnabled(value)
        return Button {
            choose(value)
        } label: {
            Text(verbatim: Chrome.localized(title))
                .font(.ui(.callout, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.85))
                            .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                            .matchedGeometryEffect(id: "knob", in: knob)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .opacity(isEnabled || isSelected ? 1 : 0.45)
        .help(Text(verbatim: isEnabled ? "" : Chrome.localized("Switch when no sub-agents are at work.")))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
