import Foundation

/// A pay-as-you-go API provider's prepaid balance: the number its dashboard shows,
/// where a subscription provider shows usage windows. DeepSeek is the only one read
/// here so far — its key is billed per token out of this credit.
struct ProviderCredits: Sendable, Equatable {
    /// What is left to spend.
    var total: Double
    /// The account's currency as the provider reports it ("USD", "CNY"); empty when it reports none.
    var currency: String
    /// The share of the total that came from a top-up, when the provider splits it.
    var toppedUp: Double?
    /// The share of the total that came from promotional grants, when the provider splits it.
    var granted: Double?
    /// The share of the total that the subscription grants each month, when the provider splits it.
    var monthly: Double?
    /// False once the provider says the account can no longer be charged: every request fails from then on.
    var isUsable: Bool

    /// "$12.34": the amount with whatever currency the provider reported.
    var amountText: String { Self.money(total, currency: currency) }

    /// "Topped up $10.00 · Granted $2.34", or nil when the provider reports one number.
    var breakdownText: String? {
        var parts: [String] = []
        if let monthly, monthly > 0 { parts.append(String(format: String(localized: "Monthly %@"), Self.money(monthly, currency: currency))) }
        if let toppedUp, toppedUp > 0 { parts.append(String(format: String(localized: "Topped up %@"), Self.money(toppedUp, currency: currency))) }
        if let granted, granted > 0 { parts.append(String(format: String(localized: "Granted %@"), Self.money(granted, currency: currency))) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var isDepleted: Bool { !isUsable || total <= 0 }

    /// Money wears the currency the provider reported, pinned to English formatting:
    /// the Mac's own locale would read "US$ 0,43" where DeepSeek's dashboard, and the
    /// rest of this app, write "$0.43". An unknown or missing code falls back to a
    /// plain number so the panel never shows a wrong symbol.
    static func money(_ value: Double, currency: String) -> String {
        let code = currency.uppercased()
        guard code.count == 3, code.allSatisfy(\.isLetter) else {
            let number = plain(value)
            return currency.isEmpty ? number : "\(number) \(currency)"
        }
        return value.formatted(.currency(code: code).locale(Locale(identifier: "en_US")))
    }

    private static func plain(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
    }
}

/// Reading a provider's prepaid balance, the counterpart to `PlanLimitsReader`.
/// An API-key provider is billed from a credit the user tops up, so where a
/// subscription shows usage windows, the balance is what is worth watching.
/// Command Code shows both: its plan's rolling windows and the credits behind them.
@MainActor
enum CreditsReader {
    static func creditsPreset(
        for provider: ProviderKind,
        model: String? = nil,
        endpoints: [BYOKEndpoint] = BYOKCatalog.defaultEndpoints()
    ) -> BuiltInPresetKind? {
        switch provider {
        case .dsh:
            return .deepseek
        case .tivanoCode:
            return tivanoCodeMatchesPreset(.deepseek, model: model, endpoints: endpoints) ? .deepseek : nil
        default:
            return nil
        }
    }

    static func exposesCredits(
        _ provider: ProviderKind,
        model: String? = nil,
        endpoints: [BYOKEndpoint] = BYOKCatalog.defaultEndpoints()
    ) -> Bool {
        if creditsPreset(for: provider, model: model, endpoints: endpoints) != nil {
            return true
        }
        switch provider {
        case .commandcode:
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

    static func read(preset: BuiltInPresetKind, apiKey: String) async -> ProviderCredits? {
        switch preset {
        case .deepseek: await DeepSeekAPI.balance(apiKey: apiKey)
        default: nil
        }
    }

    static func read(_ provider: ProviderKind, apiKey: String) async -> ProviderCredits? {
        switch provider {
        case .tivanoCode, .dsh: await read(preset: .deepseek, apiKey: apiKey)
        case .commandcode: await CommandCodeAPI.credits(apiKey: apiKey)
        default: nil
        }
    }

    /// Where the provider's dashboard tops the balance up.
    static func topUpURL(_ provider: ProviderKind) -> URL? {
        switch provider {
        case .tivanoCode, .dsh: URL(string: "https://platform.deepseek.com/top_up")
        case .commandcode: CommandCodeAPI.billingURL
        default: nil
        }
    }
}
