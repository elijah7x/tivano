import Foundation
import Observation

/// Owns the coalesced global weather snapshot for the app's single `AppModel`
/// (`WindowManager.shared.model`). Views read only the stored `snapshot` (or the
/// direct `DEBUG` preview override), never running the thread/runtime scan inside
/// a SwiftUI `body`. Recomputations run inside `withObservationTracking` on a
/// scheduled main-actor task, coalesced to at most once per 100 ms, and pause
/// whenever no weather consumer is shown.
@MainActor
@Observable
final class GlobalWeatherCenter {
    static let shared = GlobalWeatherCenter()
    static let coalesceInterval: Duration = .milliseconds(100)

    private(set) var snapshot: HeroWeatherSnapshot = .idle

    @ObservationIgnored private var model: AppModel?
    @ObservationIgnored private var interestedConsumers: Set<UUID> = []
    @ObservationIgnored private var isDirty = true
    @ObservationIgnored private var isObserving = false
    @ObservationIgnored private var lastRecompute: ContinuousClock.Instant?
    @ObservationIgnored private var recomputeTask: Task<Void, Never>?
    @ObservationIgnored private var observationGeneration: UInt64 = 0

    init() {}

    static var forcedPreviewSnapshot: HeroWeatherSnapshot? {
        #if DEBUG
        guard let forced = WeatherPreview.shared.weather else { return nil }
        return previewSnapshot(for: forced)
        #else
        return nil
        #endif
    }

    var displaySnapshot: HeroWeatherSnapshot {
        #if DEBUG
        if let forced = Self.forcedPreviewSnapshot {
            return forced
        }
        #endif
        return snapshot
    }

    func setInterest(id: UUID, active: Bool, model: AppModel) {
        self.model = model
        if active {
            let hadInterest = !interestedConsumers.isEmpty
            interestedConsumers.insert(id)
            if !hadInterest {
                if isDirty || !isObserving {
                    cancelScheduledRecompute()
                    recomputeNow()
                }
            } else if (isDirty || !isObserving), recomputeTask == nil {
                scheduleRecompute()
            }
        } else {
            interestedConsumers.remove(id)
            if interestedConsumers.isEmpty {
                cancelScheduledRecompute()
            }
        }
    }

    private func handleObservedChange(generation: UInt64) {
        guard generation == observationGeneration else { return }
        isObserving = false
        isDirty = true
        guard !interestedConsumers.isEmpty else { return }
        scheduleRecompute()
    }

    private func scheduleRecompute() {
        guard recomputeTask == nil else { return }
        let deadline = lastRecompute?.advanced(by: Self.coalesceInterval)
        recomputeTask = Task { @MainActor [weak self] in
            if let deadline {
                let now = ContinuousClock.now
                if now < deadline {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.recomputeTask = nil
            guard !self.interestedConsumers.isEmpty else { return }
            self.recomputeNow()
        }
    }

    private func cancelScheduledRecompute() {
        recomputeTask?.cancel()
        recomputeTask = nil
    }

    private func recomputeNow() {
        guard let model else { return }
        observationGeneration &+= 1
        let generation = observationGeneration
        isObserving = true
        isDirty = false
        lastRecompute = ContinuousClock.now
        let next = withObservationTracking {
            model.computeGlobalWeatherSnapshot()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleObservedChange(generation: generation)
            }
        }
        if snapshot != next {
            snapshot = next
        }
    }

    #if DEBUG
    static func previewSnapshot(for forced: HeroWeather) -> HeroWeatherSnapshot {
        let counts: (failed: Int, awaiting: Int, done: Int) = switch forced {
        case .idle: (0, 0, 0)
        case .failed(let count): (count, 0, 0)
        case .awaiting(let count): (0, count, 0)
        case .done(let count): (0, 0, count)
        }
        return HeroWeatherSnapshot(
            weather: forced,
            hasRunningWork: false,
            failed: counts.failed,
            awaiting: counts.awaiting,
            done: counts.done
        )
    }
    #endif
}

extension AppModel {
    var globalWeather: HeroWeather {
        globalWeatherSnapshot.weather
    }

    var globalWeatherSnapshot: HeroWeatherSnapshot {
        #if DEBUG
        if let forced = GlobalWeatherCenter.forcedPreviewSnapshot {
            return forced
        }
        #endif
        return computeGlobalWeatherSnapshot()
    }

    func computeGlobalWeatherSnapshot() -> HeroWeatherSnapshot {
        let shelvedProjectIDs: Set<UUID> = Set(projects.lazy.filter(\.isShelved).map(\.id))
        // The parents with a helper still at work, in one pass over the library:
        // asking `hasWorkingHelpers` per thread walks each thread's children again.
        // Helpers sit in a panel, not the sidebar, so a decision one waits on counts for its parent.
        var workingParents = Set<UUID>()
        var approvalParents = Set<UUID>()
        var questionParents = Set<UUID>()
        for thread in threadsUnobserved {
            guard !thread.isArchived,
                  let parent: UUID = thread.parentThreadID,
                  let runtime = existingRuntime(for: thread.id) else { continue }
            if runtime.isRunning || !runtime.backgroundTasks.isEmpty { workingParents.insert(parent) }
            if !runtime.approvals.isEmpty { approvalParents.insert(parent) }
            if !runtime.questions.isEmpty { questionParents.insert(parent) }
        }
        let visibleThreads = threads.lazy.filter { thread -> Bool in
            if thread.isArchived || thread.isHydraHead || thread.isInPanel || thread.workspaceRef != nil {
                return false
            }
            if let projectID: UUID = thread.projectID {
                return !shelvedProjectIDs.contains(projectID)
            }
            return true
        }
        let statuses = visibleThreads.map { thread -> ThreadActivityStatus in
            let runtime = self.existingRuntime(for: thread.id)
            let lastStatus: TurnStatus? = thread.unreadStatus ?? thread.lastStatus
            let hasApprovals: Bool
            let runtimeNeedsAnswer: Bool
            let isRunning: Bool
            let hasBackgroundTasks: Bool
            let isWaitingForLimit: Bool
            if let runtime {
                hasApprovals = !runtime.approvals.isEmpty
                runtimeNeedsAnswer = runtime.needsUserAnswer
                isRunning = runtime.isRunning
                hasBackgroundTasks = !runtime.backgroundTasks.isEmpty
                isWaitingForLimit = runtime.isWaitingForLimit
            } else {
                hasApprovals = false
                runtimeNeedsAnswer = false
                isRunning = false
                hasBackgroundTasks = false
                isWaitingForLimit = false
            }
            let needsApproval: Bool = hasApprovals || approvalParents.contains(thread.id)
            let needsAnswer: Bool = runtimeNeedsAnswer || questionParents.contains(thread.id)
            let hasWorkingParent: Bool = workingParents.contains(thread.id)
            let isRuntimeWorking: Bool = isRunning || hasBackgroundTasks || isWaitingForLimit
            let isWorking: Bool = isRuntimeWorking || hasWorkingParent
            return ThreadActivityStatus.resolve(
                lastStatus: lastStatus,
                hasUnread: thread.hasUnread,
                needsApproval: needsApproval,
                needsAnswer: needsAnswer,
                isWorking: isWorking
            )
        }
        return HeroWeather.resolveSnapshot(statuses)
    }
}
