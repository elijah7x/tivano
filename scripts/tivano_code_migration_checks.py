#!/usr/bin/env python3
"""Offline checks for Tivano Code BYOK provider/model migration, chip naming,
endpoint-grouped model family preservation, and stale fallback maxOutputTokens migration.

Compiles real production Core and BYOKCatalog Swift sources directly with
`xcrun swiftc -swift-version 6 -parse-as-library` inside a temporary directory;
`PlanLimits`, `ResetCreditError`, `PlanLimitsReader.windowTitle/planName`, and
`ProviderCredits` are lifted verbatim from their production files so their heavy
usage-reader closures stay out of the build. No App launch, network, Keychain,
or user data is touched.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]

PRODUCTION_SOURCES = (
    "Tivano/Core/Models/BYOKConfig.swift",
    "Tivano/Core/Models/Provider.swift",
    "Tivano/Core/Models/ModelFamilies.swift",
    "Tivano/Core/Models/Hydra.swift",
    "Tivano/Core/Models/Hydra2.swift",
    "Tivano/Core/Models/Chimera.swift",
    "Tivano/Core/Models/Library.swift",
    "Tivano/Core/Models/TokenSpend.swift",
    "Tivano/Core/Models/Timeline.swift",
    "Tivano/Core/Models/FileChangeSummary.swift",
    "Tivano/Core/Models/ThreadContinuation.swift",
    "Tivano/Core/Models/LocalControl.swift",
    "Tivano/Core/Models/ProviderAccount.swift",
    "Tivano/Core/Models/DshAgentMode.swift",
    "Tivano/Core/Models/ZaiRegion.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/Text.swift",
    "Tivano/Core/Support/Formatting.swift",
    "Tivano/Core/Support/JSONValue.swift",
    "Tivano/Core/Support/CaptureRun.swift",
    "Tivano/Core/Support/PermissionLowering.swift",
    "Tivano/Core/Support/SSEByteFramer.swift",
    "Tivano/Services/Providers/OpenAICompatibleAPI.swift",
    "Tivano/Services/Providers/DeepSeekAPI.swift",
    "Tivano/Services/Providers/MetaAPI.swift",
    "Tivano/Services/Providers/ZaiAPI.swift",
    "Tivano/Services/Providers/TivanoCode/AgentMessage.swift",
    "Tivano/Services/Providers/TivanoCode/MessageTransformer.swift",
    "Tivano/Services/Providers/TivanoCode/WireTransport.swift",
    "Tivano/Services/Providers/TivanoCode/OpenAIChatTransport.swift",
    "Tivano/Services/Providers/TivanoCode/OpenAIResponsesTransport.swift",
    "Tivano/Services/Providers/TivanoCode/AnthropicMessagesTransport.swift",
    "Tivano/Services/Providers/TivanoCode/GeminiNativeTransport.swift",
    "Tivano/Services/Providers/TivanoCode/BYOKCatalog.swift",
)

PLAN_LIMITS_PATH = "Tivano/Services/Providers/PlanLimits.swift"
PROVIDER_CREDITS_PATH = "Tivano/Services/Providers/ProviderCredits.swift"

SHIMS_SWIFT = r'''import Foundation

extension HydraPrompts {
    static func v2Policy(_ launch: HydraLaunch) -> String { "" }
    static func delegation(fromEntry entry: JSONValue) -> HydraDelegation? { nil }
}

enum ProviderError: LocalizedError, Sendable {
    case notRunning
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notRunning: "The agent session is not running."
        case .failed(let message): message
        }
    }
}
'''

CHECKS_MAIN_SWIFT = r'''import Foundation
import Darwin

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message) }
}

func decodeJSON<T: Decodable>(_ type: T.Type, _ json: String, decoder: JSONDecoder = .storage) throws -> T {
    try decoder.decode(type, from: Data(json.utf8))
}

func testProviderKindStoredValue() throws {
    for retired in ["deepseek", "meta", "zai"] {
        try require(
            ProviderKind(storedValue: retired) == .tivanoCode,
            "ProviderKind(storedValue: \(retired)) must map to .tivanoCode"
        )
        let decoded = try decodeJSON(ProviderKind.self, "\"\(retired)\"")
        try require(
            decoded == .tivanoCode,
            "JSONDecoder ProviderKind(\(retired)) must decode as .tivanoCode"
        )
    }

    try require(ProviderKind(storedValue: "tivanoCode") == .tivanoCode, "tivanoCode maps to .tivanoCode")
    try require(ProviderKind(storedValue: "opencodeGo") == .opencode, "retired opencodeGo maps to .opencode")
    try require(ProviderKind(storedValue: "cursor") == .grok, "retired cursor maps to .grok")
    try require(ProviderKind(storedValue: "unknown-provider-xyz") == nil, "unknown stored value must return nil")

    let expectedCLI: [ProviderKind] = [
        .codex, .claude, .opencode, .grok, .devin, .antigravity,
        .copilot, .commandcode, .pi, .kimi, .omp, .dsh, .minimaxCode, .zcode,
    ]
    for provider in expectedCLI {
        try require(provider.group == .agentCLI, "\(provider) must stay in .agentCLI group")
        try require(
            ProviderKind(storedValue: provider.rawValue) == provider,
            "ProviderKind(storedValue: \(provider.rawValue)) must preserve CLI provider"
        )
        let decoded = try decodeJSON(ProviderKind.self, "\"\(provider.rawValue)\"")
        try require(decoded == provider, "JSONDecoder must preserve CLI provider \(provider.rawValue)")
    }
    try require(ProviderKind.tivanoCode.group == .tivanoCode, ".tivanoCode must be in .tivanoCode group")

    print("PASS ProviderKind(storedValue:) maps deepseek/meta/zai to .tivanoCode and preserves CLI providers")
}

func testMigratedTivanoCodeModelIdempotence() throws {
    // DeepSeek cases from contract
    try require(
        ProviderKind.migratedTivanoCodeModel("deepseek/deepseek-v4-pro", fromRawProvider: "deepseek", fillDefault: true)
            == "deepseek/deepseek-v4-pro",
        "already-prefixed deepseek model must stay unchanged (fillDefault: true)"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("deepseek/deepseek-v4-pro", fromRawProvider: "deepseek", fillDefault: false)
            == "deepseek/deepseek-v4-pro",
        "already-prefixed deepseek model must stay unchanged (fillDefault: false)"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("deepseek-reasoner", fromRawProvider: "deepseek", fillDefault: true)
            == "deepseek/deepseek-reasoner",
        "unprefixed deepseek-reasoner must gain deepseek/ prefix (fillDefault: true)"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("deepseek-reasoner", fromRawProvider: "deepseek", fillDefault: false)
            == "deepseek/deepseek-reasoner",
        "unprefixed deepseek-reasoner must gain deepseek/ prefix (fillDefault: false)"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel(nil, fromRawProvider: "deepseek", fillDefault: true)
            == "deepseek/deepseek-v4-pro",
        "nil model with fillDefault: true must materialize deepseek/deepseek-v4-pro"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel(nil, fromRawProvider: "deepseek", fillDefault: false) == nil,
        "nil model with fillDefault: false must stay nil"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("   ", fromRawProvider: "deepseek", fillDefault: true)
            == "deepseek/deepseek-v4-pro",
        "whitespace model with fillDefault: true must materialize default"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("   ", fromRawProvider: "deepseek", fillDefault: false) == nil,
        "whitespace model with fillDefault: false must return nil"
    )

    // Meta and Z.ai defaults + repeated-call idempotence
    let cases: [(raw: String, bare: String, expectedDefault: String)] = [
        ("deepseek", "deepseek-chat", "deepseek/deepseek-v4-pro"),
        ("meta", "llama-4-scout", "meta/muse-spark-1.3"),
        ("zai", "glm-5.3-flash", "zai/glm-5.3"),
    ]
    for item in cases {
        let filled = ProviderKind.migratedTivanoCodeModel(nil, fromRawProvider: item.raw, fillDefault: true)
        try require(filled == item.expectedDefault, "\(item.raw) nil default mismatch: got \(String(describing: filled))")
        let filledAgain = ProviderKind.migratedTivanoCodeModel(filled, fromRawProvider: item.raw, fillDefault: true)
        try require(filledAgain == filled, "\(item.raw) default migration must be idempotent")

        let prefixed = ProviderKind.migratedTivanoCodeModel(item.bare, fromRawProvider: item.raw, fillDefault: true)
        try require(prefixed == "\(item.raw)/\(item.bare)", "\(item.raw) bare model prefix mismatch")
        let prefixedAgain = ProviderKind.migratedTivanoCodeModel(prefixed, fromRawProvider: item.raw, fillDefault: true)
        try require(prefixedAgain == prefixed, "\(item.raw) prefixed model migration must be idempotent")
    }

    // Non-retired providers pass through verbatim
    try require(
        ProviderKind.migratedTivanoCodeModel("claude-sonnet-4-6", fromRawProvider: "claude", fillDefault: true)
            == "claude-sonnet-4-6",
        "non-retired claude model must remain untouched"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel(nil, fromRawProvider: "codex", fillDefault: true) == nil,
        "non-retired codex nil model must remain nil"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("openai/gpt-5.4", fromRawProvider: "tivanoCode", fillDefault: true)
            == "openai/gpt-5.4",
        "tivanoCode model must remain untouched"
    )
    try require(
        ProviderKind.migratedTivanoCodeModel("deepseek-reasoner", fromRawProvider: nil, fillDefault: true)
            == "deepseek-reasoner",
        "nil raw provider must return model unchanged"
    )

    print("PASS ProviderKind.migratedTivanoCodeModel prefixing, defaults, and idempotence")
}

func testChatThreadMigration() throws {
    let deepseekID = UUID()
    let deepseekExplicit = try decodeJSON(ChatThread.self, """
    {
      "id": "\(deepseekID.uuidString)",
      "provider": "deepseek",
      "model": "deepseek-reasoner"
    }
    """)
    try require(deepseekExplicit.id == deepseekID, "deepseek thread id")
    try require(deepseekExplicit.provider == .tivanoCode, "deepseek ChatThread provider must migrate to .tivanoCode")
    try require(
        deepseekExplicit.model == "deepseek/deepseek-reasoner",
        "deepseek ChatThread explicit model must prefix to deepseek/deepseek-reasoner"
    )

    let deepseekDefault = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "deepseek"
    }
    """)
    try require(deepseekDefault.provider == .tivanoCode, "deepseek nil-model provider must migrate to .tivanoCode")
    try require(
        deepseekDefault.model == "deepseek/deepseek-v4-pro",
        "deepseek nil-model ChatThread must fill default deepseek/deepseek-v4-pro"
    )

    let metaDefault = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "meta"
    }
    """)
    try require(metaDefault.provider == .tivanoCode, "meta ChatThread provider must migrate to .tivanoCode")
    try require(
        metaDefault.model == "meta/muse-spark-1.3",
        "meta nil-model ChatThread must fill default meta/muse-spark-1.3"
    )

    let metaAlreadyPrefixed = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "meta",
      "model": "meta/muse-spark-1.3"
    }
    """)
    try require(
        metaAlreadyPrefixed.model == "meta/muse-spark-1.3",
        "meta ChatThread already-prefixed model must stay idempotent"
    )

    let zaiExplicit = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "zai",
      "model": "glm-5.3"
    }
    """)
    try require(zaiExplicit.provider == .tivanoCode, "zai ChatThread provider must migrate to .tivanoCode")
    try require(
        zaiExplicit.model == "zai/glm-5.3",
        "zai ChatThread explicit model must prefix to zai/glm-5.3"
    )

    let zaiDefault = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "zai"
    }
    """)
    try require(zaiDefault.provider == .tivanoCode, "zai nil-model ChatThread provider")
    try require(zaiDefault.model == "zai/glm-5.3", "zai nil-model ChatThread must fill default zai/glm-5.3")

    // ProviderSwitchOrigin migration from retired API-key provider
    let switchOrigin = try decodeJSON(ProviderSwitchOrigin.self, """
    {
      "provider": "meta",
      "fastMode": false,
      "runtimeMode": "supervised",
      "interactionMode": "build",
      "hydraEnabled": true,
      "hydraEnabledIsExplicit": true
    }
    """)
    try require(switchOrigin.provider == .tivanoCode, "ProviderSwitchOrigin retired provider must migrate to .tivanoCode")
    try require(switchOrigin.model == "meta/muse-spark-1.3", "ProviderSwitchOrigin retired model must fill default")

    // Existing CLI ChatThread stays untouched
    let claudeThread = try decodeJSON(ChatThread.self, """
    {
      "id": "\(UUID().uuidString)",
      "provider": "claude",
      "model": "claude-sonnet-4-6",
      "providerSessionID": "claude-sess-42"
    }
    """)
    try require(claudeThread.provider == .claude, "claude ChatThread provider preserved")
    try require(claudeThread.model == "claude-sonnet-4-6", "claude ChatThread model preserved")
    try require(claudeThread.providerSessionID == "claude-sess-42", "claude ChatThread session ID preserved")

    print("PASS ChatThread and ProviderSwitchOrigin migration from deepseek/meta/zai to .tivanoCode")
}

func testHydraPairMigration() throws {
    // 1. Retired lead with nil orchestratorModel keeps nil widened so any Tivano Code model works
    let widenedLead = try decodeJSON(HydraPair.self, """
    {
      "provider": "deepseek"
    }
    """)
    try require(widenedLead.provider == .tivanoCode, "retired deepseek HydraPair lead must map to .tivanoCode")
    try require(
        widenedLead.orchestratorModel == nil,
        "retired HydraPair with nil orchestratorModel must stay nil"
    )
    try require(widenedLead.workerProvider == nil, "omitted workerProvider stays nil")
    try require(widenedLead.workerModel == nil, "omitted workerModel on same-provider pair stays nil")

    // 2. Explicit orchestratorModel and workerModel on retired lead get prefixed
    let explicitLead = try decodeJSON(HydraPair.self, """
    {
      "provider": "deepseek",
      "orchestratorModel": "deepseek-reasoner",
      "workerModel": "deepseek-chat"
    }
    """)
    try require(explicitLead.provider == .tivanoCode, "explicit deepseek HydraPair lead maps to .tivanoCode")
    try require(
        explicitLead.orchestratorModel == "deepseek/deepseek-reasoner",
        "explicit orchestratorModel must be prefixed"
    )
    try require(
        explicitLead.workerModel == "deepseek/deepseek-chat",
        "explicit workerModel inheriting retired lead provider must be prefixed"
    )

    // 3. CLI lead ("claude") with retired workerProvider ("zai") and nil workerModel materializes zai/glm-5.3
    let claudeOverZai = try decodeJSON(HydraPair.self, """
    {
      "provider": "claude",
      "workerProvider": "zai"
    }
    """)
    try require(claudeOverZai.provider == .claude, "claude lead preserved")
    try require(claudeOverZai.orchestratorModel == nil, "claude nil orchestratorModel preserved")
    try require(claudeOverZai.workerProvider == .tivanoCode, "retired zai workerProvider maps to .tivanoCode")
    try require(
        claudeOverZai.workerModel == "zai/glm-5.3",
        "claude -> zai pair must materialize workerModel default zai/glm-5.3"
    )

    // 4. Retired lead ("deepseek") with DIFFERENT retired workerProvider ("zai") materializes zai/glm-5.3
    let deepseekOverZai = try decodeJSON(HydraPair.self, """
    {
      "provider": "deepseek",
      "workerProvider": "zai"
    }
    """)
    try require(deepseekOverZai.provider == .tivanoCode, "deepseek lead maps to .tivanoCode")
    try require(deepseekOverZai.orchestratorModel == nil, "deepseek nil orchestratorModel stays widened nil")
    try require(deepseekOverZai.workerProvider == .tivanoCode, "zai workerProvider maps to .tivanoCode")
    try require(
        deepseekOverZai.workerModel == "zai/glm-5.3",
        "deepseek -> zai pair must materialize workerModel default zai/glm-5.3"
    )

    // 5. Same retired raw provider for lead and worker leaves nil workerModel as nil (inherits lead)
    let deepseekOverDeepseek = try decodeJSON(HydraPair.self, """
    {
      "provider": "deepseek",
      "workerProvider": "deepseek"
    }
    """)
    try require(deepseekOverDeepseek.provider == .tivanoCode, "same-provider retired lead maps to .tivanoCode")
    try require(deepseekOverDeepseek.workerProvider == .tivanoCode, "same-provider retired worker maps to .tivanoCode")
    try require(
        deepseekOverDeepseek.workerModel == nil,
        "same raw retired provider for lead and worker must keep workerModel nil"
    )

    // 6. Head profiles migrate both explicit retired provider overrides and inherited worker provider models
    let withProfiles = try decodeJSON(HydraPair.self, """
    {
      "provider": "claude",
      "workerProvider": "deepseek",
      "headProfiles": [
        {"name": "fast", "provider": "meta"},
        {"name": "reason", "model": "deepseek-reasoner"},
        {"name": "already", "provider": "zai", "model": "zai/glm-5.3"}
      ]
    }
    """)
    try require(withProfiles.headProfiles.count == 3, "expected 3 decoded headProfiles")
    try require(
        withProfiles.headProfiles[0].provider == .tivanoCode
            && withProfiles.headProfiles[0].model == "meta/muse-spark-1.3",
        "headProfile overriding to retired meta must materialize meta/muse-spark-1.3"
    )
    try require(
        withProfiles.headProfiles[1].provider == nil
            && withProfiles.headProfiles[1].model == "deepseek/deepseek-reasoner",
        "headProfile inheriting retired deepseek workerProvider must prefix its bare model"
    )
    try require(
        withProfiles.headProfiles[2].provider == .tivanoCode
            && withProfiles.headProfiles[2].model == "zai/glm-5.3",
        "headProfile already prefixed must stay idempotent"
    )

    print("PASS HydraPair migration (widened nil orchestrator, prefixed explicit models, cross-provider worker defaults, headProfiles)")
}

func testChimeraPickAndTokenSpendMigration() throws {
    // ChimeraPick: retired providers migrate and fillDefault == true
    let pickDeepseek = try decodeJSON(ChimeraPick.self, """
    {"provider": "deepseek", "model": "deepseek-reasoner", "effort": "high"}
    """)
    try require(pickDeepseek.provider == .tivanoCode, "ChimeraPick deepseek provider")
    try require(pickDeepseek.model == "deepseek/deepseek-reasoner", "ChimeraPick deepseek model prefixed")
    try require(pickDeepseek.effort == "high", "ChimeraPick effort preserved")

    let pickMetaDefault = try decodeJSON(ChimeraPick.self, """
    {"provider": "meta"}
    """)
    try require(pickMetaDefault.provider == .tivanoCode, "ChimeraPick meta provider")
    try require(pickMetaDefault.model == "meta/muse-spark-1.3", "ChimeraPick nil model fills meta default")

    let pickZaiPrefixed = try decodeJSON(ChimeraPick.self, """
    {"provider": "zai", "model": "zai/glm-5.3"}
    """)
    try require(pickZaiPrefixed.provider == .tivanoCode, "ChimeraPick zai provider")
    try require(pickZaiPrefixed.model == "zai/glm-5.3", "ChimeraPick prefixed model stays idempotent")

    let pickClaude = try decodeJSON(ChimeraPick.self, """
    {"provider": "claude", "model": "claude-sonnet-4-6"}
    """)
    try require(pickClaude.provider == .claude && pickClaude.model == "claude-sonnet-4-6", "ChimeraPick CLI preserved")

    // ChimeraRoleProposal also migrates retired providers cleanly
    let proposalJSON = """
    [
      {"builtin": "scout", "provider": "deepseek", "model": "deepseek-chat"},
      {"builtin": "builder", "provider": "zai"}
    ]
    """
    guard let proposal = ChimeraRoleProposal.parse(json: proposalJSON) else {
        throw CheckFailure("ChimeraRoleProposal failed to parse retired providers")
    }
    try require(proposal.items.count == 2, "expected 2 proposal items")
    try require(
        proposal.items[0].provider == .tivanoCode && proposal.items[0].model == "deepseek/deepseek-chat",
        "ChimeraRoleProposalItem deepseek migration"
    )
    try require(
        proposal.items[1].provider == .tivanoCode && proposal.items[1].model == "zai/glm-5.3",
        "ChimeraRoleProposalItem zai default migration"
    )

    // TokenSpend: retired providers migrate with fillDefault == false
    let spendDeepseek = try decodeJSON(TokenSpend.self, """
    {"provider": "deepseek", "totalTokens": 1200, "inputTokens": 900, "outputTokens": 300, "model": "deepseek-reasoner"}
    """)
    try require(spendDeepseek.provider == .tivanoCode, "TokenSpend deepseek provider")
    try require(spendDeepseek.totalTokens == 1200, "TokenSpend totalTokens preserved")
    try require(spendDeepseek.model == "deepseek/deepseek-reasoner", "TokenSpend bare model prefixed")

    let spendMetaNil = try decodeJSON(TokenSpend.self, """
    {"provider": "meta", "totalTokens": 500}
    """)
    try require(spendMetaNil.provider == .tivanoCode, "TokenSpend meta provider")
    try require(spendMetaNil.model == nil, "TokenSpend nil model stays nil (fillDefault: false)")

    let spendZaiPrefixed = try decodeJSON(TokenSpend.self, """
    {"provider": "zai", "totalTokens": 800, "model": "zai/glm-5.3"}
    """)
    try require(spendZaiPrefixed.provider == .tivanoCode, "TokenSpend zai provider")
    try require(spendZaiPrefixed.model == "zai/glm-5.3", "TokenSpend already-prefixed model stays idempotent")

    let spendCodex = try decodeJSON(TokenSpend.self, """
    {"provider": "codex", "totalTokens": 300, "model": "gpt-5.4"}
    """)
    try require(spendCodex.provider == .codex && spendCodex.model == "gpt-5.4", "TokenSpend CLI preserved")

    print("PASS ChimeraPick, ChimeraRoleProposal, and TokenSpend migration")
}

func testChipNameAndModelFamilies() throws {
    // ModelOption.chipName(for: .tivanoCode) preserves vendor prefixes while .claude strips "Claude "
    let claudeOption = ModelOption(id: "anthropic/claude-sonnet-4-6", name: "Claude Sonnet 4.6 (200k)")
    try require(
        claudeOption.chipName(for: .tivanoCode) == "Claude Sonnet 4.6",
        "chipName(for: .tivanoCode) must preserve 'Claude ' prefix and trim parenthetical, got \(claudeOption.chipName(for: .tivanoCode))"
    )
    try require(
        claudeOption.chipName(for: .claude) == "Sonnet 4.6",
        "chipName(for: .claude) must strip 'Claude ' prefix, got \(claudeOption.chipName(for: .claude))"
    )

    let deepseekOption = ModelOption(id: "deepseek/deepseek-v4-pro", name: "DeepSeek V4 Pro · Reasoning")
    try require(
        deepseekOption.chipName(for: .tivanoCode) == "DeepSeek V4 Pro",
        "chipName(for: .tivanoCode) must preserve 'DeepSeek ' prefix, got \(deepseekOption.chipName(for: .tivanoCode))"
    )
    try require(
        deepseekOption.chipName(for: .dsh) == "V4 Pro",
        "chipName(for: .dsh) must strip 'DeepSeek ' prefix, got \(deepseekOption.chipName(for: .dsh))"
    )

    let gptOption = ModelOption(id: "openai/gpt-5.4", name: "GPT-5.4 (Preview)")
    try require(
        gptOption.chipName(for: .tivanoCode) == "GPT 5.4",
        "chipName(for: .tivanoCode) must preserve 'GPT ' prefix, got \(gptOption.chipName(for: .tivanoCode))"
    )
    try require(
        gptOption.chipName(for: .codex) == "5.4",
        "chipName(for: .codex) must strip 'GPT-' prefix, got \(gptOption.chipName(for: .codex))"
    )

    let idFallbackOption = ModelOption(id: "openrouter/claude-opus-4-6", name: "openrouter/claude-opus-4-6")
    try require(
        idFallbackOption.chipName(for: .tivanoCode) == "claude opus 4 6",
        "chipName(for: .tivanoCode) on route/id name must strip route prefix and preserve vendor"
    )
    try require(
        idFallbackOption.chipName(for: .claude) == "opus 4 6",
        "chipName(for: .claude) on route/id name must strip vendor prefix"
    )

    // ModelFamilies.collapsed keeps identical model names on distinct option.group endpoints separate
    let crossEndpointOptions = [
        ModelOption(id: "anthropic/claude-sonnet-4-6", name: "Claude Sonnet 4.6", group: "Anthropic"),
        ModelOption(id: "openrouter/claude-sonnet-4-6", name: "Claude Sonnet 4.6", group: "OpenRouter"),
        ModelOption(id: "ollama/claude-sonnet-4-6", name: "Claude Sonnet 4.6", group: "Ollama"),
    ]
    let collapsed = ModelFamilies.collapsed(crossEndpointOptions)
    try require(
        collapsed.count == 3,
        "ModelFamilies.collapsed must keep identical model names on distinct option.group endpoints separate (got \(collapsed.count))"
    )
    try require(
        collapsed.map(\.id) == crossEndpointOptions.map(\.id),
        "collapsed must preserve all distinct endpoint model IDs"
    )
    try require(
        collapsed.map(\.group) == ["Anthropic", "OpenRouter", "Ollama"],
        "collapsed must preserve each option.group"
    )
    try require(
        collapsed.allSatisfy { $0.variants.isEmpty },
        "identical names across endpoints must not merge into variants"
    )

    // ModelFamilies.lineages also keeps identical model names on distinct groups in separate lineages
    let layout = ModelFamilies.lineages(crossEndpointOptions)
    try require(
        layout.lineages.count == 3,
        "ModelFamilies.lineages must keep distinct option.group endpoints in separate lineages"
    )
    try require(
        crossEndpointOptions[0].label(among: crossEndpointOptions) == "Claude Sonnet 4.6 · Anthropic"
            && crossEndpointOptions[1].label(among: crossEndpointOptions) == "Claude Sonnet 4.6 · OpenRouter",
        "ModelOption.label(among:) must disambiguate identical names across distinct groups"
    )

    // Sanity check: genuine variants on a single provider still collapse properly
    let singleGroupVariants = [
        ModelOption(id: "grok-4-7", name: "Grok 4.7"),
        ModelOption(id: "grok-4-7-fast", name: "Grok 4.7 Fast"),
    ]
    let collapsedVariants = ModelFamilies.collapsed(singleGroupVariants)
    try require(
        collapsedVariants.count == 1 && collapsedVariants[0].variants.count == 2 && collapsedVariants[0].supportsFast,
        "ModelFamilies.collapsed must still collapse genuine Fast variants"
    )

    print("PASS ModelOption.chipName(for:) vendor preservation and ModelFamilies.collapsed distinct endpoint separation")
}

func testBuiltInPresetCompatMigration() throws {
    // 1. Persisted built-in OpenRouter preset with legacy .none upgrades to .openRouterReasoning
    //    while preserving user-customized name, headers, models, and auth.
    var legacyOpenRouterCompat = WireCompat()
    legacyOpenRouterCompat.thinkingFormat = .none
    legacyOpenRouterCompat.reasoningReplay = .none
    legacyOpenRouterCompat.extraHeaders = ["HTTP-Referer": "https://example.test"]
    let customModel = ModelSpec(id: "anthropic/claude-opus-4-7", name: "Opus 4.7", isCustom: true)
    let legacyOpenRouter = BYOKEndpoint(
        id: "openrouter",
        name: "My OpenRouter",
        presetKind: .openrouter,
        baseURL: "https://openrouter.ai/api/v1",
        wireProtocol: .openAIChat,
        auth: .env(variable: "CUSTOM_OR_KEY"),
        compat: legacyOpenRouterCompat,
        models: [customModel],
        isEnabled: true,
        autoDiscoverModels: false
    )

    // 2. Persisted built-in OpenAI preset with legacy .maxTokens upgrades to .maxCompletionTokens.
    var legacyOpenAICompat = WireCompat()
    legacyOpenAICompat.maxTokensField = .maxTokens
    legacyOpenAICompat.thinkingFormat = .openAIReasoningEffort
    let legacyOpenAI = BYOKEndpoint(
        id: "openai",
        name: "OpenAI",
        presetKind: .openai,
        baseURL: "https://api.openai.com/v1",
        wireProtocol: .openAIChat,
        auth: .keychain(account: "OpenAI API Key"),
        compat: legacyOpenAICompat,
        models: [],
        isEnabled: true,
        autoDiscoverModels: true
    )

    // 3. Customized presets and custom endpoints must remain untouched.
    var proxyOpenRouterCompat = WireCompat()
    proxyOpenRouterCompat.thinkingFormat = .none
    let proxyOpenRouter = BYOKEndpoint(
        id: "openrouter-proxy",
        name: "OpenRouter Proxy",
        presetKind: .openrouter,
        baseURL: "https://gateway.internal/v1",
        wireProtocol: .openAIChat,
        auth: .none,
        compat: proxyOpenRouterCompat
    )

    var explicitOpenRouterCompat = WireCompat()
    explicitOpenRouterCompat.thinkingFormat = .openAIReasoningEffort
    let explicitOpenRouter = BYOKEndpoint(
        id: "openrouter-explicit",
        name: "OpenRouter Explicit",
        presetKind: .openrouter,
        baseURL: "https://openrouter.ai/api/v1",
        wireProtocol: .openAIChat,
        auth: .none,
        compat: explicitOpenRouterCompat
    )

    var customEndpointCompat = WireCompat()
    customEndpointCompat.thinkingFormat = .none
    customEndpointCompat.maxTokensField = .maxTokens
    let customOpenRouter = BYOKEndpoint(
        id: "custom-or",
        name: "Custom OpenRouter",
        presetKind: nil,
        baseURL: "https://openrouter.ai/api/v1",
        wireProtocol: .openAIChat,
        auth: .none,
        compat: customEndpointCompat
    )

    var customOpenAICompat = WireCompat()
    customOpenAICompat.maxTokensField = .omit
    let customOpenAI = BYOKEndpoint(
        id: "openai-omit",
        name: "OpenAI Omit",
        presetKind: .openai,
        baseURL: "https://api.openai.com/v1",
        wireProtocol: .openAIChat,
        auth: .none,
        compat: customOpenAICompat
    )

    var endpoints = [
        legacyOpenRouter,
        legacyOpenAI,
        proxyOpenRouter,
        explicitOpenRouter,
        customOpenRouter,
        customOpenAI,
    ]
    let changedFirst = BYOKEndpoint.migrateBuiltInPresetCompat(&endpoints)
    try require(changedFirst, "migrateBuiltInPresetCompat must report change for legacy built-in presets")
    try require(
        endpoints[0].compat.thinkingFormat == .openRouterReasoning,
        "legacy OpenRouter preset must migrate thinkingFormat from .none to .openRouterReasoning"
    )
    try require(
        endpoints[0].name == "My OpenRouter"
            && endpoints[0].auth == .env(variable: "CUSTOM_OR_KEY")
            && endpoints[0].compat.extraHeaders == ["HTTP-Referer": "https://example.test"]
            && endpoints[0].models == [customModel]
            && endpoints[0].autoDiscoverModels == false,
        "migrated OpenRouter preset must preserve all user customizations"
    )
    try require(
        endpoints[1].compat.maxTokensField == .maxCompletionTokens,
        "legacy OpenAI preset must migrate maxTokensField from .maxTokens to .maxCompletionTokens"
    )
    try require(
        endpoints[2].compat.thinkingFormat == .none,
        "OpenRouter preset pointing at a custom proxy host must stay untouched"
    )
    try require(
        endpoints[3].compat.thinkingFormat == .openAIReasoningEffort,
        "OpenRouter preset with an already-customized thinkingFormat must stay untouched"
    )
    try require(
        endpoints[4].compat.thinkingFormat == .none && endpoints[4].compat.maxTokensField == .maxTokens,
        "custom endpoint (presetKind == nil) must stay untouched"
    )
    try require(
        endpoints[5].compat.maxTokensField == .omit,
        "OpenAI preset with custom maxTokensField (.omit) must stay untouched"
    )

    let changedSecond = BYOKEndpoint.migrateBuiltInPresetCompat(&endpoints)
    try require(!changedSecond, "migrateBuiltInPresetCompat must be idempotent on repeated calls")

    print("PASS BYOKEndpoint.migrateBuiltInPresetCompat upgrades legacy OpenRouter/OpenAI presets while preserving custom configs")
}

func testStaleFallbackMaxOutputTokensMigration() throws {
    var opencodeGo = BYOKCatalog.opencodeGoTemplate()
    opencodeGo.isEnabled = true
    opencodeGo.models = [
        ModelSpec(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", maxOutputTokens: 16_384, isCustom: false),
        ModelSpec(id: "gpt-5.4", name: "GPT-5.4", maxOutputTokens: 16_384, isCustom: false),
        ModelSpec(id: "deepseek-v4.1-flash-custom", name: "Custom DeepSeek", maxOutputTokens: 16_384, isCustom: true),
        ModelSpec(id: "deepseek-v4-pro", name: "Explicit Limit DeepSeek", maxOutputTokens: 8_192, isCustom: false),
    ]

    var deepseek = BYOKCatalog.deepSeekEndpoint()
    deepseek.models = [
        ModelSpec(id: "deepseek-flash", name: "V4.1 Flash", maxOutputTokens: 16_384, isCustom: false),
    ]

    var gemini = BYOKCatalog.geminiTemplate()
    gemini.isEnabled = true
    gemini.models = [
        ModelSpec(id: "gemini-2.0-flash", name: "Gemini 2.0 Flash", maxOutputTokens: 16_384, isCustom: false),
        ModelSpec(
            id: "gemini-2.5-pro",
            name: "Advertised 16K",
            maxOutputTokens: 16_384,
            maxOutputTokensSource: BYOKCatalog.advertisedMaxOutputSource,
            isCustom: false
        ),
    ]

    var endpoints = [opencodeGo, deepseek, gemini]
    let changedFirst = BYOKCatalog.migrateStaleFallbackMaxOutputTokens(&endpoints)
    try require(changedFirst, "migrateStaleFallbackMaxOutputTokens must report change on first run")

    try require(
        endpoints[0].models[0].maxOutputTokens == 131_072,
        "opencode-go/deepseek-v4.1-flash must upgrade 16_384 -> 131_072, got \(endpoints[0].models[0].maxOutputTokens)"
    )
    try require(
        endpoints[0].models[1].maxOutputTokens == 128_000,
        "opencode-go/gpt-5.4 must upgrade 16_384 -> 128_000, got \(endpoints[0].models[1].maxOutputTokens)"
    )
    try require(
        endpoints[0].models[2].maxOutputTokens == 16_384 && endpoints[0].models[2].isCustom,
        "custom model with maxOutputTokens 16_384 must stay untouched, got \(endpoints[0].models[2].maxOutputTokens)"
    )
    try require(
        endpoints[0].models[3].maxOutputTokens == 8_192,
        "explicit non-fallback maxOutputTokens 8_192 must stay untouched, got \(endpoints[0].models[3].maxOutputTokens)"
    )
    try require(
        endpoints[1].models[0].maxOutputTokens == 131_072,
        "deepseek/deepseek-flash must upgrade 16_384 -> 131_072, got \(endpoints[1].models[0].maxOutputTokens)"
    )
    try require(
        endpoints[2].models[0].maxOutputTokens == 65_536,
        "gemini/gemini-2.0-flash must upgrade 16_384 -> 65_536, got \(endpoints[2].models[0].maxOutputTokens)"
    )
    try require(
        endpoints[2].models[1].maxOutputTokens == 16_384
            && endpoints[2].models[1].maxOutputTokensSource == BYOKCatalog.advertisedMaxOutputSource,
        "advertised 16_384 maxOutputTokens must stay untouched during stale fallback migration, got \(endpoints[2].models[1].maxOutputTokens)"
    )

    let changedSecond = BYOKCatalog.migrateStaleFallbackMaxOutputTokens(&endpoints)
    try require(!changedSecond, "migrateStaleFallbackMaxOutputTokens must be idempotent on second run")

    print("PASS BYOKCatalog.migrateStaleFallbackMaxOutputTokens upgrades stale 16_384 models while preserving custom and explicit limits")
}

@main
enum TivanoCodeMigrationChecks {
    static func main() {
        do {
            try testProviderKindStoredValue()
            try testMigratedTivanoCodeModelIdempotence()
            try testChatThreadMigration()
            try testHydraPairMigration()
            try testChimeraPickAndTokenSpendMigration()
            try testChipNameAndModelFamilies()
            try testBuiltInPresetCompatMigration()
            try testStaleFallbackMaxOutputTokensMigration()
            print("OK: tivano code migration checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_required(rel: str) -> str:
    path = ROOT / rel
    if not path.is_file():
        fail(f"missing required source file: {rel}")
    return path.read_text(encoding="utf-8")


def mask_swift(source: str) -> str:
    """Blank out comments and string-literal bodies at equal length, so brace matching sees code only."""
    out = list(source)
    length = len(source)
    i = 0
    stack: list[tuple[str, int]] = []

    def blank(start: int, end: int) -> None:
        for position in range(start, min(end, length)):
            if out[position] != "\n":
                out[position] = " "

    while i < length:
        top = stack[-1][0] if stack else "code"
        if top in ("code", "interp"):
            if source.startswith("//", i):
                end = source.find("\n", i)
                end = length if end < 0 else end
                blank(i, end)
                i = end
                continue
            if source.startswith("/*", i):
                end = source.find("*/", i + 2)
                end = length if end < 0 else end + 2
                blank(i, end)
                i = end
                continue
            if source[i] == "#":
                hashes = i
                while hashes < length and source[hashes] == "#":
                    hashes += 1
                if source.startswith('"""', hashes):
                    stack.append(("multiline", hashes - i))
                    blank(i, hashes + 3)
                    i = hashes + 3
                    continue
                if hashes < length and source[hashes] == '"':
                    stack.append(("string", hashes - i))
                    blank(i, hashes + 1)
                    i = hashes + 1
                    continue
                if hashes < length and source[hashes] == "/":
                    close = "/" + "#" * (hashes - i)
                    end = source.find(close, hashes + 1)
                    end = length if end < 0 else end + len(close)
                    blank(i, end)
                    i = end
                    continue
            if source.startswith('"""', i):
                stack.append(("multiline", 0))
                blank(i, i + 3)
                i += 3
                continue
            if source[i] == '"':
                stack.append(("string", 0))
                blank(i, i + 1)
                i += 1
                continue
            if top == "interp":
                if source[i] == "(":
                    stack[-1] = ("interp", stack[-1][1] + 1)
                elif source[i] == ")":
                    if stack[-1][1] == 0:
                        stack.pop()
                        blank(i, i + 1)
                    else:
                        stack[-1] = ("interp", stack[-1][1] - 1)
            i += 1
            continue

        escape = "\\" + "#" * stack[-1][1]
        if source.startswith(escape + "(", i):
            stack.append(("interp", 0))
            blank(i, i + len(escape) + 1)
            i += len(escape) + 1
            continue
        if source.startswith(escape, i):
            blank(i, i + len(escape) + 1)
            i += len(escape) + 1
            continue
        close = ('"""' if top == "multiline" else '"') + "#" * stack[-1][1]
        if source.startswith(close, i):
            stack.pop()
            blank(i, i + len(close))
            i += len(close)
            continue
        i += 1
    return "".join(out)


def extract_declaration(source: str, masked: str, pattern: str, label: str) -> str:
    """The verbatim text of the single declaration starting at `pattern`, brace-matched on the masked copy."""
    matches = list(re.finditer(pattern, masked, re.MULTILINE))
    if len(matches) != 1:
        fail(f"{label}: expected exactly one declaration matching {pattern!r}, found {len(matches)}")
    start = matches[0].start()
    opened = masked.find("{", matches[0].end())
    if opened < 0:
        fail(f"{label}: declaration has no body")
    depth = 0
    for index in range(opened, len(masked)):
        if masked[index] == "{":
            depth += 1
        elif masked[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    fail(f"{label}: unterminated declaration")


def build_extracted_support() -> str:
    plan_limits = read_required(PLAN_LIMITS_PATH)
    plan_limits_masked = mask_swift(plan_limits)
    credits = read_required(PROVIDER_CREDITS_PATH)

    plan_struct = extract_declaration(plan_limits, plan_limits_masked, r"^struct PlanLimits\b", "PlanLimits.swift struct PlanLimits")
    reset_error = extract_declaration(plan_limits, plan_limits_masked, r"^enum ResetCreditError\b", "PlanLimits.swift enum ResetCreditError")
    window_title = extract_declaration(plan_limits, plan_limits_masked, r"^[ \t]*nonisolated static func windowTitle\(", "PlanLimitsReader.windowTitle")
    plan_name = extract_declaration(plan_limits, plan_limits_masked, r"^[ \t]*nonisolated static func planName\(", "PlanLimitsReader.planName")
    credits_struct = extract_declaration(credits, mask_swift(credits), r"^struct ProviderCredits\b", "ProviderCredits.swift struct ProviderCredits")

    extracted = "\n\n".join((plan_struct, reset_error, window_title, plan_name, credits_struct))
    for forbidden in ("URLSession", "ProviderAccountStore", "CodexSession", "ClaudeSession", "CommandCodeAPI", "CreditsReader"):
        if forbidden in mask_swift(extracted):
            fail(f"extracted PlanLimits/ProviderCredits declarations must not reference {forbidden!r}")

    return (
        "import Foundation\n"
        "import Synchronization\n\n"
        f"{plan_struct}\n\n"
        f"{reset_error}\n\n"
        "@MainActor\n"
        "enum PlanLimitsReader {\n"
        f"{textwrap.indent(textwrap.dedent(window_title), '    ')}\n\n"
        f"{textwrap.indent(textwrap.dedent(plan_name), '    ')}\n"
        "}\n\n"
        f"{credits_struct}\n"
    )


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")

    for rel in PRODUCTION_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required source file: {rel}")

    app_settings_text = read_required("Tivano/App/AppSettings.swift")
    for marker in (
        'static let byokPresetCompatMigratedV1 = "byokPresetCompatMigratedV1"',
        "BYOKEndpoint.migrateBuiltInPresetCompat(&loadedEndpoints)",
        'static let byokMaxOutputTokensMigratedV1 = "byokMaxOutputTokensMigratedV1"',
        "BYOKCatalog.migrateStaleFallbackMaxOutputTokens(&loadedEndpoints)",
    ):
        if marker not in app_settings_text:
            fail(f"missing expected BYOK migration wiring in AppSettings.swift: {marker}")

    extracted_support = build_extracted_support()

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            text=True,
            timeout=30,
        ).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    arch = platform.machine().strip() or "arm64"
    with tempfile.TemporaryDirectory(prefix="tivano-code-migration-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        module_cache = directory / "ModuleCache"
        for folder in (home_dir, tmp_dir, module_cache):
            folder.mkdir(mode=0o700)

        support_path = directory / "ExtractedSupport.swift"
        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "tivano-code-migration-checks"
        support_path.write_text(extracted_support, encoding="utf-8")
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-swift-version", "6",
            "-parse-as-library",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-j", "4",
            "-module-cache-path", str(module_cache),
            *[str(ROOT / rel) for rel in PRODUCTION_SOURCES],
            str(support_path),
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        compiled = subprocess.run(
            compile_cmd,
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            fail(f"swiftc failed (exit {compiled.returncode}):\n{detail}")

        env = os.environ.copy()
        env["HOME"] = str(home_dir)
        env["TMPDIR"] = str(tmp_dir)
        run = subprocess.run(
            [str(binary)],
            cwd=directory,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled tivano-code-migration-checks exited with status {run.returncode}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
