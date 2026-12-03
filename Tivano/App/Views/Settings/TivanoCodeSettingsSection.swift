import SwiftUI

/// Settings card for Tivano Code (built-in BYOK engine), managing endpoints,
/// credentials, model discovery, manual models, and preset usage inline.
struct TivanoCodeSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var expandedEndpointIDs: Set<String> = []
    @State private var showsAddMenu = false

    var body: some View {
        let settings = model.settings
        let endpoints = settings.byokEndpoints

        ChromeCard {
            headerRow(endpoints: endpoints, settings: settings)
            if endpoints.isEmpty {
                ChromeRowDivider()
                ChromeRow(
                    title: "No endpoints configured",
                    detail: "Add a starter preset or a custom OpenAI Chat or Anthropic Messages endpoint."
                ) {
                    EmptyView()
                }
            } else {
                ForEach(endpoints) { endpoint in
                    ChromeRowDivider()
                    BYOKEndpointRow(
                        endpoint: endpoint,
                        isExpanded: expandedEndpointIDs.contains(endpoint.id),
                        onToggleExpanded: { toggleExpanded(endpoint.id) },
                        onUpdate: { updated in updateEndpoint(updated) },
                        onRemove: { removeEndpoint(id: endpoint.id) }
                    )
                }
            }
        }
    }

    private func headerRow(endpoints: [BYOKEndpoint], settings: AppSettings) -> some View {
        HStack(spacing: 12) {
            ProviderIcon(provider: .tivanoCode, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ProviderKind.tivanoCode.displayName)
                    .font(.ui(.title3, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: headerSummary(endpoints: endpoints, settings: settings))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            }
            Spacer(minLength: 8)
            Button {
                showsAddMenu.toggle()
            } label: {
                Label {
                    Text(verbatim: Chrome.localized("Add endpoint"))
                } icon: {
                    Image.themed("plus")
                }
            }
            .chromePillButton()
            .help(Text(verbatim: Chrome.localized("Add endpoint")))
            .accessibilityLabel(Text(verbatim: Chrome.localized("Add endpoint")))
            .anchoredPopover(isPresented: $showsAddMenu, arrowEdge: .bottom) {
                PopoverMenu(scrolls: false) {
                    PopoverSectionHeader("Starter presets")
                    ForEach(BYOKCatalog.endpointTemplates()) { template in
                        PopoverItem(
                            template.name,
                            detail: Self.hostLabel(for: template.baseURL),
                            localizesTitle: false
                        ) {
                            addTemplateEndpoint(template)
                        }
                    }
                    PopoverDivider()
                    PopoverSectionHeader("Custom")
                    PopoverItem("Custom OpenAI Chat") {
                        addCustomEndpoint(wireProtocol: .openAIChat)
                    }
                    PopoverItem("Custom Anthropic Messages") {
                        addCustomEndpoint(wireProtocol: .anthropicMessages)
                    }
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, Chrome.rowControlTrailingPadding)
        .padding(.vertical, 14)
    }

    private func headerSummary(endpoints: [BYOKEndpoint], settings: AppSettings) -> String {
        guard !endpoints.isEmpty else {
            return Chrome.localized("No endpoints configured")
        }
        let readyEndpoints = endpoints.filter { endpoint in
            guard endpoint.isEnabled else { return false }
            if endpoint.auth == .none { return true }
            return !settings.byokAPIKey(for: endpoint).trimmed.isEmpty
        }
        let catalogCount = model.providers.models(for: .tivanoCode).count
        let modelCount = catalogCount > 0 ? catalogCount : readyEndpoints.reduce(0) { $0 + $1.models.count }
        let endpointText = String(format: Chrome.localized("%lld of %lld endpoints ready"), readyEndpoints.count, endpoints.count)
        let modelText = modelCount == 1
            ? Chrome.localized("1 model")
            : String(format: Chrome.localized("%lld models"), modelCount)
        return "\(endpointText) · \(modelText)"
    }

    private func toggleExpanded(_ id: String) {
        withAnimation(Chrome.panelSlide) {
            if expandedEndpointIDs.contains(id) {
                expandedEndpointIDs.remove(id)
            } else {
                expandedEndpointIDs.insert(id)
            }
        }
    }

    private func updateEndpoint(_ updated: BYOKEndpoint) {
        var list = model.settings.byokEndpoints
        guard let index = list.firstIndex(where: { $0.id == updated.id }) else { return }
        guard list[index] != updated else { return }
        list[index] = updated
        model.settings.byokEndpoints = list
    }

    private func removeEndpoint(id: String) {
        withAnimation(Chrome.panelSlide) {
            expandedEndpointIDs.remove(id)
            model.settings.byokEndpoints = model.settings.byokEndpoints.filter { $0.id != id }
        }
        Task {
            await model.providers.refresh(.tivanoCode)
            await model.providers.loadCatalog(.tivanoCode, force: true)
        }
    }

    private func addTemplateEndpoint(_ template: BYOKEndpoint) {
        let existingIDs = Set(model.settings.byokEndpoints.map(\.id))
        var endpoint = template
        endpoint.isEnabled = true
        if existingIDs.contains(endpoint.id) {
            let uniqueID = uniqueEndpointID(base: endpoint.id, existing: existingIDs)
            endpoint.id = uniqueID
            if case .keychain = endpoint.auth {
                endpoint.auth = .keychain(account: "BYOK API Key (\(uniqueID))")
            }
        }
        var list = model.settings.byokEndpoints
        list.append(endpoint)
        withAnimation(Chrome.panelSlide) {
            model.settings.byokEndpoints = list
            expandedEndpointIDs.insert(endpoint.id)
        }
        Task {
            await model.providers.refresh(.tivanoCode)
            await model.providers.loadCatalog(.tivanoCode, force: true)
        }
    }

    private func addCustomEndpoint(wireProtocol: WireProtocol) {
        let existingIDs = Set(model.settings.byokEndpoints.map(\.id))
        var endpoint: BYOKEndpoint = switch wireProtocol {
        case .anthropicMessages:
            BYOKCatalog.customAnthropicEndpoint()
        case .openAIChat, .openAIResponses:
            BYOKCatalog.customOpenAIEndpoint()
        }
        if existingIDs.contains(endpoint.id) {
            let uniqueID = uniqueEndpointID(base: endpoint.id, existing: existingIDs)
            endpoint.id = uniqueID
            endpoint.auth = .keychain(account: "BYOK API Key (\(uniqueID))")
        }
        var list = model.settings.byokEndpoints
        list.append(endpoint)
        withAnimation(Chrome.panelSlide) {
            model.settings.byokEndpoints = list
            expandedEndpointIDs.insert(endpoint.id)
        }
    }

    private func uniqueEndpointID(base: String, existing: Set<String>) -> String {
        var suffix = 2
        while existing.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }

    fileprivate static func hostLabel(for rawURL: String) -> String {
        let trimmed = rawURL.trimmed
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host
        }
        return trimmed.isEmpty ? Chrome.localized("No URL") : trimmed
    }
}

private struct BYOKEndpointRow: View {
    @Environment(AppModel.self) private var model
    let endpoint: BYOKEndpoint
    let isExpanded: Bool
    let onToggleExpanded: () -> Void
    let onUpdate: (BYOKEndpoint) -> Void
    let onRemove: () -> Void

    private var protocolLabel: String {
        switch endpoint.wireProtocol {
        case .openAIChat: "OpenAI Chat"
        case .anthropicMessages: "Anthropic Messages"
        case .openAIResponses: "OpenAI Responses"
        }
    }

    private var stateLabel: String {
        if !endpoint.isEnabled {
            return Chrome.localized("Off")
        }
        if endpoint.auth == .none {
            return Chrome.localized("No key required")
        }
        let key = model.settings.byokAPIKey(for: endpoint).trimmed
        return Chrome.localized(key.isEmpty ? "API key required" : "Configured")
    }

    private var rowDetail: String {
        let host = endpoint.presetKind == .zai
            ? model.settings.zaiRegion.host
            : TivanoCodeSettingsSection.hostLabel(for: endpoint.baseURL)
        let modelCount = endpoint.models.count
        let modelsText = modelCount == 1
            ? Chrome.localized("1 model")
            : String(format: Chrome.localized("%lld models"), modelCount)
        return [host, protocolLabel, modelsText, stateLabel].joined(separator: " · ")
    }

    var body: some View {
        let title = endpoint.name.trimmed.isEmpty ? endpoint.id : endpoint.name
        VStack(alignment: .leading, spacing: 0) {
            ChromeRow(
                title: title,
                detail: rowDetail,
                localizesDetail: false,
                localizesTitle: false
            ) {
                HStack(spacing: 8) {
                    SettingsSwitch(isOn: Binding(
                        get: { endpoint.isEnabled },
                        set: { enabled in
                            var updated = endpoint
                            updated.isEnabled = enabled
                            onUpdate(updated)
                            Task {
                                await model.providers.refresh(.tivanoCode)
                                await model.providers.loadCatalog(.tivanoCode, force: true)
                            }
                        }
                    ))
                    .accessibilityLabel(Text(verbatim: title))

                    Button(action: onToggleExpanded) {
                        Image(systemName: "chevron.right")
                            .font(.ui(.caption, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: Chrome.capsuleContentHeight, height: Chrome.capsuleContentHeight)
                            .contentShape(.rect)
                    }
                    .buttonStyle(ChromeQuietButtonStyle())
                    .help(Text(verbatim: Chrome.localized(isExpanded ? "Collapse endpoint settings" : "Configure endpoint")))
                    .accessibilityLabel(Text(verbatim: title))
                    .accessibilityValue(Text(verbatim: Chrome.localized(isExpanded ? "Expanded" : "Collapsed")))
                }
            }

            ChromeReveal(isExpanded: isExpanded) {
                BYOKEndpointDrawer(
                    endpoint: endpoint,
                    isExpanded: isExpanded,
                    onUpdate: onUpdate,
                    onRemove: onRemove
                )
            }
            .clipped()
        }
    }
}

private struct BYOKEndpointDrawer: View {
    @Environment(AppModel.self) private var model
    let endpoint: BYOKEndpoint
    let isExpanded: Bool
    let onUpdate: (BYOKEndpoint) -> Void
    let onRemove: () -> Void

    private enum AuthKind: String, CaseIterable, Hashable {
        case keychain
        case env
        case none

        var title: String {
            switch self {
            case .keychain: "Keychain"
            case .env: "Environment variable"
            case .none: "None"
            }
        }
    }

    private static let protocolOptions: [(value: WireProtocol, title: String)] = [
        (.openAIChat, "OpenAI Chat"),
        (.anthropicMessages, "Anthropic Messages"),
    ]

    private static let authOptions: [(value: AuthKind, title: String)] = AuthKind.allCases.map { ($0, $0.title) }
    private static let zaiRegionOptions: [(value: ZaiRegion, title: String)] = ZaiRegion.allCases.map { ($0, $0.title) }

    @State private var nameDraft = ""
    @State private var baseURLDraft = ""
    @State private var apiKeyDraft = ""
    @State private var envVarDraft = ""
    @State private var showsAPIKey = false
    @State private var keyCheckTask: Task<Void, Never>?
    @State private var isTesting = false
    @State private var isFetchingModels = false
    @State private var statusMessage: String?

    @State private var isAddingModel = false
    @State private var newModelID = ""
    @State private var newModelName = ""
    @State private var newModelContext = "128000"
    @State private var newModelVision = false
    @State private var newModelEfforts = ""

    private var isBuiltInDefault: Bool {
        switch endpoint.presetKind {
        case .deepseek, .meta, .zai: true
        default: false
        }
    }

    private var authKind: AuthKind {
        switch endpoint.auth {
        case .keychain: .keychain
        case .env: .env
        case .none: .none
        }
    }

    private var keychainAccount: String? {
        if case .keychain(let account) = endpoint.auth { return account }
        return nil
    }

    private var envVariableName: String? {
        if case .env(let variable) = endpoint.auth { return variable }
        return nil
    }

    private var defaultKeychainAccount: String {
        switch endpoint.presetKind {
        case .deepseek: "DeepSeek API Key"
        case .meta: "Meta API Key"
        case .zai: "Z.ai API Key"
        case .anthropic: "Anthropic API Key"
        case .openai: "OpenAI API Key"
        case .openrouter: "OpenRouter API Key"
        case .gemini: "Gemini API Key"
        case .ollama, nil: "BYOK API Key (\(endpoint.id))"
        }
    }

    private var defaultEnvVariable: String {
        switch endpoint.presetKind {
        case .deepseek: "DEEPSEEK_API_KEY"
        case .meta: "MODEL_API_KEY"
        case .zai: "ZAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openai: "OPENAI_API_KEY"
        case .openrouter: "OPENROUTER_API_KEY"
        case .gemini: "GEMINI_API_KEY"
        case .ollama, nil: "API_KEY"
        }
    }

    private var dashboardHint: String? {
        switch endpoint.presetKind {
        case .deepseek: "platform.deepseek.com"
        case .meta: "dev.meta.ai"
        case .zai: model.settings.zaiRegion.apiKeySource
        case .anthropic: "console.anthropic.com"
        case .openai: "platform.openai.com"
        case .openrouter: "openrouter.ai/keys"
        case .gemini: "aistudio.google.com/apikey"
        case .ollama, nil: nil
        }
    }

    private var usageRefreshKey: String {
        let hasKey = !model.settings.byokAPIKey(for: endpoint).trimmed.isEmpty
        return "\(endpoint.id)-\(isExpanded)-\(model.settings.showsProviderUsage)-\(hasKey)-\(model.settings.zaiRegion.rawValue)"
    }

    var body: some View {
        let settings = model.settings
        let watchedKeyInput: String? = keychainAccount.map { settings.rawBYOKKeychainInput(account: $0) }
        let hasKey = !settings.byokAPIKey(for: endpoint).trimmed.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            nameRow
            baseURLOrRegionRow(settings: settings)
            protocolRow
            authSourceRow
            credentialRow(settings: settings)
            connectionRow
            if settings.showsProviderUsage && hasKey {
                if endpoint.presetKind == .deepseek {
                    CreditsView(provider: .tivanoCode, modelID: "deepseek/")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                } else if endpoint.presetKind == .zai {
                    PlanLimitsView(provider: .tivanoCode, modelID: "zai/")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
            }
            modelsSection
            if !isBuiltInDefault {
                removeRow
            }
        }
        .padding(.bottom, 6)
        .background(Chrome.overlay(0.02))
        .onAppear { syncDraftsFromEndpoint() }
        .onDisappear { keyCheckTask?.cancel() }
        .onChange(of: endpoint.id) { _, _ in syncDraftsFromEndpoint() }
        .onChange(of: endpoint.baseURL) { _, value in
            if baseURLDraft != value { baseURLDraft = value }
        }
        .onChange(of: endpoint.name) { _, value in
            if nameDraft != value { nameDraft = value }
        }
        .onChange(of: watchedKeyInput) { _, value in
            if let value, value != apiKeyDraft { apiKeyDraft = value }
        }
        .task(id: usageRefreshKey) {
            guard isExpanded, settings.showsProviderUsage, hasKey else { return }
            if endpoint.presetKind == .deepseek {
                model.providers.refreshCredits(.tivanoCode)
            } else if endpoint.presetKind == .zai {
                model.providers.refreshPlanLimits(.tivanoCode)
            }
        }
    }

    private var nameRow: some View {
        ChromeRow(title: "Name") {
            TextField("", text: $nameDraft, prompt: Text(verbatim: endpoint.id))
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12))
                .frame(width: 240)
                .onChange(of: nameDraft) { _, value in
                    guard value != endpoint.name else { return }
                    var updated = endpoint
                    updated.name = value
                    onUpdate(updated)
                }
        }
    }

    @ViewBuilder
    private func baseURLOrRegionRow(settings: AppSettings) -> some View {
        if endpoint.presetKind == .zai {
            ChromeRow(
                title: "Region",
                detail: "Where your key was issued. Global uses api.z.ai, China uses open.bigmodel.cn."
            ) {
                GlassPickerButton(
                    options: Self.zaiRegionOptions,
                    selection: Binding<ZaiRegion>(
                        get: { settings.zaiRegion },
                        set: { region in
                            settings.zaiRegion = region
                            var updated = endpoint
                            updated.baseURL = "https://\(region.apiHost)"
                            onUpdate(updated)
                            Task {
                                await model.providers.refresh(.tivanoCode)
                                await model.providers.loadCatalog(.tivanoCode, force: true)
                            }
                        }
                    )
                )
            }
        } else {
            let detail = endpoint.wireProtocol == .anthropicMessages
                ? "Anthropic Messages endpoint URL (e.g. https://api.anthropic.com)."
                : "OpenAI-compatible endpoint URL (e.g. https://api.openai.com/v1)."
            ChromeRow(title: "Base URL", detail: detail) {
                TextField("", text: $baseURLDraft, prompt: Text(verbatim: "https://api.example.com/v1"))
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12, design: .monospaced))
                    .frame(width: 240)
                    .onChange(of: baseURLDraft) { _, value in
                        guard value != endpoint.baseURL else { return }
                        var updated = endpoint
                        updated.baseURL = value
                        onUpdate(updated)
                    }
            }
        }
    }

    private var protocolRow: some View {
        ChromeRow(title: "Protocol", detail: "Wire format used to send requests and stream replies.") {
            GlassPickerButton(
                options: Self.protocolOptions,
                selection: Binding<WireProtocol>(
                    get: { endpoint.wireProtocol == .anthropicMessages ? .anthropicMessages : .openAIChat },
                    set: { selected in
                        guard selected != endpoint.wireProtocol else { return }
                        var updated = endpoint
                        updated.wireProtocol = selected
                        if updated.presetKind == nil {
                            if selected == .anthropicMessages {
                                updated.compat.supportsPromptCache = true
                                updated.compat.thinkingFormat = .anthropic
                                updated.compat.reasoningReplay = .anthropicSignature
                            } else {
                                updated.compat.thinkingFormat = .none
                                updated.compat.reasoningReplay = .none
                            }
                        }
                        onUpdate(updated)
                    }
                )
            )
        }
    }

    private var authSourceRow: some View {
        ChromeRow(title: "Authentication", detail: "Where Tivano reads credentials for this endpoint.") {
            GlassPickerButton(
                options: Self.authOptions,
                selection: Binding<AuthKind>(
                    get: { authKind },
                    set: { selected in
                        guard selected != authKind else { return }
                        var updated = endpoint
                        switch selected {
                        case .keychain:
                            let account = keychainAccount ?? defaultKeychainAccount
                            updated.auth = .keychain(account: account)
                            apiKeyDraft = model.settings.rawBYOKKeychainInput(account: account)
                        case .env:
                            let variable = envVariableName ?? defaultEnvVariable
                            updated.auth = .env(variable: variable)
                            envVarDraft = variable
                        case .none:
                            updated.auth = .none
                        }
                        onUpdate(updated)
                        Task {
                            await model.providers.refresh(.tivanoCode)
                            await model.providers.loadCatalog(.tivanoCode, force: true)
                        }
                    }
                )
            )
        }
    }

    @ViewBuilder
    private func credentialRow(settings: AppSettings) -> some View {
        switch endpoint.auth {
        case .keychain(let account):
            let placeholder = Chrome.localized(endpoint.presetKind == .zai ? ZaiRegion.apiKeyPlaceholder : "sk-…")
            let toggleHelp = Chrome.localized(showsAPIKey ? "Hide the API key" : "Show the API key")
            ChromeRow(
                title: "API key",
                detail: keychainDetail(account: account, settings: settings),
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
                        handleAPIKeyEdit(value, account: account)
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

        case .env(let variable):
            let detected = !(LoginEnvironment.current[variable.trimmed] ?? "").trimmed.isEmpty
            let detail = variable.trimmed.isEmpty
                ? Chrome.localized("Name of a shell environment variable holding your API key.")
                : Chrome.localized(detected ? "Detected in your shell environment." : "Not currently set in your shell environment.")
            ChromeRow(title: "Environment variable", detail: detail, localizesDetail: false) {
                TextField("", text: $envVarDraft, prompt: Text(verbatim: defaultEnvVariable))
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12, design: .monospaced))
                    .frame(width: 240)
                    .onChange(of: envVarDraft) { _, value in
                        guard value != variable else { return }
                        var updated = endpoint
                        updated.auth = .env(variable: value)
                        onUpdate(updated)
                        scheduleRefresh()
                    }
            }

        case .none:
            EmptyView()
        }
    }

    private var connectionRow: some View {
        let baseURLValid = !endpoint.baseURL.trimmed.isEmpty
        return ChromeRow(
            title: "Connection",
            detail: statusMessage,
            localizesDetail: false
        ) {
            HStack(spacing: 8) {
                if isTesting || isFetchingModels {
                    ProgressView().controlSize(.mini)
                }
                Button("Test") {
                    testConnection()
                }
                .chromePillButton()
                .disabled(isTesting || isFetchingModels || !baseURLValid)

                Button("Fetch models") {
                    fetchModels()
                }
                .chromePillButton()
                .disabled(isFetchingModels || isTesting || !baseURLValid)
            }
        }
    }

    private var modelsSection: some View {
        let countText = endpoint.models.count == 1
            ? Chrome.localized("1 model")
            : String(format: Chrome.localized("%lld models"), endpoint.models.count)
        return VStack(alignment: .leading, spacing: 0) {
            ChromeRow(title: "Models", detail: countText, localizesDetail: false) {
                Button {
                    withAnimation(Chrome.panelSlide) { isAddingModel.toggle() }
                } label: {
                    Label {
                        Text(verbatim: Chrome.localized(isAddingModel ? "Cancel" : "Add model"))
                    } icon: {
                        Image(systemName: isAddingModel ? "xmark" : "plus")
                    }
                }
                .chromePillButton(.compact)
            }

            ChromeReveal(isExpanded: isAddingModel) {
                addModelForm
            }
            .clipped()

            if !endpoint.models.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(endpoint.models) { spec in
                        BYOKModelSpecRow(spec: spec) {
                            removeModel(id: spec.id)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
        }
    }

    private var addModelForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(Chrome.localized("Model ID"), text: $newModelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12, design: .monospaced))
                TextField(Chrome.localized("Display name (optional)"), text: $newModelName)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12))
            }
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Context window")
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                    TextField("128000", text: $newModelContext)
                        .textFieldStyle(.roundedBorder)
                        .font(.ui(size: 12, design: .monospaced))
                        .frame(width: 96)
                }
                HStack(spacing: 6) {
                    Text("Vision")
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                    SettingsSwitch(isOn: $newModelVision)
                        .accessibilityLabel(Text("Vision"))
                }
                Spacer(minLength: 8)
            }
            HStack(spacing: 8) {
                TextField(Chrome.localized("Reasoning efforts (e.g. low, medium, high)"), text: $newModelEfforts)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12))
                Button("Add") {
                    commitNewModel()
                }
                .chromePillButton(.compact)
                .disabled(newModelID.trimmed.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var removeRow: some View {
        ChromeRow(
            title: "Remove endpoint",
            detail: "Removes this endpoint from Tivano Code. Existing chat history is kept."
        ) {
            Button("Remove endpoint", role: .destructive) {
                onRemove()
            }
            .chromePillButton()
        }
    }

    private func keychainDetail(account: String, settings: AppSettings) -> String {
        if let error = settings.byokKeyStoreErrors[account] {
            return String(format: Chrome.localized("Couldn't save to your Keychain (%@). The key works until you quit Tivano; enter it again to retry."), error)
        }
        if apiKeyDraft.trimmed.isEmpty,
           case .environment(let envName) = settings.byokKeySource(for: endpoint) {
            return String(format: Chrome.localized("Using %@ from your shell environment."), envName)
        }
        if endpoint.presetKind == .zai {
            return String(format: Chrome.localized("Use a GLM Coding Plan key; Standard API keys will not work here. Stored in your Keychain. Get one at %@."), settings.zaiRegion.apiKeySource)
        }
        if let hint = dashboardHint {
            return String(format: Chrome.localized("Stored in your Keychain. Get one at %@."), hint)
        }
        return Chrome.localized("Stored in your macOS Keychain.")
    }

    private func syncDraftsFromEndpoint() {
        nameDraft = endpoint.name
        baseURLDraft = endpoint.baseURL
        if let account = keychainAccount {
            apiKeyDraft = model.settings.rawBYOKKeychainInput(account: account)
        } else {
            apiKeyDraft = ""
        }
        envVarDraft = envVariableName ?? defaultEnvVariable
    }

    private func handleAPIKeyEdit(_ value: String, account: String) {
        guard value != model.settings.rawBYOKKeychainInput(account: account) else { return }
        model.settings.setRawBYOKKeychainInput(value, account: account)
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        keyCheckTask?.cancel()
        keyCheckTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await model.providers.refresh(.tivanoCode)
            await model.providers.loadCatalog(.tivanoCode, force: true)
            if model.settings.showsProviderUsage {
                if endpoint.presetKind == .deepseek {
                    model.providers.refreshCredits(.tivanoCode)
                } else if endpoint.presetKind == .zai {
                    model.providers.refreshPlanLimits(.tivanoCode)
                }
            }
        }
    }

    private func testConnection() {
        isTesting = true
        statusMessage = Chrome.localized("Testing connection…")
        let snapshot = endpoint
        let apiKey = model.settings.byokAPIKey(for: snapshot)
        Task {
            let ok = await BYOKCatalog.validateEndpoint(snapshot, apiKey: apiKey)
            isTesting = false
            statusMessage = Chrome.localized(
                ok ? "Connection verified." : "Connection failed. Check the Base URL and API key."
            )
            if ok {
                await model.providers.refresh(.tivanoCode)
            }
        }
    }

    private func fetchModels() {
        isFetchingModels = true
        statusMessage = Chrome.localized("Fetching models…")
        let snapshot = endpoint
        let apiKey = model.settings.byokAPIKey(for: snapshot)
        Task {
            do {
                let discovered = try await BYOKCatalog.discoverModels(for: snapshot, apiKey: apiKey)
                isFetchingModels = false
                if discovered.isEmpty {
                    statusMessage = Chrome.localized("No models returned by this endpoint.")
                } else {
                    var updated = model.settings.byokEndpoints.first(where: { $0.id == snapshot.id }) ?? snapshot
                    let existingByID = Dictionary(updated.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    var merged: [ModelSpec] = []
                    var seen: Set<String> = []
                    for item in discovered where seen.insert(item.id).inserted {
                        if var existing = existingByID[item.id] {
                            if let window = item.contextWindow, window > 0 {
                                existing.contextWindow = window
                            }
                            merged.append(existing)
                        } else {
                            merged.append(ModelSpec(
                                id: item.id,
                                name: item.displayName?.trimmed.nilIfEmpty ?? item.id,
                                contextWindow: item.contextWindow ?? BYOKCatalog.defaultFallbackContextWindow
                            ))
                        }
                    }
                    for spec in updated.models where spec.isCustom && seen.insert(spec.id).inserted {
                        merged.append(spec)
                    }
                    updated.models = merged
                    onUpdate(updated)
                    statusMessage = String(format: Chrome.localized("Loaded %lld models."), discovered.count)
                }
                await model.providers.refresh(.tivanoCode)
                await model.providers.loadCatalog(.tivanoCode, force: true)
            } catch {
                isFetchingModels = false
                statusMessage = BYOKCatalog.friendlyError(endpoint: snapshot, error: error)
            }
        }
    }

    private func commitNewModel() {
        let trimmedID = newModelID.trimmed
        guard !trimmedID.isEmpty else { return }
        let displayName = newModelName.trimmed.nilIfEmpty ?? trimmedID
        let parsedContext = Int(newModelContext.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "").trimmed)
        let contextWindow = (parsedContext ?? 0) > 0 ? parsedContext! : BYOKCatalog.defaultFallbackContextWindow
        let efforts = newModelEfforts
            .split(separator: ",")
            .map { String($0).trimmed }
            .filter { !$0.isEmpty }
        let spec = ModelSpec(
            id: trimmedID,
            name: displayName,
            contextWindow: contextWindow,
            supportsVision: newModelVision,
            reasoningEfforts: efforts,
            defaultEffort: efforts.contains("high") ? "high" : (efforts.contains("medium") ? "medium" : efforts.first),
            isCustom: true
        )
        var updated = endpoint
        if let index = updated.models.firstIndex(where: { $0.id == trimmedID }) {
            updated.models[index] = spec
        } else {
            updated.models.append(spec)
        }
        onUpdate(updated)
        newModelID = ""
        newModelName = ""
        newModelContext = "128000"
        newModelVision = false
        newModelEfforts = ""
        withAnimation(Chrome.panelSlide) { isAddingModel = false }
        Task {
            await model.providers.refresh(.tivanoCode)
            await model.providers.loadCatalog(.tivanoCode, force: true)
        }
    }

    private func removeModel(id: String) {
        var updated = endpoint
        updated.models.removeAll { $0.id == id }
        onUpdate(updated)
        Task {
            await model.providers.refresh(.tivanoCode)
            await model.providers.loadCatalog(.tivanoCode, force: true)
        }
    }
}

private struct BYOKModelSpecRow: View {
    let spec: ModelSpec
    let onRemove: () -> Void
    @State private var isHoveringRemove = false

    private var metadata: String {
        var parts: [String] = []
        if spec.name != spec.id {
            parts.append(spec.id)
        }
        if spec.contextWindow > 0 {
            parts.append(UsagePanel.tokens(spec.contextWindow))
        }
        if spec.supportsVision {
            parts.append(Chrome.localized("Vision"))
        }
        if !spec.reasoningEfforts.isEmpty {
            parts.append(spec.reasoningEfforts.map { Chrome.localized(ModelOption.effortTitle($0)) }.joined(separator: "/"))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: spec.name)
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !metadata.isEmpty {
                    Text(verbatim: metadata)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            Button(action: onRemove) {
                Image(systemName: "minus.circle")
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(isHoveringRemove ? Chrome.danger : Chrome.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isHoveringRemove = $0 }
            .help(Text(verbatim: Chrome.localized("Remove model")))
            .accessibilityLabel(Text(verbatim: Chrome.localized("Remove model")))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
                .fill(Chrome.overlay(0.03))
        )
    }
}
