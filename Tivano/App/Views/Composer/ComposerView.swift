import AppKit
import SwiftUI

struct ComposerArea: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chatColumnVisibility) private var columnVisibility
    let runtime: ThreadRuntime
    /// The folder the thread works in, for the `@` file index. Read once by the chat and
    /// handed down, so the composer never observes the project itself.
    let workingDirectory: String?
    /// Floating panels are narrow: the model chip collapses to the provider's icon.
    var compactModelChip: Bool = false
    /// Whether the box takes typing focus as it appears; a floating panel's does not.
    var takesFocusOnAppear = true
    /// Whether the thread's changes tab can rise from the box. The main chat's does; a
    /// floating panel's box never does, since a head's changes land through the lead.
    var showsChanges = true

    @State private var repositoryDirectory: String?
    @MainActor private static var repositoryStatusCache = RecentCache<String, Bool>(limit: 32)

    private var canShowChanges: Bool {
        showsChanges && workingDirectory != nil && repositoryDirectory == workingDirectory
    }

    var body: some View {
        areaContent
            .frame(minWidth: 0, maxWidth: 820)
            .padding(.horizontal, 20)
            .padding(.bottom, 14)
            .frame(minWidth: 0, maxWidth: .infinity)
            .animation(Chrome.panelSlide, value: runtime.approvals.map(\.id))
    }

    private var areaContent: some View {
        VStack(spacing: 12) {
            ThreadDirectoryError(threadID: runtime.threadID)
            VoiceComposerOrb(threadID: runtime.threadID)
            ForEach(runtime.approvals) { request in
                ApprovalCard(request: request, runtime: runtime)
            }
            VStack(alignment: .center, spacing: -ThreadChangesTab.overlap) {
                TabSlot(runtime: runtime)
                    .zIndex(0)
                ComposerView(runtime: runtime, workingDirectory: workingDirectory, compactModelChip: compactModelChip, takesFocusOnAppear: takesFocusOnAppear)
                    .zIndex(1)
            }
            .floatingGlassContainer()
            .background {
                // Remount on reveal to refresh the latest revision once.
                if canShowChanges {
                    ColumnShownChangeStatsRefresh(visibility: columnVisibility, runtime: runtime)
                }
            }
            .task(id: workingDirectory) {
                guard showsChanges, let workingDirectory else {
                    if repositoryDirectory != nil { repositoryDirectory = nil }
                    return
                }
                if let cached = Self.repositoryStatusCache.value(for: workingDirectory) {
                    let resolved = cached ? workingDirectory : nil
                    if repositoryDirectory != resolved { repositoryDirectory = resolved }
                    return
                }
                if repositoryDirectory != nil { repositoryDirectory = nil }
                let isRepository = await Git(workingDirectory).isRepository()
                Self.repositoryStatusCache.insert(isRepository, for: workingDirectory)
                guard !Task.isCancelled else { return }
                let resolved = isRepository ? workingDirectory : nil
                if repositoryDirectory != resolved { repositoryDirectory = resolved }
            }
        }
    }
}

struct ThreadDirectoryError: View {
    @Environment(AppModel.self) private var model
    let threadID: UUID

    private var message: String? {
        guard let thread = model.thread(threadID) else { return nil }
        do {
            let directory = try model.executionDirectory(for: thread)
            return directory.isEmpty ? Chrome.localized("The working directory is unavailable.") : nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        if let message {
            Text(verbatim: message)
                .font(.ui(.callout))
                .foregroundStyle(Chrome.danger)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The tab above the pill: a usage-limit offer, else a pending provider switch, else the queue while
/// any follow-ups are queued. The agent's questions are badges in the conversation now.
/// Reading them here keeps queue changes and question arrivals off the area,
/// whose body watches approvals alone.
private struct TabSlot: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime

    var body: some View {
        // One slot, its tabs stacked on the box's top edge rather than on each
        // other: the tab leaving fades where it stood while the one arriving
        // fades in over it, and the slot's height glides from one to the other.
        // The slot exists only while a tab does, or the stack's overlap would
        // pull an empty slot's box up by that much.
        let limitOffer = model.autoContinue.offer(for: runtime.threadID)
        let hasPendingProviderSwitch = model.thread(runtime.threadID)?.pendingProviderSwitch != nil
        if hasPendingProviderSwitch || limitOffer != nil || !runtime.followUps.isEmpty {
            ZStack(alignment: .bottom) {
                if let limitOffer {
                    UsageLimitTab(threadID: runtime.threadID, offer: limitOffer)
                        .transition(.softAppear)
                } else if hasPendingProviderSwitch {
                    ProviderSwitchTab(threadID: runtime.threadID)
                        .transition(.softAppear)
                } else if !runtime.followUps.isEmpty {
                    FollowUpQueueTab(runtime: runtime)
                        .transition(.softAppear)
                }
            }
        }
    }
}

/// Keeps the changes tab's stats fresh without making the composer area's own body depend
/// on the diff revision. A file-editing tool call bumps that revision several times a turn,
/// and reading it up there re-ran the whole box, tabs and pill included, for each bump.
private struct ChangeStatsRefresh: View {
    let runtime: ThreadRuntime

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .task(id: runtime.diffRevision) { await runtime.refreshChangeStats() }
    }
}

/// Mounts `ChangeStatsRefresh` only while the column is on screen without reading
/// `visibility.isShown` inside `ComposerArea.body`.
private struct ColumnShownChangeStatsRefresh: View {
    let visibility: ChatColumnVisibility
    let runtime: ThreadRuntime

    var body: some View {
        if visibility.isShown {
            ChangeStatsRefresh(runtime: runtime)
        }
    }
}

private struct ColumnVisibilityReaction: ViewModifier {
    let visibility: ChatColumnVisibility
    let action: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: visibility.isShown) { _, shown in
            action(shown)
        }
    }
}

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chatColumnVisibility) private var columnVisibility
    /// Plain reference: the pill itself never binds the draft, so a keystroke only
    /// reaches the text column and the send button's draft reader below.
    let runtime: ThreadRuntime
    let workingDirectory: String?
    /// Floating panels are narrow: the model chip collapses to the provider's icon.
    var compactModelChip: Bool = false
    var takesFocusOnAppear = true

    @State private var controller = ComposerController()
    @State private var hostViewBox = WeakHostViewBox()
    @State private var mentionRegistrationID = UUID()
    @State private var registeredMentionRuntime: ThreadRuntime?
    @State private var suggestions = SuggestionState()
    @State private var suggestionMenuBox = SuggestionMenuBox()
    /// Escape closed the list; the next caret move may open it again.
    @State private var dismissedSuggestions = false
    @State private var historyIndex: Int?
    @State private var showingRecents = false
    @State private var fileIndex = FileIndex()
    /// Why an attach did not take everything it was handed. Shown over the text for a few
    /// seconds: files used to be dropped at the cap with nothing said about it.
    @State private var attachmentNotice: String?

    /// How many files one message carries.
    static let maxAttachments = Storage.attachmentLimit

    var body: some View {
        // Layout only: the resolved thread and help strings are plain values handed down,
        // so neither a keystroke nor a thread write re-evaluates the pill itself.
        let thread = model.thread(runtime.threadID)
        let needsLead = headNeedsLead(for: thread)
        // The text owns the full width; the controls have their own bottom row,
        // so wrapping never reserves an empty column above the buttons.
        VStack(alignment: .leading, spacing: 8) {
            ComposerTextColumn(
                runtime: runtime,
                controller: controller,
                mentionRoot: workingDirectory,
                fallbackPlaceholder: fallbackPlaceholder(for: thread, headNeedsLead: needsLead),
                allowsPrediction: thread != nil && !needsLead,
                takesFocusOnAppear: takesFocusOnAppear,
                attachmentNotice: attachmentNotice,
                onKey: handleKey,
                onAttach: attach,
                onCursorChange: cursorMoved(to:),
                onBlur: blur
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.trailing, 6)

            if let thread {
                ComposerControls(
                    runtime: runtime,
                    thread: thread,
                    workingDirectory: workingDirectory,
                    fileIndex: fileIndex,
                    compact: compactModelChip,
                    headsProvider: headsProvider(thread),
                    showingRecents: $showingRecents,
                    onAttach: { attach($0.map(AttachmentSource.file)) },
                    onChooseFiles: chooseFiles,
                    onToggleFileMention: toggleFileMention,
                    onToggleThreadMention: toggleThreadMention,
                    onSelectCommand: selectCommand,
                    onTogglePlanMode: togglePlanMode,
                    onSend: send
                )
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        // While a turn runs, accent dots flow along the pill's bottom two-fifths, behind
        // the text. They must live inside the glass content: a glass view renders in its
        // own pass above ordinary siblings, so glass as a separate background layer
        // covered the composer instead of sitting under it.
        .background {
            AttachmentAnchorCapture { hostViewBox.view = $0 }
            ComposerWorkingDotsSlot(runtime: runtime)
        }
        .modifier(ComposerSurface())
        .disabled(needsLead)
        // The pill's width glides as the panels take or give room; the text view and the
        // controls move as one with the glass rather than each on their own frame.
        .geometryGroup()
        .onChange(of: suggestions) { _, new in
            if new.isVisible {
                presentSuggestions(new)
            } else {
                controller.hideSuggestions()
            }
        }
        .onAppear { wireInsertMentionHandler() }
        .onDisappear {
            controller.tearDownSuggestions()
            suggestionMenuBox.unbind()
            unwireInsertMentionHandler()
        }
        .onChange(of: runtime.threadID) { _, _ in
            wireInsertMentionHandler()
            controller.hideSuggestions()
            controller.suggestionRefresh?.cancel()
            if suggestions.isVisible { suggestions = SuggestionState() }
            historyIndex = nil
            if attachmentNotice != nil { attachmentNotice = nil }
        }
        // A Local control draftAppend hands this chat's composer the keyboard.
        .onReceive(NotificationCenter.default.publisher(for: .composerFocusRequest)) { note in
            if takesFocusOnAppear, (note.object as? UUID) == runtime.threadID { controller.focus() }
        }
        // The column shown again takes the keyboard back, as it did when it first appeared;
        // one going behind another drops its list. Only the box the column hands the
        // keyboard to takes it: a recycled column builds a new box in the update that shows
        // it, and the box it replaces sees the flip too, already given the new thread. When
        // that one took the keyboard, the new box took it again as it appeared: two
        // input-method activations per switch instead of one.
        .modifier(ColumnVisibilityReaction(visibility: columnVisibility) { shown in
            if shown {
                if takesFocusOnAppear, columnVisibility.ownsKeyboard(controller) {
                    DispatchQueue.main.async {
                        if columnVisibility.isShown, columnVisibility.ownsKeyboard(controller) { controller.focus() }
                    }
                }
            } else {
                controller.hideSuggestions()
            }
        })
        .task(id: commandKey) { await loadCommands() }
        .onChange(of: model.providers.commands[commandKey]) { _, _ in
            if controller.hasFocus { cursorMoved(to: controller.cursorLocation) }
        }
        .onChange(of: model.providers.commandErrors[commandKey]) { _, _ in
            if controller.hasFocus, suggestions.isVisible {
                presentSuggestions(suggestions)
            }
        }
        .onChange(of: suggestions.isVisible) { _, visible in
            if visible, suggestions.kind == .command { Task { await loadCommands() } }
        }
        .onChange(of: workingDirectory) { _, _ in
            controller.suggestionRefresh?.cancel()
            suggestions = SuggestionState()
            fileIndex.reset()
        }
        .modifier(FileIndexPrepareModifier(visibility: columnVisibility, workingDirectory: workingDirectory, fileIndex: fileIndex) {
            if controller.hasFocus { cursorMoved(to: controller.cursorLocation) }
        })
        // The notice says its piece and goes; a second drop restarts the wait.
        .task(id: attachmentNotice) {
            guard attachmentNotice != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(Chrome.panelSlide) { attachmentNotice = nil }
        }
    }

    private struct FileIndexPrepareKey: Equatable {
        let directory: String?
        let isShown: Bool
    }

    private struct FileIndexPrepareModifier: ViewModifier {
        let visibility: ChatColumnVisibility
        let workingDirectory: String?
        let fileIndex: FileIndex
        let onReady: () -> Void

        func body(content: Content) -> some View {
            content.task(id: FileIndexPrepareKey(directory: workingDirectory, isShown: visibility.isShown)) {
                guard visibility.isShown, let workingDirectory else { return }
                await fileIndex.prepare(workingDirectory)
                guard !Task.isCancelled else { return }
                onReady()
            }
        }
    }

    private func wireInsertMentionHandler() {
        if let previous = registeredMentionRuntime, previous !== runtime {
            previous.unregisterInsertMentionHandler(id: mentionRegistrationID)
        }
        registeredMentionRuntime = runtime
        let controller = self.controller
        runtime.registerInsertMentionHandler(
            id: mentionRegistrationID,
            isPreferred: { [weak controller] in controller?.isInKeyWindow == true },
            handler: { [weak controller] path in
                controller?.insertAtSelection("@\(path)")
                controller?.focus()
            }
        )
    }

    private func unwireInsertMentionHandler() {
        registeredMentionRuntime?.unregisterInsertMentionHandler(id: mentionRegistrationID)
        runtime.unregisterInsertMentionHandler(id: mentionRegistrationID)
        registeredMentionRuntime = nil
    }

    private func blur() {
        // Clicking a row focuses the popover; only dismiss when
        // focus truly left both the text and the suggestions.
        if !controller.isClickInsideSuggestions() {
            // A search still under way for the last keystroke would put
            // the popover back over a field that no longer has focus.
            controller.suggestionRefresh?.cancel()
            suggestions = SuggestionState()
        }
    }

    /// Updates the token-anchored suggestions popover without replacing its hosting controller's root view.
    private func presentSuggestions(_ state: SuggestionState) {
        suggestionMenuBox.suggestions = state
        suggestionMenuBox.commandError = state.kind == .command ? model.providers.commandErrors[commandKey] : nil
        suggestionMenuBox.onSelect = { index in suggestions.selected = index }
        suggestionMenuBox.onPick = { item in pick(item) }
        suggestionMenuBox.onSelectFilter = { filter in
            guard suggestions.kind == .file, suggestions.filter != filter else { return }
            suggestions.filter = filter
            suggestions.selected = 0
            controller.suggestionRefresh?.cancel()
            controller.suggestionRefresh = Task { @MainActor in
                await refreshSuggestions(cursor: controller.cursorLocation)
            }
            controller.focus()
        }
        suggestionMenuBox.onRetryCommands = { Task { await loadCommands(force: true) } }
        controller.showSuggestions(
            itemCount: state.items.count,
            tokenModelOffset: state.range.location,
            onSize: { suggestionMenuBox.size = $0 }
        ) {
            SuggestionMenuView(box: suggestionMenuBox)
        }
    }

    private var commandKey: String {
        guard let thread = model.thread(runtime.threadID), let workingDirectory else { return "" }
        return ProviderRegistry.commandKey(thread.provider, directory: workingDirectory)
    }

    private func loadCommands(force: Bool = false) async {
        guard let thread = model.thread(runtime.threadID), let workingDirectory else { return }
        await model.providers.loadCommands(thread.provider, directory: workingDirectory, force: force)
        if controller.hasFocus { cursorMoved(to: controller.cursorLocation) }
    }

    private var headNeedsLead: Bool {
        headNeedsLead(for: model.thread(runtime.threadID))
    }

    private func headNeedsLead(for thread: ChatThread?) -> Bool {
        guard let thread, thread.hydra?.isFinished == true else { return false }
        return model.hydraHeadIsInOpenJob(thread)
    }

    private var showsPrediction: Bool {
        model.settings.isPromptPredictionsEnabled && !(runtime.promptPrediction?.isEmpty ?? true)
            && !headNeedsLead && runtime.draft.isEmpty && runtime.draft.quotes.isEmpty
    }

    private func fallbackPlaceholder(for thread: ChatThread?, headNeedsLead: Bool) -> String {
        guard let thread else { return "" }
        if headNeedsLead { return Chrome.localized("Ask the lead to send this sub-agent back") }
        if thread.interactionMode == .plan { return Chrome.localized("Describe what you want to plan") }
        if model.hydraIsOn(thread) {
            return String(format: Chrome.localized("Ask %@ for anything; the lead decides what to do itself and what to delegate"), thread.provider.displayName)
        }
        return String(format: Chrome.localized("Ask %@ to build, fix or explain. @ for files & chats, / for skills"), thread.provider.displayName)
    }

    /// The pair's heads provider when it differs from the lead's, so the usage popover
    /// can show both plans' limits at once. Nil keeps it to the chat's own provider.
    private func headsProvider(_ thread: ChatThread) -> ProviderKind? {
        guard model.hydraIsOn(thread), let pair = model.hydraPair(for: thread) else { return nil }
        let heads = model.hydraHeadsProvider(of: pair)
        return heads == thread.provider ? nil : heads
    }

    // MARK: - Keys

    private func handleKey(_ key: ComposerKey) -> Bool {
        if suggestions.isVisible {
            switch key {
            case .up:
                if !suggestions.items.isEmpty {
                    suggestions.selected = max(0, suggestions.selected - 1)
                }
                return true
            case .down:
                if !suggestions.items.isEmpty {
                    suggestions.selected = min(suggestions.items.count - 1, suggestions.selected + 1)
                }
                return true
            case .tab:
                if suggestions.kind == .file {
                    suggestions.filter = suggestions.filter.next
                    suggestions.selected = 0
                    controller.suggestionRefresh?.cancel()
                    controller.suggestionRefresh = Task { @MainActor in
                        await refreshSuggestions(cursor: controller.cursorLocation)
                    }
                    return true
                }
                if suggestions.items.indices.contains(suggestions.selected) {
                    pick(suggestions.items[suggestions.selected])
                }
                return true
            case .submit, .steer:
                if suggestions.items.indices.contains(suggestions.selected) {
                    pick(suggestions.items[suggestions.selected])
                }
                return true
            case .escape:
                dismissedSuggestions = true
                suggestions = SuggestionState()
                return true
            case .deleteAtStart, .right:
                return false
            }
        }
        switch key {
        case .submit:
            send()
            return true
        case .steer:
            return true
        case .up:
            return recall(older: true)
        case .down:
            return recall(older: false)
        case .escape:
            // A running turn is stopped and taken back, its words returning to the box; with
            // nothing running, the panels go the way ⌘J and ⌘D take them.
            if runtime.isRunning {
                runtime.takeBackRunningTurn()
            } else if runtime.isTerminalVisible {
                runtime.isTerminalVisible = false
            } else if runtime.isChestOpen {
                runtime.isChestOpen = false
            } else if showsPrediction {
                runtime.promptPrediction = nil
            } else {
                return false
            }
            return true
        case .tab, .right:
            if showsPrediction, let prediction = runtime.promptPrediction {
                runtime.draft.text = prediction
                runtime.promptPrediction = nil
                return true
            }
            return false
        case .deleteAtStart:
            if runtime.draft.command != nil {
                withAnimation(Chrome.panelSlide) { runtime.draft.command = nil }
                return true
            }
            if !runtime.draft.quotes.isEmpty {
                withAnimation(Chrome.panelSlide) { _ = runtime.draft.quotes.removeLast() }
                return true
            }
            return false
        }
    }

    private func send() {
        controller.commitPendingText()
        guard !headNeedsLead, !runtime.draft.isEmpty else { return }
        runtime.promptPrediction = nil
        historyIndex = nil
        suggestions = SuggestionState()
        if runtime.isRunning {
            // Return while the turn runs stops it and sends right away. With heads at
            // work it queues instead (a head takes it, or it waits for the lead): the
            // heads run inside the lead's session, and a stop would kill them.
            runtime.interruptAndSend()
        } else {
            runtime.send()
        }
        if runtime.draft.isEmpty {
            controller.clearUndoHistory()
        }
    }

    private func recall(older: Bool) -> Bool {
        let prompts = runtime.sentPrompts.filter { !$0.isEmpty }
        guard !prompts.isEmpty, runtime.draft.attachments.isEmpty else { return false }
        let text = runtime.draft.text
        let recalledIndex = historyIndex.flatMap { prompts.indices.contains($0) && prompts[$0] == text ? $0 : nil }
        guard text.isEmpty || recalledIndex != nil else { return false }
        runtime.promptPrediction = nil
        if older {
            let next = (recalledIndex ?? prompts.count) - 1
            guard next >= 0 else { return true }
            historyIndex = next
            runtime.draft.text = prompts[next]
        } else {
            guard let index = recalledIndex else { return false }
            if index + 1 < prompts.count {
                historyIndex = index + 1
                runtime.draft.text = prompts[index + 1]
            } else {
                historyIndex = nil
                runtime.draft.text = ""
            }
        }
        return true
    }

    // MARK: - Suggestions

    /// One refresh per keystroke. The text view reports a keystroke twice, as the change and
    /// as the caret's move, and each report scored the whole file index; the earlier refresh
    /// is dropped and the one that runs reads the caret where it is then.
    private func cursorMoved(to _: Int) {
        dismissedSuggestions = false
        if !runtime.draft.text.isEmpty { runtime.warmSession() }
        controller.suggestionRefresh?.cancel()
        controller.suggestionRefresh = Task { @MainActor in
            guard !dismissedSuggestions else { return }
            await refreshSuggestions(cursor: controller.cursorLocation)
        }
    }

    private func refreshSuggestions(cursor: Int) async {
        let text = runtime.draft.text as NSString
        guard cursor > 0, cursor <= text.length else {
            if suggestions.isVisible { suggestions = SuggestionState() }
            return
        }
        let scan = controller.mentionScan(upToModelOffset: cursor)
        guard !scan.endsAtCursor else {
            if suggestions.isVisible { suggestions = SuggestionState() }
            return
        }
        let floor = max(0, scan.lastMentionEnd)
        var start = cursor
        while start > floor {
            let character = text.character(at: start - 1)
            if character == 0x20 || character == 0x0A || character == 0x09 { break }
            start -= 1
        }
        let range = NSRange(location: start, length: cursor - start)
        let word = text.substring(with: range)
        var kind = SuggestionState.Kind.file
        var activeFilter: SuggestionState.MentionFilter = .all
        var items: [Suggestion] = []
        if word.hasPrefix("@") {
            let query = String(word.dropFirst())
            activeFilter = (suggestions.kind == .file && suggestions.range.location == range.location)
                ? suggestions.filter
                : .all
            let currentThreadID = runtime.threadID
            let preferredProjectID = model.thread(currentThreadID)?.projectID
            let shouldSearchFiles = workingDirectory != nil && activeFilter != .chats
            let shouldSearchChats = activeFilter != .files

            async let filePathsTask: [String] = shouldSearchFiles
                ? fileIndex.search(query, limit: 12)
                : []
            async let threadsTask: [(thread: ChatThread, detail: String)] = shouldSearchChats
                ? ComposerContextPopover.matchingThreads(
                    query: query,
                    in: model,
                    excluding: currentThreadID,
                    preferredProjectID: preferredProjectID,
                    limit: activeFilter == .chats ? 16 : 12
                )
                : []

            let (paths, threads) = await (filePathsTask, threadsTask)
            // The caret moved on while the index was searched: the newer keystroke's refresh
            // is under way, and this answer is for a word that is gone.
            guard !Task.isCancelled else { return }

            let fileItems: [Suggestion] = paths.map { path in
                let parent = FileMentions.parentDirectory(for: path)
                if path.hasSuffix("/") {
                    let bare = String(path.dropLast())
                    return Suggestion(
                        value: "@\(bare) ",
                        title: (bare as NSString).lastPathComponent,
                        detail: parent,
                        symbol: "folder",
                        detailTruncation: .middle,
                        tooltip: path
                    )
                }
                return Suggestion(
                    value: "@\(path) ",
                    title: (path as NSString).lastPathComponent,
                    detail: parent,
                    symbol: "doc",
                    detailTruncation: .middle,
                    tooltip: path
                )
            }
            let chatItems: [Suggestion] = threads.map { entry in
                Suggestion(
                    value: FileMentions.encodeThreadMention(id: entry.thread.id, title: entry.thread.displayTitle) + " ",
                    title: entry.thread.displayTitle,
                    detail: entry.detail,
                    symbol: "bubble.left"
                )
            }
            items = fileItems + chatItems
        } else if word.hasPrefix("/") {
            kind = .command
            let trailingText = cursor < text.length
                ? text.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let hasOtherText = start > 0 || !trailingText.isEmpty
            items = commandSuggestions(matching: String(word.dropFirst()), includeCompact: !hasOtherText)
        }
        let keepEmptyFiltered = kind == .file && activeFilter != .all && word.hasPrefix("@")
        guard !items.isEmpty || keepEmptyFiltered else {
            if suggestions.isVisible { suggestions = SuggestionState() }
            return
        }
        let selected = items.isEmpty
            ? 0
            : (suggestions.range.location == range.location ? min(suggestions.selected, items.count - 1) : 0)
        suggestions = SuggestionState(kind: kind, filter: activeFilter, range: range, items: items, selected: selected)
    }

    private func commandSuggestions(matching query: String, includeCompact: Bool = true) -> [Suggestion] {
        guard let thread = model.thread(runtime.threadID) else { return [] }
        var commands = [SlashCommand(name: "plan", detail: "Turn plan mode on or off", isBuiltIn: true)]
        if includeCompact && thread.provider.supportsCompact {
            commands.append(SlashCommand(name: "compact", detail: "Summarize the conversation to free up context", isBuiltIn: true))
        }
        commands += model.providers.commands[commandKey] ?? []
        return SlashCommand.suggestions(commands, matching: query, recent: model.providers.recentCommands[thread.provider.rawValue] ?? []).map { command in
            Suggestion(value: "/\(command.name) ", title: "/\(command.name)", detail: command.detail, symbol: command.isBuiltIn ? "command" : "sparkles", command: command)
        }
    }

    private func pick(_ suggestion: Suggestion) {
        let range = suggestions.range
        let wasCommand = suggestions.kind == .command
        suggestions = SuggestionState()
        if wasCommand, let c = suggestion.command {
            var removalRange = range
            let nsText = runtime.draft.text as NSString
            let afterIndex = NSMaxRange(range)
            if range.location > 0,
               range.location <= nsText.length,
               nsText.character(at: range.location - 1) == 0x20,
               afterIndex >= nsText.length || nsText.character(at: afterIndex) == 0x20 {
                removalRange = NSRange(location: range.location - 1, length: range.length + 1)
            }
            controller.replaceCharacters(in: removalRange, with: "")
            if c.isBuiltIn && c.name == "plan" {
                togglePlanMode()
            } else {
                withAnimation(Chrome.panelSlide) {
                    runtime.draft.command = DraftCommand(name: c.name, detail: c.detail, isBuiltIn: c.isBuiltIn)
                }
            }
            controller.focus()
            return
        }
        controller.replaceCharacters(in: range, with: suggestion.value)
        controller.focus()
    }

    // MARK: - Context Chest Actions

    private func toggleFileMention(_ path: String) {
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let existing = FileMentions.tokens(in: runtime.draft.text) { candidate in
            candidate == cleanPath ? false : nil
        }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range))
        } else {
            controller.insertAtSelection("@\(cleanPath)")
        }
    }

    private func toggleThreadMention(_ mentionedThread: ChatThread) {
        let existing = FileMentions.threadTokens(in: runtime.draft.text).filter { $0.mention.threadID == mentionedThread.id }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range))
        } else {
            let token = FileMentions.encodeThreadMention(id: mentionedThread.id, title: mentionedThread.displayTitle)
            controller.insertAtSelection(token)
        }
    }

    private func removeModelRanges(_ ranges: [NSRange]) {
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

    private func selectCommand(_ command: SlashCommand?) {
        withAnimation(Chrome.panelSlide) {
            runtime.draft.command = command.map {
                DraftCommand(name: $0.name, detail: $0.detail, isBuiltIn: $0.isBuiltIn)
            }
        }
        controller.focus()
    }

    private func togglePlanMode() {
        if runtime.draft.command?.name == "plan" {
            withAnimation(Chrome.panelSlide) { runtime.draft.command = nil }
        }
        model.updateThread(runtime.threadID) {
            $0.interactionMode = $0.interactionMode == .plan ? .build : .plan
        }
        controller.focus()
    }

    // MARK: - Attachments

    /// Files and images go through `Storage.attach`: the slots are counted here, the
    /// copies and transcodes run off the main actor, and what lands past the cap is said.
    private func attach(_ sources: [AttachmentSource]) {
        let room = max(0, Self.maxAttachments - runtime.draft.attachments.count)
        let dropped = sources.count - min(sources.count, room)
        Storage.attach(sources, to: Bindable(runtime).draft.attachments)
        if dropped > 0 {
            let isImage = sources.count == 1 && { if case .image = sources[0] { return true }; return false }()
            note(isImage
                ? String(format: Chrome.localized("The image was left out: a message holds %d attachments"), Self.maxAttachments)
                : dropped == 1
                    ? String(format: Chrome.localized("One file was left out: a message holds %d attachments"), Self.maxAttachments)
                    : String(format: Chrome.localized("%d files were left out: a message holds %d attachments"), dropped, Self.maxAttachments))
        }
        controller.focus()
    }

    private func note(_ message: String) {
        withAnimation(Chrome.panelSlide) { attachmentNotice = message }
    }

    private var hostWindow: NSWindow? {
        if let window = hostViewBox.view?.window {
            return window
        }
        var current = NSApp.currentEvent?.window ?? NSApp.keyWindow
        while let parent = current?.parent {
            current = parent
        }
        return current
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = Chrome.localized("Attach")
        if let hostWindow, hostWindow.isNonActivatingFloatingPanel {
            FloatingOrbController.shared.beginPodFilePicker()
            panel.beginSheetModal(for: hostWindow) { response in
                defer { FloatingOrbController.shared.endPodFilePicker() }
                guard response == .OK else { return }
                attach(panel.urls.map(AttachmentSource.file))
            }
            return
        }
        guard panel.runModal() == .OK else { return }
        attach(panel.urls.map(AttachmentSource.file))
    }
}

@MainActor
private final class WeakHostViewBox {
    weak var view: NSView?
}

// MARK: - Pill

/// The pill's full-width text area: the attachment strip, the notice and the text view. It owns the
/// draft-text binding and the growth math, so a keystroke never reaches the pill itself.
private struct ComposerTextColumn: View {
    let runtime: ThreadRuntime
    let controller: ComposerController
    let mentionRoot: String?
    let fallbackPlaceholder: String
    let allowsPrediction: Bool
    let takesFocusOnAppear: Bool
    let attachmentNotice: String?
    let onKey: (ComposerKey) -> Bool
    let onAttach: ([AttachmentSource]) -> Void
    let onCursorChange: (Int) -> Void
    let onBlur: () -> Void

    var body: some View {
        // Spacing 0 and the strip carries its own gap: the strip reads the draft
        // itself, so it stays a zero-height subview while there is nothing attached
        // and the composer never has to look at the draft to decide whether to
        // stack it. Reading the draft here would re-render the text view on every
        // keystroke, since text and attachments are one observable property.
        VStack(alignment: .leading, spacing: 0) {
            DraftChips(runtime: runtime)
            DraftAttachments(runtime: runtime)
            if let attachmentNotice {
                Text(verbatim: attachmentNotice)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.warning)
                    .lineLimit(1)
                    .padding(.bottom, 6)
                    .transition(.softAppear)
            }
            ComposerEditorField(
                runtime: runtime,
                controller: controller,
                mentionRoot: mentionRoot,
                fallbackPlaceholder: fallbackPlaceholder,
                allowsPrediction: allowsPrediction,
                takesFocusOnAppear: takesFocusOnAppear,
                onKey: onKey,
                onAttach: onAttach,
                onCursorChange: onCursorChange,
                onBlur: onBlur
            )
        }
    }
}

/// Hosts the text view and resolves draft-dependent prediction placeholders inside its
/// own body so keystrokes never re-evaluate `ComposerView` or `ComposerControls`.
private struct ComposerEditorField: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Bindable var runtime: ThreadRuntime
    let controller: ComposerController
    let mentionRoot: String?
    let fallbackPlaceholder: String
    let allowsPrediction: Bool
    let takesFocusOnAppear: Bool
    let onKey: (ComposerKey) -> Bool
    let onAttach: ([AttachmentSource]) -> Void
    let onCursorChange: (Int) -> Void
    let onBlur: () -> Void

    @State private var textHeight: CGFloat = 20

    private static var minComposerHeight: CGFloat { TypeScale.shared.content(20) }
    private static let maxComposerLines = 5
    private static var maxComposerHeight: CGFloat {
        let font = ThemeTypeface.nsFont(size: TypeScale.shared.content(14))
        let line = ceil(font.ascender - font.descender + font.leading)
        // Matches ComposerTextView's textContainerInset.height * 2.
        return line * CGFloat(maxComposerLines) + 4
    }

    private var composerHeight: CGFloat {
        min(max(textHeight, Self.minComposerHeight), Self.maxComposerHeight)
    }

    var body: some View {
        let showsPrediction = allowsPrediction
            && model.settings.isPromptPredictionsEnabled
            && !(runtime.promptPrediction?.isEmpty ?? true)
            && runtime.draft.isEmpty
            && runtime.draft.quotes.isEmpty
        let placeholder = showsPrediction ? (runtime.promptPrediction ?? fallbackPlaceholder) : fallbackPlaceholder
        let placeholderHint = showsPrediction ? Chrome.localized("Press Tab to accept") : ""
        ComposerTextView(
            text: $runtime.draft.text,
            height: $textHeight,
            placeholder: placeholder,
            placeholderHint: placeholderHint,
            controller: controller,
            onKey: onKey,
            onAttach: onAttach,
            onCursorChange: onCursorChange,
            onBlur: onBlur,
            takesFocusOnAppear: takesFocusOnAppear,
            mentionRoot: mentionRoot,
            resolveThreadTitle: { [model] id in model.thread(id)?.displayTitle }
        )
        // The text view itself takes its new height at once, so it lays out
        // every line with nothing to scroll; only the clip around it grows
        // and shrinks. Animating the scroll view's own frame made AppKit
        // scroll the caret into a too-short view and then snap back.
        .frame(height: composerHeight)
        .transaction { $0.animation = nil }
        .frame(height: composerHeight, alignment: .top)
        .clipped()
        // While the window is being dragged the box's height follows the rewrap at once; a spring restarted per frame lagged it behind the window.
        .animation(liveResize.isReshaping ? nil : .smooth(duration: 0.28), value: composerHeight)
    }
}

/// The pill's bottom controls: the model chip on the left; permissions, the context trigger,
/// the context ring, voice and send on the right. It takes the resolved thread and help values
/// as plain values, so a thread write repaints the controls without reaching the pill or the text.
private struct ComposerControls: View {
    let runtime: ThreadRuntime
    let thread: ChatThread
    let workingDirectory: String?
    let fileIndex: FileIndex
    let compact: Bool
    let headsProvider: ProviderKind?
    @Binding var showingRecents: Bool
    let onAttach: ([URL]) -> Void
    let onChooseFiles: () -> Void
    let onToggleFileMention: (String) -> Void
    let onToggleThreadMention: (ChatThread) -> Void
    let onSelectCommand: (SlashCommand?) -> Void
    let onTogglePlanMode: () -> Void
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            ViewThatFits(in: .horizontal) {
                ModelEffortSlot(runtime: runtime, thread: thread, compact: compact)
                    .fixedSize()
                if !compact {
                    ModelEffortSlot(runtime: runtime, thread: thread, compact: true)
                        .fixedSize()
                }
            }
            // The full chip can replace the icon while the box is still widening beside a closing
            // panel. Animated, its layers start about a line off and glide in, and the icon and
            // the badge's box have been seen stuck at such an offset, away from their text.
            .transaction { $0.animation = nil }
            Spacer(minLength: 8)
            PermissionMenu(thread: thread, compact: compact)
                .fixedSize()
            ContextAddSlot(
                runtime: runtime,
                thread: thread,
                workingDirectory: workingDirectory,
                fileIndex: fileIndex,
                isPresented: $showingRecents,
                onAttach: onAttach,
                onChooseFiles: onChooseFiles,
                onToggleFileMention: onToggleFileMention,
                onToggleThreadMention: onToggleThreadMention,
                onSelectCommand: onSelectCommand,
                onTogglePlanMode: onTogglePlanMode
            )
            // A floating panel's box (compact chip) leaves the ring out: a head's context
            // is not what the panel is for, and the row is short of room as it is.
            if !compact {
                ContextMeter(runtime: runtime, provider: thread.provider, modelID: thread.model, headsProvider: headsProvider)
            }
            VoiceComposerButton(thread: thread)
            SendButton(runtime: runtime, send: onSend)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Observes `runtime.draft` only while the context popover is open so keystrokes
/// never repaint `ComposerControls` or `ContextAddSlot` while the popover is closed.
/// Passes `activeCount: 0` because the main composer already renders active chips
/// and attachments directly above the editor.
private struct ContextAddSlot: View {
    let runtime: ThreadRuntime
    let thread: ChatThread
    let workingDirectory: String?
    let fileIndex: FileIndex
    @Binding var isPresented: Bool
    let onAttach: ([URL]) -> Void
    let onChooseFiles: () -> Void
    let onToggleFileMention: (String) -> Void
    let onToggleThreadMention: (ChatThread) -> Void
    let onSelectCommand: (SlashCommand?) -> Void
    let onTogglePlanMode: () -> Void

    var body: some View {
        let draftText = isPresented ? runtime.draft.text : ""
        let activeCommandName = isPresented ? runtime.draft.command?.name : nil
        let attachedNames: Set<String> = isPresented ? Set(runtime.draft.attachments.map(\.name)) : []
        ContextAddButton(isPresented: $isPresented, size: Chrome.capsuleContentHeight, activeCount: 0) {
            ComposerContextPopover(
                currentThreadID: runtime.threadID,
                preferredProjectID: thread.projectID,
                provider: thread.provider,
                workingDirectory: workingDirectory,
                fileIndex: fileIndex,
                activeCommandName: activeCommandName,
                isPlanMode: thread.interactionMode == .plan,
                draftText: draftText,
                attachedNames: attachedNames,
                onAttachURLs: onAttach,
                onChooseFiles: onChooseFiles,
                onToggleFileMention: onToggleFileMention,
                onToggleThreadMention: onToggleThreadMention,
                onSelectCommand: onSelectCommand,
                onTogglePlanMode: onTogglePlanMode
            )
        }
    }
}

private struct PermissionMenu: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    var compact: Bool = false

    @State private var isPresented = false

    private static var symbolFont: Font {
        .ui(size: TypeScale.stockPointSize(.callout) + 1.5, weight: .semibold)
    }

    private static var symbolFrameSize: CGFloat {
        TypeScale.shared.ui(14)
    }

    var body: some View {
        let runtimeMode = thread.provider.supported(thread.runtimeMode)
        Button {
            isPresented.toggle()
        } label: {
            if compact {
                Image(systemName: runtimeMode.symbol)
                    .font(Self.symbolFont)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: runtimeMode.symbol)
                        .font(Self.symbolFont)
                        .frame(width: Self.symbolFrameSize, height: Self.symbolFrameSize)
                    Text(verbatim: Chrome.localized(runtimeMode.title))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
        }
        .buttonStyle(compact ? .iconChip(active: isPresented) : .chip(active: isPresented))
        .focusable(false)
        .help(Text(verbatim: "\(Chrome.localized(runtimeMode.title)) · \(Chrome.localized(runtimeMode.summary))"))
        .accessibilityLabel(Text("Permissions"))
        .accessibilityValue(Text(verbatim: Chrome.localized(runtimeMode.title)))
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom) {
            PopoverMenu {
                PopoverSectionHeader("Permissions")
                ForEach(RuntimeMode.allCases.filter { thread.provider.supports($0) }) { mode in
                    PopoverItem(mode.title, symbol: mode.symbol, isChecked: runtimeMode == mode) {
                        model.updateThread(thread.id) { $0.runtimeMode = $0.provider.supported(mode) }
                        isPresented = false
                    }
                }
            }
        }
    }
}

/// The working dots behind the text. Reading `isRunning` here keeps the pill's body
/// off the run flag, so starting and stopping a turn repaints the dots alone.
private struct ComposerWorkingDotsSlot: View {
    let runtime: ThreadRuntime

    var body: some View {
        if runtime.isRunning {
            ComposerWorkingDots()
                .frame(height: 24)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .clipShape(.rect(cornerRadius: 22, style: .continuous))
                .transition(.opacity.animation(.easeInOut(duration: 0.4)))
        }
    }
}

// MARK: - Controls

/// The model and effort chip. It reads the thread's turns itself rather than taking a flag
/// from the composer: a turn record is rewritten several times per turn (its checkpoints,
/// its anchor, its diff), and the composer would re-render whole for each of them.
private struct ModelEffortSlot: View {
    let runtime: ThreadRuntime
    let thread: ChatThread
    let compact: Bool

    var body: some View {
        ModelEffortButton(thread: thread, hasHistory: !runtime.turns.isEmpty, compact: compact)
    }
}

/// The context ring. Clicking it opens the context window and whatever else the provider
/// reports: its plan's usage limits, or a pay-as-you-go key's remaining credits.
///
/// Usage is read here rather than handed down, so a usage report repaints the ring alone.
private struct ContextMeter: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let provider: ProviderKind
    let modelID: String?
    let headsProvider: ProviderKind?

    @State private var isPresented = false

    var body: some View {
        let usage = runtime.usage
        let fraction = usage?.fraction
        let activeModel = modelID ?? runtime.thread?.model
        let endpoints = model.settings.byokEndpoints
        // A key with credit behind it has something to show from the first turn, before any
        // usage has been reported, so the ring is not waiting on a context window to exist.
        let hasCredits = CreditsReader.exposesCredits(provider, model: activeModel, endpoints: endpoints)
            && hasCreditsKey(for: provider, model: activeModel, endpoints: endpoints)
        let exposesLimits = PlanLimitsReader.exposesLimits(provider, model: activeModel, endpoints: endpoints)
        let piUsage = provider == .pi ? runtime.piUsage : nil
        let hasPiUsage = piUsage?.hasDisplayableData == true
        let hasPiSessionSpend = provider == .pi && runtime.sessionTokenSpendTotal > 0
        if fraction != nil || exposesLimits || hasCredits || (provider == .pi && (runtime.piUsage?.hasDisplayableData == true || runtime.sessionTokenSpendTotal > 0)) {
            Button {
                isPresented.toggle()
            } label: {
                ZStack {
                    Circle()
                        .stroke(.quaternary, lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: min(max(fraction ?? 0, 0), 1))
                        .stroke((fraction ?? 0) > 0.85 ? AnyShapeStyle(Chrome.warning) : AnyShapeStyle(.tint), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 15, height: 15)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(Text(verbatim: helpText(fraction: fraction, hasCredits: hasCredits, piUsage: piUsage, hasPiUsage: hasPiUsage, hasPiSessionSpend: hasPiSessionSpend)))
            .accessibilityLabel(Text(verbatim: label(fraction: fraction, hasCredits: hasCredits, piUsage: piUsage, hasPiUsage: hasPiUsage, hasPiSessionSpend: hasPiSessionSpend)))
            // The ring is the only reading of the context window on screen, so the number
            // behind it is spoken rather than left to the tooltip.
            .accessibilityValue(Text(verbatim: fraction.map { String(format: Chrome.localized("%d%% of the context window used"), ContextUsage.percent($0)) } ?? ""))
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Usage")
                            .font(.ui(.callout, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                        Spacer(minLength: 8)
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 16)
                    UsagePanel(usage: usage, provider: provider, modelID: activeModel, headsProvider: headsProvider, threadID: runtime.thread?.id, runtime: runtime)
                }
                .presentedChrome()
            }
        }
    }

    private func hasCreditsKey(for provider: ProviderKind, model activeModel: String?, endpoints: [BYOKEndpoint]) -> Bool {
        if let preset = CreditsReader.creditsPreset(for: provider, model: activeModel, endpoints: endpoints) {
            return !model.settings.presetAPIKey(preset).isEmpty
        }
        return model.settings.hasAPIKey(for: provider)
    }

    private func fallbackLabel(hasCredits: Bool, piUsage: PiUsageSnapshot?, hasPiUsage: Bool, hasPiSessionSpend: Bool) -> String {
        if hasPiUsage, let piUsage {
            let hasLimits = piUsage.limits.map { !$0.windows.isEmpty || $0.problem != nil } ?? false
            if hasLimits { return Chrome.localized("Usage limits") }
            if piUsage.credits != nil { return Chrome.localized("Remaining credits") }
        }
        if hasCredits { return Chrome.localized("Remaining credits") }
        if hasPiSessionSpend { return Chrome.localized("Session usage") }
        return Chrome.localized("Usage limits")
    }

    private func helpText(fraction: Double?, hasCredits: Bool, piUsage: PiUsageSnapshot?, hasPiUsage: Bool, hasPiSessionSpend: Bool) -> String {
        if let fraction { return String(format: Chrome.localized("%d%% of the context window used"), ContextUsage.percent(fraction)) }
        return fallbackLabel(hasCredits: hasCredits, piUsage: piUsage, hasPiUsage: hasPiUsage, hasPiSessionSpend: hasPiSessionSpend)
    }

    private func label(fraction: Double?, hasCredits: Bool, piUsage: PiUsageSnapshot?, hasPiUsage: Bool, hasPiSessionSpend: Bool) -> String {
        if fraction != nil { return Chrome.localized("Context window") }
        return fallbackLabel(hasCredits: hasCredits, piUsage: piUsage, hasPiUsage: hasPiUsage, hasPiSessionSpend: hasPiSessionSpend)
    }
}

private struct SendButton: View {
    let runtime: ThreadRuntime
    let send: () -> Void

    var body: some View {
        SendRunState(runtime: runtime, send: send)
    }
}

/// The send/run state reader: watches `isRunning` and heads state, so starting and
/// stopping a turn repaint the button without ever looking at the draft text.
private struct SendRunState: View {
    let runtime: ThreadRuntime
    let send: () -> Void

    var body: some View {
        let isRunning = runtime.isRunning
        let headsWorking = isRunning && runtime.hasWorkingHeads
        // The queue tail of the idle help depends on heads working, which this reader
        // already watches; the empty state comes from the child below alone.
        SendDraftState(runtime: runtime, isRunning: isRunning, headsWorking: headsWorking, send: send)
    }
}

/// The draft-empty reader: watches `draftIsEmpty` alone, so only an empty/non-empty
/// transition repaints the button without re-running the heads state or help text above it.
private struct SendDraftState: View {
    let runtime: ThreadRuntime
    let isRunning: Bool
    let headsWorking: Bool
    let send: () -> Void

    var body: some View {
        let draftEmpty = runtime.draftIsEmpty
        let isEnabled = isRunning || !draftEmpty
        Button {
            if isRunning { runtime.interrupt() } else { send() }
        } label: {
            // Two still symbols trading places. The symbol-replace effect redraws one at a new
            // size every frame, and each redraw made the main thread wait for the window server:
            // whole frames of it, right as a message is sent.
            ZStack {
                glyph("arrow.up", isShown: !isRunning)
                glyph("stop.fill", isShown: isRunning)
            }
                .animation(.smooth(duration: 0.25), value: isRunning)
                .frame(width: 28, height: 28)
                .background(isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .circle)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!isEnabled || runtime.isReverting)
        .padding(.leading, 4)
        .help(Text(verbatim: helpText(isRunning: isRunning, headsWorking: headsWorking)))
        .accessibilityLabel(Text(verbatim: isRunning ? Chrome.localized("Stop") : Chrome.localized("Send")))
    }

    private func glyph(_ name: String, isShown: Bool) -> some View {
        Image.themed(name)
            .font(Chrome.iconFont)
            .foregroundStyle(.white)
            .scaleEffect(isShown ? 1 : 0.5)
            .opacity(isShown ? 1 : 0)
    }

    private func helpText(isRunning: Bool, headsWorking: Bool) -> String {
        if isRunning {
            // Return does not steer while heads work, it queues: the help says where the
            // message lands rather than promising a stop that never comes.
            if headsWorking {
                return Chrome.localized("Sub-agents are at work: your message waits for the lead")
            }
            return [Chrome.localized("Stop"), Chrome.localized("Return steers")].joined(separator: " · ")
        }
        return Chrome.localized("Send (Return)")
    }
}

private struct DraftChips: View {
    let runtime: ThreadRuntime

    private struct ChipKey: Equatable {
        var quoteIDs: [UUID]
        var commandName: String?
    }

    var body: some View {
        let quotes = runtime.draft.quotes
        let command = runtime.draft.command
        if !quotes.isEmpty || command != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if let command {
                        HStack(spacing: 5) {
                            Image(systemName: command.isBuiltIn ? "command" : "sparkles")
                                .font(.ui(.footnote, weight: .semibold))
                                .foregroundStyle(Chrome.secondaryText)
                            Text(verbatim: "/" + command.name)
                                .font(.ui(.subheadline, weight: .medium))
                                .foregroundStyle(Chrome.primaryText.opacity(0.9))
                            Button {
                                withAnimation(Chrome.panelSlide) {
                                    runtime.draft.command = nil
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.ui(.caption2, weight: .bold))
                                    .foregroundStyle(Chrome.secondaryText)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help(Text(verbatim: Chrome.localized("Remove command")))
                            .accessibilityLabel(Text("Remove command"))
                        }
                        .modifier(ChipChrome())
                        .help(Text(verbatim: Chrome.localized(command.detail)))
                        .accessibilityElement(children: .combine)
                    }
                    ForEach(quotes) { quote in
                        HStack(spacing: 5) {
                            Image(systemName: "text.quote")
                                .font(.ui(.footnote, weight: .semibold))
                                .foregroundStyle(Chrome.secondaryText)
                            Text(verbatim: quote.excerpt)
                                .font(.ui(.subheadline))
                                .foregroundStyle(Chrome.primaryText.opacity(0.9))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 260, alignment: .leading)
                            Button {
                                withAnimation(Chrome.panelSlide) {
                                    runtime.draft.quotes.removeAll { $0.id == quote.id }
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.ui(.caption2, weight: .bold))
                                    .foregroundStyle(Chrome.secondaryText)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help(Text(verbatim: Chrome.localized("Remove quote")))
                            .accessibilityLabel(Text("Remove quote"))
                        }
                        .modifier(ChipChrome())
                        .help(quote.text)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .padding(.bottom, 8)
            .transition(.modifier(active: ChipRowCollapse(collapsed: true), identity: ChipRowCollapse(collapsed: false)))
            .animation(Chrome.panelSlide, value: ChipKey(quoteIDs: quotes.map(\.id), commandName: command?.name))
        }
    }
}

/// The chip row's arrival and departure: it opens from and closes to nothing, clipped
/// from the bottom and fading, on the transaction's own animation. A fade in place
/// left the row hanging over the text view as that slid up into its room, so the
/// placeholder seemed to fade in through the chip.
private struct ChipRowCollapse: ViewModifier {
    let collapsed: Bool

    func body(content: Content) -> some View {
        content
            .frame(height: collapsed ? 0 : nil, alignment: .top)
            .clipped()
            .opacity(collapsed ? 0 : 1)
    }
}

/// The capsule behind a composer chip: the reply quotes and the slash command in the chat box, and the same quotes again on the message once it is sent.
struct ChipChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.leading, 9)
            .padding(.trailing, 7)
            .padding(.vertical, 5)
            .background(Capsule(style: .continuous).fill(Chrome.overlay(0.12)))
    }
}

private struct DraftAttachments: View {
    let runtime: ThreadRuntime

    /// Same shape as the chat strip: one preview panel for the strip, so every
    /// draft photo opens in a single tap.
    @State private var preview = AttachmentPreviewSlot()
    @State private var drawn: Set<Attachment.ID> = []

    var body: some View {
        let attachments = runtime.draft.attachments
        if !attachments.isEmpty {
            strip(attachments)
                // The strip's own gap to the text below it: the composer stacks with no
                // spacing, so an empty strip takes no room at all.
                .padding(.bottom, 8)
        }
    }

    private func strip(_ attachments: [Attachment]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // The delete badge straddles the thumbnail's far top-right corner.
            // The cell's own top/trailing padding reserves that overhang, so the
            // badge sits inside its own cell — never in the gap where a later
            // sibling could cover it — and every photo stays deletable. On top
            // only the 2 pt the badge's circle shows above the photo: the pill
            // already leaves 12 above the strip, and 12 + 2 puts the photo 14
            // from the pill's top edge, the same inset it has from the leading
            // edge, where it lines up with the text.
            HStack(spacing: 0) {
                ForEach(attachments) { attachment in
                    AttachmentArrival(isNew: !drawn.contains(attachment.id)) {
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
                                .accessibilityLabel(Text("Remove \(attachment.name)"))
                            }
                            .padding(.top, 2)
                            .padding(.trailing, 8)
                    }
                    .onAppear { drawn.insert(attachment.id) }
                }
            }
            .background {
                AttachmentAnchorCapture { preview.setAnchor($0) }
            }
        }
        .onChange(of: attachments) {
            preview.retire(except: Set(attachments.map(\.id)))
        }
        .onDisappear { preview.close() }
    }
}

// MARK: - Suggestions

struct SuggestionState: Equatable {
    enum Kind {
        case file
        case command
    }

    enum MentionFilter: Equatable {
        case all
        case files
        case chats

        var next: MentionFilter {
            switch self {
            case .all: .files
            case .files: .chats
            case .chats: .all
            }
        }
    }

    var kind: Kind = .file
    var filter: MentionFilter = .all
    var range = NSRange(location: 0, length: 0)
    var items: [Suggestion] = []
    var selected = 0

    var isVisible: Bool {
        !items.isEmpty || (kind == .file && filter != .all && range.length > 0)
    }
}

struct Suggestion: Identifiable, Equatable {
    var value: String
    var title: String
    var detail: String
    var symbol: String
    var detailTruncation: Text.TruncationMode = .tail
    var tooltip: String? = nil
    var command: SlashCommand? = nil

    var id: String { value }
}

@MainActor
@Observable
private final class SuggestionMenuBox {
    var suggestions = SuggestionState()
    var commandError: String?
    var size = NSSize(width: 450, height: 70)
    @ObservationIgnored var onSelect: (Int) -> Void = { _ in }
    @ObservationIgnored var onPick: (Suggestion) -> Void = { _ in }
    @ObservationIgnored var onSelectFilter: (SuggestionState.MentionFilter) -> Void = { _ in }
    @ObservationIgnored var onRetryCommands: () -> Void = {}

    /// The closures capture the composer, whose state this box is: dropped with it, or a
    /// closed chat stays in memory.
    func unbind() {
        onSelect = { _ in }
        onPick = { _ in }
        onSelectFilter = { _ in }
        onRetryCommands = {}
    }
}

/// The slash/@ list hosted in a token-anchored NSPopover (see ComposerController).
private struct SuggestionMenuView: View {
    let box: SuggestionMenuBox

    var body: some View {
        ScrollViewReader { proxy in
            PopoverMenu(maxWidth: box.size.width) {
                if box.suggestions.kind == .file {
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            MentionFilterPill(title: Chrome.localized("All"), isSelected: box.suggestions.filter == .all) {
                                box.onSelectFilter(.all)
                            }
                            MentionFilterPill(title: Chrome.localized("Files"), isSelected: box.suggestions.filter == .files) {
                                box.onSelectFilter(.files)
                            }
                            MentionFilterPill(title: Chrome.localized("Chats"), isSelected: box.suggestions.filter == .chats) {
                                box.onSelectFilter(.chats)
                            }
                        }
                        .padding(2)
                        .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))
                        Spacer(minLength: 8)
                        Text(verbatim: "Tab")
                            .font(.ui(.caption2, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Chrome.overlay(0.07), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .padding(.bottom, 4)

                    if box.suggestions.items.isEmpty {
                        switch box.suggestions.filter {
                        case .files: PopoverNote("No matching files")
                        case .chats: PopoverNote("No matching chats")
                        case .all: PopoverNote("No matching items")
                        }
                    }
                } else {
                    PopoverSectionHeader("Commands · Recently used first")
                    if let error = box.commandError {
                        PopoverNote(error)
                        PopoverItem("Retry loading commands", symbol: "arrow.clockwise") { box.onRetryCommands() }
                    }
                }
                ForEach(Array(box.suggestions.items.enumerated()), id: \.element.id) { index, item in
                    SuggestionPopoverRow(
                        item: item,
                        isSelected: index == box.suggestions.selected,
                        select: { box.onSelect(index) },
                        pick: { box.onPick(item) }
                    )
                    .id(item.id)
                }
            }
            .onChange(of: box.suggestions.selected) { _, selected in
                if box.suggestions.items.indices.contains(selected) {
                    proxy.scrollTo(box.suggestions.items[selected].id)
                }
            }
        }
        .frame(width: box.size.width, height: box.size.height)
        .presentedChrome()
    }
}

private struct MentionFilterPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.ui(.caption, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background {
                    if isSelected {
                        Capsule(style: .continuous)
                            .fill(Chrome.overlay(0.12))
                    } else if isHovering {
                        Capsule(style: .continuous)
                            .fill(Chrome.overlay(0.05))
                    }
                }
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SuggestionPopoverRow: View {
    let item: Suggestion
    let isSelected: Bool
    let select: () -> Void
    let pick: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 8) {
                Image(systemName: item.symbol)
                    .font(.ui(.callout))
                    .frame(width: 16)
                if item.detail.isEmpty {
                    Text(verbatim: item.title)
                        .font(.ui(.body))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                } else {
                    SuggestionRowTextLayout(spacing: 12) {
                        Text(verbatim: item.title)
                            .font(.ui(.body))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(verbatim: item.detail)
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .truncationMode(item.detailTruncation)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .foregroundStyle(Chrome.primaryText)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected || isHovering ? Chrome.overlay(0.1) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .suggestionTooltip(item.tooltip)
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
            if hovering { select() }
        }
    }
}

private struct SuggestionRowTextLayout: Layout {
    var spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        let titleIdeal = subviews[0].sizeThatFits(.unspecified)
        let detailIdeal = subviews[1].sizeThatFits(.unspecified)
        let height = max(titleIdeal.height, detailIdeal.height)
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = max(0, proposed)
        } else {
            width = titleIdeal.width + spacing + detailIdeal.width
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: proposal)
            return
        }
        let titleIdeal = subviews[0].sizeThatFits(.unspecified).width
        let detailIdeal = subviews[1].sizeThatFits(.unspecified).width
        let width = max(0, bounds.width)
        let titleWidth: CGFloat
        let detailWidth: CGFloat
        if titleIdeal + detailIdeal + spacing <= width {
            titleWidth = titleIdeal
            detailWidth = detailIdeal
        } else {
            let available = max(0, width - spacing)
            let minDetail = min(detailIdeal, floor(available * 0.36))
            titleWidth = min(titleIdeal, max(0, available - minDetail))
            detailWidth = max(0, available - titleWidth)
        }
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: titleWidth, height: bounds.height)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: detailWidth, height: bounds.height)
        )
    }
}

private extension View {
    @ViewBuilder
    func suggestionTooltip(_ tooltip: String?) -> some View {
        if let tooltip, !tooltip.isEmpty {
            self.help(Text(verbatim: tooltip))
        } else {
            self
        }
    }
}

/// Paths in the working directory for `@` mentions.
@MainActor
@Observable
final class FileIndex {
    nonisolated private struct Entry: Sendable {
        var path: String
        var lowercased: String
        var name: String
        /// How much the path's length costs its score, taken at build time: a Swift string's
        /// count walks the whole string, and the search used to take it for every match.
        var lengthPenalty: Int
        /// Whether the path is plain ASCII, so the scan can match on its bytes.
        var isASCII: Bool
    }

    nonisolated private final class Snapshot: Sendable {
        let entries: [Entry]
        let topLevelFolders: [String]
        let topFiles: [String]

        static let empty = Snapshot(entries: [], topLevelFolders: [], topFiles: [])

        init(entries: [Entry], topLevelFolders: [String], topFiles: [String]) {
            self.entries = entries
            self.topLevelFolders = topLevelFolders
            self.topFiles = topFiles
        }
    }

    private struct WeakIndex {
        weak var value: FileIndex?
    }

    @ObservationIgnored private var snapshot = Snapshot.empty
    @ObservationIgnored private var directory: String?
    @ObservationIgnored private var builtAt: Date?
    @ObservationIgnored private var generation = 0

    /// Built indexes per directory, shared by every composer, so switching threads in a project
    /// never lists and lowercases its files again. A stale index is served and rebuilt behind it.
    /// A composer that finds its directory already building joins that build rather than
    /// waiting on nothing; two builds run at most, bounded by count and estimated memory cost.
    private static let builtCacheLimit = 4
    private static let entryCostBytes = 260
    private static let builtCacheCostLimit = 20 * 1024 * 1024
    private nonisolated static let bareSuggestionCap = 64
    private static var built = makeBuiltCache()
    private static var building: [String: Task<Snapshot, Never>] = [:]
    private static var liveIndexes: [WeakIndex] = []
    private static var memoryPressureObserver: (any NSObjectProtocol)?
    private static let freshness: TimeInterval = 60

    private static func makeBuiltCache() -> RecentCache<String, (snapshot: Snapshot, builtAt: Date)> {
        RecentCache(limit: builtCacheLimit, costLimit: builtCacheCostLimit)
    }

    private static func registerLive(_ index: FileIndex) {
        liveIndexes.removeAll { $0.value == nil }
        if !liveIndexes.contains(where: { $0.value === index }) {
            liveIndexes.append(WeakIndex(value: index))
        }
    }

    private static func sharedLiveSnapshot(for directory: String, excluding requester: FileIndex) -> (snapshot: Snapshot, builtAt: Date)? {
        liveIndexes.removeAll { $0.value == nil }
        var best: (snapshot: Snapshot, builtAt: Date)?
        for ref in liveIndexes {
            guard let index = ref.value, index !== requester,
                  index.directory == directory,
                  let builtAt = index.builtAt,
                  !index.snapshot.entries.isEmpty else { continue }
            if best == nil || builtAt > best!.builtAt {
                best = (index.snapshot, builtAt)
            }
        }
        return best
    }

    private static func publishSnapshot(_ fresh: Snapshot, builtAt: Date, for directory: String) {
        built.insert((fresh, builtAt), for: directory, cost: max(64, fresh.entries.count * entryCostBytes))
        liveIndexes.removeAll { $0.value == nil }
        for ref in liveIndexes {
            guard let index = ref.value, index.directory == directory else { continue }
            index.snapshot = fresh
            index.builtAt = builtAt
        }
    }

    private static func armMemoryPressureIfNeeded() {
        guard memoryPressureObserver == nil else { return }
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                built = makeBuiltCache()
            }
        }
    }

    func reset() {
        generation &+= 1
        directory = nil
        snapshot = .empty
        builtAt = nil
    }

    func prepare(_ directory: String) async {
        Self.armMemoryPressureIfNeeded()
        Self.registerLive(self)
        guard !Task.isCancelled else { return }
        let normalized = (directory as NSString).standardizingPath
        if self.directory != normalized {
            reset()
            self.directory = normalized
        }
        if let builtAt, Date.now.timeIntervalSince(builtAt) <= Self.freshness { return }
        let generation = generation
        while !Task.isCancelled, self.generation == generation, self.directory == normalized {
            if let cached = Self.built.value(for: normalized) {
                snapshot = cached.snapshot
                builtAt = cached.builtAt
                guard Date.now.timeIntervalSince(cached.builtAt) > Self.freshness else { return }
            } else if let shared = Self.sharedLiveSnapshot(for: normalized, excluding: self) {
                snapshot = shared.snapshot
                builtAt = shared.builtAt
                guard Date.now.timeIntervalSince(shared.builtAt) > Self.freshness else { return }
            } else {
                snapshot = .empty
            }
            let task: Task<Snapshot, Never>
            if let pending = Self.building[normalized] {
                task = pending
            } else if Self.building.count >= 2, let pending = Self.building.values.first {
                _ = await pending.value
                continue
            } else {
                task = Task {
                    let fresh = await Self.build(normalized)
                    let now = Date.now
                    Self.publishSnapshot(fresh, builtAt: now, for: normalized)
                    Self.building.removeValue(forKey: normalized)
                    return fresh
                }
                Self.building[normalized] = task
            }
            let fresh = await task.value
            guard !Task.isCancelled, self.generation == generation, self.directory == normalized else { return }
            snapshot = fresh
            builtAt = Self.built.value(for: normalized)?.builtAt ?? .now
            return
        }
    }

    @concurrent
    private nonisolated static func build(_ directory: String) async -> Snapshot {
        let files = await list(directory)
        var directories: Set<String> = []
        for file in files {
            var slice = file[...]
            while let slash = slice.lastIndex(of: "/") {
                slice = slice[..<slash]
                if slice.isEmpty { break }
                if !directories.insert(String(slice)).inserted { break }
            }
        }
        let dirEntries = directories.sorted().map { dir in
            let path = dir + "/"
            let lowercased = path.lowercased()
            return Entry(
                path: path,
                lowercased: lowercased,
                name: (dir.lowercased() as NSString).lastPathComponent,
                lengthPenalty: min(path.count, 99),
                isASCII: lowercased.utf8.allSatisfy { $0 < 128 }
            )
        }
        let fileEntries = files.map { path in
            let lowercased = path.lowercased()
            return Entry(
                path: path,
                lowercased: lowercased,
                name: (lowercased as NSString).lastPathComponent,
                lengthPenalty: min(path.count, 99),
                isASCII: lowercased.utf8.allSatisfy { $0 < 128 }
            )
        }
        let topLevelFolders = Array(
            dirEntries.lazy
                .filter { $0.path.hasSuffix("/") && !$0.path.dropLast().contains("/") }
                .prefix(bareSuggestionCap)
                .map(\.path)
        )
        let topFiles = Array(
            fileEntries.lazy
                .filter { !$0.path.hasSuffix("/") }
                .prefix(bareSuggestionCap)
                .map(\.path)
        )
        return Snapshot(
            entries: dirEntries + fileEntries,
            topLevelFolders: topLevelFolders,
            topFiles: topFiles
        )
    }

    /// The best matches for a query. Scored off the main actor: the index holds up to
    /// 60,000 paths and every keystroke after an `@` scored each of them, which held the
    /// main thread for as long as that took in a large project. The caller drops the answer
    /// when the caret has moved on (the task is cancelled), so the scan stops early too.
    func search(_ query: String, limit: Int = 20) async -> [String] {
        guard let directory else { return [] }
        let generation = generation
        await prepare(directory)
        guard !Task.isCancelled, self.generation == generation, self.directory == directory else { return [] }
        let needle = query.lowercased()
        guard !needle.isEmpty else {
            guard limit > 0 else { return [] }
            // A bare `@` lists some top-level folders and then files, so a project with many
            // folders still shows files (folders come first in the index).
            let folderCap = limit / 2
            if limit <= Self.bareSuggestionCap {
                let folders = snapshot.topLevelFolders.prefix(folderCap)
                let files = snapshot.topFiles.prefix(limit - folders.count)
                return Array(folders) + Array(files)
            }
            let folders = snapshot.entries.lazy.filter { $0.path.hasSuffix("/") && !$0.path.dropLast().contains("/") }.prefix(folderCap).map(\.path)
            let files = snapshot.entries.lazy.filter { !$0.path.hasSuffix("/") }.prefix(limit - folders.count).map(\.path)
            return Array(folders) + Array(files)
        }
        let matches = await Self.search(needle, in: snapshot.entries, limit: limit)
        guard !Task.isCancelled, self.generation == generation, self.directory == directory else { return [] }
        return matches
    }

    @concurrent
    private nonisolated static func search(_ needle: String, in entries: [Entry], limit: Int) async -> [String] {
        // The best `limit` so far, highest score first. An insertion into a list this short
        // beats collecting every match and sorting them all.
        guard limit > 0 else { return [] }
        var best: [(path: String, score: Int)] = []
        best.reserveCapacity(min(limit, entries.count) + 1)
        let isASCII = needle.utf8.allSatisfy { $0 < 128 }
        for (offset, entry) in entries.enumerated() {
            if offset % 2_048 == 0, Task.isCancelled { return [] }
            let ascii = isASCII && entry.isASCII
            let score: Int
            if entry.name == needle {
                score = 1_000
            } else if entry.name.hasPrefix(needle) {
                score = 800
            } else if contains(needle, in: entry.name, ascii: ascii) {
                score = 600
            } else if contains(needle, in: entry.lowercased, ascii: ascii) {
                score = 400
            } else if isSubsequence(needle, of: entry.lowercased, ascii: ascii) {
                score = 100
            } else {
                continue
            }
            let scored = score - entry.lengthPenalty
            if best.count == limit, scored <= best[limit - 1].score { continue }
            let index = best.firstIndex { $0.score < scored } ?? best.count
            best.insert((entry.path, scored), at: index)
            if best.count > limit { best.removeLast() }
        }
        return best.map(\.path)
    }

    /// Substring search on the bytes when both sides are ASCII: `String.contains` walks
    /// graphemes, and it ran twice per entry per keystroke, which was most of a scan. A
    /// carriage return in the path is the one byte a grapheme can span, so it takes the
    /// slow path, as in `isSubsequence`.
    private nonisolated static func contains(_ needle: String, in haystack: String, ascii: Bool) -> Bool {
        guard ascii else { return haystack.contains(needle) }
        let found: Bool? = haystack.utf8.withContiguousStorageIfAvailable { bytes in
            needle.utf8.withContiguousStorageIfAvailable { pattern -> Bool? in
                guard let base = bytes.baseAddress, let start = pattern.baseAddress else { return nil }
                if memchr(base, 13, bytes.count) != nil { return nil }
                return memmem(base, bytes.count, start, pattern.count) != nil
            } ?? nil
        } ?? nil
        return found ?? haystack.contains(needle)
    }

    nonisolated static func isSubsequence(_ needle: String, of haystack: String, ascii: Bool) -> Bool {
        if ascii {
            var remaining = needle.utf8.makeIterator()
            var next = remaining.next()
            for byte in haystack.utf8 {
                if byte == 13 { return isSubsequence(needle, of: haystack, ascii: false) }
                if byte == next {
                    next = remaining.next()
                    if next == nil { return true }
                }
            }
            return next == nil
        }
        var remaining = needle[...]
        for character in haystack where character == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return true }
        }
        return remaining.isEmpty
    }

    @concurrent
    private nonisolated static func list(_ directory: String) async -> [String] {
        let git = Git(directory)
        if await git.isRepository() {
            let files = await git.listFiles()
            if !files.isEmpty { return Array(files.prefix(60_000)) }
        }
        return enumerate(directory)
    }

    private nonisolated static func enumerate(_ directory: String) -> [String] {
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        let skipped: Set<String> = ["node_modules", "build", "dist", ".build", "DerivedData", "Pods", "target"]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var results: [String] = []
        while let url = enumerator.nextObject() as? URL {
            // Nothing a mention would want sits that deep, and a tree that deep is usually
            // a vendored or generated one whose name the list above does not know.
            if skipped.contains(url.lastPathComponent) || enumerator.level > 16 {
                enumerator.skipDescendants()
                continue
            }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
            // Foundation can spell /var as /private/var in enumerated URLs.
            results.append(url.pathComponents.suffix(enumerator.level).joined(separator: "/"))
            if results.count >= 20_000 { break }
        }
        return results
    }
}

/// The chat box's surface: a high-contrast legible base that prevents the scrolled timeline
/// and blue equalizer activity from bleeding through, with Liquid Glass depth and a hairline edge.
struct ComposerSurface: ViewModifier {
    @Environment(\.isOnGlassPanel) private var isOnGlassPanel
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        if isOnGlassPanel {
            content
                .background(shape.fill(Chrome.panelControlFill(isDark: colorScheme == .dark)))
                .clipShape(shape)
        } else {
            content.floatingGlass(shape)
        }
    }
}
