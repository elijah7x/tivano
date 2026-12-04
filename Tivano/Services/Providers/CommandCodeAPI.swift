import Foundation
import Synchronization

/// The lightweight side of Command Code: where its login lives, and the account's plan
/// windows and credits from `api.commandcode.ai`. Interactive chats and model/effort
/// catalogs run over `cmd acp` in `ACPSession`.
///
/// The CLI signs in with `cmd login` (a browser OAuth flow) and keeps the resulting API
/// key in `~/.commandcode/auth.json`; `COMMAND_CODE_API_KEY` in the environment takes
/// precedence, which is how a key pasted into Settings reaches both `cmd acp` and these
/// reads. The `/alpha/…` routes are the ones the CLI's own `/usage` calls.
enum CommandCodeAPI {
    static let baseURL = URL(string: "https://api.commandcode.ai")!
    static let billingURL = URL(string: "https://commandcode.ai/billing")!

    // MARK: - Login

    /// The key the CLI would use: the environment's, else the stored login's.
    static func apiKey(environment: [String: String]) -> String? {
        if let key = environment["COMMAND_CODE_API_KEY"]?.trimmed, !key.isEmpty {
            return key
        }
        return storedLogin(environment: environment)?.apiKey
    }

    struct StoredLogin {
        var apiKey: String
        var userName: String?
    }

    /// `~/.commandcode/auth.json`, as `cmd login` writes it: `apiKey`, `userId`, `userName`,
    /// `keyName`, `authenticatedAt`.
    static func storedLogin(environment: [String: String]) -> StoredLogin? {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? LoginEnvironment.homeDirectory
        let file = URL(fileURLWithPath: home).appendingPathComponent(".commandcode/auth.json")
        guard let data = try? Data(contentsOf: file), let json = JSONValue.parse(data),
              let key = json["apiKey"]?.string?.trimmed, !key.isEmpty else { return nil }
        return StoredLogin(apiKey: key, userName: json["userName"]?.string ?? json["name"]?.string)
    }

    /// `cmd status` checks the stored login against the API: "Authenticated as <name>" or
    /// "Not authenticated" (exit code 3). With no login stored at all the CLI is not asked.
    static func authStatus(executable: URL, environment: [String: String]) async -> ProviderStatus.Auth {
        guard apiKey(environment: environment) != nil else { return .signedOut }
        guard let result = try? await Shell.run(executable, ["status", "--no-auto-update"], environment: environment, timeout: 25) else {
            return .unknown
        }
        let text = TextCleanup.stripANSI(result.output + result.errorOutput)
        if let match = text.firstMatch(of: #/Authenticated as (\S+)/#) {
            return .signedIn(String(match.output.1))
        }
        if result.status == 3 || text.localizedCaseInsensitiveContains("not authenticated")
            || text.localizedCaseInsensitiveContains("not logged in") {
            return .signedOut
        }
        if text.localizedCaseInsensitiveContains("authentication verified") {
            return .signedIn(storedLogin(environment: environment)?.userName)
        }
        return .unknown
    }

    // MARK: - Plan and credits

    /// The account's rolling windows and monthly plan, from `/alpha/billing/credits` and
    /// `/alpha/billing/subscriptions`. The windows cap dollars rather than requests: a Go
    /// plan allows $3 per five hours, a Pro plan $16, and on-demand credits are never
    /// throttled. `used` and `cap` come as dollars; `resetAt` is epoch milliseconds, 0 while
    /// the window has not started.
    static func planLimits(environment: [String: String]) async -> PlanLimits? {
        guard let key = apiKey(environment: environment) else { return nil }
        async let creditsFetch = fetchCredits(key: key)
        async let subscriptionFetch = fetch("/alpha/billing/subscriptions", key: key)
        let credits = await creditsFetch
        let subscription = await subscriptionFetch
        guard let credits else { return nil }
        var windows: [PlanLimits.Window] = []
        let limits = credits["windowLimits"] ?? .null
        for (key, title) in [("fiveHour", AppText.localized("5-hour limit")), ("weekly", AppText.localized("Weekly"))] {
            guard let window = limits[key], !window.isNull, let cap = window["cap"]?.double, cap > 0 else { continue }
            let used = window["used"]?.double ?? 0
            let resetAt = window["resetAt"]?.double.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1_000) : nil }
            windows.append(PlanLimits.Window(
                id: key,
                title: "\(title) · \(ProviderCredits.money(cap, currency: "USD"))",
                percent: min(100, used / cap * 100),
                resetsAt: resetAt
            ))
        }
        let planName = planName(subscription?["data"]?["planId"]?.string)
        guard !windows.isEmpty || planName != nil else { return nil }
        return PlanLimits(planName: planName, windows: windows)
    }

    /// What is left to spend: the plan's monthly credits, credits bought on demand and
    /// promotional ones, all in dollars. `belowThreshold` is the API saying the account
    /// can no longer be charged.
    static func credits(environment: [String: String]) async -> ProviderCredits? {
        guard let key = apiKey(environment: environment) else { return nil }
        return await credits(apiKey: key)
    }

    static func credits(apiKey key: String) async -> ProviderCredits? {
        guard let json = await fetchCredits(key: key),
              let credits = json["credits"], !credits.isNull else { return nil }
        let monthly = credits["monthlyCredits"]?.double ?? 0
        let purchased = credits["purchasedCredits"]?.double ?? 0
        let free = credits["freeCredits"]?.double ?? 0
        return ProviderCredits(
            total: monthly + purchased + free,
            currency: "USD",
            toppedUp: purchased,
            granted: free,
            monthly: monthly,
            isUsable: credits["belowThreshold"]?.bool != true
        )
    }

    /// The plan names commandcode.ai/pricing sells, keyed by the plan id the billing API
    /// reports in `data.planId`. The ids do not carry the tier's multiplier — "Max 10×" is
    /// `individual-max` and "Max 20×" is `individual-ultra`, and both Pro ids are sold as
    /// "Pro" — so the pricing page's own names are the only place the two Max tiers can be
    /// told apart.
    private static let planNames: [String: String] = [
        "individual-go": "Go",
        "individual-goat": "GOAT",
        "individual-pro": "Pro",
        "individual-pro-v1": "Pro",
        "individual-provider": "Provider",
        "individual-max": "Max 10×",
        "individual-ultra": "Max 20×",
        "teams-pro": "Teams Pro",
    ]

    /// "GOAT" from `individual-goat`, "Max 20×" from `individual-ultra`: the plan names
    /// commandcode.ai/pricing uses. An id the table does not know — a tier added later, or
    /// one that spells its own multiplier out (`individual-max-20x`) — is still read out of
    /// its own words, so an unfamiliar plan never shows as nothing.
    static func planName(_ planID: String?) -> String? {
        guard let planID, !planID.isEmpty else { return nil }
        if let known = planNames[planID.lowercased()] { return known }
        var parts = planID.split(separator: "-").map(String.init)
        if parts.first?.lowercased() == "individual" { parts.removeFirst() }
        guard !parts.isEmpty else { return nil }
        return parts.map { part -> String in
            switch part.lowercased() {
            case "goat": return "GOAT"
            case "pro": return "Pro"
            case "go": return "Go"
            case "max": return "Max"
            case "ultra": return "Ultra"
            case "teams", "team": return "Teams"
            default:
                if let multiplier = part.firstMatch(of: #/^(\d+)x$/#) { return "\(multiplier.output.1)×" }
                return part.prefix(1).uppercased() + part.dropFirst()
            }
        }.joined(separator: " ")
    }

    /// Coalesces concurrent fetches for the same key and generation without caching
    /// finished results.
    actor SharedFetch<Key: Hashable & Sendable, Value: Sendable> {
        private struct InFlight {
            let generation: Int
            let token: UInt64
            let task: Task<Value?, Never>
        }

        private var nextToken: UInt64 = 0
        private var inFlight: [Key: InFlight] = [:]

        var inFlightCount: Int { inFlight.count }

        func value(for key: Key, generation: Int, fetch: @escaping @Sendable () async -> Value?) async -> Value? {
            if let existing = inFlight[key], existing.generation == generation {
                return await existing.task.value
            }
            let token = nextToken
            nextToken &+= 1
            let task: Task<Value?, Never> = Task.detached {
                let result = await fetch()
                await self.finish(key: key, token: token)
                return result
            }
            if (inFlight[key]?.generation ?? Int.min) <= generation {
                inFlight[key] = InFlight(generation: generation, token: token, task: task)
            }
            return await task.value
        }

        private func finish(key: Key, token: UInt64) {
            if inFlight[key]?.token == token {
                inFlight.removeValue(forKey: key)
            }
        }
    }

    private static let creditsGeneration = Mutex(0)
    private static let sharedCredits = SharedFetch<String, JSONValue>()

    static func invalidateSharedCredits() {
        creditsGeneration.withLock { $0 &+= 1 }
    }

    private static func fetchCredits(key: String) async -> JSONValue? {
        let generation = creditsGeneration.withLock { $0 }
        return await sharedCredits.value(for: key, generation: generation) {
            await fetch("/alpha/billing/credits", key: key)
        }
    }

    private static func fetch(_ path: String, key: String) async -> JSONValue? {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return JSONValue.parse(data)
    }
}
