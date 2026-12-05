import Foundation

// Older turns a history load could neither read nor copy aside. A save deletes every turn file
// its head no longer lists (see `DiskWriter.writeThread`), so these stay listed in every save,
// ahead of the turns that did load and in their own order, and are never rewritten: no save
// marks them dirty. They are saved flagged `unread`, so the next open's recent read leaves them
// to the older-turn read, which reads them, or copies them aside, as it would have this time.
//
// A history that would neither read nor move aside is held instead (`DiskWriter.hold`): while
// held, no save of the thread writes or prunes its files, and deleting it moves them into
// `Unreadable/` until nothing remains in `threads/`.
extension ThreadRuntime {
    /// The unread turns whose files are still on disk: a listed turn with no file fails every
    /// save, and nothing of it is left to keep.
    nonisolated static func unreadTurnsOnDisk(_ threadID: UUID, _ references: [ThreadTurnReference]) -> [ThreadTurnReference] {
        references.filter { FileManager.default.fileExists(atPath: Storage.turnURL(threadID, $0.id).path) }
    }

    /// Keeps the turns the load could not read for `snapshotForSave`, which lists them first,
    /// flagged so the next open's recent read skips them.
    func keepUnreadTurns(_ references: [ThreadTurnReference]) {
        historyUnreadTurns = references.map { reference in
            var kept = reference
            kept.unread = true
            return kept
        }
    }

    /// The writer holds this thread: no save of it reaches the disk while held.
    var historyHeld: Bool { DiskWriter.shared.isHolding(threadID) }

    /// True when the last timeline entry is already a notice with `message`, so reopening a
    /// chat whose unread turns still fail does not append and save the same warning again.
    func historyNoticeShown(_ message: String) -> Bool {
        guard let last = entries.last, case .notice(let notice) = last.item.content else { return false }
        return notice.message == message
    }

    /// The warning a load that could not read the whole history leaves in the timeline, or nil
    /// when it read everything. `partly`: only older turns failed, and the newer ones loaded.
    /// `held`: the writer holds the thread, whatever this load managed, so nothing is saved.
    static func historyUnreadableNotice(keptAt: URL?, partly: Bool, held: Bool) -> String? {
        if held {
            return Chrome.localized("This chat's history couldn't be read or moved aside. Tivano left the files where they are and won't save changes to this chat.")
        }
        if let keptAt {
            return String(format: Chrome.localized(partly
                ? "Older parts of this chat couldn't be read. Tivano kept the files in %@."
                : "This chat's history couldn't be read. Tivano kept the files in %@."), keptAt.path)
        }
        // The copy aside failed: the files stay put, and the saves keep listing them.
        return partly ? Chrome.localized("Older parts of this chat couldn't be read. Tivano left the files where they are.") : nil
    }
}
