import Foundation
import Observation

struct ProviderStatus: Equatable, Sendable {
    enum Auth: Equatable, Sendable {
        case unknown
        case signedIn(String?)
        case signedOut
    }

    var executable: URL?
    var version: String?
    var auth: Auth = .unknown
    var authMessage: String?
    var isChecking = false
    var catalogError: String?
    /// Tivano Code has no CLI; it is installed once at least one enabled BYOK endpoint is usable.
    var apiKeyConfigured = false
    /// True when every usable BYOK endpoint failed credential validation.
    var keyRejected = false

    var isInstalled: Bool { executable != nil || apiKeyConfigured }
    var isSignedIn: Bool { if case .signedIn = auth { return true }; return false }

    var summary: String {
        guard isInstalled else { return AppText.localized("Not installed") }
        if let authMessage { return authMessage }
        switch auth {
        case .signedIn(let account): return account.map { String(format: AppText.localized("Signed in as %@"), $0) } ?? AppText.localized("Signed in")
        case .signedOut: return authMessage ?? AppText.localized("Not signed in")
        case .unknown: return version.map { String(format: AppText.localized("Installed · %@"), $0) } ?? AppText.localized("Installed")
        }
    }
}

/// Finds provider CLIs, checks their sign-in state and caches their model catalogs.
@MainActor
@Observable
final class ProviderRegistry {
    @ObservationIgnored lazy var accounts: ProviderAccounts = {
        let manager = ProviderAccounts(registry: self)
        manager.onAuthenticationExpired = { [weak self] provider, message in
            self?.markAuthenticationExpired(for: provider, message: message)
        }
        return manager
    }()
    private(set) var statuses: [ProviderKind: ProviderStatus] = [:]
    private var checkedProviders: Set<ProviderKind> = []
    private(set) var catalogs: [ProviderKind: [ModelOption]] = [:] {
        didSet {
            for provider in sortedModelCache.keys where oldValue[provider] != catalogs[provider] {
                sortedModelCache[provider] = nil
            }
        }
    }
    @ObservationIgnored private var sortedModelCache: [ProviderKind: [ModelOption]] = [:]
    private(set) var commands: [String: [SlashCommand]] = [:]
    private(set) var commandErrors: [String: String] = [:]
    private(set) var recentCommands: [String: [String]] = [:]
    @ObservationIgnored private var commandLoads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var commandsFetchedAt: [String: Date] = [:]
    /// How long a provider's command list is served without asking again. Listing means
    /// launching the CLI once per (provider, directory), and the list only changes when
    /// the user edits their commands or skills, so a thread switch every minute should
    /// not cost a process launch every minute.
    private static let commandFreshness: TimeInterval = 600
    private(set) var loadingCatalogs: Set<ProviderKind> = []
    @ObservationIgnored private var deepSeekKeyFingerprint: Int?
    @ObservationIgnored private var deepSeekKeyRefresh: Task<Void, Never>?
    @ObservationIgnored private var dshCatalogTask: Task<[ModelOption]?, Never>?
    @ObservationIgnored private var dshCatalogGeneration = UUID()
    /// The dsh configuration the last automatic reload tried, so a failing probe is not
    /// re-spawned every time a view asks.
    @ObservationIgnored private var dshProbedConfiguration: String?
    /// The dsh configuration the stored catalog was listed under.
    @ObservationIgnored private let dshCatalogConfigurationKey = "dshCatalogConfiguration"
    @ObservationIgnored private(set) var dshAuthenticationRevision = UUID()

    /// Visible to `ProviderRegistry+CLIUpdates`. The registry still does not see the rest of the app.
    @ObservationIgnored let settings: any ProviderSettings
    @ObservationIgnored private let cacheKey = "providerModelCatalogs"
    // When the provider last delivered a list, persisted under `catalogDatesKey`.
    @ObservationIgnored private let catalogDatesKey = "providerModelCatalogDates"
    @ObservationIgnored var catalogFetchedAt: [ProviderKind: Date] = [:]
    @ObservationIgnored private var catalogPersistTask: Task<Void, Never>?
    @ObservationIgnored private var catalogsVersion: UInt64 = 0
    @ObservationIgnored private var catalogsPersistedVersion: UInt64 = 0
    @ObservationIgnored private var catalogDatesVersion: UInt64 = 0
    @ObservationIgnored private var catalogDatesPersistedVersion: UInt64 = 0
    @ObservationIgnored private var catalogPersistWriteEpoch: UInt64 = 0

    /// Installed and latest CLI versions, and whether an update is waiting or running.
    /// A nil `latest` is an unknown feed, not confirmation that the install is current.
    var cliUpdates: [ProviderKind: CLIUpdateStatus] = [:]

    /// Whether that provider has a running turn. AppModel installs this from its runtimes.
    /// Shared installs consult it for every provider on the same binary.
    @ObservationIgnored var isProviderBusy: @MainActor (ProviderKind) -> Bool = { _ in false }

    /// Ownership probes and release feeds. Replacing this does not install anything.
    @ObservationIgnored var cliProbe: CLIProbe = .live

    /// `--version` and the install command. A fake run replaces these and leaves `cliProbe` for feeds.
    @ObservationIgnored var cliCommandRunner: CLICommandRunner = .live

    /// When set, used instead of `refresh(_:)`. False means the version was not confirmed.
    @ObservationIgnored var cliProviderReloader: (@MainActor (ProviderKind) async -> Bool)?

    /// When set, used instead of `loadCatalog(_:force:)`. False means the catalog was not reloaded.
    @ObservationIgnored var cliCatalogReloader: (@MainActor (ProviderKind) async -> Bool)?

    @ObservationIgnored var cliCheckTasks: [ProviderKind: CLITrackedTask<Void>] = [:]
    @ObservationIgnored var cliCheckGeneration: [ProviderKind: UUID] = [:]
    @ObservationIgnored var cliUpdateTasks: [String: CLITrackedTask<Bool>] = [:]
    @ObservationIgnored var cliUpdateRequesters: [String: ProviderKind] = [:]
    @ObservationIgnored var cliRefreshPending: [String: String] = [:]
    @ObservationIgnored var cliCheckCache: [ProviderKind: CLICheckCache] = [:]
    @ObservationIgnored var cliVersionCache: [ProviderKind: CLIVersionCache] = [:]
    @ObservationIgnored var cliCheckLoop: Task<Void, Never>?
    /// Shared by every single check and every batch. `cliCheckConcurrency` is this cap.
    @ObservationIgnored var cliCheckPermits = ProviderRegistry.cliCheckConcurrency
    @ObservationIgnored var cliCheckWaiters: [CheckedContinuation<Void, Never>] = []
    /// Bumped when an update starts waiting or running, so a check already in flight cannot publish over it.
    @ObservationIgnored var cliStatusEpoch: [ProviderKind: UInt] = [:]

    /// A list read within this window is served as it is; an older one, or one cached by an
    /// earlier build that stored no date, is read again on the next ask, so a model the
    /// account gained on a new plan appears without hunting for the Refresh button.
    private static let catalogFreshness: TimeInterval = 6 * 3600
    private(set) var planLimits: [ProviderKind: PlanLimits] = [:]
    private(set) var loadingLimits: Set<ProviderKind> = []
    /// The banked reset being spent right now: its credit id, or "codex" for one the app-server listed only by count.
    private(set) var redeemingReset: String?
    @ObservationIgnored private var limitsFetchedAt: [ProviderKind: Date] = [:]
    @ObservationIgnored private var limitReadGenerations: [ProviderKind: UUID] = [:]
    @ObservationIgnored private var limitReadTasks: [ProviderKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var zaiLimitReadGeneration: UUID?
    /// A read already in flight when a turn spent from the account: its result shows but is not fresh.
    @ObservationIgnored private var zaiLimitReadStaleGeneration: UUID?
    @ObservationIgnored private var zaiLimitReadTask: Task<Void, Never>?
    @ObservationIgnored private var zaiLimitReadKey: String?
    @ObservationIgnored private var zaiLimitsFetchedAt: Date?
    @ObservationIgnored private var zaiLastForcedAt: Date?

    /// Pay-as-you-go balances (DeepSeek's credit), shown where subscriptions show their windows.
    private(set) var credits: [ProviderKind: ProviderCredits] = [:]
    private(set) var loadingCredits: Set<ProviderKind> = []
    @ObservationIgnored private var creditsFetchedAt: [ProviderKind: Date] = [:]
    @ObservationIgnored private var deepSeekCreditReadGeneration: UUID?
    @ObservationIgnored private var deepSeekCreditReadStaleGeneration: UUID?
    @ObservationIgnored private var deepSeekCreditReadTask: Task<Void, Never>?
    @ObservationIgnored private var deepSeekCreditReadKey: String?
    @ObservationIgnored private var deepSeekCreditsFetchedAt: Date?
    @ObservationIgnored private var deepSeekLastForcedAt: Date?
    @ObservationIgnored private var activeRefreshCycleStart: Date?
    @ObservationIgnored private var accountConsumerSnapshot: AccountConsumerSnapshot?

    private struct AccountConsumerSnapshot: Equatable {
        var zai: [ProviderKind]
        var deepSeek: [ProviderKind]
    }

    private static let claudeEfforts = ["low", "medium", "high", "xhigh", "max"]
    private static let claudeSeed = [
        ModelOption(id: "default", name: "Default", detail: "Claude Code's recommended model", efforts: claudeEfforts, isDefault: true, fastTier: "fast"),
        ModelOption(id: "opus", name: "Opus", efforts: claudeEfforts, fastTier: "fast"),
        ModelOption(id: "claude-fable-5-2[1m]", name: "Fable 5.2", detail: "Fable 5.2 · Most capable for your hardest and longest-running tasks", efforts: claudeEfforts),
        // Kept because existing threads name this id.
        ModelOption(id: "claude-fable-5-1[1m]", name: "Fable 5.1", detail: "Fable 5.1 · Most capable for your hardest and longest-running tasks", efforts: claudeEfforts),
        ModelOption(id: "sonnet", name: "Sonnet", efforts: claudeEfforts),
        ModelOption(id: "haiku", name: "Haiku"),
    ]

    /// The seed with a live Claude list laid over it: a live row for a seed id lends its
    /// effort levels, description and fast tier; a row the seed lacks is appended; no seed
    /// row is ever dropped, since threads keep naming those ids.
    private static func mergedClaudeCatalog(_ live: [ModelOption]) -> [ModelOption] {
        var merged = claudeSeed
        for option in live {
            if let index = merged.firstIndex(where: { $0.id == option.id }) {
                var kept = merged[index]
                // The CLI's own name carries the version ("Opus 5.5"), and recipes pick the
                // newest family member by it: a seed row named just "Opus" lost to the
                // older "Opus 5" row. The Default row keeps its short name.
                if option.id != "default", !option.name.isEmpty, option.name != option.id { kept.name = option.name }
                if !option.efforts.isEmpty { kept.efforts = option.efforts }
                if let detail = option.detail, !detail.isEmpty { kept.detail = detail }
                if option.fastTier != nil { kept.fastTier = option.fastTier }
                if option.defaultEffort != nil { kept.defaultEffort = option.defaultEffort }
                merged[index] = kept
            } else {
                merged.append(option)
            }
        }
        return merged
    }

    /// An ACP session reports the effort scale of the model it runs on, not of every
    /// model it lists (Cursor and OpenCode send the current model's `thought_level`
    /// alone; the catalog probe walked the rest), so a live row without a scale keeps
    /// the scale, default and fast tier the catalog already holds for that id. Rows the
    /// live list dropped go; rows it added come in as they are.
    private static func mergedACPCatalog(_ live: [ModelOption], over cached: [ModelOption], provider: ProviderKind) -> [ModelOption] {
        guard !cached.isEmpty else { return live }
        let known = Dictionary(cached.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return live.map { option in
            let id = provider == .dsh ? DshCLI.resolvedModelID(option.id, in: cached) : option.id
            guard option.efforts.isEmpty, let kept = known[id] else { return option }
            var option = option
            option.efforts = kept.efforts
            if option.defaultEffort == nil { option.defaultEffort = kept.defaultEffort }
            if option.fastTier == nil { option.fastTier = kept.fastTier }
            return option
        }
    }

    /// A cached Claude list made only of an earlier seed's ids is that seed, persisted when another
    /// provider's live catalog arrived, not a list the CLI reported: a live list always names `opus[1m]`.
    /// Re-seeding it gives launches that cached an earlier seed the newest Fable row, while a
    /// live list stays as it is.
    private static func isStaleClaudeSeed(_ list: [ModelOption]) -> Bool {
        let earlierSeedIDs: Set<String> = ["default", "opus", "claude-fable-5-1[1m]", "sonnet", "haiku"]
        return list.isEmpty || list.allSatisfy { earlierSeedIDs.contains($0.id) }
    }

    // Seeds come from the same tables as the live parsers so names, details and efforts never drift.
    static let dshSeed = ["deepseek-flash", "deepseek-v4-pro"].map { model in
        let id = "[\"deepseek-account\",\"\(model)\"]"
        return ModelOption(id: id, name: DshCLI.displayName(forModelID: id), efforts: ["off", "low", "high", "max"], defaultEffort: "high", isDefault: model == "deepseek-flash")
    }

    /// From `agy models`: base models with their supported effort levels.
    /// Effort is adjusted via the effort slider, not separate duplicate rows.
    static let antigravitySeed: [ModelOption] = [
        ModelOption(id: "gemini-4-carbon", name: "Gemini 4 Carbon", efforts: ["low", "medium", "high"], defaultEffort: "high"),
        ModelOption(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
        ModelOption(id: "gemini-4-argon", name: "Gemini 4 Argon", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
        ModelOption(id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", efforts: ["low", "medium", "high"], defaultEffort: "high", isDefault: true),
        ModelOption(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6 (Thinking)", efforts: []),
        ModelOption(id: "claude-opus-4-6-thinking", name: "Claude Opus 4.6 (Thinking)", efforts: []),
        ModelOption(id: "gpt-oss-120b", name: "GPT-OSS 120B", efforts: ["medium"], defaultEffort: "medium"),
    ]

    /// Copilot's own choice of model, which the CLI accepts as `auto`. The live catalog lists
    /// the account's models behind it; a fresh install starts with just this row.
    static let copilotAuto = ModelOption(id: "auto", name: "Auto", detail: "Copilot picks the model for each request", isDefault: true)

    /// omp's starting catalog; its live model list replaces it.
    static let ompSeed = [ModelOption(id: "default", name: "Default", detail: "The model omp itself is set to", efforts: ["off", "minimal", "low", "medium", "high", "xhigh", "max"], defaultEffort: "medium", isDefault: true)]

    /// Pi's starting catalog; the live catalog from pi's RPC `get_available_models` replaces it.
    static let piSeed = [ModelOption(id: "default", name: "Default", detail: "The model pi itself is set to", efforts: ["off", "minimal", "low", "medium", "high", "xhigh", "max"], defaultEffort: "medium", isDefault: true)]

    /// Every provider tries its live catalog at most once per launch unless forced, success or not,
    /// so views that ask on appear never re-spawn a CLI or re-hit an API while scrolling.
    @ObservationIgnored private var attemptedCatalogs: Set<ProviderKind> = []
    @ObservationIgnored private var sharedCatalogProbeCycles: Set<ProviderKind> = []

    /// The full opencode ACP catalogue, probed once per launch.
    @ObservationIgnored private var openCodeCatalogTask: Task<[ModelOption]?, Never>?

    init(settings: any ProviderSettings) {
        self.settings = settings
        var initialCatalogs: [ProviderKind: [ModelOption]] = [:]
        recentCommands = (CaptureRun.defaults ?? .standard).dictionary(forKey: "recentSlashCommands") as? [String: [String]] ?? [:]
        if !CaptureRun.isIsolated,
           let data = UserDefaults.standard.data(forKey: cacheKey),
           let cached = try? JSONDecoder().decode([String: [ModelOption]].self, from: data) {
            for (key, list) in cached {
                guard let provider = ProviderKind(rawValue: key) else { continue }
                if provider == .dsh, list.contains(where: { $0.name == $0.id || $0.name.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") }) { continue }
                // A list cached before the scales were ordered may still run high to low
                // (Grok's did); the slider reads them low to high, so they are put right here.
                let ordered = list.map { option in
                    var option = option
                    option.efforts = ModelOption.orderedEfforts(option.efforts)
                    return option
                }
                // A list cached before variants were merged is merged on the way in.
                var restored = (provider.namesModelVariants || provider == .tivanoCode) ? ModelFamilies.collapsed(ordered) : ordered
                // A Pi list cached before account routes were merged keeps one row per route.
                if provider == .pi { restored = ModelFamilies.mergedRoutes(restored) }
                if provider == .tivanoCode { restored = BYOKCatalog.upgradedCachedCatalog(restored, endpoints: settings.byokEndpoints) }
                initialCatalogs[provider] = restored
            }
        }
        if !CaptureRun.isIsolated,
           let data = UserDefaults.standard.data(forKey: catalogDatesKey),
           let raw = try? JSONDecoder().decode([String: Double].self, from: data) {
            for (key, seconds) in raw {
                if let provider = ProviderKind(rawValue: key) { catalogFetchedAt[provider] = Date(timeIntervalSince1970: seconds) }
            }
        }
        if Self.isStaleClaudeSeed(initialCatalogs[.claude] ?? []) { initialCatalogs[.claude] = Self.claudeSeed }
        if initialCatalogs[.tivanoCode]?.isEmpty ?? true {
            let endpoints = settings.byokEndpoints
            let configured = BYOKCatalog.buildCatalog(endpoints: endpoints, keyResolver: { settings.byokAPIKey(for: $0) })
            if !configured.isEmpty {
                initialCatalogs[.tivanoCode] = ModelFamilies.collapsed(configured)
            } else {
                initialCatalogs[.tivanoCode] = ModelFamilies.collapsed(Self.tivanoCodeStaticCatalog(endpoints: endpoints))
            }
        }
        if initialCatalogs[.dsh]?.isEmpty ?? true {
            initialCatalogs[.dsh] = Self.dshSeed
            catalogFetchedAt[.dsh] = nil
        }
        if initialCatalogs[.antigravity]?.isEmpty ?? true || initialCatalogs[.antigravity]?.contains(where: { row in AntigravitySession.efforts.contains { row.id.hasSuffix("-\($0)") } }) == true {
            initialCatalogs[.antigravity] = Self.antigravitySeed
        }
        if initialCatalogs[.copilot]?.isEmpty ?? true { initialCatalogs[.copilot] = [Self.copilotAuto] }
        if initialCatalogs[.pi]?.isEmpty ?? true { initialCatalogs[.pi] = Self.piSeed }
        if initialCatalogs[.omp]?.isEmpty ?? true { initialCatalogs[.omp] = Self.ompSeed }
        if catalogs != initialCatalogs { catalogs = initialCatalogs }
        for provider in ProviderKind.allCases where provider.namesModelVariants || provider == .dsh || provider == .tivanoCode {
            if let list = catalogs[provider] { settings.adoptModelFamilies(list, for: provider) }
        }
        observeAccountUsageConsumers()
    }

    private static func tivanoCodeStaticCatalog(endpoints: [BYOKEndpoint]) -> [ModelOption] {
        let source = endpoints.isEmpty ? BYOKCatalog.defaultEndpoints() : endpoints
        let seeded = BYOKCatalog.buildCatalog(endpoints: source, keyResolver: { _ in "seed" })
        if !seeded.isEmpty { return seeded }
        return BYOKCatalog.buildCatalog(endpoints: BYOKCatalog.defaultEndpoints(), keyResolver: { _ in "seed" })
    }

    private func activeBYOKEndpoints() -> [BYOKEndpoint] {
        let configured = settings.byokEndpoints
        return configured.isEmpty ? BYOKCatalog.defaultEndpoints() : configured
    }

    private func isTivanoCodePresetEnabled(_ preset: BuiltInPresetKind) -> Bool {
        guard settings.isEnabled(.tivanoCode) else { return false }
        return activeBYOKEndpoints().contains {
            $0.isEnabled && ($0.presetKind == preset || ($0.presetKind == nil && $0.id == preset.rawValue))
        }
    }

    private func enabledConsumers(of preset: BuiltInPresetKind) -> [ProviderKind] {
        switch preset {
        case .zai:
            var consumers: [ProviderKind] = []
            if isTivanoCodePresetEnabled(.zai) { consumers.append(.tivanoCode) }
            if settings.isEnabled(.zcode) { consumers.append(.zcode) }
            return consumers
        case .deepseek:
            var consumers: [ProviderKind] = []
            if isTivanoCodePresetEnabled(.deepseek) { consumers.append(.tivanoCode) }
            if settings.isEnabled(.dsh) { consumers.append(.dsh) }
            return consumers
        default:
            return []
        }
    }

    private func observeAccountUsageConsumers() {
        let snapshot = withObservationTracking {
            AccountConsumerSnapshot(
                zai: enabledConsumers(of: .zai),
                deepSeek: enabledConsumers(of: .deepseek)
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeAccountUsageConsumers() }
        }
        defer { accountConsumerSnapshot = snapshot }
        guard let previous = accountConsumerSnapshot, previous != snapshot else { return }

        for provider in [ProviderKind.tivanoCode, .zcode] where !snapshot.zai.contains(provider) {
            resetPlanLimits(provider)
        }
        if snapshot.zai.isEmpty {
            cancelZaiPlanLimitsRead()
        } else if snapshot.zai != previous.zai, settings.showsProviderUsage {
            refreshZaiPlanLimits(force: false)
        }

        for provider in [ProviderKind.tivanoCode, .dsh] where !snapshot.deepSeek.contains(provider) {
            clearSingleCredits(provider)
        }
        if snapshot.deepSeek.isEmpty {
            cancelDeepSeekCreditsRead()
        } else if snapshot.deepSeek != previous.deepSeek, settings.showsProviderUsage {
            refreshDeepSeekCredits(force: false)
        }
    }

    /// Starts watching DeepSeek key changes after the Keychain has been loaded off the
    /// main thread, so `init` never triggers synchronous securityd reads before the first frame.
    func startObservingDeepSeekKey() {
        guard deepSeekKeyFingerprint == nil else { return }
        observeDeepSeekKey()
    }

    private func observeDeepSeekKey() {
        let fingerprint = withObservationTracking {
            settings.presetAPIKey(.deepseek).hashValue
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeDeepSeekKey() }
        }
        defer { deepSeekKeyFingerprint = fingerprint }
        guard let previous = deepSeekKeyFingerprint, previous != fingerprint else { return }
        invalidateDshAuthentication()
        deepSeekKeyRefresh?.cancel()
        deepSeekKeyRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.refresh(.dsh)
            guard !Task.isCancelled else { return }
            await self.loadCatalog(.dsh, force: true)
            guard !Task.isCancelled else { return }
            await self.refresh(.tivanoCode)
            guard !Task.isCancelled else { return }
            await self.loadCatalog(.tivanoCode, force: true)
        }
    }

    private func invalidateDshAuthentication() {
        dshAuthenticationRevision = UUID()
        dshCatalogGeneration = UUID()
        dshCatalogTask?.cancel()
        dshCatalogTask = nil
        if loadingCatalogs.contains(.dsh) { loadingCatalogs.remove(.dsh) }
        attemptedCatalogs.remove(.dsh)
        catalogFetchedAt[.dsh] = nil
        storeCatalogDates()
        var status = statuses[.dsh] ?? ProviderStatus()
        status.auth = .unknown
        status.authMessage = nil
        status.catalogError = nil
        status.isChecking = false
        setStatus(status, for: .dsh)
    }

    private func setDshCatalogError(_ message: String?) {
        var status = statuses[.dsh] ?? ProviderStatus()
        status.catalogError = message
        setStatus(status, for: .dsh)
    }

    var availableProviders: [ProviderKind] {
        ProviderKind.allCases.filter { provider in
            guard settings.isEnabled(provider), countsAsInstalled(provider) else { return false }
            if !CaptureRun.isEnabled, checkedProviders.contains(provider), statuses[provider]?.isSignedIn != true {
                return false
            }
            return true
        }
    }

    /// Whether a provider counts as installed with its first check still out: a check that
    /// has not happened yet is not a "no". The launch screen builds its first chat before
    /// `bootstrap()` probes the providers (see `AppDelegate`), so a strict read there found
    /// no pair and no provider: every one of them read as missing.
    func countsAsInstalled(_ provider: ProviderKind) -> Bool {
        if CaptureRun.simulatesNoProviders { return false }
        if CaptureRun.isEnabled { return true }
        if !checkedProviders.contains(provider) { return true }
        return statuses[provider]?.isInstalled ?? false
    }

    func status(_ provider: ProviderKind) -> ProviderStatus {
        // A capture run never probes the CLIs (see `refresh`), and reads as a Mac with every
        // provider installed and signed in, so the pairs and pickers show what they offer.
        // With `--no-providers`, it reports every provider as uninstalled instead.
        if CaptureRun.isEnabled {
            if CaptureRun.simulatesNoProviders { return ProviderStatus() }
            return ProviderStatus(executable: URL(fileURLWithPath: "/usr/bin/true"), auth: .signedIn(nil), apiKeyConfigured: true)
        }
        return statuses[provider] ?? ProviderStatus()
    }

    func executable(for provider: ProviderKind) -> URL? {
        guard !provider.isAPIKeyBased else { return nil }
        let saved = settings.binaryPath(for: provider)
        let custom = (CaptureRun.isControlReplay || CaptureRun.isEnabled) ? saved : ""
        #if DEBUG
        if CaptureRun.isControlReplay {
            guard !custom.isEmpty, FileManager.default.isExecutableFile(atPath: custom) else { return nil }
            return URL(fileURLWithPath: custom)
        }
        #endif
        let savedFallback = custom.isEmpty ? saved.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if provider == .zcode {
            if custom.isEmpty {
                if let found = Self.fallbackExecutables(for: provider).first { return found }
                guard !savedFallback.isEmpty else { return nil }
                let entry = URL(fileURLWithPath: (savedFallback as NSString).expandingTildeInPath)
                return ZCodeCLI.isValidEntry(entry) ? entry : nil
            }
            let entry = URL(fileURLWithPath: custom)
            return ZCodeCLI.isValidEntry(entry) ? entry : nil
        }
        guard !custom.isEmpty || !provider.executableName.isEmpty else { return nil }
        if provider == .dsh, custom.isEmpty {
            // The npm package lacks the desktop host that marketplace profiles need.
            let bundled = ["/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh", "\(LoginEnvironment.homeDirectory)/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"]
            if let path = bundled.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
                return URL(fileURLWithPath: path)
            }
        }
        if provider == .commandcode, custom.isEmpty {
            for name in ["command-code", "commandcode", "cmd"] {
                if let found = LoginEnvironment.which(name) { return found }
            }
        }
        if let found = LoginEnvironment.which(custom.isEmpty ? provider.executableName : custom) { return found }
        guard custom.isEmpty else { return nil }
        if let fallback = Self.fallbackExecutables(for: provider).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return fallback
        }
        guard !savedFallback.isEmpty else { return nil }
        let expanded = (savedFallback as NSString).expandingTildeInPath
        return FileManager.default.isExecutableFile(atPath: expanded) ? URL(fileURLWithPath: expanded) : nil
    }

    /// Where a provider lands when its installer keeps it off the PATH: `gh copilot`
    /// downloads the Copilot CLI into gh's data directory.
    private static func fallbackExecutables(for provider: ProviderKind) -> [URL] {
        switch provider {
        case .copilot:
            let environment = LoginEnvironment.current
            let dataDirectory = environment["GH_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
                ?? environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).appendingPathComponent("gh") }
                ?? (LoginEnvironment.homeDirectory as NSString).appendingPathComponent(".local/share/gh")
            return [URL(fileURLWithPath: dataDirectory).appendingPathComponent("copilot/copilot")]
        case .grok:
            // Both installers link GROK_HOME/bin/grok; the unified 2.x one also links ~/.local/bin/grok.
            // https://x.ai/cli/install.sh https://x.ai/cli/unified/install.sh
            let home = LoginEnvironment.homeDirectory
            let grokHome = LoginEnvironment.current["GROK_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.grok"
            return ["\(grokHome)/bin/grok", "\(home)/.local/bin/grok"].map { URL(fileURLWithPath: $0) }
        case .commandcode:
            // npm's global bin under a user prefix, plus the CLI's other names: `cmd` is
            // the documented alias, `command-code` and `commandcode` the package's own.
            let home = LoginEnvironment.homeDirectory
            var candidates: [URL] = []
            for name in ["command-code", "commandcode", "cmd"] {
                if let found = LoginEnvironment.which(name) { candidates.append(found) }
            }
            for directory in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin", "\(home)/.volta/bin"] {
                for name in ["command-code", "cmd"] {
                    candidates.append(URL(fileURLWithPath: directory).appendingPathComponent(name))
                }
            }
            return candidates
        case .omp:
            let home = LoginEnvironment.homeDirectory
            return ["\(home)/.bun/bin/omp", "\(home)/.npm-global/bin/omp", "/opt/homebrew/bin/omp", "/usr/local/bin/omp", "\(home)/.local/bin/omp", "\(home)/.volta/bin/omp"].map { URL(fileURLWithPath: $0) }
        case .zcode: return [ZCodeCLI.defaultEntry()].compactMap { $0 }
        case .minimaxCode:
            let home = LoginEnvironment.homeDirectory
            // Official standalone installer first, then documented npm/user-prefix locations.
            return ["\(home)/.minimax-code/bin/mcode", "\(home)/.npm-global/bin/mcode", "/opt/homebrew/bin/mcode", "/usr/local/bin/mcode", "\(home)/.local/bin/mcode", "\(home)/.volta/bin/mcode"].map { URL(fileURLWithPath: $0) }
        case .pi, .kimi, .dsh:
            let home = LoginEnvironment.homeDirectory
            let name = provider.executableName
            var candidates = ["\(home)/.npm-global/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "\(home)/.local/bin/\(name)", "\(home)/.volta/bin/\(name)", "\(home)/.bun/bin/\(name)"]
            if provider == .dsh {
                candidates.append("/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh")
                candidates.append("\(home)/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh")
            }
            return candidates.map { URL(fileURLWithPath: $0) }
        case .opencode:
            let home = LoginEnvironment.homeDirectory
            return [
                "\(home)/.opencode/bin/opencode",
                "/opt/homebrew/bin/opencode",
                "/usr/local/bin/opencode",
                "\(home)/.local/bin/opencode",
                "\(home)/.npm-global/bin/opencode",
                "\(home)/.volta/bin/opencode",
                "\(home)/.bun/bin/opencode",
            ].map { URL(fileURLWithPath: $0) }
        case .codex, .claude, .devin, .antigravity:
            let home = LoginEnvironment.homeDirectory
            let name = provider.executableName
            var candidates = [
                "\(home)/.local/bin/\(name)",
                "/opt/homebrew/bin/\(name)",
                "/usr/local/bin/\(name)",
                "\(home)/.npm-global/bin/\(name)",
                "\(home)/.volta/bin/\(name)",
                "\(home)/.bun/bin/\(name)",
            ]
            if provider == .claude {
                candidates.insert("\(home)/.claude/local/claude", at: 0)
            }
            return candidates.map { URL(fileURLWithPath: $0) }
        default:
            return []
        }
    }

    func environment(for provider: ProviderKind, includesMCP: Bool = true) -> [String: String] {
        return environment(for: provider, account: accounts.activeAccount(for: provider), includesMCP: includesMCP)
    }

    func environment(for provider: ProviderKind, account: ProviderAccount?, includesMCP: Bool = true) -> [String: String] {
        var environment = baseEnvironment(for: provider, includesMCP: includesMCP)
        if provider == .claude, account?.isDefault == true {
            environment.removeValue(forKey: "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST")
        }
        if provider == .codex, let home = account?.home, !home.isEmpty {
            environment["CODEX_HOME"] = home
        }
        if provider == .claude, account?.isDefault != true {
            let home = account?.home ?? (ProviderAccountStore.accountsRoot as NSString).appendingPathComponent("claude/unavailable")
            for key in Array(environment.keys) where key.hasPrefix("ANTHROPIC_")
                || key.hasPrefix("CLAUDE_CODE_OAUTH") || key.hasPrefix("CLAUDE_CODE_USE_")
                || ["CLAUDE_CODE_API_KEY_HELPER_TTL_MS", "CLAUDE_CODE_SESSION_ACCESS_TOKEN", "CLAUDE_CODE_WEBSOCKET_AUTH_FILE_DESCRIPTOR", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR", "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR"].contains(key) {
                environment.removeValue(forKey: key)
            }
            environment["CLAUDE_CONFIG_DIR"] = home
            environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = home
            environment["CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"] = "1"
        }
        return environment
    }

    func baseEnvironment(for provider: ProviderKind, includesMCP: Bool = true) -> [String: String] {
        var environment = LoginEnvironment.current
        if let directory = executable(for: provider)?.deletingLastPathComponent().path,
           let path = environment["PATH"],
           !path.split(separator: ":").contains(Substring(directory)) {
            environment["PATH"] = directory + ":" + path
        }
        // A Studio key pasted into Settings reaches the CLI the way its docs say, and takes
        // precedence over the `cmd login` in `~/.commandcode/auth.json`.
        if provider == .commandcode {
            let key = settings.apiKey(for: .commandcode)
            if !key.isEmpty { environment["COMMAND_CODE_API_KEY"] = key }
        }
        if provider == .dsh {
            DshCLI.applyBaseEnvironment(&environment, apiKey: settings.presetAPIKey(.deepseek))
        }
        // OpenCode takes its MCP servers as config content in the environment,
        // so the connected servers reach it without a line written into its config files.
        if provider == .opencode, includesMCP { environment.merge(MCPProviderConfig.opencodeEnvironment()) { _, new in new } }
        return environment
    }

    private(set) var isRefreshing = false

    /// The provider currently being signed in from the Providers page, if any.
    private(set) var signingIn: ProviderKind?

    /// Signs a CLI provider in from the app: the provider's own login command, which opens the
    /// browser, then a fresh status check and usage read, so the numbers follow the new login
    /// without a trip to Terminal. Returns the CLI's message when it failed, nil on success.
    func signIn(_ provider: ProviderKind) async -> String? {
        if provider == .claude {
            guard !CaptureRun.isEnabled, let account = accounts.activeAccount(for: .claude),
                  !account.requiresClaudeActivation, !account.requiresClaudeCleanup else {
                return AppText.localized("The Claude account operation failed. Try again or sign in with Claude.")
            }
            let error = await accounts.signIn(account)
            if error == nil {
                await refresh(.claude)
            }
            return error
        }
        guard signingIn == nil else { return nil }
        guard !provider.isAPIKeyBased, provider == .dsh || !provider.loginCommand.isEmpty else { return nil }
        signingIn = provider
        defer { signingIn = nil }
        await LoginEnvironment.load()
        guard let executable = executable(for: provider) else {
            let missing = String(format: AppText.localized("%@ was not found on your PATH."), provider.displayName)
            return LoginEnvironment.diagnostic.map { missing + " " + $0 } ?? missing
        }
        let loginEnvironment = environment(for: provider, includesMCP: false)
        do {
            if provider == .dsh {
                try await DshLogin.signIn(executable: executable, environment: loginEnvironment)
            } else {
                // The login command starts with the executable's own name; the rest are its arguments.
                let command = provider == .minimaxCode ? ACPSession.miniMaxLoginCommand(environment: loginEnvironment) : provider.loginCommand
                let arguments = command.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init)
                let result = try await Shell.run(executable, arguments, environment: loginEnvironment, timeout: 300)
                if !result.succeeded {
                    let output = TextCleanup.stripANSI(result.output + result.errorOutput)
                    guard let lastLine = output.split(separator: "\n", omittingEmptySubsequences: true).last, !lastLine.isEmpty else {
                        return String(format: AppText.localized("%@ did not finish signing in."), provider.displayName)
                    }
                    return String(lastLine)
                }
            }
        } catch {
            return provider == .dsh ? AppText.localized("DeepSeek Harness sign-in did not finish. Try again.") : error.localizedDescription
        }
        if provider == .dsh { invalidateDshAuthentication() }
        refreshPlanLimits(provider, force: true, executable: executable, environment: loginEnvironment)
        await refresh(provider)
        await loadCatalog(provider, force: true)
        return nil
    }

    /// The Providers page's refresh button: checks every provider again, re-reads usage limits
    /// for each signed-in account only while the page shows them and reloads the live catalogs.
    /// Claude keeps its seed catalog until a user-started session reports live models.
    func refreshEverything() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        activeRefreshCycleStart = .now
        defer {
            activeRefreshCycleStart = nil
            isRefreshing = false
        }
        await LoginEnvironment.load(force: true)
        await refreshAll()
        // Tivano Code's credits and Z.ai plan limits were already re-read in `refreshTivanoCode`.
        if settings.showsProviderUsage {
            for provider in ProviderKind.allCases where provider != .tivanoCode && settings.isEnabled(provider) && status(provider).auth != .signedOut {
                refreshPlanLimits(provider, force: true)
                refreshCredits(provider, force: true)
            }
        }
        // Every installed provider, the ACP ones included: OpenCode, Cursor, Grok and Devin
        // report their models from a session of their own, and a list of the others left
        // them out, so a model OpenCode gained after launch (its catalog follows models.dev)
        // could not be found in Settings until the app was relaunched.
        await withTaskGroup(of: Void.self) { group in
            for provider in ProviderKind.allCases where status(provider).isInstalled {
                group.addTask { await self.loadCatalog(provider, force: true) }
            }
        }
        // Reuse each version just read by refreshAll; channel discovery and release feeds still run.
        await checkCLIUpdates(freshness: 0)
    }

    /// How many providers are checked at the same time. Every check spawns the provider's
    /// CLI, and launch checks them all: starting a dozen node processes at once is a
    /// visible stall in everything else the app is doing just then.
    private static let probeWidth = 4

    func refreshAll() async {
        let providers = ProviderKind.allCases
        var next = 0
        await withTaskGroup(of: Void.self) { group in
            while next < providers.count, next < Self.probeWidth {
                let provider = providers[next]
                group.addTask { await self.refresh(provider) }
                next += 1
            }
            for await _ in group {
                guard next < providers.count else { continue }
                let provider = providers[next]
                next += 1
                group.addTask { await self.refresh(provider) }
            }
        }
    }

    private func setStatus(_ status: ProviderStatus, for provider: ProviderKind) {
        if !status.isChecking, !checkedProviders.contains(provider) {
            checkedProviders.insert(provider)
        }
        guard statuses[provider] != status else { return }
        statuses[provider] = status
    }

    func markAuthenticationExpired(for provider: ProviderKind, message: String?) {
        guard provider != .claude, !provider.isAPIKeyBased, provider != .zcode,
              var current = statuses[provider], current.isSignedIn else { return }
        current.auth = .signedOut
        current.authMessage = message
        setStatus(current, for: provider)
    }

    private func codexAuthentication(
        executable: URL,
        environment: [String: String],
        observedAccount: UUID?
    ) async -> (auth: ProviderStatus.Auth, message: String?) {
        guard let result = try? await Shell.run(executable, ["login", "status"], environment: environment, timeout: 20) else {
            return (.unknown, nil)
        }
        let text = result.output + result.errorOutput
        let signedIn = text.localizedCaseInsensitiveContains("logged in") || text.localizedCaseInsensitiveContains("api key configured")
        guard result.succeeded && signedIn else {
            return (.signedOut, nil)
        }
        // API-key logins do not expose subscription rate-limit windows; OAuth logins validate against the app-server so stale tokens fail closed.
        if text.localizedCaseInsensitiveContains("api key") {
            return (.signedIn(nil), nil)
        }
        let startedAt = Date.now
        do {
            if let limits = try await CodexSession.readPlanLimits(executable: executable, environment: environment) {
                if planLimits[.codex] != limits { planLimits[.codex] = limits }
                limitsFetchedAt[.codex] = limits.problem == nil ? .now : nil
                if let observedAccount {
                    accounts.receiveLimits(limits, for: observedAccount, startedAt: startedAt)
                }
                if limits.problemKind == .authentication {
                    return (.signedOut, limits.problem)
                }
            }
            return (.signedIn(nil), nil)
        } catch {
            if CodexSession.isAuthenticationProblem(error) {
                return (.signedOut, CodexSession.plainProblem(error))
            }
            return (.signedIn(nil), nil)
        }
    }

    func refresh(_ provider: ProviderKind) async {
        if CaptureRun.isEnabled {
            if provider == .tivanoCode { syncTivanoCodeCatalogLocally() }
            return
        }
        if provider == .claude {
            guard let account = accounts.activeAccount(for: .claude),
                  !account.requiresClaudeActivation, !account.requiresClaudeCleanup else {
                setStatus(ProviderStatus(executable: executable(for: .claude), auth: .unknown), for: .claude)
                return
            }
        }
        let dshRevision = dshAuthenticationRevision
        var status = statuses[provider] ?? ProviderStatus()
        status.isChecking = true
        setStatus(status, for: provider)
        if provider == .tivanoCode {
            await refreshTivanoCode()
            return
        }
        await LoginEnvironment.load()
        if provider == .claude {
            guard let account = accounts.activeAccount(for: .claude),
                  !account.requiresClaudeActivation, !account.requiresClaudeCleanup else {
                setStatus(ProviderStatus(executable: executable(for: .claude), auth: .unknown), for: .claude)
                return
            }
        }
        guard let executable = executable(for: provider) else {
            setStatus(ProviderStatus(), for: provider)
            return
        }
        let observedRevision = accounts.selectionRevision
        let observedAccount = accounts.activeAccount(for: provider)?.id
        if provider == .claude, let observedAccount, !ProviderAccounts.beginRead(observedAccount) { return }
        defer { if provider == .claude, let observedAccount { ProviderAccounts.endRead(observedAccount) } }
        let environment = environment(for: provider, includesMCP: false)
        if provider == .claude, !(await Self.claudeAccountAllowsProbe(environment: environment)) {
            status.isChecking = false
            status.auth = .unknown
            setStatus(status, for: provider)
            return
        }
        if provider == .zcode {
            let zaiKey = settings.presetAPIKey(.zai)
            let auth: ProviderStatus.Auth = zaiKey.isEmpty
                ? .signedOut : .signedIn(AppText.localized("GLM Coding Plan key"))
            let authMessage = auth == .signedOut
                ? AppText.localized("ZCode signs in with your GLM Coding Plan key. Add it to the Z.ai endpoint in Settings › Provider management › Tivano Code.") : nil
            let version = await ZCodeCLI.loadVersion(entry: executable)
            setStatus(ProviderStatus(executable: executable, version: version, auth: auth,
                                     authMessage: authMessage, catalogError: statuses[provider]?.catalogError), for: provider)
            if zaiKey.isEmpty {
                resetPlanLimits(.zcode)
            } else if planLimits[.zcode] != nil, zaiLimitReadKey != Self.zaiRequestKey(apiKey: zaiKey) {
                refreshPlanLimits(.zcode, force: true)
            }
            return
        }
        if provider == .omp {
            sharedCatalogProbeCycles.insert(provider)
            await OmpCLI.beginCatalogProbeCycle(executable: executable, environment: environment)
        } else if provider == .antigravity {
            sharedCatalogProbeCycles.insert(provider)
            await AntigravitySession.beginCatalogProbeCycle(executable: executable, environment: environment)
        }
        // Both probes spawn the CLI. One after the other rather than together: the pair
        // was two processes per provider at the same moment, on top of every other
        // provider being checked alongside.
        let version = await Self.version(executable, environment)
        await recordCLIVersion(version, for: provider, executable: executable)
        if provider == .minimaxCode {
            let authentication = await ACPSession.minimaxCodeAuthentication(executable: executable, environment: environment)
            setStatus(ProviderStatus(executable: executable, version: version, auth: authentication.auth,
                                     authMessage: authentication.message, catalogError: statuses[provider]?.catalogError), for: provider)
            return
        }
        if provider == .copilot {
            let authentication = await CopilotSession.authentication(executable: executable, environment: environment)
            setStatus(ProviderStatus(executable: executable, version: version, auth: authentication.auth,
                                     authMessage: authentication.message, catalogError: statuses[provider]?.catalogError), for: provider)
            return
        }
        if provider == .codex {
            let authentication = await codexAuthentication(executable: executable, environment: environment, observedAccount: observedAccount)
            setStatus(ProviderStatus(executable: executable, version: version, auth: authentication.auth,
                                     authMessage: authentication.message, catalogError: statuses[provider]?.catalogError), for: provider)
            return
        }
        let auth = await Self.auth(provider, executable, environment, version: version)
        guard provider != .claude || accounts.selectionRevision == observedRevision else { return }
        guard provider != .dsh || (dshRevision == dshAuthenticationRevision && !Task.isCancelled) else { return }
        let authMessage = provider == .dsh && auth == .signedOut
            ? AppText.localized("DeepSeek Harness needs a signed-in DeepSeek account or a DeepSeek API key. Sign in with the DeepSeek Harness app, or add a key to the DeepSeek endpoint in Settings › Provider management › Tivano Code.")
            // Grok CLI 1.x cannot sign in with a Cursor account; Grok Build 2.x can.
            : provider == .grok && auth == .signedOut && Self.isLegacyGrokBuild(version: version)
            ? AppText.localized("Not signed in") + " · " + AppText.localized("Cursor CLI is now part of Grok Build. If you used it, run `cursor-agent update --channel grok` in Terminal.")
            : nil
        setStatus(ProviderStatus(executable: executable, version: version, auth: auth, authMessage: authMessage, catalogError: statuses[provider]?.catalogError), for: provider)
        if provider == .dsh {
            let deepSeekKey = settings.presetAPIKey(.deepseek)
            if deepSeekKey.isEmpty {
                clearSingleCredits(.dsh)
            } else if credits[.dsh] != nil, deepSeekCreditReadKey != deepSeekKey {
                refreshCredits(.dsh, force: true)
            }
        }
    }

    /// Tivano Code has no binary: usable BYOK endpoints (key configured or auth == .none) are the install state.
    private func refreshTivanoCode() async {
        let endpoints = settings.byokEndpoints
        let resolvedKeys = Dictionary(endpoints.map { ($0.id, settings.byokAPIKey(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let keyResolver: @Sendable (BYOKEndpoint) -> String = { resolvedKeys[$0.id] ?? "" }
        let usable = endpoints.filter { BYOKCatalog.isUsable($0, keyResolver: keyResolver) }
        if usable.isEmpty {
            setStatus(ProviderStatus(auth: .signedOut, apiKeyConfigured: false, keyRejected: false), for: .tivanoCode)
            clearSingleCredits(.tivanoCode)
            resetPlanLimits(.tivanoCode)
            let staticCatalog = Self.tivanoCodeStaticCatalog(endpoints: endpoints)
            if !staticCatalog.isEmpty {
                updateCatalog(ModelFamilies.collapsed(staticCatalog), for: .tivanoCode)
            }
            return
        }

        let validationResults: [(endpoint: BYOKEndpoint, outcome: BYOKCatalog.EndpointValidation)] = await withTaskGroup(
            of: (BYOKEndpoint, BYOKCatalog.EndpointValidation).self
        ) { group in
            for endpoint in usable {
                let key = endpoint.auth == .none ? "" : (resolvedKeys[endpoint.id] ?? "")
                group.addTask {
                    let outcome = await BYOKCatalog.checkEndpoint(endpoint, apiKey: key)
                    return (endpoint, outcome)
                }
            }
            var results: [(BYOKEndpoint, BYOKCatalog.EndpointValidation)] = []
            for await result in group {
                results.append(result)
            }
            return results
        }

        let anyValid = validationResults.contains { $0.outcome == .valid }
        let allRejected = !validationResults.isEmpty && validationResults.allSatisfy { $0.outcome == .rejected }
        setStatus(ProviderStatus(
            version: "API",
            auth: anyValid ? .signedIn(nil) : (allRejected ? .signedOut : .unknown),
            authMessage: anyValid ? nil : AppText.localized("API key could not be verified"),
            apiKeyConfigured: true,
            keyRejected: allRejected
        ), for: .tivanoCode)

        if isTivanoCodePresetEnabled(.deepseek),
           validationResults.contains(where: { $0.outcome == .valid && ($0.endpoint.presetKind == .deepseek || ($0.endpoint.presetKind == nil && $0.endpoint.id == "deepseek")) }) {
            refreshCredits(.tivanoCode, force: true)
        } else {
            clearSingleCredits(.tivanoCode)
        }

        if isTivanoCodePresetEnabled(.zai),
           validationResults.contains(where: { $0.outcome == .valid && ($0.endpoint.presetKind == .zai || ($0.endpoint.presetKind == nil && $0.endpoint.id == "zai")) }) {
            refreshPlanLimits(.tivanoCode, force: true)
        } else {
            resetPlanLimits(.tivanoCode)
        }

        let rejectedIDs = Set(validationResults.filter { $0.outcome == .rejected }.map(\.endpoint.id))
        let catalogEndpoints = endpoints.filter { !rejectedIDs.contains($0.id) }
        let discovered = await BYOKCatalog.discoverAndBuildCatalog(endpoints: catalogEndpoints, keyResolver: keyResolver)
        let list = discovered.isEmpty
            ? BYOKCatalog.buildCatalog(endpoints: catalogEndpoints, keyResolver: keyResolver)
            : discovered
        let collapsed = ModelFamilies.collapsed(list)
        if !collapsed.isEmpty {
            let changed = collapsed != catalogs[.tivanoCode]
            updateCatalog(collapsed, for: .tivanoCode)
            if !changed {
                settings.adoptModelFamilies(collapsed, for: .tivanoCode)
            }
            catalogFetchedAt[.tivanoCode] = .now
            storeCatalogDates()
            attemptedCatalogs.insert(.tivanoCode)
        }
    }

    // MARK: - Models

    func models(for provider: ProviderKind) -> [ModelOption] {
        catalogs[provider] ?? []
    }

    /// Claude's live catalog comes only from real sessions, so `loadCatalog` never stamps its
    /// `catalogFetchedAt`; a non-empty seeded or merged list is all a reload can mean there.
    func catalogReloaded(_ provider: ProviderKind, since before: Date?) -> Bool {
        if provider == .claude { return !models(for: .claude).isEmpty }
        return catalogFetchedAt[provider] != before && !models(for: provider).isEmpty
    }

    func sortedModels(for provider: ProviderKind) -> [ModelOption] {
        // Read even on cache hits so views keep observing catalogue changes.
        let catalogue = models(for: provider)
        if let cached = sortedModelCache[provider] { return cached }
        let sorted = catalogue.sortedByName()
        sortedModelCache[provider] = sorted
        return sorted
    }

    func model(_ id: String?, for provider: ProviderKind) -> ModelOption? {
        guard let id else { return nil }
        let list = models(for: provider)
        if provider == .dsh { return list.first { $0.id == DshCLI.resolvedModelID(id, in: list) } }
        if let match = Self.match(id, in: list) { return match }
        // Pi drops all but each model's first account route; an id pinned or saved under a removed route resolves to it.
        if provider == .pi { return list.first { ModelFamilies.routeTail($0.id) == ModelFamilies.routeTail(id) } }
        if provider == .tivanoCode, BYOKModelRef.parse(id) == nil {
            return list.first { BYOKModelRef.parse($0.id)?.modelID == id }
        }
        return nil
    }

    private static func match(_ id: String, in list: [ModelOption]) -> ModelOption? {
        if let exact = list.first(where: { $0.id == id }) { return exact }
        // A pin or thread from before a provider's variants were merged names one of
        // them; the row they were merged into answers for it.
        if let family = list.first(where: { $0.variant(id) != nil }) { return family }
        // Cursor used to advertise parameterized ids (`model[effort=…]`); the catalog now
        // stores the base name once the parameterized picker is declared.
        guard id.contains("["), let bracket = id.firstIndex(of: "[") else { return nil }
        let base = String(id[..<bracket])
        return list.first { $0.id == base }
    }

    func defaultModel(for provider: ProviderKind) -> ModelOption? {
        let list = models(for: provider)
        if let last = settings.lastModel(for: provider), let match = model(last, for: provider) {
            return match
        }
        return list.first(where: \.isDefault) ?? list.first
    }

    // MARK: - Keeping the CLIs current

    /// Claude Code and Codex update themselves only inside their own interactive
    /// sessions. Tivano runs both headless, so a Mac that uses them only through the
    /// app stays on the version it was installed with, and a new model then fails
    /// outright: Opus 5.5 answers Claude Code 2.1.270 with "does not support this model;
    /// version 2.1.280 or newer is required". That error prompts a manual update;
    /// recovery never installs a CLI.
    /// The providers whose reply can ask for a newer CLI (`claude`, `codex`).
    static func updatesOwnCLI(_ provider: ProviderKind) -> Bool {
        provider == .claude || provider == .codex
    }

    /// Whether a provider's error says its CLI is too old for what was asked of it.
    nonisolated static func needsNewerCLI(_ message: String) -> Bool {
        let text = message.lowercased()
        return text.contains("or newer is required")
            || text.contains("requires a newer version")
            || text.contains("claude update")
            || text.contains("codex update")
            || text.contains("upgrade codex")
            || text.contains("update codex")
    }

    func loadCatalog(_ provider: ProviderKind, force: Bool = false) async {
        if CaptureRun.isEnabled {
            if provider == .tivanoCode { syncTivanoCodeCatalogLocally() }
            return
        }
        if provider == .claude {
            // Real sessions deliver their catalog; discovery must not run user hooks or MCP.
            if models(for: .claude).isEmpty { updateCatalog(Self.claudeSeed, for: .claude) }
            return
        }
        if provider == .dsh {
            await loadDshCatalog(force: force)
            return
        }
        guard !loadingCatalogs.contains(provider) else { return }
        guard force || !attemptedCatalogs.contains(provider) else { return }
        if provider == .tivanoCode {
            await loadTivanoCodeCatalog(force: force)
            return
        }
        // Copilot's seed is only its Auto row, so the account's list is fetched on first use.
        // An OpenCode list cached before the probe walked the models for their reasoning
        // levels holds a scale for one model at most, so it is probed again.
        let seeded = provider == .claude || provider == .codex || provider == .zcode
            || (provider == .copilot && models(for: provider) == [Self.copilotAuto])
            || (provider == .pi && models(for: provider) == Self.piSeed)
            || (provider == .omp && models(for: provider) == Self.ompSeed)
            || (provider == .opencode && Self.lacksEffortWalk(models(for: provider)))
        let stale = catalogFetchedAt[provider].map { Date.now.timeIntervalSince($0) > Self.catalogFreshness } ?? !(models(for: provider).isEmpty)
        guard force || seeded || stale || models(for: provider).isEmpty else { return }
        loadingCatalogs.insert(provider)
        defer { loadingCatalogs.remove(provider) }
        await LoginEnvironment.load()
        guard let executable = executable(for: provider) else { return }
        let observedRevision = accounts.selectionRevision
        let observedAccount = accounts.activeAccount(for: provider)?.id
        if provider == .claude, let observedAccount, !ProviderAccounts.beginRead(observedAccount) { return }
        defer { if provider == .claude, let observedAccount { ProviderAccounts.endRead(observedAccount) } }
        let environment = environment(for: provider, includesMCP: false)
        let sharesCatalogProbe = sharedCatalogProbeCycles.remove(provider) != nil
        let forceCatalogProbe = force && !sharesCatalogProbe
        let raw: [ModelOption]? = switch provider {
        case .claude: Self.claudeSeed
        case .codex: try? await CodexSession.listModels(executable: executable, environment: environment)
        case .antigravity: try? await AntigravitySession.listModels(executable: executable, environment: environment, force: forceCatalogProbe)
        case .copilot: try? await CopilotSession.listModels(executable: executable, environment: environment)
        case .pi: try? await PiCLI.listModels(executable: executable, environment: environment)
        case .omp: try? await OmpCLI.listModels(executable: executable, environment: environment, force: forceCatalogProbe)
        case .zcode: await ZCodeCLI.loadModels(entry: executable, region: ZaiRegion.current)
        case .minimaxCode:
            await loadMiniMaxCodeCatalog(executable: executable, environment: environment)
        case .grok, .devin, .kimi, .dsh, .commandcode: try? await ACPSession.probeModels(provider: provider, executable: executable, environment: environment)
        case .opencode: await openCodeCatalog(force: force, executable: executable, environment: environment)
        case .tivanoCode: nil
        }
        guard provider != .claude || accounts.selectionRevision == observedRevision else {
            Task { await self.loadCatalog(provider, force: true) }
            return
        }
        if let list = raw, !list.isEmpty {
            updateCatalog(list, for: provider)
            catalogFetchedAt[provider] = .now
            storeCatalogDates()
            // Only a delivered catalog closes the attempt: a probe that came back with
            // nothing (a cold CLI losing to its handshake timeout, say) is tried again
            // on the next ask rather than leaving the provider empty for the whole run.
            attemptedCatalogs.insert(provider)
        }
    }

    private func loadMiniMaxCodeCatalog(executable: URL, environment: [String: String]) async -> [ModelOption]? {
        do {
            let list = try await ACPSession.probeModels(provider: .minimaxCode, executable: executable, environment: environment)
            var status = statuses[.minimaxCode] ?? ProviderStatus(executable: executable)
            status.catalogError = list.isEmpty ? AppText.localized("MiniMax Code did not advertise any models. Configure a provider in mcode, then refresh.") : nil
            setStatus(status, for: .minimaxCode)
            return list
        } catch is CancellationError {
            return nil
        } catch {
            // Keep the last advertised catalogue, but never present a failed read as a fresh one.
            var status = statuses[.minimaxCode] ?? ProviderStatus(executable: executable)
            status.catalogError = error.localizedDescription
            setStatus(status, for: .minimaxCode)
            return nil
        }
    }

    private func loadDshCatalog(force: Bool) async {
        guard !loadingCatalogs.contains(.dsh) else { return }
        let stale = catalogFetchedAt[.dsh].map { Date.now.timeIntervalSince($0) > Self.catalogFreshness } ?? true
        let seeded = models(for: .dsh) == Self.dshSeed
        // Any change to the DeepSeek Harness configuration since the last listing makes it stale.
        let configured = DshCLI.configurationFingerprint(environment: baseEnvironment(for: .dsh))
        let listed = CaptureRun.isIsolated ? nil : UserDefaults.standard.string(forKey: dshCatalogConfigurationKey)
        let reconfigured = !CaptureRun.isIsolated && configured != listed && configured != dshProbedConfiguration
        guard force || reconfigured || (!attemptedCatalogs.contains(.dsh) && (seeded || stale || models(for: .dsh).isEmpty)) else { return }
        dshProbedConfiguration = configured
        let generation = UUID()
        dshCatalogGeneration = generation
        loadingCatalogs.insert(.dsh)
        setDshCatalogError(nil)
        defer {
            if dshCatalogGeneration == generation {
                loadingCatalogs.remove(.dsh)
                dshCatalogTask = nil
            }
        }
        await LoginEnvironment.load()
        guard dshCatalogGeneration == generation, !Task.isCancelled else { return }
        guard let executable = executable(for: .dsh) else {
            setDshCatalogError(AppText.localized("DeepSeek Harness is not installed or its binary path is unavailable."))
            return
        }
        let environment = environment(for: .dsh, includesMCP: false)
        let task = Task { () -> [ModelOption]? in
            do {
                return try await ACPSession.probeModels(provider: .dsh, executable: executable, environment: environment)
            } catch {
                guard !Task.isCancelled, self.dshCatalogGeneration == generation else { return nil }
                NSLog("DeepSeek Harness catalog probe failed: %@", error.localizedDescription)
                self.setDshCatalogError(String(format: AppText.localized("Could not load DeepSeek Harness models. %@"), error.localizedDescription))
                return nil
            }
        }
        dshCatalogTask = task
        let list = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard dshCatalogGeneration == generation, !Task.isCancelled else { return }
        guard let list, !list.isEmpty else {
            if statuses[.dsh]?.catalogError == nil {
                setDshCatalogError(AppText.localized("DeepSeek Harness returned no models. Check your sign-in and retry."))
            }
            return
        }
        updateCatalog(list, for: .dsh)
        catalogFetchedAt[.dsh] = .now
        storeCatalogDates()
        attemptedCatalogs.insert(.dsh)
        if !CaptureRun.isIsolated { UserDefaults.standard.set(configured, forKey: dshCatalogConfigurationKey) }
    }

    /// An OpenCode list cached before the catalog probe walked the models for their
    /// reasoning levels holds a scale for the model the probe's session started on alone.
    private static func lacksEffortWalk(_ list: [ModelOption]) -> Bool {
        list.count(where: { !$0.efforts.isEmpty }) <= 1
    }

    /// The full opencode ACP catalogue once per launch, with the CLI's model ids and names.
    /// The probe spawns the CLI and walks every model.
    private func openCodeCatalog(force: Bool, executable: URL, environment: [String: String]) async -> [ModelOption]? {
        if force { openCodeCatalogTask = nil }
        let task: Task<[ModelOption]?, Never>
        if let openCodeCatalogTask {
            task = openCodeCatalogTask
        } else {
            task = Task { try? await ACPSession.probeModels(provider: .opencode, executable: executable, environment: environment) }
            openCodeCatalogTask = task
        }
        let list = await task.value
        if list == nil { openCodeCatalogTask = nil }
        return list
    }

    /// Rebuilds the in-memory Tivano Code catalog from configured endpoints without
    /// network probes or UserDefaults persistence.
    func syncTivanoCodeCatalogLocally() {
        let endpoints = settings.byokEndpoints
        let configured = BYOKCatalog.buildCatalog(endpoints: endpoints, keyResolver: { settings.byokAPIKey(for: $0) })
        let next = configured.isEmpty
            ? ModelFamilies.collapsed(Self.tivanoCodeStaticCatalog(endpoints: endpoints))
            : ModelFamilies.collapsed(configured)
        if catalogs[.tivanoCode] != next {
            catalogs[.tivanoCode] = next
        }
        settings.adoptModelFamilies(next, for: .tivanoCode)
    }

    private func loadTivanoCodeCatalog(force: Bool) async {
        let endpoints = settings.byokEndpoints
        let resolvedKeys = Dictionary(endpoints.map { ($0.id, settings.byokAPIKey(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let keyResolver: @Sendable (BYOKEndpoint) -> String = { resolvedKeys[$0.id] ?? "" }
        let usable = endpoints.filter { BYOKCatalog.isUsable($0, keyResolver: keyResolver) }
        if usable.isEmpty {
            let staticCatalog = Self.tivanoCodeStaticCatalog(endpoints: endpoints)
            if !staticCatalog.isEmpty {
                updateCatalog(ModelFamilies.collapsed(staticCatalog), for: .tivanoCode)
            }
            return
        }
        loadingCatalogs.insert(.tivanoCode)
        defer { loadingCatalogs.remove(.tivanoCode) }
        attemptedCatalogs.insert(.tivanoCode)
        let discovered = await BYOKCatalog.discoverAndBuildCatalog(endpoints: endpoints, keyResolver: keyResolver)
        let list = discovered.isEmpty
            ? BYOKCatalog.buildCatalog(endpoints: endpoints, keyResolver: keyResolver)
            : discovered
        let collapsed = ModelFamilies.collapsed(list)
        if !collapsed.isEmpty {
            updateCatalog(collapsed, for: .tivanoCode)
            catalogFetchedAt[.tivanoCode] = .now
            storeCatalogDates()
        }
    }

    /// Persists when each provider last delivered a list, so a build that launches later
    /// can tell a fresh catalog from one cached before the account gained a model.
    private func storeCatalogDates() {
        guard !CaptureRun.isIsolated else { return }
        catalogDatesVersion &+= 1
        scheduleCatalogPersist()
    }

    private func scheduleCatalogPersist() {
        catalogPersistTask?.cancel()
        catalogPersistTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.persistPendingCatalogsInBackground()
        }
    }

    private func persistPendingCatalogsInBackground() async {
        guard !CaptureRun.isIsolated else { return }
        let targetCatalogsVersion = catalogsVersion
        let targetDatesVersion = catalogDatesVersion
        let catalogsSnapshot: [String: [ModelOption]]? = targetCatalogsVersion != catalogsPersistedVersion
            ? Dictionary(uniqueKeysWithValues: catalogs.map { ($0.key.rawValue, $0.value) }) : nil
        let datesSnapshot: [String: Double]? = targetDatesVersion != catalogDatesPersistedVersion
            ? Dictionary(catalogFetchedAt.map { ($0.key.rawValue, $0.value.timeIntervalSince1970) }, uniquingKeysWith: { first, _ in first }) : nil
        guard catalogsSnapshot != nil || datesSnapshot != nil else { return }
        catalogPersistWriteEpoch &+= 1
        let epoch = catalogPersistWriteEpoch
        let encoded = await Self.encodeCatalogPersistence(catalogs: catalogsSnapshot, dates: datesSnapshot)
        guard !Task.isCancelled, catalogPersistWriteEpoch == epoch else { return }
        if let data = encoded.catalogs {
            UserDefaults.standard.set(data, forKey: cacheKey)
            catalogsPersistedVersion = targetCatalogsVersion
        }
        if let data = encoded.dates {
            UserDefaults.standard.set(data, forKey: catalogDatesKey)
            catalogDatesPersistedVersion = targetDatesVersion
        }
    }

    @concurrent
    private nonisolated static func encodeCatalogPersistence(
        catalogs: [String: [ModelOption]]?,
        dates: [String: Double]?
    ) async -> (catalogs: Data?, dates: Data?) {
        let encoder = JSONEncoder()
        let catalogsData = catalogs.flatMap { try? encoder.encode($0) }
        let datesData = dates.flatMap { try? encoder.encode($0) }
        return (catalogsData, datesData)
    }

    /// Writes any debounced catalog or catalog-date updates before the app quits.
    func flushCatalogPersistence() {
        catalogPersistTask?.cancel()
        catalogPersistTask = nil
        guard !CaptureRun.isIsolated else { return }
        let needsCatalogs = catalogsVersion != catalogsPersistedVersion
        let needsDates = catalogDatesVersion != catalogDatesPersistedVersion
        guard needsCatalogs || needsDates else { return }
        catalogPersistWriteEpoch &+= 1
        let encoder = JSONEncoder()
        if needsCatalogs {
            let encoded = Dictionary(uniqueKeysWithValues: catalogs.map { ($0.key.rawValue, $0.value) })
            if let data = try? encoder.encode(encoded) {
                UserDefaults.standard.set(data, forKey: cacheKey)
            }
            catalogsPersistedVersion = catalogsVersion
        }
        if needsDates {
            let raw = Dictionary(catalogFetchedAt.map { ($0.key.rawValue, $0.value.timeIntervalSince1970) }, uniquingKeysWith: { first, _ in first })
            if let data = try? encoder.encode(raw) {
                UserDefaults.standard.set(data, forKey: catalogDatesKey)
            }
            catalogDatesPersistedVersion = catalogDatesVersion
        }
    }

    func invalidateClaudeAccountViews() {
        if var status = statuses[.claude] {
            status.auth = .unknown
            status.authMessage = nil
            setStatus(status, for: .claude)
        }
        catalogs[.claude] = Self.claudeSeed
        catalogFetchedAt[.claude] = nil
        attemptedCatalogs.remove(.claude)
        commandsFetchedAt = commandsFetchedAt.filter { !$0.key.hasPrefix("claude") }
        commands = commands.filter { !$0.key.hasPrefix("claude") }
        commandErrors = commandErrors.filter { !$0.key.hasPrefix("claude") }
    }

    /// Drops the provider's limits and any read in flight, so numbers from the previous account never land on the new one.
    func resetPlanLimits(_ provider: ProviderKind) {
        limitReadGenerations[provider] = nil
        limitReadTasks.removeValue(forKey: provider)?.cancel()
        limitsFetchedAt[provider] = nil
        planLimits[provider] = nil
        loadingLimits.remove(provider)
        if (provider == .tivanoCode || provider == .zcode),
           !loadingLimits.contains(.tivanoCode), !loadingLimits.contains(.zcode),
           planLimits[.tivanoCode] == nil, planLimits[.zcode] == nil {
            cancelZaiPlanLimitsRead()
        }
    }

    private static func zaiRequestKey(apiKey: String) -> String {
        "\(ZaiRegion.current.rawValue)\n\(apiKey)"
    }

    private func cancelZaiPlanLimitsRead() {
        zaiLimitReadGeneration = nil
        zaiLimitReadTask?.cancel()
        zaiLimitReadTask = nil
        zaiLimitReadKey = nil
        zaiLimitsFetchedAt = nil
    }

    private func clearSingleCredits(_ provider: ProviderKind) {
        if credits[provider] != nil { credits[provider] = nil }
        creditsFetchedAt[provider] = nil
        loadingCredits.remove(provider)
        if (provider == .tivanoCode || provider == .dsh),
           !loadingCredits.contains(.tivanoCode), !loadingCredits.contains(.dsh),
           credits[.tivanoCode] == nil, credits[.dsh] == nil {
            cancelDeepSeekCreditsRead()
        }
    }

    private func cancelDeepSeekCreditsRead() {
        deepSeekCreditReadGeneration = nil
        deepSeekCreditReadTask?.cancel()
        deepSeekCreditReadTask = nil
        deepSeekCreditReadKey = nil
        deepSeekCreditsFetchedAt = nil
    }

    /// Account reads share their cache and in-flight request with the account settings UI.
    /// This entry point does not change the globally selected account's display.
    func refreshClaudePlanLimits(accountID: UUID, force: Bool = false) async -> PlanLimits? {
        guard !CaptureRun.isEnabled, let account = accounts.account(id: accountID),
              account.provider == .claude, !account.requiresClaudeActivation,
              !account.requiresClaudeCleanup else { return nil }
        _ = await accounts.refreshClaudeAccount(accountID, force: force)
        guard let current = accounts.account(id: accountID), current.home == account.home,
              !current.requiresClaudeActivation, !current.requiresClaudeCleanup else { return nil }
        return accounts.states[accountID]?.limits
    }

    /// Claude's cache and read ownership live in ProviderAccounts, including failed reads.
    /// Z.ai's quota and reset cards are shared across enabled Z.ai consumers (`.tivanoCode` `.zai` endpoint and `.zcode`).
    func refreshPlanLimits(_ provider: ProviderKind, force: Bool = false,
                           executable suppliedExecutable: URL? = nil,
                           environment suppliedEnvironment: [String: String]? = nil) {
        guard !CaptureRun.isEnabled else { return }
        if provider == .tivanoCode || provider == .zcode {
            refreshZaiPlanLimits(force: force)
            return
        }
        guard PlanLimitsReader.exposesLimits(provider, endpoints: activeBYOKEndpoints()) else { return }
        if provider == .claude {
            guard let account = accounts.activeAccount(for: .claude),
                  !account.requiresClaudeActivation, !account.requiresClaudeCleanup else {
                resetPlanLimits(.claude)
                return
            }
            guard !loadingLimits.contains(.claude) else { return }
            let generation = UUID()
            let selection = accounts.selectionRevision
            limitReadGenerations[.claude] = generation
            loadingLimits.insert(.claude)
            limitReadTasks[.claude] = Task {
                defer {
                    if limitReadGenerations[.claude] == generation {
                        limitReadGenerations[.claude] = nil
                        limitReadTasks[.claude] = nil
                        loadingLimits.remove(.claude)
                    }
                }
                let limits = await refreshClaudePlanLimits(accountID: account.id, force: force)
                guard !Task.isCancelled, limitReadGenerations[.claude] == generation,
                      accounts.selectionRevision == selection,
                      accounts.activeAccount(for: .claude)?.id == account.id else { return }
                planLimits[.claude] = limits
                limitsFetchedAt[.claude] = accounts.states[account.id]?.fetchedAt
            }
            return
        }
        guard force || !loadingLimits.contains(provider) else { return }
        if !force, let fetched = limitsFetchedAt[provider], Date.now.timeIntervalSince(fetched) < 60 { return }
        let requestedAccount = accounts.activeAccount(for: provider)
        let generation = UUID()
        limitReadGenerations[provider] = generation
        limitReadTasks[provider]?.cancel()
        limitsFetchedAt[provider] = nil
        if !loadingLimits.contains(provider) { loadingLimits.insert(provider) }
        // Cancellation is advisory for the underlying readers. Generation ownership
        // protects both publication and cleanup when a timed-out request returns late.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            guard limitReadGenerations[provider] == generation else { return }
            limitReadTasks[provider]?.cancel()
            finishPlanLimits(provider, generation: generation,
                             limits: PlanLimitsReader.failure("The usage request timed out. Try again."))
        }
        limitReadTasks[provider] = Task {
            defer { watchdog.cancel() }
            await LoginEnvironment.load()
            guard limitReadGenerations[provider] == generation, !Task.isCancelled else { return }
            guard let executable = suppliedExecutable ?? executable(for: provider) else {
                finishPlanLimits(provider, generation: generation,
                                 limits: PlanLimitsReader.failure(String(format: AppText.localized("%@ was not found on your PATH."), provider.displayName)))
                return
            }
            let limits = await PlanLimitsReader.read(provider, executable: executable,
                                                     environment: suppliedEnvironment ?? environment(for: provider, account: requestedAccount))
                ?? PlanLimitsReader.failure("The provider did not return usage data. The usage request may have failed or may be unsupported.")
            finishPlanLimits(provider, generation: generation, limits: limits)
        }
    }

    private func refreshZaiPlanLimits(force: Bool) {
        let consumers = enabledConsumers(of: .zai)
        for candidate in [ProviderKind.tivanoCode, .zcode] where !consumers.contains(candidate) {
            resetPlanLimits(candidate)
        }
        let apiKey = settings.presetAPIKey(.zai)
        guard !consumers.isEmpty, !apiKey.isEmpty else {
            resetPlanLimits(.tivanoCode)
            resetPlanLimits(.zcode)
            cancelZaiPlanLimitsRead()
            return
        }
        let requestKey = Self.zaiRequestKey(apiKey: apiKey)
        if zaiLimitReadTask != nil, zaiLimitReadKey == requestKey {
            for consumer in consumers where !loadingLimits.contains(consumer) {
                loadingLimits.insert(consumer)
            }
            return
        }
        if !force, zaiLimitReadKey == requestKey,
           let fetched = zaiLimitsFetchedAt, Date.now.timeIntervalSince(fetched) < 60,
           let cached = consumers.compactMap({ planLimits[$0] }).first {
            for consumer in consumers {
                if planLimits[consumer] != cached { planLimits[consumer] = cached }
                limitsFetchedAt[consumer] = fetched
            }
            return
        }
        if force, zaiLimitReadKey == requestKey,
           let cycleStart = activeRefreshCycleStart,
           let forcedAt = zaiLastForcedAt, forcedAt >= cycleStart {
            if let cached = consumers.compactMap({ planLimits[$0] }).first {
                for consumer in consumers where planLimits[consumer] != cached {
                    planLimits[consumer] = cached
                    limitsFetchedAt[consumer] = zaiLimitsFetchedAt
                }
            }
            return
        }
        let generation = UUID()
        zaiLimitReadGeneration = generation
        zaiLimitReadKey = requestKey
        zaiLimitReadTask?.cancel()
        zaiLimitsFetchedAt = nil
        if force {
            zaiLastForcedAt = .now
            ZaiAPI.invalidateSharedPlanLimits()
        }
        for consumer in consumers {
            limitsFetchedAt[consumer] = nil
            if !loadingLimits.contains(consumer) { loadingLimits.insert(consumer) }
        }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            guard zaiLimitReadGeneration == generation else { return }
            zaiLimitReadTask?.cancel()
            finishZaiPlanLimits(generation: generation,
                                limits: PlanLimitsReader.failure("The usage request timed out. Try again."))
        }
        zaiLimitReadTask = Task {
            defer { watchdog.cancel() }
            let limits = await PlanLimitsReader.read(preset: .zai, apiKey: apiKey)
                ?? PlanLimitsReader.failure("The provider did not return usage data. The usage request may have failed or may be unsupported.")
            finishZaiPlanLimits(generation: generation, limits: limits)
        }
    }

    private func finishZaiPlanLimits(generation: UUID, limits: PlanLimits) {
        guard zaiLimitReadGeneration == generation else { return }
        zaiLimitReadGeneration = nil
        zaiLimitReadTask = nil
        let consumers = enabledConsumers(of: .zai)
        for candidate in [ProviderKind.tivanoCode, .zcode] where !consumers.contains(candidate) {
            loadingLimits.remove(candidate)
            planLimits[candidate] = nil
            limitsFetchedAt[candidate] = nil
        }
        var resolved = limits
        if let fresh = resolved.resetCredits, fresh.credits.count < fresh.availableCount,
           let previous = ([ProviderKind.tivanoCode, .zcode].compactMap { planLimits[$0]?.resetCredits }).first,
           previous.availableCount == fresh.availableCount, previous.credits.count > fresh.credits.count {
            resolved.resetCredits = previous
        }
        let startedBeforeSpend = zaiLimitReadStaleGeneration == generation
        zaiLimitReadStaleGeneration = nil
        let fetchedAt: Date? = resolved.problem == nil && !startedBeforeSpend ? .now : nil
        zaiLimitsFetchedAt = fetchedAt
        for consumer in consumers {
            loadingLimits.remove(consumer)
            if planLimits[consumer] != resolved { planLimits[consumer] = resolved }
            limitsFetchedAt[consumer] = fetchedAt
        }
    }

    private func finishPlanLimits(_ provider: ProviderKind, generation: UUID, limits: PlanLimits) {
        guard limitReadGenerations[provider] == generation else { return }
        limitReadGenerations[provider] = nil
        limitReadTasks[provider] = nil
        if loadingLimits.contains(provider) { loadingLimits.remove(provider) }
        var limits = limits
        // A read that only counted the banked resets keeps the expiries the last read listed, while the count is unchanged.
        if let fresh = limits.resetCredits, fresh.credits.count < fresh.availableCount,
           let previous = planLimits[provider]?.resetCredits,
           previous.availableCount == fresh.availableCount, previous.credits.count > fresh.credits.count {
            limits.resetCredits = previous
        }
        if planLimits[provider] != limits { planLimits[provider] = limits }
        limitsFetchedAt[provider] = limits.problem == nil ? .now : nil
        if provider != .claude && !provider.isAPIKeyBased && provider != .zcode,
           limits.problemKind == .authentication,
           statuses[provider]?.isSignedIn == true {
            markAuthenticationExpired(for: provider, message: limits.problem)
        }
        if let account = accounts.activeAccount(for: provider) {
            accounts.receiveLimits(limits, for: account.id)
        }
    }

    /// Spends one of a provider's banked resets and re-reads its limits so the bars show the cleared window. Codex through its app-server, Z.ai through its reset-card endpoint.
    func consumeResetCredit(_ provider: ProviderKind, _ creditID: String?) async throws -> PlanLimits.ResetOutcome {
        redeemingReset = creditID ?? provider.rawValue
        defer { redeemingReset = nil }
        switch provider {
        case .codex:
            await LoginEnvironment.load()
            guard let executable = executable(for: .codex) else { throw ResetCreditError.codexUnavailable }
            let environment = environment(for: .codex)
            let outcome = try await CodexSession.consumeResetCredit(executable: executable, environment: environment, creditID: creditID)
            refreshPlanLimits(.codex, force: true)
            return outcome
        case .tivanoCode, .zcode:
            let apiKey = settings.presetAPIKey(.zai)
            guard !apiKey.isEmpty, let creditID else { throw ResetCreditError.unknownOutcome }
            let outcome = try await ZaiAPI.consumeResetCredit(apiKey: apiKey, creditID: creditID)
            refreshPlanLimits(provider, force: true)
            return outcome
        default:
            throw ResetCreditError.unknownOutcome
        }
    }

    /// Reads a pay-as-you-go provider's balance, at most once a minute after a successful
    /// read unless forced. Like the plan limits, the read runs on its own task, so closing
    /// the popover that asked for it cannot cancel it.
    func refreshCredits(_ provider: ProviderKind, force: Bool = false) {
        guard !CaptureRun.isEnabled else { return }
        if provider == .tivanoCode || provider == .dsh {
            refreshDeepSeekCredits(force: force)
            return
        }
        guard CreditsReader.exposesCredits(provider, endpoints: activeBYOKEndpoints()), !loadingCredits.contains(provider) else { return }
        // Command Code's key is the CLI's own login unless Settings holds one.
        let apiKey: String = switch provider {
        case .commandcode: CommandCodeAPI.apiKey(environment: environment(for: .commandcode)) ?? ""
        default: settings.apiKey(for: provider)
        }
        guard !apiKey.isEmpty else {
            if credits[provider] != nil { credits[provider] = nil }
            creditsFetchedAt[provider] = nil
            return
        }
        if !force, let fetched = creditsFetchedAt[provider], Date.now.timeIntervalSince(fetched) < 60 { return }
        loadingCredits.insert(provider)
        Task {
            let balance = await CreditsReader.read(provider, apiKey: apiKey)
            loadingCredits.remove(provider)
            guard let balance else { return }
            if credits[provider] != balance { credits[provider] = balance }
            creditsFetchedAt[provider] = .now
        }
    }

    private func refreshDeepSeekCredits(force: Bool) {
        let consumers = enabledConsumers(of: .deepseek)
        for candidate in [ProviderKind.tivanoCode, .dsh] where !consumers.contains(candidate) {
            clearSingleCredits(candidate)
        }
        let apiKey = settings.presetAPIKey(.deepseek)
        guard !consumers.isEmpty, !apiKey.isEmpty else {
            clearSingleCredits(.tivanoCode)
            clearSingleCredits(.dsh)
            cancelDeepSeekCreditsRead()
            return
        }
        if deepSeekCreditReadTask != nil, deepSeekCreditReadKey == apiKey {
            for consumer in consumers where !loadingCredits.contains(consumer) {
                loadingCredits.insert(consumer)
            }
            return
        }
        if !force, deepSeekCreditReadKey == apiKey,
           let fetched = deepSeekCreditsFetchedAt, Date.now.timeIntervalSince(fetched) < 60,
           let cached = consumers.compactMap({ credits[$0] }).first {
            for consumer in consumers {
                if credits[consumer] != cached { credits[consumer] = cached }
                creditsFetchedAt[consumer] = fetched
            }
            return
        }
        if force, deepSeekCreditReadKey == apiKey,
           let cycleStart = activeRefreshCycleStart,
           let forcedAt = deepSeekLastForcedAt, forcedAt >= cycleStart {
            if let cached = consumers.compactMap({ credits[$0] }).first {
                for consumer in consumers where credits[consumer] != cached {
                    credits[consumer] = cached
                    creditsFetchedAt[consumer] = deepSeekCreditsFetchedAt
                }
            }
            return
        }
        let generation = UUID()
        deepSeekCreditReadGeneration = generation
        deepSeekCreditReadKey = apiKey
        deepSeekCreditReadTask?.cancel()
        deepSeekCreditsFetchedAt = nil
        if force {
            deepSeekLastForcedAt = .now
            DeepSeekAPI.invalidateSharedBalance()
        }
        for consumer in consumers {
            creditsFetchedAt[consumer] = nil
            if !loadingCredits.contains(consumer) { loadingCredits.insert(consumer) }
        }
        deepSeekCreditReadTask = Task {
            let balance = await CreditsReader.read(preset: .deepseek, apiKey: apiKey)
            guard deepSeekCreditReadGeneration == generation else { return }
            deepSeekCreditReadGeneration = nil
            deepSeekCreditReadTask = nil
            let currentConsumers = enabledConsumers(of: .deepseek)
            for candidate in [ProviderKind.tivanoCode, .dsh] where !currentConsumers.contains(candidate) {
                loadingCredits.remove(candidate)
                if credits[candidate] != nil { credits[candidate] = nil }
                creditsFetchedAt[candidate] = nil
            }
            guard let balance else {
                for consumer in currentConsumers { loadingCredits.remove(consumer) }
                return
            }
            let startedBeforeSpend = deepSeekCreditReadStaleGeneration == generation
            deepSeekCreditReadStaleGeneration = nil
            let now: Date? = startedBeforeSpend ? nil : Date.now
            deepSeekCreditsFetchedAt = now
            for consumer in currentConsumers {
                loadingCredits.remove(consumer)
                if credits[consumer] != balance { credits[consumer] = balance }
                creditsFetchedAt[consumer] = now
            }
        }
    }

    /// A turn just spent tokens, so the cached balance is older than the spend. The next
    /// look reads the API again instead of handing back the number from before the turn.
    func invalidateCredits(_ provider: ProviderKind) {
        if provider == .commandcode { CommandCodeAPI.invalidateSharedCredits() }
        if provider == .tivanoCode || provider == .dsh {
            guard CreditsReader.exposesCredits(provider, endpoints: activeBYOKEndpoints()) else { return }
            DeepSeekAPI.invalidateSharedBalance()
            deepSeekCreditReadStaleGeneration = deepSeekCreditReadGeneration
            deepSeekCreditsFetchedAt = nil
            creditsFetchedAt[.tivanoCode] = nil
            creditsFetchedAt[.dsh] = nil
            return
        }
        guard CreditsReader.exposesCredits(provider, endpoints: activeBYOKEndpoints()) else { return }
        creditsFetchedAt[provider] = nil
    }

    /// A turn just spent credits, so the cached plan windows are older than the spend.
    /// The next look reads the API again instead of handing back the numbers from
    /// before the turn.
    func invalidatePlanLimits(_ provider: ProviderKind) {
        if provider == .commandcode { CommandCodeAPI.invalidateSharedCredits() }
        if provider == .tivanoCode || provider == .zcode {
            guard PlanLimitsReader.exposesLimits(provider, endpoints: activeBYOKEndpoints()) else { return }
            ZaiAPI.invalidateSharedPlanLimits()
            zaiLimitReadStaleGeneration = zaiLimitReadGeneration
            zaiLimitsFetchedAt = nil
            limitsFetchedAt[.tivanoCode] = nil
            limitsFetchedAt[.zcode] = nil
            return
        }
        guard provider.isAPIKeyBased, PlanLimitsReader.exposesLimits(provider, endpoints: activeBYOKEndpoints()) else { return }
        limitsFetchedAt[provider] = nil
    }

    func updateCatalog(_ list: [ModelOption], for provider: ProviderKind) {
        // Claude's live list refines the seed rather than replacing it: threads, pairs and
        // the chip name the seed's ids (`opus`, the Fable row), and a handshake that lists
        // the models another way left them as raw ids with one reasoning level; an ACP session's
        // list keeps the scales the probe walked, see `mergedACPCatalog`.
        let list = switch provider {
        case .claude: Self.mergedClaudeCatalog(list)
        // MiniMax supplies complete snapshots; an empty current scale revokes old values.
        case .minimaxCode: list
        // Pi lists every model once per account route; the first route stands for the model.
        case .pi: ModelFamilies.mergedRoutes(list)
        case .tivanoCode: ModelFamilies.collapsed(list)
        case _ where provider.namesModelVariants: Self.mergedACPCatalog(ModelFamilies.collapsed(list), over: catalogs[provider] ?? [], provider: provider)
        case _ where provider.usesACP: Self.mergedACPCatalog(list, over: catalogs[provider] ?? [], provider: provider)
        default: list
        }
        // A delivered list retires an earlier load failure: the error and its Retry
        // belong to a refresh that produced nothing, which this list just disproved.
        if !list.isEmpty, var status = statuses[provider], status.catalogError != nil {
            status.catalogError = nil
            setStatus(status, for: provider)
        }
        guard (!list.isEmpty || provider == .minimaxCode), list != catalogs[provider] else { return }
        catalogs[provider] = list
        if provider.namesModelVariants || provider == .dsh || provider == .tivanoCode { settings.adoptModelFamilies(list, for: provider) }
        guard !CaptureRun.isEnabled else { return }
        catalogsVersion &+= 1
        scheduleCatalogPersist()
    }

    static func commandKey(_ provider: ProviderKind, directory: String) -> String {
        provider.rawValue + "\n" + directory
    }

    func updateCommands(_ list: [SlashCommand], for provider: ProviderKind, directory: String) {
        let key = Self.commandKey(provider, directory: directory)
        var updatedCommands = commands
        var updatedErrors = commandErrors
        if updatedCommands[key] == nil, updatedCommands.count >= 32,
           let oldest = commandsFetchedAt.min(by: { $0.value < $1.value })?.key {
            updatedCommands[oldest] = nil
            commandsFetchedAt[oldest] = nil
            updatedErrors[oldest] = nil
        }
        updatedCommands[key] = list
        updatedErrors[key] = nil
        if commands != updatedCommands { commands = updatedCommands }
        commandsFetchedAt[key] = .now
        if commandErrors != updatedErrors { commandErrors = updatedErrors }
    }

    func recordCommand(_ name: String, for provider: ProviderKind) {
        var recent = recentCommands[provider.rawValue] ?? []
        recent.removeAll { $0 == name }
        recent.insert(name, at: 0)
        let updated = Array(recent.prefix(100))
        if recentCommands[provider.rawValue] != updated { recentCommands[provider.rawValue] = updated }
        (CaptureRun.defaults ?? .standard).set(recentCommands, forKey: "recentSlashCommands")
    }

    /// `force` asks again whatever the list's age: the retry after a failed load.
    func loadCommands(_ provider: ProviderKind, directory: String, force: Bool = false) async {
        // Claude commands arrive with a user-started session, without a discovery handshake.
        guard !CaptureRun.isEnabled, provider == .codex else { return }
        let key = Self.commandKey(provider, directory: directory)
        if let task = commandLoads[key] { await task.value; return }
        if !force, let fetched = commandsFetchedAt[key], Date.now.timeIntervalSince(fetched) < Self.commandFreshness { return }
        guard let executable = executable(for: provider) else { return }
        let environment = environment(for: provider)
        let task = Task {
            do {
                let directoryURL = URL(fileURLWithPath: directory)
                let list = try await CodexSession.listCommands(executable: executable, directory: directoryURL, environment: environment)
                updateCommands(list, for: provider, directory: directory)
            } catch {
                var updatedErrors = commandErrors
                if updatedErrors.count >= 32 { updatedErrors.removeAll(keepingCapacity: true) }
                updatedErrors[key] = error.localizedDescription
                if commandErrors != updatedErrors { commandErrors = updatedErrors }
            }
        }
        commandLoads[key] = task
        await task.value
        commandLoads[key] = nil
    }

    // MARK: - Probes

    private static func version(_ executable: URL, _ environment: [String: String]) async -> String? {
        guard let result = try? await Shell.run(executable, ["--version"], environment: environment, timeout: 20),
              result.succeeded else { return nil }
        let text = TextCleanup.stripANSI(result.output + result.errorOutput)
        if let match = text.firstMatch(of: #/\d+\.\d+(?:\.\d+)?(?:[-.][0-9A-Za-z]+)?/#) {
            return String(match.output)
        }
        return nil
    }

    private static var claudeIdentityCache: [UUID: (configDirectory: String, identity: ClaudeAccountIdentity, verifiedAt: Date)] = [:]
    private static var claudeIdentityProbes: [UUID: Task<ClaudeAccountIdentity, Error>] = [:]
    private static let claudeIdentityReuse: TimeInterval = 300

    static func forgetClaudeIdentity(_ accountID: UUID) {
        claudeIdentityCache.removeValue(forKey: accountID)
        claudeIdentityProbes.removeValue(forKey: accountID)
    }

    /// Claude Code owns token validation and refresh. Its auth status and profile metadata
    /// identify the isolated login without blocking an expired token before the CLI can refresh it.
    static func claudeIdentity(executable: URL, environment: [String: String], directory: URL, signingInAccountID: UUID? = nil, reusingFor accountID: UUID? = nil) async throws -> ClaudeAccountIdentity {
        guard await claudeAccountAllowsProbe(environment: environment, signingInAccountID: signingInAccountID) else {
            throw ClaudeAccountValidationError.verificationFailed
        }
        try await rejectClaudeAuthenticationOverrides(environment: environment, directory: directory)
        guard let accountID else {
            return try await probeClaudeIdentity(executable: executable, environment: environment, directory: directory)
        }
        // `claude auth status` costs a CLI launch per call. Tivano's sign-in forgets the cached
        // answer; a login from elsewhere rewrites the profile's oauthAccount, which must still match.
        let configDirectory = environment["CLAUDE_CONFIG_DIR"] ?? ""
        if let cached = claudeIdentityCache[accountID], cached.configDirectory == configDirectory,
           Date.now.timeIntervalSince(cached.verifiedAt) < claudeIdentityReuse {
            let home = ProviderAccountStore.defaultClaudeHome(environment: environment)
            let isDefault = environment["CLAUDE_CONFIG_DIR"].map { $0.isEmpty } ?? true
            if let metadata = await ProviderAccountStore.readClaudeIdentity(home: home, isDefault: isDefault),
               let current = claudeIdentityCache[accountID],
               current.configDirectory == configDirectory,
               current.identity == cached.identity,
               Date.now.timeIntervalSince(current.verifiedAt) < claudeIdentityReuse,
               metadata["accountUuid"]?.string == current.identity.accountID,
               metadata["organizationUuid"]?.string == current.identity.organizationID,
               metadata["emailAddress"]?.string?.lowercased() == current.identity.email.lowercased() {
                return current.identity
            }
        }
        if let task = claudeIdentityProbes[accountID] { return try await task.value }
        let task = Task {
            try await probeClaudeIdentity(executable: executable, environment: environment, directory: directory)
        }
        claudeIdentityProbes[accountID] = task
        defer {
            if claudeIdentityProbes[accountID] == task { claudeIdentityProbes.removeValue(forKey: accountID) }
        }
        let identity = try await task.value
        if claudeIdentityProbes[accountID] == task {
            claudeIdentityCache[accountID] = (configDirectory, identity, .now)
        }
        return identity
    }

    @concurrent
    private nonisolated static func probeClaudeIdentity(executable: URL, environment: [String: String], directory: URL) async throws -> ClaudeAccountIdentity {
        let result: ShellResult
        do {
            result = try await Shell.run(executable, ["--setting-sources", "user,project,local", "auth", "status"],
                                         in: directory, environment: environment, timeout: 20)
        } catch { throw ClaudeAccountValidationError.verificationFailed }
        guard result.succeeded, let status = JSONValue.parse(result.stdout),
              status["loggedIn"]?.bool == true, status["authMethod"]?.string == "claude.ai" else {
            throw ClaudeAccountValidationError.authentication
        }
        let configured = ProviderAccountStore.defaultClaudeHome(environment: environment)
        guard status["configDirectory"]?.string == configured else { throw ClaudeAccountValidationError.settingsConflict }
        let defaultMetadata = environment["CLAUDE_CONFIG_DIR"].map { $0.isEmpty } ?? true
        guard let metadata = ProviderAccountStore.claudeIdentity(home: configured, isDefault: defaultMetadata),
              let accountID = metadata["accountUuid"]?.string, !accountID.isEmpty,
              let organizationID = metadata["organizationUuid"]?.string, !organizationID.isEmpty,
              let email = status["email"]?.string, !email.isEmpty else {
            throw ClaudeAccountValidationError.identityUnavailable
        }
        guard status["orgId"]?.string == organizationID,
              metadata["emailAddress"]?.string?.lowercased() == email.lowercased() else {
            throw ClaudeAccountValidationError.identityChanged
        }
        return ClaudeAccountIdentity(accountID: accountID, organizationID: organizationID, email: email)
    }

    @concurrent
    private nonisolated static func rejectClaudeAuthenticationOverrides(environment: [String: String], directory: URL) async throws {
        func conflicts(_ key: String, _ value: String) -> Bool {
            guard !value.isEmpty else { return false }
            if ["CLAUDE_CONFIG_DIR", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"].contains(key) { return value != environment[key] }
            return ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS",
                    "_CLAUDE_CODE_ASSUME_FIRST_PARTY_BASE_URL", "CLAUDE_CODE_SESSION_ACCESS_TOKEN",
                    "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR", "CLAUDE_CODE_WEBSOCKET_AUTH_FILE_DESCRIPTOR"].contains(key)
                || key.hasPrefix("CLAUDE_CODE_OAUTH") || key.hasPrefix("CLAUDE_CODE_USE_")
        }
        guard !environment.contains(where: { conflicts($0.key, $0.value) }) else { throw ClaudeAccountValidationError.settingsConflict }
        var files = [URL(fileURLWithPath: ProviderAccountStore.defaultClaudeHome(environment: environment)).appendingPathComponent("settings.json")]
        var current = directory.standardizedFileURL
        while true {
            files.append(current.appendingPathComponent(".claude/settings.json"))
            files.append(current.appendingPathComponent(".claude/settings.local.json"))
            let parent = current.deletingLastPathComponent()
            if parent == current { break }
            current = parent
        }
        let managed = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode")
        files.append(managed.appendingPathComponent("managed-settings.json"))
        let fragments = managed.appendingPathComponent("managed-settings.d")
        if FileManager.default.fileExists(atPath: fragments.path) {
            guard let children = try? FileManager.default.contentsOfDirectory(at: fragments, includingPropertiesForKeys: nil) else {
                throw ClaudeAccountValidationError.settingsConflict
            }
            files += children.filter { $0.pathExtension == "json" }
        }
        for file in Set(files) where FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file), let root = JSONValue.parse(data), root.object != nil else {
                throw ClaudeAccountValidationError.settingsConflict
            }
            if ["apiKeyHelper", "proxyAuthHelper", "awsCredentialExport", "awsAuthRefresh", "gcpAuthRefresh"].contains(where: { root[$0]?.string?.isEmpty == false }) {
                throw ClaudeAccountValidationError.settingsConflict
            }
            if let method = root["forceLoginMethod"]?.string, method != "claudeai" { throw ClaudeAccountValidationError.settingsConflict }
            if let values = root["env"]?.object,
               values.contains(where: { conflicts($0.key, $0.value.string ?? "") }) {
                throw ClaudeAccountValidationError.settingsConflict
            }
        }
    }

    private static func claudeAccountAllowsProbe(environment: [String: String], signingInAccountID: UUID? = nil) async -> Bool {
        guard !CaptureRun.isEnabled else { return false }
        let managed = environment["CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"] == "1"
        let book = await ProviderAccountStore.loadAsync()
        let account = book.accounts.first {
            $0.provider == .claude && (managed ? $0.home == environment["CLAUDE_CONFIG_DIR"] : $0.isDefault)
        }
        guard !managed || account != nil else { return false }
        if let id = signingInAccountID {
            return managed && account?.id == id && account?.isDefault == false
                && account?.home == environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
                && ProviderAccounts.isSigningInExclusively(id)
        }
        return account?.requiresClaudeActivation != true && account?.requiresClaudeCleanup != true
    }

    static func auth(_ provider: ProviderKind, _ executable: URL, _ environment: [String: String], version: String? = nil) async -> ProviderStatus.Auth {
        switch provider {
        case .codex:
            guard let result = try? await Shell.run(executable, ["login", "status"], environment: environment, timeout: 20) else {
                return .unknown
            }
            let text = result.output + result.errorOutput
            // Codex 0.164 reports an API key as "API key configured - …" instead of "Logged in using an API key".
            let signedIn = text.localizedCaseInsensitiveContains("logged in") || text.localizedCaseInsensitiveContains("api key configured")
            return result.succeeded && signedIn ? .signedIn(nil) : .signedOut
        case .claude:
            guard await claudeAccountAllowsProbe(environment: environment) else { return .unknown }
            guard let result = try? await Shell.run(executable, ["auth", "status"], environment: environment, timeout: 20),
                  let json = JSONValue.parse(TextCleanup.stripANSI(result.output)) else { return .unknown }
            if environment["CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"] == "1" {
                guard json["authMethod"]?.string == "claude.ai",
                      json["configDirectory"]?.string == environment["CLAUDE_CONFIG_DIR"] else { return .signedOut }
            }
            return json["loggedIn"]?.bool == true ? .signedIn(json["email"]?.string) : .signedOut
        case .devin:
            guard let result = try? await Shell.run(executable, ["auth", "status"], environment: environment, timeout: 20) else {
                return .unknown
            }
            let text = TextCleanup.stripANSI(result.output + result.errorOutput)
            if text.localizedCaseInsensitiveContains("not logged in") { return .signedOut }
            guard text.localizedCaseInsensitiveContains("logged in") else { return .unknown }
            return .signedIn(Self.devinAccount(from: text))
        case .antigravity:
            return await AntigravitySession.authStatus(executable: executable, environment: environment)
        case .copilot:
            return await CopilotSession.authStatus(executable: executable, environment: environment)
        case .commandcode:
            return await CommandCodeAPI.authStatus(executable: executable, environment: environment)
        case .pi:
            return await PiCLI.authStatus(executable: executable, environment: environment)
        case .omp:
            return await OmpCLI.authStatus(executable: executable, environment: environment)
        case .kimi:
            return await ACPSession.authStatus(provider: provider, executable: executable, environment: environment)
        case .dsh:
            if DshCLI.hasAccountLogin(environment: environment) {
                return .signedIn(AppText.localized("DeepSeek account"))
            }
            return (environment["DEEPSEEK_API_KEY"] ?? "").isEmpty ? .signedOut : .signedIn(AppText.localized("API key"))
        case .opencode:
            guard let result = try? await Shell.run(executable, ["auth", "list"], environment: environment, timeout: 20) else { return .unknown }
            guard result.succeeded else { return .unknown }
            let credentials = Self.opencodeCredentialNames(from: result.output + result.errorOutput)
            if let name = credentials.first { return .signedIn(name) }
            return .signedOut
        case .grok:
            return await grokAuth(executable: executable, environment: environment, version: version)
        case .tivanoCode, .minimaxCode, .zcode:
            return .unknown
        }
    }

    /// 1.x answers from `auth.json` without a launch (it has no `whoami` and would treat the word
    /// as a prompt). 2.x keeps its own sign-in and does not use a 1.x `auth.json` entry (`2.0.6`
    /// right after the channel switch reports `Not logged in`), so its `whoami` decides.
    @concurrent
    private nonisolated static func grokAuth(executable: URL, environment: [String: String], version: String?) async -> ProviderStatus.Auth {
        let hasAPIKey = [environment["XAI_API_KEY"], ProcessInfo.processInfo.environment["XAI_API_KEY"]]
            .contains { $0?.trimmed.isEmpty == false }
        let unified: Bool
        if let major = version.flatMap({ Int($0.prefix(while: \.isNumber)) }) {
            unified = major >= 2
        } else if let probe = try? await Shell.run(executable, ["--version"], environment: environment, timeout: 20),
                  probe.succeeded {
            unified = isGrokBuildUnified(version: probe.output)
        } else {
            // A 2.x whose version cannot be read must not show a leftover 1.x auth.json sign-in.
            return .unknown
        }
        if unified {
            // The JSON is on stdout; a warning on stderr must not spoil it.
            guard let result = try? await Shell.run(executable, ["whoami", "--format", "json"], environment: environment, timeout: 20),
                  let decided = grokWhoami(TextCleanup.stripANSI(result.output))
                      ?? grokWhoami(TextCleanup.stripANSI(result.output + result.errorOutput)) else { return .unknown }
            return decided.signedIn ? .signedIn(decided.account) : (hasAPIKey ? .signedIn(AppText.localized("API key")) : .signedOut)
        }
        let url: URL
        if let customHome = environment["GROK_HOME"]?.trimmed, !customHome.isEmpty {
            url = URL(fileURLWithPath: (customHome as NSString).expandingTildeInPath).appendingPathComponent("auth.json")
        } else {
            url = URL(fileURLWithPath: (LoginEnvironment.homeDirectory as NSString).appendingPathComponent(".grok/auth.json"))
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            return hasAPIKey ? .signedIn(AppText.localized("API key")) : .signedOut
        }
        guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unknown
        }
        let entries = root.values.compactMap { $0 as? [String: Any] }
        if let email = entries.lazy.compactMap({ $0["email"] as? String }).first(where: { !$0.isEmpty }) {
            return .signedIn(email)
        }
        if let name = entries.lazy.compactMap({ $0["first_name"] as? String }).first(where: { !$0.isEmpty }) {
            return .signedIn(name)
        }
        if !entries.isEmpty { return .signedIn(nil) }
        // A file without account entries (such as `{}`) still allows an API key.
        return hasAPIKey ? .signedIn(AppText.localized("API key")) : .signedOut
    }

    /// `grok 2.0.6 (945b2101f8a1, public 1.0.97) [unified]`: the unified CLI. "If the version
    /// starts with `2.`, you're on the new CLI" (https://docs.grok.com/build/whats-new).
    nonisolated static func isGrokBuildUnified(version output: String) -> Bool {
        guard let match = output.firstMatch(of: #/grok (\d+)\.\d+/#), let major = Int(match.output.1) else { return false }
        return major >= 2
    }

    /// Parses `grok whoami --format json` (or plain `grok whoami`, which follows Cursor's `agent status`).
    /// 2.0.6 when signed out prints `{"status": "unauthenticated", "isAuthenticated": false, "hasAccessToken": false, "hasRefreshToken": false, "message": "Not logged in"}`;
    /// signed in, `{"status": "authenticated", "isAuthenticated": true, ..., "userInfo": {"email": …, "userId": …, "firstName": …}}`.
    nonisolated static func grokWhoami(_ output: String) -> (signedIn: Bool, account: String?)? {
        if let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
           let signedIn = json["isAuthenticated"] as? Bool {
            guard signedIn else { return (false, nil) }
            let candidates: [String?] = [
                (json["userInfo"] as? [String: Any])?["email"] as? String,
                json["email"] as? String,
                json["userEmail"] as? String,
                (json["user"] as? [String: Any])?["email"] as? String,
                json["name"] as? String,
            ]
            if let account = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                return (true, account)
            }
            if let message = json["message"] as? String,
               let match = message.firstMatch(of: #/(?:Logged|Signed) in as (\S+)/#) {
                return (true, String(match.output.1))
            }
            return (true, nil)
        }
        let lower = output.lowercased()
        if lower.contains("not logged in") || lower.contains("not signed in") {
            return (false, nil)
        }
        if let match = output.firstMatch(of: #/(?:Logged|Signed) in as (\S+)/#) {
            return (true, String(match.output.1))
        }
        return nil
    }

    /// A Grok CLI older than the unified 2.x one, from `ProviderStatus.version` ("1.0.92").
    nonisolated static func isLegacyGrokBuild(version: String?) -> Bool {
        guard let major = version.flatMap({ Int($0.prefix(while: \.isNumber)) }) else { return false }
        return major < 2
    }

    // Accept legacy ● credential lines and V2 provider / credential / source table rows.
    static func opencodeCredentialNames(from output: String) -> [String] {
        let text = TextCleanup.stripANSI(output)
        let border = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "│┃"))
        var inLegacyEnvironment = false
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: border)
            if !trimmed.hasPrefix("\u{25CF}") {
                let columns = trimmed.replacingOccurrences(of: #"\s{2,}|\t+"#, with: "\t", options: .regularExpression)
                    .components(separatedBy: "\t")
                if columns.count == 3, columns.allSatisfy({ !$0.isEmpty }) {
                    return columns[2].lowercased() == "stored" ? columns[0] : nil
                }
            }
            if line.contains("Environment") { inLegacyEnvironment = true }
            guard !inLegacyEnvironment, trimmed.hasPrefix("\u{25CF}") else { return nil }
            var name = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            for suffix in [" api", " oauth"] where name.lowercased().hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
            }
            return name.isEmpty ? nil : name
        }
    }

    /// The `Name:` line of `devin auth status`, so Settings reads "Signed in as …".
    private static func devinAccount(from text: String) -> String? {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmed
            guard trimmed.lowercased().hasPrefix("name:") else { continue }
            let name = trimmed.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        return nil
    }
}
