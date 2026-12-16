import SwiftUI

/// Black-box experimental settings page surfaced when Experimental is enabled under Extensions.
struct ExperimentalSettingsPage: View {
    @Environment(AppModel.self) private var model

    private enum VerificationState: Equatable {
        case idle
        case checking
        case verified(Int)
        case failed(String)
    }

    private static let providerOptions: [(value: DecisionProviderKind, title: String)] =
        DecisionProviderKind.allCases.map { ($0, $0.displayName) }
    private static let wireFormatOptions: [(value: DecisionWireFormat, title: String)] =
        DecisionWireFormat.allCases.map { ($0, $0.displayName) }

    private static let helpsItems: [String] = [
        "Keeps key tool outputs verbatim during long Tivano Code sessions instead of summarizing away details you still need.",
        "Focuses large sub-agent reviews on higher-risk changes and flags subtle rule slips before work lands.",
        "Runs quick visual checks on interface screenshots when your configured decision model supports images.",
    ]

    private static let risksItems: [String] = [
        "Redacted conversation snippets and change diffs, plus unredacted interface screenshots, are sent to your configured decision provider; some preview endpoints may temporarily cache image inputs.",
        "Background checks add extra network requests, latency, and API usage billed to your own key.",
        "Signals are advisory only and never replace your own judgment, tests, or code review.",
    ]

    @State private var modelIDDraft = ""
    @State private var customBaseURLDraft = ""
    @State private var apiKeyDraft = ""
    @State private var showsAPIKey = false
    @State private var showsModelPresets = false
    @State private var verificationState: VerificationState = .idle
    @State private var verifyTask: Task<Void, Never>?
    @State private var verifyGeneration: UInt64 = 0

    var body: some View {
        @Bindable var settings = model.settings
        let config = settings.decisionModelConfig
        let provider = config.provider
        let watchedKeyInput = settings.rawDecisionKeychainInput(for: provider)

        VStack(alignment: .leading, spacing: Chrome.pageSectionSpacing) {
            ExperimentalLeadCard()

            ChromeSection(title: "Decision model") {
                ChromeCard {
                    ChromeRow(
                        title: "Enable decision model",
                        detail: "Silently assists across long sessions, large reviews, and visual checks using your configured decision model."
                    ) {
                        SettingsSwitch(isOn: $settings.experimentalDecisionModelEnabled)
                            .accessibilityLabel(Text("Enable decision model"))
                    }

                    ChromeRowDivider()
                    providerRow(config: config, settings: settings)

                    ChromeRowDivider()
                    modelRow(provider: provider)

                    if provider == .custom {
                        ChromeRowDivider()
                        endpointURLRow

                        ChromeRowDivider()
                        protocolRow(config: config, settings: settings)
                    }

                    ChromeRowDivider()
                    apiKeyRow(provider: provider, settings: settings)

                    ChromeRowDivider()
                    connectionRow
                }
            }

            ChromeSection(title: "How it helps & risks") {
                ChromeCard {
                    DecisionInfoBlock(
                        title: "What it helps with",
                        items: Self.helpsItems
                    )
                    ChromeRowDivider()
                    DecisionInfoBlock(
                        title: "Risks to keep in mind",
                        items: Self.risksItems
                    )
                }
            }
        }
        .onAppear {
            syncDrafts(from: settings)
        }
        .onDisappear {
            verifyTask?.cancel()
            verifyTask = nil
        }
        .onChange(of: config.provider) { _, nextProvider in
            showsModelPresets = false
            let nextModel = settings.decisionModelConfig.modelID
            if modelIDDraft != nextModel {
                modelIDDraft = nextModel
            }
            let nextURL = settings.decisionModelConfig.customBaseURL
            if customBaseURLDraft != nextURL {
                customBaseURLDraft = nextURL
            }
            let nextKey = settings.rawDecisionKeychainInput(for: nextProvider)
            if apiKeyDraft != nextKey {
                apiKeyDraft = nextKey
            }
            clearVerificationStatus()
        }
        .onChange(of: config.modelID) { _, value in
            if modelIDDraft != value {
                modelIDDraft = value
            }
            clearVerificationStatus()
        }
        .onChange(of: config.customBaseURL) { _, value in
            if customBaseURLDraft != value {
                customBaseURLDraft = value
            }
            clearVerificationStatus()
        }
        .onChange(of: config.customWireFormat) { _, _ in
            clearVerificationStatus()
        }
        .onChange(of: watchedKeyInput) { _, value in
            if apiKeyDraft != value {
                apiKeyDraft = value
            }
            clearVerificationStatus()
        }
    }

    private func providerRow(config: DecisionModelConfig, settings: AppSettings) -> some View {
        ChromeRow(title: "Provider") {
            GlassPickerButton(
                options: Self.providerOptions,
                selection: Binding<DecisionProviderKind>(
                    get: { config.provider },
                    set: { selected in
                        guard selected != settings.decisionModelConfig.provider else { return }
                        showsModelPresets = false
                        var updated = settings.decisionModelConfig
                        updated.provider = selected
                        if selected != .custom {
                            updated.modelID = selected.defaultModel
                        } else if updated.modelID.trimmed.isEmpty {
                            updated.modelID = selected.defaultModel
                        }
                        settings.decisionModelConfig = updated
                        modelIDDraft = updated.modelID
                        apiKeyDraft = settings.rawDecisionKeychainInput(for: selected)
                        clearVerificationStatus()
                    }
                )
            )
            .accessibilityLabel(Text("Provider"))
        }
    }

    private func modelRow(provider: DecisionProviderKind) -> some View {
        let presets = provider.presetModels
        let promptText = provider.defaultModel.trimmed.isEmpty ? "model-id" : provider.defaultModel
        return ChromeRow(title: "Model") {
            HStack(spacing: 8) {
                TextField("", text: $modelIDDraft, prompt: Text(verbatim: promptText))
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12, design: .monospaced))
                    .frame(width: 212)
                    .onChange(of: modelIDDraft) { _, value in
                        handleModelIDEdit(value)
                    }

                if !presets.isEmpty {
                    Button {
                        showsModelPresets.toggle()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(Chrome.chevronFont)
                    }
                    .chromePillButton(.compact, iconOnly: true)
                    .help(Text(verbatim: Chrome.localized("Preset models")))
                    .accessibilityLabel(Text("Preset models"))
                    .anchoredPopover(isPresented: $showsModelPresets, arrowEdge: .bottom) {
                        PopoverMenu(scrolls: false) {
                            PopoverSectionHeader("Preset models")
                            ForEach(presets, id: \.self) { preset in
                                PopoverItem(
                                    preset,
                                    isChecked: modelIDDraft.trimmed == preset,
                                    localizesTitle: false
                                ) {
                                    applyModelPreset(preset)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var endpointURLRow: some View {
        ChromeRow(
            title: "Endpoint URL",
            detail: "Base URL used for custom decision requests."
        ) {
            TextField("", text: $customBaseURLDraft, prompt: Text(verbatim: "https://api.example.com/v1"))
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12, design: .monospaced))
                .frame(width: 240)
                .onChange(of: customBaseURLDraft) { _, value in
                    handleCustomBaseURLEdit(value)
                }
        }
    }

    private func protocolRow(config: DecisionModelConfig, settings: AppSettings) -> some View {
        ChromeRow(
            title: "Protocol",
            detail: "Wire format used to send decision requests."
        ) {
            GlassPickerButton(
                options: Self.wireFormatOptions,
                selection: Binding<DecisionWireFormat>(
                    get: { config.customWireFormat },
                    set: { selected in
                        guard selected != settings.decisionModelConfig.customWireFormat else { return }
                        var updated = settings.decisionModelConfig
                        updated.customWireFormat = selected
                        settings.decisionModelConfig = updated
                        clearVerificationStatus()
                    }
                )
            )
            .accessibilityLabel(Text("Protocol"))
        }
    }

    private func apiKeyRow(provider: DecisionProviderKind, settings: AppSettings) -> some View {
        let placeholder = Chrome.localized("sk-…")
        let toggleHelp = Chrome.localized(showsAPIKey ? "Hide the API key" : "Show the API key")
        return ChromeRow(
            title: "API key",
            detail: apiKeyDetail(for: provider, settings: settings),
            localizesDetail: false
        ) {
            HStack(spacing: 8) {
                Group {
                    if showsAPIKey {
                        TextField("", text: $apiKeyDraft, prompt: Text(verbatim: placeholder))
                    } else {
                        SecureField("", text: $apiKeyDraft, prompt: Text(verbatim: placeholder))
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12, design: .monospaced))
                .frame(width: 212)
                .onChange(of: apiKeyDraft) { _, value in
                    handleAPIKeyEdit(value, provider: provider)
                }

                Button {
                    showsAPIKey.toggle()
                } label: {
                    Image(systemName: showsAPIKey ? "eye.slash" : "eye")
                        .font(.ui(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Chrome.secondaryText)
                .help(Text(verbatim: toggleHelp))
                .accessibilityLabel(Text(verbatim: toggleHelp))
            }
        }
    }

    private var connectionRow: some View {
        let isChecking = verificationState == .checking
        return ChromeRow(
            title: "Connection",
            detail: verificationStatusText,
            localizesDetail: false
        ) {
            HStack(spacing: 8) {
                if isChecking {
                    ProgressView().controlSize(.mini)
                }
                Button("Verify") {
                    verifyConnection()
                }
                .chromePillButton(.compact)
                .disabled(isChecking)
            }
        }
    }

    private var verificationStatusText: String? {
        switch verificationState {
        case .idle:
            nil
        case .checking:
            Chrome.localized("Checking…")
        case .verified(let latencyMs):
            String(format: Chrome.localized("Verified · %d ms"), latencyMs)
        case .failed(let reason):
            reason
        }
    }

    private func apiKeyDetail(for provider: DecisionProviderKind, settings: AppSettings) -> String {
        if let error = settings.decisionKeyStoreErrors[provider] {
            return String(
                format: Chrome.localized("Couldn't save to your Keychain (%@). The key works until you quit Tivano; enter it again to retry."),
                error
            )
        }
        if apiKeyDraft.trimmed.isEmpty,
           case .environment(let envName) = settings.decisionKeySource(for: provider) {
            return String(format: Chrome.localized("Using %@ from environment"), envName)
        }
        return Chrome.localized("Stored in your macOS Keychain.")
    }

    private func syncDrafts(from settings: AppSettings) {
        let config = settings.decisionModelConfig
        modelIDDraft = config.modelID
        customBaseURLDraft = config.customBaseURL
        apiKeyDraft = settings.rawDecisionKeychainInput(for: config.provider)
    }

    private func applyModelPreset(_ preset: String) {
        modelIDDraft = preset
        handleModelIDEdit(preset)
    }

    private func handleModelIDEdit(_ value: String) {
        guard value != model.settings.decisionModelConfig.modelID else { return }
        var updated = model.settings.decisionModelConfig
        updated.modelID = value
        model.settings.decisionModelConfig = updated
        clearVerificationStatus()
    }

    private func handleCustomBaseURLEdit(_ value: String) {
        guard value != model.settings.decisionModelConfig.customBaseURL else { return }
        var updated = model.settings.decisionModelConfig
        updated.customBaseURL = value
        model.settings.decisionModelConfig = updated
        clearVerificationStatus()
    }

    private func handleAPIKeyEdit(_ value: String, provider: DecisionProviderKind) {
        guard value != model.settings.rawDecisionKeychainInput(for: provider) else { return }
        model.settings.setRawDecisionKeychainInput(value, for: provider)
        clearVerificationStatus()
    }

    private func clearVerificationStatus() {
        verifyTask?.cancel()
        verifyTask = nil
        verifyGeneration &+= 1
        if verificationState != .idle {
            verificationState = .idle
        }
    }

    private func verifyConnection() {
        verifyTask?.cancel()
        verifyTask = nil

        let settings = model.settings
        let snapshot = settings.decisionModelConfig
        if snapshot.resolvedModelID.isEmpty {
            verificationState = .failed(Chrome.localized("Enter a model ID first."))
            return
        }
        if snapshot.provider == .custom && snapshot.customBaseURL.trimmed.isEmpty {
            verificationState = .failed(Chrome.localized("Enter an endpoint URL first."))
            return
        }
        let apiKey = settings.decisionAPIKey(for: snapshot.provider).trimmed
        if snapshot.provider != .custom && apiKey.isEmpty {
            verificationState = .failed(Chrome.localized("Enter an API key first."))
            return
        }
        guard snapshot.isConfigured(apiKey: apiKey) else {
            verificationState = .failed(Chrome.localized("Check the endpoint URL, model ID, and API key."))
            return
        }
        let runtime = DecisionResolvedRuntimeConfig(config: snapshot, apiKey: apiKey)

        verifyGeneration &+= 1
        let generation = verifyGeneration
        verificationState = .checking

        verifyTask = Task {
            let result = await DecisionClient.verifyConnection(runtime: runtime)
            guard !Task.isCancelled, verifyGeneration == generation else { return }
            verifyTask = nil
            switch result {
            case .success(let latencyMs):
                verificationState = .verified(max(1, latencyMs))
            case .failure(let failure):
                verificationState = .failed(Self.conciseFailureReason(for: failure))
            }
        }
    }

    private static func conciseFailureReason(for failure: DecisionFailure) -> String {
        let raw = failure.description.trimmed
        if raw.isEmpty {
            return Chrome.localized("Verification failed. Check your settings and API key.")
        }
        let firstLine = raw.components(separatedBy: .newlines)
            .map(\.trimmed)
            .first { !$0.isEmpty } ?? raw
        if firstLine.count > 140 {
            return String(firstLine.prefix(139)) + "…"
        }
        return firstLine
    }
}

private struct ExperimentalLeadCard: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "flask.fill")
                .font(.ui(.body))
                .foregroundStyle(Chrome.accent)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Try early capabilities on your terms")
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Experimental features stay off by default and may evolve or be removed. Turning off Experimental in Extensions pauses them immediately without erasing your settings.")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Chrome.primaryText.opacity(0.05))
        )
    }
}

private struct DecisionInfoBlock: View {
    let title: String
    let items: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: Chrome.localized(title))
                .font(.ui(.body, weight: .medium))
                .foregroundStyle(Chrome.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "•")
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText)
                            .accessibilityHidden(true)
                        Text(verbatim: Chrome.localized(item))
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Chrome.contentHorizontalPadding)
        .padding(.vertical, 12)
    }
}
