import AppKit
import SwiftUI

struct ThreadTimeline: View, Equatable {
    @Environment(\.chatColumnVisibility) private var columnVisibility
    @Environment(\.chatColumnInitialFrame) private var initialFrame
    @Environment(\.chatColumnInitialPaneHeight) private var initialPaneHeight
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    let runtime: ThreadRuntime
    let scrollChrome: ChromeScrollModel
    let scrollState: TimelineScrollState
    let projectName: String?
    /// The folder the thread works in, for tool rows that resolve paths. Read once by the
    /// chat and handed down as a value, so rows never look the thread up themselves.
    let workingDirectory: String?
    /// Whether the thread's provider can rewind a conversation, for the revert controls.
    let supportsRewind: Bool
    /// Full chat-column height, so the rail stays centred when the composer
    /// or queue tab grows.
    let columnHeight: CGFloat
    /// Whether the rail is shown at all; a panel docked on the left takes its edge.
    var showsMinimap = true
    /// Whether the timeline masks its own scroll view with `TimelineTopFade`.
    var usesTimelineTopFade = false

    /// The chat re-renders whenever its thread changes (a title, the effort, a mode); the
    /// timeline only follows when what it was handed changed.
    nonisolated static func == (lhs: ThreadTimeline, rhs: ThreadTimeline) -> Bool {
        lhs.runtime === rhs.runtime
            && lhs.scrollChrome === rhs.scrollChrome
            && lhs.scrollState === rhs.scrollState
            && lhs.projectName == rhs.projectName
            && lhs.workingDirectory == rhs.workingDirectory
            && lhs.supportsRewind == rhs.supportsRewind
            && lhs.columnHeight == rhs.columnHeight
            && lhs.showsMinimap == rhs.showsMinimap
            && lhs.usesTimelineTopFade == rhs.usesTimelineTopFade
    }

    /// Everything the scroll view and the rows report while the reader scrolls: which blocks
    /// are on screen and whether the timeline follows new text. It lives in an object rather
    /// than in view state on purpose. Rows write to it as they cross the viewport's edges and
    /// the scroll view writes to it as content grows, and only the rail reads it, so none of
    /// that ever re-runs this body. The one thing it tells the body is the rare request to
    /// check its own layout (`repairLayout`).
    @State private var tracking = TimelineScrollTracking()
    /// The scroll position stays view state, never a property of an observable object. A
    /// `scrollTo` request is consumed by the scroll view writing the resolved position back
    /// through the binding; on an observable, that write's `willSet` re-ran this body while
    /// the property still held the pending request, so the scroll view enqueued it again,
    /// without end. `@State` applies the write first and re-renders after.
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var measuredViewportHeight: CGFloat?
    /// Seeded from `initialPaneHeight` in the same `resizeStep` increments as measured
    /// heights so the first geometry pass skips an equal write.
    private var viewportHeight: CGFloat {
        measuredViewportHeight ?? Self.steppedHeight(initialPaneHeight)
    }
    private nonisolated static func steppedHeight(_ height: CGFloat) -> CGFloat {
        guard height > 0 else { return 0 }
        return (height / Self.resizeStep).rounded(.down) * Self.resizeStep
    }
    /// The scroll view's width, for the stepped layout width during a live resize.
    fileprivate struct PaneGeometry: Equatable {
        var width: CGFloat = 0
        var isShown = false
    }
    /// Like the measurement cache, this records a resolved layout without scheduling
    /// a second body pass between a slide's start width and its target width. Only
    /// `paneGeometry` is observed so `ThreadTimeline.body` stays clear of layout-width
    /// and visibility changes, and only the small layout modifiers re-evaluate.
    @MainActor
    @Observable
    fileprivate final class WidthLayout {
        var paneGeometry = PaneGeometry()
        @ObservationIgnored var committedWidth: CGFloat?
        @ObservationIgnored var slideGeneration: Int?
        @ObservationIgnored var slideTargetWidth: CGFloat = 0
        /// The pane as measured during the sidebar's slide. The rows hold the slide's target
        /// width, so publishing every frame's only re-ran the layout modifiers for nothing.
        @ObservationIgnored var slidingPane: PaneGeometry?
        @ObservationIgnored var fontSizes: [Int] = []
        @ObservationIgnored var needsRemeasure = false
        /// Whether this thread's rows have been on screen. A column built ahead of a click
        /// settles its first layout while hidden; only a change after it was seen is stale.
        @ObservationIgnored var hasBeenShown = false
    }
    @State private var widthLayout = WidthLayout()
    private struct MeasurementLayout: Equatable {
        let width: CGFloat
        let fontSizes: [Int]
        let isShown: Bool
    }
    private struct OpenTaskID: Equatable {
        let threadID: UUID
        let scrollState: ObjectIdentifier
        let initialFrame: Bool
    }
    private static func isReshaping(
        visibility: ChatColumnVisibility,
        liveResize: WindowLiveResize,
        sidebar: SidebarLayout,
        runtime: ThreadRuntime
    ) -> Bool {
        guard visibility.isShown else { return false }
        // Use the resize sources here: the shared pane flag is updated by ChatView's
        // callback, which can otherwise leave one stepped-width frame after a slide.
        return liveResize.isActive || sidebar.isDragging || sidebar.isSliding || runtime.isTerminalResizing
    }
    /// Event/transaction-only helper; never call from `ThreadTimeline.body`.
    private var isReshaping: Bool {
        Self.isReshaping(visibility: columnVisibility, liveResize: liveResize, sidebar: model.sidebar, runtime: runtime)
    }
    /// While the window is being dragged the content wraps to a width that moves in
    /// steps this wide, so rows re-measure a few times over a drag instead of every
    /// frame; the exact width lands when the drag ends.
    private static let resizeStep: CGFloat = 12
    private static func layoutWidth(
        visibility: ChatColumnVisibility,
        paneGeometry: PaneGeometry,
        isReshaping: Bool,
        liveResizeActive: Bool,
        sidebar: SidebarLayout,
        widthLayout: WidthLayout,
        initialTimelineWidth: CGFloat = 0
    ) -> CGFloat? {
        let measuredWidth = widthLayout.slidingPane?.width ?? paneGeometry.width
        let paneWidth = measuredWidth > 0 ? measuredWidth : initialTimelineWidth
        // Branch before reading either shared observable. A restored column waits for
        // its own geometry callback, rather than committing its old host's width first.
        guard visibility.isShown, paneGeometry.isShown else {
            widthLayout.slideGeneration = nil
            if widthLayout.committedWidth == nil, paneWidth > 0 {
                widthLayout.committedWidth = min(860, paneWidth)
            }
            return widthLayout.committedWidth
        }
        guard paneWidth > 0 else { return widthLayout.committedWidth }
        let width: CGFloat
        if sidebar.isSliding, !liveResizeActive {
            if widthLayout.slideGeneration != sidebar.slideGeneration {
                widthLayout.slideGeneration = sidebar.slideGeneration
                widthLayout.slideTargetWidth = min(860, max(Self.resizeStep, paneWidth + sidebar.remainingSlideDelta))
            }
            width = widthLayout.slideTargetWidth
        } else {
            widthLayout.slideGeneration = nil
            width = isReshaping
                ? min(860, max(Self.resizeStep, (paneWidth / Self.resizeStep).rounded(.down) * Self.resizeStep))
                : min(860, paneWidth)
        }
        widthLayout.committedWidth = width
        return width
    }
    /// Which edge stays put when the content's height changes. At the conversation's end
    /// it is the bottom, so streaming text and the working line grow in place. Once the
    /// reader has scrolled up it is the top: a row expanded mid-thread then pushes what
    /// follows down and stays under the pointer, instead of the whole timeline lurching
    /// up by the expansion's height to keep the far-off bottom edge fixed.
    @State private var anchorsBottomOnGrowth = true
    /// Older history is about to be loaded above the viewport; that growth keeps the
    /// bottom fixed whatever the reader is doing, so the messages in view stay put.
    private struct HistoryRequest {
        let threadID: UUID
        let navigation: Int
        let generation: Int
        let measurementGeneration: Int
        let ids: Set<String>
        let anchorID: String?
        let anchorOffset: CGFloat
        var anchorRestored = false
    }
    @State private var historyRequest: HistoryRequest?
    @State private var historyGeneration = 0
    private var historyLoadPending: Bool { historyRequest != nil }
    @State private var remeasurePending = false
    /// Where the lazy window begins: the id of its oldest block. The window runs from that
    /// block to the end, so a block appended at the end never evicts an older row from the
    /// stack; only loading history or a jump moves the start. Nil until the thread anchors,
    /// when the newest `firstPaint` blocks are the window.
    @State private var windowStartID: String?
    /// The blocks the stack builds, by identity; the rest of the window stands in as exact
    /// spacers of measured or estimated heights. Nil builds the initial loaded window.
    @State private var mountedWindow: MountedWindow?
    /// The first block a cold switch's first frame mounted. Not observed: it carries that
    /// window across the expansion frame, whose body runs before `.onChange(of: initialFrame)`
    /// has seeded `windowStartID`, so no block on screen is unmounted in between.
    @State private var coldStart = ColdStartBox()
    @State private var measurements = TimelineMeasurements()
    /// The runtime's unattended-turn token as this view last saw it (see
    /// `ThreadRuntime.autoStartedTurnToken`). Seeded on appear so an auto-started turn
    /// after mounting while idle counts as unattended.
    @State private var seenAutoStartedTurnToken: Int?
    /// Changes to rebuild the lazy stack from scratch: the second repair for a viewport
    /// the stack has built nothing for (see `repairLayout`).
    @State private var stackGeneration = 0
    /// Stable holder for the timeline's link handler so `.environment(\.openURL, ...)`
    /// keeps the same `OpenURLAction` across body evaluations while reading the latest
    /// `AppModel` and `workingDirectory`.
    @MainActor
    private final class OpenURLBox {
        weak var model: AppModel?
        var workingDirectory: String?
        private var cachedAction: OpenURLAction?

        var action: OpenURLAction {
            if let cachedAction { return cachedAction }
            let action = OpenURLAction { [weak self] url in
                guard let self else { return .discarded }
                if let headID = HydraMentionTarget.threadID(in: url) {
                    self.model?.openThread(headID)
                    return .handled
                }
                MarkdownLinkOpener.open(url, base: self.workingDirectory)
                return .handled
            }
            cachedAction = action
            return action
        }
    }
    /// The rows' way to the reveal (see `revealEnd`), made once for the timeline's life.
    @State private var revealBox = TimelineRevealBox()
    @State private var openURLBox = OpenURLBox()
    /// The blocks as last built. This body re-runs for plenty of reasons the conversation
    /// knows nothing about (the reader starting or ending a scroll, the column resizing, a
    /// setting elsewhere), and partitioning every entry into blocks again each time is work
    /// the stack throws straight away. It lives in an object, so reusing a build is not a
    /// state write.
    private var blockCache: TimelineBlockCache { TimelineBlockCache.cache(for: runtime.threadID) }

    var body: some View {
        #if DEBUG
        let _ = tracking.bindTrace(runtime.threadID, viewportHeight)
        #endif
        let entries = runtime.entries
        let thread = model.thread(runtime.threadID)
        // Every head the chat ever sent out, not only those still in the panel: a head that
        // finished and left for the sidebar is still named in the prose above, and keeps its
        // glyph and colour there rather than falling back to plain text as it clears. With
        // Hydra on, the whole roster besides: the lead names its heads in the prose before
        // the block that sends them out, so a name is drawn as its head from the first
        // frame rather than as plain text until the spawn lands.
        let headThreads = model.children(of: runtime.threadID).filter(\.isHydraHead)
        // The cache reads whether a tool row delivers a picture (a flag that rarely flips), never
        // message text or tool output, so a streaming reply or a running command redraws
        // its own row and never brings this body with it.
        // Every unarchived head, in the panel or not: a finished head that has already left
        // the panel for the sidebar (auto-clear, or Clear finished heads) keeps its pill
        // until its batch reports, so the list is not the panel's.
        let team = headThreads.filter { !$0.isArchived }
        let finished = HydraHeadsWorkingRow.finishedHeads(in: team).sorted { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }
        let since = runtime.isRunning ? runtime.turnStartedAt : nil
        let earlier = since.map { cut in finished.filter { ($0.finishedAt ?? .distantPast) < cut } } ?? []
        let earlierIndices = Set(earlier.map(\.index))
        let later = finished.filter { !earlierIndices.contains($0.index) }
        let pills = HeadPills(earlier: earlier.map(\.index), later: later.map(\.index))
        // A backgrounded command still running after the turn ended: kept out of the cache,
        // so the row comes and goes with the list.
        let waitingTasks = !runtime.showsRunning ? runtime.backgroundTasks : []
        let showsHelpersWorking = HelpersWorkingRow.shows(runtime: runtime, model: model)
        let resolved = blockCache.resolvedBlocks(
            for: entries,
            showReasoning: false,
            isRunning: runtime.isRunning,
            pills: pills,
            waitingTasks: waitingTasks,
            showsHelpersWorking: showsHelpersWorking && runtime.outgoing.isEmpty,
            outgoing: runtime.outgoing.map(\.entry)
        )
        let blocks = resolved.blocks
        let branchOrigin = thread?.branchOrigin
        // The trailing synthetic rows carry no turn, so the anchor search reads the same
        // turns as over the cached blocks alone.
        let branchDivider = blockCache.branchDividerPlacement(
            for: branchOrigin,
            in: blocks,
            isLoadingHistory: runtime.isLoadingHistory
        )
        let hydraMentionPersonas = blockCache.mentionPersonas(
            for: headThreads,
            roster: thread.map(model.hydraIsOn) ?? false
        )
        let turnsWithMultipleEntries = blockCache.turnsWithMultipleEntries
        // A head's name in the prose leads to its own chat. A reused name points at the
        // newest head, so the oldest heads lose: iterate oldest first and let each write
        // over the last.
        let hydraMentionTargets = blockCache.mentionTargets(for: headThreads)
        // A history still being read off the main thread is not an empty thread: the
        // prompt for a new one would flash for the frames before it lands. Its newest
        // turns land first and show while the older ones are read.
        Group {
            if runtime.isLoadingHistory && blocks.isEmpty {
                Color.clear
            } else if blocks.isEmpty && !runtime.isRunning {
                // A branched thread starts with its quiet origin divider instead of the
                // forwarded-context banner (it may also carry a continuation).
                // A forwarded thread starts empty too, but it is not a new one: it explains
                // where it came from before the reader picks anything.
                Group {
                    if let branchOrigin {
                        branchOriginStart(branchOrigin)
                    } else if let continuation = runtime.continuation {
                        continuationStart(continuation)
                    } else {
                        NewThreadPrompt(threadID: runtime.threadID, projectName: projectName)
                    }
                }
                .onAppear {
                    scrollChrome.update(travel: 0)
                    if scrollState.showsJumpButton { scrollState.showsJumpButton = false }
                }
            } else {
                timeline(blocks, outline: resolved.outline, outlineIDs: resolved.outlineIDs, thread: thread, branchOrigin: branchOrigin, branchDivider: branchDivider, turnsWithMultipleEntries: turnsWithMultipleEntries, hydraMentionPersonas: hydraMentionPersonas, hydraMentionTargets: hydraMentionTargets)
            }
        }
        .background {
            ThreadResultReadObserver(model: model, threadID: runtime.threadID)
        }
    }

    /// What an empty forwarded thread shows before its first message: the source it
    /// continues, the choice still to make, and the way back to the original. Never the
    /// carried-over context itself, and never any of the source's transcript.
    private func continuationStart(_ continuation: ThreadContinuation) -> some View {
        VStack(spacing: 10) {
            ContinuationSourceLabel(sourceTitle: continuation.sourceTitle)
                .font(.chat(size: 15, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
            Text("Choose a model or combo below, then send a message to continue.")
                .font(.chat(size: 13))
                .foregroundStyle(Chrome.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if continuation.isTruncated {
                Text("Context carried over; some messages were shortened or omitted.")
                    .font(.chat(size: 12))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The source may have been deleted since; the view still explains the
            // continuation and the button is left out.
            if model.thread(continuation.sourceThreadID) != nil {
                Button("Open original chat") {
                    model.openThread(continuation.sourceThreadID)
                }
                .buttonStyle(.plain)
                .font(.chat(size: 13))
                .foregroundStyle(Chrome.accent)
                .padding(.top, 2)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
        .frame(minWidth: 0, maxWidth: 520)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What a branched thread with no copied turns shows before its first message:
    /// the quiet branch-origin divider resting in the same column geometry as the timeline.
    private func branchOriginStart(_ origin: ThreadBranchOrigin) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            BranchOriginDivider(sourceID: origin.sourceID, sourceTitle: origin.sourceTitle)
        }
        .frame(minWidth: 0, maxWidth: 820, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, Chrome.contentTopInset)
        .padding(.bottom, 18)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func timeline(_ blocks: [DisplayBlock], outline: [MinimapOutlineBlock], outlineIDs: [String], thread: ChatThread?, branchOrigin: ThreadBranchOrigin?, branchDivider: BranchDividerPlacement?, turnsWithMultipleEntries: Set<UUID>, hydraMentionPersonas: [HydraPersona], hydraMentionTargets: [String: HydraMentionTarget]) -> some View {
        // The window is anchored on identity rather than a fixed suffix, so a block
        // appended at the end never pushes one out the front in the same pass. Older
        // history still loads on demand; only this start moves.
        let cold = initialColdWindow(in: blocks)
        let startIndex = cold?.startIndex ?? windowStartIndex(in: blocks)
        let hidden = startIndex
        let range = cold?.range ?? mountedWindow?.range(in: blocks, start: startIndex) ?? startIndex..<blocks.count
        let visible = Array(blocks[range])
        let sums = measurements.prefix(blocks)
        let topSpace = cold?.unpinnedAnchorOffset.map { max(0, $0) } ?? (sums[range.lowerBound] - sums[startIndex])
        let bottomSpace = cold?.unpinnedAnchorOffset != nil ? 0 : (sums[blocks.count] - sums[range.upperBound])
        let initialAnchor: UnitPoint = cold?.unpinnedAnchorOffset != nil ? .top : .bottom
        measurements.noteArrivals(outlineIDs, questions: runtime.questions.map(\.id))
        // The turns a row may offer to revert. Read here, once, so a turn record changing
        // (checkpoints, diffs, anchors) re-runs this body alone; rows get a plain flag that
        // only changes when their own answer does.
        let rewindable: Set<UUID>
        if supportsRewind && !runtime.isRunning {
            rewindable = blockCache.rewindableTurns(for: runtime.turns, revision: runtime.turnsStructureRevision, runtime: runtime)
        } else {
            rewindable = []
        }
        let hydraWaitingTurns = blockCache.hydraWaitingTurns(
            for: thread?.hydraJobs ?? [],
            visible: visible,
            entries: runtime.entries,
            turnsStructureRevision: runtime.turnsStructureRevision
        )
        let continuableTurn = continuableTurnID(thread: thread)
        openURLBox.model = model
        openURLBox.workingDirectory = workingDirectory
        // The rail floats over the timeline's leading gutter instead of taking layout
        // space, so the conversation stays centered exactly like the composer.
        // Ticks centre in the full column height, so the queue tab opening never moves them.
        return ZStack(alignment: .leading) {
            timelineScroll(blocks: blocks, outline: outline, outlineIDs: outlineIDs, visible: visible, hidden: hidden, topSpace: topSpace, bottomSpace: bottomSpace, initialAnchor: initialAnchor, rewindable: rewindable, hydraWaitingTurns: hydraWaitingTurns, continuableTurn: continuableTurn, turnsWithMultipleEntries: turnsWithMultipleEntries, branchOrigin: branchOrigin, branchDivider: branchDivider)
            // The rail fades with the slide of the panel that takes its edge.
            MinimapReserveContainer(
                visibility: columnVisibility,
                liveResize: liveResize,
                runtime: runtime,
                showsMinimap: showsMinimap
            ) {
                if showsMinimap, outline.lazy.filter(\.hasUserMessage).prefix(2).count > 1 {
                    // The rail starts under the title bar: nothing of it, not its hover
                    // tracking nor its scrub gesture, may sit over the window buttons and
                    // the chrome row at the top of the column.
                    TimelineMinimapColumn(
                        blocks: blocks,
                        outline: outline,
                        tracking: tracking,
                        centerHeight: max(0, columnHeight - WindowChrome.titlebarHeight),
                        onNavigate: { id, animated in jump(to: id, in: blocks, animated: animated) }
                    )
                    .equatable()
                    .frame(width: 30)
                    .frame(maxHeight: .infinity)
                    .padding(.top, WindowChrome.titlebarHeight)
                    // The hover card reaches over the conversation instead of being painted under it.
                    .transition(.opacity)
                }
            }
        }
        .environment(\.hydraMentionPersonas, hydraMentionPersonas)
        .environment(\.hydraMentionTargets, hydraMentionTargets)
        .environment(\.markdownLinkBase, workingDirectory)
        // A head's name in the prose opens the head's chat; every other link resolves
        // local paths against the chat's working directory.
        .environment(\.openURL, openURLBox.action)
    }

    /// Jump the timeline to a minimap block. A target above the loaded
    /// window first loads history down to it, then scrolls once layout
    /// exists. Jumping away from the latest unpins the follow behavior, so
    /// streaming text never yanks the reader back down.
    private func jump(to id: String, in blocks: [DisplayBlock], animated: Bool) {
        tracking.noteUserNavigation()
        let far = id == blocks.last?.id && tracking.distanceFromBottom > Self.farJump(viewportHeight)
        let previousWindow = mountedWindow
        var needsExpand = false
        if let index = blocks.firstIndex(where: { $0.id == id }) {
            let firstVisible = windowStartIndex(in: blocks)
            if index < firstVisible {
                windowStartID = blocks[index].id
                needsExpand = true
            }
            tracking.isPinnedToBottom = (id == blocks.last?.id)
            anchorsBottomOnGrowth = tracking.isPinnedToBottom || needsExpand
        }
        if let index = blocks.firstIndex(where: { $0.id == id }), !tracking.isPinnedToBottom {
            // Mount the target and nearby rows; distant unknown rows remain estimated spacers.
            mountedWindow = MountedWindow(measurements.window(around: index, in: blocks, start: windowStartIndex(in: blocks), viewport: viewportHeight), in: blocks)
            needsExpand = true
        } else { mountTail(in: blocks) }
        needsExpand = needsExpand || mountedWindow != previousWindow
        if !tracking.isPinnedToBottom, measurements.frames[id] == nil || !animated {
            keepAnchor(id, offset: 0, scrollFirst: true)
            return
        }
        let generation = tracking.navigationGeneration
        let scroll = { @MainActor in
            guard generation == tracking.navigationGeneration else { return }
            position.scrollTo(id: id, anchor: .top)
        }
        if animated && !far {
            if needsExpand {
                DispatchQueue.main.async { withAnimation(.smooth(duration: 0.35)) { scroll() } }
            } else {
                withAnimation(.smooth(duration: 0.35)) { scroll() }
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            if needsExpand {
                DispatchQueue.main.async { withTransaction(transaction) { scroll() } }
            } else {
                withTransaction(transaction) { scroll() }
            }
        }
    }

    /// Puts a reader at the end back on it, unanimated, on the next run-loop turn. One snap
    /// per turn, checked when it runs, so geometry that keeps changing cannot queue a scroll
    /// per change.
    private func scheduleBottomSnap() {
        guard tracking.placementToken == nil, !tracking.bottomSnapPending else { return }
        tracking.bottomSnapPending = true
        let generation = tracking.navigationGeneration
        DispatchQueue.main.async {
            tracking.bottomSnapPending = false
            guard tracking.placementToken == nil, generation == tracking.navigationGeneration, !tracking.isReaderInteracting, abs(tracking.distanceFromBottom) > 1 else { return }
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
        }
    }

    /// Brings more older blocks into the window: one page, or up to `count`. The bottom
    /// stays held while they measure, then the reader's block returns to its old viewport
    /// offset once rather than letting the inserted page carry the viewport away.
    private func loadEarlier(in blocks: [DisplayBlock], to count: Int? = nil, source: StaticString = "load") {
        guard !historyLoadPending else { return }
        let start = windowStartIndex(in: blocks)
        // `count` is how many of the newest blocks to keep; with no count, one more page
        // of older ones. The start only ever moves back, never forward: an append is not
        // a reason to hide a row that was visible a frame ago.
        let target = count.map { max(0, blocks.count - $0) } ?? max(0, start - TimelineWindow.page)
        guard target < start else { return }
        let current = mountedWindow?.range(in: blocks, start: start) ?? start..<blocks.count
        // The clip's own origin, not the last geometry callback: wheel input AppKit has
        // already applied but SwiftUI has not reported would otherwise be lost from the
        // anchor and later undone by the restore. Same coordinates as `tracking.offset`.
        let liveOffset = tracking.liveOffset
        let anchorBlock = blocks[current].first { block in
            measurements.viewportFrame(block.id, offset: liveOffset).map { $0.maxY > 0 && $0.minY < viewportHeight } ?? false
        } ?? blocks[current].first { measurements.frames[$0.id] != nil }
        let anchor = anchorBlock.flatMap { block in
            measurements.viewportFrame(block.id, offset: liveOffset).map { (id: block.id, offset: $0.minY) }
        }
        historyGeneration += 1
        historyRequest = HistoryRequest(threadID: runtime.threadID, navigation: tracking.navigationGeneration,
                                        generation: historyGeneration, measurementGeneration: measurements.generation,
                                        ids: Set(blocks[target..<start].map(\.id)), anchorID: anchor?.id,
                                        anchorOffset: anchor?.offset ?? 0)
        tracking.historyLoadPending = true
        tracking.historyReaderDelta = 0
        tracking.historySyncShift = 0
        tracking.syncProbeBaseline()
        anchorsBottomOnGrowth = true
        warmMarkdown(for: blocks[target..<start])
        windowStartID = blocks[target].id
        // The new page has never been measured, so it is built; the blocks the reader is
        // on stay as they are rather than the whole window being built again.
        if let window = mountedWindow {
            mountedWindow = MountedWindow(lowerID: blocks[target].id, upperID: window.upperID)
        }
        tracking.requestMeasurementPass()
        #if DEBUG
        if TimelineTrace.isEnabled {
            tracking.traceHistoryLoad(
                source: source,
                windowStartBefore: start,
                windowStartAfter: target,
                hidden: target,
                anchorID: anchor?.id,
                anchorOffset: anchor?.offset ?? 0
            )
        }
        #endif
    }

    private func cancelHistoryRequest() {
        #if DEBUG
        // Wheel ticks route through navigationAction when idle; emit only when cancelling a request.
        if TimelineTrace.isEnabled, historyRequest != nil || tracking.historyLoadPending {
            tracking.traceHistoryCancel(
                source: "cancel",
                anchorID: historyRequest?.anchorID,
                historyReaderDelta: tracking.historyReaderDelta
            )
        }
        #endif
        historyGeneration += 1
        historyRequest = nil
        tracking.historyLoadPending = false
        tracking.historyReaderDelta = 0
        tracking.historySyncShift = 0
        tracking.pendingSyncShift = 0
        tracking.isSyncShiftingHistory = false
        anchorsBottomOnGrowth = tracking.isPinnedToBottom
    }

    private func settleMeasurements(in blocks: [DisplayBlock]) {
        if let request = historyRequest {
            guard request.threadID == runtime.threadID,
                  request.navigation == tracking.navigationGeneration,
                  request.generation == historyGeneration,
                  request.measurementGeneration == measurements.generation else {
                cancelHistoryRequest()
                return
            }
            guard !request.anchorRestored else { return }
            let existing = Set(blocks.map(\.id))
            guard request.ids.intersection(existing).allSatisfy({ measurements.frames[$0] != nil }) else { return }
            if let anchorID = request.anchorID, existing.contains(anchorID), measurements.frames[anchorID] == nil {
                return
            }
            guard tracking.placementToken == nil else { return }
            if !tracking.isPinnedToBottom, let anchorID = request.anchorID, existing.contains(anchorID) {
                historyRequest?.anchorRestored = true
                DispatchQueue.main.async {
                    guard request.threadID == runtime.threadID,
                          request.navigation == tracking.navigationGeneration,
                          request.generation == historyGeneration,
                          request.measurementGeneration == measurements.generation else {
                        #if DEBUG
                        if TimelineTrace.isEnabled {
                            let reason: StaticString
                            if request.threadID != runtime.threadID {
                                reason = "threadChanged"
                            } else if request.navigation != tracking.navigationGeneration {
                                reason = "navigationChanged"
                            } else if request.generation != historyGeneration {
                                reason = "generationChanged"
                            } else {
                                reason = "measurementInvalidated"
                            }
                            let clipMinY = tracking.probe?.enclosingScrollView?.contentView.bounds.minY
                            tracking.traceHistoryRestore(
                                source: "async",
                                restoreDelta: nil,
                                historyReaderDelta: tracking.historyReaderDelta,
                                beforeY: clipMinY,
                                afterY: clipMinY,
                                movedY: 0,
                                skipped: true,
                                reason: reason
                            )
                        }
                        #endif
                        return
                    }
                    // Measure the anchor against the clip it is about to move: wheel or momentum
                    // events between the last geometry callback and this pass have moved the clip
                    // and are already in `historyReaderDelta`, so a stale offset counts them twice.
                    let liveOffset = tracking.liveOffset
                    var restoredOffset = liveOffset
                    #if DEBUG
                    let traceEnabled = TimelineTrace.isEnabled
                    let traceReaderDelta = traceEnabled ? tracking.historyReaderDelta : 0
                    var traceDelta: CGFloat?
                    var traceBeforeY = traceEnabled ? tracking.probe?.enclosingScrollView?.contentView.bounds.minY : nil
                    var traceAfterY = traceBeforeY
                    var traceMovedY: CGFloat = 0
                    var traceSkipped = true
                    var traceReason: StaticString?
                    if traceEnabled {
                        if tracking.placementToken != nil {
                            traceReason = "placementActive"
                        } else if tracking.isPinnedToBottom {
                            traceReason = "pinnedToBottom"
                        } else {
                            traceReason = "missingAnchorFrame"
                        }
                    }
                    #endif
                    if tracking.placementToken == nil, !tracking.isPinnedToBottom,
                       let frame = measurements.viewportFrame(anchorID, offset: liveOffset) {
                        let restoreDelta = HistoryAnchorMath.restoreDelta(
                            anchorMinY: frame.minY,
                            anchorOffset: request.anchorOffset,
                            readerDelta: tracking.historyReaderDelta
                        )
                        #if DEBUG
                        if traceEnabled {
                            traceDelta = restoreDelta
                            traceReason = abs(restoreDelta) <= 0.5 ? "withinThreshold" : "noScrollView"
                        }
                        #endif
                        if abs(restoreDelta) > 0.5, let scroll = tracking.probe?.enclosingScrollView {
                            tracking.isRestoringHistory = true
                            let clip = scroll.contentView
                            let beforeY = clip.bounds.minY
                            let beforeTrackingOffset = tracking.offset
                            let target = NSRect(origin: NSPoint(x: clip.bounds.minX, y: beforeY + restoreDelta), size: clip.bounds.size)
                            clip.scroll(to: clip.constrainBoundsRect(target).origin)
                            scroll.reflectScrolledClipView(clip)
                            let movedY = clip.bounds.minY - beforeY
                            #if DEBUG
                            if traceEnabled {
                                traceBeforeY = beforeY
                                traceAfterY = clip.bounds.minY
                                traceMovedY = movedY
                                traceSkipped = false
                                traceReason = nil
                            }
                            #endif
                            restoredOffset = clip.bounds.minY
                            tracking.resetDrift()
                            if abs(movedY) <= 0.5 || tracking.offset != beforeTrackingOffset {
                                tracking.isRestoringHistory = false
                            } else {
                                DispatchQueue.main.async { tracking.isRestoringHistory = false }
                            }
                        }
                    }
                    #if DEBUG
                    if traceEnabled {
                        tracking.traceHistoryRestore(
                            source: "async",
                            restoreDelta: traceDelta,
                            historyReaderDelta: traceReaderDelta,
                            beforeY: traceBeforeY,
                            afterY: traceAfterY,
                            movedY: traceMovedY,
                            skipped: traceSkipped,
                            reason: traceReason
                        )
                    }
                    #endif
                    historyRequest = nil
                    tracking.historyLoadPending = false
                    tracking.historyReaderDelta = 0
                    tracking.historySyncShift = 0
                    anchorsBottomOnGrowth = tracking.isPinnedToBottom
                    if tracking.isPinnedToBottom { scheduleBottomSnap() }
                    updateMountedWindow(in: blocks, offset: restoredOffset, height: viewportHeight)
                    updateJumpButton()
                    warmPreviousPage(in: blocks)
                }
                return
            }
            #if DEBUG
            if TimelineTrace.isEnabled {
                let settleClipY = tracking.probe?.enclosingScrollView?.contentView.bounds.minY
                let settleReason: StaticString
                if tracking.isPinnedToBottom {
                    settleReason = "pinnedToBottom"
                } else if request.anchorID == nil {
                    settleReason = "noAnchor"
                } else {
                    settleReason = "anchorRemoved"
                }
                tracking.traceHistoryRestore(
                    source: "settle",
                    restoreDelta: nil,
                    historyReaderDelta: tracking.historyReaderDelta,
                    beforeY: settleClipY,
                    afterY: settleClipY,
                    movedY: 0,
                    skipped: true,
                    reason: settleReason
                )
            }
            #endif
            historyRequest = nil
            tracking.historyLoadPending = false
            tracking.historyReaderDelta = 0
            tracking.historySyncShift = 0
            anchorsBottomOnGrowth = tracking.isPinnedToBottom
            if tracking.isPinnedToBottom { scheduleBottomSnap() }
            warmPreviousPage(in: blocks)
        }
        guard tracking.placementToken == nil else { return }
        let remeasured = remeasurePending
        if remeasurePending {
            let start = windowStartIndex(in: blocks)
            guard let range = mountedWindow?.range(in: blocks, start: start),
                  blocks[range].allSatisfy({ measurements.frames[$0.id] != nil }) else { return }
            remeasurePending = false
        }
        if tracking.rebuildingStackGeneration == stackGeneration {
            tracking.rebuildingStackGeneration = nil
        }
        updateMountedWindow(in: blocks, offset: tracking.offset, height: viewportHeight, narrowAfterMeasurement: remeasured)
    }

    private func bindReveal() {
        revealBox.disclosure = anchorDisclosure
        revealBox.action = revealEnd
        revealBox.follow = followEnd
    }

    private func invalidateMeasurements(in blocks: [DisplayBlock], width: CGFloat) {
        guard width > 0, !blocks.isEmpty else { return }
        let fontSizes = [TypeScale.shared.ui, TypeScale.shared.content, TypeScale.shared.code]
        guard columnVisibility.isShown, widthLayout.paneGeometry.isShown else {
            // A prebuilt column can retain its first measurements. Later font/content
            // changes are reconciled on reveal, without replacing a hidden stack.
            if measurements.width == 0 {
                measurements.width = width
                widthLayout.fontSizes = fontSizes
            } else if widthLayout.fontSizes != fontSizes {
                widthLayout.needsRemeasure = true
            }
            return
        }
        guard measurements.width != width || widthLayout.fontSizes != fontSizes || widthLayout.needsRemeasure else { return }
        if measurements.width == 0, !widthLayout.needsRemeasure, !isReshaping {
            let expectedRowWidth = max(0, min(820, width - 40))
            if measurements.frames.isEmpty
                || measurements.frames.values.allSatisfy({ abs($0.width - expectedRowWidth) <= 1.5 }) {
                measurements.width = width
                widthLayout.fontSizes = fontSizes
                return
            }
        }
        let widthChanged = measurements.width != width
        let fontsChanged = widthLayout.fontSizes != fontSizes
        let start = windowStartIndex(in: blocks)
        let current = mountedWindow?.range(in: blocks, start: start) ?? start..<blocks.count
        let readerAnchor = blocks[current].first { block in
            measurements.viewportFrame(block.id, offset: tracking.offset).map { $0.maxY > 0 && $0.minY < viewportHeight } ?? false
        }.flatMap { block in measurements.viewportFrame(block.id, offset: tracking.offset).map { (block.id, $0.minY) } }
        // Width and font sizes are unchanged, so frames recorded while hidden remain valid.
        // Reconcile the mounted window and reader anchor in place instead of rebuilding the
        // stack; fall back to the full rebuild only when an earlier remeasure is still pending,
        // the anchor row lacks a recorded frame, or any mounted frame is non-finite.
        if !widthChanged, !fontsChanged, widthLayout.needsRemeasure, !remeasurePending {
            let hasValidAnchor = !current.isEmpty
                && current.lowerBound < blocks.count
                && measurements.frames[blocks[current.lowerBound].id].map { $0.height.isFinite && $0.minY.isFinite } == true
            let framesFinite = blocks[current].allSatisfy { block in
                measurements.frames[block.id].map { $0.height.isFinite && $0.minY.isFinite } ?? true
            }
            if hasValidAnchor, framesFinite {
                widthLayout.needsRemeasure = false
                if !tracking.isPinnedToBottom, let readerAnchor {
                    if historyRequest != nil { cancelHistoryRequest() }
                    keepAnchor(readerAnchor.0, offset: readerAnchor.1, scrollFirst: false)
                }
                updateMountedWindow(in: blocks, offset: tracking.offset, height: viewportHeight)
                tracking.requestMeasurementPass()
                return
            }
        }
        let rebuildReason: String?
        if widthChanged {
            rebuildReason = "width"
        } else if fontsChanged {
            rebuildReason = "font"
        } else if widthLayout.needsRemeasure {
            rebuildReason = "remeasure"
        } else {
            rebuildReason = nil
        }
        widthLayout.fontSizes = fontSizes
        widthLayout.needsRemeasure = false
        cancelHistoryRequest()
        if mountedWindow == nil {
            let index = readerAnchor.flatMap { anchor in blocks.firstIndex { $0.id == anchor.0 } }
            mountedWindow = MountedWindow(index.map { measurements.window(around: $0, in: blocks, start: start, viewport: viewportHeight) }
                ?? measurements.tail(of: blocks, start: start, viewport: viewportHeight), in: blocks)
        }
        // Tables remembered at another width would wrap at it on their next mount.
        if widthChanged { TableBlock.forgetMeasuredWidths() }
        measurements.invalidate(width: width)
        remeasurePending = true
        // Recreating the finite stack guarantees a callback even if a row's frame stays identical.
        bumpStackGeneration()
        if SwitchLatency.isActive, columnVisibility.isShown, let rebuildReason {
            SwitchLatency.noteStackRebuild(reason: rebuildReason, rows: blocks.count)
        }
        if !tracking.isPinnedToBottom, let readerAnchor {
            keepAnchor(readerAnchor.0, offset: readerAnchor.1, scrollFirst: false)
        }
        tracking.requestMeasurementPass()
    }

    private func bumpStackGeneration() {
        stackGeneration += 1
        tracking.rebuildingStackGeneration = stackGeneration
    }

    /// Makes the stack reach the conversation's end for a reader being taken there. Close
    /// by, the window just stretches to the end; far up, it jumps to the newest blocks
    /// alone, rather than building every block in between.
    private func mountTail(in blocks: [DisplayBlock]) {
        guard let window = mountedWindow, window.upperID != nil, !blocks.isEmpty else { return }
        if tracking.distanceFromBottom > Self.farJump(viewportHeight) {
            mountedWindow = MountedWindow(measurements.tail(of: blocks, start: windowStartIndex(in: blocks), viewport: viewportHeight), in: blocks)
        } else {
            mountedWindow = MountedWindow(lowerID: window.lowerID, upperID: nil)
        }
    }

    /// Past this distance from the end, a trip there lands at once: a glide would pass over
    /// blocks the stack holds only as spacers.
    private static func farJump(_ viewportHeight: CGFloat) -> CGFloat {
        max(1200, viewportHeight * 2)
    }

    /// The index of the first block the lazy window keeps. Anchored on identity, a block
    /// appended at the end leaves it where it was. A start whose block has left the
    /// conversation falls back to the newest `firstPaint` blocks.
    private func windowStartIndex(in blocks: [DisplayBlock]) -> Int {
        if let windowStartID, let index = blocks.firstIndex(where: { $0.id == windowStartID }) {
            return index
        }
        if let held = coldStart.id, let index = blocks.firstIndex(where: { $0.id == held }) {
            return index
        }
        return max(0, blocks.count - TimelineWindow.firstPaint)
    }

    /// First-frame slice on a cold column switch: mounts only enough blocks to cover one
    /// screenful (at the end or starting at a saved unpinned anchor), before the next
    /// runloop turn expands to the resting window.
    private func initialColdWindow(in blocks: [DisplayBlock]) -> (startIndex: Int, range: Range<Int>, unpinnedAnchorOffset: CGFloat?)? {
        guard windowStartID == nil, mountedWindow == nil, !blocks.isEmpty, initialFrame.isActive else { return nil }
        let targetHeight = max(600, columnHeight > 0 ? columnHeight : initialPaneHeight)
        let saved = TimelinePresentationStore.existingEntry(for: runtime.threadID)
        let savedFrames = Self.usableFrames(saved, width: measurements.width)
        func estimatedHeight(_ block: DisplayBlock) -> CGFloat {
            if let known = measurements.frames[block.id]?.height ?? savedFrames?[block.id]?.height {
                return known
            }
            return Self.coldRowEstimate(block)
        }
        // An unpinned restore keeps the regular path: its anchor offset is applied by
        // `restorePresentation`, and a first frame placed at the anchor's top jumps twice.
        if let saved, !saved.pinned, saved.anchorID != nil { return nil }
        let lower = coldTailStartIndex(in: blocks, targetHeight: targetHeight, savedFrames: savedFrames)
        coldStart.id = blocks[lower].id
        return (lower, lower..<blocks.count, nil)
    }

    private func coldTailStartIndex(in blocks: [DisplayBlock], targetHeight: CGFloat? = nil, savedFrames: [String: CGRect]? = nil) -> Int {
        guard !blocks.isEmpty else { return 0 }
        let height = targetHeight ?? max(600, columnHeight > 0 ? columnHeight : initialPaneHeight)
        let frames: [String: CGRect]?
        if let savedFrames {
            frames = savedFrames
        } else {
            let saved = TimelinePresentationStore.existingEntry(for: runtime.threadID)
            frames = Self.usableFrames(saved, width: measurements.width)
        }
        var lower = blocks.count
        var covered: CGFloat = 0
        var allKnown = true
        let minLower = max(0, blocks.count - TimelineWindow.initial)
        while lower > minLower {
            lower -= 1
            let measuredHeight = measurements.frames[blocks[lower].id]?.height
            let savedHeight = frames?[blocks[lower].id]?.height
            let rowHeight: CGFloat
            if let measuredHeight, measuredHeight.isFinite, measuredHeight > 0 {
                rowHeight = measuredHeight
            } else if let savedHeight, savedHeight.isFinite, savedHeight > 0 {
                rowHeight = savedHeight
            } else {
                allKnown = false
                rowHeight = Self.coldRowEstimate(blocks[lower])
            }
            covered += rowHeight + TimelineMetrics.rowSpacing
            if covered >= height, allKnown || blocks.count - lower >= TimelineWindow.firstPaint { break }
        }
        return lower
    }

    /// The expansion after a cold switch's first frame: restore the saved presentation,
    /// or grow the first-frame slice to the resting window at the end.
    private func expandAfterColdFrame(in blocks: [DisplayBlock], held: String?) {
        cancelHistoryRequest()
        if !restorePresentation(in: blocks) {
            if windowStartID == nil {
                let seeded = held.flatMap { id in blocks.firstIndex(where: { $0.id == id }) } ?? coldTailStartIndex(in: blocks)
                windowStartID = blocks[seeded].id
            }
            tracking.holdEnd(for: 1.0)
            loadEarlier(in: blocks, to: TimelineWindow.initial, source: "open")
            tracking.armBlankWatch("open")
        }
        warmPreviousPage(in: blocks)
    }

    private func warmPreviousPage(in blocks: [DisplayBlock]) {
        let nextStart = windowStartIndex(in: blocks)
        guard nextStart > 0 else { return }
        warmMarkdown(for: blocks[max(0, nextStart - TimelineWindow.page)..<nextStart])
    }

    /// Saved row heights hold only at the width and type sizes they were measured at; a
    /// column at another width (or not yet measured) estimates instead.
    private static func usableFrames(_ saved: TimelinePresentation?, width: CGFloat) -> [String: CGRect]? {
        guard let saved, width > 0, saved.width == width,
              saved.fontSizes == [TypeScale.shared.ui, TypeScale.shared.content, TypeScale.shared.code] else { return nil }
        return saved.frames
    }

    private static func coldRowEstimate(_ block: DisplayBlock) -> CGFloat {
        switch block {
        case .turn(_, _, let entries, _, _):
            var replyBytes = 0
            var promptBytes = 0
            for entry in entries.reversed() {
                if replyBytes == 0, case .assistant(let message) = entry.item.content {
                    replyBytes = message.text.utf8.count
                } else if promptBytes == 0, case .user(let message) = entry.item.content {
                    promptBytes = min(600, message.text.utf8.count)
                }
                if replyBytes > 0 && promptBytes > 0 { break }
            }
            let lines = CGFloat((replyBytes + promptBytes) / 72)
            return min(1400, 96 + max(44, lines * 20))
        case .group(let group, _, _):
            if case .single(let entry) = group, case .assistant(let message) = entry.item.content {
                let lines = CGFloat(message.text.utf8.count / 72)
                return min(1400, 48 + max(32, lines * 20))
            }
            return 112
        case .working, .headsWorking, .backgroundTasks, .helpersWorking:
            return 72
        }
    }

    /// A scroll that lands at once, for following growth the reader is already looking at.
    private static var unanimated: Transaction {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        return transaction
    }

    private func currentMentionsAndTargets() -> (mentions: [HydraPersona], targets: [String: HydraMentionTarget]) {
        let thread = model.thread(runtime.threadID)
        let headThreads = model.children(of: runtime.threadID).filter(\.isHydraHead)
        let mentions = blockCache.mentionPersonas(
            for: headThreads,
            roster: thread.map(model.hydraIsOn) ?? false
        )
        return (mentions, blockCache.mentionTargets(for: headThreads))
    }

    /// Parses every finished reply's markdown off the main thread, so rows scrolling into
    /// view for the first time never parse on the frame. Cached texts are skipped.
    private func warmMarkdown() async {
        let linkBase = workingDirectory
        var proseTexts: [String] = []
        var unparsed: [String] = []
        var seenUnparsed: Set<String> = []
        var scanned = 0
        for entry in runtime.entries.reversed() {
            guard case .assistant(let message) = entry.item.content, !message.isStreaming else { continue }
            scanned += 1
            if proseTexts.count < MarkdownView.warmCandidateLimit {
                proseTexts.append(message.text)
            }
            if !MarkdownView.isCached(message.text, linkBase: linkBase), seenUnparsed.insert(message.text).inserted {
                unparsed.append(message.text)
            }
            if scanned == MarkdownView.warmScanLimit { break }
        }
        guard !proseTexts.isEmpty || !unparsed.isEmpty else { return }
        if !unparsed.isEmpty {
            try? await MarkdownView.warm(unparsed, linkBase: linkBase)
            guard !Task.isCancelled else { return }
        }
        let context = currentMentionsAndTargets()
        await MarkdownView.warmProseRuns(proseTexts, mentions: context.mentions, targets: context.targets, linkBase: linkBase)
        guard !Task.isCancelled else { return }
        let recentSet = Set(proseTexts)
        let olderWarmed = unparsed.filter { !recentSet.contains($0) && MarkdownView.isCached($0, linkBase: linkBase) }
        if !olderWarmed.isEmpty {
            await MarkdownView.warmProseRuns(olderWarmed, mentions: context.mentions, targets: context.targets, linkBase: linkBase)
        }
    }

    /// Starts the next history page's parse before its blocks enter the window. The page
    /// marker also coalesces geometry callbacks and the load that follows them.
    private func warmMarkdown(for page: ArraySlice<DisplayBlock>) {
        guard let first = page.first else { return }
        let linkBase = workingDirectory
        if tracking.warmedMarkdownThreadID != runtime.threadID || tracking.warmedMarkdownLinkBase != linkBase {
            tracking.warmedMarkdownThreadID = runtime.threadID
            tracking.warmedMarkdownLinkBase = linkBase
            tracking.warmedMarkdownPages.removeAll()
        }
        guard tracking.warmedMarkdownPages.insert(first.id).inserted else { return }
        var pageTexts: [String] = []
        var unparsed: [String] = []
        var seenUnparsed: Set<String> = []
        for block in page {
            let entries: [TimelineEntry]
            switch block {
            case .turn(_, _, let blockEntries, _, _):
                entries = blockEntries
            case .group(.single(let entry), _, _):
                entries = [entry]
            case .group(.work(_, let blockEntries, _), _, _), .group(.heads(_, let blockEntries), _, _):
                entries = blockEntries
            default:
                entries = []
            }
            for entry in entries {
                guard case .assistant(let message) = entry.item.content, !message.isStreaming else { continue }
                pageTexts.append(message.text)
                if !MarkdownView.isCached(message.text, linkBase: linkBase), seenUnparsed.insert(message.text).inserted {
                    unparsed.append(message.text)
                }
            }
        }
        guard !pageTexts.isEmpty else { return }
        let context = currentMentionsAndTargets()
        Task { @MainActor in
            if !unparsed.isEmpty {
                try? await MarkdownView.warm(unparsed, linkBase: linkBase)
                guard !Task.isCancelled else { return }
            }
            await MarkdownView.warmProseRuns(pageTexts, mentions: context.mentions, targets: context.targets, linkBase: linkBase)
        }
    }

    /// How a block arrives and leaves. It arrives softly, like everything in the app, and
    /// leaves at once: a row that lingered while it faded kept its height in the lazy
    /// stack a beat longer. A finished turn's block gets no transition at all: it comes
    /// back into the window when older history loads, and a fade over a block that can run
    /// to thousands of points is a whole-layer composite the renderer may draw as nothing.
    /// A turn that is only starting is a prompt and the working line: it arrives like a row.
    /// A work group past a few rows is the same kind of layer, so it gets none either; a
    /// small one still fades in.
    private static func transition(for block: DisplayBlock) -> AnyTransition {
        if case .turn(_, _, _, .some(_), _) = block { return .identity }
        // The reader's own message is there the moment it is sent: a fade starts at nothing,
        // and a busy main thread holds it there.
        if case .turn(_, _, let rows, _, _) = block, let first = rows.first, first.kind == .user,
           case .user(let message) = first.unobservedItem.content, !message.isFromHydra, !message.isHydraBrief { return .identity }
        if case .group(.work(_, let entries, _), _, _) = block, entries.count > softAppearLimit { return .identity }
        return rowTransition
    }

    /// The most rows a work group may hold and still arrive with the soft appear.
    private static let softAppearLimit = 8

    /// A row's own arrival and departure, inside a turn's block as in the stack.
    static let rowTransition: AnyTransition = .asymmetric(
        insertion: .modifier(active: SoftAppearModifier(isVisible: false), identity: SoftAppearModifier(isVisible: true))
            .animation(.softAppear),
        removal: .identity
    )

    private func continuableTurnID(thread: ChatThread?) -> UUID? {
        guard let thread,
              !thread.isHydraHead, !thread.isArchived,
              [.antigravity, .codex, .claude].contains(thread.provider),
              thread.providerSessionID?.isEmpty == false,
              let turn = runtime.turns.last,
              turn.status == .failed || turn.status == .interrupted else { return nil }
        return turn.id
    }

    /// One block row, built outside the stack because the view builder timed the
    /// compiler out on the row's modifier chain.
    private func row(_ block: DisplayBlock, rewindable: Set<UUID>, hydraWaitingTurns: Set<UUID>, continuableTurn: UUID?, turnsWithMultipleEntries: Set<UUID>, branchOriginAfter: ThreadBranchOrigin?) -> some View {
        let canRewind = block.turnID.map { rewindable.contains($0) } ?? false
        let waitsForBlockEnd = block.turnID.map { hydraWaitingTurns.contains($0) } ?? false
        let continuableTurnID = block.turnID.flatMap { $0 == continuableTurn ? $0 : nil }
        let turnHasOutput = block.turnID.map { turnsWithMultipleEntries.contains($0) } ?? false
        let measurementGeneration = measurements.generation
        let context = RowContext(
            workingDirectory: workingDirectory,
            canRewind: canRewind,
            chronological: false,
            continuableTurnID: continuableTurnID,
            continuationDisabled: runtime.isRunning || runtime.isReverting,
            turnHasOutput: turnHasOutput
        )
        // Captured for this mount. A later rebuild uses the next `stackGeneration`, and the
        // row this one leaves behind must not clear that mount's visibility.
        let visibilityOwner = stackGeneration
        return Group {
            if let branchOriginAfter {
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    DisplayBlockView(block: block, runtime: runtime, context: context)
                        .equatable()
                    BranchOriginDivider(sourceID: branchOriginAfter.sourceID, sourceTitle: branchOriginAfter.sourceTitle)
                }
            } else {
                DisplayBlockView(block: block, runtime: runtime, context: context)
                    .equatable()
            }
        }
            .environment(\.hydraWaitsForBlockEnd, waitsForBlockEnd)
            .environment(\.timelineBlockID, block.id)
            .environment(\.markdownMemoryScope, block.id)
            .environment(\.timelineLiveAppearance, measurements.liveIDs.contains(block.id) && !measurements.materializedIDs.contains(block.id))
            .id(block.id)
            .onScrollVisibilityChange(threshold: 0.001) { isVisible in
                tracking.setVisible(block.id, isVisible: isVisible, owner: visibilityOwner)
            }
            .onDisappear { tracking.setVisible(block.id, isVisible: false, owner: visibilityOwner) }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("timelineContent")) }) { frame in
                let hadFrame = measurements.frames[block.id] != nil
                let assumedHeight = measurements.assumedHeight(block.id)
                if measurements.record(block.id, frame: frame, generation: measurementGeneration) {
                    // A row moving while hidden after the reader saw it is stale for the reveal; a
                    // prebuilt column's rows settling their first layout are not, and remeasuring
                    // them rebuilt the whole stack on the switch's frame.
                    if !columnVisibility.isShown, hadFrame, widthLayout.hasBeenShown { widthLayout.needsRemeasure = true }
                    tracking.requestMeasurementPass()
                }
                compensateAboveViewportIfNeeded(
                    blockID: block.id,
                    frame: frame,
                    assumedHeight: assumedHeight,
                    measurementGeneration: measurementGeneration,
                    stackOwner: visibilityOwner
                )
            }
            .transition(measurements.liveIDs.contains(block.id) && !measurements.materializedIDs.contains(block.id) ? Self.transition(for: block) : .identity)
            .onAppear { measurements.materializedIDs.insert(block.id) }
    }

    /// Compensates a row height change strictly above the visible viewport while top-anchored,
    /// shifting the clip view synchronously so visible content stays stationary.
    private func compensateAboveViewportIfNeeded(
        blockID: String,
        frame: CGRect,
        assumedHeight: CGFloat?,
        measurementGeneration: Int,
        stackOwner: Int
    ) {
        guard let assumedHeight, assumedHeight.isFinite, frame.minY.isFinite, frame.height.isFinite else { return }
        let delta = frame.height - assumedHeight
        guard abs(delta) > 0.5 else { return }
        let liveOffset = tracking.liveOffset
        let viewportTop = liveOffset - Chrome.contentTopInset
        guard frame.minY + assumedHeight <= viewportTop else { return }
        if let skipReason = aboveViewportSkipReason(measurementGeneration: measurementGeneration, stackOwner: stackOwner) {
            #if DEBUG
            if TimelineTrace.isEnabled {
                let clipY = tracking.probe?.enclosingScrollView?.contentView.bounds.minY
                tracking.traceAboveViewportCompensation(
                    source: "rowGeometry",
                    rowID: blockID,
                    delta: delta,
                    beforeY: clipY,
                    afterY: clipY,
                    movedY: 0,
                    skipped: true,
                    reason: skipReason
                )
            }
            #endif
            return
        }
        tracking.compensateAboveViewport(delta: delta, rowID: blockID)
    }

    private func aboveViewportSkipReason(measurementGeneration: Int, stackOwner: Int) -> StaticString? {
        if measurementGeneration != measurements.generation { return "measurementGeneration" }
        if stackOwner != stackGeneration || tracking.rebuildingStackGeneration != nil { return "stackRebuild" }
        if remeasurePending { return "remeasurePending" }
        if historyLoadPending || tracking.historyLoadPending { return "historyLoadPending" }
        if tracking.isRestoringHistory || tracking.isSyncShiftingHistory { return "historyShiftInFlight" }
        if tracking.placementToken != nil { return "placementActive" }
        if tracking.isPinnedToBottom { return "pinnedToBottom" }
        if anchorsBottomOnGrowth { return "anchorsBottom" }
        if tracking.isNudging { return "nudging" }
        if liveResize.isActive || isReshaping { return "reshaping" }
        if !columnVisibility.isShown { return "hiddenColumn" }
        return nil
    }

    private func timelineScroll(blocks: [DisplayBlock], outline: [MinimapOutlineBlock], outlineIDs: [String], visible: [DisplayBlock], hidden: Int, topSpace: CGFloat, bottomSpace: CGFloat, initialAnchor: UnitPoint, rewindable: Set<UUID>, hydraWaitingTurns: Set<UUID>, continuableTurn: UUID?, turnsWithMultipleEntries: Set<UUID>, branchOrigin: ThreadBranchOrigin?, branchDivider: BranchDividerPlacement?) -> some View {
        // What the stack renders last: the newest question badge, or the newest block.
        // Its change is something arriving at the end of the conversation.
        let lastEntryID = runtime.questions.last.map { "question-" + $0.id } ?? visible.last?.id
        // The outline the rail resolves against, kept in step with what is laid out. Rows
        // coming and going is when the stack can lose its place; a look a beat from now
        // costs nothing and catches it whether or not any row says so.
        if tracking.setOutline(outline, ids: outlineIDs) {
            tracking.armBlankWatch("outline")
            // A new block at the end under a reader held there: the stack is told where
            // the viewport is, since the block may have landed below rows it built for
            // the viewport before, with the older rows still on screen above the fold.
            if tracking.isPinnedToBottom, !tracking.isArriving { tracking.armViewportRefresh("outline") }
        }
        // This evaluation's own state behind the rows' reveal (see `revealEnd`).
        revealBox.presentation = TimelinePresentationStore.entry(for: runtime.threadID)
        bindReveal()
        tracking.navigationAction = cancelHistoryRequest
        tracking.layoutAction = { settleMeasurements(in: blocks) }
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 0)
                // A forwarded thread keeps saying where it came from, once, at the head of
                // the conversation and outside the folds. Suppressed for branched chats,
                // which render their own branch-origin divider instead.
                if let continuation = runtime.continuation, branchOrigin == nil {
                    ContinuationSourceLabel(sourceTitle: continuation.sourceTitle)
                        .font(.chat(size: 12, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.bottom, TimelineMetrics.rowSpacing)
                }
                if hidden > 0 {
                    // Older history loads itself as the reader nears the top, a page at a
                    // time, so scrolling back never stops at a button; the pill is still
                    // there to tap for anyone who gets to it first.
                    Button {
                        loadEarlier(in: blocks, source: "button")
                    } label: {
                        Label("Show \(hidden) earlier messages", systemImage: "chevron.up")
                            .font(.chat(.callout))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.quaternary.opacity(0.5), in: Capsule(style: .continuous))
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, TimelineMetrics.rowSpacing)
                    .onScrollVisibilityChange(threshold: 0.1) { isVisible in
                        if isVisible { loadEarlier(in: blocks, source: "pill") }
                    }
                }
                // Eager, not lazy: rows of varying height at the visible edge sent a lazy
                // stack pinned to the bottom into a placement loop that never returned to
                // the run loop (release hangs of 16 s to 20 min, all in the lazy item
                // phases). The window keeps the eager stack bounded instead.
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    if topSpace > 0 { Color.clear.frame(height: max(0, topSpace - TimelineMetrics.rowSpacing)) }
                    if let branchOrigin, branchDivider == .top, hidden == 0, topSpace == 0 {
                        BranchOriginDivider(sourceID: branchOrigin.sourceID, sourceTitle: branchOrigin.sourceTitle)
                    }
                    ForEach(visible) { block in
                        row(
                            block,
                            rewindable: rewindable,
                            hydraWaitingTurns: hydraWaitingTurns,
                            continuableTurn: continuableTurn,
                            turnsWithMultipleEntries: turnsWithMultipleEntries,
                            branchOriginAfter: branchDivider == .afterBlock(block.id) ? branchOrigin : nil
                        )
                    }
                    if bottomSpace > 0 { Color.clear.frame(height: max(0, bottomSpace - TimelineMetrics.rowSpacing)) }
                    if let reviewer = runtime.hydraReviewRunning {
                        HydraReviewRunningRow(reviewer: reviewer)
                            .id("hydra-review-running")
                    }
                    if let waitNotice = runtime.hydraCapacityWaitNotice {
                        HydraCapacityWaitRow(notice: waitNotice)
                            .id("hydra-capacity-wait")
                    }
                    // The agent's questions end the conversation as badges until they are answered.
                    if let casting = runtime.chimeraCasting {
                        ChimeraCastingBadgeRow(runtime: runtime)
                            .id(casting.batchID)
                    }
                    ForEach(runtime.questions) { request in
                        QuestionBadgeRow(request: request, runtime: runtime)
                            .id("question-" + request.id)
                            .transition(measurements.liveQuestions.contains(request.id) ? .softAppear : .identity)
                    }
                }
                .id(stackGeneration)
                .modifier(ScrollFreeze(tracking: tracking, visibility: columnVisibility))
            }
            // The rows open their steps against this: an expansion at the end of the
            // conversation scrolls the timeline down to show what opened, in the tap's own
            // transaction, so the glide and the opening are one motion.
            .coordinateSpace(name: "timelineContent")
            .environment(\.revealTimelineEnd, revealBox)
            // The same column as the composer, so messages line up with its edges.
            .frame(minWidth: 0, maxWidth: 820, alignment: .leading)
            .padding(.horizontal, 20)
            // Release the fixed width at rest so a smaller proposal can reach the
            // geometry reader; retaining it would keep the old width feeding itself.
            .modifier(TimelineWidthFrameModifier(visibility: columnVisibility, liveResize: liveResize, runtime: runtime, widthLayout: widthLayout))
            .padding(.top, Chrome.contentTopInset)
            .padding(.bottom, 18)
            // A short conversation still fills the pane, with its messages resting at the bottom.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: viewportHeight, alignment: .top)
            // Inside the content, so the scroll view hosting it can be found for the nudge
            // that tells the lazy stack where the viewport is (`refreshViewport`).
            .background(alignment: .top) {
                ScrollViewProbe(
                    usesTimelineTopFade: usesTimelineTopFade,
                    tracking: tracking,
                    onResolve: { view in
                        tracking.probe = view
                    },
                    onWheel: { tracking.noteWheelInput(offsetDelta: $0) }
                )
                    .frame(width: 0, height: 0)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .id(runtime.threadID)


        // Torn down mid-scroll (a thread switch, a panel closed): the freeze lifts with it,
        // so the app never goes on hearing this timeline as scrolling.
        .onDisappear {
            capturePresentation(threadID: runtime.threadID)
            tracking.placementTask?.cancel()
            tracking.placementTask = nil
            tracking.placementToken = nil
            tracking.activePlacement = nil
            tracking.suspendedPlacement = nil
            cancelHistoryRequest()
            remeasurePending = false
            tracking.rebuildingStackGeneration = nil
            tracking.pendingAboveViewportShift = 0
            tracking.layoutAction = {}
            tracking.navigationAction = {}
            // The box is this view's own state: left bound, its closures over the view keep the
            // runtime, every row and every measurement of a closed chat alive for good.
            revealBox.unbind()
            tracking.setColumnShown(false, on: runtime)
            tracking.endActivity()
        }
        .modifier(ColumnShownReaction(visibility: columnVisibility, initial: true) { shown in
            if shown {
                widthLayout.hasBeenShown = true
                tracking.wakeHiddenPrebuildWait()
            }
            tracking.setColumnShown(shown, on: runtime)
            if shown {
                _ = resumeSuspendedPlacement()
            }
        })
        // The thread opens at its end and stays there while its rows measure in.
        .onAppear {
            // A column taken out of the window and put back disappears without its body running
            // again: what `onDisappear` unbound is bound again here.
            bindReveal()
            tracking.navigationAction = cancelHistoryRequest
            tracking.layoutAction = { settleMeasurements(in: blocks) }
            tracking.setColumnShown(columnVisibility.isShown, on: runtime)
            if columnVisibility.isShown { _ = resumeSuspendedPlacement() }
            tracking.holdEnd(for: 1.5)
            if seenAutoStartedTurnToken == nil {
                seenAutoStartedTurnToken = runtime.autoStartedTurnToken
            }
        }
        .coordinateSpace(name: "timelineViewport")
        .scrollIndicators(.never)
        .scrollPosition($position)
        .defaultScrollAnchor(initialAnchor, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .defaultScrollAnchor(anchorsBottomOnGrowth ? .bottom : .top, for: .sizeChanges)
        // One value per frame, and only when it moved: `onGeometryChange` fires solely
        // on change, and the settle below runs once when the resize ends. The height is
        // quantized like `layoutWidth`: the body reads it (the short-thread filler, the
        // jump tolerance), so an unquantized write re-evaluated the whole timeline on
        // every frame of a resize drag, and a step of `resizeStep` is invisible there.
        .onGeometryChange(for: CGFloat.self, of: Self.visibleHeight) { height in
            let stepped = Self.steppedHeight(height)
            if stepped != viewportHeight { measuredViewportHeight = stepped }
        }
        .onChange(of: outlineIDs) {
            if !columnVisibility.isShown, measurements.width > 0, widthLayout.hasBeenShown { widthLayout.needsRemeasure = true }
        }
        .modifier(PaneGeometryModifier(visibility: columnVisibility, widthLayout: widthLayout))
        .modifier(MeasurementLayoutModifier(visibility: columnVisibility, liveResize: liveResize, runtime: runtime, widthLayout: widthLayout) { old, layout in
            invalidateMeasurements(in: blocks, width: layout.width)
            if layout.isShown, old.fontSizes != layout.fontSizes {
                tracking.armViewportRefresh("typeScale")
            }
        })
        // No animation inside the timeline while the window is being dragged; a spring
        // restarted every frame is what made rows lag behind the window and land somewhere else.
        .transaction { transaction in if isReshaping { transaction.animation = nil } }
        .modifier(ReshapeSettleReaction(visibility: columnVisibility, liveResize: liveResize, runtime: runtime) {
            settleAfterResize()
        })
        .onScrollPhaseChange { _, phase in
            // Inertia and animated navigation still move rows under the pointer. The
            // movement watch restores hit-testing 150ms after the last moving frame.
            tracking.notePhase(phase)
            if phase == .interacting || phase == .decelerating || phase == .animating {
                noteScrollMovement()
            }
            // What was put off for the scroll runs now that it is over: a repair the blank
            // watch asked for, a refresh the drift asked for.
            if phase == .idle {
                if tracking.repairSkippedWhileScrolling {
                    tracking.repairSkippedWhileScrolling = false
                    tracking.armBlankWatch("phaseIdle")
                }
                if tracking.refreshSkippedWhileScrolling {
                    tracking.refreshSkippedWhileScrolling = false
                    tracking.armViewportRefresh("phaseIdle")
                }
            }
        }
        .onScrollGeometryChange(for: ScrollMetrics.self, of: ScrollMetrics.init(geometry:)) { old, new in
            scrollChrome.update(travel: new.travel)
            tracking.noteGeometry(offset: new.offset, distanceFromBottom: new.distanceFromBottom, travel: new.travel)
            tracking.syncProbeBaseline()
            #if DEBUG
            tracking.traceGeometry(new.containerHeight)
            #endif
            // After every branch below has had its say on the pin.
            defer { updateJumpButton() }
            // The timeline's own nudge (`refreshViewport`) moves the offset a point and back:
            // never the reader scrolling, and never a reason to freeze the rows.
            let nudging = tracking.isNudging
            tracking.noteNudgeSeen()
            let syncShifting = tracking.isSyncShiftingHistory
            if syncShifting {
                tracking.isSyncShiftingHistory = false
                tracking.pendingSyncShift = 0
            }
            let restoring = tracking.isRestoringHistory || syncShifting
            let aboveViewportShift = tracking.consumeAboveViewportShift()
            let wheelInput = tracking.hasRecentWheelInput
            // Only scroll input or an active scroll phase freezes the rows; layout
            // following new text under a resting reader does not.
            if !nudging, !restoring, new.offset != old.offset,
               tracking.isUserScrolling || tracking.isCoasting || wheelInput {
                noteScrollMovement()
            }
            // An anchor's offset can lag behind a content-size change during layout or an
            // animation. That mismatch alone is not the reader scrolling: it used to
            // unpin a growing reply before the bottom anchor caught up. Require an actual
            // scroll phase or wheel input in this scroll view. Wheel ticks still count
            // when text grows in the same frame, and never borrow another pane's input.
            let compensatedOffsetChange = (new.offset - old.offset) - aboveViewportShift
            let delta = HistoryAnchorMath.readerDelta(
                offsetChange: compensatedOffsetChange,
                growth: new.contentHeight - old.contentHeight,
                anchorsBottom: anchorsBottomOnGrowth
            )
            let readerMoved = abs(delta) > 1
            if !nudging, !restoring, readerMoved,
               tracking.isUserScrolling || tracking.isCoasting || wheelInput {
                tracking.noteReaderMovement()
            }
            let scrolled = !restoring && (tracking.isUserScrolling
                || (!nudging && wheelInput && readerMoved
                    && new.containerHeight == old.containerHeight && !tracking.isCoasting))
            guard tracking.placementToken == nil else { return }
            if hidden > 0, new.containerHeight > 0 {
                if new.travel < new.containerHeight * 4 {
                    let target = max(0, hidden - TimelineWindow.page * 2)
                    warmMarkdown(for: blocks[target..<hidden])
                }
                if new.travel < new.containerHeight, !historyLoadPending,
                   new.offset < old.offset || tracking.isUserScrolling || tracking.isCoasting {
                    loadEarlier(in: blocks, source: "geometry")
                }
            }
            settleMeasurements(in: blocks)
            updateMountedWindow(in: blocks, offset: new.offset, height: new.containerHeight)
            let atRest = !tracking.isReaderInteracting && !tracking.isCoasting
            if atRest, !scrolled, !restoring {
                // The content changed shape under a resting reader and an anchor moved the
                // offset to follow: a turn folded, rows arrived or left, history landed
                // above. The lazy stack hears nothing of that and keeps the rows it had built
                // for where the viewport was. Growth the bottom anchor follows is the one
                // change that cannot carry the viewport off them, since the row that grew
                // is the row under it and the offset moves by exactly the growth; anything
                // else is drift, and drift adds up, since a fold under an animation moves
                // the viewport a little each frame. Past a fraction of the viewport, the
                // stack gets told where the viewport is now.
                let shrink = max(0, old.contentHeight - new.contentHeight)
                let drift = anchorsBottomOnGrowth
                    ? abs(compensatedOffsetChange - (new.contentHeight - old.contentHeight))
                    : abs(compensatedOffsetChange)
                if tracking.noteDrift(shrink + drift, tolerance: Self.jumpTolerance(viewportHeight)) {
                    tracking.armViewportRefresh("drift")
                }
                if shrink > 1 {
                    // Whatever the rows report, the layout gets checked a beat from now.
                    tracking.armBlankWatch("shrink")
                }
            } else if scrolled {
                // The reader's own scrolling tells the stack where the viewport is.
                tracking.resetDrift()
            }
            if new.distanceFromBottom < -1, atRest, new.contentHeight != old.contentHeight || new.containerHeight != old.containerHeight {
                // Only when the content or the container changed shape in this very frame: a
                // wheel bounce past the end moves only the offset and plays out on its own.
                // Past the end of the conversation, showing nothing: the content shrank under
                // the offset. A finished turn folds its whole transcript into one block, and
                // with the reader's place anchored at the top that left the viewport hanging
                // in empty space until they came back to the thread. Never a valid place to
                // be, whether or not the reader was following, so it snaps to the end.
                // Deferred, like every scroll out of this handler: a scrollPosition write
                // here is applied mid-update, and the applied scroll re-enters the handler
                // in the same display pass — an uncapped loop that keeps dirtying the
                // window until AppKit's display-cycle watchdog kills the app.
                scheduleBottomSnap()
            } else if scrolled {
                // Only the reader's own scrolling decides whether the timeline follows new text.
                // Guarded, so measuring the scroll position never touches anything a body reads.
                // `delta` excludes anchor growth, so text arriving under a top anchor never
                // reads as the reader leaving the end; any upward motion does, however slow.
                if tracking.isReaderInteracting, new.distanceFromBottom > 0.5, delta < -0.1 {
                    if tracking.isPinnedToBottom { tracking.isPinnedToBottom = false }
                    if !historyLoadPending, anchorsBottomOnGrowth { anchorsBottomOnGrowth = false }
                } else if new.distanceFromBottom < old.distanceFromBottom, new.distanceFromBottom <= 8 {
                    if !tracking.isPinnedToBottom { tracking.isPinnedToBottom = true }
                    if !historyLoadPending, !anchorsBottomOnGrowth { anchorsBottomOnGrowth = true }
                }
            } else if (tracking.isPinnedToBottom || old.distanceFromBottom <= 1), atRest, !restoring, abs(new.distanceFromBottom) > 1 {
                // Pinned, at rest, and not at the end: the content grew or reflowed to a new
                // width, the chat box took height, or the scroll view lost its place (rows
                // measured after it anchored, a thread opened mid-animation) and is showing
                // empty space past the conversation. The end is where the reader is; the
                // timeline snaps back to it, never slides, so a new row lands in place and
                // fades in on its own. (Mid-resize this waits for the settle below: the
                // anchor already holds the bottom edge each frame.) A stale pin flag is revived
                // only if the reader was within one point of the end last frame.
                guard !liveResize.isActive else { return }
                tracking.isPinnedToBottom = true
                anchorsBottomOnGrowth = true
                scheduleBottomSnap()
            }
        }
        .modifier(InitialFrameReaction(
            initialFrame: initialFrame,
            threadID: runtime.threadID,
            scrollState: scrollState,
            onExpand: {
                let held = coldStart.id
                coldStart.id = nil
                guard !blocks.isEmpty else { return }
                // Switched away before expanding: keep the first-frame slice and expand when the
                // column shows again, not while the next conversation opens.
                guard columnVisibility.isShown else {
                    if windowStartID == nil, let held, blocks.contains(where: { $0.id == held }) { windowStartID = held }
                    coldStart.expansionDeferred = true
                    return
                }
                expandAfterColdFrame(in: blocks, held: held)
            },
            openTask: {
                await Task.yield()
                guard !Task.isCancelled else { return }
                if tracking.placementToken != nil {
                    await warmMarkdown()
                    return
                }
                if !historyLoadPending {
                    cancelHistoryRequest()
                    if restorePresentation(in: blocks) {
                        await warmMarkdown()
                        return
                    }
                    if blocks.isEmpty || windowStartIndex(in: blocks) > max(0, blocks.count - TimelineWindow.initial) {
                        // Prebuilt columns and histories still loading expand a beat after first paint.
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        if !columnVisibility.isShown {
                            await tracking.waitForHiddenPrebuildIdle(visibility: columnVisibility)
                            guard !Task.isCancelled else { return }
                        }
                        guard !historyLoadPending else {
                            await warmMarkdown()
                            return
                        }
                        tracking.holdEnd(for: 1.0)
                        loadEarlier(in: blocks, to: TimelineWindow.initial, source: "open")
                        tracking.armBlankWatch("open")
                    }
                }
                await warmMarkdown()
                // The window opened whole, so every block could measure. Once the thread has
                // settled the stack narrows to the blocks around the viewport, rather than on
                // the reader's first scrolled frame.
                try? await Task.sleep(for: .seconds(1.6))
                guard !Task.isCancelled, !tracking.isUserScrolling else { return }
                updateMountedWindow(in: blocks, offset: tracking.offset, height: viewportHeight)
            }
        ))
        .modifier(ColumnShownReaction(visibility: columnVisibility, initial: false) { shown in
            guard shown, coldStart.expansionDeferred, !blocks.isEmpty else { return }
            coldStart.expansionDeferred = false
            expandAfterColdFrame(in: blocks, held: nil)
        })
        .onChange(of: tracking.measurementRequest) {
            settleMeasurements(in: blocks)
        }
        .onChange(of: stackGeneration) {
            tracking.requestMeasurementPass()
        }
        .onChange(of: tracking.checkRequest) {
            // A coast whose end phase was never delivered is cleared by the phase watch,
            // which asks for this check: the app hears that scroll end here (a no-op when
            // nothing changed).
            tracking.trace("check.run", "onChange")
            tracking.reportActivity(timeline: runtime.threadID)
            repairLayout()
        }
        .onChange(of: runtime.isRunning) { _, running in
            // Sending a message always brings the reader back to the conversation's end.
            guard running else {
                // The turn's end folds its steps into its answer, in the block the turn has
                // had all along. A reader at the end is put back on the end once that has
                // laid out, and the stack is told where the viewport is either way.
                if columnVisibility.isShown {
                    if tracking.isPinnedToBottom {
                        scheduleBottomSnap()
                    }
                    tracking.armViewportRefresh("turnEnd")
                    tracking.armBlankWatch("turnEnd")
                    Task { await warmMarkdown() }
                }
                return
            }
            if !tracking.isTrackpadHeld, !(tracking.isUserScrolling && !tracking.isCoasting) {
                // Whatever phase the last scroll was left in (a coast whose end never came)
                // is over: the turn's own scroll below must not be read as its continuation.
                tracking.notePhase(.idle)
            }
            let wasAtEnd = tracking.isPinnedToBottom
            // A turn nothing was sent for is not the reader's send: for a reader who scrolled
            // up it is a row arriving like any other, and the jump button tells them about it,
            // the way the `lastEntryID` branch below treats a new row. A send, and any turn
            // for a reader already at the end, still brings them down.
            let unattended = seenAutoStartedTurnToken.map { $0 != runtime.autoStartedTurnToken } ?? false
            seenAutoStartedTurnToken = runtime.autoStartedTurnToken
            if !tracking.isReaderInteracting, wasAtEnd || !unattended {
                tracking.noteUserNavigation()
                let far = tracking.distanceFromBottom > Self.farJump(viewportHeight)
                mountTail(in: blocks)
                tracking.isPinnedToBottom = true
                anchorsBottomOnGrowth = true
                if wasAtEnd || far {
                    // Already there: the message and the working line appear in place.
                    // From far up it lands at once too (see `farJump`).
                    withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
                } else {
                    tracking.animatedNavigation = true
                    withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(edge: .bottom) }
                }
            }
            tracking.armViewportRefresh("turnStart")
        }
        .onChange(of: runtime.outgoing.last?.id) { _, sent in
            // The message is on screen before its turn opens, so the reader is brought to it now.
            guard sent != nil, !tracking.isReaderInteracting else { return }
            tracking.noteUserNavigation()
            mountTail(in: blocks)
            tracking.isPinnedToBottom = true
            anchorsBottomOnGrowth = true
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: tracking.refreshRequest) {
            tracking.trace("refresh.run", "onChange")
            refreshViewport()
        }
        .onChange(of: runtime.questions.count) { old, new in
            // The badge leaving shrinks the content under a held offset without
            // touching the blocks, so nothing arms the viewport refresh the rows
            // below need: tell the stack where the viewport is now, while the rows
            // above still cover it and no blank watch would fire.
            guard old != 0, new == 0 else { return }
            tracking.armViewportRefresh("questionBadge")
        }
        .onChange(of: scrollState.jumpRequest) {
            tracking.noteUserNavigation()
            tracking.isPinnedToBottom = true
            anchorsBottomOnGrowth = true
            // From far up the end lands at once: the glide would cross blocks the stack
            // holds only as spacers.
            let far = tracking.distanceFromBottom > Self.farJump(viewportHeight)
            mountTail(in: blocks)
            let generation = tracking.navigationGeneration
            DispatchQueue.main.async {
                guard generation == tracking.navigationGeneration else { return }
                if far {
                    withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
                    return
                }
                tracking.animatedNavigation = true
                withAnimation(.smooth(duration: 0.35)) { position.scrollTo(edge: .bottom) }
            }
        }
        .onChange(of: scrollState.areaGrowthRequest) {
            // The composer area took height from the viewport's bottom edge: a reader at the
            // end keeps the end, snapped unanimated as the area grows, and a reader who
            // scrolled up to read is left exactly where they are. Mid-resize this waits for
            // the settle, like the geometry branch above.
            guard !liveResize.isActive, tracking.placementToken == nil, !tracking.isReaderInteracting else { return }
            guard tracking.isPinnedToBottom || tracking.distanceFromBottom <= 1 else { return }
            tracking.isPinnedToBottom = true
            anchorsBottomOnGrowth = true
            guard abs(tracking.distanceFromBottom) > 1 else { return }
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: lastEntryID) {
            // A message, tool row or turn landing at the end of the conversation brings
            // a reader who was at the end down to it, whatever the stack made of the
            // growth; a reader who scrolled up to read is left there, the jump button
            // says something arrived. A question badge is the one row that fetches
            // anyone: it waits on the reader. History loading itself above the viewport
            // must not yank the reader down, and an active drag is never fought: the
            // next entry, or the geometry branch, catches up once it lets go. Growth
            // inside an existing row stays with the pinned machinery above; this is for
            // new rows only. A reader whose pin flag went stale while they sat at the end
            // is followed by the distance they hold as well.
            guard tracking.placementToken == nil, !historyLoadPending, !tracking.isReaderInteracting else { return }
            let isQuestion = lastEntryID?.hasPrefix("question-") == true
            guard tracking.isPinnedToBottom || tracking.distanceFromBottom <= 1 || isQuestion else { return }
            // A reader following a long run lets the oldest rows go, above the viewport, so
            // the eager stack stays bounded; they come back as history on the way up.
            if visible.count > TimelineWindow.eagerLimit {
                windowStartID = blocks[blocks.count - TimelineWindow.initial].id
            }
            mountTail(in: blocks)
            tracking.isPinnedToBottom = true
            anchorsBottomOnGrowth = true
            if scrollState.showsJumpButton { scrollState.showsJumpButton = false }
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: runtime.threadID) { oldID, _ in
            capturePresentation(threadID: oldID)
            tracking.placementTask?.cancel()
            tracking.placementTask = nil
            tracking.placementToken = nil
            tracking.activePlacement = nil
            tracking.suspendedPlacement = nil
            // A new thread starts with a fresh window on its newest messages, and no
            // block from the old one is on screen any more.
            windowStartID = nil
            mountedWindow = nil
            measurements = TimelineMeasurements()
            anchorsBottomOnGrowth = true
            cancelHistoryRequest()
            remeasurePending = false
            tracking.rebuildingStackGeneration = nil
            tracking.pendingAboveViewportShift = 0
            tracking.navigationGeneration += 1
            tracking.clearVisible()
        }
    }

    private func capturePresentation(threadID: UUID) {
        let entry = TimelinePresentationStore.entry(for: threadID)
        let ids = measurements.blockIDs
        entry.pinned = tracking.isPinnedToBottom
        entry.windowStartID = windowStartID
        let start = windowStartID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let mounted = mountedWindow?.range(ids: ids, start: start).map { Array(ids[$0]) } ?? ids
        entry.mountedIDs = mounted
        entry.frames = measurements.frames
        entry.width = measurements.width
        entry.fontSizes = [TypeScale.shared.ui, TypeScale.shared.content, TypeScale.shared.code]
        // Only a block the stack holds has a frame where it is now: a spacer's blocks keep
        // the frames they last laid out at.
        if let id = mounted.first(where: { measurements.viewportFrame($0, offset: tracking.offset).map { $0.maxY > 0 && $0.minY < viewportHeight } ?? false }),
           let frame = measurements.viewportFrame(id, offset: tracking.offset) {
            entry.anchorID = id
            entry.anchorOffset = frame.minY
        }
    }

    private func restorePresentation(in blocks: [DisplayBlock]) -> Bool {
        let entry = TimelinePresentationStore.entry(for: runtime.threadID)
        guard !entry.pinned, let id = entry.anchorID,
              let index = blocks.firstIndex(where: { $0.id == id }) else { return false }
        if measurements.width == entry.width, entry.fontSizes == [TypeScale.shared.ui, TypeScale.shared.content, TypeScale.shared.code] { measurements.restoreFrames(entry.frames) }
        let savedIDs = Set(entry.mountedIDs)
        let indices = blocks.indices.filter { savedIDs.contains(blocks[$0].id) }
        let lower = min(index, indices.first ?? index)
        let upper = max(index, indices.last ?? index) + 1
        let savedStart = entry.windowStartID.flatMap { saved in blocks.firstIndex { $0.id == saved } } ?? index
        let start = min(savedStart, lower)
        windowStartID = blocks[start].id
        mountedWindow = MountedWindow(lower..<upper, in: blocks)
        keepAnchor(id, offset: entry.anchorOffset, scrollFirst: true)
        return true
    }

    private func anchorDisclosure(_ id: String, followRunning: Bool) {
        if followRunning, tracking.isPinnedToBottom {
            revealBox.follow()
            return
        }
        guard let frame = measurements.viewportFrame(id, offset: tracking.offset) else { return }
        keepAnchor(id, offset: frame.minY, scrollFirst: false)
    }

    private func keepAnchor(_ id: String, offset: CGFloat, scrollFirst: Bool, corrections: Int = 24) {
        tracking.placementTask?.cancel()
        tracking.placementTask = nil
        tracking.placementToken = nil
        tracking.activePlacement = nil
        tracking.suspendedPlacement = nil
        let generation = tracking.navigationGeneration
        let threadID = runtime.threadID
        let pending = TimelineScrollTracking.PendingPlacement(
            id: id,
            offset: offset,
            scrollFirst: scrollFirst,
            generation: generation,
            threadID: threadID
        )
        tracking.isPinnedToBottom = false
        anchorsBottomOnGrowth = false
        guard columnVisibility.isShown else {
            tracking.suspendedPlacement = pending
            return
        }
        let token = UUID()
        tracking.placementToken = token
        tracking.activePlacement = pending
        tracking.placementTask = Task { @MainActor in
            defer {
                if tracking.placementToken == token {
                    tracking.placementToken = nil
                    tracking.placementTask = nil
                    tracking.activePlacement = nil
                    if generation == tracking.navigationGeneration, threadID == runtime.threadID {
                        tracking.layoutAction()
                    }
                }
            }
            await Task.yield()
            guard !Task.isCancelled, generation == tracking.navigationGeneration else { return }
            if scrollFirst {
                withTransaction(Self.unanimated) { position.scrollTo(id: id, anchor: .top) }
                if tracking.placementToken == token {
                    tracking.activePlacement?.scrollFirst = false
                }
            }
            // Disclosures hold through their animation; a measured history page corrects once.
            for _ in 0..<corrections {
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, generation == tracking.navigationGeneration,
                      threadID == runtime.threadID, measurements.blockIDs.contains(id) else { return }
                guard let frame = measurements.viewportFrame(id, offset: tracking.offset),
                      let scroll = tracking.probe?.enclosingScrollView else { continue }
                let delta = frame.minY - offset
                if abs(delta) > 0.5 {
                    let clip = scroll.contentView
                    let target = NSRect(origin: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + delta), size: clip.bounds.size)
                    clip.scroll(to: clip.constrainBoundsRect(target).origin)
                    scroll.reflectScrolledClipView(clip)
                }
            }
            updateJumpButton()
        }
    }

    @discardableResult
    private func resumeSuspendedPlacement() -> Bool {
        guard columnVisibility.isShown, let pending = tracking.suspendedPlacement else { return false }
        tracking.suspendedPlacement = nil
        guard pending.generation == tracking.navigationGeneration,
              pending.threadID == runtime.threadID,
              !tracking.isPinnedToBottom,
              measurements.blockIDs.contains(pending.id) else { return false }
        keepAnchor(pending.id, offset: pending.offset, scrollFirst: pending.scrollFirst)
        return true
    }

    /// The jump button is for a reader who left the end: unpinned and a real distance up.
    /// It used to follow a one-point marker at the end of the content coming on and off
    /// screen, and a pinned reader's end leaves the screen for a frame whenever a streaming
    /// row grows ahead of the snap that follows it; the marker's "back on screen" landing
    /// before its deferred "gone" write was dropped, and the button stayed up over a
    /// timeline sitting at its end. It is worked out from the pin and the distance instead,
    /// read again when the write lands, and only written when it changes.
    private func updateJumpButton() {
        let tracking = tracking
        let resolve: @MainActor () -> Bool = { !tracking.isPinnedToBottom && tracking.distanceFromBottom >= 48 }
        guard resolve() != scrollState.showsJumpButton else { return }
        scrollState.settleJumpButton(resolve)
    }

    /// Keeps the stack to the blocks around the viewport, the way a virtualized list does:
    /// blocks within `mountMargin` of what is on screen are built, blocks past `keepMargin`
    /// go back to being part of a spacer of their measured height, and everything between
    /// stays as it is, so a reader moving back and forth over a stretch rebuilds nothing.
    /// The stack holds a screenful or two of blocks however long the chat, so a scrolled
    /// frame walks, hit-tests and composites those and not the whole window (an eager stack
    /// of every loaded turn was most of the cost of a scrolled frame on a long chat).
    ///
    /// Runs on every scrolled frame, so it writes view state only when the range moves: a
    /// block crossing a margin, not a pixel of scroll. Positions come from cached prefix sums
    /// of the measured heights, anchored on the first block the stack holds, whose frame is
    /// live: a block behind a spacer keeps the frame it last laid out at, and loading history
    /// above makes that stale. Unknown rows use bounded estimates and measure when they come near.
    private func updateMountedWindow(in blocks: [DisplayBlock], offset: CGFloat, height: CGFloat, narrowAfterMeasurement: Bool = false) {
        guard height > 0, !blocks.isEmpty, !remeasurePending else { return }
        let start = windowStartIndex(in: blocks)
        guard start < blocks.count else { return }
        let current = mountedWindow?.range(in: blocks, start: start) ?? start..<blocks.count
        guard current.lowerBound < blocks.count,
              let anchorFrame = measurements.frames[blocks[current.lowerBound].id] else { return }
        let spacing = TimelineMetrics.rowSpacing
        let sums = measurements.prefix(blocks)
        let base = anchorFrame.minY - (sums[current.lowerBound] - sums[start])
        let top = offset - Chrome.contentTopInset
        let bottom = top + height
        let mountMargin = Self.mountMargin(height)
        let keepMargin = mountMargin * 2.5
        let rowTop = { (index: Int) -> CGFloat in base + sums[index] - sums[start] }
        let rowEnd = { (index: Int) -> CGFloat in base + sums[index + 1] - sums[start] - spacing }
        let wantEnd = firstIndex(in: start..<blocks.count, where: { rowTop($0) > bottom + mountMargin }) ?? blocks.count
        let keepEnd = firstIndex(in: start..<blocks.count, where: { rowTop($0) > bottom + keepMargin }) ?? blocks.count
        let want: (lower: Int?, upper: Int) = (
            firstIndex(in: start..<blocks.count, where: { rowEnd($0) >= top - mountMargin }),
            max(start, wantEnd - 1)
        )
        let keep: (lower: Int?, upper: Int) = (
            firstIndex(in: start..<blocks.count, where: { rowEnd($0) >= top - keepMargin }),
            max(start, keepEnd - 1)
        )
        // The viewport is past every block (a short thread, a bounce): nothing to place by.
        guard let wantLower = want.lower else { return }
        var lower = min(wantLower, max(current.lowerBound, keep.lower ?? wantLower))
        var upper = max(want.upper + 1, min(current.upperBound, keep.upper + 1))
        // A reader at the end follows it: whatever lands there is built as it arrives.
        if tracking.isPinnedToBottom { upper = blocks.count }
        // Nothing leaves while the layout is still settling (a thread opening, history
        // landing above, a placement holding a row in place): only exact spacers keep the
        // content where it is, and those need heights that have stopped moving.
        if historyLoadPending || (tracking.isArriving && !narrowAfterMeasurement) || tracking.placementToken != nil {
            lower = min(lower, current.lowerBound)
            upper = max(upper, current.upperBound)
        }
        let proposed = lower..<min(blocks.count, max(lower + 1, upper))
        guard proposed != current else { return }
        let window: MountedWindow? = proposed.lowerBound <= start && proposed.upperBound >= blocks.count
            ? nil : MountedWindow(proposed, in: blocks)
        guard window != mountedWindow else { return }
        withTransaction(Self.unanimated) { mountedWindow = window }
    }

    private func firstIndex<Bound: BinaryInteger>(in range: Range<Bound>, where predicate: (Bound) -> Bool) -> Bound? {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(middle) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower == range.upperBound ? nil : lower
    }

    /// How far beyond the viewport blocks are built ahead of the reader, so a block is
    /// laid out a good way before it scrolls into view rather than on the frame it does.
    private static func mountMargin(_ viewportHeight: CGFloat) -> CGFloat {
        max(600, viewportHeight)
    }

    /// The content just moved under the pointer. Freezes hover and hit-testing on the
    /// rows if they are not already, and (re)arms the watch that lifts the freeze once
    /// no frame has moved for 150ms. The flag, the timestamp and the watch all live on
    /// the tracking object, so noting a frame's movement writes no view state.
    private func noteScrollMovement() {
        tracking.lastMovementAt = CACurrentMediaTime()
        guard !tracking.isReaderScrolling else { return }
        tracking.isReaderScrolling = true
        #if DEBUG
        tracking.noteTraceReaderScrolling(true)
        #endif
        tracking.reportActivity(timeline: runtime.threadID)
        tracking.settleWatch?.cancel()
        let tracking = tracking
        let timeline = runtime.threadID
        tracking.settleWatch = Task { @MainActor in
            while !Task.isCancelled {
                let remaining = 0.15 - (CACurrentMediaTime() - tracking.lastMovementAt)
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                    continue
                }
                if tracking.isReaderScrolling {
                    tracking.isReaderScrolling = false
                    #if DEBUG
                    tracking.noteTraceReaderScrolling(false)
                    #endif
                }
                tracking.settleWatch = nil
                tracking.reportActivity(timeline: timeline)
                if tracking.repairSkippedWhileScrolling {
                    tracking.repairSkippedWhileScrolling = false
                    tracking.armBlankWatch("settleWatch")
                }
                if tracking.refreshSkippedWhileScrolling {
                    tracking.refreshSkippedWhileScrolling = false
                    tracking.armViewportRefresh("settleWatch")
                }
                return
            }
        }
    }

    /// Puts the viewport back on the conversation when a layout pass has left it showing
    /// nothing. The lazy stack lays out rows for the viewport it was last told about, and
    /// nothing tells it when an anchor moves the offset under it: a finished turn folding
    /// its transcript into one block, the working line coming and going, rows reflowing to
    /// a new width. Left alone (the app in the back, another thread open) the conversation
    /// changes shape many times over, and the reader comes back to an empty pane that only
    /// their own scrolling fills in. This runs on request only: when no row has been on
    /// screen for a beat, when a scroll phase that never settled is cleared, and when the
    /// app or its window comes back to the front.
    ///
    /// Past the end, or pinned to the end and away from it, the timeline snaps to the end,
    /// as it does on any measured frame. On the conversation but showing nothing, the stack
    /// is told where the viewport is (`refreshViewport`). Still nothing a beat later, the
    /// stack is rebuilt and told again; still nothing, the timeline goes to the end and
    /// stays pinned there. Rows coming back on screen end the sequence wherever it is, and
    /// a fourth blank in a row is left alone.
    private func repairLayout() {
        guard columnVisibility.isShown else { return }
        guard tracking.placementToken == nil else {
            tracking.trace("repair", "placement")
            return
        }
        guard viewportHeight > 0 else {
            tracking.trace("repair", "noViewport")
            return
        }
        // A held mouse button counts as scrolling: a selection being dragged is on rows that
        // are on screen, and a snap or a rebuilt stack under it would end the drag.
        guard !tracking.isUserScrolling, !tracking.isCoasting, !tracking.isReaderScrolling, !tracking.isMouseHeld else {
            tracking.repairSkippedWhileScrolling = true
            tracking.trace("repair", "scrolling")
            return
        }
        if resumeSuspendedPlacement() {
            tracking.trace("repair", "placement.resume")
            return
        }
        let distance = tracking.distanceFromBottom
        if distance < -1 || (tracking.isPinnedToBottom && abs(distance) > 1) {
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
            // Rows on screen: the snap was all there was to do.
            guard tracking.showsNothing, tracking.blankRepairs < 3 else {
                tracking.trace("repair", "snap")
                return
            }
            tracking.trace("repair", "snap.refresh")
            tracking.armViewportRefresh("repair.snap")
        } else if tracking.showsNothing {
            switch tracking.blankRepairs {
            case 0:
                tracking.trace("repair", "blank.refresh")
                tracking.layoutAction()
                refreshViewport()
            case 1:
                tracking.trace("repair", "blank.rebuild")
                bumpStackGeneration()
                tracking.armViewportRefresh("repair.rebuild")
            case 2:
                tracking.trace("repair", "blank.pin")
                tracking.isPinnedToBottom = true
                anchorsBottomOnGrowth = true
                withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
                tracking.armViewportRefresh("repair.pin")
            default:
                tracking.trace("repair", "blank.stop")
                return
            }
        } else {
            tracking.trace("repair", "showing")
            return
        }
        // Blank, and something was just done about it: checked again a beat from now.
        tracking.blankRepairs += 1
        tracking.armBlankWatch("repair")
    }

    /// A row is opening and pushing content below the fold, inside the tap's animation.
    /// With the end of the conversation on screen, the end is held through the growth
    /// (the bottom anchor follows the rows as they open) and the offset is sent to it in
    /// the same transaction, so the timeline glides down with the opening and lands on
    /// the new end, never short of it and never in a snap. A reader higher up is left
    /// where they are. A row the reader taps to open is revealed when the end is on
    /// screen, when the reader is pinned to it, or when it sits less than one viewport
    /// below, so a tap never opens steps off screen.
    private func revealEnd() {
        guard !scrollState.showsJumpButton || tracking.isPinnedToBottom || tracking.distanceFromBottom < viewportHeight else { return }
        followEnd()
    }

    /// The working line opening, which sits at the conversation's end by construction:
    /// the reader asked to watch the stream, so the end is revealed and held even when
    /// away from it — `revealEnd`'s jump-button guard would swallow exactly this call,
    /// leaving the expanded thinking fixed while the reasoning streams past.
    private func followEnd() {
        guard tracking.placementToken == nil else { return }
        tracking.isPinnedToBottom = true
        anchorsBottomOnGrowth = true
        tracking.animatedNavigation = true
        position.scrollTo(edge: .bottom)
        // The glide is a scroll like any other: the shimmers and the card's staves rest,
        // and streamed rows are flushed at the scrolling pace, so its frames are its own.
        noteScrollMovement()
    }

    /// Drift smaller than this leaves the viewport over rows the lazy stack already built:
    /// the working line coming or going, a group collapsing. More can carry it off them.
    private static func jumpTolerance(_ viewportHeight: CGFloat) -> CGFloat {
        max(48, viewportHeight / 4)
    }

    /// One settle when the window stops resizing: bottom-anchored if the reader was at the
    /// end, otherwise the top anchor already held the top-most row each frame. Unanimated,
    /// so no glide restarts per frame mid-drag; the stack is told where the viewport is.
    private func settleAfterResize() {
        guard columnVisibility.isShown else { return }
        guard !tracking.isUserScrolling, !tracking.isCoasting, !tracking.isReaderScrolling else {
            tracking.armViewportRefresh("resizeScrolling")
            return
        }
        if tracking.isPinnedToBottom {
            withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
        } else {
            tracking.armViewportRefresh("resizeRest")
        }
        tracking.armBlankWatch("resize")
    }

    /// Eager rows do not need a scroll to discover the viewport. Recreate missing rows
    /// without moving content that is already visible under the reader.
    private func refreshViewport() {
        guard columnVisibility.isShown else { return }
        #if DEBUG
        // Keep the old workaround available only in an isolated stress comparison.
        if CaptureRun.isEnabled, CommandLine.arguments.contains("--timeline-stress"),
           ProcessInfo.processInfo.environment["TIVANO_TIMELINE_LEGACY_NUDGE"] == "1" {
            refreshViewportUsingLegacyNudge()
            return
        }
        #endif
        guard tracking.placementToken == nil, viewportHeight > 0 else { return }
        guard !tracking.isUserScrolling, !tracking.isCoasting, !tracking.isReaderScrolling, !tracking.isMouseHeld else {
            tracking.refreshSkippedWhileScrolling = true
            return
        }
        let unseenEnd = tracking.isPinnedToBottom && tracking.distanceFromBottom <= 1
            && tracking.endUnseen && !tracking.isArriving
        guard tracking.showsNothing || unseenEnd else {
            tracking.trace("refresh.branch", "showing")
            return
        }
        guard tracking.blankRepairs < 3 else {
            tracking.trace("refresh.branch", "repairLimit")
            return
        }
        tracking.trace("refresh.branch", "remake")
        bumpStackGeneration()
    }

    #if DEBUG
    /// The former lazy-stack workaround moved one point and back to force placement.
    private func refreshViewportUsingLegacyNudge() {
        guard tracking.placementToken == nil else {
            tracking.trace("refresh.branch", "placement")
            return
        }
        guard viewportHeight > 0, !tracking.isNudging else {
            tracking.trace("refresh.branch", viewportHeight > 0 ? "nudging" : "noViewport")
            return
        }
        guard !tracking.isUserScrolling, !tracking.isCoasting, !tracking.isReaderScrolling else {
            tracking.refreshSkippedWhileScrolling = true
            tracking.trace("refresh.branch", "scrolling")
            return
        }
        let pinned = tracking.isPinnedToBottom && tracking.distanceFromBottom <= 1
        let generation = tracking.navigationGeneration
        if tracking.beginNudge() {
            tracking.trace("refresh.branch", "nudge")
            tracking.restoreNudge {
                guard generation == tracking.navigationGeneration else { return }
                if pinned {
                    withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
                }
            }
        } else if pinned, tracking.travel > 1 {
            // No scroll view to move (not in a window yet): the offset itself, a point up,
            // and the end again once the stack has built for it.
            let y = tracking.offset
            #if DEBUG
            tracking.traceNudge("nudge.offset", "offset", beforeY: y, afterY: y - 1, originY: y)
            #endif
            tracking.trace("refresh.branch", "offset")
            withTransaction(Self.unanimated) { position.scrollTo(y: y - 1) }
            let generation = tracking.navigationGeneration
            DispatchQueue.main.async {
                guard generation == tracking.navigationGeneration else { return }
                withTransaction(Self.unanimated) { position.scrollTo(edge: .bottom) }
            }
        } else if pinned, tracking.endUnseen, !tracking.isArriving {
            // Nothing to scroll (the conversation is shorter than the pane) and the last
            // block has not shown itself: no point can move, so the stack is remade, the
            // one repair that reaches it.
            tracking.trace("refresh.branch", "remake")
            bumpStackGeneration()
        } else {
            tracking.trace("refresh.branch", "none")
        }
    }

    #endif

    private nonisolated static func visibleHeight(_ proxy: GeometryProxy) -> CGFloat {
        max(0, proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom)
    }
}

extension ThreadTimeline {
    private struct MinimapSlideAnimation: ViewModifier {
        @Environment(AppModel.self) private var model
        let visibility: ChatColumnVisibility
        let liveResize: WindowLiveResize
        let runtime: ThreadRuntime
        let showsMinimap: Bool

        private var isReshaping: Bool {
            ThreadTimeline.isReshaping(visibility: visibility, liveResize: liveResize, sidebar: model.sidebar, runtime: runtime)
        }

        func body(content: Content) -> some View {
            content.animation(isReshaping ? nil : Chrome.panelSlide, value: showsMinimap)
        }
    }

    private struct TimelineWidthFrameModifier: ViewModifier {
        @Environment(AppModel.self) private var model
        @Environment(\.chatColumnInitialTimelineWidth) private var initialTimelineWidth
        let visibility: ChatColumnVisibility
        let liveResize: WindowLiveResize
        let runtime: ThreadRuntime
        let widthLayout: WidthLayout

        func body(content: Content) -> some View {
            let isReshaping = ThreadTimeline.isReshaping(visibility: visibility, liveResize: liveResize, sidebar: model.sidebar, runtime: runtime)
            let width = isReshaping || !visibility.isShown
                ? ThreadTimeline.layoutWidth(
                    visibility: visibility,
                    paneGeometry: widthLayout.paneGeometry,
                    isReshaping: isReshaping,
                    liveResizeActive: liveResize.isActive,
                    sidebar: model.sidebar,
                    widthLayout: widthLayout,
                    initialTimelineWidth: initialTimelineWidth
                )
                : nil
            content.frame(width: width, alignment: .leading)
        }
    }

    private struct MinimapReserveContainer<Content: View>: View {
        @Environment(\.reserveSlideLeading) private var reserveSlideLeading
        @Environment(\.reserveSlideOffset) private var reserveSlideOffset
        let visibility: ChatColumnVisibility
        let liveResize: WindowLiveResize
        let runtime: ThreadRuntime
        let showsMinimap: Bool
        @ViewBuilder let content: () -> Content

        var body: some View {
            ZStack {
                content()
            }
            // The rail fades with the slide of the panel that takes its edge. Held mid-resize:
            // a fresh slide every frame lagged the whole chat behind the window.
            .modifier(MinimapSlideAnimation(visibility: visibility, liveResize: liveResize, runtime: runtime, showsMinimap: showsMinimap))
            // The rail belongs to the column's leading edge, not to the conversation that
            // re-centres beside a docked panel: the padding the slide adds is cancelled
            // without animation, the way the slide itself adds it, and the glide that
            // carries the rows is cancelled in step with them.
            .offset(x: -reserveSlideLeading)
            .animation(nil, value: reserveSlideLeading)
            .offset(x: -reserveSlideOffset)
            // Half the sidebar's slide reaches the rail with the rows; the edge moves by all of it.
            .modifier(ChatColumnGlideOffset())
        }
    }

    private struct InitialFrameReaction: ViewModifier {
        let initialFrame: ChatColumnInitialFrame
        let threadID: UUID
        let scrollState: TimelineScrollState
        let onExpand: () -> Void
        let openTask: @MainActor () async -> Void

        func body(content: Content) -> some View {
            let isInitial = initialFrame.isActive
            content
                .onChange(of: isInitial) { old, new in
                    guard old, !new else { return }
                    onExpand()
                }
                .task(id: OpenTaskID(threadID: threadID, scrollState: ObjectIdentifier(scrollState), initialFrame: isInitial)) {
                    // Stay inert during the first-frame slice so rapid thread/head switches never spin up warmups or history loads.
                    guard !isInitial else { return }
                    await openTask()
                }
        }
    }

    private struct ColumnShownReaction: ViewModifier {
        let visibility: ChatColumnVisibility
        let initial: Bool
        let action: (Bool) -> Void

        func body(content: Content) -> some View {
            content.onChange(of: visibility.isShown, initial: initial) { _, shown in
                action(shown)
            }
        }
    }

    private struct PaneGeometryModifier: ViewModifier {
        @Environment(AppModel.self) private var model
        let visibility: ChatColumnVisibility
        let widthLayout: WidthLayout

        func body(content: Content) -> some View {
            let isShown = visibility.isShown
            let isSliding = isShown && model.sidebar.isSliding
            content
                .onGeometryChange(for: PaneGeometry.self, of: { [isShown] geometry in
                    PaneGeometry(width: geometry.size.width, isShown: isShown)
                }) {
                    if model.sidebar.isSliding, $0.isShown, widthLayout.paneGeometry.isShown, widthLayout.paneGeometry.width > 0 {
                        widthLayout.slidingPane = $0
                        return
                    }
                    widthLayout.slidingPane = nil
                    widthLayout.paneGeometry = $0
                }
                .onChange(of: isSliding) { _, sliding in
                    guard !sliding, let pane = widthLayout.slidingPane else { return }
                    widthLayout.slidingPane = nil
                    widthLayout.paneGeometry = PaneGeometry(width: pane.width, isShown: visibility.isShown)
                }
                .onChange(of: isShown) { _, shown in
                    if !shown {
                        if widthLayout.paneGeometry.isShown {
                            widthLayout.paneGeometry.isShown = false
                        }
                    } else if !widthLayout.paneGeometry.isShown && widthLayout.paneGeometry.width > 0 {
                        Task { @MainActor in
                            guard visibility.isShown, !widthLayout.paneGeometry.isShown, widthLayout.paneGeometry.width > 0 else { return }
                            widthLayout.paneGeometry.isShown = true
                        }
                    }
                }
        }
    }

    private struct MeasurementLayoutModifier: ViewModifier {
        @Environment(AppModel.self) private var model
        @Environment(\.chatColumnInitialTimelineWidth) private var initialTimelineWidth
        let visibility: ChatColumnVisibility
        let liveResize: WindowLiveResize
        let runtime: ThreadRuntime
        let widthLayout: WidthLayout
        let onChange: (MeasurementLayout, MeasurementLayout) -> Void

        func body(content: Content) -> some View {
            let isReshaping = ThreadTimeline.isReshaping(visibility: visibility, liveResize: liveResize, sidebar: model.sidebar, runtime: runtime)
            let paneGeometry = widthLayout.paneGeometry
            let width = ThreadTimeline.layoutWidth(
                visibility: visibility,
                paneGeometry: paneGeometry,
                isReshaping: isReshaping,
                liveResizeActive: liveResize.isActive,
                sidebar: model.sidebar,
                widthLayout: widthLayout,
                initialTimelineWidth: initialTimelineWidth
            ) ?? min(860, paneGeometry.width > 0 ? paneGeometry.width : initialTimelineWidth)
            let layout = MeasurementLayout(
                width: width,
                fontSizes: [TypeScale.shared.ui, TypeScale.shared.content, TypeScale.shared.code],
                isShown: visibility.isShown && paneGeometry.isShown
            )
            content.onChange(of: layout, initial: true) { old, new in
                onChange(old, new)
            }
        }
    }

    private struct ReshapeSettleReaction: ViewModifier {
        @Environment(AppModel.self) private var model
        let visibility: ChatColumnVisibility
        let liveResize: WindowLiveResize
        let runtime: ThreadRuntime
        let onSettle: () -> Void

        private var isReshaping: Bool {
            ThreadTimeline.isReshaping(visibility: visibility, liveResize: liveResize, sidebar: model.sidebar, runtime: runtime)
        }

        func body(content: Content) -> some View {
            content.onChange(of: isReshaping) { _, active in
                guard visibility.isShown, !active else { return }
                onSettle()
            }
        }
    }
}

/// Which stack mount last said a block was on screen. A disappear from an older mount
/// does not remove the mount that has since registered the same block.
private struct VisibleMounts {
    private var newestMount: Int?
    private var owner: [String: Int] = [:]
    private(set) var ids: Set<String> = []

    enum Update {
        /// The block was not on screen and this mount put it there.
        case shown
        /// The block was already on screen and a newer mount took the registration.
        case claimed
        /// This mount's own registration left the screen.
        case hidden
        /// A repeat from the same mount, or a disappear from a mount that no longer owns the block.
        case ignored
    }

    mutating func note(_ id: String, visible: Bool, owner mount: Int) -> Update {
        if let newestMount, mount < newestMount { return .ignored }
        if newestMount != mount {
            newestMount = mount
            owner.removeAll(keepingCapacity: true)
            ids.removeAll(keepingCapacity: true)
        }
        if visible {
            let previous = owner[id]
            owner[id] = mount
            if ids.insert(id).inserted { return .shown }
            return previous == mount ? .ignored : .claimed
        }
        guard owner[id] == mount else { return .ignored }
        owner[id] = nil
        return ids.remove(id) != nil ? .hidden : .ignored
    }

    mutating func removeAll() {
        owner.removeAll()
        ids.removeAll()
    }
}

/// Scroll-driven facts about the timeline, kept out of view state so reporting them never
/// re-renders the conversation. Every write is guarded against no-ops: an observable write
/// notifies its readers whether or not the value moved. It also keeps watch over the
/// layout: which rows are on screen, whether a scroll phase has really ended, and when the
/// timeline should check that it is showing anything at all.
@MainActor
@Observable
final class TimelineScrollTracking: ScrollActivityReporter {
    /// Whether new text keeps the timeline at the conversation's end. No view body reads
    /// it, only the scroll closures, so a pin flip must never be able to re-render the
    /// timeline.
    struct PendingPlacement {
        let id: String
        let offset: CGFloat
        var scrollFirst: Bool
        let generation: Int
        let threadID: UUID
    }

    @ObservationIgnored var isPinnedToBottom = true
    @ObservationIgnored var navigationGeneration = 0
    @ObservationIgnored var placementToken: UUID?
    @ObservationIgnored var placementTask: Task<Void, Never>?
    @ObservationIgnored var activePlacement: PendingPlacement?
    @ObservationIgnored var suspendedPlacement: PendingPlacement?
    @ObservationIgnored var animatedNavigation = false
    @ObservationIgnored var navigationAction: () -> Void = {}
    @ObservationIgnored var layoutAction: () -> Void = {}
    @ObservationIgnored var historyLoadPending = false
    @ObservationIgnored var historyReaderDelta: CGFloat = 0
    @ObservationIgnored var historySyncShift: CGFloat = 0
    @ObservationIgnored var pendingSyncShift: CGFloat = 0
    /// The clip's current origin, ahead of the geometry callback that reports it.
    var liveOffset: CGFloat {
        probe?.enclosingScrollView?.contentView.bounds.minY ?? offset + pendingSyncShift
    }
    @ObservationIgnored var isSyncShiftingHistory = false
    @ObservationIgnored var isRestoringHistory = false
    @ObservationIgnored var pendingAboveViewportShift: CGFloat = 0
    @ObservationIgnored var rebuildingStackGeneration: Int?

    func syncProbeBaseline() {
        (probe as? ScrollViewProbe.ProbeView)?.syncDocumentBaseline()
    }

    func consumeAboveViewportShift() -> CGFloat {
        let shift = pendingAboveViewportShift
        pendingAboveViewportShift = 0
        return shift
    }

    func noteAboveViewportCompensation(afterY: CGFloat, movedY: CGFloat, alreadyReported: Bool) {
        if afterY != offset {
            offset = afterY
        }
        if !alreadyReported {
            pendingAboveViewportShift += movedY
        }
        resetDrift()
    }

    /// Synchronously shifts the clip view by `delta` when a row entirely above the
    /// viewport changes height, keeping visible content fixed without cancelling gestures.
    @discardableResult
    func compensateAboveViewport(delta: CGFloat, rowID: String) -> CGFloat {
        guard delta.isFinite, abs(delta) > 0.5 else { return 0 }
        guard let probeView = probe as? ScrollViewProbe.ProbeView else {
            #if DEBUG
            if TimelineTrace.isEnabled {
                traceAboveViewportCompensation(
                    source: "rowGeometry",
                    rowID: rowID,
                    delta: delta,
                    beforeY: nil,
                    afterY: nil,
                    movedY: 0,
                    skipped: true,
                    reason: "noProbe"
                )
            }
            #endif
            return 0
        }
        return probeView.compensateAboveViewport(delta: delta, rowID: rowID)
    }
    @ObservationIgnored var warmedMarkdownThreadID: UUID?
    @ObservationIgnored var warmedMarkdownLinkBase: String?
    @ObservationIgnored var warmedMarkdownPages: Set<String> = []
    @ObservationIgnored private var hiddenPrebuildSleepToken: UUID?
    @ObservationIgnored private var hiddenPrebuildSleepTask: Task<Void, Never>?

    /// Wakes a hidden prebuilt column's idle wait immediately when the column becomes shown.
    func wakeHiddenPrebuildWait() {
        hiddenPrebuildSleepToken = nil
        hiddenPrebuildSleepTask?.cancel()
        hiddenPrebuildSleepTask = nil
    }

    /// Waits while a prebuilt column is hidden and input or scrolling is active, polling
    /// every 150 ms and continuing at once when the column becomes shown or the task cancels.
    func waitForHiddenPrebuildIdle(visibility: ChatColumnVisibility) async {
        let anyInput = CGEventType(rawValue: ~0)!
        while !Task.isCancelled, !visibility.isShown {
            let inputRecent = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < 0.5
            let scrolling = ScrollActivity.shared.isScrolling
            guard inputRecent || scrolling else { return }
            let token = UUID()
            let sleeper = Task<Void, Never> { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
            }
            hiddenPrebuildSleepToken = token
            hiddenPrebuildSleepTask = sleeper
            await withTaskCancellationHandler {
                await sleeper.value
            } onCancel: {
                sleeper.cancel()
            }
            if hiddenPrebuildSleepToken == token {
                hiddenPrebuildSleepToken = nil
                hiddenPrebuildSleepTask = nil
            }
        }
    }
    private(set) var measurementRequest = 0
    @ObservationIgnored private var measurementPassPending = false

    func requestMeasurementPass() {
        guard !measurementPassPending else { return }
        measurementPassPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            measurementPassPending = false
            measurementRequest += 1
        }
    }
    @ObservationIgnored private var lastWheelInputAt: CFTimeInterval = -.infinity
    @ObservationIgnored var isTrackpadHeld = false
    @ObservationIgnored var lastWheelEventAt: CFTimeInterval = -.infinity

    /// Wheel scrolling can arrive without a SwiftUI scroll phase. Keep its input long
    /// enough for the deferred geometry callback, rather than guessing from layout.
    var hasRecentWheelInput: Bool { CACurrentMediaTime() - lastWheelInputAt < 0.15 }

    /// A hold whose `.ended` went to another window would otherwise block following for
    /// good; 8s without any wheel event releases it, as in `notePhase`.
    var isReaderInteracting: Bool {
        isUserScrolling || hasRecentWheelInput
            || (isTrackpadHeld && CACurrentMediaTime() - lastWheelEventAt < 8)
    }

    var isMouseHeld: Bool {
        if FrontMonitor.isHeld { return true }
        guard let window = probe?.window, window.isNonActivatingFloatingPanel, window.isVisible else { return false }
        return NSEvent.pressedMouseButtons & 1 != 0
    }

    /// `offsetDelta` is how far this input moves the offset. During a history load it is
    /// the reader's own movement: the offset alone cannot tell it apart from an anchor
    /// that may or may not have absorbed the inserted page in the same frame.
    func noteWheelInput(offsetDelta: CGFloat = 0) {
        let now = CACurrentMediaTime()
        lastWheelInputAt = now
        lastWheelEventAt = now
        if offsetDelta != 0 {
            lastReaderMovementAt = now
        }
        if historyLoadPending, !isRestoringHistory { historyReaderDelta += offsetDelta }
        noteUserNavigation(preservingHistory: historyLoadPending)
    }

    func noteUserNavigation(preservingHistory: Bool = false) {
        guard !isNudging else { return }
        // Continued scrolling keeps an in-flight history page, but any placement
        // correction still yields to the reader, or its next pass would snap them back.
        if !preservingHistory {
            navigationGeneration += 1
            navigationAction()
        }
        placementTask?.cancel()
        placementTask = nil
        placementToken = nil
        activePlacement = nil
        suspendedPlacement = nil
        if animatedNavigation, let scrollView {
            animatedNavigation = false
            let clip = scrollView.contentView
            clip.layer?.removeAllAnimations()
            clip.scroll(to: clip.bounds.origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }
    /// True while the reader drags or flicks the timeline. Rows neither hover nor hit-test
    /// then: with the pointer resting over content that slides under it, SwiftUI otherwise
    /// re-hit-tests every row's hover region each frame and the rows flip their hover state
    /// (and animate it) as they pass — a fifth of the main thread's scroll-time work.
    /// Observed on purpose: only the leaf modifier that applies the freeze (`ScrollFreeze`)
    /// reads it, so its flips re-render that node and never the timeline's body.
    var isReaderScrolling = false
    /// Watches for the scroll to settle once movement has been seen, so the freeze lifts
    /// 150ms after the last frame that moved, for wheel and trackpad alike.
    @ObservationIgnored var settleWatch: Task<Void, Never>?
    /// True while the reader drags or flicks the timeline, as opposed to it following new text.
    @ObservationIgnored var isUserScrolling = false
    /// When the content last moved, for lifting the scroll freeze.
    @ObservationIgnored var lastMovementAt: CFTimeInterval = 0
    /// True while a flick coasts or a programmatic scroll animates.
    @ObservationIgnored var isCoasting = false
    /// The message the reader is on, for the rail: the sent message at or above the block
    /// in the middle of what is on screen. Written only when it changes, so the rail
    /// re-renders when the lit tick moves and never else.
    private(set) var activeBlockID: String?
    /// The blocks as laid out, in order, with their positions and sent-message positions.
    @ObservationIgnored private var outlineIDs: [String] = []
    @ObservationIgnored private var outlineSet: Set<String> = []
    @ObservationIgnored private var outlineIndexByID: [String: Int] = [:]
    @ObservationIgnored private var duplicateOutlineIndices: [String: [Int]] = [:]
    @ObservationIgnored private var userBlockIndices: [Int] = []
    /// The blocks currently intersecting the viewport, from their own visibility callbacks.
    /// Each id remembers which stack mount registered it, so a disappearing older mount
    /// cannot remove the mount that replaced it.
    @ObservationIgnored private var visibleRows = VisibleMounts()
    /// The offset, the distance from the end and the travel from the top as last measured,
    /// for a repair to read without waiting for another frame.
    @ObservationIgnored private(set) var offset: CGFloat = 0
    @ObservationIgnored private(set) var distanceFromBottom: CGFloat = 0
    @ObservationIgnored private(set) var travel: CGFloat = 0
    /// When the offset last moved by more than the anchor's own move (see the timeline's
    /// `readerMoved`): the reader's drag, flick or coast, never content growing under a
    /// held end. What the phase watch below waits to stop.
    @ObservationIgnored private var lastReaderMovementAt: CFTimeInterval = 0
    /// When the phase being watched began, for the ceiling on it.
    @ObservationIgnored private var phaseStartedAt: CFTimeInterval = 0
    @ObservationIgnored private var phaseWatch: Task<Void, Never>?
    /// A repair or a viewport refresh that was skipped mid-scroll, to run once it ends.
    @ObservationIgnored var repairSkippedWhileScrolling = false
    @ObservationIgnored var refreshSkippedWhileScrolling = false
    @ObservationIgnored private var blankWatch: Task<Void, Never>?
    /// How many repairs the current blank has had, so they escalate and then stop. Any
    /// row coming on screen starts the count over.
    @ObservationIgnored var blankRepairs = 0
    /// A bottom snap is queued for the next run-loop turn (`ThreadTimeline.scheduleBottomSnap`).
    @ObservationIgnored var bottomSnapPending = false
    /// Bumped when the timeline should look at its own layout (`ThreadTimeline.repairLayout`).
    private(set) var checkRequest = 0
    /// Bumped when the timeline should tell the lazy stack where the viewport is
    /// (`ThreadTimeline.refreshViewport`).
    private(set) var refreshRequest = 0
    /// A view inside the scroll view's content. The scroll view is found through it when a
    /// nudge is due, so a thread switch that swaps the scroll view needs no bookkeeping.
    @ObservationIgnored weak var probe: NSView?
    /// The nudge under way: 0 at rest, 1 moved a point, 2 the scroll view has reported the
    /// move (so the stack has built for it), 3 moving back.
    @ObservationIgnored private var nudgePhase = 0
    @ObservationIgnored private var nudgeOrigin = NSPoint.zero
    @ObservationIgnored private var columnIsShown = false
    @ObservationIgnored private weak var shownRuntime: ThreadRuntime?
    @ObservationIgnored private var viewportRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshPending = false
    /// Refreshes come in bursts (one change sets off a few as rows measure); a burst that
    /// never settles is cut off, so a stack that will not build is left alone.
    @ObservationIgnored private var refreshesInBurst = 0
    @ObservationIgnored private var burstStartedAt: CFTimeInterval = 0
    /// How far the offset and the content have moved under the viewport since the stack
    /// last built for where it is.
    @ObservationIgnored private var drift: CGFloat = 0

    var isNudging: Bool { nudgePhase != 0 }

    /// Rows to show, and none of them on screen.
    var showsNothing: Bool {
        !outlineIDs.isEmpty && visibleRows.ids.isDisjoint(with: outlineSet)
    }

    /// The last block has never reported itself on screen: the end of the conversation,
    /// with older rows possibly still showing above it, has not been drawn.
    var endUnseen: Bool {
        guard let last = outlineIDs.last else { return false }
        return !visibleRows.ids.contains(last)
    }

    /// Returns whether the outline changed.
    @discardableResult
    func setOutline(_ blocks: [MinimapOutlineBlock], ids: [String]) -> Bool {
        guard ids != outlineIDs else { return false }
        outlineIDs = ids
        outlineSet = Set(ids)
        var indexByID: [String: Int] = [:]
        var duplicateIndices: [String: [Int]] = [:]
        indexByID.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() {
            if indexByID[id] == nil {
                indexByID[id] = index
            } else {
                duplicateIndices[id, default: []].append(index)
            }
        }
        outlineIndexByID = indexByID
        duplicateOutlineIndices = duplicateIndices
        let userBlockIDs = Set(blocks.lazy.filter(\.hasUserMessage).map(\.id))
        userBlockIndices = ids.enumerated().compactMap { userBlockIDs.contains($0.element) ? $0.offset : nil }
        resolveActive()
        return true
    }

    func setVisible(_ id: String, isVisible: Bool, owner: Int) {
        #if DEBUG
        let traceUrgent = TimelineTrace.isEnabled && (showsNothing || blankRepairs > 0)
        let wasBlank = TimelineTrace.isEnabled && showsNothing
        #endif
        switch visibleRows.note(id, visible: isVisible, owner: owner) {
        case .shown, .claimed:
            // This mount is on screen. A blank counted against the previous mount is over.
            blankWatch?.cancel()
            blankWatch = nil
            blankRepairs = 0
            #if DEBUG
            if TimelineTrace.isEnabled { TimelineTrace.noteVisible(self, appeared: true, urgent: traceUrgent) }
            #endif
        case .hidden:
            // This mount left the screen. A replacement normally lands within the frame;
            // the watch catches the case where nothing does. An older mount is ignored
            // above, so it cannot arm the watch against the mount now showing.
            #if DEBUG
            if TimelineTrace.isEnabled {
                TimelineTrace.noteVisible(self, appeared: false, urgent: showsNothing != wasBlank)
            }
            #endif
            if showsNothing { armBlankWatch("visibleEmpty") }
        case .ignored:
            return
        }
        scheduleResolveActive()
    }

    /// The active block is resolved a beat later and at most ten times a second. Written
    /// from inside a row's visibility callback, every change forced a whole-window layout
    /// in the middle of the scroll frame, and rows cross the edge many times a second.
    @ObservationIgnored private var resolveActiveScheduled = false
    private func scheduleResolveActive() {
        guard !resolveActiveScheduled else { return }
        resolveActiveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.resolveActiveScheduled = false
            self.resolveActive()
        }
    }

    func clearVisible() {
        visibleRows.removeAll()
        if activeBlockID != nil { activeBlockID = nil }
    }

    /// Until when the timeline is still arriving: a thread just opened, or history just
    /// landed above the viewport. The offset moves on its own in those frames (the initial
    /// anchor, rows measuring in, the window growing), and none of it is the reader
    /// scrolling: the end stays pinned until the layout has settled or a real scroll
    /// phase says otherwise.
    @ObservationIgnored private var arrivingUntil: CFTimeInterval = 0

    var isArriving: Bool { CACurrentMediaTime() < arrivingUntil }

    func holdEnd(for seconds: TimeInterval) {
        arrivingUntil = max(arrivingUntil, CACurrentMediaTime() + seconds)
    }

    /// The reader moved the offset this frame (see the timeline's `readerMoved`).
    func noteReaderMovement() {
        lastReaderMovementAt = CACurrentMediaTime()
    }

    func noteGeometry(offset: CGFloat, distanceFromBottom: CGFloat, travel: CGFloat) {
        if offset != self.offset { self.offset = offset }
        if distanceFromBottom != self.distanceFromBottom { self.distanceFromBottom = distanceFromBottom }
        if travel != self.travel { self.travel = travel }
    }

    /// The timeline this object last reported under, so the report can be withdrawn when
    /// the timeline goes: by then the column's `runtime.threadID` may already name the
    /// next thread.
    @ObservationIgnored private var reportedTimeline: UUID?

    /// Tells the app whether this timeline is moving under its reader: the drag or the
    /// wheel (`isReaderScrolling`) and the coast after a flick (`isCoasting`). Motion
    /// elsewhere pauses on it (see `ScrollActivity`).
    func reportActivity(timeline: UUID) {
        if let reported = reportedTimeline, reported != timeline {
            ScrollActivity.shared.setScrolling(false, timeline: reported)
        }
        reportedTimeline = timeline
        ScrollActivity.shared.setScrolling(isScrollingNow, timeline: timeline, reporter: self)
    }

    /// What this timeline reports (see `ScrollActivity`): the drag or wheel, and the coast.
    var isScrollingNow: Bool { isReaderScrolling || isCoasting }

    /// The timeline is gone (a thread switch, a panel closed): whatever it reported is
    /// withdrawn, mid-drag or mid-coast alike, so the app never goes on hearing it scroll.
    func endActivity() {
        if let active = activePlacement, placementTask != nil {
            suspendedPlacement = active
        }
        activePlacement = nil
        placementTask?.cancel()
        placementTask = nil
        placementToken = nil
        lastWheelInputAt = -.infinity
        lastWheelEventAt = -.infinity
        isTrackpadHeld = false
        settleWatch?.cancel()
        settleWatch = nil
        phaseWatch?.cancel()
        phaseWatch = nil
        if isReaderScrolling {
            isReaderScrolling = false
            #if DEBUG
            noteTraceReaderScrolling(false)
            #endif
        }
        isCoasting = false
        isUserScrolling = false
        if let reported = reportedTimeline {
            ScrollActivity.shared.setScrolling(false, timeline: reported)
        }
        #if DEBUG
        TimelineTrace.close(self)
        #endif
    }

    /// A phase's end is not always delivered: content growing under an animated scroll
    /// cuts it short, and the app going to the back mid-flick loses the last event. Left
    /// as reported, the timeline would count itself as moving for good and never snap or
    /// repair again. A coast whose reader has not moved the offset for 400ms (or 3s since
    /// phase start) is over, whatever was said (content growing under a held end moves the
    /// offset too, and used to keep a cut-short coast alive for as long as a turn streamed:
    /// no snap, no repair, and a running turn the reader could not see until the thread was
    /// reopened). An interactive drag drops the 3s ceiling and ends only once fingers have
    /// lifted and movement stops for 2s, or after 8s with no wheel event at all as a
    /// lost-event fallback. The layout gets checked once it is over.
    func notePhase(_ phase: ScrollPhase) {
        if phase == .interacting { noteUserNavigation(preservingHistory: historyLoadPending) }
        if phase == .idle { animatedNavigation = false }
        isUserScrolling = phase == .interacting || phase == .decelerating
        isCoasting = phase == .decelerating || phase == .animating
        if isUserScrolling { drift = 0 }
        phaseWatch?.cancel()
        phaseWatch = nil
        guard isCoasting || isUserScrolling else { return }
        let now = CACurrentMediaTime()
        lastReaderMovementAt = now
        phaseStartedAt = now
        phaseWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                let now = CACurrentMediaTime()
                let timedOut: Bool
                if phase == .interacting {
                    timedOut = (!isTrackpadHeld && now - lastReaderMovementAt >= 2.0)
                        || now - max(lastWheelEventAt, phaseStartedAt, lastReaderMovementAt) >= 8.0
                } else {
                    timedOut = now - lastReaderMovementAt >= 0.4 || now - phaseStartedAt >= 3.0
                }
                guard timedOut else { continue }
                isUserScrolling = false
                isCoasting = false
                isTrackpadHeld = false
                if let reported = reportedTimeline, !isReaderScrolling {
                    ScrollActivity.shared.setScrolling(false, timeline: reported)
                }
                checkRequest += 1
                trace("check.bump", "phaseWatch")
                return
            }
        }
    }

    /// Cached columns remain mounted; an offscreen column has no visible rows to repair.
    /// The runtime is told too: it flushes streamed text per frame only while a timeline
    /// shows it. The count is added to the runtime the timeline was shown with and taken
    /// back from that one, so a runtime swapped under a mounted timeline keeps no stray count.
    func setColumnShown(_ shown: Bool, on runtime: ThreadRuntime) {
        let counted = shown ? runtime : nil
        if shownRuntime !== counted {
            shownRuntime?.noteTimeline(shown: false)
            shownRuntime = counted
            counted?.noteTimeline(shown: true)
        }
        guard shown != columnIsShown else { return }
        columnIsShown = shown
        if shown {
            noteReturnToFront("columnShown")
        } else {
            blankWatch?.cancel()
            blankWatch = nil
            viewportRefreshTask?.cancel()
            viewportRefreshTask = nil
            refreshPending = false
            endActivity()
        }
    }

    /// Looks a beat from now for any row on screen; none, with rows to show, asks the
    /// timeline to repair its layout. Re-armed by every call; a row reporting itself
    /// visible disarms it.
    func armBlankWatch(_ source: StaticString = "") {
        guard columnIsShown else { return }
        trace("blank.arm", source)
        blankWatch?.cancel()
        blankWatch = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, columnIsShown, showsNothing else { return }
            checkRequest += 1
            trace("blank.fire", source)
            trace("check.bump", "blankWatch")
        }
    }

    /// The reader is back in front of the timeline: whatever it did unseen, it resets the
    /// repair budget and arms the blank watch, and bumps a repair or viewport refresh only
    /// when there is actually something broken to fix.
    func noteReturnToFront(_ source: StaticString = "returnToFront") {
        guard columnIsShown else { return }
        blankRepairs = 0
        trace("front.return", source)
        armBlankWatch("returnToFront")
        let needsRepair = showsNothing
            || (isPinnedToBottom && endUnseen)
            || distanceFromBottom < -1
            || (isPinnedToBottom && abs(distanceFromBottom) > 1)
        if needsRepair {
            checkRequest += 1
            trace("check.bump", source)
            armViewportRefresh("returnToFront")
        }
    }

    // MARK: Telling the stack where the viewport is

    /// Adds a frame's drift; true once it amounts to more than `tolerance`, which starts
    /// the count over.
    func noteDrift(_ amount: CGFloat, tolerance: CGFloat) -> Bool {
        drift += amount
        guard drift > tolerance else { return false }
        drift = 0
        return true
    }

    func resetDrift() {
        drift = 0
    }

    /// Asks the timeline to tell the lazy stack where the viewport is, a beat from now:
    /// once for however many asks land in the meantime, after any nudge under way, and
    /// never more than a handful in a row.
    func armViewportRefresh(_ source: StaticString = "") {
        guard columnIsShown else { return }
        drift = 0
        guard !refreshPending else {
            trace("refresh.arm", source, disposition: "coalesced")
            return
        }
        let now = CACurrentMediaTime()
        if now - burstStartedAt > 2 {
            burstStartedAt = now
            refreshesInBurst = 0
        }
        guard refreshesInBurst < 8 else {
            trace("refresh.arm", source, disposition: "capped")
            return
        }
        refreshesInBurst += 1
        refreshPending = true
        trace("refresh.arm", source, disposition: "scheduled")
        viewportRefreshTask = Task { @MainActor [weak self] in
            // A nudge under way finishes first; its own measurements are what this one is for.
            for _ in 0..<12 {
                guard let self, !Task.isCancelled, isNudging else { break }
                try? await Task.sleep(for: .milliseconds(17))
            }
            guard let self, !Task.isCancelled, columnIsShown else { return }
            viewportRefreshTask = nil
            refreshPending = false
            refreshRequest += 1
            trace("refresh.bump", source)
        }
    }

    private var scrollView: NSScrollView? {
        guard let probe, probe.window != nil else { return nil }
        return probe.enclosingScrollView
    }

    /// Moves the scroll view a point: up, or down at the very top. The move is the scroll
    /// view's own, so it reports it to the lazy stack the way it reports the reader's
    /// scrolling. Returns false when there is no scroll view to move or nowhere to move it.
    func beginNudge() -> Bool {
        guard nudgePhase == 0, let scrollView else {
            #if DEBUG
            trace("nudge.begin", nudgePhase == 0 ? "noScrollView" : "busy")
            #endif
            return false
        }
        let clip = scrollView.contentView
        let origin = clip.bounds.origin
        for step: CGFloat in [-1, 1] {
            let wanted = NSRect(origin: NSPoint(x: origin.x, y: origin.y + step), size: clip.bounds.size)
            let target = clip.constrainBoundsRect(wanted).origin
            guard abs(target.y - origin.y) > 0.25 else { continue }
            nudgeOrigin = origin
            nudgePhase = 1
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
            #if DEBUG
            traceNudge("nudge.begin", "move", beforeY: origin.y, afterY: clip.bounds.origin.y, originY: origin.y)
            #endif
            return true
        }
        #if DEBUG
        trace("nudge.begin", "unmoved")
        #endif
        return false
    }

    /// The scroll view has reported its geometry since the nudge: the stack has built for it.
    func noteNudgeSeen() {
        if nudgePhase == 1 {
            nudgePhase = 2
            #if DEBUG
            trace("nudge.seen", "geometry")
            #endif
        }
    }

    /// Moves back to where the nudge started, once the scroll view has reported the move
    /// (or after a few beats regardless), then runs `completion` for whatever should follow.
    func restoreNudge(then completion: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak self] in
            for _ in 0..<4 {
                try? await Task.sleep(for: .milliseconds(17))
                guard let self, nudgePhase == 1 else { break }
            }
            guard let self else { return }
            guard nudgePhase == 1 || nudgePhase == 2 else {
                #if DEBUG
                trace("nudge.restore", "abandoned")
                #endif
                return
            }
            nudgePhase = 3
            if let scrollView {
                let clip = scrollView.contentView
                #if DEBUG
                let beforeY = clip.bounds.origin.y
                let originY = nudgeOrigin.y
                #endif
                let wanted = NSRect(origin: nudgeOrigin, size: clip.bounds.size)
                clip.scroll(to: clip.constrainBoundsRect(wanted).origin)
                scrollView.reflectScrolledClipView(clip)
                #if DEBUG
                traceNudge("nudge.restore", "restore", beforeY: beforeY, afterY: clip.bounds.origin.y, originY: originY)
                #endif
            } else {
                #if DEBUG
                trace("nudge.restore", "noScrollView")
                #endif
            }
            completion()
            try? await Task.sleep(for: .milliseconds(17))
            nudgePhase = 0
        }
    }

    /// Debug trace. Release drops the body. It only reads existing state, and never an
    /// observed property, so a record cannot redraw the conversation.
    @inline(__always)
    fileprivate func trace(_ event: StaticString, _ source: StaticString, disposition: StaticString? = nil) {
        #if DEBUG
        guard TimelineTrace.isEnabled else { return }
        if String(describing: event) == "refresh.arm", let disposition, String(describing: disposition) == "capped" {
            TimelineTrace.cappedArm(self, source: source)
            return
        }
        TimelineTrace.structural(self, event: event, source: source, disposition: disposition)
        #else
        _ = (event, source, disposition)
        #endif
    }

    /// Takes the block in the middle of the on-screen run — a reply filling the viewport is
    /// that block on its own — and lights the sent message at or above it.
    private func resolveActive() {
        var onScreen: [Int] = []
        onScreen.reserveCapacity(visibleRows.ids.count)
        for id in visibleRows.ids {
            guard let index = outlineIndexByID[id] else { continue }
            onScreen.append(index)
            if let duplicates = duplicateOutlineIndices[id] {
                onScreen.append(contentsOf: duplicates)
            }
        }
        onScreen.sort()
        guard !onScreen.isEmpty else { return }
        let middle = onScreen[onScreen.count / 2]
        var lower = 0
        var upper = userBlockIndices.count
        while lower < upper {
            let candidate = (lower + upper) / 2
            if userBlockIndices[candidate] <= middle {
                lower = candidate + 1
            } else {
                upper = candidate
            }
        }
        let resolved = lower > 0 ? outlineIDs[userBlockIndices[lower - 1]] : nil
        if resolved != activeBlockID { activeBlockID = resolved }
    }
}

#if DEBUG
/// JSONL trace for the viewport repair. Off unless `TIVANO_TIMELINE_TRACE` names a file.
/// Samples are coalesced and the file stops at `maxLines`. Writes go to a background
/// queue; nothing here is observed, and nothing schedules work on the main run loop.
private final class TimelineTraceOutput: @unchecked Sendable {
    private let handle: FileHandle

    init(_ handle: FileHandle) { self.handle = handle }

    func write(_ data: Data) {
        try? handle.write(contentsOf: data)
    }
}

@MainActor
fileprivate enum TimelineTrace {
    fileprivate struct Snap {
        var thread: UUID?
        var offset: CGFloat
        var distanceFromBottom: CGFloat
        var travel: CGFloat
        var viewportHeight: CGFloat?
        var visible: Int
        var outline: Int
        var showsNothing: Bool
        var blankRepairs: Int
        var nudgePhase: Int
        var navigationGeneration: Int
        var userScrolling: Bool
        var coasting: Bool
        var readerScrolling: Bool
        var wheel: Bool
        var pinned: Bool
        var endUnseen: Bool
    }

    private struct Lane {
        var thread: UUID?
        var viewport: CGFloat = 0
        var readerScrolling = false
        var geometry: Snap?
        var geometryAt: CFTimeInterval?
        var visible: Snap?
        var visibleAt: CFTimeInterval?
        var entered = 0
        var left = 0
        var capAt: CFTimeInterval = -.infinity
        var capSuppressed = 0
    }

    fileprivate static var isEnabled: Bool { destination != nil && !halted }

    private static let maxLines = 8000
    private static let sampleReserve = 2000
    private static let geometryMs = 200
    private static let visibleMs = 200
    private static let geometryInterval: CFTimeInterval = 0.2
    private static let visibleInterval: CFTimeInterval = 0.2
    private static let t0 = CACurrentMediaTime()
    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let queue = DispatchQueue(label: "tivano.timeline.trace", qos: .utility)
    private static let destination: URL? = {
        let raw = ProcessInfo.processInfo.environment["TIVANO_TIMELINE_TRACE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }
        let expanded = (raw as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: false)
    }()

    private static var lanes: [ObjectIdentifier: Lane] = [:]
    private static var output: TimelineTraceOutput?
    private static var lines = 0
    private static var halted = false
    /// `createFile` can re-enter the app (a file presenter). Drop that nested record
    /// instead of opening the file again.
    private static var opening = false

    fileprivate static func bind(_ owner: TimelineScrollTracking, thread: UUID, viewport: CGFloat) {
        guard isEnabled else { return }
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        lane.thread = thread
        if viewport > 0 { lane.viewport = viewport }
        lanes[key] = lane
    }

    fileprivate static func setReaderScrolling(_ owner: TimelineScrollTracking, _ value: Bool) {
        guard isEnabled else { return }
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        lane.readerScrolling = value
        lanes[key] = lane
    }

    fileprivate static func binding(_ key: ObjectIdentifier) -> (thread: UUID?, viewport: CGFloat, readerScrolling: Bool) {
        let lane = lanes[key]
        return (lane?.thread, lane?.viewport ?? 0, lane?.readerScrolling ?? false)
    }

    fileprivate static func noteGeometry(_ owner: TimelineScrollTracking, viewport: CGFloat) {
        guard isEnabled else { return }
        let snap = owner.traceSnap(viewport: viewport)
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        if snap.nudgePhase != 0 {
            let pending = lane.geometry
            lane.geometry = nil
            lanes[key] = lane
            if let pending { write(pending, event: "geometry", source: "sample") }
            write(snap, event: "geometry", source: "nudge")
            return
        }
        lane.geometry = snap
        guard lines < maxLines - sampleReserve else {
            lanes[key] = lane
            return
        }
        let now = CACurrentMediaTime()
        if let start = lane.geometryAt, now - start >= geometryInterval {
            lane.geometry = nil
            lane.geometryAt = now
            lanes[key] = lane
            write(snap, event: "geometry", source: "sample")
            return
        }
        if lane.geometryAt == nil { lane.geometryAt = now }
        lanes[key] = lane
    }

    fileprivate static func noteVisible(_ owner: TimelineScrollTracking, appeared: Bool, urgent: Bool) {
        guard isEnabled else { return }
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        if appeared { lane.entered += 1 } else { lane.left += 1 }
        lane.visible = owner.traceSnap(viewport: nil)
        let now = CACurrentMediaTime()
        let due = lane.visibleAt == nil || now - (lane.visibleAt ?? now) >= visibleInterval
        guard urgent || (due && lines < maxLines - sampleReserve) else {
            if lane.visibleAt == nil { lane.visibleAt = now }
            lanes[key] = lane
            return
        }
        let snap = lane.visible
        let entered = lane.entered
        let left = lane.left
        let geometry = lane.geometry
        lane.geometry = nil
        lane.visible = nil
        lane.entered = 0
        lane.left = 0
        lane.visibleAt = now
        lanes[key] = lane
        if let geometry { write(geometry, event: "geometry", source: "sample") }
        if let snap {
            let source: StaticString = urgent ? (appeared ? "appear" : "disappear") : "coalesced"
            write(snap, event: "visible", source: source, entered: entered, left: left)
        }
    }

    fileprivate static func cappedArm(_ owner: TimelineScrollTracking, source: StaticString) {
        guard isEnabled else { return }
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        let now = CACurrentMediaTime()
        if now - lane.capAt < 0.5 {
            lane.capSuppressed += 1
            lanes[key] = lane
            return
        }
        let skipped = lane.capSuppressed
        lane.capSuppressed = 0
        lane.capAt = now
        lanes[key] = lane
        structural(owner, event: "refresh.arm", source: source, disposition: "capped", suppressed: skipped)
    }

    fileprivate enum HistoryEvent {
        case load(windowStartBefore: Int, windowStartAfter: Int, hidden: Int, anchorID: String?, anchorOffset: CGFloat)
        case restore(restoreDelta: CGFloat?, historyReaderDelta: CGFloat, movedY: CGFloat, skipped: Bool, reason: StaticString?)
        case cancel(anchorID: String?, historyReaderDelta: CGFloat)
        case syncShift(growth: CGFloat, movedY: CGFloat, skipped: Bool, reason: StaticString?)
    }

    fileprivate struct AboveViewportCompensationEvent {
        let rowID: String
        let delta: CGFloat
        let movedY: CGFloat
        let skipped: Bool
        let reason: StaticString?
    }

    fileprivate static func structural(
        _ owner: TimelineScrollTracking,
        event: StaticString,
        source: StaticString,
        disposition: StaticString? = nil,
        beforeY: CGFloat? = nil,
        afterY: CGFloat? = nil,
        originY: CGFloat? = nil,
        suppressed: Int? = nil,
        history: HistoryEvent? = nil,
        compensation: AboveViewportCompensationEvent? = nil
    ) {
        guard isEnabled else { return }
        let key = ObjectIdentifier(owner)
        var lane = lanes[key] ?? Lane()
        let geometry = lane.geometry
        let visible = lane.visible
        let entered = lane.entered
        let left = lane.left
        lane.geometry = nil
        lane.visible = nil
        lane.entered = 0
        lane.left = 0
        lanes[key] = lane
        if let geometry { write(geometry, event: "geometry", source: "sample") }
        if let visible, entered + left > 0 {
            write(visible, event: "visible", source: "coalesced", entered: entered, left: left)
        }
        write(
            owner.traceSnap(viewport: nil),
            event: event,
            source: source,
            disposition: disposition,
            beforeY: beforeY,
            afterY: afterY,
            originY: originY,
            suppressed: suppressed,
            history: history,
            compensation: compensation
        )
    }

    fileprivate static func close(_ owner: TimelineScrollTracking) {
        let key = ObjectIdentifier(owner)
        guard isEnabled, let lane = lanes.removeValue(forKey: key) else {
            lanes[key] = nil
            return
        }
        if let geometry = lane.geometry {
            write(geometry, event: "geometry", source: "sample")
        }
        if let visible = lane.visible, lane.entered + lane.left > 0 {
            write(visible, event: "visible", source: "coalesced", entered: lane.entered, left: lane.left)
        }
    }

    private static func write(
        _ snap: Snap,
        event: StaticString,
        source: StaticString,
        disposition: StaticString? = nil,
        beforeY: CGFloat? = nil,
        afterY: CGFloat? = nil,
        originY: CGFloat? = nil,
        entered: Int? = nil,
        left: Int? = nil,
        suppressed: Int? = nil,
        history: HistoryEvent? = nil,
        compensation: AboveViewportCompensationEvent? = nil
    ) {
        emit { seq in
            var line = String()
            line.reserveCapacity(560)
            line.append("{\"t\":")
            line.append(String(millis()))
            line.append(",\"seq\":")
            line.append(String(seq))
            line.append(",\"event\":\"")
            line.append(text(event))
            line.append("\",\"source\":\"")
            line.append(text(source))
            line.append("\",\"thread\":")
            if let thread = snap.thread {
                line.append("\"")
                line.append(thread.uuidString)
                line.append("\"")
            } else {
                line.append("null")
            }
            line.append(",\"offset\":")
            line.append(num(snap.offset))
            line.append(",\"distanceFromBottom\":")
            line.append(num(snap.distanceFromBottom))
            line.append(",\"travel\":")
            line.append(num(snap.travel))
            line.append(",\"viewportHeight\":")
            if let viewport = snap.viewportHeight {
                line.append(num(viewport))
            } else {
                line.append("null")
            }
            line.append(",\"visible\":")
            line.append(String(snap.visible))
            line.append(",\"outline\":")
            line.append(String(snap.outline))
            line.append(",\"showsNothing\":")
            line.append(flag(snap.showsNothing))
            line.append(",\"blankRepairs\":")
            line.append(String(snap.blankRepairs))
            line.append(",\"nudgePhase\":")
            line.append(String(snap.nudgePhase))
            line.append(",\"navigationGeneration\":")
            line.append(String(snap.navigationGeneration))
            line.append(",\"userScrolling\":")
            line.append(flag(snap.userScrolling))
            line.append(",\"coasting\":")
            line.append(flag(snap.coasting))
            line.append(",\"readerScrolling\":")
            line.append(flag(snap.readerScrolling))
            line.append(",\"wheel\":")
            line.append(flag(snap.wheel))
            line.append(",\"pinned\":")
            line.append(flag(snap.pinned))
            line.append(",\"endUnseen\":")
            line.append(flag(snap.endUnseen))
            if let disposition {
                line.append(",\"disposition\":\"")
                line.append(text(disposition))
                line.append("\"")
            }
            if let beforeY {
                line.append(",\"beforeY\":")
                line.append(num(beforeY))
            }
            if let afterY {
                line.append(",\"afterY\":")
                line.append(num(afterY))
            }
            if let originY {
                line.append(",\"originY\":")
                line.append(num(originY))
            }
            if let entered {
                line.append(",\"entered\":")
                line.append(String(entered))
            }
            if let left {
                line.append(",\"left\":")
                line.append(String(left))
            }
            if let suppressed, suppressed > 0 {
                line.append(",\"suppressed\":")
                line.append(String(suppressed))
            }
            if let history {
                switch history {
                case .load(let windowStartBefore, let windowStartAfter, let hidden, let anchorID, let anchorOffset):
                    line.append(",\"windowStartBefore\":")
                    line.append(String(windowStartBefore))
                    line.append(",\"windowStartAfter\":")
                    line.append(String(windowStartAfter))
                    line.append(",\"hidden\":")
                    line.append(String(hidden))
                    line.append(",\"anchorID\":")
                    appendStringOrNull(anchorID, to: &line)
                    line.append(",\"anchorOffset\":")
                    line.append(num(anchorOffset))
                case .restore(let restoreDelta, let historyReaderDelta, let movedY, let skipped, let reason):
                    if beforeY == nil {
                        line.append(",\"beforeY\":null")
                    }
                    if afterY == nil {
                        line.append(",\"afterY\":null")
                    }
                    line.append(",\"restoreDelta\":")
                    if let restoreDelta {
                        line.append(num(restoreDelta))
                    } else {
                        line.append("null")
                    }
                    line.append(",\"historyReaderDelta\":")
                    line.append(num(historyReaderDelta))
                    line.append(",\"movedY\":")
                    line.append(num(movedY))
                    line.append(",\"skipped\":")
                    line.append(flag(skipped))
                    line.append(",\"reason\":")
                    if let reason {
                        line.append("\"")
                        line.append(text(reason))
                        line.append("\"")
                    } else {
                        line.append("null")
                    }
                case .cancel(let anchorID, let historyReaderDelta):
                    line.append(",\"anchorID\":")
                    appendStringOrNull(anchorID, to: &line)
                    line.append(",\"historyReaderDelta\":")
                    line.append(num(historyReaderDelta))
                case .syncShift(let growth, let movedY, let skipped, let reason):
                    if beforeY == nil {
                        line.append(",\"beforeY\":null")
                    }
                    if afterY == nil {
                        line.append(",\"afterY\":null")
                    }
                    line.append(",\"growth\":")
                    line.append(num(growth))
                    line.append(",\"movedY\":")
                    line.append(num(movedY))
                    line.append(",\"skipped\":")
                    line.append(flag(skipped))
                    line.append(",\"reason\":")
                    if let reason {
                        line.append("\"")
                        line.append(text(reason))
                        line.append("\"")
                    } else {
                        line.append("null")
                    }
                }
            }
            if let compensation {
                if beforeY == nil {
                    line.append(",\"beforeY\":null")
                }
                if afterY == nil {
                    line.append(",\"afterY\":null")
                }
                line.append(",\"rowID\":")
                appendStringOrNull(compensation.rowID, to: &line)
                line.append(",\"delta\":")
                line.append(num(compensation.delta))
                line.append(",\"movedY\":")
                line.append(num(compensation.movedY))
                line.append(",\"skipped\":")
                line.append(flag(compensation.skipped))
                line.append(",\"reason\":")
                if let reason = compensation.reason {
                    line.append("\"")
                    line.append(text(reason))
                    line.append("\"")
                } else {
                    line.append("null")
                }
            }
            line.append("}")
            return line
        }
    }

    private static func emit(_ body: (Int) -> String) {
        guard !halted, prepare() else { return }
        if lines >= maxLines {
            halted = true
            append("{\"t\":\(millis()),\"seq\":\(lines + 1),\"event\":\"trace.capped\",\"source\":\"limit\",\"maxLines\":\(maxLines)}")
            return
        }
        lines += 1
        append(body(lines))
    }

    private static func prepare() -> Bool {
        if output != nil { return true }
        if opening { return false }
        guard let destination else { return false }
        opening = true
        defer { opening = false }
        let path = destination.path
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let handle = try? FileHandle(forWritingTo: destination) else {
            halted = true
            return false
        }
        output = TimelineTraceOutput(handle)
        lines = 1
        append("{\"t\":\(millis()),\"seq\":1,\"event\":\"trace.start\",\"source\":\"enabled\",\"maxLines\":\(maxLines),\"geometryMs\":\(geometryMs),\"visibleMs\":\(visibleMs),\"sampleReserve\":\(sampleReserve)}")
        return true
    }

    private static func append(_ text: String) {
        guard let output else { return }
        let payload = Data((text + "\n").utf8)
        queue.async { output.write(payload) }
    }

    private static func millis() -> Int { Int(((CACurrentMediaTime() - t0) * 1000).rounded()) }

    private static func num(_ value: CGFloat) -> String {
        String(format: "%.2f", locale: posix, Double(value))
    }

    private static func flag(_ value: Bool) -> String { value ? "true" : "false" }

    private static func text(_ value: StaticString) -> String {
        value.withUTF8Buffer { String(decoding: $0, as: UTF8.self) }
    }

    private static func appendStringOrNull(_ value: String?, to line: inout String) {
        guard let value else {
            line.append("null")
            return
        }
        line.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": line.append("\\\"")
            case "\\": line.append("\\\\")
            case "\n": line.append("\\n")
            case "\r": line.append("\\r")
            case "\t": line.append("\\t")
            default:
                if scalar.value < 0x20 {
                    line.append(String(format: "\\u%04x", locale: posix, scalar.value))
                } else {
                    line.unicodeScalars.append(scalar)
                }
            }
        }
        line.append("\"")
    }
}

extension TimelineScrollTracking {
    fileprivate func bindTrace(_ thread: UUID, _ viewport: CGFloat) {
        TimelineTrace.bind(self, thread: thread, viewport: viewport)
    }

    fileprivate func noteTraceReaderScrolling(_ value: Bool) {
        TimelineTrace.setReaderScrolling(self, value)
    }

    fileprivate func traceGeometry(_ viewport: CGFloat) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.noteGeometry(self, viewport: viewport)
    }

    fileprivate func traceNudge(
        _ event: StaticString,
        _ source: StaticString,
        beforeY: CGFloat,
        afterY: CGFloat,
        originY: CGFloat
    ) {
        TimelineTrace.structural(
            self,
            event: event,
            source: source,
            beforeY: beforeY,
            afterY: afterY,
            originY: originY
        )
    }

    fileprivate func traceHistoryLoad(
        source: StaticString,
        windowStartBefore: Int,
        windowStartAfter: Int,
        hidden: Int,
        anchorID: String?,
        anchorOffset: CGFloat
    ) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.structural(
            self,
            event: "history.load",
            source: source,
            history: .load(
                windowStartBefore: windowStartBefore,
                windowStartAfter: windowStartAfter,
                hidden: hidden,
                anchorID: anchorID,
                anchorOffset: anchorOffset
            )
        )
    }

    fileprivate func traceHistoryRestore(
        source: StaticString,
        restoreDelta: CGFloat?,
        historyReaderDelta: CGFloat,
        beforeY: CGFloat?,
        afterY: CGFloat?,
        movedY: CGFloat,
        skipped: Bool,
        reason: StaticString?
    ) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.structural(
            self,
            event: "history.restore",
            source: source,
            beforeY: beforeY,
            afterY: afterY,
            history: .restore(
                restoreDelta: restoreDelta,
                historyReaderDelta: historyReaderDelta,
                movedY: movedY,
                skipped: skipped,
                reason: reason
            )
        )
    }

    fileprivate func traceHistoryCancel(
        source: StaticString,
        anchorID: String?,
        historyReaderDelta: CGFloat
    ) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.structural(
            self,
            event: "history.cancel",
            source: source,
            history: .cancel(anchorID: anchorID, historyReaderDelta: historyReaderDelta)
        )
    }

    fileprivate func traceHistorySyncShift(
        source: StaticString,
        growth: CGFloat,
        beforeY: CGFloat?,
        afterY: CGFloat?,
        movedY: CGFloat,
        skipped: Bool,
        reason: StaticString?
    ) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.structural(
            self,
            event: "history.syncShift",
            source: source,
            beforeY: beforeY,
            afterY: afterY,
            history: .syncShift(
                growth: growth,
                movedY: movedY,
                skipped: skipped,
                reason: reason
            )
        )
    }

    fileprivate func traceAboveViewportCompensation(
        source: StaticString,
        rowID: String,
        delta: CGFloat,
        beforeY: CGFloat?,
        afterY: CGFloat?,
        movedY: CGFloat,
        skipped: Bool,
        reason: StaticString?
    ) {
        guard TimelineTrace.isEnabled else { return }
        TimelineTrace.structural(
            self,
            event: "timeline.aboveViewportCompensate",
            source: source,
            beforeY: beforeY,
            afterY: afterY,
            compensation: TimelineTrace.AboveViewportCompensationEvent(
                rowID: rowID,
                delta: delta,
                movedY: movedY,
                skipped: skipped,
                reason: reason
            )
        )
    }

    /// Scroll flags already on this object. `readerScrolling` is the trace's own copy of
    /// `isReaderScrolling`: reading that property from the view body would subscribe to it.
    fileprivate func traceSnap(viewport: CGFloat?) -> TimelineTrace.Snap {
        let bound = TimelineTrace.binding(ObjectIdentifier(self))
        let height: CGFloat?
        if let viewport, viewport > 0 {
            height = viewport
        } else if bound.viewport > 0 {
            height = bound.viewport
        } else {
            height = nil
        }
        return TimelineTrace.Snap(
            thread: bound.thread,
            offset: offset,
            distanceFromBottom: distanceFromBottom,
            travel: travel,
            viewportHeight: height,
            visible: visibleRows.ids.count,
            outline: outlineIDs.count,
            showsNothing: showsNothing,
            blankRepairs: blankRepairs,
            nudgePhase: nudgePhase,
            navigationGeneration: navigationGeneration,
            userScrolling: isUserScrolling,
            coasting: isCoasting,
            readerScrolling: bound.readerScrolling,
            wheel: hasRecentWheelInput,
            pinned: isPinnedToBottom,
            endUnseen: endUnseen
        )
    }
}
#endif

/// A continued thread's provenance, compact enough for both the empty first screen and the
/// head of a populated timeline. The source's title and nothing else.
private struct ContinuationSourceLabel: View {
    let sourceTitle: String
    private var shownTitle: String { sourceTitle == ChatThread.untitled ? Chrome.localized(ChatThread.untitled) : sourceTitle }

    var body: some View {
        Text(verbatim: String(format: Chrome.localized("Continuing from “%@”"), shownTitle))
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Continuing from %@"), shownTitle)))
    }
}

/// Where a branched chat's quiet origin divider sits in the timeline. Computed once per
/// block build in `TimelineBlockCache`, never per row.
enum BranchDividerPlacement: Equatable {
    case top
    case afterBlock(String)
}

/// A quiet horizontal divider marking where a branched chat diverged from its source.
/// Reuses the untitled-title handling and "Open original chat" action from `continuationStart`.
private struct BranchOriginDivider: View {
    @Environment(AppModel.self) private var model
    let sourceID: UUID
    let sourceTitle: String

    private var shownTitle: String {
        sourceTitle == ChatThread.untitled ? Chrome.localized(ChatThread.untitled) : sourceTitle
    }

    var body: some View {
        let label = String(format: Chrome.localized("Branched from %@"), shownTitle)
        let sourceExists = model.thread(sourceID) != nil
        HStack(spacing: 10) {
            Rectangle()
                .fill(Chrome.overlay(0.12))
                .frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.chat(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
                Text(verbatim: label)
                    .font(.chat(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if sourceExists {
                    Text(verbatim: "·")
                        .font(.chat(size: 12))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.6))
                    Button("Open original chat") {
                        model.openThread(sourceID)
                    }
                    .buttonStyle(.plain)
                    .font(.chat(size: 12))
                    .foregroundStyle(Chrome.accent)
                    .fixedSize()
                }
            }
            .layoutPriority(1)
            Rectangle()
                .fill(Chrome.overlay(0.12))
                .frame(height: 1)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }
}

/// A view of no size inside the scroll view's content, through which the scroll view is
/// found (`TimelineScrollTracking.beginNudge`). The top fade also resolves from here
/// when `usesTimelineTopFade` is enabled.
private struct ScrollViewProbe: NSViewRepresentable {
    var usesTimelineTopFade = false
    var tracking: TimelineScrollTracking
    let onResolve: (NSView) -> Void
    let onWheel: (CGFloat) -> Void

    final class Coordinator {
        var fade: TimelineTopFade?
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.fade = TimelineTopFade()
        return coordinator
    }

    func makeNSView(context: Context) -> NSView {
        let probe = ProbeView(frame: .zero)
        bind(probe, fade: context.coordinator.fade)
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let probe = nsView as? ProbeView else { return }
        bind(probe, fade: context.coordinator.fade)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        let probe = nsView as? ProbeView
        probe?.removeWheelMonitor()
        probe?.removeDocumentObserver()
        probe?.removeFrontSubscription()
        coordinator.fade?.detach()
        probe?.fade = nil
    }

    /// The fade shares the probe's resolve. `tracking.probe` is still the caller's closure.
    private func bind(_ probe: ProbeView, fade: TimelineTopFade?) {
        let resolve = onResolve
        probe.fade = fade
        probe.tracking = tracking
        probe.usesTimelineTopFade = usesTimelineTopFade
        probe.onResolve = { view in
            resolve(view)
            (view as? ProbeView)?.syncTopFade()
        }
        probe.onWheel = onWheel
        if probe.window != nil {
            probe.syncTopFade()
            probe.syncDocumentObserver()
            probe.syncFrontSubscription()
        } else {
            probe.removeFrontSubscription()
        }
    }

    fileprivate final class ProbeView: NSView {
        var onResolve: (NSView) -> Void = { _ in }
        var onWheel: (CGFloat) -> Void = { _ in }
        var usesTimelineTopFade = false
        var fade: TimelineTopFade?
        weak var tracking: TimelineScrollTracking?
        private var wheelMonitor: Any?
        private var frameObserver: NSObjectProtocol?
        private weak var observedDocumentView: NSView?
        private var enabledDocumentFramePosts = false
        private var lastDocumentHeight: CGFloat = 0
        private var lastClipMinY: CGFloat = 0
        /// Wheel movement since the last document-frame observation, in offset points.
        private var wheelSinceObservation: CGFloat = 0
        /// AppKit keeps a trackpad gesture and its momentum on the scroll view it began in,
        /// wherever the pointer drifts; count its movement the same way.
        private var gestureRoutesToTimeline = false
        private var isSyncShifting = false
        private var pendingAboveViewportDelta: CGFloat = 0
        private var pendingAboveViewportRowID: String?
        /// When the clamped remainder was left: it belongs to the layout pass that produced
        /// it, so only document growth right after it may absorb it.
        private var pendingAboveViewportAt: TimeInterval = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
        }

        func removeWheelMonitor() {
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            wheelMonitor = nil
        }

        func removeFrontSubscription() {
            FrontMonitor.shared.unregister(token: ObjectIdentifier(self))
        }

        func syncFrontSubscription() {
            guard let window, let tracking else {
                removeFrontSubscription()
                return
            }
            FrontMonitor.shared.register(tracking, for: window, token: ObjectIdentifier(self))
        }

        func removeDocumentObserver() {
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
            frameObserver = nil
            if enabledDocumentFramePosts, let observedDocumentView {
                observedDocumentView.postsFrameChangedNotifications = false
            }
            enabledDocumentFramePosts = false
            observedDocumentView = nil
            pendingAboveViewportDelta = 0
            pendingAboveViewportRowID = nil
        }

        func syncDocumentObserver() {
            guard window != nil, let scrollView = enclosingScrollView,
                  let documentView = scrollView.documentView else {
                removeDocumentObserver()
                return
            }
            guard observedDocumentView !== documentView || frameObserver == nil else { return }
            removeDocumentObserver()
            if !documentView.postsFrameChangedNotifications {
                documentView.postsFrameChangedNotifications = true
                enabledDocumentFramePosts = true
            }
            observedDocumentView = documentView
            lastDocumentHeight = documentView.frame.height
            lastClipMinY = scrollView.contentView.bounds.minY
            // queue: nil runs synchronously during AppKit layout before the frame is committed.
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: documentView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.documentFrameDidChange()
                }
            }
        }

        func syncDocumentBaseline() {
            guard let scrollView = enclosingScrollView,
                  let documentView = scrollView.documentView else { return }
            if observedDocumentView !== documentView { syncDocumentObserver() }
            lastDocumentHeight = documentView.frame.height
            lastClipMinY = scrollView.contentView.bounds.minY
            // Wheel movement must cover the same interval as `lastClipMinY`, or a long swipe's
            // earlier movement makes `syncShift` think the anchor already absorbed a page.
            // A clamped above-viewport remainder is kept: it waits for the document growth
            // that produced it, which a wheel-only geometry report may precede.
            wheelSinceObservation = 0
        }

        @discardableResult
        func compensateAboveViewport(delta: CGFloat, rowID: String) -> CGFloat {
            guard !isSyncShifting,
                  let scrollView = enclosingScrollView,
                  let documentView = scrollView.documentView else {
                #if DEBUG
                if let tracking, TimelineTrace.isEnabled {
                    let clipY = enclosingScrollView?.contentView.bounds.minY
                    tracking.traceAboveViewportCompensation(
                        source: "rowGeometry",
                        rowID: rowID,
                        delta: delta,
                        beforeY: clipY,
                        afterY: clipY,
                        movedY: 0,
                        skipped: true,
                        reason: isSyncShifting ? "reentrant" : "noScrollView"
                    )
                }
                #endif
                return 0
            }
            isSyncShifting = true
            defer { isSyncShifting = false }
            let clip = scrollView.contentView
            let beforeY = clip.bounds.minY
            let beforeTrackingOffset = tracking?.offset
            let target = NSRect(origin: NSPoint(x: clip.bounds.minX, y: beforeY + delta), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scrollView.reflectScrolledClipView(clip)
            let afterY = clip.bounds.minY
            lastDocumentHeight = documentView.frame.height
            lastClipMinY = afterY
            wheelSinceObservation = 0
            let movedY = afterY - beforeY
            if abs(movedY) > 0.5, let tracking {
                let alreadyReported = beforeTrackingOffset != nil
                    && tracking.offset == afterY
                    && beforeTrackingOffset != afterY
                tracking.noteAboveViewportCompensation(
                    afterY: afterY,
                    movedY: movedY,
                    alreadyReported: alreadyReported
                )
            }
            if delta > 0, delta - movedY > 0.5 {
                pendingAboveViewportDelta += delta - movedY
                pendingAboveViewportRowID = rowID
                pendingAboveViewportAt = ProcessInfo.processInfo.systemUptime
            } else if delta < 0 {
                pendingAboveViewportDelta = max(0, pendingAboveViewportDelta + delta)
                if pendingAboveViewportDelta <= 0.5 {
                    pendingAboveViewportDelta = 0
                    pendingAboveViewportRowID = nil
                }
            }
            #if DEBUG
            if let tracking, TimelineTrace.isEnabled {
                tracking.traceAboveViewportCompensation(
                    source: "rowGeometry",
                    rowID: rowID,
                    delta: delta,
                    beforeY: beforeY,
                    afterY: afterY,
                    movedY: movedY,
                    skipped: abs(movedY) <= 0.5,
                    reason: abs(movedY) <= 0.5 ? "unmoved" : nil
                )
            }
            #endif
            return movedY
        }

        private func documentFrameDidChange() {
            guard !isSyncShifting,
                  let scrollView = enclosingScrollView,
                  let documentView = scrollView.documentView,
                  documentView === observedDocumentView else { return }
            let newHeight = documentView.frame.height
            let clip = scrollView.contentView
            let beforeY = clip.bounds.minY
            let growth = newHeight - lastDocumentHeight
            let clipMinYChange = beforeY - lastClipMinY
            let readerMovement = wheelSinceObservation
            wheelSinceObservation = 0
            lastDocumentHeight = newHeight
            lastClipMinY = beforeY
            // A remainder that this growth did not follow closely is stale: later growth is
            // unrelated (often below the reader) and must not move them.
            if pendingAboveViewportDelta > 0,
               ProcessInfo.processInfo.systemUptime - pendingAboveViewportAt > 0.1 {
                pendingAboveViewportDelta = 0
                pendingAboveViewportRowID = nil
            }
            if pendingAboveViewportDelta > 0.5,
               let tracking,
               !tracking.historyLoadPending,
               !tracking.isRestoringHistory,
               !tracking.isSyncShiftingHistory,
               !tracking.isPinnedToBottom,
               !tracking.isNudging,
               tracking.placementToken == nil,
               tracking.rebuildingStackGeneration == nil,
               growth > 0.5 {
                let pendingShift = min(pendingAboveViewportDelta, growth)
                let pendingRowID = pendingAboveViewportRowID ?? ""
                // One retry: whatever this growth cannot absorb is dropped, not carried on.
                pendingAboveViewportDelta = 0
                pendingAboveViewportRowID = nil
                if pendingShift > 0.5 {
                    isSyncShifting = true
                    defer { isSyncShifting = false }
                    let beforeTrackingOffset = tracking.offset
                    let target = NSRect(origin: NSPoint(x: clip.bounds.minX, y: beforeY + pendingShift), size: clip.bounds.size)
                    clip.scroll(to: clip.constrainBoundsRect(target).origin)
                    scrollView.reflectScrolledClipView(clip)
                    let afterY = clip.bounds.minY
                    lastDocumentHeight = documentView.frame.height
                    lastClipMinY = afterY
                    let movedY = afterY - beforeY
                    if abs(movedY) > 0.5 {
                        let alreadyReported = tracking.offset == afterY && beforeTrackingOffset != afterY
                        tracking.noteAboveViewportCompensation(
                            afterY: afterY,
                            movedY: movedY,
                            alreadyReported: alreadyReported
                        )
                    }
                    #if DEBUG
                    if TimelineTrace.isEnabled {
                        tracking.traceAboveViewportCompensation(
                            source: "documentFrame",
                            rowID: pendingRowID,
                            delta: pendingShift,
                            beforeY: beforeY,
                            afterY: afterY,
                            movedY: movedY,
                            skipped: abs(movedY) <= 0.5,
                            reason: abs(movedY) <= 0.5 ? "unmoved" : nil
                        )
                    }
                    #endif
                }
                return
            }
            guard let tracking, tracking.historyLoadPending else { return }
            guard growth > 1 else { return }
            let shift = HistoryAnchorMath.syncShift(
                historyLoadPending: tracking.historyLoadPending,
                isRestoringHistory: tracking.isRestoringHistory,
                isNudging: tracking.isNudging,
                isPinnedToBottom: tracking.isPinnedToBottom,
                growth: growth,
                clipMinYChange: clipMinYChange,
                readerMovement: readerMovement
            )
            guard shift > 0 else {
                #if DEBUG
                if TimelineTrace.isEnabled {
                    let reason: StaticString
                    if tracking.isRestoringHistory {
                        reason = "restoringHistory"
                    } else if tracking.isNudging {
                        reason = "nudging"
                    } else if tracking.isPinnedToBottom {
                        reason = "pinnedToBottom"
                    } else {
                        reason = "alreadyAnchored"
                    }
                    tracking.traceHistorySyncShift(
                        source: "layout",
                        growth: growth,
                        beforeY: beforeY,
                        afterY: beforeY,
                        movedY: 0,
                        skipped: true,
                        reason: reason
                    )
                }
                #endif
                return
            }
            let wasSyncShifting = tracking.isSyncShiftingHistory
            tracking.isSyncShiftingHistory = true
            isSyncShifting = true
            defer { isSyncShifting = false }
            let target = NSRect(origin: NSPoint(x: clip.bounds.minX, y: beforeY + shift), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scrollView.reflectScrolledClipView(clip)
            let afterY = clip.bounds.minY
            lastDocumentHeight = documentView.frame.height
            lastClipMinY = afterY
            let movedY = afterY - beforeY
            if abs(movedY) > 0.5 {
                tracking.historySyncShift += movedY
                if tracking.isSyncShiftingHistory {
                    tracking.pendingSyncShift += movedY
                }
                tracking.resetDrift()
            } else if !wasSyncShifting {
                tracking.isSyncShiftingHistory = false
            }
            #if DEBUG
            if TimelineTrace.isEnabled {
                tracking.traceHistorySyncShift(
                    source: "layout",
                    growth: growth,
                    beforeY: beforeY,
                    afterY: afterY,
                    movedY: movedY,
                    skipped: abs(movedY) <= 0.5,
                    reason: abs(movedY) <= 0.5 ? "unmoved" : nil
                )
            }
            #endif
        }

        /// AppKit delivers these view callbacks on the main thread.
        func syncTopFade() {
            let enabled = usesTimelineTopFade
            let candidate = enclosingScrollView
            let fade = self.fade
            MainActor.assumeIsolated {
                guard enabled else {
                    fade?.detach()
                    return
                }
                fade?.attach(to: candidate)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        /// Only a probe: never in the way of a click or a cursor update.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeWheelMonitor()
            removeDocumentObserver()
            removeFrontSubscription()
            guard window != nil else {
                let fade = self.fade
                MainActor.assumeIsolated { fade?.detach() }
                return
            }
            onResolve(self)
            syncTopFade()
            let fade = self.fade
            MainActor.assumeIsolated { fade?.relayout() }
            syncDocumentObserver()
            syncFrontSubscription()
            // AppKit local monitors observe input before dispatch and return it unchanged.
            // https://developer.apple.com/documentation/appkit/nsevent/addlocalmonitorforevents(matching:handler:)
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                // Hidden columns stay attached and retain their app-wide monitor.
                // Skip them before hit-testing the whole window for every wheel event.
                guard let self, !isHiddenOrHasHiddenAncestor, let scrollView = enclosingScrollView,
                      event.window === window,
                      let content = window?.contentView, let parent = content.superview else { return event }
                let phase = event.phase
                let momentumPhase = event.momentumPhase
                let routesToTimeline: Bool
                if phase.isEmpty, momentumPhase.isEmpty {
                    let point = parent.convert(event.locationInWindow, from: nil)
                    routesToTimeline = Self.routesVerticalWheel(from: content.hitTest(point), to: scrollView)
                } else {
                    if phase.contains(.mayBegin) || phase.contains(.began) {
                        let point = parent.convert(event.locationInWindow, from: nil)
                        gestureRoutesToTimeline = Self.routesVerticalWheel(from: content.hitTest(point), to: scrollView)
                    }
                    routesToTimeline = gestureRoutesToTimeline
                }
                if let tracking, routesToTimeline || tracking.isTrackpadHeld {
                    tracking.lastWheelEventAt = CACurrentMediaTime()
                    if momentumPhase.isEmpty {
                        if phase.contains(.mayBegin) || phase.contains(.began) || phase.contains(.changed) {
                            tracking.isTrackpadHeld = true
                        } else if phase.contains(.ended) || phase.contains(.cancelled) {
                            tracking.isTrackpadHeld = false
                        }
                    } else {
                        tracking.isTrackpadHeld = false
                    }
                }
                guard routesToTimeline, event.scrollingDeltaY != 0 else { return event }
                // Positive deltas move content down, toward the top. Line-based wheels
                // scroll by the scroll view's line height per unit.
                let points = event.hasPreciseScrollingDeltas
                    ? event.scrollingDeltaY : event.scrollingDeltaY * scrollView.verticalLineScroll
                wheelSinceObservation -= points
                onWheel(-points)
                return event
            }
        }

        private static func routesVerticalWheel(from hit: NSView?, to timeline: NSScrollView) -> Bool {
            var owner = hit?.enclosingScrollView
            while let scroll = owner {
                if scroll === timeline { return true }
                // Horizontal markdown scrollers pass vertical movement to the timeline.
                // A nested vertical viewport keeps its own input, even with hidden bars.
                guard !scroll.hasVerticalScroller, let document = scroll.documentView,
                      document.bounds.height <= scroll.contentView.bounds.height + 1 else { return false }
                owner = scroll.superview?.enclosingScrollView
            }
            return false
        }
    }
}

/// Mask on the timeline `NSScrollView`'s own layer: one gradient band, then a solid body.
/// The compositor applies it as the content moves, so scrolling and streaming do not touch
/// it. A resize, a new scroll view, or a return to the window lays it out again. No color
/// is painted behind the title.
@MainActor
private final class TimelineTopFade {
    private static let maskName = "timelineTopFade"
    private weak var scrollView: NSScrollView?
    private weak var mask: TimelineTopFadeMask?
    /// Restored on detach when this fade is what turned frame posts on.
    private var enabledFramePosts = false

    /// Same scroll view and the same mask is a no-op. A mask we did not create is left in place.
    func attach(to candidate: NSScrollView?) {
        guard let candidate else {
            detach()
            return
        }
        if let mask, scrollView === candidate, (candidate.layer?.mask as AnyObject?) === mask { return }
        detach()
        install(on: candidate)
    }

    /// Window entry and a fresh mount re-read the style. Scroll frames do not get here.
    func relayout() {
        guard let scrollView, let mask, (scrollView.layer?.mask as AnyObject?) === mask else { return }
        mask.layout(in: scrollView)
    }

    func detach() {
        let dying = mask
        let host = scrollView
        let restorePosts = enabledFramePosts
        mask = nil
        scrollView = nil
        enabledFramePosts = false
        dying?.clearObserver()
        guard let host else { return }
        if restorePosts { host.postsFrameChangedNotifications = false }
        guard let dying, (host.layer?.mask as AnyObject?) === dying else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.layer?.mask = nil
        CATransaction.commit()
    }

    private func install(on scrollView: NSScrollView) {
        scrollView.wantsLayer = true
        guard let host = scrollView.layer, host.mask == nil else { return }
        let installed = TimelineTopFadeMask()
        installed.name = Self.maskName
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        host.mask = installed
        bind(mask: installed, to: scrollView)
    }

    private func bind(mask installed: TimelineTopFadeMask, to scrollView: NSScrollView) {
        mask = installed
        self.scrollView = scrollView
        if !scrollView.postsFrameChangedNotifications {
            scrollView.postsFrameChangedNotifications = true
            enabledFramePosts = true
        }
        if installed.observer == nil {
            installed.observer = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: scrollView, queue: .main
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView, let installed = self.mask,
                          self.scrollView === scrollView,
                          (scrollView.layer?.mask as AnyObject?) === installed else { return }
                    installed.layout(in: scrollView)
                }
            }
        }
        installed.layout(in: scrollView)
    }
}

/// Gradient plus solid body. The observer token lives here, so dropping the mask drops the
/// observation with it. The block holds the scroll view weakly.
private final class TimelineTopFadeMask: CALayer {
    let band = CAGradientLayer()
    let body = CALayer()
    var observer: NSObjectProtocol?

    override init() {
        super.init()
        body.backgroundColor = CGColor(gray: 0, alpha: 1)
        addSublayer(band)
        addSublayer(body)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func clearObserver() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    deinit { clearObserver() }

    /// Lays the band against the top edge in both flipped and unflipped scroll views.
    /// A non-zero bounds origin is the mask frame; sublayers sit in the mask's own bounds.
    /// Shorter than the band, the band hangs off the top and the mask clips it, so the
    /// stops stay put instead of squeezing into the view.
    @MainActor
    func layout(in scrollView: NSScrollView) {
        let hostBounds = scrollView.layer?.bounds ?? scrollView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        frame = hostBounds
        masksToBounds = true
        let local = bounds
        let width = local.width
        let height = local.height
        let bandHeight = Chrome.veilHeight
        guard width > 0, height > 0, bandHeight > 0 else {
            band.frame = .zero
            body.frame = .zero
            return
        }
        let flipped = scrollView.isFlipped
        if flipped {
            band.frame = CGRect(x: local.minX, y: local.minY, width: width, height: bandHeight)
            body.frame = CGRect(
                x: local.minX, y: local.minY + bandHeight,
                width: width, height: max(0, height - bandHeight)
            )
            band.startPoint = CGPoint(x: 0.5, y: 0)
            band.endPoint = CGPoint(x: 0.5, y: 1)
        } else {
            band.frame = CGRect(
                x: local.minX, y: local.minY + height - bandHeight,
                width: width, height: bandHeight
            )
            body.frame = CGRect(
                x: local.minX, y: local.minY,
                width: width, height: max(0, height - bandHeight)
            )
            band.startPoint = CGPoint(x: 0.5, y: 1)
            band.endPoint = CGPoint(x: 0.5, y: 0)
        }
        band.colors = Self.bandColors
        band.locations = Self.bandLocations
    }

    private static let clear = CGColor(gray: 0, alpha: 0)
    private static let partial = CGColor(gray: 0, alpha: 0.45)
    private static let opaque = CGColor(gray: 0, alpha: 1)
    private static let bandColors: [CGColor] = [clear, clear, partial, opaque]
    private static var bandLocations: [NSNumber] {
        let midline = Chrome.chromeTopPadding + Chrome.capsuleHeight / 2
        return [0, midline / Chrome.veilHeight, 0.74, 1].map { NSNumber(value: Double($0)) }
    }
}

/// Scroll measurements, built by a plain initializer rather than an inline closure.
/// Deliberately minimal: every stored field is compared every scroll frame, and any
/// write to view state here would re-render the timeline mid-scroll.
private struct ScrollMetrics: Equatable {
    var contentHeight: CGFloat
    var containerHeight: CGFloat
    var distanceFromBottom: CGFloat
    var travel: CGFloat
    /// The viewport's vertical centre in the content: the sign that it moved.
    var centerY: CGFloat
    /// The raw offset, which only a scroll changes; the centre moves with the viewport's height too.
    var offset: CGFloat

    init(geometry: ScrollGeometry) {
        centerY = geometry.visibleRect.midY
        offset = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        containerHeight = geometry.containerSize.height
        let insets = geometry.contentInsets.top + geometry.contentInsets.bottom
        // Never more than the content can actually scroll. While the queue tab folds,
        // the bottom inset shrinks a frame ahead of the filler that keeps a short
        // conversation at the pane's bottom, so the bottom anchor briefly lifts empty
        // space under the chrome; the veil would flash over nothing.
        let excess = max(0, geometry.contentSize.height + insets - geometry.containerSize.height)
        travel = min(max(0, geometry.contentOffset.y + geometry.contentInsets.top), excess)
        if geometry.contentSize.height <= geometry.containerSize.height + 1 {
            distanceFromBottom = 0
        } else {
            // On macOS the safe-area composer already reduces containerSize. Adding
            // its bottom inset again reports a reader at the end as one composer-height
            // away, so scrolling back down never re-enables following. visibleRect also
            // includes the inset; use the content viewport's offset and size instead.
            distanceFromBottom = geometry.contentSize.height
                - geometry.contentOffset.y - geometry.containerSize.height
        }
    }
}

enum TimelineGroup: Identifiable, Equatable {
    case single(TimelineEntry)
    /// A run of tool entries. `startsCollapsed` is true when reply text follows
    /// the run, so past work renders as one tappable summary line above the answer.
    case work(id: String, entries: [TimelineEntry], startsCollapsed: Bool)
    /// The heads a turn sent out (its `.agent` tool calls), in order. Always the last
    /// group of a run and never part of a work run: the heads stay in view as a list of
    /// their own below the turn's steps and replies, whether or not the steps are folded.
    case heads(id: String, entries: [TimelineEntry])

    var id: String {
        switch self {
        case .single(let entry): entry.id
        case .work(let id, _, _): id
        case .heads(let id, _): id
        }
    }

    /// Whether the entry is a head the turn sent out: a tool call of the `.agent` kind.
    @MainActor
    static func isHead(_ entry: TimelineEntry) -> Bool {
        if case .tool(let call) = entry.item.content, call.kind == .agent { return true }
        return false
    }

    /// Whether the entry's picture stands as a row of its own instead of joining the work.
    @MainActor
    static func deliversPicture(_ entry: TimelineEntry) -> Bool {
        entry.kind == .tool && entry.deliversPicture
    }

    @MainActor
    static func build(_ entries: [TimelineEntry], showReasoning: Bool) -> [TimelineGroup] {
        // A work run sitting before the last reply has been moved on from, so it
        // starts collapsed. Kind only, never the text: reading streaming content here made the
        // whole timeline regroup on every token. A reply row is created by its first delta.
        let lastReplyIndex = entries.lastIndex { $0.kind == .assistant }
        var groups: [TimelineGroup] = []
        var work: [TimelineEntry] = []
        var workStart = 0
        var heads: [TimelineEntry] = []

        func flushWork() {
            guard let first = work.first else { return }
            let workEnd = workStart + work.count - 1
            let collapsed = lastReplyIndex.map { $0 > workEnd } ?? false
            groups.append(.work(id: "work-\(first.id)", entries: work, startsCollapsed: collapsed))
            work.removeAll()
        }

        for (index, entry) in entries.enumerated() {
            switch entry.kind {
            case .tool:
                // A head sent out never joins the work run: it goes to the heads list at
                // the end, and the commands around it stay one run.
                if isHead(entry) {
                    heads.append(entry)
                    continue
                }
                if deliversPicture(entry) {
                    flushWork()
                    groups.append(.single(entry))
                    continue
                }
                if let last = work.last, last.turnID != entry.turnID { flushWork() }
                if work.isEmpty { workStart = index }
                work.append(entry)
            case .reasoning:
                // Thinking lives behind the working indicator's chevron, never as a row of its own.
                continue
            default:
                flushWork()
                groups.append(.single(entry))
            }
        }
        flushWork()
        if let first = heads.first {
            groups.append(.heads(id: "heads-\(first.id)", entries: heads))
        }
        return groups
    }
}

/// The finished heads' roster indices in finish order, `earlier` those done before the
/// running turn began (drawn above it), `later` the rest (drawn at the end).
struct HeadPills: Equatable { var earlier: [Int] = []; var later: [Int] = [] }

/// A turn is one block of the timeline from the moment it starts. While it runs, the block
/// shows its prompt, its steps and replies as rows, and the working line; when it ends it
/// folds to its final response plus its file summary, so the chat stays clean, and the
/// chevron re-opens the full steps. One block throughout, so rows arriving and leaving
/// while the turn runs, and the fold at its end, change what the block shows and never
/// which blocks the lazy stack holds: the stack keeps its place through all of it.
/// Entries without a turn render as plain groups.
///
/// Equatable, so a rebuilt timeline can tell an unchanged block from a changed one and
/// skip its row. Entries compare by identity: what a row shows of an entry it observes
/// itself, so the same entry object always means the same row.
enum DisplayBlock: Identifiable, Equatable {
    /// A turn, with its entries in order (thinking and the end marker left out): folded
    /// once it has a summary, running (or ended without its marker) until then.
    /// `showsWorking` is the working line at the end of the running turn.
    case turn(id: String, turnID: UUID, entries: [TimelineEntry], summary: TurnSummary?, showsWorking: Bool)
    /// A plain group, with the facts its row needs from the turn it belongs to: the turn's
    /// summary on the turn's last reply, and whether the turn produced a reply on its end marker.
    case group(TimelineGroup, summary: TurnSummary?, hasReply: Bool)
    /// The working line on its own, for a running turn whose latest entries belong to no
    /// turn. Never built from the entries: the timeline appends it while waiting on a reply.
    case working(turnID: UUID?, liveWork: [TimelineEntry])
    /// The heads still out on the lead's behalf once its turn is over, by their roster
    /// index in the order they went. Never built from the entries: the timeline appends
    /// it while any head works and drops it when the last one reports back.
    case headsWorking(heads: [Int], trailing: Bool)
    case backgroundTasks([String])
    /// Sub-agents at work with no floating panel showing them (panels Off, or the heads
    /// panel hidden). Never built from the entries: the timeline appends it last, so it
    /// stays at the bottom of the stream, and drops it when they stop.
    case helpersWorking

    var id: String {
        switch self {
        case .turn(let id, _, _, _, _): id
        case .group(let group, _, _): group.id
        case .working(let turnID, _): "working-\(turnID?.uuidString ?? "")"
        case .headsWorking(_, let trailing): trailing ? "hydra-heads-working-tail" : "hydra-heads-working"
        case .backgroundTasks: "background-tasks"
        case .helpersWorking: "helpers-working"
        }
    }

    /// The turn the block belongs to, for the revert controls.
    var turnID: UUID? {
        switch self {
        case .turn(_, let turnID, _, _, _): turnID
        case .group(.single(let entry), _, _): entry.turnID
        case .group(.work, _, _), .group(.heads, _, _), .working, .headsWorking, .backgroundTasks, .helpersWorking: nil
        }
    }

    /// Whether the block holds a message the user sent (a turn prompt or a
    /// standalone user message). Only these get rail ticks.
    var hasUserMessage: Bool {
        switch self {
        case .turn(_, _, let entries, _, _): entries.contains { $0.kind == .user }
        case .group(.single(let entry), _, _): entry.kind == .user
        case .group(.work, _, _), .group(.heads, _, _), .working, .headsWorking, .backgroundTasks, .helpersWorking: false
        }
    }

    /// What a build leaves behind besides its blocks: where the last run began. The runs
    /// before it are what an append never touches, so the cache keeps their blocks and
    /// builds the rest again (see `TimelineBlockCache`).
    struct Built {
        var blocks: [DisplayBlock]
        /// How many blocks at the front come from runs before the last one. The synthetic
        /// blocks at the end never count.
        var stableCount: Int
        /// The index of the entry the last run begins with.
        var lastRunStart: Int
    }

    @MainActor
    static func build(_ entries: [TimelineEntry], meta: TimelineMeta, showReasoning: Bool, isRunning: Bool, pills: HeadPills = HeadPills()) -> [DisplayBlock] {
        build(entries, from: 0, keeping: [], meta: meta, showReasoning: showReasoning, isRunning: isRunning, pills: pills).blocks
    }

    /// The blocks for the entries from `start` on, after `kept`: the blocks the entries
    /// before `start` built last time. Building from 0 with nothing kept is the full build.
    @MainActor
    static func build(_ entries: [TimelineEntry], from start: Int, keeping kept: ArraySlice<DisplayBlock>, meta: TimelineMeta, showReasoning: Bool, isRunning: Bool, pills: HeadPills) -> Built {
        // Partition into contiguous runs sharing one turnID (nil groups together), so every
        // turn becomes one block. A run is a range of indices: no entry is copied to find it.
        var runs: [(turnID: UUID?, range: Range<Int>)] = []
        for index in start..<entries.count {
            let turnID = entries[index].turnID
            if let last = runs.last, last.turnID == turnID {
                runs[runs.count - 1].range = last.range.lowerBound..<(index + 1)
            } else {
                runs.append((turnID, index..<(index + 1)))
            }
        }
        // An arriving message is not proof of a final answer. Keep the work container
        // until the turn ends, including before its first tool call and while prose streams.
        let waiting = isRunning
        var blocks = Array(kept)
        blocks.reserveCapacity(kept.count + runs.count + 3)
        var stableCount = blocks.count
        for (index, run) in runs.enumerated() {
            let isLast = index == runs.count - 1
            if isLast { stableCount = blocks.count }
            if let turnID = run.turnID {
                // Thinking lives behind the working line's chevron, never as a row of its own.
                let rows = entries[run.range].filter { $0.kind != .turnEnd && $0.kind != .reasoning }
                let summary = meta.summaryByTurn[turnID]
                let showsWorking = isLast && summary == nil && waiting
                // Named by the turn and the run's first row: a note filed under no turn
                // landing mid-turn splits the turn into two runs, and two blocks under one
                // id left the second, the running tail, undrawn.
                let runID = entries[run.range.lowerBound].id
                blocks.append(.turn(id: turnBlockID(turnID, firstRow: runID), turnID: turnID, entries: rows, summary: summary, showsWorking: showsWorking))
            } else {
                for group in TimelineGroup.build(Array(entries[run.range]), showReasoning: showReasoning) {
                    blocks.append(.group(group, summary: meta.summary(for: group), hasReply: meta.hasReply(for: group)))
                }
            }
        }
        if waiting, !(blocks.last?.carriesWorkingLine ?? false) {
            blocks.append(.working(turnID: entries.last?.turnID, liveWork: []))
        }
        // Pills in finish order; heads done before the running turn began keep their
        // place above it; heads done since it began land at the end, after the turn's
        // live box, when they happen; with no turn running every pill ends the
        // timeline under the untrailed id, so when the next turn starts the same row
        // is simply above it.
        if isRunning, !pills.earlier.isEmpty,
           let running = blocks.lastIndex(where: { block in
               if case .turn(_, _, _, let summary, _) = block { return summary == nil }
               return false
           }), case .turn(_, _, let rows, _, _) = blocks[running], !rows.contains(where: TimelineGroup.isHead) {
            blocks.insert(.headsWorking(heads: pills.earlier, trailing: false), at: running)
        }
        if !pills.later.isEmpty {
            blocks.append(.headsWorking(heads: pills.later, trailing: isRunning))
        }
        return Built(blocks: blocks, stableCount: stableCount, lastRunStart: runs.last?.range.lowerBound ?? start)
    }

    static func turnBlockID(_ turnID: UUID, firstRow: String) -> String { "turn-\(turnID.uuidString)-\(firstRow)" }

    private var carriesWorkingLine: Bool {
        if case .turn(_, _, _, _, true) = self { return true }
        return false
    }
}

/// The last build of the timeline's blocks, with everything that build read. Entries are
/// compared by identity (a pointer each), kind and whether a tool delivers a picture, so a body
/// run that changed none of them gets its blocks back instead of building them again. The
/// key never reads streaming message text. The per-turn meta is the cache's own,
/// built with the blocks. Nothing else reaches the blocks: they are handed straight to
/// the stack, whose rows compare them.
@MainActor
final class TimelineBlockCache {
    /// One cache per open thread, kept across the timeline view being rebuilt, so coming
    /// back to a chat reuses its blocks; the runtime keeps the entries alive so their
    /// identities stay valid.
    @MainActor private static var shared: [UUID: TimelineBlockCache] = [:]
    @MainActor private static var order: [UUID] = []
    @MainActor static func cache(for threadID: UUID) -> TimelineBlockCache {
        if let existing = shared[threadID] {
            order.removeAll { $0 == threadID }
            order.append(threadID)
            return existing
        }
        let created = TimelineBlockCache()
        shared[threadID] = created
        order.append(threadID)
        while order.count > 24 {
            let oldest = order.removeFirst()
            shared.removeValue(forKey: oldest)
        }
        return created
    }

    @MainActor static func removeThread(_ id: UUID) {
        shared.removeValue(forKey: id)
        order.removeAll { $0 == id }
    }

    @MainActor static func removeAll() {
        shared.removeAll()
        order.removeAll()
    }

    private struct Key: Equatable {
        var entries: [ObjectIdentifier]
        var imageEntries: [ObjectIdentifier]
        /// The fold: a turn's block folds the moment its end marker lands. The marker is an
        /// entry of its own, so the identities say so already; the count says so again for
        /// the price of one integer, should a marker ever be written into a row in place.
        var turnEnds: Int
        var isRunning: Bool
        /// The heads' row likewise: it comes and goes as heads start and finish.
        var pills: HeadPills
        var showReasoning: Bool

        /// Whether this key is `old` with entries appended and nothing else changed.
        func extends(_ old: Key) -> Bool {
            entries.count > old.entries.count
                && imageEntries == old.imageEntries
                && isRunning == old.isRunning
                && pills == old.pills
                && showReasoning == old.showReasoning
                && entries.starts(with: old.entries)
        }
    }

    private struct BranchDividerCacheKey: Equatable {
        var blocksRevision: UInt64
        var lastCopiedTurnID: UUID?
        var isLoadingHistory: Bool
    }

    private struct HydraWaitingTurnsKey: Equatable {
        var turnsStructureRevision: UInt64
        var entriesCount: Int
        var visibleTurnIDs: Set<UUID>
        var hydraJobs: [HydraJobRecord]
    }

    struct ResolvedBlocks {
        var blocks: [DisplayBlock] = []
        var outline: [MinimapOutlineBlock] = []
        var outlineIDs: [String] = []
    }

    private struct MentionTargetKey: Equatable {
        let id: UUID
        let title: String
        let createdAt: Date
        let personaIndex: Int?
        let task: String?
        let status: HydraHeadInfo.Status?
    }

    private var key: Key?
    private var built = DisplayBlock.Built(blocks: [], stableCount: 0, lastRunStart: 0)
    private var branchDividerKey: BranchDividerCacheKey?
    private var cachedBranchDivider: BranchDividerPlacement?
    private var builtGeneration: UInt64 = 0
    private var resolvedGeneration: UInt64?
    private var resolvedWaitingTasks: [String] = []
    private var resolvedShowsHelpersWorking = false
    private var resolvedOutgoing: [String] = []
    private var resolved = ResolvedBlocks()
    private var meta = TimelineMeta()
    var turnsWithMultipleEntries: Set<UUID> { meta.turnsWithMultipleEntries }
    private weak var rewindableRuntime: ThreadRuntime?
    private var rewindableRevision: UInt64?
    private var cachedRewindable: Set<UUID> = []
    private var hydraWaitingTurnsKey: HydraWaitingTurnsKey?
    private var cachedHydraWaitingTurns: Set<UUID> = []
    /// The mention list, once per roster of heads: heads come and go far more rarely
    /// than this body runs.
    private var personaHeads: [Int?] = []
    private var personaRoster = false
    private var hasCachedPersonas = false
    private var personas: [HydraPersona] = []
    private var mentionTargetKeys: [MentionTargetKey] = []
    private var hasCachedMentionTargets = false
    private var cachedMentionTargets: [String: HydraMentionTarget] = [:]
    #if DEBUG
    private var tailBuilds = 0
    #endif

    private func matchesKey(
        _ cached: Key,
        entries: [TimelineEntry],
        showReasoning: Bool,
        isRunning: Bool,
        pills: HeadPills
    ) -> Bool {
        guard cached.entries.count == entries.count,
              cached.isRunning == isRunning,
              cached.pills == pills,
              cached.showReasoning == showReasoning else { return false }
        var imageCursor = 0
        let cachedImages = cached.imageEntries
        var turnEnds = 0
        for index in entries.indices {
            let entry = entries[index]
            let identity = ObjectIdentifier(entry)
            if cached.entries[index] != identity { return false }
            if TimelineGroup.deliversPicture(entry) {
                guard imageCursor < cachedImages.count, cachedImages[imageCursor] == identity else { return false }
                imageCursor += 1
            }
            if entry.kind == .turnEnd { turnEnds += 1 }
        }
        return imageCursor == cachedImages.count && turnEnds == cached.turnEnds
    }

    func blocks(for entries: [TimelineEntry], showReasoning: Bool, isRunning: Bool, pills: HeadPills = HeadPills()) -> [DisplayBlock] {
        if let key, matchesKey(key, entries: entries, showReasoning: showReasoning, isRunning: isRunning, pills: pills) {
            return built.blocks
        }
        var identities: [ObjectIdentifier] = []
        identities.reserveCapacity(entries.count)
        var imageEntries: [ObjectIdentifier] = []
        var turnEnds = 0
        for entry in entries {
            let identity = ObjectIdentifier(entry)
            identities.append(identity)
            if TimelineGroup.deliversPicture(entry) { imageEntries.append(identity) }
            if entry.kind == .turnEnd { turnEnds += 1 }
        }
        let wanted = Key(
            entries: identities,
            imageEntries: imageEntries,
            turnEnds: turnEnds,
            isRunning: isRunning,
            pills: pills,
            showReasoning: showReasoning
        )
        if let key, wanted.extends(key),
           let tail = buildTail(entries, appendedFrom: key.entries.count, showReasoning: showReasoning, isRunning: isRunning, pills: pills) {
            built = tail
        } else {
            meta = TimelineMeta.build(entries)
            built = DisplayBlock.build(entries, from: 0, keeping: [], meta: meta, showReasoning: showReasoning, isRunning: isRunning, pills: pills)
        }
        key = wanted
        builtGeneration &+= 1
        return built.blocks
    }

    func resolvedBlocks(
        for entries: [TimelineEntry],
        showReasoning: Bool,
        isRunning: Bool,
        pills: HeadPills = HeadPills(),
        waitingTasks: [String],
        showsHelpersWorking: Bool,
        outgoing: [TimelineEntry] = []
    ) -> ResolvedBlocks {
        let base = blocks(
            for: entries,
            showReasoning: showReasoning,
            isRunning: isRunning,
            pills: pills
        )
        if resolvedGeneration == builtGeneration,
           resolvedWaitingTasks == waitingTasks,
           resolvedShowsHelpersWorking == showsHelpersWorking,
           resolvedOutgoing == outgoing.map(\.id) {
            return resolved
        }
        var full = base
        if !waitingTasks.isEmpty {
            full.append(.backgroundTasks(waitingTasks))
        }
        if showsHelpersWorking {
            full.append(.helpersWorking)
        }
        // Sent, its turn not open yet. The id is the one that turn's block will have. A turn
        // still stopping keeps its working line; redrawing it would hold up the bubble's frame.
        for (index, entry) in outgoing.enumerated() {
            guard let turnID = entry.turnID else { continue }
            full.append(.turn(id: DisplayBlock.turnBlockID(turnID, firstRow: entry.id), turnID: turnID, entries: [entry], summary: nil,
                              showsWorking: !isRunning && index == outgoing.count - 1))
        }
        let outline = full.map { MinimapOutlineBlock(id: $0.id, hasUserMessage: $0.hasUserMessage) }
        let outlineIDs = outline.map(\.id)
        resolved = ResolvedBlocks(blocks: full, outline: outline, outlineIDs: outlineIDs)
        resolvedGeneration = builtGeneration
        resolvedWaitingTasks = waitingTasks
        resolvedShowsHelpersWorking = showsHelpersWorking
        resolvedOutgoing = outgoing.map(\.id)
        return resolved
    }

    func rewindableTurns(for turns: [TurnRecord], revision: UInt64, runtime: ThreadRuntime) -> Set<UUID> {
        if rewindableRuntime === runtime, rewindableRevision == revision {
            return cachedRewindable
        }
        let ids = Set(turns.lazy.map(\.id))
        rewindableRuntime = runtime
        rewindableRevision = revision
        cachedRewindable = ids
        return ids
    }

    func hydraWaitingTurns(
        for jobs: [HydraJobRecord],
        visible: [DisplayBlock],
        entries: [TimelineEntry],
        turnsStructureRevision: UInt64
    ) -> Set<UUID> {
        guard !jobs.isEmpty else {
            hydraWaitingTurnsKey = nil
            cachedHydraWaitingTurns = []
            return []
        }
        let visibleTurnIDs = Set(visible.compactMap(\.turnID))
        let wanted = HydraWaitingTurnsKey(
            turnsStructureRevision: turnsStructureRevision,
            entriesCount: entries.count,
            visibleTurnIDs: visibleTurnIDs,
            hydraJobs: jobs
        )
        if wanted == hydraWaitingTurnsKey {
            return cachedHydraWaitingTurns
        }
        var waiting = Set(jobs.compactMap(\.turnID))
        var remaining = visibleTurnIDs.subtracting(waiting)
        if !remaining.isEmpty {
            for entry in entries {
                guard let turnID = entry.turnID, remaining.remove(turnID) != nil else { continue }
                let date = entry.unobservedItem.date
                if jobs.contains(where: { $0.startedAt <= date && ($0.finishedAt.map { date <= $0 } ?? true) }) {
                    waiting.insert(turnID)
                }
                if remaining.isEmpty { break }
            }
        }
        hydraWaitingTurnsKey = wanted
        cachedHydraWaitingTurns = waiting
        return waiting
    }

    /// Resolves the branch-origin divider placement once per block build: right after
    /// the last block whose `turnID == origin.lastCopiedTurnID`, or `.top` when nil.
    func branchDividerPlacement(
        for origin: ThreadBranchOrigin?,
        in blocks: [DisplayBlock],
        isLoadingHistory: Bool
    ) -> BranchDividerPlacement? {
        guard let origin else { return nil }
        let wanted = BranchDividerCacheKey(
            blocksRevision: builtGeneration,
            lastCopiedTurnID: origin.lastCopiedTurnID,
            isLoadingHistory: isLoadingHistory
        )
        if wanted == branchDividerKey { return cachedBranchDivider }
        let resolved: BranchDividerPlacement?
        if let lastCopiedTurnID = origin.lastCopiedTurnID {
            if let anchor = blocks.last(where: { $0.turnID == lastCopiedTurnID }) {
                resolved = .afterBlock(anchor.id)
            } else if isLoadingHistory {
                resolved = nil
            } else {
                resolved = .top
            }
        } else {
            resolved = .top
        }
        branchDividerKey = wanted
        cachedBranchDivider = resolved
        return resolved
    }

    /// The append fast path: entries arrived and nothing else changed. Every run but the
    /// last is as it was, and so are its blocks: a turn block that is not the last carries
    /// no working line, and a plain group reads nothing beyond its own run. So the last run
    /// and the synthetic blocks after it are built again, over the meta grown by the new
    /// entries, and the rest is kept. Nil when a new end marker folds a kept turn block or
    /// the kept prefix holds a synthetic `.headsWorking` or unfinished `.turn` block;
    /// that build starts over.
    private func buildTail(_ entries: [TimelineEntry], appendedFrom appended: Int, showReasoning: Bool, isRunning: Bool, pills: HeadPills) -> DisplayBlock.Built? {
        if built.blocks[..<built.stableCount].contains(where: { block in
            switch block {
            case .headsWorking, .turn(_, _, _, nil, _): return true
            default: return false
            }
        }) {
            return nil
        }
        var grown = meta
        for entry in entries[appended...] {
            grown.add(entry)
            if entry.kind == .turnEnd, case .turnEnd(let summary) = entry.item.content,
               built.blocks[..<built.stableCount].contains(where: { $0.turnID == summary.turnID }) {
                return nil
            }
        }
        let tail = DisplayBlock.build(entries, from: built.lastRunStart, keeping: built.blocks[..<built.stableCount], meta: grown, showReasoning: showReasoning, isRunning: isRunning, pills: pills)
        #if DEBUG
        // The fast path must be invisible: now and then, hold it against a full build.
        // A difference is a bug in the fast path, not a reason to crash a chat: it is
        // logged, and the full build stands in.
        tailBuilds += 1
        if tailBuilds % 20 == 0 {
            let full = DisplayBlock.build(entries, meta: grown, showReasoning: showReasoning, isRunning: isRunning, pills: pills)
            if tail.blocks != full {
                print("ThreadTimeline: the tail build differed from a full build after \(entries.count) entries")
                return nil
            }
        }
        #endif
        meta = grown
        return tail
    }

    /// The personas the prose may name, by the heads' roster indices, and with `roster`
    /// every name on the roster after them (a head still to be sent out). Memoized on
    /// both, so the list is built when a head comes or goes and not on every pass.
    func mentionPersonas(for heads: [ChatThread], roster: Bool) -> [HydraPersona] {
        if hasCachedPersonas, roster == personaRoster, heads.count == personaHeads.count {
            var matched = true
            for index in heads.indices where heads[index].hydra?.index != personaHeads[index] {
                matched = false
                break
            }
            if matched { return personas }
        }
        var seen = Set<String>()
        personas = heads.compactMap { $0.hydra?.persona }.filter { seen.insert($0.name).inserted }
        if roster {
            personas += HydraRoster.personas.filter { seen.insert($0.name).inserted }
        }
        personaHeads = heads.map { $0.hydra?.index }
        personaRoster = roster
        hasCachedPersonas = true
        return personas
    }

    /// Every head by its persona name, oldest first so a reused name lands on the newest head.
    func mentionTargets(for heads: [ChatThread]) -> [String: HydraMentionTarget] {
        if hasCachedMentionTargets, heads.count == mentionTargetKeys.count {
            var matched = true
            for index in heads.indices {
                let head = heads[index]
                let cached = mentionTargetKeys[index]
                if cached.id != head.id
                    || cached.title != head.title
                    || cached.createdAt != head.createdAt
                    || cached.personaIndex != head.hydra?.index
                    || cached.task != head.hydra?.task
                    || cached.status != head.hydra?.status {
                    matched = false
                    break
                }
            }
            if matched { return cachedMentionTargets }
        }
        var targets: [String: HydraMentionTarget] = [:]
        for head in heads.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let info = head.hydra else { continue }
            targets[info.persona.name] = HydraMentionTarget(threadID: head.id, task: info.task, status: info.status)
        }
        mentionTargetKeys = heads.map {
            MentionTargetKey(
                id: $0.id,
                title: $0.title,
                createdAt: $0.createdAt,
                personaIndex: $0.hydra?.index,
                task: $0.hydra?.task,
                status: $0.hydra?.status
            )
        }
        hasCachedMentionTargets = true
        cachedMentionTargets = targets
        return targets
    }
}

/// Lazy-loading window for the timeline: only the newest groups are materialized, so
/// the number of live views stays bounded even for very long threads.
/// Opening a thread builds and lays out every block in the window before the first
/// frame — the bottom anchor needs the content's full height, and a block costs several
/// milliseconds — so the window opens with a handful, grows to its resting size a beat
/// later, and then a page at a time as the reader scrolls back.
enum TimelineWindow {
    static let firstPaint = 3
    /// The blocks built when a thread opens, landing in one pass above the viewport. Every
    /// block built is laid out in that pass: 24 held a long thread's open for about 200ms,
    /// 12 for half that, and history further up loads by `page` as the reader scrolls.
    static let initial = 12
    /// A page of history has never been measured, so all of it is built the frame it lands,
    /// mid-scroll; a small page keeps that frame short, and the next one follows as the
    /// reader goes on up.
    static let page = 10
    /// The most blocks the eager stack holds while the reader follows the end; past it the
    /// window drops back to `initial`.
    static let eagerLimit = 96
}

enum HistoryAnchorMath {
    static func readerDelta(offsetChange: CGFloat, growth: CGFloat, anchorsBottom: Bool) -> CGFloat {
        if anchorsBottom, growth > 1, abs(offsetChange - growth) < abs(offsetChange) {
            return offsetChange - growth
        }
        return offsetChange
    }

    /// Synchronous shift during AppKit layout when an earlier page grows the document view
    /// during a pending history load without SwiftUI's bottom anchor moving the clip origin.
    static func syncShift(
        historyLoadPending: Bool,
        isRestoringHistory: Bool,
        isNudging: Bool,
        isPinnedToBottom: Bool,
        growth: CGFloat,
        clipMinYChange: CGFloat,
        readerMovement: CGFloat = 0
    ) -> CGFloat {
        guard historyLoadPending,
              !isRestoringHistory,
              !isNudging,
              !isPinnedToBottom,
              growth > 1 else {
            return 0
        }
        // The clip can move by the reader's wheel and the bottom anchor in one interval;
        // only the part the reader did not make tells whether the anchor absorbed growth.
        let anchorMove = clipMinYChange - readerMovement
        if abs(anchorMove - growth) < abs(anchorMove) {
            return 0
        }
        return growth
    }

    /// `viewportFrame` maps content y to `frame.minY + topInset - offset`, so positive `readerDelta`
    /// (increasing `offset`, content moving up) lowers the anchor's expected `minY` to `anchorOffset - readerDelta`.
    static func restoreDelta(anchorMinY: CGFloat, anchorOffset: CGFloat, readerDelta: CGFloat) -> CGFloat {
        anchorMinY - (anchorOffset - readerDelta)
    }
}

/// Per-turn facts computed once per timeline pass, so rows never scan the thread to
/// find their own summary. `kind`, `id` and `turnID` are fixed for a row's lifetime,
/// and finished turn summaries never change, so building this never costs renders
/// while streaming.
struct TimelineMeta {
    var lastAssistantIDByTurn: [UUID: String] = [:]
    var summaryByTurn: [UUID: TurnSummary] = [:]
    var turnsWithReply: Set<UUID> = []
    var firstEntryIDByTurn: [UUID: String] = [:]
    var turnsWithMultipleEntries: Set<UUID> = []

    @MainActor
    static func build(_ entries: [TimelineEntry]) -> TimelineMeta {
        var meta = TimelineMeta()
        for entry in entries { meta.add(entry) }
        return meta
    }

    /// Takes one more entry, in timeline order. Only an end marker's content is read, and
    /// that never changes once written.
    @MainActor
    mutating func add(_ entry: TimelineEntry) {
        if let turnID = entry.turnID {
            if let first = firstEntryIDByTurn[turnID] {
                if first != entry.id { turnsWithMultipleEntries.insert(turnID) }
            } else {
                firstEntryIDByTurn[turnID] = entry.id
            }
        }
        switch entry.kind {
        case .assistant:
            if let turnID = entry.turnID {
                lastAssistantIDByTurn[turnID] = entry.id
                turnsWithReply.insert(turnID)
            }
        case .turnEnd:
            if case .turnEnd(let summary) = entry.item.content {
                summaryByTurn[summary.turnID] = summary
            }
        default:
            break
        }
    }

    /// The turn's summary, shown on the turn's last reply only. A dictionary lookup,
    /// so rows never scan the thread.
    @MainActor
    func summary(for group: TimelineGroup) -> TurnSummary? {
        guard case .single(let entry) = group, entry.kind == .assistant,
              let turnID = entry.turnID, lastAssistantIDByTurn[turnID] == entry.id else { return nil }
        return summaryByTurn[turnID]
    }

    /// Whether a turn-end marker's turn produced a reply; when it did, the duration lives
    /// on the reply's hover line instead.
    @MainActor
    func hasReply(for group: TimelineGroup) -> Bool {
        guard case .single(let entry) = group, entry.kind == .turnEnd, let turnID = entry.turnID else { return false }
        return turnsWithReply.contains(turnID)
    }
}

/// What a row needs from outside its block, as plain values. Rows never read the app
/// model or the runtime's turn list themselves, so a change anywhere else in the app
/// never re-renders them; only a change to these values does.
struct RowContext: Equatable {
    var workingDirectory: String?
    /// Whether the block's turn can be reverted right now.
    var canRewind: Bool
    /// Whether the working line opens with all steps in arrival order.
    var chronological: Bool
    var continuableTurnID: UUID? = nil
    var continuationDisabled = true
    var turnHasOutput = false
}

private struct DisplayBlockView: View, Equatable {
    let block: DisplayBlock
    let runtime: ThreadRuntime
    let context: RowContext

    nonisolated static func == (lhs: DisplayBlockView, rhs: DisplayBlockView) -> Bool {
        lhs.block == rhs.block && lhs.runtime === rhs.runtime && lhs.context == rhs.context
    }

    private static func splitTurnEntries(_ entries: [TimelineEntry]) -> (userEntries: [TimelineEntry], content: [TimelineEntry]) {
        var userEntries: [TimelineEntry] = []
        var content: [TimelineEntry] = []
        content.reserveCapacity(entries.count)
        for entry in entries {
            if entry.kind == .user { userEntries.append(entry) } else { content.append(entry) }
        }
        return (userEntries, content)
    }

    var body: some View {
        switch block {
        case .group(let group, let summary, let hasReply):
            TimelineGroupView(group: group, runtime: runtime, summary: summary, hasReply: hasReply, context: context)
        case .turn(_, let turnID, let entries, let summary, let showsWorking):
            // The fold is a change of what the block shows, in the same frame, with no
            // transition: a fade over a block that can run to thousands of points is a
            // whole-layer composite the renderer may draw as nothing.
            if let summary {
                let split = Self.splitTurnEntries(entries)
                let continueAction: (() -> Void)? = context.continuableTurnID == turnID ? {
                    _ = runtime.sendContinuation(after: turnID, text: AutoContinue.failedTurnContinueMessage, userInitiated: true)
                } : nil
                if let reviewer = HydraReviewTurnCard.reviewer(of: split.userEntries) {
                    HydraReviewTurnCard(
                        runtime: runtime,
                        turnID: turnID,
                        summary: summary,
                        userEntries: split.userEntries,
                        content: split.content,
                        workingDirectory: context.workingDirectory,
                        canUndo: context.canRewind,
                        chronological: context.chronological,
                        continueAction: continueAction,
                        continueDisabled: context.continuationDisabled,
                        turnHasOutput: context.turnHasOutput,
                        reviewer: reviewer
                    )
                    .transition(.identity)
                } else {
                    TurnFinishedBlock(
                        runtime: runtime,
                        turnID: turnID,
                        summary: summary,
                        userEntries: split.userEntries,
                        content: split.content,
                        workingDirectory: context.workingDirectory,
                        canUndo: context.canRewind,
                        chronological: context.chronological,
                        continueAction: continueAction,
                        continueDisabled: context.continuationDisabled,
                        turnHasOutput: context.turnHasOutput
                    )
                    .transition(.identity)
                }
            } else {
                TurnRunningBlock(runtime: runtime, entries: entries, showsWorking: showsWorking, context: context)
                    .transition(.identity)
            }
        case .working(_, let liveWork):
            WorkingBlockView(runtime: runtime, liveWork: liveWork, workingDirectory: context.workingDirectory)
        case .headsWorking(let heads, _):
            HydraHeadsWorkingRow(heads: heads, runtime: runtime)
        case .backgroundTasks(let descriptions):
            BackgroundTasksWorkingRow(descriptions: descriptions)
        case .helpersWorking:
            HelpersWorkingRow(runtime: runtime)
        }
    }
}

/// A running turn keeps every assistant message and tool step in its work container.
/// Only the finished turn chooses a final answer; predicting one from the last tool call
/// lets narration escape the card until another call arrives to take it back.
private struct TurnRunningBlock: View {
    @Environment(\.timelineLiveAppearance) private var liveAppearance
    let runtime: ThreadRuntime
    let entries: [TimelineEntry]
    let showsWorking: Bool
    let context: RowContext
    /// The partition as last built, keyed on identities and picture-delivering tools,
    /// never on streaming message text.
    @State private var groupCache = TurnGroupCache()

    var body: some View {
        var groups = groupCache.groups(for: entries)
        // The heads the turn sent out come last from the build; they render below the
        // steps and replies and above the working line, never inside the working line.
        var heads: TimelineGroup?
        if case .heads? = groups.last {
            heads = groups.removeLast()
        }
        let liveSuperseded = TurnReplyPartition.liveSupersededNarrationIndices(in: entries.map(\.unobservedItem))
        let supersededNarration = Set(liveSuperseded.map { ObjectIdentifier(entries[$0]) })
        var liveWork: [TimelineEntry] = []
        do {
            // Tool steps and superseded pre-tool narration go into the working card. What the
            // agent says, with the heads it sends out in it, is the conversation and stays a
            // row of its own, as do the prompt, a steer, a notice and a plan: behind the card's
            // chevron a lead that was sending out heads read as nothing but "ran commands".
            var rows: [TimelineGroup] = []
            rows.reserveCapacity(groups.count)
            for group in groups {
                switch group {
                case .work(_, let entries, _):
                    liveWork.append(contentsOf: entries)
                case .single(let entry) where supersededNarration.contains(ObjectIdentifier(entry)):
                    liveWork.append(entry)
                default:
                    rows.append(group)
                }
            }
            groups = rows
        }
        // A plain stack: a lazy stack inside a lazy row resolved its own visibility on every
        // scrolled frame for nothing, the row is on screen whole or not at all.
        return VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
            ForEach(groups) { group in
                TurnRow(group: group, runtime: runtime, context: context)
                    .equatable()
                    .transition(liveAppearance ? ThreadTimeline.rowTransition : .identity)
            }
            if let heads {
                TurnRow(group: heads, runtime: runtime, context: context)
                    .equatable()
                    .transition(liveAppearance ? ThreadTimeline.rowTransition : .identity)
            }
            if showsWorking || !liveWork.isEmpty {
                WorkingBlockView(
                    runtime: runtime,
                    liveWork: liveWork,
                    workingDirectory: context.workingDirectory,
                    chronological: context.chronological,
                    earlierEntries: showsWorking ? nil : entries
                )
                    .transition(liveAppearance ? ThreadTimeline.rowTransition : .identity)
            }
        }
    }
}

/// A running turn's last partition, keyed on identities and picture-delivering tools.
/// An object, so handing the groups back is not a state write.
@MainActor
private final class TurnGroupCache {
    private var identities: [ObjectIdentifier] = []
    private var imageEntries: [ObjectIdentifier] = []
    private var groups: [TimelineGroup] = []

    func groups(for entries: [TimelineEntry]) -> [TimelineGroup] {
        var wanted: [ObjectIdentifier] = []
        wanted.reserveCapacity(entries.count)
        var images: [ObjectIdentifier] = []
        for entry in entries {
            let identity = ObjectIdentifier(entry)
            wanted.append(identity)
            if TimelineGroup.deliversPicture(entry) { images.append(identity) }
        }
        if wanted != identities || images != imageEntries {
            groups = TimelineGroup.build(entries, showReasoning: false)
            identities = wanted
            imageEntries = images
        }
        return groups
    }
}

/// One row of a running turn. Equatable, so a new entry re-renders its own row and none
/// of the rows above it.
private struct TurnRow: View, Equatable {
    let group: TimelineGroup
    let runtime: ThreadRuntime
    let context: RowContext

    nonisolated static func == (lhs: TurnRow, rhs: TurnRow) -> Bool {
        lhs.group == rhs.group && lhs.runtime === rhs.runtime && lhs.context == rhs.context
    }

    var body: some View {
        // A running turn has no summary yet and no end marker: nothing for a row to carry
        // from the turn beyond the group itself.
        TimelineGroupView(group: group, runtime: runtime, summary: nil, hasReply: false, context: context)
    }
}

struct TimelineGroupView: View {
    let group: TimelineGroup
    let runtime: ThreadRuntime
    /// The turn's summary, when this group is the turn's last reply.
    let summary: TurnSummary?
    /// Whether the turn produced a reply, for a turn-end marker.
    let hasReply: Bool
    let context: RowContext

    var body: some View {
        switch group {
        case .single(let entry):
            switch entry.kind {
            case .user: UserMessageRow(entry: entry, runtime: runtime, canRevert: context.canRewind, turnHasOutput: context.turnHasOutput)
            case .assistant: AssistantMessageRow(entry: entry, summary: summary, runtime: runtime)
            case .reasoning: EmptyView()
            case .tool: WorkGroup(entries: [entry], runtime: runtime, workingDirectory: context.workingDirectory)
            case .plan: PlanCard(entry: entry, runtime: runtime)
            case .todos: TodoListRow(entry: entry)
            case .notice: NoticeRow(entry: entry)
            case .turnEnd:
                if case .turnEnd(let summary) = entry.item.content {
                    TurnEndRow(
                        summary: summary,
                        hasReply: hasReply,
                        continueAction: context.continuableTurnID == summary.turnID ? {
                            _ = runtime.sendContinuation(after: summary.turnID, text: AutoContinue.failedTurnContinueMessage, userInitiated: true)
                        } : nil,
                        continueDisabled: context.continuationDisabled
                    )
                }
            }
        case .work(_, let entries, let startsCollapsed):
            WorkGroup(entries: entries, runtime: runtime, workingDirectory: context.workingDirectory, startsCollapsed: startsCollapsed)
        case .heads(_, let entries):
            HydraHeadsList(entries: entries, runtime: runtime, workingDirectory: context.workingDirectory)
        }
    }
}

/// The one line a running turn shows: the head panel's progress card, with the task
/// breathing, the stave bar filling with the turn's steps, the time in its pill and the
/// chevron opening the thinking and the run's steps beneath it.
private struct WorkingIndicator: View {
    @Environment(\.timelineLiveAppearance) private var liveAppearance
    let runtime: ThreadRuntime
    let startedAt: Date
    let seed: UInt64
    /// The running turn's thinking. When there is any, a chevron opens it beneath the indicator.
    let thinkingSteps: [ThinkingStep]
    /// The tool run in progress, folded into this line while it runs.
    let liveWork: [TimelineEntry]
    let turnEntries: [TimelineEntry]
    /// The card with the bar; always on.
    let showsCard: Bool
    var finishedAt: Date?
    var chronological = false
    var workingDirectory: String?
    @Environment(\.revealTimelineEnd) private var revealBox
    @Environment(\.timelineBlockID) private var blockID
    @State private var fallbackExpanded = false
    private var isExpanded: Bool {
        get { (turnEntries.first?.turnID).flatMap { revealBox?.presentation.working[$0] } ?? (chronological || fallbackExpanded) }
        nonmutating set {
            if let id = turnEntries.first?.turnID, let revealBox { revealBox.presentation.working[id] = newValue }
            else { fallbackExpanded = newValue }
        }
    }
    @State private var fallbackAllSteps = false
    private var showsAllSteps: Bool {
        get { revealBox?.presentation.disclosures[blockID + "/working/all"] ?? (chronological || fallbackAllSteps) }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[blockID + "/working/all"] = newValue }
            else { fallbackAllSteps = newValue }
        }
    }
    @State private var stepLimit = 60

    /// The one motion for whatever changes on the line: the words, the chevron.
    private static let change = Animation.smooth(duration: 0.3)
    /// The panel's card needs room for the bar; a badge hugging its words would leave the bar no width.
    private static let cardWidth: CGFloat = 380

    var body: some View {
        let isRunning = finishedAt == nil
        let hasTools = liveWork.contains { $0.kind == .tool }
        let quiet = isRunning ? runtime.quietMinutes.map { String(format: Chrome.localized("No response for %d min…"), $0) } : nil
        let fixedLabel: String? = quiet ?? (hasTools ? WorkGroupSummary.text(for: liveWork) : (isRunning ? nil : Chrome.localized("Earlier steps")))
        let canExpand = !thinkingSteps.isEmpty || !liveWork.isEmpty
        VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
            Button {
                guard canExpand else { return }
                revealBox?.disclosure(blockID, isExpanded ? false : finishedAt == nil)
                // Animating this height while pinned to the bottom leaves the scroll offset past
                // the content for a few frames (blank flash, rows under the composer), so it snaps
                // like the finished card.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isExpanded.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        WorkingTitleLabel(
                            fixedLabel: fixedLabel,
                            startedAt: startedAt,
                            seed: seed,
                            isRunning: isRunning,
                            changeAnimation: Self.change
                        )
                        .frame(maxWidth: showsCard ? .infinity : nil, alignment: .leading)
                        HydraElapsedTime(startedAt: startedAt, finishedAt: finishedAt, isRunning: isRunning)
                        // The chevron only once there is something to open: an empty slot
                        // held for it left the time short of the card's edge, as if misaligned.
                        // The card's `canExpand` animation glides the time over when it comes.
                        if canExpand {
                            Image(systemName: "chevron.right")
                                .font(.chat(.caption2, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .transition(.opacity)
                        }
                    }
                    // The bar is the card's; the badge is the line above alone, hugging its words.
                    if showsCard {
                        HydraProgressBar(runtime: runtime, startedAt: startedAt, finishedAt: finishedAt, status: isRunning ? .running : .stopped, tint: Chrome.accent, entries: turnEntries)
                    }
                }
                // The badge is a pill like the others in the column; the card keeps an even
                // 14 on both sides so its bar sits centred.
                .padding(.leading, showsCard ? 14 : TimelineMetrics.pillLeading)
                .padding(.trailing, showsCard ? 14 : TimelineMetrics.pillTrailing)
                .padding(.vertical, showsCard ? 11 : TimelineMetrics.pillVertical)
                .frame(maxWidth: showsCard ? Self.cardWidth : nil)
                // The surface is the label's alone: the steps open as plain rows beneath
                // it, so the card never grows around them.
                .background {
                    RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous)
                        .fill(.quaternary.opacity(0.32))
                }
                .contentShape(RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
                .geometryGroup()
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: canExpand ? Chrome.localized(isExpanded ? "Hide these steps" : "Show these steps") : ""))
            .accessibilityHint(Text(verbatim: canExpand ? Chrome.localized("Shows what the agent is doing") : ""))

            if isExpanded, canExpand {
                // The slices stay lazy until the section opens: while the line is
                // collapsed the per-second tick never copies the steps.
                let hiddenSteps = max(0, thinkingSteps.count + liveWork.count - stepLimit)
                let visibleThinking = thinkingSteps.dropFirst(min(hiddenSteps, thinkingSteps.count))
                let visibleWork = liveWork.dropFirst(max(0, hiddenSteps - thinkingSteps.count))
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    if hiddenSteps > 0 {
                        Button(TurnFinishedBlock.earlierStepsLabel(hidden: hiddenSteps)) {
                            stepLimit += 60
                            if let turnID = turnEntries.first?.turnID { revealBox?.stepLimits[turnID] = stepLimit }
                        }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                    if !thinkingSteps.isEmpty {
                        VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                            ForEach(visibleThinking.indices, id: \.self) { position in
                                let step = visibleThinking[position]
                                MarkdownView(text: step.text, isStreaming: step.isStreaming).equatable()
                            }
                        }
                        .foregroundStyle(.secondary)
                        .environment(\.markdownPointSize, TypeScale.shared.content(12))
                        .environment(\.markdownDimmed, true)
                        .padding(.leading, TimelineMetrics.iconWidth + TimelineMetrics.iconSpacing)
                        .transition(liveAppearance ? .softAppear : .identity)
                    }
                    if !liveWork.isEmpty {
                        WorkSteps(entries: Array(visibleWork), runtime: runtime, workingDirectory: workingDirectory, showsAll: Binding(get: { showsAllSteps }, set: { showsAllSteps = $0 }))
                            .transition(liveAppearance ? .softAppear : .identity)
                    }
                }
            }
        }
        .onChange(of: turnEntries.first?.turnID, initial: true) { _, id in stepLimit = id.flatMap { revealBox?.stepLimits[$0] } ?? 60 }
        .animation(Self.change, value: fixedLabel)
        .animation(Self.change, value: canExpand)
        .font(.chat(.callout))
        .onChange(of: chronological) { _, chronological in
            showsAllSteps = chronological
        }
    }
}

/// Keeps the rotating working-word clock isolated to the title leaf so ticks never
/// re-evaluate `WorkingIndicator`, `WorkGroupSummary`, or `HydraProgressBar`.
private struct WorkingTitleLabel: View {
    @Environment(\.chatColumnVisibility) private var columnVisibility
    let fixedLabel: String?
    let startedAt: Date
    let seed: UInt64
    let isRunning: Bool
    let changeAnimation: Animation

    var body: some View {
#if DEBUG
        if ProbeKnobs.isOff("words"), fixedLabel == nil {
            HydraWorkingTitle(text: "\(WorkingWords.word(seed: seed, elapsedSeconds: 0))…", isRunning: isRunning, alignment: .leading)
        } else if let fixedLabel {
            HydraWorkingTitle(text: fixedLabel, isRunning: isRunning, alignment: .leading)
        } else if columnVisibility.isShown && columnVisibility.isHostWindowVisible {
            TimelineView(.periodic(from: startedAt, by: TimeInterval(WorkingWords.rotateSeconds))) { context in
                let elapsed = Int64(max(0, context.date.timeIntervalSince(startedAt) + 0.1))
                let word = "\(WorkingWords.word(seed: seed, elapsedSeconds: elapsed))…"
                HydraWorkingTitle(text: word, isRunning: isRunning, alignment: .leading)
                    .animation(changeAnimation, value: word)
            }
        } else {
            let elapsed = Int64(max(0, Date.now.timeIntervalSince(startedAt)))
            HydraWorkingTitle(text: "\(WorkingWords.word(seed: seed, elapsedSeconds: elapsed))…", isRunning: isRunning, alignment: .leading)
        }
#else
        if let fixedLabel {
            HydraWorkingTitle(text: fixedLabel, isRunning: isRunning, alignment: .leading)
        } else if columnVisibility.isShown && columnVisibility.isHostWindowVisible {
            TimelineView(.periodic(from: startedAt, by: TimeInterval(WorkingWords.rotateSeconds))) { context in
                let elapsed = Int64(max(0, context.date.timeIntervalSince(startedAt) + 0.1))
                let word = "\(WorkingWords.word(seed: seed, elapsedSeconds: elapsed))…"
                HydraWorkingTitle(text: word, isRunning: isRunning, alignment: .leading)
                    .animation(changeAnimation, value: word)
            }
        } else {
            let elapsed = Int64(max(0, Date.now.timeIntervalSince(startedAt)))
            HydraWorkingTitle(text: "\(WorkingWords.word(seed: seed, elapsedSeconds: elapsed))…", isRunning: isRunning, alignment: .leading)
        }
#endif
    }
}

/// One piece of the running turn's thinking, and whether it is still arriving.
struct ThinkingStep: Equatable {
    var text: String
    var isStreaming: Bool
}

/// Whether the reader has scrolled away from the latest message, shared with the composer that shows the jump button.
@MainActor
@Observable
final class TimelineScrollState {
    var showsJumpButton = false
    private(set) var jumpRequest = 0
    /// The composer area over the timeline changed height (the queued follow-ups tab
    /// opening, a follow-up being queued, an approval card arriving): the viewport lost
    /// that height from its bottom edge. Kept apart from `jumpRequest`, which the reader's
    /// own jump button fires: a growth must never move a reader who scrolled up to read.
    private(set) var areaGrowthRequest = 0
    @ObservationIgnored private var growthPending = false
    @ObservationIgnored private var jumpButtonPending = false

    func jumpToLatest() {
        jumpRequest += 1
    }

    func reset() {
        if showsJumpButton { showsJumpButton = false }
        growthPending = false
        jumpButtonPending = false
    }

    /// Out of the scroll handler, once per run-loop turn: `resolve` is read when the write
    /// lands, so a pin or distance that swung back within the turn writes nothing.
    func settleJumpButton(_ resolve: @escaping @MainActor () -> Bool) {
        guard !jumpButtonPending else { return }
        jumpButtonPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            jumpButtonPending = false
            let shows = resolve()
            guard shows != showsJumpButton else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                showsJumpButton = shows
            }
        }
    }

    /// One request per run-loop turn, so a height that swings within a frame asks once.
    func noteComposerAreaGrowth() {
        guard !growthPending else { return }
        growthPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            growthPending = false
            areaGrowthRequest += 1
        }
    }
}

/// What a row calls as it opens, inside its own animation, so the timeline can follow the
/// opening down to the end of the conversation (see `ThreadTimeline.revealEnd`). A box
/// with an identity, like `PopoverCloseBox`: a bare closure in the environment would tell
/// every row it is out of date on every update of the timeline; the box is made once and
/// only its action is renewed. Outside a timeline it does nothing.
@MainActor
final class TimelineRevealBox: Equatable {
    var presentation = TimelinePresentation()
    var stepLimits: [UUID: Int] {
        get { presentation.stepLimits }
        set { presentation.stepLimits = newValue }
    }
    var disclosure: (String, Bool) -> Void = { _, _ in }
    var action: () -> Void = {}
    /// The reveal for an opening that means "follow the stream" (the working line):
    /// reveals even with the jump button up, where `action` holds back (see `followEnd`).
    var follow: () -> Void = {}

    func unbind() {
        disclosure = { _, _ in }
        action = {}
        follow = {}
    }

    nonisolated static func == (lhs: TimelineRevealBox, rhs: TimelineRevealBox) -> Bool {
        lhs === rhs
    }
}

private struct RevealTimelineEndKey: EnvironmentKey {
    static let defaultValue: TimelineRevealBox? = nil
}

extension EnvironmentValues {
    var revealTimelineEnd: TimelineRevealBox? {
        get { self[RevealTimelineEndKey.self] }
        set { self[RevealTimelineEndKey.self] = newValue }
    }
}

/// The working block's row: the indicator with the running turn's thinking behind its
/// chevron. The timeline appends and drops the block, so this holds no condition of its own
/// and no transition: the row arrives and leaves exactly like every other block. The indicator
/// is one row tall, like a reply, so the reply that takes its line begins where its text was.
private struct WorkingBlockView: View {
    let runtime: ThreadRuntime
    /// The tool run in progress, shown on the working line instead of as a group.
    let liveWork: [TimelineEntry]
    let workingDirectory: String?
    var chronological = false
    /// A previous segment split off by a Hydra note, or a turn without an end marker.
    /// Its prose still belongs in a card, with no live clock or progress animation.
    var earlierEntries: [TimelineEntry]?

    var body: some View {
        let turnEntries = earlierEntries ?? Self.currentTurnEntries(of: runtime)
#if DEBUG
        if ProbeKnobs.isOff("card") {
            EmptyView()
        } else {
            WorkingIndicator(
                runtime: runtime,
                startedAt: earlierEntries?.first?.item.date ?? runtime.turnStartedAt ?? runtime.outgoing.last?.entry.item.date ?? .now,
                seed: WorkingWords.seed(runtime.threadID.uuidString),
                thinkingSteps: [],
                liveWork: liveWork,
                turnEntries: turnEntries,
                showsCard: true,
                finishedAt: earlierEntries?.last?.item.date,
                chronological: chronological,
                workingDirectory: workingDirectory
            )
        }
#else
        WorkingIndicator(
            runtime: runtime,
            startedAt: earlierEntries?.first?.item.date ?? runtime.turnStartedAt ?? runtime.outgoing.last?.entry.item.date ?? .now,
            seed: WorkingWords.seed(runtime.threadID.uuidString),
            thinkingSteps: [],
            liveWork: liveWork,
            turnEntries: turnEntries,
            showsCard: true,
            finishedAt: earlierEntries?.last?.item.date,
            chronological: chronological,
            workingDirectory: workingDirectory
        )
#endif
    }

    /// The running turn's rows in one backward pass from the end, stopping at the previous turn.
    private static func currentTurnEntries(of runtime: ThreadRuntime) -> [TimelineEntry] {
        if !runtime.isRunning, let sent = runtime.outgoing.last { return [sent.entry] }
        guard let turnID = runtime.entries.last.flatMap(\.turnID) else { return [] }
        var rows: [TimelineEntry] = []
        for entry in runtime.entries.reversed() {
            guard let entryTurn = entry.turnID else { continue }
            guard entryTurn == turnID else { break }
            rows.append(entry)
        }
        rows.reverse()
        return rows
    }
}

/// Applies the scroll freeze to the rows from a leaf of its own: the flag lives on the
/// tracking object and only this modifier reads it, so its flips re-render nothing but
/// this node, never the timeline's body.
private struct ScrollFreeze: ViewModifier {
    @Environment(AppModel.self) private var model
    let tracking: TimelineScrollTracking
    let visibility: ChatColumnVisibility

    func body(content: Content) -> some View {
        let frozen = tracking.isReaderScrolling
        // The sidebar's slide moves the rows under a still pointer, and each frame sent the
        // hover through every one of them.
        let isSliding = visibility.isShown && model.sidebar.isSliding
        content
            .allowsHitTesting(!frozen && !isSliding)
            .environment(\.timelineHitTestingFrozen, frozen)
            .onChange(of: frozen) { _, isFrozen in
                if isFrozen {
                    CursorClaims.noteTextFrozen()
                }
            }
    }
}

/// The run of blocks the stack builds, by the ids of its first and last block, so a block
/// arriving at the end or a pill inserted above it never shifts which blocks those are.
/// No last id runs to the end, so a reader following the conversation gets every new block.
private struct MountedWindow: Equatable {
    var lowerID: String
    var upperID: String?

    init(lowerID: String, upperID: String?) {
        self.lowerID = lowerID
        self.upperID = upperID
    }

    init(_ range: Range<Int>, in blocks: [DisplayBlock]) {
        lowerID = blocks[min(range.lowerBound, blocks.count - 1)].id
        upperID = range.upperBound >= blocks.count ? nil : blocks[max(range.lowerBound, range.upperBound - 1)].id
    }

    /// The window over `blocks`, never before `start`. Nil when its first block has left.
    func range(in blocks: [DisplayBlock], start: Int) -> Range<Int>? {
        range(ids: blocks.lazy.map(\.id), start: start)
    }

    func range<Ids: RandomAccessCollection>(ids: Ids, start: Int) -> Range<Int>? where Ids.Element == String, Ids.Index == Int {
        guard let found = ids.firstIndex(of: lowerID) else { return nil }
        let lower = min(ids.count, max(start, found))
        let upper = upperID.flatMap { id in ids[lower...].firstIndex(of: id).map { $0 + 1 } } ?? ids.count
        return lower..<max(lower, upper)
    }
}

@MainActor
private final class TimelineMeasurements {
    private(set) var generation = 0
    var width: CGFloat = 0
    private(set) var frames: [String: CGRect] = [:]
    /// A row's frame in the viewport, from its content frame and the scroll offset: a
    /// geometry callback per row for this fired on every frame of every scroll.
    func viewportFrame(_ id: String, offset: CGFloat) -> CGRect? {
        frames[id]?.offsetBy(dx: 0, dy: Chrome.contentTopInset - offset)
    }
    var blockIDs: [String] = []
    var liveIDs: Set<String> = []
    var liveQuestions: Set<String> = []
    var materializedIDs: Set<String> = []
    private var knownIDs: Set<String>?
    private var knownQuestions: Set<String>?

    func noteArrivals(_ ids: [String], questions: [String]) {
        if knownIDs == nil || blockIDs != ids {
            blockIDs = ids
            let current = Set(ids)
            if let knownIDs { liveIDs.formUnion(current.subtracting(knownIDs)) }
            knownIDs = current
        }
        let questionIDs = Set(questions)
        if let knownQuestions { liveQuestions.formUnion(questionIDs.subtracting(knownQuestions)) }
        knownQuestions = questionIDs
    }

    private var estimatedHeight: CGFloat = 160
    private var frozenEstimates: [String: CGFloat] = [:]
    private var heightTotal: CGFloat = 0
    private var heightCount = 0
    private var revision = 0
    // Cache key avoids O(blocks.count) ID scans between timeline() and updateMountedWindow() on the same revision.
    private var cachedPrefixKey: (revision: Int, count: Int, firstID: String?, lastID: String?)?
    private var cachedPrefix: [CGFloat] = []

    func invalidate(width: CGFloat) {
        estimatedHeight = meanHeight
        generation += 1
        revision += 1
        self.width = width
        frames.removeAll()
        frozenEstimates.removeAll()
        heightTotal = 0
        heightCount = 0
    }

    private var meanHeight: CGFloat {
        guard heightCount > 0 else { return estimatedHeight }
        return min(1600, max(48, heightTotal / CGFloat(heightCount)))
    }

    func restoreFrames(_ restored: [String: CGRect]) {
        frames = restored
        frozenEstimates.removeAll()
        heightTotal = 0
        heightCount = 0
        revision += 1
        for frame in restored.values { accountHeight(frame.height, adding: true) }
    }

    private func accountHeight(_ height: CGFloat, adding: Bool) {
        guard height.isFinite, height > 0 else { return }
        heightTotal += adding ? height : -height
        heightCount += adding ? 1 : -1
        if heightCount == 0 { heightTotal = 0 }
    }

    /// The height the layout assumed for `id` before a new measurement arrives:
    /// its last measured height, or the estimate frozen when `rowHeight`/`prefix` placed it.
    func assumedHeight(_ id: String) -> CGFloat? {
        frames[id]?.height ?? frozenEstimates[id]
    }

    // Estimates stay separate from frames: anchor placement only accepts an actual measurement.
    // Once an unmeasured row receives an estimate, keep that height until the row is measured
    // so meanHeight drift from other rows never shifts top spacers above the viewport.
    func rowHeight(_ id: String) -> CGFloat {
        if let measured = frames[id]?.height { return measured }
        if let frozen = frozenEstimates[id] { return frozen }
        let estimate = meanHeight
        frozenEstimates[id] = estimate
        return estimate
    }

    @discardableResult
    func record(_ id: String, frame: CGRect, generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        let previous = frames[id]?.height
        let changed = previous != frame.height
        frames[id] = frame
        frozenEstimates.removeValue(forKey: id)
        if changed {
            revision += 1
            if let previous { accountHeight(previous, adding: false) }
            accountHeight(frame.height, adding: true)
        }
        return changed
    }

    func height(of blocks: ArraySlice<DisplayBlock>) -> CGFloat {
        blocks.reduce(0) { $0 + rowHeight($1.id) + TimelineMetrics.rowSpacing }
    }

    func prefix(_ blocks: [DisplayBlock]) -> [CGFloat] {
        let key = (revision: revision, count: blocks.count, firstID: blocks.first?.id, lastID: blocks.last?.id)
        if let cachedPrefixKey,
           cachedPrefixKey.revision == key.revision,
           cachedPrefixKey.count == key.count,
           cachedPrefixKey.firstID == key.firstID,
           cachedPrefixKey.lastID == key.lastID {
            return cachedPrefix
        }
        var sums = [CGFloat](repeating: 0, count: blocks.count + 1)
        for index in blocks.indices {
            sums[index + 1] = sums[index] + rowHeight(blocks[index].id) + TimelineMetrics.rowSpacing
        }
        cachedPrefixKey = key
        cachedPrefix = sums
        return sums
    }

    func window(around index: Int, in blocks: [DisplayBlock], start: Int, viewport: CGFloat) -> Range<Int> {
        var lower = index
        var upper = index + 1
        var distance: CGFloat = 0
        while lower > start, distance < viewport {
            lower -= 1
            distance += rowHeight(blocks[lower].id) + TimelineMetrics.rowSpacing
        }
        distance = 0
        while upper < blocks.count, distance < viewport {
            distance += rowHeight(blocks[upper].id) + TimelineMetrics.rowSpacing
            upper += 1
        }
        return lower..<upper
    }

    /// The newest blocks that fill a viewport and a margin above it, using estimates
    /// until those rows report their actual heights.
    func tail(of blocks: [DisplayBlock], start: Int, viewport: CGFloat) -> Range<Int> {
        guard start < blocks.count else { return start..<blocks.count }
        var lower = blocks.count
        var distance: CGFloat = 0
        while lower > start, distance < max(600, viewport) * 2 {
            lower -= 1
            distance += rowHeight(blocks[lower].id) + TimelineMetrics.rowSpacing
        }
        return lower..<blocks.count
    }
}

private struct TimelineLiveAppearanceKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var timelineLiveAppearance: Bool {
        get { self[TimelineLiveAppearanceKey.self] }
        set { self[TimelineLiveAppearanceKey.self] = newValue }
    }
}

struct CachedPromptPreview {
    let source: String
    let preview: String
}

@MainActor
@Observable
final class TimelinePresentation {
    var finished: [UUID: Bool] = [:]
    var working: [UUID: Bool] = [:]
    var prompts: [String: Bool] = [:]
    var stepLimits: [UUID: Int] = [:]
    var disclosures: [String: Bool] = [:]
    @ObservationIgnored var previews: [String: CachedPromptPreview] = [:]
    @ObservationIgnored var anchorID: String?
    @ObservationIgnored var anchorOffset: CGFloat = 0
    @ObservationIgnored var pinned = true
    @ObservationIgnored var windowStartID: String?
    @ObservationIgnored var mountedIDs: [String] = []
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored var width: CGFloat = 0
    @ObservationIgnored var fontSizes: [Int] = []
}

@MainActor
enum TimelinePresentationStore {
    private static var entries: [UUID: TimelinePresentation] = [:]
    private static var order: [UUID] = []

    static func existingEntry(for id: UUID) -> TimelinePresentation? {
        entries[id]
    }

    static func entry(for id: UUID) -> TimelinePresentation {
        order.removeAll { $0 == id }
        order.append(id)
        if let entry = entries[id] { return entry }
        let entry = TimelinePresentation()
        entries[id] = entry
        if order.count > 32 { entries.removeValue(forKey: order.removeFirst()) }
        return entry
    }

    static func remove(_ id: UUID) {
        entries.removeValue(forKey: id)
        order.removeAll { $0 == id }
    }
}

private struct TimelineBlockIDKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    var timelineBlockID: String {
        get { self[TimelineBlockIDKey.self] }
        set { self[TimelineBlockIDKey.self] = newValue }
    }
}


/// Isolates `ChatThread` unread-state observation from `ThreadTimeline.body`.
private struct ThreadResultReadObserver: View {
    let model: AppModel
    let threadID: UUID

    var body: some View {
        let thread = model.thread(threadID)
        ThreadResultReadProbe(
            model: model,
            threadID: threadID,
            revision: thread?.unreadRevision,
            hasUnread: thread?.hasUnread == true
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Marks a result read once its conversation is on screen. A dot only exists for a finished
/// result, so opening the thread is reading it: nothing about the runtime (history still
/// loading, background work) holds it back. AppKit visibleRect only accounts for clipping;
/// window occlusion and hidden ancestors are checked too, so a result that lands while the
/// window is hidden stays unread.
/// Source: developer.apple.com/documentation/appkit/nsview/visiblerect
struct ThreadResultReadProbe: NSViewRepresentable {
    let model: AppModel
    let threadID: UUID
    let revision: UUID?
    let hasUnread: Bool

    func makeNSView(context: Context) -> ResultView { ResultView() }

    func updateNSView(_ view: ResultView, context: Context) {
        view.configure(model: model, threadID: threadID, revision: revision, hasUnread: hasUnread)
        model.threadViewVisibility[view.registrationID] = (threadID, { [weak view] in
            view?.isReadableWindow == true
        })
        view.scheduleRead()
    }

    static func dismantleNSView(_ view: ResultView, coordinator: ()) {
        view.model?.threadViewVisibility[view.registrationID] = nil
        view.invalidate()
        view.model = nil
    }

    final class ResultView: NSView {
        let registrationID = UUID()
        weak var model: AppModel?
        var threadID: UUID?
        var revision: UUID?
        var hasUnread = false
        private var generation = 0
        private var pendingRead: DispatchWorkItem?
        private var attemptsRemaining = 8
        private var invalidated = false
        private var observers: [any NSObjectProtocol] = []

        func configure(model: AppModel, threadID: UUID, revision: UUID?, hasUnread: Bool) {
            if self.model !== model || self.threadID != threadID || self.revision != revision
                || self.hasUnread != hasUnread {
                cancelRead()
                attemptsRemaining = 8
            }
            self.model = model
            self.threadID = threadID
            self.revision = revision
            self.hasUnread = hasUnread
        }

        var isReadableWindow: Bool {
            // Non-clipping NSViews can report visible space outside even zero-sized bounds.
            guard !invalidated, superview != nil, let window,
                  (NSApp.isActive && !NSApp.isHidden) || (window.isNonActivatingFloatingPanel && window.isVisible),
                  window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible),
                  !isHiddenOrHasHiddenAncestor,
                  !visibleRect.intersection(bounds).isEmpty else { return false }
            return true
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let center = NotificationCenter.default
            for name in [NSApplication.didBecomeActiveNotification,
                         NSApplication.didUnhideNotification,
                         NSApplication.didResignActiveNotification,
                         NSApplication.didHideNotification,
                         NSWindow.didBecomeKeyNotification,
                         NSWindow.didChangeOcclusionStateNotification,
                         NSWindow.didDeminiaturizeNotification,
                         NSWindow.didMiniaturizeNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                    let changedWindowID = (notification.object as? NSWindow).map(ObjectIdentifier.init)
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if let changedWindowID, changedWindowID != self.window.map(ObjectIdentifier.init) { return }
                        let nonActivatingVisible = self.window?.isNonActivatingFloatingPanel == true
                            && self.window?.isVisible == true
                        if (!nonActivatingVisible && (!NSApp.isActive || NSApp.isHidden))
                            || self.window?.isMiniaturized == true {
                            self.cancelRead()
                        } else {
                            self.scheduleRead(restart: true)
                        }
                    }
                })
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func invalidate() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            invalidated = true
            cancelRead()
        }

        private func cancelRead() {
            generation += 1
            pendingRead?.cancel()
            pendingRead = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            cancelRead()
            scheduleRead(restart: true)
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if superview == nil { cancelRead() }
            else { scheduleRead(restart: true) }
        }

        override func viewDidHide() {
            super.viewDidHide()
            cancelRead()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleRead(restart: true)
        }

        override func layout() {
            super.layout()
            scheduleRead()
        }

        func scheduleRead(restart: Bool = false) {
            guard !invalidated, hasUnread, window != nil, superview != nil, !isHiddenOrHasHiddenAncestor else { return }
            // Updates and layout merge into the existing chain without moving its deadline.
            guard pendingRead == nil else { return }
            if restart { attemptsRemaining = 8 }
            if attemptsRemaining == 0 {
                // After the bounded retries, a real layout/visibility event can still read.
                guard isReadableWindow else { return }
                attemptsRemaining = 1
            }
            enqueueRead(after: 0)
        }

        private func enqueueRead(after delay: TimeInterval) {
            let expectedGeneration = generation
            let expectedRevision = revision
            let expectedThreadID = threadID
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.invalidated, self.generation == expectedGeneration else { return }
                self.pendingRead = nil
                guard self.hasUnread, let id = expectedThreadID,
                      self.threadID == id, self.revision == expectedRevision,
                      let current = self.model?.thread(id), current.hasUnread,
                      current.unreadRevision == expectedRevision else {
                    self.cancelRead()
                    return
                }
                if self.isReadableWindow {
                    self.model?.markRead(id, revision: expectedRevision)
                    self.hasUnread = false
                    self.cancelRead()
                    return
                }
                self.attemptsRemaining -= 1
                guard self.attemptsRemaining > 0, self.window != nil, self.superview != nil, !self.isHiddenOrHasHiddenAncestor else { return }
                self.enqueueRead(after: 0.25)
            }
            pendingRead = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}

/// Holds the first block a cold switch mounted, outside SwiftUI's observation.
private final class ColdStartBox {
    var id: String?
    /// The column was hidden before its first-frame slice expanded; it expands when shown.
    var expansionDeferred = false
}
