import Foundation

extension ThreadRuntime {
    func resolveProviderItemID(_ rawID: String, isFreshToolStart: Bool = false) -> String {
        turnItemIDResolver.resolve(
            rawID,
            activeTurnID: turnIDForNewRows,
            isFreshToolStart: isFreshToolStart
        ) { candidate in
            guard let entry = entryIndex[candidate] else { return nil }
            let isRunningTool: Bool
            if case .tool(let call) = entry.item.content {
                isRunningTool = call.status == .running
            } else {
                isRunningTool = false
            }
            return TurnItemIDResolver.ExistingEntryInfo(
                turnID: entry.item.turnID,
                isRunningTool: isRunningTool
            )
        }
    }

    /// Canonical voice segments replace repeated finals in the same turn (or while idle),
    /// while still scoping away from an earlier turn's completed row.
    func resolveVoiceItemID(_ id: String) -> String {
        if let existing = entryIndex[id], existing.item.turnID == turnIDForNewRows {
            return id
        }
        return resolveProviderItemID(id)
    }
}
