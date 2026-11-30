import Foundation
import os

/// Composer prediction outcomes, at notice level so `log show` still has them after the
/// fact; info-level lines are kept only in memory.
internal enum PredictionLog {
    private static let log = Logger(subsystem: "dev.tivano.Tivano", category: "prediction")

    static func info(threadID: UUID, event: String, reason: String) {
        log.notice("prediction \(event, privacy: .public) thread=\(threadID.uuidString, privacy: .public) reason=\(reason, privacy: .public)")
    }

    static func shown(threadID: UUID) {
        log.notice("prediction shown thread=\(threadID.uuidString, privacy: .public)")
    }
}

extension ThreadRuntime {
    func clearPromptPrediction() {
        promptPredictionTask?.cancel()
        promptPredictionTask = nil
        if promptPrediction != nil { promptPrediction = nil }
    }

    func predictNextPromptIfDue(turnID: UUID) {
        func skipped(_ reason: String) {
            PredictionLog.info(threadID: threadID, event: "skipped", reason: reason)
        }
        guard let app, app.settings.isPromptPredictionsEnabled else { skipped("disabled"); return }
        guard let thread = app.thread(threadID) else { skipped("no thread"); return }
        guard !thread.isHydraHead else { skipped("hydra head"); return }
        guard draft.isEmpty, draft.quotes.isEmpty else { skipped("draft not empty"); return }
        guard phase == .idle else { skipped("not idle (\(phase))"); return }
        guard let engine = app.textEngine(preferring: thread.provider, allowsDefaultModel: false) else {
            skipped("no engine (textGeneration=\(app.settings.textGeneration.rawValue)) claudeSignedOut=\(app.providers.status(.claude).auth == .signedOut) codexFastModelNil=\(app.fastTextModel(for: .codex) == nil)")
            return
        }
        clearPromptPrediction()
        let context = promptPredictionContext()
        promptPredictionTask = Task { [weak self] in
            let prediction = await TextGeneration.nextPrompt(context: context, engine: engine)
            guard let self else { return }
            func discarded(_ reason: String) {
                PredictionLog.info(threadID: self.threadID, event: "discarded", reason: reason)
            }
            guard !Task.isCancelled else { discarded("cancelled"); return }
            defer { self.promptPredictionTask = nil }
            guard app.settings.isPromptPredictionsEnabled else { discarded("disabled"); return }
            guard self.phase == .idle else { discarded("not idle"); return }
            guard self.turns.last?.id == turnID else { discarded("newer turn"); return }
            guard self.draft.isEmpty, self.draft.quotes.isEmpty else { discarded("draft not empty"); return }
            self.promptPrediction = prediction
            if prediction != nil { PredictionLog.shown(threadID: self.threadID) }
        }
    }

    func promptPredictionContext() -> String {
        let firstRequest = turns.first.map { TextCleanup.singleLine(userText(of: $0), limit: 600) } ?? ""
        let firstSection = firstRequest.isEmpty ? [] : ["First request: \(firstRequest)"]
        var recent: [String] = turns.suffix(6).compactMap { turn in
            var lines: [String] = []
            let user = TextCleanup.singleLine(userText(of: turn), limit: 600)
            if !user.isEmpty { lines.append("User: \(user)") }
            let assistant = turn.id == turns.last?.id
                ? String(assistantText(of: turn).prefix(3_000))
                : TextCleanup.singleLine(assistantText(of: turn), limit: 600)
            if !assistant.isEmpty { lines.append("Assistant: \(assistant)") }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        while (firstSection + recent).joined(separator: "\n").count > 8_000, !recent.isEmpty {
            recent.removeFirst()
        }
        return (firstSection + recent).joined(separator: "\n")
    }

    func refreshTitleIfDue() {
        guard let app, app.settings.threadTitleMode == .continuous,
              let thread = app.thread(threadID), !thread.hasCustomTitle,
              thread.title != ChatThread.untitled, !thread.isHydraHead,
              titleRefreshTask == nil else { return }
        let done = turns.filter { $0.status == .completed }.count
        guard done - (thread.titleRefreshTurn ?? 1) >= 6,
              let engine = app.textEngine(preferring: thread.provider) else { return }
        let currentTitle = thread.title
        let context = threadTitleContext()
        let threadID = threadID
        app.updateThread(threadID) { $0.titleRefreshTurn = done }
        titleRefreshTask = Task { [weak self] in
            let title = await TextGeneration.refreshedThreadTitle(current: currentTitle, context: context, engine: engine)
            guard let self else { return }
            defer { self.titleRefreshTask = nil }
            // The setting may have changed while the model was answering.
            guard let title, app.settings.threadTitleMode == .continuous,
                  app.settings.textGeneration != .off else { return }
            app.updateThread(threadID) { thread in
                if !thread.hasCustomTitle && thread.title == currentTitle {
                    thread.title = title
                }
            }
        }
    }

    func threadTitleContext() -> String {
        var sections: [String] = []
        if let first = turns.first {
            let text = TextCleanup.singleLine(userText(of: first), limit: 600)
            if !text.isEmpty { sections.append("First request: \(text)") }
        }
        let firstSectionCount = sections.count
        var length = sections.first?.count ?? 0
        for turn in turns.suffix(8).reversed() {
            var lines: [String] = []
            let user = TextCleanup.singleLine(userText(of: turn), limit: 300)
            if !user.isEmpty { lines.append("User: \(user)") }
            let assistant = TextCleanup.singleLine(assistantText(of: turn), limit: 300)
            if !assistant.isEmpty { lines.append("Assistant: \(assistant)") }
            guard !lines.isEmpty else { continue }
            let section = lines.joined(separator: "\n")
            let separatorLength = sections.isEmpty ? 0 : 1
            let available = 3_000 - length - separatorLength
            guard available > 0 else { break }
            let clipped = String(section.prefix(available))
            sections.insert(clipped, at: firstSectionCount)
            length += separatorLength + clipped.count
            if clipped.count < section.count { break }
        }
        return sections.joined(separator: "\n")
    }

    func assistantText(of turn: TurnRecord) -> String {
        for entry in entries.reversed() where entry.item.turnID == turn.id {
            if case .assistant(let message) = entry.item.content { return message.text }
        }
        return ""
    }

    /// Names the chat the moment its first message goes in, so the row never sits at
    /// 'New thread' while a session starts. Only a chat with no name of its own is ever
    /// named here, so a later turn cannot overwrite a title.
    func generateTitle(from text: String, attachments: [Attachment]) {
        guard let app, let thread = app.thread(threadID), !thread.hasCustomTitle else { return }
        guard turns.count == 1 || thread.title == ChatThread.untitled else { return }
        let names = attachments.map(\.name)
        let input = names.isEmpty ? text : text + "\nAttached: " + names.joined(separator: ", ")
        app.updateThread(threadID) {
            $0.title = TextCleanup.singleLine(text, limit: 48)
            $0.titleRefreshTurn = 1
        }
        guard let engine = app.textEngine(preferring: thread.provider) else { return }
        let threadID = threadID
        Task {
            guard let title = await TextGeneration.threadTitle(for: input, engine: engine) else { return }
            app.updateThread(threadID) { thread in
                if !thread.hasCustomTitle { thread.title = title }
            }
        }
    }
}
