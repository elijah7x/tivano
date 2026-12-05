import AppKit
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var model: AppModel?
    private var quitPending = false
    private var mcpShutdownCompleted = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        CursorReclaimer.install()
        // Nothing the app fetches is worth keeping on disk (API calls, the MCP proxy's
        // streams, link titles), and the shared cache wrote a SQLite commit for every
        // response: a third of the app's disk writes while a team ran. Memory only.
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0)
        MarkdownDelegationCard.render = { AnyView(HydraDelegationBlock(json: $0, sent: $1)) }
        MarkdownRoleProposalCard.render = { AnyView(ChimeraRoleProposalCard(json: $0, isStreaming: $1)) }
        UNUserNotificationCenter.current().delegate = self
        let windows = WindowManager.shared
        model = windows.model
        #if DEBUG
        if CaptureRun.isEnabled {
            AppIconManager.shared.apply(choice: windows.model.settings.appIconChoice, style: windows.model.settings.themeStyle)
            Task { await WebsiteCaptures.run(model: windows.model) }
            return
        }
        if CaptureRun.isControlReplay {
            _ = NSApp.setActivationPolicy(.accessory)
            Task {
                await windows.model.bootstrap()
                for provider in ProviderKind.allCases where windows.model.providers.status(provider).isInstalled {
                    await windows.model.providers.loadCatalog(provider)
                }
            }
            return
        }
        #endif
        syncQuickChatHotKey()
        WhatsNew.recordLaunch()
        let updater = AppUpdater.shared
        let updated = updater.consumeRelaunchMarker()
        if updater.silentRelaunch {
            if updater.restoreMainWindow { windows.showMain(activating: false) }
            Task {
                await windows.model.bootstrap()
                if let id = updater.restoredThreadID, windows.model.thread(id) != nil {
                    windows.model.openThread(id)
                } else {
                    windows.model.openThreadOnLaunch()
                }
            }
        } else {
            windows.showMain()
            windows.model.openThreadOnLaunch()
            Task { await windows.model.bootstrap() }
            if updated {
                UpdateInstallProgress.shared.armCelebration()
                windows.showSettings(page: .about)
            }
        }
        // Defer Dock/bundle icon rendering past the first frame.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let settings = WindowManager.shared.model.settings
                AppIconManager.shared.apply(choice: settings.appIconChoice, style: settings.themeStyle)
            }
        }
        UpdateChecker.shared.startBackgroundChecks()
        #if DEBUG
        BlankWatch.startIfEnabled(model: windows.model)
        #endif
    }

    private func syncQuickChatHotKey() {
        guard let settings = model?.settings else { return }
        withObservationTracking {
            _ = settings.quickChatEnabled
            _ = settings.quickChatChord
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncQuickChatHotKey() }
        }
        if settings.quickChatEnabled, let chord = settings.quickChatChord {
            GlobalHotKey.shared.register(chord) { [weak self] in
                guard let model = self?.model else { return }
                QuickChatPanelController.shared.toggle(model: model)
            }
        } else {
            GlobalHotKey.shared.unregister()
            QuickChatPanelController.shared.hide()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowManager.shared.showMain() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        #if DEBUG
        return CaptureRun.quitsWhenLastWindowCloses
        #else
        return false
        #endif
    }

    /// A quit while the team's work is going out waits for it: the merge is a minute or
    /// two of git and one model call, and losing it half-way leaves the work unmerged
    /// until the user's next message. Capped, so a stuck merge never holds the quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitPending { return .terminateLater }
        if let model, model.isLibraryLoaded, !model.isAnyHydraMergeRunning {
            guard model.saveBeforeQuit(silently: AppUpdater.shared.isSilentHandoff || CaptureRun.isEnabled) || CaptureRun.isEnabled else { return .terminateCancel }
            if !MCPHub.hasLiveProcesses { return .terminateNow }
        } else if model == nil, !MCPHub.hasLiveProcesses {
            return .terminateNow
        }
        quitPending = true
        Task { @MainActor in
            if let model {
                if !model.isLibraryLoaded { await model.bootstrap() }
                let loadDeadline = Date.now.addingTimeInterval(30)
                while !model.isLibraryLoaded, Date.now < loadDeadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if model.isLibraryLoaded {
                    let deadline = Date.now.addingTimeInterval(4 * 60)
                    while model.isAnyHydraMergeRunning, Date.now < deadline {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    guard model.saveBeforeQuit(silently: AppUpdater.shared.isSilentHandoff || CaptureRun.isEnabled) || CaptureRun.isEnabled else {
                        quitPending = false
                        sender.reply(toApplicationShouldTerminate: false)
                        return
                    }
                }
            }
            await MCPHub.shared.shutdown()
            mcpShutdownCompleted = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let model, model.isLibraryLoaded { model.saveBeforeQuit(silently: AppUpdater.shared.isSilentHandoff || CaptureRun.isEnabled) }
        AppUpdater.shared.installStagedOnQuit()
        // The MCP servers the hub started go with the app.
        if !mcpShutdownCompleted { MCPHub.terminateAll() }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let threadIDString = notification.request.content.userInfo["threadID"] as? String
        if let threadIDString, let notifiedID = UUID(uuidString: threadIDString) {
            let isOpenChat = await MainActor.run {
                NSApp.isActive && self.model?.selectedThreadID == notifiedID
            }
            if isOpenChat { return [] }
        }
        return [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let identifier = userInfo["threadID"] as? String
        let isUpdate = userInfo["update"] != nil
        await MainActor.run {
            if !isUpdate {
                WindowManager.shared.hideSettings()
                WindowManager.shared.showMain()
            }
            if let identifier, let threadID = UUID(uuidString: identifier) {
                self.model?.openThread(threadID)
            }
            NSApp.activate()
            if isUpdate { WindowManager.shared.showSettings(page: .about) }
        }
    }
}
