import SwiftUI

struct CommandPalette: View {
    @Environment(AppModel.self) private var model

    @Environment(\.colorScheme) private var colorScheme

    @State private var query = ""
    @State private var selection = 0
    /// The rows for the query as the library stands: built when either changes, not on
    /// every arrow key or selection change.
    @State private var items: [Item] = []
    @State private var threadCandidates: [(thread: ChatThread, searchTitle: String)] = []
    @State private var activeCandidatesByID: [UUID: ChatThread] = [:]
    @State private var activeScopeIDs: Set<UUID> = []
    @State private var archivedCandidates: [(thread: ChatThread, searchTitle: String)] = []
    @State private var archivedCandidatesByID: [UUID: ChatThread] = [:]
    @State private var allArchivedThreads: [ChatThread] = []
    @State private var allArchivedIDs: Set<UUID> = []
    @State private var projectCandidates: [(project: Project, searchName: String)] = []
    @State private var activeSearch: ThreadSearchResult = .empty
    @State private var archivedSearch: ThreadSearchResult = .empty
    @State private var searchResultsQuery = ""
    @State private var indexRevision: UInt64 = ThreadSearchIndex.shared.revision
    @FocusState private var isFocused: Bool
    @State private var worktreeProjectID: UUID?
    @State private var changesDirectory: String?

    private struct RepositoryContext: Equatable {
        let projectID: UUID?
        let projectPath: String?
        let directory: String?
    }

    private var repositoryContext: RepositoryContext {
        let project = model.currentProject
        let directory = model.selectedThread.flatMap { try? model.executionDirectory(for: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        return RepositoryContext(projectID: project?.id, projectPath: project?.path, directory: directory)
    }

    private struct LibraryKey: Equatable {
        var threadsRevision: UInt64
        var projectsRevision: UInt64
    }

    private struct SearchTaskKey: Equatable {
        var threadsRevision: UInt64
        var indexRevision: UInt64
        var trimmedQuery: String
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Item: Identifiable {
        let id: String
        let title: String
        var subtitle: String?
        var icon: ProjectIcon?
        let symbol: String
        var shortcut: String?
        let perform: () -> Void
    }

    var body: some View {
        ZStack(alignment: .top) {
            // A dark window needs more of a wash than a light one to push the palette
            // forward; a single fixed value read as nothing at all in dark themes.
            Color.black.opacity(colorScheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { close() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Chrome.secondaryText)
                    TextField("Search threads, projects and actions", text: $query)
                        .textFieldStyle(.plain)
                        .font(.ui(.title3))
                        .focused($isFocused)
                        .onSubmit { run(items) }
                        .onKeyPress(.upArrow) {
                            selection = max(0, selection - 1)
                            return .handled
                        }
                        .onKeyPress(.downArrow) {
                            selection = min(max(0, items.count - 1), selection + 1)
                            return .handled
                        }
                        .onKeyPress(.escape) {
                            close()
                            return .handled
                        }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 15)
                if items.isEmpty {
                    // Never a blank box: a query that matches nothing says so rather
                    // than leaving the field alone above an empty panel.
                    Text("Nothing matches “\(query)”")
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 16)
                } else {
                    VStack(spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            row(item, isSelected: index == selection)
                                // Hovering moves the selection, so the pointer and the
                                // arrow keys never disagree about what Return will run.
                                .onHover { hovering in
                                    if hovering, selection != index { selection = index }
                                }
                                .onTapGesture {
                                    selection = index
                                    run(items)
                                }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
            }
            .frame(width: 600)
            .modifier(PaletteSurface())
            .padding(.top, 72)
        }
        .pointerStyle(.default)
        .onAppear { isFocused = true }
        .task(id: repositoryContext) {
            let context = repositoryContext
            worktreeProjectID = nil
            changesDirectory = nil
            refreshItems(preservingSelection: true)
            if let path = context.projectPath, !path.isEmpty, await Git(path).isRepository(), !Task.isCancelled {
                worktreeProjectID = context.projectID
            }
            if let directory = context.directory, await Git(directory).isRepository(), !Task.isCancelled {
                changesDirectory = directory
            }
            guard !Task.isCancelled else { return }
            refreshItems(preservingSelection: true)
        }
        .task(id: SearchTaskKey(
            threadsRevision: model.threadsRevision,
            indexRevision: trimmedQuery.isEmpty ? 0 : indexRevision,
            trimmedQuery: trimmedQuery
        )) {
            let queryText = trimmedQuery
            guard !queryText.isEmpty else {
                let hadResults = !activeSearch.orderedIDs.isEmpty
                    || !activeSearch.snippets.isEmpty
                    || activeSearch.totalCount > 0
                    || !archivedSearch.orderedIDs.isEmpty
                    || !archivedSearch.snippets.isEmpty
                    || archivedSearch.totalCount > 0
                    || !searchResultsQuery.isEmpty
                activeSearch = .empty
                archivedSearch = .empty
                searchResultsQuery = ""
                if hadResults {
                    refreshItems(preservingSelection: true)
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let activeScope = activeScopeIDs
            let archivedScope = allArchivedIDs
            async let activeResult = ThreadSearchIndex.shared.search(
                query: queryText,
                scopeIDs: activeScope,
                limit: 12,
                snippetLimit: 10
            )
            async let archivedResult = ThreadSearchIndex.shared.search(
                query: queryText,
                scopeIDs: archivedScope,
                limit: max(archivedScope.count, 1),
                snippetLimit: 4
            )
            let (nextActive, nextArchived) = await (activeResult, archivedResult)
            guard !Task.isCancelled else { return }
            activeSearch = nextActive
            archivedSearch = nextArchived
            searchResultsQuery = queryText
            refreshItems(preservingSelection: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: ThreadSearchIndex.didUpdateNotification)) { _ in
            guard !trimmedQuery.isEmpty else { return }
            indexRevision = ThreadSearchIndex.shared.revision
        }
        .onChange(of: query) {
            selection = 0
            indexRevision = ThreadSearchIndex.shared.revision
            if searchResultsQuery != trimmedQuery {
                activeSearch = .empty
                archivedSearch = .empty
                searchResultsQuery = ""
            }
            items = results
        }
        .onChange(of: model.selectedThreadID) { refreshItems(preservingSelection: true) }
        .onChange(of: LibraryKey(
            threadsRevision: model.threadsRevision,
            projectsRevision: model.projectsRevision
        ), initial: true) { _, _ in
            let active = model.threads
                .filter { $0.isStandaloneListCandidate }
                .sorted { $0.updatedAt > $1.updatedAt }
                .map { (thread: $0, searchTitle: $0.displayTitle.lowercased()) }
            let allArchived = model.threads.filter(\.isArchived)
            let archived = allArchived
                .filter { !$0.isInPanel && !$0.isHydraHead }
                .sorted { $0.updatedAt > $1.updatedAt }
                .map { (thread: $0, searchTitle: $0.displayTitle.lowercased()) }
            threadCandidates = active
            activeCandidatesByID = Dictionary(
                active.map { ($0.thread.id, $0.thread) },
                uniquingKeysWith: { first, _ in first }
            )
            activeScopeIDs = Set(active.map { $0.thread.id })
            archivedCandidates = archived
            archivedCandidatesByID = Dictionary(
                archived.map { ($0.thread.id, $0.thread) },
                uniquingKeysWith: { first, _ in first }
            )
            allArchivedThreads = allArchived
            allArchivedIDs = Set(allArchived.map(\.id))
            projectCandidates = model.projects.map { (project: $0, searchName: $0.name.lowercased()) }
            refreshItems(preservingSelection: true)
        }
    }

    private func row(_ item: Item, isSelected: Bool) -> some View {
        HStack(spacing: 12) {
            Group {
                if item.icon != nil {
                    ProjectIconMark(icon: item.icon, size: 13)
                } else {
                    Image(systemName: item.symbol)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if let shortcut = item.shortcut {
                Text(shortcut)
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(Color.clear), in: .rect(cornerRadius: 12, style: .continuous))
        .contentShape(.rect)
        // A tap gesture on its own is invisible to VoiceOver: the row reads as one
        // element that says it can be run, and says which one Return will run.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func refreshItems(preservingSelection: Bool) {
        let selectedID = preservingSelection && items.indices.contains(selection) ? items[selection].id : nil
        let next = results
        items = next
        if let selectedID, let newIndex = next.firstIndex(where: { $0.id == selectedID }) {
            selection = newIndex
        } else if next.isEmpty {
            selection = 0
        } else if selection >= next.count {
            selection = next.count - 1
        }
    }

    private var results: [Item] {
        let queryText = trimmedQuery
        let needle = queryText.lowercased()
        // Chords come from the shortcut store, so the column never shows a key the user
        // has remapped away, and shows nothing at all once a chord is cleared.
        var actions = [
            Item(id: "new-thread", title: Chrome.localized("New thread"), symbol: "plus.bubble", shortcut: ShortcutStore.label(for: .newThread)) {
                WindowManager.shared.hideSettings()
                model.newThread()
            },
            Item(id: "add-project", title: Chrome.localized("Add project"), symbol: "folder.badge.plus", shortcut: ShortcutStore.label(for: .addProject)) {
                model.chooseProjectFolder()
            },
        ]
        if let project = model.currentProject, worktreeProjectID == project.id {
            actions.insert(Item(id: "new-worktree", title: Chrome.localized("New thread in worktree"), symbol: "arrow.triangle.branch", shortcut: ShortcutStore.label(for: .newWorktreeThread)) {
                Task { @MainActor in
                    guard await Git(project.path).isRepository(), model.currentProject?.id == project.id else { return }
                    WindowManager.shared.hideSettings()
                    model.newThread(affiliation: .project(project.id), workspace: .worktree)
                }
            }, at: 1)
        }
        if !SettingsNavigation.shared.isPresented,
           let threadID = model.selectedThreadID {
            let runtime = model.runtime(for: threadID)
            actions.append(Item(id: "terminal", title: Chrome.localized("Toggle terminal"), symbol: "terminal", shortcut: ShortcutStore.label(for: .toggleTerminal)) {
                runtime.toggleTerminal()
            })
            if let directory = repositoryContext.directory, changesDirectory == directory {
                actions.append(Item(id: "changes", title: Chrome.localized("Toggle changes"), symbol: "plusminus", shortcut: ShortcutStore.label(for: .toggleChanges)) {
                    runtime.toggleDiff()
                })
            }
            actions.append(Item(id: "archive-thread", title: Chrome.localized("Archive thread"), symbol: "archivebox", shortcut: ShortcutStore.label(for: .archiveThreadDirect)) {
                withAnimation(Chrome.panelSlide) { model.archive(threadID) }
            })
        }
        actions.append(Item(id: "settings", title: Chrome.localized("Settings"), symbol: "gearshape", shortcut: ShortcutStore.label(for: .openSettings)) {
            WindowManager.shared.showSettings()
        })

        let maxTotalRows = 12
        if needle.isEmpty {
            let threads = threadCandidates.prefix(6).map { candidate in
                let thread = candidate.thread
                return Item(
                    id: thread.id.uuidString,
                    title: thread.displayTitle,
                    subtitle: model.project(thread.projectID)?.name ?? (thread.affiliation == .standalone ? Chrome.localized("Task") : nil),
                    symbol: "bubble.left"
                ) {
                    WindowManager.shared.hideSettings()
                    model.openThread(thread.id)
                }
            }
            return Array((Array(threads) + actions).prefix(maxTotalRows))
        }

        let effectiveActiveSearch = searchResultsQuery == queryText ? activeSearch : .empty
        let effectiveArchivedSearch = searchResultsQuery == queryText ? archivedSearch : .empty

        let matchingActions = actions.filter { $0.title.lowercased().contains(needle) }
        let projects: [Item] = projectCandidates
            .filter { $0.searchName.contains(needle) }
            .prefix(maxTotalRows)
            .map { candidate in
                let project = candidate.project
                return Item(id: project.id.uuidString, title: String(format: Chrome.localized("New thread in %@"), project.name), subtitle: project.path, icon: project.icon, symbol: "folder") {
                    WindowManager.shared.hideSettings()
                    model.newThread(in: project)
                }
            }

        let titleMatchedActive = threadCandidates.filter { $0.searchTitle.contains(needle) }
        var seenActiveIDs = Set(titleMatchedActive.map { $0.thread.id })
        var activeThreadItems: [Item] = titleMatchedActive.map { candidate in
            let thread = candidate.thread
            return Item(
                id: thread.id.uuidString,
                title: thread.displayTitle,
                subtitle: model.project(thread.projectID)?.name ?? (thread.affiliation == .standalone ? Chrome.localized("Task") : nil),
                symbol: "bubble.left"
            ) {
                WindowManager.shared.hideSettings()
                model.openThread(thread.id)
            }
        }
        for id in effectiveActiveSearch.orderedIDs {
            guard seenActiveIDs.insert(id).inserted, let thread = activeCandidatesByID[id] else { continue }
            let projectName = model.project(thread.projectID)?.name
            let subtitle: String?
            if let snippet = effectiveActiveSearch.snippets[thread.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !snippet.isEmpty {
                subtitle = projectName.map { "\($0) · \(snippet)" } ?? snippet
            } else {
                subtitle = projectName ?? (thread.affiliation == .standalone ? Chrome.localized("Task") : nil)
            }
            activeThreadItems.append(Item(
                id: thread.id.uuidString,
                title: thread.displayTitle,
                subtitle: subtitle,
                symbol: "bubble.left"
            ) {
                WindowManager.shared.hideSettings()
                model.openThread(thread.id)
            })
        }
        let activeThreadLimit = projects.isEmpty ? maxTotalRows : 10
        if activeThreadItems.count > activeThreadLimit {
            activeThreadItems = Array(activeThreadItems.prefix(activeThreadLimit))
        }

        let primaryItems = matchingActions + activeThreadItems + projects

        let titleMatchedArchived = archivedCandidates.filter { $0.searchTitle.contains(needle) }.map { $0.thread }
        var seenArchivedIDs = Set(titleMatchedArchived.map(\.id))
        var matchedArchivedThreads = titleMatchedArchived
        for id in effectiveArchivedSearch.orderedIDs {
            guard seenArchivedIDs.insert(id).inserted, let thread = archivedCandidatesByID[id] else { continue }
            matchedArchivedThreads.append(thread)
        }

        let archiveFilter = ArchiveFilter(query: queryText)
        var allMatchedArchivedIDs = Set(effectiveArchivedSearch.orderedIDs)
        allMatchedArchivedIDs.formUnion(seenArchivedIDs)
        for thread in allArchivedThreads where archiveFilter.matchesSearch(thread) {
            allMatchedArchivedIDs.insert(thread.id)
        }
        let totalArchivedMatches = allMatchedArchivedIDs.count

        let maxDirectArchived = 3
        let maxArchivedAreaWhenCrowded = 3
        let candidateDirectCount = min(matchedArchivedThreads.count, maxDirectArchived)
        let desiredArchivedRows: Int
        if totalArchivedMatches == 0 {
            desiredArchivedRows = 0
        } else if totalArchivedMatches > candidateDirectCount {
            desiredArchivedRows = candidateDirectCount + 1
        } else {
            desiredArchivedRows = candidateDirectCount
        }

        let archivedBudget: Int
        if primaryItems.count + desiredArchivedRows <= maxTotalRows {
            archivedBudget = desiredArchivedRows
        } else {
            archivedBudget = min(desiredArchivedRows, maxArchivedAreaWhenCrowded)
        }
        let shownPrimary = Array(primaryItems.prefix(maxTotalRows - archivedBudget))
        let remainingForArchived = maxTotalRows - shownPrimary.count

        let shownArchivedThreads: [ChatThread]
        let needsFoldRow: Bool
        if totalArchivedMatches == 0 || remainingForArchived == 0 {
            shownArchivedThreads = []
            needsFoldRow = false
        } else if totalArchivedMatches <= min(matchedArchivedThreads.count, min(maxDirectArchived, remainingForArchived)) {
            shownArchivedThreads = Array(matchedArchivedThreads.prefix(totalArchivedMatches))
            needsFoldRow = false
        } else {
            let directLimit = min(maxDirectArchived, max(0, remainingForArchived - 1))
            shownArchivedThreads = Array(matchedArchivedThreads.prefix(directLimit))
            needsFoldRow = totalArchivedMatches > shownArchivedThreads.count
        }

        let archivedLabel = Chrome.localized("Archived")
        let archivedItems = shownArchivedThreads.map { thread in
            let subtitle: String
            if let snippet = effectiveArchivedSearch.snippets[thread.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !snippet.isEmpty {
                subtitle = "\(archivedLabel) · \(snippet)"
            } else if let projectName = model.project(thread.projectID)?.name {
                subtitle = "\(archivedLabel) · \(projectName)"
            } else {
                subtitle = archivedLabel
            }
            return Item(
                id: thread.id.uuidString,
                title: thread.displayTitle,
                subtitle: subtitle,
                symbol: "archivebox"
            ) {
                WindowManager.shared.hideSettings()
                model.unarchive(thread.id)
                model.openThread(thread.id)
            }
        }

        var finalItems = shownPrimary + archivedItems
        if needsFoldRow {
            finalItems.append(Item(
                id: "show-all-archived-matches",
                title: String(format: Chrome.localized("Show all %lld archived matches"), Int64(totalArchivedMatches)),
                symbol: "archivebox"
            ) {
                SettingsNavigation.shared.openArchivedChatsSearch(query: queryText)
            })
        }
        return finalItems
    }

    private func run(_ items: [Item]) {
        guard items.indices.contains(selection) else { return }
        let item = items[selection]
        close()
        item.perform()
    }

    private func close() {
        model.isCommandPalettePresented = false
    }
}

private struct PaletteSurface: ViewModifier {
    @Environment(\.solidSurfaces) private var solid

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        content
            .background {
                if let solid {
                    shape
                        .fill(solid.elevated)
                        .shadow(color: .black.opacity(0.1), radius: 18, y: 6)
                }
            }
            .clipShape(SwitchableClip(shape: shape, isOn: solid != nil))
            .chromeGlassEffect(solid == nil ? .regular : .identity, in: shape)
            .overlay {
                if let solid {
                    shape.strokeBorder(solid.hairline, lineWidth: 1)
                }
            }
    }
}
