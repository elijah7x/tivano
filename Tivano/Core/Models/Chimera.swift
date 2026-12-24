import Foundation

struct ChimeraPick: Codable, Hashable, Sendable {
    var provider: ProviderKind
    var model: String?
    var effort: String?
    var briefLabel: String { [model, provider.displayName].compactMap { $0 }.joined(separator: " on ") }

    init(provider: ProviderKind, model: String? = nil, effort: String? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawProvider = try? container.decodeIfPresent(String.self, forKey: .provider)
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        let decodedModel = try container.decodeIfPresent(String.self, forKey: .model)
        model = migratedChimeraTivanoCodeModel(decodedModel, rawProvider: rawProvider)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
    }
}

private func migratedChimeraTivanoCodeModel(_ model: String?, rawProvider: String?) -> String? {
    let defaults = ["deepseek": "deepseek-v4-pro", "meta": "muse-spark-1.3", "zai": "glm-5.3"]
    guard let rawProvider, let defaultModel = defaults[rawProvider] else { return model }
    let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !trimmed.isEmpty else { return "\(rawProvider)/\(defaultModel)" }
    let prefix = "\(rawProvider)/"
    return trimmed.hasPrefix(prefix) ? trimmed : "\(prefix)\(trimmed)"
}

enum ChimeraDifficulty: Int, Codable, CaseIterable, Comparable, Sendable {
    case light = 1
    case standard = 2
    case deep = 3

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    var dotCount: Int { rawValue }

    /// English catalog key; the UI localizes it.
    var title: String {
        switch self {
        case .light: "Light · Explore & organize"
        case .standard: "Standard · Build & verify"
        case .deep: "Deep · Review & solve"
        }
    }

    /// English catalog key; the UI localizes it.
    var shortTitle: String {
        switch self {
        case .light: "Light tier"
        case .standard: "Standard tier"
        case .deep: "Deep tier"
        }
    }

    /// English catalog key; the UI localizes it.
    var hint: String {
        switch self {
        case .light: "Fast models save quota on frequent work"
        case .standard: "Daily coding and UI workhorse models"
        case .deep: "Top reasoning models for hard problems"
        }
    }
}

enum ChimeraCategory: String, Codable, CaseIterable, Sendable {
    case engineering
    case creative
    case product

    /// English catalog key; the UI localizes it.
    var title: String {
        switch self {
        case .engineering: "Engineering specialists"
        case .creative: "Multimodal & creative"
        case .product: "Product & strategy"
        }
    }
}

enum ChimeraBuiltin: String, Codable, CaseIterable, Sendable {
    case scout, writer, researcher, tester, builder, designer, reviewer, solver, secops, data, performance, migrator, media3D, localizer, product, redTeam

    /// English catalog key; the UI localizes it.
    var title: String {
        switch self {
        case .scout: "Scout"
        case .writer: "Writer"
        case .researcher: "Researcher"
        case .tester: "Tester"
        case .builder: "Builder"
        case .designer: "Designer"
        case .reviewer: "Reviewer"
        case .solver: "Solver"
        case .secops: "SecOps"
        case .data: "Data & SQL"
        case .performance: "Performance"
        case .migrator: "Migration"
        case .media3D: "3D & Graphics"
        case .localizer: "Localization"
        case .product: "Product"
        case .redTeam: "Red Team"
        }
    }

    /// English catalog key; sent to the lead in English and shown in the UI when not overridden.
    var defaultPrompt: String {
        switch self {
        case .scout: "You explore the codebase fast. Read only, edit nothing. Return the relevant files, entry points and a short summary."
        case .writer: "You polish copy, summarize and organize reasoning. Keep it clear and concise."
        case .researcher: "You research libraries and APIs from source code and official docs. Read only. Answer with sources."
        case .tester: "You write regression checks, edge-case tests and mock fixtures. Add or update verification code only; leave production logic untouched."
        case .builder: "You implement a clearly specified feature or fix. Keep the change narrow and follow the project's existing patterns."
        case .designer: "You build and polish UI and interactions. Reuse the project's existing components and styles."
        case .reviewer: "You review changes before merge. Read only, edit nothing. List real bugs by severity with file and line."
        case .solver: "You tackle ambiguous root-cause bugs, concurrency or performance bottlenecks, and cross-module architecture decisions."
        case .secops: "You handle network diagnostics, SSH or container deployment scripts, and security or permission audits. Redact local secrets first."
        case .data: "You write and optimize SQL queries, data migration or cleaning scripts, and metrics checks. Inspect sample data read-only before mutating."
        case .performance: "You profile latency, memory and rendering bottlenecks. Measure baselines first and make minimal optimizations without visual or behavioral regression."
        case .migrator: "You port features across platforms or perform structured batch API upgrades, matching behavior and edge cases against the source implementation."
        case .media3D: "You build 3D scene scripts, shaders, vector graphics and media rendering pipelines."
        case .localizer: "You translate UI strings and check terminology consistency across languages, preserving product names, technical terms and format placeholders."
        case .product: "You surface unverified assumptions, real user flows, failure states and acceptance boundaries in product specs."
        case .redTeam: "You stress-test technical designs and migration plans before implementation. Read only; expose fatal assumptions and rollback blind spots."
        }
    }

    var difficulty: ChimeraDifficulty {
        switch self {
        case .scout, .writer, .researcher, .localizer: .light
        case .tester, .builder, .designer, .secops, .data, .migrator, .media3D, .product: .standard
        case .reviewer, .solver, .performance, .redTeam: .deep
        }
    }

    var isDefaultCore: Bool {
        switch self {
        case .scout, .writer, .researcher, .tester, .builder, .designer, .reviewer, .solver: true
        case .secops, .data, .performance, .migrator, .media3D, .localizer, .product, .redTeam: false
        }
    }

    var libraryCategory: ChimeraCategory? {
        switch self {
        case .scout, .writer, .researcher, .tester, .builder, .designer, .reviewer, .solver: nil
        case .secops, .data, .performance, .migrator: .engineering
        case .media3D, .localizer: .creative
        case .product, .redTeam: .product
        }
    }

    var systemImage: String {
        switch self {
        case .scout: "safari"
        case .writer: "pencil.line"
        case .researcher: "book"
        case .tester: "checkmark.shield"
        case .builder: "chevron.left.forwardslash.chevron.right"
        case .designer: "uiwindow.split.2x1"
        case .reviewer: "magnifyingglass"
        case .solver: "sparkles"
        case .secops: "lock.shield"
        case .data: "cylinder.split.1x2"
        case .performance: "gauge.with.needle"
        case .migrator: "arrow.left.arrow.right"
        case .media3D: "cube.transparent"
        case .localizer: "globe"
        case .product: "doc.text"
        case .redTeam: "exclamationmark.triangle"
        }
    }

    var difficultyRank: Int {
        switch self {
        case .scout: 0
        case .writer: 1
        case .researcher: 2
        case .localizer: 3
        case .tester: 10
        case .builder: 11
        case .designer: 12
        case .secops: 13
        case .data: 14
        case .migrator: 15
        case .media3D: 16
        case .product: 17
        case .reviewer: 20
        case .solver: 21
        case .performance: 22
        case .redTeam: 23
        }
    }

    static var defaultCoreCases: [ChimeraBuiltin] { allCases.filter(\.isDefaultCore) }
    static var libraryCases: [ChimeraBuiltin] { allCases.filter { !$0.isDefaultCore } }
    static func libraryCases(in category: ChimeraCategory) -> [ChimeraBuiltin] {
        libraryCases.filter { $0.libraryCategory == category }
    }
}

struct ChimeraPreset: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String = ""
    var specialty: String
    var pick: ChimeraPick?
    /// Takes over in a workspace when `pick` cannot run or has used up its limit.
    var backup: ChimeraPick? = nil
    var builtin: ChimeraBuiltin?
    var enabled: Bool = true

    init(name: String = "", specialty: String, pick: ChimeraPick?, builtin: ChimeraBuiltin? = nil, enabled: Bool = true) {
        id = UUID()
        self.name = name
        self.specialty = specialty
        self.pick = pick
        self.builtin = builtin
        self.enabled = enabled
    }

    init(builtin: ChimeraBuiltin) {
        id = UUID()
        name = ""
        specialty = ""
        pick = nil
        self.builtin = builtin
        enabled = true
    }

    var effectivePrompt: String { specialty.trimmed.nilIfEmpty ?? builtin?.defaultPrompt ?? "" }
    var isUsable: Bool { enabled && !effectivePrompt.trimmed.isEmpty }
    var briefName: String { name.trimmed.nilIfEmpty ?? builtin?.title ?? "" }
    var isLibraryRole: Bool { builtin.map { !$0.isDefaultCore } ?? false }
    var isDefaultCoreRole: Bool { builtin?.isDefaultCore == true }
    var isCustomRole: Bool { builtin == nil }
    var isRemovable: Bool { builtin == nil || isLibraryRole }
    var difficulty: ChimeraDifficulty? { builtin?.difficulty }
    var systemImage: String { builtin?.systemImage ?? "plus.square.on.square" }

    static func ordered(_ presets: [ChimeraPreset]) -> [ChimeraPreset] {
        var seenBuiltins = Set<ChimeraBuiltin>()
        var builtins: [ChimeraPreset] = []
        var customs: [ChimeraPreset] = []
        for preset in presets {
            if let builtin = preset.builtin {
                if seenBuiltins.insert(builtin).inserted {
                    builtins.append(preset)
                }
            } else {
                customs.append(preset)
            }
        }
        builtins.sort { ($0.builtin?.difficultyRank ?? Int.max) < ($1.builtin?.difficultyRank ?? Int.max) }
        return builtins + customs
    }

    static func mergedPick(existing: ChimeraPick?, proposed: ChimeraPick?, validated: ChimeraPick?) -> ChimeraPick? {
        guard let proposed else { return nil }
        guard let validated else { return existing }
        if proposed.model?.trimmed.nilIfEmpty != nil, validated.model == nil {
            return existing
        }
        return validated
    }

    private enum CodingKeys: String, CodingKey { case id, name, specialty, role, pick, backup, builtin, enabled }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        specialty = try container.decodeIfPresent(String.self, forKey: .specialty)
            ?? container.decodeIfPresent(String.self, forKey: .role)
            ?? ""
        pick = try container.decodeIfPresent(ChimeraPick.self, forKey: .pick)
        // A backup this build cannot read must not take the role with it.
        backup = try? container.decodeIfPresent(ChimeraPick.self, forKey: .backup)
        builtin = try container.decodeIfPresent(ChimeraBuiltin.self, forKey: .builtin)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(specialty, forKey: .specialty)
        try container.encodeIfPresent(pick, forKey: .pick)
        try container.encodeIfPresent(backup, forKey: .backup)
        try container.encodeIfPresent(builtin, forKey: .builtin)
        try container.encode(enabled, forKey: .enabled)
    }
}

struct ChimeraRoleProposalItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var builtin: ChimeraBuiltin?
    var name: String
    var prompt: String
    var provider: ProviderKind?
    var model: String?
    var effort: String?
    var reason: String
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        builtin: ChimeraBuiltin? = nil,
        name: String = "",
        prompt: String = "",
        provider: ProviderKind? = nil,
        model: String? = nil,
        effort: String? = nil,
        reason: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.builtin = builtin
        self.name = name
        self.prompt = prompt
        self.provider = provider
        self.model = model
        self.effort = effort
        self.reason = reason
        self.enabled = enabled
    }

    var isApplicable: Bool {
        builtin != nil || (!name.trimmed.isEmpty && !prompt.trimmed.isEmpty)
    }

    var pick: ChimeraPick? {
        get {
            provider.map {
                ChimeraPick(
                    provider: $0,
                    model: model?.trimmed.nilIfEmpty,
                    effort: effort?.trimmed.nilIfEmpty
                )
            }
        }
        set {
            provider = newValue?.provider
            model = newValue?.model
            effort = newValue?.effort
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, builtin, name, prompt, provider, model, effort, reason, enabled
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawBuiltin = (try? container.decodeIfPresent(String.self, forKey: .builtin))?.trimmed.nilIfEmpty
        if let rawBuiltin {
            guard let matched = ChimeraBuiltin(rawValue: rawBuiltin) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .builtin,
                    in: container,
                    debugDescription: "Unrecognized ChimeraBuiltin: \(rawBuiltin)"
                )
            }
            builtin = matched
        } else {
            builtin = nil
        }
        let decodedID = (try? container.decodeIfPresent(String.self, forKey: .id))?.trimmed.nilIfEmpty
        id = decodedID ?? builtin?.rawValue ?? UUID().uuidString
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        prompt = (try? container.decodeIfPresent(String.self, forKey: .prompt)) ?? ""
        if builtin == nil && (name.trimmed.isEmpty || prompt.trimmed.isEmpty) {
            throw DecodingError.dataCorruptedError(
                forKey: .name,
                in: container,
                debugDescription: "Custom role proposal requires both name and prompt"
            )
        }
        let rawProvider = (try? container.decodeIfPresent(String.self, forKey: .provider))?.trimmed.nilIfEmpty
        provider = rawProvider.flatMap { ProviderKind(storedValue: $0) }
        let decodedModel = (try? container.decodeIfPresent(String.self, forKey: .model))?.trimmed.nilIfEmpty
        model = migratedChimeraTivanoCodeModel(decodedModel, rawProvider: rawProvider)
        effort = (try? container.decodeIfPresent(String.self, forKey: .effort))?.trimmed.nilIfEmpty
        reason = (try? container.decodeIfPresent(String.self, forKey: .reason)) ?? ""
        enabled = (try? container.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
    }
}

private struct LenientProposalItem: Decodable {
    let value: ChimeraRoleProposalItem?

    init(from decoder: Decoder) throws {
        value = try? ChimeraRoleProposalItem(from: decoder)
    }
}

struct ChimeraRoleProposal: Codable, Hashable, Sendable {
    static let fenceInfo = "chimera-roles"

    var items: [ChimeraRoleProposalItem]
    var rejectedCount: Int

    init(items: [ChimeraRoleProposalItem], rejectedCount: Int = 0) {
        self.items = items
        self.rejectedCount = rejectedCount
    }

    private enum CodingKeys: String, CodingKey {
        case items
        case roles
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawItems: [LenientProposalItem]
        if let decoded = try container.decodeIfPresent([LenientProposalItem].self, forKey: .items) {
            rawItems = decoded
        } else if let decoded = try container.decodeIfPresent([LenientProposalItem].self, forKey: .roles) {
            rawItems = decoded
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.items,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing items or roles array")
            )
        }
        let valid = rawItems.compactMap(\.value).filter(\.isApplicable)
        items = valid
        rejectedCount = max(0, rawItems.count - valid.count)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(items, forKey: .items)
    }

    static func parse(json: String) -> ChimeraRoleProposal? {
        let trimmed = json.trimmed
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([LenientProposalItem].self, from: data) {
            let valid = list.compactMap(\.value).filter(\.isApplicable)
            guard !valid.isEmpty else { return nil }
            return ChimeraRoleProposal(items: valid, rejectedCount: max(0, list.count - valid.count))
        }
        if let proposal = try? decoder.decode(ChimeraRoleProposal.self, from: data) {
            return proposal.items.isEmpty ? nil : proposal
        }
        return nil
    }
}

struct ChimeraCastingRow: Identifiable, Hashable, Sendable {
    var id: UUID
    var role: String
    var task: String
    var prefill: ChimeraPick?
    var presetID: ChimeraPreset.ID? = nil
}

struct ChimeraCasting: Hashable, Sendable {
    var batchID: UUID
    var rows: [ChimeraCastingRow]
}

enum ChimeraDelegationResolution: Equatable, Sendable {
    case enabled(ChimeraPreset)
    case disabled(roleName: String)
    case adHoc
}

enum ChimeraPrompts {
    static func roleKey(_ role: String) -> String { role.trimmed.lowercased() }

    static func usablePresets(from presets: [ChimeraPreset]) -> [ChimeraPreset] {
        ChimeraPreset.ordered(presets).filter(\.isUsable)
    }

    static func disabledRoleNames(from presets: [ChimeraPreset]) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for preset in ChimeraPreset.ordered(presets) where !preset.enabled {
            let name = preset.briefName.trimmed
            guard !name.isEmpty else { continue }
            if seen.insert(roleKey(name)).inserted {
                names.append(name)
            }
        }
        return names
    }

    static func identityLines(from presets: [ChimeraPreset]) -> [String] {
        usablePresets(from: presets).enumerated().compactMap {
            identityLine(number: $0.offset + 1, preset: $0.element)
        }
    }

    static func matchesRole(
        _ role: String,
        preset: ChimeraPreset,
        localizedBuiltinTitle: ((ChimeraBuiltin) -> String)? = nil
    ) -> Bool {
        let target = roleKey(role)
        guard !target.isEmpty else { return false }
        if roleKey(preset.briefName) == target || roleKey(preset.name) == target {
            return true
        }
        if let builtin = preset.builtin {
            if roleKey(builtin.title) == target { return true }
            if let localized = localizedBuiltinTitle?(builtin), roleKey(localized) == target {
                return true
            }
        }
        return false
    }

    static func resolveDelegation(
        identityNumber: Int?,
        role: String,
        sessionPresets: [ChimeraPreset],
        livePresets: [ChimeraPreset],
        localizedBuiltinTitle: ((ChimeraBuiltin) -> String)? = nil
    ) -> ChimeraDelegationResolution {
        let enabledLive = livePresets.filter(\.isUsable)
        let disabledLive = livePresets.filter { !$0.enabled }
        if let number = identityNumber {
            let sessionPreset = (number > 0 && number <= sessionPresets.count) ? sessionPresets[number - 1] : nil
            if let sessionPreset {
                let live = livePresets.first(where: { $0.id == sessionPreset.id })
                    ?? sessionPreset.builtin.flatMap { builtin in livePresets.first(where: { $0.builtin == builtin }) }
                if let live {
                    if let disabledMatch = disabledLive.first(where: {
                        matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
                    }), !matchesRole(role, preset: live, localizedBuiltinTitle: localizedBuiltinTitle) {
                        return .disabled(roleName: disabledMatch.briefName.nilIfEmpty ?? role)
                    }
                    if live.isUsable {
                        return .enabled(live)
                    } else {
                        return .disabled(roleName: live.briefName.nilIfEmpty ?? role)
                    }
                } else {
                    return .disabled(roleName: sessionPreset.briefName.nilIfEmpty ?? role)
                }
            } else {
                if let disabledMatch = disabledLive.first(where: {
                    matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
                }) {
                    return .disabled(roleName: disabledMatch.briefName.nilIfEmpty ?? role)
                }
                return .disabled(roleName: role)
            }
        } else {
            if enabledLive.contains(where: {
                matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
            }) {
                return .adHoc
            }
            if let disabledMatch = disabledLive.first(where: {
                matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
            }) {
                return .disabled(roleName: disabledMatch.briefName.nilIfEmpty ?? role)
            }
            return .adHoc
        }
    }

    static func isDisabledRole(
        _ role: String,
        presetID: ChimeraPreset.ID?,
        livePresets: [ChimeraPreset],
        localizedBuiltinTitle: ((ChimeraBuiltin) -> String)? = nil
    ) -> Bool {
        if let presetID {
            guard let live = livePresets.first(where: { $0.id == presetID }) else { return true }
            if !live.isUsable { return true }
            if !matchesRole(role, preset: live, localizedBuiltinTitle: localizedBuiltinTitle),
               livePresets.contains(where: {
                   !$0.enabled && matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
               }) {
                return true
            }
            return false
        }
        let enabledLive = livePresets.filter(\.isUsable)
        if enabledLive.contains(where: {
            matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
        }) {
            return false
        }
        return livePresets.contains(where: {
            !$0.enabled && matchesRole(role, preset: $0, localizedBuiltinTitle: localizedBuiltinTitle)
        })
    }

    static func identityLine(number: Int, preset: ChimeraPreset) -> String? {
        guard preset.isUsable else { return nil }
        let name = preset.briefName.nilIfEmpty ?? "Unnamed"
        let prompt = preset.effectivePrompt
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmed
            .prefix(240)
        let model = preset.pick?.briefLabel ?? "your own model"
        return "\(number). \(name): \(prompt), \(model)"
    }

    static func policy(_ launch: HydraLaunch, disabledRoles: [String] = []) -> String {
        var hydra = launch
        hydra.isChimera = false
        let presets = launch.chimeraPresets.isEmpty ? "" : "\nThe user's sub-agent identities (number. name: what it does, model):\n" + launch.chimeraPresets.joined(separator: "\n")
        let disabled = disabledRoles.isEmpty ? "" : "\nDisabled identities (turned off by the user - do not invoke or recreate them): " + disabledRoles.joined(separator: ", ") + "."
        let suggestions = " Give every entry a short role title. When one of the user's identities fits that role, add \"identity\": <its number> and use the identity's name as the role title; combine different identities across roles as the job needs. Omit identity when none fits; that role runs on your own model. Never name models elsewhere."
        let dispatch = launch.chimeraAutoDispatch
            ? "\nHeads go out at once without the user's confirmation, so pick identities carefully."
            : "\nThe user confirms or changes each role's model in a casting card before heads start."
        return HydraPrompts.v2Policy(hydra)
            .replacingOccurrences(of: "[Hydra 2]", with: "[Chimera]")
            .replacingOccurrences(of: "```hydra", with: "```chimera")
            .replacingOccurrences(of: "[{\"task\":", with: "[{\"role\": \"short clear job title\", \"task\":")
            + "\nEvery new entry needs a short clear job title in \"role\"; never include model or profile fields. A continue entry keeps the head's earlier model." + suggestions + dispatch + presets + disabled
            + "\nThis Chimera policy replaces any Hydra delegation rules given earlier in this conversation."
    }
}
