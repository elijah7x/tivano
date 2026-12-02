import Foundation
import Observation

@MainActor
@Observable
final class CodeHostRegistry {
    static let shared = CodeHostRegistry()

    private static let cliHosts: [CodeHostID] = [.cursorOrigin, .gitlab, .gitea]

    private(set) var cliStatuses: [CodeHostID: CodeHostCLIStatus]
    private(set) var actionErrors: [CodeHostID: String] = [:]
    private(set) var actionMessages: [CodeHostID: String] = [:]
    private(set) var busyHosts: Set<CodeHostID> = []
    private(set) var isRefreshingAll = false

    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var refreshAllTask: Task<Void, Never>?
    @ObservationIgnored private var refreshAllGeneration = UUID()
    @ObservationIgnored private var hostTasks: [CodeHostID: Task<Void, Never>] = [:]
    @ObservationIgnored private var hostGenerations: [CodeHostID: UUID] = [:]

    init() {
        var initial: [CodeHostID: CodeHostCLIStatus] = [:]
        for host in Self.cliHosts {
            initial[host] = CaptureRun.isEnabled
                ? .missing
                : (CodeHostCLI.isInstalled(host) ? .checking : .missing)
        }
        self.cliStatuses = initial
    }

    func loadIfNeeded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        refreshAll()
    }

    func refreshAll() {
        guard !CaptureRun.isEnabled else { return }
        hasLoaded = true
        refreshAllTask?.cancel()
        for host in CodeHostID.allCases {
            hostTasks[host]?.cancel()
            hostTasks[host] = nil
            hostGenerations[host] = UUID()
        }

        let runID = UUID()
        refreshAllGeneration = runID
        isRefreshingAll = true
        actionMessages.removeAll()

        let generations = hostGenerations
        refreshAllTask = Task {
            await withTaskGroup(of: (CodeHostID, CodeHostCLIStatus?).self) { group in
                group.addTask {
                    await GitHubConnection.shared.refreshStatus()
                    return (.github, nil)
                }
                for host in Self.cliHosts {
                    group.addTask {
                        let status = await CodeHostCLI.checkStatus(host)
                        return (host, status)
                    }
                }
                for await (host, status) in group {
                    guard !Task.isCancelled else { continue }
                    if let status, hostGenerations[host] == generations[host] {
                        cliStatuses[host] = status
                    }
                }
            }
            if refreshAllGeneration == runID {
                isRefreshingAll = false
                refreshAllTask = nil
            }
        }
    }

    func refresh(_ host: CodeHostID) {
        guard !CaptureRun.isEnabled else { return }
        hostTasks[host]?.cancel()
        let generation = UUID()
        hostGenerations[host] = generation

        if host == .github {
            hostTasks[host] = Task {
                await GitHubConnection.shared.refreshStatus()
                if hostGenerations[host] == generation {
                    hostTasks[host] = nil
                }
            }
            return
        }

        if CodeHostCLI.isInstalled(host) {
            cliStatuses[host] = .checking
        }

        hostTasks[host] = Task {
            let status = await CodeHostCLI.checkStatus(host)
            guard !Task.isCancelled, hostGenerations[host] == generation else { return }
            cliStatuses[host] = status
            hostTasks[host] = nil
        }
    }

    func signOutCLI(_ host: CodeHostID) async {
        guard host != .github, !CaptureRun.isEnabled else { return }
        busyHosts.insert(host)
        clearFeedback(for: host)
        defer { busyHosts.remove(host) }

        do {
            try await CodeHostCLI.signOut(host, account: account(for: host))
            hostTasks[host]?.cancel()
            hostTasks[host] = nil
            hostGenerations[host] = UUID()
            cliStatuses[host] = await CodeHostCLI.checkStatus(host)
        } catch {
            actionErrors[host] = error.localizedDescription
        }
    }

    func setupOriginGit() async {
        guard !CaptureRun.isEnabled else { return }
        busyHosts.insert(.cursorOrigin)
        clearFeedback(for: .cursorOrigin)
        defer { busyHosts.remove(.cursorOrigin) }

        do {
            try await CodeHostCLI.setupOriginGitCredentials()
            actionMessages[.cursorOrigin] = Chrome.localized("Git credentials configured for Cursor Origin.")
        } catch {
            actionErrors[.cursorOrigin] = error.localizedDescription
        }
    }

    func clearFeedback(for host: CodeHostID) {
        actionErrors.removeValue(forKey: host)
        actionMessages.removeValue(forKey: host)
    }

    func status(for host: CodeHostID) -> CodeHostCLIStatus {
        cliStatuses[host] ?? .missing
    }

    func account(for host: CodeHostID) -> CodeHostCLIAccount? {
        if case .signedIn(let account) = status(for: host) {
            return account
        }
        return nil
    }

    func isVisibleAsRow(_ host: CodeHostID) -> Bool {
        if host == .github { return true }
        return status(for: host) != .missing
    }

    func isBusy(_ host: CodeHostID) -> Bool {
        busyHosts.contains(host)
    }

    func webURL(for host: CodeHostID) -> URL {
        account(for: host)?.webURL ?? host.defaultWebURL
    }

    func webActionTitle(for host: CodeHostID) -> String {
        if host == .cursorOrigin {
            return Chrome.localized("Open in Cursor Codebase")
        }
        return String(format: Chrome.localized("Open %@"), webURL(for: host).host ?? host.defaultHost)
    }
}
