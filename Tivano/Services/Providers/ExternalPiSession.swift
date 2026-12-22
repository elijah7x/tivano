import Foundation

/// External `pi` CLI session: adds opt-in usage snapshots over `tivano-usage.v1`,
/// debounced on-demand usage refresh, per-turn token spend/cost reporting, and usage-limit
/// detection while keeping the shared `PiSession` base untouched for `TivanoCodeSession`.
@MainActor
final class ExternalPiSession: PiSession {
    private var supportsUsageRefresh = false
    private var lastUsageRefreshRequestAt: Date?

    override func prepareLaunch() throws -> (arguments: [String], environment: [String: String]) {
        var launch = try super.prepareLaunch()
        if !CaptureRun.isEnabled && !configuration.isEphemeral {
            launch.environment["TIVANO_PI_USAGE_CACHE"] = PiCLI.supportDirectory.appendingPathComponent("usage-cache.json").path
        }
        return launch
    }

    override func prepareTurn(_ input: TurnInput, preparation: UUID, process: any RPCChannel) async throws -> Bool {
        if let wanted = input.model, !wanted.isEmpty, wanted != model, let slash = wanted.firstIndex(of: "/") {
            let newProvider = String(wanted[..<slash])
            let oldProvider = model.flatMap { current in
                current.firstIndex(of: "/").map { String(current[..<$0]) }
            }
            if oldProvider != newProvider {
                supportsUsageRefresh = false
                onEvent?(.piUsage(nil))
            }
        }
        return try await super.prepareTurn(input, preparation: preparation, process: process)
    }

    override func handleUnmatchedResponse(id: String, message: JSONValue) {
        if id.hasPrefix("tivano-usage-refresh-") { return }
        super.handleUnmatchedResponse(id: id, message: message)
    }

    override func didFinishAssistantMessage(_ message: JSONValue) {
        super.didFinishAssistantMessage(message)
        if message["stopReason"]?.string == "error", let error = turnError, UsageLimitSignal.matches(error) {
            onEvent?(.usageLimit(resetsAt: UsageLimitSignal.resetTime(in: error)))
        }
        let usage = message["usage"] ?? .null
        let input = usage["input"]?.int ?? usage["inputTokens"]?.int ?? 0
        let output = usage["output"]?.int ?? usage["outputTokens"]?.int ?? 0
        let cacheRead = usage["cacheRead"]?.int ?? usage["cacheReadTokens"]?.int ?? 0
        let cacheWrite = usage["cacheWrite"]?.int ?? usage["cacheWriteTokens"]?.int ?? 0
        let promptTokens = input.addingClamped(cacheRead).addingClamped(cacheWrite)
        let total = usage["totalTokens"]?.int ?? promptTokens.addingClamped(output)
        if total > 0 || promptTokens > 0 || output > 0 {
            onEvent?(.tokenSpend(TokenSpend(
                provider: .pi,
                totalTokens: total,
                inputTokens: promptTokens > 0 ? promptTokens : nil,
                outputTokens: output > 0 ? output : nil,
                cachedInputTokens: cacheRead > 0 ? cacheRead : nil,
                model: model
            )))
        }
        if let cost = usage["cost"]?["total"]?.double, cost.isFinite, cost > 0 {
            onEvent?(.sessionCost(cost))
        }
    }

    override func handleStatus(key: String, text: String?) {
        guard key == PiUsageSnapshot.statusKey else { return }
        guard let text else {
            supportsUsageRefresh = false
            onEvent?(.piUsage(nil))
            return
        }
        let snapshot = PiUsageSnapshot.parse(text)
        supportsUsageRefresh = snapshot?.refreshable ?? false
        onEvent?(.piUsage(snapshot))
    }

    func requestUsageRefresh() {
        guard isRunning, supportsUsageRefresh, !turnActive, preparationID == nil, let process else { return }
        let now = Date()
        if let last = lastUsageRefreshRequestAt {
            let elapsed = now.timeIntervalSince(last)
            if elapsed >= 0, elapsed < 10 { return }
        }
        lastUsageRefreshRequestAt = now
        process.send([
            "id": .string("tivano-usage-refresh-\(UUID().uuidString)"),
            "type": .string("prompt"),
            "message": .string("/tivano-usage-refresh"),
        ], completion: nil)
    }
}
