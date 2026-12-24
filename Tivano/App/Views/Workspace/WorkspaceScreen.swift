import AppKit
import SwiftUI

/// Plain sidebar row entering Workspaces, shown only when `model.workspaces.isEnabled`.
struct WorkspaceSidebarRow: View {
    @Environment(AppModel.self) private var model
    var inPopover = false
    var dismiss: (() -> Void)? = nil

    var body: some View {
        let center = model.workspaces
        if center.isEnabled {
            let needsUser = center.needsUser
            SidebarRow(
                title: "Workspaces",
                accessoryWidth: needsUser ? 14 : 0,
                action: {
                    center.present()
                    if inPopover {
                        dismiss?()
                    }
                },
                icon: {
                    SidebarIconBadge {
                        SidebarSymbol("square.2.layers.3d")
                    }
                },
                accessory: { _ in
                    if needsUser {
                        Circle()
                            .fill(Chrome.warning)
                            .frame(width: 6, height: 6)
                            .padding(.trailing, 4)
                            .accessibilityLabel(Text("Needs your attention"))
                    }
                }
            )
            .accessibilityValue(Text(verbatim: needsUser ? Chrome.localized("Needs your attention") : ""))
            .padding(.horizontal, Chrome.listInset)
            .padding(.top, 4)
            .padding(.bottom, 2)
        }
    }
}

/// Full-window Workspace screen covering sidebar and detail while `model.workspaces.isPresented`.
struct WorkspaceScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isCreatingWorkspace = false
    @State private var composerFocusToken = 0
    @State private var columnVisibility = ChatColumnVisibility(isShown: true)
    @State private var escapeMonitor: Any?

    var body: some View {
        let center = model.workspaces
        let settingsShown = SettingsNavigation.shared.isPresented

        Group {
            if !center.isLoaded {
                // Before the ledger is read, show nothing flashy — only the empty background.
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        WindowDragArea().frame(height: WindowChrome.titlebarHeight)
                    }
            } else {
                loadedContent(center: center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.chatColumnVisibility, columnVisibility)
        .onChange(of: settingsShown, initial: true) { _, hiddenBySettings in
            let shown = !hiddenBySettings
            if columnVisibility.isShown != shown {
                columnVisibility.isShown = shown
            }
        }
        .onChange(of: center.selectedID) { _, _ in
            composerFocusToken &+= 1
        }
        .onAppear {
            ensureSelection()
            composerFocusToken &+= 1
            installEscapeMonitor()
        }
        .onDisappear {
            removeEscapeMonitor()
        }
    }

    @ViewBuilder
    private func loadedContent(center: WorkspaceCenter) -> some View {
        let activeWorkspace = center.selected ?? center.active.first
        let isReadOnly = center.failure != nil

        VStack(spacing: 0) {
            topBar(center: center, workspace: isCreatingWorkspace ? nil : activeWorkspace)

            if let failure = center.failure, !failure.isEmpty {
                failureBanner(failure)
            }

            if isCreatingWorkspace {
                WorkspaceCreateView(
                    canCancel: true,
                    onCancel: {
                        isCreatingWorkspace = false
                        if center.selected != nil {
                            composerFocusToken &+= 1
                        }
                    },
                    onCreated: {
                        isCreatingWorkspace = false
                        composerFocusToken &+= 1
                    }
                )
            } else if let workspace = activeWorkspace {
                workspaceDeck(workspace: workspace, isReadOnly: isReadOnly, center: center)
            } else if center.failure == nil {
                WorkspaceFirstUseView {
                    isCreatingWorkspace = true
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .onChange(of: center.active.map(\.id)) { _, _ in
            ensureSelection()
        }
    }

    private func ensureSelection() {
        let center = model.workspaces
        if center.selected == nil, let first = center.active.first {
            center.select(first.id)
        }
    }

    private func topBar(center: WorkspaceCenter, workspace: WorkspaceSpace?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            ChromeIconButton(symbol: "chevron.left", help: "Back to chats") {
                center.dismiss()
            }

            if let workspace {
                WorkspaceSwitcherButton(workspace: workspace) {
                    isCreatingWorkspace = true
                }
            }

            Spacer(minLength: 12)

            if let workspace {
                WorkspaceTaskListButton(workspaceID: workspace.id)
            }
        }
        .padding(.leading, WindowChrome.collapsedTrafficLightClearance)
        .padding(.trailing, Chrome.chromeHorizontalPadding)
        .padding(.top, Chrome.chromeTopPadding)
        .padding(.bottom, 6)
        .background { WindowDragArea() }
        .pointerStyle(.default)
    }

    private func failureBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image.themed("exclamationmark.triangle")
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.danger)
                .padding(.top, 1)
            Text(verbatim: text)
                .font(.ui(.callout))
                .foregroundStyle(Chrome.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 740, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Chrome.danger.opacity(0.10))
        }
        .padding(.horizontal, 28)
        .padding(.top, 4)
    }

    private func workspaceDeck(
        workspace: WorkspaceSpace,
        isReadOnly: Bool,
        center: WorkspaceCenter
    ) -> some View {
        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let activePanel = center.panel
            let isPanelOpen = activePanel != nil
            let openPanelWidth = WorkspacePanelMetrics.panelWidth(for: totalWidth)
            let allocatedPanelWidth: CGFloat = isPanelOpen ? openPanelWidth : 0
            let mainWidth = max(0, totalWidth - allocatedPanelWidth)
            let widthAnimation: Animation? = (reduceMotion || liveResize.isActive) ? nil : Chrome.panelSlide

            HStack(spacing: 0) {
                WorkspaceStream(workspace: workspace)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        VStack(spacing: 10) {
                            WorkspaceBottomPromptStack(
                                workspace: workspace,
                                isDisabled: isReadOnly
                            )
                            WorkspaceMainComposer(
                                workspace: workspace,
                                focusToken: composerFocusToken,
                                isDisabled: isReadOnly,
                                onUnhandledEscape: handleEscape
                            )
                        }
                        .frame(minWidth: 0, maxWidth: 780)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 14)
                        .frame(minWidth: 0, maxWidth: .infinity)
                    }
                    .frame(width: mainWidth)
                    .clipped()

                ZStack(alignment: .leading) {
                    if let activePanel {
                        WorkspaceSidePanel(
                            workspace: workspace,
                            panel: activePanel,
                            width: openPanelWidth,
                            onClose: closePanel
                        )
                    }
                }
                .frame(width: allocatedPanelWidth, alignment: .leading)
                .clipped()
            }
            .animation(widthAnimation, value: isPanelOpen)
        }
        .task(id: workspace.mainThreadID) {
            await model.runtime(for: workspace.mainThreadID).ensureLoaded()
        }
    }

    private func closePanel() {
        let center = model.workspaces
        guard center.panel != nil else { return }
        if reduceMotion {
            center.panel = nil
        } else {
            withAnimation(Chrome.panelSlide) {
                center.panel = nil
            }
        }
    }

    @discardableResult
    private func handleEscape() -> Bool {
        Self.handleEscape(model: model, isCreating: $isCreatingWorkspace, reduceMotion: reduceMotion)
    }

    @discardableResult
    private static func handleEscape(
        model: AppModel,
        isCreating: Binding<Bool>,
        reduceMotion: Bool
    ) -> Bool {
        let center = model.workspaces
        guard center.isPresented,
              !SettingsNavigation.shared.isPresented,
              !model.isCommandPalettePresented else {
            return false
        }
        if isCreating.wrappedValue {
            isCreating.wrappedValue = false
            return true
        }
        if center.panel != nil {
            if reduceMotion {
                center.panel = nil
            } else {
                withAnimation(Chrome.panelSlide) {
                    center.panel = nil
                }
            }
            return true
        }
        center.dismiss()
        return true
    }

    private func installEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        let isCreating = $isCreatingWorkspace
        let reduceMotion = reduceMotion
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model,
                  event.keyCode == 53,
                  event.modifierFlags.intersection(KeyChord.allowedModifiers).isEmpty,
                  let window = event.window,
                  window is ThreadWindow,
                  window.attachedSheet == nil,
                  (window.childWindows ?? []).allSatisfy({ !$0.isVisible }) else {
                return event
            }
            if let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }
            return Self.handleEscape(model: model, isCreating: isCreating, reduceMotion: reduceMotion) ? nil : event
        }
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
    }
}

/// Top-right toggle control for the workspace's task list panel.
private struct WorkspaceTaskListButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let workspaceID: UUID

    @State private var isHovering = false

    var body: some View {
        let center = model.workspaces
        let tasks = center.tasks(in: workspaceID)
        let workingCount = tasks.count { center.look(of: $0) == .working }
        let needsYouCount = tasks.count { center.look(of: $0) == .needsYou }
        let isActive = center.panel == .tasks
        let label = buttonTitle(total: tasks.count, working: workingCount)

        Button {
            let next: WorkspacePanel? = isActive ? nil : .tasks
            let togglesOpen = (center.panel == nil) != (next == nil)
            if togglesOpen && !reduceMotion {
                withAnimation(Chrome.panelSlide) {
                    center.panel = next
                }
            } else {
                center.panel = next
            }
        } label: {
            HStack(spacing: 6) {
                if workingCount > 0 {
                    MiniSpinner(cellSize: 2.1)
                } else if needsYouCount > 0 {
                    Circle()
                        .fill(Chrome.warning)
                        .frame(width: 6, height: 6)
                }
                Text(verbatim: label)
                    .font(.ui(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                Image(systemName: "sidebar.right")
                    .font(Chrome.inlineIconFont)
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, Chrome.capsuleHorizontalPadding)
            .frame(height: Chrome.capsuleContentHeight)
            .padding(.vertical, Chrome.capsuleVerticalPadding)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .chromeGlassCapsule()
        .background {
            if isActive {
                Capsule(style: .continuous)
                    .fill(Chrome.overlay(0.10))
            }
        }
        .onHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
        .help(Text("Tasks"))
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .background { NoWindowDragArea() }
        .pointerStyle(.default)
    }

    private func buttonTitle(total: Int, working: Int) -> String {
        if working > 0 {
            return String(format: Chrome.localized("%lld running"), Int64(working))
        }
        if total > 0 {
            return total == 1
                ? Chrome.localized("1 task")
                : String(format: Chrome.localized("%lld tasks"), Int64(total))
        }
        return Chrome.localized("Tasks")
    }
}

/// The main thread's composer, wired exclusively through `WorkspaceCenter.send(in:)` and
/// `WorkspaceCenter.stopCoordinator(in:)`, with `mainModelResumesAt` shown only in the model button area.
private struct WorkspaceMainComposer: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    let workspace: WorkspaceSpace
    let focusToken: Int
    let isDisabled: Bool
    let onUnhandledEscape: () -> Bool

    @State private var controller = ComposerController()
    @State private var showingContext = false
    @State private var fileIndex = FileIndex()
    @State private var attachmentNotice: String?

    var body: some View {
        let center = model.workspaces
        let runtime = model.runtime(for: workspace.mainThreadID)
        let thread = model.thread(workspace.mainThreadID)
        let primaryDirectory = center.repos(in: workspace.id).first?.path
        let isThinking = center.isThinking(workspace.id)
        let resumesAt = center.mainModelResumesAt(workspace.id)

        VStack(alignment: .leading, spacing: 8) {
            WorkspaceComposerDraftAttachments(runtime: runtime)

            if let attachmentNotice {
                Text(verbatim: attachmentNotice)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.warning)
                    .lineLimit(1)
                    .transition(.softAppear)
            }

            WorkspaceMainEditorField(
                runtime: runtime,
                controller: controller,
                mentionRoot: primaryDirectory,
                takesFocusOnAppear: !isDisabled,
                onKey: { key in handleKey(key, runtime: runtime, center: center) },
                onAttach: { sources in attach(sources, to: runtime) }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.trailing, 6)

            HStack(spacing: 6) {
                if let thread {
                    ViewThatFits(in: .horizontal) {
                        WorkspaceMainModelButton(thread: thread, compact: false)
                            .fixedSize()
                        WorkspaceMainModelButton(thread: thread, compact: true)
                            .fixedSize()
                    }
                }

                if let resumesAt {
                    Text(verbatim: String(format: Chrome.localized("Resumes %@"), AutoContinue.format(resumesAt)))
                        .font(.ui(.subheadline).monospacedDigit())
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let thread {
                    WorkspaceMainContextSlot(
                        runtime: runtime,
                        thread: thread,
                        workingDirectory: primaryDirectory,
                        fileIndex: fileIndex,
                        isPresented: $showingContext,
                        onAttach: { urls in attach(urls.map(AttachmentSource.file), to: runtime) },
                        onChooseFiles: { chooseFiles(runtime: runtime) },
                        onToggleFileMention: { path in toggleFileMention(path, runtime: runtime) },
                        onToggleThreadMention: { mentioned in toggleThreadMention(mentioned, runtime: runtime) }
                    )
                } else {
                    ChromeIconButton(symbol: "paperclip", help: "Attach") {
                        chooseFiles(runtime: runtime)
                    }
                }

                WorkspaceMainSendButton(
                    runtime: runtime,
                    isThinking: isThinking,
                    isDisabled: isDisabled,
                    onSend: { send(runtime: runtime, center: center) },
                    onStop: { center.stopCoordinator(in: workspace.id) }
                )
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background {
            if isThinking {
                ComposerWorkingDots()
                    .frame(height: 24)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .clipShape(.rect(cornerRadius: 22, style: .continuous))
                    .transition(.opacity.animation(.easeInOut(duration: 0.4)))
            }
        }
        .modifier(ComposerSurface())
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.6 : 1)
        .dropDestination(for: URL.self) { urls, _ in
            guard !isDisabled else { return false }
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            attach(files.map(AttachmentSource.file), to: runtime)
            return true
        }
        .onAppear {
            requestFocusIfAllowed()
        }
        .onChange(of: focusToken) { _, _ in
            requestFocusIfAllowed()
        }
        .onDisappear {
            controller.tearDownSuggestions()
        }
        .task(id: primaryDirectory) {
            fileIndex.reset()
            guard let primaryDirectory else { return }
            await fileIndex.prepare(primaryDirectory)
        }
        .task(id: attachmentNotice) {
            guard attachmentNotice != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(Chrome.panelSlide) { attachmentNotice = nil }
        }
    }

    private func requestFocusIfAllowed() {
        guard !isDisabled else { return }
        let targetController = controller
        DispatchQueue.main.async {
            guard !SettingsNavigation.shared.isPresented else { return }
            targetController.focus()
        }
    }

    private func handleKey(_ key: ComposerKey, runtime: ThreadRuntime, center: WorkspaceCenter) -> Bool {
        switch key {
        case .submit, .steer:
            send(runtime: runtime, center: center)
            return true
        case .escape:
            return onUnhandledEscape()
        default:
            return false
        }
    }

    private func send(runtime: ThreadRuntime, center: WorkspaceCenter) {
        guard !isDisabled else { return }
        controller.commitPendingText()
        guard !runtime.draft.isEmpty else { return }
        center.send(in: workspace.id)
        if runtime.draft.isEmpty {
            controller.clearUndoHistory()
        }
    }

    private func attach(_ sources: [AttachmentSource], to runtime: ThreadRuntime) {
        let cap = ComposerView.maxAttachments
        let room = max(0, cap - runtime.draft.attachments.count)
        let dropped = sources.count - min(sources.count, room)
        Storage.attach(sources, to: Bindable(runtime).draft.attachments)
        if dropped > 0 {
            let notice = dropped == 1
                ? String(format: Chrome.localized("One file was left out: a message holds %d attachments"), cap)
                : String(format: Chrome.localized("%d files were left out: a message holds %d attachments"), dropped, cap)
            withAnimation(Chrome.panelSlide) { attachmentNotice = notice }
        }
        controller.focus()
    }

    private func chooseFiles(runtime: ThreadRuntime) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = Chrome.localized("Attach")
        guard panel.runModal() == .OK else { return }
        attach(panel.urls.map(AttachmentSource.file), to: runtime)
    }

    private func toggleFileMention(_ path: String, runtime: ThreadRuntime) {
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let existing = FileMentions.tokens(in: runtime.draft.text) { candidate in
            candidate == cleanPath ? false : nil
        }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range), runtime: runtime)
        } else {
            controller.insertAtSelection("@\(cleanPath)")
        }
        controller.focus()
    }

    private func toggleThreadMention(_ mentionedThread: ChatThread, runtime: ThreadRuntime) {
        let existing = FileMentions.threadTokens(in: runtime.draft.text).filter { $0.mention.threadID == mentionedThread.id }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range), runtime: runtime)
        } else {
            let token = FileMentions.encodeThreadMention(id: mentionedThread.id, title: mentionedThread.displayTitle)
            controller.insertAtSelection(token)
        }
        controller.focus()
    }

    private func removeModelRanges(_ ranges: [NSRange], runtime: ThreadRuntime) {
        for range in ranges.sorted(by: { $0.location > $1.location }) {
            let nsText = runtime.draft.text as NSString
            guard NSMaxRange(range) <= nsText.length else { continue }
            var removal = range
            let after = NSMaxRange(range)
            if after < nsText.length, nsText.character(at: after) == 0x20 {
                removal = NSRange(location: range.location, length: range.length + 1)
            } else if range.location > 0, nsText.character(at: range.location - 1) == 0x20 {
                removal = NSRange(location: range.location - 1, length: range.length + 1)
            }
            controller.replaceCharacters(in: removal, with: "")
        }
    }
}

private struct WorkspaceMainEditorField: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Bindable var runtime: ThreadRuntime
    let controller: ComposerController
    let mentionRoot: String?
    let takesFocusOnAppear: Bool
    let onKey: (ComposerKey) -> Bool
    let onAttach: ([AttachmentSource]) -> Void

    @State private var textHeight: CGFloat = 20

    private static var minHeight: CGFloat { TypeScale.shared.content(20) }
    private static var maxHeight: CGFloat {
        let font = ThemeTypeface.nsFont(size: TypeScale.shared.content(14))
        let line = ceil(font.ascender - font.descender + font.leading)
        return line * 5 + 4
    }

    private var clampedHeight: CGFloat {
        min(max(textHeight, Self.minHeight), Self.maxHeight)
    }

    var body: some View {
        ComposerTextView(
            text: $runtime.draft.text,
            height: $textHeight,
            placeholder: Chrome.localized("What should we work on?"),
            controller: controller,
            onKey: onKey,
            onAttach: onAttach,
            onCursorChange: { _ in },
            takesFocusOnAppear: takesFocusOnAppear,
            mentionRoot: mentionRoot,
            resolveThreadTitle: { [model] id in model.thread(id)?.displayTitle }
        )
        .frame(height: clampedHeight)
        .transaction { $0.animation = nil }
        .frame(height: clampedHeight, alignment: .top)
        .clipped()
        .animation(liveResize.isReshaping ? nil : .smooth(duration: 0.28), value: clampedHeight)
    }
}

private struct WorkspaceMainContextSlot: View {
    let runtime: ThreadRuntime
    let thread: ChatThread
    let workingDirectory: String?
    let fileIndex: FileIndex
    @Binding var isPresented: Bool
    let onAttach: ([URL]) -> Void
    let onChooseFiles: () -> Void
    let onToggleFileMention: (String) -> Void
    let onToggleThreadMention: (ChatThread) -> Void

    var body: some View {
        let draftText = isPresented ? runtime.draft.text : ""
        let attachedNames: Set<String> = isPresented ? Set(runtime.draft.attachments.map(\.name)) : []
        ContextAddButton(isPresented: $isPresented, size: Chrome.capsuleContentHeight, activeCount: 0) {
            ComposerContextPopover(
                currentThreadID: runtime.threadID,
                preferredProjectID: thread.projectID,
                provider: thread.provider,
                workingDirectory: workingDirectory,
                fileIndex: fileIndex,
                activeCommandName: nil,
                isPlanMode: false,
                draftText: draftText,
                attachedNames: attachedNames,
                onAttachURLs: onAttach,
                onChooseFiles: onChooseFiles,
                onToggleFileMention: onToggleFileMention,
                onToggleThreadMention: onToggleThreadMention,
                onSelectCommand: { _ in },
                onTogglePlanMode: {}
            )
        }
    }
}

private struct WorkspaceComposerDraftAttachments: View {
    @Bindable var runtime: ThreadRuntime
    @State private var preview = AttachmentPreviewSlot()

    var body: some View {
        let attachments = runtime.draft.attachments
        if !attachments.isEmpty {
            let slot = preview
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(attachments) { attachment in
                        AttachmentThumbnail(attachment: attachment, size: 48, preview: preview)
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    runtime.draft.attachments.removeAll { $0.id == attachment.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                        .padding(4)
                                }
                                .buttonStyle(.plain)
                                .focusable(false)
                                .offset(x: 6, y: -6)
                                .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Remove %@"), attachment.name)))
                            }
                            .padding(.top, 2)
                            .padding(.trailing, 8)
                    }
                }
                .background {
                    AttachmentAnchorCapture { [weak slot] in slot?.setAnchor($0) }
                }
            }
            .padding(.bottom, 4)
            .onChange(of: attachments) { _, current in
                preview.retire(except: Set(current.map(\.id)))
            }
            .onDisappear { [weak slot] in slot?.close() }
        }
    }
}

private struct WorkspaceMainSendButton: View {
    let runtime: ThreadRuntime
    let isThinking: Bool
    let isDisabled: Bool
    let onSend: () -> Void
    let onStop: () -> Void

    var body: some View {
        let draftEmpty = runtime.draftIsEmpty
        let showsStop = draftEmpty && isThinking
        let isEnabled = !isDisabled && (!draftEmpty || isThinking)

        Button {
            if showsStop {
                onStop()
            } else {
                onSend()
            }
        } label: {
            ZStack {
                glyph("arrow.up", isShown: !showsStop)
                glyph("stop.fill", isShown: showsStop)
            }
            .animation(.smooth(duration: 0.25), value: showsStop)
            .frame(width: 28, height: 28)
            .background(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .circle)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled)
        .padding(.leading, 4)
        .help(Text(verbatim: Chrome.localized(showsStop ? "Stop" : "Send (Return)")))
        .accessibilityLabel(Text(verbatim: Chrome.localized(showsStop ? "Stop" : "Send")))
    }

    private func glyph(_ name: String, isShown: Bool) -> some View {
        Image.themed(name)
            .font(Chrome.iconFont)
            .foregroundStyle(.white)
            .scaleEffect(isShown ? 1 : 0.5)
            .opacity(isShown ? 1 : 0)
    }
}

/// Main-thread model chip restricted to `center.mainProviders`, styled like `ModelEffortButton`.
private struct WorkspaceMainModelButton: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    var compact = false

    @State private var isPresented = false
    @State private var isHovered = false

    private var fallbackName: String {
        thread.model?.trimmed.nilIfEmpty.map { ModelPin(provider: thread.provider, modelID: $0).displayName }
            ?? thread.provider.displayName
    }

    var body: some View {
        let registry = model.providers
        let center = model.workspaces
        let available = Set(registry.availableProviders)
        let readyProviders = center.mainProviders.filter { available.contains($0) }
        let allowedProviders = readyProviders.isEmpty ? center.mainProviders : readyProviders
        let current: ModelOption? = if let modelID = thread.model?.trimmed.nilIfEmpty {
            registry.model(modelID, for: thread.provider)
        } else {
            registry.defaultModel(for: thread.provider)
        }
        let selection: NewThreadModelSelection? = center.mainProviders.contains(thread.provider)
            ? NewThreadModelSelection(
                provider: thread.provider,
                modelID: thread.model?.trimmed.nilIfEmpty ?? current?.id ?? "",
                effort: thread.effort
            )
            : nil
        let initialProvider = readyProviders.contains(thread.provider)
            ? thread.provider
            : (readyProviders.first ?? center.mainProviders.first ?? thread.provider)

        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                ProviderIcon(provider: thread.provider, size: 14)
                if thread.fastMode, current?.supportsFast == true {
                    Image(systemName: "bolt.fill")
                        .font(Chrome.inlineIconFont)
                        .foregroundStyle(.yellow)
                }
                if !compact {
                    Text(verbatim: current?.chipName(for: thread.provider) ?? fallbackName)
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if let effort = shownEffort(of: current) {
                        ModelEffortBadge(effort: effort, isHovered: isHovered)
                    }
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
        }
        .buttonStyle(.chip(active: isPresented))
        .onHover { isHovered = $0 }
        .focusable(false)
        .help(Text(verbatim: helpText(current: current)))
        .accessibilityLabel(Text(verbatim: helpText(current: current)))
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent) {
            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: initialProvider,
                showsAutomaticChoice: false,
                allowedProviders: allowedProviders
            ) { chosen in
                guard let chosen else { return }
                model.stageProviderSwitch(thread.id) {
                    $0.provider = chosen.provider
                    $0.model = chosen.modelID
                    $0.effort = chosen.effort
                }
            }
            .frame(width: 360)
        }
        .task(id: thread.provider) {
            await registry.loadCatalog(thread.provider)
        }
        .onChange(of: isPresented) { _, presented in
            if presented {
                Task { await registry.loadCatalog(thread.provider) }
            }
        }
    }

    private func shownEffort(of current: ModelOption?) -> String? {
        guard let current, !current.efforts.isEmpty else { return nil }
        let clampedEffort = (thread.provider == .minimaxCode || thread.provider == .tivanoCode)
            ? thread.effort.flatMap { current.efforts.contains($0) ? $0 : nil }
            : thread.effort
        return clampedEffort ?? current.defaultEffort ?? ""
    }

    private func helpText(current: ModelOption?) -> String {
        var parts = [current?.shortName ?? fallbackName]
        if let effort = shownEffort(of: current) {
            parts.append(ModelOption.effortTitle(effort))
        }
        parts.append(thread.provider.routeSummary)
        return parts.joined(separator: " · ")
    }
}
