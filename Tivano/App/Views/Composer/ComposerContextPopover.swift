import AppKit
import SwiftUI

/// Centralized icon definition for `ContextAddButton` using the custom 16×16 open-counter
/// `@` vector glyph (D1, 1.5 stroke proportion).
enum ContextTriggerGlyph {
    case openAt

    static let current: Self = .openAt

    @MainActor @ViewBuilder
    func icon(size: CGFloat) -> some View {
        switch self {
        case .openAt:
            // OpenAtShape inks 13/16 of its viewBox (r=5.75 + half 1.5 stroke); size it
            // with TypeScale (18pt in 28pt main composer, 19pt in 30pt Quick Chat at default
            // ui=14) so its inked diameter (~14.6pt) balances optically with the adjacent
            // permission shield and context ring without crowding the button frame or dot.
            let baseStockSize: CGFloat = size >= 30 ? 18 : 17
            let glyphSize = min(TypeScale.shared.ui(baseStockSize), max(14, size - 8))
            OpenAtShape()
                .stroke(
                    style: StrokeStyle(
                        lineWidth: 1.5 * (glyphSize / 16.0),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
                .frame(width: glyphSize, height: glyphSize)
        }
    }
}

/// Exact 16×16 vector geometry for D1 ("开放式纤巧 @"):
/// `<circle cx="7.9" cy="8.0" r="2.35"/>`
/// `<path d="M10.25 5.65V8.8A1.75 1.75 0 0 0 13.75 8.8V8.0A5.75 5.75 0 1 0 11.38 12.65"/>`
private struct OpenAtShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()

        // Inner counter circle: <circle cx="7.9" cy="8.0" r="2.35"/>
        path.addEllipse(in: CGRect(x: 7.9 - 2.35, y: 8.0 - 2.35, width: 4.7, height: 4.7))

        // Stem: M10.25 5.65 V8.8
        path.move(to: CGPoint(x: 10.25, y: 5.65))
        path.addLine(to: CGPoint(x: 10.25, y: 8.8))

        // Bottom U-turn: A1.75 1.75 0 0 0 13.75 8.8
        // In SwiftUI's y-down space, `clockwise: true` decreases angle (counter-clockwise on screen), matching SVG sweep = 0.
        path.addArc(
            center: CGPoint(x: 12.0, y: 8.8),
            radius: 1.75,
            startAngle: .radians(.pi),
            endAngle: .radians(0),
            clockwise: true
        )

        // Right riser: V8.0
        path.addLine(to: CGPoint(x: 13.75, y: 8.0))

        // Outer open counter arc: A5.75 5.75 0 1 0 11.38 12.65 (SVG F.6.5 endpoint-to-center; large-arc = 1, sweep = 0 -> clockwise: true)
        let p1x = 13.75, p1y = 8.0
        let p2x = 11.38, p2y = 12.65
        let outerRadius = 5.75
        let dx = (p1x - p2x) / 2
        let dy = (p1y - p2y) / 2
        let d2 = dx * dx + dy * dy
        let coef = sqrt(max(0, (outerRadius * outerRadius - d2) / d2))
        let cx = (p1x + p2x) / 2 + coef * dy
        let cy = (p1y + p2y) / 2 - coef * dx
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: outerRadius,
            startAngle: .radians(atan2(p1y - cy, p1x - cx)),
            endAngle: .radians(atan2(p2y - cy, p2x - cx)),
            clockwise: true
        )

        let transform = CGAffineTransform(
            a: rect.width / 16.0,
            b: 0,
            c: 0,
            d: rect.height / 16.0,
            tx: rect.minX,
            ty: rect.minY
        )
        return path.applying(transform)
    }
}

/// Borderless icon trigger in the composer's trailing control cluster that opens the unified
/// context chest popover (workspace files, recent downloads, other chats, and skills).
struct ContextAddButton: View {
    @Binding var isPresented: Bool
    var size: CGFloat = Chrome.capsuleContentHeight
    var activeCount: Int = 0
    @ViewBuilder let popoverContent: () -> ComposerContextPopover

    @State private var isHovering = false

    init(
        isPresented: Binding<Bool>,
        size: CGFloat = Chrome.capsuleContentHeight,
        activeCount: Int = 0,
        @ViewBuilder popoverContent: @escaping () -> ComposerContextPopover
    ) {
        self._isPresented = isPresented
        self.size = size
        self.activeCount = activeCount
        self.popoverContent = popoverContent
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            ContextTriggerGlyph.current.icon(size: size)
                .foregroundStyle(iconStyle)
                .frame(width: size, height: size)
                .background {
                    if isPresented {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(.tint.opacity(0.15))
                    } else if isHovering {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Chrome.overlay(0.08))
                    }
                }
                .overlay {
                    if isPresented {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(.tint.opacity(0.28), lineWidth: 0.75)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if activeCount > 0 && !isPresented {
                        Circle()
                            .fill(.tint)
                            .frame(width: 4.5, height: 4.5)
                            .padding(4)
                    }
                }
                .animation(Chrome.hover, value: isPresented)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .help(Text(verbatim: Chrome.localized("Add files, chats, or skills")))
        .accessibilityLabel(Text(verbatim: Chrome.localized("Add files, chats, or skills")))
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent) {
            popoverContent()
        }
    }

    private var iconStyle: AnyShapeStyle {
        if isPresented { return AnyShapeStyle(.tint) }
        if isHovering { return AnyShapeStyle(Chrome.primaryText) }
        if activeCount > 0 { return AnyShapeStyle(Chrome.primaryText.opacity(0.88)) }
        return AnyShapeStyle(Chrome.secondaryText)
    }
}

/// Unified context picker popover shared by the main composer and Quick Chat:
/// searches and toggles workspace `@file` mentions, recent download attachments,
/// cross-thread `@chat` references (across all projects and standalone chats), and `/skills`.
struct ComposerContextPopover: View {
    enum ThreadScope: Hashable {
        case all
        case currentProject
        case standalone
        case project(UUID, String)

        var title: String {
            switch self {
            case .all: Chrome.localized("All chats")
            case .currentProject: Chrome.localized("Current project")
            case .standalone: Chrome.localized("Standalone")
            case .project(_, let name): name
            }
        }

        var symbol: String? {
            switch self {
            case .all, .currentProject: nil
            case .standalone: "sparkles"
            case .project: "folder"
            }
        }
    }

    private enum Tab: String, CaseIterable, Identifiable {
        case all
        case files
        case chats
        case skills

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: Chrome.localized("All")
            case .files: Chrome.localized("Files")
            case .chats: Chrome.localized("Chats")
            case .skills: Chrome.localized("Skills")
            }
        }
    }

    private struct ThreadSearchKey: Equatable {
        let query: String
        let tab: Tab
        let scope: ThreadScope
        let currentThreadID: UUID?
        let preferredProjectID: UUID?
    }

    private struct FileSearchKey: Equatable {
        let query: String
        let tab: Tab
        let workingDirectory: String?
    }

    private struct ThreadRowEntry: Identifiable {
        let thread: ChatThread
        let detail: String
        var id: UUID { thread.id }
    }

    private struct ThreadScopeBadge: Equatable {
        let label: String
        let symbol: String
    }

    private struct SkillEntry: Identifiable {
        let id: String
        let name: String
        let detail: String
        let isBuiltIn: Bool
        let isPlan: Bool
        let command: SlashCommand?
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closePopoverBox) private var closePopoverBox

    let currentThreadID: UUID?
    let preferredProjectID: UUID?
    let provider: ProviderKind
    let workingDirectory: String?
    let fileIndex: FileIndex
    let activeCommandName: String?
    let isPlanMode: Bool
    let draftText: String
    let attachedNames: Set<String>
    let onAttachURLs: ([URL]) -> Void
    let onChooseFiles: () -> Void
    let onToggleFileMention: (String) -> Void
    let onToggleThreadMention: (ChatThread) -> Void
    let onSelectCommand: (SlashCommand?) -> Void
    let onTogglePlanMode: () -> Void

    @State private var selectedTab: Tab = .all
    @State private var selectedThreadScope: ThreadScope = .all
    @State private var query = ""
    @State private var threadResults: [ThreadRowEntry] = []
    @State private var hasLoadedThreads = false
    @State private var fileResults: [String] = []
    @State private var hasLoadedFiles = false
    @State private var downloads = RecentDownloads()
    @State private var contentHeight: CGFloat = 260
    @FocusState private var isSearchFocused: Bool

    init(
        currentThreadID: UUID?,
        preferredProjectID: UUID?,
        provider: ProviderKind,
        workingDirectory: String?,
        fileIndex: FileIndex,
        activeCommandName: String?,
        isPlanMode: Bool,
        draftText: String,
        attachedNames: Set<String>,
        onAttachURLs: @escaping ([URL]) -> Void,
        onChooseFiles: @escaping () -> Void,
        onToggleFileMention: @escaping (String) -> Void,
        onToggleThreadMention: @escaping (ChatThread) -> Void,
        onSelectCommand: @escaping (SlashCommand?) -> Void,
        onTogglePlanMode: @escaping () -> Void
    ) {
        self.currentThreadID = currentThreadID
        self.preferredProjectID = preferredProjectID
        self.provider = provider
        self.workingDirectory = workingDirectory
        self.fileIndex = fileIndex
        self.activeCommandName = activeCommandName
        self.isPlanMode = isPlanMode
        self.draftText = draftText
        self.attachedNames = attachedNames
        self.onAttachURLs = onAttachURLs
        self.onChooseFiles = onChooseFiles
        self.onToggleFileMention = onToggleFileMention
        self.onToggleThreadMention = onToggleThreadMention
        self.onSelectCommand = onSelectCommand
        self.onTogglePlanMode = onTogglePlanMode
    }

    // MARK: - Shared Thread Search

    private static let standaloneSearchKeywords = [
        "standalone",
        "standalone chat",
        "standalone chats",
        "独立对话",
        "独立会话",
        "项目外",
        "项目外对话",
    ]

    private static func isReferenceableThread(_ thread: ChatThread, excluding currentThreadID: UUID?) -> Bool {
        guard thread.id != currentThreadID,
              !thread.isInPanel,
              !thread.isHydraHead else { return false }
        let trimmedTitle = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !thread.hasStartedTurn && (trimmedTitle.isEmpty || (thread.title == ChatThread.untitled && thread.lastStatus == nil)) {
            return false
        }
        return true
    }

    private static func matchesScope(
        _ thread: ChatThread,
        scope: ThreadScope,
        preferredProjectID: UUID?
    ) -> Bool {
        switch scope {
        case .all:
            return true
        case .currentProject:
            guard let preferredProjectID else { return false }
            return thread.projectID == preferredProjectID
        case .standalone:
            return thread.projectID == nil
        case .project(let id, _):
            return thread.projectID == id
        }
    }

    private static func matchesStandaloneKeyword(_ needle: String) -> Bool {
        let localizedStandalone = Chrome.localized("Standalone").lowercased()
        let keywords = standaloneSearchKeywords + [localizedStandalone]
        if keywords.contains(needle) { return true }
        let minPrefixLength = needle.unicodeScalars.allSatisfy(\.isASCII) ? 4 : 2
        guard needle.count >= minPrefixLength else { return false }
        return keywords.contains { $0.hasPrefix(needle) }
    }

    @MainActor
    static func matchingThreads(
        query: String,
        in model: AppModel,
        excluding currentThreadID: UUID?,
        preferredProjectID: UUID?,
        limit: Int = 10,
        scope: ThreadScope = .all
    ) async -> [(thread: ChatThread, detail: String)] {
        guard limit > 0 else { return [] }
        let candidates = model.threads.filter { thread in
            isReferenceableThread(thread, excluding: currentThreadID)
                && matchesScope(thread, scope: scope, preferredProjectID: preferredProjectID)
        }
        guard !candidates.isEmpty else { return [] }

        let projectsByID = Dictionary(model.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date()

        func baseDetail(for thread: ChatThread, projectsByID: [UUID: Project], now _: Date) -> String {
            var parts: [String] = []
            if let projectID = thread.projectID {
                if let projectName = projectsByID[projectID]?.name, !projectName.isEmpty {
                    parts.append(projectName)
                }
            } else {
                parts.append(Chrome.localized("Standalone"))
            }
            let isRunning = model.existingRuntime(for: thread.id)?.isRunning == true || thread.lastStatus == .running
            if isRunning {
                parts.append(Chrome.localized("Running"))
            } else if let turns = model.cueSnapshots[thread.id]?.finishedTurnCount, turns > 0 {
                parts.append(turns == 1 ? Chrome.localized("1 turn") : String(format: Chrome.localized("%d turns"), turns))
            }
            return parts.joined(separator: " · ")
        }

        let recentPreferredWindow: TimeInterval = 12 * 3_600
        func isRecentPreferred(_ thread: ChatThread) -> Bool {
            guard let preferredProjectID, thread.projectID == preferredProjectID else { return false }
            return now.timeIntervalSince(thread.updatedAt) <= recentPreferredWindow
        }

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            let sorted = candidates.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                let lhsPreferred = isRecentPreferred(lhs)
                let rhsPreferred = isRecentPreferred(rhs)
                if lhsPreferred != rhsPreferred {
                    return lhsPreferred
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            if scope == .all, let preferredProjectID, limit >= 2 {
                let totalPreferred = sorted.reduce(into: 0) { count, thread in
                    if thread.projectID == preferredProjectID { count += 1 }
                }
                let totalExternal = sorted.count - totalPreferred
                if totalPreferred > 0 && totalExternal > 0 {
                    let preferredQuota = min(totalPreferred, max(1, limit / 4))
                    let externalQuota = min(totalExternal, max(1, limit / 4))
                    let maxNonPreferred = max(0, limit - preferredQuota)
                    let maxPreferred = max(0, limit - externalQuota)
                    var selected: [ChatThread] = []
                    selected.reserveCapacity(min(limit, sorted.count))
                    var preferredCount = 0
                    var nonPreferredCount = 0
                    for thread in sorted {
                        guard selected.count < limit else { break }
                        if thread.projectID == preferredProjectID {
                            guard preferredCount < maxPreferred else { continue }
                            selected.append(thread)
                            preferredCount += 1
                        } else {
                            guard nonPreferredCount < maxNonPreferred else { continue }
                            selected.append(thread)
                            nonPreferredCount += 1
                        }
                    }
                    return selected.map { ($0, baseDetail(for: $0, projectsByID: projectsByID, now: now)) }
                }
            }
            return sorted.prefix(limit).map { ($0, baseDetail(for: $0, projectsByID: projectsByID, now: now)) }
        }

        let needle = trimmedQuery.lowercased()
        let isStandaloneQuery = matchesStandaloneKeyword(needle)
        let candidatesByID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let candidateIDs = Set(candidatesByID.keys)

        var metadataMatches: [(thread: ChatThread, score: Int, matchedTitle: Bool)] = []
        for thread in candidates {
            let display = thread.displayTitle.lowercased()
            let raw = thread.title.lowercased()
            let projectName = thread.projectID.flatMap { projectsByID[$0]?.name.lowercased() } ?? ""
            if display.hasPrefix(needle) || raw.hasPrefix(needle) {
                metadataMatches.append((thread, 0, true))
            } else if display.contains(needle) || raw.contains(needle) {
                metadataMatches.append((thread, 1, true))
            } else if thread.projectID == nil, isStandaloneQuery {
                metadataMatches.append((thread, 1, false))
            } else if !projectName.isEmpty, projectName.hasPrefix(needle) {
                metadataMatches.append((thread, 1, false))
            } else if !projectName.isEmpty, projectName.contains(needle) {
                metadataMatches.append((thread, 2, false))
            }
        }
        metadataMatches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.thread.updatedAt != rhs.thread.updatedAt {
                return lhs.thread.updatedAt > rhs.thread.updatedAt
            }
            let lhsPreferred = isRecentPreferred(lhs.thread)
            let rhsPreferred = isRecentPreferred(rhs.thread)
            if lhsPreferred != rhsPreferred { return lhsPreferred }
            return lhs.thread.id.uuidString < rhs.thread.id.uuidString
        }

        let fts = await ThreadSearchIndex.shared.search(
            query: trimmedQuery,
            scopeIDs: candidateIDs,
            limit: limit,
            snippetLimit: limit
        )
        guard !Task.isCancelled else { return [] }

        func cleanedSnippet(for threadID: UUID) -> String? {
            guard let raw = fts.snippets[threadID] else { return nil }
            let collapsed = raw
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return collapsed.isEmpty ? nil : collapsed
        }

        var results: [(thread: ChatThread, detail: String)] = []
        results.reserveCapacity(limit)
        var seen = Set<UUID>()

        let titleMatches = metadataMatches.filter(\.matchedTitle)
        let categoryMatches = metadataMatches.filter { !$0.matchedTitle }

        for entry in titleMatches {
            guard results.count < limit else { break }
            guard seen.insert(entry.thread.id).inserted else { continue }
            results.append((entry.thread, baseDetail(for: entry.thread, projectsByID: projectsByID, now: now)))
        }

        let contentOnlyFTSCount = fts.orderedIDs.reduce(into: 0) { count, id in
            if !seen.contains(id), candidatesByID[id] != nil,
               !categoryMatches.contains(where: { $0.thread.id == id }) {
                count += 1
            }
        }
        let remainingAfterTitles = max(0, limit - results.count)
        let reservedForContent = min(contentOnlyFTSCount, max(1, (remainingAfterTitles + 1) / 2))
        let categoryBudget = max(0, remainingAfterTitles - reservedForContent)

        var addedCategoryCount = 0
        var deferredCategoryMatches: [(thread: ChatThread, score: Int, matchedTitle: Bool)] = []
        for entry in categoryMatches {
            if addedCategoryCount < categoryBudget {
                guard results.count < limit, seen.insert(entry.thread.id).inserted else { continue }
                let detail = cleanedSnippet(for: entry.thread.id) ?? baseDetail(for: entry.thread, projectsByID: projectsByID, now: now)
                results.append((entry.thread, detail))
                addedCategoryCount += 1
            } else {
                deferredCategoryMatches.append(entry)
            }
        }

        for threadID in fts.orderedIDs {
            guard results.count < limit else { break }
            guard seen.insert(threadID).inserted, let thread = candidatesByID[threadID] else { continue }
            let detail = cleanedSnippet(for: threadID) ?? baseDetail(for: thread, projectsByID: projectsByID, now: now)
            results.append((thread, detail))
        }

        for entry in deferredCategoryMatches {
            guard results.count < limit else { break }
            guard seen.insert(entry.thread.id).inserted else { continue }
            let detail = cleanedSnippet(for: entry.thread.id) ?? baseDetail(for: entry.thread, projectsByID: projectsByID, now: now)
            results.append((entry.thread, detail))
        }

        return results
    }

    // MARK: - Body

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsRecents = model.settings.recentDownloadsPicker
        let commandKey = ProviderRegistry.commandKey(provider, directory: workingDirectory ?? "")
        let projectsByID = Dictionary(model.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let scopes = availableThreadScopes(projectsByID: projectsByID)
        let activeThreadScope: ThreadScope = {
            guard selectedTab == .chats else { return .all }
            return scopes.contains(selectedThreadScope) ? selectedThreadScope : .all
        }()

        VStack(alignment: .leading, spacing: 10) {
            topBar
            searchBar
            if selectedTab == .chats {
                threadScopeBar(scopes: scopes, activeScope: activeThreadScope)
            }
            ScrollView {
                listBody(
                    trimmedQuery: trimmedQuery,
                    showsRecents: showsRecents,
                    activeThreadScope: activeThreadScope,
                    projectsByID: projectsByID
                )
                    .padding(.vertical, 2)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                        if abs(contentHeight - height) > 0.5 {
                            contentHeight = height
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(contentHeight, 220), 340))
        }
        .padding(12)
        .frame(width: 400)
        .task(id: ThreadSearchKey(
            query: trimmedQuery,
            tab: selectedTab,
            scope: activeThreadScope,
            currentThreadID: currentThreadID,
            preferredProjectID: preferredProjectID
        )) {
            let isUnfilteredAll = trimmedQuery.isEmpty && (selectedTab == .all || (selectedTab == .chats && activeThreadScope == .all))
            let limit = isUnfilteredAll ? 40 : (selectedTab == .chats ? 24 : 12)
            var matched = await Self.matchingThreads(
                query: trimmedQuery,
                in: model,
                excluding: currentThreadID,
                preferredProjectID: preferredProjectID,
                limit: limit,
                scope: activeThreadScope
            )
            guard !Task.isCancelled else { return }

            if isUnfilteredAll {
                var seen = Set(matched.map(\.thread.id))
                let topUpLimit = selectedTab == .chats ? 6 : 1
                if let preferredProjectID, !matched.contains(where: { $0.thread.projectID == preferredProjectID }) {
                    let currentMatches = await Self.matchingThreads(
                        query: "",
                        in: model,
                        excluding: currentThreadID,
                        preferredProjectID: preferredProjectID,
                        limit: topUpLimit,
                        scope: .currentProject
                    )
                    guard !Task.isCancelled else { return }
                    for item in currentMatches where seen.insert(item.thread.id).inserted {
                        matched.append(item)
                    }
                }
                if !matched.contains(where: { $0.thread.projectID == nil }) {
                    let standaloneMatches = await Self.matchingThreads(
                        query: "",
                        in: model,
                        excluding: currentThreadID,
                        preferredProjectID: preferredProjectID,
                        limit: topUpLimit,
                        scope: .standalone
                    )
                    guard !Task.isCancelled else { return }
                    for item in standaloneMatches where seen.insert(item.thread.id).inserted {
                        matched.append(item)
                    }
                }
                if !matched.contains(where: { $0.thread.projectID != nil && $0.thread.projectID != preferredProjectID }) {
                    for case let .project(projectID, projectName) in scopes {
                        let otherMatches = await Self.matchingThreads(
                            query: "",
                            in: model,
                            excluding: currentThreadID,
                            preferredProjectID: preferredProjectID,
                            limit: topUpLimit,
                            scope: .project(projectID, projectName)
                        )
                        guard !Task.isCancelled else { return }
                        for item in otherMatches where seen.insert(item.thread.id).inserted {
                            matched.append(item)
                        }
                        if matched.contains(where: { $0.thread.projectID != nil && $0.thread.projectID != preferredProjectID }) {
                            break
                        }
                    }
                }
            }

            threadResults = matched.map { ThreadRowEntry(thread: $0.thread, detail: $0.detail) }
            hasLoadedThreads = true
        }
        .task(id: FileSearchKey(query: trimmedQuery, tab: selectedTab, workingDirectory: workingDirectory)) {
            guard let workingDirectory, !workingDirectory.isEmpty else {
                fileResults = []
                hasLoadedFiles = true
                return
            }
            await fileIndex.prepare(workingDirectory)
            guard !Task.isCancelled else { return }
            let limit = selectedTab == .files ? 24 : 12
            let matched = await fileIndex.search(trimmedQuery, limit: limit)
            guard !Task.isCancelled else { return }
            fileResults = matched
            hasLoadedFiles = true
        }
        .task(id: showsRecents) {
            if showsRecents, !downloads.isLoaded {
                await downloads.load()
            }
        }
        .task(id: commandKey) {
            if let workingDirectory, !workingDirectory.isEmpty {
                await model.providers.loadCommands(provider, directory: workingDirectory)
            }
        }
    }

    // MARK: - Header & Search

    private var topBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { tab in
                    ContextChestTabButton(title: tab.title, isSelected: selectedTab == tab) {
                        selectedTab = tab
                    }
                }
            }
            .padding(2)
            .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))

            Spacer(minLength: 8)

            Button {
                closePopover()
                Task { @MainActor in onChooseFiles() }
            } label: {
                Label(Chrome.localized("Choose files…"), systemImage: "folder")
            }
            .chromePillButton(.compact)
            .focusable(false)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.ui(.callout, weight: .medium))
                .foregroundStyle(Chrome.secondaryText)
            TextField(Chrome.localized("Search files, chats, or skills…"), text: $query)
                .textFieldStyle(.plain)
                .font(.ui(.body))
                .focused($isSearchFocused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel(Text("Clear search"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func threadScopeBar(scopes: [ThreadScope], activeScope: ThreadScope) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(scopes, id: \.self) { scope in
                    ContextThreadScopeChip(
                        title: scope.title,
                        symbol: scope.symbol,
                        isSelected: activeScope == scope
                    ) {
                        selectedThreadScope = scope
                    }
                }
            }
        }
    }

    // MARK: - List Body

    @ViewBuilder
    private func listBody(
        trimmedQuery: String,
        showsRecents: Bool,
        activeThreadScope: ThreadScope,
        projectsByID: [UUID: Project]
    ) -> some View {
        let isOverview = selectedTab == .all && trimmedQuery.isEmpty
        let isGroupedChats = selectedTab == .chats && activeThreadScope == .all && trimmedQuery.isEmpty
        let mentionedThreadIDs = Set(FileMentions.threadTokens(in: draftText).map(\.mention.threadID))
        let cleanFileSet = Set(fileResults.map(Self.normalizedMentionPath))
        let mentionedFilePaths = Set(
            FileMentions.tokens(in: draftText) { candidate in
                cleanFileSet.contains(candidate) ? false : nil
            }.map(\.path)
        )

        let shownThreads: [ThreadRowEntry] = {
            guard selectedTab == .all || selectedTab == .chats else { return [] }
            if isOverview {
                return Self.balancedOverviewThreads(from: threadResults, preferredProjectID: preferredProjectID)
            }
            return threadResults
        }()

        let shownFiles: [String] = {
            guard (selectedTab == .all || selectedTab == .files), workingDirectory != nil else { return [] }
            return isOverview ? Array(fileResults.prefix(2)) : fileResults
        }()

        let matchingDownloads: [RecentDownload] = {
            guard (selectedTab == .all || selectedTab == .files), showsRecents else { return [] }
            let filtered: [RecentDownload]
            if trimmedQuery.isEmpty {
                filtered = downloads.items
            } else {
                let needle = trimmedQuery.lowercased()
                filtered = downloads.items.filter { $0.name.lowercased().contains(needle) }
            }
            return isOverview ? Array(filtered.prefix(1)) : filtered
        }()

        let shownSkills: [SkillEntry] = {
            guard selectedTab == .all || selectedTab == .skills else { return [] }
            let allSkills = resolvedSkills(matching: trimmedQuery)
            return isOverview ? Array(allSkills.prefix(2)) : allSkills
        }()

        let hasFilesSection = !shownFiles.isEmpty || !matchingDownloads.isEmpty
        let hasAnyContent = !shownThreads.isEmpty || hasFilesSection || !shownSkills.isEmpty

        VStack(alignment: .leading, spacing: 10) {
            if !shownThreads.isEmpty {
                if isGroupedChats {
                    let currentProjectThreads = preferredProjectID.map { id in
                        shownThreads.filter { $0.thread.projectID == id }
                    } ?? []
                    let otherProjectThreads = shownThreads.filter {
                        $0.thread.projectID != nil && $0.thread.projectID != preferredProjectID
                    }
                    let standaloneThreads = shownThreads.filter { $0.thread.projectID == nil }

                    if !currentProjectThreads.isEmpty {
                        threadSection(
                            title: Chrome.localized("Current project"),
                            entries: currentProjectThreads,
                            mentionedThreadIDs: mentionedThreadIDs,
                            projectsByID: projectsByID
                        )
                    }
                    if !otherProjectThreads.isEmpty {
                        threadSection(
                            title: Chrome.localized("Other projects"),
                            entries: otherProjectThreads,
                            mentionedThreadIDs: mentionedThreadIDs,
                            projectsByID: projectsByID
                        )
                    }
                    if !standaloneThreads.isEmpty {
                        threadSection(
                            title: Chrome.localized("Standalone chats"),
                            entries: standaloneThreads,
                            mentionedThreadIDs: mentionedThreadIDs,
                            projectsByID: projectsByID
                        )
                    }
                } else {
                    let sectionTitle: String = {
                        if isOverview { return Chrome.localized("Recent chats") }
                        if selectedTab == .chats && trimmedQuery.isEmpty && activeThreadScope != .all {
                            return activeThreadScope.title
                        }
                        return Chrome.localized("Chats")
                    }()
                    threadSection(
                        title: sectionTitle,
                        entries: shownThreads,
                        mentionedThreadIDs: mentionedThreadIDs,
                        projectsByID: projectsByID
                    )
                }
            }

            if hasFilesSection {
                VStack(alignment: .leading, spacing: 2) {
                    sectionLabel(Chrome.localized("Files & attachments"))
                    ForEach(shownFiles, id: \.self) { path in
                        let clean = Self.normalizedMentionPath(path)
                        ContextFileRow(
                            path: path,
                            cleanPath: clean,
                            isDirectory: path.hasSuffix("/"),
                            isMentioned: mentionedFilePaths.contains(clean)
                        ) {
                            onToggleFileMention(clean)
                        }
                    }
                    ForEach(matchingDownloads) { item in
                        ContextDownloadRow(
                            item: item,
                            icon: downloads.icons[item.url.path],
                            thumbnail: downloads.thumbnails[item.url.path],
                            isAttached: attachedNames.contains(item.name)
                        ) {
                            closePopover()
                            Task { @MainActor in onAttachURLs([item.url]) }
                        }
                    }
                }
            }

            if !shownSkills.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    sectionLabel(Chrome.localized("Skills"))
                    ForEach(shownSkills) { entry in
                        let isSelected = entry.isPlan
                            ? (isPlanMode || activeCommandName == "plan")
                            : (activeCommandName == entry.name)
                        ContextSkillRow(
                            name: entry.name,
                            detail: entry.detail,
                            isBuiltIn: entry.isBuiltIn,
                            isSelected: isSelected
                        ) {
                            if entry.isPlan {
                                onTogglePlanMode()
                                closePopover()
                            } else if let command = entry.command {
                                if activeCommandName == command.name {
                                    onSelectCommand(nil)
                                } else {
                                    onSelectCommand(command)
                                    closePopover()
                                }
                            }
                        }
                    }
                }
            }

            if !hasAnyContent {
                emptyState(trimmedQuery: trimmedQuery, showsRecents: showsRecents)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func threadSection(
        title: String,
        entries: [ThreadRowEntry],
        mentionedThreadIDs: Set<UUID>,
        projectsByID: [UUID: Project]
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionLabel(title)
            ForEach(entries) { entry in
                let isRunning = model.existingRuntime(for: entry.thread.id)?.isRunning == true
                    || entry.thread.lastStatus == .running
                let badge = Self.scopeBadge(for: entry.thread, projectsByID: projectsByID)
                let subtitle = Self.subtitleWithoutBadge(entry.detail, badgeLabel: badge?.label)
                ContextThreadRow(
                    title: entry.thread.displayTitle,
                    detail: subtitle,
                    badgeLabel: badge?.label,
                    badgeSymbol: badge?.symbol,
                    isRunning: isRunning,
                    isMentioned: mentionedThreadIDs.contains(entry.thread.id)
                ) {
                    onToggleThreadMention(entry.thread)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyState(trimmedQuery: String, showsRecents: Bool) -> some View {
        let isStillLoading = (selectedTab == .files && ((workingDirectory != nil && !hasLoadedFiles) || (showsRecents && !downloads.isLoaded)))
            || (selectedTab == .chats && !hasLoadedThreads)
        if isStillLoading {
            HStack {
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 28)
        } else {
            let message: String = {
                if !trimmedQuery.isEmpty {
                    return Chrome.localized("No matching items")
                }
                switch selectedTab {
                case .all:
                    return Chrome.localized("No files, chats, or skills available")
                case .files:
                    return Chrome.localized("No workspace files or recent downloads")
                case .chats:
                    return Chrome.localized("No other chats yet")
                case .skills:
                    return Chrome.localized("No skills available")
                }
            }()
            Text(verbatim: message)
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 28)
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.ui(.caption, weight: .semibold))
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 2)
    }

    // MARK: - Helpers

    private func availableThreadScopes(projectsByID: [UUID: Project]) -> [ThreadScope] {
        let referenceable = model.threads.filter {
            Self.isReferenceableThread($0, excluding: currentThreadID)
        }
        var scopes: [ThreadScope] = [.all]
        if preferredProjectID != nil {
            scopes.append(.currentProject)
        }
        if referenceable.contains(where: { $0.projectID == nil }) {
            scopes.append(.standalone)
        }
        var latestByProject: [UUID: Date] = [:]
        for thread in referenceable {
            guard let projectID = thread.projectID, projectID != preferredProjectID else { continue }
            if let existing = latestByProject[projectID] {
                if thread.updatedAt > existing { latestByProject[projectID] = thread.updatedAt }
            } else {
                latestByProject[projectID] = thread.updatedAt
            }
        }
        let otherProjects = latestByProject.compactMap { id, updatedAt -> (UUID, String, Date)? in
            guard let name = projectsByID[id]?.name, !name.isEmpty else { return nil }
            return (id, name, updatedAt)
        }.sorted { lhs, rhs in
            if lhs.2 != rhs.2 { return lhs.2 > rhs.2 }
            return lhs.1.localizedCaseInsensitiveCompare(rhs.1) == .orderedAscending
        }
        for (id, name, _) in otherProjects {
            scopes.append(.project(id, name))
        }
        return scopes
    }

    private static func balancedOverviewThreads(
        from entries: [ThreadRowEntry],
        preferredProjectID: UUID?
    ) -> [ThreadRowEntry] {
        guard !entries.isEmpty else { return [] }
        var picked: [ThreadRowEntry] = []
        picked.reserveCapacity(3)
        var seen = Set<UUID>()

        if let preferredProjectID,
           let current = entries.first(where: { $0.thread.projectID == preferredProjectID }),
           seen.insert(current.id).inserted {
            picked.append(current)
        }
        if let other = entries.first(where: {
            $0.thread.projectID != nil && $0.thread.projectID != preferredProjectID && !seen.contains($0.id)
        }), seen.insert(other.id).inserted {
            picked.append(other)
        }
        if let standalone = entries.first(where: { $0.thread.projectID == nil && !seen.contains($0.id) }),
           seen.insert(standalone.id).inserted {
            picked.append(standalone)
        }
        for entry in entries where picked.count < 3 {
            if seen.insert(entry.id).inserted {
                picked.append(entry)
            }
        }
        return picked.sorted { lhs, rhs in
            if lhs.thread.updatedAt != rhs.thread.updatedAt {
                return lhs.thread.updatedAt > rhs.thread.updatedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func scopeBadge(for thread: ChatThread, projectsByID: [UUID: Project]) -> ThreadScopeBadge? {
        if let projectID = thread.projectID {
            guard let name = projectsByID[projectID]?.name, !name.isEmpty else { return nil }
            return ThreadScopeBadge(label: name, symbol: "folder")
        }
        return ThreadScopeBadge(label: Chrome.localized("Standalone"), symbol: "sparkles")
    }

    private static func subtitleWithoutBadge(_ detail: String, badgeLabel: String?) -> String {
        guard let badgeLabel, !badgeLabel.isEmpty else { return detail }
        if detail == badgeLabel { return "" }
        let prefix = badgeLabel + " · "
        if detail.hasPrefix(prefix) {
            return String(detail.dropFirst(prefix.count))
        }
        return detail
    }

    private func resolvedSkills(matching trimmedQuery: String) -> [SkillEntry] {
        let needle = trimmedQuery.lowercased()
        var entries: [SkillEntry] = []

        let planDetail = Chrome.localized("Turn plan mode on or off")
        if needle.isEmpty || "plan".contains(needle) || planDetail.lowercased().contains(needle) {
            entries.append(SkillEntry(
                id: "__builtin_plan__",
                name: "plan",
                detail: planDetail,
                isBuiltIn: true,
                isPlan: true,
                command: nil
            ))
        }

        let commandKey = ProviderRegistry.commandKey(provider, directory: workingDirectory ?? "")
        let providerCommands = (model.providers.commands[commandKey] ?? []).filter {
            $0.name != "compact" && $0.name != "plan"
        }
        let recent = model.providers.recentCommands[provider.rawValue] ?? []
        var matched = SlashCommand.suggestions(providerCommands, matching: trimmedQuery, recent: recent)
        if !needle.isEmpty {
            let already = Set(matched.map(\.name))
            let byDetail = providerCommands.filter {
                !already.contains($0.name) && $0.detail.lowercased().contains(needle)
            }
            matched.append(contentsOf: byDetail)
        }

        for cmd in matched {
            entries.append(SkillEntry(
                id: cmd.name,
                name: cmd.name,
                detail: cmd.detail,
                isBuiltIn: cmd.isBuiltIn,
                isPlan: false,
                command: cmd
            ))
        }
        return entries
    }

    private static func normalizedMentionPath(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }
}

// MARK: - Subviews

private struct ContextChestTabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.ui(.callout, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .frame(height: 24)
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

private struct ContextThreadScopeChip: View {
    let title: String
    let symbol: String?
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .medium))
                }
                Text(verbatim: title)
                    .font(.ui(.caption, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundStyle)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(.tint.opacity(0.14))
                } else {
                    Capsule(style: .continuous)
                        .fill(Chrome.overlay(isHovering ? 0.09 : 0.05))
                }
            }
            .overlay {
                if isSelected {
                    Capsule(style: .continuous)
                        .strokeBorder(.tint.opacity(0.28), lineWidth: 0.75)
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

    private var foregroundStyle: AnyShapeStyle {
        if isSelected { return AnyShapeStyle(.tint) }
        if isHovering { return AnyShapeStyle(Chrome.primaryText) }
        return AnyShapeStyle(Chrome.secondaryText)
    }
}

private struct ContextThreadRow: View {
    let title: String
    let detail: String
    let badgeLabel: String?
    let badgeSymbol: String?
    let isRunning: Bool
    let isMentioned: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "bubble.left")
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 20, height: 20)
                    if isRunning {
                        Circle()
                            .fill(Chrome.success)
                            .frame(width: 6, height: 6)
                            .offset(x: 1, y: 1)
                    }
                }
                .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 6)

                if let badgeLabel, !badgeLabel.isEmpty {
                    HStack(spacing: 3) {
                        if let badgeSymbol {
                            Image(systemName: badgeSymbol)
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        Text(verbatim: badgeLabel)
                            .font(.ui(.caption2, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Chrome.overlay(0.065), in: Capsule(style: .continuous))
                }

                if isMentioned {
                    Image(systemName: "checkmark")
                        .font(.ui(.subheadline, weight: .semibold))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}

private struct ContextFileRow: View {
    let path: String
    let cleanPath: String
    let isDirectory: Bool
    let isMentioned: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let name = (cleanPath as NSString).lastPathComponent
        let parent = FileMentions.parentDirectory(for: path)

        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isDirectory ? "folder" : "doc")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name)
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !parent.isEmpty {
                        Text(verbatim: parent)
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if isMentioned {
                    Image(systemName: "checkmark")
                        .font(.ui(.subheadline, weight: .semibold))
                        .foregroundStyle(.tint)
                } else {
                    Text(verbatim: "@")
                        .font(.ui(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Chrome.overlay(0.07), in: Capsule(style: .continuous))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .help(Text(verbatim: path))
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}

private struct ContextDownloadRow: View {
    let item: RecentDownload
    let icon: NSImage?
    let thumbnail: CGImage?
    let isAttached: Bool
    let pick: () -> Void

    @State private var isHovering = false
    @State private var previewFrame: CGRect = .zero

    var body: some View {
        let subtitle: String = {
            let label = Chrome.localized("Recent download")
            if let size = item.size { return "\(label) · \(size)" }
            return label
        }()

        Button {
            let picture: NSImage
            if let thumbnail {
                picture = NSImage(cgImage: thumbnail, size: NSSize(width: 24, height: 24))
            } else {
                picture = icon ?? FileIcons.icon(for: item.url.path)
            }
            AttachmentDrops.shared.arm(
                image: picture,
                fromScreen: previewFrame,
                radius: 6
            )
            pick()
        } label: {
            HStack(spacing: 10) {
                preview
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: item.name)
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: subtitle)
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                if isAttached {
                    Image(systemName: "checkmark")
                        .font(.ui(.subheadline, weight: .semibold))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let thumbnail {
            Image(decorative: thumbnail, scale: 2)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 24, height: 24)
                .clipShape(.rect(cornerRadius: 5, style: .continuous))
                .background { ScreenFrameReader { updatePreviewFrame($0) } }
        } else {
            Image(nsImage: icon ?? FileIcons.icon(for: item.url.path))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 24, height: 24)
                .background { ScreenFrameReader { updatePreviewFrame($0) } }
        }
    }

    private func updatePreviewFrame(_ frame: CGRect) {
        guard abs(previewFrame.origin.x - frame.origin.x) > 0.5
            || abs(previewFrame.origin.y - frame.origin.y) > 0.5
            || abs(previewFrame.width - frame.width) > 0.5
            || abs(previewFrame.height - frame.height) > 0.5 else { return }
        previewFrame = frame
    }
}

private struct ContextSkillRow: View {
    let name: String
    let detail: String
    let isBuiltIn: Bool
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isBuiltIn ? "command" : "sparkles")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "/" + name)
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.ui(.subheadline, weight: .semibold))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : Color.clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}
