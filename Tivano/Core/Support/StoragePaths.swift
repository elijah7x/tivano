import Foundation

/// Storage locations that views need too; they live in Core because UI can't reach `Storage`.
enum StoragePaths {
    /// The capture run's storage during a capture, otherwise Application Support.
    nonisolated static let root: URL = {
        if let captures = CaptureRun.storageRoot { return captures }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent(AppInfo.libraryName, isDirectory: true)
        return url
    }()

    nonisolated static let taskWorkspacesRoot: URL = root.appendingPathComponent("task-workspaces", isDirectory: true)

    nonisolated static let hydraBackupsRoot: URL = root.appendingPathComponent("hydra-backups", isDirectory: true)

    nonisolated static func taskWorkspace(_ threadID: UUID) -> URL {
        taskWorkspacesRoot.appendingPathComponent(threadID.uuidString, isDirectory: true)
    }

    @discardableResult
    nonisolated static func ensureTaskWorkspace(_ threadID: UUID) throws -> URL {
        let url = taskWorkspace(threadID)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The user's window wallpaper, one file at a time.
    nonisolated static let wallpaperDirectory: URL = directory("wallpaper")

    /// Root folder for read-only markdown snapshots of referenced conversations.
    nonisolated static var threadRefsRoot: URL {
        root.appendingPathComponent("thread-refs", isDirectory: true)
    }

    /// Per-thread snapshot folder (`thread-refs/<ownerThreadID>/`) holding only snapshots referenced by that thread.
    nonisolated static func threadRefsDirectory(for ownerThreadID: UUID) -> URL {
        threadRefsRoot.appendingPathComponent(ownerThreadID.uuidString.lowercased(), isDirectory: true)
    }

    /// Append-only JSONL ledger of aggregate token usage from ephemeral one-shot CLI runs.
    nonisolated static var oneShotUsageLedgerURL: URL {
        root.appendingPathComponent("token-usage", isDirectory: true).appendingPathComponent("one-shot-usage.jsonl")
    }

    /// A folder under the root, created on first use.
    nonisolated static func directory(_ name: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
