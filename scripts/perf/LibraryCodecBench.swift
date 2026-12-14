import Darwin
import Foundation

// Offline, strictly read-only benchmark for Tivano's library decode, startup sequence,
// partitioned save encode, and ThreadSearchIndex.syncLibrary stat pass.
//
// Compiled with `swiftc -O -wmo` alongside real Tivano/Core and Tivano/Services/Store sources.
// The --library-dir mode never writes to the input. --synthetic uses isolated capture storage.

private struct BenchError: Error, CustomStringConvertible, Sendable {
    let message: String
    var description: String { message }
}

/// Mirrors `HotMetadataProbe` (`Storage.swift:87-90`) and `GenerationProbe`
/// (`LibraryPartitionStore.swift:50-53`).
private struct BenchHotMetadataProbe: Decodable, Sendable {
    var writeGeneration: UInt64?
    var hasColdPartition: Bool?
}

/// Mirrors `ColdLibraryPayload` (`Storage.swift:91-97`).
private struct BenchColdLibraryPayload: Decodable, Sendable {
    var threads: [ChatThread]
    var writeGeneration: UInt64?
    var migratingHotDigest: String?
    var knownProjectIDs: [UUID]?
    var knownHotThreadIDs: [UUID]?
}

/// Mirrors `LibraryPartitionStore.HotLibraryBody` (`LibraryPartitionStore.swift:26-29`).
private struct BenchHotLibraryBody: Encodable, Sendable {
    var projects: [Project]
    var threads: [ChatThread]
}

/// Mirrors `LibraryPartitionStore.HotLibraryFile` (`LibraryPartitionStore.swift:31-36`).
private struct BenchHotLibraryFile: Encodable, Sendable {
    var projects: [Project]
    var threads: [ChatThread]
    var writeGeneration: UInt64
    var hasColdPartition: Bool
}

/// Mirrors `LibraryPartitionStore.ColdLibraryBody` (`LibraryPartitionStore.swift:38-40`).
private struct BenchColdLibraryBody: Encodable, Sendable {
    var threads: [ChatThread]
}

/// Mirrors `LibraryPartitionStore.ColdLibraryFile` (`LibraryPartitionStore.swift:42-48`).
private struct BenchColdLibraryFile: Encodable, Sendable {
    var threads: [ChatThread]
    var writeGeneration: UInt64
    var migratingHotDigest: String?
    var knownProjectIDs: [UUID]
    var knownHotThreadIDs: [UUID]
}

private struct CLIOptions: Sendable {
    var libraryDir: URL
    var runs: Int
}

private struct StepStats: Sendable {
    var name: String
    var warmupMs: Double
    var minMs: Double
    var medianMs: Double
    var p95Ms: Double
    var maxMs: Double
    var bytes: Int64?
    var skipped: Bool
    var note: String?
}

private struct StartupPassResult: Sendable {
    var library: Library
    var hotBytes: Int
    var coldBytes: Int?
    var hotFileThreadCount: Int
    var coldFileThreadCount: Int
    var hotWriteGeneration: UInt64?
    var hotHasColdPartition: Bool?
    var coldWriteGeneration: UInt64?
    var previousHotPresent: Bool
    var previousHotMatched: Bool
    var previousColdPresent: Bool
    var previousColdMatched: Bool
    var libraryJsonReads: Int
    var libraryJsonDecodes: Int
    var libraryPreviousJsonDecodes: Int
    var libraryColdJsonDecodes: Int
    var needsLaunchSync: Bool?
    var isInterruptedMigration: Bool
    var isDowngrade: Bool
    var checksum: UInt64
}

private struct SearchMetadataSnapshot: Sendable {
    var metadataByID: [UUID: ThreadSearchMetadata]
    var updatedAtByID: [UUID: Date]
    var knownIDs: Set<UUID>
}

private struct SyncStatSummary: Sendable {
    var knownCount: Int
    var existingCount: Int
    var missingCount: Int
    var totalHeadBytes: Int64
    var checksum: UInt64
}

private struct DirStatSummary: Sendable {
    var entryCount: Int
    var jsonFileCount: Int
    var turnsDirCount: Int
    var totalBytes: Int64
    var checksum: UInt64
}

@main
struct LibraryCodecBench {
    static func main() {
        setbuf(stdout, nil)
        do {
            if CommandLine.arguments.dropFirst().first == "--synthetic" {
                try synthetic(CommandLine.arguments)
                return
            }
            let options = try parseArguments(CommandLine.arguments)
            try runBenchmark(options: options)
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    // MARK: - CLI Parsing & Read-Only Input Validation

    private static func usageText() -> String {
        "usage: library-codec-bench --library-dir <dir> [--runs N]\n"
    }

    private static func parseArguments(_ args: [String]) throws -> CLIOptions {
        var libraryDirPath: String?
        var runs = 15
        var index = 1

        while index < args.count {
            let arg = args[index]
            if arg == "-h" || arg == "--help" {
                print(usageText(), terminator: "")
                exit(0)
            } else if arg == "--library-dir" {
                guard index + 1 < args.count else {
                    throw BenchError(message: "--library-dir requires a path argument\n" + usageText())
                }
                libraryDirPath = args[index + 1]
                index += 2
            } else if arg.hasPrefix("--library-dir=") {
                libraryDirPath = String(arg.dropFirst("--library-dir=".count))
                index += 1
            } else if arg == "--runs" {
                guard index + 1 < args.count else {
                    throw BenchError(message: "--runs requires an integer argument\n" + usageText())
                }
                guard let parsed = Int(args[index + 1]), parsed >= 1 else {
                    throw BenchError(message: "--runs must be an integer >= 1 (got '\(args[index + 1])')")
                }
                runs = parsed
                index += 2
            } else if arg.hasPrefix("--runs=") {
                let raw = String(arg.dropFirst("--runs=".count))
                guard let parsed = Int(raw), parsed >= 1 else {
                    throw BenchError(message: "--runs must be an integer >= 1 (got '\(raw)')")
                }
                runs = parsed
                index += 1
            } else {
                throw BenchError(message: "Unknown argument: \(arg)\n" + usageText())
            }
        }

        guard let rawPath = libraryDirPath, !rawPath.isEmpty else {
            throw BenchError(message: "--library-dir is required and must not be empty\n" + usageText())
        }

        let expanded = (rawPath as NSString).expandingTildeInPath
        let dirURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw BenchError(message: "--library-dir does not exist or is not a directory: \(dirURL.path)")
        }

        let hotURL = LibraryPartitionStore.hotURL(for: dirURL)
        var hotIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: hotURL.path, isDirectory: &hotIsDir), !hotIsDir.boolValue else {
            throw BenchError(message: "missing required file library.json in \(dirURL.path)")
        }
        guard fileManager.isReadableFile(atPath: hotURL.path) else {
            throw BenchError(message: "library.json is not readable: \(hotURL.path)")
        }

        return CLIOptions(libraryDir: dirURL, runs: runs)
    }

    // MARK: - Timing & Statistics

    @inline(__always)
    private static func milliseconds(from duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let clamped = min(max(p, 0.0), 1.0)
        let position = clamped * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }

    @inline(never)
    private static func measureStep(
        name: String,
        runs: Int,
        bytes: Int64? = nil,
        note: String? = nil,
        sink: inout UInt64,
        body: () throws -> UInt64
    ) throws -> StepStats {
        let warmStart = ContinuousClock.now
        let warmToken = try autoreleasepool {
            try body()
        }
        let warmupMs = milliseconds(from: warmStart.duration(to: .now))
        sink = (sink &* 0x100000001b3) ^ warmToken

        var samples: [Double] = []
        samples.reserveCapacity(runs)
        for _ in 0..<runs {
            let start = ContinuousClock.now
            let token = try autoreleasepool {
                try body()
            }
            let elapsedMs = milliseconds(from: start.duration(to: .now))
            samples.append(elapsedMs)
            sink = (sink &* 0x100000001b3) ^ token
        }

        samples.sort()
        return StepStats(
            name: name,
            warmupMs: warmupMs,
            minMs: samples[0],
            medianMs: percentile(samples, p: 0.50),
            p95Ms: percentile(samples, p: 0.95),
            maxMs: samples[samples.count - 1],
            bytes: bytes,
            skipped: false,
            note: note
        )
    }

    private static func skippedStep(name: String, note: String) -> StepStats {
        StepStats(
            name: name,
            warmupMs: 0,
            minMs: 0,
            medianMs: 0,
            p95Ms: 0,
            maxMs: 0,
            bytes: nil,
            skipped: true,
            note: note
        )
    }

    // MARK: - Production Path Mirrors (Read-Only)

    /// Mirrors `ThreadSearchIndex.updateMetadata(from:)` (`ThreadSearchIndex.swift:369-398`),
    /// using `uniquingKeysWith:` so duplicate project IDs never trap.
    private static func buildSearchMetadata(from library: Library) -> SearchMetadataSnapshot {
        let projectNames = Dictionary(
            library.projects.map { ($0.id, $0.name) },
            uniquingKeysWith: { _, latest in latest }
        )
        var metadataByID: [UUID: ThreadSearchMetadata] = [:]
        metadataByID.reserveCapacity(library.threads.count)
        var updatedAtByID: [UUID: Date] = [:]
        updatedAtByID.reserveCapacity(library.threads.count)
        var knownIDs = Set<UUID>()
        knownIDs.reserveCapacity(library.threads.count)

        for thread in library.threads {
            let meta = ThreadSearchMetadata(
                id: thread.id,
                title: thread.title,
                projectName: thread.projectID.flatMap { projectNames[$0] },
                branch: thread.branch,
                hydraPersona: thread.hydra?.persona.name,
                hydraTask: thread.hydra?.task
            )
            metadataByID[thread.id] = meta
            updatedAtByID[thread.id] = thread.updatedAt
            knownIDs.insert(thread.id)
        }
        return SearchMetadataSnapshot(
            metadataByID: metadataByID,
            updatedAtByID: updatedAtByID,
            knownIDs: knownIDs
        )
    }

    /// Mirrors `ThreadSearchIndex.metaHash(for:)` (`ThreadSearchIndex.swift:405-427`).
    private static func computeMetaHash(for metadata: ThreadSearchMetadata?) -> Int64 {
        guard let metadata else { return 0 }
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        func mixOptional(_ value: String?) {
            if let value {
                mix(1)
                for byte in value.utf8 { mix(byte) }
            } else {
                mix(0)
            }
            mix(0xFF)
        }
        mixOptional(metadata.title)
        mixOptional(metadata.projectName)
        mixOptional(metadata.branch)
        mixOptional(metadata.hydraPersona)
        mixOptional(metadata.hydraTask)
        return Int64(bitPattern: hash)
    }

    /// Mirrors `ThreadSearchIndex.headFileStat(for:)` (`ThreadSearchIndex.swift:929-937`).
    private static func headFileStat(in threadsDirectory: URL, for threadID: UUID) -> (exists: Bool, mtime: Double, size: Int64) {
        let url = threadsDirectory.appendingPathComponent("\(threadID.uuidString).json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (false, 0, 0)
        }
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return (true, mtime, size)
    }

    /// Mirrors `ThreadSearchIndex.syncLibrary` metadata build + per-thread head stat/hash pass
    /// (`ThreadSearchIndex.swift:210-211, 369-398, 405-427, 652-662, 929-937`).
    private static func runSyncLibraryStatPass(library: Library, threadsDirectory: URL) -> SyncStatSummary {
        let snapshot = buildSearchMetadata(from: library)
        var existingCount = 0
        var missingCount = 0
        var totalHeadBytes: Int64 = 0
        var checksum: UInt64 = UInt64(truncatingIfNeeded: snapshot.knownIDs.count)

        for threadID in snapshot.knownIDs {
            let stat = headFileStat(in: threadsDirectory, for: threadID)
            let targetMetaHash = computeMetaHash(for: snapshot.metadataByID[threadID])
            if stat.exists {
                existingCount += 1
                totalHeadBytes += stat.size
            } else {
                missingCount += 1
            }
            checksum ^= stat.mtime.bitPattern
            checksum = (checksum &* 0x100000001b3) ^ UInt64(bitPattern: stat.size) ^ UInt64(bitPattern: targetMetaHash)
        }
        return SyncStatSummary(
            knownCount: snapshot.knownIDs.count,
            existingCount: existingCount,
            missingCount: missingCount,
            totalHeadBytes: totalHeadBytes,
            checksum: checksum
        )
    }

    /// Lists `threads/` and runs `attributesOfItem(atPath:)` on every entry in the directory.
    private static func runThreadsDirectoryStatAll(threadsDirectory: URL) throws -> DirStatSummary {
        let fileManager = FileManager.default
        let names = try fileManager.contentsOfDirectory(atPath: threadsDirectory.path)
        var jsonFileCount = 0
        var turnsDirCount = 0
        var totalBytes: Int64 = 0
        var checksum: UInt64 = UInt64(truncatingIfNeeded: names.count)

        for name in names {
            let entryPath = threadsDirectory.appendingPathComponent(name).path
            if let attributes = try? fileManager.attributesOfItem(atPath: entryPath) {
                let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                totalBytes += size
                checksum ^= mtime.bitPattern ^ UInt64(bitPattern: size)
            }
            if name.hasSuffix(".json") {
                jsonFileCount += 1
            } else if name.hasSuffix(".turns") {
                turnsDirCount += 1
            }
        }
        return DirStatSummary(
            entryCount: names.count,
            jsonFileCount: jsonFileCount,
            turnsDirCount: turnsDirCount,
            totalBytes: totalBytes,
            checksum: checksum
        )
    }

    /// Read-only mirror of `Storage.loadLibraryRecovering()` (`Storage.swift:86-617`) for clean
    /// libraries: reads and decodes `library.json` (both `Library` and `HotMetadataProbe`),
    /// checks `previousHotHadCold` if `!hasColdPartition`, reads and decodes `library-cold.json`
    /// if present, executes the read-only size+byte comparison of `syncPreviousBackup` without
    /// ever writing, merges hot+cold threads with the same tie-breaker, and runs the synchronous
    /// `ThreadSearchIndex.updateMetadata` pass.
    private static func runLoadLibraryRecoveringReadOnly(at libraryDir: URL) throws -> StartupPassResult {
        let fileManager = FileManager.default
        let hotURL = LibraryPartitionStore.hotURL(for: libraryDir)
        let previousURL = libraryDir.appendingPathComponent("library-previous.json")
        let coldURL = LibraryPartitionStore.coldURL(for: libraryDir)
        let coldPreviousURL = libraryDir.appendingPathComponent("library-cold-previous.json")

        func checkPreviousBackupReadOnly(_ data: Data, against url: URL) -> (present: Bool, matched: Bool) {
            // Mirrors Storage.swift:136-138 without ever calling data.write(...)
            let previousSize = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int)
            let present = (previousSize != nil)
            let matched = (previousSize == data.count) && ((try? Data(contentsOf: url)) == data)
            return (present, matched)
        }

        var libraryJsonReads = 0
        var libraryJsonDecodes = 0
        var libraryPreviousJsonDecodes = 0
        var libraryColdJsonDecodes = 0

        // Storage.swift:154-159
        let hotData = try Data(contentsOf: hotURL)
        libraryJsonReads += 1
        let hotLibrary = try JSONDecoder.storage.decode(Library.self, from: hotData)
        libraryJsonDecodes += 1
        let hotProbe = try? JSONDecoder.storage.decode(BenchHotMetadataProbe.self, from: hotData)
        libraryJsonDecodes += 1
        let hotGen = hotProbe?.writeGeneration
        let hotHasColdPartition = hotProbe?.hasColdPartition ?? false

        // Storage.swift:265-272
        var previousHotHadCold = false
        if !hotHasColdPartition, fileManager.fileExists(atPath: previousURL.path),
           let prevData = try? Data(contentsOf: previousURL) {
            libraryPreviousJsonDecodes += 1
            if let probe = try? JSONDecoder.storage.decode(BenchHotMetadataProbe.self, from: prevData) {
                previousHotHadCold = probe.hasColdPartition ?? false
            }
        }
        let coldPreviousExists = fileManager.fileExists(atPath: coldPreviousURL.path)
        let coldPartitionExpected = hotHasColdPartition || previousHotHadCold || coldPreviousExists

        // Storage.swift:286-302 & 372-444
        var coldThreads: [ChatThread] = []
        var coldGen: UInt64?
        var coldMigratingHotDigest: String?
        var coldDataOpt: Data?

        if fileManager.fileExists(atPath: coldURL.path) {
            let coldData = try Data(contentsOf: coldURL)
            let payload = try JSONDecoder.storage.decode(BenchColdLibraryPayload.self, from: coldData)
            libraryColdJsonDecodes += 1
            coldDataOpt = coldData
            coldThreads = payload.threads
            coldGen = payload.writeGeneration
            coldMigratingHotDigest = payload.migratingHotDigest
        } else if !coldPartitionExpected {
            // Storage.swift:381-389 (monolithic / unsplit library)
            let prevHot = checkPreviousBackupReadOnly(hotData, against: previousURL)
            let meta = buildSearchMetadata(from: hotLibrary)
            let checksum = UInt64(truncatingIfNeeded: hotLibrary.projects.count)
                ^ (UInt64(truncatingIfNeeded: hotLibrary.threads.count) << 16)
                ^ UInt64(truncatingIfNeeded: meta.knownIDs.count)
                ^ (prevHot.matched ? 1 : 0)
            return StartupPassResult(
                library: hotLibrary,
                hotBytes: hotData.count,
                coldBytes: nil,
                hotFileThreadCount: hotLibrary.threads.count,
                coldFileThreadCount: 0,
                hotWriteGeneration: hotGen,
                hotHasColdPartition: hotProbe?.hasColdPartition,
                coldWriteGeneration: nil,
                previousHotPresent: prevHot.present,
                previousHotMatched: prevHot.matched,
                previousColdPresent: false,
                previousColdMatched: false,
                libraryJsonReads: libraryJsonReads,
                libraryJsonDecodes: libraryJsonDecodes,
                libraryPreviousJsonDecodes: libraryPreviousJsonDecodes,
                libraryColdJsonDecodes: libraryColdJsonDecodes,
                needsLaunchSync: nil,
                isInterruptedMigration: false,
                isDowngrade: false,
                checksum: checksum
            )
        } else if coldPreviousExists {
            // Storage.swift:395-405 (read-only recovery fallback)
            let previousCold = try Data(contentsOf: coldPreviousURL)
            let payload = try JSONDecoder.storage.decode(BenchColdLibraryPayload.self, from: previousCold)
            libraryColdJsonDecodes += 1
            coldThreads = payload.threads
            coldGen = payload.writeGeneration
            coldMigratingHotDigest = payload.migratingHotDigest
        } else {
            throw BenchError(message: "library.json expects a cold partition, but neither library-cold.json nor library-cold-previous.json exists")
        }

        // Storage.swift:446-456
        let isInterruptedMigration: Bool
        if hotGen == nil, coldGen != nil, let expectedDigest = coldMigratingHotDigest {
            isInterruptedMigration = (LibraryPartitionStore.partitionDigest(hotData) == expectedDigest)
        } else {
            isInterruptedMigration = false
        }
        let isDowngrade = (hotGen == nil && coldGen != nil && !isInterruptedMigration)

        // Storage.swift:564-565 (read-only check only; never writes)
        let prevHot = checkPreviousBackupReadOnly(hotData, against: previousURL)
        let prevCold: (present: Bool, matched: Bool)
        if let coldData = coldDataOpt {
            prevCold = checkPreviousBackupReadOnly(coldData, against: coldPreviousURL)
        } else {
            prevCold = (coldPreviousExists, false)
        }

        // Storage.swift:567-604
        let coldWinsDuplicate: Bool
        if isInterruptedMigration {
            coldWinsDuplicate = true
        } else if isDowngrade {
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

        // Storage.swift:605 -> ThreadSearchIndex.scheduleBackfill -> updateMetadata(from:)
        let meta = buildSearchMetadata(from: mergedLibrary)

        let checksum = UInt64(truncatingIfNeeded: mergedLibrary.projects.count)
            ^ (UInt64(truncatingIfNeeded: mergedLibrary.threads.count) << 16)
            ^ UInt64(truncatingIfNeeded: meta.knownIDs.count)
            ^ (hotGen ?? 0)
            ^ ((coldGen ?? 0) << 1)
            ^ (prevHot.matched ? 0x10 : 0)
            ^ (prevCold.matched ? 0x20 : 0)

        return StartupPassResult(
            library: mergedLibrary,
            hotBytes: hotData.count,
            coldBytes: coldDataOpt?.count,
            hotFileThreadCount: hotLibrary.threads.count,
            coldFileThreadCount: coldThreads.count,
            hotWriteGeneration: hotGen,
            hotHasColdPartition: hotProbe?.hasColdPartition,
            coldWriteGeneration: coldGen,
            previousHotPresent: prevHot.present,
            previousHotMatched: prevHot.matched,
            previousColdPresent: prevCold.present,
            previousColdMatched: prevCold.matched,
            libraryJsonReads: libraryJsonReads,
            libraryJsonDecodes: libraryJsonDecodes,
            libraryPreviousJsonDecodes: libraryPreviousJsonDecodes,
            libraryColdJsonDecodes: libraryColdJsonDecodes,
            needsLaunchSync: nil,
            isInterruptedMigration: isInterruptedMigration,
            isDowngrade: isDowngrade,
            checksum: checksum
        )
    }

    /// Mirrors `AppModel.bootstrap()` startup storage path:
    /// `Storage.loadLibraryRecovering()` (`AppModel.swift:609`) followed by
    /// `LibraryPartitionStore.shared.needsLaunchSync(for:)` (`AppModel.swift:703`,
    /// `LibraryPartitionStore.swift:130-141`, using `DiskWriter.shared.readSynchronously`).
    private static func runFullStartupSequenceReadOnly(at libraryDir: URL) throws -> StartupPassResult {
        var result = try runLoadLibraryRecoveringReadOnly(at: libraryDir)
        let fileManager = FileManager.default
        let hotURL = LibraryPartitionStore.hotURL(for: libraryDir)
        let coldURL = LibraryPartitionStore.coldURL(for: libraryDir)
        let willDecodeInNeedsLaunchSync =
            fileManager.fileExists(atPath: hotURL.path) && fileManager.fileExists(atPath: coldURL.path)

        let needsSync = LibraryPartitionStore.shared.needsLaunchSync(for: libraryDir)
        if willDecodeInNeedsLaunchSync {
            result.libraryJsonReads += 1
            result.libraryJsonDecodes += 1
        }
        result.needsLaunchSync = needsSync
        result.checksum ^= needsSync ? 0x40 : 0x80
        return result
    }

    private static func synthetic(_ args: [String]) throws {
        let manager = FileManager.default
        guard args.count == 7, let count = Int(args[2]), [2000, 5000].contains(count),
              args[3] == "--runs", let runs = Int(args[4]), runs > 0,
              args[5] == "--website-captures", CaptureRun.isEnabled, let root = CaptureRun.storageRoot,
              root == Storage.root, !manager.fileExists(atPath: root.path),
              root.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path ==
                URL(fileURLWithPath: manager.currentDirectoryPath).resolvingSymlinksInPath().path,
              manager.currentDirectoryPath.contains("tivano-library-codec-bench-") else {
            throw BenchError(message: "synthetic run requires a fresh isolated capture root")
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let heads = count * 85 / 100
        var library = Library()
        for i in 0..<count {
            var thread = ChatThread(projectID: nil, provider: .claude, model: "test", effort: "medium", runtimeMode: .supervised)
            thread.title = "thread \(i)"
            if i < heads {
                var head = HydraHeadInfo(index: i % 10, task: "fixture \(i)", kind: .tivano, origin: .delegated)
                let prefix = "report \(i) "
                head.summary = prefix + String(repeating: "x", count: 6144 - prefix.utf8.count)
                head.status = .completed
                thread.hydra = head
            }
            library.threads.append(thread)
        }
        let hot = Storage.libraryURL
        let inline = try JSONEncoder.storage.encode(library)
        try inline.write(to: hot, options: .atomic)
        var sink: UInt64 = 0
        func startup() throws -> UInt64 {
            guard case let .loaded(loaded) = Storage.loadLibraryRecovering(),
                  loaded.threads.count == count,
                  loaded.threads.prefix(heads).allSatisfy({ $0.hydra?.summary?.utf8.count == 6144 }) else {
                throw BenchError(message: "synthetic startup lost threads or reports")
            }
            return UInt64(loaded.threads.count)
        }
        var stats = [StepStats]()
        stats.append(try measureStep(name: "inline_startup", runs: runs, sink: &sink, body: startup))
        var revision = 0
        stats.append(try measureStep(name: "inline_double_encode_save", runs: runs, sink: &sink) {
            revision += 1
            library.threads[0].title = "revision \(revision)"
            let body = try JSONEncoder.storage.encode(BenchHotLibraryBody(projects: [], threads: library.threads))
            let data = try JSONEncoder.storage.encode(BenchHotLibraryFile(projects: [], threads: library.threads,
                writeGeneration: UInt64(revision), hasColdPartition: false))
            try data.write(to: hot, options: .atomic)
            return UInt64(body.count + data.count)
        })
        let store = LibraryPartitionStore.shared
        guard store.writeSynchronously(library, root: root) else { throw BenchError(message: "migration failed") }
        let data = try Data(contentsOf: hot)
        let decoded = try JSONDecoder.storage.decode(Library.self, from: data)
        guard decoded.threads.allSatisfy({ $0.hydra?.summary == nil }) else {
            throw BenchError(message: "reports stayed inline")
        }
        stats.append(try measureStep(name: "hot_save", runs: runs, sink: &sink) {
            revision += 1
            library.threads[0].title = "revision \(revision)"
            guard store.writeSynchronously(library, root: root),
                  let size = DiskWriter.shared.lastWrittenSize(of: hot), size > 0 else {
                throw BenchError(message: "changed save skipped")
            }
            return UInt64(size)
        })
        stats.append(try measureStep(name: "startup_with_reports", runs: runs, sink: &sink, body: startup))
        print("synthetic threads=\(count) heads=\(heads) inline_bytes=\(inline.count) hot_bytes=\(data.count) runs=\(runs)")
        for step in stats {
            print("\(step.name) median_ms=\(formatMs(step.medianMs)) p95_ms=\(formatMs(step.p95Ms)) checksum=\(sink)")
        }
    }

    // MARK: - Benchmark Runner

    private static func runBenchmark(options: CLIOptions) throws {
        let libraryDir = options.libraryDir
        let runs = options.runs
        let fileManager = FileManager.default

        let hotURL = LibraryPartitionStore.hotURL(for: libraryDir)
        let coldURL = LibraryPartitionStore.coldURL(for: libraryDir)
        let previousHotURL = libraryDir.appendingPathComponent("library-previous.json")
        let previousColdURL = libraryDir.appendingPathComponent("library-cold-previous.json")
        let threadsDir = libraryDir.appendingPathComponent("threads", isDirectory: true)

        // Baseline inspection (strictly read-only).
        let baselineStartup = try runFullStartupSequenceReadOnly(at: libraryDir)
        let mergedLibrary = baselineStartup.library
        let hotData = try Data(contentsOf: hotURL)
        let coldExists = fileManager.fileExists(atPath: coldURL.path)
        let coldData: Data? = coldExists ? try Data(contentsOf: coldURL) : nil

        let previousHotSize: Int64? = (try? fileManager.attributesOfItem(atPath: previousHotURL.path)[.size] as? NSNumber)?.int64Value
        let previousColdSize: Int64? = (try? fileManager.attributesOfItem(atPath: previousColdURL.path)[.size] as? NSNumber)?.int64Value

        var threadsDirFlag: ObjCBool = false
        let threadsDirExists = fileManager.fileExists(atPath: threadsDir.path, isDirectory: &threadsDirFlag) && threadsDirFlag.boolValue

        let activeThreads = mergedLibrary.threads.filter { !$0.isArchived }
        let archivedThreads = mergedLibrary.threads.filter { $0.isArchived }
        let hasColdPartitionForSave = (baselineStartup.hotHasColdPartition ?? false) || coldExists || !archivedThreads.isEmpty
        let nextGeneration = max(baselineStartup.hotWriteGeneration ?? 0, baselineStartup.coldWriteGeneration ?? 0) &+ 1
        let knownProjectIDs = mergedLibrary.projects.map(\.id)
        let knownHotThreadIDs = activeThreads.map(\.id)

        // Pre-compute encoded payload sizes once to report exact byte counts.
        let hotBodyTemplate = BenchHotLibraryBody(projects: mergedLibrary.projects, threads: activeThreads)
        let hotFileTemplate = BenchHotLibraryFile(
            projects: mergedLibrary.projects,
            threads: activeThreads,
            writeGeneration: nextGeneration,
            hasColdPartition: hasColdPartitionForSave
        )
        let hotBodyEncodedBytes = Int64(try JSONEncoder.storage.encode(hotBodyTemplate).count)
        let hotFileEncodedBytes = Int64(try JSONEncoder.storage.encode(hotFileTemplate).count)

        let coldBodyEncodedBytes: Int64?
        let coldFileEncodedBytes: Int64?
        if !archivedThreads.isEmpty {
            let coldBody = BenchColdLibraryBody(threads: archivedThreads)
            let coldFile = BenchColdLibraryFile(
                threads: archivedThreads,
                writeGeneration: nextGeneration,
                migratingHotDigest: nil,
                knownProjectIDs: knownProjectIDs,
                knownHotThreadIDs: knownHotThreadIDs
            )
            coldBodyEncodedBytes = Int64(try JSONEncoder.storage.encode(coldBody).count)
            coldFileEncodedBytes = Int64(try JSONEncoder.storage.encode(coldFile).count)
        } else {
            coldBodyEncodedBytes = nil
            coldFileEncodedBytes = nil
        }

        let baselineSyncStat = runSyncLibraryStatPass(library: mergedLibrary, threadsDirectory: threadsDir)
        let baselineDirStat: DirStatSummary? = threadsDirExists ? try runThreadsDirectoryStatAll(threadsDirectory: threadsDir) : nil

        var sink: UInt64 = 0xcbf29ce484222325
        var results: [StepStats] = []

        // 1. Read library.json (Storage.swift:154)
        results.append(try measureStep(
            name: "read_library_json",
            runs: runs,
            bytes: Int64(hotData.count),
            sink: &sink
        ) {
            let data = try Data(contentsOf: hotURL)
            return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.first ?? 0) ^ (UInt64(data.last ?? 0) << 8)
        })

        // 2. Decode library.json as Library (Storage.swift:156)
        results.append(try measureStep(
            name: "decode_library_hot",
            runs: runs,
            bytes: Int64(hotData.count),
            sink: &sink
        ) {
            let decoded = try JSONDecoder.storage.decode(Library.self, from: hotData)
            return UInt64(truncatingIfNeeded: decoded.projects.count)
                ^ (UInt64(truncatingIfNeeded: decoded.threads.count) << 16)
                ^ UInt64(truncatingIfNeeded: decoded.threads.first?.title.utf8.count ?? 0)
        })

        // 3. Decode library.json as HotMetadataProbe / GenerationProbe (Storage.swift:157, LibraryPartitionStore.swift:138)
        results.append(try measureStep(
            name: "decode_hot_metadata_probe",
            runs: runs,
            bytes: Int64(hotData.count),
            sink: &sink
        ) {
            let probe = try JSONDecoder.storage.decode(BenchHotMetadataProbe.self, from: hotData)
            return (probe.writeGeneration ?? 0) ^ (probe.hasColdPartition == true ? 1 : 0)
        })

        // 4. Read & decode library-cold.json if present (Storage.swift:287, 293)
        if let coldData {
            results.append(try measureStep(
                name: "read_library_cold_json",
                runs: runs,
                bytes: Int64(coldData.count),
                sink: &sink
            ) {
                let data = try Data(contentsOf: coldURL)
                return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.first ?? 0) ^ (UInt64(data.last ?? 0) << 8)
            })
            results.append(try measureStep(
                name: "decode_library_cold",
                runs: runs,
                bytes: Int64(coldData.count),
                sink: &sink
            ) {
                let payload = try JSONDecoder.storage.decode(BenchColdLibraryPayload.self, from: coldData)
                return UInt64(truncatingIfNeeded: payload.threads.count) ^ (payload.writeGeneration ?? 0)
            })
        } else {
            results.append(skippedStep(name: "read_library_cold_json", note: "library-cold.json not present"))
            results.append(skippedStep(name: "decode_library_cold", note: "library-cold.json not present"))
        }

        // 5a. Storage.loadLibraryRecovering() read-only mirror (Storage.swift:86-617)
        let startupBytes = Int64(hotData.count) + Int64(coldData?.count ?? 0)
        let loadRecoveringStats = try measureStep(
            name: "startup_load_library_recovering",
            runs: runs,
            bytes: startupBytes,
            sink: &sink
        ) {
            let pass = try runLoadLibraryRecoveringReadOnly(at: libraryDir)
            return pass.checksum
        }
        results.append(loadRecoveringStats)

        // 5b. Real LibraryPartitionStore.shared.needsLaunchSync(for:) via DiskWriter.shared.readSynchronously
        // (AppModel.swift:703, LibraryPartitionStore.swift:130-141, Storage.swift:1301-1303)
        let needsSyncStats = try measureStep(
            name: "startup_needs_launch_sync",
            runs: runs,
            bytes: coldExists ? Int64(hotData.count) : 0,
            sink: &sink
        ) {
            let needs = LibraryPartitionStore.shared.needsLaunchSync(for: libraryDir)
            return needs ? 1 : 0
        }
        results.append(needsSyncStats)

        // 5c. Full startup sequence as performed today (Storage.loadLibraryRecovering + needsLaunchSync)
        let fullStartupStats = try measureStep(
            name: "startup_full_sequence",
            runs: runs,
            bytes: startupBytes + (coldExists ? Int64(hotData.count) : 0),
            sink: &sink
        ) {
            let pass = try runFullStartupSequenceReadOnly(at: libraryDir)
            return pass.checksum
        }
        results.append(fullStartupStats)

        // 6a. Encode HotLibraryBody (LibraryPartitionStore.swift:293)
        let encodeHotBodyStats = try measureStep(
            name: "encode_hot_library_body",
            runs: runs,
            bytes: hotBodyEncodedBytes,
            sink: &sink
        ) {
            let data = try JSONEncoder.storage.encode(
                BenchHotLibraryBody(projects: mergedLibrary.projects, threads: activeThreads)
            )
            return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.last ?? 0)
        }
        results.append(encodeHotBodyStats)

        // 6b. Encode HotLibraryFile (LibraryPartitionStore.swift:340)
        let encodeHotFileStats = try measureStep(
            name: "encode_hot_library_file",
            runs: runs,
            bytes: hotFileEncodedBytes,
            sink: &sink
        ) {
            let data = try JSONEncoder.storage.encode(
                BenchHotLibraryFile(
                    projects: mergedLibrary.projects,
                    threads: activeThreads,
                    writeGeneration: nextGeneration,
                    hasColdPartition: hasColdPartitionForSave
                )
            )
            return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.last ?? 0)
        }
        results.append(encodeHotFileStats)

        // 6c. Full dirty routine hot save encode in writePartitioned (LibraryPartitionStore.swift:274-294, 333-340):
        // partitions library.threads, builds ID sets, encodes HotLibraryBody (dirty check) + HotLibraryFile (write payload).
        let encodeRoutineSaveStats = try measureStep(
            name: "encode_routine_hot_save",
            runs: runs,
            bytes: hotBodyEncodedBytes + hotFileEncodedBytes,
            sink: &sink
        ) {
            let hot = mergedLibrary.threads.filter { !$0.isArchived }
            let cold = mergedLibrary.threads.filter { $0.isArchived }
            let newHotIDs = Set(hot.map(\.id))
            let newColdIDs = Set(cold.map(\.id))
            let bodyData = try JSONEncoder.storage.encode(
                BenchHotLibraryBody(projects: mergedLibrary.projects, threads: hot)
            )
            let fileData = try JSONEncoder.storage.encode(
                BenchHotLibraryFile(
                    projects: mergedLibrary.projects,
                    threads: hot,
                    writeGeneration: nextGeneration,
                    hasColdPartition: hasColdPartitionForSave
                )
            )
            return UInt64(truncatingIfNeeded: bodyData.count)
                ^ (UInt64(truncatingIfNeeded: fileData.count) << 16)
                ^ UInt64(truncatingIfNeeded: newHotIDs.count)
                ^ (UInt64(truncatingIfNeeded: newColdIDs.count) << 8)
        }
        results.append(encodeRoutineSaveStats)

        // 6d. Cold partition encodes (only runs when archived threads change or cross partitions)
        if !archivedThreads.isEmpty, let coldBodyEncodedBytes, let coldFileEncodedBytes {
            results.append(try measureStep(
                name: "encode_cold_library_body",
                runs: runs,
                bytes: coldBodyEncodedBytes,
                sink: &sink
            ) {
                let data = try JSONEncoder.storage.encode(BenchColdLibraryBody(threads: archivedThreads))
                return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.last ?? 0)
            })
            results.append(try measureStep(
                name: "encode_cold_library_file",
                runs: runs,
                bytes: coldFileEncodedBytes,
                sink: &sink
            ) {
                let data = try JSONEncoder.storage.encode(
                    BenchColdLibraryFile(
                        threads: archivedThreads,
                        writeGeneration: nextGeneration,
                        migratingHotDigest: nil,
                        knownProjectIDs: knownProjectIDs,
                        knownHotThreadIDs: knownHotThreadIDs
                    )
                )
                return UInt64(truncatingIfNeeded: data.count) ^ UInt64(data.last ?? 0)
            })
        } else {
            results.append(skippedStep(name: "encode_cold_library_body", note: "no archived threads"))
            results.append(skippedStep(name: "encode_cold_library_file", note: "no archived threads"))
        }

        // 7a. ThreadSearchIndex.syncLibrary metadata + per-thread headFileStat + metaHash pass
        // (ThreadSearchIndex.swift:210-211, 369-398, 405-427, 652-662, 929-937)
        results.append(try measureStep(
            name: "sync_library_metadata_and_stat",
            runs: runs,
            bytes: baselineSyncStat.totalHeadBytes,
            note: threadsDirExists ? nil : "threads/ absent (all ENOENT)",
            sink: &sink
        ) {
            runSyncLibraryStatPass(library: mergedLibrary, threadsDirectory: threadsDir).checksum
        })

        // 7b. Stat every entry in threads/ directory (if threads/ is present)
        if let baselineDirStat {
            results.append(try measureStep(
                name: "threads_dir_stat_all_entries",
                runs: runs,
                bytes: baselineDirStat.totalBytes,
                sink: &sink
            ) {
                try runThreadsDirectoryStatAll(threadsDirectory: threadsDir).checksum
            })
        } else {
            results.append(skippedStep(name: "threads_dir_stat_all_entries", note: "threads/ directory not present"))
        }

        printReport(
            options: options,
            baselineStartup: baselineStartup,
            activeCount: activeThreads.count,
            archivedCount: archivedThreads.count,
            previousHotSize: previousHotSize,
            previousColdSize: previousColdSize,
            hotBodyEncodedBytes: hotBodyEncodedBytes,
            hotFileEncodedBytes: hotFileEncodedBytes,
            coldBodyEncodedBytes: coldBodyEncodedBytes,
            coldFileEncodedBytes: coldFileEncodedBytes,
            threadsDirExists: threadsDirExists,
            baselineSyncStat: baselineSyncStat,
            baselineDirStat: baselineDirStat,
            results: results,
            fullStartupStats: fullStartupStats,
            encodeHotFileStats: encodeHotFileStats,
            encodeRoutineSaveStats: encodeRoutineSaveStats,
            sink: sink
        )
    }

    // MARK: - Formatting & Reporting

    private static func padRight(_ text: String, width: Int) -> String {
        let count = text.count
        guard count < width else { return text }
        return text + String(repeating: " ", count: width - count)
    }

    private static func padLeft(_ text: String, width: Int) -> String {
        let count = text.count
        guard count < width else { return text }
        return String(repeating: " ", count: width - count) + text
    }

    private static func formatInt(_ value: Int64) -> String {
        let negative = value < 0
        let digits = Array(String(value.magnitude))
        var out = ""
        out.reserveCapacity(digits.count + digits.count / 3 + 1)
        for (index, ch) in digits.enumerated() {
            let remaining = digits.count - index
            if index > 0 && remaining % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return negative ? "-" + out : out
    }

    private static func formatMB(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000.0
        let mib = Double(bytes) / 1_048_576.0
        return String(format: "%.2f MB / %.2f MiB", mb, mib)
    }

    private static func formatMs(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private static func formatOptionalUInt64(_ value: UInt64?) -> String {
        value.map(String.init) ?? "nil"
    }

    private static func formatOptionalBool(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "nil"
    }

    private static func triggerStatus(median: Double, p95: Double, threshold: Double) -> String {
        if median > threshold {
            return String(format: "TRIGGERED (median %.3f ms > %.0f ms)", median, threshold)
        } else if p95 > threshold {
            return String(format: "BELOW median, p95 EXCEEDS (median %.3f ms, p95 %.3f ms > %.0f ms)", median, p95, threshold)
        } else {
            return String(format: "BELOW (median %.3f ms, p95 %.3f ms <= %.0f ms)", median, p95, threshold)
        }
    }

    private static func printReport(
        options: CLIOptions,
        baselineStartup: StartupPassResult,
        activeCount: Int,
        archivedCount: Int,
        previousHotSize: Int64?,
        previousColdSize: Int64?,
        hotBodyEncodedBytes: Int64,
        hotFileEncodedBytes: Int64,
        coldBodyEncodedBytes: Int64?,
        coldFileEncodedBytes: Int64?,
        threadsDirExists: Bool,
        baselineSyncStat: SyncStatSummary,
        baselineDirStat: DirStatSummary?,
        results: [StepStats],
        fullStartupStats: StepStats,
        encodeHotFileStats: StepStats,
        encodeRoutineSaveStats: StepStats,
        sink: UInt64
    ) {
        let hotBytes = Int64(baselineStartup.hotBytes)
        let coldBytes = baselineStartup.coldBytes.map(Int64.init)
        let totalDecodes = baselineStartup.libraryJsonDecodes
            + baselineStartup.libraryPreviousJsonDecodes
            + baselineStartup.libraryColdJsonDecodes

        print("Tivano Offline Library Codec Benchmark (read-only)")
        print("  library_dir:              \(options.libraryDir.path)")
        print("  warmup_runs:              1")
        print("  measured_runs:            \(options.runs)")
        print("  codec_config:             JSONDecoder.storage (.iso8601) / JSONEncoder.storage (.iso8601, .sortedKeys)")
        print("")

        print("Library Inventory & Byte Sizes")
        print("  projects:                 \(formatInt(Int64(baselineStartup.library.projects.count)))")
        print("  total_threads (merged):   \(formatInt(Int64(baselineStartup.library.threads.count)))  (active: \(formatInt(Int64(activeCount))), archived: \(formatInt(Int64(archivedCount))))")
        print("  hot_file_threads:         \(formatInt(Int64(baselineStartup.hotFileThreadCount)))")
        print("  cold_file_threads:        \(formatInt(Int64(baselineStartup.coldFileThreadCount)))")
        print("  library.json:             \(formatInt(hotBytes)) B (\(formatMB(hotBytes)))  [writeGeneration=\(formatOptionalUInt64(baselineStartup.hotWriteGeneration)), hasColdPartition=\(formatOptionalBool(baselineStartup.hotHasColdPartition))]")
        if let coldBytes {
            print("  library-cold.json:        \(formatInt(coldBytes)) B (\(formatMB(coldBytes)))  [writeGeneration=\(formatOptionalUInt64(baselineStartup.coldWriteGeneration))]")
        } else {
            print("  library-cold.json:        not present")
        }
        if let previousHotSize {
            print("  library-previous.json:    \(formatInt(previousHotSize)) B (present, matches_hot=\(baselineStartup.previousHotMatched))")
        } else {
            print("  library-previous.json:    not present (backup write skipped in read-only mode)")
        }
        if let previousColdSize {
            print("  library-cold-previous:    \(formatInt(previousColdSize)) B (present, matches_cold=\(baselineStartup.previousColdMatched))")
        } else {
            print("  library-cold-previous:    not present (backup write skipped in read-only mode)")
        }
        print("  needsLaunchSync:          \(formatOptionalBool(baselineStartup.needsLaunchSync))  [interruptedMigration=\(baselineStartup.isInterruptedMigration), downgrade=\(baselineStartup.isDowngrade)]")
        print("  encoded HotLibraryBody:   \(formatInt(hotBodyEncodedBytes)) B (\(formatMB(hotBodyEncodedBytes)))")
        print("  encoded HotLibraryFile:   \(formatInt(hotFileEncodedBytes)) B (\(formatMB(hotFileEncodedBytes)))")
        if let coldBodyEncodedBytes, let coldFileEncodedBytes {
            print("  encoded ColdLibraryBody:  \(formatInt(coldBodyEncodedBytes)) B (\(formatMB(coldBodyEncodedBytes)))")
            print("  encoded ColdLibraryFile:  \(formatInt(coldFileEncodedBytes)) B (\(formatMB(coldFileEncodedBytes)))")
        }
        if threadsDirExists, let baselineDirStat {
            print("  threads_dir:              present (entries=\(formatInt(Int64(baselineDirStat.entryCount))), json=\(formatInt(Int64(baselineDirStat.jsonFileCount))), turns_dirs=\(formatInt(Int64(baselineDirStat.turnsDirCount))), entry_bytes=\(formatInt(baselineDirStat.totalBytes)) B)")
            print("  sync_library head stats:  found=\(formatInt(Int64(baselineSyncStat.existingCount)))/\(formatInt(Int64(baselineSyncStat.knownCount))) known threads (missing=\(formatInt(Int64(baselineSyncStat.missingCount))), head_bytes=\(formatInt(baselineSyncStat.totalHeadBytes)) B)")
        } else {
            print("  threads_dir:              NOT PRESENT (sync_library stat pass hit ENOENT for all \(formatInt(Int64(baselineSyncStat.knownCount))) thread IDs)")
        }
        print("")

        let decodeDetail = baselineStartup.libraryJsonDecodes >= 3
            ? "Storage.swift:156 Library; Storage.swift:157 HotMetadataProbe; LibraryPartitionStore.swift:138 GenerationProbe"
            : "Storage.swift:156 Library; Storage.swift:157 HotMetadataProbe"
        print("Startup Decode Counts (current production path)")
        print("  library.json reads:               \(baselineStartup.libraryJsonReads)")
        print("  library.json decodes:             \(baselineStartup.libraryJsonDecodes)  (\(decodeDetail))")
        print("  library-previous.json decodes:    \(baselineStartup.libraryPreviousJsonDecodes)  (Storage.swift:268)")
        print("  library-cold.json decodes:        \(baselineStartup.libraryColdJsonDecodes)  (Storage.swift:293)")
        print("  total JSON decodes on startup:    \(totalDecodes)")
        print("")

        print("Timings (ms; 1 warm-up + \(options.runs) measured runs)")
        let header = "  "
            + padRight("Step", width: 32)
            + " " + padLeft("Warmup", width: 9)
            + " " + padLeft("Min", width: 9)
            + " " + padLeft("Median", width: 9)
            + " " + padLeft("p95", width: 9)
            + " " + padLeft("Max", width: 9)
            + " " + padLeft("Bytes", width: 14)
        print(header)
        print("  " + String(repeating: "-", count: header.count - 2))
        for stat in results {
            if stat.skipped {
                let note = stat.note ?? "skipped"
                print("  " + padRight(stat.name, width: 32) + "  SKIPPED (\(note))")
                continue
            }
            let bytesText = stat.bytes.map(formatInt) ?? "-"
            let suffix = stat.note.map { "  [\($0)]" } ?? ""
            let line = "  "
                + padRight(stat.name, width: 32)
                + " " + padLeft(formatMs(stat.warmupMs), width: 9)
                + " " + padLeft(formatMs(stat.minMs), width: 9)
                + " " + padLeft(formatMs(stat.medianMs), width: 9)
                + " " + padLeft(formatMs(stat.p95Ms), width: 9)
                + " " + padLeft(formatMs(stat.maxMs), width: 9)
                + " " + padLeft(bytesText, width: 14)
                + suffix
            print(line)
        }
        print("")

        let hotSizeMB = Double(hotBytes) / 1_000_000.0
        let hotSizeStatus: String
        if hotBytes > 10_000_000 {
            hotSizeStatus = String(format: "TRIGGERED (%.2f MB > 10.00 MB)", hotSizeMB)
        } else {
            hotSizeStatus = String(format: "BELOW (%.2f MB <= 10.00 MB)", hotSizeMB)
        }

        print("Maintenance-Trigger Comparison (docs/architecture/maintenance-triggers.md)")
        print("  hot library.json > 10 MB:         \(formatInt(hotBytes)) B (\(formatMB(hotBytes))) -> \(hotSizeStatus)")
        print("  startup decode > 300 ms:          \(triggerStatus(median: fullStartupStats.medianMs, p95: fullStartupStats.p95Ms, threshold: 300.0))  [max \(formatMs(fullStartupStats.maxMs)) ms]")
        print("  single-save encode > 250 ms:")
        print("    HotLibraryFile alone:           \(triggerStatus(median: encodeHotFileStats.medianMs, p95: encodeHotFileStats.p95Ms, threshold: 250.0))  [max \(formatMs(encodeHotFileStats.maxMs)) ms]")
        print("    legacy double encode     :      \(triggerStatus(median: encodeRoutineSaveStats.medianMs, p95: encodeRoutineSaveStats.p95Ms, threshold: 250.0))  [max \(formatMs(encodeRoutineSaveStats.maxMs)) ms]")
        print("")
        print("checksum: 0x\(String(sink, radix: 16))")
    }
}
