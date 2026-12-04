import Foundation

enum CommandCodeACP {
    static let modeMap = ACPSessionModeMap(
        plan: "plan",
        supervised: "default",
        autoAcceptEdits: "auto-accept",
        autoAcceptEditsWithoutShell: "default",
        auto: "auto-accept",
        fullAccess: "bypass",
        missingModeMessage: "Command Code did not advertise the requested permission mode. No prompt was sent."
    )

    static let minimumVersion = ACPMinimumVersion(
        major: 1,
        minor: 74,
        patch: 0,
        message: "Command Code needs cmd 1.74.0 or later for Tivano chats. Update Command Code and try again."
    )

    static let unauthenticatedMessage = "Command Code is not signed in. Run `cmd login` in Terminal, or add a Studio API key in Settings › Provider management › Command Code."

    static let rateLimitedFallbackMessage = "Command Code is rate limited. Wait for the window to reset, or buy on-demand credits, which are never throttled."

    static func isRateLimitMessage(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("rate limit") || lowered.contains("usage exceeded")
            || lowered.contains("window limit") || lowered.contains("usage limit")
    }
}

@MainActor
extension ACPSession {
    /// Applies a capability-declared `ACPSessionModeMap` unconditionally before the first
    /// prompt (since `currentModeId` can reflect a persisted CLI mode such as `bypass`) and
    /// whenever runtime or interaction mode changes. Probes (`applyingSelection == false`)
    /// never call `applySelection` and leave the persisted CLI mode untouched.
    func applyMappedSessionMode(interaction: InteractionMode, generation: UUID?) async throws -> Bool {
        guard let modeMap = configuration.provider.acpCapabilities.sessionModeMap else { return false }
        guard let connection, let sessionID else { throw ProviderError.notRunning }
        let wanted = modeMap.modeID(
            runtimeMode: runtimeMode,
            interaction: interaction,
            deniesShell: configuration.deniesShell
        )
        guard availableModeIDs.contains(wanted), modeConfigID != nil || hasModeAPI else {
            throw ProviderError.failed(AppText.localized(modeMap.missingModeMessage))
        }
        if !appliedSessionMode || wanted != currentMode {
            if let modeConfigID {
                try await setConfigOption(modeConfigID, value: wanted)
            } else {
                _ = try await deadlineRequest(connection, "session/set_mode", [
                    "sessionId": .string(sessionID),
                    "modeId": .string(wanted),
                ])
            }
            try checkSelectionActive(generation)
            appliedSessionMode = true
            currentMode = wanted
        }
        return true
    }

    func validateMinimumAgentVersion(_ initialized: JSONValue) throws {
        guard let minimum = configuration.provider.acpCapabilities.minimumVersion else { return }
        guard let raw = initialized["agentInfo"]?["version"]?.string?.trimmed, !raw.isEmpty,
              let parsed = Self.parsedAgentVersion(raw) else { return }
        if parsed < (minimum.major, minimum.minor, minimum.patch) {
            throw ProviderError.failed(AppText.localized(minimum.message))
        }
    }

    func mapCapabilityStartError(_ error: Error, tail: String) -> Error? {
        let capabilities = configuration.provider.acpCapabilities
        let evidence = [error.localizedDescription, tail]
            .map(\.trimmed)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if let minimum = capabilities.minimumVersion, Self.isUnsupportedACPSubcommand(evidence) {
            return ProviderError.failed(AppText.localized(minimum.message))
        }
        if let unauthenticated = capabilities.unauthenticatedMessage,
           let rpc = error as? RPCError,
           !rpc.isLocalClose,
           rpc.code == -32000,
           Self.isUnauthenticatedRPC(rpc) {
            return ProviderError.failed(AppText.localized(unauthenticated))
        }
        if capabilities.minimumVersion != nil || capabilities.unauthenticatedMessage != nil,
           let rpc = error as? RPCError,
           rpc.isLocalClose,
           let lines = TextCleanup.lastLines(tail),
           !lines.isEmpty {
            return ProviderError.failed(lines)
        }
        return nil
    }

    func emitTurnTokenSpend(_ usage: JSONValue?) {
        guard configuration.provider.acpCapabilities.reportsTurnUsage, let usage, !usage.isNull else { return }
        let input = usage["inputTokens"]?.int
        let output = usage["outputTokens"]?.int
        let cachedRead = usage["cachedReadTokens"]?.int
        let cachedWrite = usage["cachedWriteTokens"]?.int
        let reportedTotal = usage["totalTokens"]?.int
        let total = (reportedTotal ?? 0) > 0
            ? (reportedTotal ?? 0)
            : ((input ?? 0) + (output ?? 0) + (cachedRead ?? 0) + (cachedWrite ?? 0))
        guard total > 0 else { return }
        onEvent?(.tokenSpend(TokenSpend(
            provider: configuration.provider,
            totalTokens: total,
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cachedRead,
            model: (currentModel?.isEmpty == false ? currentModel : nil) ?? configuration.model
        )))
    }

    func mapCapabilityPromptError(_ error: Error) -> String? {
        let capabilities = configuration.provider.acpCapabilities
        guard let rpc = error as? RPCError, !rpc.isLocalClose else { return nil }
        if let unauthenticated = capabilities.unauthenticatedMessage,
           rpc.code == -32000,
           Self.isUnauthenticatedRPC(rpc) {
            return AppText.localized(unauthenticated)
        }
        if capabilities.emitsUsageLimitErrors, let limit = Self.usageLimitFailure(rpc) {
            onEvent?(.usageLimit(resetsAt: limit.resetsAt))
            return limit.message
        }
        return nil
    }

    private static func isUnauthenticatedRPC(_ rpc: RPCError) -> Bool {
        if rpc.message.localizedCaseInsensitiveContains("not authenticated") { return true }
        if rpc.data?["code"]?.string == "AUTH_REQUIRED" { return true }
        return false
    }

    private static func usageLimitFailure(_ rpc: RPCError) -> (resetsAt: Date?, message: String)? {
        let data = rpc.data
        let isStructured = data?["kind"]?.string == "usage_limit"
        let isMessageLimit = CommandCodeACP.isRateLimitMessage(rpc.message)
        guard isStructured || isMessageLimit else { return nil }
        let resetsAt = parseUsageLimitResetDate(data)
        let rpcText = rpc.message.trimmed
        let dataText = data?["message"]?.string?.trimmed
        let genericMessages: Set<String> = ["", "Internal error", "The agent returned an error."]
        let message: String
        if !genericMessages.contains(rpcText) {
            message = rpcText
        } else if let dataText, !genericMessages.contains(dataText) {
            message = dataText
        } else {
            message = AppText.localized(CommandCodeACP.rateLimitedFallbackMessage)
        }
        return (resetsAt, message)
    }

    static func parseUsageLimitResetDate(_ data: JSONValue?) -> Date? {
        guard let data, !data.isNull else { return nil }
        let candidates: [JSONValue?] = [
            data["resetsAt"],
            data["resetAt"],
            data["usageLimit"]?["resetsAt"],
            data["usageLimit"]?["resetAt"],
            data["window"]?["resetsAt"],
            data["window"]?["resetAt"],
        ]
        for candidate in candidates {
            if let date = parseResetTimestamp(candidate) { return date }
        }
        return nil
    }

    private static func parseResetTimestamp(_ value: JSONValue?) -> Date? {
        guard let value, !value.isNull else { return nil }
        if let raw = value.double, raw.isFinite, raw > 0 {
            let seconds = raw > 1e11 ? raw / 1_000 : raw
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = value.string?.trimmed, !text.isEmpty else { return nil }
        if let raw = Double(text), raw.isFinite, raw > 0 {
            let seconds = raw > 1e11 ? raw / 1_000 : raw
            return Date(timeIntervalSince1970: seconds)
        }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    private static func parsedAgentVersion(_ version: String) -> (Int, Int, Int)? {
        var cleaned = version.trimmed
        if cleaned.first == "v" || cleaned.first == "V" {
            let next = cleaned.dropFirst()
            if next.first?.isNumber == true { cleaned = String(next) }
        }
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else { return nil }
        let patchPart = parts[2]
        let patchDigits = patchPart.prefix { $0.isASCII && $0.isNumber }
        let patchSuffix = patchPart.dropFirst(patchDigits.count)
        guard !patchDigits.isEmpty,
              patchSuffix.isEmpty || patchSuffix.first == "-" || patchSuffix.first == "+",
              let patch = Int(patchDigits) else { return nil }
        return (major, minor, patch)
    }

    static func isUnsupportedACPSubcommand(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("unknown command") || lowered.contains("unknown subcommand")
            || lowered.contains("unrecognized command") || lowered.contains("invalid subcommand")
            || lowered.contains("unknown argument") || lowered.contains("unexpected argument") {
            return lowered.contains("acp") || lowered.contains("usage") || lowered.contains("cmd")
        }
        if lowered.contains("invalid command") && lowered.contains("acp") {
            return true
        }
        if lowered.contains("usage:") && (lowered.contains("cmd ") || lowered.contains("command-code") || lowered.contains("--output-format")) {
            return true
        }
        if lowered.contains("run 'cmd --help'") || lowered.contains("run \"cmd --help\"") {
            return true
        }
        return false
    }
}
