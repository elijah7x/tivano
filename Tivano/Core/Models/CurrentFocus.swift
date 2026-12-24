import Foundation

/// Rolling 24-hour selection and expiry math for the sidebar's Current focus view.
enum CurrentFocus {
    static let window: TimeInterval = 24 * 60 * 60

    struct Entry: Sendable, Equatable {
        let id: UUID
        let isArchived: Bool
        let isHelper: Bool
        let isInPanel: Bool
        let isHydraHead: Bool
        let updatedAt: Date
        let createdAt: Date
    }

    static func isEligible(_ entry: Entry) -> Bool {
        !entry.isArchived && !entry.isHelper && !entry.isInPanel && !entry.isHydraHead
    }

    static func isWithinWindow(updatedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(updatedAt) <= window
    }

    static func hasExpired(_ nextExpiry: Date?, at now: Date) -> Bool {
        nextExpiry.map { now > $0 } ?? false
    }

    static func sleepInterval(until nextExpiry: Date?, now: Date, leeway: TimeInterval = 0.25) -> TimeInterval? {
        nextExpiry.map { max($0.timeIntervalSince(now), 0) + leeway }
    }

    static func select<Item>(
        from items: [Item],
        now: Date,
        retainedIDs: Set<UUID> = [],
        entry: (Item) -> Entry
    ) -> (items: [Item], nextExpiry: Date?) {
        var matched: [(item: Item, entry: Entry)] = []
        matched.reserveCapacity(min(items.count, 64))
        var earliestExpiringUpdatedAt: Date?

        for item in items {
            let e = entry(item)
            guard isEligible(e) else { continue }
            let isRetained = retainedIDs.contains(e.id)
            guard isRetained || isWithinWindow(updatedAt: e.updatedAt, now: now) else { continue }
            matched.append((item, e))
            if !isRetained {
                if let earliest = earliestExpiringUpdatedAt {
                    if e.updatedAt < earliest {
                        earliestExpiringUpdatedAt = e.updatedAt
                    }
                } else {
                    earliestExpiringUpdatedAt = e.updatedAt
                }
            }
        }

        matched.sort { lhs, rhs in
            if lhs.entry.updatedAt != rhs.entry.updatedAt {
                return lhs.entry.updatedAt > rhs.entry.updatedAt
            }
            if lhs.entry.createdAt != rhs.entry.createdAt {
                return lhs.entry.createdAt > rhs.entry.createdAt
            }
            return lhs.entry.id.uuidString < rhs.entry.id.uuidString
        }

        let nextExpiry = earliestExpiringUpdatedAt?.addingTimeInterval(window)
        return (items: matched.map(\.item), nextExpiry: nextExpiry)
    }
}
