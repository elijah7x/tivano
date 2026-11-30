import Foundation

struct ThreadCueState: Equatable {
    var cue: ThreadCue?
    var isGenerating = false
    var refreshError: String?
}

final class ThreadCueTasks {
    var debounce: Task<Void, Never>?
    var hasPendingDebounce = false
}

@MainActor
private final class CueTaskBox {
    var task: Task<Void, Never>?
}

extension ThreadRuntime {
    private static let cueDebounceSeconds = 18
    private static let cueFirstTurnMinAssistantChars = 160
    private static let cueContextBudget = 5_000

    var threadCue: ThreadCue? {
        get { cueState.cue }
        set { cueState.cue = newValue }
    }

    var isGeneratingCue: Bool {
        get { cueState.isGenerating }
        set { cueState.isGenerating = newValue }
    }

    var cueRefreshError: String? {
        get { cueState.refreshError }
        set { cueState.refreshError = newValue }
    }

    var cueDebounceTask: Task<Void, Never>? {
        get { cueTasks.debounce }
        set { cueTasks.debounce = newValue }
    }

    var hasPendingCueDebounce: Bool {
        get { cueTasks.hasPendingDebounce }
        set { cueTasks.hasPendingDebounce = newValue }
    }

    func resetCueForBranch(_ document: inout ThreadDocument) {
        document.cue = nil
        threadCue = nil
    }

    var validThreadCue: ThreadCue? {
        guard let cue = threadCue else { return nil }
        if !isLoadingHistory {
            if turns.isEmpty { return nil }
            if let cueTurnID = cue.turnID, !turns.contains(where: { $0.id == cueTurnID }) {
                return nil
            }
        }
        return cue
    }

    var finishedTurnCountForCue: Int {
        turns.count { $0.status != .running }
    }

    func syncThreadCueAfterLoad() {
        if let cue = threadCue {
            let missingTurn = cue.turnID.map { id in !turns.contains(where: { $0.id == id }) } ?? false
            if turns.isEmpty || missingTurn {
                threadCue = nil
                saveRevision += 1
            }
        }
        syncThreadCueSnapshot()
    }

    func syncThreadCueSnapshot() {
        guard let app, app.thread(threadID)?.isHelper != true else { return }
        let threadStatus = app.thread(threadID)?.lastStatus
        let status = (threadStatus == .failed || threadStatus == .interrupted)
            ? threadStatus
            : (turns.last?.status ?? threadStatus)
        app.noteThreadCueSnapshot(
            threadID,
            cue: validThreadCue,
            finishedTurnCount: finishedTurnCountForCue,
            lastTurnStatus: status
        )
    }

    func cancelPendingThreadCue() {
        cueDebounceTask?.cancel()
        cueDebounceTask = nil
        hasPendingCueDebounce = false
        cueGenerationTask?.cancel()
        cueGenerationTask = nil
        if isGeneratingCue { isGeneratingCue = false }
        if cueRefreshError != nil { cueRefreshError = nil }
    }

    func invalidateThreadCueAfterRevert() {
        cancelPendingThreadCue()
        if let cue = threadCue {
            let missingTurn = cue.turnID.map { id in !turns.contains(where: { $0.id == id }) } ?? false
            if turns.isEmpty || missingTurn {
                threadCue = nil
            }
        }
        syncThreadCueSnapshot()
    }

    private func eligibleAutoCueTarget() -> TurnRecord? {
        guard let app, app.settings.isThreadCuesEnabled else { return nil }
        guard !CaptureRun.rehearsesSends else { return nil }
        guard let thread = app.thread(threadID),
              !thread.isHelper, !thread.isHydraHead, !thread.isArchived else { return nil }
        guard phase == .idle, !isReverting, !isLoadingHistory else { return nil }
        guard hydraReviewRunning == nil, !isHydraMerging, !hasWorkingHelpers,
              backgroundTasks.isEmpty, !isWaitingForLimit else { return nil }
        guard app.openHydraJob(of: threadID) == nil else { return nil }

        let finishedTurns = turns.filter { $0.status != .running }
        guard let latest = finishedTurns.last,
              latest.status == .completed,
              validThreadCue?.turnID != latest.id else { return nil }

        if finishedTurns.count == 1 {
            let hasEnoughText = assistantText(of: latest).count >= Self.cueFirstTurnMinAssistantChars
            let touchedFiles = !(latest.touchedPaths ?? []).isEmpty
            guard hasEnoughText || touchedFiles else { return nil }
        }
        return latest
    }

    func scheduleThreadCueIfDue(immediately: Bool) {
        guard eligibleAutoCueTarget() != nil else { return }
        if immediately {
            cueDebounceTask?.cancel()
            cueDebounceTask = nil
            hasPendingCueDebounce = false
            generateThreadCueNow(manual: false)
            return
        }
        cueDebounceTask?.cancel()
        hasPendingCueDebounce = true
        let box = CueTaskBox()
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.cueDebounceSeconds))
            guard let self, !Task.isCancelled, self.cueDebounceTask == box.task else { return }
            self.cueDebounceTask = nil
            self.hasPendingCueDebounce = false
            guard self.eligibleAutoCueTarget() != nil else { return }
            self.generateThreadCueNow(manual: false)
        }
        box.task = task
        cueDebounceTask = task
    }

    func flushPendingThreadCueDebounce() {
        guard hasPendingCueDebounce else { return }
        cueDebounceTask?.cancel()
        cueDebounceTask = nil
        hasPendingCueDebounce = false
        scheduleThreadCueIfDue(immediately: true)
    }

    func requestManualThreadCueRefresh() {
        guard let app, app.settings.isThreadCuesEnabled,
              let thread = app.thread(threadID),
              !thread.isArchived, !thread.isHelper, !thread.isHydraHead else { return }
        if !isLoadingHistory {
            generateThreadCueNow(manual: true)
            return
        }
        cueRefreshError = nil
        cueDebounceTask?.cancel()
        cueDebounceTask = nil
        hasPendingCueDebounce = false
        cueGenerationTask?.cancel()
        cueGenerationTask = nil

        isGeneratingCue = true
        let box = CueTaskBox()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureLoaded()
            guard !Task.isCancelled, self.cueGenerationTask == box.task else { return }
            self.cueGenerationTask = nil
            self.isGeneratingCue = false
            guard let app = self.app, self.persistenceEnabled,
                  app.settings.isThreadCuesEnabled,
                  let liveThread = app.thread(self.threadID),
                  !liveThread.isArchived, !liveThread.isHelper, !liveThread.isHydraHead else { return }
            self.generateThreadCueNow(manual: true)
        }
        box.task = task
        cueGenerationTask = task
    }

    func generateThreadCueNow(manual: Bool) {
        guard let app, !CaptureRun.rehearsesSends else { return }
        guard app.settings.isThreadCuesEnabled else { return }
        guard let thread = app.thread(threadID),
              !thread.isHelper, !thread.isHydraHead, !thread.isArchived else { return }
        let finishedTurns = turns.filter { $0.status != .running }
        guard let targetTurn = finishedTurns.last else {
            if manual {
                cueRefreshError = Chrome.localized("Couldn't generate a cue right now. Try again.")
            }
            return
        }
        if !manual, validThreadCue?.turnID == targetTurn.id { return }
        guard let engine = app.textEngine(preferring: thread.provider, allowsDefaultModel: manual) else {
            if manual {
                cueRefreshError = Chrome.localized("No background model is available. Check Settings › Model selection.")
            }
            return
        }
        let context = threadCueContext()
        guard !context.trimmed.isEmpty else {
            if manual {
                cueRefreshError = Chrome.localized("Couldn't generate a cue right now. Try again.")
            }
            return
        }

        cueRefreshError = nil
        cueDebounceTask?.cancel()
        cueDebounceTask = nil
        hasPendingCueDebounce = false
        cueGenerationTask?.cancel()
        cueGenerationTask = nil

        let targetTurnID = targetTurn.id
        let title = thread.displayTitle
        let currentCue = validThreadCue
        let previous = currentCue.map { ($0.goal, $0.stage) }
        let gate = app.cueGate

        isGeneratingCue = true
        let box = CueTaskBox()
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.cueGenerationTask == box.task {
                    self.cueGenerationTask = nil
                    self.isGeneratingCue = false
                }
            }
            let outcome = await gate.withCueGenerationSlot {
                await TextGeneration.threadCue(
                    title: title,
                    previous: previous,
                    context: context,
                    engine: engine
                )
            }
            guard let self, !Task.isCancelled, self.cueGenerationTask == box.task else { return }
            guard let app = self.app, self.persistenceEnabled,
                  app.settings.isThreadCuesEnabled,
                  app.thread(self.threadID)?.isArchived != true else { return }
            guard let targetIndex = self.turns.firstIndex(where: { $0.id == targetTurnID }) else { return }
            guard let wrapped = outcome, let result = wrapped else {
                if manual {
                    self.cueRefreshError = Chrome.localized("Couldn't generate a cue right now. Try again.")
                }
                return
            }

            let turnCount = self.turns[...targetIndex].count { $0.status != .running }
            switch result {
            case .updated(let goal, let stage):
                self.threadCue = ThreadCue(
                    goal: goal,
                    stage: stage,
                    turnID: targetTurnID,
                    turnCount: turnCount,
                    updatedAt: .now
                )
            case .keep:
                guard var existing = self.validThreadCue ?? currentCue else {
                    if manual {
                        self.cueRefreshError = Chrome.localized("Couldn't generate a cue right now. Try again.")
                    }
                    return
                }
                existing.turnID = targetTurnID
                existing.turnCount = turnCount
                existing.updatedAt = .now
                self.threadCue = existing
            }
            self.cueRefreshError = nil
            self.saveRevision += 1
            self.scheduleSave()
            self.syncThreadCueSnapshot()
        }
        box.task = task
        cueGenerationTask = task
    }

    static func clippedHeadAndTail(_ raw: String, headLimit: Int, tailLimit: Int) -> String {
        let trimmed = raw.trimmed
        guard trimmed.count > headLimit + tailLimit + 5 else { return trimmed }
        let head = String(trimmed.prefix(headLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(trimmed.suffix(tailLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(head)\n...\n\(tail)"
    }

    static func flattenedHeadAndTail(_ raw: String, headLimit: Int, tailLimit: Int) -> String {
        let flattened = TextCleanup.withoutEmDashes(raw)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard flattened.count > headLimit + tailLimit + 3 else { return flattened }
        let head = String(flattened.prefix(headLimit)).trimmingCharacters(in: .whitespaces)
        let tail = String(flattened.suffix(tailLimit)).trimmingCharacters(in: .whitespaces)
        return "\(head) … \(tail)"
    }

    func threadCueContext() -> String {
        let finished = turns.filter { $0.status != .running }
        guard !finished.isEmpty else { return "" }
        let firstRequest = finished.first.map { TextCleanup.singleLine(userText(of: $0), limit: 500) } ?? ""
        let firstSection = firstRequest.isEmpty ? [] : ["First request: \(firstRequest)"]
        let window = Array(finished.suffix(6))
        let lastID = window.last?.id
        var recent: [String] = window.compactMap { turn in
            var lines: [String] = []
            let user = TextCleanup.singleLine(userText(of: turn), limit: 500)
            if !user.isEmpty { lines.append("User: \(user)") }
            let assistant: String
            if turn.id == lastID {
                assistant = Self.clippedHeadAndTail(assistantText(of: turn), headLimit: 650, tailLimit: 1_150)
            } else {
                assistant = Self.flattenedHeadAndTail(assistantText(of: turn), headLimit: 180, tailLimit: 220)
            }
            if !assistant.isEmpty { lines.append("Assistant: \(assistant)") }
            let paths = Array((turn.touchedPaths ?? []).prefix(5))
            if !paths.isEmpty {
                lines.append("Files: \(paths.joined(separator: ", "))")
            }
            switch turn.status {
            case .interrupted:
                lines.append("Status: stopped before completion")
            case .failed:
                lines.append("Status: stopped with an error")
            case .completed, .running:
                break
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        while (firstSection + recent).joined(separator: "\n").count > Self.cueContextBudget, recent.count > 1 {
            recent.removeFirst()
        }
        let combined = (firstSection + recent).joined(separator: "\n")
        guard combined.count > Self.cueContextBudget else { return combined }
        let headBudget = 1_600
        let tailBudget = max(400, Self.cueContextBudget - headBudget - 10)
        return Self.clippedHeadAndTail(combined, headLimit: headBudget, tailLimit: tailBudget)
    }
}
