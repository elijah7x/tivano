import SwiftUI

/// One task opened in the right-hand panel: title, project & clickable model line (with `task.modelNote`
/// below when present), Stop/Continue actions, its open question, its conversation timeline and composer,
/// and a concise `WorkspaceChange` result block with Undo for a landed change.
struct WorkspaceTaskPanel: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceSpace
    let taskID: UUID
    let onShowAllTasks: () -> Void
    let onClose: () -> Void

    @State private var isModelPickerPresented = false
    @State private var scrollChrome = ChromeScrollModel()
    @State private var scrollState = TimelineScrollState()

    var body: some View {
        let center = model.workspaces
        let isReadOnly = center.failure != nil

        if let task = center.task(taskID) {
            let repo = center.repo(task.repoID)
            let question = center.question(for: task.id)
            let change = center.change(of: task.id)

            VStack(alignment: .leading, spacing: 0) {
                header(task: task, repo: repo, isReadOnly: isReadOnly, center: center)

                if let threadID = task.threadID {
                    let runtime = model.runtime(for: threadID)
                    let directory = task.copyPath?.nilIfEmpty ?? repo?.path
                    WorkspaceTaskTimelineStage(
                        runtime: runtime,
                        scrollChrome: scrollChrome,
                        scrollState: scrollState,
                        projectName: repo?.name,
                        workingDirectory: directory
                    )
                    .id(threadID)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        VStack(spacing: 8) {
                            if let change {
                                WorkspaceChangeResultBlock(
                                    change: change,
                                    isReadOnly: isReadOnly,
                                    onUndo: { center.undo(task.id) }
                                )
                                .padding(.horizontal, 16)
                            }
                            if let question {
                                WorkspaceQuestionCard(
                                    question: question,
                                    showsTaskLink: false,
                                    isDisabled: isReadOnly
                                )
                                .padding(.horizontal, 16)
                            }
                            ComposerArea(
                                runtime: runtime,
                                workingDirectory: directory,
                                compactModelChip: true,
                                takesFocusOnAppear: false,
                                showsChanges: false
                            )
                            .disabled(isReadOnly)
                            .overlay(alignment: .top) {
                                JumpToLatestButton(scrollState: scrollState)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .chromeEdgeFade(scrollChrome)
                } else {
                    unstartedBody(task: task, change: change, question: question, isReadOnly: isReadOnly, center: center)
                }
            }
            .onChange(of: taskID) { oldID, newID in
                if oldID != newID {
                    scrollChrome.update(travel: 0)
                    scrollState.reset()
                }
            }
            .task(id: task.threadID) {
                if let threadID = task.threadID {
                    await model.runtime(for: threadID).ensureLoaded()
                }
            }
            .task(id: task.pick.provider) {
                await model.providers.loadCatalog(task.pick.provider)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    ChromeIconButton(symbol: "chevron.left", help: "All tasks", action: onShowAllTasks)
                    Spacer()
                    ChromeIconButton(symbol: "xmark", help: "Close", action: onClose)
                }
                .padding(.horizontal, 10)
                .frame(height: 48)

                Text("Task not found")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                Spacer(minLength: 0)
            }
        }
    }

    private func header(
        task: WorkspaceTask,
        repo: WorkspaceRepo?,
        isReadOnly: Bool,
        center: WorkspaceCenter
    ) -> some View {
        HStack(alignment: .top, spacing: 6) {
            ChromeIconButton(symbol: "chevron.left", help: "All tasks", action: onShowAllTasks)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: task.title)
                    .font(.ui(.headline, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                projectAndModelLine(task: task, repoName: repo?.name, isReadOnly: isReadOnly, center: center)

                if let modelNote = task.modelNote?.trimmed, !modelNote.isEmpty {
                    Text(verbatim: modelNote)
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)

            HStack(spacing: 6) {
                if task.state.isOpen {
                    Button("Stop") {
                        center.stop(task.id)
                    }
                    .chromePillButton(.compact)
                    .disabled(isReadOnly)
                } else if task.state == .stopped || task.state == .failed {
                    Button("Continue") {
                        center.resume(task.id)
                    }
                    .chromePillButton(.compact, prominent: true)
                    .disabled(isReadOnly)
                }

                ChromeIconButton(symbol: "xmark", help: "Close", action: onClose)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func projectAndModelLine(
        task: WorkspaceTask,
        repoName: String?,
        isReadOnly: Bool,
        center: WorkspaceCenter
    ) -> some View {
        let registry = model.providers
        let availableProviders = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = task.pick.model.flatMap { registry.model($0, for: task.pick.provider) }
            ?? registry.defaultModel(for: task.pick.provider)
        let kept = Set([task.pick.model, option?.id].compactMap { $0 })
        let options = model.pickerModels(for: task.pick.provider, keeping: kept)
        let modelTitle = option?.label(among: options) ?? task.pick.model ?? task.pick.provider.displayName
        let selection = NewThreadModelSelection(
            provider: task.pick.provider,
            modelID: task.pick.model ?? option?.id ?? "",
            effort: task.pick.effort
        )

        return HStack(spacing: 5) {
            if let repoName, !repoName.isEmpty {
                Text(verbatim: repoName)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(verbatim: "·")
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            }

            Button {
                isModelPickerPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: modelTitle)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                        .foregroundStyle(Chrome.secondaryText)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly)
            .pointingHandCursor()
            .help(Text("Change model for this task"))
            .accessibilityLabel(Text(verbatim: modelTitle))
            .accessibilityHint(Text("Change model for this task"))
            .anchoredPopover(isPresented: $isModelPickerPresented, arrowEdge: .bottom) {
                NewThreadModelPicker(
                    selection: selection,
                    selectedModelID: selection.modelID,
                    initialProvider: task.pick.provider,
                    showsAutomaticChoice: false,
                    allowedProviders: availableProviders.isEmpty ? nil : availableProviders
                ) { chosen in
                    guard let chosen else { return }
                    center.setModel(
                        ChimeraPick(provider: chosen.provider, model: chosen.modelID, effort: chosen.effort),
                        for: task.id
                    )
                }
                .frame(width: 360)
            }
        }
    }

    private func unstartedBody(
        task: WorkspaceTask,
        change: WorkspaceChange?,
        question: WorkspaceQuestion?,
        isReadOnly: Bool,
        center: WorkspaceCenter
    ) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                if !task.brief.trimmed.isEmpty {
                    MarkdownView(text: task.brief)
                        .equatable()
                }
                if let note = task.note?.trimmed, !note.isEmpty {
                    Text(verbatim: note)
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let change {
                    WorkspaceChangeResultBlock(
                        change: change,
                        isReadOnly: isReadOnly,
                        onUndo: { center.undo(task.id) }
                    )
                }
                if let question {
                    WorkspaceQuestionCard(
                        question: question,
                        showsTaskLink: false,
                        isDisabled: isReadOnly
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }
}

/// Hosts one task's `ThreadTimeline` with its own `ChatColumnInitialFrame`, matching `HydraPanel`.
private struct WorkspaceTaskTimelineStage: View {
    let runtime: ThreadRuntime
    let scrollChrome: ChromeScrollModel
    let scrollState: TimelineScrollState
    let projectName: String?
    let workingDirectory: String?

    @State private var initialFrame = ChatColumnInitialFrame(isActive: true)

    var body: some View {
        ThreadTimeline(
            runtime: runtime,
            scrollChrome: scrollChrome,
            scrollState: scrollState,
            projectName: projectName,
            workingDirectory: workingDirectory,
            supportsRewind: false,
            columnHeight: 0,
            showsMinimap: false
        )
        .equatable()
        .environment(\.chatColumnInitialFrame, initialFrame)
        .environment(\.chatColumnInitialPaneHeight, 0)
        .task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            if initialFrame.isActive {
                initialFrame.isActive = false
            }
        }
    }
}

/// One short result summary for a task's latest `WorkspaceChange`:
/// files changed, check command and pass/fail verdict, landed target branch, and Undo when landed.
private struct WorkspaceChangeResultBlock: View {
    let change: WorkspaceChange
    let isReadOnly: Bool
    let onUndo: () -> Void

    var body: some View {
        let filesSummary = filesText
        let landingSummary = landingText
        let checkCommand = change.checkCommand?.trimmed.nilIfEmpty

        ChromeCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(verbatim: [filesSummary, landingSummary].compactMap { $0 }.joined(separator: " · "))
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(2)

                    Spacer(minLength: 8)

                    if change.state == .landed && change.landedCommit != nil {
                        Button("Undo", action: onUndo)
                            .chromePillButton(.compact)
                            .disabled(isReadOnly)
                    }
                }

                if let checkCommand {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: checkCommand)
                            .font(.ui(.caption, design: .monospaced))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)

                        Text(verbatim: checkVerdictText)
                            .font(.ui(.caption, weight: .medium))
                            .foregroundStyle(checkVerdictColor)
                            .fixedSize()
                    }
                }

                if let reason = change.reason?.trimmed.nilIfEmpty,
                   change.state == .blocked || change.state == .abandoned {
                    Text(verbatim: reason)
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    private var filesText: String? {
        let count = change.files.count
        guard count > 0 else { return nil }
        if count == 1 {
            return Chrome.localized("1 file changed")
        }
        return String(format: Chrome.localized("%lld files changed"), Int64(count))
    }

    private var landingText: String {
        switch change.state {
        case .checking:
            return Chrome.localized("Checking…")
        case .blocked:
            return Chrome.localized("Waiting to land")
        case .landing:
            return Chrome.localized("Landing…")
        case .landed:
            if change.landedCommit != nil,
               let branch = change.targetBranch?.trimmed.nilIfEmpty {
                return String(format: Chrome.localized("Landed on %@"), branch)
            }
            return Chrome.localized("Landed")
        case .undoing:
            return Chrome.localized("Undoing…")
        case .undone:
            return Chrome.localized("Undone")
        case .abandoned:
            return Chrome.localized("Not landed")
        }
    }

    private var checkVerdictText: String {
        switch change.checkPassed {
        case true: Chrome.localized("Check passed")
        case false: Chrome.localized("Check failed")
        case nil: Chrome.localized("Checking…")
        }
    }

    private var checkVerdictColor: Color {
        switch change.checkPassed {
        case true: Chrome.success
        case false: Chrome.danger
        case nil: Chrome.secondaryText
        }
    }
}
