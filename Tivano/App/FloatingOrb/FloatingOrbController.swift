import AppKit
import Observation
import SwiftUI

enum FloatingOrbFallbackNotice: Equatable, Sendable {
    case archived
    case deleted

    var message: String {
        switch self {
        case .archived:
            Chrome.localized("Original chat was archived.")
        case .deleted:
            Chrome.localized("Original chat was deleted.")
        }
    }
}

struct FloatingOrbRescuedDraft: Equatable, Sendable {
    let text: String
    let attachments: [Attachment]
    let command: DraftCommand?
}

struct FloatingOrbQuickSwitchItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let status: FloatingOrbVisualState
    let statusLabel: String
    let isCurrent: Bool
}

#if DEBUG
struct FloatingOrbStressReport: Codable, Sendable {
    let passed: Bool
    let visibilityTransitions: Int
    let podMountUnmountCycles: Int
    let threadSwitchCycles: Int
    let podUsesGuardedPanel: Bool
    let contentClearedAfterHide: Bool
    let windowProbeVerified: Bool
    let draftCollisionRescued: Bool
    let cleanDeactivateVerified: Bool
    let notes: [String]
}
#endif

/// Coordinates the floating conversation orb, hover peek card, and expanded chat pod.
///
/// Uses zero-polling AppKit/Workspace/Observation notifications with 150ms Cmd-Tab debounce
/// and a cancellable 200ms Stage Manager / Space settle recheck. When disabled, all panels,
/// hosting views, and observers are torn down completely for 0% idle overhead.
@MainActor
@Observable
final class FloatingOrbController {
    static let shared = FloatingOrbController()

    private(set) var visualState: FloatingOrbVisualState = .idle
    private(set) var dockedEdge: FloatingOrbDockedEdge = .none
    private(set) var isOrbHovered = false
    private(set) var isOrbPressed = false
    private(set) var isOrbDragging = false
    private(set) var isOrbVisible = false
    private(set) var isOrbOccluded = false
    private(set) var isDisplayOrSessionAsleep = false
    private(set) var isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
    private(set) var isThermalThrottled = FloatingOrbController.isThermalStateThrottled(ProcessInfo.processInfo.thermalState)
    private(set) var isPodVisible = false
    private(set) var isPeekVisible = false
    private(set) var activeThreadID: UUID?
    private(set) var fallbackNotice: FloatingOrbFallbackNotice?
    private(set) var pendingRescuedDrafts: [FloatingOrbRescuedDraft] = []
    var pendingRescuedDraft: FloatingOrbRescuedDraft? { pendingRescuedDrafts.last }
    private(set) var peekItems: [FloatingOrbPeekItem] = []
    private(set) var quickSwitchItems: [FloatingOrbPeekItem] = []
    private(set) var switchableThreads: [FloatingOrbQuickSwitchItem] = []
    private(set) var badgeOnLeading = false
    private(set) var shouldFocusComposerOnOpen = false

    var emptyDraftText = ""
    var emptyDraftAttachments: [Attachment] = []
    var emptyDraftCommand: DraftCommand? = nil

    var hasUnsentEmptyDraft: Bool {
        !emptyDraftAttachments.isEmpty
            || emptyDraftCommand != nil
            || emptyDraftText.contains { !$0.isWhitespace }
    }

    @ObservationIgnored private(set) weak var model: AppModel?
    @ObservationIgnored let podColumnVisibility = ChatColumnVisibility(isShown: false, isFloatingPanel: true)
    @ObservationIgnored let podVeilScope = VeilRenderScope()
    @ObservationIgnored let podLiveResize = WindowLiveResize()
    @ObservationIgnored private(set) var podPopoverHost: PopoverHostEnvironment?

    @ObservationIgnored private var orbPanel: FloatingOrbNSPanel?
    @ObservationIgnored private var orbHostView: FloatingOrbInteractiveHostView?
    @ObservationIgnored private var podPanel: FloatingOrbPodPanel?
    @ObservationIgnored private weak var podHostingView: FloatingOrbPodHostingView?
    @ObservationIgnored private var peekPanel: FloatingOrbPeekPanel?

    @ObservationIgnored private var isFeatureActive = false
    @ObservationIgnored private var isPreviewForced = false
    @ObservationIgnored private var isPeekHovered = false
    @ObservationIgnored private var isScreensAsleep = false
    @ObservationIgnored private var isSessionResigned = false
    @ObservationIgnored private var podFilePickerCount = 0
    @ObservationIgnored private var dragCachedScreenInfos: [FloatingOrbScreenInfo]?
    @ObservationIgnored private var orbOrigin: CGPoint = .zero
    @ObservationIgnored private var currentScreenUUID: String = ""
    @ObservationIgnored private weak var observedMainWindow: NSWindow?
    @ObservationIgnored private var cachedBoundRuntime: ThreadRuntime?
    @ObservationIgnored private var capturedDeletedDraft: (threadID: UUID, draft: FloatingOrbRescuedDraft)?
    @ObservationIgnored private var lastObservedMainSelectedThreadID: UUID?
    @ObservationIgnored private var deferredMainSelectedThreadID: UUID?
    @ObservationIgnored private var pendingMainSelectionAfterIneligible: UUID?
    @ObservationIgnored private var needsThreadStateRefresh = false

    @ObservationIgnored private var appObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var workspaceObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var mainWindowObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var orbOcclusionObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var podResignObserver: (any NSObjectProtocol)?

    @ObservationIgnored private var visibilityDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var settleRecheckTask: Task<Void, Never>?
    @ObservationIgnored private var peekShowTask: Task<Void, Never>?
    @ObservationIgnored private var peekHideTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSendTask: Task<Void, Never>?
    @ObservationIgnored private var modelObservationGeneration: UInt64 = 0

    private static let visibilityDebounceDuration: Duration = .milliseconds(150)
    private static let settleRecheckDuration: Duration = .milliseconds(200)
    private static let peekHoverDelay: Duration = .milliseconds(250)
    private static let peekHideGrace: Duration = .milliseconds(140)
    private static let dockedTuckDistance: CGFloat = 20

    private init() {}

    private nonisolated static func isThermalStateThrottled(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .serious || state == .critical
    }

    var isOrbAnimationPaused: Bool {
        !isOrbVisible
            || isOrbOccluded
            || isDisplayOrSessionAsleep
            || isPodVisible
            || isLowPowerModeEnabled
            || isThermalThrottled
    }

    var orbVisualOffsetX: CGFloat {
        guard !isOrbHovered, !isOrbDragging, !isPodVisible, !isPeekVisible else { return 0 }
        switch dockedEdge {
        case .none:
            return 0
        case .left:
            return -Self.dockedTuckDistance
        case .right:
            return Self.dockedTuckDistance
        }
    }

    // MARK: - Lifecycle

    func bind(model: AppModel) {
        if self.model !== model {
            teardown()
            self.model = model
            let liveResize = podLiveResize
            let visibility = podColumnVisibility
            let veilScope = podVeilScope
            podPopoverHost = PopoverHostEnvironment { [weak model] view in
                guard let model else { return view }
                return AnyView(
                    view
                        .modifier(HostedEnvironment(model: model, liveResize: liveResize))
                        .environment(\.chatColumnVisibility, visibility)
                        .environment(\.veilRenderScope, veilScope)
                )
            }
        }
        model.settings.onFloatingChatOrbChanged = { [weak self] in
            self?.handleEnabledChanged()
        }
        handleEnabledChanged()
    }

    func teardown() {
        isPreviewForced = false
        model?.settings.onFloatingChatOrbChanged = nil
        deactivateFeature()
        model = nil
        podPopoverHost = nil
    }

    private func handleEnabledChanged() {
        guard let model else { return }
        if model.settings.floatingChatOrbEnabled || isPreviewForced {
            activateFeature(model: model)
        } else {
            deactivateFeature()
        }
    }

    private func activateFeature(model: AppModel) {
        let becameActive = !isFeatureActive
        if becameActive {
            isFeatureActive = true
            lastObservedMainSelectedThreadID = model.selectedThreadID
            deferredMainSelectedThreadID = nil
            pendingMainSelectionAfterIneligible = nil
            installSystemObservers()
            attachMainWindowObserversIfNeeded()
            startModelObservation(model: model)
        }
        if becameActive || needsThreadStateRefresh {
            refreshThreadState(autoSelectOnOpen: false)
        }
        if !isPreviewForced {
            evaluateVisibilityNow()
        }
    }

    private func deactivateFeature() {
        let wasActive = isFeatureActive
        isFeatureActive = false
        modelObservationGeneration &+= 1

        if let podPanel {
            FloatingOrbPodPanel.closeVisiblePopovers(under: podPanel)
            podPanel.makeFirstResponder(nil)
        }
        if let peekPanel {
            FloatingOrbPodPanel.closeVisiblePopovers(under: peekPanel)
            peekPanel.makeFirstResponder(nil)
        }
        if let orbPanel {
            FloatingOrbPodPanel.closeVisiblePopovers(under: orbPanel)
            orbPanel.makeFirstResponder(nil)
        }

        cancelAllTasks()
        removeAllObservers()
        observedMainWindow = nil
        isPeekHovered = false
        isScreensAsleep = false
        isSessionResigned = false
        podFilePickerCount = 0
        dragCachedScreenInfos = nil
        cachedBoundRuntime = nil
        capturedDeletedDraft = nil
        lastObservedMainSelectedThreadID = nil
        deferredMainSelectedThreadID = nil
        pendingMainSelectionAfterIneligible = nil
        needsThreadStateRefresh = false

        if isOrbHovered { isOrbHovered = false }
        if isOrbPressed { isOrbPressed = false }
        if isOrbDragging { isOrbDragging = false }
        if isOrbOccluded { isOrbOccluded = false }
        if isDisplayOrSessionAsleep { isDisplayOrSessionAsleep = false }
        if fallbackNotice != nil { fallbackNotice = nil }
        if !pendingRescuedDrafts.isEmpty { pendingRescuedDrafts.removeAll() }
        if !emptyDraftText.isEmpty { emptyDraftText = "" }
        if !emptyDraftAttachments.isEmpty { emptyDraftAttachments = [] }
        if emptyDraftCommand != nil { emptyDraftCommand = nil }
        if activeThreadID != nil { activeThreadID = nil }
        if !peekItems.isEmpty { peekItems = [] }
        if !quickSwitchItems.isEmpty { quickSwitchItems = [] }
        if !switchableThreads.isEmpty { switchableThreads = [] }
        if visualState != .idle { visualState = .idle }

        if podColumnVisibility.isShown {
            podColumnVisibility.isShown = false
        }
        if wasActive || isPodVisible {
            podVeilScope.setVisible(false)
        }
        if isPodVisible { isPodVisible = false }
        if shouldFocusComposerOnOpen { shouldFocusComposerOnOpen = false }
        if isPeekVisible { isPeekVisible = false }
        if isOrbVisible { isOrbVisible = false }
        if let model {
            if model.isFloatingOrbPodVisible {
                model.isFloatingOrbPodVisible = false
            }
            if model.floatingOrbThreadID != nil {
                model.floatingOrbThreadID = nil
            }
        }

        let oldPeek = peekPanel
        let oldPod = podPanel
        let oldOrb = orbPanel
        peekPanel = nil
        podPanel = nil
        podHostingView = nil
        orbPanel = nil
        orbHostView = nil

        oldPeek?.orderOut(nil)
        oldPod?.orderOut(nil)
        oldOrb?.orderOut(nil)

        if oldPeek != nil || oldPod != nil || oldOrb != nil {
            DispatchQueue.main.async {
                oldPeek?.contentView = nil
                oldPod?.contentView = nil
                oldOrb?.contentView = nil
            }
        }
    }

    // MARK: - Observers (Zero Polling)

    private func installSystemObservers() {
        removeAllObservers()
        syncPowerAndThermalState()
        let center = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        appObservers = [
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: false)
                }
            },
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityEvaluation(
                        debounced: true,
                        scheduleSettleRecheck: FloatingOrbWindowProbe.isStageManagerEnabled
                    )
                }
            },
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: false)
                }
            },
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: false)
                }
            },
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScreenParametersChanged()
                }
            },
            center.addObserver(
                forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncPowerAndThermalState()
                }
            },
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncPowerAndThermalState()
                }
            },
        ]

        workspaceObservers = [
            workspaceCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleVisibilityEvaluation(
                        debounced: true,
                        scheduleSettleRecheck: FloatingOrbWindowProbe.isStageManagerEnabled
                    )
                }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleActiveSpaceDidChange()
                }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isScreensAsleep = true
                    self.updateDisplayOrSessionAsleep()
                }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isScreensAsleep = false
                    self.updateDisplayOrSessionAsleep()
                }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSessionResigned = true
                    self.updateDisplayOrSessionAsleep()
                }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isSessionResigned = false
                    self.updateDisplayOrSessionAsleep()
                }
            },
        ]
    }

    private func attachMainWindowObserversIfNeeded() {
        let currentMain = WindowManager.shared.mainWindowRef
        guard currentMain !== observedMainWindow else { return }
        let center = NotificationCenter.default
        for observer in mainWindowObservers {
            center.removeObserver(observer)
        }
        mainWindowObservers.removeAll()
        observedMainWindow = currentMain

        guard let mainWindow = currentMain else { return }
        let names: [NSNotification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ]
        mainWindowObservers = names.map { name in
            center.addObserver(forName: name, object: mainWindow, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let needsSettle = name == NSWindow.didEnterFullScreenNotification
                        || name == NSWindow.didExitFullScreenNotification
                        || (name != NSWindow.didBecomeKeyNotification && FloatingOrbWindowProbe.isStageManagerEnabled)
                    self.scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: needsSettle)
                }
            }
        }
    }

    private func removeAllObservers() {
        let center = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in appObservers {
            center.removeObserver(observer)
        }
        appObservers.removeAll()
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        for observer in mainWindowObservers {
            center.removeObserver(observer)
        }
        mainWindowObservers.removeAll()
        if let orbOcclusionObserver {
            center.removeObserver(orbOcclusionObserver)
            self.orbOcclusionObserver = nil
        }
        if let podResignObserver {
            center.removeObserver(podResignObserver)
            self.podResignObserver = nil
        }
    }

    private func cancelAllTasks() {
        visibilityDebounceTask?.cancel()
        visibilityDebounceTask = nil
        settleRecheckTask?.cancel()
        settleRecheckTask = nil
        peekShowTask?.cancel()
        peekShowTask = nil
        peekHideTask?.cancel()
        peekHideTask = nil
        pendingSendTask?.cancel()
        pendingSendTask = nil
    }

    private func updateDisplayOrSessionAsleep() {
        let asleep = isScreensAsleep || isSessionResigned
        if isDisplayOrSessionAsleep != asleep {
            isDisplayOrSessionAsleep = asleep
        }
    }

    private func syncPowerAndThermalState() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if isLowPowerModeEnabled != lowPower {
            isLowPowerModeEnabled = lowPower
        }
        let throttled = Self.isThermalStateThrottled(ProcessInfo.processInfo.thermalState)
        if isThermalThrottled != throttled {
            isThermalThrottled = throttled
        }
    }

    private func syncOrbOcclusionState() {
        let occluded: Bool
        if let orbPanel, isOrbVisible {
            occluded = !orbPanel.occlusionState.contains(.visible)
        } else {
            occluded = false
        }
        if isOrbOccluded != occluded {
            isOrbOccluded = occluded
        }
    }

    private func startModelObservation(model: AppModel) {
        modelObservationGeneration &+= 1
        let generation = modelObservationGeneration
        observeModel(model: model, generation: generation)
    }

    private func observeModel(model: AppModel, generation: UInt64) {
        guard isFeatureActive, generation == modelObservationGeneration else { return }
        withObservationTracking {
            _ = model.threadsRevision
            _ = model.projectsRevision
            _ = model.attentionThreadIDs
            _ = model.activeTaskThreadIDs
            _ = model.selectedThreadID
        } onChange: { [weak self, weak model] in
            Task { @MainActor [weak self, weak model] in
                guard let self, let model,
                      self.isFeatureActive,
                      generation == self.modelObservationGeneration else { return }
                self.syncMainWindowSelectionIfNeeded(model: model)
                if self.isOrbVisible || self.isPodVisible {
                    self.refreshThreadState(autoSelectOnOpen: false)
                } else {
                    self.needsThreadStateRefresh = true
                }
                self.observeModel(model: model, generation: generation)
            }
        }
    }

    private func syncMainWindowSelectionIfNeeded(model: AppModel) {
        let currentMainSelected = model.selectedThreadID
        if currentMainSelected != lastObservedMainSelectedThreadID {
            lastObservedMainSelectedThreadID = currentMainSelected
            if let selectedID = currentMainSelected,
               model.isFloatingOrbEligible(selectedID) {
                deferredMainSelectedThreadID = selectedID
            } else {
                deferredMainSelectedThreadID = nil
            }
        }
        applyDeferredMainSelectionIfUnblocked(model: model, requireVisibleForBoundDraft: true)
    }

    private func hasBlockingPodDraft(
        model: AppModel,
        targetID: UUID,
        requireVisibleForBoundDraft: Bool
    ) -> Bool {
        if activeThreadID == nil {
            return hasUnsentEmptyDraft
        }
        if let boundID = activeThreadID,
           boundID != targetID,
           (!requireVisibleForBoundDraft || isPodVisible) {
            let runtime = (cachedBoundRuntime?.threadID == boundID ? cachedBoundRuntime : nil)
                ?? model.existingRuntime(for: boundID)
            if let runtime, !runtime.draft.isEmpty || !runtime.draft.quotes.isEmpty {
                return true
            }
        }
        return false
    }

    private func applyDeferredMainSelectionIfUnblocked(
        model: AppModel,
        requireVisibleForBoundDraft: Bool
    ) {
        guard let selectedID = deferredMainSelectedThreadID else { return }
        guard model.isFloatingOrbEligible(selectedID) else {
            deferredMainSelectedThreadID = nil
            return
        }
        if let boundID = activeThreadID, !model.isFloatingOrbEligible(boundID) {
            pendingMainSelectionAfterIneligible = selectedID
            deferredMainSelectedThreadID = nil
            return
        }
        if hasBlockingPodDraft(
            model: model,
            targetID: selectedID,
            requireVisibleForBoundDraft: requireVisibleForBoundDraft
        ) {
            return
        }
        deferredMainSelectedThreadID = nil
        if activeThreadID != selectedID {
            if pendingRescuedDraft == nil, fallbackNotice != nil {
                fallbackNotice = nil
            }
            bindThread(selectedID, model: model)
            if isPodVisible {
                cachedBoundRuntime = model.runtime(for: selectedID)
                markActiveThreadRead()
            }
        }
    }

    private func flushPendingThreadStateRefreshIfNeeded() {
        guard needsThreadStateRefresh else { return }
        needsThreadStateRefresh = false
        refreshThreadState(autoSelectOnOpen: false)
    }

    private func releaseCachedBoundRuntimeIfEmpty() {
        if cachedBoundRuntime?.draft.isEmpty != false {
            cachedBoundRuntime = nil
        }
    }

    /// Snapshots any unsent draft from the bound thread right before `AppModel` discards its
    /// runtime on deletion, so deleting the bound thread after collapsing an empty-draft pod
    /// still rescues a draft typed later in the main window without pinning idle runtimes.
    func captureBoundDraftBeforeDiscard(threadID: UUID, draft: ComposerDraft) {
        guard isFeatureActive, activeThreadID == threadID else { return }
        let hasDraft = !draft.text.isEmpty || !draft.attachments.isEmpty || draft.command != nil
        guard hasDraft else { return }
        capturedDeletedDraft = (
            threadID: threadID,
            draft: FloatingOrbRescuedDraft(
                text: draft.text,
                attachments: draft.attachments,
                command: draft.command
            )
        )
    }

    // MARK: - Visibility & Space Transitions

    func beginPodFilePicker() {
        podFilePickerCount += 1
    }

    func endPodFilePicker() {
        guard podFilePickerCount > 0 else { return }
        podFilePickerCount -= 1
        if podFilePickerCount == 0 && isFeatureActive {
            scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: false)
        }
    }

    private var isFilePickerExempt: Bool {
        podFilePickerCount > 0
    }

    private func handleActiveSpaceDidChange() {
        guard isFeatureActive else { return }
        if isOrbVisible, let orbPanel {
            if !orbPanel.isOnActiveSpace {
                orbPanel.reinforceWindowBehavior(force: true)
                orbPanel.orderFrontRegardless()
            } else {
                orbPanel.reinforceWindowBehavior()
            }
            syncOrbOcclusionState()
        }
        if isPodVisible, let podPanel {
            if !podPanel.isOnActiveSpace {
                podPanel.reinforceWindowBehavior(force: true)
                podPanel.orderFrontRegardless()
            } else {
                podPanel.reinforceWindowBehavior()
            }
        }
        if isPeekVisible, let peekPanel {
            if !peekPanel.isOnActiveSpace {
                peekPanel.reinforceWindowBehavior(force: true)
                peekPanel.orderFrontRegardless()
            } else {
                peekPanel.reinforceWindowBehavior()
            }
        }
        scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: true)
    }

    private func handleScreenParametersChanged() {
        guard isFeatureActive else { return }
        if isOrbDragging {
            dragCachedScreenInfos = FloatingOrbGeometry.screenInfos()
        } else {
            dragCachedScreenInfos = nil
        }
        resolveAndPositionOrb()
        scheduleVisibilityEvaluation(debounced: true, scheduleSettleRecheck: false)
    }

    private func scheduleVisibilityEvaluation(debounced: Bool, scheduleSettleRecheck: Bool) {
        guard isFeatureActive, !isPreviewForced else { return }
        attachMainWindowObserversIfNeeded()
        visibilityDebounceTask?.cancel()
        settleRecheckTask?.cancel()
        settleRecheckTask = nil

        if debounced {
            visibilityDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.visibilityDebounceDuration)
                guard !Task.isCancelled, let self, self.isFeatureActive, !self.isPreviewForced else { return }
                self.evaluateVisibilityNow()
                if scheduleSettleRecheck {
                    self.scheduleSettleRecheckTask()
                }
            }
        } else {
            evaluateVisibilityNow()
            if scheduleSettleRecheck {
                scheduleSettleRecheckTask()
            }
        }
    }

    private func scheduleSettleRecheckTask() {
        settleRecheckTask?.cancel()
        settleRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleRecheckDuration)
            guard !Task.isCancelled, let self, self.isFeatureActive, !self.isPreviewForced else { return }
            self.evaluateVisibilityNow()
        }
    }

    private func evaluateVisibilityNow() {
        guard let model, isFeatureActive else { return }
        if isPreviewForced { return }
        attachMainWindowObserversIfNeeded()
        let input = FloatingOrbWindowProbe.probe(
            isEnabled: model.settings.floatingChatOrbEnabled,
            isFilePickerExempt: isFilePickerExempt,
            mainWindow: WindowManager.shared.mainWindowRef
        )
        let decision = FloatingOrbVisibilityPolicy.evaluate(input)
        applyVisibilityDecision(decision)
    }

    private func applyVisibilityDecision(_ decision: FloatingOrbVisibilityDecision) {
        switch decision {
        case .visible:
            if isOrbVisible {
                if let orbPanel, !orbPanel.isVisible || !orbPanel.isOnActiveSpace {
                    orbPanel.reinforceWindowBehavior(force: !orbPanel.isOnActiveSpace)
                    orbPanel.orderFrontRegardless()
                    syncOrbOcclusionState()
                }
                if isPodVisible, let podPanel, !podPanel.isVisible || !podPanel.isOnActiveSpace {
                    podPanel.reinforceWindowBehavior(force: !podPanel.isOnActiveSpace)
                    podPanel.orderFrontRegardless()
                }
                return
            }
            showOrb()
            if isPodVisible, let podPanel, !podPanel.isVisible || !podPanel.isOnActiveSpace {
                podPanel.reinforceWindowBehavior(force: !podPanel.isOnActiveSpace)
                podPanel.orderFrontRegardless()
            }
        case .hidden:
            if !isOrbVisible && !isPodVisible && !isPeekVisible {
                return
            }
            if isPodVisible {
                hidePod()
            }
            hidePeek()
            hideOrb()
        }
    }

    // MARK: - Orb Panel Management

    private func ensureOrbPanel() -> FloatingOrbNSPanel? {
        guard let model else { return nil }
        if let orbPanel {
            if orbPanel.contentView == nil {
                mountOrbContent(in: orbPanel, model: model)
            }
            return orbPanel
        }
        let initialRect = NSRect(
            x: 0,
            y: 0,
            width: FloatingOrbGeometry.orbPanelSize,
            height: FloatingOrbGeometry.orbPanelSize
        )
        let panel = FloatingOrbNSPanel(contentRect: initialRect)
        mountOrbContent(in: panel, model: model)
        if let orbOcclusionObserver {
            NotificationCenter.default.removeObserver(orbOcclusionObserver)
        }
        orbOcclusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncOrbOcclusionState()
            }
        }
        self.orbPanel = panel
        return panel
    }

    private func mountOrbContent(in panel: FloatingOrbNSPanel, model: AppModel) {
        let hostView = FloatingOrbInteractiveHostView(frame: NSRect(
            x: 0,
            y: 0,
            width: FloatingOrbGeometry.orbPanelSize,
            height: FloatingOrbGeometry.orbPanelSize
        ))
        hostView.contentOffsetX = orbVisualOffsetX
        hostView.onClick = { [weak self] in
            self?.handleOrbClicked()
        }
        hostView.onHoverChanged = { [weak self] hovering in
            self?.handleOrbHoverChanged(hovering)
        }
        hostView.onPressedChanged = { [weak self] pressed in
            guard let self, self.isOrbPressed != pressed else { return }
            self.isOrbPressed = pressed
        }
        hostView.onDragBegin = { [weak self] in
            self?.orbOrigin ?? .zero
        }
        hostView.onDragStarted = { [weak self] in
            self?.handleOrbDragStarted()
        }
        hostView.onDragMoved = { [weak self] proposedOrigin, pointer in
            self?.handleOrbDragMoved(proposedOrigin: proposedOrigin, pointerLocation: pointer) ?? .none
        }
        hostView.onEdgeDwellSnapped = { [weak self] edge in
            self?.handleOrbEdgeDwellSnapped(edge)
        }
        hostView.onDragEnded = { [weak self] proposedOrigin, pointer, dwellEdge in
            self?.handleOrbDragEnded(proposedOrigin: proposedOrigin, pointerLocation: pointer, dwellEdge: dwellEdge)
        }
        hostView.onOpenMainWindow = { [weak self] in
            self?.openInMainWindow()
        }
        hostView.onDisableOrb = { [weak self] in
            self?.disableOrbFromMenu()
        }

        let hosting = FloatingOrbFirstMouseHostingView(
            rootView: FloatingOrbHostContent(controller: self, model: model)
        )
        hostView.setHostedContent(hosting)
        panel.contentView = hostView
        self.orbHostView = hostView
    }

    private func showOrb() {
        guard let panel = ensureOrbPanel() else { return }
        flushPendingThreadStateRefreshIfNeeded()
        if isOrbVisible && panel.isVisible && panel.isOnActiveSpace {
            return
        }
        resolveAndPositionOrb()
        panel.reinforceWindowBehavior(force: !panel.isOnActiveSpace)
        if !isOrbVisible {
            isOrbVisible = true
        }
        updateOrbHostOffset()
        panel.orderFrontRegardless()
        syncOrbOcclusionState()
    }

    private func hideOrb() {
        let hasVisiblePanel = orbPanel?.isVisible == true
        if !isOrbVisible && !isPeekVisible && !hasVisiblePanel && !isOrbHovered && !isOrbPressed && !isOrbDragging {
            if !isPodVisible {
                releaseCachedBoundRuntimeIfEmpty()
            }
            return
        }
        hidePeek()
        if isOrbVisible { isOrbVisible = false }
        if isOrbOccluded { isOrbOccluded = false }
        if isOrbHovered { isOrbHovered = false }
        if isOrbPressed { isOrbPressed = false }
        if isOrbDragging { isOrbDragging = false }
        dragCachedScreenInfos = nil
        orbHostView?.resetInteractionState()
        updateOrbHostOffset()
        if !isPodVisible {
            releaseCachedBoundRuntimeIfEmpty()
        }
        if hasVisiblePanel {
            orbPanel?.orderOut(nil)
        }
    }

    private func updateOrbHostOffset() {
        orbHostView?.contentOffsetX = orbVisualOffsetX
    }

    // MARK: - Orb Interaction Callbacks

    private func handleOrbClicked() {
        hidePeek()
        if isPodVisible {
            collapsePod(force: true)
        } else {
            openPod(focusInput: true)
        }
    }

    private func handleOrbHoverChanged(_ hovering: Bool) {
        if isOrbHovered != hovering {
            isOrbHovered = hovering
        }
        updateOrbHostOffset()
        if hovering {
            peekHideTask?.cancel()
            peekHideTask = nil
            guard !isPodVisible, !isOrbDragging else { return }
            peekShowTask?.cancel()
            peekShowTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.peekHoverDelay)
                guard !Task.isCancelled,
                      let self,
                      self.isOrbHovered,
                      self.isOrbVisible,
                      !self.isPodVisible,
                      !self.isOrbDragging else { return }
                self.showPeek()
            }
        } else {
            peekShowTask?.cancel()
            peekShowTask = nil
            schedulePeekHideIfUnhovered()
        }
    }

    private func handleOrbDragStarted() {
        if !isOrbDragging {
            isOrbDragging = true
        }
        dragCachedScreenInfos = FloatingOrbGeometry.screenInfos()
        hidePeek()
        updateOrbHostOffset()
    }

    private func handleOrbDragMoved(
        proposedOrigin: CGPoint,
        pointerLocation: CGPoint
    ) -> FloatingOrbDockedEdge {
        let screens = dragCachedScreenInfos ?? {
            let fresh = FloatingOrbGeometry.screenInfos()
            dragCachedScreenInfos = fresh
            return fresh
        }()
        guard !screens.isEmpty else { return .none }
        let targetScreen = screenContaining(point: pointerLocation, among: screens)
        let clamped = FloatingOrbGeometry.clampedOrbOrigin(
            proposedOrigin: proposedOrigin,
            diameter: FloatingOrbGeometry.orbDiameter,
            screen: targetScreen,
            allScreens: screens,
            allowEdgeSnap: false
        )
        orbOrigin = clamped.origin
        currentScreenUUID = targetScreen.uuid
        let panelFrame = FloatingOrbGeometry.panelFrame(forOrbOrigin: clamped.origin)
        orbPanel?.setFrameOrigin(panelFrame.origin)
        if isPodVisible {
            positionPodPanel(screens: screens)
        }

        let visible = targetScreen.visibleFrame
        let minX = visible.minX
        let maxX = max(visible.minX, visible.maxX - FloatingOrbGeometry.orbDiameter)
        let edgeProximity = FloatingOrbGeometry.edgeSnapThreshold + 4
        if clamped.origin.x - minX > edgeProximity && maxX - clamped.origin.x > edgeProximity {
            return .none
        }

        let snapPreview = FloatingOrbGeometry.clampedOrbOrigin(
            proposedOrigin: proposedOrigin,
            diameter: FloatingOrbGeometry.orbDiameter,
            screen: targetScreen,
            allScreens: screens,
            allowEdgeSnap: true
        )
        return snapPreview.dockedEdge
    }

    private func handleOrbEdgeDwellSnapped(_ edge: FloatingOrbDockedEdge) {
        guard isOrbDragging else { return }
        if dockedEdge != edge {
            dockedEdge = edge
        }
        updateBadgeSideForCurrentState(screens: dragCachedScreenInfos)
    }

    private func handleOrbDragEnded(
        proposedOrigin: CGPoint,
        pointerLocation: CGPoint,
        dwellEdge: FloatingOrbDockedEdge
    ) {
        if isOrbDragging {
            isOrbDragging = false
        }
        let screens = dragCachedScreenInfos ?? FloatingOrbGeometry.screenInfos()
        dragCachedScreenInfos = nil
        guard !screens.isEmpty else {
            updateOrbHostOffset()
            return
        }
        let targetScreen = screenContaining(point: pointerLocation, among: screens)
        let clamped = FloatingOrbGeometry.clampedOrbOrigin(
            proposedOrigin: proposedOrigin,
            diameter: FloatingOrbGeometry.orbDiameter,
            screen: targetScreen,
            allScreens: screens,
            allowEdgeSnap: true
        )
        let shared = FloatingOrbGeometry.sharedEdges(of: targetScreen, among: screens)
        var finalOrigin = clamped.origin
        var finalEdge = clamped.dockedEdge
        if finalEdge == .none && dwellEdge != .none {
            switch dwellEdge {
            case .left where !shared.left:
                finalEdge = .left
                finalOrigin.x = targetScreen.visibleFrame.minX
            case .right where !shared.right:
                finalEdge = .right
                finalOrigin.x = max(targetScreen.visibleFrame.minX, targetScreen.visibleFrame.maxX - FloatingOrbGeometry.orbDiameter)
            case .none, .left, .right:
                break
            }
        }

        orbOrigin = finalOrigin
        currentScreenUUID = targetScreen.uuid
        if dockedEdge != finalEdge {
            dockedEdge = finalEdge
        }
        updateBadgeSide(for: finalOrigin, dockedEdge: finalEdge, screens: screens, screenUUID: targetScreen.uuid)
        orbPanel?.setFrame(FloatingOrbGeometry.panelFrame(forOrbOrigin: finalOrigin), display: true)

        let placement = FloatingOrbGeometry.placement(
            forOrbOrigin: finalOrigin,
            diameter: FloatingOrbGeometry.orbDiameter,
            on: targetScreen,
            dockedEdge: finalEdge
        )
        persistPlacement(placement)
        updateOrbHostOffset()
        if isPodVisible {
            positionPodPanel(screens: screens)
        }
    }

    private func disableOrbFromMenu() {
        model?.settings.floatingChatOrbEnabled = false
    }

    // MARK: - Peek Panel

    private func showPeek() {
        guard let model, isOrbVisible, !isPodVisible else { return }
        refreshThreadState(autoSelectOnOpen: false)

        let panel = peekPanel ?? FloatingOrbPeekPanel(contentRect: NSRect(x: 0, y: 0, width: 264, height: 112))
        peekPanel = panel

        let rootView = FloatingOrbPeekView(
            items: peekItems,
            onSelectThread: { [weak self] threadID in
                self?.openPod(selecting: threadID)
            },
            onStartNewChat: { [weak self] in
                self?.openPod(focusInput: true)
            },
            onHoverChanged: { [weak self] hovering in
                self?.handlePeekHoverChanged(hovering)
            }
        )
        .environment(\.solidSurfaces, model.settings.solidSurfaces)
        .preferredColorScheme(model.settings.effectiveColorScheme)

        let hosting = FloatingOrbFirstMouseHostingView(rootView: rootView)
        panel.contentView = hosting

        let fitting = hosting.fittingSize
        let width = max(FloatingOrbPeekView.cardWidth + 2 * FloatingOrbPeekView.outerPadding, fitting.width.rounded(.up))
        let height = max(56, min(200, fitting.height.rounded(.up)))
        positionPeekPanel(size: CGSize(width: width, height: height))

        panel.reinforceWindowBehavior(force: !panel.isOnActiveSpace)
        if !isPeekVisible {
            isPeekVisible = true
        }
        updateOrbHostOffset()
        panel.orderFrontRegardless()
    }

    private func handlePeekHoverChanged(_ hovering: Bool) {
        isPeekHovered = hovering
        if hovering {
            peekHideTask?.cancel()
            peekHideTask = nil
        } else {
            schedulePeekHideIfUnhovered()
        }
    }

    private func schedulePeekHideIfUnhovered() {
        peekHideTask?.cancel()
        peekHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.peekHideGrace)
            guard !Task.isCancelled, let self else { return }
            if !self.isOrbHovered && !self.isPeekHovered {
                self.hidePeek()
            }
        }
    }

    private func hidePeek() {
        peekShowTask?.cancel()
        peekShowTask = nil
        peekHideTask?.cancel()
        peekHideTask = nil
        isPeekHovered = false
        let wasVisible = isPeekVisible
        if isPeekVisible {
            isPeekVisible = false
        }
        updateOrbHostOffset()
        guard let panel = peekPanel else { return }
        if wasVisible || panel.isVisible {
            panel.orderOut(nil)
        }
        if wasVisible || panel.contentView != nil {
            DispatchQueue.main.async { [weak self, weak panel] in
                guard let self, let panel, !self.isPeekVisible, !panel.isVisible else { return }
                panel.contentView = nil
            }
        }
    }

    private func positionPeekPanel(size: CGSize? = nil, screens providedScreens: [FloatingOrbScreenInfo]? = nil) {
        guard let panel = peekPanel else { return }
        let screens = providedScreens ?? FloatingOrbGeometry.screenInfos()
        guard !screens.isEmpty else { return }
        let screen = screens.first { $0.uuid == currentScreenUUID } ?? screens[0]
        let orbRect = CGRect(
            origin: orbOrigin,
            size: CGSize(width: FloatingOrbGeometry.orbDiameter, height: FloatingOrbGeometry.orbDiameter)
        )
        let targetSize = size ?? panel.frame.size
        let frame = FloatingOrbGeometry.peekFrame(
            orbFrame: orbRect,
            peekSize: targetSize,
            visibleFrame: screen.visibleFrame
        )
        panel.setFrame(frame, display: true)
    }

    // MARK: - Pod Panel

    func openPod(selecting threadID: UUID? = nil, focusInput: Bool = true) {
        guard let model else { return }
        hidePeek()

        if let threadID, model.isFloatingOrbEligible(threadID) {
            deferredMainSelectedThreadID = nil
            if needsThreadStateRefresh, activeThreadID != nil, activeThreadID != threadID {
                flushPendingThreadStateRefreshIfNeeded()
            }
            if pendingRescuedDraft == nil, fallbackNotice != nil {
                fallbackNotice = nil
            }
            bindThread(threadID, model: model)
            markActiveThreadRead()
            refreshThreadState(autoSelectOnOpen: false)
        } else {
            applyDeferredMainSelectionIfUnblocked(model: model, requireVisibleForBoundDraft: false)
            let preserveEmptyDraft = activeThreadID == nil && hasUnsentEmptyDraft
            refreshThreadState(autoSelectOnOpen: !preserveEmptyDraft)
            if let id = activeThreadID, let thread = model.thread(id), thread.hasUnread {
                model.markRead(id, revision: thread.unreadRevision)
                refreshThreadState(autoSelectOnOpen: false)
            }
        }
        if let activeThreadID {
            cachedBoundRuntime = model.runtime(for: activeThreadID)
        }

        let panel = ensurePodPanel()
        if shouldFocusComposerOnOpen != focusInput {
            shouldFocusComposerOnOpen = focusInput
        }
        if !podColumnVisibility.isShown {
            podColumnVisibility.isShown = true
        }
        podVeilScope.setVisible(true)
        if !isPodVisible {
            isPodVisible = true
        }
        if !model.isFloatingOrbPodVisible {
            model.isFloatingOrbPodVisible = true
        }
        updateOrbHostOffset()

        // `NSWindow.init` installs an empty default `NSView` as `contentView`, so check our
        // mounted `podHostingView` rather than `panel.contentView == nil` (which is false on
        // the very first open).
        if podHostingView == nil || panel.contentView == nil {
            let container = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
            let hosting = FloatingOrbPodHostingView(rootView: AnyView(FloatingOrbPodView(controller: self)))
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            container.addSubview(hosting)
            panel.contentView = container
            podHostingView = hosting
        }

        positionPodPanel()
        panel.reinforceWindowBehavior(force: !panel.isOnActiveSpace)
        panel.orderFrontRegardless()
        if !panel.isOnActiveSpace {
            panel.reinforceWindowBehavior(force: true)
            panel.orderFrontRegardless()
        }
        if focusInput {
            panel.makeKey()
        }
    }

    func collapsePod(force: Bool) {
        _ = force
        hidePod()
    }

    private func hidePod() {
        if podColumnVisibility.isShown {
            podColumnVisibility.isShown = false
        }
        podVeilScope.setVisible(false)
        if isPodVisible {
            isPodVisible = false
        }
        if shouldFocusComposerOnOpen {
            shouldFocusComposerOnOpen = false
        }
        if let model {
            if model.isFloatingOrbPodVisible {
                model.isFloatingOrbPodVisible = false
            }
            let previousActiveID = activeThreadID
            applyDeferredMainSelectionIfUnblocked(model: model, requireVisibleForBoundDraft: false)
            if activeThreadID != previousActiveID {
                if isOrbVisible {
                    refreshThreadState(autoSelectOnOpen: false)
                } else {
                    needsThreadStateRefresh = true
                }
            }
        }
        updateOrbHostOffset()
        releaseCachedBoundRuntimeIfEmpty()

        guard let panel = podPanel else { return }
        FloatingOrbPodPanel.closeVisiblePopovers(under: panel)
        panel.makeFirstResponder(nil)
        if panel.isVisible {
            panel.orderOut(nil)
        }
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, !self.isPodVisible, !panel.isVisible else { return }
            self.podHostingView = nil
            panel.contentView = nil
        }
    }

    func openInMainWindow() {
        visibilityDebounceTask?.cancel()
        visibilityDebounceTask = nil
        settleRecheckTask?.cancel()
        settleRecheckTask = nil

        let targetID = activeThreadID
        hidePeek()
        hidePod()
        hideOrb()

        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        WindowManager.shared.showMain()
        WindowManager.shared.hideSettings()
        if let targetID, let model, model.thread(targetID) != nil {
            model.openThread(targetID)
        }
    }

    func notePodContentDisappeared() {
        guard !isPodVisible else { return }
        if podColumnVisibility.isShown {
            podColumnVisibility.isShown = false
        }
        podVeilScope.setVisible(false)
    }

    private func ensurePodPanel() -> FloatingOrbPodPanel {
        if let podPanel { return podPanel }
        let padding = FloatingOrbPodView.outerShadowPadding
        let initialRect = NSRect(
            origin: .zero,
            size: NSSize(
                width: FloatingOrbGeometry.podPreferredSize.width + 2 * padding,
                height: FloatingOrbGeometry.podPreferredSize.height + 2 * padding
            )
        )
        let panel = FloatingOrbPodPanel(contentRect: initialRect)
        panel.onEscape = { [weak self] in
            self?.collapsePod(force: true)
        }
        podResignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.handlePodDidResignKey()
            }
        }
        self.podPanel = panel
        return panel
    }

    private func handlePodDidResignKey() {
        guard isPodVisible,
              !isPreviewForced,
              let panel = podPanel,
              !panel.isKeyWindow else { return }

        let hasVisiblePopover: Bool = {
            if FloatingOrbPodPanel.hasVisiblePopover(under: panel) {
                return true
            }
            var current = NSApp?.keyWindow
            while let window = current {
                if window === panel || window.className.contains("Popover") {
                    return true
                }
                current = window.parent
            }
            return false
        }()
        guard !hasVisiblePopover, !isFilePickerExempt else { return }
        collapsePod(force: false)
    }

    private func positionPodPanel(screens providedScreens: [FloatingOrbScreenInfo]? = nil) {
        guard let panel = podPanel else { return }
        let screens = providedScreens ?? FloatingOrbGeometry.screenInfos()
        guard !screens.isEmpty else { return }
        let screen = screens.first { $0.uuid == currentScreenUUID } ?? screens[0]
        let orbRect = CGRect(
            origin: orbOrigin,
            size: CGSize(width: FloatingOrbGeometry.orbDiameter, height: FloatingOrbGeometry.orbDiameter)
        )
        let layout = FloatingOrbGeometry.podFrame(
            orbFrame: orbRect,
            visibleFrame: screen.visibleFrame
        )
        let padding = FloatingOrbPodView.outerShadowPadding
        let paddedFrame = layout.frame.insetBy(dx: -padding, dy: -padding)
        panel.setFrame(paddedFrame, display: true)
    }

    // MARK: - Thread State, Switching & Empty-State Send

    func selectThread(_ id: UUID) {
        guard let model, model.isFloatingOrbEligible(id) else { return }
        deferredMainSelectedThreadID = nil
        if pendingRescuedDraft == nil, fallbackNotice != nil {
            fallbackNotice = nil
        }
        if isPodVisible && podPanel?.isKeyWindow == true && !shouldFocusComposerOnOpen {
            shouldFocusComposerOnOpen = true
        }
        bindThread(id, model: model)
        if isPodVisible {
            cachedBoundRuntime = model.runtime(for: id)
        }
        markActiveThreadRead()
        refreshThreadState(autoSelectOnOpen: false)
    }

    func restorePendingRescuedDraft() {
        guard let model, let rescued = pendingRescuedDrafts.last else { return }
        guard let thread = model.newThread(affiliation: .current, selectInMainWindow: false) else { return }
        _ = pendingRescuedDrafts.popLast()
        deferredMainSelectedThreadID = nil
        if pendingRescuedDrafts.isEmpty, fallbackNotice != nil {
            fallbackNotice = nil
        }
        bindThread(thread.id, model: model)
        let runtime = model.runtime(for: thread.id)
        runtime.draft.text = rescued.text
        runtime.draft.attachments = rescued.attachments
        runtime.draft.command = rescued.command
        cachedBoundRuntime = runtime
        refreshThreadState(autoSelectOnOpen: false)
    }

    func dismissFallbackNotice() {
        if fallbackNotice != nil {
            fallbackNotice = nil
        }
        if !pendingRescuedDrafts.isEmpty {
            pendingRescuedDrafts.removeAll()
        }
    }

    func attachToEmptyDraft(_ sources: [AttachmentSource]) {
        let binding = Binding<[Attachment]>(
            get: { self.emptyDraftAttachments },
            set: { self.emptyDraftAttachments = $0 }
        )
        _ = Storage.attach(sources, to: binding)
    }

    func sendFromEmptyState() {
        guard let model else { return }
        let trimmed = emptyDraftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = emptyDraftAttachments
        let command = emptyDraftCommand
        guard !trimmed.isEmpty || !attachments.isEmpty || command != nil else { return }
        guard let thread = model.newThread(affiliation: .current, selectInMainWindow: false) else { return }

        deferredMainSelectedThreadID = nil
        if pendingRescuedDraft == nil, fallbackNotice != nil {
            fallbackNotice = nil
        }
        bindThread(thread.id, model: model)
        let runtime = model.runtime(for: thread.id)
        cachedBoundRuntime = runtime
        runtime.draft.text = trimmed
        runtime.draft.attachments = attachments
        runtime.draft.command = command
        if !emptyDraftText.isEmpty { emptyDraftText = "" }
        if !emptyDraftAttachments.isEmpty { emptyDraftAttachments = [] }
        if emptyDraftCommand != nil { emptyDraftCommand = nil }
        refreshThreadState(autoSelectOnOpen: false)

        pendingSendTask?.cancel()
        pendingSendTask = nil
        if model.thread(thread.id)?.controlWorkspace?.phase == .preparing {
            pendingSendTask = Task { @MainActor [weak self, weak model] in
                defer {
                    if !Task.isCancelled {
                        self?.pendingSendTask = nil
                    }
                }
                guard let model else { return }
                let deadline = Date.now.addingTimeInterval(120)
                while !Task.isCancelled,
                      model.thread(thread.id)?.controlWorkspace?.phase == .preparing,
                      Date.now < deadline {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard !Task.isCancelled else { return }
                let untouched = runtime.turns.isEmpty
                    && runtime.draft.text == trimmed
                    && runtime.draft.attachments == attachments
                    && runtime.draft.command == command
                if let current = model.thread(thread.id) {
                    let workspace = current.controlWorkspace
                    if (workspace == nil || workspace?.phase == .ready), untouched {
                        runtime.send()
                    }
                }
            }
        } else {
            runtime.send()
        }
    }

    func statusLabel(for threadID: UUID) -> String {
        guard let model else { return Chrome.localized("Ready") }
        let state = visualState(for: threadID, model: model)
        return Self.localizedStatusLabel(for: state)
    }

    private static func localizedStatusLabel(for state: FloatingOrbVisualState) -> String {
        switch state {
        case .approval:
            Chrome.localized("Waiting for approval")
        case .unread:
            Chrome.localized("New reply")
        case .working:
            Chrome.localized("Working…")
        case .idle:
            Chrome.localized("Ready")
        }
    }

    private static func switchableStatusLabel(
        for state: FloatingOrbVisualState,
        projectName: String?,
        includeScope: Bool
    ) -> String {
        guard includeScope else {
            return localizedStatusLabel(for: state)
        }
        let scope = projectName ?? Chrome.localized("Standalone")
        let status: String = switch state {
        case .approval:
            Chrome.localized("Waiting for approval")
        case .unread:
            Chrome.localized("New reply")
        case .working:
            Chrome.localized("Working")
        case .idle:
            Chrome.localized("Ready")
        }
        return "\(scope) · \(status)"
    }

    private func bindThread(_ id: UUID?, model: AppModel) {
        if activeThreadID != id {
            activeThreadID = id
            capturedDeletedDraft = nil
        }
        if model.floatingOrbThreadID != id {
            model.floatingOrbThreadID = id
        }
        if let id, let existing = model.existingRuntime(for: id),
           isPodVisible || !existing.draft.isEmpty {
            cachedBoundRuntime = existing
        } else {
            cachedBoundRuntime = nil
        }
    }

    private func markActiveThreadRead() {
        guard let model, let id = activeThreadID, let thread = model.thread(id) else { return }
        if thread.hasUnread {
            model.markRead(id, revision: thread.unreadRevision)
        }
    }

    private struct ThreadScanEntry {
        let id: UUID
        let projectID: UUID?
        let title: String
        let status: FloatingOrbVisualState
        let updatedAt: Date
        let createdAt: Date
    }

    private struct TopTwoEntries {
        var first: ThreadScanEntry?
        var second: ThreadScanEntry?

        mutating func insert(_ entry: ThreadScanEntry) {
            guard let currentFirst = first else {
                first = entry
                return
            }
            if Self.isNewer(entry, than: currentFirst) {
                second = currentFirst
                first = entry
                return
            }
            guard let currentSecond = second else {
                second = entry
                return
            }
            if Self.isNewer(entry, than: currentSecond) {
                second = entry
            }
        }

        func firstExcluding(_ excludedID: UUID) -> ThreadScanEntry? {
            if let first, first.id != excludedID {
                return first
            }
            if let second, second.id != excludedID {
                return second
            }
            return nil
        }

        static func isNewer(_ lhs: ThreadScanEntry, than rhs: ThreadScanEntry) -> Bool {
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private struct ThreadScanResult {
        let aggregateState: FloatingOrbVisualState
        let boundEntry: ThreadScanEntry?
        let mainSelectedEntry: ThreadScanEntry?
        let topAttention: TopTwoEntries
        let topUnread: TopTwoEntries
        let topRunning: TopTwoEntries
        let topOverall: TopTwoEntries
        let sortedEntries: [ThreadScanEntry]

        func peekPrimaryEntry(boundID: UUID?, boundEntry: ThreadScanEntry?) -> ThreadScanEntry? {
            if let chosen = topAttention.first { return chosen }
            if let chosen = topUnread.first { return chosen }
            if let boundID, let boundEntry, boundEntry.id == boundID { return boundEntry }
            return topOverall.first
        }

        func openTargetEntry(boundEntry: ThreadScanEntry?) -> ThreadScanEntry? {
            boundEntry ?? mainSelectedEntry ?? fallbackEntry()
        }

        func fallbackEntry() -> ThreadScanEntry? {
            topAttention.first ?? topUnread.first ?? topOverall.first
        }

        func entry(for id: UUID) -> ThreadScanEntry? {
            sortedEntries.first { $0.id == id }
        }

        func quickSwitchEntries(boundEntry: ThreadScanEntry?) -> [ThreadScanEntry] {
            guard let primary = peekPrimaryEntry(boundID: boundEntry?.id, boundEntry: boundEntry) else {
                return []
            }
            let secondary: ThreadScanEntry?
            if let boundEntry, boundEntry.id != primary.id {
                secondary = boundEntry
            } else if let chosen = topAttention.firstExcluding(primary.id) {
                secondary = chosen
            } else if let chosen = topUnread.firstExcluding(primary.id) {
                secondary = chosen
            } else if let chosen = topRunning.firstExcluding(primary.id) {
                secondary = chosen
            } else {
                secondary = topOverall.firstExcluding(primary.id)
            }
            if let secondary, secondary.id != primary.id {
                return [primary, secondary]
            }
            return [primary]
        }
    }

    private func scanEligibleThreads(
        model: AppModel,
        boundID: UUID?,
        mainSelectedID: UUID?
    ) -> ThreadScanResult {
        let attentionIDs = model.attentionThreadIDs
        let activeTaskIDs = model.activeTaskThreadIDs
        var boundEntry: ThreadScanEntry?
        var mainSelectedEntry: ThreadScanEntry?
        var topAttention = TopTwoEntries()
        var topUnread = TopTwoEntries()
        var topRunning = TopTwoEntries()
        var topOverall = TopTwoEntries()
        var sortedEntries: [ThreadScanEntry] = []
        sortedEntries.reserveCapacity(min(model.threadsUnobserved.count, 128))

        for thread in model.threadsUnobserved {
            guard !thread.isArchived, !thread.isHelper, !thread.isInPanel, !thread.isHydraHead else {
                continue
            }
            let id = thread.id
            let runtime = model.existingRuntime(for: id)
            let needsAttention = attentionIDs.contains(id) || (runtime?.needsUserAttention == true)
            let hasUnread = thread.hasUnread
            let isRunning = activeTaskIDs.contains(id) || (runtime?.isRunning == true)
            let status: FloatingOrbVisualState = if needsAttention {
                .approval
            } else if hasUnread {
                .unread
            } else if isRunning {
                .working
            } else {
                .idle
            }
            let entry = ThreadScanEntry(
                id: id,
                projectID: thread.projectID,
                title: thread.displayTitle,
                status: status,
                updatedAt: thread.updatedAt,
                createdAt: thread.createdAt
            )
            sortedEntries.append(entry)
            if id == boundID {
                boundEntry = entry
            }
            if id == mainSelectedID {
                mainSelectedEntry = entry
            }
            if needsAttention {
                topAttention.insert(entry)
            }
            if hasUnread {
                topUnread.insert(entry)
            }
            if isRunning {
                topRunning.insert(entry)
            }
            topOverall.insert(entry)
        }

        sortedEntries.sort(by: TopTwoEntries.isNewer)

        let aggregateState: FloatingOrbVisualState = if topAttention.first != nil {
            .approval
        } else if topUnread.first != nil {
            .unread
        } else if topRunning.first != nil {
            .working
        } else {
            .idle
        }

        return ThreadScanResult(
            aggregateState: aggregateState,
            boundEntry: boundEntry,
            mainSelectedEntry: mainSelectedEntry,
            topAttention: topAttention,
            topUnread: topUnread,
            topRunning: topRunning,
            topOverall: topOverall,
            sortedEntries: sortedEntries
        )
    }

    private func refreshThreadState(autoSelectOnOpen: Bool) {
        guard let model else { return }
        needsThreadStateRefresh = false
        syncMainWindowSelectionIfNeeded(model: model)
        let scan = scanEligibleThreads(
            model: model,
            boundID: activeThreadID,
            mainSelectedID: model.selectedThreadID
        )

        if visualState != scan.aggregateState {
            visualState = scan.aggregateState
        }

        var resolvedBoundEntry = scan.boundEntry
        if let previousID = activeThreadID, scan.boundEntry == nil {
            let preferredAfterIneligible = pendingMainSelectionAfterIneligible.flatMap { scan.entry(for: $0) }
            pendingMainSelectionAfterIneligible = nil
            let fallbackEntry = preferredAfterIneligible ?? scan.fallbackEntry()
            handleBoundThreadBecameIneligible(
                previousID: previousID,
                fallbackID: fallbackEntry?.id,
                model: model
            )
            resolvedBoundEntry = fallbackEntry
        } else {
            pendingMainSelectionAfterIneligible = nil
            if autoSelectOnOpen {
                let target = scan.openTargetEntry(boundEntry: scan.boundEntry)
                if target?.id != activeThreadID {
                    if pendingRescuedDraft == nil, fallbackNotice != nil {
                        fallbackNotice = nil
                    }
                    bindThread(target?.id, model: model)
                    resolvedBoundEntry = target
                } else if let target {
                    if model.floatingOrbThreadID != target.id {
                        model.floatingOrbThreadID = target.id
                    }
                    if cachedBoundRuntime?.threadID != target.id {
                        if let existing = model.existingRuntime(for: target.id),
                           isPodVisible || !existing.draft.isEmpty {
                            cachedBoundRuntime = existing
                        } else {
                            cachedBoundRuntime = nil
                        }
                    }
                    resolvedBoundEntry = target
                }
            } else if activeThreadID == nil,
                      !hasUnsentEmptyDraft,
                      let target = scan.openTargetEntry(boundEntry: nil) {
                bindThread(target.id, model: model)
                resolvedBoundEntry = target
            } else if let currentID = activeThreadID {
                if model.floatingOrbThreadID != currentID {
                    model.floatingOrbThreadID = currentID
                }
                if cachedBoundRuntime?.threadID != currentID {
                    if let existing = model.existingRuntime(for: currentID),
                       isPodVisible || !existing.draft.isEmpty {
                        cachedBoundRuntime = existing
                    }
                } else if !isPodVisible {
                    releaseCachedBoundRuntimeIfEmpty()
                }
            }
        }

        let orderedQuick = scan.quickSwitchEntries(boundEntry: resolvedBoundEntry)
        let currentActiveID = activeThreadID
        let builtItems = orderedQuick.map { entry in
            FloatingOrbPeekItem(
                id: entry.id,
                title: entry.title,
                status: entry.status,
                isCurrent: entry.id == currentActiveID
            )
        }
        if peekItems != builtItems {
            peekItems = builtItems
        }
        if quickSwitchItems != builtItems {
            quickSwitchItems = builtItems
        }

        let selectedSwitchable = scan.sortedEntries
        let projectsByID: [UUID: String] = Dictionary(
            model.projects.compactMap { project in
                let trimmed = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : (project.id, trimmed)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var distinctScopes = Set<UUID?>()
        for entry in selectedSwitchable {
            let resolvedProjectID = entry.projectID.flatMap { projectsByID[$0] != nil ? $0 : nil }
            distinctScopes.insert(resolvedProjectID)
            if distinctScopes.count > 1 { break }
        }
        let spansMultipleProjects = distinctScopes.count > 1
        let builtSwitchable = selectedSwitchable.map { entry in
            let projectName = entry.projectID.flatMap { projectsByID[$0] }
            let detail = Self.switchableStatusLabel(
                for: entry.status,
                projectName: projectName,
                includeScope: spansMultipleProjects
            )
            return FloatingOrbQuickSwitchItem(
                id: entry.id,
                title: entry.title,
                status: entry.status,
                statusLabel: detail,
                isCurrent: entry.id == currentActiveID
            )
        }
        if switchableThreads != builtSwitchable {
            switchableThreads = builtSwitchable
        }
    }

    private func handleBoundThreadBecameIneligible(
        previousID: UUID,
        fallbackID: UUID?,
        model: AppModel
    ) {
        let notice: FloatingOrbFallbackNotice?
        if model.thread(previousID)?.isArchived == true {
            notice = .archived
        } else if model.thread(previousID) == nil {
            notice = .deleted
        } else {
            notice = nil
        }

        let sourceRuntime: ThreadRuntime? = if cachedBoundRuntime?.threadID == previousID {
            cachedBoundRuntime
        } else {
            model.existingRuntime(for: previousID)
        }
        let captured = capturedDeletedDraft?.threadID == previousID ? capturedDeletedDraft?.draft : nil
        capturedDeletedDraft = nil
        let runtimeText = sourceRuntime?.draft.text ?? ""
        let runtimeAttachments = sourceRuntime?.draft.attachments ?? []
        let runtimeCommand = sourceRuntime?.draft.command
        let hasRuntimeDraft = !runtimeText.isEmpty || !runtimeAttachments.isEmpty || runtimeCommand != nil
        let rescuedDraft: FloatingOrbRescuedDraft? = if hasRuntimeDraft {
            FloatingOrbRescuedDraft(
                text: runtimeText,
                attachments: runtimeAttachments,
                command: runtimeCommand
            )
        } else {
            captured
        }

        bindThread(fallbackID, model: model)
        if let notice, fallbackNotice != notice {
            fallbackNotice = notice
        }

        if let rescued = rescuedDraft {
            if let fallbackID {
                let targetRuntime = model.runtime(for: fallbackID)
                if targetRuntime.draft.isEmpty {
                    targetRuntime.draft.text = rescued.text
                    targetRuntime.draft.attachments = rescued.attachments
                    targetRuntime.draft.command = rescued.command
                    cachedBoundRuntime = targetRuntime
                } else if pendingRescuedDrafts.last != rescued {
                    pendingRescuedDrafts.append(rescued)
                }
            } else {
                let emptyIsEmpty = emptyDraftAttachments.isEmpty
                    && emptyDraftCommand == nil
                    && !emptyDraftText.contains { !$0.isWhitespace }
                if emptyIsEmpty {
                    emptyDraftText = rescued.text
                    emptyDraftAttachments = rescued.attachments
                    emptyDraftCommand = rescued.command
                } else if pendingRescuedDrafts.last != rescued {
                    pendingRescuedDrafts.append(rescued)
                }
            }
        }
    }

    private func visualState(for threadID: UUID, model: AppModel) -> FloatingOrbVisualState {
        let runtime = model.existingRuntime(for: threadID)
        if model.attentionThreadIDs.contains(threadID) || runtime?.needsUserAttention == true {
            return .approval
        }
        if model.thread(threadID)?.hasUnread == true {
            return .unread
        }
        if model.activeTaskThreadIDs.contains(threadID) || runtime?.isRunning == true {
            return .working
        }
        return .idle
    }

    // MARK: - Placement & Multi-Display Clamping

    private func savedPlacement(from settings: AppSettings) -> FloatingOrbPlacement? {
        guard !settings.floatingOrbScreenUUID.isEmpty,
              settings.floatingOrbRelX >= 0,
              settings.floatingOrbRelY >= 0 else {
            return nil
        }
        return FloatingOrbPlacement(
            screenUUID: settings.floatingOrbScreenUUID,
            relX: settings.floatingOrbRelX,
            relY: settings.floatingOrbRelY,
            dockedEdge: FloatingOrbDockedEdge(rawValue: settings.floatingOrbDockedEdge) ?? .none
        )
    }

    private func persistPlacement(_ placement: FloatingOrbPlacement) {
        guard let settings = model?.settings else { return }
        settings.floatingOrbScreenUUID = placement.screenUUID
        settings.floatingOrbRelX = placement.relX
        settings.floatingOrbRelY = placement.relY
        settings.floatingOrbDockedEdge = placement.dockedEdge.rawValue
    }

    private func resolveAndPositionOrb(from placement: FloatingOrbPlacement? = nil) {
        let screens = FloatingOrbGeometry.screenInfos()
        guard !screens.isEmpty else { return }
        let mainUUID = NSScreen.main.flatMap { FloatingOrbGeometry.screenUUID(for: $0) } ?? screens[0].uuid
        let effectivePlacement = placement ?? model.flatMap { savedPlacement(from: $0.settings) }
        let resolved = FloatingOrbGeometry.resolvedOrbOrigin(
            placement: effectivePlacement,
            diameter: FloatingOrbGeometry.orbDiameter,
            screens: screens,
            mainScreenUUID: mainUUID
        )
        orbOrigin = resolved.origin
        currentScreenUUID = resolved.screenUUID
        if dockedEdge != resolved.dockedEdge {
            dockedEdge = resolved.dockedEdge
        }
        updateBadgeSide(for: resolved.origin, dockedEdge: resolved.dockedEdge, screens: screens, screenUUID: resolved.screenUUID)

        let panelFrame = FloatingOrbGeometry.panelFrame(forOrbOrigin: resolved.origin)
        orbPanel?.setFrame(panelFrame, display: true)
        updateOrbHostOffset()
        if isPodVisible {
            positionPodPanel(screens: screens)
        }
        if isPeekVisible {
            positionPeekPanel(screens: screens)
        }
    }

    private func screenContaining(point: CGPoint, among screens: [FloatingOrbScreenInfo]) -> FloatingOrbScreenInfo {
        if let containing = screens.first(where: { $0.frame.contains(point) }) {
            return containing
        }
        return screens.min { lhs, rhs in
            squaredDistance(from: point, to: lhs.frame) < squaredDistance(from: point, to: rhs.frame)
        } ?? screens[0]
    }

    private func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }

    private func updateBadgeSide(
        for origin: CGPoint,
        dockedEdge: FloatingOrbDockedEdge,
        screens: [FloatingOrbScreenInfo],
        screenUUID: String
    ) {
        let nextBadgeOnLeading: Bool
        switch dockedEdge {
        case .right:
            nextBadgeOnLeading = true
        case .left:
            nextBadgeOnLeading = false
        case .none:
            let screen = screens.first { $0.uuid == screenUUID }
            if let screen {
                nextBadgeOnLeading = origin.x + FloatingOrbGeometry.orbDiameter >= screen.visibleFrame.maxX - 8
            } else {
                nextBadgeOnLeading = false
            }
        }
        if badgeOnLeading != nextBadgeOnLeading {
            badgeOnLeading = nextBadgeOnLeading
        }
    }

    private func updateBadgeSideForCurrentState(screens providedScreens: [FloatingOrbScreenInfo]? = nil) {
        updateBadgeSide(
            for: orbOrigin,
            dockedEdge: dockedEdge,
            screens: providedScreens ?? FloatingOrbGeometry.screenInfos(),
            screenUUID: currentScreenUUID
        )
    }
}

// MARK: - Orb Host View

private struct FloatingOrbHostContent: View {
    let controller: FloatingOrbController
    let model: AppModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let offsetX = controller.orbVisualOffsetX
        FloatingOrbView(
            state: controller.visualState,
            diameter: FloatingOrbGeometry.orbDiameter,
            dockedEdge: controller.dockedEdge,
            isHovered: controller.isOrbHovered,
            isPressed: controller.isOrbPressed,
            isPaused: controller.isOrbAnimationPaused,
            badgeOnLeading: controller.badgeOnLeading
        )
        .offset(x: offsetX)
        .animation(
            reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.80),
            value: offsetX
        )
        .frame(
            width: FloatingOrbGeometry.orbPanelSize,
            height: FloatingOrbGeometry.orbPanelSize
        )
        .environment(\.solidSurfaces, model.settings.solidSurfaces)
        .preferredColorScheme(model.settings.effectiveColorScheme)
    }
}

// MARK: - DEBUG Preview & Stress Contract

#if DEBUG
extension FloatingOrbController {
    func debugPodWindow() -> NSWindow? { podPanel }
    func debugOrbWindow() -> NSWindow? { orbPanel }

    func showForPreview(model: AppModel, openPod: Bool) {
        bind(model: model)
        isPreviewForced = true
        activateFeature(model: model)
        refreshThreadState(autoSelectOnOpen: true)
        showOrb()
        if openPod {
            self.openPod(focusInput: false)
        } else {
            hidePod()
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        condition: () -> Bool
    ) async -> Bool {
        if condition() { return true }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
            if condition() { return true }
        }
        return condition()
    }

    func runDebugStress(model: AppModel) async -> FloatingOrbStressReport {
        var notes: [String] = []
        let originalEnabled = model.settings.floatingChatOrbEnabled
        let originalScreenUUID = model.settings.floatingOrbScreenUUID
        let originalRelX = model.settings.floatingOrbRelX
        let originalRelY = model.settings.floatingOrbRelY
        let originalDockedEdge = model.settings.floatingOrbDockedEdge
        var temporaryThreadIDs: [UUID] = []

        bind(model: model)
        isPreviewForced = true
        model.settings.floatingChatOrbEnabled = true
        activateFeature(model: model)

        while model.floatingOrbEligibleThreads.count < 2 {
            if let created = model.newThread(affiliation: .standalone, selectInMainWindow: false) {
                temporaryThreadIDs.append(created.id)
            } else {
                notes.append("Failed to create seed thread for stress test.")
                break
            }
        }
        refreshThreadState(autoSelectOnOpen: true)

        // 0. Real-window FloatingOrbWindowProbe.probe(...) & file-picker exemption verification
        var windowProbeVerified = false
        if let mainWindow = WindowManager.shared.mainWindowRef {
            let probeActive = FloatingOrbWindowProbe.probe(
                isEnabled: true,
                isFilePickerExempt: false,
                appIsActive: true,
                mainWindow: mainWindow
            )
            let activeMetadataOK = probeActive.isEnabled
                && probeActive.appIsActive
                && probeActive.mainWindowVisible == mainWindow.isVisible
                && probeActive.mainWindowMiniaturized == mainWindow.isMiniaturized
                && probeActive.mainWindowOnActiveSpace == mainWindow.isOnActiveSpace
            let expectedActiveDecision: FloatingOrbVisibilityDecision =
                (mainWindow.isVisible && !mainWindow.isMiniaturized && mainWindow.isOnActiveSpace)
                    ? .hidden
                    : .visible
            let activeDecisionOK = FloatingOrbVisibilityPolicy.evaluate(probeActive) == expectedActiveDecision

            beginPodFilePicker()
            let exemptActive = isFilePickerExempt
            let probeExempt = FloatingOrbWindowProbe.probe(
                isEnabled: true,
                isFilePickerExempt: exemptActive,
                appIsActive: true,
                mainWindow: mainWindow
            )
            let exemptDecisionOK = exemptActive && FloatingOrbVisibilityPolicy.evaluate(probeExempt) == .visible
            endPodFilePicker()
            let exemptClearedOK = !isFilePickerExempt

            let probeDisabled = FloatingOrbWindowProbe.probe(
                isEnabled: false,
                isFilePickerExempt: false,
                appIsActive: false,
                mainWindow: mainWindow
            )
            let disabledOK = FloatingOrbVisibilityPolicy.evaluate(probeDisabled) == .hidden

            let probeBackground = FloatingOrbWindowProbe.probe(
                isEnabled: true,
                isFilePickerExempt: false,
                appIsActive: false,
                mainWindow: mainWindow
            )
            let backgroundDecision = FloatingOrbVisibilityPolicy.evaluate(probeBackground)
            let backgroundOK = !probeBackground.appIsActive
                && probeBackground.mainWindowVisible == mainWindow.isVisible
                && (probeBackground.stageManagerEnabled
                    || backgroundDecision == .visible)
            let probeSummary = "FloatingOrbWindowProbe(background): "
                + "stageManagerEnabled=\(probeBackground.stageManagerEnabled), "
                + "isFullScaleOnStage=\(probeBackground.mainWindowFullScaleOnStage), "
                + "mainWindowVisible=\(probeBackground.mainWindowVisible), "
                + "decision=\(backgroundDecision)"
            notes.append(probeSummary)
            WebsiteCaptures.log("floating-orb-stress \(probeSummary)")

            let probeNilWindow = FloatingOrbWindowProbe.probe(
                isEnabled: true,
                isFilePickerExempt: false,
                appIsActive: true,
                mainWindow: nil
            )
            let nilWindowOK = !probeNilWindow.mainWindowVisible
                && FloatingOrbVisibilityPolicy.evaluate(probeNilWindow) == .visible

            windowProbeVerified = activeMetadataOK
                && activeDecisionOK
                && exemptDecisionOK
                && exemptClearedOK
                && disabledOK
                && backgroundOK
                && nilWindowOK
            if !windowProbeVerified {
                notes.append(
                    "Real-window FloatingOrbWindowProbe check failed "
                        + "(activeMeta=\(activeMetadataOK), activeDecision=\(activeDecisionOK), "
                        + "exempt=\(exemptDecisionOK), exemptCleared=\(exemptClearedOK), "
                        + "disabled=\(disabledOK), background=\(backgroundOK), nilWindow=\(nilWindowOK))."
                )
            }
        } else {
            notes.append("No real mainWindowRef available for FloatingOrbWindowProbe verification.")
        }

        // 1. 25 visibility transitions with bounded condition polling
        var visibilityTransitions = 0
        var visibilityOK = true
        for step in 0..<25 {
            let decision: FloatingOrbVisibilityDecision = (step % 2 == 0) ? .visible : .hidden
            applyVisibilityDecision(decision)
            let expectedVisible = (decision == .visible)
            let settled = await waitUntil(timeout: .milliseconds(500)) {
                self.isOrbVisible == expectedVisible
            }
            if !settled {
                visibilityOK = false
                notes.append("Visibility mismatch at step \(step): expected \(expectedVisible), got \(isOrbVisible).")
            }
            visibilityTransitions += 1
        }
        applyVisibilityDecision(.visible)
        _ = await waitUntil(timeout: .milliseconds(500)) { self.isOrbVisible }

        // 2. 15 pod mount / rehearse send / collapse cycles + verify guarded panels & async contentView == nil
        var podMountUnmountCycles = 0
        var podUsesGuardedPanel = false
        var allCyclesMounted = true
        var contentClearedAfterHide = true
        let orbWindowCheck: NSWindow? = orbPanel
        let orbUsesGuardedPanel = orbWindowCheck is DCDisplayCycleGuardedPanel
        if !orbUsesGuardedPanel {
            notes.append("Orb panel is not DCDisplayCycleGuardedPanel.")
        }
        for cycle in 0..<15 {
            openPod(focusInput: false)
            let panelWindow: NSWindow? = podPanel
            if panelWindow is DCDisplayCycleGuardedPanel {
                podUsesGuardedPanel = true
            } else {
                podUsesGuardedPanel = false
                notes.append("Pod panel is not DCDisplayCycleGuardedPanel on cycle \(cycle).")
            }
            let mounted = await waitUntil(timeout: .seconds(1)) {
                self.podHostingView != nil
                    && (self.podPanel?.contentView?.subviews.contains(where: { $0 is FloatingOrbPodHostingView }) ?? false)
                    && self.podColumnVisibility.isShown
                    && model.isFloatingOrbPodVisible
            }
            if !mounted {
                allCyclesMounted = false
                notes.append("Pod hosting view did not mount cleanly on cycle \(cycle).")
            }

            if let threadID = activeThreadID {
                let runtime = model.runtime(for: threadID)
                let msgID = "orb-stress-\(cycle)"
                runtime.rehearseTurn("Floating orb stress prompt \(cycle)")
                runtime.rehearse(.messageDelta(id: msgID, text: "Stress reply for cycle \(cycle)."))
                runtime.rehearse(.messageCompleted(id: msgID, text: ""))
                runtime.rehearse(.turnCompleted(status: .completed, error: nil))
                _ = await waitUntil(timeout: .seconds(2)) { !runtime.isRunning }
            }

            collapsePod(force: true)
            let cleared = await waitUntil(timeout: .seconds(2)) {
                self.podPanel?.contentView == nil
                    && !self.isPodVisible
                    && !model.isFloatingOrbPodVisible
                    && !self.podColumnVisibility.isShown
            }
            if !cleared {
                contentClearedAfterHide = false
                notes.append("Pod contentView was not cleared after hide on cycle \(cycle).")
            }
            podMountUnmountCycles += 1
        }
        podUsesGuardedPanel = podUsesGuardedPanel && orbUsesGuardedPanel

        // 3. 10 thread switches
        var threadSwitchCycles = 0
        var switchOK = true
        openPod(focusInput: false)
        _ = await waitUntil(timeout: .seconds(1)) { self.isPodVisible && self.podPanel?.contentView != nil }
        let eligibleForSwitch = Array(model.floatingOrbEligibleThreads.prefix(2))
        if eligibleForSwitch.count >= 2 {
            for step in 0..<10 {
                let target = eligibleForSwitch[step % eligibleForSwitch.count]
                selectThread(target.id)
                let switched = await waitUntil(timeout: .milliseconds(500)) {
                    self.activeThreadID == target.id && model.floatingOrbThreadID == target.id
                }
                if !switched {
                    switchOK = false
                    notes.append("Thread switch mismatch at step \(step).")
                }
                threadSwitchCycles += 1
            }
        } else {
            switchOK = false
            notes.append("Insufficient eligible threads for switch cycles.")
        }

        // 4. Archive fallback & draft preservation when target draft is empty
        var archiveFallbackOK = false
        if let disposable = model.newThread(affiliation: .standalone, selectInMainWindow: false) {
            temporaryThreadIDs.append(disposable.id)
            selectThread(disposable.id)
            let probeDraft = "Preserved floating orb draft"
            model.runtime(for: disposable.id).draft.text = probeDraft
            let remainingCandidates = model.floatingOrbEligibleThreads
                .filter { $0.id != disposable.id }
                .map { thread -> FloatingOrbThreadCandidate in
                    let runtime = model.existingRuntime(for: thread.id)
                    return FloatingOrbThreadCandidate(
                        id: thread.id,
                        needsAttention: model.attentionThreadIDs.contains(thread.id) || (runtime?.needsUserAttention == true),
                        hasUnread: thread.hasUnread,
                        isRunning: model.activeTaskThreadIDs.contains(thread.id) || (runtime?.isRunning == true),
                        updatedAt: thread.updatedAt
                    )
                }
            let expectedFallbackID = FloatingOrbThreadSelector.targetThreadID(
                candidates: remainingCandidates,
                boundThreadID: nil
            )
            let previousFallbackDraft = expectedFallbackID.map { model.runtime(for: $0).draft }
            if let expectedFallbackID {
                model.runtime(for: expectedFallbackID).draft = ComposerDraft()
            }
            model.archive(disposable.id)
            refreshThreadState(autoSelectOnOpen: false)
            let switchedAway = activeThreadID != disposable.id
            let noticedArchive = fallbackNotice == .archived
            let draftPreserved: Bool = if let activeID = activeThreadID {
                model.runtime(for: activeID).draft.text == probeDraft
            } else {
                emptyDraftText == probeDraft
            }
            archiveFallbackOK = switchedAway && noticedArchive && draftPreserved && pendingRescuedDraft == nil
            if !archiveFallbackOK {
                notes.append("Archive fallback check failed (switchedAway=\(switchedAway), noticed=\(noticedArchive), draftPreserved=\(draftPreserved), pendingRescuedNil=\(pendingRescuedDraft == nil)).")
            }
            if let expectedFallbackID, let previousFallbackDraft {
                model.runtime(for: expectedFallbackID).draft = previousFallbackDraft
            } else if let activeID = activeThreadID, model.runtime(for: activeID).draft.text == probeDraft {
                model.runtime(for: activeID).draft.text = ""
            }
        } else {
            notes.append("Could not create disposable thread for archive fallback check.")
        }

        // 5. Draft collision check: target fallback already has a draft -> pendingRescuedDraft retained & restored losslessly
        var draftCollisionRescued = false
        if let collidable = model.newThread(affiliation: .standalone, selectInMainWindow: false) {
            temporaryThreadIDs.append(collidable.id)
            let originalMainSelected = model.selectedThreadID
            selectThread(collidable.id)
            let collidedDraftText = "Rescued draft on collision"
            let collidedCommand = DraftCommand(name: "plan", detail: "stress", isBuiltIn: true)
            let collidableRuntime = model.runtime(for: collidable.id)
            collidableRuntime.draft.text = collidedDraftText
            collidableRuntime.draft.command = collidedCommand

            let remainingCandidates = model.floatingOrbEligibleThreads
                .filter { $0.id != collidable.id }
                .map { thread -> FloatingOrbThreadCandidate in
                    let runtime = model.existingRuntime(for: thread.id)
                    return FloatingOrbThreadCandidate(
                        id: thread.id,
                        needsAttention: model.attentionThreadIDs.contains(thread.id) || (runtime?.needsUserAttention == true),
                        hasUnread: thread.hasUnread,
                        isRunning: model.activeTaskThreadIDs.contains(thread.id) || (runtime?.isRunning == true),
                        updatedAt: thread.updatedAt
                    )
                }
            if let expectedFallbackID = FloatingOrbThreadSelector.targetThreadID(
                candidates: remainingCandidates,
                boundThreadID: nil
            ) {
                let fallbackRuntime = model.runtime(for: expectedFallbackID)
                let savedFallbackDraft = fallbackRuntime.draft
                let existingFallbackText = "Existing fallback draft must stay intact"
                fallbackRuntime.draft = ComposerDraft(text: existingFallbackText)

                model.archive(collidable.id)
                refreshThreadState(autoSelectOnOpen: false)

                let switchedToFallback = activeThreadID == expectedFallbackID
                let fallbackUntouched = fallbackRuntime.draft.text == existingFallbackText
                let noticePreserved = fallbackNotice == .archived
                let rescuedHeld = pendingRescuedDraft?.text == collidedDraftText
                    && pendingRescuedDraft?.command == collidedCommand
                    && pendingRescuedDrafts.count == 1

                // Archiving a second Thread B whose draft fits into an empty fallback must NOT
                // wipe Thread A's pending rescued draft from pendingRescuedDrafts.
                var threadASurvivedSecondaryArchive = false
                if let emptyFallback = model.newThread(affiliation: .standalone, selectInMainWindow: false),
                   let secondary = model.newThread(affiliation: .standalone, selectInMainWindow: false) {
                    temporaryThreadIDs.append(emptyFallback.id)
                    temporaryThreadIDs.append(secondary.id)
                    model.updateThread(emptyFallback.id) {
                        $0.updatedAt = Date.now.addingTimeInterval(120)
                        $0.hasUnread = false
                    }
                    model.runtime(for: emptyFallback.id).draft = ComposerDraft()

                    selectThread(secondary.id)
                    let secondaryDraftText = "Secondary draft fitting into empty fallback"
                    model.runtime(for: secondary.id).draft.text = secondaryDraftText

                    let remainingAfterSecondary = model.floatingOrbEligibleThreads
                        .filter { $0.id != secondary.id }
                        .map { thread -> FloatingOrbThreadCandidate in
                            let runtime = model.existingRuntime(for: thread.id)
                            return FloatingOrbThreadCandidate(
                                id: thread.id,
                                needsAttention: model.attentionThreadIDs.contains(thread.id) || (runtime?.needsUserAttention == true),
                                hasUnread: thread.hasUnread,
                                isRunning: model.activeTaskThreadIDs.contains(thread.id) || (runtime?.isRunning == true),
                                updatedAt: thread.updatedAt
                            )
                        }
                    if let expectedSecondFallbackID = FloatingOrbThreadSelector.targetThreadID(
                        candidates: remainingAfterSecondary,
                        boundThreadID: nil
                    ) {
                        let secondFallbackRuntime = model.runtime(for: expectedSecondFallbackID)
                        let savedSecondFallbackDraft = (expectedSecondFallbackID == expectedFallbackID)
                            ? nil
                            : secondFallbackRuntime.draft
                        if expectedSecondFallbackID != expectedFallbackID {
                            secondFallbackRuntime.draft = ComposerDraft()
                        }

                        model.archive(secondary.id)
                        refreshThreadState(autoSelectOnOpen: false)

                        let secondSwitched = activeThreadID == expectedSecondFallbackID
                        let secondDraftMoved = secondFallbackRuntime.draft.text == secondaryDraftText
                        let firstStillHeld = pendingRescuedDraft?.text == collidedDraftText
                            && pendingRescuedDraft?.command == collidedCommand
                            && pendingRescuedDrafts.count == 1
                            && fallbackNotice == .archived
                        threadASurvivedSecondaryArchive = secondSwitched && secondDraftMoved && firstStillHeld
                        if !threadASurvivedSecondaryArchive {
                            notes.append(
                                "Secondary non-colliding archive check failed "
                                    + "(secondSwitched=\(secondSwitched), secondDraftMoved=\(secondDraftMoved), "
                                    + "firstStillHeld=\(firstStillHeld), stackCount=\(pendingRescuedDrafts.count))."
                            )
                        }
                        if let savedSecondFallbackDraft {
                            secondFallbackRuntime.draft = savedSecondFallbackDraft
                        }
                    } else {
                        notes.append("No fallback thread available for secondary archive check.")
                    }
                } else {
                    notes.append("Could not create secondary threads for rescued-draft stack check.")
                }

                restorePendingRescuedDraft()
                let restoredID = activeThreadID
                if let restoredID, restoredID != expectedFallbackID, restoredID != collidable.id {
                    temporaryThreadIDs.append(restoredID)
                }
                let restoredRuntime = restoredID.map { model.runtime(for: $0) }
                let restoredCleanly = restoredID != nil
                    && restoredID != expectedFallbackID
                    && restoredID != collidable.id
                    && restoredRuntime?.draft.text == collidedDraftText
                    && restoredRuntime?.draft.command == collidedCommand
                    && pendingRescuedDrafts.isEmpty
                    && pendingRescuedDraft == nil
                    && fallbackNotice == nil
                    && fallbackRuntime.draft.text == existingFallbackText
                    && model.selectedThreadID == originalMainSelected

                draftCollisionRescued = switchedToFallback
                    && fallbackUntouched
                    && noticePreserved
                    && rescuedHeld
                    && threadASurvivedSecondaryArchive
                    && restoredCleanly
                if !draftCollisionRescued {
                    notes.append(
                        "Draft collision rescue check failed "
                            + "(switched=\(switchedToFallback), fallbackUntouched=\(fallbackUntouched), "
                            + "notice=\(noticePreserved), rescuedHeld=\(rescuedHeld), "
                            + "survivedSecondary=\(threadASurvivedSecondaryArchive), restored=\(restoredCleanly))."
                    )
                }
                fallbackRuntime.draft = savedFallbackDraft
            } else {
                notes.append("No fallback thread available for draft collision rescue check.")
            }
        } else {
            notes.append("Could not create disposable thread for draft collision rescue check.")
        }

        // 6. Multi-display clamping & shared-edge docking check
        let leftScreen = FloatingOrbScreenInfo(
            uuid: "stress-left",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
        )
        let rightScreen = FloatingOrbScreenInfo(
            uuid: "stress-right",
            frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1440, y: 0, width: 1440, height: 875)
        )
        let disconnected = FloatingOrbGeometry.resolvedOrbOrigin(
            placement: FloatingOrbPlacement(screenUUID: "stress-gone", relX: 0.9, relY: 0.5, dockedEdge: .right),
            diameter: FloatingOrbGeometry.orbDiameter,
            screens: [leftScreen, rightScreen],
            mainScreenUUID: leftScreen.uuid
        )
        let sharedEdgeSnap = FloatingOrbGeometry.clampedOrbOrigin(
            proposedOrigin: CGPoint(x: 1436, y: 400),
            diameter: FloatingOrbGeometry.orbDiameter,
            screen: leftScreen,
            allScreens: [leftScreen, rightScreen],
            allowEdgeSnap: true
        )
        let multiScreenOK = leftScreen.visibleFrame.contains(
            CGRect(origin: disconnected.origin, size: CGSize(width: FloatingOrbGeometry.orbDiameter, height: FloatingOrbGeometry.orbDiameter))
        ) && disconnected.dockedEdge == .none && sharedEdgeSnap.dockedEdge == .none
        if !multiScreenOK {
            notes.append("Multi-screen clamp/shared-edge check failed.")
        }

        // 7. Clean deactivateFeature() teardown while pod is expanded with child popover + active pendingSendTask
        applyVisibilityDecision(.visible)
        openPod(focusInput: false)
        _ = await waitUntil(timeout: .seconds(1)) {
            self.isPodVisible && self.podPanel?.contentView != nil
        }

        let testPopover = NSPopover()
        testPopover.behavior = .semitransient
        let popoverVC = NSViewController()
        popoverVC.view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 60))
        testPopover.contentViewController = popoverVC
        if let anchorView = podPanel?.contentView {
            testPopover.show(
                relativeTo: NSRect(x: 16, y: 16, width: 20, height: 20),
                of: anchorView,
                preferredEdge: .maxY
            )
        }
        let popoverOpened = await waitUntil(timeout: .milliseconds(500)) {
            testPopover.isShown
                || (self.podPanel.map { FloatingOrbPodPanel.hasVisiblePopover(under: $0) } ?? false)
        }

        emptyDraftText = "Teardown pending empty draft"
        emptyDraftCommand = DraftCommand(name: "test", detail: "stress", isBuiltIn: true)
        pendingRescuedDrafts.append(FloatingOrbRescuedDraft(
            text: "Teardown pending rescued draft",
            attachments: [],
            command: nil
        ))
        @MainActor final class CancelProbe {
            var cancelled = false
        }
        let cancelProbe = CancelProbe()
        pendingSendTask?.cancel()
        let testPendingSendTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                cancelProbe.cancelled = true
            }
        }
        pendingSendTask = testPendingSendTask

        let capturedPodPanel = podPanel
        let capturedOrbPanel = orbPanel
        deactivateFeature()

        let teardownSettled = await waitUntil(timeout: .seconds(2)) {
            testPendingSendTask.isCancelled
                && cancelProbe.cancelled
                && self.pendingSendTask == nil
                && capturedPodPanel?.contentView == nil
                && capturedOrbPanel?.contentView == nil
                && !(capturedPodPanel?.isVisible ?? false)
                && !(capturedOrbPanel?.isVisible ?? false)
                && !(capturedPodPanel.map { FloatingOrbPodPanel.hasVisiblePopover(under: $0) } ?? false)
                && !testPopover.isShown
        }
        let cleanStateAfterDeactivate = !isFeatureActive
            && !isPodVisible
            && !isOrbVisible
            && !isPeekVisible
            && !model.isFloatingOrbPodVisible
            && model.floatingOrbThreadID == nil
            && !podColumnVisibility.isShown
            && emptyDraftText.isEmpty
            && emptyDraftAttachments.isEmpty
            && emptyDraftCommand == nil
            && pendingRescuedDrafts.isEmpty
            && pendingRescuedDraft == nil
            && fallbackNotice == nil
            && switchableThreads.isEmpty
            && podPanel == nil
            && orbPanel == nil
            && peekPanel == nil
        let cleanDeactivateVerified = popoverOpened && teardownSettled && cleanStateAfterDeactivate
        if !cleanDeactivateVerified {
            contentClearedAfterHide = contentClearedAfterHide && (capturedPodPanel?.contentView == nil)
            notes.append(
                "Clean deactivateFeature teardown failed "
                    + "(popoverOpened=\(popoverOpened), teardownSettled=\(teardownSettled), "
                    + "pendingSendCancelled=\(cancelProbe.cancelled), cleanState=\(cleanStateAfterDeactivate))."
            )
        }

        // Cleanup temporary threads and restore settings
        for id in temporaryThreadIDs where model.thread(id) != nil {
            model.delete(id)
        }
        isPreviewForced = false
        model.settings.floatingOrbScreenUUID = originalScreenUUID
        model.settings.floatingOrbRelX = originalRelX
        model.settings.floatingOrbRelY = originalRelY
        model.settings.floatingOrbDockedEdge = originalDockedEdge
        model.settings.floatingChatOrbEnabled = originalEnabled

        let passed = windowProbeVerified
            && visibilityOK
            && visibilityTransitions >= 25
            && podMountUnmountCycles >= 15
            && allCyclesMounted
            && threadSwitchCycles >= 10
            && podUsesGuardedPanel
            && contentClearedAfterHide
            && switchOK
            && archiveFallbackOK
            && draftCollisionRescued
            && multiScreenOK
            && cleanDeactivateVerified

        if passed {
            notes.append("All floating orb stress assertions passed.")
        }

        return FloatingOrbStressReport(
            passed: passed,
            visibilityTransitions: visibilityTransitions,
            podMountUnmountCycles: podMountUnmountCycles,
            threadSwitchCycles: threadSwitchCycles,
            podUsesGuardedPanel: podUsesGuardedPanel,
            contentClearedAfterHide: contentClearedAfterHide,
            windowProbeVerified: windowProbeVerified,
            draftCollisionRescued: draftCollisionRescued,
            cleanDeactivateVerified: cleanDeactivateVerified,
            notes: notes
        )
    }
}
#endif
