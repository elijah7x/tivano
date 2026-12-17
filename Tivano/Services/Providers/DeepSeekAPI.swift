import Foundation
import Synchronization

/// Minimal OpenAI-compatible HTTP client for api.deepseek.com.
/// Chat streaming itself lives in DeepSeekSession; this covers the
/// lightweight calls (key validation, model catalog) the registry needs.
enum DeepSeekAPI {
    static let baseURL = URL(string: "https://api.deepseek.com")!
    static let modelsURL = URL(string: "https://api.deepseek.com/models")!
    static let balanceURL = URL(string: "https://api.deepseek.com/user/balance")!

    /// True when the key lists models successfully.
    static func validate(apiKey: String) async -> Bool {
        await OpenAICompatibleAPI.validate(modelsURL: modelsURL, key: apiKey)
    }

    static func listModels(apiKey: String) async throws -> [ModelOption] {
        try await OpenAICompatibleAPI.listModels(modelsURL: modelsURL, key: apiKey, option: Self.option(for:))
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

    private static let balanceGeneration = Mutex(0)
    private static let sharedBalance = SharedFetch<String, JSONValue>()

    static func invalidateSharedBalance() {
        balanceGeneration.withLock { $0 &+= 1 }
    }

    private static func fetchBalance(key: String) async -> JSONValue? {
        let generation = balanceGeneration.withLock { $0 }
        return await sharedBalance.value(for: key, generation: generation) {
            await fetchJSON(url: balanceURL, key: key)
        }
    }

    private static func fetchJSON(url: URL, key: String) async -> JSONValue? {
        let request = OpenAICompatibleAPI.bearerRequest(url: url, key: key)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return JSONValue.parse(data)
    }

    /// The prepaid balance, from the endpoint platform.deepseek.com reads for its own
    /// header. Nil when the key is missing, rejected or the API is unreachable, so the
    /// usage panel says nothing rather than showing a number that is not the real one.
    static func balance(apiKey: String) async -> ProviderCredits? {
        let key = apiKey.trimmed
        guard !key.isEmpty, let json = await fetchBalance(key: key) else { return nil }
        return credits(from: json)
    }

    /// `{"is_available": true, "balance_infos": [{"currency": "USD", "total_balance": "12.34",
    /// "granted_balance": "2.34", "topped_up_balance": "10.00"}]}`. One entry per currency,
    /// and the amounts arrive as strings, so they are parsed rather than decoded as numbers.
    static func credits(from json: JSONValue) -> ProviderCredits? {
        guard let info = json["balance_infos"]?.array?.first,
              let total = info["total_balance"]?.string.flatMap(Double.init) else { return nil }
        return ProviderCredits(
            total: total,
            currency: info["currency"]?.string ?? "",
            toppedUp: info["topped_up_balance"]?.string.flatMap(Double.init),
            granted: info["granted_balance"]?.string.flatMap(Double.init),
            isUsable: json["is_available"]?.bool ?? true
        )
    }

    static let deepseekEfforts = ["low", "high", "max"]

    /// Both current models have a 1M-token context (api-docs.deepseek.com, Models & Pricing).
    static let contextWindow = 1_048_576
    /// api-docs.deepseek.com allows up to 384K output tokens and defaults to 64K / 128K at max
    /// reasoning effort on V4 / V4.1 Flash.
    static let maxOutputTokens = 131_072

    /// Per api-docs.deepseek.com (2026-09-10): `deepseek-flash` is DeepSeek-V4.1-Flash and
    /// `deepseek-v4-pro` is V4-Pro-0813. `deepseek-v4-flash` and `deepseek-v4-flash-vision-exp`
    /// are retired names temporarily routed to V4.1 Flash; `deepseek-chat` and
    /// `deepseek-reasoner` were discontinued on 2026-07-24. None of those are offered.
    static func option(for id: String) -> ModelOption? {
        switch id {
        case "deepseek-v4-pro":
            return ModelOption(id: id, name: "V4 Pro", detail: "Best reasoning and coding quality", efforts: deepseekEfforts, defaultEffort: "high", isDefault: true)
        case "deepseek-flash":
            return ModelOption(id: id, name: "V4.1 Flash", detail: "Newest, fast, reads images", efforts: deepseekEfforts, defaultEffort: "high")
        case "deepseek-v4-flash", "deepseek-v4-flash-vision-exp", "deepseek-chat", "deepseek-reasoner":
            return nil
        default:
            // Any other id the API ships (including future ones) still shows up
            // instead of vanishing. The models endpoint already scopes to DeepSeek.
            return ModelOption(id: id, name: id, efforts: deepseekEfforts, defaultEffort: "high")
        }
    }

    /// Only Flash accepts images; V4 Pro returns an error for them. The retired Flash
    /// names route to V4.1 Flash, so threads saved on them keep their images.
    static func isVisionModel(_ id: String?) -> Bool {
        ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4-flash-vision-exp"].contains(id ?? "")
    }
}
