import Foundation

/// Prompts each thread has taken out of its draft whose `startTurn` is still running.
@MainActor
private enum SubmissionsInFlight {
    static var counts: [UUID: Int] = [:]
}

extension ThreadRuntime {
    /// From Return until the sent prompt's `startTurn` returns: a first message can wait on
    /// its workspace with no turn and an empty draft, and that thread is not an empty one.
    var isSubmitting: Bool { SubmissionsInFlight.counts[threadID] != nil }

    /// Loads the thread, then runs `start` for a prompt `send` has taken out of the draft,
    /// counting the thread as submitting until `start` returns.
    func beginSubmission(_ start: @escaping @MainActor () async -> Void) {
        let id = threadID
        SubmissionsInFlight.counts[id, default: 0] += 1
        Task {
            await ensureLoaded()
            await start()
            let remaining = (SubmissionsInFlight.counts[id] ?? 1) - 1
            SubmissionsInFlight.counts[id] = remaining > 0 ? remaining : nil
        }
    }
}
