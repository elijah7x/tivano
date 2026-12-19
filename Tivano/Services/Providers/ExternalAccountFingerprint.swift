import Foundation
import CryptoKit
import Darwin
import Synchronization

/// Observes CLI metadata only. A missing profile is distinguishable from an unreadable one.
enum ExternalAccountFingerprint {
    private nonisolated struct Stamp: Equatable, Sendable {
        let path: String
        let size: off_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let inode: ino_t
    }

    private nonisolated static let cache = Mutex<[ProviderKind: (stamp: Stamp, fingerprint: String?)]>([:])

    @concurrent
    nonisolated static func current(for provider: ProviderKind, environment: [String: String]) async -> String? {
        currentSync(for: provider, environment: environment)
    }

    nonisolated static func currentSync(for provider: ProviderKind, environment: [String: String]) -> String? {
        guard !CaptureRun.isEnabled, provider == .codex || provider == .claude else { return nil }
        let home = environment["HOME"] ?? LoginEnvironment.homeDirectory
        let configured = environment[provider == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"] ?? ""
        let directory = configured.isEmpty
            ? (provider == .codex ? (home as NSString).appendingPathComponent(".codex") : home)
            : (configured as NSString).expandingTildeInPath
        let path = (directory as NSString).appendingPathComponent(provider == .codex ? "auth.json" : ".claude.json")
        let prefix = provider == .claude && !configured.isEmpty ? "dir:\(directory)|" : ""
        var info = stat()
        guard stat(path, &info) == 0 else {
            return errno == ENOENT ? prefix + "none" : nil
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let stamp = Stamp(path: path, size: info.st_size, mtimeSeconds: info.st_mtimespec.tv_sec,
                          mtimeNanoseconds: info.st_mtimespec.tv_nsec, inode: info.st_ino)
        if let entry = cache.withLock({ $0[provider] }), entry.stamp == stamp {
            return entry.fingerprint.map { prefix + $0 }
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let fingerprint = provider == .codex ? codexFingerprint(from: data) : claudeFingerprint(from: data)
        cache.withLock { $0[provider] = (stamp, fingerprint) }
        return fingerprint.map { prefix + $0 }
    }

    nonisolated static func codexFingerprint(from data: Data) -> String? {
        guard let root = JSONValue.parse(data) else { return nil }
        let tokens = root["tokens"]
        let account = tokens?["account_id"]?.string ?? ""
        if let token = tokens?["id_token"]?.string {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 2 {
                var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while !payload.count.isMultiple(of: 4) { payload += "=" }
                if let decoded = Data(base64Encoded: payload), let claims = JSONValue.parse(decoded), claims.object != nil {
                    let auth = claims["https://api.openai.com/auth"]
                    let accountID = account.isEmpty ? (auth?["chatgpt_account_id"]?.string ?? "") : account
                    let userID = auth?["chatgpt_user_id"]?.string ?? auth?["user_id"]?.string ?? ""
                    let email = claims["email"]?.string?.lowercased() ?? ""
                    let plan = auth?["chatgpt_plan_type"]?.string ?? ""
                    return "oauth:\(accountID)|\(userID)|\(email)|\(plan)"
                }
            }
        }
        if !account.isEmpty { return "oauth:\(account)|||" }
        let key = root["OPENAI_API_KEY"]?.string ?? ""
        guard root["auth_mode"]?.string == "apikey" || !key.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8))
        return "apikey:" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func claudeFingerprint(from data: Data) -> String? {
        guard let root = JSONValue.parse(data), root.object != nil else { return nil }
        let oauth = root["oauthAccount"]
        let account = oauth?["accountUuid"]?.string ?? ""
        let organization = oauth?["organizationUuid"]?.string ?? ""
        let email = oauth?["emailAddress"]?.string?.lowercased() ?? ""
        guard !account.isEmpty || !organization.isEmpty || !email.isEmpty else { return "none" }
        return "oauth:\(account)|\(organization)|\(email)"
    }
}
