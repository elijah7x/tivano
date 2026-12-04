import Foundation

struct MiniMaxACPState {
    var agentVersion: String?
    var permissionConfigID: String?
    var permissionValues: Set<String> = []
    var permissionIsProcessScoped: Bool = false
    var currentPermission: String?
    var effortValues: Set<String> = []
    var hasEmptyVariantBug: Bool = false
    /// Probe sessions (catalog/effort discovery) never send prompts and never touch
    /// the persisted permission mode.
    var appliesPermission: Bool = false
    var permissionGuarded: Bool = false
    var checkedLegacyPermissionRestore: Bool = false
    var restoreTask: Task<Void, Never>?

    init() {}
}

/// mcode's `session/set_config_option` for `permissionMode` persists the value into the
/// user's global ~/.minimax/config.yaml on builds before 0.7.7 (where `_meta["minimax-code/scope"]`
/// is not `"process"`): whatever a Tivano thread last set becomes the terminal mcode default.
/// The guard records the mode mcode reported before Tivano first wrote it — the record survives
/// a crash — and has the last live MiniMax session write it back before its process closes.
@MainActor
private enum MiniMaxPermissionGuard {
    private static let defaultsKey = "miniMaxOriginalPermissionMode"
    private static var live: Set<ObjectIdentifier> = []
    private static var defaults: UserDefaults { CaptureRun.defaults ?? .standard }

    /// The user's mode recorded before Tivano's first write; nil while nothing is owed.
    static var recordedOriginal: String? { defaults.string(forKey: defaultsKey) }

    /// A session's first permission write files the mode mcode reported at session start —
    /// unless a record already exists: a live sibling's original or a dead session's
    /// unrestored one, both still the user's own value.
    static func begin(_ session: ACPSession, reported current: String?) {
        if recordedOriginal == nil, let current {
            defaults.set(current, forKey: defaultsKey)
        }
        live.insert(ObjectIdentifier(session))
    }

    /// Deregisters the session and returns the recorded mode when it was the last live
    /// one; the caller restores it while the connection still answers. When it cannot,
    /// the record stays on file for the next session's write.
    static func end(_ session: ACPSession) -> String? {
        live.remove(ObjectIdentifier(session))
        return live.isEmpty ? recordedOriginal : nil
    }

    static func clear() {
        defaults.removeObject(forKey: defaultsKey)
    }
}

@MainActor
private final class MiniMaxAuthPhase {
    var current = "initialize"
}

@MainActor
extension ACPSession {
    private static var miniMaxAuthenticationRequired: ProviderError {
        .failed(AppText.localized("MiniMax Code requires authentication for its selected route. Check the MiniMax Code authentication status in Settings."))
    }

    /// Compares a numeric `major.minor.patch` version prefix (ignoring trailing `-pre`/`+build`
    /// metadata). Returns `false` when `version` is `nil` or unparseable (such as `"offline"`).
    static func miniMaxVersion(_ version: String?, isAtLeast major: Int, _ minor: Int, _ patch: Int) -> Bool {
        guard let trimmed = version?.trimmed, !trimmed.isEmpty else { return false }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return false }
        guard !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              !parts[1].isEmpty, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let parsedMajor = Int(parts[0]),
              let parsedMinor = Int(parts[1]) else {
            return false
        }
        let patchPart = parts[2]
        let patchDigits = patchPart.prefix { $0.isASCII && $0.isNumber }
        let patchSuffix = patchPart.dropFirst(patchDigits.count)
        guard !patchDigits.isEmpty,
              patchSuffix.isEmpty || patchSuffix.first == "-" || patchSuffix.first == "+",
              let parsedPatch = Int(patchDigits) else {
            return false
        }
        return (parsedMajor, parsedMinor, parsedPatch) >= (major, minor, patch)
    }

    func validateMiniMaxHandshake(
        _ initialized: JSONValue,
        executable: URL,
        environment: [String: String]
    ) async throws {
        guard configuration.provider == .minimaxCode else { return }
        guard initialized["protocolVersion"]?.int == 1,
              initialized["agentInfo"]?["name"]?.string == "minimax-code" else {
            throw ProviderError.failed(AppText.localized("MiniMax Code returned an unsupported ACP handshake."))
        }
        let version = initialized["agentInfo"]?["version"]?.string
        miniMaxState.agentVersion = version
        miniMaxState.hasEmptyVariantBug = false
        // 0.6.12's Token Plan route rejects advertised empty variants with
        // "Invalid model reasoning"; its API-key route accepts them.
        if version == "0.6.12",
           let snapshot = try? await Shell.run(executable, ["provider", "list", "--json"], environment: environment, timeout: 20),
           snapshot.succeeded, let root = JSONValue.parse(snapshot.stdout) {
            miniMaxState.hasEmptyVariantBug = root["minimaxModelSource"]?.string == "token_plan"
        }
    }

    /// Inspects `mcode provider list --json` and, for the Token Plan OAuth route, runs an
    /// ACP `initialize` + `authenticate` check; passing local route checks is not proof that
    /// a remote model accepted the credential.
    static func minimaxCodeAuthentication(executable: URL, environment: [String: String]) async -> (auth: ProviderStatus.Auth, message: String?) {
        let authPhase = MiniMaxAuthPhase()
        do {
            // The documented snapshot exposes credential-presence metadata, not raw keys.
            // An unsigned OAuth route must not override a configured external route.
            let snapshot = try await Shell.run(executable, ["provider", "list", "--json"], environment: environment, timeout: 20)
            guard snapshot.succeeded, let root = JSONValue.parse(snapshot.stdout),
                  let providers = root["providers"]?.array else {
                return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
            }
            let externalKinds: Set<String> = ["custom", "public", "subscription", "codex-oauth"]
            let active = providers.first {
                guard let kind = $0["kind"]?.string else { return false }
                return externalKinds.contains(kind) && $0["active"]?.bool == true
            } ?? providers.first { $0["active"]?.bool == true }

            switch active?["kind"]?.string {
            case "minimax-api-key":
                guard let hasKey = active?["hasApiKey"]?.bool else {
                    return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
                }
                if hasKey {
                    let isGlobal = Self.isMiniMaxGlobalRegion(environment: environment)
                    return (.signedIn(AppText.localized(isGlobal ? "API key (Global)" : "API key (China)")), nil)
                }
                return (.signedOut, AppText.localized("The selected API-key route has no key. Run mcode provider set-minimax-key."))

            case "custom":
                guard let hasKey = active?["hasApiKey"]?.bool else {
                    return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
                }
                return hasKey
                    ? (.signedIn(AppText.localized("API key")), nil)
                    : (.signedOut, AppText.localized("The selected API-key route has no key. Run mcode provider set-minimax-key."))

            case "public", "subscription":
                let modelAccess = active?["modelAccess"].flatMap { $0.isNull ? nil : $0 }
                let status = modelAccess?["status"]?.string?.lowercased()
                let unauthenticatedStatuses: Set<String> = [
                    "disconnected", "unauthenticated", "expired", "missing", "revoked", "error", "failed",
                ]
                if let status, unauthenticatedStatuses.contains(status) {
                    return (.signedOut, AppText.localized("The selected provider route in mcode needs authentication. Open mcode to sign in or configure it."))
                }
                if modelAccess == nil && active?["hasApiKey"]?.bool == false {
                    return (.signedOut, AppText.localized("The selected provider route in mcode needs authentication. Open mcode to sign in or configure it."))
                }
                if modelAccess != nil || active?["hasApiKey"]?.bool == true {
                    return (.signedIn(AppText.localized("Managed provider")), nil)
                }
                return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))

            case "codex-oauth":
                switch active?["status"]?["state"]?.string?.lowercased() {
                case "connected":
                    return (.signedIn("OpenAI Codex"), nil)
                case "disconnected", "pending", "failed":
                    return (.signedOut, AppText.localized("The selected OpenAI Codex route in mcode needs sign-in. Open mcode to connect it."))
                default:
                    return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
                }

            case "minimax-oauth":
                let process = StdioProcess(
                    executable: executable,
                    arguments: ["acp"],
                    directory: FileManager.default.temporaryDirectory,
                    environment: environment,
                    rejectsInvalidJSON: true
                )
                let connection = JSONRPCConnection(process: process, sendsVersion: true, strictResponses: true)
                defer { connection.close() }
                try connection.start()
                return try await withDeadline(seconds: 30, provider: "MiniMax Code", operation: "authenticate") {
                    let initialized = try await connection.request("initialize", [
                        "protocolVersion": 1,
                        "clientCapabilities": ["auth": ["terminal": true]],
                        "clientInfo": ["name": "tivano", "title": "Tivano", "version": .string(AppInfo.version)],
                    ])
                    guard initialized["protocolVersion"]?.int == 1,
                          initialized["agentInfo"]?["name"]?.string == "minimax-code" else {
                        throw ProviderError.failed(AppText.localized("MiniMax Code returned an unsupported ACP handshake."))
                    }
                    let authMethods = (initialized["authMethods"]?.array ?? []).compactMap { $0["id"]?.string }
                    let isGlobalRegion = Self.isMiniMaxGlobalRegion(environment: environment)
                    let methodID = (isGlobalRegion && authMethods.contains("minimax-code-login-global"))
                        ? "minimax-code-login-global"
                        : "minimax-code-login"
                    authPhase.current = "authenticate"
                    let result = try await connection.request("authenticate", ["methodId": .string(methodID)])
                    guard result.object != nil else {
                        throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                    }
                    return (.signedIn(AppText.localized(isGlobalRegion ? "Token Plan (Global)" : "Token Plan (China)")), nil)
                }

            default:
                return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
            }
        } catch let error as RPCError where !error.isLocalClose && error.code == -32000
            && error.message.localizedCaseInsensitiveContains("authentication required") {
            return (.signedOut, nil)
        } catch let error as RPCError {
            return (.unknown, String(
                format: AppText.localized("MiniMax Code authentication could not be checked: %@"),
                Self.miniMaxFailure(error, operation: authPhase.current)
            ))
        } catch let error as SessionDeadlineError {
            return (.unknown, String(
                format: AppText.localized("MiniMax Code authentication could not be checked: %@"),
                error.localizedDescription
            ))
        } catch let error as ProviderError {
            return (.unknown, String(
                format: AppText.localized("MiniMax Code authentication could not be checked: %@"),
                error.localizedDescription
            ))
        } catch {
            return (.unknown, AppText.localized("MiniMax Code authentication could not be checked."))
        }
    }

    static func miniMaxLoginCommand(environment: [String: String]) -> String {
        isMiniMaxGlobalRegion(environment: environment) ? "mcode login --region global" : "mcode login"
    }

    private static func miniMaxDataDirectory(environment: [String: String]) -> URL {
        if let custom = environment["MINIMAX_DATA_DIR"]?.trimmed.nilIfEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        if let custom = environment["MAVIS_DATA_DIR"]?.trimmed.nilIfEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let home = environment["HOME"]?.trimmed.nilIfEmpty ?? LoginEnvironment.homeDirectory
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".minimax", isDirectory: true)
    }

    private static func isMiniMaxGlobalRegion(environment: [String: String]) -> Bool {
        if let envRegion = environment["MAVIS_REGION"]?.trimmed.lowercased() {
            if envRegion == "en" || envRegion == "global" { return true }
            if envRegion == "cn" { return false }
        }
        let regionFile = miniMaxDataDirectory(environment: environment)
            .appendingPathComponent("preferences", isDirectory: true)
            .appendingPathComponent("mcode-region.json")
        guard let data = try? Data(contentsOf: regionFile),
              let root = JSONValue.parse(data),
              let regions = root["regions"] else {
            return false
        }
        let buildEnv = environment["MAVIS_BUILD_ENV"]?.trimmed.nilIfEmpty
        let selected = buildEnv.flatMap { regions[$0]?.string?.trimmed.nilIfEmpty }
            ?? regions["prod"]?.string?.trimmed.nilIfEmpty
        guard let region = selected?.lowercased() else { return false }
        return region == "en" || region == "global"
    }

    // mcode wraps ordinary exceptions in error.data.details. Never display that
    // arbitrary text (or stderr); only classify known causes into fixed messages.
    static func miniMaxFailure(_ error: RPCError, operation: String) -> String {
        if error.isLocalClose {
            switch error.localCloseKind {
            case .invalidJSON, .invalidEnvelope:
                return String(
                    format: AppText.localized("MiniMax Code wrote unexpected output on its ACP stream during %@. Check for shell startup output or update MiniMax Code."),
                    operation
                )
            case .outputBacklog:
                return String(
                    format: AppText.localized("MiniMax Code exceeded the ACP output buffer during %@."),
                    operation
                )
            case .exited(let status?) where status != 0:
                return String(
                    format: AppText.localized("MiniMax Code exited unexpectedly during %@ (exit status %d). Check the CLI diagnostics for details."),
                    operation,
                    Int(status)
                )
            default:
                return String(
                    format: AppText.localized("MiniMax Code exited before completing %@. Check the CLI diagnostics for details."),
                    operation
                )
            }
        }
        let evidence = [error.message, error.data?["details"]?.string,
                        error.data?["message"]?.string, error.data?["code"]?.string]
            .compactMap { $0 }.joined(separator: "\n").lowercased()
        let reason: String
        if error.code == -32000 && error.message.localizedCaseInsensitiveContains("authentication required") {
            reason = miniMaxAuthenticationRequired.localizedDescription
        } else if evidence.contains("auth.login_required") {
            reason = AppText.localized("MiniMax Code requires authentication for its selected route. Check the MiniMax Code authentication status in Settings.")
        } else if error.data?["details"]?.string == "Invalid model reasoning" {
            reason = AppText.localized("This MiniMax Code version rejected the model variant. Choose a thinking variant, or update MiniMax Code.")
        } else if evidence.contains("econnrefused") || evidence.contains("enotfound")
                    || evidence.contains("fetch failed") || evidence.contains("etimedout") {
            reason = AppText.localized("MiniMax Code could not reach its service. Check the CLI network and proxy settings.")
        } else {
            reason = AppText.localized("MiniMax Code could not complete this operation. This error does not establish that you are signed out. Check the CLI diagnostics for details.")
        }
        return String(format: AppText.localized("MiniMax Code failed during %@ (ACP %d). %@"), operation, error.code, reason)
    }

    func applyMiniMaxPermissions() async throws {
        // Catalog and effort probes never send prompts and must not touch the
        // persisted mode either.
        guard miniMaxState.appliesPermission else { return }
        let wanted: String = switch runtimeMode {
        case .supervised, .autoAcceptEdits: "default"
        case .auto: "auto"
        case .fullAccess: "bypassPermissions"
        }
        guard let id = miniMaxState.permissionConfigID, miniMaxState.permissionValues.contains(wanted) else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested permission mode. No prompt was sent."))
        }
        if Self.miniMaxVersion(miniMaxState.agentVersion, isAtLeast: 0, 7, 7),
           miniMaxState.permissionIsProcessScoped {
            reconcileLegacyMiniMaxPermissionGuard()
            if miniMaxState.currentPermission != wanted {
                try await setConfigOption(id, value: wanted)
            }
        } else {
            if !miniMaxState.permissionGuarded {
                miniMaxState.permissionGuarded = true
                MiniMaxPermissionGuard.begin(self, reported: miniMaxState.currentPermission)
            }
            // The setter writes ~/.minimax/config.yaml on pre-0.7.7 builds, so it runs only when
            // mcode does not already report the wanted mode — or when an earlier run still owes
            // the file a restore and writing the wanted mode itself returns the file to the user.
            let original = MiniMaxPermissionGuard.recordedOriginal
            if miniMaxState.currentPermission != wanted || (original != nil && original != miniMaxState.currentPermission) {
                try await setConfigOption(id, value: wanted)
            }
        }
        guard miniMaxState.currentPermission == wanted else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not confirm the requested permission mode. No prompt was sent."))
        }
    }

    /// Checks for an unrestored pre-0.7.7 permission record against the initial mode mcode
    /// loaded from `~/.minimax/config.yaml` (before this process mutates its own mode).
    /// Clears the record once the persisted mode matches `original`; otherwise warns the user
    /// because 0.7.7+ ACP setters are strictly per-process and cannot rewrite `config.yaml`.
    private func reconcileLegacyMiniMaxPermissionGuard() {
        guard !miniMaxState.checkedLegacyPermissionRestore else { return }
        miniMaxState.checkedLegacyPermissionRestore = true
        guard let original = MiniMaxPermissionGuard.recordedOriginal,
              let reported = miniMaxState.currentPermission else { return }
        if reported == original {
            MiniMaxPermissionGuard.clear()
        } else {
            onEvent?(.notice(Notice(
                level: .warning,
                message: String(
                    format: AppText.localized("An earlier MiniMax Code session left the CLI's saved permission mode as %@ instead of %@. MiniMax Code 0.7.7+ keeps ACP permission changes per-process, so restore your preferred mode in terminal mcode."),
                    reported,
                    original
                )
            )))
        }
    }

    func stopMiniMaxPermissionGuard() -> Bool {
        if miniMaxState.permissionGuarded {
            miniMaxState.permissionGuarded = false
            if let original = MiniMaxPermissionGuard.end(self) {
                if original == miniMaxState.currentPermission {
                    MiniMaxPermissionGuard.clear()
                } else if let connection, !connection.isClosed {
                    // The last live session puts the user's mode back while its CLI
                    // still answers; a dead one keeps the record for the next session.
                    miniMaxState.restoreTask = Task { [weak self] in
                        await self?.restoreMiniMaxPermission(original)
                        connection.close()
                    }
                }
            }
        }
        // An in-flight restore owns the close, so a repeated stop leaves it to finish.
        return miniMaxState.restoreTask != nil
    }

    func awaitMiniMaxRestore() async {
        await miniMaxState.restoreTask?.value
        miniMaxState.restoreTask = nil
    }

    /// Best-effort write of the user's own mode before the session's process closes,
    /// bounded so a stuck CLI cannot hold stop. Cleared only when mcode confirms it;
    /// a failure keeps the record for the next session to restore.
    private func restoreMiniMaxPermission(_ original: String) async {
        guard let id = miniMaxState.permissionConfigID, miniMaxState.permissionValues.contains(original) else { return }
        if (try? await withDeadline(seconds: 2, provider: configuration.provider.displayName, operation: "session/set_config_option") {
            try await self.setConfigOption(id, value: original)
        }) != nil {
            MiniMaxPermissionGuard.clear()
        }
    }

    func handleMiniMaxClose() -> Bool {
        guard configuration.provider == .minimaxCode else { return false }
        connection?.close()
        if miniMaxState.permissionGuarded {
            // The process is gone before any restore write could run; the recorded
            // mode stays on file for the next session to put back.
            miniMaxState.permissionGuarded = false
            _ = MiniMaxPermissionGuard.end(self)
        }
        // start() owns its thrown error; an explicit stop has no second failure.
        guard !isStarting, !isStopping else { return true }
        let detail = AppText.localized("MiniMax Code exited before completing the operation. Check the CLI diagnostics for details.")
        if promptActive {
            finishMiniMaxPrompt(nil, error: ProviderError.failed(detail))
        } else {
            onEvent?(.exited(error: detail))
        }
        return true
    }

    func probeMiniMaxModelEfforts() async throws {
        guard let original = currentModel else { return }
        var discovered = models
        if Self.miniMaxVersion(miniMaxState.agentVersion, isAtLeast: 0, 7, 10),
           let configID = modelConfigID {
            for index in discovered.indices where discovered[index].id != original {
                try Task.checkCancellation()
                let id = discovered[index].id
                do {
                    try await setConfigOption(configID, value: id)
                    guard currentModel == id, let option = models.first(where: { $0.id == id }) else {
                        throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                    }
                    discovered[index].efforts = option.efforts
                    discovered[index].defaultEffort = option.defaultEffort
                } catch {
                    if error is CancellationError { throw error }
                    try Task.checkCancellation()
                    NSLog("MiniMax effort probe failed for %@: %@", id, error.localizedDescription)
                }
            }
            for index in discovered.indices {
                discovered[index].isDefault = (discovered[index].id == original)
            }
            models = discovered
            return
        }
        // Pre-0.7.10 builds carry the previous model's effort into a new selection, which
        // can hide the next model's control. Probe each in a fresh session.
        for index in discovered.indices where discovered[index].id != original {
            try Task.checkCancellation()
            let probe = ACPSession(configuration: configuration)
            do {
                _ = try await probe.start(applyingSelection: false)
                guard let configID = probe.modelConfigID else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                }
                let id = discovered[index].id
                try await probe.setConfigOption(configID, value: id)
                guard probe.currentModel == id, let option = probe.models.first(where: { $0.id == id }) else {
                    throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
                }
                discovered[index].efforts = option.efforts
                discovered[index].defaultEffort = option.defaultEffort
                await probe.stopAndWait(timeout: 5)
            } catch {
                await probe.stopAndWait(timeout: 5)
                if error is CancellationError { throw error }
                try Task.checkCancellation()
                NSLog("MiniMax effort probe failed for %@: %@", discovered[index].id, error.localizedDescription)
            }
        }
        models = discovered
    }

    func emitMiniMaxTokenSpend(_ usage: JSONValue?) {
        guard configuration.provider == .minimaxCode, let usage, !usage.isNull else { return }
        let input = usage["inputTokens"]?.int
        let output = usage["outputTokens"]?.int
        let thought = usage["thoughtTokens"]?.int
        let cachedRead = usage["cachedReadTokens"]?.int
        let reportedTotal = usage["totalTokens"]?.int
        let total = (reportedTotal ?? 0) > 0
            ? (reportedTotal ?? 0)
            : ((input ?? 0) + (output ?? 0) + (thought ?? 0))
        guard total > 0 else { return }
        onEvent?(.tokenSpend(TokenSpend(
            provider: .minimaxCode,
            totalTokens: total,
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cachedRead,
            model: (currentModel?.isEmpty == false ? currentModel : nil) ?? configuration.model
        )))
    }

    // MARK: - Config options & selection helpers

    func resetMiniMaxConfigOptions() {
        guard configuration.provider == .minimaxCode else { return }
        // ACP config_option_update replaces the complete option list.
        modelConfigID = nil
        currentModel = nil
        currentEffort = nil
        models = []
        miniMaxState.permissionConfigID = nil
        miniMaxState.permissionValues = []
        miniMaxState.permissionIsProcessScoped = false
        miniMaxState.currentPermission = nil
        miniMaxState.effortValues = []
    }

    func shouldSkipMiniMaxConfigOption(_ option: JSONValue) -> Bool {
        configuration.provider == .minimaxCode && option["type"]?.string != "select"
    }

    func applyMiniMaxPermissionOption(_ option: JSONValue, id: String, values: [JSONValue], current: String?) -> Bool {
        guard configuration.provider == .minimaxCode, id == "permissionMode" else { return false }
        miniMaxState.permissionConfigID = id
        miniMaxState.permissionValues = Set(values.compactMap { $0["value"]?.string })
        miniMaxState.permissionIsProcessScoped = option["_meta"]?["minimax-code/scope"]?.string == "process"
        miniMaxState.currentPermission = current
        return true
    }

    func shouldSkipMiniMaxModelOption(_ rawID: String) -> Bool {
        miniMaxState.hasEmptyVariantBug && rawID.hasSuffix(":v:") && rawID != currentModel
    }

    func applyMiniMaxEffortOption(id: String, scale: [String], current: String?) -> [String]? {
        guard configuration.provider == .minimaxCode else { return nil }
        guard !scale.isEmpty else { return [] }
        effortConfigID = id
        currentEffort = current.flatMap { scale.contains($0) ? $0 : nil }
        miniMaxState.effortValues = Set(scale)
        return scale
    }

    func validateMiniMaxModelSelection(_ model: String) throws {
        guard configuration.provider == .minimaxCode else { return }
        if miniMaxState.hasEmptyVariantBug, model.hasSuffix(":v:"), model != currentModel {
            throw ProviderError.failed(AppText.localized("This MiniMax Code version rejected the model variant. Choose a thinking variant, or update MiniMax Code."))
        }
        if modelConfigID == nil || !models.contains(where: { $0.id == model }) {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested model. Refresh its models and choose one again."))
        }
    }

    func confirmMiniMaxModelSelection(_ wireID: String) throws {
        guard configuration.provider == .minimaxCode else { return }
        guard sameSelectedModel(wireID, currentModel) else {
            throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
        }
    }

    func validateMiniMaxEffortSelection(_ effort: String?) throws {
        guard configuration.provider == .minimaxCode, let effort, !effort.isEmpty else { return }
        guard effortConfigID != nil, miniMaxState.effortValues.contains(effort) else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested reasoning effort."))
        }
    }

    func confirmMiniMaxEffortSelection(_ effort: String) throws {
        guard configuration.provider == .minimaxCode else { return }
        guard currentEffort == effort else {
            throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
        }
    }

    func validateMiniMaxModeSelection(_ wantedMode: String?) throws {
        guard configuration.provider == .minimaxCode else { return }
        guard let wantedMode, availableModeIDs.contains(wantedMode) else {
            throw ProviderError.failed(AppText.localized("MiniMax Code did not advertise the requested interaction mode."))
        }
    }

    func validateMiniMaxConfigResult(_ result: JSONValue) throws {
        guard configuration.provider == .minimaxCode else { return }
        guard result["configOptions"]?.array != nil else {
            throw ProviderError.failed(AppText.localized("MiniMax Code returned an invalid ACP result."))
        }
    }

    func miniMaxRawToolOutput(_ raw: JSONValue) -> String? {
        guard configuration.provider == .minimaxCode else { return nil }
        // MiniMax's ACP projector carries tool.output directly in rawOutput;
        // not every tool produces a structuredPreview or stdout dictionary.
        return raw.string ?? String(decoding: raw.data(), as: UTF8.self)
    }
}
