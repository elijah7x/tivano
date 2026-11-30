import AppKit
import SwiftUI

/// Fixed-size pure-overlay utility toolbox floating over the chat timeline:
/// thread outputs, embedded diff + Git actions, and embedded terminal.
struct UtilityChestPanel: View {
    static let panelWidth: CGFloat = 540
    static let panelHeight: CGFloat = 490
    private static let cornerRadius: CGFloat = 22

    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.solidSurfaces) private var solid

    let runtime: ThreadRuntime
    let directory: String?
    let git: GitStatusModel
    let paneSize: CGSize

    @State private var artifacts: [ThreadArtifact] = []
    @State private var artifactLoadCount = 0
    @State private var selectedFilter: ThreadArtifactKind? = nil

    @State private var isCommitExpanded = false
    @State private var isGeneratingCommit = false
    @State private var isCommitting = false
    @State private var gitError: String?

    @State private var isBranchMenuPresented = false
    @State private var isNamingBranch = false
    @State private var isNamingProjectBranch = false
    @State private var isNamingWorktree = false
    @State private var isRenamingBranch = false
    @State private var pendingBranchSwitch: String?
    @State private var pushedRename: (name: String, upstream: String)?
    @State private var branchName = ""

    init(runtime: ThreadRuntime, directory: String?, git: GitStatusModel, paneSize: CGSize) {
        self.runtime = runtime
        self.directory = directory
        self.git = git
        self.paneSize = paneSize
    }

    private struct OutputsLoadKey: Equatable {
        let threadID: UUID
        let directory: String?
        let entryCount: Int
        let turnCount: Int
        let diffRevision: Int
        let isRunning: Bool
    }

    private var outputsLoadKey: OutputsLoadKey {
        OutputsLoadKey(
            threadID: runtime.threadID,
            directory: directory,
            entryCount: runtime.entries.count,
            turnCount: runtime.turns.count,
            diffRevision: runtime.diffRevision,
            isRunning: runtime.isRunning
        )
    }

    private var filteredArtifacts: [ThreadArtifact] {
        guard let selectedFilter else { return artifacts }
        return artifacts.filter { $0.kind == selectedFilter }
    }

    var body: some View {
        let width = min(Self.panelWidth, max(340, paneSize.width - 28))
        let height = min(Self.panelHeight, max(280, paneSize.height - 76))
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        VStack(spacing: 0) {
            headerRow
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)

            Group {
                switch runtime.chestTab {
                case .outputs:
                    outputsTab
                case .changes:
                    changesTab(panelWidth: width)
                case .terminal:
                    terminalTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: width, height: height)
        // Follow live window resizing without lagging behind the pane.
        .animation(nil, value: liveResize.isActive)
        .background {
            let isDark = colorScheme == .dark
#if DEBUG
            if ProbeKnobs.isOff("glass") {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if let solid {
                shape
                    .fill(solid.elevated)
                    .overlay { shape.strokeBorder(solid.hairline, lineWidth: 1) }
            } else {
                shape
                    .fill(.clear)
                    .chromeGlassEffect(.regular, in: shape)
                    .overlay {
                        shape.fill(Chrome.glassTint.opacity(isDark ? 0.22 : 0.16))
                    }
            }
#else
            if let solid {
                shape
                    .fill(solid.elevated)
                    .overlay { shape.strokeBorder(solid.hairline, lineWidth: 1) }
            } else {
                shape
                    .fill(.clear)
                    .chromeGlassEffect(.regular, in: shape)
                    .overlay {
                        shape.fill(Chrome.glassTint.opacity(isDark ? 0.22 : 0.16))
                    }
            }
#endif
        }
        .clipShape(shape)
        // Separate filled scrim shape carries the shadow so streaming chat underneath never re-blurs it.
        .background {
            let isDark = colorScheme == .dark
            shape
                .fill((isDark ? Color.black : Color.white).opacity(isDark ? 0.3 : 0.34))
                .shadow(
                    color: solid != nil ? .black.opacity(0.1) : .black.opacity(isDark ? 1 : 0.65),
                    radius: solid != nil ? 18 : 28,
                    y: solid != nil ? 6 : 10
                )
        }
        .pointerStyle(.default)
        .onChange(of: runtime.threadID) {
            selectedFilter = nil
            isCommitExpanded = false
            gitError = nil
            isBranchMenuPresented = false
            pendingBranchSwitch = nil
        }
        .alert("New branch", isPresented: $isNamingBranch) {
            TextField("Branch name", text: $branchName)
            Button("Create") {
                if let directory { createBranch(directory: directory) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New branch", isPresented: $isNamingProjectBranch) {
            TextField("Branch name", text: $branchName)
            // Only an empty chat moves into a worktree, as with the chest's own worktree button.
            if runtime.turns.isEmpty, model.project(runtime.thread?.projectID) != nil {
                Button("New worktree") {
                    if let directory { createWorktree(directory: directory) }
                }
            }
            Button("Create here") {
                if let directory { createBranch(directory: directory) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This chat works in the project folder itself. Creating a branch here moves the folder to it; a worktree keeps the folder where it is.")
        }
        .alert("Switch the project folder?", isPresented: Binding(
            get: { pendingBranchSwitch != nil },
            set: { if !$0 { pendingBranchSwitch = nil } }
        ), presenting: pendingBranchSwitch) { name in
            Button("Switch") {
                if let directory { switchBranch(name, directory: directory) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This chat works in the project folder itself. Switching it moves the folder to another branch, and new chats and worktrees will start from that branch. To work on another branch without moving the folder, create a worktree instead.")
        }
        .alert("New worktree", isPresented: $isNamingWorktree) {
            TextField("Branch name", text: $branchName)
            Button("Create") {
                if let directory { createWorktree(directory: directory) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename branch", isPresented: $isRenamingBranch) {
            TextField("Branch name", text: $branchName)
            Button("Rename") {
                if let directory { renameBranch(directory: directory) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename a pushed branch?", isPresented: Binding(
            get: { pushedRename != nil },
            set: { if !$0 { pushedRename = nil } }
        ), presenting: pushedRename) { rename in
            Button("Rename") {
                let threadID = runtime.threadID
                let currentDirectory = directory
                Task {
                    await model.renameWorktreeBranch(threadID, to: rename.name)
                    if let currentDirectory {
                        await git.refresh(currentDirectory)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { rename in
            Text(verbatim: String(format: Chrome.localized("This branch is pushed as %@. Only the local name changes: the remote branch and any pull request keep the old name, and pushing may need its upstream set again."), rename.upstream))
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        let pinHelp = Chrome.localized(
            runtime.isChestPinned ? "Keep toolbox open" : "Close toolbox when clicking outside"
        )
        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                ChestTabButton(isSelected: runtime.chestTab == .outputs) {
                    runtime.chestTab = .outputs
                } label: {
                    Text(verbatim: Chrome.localized("Outputs"))
                }

                ChestTabButton(isSelected: runtime.chestTab == .changes) {
                    if runtime.chestTab != .changes {
                        runtime.openGeneralChanges()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: Chrome.localized("Changes · Git"))
                        if let stats = runtime.changeStats {
                            DiffStatLabel(additions: stats.additions, deletions: stats.deletions)
                        }
                    }
                }

                ChestTabButton(isSelected: runtime.chestTab == .terminal) {
                    runtime.chestTab = .terminal
                } label: {
                    Text(verbatim: Chrome.localized("Terminal"))
                }
            }
            .padding(2)
            .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))

            Spacer(minLength: 8)

            Button {
                runtime.isChestPinned.toggle()
            } label: {
                Label {
                    Text(verbatim: pinHelp)
                } icon: {
                    Image(systemName: runtime.isChestPinned ? "pin.fill" : "pin")
                }
            }
            .chromePillButton(.regular, prominent: runtime.isChestPinned, iconOnly: true)
            .help(Text(verbatim: pinHelp))
            .accessibilityLabel(Text(verbatim: pinHelp))

            ChromeCircleButton(symbol: "xmark", help: "Close toolbox") {
                withAnimation(Chrome.panelSlide) {
                    runtime.isChestOpen = false
                }
            }
        }
    }

    // MARK: - Outputs Tab

    private var outputsTab: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterPill(title: "All", kind: nil, count: artifacts.count)
                    filterPill(title: "Documents", kind: .document, count: count(for: .document))
                    filterPill(title: "Webpages", kind: .webpage, count: count(for: .webpage))
                    filterPill(title: "Images", kind: .image, count: count(for: .image))
                    filterPill(title: "Videos", kind: .video, count: count(for: .video))
                }
                .padding(.horizontal, 12)
            }
            .fixedSize(horizontal: false, vertical: true)

            if filteredArtifacts.isEmpty {
                Group {
                    if artifactLoadCount > 0 && artifacts.isEmpty {
                        ProgressView()
                    } else {
                        ContentUnavailableView(
                            "No outputs yet",
                            systemImage: "square.grid.2x2",
                            description: Text("Documents, webpages, images and videos created in this chat appear here.")
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredArtifacts, id: \.path) { artifact in
                            ChestArtifactRow(
                                artifact: artifact,
                                subtitle: artifactSubtitle(for: artifact),
                                onOpen: { NSWorkspace.shared.open(URL(fileURLWithPath: artifact.path)) },
                                onMention: artifact.mentionPath.map { mentionPath in
                                    { runtime.insertFileMention(mentionPath) }
                                },
                                onReveal: { Workspace.revealInFinder(artifact.path) }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
        .task(id: outputsLoadKey) {
            artifactLoadCount += 1
            defer { artifactLoadCount = max(0, artifactLoadCount - 1) }
            let items = runtime.entries.map(\.item)
            let turns = runtime.turns
            let collected = await ThreadArtifactCollector.collect(
                entries: items,
                turns: turns,
                workingDirectory: directory
            )
            guard !Task.isCancelled else { return }
            artifacts = collected
        }
    }

    private func filterPill(title: String, kind: ThreadArtifactKind?, count: Int) -> some View {
        let isSelected = selectedFilter == kind
        return Button {
            selectedFilter = kind
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: Chrome.localized(title))
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(Chrome.secondaryText))
                        .monospacedDigit()
                }
            }
        }
        .chromePillButton(.compact, prominent: isSelected)
    }

    private func count(for kind: ThreadArtifactKind) -> Int {
        artifacts.reduce(into: 0) { total, artifact in
            if artifact.kind == kind { total += 1 }
        }
    }

    private func artifactSubtitle(for artifact: ThreadArtifact) -> String {
        var parts: [String] = []
        if !artifact.displayPath.isEmpty {
            parts.append(artifact.displayPath)
        }
        if let turnText = Self.formattedTurn(artifact.turnIndex) {
            parts.append(turnText)
        }
        if let sizeText = Self.formattedByteCount(artifact.fileSize) {
            parts.append(sizeText)
        }
        return parts.joined(separator: " · ")
    }

    private static func formattedTurn(_ index: Int?) -> String? {
        guard let index else { return nil }
        return String(format: Chrome.localized("Turn %lld"), index + 1)
    }

    private static func formattedByteCount(_ value: Int64?) -> String? {
        guard let value, value > 0 else { return nil }
        return AppFormatting.fileByteCount.string(fromByteCount: value)
    }

    private static func formattedByteCount(_ value: Int?) -> String? {
        guard let value, value > 0 else { return nil }
        return AppFormatting.fileByteCount.string(fromByteCount: Int64(value))
    }

    // MARK: - Changes & Git Tab

    private func changesTab(panelWidth: CGFloat) -> some View {
        VStack(spacing: 8) {
            DiffInspector(runtime: runtime, embeddedInChest: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let directory, git.directory == directory, git.isRepository {
                gitContainer(directory: directory, panelWidth: panelWidth)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
        }
    }

    private func gitContainer(directory: String, panelWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            worktreeBranchRow(directory: directory, panelWidth: panelWidth)

            gitActionRow(directory: directory)

            if let gitError {
                HStack(alignment: .top, spacing: 6) {
                    Text(verbatim: gitError)
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        self.gitError = nil
                    } label: {
                        Label {
                            Text("Dismiss")
                        } icon: {
                            Image(systemName: "xmark")
                        }
                    }
                    .chromePillButton(.compact, iconOnly: true)
                    .help(Text(verbatim: Chrome.localized("Dismiss")))
                }
            }

            if isCommitExpanded {
                inlineCommitBox(directory: directory)
            }
        }
        .padding(10)
        .background(Chrome.overlay(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func worktreeBranchRow(directory: String, panelWidth: CGFloat) -> some View {
        let isCompact = panelWidth < 430
        let symbol = runtime.thread?.worktreePath != nil ? "square.stack.3d.up" : "arrow.triangle.branch"
        let title = git.activity ?? git.status?.branch ?? "Detached"

        return HStack(spacing: 6) {
            ChestBranchWidthCap(maxWidth: max(110, panelWidth - 250)) {
                Button {
                    isBranchMenuPresented.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image.themed(symbol)
                            .font(Chrome.inlineIconFont)
                        Text(verbatim: Chrome.localized(title))
                            .font(.ui(size: 12.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(Chrome.chevronFont)
                            .foregroundStyle(Chrome.secondaryText)
                    }
                    .padding(.horizontal, Chrome.capsuleHorizontalPadding)
                    .frame(height: Chrome.capsuleContentHeight)
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .chromeGlassCapsule()
                .modifier(ChestBranchHoverForeground(isActive: isBranchMenuPresented))
                .help(Text(verbatim: Chrome.localized("Branch")))
                .pointerStyle(.default)
                .background { NoWindowDragArea() }
                .anchoredPopover(isPresented: $isBranchMenuPresented, arrowEdge: .top) {
                    PopoverMenu {
                        PopoverSectionHeader("Switch branch")
                        ForEach(git.branches.prefix(25)) { branch in
                            PopoverItem(
                                branch.name,
                                isChecked: branch.isCurrent,
                                isEnabled: !branch.isCurrent && !runtime.isRunning
                            ) {
                                if runtime.thread?.worktreePath == nil {
                                    pendingBranchSwitch = branch.name
                                } else {
                                    switchBranch(branch.name, directory: directory)
                                }
                            }
                        }
                        PopoverDivider()
                        PopoverItem("New branch…", symbol: "plus") {
                            branchName = ""
                            if runtime.thread?.worktreePath == nil {
                                isNamingProjectBranch = true
                            } else {
                                isNamingBranch = true
                            }
                        }
                    }
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 6)

            if let thread = runtime.thread, let worktreePath = thread.worktreePath {
                if let branch = thread.branch {
                    Button {
                        branchName = branch
                        isRenamingBranch = true
                    } label: {
                        Label("Rename branch", systemImage: "pencil")
                    }
                    .chromePillButton(.compact, iconOnly: isCompact)
                    .disabled(runtime.isHydraMerging)
                    .help(Text(verbatim: Chrome.localized("Rename branch")))
                    .accessibilityLabel(Text(verbatim: Chrome.localized("Rename branch")))
                    .layoutPriority(2)
                }

                Button {
                    Workspace.revealInFinder(worktreePath)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .chromePillButton(.compact, iconOnly: isCompact)
                .help(Text(verbatim: Chrome.localized("Show worktree in Finder")))
                .accessibilityLabel(Text(verbatim: Chrome.localized("Show worktree in Finder")))
                .layoutPriority(2)
            } else if model.project(runtime.thread?.projectID) != nil,
                      runtime.thread?.worktreePath == nil,
                      runtime.turns.isEmpty {
                Button {
                    branchName = AppModel.suggestedBranchName(
                        title: runtime.thread?.title ?? ChatThread.untitled,
                        threadID: runtime.threadID
                    )
                    isNamingWorktree = true
                } label: {
                    Label("Use a new worktree for this thread", systemImage: "square.stack.3d.up")
                }
                .chromePillButton(.compact, iconOnly: isCompact)
                .help(Text(verbatim: Chrome.localized("Use a new worktree for this thread")))
                .accessibilityLabel(Text(verbatim: Chrome.localized("Use a new worktree for this thread")))
                .layoutPriority(2)
            }
        }
    }

    private func gitActionRow(directory: String) -> some View {
        let changed = git.status?.changedFiles ?? 0
        let ahead = git.status?.ahead ?? 0
        let hasBranch = git.status?.branch != nil
        let isBusy = git.activity != nil

        return HStack(spacing: 6) {
            if let activity = git.activity {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: Chrome.localized(activity))
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }
            } else {
                Text(verbatim: gitStatusSummary(changedFiles: changed))
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 6)

            Button("Commit…") {
                withAnimation(Chrome.panelSlide) {
                    isCommitExpanded.toggle()
                }
            }
            .chromePillButton(.compact, prominent: isCommitExpanded)
            .disabled((changed == 0 && !isCommitExpanded) || isBusy)

            Button {
                push(directory: directory)
            } label: {
                if ahead > 0 {
                    HStack(spacing: 3) {
                        Text("Push")
                        Text(verbatim: "↑\(ahead)")
                            .monospacedDigit()
                    }
                } else {
                    Text("Push")
                }
            }
            .chromePillButton(.compact)
            .disabled(!hasBranch || isBusy)

            Button("Create PR") {
                openPullRequest(directory: directory)
            }
            .chromePillButton(.compact)
            .disabled(!hasBranch || isBusy)

            if let url = git.remoteURL {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label {
                        Text("Open repository")
                    } icon: {
                        Image(systemName: "safari")
                    }
                }
                .chromePillButton(.compact, iconOnly: true)
                .help(Text(verbatim: Chrome.localized("Open repository")))
                .accessibilityLabel(Text("Open repository"))
            }
        }
    }

    private func gitStatusSummary(changedFiles: Int) -> String {
        switch changedFiles {
        case 0: Chrome.localized("Clean working tree")
        case 1: Chrome.localized("1 changed file")
        default: String(format: Chrome.localized("%d changed files"), changedFiles)
        }
    }

    private func inlineCommitBox(directory: String) -> some View {
        let bindableRuntime = Bindable(runtime)
        let canGenerate = model.textEngine(preferring: runtime.thread?.provider) != nil

        return VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: bindableRuntime.commitDraftMessage)
                    .font(.ui(.callout))
                    .scrollContentBackground(.hidden)
                    .padding(6)

                if runtime.commitDraftMessage.isEmpty {
                    Text(verbatim: isGeneratingCommit
                        ? Chrome.localized("Writing a message…")
                        : Chrome.localized("Commit message"))
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 68)
            .background(Chrome.overlay(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    Task { await generateCommitMessage(directory: directory) }
                } label: {
                    Label {
                        Text("Write for me")
                    } icon: {
                        if isGeneratingCommit {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                        }
                    }
                }
                .chromePillButton(.compact)
                .disabled(isGeneratingCommit || !canGenerate)
                .help(Text(verbatim: canGenerate
                    ? Chrome.localized("Write a commit message from these changes")
                    : Chrome.localized("Turn on text generation in Settings › Model selection")))

                Toggle("Push after committing", isOn: bindableRuntime.commitPushesAfter)
                    .toggleStyle(.checkbox)
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .disabled(git.status?.branch == nil)

                Spacer(minLength: 4)

                Button("Cancel", role: .cancel) {
                    withAnimation(Chrome.panelSlide) {
                        isCommitExpanded = false
                    }
                }
                .chromePillButton(.compact)

                Button("Commit") {
                    Task { await commit(directory: directory) }
                }
                .chromePillButton(.compact, prominent: true)
                .disabled(runtime.commitDraftMessage.trimmed.isEmpty || isCommitting || git.activity != nil)
            }
        }
        .task(id: "\(runtime.threadID.uuidString)-\(directory)") {
            if runtime.commitDraftMessage.trimmed.isEmpty {
                await generateCommitMessage(directory: directory)
            }
        }
    }

    private func generateCommitMessage(directory: String) async {
        guard let engine = model.textEngine(preferring: runtime.thread?.provider) else { return }
        isGeneratingCommit = true
        defer { isGeneratingCommit = false }
        let changes = await Git(directory).workingChanges()
        guard !Task.isCancelled else { return }
        if let text = await TextGeneration.commitMessage(
            summary: changes.summary,
            patch: changes.patch,
            instructions: "",
            engine: engine,
            directory: URL(fileURLWithPath: directory)
        ), !Task.isCancelled {
            runtime.commitDraftMessage = text
        }
    }

    private func commit(directory: String) async {
        let text = runtime.commitDraftMessage.trimmed
        guard !text.isEmpty else { return }
        isCommitting = true
        gitError = nil
        defer { isCommitting = false }
        let repository = Git(directory)
        let pushes = runtime.commitPushesAfter && git.status?.branch != nil
        let error = await git.perform("Committing") {
            try await repository.commitAll(message: text)
            if pushes { try await repository.push() }
        }
        await git.refresh(directory)
        if let error {
            gitError = error.localizedDescription
        } else {
            runtime.commitDraftMessage = ""
            runtime.commitPushesAfter = false
            withAnimation(Chrome.panelSlide) {
                isCommitExpanded = false
            }
        }
    }

    private func push(directory: String) {
        gitError = nil
        Task {
            let repository = Git(directory)
            if let error = await git.perform("Pushing", { try await repository.push() }) {
                gitError = error.localizedDescription
            }
            await git.refresh(directory)
        }
    }

    private func openPullRequest(directory: String) {
        gitError = nil
        Task {
            let repository = Git(directory)
            var url: URL?
            let error = await git.perform("Opening pull request") {
                try await repository.push()
                let subject = (try? await repository.output(["log", "-1", "--pretty=%s"]))?
                    .trimmed ?? ""
                let body = (try? await repository.output(["log", "-1", "--pretty=%b"]))?
                    .trimmed ?? ""
                url = try await repository.createPullRequest(
                    title: subject.isEmpty ? "Update" : subject,
                    body: body.isEmpty ? "Opened from Tivano." : body
                )
            }
            if let error {
                gitError = error.localizedDescription
            } else if let url {
                NSWorkspace.shared.open(url)
            }
            await git.refresh(directory)
        }
    }

    private func createWorktree(directory: String) {
        let typed = branchName
        let threadID = runtime.threadID
        Task {
            guard let project = model.project(runtime.thread?.projectID) else { return }
            var branch: String?
            if !AppModel.normalizedBranchName(typed).isEmpty {
                switch await model.checkBranchName(typed, in: project.path, renaming: nil) {
                case .accepted(let name), .pushed(let name, _):
                    branch = name
                case .rejected(let message):
                    model.alert = AppAlert(title: "Could not create a worktree", message: message)
                    return
                }
            }
            await model.createWorktree(for: threadID, branch: branch)
            await git.refresh(model.thread(threadID)?.worktreePath ?? directory)
        }
    }

    private func renameBranch(directory: String) {
        let typed = branchName
        let threadID = runtime.threadID
        Task {
            guard let old = model.thread(threadID)?.branch else { return }
            switch await model.checkBranchName(typed, in: directory, renaming: old) {
            case .accepted(let name):
                await model.renameWorktreeBranch(threadID, to: name)
                await git.refresh(directory)
            case .pushed(let name, let upstream):
                pushedRename = (name, upstream)
            case .rejected(let message):
                // An empty or unchanged name is no error; the alert just closes.
                if !message.isEmpty { model.alert = AppAlert(title: "Could not rename branch", message: message) }
            }
        }
    }

    private func switchBranch(_ name: String, directory: String) {
        Task {
            let repository = Git(directory)
            if let error = await git.perform("Switching", { try await repository.switchBranch(name) }) {
                model.alert = AppAlert(title: "Could not switch branch", message: error.localizedDescription)
            }
            await git.refresh(directory)
        }
    }

    private func createBranch(directory: String) {
        let name = branchName.trimmed.replacingOccurrences(of: " ", with: "-")
        guard !name.isEmpty else { return }
        Task {
            let repository = Git(directory)
            if let error = await git.perform("Creating", { try await repository.createBranch(name) }) {
                model.alert = AppAlert(title: "Could not create branch", message: error.localizedDescription)
            }
            await git.refresh(directory)
        }
    }

    // MARK: - Terminal Tab

    @ViewBuilder
    private var terminalTab: some View {
        if runtime.isTerminalVisible {
            VStack(spacing: 12) {
                Image(systemName: "terminal")
                    .font(.system(size: 26, weight: .regular))
                    .foregroundStyle(Chrome.secondaryText)
                Text("Terminal is docked at the bottom of this chat")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .multilineTextAlignment(.center)
                HStack(spacing: 8) {
                    Button("Move to toolbox") {
                        runtime.moveTerminalToChest()
                    }
                    .chromePillButton(.regular, prominent: true)
                    Button("Hide terminal") {
                        runtime.isTerminalVisible = false
                    }
                    .chromePillButton(.regular)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TerminalPanel(runtime: runtime, embeddedInChest: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
        }
    }
}

private struct ChestTabButton<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder var label: Label

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            label
                .font(.ui(.callout, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .frame(height: Chrome.capsuleContentHeight)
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
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ChestArtifactRow: View {
    let artifact: ThreadArtifact
    let subtitle: String
    let onOpen: () -> Void
    let onMention: (() -> Void)?
    let onReveal: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 20, alignment: .center)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: artifact.name)
                            .font(.ui(.body, weight: .medium))
                            .foregroundStyle(Chrome.primaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if !subtitle.isEmpty {
                            Text(verbatim: subtitle)
                                .font(.ui(.caption))
                                .foregroundStyle(Chrome.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)

            if isHovering {
                HStack(spacing: 4) {
                    if let onMention {
                        Button(action: onMention) {
                            Label {
                                Text("Reference in chat")
                            } icon: {
                                Image(systemName: "at")
                            }
                        }
                        .chromePillButton(.compact, iconOnly: true)
                        .help(Text(verbatim: Chrome.localized("Reference in chat")))
                        .accessibilityLabel(Text("Reference in chat"))
                    }

                    Button(action: onReveal) {
                        Label {
                            Text("Show in Finder")
                        } icon: {
                            Image(systemName: "folder")
                        }
                    }
                    .chromePillButton(.compact, iconOnly: true)
                    .help(Text(verbatim: Chrome.localized("Show in Finder")))
                    .accessibilityLabel(Text("Show in Finder"))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Chrome.overlay(isHovering ? 0.06 : 0.03),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }

    private var symbol: String {
        switch artifact.kind {
        case .document: "doc.richtext"
        case .webpage: "globe"
        case .image: "photo"
        case .video: "film"
        }
    }
}

private struct ChestBranchWidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let limit = proposal.width.map { min($0, maxWidth) } ?? maxWidth
        let fitted = child.sizeThatFits(ProposedViewSize(width: limit, height: proposal.height))
        return CGSize(width: min(fitted.width, maxWidth), height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct ChestBranchHoverForeground: ViewModifier {
    var isActive = false
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Chrome.primaryText.opacity(isHovering || isActive ? 1 : 0.92))
            .onHover { hovering in
                guard isHovering != hovering else { return }
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
    }
}
