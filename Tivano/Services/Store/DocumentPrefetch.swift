import Foundation
import Synchronization

final class DocumentPrefetch: Sendable {
    static let shared = DocumentPrefetch()
    static let costMultiplier = 3
    static let defaultUnusedLifetime: TimeInterval = 60

    private struct Request {
        let id: UUID
        let token = UUID()
    }

    private struct CachedEntry {
        let document: ThreadDocument
        let expiresAt: TimeInterval
    }

    private struct ObserverBox: @unchecked Sendable {
        var token: (any NSObjectProtocol)?
    }

    private struct State {
        var ready: RecentCache<UUID, CachedEntry>
        var expiry: [UUID: TimeInterval] = [:]
        var expiryTask: Task<Void, Never>?
        var nextExpiryAt: TimeInterval?
        var pending: [UUID: UUID] = [:]
        var queue: [Request] = []
        var worker: Task<Void, Never>?
    }

    private let state: Mutex<State>
    private let limit: Int
    private let costLimit: Int
    private let pendingLimit: Int
    private let unusedLifetime: TimeInterval
    private let load: @Sendable (UUID) -> (document: ThreadDocument, cost: Int)?
    private let memoryPressureObserver = Mutex(ObserverBox())

    init(
        limit: Int = 12,
        costLimit: Int = 16 * 1_024 * 1_024,
        pendingLimit: Int = 24,
        unusedLifetime: TimeInterval = DocumentPrefetch.defaultUnusedLifetime,
        load: @escaping @Sendable (UUID) -> (document: ThreadDocument, cost: Int)? = Storage.readRecentDocument
    ) {
        self.limit = limit
        self.costLimit = costLimit
        self.pendingLimit = max(1, pendingLimit)
        self.unusedLifetime = max(0, unusedLifetime)
        self.load = load
        state = Mutex(State(ready: RecentCache(limit: limit, costLimit: costLimit)))
        let observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("TivanoMemoryPressure"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearReady()
        }
        memoryPressureObserver.withLock { $0.token = observer }
    }

    deinit {
        if let observer = memoryPressureObserver.withLock({ box -> (any NSObjectProtocol)? in
            let current = box.token
            box.token = nil
            return current
        }) {
            NotificationCenter.default.removeObserver(observer)
        }
        state.withLock { state in
            state.expiryTask?.cancel()
            state.expiryTask = nil
            state.worker?.cancel()
            state.worker = nil
        }
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private static func chargedCost(for rawCost: Int) -> Int {
        let clamped = max(0, rawCost)
        let (product, overflow) = clamped.multipliedReportingOverflow(by: costMultiplier)
        return overflow ? .max : max(64, product)
    }

    private func pruneExpiredLocked(_ state: inout State, now: TimeInterval) {
        var toRemove: [UUID] = []
        for (id, deadline) in state.expiry {
            if deadline <= now || !state.ready.contains(id) {
                toRemove.append(id)
            }
        }
        for id in toRemove {
            state.expiry.removeValue(forKey: id)
            _ = state.ready.removeValue(for: id)
        }
    }

    private func scheduleExpiryLocked(_ state: inout State, now: TimeInterval) {
        guard let earliest = state.expiry.values.min() else {
            state.expiryTask?.cancel()
            state.expiryTask = nil
            state.nextExpiryAt = nil
            return
        }
        if state.expiryTask != nil, let scheduled = state.nextExpiryAt, scheduled <= earliest + 0.05 {
            return
        }
        state.expiryTask?.cancel()
        state.nextExpiryAt = earliest
        let delay = max(0, earliest - now)
        state.expiryTask = Task.detached(priority: .utility) { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, let self else { return }
            self.expireAndReschedule()
        }
    }

    private func expireAndReschedule() {
        let current = Self.now()
        state.withLock { state in
            state.expiryTask = nil
            state.nextExpiryAt = nil
            pruneExpiredLocked(&state, now: current)
            scheduleExpiryLocked(&state, now: current)
        }
    }

    private func clearReady() {
        state.withLock { state in
            state.ready = RecentCache(limit: limit, costLimit: costLimit)
            state.expiry.removeAll(keepingCapacity: false)
            state.expiryTask?.cancel()
            state.expiryTask = nil
            state.nextExpiryAt = nil
        }
    }

    /// Queues documents to decode. `urgent` ones go to the front, ahead of what launch
    /// queued: they are the rows beside the selection and under the pointer, which the next
    /// click is likely to open, while launch's dozen can wait their turn.
    @discardableResult
    func warm(_ ids: [UUID], urgent: Bool = false) -> Task<Void, Never>? {
        let current = Self.now()
        return state.withLock { state -> Task<Void, Never>? in
            pruneExpiredLocked(&state, now: current)
            scheduleExpiryLocked(&state, now: current)
            for id in ids.reversed() where urgent {
                guard !state.ready.contains(id), let index = state.queue.firstIndex(where: { $0.id == id }) else { continue }
                state.queue.insert(state.queue.remove(at: index), at: 0)
            }
            for id in ids {
                guard !state.ready.contains(id), state.pending[id] == nil else { continue }
                guard state.queue.count < pendingLimit else { break }
                let request = Request(id: id)
                if urgent { state.queue.insert(request, at: 0) } else { state.queue.append(request) }
                state.pending[id] = request.token
            }
            guard state.worker == nil, !state.queue.isEmpty else { return state.worker }
            let task = Task.detached(priority: .utility) { [self] in
                while let request = next() {
                    let result = load(request.id)
                    let landed = Self.now()
                    self.state.withLock { state in
                        guard state.pending[request.id] == request.token else { return }
                        state.pending[request.id] = nil
                        if let result, !Task.isCancelled {
                            let deadline = landed + self.unusedLifetime
                            let cost = Self.chargedCost(for: result.cost)
                            state.ready.insert(CachedEntry(document: result.document, expiresAt: deadline), for: request.id, cost: cost)
                            if state.ready.contains(request.id) {
                                state.expiry[request.id] = deadline
                            } else {
                                state.expiry.removeValue(forKey: request.id)
                            }
                            self.pruneExpiredLocked(&state, now: landed)
                            self.scheduleExpiryLocked(&state, now: landed)
                        }
                    }
                }
            }
            state.worker = task
            return task
        }
    }

    private func next() -> Request? {
        state.withLock { state in
            if Task.isCancelled {
                state.queue.removeAll(keepingCapacity: true)
                state.pending.removeAll(keepingCapacity: true)
            }
            guard !state.queue.isEmpty else {
                state.worker = nil
                return nil
            }
            return state.queue.removeFirst()
        }
    }

    func take(_ id: UUID) -> ThreadDocument? {
        let current = Self.now()
        return state.withLock { state in
            pruneExpiredLocked(&state, now: current)
            state.pending[id] = nil
            state.queue.removeAll { $0.id == id }
            state.expiry.removeValue(forKey: id)
            let entry = state.ready.removeValue(for: id)
            scheduleExpiryLocked(&state, now: current)
            guard let entry, entry.expiresAt > current else { return nil }
            return entry.document
        }
    }

    func forget(_ id: UUID) {
        _ = take(id)
    }
}
