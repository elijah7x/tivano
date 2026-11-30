import Foundation

struct AntigravityACPState {
    var logURL: URL?
    var logTailer: AntigravityLogTailer?
    var emittedRetryAttempts: Set<Int> = []
    var modelValues: Set<String> = []
    /// Suffixed ids from session/new's `models` (`gemini-4-neon-high`), for session/set_model.
    var modelIDs: Set<String> = []
    var reportedModels: Set<String> = []
    var effortValues: Set<String> = []

    init() {}
}

@MainActor
extension ACPSession {
    /// `agy acp` ignores the launch directory without `--add-dir`; Full access is a
    /// launch flag, every other mode is a session mode set after session/new.
    func antigravityLaunchArguments(logFileURL: URL?) -> [String] {
        var arguments = ["acp", "--add-dir", workingDirectory]
        var seenDirs: Set<String> = [workingDirectory]
        for directory in configuration.additionalDirectories where !directory.isEmpty && seenDirs.insert(directory).inserted {
            arguments += ["--add-dir", directory]
        }
        if let logFileURL {
            arguments += ["--log-file", logFileURL.path]
        }
        if configuration.runtimeMode == .fullAccess {
            arguments.append("--dangerously-skip-permissions")
        }
        return arguments
    }

    func startAntigravityLogTailer(logFileURL: URL?) {
        guard configuration.provider == .antigravity, let logFileURL else { return }
        antigravityLogTailer?.shutDown()
        antigravityLogTailer = AntigravityLogTailer(url: logFileURL) { [weak self] line in
            guard let retry = AntigravitySession.parseRetryDetails(line) else { return }
            Task { @MainActor [weak self] in
                self?.emitAntigravityRetryNotice(attempt: retry.attempt, reason: retry.reason, labelKey: retry.labelKey)
            }
        }
    }

    func authenticateAntigravity(_ connection: JSONRPCConnection, tail: String) async throws -> JSONValue {
        let methodID = authMethods.contains("oauth-personal") ? "oauth-personal" : authMethods[0]
        do {
            _ = try await deadlineRequest(connection, "authenticate", ["methodId": .string(methodID)])
        } catch {
            if error is CancellationError { throw error }
            let tail = (process?.errorTail).flatMap { $0.isEmpty ? nil : $0 } ?? tail
            // Map startup deadlines to the retryable timeout message while keeping loginHint inline.
            if error is SessionDeadlineError {
                throw Self.antigravityStartError(error, tail: tail)
            }
            let evidence = Self.antigravityErrorText(error, tail: tail)
            throw ProviderError.failed(AntigravitySession.loginHint(in: evidence) ?? error.localizedDescription)
        }
        do {
            return try await openSession(connection)
        } catch {
            if error is CancellationError { throw error }
            let tail = (process?.errorTail).flatMap { $0.isEmpty ? nil : $0 } ?? tail
            throw Self.antigravityStartError(error, tail: tail)
        }
    }

    func applyAntigravityModels(_ state: JSONValue) -> Bool {
        guard configuration.provider == .antigravity else { return false }
        antigravityState.modelIDs = Set((state["availableModels"]?.array ?? []).compactMap { $0["modelId"]?.string })
        return true
    }

    func resetAntigravityConfigOptions() {
        guard configuration.provider == .antigravity else { return }
        antigravityState.effortValues = []
        currentEffort = nil
    }

    func applyAntigravityModelOption(_ values: [JSONValue]) -> Bool {
        guard configuration.provider == .antigravity else { return false }
        antigravityState.modelValues = Set(values.compactMap { $0["value"]?.string })
        return true
    }

    func recordAntigravityEffortScale(_ scale: [String]) {
        guard configuration.provider == .antigravity else { return }
        antigravityState.effortValues = Set(scale)
    }

    func updateAntigravitySelection(
        model: String?,
        effort: String?,
        interaction: InteractionMode,
        generation: UUID?
    ) async throws {
        guard let connection, let sessionID else { throw ProviderError.notRunning }
        let catalog = AntigravitySession.addingSeedRows(configuration.modelCatalog, seed: ProviderRegistry.antigravitySeed)
        let normalized = AntigravitySession.normalize(model: model, effort: effort, catalog: catalog)
        var targetModel = normalized.model
        var targetEffort = normalized.effort
        if let resolved = targetModel {
            // Longest suffix first so `-xhigh` is not matched as `-high`.
            for knownEffort in AntigravitySession.efforts.sorted(by: { $0.count > $1.count }) {
                let suffix = "-\(knownEffort)"
                if resolved.hasSuffix(suffix) {
                    let base = String(resolved.dropLast(suffix.count))
                    if antigravityState.modelValues.contains(base) {
                        targetModel = base
                        if targetEffort == nil {
                            targetEffort = knownEffort
                        }
                        break
                    }
                }
            }
        }
        // Normalizing leaves out an effort equal to the model's default, which suits the
        // CLI's `--effort` but not a live session: there the previous model's level would
        // carry over. The session is always told a level, the model's default included.
        let modelRow = catalog.first { $0.id == (targetModel ?? model) }
        let effortCandidates = [targetEffort, effort, modelRow?.defaultEffort].compactMap { $0 }.filter { !$0.isEmpty }
        if let targetModel, !targetModel.isEmpty, targetModel != currentModel {
            let suffixed = effortCandidates.first.map { "\(targetModel)-\($0)" }
            if let modelConfigID, antigravityState.modelValues.contains(targetModel) {
                try await setConfigOption(modelConfigID, value: targetModel)
                try checkSelectionActive(generation)
                currentModel = targetModel
            } else if let wireID = [suffixed, normalized.model, targetModel].compactMap({ $0 }).first(where: antigravityState.modelIDs.contains) {
                // Agents that list models only through ACP's model API take the full variant id.
                _ = try await deadlineRequest(connection, "session/set_model", ["sessionId": .string(sessionID), "modelId": .string(wireID)])
                try checkSelectionActive(generation)
                currentModel = wireID
            } else if antigravityState.reportedModels.insert(targetModel).inserted {
                // The catalog can name a model this agy no longer offers; say so instead of
                // letting the turn run on another model unannounced.
                onEvent?(.notice(Notice(level: .warning, message: String(
                    format: AppText.localized("Antigravity does not offer %@ right now, so this turn uses %@. Refresh Antigravity's models in Settings and choose one again."),
                    targetModel, currentModel ?? AppText.localized("its default model")))))
            }
        }
        if let effortConfigID,
           let wantedEffort = effortCandidates.first(where: antigravityState.effortValues.contains),
           wantedEffort != currentEffort {
            try await setConfigOption(effortConfigID, value: wantedEffort)
            try checkSelectionActive(generation)
            currentEffort = wantedEffort
        }
        let wantedMode: String
        if interaction == .plan {
            wantedMode = "plan"
        } else {
            wantedMode = switch runtimeMode {
            case .supervised: "default"
            case .autoAcceptEdits: "accept-edits"
            case .auto: "auto"
            case .fullAccess: "default"
            }
        }
        // A missing mode would leave the turn in whatever mode the session already has,
        // which can be more permissive than the one asked for.
        guard availableModeIDs.contains(wantedMode) else {
            throw ProviderError.failed(AppText.localized("Antigravity did not offer the requested permission or plan mode. Update the Antigravity CLI and try again."))
        }
        if wantedMode != currentMode {
            if let modeConfigID {
                try await setConfigOption(modeConfigID, value: wantedMode)
            } else if hasModeAPI {
                _ = try await deadlineRequest(connection, "session/set_mode", ["sessionId": .string(sessionID), "modeId": .string(wantedMode)])
            }
            try checkSelectionActive(generation)
            currentMode = wantedMode
        }
    }

    func emitAntigravityRetryNotice(attempt: Int, reason: String, labelKey: String) {
        guard promptActive, !isStopping else { return }
        guard antigravityEmittedRetryAttempts.insert(attempt).inserted else { return }
        onEvent?(.notice(AntigravitySession.retryNotice(attempt: attempt, reason: reason, labelKey: labelKey)))
    }

    static func antigravityErrorText(_ error: Error, tail: String = "") -> String {
        var candidates: [String] = [error.localizedDescription]
        if let rpc = error as? RPCError, let data = rpc.data {
            candidates.append(contentsOf: [
                data.string,
                data["details"]?.string,
                data["detail"]?.string,
                data["message"]?.string,
                data.compactString,
            ].compactMap { $0 })
        }
        candidates.append(tail)
        // RPCError.data fields often repeat error.localizedDescription; drop blanks and duplicates before joining.
        var seen = Set<String>()
        var parts: [String] = []
        for raw in candidates {
            let trimmed = raw.trimmed
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            parts.append(trimmed)
        }
        return parts.joined(separator: "\n")
    }

    static func isUnsupportedOldAgy(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("unknown command") || lowered.contains("unknown subcommand") || lowered.contains("unrecognized command") {
            return lowered.contains("acp") || lowered.contains("agy") || lowered.contains("usage")
        }
        if lowered.contains("invalid command") && lowered.contains("acp") {
            return true
        }
        if lowered.contains("usage:") && (lowered.contains("agy") || lowered.contains("available commands") || lowered.contains("--input-format")) {
            return true
        }
        if lowered.contains("run 'agy --help'") || lowered.contains("run \"agy --help\"") {
            return true
        }
        return false
    }

    static func antigravityStartError(_ error: Error, tail: String) -> Error {
        // Reuse the localized timeout key recognized by isTransientFailure so slow starts retry.
        if error is SessionDeadlineError {
            return ProviderError.failed(AppText.localized("Antigravity did not finish starting in time."))
        }
        let evidence = antigravityErrorText(error, tail: tail)
        if isUnsupportedOldAgy(evidence) {
            return ProviderError.failed(AppText.localized("Antigravity needs agy 1.5.0 or later for Tivano chats. Update the Antigravity CLI and try again."))
        }
        if let hint = AntigravitySession.loginHint(in: evidence) {
            return ProviderError.failed(hint)
        }
        return error
    }

    func handleAntigravityClose(_ tail: String) -> Bool {
        guard configuration.provider == .antigravity else { return false }
        antigravityLogTailer?.shutDown()
        antigravityLogTailer = nil
        let detail: String?
        if Self.isUnsupportedOldAgy(tail) {
            detail = AppText.localized("Antigravity needs agy 1.5.0 or later for Tivano chats. Update the Antigravity CLI and try again.")
        } else if let hint = AntigravitySession.loginHint(in: tail) {
            detail = hint
        } else {
            detail = TextCleanup.lastLines(tail)
        }
        if promptActive {
            finishAntigravityPrompt(nil, error: ProviderError.failed(detail ?? AppText.localized("The agent exited.")))
        }
        guard !isStopping else { return true }
        onEvent?(.exited(error: detail))
        return true
    }
}
