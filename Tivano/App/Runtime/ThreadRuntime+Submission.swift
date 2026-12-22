import Foundation

/// A message the user has sent whose turn has not opened yet. Opening one can wait on older
/// history, a new worktree or the running turn's stop, so the bubble is drawn from this until
/// then. The turn takes over the same row, so nothing on screen is replaced.
@MainActor
struct OutgoingMessage: Identifiable {
    let turnID: UUID
    let entry: TimelineEntry
    nonisolated let id: String

    init(text: String, attachments: [Attachment]) {
        turnID = UUID()
        let item = TimelineItem(turnID: turnID, content: .user(UserMessage(text: text, attachments: attachments)))
        id = item.id
        entry = TimelineEntry(item)
    }

    /// The row as its turn opens, dated then: a message sent over a running turn must not
    /// read as part of the work that turn was still doing.
    func startedItem() -> TimelineItem {
        var item = entry.unobservedItem
        item.date = .now
        entry.item = item
        return item
    }
}

/// Waits until the pending view updates are on screen. The views update as the run loop goes to
/// sleep, but the frame itself is committed on the display's next beat: work let in between the
/// two lands in that same frame and holds it. Two 60 Hz beats cover the commit.
@MainActor
enum DrawnFrame {
    static func next() async {
        await idle()
        try? await Task.sleep(for: .milliseconds(34))
        await idle()
    }

    private static func idle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Last, after everything else that observes the same moment.
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
                continuation.resume()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}

/// Prompts each thread has taken out of its draft whose `startTurn` is still running.
@MainActor
private enum SubmissionsInFlight {
    static var counts: [UUID: Int] = [:]
}

extension ThreadRuntime {
    /// From Return until the sent prompt's `startTurn` returns: a first message can wait on
    /// its workspace with no turn and an empty draft, and that thread is not an empty one.
    var isSubmitting: Bool { SubmissionsInFlight.counts[threadID] != nil }

    /// Stops the running turn for the message just sent over it, once its bubble is drawn.
    /// A turn that ended by itself meanwhile has already sent the message: its turn is left alone.
    func interruptOnceShown() {
        let turnID = currentTurnID
        Task {
            await DrawnFrame.next()
            guard hasPendingSendForUpdate, currentTurnID == turnID else { return }
            interrupt()
        }
    }

    var sentPrompts: [String] {
        entries.compactMap { entry in
            if case .user(let message) = entry.item.content, !message.isFromHydra, !message.isHydraBrief { return message.text }
            return nil
        }
    }

    var hasSentPrompts: Bool {
        entries.contains { entry in
            if case .user(let message) = entry.item.content { return !message.isFromHydra }
            return false
        }
    }

    var pendingPlanApproval: ApprovalRequest? {
        approvals.first { $0.kind == .plan }
    }

    /// Whether the conversation's end shows work: a turn, or a message about to open one.
    var showsRunning: Bool { isRunning || !outgoing.isEmpty }

    /// Puts a sent message on screen at once. A command the app handles itself has no bubble.
    func showOutgoing(text: String, attachments: [Attachment]) -> OutgoingMessage? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty, text != "/plan",
              text != "/compact" || thread?.provider.supportsCompact != true else { return nil }
        let message = OutgoingMessage(text: text, attachments: attachments)
        outgoing.append(message)
        return message
    }

    /// A prompt whose turn did not open is back in the draft or the queue: its bubble goes with it.
    func retireOutgoing(_ message: OutgoingMessage?) {
        guard let message else { return }
        _ = takeOutgoing(message.id)
    }

    /// The bubble shown since the click, handed over to become the turn's own row.
    func takeOutgoing(_ id: String) -> TimelineEntry? {
        guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return nil }
        return outgoing.remove(at: index).entry
    }

    /// Loads the thread, then runs `start` for a prompt `send` has taken out of the draft,
    /// counting the thread as submitting until `start` returns.
    func beginSubmission(_ start: @escaping @MainActor () async -> Void) {
        let id = threadID
        SubmissionsInFlight.counts[id, default: 0] += 1
        Task {
            // The bubble is drawn before anything that can hold the main thread or wait on a busy machine.
            if !outgoing.isEmpty { await DrawnFrame.next() }
            await ensureLoaded()
            await start()
            let remaining = (SubmissionsInFlight.counts[id] ?? 1) - 1
            SubmissionsInFlight.counts[id] = remaining > 0 ? remaining : nil
        }
    }
}
