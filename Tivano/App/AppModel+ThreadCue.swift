import Foundation

/// View-ready state for a thread's conversation cue (sidebar hover card and chat header badge).
struct ThreadCuePresentation: Equatable {
    var cue: ThreadCue?
    var liveStatus: String?
    var refreshNote: String? = nil
    var staleTurnCount: Int
    var finishedTurnCount: Int
    var isRefreshing: Bool
    var isActivelyWorking: Bool
    var hasSidebarPreview: Bool { cue != nil || liveStatus != nil }
}

/// Bounds concurrent one-shot CLI cue generations to a small FIFO pool so background
/// updates never starve user sessions, and drops cancelled waiters without taking a slot.
@MainActor
final class CueGenerationGate {
    @MainActor
    private final class Waiter {
        var continuation: CheckedContinuation<Bool, Never>?
        var cancelled = false
        var finished = false
    }

    let limit: Int
    private(set) var activeCount = 0
    private var waiters: [Waiter] = []

    init(limit: Int = 2) {
        self.limit = max(1, limit)
    }

    @discardableResult
    func withCueGenerationSlot<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return try await operation()
    }

    private func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if activeCount < limit {
            activeCount += 1
            return true
        }
        let waiter = Waiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if waiter.cancelled || Task.isCancelled {
                    waiter.finished = true
                    continuation.resume(returning: false)
                    return
                }
                if activeCount < limit {
                    waiter.finished = true
                    activeCount += 1
                    continuation.resume(returning: true)
                    return
                }
                waiter.continuation = continuation
                waiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(waiter)
            }
        }
    }

    private func cancelWaiter(_ waiter: Waiter) {
        guard !waiter.finished else { return }
        waiter.cancelled = true
        waiter.finished = true
        if let index = waiters.firstIndex(where: { $0 === waiter }) {
            waiters.remove(at: index)
        }
        if let continuation = waiter.continuation {
            waiter.continuation = nil
            continuation.resume(returning: false)
        }
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            guard !next.finished, !next.cancelled, let continuation = next.continuation else { continue }
            next.finished = true
            next.continuation = nil
            continuation.resume(returning: true)
            return
        }
        activeCount = max(0, activeCount - 1)
    }
}

extension AppModel {
    func cuePresentation(for threadID: UUID) -> ThreadCuePresentation {
        let runtime = existingRuntime(for: threadID)
        let validCue: ThreadCue?
        let finishedTurnCount: Int
        let lastTurnStatus: TurnStatus?
        let threadStatus = thread(threadID)?.lastStatus
        if let runtime, !runtime.isLoadingHistory {
            validCue = runtime.validThreadCue
            finishedTurnCount = runtime.finishedTurnCountForCue
            lastTurnStatus = (threadStatus == .failed || threadStatus == .interrupted)
                ? threadStatus
                : (runtime.turns.last?.status ?? threadStatus)
        } else {
            let snapshot = cueSnapshots[threadID]
            validCue = snapshot?.cue
            finishedTurnCount = snapshot?.finishedTurnCount ?? 0
            lastTurnStatus = (threadStatus == .failed || threadStatus == .interrupted)
                ? threadStatus
                : (snapshot?.lastTurnStatus ?? threadStatus)
        }

        let liveStatus: String?
        let isActivelyWorking: Bool
        if runtime?.approvals.isEmpty == false {
            liveStatus = Chrome.localized("Waiting for your approval")
            isActivelyWorking = true
        } else if runtime?.needsUserAnswer == true {
            liveStatus = Chrome.localized("Waiting for your answer")
            isActivelyWorking = true
        } else if runningHydraHeads(of: threadID) > 0 || runtime?.hasWorkingHelpers == true {
            let heads = panelHeads(of: threadID)
            let total = heads.count
            let done = heads.count { $0.hydra?.status.isFinished == true }
            if total > 1 {
                liveStatus = String(
                    format: Chrome.localized("Sub-agents running (%1$lld/%2$lld finished)"),
                    Int64(done),
                    Int64(total)
                )
            } else {
                liveStatus = Chrome.localized("Sub-agent working")
            }
            isActivelyWorking = true
        } else if runtime?.hydraReviewRunning != nil {
            liveStatus = Chrome.localized("Independent review in progress")
            isActivelyWorking = true
        } else if runtime?.isHydraMerging == true {
            liveStatus = Chrome.localized("Merging sub-agent changes")
            isActivelyWorking = true
        } else if runtime?.isRunning == true {
            liveStatus = Chrome.localized("Running current turn")
            isActivelyWorking = true
        } else if let bg = runtime?.backgroundTasks.count, bg > 0 {
            liveStatus = bg == 1
                ? Chrome.localized("1 background task running")
                : String(format: Chrome.localized("%lld background tasks running"), Int64(bg))
            isActivelyWorking = true
        } else if runtime?.isWaitingForLimit == true {
            liveStatus = Chrome.localized("Paused for usage limit")
            isActivelyWorking = true
        } else {
            switch lastTurnStatus {
            case .interrupted:
                liveStatus = Chrome.localized("Latest turn was stopped")
                isActivelyWorking = false
            case .failed:
                liveStatus = Chrome.localized("Latest turn stopped with an error")
                isActivelyWorking = false
            default:
                liveStatus = nil
                isActivelyWorking = false
            }
        }

        let staleTurnCount = validCue.map { max(0, finishedTurnCount - $0.turnCount) } ?? 0
        return ThreadCuePresentation(
            cue: validCue,
            liveStatus: liveStatus,
            refreshNote: runtime?.cueRefreshError,
            staleTurnCount: staleTurnCount,
            finishedTurnCount: finishedTurnCount,
            isRefreshing: runtime?.isGeneratingCue == true,
            isActivelyWorking: isActivelyWorking
        )
    }

    func observeThreadCuesEnabled() {
        withObservationTracking {
            _ = settings.isThreadCuesEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.settings.isThreadCuesEnabled {
                    self.cancelAllThreadCueTasks()
                }
                self.observeThreadCuesEnabled()
            }
        }
    }

    func warmThreadCue(_ threadID: UUID) async {
        guard thread(threadID)?.isHelper != true else { return }
        if let runtime = existingRuntime(for: threadID), !runtime.isLoadingHistory {
            noteThreadCueSnapshot(
                threadID,
                cue: runtime.validThreadCue,
                finishedTurnCount: runtime.finishedTurnCountForCue,
                lastTurnStatus: runtime.turns.last?.status
            )
            return
        }
        if cueSnapshots[threadID] != nil { return }
        if let existing = cueWarmTasks[threadID] {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                Storage.readThreadCueSnapshot(threadID)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.cueWarmTasks[threadID] = nil
            if let runtime = self.existingRuntime(for: threadID), !runtime.isLoadingHistory {
                self.noteThreadCueSnapshot(
                    threadID,
                    cue: runtime.validThreadCue,
                    finishedTurnCount: runtime.finishedTurnCountForCue,
                    lastTurnStatus: runtime.turns.last?.status
                )
                return
            }
            guard self.cueSnapshots[threadID] == nil else { return }
            guard self.thread(threadID)?.isArchived != true else { return }
            self.cueSnapshots[threadID] = snapshot ?? ThreadCueSnapshot(
                cue: nil,
                finishedTurnCount: 0,
                lastTurnStatus: nil
            )
        }
        cueWarmTasks[threadID] = task
        await task.value
    }

    func refreshThreadCue(_ threadID: UUID) {
        guard settings.isThreadCuesEnabled,
              let thread = thread(threadID),
              !thread.isArchived,
              !thread.isHelper,
              !thread.isHydraHead else { return }
        runtime(for: threadID).requestManualThreadCueRefresh()
    }

    func noteThreadCueSnapshot(
        _ threadID: UUID,
        cue: ThreadCue?,
        finishedTurnCount: Int,
        lastTurnStatus: TurnStatus?
    ) {
        if let current = cueSnapshots[threadID],
           current.cue == cue,
           current.finishedTurnCount == finishedTurnCount,
           current.lastTurnStatus == lastTurnStatus {
            return
        }
        cueSnapshots[threadID] = ThreadCueSnapshot(
            cue: cue,
            finishedTurnCount: finishedTurnCount,
            lastTurnStatus: lastTurnStatus
        )
    }

    func clearThreadCueSnapshot(_ threadID: UUID) {
        SidebarCuePeekController.shared.hide(for: threadID)
        existingRuntime(for: threadID)?.cancelPendingThreadCue()
        cueWarmTasks.removeValue(forKey: threadID)?.cancel()
        cueSnapshots.removeValue(forKey: threadID)
    }

    func cancelAllThreadCueTasks() {
        SidebarCuePeekController.shared.interruptAndHide()
        for (_, task) in cueWarmTasks {
            task.cancel()
        }
        cueWarmTasks.removeAll()
        for runtime in runtimes.values {
            runtime.cancelPendingThreadCue()
        }
    }
}
