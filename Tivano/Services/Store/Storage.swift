import Darwin
import Foundation
import Synchronization

/// Just enough of a stored thread to read the files a forwarded continuation points at:
/// the sweep runs over whole files as text, so only this key is ever decoded.
private struct StoredContinuation: Decodable {
    struct Continuation: Decodable {
        var attachments: [Attachment]?
    }

    var continuation: Continuation?
}

struct StoredTurn: Codable, Sendable {
    var turn: TurnRecord
    var items: [TimelineItem]
    var itemPositions: [String: Double]
}

private struct StoredTurnFile: Codable {
    // Keep the head's previous revision until the replacement head commits.
    var revisions: [String: StoredTurn] = [:]
}

struct ThreadSave: Sendable {
    var head: ThreadDocument
    var dirtyTurns: [UUID: StoredTurn]
}

enum LibraryLoad: Sendable {
    case loaded(Library)
    case recovered(Library, skipped: Int, quarantine: URL?, backup: URL, fromPrevious: Bool, secondaryQuarantine: URL? = nil, secondaryBackup: URL? = nil)
    case failed(Error)
}

/// Where the app keeps its library, thread histories and attachments.
enum Storage {
    static let root: URL = StoragePaths.root

    static let libraryURL: URL = root.appendingPathComponent("library.json")

    nonisolated static func hasStoredTurns(_ id: UUID) throws -> Bool {
        try DiskWriter.shared.readThreadSynchronously(for: id) {
            let url = threadURL(id)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let document = try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: url))
            return !document.turns.isEmpty || !(document.turnIndex ?? []).isEmpty
                || document.items.contains { if case .user = $0.content { return true }; return false }
        }
    }

    @concurrent
    static func hasStoredTurnsAsync(_ id: UUID) async throws -> Bool {
        try hasStoredTurns(id)
    }

    // Each directory is created on first use and its URL kept: the thread URL is taken on
    // every save, prefetch and delete, and a stat plus mkdir per call was pure waste.
    static let threadsDirectory: URL = directory("threads")

    static let attachmentsDirectory: URL = directory("attachments")

    static let worktreesDirectory: URL = stateDirectory("worktrees")

    /// Where a head's work is kept as a patch when it would not land in the checkout.
    static let patchesDirectory: URL = stateDirectory("patches")

    private static func stateDirectory(_ name: String) -> URL {
        let base = CaptureRun.storageRoot?.appendingPathComponent("state", isDirectory: true)
            ?? URL(fileURLWithPath: LoginEnvironment.homeDirectory)
                .appendingPathComponent(AppInfo.stateDirectoryName, isDirectory: true)
        let url = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func threadURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private static func directory(_ name: String) -> URL {
        StoragePaths.directory(name)
    }

    nonisolated static func loadLibraryRecovering(fillReports: ((inout Library) -> Void)? = nil) -> LibraryLoad {
        struct HotMetadataProbe: Decodable {
            var writeGeneration: UInt64?
            var hasColdPartition: Bool?
        }
        struct ColdLibraryPayload: Decodable {
            var threads: [ChatThread]
            var writeGeneration: UInt64?
            var migratingHotDigest: String?
            var knownProjectIDs: [UUID]?
            var knownHotThreadIDs: [UUID]?
        }
        struct ColdMetadataProbe: Decodable {
            var writeGeneration: UInt64?
            var migratingHotDigest: String?
            var knownProjectIDs: [UUID]?
            var knownHotThreadIDs: [UUID]?
        }
        struct RecoveryInfo {
            var skipped: Int
            var quarantine: URL?
            var backup: URL
            var fromPrevious: Bool
        }
        func partitionDigest(_ data: Data) -> String {
            var h1: UInt64 = 0xcbf29ce484222325
            var h2: UInt64 = 0x84222325cbf29ce4
            data.withUnsafeBytes { raw in
                let count = raw.count
                var offset = 0
                while offset + 8 <= count {
                    let word = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                    h1 = (h1 ^ word) &* 0x100000001b3
                    h2 = (((h2 << 13) | (h2 >> 51)) ^ word) &* 0x9e3779b97f4a7c15
                    offset += 8
                }
                while offset < count {
                    let byte = UInt64(raw[offset])
                    h1 = (h1 ^ byte) &* 0x100000001b3
                    h2 = (((h2 << 7) | (h2 >> 57)) ^ byte) &* 0x9e3779b97f4a7c15
                    offset += 1
                }
            }
            return "\(data.count)-\(String(h1, radix: 16))-\(String(h2, radix: 16))"
        }

        let previousURL = root.appendingPathComponent("library-previous.json")
        let coldURL = root.appendingPathComponent("library-cold.json")
        let coldPreviousURL = root.appendingPathComponent("library-cold-previous.json")
        let fileManager = FileManager.default
        func syncPreviousBackup(_ data: Data, to url: URL) {
            let previousSize = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int)
            let matchesPrevious = previousSize == data.count && (try? Data(contentsOf: url)) == data
            if !matchesPrevious {
                try? data.write(to: url, options: .atomic)
            }
        }

        var hotLibrary = Library()
        var hotGen: UInt64?
        var hotHasColdPartition = false
        var effectiveHotData: Data?
        var hotCleanDataToBackup: Data?
        var hotRecovery: RecoveryInfo?
        var hotMissing = false
        var hotMissingError: Error?

        do {
            let data = try Data(contentsOf: libraryURL)
            do {
                hotLibrary = try JSONDecoder.storage.decode(Library.self, from: data)
                let probe = try? JSONDecoder.storage.decode(HotMetadataProbe.self, from: data)
                hotGen = probe?.writeGeneration
                hotHasColdPartition = probe?.hasColdPartition ?? false
                effectiveHotData = data
                hotCleanDataToBackup = data
            } catch {
                do {
                    let fromPrevious: Bool
                    let recovered: (library: Library, projects: [Any], threads: [Any], repairedWorkspaces: Int)?
                    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        recovered = recoverLibraryElements(object)
                        let probe = try? JSONDecoder.storage.decode(HotMetadataProbe.self, from: data)
                        hotGen = probe?.writeGeneration
                        hotHasColdPartition = probe?.hasColdPartition ?? false
                        effectiveHotData = data
                        fromPrevious = false
                    } else {
                        let previous = try Data(contentsOf: previousURL)
                        let probe = try? JSONDecoder.storage.decode(HotMetadataProbe.self, from: previous)
                        hotGen = probe?.writeGeneration
                        hotHasColdPartition = probe?.hasColdPartition ?? false
                        effectiveHotData = previous
                        if let library = try? JSONDecoder.storage.decode(Library.self, from: previous) {
                            recovered = (library, [], [], 0)
                        } else if let object = try? JSONSerialization.jsonObject(with: previous) as? [String: Any] {
                            recovered = recoverLibraryElements(object)
                        } else {
                            return .failed(error)
                        }
                        fromPrevious = true
                    }
                    // A top-level list that is absent or not a list is no empty index either:
                    // the file is a shape recovery cannot trust, so the library stays
                    // read-only rather than a later save writing an empty index over it.
                    guard let recovered else { return .failed(error) }
                    // Most records failing reads as a format this build does not know (a
                    // downgrade, say), not damage: stay read-only rather than save a partial
                    // index over the whole one.
                    let quarantinedCount = recovered.projects.count + recovered.threads.count
                    let skippedCount = quarantinedCount - recovered.repairedWorkspaces
                    if skippedCount > 0, skippedCount >= recovered.library.projects.count + recovered.library.threads.count {
                        return .failed(error)
                    }
                    let timestamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
                    let backup = root.appendingPathComponent("library-before-recovery-\(timestamp).json")
                    try fileManager.copyItem(at: libraryURL, to: backup)
                    var quarantine: URL?
                    if quarantinedCount > 0 {
                        let url = root.appendingPathComponent("library-quarantine-\(timestamp).json")
                        let raw = try JSONSerialization.data(withJSONObject: [
                            "projects": recovered.projects,
                            "threads": recovered.threads
                        ], options: [.prettyPrinted, .sortedKeys])
                        try raw.write(to: url, options: .atomic)
                        quarantine = url
                    }
                    hotLibrary = recovered.library
                    hotRecovery = RecoveryInfo(skipped: skippedCount, quarantine: quarantine, backup: backup, fromPrevious: fromPrevious)
                } catch {
                    return .failed(error)
                }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if fileManager.fileExists(atPath: previousURL.path) {
                do {
                    let previous = try Data(contentsOf: previousURL)
                    let probe = try? JSONDecoder.storage.decode(HotMetadataProbe.self, from: previous)
                    let recovered: (library: Library, projects: [Any], threads: [Any], repairedWorkspaces: Int)?
                    if let library = try? JSONDecoder.storage.decode(Library.self, from: previous) {
                        recovered = (library, [], [], 0)
                    } else if let object = try? JSONSerialization.jsonObject(with: previous) as? [String: Any] {
                        recovered = recoverLibraryElements(object)
                    } else {
                        return .failed(error)
                    }
                    guard let recovered else { return .failed(error) }
                    let quarantinedCount = recovered.projects.count + recovered.threads.count
                    let skippedCount = quarantinedCount - recovered.repairedWorkspaces
                    if skippedCount > 0, skippedCount >= recovered.library.projects.count + recovered.library.threads.count {
                        return .failed(error)
                    }
                    var quarantine: URL?
                    if quarantinedCount > 0 {
                        let timestamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
                        let url = root.appendingPathComponent("library-quarantine-\(timestamp).json")
                        let raw = try JSONSerialization.data(withJSONObject: [
                            "projects": recovered.projects,
                            "threads": recovered.threads
                        ], options: [.prettyPrinted, .sortedKeys])
                        try raw.write(to: url, options: .atomic)
                        quarantine = url
                    }
                    hotLibrary = recovered.library
                    hotGen = probe?.writeGeneration
                    hotHasColdPartition = probe?.hasColdPartition ?? false
                    effectiveHotData = previous
                    hotRecovery = RecoveryInfo(skipped: skippedCount, quarantine: quarantine, backup: previousURL, fromPrevious: true)
                } catch {
                    return .failed(error)
                }
            } else {
                hotMissing = true
                hotMissingError = error
            }
        } catch {
            return .failed(error)
        }

        let previousHotHadCold: Bool = {
            guard !hotHasColdPartition, fileManager.fileExists(atPath: previousURL.path),
                  let prevData = try? Data(contentsOf: previousURL),
                  let probe = try? JSONDecoder.storage.decode(HotMetadataProbe.self, from: prevData) else { return false }
            return probe.hasColdPartition ?? false
        }()
        let coldPreviousExists = fileManager.fileExists(atPath: coldPreviousURL.path)
        let coldPartitionExpected = hotHasColdPartition || previousHotHadCold || coldPreviousExists

        var coldThreads: [ChatThread] = []
        var coldGen: UInt64?
        var coldMigratingHotDigest: String?
        var coldKnownProjectIDs: [UUID]?
        var coldKnownHotThreadIDs: [UUID]?
        var coldRecovery: RecoveryInfo?
        var coldCleanDataToBackup: Data?
        var effectiveColdData: Data?
        var coldBackupSourceURL: URL?
        var coldBackupIsTimestampedCopy = false
        var coldQuarantinedRaw: [Any] = []

        do {
            let coldData = try Data(contentsOf: coldURL)
            if hotMissing {
                // Never load archived-only threads with an empty hot index when library.json and its backup are missing.
                return .failed(hotMissingError ?? CocoaError(.fileReadNoSuchFile))
            }
            do {
                let payload = try JSONDecoder.storage.decode(ColdLibraryPayload.self, from: coldData)
                coldCleanDataToBackup = coldData
                effectiveColdData = coldData
                coldBackupSourceURL = coldURL
                coldThreads = payload.threads
                coldGen = payload.writeGeneration
                coldMigratingHotDigest = payload.migratingHotDigest
                coldKnownProjectIDs = payload.knownProjectIDs
                coldKnownHotThreadIDs = payload.knownHotThreadIDs
            } catch {
                do {
                    let fromPrevious: Bool
                    let recoveredCold: (library: Library, projects: [Any], threads: [Any], repairedWorkspaces: Int)?
                    if let object = try? JSONSerialization.jsonObject(with: coldData) as? [String: Any] {
                        if let rawThreads = object["threads"] as? [Any] {
                            recoveredCold = recoverLibraryElements(["projects": [Any](), "threads": rawThreads])
                        } else {
                            recoveredCold = nil
                        }
                        if let probe = try? JSONDecoder.storage.decode(ColdMetadataProbe.self, from: coldData) {
                            coldGen = probe.writeGeneration
                            coldMigratingHotDigest = probe.migratingHotDigest
                            coldKnownProjectIDs = probe.knownProjectIDs
                            coldKnownHotThreadIDs = probe.knownHotThreadIDs
                        }
                        effectiveColdData = coldData
                        fromPrevious = false
                    } else {
                        let previous = try Data(contentsOf: coldPreviousURL)
                        effectiveColdData = previous
                        if let payload = try? JSONDecoder.storage.decode(ColdLibraryPayload.self, from: previous) {
                            var coldLibrary = Library()
                            coldLibrary.threads = payload.threads
                            recoveredCold = (coldLibrary, [], [], 0)
                            coldGen = payload.writeGeneration
                            coldMigratingHotDigest = payload.migratingHotDigest
                            coldKnownProjectIDs = payload.knownProjectIDs
                            coldKnownHotThreadIDs = payload.knownHotThreadIDs
                        } else if let object = try? JSONSerialization.jsonObject(with: previous) as? [String: Any],
                                  let rawThreads = object["threads"] as? [Any] {
                            recoveredCold = recoverLibraryElements(["projects": [Any](), "threads": rawThreads])
                            if let probe = try? JSONDecoder.storage.decode(ColdMetadataProbe.self, from: previous) {
                                coldGen = probe.writeGeneration
                                coldMigratingHotDigest = probe.migratingHotDigest
                                coldKnownProjectIDs = probe.knownProjectIDs
                                coldKnownHotThreadIDs = probe.knownHotThreadIDs
                            }
                        } else {
                            return .failed(error)
                        }
                        fromPrevious = true
                    }
                    guard let recoveredCold else { return .failed(error) }
                    let quarantinedCount = recoveredCold.threads.count
                    let skippedCount = quarantinedCount - recoveredCold.repairedWorkspaces
                    if skippedCount > 0, skippedCount >= recoveredCold.library.threads.count {
                        return .failed(error)
                    }
                    let timestamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
                    let backup = root.appendingPathComponent("library-cold-before-recovery-\(timestamp).json")
                    try fileManager.copyItem(at: coldURL, to: backup)
                    var quarantine: URL?
                    if quarantinedCount > 0 {
                        let url = root.appendingPathComponent("library-cold-quarantine-\(timestamp).json")
                        let raw = try JSONSerialization.data(withJSONObject: [
                            "threads": recoveredCold.threads
                        ], options: [.prettyPrinted, .sortedKeys])
                        try raw.write(to: url, options: .atomic)
                        quarantine = url
                        coldQuarantinedRaw = recoveredCold.threads
                    }
                    coldBackupSourceURL = coldURL
                    coldBackupIsTimestampedCopy = true
                    coldThreads = recoveredCold.library.threads
                    coldRecovery = RecoveryInfo(skipped: skippedCount, quarantine: quarantine, backup: backup, fromPrevious: fromPrevious)
                } catch {
                    return .failed(error)
                }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            if hotMissing {
                if coldPreviousExists {
                    return .failed(hotMissingError ?? error)
                }
                let empty = Library()
                ThreadSearchIndex.shared.scheduleBackfill(from: empty)
                return .loaded(empty)
            }
            if !coldPartitionExpected {
                if let hotCleanDataToBackup {
                    syncPreviousBackup(hotCleanDataToBackup, to: previousURL)
                }
                fillReports?(&hotLibrary)
                ThreadSearchIndex.shared.scheduleBackfill(from: hotLibrary)
                if let hotRecovery {
                    return .recovered(hotLibrary, skipped: hotRecovery.skipped, quarantine: hotRecovery.quarantine, backup: hotRecovery.backup, fromPrevious: hotRecovery.fromPrevious)
                }
                return .loaded(hotLibrary)
            }
            guard coldPreviousExists else {
                return .failed(error)
            }
            do {
                let previous = try Data(contentsOf: coldPreviousURL)
                effectiveColdData = previous
                let recoveredCold: (library: Library, projects: [Any], threads: [Any], repairedWorkspaces: Int)?
                if let payload = try? JSONDecoder.storage.decode(ColdLibraryPayload.self, from: previous) {
                    var coldLibrary = Library()
                    coldLibrary.threads = payload.threads
                    recoveredCold = (coldLibrary, [], [], 0)
                    coldGen = payload.writeGeneration
                    coldMigratingHotDigest = payload.migratingHotDigest
                    coldKnownProjectIDs = payload.knownProjectIDs
                    coldKnownHotThreadIDs = payload.knownHotThreadIDs
                } else if let object = try? JSONSerialization.jsonObject(with: previous) as? [String: Any],
                          let rawThreads = object["threads"] as? [Any] {
                    recoveredCold = recoverLibraryElements(["projects": [Any](), "threads": rawThreads])
                    if let probe = try? JSONDecoder.storage.decode(ColdMetadataProbe.self, from: previous) {
                        coldGen = probe.writeGeneration
                        coldMigratingHotDigest = probe.migratingHotDigest
                        coldKnownProjectIDs = probe.knownProjectIDs
                        coldKnownHotThreadIDs = probe.knownHotThreadIDs
                    }
                } else {
                    return .failed(error)
                }
                guard let recoveredCold else { return .failed(error) }
                let quarantinedCount = recoveredCold.threads.count
                let skippedCount = quarantinedCount - recoveredCold.repairedWorkspaces
                if skippedCount > 0, skippedCount >= recoveredCold.library.threads.count {
                    return .failed(error)
                }
                var quarantine: URL?
                if quarantinedCount > 0 {
                    let timestamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
                    let url = root.appendingPathComponent("library-cold-quarantine-\(timestamp).json")
                    let raw = try JSONSerialization.data(withJSONObject: [
                        "threads": recoveredCold.threads
                    ], options: [.prettyPrinted, .sortedKeys])
                    try raw.write(to: url, options: .atomic)
                    quarantine = url
                    coldQuarantinedRaw = recoveredCold.threads
                }
                coldBackupSourceURL = coldPreviousURL
                coldBackupIsTimestampedCopy = false
                coldThreads = recoveredCold.library.threads
                coldRecovery = RecoveryInfo(skipped: skippedCount, quarantine: quarantine, backup: coldPreviousURL, fromPrevious: true)
            } catch {
                return .failed(error)
            }
        } catch {
            return .failed(error)
        }

        let isInterruptedMigration: Bool
        if hotGen == nil, coldGen != nil,
           let expectedDigest = coldMigratingHotDigest,
           let hotBytes = effectiveHotData {
            isInterruptedMigration = (partitionDigest(hotBytes) == expectedDigest)
        } else {
            isInterruptedMigration = false
        }
        let hotFromPreviousOrPartial = (hotRecovery?.fromPrevious == true) || ((hotRecovery?.skipped ?? 0) > 0)
        let coldFromPreviousOrPartial = (coldRecovery?.fromPrevious == true) || ((coldRecovery?.skipped ?? 0) > 0)
        let isDowngrade = (hotGen == nil && coldGen != nil && !isInterruptedMigration && !hotFromPreviousOrPartial && !coldFromPreviousOrPartial)

        if isDowngrade, !coldThreads.isEmpty {
            let survivingProjectIDs = Set(hotLibrary.projects.map(\.id))
            let deletedProjectIDs = Set(coldKnownProjectIDs ?? []).subtracting(survivingProjectIDs)
            let hotIDSet = Set(hotLibrary.threads.map(\.id))
            let coldIDSet = Set(coldThreads.map(\.id))
            let deletedParentIDs = Set(coldKnownHotThreadIDs ?? [])
                .subtracting(hotIDSet)
                .subtracting(coldIDSet)

            var reconciledRemovedIDs = Set<UUID>()
            for thread in coldThreads {
                if let projectID = thread.projectID,
                   !survivingProjectIDs.contains(projectID) || deletedProjectIDs.contains(projectID) {
                    reconciledRemovedIDs.insert(thread.id)
                } else if let parentID = thread.parentThreadID {
                    if deletedParentIDs.contains(parentID)
                        || (coldKnownHotThreadIDs == nil && thread.isHydraHead && !hotIDSet.contains(parentID) && !coldIDSet.contains(parentID)) {
                        reconciledRemovedIDs.insert(thread.id)
                    }
                }
            }
            if !reconciledRemovedIDs.isEmpty || !deletedParentIDs.isEmpty {
                var deadAncestors = deletedParentIDs.union(reconciledRemovedIDs)
                var changed = true
                while changed {
                    changed = false
                    for thread in coldThreads where !reconciledRemovedIDs.contains(thread.id) {
                        if let parentID = thread.parentThreadID, deadAncestors.contains(parentID) {
                            reconciledRemovedIDs.insert(thread.id)
                            deadAncestors.insert(thread.id)
                            changed = true
                        }
                    }
                }
                if !reconciledRemovedIDs.isEmpty {
                    let removedThreads = coldThreads.filter { reconciledRemovedIDs.contains($0.id) }
                    var rawByID: [UUID: Any] = [:]
                    if let effectiveColdData,
                       let object = try? JSONSerialization.jsonObject(with: effectiveColdData) as? [String: Any],
                       let rawThreads = object["threads"] as? [Any] {
                        for element in rawThreads {
                            if let dict = element as? [String: Any],
                               let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)),
                               reconciledRemovedIDs.contains(id), rawByID[id] == nil {
                                rawByID[id] = element
                            }
                        }
                    }
                    do {
                        var alreadyQuarantinedIDs = Set<UUID>()
                        for element in coldQuarantinedRaw {
                            if let dict = element as? [String: Any],
                               let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) {
                                alreadyQuarantinedIDs.insert(id)
                            }
                        }
                        let rawRemovedThreads: [Any] = try removedThreads
                            .filter { !alreadyQuarantinedIDs.contains($0.id) }
                            .map { thread in
                                if let raw = rawByID[thread.id] { return raw }
                                return try JSONSerialization.jsonObject(with: try JSONEncoder.storage.encode(thread))
                            }
                        let timestamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
                        let backupURL: URL
                        if coldBackupIsTimestampedCopy, let existingBackup = coldRecovery?.backup {
                            backupURL = existingBackup
                        } else {
                            guard let sourceURL = coldBackupSourceURL else { return .failed(CocoaError(.fileReadNoSuchFile)) }
                            let candidate = root.appendingPathComponent("library-cold-before-recovery-\(timestamp).json")
                            let target = fileManager.fileExists(atPath: candidate.path)
                                ? root.appendingPathComponent("library-cold-before-recovery-\(timestamp)-reconcile.json")
                                : candidate
                            try fileManager.copyItem(at: sourceURL, to: target)
                            backupURL = target
                        }
                        let quarantineURL: URL
                        if let existingQuarantine = coldRecovery?.quarantine {
                            quarantineURL = existingQuarantine
                        } else {
                            let qCandidate = root.appendingPathComponent("library-cold-quarantine-\(timestamp).json")
                            let qTarget = fileManager.fileExists(atPath: qCandidate.path)
                                ? root.appendingPathComponent("library-cold-quarantine-\(timestamp)-reconcile.json")
                                : qCandidate
                            guard !fileManager.fileExists(atPath: qTarget.path) else {
                                return .failed(CocoaError(.fileWriteFileExists))
                            }
                            quarantineURL = qTarget
                        }
                        let raw = try JSONSerialization.data(
                            withJSONObject: ["threads": coldQuarantinedRaw + rawRemovedThreads],
                            options: [.prettyPrinted, .sortedKeys]
                        )
                        try raw.write(to: quarantineURL, options: .atomic)
                        coldThreads.removeAll { reconciledRemovedIDs.contains($0.id) }
                        coldRecovery = RecoveryInfo(
                            skipped: (coldRecovery?.skipped ?? 0) + removedThreads.count,
                            quarantine: quarantineURL, backup: backupURL,
                            fromPrevious: coldRecovery?.fromPrevious ?? false
                        )
                    } catch {
                        return .failed(error)
                    }
                }
            }
        }

        if let hotCleanDataToBackup { syncPreviousBackup(hotCleanDataToBackup, to: previousURL) }
        if let coldCleanDataToBackup { syncPreviousBackup(coldCleanDataToBackup, to: coldPreviousURL) }

        let coldWinsDuplicate: Bool
        if isInterruptedMigration {
            coldWinsDuplicate = true
        } else if isDowngrade {
            // An older downgraded Tivano saved library.json without writeGeneration:
            // hot wins so edits made while downgraded survive re-upgrade.
            coldWinsDuplicate = false
        } else if (coldGen ?? 0) > (hotGen ?? 0) {
            coldWinsDuplicate = true
        } else {
            coldWinsDuplicate = false
        }

        var coldByID: [UUID: ChatThread] = [:]
        coldByID.reserveCapacity(coldThreads.count)
        for thread in coldThreads {
            coldByID[thread.id] = thread
        }
        var mergedThreads: [ChatThread] = []
        mergedThreads.reserveCapacity(hotLibrary.threads.count + coldThreads.count)
        var emitted = Set<UUID>()
        emitted.reserveCapacity(hotLibrary.threads.count + coldThreads.count)
        for thread in hotLibrary.threads {
            if emitted.insert(thread.id).inserted {
                if coldWinsDuplicate, let coldThread = coldByID[thread.id] {
                    mergedThreads.append(coldThread)
                } else {
                    mergedThreads.append(thread)
                }
            }
        }
        for thread in coldThreads {
            if emitted.insert(thread.id).inserted {
                mergedThreads.append(thread)
            }
        }
        var mergedLibrary = hotLibrary
        mergedLibrary.threads = mergedThreads
        fillReports?(&mergedLibrary)
        ThreadSearchIndex.shared.scheduleBackfill(from: mergedLibrary)

        switch (hotRecovery, coldRecovery) {
        case (nil, nil):
            return .loaded(mergedLibrary)
        case let (hot?, nil):
            return .recovered(mergedLibrary, skipped: hot.skipped, quarantine: hot.quarantine, backup: hot.backup, fromPrevious: hot.fromPrevious)
        case let (nil, cold?):
            return .recovered(mergedLibrary, skipped: cold.skipped, quarantine: cold.quarantine, backup: cold.backup, fromPrevious: cold.fromPrevious)
        case let (hot?, cold?):
            return .recovered(mergedLibrary, skipped: hot.skipped + cold.skipped, quarantine: hot.quarantine ?? cold.quarantine, backup: hot.backup, fromPrevious: hot.fromPrevious || cold.fromPrevious, secondaryQuarantine: hot.quarantine != nil ? cold.quarantine : nil, secondaryBackup: cold.backup == hot.backup ? nil : cold.backup)
        }
    }

    private nonisolated static func recoverLibraryElements(_ object: [String: Any]) -> (library: Library, projects: [Any], threads: [Any], repairedWorkspaces: Int)? {
        var repairedWorkspaces = 0
        func decodeElements<Value: Decodable>(_ key: String, as type: Value.Type) -> ([Value], [Any])? {
            guard let elements = object[key] as? [Any] else { return nil }
            var decoded: [Value] = []
            var quarantined: [Any] = []
            for element in elements {
                do {
                    let data = try JSONSerialization.data(withJSONObject: element, options: .fragmentsAllowed)
                    decoded.append(try JSONDecoder.storage.decode(type, from: data))
                } catch {
                    // Quarantine the original even when replacing only its workspace makes it readable.
                    if type == ChatThread.self, var raw = element as? [String: Any], raw["controlWorkspace"] != nil {
                        let closed = ControlWorkspace(mode: .worktree, phase: .failed,
                                                      failure: ControlFailure(code: .workspaceFailed), enforcesExecutionReadiness: true)
                        if let data = try? JSONEncoder.storage.encode(closed),
                           let workspace = try? JSONSerialization.jsonObject(with: data) {
                            raw["controlWorkspace"] = workspace
                            if let data = try? JSONSerialization.data(withJSONObject: raw),
                               let thread = try? JSONDecoder.storage.decode(type, from: data) {
                                decoded.append(thread)
                                repairedWorkspaces += 1
                            }
                        }
                    }
                    quarantined.append(element)
                }
            }
            return (decoded, quarantined)
        }
        guard let projects = decodeElements("projects", as: Project.self),
              let threads = decodeElements("threads", as: ChatThread.self) else { return nil }
        var library = Library()
        library.projects = projects.0
        library.threads = threads.0
        return (library, projects.1, threads.1, repairedWorkspaces)
    }

    /// Reads and decodes a thread file. Safe from any thread: the decoder is made here.
    nonisolated static func decodeDocument(_ id: UUID) -> ThreadDocument? {
        readDocument(id)?.document
    }

    /// The document as the runtime wants it: a save queued for it has landed first, blank
    /// thinking blocks are gone and model prose is clean of em dashes, so the prefetch
    /// worker does that work rather than the click that opens the thread.
    nonisolated static func turnsURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).turns", isDirectory: true)
    }

    nonisolated static func turnURL(_ threadID: UUID, _ turnID: UUID) -> URL {
        turnsURL(threadID).appendingPathComponent("\(turnID.uuidString).json")
    }

    nonisolated static func readDocument(_ id: UUID) -> (document: ThreadDocument, cost: Int)? {
        readDocument(id, recentOnly: false)
    }

    nonisolated static func readRecentDocument(_ id: UUID) -> (document: ThreadDocument, cost: Int)? {
        readDocument(id, recentOnly: true)
    }

    private nonisolated static func readDocument(_ id: UUID, recentOnly: Bool) -> (document: ThreadDocument, cost: Int)? {
        DiskWriter.shared.readThreadSynchronously(for: id) {
            guard let data = try? Data(contentsOf: threadURL(id)),
                  var document = try? JSONDecoder.storage.decode(ThreadDocument.self, from: data) else { return nil }
            var cost = data.count
            if let index = document.turnIndex {
                let count = max(0, 6 - document.turns.count)
                // A turn an earlier load could not read stays listed and is no part of the recent
                // window: it would fail the read, and a chat whose newer turns read fine would go
                // aside whole. It stays in the index, so the older-turn read still asks for it.
                let requested = recentOnly ? Array(index.filter { $0.unread != true }.suffix(count)) : index
                guard let stored = readTurnsUnlocked(id, references: requested) else { return nil }
                document.items = stored.document.items + document.items
                document.turns = stored.document.turns + document.turns
                document.itemPositions = (document.itemPositions ?? [:]).merging(stored.document.itemPositions ?? [:]) { _, new in new }
                cost += stored.cost
                sortItems(&document)
            }
            document.items = document.items.filter { !$0.isEmptyReasoning }.map(\.cleanedOfEmDashes)
            return (document, cost)
        }
    }

    nonisolated static func readTurns(_ id: UUID, references: [ThreadTurnReference]) -> (document: ThreadDocument, cost: Int)? {
        DiskWriter.shared.readThreadSynchronously(for: id) { readTurnsUnlocked(id, references: references) }
    }

    /// Puts a thread's files that would not read somewhere a save can never reach: moved
    /// when nothing of the thread could be read, copied when only older turns failed (the
    /// newer ones are in use, and the next save prunes what its head no longer lists).
    /// Returns the folder, or nil when there was nothing to keep or it could not be made.
    /// A failed call rolls back only what it placed; a failed move with any source still in
    /// place holds the thread (`DiskWriter.hold`), and a move that completes releases any hold.
    nonisolated static func setAside(_ id: UUID, moving: Bool) -> URL? {
        DiskWriter.shared.readThreadSynchronously(for: id) {
            let manager = FileManager.default
            let sources = [threadURL(id), turnsURL(id)].filter { manager.fileExists(atPath: $0.path) }
            guard !sources.isEmpty else { return nil }
            let folder = unreadableFolder(for: id)
            let existed = manager.fileExists(atPath: folder.path)
            var placed: [(source: URL, target: URL)] = []
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                for source in sources {
                    let target = folder.appendingPathComponent(source.lastPathComponent)
                    if moving { try manager.moveItem(at: source, to: target) } else { try manager.copyItem(at: source, to: target) }
                    placed.append((source, target))
                }
                if moving { DiskWriter.shared.releaseHold(id) }
                return folder
            } catch {
                NSLog("Tivano could not set aside %@: %@", id.uuidString, error.localizedDescription)
                // Undo only what this call placed: the second-granularity folder may already hold an earlier set-aside.
                for item in placed.reversed() {
                    if moving {
                        if !manager.fileExists(atPath: item.source.path) {
                            try? manager.moveItem(at: item.target, to: item.source)
                        }
                    } else {
                        try? manager.removeItem(at: item.target)
                    }
                }
                if !existed, (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                    try? manager.removeItem(at: folder)
                }
                // Held under this thread's lock, so no save of it can land in between.
                if moving, sources.contains(where: { manager.fileExists(atPath: $0.path) }) {
                    DiskWriter.shared.hold(id)
                }
                return nil
            }
        }
    }

    /// Where unreadable thread files are kept: `Unreadable/<thread> <stamp>` under threads/.
    nonisolated static func unreadableFolder(for id: UUID) -> URL {
        let stamp = ISO8601.string(from: .now).replacingOccurrences(of: ":", with: "-")
        return threadsDirectory.appendingPathComponent("Unreadable", isDirectory: true)
            .appendingPathComponent("\(id.uuidString) \(stamp)", isDirectory: true)
    }

    private nonisolated static func readTurnsUnlocked(_ id: UUID, references: [ThreadTurnReference]) -> (document: ThreadDocument, cost: Int)? {
        var document = ThreadDocument(threadID: id)
        document.turnIndex = references
        document.itemPositions = [:]
        var cost = 0
        for reference in references {
            guard let data = try? Data(contentsOf: turnURL(id, reference.id)),
                  let file = try? JSONDecoder.storage.decode(StoredTurnFile.self, from: data),
                  let stored = file.revisions[String(reference.revision)], stored.turn.id == reference.id else { return nil }
            document.turns.append(stored.turn)
            document.items += stored.items.filter { !$0.isEmptyReasoning }.map(\.cleanedOfEmDashes)
            document.itemPositions?.merge(stored.itemPositions) { _, new in new }
            cost += data.count
        }
        sortItems(&document)
        return (document, cost)
    }

    nonisolated static func readSearchableHead(at threadsDirectory: URL, id: UUID) -> ThreadDocument? {
        let url = threadsDirectory.appendingPathComponent("\(id.uuidString).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.storage.decode(ThreadDocument.self, from: data)
    }

    nonisolated static func readSearchableTurnItems(at threadsDirectory: URL, id: UUID, reference: ThreadTurnReference) -> [TimelineItem]? {
        let url = threadsDirectory
            .appendingPathComponent("\(id.uuidString).turns", isDirectory: true)
            .appendingPathComponent("\(reference.id.uuidString).json")
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder.storage.decode(StoredTurnFile.self, from: data) else { return nil }
        let stored: StoredTurn?
        if let exact = file.revisions[String(reference.revision)] {
            stored = exact
        } else {
            stored = file.revisions
                .compactMap { key, candidate -> (UInt64, StoredTurn)? in
                    guard let rev = UInt64(key) else { return nil }
                    return (rev, candidate)
                }
                .max { $0.0 < $1.0 }?
                .1
                ?? file.revisions.values.first
        }
        guard let stored else { return nil }
        guard !stored.itemPositions.isEmpty else { return stored.items }
        return stored.items.sorted { (stored.itemPositions[$0.id] ?? 0) < (stored.itemPositions[$1.id] ?? 0) }
    }

    private nonisolated static func sortItems(_ document: inout ThreadDocument) {
        let positions = document.itemPositions ?? [:]
        document.items.sort { (positions[$0.id] ?? 0) < (positions[$1.id] ?? 0) }
    }

    static func deleteDocument(_ id: UUID) {
        deleteDocuments([id])
    }

    /// Deletes several threads' files in one hop to the writer, so a bulk delete waits for
    /// the queued saves once rather than once per thread. A save of a thread may still be
    /// on its way to the writer; the removal takes its place, so the thread never comes back.
    /// A held thread's files move into `Unreadable/` instead of being deleted, so the history
    /// that would not read stays preserved without leaving unreadable files in `threads/`;
    /// any item that fails to move stays in place with the hold kept.
    static func deleteDocuments(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids { DocumentPrefetch.shared.forget(id) }
        DiskWriter.shared.removeSynchronously(ids.flatMap { [threadURL($0), turnsURL($0)] })
        ThreadSearchIndex.shared.remove(threadIDs: ids)
    }

    /// Copies a file into app storage so a message keeps its attachment after the original moves.
    static func importAttachment(from source: URL) throws -> Attachment {
        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "bin" : source.pathExtension.lowercased()
        let destination = attachmentsDirectory.appendingPathComponent("\(id.uuidString).\(ext)")
        try DiskWriter.shared.withFileMutation {
            try FileManager.default.copyItem(at: source, to: destination)
            // An old source's timestamp must not make a just-imported draft an orphan.
            try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: destination.path)
        }
        return Attachment(id: id, name: source.lastPathComponent, path: destination.path, mimeType: MimeType.of(ext))
    }

    static func importAttachment(data: Data, name: String, fileExtension: String) throws -> Attachment {
        let id = UUID()
        let destination = attachmentsDirectory.appendingPathComponent("\(id.uuidString).\(fileExtension)")
        try DiskWriter.shared.withFileMutation {
            try data.write(to: destination, options: .atomic)
        }
        return Attachment(id: id, name: name, path: destination.path, mimeType: MimeType.of(fileExtension))
    }

    /// Writes a read-only markdown snapshot for a cross-thread reference under `thread-refs/<ownerThreadID>/`.
    nonisolated static func writeThreadReferenceSnapshot(
        markdown: String,
        ownerThreadID: UUID,
        targetThreadID: UUID
    ) -> URL? {
        let directory = StoragePaths.threadRefsDirectory(for: ownerThreadID)
        let destination = directory.appendingPathComponent("ref-\(targetThreadID.uuidString.lowercased()).md")
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: directory.path) {
                _ = chmod(directory.path, 0o755)
            }
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                _ = chmod(destination.path, 0o644)
            }
            guard let data = markdown.data(using: .utf8) else {
                _ = chmod(directory.path, 0o555)
                return nil
            }
            try data.write(to: destination, options: .atomic)
            _ = chmod(destination.path, 0o444)
            _ = chmod(directory.path, 0o555)
            return destination
        } catch {
            _ = chmod(directory.path, 0o555)
            NSLog("Tivano could not write thread reference snapshot %@: %@", destination.lastPathComponent, error.localizedDescription)
            return nil
        }
    }

    /// Removes attachment files no thread refers to any more: the photos of a deleted
    /// thread, a draft's that was never sent, a follow-up's that was dropped. A file is
    /// only an orphan once it is a day old, so a draft still open when the app relaunches
    /// keeps its files, and only files named the way `importAttachment` names them go.
    /// Scan off the writer queue; deletion checks that no mutation was admitted since
    /// the scan began. Synchronous saves and imports never wait for the census.
    nonisolated static func sweepOrphanedAttachments() async {
        let attachments = attachmentsDirectory
        let threads = threadsDirectory
        await DiskWriter.shared.performMaintenance { deleteIfUnchanged in
            let fileManager = FileManager.default
            guard let names = try? fileManager.contentsOfDirectory(atPath: attachments.path), !names.isEmpty else { return }
            let candidateCutoff = Date.now.addingTimeInterval(-24 * 60 * 60)
            let hasDeletableCandidate = names.contains { name in
                guard name.wholeMatch(of: #/[0-9A-Fa-f-]{36}\.[A-Za-z0-9]+/#) != nil else { return false }
                let url = attachments.appendingPathComponent(name)
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return false }
                return modified < candidateCutoff
            }
            guard hasDeletableCandidate else { return }
            let incomplete = Mutex(false)
            guard let enumerator = fileManager.enumerator(at: threads, includingPropertiesForKeys: nil, errorHandler: { _, error in
                incomplete.withLock { $0 = true }
                NSLog("Attachment cleanup skipped: %@", error.localizedDescription)
                return false
            }), let documents = enumerator.allObjects as? [URL], !incomplete.withLock({ $0 }) else { return }
            let quarantined = threads.appendingPathComponent("Unreadable").path + "/"
            guard !documents.contains(where: { $0.path.hasPrefix(quarantined) }) else { return }
            var referenced = Set<String>()
            var requiredTurns = Set<String>()
            var availableTurns = Set<String>()
            // Quarantine can contain undecodable references; an incomplete census
            // cannot authorize deletion, even when a text search finds no paths.
            for document in documents where document.pathExtension == "json" {
                guard let data = try? Data(contentsOf: document) else {
                    NSLog("Attachment cleanup skipped: unreadable history %@", document.lastPathComponent)
                    return
                }
                if document.deletingLastPathComponent() == threads,
                   let id = UUID(uuidString: document.deletingPathExtension().lastPathComponent) {
                    guard let history = try? JSONDecoder.storage.decode(ThreadDocument.self, from: data) else {
                        NSLog("Attachment cleanup skipped: unreadable history %@", document.lastPathComponent)
                        return
                    }
                    for reference in history.turnIndex ?? [] {
                        requiredTurns.insert(turnURL(id, reference.id).path + "#\(reference.revision)")
                    }
                } else if document.deletingLastPathComponent().lastPathComponent.hasSuffix(".turns") {
                    guard let file = try? JSONDecoder.storage.decode(StoredTurnFile.self, from: data) else {
                        NSLog("Attachment cleanup skipped: unreadable history %@", document.lastPathComponent)
                        return
                    }
                    for (revision, stored) in file.revisions {
                        guard stored.turn.id == UUID(uuidString: document.deletingPathExtension().lastPathComponent) else { return }
                        availableTurns.insert(document.path + "#" + revision)
                    }
                } else {
                    guard (try? JSONSerialization.jsonObject(with: data)) != nil else {
                        NSLog("Attachment cleanup skipped: unreadable history %@", document.lastPathComponent)
                        return
                    }
                }
                let text = String(decoding: data, as: UTF8.self)
                // The encoder writes the path's slashes as `\/`.
                for match in text.matches(of: #/attachments\\?\/([0-9A-Fa-f-]{36}\.[A-Za-z0-9]+)/#) {
                    referenced.insert(String(match.output.1))
                }
                // A forwarded continuation keeps its own copy of the metadata, and the
                // files it names stay referenced while the thread holding it is on disk.
                if text.contains("\"continuation\""),
                   let stored = try? JSONDecoder.storage.decode(StoredContinuation.self, from: data) {
                    for attachment in stored.continuation?.attachments ?? [] {
                        referenced.insert(attachment.url.lastPathComponent)
                    }
                }
            }
            guard requiredTurns.isSubset(of: availableTurns) else { return }
            let cutoff = Date.now.addingTimeInterval(-24 * 60 * 60)
            for name in names where !referenced.contains(name) {
                guard name.wholeMatch(of: #/[0-9A-Fa-f-]{36}\.[A-Za-z0-9]+/#) != nil else { continue }
                let url = attachments.appendingPathComponent(name)
                guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      modified < cutoff else { continue }
                guard deleteIfUnchanged({ try? FileManager.default.removeItem(at: url) }) else { return }
            }
        }
        await sweepExpiredThreadReferenceSnapshots()
    }

    /// Removes read-only cross-thread reference snapshots (`ref-<uuid>.md`) older than 7 days.
    private nonisolated static func sweepExpiredThreadReferenceSnapshots() async {
        await Task.detached(priority: .utility) {
            let rootDirectory = StoragePaths.threadRefsRoot
            let fileManager = FileManager.default
            guard let topNames = try? fileManager.contentsOfDirectory(atPath: rootDirectory.path), !topNames.isEmpty else { return }
            let cutoff = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
            let snapshotPattern = #/ref-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\.md/#
            let uuidPattern = #/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/#
            for entry in topNames {
                let entryURL = rootDirectory.appendingPathComponent(entry)
                if entry.wholeMatch(of: snapshotPattern) != nil {
                    guard let modified = (try? entryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                          modified < cutoff else { continue }
                    _ = chmod(entryURL.path, 0o644)
                    try? fileManager.removeItem(at: entryURL)
                } else if entry.wholeMatch(of: uuidPattern) != nil {
                    guard let names = try? fileManager.contentsOfDirectory(atPath: entryURL.path) else { continue }
                    var removedAny = false
                    for name in names where name.wholeMatch(of: snapshotPattern) != nil {
                        let url = entryURL.appendingPathComponent(name)
                        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                              modified < cutoff else { continue }
                        if !removedAny {
                            _ = chmod(entryURL.path, 0o755)
                            removedAny = true
                        }
                        _ = chmod(url.path, 0o644)
                        try? fileManager.removeItem(at: url)
                    }
                    let remaining = (try? fileManager.contentsOfDirectory(atPath: entryURL.path)) ?? []
                    if remaining.isEmpty {
                        _ = chmod(entryURL.path, 0o755)
                        try? fileManager.removeItem(at: entryURL)
                    } else if removedAny {
                        _ = chmod(entryURL.path, 0o555)
                    }
                }
            }
        }.value
    }

    /// A query uses the writer's serialization lane but never its creation/repair APIs.
    /// In particular, do not use threadsDirectory here: that getter creates a directory.
    @concurrent
    static func controlHistory(_ query: ControlHistoryQuery, scope: String, allowsMissing: Bool) async throws -> ControlHistoryPage {
        try DiskWriter.shared.readSynchronously {
            try ControlHistoryReader(threadsDirectory: root.appendingPathComponent("threads", isDirectory: true))
                .page(threadID: query.threadID, request: query.page, scope: scope, allowsMissing: allowsMissing)
        }
    }

    nonisolated static func measureDiagnostics() async throws -> RuntimeStorageUsage {
        try await Task.detached(priority: .utility) {
            try HangWatchdog.measureDiagnostics()
        }.value
    }

    nonisolated static func clearDiagnostics() async throws {
        try await Task.detached(priority: .utility) {
            try HangWatchdog.clearDiagnostics()
        }.value
    }
}

enum MimeType {
    static func of(_ fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "mp4": "video/mp4"
        case "mov": "video/quicktime"
        case "m4v": "video/x-m4v"
        case "webm": "video/webm"
        case "mkv": "video/x-matroska"
        case "avi": "video/x-msvideo"
        case "pdf": "application/pdf"
        case "json": "application/json"
        case "md", "markdown": "text/markdown"
        default: "text/plain"
        }
    }
}

final class DiskWriter: Sendable {
    static let shared = DiskWriter()
    private let queue = DispatchQueue(label: "tivano.storage.write", qos: .utility)
    private let threadQueue = DispatchQueue(label: "tivano.storage.threads", qos: .utility, attributes: .concurrent)
    private let threadLocks = Mutex<[UUID: NSLock]>([:])
    private struct MutationState {
        var version: UInt64 = 0
        var admissions = 0
    }
    private let mutations = Mutex(MutationState())

    private func beginMutation() {
        mutations.withLock { $0.version &+= 1; $0.admissions += 1 }
    }

    private func endMutation() {
        mutations.withLock { $0.admissions -= 1 }
    }
    /// The newest snapshot waiting per file. A save queued behind a slow write is replaced
    /// by the next one for the same file, so a backlog never encodes and writes documents
    /// that are already stale when their turn comes.
    private struct PendingWrite: Sendable {
        var writeAction: @Sendable () throws -> Int
        var completions: [@Sendable (Result<Void, Error>) -> Void]
    }
    private let pending = Mutex<[URL: PendingWrite]>([:])
    private struct PendingThread: Sendable {
        var snapshot: ThreadSave
        var completions: [@Sendable (Bool) -> Void]
    }
    private let pendingThreads = Mutex<[URL: PendingThread]>([:])
    private let errors = Mutex<[URL: String]>([:])
    /// Threads whose history would neither read nor move aside (`Storage.setAside`). While
    /// held, no save of theirs writes or prunes. Released only when the files move aside
    /// (`Storage.setAside(..., moving: true)` or `removeSynchronously` on delete) or when the
    /// thread runtime's own history load decodes the head again; other readers (search,
    /// @-mention snapshots, control reads) must never release a hold, or an open runtime
    /// holding an empty history would save over the files.
    private let held = Mutex<Set<UUID>>([])

    /// Holds `id` so saves skip it until its files move aside (`Storage.setAside(..., moving: true)`,
    /// or `removeSynchronously` on delete) or the runtime's own history load decodes the head.
    /// Other readers (search, @-mention snapshots, control reads) must never release it.
    func hold(_ id: UUID) {
        held.withLock { _ = $0.insert(id) }
    }

    func releaseHold(_ id: UUID) {
        held.withLock { _ = $0.remove(id) }
    }

    func isHolding(_ id: UUID) -> Bool {
        held.withLock { $0.contains(id) }
    }

    func lastWriteError(of url: URL) -> String? {
        errors.withLock { $0[url] }
    }

    func setWriteError(_ message: String?, for url: URL) {
        errors.withLock { $0[url] = message }
    }
    /// The size of the last write per file, so a caller can space its saves by it.
    private let sizes = Mutex<[URL: Int]>([:])

    func lastWrittenSize(of url: URL) -> Int? {
        sizes.withLock { $0[url] }
    }

    func coalesceWrite(for url: URL, writeAction: @escaping @Sendable () throws -> Int, completion: @escaping @Sendable (Bool) -> Void) {
        enqueue(for: url, action: writeAction) { result in
            switch result {
            case .success: completion(true)
            case .failure: completion(false)
            }
        }
    }

    private func enqueue(for url: URL, action: @escaping @Sendable () throws -> Int,
                         completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        beginMutation()
        defer { endMutation() }
        pending.withLock { pending in
            if pending[url] != nil {
                pending[url]?.writeAction = action
                pending[url]?.completions.append(completion)
                return
            }
            pending[url] = PendingWrite(writeAction: action, completions: [completion])
            queue.async { [self] in
                guard let write = self.pending.withLock({ $0.removeValue(forKey: url) }) else { return }
                let result = executeWrite(for: url, writeAction: write.writeAction)
                for completion in write.completions { completion(result) }
            }
        }
    }


    private func executeWrite(for url: URL, writeAction: () throws -> Int) -> Result<Void, Error> {
        Result {
            do {
                let size = try writeAction()
                sizes.withLock { $0[url] = size }
                errors.withLock { $0[url] = nil }
            } catch {
                errors.withLock { $0[url] = error.localizedDescription }
                NSLog("Tivano could not save %@: %@", url.lastPathComponent, error.localizedDescription)
                throw error
            }
        }
    }

    func afterWrite(_ action: @escaping @Sendable () -> Void) {
        queue.async(execute: action)
    }

    func encodeAndWrite(_ library: Library, to url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        coalesceWrite(for: url, writeAction: { [self] in
            try self.write(library, to: url)
        }, completion: completion)
    }

    private func withThreadLock<Value>(_ id: UUID, _ body: () throws -> Value) rethrows -> Value {
        let lock = threadLocks.withLock { locks in
            if let existing = locks[id] { return existing }
            let created = NSLock()
            locks[id] = created
            return created
        }
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func writeThread(_ snapshot: ThreadSave, completion: @escaping @Sendable (Bool) -> Void) {
        beginMutation()
        defer { endMutation() }
        let id = snapshot.head.threadID
        let url = Storage.threadURL(id)
        DocumentPrefetch.shared.forget(id)
        let queued = pendingThreads.withLock { pending in
            let previous = pending[url]
            var newest = snapshot
            newest.dirtyTurns = (previous?.snapshot.dirtyTurns ?? [:]).merging(snapshot.dirtyTurns) { _, new in new }
            pending[url] = PendingThread(snapshot: newest, completions: (previous?.completions ?? []) + [completion])
            return previous != nil
        }
        guard !queued else { return }
        threadQueue.async { [self] in
            let result: (success: Bool, completions: [@Sendable (Bool) -> Void])? = withThreadLock(id) {
                guard let pending = pendingThreads.withLock({ $0.removeValue(forKey: url) }) else { return nil }
                let success = writeThread(pending.snapshot)
                return (success, pending.completions)
            }
            if let result {
                for completion in result.completions { completion(result.success) }
            }
        }
    }

    @discardableResult
    func writeThreadSynchronously(_ snapshot: ThreadSave) -> Bool {
        beginMutation()
        defer { endMutation() }
        let id = snapshot.head.threadID
        let url = Storage.threadURL(id)
        DocumentPrefetch.shared.forget(id)
        let result: (success: Bool, completions: [@Sendable (Bool) -> Void]) = threadQueue.sync {
            withThreadLock(id) {
                let pending = pendingThreads.withLock { $0.removeValue(forKey: url) }
                var newest = snapshot
                newest.dirtyTurns = (pending?.snapshot.dirtyTurns ?? [:]).merging(snapshot.dirtyTurns) { _, new in new }
                let success = writeThread(newest)
                return (success, pending?.completions ?? [])
            }
        }
        for completion in result.completions { completion(result.success) }
        return result.success
    }

    private func writeThread(_ snapshot: ThreadSave) -> Bool {
        let head = snapshot.head
        let url = Storage.threadURL(head.threadID)
        // A held thread writes and prunes nothing. Reported as saved: a failed save brings a
        // banner and retries that could never succeed, and a quit that would not finish;
        // the chat's own notice says its changes are not kept.
        guard !isHolding(head.threadID) else { return true }
        do {
            let directory = Storage.turnsURL(head.threadID)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let index = head.turnIndex ?? []
            // One directory read replaces a stat for every unchanged historical turn.
            // Reuse this census for pruning only after the new head has been published.
            let existing = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
            var needsPruning = Set<UUID>()
            for reference in index {
                let name = reference.id.uuidString + ".json"
                if let turn = snapshot.dirtyTurns[reference.id] {
                    let turnURL = Storage.turnURL(head.threadID, reference.id)
                    var file = StoredTurnFile()
                    if existing.contains(name) {
                        do {
                            file = try JSONDecoder.storage.decode(StoredTurnFile.self, from: Data(contentsOf: turnURL))
                        } catch {
                            // A turn file that will not decode can never merge a revision;
                            // it goes where the read path puts files it cannot read, and
                            // the write continues on a fresh one instead of retrying the
                            // damaged file forever.
                            let folder = Storage.unreadableFolder(for: head.threadID)
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try FileManager.default.moveItem(at: turnURL, to: folder.appendingPathComponent(turnURL.lastPathComponent))
                        }
                    }
                    file.revisions[String(reference.revision)] = turn
                    if file.revisions.count > 1 { needsPruning.insert(reference.id) }
                    try JSONEncoder.storage.encode(file).write(to: turnURL, options: .atomic)
                } else if !existing.contains(name) {
                    throw CocoaError(.fileNoSuchFile)
                }
            }
            let data = try JSONEncoder.storage.encode(head)
            try data.write(to: url, options: .atomic)
            sizes.withLock { $0[url] = data.count }
            errors.withLock { $0[url] = nil }
            let live = Set(index.map { "\($0.id.uuidString).json" })
            for name in existing.subtracting(live) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
            // Cleanup is optional: failure leaves extra recovery revisions, never a broken head.
            for reference in index where needsPruning.contains(reference.id) {
                guard let turn = snapshot.dirtyTurns[reference.id] else { continue }
                let file = StoredTurnFile(revisions: [String(reference.revision): turn])
                if let data = try? JSONEncoder.storage.encode(file) {
                    try? data.write(to: Storage.turnURL(head.threadID, reference.id), options: .atomic)
                }
            }
            if !snapshot.dirtyTurns.isEmpty || !snapshot.head.turns.contains(where: { $0.status == .running }) {
                ThreadSearchIndex.shared.noteThreadSaved(head.threadID)
            }
            return true
        } catch {
            errors.withLock { $0[url] = error.localizedDescription }
            return false
        }
    }

    @discardableResult
    func performWriteSynchronously(for url: URL, writeAction: () throws -> Int) -> Bool {
        beginMutation()
        defer { endMutation() }
        let completions = pending.withLock { $0.removeValue(forKey: url)?.completions ?? [] }
        return queue.sync {
            let result = executeWrite(for: url, writeAction: writeAction)
            for completion in completions { completion(result) }
            if case .success = result { return true }
            return false
        }
    }

    @discardableResult
    func writeSynchronously(_ library: Library, to url: URL) -> Bool {
        performWriteSynchronously(for: url) {
            try write(library, to: url)
        }
    }


    /// A provider-history action must not proceed if its recovery state cannot save.
    /// Awaited rather than run with `queue.sync`: the caller is the main actor, and a
    /// whole-library write queued behind other documents would hold the app still.
    nonisolated(nonsending) func performWriteOrThrow(for url: URL, writeAction: @escaping @Sendable () throws -> Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue(for: url, action: { try writeAction() }) { continuation.resume(with: $0) }
        }
    }

    func writeOrThrow(_ library: Library, to url: URL) async throws {
        try await performWriteOrThrow(for: url) { [self] in
            try write(library, to: url)
        }
    }

    func removeSynchronously(_ url: URL) {
        removeSynchronously([url])
    }

    func removeSynchronously(_ urls: [URL]) {
        beginMutation()
        defer { endMutation() }
        let threadCompletions = pendingThreads.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        let completions = pending.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        queue.sync {
            threadQueue.sync(flags: .barrier) {
                let manager = FileManager.default
                // Read behind the barrier, after any set-aside still running has held its thread.
                var heldByURL: [URL: UUID] = [:]
                for id in held.withLock({ $0 }) {
                    heldByURL[Storage.threadURL(id)] = id
                    heldByURL[Storage.turnsURL(id)] = id
                }
                var heldItems: [UUID: [URL]] = [:]
                var seen = Set<URL>()
                for url in urls where seen.insert(url).inserted {
                    if let id = heldByURL[url] {
                        heldItems[id, default: []].append(url)
                    } else {
                        try? manager.removeItem(at: url)
                    }
                }
                // Move held files out of threads/ into Unreadable/ rather than deleting or stranding them.
                for (id, items) in heldItems {
                    let existing = items.filter { manager.fileExists(atPath: $0.path) }
                    if !existing.isEmpty {
                        let folder = Storage.unreadableFolder(for: id)
                        let existed = manager.fileExists(atPath: folder.path)
                        if (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil {
                            for url in existing {
                                try? manager.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
                            }
                            if !existed, (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                                try? manager.removeItem(at: folder)
                            }
                        }
                    }
                    let remaining = [Storage.threadURL(id), Storage.turnsURL(id)].contains { manager.fileExists(atPath: $0.path) }
                    if !remaining { releaseHold(id) }
                }
            }
            for completion in threadCompletions { completion(false) }
            for completion in completions { completion(.failure(CancellationError())) }
        }
    }

    func readSynchronously<Value>(_ read: () throws -> Value) rethrows -> Value {
        try queue.sync(execute: read)
    }

    func readThreadSynchronously<Value>(for id: UUID, _ read: () throws -> Value) rethrows -> Value {
        var flushed: (success: Bool, completions: [@Sendable (Bool) -> Void])?
        defer {
            if let flushed {
                for completion in flushed.completions { completion(flushed.success) }
            }
        }
        // Runs on `threadQueue` like every other thread write, so a deletion's barrier (and
        // `waitForQueuedWrites`) waits for a flush made here instead of racing it: a flush
        // outside the queue could write a just-deleted thread back to disk.
        return try threadQueue.sync {
            try withThreadLock(id) {
                let url = Storage.threadURL(id)
                if let pending = pendingThreads.withLock({ $0.removeValue(forKey: url) }) {
                    let success = writeThread(pending.snapshot)
                    flushed = (success, pending.completions)
                }
                return try read()
            }
        }
    }

    /// For imports outside the writer queue; never call recursively from a write or maintenance operation.
    func withFileMutation<Value>(_ operation: () throws -> Value) rethrows -> Value {
        beginMutation()
        defer { endMutation() }
        return try queue.sync(execute: operation)
    }

    /// A save submitted during the scan may refer to an old orphan before its queued
    /// write runs. Abort deletion on that submission, not just on published writes.
    /// Admission and each unlink share this short lock; the scan never holds it.
    func performMaintenance(_ operation: @escaping @Sendable (@Sendable (@Sendable () -> Void) -> Bool) -> Void) async {
        let version: UInt64? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                threadQueue.async(flags: .barrier) { [self] in
                    continuation.resume(returning: mutations.withLock { $0.admissions == 0 ? $0.version : nil })
                }
            }
        }
        guard let version else { return }
        await Task.detached(priority: .utility) { [self] in
            operation { deletion in
                queue.sync {
                    mutations.withLock { current in
                        guard current.version == version, current.admissions == 0 else { return false }
                        deletion()
                        return true
                    }
                }
            }
        }.value
    }

    /// Returns once every write queued so far has landed, so a read that follows sees them.
    func waitForQueuedWrites() {
        queue.sync {}
        threadQueue.sync(flags: .barrier) {}
    }

    @discardableResult
    private func write(_ library: Library, to url: URL) throws -> Int {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder.storage.encode(library)
        try data.write(to: url, options: .atomic)
        if url == Storage.libraryURL {
            ThreadSearchIndex.shared.syncLibrary(library)
        }
        return data.count
    }
}
