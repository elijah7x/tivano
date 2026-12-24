import AppKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var voiceReveal: CGFloat = 0
    @State private var voiceStageShown = false

    var body: some View {
        let settingsShown: Bool = SettingsNavigation.shared.isPresented
        let workspaceShown: Bool = model.workspaces.isPresented
        let currentAlert: AppAlert? = model.alert
        let alertTitle: String = Chrome.localized(currentAlert?.title ?? "")
        let isAlertPresented = Binding<Bool>(
            get: { model.alert != nil },
            set: { (presented: Bool) in if !presented { model.alert = nil } }
        )
        let pendingApproval: RemoteMCPApprovalRequest? = model.remoteMCP.pendingApprovals.first
        let approvalTitle: String = String(
            format: Chrome.localized("Allow %@ to control Tivano?"),
            pendingApproval?.clientName ?? ""
        )
        let isApprovalPresented = Binding<Bool>(
            get: { model.remoteMCP.pendingApprovals.first != nil },
            set: { (_: Bool) in }
        )
        ZStack {
            if !workspaceShown {
                GlobalWeatherLayer()
            }
            standardLayout(settingsShown: settingsShown, workspaceShown: workspaceShown)
        }
        .background {
            RootSelectionReaction(model: model)
        }
        .background {
            let _ = model.settings.themeStyle
            WindowBackdrop(opacity: model.settings.backdropOpacity, wallpaper: WallpaperStore.shared.image)
        }
        .background {
            RootWindowChromeConfigurator(
                sidebar: model.sidebar,
                settingsShown: settingsShown,
                workspaceShown: workspaceShown
            )
        }
        .ignoresSafeArea()
        .overlay {
            if model.isCommandPalettePresented {
                CommandPalette()
            }
        }
        .onChange(of: model.voice.stageOpen, initial: true) { (_: Bool, open: Bool) in
            if open {
                voiceStageShown = true
                withAnimation(reduceMotion ? nil : VoiceStageMetrics.enter) { voiceReveal = 1 }
            } else if reduceMotion {
                voiceReveal = 0
                voiceStageShown = false
            } else {
                withAnimation(VoiceStageMetrics.exit) { voiceReveal = 0 } completion: {
                    if !model.voice.stageOpen { voiceStageShown = false }
                }
            }
        }
        .dropDestination(for: URL.self) { (urls: [URL], _: CGPoint) -> Bool in
            guard !settingsShown, !workspaceShown else { return false }
            return handleDrop(urls)
        }
        .alert(
            alertTitle,
            isPresented: isAlertPresented,
            presenting: currentAlert
        ) { (_: AppAlert) in
            Button("OK", role: .cancel) {}
        } message: { (alert: AppAlert) in
            Text(verbatim: Chrome.localized(alert.message))
        }
        .alert(
            approvalTitle,
            isPresented: isApprovalPresented,
            presenting: pendingApproval
        ) { (request: RemoteMCPApprovalRequest) in
            if request.requestedScopes.contains(.write) {
                Button("Allow full control") { model.remoteMCP.decide(request, .allow(request.requestedScopes)) }
            }
            Button("Allow read only") { model.remoteMCP.decide(request, .allow([.read])) }
            Button("Deny", role: .cancel) { model.remoteMCP.decide(request, .deny) }
        } message: { (request: RemoteMCPApprovalRequest) in
            let message: String = String(
                format: Chrome.localized("Code %@. Check that it matches the page in your browser. It returns to %@. Full control can create threads and send messages; approvals and questions still wait for you in Tivano."),
                request.code,
                request.redirectHost
            )
            Text(verbatim: message)
        }
    }

    private func standardLayout(settingsShown: Bool, workspaceShown: Bool) -> some View {
        let detailHidden = settingsShown || workspaceShown
        return HStack(spacing: 0) {
            RootSidebarContainer(
                sidebar: model.sidebar,
                settingsShown: settingsShown,
                workspaceShown: workspaceShown
            )

            ZStack {
                // The chat stays built underneath, including the streaming runtime and draft.
                DetailView()
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .opacity(1 - voiceReveal)
                    .allowsHitTesting(!model.voice.stageOpen)
                    .accessibilityHidden(model.voice.stageOpen)
                    // The sheet keeps to its own bounds. A conversation gliding sideways to make
                    // room for a panel (`ReserveSlide` carries it on an offset), a panel settling
                    // into a corner of a pane that just changed size, and rows re-wrapping in a
                    // live resize all reach past the sheet for a few frames, and drew over the
                    // sidebar or off the window's edge until they landed.
                    .clipped()
                    .opacity(detailHidden ? 0 : 1)
                    .allowsHitTesting(!detailHidden)
                    .accessibilityHidden(detailHidden)
                if voiceStageShown {
                    VoiceStage(reveal: voiceReveal)
                        .disabled(detailHidden || !model.voice.stageOpen)
                        .allowsHitTesting(model.voice.stageOpen && !detailHidden)
                        .opacity(detailHidden ? 0 : 1)
                        .accessibilityHidden(detailHidden || !model.voice.stageOpen)
                }
                if settingsShown {
                    SettingsDetail(page: SettingsNavigation.shared.page)
                        .transition(.opacity)
                }
            }
        }
        .overlay {
            if workspaceShown {
                WorkspaceScreen()
                    .opacity(settingsShown ? 0 : 1)
                    .disabled(settingsShown)
                    .allowsHitTesting(!settingsShown)
                    .accessibilityHidden(settingsShown)
            }
        }
        // While the sidebar is hidden, dragging the window's leading edge pulls it back out.
        .overlay(alignment: .leading) {
            CollapsedSidebarResizeHandle(sidebar: model.sidebar, settingsShown: detailHidden)
        }
        .overlay(alignment: .topLeading) {
            EmptyStateSidebarToggle(sidebar: model.sidebar, settingsShown: detailHidden)
        }
    }

    @discardableResult
    private func handleDrop(_ urls: [URL]) -> Bool {
        var folders: [URL] = []
        var files: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(url) } else { files.append(url) }
        }
        var lastProject: Project?
        for folder in folders { lastProject = model.addProject(at: folder) }
        if let lastProject { model.newThread(in: lastProject) }
        if !files.isEmpty, let threadID = model.selectedThreadID {
            Storage.attach(files.map(AttachmentSource.file), to: Bindable(model.runtime(for: threadID)).draft.attachments)
        }
        return !folders.isEmpty || !files.isEmpty
    }
}

/// Reacts to thread selection changes without subscribing `RootView.body` to `selectedThreadID`.
private struct RootSelectionReaction: View {
    let model: AppModel

    var body: some View {
        // Initial library restoration must not dismiss an About deep link after relaunch.
        Color.clear
            .onChange(of: model.selectedThreadID) { (old: UUID?, _: UUID?) in
                if old != nil { WindowManager.shared.hideSettings() }
                model.voice.setStageOpen(false)
            }
    }
}

/// Observes `SidebarLayout` for the window chrome without subscribing `RootView.body`.
private struct RootWindowChromeConfigurator: View {
    let sidebar: SidebarLayout
    let settingsShown: Bool
    let workspaceShown: Bool

    var body: some View {
        WindowChromeConfigurator(
            sidebarVisible: settingsShown || (!workspaceShown && sidebar.holdsTrafficLights),
            sidebarDragging: sidebar.isDragging && !settingsShown && !workspaceShown,
            placement: .standard
        )
    }
}

/// Owns the sidebar container's frame, tray, and resize handle so dragging or sliding
/// the sidebar only re-evaluates this subview rather than `RootView.body`.
private struct RootSidebarContainer: View {
    let sidebar: SidebarLayout
    let settingsShown: Bool
    let workspaceShown: Bool
    @State private var sidebarVisibility = SidebarVisibility(isShown: true)

    var body: some View {
        let settingsSidebarWidth = max(sidebar.width, 212)
        let hasSidebarSpace = settingsShown || (sidebar.isVisible && sidebar.renderedWidth > 0)
        let trayShown = settingsShown || (!workspaceShown && sidebar.isVisible && sidebar.renderedWidth > 0)
        ZStack(alignment: .leading) {
            // Keep the chat sidebar mounted so its search and scroll survive Settings.
            // The rows are laid out at the sidebar's width once, and the slide moves the clip
            // alone, so no row re-wraps per frame.
            SidebarView()
                .environment(\.sidebarVisibility, sidebarVisibility)
                .modifier(SidebarVisibilitySync(
                    visibility: sidebarVisibility,
                    sidebar: sidebar,
                    settingsShown: settingsShown,
                    workspaceShown: workspaceShown
                ))
                .frame(width: sidebar.width)
                .frame(width: sidebar.renderedWidth, alignment: .trailing)
                .clipped()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { sidebar.noteLaidOutWidth($0) }
                .opacity((settingsShown || workspaceShown) ? 0 : 1)
                .disabled(settingsShown || workspaceShown)
                .allowsHitTesting(!settingsShown && !workspaceShown)
                .accessibilityHidden(settingsShown || workspaceShown)
            if settingsShown {
                SettingsSidebar()
                    .frame(width: settingsSidebarWidth)
                    .transition(.opacity)
            }
        }
        .frame(width: settingsShown ? settingsSidebarWidth : nil, alignment: .leading)
        .sidebarTray()
        .overlay(alignment: .trailing) {
            SidebarResizeHandle(
                isActive: sidebar.isVisible && !settingsShown && !workspaceShown,
                onBegin: { sidebar.beginDrag() },
                onChange: { sidebar.drag(by: $0) },
                onEnd: { sidebar.endDrag() }
            )
            .frame(width: SidebarResizeHandle.hitWidth)
            .padding(.top, Chrome.trafficLightTop + Chrome.trafficLightDiameter)
        }
        .padding([.top, .bottom], Chrome.sidebarTrayInset)
        .padding(.leading, hasSidebarSpace ? Chrome.sidebarTrayInset : 0)
        .opacity(trayShown ? 1 : 0)
        .allowsHitTesting(trayShown)
        .accessibilityHidden(!trayShown)
    }
}

/// Updates `SidebarVisibility.isShown` outside layout without subscribing `RootView.body`
/// or `RootSidebarContainer.body` to `FrontMonitor`.
private struct SidebarVisibilitySync: ViewModifier {
    let visibility: SidebarVisibility
    let sidebar: SidebarLayout
    let settingsShown: Bool
    let workspaceShown: Bool

    func body(content: Content) -> some View {
        let isShown = !settingsShown && !workspaceShown && sidebar.renderedWidth > 0 && FrontMonitor.shared.isVisible
        content.onChange(of: isShown, initial: true) { _, shown in
            if visibility.isShown != shown {
                visibility.isShown = shown
            }
        }
    }
}

private struct CollapsedSidebarResizeHandle: View {
    let sidebar: SidebarLayout
    let settingsShown: Bool

    var body: some View {
        SidebarResizeHandle(
            isActive: !sidebar.isVisible && !settingsShown,
            onBegin: { sidebar.beginDrag() },
            onChange: { sidebar.drag(by: $0) },
            onEnd: { sidebar.endDrag() }
        )
        .frame(width: SidebarResizeHandle.hitWidth)
        .padding(.top, WindowChrome.collapsedTrafficLightTop + Chrome.trafficLightDiameter)
    }
}

private struct EmptyStateSidebarToggle: View {
    @Environment(AppModel.self) private var model
    let sidebar: SidebarLayout
    let settingsShown: Bool

    var body: some View {
        // Waiting out the slide like the chat chrome's copy does, so it never
        // doubles the header's own toggle still riding the edge.
        if !settingsShown, !sidebar.holdsTrafficLights, !sidebar.isSliding,
           model.selectedThreadID.flatMap({ model.thread($0) }) == nil {
            SidebarToggleButton(inSidebar: false)
                .padding(.leading, WindowChrome.collapsedTrafficLightClearance)
                .padding(.top, Chrome.chromeTopPadding)
        }
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    /// Threads whose columns are built behind the selection, ahead of a click on them.
    @State private var prebuilt: [UUID] = []
    @State private var hasPrebuiltTopRows = false
    /// `kCGAnyInputEventType`, which Quartz leaves out of the Swift enum.
    fileprivate static let anyInput = CGEventType(rawValue: ~0)!

    private struct PrebuildTaskID: Equatable {
        let threadID: UUID
        let isCovered: Bool
    }

    private var isCovered: Bool {
        SettingsNavigation.shared.isPresented || model.voice.stageOpen || model.workspaces.isPresented
    }

    /// A listed column is spared from eviction, so the list stays short of the slots: with
    /// none to give up, a build would evict itself.
    private func listPrebuilt(_ id: UUID) {
        if prebuilt.count >= ThreadColumns.prebuiltLimit { prebuilt.removeFirst() }
        prebuilt.append(id)
    }

    var body: some View {
        if let threadID = model.selectedThreadID, model.thread(threadID) != nil {
            ThreadColumns(threadID: threadID, prebuilt: prebuilt, isCovered: isCovered, effectiveColorScheme: model.settings.effectiveColorScheme, model: model, liveResize: liveResize)
                .onChange(of: threadID) { _, _ in prebuilt = [] }
                .task(id: PrebuildTaskID(threadID: threadID, isCovered: isCovered)) {
                    guard !isCovered else { return }
                    // The neighbours, and at launch the sidebar's top rows, one at a time, once
                    // the reader has settled on the thread and nothing streams in it: each is a
                    // frame's worth of building.
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled else { return }
                    var candidates = model.prebuildCandidates(around: threadID)
                    if !hasPrebuiltTopRows {
                        hasPrebuiltTopRows = true
                        candidates += model.sidebarThreads.prefix(ThreadColumns.topRowsBuiltAtLaunch).map(\.id)
                    }
                    while !Task.isCancelled {
                        for id in candidates where !Task.isCancelled {
                            // Never under the reader's hands: a build holds the main thread for a
                            // frame or a few, which a keystroke would wait on.
                            while !Task.isCancelled, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInput) < 1 {
                                try? await Task.sleep(for: .milliseconds(300))
                            }
                            // Not while this chat streams either: the build would hold up its text.
                            while !Task.isCancelled, model.existingRuntime(for: threadID)?.isRunning == true {
                                try? await Task.sleep(for: .seconds(1))
                            }
                            guard !Task.isCancelled, !isCovered else { return }
                            // Built once its history is in: rows that arrive after a hidden
                            // column's build leave its measurements stale, and showing it then
                            // rebuilds and remeasures the whole stack on the switch's frame.
                            if id != threadID, !prebuilt.contains(id) {
                                // Before the runtime is asked for: making one for a column that is
                                // not going to be built pushes another chat's out.
                                if model.columnThreadIDs.contains(id) {
                                    // Listed all the same, so making room for the next one spares it.
                                    listPrebuilt(id)
                                    continue
                                }
                                // Asked again on a later round, once its turn is over.
                                if model.existingRuntime(for: id)?.isRunning == true { continue }
                                if model.isPrebuildCoolingDown(id) { continue }
                                let candidate = model.runtime(for: id)
                                while !Task.isCancelled, candidate.isLoadingHistory {
                                    try? await Task.sleep(for: .milliseconds(50))
                                }
                                guard !Task.isCancelled, !isCovered else { return }
                                listPrebuilt(id)
                            }
                            try? await Task.sleep(for: .milliseconds(400))
                        }
                        // While the reader stays here, chats finish elsewhere and the list reorders.
                        repeat {
                            try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
                        } while !Task.isCancelled && (!FrontMonitor.shared.isVisible || model.existingRuntime(for: threadID)?.isRunning == true)
                        guard !Task.isCancelled else { return }
                        candidates = model.prebuildCandidates(around: threadID)
                    }
                }
        } else {
            Group {
                // The library decodes off the main thread at launch: until it lands, an empty
                // project list says nothing, and the welcome screen would flash.
                if !model.isLibraryLoaded {
                    Color.clear
                } else if model.projects.isEmpty && model.threads.isEmpty {
                    WelcomeView()
                } else {
                    NoThreadView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Without a thread there is no chat top bar, so Settings keeps its corner here.
            .overlay(alignment: .topTrailing) {
                if model.isLibraryLoaded {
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
                    .padding(.horizontal, Chrome.chromeHorizontalPadding)
                    .padding(.top, Chrome.chromeTopPadding)
                }
            }
            // Covered by Settings: the thread columns block their own input, this does it here.
            .disabled(SettingsNavigation.shared.isPresented)
        }
    }
}

/// The chat column, hosted on its own per thread. The columns of the threads visited last
/// stay in the pane, hidden, so switching back to one is a change of visibility rather
/// than a rebuild of the timeline, the composer and the panels: the rows of a long thread
/// took a quarter of a second to build each time. Hosting each column apart also keeps
/// every view tree small: SwiftUI walks a tree whole whenever a focusable view appears in
/// it or the pointer moves over it. Hidden rather than detached, because a hosting view
/// taken out of the window disappears to its views, and every task of the column starts
/// over when it comes back.
private struct ThreadColumns: NSViewRepresentable {
    /// How many of the sidebar's top rows are built behind the first thread shown.
    static let topRowsBuiltAtLaunch = 6
    /// How many columns built ahead of a click are kept from eviction at once.
    static let prebuiltLimit = 7

    let threadID: UUID
    let prebuilt: [UUID]
    let isCovered: Bool
    let effectiveColorScheme: ColorScheme?
    let model: AppModel
    let liveResize: WindowLiveResize

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ pane: NSView, context: Context) {
        let columns = context.coordinator
        columns.model = model
        columns.followSidebar(model.sidebar, in: pane)
        columns.noteColorScheme(effectiveColorScheme)
        columns.cover(pane, isCovered, model: model, liveResize: liveResize)
        let selectedRunning = model.existingRuntime(for: threadID)?.isRunning == true
        // Before showing: a hidden column whose runtime was released (idle or under memory
        // pressure) still holds the old one, so it is built afresh rather than reused.
        // An archived thread's column is not coming back soon; its slot goes to a neighbour.
        columns.dropHidden(where: { model.thread($0)?.isArchived != false || model.existingRuntime(for: $0) == nil })
        columns.show(threadID, in: pane, model: model, liveResize: liveResize, rebuildsIfResized: selectedRunning)
        // A running thread's hidden column is kept; a deleted, archived or unloaded thread's goes.
        columns.dropHidden(where: { model.thread($0)?.isArchived != false || model.existingRuntime(for: $0) == nil })
        // Prebuild skips running threads: building ahead of a click is not spent on a thread that streams.
        let candidates = prebuilt.isEmpty ? [] : prebuilt.filter { model.thread($0) != nil && model.existingRuntime(for: $0)?.isRunning != true }
        columns.prebuild(candidates, in: pane, model: model, liveResize: liveResize)
    }

    /// The pane takes whatever room the detail area offers. Answering here keeps the window's
    /// layout out of the columns: left unanswered, SwiftUI sizes the pane from its layout
    /// traits, and getting those runs AppKit's constraint pass over every column host in it.
    /// A window pass that starts while a column is still rendering (something in the column's
    /// own update can force one) then reaches that column re-entrantly: SwiftUI skips its pass
    /// ("laid out reentrantly"), the hosts inside it update against a half-updated graph, and a
    /// reply was left as a blank gap until the column was next rebuilt. A window pass that
    /// still sizes the pane from inside a column's layout is recorded with its call stack.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        if FrameHostingView.columnLayoutDepth > 0 {
            HostNestingSentinel.notePaneSizedInsideColumn()
        }
        return proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleNSView(_ pane: NSView, coordinator: Coordinator) {
        coordinator.stopRendering()
    }

    @MainActor final class Coordinator {
        nonisolated(unsafe) private var memoryPressureObserver: (any NSObjectProtocol)?
        nonisolated(unsafe) private var themeObserver: (any NSObjectProtocol)?
        nonisolated(unsafe) private var systemColorsObserver: (any NSObjectProtocol)?
        nonisolated(unsafe) private var appearanceObservation: NSKeyValueObservation?
        /// Hidden columns taken out of the window by a theme style, accent, or appearance
        /// switch. In the window, every hidden column re-laid out or repainted on the
        /// switch's frame; out of it, each catches up only when it is next shown.
        private var detached: Set<UUID> = []
        private var lastThemeStyle = ThemeManager.style
        private var lastTheme = ThemeManager.current
        private var lastColorScheme: ColorScheme?
        private var hasRecordedColorScheme = false
        private var lastAppearanceName: NSAppearance.Name?

        init() {
            // No queue: the post comes from the settings setter on the main thread, and the
            // columns must leave the window before that change's first update.
            themeObserver = NotificationCenter.default.addObserver(forName: ThemeManager.didChange, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.themeDidChange()
                }
            }
            systemColorsObserver = NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.detachHiddenColumns() }
                } else {
                    Task { @MainActor [weak self] in self?.detachHiddenColumns() }
                }
            }
            lastAppearanceName = NSApp?.effectiveAppearance.name
            if let app = NSApp {
                appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { self?.appearanceDidChange(app.effectiveAppearance.name) }
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self, let app = NSApp else { return }
                            self.appearanceDidChange(app.effectiveAppearance.name)
                        }
                    }
                }
            }
            memoryPressureObserver = NotificationCenter.default.addObserver(forName: .memoryPressure, object: nil, queue: .main) { [weak self] notification in
                let critical = (notification.userInfo?["critical"] as? Bool) == true
                MainActor.assumeIsolated {
                    self?.handleMemoryPressure(critical: critical)
                }
            }
        }

        deinit {
            if let memoryPressureObserver {
                NotificationCenter.default.removeObserver(memoryPressureObserver)
            }
            if let themeObserver {
                NotificationCenter.default.removeObserver(themeObserver)
            }
            if let systemColorsObserver {
                NotificationCenter.default.removeObserver(systemColorsObserver)
            }
            appearanceObservation?.invalidate()
        }

        func stopRendering() {
            covering?.cancel()
            covering = nil
            retirement?.cancel()
            retirement = nil
            initialExpansionTask?.cancel()
            initialExpansionTask = nil
            pendingInitialExpansionID = nil
            cancelDeferredShow()
            endGlide()
            model?.sidebar.onSlideStart = nil
            model?.sidebar.onSlideEnd = nil
            if let memoryPressureObserver {
                NotificationCenter.default.removeObserver(memoryPressureObserver)
                self.memoryPressureObserver = nil
            }
            if let themeObserver {
                NotificationCenter.default.removeObserver(themeObserver)
                self.themeObserver = nil
            }
            if let systemColorsObserver {
                NotificationCenter.default.removeObserver(systemColorsObserver)
                self.systemColorsObserver = nil
            }
            appearanceObservation?.invalidate()
            appearanceObservation = nil
            if let shown { resizeState?.releasePane(shown) }
            resizeState?.setActiveColumnProxy(nil)
            for scope in scopes.values { scope.setVisible(false) }
            model?.columnThreadIDs.subtract(columns.keys)
        }

        /// Told which threads have a column, and since when one has not (`noteColumnRemoved`).
        weak var model: AppModel?

        private weak var resizeState: WindowLiveResize?

        /// How many columns stay built behind the shown one.
        private static let keptLimit = 8
        /// Hidden columns keep the size they were built at and take the pane's size only
        /// when shown: resizing every hidden column per frame during a sidebar slide or
        /// live resize is what made them lag.
        private var columns: [UUID: FrameHostingView] = [:]
        private var states: [UUID: ColumnHostState] = [:]
        /// Each column's veil render scope: the column's own fade clock and its pane
        /// visibility, so a column that is not drawn stops veiling. Created with the
        /// column, paused and resumed as the column hides and shows, dropped with it.
        private var scopes: [UUID: VeilRenderScope] = [:]
        /// The threads with a column, the one to drop first at the front and the shown one
        /// last. A column built ahead of a click goes in at the front: it is the first to
        /// make room for the columns the reader has been to.
        private var order: [UUID] = []
        private var shown: UUID?
        private var pendingInitialExpansionID: UUID?
        private var initialExpansionTask: Task<Void, Never>?
        /// What was asked for ahead of a click, so a column dropped since is not built over
        /// and over on every update.
        private var requested: Set<UUID> = []
        /// Columns dropped, kept until the switch that dropped them has been drawn: taking
        /// a view tree down costs a frame's worth of time, better spent after the frame.
        private var retired: [FrameHostingView] = []
        private var retirement: Task<Void, Never>?
        private var covering: Task<Void, Never>?
        /// A chat with no column yet, asked for right behind another switch: built once the
        /// clicks pause (see `defersBuild`).
        private var deferredID: UUID?
        private var deferredShow: Task<Void, Never>?
        private var lastSwitch: ContinuousClock.Instant?
        /// Switches closer together than this are a reader stepping through the list.
        private static let rapidSwitchGap: Duration = .milliseconds(250)
        private static let rapidSwitchPause: Duration = .milliseconds(140)

        private var isCovered = false
        /// The column held at its final width for the sidebar's slide (see `ChatColumnGlide`).
        private var glidingID: UUID?
        private var glideEnd: Task<Void, Never>?

        func followSidebar(_ sidebar: SidebarLayout, in pane: NSView) {
            guard sidebar.onSlideStart == nil else { return }
            sidebar.onSlideStart = { [weak self, weak pane] distance in
                guard let self, let pane else { return }
                self.beginGlide(by: distance, in: pane)
            }
            sidebar.onSlideEnd = { [weak self, weak pane] in
                guard let self, let pane else { return }
                self.settleGlide(in: pane)
            }
        }

        private func beginGlide(by distance: CGFloat, in pane: NSView) {
            endGlide(in: pane)
            guard !isCovered, !pane.isHidden, deferredID == nil, abs(distance) > 1,
                  pane.window?.inLiveResize != true,
                  let shown, let column = columns[shown], let state = states[shown] else { return }
            let size = pane.bounds.size
            let target = size.width + distance
            guard min(size.width, target) >= state.glide.requiredPaneWidth else { return }
            glidingID = shown
            column.autoresizingMask = [.minXMargin, .height]
            column.frame = NSRect(x: size.width - target, y: 0, width: target, height: size.height)
            state.glide.hold(at: distance)
            // In the toggle's own turn, outside any view update.
            column.layoutSubtreeIfNeeded()
            state.glide.glide(Chrome.panelSlide)
        }

        /// The spring runs on a few frames past the slide's end: the column follows the pane
        /// again once they agree, so those frames lay nothing out either.
        private func settleGlide(in pane: NSView) {
            guard let id = glidingID else { return }
            glideEnd?.cancel()
            glideEnd = Task { @MainActor [weak self, weak pane] in
                for _ in 0..<6 {
                    guard !Task.isCancelled, let self, let pane, self.glidingID == id, let column = self.columns[id] else { return }
                    if self.model?.sidebar.isSliding == true || self.model?.sidebar.isDragging == true { break }
                    if abs(column.frame.width - pane.bounds.width) < 0.01 { break }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !Task.isCancelled, let self, let pane else { return }
                self.endGlide(in: pane)
            }
        }

        private func endGlide(in pane: NSView? = nil) {
            glideEnd?.cancel()
            glideEnd = nil
            guard let id = glidingID else { return }
            glidingID = nil
            states[id]?.glide.hold(at: 0)
            guard let pane, let column = columns[id] else { return }
            column.autoresizingMask = isCovered ? [] : [.width, .height]
            if column.frame != pane.bounds { column.frame = pane.bounds }
        }

        // Block input now; delayed hiding only finishes the visible transition.
        func cover(_ pane: NSView, _ isCovered: Bool, model: AppModel, liveResize: WindowLiveResize) {
            resizeState = liveResize
            let wasCovered = self.isCovered
            if wasCovered != isCovered {
                endGlide(in: pane)
                self.isCovered = isCovered
                liveResize.setPaneOwner(isCovered ? nil : shown, resizing: paneIsResizing(shown, model: model))
                liveResize.setActiveColumnProxy(isCovered ? nil : shown.flatMap { states[$0]?.liveResize })
                if let id = shown, let column = columns[id] {
                    let isInteractive = !isCovered
                    column.acceptsInteraction = isInteractive
                    if isInteractive { column.frame = pane.bounds }
                    column.autoresizingMask = isInteractive ? [.width, .height] : []
                    if isCovered {
                        scopes[id]?.setVisible(false)
                    }
                }
            }
            guard isCovered else {
                let wasCovering = covering != nil
                covering?.cancel()
                covering = nil
                let shouldRestore = wasCovered || wasCovering || pane.isHidden
                if shouldRestore, let shown {
                    if let state = states[shown], state.paneSize != pane.bounds.size {
                        state.paneSize = pane.bounds.size
                    }
                    states[shown]?.isShown = true
                    // The column's veils resume — repainting at the real time — before the
                    // pane can show a stale frame.
                    scopes[shown]?.setVisible(true)
                }
                pane.isHidden = false
                if shouldRestore, let shown {
                    columns[shown]?.needsLayout = true
                }
                return
            }
            if pane.isHidden {
                if let shown {
                    scopes[shown]?.setVisible(false)
                    states[shown]?.isShown = false
                }
                return
            }
            guard covering == nil else { return }
            covering = Task { [weak pane, weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self else { return }
                self.covering = nil
                pane?.isHidden = true
                // The pane is truly hidden now: the column it shows stops veiling.
                if let shown = self.shown {
                    self.scopes[shown]?.setVisible(false)
                    self.states[shown]?.isShown = false
                }
            }
        }

        /// `rebuildsIfResized`: a running thread's column kept at another pane size is built
        /// afresh. Its ChatView still holds the old pane size and would lay out its Hydra
        /// panels for it in the first frames shown; a new column measures before it shows them.
        func show(_ id: UUID, in pane: NSView, model: AppModel, liveResize: WindowLiveResize, rebuildsIfResized: Bool = false) {
            guard id != shown else {
                // Back on the chat still in view before the one stepped to was built.
                if deferredID != nil {
                    cancelDeferredShow()
                    if !isCovered {
                        columns[id]?.acceptsInteraction = true
                        DispatchQueue.main.async { NotificationCenter.default.post(name: .composerFocusRequest, object: id) }
                    }
                }
                return
            }
            guard deferredID != id else { return }
            if defersBuild(of: id, model: model) {
                deferShow(id, in: pane, model: model, liveResize: liveResize)
                return
            }
            cancelDeferredShow()
            endGlide(in: pane)
            initialExpansionTask?.cancel()
            initialExpansionTask = nil
            pendingInitialExpansionID = nil
            let outgoingID = shown
            resizeState = liveResize
            if let oldID = shown, let previous = columns[oldID] {
                previous.acceptsInteraction = false
                // Hiding a view holding the first responder makes AppKit search the whole
                // window for the next key view, querying every kept column; the shown
                // column's composer takes focus itself.
                if let window = previous.window,
                   let responder = window.firstResponder as? NSView,
                   responder.isDescendant(of: previous) {
                    window.makeFirstResponder(nil)
                }
                previous.isHidden = true
                scopes[oldID]?.setVisible(false)
                previous.autoresizingMask = []
                states[oldID]?.isShown = false
            }
            if rebuildsIfResized, let kept = columns[id], kept.frame.size != pane.bounds.size {
                drop(id)
            }
            // After the drop above, which starts a cooldown of its own.
            model.prebuildCooldowns[id] = nil
            liveResize.setActiveColumnProxy(nil)
            liveResize.setPaneOwner(isCovered ? nil : id, resizing: paneIsResizing(id, model: model))
            var columnBranch = ""
            var columnElapsed: Duration?
            if let kept = columns[id] {
                let started: ContinuousClock.Instant? = SwitchLatency.isActive ? .now : nil
                let reattached = reattachIfNeeded(id, in: pane)
                let frameChanged = kept.frame != pane.bounds
                kept.acceptsInteraction = !isCovered
                if frameChanged || reattached {
                    kept.frame = pane.bounds
                }
                kept.autoresizingMask = isCovered ? [] : [.width, .height]
                if let state = states[id] {
                    if state.paneSize != pane.bounds.size { state.paneSize = pane.bounds.size }
                    if state.initialFrame { state.initialFrame = false }
                    state.isShown = !isCovered
                }
                kept.isHidden = false
                // In view once unhidden, so veil visibility reconciliation sees the live
                // column; under a cover that has hidden the pane it stays paused.
                scopes[id]?.setVisible(!isCovered && !pane.isHidden)
                if frameChanged || reattached {
                    kept.needsLayout = true
                }
                if reattached {
                    kept.needsDisplay = true
                }
                if let started {
                    columnBranch = "cached"
                    columnElapsed = started.duration(to: .now)
                }
            } else if order.count >= Self.keptLimit + 1,
                      let victimID = order.first,
                      victimID != id,
                      victimID != shown,
                      victimID != outgoingID,
                      let victimColumn = columns[victimID],
                      !(rebuildsIfResized && victimColumn.frame.size != pane.bounds.size) {
                let started: ContinuousClock.Instant? = SwitchLatency.isActive ? .now : nil
                let column = recycle(from: victimID, to: id, in: pane, model: model, liveResize: liveResize)
                if let started {
                    columnBranch = "recycled"
                    columnElapsed = started.duration(to: .now)
                }
                scheduleInitialExpansion(for: id, column: column)
            } else {
                let started: ContinuousClock.Instant? = SwitchLatency.isActive ? .now : nil
                let column = make(id, isShown: true, initialFrame: true, in: pane, model: model, liveResize: liveResize)
                if let started {
                    columnBranch = "made"
                    columnElapsed = started.duration(to: .now)
                }
                scheduleInitialExpansion(for: id, column: column)
            }
            if SwitchLatency.isActive, let columnElapsed {
                SwitchLatency.noteColumn(id, title: model.thread(id)?.title, branch: columnBranch, elapsed: columnElapsed)
            }
            shown = id
            liveResize.setActiveColumnProxy(isCovered ? nil : shown.flatMap { states[$0]?.liveResize })
            order.removeAll { $0 == id }
            order.append(id)
            while order.count > Self.keptLimit + 1 { drop(order[0]) }
        }

        /// Building a column takes a few hundred milliseconds, and stepping quickly through the
        /// list built one for every chat passed on the way, each thrown over by the next click.
        /// A chat that has its column still shows at once, and so does the first click.
        private func defersBuild(of id: UUID, model: AppModel) -> Bool {
            let now = ContinuousClock.now
            let isRapid = lastSwitch.map { $0.duration(to: now) < Self.rapidSwitchGap } ?? false
            lastSwitch = now
            guard isRapid, !isCovered, columns[id] == nil,
                  let shown, columns[shown] != nil, model.thread(shown) != nil else { return false }
            return true
        }

        /// The chat in view stays drawn until the pause, but takes no more clicks or keys: what
        /// is typed now is meant for the chat just picked.
        private func deferShow(_ id: UUID, in pane: NSView, model: AppModel, liveResize: WindowLiveResize) {
            cancelDeferredShow()
            deferredID = id
            if let shown, let column = columns[shown] {
                column.acceptsInteraction = false
                if let window = column.window, let responder = window.firstResponder as? NSView,
                   responder.isDescendant(of: column) {
                    window.makeFirstResponder(nil)
                }
            }
            deferredShow = Task { @MainActor [weak self, weak pane, weak model, weak liveResize] in
                try? await Task.sleep(for: Self.rapidSwitchPause)
                guard !Task.isCancelled, let self, self.deferredID == id else { return }
                self.cancelDeferredShow()
                guard let pane, let model, let liveResize, model.selectedThreadID == id, model.thread(id) != nil else { return }
                self.lastSwitch = nil
                self.show(id, in: pane, model: model, liveResize: liveResize)
            }
        }

        private func cancelDeferredShow() {
            deferredShow?.cancel()
            deferredShow = nil
            deferredID = nil
        }

        private func scheduleInitialExpansion(for id: UUID, column: FrameHostingView) {
            pendingInitialExpansionID = id
            initialExpansionTask?.cancel()
            initialExpansionTask = Task { @MainActor [weak self, weak column] in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, let self, self.pendingInitialExpansionID == id else { return }
                self.pendingInitialExpansionID = nil
                self.initialExpansionTask = nil
                guard self.shown == id, let column, self.columns[id] === column else { return }
                self.states[id]?.initialFrame = false
            }
        }

        private func themeDidChange() {
            guard ThemeManager.style != lastThemeStyle || ThemeManager.current != lastTheme else { return }
            lastThemeStyle = ThemeManager.style
            lastTheme = ThemeManager.current
            detachHiddenColumns()
        }

        func noteColorScheme(_ scheme: ColorScheme?) {
            if !hasRecordedColorScheme {
                hasRecordedColorScheme = true
                lastColorScheme = scheme
                return
            }
            guard scheme != lastColorScheme else { return }
            lastColorScheme = scheme
            detachHiddenColumns()
        }

        private func appearanceDidChange(_ name: NSAppearance.Name) {
            guard name != lastAppearanceName else { return }
            lastAppearanceName = name
            detachHiddenColumns()
        }

        private func detachHiddenColumns() {
            for (id, column) in columns where id != shown && !detached.contains(id) {
                if let window = column.window,
                   let responder = window.firstResponder as? NSView,
                   responder.isDescendant(of: column) {
                    window.makeFirstResponder(nil)
                }
                column.removeFromSuperview()
                detached.insert(id)
            }
        }

        @discardableResult
        private func reattachIfNeeded(_ id: UUID, in pane: NSView) -> Bool {
            guard detached.remove(id) != nil, let column = columns[id] else { return false }
            pane.addSubview(column)
            return true
        }

        private func handleMemoryPressure(critical: Bool) {
            let hiddenLimit = critical ? 0 : 2
            let hidden = order.filter { $0 != shown }
            if hidden.count > hiddenLimit {
                for id in hidden.prefix(hidden.count - hiddenLimit) {
                    drop(id)
                }
            }
            if !retired.isEmpty {
                retirement?.cancel()
                retirement = nil
                for column in retired { column.removeFromSuperview() }
                retired.removeAll()
            }
        }

        /// Drops the hidden columns the test names; each is built afresh when its thread is
        /// next selected.
        func dropHidden(where goes: (UUID) -> Bool) {
            for id in Array(columns.keys) where id != shown && goes(id) { drop(id) }
        }

        /// Builds the columns asked for, hidden and laid out at the pane's size, so a click
        /// on one of the threads finds its rows made. Each is built once per request: one
        /// dropped since stays dropped until its cooldown is over or the thread is opened.
        func prebuild(_ ids: [UUID], in pane: NSView, model: AppModel, liveResize: WindowLiveResize) {
            guard !isCovered,
                  !SettingsNavigation.shared.isPresented,
                  !model.voice.stageOpen,
                  pane.bounds.width > 0,
                  pane.bounds.height > 0 else { return }
            model.prunePrebuildCooldowns()
            for id in ids where !requested.contains(id) && !model.isPrebuildCoolingDown(id) && columns[id] == nil {
                // Room first, from the oldest visited column: trimming the front after the
                // insert would drop the column just built once all kept slots are full.
                if order.count >= Self.keptLimit + 1, let victim = order.first(where: { $0 != shown && !ids.contains($0) }) {
                    drop(victim)
                }
                let started = ContinuousClock.now
                let column = make(id, isShown: false, initialFrame: false, in: pane, model: model, liveResize: liveResize)
                let building = started.duration(to: .now)
                DispatchQueue.main.async { [weak self, weak column, weak model] in
                    Task { @MainActor [weak self, weak column, weak model] in
                        // The layout is the long part, so it waits until nobody is typing,
                        // clicking or scrolling, and gives up once the column is no longer
                        // the one built here or is on show.
                        while Self.isReaderBusy {
                            guard let self, let column, self.awaitsPrebuildLayout(id, column) else { return }
                            try? await Task.sleep(for: .milliseconds(150))
                        }
                        guard let self, let column, self.awaitsPrebuildLayout(id, column) else { return }
                        let layoutStarted = ContinuousClock.now
                        column.layoutSubtreeIfNeeded()
                        SwitchLatency.notePrebuilt(id, title: model?.thread(id)?.title, elapsed: building + layoutStarted.duration(to: .now))
                    }
                }
                order.insert(id, at: 0)
                while order.count > Self.keptLimit + 1 { drop(order[0]) }
            }
            requested = Set(ids)
        }

        private func awaitsPrebuildLayout(_ id: UUID, _ column: FrameHostingView) -> Bool {
            columns[id] === column && shown != id && column.window != nil
        }

        private static var isReaderBusy: Bool {
            ScrollActivity.shared.isScrolling
                || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: DetailView.anyInput) < 0.5
        }

        @discardableResult
        private func recycle(from victimID: UUID, to id: UUID, in pane: NSView, model: AppModel, liveResize: WindowLiveResize) -> FrameHostingView {
            order.removeAll { $0 == victimID }
            model.noteColumnRemoved(victimID)
            reattachIfNeeded(victimID, in: pane)
            guard let column = columns.removeValue(forKey: victimID),
                  let state = states.removeValue(forKey: victimID),
                  let scope = scopes.removeValue(forKey: victimID) else {
                return make(id, isShown: true, initialFrame: true, in: pane, model: model, liveResize: liveResize)
            }
            state.runtime = model.runtime(for: id)
            if state.paneSize != pane.bounds.size { state.paneSize = pane.bounds.size }
            if !state.initialFrame { state.initialFrame = true }
            state.isShown = !isCovered
            states[id] = state
            scopes[id] = scope
            columns[id] = column
            model.columnThreadIDs.insert(id)
            column.acceptsInteraction = !isCovered
            column.frame = pane.bounds
            column.autoresizingMask = isCovered ? [] : [.width, .height]
            column.isHidden = false
            scope.setVisible(!isCovered && !pane.isHidden)
            column.needsLayout = true
            return column
        }

        @discardableResult
        private func make(_ id: UUID, isShown: Bool, initialFrame: Bool = false, in pane: NSView, model: AppModel, liveResize: WindowLiveResize) -> FrameHostingView {
            let scope = VeilRenderScope()
            scopes[id] = scope
            // A column built hidden (a prebuild, or a switch under a hidden pane) never
            // runs its fade clock; one the pane is showing starts live.
            scope.setVisible(isShown && !isCovered && !pane.isHidden)
            let state = ColumnHostState(
                runtime: model.runtime(for: id),
                isShown: isShown && !isCovered,
                initialFrame: initialFrame,
                paneSize: pane.bounds.size,
                liveResize: WindowLiveResize(forwardingTo: liveResize)
            )
            states[id] = state
            let column = FrameHostingView(rootView: AnyView(
                HostedChatColumn(
                    state: state,
                    model: model,
                    scope: scope
                )
            ))
            column.isChatColumn = true
            column.acceptsInteraction = isShown && !isCovered
            column.frame = pane.bounds
            column.isHidden = !isShown
            column.autoresizingMask = isShown && !isCovered ? [.width, .height] : []
            pane.addSubview(column)
            columns[id] = column
            model.columnThreadIDs.insert(id)
            return column
        }

        private func paneIsResizing(_ id: UUID?, model: AppModel) -> Bool {
            guard !isCovered, let id else { return false }
            return model.sidebar.isDragging || model.sidebar.isSliding
                || model.existingRuntime(for: id)?.isTerminalResizing == true
        }

        private func drop(_ id: UUID) {
            order.removeAll { $0 == id }
            detached.remove(id)
            states.removeValue(forKey: id)
            resizeState?.setActiveColumnProxy(isCovered ? nil : shown.flatMap { states[$0]?.liveResize })
            // The scope goes with the column: its clock stops, its veils are told, and
            // the retiring tree's environment is the last reference to it.
            if let scope = scopes.removeValue(forKey: id) { scope.setVisible(false) }
            guard let column = columns.removeValue(forKey: id) else { return }
            model?.noteColumnRemoved(id)
            column.acceptsInteraction = false
            column.isHidden = true
            retired.append(column)
            guard retirement == nil else { return }
            retirement = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                while let self, !Task.isCancelled, !self.retired.isEmpty {
                    while !Task.isCancelled, ScrollActivity.shared.isScrolling {
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    guard !Task.isCancelled, !self.retired.isEmpty else { break }
                    self.retired.removeFirst().removeFromSuperview()
                    if !self.retired.isEmpty {
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                }
                if !Task.isCancelled { self?.retirement = nil }
            }
        }
    }
}

@MainActor
@Observable
private final class ColumnHostState {
    var runtime: ThreadRuntime
    /// The column's views read this object, which stays the same for the column's life;
    /// `isShown` writes through to it only when it changes.
    let visibility: ChatColumnVisibility
    /// Constant per-column initial-frame flag so flipping it 90 ms after a build only
    /// invalidates the timeline observers that read it rather than the whole column.
    let initialFrameState: ChatColumnInitialFrame
    let glide = ChatColumnGlide()
    /// Per-column proxy mirrored from the window's `WindowLiveResize` while active.
    let liveResize: WindowLiveResize
    var isShown: Bool {
        get { visibility.isShown }
        set { if visibility.isShown != newValue { visibility.isShown = newValue } }
    }
    var initialFrame: Bool {
        get { initialFrameState.isActive }
        set { if initialFrameState.isActive != newValue { initialFrameState.isActive = newValue } }
    }
    var paneSize: CGSize
    var paneHeight: CGFloat { paneSize.height }

    init(runtime: ThreadRuntime, isShown: Bool, initialFrame: Bool, paneSize: CGSize, liveResize: WindowLiveResize) {
        self.runtime = runtime
        self.visibility = ChatColumnVisibility(isShown: isShown)
        self.initialFrameState = ChatColumnInitialFrame(isActive: initialFrame)
        self.liveResize = liveResize
        self.paneSize = paneSize
    }
}

private struct HostedChatColumn: View {
    let state: ColumnHostState
    let model: AppModel
    let scope: VeilRenderScope

    var body: some View {
        let runtime: ThreadRuntime = state.runtime
        let visibility: ChatColumnVisibility = state.visibility
        let initialFrameState: ChatColumnInitialFrame = state.initialFrameState
        let paneSize: CGSize = state.paneSize
        let paneHeight: CGFloat = state.paneHeight
        let environmentModifier = HostedEnvironment(model: model, liveResize: state.liveResize)
        ChatView(runtime: runtime)
            .environment(\.chatColumnVisibility, visibility)
            .environment(\.chatColumnInitialFrame, initialFrameState)
            .environment(\.chatColumnGlide, state.glide)
            .environment(\.chatColumnInitialPaneSize, paneSize)
            .environment(\.chatColumnInitialPaneHeight, paneHeight)
            .environment(\.veilRenderScope, scope)
            // No `.disabled` for a hidden column: flipping it re-walked the column's focus
            // modifiers on every reveal. `FrameHostingView` already refuses a hidden column
            // hit testing, first responder and key equivalents.
            .modifier(environmentModifier)
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isProvidersExpanded = false

    private static let dropHintKey = "Or drop a folder anywhere in this window."

    private var readyProviders: [ProviderKind] {
        ProviderKind.alphabetical.filter { provider in
            let status = model.providers.status(provider)
            return !status.isChecking && status.isInstalled && status.isSignedIn
        }
    }

    private var isCheckingAnyProvider: Bool {
        ProviderKind.alphabetical.contains { model.providers.status($0).isChecking }
    }

    var body: some View {
        let ready = readyProviders
        let noProviders = ready.isEmpty && !isCheckingAnyProvider

        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Text("Where shall we begin today?")
                        .font(.ui(.title2, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 18)

                    HStack(alignment: .top, spacing: Chrome.pageSectionHeaderSpacing) {
                        welcomeCard(
                            symbol: "folder",
                            title: "Work in a project",
                            description: "Agents read and edit this folder, and can run in parallel worktrees.",
                            buttonTitle: "Add a project folder",
                            buttonSymbol: "folder.badge.plus",
                            hint: Self.dropHintKey
                        ) {
                            model.chooseProjectFolder()
                        }

                        welcomeCard(
                            symbol: "bubble.left",
                            title: "Just chat",
                            description: "No project folder needed. Good for questions and drafts.",
                            buttonTitle: "Start a chat",
                            buttonSymbol: "bubble.left",
                            isActionDisabled: ready.isEmpty,
                            spacerHint: Self.dropHintKey
                        ) {
                            model.newThread(affiliation: .standalone)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    if noProviders {
                        ChromeSection(title: "Install a coding agent first") {
                            ProviderChecklist()
                        }
                        .padding(.top, Chrome.sectionSpacing)
                    } else {
                        providerStrip(readyProviders: ready)
                            .padding(.top, Chrome.pageSectionHeaderSpacing)
                    }
                }
                .frame(maxWidth: 640)
                .padding(.horizontal, Chrome.sectionSpacing)
                .padding(.top, 40)
                .padding(.bottom, 40 + min(proxy.size.height * 0.12, 80))
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func welcomeCard(
        symbol: String,
        title: String,
        description: String,
        buttonTitle: String,
        buttonSymbol: String,
        isActionDisabled: Bool = false,
        hint: String? = nil,
        spacerHint: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        ChromeCard {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: symbol)
                    .font(.ui(.title3))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.bottom, Chrome.pageSectionHeaderSpacing)

                Text(verbatim: Chrome.localized(title))
                    .font(.ui(.headline))
                    .foregroundStyle(Chrome.primaryText)
                    .padding(.bottom, 4)

                Text(verbatim: Chrome.localized(description))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: Chrome.sectionSpacing)

                VStack(spacing: Chrome.unitHeaderSpacing) {
                    // The neutral glass capsule of the composer chips: the glass button style
                    // picks up the theme accent, and this page keeps to one neutral colour.
                    Button(action: action) {
                        Label(Chrome.localized(buttonTitle), systemImage: buttonSymbol)
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.primaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: Chrome.capsuleContentHeight)
                            .padding(.horizontal, Chrome.capsuleHorizontalPadding)
                            .padding(.vertical, Chrome.capsuleVerticalPadding + 4)
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .chromeGlassCapsule()
                    .disabled(isActionDisabled)
                    .opacity(isActionDisabled ? 0.5 : 1)

                    if let hint {
                        Text(verbatim: Chrome.localized(hint))
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let spacerHint {
                        Text(verbatim: Chrome.localized(spacerHint))
                            .font(.ui(.caption))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(Chrome.contentHorizontalPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity)
    }

    private func providerStrip(readyProviders: [ProviderKind]) -> some View {
        let readyCount = readyProviders.count
        let readyLabel = readyCount == 1
            ? Chrome.localized("1 provider ready")
            : String(format: Chrome.localized("%lld providers ready"), Int64(readyCount))
        let toggleAnimation: Animation? = reduceMotion ? nil : Chrome.panelSlide

        return VStack(spacing: 0) {
            ChromeCard {
                HStack(spacing: Chrome.pageSectionHeaderSpacing) {
                    Button {
                        withAnimation(toggleAnimation) {
                            isProvidersExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: Chrome.unitHeaderSpacing) {
                            HStack(spacing: Chrome.unitHeaderSpacing) {
                                ForEach(readyProviders, id: \.self) { provider in
                                    ProviderIcon(provider: provider, size: 14)
                                        .foregroundStyle(Chrome.secondaryText)
                                }
                            }
                            Spacer(minLength: Chrome.unitHeaderSpacing)
                            Text(verbatim: readyLabel)
                                .font(.ui(.subheadline))
                                .foregroundStyle(Chrome.secondaryText)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.ui(.caption, weight: .semibold))
                                .foregroundStyle(Chrome.secondaryText)
                                .rotationEffect(.degrees(isProvidersExpanded ? 90 : 0))
                                .animation(toggleAnimation, value: isProvidersExpanded)
                                .frame(width: 16, height: 16)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(verbatim: Chrome.localized(isProvidersExpanded ? "Expanded" : "Collapsed")))

                    ChromeDivider()

                    Button {
                        WindowManager.shared.showSettings(page: .providers)
                    } label: {
                        Text("Manage")
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.primaryText)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, Chrome.contentHorizontalPadding)
                .padding(.vertical, 11)
            }

            ChromeReveal(isExpanded: isProvidersExpanded) {
                ProviderChecklist()
                    .padding(.top, Chrome.unitHeaderSpacing)
            }
            .clipped()
        }
    }
}

struct ProviderChecklist: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ChromeCard {
            ForEach(Array(ProviderKind.alphabetical.enumerated()), id: \.element) { index, provider in
                if index > 0 { ChromeRowDivider() }
                ProviderStatusRow(provider: provider)
            }
        }
    }
}

private struct ProviderStatusRow: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind

    var body: some View {
        let status = model.providers.status(provider)
        HStack(spacing: 12) {
            ProviderIcon(provider: provider, size: 18)
                .foregroundStyle(Chrome.primaryText)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: provider.displayName)
                    .font(.ui(.body))
                Text(verbatim: provider.routeSummary + " · " + (status.isChecking ? Chrome.localized("Checking…") : status.summary))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if status.isChecking {
                ProgressView()
                    .controlSize(.small)
            } else if !status.isInstalled {
                if provider.isAPIKeyBased {
                    // Nothing to install: the key is typed in Settings, so the row opens it
                    // rather than sending the reader to a web page for it.
                    OpenProvidersSettingsButton()
                } else {
                    Link("Install", destination: provider.installURL)
                        .themedGlassButton()
                }
            } else if !status.isSignedIn {
                // ZCode signs in with the Z.ai key typed in Settings; it has no login command.
                if provider.isAPIKeyBased || provider == .zcode {
                    OpenProvidersSettingsButton()
                } else if provider == .claude {
                    Button("Login") {
                        Task { _ = await model.providers.signIn(.claude) }
                    }
                    .themedGlassButton()
                    .disabled(model.providers.signingIn != nil)
                } else if provider == .dsh {
                    Button("Login") {
                        Task { _ = await model.providers.signIn(.dsh) }
                    }
                    .themedGlassButton()
                    .disabled(model.providers.signingIn != nil)
                } else {
                    Button("Login") {
                        ProviderTerminalActions.shared.launchSignIn(for: provider, registry: model.providers)
                    }
                    .themedGlassButton()
                }
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Chrome.success)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

/// Takes the reader to the Providers page, where a key-based provider's key is typed.
private struct OpenProvidersSettingsButton: View {
    var body: some View {
        Button("Add key") {
            WindowManager.shared.showSettings(page: .providers)
        }
        .themedGlassButton()
        .help(Text(verbatim: Chrome.localized("Open Settings › Provider management")))
    }
}

struct NoThreadView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(Chrome.secondaryText)
            Text("Pick a thread or start a new one")
                .font(.ui(.title2, weight: .medium))
            Button {
                model.newThread()
            } label: {
                Label("New thread", systemImage: "plus.bubble")
            }
            .themedGlassButton(prominent: true)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EnvironmentValues {
    /// The hosting pane's size when a column is created or shown, before SwiftUI geometry settles.
    @Entry var chatColumnInitialPaneSize: CGSize = .zero
    /// The timeline's initial width after panel reserves, before geometry callbacks fire.
    @Entry var chatColumnInitialTimelineWidth: CGFloat = 0
    /// The hosting pane's height when a column is created, before SwiftUI geometry settles.
    @Entry var chatColumnInitialPaneHeight: CGFloat = 0
}

