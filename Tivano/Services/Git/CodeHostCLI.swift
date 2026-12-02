import Foundation
import Synchronization

enum CodeHostCLI {
    private struct HostCache {
        var hostsByForge: [MergeRequestLink.Forge: [String]] = [:]
        var probedForges: Set<MergeRequestLink.Forge> = []
    }

    private static let hostCache = Mutex(HostCache())

    static func isInstalled(_ host: CodeHostID) -> Bool {
        LoginEnvironment.which(host.cliTool) != nil
    }

    static func configuredHostsSnapshot() -> [String: MergeRequestLink.Forge] {
        hostCache.withLock { cache in
            var map: [String: MergeRequestLink.Forge] = [:]
            for host in cache.hostsByForge[.gitea] ?? [] {
                map[host] = .gitea
            }
            for host in cache.hostsByForge[.gitlab] ?? [] {
                map[host] = .gitlab
            }
            return map
        }
    }

    /// Ensures configured self-hosted GitLab and Gitea CLI hosts have been discovered at least once,
    /// returning a hostname -> forge map for `Git.forge()`.
    static func resolveConfiguredHosts() async -> [String: MergeRequestLink.Forge] {
        let needsGitLab = hostCache.withLock { !$0.probedForges.contains(.gitlab) }
        let needsGitea = hostCache.withLock { !$0.probedForges.contains(.gitea) }
        if !CaptureRun.isEnabled {
            if needsGitLab {
                _ = await checkStatus(.gitlab)
            }
            if needsGitea {
                _ = await checkStatus(.gitea)
            }
        }
        return configuredHostsSnapshot()
    }

    private static func recordConfiguredHosts(_ hosts: [String], for forge: MergeRequestLink.Forge) {
        hostCache.withLock { cache in
            cache.hostsByForge[forge] = hosts
            cache.probedForges.insert(forge)
        }
    }

    static func checkStatus(_ host: CodeHostID) async -> CodeHostCLIStatus {
        guard isInstalled(host) else {
            if host == .gitlab { recordConfiguredHosts([], for: .gitlab) }
            if host == .gitea { recordConfiguredHosts([], for: .gitea) }
            return .missing
        }

        switch host {
        case .cursorOrigin:
            guard let result = try? await Shell.run(tool: "origin", ["auth", "status"], timeout: 20) else {
                return .signedOut
            }
            return CodeHostCLIParser.parseOriginStatus(succeeded: result.succeeded, output: combinedOutput(result))

        case .gitlab:
            guard let result = try? await Shell.run(tool: "glab", ["auth", "status"], timeout: 20) else {
                return .signedOut
            }
            let output = combinedOutput(result)
            recordConfiguredHosts(CodeHostCLIParser.parseGitLabHosts(output: output), for: .gitlab)
            return CodeHostCLIParser.parseGitLabStatus(succeeded: result.succeeded, output: output)

        case .gitea:
            if let listResult = try? await Shell.run(tool: "tea", ["logins", "list"], timeout: 20) {
                let output = combinedOutput(listResult)
                let hosts = listResult.succeeded ? CodeHostCLIParser.parseGiteaHosts(output: output) : []
                recordConfiguredHosts(hosts, for: .gitea)
                let parsed = CodeHostCLIParser.parseGiteaStatus(
                    succeeded: listResult.succeeded,
                    output: output
                )
                if parsed != .signedOut {
                    return parsed
                }
            }
            guard let whoamiResult = try? await Shell.run(tool: "tea", ["whoami"], timeout: 20) else {
                return .signedOut
            }
            let output = combinedOutput(whoamiResult)
            let parsed = CodeHostCLIParser.parseGiteaStatus(
                succeeded: whoamiResult.succeeded,
                output: output
            )
            if case .signedIn(let account) = parsed, let rawHost = account.host {
                let hostname = String(rawHost.split(separator: ":").first ?? Substring(rawHost)).lowercased()
                if !hostname.isEmpty {
                    recordConfiguredHosts([hostname], for: .gitea)
                }
            }
            return parsed

        case .github:
            guard let result = try? await Shell.run(tool: "gh", ["auth", "status"], timeout: 20),
                  result.succeeded else {
                return .signedOut
            }
            return .signedIn(
                CodeHostCLIAccount(
                    account: nil,
                    host: CodeHostID.github.defaultHost,
                    webURL: CodeHostID.github.defaultWebURL,
                    loginName: nil
                )
            )
        }
    }

    static func signOut(_ host: CodeHostID, account: CodeHostCLIAccount?) async throws {
        guard isInstalled(host) else {
            throw ShellError("\(host.cliTool) was not found on your PATH.")
        }

        let result: ShellResult
        switch host {
        case .cursorOrigin:
            result = try await Shell.run(tool: "origin", ["auth", "logout"], timeout: 20)

        case .gitlab:
            var arguments = ["auth", "logout"]
            if let rawHost = account?.host,
               let normalized = CodeHostID.normalizedHost(rawHost),
               !normalized.isEmpty {
                arguments += ["--hostname", normalized]
            }
            result = try await Shell.run(tool: "glab", arguments, timeout: 20)

        case .gitea:
            var arguments = ["logout"]
            if let loginName = account?.loginName?.trimmed, !loginName.isEmpty {
                arguments.append(loginName)
            }
            result = try await Shell.run(tool: "tea", arguments, timeout: 20)

        case .github:
            result = try await Shell.run(tool: "gh", ["auth", "logout"], timeout: 20)
        }

        if !result.succeeded {
            throw ShellError(result.failureMessage)
        }
    }

    static func setupOriginGitCredentials() async throws {
        guard isInstalled(.cursorOrigin) else {
            throw ShellError("origin was not found on your PATH.")
        }
        let result = try await Shell.run(tool: "origin", ["auth", "setup-git"], timeout: 20)
        if !result.succeeded {
            throw ShellError(result.failureMessage)
        }
    }

    private static func combinedOutput(_ result: ShellResult) -> String {
        result.output + "\n" + result.errorOutput
    }
}
