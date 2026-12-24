import AppKit
import SwiftUI

struct ChatView: View {
    @Environment(\.chatColumnVisibility) private var columnVisibility
    @Environment(\.chatColumnInitialPaneSize) private var initialPaneSize
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Bindable var runtime: ThreadRuntime

    @State private var git = GitStatusModel()
    @State private var scrollChrome = ChromeScrollModel()
    @State private var scrollState = TimelineScrollState()
    /// Full column height. The timeline rail centres in this, so composer and
    /// queue growth never shifts it.
    @State private var columnHeight: CGFloat = 0
    /// The conversation pane (the timeline with the chat box, above any terminal), which
    /// the helper panel floats in.
    @State private var paneSize: CGSize = .zero
    /// The chat box with its tabs and cards, so a helper panel above it clears them.
    @State private var composerAreaHeight: CGFloat = 0
    /// The helper panel under the pointer while its handle is held; the same for the Hydra
    /// panel and any popped-out head panels. Objects, so a move re-lays out one panel.
    @State private var subagentDrag = PanelDragState()
    @State private var hydraDrag = PanelDragState()
    /// One drag state per popped-out head panel, keyed by head ID.
    @State private var poppedDrags: [UUID: PanelDragState] = [:]
    /// Resting fallback drag state before a newly popped panel's entry is registered.
    @State private var fallbackPoppedDrag = PanelDragState()
    /// One grip held at a time, whichever panel it is on.
    @State private var panelResize = PanelResizeState()
    /// Whether a panel is under the pointer right now, on any of the drag states above.
    ///
    /// While one is, the conversation stops answering hit tests. Every pointer move during
    /// a drag is a hover event, and SwiftUI answers one by walking the responder tree and
    /// rendering the view graph again — through the timeline, which is the largest tree in
    /// the window. With several panels open that walk is what makes a drag stutter: a spin
    /// report taken mid-drag spends 326 of 364 samples under NSHostingView.layout(), most
    /// of it in ViewGraphRootValueUpdater.render, reached from
    /// EventBindingManager.enqueueHoverUpdateIfNeeded.
    ///
    /// Nothing in the conversation needs to answer a hover while a panel is being moved,
    /// so for the length of the drag it does not.
    private var isMovingAPanel: Bool {
        subagentDrag.isDragging || hydraDrag.isDragging
            || fallbackPoppedDrag.isDragging
            || poppedDrags.values.contains { $0.isDragging }
    }
    /// When the team's panel came on screen, and whether it is lingering past its heads.
    /// Heads that go out and fall at the door leave the panel within a frame or two of
    /// its arrival, and a panel that flashed on and straight off again read as a glitch:
    /// once shown it stays at least `hydraMinimumPresence`, then goes with the same slide
    /// a finished head's panel goes with.
    private var effectivePaneSize: CGSize { paneSize == .zero ? initialPaneSize : paneSize }
    private var effectiveColumnHeight: CGFloat { columnHeight == 0 ? initialPaneSize.height : columnHeight }
    @Environment(\.chatColumnGlide) private var glide
    @State private var hydraShownSince: Date?
    @State private var hydraLingers = false
    @State private var hydraLingerTask: Task<Void, Never>?
    /// The thread the scene was last laid out for. A body pass on a different thread is a
    /// switch: panels and reserves snap to the new thread's layout rather than glide from
    /// the old one's, and the Hydra panel's linger is dropped rather than carried across.
    @State private var sceneThreadID: UUID?
    /// Tracks whether this column has been on screen long enough to have settled, kept in
    /// an observable box so a visibility flip only re-evaluates the small modifiers that
    /// gate snapping and animations rather than `ChatView.body`.
    @State private var reveal = ColumnRevealState()
    /// How long a shown column keeps snapping: a few frames, enough for the measurements
    /// that follow it, and short of anything that reads as the thread's own change.
    private static let showSettle: Duration = .milliseconds(180)

    private static let hydraMinimumPresence: TimeInterval = 1.6

    var body: some View {
        let thread = model.thread(runtime.threadID)
        let project = thread.flatMap { model.project($0.projectID) }
        // The thread and project are read here, once, and passed down as values: the timeline
        // rows and the composer never observe them, so a change to either re-renders this
        // body alone and the children only where what they were handed changed.
        let workingDirectory = thread.flatMap { try? model.executionDirectory(for: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        let directory = workingDirectory
        let title = thread?.displayTitle ?? ""
        // Who is in a panel comes from the model and changes rarely; the geometry
        // comes from the measured pane and changes every frame of a live resize.
        // Split, so a resize frame recomputes docks and reserves only, never the
        // thread lists.
        let members = PanelMembers(runtime: runtime, model: model)
        let threadSwitching = sceneThreadID != runtime.threadID
        let currentPaneSize = effectivePaneSize
        let currentColumnHeight = effectiveColumnHeight
        let scene = PanelScene(members: members, runtime: runtime, model: model, paneSize: currentPaneSize, composerAreaHeight: composerAreaHeight, holdsHydra: hydraLingers, preferredSize: livePreferredSize)
        let initialTimelineWidth = max(0, currentPaneSize.width - scene.reserve.leading - scene.reserve.trailing)
        // The team's panel as the model has it, before the linger below: what decides
        // whether the panel is held on a beat after its heads leave.
        let hydraPresent = !members.teamHeads.isEmpty && scene.isMeasured
        let canSlideBase = scene.isMeasured && !liveResize.isActive && !threadSwitching
        VStack(spacing: 0) {
            ThreadTimeline(
                runtime: runtime,
                scrollChrome: scrollChrome,
                scrollState: scrollState,
                projectName: project?.name ?? (thread?.affiliation == .standalone ? Chrome.localized("Task") : nil),
                workingDirectory: workingDirectory,
                supportsRewind: thread?.provider.supportsRewind ?? false,
                columnHeight: currentColumnHeight,
                // A panel docked on the left takes the rail's edge; the rail goes with it. So
                // does a pane too narrow for both: the column reads at up to 820 points and the
                // rail floats over its gutter, so under about 900 the two would overlap.
                showsMinimap: !scene.dockedSides.contains(.leading)
                    && (currentPaneSize == .zero || currentPaneSize.width - scene.reserve.leading - scene.reserve.trailing >= 900),
                usesTimelineTopFade: true
            )
            .equatable()
            .environment(\.chatColumnInitialTimelineWidth, initialTimelineWidth)
            // Hover costs a responder walk and a render of this whole tree; a panel being
            // dragged sends one per pointer move and needs none of them (see
            // `isMovingAPanel`).
            .allowsHitTesting(!isMovingAPanel)
            // The timeline is the one part swapped per thread: the column around it (chrome
            // row, chat box, panels, git status, measured sizes) stays mounted, so a switch
            // re-lays out nothing else. Only a recycled column's runtime ever changes, and
            // there the stack item takes this id, so the inset and overlays applied after it
            // (chat box, chrome row, panels) are rebuilt too; `ChatView`'s own state stays.
            .id(runtime.threadID)
            // The room the docked panels take from either side; the conversation and the
            // box centre in the rest, so they stay lined up with each other (see
            // `ReserveSlide` for how they get there without laying out on every frame).
            .modifier(ReserveSlide(reserve: scene.reserve, canSlideBase: canSlideBase, visibility: columnVisibility, reveal: reveal, panelResize: panelResize, runtime: runtime))
            .modifier(ChatColumnGlideOffset())
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ComposerArea(runtime: runtime, workingDirectory: workingDirectory)
                    .overlay(alignment: .top) {
                        JumpToLatestButton(scrollState: scrollState)
                    }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded() }) {
                        if composerAreaHeight != $0 { composerAreaHeight = $0 }
                    }
                    .onChange(of: composerAreaHeight) { oldValue, newValue in
                        // The area growing (the queued follow-ups tab expanding, a
                        // follow-up being queued, an approval card arriving) shrinks the
                        // timeline's viewport from its bottom edge. The timeline pulls its
                        // end to the new edge for a reader who is at it, and leaves a
                        // reader who scrolled up to read exactly where they are: the
                        // growth is the composer's, never the reader's cue to jump. Not off
                        // the first measurement or a thread switch's fresh scroll state.
                        guard newValue > oldValue + 0.5, !liveResize.isActive, oldValue > 0 else { return }
                        scrollState.noteComposerAreaGrowth()
                    }
                    .modifier(ReserveSlide(reserve: scene.reserve, canSlideBase: canSlideBase, visibility: columnVisibility, reveal: reveal, panelResize: panelResize, runtime: runtime, animatesWidth: true))
                    .modifier(ChatColumnGlideOffset())
                    .frame(minWidth: 0, maxWidth: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                ChatChromeRow(
                    runtime: runtime,
                    scrollChrome: scrollChrome,
                    title: title,
                    project: project,
                    directory: directory,
                    git: git,
                    titleLeading: scene.reserve.leading + max(20, (currentPaneSize.width - scene.reserve.leading - scene.reserve.trailing - 820) / 2)
                )
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    // Not before the pane has a size: the panel's spot comes from it.
                    if let subagent = scene.subagent, scene.showsSubagent, scene.isMeasured {
                        subagentPanel(subagent, scene: scene, project: project, threadSwitching: threadSwitching)
                    }
                }
                .modifier(SettledAnimation(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, animation: Chrome.panelSlide, value: scene.showsSubagent ? scene.subagent?.id : nil))
            }
            .overlay(alignment: .topLeading) {
                let showsHydraPanel = scene.showsHydra
                ZStack(alignment: .topLeading) {
                    if showsHydraPanel {
                        hydraPanel(scene: scene, workingDirectory: workingDirectory, project: project, threadSwitching: threadSwitching)
                            // Two threads with a team panel each: the panel is replaced,
                            // never one thread's heads morphed into the other's.
                            .id(runtime.threadID)
                    }
                }
                // Toggled from the Hydra button, dismissed, or its heads gone, the panel
                // fades and scales in place, whatever flipped it: keyed to the same flag
                // that shows it, so it can never leave in a frame under some other
                // transaction. The room the chat makes for it is animated by
                // `ReserveSlide` on its own, so nothing here reaches the column.
                .modifier(SettledAnimation(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, animation: Chrome.panelSlide, value: showsHydraPanel))
                .onChange(of: HydraPresence(threadID: runtime.threadID, present: hydraPresent)) { old, new in
                    hydraLingerTask?.cancel()
                    // A switch: whatever the last thread's panel was doing stays with it.
                    if old.threadID != new.threadID {
                        hydraLingers = false
                        hydraShownSince = new.present ? .now : nil
                        return
                    }
                    if new.present {
                        hydraShownSince = .now
                        hydraLingers = false
                        return
                    }
                    // Hidden by the reader (the Hydra button, within a beat of the panel
                    // showing): nothing to hold. The members leave the hidden panel's heads
                    // out, so a held panel here was an empty one with a zero on it.
                    guard !runtime.isHydraPanelHidden else {
                        hydraLingers = false
                        return
                    }
                    let shown = hydraShownSince.map { Date.now.timeIntervalSince($0) } ?? .infinity
                    let remaining = Self.hydraMinimumPresence - shown
                    guard remaining > 0 else { return }
                    hydraLingers = true
                    hydraLingerTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled else { return }
                        withAnimation(Chrome.panelSlide) { hydraLingers = false }
                    }
                }
                // The same tap while a held panel is still fading: it goes with the tap.
                .onChange(of: runtime.isHydraPanelHidden) { _, hidden in
                    guard hidden, hydraLingers else { return }
                    hydraLingerTask?.cancel()
                    withAnimation(Chrome.panelSlide) { hydraLingers = false }
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(scene.popped) { popped in
                        poppedPanel(popped, scene: scene, workingDirectory: workingDirectory, project: project, threadSwitching: threadSwitching)
                    }
                }
                .modifier(SettledAnimation(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, animation: Chrome.panelSlide, value: scene.popped.map(\.id)))
            }
            .overlay(alignment: .topTrailing) {
                ZStack(alignment: .topTrailing) {
                    if runtime.isChestOpen && !runtime.isChestPinned {
                        Color.clear
                            .contentShape(.rect)
                            .onTapGesture {
                                withAnimation(Chrome.panelSlide) {
                                    runtime.isChestOpen = false
                                }
                            }
                            .padding(.top, Chrome.chromeTopPadding + Chrome.capsuleHeight + 6)
                    }
                    if runtime.isChestOpen {
                        UtilityChestPanel(runtime: runtime, directory: directory, git: git, paneSize: currentPaneSize)
                            .padding(.top, Chrome.chromeTopPadding + Chrome.capsuleHeight + 8)
                            .padding(.trailing, Chrome.chromeHorizontalPadding)
                            .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
                    }
                }
                .modifier(SettledAnimation(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, animation: Chrome.panelSlide, value: runtime.isChestOpen))
            }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { newSize in
                if newSize != effectivePaneSize { paneSize = newSize }
            }
            // Free-floating panels are kept inside the pane while it shrinks, with no
            // animation; when the resize ends they land docked exactly (see below).
            .onChange(of: paneSize) {
                guard liveResize.isActive else { return }
                // The scene above was worked out for this pane size already.
                let layout = scene.layout
                subagentDrag.reclamp(in: layout)
                hydraDrag.reclamp(in: layout)
                fallbackPoppedDrag.reclamp(in: layout)
                for drag in poppedDrags.values { drag.reclamp(in: layout) }
            }
            // A sidebar or terminal-divider drag reshapes the pane per frame the way a
            // live resize does; the sidebar's toggle slide reshapes the pane per frame too;
            // the timeline and composer read one signal for both.
            .modifier(PaneResizingReaction(visibility: columnVisibility, runtime: runtime))
            // The conversation and the box are at their full width, and the rail is up, from
            // here on: a wider pane only moves them. A terminal spans the pane, and a panel on
            // the left or under the pointer is placed from its leading edge.
            .onChange(of: runtime.isTerminalVisible || scene.reserve.leading > 0 || isMovingAPanel
                ? CGFloat.infinity : 900 + scene.reserve.trailing, initial: true) { _, width in
                if glide !== ChatColumnGlide.still { glide.requiredPaneWidth = width }
            }
            // The pane's final size: docked panels land on their new docked spot, and
            // a free spot left outside is pulled back inside.
            .onChange(of: liveResize.isActive) { _, resizing in
                guard !resizing else { return }
                subagentDrag.reclamp(in: scene.layout)
                hydraDrag.reclamp(in: scene.layout)
                fallbackPoppedDrag.reclamp(in: scene.layout)
                for drag in poppedDrags.values { drag.reclamp(in: scene.layout) }
            }
            .onChange(of: scene.popped.map(\.id), initial: true) { _, ids in
                for id in ids where poppedDrags[id] == nil { poppedDrags[id] = PanelDragState() }
                for id in poppedDrags.keys where !ids.contains(id) { poppedDrags[id] = nil }
            }

            if runtime.isTerminalVisible {
                TerminalPanel(runtime: runtime)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        // The column stays mounted across a thread switch; only the timeline is swapped
        // (see its `.id(runtime.threadID)`). That swap must replace in place, never
        // slide or fade. Any transition here displaces every row, the composer and
        // the chrome row mid-flight, clips leading text, unseats the traffic lights
        // the chrome keeps room for, and doubles the title against itself.
        .transition(.identity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { newHeight in
            if newHeight != effectiveColumnHeight { columnHeight = newHeight }
        }
        .modifier(SettledAnimation(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, animation: Chrome.panelSlide, value: runtime.isTerminalVisible))
        .modifier(ColumnGitRefreshReaction(visibility: columnVisibility, runtime: runtime, directory: directory, git: git))
        // The column is not rebuilt on a thread switch, so what belonged to the previous
        // thread's timeline and panels starts fresh here. The measured sizes
        // (`columnHeight`, `paneSize`, `composerAreaHeight`) are the pane's, not the
        // thread's, and stay.
        .onChange(of: runtime.threadID) {
            if runtime.isChestOpen && !runtime.isChestPinned {
                runtime.isChestOpen = false
            }
            sceneThreadID = runtime.threadID
            hydraLingerTask?.cancel()
            if hydraLingers { hydraLingers = false }
            scrollChrome.update(travel: 0)
            scrollState.reset()
            subagentDrag.reset()
            hydraDrag.reset()
            fallbackPoppedDrag.reset()
            for drag in poppedDrags.values { drag.reset() }
            let activePopped = scene.popped.map(\.id)
            if activePopped.isEmpty {
                if !poppedDrags.isEmpty { poppedDrags = [:] }
            } else {
                poppedDrags = Dictionary(uniqueKeysWithValues: activePopped.map { ($0, PanelDragState()) })
            }
            panelResize.reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if runtime.isChestOpen && !runtime.isChestPinned {
                runtime.isChestOpen = false
            }
        }
        .onAppear { sceneThreadID = runtime.threadID }
        .modifier(ColumnSettleReaction(visibility: columnVisibility, reveal: reveal, runtime: runtime))
    }

    // MARK: - Floating panels

    /// The helper's panel in the single right column.
    private func subagentPanel(_ subagent: ChatThread, scene: PanelScene, project: Project?, threadSwitching: Bool) -> some View {
        let index = scene.columnIndexByID[.subagent] ?? 0
        let rest = scene.layout.rightColumnOrigin(indexFromBottom: index, reserve: scene.reserve)
        return ChatPlacedPanel(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, panelResize: panelResize, runtime: runtime, drag: subagentDrag, rest: rest, size: scene.layout.panelSize, resize: resizer(scene: scene)) {
            SubagentPanel(
                thread: subagent,
                size: scene.layout.panelSize,
                workingDirectory: (try? model.executionDirectory(for: subagent)).flatMap { $0.isEmpty ? nil : $0 },
                projectName: model.project(subagent.projectID)?.name ?? (subagent.affiliation == .standalone ? Chrome.localized("Task") : nil),
                onDrag: { translation in
                    let position = subagentDrag.move(by: translation, from: rest, in: scene.layout)
                    reorder(.subagent, at: position, scene: scene)
                },
                onDragEnd: {
                    if let heading = subagentDrag.release() {
                        reorder(.subagent, at: heading, scene: scene)
                    }
                },
                close: {
                    // The helper moves to the sidebar under this thread; its row opens with the
                    // same slide as the panel leaving.
                    withAnimation(Chrome.panelSlide) {
                        model.closeSubagent(subagent.id)
                    }
                }
            )
            // Inside the offset, so the panel grows in and fades out in place.
            .transition(Self.panelTransition)
        }
    }

    /// The team's panel at the base of the single right column.
    private func hydraPanel(scene: PanelScene, workingDirectory: String?, project: Project?, threadSwitching: Bool) -> some View {
        let index = scene.columnIndexByID[.hydra] ?? 0
        let rest = scene.layout.rightColumnOrigin(indexFromBottom: index, reserve: scene.reserve)
        return ChatPlacedPanel(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, panelResize: panelResize, runtime: runtime, drag: hydraDrag, rest: rest, size: scene.layout.panelSize, resize: resizer(scene: scene)) {
            HydraPanel(
                runtime: runtime,
                heads: scene.heads,
                size: scene.layout.panelSize,
                workingDirectory: workingDirectory,
                projectName: project?.name,
                onDrag: { translation in
                    let position = hydraDrag.move(by: translation, from: rest, in: scene.layout)
                    reorder(.hydra, at: position, scene: scene)
                },
                onDragEnd: {
                    if let heading = hydraDrag.release() {
                        reorder(.hydra, at: heading, scene: scene)
                    }
                },
                popOut: { id in
                    guard scene.canPopOutMore, !runtime.hydraPoppedHeadIDs.contains(id) else { return }
                    model.markRead(id, revision: model.thread(id)?.unreadRevision)
                    if poppedDrags[id] == nil { poppedDrags[id] = PanelDragState() }
                    withAnimation(Chrome.panelSlide) {
                        runtime.hydraPoppedHeadIDs.append(id)
                        if runtime.hydraSelectedHeadID == id { runtime.hydraSelectedHeadID = nil }
                    }
                },
                canPopOut: scene.canPopOutMore,
                dismiss: {
                    withAnimation(Chrome.panelSlide) {
                        model.dismissHydraHeads(of: runtime.threadID)
                    }
                }
            )
            .modifier(HydraCaptureFrame(threadID: runtime.threadID, liveResize: liveResize))
            .transition(Self.panelTransition)
        }
    }

    /// Where the team's panel sits, for the tour's captures only: the Hydra page zooms on
    /// it. Attached only when captures are on, so the everyday panel carries no geometry
    /// reader. Skipped while the window is resized: the frame moves every frame and the
    /// capture map is never read mid-drag.
    private struct HydraCaptureFrame: ViewModifier {
        let threadID: UUID
        let liveResize: WindowLiveResize

        func body(content: Content) -> some View {
            #if DEBUG
            if CaptureRun.isEnabled {
                content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    guard !liveResize.isActive else { return }
                    WebsiteCaptures.hydraPanelFrames[threadID] = frame
                }
            } else {
                content
            }
            #else
            content
            #endif
        }
    }

    /// A popped-out head's panel stacked in the single right column.
    private func poppedPanel(_ popped: ChatThread, scene: PanelScene, workingDirectory: String?, project: Project?, threadSwitching: Bool) -> some View {
        let index = scene.columnIndexByID[.popped(popped.id)] ?? 0
        let rest = scene.layout.rightColumnOrigin(indexFromBottom: index, reserve: scene.reserve)
        let drag = poppedDrags[popped.id] ?? fallbackPoppedDrag
        return ChatPlacedPanel(visibility: columnVisibility, reveal: reveal, threadSwitching: threadSwitching, panelResize: panelResize, runtime: runtime, drag: drag, rest: rest, size: scene.layout.panelSize, resize: resizer(scene: scene)) {
            HydraPanel(
                runtime: runtime,
                heads: [popped],
                size: scene.layout.panelSize,
                workingDirectory: workingDirectory,
                projectName: project?.name,
                isPoppedOut: true,
                onDrag: { translation in
                    let position = drag.move(by: translation, from: rest, in: scene.layout)
                    reorder(.popped(popped.id), at: position, scene: scene)
                },
                onDragEnd: {
                    if let heading = drag.release() {
                        reorder(.popped(popped.id), at: heading, scene: scene)
                    }
                },
                dismiss: {
                    // Back into the team panel, and onto its stage.
                    model.markRead(popped.id, revision: popped.unreadRevision)
                    withAnimation(Chrome.panelSlide) {
                        runtime.hydraPoppedHeadIDs.removeAll { $0 == popped.id }
                        runtime.panelStackOrder.removeAll { $0 == .popped(popped.id) }
                        runtime.hydraSelectedHeadID = popped.id
                    }
                }
            )
            .transition(Self.panelTransition)
        }
        .id(popped.id)
    }

    /// The grips of a panel anchored on the right edge (`.bottomTrailing`): pulling the left
    /// or top edge grows the panel leftwards and upwards. The size is kept in Settings for
    /// every chat's panels, fitted to this pane's room.
    private func resizer(scene: PanelScene) -> PanelResize {
        PanelResize(
            corner: .bottomTrailing,
            onResize: { translation, axes in
                let start = panelResize.begin(at: scene.layout.panelSize)
                // The pointer's travel runs right and down; anchored at bottom-trailing,
                // panels grow leftwards and upwards.
                var next = start
                if axes.contains(.width) { next.width -= translation.width }
                if axes.contains(.height) { next.height -= translation.height }
                panelResize.liveSize = scene.layout.fitted(next)
            },
            onResizeEnd: commitPanelResize,
            onReset: {
                withAnimation(Chrome.panelSlide) { model.settings.panelSize = nil }
            }
        )
    }

    /// The grip let go: the size it was pulled to is written to Settings once, exact.
    /// While the grip was held only `panelResize` changed, so the pointer moved the
    /// panel and the room it takes, not every chat's stored size.
    private func commitPanelResize() {
        if let size = panelResize.liveSize { model.settings.panelSize = size }
        panelResize.liveSize = nil
        panelResize.end()
    }

    /// The size the layout prefers while a grip is held, else nil for the stored one. The
    /// width is stepped to 12pt while held, so the timeline re-wraps a few times over a
    /// drag rather than every frame; the committed size keeps the exact value.
    private var livePreferredSize: CGSize? {
        guard panelResize.isActive, let live = panelResize.liveSize else { return nil }
        return CGSize(width: (live.width / 12).rounded() * 12, height: live.height)
    }

    /// A panel grows in and fades out in place.
    private static var panelTransition: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.92).combined(with: .opacity),
            removal: .scale(scale: 0.96).combined(with: .opacity)
        )
    }

    /// Reorders the held panel vertically within the single right column; panels never
    /// move to the leading side.
    private func reorder(_ id: FloatingPanelID, at position: CGPoint, scene: PanelScene) {
        let count = scene.orderedColumn.count
        guard count > 1, let currentIndex = scene.columnIndexByID[id] else { return }
        let targetIndex = scene.layout.rightColumnIndex(at: position, count: count)
        guard targetIndex != currentIndex else { return }
        var next = scene.orderedColumn
        next.remove(at: currentIndex)
        next.insert(id, at: targetIndex)
        if next != runtime.panelStackOrder {
            runtime.panelStackOrder = next
        }
    }
}

/// Makes room for the docked panels on either side and slides the content to its new
/// place, without laying it out at every width in between. Animating the padding itself
/// re-wrapped every visible message and the chat box on each frame of the spring, which
/// stuttered on a long conversation; here the padding snaps (one layout, at the final
/// width) and the content starts where it was and glides over on a transform, which
/// costs nothing per frame. The slide is keyed to a change in the room, never to a
/// measurement: a pane measured for the first time lays out in place, and a window resize
/// or a panel's width grip moves things at once, as they should (`slides` is off then).
/// What the Hydra linger watches: the team panel's presence, and which thread it is on.
private struct HydraPresence: Equatable {
    let threadID: UUID
    let present: Bool
}

extension EnvironmentValues {
    /// How far `ReserveSlide` has pushed its content off the column's leading edge right
    /// now: the leading room a docked panel takes plus the glide that carries the rows
    /// there. The minimap rail cancels it, so it stays on the edge while the rows move.
    @Entry var reserveSlideLeading: CGFloat = 0
    /// The glide alone, so a view can follow the snap and the glide with the rows but
    /// ignore the padding.
    @Entry var reserveSlideOffset: CGFloat = 0
}

@MainActor
@Observable
private final class ColumnRevealState {
    var hasSettled = false
    @ObservationIgnored var settleTask: Task<Void, Never>?
}

private struct ReserveSlide: ViewModifier {
    let reserve: PanelReserve
    let canSlideBase: Bool
    let visibility: ChatColumnVisibility
    let reveal: ColumnRevealState
    let panelResize: PanelResizeState
    let runtime: ThreadRuntime
    /// Whether the padding itself glides. The box is one pill and cheap to lay out, so
    /// its width follows the room; the conversation's rows are not, so its padding
    /// snaps and the offset below carries it.
    var animatesWidth = false

    @State private var offset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .modifier(ReserveSlideLayout(reserve: reserve, offset: offset))
            .modifier(ReserveSlideMotion(
                reserve: reserve,
                animatesWidth: animatesWidth,
                canSlideBase: canSlideBase,
                visibility: visibility,
                reveal: reveal,
                panelResize: panelResize,
                runtime: runtime,
                offset: $offset
            ))
    }
}

/// Applies the panel reserve padding, offset, and environment values while depending only
/// on `reserve` and `offset`, so sidebar slide edges and panel/reveal state flips never
/// rewrite these environment values above the timeline.
private struct ReserveSlideLayout: ViewModifier {
    let reserve: PanelReserve
    let offset: CGFloat

    func body(content: Content) -> some View {
        content
            .environment(\.reserveSlideLeading, reserve.leading)
            .environment(\.reserveSlideOffset, offset)
            .padding(.leading, reserve.leading)
            .padding(.trailing, reserve.trailing)
            .offset(x: offset)
    }
}

/// Decides whether reserve changes animate or glide, kept outside `ReserveSlideLayout`.
/// For the timeline (`animatesWidth == false`), motion state is read only when `reserve`
/// changes, so sidebar slides and visibility flips do not re-evaluate this modifier at all.
private struct ReserveSlideMotion: ViewModifier {
    @Environment(AppModel.self) private var model
    let reserve: PanelReserve
    let animatesWidth: Bool
    let canSlideBase: Bool
    let visibility: ChatColumnVisibility
    let reveal: ColumnRevealState
    let panelResize: PanelResizeState
    let runtime: ThreadRuntime
    @Binding var offset: CGFloat

    private var slides: Bool {
        guard canSlideBase, visibility.isShown, reveal.hasSettled else { return false }
        return !panelResize.isActive && !model.sidebar.isDragging && !model.sidebar.isSliding && !runtime.isTerminalResizing
    }

    func body(content: Content) -> some View {
        if animatesWidth {
            // Only a dock or undock glides; while a panel is dragged or resized the room
            // changes every frame, and the box follows the pointer without a spring.
            content.animation(slides ? Chrome.panelSlide : nil, value: reserve)
        } else {
            content.onChange(of: reserve) { old, new in
                // The column centres in the room left, so its centre moves by half the
                // change in the room on either side: start from where it was and glide.
                let shift = ((new.leading - new.trailing) - (old.leading - old.trailing)) / 2
                guard slides, shift != 0 else {
                    if offset != 0 { offset = 0 }
                    return
                }
                var snap = Transaction()
                snap.disablesAnimations = true
                withTransaction(snap) { offset -= shift }
                withAnimation(Chrome.panelSlide) { offset = 0 }
            }
        }
    }
}

extension ChatView {
    private struct ColumnGitRefreshReaction: ViewModifier {
        let visibility: ChatColumnVisibility
        let runtime: ThreadRuntime
        let directory: String?
        let git: GitStatusModel

        @State private var needsGitRefresh = false
        @State private var needsForcedGitRefresh = false

        func body(content: Content) -> some View {
            content
                .task(id: directory) {
                    guard let directory else {
                        needsGitRefresh = false
                        needsForcedGitRefresh = false
                        return
                    }
                    guard visibility.isShown else {
                        needsGitRefresh = true
                        needsForcedGitRefresh = false
                        return
                    }
                    needsGitRefresh = false
                    needsForcedGitRefresh = false
                    await git.refresh(directory, force: false)
                }
                .onChange(of: runtime.diffRevision) {
                    guard let directory else { return }
                    guard visibility.isShown else {
                        needsGitRefresh = true
                        needsForcedGitRefresh = true
                        return
                    }
                    needsGitRefresh = false
                    needsForcedGitRefresh = false
                    Task { await git.refresh(directory) }
                }
                .onChange(of: visibility.isShown) { _, shown in
                    guard shown, needsGitRefresh, let directory else { return }
                    let force = needsForcedGitRefresh
                    needsGitRefresh = false
                    needsForcedGitRefresh = false
                    Task { await git.refresh(directory, force: force) }
                }
        }
    }

    private struct ColumnSettleReaction: ViewModifier {
        let visibility: ChatColumnVisibility
        let reveal: ColumnRevealState
        let runtime: ThreadRuntime

        func body(content: Content) -> some View {
            content.onChange(of: visibility.isShown, initial: true) { _, shown in
                reveal.settleTask?.cancel()
                guard shown else {
                    reveal.hasSettled = false
                    if runtime.isChestOpen && !runtime.isChestPinned {
                        runtime.isChestOpen = false
                    }
                    return
                }
                reveal.settleTask = Task { @MainActor in
                    try? await Task.sleep(for: ChatView.showSettle)
                    guard !Task.isCancelled else { return }
                    reveal.hasSettled = true
                }
            }
        }
    }

    private struct SettledAnimation<Value: Equatable>: ViewModifier {
        let visibility: ChatColumnVisibility
        let reveal: ColumnRevealState
        let threadSwitching: Bool
        let animation: Animation
        let value: Value

        func body(content: Content) -> some View {
            let switching = threadSwitching || (visibility.isShown && !reveal.hasSettled)
            content.animation(switching ? nil : animation, value: value)
        }
    }

    private struct PaneResizingReaction: ViewModifier {
        @Environment(AppModel.self) private var model
        @Environment(WindowLiveResize.self) private var liveResize
        let visibility: ChatColumnVisibility
        let runtime: ThreadRuntime

        private var paneIsResizing: Bool? {
            guard visibility.isShown else { return nil }
            return model.sidebar.isDragging || model.sidebar.isSliding || runtime.isTerminalResizing
        }

        func body(content: Content) -> some View {
            content.onChange(of: paneIsResizing, initial: true) { _, dragging in
                guard visibility.isShown, let dragging else { return }
                liveResize.updatePaneResizing(dragging, owner: runtime.threadID)
            }
        }
    }

    /// Whether the panels follow the pointer with no spring: a panel grip, the sidebar's
    /// edge, or the terminal's divider is held, or the column is hidden. Kept out of
    /// `ChatView.body` so visibility and reveal flips only re-evaluate mounted panels.
    private struct ChatPlacedPanel<Content: View>: View {
        @Environment(AppModel.self) private var model
        let visibility: ChatColumnVisibility
        let reveal: ColumnRevealState
        let threadSwitching: Bool
        let panelResize: PanelResizeState
        let runtime: ThreadRuntime
        let drag: PanelDragState
        let rest: CGPoint
        let size: CGSize
        let resize: PanelResize?
        let content: Content

        init(
            visibility: ChatColumnVisibility,
            reveal: ColumnRevealState,
            threadSwitching: Bool,
            panelResize: PanelResizeState,
            runtime: ThreadRuntime,
            drag: PanelDragState,
            rest: CGPoint,
            size: CGSize,
            resize: PanelResize?,
            @ViewBuilder content: () -> Content
        ) {
            self.visibility = visibility
            self.reveal = reveal
            self.threadSwitching = threadSwitching
            self.panelResize = panelResize
            self.runtime = runtime
            self.drag = drag
            self.rest = rest
            self.size = size
            self.resize = resize
            self.content = content()
        }

        private var isHeld: Bool {
            guard visibility.isShown else { return true }
            return panelResize.isActive || model.sidebar.isDragging || model.sidebar.isSliding || runtime.isTerminalResizing
        }

        private var panelsSnap: Bool {
            threadSwitching || (visibility.isShown && !reveal.hasSettled)
        }

        var body: some View {
            PlacedPanel(drag: drag, rest: rest, size: size, content: content, resize: resize, isResizing: isHeld, panelsSnap: panelsSnap)
        }
    }
}

/// Which threads sit in the chat's floating panels. Read from the model once per
/// body, apart from the pane measurements: a live resize then re-lays out geometry
/// without walking any thread list again.
@MainActor
private struct PanelMembers {
    let subagent: ChatThread?
    let isDocked: Bool
    let teamHeads: [ChatThread]
    let poppedCandidates: [ChatThread]
    let isHydraHidden: Bool

    init(runtime: ThreadRuntime, model: AppModel) {
        // Both lists come from this chat's own children (see `panelHeads(of:)`), so a head
        // of another chat writing its status leaves this whole body alone.
        subagent = model.panelSubagent(of: runtime.threadID)
        isDocked = subagent != nil
        isHydraHidden = runtime.isHydraPanelHidden
        let team = isHydraHidden ? [] : model.panelHeads(of: runtime.threadID)
        teamHeads = team
        let maxPopped = max(0, team.count - 1)
        if maxPopped > 0, !runtime.hydraPoppedHeadIDs.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: team.map { ($0.id, $0) })
            var seen = Set<UUID>()
            var candidates: [ChatThread] = []
            candidates.reserveCapacity(min(maxPopped, runtime.hydraPoppedHeadIDs.count))
            for id in runtime.hydraPoppedHeadIDs where seen.insert(id).inserted {
                if let head = byID[id] {
                    candidates.append(head)
                    if candidates.count == maxPopped { break }
                }
            }
            poppedCandidates = candidates
        } else {
            poppedCandidates = []
        }
    }
}

/// Everything the chat's floating panels need in one place, worked out once per body:
/// which panels sit in the single right column, how many fit vertically, and the room they take.
@MainActor
private struct PanelScene {
    let layout: SubagentPanelLayout
    /// The helper this thread spawned, if it still has its panel open.
    let subagent: ChatThread?
    let isDocked: Bool
    /// Remaining heads in the bottom `.hydra` team panel.
    let heads: [ChatThread]
    /// Heads currently popped out into their own panels above the team panel in the right column.
    let popped: [ChatThread]
    let maxColumnPanels: Int
    let totalPanels: Int
    let canPopOutMore: Bool
    /// Ordered panels in the right column from bottom (index 0) to top.
    let orderedColumn: [FloatingPanelID]
    /// Index from the bottom (0 = bottom-most right panel, increasing upward).
    let columnIndexByID: [FloatingPanelID: Int]
    let isMeasured: Bool
    let showsSubagent: Bool
    let showsHydra: Bool
    let isHydraDocked: Bool
    /// The sides with a panel docked on them (never `.leading`).
    let dockedSides: [PanelDockSide]
    let reserve: PanelReserve

    /// `preferredSize` stands in for the stored size while a grip is held
    /// (see `PanelResizeState.liveSize`); nil reads Settings.
    init(members: PanelMembers, runtime: ThreadRuntime, model: AppModel, paneSize: CGSize, composerAreaHeight: CGFloat, holdsHydra: Bool = false, preferredSize: CGSize? = nil) {
        let geometry = Self.geometry(members: members, runtime: runtime, model: model, paneSize: paneSize, composerAreaHeight: composerAreaHeight, holdsHydra: holdsHydra, preferredSize: preferredSize)
        subagent = members.subagent
        isDocked = members.isDocked
        heads = geometry.heads
        popped = geometry.popped
        maxColumnPanels = geometry.maxColumnPanels
        totalPanels = geometry.totalPanels
        canPopOutMore = geometry.canPopOutMore
        orderedColumn = geometry.orderedColumn
        columnIndexByID = geometry.columnIndexByID
        isMeasured = geometry.isMeasured
        showsSubagent = geometry.showsSubagent
        showsHydra = geometry.showsHydra
        isHydraDocked = geometry.isHydraDocked
        dockedSides = geometry.dockedSides
        layout = geometry.layout
        reserve = geometry.reserve
    }

    /// The geometry alone, from the members and the measured pane: what a resize frame
    /// recomputes, with no model reads of its own.
    struct Geometry {
        let layout: SubagentPanelLayout
        let heads: [ChatThread]
        let popped: [ChatThread]
        let maxColumnPanels: Int
        let totalPanels: Int
        let canPopOutMore: Bool
        let orderedColumn: [FloatingPanelID]
        let columnIndexByID: [FloatingPanelID: Int]
        let isMeasured: Bool
        let showsSubagent: Bool
        let showsHydra: Bool
        let isHydraDocked: Bool
        let dockedSides: [PanelDockSide]
        let reserve: PanelReserve
    }

    /// `holdsHydra` keeps the team's panel in the scene after its heads have gone (see
    /// `ChatView.hydraLingers`), so the conversation keeps its room and the panel fades
    /// out over it rather than the column sliding out from under a panel still showing.
    static func geometry(members: PanelMembers, runtime: ThreadRuntime, model: AppModel, paneSize: CGSize, composerAreaHeight: CGFloat, holdsHydra: Bool = false, preferredSize: CGSize? = nil) -> Geometry {
        let isMeasured = paneSize != .zero
        let preferred = preferredSize ?? model.settings.panelSize
        let wantsHydra = (!members.teamHeads.isEmpty || holdsHydra) && isMeasured
        let wantsSubagent = members.isDocked && isMeasured
        let helperShowsProgress = members.subagent?.isHydraHead ?? true
        let compact = !model.settings.hydraShowsHeadDetails && helperShowsProgress && (wantsHydra || members.subagent != nil)
        let single = SubagentPanelLayout(pane: paneSize, composerAreaHeight: composerAreaHeight, stackDepth: 1, preferred: preferred, compact: compact)
        let maxColumnPanels = single.maxColumnPanels
        let baseCount = (wantsSubagent ? 1 : 0) + (wantsHydra ? 1 : 0)
        let poppedBudget = wantsHydra ? max(0, maxColumnPanels - baseCount) : 0
        let visiblePopped = Array(members.poppedCandidates.prefix(poppedBudget))
        let visiblePoppedIDs = Set(visiblePopped.map(\.id))
        let remainingHeads = members.teamHeads.filter { !visiblePoppedIDs.contains($0.id) }

        var defaultColumn: [FloatingPanelID] = []
        if wantsHydra { defaultColumn.append(.hydra) }
        for head in visiblePopped { defaultColumn.append(.popped(head.id)) }
        if wantsSubagent { defaultColumn.append(.subagent) }

        let orderedAll = Self.orderColumn(defaultColumn, by: runtime.panelStackOrder)
        // Never force more base panels into the single right column than its height can hold:
        // when both a Hydra team panel and a plain helper panel exist in a 1-panel-tall pane,
        // keep only the top-priority panel visible until vertical room grows.
        let orderedColumn = Array(orderedAll.prefix(maxColumnPanels))
        let showsHydra = orderedColumn.contains(.hydra)
        let showsSubagent = orderedColumn.contains(.subagent)
        let isHydraDocked = showsHydra
        let columnIndexByID = Dictionary(uniqueKeysWithValues: orderedColumn.enumerated().map { ($1, $0) })
        let totalPanels = orderedColumn.count
        let canPopOutMore = isHydraDocked && remainingHeads.count > 1 && totalPanels < maxColumnPanels

        let layout = SubagentPanelLayout(
            pane: paneSize,
            composerAreaHeight: composerAreaHeight,
            stackDepth: max(1, totalPanels),
            preferred: preferred,
            compact: compact
        )
        let reserve = PanelReserve(leading: 0, trailing: totalPanels > 0 ? layout.composerReserve : 0)
        let dockedSides: [PanelDockSide] = totalPanels > 0 ? [.trailing] : []

        return Geometry(
            layout: layout,
            heads: remainingHeads,
            popped: visiblePopped,
            maxColumnPanels: maxColumnPanels,
            totalPanels: totalPanels,
            canPopOutMore: canPopOutMore,
            orderedColumn: orderedColumn,
            columnIndexByID: columnIndexByID,
            isMeasured: isMeasured,
            showsSubagent: showsSubagent,
            showsHydra: showsHydra,
            isHydraDocked: isHydraDocked,
            dockedSides: dockedSides,
            reserve: reserve
        )
    }

    static func orderColumn(_ defaultColumn: [FloatingPanelID], by stackOrder: [FloatingPanelID]) -> [FloatingPanelID] {
        guard !stackOrder.isEmpty, defaultColumn.count > 1 else { return defaultColumn }
        let active = Set(defaultColumn)
        var seen = Set<FloatingPanelID>()
        var ordered: [FloatingPanelID] = []
        ordered.reserveCapacity(defaultColumn.count)
        if active.contains(.hydra), !stackOrder.contains(.hydra) {
            ordered.append(.hydra)
            seen.insert(.hydra)
        }
        for id in stackOrder where active.contains(id) && seen.insert(id).inserted {
            ordered.append(id)
        }
        for id in defaultColumn where seen.insert(id).inserted {
            ordered.append(id)
        }
        return ordered
    }
}

/// The "jump to latest" button floating above the chat box while the reader is scrolled up.
struct JumpToLatestButton: View {
    let scrollState: TimelineScrollState

    var body: some View {
        if scrollState.showsJumpButton {
            ChromeCircleButton(symbol: "arrow.down", help: "Jump to latest") {
                scrollState.jumpToLatest()
            }
            .pointerStyle(.default)
            .padding(.bottom, 10)
            .frame(height: 0, alignment: .bottom)
            .transition(
                .asymmetric(
                    insertion: .scale(scale: 0.6).combined(with: .opacity).combined(with: .offset(y: 10)),
                    removal: .scale(scale: 0.85).combined(with: .opacity).combined(with: .offset(y: 6))
                )
            )
        }
    }
}

/// The sticky glass controls across the top of the conversation.
private struct ChatChromeRow: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let scrollChrome: ChromeScrollModel
    let title: String
    let project: Project?
    let directory: String?
    let git: GitStatusModel
    let titleLeading: CGFloat

    var body: some View {
        // Follows the buttons, not the sidebar's state: they leave for the sidebar only once it
        // is wide enough to hold them, and the row closes up as they go.
        let sidebarVisible = model.sidebar.holdsTrafficLights
        // Mid-slide the header's own toggle is still riding the sidebar's edge; a pair
        // inserted here doubled it at the window's left and came in on the row's
        // still-opening padding — the ghost jump. They appear once the slide settles.
        let showsSidebarControls = !sidebarVisible && !model.sidebar.isSliding
        chromeRowContent(sidebarVisible: sidebarVisible, showsSidebarControls: showsSidebarControls)
        // With the sidebar hidden the native window buttons sit over this row, so it steps clear of them.
        .padding(.leading, sidebarVisible ? 0 : WindowChrome.collapsedTrafficLightClearance - Chrome.chromeHorizontalPadding)
        .padding(.horizontal, Chrome.chromeHorizontalPadding)
        .padding(.top, Chrome.chromeTopPadding)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .pointerStyle(.default)
        .animation(Chrome.panelSlide, value: sidebarVisible)
        .animation(.softAppear, value: showsSidebarControls)
    }

    @ViewBuilder
    private func chromeRowContent(sidebarVisible: Bool, showsSidebarControls: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            // With the sidebar away, its toggle and thread list remain available.
            if showsSidebarControls {
                SidebarToggleButton(inSidebar: false)
                    .modifier(ChatColumnGlideOffset(share: 1))
                    .transition(.softAppear)
                ThreadsButton()
                    .modifier(ChatColumnGlideOffset(share: 1))
                    .transition(.softAppear)
            }
            HStack(alignment: .center, spacing: 8) {
                ChatChromeTitle(runtime: runtime, title: title)
                    // The thread's title cuts on a switch; it must never crossfade.
                    // Animated, the old and new titles ghost over each other
                    // mid-flight. Scroll progress still drives it per frame.
                    .animation(nil, value: title)
                if let directory, git.directory == directory, git.isRepository {
                    ChatChromeBranchTag(runtime: runtime, directory: directory, git: git)
                        .layoutPriority(1)
                }
                ChatChromeCueTag(runtime: runtime)
                    .layoutPriority(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .padding(.leading, titleInset(sidebarVisible: sidebarVisible))
            // The title sits over the conversation's edge and glides with it; the controls
            // keep to the window's.
            .modifier(ChatColumnGlideOffset())
            // Keep one unconditional path so Creation switches preserve top-controls identity.
            // macOS 26+ GlassEffectContainer clips overhanging content inside child glass surfaces
            // when a sibling interactive glass button is pressed and hoists container glass over
            // post-glass overlays, so each top-right control keeps its own glass surface and badges
            // sit outside the glass both unclipped and on top.
            topControls
                .fixedSize()
        }
    }

    private var topControls: some View {
        HStack(spacing: 8) {
            agentControls
            ChromeCapsule {
                ChromeIconButton(symbol: "square.grid.2x2", isActive: runtime.isChestOpen, help: "Toolbox") {
                    withAnimation(Chrome.panelSlide) {
                        runtime.toggleToolbox()
                    }
                }
            }
            ChromeCapsule {
                ChromeIconButton(
                    symbol: "gearshape",
                    help: LidSleepController.shared.isSleepDisabled ? "Lid-close sleep is off" : "Settings"
                ) {
                    WindowManager.shared.showSettings()
                }
            }
            .overlay(alignment: .topTrailing) {
                if LidSleepController.shared.isSleepDisabled {
                    LidSleepDisabledDot()
                        .allowsHitTesting(false)
                } else if UpdateChecker.shared.updateAvailable {
                    UpdateAvailableDot()
                        .allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder
    private var agentControls: some View {
        // Sub-agent modes are chosen in the model card; these controls only open their panels.
        if let thread = model.thread(runtime.threadID), !thread.isHelper, !model.panelHeads(of: thread.id).isEmpty {
            HydraButton(thread: thread, runtime: runtime)
                .transition(.softAppear)
        }
        if !model.settings.hydraAutoOpensPanels, runtime.hasWorkingHelpers,
           let helper = model.runningHelperOutsidePanel(of: runtime.threadID) {
            ChromeCapsule {
                Button {
                    model.showSubagentPanel(helper.id)
                } label: {
                    HStack(spacing: 5) {
                        ChromeIconLabel(symbol: "person.2")
                        MiniSpinner()
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: Chrome.localized("Show the sub-agent panel")))
                .accessibilityLabel(Text(verbatim: Chrome.localized("Show the sub-agent panel")))
                .accessibilityValue(Text(verbatim: Chrome.localized("Sub-agent working")))
            }
            .transition(.softAppear)
        }
    }

    private func titleInset(sidebarVisible: Bool) -> CGFloat {
        var leading = Chrome.chromeHorizontalPadding
        if !sidebarVisible {
            leading = WindowChrome.collapsedTrafficLightClearance
            leading += 2 * (Chrome.capsuleHeight + 10)
        }
        return max(0, titleLeading - leading)
    }
}

/// The thread title in the chrome row, next to the branch tag. A real Button so the
/// extended title bar (which drags the window from this row's gaps) never swallows the
/// click: buttons take their presses while the gaps around them still move the window.
/// Always visible; the scroll-faded compact title it replaces stayed invisible and
/// untappable at rest.
private struct ChatChromeTitle: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime
    let title: String

    @State private var isPresented = false
    @State private var isRenaming = false
    @State private var renameText = ""

    var body: some View {
        Button {
            renameText = title
            isPresented.toggle()
        } label: {
            Text(verbatim: title.isEmpty ? Chrome.localized("New thread") : title)
                .font(.ui(size: 16, weight: .semibold))
                .foregroundStyle(title.isEmpty ? Chrome.secondaryText : Chrome.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.vertical, 6)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: Chrome.localized("Thread title — click to copy or rename")))
        .accessibilityLabel(Text("Thread title"))
        .accessibilityAddTraits(.isButton)
        // The popover hangs off the title's own width, so it opens under the words;
        // the row's leftover width stays outside the button in the enclosing HStack.
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            PopoverMenu {
                PopoverSectionHeader("Thread title")
                PopoverItem("Copy title", symbol: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(title, forType: .string)
                }
                PopoverItem("Rename…", symbol: "pencil") {
                    renameText = title
                    isRenaming = true
                }
            }
        }
        .alert("Rename thread", isPresented: $isRenaming) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                model.rename(runtime.threadID, to: renameText)
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The sidebar's list in a popover, for a hidden sidebar: the same search, the same rows,
/// the same footer, at the sidebar's own width. Picking a thread closes it.
private struct ThreadsButton: View {
    @Environment(AppModel.self) private var model
    @State private var isPresented = false

    var body: some View {
        ChromeCircleButton(symbol: "list.bullet", help: "Threads") {
            isPresented.toggle()
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SidebarView(inPopover: true, dismiss: { isPresented = false })
                .frame(width: model.sidebar.width, height: 560)
                .presentedChrome()
        }
        // The capture run hangs the list's still from the button, where the app shows it.
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if CaptureRun.isEnabled { WebsiteCaptures.threadsButtonFrame = frame }
        }
        #endif
    }
}

@MainActor
@Observable
final class GitStatusModel {
    private(set) var directory: String?
    private(set) var isRepository = false
    private(set) var status: GitStatus?
    private(set) var branches: [GitBranch] = []
    private(set) var remoteURL: URL?
    private(set) var activity: String?

    private struct Snapshot {
        var isRepository = false
        var status: GitStatus?
        var branches: [GitBranch] = []
        var remoteURL: URL?
        var fetchedAt = Date.now
    }

    /// The last read per directory, shared by every chat. Switching threads shows the branch at
    /// once and only runs git again when the read is stale, a turn changed files, or forced.
    private static var snapshots = RecentCache<String, Snapshot>(limit: 64)
    private static var memoryPressureObserver: (any NSObjectProtocol)?
    private static let freshness: TimeInterval = 30

    private static func installMemoryPressureObserverIfNeeded() {
        guard memoryPressureObserver == nil else { return }
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                snapshots = RecentCache(limit: 64)
            }
        }
    }

    func refresh(_ directory: String, force: Bool = true) async {
        Self.installMemoryPressureObserverIfNeeded()
        if self.directory != directory {
            self.directory = directory
            apply(Snapshot())
        }
        if let cached = Self.snapshots.value(for: directory) {
            apply(cached)
            if !force, Date.now.timeIntervalSince(cached.fetchedAt) < Self.freshness { return }
        }
        let git = Git(directory)
        var snapshot = Snapshot(isRepository: await git.isRepository())
        if snapshot.isRepository {
            async let status = git.status()
            async let branches = git.branches()
            async let remoteURL = git.remoteWebURL()
            snapshot.status = await status
            snapshot.branches = await branches
            snapshot.remoteURL = await remoteURL
        }
        snapshot.fetchedAt = .now
        Self.snapshots.insert(snapshot, for: directory)
        guard self.directory == directory, !Task.isCancelled else { return }
        apply(snapshot)
    }

    private func apply(_ snapshot: Snapshot) {
        isRepository = snapshot.isRepository
        status = snapshot.status
        branches = snapshot.branches
        remoteURL = snapshot.remoteURL
    }

    func perform(_ activity: String, _ work: () async throws -> Void) async -> Error? {
        self.activity = activity
        defer { self.activity = nil }
        do {
            try await work()
            return nil
        } catch {
            return error
        }
    }
}

private struct ChatChromeBranchTag: View {
    @Environment(\.colorScheme) private var colorScheme
    let runtime: ThreadRuntime
    let directory: String
    let git: GitStatusModel

    @State private var isHovering = false

    var body: some View {
        let isWorktree = runtime.thread?.worktreePath != nil
        let symbol = isWorktree ? "square.stack.3d.up" : "arrow.triangle.branch"
        let rawTitle = git.activity ?? git.status?.branch ?? "Detached"
        let displayTitle = Chrome.localized(rawTitle)
        let isChangesOpen = runtime.isChestOpen && runtime.chestTab == .changes
        let isHighlighted = isHovering || isChangesOpen
        let fillOpacity = isHighlighted
            ? (colorScheme == .dark ? 0.10 : 0.085)
            : (colorScheme == .dark ? 0.06 : 0.05)
        let pathText = runtime.thread?.worktreePath ?? directory
        let helpText = String(format: Chrome.localized("%@ - click to open Changes · Git"), "\(displayTitle) · \(pathText)")

        BranchTagWidthCap(maxWidth: 200) {
            Button {
                withAnimation(Chrome.panelSlide) {
                    if runtime.isChestOpen, runtime.chestTab == .changes, !runtime.isChestPinned {
                        runtime.isChestOpen = false
                    } else {
                        runtime.openGeneralChanges()
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image.themed(symbol)
                        .font(.ui(size: 10.5, weight: .regular))
                    Text(verbatim: displayTitle)
                        .font(.ui(size: 11.5, weight: .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(Chrome.primaryText.opacity(isHighlighted ? 0.80 : 0.52))
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule(style: .continuous).fill(Chrome.overlay(fillOpacity)))
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)
            .background { NoWindowDragArea() }
            .onHover { hovering in
                guard isHovering != hovering else { return }
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
            .help(Text(verbatim: helpText))
            .accessibilityLabel(Text(verbatim: displayTitle))
        }
    }
}

private struct BranchTagWidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let cappedWidth = min(proposal.width ?? maxWidth, maxWidth)
        let cappedProposal = ProposedViewSize(width: cappedWidth, height: proposal.height)
        return subview.sizeThatFits(cappedProposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        let cappedProposal = ProposedViewSize(width: min(bounds.width, maxWidth), height: bounds.height)
        subview.place(at: bounds.origin, anchor: .topLeading, proposal: cappedProposal)
    }
}
