import AppKit
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english
    case simplifiedChinese
    case traditionalChinese
    case japanese
    case korean
    case french

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System default"
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .french: "Français"
        }
    }
}

enum TextGenerationChoice: String, CaseIterable, Identifiable {
    case automatic
    case claude
    case codex
    case grok
    case pi
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .grok: "Grok Build"
        case .pi: "Pi"
        case .off: "Off"
        }
    }
}

enum ThreadTitleMode: String, CaseIterable, Identifiable {
    case firstTurn
    case continuous

    var id: String { rawValue }

    var title: String {
        switch self {
        case .firstTurn: "Name once"
        case .continuous: "Keep updated"
        }
    }
}

enum WeatherWindowMode: String, CaseIterable, Sendable {
    case porthole
    case full
    case off
}

struct NewThreadModelSelection: Codable, Hashable {
    let provider: ProviderKind
    let modelID: String
    /// The reasoning effort new chats start on; nil leaves the model's default.
    let effort: String?

    init(provider: ProviderKind, modelID: String, effort: String? = nil) {
        self.provider = provider
        self.modelID = modelID
        self.effort = effort
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case modelID
        case effort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawProvider = try container.decode(String.self, forKey: .provider)
        guard let provider = ProviderKind(storedValue: rawProvider) else {
            throw DecodingError.dataCorruptedError(
                forKey: .provider,
                in: container,
                debugDescription: "Unknown provider: \(rawProvider)"
            )
        }
        let rawModel = try container.decode(String.self, forKey: .modelID)
        self.provider = provider
        self.modelID = ProviderKind.migratedTivanoCodeModel(rawModel, fromRawProvider: rawProvider, fillDefault: true) ?? rawModel
        self.effort = try container.decodeIfPresent(String.self, forKey: .effort)
    }
}

enum NewThreadDefault: Codable, Hashable {
    case model(NewThreadModelSelection)
    case pair(UUID)
    case adaptive(NewThreadModelSelection?)

    var modelSelection: NewThreadModelSelection? {
        switch self {
        case .model(let selection): selection
        case .adaptive(let selection): selection
        case .pair: nil
        }
    }

    var pairID: UUID? { if case .pair(let id) = self { return id }; return nil }

    var isAdaptive: Bool {
        if case .adaptive = self { return true }
        return false
    }
}

enum NewThreadLocation: String, Codable, CaseIterable {
    case recent
    case standalone
}

/// A model the composer's picker offers.
struct ModelPin: Codable, Hashable, Identifiable, Sendable {
    var provider: ProviderKind
    var modelID: String

    init(provider: ProviderKind, modelID: String) {
        self.provider = provider
        self.modelID = modelID
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case modelID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawProvider = try container.decode(String.self, forKey: .provider)
        guard let provider = ProviderKind(storedValue: rawProvider) else {
            throw DecodingError.dataCorruptedError(
                forKey: .provider,
                in: container,
                debugDescription: "Unknown provider: \(rawProvider)"
            )
        }
        let rawModel = try container.decode(String.self, forKey: .modelID)
        self.provider = provider
        self.modelID = ProviderKind.migratedTivanoCodeModel(rawModel, fromRawProvider: rawProvider, fillDefault: true) ?? rawModel
    }

    var id: String { "\(provider.rawValue)/\(modelID)" }
    var displayName: String {
        if provider == .dsh { return DshCLI.displayName(forModelID: modelID) }
        if provider == .tivanoCode, let parsed = BYOKModelRef.parse(modelID) {
            return parsed.modelID
        }
        return modelID
    }
}

/// A user-named heading in the picker's list. It sits before the pin at `position` in
/// `modelList` (or after the last pin when `position` is the list's count) and holds the
/// pins down to the next heading.
struct ModelSection: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var position: Int
}

/// What a new chat was started on in the picker: a model, or a pair. A pair is kept whole,
/// so a temporary one, never saved in Settings › Hydra, can be picked again as it was.
enum NewChatChoice: Codable, Hashable, Sendable {
    case model(ModelPin)
    case pair(HydraPair)
}

/// One row of the picker's list as Settings arranges it: a model or a heading.
enum ModelListItem: Hashable, Identifiable, Sendable {
    case pin(ModelPin)
    case section(ModelSection)

    var id: String {
        switch self {
        case .pin(let pin): pin.id
        case .section(let section): "section/\(section.id.uuidString)"
        }
    }

    // Equal by identity: a heading stays the same row while it is renamed or moved,
    // which the reorder drag and the measured row heights rely on.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// How a model starts in new chats.
struct ModelPreference: Codable, Hashable, Sendable {
    var effort: String?
    var fastMode = false
}

/// Persisted usage signals checked once during the Extensions migration to decide
/// whether existing users keep Connections or Token usage visible in Settings.
struct ExtensionsUsageSignals: Equatable, Sendable {
    var hasMCPConnections: Bool = false
    var hasCustomMCPServers: Bool = false
    var hasLocalControlOrCLI: Bool = false
    var hasRemoteMCP: Bool = false
    var hasExplicitGitHubUsage: Bool = false
    var hasTokenUsageSnapshot: Bool = false

    var usedConnections: Bool {
        hasMCPConnections
            || hasCustomMCPServers
            || hasLocalControlOrCLI
            || hasRemoteMCP
            || hasExplicitGitHubUsage
    }

    var usedTokenUsage: Bool { hasTokenUsageSnapshot }
}

/// Preferences that belong to this Mac, stored in user defaults.
@MainActor
@Observable
final class AppSettings {
    /// The per-chat Hydra default's key, owned by `ChatThread`, which seeds new
    /// threads from it before any settings object is in reach.
    nonisolated static let hydraDefaultEnabledKey = ChatThread.hydraDefaultKey

    private enum Key {
        static let defaultProvider = "defaultProvider"
        static let runtimeMode = "defaultRuntimeMode"
        static let workspaceMode = "defaultWorkspaceMode"
        static let newThreadDefault = "newThreadDefault"
        static let newThreadLocation = "newThreadLocation"
        static let quickChatEnabled = "quickChatEnabled"
        static let quickChatChord = "quickChatChord"
        static let quickChatChordCleared = "quickChatChordCleared"
        static let floatingChatOrbEnabled = "floatingChatOrbEnabled"
        static let floatingOrbScreenUUID = "floatingOrbScreenUUID"
        static let floatingOrbRelX = "floatingOrbRelX"
        static let floatingOrbRelY = "floatingOrbRelY"
        static let floatingOrbDockedEdge = "floatingOrbDockedEdge"
        static let chime = "chimeWhenFinished"
        static let confirmDelete = "confirmBeforeDeleting"
        static let autoShelveDays = "autoShelveDays"
        static let autoUpdateEnabled = "autoUpdateEnabled"
        static let updateChannel = UpdateChannel.defaultsKey
        static let uiFontSize = "uiFontSize"
        static let contentFontSize = "contentFontSize"
        static let codeFontSize = "codeFontSize"
        static let sidebarActivityView = "sidebarActivityView"
        static let sidebarProjectsCollapsed = "sidebarProjectsCollapsed"
        static let sidebarTasksCollapsed = "sidebarTasksCollapsed"
        static let weatherWindow = "weatherWindow"
        static let weatherWindowMode = "weatherWindowMode"
        static let lastWeatherWindowMode = "lastWeatherWindowMode"
        static let codexVoice = "codexVoice"
        static let voiceEnabled = "voiceEnabled"
        static let alphaEnabled = "alphaEnabled"
        static let promptPredictionsEnabled = "promptPredictionsEnabled"
        static let threadCuesEnabled = "threadCuesEnabled"
        static let compactReplies = "compactReplies"
        static let legacyAlphaChimeraEnabled = "alphaChimeraEnabled"
        static let didMigratePerChatSubagentsV1 = "didMigratePerChatSubagentsV1"
        static let externalControlEnabled = "externalControlEnabled"
        static let remoteMCPEnabled = "remoteMCPEnabled"
        static let controlLeftAlpha = "controlLeftAlpha"
        static let remoteMCPPublicURL = "remoteMCPPublicURL"
        static let remoteMCPPort = "remoteMCPPort"
        static let remoteMCPFullAccess = "remoteMCPFullAccess"
        static let cliInstallationTarget = "cliInstallationTarget"
        static let extensionsConnectionsEnabled = "extensionsConnectionsEnabled"
        static let extensionsTokenUsageEnabled = "extensionsTokenUsageEnabled"
        static let extensionsConnectionsUserEdited = "extensionsConnectionsUserEdited"
        static let didMigrateExtensionsV1 = "didMigrateExtensionsV1"
        static let extensionsExperimentalEnabled = "extensionsExperimentalEnabled"
        static let experimentalDecisionModelEnabled = "experimentalDecisionModelEnabled"
        static let decisionModelConfig = "decisionModelConfig"
        static let appTheme = "appTheme"
        static let themeStyle = "themeStyle"
        static let appIconChoice = "appIconChoice"
        static let accentThemeBeforeCreation = "accentThemeBeforeCreation"
        static let appearanceMode = "appearanceMode"
        static let retiredTivanoCodeMerged = "retiredTivanoCodeProvidersMerged"
        static let byokEndpoints = "byokEndpoints"
        static let byokMetaResponsesMigrated = "byokMetaResponsesMigrated"
        static let byokReasoningCompatMigrated = "byokReasoningCompatMigrated"
        static let byokPresetCompatMigratedV1 = "byokPresetCompatMigratedV1"
        static let byokMaxOutputTokensMigratedV1 = "byokMaxOutputTokensMigratedV1"
        static let backdropOpacity = "backdropOpacity"
        static let collapseTopControls = "collapseTopControls"
        static let binaryPaths = "providerBinaryPaths"
        static let disabledProviders = "disabledProviders"
        static let unmonitoredProviders = "unmonitoredProviderUpdates"
        static let showsProviderUsage = "showsProviderUsage"
        static let models = "lastModels"
        static let efforts = "lastEfforts"
        static let lastHydraPair = "lastHydraPairID"
        static let textGeneration = "textGeneration"
        static let textGenerationModelID = "textGenerationModelID"
        static let textGenerationEffort = "textGenerationEffort"
        static let threadTitleMode = "threadTitleMode"
        static let taskSleepMode = "taskSleepMode"
        static let preventSleepDuringTasks = "preventSleepDuringTasks"
        static let appLanguage = "appLanguage"
        static let shelfTitle = "shelfTitle"
        static let terminalHeight = "terminalHeight"
        static let modelList = "modelList"
        static let modelPreferences = "modelPreferences"
        static let modelSections = "modelSections"
        static let collapsedModelSections = "collapsedModelSections"
        static let lastNewChatModel = "lastNewChatModel"
        static let lastNewChatPair = "lastNewChatPair"
        static let dismissedModelGroupsTip = "dismissedModelGroupsTip"
        static let hidesOutdatedModels = "hidesOutdatedModels"
        static let recentDownloadsPicker = "recentDownloadsPicker"
        static let lastProjectID = "lastProjectID"
        static let lastThreadAffiliation = "lastThreadAffiliation"
        static let deepseekAPIKey = "deepseekAPIKey"
        static let metaAPIKey = "metaAPIKey"
        static let zaiAPIKey = "zaiAPIKey"
        static let zaiRegion = ZaiRegion.defaultsKey
        static let commandcodeAPIKey = "commandcodeAPIKey"
        static let legacyHydraEnabled = "hydraEnabled"
        static let panelSize = "floatingPanelSize"
        static let hydraDefaultEnabled = AppSettings.hydraDefaultEnabledKey
        static let chimeraDefaultEnabled = "chimeraDefaultEnabled"
        static let hydraTilt = "hydraTilt"
        static let hydraIsolateHeads = "hydraIsolateHeads"
        static let legacyHydraAutoMerge = "hydraAutoMerge"
        static let hydraReviewEnabled = "hydraReviewEnabled"
        static let hydraReviewFirst = "hydraReviewFirst"
        static let hydraReviewSecond = "hydraReviewSecond"
        static let hydraShowsHeadDetails = "hydraShowsHeadDetails"
        static let hydraAutoOpensPanels = "hydraAutoOpensPanels"
        static let hydraTempersHeadEffort = "hydraTempersHeadEffort"
        static let hydraConcurrencyTier = "hydraConcurrencyTier"
        static let hydraMaxHeads = "hydraMaxHeads"
        static let chimeraPresets = "chimeraPresets"
        static let chimeraPinnedColumns = "chimeraPinnedColumns"
        static let chimeraRoleOtherPicks = "chimeraRoleOtherPicks"
        static let chimeraRoleUsesOtherSlot = "chimeraRoleUsesOtherSlot"
        static let chimeraCatalogVersion = "chimeraCatalogVersion"
        static let chimeraAutoDispatch = "chimeraAutoDispatch"
        static let hydraPairs = "hydraPairs"
        static let hasSeenHydraIntro = "hasSeenHydraIntro"
    }

    static let modelListLimit = 30
    static let currentChimeraCatalogVersion = 2

    @ObservationIgnored private let defaults = CaptureRun.defaults ?? .standard

    /// The provider last chosen in a composer's model picker (or by a Hydra pair): what a
    /// new thread starts on when there is no thread to follow. Not a setting of its own
    /// any more; Settings says as much under New threads.
    var defaultProvider: ProviderKind {
        didSet { defaults.set(defaultProvider.rawValue, forKey: Key.defaultProvider) }
    }

    var defaultRuntimeMode: RuntimeMode {
        didSet { defaults.set(defaultRuntimeMode.rawValue, forKey: Key.runtimeMode) }
    }

    var defaultWorkspaceMode: WorkspaceMode {
        didSet { defaults.set(defaultWorkspaceMode.rawValue, forKey: Key.workspaceMode) }
    }

    var newThreadDefault: NewThreadDefault? {
        didSet { store(newThreadDefault, forKey: Key.newThreadDefault) }
    }

    var newThreadLocation: NewThreadLocation {
        didSet { defaults.set(newThreadLocation.rawValue, forKey: Key.newThreadLocation) }
    }

    var quickChatEnabled: Bool {
        didSet { defaults.set(quickChatEnabled, forKey: Key.quickChatEnabled) }
    }

    static let defaultQuickChatChord = KeyChord(keyCode: 49, modifiers: [.shift, .command])

    var quickChatChord: KeyChord? {
        didSet {
            store(quickChatChord, forKey: Key.quickChatChord)
            defaults.set(quickChatChord == nil, forKey: Key.quickChatChordCleared)
        }
    }

    var floatingChatOrbEnabled: Bool {
        didSet {
            defaults.set(floatingChatOrbEnabled, forKey: Key.floatingChatOrbEnabled)
            onFloatingChatOrbChanged?()
        }
    }

    var floatingOrbScreenUUID: String {
        didSet { defaults.set(floatingOrbScreenUUID, forKey: Key.floatingOrbScreenUUID) }
    }

    var floatingOrbRelX: Double {
        didSet { defaults.set(floatingOrbRelX, forKey: Key.floatingOrbRelX) }
    }

    var floatingOrbRelY: Double {
        didSet { defaults.set(floatingOrbRelY, forKey: Key.floatingOrbRelY) }
    }

    var floatingOrbDockedEdge: String {
        didSet { defaults.set(floatingOrbDockedEdge, forKey: Key.floatingOrbDockedEdge) }
    }

    /// A soft chime plays when a turn finishes, whether or not the thread is in view.
    var chimeWhenFinished: Bool {
        didSet { defaults.set(chimeWhenFinished, forKey: Key.chime) }
    }

    @ObservationIgnored var onSleepPreventionChanged: (() -> Void)?
    @ObservationIgnored var onExternalControlChanged: (() -> Void)?
    @ObservationIgnored var onKeychainLoaded: (() -> Void)?
    @ObservationIgnored var onBYOKChanged: (() -> Void)?
    @ObservationIgnored var onHydraAutoOpensPanelsChanged: (() -> Void)?
    @ObservationIgnored var onThreadCuesChanged: ((Bool) -> Void)?
    @ObservationIgnored var onFloatingChatOrbChanged: (() -> Void)?

    var taskSleepMode: TaskSleepMode {
        didSet {
            defaults.set(taskSleepMode.rawValue, forKey: Key.taskSleepMode)
            onSleepPreventionChanged?()
        }
    }

    var confirmBeforeDeleting: Bool {
        didSet { defaults.set(confirmBeforeDeleting, forKey: Key.confirmDelete) }
    }

    var autoShelveDays: Int {
        didSet { defaults.set(autoShelveDays, forKey: Key.autoShelveDays) }
    }

    var autoUpdateEnabled: Bool {
        didSet {
            defaults.set(autoUpdateEnabled, forKey: Key.autoUpdateEnabled)
            AppUpdater.shared.autoUpdateSettingChanged()
        }
    }

    var updateChannel: UpdateChannel {
        didSet {
            defaults.set(updateChannel.rawValue, forKey: Key.updateChannel)
            if updateChannel != oldValue {
                UpdateChecker.shared.channelChanged(to: updateChannel)
            }
        }
    }

    /// Base sizes in points. Each shifts its category off the original rendering baseline.
    var uiFontSize: Int {
        didSet {
            let clamped = TypeScale.clamp(uiFontSize, to: TypeScale.uiRange)
            if clamped != uiFontSize { uiFontSize = clamped }
            defaults.set(uiFontSize, forKey: Key.uiFontSize)
            TypeScale.shared.ui = uiFontSize
        }
    }

    var contentFontSize: Int {
        didSet {
            let clamped = TypeScale.clamp(contentFontSize, to: TypeScale.contentRange)
            if clamped != contentFontSize { contentFontSize = clamped }
            defaults.set(contentFontSize, forKey: Key.contentFontSize)
            TypeScale.shared.content = contentFontSize
        }
    }

    var codeFontSize: Int {
        didSet {
            let clamped = TypeScale.clamp(codeFontSize, to: TypeScale.codeRange)
            if clamped != codeFontSize { codeFontSize = clamped }
            defaults.set(codeFontSize, forKey: Key.codeFontSize)
            TypeScale.shared.code = codeFontSize
        }
    }

    /// True when Interface, Content and Code are all on their default sizes.
    var isDefault: Bool {
        uiFontSize == TypeScale.defaultUI
            && contentFontSize == TypeScale.defaultContent
            && codeFontSize == TypeScale.defaultCode
    }

    func resetFontSizes() {
        uiFontSize = TypeScale.defaultUI
        contentFontSize = TypeScale.defaultContent
        codeFontSize = TypeScale.defaultCode
    }

    /// Moves each size by `delta` points and clamps it to that size's own range.
    func stepFontSizes(by delta: Int) {
        uiFontSize += delta
        contentFontSize += delta
        codeFontSize += delta
    }

    /// The floating panels' size once one has been resized by hand; nil leaves them to
    /// size themselves to the pane. Every chat's panels share it, and the layout fits it
    /// to the room there is, so a panel never outgrows the pane it is in.
    var panelSize: CGSize? {
        didSet {
            if let panelSize {
                defaults.set([panelSize.width, panelSize.height], forKey: Key.panelSize)
            } else {
                defaults.removeObject(forKey: Key.panelSize)
            }
        }
    }

    /// Voice style for the next call; nil uses Codex's default.
    var codexVoice: String? {
        didSet { defaults.set(codexVoice, forKey: Key.codexVoice) }
    }

    var voiceEnabled: Bool {
        didSet { defaults.set(voiceEnabled, forKey: Key.voiceEnabled) }
    }

    var isVoiceEnabled: Bool { voiceEnabled }

    /// Pending one-time library migration captured in `init` and finalized by `AppModel`
    /// once the conversation library finishes loading.
    @ObservationIgnored var pendingPerChatSubagentsMigration: (disableExistingHydra: Bool, leaveChimeraEverywhere: Bool)?

    func completePerChatSubagentsMigration() {
        pendingPerChatSubagentsMigration = nil
        defaults.set(true, forKey: Key.didMigratePerChatSubagentsV1)
        defaults.removeObject(forKey: Key.legacyHydraEnabled)
        defaults.removeObject(forKey: Key.legacyAlphaChimeraEnabled)
    }

    var chimeraAutoDispatch: Bool {
        didSet { defaults.set(chimeraAutoDispatch, forKey: Key.chimeraAutoDispatch) }
    }

    /// Suggest the next message after a reply when text generation is enabled.
    var promptPredictionsEnabled: Bool {
        didSet { defaults.set(promptPredictionsEnabled, forKey: Key.promptPredictionsEnabled) }
    }

    var isPromptPredictionsEnabled: Bool { promptPredictionsEnabled && textGeneration != .off }

    var threadCuesEnabled: Bool {
        didSet {
            defaults.set(threadCuesEnabled, forKey: Key.threadCuesEnabled)
            onThreadCuesChanged?(threadCuesEnabled)
        }
    }

    var isThreadCuesEnabled: Bool { threadCuesEnabled && textGeneration != .off }

    var compactReplies: Bool {
        didSet { defaults.set(compactReplies, forKey: Key.compactReplies) }
    }

    /// Dedicated, default-false permission. Installing the command never changes it.
    var externalControlEnabled: Bool {
        didSet {
            defaults.set(externalControlEnabled, forKey: Key.externalControlEnabled)
            onExternalControlChanged?()
        }
    }
    var isExternalControlEnabled: Bool { externalControlEnabled }

    var remoteMCPEnabled: Bool {
        didSet {
            defaults.set(remoteMCPEnabled, forKey: Key.remoteMCPEnabled)
            onExternalControlChanged?()
        }
    }
    /// Saved as typed; the server picks it up when editing ends (`RemoteMCPService.refresh`).
    var remoteMCPPublicURL: String {
        didSet { defaults.set(remoteMCPPublicURL, forKey: Key.remoteMCPPublicURL) }
    }
    var remoteMCPPort: Int {
        didSet { defaults.set(remoteMCPPort, forKey: Key.remoteMCPPort) }
    }
    var isRemoteMCPEnabled: Bool { remoteMCPEnabled }
    /// Default false. Only threads Remote MCP creates while it is on start in Full access;
    /// existing threads keep their permissions.
    var remoteMCPFullAccess: Bool {
        didSet { defaults.set(remoteMCPFullAccess, forKey: Key.remoteMCPFullAccess) }
    }
    var isRemoteMCPFullAccess: Bool { isRemoteMCPEnabled && remoteMCPFullAccess }

    /// Receipt for user-action-only PATH repair/removal; not an authorization gate.
    var cliInstallationTarget: String? {
        didSet { defaults.set(cliInstallationTarget, forKey: Key.cliInstallationTarget) }
    }

    @ObservationIgnored private var isApplyingExtensionsAutoMigration = false
    @ObservationIgnored private var explicitGitHubSignInObserver: NSObjectProtocol?

    var extensionsConnectionsEnabled: Bool {
        didSet {
            defaults.set(extensionsConnectionsEnabled, forKey: Key.extensionsConnectionsEnabled)
            if !isApplyingExtensionsAutoMigration {
                defaults.set(true, forKey: Key.extensionsConnectionsUserEdited)
            }
        }
    }

    var extensionsTokenUsageEnabled: Bool {
        didSet { defaults.set(extensionsTokenUsageEnabled, forKey: Key.extensionsTokenUsageEnabled) }
    }

    var extensionsExperimentalEnabled: Bool {
        didSet {
            defaults.set(extensionsExperimentalEnabled, forKey: Key.extensionsExperimentalEnabled)
            if !extensionsExperimentalEnabled {
                DecisionClient.cancelInFlight()
            }
        }
    }

    var experimentalDecisionModelEnabled: Bool {
        didSet {
            defaults.set(experimentalDecisionModelEnabled, forKey: Key.experimentalDecisionModelEnabled)
            if !experimentalDecisionModelEnabled {
                DecisionClient.cancelInFlight()
            }
        }
    }

    var decisionModelConfig: DecisionModelConfig {
        didSet { store(decisionModelConfig, forKey: Key.decisionModelConfig) }
    }

    static func detectExtensionsUsageSignals(
        defaults: UserDefaults,
        externalControlEnabled: Bool,
        remoteMCPEnabled: Bool,
        storageRoot: URL,
        tokenUsageSnapshotURL: URL
    ) -> ExtensionsUsageSignals {
        let hasMCPConnections = mcpConnectionsHaveUsage(at: storageRoot.appendingPathComponent("mcp.json"))
        let hasCustomMCPServers = customMCPServersHaveUsage(at: storageRoot.appendingPathComponent("custom-mcp.json"))
        let hasLocalControlOrCLI = externalControlEnabled
            || !(defaults.string(forKey: Key.cliInstallationTarget) ?? "").trimmed.isEmpty
        let hasRemoteMCP = remoteMCPEnabled
            || !(defaults.string(forKey: Key.remoteMCPPublicURL) ?? "").trimmed.isEmpty
            || remoteMCPStateHasUsage(at: storageRoot.appendingPathComponent("remote-mcp.json"))
        let hasExplicitGitHubUsage = defaults.bool(forKey: "GitHubCLIDeclined")
        let hasTokenUsageSnapshot = FileManager.default.fileExists(atPath: tokenUsageSnapshotURL.path)
        return ExtensionsUsageSignals(
            hasMCPConnections: hasMCPConnections,
            hasCustomMCPServers: hasCustomMCPServers,
            hasLocalControlOrCLI: hasLocalControlOrCLI,
            hasRemoteMCP: hasRemoteMCP,
            hasExplicitGitHubUsage: hasExplicitGitHubUsage,
            hasTokenUsageSnapshot: hasTokenUsageSnapshot
        )
    }

    static func resolveInitialExtensionsState(
        defaults: UserDefaults,
        isCaptureRun: Bool = CaptureRun.isEnabled,
        signals: () -> ExtensionsUsageSignals
    ) -> (connections: Bool, tokenUsage: Bool) {
        if defaults.bool(forKey: Key.didMigrateExtensionsV1) {
            return (
                defaults.bool(forKey: Key.extensionsConnectionsEnabled),
                defaults.bool(forKey: Key.extensionsTokenUsageEnabled)
            )
        }
        if isCaptureRun {
            let connections = defaults.object(forKey: Key.extensionsConnectionsEnabled) as? Bool ?? false
            let tokenUsage = defaults.object(forKey: Key.extensionsTokenUsageEnabled) as? Bool ?? false
            defaults.set(connections, forKey: Key.extensionsConnectionsEnabled)
            defaults.set(tokenUsage, forKey: Key.extensionsTokenUsageEnabled)
            defaults.set(true, forKey: Key.didMigrateExtensionsV1)
            return (connections, tokenUsage)
        }
        let detected = signals()
        let connections = (defaults.object(forKey: Key.extensionsConnectionsEnabled) as? Bool) ?? detected.usedConnections
        let tokenUsage = (defaults.object(forKey: Key.extensionsTokenUsageEnabled) as? Bool) ?? detected.usedTokenUsage
        defaults.set(connections, forKey: Key.extensionsConnectionsEnabled)
        defaults.set(tokenUsage, forKey: Key.extensionsTokenUsageEnabled)
        defaults.set(true, forKey: Key.didMigrateExtensionsV1)
        return (connections, tokenUsage)
    }

    private static func mcpConnectionsHaveUsage(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder.storage.decode([MCPConnection].self, from: data) else {
            return false
        }
        return !decoded.isEmpty
    }

    private static func customMCPServersHaveUsage(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder.storage.decode([MCPCustomServer].self, from: data) else {
            return false
        }
        return !decoded.isEmpty
    }

    private static func remoteMCPStateHasUsage(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder.storage.decode(RemoteMCPState.self, from: data) else {
            return false
        }
        return !state.grants.isEmpty || !state.clients.isEmpty
    }

    private func enableConnectionsExtensionFromLegacySignInIfUnedited() {
        guard !extensionsConnectionsEnabled,
              !defaults.bool(forKey: Key.extensionsConnectionsUserEdited) else {
            return
        }
        isApplyingExtensionsAutoMigration = true
        defer { isApplyingExtensionsAutoMigration = false }
        extensionsConnectionsEnabled = true
    }

    /// The sidebar lists every thread by when it was last active, instead of by project.
    var sidebarActivityView: Bool {
        didSet { defaults.set(sidebarActivityView, forKey: Key.sidebarActivityView) }
    }

    var sidebarProjectsCollapsed: Bool {
        didSet { defaults.set(sidebarProjectsCollapsed, forKey: Key.sidebarProjectsCollapsed) }
    }

    var sidebarTasksCollapsed: Bool {
        didSet { defaults.set(sidebarTasksCollapsed, forKey: Key.sidebarTasksCollapsed) }
    }

    var weatherWindowMode: WeatherWindowMode {
        didSet {
            defaults.set(weatherWindowMode.rawValue, forKey: Key.weatherWindowMode)
            if weatherWindowMode != .off {
                defaults.set(weatherWindowMode.rawValue, forKey: Key.lastWeatherWindowMode)
            } else if oldValue != .off {
                defaults.set(oldValue.rawValue, forKey: Key.lastWeatherWindowMode)
            }
        }
    }

    var weatherWindowEnabled: Bool {
        get { weatherWindowMode != .off }
        set {
            if newValue {
                guard weatherWindowMode == .off else { return }
                if let raw = defaults.string(forKey: Key.lastWeatherWindowMode),
                   let remembered = WeatherWindowMode(rawValue: raw),
                   remembered != .off {
                    weatherWindowMode = remembered
                } else {
                    weatherWindowMode = themeStyle == .liquidGlass ? .full : .porthole
                }
            } else {
                if weatherWindowMode != .off {
                    defaults.set(weatherWindowMode.rawValue, forKey: Key.lastWeatherWindowMode)
                }
                weatherWindowMode = .off
            }
        }
    }

    var showsWeatherNow: Bool {
        weatherWindowMode == .full && themeStyle == .liquidGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var showsPortholeNow: Bool {
        weatherWindowMode == .porthole && (themeStyle == .liquidGlass || themeStyle == .texture)
    }

    static func resolveWeatherWindowMode(_ defaults: UserDefaults) -> WeatherWindowMode {
        WeatherWindowMode(rawValue: defaults.string(forKey: Key.weatherWindowMode) ?? "") ?? .porthole
    }

    /// Earlier builds kept these preferences under keys `init` no longer reads. Runs first in
    /// `init`: copies a legacy value into the current key only while that key holds no valid
    /// value, then deletes the legacy keys. One-time; the next minor release deletes it.
    static func writeBackLegacyPreferences(_ defaults: UserDefaults) {
        if TaskSleepMode(rawValue: defaults.string(forKey: Key.taskSleepMode) ?? "") == nil,
           defaults.object(forKey: Key.preventSleepDuringTasks) as? Bool == false {
            defaults.set(TaskSleepMode.off.rawValue, forKey: Key.taskSleepMode)
        }
        if WeatherWindowMode(rawValue: defaults.string(forKey: Key.weatherWindowMode) ?? "") == nil,
           let legacy = (defaults.object(forKey: Key.weatherWindow) as? Bool)
            ?? (defaults.object(forKey: "showsSkylight") as? Bool) {
            defaults.set((legacy ? WeatherWindowMode.full : .off).rawValue, forKey: Key.weatherWindowMode)
        }
        if defaults.object(forKey: Key.themeStyle) == nil,
           defaults.object(forKey: "performanceMode") as? Bool == true
            || defaults.object(forKey: "clearerBackdrop") as? Bool == false {
            defaults.set(ThemeStyle.texture.rawValue, forKey: Key.themeStyle)
        }
        for key in [Key.preventSleepDuringTasks, Key.weatherWindow, "showsSkylight", "performanceMode", "clearerBackdrop"] {
            defaults.removeObject(forKey: key)
        }
    }

    @ObservationIgnored private var isSyncingCreationTheme = false

    var theme: AppTheme {
        didSet {
            defaults.set(theme.rawValue, forKey: Key.appTheme)
            guard !isSyncingCreationTheme else { return }
            ThemeManager.current = theme
            syncTypeScaleWithTheme()
        }
    }

    var themeStyle: ThemeStyle {
        didSet {
            // Assigning inside its own didSet does not re-run the observer, so coerce and continue.
            if !themeStyle.isAvailable {
                themeStyle = .texture
            }
            defaults.set(themeStyle.rawValue, forKey: Key.themeStyle)
            syncCreationTheme(previousStyle: oldValue)
            applyStockBackdropIfUnset()
            ThemeManager.apply(theme: theme, style: themeStyle)
            syncTypeScaleWithTheme()
            AppIconManager.shared.applyAfterThemeSwitch(choice: appIconChoice, style: themeStyle)
        }
    }

    var appIconChoice: AppIconChoice {
        didSet {
            defaults.set(appIconChoice.rawValue, forKey: Key.appIconChoice)
            AppIconManager.shared.apply(choice: appIconChoice, style: themeStyle)
        }
    }

    /// Entering Creation remembers the current accent family and selects Coral Red; leaving
    /// Creation restores the accent that was active before entering.
    private func syncCreationTheme(previousStyle: ThemeStyle) {
        isSyncingCreationTheme = true
        defer { isSyncingCreationTheme = false }
        if themeStyle == .create && previousStyle != .create {
            defaults.set(theme.rawValue, forKey: Key.accentThemeBeforeCreation)
            theme = AppTheme.creationDefault
        } else if previousStyle == .create && themeStyle != .create {
            theme = restoredAccentTheme
        }
    }

    private func syncTypeScaleWithTheme() {
        let spec = ThemeManager.spec
        if TypeScale.shared.serif != spec.serif {
            TypeScale.shared.serif = spec.serif
        }
        if TypeScale.shared.handDrawnIcons != spec.handDrawnIcons {
            TypeScale.shared.handDrawnIcons = spec.handDrawnIcons
        }
    }

    private var restoredAccentTheme: AppTheme {
        if let raw = defaults.string(forKey: Key.accentThemeBeforeCreation),
           let stored = AppTheme(rawValue: raw) {
            return stored
        }
        return .breeze
    }

    var appearanceMode: AppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Key.appearanceMode) }
    }

    var effectiveColorScheme: ColorScheme? {
        if themeStyle == .create { return .light }
        switch appearanceMode {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    /// How solid the window's backdrop is, 0 (clear glass, the desktop shows through) to
    /// 1 (a solid base). With a wallpaper the backdrop is the picture, drawn at this same
    /// value, so the desktop shows through the picture below the solid end.
    var backdropOpacity: Double {
        didSet {
            guard !isApplyingStockBackdrop else { return }
            defaults.set(backdropOpacity, forKey: Key.backdropOpacity)
        }
    }
    @ObservationIgnored private var isApplyingStockBackdrop = false

    /// The stock backdrop for a theme style: Liquid Glass sits on a firmer base than the
    /// others. Applies only until the reader moves the slider; a stored value is kept.
    static func defaultBackdropOpacity(for style: ThemeStyle) -> Double {
        style == .liquidGlass ? 0.85 : 0.5
    }

    /// Follows the theme's stock backdrop while the reader has never set one, without storing it.
    private func applyStockBackdropIfUnset() {
        guard defaults.object(forKey: Key.backdropOpacity) == nil else { return }
        isApplyingStockBackdrop = true
        backdropOpacity = Self.defaultBackdropOpacity(for: themeStyle)
        isApplyingStockBackdrop = false
    }

    var solidSurfaces: SolidSurfaces? {
        themeStyle == .create ? SolidSurfaces.creation.adjusted(backdrop: backdropOpacity) : nil
    }

    var appLanguage: AppLanguage {
        didSet {
            defaults.set(appLanguage.rawValue, forKey: Key.appLanguage)
            guard !CaptureRun.isIsolated else { return }
            switch appLanguage {
            case .system:
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            case .english:
                UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
            case .simplifiedChinese:
                UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
            case .traditionalChinese:
                UserDefaults.standard.set(["zh-Hant"], forKey: "AppleLanguages")
            case .japanese:
                UserDefaults.standard.set(["ja"], forKey: "AppleLanguages")
            case .korean:
                UserDefaults.standard.set(["ko"], forKey: "AppleLanguages")
            case .french:
                UserDefaults.standard.set(["fr"], forKey: "AppleLanguages")
            }
        }
    }

    var collapseTopControls: Bool {
        didSet { defaults.set(collapseTopControls, forKey: Key.collapseTopControls) }
    }

    var textGeneration: TextGenerationChoice {
        didSet { defaults.set(textGeneration.rawValue, forKey: Key.textGeneration) }
    }

    /// Model selected for text generation; nil uses the provider's fast model.
    var textGenerationModelID: String? {
        didSet { defaults.set(textGenerationModelID, forKey: Key.textGenerationModelID) }
    }

    /// Reasoning effort selected for text generation; nil uses its default.
    var textGenerationEffort: String? {
        didSet { defaults.set(textGenerationEffort, forKey: Key.textGenerationEffort) }
    }

    var threadTitleMode: ThreadTitleMode {
        didSet { defaults.set(threadTitleMode.rawValue, forKey: Key.threadTitleMode) }
    }

    var shelfTitle: String {
        didSet { defaults.set(shelfTitle, forKey: Key.shelfTitle) }
    }

    var terminalHeight: Double {
        didSet { defaults.set(terminalHeight, forKey: Key.terminalHeight) }
    }

    /// Whether the attach menu lists recent downloads.
    var recentDownloadsPicker: Bool {
        didSet { defaults.set(recentDownloadsPicker, forKey: Key.recentDownloadsPicker) }
    }

    /// The folder a new thread opens in when no thread is selected. Updated whenever a thread
    /// is selected or created, so ⌘N stays in the last folder you used.
    var lastProjectID: UUID? {
        didSet {
            if let lastProjectID {
                defaults.set(lastProjectID.uuidString, forKey: Key.lastProjectID)
            } else {
                defaults.removeObject(forKey: Key.lastProjectID)
            }
        }
    }

    var lastThreadAffiliation: ThreadAffiliation? {
        didSet {
            if let lastThreadAffiliation { store(lastThreadAffiliation, forKey: Key.lastThreadAffiliation) }
            else { defaults.removeObject(forKey: Key.lastThreadAffiliation) }
        }
    }

    var zaiRegion: ZaiRegion {
        didSet {
            defaults.set(zaiRegion.rawValue, forKey: Key.zaiRegion)
            guard zaiRegion != oldValue else { return }
            syncZaiEndpointRegion()
        }
    }

    var byokEndpoints: [BYOKEndpoint] {
        didSet {
            guard byokEndpoints != oldValue else { return }
            store(byokEndpoints, forKey: Key.byokEndpoints)
            onBYOKChanged?()
        }
    }

    private var byokKeychainInputs: [String: String] = [:]
    private var decisionKeychainInputs: [String: String] = [:]

    /// Command Code signs in with `cmd login`; a Studio API key here is the alternative,
    /// handed to the CLI as `COMMAND_CODE_API_KEY`. Stored in the Keychain.
    var commandcodeAPIKeyInput: String {
        didSet {
            storeAPIKeyChange(commandcodeAPIKeyInput, from: oldValue, provider: .commandcode, fallbackKey: Key.commandcodeAPIKey)
        }
    }

    private(set) var apiKeyStoreErrors: [ProviderKind: String] = [:]
    private(set) var byokKeyStoreErrors: [String: String] = [:]
    private(set) var decisionKeyStoreErrors: [DecisionProviderKind: String] = [:]

    enum APIKeySource {
        case settings
        case environment(String)
        case none
    }

    @ObservationIgnored private var didReadKeychain = false
    @ObservationIgnored private var isReadingKeychain = false

    /// One provider's key as read: the Keychain's, or the legacy plaintext default
    /// for a Mac whose Keychain has no item yet.
    private struct StoredKey: Sendable {
        var value: String
        var inKeychain: Bool
        /// Only a confirmed absence lets the legacy key move in; a locked or denied read
        /// uses it for this session and leaves both stores as they are.
        var keychainMissing = false
        var migrationError: String?

        init(keychain: String, fallback: String) {
            inKeychain = !keychain.isEmpty
            value = inKeychain ? keychain : fallback
        }
    }

    private struct StoredKeys: Sendable {
        var commandcode: StoredKey
        var byok: [String: StoredKey]
        var decision: [String: StoredKey]
    }

    private static func legacyDefaultsKey(forBYOKAccount account: String) -> String? {
        switch account {
        case "DeepSeek API Key": Key.deepseekAPIKey
        case "Meta API Key": Key.metaAPIKey
        case "Z.ai API Key": Key.zaiAPIKey
        default: nil
        }
    }

    nonisolated static func presetEnvVar(for presetKind: BuiltInPresetKind?) -> String? {
        switch presetKind {
        case .deepseek: "DEEPSEEK_API_KEY"
        case .meta: "MODEL_API_KEY"
        case .zai: "ZAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openai: "OPENAI_API_KEY"
        case .openrouter: "OPENROUTER_API_KEY"
        case .gemini: "GEMINI_API_KEY"
        case .xai: "XAI_API_KEY"
        case .moonshot: "MOONSHOT_API_KEY"
        case .kimiCode: "KIMI_API_KEY"
        case .minimax: "MINIMAX_API_KEY"
        case .qwen: "DASHSCOPE_API_KEY"
        case .opencodeGo, .opencodeZen: "OPENCODE_API_KEY"
        case .commandCode: "COMMAND_CODE_API_KEY"
        case .ollamaCloud: "OLLAMA_API_KEY"
        case .zaiStandard, .qwenCoding, .ollama, nil: nil
        }
    }

    private var byokKeychainAccounts: [String] {
        var accounts: [String] = ["DeepSeek API Key", "Meta API Key", "Z.ai API Key"]
        for endpoint in byokEndpoints {
            if case .keychain(let account) = endpoint.auth, !account.isEmpty, !accounts.contains(account) {
                accounts.append(account)
            }
        }
        return accounts
    }

    private var decisionKeychainAccounts: [String] {
        DecisionProviderKind.allCases.map(\.keychainAccount)
    }

    private var keyFallbacks: (deepseek: String, meta: String, zai: String, commandcode: String) {
        guard !CaptureRun.isEnabled else { return ("", "", "", "") }
        return (
            defaults.string(forKey: Key.deepseekAPIKey) ?? "",
            defaults.string(forKey: Key.metaAPIKey) ?? "",
            defaults.string(forKey: Key.zaiAPIKey) ?? "",
            defaults.string(forKey: Key.commandcodeAPIKey) ?? ""
        )
    }

    /// Reads stored keys and migrates any legacy plaintext defaults.
    private nonisolated static func readKeys(
        fallbacks: (deepseek: String, meta: String, zai: String, commandcode: String),
        byokAccounts: [String],
        decisionAccounts: [String]
    ) -> StoredKeys {
        let legacyFallbacks: [String: String] = [
            "DeepSeek API Key": fallbacks.deepseek,
            "Meta API Key": fallbacks.meta,
            "Z.ai API Key": fallbacks.zai,
        ]
        var accounts = Set(legacyFallbacks.keys)
        accounts.formUnion(byokAccounts)
        var byok: [String: StoredKey] = [:]
        for account in accounts where !account.isEmpty {
            byok[account] = storedKey(account: account, fallback: legacyFallbacks[account] ?? "")
        }
        var decision: [String: StoredKey] = [:]
        for account in Set(decisionAccounts) where !account.isEmpty {
            decision[account] = storedKey(account: account, fallback: "")
        }
        return StoredKeys(
            commandcode: storedKey(for: .commandcode, fallback: fallbacks.commandcode),
            byok: byok,
            decision: decision
        )
    }

    /// Only reads: the legacy key is moved into the Keychain by `fillKeys` on the main
    /// actor, where a background read that loses the race to Settings can no longer write
    /// an old key over one the user has just saved or cleared.
    private nonisolated static func storedKey(for provider: ProviderKind, fallback: String) -> StoredKey {
        guard !CaptureRun.isEnabled else { return StoredKey(keychain: "", fallback: "") }
        switch APIKeychain.readResult(for: provider) {
        case .value(let stored):
            return StoredKey(keychain: stored.trimmingCharacters(in: .whitespacesAndNewlines), fallback: fallback)
        case .missing:
            var key = StoredKey(keychain: "", fallback: fallback)
            key.keychainMissing = true
            return key
        case .invalid, .unavailable:
            return StoredKey(keychain: "", fallback: fallback)
        }
    }

    /// Sibling reader for BYOK Keychain accounts (`DeepSeek API Key`, `Meta API Key`,
    /// `Z.ai API Key`, and any custom `.keychain(account:)` in `byokEndpoints`).
    private nonisolated static func storedKey(account: String, fallback: String) -> StoredKey {
        guard !CaptureRun.isEnabled else { return StoredKey(keychain: "", fallback: "") }
        switch APIKeychain.readResult(account) {
        case .value(let stored):
            return StoredKey(keychain: stored.trimmingCharacters(in: .whitespacesAndNewlines), fallback: fallback)
        case .missing:
            var key = StoredKey(keychain: "", fallback: fallback)
            key.keychainMissing = true
            return key
        case .invalid, .unavailable:
            return StoredKey(keychain: "", fallback: fallback)
        }
    }

    /// The stored keys, from the Keychain the first time anything asks for one. The fill
    /// bypasses the observers above, which write edited keys back to the Keychain.
    private func readKeychainIfNeeded() {
        guard !didReadKeychain else { return }
        fillKeys(Self.readKeys(
            fallbacks: keyFallbacks,
            byokAccounts: byokKeychainAccounts,
            decisionAccounts: decisionKeychainAccounts
        ))
    }

    /// Reads the keys off the main thread once the window is up, so neither the first
    /// frame nor the first ask waits on securityd. An ask that comes first reads for itself.
    func loadKeychainInBackground() async {
        guard !didReadKeychain else { return }
        let fallbacks = keyFallbacks
        let accounts = byokKeychainAccounts
        let decisionAccounts = decisionKeychainAccounts
        let keys = await Task.detached(priority: .userInitiated) {
            Self.readKeys(fallbacks: fallbacks, byokAccounts: accounts, decisionAccounts: decisionAccounts)
        }.value
        fillKeys(keys)
    }

    private func fillKeys(_ keys: StoredKeys) {
        guard !didReadKeychain else { return }
        didReadKeychain = true

        var commandKey = keys.commandcode
        if commandKey.keychainMissing, !commandKey.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch APIKeychain.insertIfMissing(commandKey.value, for: .commandcode) {
            case .inserted:
                commandKey.inKeychain = true
            case .existing:
                // Saved elsewhere since the read: that key wins over the legacy one.
                commandKey.value = APIKeychain.key(for: .commandcode, fallback: commandKey.value)
                commandKey.inKeychain = true
            case .failed(let error):
                commandKey.migrationError = error
            }
        }
        if commandKey.inKeychain { defaults.removeObject(forKey: Key.commandcodeAPIKey) }
        if let error = commandKey.migrationError {
            apiKeyStoreErrors[.commandcode] = error
        }

        var resolvedBYOK: [String: String] = [:]
        for (account, stored) in keys.byok {
            var key = stored
            if key.keychainMissing, !key.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                switch APIKeychain.insertIfMissing(key.value, account: account) {
                case .inserted:
                    key.inKeychain = true
                case .existing:
                    key.value = APIKeychain.read(account) ?? key.value
                    key.inKeychain = true
                case .failed(let error):
                    key.migrationError = error
                }
            }
            resolvedBYOK[account] = key.value
            if key.inKeychain, let fallbackKey = Self.legacyDefaultsKey(forBYOKAccount: account) {
                defaults.removeObject(forKey: fallbackKey)
            }
            if let error = key.migrationError {
                byokKeyStoreErrors[account] = error
            }
        }

        var resolvedDecision: [String: String] = [:]
        for (account, stored) in keys.decision {
            resolvedDecision[account] = stored.value
        }

        isReadingKeychain = true
        byokKeychainInputs = resolvedBYOK
        decisionKeychainInputs = resolvedDecision
        commandcodeAPIKeyInput = commandKey.value
        isReadingKeychain = false
        onKeychainLoaded?()
    }

    private func syncZaiEndpointRegion() {
        let knownHosts = Set(ZaiRegion.allCases.map(\.host))
        let targetURL = "https://\(zaiRegion.host)/api/coding/paas/v4"
        var updated = byokEndpoints
        var changed = false
        for index in updated.indices where updated[index].presetKind == .zai {
            if let host = URL(string: updated[index].baseURL)?.host,
               knownHosts.contains(host),
               updated[index].baseURL != targetURL {
                updated[index].baseURL = targetURL
                changed = true
            }
        }
        if changed {
            byokEndpoints = updated
        } else {
            onBYOKChanged?()
        }
    }

    func rawBYOKKeychainInput(account: String) -> String {
        readKeychainIfNeeded()
        if let cached = byokKeychainInputs[account] { return cached }
        guard !CaptureRun.isEnabled, !account.isEmpty else { return "" }
        let stored = APIKeychain.read(account) ?? ""
        byokKeychainInputs[account] = stored
        return stored
    }

    func setRawBYOKKeychainInput(_ value: String, account: String) {
        readKeychainIfNeeded()
        let oldValue = byokKeychainInputs[account] ?? ""
        byokKeychainInputs[account] = value
        guard !isReadingKeychain, (value != oldValue || byokKeyStoreErrors[account] != nil) else { return }
        if !CaptureRun.isEnabled {
            if let error = APIKeychain.store(value, account: account) {
                byokKeyStoreErrors[account] = error
            } else {
                byokKeyStoreErrors.removeValue(forKey: account)
                if let legacyKey = Self.legacyDefaultsKey(forBYOKAccount: account) {
                    defaults.removeObject(forKey: legacyKey)
                }
            }
        }
        onBYOKChanged?()
    }

    func byokAPIKey(for endpoint: BYOKEndpoint) -> String {
        switch endpoint.auth {
        case .none:
            return ""
        case .env(let variable):
            return (LoginEnvironment.current[variable] ?? "").trimmed
        case .keychain(let account):
            let cached = rawBYOKKeychainInput(account: account).trimmed
            if !cached.isEmpty { return cached }
            if let envVar = Self.presetEnvVar(for: endpoint.presetKind) {
                return (LoginEnvironment.current[envVar] ?? "").trimmed
            }
            return ""
        }
    }

    func byokKeySource(for endpoint: BYOKEndpoint) -> APIKeySource {
        switch endpoint.auth {
        case .none:
            return .none
        case .env(let variable):
            let value = (LoginEnvironment.current[variable] ?? "").trimmed
            return value.isEmpty ? .none : .environment(variable)
        case .keychain(let account):
            if !rawBYOKKeychainInput(account: account).trimmed.isEmpty {
                return .settings
            }
            if let envVar = Self.presetEnvVar(for: endpoint.presetKind),
               !(LoginEnvironment.current[envVar] ?? "").trimmed.isEmpty {
                return .environment(envVar)
            }
            return .none
        }
    }

    private static func resolvedDecisionEnvVar(_ raw: String?) -> String? {
        raw?.trimmed.nilIfEmpty
    }

    func rawDecisionKeychainInput(for provider: DecisionProviderKind) -> String {
        readKeychainIfNeeded()
        let account = provider.keychainAccount
        if let cached = decisionKeychainInputs[account] { return cached }
        guard !CaptureRun.isEnabled, !account.isEmpty else { return "" }
        let stored = APIKeychain.read(account) ?? ""
        decisionKeychainInputs[account] = stored
        return stored
    }

    func setRawDecisionKeychainInput(_ value: String, for provider: DecisionProviderKind) {
        readKeychainIfNeeded()
        let account = provider.keychainAccount
        let oldValue = decisionKeychainInputs[account] ?? ""
        decisionKeychainInputs[account] = value
        guard !isReadingKeychain, (value != oldValue || decisionKeyStoreErrors[provider] != nil) else { return }
        guard !CaptureRun.isEnabled, !account.isEmpty else { return }
        if let error = APIKeychain.store(value, account: account) {
            decisionKeyStoreErrors[provider] = error
        } else {
            decisionKeyStoreErrors.removeValue(forKey: provider)
        }
    }

    func decisionAPIKey(for provider: DecisionProviderKind) -> String {
        let cached = rawDecisionKeychainInput(for: provider).trimmed
        if !cached.isEmpty { return cached }
        if let envVar = Self.resolvedDecisionEnvVar(provider.envVar) {
            return (LoginEnvironment.current[envVar] ?? "").trimmed
        }
        return ""
    }

    func decisionKeySource(for provider: DecisionProviderKind) -> APIKeySource {
        if !rawDecisionKeychainInput(for: provider).trimmed.isEmpty {
            return .settings
        }
        if let envVar = Self.resolvedDecisionEnvVar(provider.envVar),
           !(LoginEnvironment.current[envVar] ?? "").trimmed.isEmpty {
            return .environment(envVar)
        }
        return .none
    }

    var activeDecisionRuntimeConfig: DecisionResolvedRuntimeConfig? {
        guard !CaptureRun.isEnabled,
              extensionsExperimentalEnabled,
              experimentalDecisionModelEnabled else {
            return nil
        }
        let apiKey = decisionAPIKey(for: decisionModelConfig.provider)
        guard decisionModelConfig.isConfigured(apiKey: apiKey) else {
            return nil
        }
        return DecisionResolvedRuntimeConfig(config: decisionModelConfig, apiKey: apiKey)
    }

    var deepSeekAPIKey: String {
        presetAPIKey(.deepseek)
    }

    var zaiAPIKey: String {
        presetAPIKey(.zai)
    }

    var commandcodeAPIKey: String {
        readKeychainIfNeeded()
        let stored = commandcodeAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty { return stored }
        guard let envVar = ProviderKind.commandcode.apiKeyEnvVar else { return "" }
        return (LoginEnvironment.current[envVar] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Failed writes keep the edited key in memory without creating a plaintext copy.
    private func storeAPIKeyChange(_ value: String, from oldValue: String, provider: ProviderKind, fallbackKey: String) {
        guard !isReadingKeychain, value != oldValue, !CaptureRun.isEnabled else { return }
        if let error = APIKeychain.store(value, for: provider) {
            apiKeyStoreErrors[provider] = error
        } else {
            apiKeyStoreErrors.removeValue(forKey: provider)
            defaults.removeObject(forKey: fallbackKey)
        }
    }

    private(set) var binaryPaths: [String: String] {
        didSet {
            guard CaptureRun.isControlReplay || CaptureRun.isEnabled else { return }
            defaults.set(binaryPaths, forKey: Key.binaryPaths)
        }
    }

    private(set) var disabledProviders: [String] {
        didSet { defaults.set(disabledProviders, forKey: Key.disabledProviders) }
    }

    /// CLI update checks the user turned off, stored by provider id. Older preferences
    /// have no entry, so a provider stays monitored until it is listed here.
    private(set) var unmonitoredProviders: [String] {
        didSet { defaults.set(unmonitoredProviders, forKey: Key.unmonitoredProviders) }
    }

    var showsProviderUsage: Bool {
        didSet { defaults.set(showsProviderUsage, forKey: Key.showsProviderUsage) }
    }

    private(set) var lastModels: [String: String] {
        didSet { defaults.set(lastModels, forKey: Key.models) }
    }

    private(set) var lastEfforts: [String: String] {
        didSet { defaults.set(lastEfforts, forKey: Key.efforts) }
    }

    /// The pair a chat was last put in from the model picker, so a new chat with no chat to
    /// carry from (after a relaunch, say) starts in it rather than on the bare last model.
    /// Cleared when a chat leaves its pair or the pair is removed.
    var lastHydraPairID: UUID? {
        didSet { defaults.set(lastHydraPairID?.uuidString, forKey: Key.lastHydraPair) }
    }

    private(set) var modelList: [ModelPin] {
        didSet { store(modelList, forKey: Key.modelList) }
    }

    private(set) var modelPreferences: [String: ModelPreference] {
        didSet { store(modelPreferences, forKey: Key.modelPreferences) }
    }

    /// The headings between the pins, kept apart from `modelList` so that list stays what
    /// it always was. Read them through `modelListItems`.
    private(set) var modelSections: [ModelSection] {
        didSet { store(modelSections, forKey: Key.modelSections) }
    }

    /// The headings folded shut in the composer's picker.
    private(set) var collapsedModelSections: Set<UUID> {
        didSet { defaults.set(collapsedModelSections.map(\.uuidString), forKey: Key.collapsedModelSections) }
    }

    /// The tip in Settings › Models that suggests groups, once closed.
    var dismissedModelGroupsTip: Bool {
        didSet { defaults.set(dismissedModelGroupsTip, forKey: Key.dismissedModelGroupsTip) }
    }

    /// Model pickers show the newest three versions of each line; chosen, default and
    /// in-use models always show.
    var hidesOutdatedModels: Bool {
        didSet { defaults.set(hidesOutdatedModels, forKey: Key.hidesOutdatedModels) }
    }

    /// The model and the pair new chats were last started on from the picker, offered
    /// again as Recent. Kept apart, so going back and forth between a model and a
    /// temporary pair never loses the pair.
    private(set) var lastNewChatModel: ModelPin? {
        didSet { store(lastNewChatModel, forKey: Key.lastNewChatModel) }
    }

    private(set) var lastNewChatPair: HydraPair? {
        didSet { store(lastNewChatPair, forKey: Key.lastNewChatPair) }
    }

    /// The per-chat Hydra choice new threads start with. Updated when toggling sub-agents
    /// on an empty new chat, so the choice sticks as the default across relaunches.
    var hydraDefaultEnabled: Bool {
        didSet { defaults.set(hydraDefaultEnabled, forKey: Key.hydraDefaultEnabled) }
    }

    /// Remembered adaptive sub-agent (Chimera) preference for new chats when using Last
    /// selection; nil means unset and falls back to the most recent sub-agent thread.
    var chimeraDefaultEnabled: Bool? {
        didSet {
            if let chimeraDefaultEnabled {
                defaults.set(chimeraDefaultEnabled, forKey: Key.chimeraDefaultEnabled)
            } else {
                defaults.removeObject(forKey: Key.chimeraDefaultEnabled)
            }
        }
    }

    var isChimeraDefaultEnabled: Bool { chimeraDefaultEnabled == true }

    /// The first chat's Hydra intro was read (see `HydraIntroPopover`).
    var hasSeenHydraIntro: Bool {
        didSet { defaults.set(hasSeenHydraIntro, forKey: Key.hasSeenHydraIntro) }
    }

    /// Hydra's delegation control: every message goes to the lead, which decides what heads take.
    var hydraTilt: HydraTilt {
        didSet { defaults.set(hydraTilt.rawValue, forKey: Key.hydraTilt) }
    }

    /// A head Tivano runs gets a copy of the checkout of its own, so no head ever
    /// sees another's half-done work; its changes land in the chat's checkout when it
    /// reports. Off, the heads work in the checkout itself.
    var hydraIsolateHeads: Bool {
        didSet { defaults.set(hydraIsolateHeads, forKey: Key.hydraIsolateHeads) }
    }

    /// How aggressively the lead may run parallel sub-agents across chats.
    /// A pair's own concurrency tier still applies when stricter.
    var hydraConcurrencyTier: HydraConcurrencyTier {
        didSet {
            defaults.set(hydraConcurrencyTier.rawValue, forKey: Key.hydraConcurrencyTier)
            if !CaptureRun.isControlReplay {
                defaults.removeObject(forKey: Key.hydraMaxHeads)
            }
        }
    }

    /// Resolves the runtime cap on parallel sub-agents for a launch.
    /// When `CaptureRun.isControlReplay` is true and defaults holds an integer `"hydraMaxHeads"`,
    /// that integer override wins so blackbox replay queuing tests remain lossless.
    func resolvedMaxConcurrentHeads(pairTier: HydraConcurrencyTier?) -> Int? {
        if CaptureRun.isControlReplay,
           let override = defaults.object(forKey: Key.hydraMaxHeads) as? Int,
           override > 0 {
            return override
        }
        let effective = pairTier.map { HydraConcurrencyTier.stricter($0, hydraConcurrencyTier) } ?? hydraConcurrencyTier
        return effective.maxConcurrentHeads
    }

    var hydraReviewEnabled: Bool {
        didSet { defaults.set(hydraReviewEnabled, forKey: Key.hydraReviewEnabled) }
    }

    var hydraReviewFirst: HydraReviewChoice {
        didSet { store(hydraReviewFirst, forKey: Key.hydraReviewFirst) }
    }

    var hydraReviewSecond: HydraReviewChoice {
        didSet { store(hydraReviewSecond, forKey: Key.hydraReviewSecond) }
    }

    /// A head's panel shows its whole conversation instead of the progress bar. Off unless
    /// asked: the bar says how far it is and how long it took, the steps are the sidebar's
    /// to show.
    var hydraShowsHeadDetails: Bool {
        didSet { defaults.set(hydraShowsHeadDetails, forKey: Key.hydraShowsHeadDetails) }
    }

    /// Turning panel auto-opening off hides panels without interrupting any sub-agent work.
    var hydraAutoOpensPanels: Bool {
        didSet {
            defaults.set(hydraAutoOpensPanels, forKey: Key.hydraAutoOpensPanels)
            onHydraAutoOpensPanelsChanged?()
        }
    }

    /// Heads think at a working effort rather than the lead's own: a lead above medium
    /// sends out medium heads on the same model (a scale without a medium works out at
    /// its middle rung), unless the pair names an effort for
    /// them (see `AppModel.hydraHeadsEffort`).
    var hydraTempersHeadEffort: Bool {
        didSet { defaults.set(hydraTempersHeadEffort, forKey: Key.hydraTempersHeadEffort) }
    }

    /// The lead-and-heads pairings, in the order Settings and the model picker show them.
    /// Reordering writes this array; nothing else stores the order.
    var chimeraPresets: [ChimeraPreset] {
        didSet { store(chimeraPresets, forKey: Key.chimeraPresets) }
    }

    var chimeraPinnedColumns: [ChimeraPick?] {
        didSet {
            let normalized = Self.normalizedChimeraPinnedColumns(chimeraPinnedColumns)
            if normalized != chimeraPinnedColumns {
                chimeraPinnedColumns = normalized
            }
            store(chimeraPinnedColumns, forKey: Key.chimeraPinnedColumns)
        }
    }

    var chimeraRoleOtherPicks: [UUID: ChimeraPick] {
        didSet {
            let encoded = Dictionary(uniqueKeysWithValues: chimeraRoleOtherPicks.map { ($0.key.uuidString, $0.value) })
            store(encoded, forKey: Key.chimeraRoleOtherPicks)
        }
    }

    /// Role IDs whose active routing slot is their dedicated +1 Other slot, kept
    /// distinct even when that Other slot holds the same model as a fixed slot.
    var chimeraRoleUsesOtherSlot: Set<UUID> {
        didSet {
            let encoded = chimeraRoleUsesOtherSlot.map(\.uuidString).sorted()
            store(encoded, forKey: Key.chimeraRoleUsesOtherSlot)
        }
    }

    private(set) var hydraPairs: [HydraPair] {
        didSet { store(hydraPairs, forKey: Key.hydraPairs) }
    }

    init() {
        let defaults = CaptureRun.defaults ?? .standard
        Self.writeBackLegacyPreferences(defaults)
        defaultProvider = ProviderKind(storedValue: defaults.string(forKey: Key.defaultProvider) ?? "") ?? .codex
        defaultRuntimeMode = RuntimeMode(rawValue: defaults.string(forKey: Key.runtimeMode) ?? "") ?? .fullAccess
        defaultWorkspaceMode = WorkspaceMode(rawValue: defaults.string(forKey: Key.workspaceMode) ?? "") ?? .auto
        let loadedNewThreadDefault = Self.load(NewThreadDefault.self, forKey: Key.newThreadDefault)
        let earlyLegacyHydraDisabled = !defaults.bool(forKey: Key.didMigratePerChatSubagentsV1)
            && (defaults.object(forKey: Key.legacyHydraEnabled) as? Bool) == false
        if earlyLegacyHydraDisabled, loadedNewThreadDefault?.pairID != nil {
            newThreadDefault = nil
            defaults.removeObject(forKey: Key.newThreadDefault)
        } else {
            newThreadDefault = loadedNewThreadDefault
        }
        newThreadLocation = NewThreadLocation(rawValue: defaults.string(forKey: Key.newThreadLocation) ?? "") ?? .recent
        quickChatEnabled = defaults.bool(forKey: Key.quickChatEnabled)
        quickChatChord = defaults.bool(forKey: Key.quickChatChordCleared) ? nil : (Self.load(KeyChord.self, forKey: Key.quickChatChord) ?? Self.defaultQuickChatChord)
        floatingChatOrbEnabled = defaults.object(forKey: Key.floatingChatOrbEnabled) as? Bool ?? false
        floatingOrbScreenUUID = defaults.string(forKey: Key.floatingOrbScreenUUID) ?? ""
        floatingOrbRelX = defaults.object(forKey: Key.floatingOrbRelX) as? Double ?? -1
        floatingOrbRelY = defaults.object(forKey: Key.floatingOrbRelY) as? Double ?? -1
        floatingOrbDockedEdge = defaults.string(forKey: Key.floatingOrbDockedEdge) ?? "none"
        chimeWhenFinished = defaults.object(forKey: Key.chime) as? Bool ?? true
        taskSleepMode = TaskSleepMode(rawValue: defaults.string(forKey: Key.taskSleepMode) ?? "") ?? .system
        confirmBeforeDeleting = defaults.object(forKey: Key.confirmDelete) as? Bool ?? true
        let storedAutoShelveDays = defaults.integer(forKey: Key.autoShelveDays)
        autoShelveDays = ProjectShelfPolicy.dayOptions.contains(storedAutoShelveDays) ? storedAutoShelveDays : 0
        autoUpdateEnabled = defaults.object(forKey: Key.autoUpdateEnabled) as? Bool ?? true
        updateChannel = UpdateChannel.resolved(from: defaults.string(forKey: Key.updateChannel))
        let initialZaiRegion = ZaiRegion(rawValue: defaults.string(forKey: Key.zaiRegion) ?? "") ?? .global
        zaiRegion = initialZaiRegion
        uiFontSize = Self.clampedFontSize(defaults, key: Key.uiFontSize, stock: TypeScale.defaultUI, range: TypeScale.uiRange)
        contentFontSize = Self.clampedFontSize(defaults, key: Key.contentFontSize, stock: TypeScale.defaultContent, range: TypeScale.contentRange)
        codeFontSize = Self.clampedFontSize(defaults, key: Key.codeFontSize, stock: TypeScale.defaultCode, range: TypeScale.codeRange)
        sidebarActivityView = defaults.bool(forKey: Key.sidebarActivityView)
        sidebarProjectsCollapsed = defaults.bool(forKey: Key.sidebarProjectsCollapsed)
        sidebarTasksCollapsed = defaults.bool(forKey: Key.sidebarTasksCollapsed)
        weatherWindowMode = Self.resolveWeatherWindowMode(defaults)
        codexVoice = defaults.string(forKey: Key.codexVoice)
        voiceEnabled = defaults.bool(forKey: Key.voiceEnabled)
        promptPredictionsEnabled = defaults.object(forKey: Key.promptPredictionsEnabled) as? Bool ?? true
        threadCuesEnabled = defaults.object(forKey: Key.threadCuesEnabled) as? Bool ?? false
        compactReplies = defaults.object(forKey: Key.compactReplies) as? Bool ?? false
        HydraPrompts.acceptsChimeraFence = true
        chimeraAutoDispatch = defaults.bool(forKey: Key.chimeraAutoDispatch)
        // Local control and Remote MCP used to need Alpha too; keep what was in effect.
        let storedAlphaEnabled = defaults.bool(forKey: Key.alphaEnabled)
        var storedExternalControl = defaults.bool(forKey: Key.externalControlEnabled)
        var storedRemoteMCP = defaults.bool(forKey: Key.remoteMCPEnabled)
        if !defaults.bool(forKey: Key.controlLeftAlpha) {
            storedExternalControl = storedAlphaEnabled && storedExternalControl
            storedRemoteMCP = storedAlphaEnabled && storedRemoteMCP
            defaults.set(storedExternalControl, forKey: Key.externalControlEnabled)
            defaults.set(storedRemoteMCP, forKey: Key.remoteMCPEnabled)
            defaults.set(true, forKey: Key.controlLeftAlpha)
        }
        externalControlEnabled = storedExternalControl
        remoteMCPEnabled = storedRemoteMCP
        remoteMCPPublicURL = defaults.string(forKey: Key.remoteMCPPublicURL) ?? ""
        remoteMCPPort = defaults.integer(forKey: Key.remoteMCPPort)
        remoteMCPFullAccess = defaults.bool(forKey: Key.remoteMCPFullAccess)
        cliInstallationTarget = defaults.string(forKey: Key.cliInstallationTarget)
        let initialExtensions = Self.resolveInitialExtensionsState(defaults: defaults) {
            Self.detectExtensionsUsageSignals(
                defaults: defaults,
                externalControlEnabled: storedExternalControl,
                remoteMCPEnabled: storedRemoteMCP,
                storageRoot: Storage.root,
                tokenUsageSnapshotURL: TokenUsageCache.fileURL
            )
        }
        extensionsConnectionsEnabled = initialExtensions.connections
        extensionsTokenUsageEnabled = initialExtensions.tokenUsage
        extensionsExperimentalEnabled = defaults.bool(forKey: Key.extensionsExperimentalEnabled)
        experimentalDecisionModelEnabled = defaults.bool(forKey: Key.experimentalDecisionModelEnabled)
        decisionModelConfig = Self.load(DecisionModelConfig.self, forKey: Key.decisionModelConfig) ?? DecisionModelConfig()
        backdropOpacity = defaults.object(forKey: Key.backdropOpacity) as? Double ?? Self.defaultBackdropOpacity(for: .liquidGlass)
        collapseTopControls = defaults.object(forKey: Key.collapseTopControls) as? Bool ?? true
        let initialTheme = AppTheme(rawValue: defaults.string(forKey: Key.appTheme) ?? "") ?? .breeze
        var initialThemeStyle = ThemeStyle(rawValue: defaults.string(forKey: Key.themeStyle) ?? "") ?? .liquidGlass
        if !initialThemeStyle.isAvailable {
            initialThemeStyle = .texture
            defaults.set(initialThemeStyle.rawValue, forKey: Key.themeStyle)
        }
        theme = initialTheme
        themeStyle = initialThemeStyle
        if defaults.object(forKey: Key.backdropOpacity) == nil {
            backdropOpacity = Self.defaultBackdropOpacity(for: initialThemeStyle)
        }
        appIconChoice = AppIconChoice(rawValue: defaults.string(forKey: Key.appIconChoice) ?? "") ?? .automatic
        ThemeManager.apply(theme: initialTheme, style: initialThemeStyle)
        TypeScale.shared.serif = ThemeManager.spec.serif
        TypeScale.shared.handDrawnIcons = ThemeManager.spec.handDrawnIcons
        appearanceMode = AppearanceMode(rawValue: defaults.string(forKey: Key.appearanceMode) ?? "") ?? .system
        appLanguage = AppLanguage(rawValue: defaults.string(forKey: Key.appLanguage) ?? "") ?? .system
        textGeneration = TextGenerationChoice(rawValue: defaults.string(forKey: Key.textGeneration) ?? "") ?? .automatic
        textGenerationModelID = defaults.string(forKey: Key.textGenerationModelID)
        textGenerationEffort = defaults.string(forKey: Key.textGenerationEffort)
        threadTitleMode = ThreadTitleMode(rawValue: defaults.string(forKey: Key.threadTitleMode) ?? "") ?? .firstTurn
        shelfTitle = defaults.string(forKey: Key.shelfTitle) ?? ""
        terminalHeight = defaults.object(forKey: Key.terminalHeight) as? Double ?? 260
        recentDownloadsPicker = defaults.object(forKey: Key.recentDownloadsPicker) as? Bool ?? true
        if let stored = defaults.string(forKey: Key.lastProjectID) {
            lastProjectID = UUID(uuidString: stored)
        } else {
            lastProjectID = nil
        }
        if let data = defaults.data(forKey: Key.lastThreadAffiliation) {
            lastThreadAffiliation = try? Self.decoder.decode(ThreadAffiliation.self, from: data)
        } else {
            lastThreadAffiliation = defaults.string(forKey: Key.lastProjectID)
                .flatMap(UUID.init(uuidString:)).map(ThreadAffiliation.project)
        }
        // Read from the Keychain later (see `loadKeychainInBackground`), not before the first frame.
        commandcodeAPIKeyInput = ""
        var loadedEndpoints: [BYOKEndpoint]
        if defaults.object(forKey: Key.byokEndpoints) != nil,
           let decoded = Self.load([Lenient<BYOKEndpoint>].self, forKey: Key.byokEndpoints)?.compactMap(\.value) {
            loadedEndpoints = decoded
        } else {
            loadedEndpoints = BYOKCatalog.defaultEndpoints(zaiRegion: initialZaiRegion)
        }
        // One-time migration moving the built-in Meta preset onto OpenAI Responses; delete in the next minor release.
        if !defaults.bool(forKey: Key.byokMetaResponsesMigrated) {
            defaults.set(true, forKey: Key.byokMetaResponsesMigrated)
            var migratedMeta = false
            for index in loadedEndpoints.indices {
                if loadedEndpoints[index].presetKind == .meta,
                   loadedEndpoints[index].wireProtocol == .openAIChat,
                   URL(string: loadedEndpoints[index].baseURL.trimmed)?.host?.lowercased() == "api.meta.ai" {
                    loadedEndpoints[index].wireProtocol = .openAIResponses
                    loadedEndpoints[index].compat.reasoningReplay = .openAIEncrypted
                    migratedMeta = true
                }
            }
            if migratedMeta,
               defaults.object(forKey: Key.byokEndpoints) != nil,
               let data = try? JSONEncoder().encode(loadedEndpoints) {
                defaults.set(data, forKey: Key.byokEndpoints)
            }
        }
        // One-time migration upgrading BYOK reasoning and token compat defaults; delete in the next minor release.
        if !defaults.bool(forKey: Key.byokReasoningCompatMigrated) {
            defaults.set(true, forKey: Key.byokReasoningCompatMigrated)
            var migratedReasoningCompat = false
            for index in loadedEndpoints.indices {
                switch loadedEndpoints[index].presetKind {
                case .openrouter:
                    if loadedEndpoints[index].compat.thinkingFormat == .none {
                        loadedEndpoints[index].compat.thinkingFormat = .openRouterReasoning
                        loadedEndpoints[index].compat.reasoningReplay = .reasoning
                        migratedReasoningCompat = true
                    }
                case .ollama:
                    if loadedEndpoints[index].compat.thinkingFormat == .none {
                        loadedEndpoints[index].compat.thinkingFormat = .openAIReasoningEffort
                        loadedEndpoints[index].compat.reasoningReplay = .reasoning
                        migratedReasoningCompat = true
                    }
                case .openai:
                    if loadedEndpoints[index].compat.maxTokensField == .maxTokens {
                        loadedEndpoints[index].compat.maxTokensField = .maxCompletionTokens
                        migratedReasoningCompat = true
                    }
                case nil:
                    if loadedEndpoints[index].wireProtocol == .openAIChat,
                       loadedEndpoints[index].compat.thinkingFormat == .none {
                        loadedEndpoints[index].compat.thinkingFormat = .openAIReasoningEffort
                        migratedReasoningCompat = true
                    }
                default:
                    break
                }
            }
            if migratedReasoningCompat,
               defaults.object(forKey: Key.byokEndpoints) != nil,
               let data = try? JSONEncoder().encode(loadedEndpoints) {
                defaults.set(data, forKey: Key.byokEndpoints)
            }
        }
        // One-time migration bringing persisted OpenRouter / OpenAI built-in presets onto
        // updated WireCompat defaults while preserving user custom endpoints and overrides.
        if !defaults.bool(forKey: Key.byokPresetCompatMigratedV1) {
            defaults.set(true, forKey: Key.byokPresetCompatMigratedV1)
            if BYOKEndpoint.migrateBuiltInPresetCompat(&loadedEndpoints),
               defaults.object(forKey: Key.byokEndpoints) != nil,
               let data = try? JSONEncoder().encode(loadedEndpoints) {
                defaults.set(data, forKey: Key.byokEndpoints)
            }
        }
        // One-time migration raising persisted non-custom models stuck on the legacy 16,384
        // fallback maxOutputTokens to the current preset and model-family defaults.
        if !defaults.bool(forKey: Key.byokMaxOutputTokensMigratedV1) {
            defaults.set(true, forKey: Key.byokMaxOutputTokensMigratedV1)
            if BYOKCatalog.migrateStaleFallbackMaxOutputTokens(&loadedEndpoints),
               defaults.object(forKey: Key.byokEndpoints) != nil,
               let data = try? JSONEncoder().encode(loadedEndpoints) {
                defaults.set(data, forKey: Key.byokEndpoints)
            }
        }
        binaryPaths = defaults.dictionary(forKey: Key.binaryPaths) as? [String: String] ?? [:]
        let rawDefaultProvider = defaults.string(forKey: Key.defaultProvider)
        let rawLastModels = defaults.dictionary(forKey: Key.models) as? [String: String] ?? [:]
        let rawLastEfforts = defaults.dictionary(forKey: Key.efforts) as? [String: String] ?? [:]
        let rawPinProviders = (Self.load([StoredPin].self, forKey: Key.modelList) ?? []).map(\.provider)
        var disabled = defaults.stringArray(forKey: Key.disabledProviders) ?? []
        if !defaults.bool(forKey: Key.retiredTivanoCodeMerged) {
            defaults.set(true, forKey: Key.retiredTivanoCodeMerged)
            let retired = ["deepseek", "meta", "zai"]
            let disabledRetired = Set(disabled.filter { retired.contains($0) })
            if !disabledRetired.isEmpty {
                var endpointsChanged = false
                for index in loadedEndpoints.indices {
                    let key = loadedEndpoints[index].presetKind?.rawValue ?? loadedEndpoints[index].id
                    if disabledRetired.contains(key), loadedEndpoints[index].isEnabled {
                        loadedEndpoints[index].isEnabled = false
                        endpointsChanged = true
                    }
                }
                if endpointsChanged, let data = try? JSONEncoder().encode(loadedEndpoints) {
                    defaults.set(data, forKey: Key.byokEndpoints)
                }
            }
            var merged = disabled.filter { !retired.contains($0) }
            let allThreeDisabled = retired.allSatisfy { disabledRetired.contains($0) }
            let noneDefaultOrPinned = !retired.contains(rawDefaultProvider ?? "")
                && !rawPinProviders.contains(where: { retired.contains($0) })
            if allThreeDisabled && noneDefaultOrPinned, !merged.contains(ProviderKind.tivanoCode.rawValue) {
                merged.append(ProviderKind.tivanoCode.rawValue)
            }
            if merged != disabled { defaults.set(merged, forKey: Key.disabledProviders) }
            disabled = merged
        }
        byokEndpoints = loadedEndpoints
        disabledProviders = disabled
        unmonitoredProviders = defaults.stringArray(forKey: Key.unmonitoredProviders) ?? []
        showsProviderUsage = defaults.object(forKey: Key.showsProviderUsage) as? Bool ?? true
        var migratedLastModels = rawLastModels
        var migratedLastEfforts = rawLastEfforts
        let retiredTivanoCode = ["deepseek", "meta", "zai"]
        let tivanoCodeKey = ProviderKind.tivanoCode.rawValue
        let preferredRetiredOrder: [String] = if let rawDefaultProvider, retiredTivanoCode.contains(rawDefaultProvider) {
            [rawDefaultProvider] + retiredTivanoCode.filter { $0 != rawDefaultProvider }
        } else {
            retiredTivanoCode
        }
        if migratedLastModels[tivanoCodeKey] == nil {
            for retired in preferredRetiredOrder {
                if let rawModel = migratedLastModels[retired],
                   let migratedModel = ProviderKind.migratedTivanoCodeModel(rawModel, fromRawProvider: retired, fillDefault: true) {
                    migratedLastModels[tivanoCodeKey] = migratedModel
                    if migratedLastEfforts[tivanoCodeKey] == nil, let effort = migratedLastEfforts[retired] {
                        migratedLastEfforts[tivanoCodeKey] = effort
                    }
                    break
                }
            }
        }
        if migratedLastEfforts[tivanoCodeKey] == nil {
            for retired in preferredRetiredOrder {
                if let effort = migratedLastEfforts[retired] {
                    migratedLastEfforts[tivanoCodeKey] = effort
                    break
                }
            }
        }
        for retired in retiredTivanoCode {
            migratedLastModels.removeValue(forKey: retired)
            migratedLastEfforts.removeValue(forKey: retired)
        }
        if migratedLastModels != rawLastModels {
            defaults.set(migratedLastModels, forKey: Key.models)
        }
        if migratedLastEfforts != rawLastEfforts {
            defaults.set(migratedLastEfforts, forKey: Key.efforts)
        }
        lastModels = migratedLastModels
        lastEfforts = migratedLastEfforts
        let didMigratePerChatSubagents = defaults.bool(forKey: Key.didMigratePerChatSubagentsV1)
        let legacyHydraDisabled = !didMigratePerChatSubagents && (defaults.object(forKey: Key.legacyHydraEnabled) as? Bool) == false
        let legacyChimeraEnabled = defaults.bool(forKey: Key.legacyAlphaChimeraEnabled)
        if legacyHydraDisabled {
            lastHydraPairID = nil
            defaults.removeObject(forKey: Key.lastHydraPair)
        } else {
            lastHydraPairID = defaults.string(forKey: Key.lastHydraPair).flatMap(UUID.init(uuidString:))
        }
        let pinned = Self.uniquePins(
            Self.load([ModelPin].self, forKey: Key.modelList) ?? [],
            sections: Self.load([ModelSection].self, forKey: Key.modelSections) ?? []
        )
        modelList = pinned.0
        modelSections = pinned.1
        modelPreferences = Self.movingRetiredPreferences(Self.load([String: ModelPreference].self, forKey: Key.modelPreferences) ?? [:])
        collapsedModelSections = Set((defaults.stringArray(forKey: Key.collapsedModelSections) ?? []).compactMap(UUID.init(uuidString:)))
        lastNewChatModel = Self.load(ModelPin.self, forKey: Key.lastNewChatModel)
        if legacyHydraDisabled {
            lastNewChatPair = nil
            defaults.removeObject(forKey: Key.lastNewChatPair)
        } else {
            lastNewChatPair = Self.load(HydraPair.self, forKey: Key.lastNewChatPair)
        }
        dismissedModelGroupsTip = defaults.bool(forKey: Key.dismissedModelGroupsTip)
        hidesOutdatedModels = defaults.object(forKey: Key.hidesOutdatedModels) as? Bool ?? true
        if legacyHydraDisabled {
            hydraDefaultEnabled = false
            defaults.set(false, forKey: Key.hydraDefaultEnabled)
            chimeraDefaultEnabled = false
            defaults.set(false, forKey: Key.chimeraDefaultEnabled)
        } else {
            hydraDefaultEnabled = defaults.object(forKey: Key.hydraDefaultEnabled) as? Bool ?? true
            chimeraDefaultEnabled = defaults.object(forKey: Key.chimeraDefaultEnabled) as? Bool
        }
        if !didMigratePerChatSubagents {
            pendingPerChatSubagentsMigration = (
                disableExistingHydra: legacyHydraDisabled,
                leaveChimeraEverywhere: !legacyChimeraEnabled
            )
        }
        hasSeenHydraIntro = defaults.object(forKey: Key.hasSeenHydraIntro) as? Bool ?? false
        if let stored = defaults.array(forKey: Key.panelSize) as? [Double], stored.count == 2 {
            panelSize = CGSize(width: stored[0], height: stored[1])
        }
        hydraTilt = defaults.string(forKey: Key.hydraTilt).flatMap(HydraTilt.init(rawValue:)) ?? .active
        hydraIsolateHeads = defaults.object(forKey: Key.hydraIsolateHeads) as? Bool ?? true
        if let storedTierRaw = defaults.string(forKey: Key.hydraConcurrencyTier),
           let storedTier = HydraConcurrencyTier(rawValue: storedTierRaw) {
            hydraConcurrencyTier = storedTier
            if !CaptureRun.isControlReplay {
                defaults.removeObject(forKey: Key.hydraMaxHeads)
            }
        } else if let legacyMax = defaults.object(forKey: Key.hydraMaxHeads) as? Int {
            let migrated = HydraConcurrencyTier.fromLegacyMaxHeads(legacyMax)
            hydraConcurrencyTier = migrated
            defaults.set(migrated.rawValue, forKey: Key.hydraConcurrencyTier)
            if !CaptureRun.isControlReplay {
                defaults.removeObject(forKey: Key.hydraMaxHeads)
            }
        } else {
            hydraConcurrencyTier = .unlimited
        }
        if !CaptureRun.isIsolated {
            defaults.removeObject(forKey: Key.legacyHydraAutoMerge)
            defaults.removeObject(forKey: "hydraArchivesCodexHeads")
        }
        hydraReviewEnabled = defaults.object(forKey: Key.hydraReviewEnabled) as? Bool ?? true
        if let choice = Self.load(HydraReviewChoice.self, forKey: Key.hydraReviewFirst),
           HydraReviewChoice.providers.contains(choice.provider) {
            hydraReviewFirst = choice
        } else {
            hydraReviewFirst = .defaultFirst
        }
        if let choice = Self.load(HydraReviewChoice.self, forKey: Key.hydraReviewSecond),
           HydraReviewChoice.providers.contains(choice.provider) {
            hydraReviewSecond = choice
        } else {
            hydraReviewSecond = .defaultSecond
        }
        hydraShowsHeadDetails = defaults.object(forKey: Key.hydraShowsHeadDetails) as? Bool ?? false
        hydraAutoOpensPanels = true
        hydraTempersHeadEffort = defaults.object(forKey: Key.hydraTempersHeadEffort) as? Bool ?? true
        var loadedPresets = Self.load([Lenient<ChimeraPreset>].self, forKey: Key.chimeraPresets)?.compactMap(\.value) ?? []
        let storedCatalogVersion = defaults.integer(forKey: Key.chimeraCatalogVersion)
        let needsCatalogMigration = storedCatalogVersion < Self.currentChimeraCatalogVersion
            || defaults.object(forKey: Key.chimeraPresets) == nil
        if needsCatalogMigration {
            let presentBuiltins = Set(loadedPresets.compactMap(\.builtin))
            let missingCore = ChimeraBuiltin.defaultCoreCases.filter { !presentBuiltins.contains($0) }
            if !missingCore.isEmpty {
                loadedPresets.append(contentsOf: missingCore.map(ChimeraPreset.init(builtin:)))
            }
            loadedPresets = ChimeraPreset.ordered(loadedPresets)
            if let data = try? JSONEncoder().encode(loadedPresets) {
                defaults.set(data, forKey: Key.chimeraPresets)
            }
            defaults.set(Self.currentChimeraCatalogVersion, forKey: Key.chimeraCatalogVersion)
        } else {
            loadedPresets = ChimeraPreset.ordered(loadedPresets)
        }
        chimeraPresets = loadedPresets
        let rawPinnedColumns: [ChimeraPick?] = {
            guard let data = defaults.data(forKey: Key.chimeraPinnedColumns),
                  let decoded = try? JSONDecoder().decode([Lenient<ChimeraPick>?].self, from: data) else {
                return []
            }
            return decoded.map { $0?.value }
        }()
        chimeraPinnedColumns = Self.normalizedChimeraPinnedColumns(rawPinnedColumns)
        let rawRoleOtherPicks: [UUID: ChimeraPick] = {
            guard let data = defaults.data(forKey: Key.chimeraRoleOtherPicks),
                  let decoded = try? JSONDecoder().decode([String: Lenient<ChimeraPick>].self, from: data) else {
                return [:]
            }
            var picks: [UUID: ChimeraPick] = [:]
            for (rawID, entry) in decoded {
                guard let id = UUID(uuidString: rawID),
                      let pick = entry.value else { continue }
                picks[id] = ChimeraPick(
                    provider: pick.provider,
                    model: pick.model?.trimmed.nilIfEmpty,
                    effort: pick.effort?.trimmed.nilIfEmpty
                )
            }
            return picks
        }()
        chimeraRoleOtherPicks = rawRoleOtherPicks
        let rawRoleUsesOtherSlot: Set<UUID> = {
            guard let data = defaults.data(forKey: Key.chimeraRoleUsesOtherSlot),
                  let decoded = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            return Set(decoded.compactMap(UUID.init(uuidString:)))
        }()
        chimeraRoleUsesOtherSlot = rawRoleUsesOtherSlot
        hydraPairs = Self.load([Lenient<HydraPair>].self, forKey: Key.hydraPairs)?.compactMap(\.value) ?? []
        TypeScale.shared.ui = uiFontSize
        TypeScale.shared.content = contentFontSize
        TypeScale.shared.code = codeFontSize
        if !CaptureRun.isEnabled {
            explicitGitHubSignInObserver = NotificationCenter.default.addObserver(
                forName: GitHubConnection.explicitStoredSignInNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.enableConnectionsExtensionFromLegacySignInIfUnedited()
                }
            }
        }
    }

    isolated deinit {
        if let explicitGitHubSignInObserver {
            NotificationCenter.default.removeObserver(explicitGitHubSignInObserver)
        }
    }

    /// A stored size outside its range is written back clamped. A missing key stays missing
    /// and comes back as the default size.
    private static func clampedFontSize(_ defaults: UserDefaults, key: String, stock: Int, range: ClosedRange<Int>) -> Int {
        let raw = defaults.object(forKey: key) as? Int ?? stock
        let clamped = TypeScale.clamp(raw, to: range)
        if clamped != raw { defaults.set(clamped, forKey: key) }
        return clamped
    }

    // MARK: - Hydra pairs

    func addHydraPair(_ pair: HydraPair) {
        hydraPairs.append(pair)
    }

    func updateHydraPair(_ id: UUID, _ change: (inout HydraPair) -> Void) {
        guard let index = hydraPairs.firstIndex(where: { $0.id == id }) else { return }
        var pair = hydraPairs[index]
        change(&pair)
        guard pair != hydraPairs[index] else { return }
        hydraPairs[index] = pair
    }

    func removeHydraPair(_ id: UUID) {
        hydraPairs.removeAll { $0.id == id }
        if newThreadDefault?.pairID == id { newThreadDefault = nil }
        if lastNewChatPair?.id == id { lastNewChatPair = nil }
    }

    /// Moves a pair to sit right before or after another; returns whether the list changed.
    /// A missing id, or a pair moved onto itself, leaves the list and every pair as they are.
    @discardableResult
    func moveHydraPair(_ id: UUID, to neighbourID: UUID, placeAfter: Bool) -> Bool {
        guard id != neighbourID,
              let from = hydraPairs.firstIndex(where: { $0.id == id }),
              let to = hydraPairs.firstIndex(where: { $0.id == neighbourID }) else { return false }
        var dest = to + (placeAfter ? 1 : 0)
        if from < dest { dest -= 1 }
        guard from != dest else { return false }
        var reordered = hydraPairs
        let moved = reordered.remove(at: from)
        reordered.insert(moved, at: dest)
        hydraPairs = reordered
        return true
    }

    func addLibraryChimeraRole(_ builtin: ChimeraBuiltin, pick: ChimeraPick? = nil) {
        guard !chimeraPresets.contains(where: { $0.builtin == builtin }) else { return }
        var updated = chimeraPresets
        updated.append(ChimeraPreset(specialty: "", pick: pick, builtin: builtin, enabled: true))
        chimeraPresets = ChimeraPreset.ordered(updated)
    }

    func removeChimeraPreset(_ id: UUID) {
        chimeraPresets.removeAll { $0.id == id }
        chimeraRoleOtherPicks.removeValue(forKey: id)
        chimeraRoleUsesOtherSlot.remove(id)
    }

    func setChimeraRoleUsesOtherSlot(_ usesOther: Bool, for id: UUID) {
        if usesOther {
            if !chimeraRoleUsesOtherSlot.contains(id) {
                chimeraRoleUsesOtherSlot.insert(id)
            }
        } else if chimeraRoleUsesOtherSlot.contains(id) {
            chimeraRoleUsesOtherSlot.remove(id)
        }
    }

    func setChimeraRoleOtherPick(_ pick: ChimeraPick?, for id: UUID) {
        guard let pick else {
            chimeraRoleOtherPicks.removeValue(forKey: id)
            return
        }
        let normalized = ChimeraPick(
            provider: pick.provider,
            model: pick.model?.trimmed.nilIfEmpty,
            effort: pick.effort?.trimmed.nilIfEmpty
        )
        if chimeraRoleOtherPicks[id] != normalized {
            chimeraRoleOtherPicks[id] = normalized
        }
    }

    @discardableResult
    func createCustomChimeraRole(name: String, specialty: String, pick: ChimeraPick? = nil) -> ChimeraPreset? {
        let trimmedName = name.trimmed
        let trimmedSpecialty = specialty.trimmed
        guard !trimmedName.isEmpty, !trimmedSpecialty.isEmpty else { return nil }
        let preset = ChimeraPreset(
            name: trimmedName,
            specialty: trimmedSpecialty,
            pick: pick,
            builtin: nil,
            enabled: true
        )
        chimeraPresets.append(preset)
        return preset
    }

    private static func normalizedChimeraPinnedColumns(_ slots: [ChimeraPick?]) -> [ChimeraPick?] {
        guard !slots.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [ChimeraPick?] = []
        for slot in slots.prefix(3) {
            guard let pick = slot else {
                result.append(nil)
                continue
            }
            let normalizedModel = pick.model?.trimmed.nilIfEmpty
            let normalizedEffort = pick.effort?.trimmed.nilIfEmpty
            let key = "\(pick.provider.rawValue)/\(normalizedModel ?? "")/\(normalizedEffort ?? "")"
            guard seen.insert(key).inserted else {
                result.append(nil)
                continue
            }
            result.append(ChimeraPick(provider: pick.provider, model: normalizedModel, effort: normalizedEffort))
        }
        while result.count < 3 {
            result.append(nil)
        }
        return result
    }

    func hydraPair(_ id: UUID?) -> HydraPair? {
        guard let id else { return nil }
        return hydraPairs.first { $0.id == id }
    }

    /// The pair a chat leads with: the one for its provider whose lead model is the chat's,
    /// else one for any model on the provider, else the provider's first pair.
    func hydraPair(for provider: ProviderKind, model: String?) -> HydraPair? {
        let candidates = hydraPairs.filter { $0.provider == provider }
        if let model, let exact = candidates.first(where: { $0.orchestratorModel == model }) { return exact }
        if let any = candidates.first(where: { $0.orchestratorModel == nil }) { return any }
        return candidates.first
    }

    // MARK: - Model picker

    func addToModelList(_ pin: ModelPin) {
        guard !modelList.contains(pin), modelList.count < Self.modelListLimit else { return }
        modelList.append(pin)
    }

    /// Adds `pin` at the end of the group `sectionID` (nil: the ungrouped models at the top).
    func addToModelList(_ pin: ModelPin, toSection sectionID: UUID?) {
        guard !modelList.contains(pin), modelList.count < Self.modelListLimit else { return }
        modelList.append(pin)
        moveModel(pin, toSection: sectionID)
    }

    func removeFromModelList(_ pin: ModelPin) {
        setModelListItems(modelListItems.filter { $0 != .pin(pin) })
        if lastNewChatModel == pin { lastNewChatModel = nil }
    }

    /// Moves `pin` to sit right before or after `target`; returns whether the list changed.
    @discardableResult
    func moveModel(_ pin: ModelPin, to target: ModelPin, placeAfter: Bool) -> Bool {
        moveModelListItem(.pin(pin), to: .pin(target), placeAfter: placeAfter)
    }

    /// Pins of a retired provider read back as its successor's (`ProviderKind.init(storedValue:)`),
    /// so a model pinned under both would show twice: the first stays, and each heading keeps
    /// its place among the pins that remain.
    static func uniquePins(_ pins: [ModelPin], sections: [ModelSection]) -> ([ModelPin], [ModelSection]) {
        var seen = Set<String>()
        var kept: [ModelPin] = []
        var keptBefore: [Int] = []
        for pin in pins {
            keptBefore.append(kept.count)
            if seen.insert(pin.id).inserted { kept.append(pin) }
        }
        guard kept.count != pins.count else { return (pins, sections) }
        let moved = sections.map { section -> ModelSection in
            var section = section
            section.position = section.position < keptBefore.count ? keptBefore[max(0, section.position)] : kept.count
            return section
        }
        return (kept, moved)
    }

    /// A stored pin's provider as written, a retired raw value included.
    private struct StoredPin: Decodable {
        var provider: String
    }

    /// Effort and Fast saved for a retired provider's pin move to the pin it became, unless that
    /// one has its own; keys are `ModelPin.id`, which carries the raw value.
    static func movingRetiredPreferences(_ preferences: [String: ModelPreference]) -> [String: ModelPreference] {
        var moved = preferences
        for (key, preference) in preferences {
            guard let slash = key.firstIndex(of: "/") else { continue }
            let rawProvider = String(key[..<slash])
            guard let successor = ProviderKind.retiredRawValues[rawProvider] else { continue }
            moved[key] = nil
            let target: String
            if successor == "tivanoCode" {
                let modelPart = String(key[key.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !modelPart.isEmpty else { continue }
                let prefixed = modelPart.hasPrefix("\(rawProvider)/") ? modelPart : "\(rawProvider)/\(modelPart)"
                target = "\(successor)/\(prefixed)"
            } else {
                target = successor + key[slash...]
            }
            if moved[target] == nil, preferences[target] == nil { moved[target] = preference }
        }
        return moved
    }

    /// The pins and headings in the order Settings shows them.
    var modelListItems: [ModelListItem] {
        var items: [ModelListItem] = []
        let sections = modelSections.enumerated().sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }.map(\.element)
        var next = sections.makeIterator()
        var pending = next.next()
        for (index, pin) in modelList.enumerated() {
            while let section = pending, section.position <= index {
                items.append(.section(section))
                pending = next.next()
            }
            items.append(.pin(pin))
        }
        while let section = pending {
            items.append(.section(section))
            pending = next.next()
        }
        return items
    }

    /// Splits `items` back into `modelList` and the headings' positions.
    private func setModelListItems(_ items: [ModelListItem]) {
        var pins: [ModelPin] = []
        var sections: [ModelSection] = []
        for item in items {
            switch item {
            case .pin(let pin): pins.append(pin)
            case .section(var section):
                section.position = pins.count
                sections.append(section)
            }
        }
        if pins != modelList { modelList = pins }
        if sections != modelSections { modelSections = sections }
    }

    /// Moves a pin or a heading to sit right before or after another row; returns whether the list changed.
    @discardableResult
    func moveModelListItem(_ item: ModelListItem, to target: ModelListItem, placeAfter: Bool) -> Bool {
        var items = modelListItems
        guard item.id != target.id,
              let from = items.firstIndex(where: { $0.id == item.id }),
              let to = items.firstIndex(where: { $0.id == target.id }) else { return false }
        var dest = to + (placeAfter ? 1 : 0)
        if from < dest { dest -= 1 }
        guard from != dest else { return false }
        let moved = items.remove(at: from)
        items.insert(moved, at: dest)
        setModelListItems(items)
        return true
    }

    /// Moves `pin` into the group `sectionID` (nil: the ungrouped models at the top), right
    /// before `before` when that model is in the group, else at the group's end.
    func moveModel(_ pin: ModelPin, toSection sectionID: UUID?, before: ModelPin? = nil) {
        var items = modelListItems.filter { $0 != .pin(pin) }
        let start = sectionID.flatMap { id in items.firstIndex { if case .section(let s) = $0 { s.id == id } else { false } } }
        if sectionID != nil, start == nil { return }
        let afterStart = start.map { $0 + 1 } ?? 0
        let end = items[afterStart...].firstIndex { if case .section = $0 { true } else { false } } ?? items.count
        let slot = before.flatMap { target in items[afterStart..<end].firstIndex(of: .pin(target)) } ?? end
        items.insert(.pin(pin), at: slot)
        setModelListItems(items)
    }

    /// Moves the group `id`, with its models, one group up (`offset` -1) or down (+1).
    /// The ungrouped models always stay on top.
    func moveModelSection(_ id: UUID, by offset: Int) {
        let items = modelListItems
        var head: [ModelListItem] = []
        var blocks: [[ModelListItem]] = []
        for item in items {
            if case .section = item { blocks.append([item]) } else if blocks.isEmpty { head.append(item) } else { blocks[blocks.count - 1].append(item) }
        }
        guard let from = blocks.firstIndex(where: { $0.first?.id == "section/\(id.uuidString)" }),
              blocks.indices.contains(from + offset) else { return }
        blocks.swapAt(from, from + offset)
        setModelListItems(head + blocks.flatMap { $0 })
    }

    /// Adds a heading at the end of the list, where the next models added fall under it.
    @discardableResult
    func addModelSection(named name: String) -> UUID {
        let section = ModelSection(name: name, position: modelList.count)
        modelSections.append(section)
        return section.id
    }

    func renameModelSection(_ id: UUID, to name: String) {
        guard let index = modelSections.firstIndex(where: { $0.id == id }) else { return }
        modelSections[index].name = name
    }

    /// Takes the heading away; its models join the heading above, or the top of the list.
    func removeModelSection(_ id: UUID) {
        modelSections.removeAll { $0.id == id }
        collapsedModelSections.remove(id)
    }

    func isModelSectionCollapsed(_ id: UUID) -> Bool {
        collapsedModelSections.contains(id)
    }

    func toggleModelSectionCollapsed(_ id: UUID) {
        if collapsedModelSections.remove(id) == nil { collapsedModelSections.insert(id) }
    }

    func noteNewChatChoice(_ choice: NewChatChoice) {
        switch choice {
        case .model(let pin): if lastNewChatModel != pin { lastNewChatModel = pin }
        case .pair(let pair): if lastNewChatPair != pair { lastNewChatPair = pair }
        }
    }

    func preference(for provider: ProviderKind, model: String?) -> ModelPreference {
        guard let model else { return ModelPreference() }
        return modelPreferences[ModelPin(provider: provider, modelID: model).id] ?? ModelPreference()
    }

    func setPreference(_ preference: ModelPreference, for provider: ProviderKind, model: String) {
        let key = ModelPin(provider: provider, modelID: model).id
        modelPreferences[key] = preference == ModelPreference() ? nil : preference
    }

    func adoptModelFamilies(_ families: [ModelOption], for provider: ProviderKind) {
        if provider == .dsh {
            adoptDshModels(families)
            return
        }
        var owners: [String: (family: ModelOption, variant: ModelVariant)] = [:]
        for family in families {
            for variant in family.variants where variant.id != family.id { owners[variant.id] = (family, variant) }
        }
        guard !owners.isEmpty else { return }
        var list: [ModelListItem] = []
        var preferences = modelPreferences
        for item in modelListItems {
            guard case .pin(let pin) = item else {
                list.append(item)
                continue
            }
            guard pin.provider == provider, let owner = owners[pin.modelID] else {
                if !list.contains(item) { list.append(item) }
                continue
            }
            let adopted = ModelPin(provider: provider, modelID: owner.family.id)
            if !list.contains(.pin(adopted)) { list.append(.pin(adopted)) }
            // The variant's own effort and speed become the row's preference, unless the
            // row already has one; a preference set on the variant wins over its name.
            let old = preferences.removeValue(forKey: pin.id)
            if preferences[adopted.id] == nil {
                var preference = old ?? ModelPreference()
                if preference.effort == nil { preference.effort = owner.variant.effort }
                preference.fastMode = preference.fastMode || owner.variant.isFast
                preferences[adopted.id] = preference == ModelPreference() ? nil : preference
            }
        }
        setModelListItems(list)
        if preferences != modelPreferences { modelPreferences = preferences }
        if let last = lastModels[provider.rawValue], let owner = owners[last] {
            lastModels[provider.rawValue] = owner.family.id
            if lastEfforts[provider.rawValue] == nil { lastEfforts[provider.rawValue] = owner.variant.effort }
        }
        if let selection = newThreadDefault?.modelSelection,
           selection.provider == provider,
           let owner = owners[selection.modelID] {
            let adopted = NewThreadModelSelection(
                provider: selection.provider,
                modelID: owner.family.id,
                effort: selection.effort ?? owner.variant.effort
            )
            newThreadDefault = newThreadDefault?.isAdaptive == true ? .adaptive(adopted) : .model(adopted)
        }
    }

    private func adoptDshModels(_ models: [ModelOption]) {
        func resolved(_ pin: ModelPin) -> ModelPin {
            guard pin.provider == .dsh else { return pin }
            return ModelPin(provider: .dsh, modelID: DshCLI.resolvedModelID(pin.modelID, in: models))
        }
        var items: [ModelListItem] = []
        for item in modelListItems {
            let adopted: ModelListItem = if case .pin(let pin) = item { .pin(resolved(pin)) } else { item }
            if !items.contains(adopted) { items.append(adopted) }
        }
        setModelListItems(items)
        var preferences = modelPreferences
        for (key, preference) in modelPreferences where key.hasPrefix("dsh/") {
            let pin = ModelPin(provider: .dsh, modelID: String(key.dropFirst("dsh/".count)))
            let adopted = resolved(pin)
            guard adopted != pin else { continue }
            preferences.removeValue(forKey: key)
            if preferences[adopted.id] == nil { preferences[adopted.id] = preference }
        }
        if preferences != modelPreferences { modelPreferences = preferences }
        if let last = lastModels[ProviderKind.dsh.rawValue] {
            let adopted = DshCLI.resolvedModelID(last, in: models)
            if adopted != last { lastModels[ProviderKind.dsh.rawValue] = adopted }
        }
        if let pin = lastNewChatModel, resolved(pin) != pin { lastNewChatModel = resolved(pin) }
        if let selection = newThreadDefault?.modelSelection, selection.provider == .dsh {
            let adopted = DshCLI.resolvedModelID(selection.modelID, in: models)
            if adopted != selection.modelID {
                let updated = NewThreadModelSelection(
                    provider: selection.provider,
                    modelID: adopted,
                    effort: selection.effort
                )
                newThreadDefault = newThreadDefault?.isAdaptive == true ? .adaptive(updated) : .model(updated)
            }
        }
        func resolvedPair(_ pair: HydraPair) -> HydraPair {
            var pair = pair
            if pair.provider == .dsh, let model = pair.orchestratorModel {
                pair.orchestratorModel = DshCLI.resolvedModelID(model, in: models)
            }
            if pair.headsProvider == .dsh, let model = pair.workerModel {
                pair.workerModel = DshCLI.resolvedModelID(model, in: models)
            }
            return pair
        }
        let pairs = hydraPairs.map(resolvedPair)
        if pairs != hydraPairs { hydraPairs = pairs }
        if let pair = lastNewChatPair, resolvedPair(pair) != pair { lastNewChatPair = resolvedPair(pair) }
    }

    private func store<Value: Encodable>(_ value: Value, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static let decoder = JSONDecoder()

    private static func load<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        guard let data = (CaptureRun.defaults ?? .standard).data(forKey: key) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    func binaryPath(for provider: ProviderKind) -> String {
        binaryPaths[provider.rawValue] ?? ""
    }

    func setBinaryPath(_ path: String, for provider: ProviderKind) {
        guard CaptureRun.isControlReplay || CaptureRun.isEnabled else { return }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        binaryPaths[provider.rawValue] = trimmed.isEmpty ? nil : trimmed
    }

    func isEnabled(_ provider: ProviderKind) -> Bool {
        !disabledProviders.contains(provider.rawValue)
    }

    func setEnabled(_ enabled: Bool, for provider: ProviderKind) {
        disabledProviders.removeAll { $0 == provider.rawValue }
        if !enabled { disabledProviders.append(provider.rawValue) }
    }

    func monitorsUpdates(_ provider: ProviderKind) -> Bool {
        !CaptureRun.isEnabled
    }

    func lastModel(for provider: ProviderKind) -> String? {
        lastModels[provider.rawValue]
    }

    func lastEffort(for provider: ProviderKind) -> String? {
        lastEfforts[provider.rawValue]
    }

    func remember(model: String?, effort: String?, for provider: ProviderKind) {
        lastModels[provider.rawValue] = model
        lastEfforts[provider.rawValue] = effort
    }

    /// The API key Tivano sends to a provider with a single API key: Command Code's Studio key,
    /// DeepSeek's key for DeepSeek Harness (`.dsh`), or Z.ai's key for ZCode (`.zcode`).
    /// Tivano Code resolves per-endpoint credentials via `byokAPIKey(for:)`.
    func apiKey(for provider: ProviderKind) -> String {
        switch provider {
        case .commandcode: commandcodeAPIKey
        case .dsh: deepSeekAPIKey
        case .zcode: zaiAPIKey
        default: ""
        }
    }

    func apiKeySource(for provider: ProviderKind) -> APIKeySource {
        if !apiKeyInput(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .settings
        }
        if provider.acceptsAPIKey, let name = provider.apiKeyEnvVar,
           !(LoginEnvironment.current[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .environment(name)
        }
        return .none
    }

    func hasAPIKey(for provider: ProviderKind) -> Bool {
        !apiKey(for: provider).isEmpty
    }

    /// Settings-bound value for the Providers page, per single-key provider.
    func apiKeyInput(for provider: ProviderKind) -> String {
        readKeychainIfNeeded()
        return switch provider {
        case .commandcode: commandcodeAPIKeyInput
        default: ""
        }
    }

    func setAPIKeyInput(_ value: String, for provider: ProviderKind) {
        readKeychainIfNeeded()
        switch provider {
        case .commandcode: commandcodeAPIKeyInput = value
        default: break
        }
    }
}

/// The registry's view of the settings; the methods are the ones above.
extension AppSettings: ProviderSettings {}
