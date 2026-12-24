import Foundation

extension AppModel {
    /// The chats most likely to be opened next, whose columns are worth building while the
    /// reader is idle: the rows either side, the one archiving this chat would open, and the
    /// chats that finished a turn unread.
    func prebuildCandidates(around id: UUID) -> [UUID] {
        var candidates = neighbors(of: id)
        if let next = archiveSuccessor(of: id) { candidates.append(next) }
        candidates += threads.lazy
            .filter { $0.hasUnread && !$0.isArchived && !$0.isHelper && !$0.isHydraHead }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(2)
            .map(\.id)
        var seen: Set<UUID> = [id]
        return candidates.filter { seen.insert($0).inserted }
    }
}
