import Foundation

extension ThreadRuntime {
    /// How many runtimes are streaming onto the screen right now, so a head's flushes
    /// slow down as more heads talk at once. One head flushes at its own pace; with N
    /// heads streaming, each waits about N times `headFlushBudget`, which keeps the
    /// whole team to roughly one panel re-layout every `headFlushBudget` regardless of
    /// how many heads went out. A runtime that has not flushed for two seconds no longer
    /// counts, so a head that went quiet stops slowing the others.
    @MainActor
    final class StreamLoad {
        static let shared = StreamLoad()
        /// The interval the whole team of heads shares, in milliseconds.
        private static let headFlushBudget = 70
        private static let stale: Duration = .seconds(2)
        private static let cleanupInterval: Duration = .milliseconds(250)
        private static let delayCacheInterval: Duration = .milliseconds(100)
        private var lastSeen: [ObjectIdentifier: ContinuousClock.Instant] = [:]
        private var lastCleanupAt: ContinuousClock.Instant = .now
        private var cachedHeadFlushDelay: (value: Int, expiresAt: ContinuousClock.Instant)?

        func noteStreaming(_ runtime: ThreadRuntime) {
            lastSeen[ObjectIdentifier(runtime)] = .now
        }

        func forget(_ runtime: ThreadRuntime) {
            lastSeen.removeValue(forKey: ObjectIdentifier(runtime))
            if lastSeen.isEmpty { cachedHeadFlushDelay = nil }
        }

        /// Runtimes that flushed within the last two seconds.
        var streamingCount: Int {
            guard !lastSeen.isEmpty else { return 0 }
            let now = ContinuousClock.now
            var live = 0
            var hasStale = false
            for seen in lastSeen.values {
                if now - seen < Self.stale {
                    live += 1
                } else {
                    hasStale = true
                }
            }
            if hasStale && now - lastCleanupAt >= Self.cleanupInterval {
                lastCleanupAt = now
                let expired = lastSeen.compactMap { now - $0.value >= Self.stale ? $0.key : nil }
                for key in expired {
                    lastSeen.removeValue(forKey: key)
                }
            }
            return live
        }

        /// The least a head waits between two flushes while `streamingCount` heads talk,
        /// cached for 100 ms so delta bursts do not rescan `lastSeen` on every event.
        var headFlushDelayMilliseconds: Int {
            let now = ContinuousClock.now
            if let cached = cachedHeadFlushDelay, now < cached.expiresAt {
                return cached.value
            }
            let delay = max(45, streamingCount * Self.headFlushBudget)
            cachedHeadFlushDelay = (delay, now + Self.delayCacheInterval)
            return delay
        }
    }
}
