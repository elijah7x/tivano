import AppKit
import SwiftUI

enum SidebarPresentation: Equatable {
    case standard, tray
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WindowLiveResize.self) private var liveResize: WindowLiveResize?
    @Environment(\.sidebarVisibility) private var sidebarVisibility
    /// Shown from the chat's Threads button while the sidebar is hidden: the same list in a
    /// popover, without the window buttons' clearance or the window-dragging background, and
    /// picking a thread closes it.
    var inPopover = false
    var dismiss: (() -> Void)? = nil
    var presentation: SidebarPresentation = .standard

    @State private var search = ""
    @State private var popoverBodyMatchedIDs: Set<UUID> = []
    @State private var popoverIndexRevision: UInt64 = 0

    private struct PopoverSearchTaskKey: Equatable {
        var threadsRevision: UInt64 = 0
        var projectsRevision: UInt64 = 0
        var indexRevision: UInt64 = 0
        var query: String = ""
    }
    @State private var renaming: ChatThread?
    @State private var renameText = ""
    /// The thread whose delete popover is open, by id: the popover's binding compares two
    /// UUIDs and never reaches into a thread snapshot that may since have changed hands.
    @State private var pendingProjectDeletionID: UUID?
    /// Whether the removal was asked from the shelf popover: during a search a shelved
    /// project has a row both there and in the results, and only one may hang the question.
    @State private var pendingProjectDeletionInShelf = false
    @State private var confirmedProjectDeletion: ConfirmedProjectDeletion?
    @State private var isProjectDeletePopoverShown = false
    @State private var pendingDeletionID: UUID?
    /// The thread whose archive question is open, by id, the same way.
    @State private var pendingArchiveID: UUID?
    /// A delete the popover confirmed, carried out once the popover has closed (see
    /// `confirmDeletion` and `deletePopover`).
    @State private var confirmedDeletion: ConfirmedDeletion?
    /// Whether a delete popover's content is on screen, from its appearance to its
    /// disappearance: a confirmed delete waits for it to go. One flag serves every row,
    /// since only one delete popover is ever open.
    @State private var isDeletePopoverShown = false
    /// Anchors kept mounted until each popover's `onDisappear` runs, so closing a popover
    /// never tears down its binding while the dismissal animation is still in flight.
    @State private var mountedDeletePopoverIDs: Set<UUID> = []
    @State private var mountedRenamePopoverIDs: Set<UUID> = []
    @State private var mountedArchivePopoverIDs: Set<UUID> = []
    @State private var mountedProjectDeletePopoverKeys: Set<ProjectDeletePopoverKey> = []
    @State private var mountedHeadRenameTargets: [UUID: ChatThread] = [:]
    @State private var mountedHeadDeleteTargets: [UUID: ChatThread] = [:]
    /// Carries context-menu intents (rename, delete) outside any row's @State, so an AppKit
    /// menu's callbacks never retain a row's state storage. The menu posts a value-type
    /// request here (holding this box weakly); the list takes it up below.
    @State private var menuRequests = SidebarMenuRequests()
    /// The live reorder, exactly the queue's: the grabbed row follows the pointer, its
    /// helpers with it, and neighbours slide across as its centre passes theirs.
    @State private var drag = RowDrag<UUID>()
    @State private var projectDrag = RowDrag<UUID>()
    /// Every row's height by its item id. A thread's slot is its own row plus the helper
    /// rows under it, so a dragged row crosses a neighbour with helpers in one go. Kept out
    /// of observation like the frames below: every row reports its height as the list lays
    /// out, and only a drag ever reads them, so a report must not re-run the list.
    @State private var rowHeights = RowHeights()
    /// Every open thread row's frame in the list, by thread id, for the one drag gesture
    /// below to find the row under the pointer at the grab. Kept out of observation like
    /// the heights: the rows report as they lay out, only a grab reads them.
    @State private var rowFrames = SidebarRowFrames()
    @State private var projectFrames = SidebarRowFrames()
    /// The grabbed row's peers and their slot heights, taken once at the grab and again
    /// after each swap, so a pointer move never rebuilds the list to find them.
    @State private var dragPeers: DragPeers?
    @State private var projectDragPeers: DragPeers?
    /// The built list, kept while its inputs stand (see `SidebarItemCache`): a render
    /// that changed no thread, project or setting hands back the same items.
    @State private var itemCache = SidebarItemCache()
    @State private var focusExpiry = FocusExpiryScheduler()
    @State private var isShelfPresented = false
    /// Read only when the shelf popover opens; a plain box, so resizing the window does not
    /// re-render the sidebar for a value nothing on screen shows.
    @State private var sidebarHeight = SidebarHeightBox()
    @State private var shelfRevealThreadID: UUID?
    /// While the list scrolls its rows take no hover and no clicks, the way the timeline's
    /// do: a click cannot land on a moving row anyway, and skipping the hover states keeps
    /// a scroll at one layout pass per frame. Kept in an `ObservedValue<Bool>` cell inside
    /// `SidebarScrollState` and read only by `SidebarScrollHitTesting`, so starting or
    /// settling a scroll never invalidates `SidebarView.body`.
    @State private var scrollState = SidebarScrollState()
    @State private var magnifier = SidebarMagnifier()

    private var query: String {
        search.trimmed
    }

    private var isMagnifierBlockedOutsideScroll: Bool {
        drag.id != nil
            || projectDrag.id != nil
            || reduceMotion
            || liveResize?.isActive == true
    }

    /// Off while the list scrolls or anything above blocks it; kept in `scrollState`, so
    /// reading it from a hover never ties `body` to the scroll freeze.
    private var isMagnifierDisabled: Bool {
        scrollState.isMagnifierDisabled
    }

    /// The list's own coordinate space: the rows report their frames in it and the drag
    /// gesture reads its locations in it, whatever the scroll position.
    private nonisolated static let listSpace = "sidebar-list"
    private nonisolated static let listTopInset: CGFloat = 0

    var body: some View {
        // Where every thread sits, worked out once per pass: the grouping and the list below
        // are rebuilt only when this generation advances, not on every field change of every thread.
        let placements: UInt64 = threadPlacements
        let liveThreads: [ChatThread] = placementCache.liveThreads
        let helpers: [UUID: [ChatThread]] = helpersByParent(placements: placements, liveThreads: liveThreads)
        let expandedProjectsRevision: UInt64 = itemCache.expandedProjectsRevision(for: model)
        let shelved: [Project] = model.projects.filter(\.isShelved)
        let trafficLightTopPadding: CGFloat = Chrome.trafficLightTop - (Chrome.capsuleHeight - Chrome.trafficLightDiameter) / 2
        let headerLeadingPadding: CGFloat = inPopover ? Chrome.listInset : Chrome.listInset + Chrome.rowHorizontalPadding
        let headerTrailingPadding: CGFloat = inPopover
            ? Chrome.listInset
            : Chrome.listInset + Chrome.rowHorizontalPadding - (Chrome.capsuleHeight - SidebarHeaderLayout.glyphWidth) / 2
        let headerTopPadding: CGFloat = presentation == .tray ? 14 : (inPopover ? 12 : 14)
        VStack(alignment: .leading, spacing: 0) {
            if !inPopover, presentation == .standard {
                HStack {
                    Spacer(minLength: 88)
                    SidebarToggleButton(inSidebar: true)
                }
                .padding(.trailing, Chrome.chromeHorizontalPadding)
                .frame(height: Chrome.capsuleHeight)
                .padding(.top, trafficLightTopPadding)
            }

            if !inPopover && model.settings.showsPortholeNow {
                SidebarPorthole()
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.top, 6)
                    .transition(.opacity)
            }

            HStack(spacing: 6) {
                if inPopover, presentation == .standard {
                    SidebarSearchField(
                        text: $search,
                        prompt: Chrome.localized("Search threads"),
                        onSubmit: {
                            if let first = searchResults(helpers: buildHelpersByParent(from: placementCache.liveThreads(for: model))).first?.threads.first {
                                model.openThread(first.id)
                            }
                        },
                        onMove: { (delta: Int) in moveSearchSelection(by: delta, helpers: buildHelpersByParent(from: placementCache.liveThreads(for: model))) }
                    )
                } else {
                    let newThreadHelp: String = Chrome.localized("New thread")
                    let isActivityView: Bool = model.settings.sidebarActivityView
                    let activityHelp: String = isActivityView ? "Show all threads" : "Focus on last 24 hours"
                    let activityValue: String = Chrome.localized(isActivityView ? "On" : "Off")
                    Text(verbatim: Chrome.localized("Thread list"))
                        .font(.ui(.body, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText.opacity(0.85))
                    Spacer()
                    SidebarHeaderButton(asset: "new-thread", help: newThreadHelp) {
                        model.newThread()
                    }
                    ChromeIconButton(
                        symbol: "asset:today-ring",
                        isActive: isActivityView,
                        prominent: true,
                        glyphSize: SidebarHeaderLayout.glyphWidth,
                        help: activityHelp
                    ) {
                        holdRowFramesForSlide()
                        withAnimation(Chrome.panelSlide) { model.settings.sidebarActivityView.toggle() }
                    }
                    .accessibilityValue(Text(verbatim: activityValue))
                    SidebarHeaderButton(symbol: "magnifyingglass", weight: .medium, help: "Search threads") {
                        model.isCommandPalettePresented = true
                    }
                    if presentation == .tray {
                        SidebarToggleButton(inSidebar: true)
                    }
                }
            }
            .padding(.leading, headerLeadingPadding)
            .padding(.trailing, headerTrailingPadding)
            .padding(.top, headerTopPadding)

            WorkspaceSidebarRow(inPopover: inPopover, dismiss: dismiss)

            ScrollViewReader { (proxy: ScrollViewProxy) in
                ScrollView(.vertical) {
                    let items: [SidebarItem] = query.isEmpty ? listItems(placements: placements, helpers: helpers, liveThreads: liveThreads) : []
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if query.isEmpty {
                            ForEach(items) { (item: SidebarItem) in
                                itemView(item)
                                    .transition(rowTransition(item))
                            }
                        } else {
                            searchList()
                        }
                    }
                    .modifier(SidebarScrollHitTesting(isScrolling: scrollState.isScrolling))
                    // Adding or deleting a visible row opens and closes its space with the same motion as every other row.
                    .animation(Chrome.panelSlide, value: items.count)
                    .animation(Chrome.panelSlide, value: expandedProjectsRevision)
                    .onChange(of: items.count) { (oldCount: Int, newCount: Int) in
                        if oldCount > 0, newCount > 0, query.isEmpty, drag.id == nil, projectDrag.id == nil {
                            holdRowFramesForSlide()
                        }
                    }
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.top, Self.listTopInset)
                    .padding(.bottom, 8)
                    .onContinuousHover(coordinateSpace: .named(Self.listSpace)) { (phase: HoverPhase) in
                        switch phase {
                        case .active(let location):
                            updateMagnifier(at: location)
                        case .ended:
                            magnifier.reset()
                        }
                    }
                    .coordinateSpace(name: Self.listSpace)
                    .pointerStyle(drag.id != nil || projectDrag.id != nil ? .grabActive : .default)
                    // One drag gesture for the whole list, ahead of every row's own click: the
                    // row under the pointer at the grab is the one that moves (a helper
                    // row reports no frame, so a drag from one goes nowhere), and a
                    // plain click still reaches the row. Off while searching: nothing to reorder.
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.listSpace))
                            .onChanged { (value: DragGesture.Value) in
                                SidebarCuePeekController.shared.interruptAndHide()
                                if rowFrames.isHoldingFrames || projectFrames.isHoldingFrames {
                                    endRowFrameHold()
                                }
                                if let id = projectDrag.id {
                                    projectDragChanged(id, translation: value.translation.height)
                                } else if drag.id == nil, rowFrames.row(at: value.startLocation) == nil,
                                          let id = projectFrames.row(at: value.startLocation) {
                                    projectDragChanged(id, translation: value.translation.height)
                                } else {
                                    guard let id = drag.id ?? rowFrames.row(at: value.startLocation) else { return }
                                    dragChanged(id, translation: value.translation.height)
                                }
                            }
                            .onEnded { (_: DragGesture.Value) in
                                dragEnded()
                                projectDragEnded()
                            },
                        isEnabled: query.isEmpty && !model.settings.sidebarActivityView
                    )
                }
                .scrollIndicators(.never)
                .onScrollPhaseChange { (_: ScrollPhase, phase: ScrollPhase) in
                    if phase == .idle {
                        scrollState.finishScroll(magnifier: magnifier)
                    } else {
                        noteListScroll()
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self, of: { (geometry: ScrollGeometry) -> CGFloat in geometry.contentOffset.y }) { (old: CGFloat, new: CGFloat) in
                    if old != new { noteListScroll() }
                }
                // A thread that has just moved to another project is brought into view, so the
                // list shows where it landed instead of only closing up where it was.
                .onChange(of: model.sidebarRevealThreadID) { (_: UUID?, reveal: UUID?) in
                    guard let reveal else { return }
                    model.sidebarRevealThreadID = nil
                    guard let thread = model.thread(reveal) else { return }
                    // A shelved project's threads live in the shelf popover, not the list.
                    if let project = model.project(thread.projectID), project.isShelved {
                        model.updateProject(project.id) { $0.isExpanded = true }
                        shelfRevealThreadID = reveal
                        isShelfPresented = true
                        return
                    }
                    withAnimation(Chrome.panelSlide) {
                        proxy.scrollTo(SidebarItem.id(for: thread), anchor: .center)
                    }
                }
                // The shortcut's question lands on the thread's own row when one is in the list
                // or the open shelf popover, and archives directly otherwise.
                .onChange(of: inPopover ? nil : model.archiveRequest) { (_: AppModel.ArchiveRequest?, request: AppModel.ArchiveRequest?) in
                    guard let request else { return }
                    model.archiveRequest = nil
                    guard let thread = model.thread(request.threadID) else { return }
                    if isShelfPresented,
                       let project = model.project(thread.projectID), project.isShelved,
                       model.threads(in: project).contains(where: { $0.id == thread.id }) {
                        if !project.isExpanded {
                            model.updateProject(project.id) { $0.isExpanded = true }
                        }
                        shelfRevealThreadID = thread.id
                        pendingArchiveID = thread.id
                        return
                    }
                    if let rowID = archiveQuestionRowID(for: thread, placements: placements, helpers: helpers, liveThreads: liveThreads) {
                        withAnimation(Chrome.panelSlide) { proxy.scrollTo(rowID, anchor: .center) }
                        pendingArchiveID = thread.id
                    } else {
                        holdRowFramesForSlide()
                        withAnimation(Chrome.panelSlide) { model.archive(thread.id) }
                    }
                }
                .onChange(of: projectDrag.id) { (old: UUID?, new: UUID?) in
                    guard let old, new == nil else { return }
                    withAnimation(Chrome.panelSlide) {
                        proxy.scrollTo("project-\(old)", anchor: .center)
                    }
                }
            }

            if !shelved.isEmpty {
                shelfRow(count: shelved.count)
                    .padding(.horizontal, Chrome.listInset)
                    .padding(.bottom, 12)
            }
        }
        .environment(\.sidebarVisibility, inPopover ? .alwaysShown : sidebarVisibility)
        .animation(Chrome.panelSlide, value: model.settings.showsPortholeNow)
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self, of: { (proxy: GeometryProxy) -> CGFloat in proxy.size.height }) { (height: CGFloat) in sidebarHeight.value = height }
        .onChange(of: isMagnifierBlockedOutsideScroll, initial: true) { (_: Bool, blocked: Bool) in
            scrollState.setBlockedOutsideScroll(blocked, magnifier: magnifier)
        }
        .onChange(of: query.isEmpty) { (_: Bool, isEmpty: Bool) in
            if !isEmpty { magnifier.reset() }
        }
        .modifier(SlideHoldReaction(
            currentFocus: model.settings.sidebarActivityView,
            expandedProjectsRevision: expandedProjectsRevision,
            isReordering: drag.id != nil || projectDrag.id != nil,
            hold: holdRowFramesForSlide
        ))
        .onChange(of: shelved.isEmpty) { (_: Bool, isEmpty: Bool) in
            if isEmpty { isShelfPresented = false }
        }
        .background { if !inPopover { WindowDragArea() } }
        .onChange(of: model.projectDeletionRequest) { (_: UUID?, id: UUID?) in
            guard let id else { return }
            model.projectDeletionRequest = nil
            guard let project = model.project(id) else { return }
            pendingProjectDeletionInShelf = isShelfPresented && project.isShelved
            pendingProjectDeletionID = id
        }
        // Read only in the popover: the list itself has no reason to re-render on selection.
        .onChange(of: inPopover ? model.selectedThreadID : nil) { if inPopover && !isShelfPresented { dismiss?() } }
        .onChange(of: menuRequests.rename) { (_: ChatThread?, thread: ChatThread?) in
            guard let thread else { return }
            menuRequests.rename = nil
            renameText = thread.title
            renaming = thread
        }
        .onChange(of: menuRequests.delete) { (_: ChatThread?, thread: ChatThread?) in
            guard let thread else { return }
            menuRequests.delete = nil
            if model.settings.confirmBeforeDeleting {
                pendingDeletionID = thread.id
            } else {
                model.delete(thread.id)
            }
        }
        .task(id: popoverSearchTaskKey) { await searchPopoverBodies() }
        .onReceive(NotificationCenter.default.publisher(for: ThreadSearchIndex.didUpdateNotification)) { _ in
            guard inPopover, presentation == .standard,
                  !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            popoverIndexRevision = ThreadSearchIndex.shared.revision
        }
    }

    /// The popover search's matches inside the messages, asked of the index a beat after typing.
    private func searchPopoverBodies() async {
        let trimmed = popoverSearchTaskKey.query
        guard !trimmed.isEmpty else {
            if !popoverBodyMatchedIDs.isEmpty {
                popoverBodyMatchedIDs = []
            }
            return
        }
        let scope = popoverSearchScopeIDs(helpers: buildHelpersByParent(from: placementCache.liveThreads(for: model)))
        guard !scope.isEmpty else {
            if !popoverBodyMatchedIDs.isEmpty {
                popoverBodyMatchedIDs = []
            }
            return
        }
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled else { return }
        let result = await ThreadSearchIndex.shared.search(
            query: trimmed,
            scopeIDs: scope,
            limit: max(scope.count, 1),
            snippetLimit: 0
        )
        guard !Task.isCancelled else { return }
        popoverBodyMatchedIDs = Set(result.orderedIDs)
    }

    private struct ProjectDeletePopoverKey: Hashable {
        let projectID: UUID
        let inShelf: Bool
    }

    /// Delete, rename and archive popovers mounted only on the active row, as a background
    /// with the row's exact bounds so the row's own identity never changes. Each anchor
    /// stays mounted until the popover's `onDisappear` runs (see `confirmDeletion`), so
    /// dismissal never reads a binding on a torn-down view.
    @ViewBuilder
    private func threadPopoverAnchors(for thread: ChatThread) -> some View {
        let threadID = thread.id
        if pendingDeletionID == threadID || mountedDeletePopoverIDs.contains(threadID) {
            DeferredPopoverAnchor(
                isRequested: pendingDeletionID == threadID,
                arrowEdge: .trailing,
                onDismissRequest: { if pendingDeletionID == threadID { pendingDeletionID = nil } },
                onAppear: {
                    mountedDeletePopoverIDs.insert(threadID)
                    isDeletePopoverShown = true
                },
                onDisappear: {
                    mountedDeletePopoverIDs.remove(threadID)
                    isDeletePopoverShown = false
                    carryOutConfirmedDeletion()
                }
            ) {
                DeleteThreadPopover(thread: model.thread(threadID) ?? thread) { removeWorktree in
                    confirmDeletion(of: threadID, removeWorktree: removeWorktree)
                }
            }
        }
        if renaming?.id == threadID || mountedRenamePopoverIDs.contains(threadID) {
            DeferredPopoverAnchor(
                isRequested: renaming?.id == threadID,
                arrowEdge: .bottom,
                onDismissRequest: { if renaming?.id == threadID { renaming = nil } },
                onAppear: { mountedRenamePopoverIDs.insert(threadID) },
                onDisappear: { mountedRenamePopoverIDs.remove(threadID) }
            ) {
                RenameThreadPopover(
                    title: renameText,
                    onRename: { model.rename(threadID, to: $0); renaming = nil },
                    onCancel: { renaming = nil }
                )
                .presentedChrome()
            }
        }
        if pendingArchiveID == threadID || mountedArchivePopoverIDs.contains(threadID) {
            DeferredPopoverAnchor(
                isRequested: pendingArchiveID == threadID,
                arrowEdge: .trailing,
                onDismissRequest: { if pendingArchiveID == threadID { pendingArchiveID = nil } },
                onAppear: {
                    mountedArchivePopoverIDs.insert(threadID)
                    isDeletePopoverShown = true
                },
                onDisappear: {
                    mountedArchivePopoverIDs.remove(threadID)
                    isDeletePopoverShown = false
                    carryOutConfirmedDeletion()
                }
            ) {
                ArchiveThreadPopover(
                    thread: model.thread(threadID) ?? thread,
                    onArchive: {
                        pendingArchiveID = nil
                        holdRowFramesForSlide()
                        withAnimation(Chrome.panelSlide) { model.archive(threadID) }
                    },
                    onDelete: { confirmDeletion(of: threadID, removeWorktree: false) },
                    onDismiss: { pendingArchiveID = nil }
                )
            }
        }
    }

    /// The project removal question, mounted only on the project row being asked about;
    /// the anchor stays mounted until `onDisappear` runs and the confirmed removal follows.
    @ViewBuilder
    private func projectDeletePopoverAnchor(for projectID: UUID, inShelf: Bool = false) -> some View {
        let key = ProjectDeletePopoverKey(projectID: projectID, inShelf: inShelf)
        let isRequested = pendingProjectDeletionID == projectID && pendingProjectDeletionInShelf == inShelf
        if isRequested || mountedProjectDeletePopoverKeys.contains(key) {
            DeferredPopoverAnchor(
                isRequested: isRequested,
                arrowEdge: .trailing,
                onDismissRequest: {
                    if pendingProjectDeletionID == projectID, pendingProjectDeletionInShelf == inShelf {
                        pendingProjectDeletionID = nil
                    }
                },
                onAppear: {
                    mountedProjectDeletePopoverKeys.insert(key)
                    isProjectDeletePopoverShown = true
                },
                onDisappear: {
                    mountedProjectDeletePopoverKeys.remove(key)
                    isProjectDeletePopoverShown = false
                    carryOutConfirmedProjectDeletion()
                }
            ) {
                if let project = model.project(projectID) {
                    let removedIDs = Set(model.threadsRemovedWithProject(project).map(\.id))
                    RemoveProjectPopover(count: removedIDs.count, onRemove: {
                        confirmedProjectDeletion = ConfirmedProjectDeletion(projectID: projectID, threadIDs: removedIDs)
                        pendingProjectDeletionID = nil
                        if !isProjectDeletePopoverShown { carryOutConfirmedProjectDeletion() }
                    }, onCancel: { pendingProjectDeletionID = nil })
                }
            }
        }
    }

    /// The popover's answer. Its item has closed the popover (through the binding above)
    /// and calls here a turn later, so the popover may be on its way out or already gone:
    /// the delete runs now if it is gone, and when it goes otherwise. Clicking away
    /// instead confirms nothing.
    private func confirmDeletion(of id: UUID, removeWorktree: Bool) {
        confirmedDeletion = ConfirmedDeletion(threadID: id, removeWorktree: removeWorktree)
        pendingDeletionID = nil
        pendingArchiveID = nil
        if !isDeletePopoverShown { carryOutConfirmedDeletion() }
    }

    private func archiveQuestionRowID(
        for thread: ChatThread,
        placements: UInt64,
        helpers: [UUID: [ChatThread]],
        liveThreads: [ChatThread]
    ) -> AnyHashable? {
        if query.isEmpty {
            let itemID = SidebarItem.id(for: thread)
            let hasRow = listItems(placements: placements, helpers: helpers, liveThreads: liveThreads).contains { item in
                guard item.id == itemID else { return false }
                switch item.kind {
                case .thread, .helper: return true
                default: return false
                }
            }
            return hasRow ? AnyHashable(itemID) : nil
        }
        let hasRow = searchResults(helpers: buildHelpersByParent(from: liveThreads)).contains { result in
            guard result.threads.contains(where: { $0.id == thread.id }) else { return false }
            return result.project != nil
                || (!model.settings.sidebarTasksCollapsed && !thread.isHelper && !thread.isHydraHead)
        }
        return hasRow ? AnyHashable(thread.id) : nil
    }



    /// Runs the delete the popover confirmed, once the popover has closed and a turn
    /// later: the model changes outside the view update that removed the presentation,
    /// and the rows it takes away are no longer anchoring anything. A popover closed by a
    /// click away has nothing confirmed and does nothing here.
    private func carryOutConfirmedDeletion() {
        guard let confirmed = confirmedDeletion else { return }
        confirmedDeletion = nil
        let model = model
        Task { @MainActor in
            model.delete(confirmed.threadID, removeWorktree: confirmed.removeWorktree)
        }
    }

    private struct ConfirmedProjectDeletion {
        let projectID: UUID
        let threadIDs: Set<UUID>
    }

    private func carryOutConfirmedProjectDeletion() {
        guard let confirmed = confirmedProjectDeletion else { return }
        confirmedProjectDeletion = nil
        let model = model
        Task { @MainActor in
            guard let project = model.project(confirmed.projectID) else { return }
            let currentIDs = Set(model.threadsRemovedWithProject(project).map(\.id))
            guard currentIDs.isSubset(of: confirmed.threadIDs) else {
                model.requestProjectDeletion(project)
                return
            }
            model.removeProject(project)
        }
    }

    @ViewBuilder
    private func headCardsPopoverAnchors(parentID: UUID, heads: [ChatThread]) -> some View {
        let requestedRename = renaming.flatMap { r in heads.first(where: { $0.id == r.id }) }
        if let target = requestedRename ?? mountedHeadRenameTargets[parentID] {
            DeferredPopoverAnchor(
                isRequested: requestedRename != nil,
                arrowEdge: .bottom,
                onDismissRequest: { if renaming?.id == target.id { renaming = nil } },
                onAppear: { mountedHeadRenameTargets[parentID] = target },
                onDisappear: { mountedHeadRenameTargets.removeValue(forKey: parentID) }
            ) {
                RenameThreadPopover(
                    title: renameText,
                    onRename: { model.rename(target.id, to: $0); renaming = nil },
                    onCancel: { renaming = nil }
                )
                .presentedChrome()
            }
        }
        let requestedDelete = pendingDeletionID.flatMap { id in heads.first(where: { $0.id == id }) }
        if let target = requestedDelete ?? mountedHeadDeleteTargets[parentID] {
            DeferredPopoverAnchor(
                isRequested: requestedDelete != nil,
                arrowEdge: .trailing,
                onDismissRequest: { if pendingDeletionID == target.id { pendingDeletionID = nil } },
                onAppear: {
                    mountedHeadDeleteTargets[parentID] = target
                    isDeletePopoverShown = true
                },
                onDisappear: {
                    mountedHeadDeleteTargets.removeValue(forKey: parentID)
                    isDeletePopoverShown = false
                    carryOutConfirmedDeletion()
                }
            ) {
                DeleteThreadPopover(thread: model.thread(target.id) ?? target) {
                    confirmDeletion(of: target.id, removeWorktree: $0)
                }
            }
        }
    }

    private func headCards(parent: ChatThread, heads: [ChatThread], isNested: Bool) -> some View {
        HeadCardsRow(parentSnapshot: parent, headSnapshots: heads, isNested: isNested, menuRequests: menuRequests, onFold: { fold(parent.id) })
            .equatable()
            .background { headCardsPopoverAnchors(parentID: parent.id, heads: heads) }
    }

    private struct ConfirmedDeletion {
        let threadID: UUID
        let removeWorktree: Bool
    }

    /// Gaps ride the list's motion; rows keep their entry and exit fades.
    private func rowTransition(_ item: SidebarItem) -> AnyTransition {
        if case .gap = item.kind { return .opacity }
        return .sidebarRow
    }

    @ViewBuilder
    private func itemView(_ item: SidebarItem) -> some View {
        switch item.kind {
        case .gap(let height):
            Color.clear.frame(height: height)
        case .section(let section):
            sectionHeader(section, isFirstInList: section == .projects)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { rowHeights.note(item.id, $0) }
        case .currentFocusHeader:
            Text(verbatim: Chrome.localized("Current focus"))
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, Chrome.rowHorizontalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Chrome.rowHeight)
                .modifier(SidebarHeaderLayout(topSpacing: 8))
        case .empty(let title):
            Text(verbatim: Chrome.localized(title))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, Chrome.rowHorizontalPadding)
                .padding(.vertical, 4)
        case .project(let project, let count):
            let isDragged = projectDrag.id == project.id
            ProjectRow(snapshot: project, count: count, isDragged: isDragged, isShelved: project.isShelved, magnifier: project.isShelved ? nil : magnifier)
                .equatable()
                .background { projectDeletePopoverAnchor(for: project.id) }
                .padding(.leading, item.isNested ? ThreadRowMetrics.folderIndent : 0)
                .modifier(SidebarRowFrameTracker(
                    id: project.id,
                    space: Self.listSpace,
                    frames: projectFrames,
                    isTrackable: !project.isShelved,
                    onHeight: { rowHeights.note(item.id, $0) },
                    onRemoved: { if magnifier.hoveredID == project.id { magnifier.reset() } }
                ))
                .offset(y: isDragged ? projectDrag.visualOffset : 0)
                .zIndex(isDragged ? 1 : 0)
        case .header(let title, _):
            ActivityHeader(title: title)
        case .thread(let thread, let projectName, let projectIcon, let peers, let hasHelpers):
            reorderableRow(thread, projectName: projectName, projectIcon: projectIcon, peers: peers, hasHelpers: hasHelpers, isNested: item.isNested)
                .modifier(SidebarRowFrameTracker(
                    id: thread.id,
                    space: Self.listSpace,
                    frames: rowFrames,
                    onHeight: { rowHeights.note(item.id, $0) },
                    onRemoved: { if magnifier.hoveredID == thread.id { magnifier.reset() } }
                ))
        case .helper(let thread, let isLast):
            SidebarHelperRow(
                snapshot: thread,
                isLast: isLast,
                menuRequests: menuRequests,
                onFold: { fold(thread.parentThreadID) },
                onRename: {
                    // The live record: the item's snapshot does not follow a title change.
                    let live = model.thread(thread.id) ?? thread
                    renameText = live.title
                    renaming = live
                },
                onDelete: {
                    if model.settings.confirmBeforeDeleting {
                        pendingDeletionID = thread.id
                    } else {
                        model.delete(thread.id)
                    }
                }
            )
            .equatable()
            .background { threadPopoverAnchors(for: thread) }
            .padding(.leading, item.isNested ? ThreadRowMetrics.folderIndent : 0)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { rowHeights.note(item.id, $0) }
            .modifier(RidesWithDraggedParent(parentID: thread.parentThreadID, drag: drag))
        case .headCards(let parent, let heads):
            headCards(parent: parent, heads: heads, isNested: item.isNested)
                .padding(.leading, item.isNested ? ThreadRowMetrics.folderIndent : 0)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { rowHeights.note(item.id, $0) }
                .modifier(RidesWithDraggedParent(parentID: parent.id, drag: drag))
        }
    }

    private func sectionHeader(_ section: SidebarSection, isFirstInList: Bool = false) -> some View {
        let collapsed = section == .projects ? model.settings.sidebarProjectsCollapsed : model.settings.sidebarTasksCollapsed
        return SidebarSectionHeader(
            section: section,
            collapsed: collapsed,
            isFirstInList: isFirstInList,
            inPopover: inPopover,
            onToggle: {
                holdRowFramesForSlide()
                withAnimation(Chrome.panelSlide) {
                    switch section {
                    case .projects: model.settings.sidebarProjectsCollapsed.toggle()
                    case .tasks: model.settings.sidebarTasksCollapsed.toggle()
                    }
                }
            },
            onAdd: { add(to: section) }
        )
    }

    private func add(to section: SidebarSection) {
        switch section {
        case .projects: addProject()
        case .tasks: model.newThread(affiliation: .standalone)
        }
    }

    /// Where every thread sits in the list (see `ThreadPlacement`): the generation the
    /// grouping and the list below are kept under. Kept while a cheap fingerprint of the
    /// threads stands, so an unrelated re-render (selection, hover) neither rebuilds
    /// placements nor compares placement arrays for hundreds of threads.
    @State private var placementCache = PlacementCache()
    private var threadPlacements: UInt64 {
        placementCache.generation(for: model)
    }

    /// A scroll movement (re)arms the list's scroll freeze: rows take no hover or clicks
    /// for 150 ms after the last movement, covering wheel ticks, which report no phase.
    private func noteListScroll() {
        SidebarCuePeekController.shared.interruptAndHide()
        scrollState.noteScroll(magnifier: magnifier)
    }

    private func updateMagnifier(at location: CGPoint) {
        guard !isMagnifierDisabled else {
            magnifier.setDisabled(true)
            return
        }
        if magnifier.isDisabled {
            magnifier.setDisabled(false)
        }
        guard query.isEmpty else {
            magnifier.reset()
            return
        }
        let hit = rowFrames.hoveredRow(at: location) ?? projectFrames.hoveredRow(at: location)
        guard hit != magnifier.hoveredID else { return }
        guard let hit, let hitFrame = rowFrames.frame(of: hit) ?? projectFrames.frame(of: hit) else {
            magnifier.reset()
            return
        }
        var upper: (id: UUID, gap: CGFloat)?
        var lower: (id: UUID, gap: CGFloat)?
        for source in [rowFrames.frames, projectFrames.frames] {
            for (id, frame) in source where id != hit && frame.height > 0 {
                if frame.midY < hitFrame.midY {
                    let gap = hitFrame.minY - frame.maxY
                    guard gap >= -0.5 else { continue }
                    if upper == nil || gap < upper!.gap {
                        upper = (id, gap)
                    }
                } else if frame.midY > hitFrame.midY {
                    let gap = frame.minY - hitFrame.maxY
                    guard gap >= -0.5 else { continue }
                    if lower == nil || gap < lower!.gap {
                        lower = (id, gap)
                    }
                }
            }
        }
        var neighbors: [UUID] = []
        if let upper, upper.gap <= 12 { neighbors.append(upper.id) }
        if let lower, lower.gap <= 12 { neighbors.append(lower.id) }
        magnifier.set(hovered: hit, neighbors: neighbors)
    }

    /// Suppresses per-frame row frame reports during `Chrome.panelSlide` and flushes once
    /// after the slide settles so hover magnification and drag immediately read final frames.
    private func holdRowFramesForSlide() {
        let duration: Duration = reduceMotion ? .milliseconds(220) : .milliseconds(450)
        magnifier.reset()
        rowFrames.beginHold(for: duration)
        projectFrames.beginHold(for: duration)
    }

    private func endRowFrameHold() {
        rowFrames.endHold()
        projectFrames.endHold()
    }

    private func buildHelpersByParent(from liveThreads: [ChatThread]) -> [UUID: [ChatThread]] {
        var grouped: [UUID: [ChatThread]] = [:]
        // Heads count while they are still in the lead's panel too (see
        // `AppModel.helpers(of:)`).
        for thread in liveThreads where !thread.isArchived && (!thread.isInPanel || thread.isHydraHead) {
            guard let parentID = thread.parentThreadID else { continue }
            grouped[parentID, default: []].append(thread)
        }
        // Newest first, like the threads around them (see `AppModel.helpers(of:)`).
        return grouped.mapValues { $0.sorted { $0.createdAt > $1.createdAt } }
    }

    /// Every helper by the thread it hangs under, worked out once for the whole list. Asking
    /// the model per row walked the library once per row, so a long list did that work for
    /// every row in it; the rows are handed their own helpers instead. Kept while the
    /// placements stand: a render that moved no thread reuses the last grouping.
    private func helpersByParent(placements: UInt64, liveThreads: [ChatThread]) -> [UUID: [ChatThread]] {
        itemCache.helpers(for: placements) {
            buildHelpersByParent(from: liveThreads)
        }
    }

    /// Same filtering and sidebar order as `AppModel.threads(in:)`, operating on pre-filtered
    /// non-archived candidates so revision-keyed cache builders never re-scan `threadsUnobserved`
    /// or re-subscribe `SidebarView.body` to `threadsRevision`.
    private func unobservedThreads(in affiliation: ThreadAffiliation, candidates: [ChatThread]) -> [ChatThread] {
        let shown = candidates.filter { $0.isStandaloneListCandidate && (affiliation != .standalone || !$0.isHelper) }
        let shownIDs = Set(shown.map(\.id))
        return shown
            .filter { $0.parentThreadID.map { !shownIDs.contains($0) } ?? true }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                switch (lhs.sortOrder, rhs.sortOrder) {
                case let (left?, right?) where left != right: return left < right
                // Threads created after a reorder have no place yet and stay on top.
                case (nil, .some): return true
                case (.some, nil): return false
                default: return lhs.createdAt > rhs.createdAt
                }
            }
    }

    /// The two sections, built only when placements, projects or task attention change. A
    /// title or a head's progress note reaches its row through the model's per-thread cell
    /// (see `SidebarThreadRow.thread`) without the list being built again.
    private func listItems(placements: UInt64, helpers: [UUID: [ChatThread]], liveThreads: [ChatThread]) -> [SidebarItem] {
        let currentFocus = model.settings.sidebarActivityView
        let (tasks, taskIDs): ([ChatThread], Set<UUID>) = currentFocus
            ? ([], [])
            : itemCache.tasks(for: placements) {
                unobservedThreads(
                    in: .standalone,
                    candidates: liveThreads.filter { $0.projectID == nil && $0.isStandaloneListCandidate && !$0.isHelper }
                )
            }
        let attention: Set<UUID>
        if currentFocus {
            attention = []
        } else {
            let modelAttention = model.attentionThreadIDs
            attention = modelAttention.isEmpty ? [] : modelAttention.filter { taskIDs.contains($0) }
        }
        let focusExpiryRevision: UInt64
        let retainedFocusIDs: Set<UUID>
        if currentFocus {
            focusExpiryRevision = focusExpiry.revision
            var retained = model.activeTaskThreadIDs
            retained.formUnion(model.attentionThreadIDs)
            retained.formUnion(model.parentsWithRunningHeads)
            if let pendingDeletionID { retained.insert(pendingDeletionID) }
            if let pendingArchiveID { retained.insert(pendingArchiveID) }
            if let renamingID = renaming?.id { retained.insert(renamingID) }
            if let confirmedID = (isDeletePopoverShown ? confirmedDeletion?.threadID : nil) {
                retained.insert(confirmedID)
            }
            retained.formUnion(mountedDeletePopoverIDs)
            retained.formUnion(mountedArchivePopoverIDs)
            retained.formUnion(mountedRenamePopoverIDs)
            retainedFocusIDs = retained
        } else {
            focusExpiryRevision = 0
            retainedFocusIDs = []
        }
        let key = SidebarItemCache.Key(
            placements: placements,
            projects: currentFocus ? [] : model.projects,
            reordersProjects: currentFocus ? false : projectDrag.id != nil,
            currentFocus: currentFocus,
            focusExpiryRevision: focusExpiryRevision,
            retainedFocusIDs: retainedFocusIDs,
            projectsCollapsed: currentFocus ? false : model.settings.sidebarProjectsCollapsed,
            tasksCollapsed: currentFocus ? false : model.settings.sidebarTasksCollapsed,
            attention: attention
        )
        let now = Date.now
        let items = itemCache.items(for: key, now: now) {
            if key.currentFocus {
                let selection = CurrentFocus.select(
                    from: liveThreads,
                    now: now,
                    retainedIDs: key.retainedFocusIDs
                ) {
                    CurrentFocus.Entry(
                        id: $0.id,
                        isArchived: $0.isArchived,
                        isHelper: $0.isHelper,
                        isInPanel: $0.isInPanel,
                        isHydraHead: $0.isHydraHead,
                        updatedAt: $0.updatedAt,
                        createdAt: $0.createdAt
                    )
                }
                var items = [SidebarItem(id: "section-current-focus", kind: .currentFocusHeader)]
                items.append(contentsOf: selection.items.map { thread in
                    SidebarItem(
                        id: SidebarItem.id(for: thread),
                        kind: .thread(thread, projectName: nil, projectIcon: nil, peers: nil, hasHelpers: false)
                    )
                })
                if selection.items.isEmpty {
                    items.append(SidebarItem(id: "empty-current-focus", kind: .empty("Nothing active in the last 24 hours")))
                }
                return (items, selection.nextExpiry)
            }
            var items = [SidebarItem(id: "section-projects", kind: .section(.projects))]
            if !key.projectsCollapsed {
                items.append(contentsOf: projectItems(helpers: helpers, liveThreads: liveThreads))
                if model.projects.isEmpty {
                    items.append(SidebarItem(id: "empty-projects", kind: .empty("No projects yet")))
                }
            }
            items.append(SidebarItem(id: "section-tasks", kind: .section(.tasks)))
            if !key.tasksCollapsed {
                let taskItems = activityItems(
                    tasks: tasks,
                    helpers: helpers,
                    attentionIDs: attention
                )
                if taskItems.isEmpty {
                    items.append(SidebarItem(id: "empty-tasks", kind: .empty("No tasks yet")))
                } else {
                    items.append(contentsOf: taskItems)
                }
            }
            return (items, nil)
        }
        focusExpiry.update(enabled: currentFocus, nextExpiry: itemCache.nextFocusExpiry)
        return items
    }

    /// The helpers under a thread: one small row each for plain helpers and a card of
    /// glyphs for Hydra heads, hidden while the parent is folded unless `ignoresFold` is set.
    private func helperItems(
        under thread: ChatThread,
        helpers: [ChatThread],
        isNested: Bool = false,
        ignoresFold: Bool = false
    ) -> [SidebarItem] {
        guard !helpers.isEmpty else { return [] }
        if !ignoresFold, thread.foldsHelpers { return [] }
        let plain = helpers.filter { !$0.isHydraHead }
        let heads = Self.orderedHeads(helpers.filter(\.isHydraHead))
        let showsHeads = !heads.isEmpty
        var items = plain.map { helper in
            SidebarItem(id: helper.id.uuidString, kind: .helper(helper, isLast: helper.id == plain.last?.id && !showsHeads), isNested: isNested)
        }
        if showsHeads {
            items.append(SidebarItem(id: "heads-\(thread.id)", kind: .headCards(parent: thread, heads: heads), isNested: isNested))
        }
        return items
    }

    /// Hydra heads in card order: running heads first, newest `createdAt` first among
    /// them, then finished heads, newest first.
    fileprivate static func orderedHeads(_ heads: [ChatThread]) -> [ChatThread] {
        heads.sorted { lhs, rhs in
            let lhsRunning = lhs.hydra?.status == .running
            let rhsRunning = rhs.hydra?.status == .running
            if lhsRunning != rhsRunning { return lhsRunning }
            return lhs.createdAt > rhs.createdAt
        }
    }

    private func fold(_ parentID: UUID?) {
        guard let parentID else { return }
        holdRowFramesForSlide()
        withAnimation(Chrome.panelSlide) { model.toggleHelpersFold(parentID) }
    }

    // MARK: Adding projects

    /// New projects join from here: a folder picker, one project per folder, then a
    /// thread in the last one added. Adding persists through the model.
    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = Chrome.localized("Add project")
        panel.message = Chrome.localized("Choose a folder for your agents to work in.")
        guard panel.runModal() == .OK else { return }
        var added: Project?
        for url in panel.urls { added = model.addProject(at: url) }
        if let added { model.newThread(in: added) }
    }

    // MARK: Project layout

    private func projectItems(helpers: [UUID: [ChatThread]], liveThreads: [ChatThread]) -> [SidebarItem] {
        var items: [SidebarItem] = []
        let active = model.projects.filter { !$0.isShelved }
        var byProject: [UUID: [ChatThread]] = [:]
        for thread in liveThreads where thread.isStandaloneListCandidate {
            guard let projectID = thread.projectID else { continue }
            byProject[projectID, default: []].append(thread)
        }
        for (index, project) in active.enumerated() {
            if index > 0 {
                items.append(SidebarItem(id: "gap-\(project.id)", kind: .gap(Chrome.groupGap)))
            }
            let projectThreads = unobservedThreads(in: .project(project.id), candidates: byProject[project.id] ?? [])
            items.append(SidebarItem(id: "project-\(project.id)", kind: .project(project, count: projectThreads.count)))
            guard project.isExpanded, projectDrag.id == nil else { continue }
            let orderedThreads = projectThreads.filter(\.isPinned) + projectThreads.filter { !$0.isPinned }
            for thread in orderedThreads {
                let own = helpers[thread.id] ?? []
                items.append(SidebarItem(
                    id: SidebarItem.id(for: thread),
                    kind: .thread(thread, projectName: nil, projectIcon: nil, peers: nil, hasHelpers: !own.isEmpty),
                    isNested: true
                ))
                items.append(contentsOf: helperItems(under: thread, helpers: own, isNested: true))
            }
        }
        return items
    }

    private func shelfRow(count: Int) -> some View {
        ShelfRow(count: count, isActive: isShelfPresented) {
            isShelfPresented.toggle()
        }
        .popover(isPresented: $isShelfPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .trailing) {
            ShelfPopover(maxHeight: max(240, sidebarHeight.value * 0.8), revealThreadID: $shelfRevealThreadID) { project, count in
                ProjectRow(snapshot: project, count: count, isShelved: true)
                    .equatable()
                    .background { projectDeletePopoverAnchor(for: project.id, inShelf: true) }
            } threadRow: { thread in
                threadRow(thread, projectName: nil, projectIcon: nil, hasHelpers: false, isNested: true)
            }
            .environment(\.sidebarVisibility, inPopover ? .alwaysShown : sidebarVisibility)
        }
    }

    // MARK: Activity layout

    private func activityItems(
        tasks: [ChatThread],
        helpers: [UUID: [ChatThread]],
        attentionIDs: Set<UUID>
    ) -> [SidebarItem] {
        let attention = Self.placed(tasks.filter { attentionIDs.contains($0.id) })
        let rest = tasks.filter { !attentionIDs.contains($0.id) }
        var items: [SidebarItem] = []
        if !attention.isEmpty {
            items.append(SidebarItem(id: "attention", kind: .header("Needs attention", isFirst: true)))
            items.append(contentsOf: activityThreadItems(attention, helpers: helpers))
        }
        // Pinned threads sit above the day groups, in the activity sort's order.
        let pinned = Self.placed(rest.filter(\.isPinned))
        if !pinned.isEmpty {
            items.append(SidebarItem(id: "day-Pinned", kind: .header("Pinned", isFirst: items.isEmpty)))
            items.append(contentsOf: activityThreadItems(pinned, helpers: helpers))
        }
        for group in Self.activityGroups(rest.filter { !$0.isPinned }) {
            items.append(contentsOf: activityThreadItems(group.threads, helpers: helpers))
        }
        return items
    }

    /// Threads of one activity group, each with the helpers under it. A thread can be dragged
    /// to another place within its own group; its helpers follow it.
    private func activityThreadItems(
        _ threads: [ChatThread],
        helpers: [UUID: [ChatThread]]
    ) -> [SidebarItem] {
        let peers = threads.map(\.id)
        return threads.flatMap { thread in
            let own = helpers[thread.id] ?? []
            return [SidebarItem(
                id: thread.id.uuidString,
                kind: .thread(thread, projectName: nil, projectIcon: nil, peers: peers, hasHelpers: !own.isEmpty)
            )] + helperItems(under: thread, helpers: own)
        }
    }

    private func needsAttention(_ thread: ChatThread) -> Bool {
        model.attentionThreadIDs.contains(thread.id)
    }

    private struct ActivityGroup {
        let title: String
        var threads: [ChatThread]
    }

    /// Threads grouped under Today, Yesterday, a weekday within the week, then a date.
    private static func activityGroups(_ threads: [ChatThread]) -> [ActivityGroup] {
        let calendar = Calendar.current
        var groups: [ActivityGroup] = []
        // One title per day rather than per thread: date formatting dominates this loop on large libraries.
        var titles: [Date: String] = [:]
        for thread in threads.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let day = calendar.startOfDay(for: thread.updatedAt)
            let title: String
            if let known = titles[day] {
                title = known
            } else {
                title = dayTitle(for: thread.updatedAt, calendar: calendar)
                titles[day] = title
            }
            if groups.last?.title == title {
                groups[groups.count - 1].threads.append(thread)
            } else {
                groups.append(ActivityGroup(title: title, threads: [thread]))
            }
        }
        return groups.map { ActivityGroup(title: $0.title, threads: placed($0.threads)) }
    }

    /// Newest first, except threads dragged into place, which keep that place for the rest of their day.
    private static func placed(_ threads: [ChatThread]) -> [ChatThread] {
        ChatThread.orderedByActivity(threads)
    }

    private static func dayTitle(for date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return Chrome.localized("Today") }
        if calendar.isDateInYesterday(date) { return Chrome.localized("Yesterday") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day ?? 0
        if days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.wide).day())
        }
        return date.formatted(.dateTime.month(.wide).day().year())
    }

    // MARK: Search

    @ViewBuilder
    private func searchList() -> some View {
        let helpers = buildHelpersByParent(from: placementCache.liveThreads(for: model))
        let results = searchResults(helpers: helpers)
        if results.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("No results")
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText.opacity(0.92))
                Text("Try a thread title or a project name.")
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, 8)
            .padding(.top, 14)
        } else {
            ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                if index > 0, result.project != nil {
                    Color.clear.frame(height: Chrome.groupGap)
                }
                if let project = result.project {
                    ProjectRow(snapshot: project, count: result.count, togglesExpansion: false)
                        .equatable()
                        .background { projectDeletePopoverAnchor(for: project.id) }
                    ForEach(result.threads, id: \.id) { thread in
                        threadRow(thread, projectName: nil, projectIcon: nil, hasHelpers: !(helpers[thread.id] ?? []).isEmpty, isNested: true)
                    }
                } else {
                    sectionHeader(.tasks, isFirstInList: index == 0)
                    if !model.settings.sidebarTasksCollapsed {
                        let matchedIDs = Set(result.threads.map(\.id))
                        ForEach(result.threads.filter { !$0.isHelper && !$0.isHydraHead }, id: \.id) { thread in
                            let own = (helpers[thread.id] ?? []).filter { matchedIDs.contains($0.id) }
                            threadRow(thread, projectName: nil, projectIcon: nil, hasHelpers: !own.isEmpty)
                            ForEach(helperItems(under: thread, helpers: own, ignoresFold: true)) { item in
                                itemView(item)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Up and down in the search field walk the results without leaving the keyboard; the
    /// row highlights exactly as a clicked one does.
    private func moveSearchSelection(by offset: Int, helpers: [UUID: [ChatThread]]) {
        guard !query.isEmpty else { return }
        let results = searchResults(helpers: helpers).flatMap(\.threads)
        guard !results.isEmpty else { return }
        guard let current = model.selectedThreadID,
              let index = results.firstIndex(where: { $0.id == current }) else {
            if let next = offset < 0 ? results.last : results.first { model.openThread(next.id) }
            return
        }
        let next = min(max(index + offset, 0), results.count - 1)
        model.openThread(results[next].id)
    }

    /// The projects and threads matching the query, kept for the query and library they
    /// were found in: the field's submit, arrows and list all ask, and only a keystroke or
    /// a thread change looks again. Titles are matched lowercased, from a table the cache
    /// keeps per thread, so a keystroke lowercases the query once and nothing else.
    private var popoverSearchTaskKey: PopoverSearchTaskKey {
        guard inPopover, presentation == .standard else { return PopoverSearchTaskKey() }
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return PopoverSearchTaskKey() }
        return PopoverSearchTaskKey(
            threadsRevision: model.threadsRevision,
            projectsRevision: model.projectsRevision,
            indexRevision: popoverIndexRevision == 0 ? ThreadSearchIndex.shared.revision : popoverIndexRevision,
            query: trimmed
        )
    }

    private func popoverSearchScopeIDs(helpers: [UUID: [ChatThread]]) -> Set<UUID> {
        var ids = Set<UUID>()
        for project in model.projects {
            for thread in model.threads(in: project) {
                ids.insert(thread.id)
                for child in helpers[thread.id] ?? [] {
                    ids.insert(child.id)
                }
            }
        }
        for task in model.standaloneTasks {
            ids.insert(task.id)
            for child in helpers[task.id] ?? [] {
                ids.insert(child.id)
            }
        }
        return ids
    }

    private func searchResults(helpers: [UUID: [ChatThread]]) -> [SidebarSearchResult] {
        let bodyMatchedIDs: Set<UUID> = (inPopover && presentation == .standard) ? popoverBodyMatchedIDs : []
        let key = SidebarItemCache.SearchKey(
            query: query,
            threadsRevision: model.threadsRevision,
            projectsRevision: model.projectsRevision,
            bodyMatchedIDs: bodyMatchedIDs
        )
        return itemCache.search(for: key, model: model) { titles in
            let needle = query.lowercased()
            func matchesThread(_ thread: ChatThread) -> Bool {
                (titles[thread.id]?.contains(needle) ?? thread.displayTitle.lowercased().contains(needle))
                    || bodyMatchedIDs.contains(thread.id)
            }
            var results: [SidebarSearchResult] = model.projects.compactMap { project in
                let topLevel = model.threads(in: project)
                let all = topLevel.flatMap { [$0] + (helpers[$0.id] ?? []) }
                let threads = project.name.lowercased().contains(needle)
                    ? all
                    : all.filter { matchesThread($0) }
                return threads.isEmpty ? nil : SidebarSearchResult(project: project, threads: threads, count: topLevel.count)
            }
            let tasks = model.standaloneTasks
            let matchesSection = "Tasks".lowercased().contains(needle) || Chrome.localized("Tasks").lowercased().contains(needle)
            let matches: [ChatThread] = tasks.flatMap { thread in
                let own = helpers[thread.id] ?? []
                if matchesSection || matchesThread(thread) {
                    return [thread] + own
                }
                let children = own.filter { matchesThread($0) }
                return children.isEmpty ? [] : [thread] + children
            }
            if !matches.isEmpty {
                results.append(SidebarSearchResult(project: nil, threads: matches, count: tasks.count))
            }
            return results
        }
    }

    // MARK: Rows

    /// Drag a row up or down the list and it moves live: within its project in the project
    /// layout, within its group in the activity layout. The list's one gesture drives it
    /// (see `body`), ahead of the row's own click, so a drag never selects the thread on
    /// release; a plain click still does. The row only lifts and follows here.
    private func reorderableRow(_ thread: ChatThread, projectName: String?, projectIcon: ProjectIcon?, peers: [UUID]?, hasHelpers: Bool, isNested: Bool = false) -> some View {
        let isDragged = drag.id == thread.id
        return threadRow(thread, projectName: projectName, projectIcon: projectIcon, hasHelpers: hasHelpers, isDragged: isDragged, isNested: isNested, magnifier: magnifier)
            .offset(y: isDragged ? drag.visualOffset : 0)
            .zIndex(isDragged ? 1 : 0)
    }

    // MARK: Reorder

    /// Neighbours sliding out of the grabbed row's way.
    private static let slide = Animation.spring(response: 0.28, dampingFraction: 0.82)

    /// The pointer has moved `translation` since the grab. The grabbed row follows it
    /// exactly and `RowDrag` swaps it past every neighbour whose centre it has crossed.
    private func dragChanged(_ id: UUID, translation: CGFloat) {
        magnifier.setDisabled(true)
        if drag.id != id {
            drag = RowDrag(id: id)
            // Taken once at the grab: the peers and their slots stand until a swap.
            dragPeers = DragPeers(peers(of: id), heights: slotHeights)
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { drag.translation = translation }

        guard let snapshot = dragPeers else { return }
        let (order, group) = (snapshot.order, snapshot.group)
        let moved = drag.settle(order: order, heights: snapshot.heights, fallbackHeight: Chrome.rowHeight + 1) { neighbour, placeAfter in
            guard let moving = model.thread(id), let target = model.thread(neighbour),
                  moving.affiliation == target.affiliation else { return false }
            // The neighbour slides and the grabbed row's slot moves in the same animation
            // as its compensation, so it stays put under the pointer while the list flows
            // around it.
            return withAnimation(Self.slide) {
                if let group {
                    guard sameTaskGroup(moving, target) else { return false }
                    let validGroup = group.filter { peer in
                        model.thread(peer).map { sameTaskGroup(moving, $0) } ?? false
                    }
                    return model.moveInActivity(id, to: neighbour, placeAfter: placeAfter, among: validGroup)
                } else {
                    return model.moveThread(id, to: neighbour, placeAfter: placeAfter)
                }
            }
        }
        if moved {
            // The row's peers as the list stands now, not as it stood at the grab: every
            // swap reorders them. The slots are by id and stand.
            dragPeers = DragPeers(peers(of: id), heights: slotHeights)
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func dragEnded() {
        guard drag.id != nil else { return }
        dragPeers = nil
        // The offset animates from wherever the pointer let go to the row's slot, so the
        // row settles instead of snapping.
        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { drag = RowDrag() }
    }

    private func projectDragChanged(_ id: UUID, translation: CGFloat) {
        // Runs on every pointer move: an O(1) check here, the active list only at the grab.
        guard model.project(id)?.isShelved == false else { return }
        if projectDrag.id != id {
            let active = model.projects.filter { !$0.isShelved }
            guard let expandedTop = projectFrames.frame(of: id)?.minY,
                  let index = active.firstIndex(where: { $0.id == id }) else { return }
            magnifier.setDisabled(true)
            let collapsedTop = Self.listTopInset + (rowHeights.values["section-projects"] ?? Chrome.rowHeight) + 1 + active.prefix(index).reduce(CGFloat.zero) {
                $0 + (rowHeights.values["project-\($1.id)"] ?? Chrome.rowHeight) + 1
            } + CGFloat(index) * (Chrome.groupGap + 1)
            var grab = RowDrag<UUID>(id: id)
            // Compensate for the rows above disappearing without moving the grip.
            grab.settled = collapsedTop - expandedTop
            withAnimation(Chrome.panelSlide) { projectDrag = grab }
            projectDragPeers = DragPeers((active.map(\.id), nil), heights: projectSlotHeights)
        } else {
            magnifier.setDisabled(true)
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { projectDrag.translation = translation }

        guard let snapshot = projectDragPeers else { return }
        let moved = projectDrag.settle(order: snapshot.order, heights: snapshot.heights, fallbackHeight: Chrome.rowHeight + Chrome.groupGap + 2) { neighbour, placeAfter in
            withAnimation(Self.slide) {
                guard model.project(id)?.isShelved == false,
                      model.project(neighbour)?.isShelved == false else { return false }
                return model.moveProject(id, to: neighbour, placeAfter: placeAfter)
            }
        }
        if moved {
            projectDragPeers = DragPeers((model.projects.filter { !$0.isShelved }.map(\.id), nil), heights: projectSlotHeights)
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
    }

    private func projectDragEnded() {
        guard projectDrag.id != nil else { return }
        projectDragPeers = nil
        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { projectDrag = RowDrag() }
    }

    private func projectSlotHeights(for order: [UUID]) -> [UUID: CGFloat] {
        var heights: [UUID: CGFloat] = [:]
        for id in order {
            heights[id] = (rowHeights.values["project-\(id)"] ?? Chrome.rowHeight) + 1 + Chrome.groupGap + 1
        }
        return heights
    }

    /// The threads a row can be reordered among, in their current order: its activity group
    /// (returned as `group` too, for the move) or its project's top-level threads.
    private func peers(of id: UUID) -> (order: [UUID], group: [UUID]?) {
        guard let thread = model.thread(id) else { return ([], nil) }
        if thread.affiliation == .standalone {
            let placements = threadPlacements
            let liveThreads = placementCache.liveThreads
            for item in listItems(placements: placements, helpers: helpersByParent(placements: placements, liveThreads: liveThreads), liveThreads: liveThreads) {
                if case .thread(let thread, _, _, let peers, _) = item.kind, thread.id == id, let peers {
                    return (peers, peers)
                }
            }
            return ([], nil)
        }
        guard let project = model.project(thread.projectID) else { return ([], nil) }
        return (model.threads(in: project).map(\.id), nil)
    }

    private func sameTaskGroup(_ lhs: ChatThread, _ rhs: ChatThread) -> Bool {
        guard lhs.affiliation == .standalone, rhs.affiliation == .standalone,
              lhs.isStandaloneListCandidate, rhs.isStandaloneListCandidate,
              !lhs.isHelper, !rhs.isHelper else { return false }
        let attention = needsAttention(lhs)
        guard attention == needsAttention(rhs) else { return false }
        if attention { return true }
        guard lhs.isPinned == rhs.isPinned else { return false }
        return lhs.isPinned || Calendar.current.isDate(lhs.updatedAt, inSameDayAs: rhs.updatedAt)
    }

    /// Each peer's slot: its row, any unfolded helper rows under it, and the list's
    /// spacing after each.
    private func slotHeights(for order: [UUID]) -> [UUID: CGFloat] {
        let placements = threadPlacements
        let grouped = helpersByParent(placements: placements, liveThreads: placementCache.liveThreads)
        var heights: [UUID: CGFloat] = [:]
        for id in order {
            var height = (rowHeights.values[id.uuidString] ?? Chrome.rowHeight) + 1
            let helpers = grouped[id] ?? []
            if !helpers.isEmpty, model.thread(id)?.foldsHelpers != true {
                for helper in helpers where !helper.isHydraHead {
                    height += (rowHeights.values[helper.id.uuidString] ?? ThreadRowMetrics.helperHeight) + 1
                }
                let headCount = helpers.count(where: \.isHydraHead)
                if headCount > 0 {
                    let rows = (headCount + 5) / 6
                    height += (rowHeights.values["heads-\(id)"] ?? ThreadRowMetrics.headCardHeight(rows: rows)) + 1
                }
            }
            heights[id] = height
        }
        return heights
    }

    /// What a drag reuses between pointer moves: the grabbed row's peers in their order,
    /// the group they form in the activity layout, and each peer's slot height.
    private struct DragPeers {
        let order: [UUID]
        let group: [UUID]?
        let heights: [UUID: CGFloat]

        init(_ peers: (order: [UUID], group: [UUID]?), heights: ([UUID]) -> [UUID: CGFloat]) {
            order = peers.order
            group = peers.group
            self.heights = heights(peers.order)
        }
    }

    /// Current focus mixes projects and tasks, so each row names where it belongs in the time's place.
    private func currentFocusTag(for thread: ChatThread) -> String? {
        guard model.settings.sidebarActivityView, !inPopover else { return nil }
        return model.project(thread.projectID)?.name ?? Chrome.localized("Task")
    }

    private func threadRow(_ thread: ChatThread, projectName: String?, projectIcon: ProjectIcon?, hasHelpers: Bool, isDragged: Bool = false, isNested: Bool = false, magnifier: SidebarMagnifier? = nil) -> some View {
        // A thread with helpers under it gets the fold button.
        // `.equatable()` skips the parent's re-evaluation for rows whose value inputs did
        // not change; the row still observes the model's per-thread cells inside its body.
        SidebarThreadRow(
            snapshot: thread,
            projectName: projectName,
            projectIcon: projectIcon,
            tag: currentFocusTag(for: thread),
            inPopover: inPopover,
            menuRequests: menuRequests,
            magnifier: magnifier,
            isDragged: isDragged,
            onToggleFold: hasHelpers ? {
                SidebarCuePeekController.shared.interruptAndHide()
                fold(thread.id)
            } : nil,
            onRename: {
                SidebarCuePeekController.shared.interruptAndHide()
                // The live record: the item's snapshot does not follow a title change.
                let live = model.thread(thread.id) ?? thread
                renameText = live.title
                renaming = live
            },
            onDelete: {
                SidebarCuePeekController.shared.interruptAndHide()
                if model.settings.confirmBeforeDeleting {
                    pendingDeletionID = thread.id
                } else {
                    model.delete(thread.id)
                }
            }
        )
        .equatable()
        .background { threadPopoverAnchors(for: thread) }
    }
}

struct RemoveProjectPopover: View {
    let count: Int
    let onRemove: @MainActor @Sendable () -> Void
    let onCancel: @MainActor @Sendable () -> Void

    var body: some View {
        PopoverMenu {
            PopoverSectionHeader("Remove this project?")
            PopoverNote(String(format: Chrome.localized("This permanently deletes %lld chats, including linked sub-agents and helpers in other projects. Project source files will not be deleted."), Int64(count)))
            PopoverDivider()
            PopoverItem("Remove project", symbol: "trash", isDestructive: true, action: onRemove)
            PopoverItem("Cancel", symbol: "xmark", action: onCancel)
        }
        .frame(width: 280)
    }
}

struct SidebarToggleButton: View {
    let inSidebar: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        if !SettingsNavigation.shared.isPresented {
            ChromeCircleButton(symbol: "sidebar.left", help: Chrome.localized("Toggle sidebar"), glass: !inSidebar) {
                model.sidebar.toggle()
            }
        }
    }
}

/// The shortcut's question: the thread by name, with Delete beside Archive under it.
/// Return archives and Escape asks nothing. Archive takes focus as the popover opens,
/// which makes the popover key; when that is late or lost and the keys land on the chat
/// window behind it instead, the monitor answers them, so Return never goes on to the
/// composer.
private struct ArchiveThreadPopover: View {
    let thread: ChatThread
    let onArchive: () -> Void
    let onDelete: () -> Void
    let onDismiss: () -> Void

    @FocusState private var isFocused: Bool
    @State private var keyMonitor: Any?

    var body: some View {
        PopoverMenu {
            VStack(alignment: .leading, spacing: 9) {
                Text("Archive \(Text(verbatim: "\u{201C}\(thread.displayTitle)\u{201D}").fontWeight(.semibold))?")
                    .font(.ui(.callout))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button("Delete", role: .destructive, action: onDelete)
                        .chromePillButton()
                        .help(Text(verbatim: Chrome.localized("Remove the thread and its history")))
                    Button("Archive", action: onArchive)
                        .chromePillButton(prominent: true)
                        .keyboardShortcut(.defaultAction)
                        .focusable()
                        .focused($isFocused)
                        .focusEffectDisabled()
                        .help(Text(verbatim: Chrome.localized("Move it to Archived (Return)")))
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 4)
        }
        .frame(width: 272)
        .onAppear {
            isFocused = true
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.window is ThreadWindow,
                      event.modifierFlags.intersection(KeyChord.allowedModifiers).isEmpty else { return event }
                switch event.keyCode {
                case 36, 76: onArchive() // Return, keypad Enter
                case 53: onDismiss() // Escape
                default: return event
                }
                return nil
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
}

/// What the delete popover asks: the thread by name, what stays, and the destructive choice
/// as a red row like the ellipsis menu's, with a second one for a thread's worktree.
private struct DeleteThreadPopover: View {
    let thread: ChatThread
    let onDelete: (_ removeWorktree: Bool) -> Void

    var body: some View {
        PopoverMenu {
            PopoverSectionHeader("Delete this thread?")
            PopoverNote(String(format: Chrome.localized("“%@” and its history will be removed. Files in your project stay as they are."), thread.displayTitle))
            PopoverDivider()
            PopoverItem("Delete thread", symbol: "trash", isDestructive: true) { onDelete(false) }
            if thread.worktreePath != nil, !thread.isHelper || thread.hydra?.hasOwnCopy == true {
                PopoverItem("Delete thread and worktree", symbol: "trash", isDestructive: true) { onDelete(true) }
            }
        }
        .frame(width: 280)
    }
}

/// What the rename popover asks: the title field and the choice, on the row itself
/// like the delete question. Clicking away keeps the thread's title.
private struct RenameThreadPopover: View {
    let title: String
    let heading: String
    let allowsEmpty: Bool
    let onRename: (String) -> Void
    let onCancel: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(title: String, heading: String = "Rename thread", allowsEmpty: Bool = false, onRename: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.title = title
        self.heading = heading
        self.allowsEmpty = allowsEmpty
        self.onRename = onRename
        self.onCancel = onCancel
        _text = State(initialValue: title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: Chrome.localized(heading))
                .font(.ui(.body, weight: .semibold))
            TextField("Title", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit { onRename(text) }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                Button("Rename") { onRename(text) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!allowsEmpty && text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { isFocused = true }
        .onExitCommand(perform: onCancel)
    }
}

private enum SidebarSection {
    case projects
    case tasks

    var title: String {
        switch self {
        case .projects: "Projects"
        case .tasks: "Tasks"
        }
    }
}

/// One entry of the sidebar list. Thread entries keep their id across affiliations.
private struct SidebarItem: Identifiable {
    enum Kind {
        case gap(CGFloat)
        case section(SidebarSection)
        case currentFocusHeader
        case empty(String)
        /// A project, with what a folded one shows: its threads and their helpers.
        case project(Project, count: Int)
        case header(String, isFirst: Bool)
        /// A thread, with its project's name in the activity layout, the threads it can be
        /// reordered among, and whether it has helpers to fold away.
        case thread(ChatThread, projectName: String?, projectIcon: ProjectIcon?, peers: [UUID]?, hasHelpers: Bool)
        /// A helper under its parent thread; the last one ends the connector.
        case helper(ChatThread, isLast: Bool)
        /// The parent's Hydra heads as glyph cards, ending the connector.
        case headCards(parent: ChatThread, heads: [ChatThread])
    }

    let id: String
    let kind: Kind
    var isNested: Bool = false

    static func id(for thread: ChatThread) -> String {
        thread.id.uuidString
    }
}

private extension AnyTransition {
    /// A row leaves at once and arrives once its neighbours have mostly made room, so rows moving past
    /// each other never draw over one another.
    static var sidebarRow: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeIn(duration: 0.18).delay(0.12)),
            removal: .opacity.animation(.easeOut(duration: 0.06))
        )
    }
}

private final class SidebarHeightBox {
    var value: CGFloat = 0
}

private struct ShelfRow: View {
    @Environment(AppModel.self) private var model
    @State private var renameEditor = ProjectIconEditorRequest()
    @State private var isHovering = false

    private var customTitle: String { model.settings.shelfTitle.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var displayTitle: String { customTitle.isEmpty ? Chrome.localized("Shelved projects") : customTitle }
    private var hasUnread: Bool {
        model.shelvedUnreadCount > 0
    }
    let count: Int
    let isActive: Bool
    let onOpen: () -> Void

    var body: some View {
        @Bindable var renameEditor = renameEditor
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Text(verbatim: displayTitle)
                    .font(.ui(.body, weight: .regular))
                    .foregroundStyle(Chrome.primaryText.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    if hasUnread {
                        Circle().fill(Chrome.accent).frame(width: 5, height: 5)
                    }
                    Text(verbatim: "\(count)")
                        .font(.ui(.subheadline).monospacedDigit())
                }
                .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .frame(height: Chrome.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(isActive || isHovering ? Chrome.overlay(0.06) : .clear)
                .animation(Chrome.hover, value: isActive)
                .animation(Chrome.hover, value: isHovering)
        }
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .accessibilityAddTraits(.isButton)
        .popover(isPresented: $renameEditor.isPresented, arrowEdge: .bottom) {
            RenameThreadPopover(title: displayTitle, heading: "Rename shelf", allowsEmpty: true, onRename: {
                model.settings.shelfTitle = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                renameEditor.isPresented = false
            }, onCancel: { renameEditor.isPresented = false })
                .presentedChrome()
        }
        .contextMenu { [weak renameEditor] in
            RowActionMenuButtons(actions: [
                RowAction(title: "Rename…", symbol: "pencil") { [weak renameEditor] in
                    Task { @MainActor [weak renameEditor] in
                        renameEditor?.isPresented = true
                    }
                },
            ])
        }
        .accessibilityLabel(Text(verbatim: displayTitle))
        .accessibilityValue(Text(verbatim: String(format: Chrome.localized("%lld projects"), Int64(count))))
    }
}

private struct ProjectRow: View, Equatable {
    @Environment(AppModel.self) private var model
    /// The project as the list last built it; `project` below is the live record.
    let snapshot: Project
    /// The row reads its own project through the model's per-project cell, so a change to
    /// it re-renders this row alone and a change to any other project does not reach it.
    /// The snapshot is the fallback for a project that has just been removed.
    private var project: Project { model.project(snapshot.id) ?? snapshot }
    /// What a folded project shows: its threads and the helpers under them, counted by the
    /// list once for every row rather than here, per row, over the whole library.
    let count: Int
    var togglesExpansion = true
    var isDragged = false
    var isShelved = false
    var magnifier: SidebarMagnifier? = nil

    @State private var isHovering = false
    @State private var isMenuPresented = false
    @State private var iconEditor = ProjectIconEditorRequest()
    @State private var isIconPopoverMounted = false

    var body: some View {
        let project = self.project
        let accessoryWidth: CGFloat = isShelved ? 60 : 40
        let showsActions = (isHovering || isMenuPresented) && !isDragged
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button {
            guard togglesExpansion else { return }
            withAnimation(Chrome.panelSlide) {
                model.updateProject(project.id) { $0.isExpanded.toggle() }
            }
        } label: {
            HStack(spacing: 8) {
                SidebarIconBadge {
                    if let icon = project.icon {
                        ProjectIconMark(icon: icon, size: 12)
                    } else {
                        SidebarSymbol("asset:sidebar-folder")
                    }
                }
                .frame(width: Chrome.iconSize, alignment: .center)
                Text(verbatim: project.name)
                    .font(.ui(.body, weight: .regular))
                    .foregroundStyle(isShelved ? Chrome.secondaryText : Chrome.primaryText.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .padding(.leading, Chrome.rowHorizontalPadding)
            .padding(.trailing, Chrome.rowHorizontalPadding)
            .frame(height: Chrome.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SidebarMagnify(id: project.id, magnifier: magnifier))
            .padding(.trailing, accessoryWidth)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(isHovering ? Chrome.overlay(0.06) : .clear)
                .animation(Chrome.hover, value: isHovering)
        }
        .overlay(alignment: .trailing) {
            Group {
                if showsActions {
                    HStack(spacing: 0) {
                        // Only unshelving gets a one-click button: a shelve button beside
                        // the ellipsis is too easy to hit by mistake, so shelving stays in the menus.
                        if project.isShelved {
                            Button {
                                withAnimation(Chrome.panelSlide) { model.setProjectShelved(project.id, false) }
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.ui(.subheadline, weight: .regular))
                                    .foregroundStyle(Chrome.secondaryText)
                                    .frame(width: 20, height: 20)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .help(Text(verbatim: Chrome.localized("Unshelve project")))
                            .accessibilityLabel(Text(verbatim: Chrome.localized("Unshelve project")))
                        }
                        RowActionsButton(actions: actions(), isPresented: $isMenuPresented)
                        Button {
                            model.newThread(in: project)
                        } label: {
                            RowAccessoryIcon("plus")
                        }
                        .buttonStyle(.plain)
                        .help(Text(verbatim: String(format: Chrome.localized("New thread in %@"), project.name)))
                    }
                } else if (isShelved || !project.isExpanded), count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.ui(.subheadline).monospacedDigit())
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.trailing, Chrome.rowHorizontalPadding - 6)
                }
            }
            .padding(.trailing, 6)
            .animation(Chrome.hover, value: isHovering)
        }
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .accessibilityAddTraits(.isButton)
        .background {
            if isDragged {
                shape
                    .fill(Chrome.overlay(0.12))
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            }
        }
        .scaleEffect(isDragged ? 1.02 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isDragged)
        .background {
            if iconEditor.isPresented || isIconPopoverMounted {
                DeferredPopoverAnchor(
                    isRequested: iconEditor.isPresented,
                    arrowEdge: .bottom,
                    onDismissRequest: { iconEditor.isPresented = false },
                    onAppear: { isIconPopoverMounted = true },
                    onDisappear: { isIconPopoverMounted = false }
                ) {
                    if let projectID = iconEditor.projectID, projectID == snapshot.id {
                        ProjectIconPicker(icon: Self.iconBinding(for: projectID, model: model))
                    }
                }
            }
        }
        // Snapshots only: the menu builder must not capture the row, so the AppKit menu it
        // builds cannot pin the row's state storage (and its responder with it) after dismiss.
        .contextMenu { [project, model, iconEditor] in
            let projectSnapshot = project
            let modelSnapshot = model
            RowActionMenuButtons(actions: Self.contextMenuActions(
                project: projectSnapshot,
                model: modelSnapshot,
                iconEditor: iconEditor
            ))
            // The pair that new chats in this project start on. The menu shows only when
            // there is a pair to choose. Value snapshots only, as above.
            let pairsSnapshot = modelSnapshot.hydraPickerPairs.map { pair in
                ProjectPairChoice(id: pair.id, title: HydraPairSummary.title(pair, registry: modelSnapshot.providers))
            }
            if !pairsSnapshot.isEmpty {
                Divider()
                Menu {
                    ProjectPairMenuItems(projectID: projectSnapshot.id, selectedID: projectSnapshot.hydraPairID, pairs: pairsSnapshot, model: modelSnapshot)
                } label: {
                    Label("Start new chats on", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
        }
    }

    /// The context menu's items, built from value snapshots with weak model captures: the
    /// AppKit menu outlives the right-click, so its callbacks must not retain the row.
    /// (The ellipsis popover keeps `actions()`; it is not an AppKit menu.)
    private static func contextMenuActions(project: Project, model: AppModel, iconEditor: ProjectIconEditorRequest) -> [RowAction] {
        [
            RowAction(title: "New thread", symbol: "plus.bubble") { [weak model, project] in
                guard let model else { return }
                model.newThread(in: project)
            },
            RowAction(title: "New thread in worktree", symbol: "square.stack.3d.up") { [weak model, project] in
                guard let model else { return }
                model.newThread(in: project, workspace: .worktree)
            },
            RowAction(title: "Reveal in Finder", symbol: "folder", startsGroup: true) { [weak model, path = project.path] in
                guard model != nil else { return }
                Workspace.revealInFinder(path)
            },
            changeIconAction(projectID: project.id, model: model, iconEditor: iconEditor),
            shelfAction(project: project, model: model),
            RowAction(title: "Remove project", symbol: "trash", isDestructive: true, startsGroup: true) { [weak model, project] in
                guard let model else { return }
                model.requestProjectDeletion(project)
            },
        ]
    }

    private func actions() -> [RowAction] {
        [
            RowAction(title: "New thread", symbol: "plus.bubble") { model.newThread(in: project) },
            RowAction(title: "New thread in worktree", symbol: "square.stack.3d.up") {
                model.newThread(in: project, workspace: .worktree)
            },
            RowAction(title: "Reveal in Finder", symbol: "folder", startsGroup: true) { Workspace.revealInFinder(project.path) },
            Self.changeIconAction(projectID: project.id, model: model, iconEditor: iconEditor),
            Self.shelfAction(project: project, model: model),
            RowAction(title: "Remove project", symbol: "trash", isDestructive: true, startsGroup: true) {
                model.requestProjectDeletion(project)
            },
        ]
    }

    private static func shelfAction(project: Project, model: AppModel) -> RowAction {
        RowAction(
            title: project.isShelved ? "Unshelve project" : "Shelve project",
            symbol: project.isShelved ? "arrow.uturn.backward" : "tray.and.arrow.down"
        ) { [weak model, projectID = project.id, shelved = !project.isShelved] in
            guard let model else { return }
            withAnimation(Chrome.panelSlide) { model.setProjectShelved(projectID, shelved) }
        }
    }

    private static func iconBinding(for projectID: UUID, model: AppModel) -> Binding<ProjectIcon?> {
        Binding(
            get: { [weak model] in model?.project(projectID)?.icon },
            set: { [weak model] icon in model?.updateProject(projectID) { $0.icon = icon } }
        )
    }

    static func == (lhs: ProjectRow, rhs: ProjectRow) -> Bool {
        lhs.snapshot == rhs.snapshot
            && lhs.count == rhs.count
            && lhs.togglesExpansion == rhs.togglesExpansion
            && lhs.isDragged == rhs.isDragged
            && lhs.isShelved == rhs.isShelved
            && lhs.magnifier === rhs.magnifier
    }

    private static func changeIconAction(projectID: UUID, model: AppModel, iconEditor: ProjectIconEditorRequest) -> RowAction {
        RowAction(title: "Change icon…", symbol: "face.smiling") { [weak model, weak iconEditor] in
            // Let the menu dismiss before presenting from the persistent project row.
            Task { @MainActor [weak model, weak iconEditor] in
                guard model?.project(projectID) != nil, let iconEditor else { return }
                iconEditor.projectID = projectID
                iconEditor.isPresented = true
            }
        }
    }
}

@Observable
private final class ProjectIconEditorRequest {
    var projectID: UUID?
    var isPresented = false
}

/// One pair as the submenu shows it: its id and its title.
private struct ProjectPairChoice: Identifiable {
    let id: UUID
    let title: String
}

/// The items of the project row's pair submenu: one per pair the picker offers, plus one
/// that removes the rule. A check mark shows the current choice. The view is a value and
/// holds the model it draws, so the callbacks capture it directly; there is no cycle.
private struct ProjectPairMenuItems: View {
    let projectID: UUID
    let selectedID: UUID?
    let pairs: [ProjectPairChoice]
    let model: AppModel

    var body: some View {
        Button { [projectID] in
            model.setHydraPair(nil, forProject: projectID)
        } label: {
            if selectedID == nil {
                Label("The chat's last combo", systemImage: "checkmark")
            } else {
                Text("The chat's last combo")
            }
        }
        Divider()
        ForEach(pairs) { pair in
            Button { [projectID, pairID = pair.id] in
                model.setHydraPair(pairID, forProject: projectID)
            } label: {
                if selectedID == pair.id {
                    Label(Chrome.localized(pair.title), systemImage: "checkmark")
                } else {
                    Text(verbatim: Chrome.localized(pair.title))
                }
            }
        }
    }
}

private enum ThreadRowMetrics {
    /// Indentation for thread rows and helpers under their project folder.
    static let folderIndent: CGFloat = 12
    static let detailedVerticalPadding: CGFloat = 7
    /// A helper's row under its parent: one small line, in either layout.
    static let helperHeight: CGFloat = 24
    /// Where the fold button sits, past the ellipsis.
    static let foldInset: CGFloat = 26
    /// The connector's column: the dotted line runs down it, under the parent's badge.
    static let connectorWidth: CGFloat = 28
    static let connectorLineX: CGFloat = 18
    /// A head's mark is the size of the project icon that leads a thread title, so one
    /// mark size reads down the whole sidebar.
    static let headGlyphSize: CGFloat = 14
    /// A head glyph plus the gap a card row keeps at its tightest.
    static let headGlyphPitch: CGFloat = 22
    /// The room a glyph's outcome badge takes past its frame: HydraGlyph rides the disc
    /// `0.3 × its diameter` out, a shade under 3 pt at this glyph size. A card row keeps
    /// it clear on its trailing side, so a badge never eats the card's own padding.
    static let headBadgeOverhang: CGFloat = 3
    /// Between a head card's glyph rows, and the card's own padding all round.
    static let headRowGap: CGFloat = 6
    static let headCardPadding: CGFloat = 6
    /// A head card's height for `rows` rows of glyphs: the rows, the gaps between them
    /// and the padding. The card reports its own height as it lays out; this stands in
    /// until the first measurement lands.
    static func headCardHeight(rows: Int) -> CGFloat {
        let rows = max(1, rows)
        return 2 * headCardPadding + CGFloat(rows) * headGlyphSize + CGFloat(rows - 1) * headRowGap
    }
}

/// A helper under the thread it was spawned from: one small line, joined to its parent by a
/// dotted connector that runs down the rows and ends at the last. The connector folds the
/// helpers away; the parent row's fold chevron unfolds them.
private struct SidebarHelperRow: View, Equatable {
    @Environment(AppModel.self) private var model
    /// The helper as the list last built it; `thread` below is the live record.
    let snapshot: ChatThread
    /// The row reads its own thread through the model's per-thread cell, so a change to it
    /// re-renders this row alone and a change to any other thread does not reach it. The
    /// snapshot is the fallback for a thread that has just been deleted.
    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }
    /// The last helper under its parent: the connector ends at this row.
    let isLast: Bool
    /// Carries rename/delete intents out of the AppKit menu without retaining row state.
    /// Held strongly: the box is the list's, not the row's, so holding it pins no row
    /// state, and a weak one could go nil under a menu still on screen.
    let menuRequests: SidebarMenuRequests
    let onFold: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let thread = self.thread
        // Through the thread's own cell: a selection change re-renders the two rows it
        // touches, not every row in the list.
        let isSelected = model.isSelected(thread.id)
        HStack(spacing: 0) {
            HelperConnector(endsHere: isLast, action: onFold)
                .frame(width: ThreadRowMetrics.connectorWidth, height: ThreadRowMetrics.helperHeight)
            SidebarHelperInteraction(
                isSelected: isSelected,
                onSelect: {
                    if !model.settings.hydraAutoOpensPanels && !thread.isHydraHead {
                        model.showSubagentPanel(thread.id)
                    } else {
                        model.openThread(thread.id)
                    }
                },
                onWarm: { model.warmDocuments([thread.id], urgent: true) },
                actions: makeActions,
                label:
                HStack(spacing: 6) {
                    // A head keeps its glyph, so the team reads at a glance under its lead,
                    // at the same size the card draws it.
                    if let head = thread.hydra {
                        HydraGlyph(persona: head.persona, size: ThreadRowMetrics.headGlyphSize, status: head.status)
                    }
                    ThreadBadge(thread: thread)
                    Text(verbatim: thread.displayTitle)
                        .font(.ui(.callout, weight: isSelected || thread.hasUnread ? .medium : .regular))
                        .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 0.96 : 0.8))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
            )
            // Snapshots only: the menu builder must not capture the row, so the AppKit menu
            // it builds cannot pin the row's state storage (and its responder with it).
            .contextMenu { [thread, model, menuRequests] in
                let threadSnapshot = thread
                let modelSnapshot = model
                let requestsSnapshot = menuRequests
                RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                    model: modelSnapshot,
                    thread: threadSnapshot,
                    requests: requestsSnapshot
                ))
            }
            .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        }
    }

    static func == (lhs: SidebarHelperRow, rhs: SidebarHelperRow) -> Bool {
        lhs.snapshot.id == rhs.snapshot.id
            && lhs.snapshot.title == rhs.snapshot.title
            && lhs.snapshot.updatedAt == rhs.snapshot.updatedAt
            && lhs.snapshot.isPinned == rhs.snapshot.isPinned
            && lhs.isLast == rhs.isLast
    }

    private func makeActions() -> [RowAction] {
        ThreadActions.make(model: model, thread: thread, onRename: onRename, onDelete: onDelete)
    }
}

private struct SidebarHelperInteraction<Label: View>: View {
    let isSelected: Bool
    let onSelect: () -> Void
    let onWarm: () -> Void
    let actions: () -> [RowAction]
    let label: Label

    @State private var isHovering = false
    @State private var isMenuPresented = false

    var body: some View {
        let showsActions = isHovering || isMenuPresented
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: onSelect) {
            label
                .padding(.leading, 6)
                .padding(.trailing, Chrome.rowHorizontalPadding + (showsActions ? 26 : 18))
                .frame(height: ThreadRowMetrics.helperHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    shape
                        .fill(isSelected ? Chrome.overlay(0.12) : (isHovering ? Chrome.overlay(0.06) : Color.clear))
                        .animation(Chrome.hover, value: isSelected)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            Group {
                if showsActions {
                    RowActionsButton(actions: actions(), isPresented: $isMenuPresented)
                }
            }
            .padding(.trailing, 6)
        }
        .hoverWarm(isHovering: $isHovering, onWarm: onWarm)
    }
}

@MainActor
private final class HeadCardsWidthState {
    var hasMeasured = false
}

private struct HeadCardsRow: View, Equatable {
    @Environment(AppModel.self) private var model
    let parentSnapshot: ChatThread
    let headSnapshots: [ChatThread]
    let isNested: Bool
    let menuRequests: SidebarMenuRequests
    let onFold: () -> Void

    @State private var measuredWidth: CGFloat?
    @State private var widthState = HeadCardsWidthState()
    /// The card shows the first twelve faces and keeps the rest behind the chevron: a
    /// long-running chat's team must not push the card half the sidebar tall.
    @State private var showsAllHeads = false

    /// Value inputs only: `onFold` is excluded, and live per-head updates reach each
    /// avatar through `HeadAvatarTile`.
    static func == (lhs: HeadCardsRow, rhs: HeadCardsRow) -> Bool {
        lhs.parentSnapshot.id == rhs.parentSnapshot.id
            && lhs.isNested == rhs.isNested
            && lhs.menuRequests === rhs.menuRequests
            && lhs.headSnapshots.elementsEqual(rhs.headSnapshots) {
                $0.id == $1.id && $0.createdAt == $1.createdAt && $0.hydra?.status == $1.hydra?.status
            }
    }

    /// Expected row width from the sidebar's known width and horizontal insets, so the
    /// first pass computes the same `perRow` as `.onGeometryChange`.
    private static func seededWidth(sidebarWidth: CGFloat, isNested: Bool) -> CGFloat {
        max(0, sidebarWidth - 2 * Chrome.listInset - (isNested ? ThreadRowMetrics.folderIndent : 0))
    }

    var body: some View {
        let mappedHeads: [ChatThread] = headSnapshots.map { (snapshot: ChatThread) -> ChatThread in
            model.thread(snapshot.id) ?? snapshot
        }
        let heads: [ChatThread] = SidebarView.orderedHeads(mappedHeads)
        let capped: Bool = heads.count > 12
        let visible: [ChatThread] = showsAllHeads ? heads : Array(heads.prefix(12))
        let width: CGFloat = measuredWidth ?? Self.seededWidth(sidebarWidth: model.sidebar.width, isNested: isNested)
        // The glyphs' room: the row's width less the connector's column and the card's
        // own padding, which is the same on both sides, less the room the last mark's
        // badge needs. The last glyph of a row needs its own 14 pt, not a whole 22 pt
        // pitch, so seven glyphs (7 x 14 + 6 x 8 = 146) and the badge's 3 pt fit the
        // 170 pt the card has at the sidebar's 210 pt minimum. Seven to a row when no
        // positive width is known yet.
        let cardInner: CGFloat = width - ThreadRowMetrics.connectorWidth - 2 * ThreadRowMetrics.headCardPadding
        let usable: CGFloat = cardInner - ThreadRowMetrics.headBadgeOverhang
        let perRow: Int = width == 0
            ? 7
            : max(1, Int((usable + ThreadRowMetrics.headGlyphPitch - ThreadRowMetrics.headGlyphSize) / ThreadRowMetrics.headGlyphPitch))
        // The marks share the card's inner width: a row stretches its gaps past the
        // tightest one until the last mark's badge sits on the card's padding, so the
        // room left of the first mark and right of the last one come out the same. A
        // short last row keeps the step of the rows above it.
        let tightGap: CGFloat = ThreadRowMetrics.headGlyphPitch - ThreadRowMetrics.headGlyphSize
        let rowGap: CGFloat = perRow > 1 && width > 0
            ? max(tightGap, (usable - CGFloat(perRow) * ThreadRowMetrics.headGlyphSize) / CGFloat(perRow - 1))
            : tightGap
        let rows: [[ChatThread]] = Self.chunk(visible, by: perRow)
        let cardRows: Int = rows.count + (capped ? 1 : 0)
        let cardHeight: CGFloat = ThreadRowMetrics.headCardHeight(rows: cardRows)
        let cardShape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        let headIDs: [UUID] = heads.map(\.id)
        HStack(spacing: 0) {
            HelperConnector(endsHere: true, action: onFold)
                .frame(
                    width: ThreadRowMetrics.connectorWidth,
                    height: cardHeight
                )
            VStack(alignment: .leading, spacing: ThreadRowMetrics.headRowGap) {
                ForEach(rows.indices, id: \.self) { (rowIndex: Int) in
                    HStack(spacing: rowGap) {
                        ForEach(rows[rowIndex], id: \.id) { (head: ChatThread) in
                            HeadAvatarTile(headID: head.id, fallback: head, menuRequests: menuRequests)
                                .equatable()
                        }
                    }
                    // The last mark's badge rides past its frame: the row trails it so the
                    // card's padding stays whole on that side.
                    .padding(.trailing, ThreadRowMetrics.headBadgeOverhang)
                }
                if capped {
                    let toggleHelp: String = showsAllHeads
                        ? Chrome.localized("Show fewer sub-agents")
                        : String(format: Chrome.localized("Show all %d sub-agents"), heads.count)
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { showsAllHeads.toggle() }
                    } label: {
                        Image(systemName: showsAllHeads ? "chevron.up" : "chevron.down")
                            .font(.ui(.caption2, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                            .frame(width: ThreadRowMetrics.headGlyphSize, height: ThreadRowMetrics.headGlyphSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: toggleHelp))
                }
            }
            .padding(ThreadRowMetrics.headCardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: cardHeight, alignment: .top)
            .background {
                cardShape.fill(Chrome.overlay(0.04))
            }
            .clipShape(cardShape)
            .animation(widthState.hasMeasured ? .snappy(duration: 0.18) : nil, value: cardRows)
        }
        .onGeometryChange(for: CGFloat.self, of: { (proxy: GeometryProxy) -> CGFloat in proxy.size.width }) { (newWidth: CGFloat) in
            guard newWidth > 0 else { return }
            let seeded = Self.seededWidth(sidebarWidth: model.sidebar.width, isNested: isNested)
            if !widthState.hasMeasured {
                if abs(newWidth - seeded) >= 0.5 {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        measuredWidth = newWidth
                    }
                    let state = widthState
                    Task { @MainActor in
                        state.hasMeasured = true
                    }
                } else {
                    widthState.hasMeasured = true
                }
                return
            }
            if measuredWidth != nil || abs(newWidth - seeded) >= 0.5 {
                if measuredWidth != newWidth {
                    measuredWidth = newWidth
                }
            }
        }
        .animation(Chrome.panelSlide, value: headIDs)
    }

    /// The heads in rows of `size`, in the order given; the last row takes the rest.
    private static func chunk(_ heads: [ChatThread], by size: Int) -> [[ChatThread]] {
        stride(from: 0, to: heads.count, by: size).map { Array(heads[$0 ..< min($0 + size, heads.count)]) }
    }
}

/// Leaf avatar tile inside `HeadCardsRow`: observes only this head's thread cell, selection
/// cell and runtime so a selection, approval, question or field change on one head never
/// rebuilds its siblings.
private struct HeadAvatarTile: View, Equatable {
    @Environment(AppModel.self) private var model
    let headID: UUID
    let fallback: ChatThread
    let menuRequests: SidebarMenuRequests

    static func == (lhs: HeadAvatarTile, rhs: HeadAvatarTile) -> Bool {
        lhs.headID == rhs.headID && lhs.menuRequests === rhs.menuRequests
    }

    var body: some View {
        let head = model.thread(headID) ?? fallback
        if let info = head.hydra {
            let waiting: ThreadActivityStatus? = hydraWaitingStatus(info.status, runtime: model.existingRuntime(for: headID))
            let isSelected: Bool = model.isSelected(headID)
            let helpText: String = waiting.map { "\(info.displayName) · \(Chrome.localized($0.title))" }
                ?? "\(info.persona.name) · \(info.task)"
            let accessibilityText: String = waiting.map { "\(info.displayName), \(Chrome.localized($0.title))" }
                ?? "\(info.persona.name), \(info.task)"
            Button {
                model.openThread(headID)
            } label: {
                Group {
                    if let waiting {
                        ThreadStatusMark(status: waiting)
                            .frame(width: ThreadRowMetrics.headGlyphSize, height: ThreadRowMetrics.headGlyphSize)
                    } else {
                        HydraGlyph(persona: info.persona, size: ThreadRowMetrics.headGlyphSize, isRunning: info.status == .running, status: info.status)
                    }
                }
                .background {
                    if isSelected {
                        Circle().fill(Chrome.overlay(0.14)).padding(-3)
                    }
                }
            }
            .buttonStyle(.plain)
            .modifier(HeadGlyphHover(onWarm: { model.warmDocuments([headID], urgent: true) }))
            .help(Text(verbatim: helpText))
            // Snapshots only: the menu builder must not capture the row, so the AppKit menu
            // it builds cannot pin the row's state storage (and its responder with it).
            .contextMenu { [head, model, menuRequests] in
                let threadSnapshot: ChatThread = head
                let modelSnapshot: AppModel = model
                let requestsSnapshot: SidebarMenuRequests = menuRequests
                RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                    model: modelSnapshot,
                    thread: threadSnapshot,
                    requests: requestsSnapshot
                ))
            }
            .accessibilityLabel(Text(verbatim: accessibilityText))
            .accessibilityAddTraits(.isButton)
        }
    }
}

private struct HeadGlyphHover: ViewModifier {
    let onWarm: () -> Void
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isHovering ? 1.18 : 1)
            .animation(Chrome.hover, value: isHovering)
            .hoverWarm(isHovering: $isHovering, onWarm: onWarm)
    }
}

private struct HoverWarmModifier: ViewModifier {
    @Binding var isHovering: Bool
    let onWarm: () -> Void
    @State private var warmTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                guard isHovering != hovering else { return }
                withAnimation(Chrome.hover) { isHovering = hovering }
                warmTask?.cancel()
                if hovering {
                    let onWarm = onWarm
                    warmTask = Task { @MainActor in
                        guard (try? await Task.sleep(for: .milliseconds(90))) != nil, !Task.isCancelled else { return }
                        onWarm()
                    }
                } else {
                    warmTask = nil
                }
            }
            .onDisappear {
                warmTask?.cancel()
                warmTask = nil
            }
    }
}

private extension View {
    func hoverWarm(isHovering: Binding<Bool>, onWarm: @escaping () -> Void) -> some View {
        modifier(HoverWarmModifier(isHovering: isHovering, onWarm: onWarm))
    }
}

/// A helper row under a thread being dragged moves with it, lifted the
/// same way, so the thread and its helpers travel as one block.
private struct RidesWithDraggedParent: ViewModifier {
    let parentID: UUID?
    let drag: RowDrag<UUID>

    func body(content: Content) -> some View {
        let rides = parentID != nil && drag.id == parentID
        content
            .offset(y: rides ? drag.visualOffset : 0)
            .zIndex(rides ? 1 : 0)
    }
}

/// The dotted connector beside a helper's row: down from the row above, and a tick to the
/// row. Where the helpers end it stops at the tick. The whole column folds the helpers away.
private struct HelperConnector: View {
    let endsHere: Bool
    let action: () -> Void

    @State private var isHovering = false

    static let style = StrokeStyle(lineWidth: 1, lineCap: .round, dash: [0.1, 3.6])

    static func color(hovering: Bool) -> Color {
        Chrome.secondaryText.opacity(hovering ? 0.9 : 0.45)
    }

    var body: some View {
        Button(action: action) {
            HelperConnectorShape(endsHere: endsHere)
                .stroke(Self.color(hovering: isHovering), style: Self.style)
                .animation(Chrome.hover, value: isHovering)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .help(Text(verbatim: Chrome.localized("Hide helpers")))
        .accessibilityLabel(Text("Hide helpers"))
    }
}

private struct HelperConnectorShape: Shape {
    let endsHere: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = ThreadRowMetrics.connectorLineX
        let midY = rect.midY
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: endsHere ? midY : rect.maxY))
        path.move(to: CGPoint(x: x, y: midY))
        path.addLine(to: CGPoint(x: rect.maxX - 2, y: midY))
        return path
    }
}

/// A thread in either sidebar layout. In the project layout it is one line with the thread's badge; in
/// the activity layout the project it belongs to shows underneath. It is the same row in both, so
/// switching layouts animates its height and contents rather than swapping one row for another.
private struct SidebarThreadRow: View, Equatable {
    @Environment(AppModel.self) private var model
    /// The thread as the list last built it; `thread` below is the live record.
    let snapshot: ChatThread
    /// The row reads its own thread through the model's per-thread cell, so a change to it
    /// re-renders this row alone and a change to any other thread does not reach it. The
    /// snapshot is the fallback for a thread that has just been deleted.
    private var thread: ChatThread { model.thread(snapshot.id) ?? snapshot }
    /// The project shown under the title in the activity layout; nil in the project layout.
    let projectName: String?
    /// The project's mark in the icon style: the folder or the picked emoji or symbol, in
    /// the slot in front of the title. Nil in the project-name style and the project layout.
    let projectIcon: ProjectIcon?
    /// Where the thread belongs, in the time's place at the row's end; set in current focus only.
    var tag: String? = nil
    var inPopover = false
    /// Carries rename/delete intents out of the AppKit menu without retaining row state.
    /// Held strongly: the box is the list's, not the row's, so holding it pins no row
    /// state, and a weak one could go nil under a menu still on screen.
    let menuRequests: SidebarMenuRequests
    var magnifier: SidebarMagnifier? = nil
    /// Lifted and following the pointer in a reorder.
    var isDragged = false
    /// Folds the helpers under this thread away or brings them back; nil when it has none.
    var onToggleFold: (() -> Void)?
    let onRename: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let thread = self.thread
        // Through the thread's own cell (see `AppModel.isSelected`): a selection change
        // re-renders the row that lost it and the row that gained it, no other. The
        // runtime read below is this thread's alone; `existingRuntime` observes nothing
        // of the model, and the runtime's fields are observed per runtime.
        let isSelected = model.isSelected(thread.id)
        let isDetailed = projectName != nil
        let isThreadCuesEnabled = model.settings.isThreadCuesEnabled
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        SidebarThreadInteraction(
            threadID: thread.id,
            title: thread.displayTitle,
            isHelper: thread.isHelper,
            inPopover: inPopover,
            isThreadCuesEnabled: isThreadCuesEnabled,
            isSelected: isSelected,
            isDetailed: isDetailed,
            tag: tag,
            isPinned: thread.isPinned,
            isDragged: isDragged,
            foldsHelpers: thread.foldsHelpers,
            updatedAt: thread.updatedAt,
            onSelect: {
                SidebarCuePeekController.shared.interruptAndHide()
                model.openThread(thread.id)
            },
            onWarm: { model.warmDocuments([thread.id], urgent: true) },
            onArchive: archive,
            onToggleFold: onToggleFold,
            actions: makeActions,
            label:
            ThreadRowFace(
                thread: thread,
                projectName: projectName,
                projectIcon: projectIcon,
                isSelected: isSelected,
                trailingClearance: 0
            ) {
                ThreadBadge(thread: thread)
            }
            .modifier(SidebarMagnify(id: thread.id, magnifier: magnifier))
        )
        // Lifted: a touch larger with a shadow, over an opaque fill so the rows sliding
        // underneath never show through. The queue's rows lift the same way.
        .background {
            if isDragged {
                shape
                    .fill(Chrome.overlay(0.12))
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            }
        }
        .scaleEffect(isDragged ? 1.02 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isDragged)
        // Snapshots only: the AppKit menu must not retain the row's state after dismiss.
        .contextMenu { [thread, model, menuRequests] in
            let threadSnapshot = thread
            let modelSnapshot = model
            let requestsSnapshot = menuRequests
            RowActionMenuButtons(actions: ThreadActions.makeContextMenu(
                model: modelSnapshot,
                thread: threadSnapshot,
                requests: requestsSnapshot
            ))
        }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    /// Value inputs only: closures and the frame holder are ignored, so the parent's
    /// re-evaluation skips rows whose thread did not change. Live state still reaches the
    /// body through the model's per-thread cells.
    static func == (lhs: SidebarThreadRow, rhs: SidebarThreadRow) -> Bool {
        lhs.snapshot.id == rhs.snapshot.id
            && lhs.snapshot.title == rhs.snapshot.title
            && lhs.snapshot.updatedAt == rhs.snapshot.updatedAt
            && lhs.snapshot.isPinned == rhs.snapshot.isPinned
            && lhs.projectName == rhs.projectName
            && lhs.tag == rhs.tag
            && lhs.inPopover == rhs.inPopover
            && lhs.isDragged == rhs.isDragged
            && (lhs.onToggleFold != nil) == (rhs.onToggleFold != nil)
    }

    /// Built when the ellipsis shows or the context menu opens, never on a plain render.
    private func makeActions() -> [RowAction] {
        ThreadActions.make(model: model, thread: thread, onRename: onRename, onDelete: onDelete)
    }

    // MARK: Archiving

    private func archive() {
        SidebarCuePeekController.shared.interruptAndHide()
        withAnimation(Chrome.panelSlide) { model.archive(thread.id) }
    }
}

private struct SidebarThreadInteraction<Label: View>: View {
    let threadID: UUID
    let title: String
    let isHelper: Bool
    let inPopover: Bool
    let isThreadCuesEnabled: Bool
    let isSelected: Bool
    let isDetailed: Bool
    let tag: String?
    let isPinned: Bool
    let isDragged: Bool
    let foldsHelpers: Bool
    let updatedAt: Date
    let onSelect: () -> Void
    let onWarm: () -> Void
    let onArchive: () -> Void
    let onToggleFold: (() -> Void)?
    let actions: () -> [RowAction]
    let label: Label

    @State private var isHovering = false
    @State private var isMenuPresented = false

    var body: some View {
        let showsActions = (isHovering || isMenuPresented) && !isDragged
        let showsFold = showsActions && onToggleFold != nil
        let actionClearance: CGFloat = 32 + (onToggleFold != nil ? 20 : 0)
        let nonTagClearance = max(actionClearance, isDetailed ? 18 : 52)
        let shape = RoundedRectangle(cornerRadius: Chrome.rowCornerRadius, style: .continuous)
        Button(action: onSelect) {
            SidebarTrailingClearanceLayout(
                hasTag: tag != nil,
                minTrailingClearance: actionClearance,
                fixedClearance: nonTagClearance,
                maxTagWidth: SidebarTagLabel.maxWidth,
                tagGap: 10,
                tagTrailingPadding: Chrome.rowHorizontalPadding
            ) {
                label
                if let tag {
                    SidebarTagLabel(text: tag, date: updatedAt)
                        .opacity(showsActions ? 0 : 1)
                        .allowsHitTesting(!showsActions)
                }
            }
            .background {
                // Only the fill animates with selection; the row's place is never animated from here.
                shape
                    .fill(isPinned && !isSelected ? Chrome.danger.opacity(0.10) : Chrome.overlay(fill))
                    .animation(Chrome.hover, value: isSelected)
            }
            .overlay {
                if isPinned && isSelected {
                    shape.fill(Chrome.danger.opacity(0.06))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if tag == nil, !isDetailed {
                RelativeTimeLabel(date: updatedAt)
                    .padding(.trailing, 6)
                    .opacity(showsActions ? 0 : 1)
                    .allowsHitTesting(!showsActions)
            }
        }
        .overlay(alignment: .trailing) {
            if showsActions || isMenuPresented {
                // Archive lives only in the menu: a row-level button was too easy to hit by accident.
                RowActionsButton(
                    actions: actions(),
                    isPresented: $isMenuPresented
                )
                .padding(.trailing, 6)
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
            }
        }
        // The helpers under the thread fold away and come back from here, as they do from the
        // connector beside them. The button sits before the ellipsis.
        .overlay(alignment: .trailing) {
            if let onToggleFold {
                let folded = foldsHelpers
                Button(action: onToggleFold) {
                    RowAccessoryIcon(folded ? "chevron.right" : "chevron.down")
                }
                .buttonStyle(.plain)
                .padding(.trailing, ThreadRowMetrics.foldInset)
                .opacity(showsFold ? 1 : 0)
                .allowsHitTesting(showsFold)
                .help(Text(verbatim: folded ? Chrome.localized("Show helpers") : Chrome.localized("Hide helpers")))
                .accessibilityLabel(Text(verbatim: folded ? Chrome.localized("Show helpers") : Chrome.localized("Hide helpers")))
            }
        }
        // The pointer resting on a row usually means a click is coming: decode its history now.
        .hoverWarm(isHovering: $isHovering, onWarm: onWarm)
        .sidebarCuePeek(
            threadID: threadID,
            title: title,
            isHelper: isHelper,
            inPopover: inPopover,
            isEnabled: isThreadCuesEnabled,
            isHovering: isHovering,
            isDragged: isDragged,
            isMenuPresented: isMenuPresented
        )
    }

    private var fill: Double {
        if isSelected { return 0.12 }
        return isHovering ? 0.06 : 0
    }
}

private struct SidebarSectionHeader: View {
    let section: SidebarSection
    let collapsed: Bool
    let isFirstInList: Bool
    let inPopover: Bool
    let onToggle: () -> Void
    let onAdd: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 5) {
                Text(verbatim: Chrome.localized(section.title))
                    .font(.ui(.callout, weight: .semibold))
                    .lineLimit(1)
                DisclosureChevron(collapsed: collapsed, hovering: isHovering)
            }
            .foregroundStyle(Chrome.secondaryText)
            .padding(.leading, Chrome.rowHorizontalPadding)
            .padding(.trailing, Chrome.rowHorizontalPadding + Chrome.iconSize)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Chrome.rowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: Chrome.localized(section.title)))
        .accessibilityValue(Text(verbatim: Chrome.localized(collapsed ? "Collapsed" : "Expanded")))
        .overlay(alignment: .trailing) {
            SidebarHeaderButton(
                symbol: "plus",
                hitSize: Chrome.iconSize,
                help: section == .projects ? "Add project" : "New task",
                action: onAdd
            )
            .padding(.trailing, Chrome.rowHorizontalPadding - (Chrome.iconSize - SidebarHeaderLayout.glyphWidth) / 2)
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)
            .animation(Chrome.hover, value: isHovering)
        }
        .onHover { isHovering = $0 }
        .modifier(SidebarHeaderLayout(
            // A later section's gap must exceed the 40pt rhythm of collapsed project rows,
            // or its header reads as part of the group above.
            topSpacing: isFirstInList ? (section == .projects && !inPopover ? 0 : 8) : 21
        ))
    }
}

/// A thread row's badge, title and project line. The archive ghost draws the same face.
private struct ThreadRowFace<Badge: View>: View {
    let thread: ChatThread
    /// The project under the title in the activity layout; nil in the project layout.
    let projectName: String?
    var projectIcon: ProjectIcon? = nil
    let isSelected: Bool
    /// The room left at the trailing end for the row's status, time or buttons.
    let trailingClearance: CGFloat
    /// The badge at the front of an open row in the project layout.
    @ViewBuilder let badge: Badge

    var body: some View {
        let isDetailed = projectName != nil
        HStack(spacing: 8) {
            badge
            .frame(width: Chrome.iconSize)
            .transition(.opacity)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let projectIcon, !isDetailed {
                        ProjectIconMark(icon: projectIcon, size: 12)
                    }
                    Text(verbatim: thread.displayTitle)
                        .font(.ui(size: 13, weight: thread.hasUnread || isSelected ? .medium : .regular))
                        .foregroundStyle(Chrome.primaryText.opacity(isSelected ? 1 : 0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if thread.isPinned {
                        SidebarSymbol("pin.fill", scale: 0.9)
                            .foregroundStyle(Chrome.secondaryText)
                    }
                }
                if let projectName {
                    HStack(spacing: 4) {
                        Image(systemName: thread.worktreePath == nil ? "folder" : "arrow.triangle.branch")
                            .font(.ui(.footnote))
                        Text(verbatim: projectName)
                            .font(.ui(.callout))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Chrome.secondaryText)
                    .transition(.opacity)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.leading, Chrome.rowHorizontalPadding)
        .padding(.trailing, Chrome.rowHorizontalPadding + trailingClearance)
        .padding(.vertical, isDetailed ? ThreadRowMetrics.detailedVerticalPadding : 0)
        .frame(minHeight: Chrome.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

private struct ThreadBadge: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread

    var body: some View {
        let runtime = model.existingRuntime(for: thread.id)
        let backgroundCount = runtime?.backgroundTasks.count ?? 0
        let runningHelp = runtime?.isRunning != true && backgroundCount > 0 ? (backgroundCount == 1 ? Chrome.localized("Waiting on a background task") : String(format: Chrome.localized("Waiting on %lld background tasks"), backgroundCount)) : nil
        ThreadStatusMark(status: threadActivityStatus(thread, runtime: runtime), runningHelp: runningHelp)
    }
}

/// Carries sidebar context-menu intents outside any row's @State. An AppKit context menu
/// outlives the right-click that opened it, so its callbacks must never retain a row's
/// state storage: menu -> closure -> row state -> view node -> menu responder is the back
/// edge that pinned ContextMenuResponder/NSMenu pairs after dismiss. Menu actions post a
/// value-type request here; the list takes it up. The rows and the menu hold this box
/// strongly: it belongs to the list, so nothing of a row hangs off it, and there is no
/// cycle back to the menu. Owned by the list's @State, touched on the main thread only.
@Observable
private final class SidebarMenuRequests {
    var rename: ChatThread?
    var delete: ChatThread?
}

/// What a thread row offers from its ellipsis popover and its context menu, in both sidebar layouts.
@MainActor
private enum ThreadActions {
    static func make(
        model: AppModel,
        thread: ChatThread,
        onRename: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> [RowAction] {
        var items = [RowAction(title: "Rename", symbol: "pencil") { onRename() }]
        // A helper keeps its place under its parent.
        if !thread.isHelper {
            items.append(RowAction(title: thread.isPinned ? "Unpin" : "Pin", symbol: thread.isPinned ? "pin.slash" : "pin") {
                withAnimation(Chrome.panelSlide) {
                    model.updateThread(thread.id) { $0.isPinned.toggle() }
                }
            })
        }
        items.append(RowAction(title: "Forward to new thread", symbol: "arrowshape.turn.up.right") {
            Task { await model.forwardThread(thread.id) }
        })
        if let path = thread.worktreePath {
            items.append(RowAction(title: "Reveal worktree in Finder", symbol: "folder") { Workspace.revealInFinder(path) })
        }
        items.append(RowAction(title: "Archive", symbol: "archivebox", startsGroup: true) {
            withAnimation(Chrome.panelSlide) { model.archive(thread.id) }
        })
        items.append(RowAction(title: "Delete…", symbol: "trash", isDestructive: true) { onDelete() })
        return items
    }

    /// Built from value snapshots with weak model captures: the AppKit menu must not
    /// retain row state. Rename and delete post to the list's request box.
    static func makeContextMenu(
        model: AppModel,
        thread: ChatThread,
        requests: SidebarMenuRequests
    ) -> [RowAction] {
        let threadID = thread.id
        var items = [RowAction(title: "Rename", symbol: "pencil") { [weak model, requests, thread] in
            guard model != nil else { return }
            requests.rename = thread
        }]
        // A helper keeps its place under its parent.
        if !thread.isHelper {
            let isPinned = thread.isPinned
            items.append(RowAction(title: isPinned ? "Unpin" : "Pin", symbol: isPinned ? "pin.slash" : "pin") { [weak model, threadID] in
                guard let model else { return }
                withAnimation(Chrome.panelSlide) {
                    model.updateThread(threadID) { $0.isPinned.toggle() }
                }
            })
        }
        items.append(RowAction(title: "Forward to new thread", symbol: "arrowshape.turn.up.right") { [weak model, threadID] in
            guard let model else { return }
            Task { await model.forwardThread(threadID) }
        })
        if let path = thread.worktreePath {
            items.append(RowAction(title: "Reveal worktree in Finder", symbol: "folder") { [weak model, path] in
                guard model != nil else { return }
                Workspace.revealInFinder(path)
            })
        }
        items.append(RowAction(title: "Archive", symbol: "archivebox", startsGroup: true) { [weak model, threadID] in
            guard let model else { return }
            withAnimation(Chrome.panelSlide) { model.archive(threadID) }
        })
        items.append(RowAction(title: "Delete…", symbol: "trash", isDestructive: true) { [weak model, requests, thread] in
            guard model != nil else { return }
            requests.delete = thread
        })
        return items
    }
}

private struct SidebarHeaderLayout: ViewModifier {
    static let glyphWidth: CGFloat = 14
    var topSpacing: CGFloat = 17

    func body(content: Content) -> some View {
        content
            // The list contributes the remaining 1pt between items.
            .padding(.top, topSpacing)
            .padding(.bottom, 3)
    }
}

private struct SidebarHeaderButton: View {
    var symbol: String = ""
    var asset: String? = nil
    var weight: Font.Weight? = nil
    var hitSize: CGFloat = Chrome.capsuleHeight
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            icon
                // The same ink as the toolbar's other glyphs (ChromeIconLabel, ChromeCircleButton).
                .foregroundStyle(Chrome.primaryText.opacity(isHovering ? 1 : 0.92))
                .frame(width: hitSize, height: hitSize)
                .background {
                    if isHovering, hitSize == Chrome.capsuleHeight {
                        Circle()
                            .fill(Chrome.overlay(0.08))
                            .shadow(color: Chrome.primaryText.opacity(0.1), radius: Chrome.capsuleVerticalPadding * 2, y: Chrome.capsuleVerticalPadding)
                            .padding(1)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: Chrome.localized(help)))
        .accessibilityLabel(Text(verbatim: Chrome.localized(help)))
        .background { NoWindowDragArea() }
        .onHover { hovering in
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let asset {
            Image(asset)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 17, height: 17)
        } else {
            Image(systemName: symbol)
                .font(weight.map { .ui(.callout, weight: $0) } ?? Chrome.iconFont)
        }
    }
}

private struct ActivityHeader: View {
    let title: String

    var body: some View {
        Text(verbatim: Chrome.localized(title))
            .font(.ui(.callout, weight: .semibold))
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, Chrome.rowHorizontalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(SidebarHeaderLayout())
    }
}

@MainActor
func threadActivityStatus(_ thread: ChatThread, runtime: ThreadRuntime?) -> ThreadActivityStatus {
    ThreadActivityStatus.resolve(
        lastStatus: thread.unreadStatus ?? thread.lastStatus,
        hasUnread: thread.hasUnread,
        needsApproval: !(runtime?.approvals.isEmpty ?? true),
        needsAnswer: runtime?.needsUserAnswer == true,
        isWorking: runtime?.isRunning == true || runtime?.hasWorkingHelpers == true || !(runtime?.backgroundTasks.isEmpty ?? true) || runtime?.isWaitingForLimit == true
    )
}

/// Every row's measured height, kept out of observation for the same reason: the list writes
/// one on every layout pass, and only a drag reads them. Unchanged reports are skipped,
/// so a width-only pass never touches the table.
private final class RowHeights {
    var values: [String: CGFloat] = [:]

    func note(_ id: String, _ height: CGFloat) {
        guard values[id] != height else { return }
        values[id] = height
    }
}

/// Search hits belonging to a project, or to Tasks when the project is nil.
private struct SidebarSearchResult: Identifiable {
    let project: Project?
    let threads: [ChatThread]
    let count: Int

    var id: String { project.map { "project-\($0.id)" } ?? "tasks" }
}

/// Owns scroll-freeze state outside `SidebarView`'s `@State` value fields so starting or
/// settling a scroll never invalidates `SidebarView.body`, and tracks non-scroll magnifier
/// disables so the 150 ms settle task always sees the latest state.
@MainActor
private final class SidebarScrollState {
    let isScrolling = ObservedValue(false)
    private var settleTask: Task<Void, Never>?
    private var isMagnifierBlockedOutsideScroll = false

    var isMagnifierDisabled: Bool {
        isScrolling.value || isMagnifierBlockedOutsideScroll
    }

    func setBlockedOutsideScroll(_ blocked: Bool, magnifier: SidebarMagnifier) {
        isMagnifierBlockedOutsideScroll = blocked
        magnifier.setDisabled(isMagnifierDisabled)
    }

    func noteScroll(magnifier: SidebarMagnifier) {
        if !isScrolling.value { isScrolling.value = true }
        magnifier.setDisabled(true)
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self, weak magnifier] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, let magnifier else { return }
            self.finishScroll(magnifier: magnifier)
        }
    }

    func finishScroll(magnifier: SidebarMagnifier) {
        settleTask?.cancel()
        settleTask = nil
        if isScrolling.value { isScrolling.value = false }
        magnifier.setDisabled(isMagnifierDisabled)
    }
}

/// Leaf scroll-freeze modifier: observes only `isScrolling` so toggling hit testing on
/// scroll start and settle never re-evaluates `SidebarView.body`.
private struct SidebarScrollHitTesting: ViewModifier {
    let isScrolling: ObservedValue<Bool>

    func body(content: Content) -> some View {
        content.allowsHitTesting(!isScrolling.value)
    }
}

/// An unchanged placement revision skips building placements altogether. On a placement
/// revision bump, archived threads are skipped and the non-archived threads are collected
/// once so every sidebar builder reuses that slice. Comparing the new `ThreadPlacement`
/// array against the cache avoids false-positive rebuilds; a monotonically increasing
/// generation lets `SidebarItemCache` compare a single `UInt64` instead of walking the
/// full `[ThreadPlacement]` array on every body.
private final class PlacementCache {
    private weak var source: AppModel?
    private var revision: UInt64?
    private var cached: [ThreadPlacement] = []
    private var foldedParentsWithHeads: Set<UUID> = []
    private var currentGeneration: UInt64 = 0
    private(set) var liveThreads: [ChatThread] = []

    @MainActor
    func generation(for model: AppModel) -> UInt64 {
        let nextRevision = model.sidebarPlacementRevision
        if source === model, revision == nextRevision { return currentGeneration }
        let modelChanged = source !== model
        source = model
        revision = nextRevision
        let threads = model.threadsUnobserved
        var nextLive: [ChatThread] = []
        var expandedParents: Set<UUID> = []
        for index in threads.indices where !threads[index].isArchived {
            let thread = threads[index]
            nextLive.append(thread)
            if !thread.foldsHelpers {
                expandedParents.insert(thread.id)
            }
        }
        liveThreads = nextLive
        var next: [ThreadPlacement] = []
        next.reserveCapacity(nextLive.count)
        var nextFoldedParentsWithHeads: Set<UUID> = []
        for thread in nextLive {
            if thread.isHydraHead,
               let parentID = thread.parentThreadID, !expandedParents.contains(parentID) {
                nextFoldedParentsWithHeads.insert(parentID)
                continue
            }
            next.append(ThreadPlacement(thread))
        }
        if !modelChanged, next == cached, nextFoldedParentsWithHeads == foldedParentsWithHeads {
            return currentGeneration
        }
        cached = next
        foldedParentsWithHeads = nextFoldedParentsWithHeads
        currentGeneration &+= 1
        return currentGeneration
    }

    @MainActor
    func liveThreads(for model: AppModel) -> [ChatThread] {
        _ = generation(for: model)
        return liveThreads
    }
}

/// The fields that decide where a thread sits in the list and how its group is ordered:
/// which project or parent it is under, whether it is shown at all, pinned or
/// folded, and the dates and orders the sorts read. A title, unread state or a head's
/// progress note changes none of them, so those never rebuild the list; the rows read
/// them through the model's per-thread cells instead.
private struct ThreadPlacement: Equatable {
    let id: UUID
    let projectID: UUID?
    let parentThreadID: UUID?
    let isArchived: Bool
    let isInPanel: Bool
    let isPinned: Bool
    let sortOrder: Double?
    /// The activity layout's own order within a day (see `placed`).
    let activityOrder: Double?
    let activityOrderDay: Date?
    let createdAt: Date
    let updatedAt: Date
    let foldsHelpers: Bool
    let isHydraHead: Bool
    let hydraIndex: Int?

    init(_ thread: ChatThread) {
        id = thread.id
        projectID = thread.projectID
        parentThreadID = thread.parentThreadID
        isArchived = thread.isArchived
        isInPanel = thread.isHydraHead ? false : thread.isInPanel
        isPinned = thread.isPinned
        sortOrder = thread.sortOrder
        activityOrder = thread.activityOrder
        activityOrderDay = thread.activityOrderDay
        createdAt = thread.createdAt
        updatedAt = thread.updatedAt
        foldsHelpers = thread.foldsHelpers
        isHydraHead = thread.isHydraHead
        hydraIndex = thread.hydra?.index
    }
}

/// The sidebar's built list, kept while its inputs stand, the way `TimelineBlockCache`
/// keeps a chat's blocks. The key holds each thread's placement (not the thread: a title
/// or a progress note is the row's to pick up) and the project array itself, so a render
/// that moved nothing costs one pass of comparisons and no filter or sort, and one that
/// did rebuilds exactly once. Owned by the list's @State, main thread only.
private final class SidebarItemCache {
    struct Key: Equatable {
        var placements: UInt64
        var projects: [Project]
        var reordersProjects: Bool
        var currentFocus: Bool
        var focusExpiryRevision: UInt64
        var retainedFocusIDs: Set<UUID>
        var projectsCollapsed: Bool
        var tasksCollapsed: Bool
        /// The tasks heading their section under "Needs attention".
        var attention: Set<UUID>
    }

    struct SearchKey: Equatable {
        var query: String
        var threadsRevision: UInt64
        var projectsRevision: UInt64
        var bodyMatchedIDs: Set<UUID>
    }

    private var normalKey: Key?
    private var normalItems: [SidebarItem] = []
    private var focusKey: Key?
    private var focusItems: [SidebarItem] = []
    private(set) var nextFocusExpiry: Date?
    private var helpersFor: UInt64?
    private var helpers: [UUID: [ChatThread]] = [:]
    private var tasksFor: UInt64?
    private var standaloneTasks: [ChatThread] = []
    private var standaloneTaskIDs: Set<UUID> = []
    private weak var searchSource: AppModel?
    private var searchKey: SearchKey?
    private var found: [SidebarSearchResult] = []
    /// Each thread's title lowercased once, for the search to match against; a thread
    /// keeps its entry until its title changes.
    private weak var titlesSource: AppModel?
    private var titlesRevision: UInt64?
    private var rawTitles: [UUID: String] = [:]
    private var titles: [UUID: String] = [:]
    private var projectsRevision: UInt64?
    private var projectsExpanded: [Bool] = []
    private var projectsExpandedRevision: UInt64 = 0

    @MainActor
    func expandedProjectsRevision(for model: AppModel) -> UInt64 {
        let rev = model.projectsRevision
        if rev == projectsRevision { return projectsExpandedRevision }
        projectsRevision = rev
        let expanded = model.projects.map(\.isExpanded)
        if expanded != projectsExpanded {
            projectsExpanded = expanded
            projectsExpandedRevision &+= 1
        }
        return projectsExpandedRevision
    }

    func items(
        for wanted: Key,
        now: Date = .now,
        build: () -> (items: [SidebarItem], nextFocusExpiry: Date?)
    ) -> [SidebarItem] {
        if wanted.currentFocus {
            if wanted == focusKey, !CurrentFocus.hasExpired(nextFocusExpiry, at: now) {
                return focusItems
            }
            let result = build()
            focusItems = result.items
            nextFocusExpiry = result.nextFocusExpiry
            focusKey = wanted
            return focusItems
        } else {
            if wanted == normalKey {
                return normalItems
            }
            let result = build()
            normalItems = result.items
            normalKey = wanted
            return normalItems
        }
    }

    func tasks(for placements: UInt64, find: () -> [ChatThread]) -> ([ChatThread], Set<UUID>) {
        if placements == tasksFor { return (standaloneTasks, standaloneTaskIDs) }
        let found = find()
        standaloneTasks = found
        standaloneTaskIDs = Set(found.map(\.id))
        tasksFor = placements
        return (standaloneTasks, standaloneTaskIDs)
    }

    /// The helper grouping, kept while the placements stand; `group` runs only when they changed.
    func helpers(for placements: UInt64, group: () -> [UUID: [ChatThread]]) -> [UUID: [ChatThread]] {
        if placements == helpersFor { return helpers }
        helpers = group()
        helpersFor = placements
        return helpers
    }

    @MainActor
    func search(
        for wanted: SearchKey,
        model: AppModel,
        find: ([UUID: String]) -> [SidebarSearchResult]
    ) -> [SidebarSearchResult] {
        if searchSource === model, wanted == searchKey { return found }
        found = find(lowercasedTitles(for: model))
        searchSource = model
        searchKey = wanted
        return found
    }

    @MainActor
    private func lowercasedTitles(for model: AppModel) -> [UUID: String] {
        let rev = model.threadsRevision
        if titlesSource === model, titlesRevision == rev { return titles }
        let threads = model.threadsUnobserved
        var nextRaw: [UUID: String] = [:]
        var nextLower: [UUID: String] = [:]
        nextRaw.reserveCapacity(threads.count)
        nextLower.reserveCapacity(threads.count)
        let untitled = ChatThread.untitled
        let lowercasedUntitled = AppText.localized(untitled).lowercased()
        let canReuse = titlesSource === model
        // Only a title that changed is lowercased again; the rest carry over.
        for thread in threads {
            nextRaw[thread.id] = thread.title
            if canReuse, rawTitles[thread.id] == thread.title, let kept = titles[thread.id] {
                nextLower[thread.id] = kept
            } else if thread.title == untitled {
                nextLower[thread.id] = lowercasedUntitled
            } else {
                nextLower[thread.id] = thread.title.lowercased()
            }
        }
        rawTitles = nextRaw
        titles = nextLower
        titlesSource = model
        titlesRevision = rev
        return titles
    }
}

/// The minute hand behind the sidebar's relative times. One tick for the whole list, read by
/// the time labels and nothing else, so an idle app keeps "3m" truthful without re-rendering
/// the rows around it.
@MainActor
@Observable
final class MinuteClock {
    static let shared = MinuteClock()

    private(set) var now = Date.now

    @ObservationIgnored private var tick: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            },
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            },
        ]
        if NSApp?.isActive != false {
            startLoop()
        }
    }

    isolated deinit {
        tick?.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func refresh() {
        now = Date.now
    }

    private func startLoop() {
        guard tick == nil else { return }
        tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
    }

    private func pause() {
        tick?.cancel()
        tick = nil
    }

    private func resume() {
        refresh()
        startLoop()
    }
}

/// Holds the rows' frame reports through the slides that the list's own body does not start.
private struct SlideHoldReaction: ViewModifier {
    let currentFocus: Bool
    let expandedProjectsRevision: UInt64
    let isReordering: Bool
    let hold: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: currentFocus) { _, _ in hold() }
            .onChange(of: expandedProjectsRevision) { _, _ in
                if !isReordering { hold() }
            }
    }
}

/// Mounts a SwiftUI `.popover` on a `Color.clear` background with the enclosing row's
/// exact bounds only while requested or until the popover's `onDisappear` runs, so rows at
/// rest carry zero `.popover` modifiers and dismissal never reads a binding on a torn-down view.
private struct DeferredPopoverAnchor<PopoverContent: View>: View {
    let isRequested: Bool
    let arrowEdge: Edge
    let onDismissRequest: () -> Void
    let onAppear: () -> Void
    let onDisappear: () -> Void
    @ViewBuilder let content: () -> PopoverContent

    @State private var isPresented = false

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .popover(
                isPresented: Binding(
                    get: { isPresented },
                    set: { newValue in
                        isPresented = newValue
                        if !newValue { onDismissRequest() }
                    }
                ),
                arrowEdge: arrowEdge
            ) {
                content()
                    .onAppear { onAppear() }
                    .onDisappear { onDisappear() }
            }
            .onAppear {
                if isRequested, !isPresented {
                    isPresented = true
                }
            }
            .onChange(of: isRequested) { _, requested in
                if isPresented != requested {
                    isPresented = requested
                }
            }
    }
}

/// Lays out a sidebar thread row and its optional Current focus tag in a single pass,
/// reserving only the tag's actual drawn width (up to `maxTagWidth`) or `minTrailingClearance`
/// so the title runs right up to short tags without a second `onGeometryChange` layout pass.
private struct SidebarTrailingClearanceLayout: Layout {
    let hasTag: Bool
    let minTrailingClearance: CGFloat
    let fixedClearance: CGFloat
    let maxTagWidth: CGFloat
    let tagGap: CGFloat
    let tagTrailingPadding: CGFloat

    private func metrics(subviews: Subviews, height: CGFloat?) -> (clearance: CGFloat, tagSize: CGSize) {
        guard hasTag, subviews.count >= 2 else {
            return (fixedClearance, .zero)
        }
        let tagSize = subviews[1].sizeThatFits(ProposedViewSize(width: maxTagWidth, height: height))
        let drawnWidth = min(tagSize.width, maxTagWidth)
        let tagInnerPadding = Chrome.rowHorizontalPadding - 6
        let clearance = max(minTrailingClearance, drawnWidth + tagInnerPadding + tagGap)
        return (clearance, tagSize)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let (clearance, tagSize) = metrics(subviews: subviews, height: proposal.height)
        let labelWidth = proposal.width.map { max(0, $0 - clearance) }
        let labelSize = label.sizeThatFits(ProposedViewSize(width: labelWidth, height: proposal.height))
        let width = proposal.width ?? (labelSize.width + max(clearance, min(tagSize.width, maxTagWidth) + tagTrailingPadding))
        let height = hasTag && subviews.count >= 2 ? max(labelSize.height, tagSize.height) : labelSize.height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let label = subviews.first else { return }
        let (clearance, _) = metrics(subviews: subviews, height: bounds.height)
        let labelWidth = max(0, bounds.width - clearance)
        label.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: labelWidth, height: bounds.height)
        )
        guard hasTag, subviews.count >= 2 else { return }
        subviews[1].place(
            at: CGPoint(x: bounds.maxX - tagTrailingPadding, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: maxTagWidth, height: bounds.height)
        )
    }
}

/// The project or task a thread belongs to, at the trailing end of its row in current focus.
/// The time it was last active moves to the tooltip.
private struct SidebarTagLabel: View {
    static let maxWidth: CGFloat = 76
    let text: String
    let date: Date

    var body: some View {
        Text(verbatim: text)
            .font(.ui(.subheadline))
            .foregroundStyle(Chrome.secondaryText.opacity(0.8))
            .lineLimit(1)
            .truncationMode(.tail)
            .help(Text(verbatim: "\(text) · \(RelativeTime.short(date, now: MinuteClock.shared.now))"))
    }
}

/// How long ago a thread was last active, at the trailing end of its row. A view of its own,
/// so the minute's tick re-renders this label alone.
private struct RelativeTimeLabel: View {
    let date: Date

    var body: some View {
        Text(verbatim: RelativeTime.short(date, now: MinuteClock.shared.now))
            .font(.ui(.subheadline).monospacedDigit())
            .foregroundStyle(Chrome.secondaryText.opacity(0.8))
            .padding(.trailing, Chrome.rowHorizontalPadding - 6)
    }
}
