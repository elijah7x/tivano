import Foundation

enum CodeHostID: String, CaseIterable, Identifiable, Hashable, Sendable {
    case github
    case cursorOrigin
    case gitlab
    case gitea

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .github: "GitHub"
        case .cursorOrigin: "Cursor Origin"
        case .gitlab: "GitLab"
        case .gitea: "Gitea / Forgejo"
        }
    }

    var cliTool: String {
        switch self {
        case .github: "gh"
        case .cursorOrigin: "origin"
        case .gitlab: "glab"
        case .gitea: "tea"
        }
    }

    var cliDisplayName: String {
        switch self {
        case .github: "GitHub CLI"
        case .cursorOrigin: "Origin CLI"
        case .gitlab: "GitLab CLI"
        case .gitea: "Gitea CLI"
        }
    }

    var iconAssetName: String {
        switch self {
        case .github: "mcp-github"
        case .cursorOrigin: "codehost-origin"
        case .gitlab: "mcp-gitlab"
        case .gitea: "codehost-gitea"
        }
    }

    var defaultHost: String {
        switch self {
        case .github: "github.com"
        case .cursorOrigin: "origin.cursor.com"
        case .gitlab: "gitlab.com"
        case .gitea: "gitea.com"
        }
    }

    var defaultWebURL: URL {
        switch self {
        case .github: URL(string: "https://github.com")!
        case .cursorOrigin: URL(string: "https://cursor.com/codebase")!
        case .gitlab: URL(string: "https://gitlab.com")!
        case .gitea: URL(string: "https://gitea.com")!
        }
    }

    var installCommand: String {
        switch self {
        case .github: "brew install gh"
        case .cursorOrigin: "curl -fsSL https://cursor.com/install-origin | sh"
        case .gitlab: "brew install glab"
        case .gitea: "brew install tea"
        }
    }

    var installDocsURL: URL {
        switch self {
        case .github: URL(string: "https://cli.github.com")!
        case .cursorOrigin: URL(string: "https://cursor.com/docs/origin")!
        case .gitlab: URL(string: "https://gitlab.com/gitlab-org/cli")!
        case .gitea: URL(string: "https://gitea.com/gitea/tea")!
        }
    }

    var supportsCustomHost: Bool { self == .gitlab || self == .gitea }

    static func normalizedHost(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let lower = value.lowercased()
        if lower.hasPrefix("https://") {
            value.removeFirst("https://".count)
        } else if lower.hasPrefix("http://") {
            value.removeFirst("http://".count)
        }

        if let slash = value.firstIndex(of: "/") {
            value = String(value[..<slash])
        }
        if value.hasSuffix(".") {
            value.removeLast()
        }

        guard !value.isEmpty, !value.hasPrefix("-"), !value.hasPrefix(".") else { return nil }

        for scalar in value.unicodeScalars {
            let code = scalar.value
            let allowed = (code >= 0x30 && code <= 0x39) // 0-9
                || (code >= 0x41 && code <= 0x5A) // A-Z
                || (code >= 0x61 && code <= 0x7A) // a-z
                || code == 0x2E // .
                || code == 0x2D // -
                || code == 0x3A // :
            if !allowed { return nil }
        }

        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }

        let hostname = String(parts[0])
        guard !hostname.isEmpty,
              !hostname.hasPrefix("-"),
              !hostname.hasPrefix("."),
              !hostname.hasSuffix("."),
              !hostname.contains("..") else { return nil }

        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-") else { return nil }
        }
        // Single-label intranet hostnames (e.g. "gitserver", "localhost") must include at least one ASCII letter.
        if labels.count == 1 {
            guard hostname.unicodeScalars.contains(where: { ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A) }) else {
                return nil
            }
        }

        if parts.count == 2 {
            let port = parts[1]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }

        return value
    }

    /// Normalizes a custom host or HTTP/HTTPS URL, preserving an explicit `http://` or `https://`
    /// scheme and defaulting to `https://` when omitted. Rejects non-HTTP(S) schemes and invalid hosts.
    static func normalizedURL(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let scheme: String
        let remainder: String
        if lower.hasPrefix("http://") {
            scheme = "http"
            remainder = String(trimmed.dropFirst("http://".count))
        } else if lower.hasPrefix("https://") {
            scheme = "https"
            remainder = String(trimmed.dropFirst("https://".count))
        } else if trimmed.contains("://") {
            return nil
        } else {
            scheme = "https"
            remainder = trimmed
        }

        guard let host = normalizedHost(remainder) else { return nil }
        return "\(scheme)://\(host)"
    }

    /// Extracts the normalized lowercase host (without credentials or port) from a Git remote URL
    /// in SCP SSH (`git@host:owner/repo`), `ssh://`, `http://`, or `https://` form.
    static func remoteHost(from remote: String) -> String? {
        var normalized = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        if !normalized.contains("://"), let colon = normalized.firstIndex(of: ":") {
            normalized = "ssh://" + normalized[..<colon] + "/" + normalized[normalized.index(after: colon)...]
        }
        guard let url = URL(string: normalized), let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        return host
    }

    /// Resolves which forge owns `remote`, consulting configured self-hosted CLI hosts before
    /// falling back to well-known host names and Gitea.
    static func resolveForge(remote: String, configuredHosts: [String: MergeRequestLink.Forge]) -> MergeRequestLink.Forge {
        if CursorOriginRemote(remote: remote) != nil { return .cursorOrigin }
        if let host = remoteHost(from: remote) {
            if let configured = configuredHosts[host] { return configured }
            if host.contains("gitlab") { return .gitlab }
            if host.contains("github") { return .github }
            return .gitea
        }
        let lower = remote.lowercased()
        if lower.contains("gitlab") { return .gitlab }
        if lower.contains("github") { return .github }
        return .gitea
    }

    func loginCommand(host: String? = nil) -> String {
        switch self {
        case .github:
            return "gh auth login"
        case .cursorOrigin:
            return "origin auth login"
        case .gitlab:
            if let h = host.flatMap(Self.normalizedHost), h.lowercased() != defaultHost {
                return "glab auth login --hostname \(h)"
            }
            return "glab auth login"
        case .gitea:
            if let url = host.flatMap(Self.normalizedURL) {
                let lower = url.lowercased()
                if lower != "https://\(defaultHost)" {
                    return "tea login add --url \(url)"
                }
            }
            return "tea login add"
        }
    }

    func logoutCommandPreview(host: String? = nil) -> String {
        switch self {
        case .github:
            return "gh auth logout"
        case .cursorOrigin:
            return "origin auth logout"
        case .gitlab:
            if let h = host.flatMap(Self.normalizedHost), h.lowercased() != defaultHost {
                return "glab auth logout --hostname \(h)"
            }
            return "glab auth logout"
        case .gitea:
            return "tea logout"
        }
    }
}

struct CodeHostCLIAccount: Equatable, Sendable {
    var account: String?
    var host: String?
    var webURL: URL?
    var loginName: String?

    init(account: String? = nil, host: String? = nil, webURL: URL? = nil, loginName: String? = nil) {
        self.account = account
        self.host = host
        self.webURL = webURL
        self.loginName = loginName
    }
}

enum CodeHostCLIStatus: Equatable, Sendable {
    case checking
    case missing
    case signedOut
    case signedIn(CodeHostCLIAccount)
    case expired(account: String?, host: String?, message: String)
}

enum CodeHostCLIParser {
    static func parseOriginStatus(succeeded: Bool, output: String) -> CodeHostCLIStatus {
        let clean = TextCleanup.stripANSI(output)
        let account = firstCapture(in: clean, pattern: #"Account:[ \t]*(\S+)"#)

        if succeeded, clean.range(of: #"Token:\s+valid\b"#, options: .regularExpression) != nil {
            return .signedIn(
                CodeHostCLIAccount(
                    account: account,
                    host: CodeHostID.cursorOrigin.defaultHost,
                    webURL: CodeHostID.cursorOrigin.defaultWebURL,
                    loginName: nil
                )
            )
        }

        let expiredPattern = #"(?i)(expired|invalid|revoked|unauthorized|\b401\b)"#
        if matchesPattern(clean, pattern: expiredPattern) {
            let message = firstUsefulErrorLine(in: clean, pattern: expiredPattern)
            return .expired(
                account: account,
                host: CodeHostID.cursorOrigin.defaultHost,
                message: message
            )
        }

        return .signedOut
    }

    static func parseGitLabStatus(succeeded: Bool, output: String) -> CodeHostCLIStatus {
        let clean = TextCleanup.stripANSI(output)
        let rawLines = clean.split(whereSeparator: \.isNewline).map(String.init)
        guard !rawLines.isEmpty else { return .signedOut }

        struct Entry {
            var host: String?
            var account: String?
            var hasCleanLogin = false
            var loggedInFailed = false
            var expiredMessage: String?
        }

        let expiredPattern = #"(?i)(invalid|expired|revoked|unauthorized|\b401\b|failed to authenticate)"#
        let loginPattern = #"Logged in to (\S+) as (\S+)"#

        var entries: [Entry] = []
        var currentIndex: Int?

        func ensureEntry(host: String? = nil) -> Int {
            if let idx = currentIndex {
                if let host, entries[idx].host == nil {
                    entries[idx].host = host
                }
                return idx
            }
            entries.append(Entry(host: host))
            let idx = entries.count - 1
            currentIndex = idx
            return idx
        }

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let startsIndented = rawLine.first?.isWhitespace == true
            if !startsIndented,
               !trimmed.contains(where: \.isWhitespace),
               let headerHost = CodeHostID.normalizedHost(trimmed) {
                entries.append(Entry(host: headerHost))
                currentIndex = entries.count - 1
                continue
            }

            let isFailureLine = hasFailurePrefix(trimmed)
            let isSuccessLine = hasSuccessPrefix(trimmed)

            if let match = firstTwoCaptures(in: trimmed, pattern: loginPattern) {
                let parsedHost = CodeHostID.normalizedHost(match.0) ?? match.0
                let rawUser = stripTrailingConfigSuffix(match.1)
                let formattedAccount = formatAtAccount(rawUser)

                let idx: Int
                if let existing = currentIndex,
                   entries[existing].host == nil || entries[existing].host?.lowercased() == parsedHost.lowercased() {
                    idx = existing
                    entries[idx].host = parsedHost
                } else {
                    entries.append(Entry(host: parsedHost))
                    idx = entries.count - 1
                    currentIndex = idx
                }

                entries[idx].account = formattedAccount
                if isFailureLine {
                    entries[idx].loggedInFailed = true
                } else {
                    entries[idx].hasCleanLogin = true
                }

                if !isSuccessLine, matchesPattern(trimmed, pattern: expiredPattern), entries[idx].expiredMessage == nil {
                    entries[idx].expiredMessage = stripStatusPrefix(trimmed)
                }
                continue
            }

            if matchesPattern(trimmed, pattern: expiredPattern) {
                let stripped = stripStatusPrefix(trimmed)
                let lineHost = extractLeadingHost(from: stripped)
                let idx = ensureEntry(host: lineHost)
                if entries[idx].expiredMessage == nil {
                    entries[idx].expiredMessage = stripped
                }
            }
        }

        let cleanEntries = entries.filter { $0.hasCleanLogin && !$0.loggedInFailed && $0.expiredMessage == nil }
        let expiredEntries = entries.filter { $0.expiredMessage != nil }

        if let expired = expiredEntries.first {
            if succeeded, let cleanEntry = cleanEntries.first {
                return makeGitLabSignedIn(host: cleanEntry.host, account: cleanEntry.account)
            }
            return .expired(
                account: expired.account,
                host: expired.host,
                message: expired.expiredMessage ?? ""
            )
        }

        if let cleanEntry = cleanEntries.first {
            return makeGitLabSignedIn(host: cleanEntry.host, account: cleanEntry.account)
        }

        return .signedOut
    }

    /// Extracts all authenticated GitLab hostnames (lowercased, without port) from `glab auth status` output.
    static func parseGitLabHosts(output: String) -> [String] {
        let clean = TextCleanup.stripANSI(output)
        let loginPattern = #"Logged in to (\S+) as (\S+)"#
        var seen: Set<String> = []
        var hosts: [String] = []
        for rawLine in clean.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hasFailurePrefix(trimmed),
                  let match = firstTwoCaptures(in: trimmed, pattern: loginPattern),
                  let parsed = CodeHostID.normalizedHost(match.0) else { continue }
            let hostname = String(parsed.split(separator: ":").first ?? Substring(parsed)).lowercased()
            if seen.insert(hostname).inserted {
                hosts.append(hostname)
            }
        }
        return hosts
    }

    /// Extracts all configured Gitea/Forgejo hostnames (lowercased, without port) from `tea logins list` output.
    static func parseGiteaHosts(output: String) -> [String] {
        let clean = TextCleanup.stripANSI(output)
        guard clean.range(of: "no logins", options: .caseInsensitive) == nil else { return [] }
        let rows = parseTeaLoginsRows(in: clean)
        var seen: Set<String> = []
        var hosts: [String] = []
        for row in rows {
            if let rawHost = row.account.host {
                let hostname = String(rawHost.split(separator: ":").first ?? Substring(rawHost)).lowercased()
                if !hostname.isEmpty, seen.insert(hostname).inserted {
                    hosts.append(hostname)
                }
            }
        }
        return hosts
    }

    static func parseGiteaStatus(succeeded: Bool, output: String) -> CodeHostCLIStatus {
        let clean = TextCleanup.stripANSI(output)
        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .signedOut }

        let expiredPattern = #"(?i)(\b401\b|unauthorized|expired|invalid\s+token)"#
        if matchesPattern(clean, pattern: expiredPattern) {
            let details = parseWhoamiKeyValues(in: clean)
            let host = details.urlString.flatMap(CodeHostID.normalizedHost)
            let account = details.user.flatMap(formatAtAccount)
            let message = firstUsefulErrorLine(in: clean, pattern: expiredPattern)
            return .expired(account: account, host: host, message: message)
        }

        guard succeeded else { return .signedOut }
        if clean.range(of: "no logins", options: .caseInsensitive) != nil {
            return .signedOut
        }

        if let tableAccount = parseTeaLoginsTable(in: clean) {
            return .signedIn(tableAccount)
        }

        let whoami = parseWhoamiKeyValues(in: clean)
        if whoami.user != nil || whoami.loginName != nil {
            let host = whoami.urlString.flatMap(CodeHostID.normalizedHost)
            let webURL = resolveWebURL(urlString: whoami.urlString, normalizedHost: host)
            let account = whoami.user.flatMap(formatAtAccount)
            return .signedIn(
                CodeHostCLIAccount(
                    account: account,
                    host: host,
                    webURL: webURL,
                    loginName: whoami.loginName
                )
            )
        }

        let nonEmptyLines = clean
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if nonEmptyLines.count == 1, isCleanUsernameLine(nonEmptyLines[0]) {
            return .signedIn(
                CodeHostCLIAccount(
                    account: formatAtAccount(nonEmptyLines[0]),
                    host: nil,
                    webURL: nil,
                    loginName: nil
                )
            )
        }

        return .signedOut
    }

    // MARK: - Helpers

    private static func makeGitLabSignedIn(host: String?, account: String?) -> CodeHostCLIStatus {
        let resolvedHost = host ?? CodeHostID.gitlab.defaultHost
        let webURL = URL(string: "https://\(resolvedHost)") ?? CodeHostID.gitlab.defaultWebURL
        return .signedIn(
            CodeHostCLIAccount(
                account: account,
                host: resolvedHost,
                webURL: webURL,
                loginName: nil
            )
        )
    }

    private struct TeaLoginRow {
        var account: CodeHostCLIAccount
        var isDefault: Bool
    }

    private static func parseTeaLoginsTable(in text: String) -> CodeHostCLIAccount? {
        let rows = parseTeaLoginsRows(in: text)
        return rows.first(where: \.isDefault)?.account ?? rows.first?.account
    }

    private static func parseTeaLoginsRows(in text: String) -> [TeaLoginRow] {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        var nameCol = 0
        var urlCol = 1
        var userCol: Int?
        var defaultCol: Int?
        var rows: [TeaLoginRow] = []

        for line in lines {
            let separator: Character
            if line.contains("│") {
                separator = "│"
            } else if line.contains("|") {
                separator = "|"
            } else {
                continue
            }

            var inner = line
            if inner.first == separator { inner.removeFirst() }
            if inner.last == separator { inner.removeLast() }

            let cells = inner
                .split(separator: separator, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }

            guard cells.count >= 2 else { continue }

            let isDivider = cells.allSatisfy { cell in
                cell.isEmpty || cell.allSatisfy { "-=─═:+ ".contains($0) }
            }
            if isDivider { continue }

            let upper = cells.map { $0.uppercased() }
            let headerKeywords: Set<String> = ["NAME", "URL", "USER", "USERNAME", "DEFAULT", "SSH HOST"]
            let matchedHeaders = upper.filter { headerKeywords.contains($0) }.count
            if matchedHeaders >= 2 {
                if let idx = upper.firstIndex(of: "NAME") { nameCol = idx }
                if let idx = upper.firstIndex(of: "URL") { urlCol = idx }
                if let idx = upper.firstIndex(where: { $0 == "USER" || $0 == "USERNAME" }) { userCol = idx }
                if let idx = upper.firstIndex(of: "DEFAULT") { defaultCol = idx }
                continue
            }

            guard cells.indices.contains(nameCol), cells.indices.contains(urlCol) else { continue }
            let loginName = cells[nameCol]
            let urlString = cells[urlCol]
            guard !loginName.isEmpty, let host = CodeHostID.normalizedHost(urlString) else { continue }

            let resolvedUserIndex: Int?
            let resolvedDefaultIndex: Int?
            if let userCol {
                resolvedUserIndex = userCol
                resolvedDefaultIndex = defaultCol ?? (cells.count > userCol + 1 ? cells.count - 1 : nil)
            } else if cells.count >= 5 {
                resolvedUserIndex = 3
                resolvedDefaultIndex = defaultCol ?? 4
            } else if cells.count == 4 {
                let col3Lower = cells[3].lowercased()
                if col3Lower == "true" || col3Lower == "false" {
                    resolvedUserIndex = 2
                    resolvedDefaultIndex = defaultCol ?? 3
                } else {
                    resolvedUserIndex = 3
                    resolvedDefaultIndex = defaultCol
                }
            } else if cells.count == 3 {
                resolvedUserIndex = 2
                resolvedDefaultIndex = defaultCol
            } else {
                resolvedUserIndex = nil
                resolvedDefaultIndex = defaultCol
            }

            let rawUser = resolvedUserIndex.flatMap { cells.indices.contains($0) ? cells[$0] : nil }
            let accountName = rawUser.flatMap(formatAtAccount)
            let isDefault: Bool = {
                guard let idx = resolvedDefaultIndex, cells.indices.contains(idx) else { return false }
                let value = cells[idx].lowercased()
                return value == "true" || value == "yes" || value == "*" || value == "✓"
            }()

            let webURL = resolveWebURL(urlString: urlString, normalizedHost: host)
            rows.append(
                TeaLoginRow(
                    account: CodeHostCLIAccount(
                        account: accountName,
                        host: host,
                        webURL: webURL,
                        loginName: loginName
                    ),
                    isDefault: isDefault
                )
            )
        }

        return rows
    }

    private struct WhoamiKeyValues {
        var loginName: String?
        var user: String?
        var urlString: String?
    }

    private static func parseWhoamiKeyValues(in text: String) -> WhoamiKeyValues {
        var result = WhoamiKeyValues()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }
            switch key {
            case "login":
                if result.loginName == nil { result.loginName = value }
            case "username", "user":
                if result.user == nil { result.user = value }
            case "url", "host", "server":
                if result.urlString == nil { result.urlString = value }
            default:
                break
            }
        }
        return result
    }

    private static func isCleanUsernameLine(_ line: String) -> Bool {
        guard !line.isEmpty, !line.contains(where: \.isWhitespace) else { return false }
        let body = line.hasPrefix("@") ? String(line.dropFirst()) : line
        guard !body.isEmpty else { return false }
        return body.unicodeScalars.allSatisfy { scalar in
            let code = scalar.value
            return (code >= 0x30 && code <= 0x39) // 0-9
                || (code >= 0x41 && code <= 0x5A) // A-Z
                || (code >= 0x61 && code <= 0x7A) // a-z
                || code == 0x2E // .
                || code == 0x2D // -
                || code == 0x5F // _
        }
    }

    private static func resolveWebURL(urlString: String?, normalizedHost: String?) -> URL? {
        if let urlString {
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https",
               url.host != nil {
                return url
            }
        }
        if let normalizedHost {
            return URL(string: "https://\(normalizedHost)")
        }
        return nil
    }

    private static func formatAtAccount(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.hasPrefix("@") ? trimmed : "@\(trimmed)"
    }

    private static func stripTrailingConfigSuffix(_ raw: String) -> String {
        var value = raw
        if let paren = value.firstIndex(of: "(") {
            value = String(value[..<paren])
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
    }

    private static func hasSuccessPrefix(_ line: String) -> Bool {
        line.hasPrefix("✓") || line.hasPrefix("✔")
    }

    private static func hasFailurePrefix(_ line: String) -> Bool {
        line.hasPrefix("✗")
            || line.hasPrefix("✘")
            || line.hasPrefix("✖")
            || line.hasPrefix("×")
            || line.hasPrefix("!")
            || line.hasPrefix("x ")
            || line.hasPrefix("X ")
    }

    private static func stripStatusPrefix(_ line: String) -> String {
        var value = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["✓", "✔", "✗", "✘", "✖", "×", "!"] {
            if value.hasPrefix(prefix) {
                value.removeFirst(prefix.count)
                return value.trimmingCharacters(in: .whitespaces)
            }
        }
        if value.hasPrefix("x ") || value.hasPrefix("X ") {
            value.removeFirst(2)
            return value.trimmingCharacters(in: .whitespaces)
        }
        return value
    }

    private static func extractLeadingHost(from line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let candidate = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        guard !candidate.contains(where: \.isWhitespace) else { return nil }
        return CodeHostID.normalizedHost(candidate)
    }

    private static func matchesPattern(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func firstUsefulErrorLine(in text: String, pattern: String) -> String {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let matched = lines.first(where: { matchesPattern($0, pattern: pattern) }) {
            return stripStatusPrefix(matched)
        }
        if let failed = lines.first(where: { hasFailurePrefix($0) }) {
            return stripStatusPrefix(failed)
        }
        return lines.first.map(stripStatusPrefix) ?? ""
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captureRange])
    }

    private static func firstTwoCaptures(in text: String, pattern: String) -> (String, String)? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 2,
              let firstRange = Range(match.range(at: 1), in: text),
              let secondRange = Range(match.range(at: 2), in: text) else { return nil }
        return (String(text[firstRange]), String(text[secondRange]))
    }
}
