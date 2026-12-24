#!/usr/bin/env python3
"""Exercise single-profile credentials, external account changes and catalog seeds offline."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

SHIMS = r'''
import Foundation
enum AppText { static func localized(_ text: String) -> String { text } }
enum CaptureRun { static var isEnabled = false }
enum LoginEnvironment {
    static var homeDirectory = CommandLine.arguments[1]
    static var current: [String: String] = ["USER": "fixture", "HOME": CommandLine.arguments[1]]
    static func load() async {}
}
enum ProviderKind: String, Sendable { case claude, codex, other }
@MainActor final class ProviderRegistry {
    var catalogs: [ProviderKind: [ModelOption]] = [:]
    var catalogFetchedAt: [ProviderKind: Date] = [:]
}
extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
struct ShellResult {
    var status: Int32
    var stdout = Data()
    var timedOut = false
    var output: String { String(decoding: stdout, as: UTF8.self) }
}
@MainActor enum Shell {
    static var securityFindResult = ShellResult(status: 44)
    static var securityArguments: [[String]] = []
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    timeout: TimeInterval) async throws -> ShellResult {
        precondition(executable.path == "/usr/bin/security" && arguments.first == "find-generic-password")
        securityArguments.append(arguments)
        return securityFindResult
    }
}
func check(_ condition: Bool, _ label: String) { precondition(condition, label) }
func rejects(_ label: String, _ action: () throws -> Void) {
    do { try action(); fatalError("Expected rejection: " + label) } catch {}
}
@MainActor func rejectsAsync(_ label: String, _ action: () async throws -> Void) async {
    do { try await action(); fatalError("Expected rejection: " + label) } catch {}
}
'''

CHECKS = r'''
@main struct Checks {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let home = LoginEnvironment.homeDirectory
        let profile = home + "/custom"
        for path in [profile, home + "/.claude", home + "/.codex"] {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let payload = Data(#"{"claudeAiOauth":{"accessToken":"fixture-only","refreshToken":"fixture-refresh","expiresAt":1,"scopes":["user:inference"]},"trustedDeviceToken":"fixture-device"}"#.utf8)
        check(try ClaudeAccountCredentials.validated(payload) == payload, "native fields preserved, expired token remains refreshable")
        for bad in [#"{"claudeAiOauth":{"accessToken":""}}"#, #"{"claudeAiOauth":{"accessToken":"x","expiresAt":true}}"#, #"{"claudeAiOauth":{"accessToken":"x","refreshToken":4}}"#, "sk-ant-fixture"] {
            rejects("invalid credential") { _ = try ClaudeAccountCredentials.validated(Data(bad.utf8)) }
        }

        let plain = LoginEnvironment.current
        Shell.securityFindResult = ShellResult(status: 0, stdout: payload)
        check(try await ClaudeAccountCredentials.readUnattended(environment: plain) == payload, "default account reads security output")
        check(Shell.securityArguments.last == ["find-generic-password", "-s", "Claude Code-credentials", "-a", "fixture", "-w"], "default security arguments")
        Shell.securityFindResult = ShellResult(status: 0, stdout: Data(payload.map { String(format: "%02x", $0) }.joined().utf8))
        check(try await ClaudeAccountCredentials.readUnattended(environment: plain) == payload, "hex output decoded")

        Shell.securityFindResult = ShellResult(status: 44)
        check(try await ClaudeAccountCredentials.readUnattended(environment: plain) == nil, "missing file")
        let file = URL(fileURLWithPath: home + "/.claude/.credentials.json")
        try payload.write(to: file)
        check(try await ClaudeAccountCredentials.readUnattended(environment: plain) == payload, "44 selects file")
        Shell.securityFindResult = ShellResult(status: 51)
        await rejectsAsync("denied Keychain never selects file") {
            _ = try await ClaudeAccountCredentials.readUnattended(environment: plain)
        }
        for status: Int32 in [0, 44] {
            Shell.securityFindResult = ShellResult(status: status, timedOut: true)
            await rejectsAsync("timeout never selects file") {
                _ = try await ClaudeAccountCredentials.readUnattended(environment: plain)
            }
        }
        Shell.securityFindResult = ShellResult(status: 44)
        var custom = plain
        custom["CLAUDE_CONFIG_DIR"] = profile
        let customFile = URL(fileURLWithPath: profile + "/.credentials.json")
        let alternate = Data(#"{"claudeAiOauth":{"accessToken":"alternate"}}"#.utf8)
        try alternate.write(to: customFile)
        check(try await ClaudeAccountCredentials.readUnattended(environment: custom) == alternate, "custom config")
        let service = Shell.securityArguments.last![2]
        check(service.hasPrefix("Claude Code-credentials-"), "custom service")
        var secure = custom
        secure["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = ""
        check(try await ClaudeAccountCredentials.readUnattended(environment: secure) == payload, "empty selector wins")
        check(Shell.securityArguments.last?[2] == "Claude Code-credentials", "default service")
        secure["CLAUDE_CONFIG_DIR"] = home + "/.claude"
        secure["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = profile
        check(try await ClaudeAccountCredentials.readUnattended(environment: secure) == alternate, "secure selector wins")
        check(Shell.securityArguments.last?[2] == service, "secure selector determines service")
        try fm.removeItem(at: customFile)
        try fm.createSymbolicLink(at: customFile, withDestinationURL: file)
        await rejectsAsync("symlink credential file") {
            _ = try await ClaudeAccountCredentials.readUnattended(environment: custom)
        }
        var linked = plain
        linked["CLAUDE_CONFIG_DIR"] = home + "/link"
        try fm.createSymbolicLink(atPath: home + "/link", withDestinationPath: home + "/.claude")
        await rejectsAsync("symlink directory") {
            _ = try await ClaudeAccountCredentials.readUnattended(environment: linked)
        }

        typealias Fingerprint = ExternalAccountFingerprint
        let auth = URL(fileURLWithPath: home + "/.codex/auth.json")
        let missing = Fingerprint.currentSync(for: .codex, environment: plain)
        check(missing == "none", "missing Codex auth")
        func jwt(accountID: String, userID: String, email: String, plan: String) throws -> String {
            let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64EncodedString()
            let claims: [String: Any] = [
                "email": email,
                "https://api.openai.com/auth": [
                    "chatgpt_account_id": accountID,
                    "chatgpt_user_id": userID,
                    "chatgpt_plan_type": plan,
                ],
            ]
            let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "\(header).\(payload).sig"
        }
        func oauth(_ id: String, token: String) throws -> String? {
            let idToken = try jwt(accountID: "acct-" + id, userID: "user-" + id, email: id.uppercased() + "@example.test", plan: "team")
            let tokens: [String: Any] = ["account_id": "acct-" + id, "id_token": idToken,
                                         "access_token": "access-" + token, "refresh_token": "refresh-" + token]
            try JSONSerialization.data(withJSONObject: ["auth_mode": "chatgpt", "tokens": tokens] as [String: Any]).write(to: auth, options: .atomic)
            return Fingerprint.currentSync(for: .codex, environment: plain)
        }
        let first = try oauth("one", token: "initial")
        check(first != nil && first != missing, "OAuth identity detected")
        check(try oauth("one", token: "updated") == first, "refresh preserves identity")
        let second = try oauth("two", token: "updated")
        check(second != nil && second != missing && second != first, "OAuth switch")
        func apiKey(_ key: String) throws -> String {
            try JSONSerialization.data(withJSONObject: ["auth_mode": "apikey", "OPENAI_API_KEY": key]).write(to: auth, options: .atomic)
            guard let value = Fingerprint.currentSync(for: .codex, environment: plain) else { fatalError("missing key fingerprint") }
            check(value != missing && !value.contains(key), "API key stays private")
            return value
        }
        check(try apiKey("sk-fixture-one") != apiKey("sk-fixture-two"), "API key switch")

        func claude(_ id: String, directory: String) throws {
            let account = ["accountUuid": id, "emailAddress": id + "@example.test", "organizationUuid": "org-" + id]
            try JSONSerialization.data(withJSONObject: ["oauthAccount": account])
                .write(to: URL(fileURLWithPath: directory + "/.claude.json"), options: .atomic)
        }
        try claude("one", directory: home)
        let initial = await Fingerprint.current(for: .claude, environment: plain)
        try claude("two", directory: home)
        let switched = Fingerprint.currentSync(for: .claude, environment: plain)
        check(initial != nil && switched != nil && initial != switched, "Claude switch")
        try claude("one", directory: profile)
        let customFirst = Fingerprint.currentSync(for: .claude, environment: custom)
        try claude("two", directory: profile)
        let customSecond = Fingerprint.currentSync(for: .claude, environment: custom)
        check(customFirst != nil && customSecond != nil && customFirst != initial && customFirst != customSecond, "custom Claude identity")

        let calls = Shell.securityArguments.count
        CaptureRun.isEnabled = true
        await rejectsAsync("captures cannot read credentials") {
            _ = try await ClaudeAccountCredentials.readUnattended(environment: plain)
        }
        for provider in [ProviderKind.claude, .codex] {
            check(await Fingerprint.current(for: provider, environment: plain) == nil, "capture skips fingerprint")
            check(Fingerprint.currentSync(for: provider, environment: plain) == nil, "capture skips synchronous fingerprint")
        }
        check(Shell.securityArguments.count == calls, "capture skips security tool")

        // The production seed, stale-seed rule and reload predicate, sliced from ProviderRegistry.swift.
        let seedIDs = ProviderRegistry.claudeSeed.map(\.id)
        check(seedIDs.contains("claude-fable-5-2[1m]") && seedIDs.contains("claude-fable-5-1[1m]"), "Claude seed offers Fable 5.2 and keeps the 5.1 id")
        let previousSeed = ["default", "opus", "claude-fable-5-1[1m]", "sonnet", "haiku"].map { ModelOption(id: $0, name: $0) }
        check(ProviderRegistry.isStaleClaudeSeed(previousSeed) && ProviderRegistry.isStaleClaudeSeed([]), "a cached previous seed is re-seeded")
        check(!ProviderRegistry.isStaleClaudeSeed(previousSeed + [ModelOption(id: "opus[1m]", name: "Opus 1M")]), "a live Claude list is kept")
        let catalogRegistry = ProviderRegistry()
        check(!catalogRegistry.catalogReloaded(.claude, since: nil), "an empty Claude list is not reloaded")
        catalogRegistry.catalogs[.claude] = ProviderRegistry.claudeSeed
        check(catalogRegistry.catalogFetchedAt[.claude] == nil && catalogRegistry.catalogReloaded(.claude, since: nil), "a seeded Claude list counts as reloaded without a fetch date")
        catalogRegistry.catalogs[.codex] = [ModelOption(id: "fixture", name: "Fixture")]
        check(!catalogRegistry.catalogReloaded(.codex, since: nil), "another provider needs a new fetch date")
        let stamp = Date()
        catalogRegistry.catalogFetchedAt[.codex] = stamp
        check(catalogRegistry.catalogReloaded(.codex, since: nil) && !catalogRegistry.catalogReloaded(.codex, since: stamp), "another provider reloads only when its fetch date changed")
        catalogRegistry.catalogs[.codex] = []
        check(!catalogRegistry.catalogReloaded(.codex, since: nil), "an empty list is never reloaded")
        print("PASS: single-account Claude reads, external account changes and catalog seeds")
    }
}
'''


def main():
    if sys.flags.optimize:
        raise SystemExit("run without -O or PYTHONOPTIMIZE; fixture assertions must remain enabled")
    credential = (ROOT / "Tivano/Services/Providers/ClaudeAccountCredentials.swift").read_text()
    for forbidden in ("import Security", "isManaged", "func remove("):
        if forbidden in credential:
            raise SystemExit(f"ClaudeAccountCredentials.swift must not contain {forbidden}")
    if re.search(r"\b(?:SecItem|SecKeychain|SecAccess)\w*\b", credential):
        raise SystemExit("ClaudeAccountCredentials.swift must not reference Security Keychain APIs")
    for removed in ("ClaudeSwapImport.swift", "ProviderAccounts.swift", "ProviderAccountStore.swift",
                    "ProviderAccountsSection.swift"):
        if any((ROOT / "Tivano").rglob(removed)):
            raise SystemExit(f"{removed} must remain removed")
    providers = ROOT / "Tivano/Services/Providers"
    registry = (providers / "ProviderRegistry.swift").read_text()
    fingerprint = (providers / "ExternalAccountFingerprint.swift").read_text()
    # Guard capture-mode sign-in isolation and post-read external-switch revalidation.
    sign_in_slice = registry[registry.index("    func signIn(_ provider: ProviderKind) async -> String? {"):registry.index("    func refreshEverything() async {")]
    if "guard !CaptureRun.isEnabled else" not in sign_in_slice:
        raise SystemExit("ProviderRegistry.signIn must reject CaptureRun before launching CLI sign-in")
    limits_slice = registry[registry.index("    func refreshPlanLimits(_ provider: ProviderKind,"):registry.index("    private func refreshZaiPlanLimits(force: Bool) {")]
    read_pos = limits_slice.index("PlanLimitsReader.read(")
    finish_pos = limits_slice.index("finishPlanLimits(provider, generation: generation, limits: limits)")
    if "syncExternalAccount(for: provider" not in limits_slice[read_pos:finish_pos]:
        raise SystemExit("ProviderRegistry.refreshPlanLimits must re-check syncExternalAccount before finishPlanLimits")
    # Catalog rules are sliced the same way, and a marker that stops matching fails loudly. The real
    # registry needs most of the provider layer, so only these members run against the shim's storage.
    def piece(text, start, end, name):
        if text.count(start) != 1 or text.count(end) != 1:
            raise SystemExit(f"{name} markers changed; update scripts/claude_accounts_checks.py")
        first = text.index(start)
        last = text.index(end)
        if last <= first:
            raise SystemExit(f"{name} markers are out of order; update scripts/claude_accounts_checks.py")
        return text[first:last]
    seed = piece(registry, "    private static let claudeEfforts", "\n\n    /// The seed with a live Claude list laid over it", "Claude seed")
    stale = piece(registry, "    private static func isStaleClaudeSeed(", "\n\n    // Seeds come from the same tables", "stale Claude seed rule")
    reload = piece(registry, "    func models(for provider: ProviderKind) -> [ModelOption] {", "\n    func sortedModels(", "catalog reload rule")
    for required in ("claude-fable-5-2[1m]", "claude-fable-5-1[1m]"):
        if required not in seed:
            raise SystemExit(f"Claude seed no longer names {required}; update scripts/claude_accounts_checks.py")
    if "func catalogReloaded(" not in reload:
        raise SystemExit("catalogReloaded moved out of the extracted slice; update scripts/claude_accounts_checks.py")
    catalog = "\nextension ProviderRegistry {\n" + "\n\n".join(
        part.replace("private static", "static") for part in (seed, stale)) + "\n\n" + reload + "\n}\n"
    models = (ROOT / "Tivano/Core/Models/Provider.swift").read_text()
    option = piece(models, "struct ModelOption: Codable", "\nextension Array where Element == ModelOption {", "ModelOption")
    variant = piece(models, "struct ModelVariant: Codable", "\nstruct SlashCommand: Hashable", "ModelVariant")
    json_value = (ROOT / "Tivano/Core/Support/JSONValue.swift").read_text()
    source = "\n".join((option, variant, catalog, credential, json_value, fingerprint))
    if re.search(r"\b(?:SecItem|SecKeychain|SecAccess)\w*\b|import Security", source):
        raise SystemExit("Refusing to compile a harness with real Keychain access")
    source = SHIMS + source + "\n" + CHECKS
    with tempfile.TemporaryDirectory(prefix="tivano-claude-checks-") as temp:
        directory = Path(temp).resolve()
        swift = directory / "Checks.swift"
        swift.write_text(source)
        binary = directory / "checks"
        # Match the app target's approachable concurrency: nonisolated async runs on its caller.
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                        "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                        str(swift), "-o", str(binary)], check=True)
        subprocess.run([str(binary), str(directory)], check=True,
                       env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(directory)})


if __name__ == "__main__":
    main()
