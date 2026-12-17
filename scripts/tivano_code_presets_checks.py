#!/usr/bin/env python3
"""Offline checks for Tivano Code BYOK endpoint presets: grouped starter templates,
regional endpoints, discovered-model reasoning inference, multi-protocol routing,
Z.ai Standard error wording, BYOKConfig Codable compatibility, and zh-Hans strings.

Compiles the real production Swift sources (`BYOKConfig.swift`, `BYOKCatalog.swift`, the
DeepSeek/Meta/Z.ai API helpers, and every wire transport) with
`xcrun swiftc -swift-version 6 -parse-as-library` inside a temporary directory.
`PlanLimits`, `ResetCreditError`, `PlanLimitsReader.windowTitle/planName`, and
`ProviderCredits` are lifted verbatim from their production files so their heavy
usage-reader closures stay out of the build; the only hand-written shims are the
presentation helpers `AppText`, `String.trimmed`/`nilIfEmpty`, and `ProviderError`.
No App launch, network, Keychain, or user data is touched.
"""
from __future__ import annotations

import json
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
    "Tivano/Core/Models/ZaiRegion.swift",
    "Tivano/Core/Support/CaptureRun.swift",
    "Tivano/Core/Support/Coding.swift",
    "Tivano/Core/Support/JSONValue.swift",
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

# Files whose plain data declarations are extracted verbatim instead of compiled whole.
PLAN_LIMITS_PATH = "Tivano/Services/Providers/PlanLimits.swift"
PROVIDER_CREDITS_PATH = "Tivano/Services/Providers/ProviderCredits.swift"
SETTINGS_SECTION_PATH = "Tivano/App/Views/Settings/TivanoCodeSettingsSection.swift"
BYOK_CATALOG_PATH = "Tivano/Services/Providers/TivanoCode/BYOKCatalog.swift"
AGENT_LOOP_PATH = "Tivano/Services/Providers/TivanoCode/AgentLoop.swift"
LOCALIZATION_CATALOG_PATH = "Tivano/Resources/Localizable.xcstrings"

# New English strings the preset work added, each tied to the source file that must still
# carry it, so a renamed key fails here rather than silently shipping an untranslated row.
REQUIRED_LOCALIZATIONS = (
    ("Model providers", SETTINGS_SECTION_PATH),
    ("Third-party & plans", SETTINGS_SECTION_PATH),
    ("Multi-protocol", SETTINGS_SECTION_PATH),
    ("Choose the regional endpoint where your API key was issued.", SETTINGS_SECTION_PATH),
    ("International", BYOK_CATALOG_PATH),
    ("US", BYOK_CATALOG_PATH),
    (
        "Use a standard pay-as-you-go API key; GLM Coding Plan keys will not work here. "
        "Stored in your Keychain. Get one at %@.",
        SETTINGS_SECTION_PATH,
    ),
    (
        "Use a DashScope Coding Plan key (sk-sp-…); standard DashScope keys will not work here. "
        "Stored in your Keychain. Get one at %@.",
        SETTINGS_SECTION_PATH,
    ),
    (
        "%@ hit its output token limit while generating arguments for %@. Retrying with smaller edits.",
        AGENT_LOOP_PATH,
    ),
    (
        "%@ returned incomplete arguments for %@. Retrying.",
        AGENT_LOOP_PATH,
    ),
    (
        "%@ hit its output token limit while generating arguments for %@.",
        BYOK_CATALOG_PATH,
    ),
    (
        "%@ ended with truncated tool call arguments for %@.",
        BYOK_CATALOG_PATH,
    ),
)

SHIMS_SWIFT = r'''import Foundation

// Presentation helpers the compiled sources reach for, kept out of the build because their
// real homes drag in the timeline model (`Text.swift` -> `SimpleDiff` -> `FileEdit`) and the
// provider session code (`ProviderSession.swift`). A bare binary has no Localizable table,
// so `AppText.localized` hands back the English key exactly as the app's catalog lookup
// falls back to.
enum AppText {
    static func localized(_ key: String) -> String { key }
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

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }

    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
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

func decodeJSON<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

func testKey(_ endpoint: BYOKEndpoint) -> String { "test-key" }

func makeDiscovered(_ ids: [String]) -> [DiscoveredWireModel] {
    ids.map { DiscoveredWireModel(id: $0, displayName: nil, contextWindow: nil) }
}

func catalogOption(_ id: String, in catalog: [ModelOption]) throws -> ModelOption {
    guard let option = catalog.first(where: { $0.id == id }) else {
        throw CheckFailure("catalog lacks \(id); have \(catalog.map(\.id))")
    }
    return option
}

func checkResolved(_ ref: String, endpoints: [BYOKEndpoint], catalog: [ModelOption]) throws -> (endpoint: BYOKEndpoint, spec: ModelSpec) {
    guard let match = BYOKCatalog.resolveModel(ref: ref, endpoints: endpoints, catalog: catalog, keyResolver: testKey) else {
        throw CheckFailure("resolveModel returned nil for \(ref)")
    }
    try require(
        match.ref.rawValue == ref,
        "resolveModel(\(ref)) must echo the composite ref, got \(match.ref.rawValue)"
    )
    return (match.endpoint, match.spec)
}

let deepSeekEfforts = ["low", "medium", "high", "max"]
let deepSeekOpenRouterEfforts = ["off", "low", "medium", "high", "max"]
let glmEfforts = ["low", "high", "max"]
let kimiEfforts = ["low", "medium", "high", "max"]
let qwenEfforts = ["low", "medium", "high", "max"]
let claudeEfforts = ["off", "low", "medium", "high", "xhigh", "max"]
let claudeHaikuEfforts = ["off", "low", "medium", "high", "max"]
let gpt5Efforts = ["low", "medium", "high", "xhigh", "max"]
let geminiGatewayEfforts = ["low", "medium", "high", "xhigh", "max"]
let geminiNative3PlusEfforts = ["low", "medium", "high"]
let geminiNative25ProEfforts = ["low", "medium", "high", "max"]
let geminiNative25FlashEfforts = ["off", "low", "medium", "high", "max"]
let metaEfforts = ["minimal", "low", "medium", "high", "xhigh", "max"]
let gatewayFallbackEfforts = ["low", "medium", "high", "max"]

// MARK: - Grouped templates

func testGroupedTemplates() throws {
    let providers = BYOKCatalog.modelProviderTemplates()
    let thirdParty = BYOKCatalog.thirdPartyTemplates()
    let all = BYOKCatalog.endpointTemplates()

    func expectTemplate(_ list: [BYOKEndpoint], _ id: String, _ name: String, _ baseURL: String, _ preset: BuiltInPresetKind) throws {
        guard let template = list.first(where: { $0.id == id }) else {
            throw CheckFailure("\(id) missing from \(list.map(\.id))")
        }
        try require(template.name == name, "\(id).name must be \(name), got \(template.name)")
        try require(template.baseURL == baseURL, "\(id).baseURL must be \(baseURL), got \(template.baseURL)")
        try require(
            template.presetKind == preset,
            "\(id).presetKind must be \(preset.rawValue), got \(String(describing: template.presetKind?.rawValue))"
        )
    }

    try expectTemplate(providers, "anthropic", "Anthropic", "https://api.anthropic.com", .anthropic)
    try expectTemplate(providers, "openai", "OpenAI", "https://api.openai.com/v1", .openai)
    try expectTemplate(providers, "gemini", "Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", .gemini)
    try expectTemplate(providers, "xai", "xAI (Grok)", "https://api.x.ai/v1", .xai)
    try expectTemplate(providers, "deepseek", "DeepSeek", "https://api.deepseek.com", .deepseek)
    try expectTemplate(providers, "meta", "Meta", "https://api.meta.ai/v1", .meta)
    try expectTemplate(providers, "zai-api", "Z.ai API", "https://api.z.ai/api/paas/v4", .zaiStandard)
    try expectTemplate(providers, "moonshot", "Moonshot (Kimi)", "https://api.moonshot.ai/v1", .moonshot)
    try expectTemplate(providers, "kimi-code", "Kimi Code", "https://api.kimi.com/coding", .kimiCode)
    try expectTemplate(providers, "minimax", "MiniMax", "https://api.minimax.io/anthropic", .minimax)
    try expectTemplate(providers, "qwen", "Qwen (DashScope)", "https://dashscope.aliyuncs.com/compatible-mode/v1", .qwen)
    try expectTemplate(providers, "qwen-coding", "Qwen Coding Plan", "https://coding.dashscope.aliyuncs.com/v1", .qwenCoding)

    try expectTemplate(thirdParty, "opencode-go", "OpenCode Go / Plus", "https://opencode.ai/zen/go/v1", .opencodeGo)
    try expectTemplate(thirdParty, "opencode-zen", "OpenCode Zen", "https://opencode.ai/zen/v1", .opencodeZen)
    try expectTemplate(thirdParty, "commandcode-goat", "Command Code GOAT", "https://api.commandcode.ai/provider/v1", .commandCode)
    try expectTemplate(thirdParty, "ollama-cloud", "Ollama Cloud / Pro", "https://ollama.com/v1", .ollamaCloud)
    try expectTemplate(thirdParty, "openrouter", "OpenRouter", "https://openrouter.ai/api/v1", .openrouter)
    try expectTemplate(thirdParty, "ollama", "Ollama (Local)", "http://127.0.0.1:11434/v1", .ollama)

    try require(
        all == providers + thirdParty,
        "endpointTemplates() must equal modelProviderTemplates() + thirdPartyTemplates()"
    )
    let providerIDs = Set(providers.map(\.id))
    let thirdPartyIDs = Set(thirdParty.map(\.id))
    try require(
        providerIDs.isDisjoint(with: thirdPartyIDs),
        "model provider and third-party template IDs overlap: \(providerIDs.intersection(thirdPartyIDs).sorted())"
    )
    let allIDs = all.map(\.id)
    try require(
        Set(allIDs).count == allIDs.count && allIDs.count == providers.count + thirdParty.count,
        "template IDs must be unique across both groups: \(allIDs)"
    )
    try require(
        all.allSatisfy { !$0.isEnabled && $0.presetKind != nil },
        "starter templates must ship disabled and carry a preset kind"
    )

    try require(
        BYOKCatalog.openAITemplate().compat.maxTokensField == .maxCompletionTokens,
        "OpenAI template must send max_completion_tokens"
    )
    let openRouter = BYOKCatalog.openRouterTemplate()
    try require(
        openRouter.compat.thinkingFormat == .openRouterReasoning && openRouter.compat.reasoningReplay == .reasoning,
        "OpenRouter template must use OpenRouter reasoning with reasoning replay"
    )
    try require(
        BYOKCatalog.ollamaTemplate().compat.thinkingFormat == .openAIReasoningEffort,
        "Ollama (Local) template must use OpenAI reasoning_effort"
    )
    let kimiCode = BYOKCatalog.kimiCodeTemplate()
    try require(kimiCode.wireProtocol == .anthropicMessages, "Kimi Code must speak Anthropic Messages")
    let minimax = BYOKCatalog.minimaxTemplate()
    try require(minimax.wireProtocol == .anthropicMessages, "MiniMax must speak Anthropic Messages")
    // Verify Kimi Code and MiniMax Anthropic presets leave ample response headroom and distinct thinking budgets for every offered level.
    for endpoint in [kimiCode, minimax] {
        for spec in endpoint.models {
            var previousBudget = 0
            for effort in spec.reasoningEfforts {
                guard let budget = AnthropicMessagesTransport.thinkingBudgetTokens(for: effort, maxTokens: spec.maxOutputTokens) else {
                    throw CheckFailure("\(endpoint.id)/\(spec.id) effort \(effort) produced nil thinking budget")
                }
                try require(
                    budget > previousBudget,
                    "\(endpoint.id)/\(spec.id) effort \(effort) budget \(budget) must exceed prior level \(previousBudget) (maxOutputTokens=\(spec.maxOutputTokens))"
                )
                try require(
                    spec.maxOutputTokens - budget >= 16_384,
                    "\(endpoint.id)/\(spec.id) effort \(effort) leaves only \(spec.maxOutputTokens - budget) tokens outside thinking budget"
                )
                previousBudget = budget
            }
        }
    }
    try require(kimiCode.models.first?.maxOutputTokens == 32_768 && kimiCode.models.first?.reasoningEfforts == ["low", "medium", "high"], "Kimi Code starter model must use 32k output cap with low/medium/high")
    try require(minimax.models.allSatisfy { $0.maxOutputTokens == 64_000 && $0.reasoningEfforts == ["low", "medium", "high", "max"] }, "MiniMax starter models must use 64k output cap with low/medium/high/max")
    try require(BYOKCatalog.xaiTemplate().wireProtocol == .openAIResponses, "xAI (Grok) must speak OpenAI Responses")
    try require(
        BYOKCatalog.opencodeGoTemplate().autoRouteProtocol
            && BYOKCatalog.opencodeZenTemplate().autoRouteProtocol
            && BYOKCatalog.commandCodeTemplate().autoRouteProtocol,
        "multi-protocol gateway presets must explicitly enable autoRouteProtocol"
    )
    try require(
        !BYOKCatalog.openAITemplate().autoRouteProtocol && !BYOKCatalog.openRouterTemplate().autoRouteProtocol,
        "single-protocol presets must keep autoRouteProtocol disabled"
    )
    for template in [BYOKCatalog.qwenTemplate(), BYOKCatalog.qwenCodingTemplate()] {
        try require(!template.autoDiscoverModels, "\(template.name) must rely on its fixed starter models")
        try require(!template.models.isEmpty, "\(template.name) needs starter models")
        try require(
            template.models.allSatisfy { !$0.reasoningEfforts.isEmpty },
            "\(template.name) starter models must advertise reasoning efforts"
        )
    }

    let customChat = BYOKCatalog.customEndpoint(wireProtocol: .openAIChat)
    try require(
        customChat.compat.thinkingFormat == .openAIReasoningEffort && customChat.compat.reasoningReplay == .none,
        "custom OpenAI Chat endpoint must default to reasoning_effort without replay"
    )
    try require(
        customChat.presetKind == nil && customChat.isEnabled && customChat.autoDiscoverModels,
        "custom endpoints start enabled with discovery and no preset"
    )
    let customAnthropic = BYOKCatalog.customEndpoint(wireProtocol: .anthropicMessages)
    try require(
        customAnthropic.wireProtocol == .anthropicMessages
            && customAnthropic.compat.thinkingFormat == .anthropic
            && customAnthropic.compat.reasoningReplay == .anthropicSignature,
        "custom Anthropic endpoint must use Anthropic thinking with signature replay"
    )
    let customResponses = BYOKCatalog.customEndpoint(wireProtocol: .openAIResponses)
    try require(
        customResponses.wireProtocol == .openAIResponses
            && customResponses.compat.thinkingFormat == .openAIReasoningEffort
            && customResponses.compat.reasoningReplay == .openAIEncrypted,
        "custom Responses endpoint must use encrypted reasoning replay"
    )

    print("PASS grouped model-provider / third-party templates, unique IDs, protocol and compat presets")
}

// MARK: - Regions & dynamic template detail

func testRegionsAndTemplateDetail() throws {
    func expectRegions(_ preset: BuiltInPresetKind?, _ expected: [(id: String, title: String, baseURL: String)]) throws {
        let options = BYOKCatalog.regionOptions(for: preset)
        let expectedOptions = expected.map { BYOKPresetRegionOption(id: $0.id, title: $0.title, baseURL: $0.baseURL) }
        try require(
            options == expectedOptions,
            "regionOptions(for: \(String(describing: preset?.rawValue))) must be \(expectedOptions), got \(options)"
        )
    }

    try expectRegions(.zaiStandard, [
        ("global", "Global", "https://api.z.ai/api/paas/v4"),
        ("china", "China", "https://open.bigmodel.cn/api/paas/v4"),
    ])
    try expectRegions(.moonshot, [
        ("global", "Global", "https://api.moonshot.ai/v1"),
        ("china", "China", "https://api.moonshot.cn/v1"),
    ])
    try expectRegions(.kimiCode, [
        ("china", "China", "https://api.kimi.com/coding"),
        ("global", "Global", "https://api.kimi.ai/coding"),
    ])
    try expectRegions(.minimax, [
        ("global", "Global", "https://api.minimax.io/anthropic"),
        ("china", "China", "https://api.minimaxi.com/anthropic"),
    ])
    try expectRegions(.qwen, [
        ("china", "China", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("international", "International", "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
        ("us", "US", "https://dashscope-us.aliyuncs.com/compatible-mode/v1"),
    ])
    try expectRegions(.qwenCoding, [
        ("china", "China", "https://coding.dashscope.aliyuncs.com/v1"),
        ("international", "International", "https://coding-intl.dashscope.aliyuncs.com/v1"),
    ])
    try expectRegions(.openai, [])
    try expectRegions(.opencodeGo, [])
    try expectRegions(nil, [])

    // A freshly added regional template must match one of its own regions so the Region picker shows a selection.
    let regionalTemplates: [(BuiltInPresetKind, [BYOKEndpoint])] = [
        (.zaiStandard, [BYOKCatalog.zaiStandardTemplate()]),
        (.moonshot, [BYOKCatalog.moonshotTemplate()]),
        (.kimiCode, [BYOKCatalog.kimiCodeTemplate()]),
        (.minimax, [BYOKCatalog.minimaxTemplate()]),
        (.qwen, [BYOKCatalog.qwenTemplate()]),
        (.qwenCoding, [BYOKCatalog.qwenCodingTemplate()]),
    ]
    for (preset, templates) in regionalTemplates {
        for template in templates {
            try require(template.presetKind == preset, "\(template.id).presetKind must be \(preset.rawValue)")
            let regions = BYOKCatalog.regionOptions(for: preset)
            try require(
                regions.contains { $0.baseURL == template.baseURL },
                "\(template.id) template baseURL \(template.baseURL) must be one of its regions \(regions.map(\.baseURL))"
            )
            try require(
                Set(regions.map(\.id)).count == regions.count,
                "\(preset.rawValue) region IDs must be unique"
            )
        }
    }

    var zaiChina = BYOKCatalog.zaiStandardTemplate()
    zaiChina.baseURL = "https://open.bigmodel.cn/api/paas/v4"
    try require(BYOKCatalog.templateDetail(for: zaiChina) == "open.bigmodel.cn/api/paas/v4", "Z.ai API China detail must follow the switched host and path")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.zaiStandardTemplate()) == "api.z.ai/api/paas/v4", "Z.ai API global detail")
    var kimiGlobal = BYOKCatalog.kimiCodeTemplate()
    kimiGlobal.baseURL = "https://api.kimi.ai/coding"
    try require(BYOKCatalog.templateDetail(for: kimiGlobal) == "api.kimi.ai/coding", "Kimi Code global detail must follow the switched host")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.kimiCodeTemplate()) == "api.kimi.com/coding", "Kimi Code China detail")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.opencodeGoTemplate()) == "opencode.ai/zen/go", "OpenCode Go detail")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.opencodeZenTemplate()) == "opencode.ai/zen", "OpenCode Zen detail")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.commandCodeTemplate()) == "api.commandcode.ai/provider", "Command Code GOAT detail")
    var trailingSlash = BYOKCatalog.opencodeZenTemplate()
    trailingSlash.baseURL = "https://opencode.ai/zen/v1/"
    try require(BYOKCatalog.templateDetail(for: trailingSlash) == "opencode.ai/zen", "trailing slash must not change the detail")
    // Everything else shows the host only.
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.openAITemplate()) == "api.openai.com", "host-only detail for OpenAI")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.ollamaTemplate()) == "127.0.0.1", "host-only detail for Ollama (Local)")
    try require(BYOKCatalog.templateDetail(for: BYOKCatalog.qwenTemplate()) == "dashscope.aliyuncs.com", "host-only detail for Qwen")
    var blank = BYOKCatalog.openAITemplate()
    blank.baseURL = "   "
    try require(BYOKCatalog.templateDetail(for: blank).isEmpty, "unparsable baseURL falls back to the trimmed text")

    print("PASS regional endpoint options and dynamic templateDetail for switched regional URLs")
}

// MARK: - OpenCode Go: discovered reasoning inference and Claude routing

func testOpenCodeGoDiscoveryRouting() throws {
    var go = BYOKCatalog.opencodeGoTemplate()
    go.isEnabled = true
    let ids = ["deepseek-v3.2", "glm-5.3", "kimi-k2.5", "qwen3-coder", "claude-sonnet-4-6", "gpt-4o"]
    let catalog = BYOKCatalog.buildCatalog(endpoints: [go], keyResolver: testKey, discoveredByEndpoint: [go.id: makeDiscovered(ids)])
    try require(
        catalog.map(\.id) == ids.map { "opencode-go/\($0)" },
        "OpenCode Go catalog must list the discovered models in order, got \(catalog.map(\.id))"
    )
    try require(
        catalog.allSatisfy { $0.group == go.name && !$0.isCustom },
        "OpenCode Go options must carry the endpoint name as group and stay non-custom"
    )
    try require(
        catalog.first?.isDefault == true && catalog.dropFirst().allSatisfy { !$0.isDefault },
        "the first discovered OpenCode Go model becomes the catalog default"
    )

    let expectedPerModel: [(String, [String])] = [
        ("deepseek-v3.2", deepSeekEfforts),
        ("glm-5.3", glmEfforts),
        ("kimi-k2.5", kimiEfforts),
        ("qwen3-coder", qwenEfforts),
    ]
    for (id, expected) in expectedPerModel {
        let option = try catalogOption("opencode-go/\(id)", in: catalog)
        try require(
            option.efforts == expected && option.defaultEffort == "high",
            "OpenCode Go \(id) must expose inferred efforts \(expected) default high, got \(option.efforts) \(String(describing: option.defaultEffort))"
        )
        let match = try checkResolved("opencode-go/\(id)", endpoints: [go], catalog: catalog)
        try require(match.spec.reasoningEfforts == expected, "resolved \(id) must keep inferred efforts, got \(match.spec.reasoningEfforts)")
        try require(match.spec.defaultEffort == "high", "resolved \(id) default effort must be high")
        try require(
            match.endpoint.effectiveWireProtocol(for: match.spec) == .openAIChat && match.spec.wireProtocolOverride == nil,
            "OpenCode Go \(id) must stay on .openAIChat"
        )
        try require(!match.endpoint.effectiveCompat(for: match.spec).useBearerAuth, "OpenCode Go \(id) must not switch to bearer auth")
    }

    let claudeOption = try catalogOption("opencode-go/claude-sonnet-4-6", in: catalog)
    try require(claudeOption.efforts == claudeEfforts, "claude-sonnet-4-6 catalog efforts must be \(claudeEfforts), got \(claudeOption.efforts)")
    let claude = try checkResolved("opencode-go/claude-sonnet-4-6", endpoints: [go], catalog: catalog)
    try require(claude.spec.reasoningEfforts == claudeEfforts, "resolved claude-sonnet-4-6 efforts must be \(claudeEfforts), got \(claude.spec.reasoningEfforts)")
    try require(claude.spec.defaultEffort == "high", "resolved claude-sonnet-4-6 default effort must be high")
    try require(
        claude.spec.wireProtocolOverride == .anthropicMessages
            && claude.endpoint.effectiveWireProtocol(for: claude.spec) == .anthropicMessages,
        "OpenCode Go claude-sonnet-4-6 must route to .anthropicMessages, got \(claude.endpoint.effectiveWireProtocol(for: claude.spec))"
    )
    let claudeCompat = claude.endpoint.effectiveCompat(for: claude.spec)
    try require(
        claudeCompat.useBearerAuth && claudeCompat.thinkingFormat == .anthropic
            && claudeCompat.reasoningReplay == .anthropicSignature && claudeCompat.supportsPromptCache,
        "OpenCode Go claude-sonnet-4-6 must use bearer auth with Anthropic thinking/signature replay and prompt caching, got \(claudeCompat)"
    )

    let gpt4oOption = try catalogOption("opencode-go/gpt-4o", in: catalog)
    try require(gpt4oOption.efforts.isEmpty, "gpt-4o has no reasoning efforts, got \(gpt4oOption.efforts)")
    let gpt4o = try checkResolved("opencode-go/gpt-4o", endpoints: [go], catalog: catalog)
    try require(gpt4o.spec.reasoningEfforts.isEmpty && gpt4o.spec.defaultEffort == nil, "resolved gpt-4o must keep empty reasoning efforts")
    try require(gpt4o.endpoint.effectiveWireProtocol(for: gpt4o.spec) == .openAIChat, "gpt-4o must stay on .openAIChat")

    // Negative control: only OpenCode Zen and Command Code reroute gpt-5 to Responses; Go keeps it on Chat.
    let goWithGPT = BYOKCatalog.buildCatalog(endpoints: [go], keyResolver: testKey, discoveredByEndpoint: [go.id: makeDiscovered(["gpt-5.4"])])
    let gpt = try checkResolved("opencode-go/gpt-5.4", endpoints: [go], catalog: goWithGPT)
    try require(
        gpt.spec.wireProtocolOverride == nil && gpt.endpoint.effectiveWireProtocol(for: gpt.spec) == .openAIChat,
        "OpenCode Go must not reroute gpt-5.4 to Responses"
    )
    try require(gpt.spec.reasoningEfforts == gpt5Efforts, "OpenCode Go gpt-5.4 must infer \(gpt5Efforts), got \(gpt.spec.reasoningEfforts)")

    print("PASS OpenCode Go discovery infers reasoning efforts and routes Claude models to Anthropic Messages")
}

// MARK: - OpenCode Zen & Command Code GOAT: multi-protocol routing

func testZenAndCommandCodeRouting() throws {
    let ids = ["claude-opus-4-7", "gpt-5.4", "deepseek-v3.2"]
    for var endpoint in [BYOKCatalog.opencodeZenTemplate(), BYOKCatalog.commandCodeTemplate()] {
        endpoint.isEnabled = true
        try require(
            endpoint.wireProtocol == .openAIChat,
            "\(endpoint.id) must stay OpenAI Chat at the endpoint level so per-model routing applies"
        )
        let catalog = BYOKCatalog.buildCatalog(endpoints: [endpoint], keyResolver: testKey, discoveredByEndpoint: [endpoint.id: makeDiscovered(ids)])
        try require(
            catalog.map(\.id) == ids.map { "\(endpoint.id)/\($0)" },
            "\(endpoint.id) catalog must list the discovered models in order, got \(catalog.map(\.id))"
        )

        let claude = try checkResolved("\(endpoint.id)/claude-opus-4-7", endpoints: [endpoint], catalog: catalog)
        try require(
            claude.endpoint.effectiveWireProtocol(for: claude.spec) == .anthropicMessages,
            "\(endpoint.id) claude-opus-4-7 must route to .anthropicMessages, got \(claude.endpoint.effectiveWireProtocol(for: claude.spec))"
        )
        let claudeCompat = claude.endpoint.effectiveCompat(for: claude.spec)
        try require(
            claudeCompat.useBearerAuth && claudeCompat.thinkingFormat == .anthropic
                && claudeCompat.reasoningReplay == .anthropicSignature,
            "\(endpoint.id) claude-opus-4-7 must use bearer auth with Anthropic thinking/signature replay, got \(claudeCompat)"
        )
        try require(claude.spec.reasoningEfforts == claudeEfforts, "\(endpoint.id) claude-opus-4-7 efforts must be \(claudeEfforts), got \(claude.spec.reasoningEfforts)")
        let claudeOption = try catalogOption("\(endpoint.id)/claude-opus-4-7", in: catalog)
        try require(claudeOption.efforts == claudeEfforts && claudeOption.defaultEffort == "high", "\(endpoint.id) claude-opus-4-7 catalog efforts")

        let gpt = try checkResolved("\(endpoint.id)/gpt-5.4", endpoints: [endpoint], catalog: catalog)
        try require(
            gpt.endpoint.effectiveWireProtocol(for: gpt.spec) == .openAIResponses,
            "\(endpoint.id) gpt-5.4 must route to .openAIResponses, got \(gpt.endpoint.effectiveWireProtocol(for: gpt.spec))"
        )
        let gptCompat = gpt.endpoint.effectiveCompat(for: gpt.spec)
        try require(
            gptCompat.reasoningReplay == .openAIEncrypted && gptCompat.maxTokensField == .maxCompletionTokens
                && gptCompat.thinkingFormat == .openAIReasoningEffort && !gptCompat.useBearerAuth,
            "\(endpoint.id) gpt-5.4 must replay encrypted reasoning with max_completion_tokens, got \(gptCompat)"
        )
        try require(gpt.spec.reasoningEfforts == gpt5Efforts && gpt.spec.defaultEffort == "high", "\(endpoint.id) gpt-5.4 efforts must be \(gpt5Efforts) default high, got \(gpt.spec.reasoningEfforts)")

        let deepseek = try checkResolved("\(endpoint.id)/deepseek-v3.2", endpoints: [endpoint], catalog: catalog)
        try require(
            deepseek.endpoint.effectiveWireProtocol(for: deepseek.spec) == .openAIChat && deepseek.spec.wireProtocolOverride == nil,
            "\(endpoint.id) deepseek-v3.2 must stay on .openAIChat"
        )
        try require(
            deepseek.endpoint.effectiveCompat(for: deepseek.spec) == endpoint.compat,
            "\(endpoint.id) deepseek-v3.2 must keep the endpoint-level compat"
        )
        try require(deepseek.spec.reasoningEfforts == deepSeekEfforts, "\(endpoint.id) deepseek-v3.2 must infer \(deepSeekEfforts), got \(deepseek.spec.reasoningEfforts)")
        let deepseekOption = try catalogOption("\(endpoint.id)/deepseek-v3.2", in: catalog)
        try require(deepseekOption.efforts == deepSeekEfforts, "\(endpoint.id) deepseek-v3.2 catalog efforts")
        try require(claude.spec.maxOutputTokens == 64_000, "\(endpoint.id) discovered Anthropic-routed Claude model must default to 64k output cap, got \(claude.spec.maxOutputTokens)")

        // Explicit fixed protocol override: when the user switches off Multi-protocol to OpenAI Chat,
        // GPT-5 and Claude must stay on OpenAI Chat instead of being silently re-routed.
        var fixedChat = endpoint
        fixedChat.autoRouteProtocol = false
        fixedChat.wireProtocol = .openAIChat
        let fixedCatalog = BYOKCatalog.buildCatalog(endpoints: [fixedChat], keyResolver: testKey, discoveredByEndpoint: [fixedChat.id: makeDiscovered(ids)])
        for id in ids {
            let fixed = try checkResolved("\(fixedChat.id)/\(id)", endpoints: [fixedChat], catalog: fixedCatalog)
            try require(
                fixed.endpoint.effectiveWireProtocol(for: fixed.spec) == .openAIChat && fixed.spec.wireProtocolOverride == nil,
                "\(fixedChat.id) with autoRouteProtocol=false must respect OpenAI Chat for \(id), got \(fixed.endpoint.effectiveWireProtocol(for: fixed.spec))"
            )
        }
    }

    print("PASS OpenCode Zen and Command Code GOAT route Claude, GPT-5, and DeepSeek models to their native protocols and respect fixed protocol overrides")
}

// MARK: - Legacy cached custom endpoint enrichment

func testLegacyCachedCustomEndpointEnrichment() throws {
    func legacyEndpoint(thinking: WireCompat.ThinkingFormat) -> BYOKEndpoint {
        var endpoint = BYOKCatalog.customEndpoint(wireProtocol: .openAIChat, id: "legacy-cache", name: "Legacy Cache")
        endpoint.compat.thinkingFormat = thinking
        endpoint.models = [
            ModelSpec(id: "deepseek-v3.2", name: "DeepSeek V3.2", reasoningEfforts: [], isCustom: false),
            ModelSpec(id: "my-plain-model", name: "My Plain Model", reasoningEfforts: [], isCustom: true),
        ]
        return endpoint
    }

    let endpoint = legacyEndpoint(thinking: .openAIReasoningEffort)
    try require(endpoint.compat.thinkingFormat == .openAIReasoningEffort, "custom OpenAI Chat endpoints default to reasoning_effort")
    let catalog = BYOKCatalog.buildCatalog(endpoints: [endpoint], keyResolver: testKey)
    try require(catalog.map(\.id) == ["legacy-cache/deepseek-v3.2", "legacy-cache/my-plain-model"], "legacy models keep their order, got \(catalog.map(\.id))")
    try require(!catalog[0].isCustom && catalog[1].isCustom, "custom flags must survive the catalog")
    try require(
        catalog[0].efforts == deepSeekEfforts && catalog[0].defaultEffort == "high",
        "legacy non-custom deepseek-v3.2 must gain inferred efforts, got \(catalog[0].efforts) \(String(describing: catalog[0].defaultEffort))"
    )
    try require(
        catalog[1].efforts.isEmpty && catalog[1].defaultEffort == nil,
        "explicit custom model must keep empty reasoning efforts, got \(catalog[1].efforts)"
    )
    let enriched = try checkResolved("legacy-cache/deepseek-v3.2", endpoints: [endpoint], catalog: catalog)
    try require(enriched.spec.reasoningEfforts == deepSeekEfforts, "resolveModel must enrich the legacy non-custom spec, got \(enriched.spec.reasoningEfforts)")
    let plain = try checkResolved("legacy-cache/my-plain-model", endpoints: [endpoint], catalog: catalog)
    try require(plain.spec.reasoningEfforts.isEmpty && plain.spec.isCustom, "resolveModel must leave the explicit custom spec alone")
    let withoutCatalog = try checkResolved("legacy-cache/deepseek-v3.2", endpoints: [endpoint], catalog: [])
    try require(withoutCatalog.spec.reasoningEfforts == deepSeekEfforts, "enrichment must not depend on the catalog, got \(withoutCatalog.spec.reasoningEfforts)")

    // Manually added OpenCode Go reasoning models with an empty effort list still infer supported efforts
    // both offline and when live discovery returns them, while explicit custom efforts are preserved.
    var goCustom = BYOKCatalog.opencodeGoTemplate()
    goCustom.isEnabled = true
    goCustom.models = [
        ModelSpec(id: "deepseek-v3.2", name: "My DeepSeek", reasoningEfforts: [], isCustom: true),
        ModelSpec(id: "glm-5.3", name: "Pinned GLM", reasoningEfforts: ["low"], defaultEffort: "low", isCustom: true),
    ]
    let goCustomDiscovered = BYOKCatalog.buildCatalog(
        endpoints: [goCustom],
        keyResolver: testKey,
        discoveredByEndpoint: [goCustom.id: makeDiscovered(["deepseek-v3.2", "glm-5.3"])]
    )
    let customDeepSeek = try catalogOption("opencode-go/deepseek-v3.2", in: goCustomDiscovered)
    try require(
        customDeepSeek.efforts == deepSeekEfforts && customDeepSeek.defaultEffort == "high",
        "manually added OpenCode Go deepseek-v3.2 with empty efforts must infer efforts, got \(customDeepSeek.efforts)"
    )
    let customPinnedGLM = try catalogOption("opencode-go/glm-5.3", in: goCustomDiscovered)
    try require(
        customPinnedGLM.efforts == ["low"] && customPinnedGLM.defaultEffort == "low",
        "explicit custom efforts must never be overwritten by inference, got \(customPinnedGLM.efforts)"
    )

    // Negative control: without a reasoning wire format there is nothing to infer onto.
    let noneEndpoint = legacyEndpoint(thinking: .none)
    let noneCatalog = BYOKCatalog.buildCatalog(endpoints: [noneEndpoint], keyResolver: testKey)
    try require(
        noneCatalog[0].efforts.isEmpty && noneCatalog[0].defaultEffort == nil,
        "legacy non-custom model must stay unenriched when thinkingFormat == .none, got \(noneCatalog[0].efforts)"
    )

    print("PASS legacy cached custom endpoints gain inferred reasoning efforts while explicit custom models keep theirs")
}

// MARK: - Z.ai Standard: reasoning inference and friendly errors

func testZaiStandardReasoningAndFriendlyErrors() throws {
    let standard = BYOKCatalog.zaiStandardTemplate()
    let codingPlan = BYOKCatalog.zaiEndpoint(region: .global)
    try require(standard.presetKind == .zaiStandard && codingPlan.presetKind == .zai, "presets must be distinct")
    try require(
        standard.compat.thinkingFormat == .zai && standard.compat.reasoningReplay == .reasoningContent,
        "Z.ai API must speak the Z.ai thinking format"
    )

    // GLM models on the Standard endpoint get the Z.ai effort ladder, not the generic GLM one.
    var enabled = standard
    enabled.isEnabled = true
    let catalog = BYOKCatalog.buildCatalog(endpoints: [enabled], keyResolver: testKey, discoveredByEndpoint: [enabled.id: makeDiscovered(["glm-5.3"])])
    let glmOption = try catalogOption("zai-api/glm-5.3", in: catalog)
    try require(glmOption.efforts == ZaiAPI.zaiEfforts && glmOption.defaultEffort == "max", "Z.ai API glm-5.3 must infer \(ZaiAPI.zaiEfforts) default max, got \(glmOption.efforts)")
    let glm = try checkResolved("zai-api/glm-5.3", endpoints: [enabled], catalog: catalog)
    try require(glm.spec.reasoningEfforts == ZaiAPI.zaiEfforts && glm.endpoint.effectiveWireProtocol(for: glm.spec) == .openAIChat, "resolved Z.ai API glm-5.3 must stay on .openAIChat with Z.ai efforts")

    // Z.ai Coding Plan-only wording must never leak into the pay-as-you-go Standard endpoint.
    let codingPlanMarkers = ["Coding Plan", "z.ai/subscribe", "throttling", "plans cap", "Standard API key", "Fair Usage"]
    func expectStandard(_ text: String, _ mustContain: [String], _ context: String) throws {
        for marker in codingPlanMarkers {
            try require(!text.contains(marker), "Z.ai API \(context) must not mention Coding Plan wording \(String(describing: marker)), got \(text)")
        }
        for needle in mustContain {
            try require(text.contains(needle), "Z.ai API \(context) must contain \(String(describing: needle)), got \(text)")
        }
    }

    let rejected = BYOKCatalog.friendlyError(endpoint: standard, message: "Invalid API key", statusCode: 401)
    try expectStandard(rejected, [standard.name, "rejected the API key"], "401")
    let limited = BYOKCatalog.friendlyError(endpoint: standard, message: "Too many requests", statusCode: 429)
    try expectStandard(limited, [standard.name, "rate-limited"], "429")
    let standardNoPlan = BYOKCatalog.friendlyError(endpoint: standard, message: "Insufficient balance", statusCode: 429, businessCode: 1113)
    try expectStandard(standardNoPlan, [standard.name, "rate-limited"], "business code 1113")
    let authFailed = BYOKCatalog.friendlyError(endpoint: standard, error: WireError.authFailed(statusCode: 401, message: "Invalid API key"))
    try expectStandard(authFailed, [standard.name, "rejected the API key"], "WireError.authFailed")
    let rawBody = "{\"error\":{\"code\":\"1302\",\"message\":\"Rate limit reached\"}}"
    let httpError = BYOKCatalog.friendlyError(endpoint: standard, error: WireError.httpError(statusCode: 429, rawBody: rawBody))
    try expectStandard(httpError, [standard.name, "rate-limited"], "WireError.httpError 1302")

    // ...while the Coding Plan endpoint still explains plan problems in its own words.
    try require(
        BYOKCatalog.friendlyError(endpoint: codingPlan, message: "Invalid API key", statusCode: 401).contains("GLM Coding Plan"),
        "Z.ai Coding Plan 401 must explain the plan key requirement"
    )
    let throttled = BYOKCatalog.friendlyError(endpoint: codingPlan, message: "Too many requests", statusCode: 429)
    try require(throttled.contains("throttling") && throttled.contains("plans cap"), "Z.ai Coding Plan 429 must explain the plan concurrency cap, got \(throttled)")
    let noPlan = BYOKCatalog.friendlyError(endpoint: codingPlan, message: "Insufficient balance", statusCode: 429, businessCode: 1113)
    try require(noPlan.contains("no active GLM Coding Plan"), "Z.ai Coding Plan business code 1113 must explain the missing plan, got \(noPlan)")
    try require(
        BYOKCatalog.friendlyError(endpoint: codingPlan, error: WireError.authFailed(statusCode: 401, message: "Invalid API key")).contains("GLM Coding Plan"),
        "Z.ai Coding Plan WireError.authFailed must explain the plan key requirement"
    )
    let planRawBody = "{\"error\":{\"code\":\"1302\",\"message\":\"Rate limit reached\"}}"
    let planThrottled = BYOKCatalog.friendlyError(endpoint: codingPlan, error: WireError.httpError(statusCode: 429, rawBody: planRawBody))
    try require(planThrottled.contains("throttling"), "Z.ai Coding Plan business code 1302 must explain throttling, got \(planThrottled)")

    // Errors raised before the wire keep their own description.
    try require(
        BYOKCatalog.friendlyError(endpoint: standard, error: ProviderError.failed("boom")) == "boom",
        "ProviderError descriptions must pass through"
    )
    let networkDown = NSError(domain: "presets-check", code: 7, userInfo: [NSLocalizedDescriptionKey: "network down"])
    try require(
        BYOKCatalog.friendlyError(endpoint: standard, error: networkDown) == "network down",
        "unclassified errors must surface their own description"
    )

    print("PASS Z.ai API infers Z.ai efforts and never shows Coding Plan guidance on 401/429, unlike the Coding Plan endpoint")
}

// MARK: - BYOKConfig Codable compatibility

func testBYOKConfigCodableCompatibility() throws {
    // Legacy WireCompat saves predate useBearerAuth; they must decode as plain api-key auth.
    let legacyCompat = try decodeJSON(WireCompat.self, """
    {"maxTokensField":"maxTokens","systemRole":"system","supportsStreamUsage":true,"thinkingFormat":"anthropic","reasoningReplay":"anthropicSignature","supportsToolStream":false,"supportsPromptCache":true,"requiresStrictToolOrdering":false,"supportsParallelToolCalls":true,"extraHeaders":{"x-a":"b"}}
    """)
    try require(legacyCompat.useBearerAuth == false, "legacy WireCompat without useBearerAuth must decode as false")
    try require(
        legacyCompat.thinkingFormat == .anthropic && legacyCompat.reasoningReplay == .anthropicSignature
            && legacyCompat.maxTokensField == .maxTokens && legacyCompat.extraHeaders == ["x-a": "b"],
        "legacy WireCompat must keep its known fields"
    )
    let emptyCompat = try decodeJSON(WireCompat.self, "{}")
    try require(emptyCompat == WireCompat() && emptyCompat.useBearerAuth == false, "empty WireCompat JSON must decode to the defaults")

    // Unknown enum raw values fall back leniently instead of failing the whole endpoint.
    let futureCompat = try decodeJSON(WireCompat.self, """
    {"thinkingFormat":"geminiThoughtSignatures","reasoningReplay":"vendorReplay"}
    """)
    try require(futureCompat.thinkingFormat == .none, "unknown thinkingFormat must fall back to .none, got \(futureCompat.thinkingFormat)")
    try require(futureCompat.reasoningReplay == .none, "unknown reasoningReplay must fall back to .none, got \(futureCompat.reasoningReplay)")

    // Legacy ModelSpec saves predate the per-model routing overrides.
    let legacySpec = try decodeJSON(ModelSpec.self, """
    {"id":"glm-5.3","name":"GLM-5.3","reasoningEfforts":["low","high","max"],"defaultEffort":"max","isDefault":true}
    """)
    try require(legacySpec.wireProtocolOverride == nil && legacySpec.compatOverride == nil, "legacy ModelSpec must decode without routing overrides")
    try require(!legacySpec.isCustom && legacySpec.isDefault && legacySpec.reasoningEfforts == ["low", "high", "max"], "legacy ModelSpec must keep its known fields")

    // New routing fields round-trip through JSON.
    let routed = ModelSpec(
        id: "claude-sonnet-4-6",
        name: "Claude Sonnet 4.6",
        reasoningEfforts: claudeEfforts,
        defaultEffort: "high",
        compatOverride: WireCompat(thinkingFormat: .anthropic, reasoningReplay: .anthropicSignature, useBearerAuth: true),
        wireProtocolOverride: .anthropicMessages
    )
    let decoded = try JSONDecoder().decode(ModelSpec.self, from: JSONEncoder().encode(routed))
    try require(decoded == routed, "ModelSpec with routing overrides must round-trip")
    try require(
        decoded.wireProtocolOverride == .anthropicMessages && decoded.compatOverride?.useBearerAuth == true,
        "round-tripped overrides must keep the protocol switch and bearer auth"
    )

    // Legacy endpoint saves omit compat.useBearerAuth and every per-model override.
    let legacyEndpoint = try decodeJSON(BYOKEndpoint.self, """
    {"id":"opencode-zen","name":"OpenCode Zen","presetKind":"opencodeZen","baseURL":"https://opencode.ai/zen/v1","wireProtocol":"openAIChat","auth":{"kind":"keychain","account":"OpenCode API Key"},"compat":{"thinkingFormat":"openAIReasoningEffort","reasoningReplay":"reasoningContent"},"models":[{"id":"claude-opus-4-7","name":"Claude Opus 4.7"},{"id":"broken"},{"garbage":true}],"isEnabled":true,"autoDiscoverModels":true}
    """)
    try require(
        legacyEndpoint.compat.useBearerAuth == false && legacyEndpoint.models.count == 2,
        "legacy endpoint must decode with useBearerAuth false and skip only the broken model, got \(legacyEndpoint.models.map(\.id))"
    )
    try require(
        legacyEndpoint.models.allSatisfy({ $0.wireProtocolOverride == nil && $0.compatOverride == nil }),
        "legacy endpoint models must decode without routing overrides"
    )
    try require(legacyEndpoint.effectiveWireProtocol(for: routed) == .anthropicMessages && legacyEndpoint.effectiveCompat(for: routed).useBearerAuth, "endpoint must honour the model routing override")
    try require(
        legacyEndpoint.effectiveWireProtocol(for: legacySpec) == .openAIChat && !legacyEndpoint.effectiveCompat(for: legacySpec).useBearerAuth,
        "endpoint must fall back to its own protocol and compat for unrouted models"
    )

    // Older endpoint saves also predate presetKind, wireProtocol, and auth.
    let minimalEndpoint = try decodeJSON(BYOKEndpoint.self, """
    {"id":"custom-1","name":"Custom","baseURL":"http://127.0.0.1:8000/v1"}
    """)
    try require(
        minimalEndpoint.presetKind == nil && minimalEndpoint.wireProtocol == .openAIChat && !minimalEndpoint.autoRouteProtocol
            && minimalEndpoint.auth == .none && minimalEndpoint.isEnabled && minimalEndpoint.autoDiscoverModels,
        "minimal legacy endpoint must decode with the historic defaults"
    )
    let autoRouted = BYOKCatalog.opencodeZenTemplate()
    let decodedAuto = try JSONDecoder().decode(BYOKEndpoint.self, from: JSONEncoder().encode(autoRouted))
    try require(decodedAuto.autoRouteProtocol, "autoRouteProtocol=true must round-trip through JSON")

    print("PASS BYOKConfig Codable compatibility: legacy useBearerAuth/wireProtocolOverride defaults, lenient enums, routing round-trips")
}

// MARK: - Expanded frontier codenames, server-advertised hints, and cached catalog upgrades

func testFrontierEffortsDiscoveryAndCacheUpgrade() throws {
    var go = BYOKCatalog.opencodeGoTemplate()
    go.isEnabled = true
    let discovered: [DiscoveredWireModel] = [
        DiscoveredWireModel(id: "deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash", contextWindow: nil),
        DiscoveredWireModel(id: "6-luna", displayName: "6 Luna", contextWindow: nil),
        DiscoveredWireModel(id: "beam-contributor", displayName: "Beam Contributor", contextWindow: nil),
        DiscoveredWireModel(id: "iceman-contributor", displayName: "Iceman Contributor", contextWindow: nil),
        DiscoveredWireModel(id: "gemini-4-argon", displayName: "Gemini 4 Argon", contextWindow: nil),
        DiscoveredWireModel(id: "hy4-flash", displayName: "Hy4 flash", contextWindow: nil),
        DiscoveredWireModel(id: "claude-haiku-5-5", displayName: "Claude Haiku 5.5", contextWindow: nil),
        DiscoveredWireModel(id: "jev-1.14", displayName: "Jev 1.14", contextWindow: nil),
        DiscoveredWireModel(id: "mystery-frontier-1", displayName: "Mystery Frontier 1", contextWindow: nil),
        DiscoveredWireModel(id: "explicit-off", displayName: "Explicit Non-Reasoning", contextWindow: nil, supportsReasoning: false, reasoningEfforts: nil),
        DiscoveredWireModel(id: "server-ladder", displayName: "Server Ladder", contextWindow: nil, supportsReasoning: true, reasoningEfforts: ["max", "low", "off"]),
    ]
    let catalog = BYOKCatalog.buildCatalog(endpoints: [go], keyResolver: testKey, discoveredByEndpoint: [go.id: discovered])
    func expectCatalogEfforts(_ id: String, _ expected: [String], _ label: String) throws {
        let option = try catalogOption(id, in: catalog)
        try require(option.efforts == expected, "\(label): expected \(expected), got \(option.efforts)")
    }
    try expectCatalogEfforts("opencode-go/deepseek-v4.1-flash", deepSeekEfforts, "DeepSeek V4.1 Flash efforts")
    try expectCatalogEfforts("opencode-go/6-luna", gpt5Efforts, "6 Luna efforts")
    try expectCatalogEfforts("opencode-go/beam-contributor", metaEfforts, "Beam Contributor efforts")
    try expectCatalogEfforts("opencode-go/iceman-contributor", metaEfforts, "Iceman Contributor efforts")
    try expectCatalogEfforts("opencode-go/gemini-4-argon", geminiGatewayEfforts, "Gemini 4 Argon efforts")
    try expectCatalogEfforts("opencode-go/hy4-flash", geminiGatewayEfforts, "Hy4 flash efforts")
    try expectCatalogEfforts("opencode-go/claude-haiku-5-5", claudeHaikuEfforts, "Claude Haiku 5.5 efforts")
    try expectCatalogEfforts("opencode-go/jev-1.14", gatewayFallbackEfforts, "Jev 1.14 efforts")
    try expectCatalogEfforts("opencode-go/mystery-frontier-1", gatewayFallbackEfforts, "gateway fallback efforts")
    try expectCatalogEfforts("opencode-go/explicit-off", [], "explicit supportsReasoning=false must stay empty")
    try expectCatalogEfforts("opencode-go/server-ladder", ["off", "low", "max"], "server-advertised effort ladder must order and take precedence")

    // Finding 1 & 2: advertised provenance survives cache upgrade and request resolution without fabrication or expansion.
    let explicitOffOption = try catalogOption("opencode-go/explicit-off", in: catalog)
    try require(explicitOffOption.reasoningEffortSource == BYOKCatalog.advertisedEffortSource, "explicit-off must carry advertised provenance")
    let advertisedNarrow = DiscoveredWireModel(
        id: "deepseek-v4.1-flash",
        displayName: "DeepSeek V4.1 Flash",
        contextWindow: nil,
        supportsReasoning: true,
        reasoningEfforts: ["low", "medium", "high"]
    )
    let narrowCatalog = BYOKCatalog.buildCatalog(
        endpoints: [go],
        keyResolver: testKey,
        discoveredByEndpoint: [go.id: [advertisedNarrow, DiscoveredWireModel(id: "explicit-off", displayName: "Plain", contextWindow: nil, supportsReasoning: false, reasoningEfforts: nil)]]
    )
    let narrowOption = try catalogOption("opencode-go/deepseek-v4.1-flash", in: narrowCatalog)
    try require(
        narrowOption.efforts == ["low", "medium", "high"] && narrowOption.reasoningEffortSource == BYOKCatalog.advertisedEffortSource,
        "advertised low/medium/high must preserve exact ladder and advertised provenance"
    )
    let roundTrippedNarrow = try decodeJSON([ModelOption].self, String(decoding: try JSONEncoder().encode(narrowCatalog), as: UTF8.self))
    let upgradedNarrow = BYOKCatalog.upgradedCachedCatalog(roundTrippedNarrow, endpoints: [go])
    try require(
        upgradedNarrow[0].efforts == ["low", "medium", "high"],
        "cache upgrade must not expand advertised low/medium/high ladder, got \(upgradedNarrow[0].efforts)"
    )
    try require(
        upgradedNarrow[1].efforts.isEmpty,
        "cache upgrade must not fabricate efforts for advertised non-reasoning model, got \(upgradedNarrow[1].efforts)"
    )
    let resolvedNarrow = try checkResolved("opencode-go/deepseek-v4.1-flash", endpoints: [go], catalog: upgradedNarrow)
    try require(
        resolvedNarrow.spec.reasoningEfforts == ["low", "medium", "high"],
        "resolveModel must preserve advertised low/medium/high ladder, got \(resolvedNarrow.spec.reasoningEfforts)"
    )
    let resolvedExplicitOff = try checkResolved("opencode-go/explicit-off", endpoints: [go], catalog: upgradedNarrow)
    try require(
        resolvedExplicitOff.spec.reasoningEfforts.isEmpty,
        "resolveModel must preserve advertised non-reasoning empty ladder, got \(resolvedExplicitOff.spec.reasoningEfforts)"
    )

    // Finding 3: WireHelpers.parseDiscoveredReasoning recognizes reasoning_effort and gives explicit fields precedence.
    let openRouterItem = JSONValue.object([
        "id": .string("provider/non-reasoner"),
        "supported_parameters": .array([.string("temperature"), .string("top_p")]),
    ])
    let parsedFalse = WireHelpers.parseDiscoveredReasoning(from: openRouterItem)
    try require(parsedFalse.supportsReasoning == false && parsedFalse.reasoningEfforts == nil, "supported_parameters without reasoning must report false")

    let reasoningEffortParamItem = JSONValue.object([
        "id": .string("provider/oai-compat-reasoner"),
        "supported_parameters": .array([.string("temperature"), .string("reasoning_effort")]),
    ])
    let parsedEffortParam = WireHelpers.parseDiscoveredReasoning(from: reasoningEffortParamItem)
    try require(parsedEffortParam.supportsReasoning == true, "supported_parameters containing reasoning_effort must report supportsReasoning=true")

    let precedenceItem = JSONValue.object([
        "id": .string("provider/explicit-wins"),
        "supported_parameters": .array([.string("temperature")]),
        "reasoning": .bool(true),
        "supported_efforts": .array([.string("max"), .string("low")]),
    ])
    let parsedPrecedence = WireHelpers.parseDiscoveredReasoning(from: precedenceItem)
    try require(
        parsedPrecedence.supportsReasoning == true && parsedPrecedence.reasoningEfforts == ["low", "max"],
        "explicit reasoning/efforts must take precedence over incomplete supported_parameters"
    )

    let advertisedItem = JSONValue.object([
        "id": .string("provider/custom-r"),
        "reasoning": .bool(true),
        "supported_efforts": .array([.string("max"), .string("high"), .string("low"), .string("invalid-tier")]),
    ])
    let parsedTrue = WireHelpers.parseDiscoveredReasoning(from: advertisedItem)
    try require(parsedTrue.supportsReasoning == true && parsedTrue.reasoningEfforts == ["low", "high", "max"], "supported_efforts must filter and order recognized efforts")

    // Finding 4: OpenRouter (.openRouterReasoning) encodes explicit off via reasoning.effort=none, whereas OpenAI Chat (.openAIReasoningEffort) omits unsupported off.
    var openRouter = BYOKCatalog.openRouterTemplate()
    openRouter.isEnabled = true
    let orCatalog = BYOKCatalog.buildCatalog(
        endpoints: [openRouter],
        keyResolver: testKey,
        discoveredByEndpoint: [openRouter.id: makeDiscovered(["deepseek/deepseek-v4"])]
    )
    let orDeepSeek = try catalogOption("openrouter/deepseek/deepseek-v4", in: orCatalog)
    try require(orDeepSeek.efforts == deepSeekOpenRouterEfforts, "OpenRouter DeepSeek must include explicit off, got \(orDeepSeek.efforts)")

    // Finding 5: Native Gemini endpoint only exposes distinct levels represented by GeminiNativeTransport.thinkingConfig.
    var gemini = BYOKCatalog.geminiTemplate()
    gemini.isEnabled = true
    let geminiDiscovered = makeDiscovered(["gemini-2.5-pro", "gemini-2.5-flash", "gemini-3-pro", "gemini-4-argon"])
    let geminiCatalog = BYOKCatalog.buildCatalog(
        endpoints: [gemini],
        keyResolver: testKey,
        discoveredByEndpoint: [gemini.id: geminiDiscovered]
    )
    for (modelID, expected) in [
        ("gemini-2.5-pro", geminiNative25ProEfforts),
        ("gemini-2.5-flash", geminiNative25FlashEfforts),
        ("gemini-3-pro", geminiNative3PlusEfforts),
        ("gemini-4-argon", geminiNative3PlusEfforts),
    ] {
        let opt = try catalogOption("gemini/\(modelID)", in: geminiCatalog)
        try require(opt.efforts == expected, "native Gemini \(modelID) must expose \(expected), got \(opt.efforts)")
        let encoded = opt.efforts.compactMap { GeminiNativeTransport.thinkingConfig(for: $0, modelID: modelID) }
        try require(encoded.count == opt.efforts.count && Set(encoded).count == opt.efforts.count,
                    "every native Gemini effort for \(modelID) must encode a distinct non-nil thinkingConfig")
    }

    // Cached UserDefaults catalog entries with empty or narrow legacy ["low","medium","high"] scales upgrade on launch.
    let cached: [ModelOption] = [
        ModelOption(id: "opencode-go/deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", efforts: ["low", "medium", "high"], defaultEffort: "high", group: go.name),
        ModelOption(id: "opencode-go/6-luna", name: "6 Luna", efforts: [], defaultEffort: nil, group: go.name),
        ModelOption(id: "opencode-go/pinned-custom", name: "Pinned", efforts: ["low"], defaultEffort: "low", group: go.name, isCustom: true),
    ]
    let upgraded = BYOKCatalog.upgradedCachedCatalog(cached, endpoints: [go])
    try require(upgraded[0].efforts == deepSeekEfforts && upgraded[0].defaultEffort == "high", "cached narrow DeepSeek must upgrade to full ladder")
    try require(upgraded[1].efforts == gpt5Efforts && upgraded[1].defaultEffort == "high", "cached empty 6 Luna must gain inferred ladder")
    try require(upgraded[2].efforts == ["low"] && upgraded[2].defaultEffort == "low", "custom explicit effort must stay untouched")

    print("PASS frontier codenames, server-advertised reasoning hints, and cached catalog upgrades")
}

// MARK: - maxOutputTokens presets, discovery, resolution, and truncatedToolCall friendly errors

func testMaxOutputTokensAndTruncatedToolCallErrors() throws {
    // 1. DeepSeekAPI and starter template maxOutputTokens.
    try require(
        DeepSeekAPI.maxOutputTokens == 131_072,
        "DeepSeekAPI.maxOutputTokens must be 131_072, got \(DeepSeekAPI.maxOutputTokens)"
    )
    let deepSeek = BYOKCatalog.deepSeekEndpoint()
    try require(
        !deepSeek.models.isEmpty && deepSeek.models.allSatisfy { $0.maxOutputTokens == 131_072 },
        "deepSeekEndpoint() starter models must all use maxOutputTokens 131_072, got \(deepSeek.models.map(\.maxOutputTokens))"
    )
    let xai = BYOKCatalog.xaiTemplate()
    try require(
        !xai.models.isEmpty && xai.models.allSatisfy { $0.maxOutputTokens == 64_000 },
        "xaiTemplate() starter models must all use maxOutputTokens 64_000, got \(xai.models.map(\.maxOutputTokens))"
    )
    let moonshot = BYOKCatalog.moonshotTemplate()
    try require(
        !moonshot.models.isEmpty && moonshot.models.allSatisfy { $0.maxOutputTokens == 32_768 },
        "moonshotTemplate() starter models must all use maxOutputTokens 32_768, got \(moonshot.models.map(\.maxOutputTokens))"
    )
    let qwen = BYOKCatalog.qwenTemplate()
    try require(
        !qwen.models.isEmpty && qwen.models.allSatisfy { $0.maxOutputTokens == 32_768 },
        "qwenTemplate() starter models must all use maxOutputTokens 32_768, got \(qwen.models.map(\.maxOutputTokens))"
    )
    let qwenCoding = BYOKCatalog.qwenCodingTemplate()
    try require(
        !qwenCoding.models.isEmpty && qwenCoding.models.allSatisfy { $0.maxOutputTokens == 32_768 },
        "qwenCodingTemplate() starter models must all use maxOutputTokens 32_768, got \(qwenCoding.models.map(\.maxOutputTokens))"
    )

    // 2. BYOKCatalog.specFromDiscovered maxOutputTokens behavior.
    var go = BYOKCatalog.opencodeGoTemplate()
    go.isEnabled = true
    go.models = [
        ModelSpec(id: "deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash", maxOutputTokens: 16_384, isCustom: false),
        ModelSpec(id: "gpt-5.4", name: "GPT-5.4", maxOutputTokens: 16_384, isCustom: false),
    ]

    // (a) Honors positive DiscoveredWireModel.maxOutputTokens even when an existing non-custom spec had 16_384.
    guard let advertisedSpec = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(
            id: "deepseek-v4.1-flash",
            displayName: "DeepSeek V4.1 Flash",
            contextWindow: nil,
            maxOutputTokens: 384_000
        ),
        in: go
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for advertised opencode-go/deepseek-v4.1-flash")
    }
    try require(
        advertisedSpec.maxOutputTokens == 384_000,
        "specFromDiscovered must honor positive discovered maxOutputTokens 384_000 over stale 16_384, got \(advertisedSpec.maxOutputTokens)"
    )

    // (b) When discovered.maxOutputTokens == nil, upgrades existing non-custom 16_384 specs via inferredMaxOutputTokens.
    guard let inferredDeepSeek = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(id: "deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash", contextWindow: nil, maxOutputTokens: nil),
        in: go
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for opencode-go/deepseek-v4.1-flash")
    }
    try require(
        inferredDeepSeek.maxOutputTokens == 131_072,
        "specFromDiscovered with nil maxOutputTokens must upgrade opencode-go/deepseek-v4.1-flash 16_384 -> 131_072, got \(inferredDeepSeek.maxOutputTokens)"
    )

    guard let inferredGPT = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(id: "gpt-5.4", displayName: "GPT-5.4", contextWindow: nil, maxOutputTokens: nil),
        in: go
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for opencode-go/gpt-5.4")
    }
    try require(
        inferredGPT.maxOutputTokens == 128_000,
        "specFromDiscovered with nil maxOutputTokens must upgrade opencode-go/gpt-5.4 16_384 -> 128_000, got \(inferredGPT.maxOutputTokens)"
    )

    var gemini = BYOKCatalog.geminiTemplate()
    gemini.isEnabled = true
    gemini.models = [
        ModelSpec(id: "gemini-2.0-flash", name: "Gemini 2.0 Flash", maxOutputTokens: 16_384, isCustom: false),
    ]
    guard let inferredGemini = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(id: "gemini-2.0-flash", displayName: "Gemini 2.0 Flash", contextWindow: nil, maxOutputTokens: nil),
        in: gemini
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for gemini/gemini-2.0-flash")
    }
    try require(
        inferredGemini.maxOutputTokens == 65_536,
        "specFromDiscovered with nil maxOutputTokens must upgrade gemini/gemini-2.0-flash 16_384 -> 65_536, got \(inferredGemini.maxOutputTokens)"
    )

    // (c) Preserves existing.maxOutputTokens when existing.isCustom == true (both with positive and nil discovered maxOutputTokens).
    var goCustom = BYOKCatalog.opencodeGoTemplate()
    goCustom.isEnabled = true
    goCustom.models = [
        ModelSpec(id: "deepseek-v4.1-flash", name: "Custom DeepSeek", maxOutputTokens: 16_384, isCustom: true),
    ]
    guard let customWithAdvertised = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(
            id: "deepseek-v4.1-flash",
            displayName: "DeepSeek V4.1 Flash",
            contextWindow: nil,
            maxOutputTokens: 384_000
        ),
        in: goCustom
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for custom opencode-go/deepseek-v4.1-flash (advertised)")
    }
    try require(
        customWithAdvertised.maxOutputTokens == 16_384 && customWithAdvertised.isCustom,
        "specFromDiscovered must preserve custom maxOutputTokens 16_384 even when server advertises 384_000, got \(customWithAdvertised.maxOutputTokens)"
    )
    guard let customWithNil = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(id: "deepseek-v4.1-flash", displayName: "DeepSeek V4.1 Flash", contextWindow: nil, maxOutputTokens: nil),
        in: goCustom
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for custom opencode-go/deepseek-v4.1-flash (nil)")
    }
    try require(
        customWithNil.maxOutputTokens == 16_384 && customWithNil.isCustom,
        "specFromDiscovered must preserve custom maxOutputTokens 16_384 when discovered maxOutputTokens is nil, got \(customWithNil.maxOutputTokens)"
    )

    // 3. resolvedSpec / enrichedSpec upgrades saved non-custom 16_384 without /models rediscovery while keeping custom 16_384 untouched.
    let savedCatalogWithoutDiscovery = BYOKCatalog.buildCatalog(endpoints: [go], keyResolver: testKey)
    let savedDeepSeekOption = try catalogOption("opencode-go/deepseek-v4.1-flash", in: savedCatalogWithoutDiscovery)
    try require(
        savedDeepSeekOption.maxOutputTokens == 131_072,
        "enrichedSpec via buildCatalog without discovery must upgrade saved non-custom opencode-go/deepseek-v4.1-flash 16_384 -> 131_072, got \(String(describing: savedDeepSeekOption.maxOutputTokens))"
    )
    let resolvedWithoutDiscovery = try checkResolved("opencode-go/deepseek-v4.1-flash", endpoints: [go], catalog: [])
    try require(
        resolvedWithoutDiscovery.spec.maxOutputTokens == 131_072,
        "resolvedSpec via resolveModel without discovery must upgrade saved non-custom opencode-go/deepseek-v4.1-flash 16_384 -> 131_072, got \(resolvedWithoutDiscovery.spec.maxOutputTokens)"
    )
    let staleCachedCatalog = [
        ModelOption(
            id: "opencode-go/deepseek-v4.1-flash",
            name: "DeepSeek V4.1 Flash",
            group: go.name,
            maxOutputTokens: 16_384,
            isCustom: false
        ),
    ]
    let resolvedOverStaleCache = try checkResolved("opencode-go/deepseek-v4.1-flash", endpoints: [go], catalog: staleCachedCatalog)
    try require(
        resolvedOverStaleCache.spec.maxOutputTokens == 131_072,
        "resolvedSpec must still upgrade saved non-custom 16_384 over a stale cached 16_384 catalog entry, got \(resolvedOverStaleCache.spec.maxOutputTokens)"
    )

    // Advertised 16_384 output limits must be honored end-to-end (discovery -> catalog -> resolveModel) instead of upgraded.
    guard let advertised16kSpec = BYOKCatalog.specFromDiscovered(
        DiscoveredWireModel(
            id: "deepseek-v4.1-flash",
            displayName: "DeepSeek V4.1 Flash",
            contextWindow: 128_000,
            maxOutputTokens: 16_384
        ),
        in: go
    ) else {
        throw CheckFailure("specFromDiscovered returned nil for advertised 16_384 opencode-go/deepseek-v4.1-flash")
    }
    try require(
        advertised16kSpec.maxOutputTokens == 16_384
            && advertised16kSpec.maxOutputTokensSource == BYOKCatalog.advertisedMaxOutputSource,
        "specFromDiscovered must preserve advertised 16_384 limit and provenance, got \(advertised16kSpec.maxOutputTokens) source=\(String(describing: advertised16kSpec.maxOutputTokensSource))"
    )
    var goAdvertised16k = BYOKCatalog.opencodeGoTemplate()
    goAdvertised16k.isEnabled = true
    goAdvertised16k.models = [advertised16kSpec]
    let advertised16kCatalog = BYOKCatalog.buildCatalog(endpoints: [goAdvertised16k], keyResolver: testKey)
    let advertised16kOption = try catalogOption("opencode-go/deepseek-v4.1-flash", in: advertised16kCatalog)
    try require(
        advertised16kOption.maxOutputTokens == 16_384
            && advertised16kOption.maxOutputTokensSource == BYOKCatalog.advertisedMaxOutputSource,
        "buildCatalog must preserve advertised 16_384 limit and provenance, got \(String(describing: advertised16kOption.maxOutputTokens)) source=\(String(describing: advertised16kOption.maxOutputTokensSource))"
    )
    let resolvedAdvertised16k = try checkResolved(
        "opencode-go/deepseek-v4.1-flash",
        endpoints: [goAdvertised16k],
        catalog: advertised16kCatalog
    )
    try require(
        resolvedAdvertised16k.spec.maxOutputTokens == 16_384
            && resolvedAdvertised16k.spec.maxOutputTokensSource == BYOKCatalog.advertisedMaxOutputSource,
        "resolveModel must honor advertised 16_384 limit on stored spec, got \(resolvedAdvertised16k.spec.maxOutputTokens)"
    )
    var goEmptyModels = BYOKCatalog.opencodeGoTemplate()
    goEmptyModels.isEnabled = true
    goEmptyModels.models = []
    let resolvedAdvertised16kFromCatalog = try checkResolved(
        "opencode-go/deepseek-v4.1-flash",
        endpoints: [goEmptyModels],
        catalog: advertised16kCatalog
    )
    try require(
        resolvedAdvertised16kFromCatalog.spec.maxOutputTokens == 16_384
            && resolvedAdvertised16kFromCatalog.spec.maxOutputTokensSource == BYOKCatalog.advertisedMaxOutputSource,
        "resolveModel must honor advertised 16_384 limit from catalog when endpoint.models is empty, got \(resolvedAdvertised16kFromCatalog.spec.maxOutputTokens)"
    )

    let customCatalogWithoutDiscovery = BYOKCatalog.buildCatalog(endpoints: [goCustom], keyResolver: testKey)
    let customDeepSeekOption = try catalogOption("opencode-go/deepseek-v4.1-flash", in: customCatalogWithoutDiscovery)
    try require(
        customDeepSeekOption.maxOutputTokens == 16_384 && customDeepSeekOption.isCustom,
        "enrichedSpec via buildCatalog must keep custom opencode-go/deepseek-v4.1-flash at 16_384, got \(String(describing: customDeepSeekOption.maxOutputTokens))"
    )
    let resolvedCustom = try checkResolved("opencode-go/deepseek-v4.1-flash", endpoints: [goCustom], catalog: [])
    try require(
        resolvedCustom.spec.maxOutputTokens == 16_384 && resolvedCustom.spec.isCustom,
        "resolvedSpec via resolveModel must keep custom opencode-go/deepseek-v4.1-flash at 16_384, got \(resolvedCustom.spec.maxOutputTokens)"
    )

    // 4. BYOKCatalog.friendlyError for WireError.truncatedToolCall.
    let lengthMessage = BYOKCatalog.friendlyError(
        endpoint: go,
        error: WireError.truncatedToolCall(toolName: "edit_file", stopReason: "length")
    )
    try require(
        lengthMessage.contains(go.name)
            && lengthMessage.contains("output token limit")
            && lengthMessage.contains("edit_file"),
        "friendlyError for length-truncated tool call must mention endpoint, output token limit, and edit_file, got \(lengthMessage)"
    )

    let toolCallsMessage = BYOKCatalog.friendlyError(
        endpoint: go,
        error: WireError.truncatedToolCall(toolName: "edit_file", stopReason: "tool_calls")
    )
    try require(
        toolCallsMessage.contains(go.name)
            && toolCallsMessage.contains("truncated tool call arguments")
            && toolCallsMessage.contains("edit_file")
            && !toolCallsMessage.contains("output token limit"),
        "friendlyError for tool_calls-truncated tool call must mention endpoint, truncated tool call arguments, and edit_file, got \(toolCallsMessage)"
    )

    print("PASS maxOutputTokens presets, specFromDiscovered, resolvedSpec/enrichedSpec upgrades, and truncatedToolCall friendly errors")
}

@main
enum TivanoCodePresetsChecks {
    static func main() {
        do {
            try testGroupedTemplates()
            try testRegionsAndTemplateDetail()
            try testOpenCodeGoDiscoveryRouting()
            try testZenAndCommandCodeRouting()
            try testLegacyCachedCustomEndpointEnrichment()
            try testZaiStandardReasoningAndFriendlyErrors()
            try testBYOKConfigCodableCompatibility()
            try testFrontierEffortsDiscoveryAndCacheUpgrade()
            try testMaxOutputTokensAndTruncatedToolCallErrors()
            print("OK: tivano code preset checks passed")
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


def check_capture_catalog() -> None:
    registry = mask_swift(read_required("Tivano/Services/Providers/ProviderRegistry.swift"))
    model = mask_swift(read_required("Tivano/App/AppModel.swift"))

    def body(source: str, signature: str, label: str) -> str:
        declaration = extract_declaration(source, source, r"\bfunc\s+" + signature, label)
        return declaration.split("{", 1)[1][:-1].strip()

    local = body(registry, r"syncTivanoCodeCatalogLocally\(\)", "ProviderRegistry.syncTivanoCodeCatalogLocally")
    if re.search(r"\b(?:updateCatalog|storeCatalogDates)\s*\(", local):
        fail("ProviderRegistry.syncTivanoCodeCatalogLocally must not persist capture catalogs or dates")
    if not re.search(r"\bBYOKCatalog\.buildCatalog\s*\(", local) or not re.search(
        r"\bcatalogs\[\.tivanoCode\]\s*=(?!=)", local
    ):
        fail("ProviderRegistry.syncTivanoCodeCatalogLocally must rebuild the in-memory BYOK catalog")

    for source, signature, label in (
        (registry, r"refresh\(_ provider: ProviderKind\)", "ProviderRegistry.refresh"),
        (registry, r"loadCatalog\(_ provider: ProviderKind, force: Bool = false\)", "ProviderRegistry.loadCatalog"),
        (model, r"scheduleBYOKRefresh\(\)", "AppModel.scheduleBYOKRefresh"),
    ):
        method = body(source, signature, label)
        sync = r"syncTivanoCodeCatalogLocally\s*\(\s*\)"
        action = (r"providers\." + sync if source is model else
                  r"if\s+provider\s*==\s*\.tivanoCode\s*\{\s*" + sync + r"\s*\}")
        if not re.match(r"if\s+CaptureRun\.isEnabled\s*\{\s*" + action + r"\s*return\s*\}", method):
            fail(f"{label} must sync the local Tivano Code catalog and return immediately during CaptureRun")
    print("PASS CaptureRun refreshes the in-memory Tivano Code catalog through all three entry points")


def check_grouped_model_picker() -> None:
    chrome = read_required("Tivano/UI/Chrome/Chrome.swift")
    settings = read_required("Tivano/App/Views/Settings/SettingsView.swift")
    combos = read_required("Tivano/App/Views/Settings/ComboSettingsSection.swift")
    chimera_picker = read_required("Tivano/App/Views/Common/ChimeraPickPicker.swift")

    for marker in ("var closedTitle: ((Value) -> String)? = nil", "var section: ((Value) -> String?)? = nil", "PopoverSectionHeader(group.name)"):
        if marker not in chrome:
            fail(f"Chrome.swift GlassPickerButton missing grouped-menu marker {marker!r}")
    for path, src in (("SettingsView.swift", settings), ("ComboSettingsSection.swift", combos)):
        if "closedTitle:" not in src or "section:" not in src:
            fail(f"{path} must pass closedTitle and section to GlassPickerButton so endpoint names group cleanly without truncating model names")
    if "option?.label(among:" not in chimera_picker:
        fail("ChimeraPickPicker.swift must lead with option?.label(among:) instead of prepending endpoint group before model name")
    print("PASS grouped model picker renders endpoint section headers without truncating model names")


def check_localizations() -> None:
    try:
        catalog = json.loads(read_required(LOCALIZATION_CATALOG_PATH))
    except json.JSONDecodeError as error:
        fail(f"{LOCALIZATION_CATALOG_PATH}: invalid JSON: {error}")
    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        fail(f"{LOCALIZATION_CATALOG_PATH}: missing top-level strings dictionary")

    for key, source_path in REQUIRED_LOCALIZATIONS:
        source = read_required(source_path)
        if f'"{key}"' not in source:
            fail(f"{source_path}: expected the English string literal {key!r}")
        entry = strings.get(key)
        localizations = entry.get("localizations") if isinstance(entry, dict) else None
        zh_hans = localizations.get("zh-Hans") if isinstance(localizations, dict) else None
        unit = zh_hans.get("stringUnit") if isinstance(zh_hans, dict) else None
        state = unit.get("state") if isinstance(unit, dict) else None
        value = unit.get("value") if isinstance(unit, dict) else None
        if state != "translated" or not isinstance(value, str) or not value.strip():
            fail(
                f"{LOCALIZATION_CATALOG_PATH}: {key!r} needs a translated zh-Hans stringUnit "
                f"(state={state!r}, value={value!r})"
            )
        if value.count("%@") != key.count("%@"):
            fail(f"{LOCALIZATION_CATALOG_PATH}: {key!r} zh-Hans value must keep the key's %@ placeholders, got {value!r}")

    print(f"PASS: {len(REQUIRED_LOCALIZATIONS)} preset English strings carry zh-Hans translations")


def run_swift_checks() -> None:
    for rel in PRODUCTION_SOURCES:
        if not (ROOT / rel).is_file():
            fail(f"missing required source file: {rel}")
    extracted_support = build_extracted_support()

    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        fail(f"could not locate swiftc / macOS SDK via xcrun: {error}")

    arch = platform.machine().strip() or "arm64"
    with tempfile.TemporaryDirectory(prefix="tivano-code-presets-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        module_cache = directory / "ModuleCache"
        for folder in (home_dir, tmp_dir, module_cache):
            folder.mkdir(mode=0o700)
        support_path = directory / "ExtractedSupport.swift"
        shims_path = directory / "Shims.swift"
        main_path = directory / "ChecksMain.swift"
        binary = directory / "tivano-code-presets-checks"
        support_path.write_text(extracted_support, encoding="utf-8")
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")
        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")

        # Same language settings as the app target (Swift 6 mode with approachable concurrency).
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
            timeout=150,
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
            timeout=30,
        )
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            fail(f"compiled tivano-code-presets-checks exited with status {run.returncode}")


def main() -> int:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")
    if sys.platform != "darwin":
        fail("requires macOS and xcrun")

    check_capture_catalog()
    check_grouped_model_picker()
    check_localizations()
    run_swift_checks()
    print("PASS: tivano code preset checks (compiled Swift + localization)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
