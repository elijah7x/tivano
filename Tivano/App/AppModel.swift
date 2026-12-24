import AppKit
import OSLog
import SwiftUI
import UserNotifications

struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

/// The app's library of projects and threads, plus everything that spans threads.
@MainActor
@Observable
final class AppModel {
    private(set) var keepsakes: [Keepsake] = []
    private var keepsakesSeen = false

    var hasUnseenKeepsakes: Bool { !keepsakes.isEmpty && !keepsakesSeen }

    func markKeepsakesSeen() {
        guard !keepsakes.isEmpty, !keepsakesSeen else { return }
        keepsakesSeen = true
        KeepsakeStore.save(.init(keepsakes: keepsakes, seen: keepsakesSeen))
    }

    let settings: AppSettings
    let providers: ProviderRegistry
    /// The user's MCP connections, handed to every provider session at launch.
    @ObservationIgnored private(set) lazy var workspaces = WorkspaceCenter(app: self)
    let mcp: MCPStore
    let terminals: TerminalStore
    let sidebar: SidebarLayout
    let tokenUsage = TokenUsageModel()
    /// Picks chats back up once a spent usage limit resets, with the setting on.
    @ObservationIgnored private(set) var autoContinue: AutoContinue!
    @ObservationIgnored private(set) var voice: VoiceController!
    @ObservationIgnored private(set) var localControl: AppControlService!
    @ObservationIgnored private(set) var remoteMCP: RemoteMCPService!
    /// How often each Tivano-run head has been started again after failing at the door
    /// (see `hydraHeadTurnFinished`); a head gets four more goes.
    @ObservationIgnored var hydraHeadRetries: [UUID: Int] = [:]
    /// Heads whose copy is being kept as a patch and removed: none of them may be sent back meanwhile.
    @ObservationIgnored var hydraCopiesReleasing: Set<UUID> = []

    /// The lists are the source of truth for anything that shows several items at once. Single
    /// lookups go through the cells below, so the timeline rows, composer and chat header of one
    /// thread are left alone when another thread's title, status or unread flag changes.
    private(set) var projectsRevision: UInt64 = 0
    @ObservationIgnored private var shelvedProjectIDs: Set<UUID> = []
    private(set) var projects: [Project] = [] {
        didSet {
            Self.write(Self.sync(&projectCells, with: projects))
            projectsRevision &+= 1
            let nextShelvedIDs = Set(projects.lazy.filter(\.isShelved).map(\.id))
            if nextShelvedIDs != shelvedProjectIDs {
                shelvedProjectIDs = nextShelvedIDs
                refreshShelvedUnreadCount()
            }
            auditIncrementalStateIfEnabled(context: "projects.didSet")
        }
    }
    @ObservationIgnored private var threadStorage: [ChatThread] = []
    private(set) var threadsRevision: UInt64 = 0
    /// Advances only when thread membership or placement fields change, keeping
    /// SidebarView isolated from background title/status/unread/progress updates.
    private(set) var sidebarPlacementRevision: UInt64 = 0
    /// Advances only when the archived chats or what their search reads change, so a search
    /// over them is not started over by every other chat's progress.
    private(set) var archivedSearchRevision: UInt64 = 0
    private(set) var threadCount: Int = 0
    private(set) var shelvedUnreadCount: Int = 0
    @ObservationIgnored private var dockBadgeUnreadCount = 0
    /// Threads whose live runtime currently needs user attention (pending approval, question
    /// or Chimera casting). Maintained incrementally via runtime observation so the sidebar
    /// never scans every runtime on each render.
    private(set) var attentionThreadIDs: Set<UUID> = []
    /// Threads with active in-flight work (running turns, helpers, sub-agents, limit waits,
    /// or live voice). Maintained in `updateTaskSleepPrevention` for Current focus so the
    /// sidebar never scans every runtime on each render.
    private(set) var activeTaskThreadIDs: Set<UUID> = []
    /// Parent thread IDs that currently have at least one non-archived running Hydra head.
    /// Maintained on thread mutations so the sidebar never subscribes to every head's cell.
    private(set) var parentsWithRunningHeads: Set<UUID> = []
    /// Only fields used by control-list membership/search/order, not streamed status
    /// or timestamps. Cursor snapshots still use the full threadsRevision.
    private(set) var controlThreadMembershipRevision: UInt64 = 0
    var threadsUnobserved: [ChatThread] { threadStorage }
    private(set) var threads: [ChatThread] {
        get {
            _ = threadsRevision
            return threadStorage
        }
        set {
            threadStorage = newValue
            controlThreadMembershipRevision &+= 1
            synchronizeThreads()
            if isLibraryLoaded { announceLoweredPermissions() }
        }
    }

    private func synchronizeThreads() {
        let syncStart: ContinuousClock.Instant? = SwitchLatency.isActive && archiveProbeDepth > 0 ? .now : nil
        // Finish storage/index borrows before any observed write can rebuild Commands.
        threadIndex = ThreadIndex(threadStorage)
        let writes = Self.sync(&threadCells, with: threadStorage)
        Self.write(writes)
        syncChildCells()
        pruneSelectionCells()
        let nextCount = threadStorage.count
        if threadCount != nextCount { threadCount = nextCount }
        var nextDockUnread = 0
        var nextShelvedUnread = 0
        var nextRunningParents = Set<UUID>()
        let hasShelvedProjects = !shelvedProjectIDs.isEmpty
        for thread in threadStorage {
            if Self.countsForDockBadge(thread) {
                nextDockUnread += 1
            }
            if hasShelvedProjects, !thread.isArchived, thread.hasUnread,
               let projectID = thread.projectID, shelvedProjectIDs.contains(projectID) {
                nextShelvedUnread += 1
            }
            if Self.isRunningHead(thread), let parentID = thread.parentThreadID {
                nextRunningParents.insert(parentID)
            }
        }
        dockBadgeUnreadCount = nextDockUnread
        if shelvedUnreadCount != nextShelvedUnread { shelvedUnreadCount = nextShelvedUnread }
        if parentsWithRunningHeads != nextRunningParents { parentsWithRunningHeads = nextRunningParents }
        if let syncStart {
            archiveProbeSyncTotal += syncStart.duration(to: .now)
            archiveProbeSyncCount += 1
        }
        sidebarPlacementRevision &+= 1
        archivedSearchRevision &+= 1
        threadsRevision &+= 1
    }

    private static func countsForDockBadge(_ thread: ChatThread) -> Bool {
        thread.hasUnread && !thread.isArchived && !thread.isInPanel && thread.workspaceRef == nil
    }

    private func countsForShelvedUnread(_ thread: ChatThread) -> Bool {
        guard !thread.isArchived, thread.hasUnread, let projectID = thread.projectID else { return false }
        return shelvedProjectIDs.contains(projectID)
    }

    private static func isRunningHead(_ thread: ChatThread) -> Bool {
        !thread.isArchived && thread.isHydraHead && thread.hydra?.status == .running && thread.parentThreadID != nil
    }

    private func parentHasRunningHead(_ parentID: UUID) -> Bool {
        guard let ids = childCells[parentID]?.value else { return false }
        return ids.contains { childID in
            guard let index = threadIndex.positions[childID] else { return false }
            return Self.isRunningHead(threadStorage[index])
        }
    }

    private func reconcileParentsWithRunningHeads(for parentIDs: some Sequence<UUID>) {
        for parentID in parentIDs {
            if parentHasRunningHead(parentID) {
                if !parentsWithRunningHeads.contains(parentID) {
                    parentsWithRunningHeads.insert(parentID)
                }
            } else if parentsWithRunningHeads.contains(parentID) {
                parentsWithRunningHeads.remove(parentID)
            }
        }
    }

    private static let indexAuditEnabled: Bool = CaptureRun.isIsolated
        && ProcessInfo.processInfo.environment["TIVANO_INDEX_AUDIT"] == "1"
    private static let indexAuditLog = Logger(subsystem: "dev.tivano.Tivano", category: "index-audit")

    /// In capture or replay runs with `TIVANO_INDEX_AUDIT=1`, verifies every incremental
    /// thread index and counter against a full recompute after each incremental mutation.
    private func auditIncrementalStateIfEnabled(context: String) {
        guard Self.indexAuditEnabled else { return }
        var mismatches: [String] = []
        let expectedIndex = ThreadIndex(threadStorage)
        if threadIndex.positions != expectedIndex.positions {
            mismatches.append("threadIndex.positions")
        }
        if threadIndex.projects != expectedIndex.projects {
            mismatches.append("threadIndex.projects")
        }
        var expectedThreads: [UUID: ChatThread] = [:]
        expectedThreads.reserveCapacity(threadStorage.count)
        var expectedChildren: [UUID: [UUID]] = [:]
        var expectedDockUnread = 0
        var expectedShelvedUnread = 0
        var expectedRunningParents = Set<UUID>()
        let expectedShelvedProjects = Set(projects.lazy.filter(\.isShelved).map(\.id))
        if shelvedProjectIDs != expectedShelvedProjects {
            mismatches.append("shelvedProjectIDs")
        }
        for thread in threadStorage {
            expectedThreads[thread.id] = thread
            if let parentID = thread.parentThreadID {
                expectedChildren[parentID, default: []].append(thread.id)
            }
            if Self.countsForDockBadge(thread) {
                expectedDockUnread += 1
            }
            if !expectedShelvedProjects.isEmpty, !thread.isArchived, thread.hasUnread,
               let projectID = thread.projectID, expectedShelvedProjects.contains(projectID) {
                expectedShelvedUnread += 1
            }
            if Self.isRunningHead(thread), let parentID = thread.parentThreadID {
                expectedRunningParents.insert(parentID)
            }
        }
        if threadCount != threadStorage.count {
            mismatches.append("threadCount(\(threadCount) != \(threadStorage.count))")
        }
        if threadCells.count != expectedThreads.count
            || expectedThreads.contains(where: { (threadCells[$0.key]?.value ?? nil) != $0.value }) {
            mismatches.append("threadCells")
        }
        if expectedChildren.contains(where: { childCells[$0.key]?.value != $0.value })
            || childCells.contains(where: { $0.value.value != (expectedChildren[$0.key] ?? []) }) {
            mismatches.append("childCells")
        }
        if dockBadgeUnreadCount != expectedDockUnread {
            mismatches.append("dockBadgeUnreadCount(\(dockBadgeUnreadCount) != \(expectedDockUnread))")
        }
        if shelvedUnreadCount != expectedShelvedUnread {
            mismatches.append("shelvedUnreadCount(\(shelvedUnreadCount) != \(expectedShelvedUnread))")
        }
        if parentsWithRunningHeads != expectedRunningParents {
            mismatches.append("parentsWithRunningHeads")
        }
        guard !mismatches.isEmpty else { return }
        let message = "AppModel incremental index audit mismatch in \(context): \(mismatches.joined(separator: ", "))"
        Self.indexAuditLog.fault("\(message, privacy: .public)")
        assertionFailure(message)
    }

    private func appendThreadIncrementally(_ thread: ChatThread) {
        let index = threadStorage.count
        threadStorage.append(thread)
        if threadIndex.positions[thread.id] == nil {
            threadIndex.positions[thread.id] = index
        }
        threadIndex.projects[thread.projectID, default: []].append(index)

        // Settle dictionary entries before writing observed cells so a synchronous Commands
        // rebuild cannot trap on exclusive dictionary access.
        let existingThreadCell = threadCells[thread.id]
        if existingThreadCell == nil {
            threadCells[thread.id] = ObservedValue(thread)
        }
        let existingChildCell: ObservedValue<[UUID]>?
        if let parentID = thread.parentThreadID {
            if let cell = childCells[parentID] {
                existingChildCell = cell
            } else {
                childCells[parentID] = ObservedValue([thread.id])
                existingChildCell = nil
            }
        } else {
            existingChildCell = nil
        }

        if let existingThreadCell, existingThreadCell.value != thread {
            existingThreadCell.value = thread
        }
        if let existingChildCell {
            var ids = existingChildCell.value
            ids.append(thread.id)
            existingChildCell.value = ids
        }

        let nextCount = threadStorage.count
        if threadCount != nextCount { threadCount = nextCount }
        if Self.countsForDockBadge(thread) {
            dockBadgeUnreadCount += 1
        }
        if countsForShelvedUnread(thread) {
            shelvedUnreadCount += 1
        }
        if Self.isRunningHead(thread), let parentID = thread.parentThreadID {
            if !parentsWithRunningHeads.contains(parentID) {
                parentsWithRunningHeads.insert(parentID)
            }
        }
        controlThreadMembershipRevision &+= 1
        sidebarPlacementRevision &+= 1
        if thread.isArchived { archivedSearchRevision &+= 1 }
        threadsRevision &+= 1
        if isLibraryLoaded { announceLoweredPermissions() }
        auditIncrementalStateIfEnabled(context: "appendThreadIncrementally")
    }

    private func setThreadAttention(_ id: UUID, needs: Bool) {
        if needs {
            if !attentionThreadIDs.contains(id) { attentionThreadIDs.insert(id) }
        } else {
            if attentionThreadIDs.contains(id) { attentionThreadIDs.remove(id) }
        }
    }

    private func observeRuntimeAttention(_ id: UUID, runtime: ThreadRuntime) {
        let token = ObjectIdentifier(runtime)
        let needs = withObservationTracking {
            runtime.needsUserAttention
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let current = self.runtimes[id], ObjectIdentifier(current) == token else { return }
                self.observeRuntimeAttention(id, runtime: current)
            }
        }
        setThreadAttention(id, needs: needs)
    }

    private func refreshShelvedUnreadCount() {
        let next: Int
        if shelvedProjectIDs.isEmpty {
            next = 0
        } else {
            var count = 0
            for projectID in shelvedProjectIDs {
                guard let indices = threadIndex.projects[projectID] else { continue }
                for index in indices {
                    let thread = threadStorage[index]
                    if !thread.isArchived && thread.hasUnread {
                        count += 1
                    }
                }
            }
            next = count
        }
        if shelvedUnreadCount != next { shelvedUnreadCount = next }
    }
    private var threadIndex = ThreadIndex([])

    /// Where each thread sits in `threads`, and each project's threads by position, so a
    /// lookup or an update never scans the list.
    private struct ThreadIndex {
        var positions: [UUID: Int] = [:]
        var projects: [UUID?: [Int]] = [:]

        init(_ threads: [ChatThread]) {
            positions.reserveCapacity(threads.count)
            for (index, thread) in threads.enumerated() {
                if positions[thread.id] == nil { positions[thread.id] = index }
                projects[thread.projectID, default: []].append(index)
            }
        }
    }
    @ObservationIgnored private var projectCells: [UUID: ObservedValue<Project?>] = [:]
    @ObservationIgnored private var threadCells: [UUID: ObservedValue<ChatThread?>] = [:]
    /// The children of one thread, by that thread's id: the ids alone, so a view showing a
    /// chat's panels depends on which children it has and on each of those children, never
    /// on the rest of the library. A head's status write leaves every other chat alone.
    @ObservationIgnored private var childCells: [UUID: ObservedValue<[UUID]>] = [:]
    /// Whether one thread is the selected one, observed on its own: a sidebar row reads its
    /// flag here rather than `selectedThreadID`, so a selection change re-renders the row
    /// that lost it and the row that gained it, not every row in the list.
    @ObservationIgnored private var selectionCells: [UUID: ObservedValue<Bool>] = [:]
    var selectedThreadID: UUID? {
        didSet {
            if oldValue != selectedThreadID {
                if let oldValue { selectionCells[oldValue]?.value = false }
                if let selectedThreadID { selectionCell(selectedThreadID).value = true }
                if SwitchLatency.isActive {
                    let targetRunning = selectedThreadID.flatMap(existingRuntime(for:))?.isRunning == true
                    var runningCount = 0
                    for runtime in runtimes.values where runtime.isRunning {
                        runningCount += 1
                    }
                    SwitchLatency.noteSwitch(
                        to: selectedThreadID,
                        title: selectedThreadID.flatMap(thread)?.title,
                        targetRunning: targetRunning,
                        runningCount: runningCount,
                        liveRuntimes: runtimes.count
                    )
                }
            }
            if oldValue != selectedThreadID {
                SidebarCuePeekController.shared.interruptAndHide()
                if let oldValue {
                    existingRuntime(for: oldValue)?.flushPendingThreadCueDebounce()
                }
                scheduleIdleSessionStop(leaving: oldValue)
                if let id = selectedThreadID {
                    Task { @MainActor [weak self] in self?.warmNeighbors(of: id) }
                }
            }
            if let selectedThreadID, let thread = thread(selectedThreadID) {
                rememberAffiliation(thread.affiliation)
            }
        }
    }

    /// The thread the sidebar should bring into view on its next pass, set when a thread
    /// lands somewhere new (moved to another project from the new-thread prompt, say): the
    /// list scrolls to that row and clears this. Never persisted, and nil at rest.
    var sidebarRevealThreadID: UUID?

    var isCommandPalettePresented = false
    var floatingOrbThreadID: UUID? {
        didSet {
            guard oldValue != floatingOrbThreadID else { return }
            if settings.floatingChatOrbEnabled, isFloatingOrbPodVisible, let id = floatingOrbThreadID {
                idleSessionStops.removeValue(forKey: id)?.cancel()
            }
            if let oldValue, oldValue != selectedThreadID {
                scheduleIdleSessionStop(leaving: oldValue)
            }
        }
    }
    var isFloatingOrbPodVisible: Bool = false {
        didSet {
            guard oldValue != isFloatingOrbPodVisible else { return }
            guard let id = floatingOrbThreadID else { return }
            if isFloatingOrbPodVisible, settings.floatingChatOrbEnabled {
                idleSessionStops.removeValue(forKey: id)?.cancel()
            } else if !isFloatingOrbPodVisible, id != selectedThreadID {
                scheduleIdleSessionStop(leaving: id)
            }
        }
    }
    var alert: AppAlert?

    /// True while any chat still has work in flight — a running turn, voice, a merge,
    /// helpers or queued work — or local control holds an accepted mutation. The
    /// runtimes dictionary and the control ledger are unobserved, so this flag is
    /// maintained in `updateTaskSleepPrevention`, which every runtime change funnels
    /// through. The updater's install button dims on it; `flushForQuit` stays the
    /// authority.
    private(set) var hasActiveTurns = false
    /// The only work in progress is chats waiting for their usage limit to reset: the
    /// install button says so, since a relaunch would drop the wait.
    private(set) var activeWorkIsLimitWait = false

    @ObservationIgnored private let taskSleepPrevention = TaskSleepPrevention()
    @ObservationIgnored private(set) var runtimes: [UUID: ThreadRuntime] = [:]
    var cueSnapshots: [UUID: ThreadCueSnapshot] = [:]
    @ObservationIgnored var cueWarmTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let cueGate = CueGenerationGate()
    /// Composer drafts and queued prompts live only in memory: a relaunch would lose them.
    var hasUnsentInput: Bool {
        runtimes.values.contains { !$0.draft.isEmpty || !$0.followUps.isEmpty || $0.hasPendingSendForUpdate }
    }
    private var creatingWorktrees: Set<UUID> = []
    @ObservationIgnored private var worktreeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingLocalTurnStarts: [UUID: String] = [:]
    @ObservationIgnored private var runtimeLastAccess: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var runtimeCapacityScheduled = false
    @ObservationIgnored private var runtimeCapacityRetry: Task<Void, Never>?
    @ObservationIgnored private var runtimeCapacityTarget = 12
    /// Runs while there are more runtimes than the limit (see `sweepExcessRuntimes`).
    @ObservationIgnored private var runtimeCapacitySweep: Task<Void, Never>?
    /// The release under way for each finished head (see `finishHydraHead`).
    @ObservationIgnored var finishedHeadReleases: [UUID: Task<Void, Never>] = [:]
    /// The threads with a chat column built, shown or hidden, kept in step by `ThreadColumns`.
    /// Dropping the runtime behind one drops the column too, only for it to be built again.
    @ObservationIgnored var columnThreadIDs: Set<UUID> = []
    /// When a thread whose column was dropped may be built ahead of a click again.
    @ObservationIgnored var prebuildCooldowns: [UUID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var runtimeReleasesAwaitingSave: Set<UUID> = []
    @ObservationIgnored private var freshThreadIDs: Set<UUID> = []
    @ObservationIgnored private var memoryPressureObserver: NSObjectProtocol?
    @ObservationIgnored private var idleSessionStops: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var byokRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var lastLibrarySave: ContinuousClock.Instant?
    @ObservationIgnored private var autoShelveTimer: Timer?
    @ObservationIgnored private var autoShelveActivationObserver: NSObjectProtocol?
    @ObservationIgnored private var lastActivationAutoShelve: Date?
    private(set) var isLibraryLoaded = false
    @ObservationIgnored private var libraryLoad: Task<LibraryLoad, Never>?
    @ObservationIgnored private var restoreSelectionAfterLoad = false
    @ObservationIgnored private(set) var persistenceEnabled = true
    @ObservationIgnored var libraryWritesBlocked = false
    @ObservationIgnored private var libraryRecoveryURL: URL?
    @ObservationIgnored private var archiveProbeDepth = 0
    @ObservationIgnored private var archiveProbeSyncTotal: Duration = .zero
    @ObservationIgnored private var archiveProbeSyncCount = 0
    @ObservationIgnored private var librarySaveFailureShown = false
    @ObservationIgnored private var didRequestNotifications = false

    init() {
        settings = AppSettings()
        providers = ProviderRegistry(settings: settings)
        mcp = MCPStore()
        terminals = TerminalStore()
        sidebar = SidebarLayout()
        autoContinue = AutoContinue(app: self)
        voice = VoiceController(app: self)
        localControl = AppControlService(app: self)
        remoteMCP = RemoteMCPService(app: self)
        settings.onExternalControlChanged = { [weak self] in
            self?.localControl.refreshListening()
            self?.remoteMCP.refresh()
        }
        settings.onKeychainLoaded = { [weak self] in
            self?.providers.startObservingDeepSeekKey()
        }
        settings.onBYOKChanged = { [weak self] in
            self?.scheduleBYOKRefresh()
        }
        settings.onSleepPreventionChanged = { [weak self] in
            self?.updateTaskSleepPrevention()
        }
        settings.onHydraAutoOpensPanelsChanged = { [weak self] in
            guard let self, !self.settings.hydraAutoOpensPanels else { return }
            self.hideFloatingSubagentPanels()
        }
        settings.onThreadCuesChanged = { [weak self] enabled in
            if !enabled { self?.cancelAllThreadCueTasks() }
        }
        observeThreadCuesEnabled()
        MemoryPressureMonitor.start()
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure, object: nil, queue: .main
        ) { [weak self] notification in
            let critical = notification.userInfo?["critical"] as? Bool ?? false
            MainActor.assumeIsolated {
                self?.handleMemoryPressure(critical: critical)
            }
        }
    }

    isolated deinit {
        stopAutoShelveSchedule()
        if let memoryPressureObserver {
            NotificationCenter.default.removeObserver(memoryPressureObserver)
        }
        byokRefreshTask?.cancel()
    }

    private func scheduleBYOKRefresh() {
        if CaptureRun.isEnabled {
            providers.syncTivanoCodeCatalogLocally()
            return
        }
        byokRefreshTask?.cancel()
        byokRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.providers.refresh(.tivanoCode)
            guard !Task.isCancelled else { return }
            await self.providers.loadCatalog(.tivanoCode, force: true)
            guard !Task.isCancelled else { return }
            if self.providers.executable(for: .zcode) != nil {
                await self.providers.refresh(.zcode)
                guard !Task.isCancelled else { return }
                await self.providers.loadCatalog(.zcode, force: true)
            }
            guard !Task.isCancelled else { return }
            if self.providers.executable(for: .dsh) != nil {
                await self.providers.refresh(.dsh)
                guard !Task.isCancelled else { return }
                await self.providers.loadCatalog(.dsh, force: true)
            }
        }
    }

    private func startAutoShelveSchedule() {
        guard settings.autoShelveDays > 0, !CaptureRun.isEnabled else {
            stopAutoShelveSchedule()
            return
        }
        if autoShelveActivationObserver == nil {
            autoShelveActivationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // Switching apps back and forth needs no rescan each time; the timer covers the rest.
                    guard let self, (self.lastActivationAutoShelve.map { Date.now.timeIntervalSince($0) >= 300 } ?? true) else { return }
                    self.lastActivationAutoShelve = .now
                    self.autoShelveIdleProjects()
                }
            }
        }
        if autoShelveTimer == nil {
            autoShelveTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.autoShelveIdleProjects()
                }
            }
        }
    }

    private func stopAutoShelveSchedule() {
        autoShelveTimer?.invalidate()
        autoShelveTimer = nil
        if let autoShelveActivationObserver {
            NotificationCenter.default.removeObserver(autoShelveActivationObserver)
        }
        autoShelveActivationObserver = nil
    }

    private func observeAutoShelveDays() {
        withObservationTracking {
            _ = settings.autoShelveDays
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.startAutoShelveSchedule()
                self.observeAutoShelveDays()
            }
        }
    }

    func updateTaskSleepPrevention() {
        let voiceBusy = voice?.hasPendingWork == true
        var nextActive = Set<UUID>()
        var hasActiveRuntime = false
        var hasNonLimitActiveRuntime = false
        if workspaces.isActing {
            hasActiveRuntime = true
            hasNonLimitActiveRuntime = true
        }
        for (id, runtime) in runtimes where Self.hasActiveTasks(runtime) {
            nextActive.insert(id)
            hasActiveRuntime = true
            if !runtime.isWaitingForLimit || runtime.hydraReviewRunning != nil || runtime.hydraReviewClaimed {
                hasNonLimitActiveRuntime = true
            }
        }
        if voiceBusy, let voiceThreadID = voice?.threadID {
            nextActive.insert(voiceThreadID)
        }
        if nextActive != activeTaskThreadIDs { activeTaskThreadIDs = nextActive }
        let busy = voiceBusy || hasActiveRuntime
        let active = busy || localControl.hasPendingMutations
        if active != hasActiveTurns { hasActiveTurns = active }
        let limitWaitOnly = active && !voiceBusy && !localControl.hasPendingMutations && !hasNonLimitActiveRuntime
        if limitWaitOnly != activeWorkIsLimitWait { activeWorkIsLimitWait = limitWaitOnly }
        taskSleepPrevention.update(
            mode: CaptureRun.isEnabled ? .off : settings.taskSleepMode,
            hasRunningTasks: busy
        )
    }

    /// What holds the update's install back, one entry per busy chat with the first reason
    /// that applies to it, in the order the reasons are checked by `hasActiveTasks`, then a
    /// pending local-control request. Read by the About page so the wait is never unexplained.
    func installBlockers() -> [(threadID: UUID?, title: String, reason: String)] {
        var out: [(threadID: UUID?, title: String, reason: String)] = []
        for runtime in runtimes.values where Self.hasActiveTasks(runtime) {
            let reason = if runtime.isRunning { "Running" }
                else if runtime.isCLIStarting { "Starting its session" }
                else if runtime.isVoiceOrchestrator { "Voice is live" }
                else if runtime.hydraReviewRunning != nil || runtime.hydraReviewClaimed { "Reviewing sub-agent work" }
                else if !runtime.backgroundTasks.isEmpty { "Running background tasks" }
                else if runtime.isWaitingForLimit { "Waiting for its usage limit to reset" }
                else { "Its helpers or sub-agents are still working" }
            let title = thread(runtime.threadID)?.displayTitle ?? ""
            out.append((runtime.threadID, title.isEmpty ? Chrome.localized("New thread") : title, reason))
        }
        if let voice, voice.hasPendingWork, !out.contains(where: { $0.threadID == voice.threadID }) {
            out.append((voice.threadID, Chrome.localized("Voice"), voice.isLive ? voice.statusText : "Ending voice…"))
        }
        out.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if terminals.hasRunningJob {
            out.append((nil, Chrome.localized("Terminal"), "Running terminal jobs"))
        }
        if localControl.hasPendingMutations {
            out.append((nil, Chrome.localized("Local control"), "An external control request is in progress"))
        }
        if workspaces.isActing {
            out.append((nil, Chrome.localized("Workspace"), "Checking or landing finished work"))
        }
        return out
    }

    private static func hasActiveTasks(_ runtime: ThreadRuntime) -> Bool {
        runtime.isRunning || runtime.isVoiceOrchestrator || runtime.isCLIStarting
            || runtime.hydraReviewRunning != nil || runtime.hydraReviewClaimed
            || !runtime.backgroundTasks.isEmpty || runtime.isWaitingForLimit || runtime.hasWorkingHelpers
    }

    /// Mirrors a list into its cells: values that changed are written to their cell (and only
    /// those, so an untouched item's observers never fire), new items get a cell, and a removed
    /// item's cell is emptied as it goes, so whoever was showing it re-renders to nothing.
    ///
    /// Only the dictionary is settled here; the cell writes are handed back for `write` to make
    /// once the caller's exclusive access to the dictionary is over. A cell write is observed,
    /// and inside `withAnimation` SwiftUI rebuilds the menu bar's commands on the spot, from
    /// within the write: they read the selected thread back through `thread(_:)`, which traps
    /// on exclusivity if the dictionary is still borrowed then.
    private static func sync<Value: Identifiable & Equatable>(
        _ cells: inout [Value.ID: ObservedValue<Value?>],
        with values: [Value]
    ) -> [(cell: ObservedValue<Value?>, value: Value?)] {
        var writes: [(cell: ObservedValue<Value?>, value: Value?)] = []
        var seen = Set<Value.ID>(minimumCapacity: values.count)
        for value in values {
            seen.insert(value.id)
            if let cell = cells[value.id] {
                if cell.value != value { writes.append((cell, value)) }
            } else {
                cells[value.id] = ObservedValue(value)
            }
        }
        guard cells.count != seen.count else { return writes }
        for (id, cell) in cells where !seen.contains(id) {
            writes.append((cell, nil))
            cells[id] = nil
        }
        return writes
    }

    /// Makes the writes `sync` handed back, with no access to the cell dictionaries open.
    private static func write<Value>(_ writes: [(cell: ObservedValue<Value?>, value: Value?)]) {
        for (cell, value) in writes { cell.value = value }
    }

    /// Mirrors who hangs under whom into the child cells, with the same no-op-write
    /// discipline as the item cells: a parent whose children are unchanged is not written,
    /// so the chat showing them is left alone. A parent that still exists keeps its cell
    /// even with nothing under it, because that is exactly the cell a chat with no heads
    /// yet is watching for its first one; only a parent that is gone loses its cell.
    private func syncChildCells() {
        var children: [UUID: [UUID]] = [:]
        for thread in threadStorage {
            guard let parent = thread.parentThreadID else { continue }
            children[parent, default: []].append(thread.id)
        }
        for (parent, cell) in childCells {
            let ids = children[parent] ?? []
            if cell.value != ids { cell.value = ids }
        }
        for (parent, ids) in children where childCells[parent] == nil {
            childCells[parent] = ObservedValue(ids)
        }
        guard childCells.count != children.count else { return }
        for parent in childCells.keys where threadIndex.positions[parent] == nil && children[parent] == nil {
            childCells[parent] = nil
        }
    }

    /// The ids under a thread, observed on their own. A thread with nothing under it yet
    /// gets its cell here, on the first read, so the caller hears about the first child
    /// that arrives; the cell is not observed state, so making it re-renders nothing.
    /// A caller that needs only the ids (not each child's fields) reads this, so it does
    /// not depend on every child's thread cell.
    func childIDs(of parentID: UUID) -> [UUID] {
        if let cell = childCells[parentID] { return cell.value }
        let cell = ObservedValue<[UUID]>([])
        childCells[parentID] = cell
        return cell.value
    }

    /// Removes selection cells for deleted threads once they are no longer selected.
    private func pruneSelectionCells() {
        guard !selectionCells.isEmpty else { return }
        for id in selectionCells.keys where threadIndex.positions[id] == nil && selectedThreadID != id {
            selectionCells[id] = nil
        }
    }

    /// A thread's selection cell, made on the first ask; the cell is not observed state, so
    /// making it re-renders nothing.
    private func selectionCell(_ id: UUID) -> ObservedValue<Bool> {
        if let cell = selectionCells[id] { return cell }
        let cell = ObservedValue(selectedThreadID == id)
        selectionCells[id] = cell
        return cell
    }

    /// Whether the thread is selected, depending on this thread's flag alone.
    func isSelected(_ id: UUID) -> Bool {
        selectionCell(id).value
    }

    /// The threads under a thread, each read through its own cell: the caller depends on
    /// which children this thread has and on those children alone.
    func children(of parentID: UUID) -> [ChatThread] {
        childIDs(of: parentID).compactMap(thread)
    }

    func bootstrap() async {
        guard !isLibraryLoaded else { return }
        if let libraryLoad {
            _ = await libraryLoad.value
            return
        }
        let load = Task.detached(priority: .userInitiated) { Storage.loadLibraryRecovering() }
        libraryLoad = load
        // Load keepsakes concurrently so library readiness and initial thread opening do not wait on it.
        if CaptureRun.isEnabled {
            let keepsakeSnapshot = KeepsakeStore.load(granting: KeepsakeCatalog.grantedByThisBuild)
            keepsakes = keepsakeSnapshot.keepsakes
            keepsakesSeen = keepsakeSnapshot.seen
        } else {
            Task { [weak self] in
                let keepsakeSnapshot = await Task.detached(priority: .utility) {
                    KeepsakeStore.load(granting: KeepsakeCatalog.grantedByThisBuild)
                }.value
                guard let self else { return }
                self.keepsakes = keepsakeSnapshot.keepsakes
                self.keepsakesSeen = keepsakeSnapshot.seen
            }
        }
        var library: Library
        var didRecoverLibrary = false
        let loadResult = await load.value
        switch loadResult {
        case .loaded(let loaded): library = loaded
        case .recovered(let recovered, let skipped, _, _, let fromPrevious, _, _):
            library = recovered
            didRecoverLibrary = true
            let backups = loadResult.recoveryBackups
            let quarantines = loadResult.recoveryQuarantines
            let backupPaths = backups.map(\.path).joined(separator: ", ")
            let quarantinePaths = (quarantines.isEmpty ? backups : quarantines).map(\.path).joined(separator: ", ")
            var parts: [String] = []
            if fromPrevious {
                parts.append(String(format: Chrome.localized("Tivano's library file was damaged, so it loaded the copy saved at the last launch. Chats created since then may be missing from the sidebar; their documents are still on disk. The damaged file is kept at %@."), backupPaths))
            }
            if !fromPrevious || skipped > 0 || !quarantines.isEmpty {
                if skipped == 0, !quarantines.isEmpty {
                    parts.append(String(format: Chrome.localized("Tivano repaired damaged workspace records and kept all chats. Affected workspaces cannot run. The original file is kept at %@ and the damaged records at %@."), backupPaths, quarantinePaths))
                } else {
                    parts.append(String(format: Chrome.localized("Tivano couldn't read %lld items in its library and loaded the rest. The original file is kept at %@ and the unreadable items at %@."), Int64(skipped), backupPaths, quarantinePaths))
                }
            }
            alert = AppAlert(title: "Some of your library was repaired", message: parts.joined(separator: "\n\n"))
        case .failed(let error):
            library = Library()
            libraryWritesBlocked = true
            let recovery = Storage.root.appendingPathComponent("library-recovery-\(UUID().uuidString).json")
            libraryRecoveryURL = recovery
            alert = AppAlert(
                title: "Library could not be loaded",
                message: String(format: Chrome.localized("Tivano couldn't read its library (%@). The original file and chat documents are preserved. Repair the library and restart Tivano. Any new chats will be saved separately to %@ when you quit."), error.localizedDescription, recovery.path)
            )
        }
        let unavailable = loadResult.unresolvedReportRefs.count
        if unavailable > 0 {
            let warning = String(format: Chrome.localized("Tivano couldn't load %lld sub-agent reports. Their references are saved. Restore the report database and restart Tivano to try again."), Int64(unavailable))
            if alert != nil {
                alert?.message += "\n\n" + warning
            } else {
                alert = AppAlert(title: "Some sub-agent reports are unavailable", message: warning)
            }
        }
        var didMutateLibraryThreads = false
        for index in library.threads.indices where library.threads[index].controlWorkspace?.phase == .preparing {
            library.threads[index].controlWorkspace?.phase = .failed
            library.threads[index].controlWorkspace?.failure = ControlFailure(code: .workspaceFailed, detail: "restart_during_preparation")
            didMutateLibraryThreads = true
        }
        for index in library.threads.indices where !CaptureRun.isEnabled && (library.threads[index].lastStatus == .running || library.threads[index].pendingResultTurnID != nil || library.threads[index].hydra?.status == .running) {
            if library.threads[index].lastStatus == .running || library.threads[index].pendingResultTurnID != nil {
                library.threads[index].lastStatus = .interrupted
                library.threads[index].unreadStatus = .interrupted
                library.threads[index].hasUnread = !library.threads[index].isHydraHead && library.threads[index].workspaceRef == nil
                library.threads[index].unreadRevision = UUID()
                library.threads[index].pendingResultTurnID = nil
                library.threads[index].lastAttentionTurnID = nil
                didMutateLibraryThreads = true
            }
            if library.threads[index].hydra?.status == .running {
                library.threads[index].hydra?.status = .stopped
                library.threads[index].hydra?.finishedAt = .now
                didMutateLibraryThreads = true
            }
        }
        // Anything made in the moments before the library landed (a project opened from
        // the Finder, a chat from the menu) joins it rather than being written over.
        let knownProjects = Set(library.projects.map(\.id))
        let knownThreads = Set(library.threads.map(\.id))
        let addedProjects = projects.filter { !knownProjects.contains($0.id) }
        let addedThreads = threads.filter { !knownThreads.contains($0.id) }
        projects = library.projects + addedProjects
        threads = library.threads + addedThreads
        let projectsRevisionAtLoad = projectsRevision
        let threadsRevisionAtLoad = threadsRevision
        isLibraryLoaded = true
        var didMigrateLibrary = false
        if !CaptureRun.isEnabled, !libraryWritesBlocked, let migration = settings.pendingPerChatSubagentsMigration {
            let revisionBeforeMigration = threadsRevision
            let projectsRevisionBeforeMigration = projectsRevision
            if migration.leaveChimeraEverywhere {
                leaveChimeraEverywhere(only: knownThreads)
            }
            if migration.disableExistingHydra {
                for index in projects.indices where knownProjects.contains(projects[index].id) && projects[index].hydraPairID != nil {
                    projects[index].hydraPairID = nil
                }
                let targetIDs = threads.filter { knownThreads.contains($0.id) && !$0.isHelper }.map(\.id)
                updateEachThread(targetIDs) { thread in
                    if !thread.chimeraEnabled {
                        thread.hydraEnabled = false
                    }
                    if thread.chimeraHydraSnapshot != nil {
                        thread.chimeraHydraSnapshot?.hydraEnabled = false
                    }
                }
            }
            didMigrateLibrary = threadsRevision != revisionBeforeMigration || projectsRevision != projectsRevisionBeforeMigration
            if !didMigrateLibrary || !persistenceEnabled {
                settings.completePerChatSubagentsMigration()
            } else if await commitLibraryAsync(currentLibrary()) {
                settings.completePerChatSubagentsMigration()
            }
        }
        localControl.refreshListening()
        remoteMCP.refresh()
        updateDockBadge()
        libraryLoad = nil
        await workspaces.load()
        let permissionsLowered = announceLoweredPermissions()
        // A recovered index goes back out once, so the next launch reads a clean file
        // instead of recovering, alerting and quarantining the same damage again.
        let libraryChanged = didMutateLibraryThreads || !addedThreads.isEmpty || !addedProjects.isEmpty
            || threadsRevision != threadsRevisionAtLoad || projectsRevision != projectsRevisionAtLoad
        let partitionNeedsSync = !CaptureRun.isEnabled && !libraryWritesBlocked
            && LibraryPartitionStore.shared.needsLaunchSync(for: Storage.root)
        if didRecoverLibrary || permissionsLowered || libraryChanged || partitionNeedsSync { scheduleSave() }
        // Capture seeds retain their staged statuses and never start account or merge services.
        if CaptureRun.isEnabled { return }
        if restoreSelectionAfterLoad { openThreadOnLaunch() }
        autoShelveIdleProjects()
        startAutoShelveSchedule()
        observeAutoShelveDays()
        // The threads most likely to be opened first decode in the background from the start,
        // so the first click into a conversation never parses its history on the main thread.
        let recent = threads.filter { !$0.isArchived && !$0.isInPanel }.sorted { $0.updatedAt > $1.updatedAt }.prefix(12).map(\.id)
        warmDocuments(recent)
        async let keychainLoad: Void = settings.loadKeychainInBackground()
        async let environmentLoad: Void = LoginEnvironment.load()
        await keychainLoad
        providers.startObservingDeepSeekKey()
        await environmentLoad
        // Needs the login PATH for gh and gives every later process the account's token.
        GitHubConnection.shared.start()
        // After the login environment, so git runs with the user's PATH.
        if !libraryWritesBlocked { await sweepHydraCopies() }
        // Open Hydra jobs from the previous run are recovered and closed now.
        if !libraryWritesBlocked {
            for lead in threads {
                guard let job = openHydraJob(of: lead.id) else { continue }
                let stopped = Set(hydraTeam(of: lead.id).filter { $0.hydra?.status == .stopped }.map(\.id))
                updateHydraJob(job.id, of: lead.id) { record in
                    for index in record.heads.indices where stopped.contains(record.heads[index].headID) {
                        record.heads[index].status = .stopped
                    }
                }
                await runtime(for: lead.id).ensureLoaded()
                await settleHydraJob(of: lead.id, ending: .recovered)
            }
        }
        await providers.refreshAll()
        // Load the live catalogs behind the launch seeds, overlapped. Claude's brings its
        // slash commands too, so the picker and the composer are complete before any turn.
        // ZCode's is a read of the app's bundled config, cheap enough to load up front.
        await withTaskGroup(of: Void.self) { group in
            for provider in [ProviderKind.claude, .codex, .tivanoCode, .dsh, .zcode] where providers.status(provider).isInstalled && (provider != .dsh || settings.isEnabled(provider)) {
                group.addTask { await self.providers.loadCatalog(provider) }
            }
        }
        // Read-only version checks from here on. A model that needs a newer CLI still
        // updates when that reply arrives; nothing in this loop installs on a timer.
        providers.isProviderBusy = { [weak self] provider in
            guard let self else { return false }
            if provider == .codex, self.voice?.hasPendingWork == true { return true }
            for runtime in self.runtimes.values {
                // A Hydra review runs on another vendor's CLI than the thread's own provider.
                if runtime.hydraReviewProvider == provider { return true }
                if Self.hasActiveTasks(runtime) && runtime.thread?.provider == provider { return true }
            }
            return false
        }
        providers.startCLIUpdateChecks()
        // Last, once nothing the first click needs is waiting on the disk: the attachment
        // files no thread refers to any more go, a day after they were written.
        if !libraryWritesBlocked { await Storage.sweepOrphanedAttachments() }
    }

    // MARK: - Lookup

    /// One project, observed on its own: only a change to this project re-renders the caller.
    func project(_ id: UUID?) -> Project? {
        guard let id else { return nil }
        return projectCells[id]?.value ?? nil
    }

    /// One thread, observed on its own: only a change to this thread re-renders the caller.
    func thread(_ id: UUID) -> ChatThread? {
        threadCells[id]?.value ?? nil
    }

    var selectedThread: ChatThread? {
        selectedThreadID.flatMap(thread)
    }

    var currentAffiliation: ThreadAffiliation {
        if let selectedThread { return selectedThread.affiliation }
        if let saved = settings.lastThreadAffiliation { return saved }
        if let recent = threads.filter({ !$0.isHelper && !$0.isArchived && $0.workspaceRef == nil }).max(by: { $0.updatedAt < $1.updatedAt }) {
            return recent.affiliation
        }
        return .standalone
    }

    var currentProject: Project? { project(currentAffiliation.projectID) }

    private func rememberAffiliation(_ affiliation: ThreadAffiliation) {
        if settings.lastThreadAffiliation != affiliation {
            settings.lastThreadAffiliation = affiliation
        }
        if settings.lastProjectID != affiliation.projectID {
            settings.lastProjectID = affiliation.projectID
        }
    }

    /// Resolves without touching disk. A missing project is an error, never a task.
    func executionDirectory(for thread: ChatThread) throws -> String {
        var current = thread
        var visited = Set<UUID>()
        while visited.insert(current.id).inserted {
            if let workspace = current.controlWorkspace, workspace.enforcesExecutionReadiness, workspace.phase != .ready {
                throw ControlFailure(code: workspace.phase == .preparing ? .workspacePreparing : .workspaceFailed)
            }
            // A ready worktree without its checkout must not run in the project's default directory.
            if let workspace = current.controlWorkspace, workspace.enforcesExecutionReadiness,
               workspace.mode == .worktree, workspace.phase == .ready,
               current.worktreePath?.isEmpty != false {
                throw ControlFailure(code: .workspaceFailed)
            }
            if let id = current.projectID {
                guard let project = project(id) else {
                    throw ProviderError.failed(Chrome.localized("This thread's project is unavailable."))
                }
                return current.executionDirectory(projectPath: project.path)
            }
            if let target = current.hydra?.targetCheckout, !target.isEmpty {
                return current.executionDirectory(projectPath: target)
            }
            guard let parentID = current.parentThreadID else {
                return StoragePaths.taskWorkspace(current.id).path
            }
            guard let parent = self.thread(parentID) else {
                throw ProviderError.failed(Chrome.localized("This task's parent is unavailable."))
            }
            current = parent
        }
        throw ProviderError.failed(Chrome.localized("This task's parent is unavailable."))
    }

    @discardableResult
    func ensureExecutionDirectory(for thread: ChatThread) throws -> String {
        let directory = try executionDirectory(for: thread)
        if thread.projectID == nil {
            var owner = thread
            var visited: Set<UUID> = [owner.id]
            while let parentID = owner.parentThreadID, let parent = self.thread(parentID), parent.projectID == nil {
                guard visited.insert(parentID).inserted else { throw ProviderError.notRunning }
                owner = parent
            }
            if directory == StoragePaths.taskWorkspace(owner.id).path {
                try StoragePaths.ensureTaskWorkspace(owner.id)
            }
        }
        return directory
    }

    /// The project's top-level threads, in sidebar order. A helper whose parent is among
    /// them sits under that parent instead (see `helpers(of:)`); an ordinary helper whose
    /// parent is gone or archived stands
    /// on its own. Hydra heads only appear under their lead, even across projects.
    func threads(in project: Project) -> [ChatThread] { threads(in: .project(project.id)) }

    var standaloneTasks: [ChatThread] { threads(in: .standalone) }

    func threads(in affiliation: ThreadAffiliation) -> [ChatThread] {
        _ = threadsRevision
        guard let indices = threadIndex.projects[affiliation.projectID], !indices.isEmpty else { return [] }
        let isStandalone = affiliation == .standalone
        var keptIndices: [Int] = []
        var shownIDs: Set<UUID> = []
        for index in indices {
            guard !threadStorage[index].isArchived,
                  !threadStorage[index].isHydraHead,
                  !threadStorage[index].isInPanel,
                  threadStorage[index].workspaceRef == nil,
                  !isStandalone || !threadStorage[index].isHelper else { continue }
            keptIndices.append(index)
            shownIDs.insert(threadStorage[index].id)
        }
        guard !keptIndices.isEmpty else { return [] }
        var result: [ChatThread] = []
        result.reserveCapacity(keptIndices.count)
        for index in keptIndices {
            if let parentID = threadStorage[index].parentThreadID, shownIDs.contains(parentID) {
                continue
            }
            result.append(threadStorage[index])
        }
        result.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            switch (lhs.sortOrder, rhs.sortOrder) {
            case let (left?, right?) where left != right: return left < right
            // Threads created after a reorder have no place yet and stay on top.
            case (nil, .some): return true
            case (.some, nil): return false
            default: return lhs.createdAt > rhs.createdAt
            }
        }
        return result
    }

    /// Places a thread directly above or below another thread in the same project.
    /// Places a thread directly above or below another in its project. Returns whether the
    /// order changed, for a live drag that swaps one neighbour at a time.
    @discardableResult
    func moveThread(_ id: UUID, to targetID: UUID, placeAfter: Bool) -> Bool {
        guard id != targetID, let moving = thread(id), let target = thread(targetID),
              moving.projectID == target.projectID else { return false }
        let before = threads(in: moving.affiliation).map(\.id)
        var order = before
        order.removeAll { $0 == id }
        guard let index = order.firstIndex(of: targetID) else { return false }
        order.insert(id, at: placeAfter ? index + 1 : index)
        guard order != before else { return false }
        updateThreads(order) { position, thread in
            if thread.id == id { thread.isPinned = target.isPinned }
            thread.sortOrder = Double(position)
        }
        return true
    }

    /// Places a thread directly above or below another within the same group of the activity
    /// layout. Returns whether the order changed.
    @discardableResult
    func moveInActivity(_ id: UUID, to targetID: UUID, placeAfter: Bool, among peers: [UUID]) -> Bool {
        guard id != targetID, peers.contains(id), peers.contains(targetID) else { return false }
        var order = peers
        order.removeAll { $0 == id }
        guard let index = order.firstIndex(of: targetID) else { return false }
        order.insert(id, at: placeAfter ? index + 1 : index)
        guard order != peers else { return false }
        let calendar = Calendar.current
        updateThreads(order) { position, thread in
            thread.activityOrder = Double(position)
            thread.activityOrderDay = calendar.startOfDay(for: thread.updatedAt)
        }
        return true
    }

    @discardableResult
    func moveProject(_ id: UUID, to targetID: UUID, placeAfter: Bool) -> Bool {
        guard id != targetID, let moving = projects.first(where: { $0.id == id }),
              projects.contains(where: { $0.id == targetID }) else { return false }
        var reordered = projects
        reordered.removeAll { $0.id == id }
        guard let index = reordered.firstIndex(where: { $0.id == targetID }) else { return false }
        reordered.insert(moving, at: placeAfter ? index + 1 : index)
        guard reordered.map(\.id) != projects.map(\.id) else { return false }
        projects = reordered
        scheduleSave()
        return true
    }

    var archivedThreads: [ChatThread] {
        threads.filter(\.isArchived).sorted { $0.updatedAt > $1.updatedAt }
    }

    /// O(1) eligibility check for a single thread without scanning or sorting the full library.
    func isFloatingOrbEligible(_ id: UUID) -> Bool {
        guard let thread = thread(id) else { return false }
        return Self.isFloatingOrbEligibleThread(thread)
    }

    private static func isFloatingOrbEligibleThread(_ thread: ChatThread) -> Bool {
        !thread.isArchived && !thread.isHelper && !thread.isInPanel && !thread.isHydraHead && thread.workspaceRef == nil
    }

    /// Eligible top-level conversations for the floating chat orb, newest activity first:
    /// excludes archived threads, floating-panel threads, Hydra heads, and helpers.
    var floatingOrbEligibleThreads: [ChatThread] {
        threads
            .filter(Self.isFloatingOrbEligibleThread)
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    /// Threads in the order the sidebar shows them, for keyboard navigation: each thread
    /// followed by the helpers under it, unless they are folded away.
    var sidebarThreads: [ChatThread] {
        let projectThreads = projects.filter(\.isExpanded).flatMap { project in
            threads(in: project).flatMap { thread in
                thread.foldsHelpers ? [thread] : [thread] + helpers(of: thread.id)
            }
        }
        let tasks = standaloneTasks
        let attentionIDs = attentionThreadIDs
        let attention = attentionIDs.isEmpty
            ? Set<UUID>()
            : Set(tasks.lazy.map(\.id).filter { attentionIDs.contains($0) })
        let rest = tasks.filter { !attention.contains($0.id) }
        let days = Dictionary(grouping: rest.filter { !$0.isPinned }) {
            Calendar.current.startOfDay(for: $0.updatedAt)
        }
        let orderedTasks = ChatThread.orderedByActivity(tasks.filter { attention.contains($0.id) })
            + ChatThread.orderedByActivity(rest.filter(\.isPinned))
            + days.keys.sorted(by: >).flatMap { ChatThread.orderedByActivity(days[$0] ?? []) }
        return projectThreads + orderedTasks.flatMap { $0.foldsHelpers ? [$0] : [$0] + helpers(of: $0.id) }
    }

    /// The helpers that sit under a thread in the sidebar: spawned from it and not archived.
    /// Heads are there from the moment they go out, still in the lead's panel or not, so a
    /// chat with a team at work shows it; a helper popped out into its own panel is the
    /// one kind that leaves the list. Newest first, like the threads around them.
    func helpers(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { !$0.isArchived && (!$0.isInPanel || $0.isHydraHead) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// The heads a lead still shows in its floating panel, in the order they were sent out.
    /// The same list as `hydraHeads(of:)`, read through this thread's own cells: a write to
    /// a head of some other chat never re-renders this one.
    func panelHeads(of parentID: UUID) -> [ChatThread] {
        children(of: parentID)
            .filter { $0.isInPanel && !$0.isArchived && $0.isHydraHead }
            // A head sits in its roster place, in the order they were sent out.
            .sorted {
                let places = ($0.hydra?.index ?? Int.max, $1.hydra?.index ?? Int.max)
                return places.0 == places.1 ? $0.createdAt < $1.createdAt : places.0 < places.1
            }
    }

    /// The helper a thread spawned and still shows in its floating panel, if any, read
    /// through this thread's own cells. Heads have a panel of their own (`panelHeads(of:)`).
    func panelSubagent(of parentID: UUID) -> ChatThread? {
        children(of: parentID).first { $0.isInPanel && !$0.isArchived && !$0.isHydraHead }
    }

    func toggleHelpersFold(_ parentID: UUID) {
        updateThread(parentID) { $0.foldsHelpers.toggle() }
    }

    private static let defaultRuntimeCapacityLimit = 12

    func runtime(for id: UUID) -> ThreadRuntime {
        runtimeLastAccess[id] = ContinuousClock.now
        if let runtime = runtimes[id] { return runtime }
        let runtime = ThreadRuntime(threadID: id, app: self)
        runtimes[id] = runtime
        observeRuntimeAttention(id, runtime: runtime)
        if Self.hasActiveTasks(runtime) {
            updateTaskSleepPrevention()
        }
        if runtimes.count > Self.defaultRuntimeCapacityLimit, !runtimeCapacityScheduled {
            runtimeCapacityScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.runtimeCapacityScheduled = false
                self.releaseExcessIdleRuntimes()
                self.sweepExcessRuntimes()
            }
        }
        return runtime
    }

    /// Goes over the runtimes again every minute while there are more than the limit: one busy
    /// when the last was opened may be idle by now, and nothing else comes back for it. Ends
    /// once the count is within the limit; the next runtime past it starts it anew.
    private func sweepExcessRuntimes() {
        guard runtimeCapacitySweep == nil, runtimes.count > Self.defaultRuntimeCapacityLimit else { return }
        runtimeCapacitySweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                self.releaseExcessIdleRuntimes()
                if self.runtimes.count <= Self.defaultRuntimeCapacityLimit { break }
            }
            self?.runtimeCapacitySweep = nil
        }
    }

    /// How long a thread whose column was dropped is left out of prebuilding.
    private static let prebuildCooldown: Duration = .seconds(600)

    /// A column was dropped or handed to another thread.
    func noteColumnRemoved(_ id: UUID) {
        columnThreadIDs.remove(id)
        prebuildCooldowns[id] = ContinuousClock.now + Self.prebuildCooldown
    }

    func isPrebuildCoolingDown(_ id: UUID) -> Bool {
        prebuildCooldowns[id].map { $0 > ContinuousClock.now } ?? false
    }

    /// Reads the cells' presence only, never their values: this runs inside a view update,
    /// which must not come to depend on every thread listed here.
    func prunePrebuildCooldowns() {
        guard !prebuildCooldowns.isEmpty else { return }
        let now = ContinuousClock.now
        prebuildCooldowns = prebuildCooldowns.filter { $0.value > now && threadCells[$0.key] != nil }
    }

    private func handleMemoryPressure(critical: Bool) {
        for thread in threadStorage {
            DocumentPrefetch.shared.forget(thread.id)
        }
        TimelineBlockCache.removeAll()
        if let selectedThreadID, let activeSnapshot = cueSnapshots[selectedThreadID] {
            if cueSnapshots.count > 1 {
                cueSnapshots = [selectedThreadID: activeSnapshot]
            }
        } else if !cueSnapshots.isEmpty {
            cueSnapshots.removeAll()
        }
        localControl.handleMemoryPressure(critical: critical)
        releaseExcessIdleRuntimes(keeping: critical ? 2 : 4)
    }

    private static func heapifyOldest(_ entries: inout [(id: UUID, lastAccess: ContinuousClock.Instant)]) {
        guard entries.count > 1 else { return }
        for start in stride(from: entries.count / 2 - 1, through: 0, by: -1) {
            siftDownOldest(&entries, from: start)
        }
    }

    private static func popOldest(_ entries: inout [(id: UUID, lastAccess: ContinuousClock.Instant)]) -> UUID? {
        guard !entries.isEmpty else { return nil }
        let oldest = entries[0].id
        if entries.count == 1 {
            entries.removeLast()
            return oldest
        }
        entries[0] = entries.removeLast()
        siftDownOldest(&entries, from: 0)
        return oldest
    }

    private static func siftDownOldest(_ entries: inout [(id: UUID, lastAccess: ContinuousClock.Instant)], from start: Int) {
        let count = entries.count
        var parent = start
        while true {
            let left = parent * 2 + 1
            guard left < count else { break }
            let right = left + 1
            var smallest = parent
            if entries[left].lastAccess < entries[smallest].lastAccess {
                smallest = left
            }
            if right < count, entries[right].lastAccess < entries[smallest].lastAccess {
                smallest = right
            }
            guard smallest != parent else { break }
            entries.swapAt(parent, smallest)
            parent = smallest
        }
    }

    private func releaseExcessIdleRuntimes(keeping limit: Int = AppModel.defaultRuntimeCapacityLimit, isRetry: Bool = false) {
        guard runtimes.count > limit else {
            if isRetry { runtimeCapacityTarget = Self.defaultRuntimeCapacityLimit }
            return
        }
        let fallback = ContinuousClock.now
        var eligible: [(id: UUID, lastAccess: ContinuousClock.Instant)] = []
        // Routine eviction leaves a kept column its runtime; memory pressure does not.
        let sparesColumns = limit >= Self.defaultRuntimeCapacityLimit
        for id in runtimes.keys where canReleaseIdleRuntime(id) {
            if sparesColumns, columnThreadIDs.contains(id) { continue }
            eligible.append((id, runtimeLastAccess[id] ?? fallback))
        }
        var awaitingSave: Set<UUID> = []
        if !eligible.isEmpty {
            let needed = runtimes.count - limit
            if eligible.count <= needed {
                for entry in eligible {
                    guard runtimes.count > limit else { break }
                    releaseIdleRuntime(entry.id)
                    if runtimeReleasesAwaitingSave.contains(entry.id) { awaitingSave.insert(entry.id) }
                }
            } else {
                Self.heapifyOldest(&eligible)
                while runtimes.count > limit, let id = Self.popOldest(&eligible) {
                    releaseIdleRuntime(id)
                    if runtimeReleasesAwaitingSave.contains(id) { awaitingSave.insert(id) }
                }
            }
        }
        // Under memory pressure, warm idle sessions within the 10-minute keep-alive window
        // also yield so `releaseIdleRuntime` can drop their history from memory.
        if limit < Self.defaultRuntimeCapacityLimit, runtimes.count > limit {
            // Stop only as many warm sessions as the limit is exceeded by: runtimes that can
            // never be released must not make every warm session pay for them.
            // Releases still waiting on a save already count toward the target.
            var excess = runtimes.count - limit - awaitingSave.count
            if excess > 0 {
                var pressureEligible: [(id: UUID, lastAccess: ContinuousClock.Instant)] = []
                for id in runtimes.keys where !awaitingSave.contains(id) && canStopSessionForMemoryPressure(id) {
                    pressureEligible.append((id, runtimeLastAccess[id] ?? fallback))
                }
                if !pressureEligible.isEmpty {
                    Self.heapifyOldest(&pressureEligible)
                    while excess > 0, let id = Self.popOldest(&pressureEligible) {
                        guard let runtime = runtimes[id] else { continue }
                        runtime.stopHeadSessionAfterProviderHistory()
                        if releaseIdleRuntime(id) || runtimeReleasesAwaitingSave.contains(id) { excess -= 1 }
                        if runtimeReleasesAwaitingSave.contains(id) { awaitingSave.insert(id) }
                    }
                }
            }
        }
        // A save still under way just keeps the runtime for now; a failed one already
        // says so in its own timeline and retries there.
        guard !awaitingSave.isEmpty, !isRetry else {
            if isRetry { runtimeCapacityTarget = Self.defaultRuntimeCapacityLimit }
            return
        }
        runtimeCapacityTarget = min(runtimeCapacityTarget, limit)
        if runtimeCapacityRetry == nil {
            runtimeCapacityRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                let target = self.runtimeCapacityTarget
                self.releaseExcessIdleRuntimes(keeping: target, isRetry: true)
                self.runtimeCapacityRetry = nil
            }
        }
    }

    private func canStopSessionForMemoryPressure(_ id: UUID) -> Bool {
        guard let runtime = runtimes[id], selectedThreadID != id, voice.threadID != id,
              !(settings.floatingChatOrbEnabled && isFloatingOrbPodVisible && floatingOrbThreadID == id),
              let thread = thread(id) else {
            return false
        }
        let isFinishedHead = thread.isHydraHead && thread.hydra?.status != .running
        guard thread.parentThreadID == nil || thread.parentThreadID != selectedThreadID || isFinishedHead,
              selectedThread?.parentThreadID != id,
              // Stopping must leave nothing but the saved document, or the session dies and
              // the runtime stays anyway.
              runtime.holdsOnlyPersistedStateBesidesSession,
              !thread.isInPanel, thread.hydra?.status != .running,
              !runtime.isRunning, runtime.backgroundTasks.isEmpty,
              !Self.hasActiveTasks(runtime), runtime.approvals.isEmpty, runtime.questions.isEmpty,
              runtime.draft.isEmpty, runtime.followUps.isEmpty, !runtime.hasPendingSendForUpdate,
              !sessionsToRelease.contains(id), autoContinue.resumesAt[id] == nil,
              terminals.sessions(for: id).isEmpty,
              !children(of: id).contains(where: {
                  $0.hydra?.status == .running
                      || existingRuntime(for: $0.id).map { $0.isRunning || !$0.backgroundTasks.isEmpty } == true
              }) else { return false }
        return true
    }

    func existingRuntime(for id: UUID) -> ThreadRuntime? {
        runtimes[id]
    }

    /// Decodes threads' histories ahead of time, off the main thread, so opening one costs no
    /// parse on the click. Threads already open have their history in memory and are skipped.
    /// Urgent requests jump ahead of launch's warm-up.
    func warmDocuments(_ ids: [UUID], urgent: Bool = false) {
        let cold = ids.filter { runtimes[$0] == nil }
        guard !cold.isEmpty else { return }
        DocumentPrefetch.shared.warm(cold, urgent: urgent)
    }

    /// The rows either side of the selection within the thread's project, for the
    /// arrow keys and the next click.
    private func warmNeighbors(of id: UUID?) {
        warmDocuments(neighbors(of: id), urgent: true)
    }

    /// The rows either side of a thread within its project: what the arrow keys and the
    /// next click are most likely to open.
    func neighbors(of id: UUID?) -> [UUID] {
        guard let id, let thread = thread(id) else { return [] }
        let order = threads(in: thread.affiliation)
        guard let index = order.firstIndex(where: { $0.id == id }) else { return [] }
        var neighbors: [UUID] = []
        if index > 0 { neighbors.append(order[index - 1].id) }
        if index + 1 < order.count { neighbors.append(order[index + 1].id) }
        return neighbors
    }

    /// A thread left alone for ten minutes gives its agent process back, and its history
    /// with it when nothing but the saved document would be lost: the runtime goes, and
    /// opening the thread again reads it back from disk, with the provider session id on
    /// the thread resuming the conversation. A thread with a draft, an edit under way, work
    /// still owed to it or a terminal keeps its runtime, session stopped.
    private func scheduleIdleSessionStop(leaving id: UUID?) {
        guard isLibraryLoaded else { return }
        if let selectedThreadID {
            idleSessionStops.removeValue(forKey: selectedThreadID)?.cancel()
        }
        guard let id, runtimes[id] != nil else { return }
        if settings.floatingChatOrbEnabled, isFloatingOrbPodVisible, floatingOrbThreadID == id {
            idleSessionStops.removeValue(forKey: id)?.cancel()
            return
        }
        idleSessionStops[id]?.cancel()
        idleSessionStops[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(600))
                guard !Task.isCancelled, let self, self.selectedThreadID != id, let runtime = self.runtimes[id] else { return }
                // A turn still working or waiting on background tasks keeps its session; check again after the next interval.
                guard !runtime.isRunning, runtime.backgroundTasks.isEmpty, self.voice.threadID != id,
                      !(self.settings.floatingChatOrbEnabled && self.isFloatingOrbPodVisible && self.floatingOrbThreadID == id) else { continue }
                runtime.stopSession()
                if self.releaseIdleRuntime(id) { return }
                for _ in 0..<3 {
                    guard self.runtimeReleasesAwaitingSave.contains(id) else { break }
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    if self.releaseIdleRuntime(id) { return }
                }
                self.idleSessionStops[id] = nil
                return
            }
        }
    }

    private func canReleaseIdleRuntime(_ id: UUID) -> Bool {
        guard let runtime = runtimes[id], selectedThreadID != id, voice.threadID != id,
              !(settings.floatingChatOrbEnabled && isFloatingOrbPodVisible && floatingOrbThreadID == id),
              let thread = thread(id) else {
            return false
        }
        // Finished heads off the panel can be released even while their lead is selected;
        // passively rendered head views read `existingRuntime(for:)` or stored thread state.
        let isFinishedHead = thread.isHydraHead && thread.hydra?.status != .running
        guard thread.parentThreadID == nil || thread.parentThreadID != selectedThreadID || isFinishedHead,
              !thread.isInPanel, thread.hydra?.status != .running,
              !runtime.isRunning, runtime.backgroundTasks.isEmpty,
              !Self.hasActiveTasks(runtime),
              runtime.approvals.isEmpty, runtime.questions.isEmpty,
              runtime.draft.isEmpty, runtime.followUps.isEmpty, !runtime.hasPendingSendForUpdate,
              runtime.holdsOnlyPersistedState, !sessionsToRelease.contains(id),
              autoContinue.resumesAt[id] == nil, terminals.sessions(for: id).isEmpty,
              !children(of: id).contains(where: {
                  $0.hydra?.status == .running
                      || existingRuntime(for: $0.id).map { $0.isRunning || !$0.backgroundTasks.isEmpty } == true
              }) else { return false }
        return true
    }

    /// Drops an idle thread's runtime once its document is on disk. Returns
    /// whether it did; a runtime holding anything the document does not stays.
    @discardableResult
    func releaseIdleRuntime(_ id: UUID) -> Bool {
        runtimeReleasesAwaitingSave.remove(id)
        guard canReleaseIdleRuntime(id), let runtime = runtimes[id] else { return false }
        if runtime.unsavedSnapshot() != nil {
            runtime.saveNow()
            runtimeReleasesAwaitingSave.insert(id)
            return false
        }
        runtime.cancelPersistence()
        runtimes[id] = nil
        TimelineBlockCache.removeThread(id)
        setThreadAttention(id, needs: false)
        if activeTaskThreadIDs.contains(id) {
            updateTaskSleepPrevention()
        }
        runtimeLastAccess[id] = nil
        idleSessionStops.removeValue(forKey: id)?.cancel()
        return true
    }

    var workingDirectory: String? {
        guard let thread = selectedThread else { return nil }
        return try? executionDirectory(for: thread)
    }

    // MARK: - Projects

    @discardableResult
    func addProject(at url: URL) -> Project {
        let path = url.standardizedFileURL.path
        let normalized = PathIdentity.lexical(path)
        if let existing = projects.first(where: { PathIdentity.lexical($0.path) == normalized }) {
            unshelveForWork(existing.id)
            return project(existing.id) ?? existing
        }
        var project = Project(name: url.lastPathComponent, path: path)
        project.scripts = ProjectFile.scripts(at: url)
        projects.append(project)
        scheduleSave()
        return project
    }

    func chooseProjectFolder() {
        guard let added = addProjectsFromPanel() else { return }
        newThread(in: added)
    }

    /// The folder panel: every chosen folder joins the sidebar as a project and the last
    /// one added comes back, or nil when the panel was cancelled. Nothing else is made
    /// here, so a caller that already has a thread on screen (the new-thread prompt) can
    /// move that thread into the folder instead of leaving a second empty thread behind.
    @discardableResult
    func addProjectsFromPanel() -> Project? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add project"
        panel.message = "Choose a folder for your agents to work in."
        guard panel.runModal() == .OK else { return nil }
        var added: Project?
        for url in panel.urls { added = addProject(at: url) }
        return added
    }

    func updateProject(_ id: UUID, _ change: (inout Project) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        var project = projects[index]
        change(&project)
        guard project != projects[index] else { return }
        projects[index] = project
        scheduleSave()
    }

    func setProjectShelved(_ id: UUID, _ shelved: Bool) {
        updateProject(id) {
            if $0.isShelved != shelved { $0.shelfChangedAt = .now }
            $0.isShelved = shelved
            if shelved { $0.isExpanded = false }
        }
    }

    func autoShelveIdleProjects(now: Date = .now) {
        // A held mouse button may be a sidebar drag; moving a row out from under it would break the drag.
        guard settings.autoShelveDays > 0, !CaptureRun.isEnabled, NSEvent.pressedMouseButtons == 0 else { return }
        let selectedProjectID = selectedThread?.projectID
        var candidates: [UUID] = []
        for project in projects where !project.isShelved {
            let projectThreads = (threadIndex.projects[project.id] ?? []).map { threadStorage[$0] }
            let input = ProjectShelfPolicy.Input(
                isShelved: project.isShelved,
                addedAt: project.addedAt,
                lastActivity: projectThreads.map(\.updatedAt).max(),
                shelfChangedAt: project.shelfChangedAt,
                isBusy: projectThreads.contains { thread in
                    guard let runtime = existingRuntime(for: thread.id) else { return false }
                    return runtime.isRunning
                        || runtime.needsUserAttention
                        || !runtime.backgroundTasks.isEmpty || runtime.isWaitingForLimit
                },
                holdsSelection: selectedProjectID == project.id,
                hasUnread: projectThreads.contains { !$0.isArchived && $0.hasUnread }
            )
            if ProjectShelfPolicy.shouldAutoShelve(input, days: settings.autoShelveDays, now: now) {
                candidates.append(project.id)
            }
        }
        guard !candidates.isEmpty else { return }
        // One write to `projects` for the whole batch, so the list rebuilds once.
        let shelving = Set(candidates)
        var updated = projects
        for index in updated.indices where shelving.contains(updated[index].id) {
            updated[index].isShelved = true
            updated[index].isExpanded = false
            updated[index].shelfChangedAt = now
        }
        withAnimation(Chrome.panelSlide) { projects = updated }
        scheduleSave()
    }

    func unshelveForWork(_ projectID: UUID?) {
        guard let projectID, project(projectID)?.isShelved == true else { return }
        updateProject(projectID) {
            $0.isShelved = false
            $0.isExpanded = true
            $0.shelfChangedAt = .now
        }
    }

    var projectDeletionRequest: UUID?

    func requestProjectDeletion(_ project: Project) {
        projectDeletionRequest = project.id
    }

    func threadsRemovedWithProject(_ project: Project) -> [ChatThread] {
        descendantsIncluding(threads.filter { $0.projectID == project.id }.map(\.id))
    }

    func removeProject(_ project: Project) {
        let users = workspaces.workspaces(using: project.id)
        guard users.isEmpty else {
            alert = AppAlert(
                title: String(format: Chrome.localized("%@ is used by a workspace"), project.name),
                message: String(format: Chrome.localized("Delete the workspace first: %@."), users.map(\.name).joined(separator: ", "))
            )
            return
        }
        let removed = threadsRemovedWithProject(project)
        let ids = Set(removed.map(\.id))
        let cleanup = deletionCleanup(for: removed)
        var library = currentLibrary()
        library.threads.removeAll { ids.contains($0.id) }
        library.projects.removeAll { $0.id == project.id }
        guard commitLibrary(library) else { return }
        for id in ids {
            pendingLocalTurnStarts.removeValue(forKey: id)
            worktreeTasks.removeValue(forKey: id)?.cancel()
        }
        completeThreadDeletion(removed, cleanup: cleanup)
        projects.removeAll { $0.id == project.id }
        updateDockBadge()
        scheduleSave()
    }

    // MARK: - Threads

    /// Restores the most relevant existing chat in the last project without making launch
    /// an implicit "New thread" action. A chat interrupted by the previous process wins;
    /// otherwise the last active user chat does. With no chat, the existing empty state
    /// remains on screen until the user explicitly starts one.
    func openThreadOnLaunch() {
        guard isLibraryLoaded else {
            restoreSelectionAfterLoad = true
            return
        }
        restoreSelectionAfterLoad = false
        let affiliation = currentAffiliation
        let restored = threads
            .filter {
                $0.affiliation == affiliation && $0.isStandaloneListCandidate && !$0.isHelper
            }
            .max { lhs, rhs in
                let lhsInterrupted = lhs.lastStatus == .interrupted
                let rhsInterrupted = rhs.lastStatus == .interrupted
                if lhsInterrupted != rhsInterrupted { return !lhsInterrupted }
                return lhs.updatedAt < rhs.updatedAt
            }
        selectedThreadID = restored?.id
    }

    func insertWorkspaceThread(_ thread: ChatThread) {
        appendThreadIncrementally(thread)
        scheduleSave()
    }

    func deleteWorkspaceThreads(_ ids: [UUID]) {
        deleteThreads(descendantsIncluding(ids))
    }

    func insertVoiceHomeThread(_ thread: ChatThread) {
        appendThreadIncrementally(thread)
        unshelveForWork(thread.projectID)
        if let projectID = thread.projectID { updateProject(projectID) { $0.isExpanded = true } }
        scheduleSave()
    }

    @discardableResult
    func newThread(in project: Project? = nil, workspace: WorkspaceMode? = nil, selectInMainWindow: Bool = true) -> ChatThread? {
        newThread(affiliation: project.map { .project($0.id) } ?? .current, workspace: workspace, selectInMainWindow: selectInMainWindow)
    }

    @discardableResult
    func newThread(affiliation choice: NewThreadAffiliation, workspace: WorkspaceMode? = nil, overridingModel: NewThreadDefault? = nil, selectInMainWindow: Bool = true) -> ChatThread? {
        let affiliation: ThreadAffiliation
        switch choice {
        case .current:
            // An explicit worktree request still belongs to the current project.
            affiliation = !CaptureRun.isEnabled && workspace != .worktree && settings.newThreadLocation == .standalone
                ? .standalone : currentAffiliation
        case .standalone: affiliation = .standalone
        case .project(let id): affiliation = .project(id)
        }
        if let id = affiliation.projectID, project(id) == nil {
            alert = AppAlert(title: "Could not create thread", message: "This thread's project is unavailable.")
            return nil
        }
        let project = project(affiliation.projectID)
        if workspace == .worktree, project == nil {
            alert = AppAlert(title: "Worktree unavailable", message: "New worktrees need a git repository with at least one commit.")
            return nil
        }
        var thread = seededThread(
            in: project,
            carrying: selectedThread,
            modelSelection: CaptureRun.isEnabled ? nil : (overridingModel ?? settings.newThreadDefault),
            explicitSelection: !CaptureRun.isEnabled && overridingModel != nil
        )
        if project != nil, (workspace ?? settings.defaultWorkspaceMode) == .worktree {
            thread.controlWorkspace = ControlWorkspace(mode: .worktree, phase: .preparing, enforcesExecutionReadiness: false)
        }
        freshThreadIDs.insert(thread.id)
        appendThreadIncrementally(thread)
        unshelveForWork(project?.id)
        if let project { updateProject(project.id) { $0.isExpanded = true } }
        rememberAffiliation(affiliation)
        if selectInMainWindow {
            selectedThreadID = thread.id
        }
        scheduleSave()
        if project != nil, (workspace ?? settings.defaultWorkspaceMode) == .worktree {
            Task { await createWorktree(for: thread.id, explicit: workspace == .worktree) }
        }
        return thread
    }

    func takeFreshThread(_ id: UUID) -> Bool {
        freshThreadIDs.remove(id) != nil
    }

    /// Previews the model for quick chat without creating or selecting a thread.
    func newThreadPreview(overridingModel: NewThreadDefault? = nil) -> ChatThread {
        let affiliation: ThreadAffiliation = !CaptureRun.isEnabled && settings.newThreadLocation == .standalone
            ? .standalone : currentAffiliation
        let project = project(affiliation.projectID)
        return seededThread(in: project, carrying: selectedThread,
                          modelSelection: CaptureRun.isEnabled ? nil : (overridingModel ?? settings.newThreadDefault),
                          explicitSelection: !CaptureRun.isEnabled && overridingModel != nil)
    }

    /// Copies conversation context into an unsent thread with independent provider state.
    @discardableResult
    func forwardThread(_ sourceID: UUID) async -> ChatThread? {
        guard thread(sourceID) != nil else { return nil }
        let sourceRuntime = runtime(for: sourceID)
        await sourceRuntime.ensureLoaded()
        // The source can be renamed or removed while its history loads.
        guard let resolved = thread(sourceID), (try? executionDirectory(for: resolved)) != nil else { return nil }
        let project = project(resolved.projectID)
        let continuation = ThreadContinuation.capture(
            sourceID: sourceID,
            title: resolved.title,
            document: sourceRuntime.snapshotForPersistence()
        )
        var thread = seededThread(in: project, carrying: resolved)
        thread.title = String(format: Chrome.localized("Continued: %@"), resolved.displayTitle)
        thread.hasCustomTitle = true
        appendThreadIncrementally(thread)
        if let project { updateProject(project.id) { $0.isExpanded = true } }
        rememberAffiliation(thread.affiliation)
        let newRuntime = runtime(for: thread.id)
        guard await newRuntime.installContinuation(continuation), self.thread(thread.id) != nil else { return nil }
        selectedThreadID = thread.id
        scheduleSave()
        return thread
    }

    /// Creates a new independent thread branched from a specific turn in `sourceID`.
    @discardableResult
    func branchThread(from sourceID: UUID, at point: ThreadBranchPoint) async throws -> ChatThread {
        guard thread(sourceID) != nil else { throw ThreadBranchFailure.notFound }
        let sourceRuntime = runtime(for: sourceID)
        await sourceRuntime.ensureLoaded()
        // The source can be renamed, edited or removed while its history loads.
        guard let resolved = thread(sourceID) else { throw ThreadBranchFailure.notFound }
        do {
            _ = try executionDirectory(for: resolved)
        } catch {
            throw ThreadBranchFailure.directoryUnavailable
        }
        if sourceRuntime.isRunning || sourceRuntime.isReverting {
            throw ThreadBranchFailure.busy
        }
        guard sourceRuntime.canBranch(at: point) else {
            throw ThreadBranchFailure.unavailablePoint
        }
        let sourceDocument = sourceRuntime.snapshotForPersistence()
        guard var slice = ThreadBranch.slice(sourceDocument, at: point) else {
            throw ThreadBranchFailure.unavailablePoint
        }

        let project = project(resolved.projectID)
        var thread = seededThread(in: project, carrying: resolved)
        // The branch is the same chat from here on: its mode, permissions and Hydra
        // settings are the source's own, never the app's defaults for a new chat.
        thread.provider = resolved.provider
        thread.model = resolved.model
        thread.effort = resolved.effort
        thread.fastMode = resolved.fastMode
        thread.dshMode = resolved.dshMode
        thread.runtimeMode = resolved.runtimeMode
        thread.interactionMode = resolved.interactionMode
        thread.hydraEnabled = resolved.hydraEnabled
        thread.hydraEnabledIsExplicit = resolved.hydraEnabledIsExplicit
        thread.hydraPairID = resolved.hydraPairID
        thread.temporaryHydraPair = resolved.temporaryHydraPair
        thread.sameModelEfforts = resolved.sameModelEfforts
        thread.chimeraEnabled = resolved.chimeraEnabled
        thread.chimeraHydraSnapshot = resolved.chimeraHydraSnapshot
        thread.worktreePath = resolved.worktreePath
        thread.branch = resolved.branch
        // Same folder, same verified readiness (a CLI worktree's observed setup).
        thread.controlWorkspace = resolved.controlWorkspace
        // A branch of a branch keeps one prefix rather than stacking them.
        let branchPrefix = String(format: Chrome.localized("Branch: %@"), "")
        thread.title = resolved.displayTitle.hasPrefix(branchPrefix) && !branchPrefix.isEmpty
            ? resolved.displayTitle
            : String(format: Chrome.localized("Branch: %@"), resolved.displayTitle)
        thread.hasCustomTitle = true
        thread.branchOrigin = ThreadBranchOrigin(
            sourceID: sourceID,
            sourceTitle: resolved.displayTitle,
            lastCopiedTurnID: slice.lastTurn?.id
        )

        // Context the source itself was forwarded with sits before every kept turn.
        let inherited = slice.document.continuation ?? slice.document.forwardedContinuation
        var continuation: ThreadContinuation? = inherited
        if let lastTurn = slice.lastTurn {
            if resolved.provider.restoresFromTextTranscript {
                // The copied turns rebuild the rest; the forwarded context is not among them.
                thread.providerSessionID = nil
                thread.providerResumeAt = nil
                thread.providerForkPending = false
            } else {
                let canForkProviderSession = resolved.pendingProviderSwitch == nil
                    && Self.turnBelongsToCurrentSession(lastTurn, in: sourceDocument, of: resolved)
                var forkedNatively = false
                if canForkProviderSession {
                    switch resolved.provider {
                    case .claude:
                        if let sessionID = resolved.providerSessionID, !sessionID.isEmpty,
                           // Claude Code finds the session to fork by id from any folder, so a
                           // standalone chat's branch forks natively from its own task folder.
                           let anchor = lastTurn.providerAnchor, !anchor.isEmpty {
                            thread.providerSessionID = sessionID
                            thread.providerResumeAt = anchor
                            thread.providerForkPending = true
                            forkedNatively = true
                        }
                    case .codex:
                        if let providerTurnID = lastTurn.providerTurnID, !providerTurnID.isEmpty,
                           resolved.providerSessionID?.isEmpty == false,
                           let forkedID = try? await sourceRuntime.forkCodexSession(through: lastTurn) {
                            thread.providerSessionID = forkedID
                            thread.providerResumeAt = nil
                            thread.providerForkPending = false
                            forkedNatively = true
                        }
                    default:
                        break
                    }
                }
                if forkedNatively { continuation = nil }
                if !forkedNatively {
                    thread.providerSessionID = nil
                    thread.providerResumeAt = nil
                    thread.providerForkPending = false
                    // A forwarded source's own carried context precedes everything kept, so
                    // the branch's snapshot chains it the way a forward of a forward does.
                    var captured = slice.document
                    captured.continuation = captured.continuation ?? captured.forwardedContinuation
                    continuation = ThreadContinuation.capture(
                        sourceID: sourceID,
                        title: resolved.title,
                        document: captured
                    )
                }
            }
            if thread.providerSessionID == nil {
                for index in slice.document.turns.indices {
                    slice.document.turns[index].providerTurnID = nil
                    slice.document.turns[index].providerAnchor = nil
                }
            }
            thread.hasStartedTurn = true
            thread.lastStatus = lastTurn.status
        }

        if let projectID = thread.projectID, self.project(projectID) == nil {
            throw ThreadBranchFailure.directoryUnavailable
        }
        // A standalone chat works in a folder of its own, named by its id: the branch gets
        // a copy (an APFS clone) of the source's, so files the history refers to are there.
        if resolved.projectID == nil, resolved.parentThreadID == nil, resolved.hydra?.targetCheckout?.isEmpty != false {
            let from = StoragePaths.taskWorkspace(sourceID), to = StoragePaths.taskWorkspace(thread.id)
            await Task.detached(priority: .userInitiated) {
                let files = FileManager.default
                guard files.fileExists(atPath: from.path), !files.fileExists(atPath: to.path) else { return }
                try? files.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? files.copyItem(at: from, to: to)
            }.value
        }
        freshThreadIDs.insert(thread.id)
        appendThreadIncrementally(thread)
        if let project { updateProject(project.id) { $0.isExpanded = true } }
        rememberAffiliation(thread.affiliation)
        let newRuntime = runtime(for: thread.id)
        guard await newRuntime.installBranch(slice, continuation: continuation),
              let installed = self.thread(thread.id) else {
            freshThreadIDs.remove(thread.id)
            if let stray = self.thread(thread.id) {
                threads.removeAll { $0.id == thread.id }
                discardThreadState(stray)
            }
            throw ThreadBranchFailure.notFound
        }
        selectedThreadID = installed.id
        // Written now rather than after the save debounce: the branch is reported made.
        saveLibrary()
        return installed
    }

    private static func turnBelongsToCurrentSession(_ lastTurn: TurnRecord, in document: ThreadDocument, of thread: ChatThread) -> Bool {
        guard thread.pendingProviderSwitch == nil,
              let sessionID = thread.providerSessionID, !sessionID.isEmpty,
              let lastIndex = document.turns.firstIndex(where: { $0.id == lastTurn.id }) else {
            return false
        }
        if lastTurn.tokenSpends?.contains(where: { $0.provider != thread.provider }) == true {
            return false
        }
        switch thread.provider {
        case .claude:
            guard let anchor = lastTurn.providerAnchor, !anchor.isEmpty else { return false }
        case .codex:
            guard let turnID = lastTurn.providerTurnID, !turnID.isEmpty else { return false }
        default:
            return false
        }
        let laterTurns = document.turns[(lastIndex + 1)...]
        if laterTurns.contains(where: { turn in
            if turn.tokenSpends?.contains(where: { $0.provider != thread.provider }) == true { return true }
            if thread.provider == .claude && turn.providerTurnID != nil { return true }
            if thread.provider == .codex && turn.providerAnchor != nil { return true }
            return false
        }) {
            return false
        }
        let laterTurnIDs = Set(laterTurns.map(\.id))
        let lastItemIndex = document.items.lastIndex { $0.turnID == lastTurn.id }
        let checkedItems: ArraySlice<TimelineItem> = lastItemIndex.map { document.items[($0 + 1)...] } ?? document.items[...]
        for item in checkedItems {
            guard case .notice(let notice) = item.content else { continue }
            if let turnID = item.turnID {
                guard laterTurnIDs.contains(turnID) else { continue }
            } else if lastItemIndex == nil {
                continue
            }
            if matchesSessionBoundaryNotice(notice.message) { return false }
        }
        return true
    }

    private static func matchesSessionBoundaryNotice(_ message: String) -> Bool {
        let templates = [
            Chrome.localized("Continued with %@"),
            "Continued with %@",
            Chrome.localized("%@ no longer has this conversation. It starts a new one here, without the messages above."),
            "%@ no longer has this conversation. It starts a new one here, without the messages above."
        ]
        for template in templates {
            let parts = template.components(separatedBy: "%@")
            guard parts.count == 2 else { continue }
            let prefix = parts[0]
            let suffix = parts[1]
            if (!prefix.isEmpty || !suffix.isEmpty),
               message.hasPrefix(prefix), message.hasSuffix(suffix),
               message.count >= prefix.count + suffix.count {
                return true
            }
        }
        return false
    }

    private func applyPair(_ pair: HydraPair, to thread: inout ChatThread) {
        let lead = hydraLead(of: pair, for: thread)
        thread.model = lead.model
        thread.effort = lead.effort
        thread.fastMode = lead.fastMode
        thread.dshMode = lead.dshMode
        thread.hydraPairID = pair.id
        thread.hydraEnabled = settings.hydraDefaultEnabled
    }

    private func applyChimera(to thread: inout ChatThread) {
        thread.chimeraHydraSnapshot = ChimeraHydraSnapshot(
            hydraEnabled: settings.hydraDefaultEnabled,
            hydraPairID: nil,
            temporaryHydraPair: nil
        )
        thread.chimeraEnabled = true
        thread.hydraEnabled = false
        thread.hydraPairID = nil
        thread.temporaryHydraPair = nil
    }

    /// A chat as it would start in `project`, not yet in `threads`. Only ordinary new
    /// chats pass a fixed selection; continuations retain the existing inheritance chain.
    /// An explicit choice (quick chat's picker) wins over the project's pair; the passive default does not.
    /// A new chat, its same-model sub-agents at the effort last chosen for its model.
    private func seededThread(in project: Project?, carrying current: ChatThread?, modelSelection: NewThreadDefault? = nil, explicitSelection: Bool = false) -> ChatThread {
        var thread = makeThread(in: project, carrying: current, modelSelection: modelSelection, explicitSelection: explicitSelection)
        seedSameModelEffort(&thread)
        return thread
    }

    private func makeThread(in project: Project?, carrying current: ChatThread?, modelSelection: NewThreadDefault? = nil, explicitSelection: Bool = false) -> ChatThread {
        let installed = ProviderKind.allCases.filter { providers.status($0).isInstalled && settings.isEnabled($0) }
        let ready = ProviderKind.allCases.filter {
            let status = providers.status($0)
            return status.isInstalled && status.isSignedIn && settings.isEnabled($0)
        }
        // The project's own pair, when it has one, sets the provider before anything else.
        var projectPair = HydraPair.projectPair(project?.hydraPairID, in: hydraPickerPairs)
        let forcesChimera = (projectPair == nil || explicitSelection) && modelSelection?.isAdaptive == true
        if projectPair == nil || explicitSelection, let defaultChoice = modelSelection {
            switch defaultChoice {
            case .model(let selection):
                if providers.availableProviders.contains(selection.provider),
                   let option = providers.model(selection.modelID, for: selection.provider) {
                    let preference = settings.preference(for: selection.provider, model: option.id)
                    let effort = selection.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
                        ?? preference.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
                    return ChatThread(
                        projectID: project?.id,
                        provider: selection.provider,
                        model: option.id,
                        effort: effort,
                        runtimeMode: settings.defaultRuntimeMode,
                        fastMode: option.supportsFast && preference.fastMode
                    )
                }
            case .pair(let id):
                if let pair = hydraPickerPairs.first(where: { $0.id == id }),
                   providers.availableProviders.contains(pair.provider) {
                    // A pair with no lead model runs on any model, so the chat keeps the
                    // current chat's model when it is on the pair's provider, as the picker does.
                    let keepsCurrent = pair.orchestratorModel == nil && current?.provider == pair.provider
                    let model = keepsCurrent ? current?.model : providers.defaultModel(for: pair.provider)?.id
                    let preference = settings.preference(for: pair.provider, model: model)
                    var thread = ChatThread(
                        projectID: project?.id,
                        provider: pair.provider,
                        model: model,
                        effort: preference.effort,
                        runtimeMode: settings.defaultRuntimeMode,
                        fastMode: preference.fastMode
                    )
                    applyPair(pair, to: &thread)
                    return thread
                }
            case .adaptive(let selection):
                if let selection,
                   providers.availableProviders.contains(selection.provider),
                   let option = providers.model(selection.modelID, for: selection.provider) {
                    let preference = settings.preference(for: selection.provider, model: option.id)
                    let effort = selection.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
                        ?? preference.effort.flatMap { option.efforts.contains($0) ? $0 : nil }
                    var thread = ChatThread(
                        projectID: project?.id,
                        provider: selection.provider,
                        model: option.id,
                        effort: effort,
                        runtimeMode: settings.defaultRuntimeMode,
                        fastMode: option.supportsFast && preference.fastMode
                    )
                    applyChimera(to: &thread)
                    return thread
                } else if explicitSelection {
                    projectPair = nil
                }
            }
        }
        // With no chat to carry from (a fresh launch), the pair or adaptive mode last
        // entered is where the new chat starts. Before any preference has been recorded,
        // the chat last worked in stands in.
        let recentThread = current == nil
            ? threads.filter { !$0.isHelper && $0.workspaceRef == nil && (project != nil || $0.projectID == nil) }.max { $0.updatedAt < $1.updatedAt }
            : nil
        let recentSubagentThread = current == nil
            ? threads.filter { !$0.isHelper && $0.workspaceRef == nil && ($0.hydraEnabled || $0.chimeraEnabled) && (project != nil || $0.projectID == nil) }.max { $0.updatedAt < $1.updatedAt }
            : nil
        let useLastChimera = current == nil
            && (settings.chimeraDefaultEnabled ?? (settings.lastHydraPairID == nil && recentThread?.chimeraEnabled == true))
        let lastPairID = settings.lastHydraPairID ?? recentSubagentThread?.hydraPairID
        let lastPair = current == nil && settings.hydraDefaultEnabled && !forcesChimera && !useLastChimera
            ? lastPairID.flatMap { id in hydraPickerPairs.first { $0.id == id } }
            : nil
        var provider = projectPair?.provider ?? current?.provider ?? lastPair?.provider ?? settings.defaultProvider
        if !ready.isEmpty {
            if !ready.contains(provider) { provider = ready[0] }
        } else if !installed.isEmpty, !installed.contains(provider) {
            provider = installed[0]
        }
        if projectPair?.provider != provider { projectPair = nil }
        // A chat that starts on the project's pair takes that pair's lead model. A pair with
        // no lead model keeps the current chat's model, as the picker does.
        let carriesModel = projectPair?.orchestratorModel == nil && current?.provider == provider
        let model = carriesModel ? current?.model : providers.defaultModel(for: provider)?.id
        let preference = settings.preference(for: provider, model: model)
        let effort = carriesModel ? current?.effort : (preference.effort ?? settings.lastEffort(for: provider))
        let fastMode = carriesModel ? (current?.fastMode ?? false) : preference.fastMode
        var thread = ChatThread(
            projectID: project?.id,
            provider: provider,
            model: model,
            effort: effort,
            runtimeMode: settings.defaultRuntimeMode,
            fastMode: fastMode
        )
        // A chat made from one that leads a pair or uses adaptive mode carries that mode
        // along. With no chat to carry from, the remembered adaptive mode or last pair is
        // where the new chat starts. The project's pair wins over all of that unless
        // overridden explicitly.
        if let pair = projectPair {
            applyPair(pair, to: &thread)
        } else if forcesChimera {
            applyChimera(to: &thread)
        } else if carriesModel {
            if current?.chimeraEnabled == true {
                applyChimera(to: &thread)
            } else {
                thread.hydraPairID = inheritableHydraPair(from: current, into: project)
                thread.temporaryHydraPair = thread.hydraPairID == nil ? nil : current?.temporaryHydraPair
            }
        } else if current?.chimeraEnabled == true || useLastChimera {
            applyChimera(to: &thread)
        } else if let pair = lastPair, pair.provider == provider {
            applyPair(pair, to: &thread)
        }
        return thread
    }

    func updateThread(_ id: UUID, _ change: (inout ChatThread) -> Void) {
        guard let index = threadIndex.positions[id] else { return }
        let previous = threadStorage[index]
        var thread = previous
        change(&thread)
        defer { if isLibraryLoaded { announceLoweredPermissions() } }
        guard thread != previous else { return }
        if Self.controlListMembershipChanged(previous, thread) { controlThreadMembershipRevision &+= 1 }
        threadStorage[index] = thread
        if Self.hierarchyChanged(previous, thread) {
            synchronizeThreads()
        } else {
            let cell = threadCells[id]
            cell?.value = thread
            if Self.placementChanged(previous, thread) { sidebarPlacementRevision &+= 1 }
            if Self.archivedSearchChanged(previous, thread) { archivedSearchRevision &+= 1 }
            let wasDockUnread = Self.countsForDockBadge(previous)
            let isDockUnread = Self.countsForDockBadge(thread)
            if wasDockUnread != isDockUnread {
                dockBadgeUnreadCount += isDockUnread ? 1 : -1
            }
            let wasShelvedUnread = countsForShelvedUnread(previous)
            let isShelvedUnread = countsForShelvedUnread(thread)
            if wasShelvedUnread != isShelvedUnread {
                shelvedUnreadCount += isShelvedUnread ? 1 : -1
            }
            let wasRunningHead = Self.isRunningHead(previous)
            let isRunningHead = Self.isRunningHead(thread)
            if wasRunningHead != isRunningHead, let parentID = thread.parentThreadID {
                if isRunningHead {
                    if !parentsWithRunningHeads.contains(parentID) {
                        parentsWithRunningHeads.insert(parentID)
                    }
                } else if parentsWithRunningHeads.contains(parentID), !parentHasRunningHead(parentID) {
                    parentsWithRunningHeads.remove(parentID)
                }
            }
            threadsRevision &+= 1
            auditIncrementalStateIfEnabled(context: "updateThread")
        }
        scheduleSave()
    }

    private static func controlListMembershipChanged(_ previous: ChatThread, _ thread: ChatThread) -> Bool {
        previous.id != thread.id || previous.projectID != thread.projectID
            || previous.title != thread.title || previous.isArchived != thread.isArchived
            || previous.parentThreadID != thread.parentThreadID || previous.isHydraHead != thread.isHydraHead
    }

    private static func hierarchyChanged(_ previous: ChatThread, _ thread: ChatThread) -> Bool {
        previous.id != thread.id || previous.projectID != thread.projectID
            || previous.parentThreadID != thread.parentThreadID
    }

    /// The fields `ArchiveSearchTextCache` indexes, for a chat that is or was archived.
    private static func archivedSearchChanged(_ previous: ChatThread, _ thread: ChatThread) -> Bool {
        guard previous.isArchived || thread.isArchived else { return false }
        return previous.isArchived != thread.isArchived || previous.title != thread.title
            || previous.hydra?.persona.name != thread.hydra?.persona.name || previous.hydra?.task != thread.hydra?.task
    }

    private static func placementChanged(_ previous: ChatThread, _ thread: ChatThread) -> Bool {
        if previous.id != thread.id || previous.projectID != thread.projectID
            || previous.parentThreadID != thread.parentThreadID
            || previous.isArchived != thread.isArchived
            || previous.isHydraHead != thread.isHydraHead
            || previous.hydra?.index != thread.hydra?.index
            || previous.isPinned != thread.isPinned || previous.sortOrder != thread.sortOrder
            || previous.createdAt != thread.createdAt
            || previous.foldsHelpers != thread.foldsHelpers {
            return true
        }
        // Heads sit only under their lead (ordered by running status and `createdAt`),
        // never in project lists, standalone tasks, or Current Focus, and clearing
        // `isInPanel` after finishing never changes where a head sits.
        if thread.isHydraHead { return false }
        return previous.isInPanel != thread.isInPanel
            || previous.updatedAt != thread.updatedAt
            || previous.activityOrder != thread.activityOrder
            || previous.activityOrderDay != thread.activityOrderDay
    }

    /// Moves a thread to another project's folder: what the old folder's session and
    /// worktree left on it goes, the destination project opens so the row has a place to
    /// land, the last-worked-in project follows, and the sidebar is asked to bring the
    /// moved row into view. The runtime stops first, so no turn carries on against a
    /// folder the chat has left. Wrap the call in `withAnimation` to make the move glide
    /// in the sidebar; the model itself never animates.
    /// Commit the irreversible "has sent" boundary before handing work to a provider.
    func beginThreadTurn(_ id: UUID) -> Bool {
        guard let thread = thread(id) else { return false }
        if thread.hasStartedTurn { return true }
        updateThread(id) { $0.hasStartedTurn = true }
        guard persistenceEnabled else { return true }
        guard commitLibrary(currentLibrary()) else {
            updateThread(id) { $0.hasStartedTurn = false }
            return false
        }
        return true
    }

    /// `beginThreadTurn` for a caller that can wait. The whole-library write runs on the
    /// writer's queue while the main thread goes on: heads starting together each held the
    /// app still for one full save.
    func beginThreadTurnAsync(_ id: UUID) async -> Bool {
        guard let thread = thread(id) else { return false }
        if thread.hasStartedTurn { return true }
        updateThread(id) { $0.hasStartedTurn = true }
        guard persistenceEnabled else { return true }
        guard await commitLibraryAsync(currentLibrary()) else {
            updateThread(id) { $0.hasStartedTurn = false }
            return false
        }
        return true
    }

    func canChangeThreadAffiliation(_ id: UUID) -> Bool {
        guard let thread = thread(id), !thread.isHelper, !thread.isArchived, !thread.hasStartedTurn,
              thread.lastStatus == nil, !creatingWorktrees.contains(id), children(of: id).isEmpty else { return false }
        guard let runtime = existingRuntime(for: id) else { return true }
        return !runtime.isRunning && !runtime.isLoadingHistory && runtime.turns.isEmpty && !runtime.hasSentPrompts
    }

    func moveThread(_ id: UUID, toProject project: Project) {
        guard let thread = thread(id), self.project(project.id) != nil else { return }
        if thread.projectID == nil {
            Task { _ = await moveThreadAsync(id, to: .project(project.id)) }
        } else {
            applyThreadAffiliation(id, .project(project.id))
        }
    }

    @discardableResult
    func moveThreadAsync(
        _ id: UUID,
        to affiliation: ThreadAffiliation,
        animation: Animation? = nil
    ) async -> Bool {
        guard let initial = thread(id) else { return false }
        if initial.affiliation == affiliation { return true }
        guard canChangeThreadAffiliation(id) else { return false }
        let initialAffiliation = initial.affiliation
        do {
            if let projectID = affiliation.projectID, project(projectID) == nil {
                throw ProviderError.failed(Chrome.localized("This thread's project is unavailable."))
            }
            guard try await !Storage.hasStoredTurnsAsync(id) else { return false }
            guard let current = thread(id) else { return false }
            if current.affiliation == affiliation { return true }
            guard current.affiliation == initialAffiliation, canChangeThreadAffiliation(id) else { return false }
            if let projectID = affiliation.projectID, project(projectID) == nil {
                throw ProviderError.failed(Chrome.localized("This thread's project is unavailable."))
            }
            if let animation {
                withAnimation(animation) { applyThreadAffiliation(id, affiliation) }
            } else {
                applyThreadAffiliation(id, affiliation)
            }
            return true
        } catch {
            alert = AppAlert(title: "Could not change thread location", message: error.localizedDescription)
            return false
        }
    }

    private func applyThreadAffiliation(_ id: UUID, _ affiliation: ThreadAffiliation) {
        pendingLocalTurnStarts.removeValue(forKey: id)
        worktreeTasks.removeValue(forKey: id)?.cancel()
        existingRuntime(for: id)?.stopSession()
        terminals.closeAll(for: id)
        updateThread(id) { thread in
            thread.projectID = affiliation.projectID
            thread.worktreePath = nil
            thread.branch = nil
            thread.controlWorkspace = nil
            thread.providerSessionID = nil
            thread.providerResumeAt = nil
            thread.providerForkPending = false
            if affiliation == .standalone {
                thread.hydraPairID = nil
                thread.temporaryHydraPair = nil
            }
        }
        unshelveForWork(affiliation.projectID)
        if let projectID = affiliation.projectID { updateProject(projectID) { $0.isExpanded = true } }
        rememberAffiliation(affiliation)
        sidebarRevealThreadID = id
    }

    private func updateThreads(_ ids: [UUID], _ change: (Int, inout ChatThread) -> Void) {
        var updated = threads
        var changed = false
        for (position, id) in ids.enumerated() {
            guard let index = threadIndex.positions[id] else { continue }
            let previous = updated[index]
            change(position, &updated[index])
            changed = changed || previous != updated[index]
        }
        guard changed else { return }
        threads = updated
        scheduleSave()
    }

    /// updateThread for several threads at once: the same bookkeeping, one structure sync.
    func updateEachThread(_ ids: some Collection<UUID>, _ change: (inout ChatThread) -> Void) {
        var didChange = false
        var didChangeMembership = false
        var didChangeHierarchy = false
        var didChangePlacement = false
        var didChangeArchivedSearch = false
        var dockUnreadDelta = 0
        var shelvedUnreadDelta = 0
        var affectedRunningHeadParents: Set<UUID> = []
        var updatedIDs: [UUID] = []
        var seenUpdated: Set<UUID> = []
        var visitedAny = false
        for id in ids {
            guard let index = threadIndex.positions[id] else { continue }
            visitedAny = true
            let previous = threadStorage[index]
            var thread = previous
            change(&thread)
            guard thread != previous else { continue }
            didChange = true
            if Self.controlListMembershipChanged(previous, thread) { didChangeMembership = true }
            if Self.hierarchyChanged(previous, thread) { didChangeHierarchy = true }
            if Self.placementChanged(previous, thread) { didChangePlacement = true }
            if Self.archivedSearchChanged(previous, thread) { didChangeArchivedSearch = true }
            let wasDockUnread = Self.countsForDockBadge(previous)
            let isDockUnread = Self.countsForDockBadge(thread)
            if wasDockUnread != isDockUnread { dockUnreadDelta += isDockUnread ? 1 : -1 }
            let wasShelvedUnread = countsForShelvedUnread(previous)
            let isShelvedUnread = countsForShelvedUnread(thread)
            if wasShelvedUnread != isShelvedUnread { shelvedUnreadDelta += isShelvedUnread ? 1 : -1 }
            if Self.isRunningHead(previous) != Self.isRunningHead(thread) {
                if let parentID = previous.parentThreadID { affectedRunningHeadParents.insert(parentID) }
                if let parentID = thread.parentThreadID { affectedRunningHeadParents.insert(parentID) }
            }
            threadStorage[index] = thread
            if seenUpdated.insert(id).inserted { updatedIDs.append(id) }
        }
        defer { if visitedAny && isLibraryLoaded { announceLoweredPermissions() } }
        guard didChange else { return }
        if didChangeMembership { controlThreadMembershipRevision &+= 1 }
        if didChangeHierarchy {
            synchronizeThreads()
        } else {
            for id in updatedIDs {
                guard let index = threadIndex.positions[id] else { continue }
                let cell = threadCells[id]
                cell?.value = threadStorage[index]
            }
            if didChangePlacement { sidebarPlacementRevision &+= 1 }
            if didChangeArchivedSearch { archivedSearchRevision &+= 1 }
            if dockUnreadDelta != 0 { dockBadgeUnreadCount += dockUnreadDelta }
            if shelvedUnreadDelta != 0 { shelvedUnreadCount += shelvedUnreadDelta }
            if !affectedRunningHeadParents.isEmpty {
                reconcileParentsWithRunningHeads(for: affectedRunningHeadParents)
            }
            threadsRevision &+= 1
            auditIncrementalStateIfEnabled(context: "updateEachThread")
        }
        scheduleSave()
    }

    @ObservationIgnored private var announcedPermissionLowerings: Set<String> = []

    @discardableResult
    private func announceLoweredPermissions() -> Bool {
        let lowerings = PermissionLowering.drain()
        guard !lowerings.isEmpty else { return false }
        for lowered in lowerings {
            let key = "\(lowered.provider.rawValue)|\(lowered.from.rawValue)|\(lowered.to.rawValue)"
            guard announcedPermissionLowerings.insert(key).inserted else { continue }
            alert = AppAlert(
                title: "Permissions changed",
                message: String(format: Chrome.localized("Switched to %@: %@ does not support %@ permissions."),
                                Chrome.localized(lowered.to.title), lowered.provider.displayName, Chrome.localized(lowered.from.title))
            )
        }
        return true
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmed
        guard !trimmed.isEmpty else { return }
        updateThread(id) {
            $0.title = trimmed
            $0.hasCustomTitle = true
        }
    }

    private func clearThreadCueStateIfNeeded(_ threadID: UUID, runtime: ThreadRuntime?) {
        SidebarCuePeekController.shared.hide(for: threadID)
        runtime?.cancelPendingThreadCue()
        cueWarmTasks.removeValue(forKey: threadID)?.cancel()
        if cueSnapshots[threadID] != nil {
            cueSnapshots.removeValue(forKey: threadID)
        }
    }

    private func archivableThreadIDs(from id: UUID) -> (ordered: [UUID], set: Set<UUID>) {
        var ordered: [UUID] = []
        var seen: Set<UUID> = []
        func visit(_ currentID: UUID) {
            guard seen.insert(currentID).inserted else { return }
            for helper in helpers(of: currentID) {
                visit(helper.id)
            }
            ordered.append(currentID)
        }
        visit(id)
        return (ordered, seen)
    }

    func archive(_ id: UUID) {
        let probing = SwitchLatency.isActive
        let probeOuter = probing && archiveProbeDepth == 0
        if probing { archiveProbeDepth += 1 }
        defer { if probing { archiveProbeDepth -= 1 } }
        defer { if probeOuter { SwitchLatency.endAction() } }

        var isSelected = false
        var isRunning = false
        var t0: ContinuousClock.Instant?
        if probeOuter {
            archiveProbeSyncTotal = .zero
            archiveProbeSyncCount = 0
            SwitchLatency.beginAction("archive", id: id, title: thread(id)?.title)
            isRunning = existingRuntime(for: id).map { $0.phase != .idle } ?? false
            t0 = .now
        }

        // The helpers under a thread go with it, depth-first, and come back with it.
        let (orderedIDs, collectedSet) = archivableThreadIDs(from: id)
        let helperCount = max(0, orderedIDs.count - 1)
        let t1: ContinuousClock.Instant? = probeOuter ? .now : nil

        let deferredSelection: UUID??
        if let selected = selectedThreadID, collectedSet.contains(selected) {
            isSelected = true
            deferredSelection = .some(neighbor(of: selected, excluding: collectedSet))
        } else {
            deferredSelection = nil
        }
        let t2: ContinuousClock.Instant? = probeOuter ? .now : nil

        for threadID in orderedIDs {
            pendingLocalTurnStarts.removeValue(forKey: threadID)
            if let creation = worktreeTasks.removeValue(forKey: threadID) {
                creation.cancel()
                // Like a restart mid-preparation: the thread has no worktree, so its first
                // turn must not fall back to the project's own checkout once it is restored.
                updateThread(threadID) {
                    guard $0.worktreePath == nil, $0.controlWorkspace?.phase == .preparing else { return }
                    $0.controlWorkspace?.phase = .failed
                    $0.controlWorkspace?.failure = ControlFailure(code: .workspaceFailed, detail: "archived_during_preparation")
                }
            }
            let runtime = existingRuntime(for: threadID)
            runtime?.stopSession()
            clearThreadCueStateIfNeeded(threadID, runtime: runtime)
            if autoContinue.offers[threadID] != nil || autoContinue.resumesAt[threadID] != nil {
                autoContinue.dismiss(threadID)
            }
            releaseHydraCopy(of: threadID)
        }
        let t3: ContinuousClock.Instant? = probeOuter ? .now : nil

        updateEachThread(orderedIDs) {
            $0.isArchived = true
            $0.isPinned = false
        }
        let t4: ContinuousClock.Instant? = probeOuter ? .now : nil

        CheckoutClaims.deactivate(owners: collectedSet)
        // An archived thread is out of the list, so its unread mark leaves the dock with it.
        updateDockBadge()
        if let nextSelection = deferredSelection {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, let selected = self.selectedThreadID, collectedSet.contains(selected) else { return }
                let target: UUID?
                if let nextSelection {
                    if let candidate = self.thread(nextSelection), !candidate.isArchived {
                        target = nextSelection
                    } else {
                        target = self.neighbor(of: nextSelection, excluding: collectedSet)
                            ?? self.sidebarThreads.first(where: { !collectedSet.contains($0.id) })?.id
                    }
                } else {
                    target = nil
                }
                self.selectedThreadID = target
            }
        }

        if let t0, let t1, let t2, let t3, let t4 {
            let t5 = ContinuousClock.now
            SwitchLatency.note(
                "archive steps: helpers=\(helperCount) selected=\(isSelected) running=\(isRunning) " +
                "collect=\(SwitchLatency.ms(t0.duration(to: t1)))ms " +
                "neighborResolve=\(SwitchLatency.ms(t1.duration(to: t2)))ms " +
                "sideEffects=\(SwitchLatency.ms(t2.duration(to: t3)))ms " +
                "update=\(SwitchLatency.ms(t3.duration(to: t4)))ms " +
                "tail=\(SwitchLatency.ms(t4.duration(to: t5)))ms " +
                "sync=\(SwitchLatency.ms(archiveProbeSyncTotal))msx\(archiveProbeSyncCount) " +
                "total=\(SwitchLatency.ms(t0.duration(to: t5)))ms"
            )
        }
    }

    func unarchive(_ id: UUID) {
        var ids = [id]
        for helper in children(of: id) where helper.isArchived {
            ids.append(helper.id)
        }
        updateEachThread(ids) { $0.isArchived = false }
        for threadID in ids {
            CheckoutClaims.activate(owner: threadID)
        }
        // Back in the list, an unread thread counts again.
        updateDockBadge()
    }

    /// Asks before archiving the selected thread: the window's sidebar list claims the
    /// request in the same update, and either asks on the row or archives.
    func askToArchiveSelectedThread() {
        guard let id = selectedThreadID, thread(id) != nil else { return }
        // Nothing in it, nothing typed for it: there is nothing to keep, so it goes the way
        // an empty tab does, with no question. A history still being read is not "nothing",
        // nor is one held because it would neither read nor move aside, nor older turns kept
        // unread on disk: their files would go with it.
        if let runtime = existingRuntime(for: id), !runtime.isLoadingHistory, !runtime.isSubmitting, !runtime.historyHeld, runtime.historyUnreadTurns.isEmpty, runtime.turns.isEmpty,
           runtime.continuation == nil, runtime.draft.isEmpty, runtime.followUps.isEmpty, !runtime.isRunning {
            withAnimation(Chrome.panelSlide) { delete(id) }
            return
        }
        if !sidebar.isVisible || SettingsNavigation.shared.isPresented || !WindowManager.shared.isMainVisible {
            withAnimation(Chrome.panelSlide) { archive(id) }
            return
        }
        archiveRequest = ArchiveRequest(threadID: id)
    }

    /// An archive asked for with the shortcut: the window's sidebar list claims it in the
    /// same update, and either asks on the row or archives.
    struct ArchiveRequest: Equatable {
        let id = UUID()
        let threadID: UUID
    }

    /// Pending shortcut archive request, claimed in the same update by the window's sidebar
    /// list, which either asks on the row or archives.
    var archiveRequest: ArchiveRequest?

    func delete(_ id: UUID, removeWorktree: Bool = false) {
        guard thread(id) != nil else { return }
        deleteThreads(descendantsIncluding([id]), removeWorktree: removeWorktree ? id : nil)
    }

    /// Deletes archived chats and their helpers after their removal is safely on disk.
    func deleteArchivedThreads() {
        deleteThreads(descendantsIncluding(threads.filter(\.isArchived).map(\.id)))
    }

    /// Deletes the selected archived chats and their helpers, as a single delete does.
    func deleteArchivedThreads(ids: Set<UUID>) {
        deleteThreads(descendantsIncluding(threads.filter { $0.isArchived && ids.contains($0.id) }.map(\.id)))
    }

    private func descendantsIncluding(_ roots: [UUID]) -> [ChatThread] {
        var ids = Set(roots)
        var pending = roots
        while let id = pending.popLast() {
            for child in children(of: id) where ids.insert(child.id).inserted { pending.append(child.id) }
        }
        return threads.filter { ids.contains($0.id) }
    }

    private struct ThreadDeletionCleanup {
        let directory: String
        let id: UUID
        let copy: String?
        let patchBase: String?
        let headName: String?
    }

    private func deletionCleanup(for removed: [ChatThread], removeWorktree: UUID? = nil) -> [ThreadDeletionCleanup] {
        let removedIDs = Set(removed.map(\.id))
        let keptWorktrees = Set(threads.compactMap { surviving -> String? in
            guard !removedIDs.contains(surviving.id),
                  let path = surviving.worktreePath, !path.isEmpty else { return nil }
            return PathIdentity.resolved(path)
        })
        let managed = PathIdentity.resolved(Storage.worktreesDirectory.path)
        return removed.compactMap { thread in
            guard let directory = try? executionDirectory(for: thread) else { return nil }
            let ownsCopy = thread.hydra?.hasOwnCopy == true
                || (!thread.isHelper && thread.id == removeWorktree)
            let copy = ownsCopy ? thread.worktreePath : nil
            let safeCopy = copy.flatMap { path -> String? in
                let resolved = PathIdentity.resolved(path)
                guard resolved != managed,
                      PathIdentity.isInside(resolved, managed),
                      !projects.contains(where: {
                          PathIdentity.isInside(PathIdentity.resolved($0.path), resolved)
                      }),
                      thread.hydra?.targetCheckout.map({ PathIdentity.resolved($0) == resolved }) != true,
                      !keptWorktrees.contains(resolved),
                      !threads.contains(where: { $0.id == thread.parentThreadID && $0.worktreePath.map(PathIdentity.resolved) == resolved }) else { return nil }
                return path
            }
            // Unfinished or unlanded work in a head's own copy is kept as a patch before
            // the copy goes, so the base it diffs against and the head's name are
            // captured here too (see completeThreadDeletion).
            let keepsPatch = safeCopy != nil && thread.hydra.map { info in
                info.hasOwnCopy && (!info.isFinished || !(info.landing?.landed == true || info.landing?.isEmpty == true))
            } == true
            // Capture the actual checkout before its project and runtime disappear.
            return ThreadDeletionCleanup(directory: directory, id: thread.id, copy: safeCopy,
                                         patchBase: keepsPatch ? thread.hydra?.baseTree : nil,
                                         headName: keepsPatch ? thread.hydra?.persona.name : nil)
        }
    }

    private func deleteThreads(_ removed: [ChatThread], removeWorktree: UUID? = nil) {
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.id))
        let cleanup = deletionCleanup(for: removed, removeWorktree: removeWorktree)
        var library = currentLibrary()
        library.threads.removeAll { ids.contains($0.id) }
        guard commitLibrary(library) else { return }
        for id in ids {
            pendingLocalTurnStarts.removeValue(forKey: id)
            worktreeTasks.removeValue(forKey: id)?.cancel()
        }
        completeThreadDeletion(removed, cleanup: cleanup)
        updateDockBadge()
        scheduleSave()
    }

    private func completeThreadDeletion(_ removed: [ChatThread], cleanup: [ThreadDeletionCleanup]) {
        let ids = Set(removed.map(\.id))
        CheckoutClaims.deactivate(owners: ids)
        if let voiceThreadID = voice.threadID, ids.contains(voiceThreadID) { voice.end() }
        for thread in removed where thread.isHydraHead && thread.hydra?.isFinished == false {
            finishHydraHead(thread.id, status: .interrupted, summary: nil)
        }
        if let selectedThreadID, ids.contains(selectedThreadID) { selectNeighbor(of: selectedThreadID) }
        threads.removeAll { ids.contains($0.id) }
        if let selectedThreadID, ids.contains(selectedThreadID) { self.selectedThreadID = nil }
        for thread in removed { discardThreadState(thread, deletingDocument: false) }
        Storage.deleteDocuments(removed.map(\.id))
        let sessionIDs = Set(removed.flatMap { thread in
            [thread.providerSessionID, thread.pendingProviderSwitch?.providerSessionID].compactMap { $0 }
        })
        let backups = StoragePaths.hydraBackupsRoot
        Task.detached {
            TivanoCodeSession.deleteSessionFiles(threadIDs: ids, sessionIDs: sessionIDs)
            for id in ids {
                try? FileManager.default.removeItem(at: backups.appendingPathComponent(id.uuidString))
            }
        }
        Task {
            // Helpers can share a parent's checkout, so clear every checkpoint before
            // removing any of the owned worktrees those refs are reached through.
            for item in cleanup { await Git(item.directory).deleteCheckpoints(thread: item.id) }
            for item in cleanup {
                guard let copy = item.copy else { continue }
                do {
                    if let base = item.patchBase {
                        // The work survives in the patch, so the copy goes even with changes.
                        guard await keepHydraCopyAsPatch(item.id, name: item.headName ?? "head", copy: copy, base: base) else {
                            alert = AppAlert(title: "Could not remove worktree", message: Chrome.localized("The sub-agent's unfinished work could not be preserved. Its copy was kept so you can retry."))
                            continue
                        }
                    } else {
                        guard let status = await Git(copy).status(), status.changedFiles == 0 else {
                            alert = AppAlert(title: "Could not remove worktree", message: Chrome.localized("The worktree has changes or could not be inspected. Its files were kept."))
                            continue
                        }
                    }
                    let root = try await Git(item.directory).repositoryRoot()
                    try await Git(root.path).removeWorktree(at: copy, force: item.patchBase != nil)
                    WorkingTreeWatch.unmarkEphemeral(URL(fileURLWithPath: copy))
                } catch {
                    alert = AppAlert(title: "Could not remove worktree", message: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Subagents

    /// Helpers whose panel closed while they worked: their session goes once the
    /// interrupted turn has finished (see turnFinished).
    @ObservationIgnored private var sessionsToRelease: Set<UUID> = []

    /// The panel helper a thread will reuse. With panels off, reuse also finds the newest
    /// plain helper outside a panel, preferring one still at work.
    func subagent(of parentID: UUID) -> ChatThread? {
        if let panel = panelSubagent(of: parentID) { return panel }
        guard !settings.hydraAutoOpensPanels else { return nil }
        let candidates = children(of: parentID)
            .filter { !$0.isArchived && !$0.isHydraHead && !$0.isInPanel }
            .sorted { $0.createdAt > $1.createdAt }
        return candidates.first { isWorkingHelper($0) } ?? candidates.first
    }

    /// Opens a helper's panel beside its parent without touching its runtime.
    func showSubagentPanel(_ id: UUID) {
        guard let parentThreadID = thread(id)?.parentThreadID else { return }
        // The panel shows one plain helper; any other one returns to the sidebar,
        // still running, instead of being hidden behind the requested one.
        for other in children(of: parentThreadID) where other.id != id && other.isInPanel && !other.isHydraHead {
            updateThread(other.id) { $0.isInPanel = false }
        }
        updateThread(id) { $0.isInPanel = true }
        selectedThreadID = parentThreadID
    }

    /// The newest plain helper working outside a panel, using the sidebar's activity test.
    func runningHelperOutsidePanel(of parentID: UUID) -> ChatThread? {
        children(of: parentID)
            .filter { !$0.isHydraHead && !$0.isInPanel }
            .sorted { $0.createdAt > $1.createdAt }
            .first { isWorkingHelper($0) }
    }

    private func isWorkingHelper(_ thread: ChatThread) -> Bool {
        guard let runtime = existingRuntime(for: thread.id) else { return false }
        return runtime.isRunning || !runtime.backgroundTasks.isEmpty
    }

    private func hideFloatingSubagentPanels() {
        for helper in threads where helper.isHelper && !helper.isHydraHead && helper.isInPanel {
            updateThread(helper.id) { $0.isInPanel = false }
        }
        for runtime in runtimes.values {
            runtime.isHydraPanelHidden = true
        }
    }

    /// Adds a thread the app made for another thread: a head, say. The caller selects it
    /// or leaves it in a panel as it sees fit.
    func insertThread(_ thread: ChatThread) {
        appendThreadIncrementally(thread)
        scheduleSave()
    }

    /// Closes a helper's panel: its turn stops, and it moves to the sidebar under the thread
    /// that spawned it, as a smaller row, so what it did stays a click away.
    func closeSubagent(_ id: UUID) {
        guard thread(id) != nil else { return }
        // Closing only folds the panel away: a helper still at work keeps working, shown by
        // the pill at the end of its parent's stream and in the sidebar; an idle one has
        // nothing to wait for and lets its session go.
        if let runtime = existingRuntime(for: id), !runtime.isRunning, runtime.backgroundTasks.isEmpty {
            runtime.stopSession()
        }
        updateThread(id) { $0.isInPanel = false }
    }

    private func discardThreadState(_ thread: ChatThread, deletingDocument: Bool = true) {
        if thread.id == floatingOrbThreadID, let runtime = runtimes[thread.id] {
            FloatingOrbController.shared.captureBoundDraftBeforeDiscard(threadID: thread.id, draft: runtime.draft)
        }
        hydraHeadRetries[thread.id] = nil
        runtimeLastAccess[thread.id] = nil
        idleSessionStops.removeValue(forKey: thread.id)?.cancel()
        finishedHeadReleases.removeValue(forKey: thread.id)?.cancel()
        prebuildCooldowns[thread.id] = nil
        clearThreadCueStateIfNeeded(thread.id, runtime: runtimes[thread.id])
        if autoContinue.offers[thread.id] != nil || autoContinue.resumesAt[thread.id] != nil {
            autoContinue.dismiss(thread.id)
        }
        runtimes[thread.id]?.cancelPersistence()
        runtimes[thread.id]?.failExternalControl(ControlFailure(code: .notFound))
        runtimes[thread.id]?.stopSession()
        runtimes[thread.id] = nil
        if selectedThreadID != thread.id {
            selectionCells[thread.id] = nil
        }
        TimelineBlockCache.removeThread(thread.id)
        TimelinePresentationStore.remove(thread.id)
        setThreadAttention(thread.id, needs: false)
        updateTaskSleepPrevention()
        terminals.closeAll(for: thread.id)
        if deletingDocument { Storage.deleteDocument(thread.id) }
    }

    /// The chat `archive` selects when this one goes.
    func archiveSuccessor(of id: UUID) -> UUID? {
        neighbor(of: id, excluding: archivableThreadIDs(from: id).set)
    }

    private func neighbor(of id: UUID, excluding: Set<UUID>) -> UUID? {
        let order = sidebarThreads
        guard let index = order.firstIndex(where: { $0.id == id }) else { return nil }
        if let after = order[(index + 1)...].first(where: { !excluding.contains($0.id) }) {
            return after.id
        }
        if let before = order[..<index].last(where: { !excluding.contains($0.id) }) {
            return before.id
        }
        return nil
    }

    private func selectNeighbor(of id: UUID) {
        selectedThreadID = neighbor(of: id, excluding: [id])
    }

    var topScript: ProjectScript? {
        guard let selectedThreadID, let thread = thread(selectedThreadID) else { return nil }
        return project(thread.projectID)?.scripts.first
    }

    func runScript(_ script: ProjectScript, threadID: UUID) {
        guard let thread = thread(threadID), let project = project(thread.projectID) else { return }
        terminals.run(script, threadID: threadID, directory: thread.executionDirectory(projectPath: project.path))
        runtime(for: threadID).isTerminalVisible = true
    }

    /// An explicit user navigation acknowledges only the result currently on this thread.
    func openThread(_ id: UUID) {
        guard let thread = thread(id) else { return }
        if let ref = thread.workspaceRef {
            workspaces.present(ref)
            return
        }
        markRead(id, revision: thread.unreadRevision)
        selectedThreadID = id
    }

    func selectThread(offset: Int) {
        let order = sidebarThreads
        guard !order.isEmpty else { return }
        guard let current = selectedThreadID, let index = order.firstIndex(where: { $0.id == current }) else {
            if let first = order.first { openThread(first.id) }
            return
        }
        openThread(order[(index + offset + order.count) % order.count].id)
    }

    /// The longest branch name Tivano accepts, in characters; git's own limit is a
    /// 255-byte file name per path component, and a CJK character takes three.
    static let branchNameLimit = 60

    /// Letters of any script (Chinese included), digits and `-_./`. Git accepts more, but
    /// quotes, `$`, backticks, `@` and emoji break the unquoted shell commands agents
    /// write and many CI tools that reuse branch names.
    private static let branchNameCharacters = CharacterSet.letters.union(.decimalDigits)
        .union(CharacterSet(charactersIn: "-_./"))

    /// What the user typed, with its spaces turned into dashes.
    static func normalizedBranchName(_ raw: String) -> String {
        raw.trimmed.replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
    }

    static func suggestedBranchName(title: String, threadID: UUID) -> String {
        let fallback = "tivano/\(threadID.uuidString.lowercased().prefix(8))"
        let title = title.trimmed
        guard title != ChatThread.untitled else { return fallback }
        // The slug keeps letters, digits, `-` and `_`; everything else, `.` and `/` included, becomes a dash.
        let kept = CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "-_"))
        let replaced = title.unicodeScalars.map { kept.contains($0) ? String($0) : "-" }.joined()
        let slug = String(replaced.replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? fallback : "tivano/\(slug)"
    }

    enum BranchNameCheck {
        case accepted(String)
        case rejected(String)
        /// The branch has an upstream: renaming it locally leaves the remote branch and any
        /// pull request under the old name, so the user confirms first.
        case pushed(name: String, upstream: String)
    }

    /// Checks a new name for a worktree's branch, or for the branch of a worktree about to
    /// be created when `renaming` is nil. `directory` is any checkout of the repository.
    func checkBranchName(_ raw: String, in directory: String, renaming old: String?) async -> BranchNameCheck {
        let name = Self.normalizedBranchName(raw)
        guard !name.isEmpty, name != old else { return .rejected("") }
        guard name.count <= Self.branchNameLimit else {
            return .rejected(String(format: AppText.localized("Branch names can be up to %lld characters."), Self.branchNameLimit))
        }
        guard name.unicodeScalars.allSatisfy(Self.branchNameCharacters.contains) else {
            return .rejected(AppText.localized("Branch names can use letters, numbers and - _ . / only."))
        }
        let git = Git(directory)
        guard await git.isValidBranchName(name) else {
            return .rejected(AppText.localized("That is not a valid branch name."))
        }
        let branches = await git.branches()
        // macOS folds case in ref files, so a name differing only in case collides too.
        guard !branches.contains(where: { $0.name != old && $0.name.lowercased() == name.lowercased() }) else {
            return .rejected(AppText.localized("A branch with that name already exists."))
        }
        guard let old else { return .accepted(name) }
        guard await !git.hasOperationInProgress() else {
            return .rejected(AppText.localized("Finish or abort the merge, rebase or cherry-pick in progress, then rename the branch."))
        }
        if let upstream = branches.first(where: { $0.name == old })?.upstream {
            return .pushed(name: name, upstream: upstream)
        }
        return .accepted(name)
    }

    /// Renames a worktree's branch to a name `checkBranchName` accepted.
    func renameWorktreeBranch(_ threadID: UUID, to name: String) async {
        guard let thread = thread(threadID), let path = thread.worktreePath, let old = thread.branch, name != old else { return }
        let git = Git(path)
        do {
            try await git.renameBranch(old, to: name)
            let ids = threads.filter { $0.projectID == thread.projectID && $0.branch == old }.map(\.id)
            updateThreads(ids) { _, thread in thread.branch = name }
        } catch {
            alert = AppAlert(title: "Could not rename branch", message: error.localizedDescription)
        }
    }

    enum FirstTurnWorkspaceOutcome {
        case ready(reserved: Bool)
        case deferred(String)
        case failed(String)
    }

    enum AutoWorktreeEligibility: Equatable {
        case nonGit
        case eligible
        case unavailable
    }

    nonisolated static func canonicalWorkspacePath(_ path: String) -> String {
        PathIdentity.resolved(path)
    }

    nonisolated static func workspacePathsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        let a = canonicalWorkspacePath(lhs)
        let b = canonicalWorkspacePath(rhs)
        return PathIdentity.isInside(a, b) || PathIdentity.isInside(b, a)
    }

    nonisolated static func autoWorktreeEligibility(in projectPath: String) async -> AutoWorktreeEligibility {
        let git = Git(projectPath)
        guard await git.isRepository() else { return .nonGit }
        let canonicalProject = canonicalWorkspacePath(projectPath)
        guard let root = try? await git.repositoryRoot(),
              canonicalWorkspacePath(root.path) == canonicalProject,
              await git.hasCommits(),
              !(await git.hasOperationInProgress()) else {
            return .unavailable
        }
        return .eligible
    }

    nonisolated static func canAutoCreateWorktree(in projectPath: String) async -> Bool {
        await autoWorktreeEligibility(in: projectPath) == .eligible
    }

    func isLocalCheckoutBusy(projectPath: String, excluding threadID: UUID) -> Bool {
        var resolvedCanonicalProject: String?
        var resolvedPaths: [String: String] = [:]
        func canonicalProject() -> String {
            if let resolvedCanonicalProject { return resolvedCanonicalProject }
            let resolved = Self.canonicalWorkspacePath(projectPath)
            resolvedCanonicalProject = resolved
            resolvedPaths[projectPath] = resolved
            resolvedPaths[resolved] = resolved
            return resolved
        }
        func overlapsCanonicalProject(_ path: String) -> Bool {
            let target = canonicalProject()
            let canonical: String
            if let cached = resolvedPaths[path] {
                canonical = cached
            } else {
                let resolved = Self.canonicalWorkspacePath(path)
                resolvedPaths[path] = resolved
                resolvedPaths[resolved] = resolved
                canonical = resolved
            }
            return PathIdentity.isInside(canonical, target) || PathIdentity.isInside(target, canonical)
        }
        for (id, reservedPath) in pendingLocalTurnStarts where id != threadID {
            if overlapsCanonicalProject(reservedPath) {
                return true
            }
        }
        for (otherID, runtime) in runtimes where otherID != threadID && runtime.isUsingWorkspace {
            guard let other = thread(otherID), !other.isArchived,
                  let directory = try? executionDirectory(for: other) else { continue }
            if overlapsCanonicalProject(directory) {
                return true
            }
        }
        return false
    }

    func releasePendingLocalTurnStart(_ threadID: UUID) {
        pendingLocalTurnStarts.removeValue(forKey: threadID)
    }

    /// The last "wait" `warmupWaitsForWorkspace` answered (`AppModel+WarmupDeferral.swift`).
    @ObservationIgnored var lastWarmupDeferral: WarmupDeferral?

    func shouldDeferWarmupForWorkspace(_ thread: ChatThread, turnsEmpty: Bool) -> Bool {
        if creatingWorktrees.contains(thread.id) || worktreeTasks[thread.id] != nil {
            return true
        }
        guard !thread.hasStartedTurn, turnsEmpty, thread.worktreePath == nil, thread.controlWorkspace == nil,
              !thread.isHydraHead, !thread.isHelper, settings.defaultWorkspaceMode == .auto,
              let project = project(thread.projectID) else {
            return false
        }
        return isLocalCheckoutBusy(projectPath: project.path, excluding: thread.id)
    }

    func prepareWorkspaceForFirstTurn(for threadID: UUID, runtime: ThreadRuntime) async -> FirstTurnWorkspaceOutcome {
        let deferredMessage = Chrome.localized("Created a new Git worktree and started its setup scripts in Terminal. Send again once setup finishes.")
        let unavailableMessage = Chrome.localized("Another chat is active in this repository, and a separate Git worktree isn't available right now. Wait for it to finish, then send again.")
        if let inFlight = worktreeTasks[threadID] {
            if runtime.hasWarmOrLiveSession { await runtime.stopSessionAndWait() }
            await inFlight.value
            guard let current = thread(threadID) else { return .ready(reserved: false) }
            if current.worktreePath != nil {
                if project(current.projectID)?.scripts.contains(where: \.runOnWorktreeCreate) == true {
                    return .deferred(deferredMessage)
                }
                return .ready(reserved: false)
            }
            if current.controlWorkspace == nil { return .ready(reserved: false) }
            if current.controlWorkspace?.phase == .failed {
                return .failed(Chrome.localized("Could not create a worktree"))
            }
        }
        if let current = thread(threadID), !current.hasStartedTurn, runtime.turns.isEmpty,
           current.worktreePath == nil,
           current.controlWorkspace?.mode == .worktree,
           current.controlWorkspace?.phase == .failed {
            return .failed(Chrome.localized("Could not create a worktree"))
        }
        guard let current = thread(threadID), !current.hasStartedTurn, runtime.turns.isEmpty,
              current.worktreePath == nil, current.controlWorkspace == nil,
              !current.isHydraHead, !current.isHelper,
              settings.defaultWorkspaceMode == .auto,
              let project = project(current.projectID) else {
            return .ready(reserved: false)
        }
        let canonicalProject = Self.canonicalWorkspacePath(project.path)
        if !isLocalCheckoutBusy(projectPath: project.path, excluding: threadID) {
            pendingLocalTurnStarts[threadID] = canonicalProject
            return .ready(reserved: true)
        }
        switch await Self.autoWorktreeEligibility(in: project.path) {
        case .nonGit:
            pendingLocalTurnStarts[threadID] = canonicalProject
            return .ready(reserved: true)
        case .unavailable:
            guard let refreshed = thread(threadID), !refreshed.hasStartedTurn,
                  refreshed.affiliation == current.affiliation, !refreshed.isArchived,
                  refreshed.worktreePath == nil else {
                return .ready(reserved: false)
            }
            if !isLocalCheckoutBusy(projectPath: project.path, excluding: threadID) {
                pendingLocalTurnStarts[threadID] = canonicalProject
                return .ready(reserved: true)
            }
            return .failed(unavailableMessage)
        case .eligible:
            break
        }
        guard let refreshed = thread(threadID), !refreshed.hasStartedTurn,
              refreshed.affiliation == current.affiliation, !refreshed.isArchived,
              refreshed.worktreePath == nil else {
            return .ready(reserved: false)
        }
        if !isLocalCheckoutBusy(projectPath: project.path, excluding: threadID) {
            pendingLocalTurnStarts[threadID] = canonicalProject
            return .ready(reserved: true)
        }
        if runtime.hasWarmOrLiveSession { await runtime.stopSessionAndWait() }
        await createWorktree(for: threadID, explicit: false, showsAlertOnError: false)
        if let after = thread(threadID), after.worktreePath != nil {
            if self.project(after.projectID)?.scripts.contains(where: \.runOnWorktreeCreate) == true {
                return .deferred(deferredMessage)
            }
            return .ready(reserved: false)
        }
        updateThread(threadID) { $0.controlWorkspace = nil }
        return .failed(Chrome.localized("Could not create a worktree"))
    }

    func createWorktree(for threadID: UUID, branch: String? = nil, explicit: Bool = true, showsAlertOnError: Bool = true) async {
        if let inFlight = worktreeTasks[threadID] {
            await inFlight.value
            return
        }
        guard let thread = thread(threadID), !thread.isArchived, thread.worktreePath == nil, let project = project(thread.projectID),
              creatingWorktrees.insert(threadID).inserted else { return }
        let task = Task { @MainActor in
            updateThread(threadID) { $0.controlWorkspace = ControlWorkspace(mode: .worktree, phase: .preparing, enforcesExecutionReadiness: false) }
            let git = Git(project.path)
            guard await git.isRepository(), await git.hasCommits() else {
                if explicit {
                    updateThread(threadID) { $0.controlWorkspace?.phase = .failed; $0.controlWorkspace?.failure = ControlFailure(code: .workspaceFailed) }
                    alert = AppAlert(title: "Worktree unavailable", message: "New worktrees need a git repository with at least one commit.")
                } else {
                    updateThread(threadID) { $0.controlWorkspace = nil }
                }
                return
            }
            guard !Task.isCancelled else { return }
            let suffix = String(threadID.uuidString.lowercased().prefix(8))
            let folder = project.name.replacingOccurrences(of: " ", with: "-").lowercased()
            let path = Storage.worktreesDirectory.appendingPathComponent("\(folder)-\(suffix)").path
            let branch = branch ?? "tivano/\(suffix)"
            let base = await git.status()?.branch
            guard !Task.isCancelled, let current = self.thread(threadID), !current.isArchived, current.affiliation == thread.affiliation else { return }
            // Anything already at the path belongs to an earlier attempt, not this one.
            let pathPreexisted = FileManager.default.fileExists(atPath: path)
            do {
                try await git.addWorktree(at: path, branch: branch, base: base)
                guard !Task.isCancelled, let current = self.thread(threadID), !current.isArchived, current.affiliation == thread.affiliation else {
                    await Self.abandonCreatedWorktree(git: git, path: path, branch: branch)
                    return
                }
                updateThread(threadID) {
                    $0.worktreePath = path
                    $0.branch = branch
                    let unobservedSetup = project.scripts.contains(where: \.runOnWorktreeCreate)
                    $0.controlWorkspace = ControlWorkspace(mode: .worktree, phase: unobservedSetup ? .failed : .ready,
                                                           failure: unobservedSetup ? ControlFailure(code: .unsupported, detail: "ui_setup_completion_unobserved") : nil,
                                                           enforcesExecutionReadiness: false)
                }
                for script in project.scripts where script.runOnWorktreeCreate {
                    terminals.run(script, threadID: threadID, directory: path)
                    runtime(for: threadID).isTerminalVisible = true
                }
            } catch {
                guard !Task.isCancelled else {
                    // Git may have finished before the cancellation was noticed; a copy and
                    // branch left behind would block the next attempt at the same path.
                    if !pathPreexisted { await Self.abandonCreatedWorktree(git: git, path: path, branch: branch) }
                    return
                }
                updateThread(threadID) { $0.controlWorkspace?.phase = .failed; $0.controlWorkspace?.failure = ControlFailure(code: .workspaceFailed) }
                if showsAlertOnError {
                    alert = AppAlert(title: "Could not create a worktree", message: error.localizedDescription)
                }
            }
        }
        worktreeTasks[threadID] = task
        defer {
            creatingWorktrees.remove(threadID)
            if worktreeTasks[threadID] == task { worktreeTasks.removeValue(forKey: threadID) }
        }
        await task.value
    }

    /// Removes a worktree this run created but never handed to its thread, with the branch
    /// `git worktree add -b` made for it. Runs in a task of its own so the creation's
    /// cancellation does not cancel the cleanup.
    private static func abandonCreatedWorktree(git: Git, path: String, branch: String) async {
        await Task {
            guard FileManager.default.fileExists(atPath: path) else { return }
            // Only a copy Git really registered there is removed, and only then its branch:
            // a branch that existed before would have made `worktree add -b` fail.
            guard (try? await git.removeWorktree(at: path, force: true)) != nil else { return }
            try? await git.deleteBranch(branch)
        }.value
    }

    // MARK: - Attention

    @ObservationIgnored private var deferredResults: [UUID: (status: TurnStatus, turnID: UUID)] = [:]

    func publishDeferredResult(_ id: UUID, status: TurnStatus? = nil) {
        guard let result = deferredResults[id] else { return }
        turnFinished(id, status: status ?? result.status, continues: false, turnID: result.turnID, userStopped: false)
    }

    func clearDeferredResult(_ id: UUID) { deferredResults[id] = nil }

    @ObservationIgnored var threadViewVisibility: [UUID: (threadID: UUID, visible: () -> Bool)] = [:]

    func isOnScreen(_ thread: ChatThread) -> Bool {
        isOnScreen(threadID: thread.id)
    }

    func isOnScreen(threadID: UUID) -> Bool {
        if isFloatingOrbPodVisible && floatingOrbThreadID == threadID {
            return true
        }
        return NSApp?.isActive == true && threadViewVisibility.values.contains {
            $0.threadID == threadID && $0.visible()
        }
    }

    func markRead(_ id: UUID, revision: UUID?) {
        guard let thread = thread(id), thread.hasUnread,
              thread.unreadRevision == revision else { return }
        updateThread(id) { $0.hasUnread = false }
        updateDockBadge()
    }

    func threadNeedsAttention(_ id: UUID) {
        setThreadAttention(id, needs: existingRuntime(for: id)?.needsUserAttention == true)
        guard !CaptureRun.isEnabled, let thread = thread(id) else { return }
        // Visible requests need no banner; opening them does not resolve the request.
        if isOnScreen(threadID: id) {
            return
        }
        notify(threadID: id, title: thread.displayTitle, body: Chrome.localized("Waiting for your decision."))
        NSApp?.requestUserAttention(.informationalRequest)
    }

    /// A turn ended. `continues` means a queued message picks up right away, so the agent is
    /// still at work and neither the chime nor a notification claims otherwise.
    func turnFinished(_ id: UUID, status: TurnStatus, continues: Bool, turnID: UUID, userStopped: Bool) {
        defer {
            if let parentID = thread(id)?.parentThreadID { publishDeferredResult(parentID) }
        }
        guard thread(id)?.lastAttentionTurnID != turnID else { return }
        let isVisible = isOnScreen(threadID: id)
        let isHead = thread(id)?.isHydraHead == true
        autoContinue.turnFinished(id, turnID: turnID, status: status, continues: continues, userStopped: userStopped)
        let runtime = existingRuntime(for: id)
        if let runtime, !runtime.isLoadingHistory, thread(id)?.isHelper != true {
            noteThreadCueSnapshot(
                id,
                cue: runtime.validThreadCue,
                finishedTurnCount: runtime.finishedTurnCountForCue,
                lastTurnStatus: status != .completed ? status : (runtime.turns.last?.status ?? status)
            )
        }
        let stillWorking = continues || runtime?.isWaitingForLimit == true || runtime?.isRunning == true
            || runtime?.hasWorkingHelpers == true
            || !(runtime?.backgroundTasks.isEmpty ?? true)
        if !isHead && !userStopped && !continues && stillWorking {
            deferredResults[id] = (status, turnID)
        } else if !stillWorking || continues || userStopped {
            deferredResults[id] = nil
        }
        updateThread(id) {
            // A queued successor may already have started: do not replace its running status.
            if runtime?.isRunning != true { $0.lastStatus = status }
            $0.updatedAt = .now
            $0.pendingResultTurnID = stillWorking && !userStopped ? turnID : nil
            if !stillWorking { $0.lastAttentionTurnID = turnID }
            $0.unreadRevision = UUID()
            $0.hasUnread = !isHead && $0.workspaceRef == nil && !stillWorking && !userStopped && status != .running
            $0.unreadStatus = $0.hasUnread ? status : nil
        }
        updateDockBadge()
        if sessionsToRelease.remove(id) != nil { runtime?.stopSession() }
        if let member = thread(id), member.workspaceRef != nil {
            if continues { workspaces.turnPassed(member, turnID: turnID) } else {
                workspaces.turnFinished(member, status: status, turnID: turnID, userStopped: userStopped)
            }
            return
        }
        if isHead, let head = thread(id) {
            if !continues { hydraHeadTurnFinished(head, status: status) }
            return
        }
        guard !stillWorking, !userStopped else { return }
        if status == .completed && openHydraJob(of: id) == nil {
            existingRuntime(for: id)?.scheduleThreadCueIfDue(immediately: !isVisible)
        }
        let chimed = settings.chimeWhenFinished && status != .interrupted
        if chimed { FinishChime.play() }
        guard !isVisible, let thread = thread(id) else { return }
        let body = switch status {
        case .completed: Chrome.localized("Finished.")
        case .interrupted: Chrome.localized("Stopped.")
        case .failed: Chrome.localized("Stopped with an error.")
        case .running: ""
        }
        notify(threadID: id, title: thread.displayTitle, body: body, sound: chimed ? nil : .default)
    }

    func requestNotificationPermission() {
        guard !didRequestNotifications, !CaptureRun.isEnabled else { return }
        didRequestNotifications = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    func notify(threadID: UUID, title: String, body: String, sound: UNNotificationSound? = .default) {
        guard !CaptureRun.isEnabled else { return }
        if isOnScreen(threadID: threadID) { return }
        requestNotificationPermission()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = sound
        content.userInfo = ["threadID": threadID.uuidString]
        let request = UNNotificationRequest(identifier: threadID.uuidString, content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }

    @ObservationIgnored private var lastDockBadgeUnread: Int?
    @ObservationIgnored private var dockBadgeUpdateScheduled = false

    func updateDockBadge() {
        guard NSApp?.dockTile != nil else { return }
        guard !dockBadgeUpdateScheduled else { return }
        let unread = dockBadgeUnreadCount
        guard unread != lastDockBadgeUnread else { return }
        dockBadgeUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dockBadgeUpdateScheduled = false
            guard let dockTile = NSApp?.dockTile else { return }
            let latest = self.dockBadgeUnreadCount
            guard latest != self.lastDockBadgeUnread else { return }
            self.lastDockBadgeUnread = latest
            dockTile.badgeLabel = latest > 0 ? String(latest) : nil
        }
    }

    // MARK: - Text generation

    func fastTextModel(for provider: ProviderKind) -> ModelOption? {
        let keyword: String
        switch provider {
        case .claude: keyword = "haiku"
        case .codex: keyword = "terra"
        default: return nil
        }
        let matches = providers.models(for: provider).filter {
            $0.id.lowercased().contains(keyword) || $0.name.lowercased().contains(keyword)
        }
        if provider == .claude {
            return matches.first(where: { $0.isDefault }) ?? matches.first
        }
        return matches.first
    }

    /// Resolves a Grok catalog model and reasoning effort to the CLI wire arguments.
    /// Variant-backed families encode effort in the variant id, so `--effort` is never
    /// sent alongside a variant id.
    func grokWireSelection(model: String, effort: String?) -> (model: String, effort: String?) {
        let requestedEffort = effort?.nilIfEmpty
        let catalog = providers.models(for: .grok)
        if let row = catalog.first(where: { $0.id == model }) {
            if !row.variants.isEmpty {
                return (row.providerID(effort: requestedEffort, fastMode: false), nil)
            }
            let resolvedEffort = requestedEffort.flatMap { row.efforts.contains($0) ? $0 : nil }
            return (model, resolvedEffort)
        }
        if let family = catalog.first(where: { $0.variant(model) != nil }),
           let variant = family.variant(model) {
            let wireModel = requestedEffort == nil
                ? model
                : family.providerID(effort: requestedEffort ?? variant.effort, fastMode: false)
            return (wireModel, nil)
        }
        return (model, nil)
    }

    func textEngine(preferring provider: ProviderKind?, allowsDefaultModel: Bool = true) -> TextGeneration.Engine? {
        func claude(model: String? = nil, effort: String? = nil) -> TextGeneration.Engine? {
            guard providers.status(.claude).auth != .signedOut, let executable = providers.executable(for: .claude) else { return nil }
            return .claude(executable: executable, environment: providers.environment(for: .claude), model: model, effort: effort)
        }
        func codex(model: String? = nil, effort: String? = nil) -> TextGeneration.Engine? {
            guard providers.status(.codex).auth != .signedOut,
                  let executable = providers.executable(for: .codex),
                  let model = model ?? providers.defaultModel(for: .codex)?.id else { return nil }
            return .codex(executable: executable, environment: providers.environment(for: .codex), model: model, effort: effort)
        }
        func grok(model: String?, effort: String? = nil) -> TextGeneration.Engine? {
            guard providers.status(.grok).auth != .signedOut,
                  let executable = providers.executable(for: .grok) else { return nil }
            // No model leaves the choice to the CLI's own default (no catalog yet, or none picked).
            let wire = model.map { grokWireSelection(model: $0, effort: effort) } ?? (model: nil, effort: effort)
            return .grok(executable: executable, environment: providers.environment(for: .grok), model: wire.model, effort: wire.effort)
        }
        func pi(model: String? = nil, effort: String? = nil) -> TextGeneration.Engine? {
            guard providers.status(.pi).auth != .signedOut,
                  let executable = providers.executable(for: .pi) else { return nil }
            return .pi(executable: executable, environment: providers.environment(for: .pi), model: model, effort: effort)
        }
        // Codex's default effort for a model that has no "low", so a model without it never fails.
        func lowEffort(_ model: ModelOption) -> String? {
            model.efforts.contains("low") ? "low" : model.defaultEffort
        }
        func chosenEffort(_ model: ModelOption?) -> String? {
            settings.textGenerationEffort.flatMap { model?.efforts.contains($0) == true ? $0 : nil }
        }
        func fastClaude(effort: String? = nil) -> TextGeneration.Engine? {
            claude(model: fastTextModel(for: .claude)?.id ?? "haiku", effort: effort)
        }
        func terraCodex(effort: String? = nil) -> TextGeneration.Engine? {
            guard let model = fastTextModel(for: .codex) else { return nil }
            return codex(model: model.id, effort: effort ?? lowEffort(model))
        }
        func defaultCodex() -> TextGeneration.Engine? {
            guard let model = providers.defaultModel(for: .codex) else { return nil }
            return codex(model: model.id, effort: lowEffort(model))
        }
        func selectedModel(for provider: ProviderKind) -> TextGeneration.Engine? {
            guard let model = providers.model(settings.textGenerationModelID, for: provider) else {
                let fast = fastTextModel(for: provider)
                return provider == .claude
                    ? fastClaude(effort: chosenEffort(fast))
                    : (terraCodex(effort: chosenEffort(fast)) ?? defaultCodex())
            }
            let effort = chosenEffort(model)
            return provider == .claude ? claude(model: model.id, effort: effort) : codex(model: model.id, effort: effort ?? lowEffort(model))
        }
        switch settings.textGeneration {
        case .off: return nil
        case .claude: return selectedModel(for: .claude)
        case .codex: return selectedModel(for: .codex)
        case .grok:
            // An unset model runs the CLI's default, never the model last used in a chat.
            let model = providers.model(settings.textGenerationModelID, for: .grok)
            return grok(model: model?.id, effort: chosenEffort(model))
        case .pi:
            let model = providers.model(settings.textGenerationModelID, for: .pi)
            return pi(model: model?.id, effort: chosenEffort(model))
        // Claude chats use Haiku, every other chat Terra. Without Terra, Haiku comes before
        // the Codex default, which may be a costly model. A caller that runs on every reply
        // passes `allowsDefaultModel: false` so it never reaches that costly default.
        case .automatic:
            let fallback = allowsDefaultModel ? defaultCodex() : nil
            return provider == .claude
                ? (fastClaude() ?? terraCodex() ?? fallback)
                : (terraCodex() ?? fastClaude() ?? fallback)
        }
    }

    // MARK: - Parameterized external creation (no selection, draft or pair inheritance)

    func controlWorkspace(for thread: ChatThread) -> ControlWorkspace {
        if creatingWorktrees.contains(thread.id) {
            var workspace = thread.controlWorkspace ?? ControlWorkspace(mode: .worktree, phase: .preparing, enforcesExecutionReadiness: false)
            workspace.phase = .preparing
            return workspace
        }
        if let workspace = thread.controlWorkspace { return workspace }
        if thread.worktreePath != nil, project(thread.projectID)?.scripts.contains(where: \.runOnWorktreeCreate) == true {
            return ControlWorkspace(mode: .worktree, phase: .failed,
                                    failure: ControlFailure(code: .unsupported, detail: "ui_setup_completion_unobserved"), enforcesExecutionReadiness: false)
        }
        return ControlWorkspace(mode: thread.worktreePath == nil ? .local : .worktree, phase: .ready)
    }

    func requireExternalPersistence() throws {
        guard isLibraryLoaded, persistenceEnabled, !libraryWritesBlocked, !CaptureRun.isEnabled else {
            throw ControlFailure(code: .persistence)
        }
        guard !localControl.isShuttingDown else { throw ControlFailure(code: .shutdown) }
    }

    func commitExternalLibrary() throws {
        try requireExternalPersistence()
        guard commitLibrary(currentLibrary()) else { throw ControlFailure(code: .persistence) }
    }

    func createExternalThread(_ request: ControlCreate, provider: ProviderKind, runtimeMode: RuntimeMode = .supervised) throws -> ChatThread {
        try requireExternalPersistence()
        if let projectID = request.projectID, project(projectID) == nil { throw ControlFailure(code: .missingProject) }
        guard request.workspace != .worktree || request.projectID != nil else { throw ControlFailure(code: .unsupported) }
        // Never grant permissions implicitly to a provider that cannot ask first. Full access
        // comes only from the owner's explicit Remote MCP setting.
        guard provider.supports(runtimeMode) else { throw ControlFailure(code: .unsupported) }
        if let project = project(request.projectID) { try Self.requireControlDirectory(project.path) }
        var thread = ChatThread(projectID: request.projectID, provider: provider, model: request.model,
                                effort: nil, runtimeMode: runtimeMode)
        thread.hydraEnabled = false
        thread.hydraPairID = nil
        thread.temporaryHydraPair = nil
        if request.hydra == true {
            thread.hydraEnabled = true
            let pair = settings.hydraPair(for: provider, model: thread.model)
            thread.hydraPairID = pair?.id
            if request.model == nil, let pair {
                if let lead = pair.orchestratorModel, providers.model(lead, for: provider) != nil {
                    thread.model = lead
                    thread.effort = pair.orchestratorEffort ?? thread.effort
                } else if let effort = pair.orchestratorEffort {
                    thread.effort = effort
                }
            }
        }
        seedSameModelEffort(&thread)
        thread.controlWorkspace = ControlWorkspace(mode: request.workspace, phase: request.workspace == .worktree ? .preparing : .ready)
        var library = currentLibrary()
        library.threads.append(thread)
        guard commitLibrary(library) else { throw ControlFailure(code: .persistence) }
        threads.append(thread)
        return thread
    }

    static func requireControlDirectory(_ path: String) throws {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
              FileManager.default.isReadableFile(atPath: path), FileManager.default.isWritableFile(atPath: path) else {
            throw ControlFailure(code: .directoryUnavailable)
        }
    }

    /// Unlike the UI terminal path, setup is complete only after every configured script
    /// exits successfully. Failed worktrees are retained, explicitly unusable, for review.
    func prepareExternalWorktree(_ id: UUID) async throws {
        guard let original = thread(id), original.controlWorkspace?.phase == .preparing,
              let project = project(original.projectID), creatingWorktrees.insert(id).inserted else {
            throw ControlFailure(code: .workspaceFailed)
        }
        defer { creatingWorktrees.remove(id) }
        do {
            let git = Git(project.path)
            guard await git.isRepository(), await git.hasCommits() else { throw ControlFailure(code: .workspaceFailed, detail: "repository_requires_commit") }
            try requireExternalWorkspaceOwner(id, original: original, projectPath: project.path)
            let suffix = id.uuidString.lowercased()
            let path = Storage.worktreesDirectory.appendingPathComponent("control-\(suffix)").path
            let branch = "tivano/control-\(suffix)"
            // Git resolves HEAD at creation; never silently substitute another checkout.
            try await git.addWorktree(at: path, branch: branch, base: "HEAD")
            do {
                try requireExternalWorkspaceOwner(id, original: original, projectPath: project.path)
            } catch {
                // Archived or moved while Git ran: the copy was never recorded, so remove it
                // and its branch rather than leave them orphaned.
                await Self.abandonCreatedWorktree(git: git, path: path, branch: branch)
                throw error
            }
            updateThread(id) { $0.worktreePath = path; $0.branch = branch }
            try commitExternalLibrary()
            let scripts = project.scripts.filter(\.runOnWorktreeCreate)
            guard scripts.count <= 16 else { throw ControlFailure(code: .bounds) }
            for script in scripts {
                try requireExternalWorkspaceOwner(id, original: original, projectPath: project.path)
                let result = try await Shell.run(URL(fileURLWithPath: "/bin/zsh"), ["-lc", script.command],
                                                in: URL(fileURLWithPath: path), timeout: 120, outputLimit: 8_192)
                guard result.succeeded else { throw ControlFailure(code: .workspaceFailed, detail: "setup_exit_\(result.status)") }
            }
            try requireExternalWorkspaceOwner(id, original: original, projectPath: project.path)
            try Self.requireControlDirectory(path)
            updateThread(id) { $0.controlWorkspace?.phase = .ready }
            try commitExternalLibrary()
        } catch {
            let failure = error as? ControlFailure ?? ControlFailure(code: .workspaceFailed)
            updateThread(id) { $0.controlWorkspace?.phase = .failed; $0.controlWorkspace?.failure = failure }
            // If even the failed state cannot persist, report persistence, never ready.
            try commitExternalLibrary()
            throw failure
        }
    }

    private func requireExternalWorkspaceOwner(_ id: UUID, original: ChatThread, projectPath: String) throws {
        try requireExternalPersistence()
        guard let current = thread(id), current.affiliation == original.affiliation, !current.isArchived,
              current.controlWorkspace?.phase == .preparing, project(current.projectID)?.path == projectPath else {
            throw ControlFailure(code: .workspaceFailed)
        }
    }

    // MARK: - Persistence

    /// The library holds every thread and every head's report, runs to megabytes, and
    /// nearly every thread update lands here. A save waits 400 ms, never goes out within
    /// four seconds of the last one, and takes along every change made while it waits: a
    /// busy team rewrote the file on every status change, over two gigabytes in an hour
    /// and a quarter (September 22). Restarting the wait on each change also meant a steady
    /// stream of changes never saved at all.
    func scheduleSave() {
        guard persistenceEnabled, isLibraryLoaded, !libraryWritesBlocked, saveTask == nil else { return }
        let sinceLast = lastLibrarySave.map { ContinuousClock.now - $0 } ?? .seconds(60)
        let wait = max(.milliseconds(400), .seconds(4) - sinceLast)
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            self.saveLibrary()
        }
    }

    private func currentLibrary() -> Library {
        var library = Library()
        library.projects = projects
        library.threads = threads
        return library
    }

    private func showLibrarySaveFailure() {
        guard !librarySaveFailureShown else { return }
        librarySaveFailureShown = true
        alert = AppAlert(title: "Could not save the library", message: "Tivano couldn't save your changes to disk. Your chats are kept in memory and saving will be retried. Free up disk space or check folder permissions before quitting.")
    }

    private func saveLibrary() {
        guard isLibraryLoaded, persistenceEnabled, !libraryWritesBlocked else { return }
        lastLibrarySave = .now
        LibraryPartitionStore.shared.encodeAndWrite(currentLibrary(), root: Storage.root) { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self, self.persistenceEnabled else { return }
                if success { self.librarySaveFailureShown = false }
                else {
                    self.showLibrarySaveFailure()
                    self.scheduleSave()
                }
            }
        }
    }

    /// Destructive actions cannot run until the index that forgets their files is durable.
    /// `duringShutdown` lets the quit flush write after `persistenceEnabled` was switched
    /// off: quit flushes twice — once before sessions stop, once after the MCP shutdown —
    /// and the second pass still persists what that window changed.
    private func commitLibrary(_ library: Library, duringShutdown: Bool = false, silently: Bool = false) -> Bool {
        guard isLibraryLoaded, duringShutdown || persistenceEnabled, !libraryWritesBlocked else { return false }
        saveTask?.cancel()
        saveTask = nil
        guard LibraryPartitionStore.shared.writeSynchronously(library, root: Storage.root) else {
            if !silently { showLibrarySaveFailure() }
            scheduleSave()
            return false
        }
        lastLibrarySave = .now
        librarySaveFailureShown = false
        return true
    }

    private func commitLibraryAsync(_ library: Library) async -> Bool {
        guard isLibraryLoaded, persistenceEnabled, !libraryWritesBlocked else { return false }
        saveTask?.cancel()
        saveTask = nil
        do {
            try await LibraryPartitionStore.shared.writeOrThrow(library, root: Storage.root)
        } catch {
            showLibrarySaveFailure()
            scheduleSave()
            return false
        }
        lastLibrarySave = .now
        librarySaveFailureShown = false
        return true
    }

    /// Flush recovery metadata before an opt-in provider archive. A capture or a disk
    /// write failure cannot authorize a provider-side change.
    func saveProviderHistoryIntent() async throws {
        guard isLibraryLoaded, persistenceEnabled, !libraryWritesBlocked, !CaptureRun.isEnabled else {
            throw ProviderError.failed(Chrome.localized("Provider history changes require a persistent library."))
        }
        var library = Library()
        library.projects = projects
        library.threads = threads
        try await LibraryPartitionStore.shared.writeOrThrow(library, root: Storage.root)
        lastLibrarySave = .now
    }

    /// The updater also uses this barrier before starting its external installer.
    func flushForQuit(silently: Bool = false) -> Bool {
        // No externally-admitted operation may write beyond the updater's flush barrier.
        // Refuse rather than silently cancel accepted turns or half-created worktrees.
        localControl.suspendForShutdown()
        remoteMCP.refresh()
        var flushed = false
        defer {
            if !flushed {
                localControl.restoreAfterFailedShutdown()
                remoteMCP.refresh()
            }
        }
        guard !localControl.hasPendingMutations else {
            if !silently { alert = AppAlert(title: "Local control is busy", message: "Wait for accepted local-control operations to end before quitting or updating.") }
            return false
        }
        guard isLibraryLoaded else { return false }
        for runtime in runtimes.values {
            if let snapshot = runtime.unsavedSnapshot(), !DiskWriter.shared.writeThreadSynchronously(snapshot) {
                if !silently { showLibrarySaveFailure() }
                runtime.saveNow()
                return false
            }
        }
        if libraryWritesBlocked {
            if !projects.isEmpty || !threads.isEmpty {
                guard let libraryRecoveryURL,
                      DiskWriter.shared.writeSynchronously(currentLibrary(), to: libraryRecoveryURL) else {
                    if !silently { showLibrarySaveFailure() }
                    return false
                }
            }
        } else if !commitLibrary(currentLibrary(), duringShutdown: true, silently: silently) {
            return false
        }
        DiskWriter.shared.waitForQueuedWrites()
        providers.flushCatalogPersistence()
        flushed = true
        return true
    }

    /// Writes everything before stopping sessions, so a failed quit can still retry.
    @discardableResult
    func saveBeforeQuit(silently: Bool = false) -> Bool {
        guard flushForQuit(silently: silently) else { return false }
        voice.shutdown()
        persistenceEnabled = false
        saveTask?.cancel()
        saveTask = nil
        for runtime in runtimes.values {
            runtime.cancelPersistence()
            runtime.stopSession()
        }
        terminals.terminateAll()
        return true
    }

}

/// Reads project scripts from `tivano.json` at the project root.
enum ProjectFile {
    static func scripts(at url: URL) -> [ProjectScript] {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("tivano.json")),
              let json = JSONValue.parse(data) else { return [] }
        return (json["scripts"]?.array ?? []).compactMap { script in
            guard let name = script["name"]?.string, let command = script["command"]?.string else { return nil }
            return ProjectScript(
                name: name,
                command: command,
                symbol: symbol(for: script["icon"]?.string),
                runOnWorktreeCreate: script["runOnWorktreeCreate"]?.bool ?? false
            )
        }
    }

    static func symbol(for icon: String?) -> String {
        switch icon {
        case "test": "checkmark.seal"
        case "lint": "wand.and.stars"
        case "configure": "gearshape"
        case "build": "hammer"
        case "debug": "ant"
        default: "play"
        }
    }
}
