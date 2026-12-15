#!/usr/bin/env python3
"""Offline guard: headless agent CLI protocol v1.2 models, EphemeralAgentRunner policy, media, and recovery contracts.

Compiles production `Tivano/Core/Models/LocalControl.swift`, `PathIdentity.swift`, `Coding.swift` and
`BYOKConfig.swift` together with verbatim extracted helpers from
`Tivano/App/Control/EphemeralAgentRunner.swift`, `EphemeralAgentRunner+Media.swift`,
`GeminiNativeTransport.swift`, `WireTransport.swift`, `Provider.swift`, `Text.swift` and `Storage.swift`, and verifies:
- `ControlAgentCapabilities` and `ControlAgentModels` v1.0/v1.1 Codable compatibility plus v1.2 `images`/`videos`
  (older payloads default both to false; `.current` advertises both).
- `ControlAgentModel` v1.0/v1.1 decode with `provider`/`supportsImages`/`supportsVideo` nil, and v1.2 round-trip.
- `ControlAgentRun` v1.0/v1.1 optional fields (`systemPrompt`, `addDirs`, `allowShell`, `strictSession`) and v1.2
  `images`/`videos` path arrays.
- `ControlAgentEvent` v1.1 encoding (`session.resumed`, `tool_end.status`/`summary` with 500-char cap,
  `done.stopReason`, and `session_expired`/`policy_denied`/`interrupted`/`unsupported_video_modality` error codes).
- `EphemeralAgentRunner` directory canonicalization, effective system prompt construction,
  non-native provider `<system_instructions>` prompt prepending, strict-session & post-start
  `session` emission guards, tool summary/status capture, and single-retry policy-denial recovery
  with truthful `policy_denied` termination.
- Media helpers: `supportsImages`, `videoDeliveryMode`/`supportsVideo` (Antigravity local read_file, Tivano Code
  native Gemini, everything else unsupported), `validateImageAttachments`/`validateVideoAttachments` path
  validation, `videoParentDirectories` dedupe, and `appendLocalVideoContext` formatting.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LOCAL_CONTROL = ROOT / 'Tivano/Core/Models/LocalControl.swift'
PATH_IDENTITY = ROOT / 'Tivano/Core/Support/PathIdentity.swift'
CODING = ROOT / 'Tivano/Core/Support/Coding.swift'
TEXT = ROOT / 'Tivano/Core/Support/Text.swift'
BYOK_CONFIG = ROOT / 'Tivano/Core/Models/BYOKConfig.swift'
PROVIDER = ROOT / 'Tivano/Core/Models/Provider.swift'
STORAGE = ROOT / 'Tivano/Services/Store/Storage.swift'
APP_CONTROL = ROOT / 'Tivano/App/Control/AppControlService.swift'
APP_MODEL = ROOT / 'Tivano/App/AppModel.swift'
RUNNER = ROOT / 'Tivano/App/Control/EphemeralAgentRunner.swift'
RUNNER_MEDIA = ROOT / 'Tivano/App/Control/EphemeralAgentRunner+Media.swift'
WIRE_TRANSPORT = ROOT / 'Tivano/Services/Providers/TivanoCode/WireTransport.swift'
GEMINI_TRANSPORT = ROOT / 'Tivano/Services/Providers/TivanoCode/GeminiNativeTransport.swift'

CANONICALIZE_MARKER = 'private static func canonicalizeDirectories(_ rawDirs: [String]?, cwdPath: String) -> Result<[String], ResolutionFailure>'
EFFECTIVE_PROMPT_MARKER = 'private static func buildEffectiveSystemPrompt(deniesShell: Bool, requested: String?) -> String?'
NATIVE_PROMPT_MARKER = 'private static func supportsNativeAppendSystemPrompt(_ provider: ProviderKind) -> Bool'
INITIAL_PROMPT_MARKER = 'private static func initialTurnPrompt('
WIRE_STATUS_MARKER = 'private static func wireToolStatus(for status: ToolCall.Status) -> String'
RECOVERY_PROMPT_MARKER = 'private static func policyRecoveryPrompt(declinedTitles: [String], allowShell: Bool) -> String'
POLICY_MSG_MARKER = 'private static func policyDeniedMessage(titles: [String], detail: String? = nil) -> String'
RESOLVE_APPROVAL_MARKER = 'private static func resolveApprovalDecision(for request: ApprovalRequest, allowShell: Bool) -> (optionID: String, approved: Bool)'
APPROVAL_OPTION_MARKER = 'private static func approvalOptionID(for request: ApprovalRequest) -> String'

SWIFT_TEMPLATE = r'''import Foundation
import UniformTypeIdentifiers

/// Surrounding catalog/provider types are synthetic; only the declarations the media helpers read
/// (ProviderKind.supportsImages, ModelOption.id/supportsVision) matter here.
enum ProviderKind: String, CaseIterable, Sendable {
    case codex, claude, copilot, commandcode, pi, omp, zcode
    case opencode, grok, devin, antigravity, kimi, dsh, minimaxCode
    case tivanoCode
    __PROVIDER_SUPPORTS_IMAGES_LINE__
}

/// Mirrors the stored properties of `Attachment` (Tivano/Core/Models/Timeline.swift); the
/// production struct's ImageIO helpers are outside this harness.
struct Attachment: Hashable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var mimeType: String
}

/// Stands in for the catalog row; the media helpers read only `id` and `supportsVision`.
struct ModelOption: Sendable {
    var id: String
    var name: String
    var supportsVision: Bool?
    init(id: String, name: String, supportsVision: Bool? = nil) {
        self.id = id
        self.name = name
        self.supportsVision = supportsVision
    }
}

struct ToolCall: Sendable {
    enum Status: Sendable {
        case running
        case completed
        case failed
        case declined
    }
}

struct ApprovalRequest: Sendable {
    enum Kind: Sendable {
        case command
        case fileChange
        case tool
        case permissions
        case plan
    }

    struct Option: Sendable {
        enum Role: Sendable {
            case approve
            case approveAlways
            case decline
            case cancel
        }

        var id: String
        var title: String
        var role: Role
    }

    var kind: Kind
    var options: [Option]
}

extension String {
    __STRING_TRIMMED_LINE__
}

/// The production `GeminiNativeTransport` struct needs the whole wire stack; only its pure
/// capability helpers are exercised here, verbatim.
enum WireURL {
    __WIRE_NORMALIZED_BASE_URL_FN__
}

enum GeminiNativeTransport {
    __GEMINI_ENDPOINT_FN__

    __GEMINI_MODEL_FN__

    __GEMINI_NATIVE_VIDEO_FN__
}

/// The production class is @MainActor and App-bound; the media extension only adds nonisolated
/// static helpers and this nested failure type, so an enum with the same nested type hosts it.
enum EphemeralAgentRunner {
    struct ResolutionFailure: Error, Sendable {
        var code: ControlAgentErrorCode
        var message: String
    }
}

__MEDIA_EXTENSION__

__MIME_TYPE_ENUM__

enum RunnerHarness {
    struct ResolutionFailure: Error {
        var code: ControlAgentErrorCode
        var message: String
    }

    __HEADLESS_POLICY_LINE__
    __POLICY_TOOL_SUMMARY_LINE__
    __SECRET_REGEXES_DECL__

__CANONICALIZE_FN__

__EFFECTIVE_PROMPT_FN__

__NATIVE_PROMPT_FN__

__INITIAL_PROMPT_FN__

__WIRE_STATUS_FN__

__RECOVERY_PROMPT_FN__

__POLICY_MSG_FN__

__RESOLVE_APPROVAL_FN__

__APPROVAL_OPTION_FN__

    static func testCanonicalize(_ dirs: [String]?, cwd: String) -> Result<[String], ResolutionFailure> {
        canonicalizeDirectories(dirs, cwdPath: cwd)
    }

    static func testEffectivePrompt(deniesShell: Bool, requested: String?) -> String? {
        buildEffectiveSystemPrompt(deniesShell: deniesShell, requested: requested)
    }

    static func testInitialPrompt(_ prompt: String, provider: ProviderKind, effective: String?, resumed: Bool) -> String {
        initialTurnPrompt(prompt, provider: provider, effectiveSystemPrompt: effective, isResumed: resumed)
    }

    static func testWireStatus(_ status: ToolCall.Status) -> String {
        wireToolStatus(for: status)
    }

    static func testRecoveryPrompt(titles: [String], allowShell: Bool) -> String {
        policyRecoveryPrompt(declinedTitles: titles, allowShell: allowShell)
    }

    static func testPolicyMessage(titles: [String], detail: String? = nil) -> String {
        policyDeniedMessage(titles: titles, detail: detail)
    }

    static func testApprovalDecision(request: ApprovalRequest, allowShell: Bool) -> (optionID: String, approved: Bool) {
        resolveApprovalDecision(for: request, allowShell: allowShell)
    }

    static func testSecretRegexCount() -> Int {
        secretRegexes.count
    }

    static func testRedactSecrets(_ raw: String) -> String {
        var cleaned = raw
        for regex in secretRegexes {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "[redacted]")
        }
        return cleaned
    }
}

func jsonObject(_ line: ControlAgentLine) throws -> [String: Any] {
    guard let obj = try JSONSerialization.jsonObject(with: Data(line.json.utf8)) as? [String: Any] else {
        fatalError("Expected JSON object in \(line.json)")
    }
    return obj
}

@main struct EphemeralAgentChecks {
    static func main() throws {
        // 1. ControlAgentCapabilities & ControlAgentModels v1.0 / v1.1 / v1.2 round-trip
        precondition(
            ControlAgentCapabilities.current.systemPrompt
                && ControlAgentCapabilities.current.strictSession
                && ControlAgentCapabilities.current.addDir
                && ControlAgentCapabilities.current.allowShell,
            "ControlAgentCapabilities.current must enable all v1.1 flags"
        )
        precondition(
            ControlAgentCapabilities.current.images && ControlAgentCapabilities.current.videos,
            "ControlAgentCapabilities.current must advertise images and videos"
        )
        let modelsV11 = ControlAgentModels(models: [], capabilities: .current)
        let encodedModels = try LocalControl.encoder().encode(modelsV11)
        let decodedModelsV11 = try LocalControl.decoder().decode(ControlAgentModels.self, from: encodedModels)
        precondition(decodedModelsV11.capabilities == .current, "ControlAgentModels v1.1 capabilities round-trip failed")

        let decodedModelsV10 = try LocalControl.decoder().decode(
            ControlAgentModels.self,
            from: Data(#"{"version":1,"models":[]}"#.utf8)
        )
        precondition(decodedModelsV10.capabilities == nil, "ControlAgentModels v1.0 decoding must leave capabilities nil")

        let legacyCapabilities = try LocalControl.decoder().decode(
            ControlAgentCapabilities.self,
            from: Data(#"{"systemPrompt":true,"strictSession":true,"addDir":true,"allowShell":true}"#.utf8)
        )
        precondition(
            !legacyCapabilities.images && !legacyCapabilities.videos
                && legacyCapabilities.systemPrompt && legacyCapabilities.strictSession
                && legacyCapabilities.addDir && legacyCapabilities.allowShell,
            "v1.1 ControlAgentCapabilities without images/videos must decode both as false"
        )
        let currentCapabilities = try JSONSerialization.jsonObject(with: LocalControl.encoder().encode(ControlAgentCapabilities.current)) as? [String: Any]
        precondition(
            Set(currentCapabilities?.keys.map { $0 } ?? []) == Set(["systemPrompt", "strictSession", "addDir", "allowShell", "images", "videos"])
                && currentCapabilities?["images"] as? Bool == true
                && currentCapabilities?["videos"] as? Bool == true,
            "ControlAgentCapabilities must encode images and videos beside the v1.1 flags"
        )
        let decodedModelsLegacyCaps = try LocalControl.decoder().decode(
            ControlAgentModels.self,
            from: Data(#"{"version":1,"models":[],"capabilities":{"systemPrompt":true,"strictSession":true,"addDir":true,"allowShell":true}}"#.utf8)
        )
        precondition(
            decodedModelsLegacyCaps.capabilities?.images == false && decodedModelsLegacyCaps.capabilities?.videos == false,
            "v1.1 agentModels payload with legacy capabilities must default media flags to false"
        )

        // ControlAgentModel v1.0/v1.1 decode and v1.2 round-trip.
        let modelV11 = try LocalControl.decoder().decode(
            ControlAgentModel.self,
            from: Data(#"{"id":"claude/sonnet","label":"Sonnet","providerName":"Claude Code","isDefault":true}"#.utf8)
        )
        precondition(
            modelV11.id == "claude/sonnet" && modelV11.label == "Sonnet" && modelV11.providerName == "Claude Code" && modelV11.isDefault
                && modelV11.provider == nil && modelV11.supportsImages == nil && modelV11.supportsVideo == nil,
            "ControlAgentModel v1.1 without provider/supportsImages/supportsVideo must decode them as nil"
        )
        let modelV11JSON = try JSONSerialization.jsonObject(with: LocalControl.encoder().encode(modelV11)) as? [String: Any]
        precondition(
            Set(modelV11JSON?.keys.map { $0 } ?? []) == Set(["id", "label", "providerName", "isDefault"]),
            "ControlAgentModel must omit unset v1.2 keys so legacy payloads stay unchanged"
        )
        let modelV12 = ControlAgentModel(
            id: "antigravity/gemini-3-pro", label: "Gemini 3 Pro", providerName: "Antigravity", isDefault: false,
            provider: "antigravity", supportsImages: true, supportsVideo: true
        )
        let decodedModelV12 = try LocalControl.decoder().decode(ControlAgentModel.self, from: LocalControl.encoder().encode(modelV12))
        let modelV12JSON = try JSONSerialization.jsonObject(with: LocalControl.encoder().encode(modelV12)) as? [String: Any]
        precondition(
            decodedModelV12 == modelV12 && decodedModelV12.provider == "antigravity"
                && decodedModelV12.supportsImages == true && decodedModelV12.supportsVideo == true
                && modelV12JSON?["provider"] as? String == "antigravity"
                && modelV12JSON?["supportsImages"] as? Bool == true
                && modelV12JSON?["supportsVideo"] as? Bool == true
                && Set(modelV12JSON?.keys.map { $0 } ?? []) == Set(["id", "label", "providerName", "isDefault", "provider", "supportsImages", "supportsVideo"]),
            "ControlAgentModel v1.2 must round-trip provider, supportsImages, and supportsVideo beside the legacy fields"
        )
        let modelV12Partial = ControlAgentModel(id: "codex", label: "GPT-5", providerName: "Codex", isDefault: true, supportsImages: false)
        let decodedModelV12Partial = try LocalControl.decoder().decode(ControlAgentModel.self, from: LocalControl.encoder().encode(modelV12Partial))
        precondition(
            decodedModelV12Partial == modelV12Partial && decodedModelV12Partial.provider == nil && decodedModelV12Partial.supportsVideo == nil,
            "ControlAgentModel v1.2 leaves individually unset optional fields nil"
        )
        let modelsV12 = ControlAgentModels(models: [modelV12, modelV12Partial], capabilities: .current)
        let decodedModelsV12 = try LocalControl.decoder().decode(ControlAgentModels.self, from: LocalControl.encoder().encode(modelsV12))
        precondition(decodedModelsV12.models == modelsV12.models && decodedModelsV12.capabilities == .current, "ControlAgentModels v1.2 round-trip failed")

        // 2. ControlAgentRun v1.0 / v1.1 / v1.2 Codable compatibility
        let decodedRunV10 = try LocalControl.decoder().decode(
            ControlAgentRun.self,
            from: Data(#"{"cwd":"/tmp","prompt":"hello"}"#.utf8)
        )
        precondition(
            decodedRunV10.cwd == "/tmp"
                && decodedRunV10.prompt == "hello"
                && decodedRunV10.systemPrompt == nil
                && decodedRunV10.addDirs == nil
                && decodedRunV10.allowShell == nil
                && decodedRunV10.strictSession == nil
                && decodedRunV10.images == nil
                && decodedRunV10.videos == nil,
            "ControlAgentRun v1.0 decoding failed"
        )
        let runV10JSON = try JSONSerialization.jsonObject(with: LocalControl.encoder().encode(decodedRunV10)) as? [String: Any]
        precondition(
            Set(runV10JSON?.keys.map { $0 } ?? []) == Set(["cwd", "prompt"]),
            "ControlAgentRun must omit unset images/videos keys so pure-text payloads stay unchanged"
        )
        let runV11 = ControlAgentRun(
            cwd: "/tmp",
            model: "claude/sonnet",
            session: "sid-1",
            prompt: "edit file",
            systemPrompt: "Be concise.",
            addDirs: ["/tmp/extra"],
            allowShell: true,
            strictSession: true
        )
        let decodedRunV11 = try LocalControl.decoder().decode(
            ControlAgentRun.self,
            from: try LocalControl.encoder().encode(runV11)
        )
        precondition(
            decodedRunV11.systemPrompt == "Be concise."
                && decodedRunV11.addDirs == ["/tmp/extra"]
                && decodedRunV11.allowShell == true
                && decodedRunV11.strictSession == true
                && decodedRunV11.images == nil
                && decodedRunV11.videos == nil,
            "ControlAgentRun v1.1 round-trip failed"
        )
        let runV12 = ControlAgentRun(cwd: "/tmp", prompt: "hi", images: ["/tmp/a.png", "/tmp/b.png"], videos: ["/tmp/clip.mp4"])
        let decodedRunV12 = try LocalControl.decoder().decode(ControlAgentRun.self, from: LocalControl.encoder().encode(runV12))
        let runV12JSON = try JSONSerialization.jsonObject(with: LocalControl.encoder().encode(runV12)) as? [String: Any]
        precondition(
            decodedRunV12.images == ["/tmp/a.png", "/tmp/b.png"] && decodedRunV12.videos == ["/tmp/clip.mp4"]
                && runV12JSON?["images"] as? [String] == ["/tmp/a.png", "/tmp/b.png"]
                && runV12JSON?["videos"] as? [String] == ["/tmp/clip.mp4"],
            "ControlAgentRun v1.2 must round-trip images and videos as path arrays"
        )
        let runV11Wire = try LocalControl.decoder().decode(
            ControlAgentRun.self,
            from: Data(#"{"cwd":"/tmp","prompt":"hi","systemPrompt":"sys","addDirs":["/tmp/a"],"allowShell":true,"strictSession":true}"#.utf8)
        )
        precondition(runV11Wire.images == nil && runV11Wire.videos == nil, "v1.1 ControlAgentRun without images/videos must decode them as nil")

        // 3. ControlAgentEvent v1.1 / v1.2 encoding & backwards compatibility
        let sessionBare = try jsonObject(ControlAgentEvent.session("s-1").line)
        precondition(Set(sessionBare.keys) == Set(["type", "session"]), "session without resumed must omit resumed")
        let sessionResumedTrue = try jsonObject(ControlAgentEvent.session("s-1", resumed: true).line)
        precondition(sessionResumedTrue["resumed"] as? Bool == true, "session(resumed: true) must encode resumed=true")
        let sessionResumedFalse = try jsonObject(ControlAgentEvent.session("s-2", resumed: false).line)
        precondition(sessionResumedFalse["resumed"] as? Bool == false, "session(resumed: false) must encode resumed=false")

        let toolEndBare = try jsonObject(ControlAgentEvent.toolEnd(id: "t-1", ok: true).line)
        precondition(Set(toolEndBare.keys) == Set(["type", "id", "ok"]), "toolEnd without status/summary must omit them")

        let toolEndTrimmed = try jsonObject(ControlAgentEvent.toolEnd(id: "t-2", ok: false, status: "declined", summary: "  Denied by policy  ").line)
        precondition(
            toolEndTrimmed["status"] as? String == "declined"
                && toolEndTrimmed["summary"] as? String == "Denied by policy",
            "toolEnd must encode status and trimmed summary"
        )

        let toolEndBlankSummary = try jsonObject(ControlAgentEvent.toolEnd(id: "t-3", ok: false, status: "failed", summary: "  \n\t ").line)
        precondition(toolEndBlankSummary["summary"] == nil, "toolEnd must omit whitespace-only summary")

        let longSummary = String(repeating: "z", count: 700)
        let toolEndCapped = try jsonObject(ControlAgentEvent.toolEnd(id: "t-4", ok: false, status: "failed", summary: longSummary).line)
        let cappedText = toolEndCapped["summary"] as? String ?? ""
        precondition(cappedText.count == ControlAgentEvent.maxToolSummaryLength && cappedText.hasSuffix("…"), "toolEnd summary must cap at 500 chars")

        let doneBare = try jsonObject(ControlAgentEvent.done().line)
        precondition(Set(doneBare.keys) == Set(["type"]), "done without stopReason must omit stopReason")
        let doneWithReason = try jsonObject(ControlAgentEvent.done(stopReason: "end_turn").line)
        precondition(doneWithReason["stopReason"] as? String == "end_turn", "done(stopReason:) must encode stopReason")

        for (code, raw) in [
            (ControlAgentErrorCode.sessionExpired, "session_expired"),
            (.policyDenied, "policy_denied"),
            (.interrupted, "interrupted"),
            (.unsupportedVideoModality, "unsupported_video_modality"),
        ] {
            let errObj = try jsonObject(ControlAgentEvent.error(code, "detail").line)
            precondition(errObj["code"] as? String == raw, "error code \(raw) mismatch")
        }
        precondition(
            ControlAgentErrorCode.unsupportedVideoModality.rawValue == "unsupported_video_modality",
            "unsupportedVideoModality raw value must be unsupported_video_modality"
        )

        // 4. Effective system prompt & non-native prompt prepending
        let noShellDefault = RunnerHarness.testEffectivePrompt(deniesShell: true, requested: nil)
        precondition(noShellDefault?.contains("Shell command execution and interactive user prompts are disabled") == true, "deniesShell must inject headless policy")
        let noShellCombined = RunnerHarness.testEffectivePrompt(deniesShell: true, requested: "Stay brief.")
        precondition(noShellCombined?.hasSuffix("Stay brief.") == true && noShellCombined?.contains("Shell command execution") == true, "deniesShell + custom prompt must combine")
        precondition(RunnerHarness.testEffectivePrompt(deniesShell: false, requested: nil) == nil, "allowShell + nil requested must produce nil")
        precondition(RunnerHarness.testEffectivePrompt(deniesShell: false, requested: "Custom") == "Custom", "allowShell + custom must preserve custom")

        let nonNativePrompt = RunnerHarness.testInitialPrompt("Do task", provider: .antigravity, effective: "Rules here", resumed: false)
        precondition(nonNativePrompt == "<system_instructions>\nRules here\n</system_instructions>\n\nDo task", "non-native provider initial turn must prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .antigravity, effective: "Rules here", resumed: true) == "Do task", "resumed turn must not re-prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .commandcode, effective: "Rules here", resumed: false).hasPrefix("<system_instructions>\n"), "commandcode must prepend <system_instructions>")
        precondition(RunnerHarness.testInitialPrompt("Do task", provider: .zcode, effective: "Rules here", resumed: false).hasPrefix("<system_instructions>\n"), "zcode must prepend <system_instructions>")
        for native in [ProviderKind.claude, .codex, .copilot, .omp, .pi, .tivanoCode] {
            precondition(
                RunnerHarness.testInitialPrompt("Do task", provider: native, effective: "Rules here", resumed: false) == "Do task",
                "native provider \(native.rawValue) must not prepend <system_instructions>"
            )
        }

        // 5. Directory validation & canonicalization
        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("tivano-ephemeral-dirs-\(UUID().uuidString)", isDirectory: true)
        let cwdDir = tempBase.appendingPathComponent("cwd", isDirectory: true)
        let extraDir = tempBase.appendingPathComponent("extra", isDirectory: true)
        let regularFile = tempBase.appendingPathComponent("file.txt")
        try fm.createDirectory(at: cwdDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: extraDir, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: regularFile)
        defer { try? fm.removeItem(at: tempBase) }

        if case .success(let canonical) = RunnerHarness.testCanonicalize([cwdDir.path, extraDir.path, extraDir.path], cwd: cwdDir.path) {
            precondition(canonical == [extraDir.resolvingSymlinksInPath().path], "canonicalizeDirectories must dedupe and exclude cwd")
        } else {
            fatalError("canonicalizeDirectories failed on valid dirs")
        }
        if case .failure(let relErr) = RunnerHarness.testCanonicalize(["relative/path"], cwd: cwdDir.path) {
            precondition(relErr.code == .bad_request, "relative addDir must fail with bad_request")
        } else {
            fatalError("relative addDir must fail")
        }
        if case .failure(let missingErr) = RunnerHarness.testCanonicalize([tempBase.appendingPathComponent("missing").path], cwd: cwdDir.path) {
            precondition(missingErr.code == .bad_request, "missing addDir must fail with bad_request")
        } else {
            fatalError("missing addDir must fail")
        }
        if case .failure(let fileErr) = RunnerHarness.testCanonicalize([regularFile.path], cwd: cwdDir.path) {
            precondition(fileErr.code == .bad_request, "regular file addDir must fail with bad_request")
        } else {
            fatalError("regular file addDir must fail")
        }

        // 6. Tool status mapping, approval decisions & policy recovery messaging
        precondition(RunnerHarness.testWireStatus(.completed) == "completed")
        precondition(RunnerHarness.testWireStatus(.declined) == "declined")
        precondition(RunnerHarness.testWireStatus(.failed) == "failed")
        let cmdReq = ApprovalRequest(kind: .command, options: [
            .init(id: "allow", title: "Allow", role: .approve),
            .init(id: "deny", title: "Deny", role: .decline),
        ])
        let deniedCmd = RunnerHarness.testApprovalDecision(request: cmdReq, allowShell: false)
        precondition(!deniedCmd.approved && deniedCmd.optionID == "deny", "command must be declined when allowShell=false")
        let allowedCmd = RunnerHarness.testApprovalDecision(request: cmdReq, allowShell: true)
        precondition(allowedCmd.approved && allowedCmd.optionID == "allow", "command must be approved when allowShell=true")
        let recoveryPrompt = RunnerHarness.testRecoveryPrompt(titles: ["ls -la"], allowShell: false)
        precondition(recoveryPrompt.contains("ls -la") && recoveryPrompt.contains("headless session policy"), "recovery prompt must explain policy denial")
        let policyMsg = RunnerHarness.testPolicyMessage(titles: ["ls -la"])
        precondition(policyMsg.contains("ls -la") && policyMsg.contains("headless session policy"), "policyDenied message must mention denied action")

        // 7. Precompiled secret redaction regexes
        precondition(RunnerHarness.testSecretRegexCount() == 3, "secretRegexes must precompile all 3 redaction patterns")
        precondition(RunnerHarness.testRedactSecrets("Header: Bearer abcdef1234567890") == "Header: [redacted]", "Bearer token must be redacted")
        precondition(RunnerHarness.testRedactSecrets("api_key=supersecret123") == "[redacted]", "api_key assignment must be redacted")
        precondition(RunnerHarness.testRedactSecrets("failed with sk-1234567890abcdef") == "failed with [redacted]", "sk- token must be redacted")
        precondition(RunnerHarness.testRedactSecrets("Regular provider error") == "Regular provider error", "non-secret text must not be altered")

        // 8. Multimodal media helpers (verbatim EphemeralAgentRunner+Media.swift)
        func modelOption(_ id: String, supportsVision: Bool? = nil) -> ModelOption {
            ModelOption(id: id, name: id, supportsVision: supportsVision)
        }
        precondition(EphemeralAgentRunner.supportsImages(provider: .claude, option: modelOption("sonnet")), "supportsImages: nil supportsVision must fall back to ProviderKind.supportsImages for Claude")
        precondition(!EphemeralAgentRunner.supportsImages(provider: .claude, option: modelOption("sonnet", supportsVision: false)), "supportsImages: supportsVision=false must override the provider fallback")
        precondition(EphemeralAgentRunner.supportsImages(provider: .dsh, option: modelOption("reasoner", supportsVision: true)), "supportsImages: supportsVision=true must override a non-image provider")
        precondition(!EphemeralAgentRunner.supportsImages(provider: .dsh, option: modelOption("reasoner")), "supportsImages: dsh is not an image provider")
        precondition(!EphemeralAgentRunner.supportsImages(provider: .zcode, option: modelOption("glm")), "supportsImages: zcode is not an image provider")
        precondition(EphemeralAgentRunner.supportsImages(provider: .antigravity, option: modelOption("gemini-3-pro")), "supportsImages: antigravity must fall back to ProviderKind.supportsImages")
        precondition(EphemeralAgentRunner.supportsImages(provider: .tivanoCode, option: modelOption("gemini/gemini-2.5-pro")), "supportsImages: tivanoCode must fall back to ProviderKind.supportsImages")

        let geminiEndpoint = BYOKEndpoint(id: "gemini", name: "Gemini", presetKind: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta", wireProtocol: .openAIChat, auth: .none)
        let googleHostEndpoint = BYOKEndpoint(id: "custom-google", name: "Custom Google", baseURL: "https://generativelanguage.googleapis.com/v1beta/", wireProtocol: .openAIChat, auth: .none)
        let openAIEndpoint = BYOKEndpoint(id: "openai", name: "OpenAI", presetKind: .openai, baseURL: "https://api.openai.com/v1", wireProtocol: .openAIChat, auth: .none)
        let byokEndpoints = [geminiEndpoint, openAIEndpoint]
        let nativeGemini = modelOption("gemini/gemini-2.5-pro")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .antigravity, option: modelOption("gemini-3-pro"), byokEndpoints: byokEndpoints) == .localReadFile, "videoDeliveryMode: Antigravity Gemini must read videos through local read_file")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .antigravity, option: modelOption("GEMINI-2.5-FLASH"), byokEndpoints: byokEndpoints) == .localReadFile, "videoDeliveryMode: Antigravity Gemini match must be case-insensitive")
        for nonGemini in ["claude-sonnet-4-5", "gpt-oss-120b"] {
            precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .antigravity, option: modelOption(nonGemini), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: Antigravity \(nonGemini) must be unsupported")
            precondition(!EphemeralAgentRunner.supportsVideo(provider: .antigravity, option: modelOption(nonGemini), byokEndpoints: byokEndpoints), "supportsVideo: Antigravity \(nonGemini) must be false")
        }
        precondition(EphemeralAgentRunner.supportsVideo(provider: .antigravity, option: modelOption("gemini-3-pro"), byokEndpoints: byokEndpoints), "supportsVideo: Antigravity Gemini must be true")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: nativeGemini, byokEndpoints: byokEndpoints) == .nativeProtocol, "videoDeliveryMode: Tivano Code Gemini preset endpoint must stream video natively")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("custom-google/gemini-2.5-pro"), byokEndpoints: [googleHostEndpoint]) == .nativeProtocol, "videoDeliveryMode: a Google-hosted endpoint without a preset kind must be native")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: nativeGemini, byokEndpoints: []) == .unsupported, "videoDeliveryMode: a missing endpoint must be unsupported")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: nativeGemini, byokEndpoints: [openAIEndpoint]) == .unsupported, "videoDeliveryMode: an endpoint id mismatch must be unsupported")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("unknown/gemini-2.5-pro"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: an unknown endpoint prefix must be unsupported")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/text-embedding-004"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: Gemini embeddings must not count as multimodal")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/imagen-4"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: Gemini imagen must be excluded")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/gemini-2.5-pro", supportsVision: false), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: supportsVision=false must disable native video")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/gemini-2.5-pro", supportsVision: true), byokEndpoints: byokEndpoints) == .nativeProtocol, "videoDeliveryMode: supportsVision=true must keep native video")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/models/gemini-2.5-pro"), byokEndpoints: byokEndpoints) == .nativeProtocol, "videoDeliveryMode: a models/ prefix must be tolerated")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("openai/gpt-4o"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: Tivano Code non-Gemini endpoint must be unsupported")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("bare-model"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: a model id without an endpoint prefix must be unsupported")
        precondition(EphemeralAgentRunner.videoDeliveryMode(provider: .tivanoCode, option: modelOption("gemini/"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: an empty model id after the slash must be unsupported")
        precondition(EphemeralAgentRunner.supportsVideo(provider: .tivanoCode, option: nativeGemini, byokEndpoints: byokEndpoints), "supportsVideo: Tivano Code Gemini must be true")
        precondition(!EphemeralAgentRunner.supportsVideo(provider: .tivanoCode, option: nativeGemini, byokEndpoints: []), "supportsVideo: Tivano Code Gemini without an endpoint must be false")
        for provider in [ProviderKind.claude, .codex, .pi] {
            precondition(EphemeralAgentRunner.videoDeliveryMode(provider: provider, option: modelOption("gemini-2.5-pro"), byokEndpoints: byokEndpoints) == .unsupported, "videoDeliveryMode: \(provider.rawValue) must never deliver video")
        }

        let mediaRoot = fm.temporaryDirectory.appendingPathComponent("tivano-ephemeral-media-\(UUID().uuidString)", isDirectory: true)
        let shots = mediaRoot.appendingPathComponent("shots", isDirectory: true)
        let clips = mediaRoot.appendingPathComponent("clips", isDirectory: true)
        try fm.createDirectory(at: shots, withIntermediateDirectories: true)
        try fm.createDirectory(at: clips, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: mediaRoot) }
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let mp4Header = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x70, 0x34, 0x32])
        let movHeader = Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x71, 0x74, 0x20, 0x20])
        let m4vHeader = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x56, 0x20])
        func sparseFixture(_ header: Data, at url: URL, size: Int) throws {
            try header.write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        func expectSuccess(_ result: Result<[Attachment], EphemeralAgentRunner.ResolutionFailure>, _ label: String) -> [Attachment] {
            guard case .success(let attachments) = result else {
                fatalError("\(label): expected success")
            }
            return attachments
        }
        func expectFailure(_ result: Result<[Attachment], EphemeralAgentRunner.ResolutionFailure>, code: ControlAgentErrorCode, message: String, _ label: String) {
            guard case .failure(let failure) = result else {
                fatalError("\(label): expected \(code.rawValue)")
            }
            precondition(failure.code == code && failure.message == message, "\(label): expected \(code.rawValue) '\(message)', got \(failure.code.rawValue) '\(failure.message)'")
        }

        let onePNG = shots.appendingPathComponent("one.png")
        let twoPNG = shots.appendingPathComponent("two.png")
        let notesTXT = shots.appendingPathComponent("notes.txt")
        let pngFolder = shots.appendingPathComponent("folder.png", isDirectory: true)
        let aliasTXT = shots.appendingPathComponent("alias.txt")
        let aliasPNG = shots.appendingPathComponent("alias.png")
        try pngHeader.write(to: onePNG)
        try pngHeader.write(to: twoPNG)
        try Data("plain text".utf8).write(to: notesTXT)
        try fm.createDirectory(at: pngFolder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: aliasTXT, withDestinationURL: onePNG)
        try fm.createSymbolicLink(at: aliasPNG, withDestinationURL: notesTXT)
        let clipMP4 = clips.appendingPathComponent("clip.mp4")
        let clipMOV = clips.appendingPathComponent("clip.mov")
        let clipM4V = clips.appendingPathComponent("clip.m4v")
        let mp4Folder = clips.appendingPathComponent("folder.mp4", isDirectory: true)
        let aliasVideoTXT = clips.appendingPathComponent("alias-video.txt")
        let fakeMP4 = clips.appendingPathComponent("fake.mp4")
        try mp4Header.write(to: clipMP4)
        try movHeader.write(to: clipMOV)
        try m4vHeader.write(to: clipM4V)
        try fm.createDirectory(at: mp4Folder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: aliasVideoTXT, withDestinationURL: clipMP4)
        try fm.createSymbolicLink(at: fakeMP4, withDestinationURL: notesTXT)

        precondition(expectSuccess(EphemeralAgentRunner.validateImageAttachments(nil), "nil images").isEmpty, "validateImageAttachments(nil) must succeed with no attachments")
        precondition(expectSuccess(EphemeralAgentRunner.validateImageAttachments([]), "empty images").isEmpty, "validateImageAttachments([]) must succeed with no attachments")
        let images = expectSuccess(EphemeralAgentRunner.validateImageAttachments([onePNG.path, twoPNG.path]), "two PNGs")
        precondition(images.count == 2 && images[0].path == onePNG.resolvingSymlinksInPath().path && images[1].path == twoPNG.resolvingSymlinksInPath().path, "validateImageAttachments must keep order and resolve attachment paths")
        precondition(images.map(\.name) == ["one.png", "two.png"] && images.map(\.mimeType) == ["image/png", "image/png"], "validateImageAttachments must name attachments after the file and use the image MIME type")
        let linkedImage = expectSuccess(EphemeralAgentRunner.validateImageAttachments([aliasTXT.path]), "alias.txt -> one.png")
        precondition(linkedImage.count == 1 && linkedImage[0].path == onePNG.resolvingSymlinksInPath().path && linkedImage[0].name == "one.png" && linkedImage[0].mimeType == "image/png", "validateImageAttachments must follow a symlink alias to the PNG target")
        expectFailure(EphemeralAgentRunner.validateImageAttachments(["relative/one.png"]), code: .bad_request, message: "Image path must be an absolute path.", "relative image")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([shots.appendingPathComponent("missing.png").path]), code: .bad_request, message: "Image file does not exist or is unreadable.", "missing image")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([pngFolder.path]), code: .bad_request, message: "Image path must point to a regular file.", "directory image")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([notesTXT.path]), code: .bad_request, message: "Image path must point to an image file.", "txt image")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([aliasPNG.path]), code: .bad_request, message: "Image path must point to an image file.", "alias.png -> notes.txt")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([clipMP4.path]), code: .bad_request, message: "Image path must point to an image file.", "mp4 as image")
        expectFailure(EphemeralAgentRunner.validateImageAttachments([onePNG.path, notesTXT.path]), code: .bad_request, message: "Image path must point to an image file.", "mixed valid and invalid images are all-or-nothing")
        expectFailure(
            EphemeralAgentRunner.validateImageAttachments(Array(repeating: onePNG.path, count: LocalControl.maxAgentImages + 1)),
            code: .bad_request, message: "Too many image attachments (maximum \(LocalControl.maxAgentImages)).", "over-count images"
        )
        precondition(expectSuccess(EphemeralAgentRunner.validateImageAttachments(Array(repeating: onePNG.path, count: LocalControl.maxAgentImages)), "max images").count == LocalControl.maxAgentImages, "validateImageAttachments must accept exactly maxAgentImages")
        let exactPNG = shots.appendingPathComponent("exact.png")
        try sparseFixture(pngHeader, at: exactPNG, size: LocalControl.maxAgentImageBytes)
        precondition(expectSuccess(EphemeralAgentRunner.validateImageAttachments([exactPNG.path]), "exact-size PNG").count == 1, "validateImageAttachments must accept an image at exactly maxAgentImageBytes")
        let bigPNG = shots.appendingPathComponent("big.png")
        try sparseFixture(pngHeader, at: bigPNG, size: LocalControl.maxAgentImageBytes + 1)
        expectFailure(EphemeralAgentRunner.validateImageAttachments([bigPNG.path]), code: .bad_request, message: "Image file exceeds maximum size of \(LocalControl.maxAgentImageBytes) bytes.", "over-size image")

        precondition(expectSuccess(EphemeralAgentRunner.validateVideoAttachments(nil), "nil videos").isEmpty, "validateVideoAttachments(nil) must succeed with no attachments")
        precondition(expectSuccess(EphemeralAgentRunner.validateVideoAttachments([]), "empty videos").isEmpty, "validateVideoAttachments([]) must succeed with no attachments")
        let videos = expectSuccess(EphemeralAgentRunner.validateVideoAttachments([clipMP4.path, clipMOV.path, clipM4V.path]), "mp4/mov/m4v")
        precondition(videos.map(\.path) == [clipMP4, clipMOV, clipM4V].map { $0.resolvingSymlinksInPath().path } && videos.map(\.name) == ["clip.mp4", "clip.mov", "clip.m4v"], "validateVideoAttachments must keep order and resolve attachment paths")
        precondition(videos.map(\.mimeType) == ["video/mp4", "video/quicktime", "video/x-m4v"], "validateVideoAttachments must use the video MIME type")
        let linkedVideo = expectSuccess(EphemeralAgentRunner.validateVideoAttachments([aliasVideoTXT.path]), "alias-video.txt -> clip.mp4")
        precondition(linkedVideo.count == 1 && linkedVideo[0].path == clipMP4.resolvingSymlinksInPath().path && linkedVideo[0].name == "clip.mp4" && linkedVideo[0].mimeType == "video/mp4", "validateVideoAttachments must follow a symlink alias to the video target")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments(["relative/clip.mp4"]), code: .bad_request, message: "Video path must be an absolute path.", "relative video")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([clips.appendingPathComponent("missing.mp4").path]), code: .bad_request, message: "Video file does not exist or is unreadable.", "missing video")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([mp4Folder.path]), code: .bad_request, message: "Video path must point to a regular file.", "directory video")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([notesTXT.path]), code: .bad_request, message: "Video path must point to a video file.", "txt video")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([fakeMP4.path]), code: .bad_request, message: "Video path must point to a video file.", "fake.mp4 -> notes.txt")
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([onePNG.path]), code: .bad_request, message: "Video path must point to a video file.", "png as video")
        expectFailure(
            EphemeralAgentRunner.validateVideoAttachments(Array(repeating: clipMP4.path, count: LocalControl.maxAgentVideos + 1)),
            code: .bad_request, message: "Too many video attachments (maximum \(LocalControl.maxAgentVideos)).", "over-count videos"
        )
        precondition(expectSuccess(EphemeralAgentRunner.validateVideoAttachments(Array(repeating: clipMP4.path, count: LocalControl.maxAgentVideos)), "max videos").count == LocalControl.maxAgentVideos, "validateVideoAttachments must accept exactly maxAgentVideos")
        let exactMP4 = clips.appendingPathComponent("exact.mp4")
        try sparseFixture(mp4Header, at: exactMP4, size: LocalControl.maxAgentVideoBytes)
        precondition(expectSuccess(EphemeralAgentRunner.validateVideoAttachments([exactMP4.path]), "exact-size mp4").count == 1, "validateVideoAttachments must accept a video at exactly maxAgentVideoBytes")
        let bigMP4 = clips.appendingPathComponent("big.mp4")
        try sparseFixture(mp4Header, at: bigMP4, size: LocalControl.maxAgentVideoBytes + 1)
        expectFailure(EphemeralAgentRunner.validateVideoAttachments([bigMP4.path]), code: .bad_request, message: "Video file exceeds maximum size of \(LocalControl.maxAgentVideoBytes) bytes.", "over-size video")

        let videoA = Attachment(id: UUID(), name: "a.mp4", path: clips.appendingPathComponent("a.mp4").path, mimeType: "video/mp4")
        let videoB = Attachment(id: UUID(), name: "b.mov", path: clips.appendingPathComponent("sub/b.mov").path, mimeType: "video/quicktime")
        let videoC = Attachment(id: UUID(), name: "c.mp4", path: shots.appendingPathComponent("c.mp4").path, mimeType: "video/mp4")
        let subClips = clips.appendingPathComponent("sub", isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        let parents = EphemeralAgentRunner.videoParentDirectories(for: [videoA, videoB, videoC, videoA, videoB])
        precondition(parents == [clips.standardizedFileURL.resolvingSymlinksInPath().path, subClips, shots.standardizedFileURL.resolvingSymlinksInPath().path], "videoParentDirectories must list each parent once in first-seen order")
        precondition(EphemeralAgentRunner.videoParentDirectories(for: []).isEmpty, "videoParentDirectories must return nothing without videos")

        precondition(EphemeralAgentRunner.appendLocalVideoContext("Plain prompt", videos: []) == "Plain prompt", "appendLocalVideoContext must return the prompt unchanged without videos")
        let withVideos = EphemeralAgentRunner.appendLocalVideoContext("Describe the cuts.", videos: [videoA, videoB])
        precondition(withVideos.hasPrefix("Describe the cuts.\n\n<attached_videos>\n"), "appendLocalVideoContext must append an <attached_videos> block after a blank line")
        precondition(withVideos.contains("read_file") && withVideos.contains("before answering:"), "appendLocalVideoContext must direct the agent to inspect the videos with its native file-reading tool")
        precondition(withVideos.contains("- \(videoA.path) (video/mp4)\n- \(videoB.path) (video/quicktime)\n"), "appendLocalVideoContext must list each video path with its MIME type in order")
        precondition(withVideos.hasSuffix("</attached_videos>"), "appendLocalVideoContext must close the <attached_videos> block")

        print("PASS: Headless agent protocol v1.2 models, images/videos capabilities and paths, media validation, Antigravity/Gemini video delivery, strictSession/resumed, tool_end summary, policy_denied, redaction, and idle/memory-pressure guards passed.")
    }
}
'''


def fail(message):
    print(f'FAIL: {message}', file=sys.stderr)
    raise SystemExit(1)


def source(path):
    if not path.is_file():
        fail(f'{path.relative_to(ROOT)} is missing')
    return path.read_text(encoding='utf-8')


def extract_line(text, prefix, path):
    matches = [line for line in text.splitlines() if line.strip().startswith(prefix)]
    if len(matches) != 1:
        fail(f'{path.relative_to(ROOT)}: line prefix {prefix!r} found {len(matches)} times, expected 1')
    return matches[0].strip()


def extract_between(text, start_marker, end_marker, path):
    count = text.count(start_marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {start_marker!r} found {count} times, expected 1')
    start = text.index(start_marker)
    end = text.find(end_marker, start + len(start_marker))
    if end < 0:
        fail(f'{path.relative_to(ROOT)}: end marker {end_marker!r} not found after {start_marker!r}')
    return text[start:end + len(end_marker)]


def extract_block(text, marker, path):
    count = text.count(marker)
    if count != 1:
        fail(f'{path.relative_to(ROOT)}: marker {marker!r} found {count} times, expected 1')
    start = text.index(marker)
    opening = text.find('{', start + len(marker))
    if opening < 0:
        fail(f'{path.relative_to(ROOT)}: no opening brace for {marker!r}')
    depth = 0
    in_string = False
    in_line_comment = False
    block_comment_depth = 0
    index = opening
    length = len(text)
    while index < length:
        ch = text[index]
        nxt = text[index + 1] if index + 1 < length else ''
        if in_line_comment:
            if ch == '\n':
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == '/' and nxt == '*':
                block_comment_depth += 1
                index += 2
                continue
            if ch == '*' and nxt == '/':
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string:
            if ch == '\\':
                index += 2
                continue
            if ch == '"':
                in_string = False
            index += 1
            continue
        if ch == '/' and nxt == '/':
            in_line_comment = True
            index += 2
            continue
        if ch == '/' and nxt == '*':
            block_comment_depth = 1
            index += 2
            continue
        if ch == '"':
            in_string = True
            index += 1
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    fail(f'{path.relative_to(ROOT)}: no closing brace for {marker!r}')


def require(snippet, tokens, label, path):
    for token in tokens:
        if token not in snippet:
            fail(f'{path.relative_to(ROOT)}: {label} is missing {token!r}')


def check_sources():
    runner = source(RUNNER)
    media = source(RUNNER_MEDIA)
    control = source(APP_CONTROL)
    local_control = source(LOCAL_CONTROL)

    require(
        control,
        ['case .agentModels:', 'if response.capabilities == nil { response.capabilities = .current }'],
        'AppControlService.handle(.agentModels)',
        APP_CONTROL,
    )

    # Protocol v1.2: capabilities advertise media, older payloads default both off, models and runs carry optional fields.
    current_caps = extract_between(local_control, 'static let current = ControlAgentCapabilities(', 'videos: true', LOCAL_CONTROL)
    require(
        current_caps,
        ['systemPrompt: true', 'strictSession: true', 'addDir: true', 'allowShell: true', 'images: true', 'videos: true'],
        'ControlAgentCapabilities.current',
        LOCAL_CONTROL,
    )
    caps_decoder = extract_block(local_control, 'init(from decoder: any Decoder) throws', LOCAL_CONTROL)
    require(
        caps_decoder,
        [
            'systemPrompt = try container.decode(Bool.self, forKey: .systemPrompt)',
            'images = try container.decodeIfPresent(Bool.self, forKey: .images) ?? false',
            'videos = try container.decodeIfPresent(Bool.self, forKey: .videos) ?? false',
        ],
        'ControlAgentCapabilities.init(from:) v1.1 defaults',
        LOCAL_CONTROL,
    )
    require(
        local_control,
        [
            'var images: Bool',
            'var videos: Bool',
            'var provider: String? = nil',
            'var supportsImages: Bool? = nil',
            'var supportsVideo: Bool? = nil',
            'var images: [String]? = nil',
            'var videos: [String]? = nil',
            'case unsupportedVideoModality = "unsupported_video_modality"',
            'static let maxAgentImages = 8',
            'static let maxAgentVideos = 4',
            'static let maxAgentImageBytes = 26_214_400',
            'static let maxAgentVideoBytes = 104_857_600',
            'static let maxDraftVideoAttachmentBytes = 52_428_800',
        ],
        'LocalControl v1.2 multimodal protocol',
        LOCAL_CONTROL,
    )
    require(
        media,
        [
            'case nativeProtocol',
            'case localReadFile',
            'case unsupported',
            'option.supportsVision ?? provider.supportsImages',
            'GeminiNativeTransport.supportsNativeVideo(',
            'contentType.conforms(to: .image)',
            'contentType.conforms(to: .movie)',
            'LocalControl.maxAgentImageBytes',
            'LocalControl.maxAgentVideoBytes',
            'LocalControl.maxAgentImages',
            'LocalControl.maxAgentVideos',
        ],
        'EphemeralAgentRunner+Media.swift',
        RUNNER_MEDIA,
    )

    models_fn = extract_block(runner, 'func models() async -> ControlAgentModels', RUNNER)
    require(models_fn, ['capabilities: .current'], 'EphemeralAgentRunner.models()', RUNNER)
    require(
        models_fn,
        [
            'provider: item.provider.rawValue,',
            'supportsImages: Self.supportsImages(provider: item.provider, option: item.option)',
            'supportsVideo: Self.supportsVideo(provider: item.provider, option: item.option, byokEndpoints: byokEndpoints)',
        ],
        'EphemeralAgentRunner.models() multimodal fields',
        RUNNER,
    )

    run_fn = extract_block(runner, 'func run(_ request: ControlAgentRun, emit: @escaping @MainActor (ControlAgentEvent) -> Void) async', RUNNER)
    require(
        run_fn,
        [
            'existing.systemPrompt == normalizedSystemPrompt',
            'existing.addDirs == addDirs',
            'existing.allowShell == allowShell',
            'if reusedEntry == nil, requestedSession != nil, request.strictSession == true',
            'emit(.error(.sessionExpired, "Session expired or configuration changed"))',
            'emit(.session(existing.id, resumed: true))',
            'guard let started = await startEntry(',
            'emit(.session(entry.id, resumed: false))',
            'allowRecovery: true',
            'if case .needsPolicyRecovery(let declinedTitles) = firstResult.outcome',
            'allowRecovery: false',
            'emit(.error(.policyDenied, Self.policyDeniedMessage(titles: declinedTitles)))',
        ],
        'EphemeralAgentRunner.run()',
        RUNNER,
    )
    if run_fn.index('guard let started = await startEntry(') > run_fn.index('emit(.session(entry.id, resumed: false))'):
        fail('EphemeralAgentRunner.run() must emit .session(..., resumed: false) ONLY AFTER startEntry succeeds')

    # Media in run(): validated up front, refused explicitly, parent dirs merged into the launch dirs, and
    # session reuse only when the reused session already may read every video parent.
    require(
        run_fn,
        [
            'switch Self.validateImageAttachments(request.images) {',
            'switch Self.validateVideoAttachments(request.videos) {',
            'if !validatedImages.isEmpty && !Self.supportsImages(provider: provider, option: option) {',
            'emit(.error(.bad_request, "The selected model does not support image input."))',
            'if videoDeliveryMode == .unsupported {',
            'emit(.error(.unsupportedVideoModality, "The selected model does not support video input."))',
            'Self.videoParentDirectories(for: validatedVideos)',
            'Self.canonicalizeDirectories(addDirs + videoParentDirs, cwdPath: cwdURL.path)',
            'launchAddDirs = dirs',
            'launchAddDirs = addDirs',
            'videoParentDirs.allSatisfy({ $0 == cwdCanonical || existing.effectiveAddDirs.contains($0) })',
            'launchAddDirs: launchAddDirs,',
            'switch resolveRequestedModel(',
            'videoDeliveryMode == .localReadFile && !validatedVideos.isEmpty',
            'Self.appendLocalVideoContext(basePrompt, videos: validatedVideos)',
            'videoDeliveryMode == .nativeProtocol ? validatedVideos : []',
            'images: validatedImages,',
            'videos: nativeVideos,',
        ],
        'EphemeralAgentRunner.run() media handling',
        RUNNER,
    )
    if run_fn.index('Self.validateVideoAttachments(request.videos)') > run_fn.index('switch resolveRequestedModel('):
        fail('EphemeralAgentRunner.run() must validate media before resolving the model')
    if run_fn.index('emit(.error(.unsupportedVideoModality,') > run_fn.index('guard let started = await startEntry('):
        fail('EphemeralAgentRunner.run() must refuse unsupported video before starting a session')
    if run_fn.index('Self.canonicalizeDirectories(addDirs + videoParentDirs, cwdPath: cwdURL.path)') > run_fn.index('guard let started = await startEntry('):
        fail('EphemeralAgentRunner.run() must merge video parent directories into launchAddDirs before startEntry')
    if 'images: []' in run_fn:
        fail('EphemeralAgentRunner.run() must forward validated images rather than hardcode images: []')

    execute_fn = extract_block(runner, 'private func executeTurn(', RUNNER)
    if 'images: []' in execute_fn:
        fail('EphemeralAgentRunner.executeTurn() must forward validated images, not hardcode images: []')
    require(
        execute_fn,
        ['images: [Attachment] = [],', 'videos: [Attachment] = [],', 'images: images,', 'videos: videos'],
        'EphemeralAgentRunner.executeTurn() forwards images and videos',
        RUNNER,
    )
    start_entry_fn = extract_block(runner, 'private func startEntry(', RUNNER)
    require(
        start_entry_fn,
        ['addDirs: launchAddDirs,', 'effectiveAddDirs: Set(launchAddDirs)'],
        'EphemeralAgentRunner.startEntry() launch directories',
        RUNNER,
    )

    turn_state = extract_block(runner, 'private final class TurnState', RUNNER)
    require(
        turn_state,
        [
            'case .toolOutput(let id, let text):',
            'declinedApprovals.append(',
            'emitEvent(.toolEnd(id: id, ok: ok, status: wireStatus, summary: summary))',
            'outcome = .needsPolicyRecovery(declinedTitles: allDeclinedTitles)',
            'finish(with: .error(.policyDenied,',
            'finish(with: .error(.interrupted,',
            'finish(with: .done(stopReason: "end_turn"))',
        ],
        'EphemeralAgentRunner.TurnState',
        RUNNER,
    )

    sanitize_fn = extract_block(
        runner,
        'private func sanitizeText(_ raw: String, maxLength: Int, fallback: String) -> String',
        RUNNER,
    )
    if 'NSRegularExpression' in sanitize_fn:
        fail('EphemeralAgentRunner.sanitizeText() must not compile NSRegularExpression per call')
    require(sanitize_fn, ['Self.secretRegexes'], 'EphemeralAgentRunner.sanitizeText()', RUNNER)

    finish_entry_fn = extract_block(runner, 'private func finishEntry(_ entry: Entry)', RUNNER)
    if 'evictIdleEntries(' in finish_entry_fn:
        fail('EphemeralAgentRunner.finishEntry() must retain sessions for their 30-minute idleTTL unless memory pressure occurs')

    evict_fn = extract_block(runner, 'private func evictIdleEntries(keeping maxIdle: Int)', RUNNER)
    require(
        evict_fn,
        ['!$0.isBusy', '$0.lastUsed < $1.lastUsed', 'entry.session.onEvent = nil', 'entry.session.stop()'],
        'EphemeralAgentRunner.evictIdleEntries()',
        RUNNER,
    )

    mem_fn = extract_block(runner, 'func handleMemoryPressure(critical: Bool)', RUNNER)
    require(
        mem_fn,
        ['evictIdleEntries(keeping: critical ? 0 : 2)'],
        'EphemeralAgentRunner.handleMemoryPressure()',
        RUNNER,
    )
    require(runner, ['forName: .memoryPressure'], 'EphemeralAgentRunner memoryPressure subscription', RUNNER)

    control_mem_fn = extract_block(control, 'func handleMemoryPressure(critical: Bool)', APP_CONTROL)
    require(
        control_mem_fn,
        ['agentRunner.handleMemoryPressure(critical: critical)'],
        'AppControlService.handleMemoryPressure()',
        APP_CONTROL,
    )

    app_model = source(APP_MODEL)
    app_mem_fn = extract_block(app_model, 'private func handleMemoryPressure(critical: Bool)', APP_MODEL)
    require(
        app_mem_fn,
        ['localControl.handleMemoryPressure(critical: critical)'],
        'AppModel.handleMemoryPressure()',
        APP_MODEL,
    )

    sync_shutdown_fn = extract_block(runner, 'func shutdownSynchronously()', RUNNER)
    require(
        sync_shutdown_fn,
        ['session.onEvent = nil', 'session.stop()'],
        'EphemeralAgentRunner.shutdownSynchronously()',
        RUNNER,
    )
    if 'Task {' in sync_shutdown_fn:
        fail('EphemeralAgentRunner.shutdownSynchronously() must stop sessions synchronously without spawning a Task')

    suspend_fn = extract_block(control, 'func suspendForShutdown()', APP_CONTROL)
    require(
        suspend_fn,
        ['agentRunner.shutdownSynchronously()'],
        'AppControlService.suspendForShutdown()',
        APP_CONTROL,
    )

    return {
        '__PROVIDER_SUPPORTS_IMAGES_LINE__': extract_line(
            source(PROVIDER), 'var supportsImages: Bool { self != .dsh && self != .zcode }', PROVIDER
        ),
        '__STRING_TRIMMED_LINE__': extract_line(
            source(TEXT), 'var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }', TEXT
        ),
        '__WIRE_NORMALIZED_BASE_URL_FN__': extract_block(
            source(WIRE_TRANSPORT), 'static func normalizedBaseURL(_ raw: String) -> String', WIRE_TRANSPORT
        ),
        '__GEMINI_ENDPOINT_FN__': extract_block(
            source(GEMINI_TRANSPORT), 'nonisolated static func isGoogleGeminiEndpoint(', GEMINI_TRANSPORT
        ),
        '__GEMINI_MODEL_FN__': extract_block(
            source(GEMINI_TRANSPORT), 'nonisolated static func isMultimodalGeminiModel(', GEMINI_TRANSPORT
        ),
        '__GEMINI_NATIVE_VIDEO_FN__': extract_block(
            source(GEMINI_TRANSPORT), 'nonisolated static func supportsNativeVideo(', GEMINI_TRANSPORT
        ),
        '__MEDIA_EXTENSION__': extract_block(media, 'extension EphemeralAgentRunner', RUNNER_MEDIA),
        '__MIME_TYPE_ENUM__': extract_block(source(STORAGE), 'enum MimeType', STORAGE),
        '__HEADLESS_POLICY_LINE__': extract_line(runner, 'private static let headlessNoShellPolicy =', RUNNER),
        '__POLICY_TOOL_SUMMARY_LINE__': extract_line(runner, 'private static let policyDeniedToolSummary =', RUNNER),
        '__SECRET_REGEXES_DECL__': extract_between(
            runner,
            'private static let secretRegexes: [NSRegularExpression] = [',
            '].compactMap { try? NSRegularExpression(pattern: $0) }',
            RUNNER,
        ),
        '__CANONICALIZE_FN__': extract_block(runner, CANONICALIZE_MARKER, RUNNER),
        '__EFFECTIVE_PROMPT_FN__': extract_block(runner, EFFECTIVE_PROMPT_MARKER, RUNNER),
        '__NATIVE_PROMPT_FN__': extract_block(runner, NATIVE_PROMPT_MARKER, RUNNER),
        '__INITIAL_PROMPT_FN__': extract_block(runner, INITIAL_PROMPT_MARKER, RUNNER),
        '__WIRE_STATUS_FN__': extract_block(runner, WIRE_STATUS_MARKER, RUNNER),
        '__RECOVERY_PROMPT_FN__': extract_block(runner, RECOVERY_PROMPT_MARKER, RUNNER),
        '__POLICY_MSG_FN__': extract_block(runner, POLICY_MSG_MARKER, RUNNER),
        '__RESOLVE_APPROVAL_FN__': extract_block(runner, RESOLVE_APPROVAL_MARKER, RUNNER),
        '__APPROVAL_OPTION_FN__': extract_block(runner, APPROVAL_OPTION_MARKER, RUNNER),
    }


def check_behaviour(replacements):
    swift_source = SWIFT_TEMPLATE
    for placeholder, snippet in replacements.items():
        if placeholder not in swift_source:
            fail(f'SWIFT_TEMPLATE is missing {placeholder} placeholder')
        swift_source = swift_source.replace(placeholder, snippet)
    with tempfile.TemporaryDirectory(prefix='tivano-ephemeral-agent-') as temp:
        directory = Path(temp)
        swift, binary = directory / 'Checks.swift', directory / 'checks'
        swift.write_text(swift_source, encoding='utf-8')
        build = subprocess.run(
            [
                'xcrun', 'swiftc',
                '-swift-version', '6',
                '-strict-concurrency=complete',
                '-parse-as-library',
                str(LOCAL_CONTROL),
                str(PATH_IDENTITY),
                str(CODING),
                str(BYOK_CONFIG),
                str(swift),
                '-o', str(binary),
            ],
            capture_output=True,
            text=True,
        )
        if build.returncode != 0:
            fail(f'ephemeral agent checks do not compile:\n{build.stderr.strip()}')
        run = subprocess.run([str(binary)], capture_output=True, text=True)
        if run.returncode != 0:
            fail(f'ephemeral agent checks failed:\n{(run.stderr or run.stdout).strip()}')
        print(run.stdout.strip())


def main():
    replacements = check_sources()
    check_behaviour(replacements)


if __name__ == '__main__':
    main()
