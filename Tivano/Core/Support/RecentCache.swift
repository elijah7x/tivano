import Foundation

/// A two-generation cache (`current` and `previous`) that rotates on capacity and promotes
/// hits back into `current`.
///
/// Because two generations coexist, entry count can reach up to `2 * limit` across `current`
/// and `previous` when `costLimit` is not binding (for example count-only caches with the
/// default `costLimit == .max`). Even when `costLimit` is finite, callers budgeting memory
/// should account for both generations rather than assuming a single generation's cap.
struct RecentCache<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
    }

    private var current: [Key: Entry] = [:]
    private var previous: [Key: Entry] = [:]
    private var currentCost = 0
    private var previousCost = 0
    private let limit: Int
    private let costLimit: Int
    private let entryCostLimit: Int

    init(limit: Int, costLimit: Int = .max, entryCostLimit: Int = .max) {
        self.limit = max(1, limit)
        self.costLimit = max(0, costLimit)
        self.entryCostLimit = max(0, entryCostLimit)
        current.reserveCapacity(self.limit)
    }

    mutating func value(for key: Key) -> Value? {
        if let hit = current[key] { return hit.value }
        guard let hit = previous.removeValue(forKey: key) else { return nil }
        previousCost -= hit.cost
        insert(hit.value, for: key, cost: hit.cost)
        return hit.value
    }

    func contains(_ key: Key) -> Bool {
        current[key] != nil || previous[key] != nil
    }

    @discardableResult
    mutating func removeValue(for key: Key) -> Value? {
        let currentEntry = current.removeValue(forKey: key)
        let previousEntry = previous.removeValue(forKey: key)
        currentCost -= currentEntry?.cost ?? 0
        previousCost -= previousEntry?.cost ?? 0
        return currentEntry?.value ?? previousEntry?.value
    }

    mutating func insert(_ value: Value, for key: Key, cost: Int = 1) {
        removeValue(for: key)
        let cost = max(0, cost)
        guard cost <= min(costLimit, entryCostLimit) else { return }
        if current.count >= limit || currentCost > costLimit - cost {
            previous = current
            previousCost = currentCost
            current = [:]
            current.reserveCapacity(limit)
            currentCost = 0
        }
        if previousCost > costLimit - currentCost - cost {
            previous.removeAll(keepingCapacity: true)
            previousCost = 0
        }
        current[key] = Entry(value: value, cost: cost)
        currentCost += cost
    }

    /// Drops only the older generation (`previous`), leaving the active generation untouched.
    mutating func dropOlderGeneration() {
        previous.removeAll(keepingCapacity: false)
        previousCost = 0
    }
}
