import Foundation
import Observation

@MainActor @Observable
final class TokenUsageModel {
    static let autoRefreshInterval: TimeInterval = 15 * 60

    enum Phase: Equatable {
        case idle
        case fetching
        case failed(TokenUsageFetchError)
    }

    private(set) var status: TokenTakenStatus = .notInstalled
    private(set) var snapshot: TokenUsageSnapshot?
    private(set) var phase: Phase = .idle
    var scope: TokenUsageScope = .all {
        didSet {
            guard scope != oldValue else { return }
            // A scope change invalidates an in-flight request without starting another.
            generation += 1
            fetchTask?.cancel()
            fetchTask = nil
            lastRefreshAttemptAt = nil
            phase = .idle
        }
    }
    var rangePreset = 30 {
        didSet { updateRange() }
    }
    var brush: ClosedRange<Int>? {
        didSet { updateRange() }
    }
    private(set) var refreshToken = 0
    private(set) var isSaved = false
    private(set) var days: [TokenUsageDay] = []
    private(set) var rangeRows: [TokenUsageRow] = []

    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timeZone: @Sendable () -> TimeZone
    @ObservationIgnored private var lastRefreshAttemptAt: Date? = nil
    @ObservationIgnored private var loadedCache = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?

    init(
        now: @escaping @Sendable () -> Date = Date.init,
        timeZone: @escaping @Sendable () -> TimeZone = { TimeZone.current }
    ) {
        self.now = now
        self.timeZone = timeZone
    }

    var isFetching: Bool {
        if case .fetching = phase { return true }
        return false
    }

    var resolvedBrush: ClosedRange<Int>? {
        guard !days.isEmpty else { return nil }
        let last = days.count - 1
        guard let brush else { return max(0, days.count - rangePreset)...last }
        let lower = min(max(0, brush.lowerBound), last)
        return lower...min(max(lower, brush.upperBound), last)
    }

    static func isSnapshotStale(_ snapshot: TokenUsageSnapshot, now: Date, timeZone: TimeZone) -> Bool {
        if now.timeIntervalSince(snapshot.fetchedAt) >= autoRefreshInterval {
            return true
        }
        return DayFormatterCache.shared.withFormatter(for: timeZone) { calendar, formatter in
            let todayDay = formatter.string(from: now)
            return !calendar.isDate(snapshot.fetchedAt, inSameDayAs: now)
                || snapshot.to != todayDay
        }
    }

    func shouldAutoRefresh(now: Date? = nil, timeZone: TimeZone? = nil) -> Bool {
        guard !isFetching, case .installed = status else { return false }
        let currentNow = now ?? self.now()
        let currentTimeZone = timeZone ?? self.timeZone()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = currentTimeZone
        if let lastAttempt = lastRefreshAttemptAt,
           currentNow.timeIntervalSince(lastAttempt) < Self.autoRefreshInterval,
           calendar.isDate(lastAttempt, inSameDayAs: currentNow) {
            return false
        }
        if let snapshot {
            return Self.isSnapshotStale(snapshot, now: currentNow, timeZone: currentTimeZone)
        }
        return true
    }

    func onAppear() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.performLoadCacheIfNeeded()
            guard !Task.isCancelled else { return }
            self.loadTask = nil
            if self.shouldAutoRefresh() {
                self.refresh()
            }
        }
    }

    /// Detects the source and loads the saved snapshot once, without fetching.
    func loadCacheIfNeeded() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.performLoadCacheIfNeeded()
            guard !Task.isCancelled else { return }
            self.loadTask = nil
        }
    }

    private func performLoadCacheIfNeeded() async {
        let detected = await TokenTakenSource.detect()
        guard !Task.isCancelled else { return }
        status = detected
        // The feature requires Token Taken: hide saved usage while it is absent; the cache file stays for a reinstall.
        guard case .installed = status else {
            clearForMissingSource()
            return
        }
        if !loadedCache {
            let requestGeneration = generation
            let saved = await TokenUsageCache.load()
            guard !Task.isCancelled else { return }
            guard !loadedCache else { return }
            loadedCache = true
            if let saved, snapshot == nil, generation == requestGeneration {
                scope = saved.scope
                replaceSnapshot(saved)
                isSaved = true
            }
        }
    }

    /// Hides saved usage while Token Taken is absent and drops any fetch in flight; the
    /// cache file stays for a reinstall.
    private func clearForMissingSource() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        fetchTask?.cancel()
        fetchTask = nil
        lastRefreshAttemptAt = nil
        phase = .idle
        snapshot = nil
        isSaved = false
        days = []
        brush = nil
        loadedCache = false
        updateRange()
    }

    func refresh() {
        loadTask?.cancel()
        loadTask = nil
        generation += 1
        let request = generation
        fetchTask?.cancel()
        lastRefreshAttemptAt = now()
        let requestedScope = scope
        let timeZone = self.timeZone()
        phase = .fetching
        fetchTask = Task { [weak self] in
            let detected = await TokenTakenSource.detect()
            let canProceed: Bool
            if let self, self.generation == request, !Task.isCancelled {
                self.status = detected
                if case .installed = self.status {
                    canProceed = true
                } else {
                    self.clearForMissingSource()
                    canProceed = false
                }
            } else {
                canProceed = false
            }
            guard canProceed else { return }
            do {
                let result = try await TokenTakenSource.fetch(
                    lastDays: 365, timeZone: timeZone, scope: requestedScope
                )
                // A scope change during the fetch keeps the result; the snapshot records its own scope.
                let shouldSave: Bool
                if let self, self.generation == request, !Task.isCancelled {
                    self.replaceSnapshot(result)
                    self.loadedCache = true
                    shouldSave = true
                } else {
                    shouldSave = false
                }
                guard shouldSave else { return }
                let saved: Bool
                do {
                    try await TokenUsageCache.save(result)
                    saved = true
                } catch {
                    saved = false
                }
                guard let self, self.generation == request, !Task.isCancelled else { return }
                self.isSaved = saved
                self.refreshToken += 1
                self.phase = .idle
                self.fetchTask = nil
            } catch {
                guard self?.generation == request else { return }
                // Removed while the export ran: show the missing source, not the old charts.
                let currentStatus = await TokenTakenSource.detect()
                guard let self, self.generation == request else { return }
                self.status = currentStatus
                guard case .installed = self.status else {
                    self.clearForMissingSource()
                    return
                }
                let failure = error as? TokenUsageFetchError
                    ?? (error is CancellationError ? .cancelled : .other(error.localizedDescription))
                self.phase = .failed(failure)
                self.fetchTask = nil
            }
        }
    }

    func setPreset(_ days: Int) {
        guard [7, 30, 90, 365].contains(days) else { return }
        rangePreset = days
        brush = nil
    }

    private func replaceSnapshot(_ value: TokenUsageSnapshot) {
        // Preserve a manually brushed calendar span when the fetched window advances.
        let previousDates = brush.flatMap { _ in
            resolvedBrush.map { (days[$0.lowerBound].day, days[$0.upperBound].day) }
        }
        snapshot = value
        days = value.days()
        if let (from, to) = previousDates,
           let lower = days.firstIndex(where: { $0.day >= from }),
           let upper = days.lastIndex(where: { $0.day <= to }), lower <= upper {
            brush = lower...upper
        } else {
            brush = nil
        }
        updateRange()
    }

    private func updateRange() {
        if let snapshot, let range = resolvedBrush {
            rangeRows = snapshot.rows(from: days[range.lowerBound].day, through: days[range.upperBound].day)
        } else {
            rangeRows = []
        }
    }
}
