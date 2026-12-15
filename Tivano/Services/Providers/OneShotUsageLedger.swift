import Foundation

enum OneShotUsageKind: String, Sendable, Codable {
    case review
    case title
    case prediction
    case cue
    case commit
}

struct OneShotUsageEntry: Equatable, Sendable, Codable {
    var schemaVersion: Int = 1
    var id: String
    var timestamp: String
    var source: String
    var model: String
    var kind: String
    var input: Int64
    var cacheRead: Int64
    var cacheWrite: Int64
    var cacheWrite1h: Int64
    var output: Int64
    var reasoning: Int64
    var reasoningKnown: Bool

    var totalTokens: Int64 {
        input + cacheRead + cacheWrite + output + reasoning
    }
}

/// Privacy-safe append-only ledger of aggregate token usage from ephemeral one-shot CLI runs
/// (`codex`, `claude`, and `pi` only; never `grok` or `antigravity`).
enum OneShotUsageLedger {
    private static let allowedSources: Set<String> = ["codex", "claude", "pi"]
    private static let writeLock = NSLock()
    private static let timestampStyle = Date.ISO8601FormatStyle()

    // MARK: - Parsers

    static func parseCodexJSONL(
        _ stdout: String,
        requestedModel: String,
        kind: OneShotUsageKind,
        now: Date = .now,
        idGenerator: () -> String = { UUID().uuidString }
    ) -> (entries: [OneShotUsageEntry], fallbackText: String?) {
        var fallbackText: String?
        var totalInput: Int64 = 0
        var totalCacheRead: Int64 = 0
        var totalCacheWrite: Int64 = 0
        var totalOutput: Int64 = 0
        var totalReasoning: Int64 = 0
        var usageCount = 0
        var allReasoningKnown = true

        for lineData in splitASCIILines(stdout) {
            guard let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let type = object["type"] as? String else {
                continue
            }

            if type == "item.completed",
               let item = object["item"] as? [String: Any],
               (item["type"] as? String) == "agent_message",
               let text = item["text"] as? String {
                fallbackText = text
                continue
            }

            if type == "turn.completed",
               let usage = object["usage"] as? [String: Any] {
                let rawIn = max(0, int64Value(usage["input_tokens"]) ?? 0)
                let cacheRead = max(0, int64Value(usage["cached_input_tokens"]) ?? 0)
                let cacheWrite = max(0, int64Value(usage["cache_write_input_tokens"]) ?? 0)
                let rawOut = max(0, int64Value(usage["output_tokens"]) ?? 0)
                let reasoningOpt = int64Value(usage["reasoning_output_tokens"])
                let reasoning = max(0, reasoningOpt ?? 0)

                let afterCacheRead = rawIn > cacheRead ? rawIn - cacheRead : 0
                let uncachedIn = afterCacheRead > cacheWrite ? afterCacheRead - cacheWrite : 0
                let nonReasoningOut = rawOut > reasoning ? rawOut - reasoning : 0

                totalInput += uncachedIn
                totalCacheRead += cacheRead
                totalCacheWrite += cacheWrite
                totalOutput += nonReasoningOut
                totalReasoning += reasoning
                usageCount += 1
                if reasoningOpt == nil {
                    allReasoningKnown = false
                }
            }
        }

        let trimmedModel = trimmedNonEmpty(requestedModel)
        let total = totalInput + totalCacheRead + totalCacheWrite + totalOutput + totalReasoning
        guard let model = trimmedModel, total > 0 else {
            return ([], fallbackText)
        }

        let entry = OneShotUsageEntry(
            schemaVersion: 1,
            id: idGenerator(),
            timestamp: formatTimestamp(now),
            source: "codex",
            model: model,
            kind: kind.rawValue,
            input: totalInput,
            cacheRead: totalCacheRead,
            cacheWrite: totalCacheWrite,
            cacheWrite1h: 0,
            output: totalOutput,
            reasoning: totalReasoning,
            reasoningKnown: usageCount > 0 && allReasoningKnown
        )
        return ([entry], fallbackText)
    }

    static func parseClaudeJSON(
        _ stdout: String,
        fallbackModel: String,
        kind: OneShotUsageKind,
        now: Date = .now,
        idGenerator: () -> String = { UUID().uuidString }
    ) -> (text: String?, isError: Bool, errorMessage: String?, entries: [OneShotUsageEntry]) {
        guard let root = decodeClaudeResultObject(stdout) else {
            return (nil, false, nil, [])
        }

        let text = trimmedNonEmpty(root["result"] as? String)
        let subtype = root["subtype"] as? String
        let isError = (boolValue(root["is_error"]) == true) || (subtype != nil && subtype != "success")

        let errorMessage: String?
        if isError {
            let errorField = trimmedNonEmpty(root["error"] as? String)
            let joinedErrors: String?
            if let errors = root["errors"] as? [Any] {
                let parts = errors.compactMap { trimmedNonEmpty($0 as? String) }
                joinedErrors = parts.isEmpty ? nil : parts.joined(separator: "; ")
            } else {
                joinedErrors = nil
            }
            errorMessage = text ?? errorField ?? joinedErrors ?? trimmedNonEmpty(subtype)
        } else {
            errorMessage = nil
        }

        let timestamp = formatTimestamp(now)
        let topLevelUsage = root["usage"] as? [String: Any]
        let topLevelCacheCreation = topLevelUsage?["cache_creation"] as? [String: Any]
        let topLevelCacheWrite1h = max(0, int64Value(topLevelCacheCreation?["ephemeral_1h_input_tokens"]) ?? 0)
        var entries: [OneShotUsageEntry] = []
        var hasExplicitCacheWrite1h: [Bool] = []

        if let modelUsage = root["modelUsage"] as? [String: Any] {
            for rawModel in modelUsage.keys.sorted() {
                guard let resolvedModel = trimmedNonEmpty(rawModel),
                      let stats = modelUsage[rawModel] as? [String: Any] else {
                    continue
                }
                let input = max(0, int64Value(stats["inputTokens"]) ?? 0)
                let cacheRead = max(0, int64Value(stats["cacheReadInputTokens"]) ?? 0)
                let cacheWrite = max(0, int64Value(stats["cacheCreationInputTokens"]) ?? 0)
                let nestedCacheCreation = stats["cacheCreation"] as? [String: Any]
                let explicitCacheWrite1h = int64Value(stats["cacheCreationEphemeral1hInputTokens"])
                    ?? int64Value(nestedCacheCreation?["ephemeral_1h_input_tokens"])
                let cacheWrite1h = min(cacheWrite, max(0, explicitCacheWrite1h ?? 0))
                let output = max(0, int64Value(stats["outputTokens"]) ?? 0)
                let total = input + cacheRead + cacheWrite + output
                guard total > 0 else { continue }

                entries.append(
                    OneShotUsageEntry(
                        schemaVersion: 1,
                        id: idGenerator(),
                        timestamp: timestamp,
                        source: "claude",
                        model: resolvedModel,
                        kind: kind.rawValue,
                        input: input,
                        cacheRead: cacheRead,
                        cacheWrite: cacheWrite,
                        cacheWrite1h: cacheWrite1h,
                        output: output,
                        reasoning: 0,
                        reasoningKnown: false
                    )
                )
                hasExplicitCacheWrite1h.append(explicitCacheWrite1h != nil)
            }
        }

        if !entries.isEmpty, topLevelCacheWrite1h > 0 {
            let explicitSum = entries.indices
                .filter { hasExplicitCacheWrite1h[$0] }
                .reduce(Int64(0)) { $0 + entries[$1].cacheWrite1h }
            let remaining1h = topLevelCacheWrite1h > explicitSum ? topLevelCacheWrite1h - explicitSum : 0
            let candidates = entries.indices.filter { !hasExplicitCacheWrite1h[$0] && entries[$0].cacheWrite > 0 }
            if remaining1h > 0, !candidates.isEmpty {
                if candidates.count == 1 {
                    let index = candidates[0]
                    entries[index].cacheWrite1h = min(entries[index].cacheWrite, remaining1h)
                } else {
                    let candidateCacheWriteTotal = candidates.reduce(Int64(0)) { $0 + entries[$1].cacheWrite }
                    if remaining1h >= candidateCacheWriteTotal {
                        for index in candidates {
                            entries[index].cacheWrite1h = entries[index].cacheWrite
                        }
                    }
                }
            }
        }

        if entries.isEmpty,
           let usage = topLevelUsage,
           let resolvedModel = trimmedNonEmpty(fallbackModel) {
            let input = max(0, int64Value(usage["input_tokens"]) ?? 0)
            let cacheRead = max(0, int64Value(usage["cache_read_input_tokens"]) ?? 0)
            let cacheWrite = max(0, int64Value(usage["cache_creation_input_tokens"]) ?? 0)
            let cacheWrite1h = min(cacheWrite, topLevelCacheWrite1h)
            let output = max(0, int64Value(usage["output_tokens"]) ?? 0)
            let total = input + cacheRead + cacheWrite + output
            if total > 0 {
                entries.append(
                    OneShotUsageEntry(
                        schemaVersion: 1,
                        id: idGenerator(),
                        timestamp: timestamp,
                        source: "claude",
                        model: resolvedModel,
                        kind: kind.rawValue,
                        input: input,
                        cacheRead: cacheRead,
                        cacheWrite: cacheWrite,
                        cacheWrite1h: cacheWrite1h,
                        output: output,
                        reasoning: 0,
                        reasoningKnown: false
                    )
                )
            }
        }

        return (text, isError, errorMessage, entries)
    }

    static func parsePiJSONL(
        _ stdout: String,
        fallbackModel: String?,
        kind: OneShotUsageKind,
        now: Date = .now,
        idGenerator: () -> String = { UUID().uuidString }
    ) -> (text: String?, terminalFailure: String?, entries: [OneShotUsageEntry]) {
        struct ModelAccumulator {
            var input: Int64 = 0
            var cacheRead: Int64 = 0
            var cacheWrite: Int64 = 0
            var cacheWrite1h: Int64 = 0
            var output: Int64 = 0
            var reasoning: Int64 = 0
            var blockCount: Int = 0
            var allReasoningKnown: Bool = true
        }

        let trimmedFallback = trimmedNonEmpty(fallbackModel)
        var lastText: String?
        var lastTerminalFailure: String?
        var accumulators: [String: ModelAccumulator] = [:]

        func accumulate(_ usage: [String: Any], primary: [String: Any], envelope: [String: Any]) {
            let resolvedModel = trimmedNonEmpty(primary["responseModel"] as? String)
                ?? trimmedNonEmpty(primary["model"] as? String)
                ?? trimmedNonEmpty(envelope["responseModel"] as? String)
                ?? trimmedNonEmpty(envelope["model"] as? String)
                ?? trimmedFallback
                ?? "unknown"

            let inputTokens = max(0, int64Value(usage["input"]) ?? int64Value(usage["inputTokens"]) ?? 0)
            let cacheRead = max(0, int64Value(usage["cacheRead"]) ?? int64Value(usage["cacheReadTokens"]) ?? 0)
            let cacheWrite = max(0, int64Value(usage["cacheWrite"]) ?? int64Value(usage["cacheWriteTokens"]) ?? 0)
            let cacheWrite1h = min(cacheWrite, max(0, int64Value(usage["cacheWrite1h"]) ?? int64Value(usage["cacheWrite1hTokens"]) ?? 0))
            let rawOut = max(0, int64Value(usage["output"]) ?? int64Value(usage["outputTokens"]) ?? 0)
            let reasoningOpt = int64Value(usage["reasoning"]) ?? int64Value(usage["reasoningTokens"])
            let reasoning = max(0, reasoningOpt ?? 0)
            let nonReasoningOut = rawOut > reasoning ? rawOut - reasoning : 0

            var acc = accumulators[resolvedModel, default: ModelAccumulator()]
            acc.input += inputTokens
            acc.cacheRead += cacheRead
            acc.cacheWrite += cacheWrite
            acc.cacheWrite1h += cacheWrite1h
            acc.output += nonReasoningOut
            acc.reasoning += reasoning
            acc.blockCount += 1
            if reasoningOpt == nil {
                acc.allReasoningKnown = false
            }
            accumulators[resolvedModel] = acc
        }

        for lineData in splitASCIILines(stdout) {
            guard let object = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let type = object["type"] as? String else {
                continue
            }

            if type == "message_end",
               let message = object["message"] as? [String: Any],
               let role = message["role"] as? String {
                if role == "assistant" {
                    let stopReason = message["stopReason"] as? String
                    if stopReason == "error" || stopReason == "aborted" || stopReason == "length" {
                        lastTerminalFailure = stopReason
                        lastText = nil
                    } else {
                        lastTerminalFailure = nil
                        lastText = extractPiAssistantText(from: message)
                    }

                    if let usage = message["usage"] as? [String: Any] {
                        accumulate(usage, primary: message, envelope: object)
                    }
                } else if role == "toolResult",
                          let usage = message["usage"] as? [String: Any] {
                    accumulate(usage, primary: message, envelope: object)
                }
            } else if type == "compaction_end",
                      let result = object["result"] as? [String: Any],
                      let usage = result["usage"] as? [String: Any] {
                accumulate(usage, primary: result, envelope: object)
            }
        }

        let timestamp = formatTimestamp(now)
        var entries: [OneShotUsageEntry] = []
        for model in accumulators.keys.sorted() {
            guard let acc = accumulators[model] else { continue }
            let total = acc.input + acc.cacheRead + acc.cacheWrite + acc.output + acc.reasoning
            guard total > 0 else { continue }

            entries.append(
                OneShotUsageEntry(
                    schemaVersion: 1,
                    id: idGenerator(),
                    timestamp: timestamp,
                    source: "pi",
                    model: model,
                    kind: kind.rawValue,
                    input: acc.input,
                    cacheRead: acc.cacheRead,
                    cacheWrite: acc.cacheWrite,
                    cacheWrite1h: acc.cacheWrite1h,
                    output: acc.output,
                    reasoning: acc.reasoning,
                    reasoningKnown: acc.blockCount > 0 && acc.allReasoningKnown
                )
            )
        }

        return (lastText, lastTerminalFailure, entries)
    }

    // MARK: - Append Writer

    static func append(
        _ entries: [OneShotUsageEntry],
        to fileURL: URL = StoragePaths.oneShotUsageLedgerURL
    ) {
        let valid = entries.filter { entry in
            entry.schemaVersion == 1
                && trimmedNonEmpty(entry.id) != nil
                && allowedSources.contains(entry.source)
                && trimmedNonEmpty(entry.model) != nil
                && entry.input >= 0
                && entry.cacheRead >= 0
                && entry.cacheWrite >= 0
                && entry.cacheWrite1h >= 0
                && entry.cacheWrite1h <= entry.cacheWrite
                && entry.output >= 0
                && entry.reasoning >= 0
                && entry.totalTokens > 0
        }
        guard !valid.isEmpty else { return }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var buffer = Data()
        for entry in valid {
            guard let encoded = try? encoder.encode(entry) else { continue }
            buffer.append(encoded)
            buffer.append(0x0A)
        }
        guard !buffer.isEmpty else { return }

        writeLock.lock()
        defer { writeLock.unlock() }

        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return
        }

        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = close(fd) }

        _ = fchmod(fd, mode_t(0o600))

        buffer.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var offset = 0
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if written == 0 { return }
                offset += written
                remaining -= written
            }
        }
    }

    // MARK: - Helpers

    private static func formatTimestamp(_ date: Date) -> String {
        timestampStyle.format(date)
    }

    /// Splits strictly on ASCII LF (`0x0A`), stripping optional trailing CR (`0x0D`),
    /// so `U+2028` / `U+2029` inside JSON strings remain intact.
    private static func splitASCIILines(_ text: String) -> [Data] {
        Data(text.utf8).split(separator: 0x0A, omittingEmptySubsequences: true).map { slice in
            if slice.last == 0x0D {
                return Data(slice.dropLast())
            }
            return Data(slice)
        }
    }

    private static func decodeClaudeResultObject(_ stdout: String) -> [String: Any]? {
        if let whole = try? JSONSerialization.jsonObject(with: Data(stdout.utf8)) {
            if let dict = whole as? [String: Any] {
                return dict
            }
            if let array = whole as? [Any] {
                for element in array.reversed() {
                    if let dict = element as? [String: Any], (dict["type"] as? String) == "result" {
                        return dict
                    }
                }
            }
        }

        for lineData in splitASCIILines(stdout).reversed() {
            guard let dict = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  (dict["type"] as? String) == "result" else {
                continue
            }
            return dict
        }
        return nil
    }

    private static func extractPiAssistantText(from message: [String: Any]) -> String? {
        if let blocks = message["content"] as? [Any] {
            let texts = blocks.compactMap { element -> String? in
                guard let block = element as? [String: Any],
                      (block["type"] as? String) == "text",
                      let text = block["text"] as? String else {
                    return nil
                }
                return text
            }
            let joined = texts.joined(separator: "\n")
            return joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : joined
        }
        if let content = message["content"] as? String {
            return content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : content
        }
        return nil
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite else { return nil }
        return number.int64Value
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }
}
