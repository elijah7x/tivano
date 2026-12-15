import Foundation
import os

/// One-shot generation of thread titles and commit messages through a provider CLI with no tools.
enum TextGeneration {
    private static let log = Logger(subsystem: "dev.tivano.Tivano", category: "prediction")
    enum Engine: Sendable {
        case claude(executable: URL, environment: [String: String], model: String? = nil, effort: String? = nil)
        case codex(executable: URL, environment: [String: String], model: String, effort: String? = nil)
        case grok(executable: URL, environment: [String: String], model: String?, effort: String? = nil)
        case pi(executable: URL, environment: [String: String], model: String?, effort: String? = nil)
        case antigravity(executable: URL, environment: [String: String], model: String?, effort: String? = nil)
    }

    static func threadTitle(for message: String, engine: Engine) async -> String? {
        let prompt = """
        Write a title for this coding task so the user can recognize it weeks later.
        Rules: 3 to 7 words, under 40 characters, sentence case, no quotes, no trailing punctuation.
        Name the subject and the outcome. Do not copy the request word for word.
        The request may be a word or two, or come with attachments; even then, reply with
        your single best title and nothing else. Never ask a question, never explain,
        never mention the request or the word title.
        Reply with the title only.

        Request:
        \(message.prefix(4_000))
        """
        guard let text = await run(prompt, engine: engine, directory: FileManager.default.temporaryDirectory, kind: .title) else {
            return nil
        }
        return cleanedTitle(text)
    }

    static func refreshedThreadTitle(current: String, context: String, engine: Engine) async -> String? {
        let prompt = """
        Decide whether the current title still describes this coding conversation.
        If it still summarizes the work the conversation is doing now, reply with KEEP only.
        If the work has substantially changed direction, write a new title.
        Rules for a new title: 3 to 7 words, under 40 characters, sentence case, no quotes, no trailing punctuation.
        Name the subject and the outcome. Do not copy the request word for word.
        Never ask a question, never explain, never mention the request or the word title.
        Reply with KEEP or the new title only.

        Current title:
        \(current)

        Conversation:
        \(context.prefix(3_000))
        """
        guard let text = await run(prompt, engine: engine, directory: FileManager.default.temporaryDirectory, kind: .title) else {
            return nil
        }
        let marker = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        guard marker.caseInsensitiveCompare("KEEP") != .orderedSame else { return nil }
        guard let title = cleanedTitle(text), title != current else { return nil }
        return title
    }

    static func nextPrompt(context: String, engine: Engine) async -> String? {
        let prompt = """
        Predict this user's next message from the whole conversation below. Write it as the user would, in the user's language and voice, as one short single-line message, ideally under 120 characters and never over 240. Say only the next request itself; do not add process steps the user has not asked for, such as reviewing or confirming first. First consider whether the user would want to adjust, verify or reuse what was just produced; do not invent unrelated tasks. If no next message is reasonably likely, the suggestion is null. Reply with JSON only: {"suggestion": string or null}.

        Conversation:
        \(context.prefix(8_000))
        """
        let engineDescription: String
        switch engine {
        case .claude(_, _, let model, _): engineDescription = "claude \(model ?? "haiku")"
        case .codex(_, _, let model, let effort): engineDescription = "codex \(model) \(effort ?? "default")"
        case .grok(_, _, let model, let effort): engineDescription = "grok \(model ?? "default") \(effort ?? "default")"
        case .pi(_, _, let model, let effort): engineDescription = "pi \(model ?? "default") \(effort ?? "default")"
        case .antigravity(_, _, let model, let effort): engineDescription = "antigravity \(model ?? "default") \(effort ?? "default")"
        }
        let clock = ContinuousClock()
        let started = clock.now
        let result = await runDetailed(prompt, engine: engine, directory: FileManager.default.temporaryDirectory, kind: .prediction)
        let elapsed = started.duration(to: clock.now).components
        let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        guard let output = result.text else {
            log.error("prediction failed engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public) reason=\(result.failure ?? "empty output", privacy: .public)")
            return nil
        }
        func rejected(_ reason: String) {
            log.notice("prediction rejected engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public) reason=\(reason, privacy: .public)")
        }
        let text = output.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)),
              let dictionary = object as? [String: Any] else {
            rejected("no JSON object")
            return nil
        }
        guard let suggestion = dictionary["suggestion"] as? String else {
            rejected("suggestion null or missing")
            return nil
        }
        guard !suggestion.contains(where: \.isNewline) else {
            rejected("contains newline")
            return nil
        }
        let cleaned = String(suggestion.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            rejected("empty after cleanup")
            return nil
        }
        guard cleaned.count <= 240 else {
            rejected("over 240 chars (\(cleaned.count))")
            return nil
        }
        log.notice("prediction ok engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public) chars=\(cleaned.count, privacy: .public)")
        return cleaned
    }

    private static func cleanedTitle(_ text: String) -> String? {
        let cleaned = TextCleanup.singleLine(text, limit: 60)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`*#. "))
        if let title = usable(cleaned) { return title }
        // A model that answers with a sentence usually puts the title on its first
        // non-empty line; that line is worth keeping on its own.
        let firstLine = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        return firstLine.flatMap { usable($0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`*#. "))) }
    }

    /// A reply that reads as a title, or nil when the model answered with a sentence or a
    /// question instead - 'I need more context to create a meaningful title. What spec…'
    /// is one such reply that reached a chat's name.
    private static func usable(_ candidate: String) -> String? {
        let title = candidate.trimmed
        guard !title.isEmpty, title.count <= 64 else { return nil }
        guard title.split(whereSeparator: \.isWhitespace).count <= 9 else { return nil }
        guard !title.contains("\n"), !title.contains("?") else { return nil }
        guard let last = title.last, !":;,!…".contains(last) else { return nil }
        let lower = title.lowercased()
        let openers = ["i ", "i'", "sorry", "sure", "here", "please", "could you", "can you",
                       "what ", "it seems", "it looks", "unfortunately", "there is no",
                       "not enough", "need more", "maybe ", "the request", "this request"]
        guard !openers.contains(where: { lower.hasPrefix($0) }) else { return nil }
        let phrases = ["more context", "meaningful title", "as an ai", "cannot", "can't", "unable to"]
        guard !phrases.contains(where: { lower.contains($0) }) else { return nil }
        return title
    }

    enum ThreadCueResult: Equatable, Sendable {
        case updated(goal: String, stage: String)
        case keep
    }

    static func threadCue(
        title: String,
        previous: (goal: String, stage: String)?,
        context: String,
        engine: Engine
    ) async -> ThreadCueResult? {
        let keepInstruction: String
        let previousBlock: String
        if let previous {
            keepInstruction = """
            If the recent conversation has not materially changed the overall goal or the current stage compared to the previous cue, reply with {"keep": true}.
            Otherwise reply with {"keep": false, "goal": "...", "stage": "..."}.
            """
            previousBlock = """

            Previous cue:
            Goal: \(previous.goal)
            Stage: \(previous.stage)
            """
        } else {
            keepInstruction = """
            Reply with {"keep": false, "goal": "...", "stage": "..."}.
            """
            previousBlock = ""
        }
        let titleBlock = title.trimmed.isEmpty ? "" : "\nThread title:\n\(title.trimmed)\n"
        let prompt = """
        Summarize the current state of this conversation as a brief, objective cue so the user can tell at a glance what the thread is doing and where it stands.
        Reply with JSON only.
        \(keepInstruction)
        Strict rules:
        (a) Write in the user's primary language from the conversation (Simplified Chinese for Chinese conversations, English for English). Keep code symbols, file names, branch names, and product names verbatim.
        (b) "goal": one short, objective sentence explaining what this thread is working on overall (at most 80 Chinese characters or 120 characters). If the overall direction has not changed, keep the wording stable with the previous goal.
        (c) "stage": one or two objective sentences stating what stage the work currently stands at, what has been completed, or what specific fork or blocker it is stopped on (at most 120 Chinese characters or 180 characters).
        (d) Never include next-step suggestions or guidance (such as "建议…", "你可以…", "下一步…", "Next, you can…", "Consider…"). Never include conversation meta-state filler (such as "等待你回复", "等待用户确认", "在这条对话中", "用户询问了", "Waiting for your reply", "Let me know", "In this conversation"). No bold text, no newlines, no em dashes, and never end with a question mark.
        \(titleBlock)\(previousBlock)
        Conversation:
        \(context.prefix(8_000))
        """

        let engineDescription: String
        switch engine {
        case .claude(_, _, let model, _): engineDescription = "claude \(model ?? "haiku")"
        case .codex(_, _, let model, let effort): engineDescription = "codex \(model) \(effort ?? "default")"
        case .grok(_, _, let model, let effort): engineDescription = "grok \(model ?? "default") \(effort ?? "default")"
        case .pi(_, _, let model, let effort): engineDescription = "pi \(model ?? "default") \(effort ?? "default")"
        case .antigravity(_, _, let model, let effort): engineDescription = "antigravity \(model ?? "default") \(effort ?? "default")"
        }
        let clock = ContinuousClock()
        let started = clock.now
        let result = await runDetailed(prompt, engine: engine, directory: FileManager.default.temporaryDirectory, kind: .cue)
        let elapsed = started.duration(to: clock.now).components
        let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        guard let output = result.text else {
            log.error("thread cue failed engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public) reason=\(result.failure ?? "empty output", privacy: .public)")
            return nil
        }
        guard let parsed = parseThreadCueOutput(output, allowKeep: previous != nil) else {
            log.notice("thread cue rejected engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public)")
            return nil
        }
        switch parsed {
        case .keep:
            log.notice("thread cue keep engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public)")
        case .updated(let goal, let stage):
            log.notice("thread cue ok engine=\(engineDescription, privacy: .public) ms=\(milliseconds, privacy: .public) goalChars=\(goal.count, privacy: .public) stageChars=\(stage.count, privacy: .public)")
        }
        return parsed
    }

    static func parseThreadCueOutput(_ output: String, allowKeep: Bool) -> ThreadCueResult? {
        let unfenced = stripCueCodeFences(output)
        let marker = unfenced.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`")))
        if marker.caseInsensitiveCompare("KEEP") == .orderedSame {
            return allowKeep ? .keep : nil
        }
        guard let start = unfenced.firstIndex(of: "{"),
              let end = unfenced.lastIndex(of: "}"),
              start <= end,
              let object = try? JSONSerialization.jsonObject(with: Data(unfenced[start...end].utf8)),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        if (dictionary["keep"] as? Bool) == true {
            return allowKeep ? .keep : nil
        }
        guard let rawGoal = dictionary["goal"] as? String,
              let rawStage = dictionary["stage"] as? String else {
            return nil
        }
        let goal = cleanCueField(rawGoal)
        let stage = stripTrailingCueFillerClauses(from: cleanCueField(rawStage))
        guard !goal.isEmpty, goal.count <= 120,
              !stage.isEmpty, stage.count <= 180 else {
            return nil
        }
        guard !isDisallowedCueText(goal), !isDisallowedCueText(stage) else {
            return nil
        }
        return .updated(goal: goal, stage: stage)
    }

    private static func stripCueCodeFences(_ output: String) -> String {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = String(text.dropFirst(3))
            if let newline = text.firstIndex(where: \.isNewline) {
                let tag = text[..<newline].trimmingCharacters(in: .whitespaces)
                if !tag.contains("{") && !tag.contains("}") {
                    text = String(text[text.index(after: newline)...])
                }
            } else {
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                if trimmed.lowercased().hasPrefix("json") {
                    text = String(trimmed.dropFirst(4))
                }
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasSuffix("```") {
                text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }

    private static func cleanCueField(_ raw: String) -> String {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'*"))
        let scalars = raw.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if CharacterSet.newlines.contains(scalar) || scalar == "\t" {
                return " "
            }
            if CharacterSet.controlCharacters.contains(scalar) {
                return nil
            }
            return scalar
        }
        var value = String(String.UnicodeScalarView(scalars))
            .replacing(#/\s+/#, with: " ")
            .trimmingCharacters(in: trimChars)
        value = stripOuterMatchingQuotes(value)
            .trimmingCharacters(in: trimChars)

        let labelPrefixes = [
            "主线：", "主线:", "目标：", "目标:",
            "当前阶段：", "当前阶段:", "阶段：", "阶段:",
            "Goal:", "Goal：", "Stage:", "Stage：",
        ]
        for prefix in labelPrefixes {
            if let range = value.range(of: prefix, options: [.anchored, .caseInsensitive]) {
                value.removeSubrange(range)
                break
            }
        }
        value = value.trimmingCharacters(in: trimChars)
        value = stripOuterMatchingQuotes(value)
            .trimmingCharacters(in: trimChars)
        value = TextCleanup.withoutEmDashes(value)
            .replacing(#/\s+/#, with: " ")
            .trimmingCharacters(in: trimChars)
        return value
    }

    private static func stripOuterMatchingQuotes(_ text: String) -> String {
        var value = text
        let pairs: [(Character, Character)] = [("“", "”"), ("‘", "’")]
        var changed = true
        while changed {
            changed = false
            for (open, close) in pairs where value.first == open && value.last == close && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
                changed = true
            }
        }
        return value
    }

    private static func stripTrailingCueFillerClauses(from stage: String) -> String {
        guard !stage.isEmpty else { return "" }
        var clauseRanges: [Range<String.Index>] = []
        var start = stage.startIndex
        var index = stage.startIndex
        while index < stage.endIndex {
            let char = stage[index]
            let next = stage.index(after: index)
            let isBoundary = char == "。" || char == "；" || char == ";"
                || (char == "." && (next == stage.endIndex || stage[next].isWhitespace))
            if isBoundary {
                clauseRanges.append(start..<next)
                start = next
            }
            index = next
        }
        if start < stage.endIndex {
            clauseRanges.append(start..<stage.endIndex)
        }

        let fillerPatterns = [
            "建议你", "建议接下来", "接下来可以", "下一步可以", "下一步建议", "你可以",
            "等待你回复", "等待您的回复", "等待用户回复", "等待你确认", "待你回复", "请告诉我",
            "waiting for your reply", "waiting for your response",
            "next you can", "next, you can", "you can now",
            "i suggest", "i recommend", "let me know if",
        ]

        var keptCount = clauseRanges.count
        while keptCount > 0 {
            let clause = stage[clauseRanges[keptCount - 1]].trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = clause.lowercased()
            if clause.isEmpty || fillerPatterns.contains(where: { lower.contains($0) }) {
                keptCount -= 1
            } else {
                break
            }
        }
        if keptCount == 0 {
            // A single sentence whose trailing comma-clause is filler (e.g. "已完成改动，等待你回复。")
            // keeps the factual prefix before that comma instead of discarding the whole stage.
            return stripTrailingCommaFiller(from: stage, fillerPatterns: fillerPatterns)
        }
        var result = String(stage[stage.startIndex..<clauseRanges[keptCount - 1].upperBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        result = stripTrailingCommaFiller(from: result, fillerPatterns: fillerPatterns)
        if keptCount < clauseRanges.count {
            if result.hasSuffix("；") || result.hasSuffix("，") {
                result = String(result.dropLast()) + "。"
            } else if result.hasSuffix(";") || result.hasSuffix(",") {
                result = String(result.dropLast()) + "."
            }
        }
        return result
    }

    private static func stripTrailingCommaFiller(from text: String, fillerPatterns: [String]) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return "" }
        let trailingPunct: Character? = (current.last == "。" || current.last == "." || current.last == "；" || current.last == ";")
            ? current.last
            : nil
        while let commaIndex = current.lastIndex(where: { $0 == "，" || $0 == "," }) {
            let tail = current[current.index(after: commaIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTail = tail.lowercased()
            guard fillerPatterns.contains(where: { lowerTail.contains($0) }) else { break }
            let commaChar = current[commaIndex]
            current = String(current[..<commaIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if current.isEmpty { return "" }
            if let punct = trailingPunct {
                if current.last != "。" && current.last != "." {
                    current.append(commaChar == "，" ? "。" : punct)
                }
            }
        }
        let lowerWhole = current.lowercased()
        if fillerPatterns.contains(where: { lowerWhole.contains($0) }) {
            return ""
        }
        return current
    }

    private static func isDisallowedCueText(_ text: String) -> Bool {
        if text.hasSuffix("?") || text.hasSuffix("？") {
            return true
        }
        let lower = text.lowercased()
        let metaPatterns = [
            "在这条对话中", "本次对话",
            "in this conversation", "in this chat",
            "the user asked", "as an ai", "need more context",
        ]
        return metaPatterns.contains { lower.contains($0) }
    }

    static func commitMessage(summary: String, patch: String, instructions: String, engine: Engine, directory: URL) async -> String? {
        let extra = instructions.isEmpty ? "" : "\nFollow these instructions too: \(instructions)\n"
        let prompt = """
        Write a git commit message for the changes below.
        Rules: an imperative subject line of at most 72 characters with no trailing period. \
        Optionally add a blank line and a few short bullet points. Reply with the message only, without code fences.
        \(extra)
        Changed files:
        \(summary.prefix(6_000))

        Patch:
        \(patch.prefix(40_000))
        """
        guard let text = await run(prompt, engine: engine, directory: directory, kind: .commit) else { return nil }
        let message = text
            .replacingOccurrences(of: "```", with: "")
            .trimmed
        return message.isEmpty ? nil : message
    }

    enum ReviewFailure: Error, CustomStringConvertible {
        case timedOut
        case exit(Int32)
        case launchFailed
        case cancelled
        case emptyOutput

        var description: String {
            switch self {
            case .timedOut: "timed out after 900s"
            // CLI output can echo the prompt or patch; retain only the exit code.
            case .exit(let code): "exit \(code)"
            case .launchFailed: "launch failed"
            case .cancelled: "cancelled"
            case .emptyOutput: "empty output"
            }
        }
    }

    static func review(
        _ prompt: String,
        engine: Engine,
        directory: URL,
        readableDirectories: [URL] = []
    ) async -> Result<String, ReviewFailure> {
        do {
            switch engine {
            case .claude(let executable, let environment, let model, let effort):
                var arguments = [
                    "-p", "--output-format", "json",
                    "--tools", "Read,Grep,Glob", "--allowedTools", "Read,Grep,Glob",
                    "--disable-slash-commands", "--strict-mcp-config", "--permission-mode", "dontAsk",
                    "--no-session-persistence",
                ]
                let basePath = directory.standardizedFileURL.path
                var seenPaths: Set<String> = [basePath]
                for url in readableDirectories {
                    let standardizedPath = url.standardizedFileURL.path
                    guard seenPaths.insert(standardizedPath).inserted else { continue }
                    arguments += ["--add-dir", url.path]
                }
                if let model, !model.isEmpty, model != "default" { arguments += ["--model", model] }
                if let effort, !effort.isEmpty { arguments += ["--effort", effort] }
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: environment, input: Data(prompt.utf8), timeout: 900,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parseClaudeJSON(partial.output, fallbackModel: model ?? "haiku", kind: .review).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parseClaudeJSON(result.output, fallbackModel: model ?? "haiku", kind: .review)
                OneShotUsageLedger.append(parsed.entries)
                if result.timedOut { return .failure(.timedOut) }
                guard result.succeeded, !parsed.isError else { return .failure(.exit(result.succeeded ? 1 : result.status)) }
                guard let text = parsed.text?.trimmed.nilIfEmpty else { return .failure(.emptyOutput) }
                return .success(text)
            case .codex(let executable, let environment, let model, let effort):
                let output = FileManager.default.temporaryDirectory.appendingPathComponent("tivano-\(UUID().uuidString).txt")
                defer { try? FileManager.default.removeItem(at: output) }
                var arguments = [
                    "exec", "--ephemeral", "--json", "--skip-git-repo-check", "-s", "read-only", "--model", model,
                ]
                if let effort, !effort.isEmpty { arguments += ["--config", "model_reasoning_effort=\"\(effort)\""] }
                arguments += CodexSession.oneShotConfigArguments
                arguments += ["--output-last-message", output.path, "-"]
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: environment, input: Data(prompt.utf8), timeout: 900,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parseCodexJSONL(partial.output, requestedModel: model, kind: .review).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parseCodexJSONL(result.output, requestedModel: model, kind: .review)
                OneShotUsageLedger.append(parsed.entries)
                if result.timedOut { return .failure(.timedOut) }
                guard result.succeeded else { return .failure(.exit(result.status)) }
                let fileText = (try? String(contentsOf: output, encoding: .utf8))?.trimmed.nilIfEmpty
                guard let text = fileText ?? parsed.fallbackText?.trimmed.nilIfEmpty else {
                    return .failure(.emptyOutput)
                }
                return .success(text)
            case .grok(let executable, let environment, let model, let effort):
                let promptFile = try writePromptFile(prompt)
                defer { try? FileManager.default.removeItem(at: promptFile) }
                var arguments = [
                    "--prompt-file", promptFile.path, "--output-format", "plain",
                    "--permission-mode", "dontAsk", "--disable-web-search",
                    "--cwd", directory.path,
                ]
                for path in uniqueReadableDirectoryPaths(base: directory, readableDirectories: readableDirectories) {
                    arguments += ["--add-dir", path]
                }
                if let model, !model.isEmpty, model != "default" { arguments += ["-m", model] }
                if let effort, !effort.isEmpty { arguments += ["--effort", effort] }
                let result = try await Shell.run(executable, arguments, in: directory, environment: environment, timeout: 900)
                if result.timedOut { return .failure(.timedOut) }
                guard result.succeeded else { return .failure(.exit(result.status)) }
                guard let text = result.trimmedOutput.nilIfEmpty else { return .failure(.emptyOutput) }
                return .success(text)
            case .pi(let executable, let environment, let model, let effort):
                var arguments = [
                    "-p", "--mode", "json", "--no-session", "--tools", "read,grep,find,ls", "--no-skills",
                    "--no-context-files", "--no-prompt-templates", "--no-themes",
                ]
                appendPiModelAndEffort(to: &arguments, model: model, effort: effort)
                var launchEnvironment = environment
                launchEnvironment["PI_SKIP_VERSION_CHECK"] = "1"
                let extraDirectories = uniqueReadableDirectoryPaths(base: directory, readableDirectories: readableDirectories)
                let effectivePrompt: String
                if extraDirectories.isEmpty {
                    effectivePrompt = prompt
                } else {
                    let directoryList = extraDirectories.map { "- \($0)" }.joined(separator: "\n")
                    effectivePrompt = """
                    \(prompt)

                    Additional readable directories you may inspect by absolute path:
                    \(directoryList)
                    """
                }
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: launchEnvironment, input: Data(effectivePrompt.utf8), timeout: 900,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parsePiJSONL(partial.output, fallbackModel: model, kind: .review).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parsePiJSONL(result.output, fallbackModel: model, kind: .review)
                OneShotUsageLedger.append(parsed.entries)
                if result.timedOut { return .failure(.timedOut) }
                guard result.succeeded else { return .failure(.exit(result.status)) }
                if parsed.terminalFailure != nil { return .failure(.exit(1)) }
                guard let text = parsed.text?.trimmed.nilIfEmpty else { return .failure(.emptyOutput) }
                return .success(text)
            case .antigravity(let executable, let environment, let model, let effort):
                guard await NetworkPath.isUsable() else { return .failure(.launchFailed) }
                // The request goes over stdin as one stream-json turn, never in the
                // arguments, so a large patch stays off the command line; agy exits at EOF.
                var arguments = [
                    "--input-format", "stream-json", "--output-format", "stream-json", "--mode", "plan",
                    "--add-dir", directory.path,
                ]
                let turn: [String: Any] = ["event": "user", "message": ["content": prompt]]
                var input = try JSONSerialization.data(withJSONObject: turn)
                input.append(0x0A)
                for path in uniqueReadableDirectoryPaths(base: directory, readableDirectories: readableDirectories) {
                    arguments += ["--add-dir", path]
                }
                if let model, !model.isEmpty, model != "default" { arguments += ["--model", model] }
                if let effort, !effort.isEmpty { arguments += ["--effort", effort] }

                let deadline = ContinuousClock.now.advanced(by: .seconds(900))
                for attempt in 0..<2 {
                    try Task.checkCancellation()
                    let remaining = ContinuousClock.now.duration(to: deadline).components
                    let remainingSeconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                    guard remainingSeconds > 1 else { return .failure(.timedOut) }

                    let result = try await Shell.run(executable, arguments, in: directory, environment: environment, input: input, timeout: remainingSeconds)
                    if result.timedOut { return .failure(.timedOut) }

                    // Judged like a chat turn, so a review agy recovered inside the turn
                    // (after an earlier model-call error) is kept rather than rerun.
                    let turn = AntigravitySession.oneShotReply(streamJSON: result.output)
                    let json = turn.result
                    let status = json?["status"]?.string
                    let finishedReason = json?["finished_reason"]?.string?.trimmed.nilIfEmpty
                    let jsonError = json?["error"]?.string?.trimmed.nilIfEmpty

                    if result.succeeded, let reply = turn.reply {
                        return .success(reply)
                    }

                    let stderrFirstLine = result.errorOutput.trimmed.split(whereSeparator: \.isNewline).first.map(String.init)
                    let isTransient = (stderrFirstLine.map { AntigravitySession.isTransientFailure($0) } == true)
                        || (jsonError.map { AntigravitySession.isTransientFailure($0) } == true)
                    if attempt == 0, isTransient {
                        let beforeSleep = ContinuousClock.now.duration(to: deadline).components
                        let secondsLeft = Double(beforeSleep.seconds) + Double(beforeSleep.attoseconds) / 1e18
                        if secondsLeft > 4 {
                            try Task.checkCancellation()
                            try await Task.sleep(for: .seconds(3))
                            try Task.checkCancellation()
                            guard await NetworkPath.isUsable() else { return .failure(.launchFailed) }
                            continue
                        }
                    }

                    if Task.isCancelled { return .failure(.cancelled) }
                    if finishedReason == "interrupted" || status == "CANCELED" || status == "INTERRUPTED" {
                        return .failure(.cancelled)
                    }
                    guard result.succeeded else { return .failure(.exit(result.status)) }
                    if status == "SUCCESS" { return .failure(.emptyOutput) }
                    if status != nil || jsonError != nil { return .failure(.exit(1)) }
                    return .failure(.emptyOutput)
                }
                return .failure(.emptyOutput)
            }
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.launchFailed)
        }
    }

    private static func run(_ prompt: String, engine: Engine, directory: URL, kind: OneShotUsageKind) async -> String? {
        await runDetailed(prompt, engine: engine, directory: directory, kind: kind).text
    }

    /// A failed run's reason with the first line of the CLI's error, such as "Not logged in".
    private static func failure(_ result: ShellResult) -> String {
        if result.timedOut { return "timed out" }
        let firstLine = result.errorOutput.trimmed.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) } ?? ""
        return firstLine.isEmpty ? "exit \(result.status)" : "exit \(result.status): \(firstLine)"
    }

    private static func runDetailed(_ prompt: String, engine: Engine, directory: URL, kind: OneShotUsageKind) async -> (text: String?, failure: String?) {
        do {
            switch engine {
            case .claude(let executable, let environment, let model, let effort):
                var arguments = [
                    "-p", "--output-format", "json", "--model", model ?? "haiku", "--tools", "",
                    "--disable-slash-commands", "--strict-mcp-config", "--permission-mode", "dontAsk",
                    "--no-session-persistence",
                ]
                if let effort, !effort.isEmpty { arguments += ["--effort", effort] }
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: environment, input: Data(prompt.utf8), timeout: 120,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parseClaudeJSON(partial.output, fallbackModel: model ?? "haiku", kind: kind).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parseClaudeJSON(result.output, fallbackModel: model ?? "haiku", kind: kind)
                OneShotUsageLedger.append(parsed.entries)
                guard !result.timedOut, result.succeeded else { return (nil, failure(result)) }
                if parsed.isError { return (nil, parsed.errorMessage ?? "claude error") }
                guard let text = parsed.text?.trimmed.nilIfEmpty else { return (nil, "empty output") }
                return (text, nil)
            case .codex(let executable, let environment, let model, let effort):
                let output = FileManager.default.temporaryDirectory.appendingPathComponent("tivano-\(UUID().uuidString).txt")
                defer { try? FileManager.default.removeItem(at: output) }
                var arguments = ["exec", "--ephemeral", "--json", "--skip-git-repo-check", "-s", "read-only", "--model", model]
                if let effort, !effort.isEmpty { arguments += ["--config", "model_reasoning_effort=\"\(effort)\""] }
                arguments += CodexSession.oneShotConfigArguments
                arguments += ["--output-last-message", output.path, "-"]
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: environment, input: Data(prompt.utf8), timeout: 180,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parseCodexJSONL(partial.output, requestedModel: model, kind: kind).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parseCodexJSONL(result.output, requestedModel: model, kind: kind)
                OneShotUsageLedger.append(parsed.entries)
                guard !result.timedOut, result.succeeded else { return (nil, failure(result)) }
                let fileText = (try? String(contentsOf: output, encoding: .utf8))?.trimmed.nilIfEmpty
                guard let text = fileText ?? parsed.fallbackText?.trimmed.nilIfEmpty else {
                    return (nil, "empty output")
                }
                return (text, nil)
            case .grok(let executable, let environment, let model, let effort):
                let promptFile = try writePromptFile(prompt)
                defer { try? FileManager.default.removeItem(at: promptFile) }
                var arguments = [
                    "--prompt-file", promptFile.path, "--output-format", "plain",
                    "--tools", "", "--permission-mode", "dontAsk", "--disable-web-search",
                    "--cwd", directory.path,
                ]
                if let model, !model.isEmpty, model != "default" { arguments += ["-m", model] }
                if let effort, !effort.isEmpty { arguments += ["--effort", effort] }
                let result = try await Shell.run(executable, arguments, in: directory, environment: environment, timeout: 120)
                guard !result.timedOut, result.succeeded else { return (nil, failure(result)) }
                guard let text = result.trimmedOutput.nilIfEmpty else { return (nil, "empty output") }
                return (text, nil)
            case .pi(let executable, let environment, let model, let effort):
                var arguments = [
                    "-p", "--mode", "json", "--no-session", "--no-tools", "--no-skills",
                    "--no-context-files", "--no-prompt-templates", "--no-themes",
                ]
                appendPiModelAndEffort(to: &arguments, model: model, effort: effort)
                var launchEnvironment = environment
                launchEnvironment["PI_SKIP_VERSION_CHECK"] = "1"
                let result = try await Shell.run(
                    executable, arguments, in: directory, environment: launchEnvironment, input: Data(prompt.utf8), timeout: 120,
                    onCancellation: { partial in
                        OneShotUsageLedger.append(OneShotUsageLedger.parsePiJSONL(partial.output, fallbackModel: model, kind: kind).entries)
                    }
                )
                let parsed = OneShotUsageLedger.parsePiJSONL(result.output, fallbackModel: model, kind: kind)
                OneShotUsageLedger.append(parsed.entries)
                guard !result.timedOut, result.succeeded else { return (nil, failure(result)) }
                if let stop = parsed.terminalFailure { return (nil, "pi stopped: \(stop)") }
                guard let text = parsed.text?.trimmed.nilIfEmpty else { return (nil, "empty output") }
                return (text, nil)
            case .antigravity:
                return (nil, "Antigravity is not offered for background text")
            }
        } catch {
            return (nil, "launch failed: \(error.localizedDescription)")
        }
    }

    private static func writePromptFile(_ prompt: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tivano-prompt-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(
            atPath: url.path,
            contents: Data(prompt.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    private static func uniqueReadableDirectoryPaths(base directory: URL, readableDirectories: [URL]) -> [String] {
        let basePath = directory.standardizedFileURL.path
        var seenPaths: Set<String> = [basePath]
        var paths: [String] = []
        for url in readableDirectories {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted else { continue }
            paths.append(url.path)
        }
        return paths
    }

    private static func appendPiModelAndEffort(to arguments: inout [String], model: String?, effort: String?) {
        if let model, !model.isEmpty, model != "default" {
            if let slash = model.firstIndex(of: "/") {
                let provider = String(model[..<slash])
                let modelID = String(model[model.index(after: slash)...])
                if !provider.isEmpty, !modelID.isEmpty {
                    arguments += ["--provider", provider, "--model", modelID]
                } else {
                    arguments += ["--model", model]
                }
            } else {
                arguments += ["--model", model]
            }
        }
        if let effort, !effort.isEmpty, PiCLI.thinkingLevels.contains(effort) {
            arguments += ["--thinking", effort]
        }
    }
}
