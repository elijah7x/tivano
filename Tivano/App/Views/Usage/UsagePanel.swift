import SwiftUI

/// The context window and, where the provider reports them, the plan's usage limits or,
/// for a pay-as-you-go API key, how much credit is left on it. The limits and credits are
/// the same views Settings, Providers shows for every signed-in provider at once. When a
/// Hydra pair sends its heads out on another provider, both providers' limits stack: the
/// lead's first, then the heads'.
struct UsagePanel: View {
    @Environment(AppModel.self) private var model
    let usage: ContextUsage?
    let provider: ProviderKind
    let modelID: String?
    /// The pair's heads provider, when it differs from the lead's. Nil keeps the panel
    /// to the chat's own provider, exactly as before.
    let headsProvider: ProviderKind?
    let threadID: UUID?
    let runtime: ThreadRuntime?
    init(usage: ContextUsage?, provider: ProviderKind, modelID: String? = nil, headsProvider: ProviderKind? = nil, threadID: UUID? = nil, runtime: ThreadRuntime? = nil) {
        self.usage = usage
        self.provider = provider
        self.modelID = modelID
        self.headsProvider = headsProvider
        self.threadID = threadID
        self.runtime = runtime
    }

    private var activeRuntime: ThreadRuntime? {
        runtime ?? threadID.flatMap { model.runtimes[$0] }
    }

    private var activeModel: String? {
        modelID ?? threadID.flatMap { model.thread($0)?.model }
    }

    private var activeHeadsModel: String? {
        guard let threadID, let thread = model.thread(threadID) else { return nil }
        if let pair = model.hydraPair(for: thread) {
            return pair.workerModel
        }
        return model.hydraHeads(of: threadID).first?.model
    }

    var body: some View {
        let registry: ProviderRegistry = model.providers
        let endpoints: [BYOKEndpoint] = model.settings.byokEndpoints
        // A second provider only when the pair's heads go out on one of their own.
        let heads: ProviderKind? = (headsProvider != nil && headsProvider != provider) ? headsProvider : nil
        let leadModel = activeModel
        let headsModel = activeHeadsModel
        let resolvedRuntime = activeRuntime
        let showsLimits: Bool = PlanLimitsReader.exposesLimits(provider, model: leadModel, endpoints: endpoints)
        let showsCredits: Bool = CreditsReader.exposesCredits(provider, model: leadModel, endpoints: endpoints)
        let showsContext: Bool = usage?.fraction != nil && usage?.windowTokens != nil
        let piSnapshot: PiUsageSnapshot? = (provider == .pi && resolvedRuntime?.piUsage?.hasDisplayableData == true)
            ? resolvedRuntime?.piUsage
            : nil
        let piSessionTokens: Int = provider == .pi ? (resolvedRuntime?.sessionTokenSpendTotal ?? 0) : 0
        let piSessionCostUSD: Double = provider == .pi ? (resolvedRuntime?.sessionCostUSD ?? 0) : 0
        let showsPiSessionSpend: Bool = provider == .pi && piSessionTokens > 0
        let onRefreshPi: (() -> Void)? = resolvedRuntime.map { target in { target.refreshPiUsage() } }
        VStack(alignment: .leading, spacing: 0) {
            if let usage, let fraction = usage.fraction, let window = usage.windowTokens {
                contextWindowSection(usage: usage, fraction: fraction, window: window)
            }

            if let heads {
                if provider == .pi {
                    let headsShowsSection = PlanLimitsReader.exposesLimits(heads, model: headsModel, endpoints: endpoints)
                        || CreditsReader.exposesCredits(heads, model: headsModel, endpoints: endpoints)
                    if let piSnapshot {
                        if showsContext {
                            Divider().padding(.vertical, 14)
                        }
                        if headsShowsSection {
                            roleHeader(for: .pi, role: "Lead")
                        }
                        PiUsageSectionView(snapshot: piSnapshot, onRefresh: onRefreshPi)
                    }
                    providerSection(heads, modelID: headsModel, role: "Sub-agents", needsDivider: showsContext || piSnapshot != nil)
                    if showsPiSessionSpend {
                        if showsContext || piSnapshot != nil || headsShowsSection {
                            Divider().padding(.vertical, 14)
                        }
                        SessionSpendRow(totalTokens: piSessionTokens, costUSD: piSessionCostUSD)
                    }
                } else {
                    providerSection(provider, modelID: leadModel, role: "Lead", needsDivider: showsContext)
                    // No leading divider when neither the context nor the lead showed anything.
                    providerSection(heads, modelID: headsModel, role: "Sub-agents", needsDivider: showsContext || showsLimits || showsCredits)
                }
            } else if provider == .pi {
                if let piSnapshot {
                    if showsContext {
                        Divider().padding(.vertical, 14)
                    }
                    PiUsageSectionView(snapshot: piSnapshot, onRefresh: onRefreshPi)
                }
                if showsPiSessionSpend {
                    if showsContext || piSnapshot != nil {
                        Divider().padding(.vertical, 14)
                    }
                    SessionSpendRow(totalTokens: piSessionTokens, costUSD: piSessionCostUSD)
                }
            } else {
                singleProviderSection(modelID: leadModel, showsContext: showsContext, showsLimits: showsLimits, showsCredits: showsCredits)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            refreshUsage(registry: registry, heads: heads, leadModel: leadModel, headsModel: headsModel)
        }
    }

    @ViewBuilder
    private func contextWindowSection(usage: ContextUsage, fraction: Double, window: Int) -> some View {
        let usedText: String = Self.tokens(usage.usedTokens)
        let windowText: String = Self.tokens(window)
        let percent: Int = ContextUsage.percent((fraction * 100.0).rounded() / 100.0)
        let summaryText: String = "\(usedText) / \(windowText) (\(percent)%)"
        HStack {
            Text("Context window")
                .foregroundStyle(Chrome.secondaryText)
            Spacer(minLength: 12)
            Text(verbatim: summaryText)
                .foregroundStyle(Chrome.secondaryText)
                .monospacedDigit()
        }
        .font(.ui(.body))
        UsageBar(fraction: fraction, tint: Chrome.accent, label: "Context window")
            .padding(.top, 10)
    }

    @ViewBuilder
    private func singleProviderSection(modelID: String?, showsContext: Bool, showsLimits: Bool, showsCredits: Bool) -> some View {
        if showsLimits {
            if showsContext {
                Divider().padding(.vertical, 14)
            }
            PlanLimitsView(provider: provider, modelID: modelID)
        }

        if showsCredits {
            if showsContext || showsLimits {
                Divider().padding(.vertical, 14)
            }
            CreditsView(provider: provider, modelID: modelID)
        }
    }

    private func refreshUsage(registry: ProviderRegistry, heads: ProviderKind?, leadModel: String?, headsModel: String?) {
        let endpoints = model.settings.byokEndpoints
        if PlanLimitsReader.exposesLimits(provider, model: leadModel, endpoints: endpoints) {
            registry.refreshPlanLimits(provider)
        }
        if CreditsReader.exposesCredits(provider, model: leadModel, endpoints: endpoints) {
            registry.refreshCredits(provider)
        }
        if let heads {
            if PlanLimitsReader.exposesLimits(heads, model: headsModel, endpoints: endpoints) {
                registry.refreshPlanLimits(heads)
            }
            if CreditsReader.exposesCredits(heads, model: headsModel, endpoints: endpoints) {
                registry.refreshCredits(heads)
            }
        }
    }

    private func roleHeader(for p: ProviderKind, role: String) -> some View {
        HStack(spacing: 6) {
            ProviderIcon(provider: p, size: 13)
            Text(verbatim: String(format: Chrome.localized("%@ · %@"), Chrome.localized(role), p.displayName))
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
        }
        .padding(.bottom, 8)
    }

    /// One provider's limits and credits under a small Lead/Heads header. A provider
    /// that reports neither gets no section at all.
    @ViewBuilder
    private func providerSection(_ p: ProviderKind, modelID providerModel: String?, role: String, needsDivider: Bool) -> some View {
        let endpoints = model.settings.byokEndpoints
        let showsLimits = PlanLimitsReader.exposesLimits(p, model: providerModel, endpoints: endpoints)
        let showsCredits = CreditsReader.exposesCredits(p, model: providerModel, endpoints: endpoints)
        if showsLimits || showsCredits {
            if needsDivider {
                Divider().padding(.vertical, 14)
            }
            roleHeader(for: p, role: role)
            if showsLimits {
                PlanLimitsView(provider: p, modelID: providerModel)
            }
            if showsLimits && showsCredits {
                Divider().padding(.vertical, 14)
            }
            if showsCredits {
                CreditsView(provider: p, modelID: providerModel)
            }
        }
    }

    static func tokens(_ count: Int) -> String {
        func compact(_ value: Double, _ suffix: String) -> String {
            let text = String(format: "%.1f", value)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + suffix
        }
        if count >= 1_000_000_000 { return compact(Double(count) / 1_000_000_000, "B") }
        if count >= 1_000_000 { return compact(Double(count) / 1_000_000, "M") }
        if count >= 1_000 { return compact(Double(count) / 1_000, "k") }
        return "\(count)"
    }
}
