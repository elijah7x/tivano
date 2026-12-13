import Foundation
import Synchronization

extension LibraryLoad {
    var recoveryBackups: [URL] {
        guard case let .recovered(_, _, _, backup, _, _, secondaryBackup) = self else { return [] }
        if let secondaryBackup, secondaryBackup != backup { return [backup, secondaryBackup] }
        return [backup]
    }

    var recoveryQuarantines: [URL] {
        guard case let .recovered(_, _, quarantine, _, _, secondaryQuarantine, _) = self else { return [] }
        var urls: [URL] = []
        if let quarantine { urls.append(quarantine) }
        if let secondaryQuarantine, !urls.contains(secondaryQuarantine) { urls.append(secondaryQuarantine) }
        return urls
    }
}

/// Persists `Library` across a hot index (`library.json`: projects + active threads)
/// and a cold index (`library-cold.json`: archived threads), writing only dirty files
/// and ordering cross-partition moves so any mid-move crash preserves every thread.
final class LibraryPartitionStore: Sendable {
    static let shared = LibraryPartitionStore()

    private struct HotLibraryFile: Codable, Sendable {
        var projects: [Project]
        var threads: [ChatThread]
        var writeGeneration: UInt64
        var hasColdPartition: Bool
    }

    private struct ColdLibraryFile: Codable, Sendable {
        var threads: [ChatThread]
        var writeGeneration: UInt64
        var migratingHotDigest: String?
        var knownProjectIDs: [UUID]
        var knownHotThreadIDs: [UUID]
    }

    private struct GenerationProbe: Decodable {
        var writeGeneration: UInt64?
        var hasColdPartition: Bool?
    }

    private struct HotDiskProbe: Decodable {
        var projects: [Project]
        var threads: [ChatThread]
        var writeGeneration: UInt64?
        var hasColdPartition: Bool?
    }

    private struct ColdDiskProbe: Decodable {
        var threads: [ChatThread]
        var writeGeneration: UInt64?
        var migratingHotDigest: String?
        var knownProjectIDs: [UUID]?
        var knownHotThreadIDs: [UUID]?
    }

    private struct PartitionState {
        var lastHotIDs: Set<UUID> = []
        var lastHotProjects: [Project]?
        var lastHotThreads: [ChatThread]?
        var lastHasColdPartition: Bool?
        var unversionedHotDigest: String?
        var lastColdIDs: Set<UUID> = []
        var lastColdThreads: [ChatThread]?
        var generation: UInt64 = 0
        var pendingSearchIDs = Set<UUID>()
        var needsMigration = false
        var hotFileExists = false
        var coldFileExists = false
        var coldPartitionEstablished = false
    }

    static func partitionDigest(_ data: Data) -> String {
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

    private let states = Mutex<[String: PartitionState]>([:])

    static func hotURL(for root: URL) -> URL {
        root.appendingPathComponent("library.json")
    }

    static func coldURL(for root: URL) -> URL {
        root.appendingPathComponent("library-cold.json")
    }

    /// Clears cached partition state for `root` on `DiskWriter.shared`'s serial queue.
    func resetCachedState(for root: URL) {
        let key = root.standardizedFileURL.path
        DiskWriter.shared.readSynchronously {
            states.withLock { _ = $0.removeValue(forKey: key) }
        }
    }

    /// True when both partition files exist on disk while `library.json` lacks `writeGeneration`
    /// (for example after a downgraded save or an interrupted first split), so launch schedules
    /// one normalizing write to persist reconciled hot/cold files.
    func needsLaunchSync(for root: URL) -> Bool {
        let hotURL = Self.hotURL(for: root)
        let coldURL = Self.coldURL(for: root)
        return DiskWriter.shared.readSynchronously {
            let fileManager = FileManager.default
            guard fileManager.fileExists(atPath: hotURL.path),
                  fileManager.fileExists(atPath: coldURL.path),
                  let data = try? Data(contentsOf: hotURL) else { return false }
            let gen = (try? JSONDecoder.storage.decode(GenerationProbe.self, from: data))?.writeGeneration
            return gen == nil
        }
    }

    func encodeAndWrite(_ library: Library, root: URL = Storage.root, completion: @escaping @Sendable (Bool) -> Void) {
        let hotURL = Self.hotURL(for: root)
        DiskWriter.shared.coalesceWrite(for: hotURL, writeAction: { [self] in
            try self.writePartitioned(library, root: root)
        }, completion: completion)
    }

    @discardableResult
    func writeSynchronously(_ library: Library, root: URL = Storage.root) -> Bool {
        let hotURL = Self.hotURL(for: root)
        return DiskWriter.shared.performWriteSynchronously(for: hotURL) {
            try writePartitioned(library, root: root)
        }
    }

    nonisolated(nonsending) func writeOrThrow(_ library: Library, root: URL = Storage.root) async throws {
        let hotURL = Self.hotURL(for: root)
        try await DiskWriter.shared.performWriteOrThrow(for: hotURL) { [self] in
            try self.writePartitioned(library, root: root)
        }
    }

    private func seedState(for root: URL) -> PartitionState {
        var state = PartitionState()
        let hotURL = Self.hotURL(for: root)
        let hotPreviousURL = root.appendingPathComponent("library-previous.json")
        let coldURL = Self.coldURL(for: root)
        let coldPreviousURL = root.appendingPathComponent("library-cold-previous.json")
        let fileManager = FileManager.default

        var diskHotGen: UInt64?
        var prevHotGen: UInt64?
        var diskColdGen: UInt64?
        var prevColdGen: UInt64?
        var diskHasColdPartition = false
        var prevHasColdPartition = false
        var hotHasArchived = false
        var hotDecodeFailed = false

        if fileManager.fileExists(atPath: hotURL.path) {
            state.hotFileExists = true
            if let data = try? Data(contentsOf: hotURL) {
                if let probe = try? JSONDecoder.storage.decode(HotDiskProbe.self, from: data) {
                    diskHotGen = probe.writeGeneration
                    diskHasColdPartition = probe.hasColdPartition ?? false
                    state.lastHasColdPartition = probe.hasColdPartition
                    if diskHotGen == nil {
                        state.unversionedHotDigest = Self.partitionDigest(data)
                    }
                    state.lastHotIDs = Set(probe.threads.map(\.id))
                    hotHasArchived = probe.threads.contains(where: \.isArchived)
                    if !hotHasArchived {
                        state.lastHotProjects = probe.projects
                        state.lastHotThreads = probe.threads
                    }
                } else {
                    let gProbe = try? JSONDecoder.storage.decode(GenerationProbe.self, from: data)
                    diskHotGen = gProbe?.writeGeneration
                    diskHasColdPartition = gProbe?.hasColdPartition ?? false
                    state.lastHasColdPartition = gProbe?.hasColdPartition
                    if diskHotGen == nil {
                        state.unversionedHotDigest = Self.partitionDigest(data)
                    }
                    hotDecodeFailed = true
                }
            } else {
                hotDecodeFailed = true
            }
        }

        if fileManager.fileExists(atPath: hotPreviousURL.path),
           let data = try? Data(contentsOf: hotPreviousURL),
           let gProbe = try? JSONDecoder.storage.decode(GenerationProbe.self, from: data) {
            prevHotGen = gProbe.writeGeneration
            prevHasColdPartition = gProbe.hasColdPartition ?? false
        }

        if fileManager.fileExists(atPath: coldURL.path) {
            state.coldFileExists = true
            if let data = try? Data(contentsOf: coldURL) {
                if let probe = try? JSONDecoder.storage.decode(ColdDiskProbe.self, from: data) {
                    diskColdGen = probe.writeGeneration
                    state.lastColdIDs = Set(probe.threads.map(\.id))
                    state.lastColdThreads = probe.threads
                } else {
                    diskColdGen = (try? JSONDecoder.storage.decode(GenerationProbe.self, from: data))?.writeGeneration
                }
            }
        }

        let coldPrevExists = fileManager.fileExists(atPath: coldPreviousURL.path)
        if coldPrevExists,
           let data = try? Data(contentsOf: coldPreviousURL),
           let gProbe = try? JSONDecoder.storage.decode(GenerationProbe.self, from: data) {
            prevColdGen = gProbe.writeGeneration
        }

        state.generation = max(max(diskHotGen ?? 0, prevHotGen ?? 0), max(diskColdGen ?? 0, prevColdGen ?? 0))
        state.coldPartitionEstablished = state.coldFileExists || diskHasColdPartition || prevHasColdPartition || coldPrevExists
        let hasDuplicates = !state.lastHotIDs.isDisjoint(with: state.lastColdIDs)
        state.needsMigration = state.hotFileExists && (hotHasArchived || diskHotGen == nil || state.lastHasColdPartition == nil || hasDuplicates || hotDecodeFailed)
        return state
    }

    private static func changedThreadIDs(_ library: Library, since state: PartitionState) -> Set<UUID> {
        func names(_ projects: [Project]) -> [UUID: String] {
            Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { _, last in last })
        }
        let before = names(state.lastHotProjects ?? [])
        let after = names(library.projects)
        let hot = state.lastHotThreads ?? []
        let cold = state.lastColdThreads ?? []
        var offsets = [UUID: Int]()
        offsets.reserveCapacity(hot.count + cold.count)
        for i in hot.indices { offsets[hot[i].id] = i }
        for i in cold.indices { offsets[cold[i].id] = hot.count + i }

        var changed = state.pendingSearchIDs
        for thread in library.threads {
            guard let offset = offsets.removeValue(forKey: thread.id) else {
                changed.insert(thread.id)
                continue
            }
            let same = offset < hot.count ? hot[offset] == thread : cold[offset - hot.count] == thread
            if !same || thread.projectID.map({ before[$0] != after[$0] }) == true {
                changed.insert(thread.id)
            }
        }
        changed.formUnion(offsets.keys)
        return changed
    }

    private func writePartitioned(_ library: Library, root: URL) throws -> Int {
        let key = root.standardizedFileURL.path
        var state = states.withLock { $0[key] } ?? seedState(for: root)
        let hotURL = Self.hotURL(for: root)
        let hotPreviousURL = root.appendingPathComponent("library-previous.json")
        let coldURL = Self.coldURL(for: root)
        let coldPreviousURL = root.appendingPathComponent("library-cold-previous.json")
        let fileManager = FileManager.default

        if !state.hotFileExists || !fileManager.fileExists(atPath: root.path) {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var projected = library
        projected.threads = HydraReportStore.project(library.threads, root: root)
        let hotThreads = projected.threads.filter { !$0.isArchived }
        let coldThreads = projected.threads.filter { $0.isArchived }

        let newHotIDs = Set(hotThreads.map(\.id))
        let newColdIDs = Set(coldThreads.map(\.id))

        let movingToCold = newColdIDs.intersection(state.lastHotIDs)
        let movingToHot = newHotIDs.intersection(state.lastColdIDs)

        let actualHotOnDisk = fileManager.fileExists(atPath: hotURL.path)
        let actualColdOnDisk = fileManager.fileExists(atPath: coldURL.path)
        let hasColdPartition = state.coldPartitionEstablished || actualColdOnDisk || !coldThreads.isEmpty || !movingToCold.isEmpty || !movingToHot.isEmpty

        let hotDirty = !actualHotOnDisk
            || state.needsMigration
            || state.lastHasColdPartition != hasColdPartition
            || state.lastHotProjects != library.projects
            || state.lastHotThreads != hotThreads
        let coldDirty = hasColdPartition && (!actualColdOnDisk
            || state.lastColdThreads != coldThreads)

        if movingToCold.isEmpty && movingToHot.isEmpty && !hotDirty && !coldDirty {
            states.withLock { $0[key] = state }
            if root == Storage.root { ThreadSearchIndex.shared.retryPendingLibraryWork() }
            HydraReportStore.scheduleCollection(root: root)
            return 0
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = JSONEncoder.storage.dateEncodingStrategy
        encoder.outputFormatting = JSONEncoder.storage.outputFormatting

        // Each successful leg caches its own state. If a later leg fails, carry
        // its predecessor's changed IDs forward until the next complete save.
        if root == Storage.root {
            state.pendingSearchIDs = Self.changedThreadIDs(projected, since: state)
        }

        let knownProjectIDs = library.projects.map(\.id)
        let knownHotThreadIDs = hotThreads.map(\.id)

        func nextGen() -> UInt64 {
            state.generation &+= 1
            return state.generation
        }

        func writeHotFile() throws -> Int {
            let gen = nextGen()
            let payload = HotLibraryFile(
                projects: library.projects,
                threads: hotThreads,
                writeGeneration: gen,
                hasColdPartition: hasColdPartition
            )
            let data = try encoder.encode(payload)
            try data.write(to: hotURL, options: .atomic)
            if !fileManager.fileExists(atPath: hotPreviousURL.path) {
                try? data.write(to: hotPreviousURL, options: .atomic)
            }
            state.hotFileExists = true
            state.lastHotIDs = newHotIDs
            state.lastHotProjects = library.projects
            state.lastHotThreads = hotThreads
            state.lastHasColdPartition = hasColdPartition
            state.unversionedHotDigest = nil
            state.needsMigration = false
            state.coldPartitionEstablished = hasColdPartition
            states.withLock { $0[key] = state }
            return data.count
        }

        func writeColdFile(threads: [ChatThread], ids: Set<UUID>) throws -> Int {
            let gen = nextGen()
            let payload = ColdLibraryFile(
                threads: threads,
                writeGeneration: gen,
                migratingHotDigest: state.unversionedHotDigest,
                knownProjectIDs: knownProjectIDs,
                knownHotThreadIDs: knownHotThreadIDs
            )
            let data = try encoder.encode(payload)
            try data.write(to: coldURL, options: .atomic)
            if !fileManager.fileExists(atPath: coldPreviousURL.path) {
                try? data.write(to: coldPreviousURL, options: .atomic)
            }
            state.coldFileExists = true
            state.coldPartitionEstablished = true
            state.lastColdIDs = ids
            state.lastColdThreads = threads
            states.withLock { $0[key] = state }
            return data.count
        }

        var totalBytes = 0
        if !movingToCold.isEmpty && !movingToHot.isEmpty {
            let transitionalCold = coldThreads + hotThreads.filter { movingToHot.contains($0.id) }
            let transitionalIDs = Set(transitionalCold.map(\.id))
            totalBytes += try writeColdFile(threads: transitionalCold, ids: transitionalIDs)
            totalBytes += try writeHotFile()
            totalBytes += try writeColdFile(threads: coldThreads, ids: newColdIDs)
        } else if !movingToCold.isEmpty {
            totalBytes += try writeColdFile(threads: coldThreads, ids: newColdIDs)
            totalBytes += try writeHotFile()
        } else if !movingToHot.isEmpty {
            totalBytes += try writeHotFile()
            totalBytes += try writeColdFile(threads: coldThreads, ids: newColdIDs)
        } else {
            if coldDirty {
                totalBytes += try writeColdFile(threads: coldThreads, ids: newColdIDs)
            }
            if hotDirty {
                totalBytes += try writeHotFile()
            }
        }
        if root == Storage.root {
            ThreadSearchIndex.shared.syncLibrary(library, changedIDs: state.pendingSearchIDs)
            states.withLock { $0[key]?.pendingSearchIDs = [] }
        }
        HydraReportStore.scheduleCollection(root: root)
        return totalBytes
    }
}
