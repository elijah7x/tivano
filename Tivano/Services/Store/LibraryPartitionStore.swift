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

    private struct HotLibraryBody: Codable, Sendable {
        var projects: [Project]
        var threads: [ChatThread]
    }

    private struct HotLibraryFile: Codable, Sendable {
        var projects: [Project]
        var threads: [ChatThread]
        var writeGeneration: UInt64
        var hasColdPartition: Bool
    }

    private struct ColdLibraryBody: Codable, Sendable {
        var threads: [ChatThread]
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
        var lastHotBody: Data?
        var lastHotIDs: Set<UUID> = []
        var lastHotProjects: [Project]?
        var lastHotThreads: [ChatThread]?
        var lastHasColdPartition: Bool?
        var unversionedHotDigest: String?
        var lastColdBody: Data?
        var lastColdIDs: Set<UUID> = []
        var lastColdThreads: [ChatThread]?
        var generation: UInt64 = 0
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
            self.writeRecordingError(library, root: root, hotURL: hotURL)
        }, completion: completion)
    }

    @discardableResult
    func writeSynchronously(_ library: Library, root: URL = Storage.root) -> Bool {
        let hotURL = Self.hotURL(for: root)
        return DiskWriter.shared.performWriteSynchronously(for: hotURL) {
            writeRecordingError(library, root: root, hotURL: hotURL)
        }
    }

    func writeOrThrow(_ library: Library, root: URL = Storage.root) async throws {
        let hotURL = Self.hotURL(for: root)
        try await DiskWriter.shared.performWriteOrThrow(for: hotURL) { [self] in
            try self.writePartitioned(library, root: root)
        }
    }

    private func writeRecordingError(_ library: Library, root: URL, hotURL: URL) -> Int? {
        do {
            let bytes = try writePartitioned(library, root: root)
            DiskWriter.shared.setWriteError(nil, for: hotURL)
            return bytes
        } catch {
            DiskWriter.shared.setWriteError(error.localizedDescription, for: hotURL)
            NSLog("Tivano could not save %@: %@", hotURL.lastPathComponent, error.localizedDescription)
            return nil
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
                        state.lastHotBody = try? JSONEncoder.storage.encode(
                            HotLibraryBody(projects: probe.projects, threads: probe.threads)
                        )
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
                    state.lastColdBody = try? JSONEncoder.storage.encode(
                        ColdLibraryBody(threads: probe.threads)
                    )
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

    private func writePartitioned(_ library: Library, root: URL) throws -> Int {
        let key = root.standardizedFileURL.path
        var state = states.withLock { $0[key] } ?? seedState(for: root)
        let hotURL = Self.hotURL(for: root)
        let hotPreviousURL = root.appendingPathComponent("library-previous.json")
        let coldURL = Self.coldURL(for: root)
        let coldPreviousURL = root.appendingPathComponent("library-cold-previous.json")
        let fileManager = FileManager.default

        let hotThreads = library.threads.filter { !$0.isArchived }
        let coldThreads = library.threads.filter { $0.isArchived }

        let newHotIDs = Set(hotThreads.map(\.id))
        let newColdIDs = Set(coldThreads.map(\.id))

        let movingToCold = newColdIDs.intersection(state.lastHotIDs)
        let movingToHot = newHotIDs.intersection(state.lastColdIDs)

        let actualHotOnDisk = fileManager.fileExists(atPath: hotURL.path)
        let actualColdOnDisk = fileManager.fileExists(atPath: coldURL.path)
        let hasColdPartition = state.coldPartitionEstablished || actualColdOnDisk || !coldThreads.isEmpty || !movingToCold.isEmpty || !movingToHot.isEmpty

        let newHotBody: Data
        if let cached = state.lastHotBody,
           state.lastHotProjects == library.projects,
           state.lastHotThreads == hotThreads {
            newHotBody = cached
        } else {
            newHotBody = try JSONEncoder.storage.encode(HotLibraryBody(projects: library.projects, threads: hotThreads))
        }

        let newColdBody: Data?
        let coldDirty: Bool
        if !hasColdPartition {
            newColdBody = nil
            coldDirty = false
        } else if actualColdOnDisk,
                  let cached = state.lastColdBody,
                  state.lastColdThreads == coldThreads {
            newColdBody = cached
            coldDirty = false
        } else {
            let encoded = try JSONEncoder.storage.encode(ColdLibraryBody(threads: coldThreads))
            newColdBody = encoded
            coldDirty = !actualColdOnDisk || state.lastColdBody != encoded
        }

        let hotDirty = !actualHotOnDisk
            || state.needsMigration
            || state.lastHasColdPartition != hasColdPartition
            || state.lastHotBody != newHotBody

        if movingToCold.isEmpty && movingToHot.isEmpty && !hotDirty && !coldDirty {
            states.withLock { $0[key] = state }
            return 0
        }

        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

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
            let data = try JSONEncoder.storage.encode(payload)
            try data.write(to: hotURL, options: .atomic)
            if !fileManager.fileExists(atPath: hotPreviousURL.path) {
                try? data.write(to: hotPreviousURL, options: .atomic)
            }
            state.hotFileExists = true
            state.lastHotBody = newHotBody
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

        func writeColdFile(threads: [ChatThread], canonicalBody: Data, ids: Set<UUID>) throws -> Int {
            let gen = nextGen()
            let payload = ColdLibraryFile(
                threads: threads,
                writeGeneration: gen,
                migratingHotDigest: state.unversionedHotDigest,
                knownProjectIDs: knownProjectIDs,
                knownHotThreadIDs: knownHotThreadIDs
            )
            let data = try JSONEncoder.storage.encode(payload)
            try data.write(to: coldURL, options: .atomic)
            if !fileManager.fileExists(atPath: coldPreviousURL.path) {
                try? data.write(to: coldPreviousURL, options: .atomic)
            }
            state.coldFileExists = true
            state.coldPartitionEstablished = true
            state.lastColdBody = canonicalBody
            state.lastColdIDs = ids
            state.lastColdThreads = threads
            states.withLock { $0[key] = state }
            return data.count
        }

        let resolvedColdBody: Data
        if let newColdBody {
            resolvedColdBody = newColdBody
        } else {
            resolvedColdBody = try JSONEncoder.storage.encode(ColdLibraryBody(threads: coldThreads))
        }

        var totalBytes = 0
        if !movingToCold.isEmpty && !movingToHot.isEmpty {
            let transitionalCold = coldThreads + hotThreads.filter { movingToHot.contains($0.id) }
            let transitionalBody = try JSONEncoder.storage.encode(ColdLibraryBody(threads: transitionalCold))
            let transitionalIDs = Set(transitionalCold.map(\.id))
            totalBytes += try writeColdFile(threads: transitionalCold, canonicalBody: transitionalBody, ids: transitionalIDs)
            totalBytes += try writeHotFile()
            totalBytes += try writeColdFile(threads: coldThreads, canonicalBody: resolvedColdBody, ids: newColdIDs)
        } else if !movingToCold.isEmpty {
            totalBytes += try writeColdFile(threads: coldThreads, canonicalBody: resolvedColdBody, ids: newColdIDs)
            totalBytes += try writeHotFile()
        } else if !movingToHot.isEmpty {
            totalBytes += try writeHotFile()
            totalBytes += try writeColdFile(threads: coldThreads, canonicalBody: resolvedColdBody, ids: newColdIDs)
        } else {
            if coldDirty {
                totalBytes += try writeColdFile(threads: coldThreads, canonicalBody: resolvedColdBody, ids: newColdIDs)
            }
            if hotDirty {
                totalBytes += try writeHotFile()
            }
        }
        if root == Storage.root {
            ThreadSearchIndex.shared.syncLibrary(library)
        }
        return totalBytes
    }
}
