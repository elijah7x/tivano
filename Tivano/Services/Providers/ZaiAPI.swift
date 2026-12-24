import Foundation
import Synchronization

/// Minimal OpenAI-compatible HTTP client for api.z.ai or open.bigmodel.cn by region (GLM Coding Plan).
/// Chat streaming itself lives in ZaiSession; this covers the
/// lightweight calls (key validation, model catalog, plan limits) the registry needs.
enum ZaiAPI {
    static var baseURL: URL { URL(string: "https://\(ZaiRegion.current.host)/api/coding/paas/v4")! }
    static var modelsURL: URL { baseURL.appendingPathComponent("models") }
    static var quotaURL: URL { URL(string: "https://\(ZaiRegion.current.host)/api/monitor/usage/quota/limit")! }
    static var resetListURL: URL { URL(string: "https://\(ZaiRegion.current.host)/api/biz/customer-package-reset/list?targetType=PERSONAL")! }
    static var resetUseURL: URL { URL(string: "https://\(ZaiRegion.current.host)/api/biz/customer-package-reset/use")! }

    static let zaiEfforts = ["low", "high", "max"]

    static let contextWindow = 1_000_000
    static let maxOutputTokens = 128_000

    /// True when the key lists models successfully.
    static func validate(apiKey: String) async -> Bool {
        await OpenAICompatibleAPI.validate(modelsURL: modelsURL, key: apiKey)
    }

    static func listModels(apiKey: String) async throws -> [ModelOption] {
        let options = try await OpenAICompatibleAPI.listModels(modelsURL: modelsURL, key: apiKey, option: Self.option(for:))
        return markDefault(options)
    }

    /// Parses lowercase `glm-<major>.<minor>` ids with an optional `-<suffix>`
    /// (`glm-5.4`, `glm-5.4-flash`, `glm-5.3-v`). Anything else returns nil.
    static func glmVersion(_ id: String) -> (major: Int, minor: Int, suffix: String)? {
        guard id.hasPrefix("glm-") else { return nil }
        let body = id.dropFirst(4)
        let pieces = body.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let suffix = pieces.count == 2 ? String(pieces[1]) : ""
        guard pieces.count == 1 || !suffix.isEmpty else { return nil }
        let parts = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else { return nil }
        return (major, minor, suffix)
    }

    /// Coding Plan models from GLM-5.3 onward (full and Flash variants). Older GLM ids
    /// are routed to newer models by Z.ai, so they are not offered.
    ///
    /// FlashX variants appear on the account's model list but are not in the Coding Plan,
    /// so every request for them is turned down with 1311 before a single credit is spent,
    /// so they are never offered. Other suffixed variants keep their raw id as the name.
    static func option(for id: String) -> ModelOption? {
        guard let version = glmVersion(id), (version.major, version.minor) >= (5, 3),
              !version.suffix.lowercased().contains("flashx") else { return nil }
        let base = "GLM-\(version.major).\(version.minor)"
        switch version.suffix {
        case "":
            return ModelOption(id: id, name: base, detail: "Best reasoning and coding · 1M context", efforts: zaiEfforts, defaultEffort: "max", isDefault: false)
        case "flash":
            return ModelOption(id: id, name: "\(base) Flash", detail: "Fast, reads images · 1M context", efforts: zaiEfforts, defaultEffort: "max", isDefault: false)
        default:
            return ModelOption(id: id, name: id, efforts: zaiEfforts, defaultEffort: "max")
        }
    }

    /// Marks the highest-version plain GLM model as default and orders the list with the
    /// default first, then descending by version (plain before suffixed variants).
    static func markDefault(_ options: [ModelOption]) -> [ModelOption] {
        let bestIndex = options.indices
            .compactMap { index -> (index: Int, major: Int, minor: Int)? in
                guard let version = glmVersion(options[index].id), version.suffix.isEmpty else { return nil }
                return (index, version.major, version.minor)
            }
            .max { ($0.major, $0.minor) < ($1.major, $1.minor) }?
            .index
        var marked = options.enumerated().map { index, option in
            var copy = option
            copy.isDefault = (index == bestIndex)
            return copy
        }
        marked.sort { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            switch (glmVersion(lhs.id), glmVersion(rhs.id)) {
            case let (l?, r?):
                if (l.major, l.minor) != (r.major, r.minor) {
                    return (l.major, l.minor) > (r.major, r.minor)
                }
                if l.suffix.isEmpty != r.suffix.isEmpty { return l.suffix.isEmpty }
                return lhs.id < rhs.id
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.id < rhs.id
            }
        }
        return marked
    }

    /// Only Flash accepts images; the full model returns an error for them.
    static func isVisionModel(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.contains("flash") || id.hasSuffix("v")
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

    private struct QuotaFetchKey: Hashable, Sendable {
        let region: ZaiRegion
        let apiKey: String
    }

    private struct QuotaPayload: Sendable {
        let quota: JSONValue
        let resets: JSONValue?
    }

    private static let planLimitsGeneration = Mutex(0)
    private static let sharedPlanLimits = SharedFetch<QuotaFetchKey, QuotaPayload>()

    static func invalidateSharedPlanLimits() {
        planLimitsGeneration.withLock { $0 &+= 1 }
    }

    private static func quotaURL(for region: ZaiRegion) -> URL {
        URL(string: "https://\(region.host)/api/monitor/usage/quota/limit")!
    }

    private static func resetListURL(for region: ZaiRegion) -> URL {
        URL(string: "https://\(region.host)/api/biz/customer-package-reset/list?targetType=PERSONAL")!
    }

    private static func fetchPlanLimitsPayload(region: ZaiRegion, key: String) async -> QuotaPayload? {
        let generation = planLimitsGeneration.withLock { $0 }
        let fetchKey = QuotaFetchKey(region: region, apiKey: key)
        return await sharedPlanLimits.value(for: fetchKey, generation: generation) {
            await fetchQuotaAndResets(region: region, key: key)
        }
    }

    private static func fetchQuotaAndResets(region: ZaiRegion, key: String) async -> QuotaPayload? {
        guard let quota = await fetchJSON(url: quotaURL(for: region), key: key),
              quota["code"]?.int == 200 || quota["success"]?.bool == true else { return nil }
        let resetRoot = await fetchJSON(url: resetListURL(for: region), key: key)
        let resets = resetRoot?["code"]?.int == 200 ? resetRoot?["data"] : nil
        return QuotaPayload(quota: quota, resets: resets)
    }

    private static func fetchJSON(url: URL, key: String) async -> JSONValue? {
        let request = OpenAICompatibleAPI.bearerRequest(url: url, key: key)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return JSONValue.parse(data)
    }

    /// The Coding Plan's rolling windows from the monitor quota endpoint. Nil when the
    /// key is missing, rejected or the API is unreachable.
    static func planLimits(apiKey: String) async -> PlanLimits? {
        let key = apiKey.trimmed
        guard !key.isEmpty else { return nil }
        guard let payload = await fetchPlanLimitsPayload(region: ZaiRegion.current, key: key),
              var limits = limits(from: payload.quota) else { return nil }
        limits.resetCredits = payload.resets.map(parseResetCredits(from:))
        return limits
    }

    static func limits(from json: JSONValue) -> PlanLimits? {
        let planName = PlanLimitsReader.planName(json["data"]?["level"]?.string).map { "Coding Plan \($0)" }
        let entries = json["data"]?["limits"]?.array ?? []
        var windows: [PlanLimits.Window] = []
        var creditIndex = 0
        var toolsIndex = 0
        for entry in entries {
            let type = entry["type"]?.string ?? ""
            let usage = entry["usage"]?.double ?? 0
            let current = entry["currentValue"]?.double
            var percent: Double
            if let reported = entry["percentage"]?.double {
                percent = reported
            } else if let current, usage > 0 {
                percent = current / usage * 100
            } else {
                continue
            }
            percent = min(max(percent, 0), 100)
            let resetsAt = entry["nextResetTime"]?.double.map { Date(timeIntervalSince1970: $0 / 1_000) }
            switch type {
            case "CREDIT_LIMIT", "TOKENS_LIMIT":
                let unit = entry["unit"]?.int
                let number = entry["number"]?.double ?? 0
                let minutes: Int? = switch unit {
                case 3: number > 0 ? Int(number * 60) : nil
                case 4: number > 0 ? Int(number * 1_440) : nil
                case 6: number > 0 ? Int(number * 10_080) : nil
                case 5: number > 0 ? Int(number * 43_200) : nil
                default: nil
                }
                let title: String
                if let minutes {
                    title = PlanLimitsReader.windowTitle(minutes: minutes)
                } else if creditIndex == 0 {
                    title = "5-hour limit"
                } else {
                    title = "Weekly"
                }
                let detail: String?
                if usage > 0, let current {
                    let remaining = max(0, usage - current)
                    detail = String(format: AppText.localized("%@ of %@ credits remaining"), formatCount(remaining), formatCount(usage))
                } else {
                    detail = nil
                }
                windows.append(PlanLimits.Window(
                    id: "credit-\(creditIndex)",
                    title: title,
                    percent: percent,
                    resetsAt: resetsAt,
                    detail: detail
                ))
                creditIndex += 1
            case "TIME_LIMIT":
                let detail: String?
                if usage > 0, let current {
                    let remaining = max(0, usage - current)
                    detail = String(format: AppText.localized("%@ of %@ calls remaining"), formatCount(remaining), formatCount(usage))
                } else {
                    detail = nil
                }
                windows.append(PlanLimits.Window(
                    id: "tools-\(toolsIndex)",
                    title: "Monthly · MCP tools",
                    percent: percent,
                    resetsAt: resetsAt,
                    detail: detail
                ))
                toolsIndex += 1
            default:
                continue
            }
        }
        guard !windows.isEmpty else { return nil }
        return PlanLimits(planName: planName, windows: windows)
    }

    /// The reset cards the account holds, one row per card: the 5-hour ones first, then
    /// the weekly ones. Nil when the list cannot be read, so the section stays hidden.
    static func resetCredits(apiKey: String) async -> PlanLimits.ResetCredits? {
        let key = apiKey.trimmed
        guard !key.isEmpty,
              let json = await fetchJSON(url: resetListURL(for: ZaiRegion.current), key: key),
              json["code"]?.int == 200,
              let payload = json["data"] else { return nil }
        return parseResetCredits(from: payload)
    }

    static func parseResetCredits(from payload: JSONValue) -> PlanLimits.ResetCredits {
        var credits: [PlanLimits.ResetCredit] = []
        for (key, type, title) in [("fiveHourResets", "FIVE_HOUR", "Resets the 5-hour limit"), ("weekResets", "WEEK", "Resets the weekly limit")] {
            for card in payload[key]?.array ?? [] {
                guard card["available"]?.bool != false, let record = card["recordId"]?.int else { continue }
                credits.append(PlanLimits.ResetCredit(
                    id: "\(type):\(record)",
                    title: title,
                    detail: nil,
                    expiresAt: card["expireTime"]?.string.flatMap(resetDate)
                ))
            }
        }
        return PlanLimits.ResetCredits(availableCount: credits.count, credits: credits)
    }

    /// Spends one card. The id is the `type:recordId` pair `resetCredits` built.
    static func consumeResetCredit(apiKey: String, creditID: String) async throws -> PlanLimits.ResetOutcome {
        let parts = creditID.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let record = Int(parts[1]) else { throw ResetCreditError.unknownOutcome }
        var request = URLRequest(url: resetUseURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: JSONValue = .object([
            "targetType": .string("PERSONAL"),
            "resetType": .string(parts[0]),
            "recordId": .int(record),
            "requestId": .string(UUID().uuidString.lowercased()),
        ])
        request.httpBody = body.data()
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = JSONValue.parse(data) else { throw ResetCreditError.unknownOutcome }
        guard json["code"]?.int == 200, json["success"]?.bool == true else {
            throw ResetCreditError.rejected(json["msg"]?.string ?? AppText.localized("Z.ai declined the reset."))
        }
        // The meters lag the reset by a moment; the dashboard waits the same two seconds.
        try? await Task.sleep(for: .seconds(2))
        return .reset
    }

    /// Z.ai writes its card expiries as naive `yyyy-MM-dd HH:mm:ss` in the operator's zone.
    private static func resetDate(_ text: String) -> Date? {
        resetDateFormatter.date(from: text)
    }

    private static let resetDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let countFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    private static func formatCount(_ value: Double) -> String {
        countFormatter.string(from: NSNumber(value: value)) ?? "\(Int(value))"
    }
}
