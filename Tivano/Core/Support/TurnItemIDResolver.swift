import Foundation

/// Scopes every incoming provider item ID to the active turn so provider-recycled
/// message, reasoning, tool, or plan IDs can never mutate a historical turn or collide
/// later when partial history loading pulls older turns off disk.
struct TurnItemIDResolver: Sendable {
    struct ExistingEntryInfo: Equatable, Sendable {
        let turnID: UUID?
        let isRunningTool: Bool
    }

    private var aliases: [String: String] = [:]
    private var collisionCounter: UInt64 = 0
    private let launchNonce = String(UUID().uuidString.prefix(6)).lowercased()

    mutating func reset() {
        aliases.removeAll(keepingCapacity: true)
    }

    func mappedID(for rawID: String) -> String {
        aliases[rawID] ?? rawID
    }

    mutating func resolve(
        _ rawID: String,
        activeTurnID: UUID?,
        isFreshToolStart: Bool = false,
        existing: (String) -> ExistingEntryInfo?
    ) -> String {
        if !isFreshToolStart, let mapped = aliases[rawID] {
            return mapped
        }

        if let activeTurnID {
            let scoped = aliases[rawID] ?? scopedBase(for: rawID, activeTurnID: activeTurnID)
            if let info = existing(scoped) {
                if isFreshToolStart {
                    if info.turnID == activeTurnID, info.isRunningTool {
                        aliases[rawID] = scoped
                        return scoped
                    }
                    return allocateScopedID(for: rawID, activeTurnID: activeTurnID, existing: existing)
                }
                if info.turnID == activeTurnID {
                    aliases[rawID] = scoped
                    return scoped
                }
                return allocateScopedID(for: rawID, activeTurnID: activeTurnID, existing: existing)
            }
            if !isFreshToolStart, let rawInfo = existing(rawID), rawInfo.turnID == activeTurnID {
                return rawID
            }
            if isFreshToolStart, let rawInfo = existing(rawID), rawInfo.turnID == activeTurnID, rawInfo.isRunningTool {
                return rawID
            }
            aliases[rawID] = scoped
            return scoped
        }

        if let info = existing(rawID), !isFreshToolStart, info.isRunningTool {
            return rawID
        }
        return allocateScopedID(for: rawID, activeTurnID: nil, existing: existing)
    }

    private func scopedBase(for rawID: String, activeTurnID: UUID) -> String {
        "\(rawID)#\(String(activeTurnID.uuidString.prefix(8)).lowercased())"
    }

    private mutating func allocateScopedID(
        for rawID: String,
        activeTurnID: UUID?,
        existing: (String) -> ExistingEntryInfo?
    ) -> String {
        let base: String
        if let activeTurnID {
            base = scopedBase(for: rawID, activeTurnID: activeTurnID)
        } else {
            collisionCounter &+= 1
            base = "\(rawID)#c\(collisionCounter)-\(launchNonce)"
        }
        if existing(base) == nil {
            aliases[rawID] = base
            return base
        }
        var suffix = 2
        while true {
            let scoped = "\(base)-\(suffix)"
            if existing(scoped) == nil {
                aliases[rawID] = scoped
                return scoped
            }
            suffix += 1
        }
    }
}
