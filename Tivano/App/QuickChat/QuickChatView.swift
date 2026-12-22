import AppKit
import SwiftUI

struct QuickChatView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: QuickChatState
    let controller: QuickChatPanelController

    var body: some View {
        let preview = model.newThreadPreview(overridingModel: state.modelOverride)
        let workingDirectory = model.project(preview.projectID)?.path
        let previewPair = preview.hydraPairID.flatMap { id in model.hydraPickerPairs.first { $0.id == id } }
            ?? model.settings.hydraPair(preview.hydraPairID)
        let modelName = model.providers.model(preview.model, for: preview.provider)?.chipName(for: preview.provider)
            ?? preview.model.map { ModelPin(provider: preview.provider, modelID: $0).displayName }
            ?? preview.provider.displayName
        let chipTitle = previewPair.map { HydraPairSummary.title($0, registry: model.providers) } ?? modelName

        QuickChatInput(
            state: state,
            controller: controller,
            preview: preview,
            workingDirectory: workingDirectory,
            previewPair: previewPair,
            chipTitle: chipTitle
        )
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .environment(\.isOnGlassPanel, true)
        .frame(width: 640)
        .floatingGlass(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .floatingGlassContainer()
        .padding(24)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            controller.resize(to: height)
        }
    }
}

private struct QuickChatInput: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: QuickChatState
    let controller: QuickChatPanelController
    let preview: ChatThread
    let workingDirectory: String?
    let previewPair: HydraPair?
    let chipTitle: String

    @State private var composerController = ComposerController()
    @State private var textHeight: CGFloat = 26
    @State private var editorHasFocus = true
    @State private var showsModelPicker = false
    @State private var showsContextPopover = false
    @State private var fileIndex = FileIndex()
    @State private var suggestions = QuickChatSuggestionState()
    @State private var suggestionMenuBox = QuickChatSuggestionMenuBox()
    @State private var mentionFilter: QuickChatMentionFilter = .all
    @State private var dismissedSuggestions = false
    @State private var attachmentNotice: String?

    private static let minEditorHeight: CGFloat = 26
    private static let maxEditorHeight: CGFloat = 170

    private var commandKey: String {
        guard let workingDirectory else { return "" }
        return ProviderRegistry.commandKey(preview.provider, directory: workingDirectory)
    }

    private var editorHeight: CGFloat {
        min(max(textHeight, Self.minEditorHeight), Self.maxEditorHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.isPlanMode || state.command != nil {
                HStack(spacing: 6) {
                    if state.isPlanMode {
                        QuickChatPlanChip {
                            withAnimation(Chrome.panelSlide) {
                                state.isPlanMode = false
                            }
                            composerController.focus()
                        }
                    }
                    if let command = state.command {
                        QuickChatCommandChip(command: command) {
                            withAnimation(Chrome.panelSlide) {
                                state.command = nil
                            }
                            composerController.focus()
                        }
                    }
                }
                .transition(.softAppear)
            }

            if !state.attachments.isEmpty {
                QuickChatAttachments(attachments: $state.attachments)
            }

            if let attachmentNotice {
                Text(verbatim: attachmentNotice)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.warning)
                    .lineLimit(1)
                    .transition(.softAppear)
            }

            ComposerTextView(
                text: $state.text,
                height: $textHeight,
                placeholder: Chrome.localized(state.isPlanMode ? "Describe what you want to plan" : "Ask anything, or hand the agent a task…"),
                controller: composerController,
                onKey: handleKey,
                onAttach: attach,
                onCursorChange: cursorMoved(to:),
                onBlur: blur,
                takesFocusOnAppear: true,
                pointSize: 16,
                mentionRoot: workingDirectory,
                resolveThreadTitle: { id in model.thread(id)?.displayTitle }
            )
            .frame(height: editorHeight)
            .transaction { $0.animation = nil }
            .frame(height: editorHeight, alignment: .top)
            .clipped()

            HStack(spacing: 8) {
                modelPicker

                Spacer()

                ContextAddButton(
                    isPresented: $showsContextPopover,
                    size: 30,
                    activeCount: state.attachments.count + (state.command != nil ? 1 : 0) + (state.isPlanMode ? 1 : 0)
                ) {
                    ComposerContextPopover(
                        currentThreadID: nil,
                        preferredProjectID: preview.projectID,
                        provider: preview.provider,
                        workingDirectory: workingDirectory,
                        fileIndex: fileIndex,
                        activeCommandName: state.command?.name,
                        isPlanMode: state.isPlanMode,
                        draftText: state.text,
                        attachedNames: Set(state.attachments.map(\.name)),
                        onAttachURLs: { urls in
                            attach(urls.map(AttachmentSource.file))
                        },
                        onChooseFiles: {
                            chooseFiles()
                        },
                        onToggleFileMention: { path in
                            toggleFileMention(path)
                        },
                        onToggleThreadMention: { thread in
                            toggleThreadMention(thread)
                        },
                        onSelectCommand: { command in
                            withAnimation(Chrome.panelSlide) {
                                state.command = command.map {
                                    DraftCommand(name: $0.name, detail: $0.detail, isBuiltIn: $0.isBuiltIn)
                                }
                            }
                            composerController.focus()
                        },
                        onTogglePlanMode: {
                            withAnimation(Chrome.panelSlide) {
                                state.isPlanMode.toggle()
                            }
                            composerController.focus()
                        }
                    )
                }

                ChromeCircleButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Open in Tivano") {
                    composerController.commitPendingText()
                    controller.expand(model: model)
                }

                Button {
                    send(openAfter: false)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(Chrome.iconFont.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Chrome.accent, in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(state.isEmpty)
                .opacity(state.isEmpty ? 0.4 : 1)
                .accessibilityLabel(Text("Send"))
            }
        }
        .dropDestination(for: URL.self) { (urls: [URL], _: CGPoint) -> Bool in
            let fileURLs = urls.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return false }
            attach(fileURLs.map(AttachmentSource.file))
            return true
        }
        .onAppear {
            editorHasFocus = true
            composerController.focus()
        }
        .onDisappear {
            composerController.tearDownSuggestions()
            suggestionMenuBox.unbind()
        }
        .onChange(of: state.focusToken) { _, _ in
            editorHasFocus = true
            composerController.focus()
        }
        .onChange(of: suggestions) { _, new in
            if new.isVisible {
                presentSuggestions(new)
            } else {
                composerController.hideSuggestions()
            }
        }
        .task(id: workingDirectory) {
            composerController.suggestionRefresh?.cancel()
            suggestions = QuickChatSuggestionState()
            fileIndex.reset()
            guard let workingDirectory else { return }
            await fileIndex.prepare(workingDirectory)
            guard !Task.isCancelled else { return }
            if editorHasFocus { cursorMoved(to: composerController.cursorLocation) }
        }
        .task(id: commandKey) {
            await loadCommands()
        }
        .onChange(of: model.providers.commands[commandKey]) { _, _ in
            if editorHasFocus { cursorMoved(to: composerController.cursorLocation) }
        }
        .onChange(of: model.providers.commandErrors[commandKey]) { _, _ in
            if editorHasFocus, suggestions.isVisible {
                presentSuggestions(suggestions)
            }
        }
        .onChange(of: suggestions.isVisible) { _, visible in
            if visible, suggestions.kind == .command {
                Task { await loadCommands() }
            }
        }
        .task(id: attachmentNotice) {
            guard attachmentNotice != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(Chrome.panelSlide) { attachmentNotice = nil }
        }
    }

    private var modelPicker: some View {
        Button { showsModelPicker.toggle() } label: {
            HStack(spacing: 6) {
                if let previewPair {
                    HydraFusedPairIcon(
                        lead: previewPair.provider,
                        heads: model.hydraHeadsProvider(of: previewPair),
                        size: 14,
                        animates: false
                    )
                } else {
                    ProviderIcon(provider: preview.provider, size: 14)
                }
                Text(verbatim: chipTitle)
                    .font(.ui(.subheadline))
                    .lineLimit(1)
                if previewPair == nil && preview.chimeraEnabled {
                    Text(verbatim: "·")
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize()
                    HStack(spacing: 3) {
                        ChimeraMarkImage()
                            .frame(width: 13, height: 11)
                        Text(verbatim: Chrome.localized("Adaptive"))
                            .font(.ui(.subheadline))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Chrome.accent)
                    .fixedSize()
                }
                Image(systemName: "chevron.down")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
            }
            .foregroundStyle(Chrome.primaryText)
            .padding(.horizontal, Chrome.capsuleHorizontalPadding)
            .frame(height: Chrome.capsuleContentHeight)
            .padding(.vertical, Chrome.capsuleVerticalPadding)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .chromeGlassCapsule()
        .popover(isPresented: $showsModelPicker) {
            let effectiveSelection: NewThreadDefault? = state.modelOverride
                ?? model.settings.newThreadDefault
                ?? (previewPair == nil && preview.chimeraEnabled ? .adaptive(nil) : nil)
            NewThreadDefaultPicker(
                selection: effectiveSelection,
                selectedModelID: effectiveSelection?.modelSelection?.modelID ?? preview.model,
                initialProvider: effectiveSelection?.modelSelection?.provider ?? preview.provider
            ) { selection in
                let wasAdaptive = effectiveSelection?.isAdaptive == true
                if selection == nil, wasAdaptive,
                   model.settings.newThreadDefault?.isAdaptive == true || preview.chimeraEnabled,
                   let modelID = preview.model ?? model.providers.defaultModel(for: preview.provider)?.id {
                    state.modelOverride = .model(NewThreadModelSelection(
                        provider: preview.provider,
                        modelID: modelID,
                        effort: preview.effort
                    ))
                } else {
                    state.modelOverride = selection
                }
                switch selection {
                case .pair:
                    showsModelPicker = false
                case nil where !wasAdaptive:
                    showsModelPicker = false
                case nil, .model, .adaptive:
                    break
                }
            }
            .presentedChrome()
        }
    }

    // MARK: - Actions

    private func send(openAfter: Bool) {
        composerController.commitPendingText()
        guard !state.isEmpty else { return }
        composerController.suggestionRefresh?.cancel()
        suggestions = QuickChatSuggestionState()
        mentionFilter = .all
        controller.send(model: model, openAfter: openAfter)
    }

    private func toggleFileMention(_ path: String) {
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let existing = FileMentions.tokens(in: state.text) { candidate in
            candidate == cleanPath ? false : nil
        }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range))
        } else {
            composerController.insertAtSelection("@\(cleanPath)")
        }
    }

    private func toggleThreadMention(_ mentionedThread: ChatThread) {
        let existing = FileMentions.threadTokens(in: state.text).filter { $0.mention.threadID == mentionedThread.id }
        if !existing.isEmpty {
            removeModelRanges(existing.map(\.range))
        } else {
            let token = FileMentions.encodeThreadMention(id: mentionedThread.id, title: mentionedThread.displayTitle)
            composerController.insertAtSelection(token)
        }
    }

    private func removeModelRanges(_ ranges: [NSRange]) {
        for range in ranges.sorted(by: { $0.location > $1.location }) {
            let nsText = state.text as NSString
            guard NSMaxRange(range) <= nsText.length else { continue }
            var removal = range
            let after = NSMaxRange(range)
            if after < nsText.length, nsText.character(at: after) == 0x20 {
                removal = NSRange(location: range.location, length: range.length + 1)
            } else if range.location > 0, nsText.character(at: range.location - 1) == 0x20 {
                removal = NSRange(location: range.location - 1, length: range.length + 1)
            }
            composerController.replaceCharacters(in: removal, with: "")
        }
        composerController.focus()
    }

    private func attach(_ sources: [AttachmentSource]) {
        let room = max(0, Storage.attachmentLimit - state.attachments.count)
        let dropped = sources.count - min(sources.count, room)
        Storage.attach(sources, to: $state.attachments)
        if dropped > 0 {
            let isImage = sources.count == 1 && { if case .image = sources[0] { return true }; return false }()
            note(isImage
                ? String(format: Chrome.localized("The image was left out: a message holds %d attachments"), Storage.attachmentLimit)
                : dropped == 1
                    ? String(format: Chrome.localized("One file was left out: a message holds %d attachments"), Storage.attachmentLimit)
                    : String(format: Chrome.localized("%d files were left out: a message holds %d attachments"), dropped, Storage.attachmentLimit))
        }
        composerController.focus()
    }

    private func note(_ message: String) {
        withAnimation(Chrome.panelSlide) { attachmentNotice = message }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = Chrome.localized("Attach")
        let response = panel.runModal()
        controller.restoreKey()
        guard response == .OK else { return }
        attach(panel.urls.map(AttachmentSource.file))
    }

    private func loadCommands(force: Bool = false) async {
        guard let workingDirectory else { return }
        await model.providers.loadCommands(preview.provider, directory: workingDirectory, force: force)
        if editorHasFocus { cursorMoved(to: composerController.cursorLocation) }
    }

    // MARK: - Keys

    private func handleKey(_ key: ComposerKey) -> Bool {
        if suggestions.isVisible {
            switch key {
            case .up:
                guard !suggestions.items.isEmpty else { return true }
                suggestions.selected = max(0, suggestions.selected - 1)
                return true
            case .down:
                guard !suggestions.items.isEmpty else { return true }
                suggestions.selected = min(suggestions.items.count - 1, suggestions.selected + 1)
                return true
            case .tab:
                if suggestions.kind == .mention {
                    switchMentionFilter(to: mentionFilter.next)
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
                suggestions = QuickChatSuggestionState()
                mentionFilter = .all
                return true
            case .deleteAtStart, .right:
                return false
            }
        }

        switch key {
        case .submit:
            send(openAfter: false)
            return true
        case .steer:
            send(openAfter: true)
            return true
        case .deleteAtStart:
            if state.command != nil {
                withAnimation(Chrome.panelSlide) { state.command = nil }
                return true
            }
            if state.isPlanMode {
                withAnimation(Chrome.panelSlide) { state.isPlanMode = false }
                return true
            }
            return false
        case .escape:
            if showsContextPopover || showsModelPicker {
                showsContextPopover = false
                showsModelPicker = false
                return true
            }
            controller.hide()
            return true
        case .up, .down, .tab, .right:
            return false
        }
    }

    // MARK: - Suggestions

    private func blur() {
        editorHasFocus = false
        if !composerController.isClickInsideSuggestions() {
            composerController.suggestionRefresh?.cancel()
            suggestions = QuickChatSuggestionState()
            mentionFilter = .all
        }
    }

    private func cursorMoved(to _: Int) {
        editorHasFocus = true
        dismissedSuggestions = false
        scheduleSuggestionRefresh(preserveFilter: false)
    }

    private func switchMentionFilter(to next: QuickChatMentionFilter) {
        mentionFilter = next
        dismissedSuggestions = false
        scheduleSuggestionRefresh(preserveFilter: true)
    }

    private func scheduleSuggestionRefresh(preserveFilter: Bool) {
        composerController.suggestionRefresh?.cancel()
        composerController.suggestionRefresh = Task { @MainActor in
            guard !dismissedSuggestions else { return }
            await refreshSuggestions(cursor: composerController.cursorLocation, preserveFilter: preserveFilter)
        }
    }

    private func refreshSuggestions(cursor: Int, preserveFilter: Bool) async {
        let text = state.text as NSString
        guard cursor > 0, cursor <= text.length else {
            clearSuggestions()
            return
        }
        let scan = composerController.mentionScan(upToModelOffset: cursor)
        guard !scan.endsAtCursor else {
            clearSuggestions()
            return
        }
        let floor = max(0, scan.lastMentionEnd)
        var start = cursor
        while start > floor {
            let character = text.character(at: start - 1)
            if Self.isWhitespace(character) { break }
            start -= 1
        }
        let range = NSRange(location: start, length: cursor - start)
        let word = text.substring(with: range)

        if word.hasPrefix("@") {
            let atBoundary = start == 0 || Self.isWhitespace(text.character(at: start - 1)) || start == floor
            guard atBoundary else {
                clearSuggestions()
                return
            }
            if !preserveFilter, suggestions.kind != .mention || suggestions.range.location != range.location {
                mentionFilter = .all
            }
            let activeFilter = mentionFilter
            let query = String(word.dropFirst())
            var items: [QuickChatSuggestion] = []

            if activeFilter != .chats, workingDirectory != nil {
                let paths = await fileIndex.search(query, limit: activeFilter == .all ? 12 : 20)
                guard !Task.isCancelled else { return }
                items += paths.map { path in
                    let parent = FileMentions.parentDirectory(for: path)
                    if path.hasSuffix("/") {
                        let bare = String(path.dropLast())
                        return QuickChatSuggestion(
                            value: "@\(bare) ",
                            title: (bare as NSString).lastPathComponent,
                            detail: parent,
                            symbol: "folder",
                            detailTruncation: .middle,
                            tooltip: path
                        )
                    }
                    return QuickChatSuggestion(
                        value: "@\(path) ",
                        title: (path as NSString).lastPathComponent,
                        detail: parent,
                        symbol: "doc",
                        detailTruncation: .middle,
                        tooltip: path
                    )
                }
            }

            if activeFilter != .files {
                let matched = await ComposerContextPopover.matchingThreads(
                    query: query,
                    in: model,
                    excluding: nil,
                    preferredProjectID: preview.projectID,
                    limit: activeFilter == .all ? 6 : 16
                )
                guard !Task.isCancelled else { return }
                items += matched.map { entry in
                    QuickChatSuggestion(
                        value: FileMentions.encodeThreadMention(id: entry.thread.id, title: entry.thread.displayTitle) + " ",
                        title: entry.thread.displayTitle,
                        detail: entry.detail,
                        symbol: "bubble.left",
                        detailTruncation: .tail,
                        tooltip: entry.detail.isEmpty ? entry.thread.displayTitle : "\(entry.thread.displayTitle) · \(entry.detail)"
                    )
                }
            }

            guard !items.isEmpty || activeFilter != .all else {
                clearSuggestions()
                return
            }
            let selected = suggestions.kind == .mention && suggestions.range.location == range.location && !items.isEmpty
                ? min(suggestions.selected, items.count - 1)
                : 0
            suggestions = QuickChatSuggestionState(
                kind: .mention,
                filter: activeFilter,
                range: range,
                items: items,
                selected: selected,
                keepsOpenWhenEmpty: activeFilter != .all
            )
            return
        }

        if word.hasPrefix("/"),
           start == 0 || Self.isWhitespace(text.character(at: start - 1)),
           !word.dropFirst().contains("/") {
            let items = commandSuggestions(matching: String(word.dropFirst()))
            guard !items.isEmpty else {
                clearSuggestions()
                return
            }
            let selected = suggestions.kind == .command && suggestions.range.location == range.location
                ? min(suggestions.selected, items.count - 1)
                : 0
            suggestions = QuickChatSuggestionState(
                kind: .command,
                filter: .all,
                range: range,
                items: items,
                selected: selected,
                keepsOpenWhenEmpty: false
            )
            return
        }

        clearSuggestions()
    }

    private func clearSuggestions() {
        if suggestions.isVisible {
            suggestions = QuickChatSuggestionState()
        }
        if mentionFilter != .all {
            mentionFilter = .all
        }
    }

    private static func isWhitespace(_ character: unichar) -> Bool {
        character == 0x20 || character == 0x0A || character == 0x09
    }

    private func commandSuggestions(matching query: String) -> [QuickChatSuggestion] {
        var commands = [SlashCommand(name: "plan", detail: "Turn plan mode on or off", isBuiltIn: true)]
        if preview.provider.supportsCompact {
            commands.append(SlashCommand(name: "compact", detail: "Summarize the conversation to free up context", isBuiltIn: true))
        }
        commands += model.providers.commands[commandKey] ?? []
        return SlashCommand.suggestions(
            commands,
            matching: query,
            recent: model.providers.recentCommands[preview.provider.rawValue] ?? []
        ).map { command in
            QuickChatSuggestion(
                value: "/\(command.name) ",
                title: "/\(command.name)",
                detail: command.detail,
                symbol: command.isBuiltIn ? "command" : "sparkles",
                command: command
            )
        }
    }

    private func presentSuggestions(_ state: QuickChatSuggestionState) {
        suggestionMenuBox.suggestions = state
        suggestionMenuBox.commandError = state.kind == .command ? model.providers.commandErrors[commandKey] : nil
        suggestionMenuBox.onSelect = { index in suggestions.selected = index }
        suggestionMenuBox.onPick = { item in pick(item) }
        suggestionMenuBox.onChangeFilter = { filter in switchMentionFilter(to: filter) }
        suggestionMenuBox.onRetryCommands = { Task { await loadCommands(force: true) } }
        let rowCount = state.kind == .mention ? max(state.items.count, 1) + 1 : state.items.count
        composerController.showSuggestions(
            itemCount: rowCount,
            tokenModelOffset: state.range.location,
            onSize: { suggestionMenuBox.size = $0 }
        ) {
            QuickChatSuggestionMenuView(box: suggestionMenuBox)
        }
    }

    private func pick(_ suggestion: QuickChatSuggestion) {
        let range = suggestions.range
        let wasCommand = suggestions.kind == .command
        suggestions = QuickChatSuggestionState()
        mentionFilter = .all
        if wasCommand, let command = suggestion.command {
            var removalRange = range
            let nsText = state.text as NSString
            let afterIndex = NSMaxRange(range)
            if range.location > 0,
               range.location <= nsText.length,
               nsText.character(at: range.location - 1) == 0x20,
               afterIndex >= nsText.length || nsText.character(at: afterIndex) == 0x20 {
                removalRange = NSRange(location: range.location - 1, length: range.length + 1)
            }
            composerController.replaceCharacters(in: removalRange, with: "")
            withAnimation(Chrome.panelSlide) {
                if command.isBuiltIn && command.name == "plan" {
                    state.isPlanMode.toggle()
                } else {
                    state.command = DraftCommand(
                        name: command.name,
                        detail: command.detail,
                        isBuiltIn: command.isBuiltIn
                    )
                }
            }
            composerController.focus()
            return
        }
        composerController.replaceCharacters(in: range, with: suggestion.value)
        composerController.focus()
    }
}

// MARK: - Command Chip & Attachments

private struct QuickChatPlanChip: View {
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "map")
                .font(.ui(.footnote, weight: .semibold))
                .foregroundStyle(.tint)
            Text("Plan")
                .font(.ui(.subheadline, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.9))
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.ui(.caption2, weight: .bold))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(Text(verbatim: Chrome.localized("Turn plan mode on or off")))
            .accessibilityLabel(Text(verbatim: Chrome.localized("Turn plan mode on or off")))
        }
        .modifier(ChipChrome())
        .help(Text(verbatim: Chrome.localized("Turn plan mode on or off")))
        .accessibilityElement(children: .combine)
    }
}

private struct QuickChatCommandChip: View {
    let command: DraftCommand
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: command.isBuiltIn ? "command" : "sparkles")
                .font(.ui(.footnote, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
            Text(verbatim: "/" + command.name)
                .font(.ui(.subheadline, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.9))
            Button(action: onRemove) {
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
}

private struct QuickChatAttachments: View {
    @Binding var attachments: [Attachment]
    @State private var preview = AttachmentPreviewSlot()
    @State private var drawn: Set<Attachment.ID> = []

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(attachments) { attachment in
                    AttachmentArrival(isNew: !drawn.contains(attachment.id)) {
                        AttachmentThumbnail(attachment: attachment, size: 48, preview: preview)
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    attachments.removeAll { $0.id == attachment.id }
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

// MARK: - Suggestions Overlay

private enum QuickChatMentionFilter: Int, CaseIterable, Equatable {
    case all
    case files
    case chats

    var next: Self {
        switch self {
        case .all: .files
        case .files: .chats
        case .chats: .all
        }
    }

    var title: String {
        switch self {
        case .all: Chrome.localized("All")
        case .files: Chrome.localized("Files")
        case .chats: Chrome.localized("Chats")
        }
    }
}

private struct QuickChatSuggestionState: Equatable {
    enum Kind {
        case mention
        case command
    }

    var kind: Kind = .mention
    var filter: QuickChatMentionFilter = .all
    var range = NSRange(location: 0, length: 0)
    var items: [QuickChatSuggestion] = []
    var selected = 0
    var keepsOpenWhenEmpty = false

    var isVisible: Bool { !items.isEmpty || keepsOpenWhenEmpty }
}

private struct QuickChatSuggestion: Identifiable, Equatable {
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
private final class QuickChatSuggestionMenuBox {
    var suggestions = QuickChatSuggestionState()
    var commandError: String?
    var size = NSSize(width: 450, height: 70)
    @ObservationIgnored var onSelect: (Int) -> Void = { _ in }
    @ObservationIgnored var onPick: (QuickChatSuggestion) -> Void = { _ in }
    @ObservationIgnored var onChangeFilter: (QuickChatMentionFilter) -> Void = { _ in }
    @ObservationIgnored var onRetryCommands: () -> Void = {}

    /// The closures capture the view, whose state this box is: dropped with it.
    func unbind() {
        onSelect = { _ in }
        onPick = { _ in }
        onChangeFilter = { _ in }
        onRetryCommands = {}
    }
}

private struct QuickChatSuggestionMenuView: View {
    let box: QuickChatSuggestionMenuBox

    var body: some View {
        ScrollViewReader { proxy in
            PopoverMenu(maxWidth: box.size.width) {
                if box.suggestions.kind == .mention {
                    HStack(spacing: 4) {
                        ForEach(QuickChatMentionFilter.allCases, id: \.self) { tab in
                            let selected = box.suggestions.filter == tab
                            Button {
                                box.onChangeFilter(tab)
                            } label: {
                                Text(verbatim: tab.title)
                                    .font(.ui(.caption, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Chrome.primaryText : Chrome.secondaryText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background {
                                        if selected {
                                            Capsule(style: .continuous)
                                                .fill(Chrome.overlay(0.12))
                                        }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                        Spacer(minLength: 8)
                        Text(verbatim: "Tab")
                            .font(.ui(.caption2, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Chrome.overlay(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)

                    if box.suggestions.items.isEmpty {
                        PopoverNote("No results")
                    }
                } else {
                    PopoverSectionHeader("Commands · Recently used first")
                    if let error = box.commandError {
                        PopoverNote(error)
                        PopoverItem("Retry loading commands", symbol: "arrow.clockwise") { box.onRetryCommands() }
                    }
                }

                ForEach(Array(box.suggestions.items.enumerated()), id: \.element.id) { index, item in
                    QuickChatSuggestionRow(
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

private struct QuickChatSuggestionRow: View {
    let item: QuickChatSuggestion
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
                    QuickChatSuggestionRowTextLayout(spacing: 12) {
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
        .quickChatSuggestionTooltip(item.tooltip)
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
            if hovering { select() }
        }
    }
}

private struct QuickChatSuggestionRowTextLayout: Layout {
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
    func quickChatSuggestionTooltip(_ tooltip: String?) -> some View {
        if let tooltip, !tooltip.isEmpty {
            self.help(Text(verbatim: tooltip))
        } else {
            self
        }
    }
}
