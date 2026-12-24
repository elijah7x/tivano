#!/usr/bin/env python3
"""Compile the real Swift wire mapper with offline catalog presets."""
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from tivano_code_session_checks import declaration  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "Tivano/Core"
PROVIDERS = ROOT / "Tivano/Services/Providers"
CODE = PROVIDERS / "TivanoCode"


def constant(path, name):
    lines = [line for line in path.read_text().splitlines() if "static let " + name + " =" in line]
    if len(lines) != 1:
        raise ValueError(f"{path}: expected one constant {name}, found {len(lines)}")
    return lines[0]


def source():
    coding = CORE / "Support/Coding.swift"
    parts = [
        "import Foundation",
        declaration(coding, "extension KeyedDecodingContainer {"),
        declaration(coding, "struct Lenient<Element: Decodable>"),
        (CORE / "Support/JSONValue.swift").read_text(),
        (CORE / "Models/BYOKConfig.swift").read_text(),
        "extension String {", declaration(CORE / "Support/Text.swift", "var trimmed: String {"), "}",
        declaration(CODE / "WireModelList.swift", "enum WireURL {"),
        'enum GeminiFiles { static func apiBaseURL(from: String) throws -> String { fatalError() } }',
        'enum ZaiRegion { case current; var host: String { "api.z.ai" } }',
    ]
    for api, efforts in (("MetaAPI", ["maxEfforts", "standardEfforts", "chatModelPrefixes"]),
                         ("DeepSeekAPI", ["deepseekEfforts"]), ("ZaiAPI", ["zaiEfforts"])):
        path = PROVIDERS / (api + ".swift")
        parts.append("enum " + api + " {")
        parts.extend(constant(path, name) for name in ["contextWindow", "maxOutputTokens", *efforts])
        parts.append(declaration(path, "static func isVisionModel("))
        if api == "MetaAPI":
            parts.extend(declaration(path, "static func " + name + "(")
                         for name in ("supportsMaxEffort", "efforts", "hasChatPrefix"))
        parts.append("}")
    parts.append("enum BYOKCatalog {")
    for name in ("anthropicTemplate", "opencodeGoTemplate", "opencodeZenTemplate", "commandCodeTemplate",
                 "openAITemplate", "openRouterTemplate", "deepSeekEndpoint", "moonshotTemplate",
                 "metaEndpoint", "zaiEndpoint", "zaiStandardTemplate", "kimiCodeTemplate", "minimaxTemplate"):
        parts.append(declaration(CODE / "BYOKCatalog.swift", "nonisolated static func " + name + "("))
    parts.extend(["}", (CODE / "TivanoCodePiModels.swift").read_text(), CHECKS])
    return "\n".join(parts)


CHECKS = r"""
typealias Catalog = BYOKCatalog
typealias Mapper = TivanoCodePiModels

func config(_ endpoint: BYOKEndpoint, _ model: ModelSpec) -> JSONValue {
    Mapper.modelConfig(endpoint: endpoint, spec: model, sessionID: "offline")
}

func preset(_ endpoint: BYOKEndpoint, _ id: String) -> ModelSpec {
    guard let model = endpoint.models.first(where: { $0.id == id }) else {
        fatalError("Missing preset \(endpoint.id)/\(id)")
    }
    return model
}

func model(_ id: String) -> ModelSpec {
    ModelSpec(id: id, name: id, reasoningEfforts: Mapper.thinkingLevels)
}

let anthropic = Catalog.anthropicTemplate()
let budgets: JSONValue = ["minimal": 1024, "low": 2048, "medium": 8192,
                          "high": 16384, "xhigh": 32768, "max": 32768]
for endpoint in [anthropic, Catalog.minimaxTemplate(), Catalog.kimiCodeTemplate()] {
    precondition(!endpoint.models.isEmpty)
    for spec in endpoint.models {
        let c = config(endpoint, spec)
        precondition(c["compat"]?["forceAdaptiveThinking"] == false, spec.id)
        precondition(c["wire"]?["thinkingBudgets"] == budgets, spec.id)
    }
}
for endpoint in [anthropic, Catalog.opencodeGoTemplate(), Catalog.opencodeZenTemplate(), Catalog.commandCodeTemplate()] {
    for (id, mode) in ["claude-opus-4-7": "omit", "claude-opus-4.8": "omit", "claude-sonnet-5": "omit",
                       "claude-opus-5-5": "adaptive", "claude-sonnet-5.5": "between_tools",
                       "claude-fable-5": "adaptive", "claude-mythos-5": "adaptive", "claude-5.1": "omit"] {
        var spec = model("vendor/" + id)
        spec.wireProtocolOverride = .anthropicMessages
        let c = config(endpoint, spec)
        precondition(c["compat"]?["forceAdaptiveThinking"] == true, id)
        precondition(c["wire"]?["thinkingBudgets"] == nil)
        precondition(c["wire"]?["reasoningOff"]?.string == mode, id)
        precondition(c["compat"]?["supportsEagerToolInputStreaming"]?.bool == (endpoint.id == anthropic.id))
        precondition(c["authHeader"] == false)
        precondition(c["wire"]?["bearerOnly"] == nil)
    }
}
// Even if an older saved OpenCode Go/Zen endpoint persisted `useBearerAuth = true` on a Claude model,
// OpenCode `/v1/messages` requires `x-api-key` (never Bearer-only), while Command Code GOAT keeps Bearer.
for var endpoint in [Catalog.opencodeGoTemplate(), Catalog.opencodeZenTemplate(), Catalog.commandCodeTemplate()] {
    var spec = model("claude-haiku-5-5")
    spec.wireProtocolOverride = .anthropicMessages
    var staleCompat = WireCompat()
    staleCompat.useBearerAuth = true
    spec.compatOverride = staleCompat
    let c = config(endpoint, spec)
    let isCommandCode = endpoint.presetKind == .commandCode
    precondition(c["authHeader"]?.bool == isCommandCode, endpoint.id)
    precondition((c["wire"]?["bearerOnly"] == true) == isCommandCode, endpoint.id)
    endpoint.wireProtocol = .anthropicMessages
    endpoint.compat.useBearerAuth = true
    let fixed = config(endpoint, model("claude-haiku-5-5"))
    precondition(fixed["authHeader"]?.bool == isCommandCode, endpoint.id + "-fixed")
    precondition((fixed["wire"]?["bearerOnly"] == true) == isCommandCode, endpoint.id + "-fixed")
}
var gateway = Catalog.kimiCodeTemplate()
gateway.compat.useBearerAuth = true
let kimi = preset(gateway, "kimi-for-coding")
precondition(config(gateway, kimi)["authHeader"] == true)
gateway.compat.extraHeaders["aUtHoRiZaTiOn"] = "fixture"
let owned = config(gateway, kimi)
precondition(owned["authHeader"] == false && owned["wire"]?["bearerOnly"] == true)

var chat = Catalog.openAITemplate()
chat.compat.maxTokensField = .maxTokens
chat.compat.supportsParallelToolCalls = false
chat.compat.supportsToolStream = true
for id in ["o1", "o3-mini", "o4-mini", "gpt-5", "gpt-6-sol", "gpt-6.3-astra"] {
    let c = config(chat, model("vendor/" + id))
    precondition(c["compat"]?["maxTokensField"] == "max_completion_tokens", id)
    precondition(c["compat"]?["supportsStore"] == false)
    precondition(c["compat"]?["promptCacheKeyMode"] == "disabled")
    precondition(c["compat"]?["zaiToolStream"] == true)
    precondition(c["wire"]?["parallelToolCalls"] == false)
    precondition(c["wire"]?["reasoningOff"] == "omit")
    precondition(c["model"]?["thinkingLevelMap"]?["max"]?.string == (id == "gpt-6.3-astra" ? "max" : "xhigh"))
}
precondition(config(chat, model("other"))["compat"]?["maxTokensField"] == "max_tokens")
chat.compat.maxTokensField = .omit
precondition(config(chat, model("gpt-5"))["omitMaxTokens"] == true)
var explicit = preset(chat, "gpt-5.4")
explicit.reasoningEfforts.append("none")
precondition(config(chat, explicit)["wire"]?["reasoningOff"] == "none")
explicit.id = "gpt-5"
precondition(config(chat, explicit)["wire"]?["reasoningOff"] == "omit")
for format in [WireCompat.ThinkingFormat.none, .anthropic] {
    chat.compat.thinkingFormat = format
    precondition(config(chat, explicit)["compat"]?["supportsReasoningEffort"] == false)
}
let router = Catalog.openRouterTemplate()
precondition(config(router, model("vendor/o3"))["wire"]?["reasoningOff"] == "omit")
precondition(config(router, model("vendor/other"))["wire"]?["reasoningOff"] == "nestedNone")
for endpoint in [Catalog.zaiEndpoint(), Catalog.zaiStandardTemplate(), Catalog.deepSeekEndpoint()] {
    let deep = endpoint.id == "deepseek"
    var spec = preset(endpoint, deep ? "deepseek-v4-pro" : "glm-5.3")
    spec.reasoningEfforts = Mapper.thinkingLevels
    let c = config(endpoint, spec)
    precondition(c["compat"]?["supportsReasoningEffort"] == true)
    precondition(c["wire"]?["reasoningOff"]?.string == (deep ? "disabled" : "omit"))
    let map = c["model"]?["thinkingLevelMap"]
    precondition(map?["minimal"] == "low" && map?["medium"] == "high" && map?["xhigh"] == "max")
}
let moon = Catalog.moonshotTemplate()
let moonConfig = config(moon, preset(moon, "kimi-k2.5"))
precondition(moonConfig["compat"]?["supportsReasoningEffort"] == true)
// OpenAIChatTransport.swift:690 sent Moonshot only `reasoning_effort`, no `thinking` object.
precondition(moonConfig["compat"]?["thinkingFormat"] == "openai")
let meta = Catalog.metaEndpoint()
for id in ["muse-ember-1.0", "muse-wonder-1.0"] {
    let spec = preset(meta, id)
    let c = config(meta, spec)
    precondition(c["compat"]?["promptCacheKeyMode"] == "disabled")
    for level in ["xhigh", "max"] {
        precondition(Mapper.thinkingLevel(forEffort: level, spec: spec) == level, id)
        precondition(c["model"]?["thinkingLevelMap"]?[level]?.string == level, id)
    }
}
print("PASS Tivano Code wire mapping")
"""


def main():
    try:
        swift = source()
    except Exception as error:  # A missing or duplicate marker fails loudly.
        print("FAIL extract: %s" % error)
        return 1
    with tempfile.TemporaryDirectory(prefix="tivano-wire-") as directory:
        main_file = Path(directory) / "main.swift"
        binary = main_file.with_suffix("")
        main_file.write_text(swift)
        built = subprocess.run(["xcrun", "swiftc", str(main_file), "-o", str(binary)], cwd=directory)
        if built.returncode != 0:
            print("FAIL compile: swiftc exited with status %d" % built.returncode)
            return 1
        # A failed precondition names the model; the process then dies with a signal.
        ran = subprocess.run([str(binary)], cwd=directory)
        if ran.returncode != 0:
            print("FAIL tivano_code_wire_mapping_checks: a mapping assertion failed (status %d)" % ran.returncode)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
