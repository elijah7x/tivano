import AppKit
import Foundation

/// Launches interactive provider CLI commands (sign-in and terminal-only updates) in Terminal
/// using the resolved binary and provider environment, then tracks completion outside any view
/// lifecycle so provider status, CLI versions, and model catalogs stay up to date even if the
/// Settings page is closed or Tivano is activated while the terminal command is still running.
@MainActor
final class ProviderTerminalActions {
    static let shared = ProviderTerminalActions()

    private struct PendingRefresh {
        let id: UUID
        let markerURL: URL
        let registry: ProviderRegistry
        let startedAt: Date
        var watcherTask: Task<Void, Never>?
        var lastActivationRefresh: Date?
    }

    private static let pollInterval: Duration = .seconds(1)
    private static let maxWatchDuration: TimeInterval = 15 * 60
    private static let activationRefreshThrottle: TimeInterval = 3

    private var pending: [ProviderKind: PendingRefresh] = [:]
    private var activationObserver: NSObjectProtocol?

    private init() {}

    func launchSignIn(for provider: ProviderKind, registry: ProviderRegistry) {
        let command = provider == .minimaxCode
            ? ACPSession.miniMaxLoginCommand(environment: registry.environment(for: .minimaxCode, includesMCP: false))
            : provider.loginCommand
        guard !command.isEmpty else { return }
        let arguments = Array(command.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init))
        launch(provider: provider, arguments: arguments, fallbackCommand: command, registry: registry)
    }

    func launch(
        provider: ProviderKind,
        arguments: [String],
        fallbackCommand: String,
        registry: ProviderRegistry
    ) {
        let executable = registry.executable(for: provider)
        let environment = registry.environment(for: provider)
        let id = UUID()
        let markerDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tivano-login", isDirectory: true)
        try? FileManager.default.createDirectory(at: markerDirectory, withIntermediateDirectories: true)
        let markerURL = markerDirectory.appendingPathComponent("done-\(provider.rawValue)-\(id.uuidString)")
        try? FileManager.default.removeItem(at: markerURL)

        let opened = Workspace.openTerminal(
            running: fallbackCommand,
            executable: executable,
            arguments: arguments,
            environment: environment,
            scriptTag: provider.rawValue,
            completionMarker: markerURL
        )
        guard opened else { return }

        track(provider: provider, id: id, markerURL: markerURL, registry: registry)
    }

    private func track(provider: ProviderKind, id: UUID, markerURL: URL, registry: ProviderRegistry) {
        if let existing = pending.removeValue(forKey: provider) {
            existing.watcherTask?.cancel()
            try? FileManager.default.removeItem(at: existing.markerURL)
        }
        ensureActivationObserver()

        var entry = PendingRefresh(
            id: id,
            markerURL: markerURL,
            registry: registry,
            startedAt: .now,
            watcherTask: nil,
            lastActivationRefresh: nil
        )
        entry.watcherTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard !Task.isCancelled, let self else { return }
                guard let current = self.pending[provider], current.id == id else { return }
                if FileManager.default.fileExists(atPath: markerURL.path) {
                    self.complete(provider: provider, expectedID: id)
                    return
                }
                if Date.now.timeIntervalSince(current.startedAt) >= Self.maxWatchDuration {
                    self.expire(provider: provider, expectedID: id)
                    return
                }
            }
        }
        pending[provider] = entry
    }

    private func ensureActivationObserver() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppActivated()
            }
        }
    }

    private func tearDownObserverIfIdle() {
        guard pending.isEmpty, let observer = activationObserver else { return }
        NotificationCenter.default.removeObserver(observer)
        activationObserver = nil
    }

    private func handleAppActivated() {
        let now = Date.now
        for (provider, entry) in pending {
            if FileManager.default.fileExists(atPath: entry.markerURL.path) {
                complete(provider: provider, expectedID: entry.id)
                continue
            }
            if now.timeIntervalSince(entry.startedAt) >= Self.maxWatchDuration {
                expire(provider: provider, expectedID: entry.id)
                continue
            }
            // The terminal command may still be running (e.g., waiting for browser OAuth or a
            // package download). Refresh optimistically if throttled window passed, but keep
            // tracking until the completion marker confirms the shell exited.
            if let last = entry.lastActivationRefresh, now.timeIntervalSince(last) < Self.activationRefreshThrottle {
                continue
            }
            pending[provider]?.lastActivationRefresh = now
            let registry = entry.registry
            Task { @MainActor in
                await Self.refreshProvider(provider, registry: registry)
            }
        }
    }

    private func complete(provider: ProviderKind, expectedID: UUID) {
        guard let entry = pending[provider], entry.id == expectedID else { return }
        pending.removeValue(forKey: provider)
        entry.watcherTask?.cancel()
        try? FileManager.default.removeItem(at: entry.markerURL)
        tearDownObserverIfIdle()
        let registry = entry.registry
        Task { @MainActor in
            await Self.refreshProvider(provider, registry: registry)
        }
    }

    private func expire(provider: ProviderKind, expectedID: UUID) {
        guard let entry = pending[provider], entry.id == expectedID else { return }
        pending.removeValue(forKey: provider)
        entry.watcherTask?.cancel()
        try? FileManager.default.removeItem(at: entry.markerURL)
        tearDownObserverIfIdle()
    }

    private static func refreshProvider(_ provider: ProviderKind, registry: ProviderRegistry) async {
        await LoginEnvironment.load(force: true)
        await registry.refresh(provider)
        await registry.checkCLIUpdate(provider, force: true)
        await registry.loadCatalog(provider, force: true)
        if registry.settings.showsProviderUsage && registry.status(provider).isSignedIn {
            registry.refreshPlanLimits(provider, force: true)
            registry.refreshCredits(provider, force: true)
        }
    }
}
