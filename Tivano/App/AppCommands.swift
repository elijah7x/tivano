import SwiftUI

struct AppCommands: Commands {
    let model: AppModel

    private var chatIsCovered: Bool {
        SettingsNavigation.shared.isPresented
    }

    private var runtime: ThreadRuntime? {
        model.selectedThreadID.map(model.runtime(for:))
    }

    private var existingRuntime: ThreadRuntime? {
        model.selectedThreadID.flatMap(model.existingRuntime(for:))
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { WindowManager.shared.toggleSettings() }
        }

        // File's stock Close sits before the Thread menu and would close the main window.
        CommandGroup(replacing: .saveItem) {}

        CommandGroup(before: .windowArrangement) {
            Button(AppInfo.name) { WindowManager.shared.showMain() }
            Divider()
        }

        CommandGroup(replacing: .newItem) {
            Button("New thread") {
                WindowManager.shared.hideSettings()
                model.newThread()
            }
            Button("New thread in worktree") {
                WindowManager.shared.hideSettings()
                model.newThread(workspace: .worktree)
            }
                .disabled(model.currentProject == nil)
            Divider()
            Button("Add project…") { model.chooseProjectFolder() }
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle sidebar") { model.sidebar.toggle() }
                .disabled(chatIsCovered)
            Button("Command palette") { model.isCommandPalettePresented.toggle() }
            Button("Toggle terminal") { runtime?.toggleTerminal() }
                .disabled(chatIsCovered || model.selectedThreadID == nil)
            Button("Toggle changes") { runtime?.toggleDiff() }
                .disabled(chatIsCovered || model.selectedThreadID == nil)
            Button("Toggle current focus") {
                withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
            }
            Divider()
            Button("Increase Font Size") { model.settings.stepFontSizes(by: 1) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Decrease Font Size") { model.settings.stepFontSizes(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Default Font Size") { model.settings.resetFontSizes() }
                .keyboardShortcut("0", modifiers: .command)
            // US keyboards produce '=' for Command-plus without Shift.
            Button("Increase Font Size") { model.settings.stepFontSizes(by: 1) }
                .keyboardShortcut("=", modifiers: .command)
                .hidden()
        }

        CommandMenu("Thread") {
            Button("Stop") { runtime?.interrupt() }
                .disabled(chatIsCovered || !(existingRuntime?.isRunning ?? false))
            Button("Queue message") {
                ComposerController.commitPendingTextInActiveWindow()
                runtime?.queueDraftAsFollowUp()
            }
                .disabled(chatIsCovered || (existingRuntime?.draftIsEmpty ?? true)
                    || !(existingRuntime?.approvals.isEmpty ?? true))
            Button("Toggle plan mode") {
                guard let id = model.selectedThreadID else { return }
                model.updateThread(id) { $0.interactionMode = $0.interactionMode == .plan ? .build : .plan }
            }
            .disabled(chatIsCovered || model.selectedThreadID == nil)
            Divider()
            Button("Previous thread") { model.selectThread(offset: -1) }
            Button("Next thread") { model.selectThread(offset: 1) }
            Button(model.topScript.map { String(format: Chrome.localized("Run %@"), $0.name) } ?? Chrome.localized("Run top script")) {
                guard let script = model.topScript, let threadID = model.selectedThreadID else { return }
                model.runScript(script, threadID: threadID)
            }
            .disabled(chatIsCovered || model.topScript == nil)
            Divider()
            Button("Archive thread") {
                guard let id = model.selectedThreadID else { return }
                withAnimation(Chrome.panelSlide) { model.archive(id) }
            }
                .disabled(chatIsCovered || model.selectedThreadID == nil)
            Button("Archive thread…") { model.askToArchiveSelectedThread() }
                .disabled(chatIsCovered || model.selectedThreadID == nil)
        }
    }
}
