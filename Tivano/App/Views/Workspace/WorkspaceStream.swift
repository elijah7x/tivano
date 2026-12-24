import SwiftUI

/// Keeps track of whether the reader is at the bottom of the main workspace thread without
/// registering `@Observable` dependencies, so scrolling and streaming height changes never
/// re-evaluate `WorkspaceStream.body`.
@MainActor
private final class WorkspaceStreamScrollPin {
    var pinnedToBottom = true
    var userInteracting = false

    func reset() {
        pinnedToBottom = true
        userInteracting = false
    }
}

private struct WorkspaceScrollSnapshot: Equatable {
    var offsetY: CGFloat
    var contentHeight: CGFloat
    var containerHeight: CGFloat

    var maxOffsetY: CGFloat { max(0, contentHeight - containerHeight) }
    var distanceFromBottom: CGFloat { max(0, maxOffsetY - offsetY) }
}

/// The main thread stream of a workspace: renders only `WorkspaceStreamRow` items
/// (user words, coordinator words, task rows) in a centred readable column.
struct WorkspaceStream: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let workspace: WorkspaceSpace

    @State private var scrollPin = WorkspaceStreamScrollPin()

    private static let bottomAnchorID = "workspace-stream-bottom"
    private static let columnMaxWidth: CGFloat = 740

    var body: some View {
        let center = model.workspaces
        let runtime = model.runtime(for: workspace.mainThreadID)
        let rows = center.rows(in: workspace.id)
        // Index entries by their immutable `id` without touching `entry.item`, so streaming
        // token flushes on a single `TimelineEntry` never invalidate `WorkspaceStream.body`.
        let entriesByID = Self.indexEntries(runtime: runtime)
        let latestCoordinatorEntry = Self.latestCoordinatorEntry(rows: rows, entriesByID: entriesByID, runtime: runtime)
        let lastRowID = rows.last?.id
        let lastRowIsUser: Bool = {
            if case .user = rows.last { return true }
            return false
        }()

        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(rows) { row in
                        switch row {
                        case .user(let entryID):
                            if let entry = entriesByID[entryID] {
                                WorkspaceUserEntryRow(entry: entry)
                                    .equatable()
                            }
                        case .coordinator(let entryID):
                            if let entry = entriesByID[entryID] {
                                WorkspaceCoordinatorEntryRow(entry: entry)
                                    .equatable()
                            }
                        case .tasks(_, let taskIDs):
                            WorkspaceTaskGroupCard(taskIDs: taskIDs)
                        }
                    }

                    WorkspaceThinkingRow(
                        workspaceID: workspace.id,
                        latestEntry: latestCoordinatorEntry
                    )

                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchorID)
                }
                .frame(maxWidth: Self.columnMaxWidth, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.automatic)
            .environment(\.openURL, OpenURLAction { url in
                handleLink(url, in: workspace.id)
            })
            .onScrollPhaseChange { _, phase in
                scrollPin.userInteracting = phase == .tracking || phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: WorkspaceScrollSnapshot.self) { geo in
                WorkspaceScrollSnapshot(
                    offsetY: geo.contentOffset.y.rounded(),
                    contentHeight: geo.contentSize.height.rounded(),
                    containerHeight: geo.containerSize.height.rounded()
                )
            } action: { old, next in
                if next.maxOffsetY <= 2 {
                    scrollPin.pinnedToBottom = true
                } else if (scrollPin.userInteracting || next.offsetY < old.offsetY - 1) && next.distanceFromBottom > 36 {
                    scrollPin.pinnedToBottom = false
                } else if !scrollPin.pinnedToBottom && next.distanceFromBottom <= 18 {
                    scrollPin.pinnedToBottom = true
                }

                if scrollPin.pinnedToBottom && !scrollPin.userInteracting && next.maxOffsetY > 1 {
                    if old.containerHeight == 0 || next.containerHeight != old.containerHeight || next.contentHeight != old.contentHeight {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: workspace.id) { _, _ in
                scrollPin.reset()
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
            .onChange(of: lastRowID) { _, _ in
                if lastRowIsUser {
                    scrollPin.pinnedToBottom = true
                }
                guard scrollPin.pinnedToBottom else { return }
                if reduceMotion {
                    proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
            .onAppear {
                scrollPin.reset()
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private static func indexEntries(runtime: ThreadRuntime) -> [String: TimelineEntry] {
        var map: [String: TimelineEntry] = [:]
        map.reserveCapacity(runtime.entries.count + runtime.outgoing.count)
        for entry in runtime.entries {
            map[entry.id] = entry
        }
        for outgoing in runtime.outgoing where map[outgoing.id] == nil {
            map[outgoing.id] = outgoing.entry
        }
        return map
    }

    private static func latestCoordinatorEntry(
        rows: [WorkspaceStreamRow],
        entriesByID: [String: TimelineEntry],
        runtime: ThreadRuntime
    ) -> TimelineEntry? {
        for row in rows.reversed() {
            if case .coordinator(let id) = row, let entry = entriesByID[id] {
                return entry
            }
        }
        return runtime.entries.last { $0.kind == .assistant }
    }

    private func handleLink(_ url: URL, in workspaceID: UUID) -> OpenURLAction.Result {
        guard url.scheme?.lowercased() == "task" else { return .systemAction }
        let rawTarget = (url.host().flatMap { $0.isEmpty ? nil : $0 } ?? String(url.absoluteString.dropFirst(5)))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !rawTarget.isEmpty else { return .handled }
        let center = model.workspaces
        let tasks = center.tasks(in: workspaceID)
        let matched: WorkspaceTask? = if let uuid = UUID(uuidString: rawTarget) {
            center.task(uuid)
        } else {
            tasks.first { $0.key.caseInsensitiveCompare(rawTarget) == .orderedSame }
        }
        if let matched {
            let wasClosed = center.panel == nil
            if wasClosed && !reduceMotion {
                withAnimation(Chrome.panelSlide) {
                    center.panel = .task(matched.id)
                }
            } else {
                center.panel = .task(matched.id)
            }
        }
        return .handled
    }
}

/// Lightest user bubble for the workspace stream: observes only its own `TimelineEntry`.
private struct WorkspaceUserEntryRow: View, Equatable {
    let entry: TimelineEntry

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry === rhs.entry
    }

    var body: some View {
        if case .user(let message) = entry.item.content {
            let parts = ReplyQuote.peel(message.text)
            let displayBody = ThreadReferenceSnapshot.sanitizingThreadMentions(in: parts.body)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentStrip(attachments: message.attachments)
                }
                if !parts.quotes.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(parts.quotes) { quote in
                            HStack(spacing: 5) {
                                Image(systemName: "text.quote")
                                    .font(.chat(.footnote, weight: .semibold))
                                    .foregroundStyle(Chrome.secondaryText)
                                Text(verbatim: quote.excerpt)
                                    .font(.chat(.subheadline))
                                    .foregroundStyle(Chrome.primaryText.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 260, alignment: .leading)
                            }
                            .fixedSize()
                            .modifier(ChipChrome())
                            .help(quote.text)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Quote: %@"), quote.excerpt)))
                        }
                    }
                    .padding(.trailing, UserBubble.tail)
                }
                if !displayBody.isEmpty {
                    let bubbleSize = TypeScale.shared.content(13)
                    InlineText(displayBody, hugsContent: true)
                        .font(TypeScale.shared.serif ? Font(ThemeTypeface.nsFont(size: bubbleSize) as CTFont) : .system(size: bubbleSize))
                        .textSelection(.enabled)
                        .padding(.leading, 14)
                        .padding(.trailing, 14 + UserBubble.tail)
                        .padding(.vertical, 10)
                        .background(.tint.opacity(0.14), in: UserBubble())
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 72)
        }
    }
}

/// Lightest assistant Markdown view for the workspace stream: observes only its own `TimelineEntry`,
/// so streamed tokens re-render this single row without re-evaluating siblings or `WorkspaceStream`.
private struct WorkspaceCoordinatorEntryRow: View, Equatable {
    let entry: TimelineEntry

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry === rhs.entry
    }

    var body: some View {
        if case .assistant(let message) = entry.item.content {
            MarkdownView(text: message.text, isStreaming: message.isStreaming)
                .equatable()
        }
    }
}

/// Renders a `.tasks` stream item as a clean group of single-line `WorkspaceTaskRow`s.
private struct WorkspaceTaskGroupCard: View {
    @Environment(AppModel.self) private var model
    let taskIDs: [UUID]

    var body: some View {
        let center = model.workspaces
        let tasks = taskIDs.compactMap { center.task($0) }
        if !tasks.isEmpty {
            ChromeCard {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tasks) { task in
                        WorkspaceTaskRow(task: task)
                    }
                }
                .padding(5)
            }
        }
    }
}

/// One quiet working line shown while `center.isThinking` is true and no reply text is streaming yet.
/// Isolated in its own leaf view so checking `latestEntry.item` never invalidates `WorkspaceStream`.
private struct WorkspaceThinkingRow: View {
    @Environment(AppModel.self) private var model
    let workspaceID: UUID
    let latestEntry: TimelineEntry?

    var body: some View {
        let center = model.workspaces
        if center.isThinking(workspaceID), !isCurrentlyStreamingText {
            HStack(spacing: 8) {
                WorkingSpinner(cellSize: 3)
                    .frame(width: 14, height: 14)
                Text("Working…")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.vertical, 4)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    private var isCurrentlyStreamingText: Bool {
        guard let latestEntry,
              case .assistant(let message) = latestEntry.item.content else {
            return false
        }
        return message.isStreaming && message.text.contains { !$0.isWhitespace }
    }
}
