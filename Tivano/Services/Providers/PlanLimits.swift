import Foundation
import Synchronization

/// A provider's subscription limits: each rolling window, how much of it is used and when it resets.
/// `Window.percent` stores the consumed percentage (`0...100`) internally, while UI displays remaining headroom.
struct PlanLimits: Sendable, Equatable {
    struct Window: Sendable, Equatable, Identifiable {
        enum Kind: Sendable, Equatable {
            case quota
            case credits(remaining: Int)
        }

        var id: String
        var title: String
        var percent: Double
        var resetsAt: Date?
        var detail: String? = nil
        var kind: Kind = .quota

        var remainingFraction: Double {
            guard !percent.isNaN else { return 0 }
            return min(max(1 - percent / 100, 0), 1)
        }

        var remainingPercent: Double {
            remainingFraction * 100
        }

        var isIdle: Bool {
            kind == .quota && !id.contains("extra") && resetsAt == nil && !percent.isNaN && percent <= 0
        }

        var remainingPercentText: String {
            Self.compactRemainingPercentText(remainingFraction: remainingFraction)
        }

        static func compactRemainingPercentText(remainingFraction: Double) -> String {
            let clamped = remainingFraction.isNaN ? 0 : min(max(remainingFraction, 0), 1)
            if clamped > 0.0 && clamped < 0.01 {
                return "<1%"
            }
            return "\(Int((clamped * 100.0).rounded()))%"
        }
    }

    var planName: String?
    var windows: [Window]
    var resetCredits: ResetCredits? = nil
    /// Why the read filled no windows, in the provider's own words; shown in place of the bars so an expired login never reads as an unchanged number.
    var problem: String? = nil
    enum ProblemKind: Sendable, Equatable { case authentication, unavailable, noWindows }
    var problemKind: ProblemKind? = nil

    /// One reset Codex has banked for the account. `title` and `detail` are the app-server's own words when it gives any.
    struct ResetCredit: Sendable, Equatable, Identifiable {
        var id: String
        var title: String?
        var detail: String?
        var expiresAt: Date?
    }

    /// Codex only: resets the account has banked, each spendable to clear the active windows. `credits` can be shorter than `availableCount` when the app-server reported only a total.
    struct ResetCredits: Sendable, Equatable {
        var availableCount: Int
        var credits: [ResetCredit]
    }

    /// What the app-server answered when a reset was spent.
    enum ResetOutcome: String, Sendable, Equatable {
        case reset, nothingToReset, noCredit, alreadyRedeemed

        var message: String {
            switch self {
            case .reset: "Usage was reset."
            case .nothingToReset: "There was no active usage to reset."
            case .noCredit: "No banked resets are left."
            case .alreadyRedeemed: "That reset was already used."
            }
        }
    }
}

/// Why a banked reset could not be spent.
enum ResetCreditError: LocalizedError {
    case codexUnavailable
    case unknownOutcome
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .codexUnavailable: AppText.localized("Codex CLI not found.")
        case .unknownOutcome: AppText.localized("Codex returned an unknown reset result.")
        case .rejected(let message): message
        }
    }
}

@MainActor
enum PlanLimitsReader {
    /// Resolves the preset-backed API-key account whose usage windows back `(provider, model)`, if any.
    static func limitsPreset(
        for provider: ProviderKind,
        model: String? = nil,
        endpoints: [BYOKEndpoint] = BYOKCatalog.defaultEndpoints()
    ) -> BuiltInPresetKind? {
        switch provider {
        case .zcode:
            return .zai
        case .tivanoCode:
            return tivanoCodeMatchesPreset(.zai, model: model, endpoints: endpoints) ? .zai : nil
        default:
            return nil
        }
    }

    /// Codex, Claude, Antigravity, Copilot, Command Code, ZCode, and Tivano Code (`.zai` preset) report plan limits.
    static func exposesLimits(
        _ provider: ProviderKind,
        model: String? = nil,
        endpoints: [BYOKEndpoint] = BYOKCatalog.defaultEndpoints()
    ) -> Bool {
        if limitsPreset(for: provider, model: model, endpoints: endpoints) != nil {
            return true
        }
        switch provider {
        case .codex, .claude, .antigravity, .copilot, .commandcode:
            return true
        default:
            return false
        }
    }

    private static func tivanoCodeMatchesPreset(
        _ preset: BuiltInPresetKind,
        model: String?,
        endpoints: [BYOKEndpoint]
    ) -> Bool {
        let pool = endpoints.isEmpty ? BYOKCatalog.defaultEndpoints() : endpoints
        func matches(_ endpoint: BYOKEndpoint) -> Bool {
            endpoint.isEnabled && (endpoint.presetKind == preset || (endpoint.presetKind == nil && endpoint.id == preset.rawValue))
        }
        let trimmed = model?.trimmed ?? ""
        if trimmed.isEmpty || trimmed == "\(preset.rawValue)/" {
            return pool.contains(where: matches)
        }
        let endpointID: String?
        if let parsed = BYOKModelRef.parse(trimmed) {
            endpointID = parsed.endpointID
        } else if trimmed.hasSuffix("/") {
            let prefix = String(trimmed.dropLast())
            endpointID = (!prefix.isEmpty && !prefix.contains("/")) ? prefix : nil
        } else if let legacy = pool.first(where: { $0.isEnabled && $0.models.contains(where: { $0.id == trimmed }) }) {
            // A legacy bare model ID from an older thread names a model an endpoint lists.
            endpointID = legacy.id
        } else {
            endpointID = nil
        }
        guard let endpointID, let endpoint = pool.first(where: { $0.id == endpointID }) else {
            return false
        }
        return matches(endpoint)
    }

    static func read(_ provider: ProviderKind, executable: URL, environment: [String: String]) async -> PlanLimits? {
        do {
            let limits: PlanLimits? = switch provider {
            case .codex: try await CodexSession.readPlanLimits(executable: executable, environment: environment)
            case .claude: await readClaude(executable: executable, environment: environment)
            case .antigravity: try await AntigravitySession.readPlanLimits(executable: executable, environment: environment)
            case .copilot: try await CopilotSession.readPlanLimits(executable: executable, environment: environment)
            case .commandcode: await CommandCodeAPI.planLimits(environment: environment)
            case .pi, .omp, .opencode, .grok, .tivanoCode, .devin, .kimi, .dsh, .minimaxCode, .zcode: nil
            }
            return classified(limits)
        } catch {
            return failure(error.localizedDescription)
        }
    }

    /// API-key subscriptions read their windows from the preset account's API instead of a CLI.
    static func read(preset: BuiltInPresetKind, apiKey: String) async -> PlanLimits? {
        switch preset {
        case .zai: classified(await ZaiAPI.planLimits(apiKey: apiKey))
        default: nil
        }
    }

    /// API-key subscriptions read their windows from the API instead of a CLI.
    static func read(_ provider: ProviderKind, apiKey: String) async -> PlanLimits? {
        switch provider {
        case .tivanoCode, .zcode: await read(preset: .zai, apiKey: apiKey)
        default: nil
        }
    }

    static func failure(_ message: String, kind: PlanLimits.ProblemKind? = nil) -> PlanLimits {
        let text = message.lowercased()
        // Legacy readers return prose, not a typed error. Only explicit authentication
        // failures warrant login; forbidden, unavailable and empty results do not.
        let authentication = ["not logged in", "not signed in", "authentication required", "unauthorized", "token expired", "token has expired", "login has expired", "token_expired", "invalid access token"].contains { text.contains($0) }
        return PlanLimits(planName: nil, windows: [], problem: message,
                          problemKind: kind ?? (authentication ? .authentication : .unavailable))
    }

    private static func classified(_ limits: PlanLimits?) -> PlanLimits {
        guard var limits else {
            return failure("The provider did not return usage data. The usage request may have failed or may be unsupported.")
        }
        if let problem = limits.problem, limits.problemKind == nil {
            limits.problemKind = problem == "Codex reported no usage windows for this account." ? .noWindows : failure(problem).problemKind
        } else if limits.problem == nil, limits.windows.isEmpty {
            limits.problem = "The provider reported no usage windows for this account."
            limits.problemKind = .noWindows
        }
        return limits
    }

    nonisolated static func windowTitle(minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "Usage limit" }
        switch minutes {
        case 300: return "5-hour limit"
        case 1_440: return "Daily"
        case 10_080: return "Weekly"
        case 40_320...44_640: return "Monthly"
        default:
            return minutes % 1_440 == 0
                ? String(format: AppText.localized("%lld-day limit"), minutes / 1_440)
                : String(format: AppText.localized("%lld-hour limit"), max(1, minutes / 60))
        }
    }

    nonisolated static func planName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }

    /// Codex's plan names the way OpenAI sells them. The `pro` account type is the $200 Pro
    /// tier, whose limits are 20x Plus's, and `prolite` is its $100 sibling at 5x (the ChatGPT
    /// help article names them "Pro $200 (Pro 20x)" and "Pro $100"); plan types only Codex
    /// spells get the wording its own CLI uses. Anything else falls back to `planName(_:)`.
    nonisolated static func codexPlanName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.trimmed.lowercased() {
        case "pro": return "Pro 20x"
        case "prolite", "pro lite": return "Pro 5x"
        case "ent26", "hc": return "Enterprise"
        case "self_serve_business_prolite": return "Business Premium"
        case "self_serve_business_usage_based": return "Business"
        case "enterprise_cbp_automation": return "Enterprise (Automation)"
        case "enterprise_cbp_usage_based": return "Enterprise"
        case "education": return "Edu"
        case "edu_plus": return "Edu Plus"
        case "edu_pro": return "Edu Pro"
        default: return planName(raw)
        }
    }

    // MARK: - Claude

    private nonisolated static let tierMultiplierRegex = try! NSRegularExpression(pattern: #"\d+x"#)
    private nonisolated static let fractionalSecondsRegex = try! NSRegularExpression(pattern: #"\.\d+"#)

    /// Reads existing credentials and usage only. Normal Claude sessions own token refresh.
    static func readClaude(executable: URL, environment: [String: String]) async -> PlanLimits? {
        guard !CaptureRun.isEnabled else { return nil }
        let managed = environment["CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST"] == "1"
        let account = ProviderAccountStore.load().accounts.first {
            $0.provider == .claude && (managed ? $0.home == environment["CLAUDE_CONFIG_DIR"] : $0.isDefault)
        }
        guard !managed || account != nil,
              account?.requiresClaudeActivation != true,
              account?.requiresClaudeCleanup != true else { return nil }
        let accountID: UUID?
        do { accountID = try ProviderAccounts.beginClaudeCredentialRead(environment: environment) }
        catch { return failure(ProviderAccounts.safeClaudeError(error), kind: .unavailable) }
        defer { if let accountID { ProviderAccounts.endRead(accountID) } }
        return await readClaudeUsageEndpoint(executable: executable, environment: environment)
    }

    private struct ClaudeLogin {
        let accessToken: String
        let expiresAt: Date?
        let subscriptionType: String?
        let rateLimitTier: String?

        /// "Max (20x)" from `max` and `default_claude_max_20x`.
        var planName: String? {
            guard var name = PlanLimitsReader.planName(subscriptionType) else { return nil }
            if let rateLimitTier,
               let match = PlanLimitsReader.tierMultiplierRegex.firstMatch(in: rateLimitTier, range: NSRange(rateLimitTier.startIndex..., in: rateLimitTier)),
               let tier = Range(match.range, in: rateLimitTier) {
                name += " (\(rateLimitTier[tier]))"
            }
            return name
        }
    }

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let claudeUsageUnavailable = "Claude usage is temporarily unavailable. Use Claude normally to let the official CLI refresh its login, then check usage again."

    private static func readClaudeUsageEndpoint(executable: URL, environment: [String: String]) async -> PlanLimits? {
        do {
            guard let login = try await claudeLogin(environment: environment) else {
                return failure("Claude credentials could not be read. Check this account's sign-in and macOS credential access.", kind: .unavailable)
            }
            if let expiresAt = login.expiresAt, expiresAt <= .now {
                return failure(claudeUsageUnavailable, kind: .unavailable)
            }
            let response = try await fetchClaudeUsage(token: login.accessToken, version: await claudeVersion(executable))
            if response.status == 401 {
                return failure(claudeUsageUnavailable, kind: .unavailable)
            }
            guard response.status == 200 else {
                let detail = JSONValue.parse(response.data)?["error"]?["message"]?.string
                    ?? HTTPURLResponse.localizedString(forStatusCode: response.status)
                return failure(String(format: AppText.localized("Claude usage request failed (HTTP %lld): %@"), response.status, detail),
                               kind: .unavailable)
            }
            guard let json = JSONValue.parse(response.data), json.object != nil else {
                return failure("Claude returned an invalid usage response.")
            }
            return parseClaudeUsage(json, limits: json["limits"]?.array ?? [], planName: login.planName)
                ?? failure("The provider reported no usage windows for this account.", kind: .noWindows)
        } catch let error as ClaudeCredentialError {
            return failure(ProviderAccounts.safeClaudeError(error), kind: .unavailable)
        } catch {
            return failure(error.localizedDescription, kind: .unavailable)
        }
    }

    /// The stored Claude Code login: `.credentials.json`, or the macOS Keychain item the CLI writes.
    private static func claudeLogin(environment: [String: String]) async throws -> ClaudeLogin? {
        guard let data = try await ProviderAccountStore.claudeCredentials(environment: environment) else { return nil }
        return parseLogin(data)
    }

    private static func parseLogin(_ data: Data) -> ClaudeLogin? {
        guard let oauth = JSONValue.parse(data)?["claudeAiOauth"],
              let token = oauth["accessToken"]?.string, !token.isEmpty else { return nil }
        return ClaudeLogin(
            accessToken: token,
            expiresAt: oauth["expiresAt"]?.double.map { Date(timeIntervalSince1970: $0 / 1_000) },
            subscriptionType: oauth["subscriptionType"]?.string,
            rateLimitTier: oauth["rateLimitTier"]?.string
        )
    }

    private static let claudeVersions = Mutex<[String: String]>([:])

    /// The installed Claude Code version: the native installer's `versions/<version>` file name,
    /// otherwise `--version`, cached per resolved path.
    private static func claudeVersion(_ executable: URL) async -> String? {
        let resolved = executable.resolvingSymlinksInPath()
        if let cached = claudeVersions.withLock({ $0[resolved.path] }) { return cached }
        var version: String?
        if resolved.deletingLastPathComponent().lastPathComponent == "versions",
           resolved.lastPathComponent.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil {
            version = resolved.lastPathComponent
        } else if let result = try? await Shell.run(executable, ["--version"], timeout: 10), result.succeeded,
                  let range = result.output.range(of: #"\b\d+\.\d+\.\d+\b"#, options: .regularExpression) {
            version = String(result.output[range])
        }
        if let version { claudeVersions.withLock { $0[resolved.path] = version } }
        return version
    }

    /// Claude Code sends this User-Agent to the usage endpoint, which throttles generic clients harder.
    private static func fetchClaudeUsage(token: String, version: String?) async throws -> (status: Int, data: Data) {
        var request = URLRequest(url: usageURL, timeoutInterval: 15)
        if let version { request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent") }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }

    /// The `limits` rows (session, weekly, weekly per model), falling back to the top-level
    /// `five_hour` and `seven_day` windows, plus extra usage when it is turned on.
    nonisolated static func parseClaudeUsage(_ root: JSONValue, limits: [JSONValue], planName: String?) -> PlanLimits? {
        var windows = limits.enumerated().compactMap { index, limit -> PlanLimits.Window? in
            guard let percent = limit["percent"]?.double else { return nil }
            let kind = limit["kind"]?.string ?? ""
            let group = self.planName(limit["group"]?.string) ?? "Usage"
            let scope = limit["scope"]?["model"]?["display_name"]?.string
            let title = switch kind {
            case "session": "5-hour limit"
            case "weekly_all": "Weekly · all models"
            default: scope.map { "\(group) · \($0)" } ?? group
            }
            return PlanLimits.Window(
                id: "\(kind)-\(index)",
                title: title,
                percent: percent,
                resetsAt: limit["resets_at"]?.string.flatMap(parseDate)
            )
        }
        if windows.isEmpty {
            for (key, title) in [("five_hour", "5-hour limit"), ("seven_day", "Weekly · all models")] {
                guard let window = root[key], let percent = window["utilization"]?.double else { continue }
                windows.append(PlanLimits.Window(id: key, title: title, percent: percent, resetsAt: window["resets_at"]?.string.flatMap(parseDate)))
            }
        }
        if let extra = root["extra_usage"], extra["is_enabled"]?.bool == true, let percent = extra["utilization"]?.double {
            windows.append(PlanLimits.Window(id: "extra-usage", title: "Extra usage", percent: percent, resetsAt: nil))
        }
        guard !windows.isEmpty else { return nil }
        return PlanLimits(planName: planName, windows: windows)
    }

    /// Claude writes microsecond timestamps, which the ISO 8601 parser does not take, so the fraction is dropped.
    nonisolated static func parseDate(_ text: String) -> Date? {
        let trimmed = fractionalSecondsRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
        return ISO8601.date(from: trimmed)
    }
}
