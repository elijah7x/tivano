import Foundation
import SQLite3
import Synchronization

struct ThreadSearchResult: Sendable, Equatable {
    var orderedIDs: [UUID]
    var snippets: [UUID: String]
    var totalCount: Int

    nonisolated static let empty = ThreadSearchResult(orderedIDs: [], snippets: [:], totalCount: 0)

    nonisolated init(orderedIDs: [UUID] = [], snippets: [UUID: String] = [:], totalCount: Int = 0) {
        self.orderedIDs = orderedIDs
        self.snippets = snippets
        self.totalCount = totalCount
    }
}

final class ThreadSearchIndex: Sendable {
    nonisolated static let shared = ThreadSearchIndex()
    nonisolated static let didUpdateNotification = Notification.Name("TivanoThreadSearchIndexDidUpdate")

    private nonisolated static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private nonisolated static let schemaVersion = "1"
    private nonisolated static let backfillBatchSize = 25
    private nonisolated static let backfillBatchPauseMilliseconds = 15
    private nonisolated static let debounceMilliseconds = 400
    private nonisolated static let snippetCacheLimit = 96

    private nonisolated static let userItemLimitBytes = 64 * 1024
    private nonisolated static let userColumnLimitBytes = 256 * 1024
    private nonisolated static let assistantItemLimitBytes = 64 * 1024
    private nonisolated static let assistantCodeFenceThresholdBytes = 4096
    private nonisolated static let assistantCodeFenceKeepBytes = 512
    private nonisolated static let planItemLimitBytes = 32 * 1024
    private nonisolated static let hydraUserItemLimitBytes = 8 * 1024
    private nonisolated static let assistantColumnLimitBytes = 256 * 1024
    private nonisolated static let toolDetailLimitBytes = 512
    private nonisolated static let toolColumnLimitBytes = 128 * 1024

    private struct SnippetCacheKey: Hashable, Sendable {
        var threadID: UUID
        var normalizedQuery: String
    }

    private struct CachedSnippet: Sendable {
        var text: String?
    }

    private struct SharedState: Sendable {
        var docIDToUUID: [Int64: UUID] = [:]
        var docMapLoaded = false
        var metadataByID: [UUID: ThreadSearchMetadata] = [:]
        var updatedAtByID: [UUID: Date] = [:]
        var knownLibraryIDs = Set<UUID>()
        var hasKnownLibrary = false
        var snippetCache: [SnippetCacheKey: CachedSnippet] = [:]
        var snippetOrder: [SnippetCacheKey] = []
        var databaseEpoch: UInt64 = 0

        mutating func cachedSnippet(for key: SnippetCacheKey) -> CachedSnippet? {
            guard let entry = snippetCache[key] else { return nil }
            if let index = snippetOrder.firstIndex(of: key) {
                snippetOrder.remove(at: index)
                snippetOrder.append(key)
            }
            return entry
        }

        mutating func storeSnippet(_ snippet: String?, for key: SnippetCacheKey) {
            if let index = snippetOrder.firstIndex(of: key) {
                snippetOrder.remove(at: index)
            }
            snippetCache[key] = CachedSnippet(text: snippet)
            snippetOrder.append(key)
            while snippetOrder.count > ThreadSearchIndex.snippetCacheLimit {
                let evicted = snippetOrder.removeFirst()
                snippetCache.removeValue(forKey: evicted)
            }
        }

        mutating func invalidateSnippets(for threadIDs: some Sequence<UUID>) {
            let targets = Set(threadIDs)
            guard !targets.isEmpty else { return }
            snippetOrder.removeAll { key in
                if targets.contains(key.threadID) {
                    snippetCache.removeValue(forKey: key)
                    return true
                }
                return false
            }
        }

        mutating func clearAllSnippets() {
            snippetCache.removeAll(keepingCapacity: true)
            snippetOrder.removeAll(keepingCapacity: true)
        }
    }

    private struct PendingWork: Sendable {
        var backfillGeneration: UInt64 = 0
        var pendingBackfill = false
        var backfillRemaining: [UUID] = []
        var debounceGeneration: UInt64 = 0
        var pendingLibrarySync = Set<UUID>()
        var pendingDirtyThreads = Set<UUID>()
        var pendingRemovals = Set<UUID>()
        // Don't drain failures again until the next save.
        var retryThreads = Set<UUID>()
        var retryRemovals = Set<UUID>()

        mutating func resumeRetries() {
            pendingDirtyThreads.formUnion(retryThreads)
            pendingRemovals.formUnion(retryRemovals)
            retryThreads.removeAll()
            retryRemovals.removeAll()
        }
    }

    private struct ConnectionBox: @unchecked Sendable {
        var db: OpaquePointer?
        var epoch: UInt64 = 0
    }

    private struct ObserverBox: @unchecked Sendable {
        var token: (any NSObjectProtocol)?
    }

    private final class CancellationFlag: Sendable {
        let isCancelled = Atomic<Bool>(false)
    }

    private struct ExistingDocRow: Sendable {
        var docID: Int64
        var headMtime: Double
        var headSize: Int64
        var metaHash: Int64
    }

    private struct ExtractedDocument: Sendable {
        var headMtime: Double
        var headSize: Int64
        var turnCount: Int64
        var lastTurnID: String
        var lastTurnRev: Int64
        var metaHash: Int64
        var metaTokens: String
        var userTokens: String
        var assistantTokens: String
        var toolTokens: String
    }

    private enum SQLiteError: Error {
        case corrupt(Int32)
        case failed(Int32)
    }

    private let rootDirectory: URL
    private let databaseURL: URL
    private let threadsDirectory: URL
    private let writeQueue = DispatchQueue(label: "tivano.search.write", qos: .background)
    private let readQueue = DispatchQueue(label: "tivano.search.read", qos: .userInitiated)
    private let sharedState = Mutex(SharedState())
    private let pendingWork = Mutex(PendingWork())
    private let writeConnection = Mutex(ConnectionBox())
    private let readConnection = Mutex(ConnectionBox())
    private let memoryPressureObserver = Mutex(ObserverBox())
    private let nextSearchID = Atomic<UInt64>(0)
    private let activeReadSearchID = Atomic<UInt64>(0)
    private let revisionCounter = Atomic<UInt64>(0)
    private let notificationPending = Atomic<Bool>(false)

    nonisolated var revision: UInt64 {
        revisionCounter.load(ordering: .acquiring)
    }

    nonisolated init(rootDirectory: URL = StoragePaths.root) {
        self.rootDirectory = rootDirectory
        self.databaseURL = rootDirectory.appendingPathComponent("search-index.sqlite")
        self.threadsDirectory = rootDirectory.appendingPathComponent("threads", isDirectory: true)
        let observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("TivanoMemoryPressure"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.releasePageCache()
        }
        memoryPressureObserver.withLock { $0.token = observer }
    }

    deinit {
        if let observer = memoryPressureObserver.withLock({ box -> (any NSObjectProtocol)? in
            let current = box.token
            box.token = nil
            return current
        }) {
            NotificationCenter.default.removeObserver(observer)
        }
        if let db = readConnection.withLock({ box -> OpaquePointer? in
            let current = box.db
            box.db = nil
            return current
        }) {
            sqlite3_close_v2(db)
        }
        if let db = writeConnection.withLock({ box -> OpaquePointer? in
            let current = box.db
            box.db = nil
            return current
        }) {
            sqlite3_close_v2(db)
        }
    }

    // MARK: - Public API

    nonisolated func scheduleBackfill(from library: Library, delay: Duration = .seconds(3), allowDuringCapture: Bool = false) {
        writeQueue.async { [self] in updateMetadata(from: library) }
        guard !CaptureRun.isEnabled || allowDuringCapture else { return }

        let generation = pendingWork.withLock { work -> UInt64 in
            work.backfillGeneration &+= 1
            work.pendingBackfill = true
            work.backfillRemaining.removeAll(keepingCapacity: true)
            return work.backfillGeneration
        }

        let delaySeconds = Self.seconds(from: delay)
        if delaySeconds <= 0 {
            writeQueue.async { [self] in
                runScheduledBackfillOnWriteQueue(generation: generation, paced: true)
            }
        } else {
            writeQueue.asyncAfter(deadline: .now() + delaySeconds) { [self] in
                runScheduledBackfillOnWriteQueue(generation: generation, paced: true)
            }
        }
    }

    nonisolated func syncLibrary(_ library: Library, changedIDs: Set<UUID>? = nil, allowDuringCapture: Bool = false) {
        writeQueue.async { [self] in
            let previous: Set<UUID> = changedIDs == nil ? sharedState.withLock { $0.knownLibraryIDs } : []
            updateMetadata(from: library)
            guard !CaptureRun.isEnabled || allowDuringCapture else { return }
            let candidates = changedIDs ?? sharedState.withLock { previous.union($0.knownLibraryIDs) }
            let generation = pendingWork.withLock { work -> UInt64 in
                work.resumeRetries()
                work.pendingLibrarySync.formUnion(candidates)
                work.debounceGeneration &+= 1
                return work.debounceGeneration
            }
            writeQueue.asyncAfter(deadline: .now() + .milliseconds(Self.debounceMilliseconds)) { [self] in
                runDebouncedWorkOnWriteQueue(generation: generation)
            }
        }
    }

    nonisolated func noteThreadSaved(_ threadID: UUID, allowDuringCapture: Bool = false) {
        guard !CaptureRun.isEnabled || allowDuringCapture else { return }

        sharedState.withLock { state in
            state.invalidateSnippets(for: [threadID])
        }

        let generation = pendingWork.withLock { work -> UInt64 in
            work.resumeRetries()
            work.pendingRemovals.remove(threadID)
            work.pendingDirtyThreads.insert(threadID)
            work.debounceGeneration &+= 1
            return work.debounceGeneration
        }

        writeQueue.asyncAfter(deadline: .now() + .milliseconds(Self.debounceMilliseconds)) { [self] in
            runDebouncedWorkOnWriteQueue(generation: generation)
        }
    }

    nonisolated func retryPendingLibraryWork() {
        guard !CaptureRun.isEnabled else { return }
        writeQueue.async { [self] in
            let generation = pendingWork.withLock { work -> UInt64? in
                guard !work.retryThreads.isEmpty || !work.retryRemovals.isEmpty else { return nil }
                work.resumeRetries()
                work.debounceGeneration &+= 1
                return work.debounceGeneration
            }
            if let generation { runDebouncedWorkOnWriteQueue(generation: generation) }
        }
    }

    nonisolated func remove(threadIDs: [UUID]) {
        guard !threadIDs.isEmpty else { return }
        let removedSet = Set(threadIDs)

        sharedState.withLock { state in
            for id in removedSet {
                state.metadataByID.removeValue(forKey: id)
                state.updatedAtByID.removeValue(forKey: id)
                state.knownLibraryIDs.remove(id)
            }
            state.invalidateSnippets(for: removedSet)
        }

        pendingWork.withLock { work in
            for id in removedSet {
                work.retryThreads.remove(id)
                work.pendingDirtyThreads.remove(id)
                work.pendingRemovals.insert(id)
            }
            if !work.backfillRemaining.isEmpty {
                work.backfillRemaining.removeAll { removedSet.contains($0) }
            }
        }

        writeQueue.async { [self] in
            // A metadata refresh queued before remove may have finished after the
            // synchronous invalidation above. Respect queue order as well.
            sharedState.withLock { state in
                for id in removedSet {
                    state.metadataByID.removeValue(forKey: id)
                    state.updatedAtByID.removeValue(forKey: id)
                    state.knownLibraryIDs.remove(id)
                }
            }
            let ids = pendingWork.withLock { work -> [UUID] in
                let drained = Array(work.pendingRemovals)
                work.pendingRemovals.removeAll(keepingCapacity: true)
                return drained
            }
            guard !ids.isEmpty else { return }
            removeThreadsOnWriteQueue(ids)
        }
    }

    @concurrent
    func flushForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async { [self] in
                flushAllPendingOnWriteQueue()
                continuation.resume()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            readQueue.async {
                continuation.resume()
            }
        }
    }

    @concurrent
    func search(query: String, scopeIDs: Set<UUID>?, limit: Int = 50, snippetLimit: Int = 10) async -> ThreadSearchResult {
        guard let ftsQuery = SearchTokenizer.ftsQuery(for: query) else { return .empty }
        if let scopeIDs, scopeIDs.isEmpty { return .empty }
        guard !Task.isCancelled else { return .empty }

        var rawID = nextSearchID.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        if rawID == 0 {
            rawID = nextSearchID.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        }
        let searchID = rawID

        let cancelFlag = CancellationFlag()
        let effectiveLimit = max(0, limit)
        let matched: (orderedIDs: [UUID], totalCount: Int)? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                readQueue.async { [self] in
                    guard !cancelFlag.isCancelled.load(ordering: .acquiring) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    activeReadSearchID.store(searchID, ordering: .releasing)
                    defer { activeReadSearchID.store(0, ordering: .releasing) }
                    let result = executeSearchOnReadQueue(
                        ftsQuery: ftsQuery,
                        scopeIDs: scopeIDs,
                        limit: effectiveLimit,
                        cancelFlag: cancelFlag
                    )
                    continuation.resume(returning: result)
                }
            }
        } onCancel: { [self] in
            cancelFlag.isCancelled.store(true, ordering: .releasing)
            if activeReadSearchID.load(ordering: .acquiring) == searchID {
                interruptReadConnection()
            }
        }

        guard let matched,
              !Task.isCancelled,
              !cancelFlag.isCancelled.load(ordering: .acquiring) else {
            return .empty
        }

        var snippets: [UUID: String] = [:]
        let maxSnippets = max(0, snippetLimit)
        if maxSnippets > 0 {
            for threadID in matched.orderedIDs.prefix(maxSnippets) {
                guard !Task.isCancelled,
                      !cancelFlag.isCancelled.load(ordering: .acquiring) else {
                    return .empty
                }
                if let text = extractSnippet(for: threadID, matching: query, checkCancellation: {
                    Task.isCancelled || cancelFlag.isCancelled.load(ordering: .acquiring)
                }) {
                    snippets[threadID] = text
                }
            }
        }

        return ThreadSearchResult(
            orderedIDs: matched.orderedIDs,
            snippets: snippets,
            totalCount: matched.totalCount
        )
    }

    @concurrent
    func snippet(for threadID: UUID, matching query: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        return extractSnippet(for: threadID, matching: query, checkCancellation: { Task.isCancelled })
    }

    // MARK: - Metadata & Helpers

    private nonisolated func updateMetadata(from library: Library) {
        // Last project wins for a duplicated ID, matching AppModel.sync.
        let projectNames = Dictionary(library.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { _, last in last })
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

        sharedState.withLock { state in
            state.metadataByID = metadataByID
            state.updatedAtByID = updatedAtByID
            state.knownLibraryIDs = knownIDs
            state.hasKnownLibrary = true
        }
    }

    private nonisolated static func seconds(from duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private nonisolated static func metaHash(for metadata: ThreadSearchMetadata?) -> Int64 {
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

    // MARK: - Write Queue Orchestration

    private nonisolated func runScheduledBackfillOnWriteQueue(generation: UInt64, paced: Bool) {
        let shouldRun = pendingWork.withLock { work -> Bool in
            guard work.backfillGeneration == generation, work.pendingBackfill else { return false }
            work.pendingBackfill = false
            return true
        }
        guard shouldRun else { return }
        prepareBackfillOnWriteQueue(generation: generation, paced: paced)
    }

    private nonisolated func prepareBackfillOnWriteQueue(generation: UInt64, paced: Bool) {
        let all = sharedState.withLock { $0.knownLibraryIDs }
        guard let db = ensureWriteConnectionOnWriteQueue() else {
            deferIndexWork(all)
            return
        }
        let existing: [UUID: ExistingDocRow]
        do {
            existing = try loadExistingRowsOnWriteQueue(db: db)
        } catch {
            deferIndexWork(all, error: error)
            return
        }

        let snapshot = sharedState.withLock { state in
            (
                metadataByID: state.metadataByID,
                updatedAtByID: state.updatedAtByID,
                knownLibraryIDs: state.knownLibraryIDs,
                hasKnownLibrary: state.hasKnownLibrary
            )
        }

        var staleToDelete: [UUID] = []
        if snapshot.hasKnownLibrary {
            for threadID in existing.keys where !snapshot.knownLibraryIDs.contains(threadID) {
                let headURL = threadsDirectory.appendingPathComponent("\(threadID.uuidString).json")
                if !FileManager.default.fileExists(atPath: headURL.path) {
                    staleToDelete.append(threadID)
                }
            }
        }
        if !staleToDelete.isEmpty {
            removeThreadsOnWriteQueue(staleToDelete)
        }

        var candidateIDs = snapshot.knownLibraryIDs
        for id in existing.keys where !staleToDelete.contains(id) {
            candidateIDs.insert(id)
        }

        var toUpdate: [UUID] = []
        for threadID in candidateIDs {
            let stat = headFileStat(for: threadID)
            let targetMetaHash = Self.metaHash(for: snapshot.metadataByID[threadID])
            if let current = existing[threadID],
               current.headMtime == stat.mtime,
               current.headSize == stat.size,
               current.metaHash == targetMetaHash {
                continue
            }
            if !stat.exists && snapshot.metadataByID[threadID] == nil {
                continue
            }
            toUpdate.append(threadID)
        }

        toUpdate.sort { lhs, rhs in
            let lhsDate = snapshot.updatedAtByID[lhs] ?? .distantPast
            let rhsDate = snapshot.updatedAtByID[rhs] ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.uuidString < rhs.uuidString
        }

        pendingWork.withLock { work in
            if !paced || work.backfillGeneration == generation {
                work.backfillRemaining = toUpdate
            }
        }

        processBackfillBatchesOnWriteQueue(generation: generation, paced: paced)
    }

    private nonisolated func processBackfillBatchesOnWriteQueue(generation: UInt64, paced: Bool) {
        while true {
            let batch = pendingWork.withLock { work -> [UUID]? in
                if paced && work.backfillGeneration != generation { return nil }
                guard !work.backfillRemaining.isEmpty else { return [] }
                let count = min(Self.backfillBatchSize, work.backfillRemaining.count)
                let slice = Array(work.backfillRemaining.prefix(count))
                work.backfillRemaining.removeFirst(count)
                return slice
            }

            guard let batch else { return }
            if batch.isEmpty {
                releaseWritePageCacheOnWriteQueue()
                readQueue.async { [weak self] in
                    self?.releaseReadPageCacheOnReadQueue()
                }
                return
            }

            autoreleasepool {
                indexBatchOnWriteQueue(batch, forceReindex: false)
            }

            let status = pendingWork.withLock { work -> (superseded: Bool, hasMore: Bool) in
                if paced && work.backfillGeneration != generation { return (true, false) }
                return (false, !work.backfillRemaining.isEmpty)
            }
            guard !status.superseded else { return }
            guard status.hasMore else {
                releaseWritePageCacheOnWriteQueue()
                readQueue.async { [weak self] in
                    self?.releaseReadPageCacheOnReadQueue()
                }
                return
            }

            if paced {
                writeQueue.asyncAfter(deadline: .now() + .milliseconds(Self.backfillBatchPauseMilliseconds)) { [self] in
                    processBackfillBatchesOnWriteQueue(generation: generation, paced: true)
                }
                return
            }
        }
    }

    private nonisolated func runDebouncedWorkOnWriteQueue(generation: UInt64) {
        let drained = pendingWork.withLock { work -> (removals: [UUID], dirty: [UUID], syncLibrary: Set<UUID>)? in
            guard work.debounceGeneration == generation else { return nil }
            let removals = Array(work.pendingRemovals)
            work.pendingRemovals.removeAll(keepingCapacity: true)
            let dirty = Array(work.pendingDirtyThreads)
            work.pendingDirtyThreads.removeAll(keepingCapacity: true)
            let syncLibrary = work.pendingLibrarySync
            work.pendingLibrarySync.removeAll()
            return (removals, dirty, syncLibrary)
        }
        guard let drained else { return }
        applyIncrementalWorkOnWriteQueue(removals: drained.removals, dirty: drained.dirty, syncLibrary: drained.syncLibrary)
    }

    private nonisolated func flushAllPendingOnWriteQueue() {
        while true {
            let drained = pendingWork.withLock { work -> (
                generation: UInt64,
                runBackfill: Bool,
                hasBackfillRemaining: Bool,
                removals: [UUID],
                dirty: [UUID],
                syncLibrary: Set<UUID>
            ) in
                work.backfillGeneration &+= 1
                work.debounceGeneration &+= 1
                let runBackfill = work.pendingBackfill
                work.pendingBackfill = false
                let hasRemaining = !work.backfillRemaining.isEmpty
                let removals = Array(work.pendingRemovals)
                work.pendingRemovals.removeAll(keepingCapacity: true)
                let dirty = Array(work.pendingDirtyThreads)
                work.pendingDirtyThreads.removeAll(keepingCapacity: true)
                let syncLibrary = work.pendingLibrarySync
                work.pendingLibrarySync.removeAll()
                return (work.backfillGeneration, runBackfill, hasRemaining, removals, dirty, syncLibrary)
            }

            let hadWork = drained.runBackfill
                || drained.hasBackfillRemaining
                || !drained.removals.isEmpty
                || !drained.dirty.isEmpty
                || !drained.syncLibrary.isEmpty
            guard hadWork else { return }

            if !drained.removals.isEmpty {
                removeThreadsOnWriteQueue(drained.removals)
            }
            if drained.runBackfill {
                prepareBackfillOnWriteQueue(generation: drained.generation, paced: false)
            } else if drained.hasBackfillRemaining {
                processBackfillBatchesOnWriteQueue(generation: drained.generation, paced: false)
            }
            if !drained.dirty.isEmpty || !drained.syncLibrary.isEmpty {
                applyIncrementalWorkOnWriteQueue(removals: [], dirty: drained.dirty, syncLibrary: drained.syncLibrary)
            }
        }
    }

    private nonisolated func applyIncrementalWorkOnWriteQueue(removals: [UUID], dirty: [UUID], syncLibrary: Set<UUID>) {
        if !removals.isEmpty {
            removeThreadsOnWriteQueue(removals)
        }

        if !dirty.isEmpty {
            var index = 0
            while index < dirty.count {
                let end = min(index + Self.backfillBatchSize, dirty.count)
                let batch = Array(dirty[index..<end])
                autoreleasepool {
                    indexBatchOnWriteQueue(batch, forceReindex: true)
                }
                index = end
            }
        }

        if !syncLibrary.isEmpty {
            guard ensureWriteConnectionOnWriteQueue() != nil else {
                deferIndexWork(syncLibrary)
                return
            }
            let snapshot = sharedState.withLock { state in
                (updatedAtByID: state.updatedAtByID, knownLibraryIDs: state.knownLibraryIDs,
                 indexed: state.docIDToUUID)
            }
            // An orphan can disappear later than the library edit that removed
            // it. Keep checking just those rows until their head file goes away.
            let stale = snapshot.indexed.values.filter { id in
                !snapshot.knownLibraryIDs.contains(id) &&
                    !FileManager.default.fileExists(atPath: threadsDirectory.appendingPathComponent("\(id.uuidString).json").path)
            }
            if !stale.isEmpty { removeThreadsOnWriteQueue(stale) }

            // indexBatch checks the head stat and metadata hash once per candidate.
            var changed = Array(syncLibrary.intersection(snapshot.knownLibraryIDs).subtracting(dirty))
            changed.sort { lhs, rhs in
                let lhsDate = snapshot.updatedAtByID[lhs] ?? .distantPast
                let rhsDate = snapshot.updatedAtByID[rhs] ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.uuidString < rhs.uuidString
            }

            var index = 0
            while index < changed.count {
                let end = min(index + Self.backfillBatchSize, changed.count)
                let batch = Array(changed[index..<end])
                autoreleasepool {
                    indexBatchOnWriteQueue(batch, forceReindex: false)
                }
                index = end
            }
        }
    }


    private nonisolated func deferIndexWork(_ ids: Set<UUID>, removals: Bool = false, error: Error? = nil) {
        pendingWork.withLock { work in
            if removals {
                work.retryRemovals.formUnion(ids.subtracting(work.pendingDirtyThreads))
            } else {
                work.retryThreads.formUnion(ids.subtracting(work.pendingRemovals))
            }
        }
        if let failure = error as? SQLiteError, case .corrupt = failure {
            handleWriteCorruptionOnWriteQueue()
        }
    }

    private nonisolated func indexBatchOnWriteQueue(_ threadIDs: [UUID], forceReindex: Bool) {
        guard !threadIDs.isEmpty else { return }
        guard let db = ensureWriteConnectionOnWriteQueue() else {
            deferIndexWork(Set(threadIDs))
            return
        }
        let existing: [UUID: ExistingDocRow]
        do {
            existing = try loadExistingRowsOnWriteQueue(db: db, matching: threadIDs)
        } catch {
            deferIndexWork(Set(threadIDs), error: error)
            return
        }

        let metadataSnapshot = sharedState.withLock { $0.metadataByID }
        var updates: [(threadID: UUID, existingDocID: Int64?, extracted: ExtractedDocument)] = []
        var deletions: [(threadID: UUID, docID: Int64)] = []

        for threadID in threadIDs {
            let metadata = metadataSnapshot[threadID]
            let stat = headFileStat(for: threadID)
            let metaHash = Self.metaHash(for: metadata)

            if !forceReindex,
               let current = existing[threadID],
               current.headMtime == stat.mtime,
               current.headSize == stat.size,
               current.metaHash == metaHash {
                continue
            }

            if !stat.exists && metadata == nil {
                if let current = existing[threadID] {
                    deletions.append((threadID, current.docID))
                }
                continue
            }

            let extracted = extractDocument(
                threadID: threadID,
                metadata: metadata,
                metaHash: metaHash,
                headStat: stat
            )
            updates.append((threadID, existing[threadID]?.docID, extracted))
        }

        guard !updates.isEmpty || !deletions.isEmpty else { return }

        var insertedDocIDs: [(Int64, UUID)] = []
        var removedDocIDs: [Int64] = []
        var invalidatedThreadIDs: [UUID] = []

        do {
            try executeSQL(db, "BEGIN IMMEDIATE;")
            var committed = false
            defer {
                if !committed {
                    _ = try? executeSQL(db, "ROLLBACK;")
                }
            }

            if !deletions.isEmpty {
                let deleteFTS = try prepare(db, "DELETE FROM thread_fts WHERE rowid = ?1;")
                defer { sqlite3_finalize(deleteFTS) }
                let deleteDoc = try prepare(db, "DELETE FROM thread_docs WHERE doc_id = ?1;")
                defer { sqlite3_finalize(deleteDoc) }

                for entry in deletions {
                    sqlite3_reset(deleteFTS)
                    sqlite3_clear_bindings(deleteFTS)
                    sqlite3_bind_int64(deleteFTS, 1, entry.docID)
                    try stepDone(db, deleteFTS)

                    sqlite3_reset(deleteDoc)
                    sqlite3_clear_bindings(deleteDoc)
                    sqlite3_bind_int64(deleteDoc, 1, entry.docID)
                    try stepDone(db, deleteDoc)

                    removedDocIDs.append(entry.docID)
                    invalidatedThreadIDs.append(entry.threadID)
                }
            }

            if !updates.isEmpty {
                let insertDoc = try prepare(
                    db,
                    "INSERT INTO thread_docs(thread_id, head_mtime, head_size, turn_count, last_turn_id, last_turn_rev, meta_hash) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7);"
                )
                defer { sqlite3_finalize(insertDoc) }

                let updateDoc = try prepare(
                    db,
                    "UPDATE thread_docs SET head_mtime = ?1, head_size = ?2, turn_count = ?3, last_turn_id = ?4, last_turn_rev = ?5, meta_hash = ?6 WHERE doc_id = ?7;"
                )
                defer { sqlite3_finalize(updateDoc) }

                let deleteFTS = try prepare(db, "DELETE FROM thread_fts WHERE rowid = ?1;")
                defer { sqlite3_finalize(deleteFTS) }

                let insertFTS = try prepare(
                    db,
                    "INSERT INTO thread_fts(rowid, meta, user_text, assistant_text, tool_meta) VALUES(?1, ?2, ?3, ?4, ?5);"
                )
                defer { sqlite3_finalize(insertFTS) }

                for entry in updates {
                    let docID: Int64
                    if let existingDocID = entry.existingDocID {
                        sqlite3_reset(updateDoc)
                        sqlite3_clear_bindings(updateDoc)
                        sqlite3_bind_double(updateDoc, 1, entry.extracted.headMtime)
                        sqlite3_bind_int64(updateDoc, 2, entry.extracted.headSize)
                        sqlite3_bind_int64(updateDoc, 3, entry.extracted.turnCount)
                        _ = Self.bindText(updateDoc, index: 4, value: entry.extracted.lastTurnID)
                        sqlite3_bind_int64(updateDoc, 5, entry.extracted.lastTurnRev)
                        sqlite3_bind_int64(updateDoc, 6, entry.extracted.metaHash)
                        sqlite3_bind_int64(updateDoc, 7, existingDocID)
                        try stepDone(db, updateDoc)

                        sqlite3_reset(deleteFTS)
                        sqlite3_clear_bindings(deleteFTS)
                        sqlite3_bind_int64(deleteFTS, 1, existingDocID)
                        try stepDone(db, deleteFTS)

                        docID = existingDocID
                    } else {
                        sqlite3_reset(insertDoc)
                        sqlite3_clear_bindings(insertDoc)
                        _ = Self.bindText(insertDoc, index: 1, value: entry.threadID.uuidString)
                        sqlite3_bind_double(insertDoc, 2, entry.extracted.headMtime)
                        sqlite3_bind_int64(insertDoc, 3, entry.extracted.headSize)
                        sqlite3_bind_int64(insertDoc, 4, entry.extracted.turnCount)
                        _ = Self.bindText(insertDoc, index: 5, value: entry.extracted.lastTurnID)
                        sqlite3_bind_int64(insertDoc, 6, entry.extracted.lastTurnRev)
                        sqlite3_bind_int64(insertDoc, 7, entry.extracted.metaHash)
                        try stepDone(db, insertDoc)

                        docID = sqlite3_last_insert_rowid(db)
                    }

                    sqlite3_reset(insertFTS)
                    sqlite3_clear_bindings(insertFTS)
                    sqlite3_bind_int64(insertFTS, 1, docID)
                    _ = Self.bindText(insertFTS, index: 2, value: entry.extracted.metaTokens)
                    _ = Self.bindText(insertFTS, index: 3, value: entry.extracted.userTokens)
                    _ = Self.bindText(insertFTS, index: 4, value: entry.extracted.assistantTokens)
                    _ = Self.bindText(insertFTS, index: 5, value: entry.extracted.toolTokens)
                    try stepDone(db, insertFTS)

                    insertedDocIDs.append((docID, entry.threadID))
                    invalidatedThreadIDs.append(entry.threadID)
                }
            }

            try executeSQL(db, "COMMIT;")
            committed = true

            sharedState.withLock { state in
                for docID in removedDocIDs {
                    state.docIDToUUID.removeValue(forKey: docID)
                }
                for (docID, threadID) in insertedDocIDs {
                    state.docIDToUUID[docID] = threadID
                }
                state.invalidateSnippets(for: invalidatedThreadIDs)
            }
            bumpRevisionAndNotify()
        } catch {
            deferIndexWork(Set(threadIDs), error: error)
        }
    }

    private nonisolated func removeThreadsOnWriteQueue(_ threadIDs: [UUID]) {
        guard !threadIDs.isEmpty else { return }
        guard let db = ensureWriteConnectionOnWriteQueue() else {
            deferIndexWork(Set(threadIDs), removals: true)
            return
        }
        var removedDocIDs: [Int64] = []
        do {
            try executeSQL(db, "BEGIN IMMEDIATE;")
            var committed = false
            defer {
                if !committed {
                    _ = try? executeSQL(db, "ROLLBACK;")
                }
            }

            let lookup = try prepare(db, "SELECT doc_id FROM thread_docs WHERE thread_id = ?1;")
            defer { sqlite3_finalize(lookup) }
            let deleteFTS = try prepare(db, "DELETE FROM thread_fts WHERE rowid = ?1;")
            defer { sqlite3_finalize(deleteFTS) }
            let deleteDoc = try prepare(db, "DELETE FROM thread_docs WHERE doc_id = ?1;")
            defer { sqlite3_finalize(deleteDoc) }

            for threadID in threadIDs {
                sqlite3_reset(lookup)
                sqlite3_clear_bindings(lookup)
                _ = Self.bindText(lookup, index: 1, value: threadID.uuidString)
                let rc = sqlite3_step(lookup)
                if rc == SQLITE_ROW {
                    let docID = sqlite3_column_int64(lookup, 0)
                    sqlite3_reset(deleteFTS)
                    sqlite3_clear_bindings(deleteFTS)
                    sqlite3_bind_int64(deleteFTS, 1, docID)
                    try stepDone(db, deleteFTS)

                    sqlite3_reset(deleteDoc)
                    sqlite3_clear_bindings(deleteDoc)
                    sqlite3_bind_int64(deleteDoc, 1, docID)
                    try stepDone(db, deleteDoc)

                    removedDocIDs.append(docID)
                } else if rc != SQLITE_DONE {
                    throw classifyError(rc)
                }
            }

            try executeSQL(db, "COMMIT;")
            committed = true

            sharedState.withLock { state in
                for docID in removedDocIDs {
                    state.docIDToUUID.removeValue(forKey: docID)
                }
                state.invalidateSnippets(for: threadIDs)
            }
            if !removedDocIDs.isEmpty {
                bumpRevisionAndNotify()
            }
        } catch {
            deferIndexWork(Set(threadIDs), removals: true, error: error)
        }
    }

    // MARK: - Content Extraction & Noise Reduction

    private nonisolated func headFileStat(for threadID: UUID) -> (exists: Bool, mtime: Double, size: Int64) {
        let url = threadsDirectory.appendingPathComponent("\(threadID.uuidString).json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (false, 0, 0)
        }
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return (true, mtime, size)
    }

    private nonisolated func extractDocument(
        threadID: UUID,
        metadata: ThreadSearchMetadata?,
        metaHash: Int64,
        headStat: (exists: Bool, mtime: Double, size: Int64)
    ) -> ExtractedDocument {
        var metaParts: [String] = []
        if let metadata {
            if !metadata.title.isEmpty { metaParts.append(metadata.title) }
            if let projectName = metadata.projectName, !projectName.isEmpty { metaParts.append(projectName) }
            if let branch = metadata.branch, !branch.isEmpty { metaParts.append(branch) }
            if let hydraPersona = metadata.hydraPersona, !hydraPersona.isEmpty { metaParts.append(hydraPersona) }
            if let hydraTask = metadata.hydraTask, !hydraTask.isEmpty { metaParts.append(hydraTask) }
        }
        let metaTokens = metaParts.isEmpty ? "" : SearchTokenizer.indexTokens(for: metaParts.joined(separator: "\n"))

        var userColumn = BoundedColumnBuffer(limitBytes: Self.userColumnLimitBytes)
        var assistantColumn = BoundedColumnBuffer(limitBytes: Self.assistantColumnLimitBytes)
        var toolColumn = BoundedColumnBuffer(limitBytes: Self.toolColumnLimitBytes)

        var turnCount: Int64 = 0
        var lastTurnID = ""
        var lastTurnRev: Int64 = 0

        if headStat.exists, let head = Storage.readSearchableHead(at: threadsDirectory, id: threadID) {
            let references = head.turnIndex ?? []
            turnCount = Int64(references.count + head.turns.count)
            if let lastTurn = head.turns.last {
                lastTurnID = lastTurn.id.uuidString
                lastTurnRev = 0
            } else if let lastRef = references.last {
                lastTurnID = lastRef.id.uuidString
                lastTurnRev = Int64(clamping: lastRef.revision)
            }

            let headItems = Self.orderedItems(head.items, positions: head.itemPositions)
            Self.collectItems(
                headItems.reversed(),
                user: &userColumn,
                assistant: &assistantColumn,
                tool: &toolColumn
            )

            for reference in references.reversed() {
                if userColumn.isFull && assistantColumn.isFull && toolColumn.isFull { break }
                guard let turnItems = Storage.readSearchableTurnItems(at: threadsDirectory, id: threadID, reference: reference) else {
                    continue
                }
                Self.collectItems(
                    turnItems.reversed(),
                    user: &userColumn,
                    assistant: &assistantColumn,
                    tool: &toolColumn
                )
            }
        }

        let userTokens = userColumn.text.isEmpty
            ? ""
            : SearchTokenizer.indexTokens(for: userColumn.text, maxUTF8Bytes: Self.userColumnLimitBytes)
        let assistantTokens = assistantColumn.text.isEmpty
            ? ""
            : SearchTokenizer.indexTokens(for: assistantColumn.text, maxUTF8Bytes: Self.assistantColumnLimitBytes)
        let toolTokens = toolColumn.text.isEmpty
            ? ""
            : SearchTokenizer.indexTokens(for: toolColumn.text, maxUTF8Bytes: Self.toolColumnLimitBytes)

        return ExtractedDocument(
            headMtime: headStat.mtime,
            headSize: headStat.size,
            turnCount: turnCount,
            lastTurnID: lastTurnID,
            lastTurnRev: lastTurnRev,
            metaHash: metaHash,
            metaTokens: metaTokens,
            userTokens: userTokens,
            assistantTokens: assistantTokens,
            toolTokens: toolTokens
        )
    }

    private struct BoundedColumnBuffer {
        let limitBytes: Int
        private(set) var text = ""
        private var bytes = 0

        var isFull: Bool { bytes >= limitBytes }

        mutating func append(_ chunk: String, itemLimitBytes: Int? = nil) {
            guard !isFull, !chunk.isEmpty else { return }
            let trimmedChunk: Substring
            if let itemLimitBytes {
                trimmedChunk = ThreadSearchIndex.truncateUTF8(chunk, maxBytes: itemLimitBytes)
            } else {
                trimmedChunk = chunk[...]
            }
            guard !trimmedChunk.isEmpty else { return }

            let separatorBytes = text.isEmpty ? 0 : 1
            let remaining = limitBytes - bytes - separatorBytes
            guard remaining > 0 else {
                bytes = limitBytes
                return
            }

            let fitted = ThreadSearchIndex.truncateUTF8(trimmedChunk, maxBytes: remaining)
            guard !fitted.isEmpty else {
                bytes = limitBytes
                return
            }
            if !text.isEmpty {
                text.append("\n")
                bytes += 1
            }
            text.append(contentsOf: fitted)
            bytes += fitted.utf8.count
        }
    }

    private nonisolated static func collectItems<S: Sequence>(
        _ items: S,
        user: inout BoundedColumnBuffer,
        assistant: inout BoundedColumnBuffer,
        tool: inout BoundedColumnBuffer
    ) where S.Element == TimelineItem {
        for item in items {
            if user.isFull && assistant.isFull && tool.isFull { break }
            switch item.content {
            case .user(let message):
                if !message.isFromHydra && !message.isHydraBrief {
                    user.append(message.text, itemLimitBytes: userItemLimitBytes)
                } else {
                    assistant.append(message.text, itemLimitBytes: hydraUserItemLimitBytes)
                }
            case .assistant(let message):
                guard !message.isStreaming else { continue }
                let reduced = trimLargeFencedCodeBlocks(in: message.text)
                assistant.append(reduced, itemLimitBytes: assistantItemLimitBytes)
            case .plan(let plan):
                assistant.append(plan.markdown, itemLimitBytes: planItemLimitBytes)
            case .tool(let call):
                tool.append(call.title)
                if let detail = call.detail, !detail.isEmpty {
                    tool.append(detail, itemLimitBytes: toolDetailLimitBytes)
                }
                for edit in call.edits where !edit.path.isEmpty {
                    tool.append(edit.path)
                }
            case .reasoning, .todos, .notice, .turnEnd:
                break
            }
        }
    }

    private nonisolated static func trimLargeFencedCodeBlocks(in text: String) -> String {
        guard text.utf8.count > assistantCodeFenceThresholdBytes,
              text.contains("```") || text.contains("~~~") else {
            return text
        }

        var output = String()
        output.reserveCapacity(min(text.utf8.count, assistantItemLimitBytes))

        var inFence = false
        var fenceChar: Character = "`"
        var fenceLength = 0
        var fenceBody = String()

        func flushFenceBody() {
            if fenceBody.utf8.count > assistantCodeFenceThresholdBytes {
                let head = truncateUTF8(fenceBody, maxBytes: assistantCodeFenceKeepBytes)
                let tail = suffixUTF8(fenceBody, maxBytes: assistantCodeFenceKeepBytes)
                output.append(contentsOf: head)
                output.append("\n")
                output.append(contentsOf: tail)
                if !tail.hasSuffix("\n") {
                    output.append("\n")
                }
            } else {
                output.append(fenceBody)
            }
            fenceBody.removeAll(keepingCapacity: true)
        }

        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd: String.Index
            if let newline = text[lineStart...].firstIndex(of: "\n") {
                lineEnd = text.index(after: newline)
            } else {
                lineEnd = text.endIndex
            }
            let line = text[lineStart..<lineEnd]
            lineStart = lineEnd

            if !inFence {
                if let opener = parseFenceOpener(line) {
                    inFence = true
                    fenceChar = opener.char
                    fenceLength = opener.length
                    fenceBody.removeAll(keepingCapacity: true)
                    output.append(contentsOf: line)
                } else {
                    output.append(contentsOf: line)
                }
            } else {
                if isFenceCloser(line, char: fenceChar, minLength: fenceLength) {
                    flushFenceBody()
                    output.append(contentsOf: line)
                    inFence = false
                } else {
                    fenceBody.append(contentsOf: line)
                }
            }
        }

        if inFence {
            flushFenceBody()
        }

        return output
    }

    private nonisolated static func parseFenceOpener(_ line: Substring) -> (char: Character, length: Int)? {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex && line[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx = line.index(after: idx)
        }
        guard idx < line.endIndex else { return nil }
        let char = line[idx]
        guard char == "`" || char == "~" else { return nil }
        var count = 0
        while idx < line.endIndex && line[idx] == char {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }
        if char == "`" && line[idx...].contains("`") {
            return nil
        }
        return (char, count)
    }

    private nonisolated static func isFenceCloser(_ line: Substring, char: Character, minLength: Int) -> Bool {
        var idx = line.startIndex
        var leadingSpaces = 0
        while idx < line.endIndex && line[idx] == " " && leadingSpaces < 3 {
            leadingSpaces += 1
            idx = line.index(after: idx)
        }
        var count = 0
        while idx < line.endIndex && line[idx] == char {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= minLength else { return false }
        return line[idx...].allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
    }

    private nonisolated static func truncateUTF8(_ text: String, maxBytes: Int) -> Substring {
        truncateUTF8(text[...], maxBytes: maxBytes)
    }

    private nonisolated static func truncateUTF8(_ sub: Substring, maxBytes: Int) -> Substring {
        guard maxBytes > 0 else { return sub[sub.startIndex..<sub.startIndex] }
        guard sub.utf8.count > maxBytes else { return sub }
        var total = 0
        var end = sub.unicodeScalars.startIndex
        while end < sub.unicodeScalars.endIndex {
            let count = sub.unicodeScalars[end].utf8.count
            if total + count > maxBytes { break }
            total += count
            end = sub.unicodeScalars.index(after: end)
        }
        return sub[..<end]
    }

    private nonisolated static func suffixUTF8(_ text: String, maxBytes: Int) -> Substring {
        guard maxBytes > 0 else { return text[text.endIndex..<text.endIndex] }
        guard text.utf8.count > maxBytes else { return text[...] }
        var total = 0
        var start = text.unicodeScalars.endIndex
        while start > text.unicodeScalars.startIndex {
            let prev = text.unicodeScalars.index(before: start)
            let count = text.unicodeScalars[prev].utf8.count
            if total + count > maxBytes { break }
            total += count
            start = prev
        }
        return text[start...]
    }

    private nonisolated static func orderedItems(_ items: [TimelineItem], positions: [String: Double]?) -> [TimelineItem] {
        guard let positions, !positions.isEmpty else { return items }
        return items.sorted { (positions[$0.id] ?? 0) < (positions[$1.id] ?? 0) }
    }

    // MARK: - Search & Snippet Extraction

    private nonisolated func executeSearchOnReadQueue(
        ftsQuery: String,
        scopeIDs: Set<UUID>?,
        limit: Int,
        cancelFlag: CancellationFlag
    ) -> (orderedIDs: [UUID], totalCount: Int)? {
        guard let db = ensureReadConnectionOnReadQueue() else {
            return ([], 0)
        }

        let stmt: OpaquePointer?
        do {
            stmt = try prepare(db, "SELECT rowid FROM thread_fts WHERE thread_fts MATCH ?1 ORDER BY rank;")
        } catch let error as SQLiteError {
            if case .corrupt = error {
                scheduleRecoveryFromReadCorruption()
            }
            return ([], 0)
        } catch {
            return ([], 0)
        }
        defer { sqlite3_finalize(stmt) }

        guard Self.bindText(stmt, index: 1, value: ftsQuery) == SQLITE_OK else {
            return ([], 0)
        }

        var docMap = sharedState.withLock { $0.docIDToUUID }
        var orderedIDs: [UUID] = []
        if limit > 0 {
            orderedIDs.reserveCapacity(min(limit, 128))
        }
        var totalCount = 0
        var steps = 0

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                steps += 1
                if (steps & 0xFF) == 0 {
                    if cancelFlag.isCancelled.load(ordering: .acquiring) {
                        return nil
                    }
                }
                let docID = sqlite3_column_int64(stmt, 0)
                let threadID: UUID?
                if let cached = docMap[docID] {
                    threadID = cached
                } else if let fetched = lookupThreadIDOnReadQueue(db: db, docID: docID) {
                    docMap[docID] = fetched
                    sharedState.withLock { $0.docIDToUUID[docID] = fetched }
                    threadID = fetched
                } else {
                    threadID = nil
                }
                guard let uuid = threadID else { continue }
                if let scopeIDs, !scopeIDs.contains(uuid) { continue }
                totalCount += 1
                if orderedIDs.count < limit {
                    orderedIDs.append(uuid)
                }
            } else if rc == SQLITE_DONE {
                break
            } else if rc == SQLITE_INTERRUPT {
                return nil
            } else {
                if Self.isCorruptionCode(rc) {
                    scheduleRecoveryFromReadCorruption()
                }
                return ([], 0)
            }
        }

        if cancelFlag.isCancelled.load(ordering: .acquiring) {
            return nil
        }
        return (orderedIDs, totalCount)
    }

    private nonisolated func extractSnippet(
        for threadID: UUID,
        matching query: String,
        checkCancellation: () -> Bool
    ) -> String? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return nil }

        let cacheKey = SnippetCacheKey(
            threadID: threadID,
            normalizedQuery: trimmedQuery.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        )
        if let hit = sharedState.withLock({ $0.cachedSnippet(for: cacheKey) }) {
            return hit.text
        }

        guard !checkCancellation() else { return nil }

        guard let head = Storage.readSearchableHead(at: threadsDirectory, id: threadID) else {
            sharedState.withLock { $0.storeSnippet(nil, for: cacheKey) }
            return nil
        }

        let headItems = Self.orderedItems(head.items, positions: head.itemPositions)
        if let found = Self.firstSnippet(in: headItems.reversed(), matching: trimmedQuery) {
            sharedState.withLock { $0.storeSnippet(found, for: cacheKey) }
            return found
        }

        for reference in (head.turnIndex ?? []).reversed() {
            guard !checkCancellation() else { return nil }
            guard let items = Storage.readSearchableTurnItems(at: threadsDirectory, id: threadID, reference: reference) else {
                continue
            }
            if let found = Self.firstSnippet(in: items.reversed(), matching: trimmedQuery) {
                sharedState.withLock { $0.storeSnippet(found, for: cacheKey) }
                return found
            }
        }

        sharedState.withLock { $0.storeSnippet(nil, for: cacheKey) }
        return nil
    }

    private nonisolated static func firstSnippet<S: Sequence>(in items: S, matching query: String) -> String? where S.Element == TimelineItem {
        for item in items {
            switch item.content {
            case .user(let message):
                let cap = (!message.isFromHydra && !message.isHydraBrief) ? userItemLimitBytes : hydraUserItemLimitBytes
                let bounded = String(truncateUTF8(message.text, maxBytes: cap))
                if let found = SearchTokenizer.snippet(in: bounded, matching: query) {
                    return found
                }
            case .assistant(let message):
                guard !message.isStreaming else { continue }
                let bounded = String(truncateUTF8(message.text, maxBytes: assistantItemLimitBytes))
                if let found = SearchTokenizer.snippet(in: bounded, matching: query) {
                    return found
                }
            case .plan(let plan):
                let bounded = String(truncateUTF8(plan.markdown, maxBytes: planItemLimitBytes))
                if let found = SearchTokenizer.snippet(in: bounded, matching: query) {
                    return found
                }
            case .tool(let call):
                if let found = SearchTokenizer.snippet(in: call.title, matching: query) {
                    return found
                }
                if let detail = call.detail, !detail.isEmpty {
                    let bounded = String(truncateUTF8(detail, maxBytes: toolDetailLimitBytes))
                    if let found = SearchTokenizer.snippet(in: bounded, matching: query) {
                        return found
                    }
                }
                for edit in call.edits where !edit.path.isEmpty {
                    if let found = SearchTokenizer.snippet(in: edit.path, matching: query) {
                        return found
                    }
                }
            case .reasoning, .todos, .notice, .turnEnd:
                break
            }
        }
        return nil
    }

    // MARK: - SQLite Connection Management & Recovery

    private nonisolated func ensureWriteConnectionOnWriteQueue(allowRebuild: Bool = true) -> OpaquePointer? {
        if let existing = writeConnection.withLock({ $0.db }) {
            return existing
        }

        do {
            try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let openRC = sqlite3_open_v2(databaseURL.path, &opened, flags, nil)
        guard openRC == SQLITE_OK, let db = opened else {
            if let opened { sqlite3_close_v2(opened) }
            if allowRebuild && Self.isCorruptionCode(openRC) {
                handleWriteCorruptionOnWriteQueue()
                return ensureWriteConnectionOnWriteQueue(allowRebuild: false)
            }
            return nil
        }

        do {
            try executeSQL(db, "PRAGMA busy_timeout=5000;")
            try executeSQL(db, "PRAGMA journal_mode=WAL;")
            try executeSQL(db, "PRAGMA synchronous=NORMAL;")
            try executeSQL(db, "PRAGMA temp_store=MEMORY;")

            let state = try inspectSchema(db: db)
            switch state {
            case .empty:
                try createSchema(db: db)
            case .valid:
                break
            case .incompatible:
                sqlite3_close_v2(db)
                if allowRebuild {
                    handleWriteCorruptionOnWriteQueue()
                    return ensureWriteConnectionOnWriteQueue(allowRebuild: false)
                }
                return nil
            }

            try hydrateDocMapIfNeeded(db: db)
            let epoch = sharedState.withLock { $0.databaseEpoch }
            writeConnection.withLock { box in
                box.db = db
                box.epoch = epoch
            }
            return db
        } catch {
            sqlite3_close_v2(db)
            if allowRebuild, let failure = error as? SQLiteError, case .corrupt = failure {
                handleWriteCorruptionOnWriteQueue()
                return ensureWriteConnectionOnWriteQueue(allowRebuild: false)
            }
            return nil
        }
    }

    private nonisolated func ensureReadConnectionOnReadQueue() -> OpaquePointer? {
        let currentEpoch = sharedState.withLock { $0.databaseEpoch }
        let existing = readConnection.withLock { box -> (db: OpaquePointer?, epoch: UInt64) in
            (box.db, box.epoch)
        }
        if let db = existing.db {
            if existing.epoch == currentEpoch {
                if !sharedState.withLock({ $0.docMapLoaded }) {
                    _ = try? hydrateDocMapIfNeeded(db: db)
                }
                return db
            }
            closeReadConnectionOnReadQueue()
        }

        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return nil
        }

        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openRC = sqlite3_open_v2(databaseURL.path, &opened, flags, nil)
        guard openRC == SQLITE_OK, let db = opened else {
            if let opened { sqlite3_close_v2(opened) }
            if Self.isCorruptionCode(openRC) {
                scheduleRecoveryFromReadCorruption()
            }
            return nil
        }

        do {
            try executeSQL(db, "PRAGMA busy_timeout=1000;")
            try executeSQL(db, "PRAGMA temp_store=MEMORY;")
            let state = try inspectSchema(db: db)
            guard state == .valid else {
                sqlite3_close_v2(db)
                if state == .incompatible {
                    scheduleRecoveryFromReadCorruption()
                }
                return nil
            }
            try hydrateDocMapIfNeeded(db: db)
            readConnection.withLock { box in
                box.db = db
                box.epoch = currentEpoch
            }
            return db
        } catch let error as SQLiteError {
            sqlite3_close_v2(db)
            if case .corrupt = error {
                scheduleRecoveryFromReadCorruption()
            }
            return nil
        } catch {
            sqlite3_close_v2(db)
            return nil
        }
    }

    private nonisolated func interruptReadConnection() {
        readConnection.withLock { box in
            if let db = box.db {
                sqlite3_interrupt(db)
            }
        }
    }

    private nonisolated func releasePageCache() {
        writeQueue.async { [weak self] in
            self?.releaseWritePageCacheOnWriteQueue()
        }
        readQueue.async { [weak self] in
            self?.releaseReadPageCacheOnReadQueue()
        }
    }

    private nonisolated func releaseWritePageCacheOnWriteQueue() {
        if let db = writeConnection.withLock({ $0.db }) {
            sqlite3_db_release_memory(db)
        }
    }

    private nonisolated func releaseReadPageCacheOnReadQueue() {
        if let db = readConnection.withLock({ $0.db }) {
            sqlite3_db_release_memory(db)
        }
    }

    private nonisolated func bumpRevisionAndNotify() {
        _ = revisionCounter.wrappingAdd(1, ordering: .acquiringAndReleasing)
        let (exchanged, _) = notificationPending.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiringAndReleasing
        )
        guard exchanged else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.notificationPending.store(false, ordering: .releasing)
            NotificationCenter.default.post(name: Self.didUpdateNotification, object: self)
        }
    }

    private nonisolated func closeReadConnectionOnReadQueue() {
        let db = readConnection.withLock { box -> OpaquePointer? in
            let current = box.db
            box.db = nil
            box.epoch = 0
            return current
        }
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private nonisolated func closeWriteConnectionOnWriteQueue() {
        let db = writeConnection.withLock { box -> OpaquePointer? in
            let current = box.db
            box.db = nil
            box.epoch = 0
            return current
        }
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private nonisolated func rebuildDatabaseFilesOnWriteQueue() {
        closeWriteConnectionOnWriteQueue()
        sharedState.withLock { state in
            state.databaseEpoch &+= 1
            state.docIDToUUID.removeAll(keepingCapacity: true)
            state.docMapLoaded = false
            state.clearAllSnippets()
        }
        interruptReadConnection()
        readQueue.async { [self] in
            closeReadConnectionOnReadQueue()
        }

        let fileManager = FileManager.default
        let paths = [
            databaseURL.path,
            databaseURL.path + "-wal",
            databaseURL.path + "-shm",
        ]
        for path in paths {
            try? fileManager.removeItem(atPath: path)
        }
    }

    private nonisolated func handleWriteCorruptionOnWriteQueue() {
        rebuildDatabaseFilesOnWriteQueue()
        if sharedState.withLock({ $0.hasKnownLibrary }) {
            let generation = pendingWork.withLock { work -> UInt64 in
                work.backfillGeneration &+= 1
                work.pendingBackfill = true
                work.backfillRemaining.removeAll(keepingCapacity: true)
                return work.backfillGeneration
            }
            writeQueue.async { [self] in
                runScheduledBackfillOnWriteQueue(generation: generation, paced: true)
            }
        }
    }

    private nonisolated func scheduleRecoveryFromReadCorruption() {
        closeReadConnectionOnReadQueue()
        writeQueue.async { [self] in
            handleWriteCorruptionOnWriteQueue()
        }
    }

    // MARK: - Schema & Low-Level SQLite Helpers

    private enum SchemaState {
        case empty
        case valid
        case incompatible
    }

    private nonisolated func inspectSchema(db: OpaquePointer) throws -> SchemaState {
        let stmt = try prepare(db, "SELECT name FROM sqlite_master WHERE type = 'table';")
        defer { sqlite3_finalize(stmt) }
        var tables = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) {
                    tables.insert(String(cString: ptr))
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw classifyError(rc)
            }
        }

        let userTables = tables.filter { !$0.hasPrefix("sqlite_") }
        if userTables.isEmpty {
            return .empty
        }
        guard tables.contains("search_meta"),
              tables.contains("thread_docs"),
              tables.contains("thread_fts") else {
            return .incompatible
        }

        let versionStmt = try prepare(db, "SELECT value FROM search_meta WHERE key = 'schema_version';")
        defer { sqlite3_finalize(versionStmt) }
        let rc = sqlite3_step(versionStmt)
        if rc == SQLITE_ROW, let ptr = sqlite3_column_text(versionStmt, 0) {
            return String(cString: ptr) == Self.schemaVersion ? .valid : .incompatible
        } else if rc == SQLITE_DONE {
            return .incompatible
        } else {
            throw classifyError(rc)
        }
    }

    private nonisolated func createSchema(db: OpaquePointer) throws {
        try executeSQL(db, "BEGIN IMMEDIATE;")
        var committed = false
        defer {
            if !committed {
                _ = try? executeSQL(db, "ROLLBACK;")
            }
        }

        try executeSQL(
            db,
            """
            CREATE TABLE search_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE thread_docs (
                doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                thread_id TEXT NOT NULL UNIQUE,
                head_mtime REAL NOT NULL,
                head_size INTEGER NOT NULL,
                turn_count INTEGER NOT NULL,
                last_turn_id TEXT NOT NULL,
                last_turn_rev INTEGER NOT NULL,
                meta_hash INTEGER NOT NULL
            );
            CREATE VIRTUAL TABLE thread_fts USING fts5(
                meta,
                user_text,
                assistant_text,
                tool_meta,
                content='',
                contentless_delete=1,
                tokenize='unicode61 remove_diacritics 0'
            );
            INSERT INTO thread_fts(thread_fts, rank) VALUES('rank', 'bm25(12.0, 6.0, 3.0, 1.0)');
            INSERT INTO search_meta(key, value) VALUES('schema_version', '\(Self.schemaVersion)');
            """
        )

        try executeSQL(db, "COMMIT;")
        committed = true
    }

    private nonisolated func hydrateDocMapIfNeeded(db: OpaquePointer) throws {
        let alreadyLoaded = sharedState.withLock { $0.docMapLoaded }
        guard !alreadyLoaded else { return }

        let stmt = try prepare(db, "SELECT doc_id, thread_id FROM thread_docs;")
        defer { sqlite3_finalize(stmt) }
        var map: [Int64: UUID] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let docID = sqlite3_column_int64(stmt, 0)
                if let ptr = sqlite3_column_text(stmt, 1),
                   let uuid = UUID(uuidString: String(cString: ptr)) {
                    map[docID] = uuid
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw classifyError(rc)
            }
        }

        sharedState.withLock { state in
            if !state.docMapLoaded {
                state.docIDToUUID = map
                state.docMapLoaded = true
            }
        }
    }

    private nonisolated func loadExistingRowsOnWriteQueue(db: OpaquePointer, matching ids: [UUID]? = nil) throws -> [UUID: ExistingDocRow] {
        var sql = "SELECT doc_id, thread_id, head_mtime, head_size, meta_hash FROM thread_docs"
        if let ids {
            guard !ids.isEmpty else { return [:] }
            sql += " WHERE thread_id IN (" + Array(repeating: "?", count: ids.count).joined(separator: ",") + ")"
        }
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if let ids {
            for (offset, id) in ids.enumerated() {
                let rc = Self.bindText(stmt, index: Int32(offset + 1), value: id.uuidString)
                guard rc == SQLITE_OK else { throw classifyError(rc) }
            }
        }
        var rows: [UUID: ExistingDocRow] = [:]
        var docMap: [Int64: UUID] = [:]

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let docID = sqlite3_column_int64(stmt, 0)
                guard let ptr = sqlite3_column_text(stmt, 1),
                      let uuid = UUID(uuidString: String(cString: ptr)) else { continue }
                let mtime = sqlite3_column_double(stmt, 2)
                let size = sqlite3_column_int64(stmt, 3)
                let metaHash = sqlite3_column_int64(stmt, 4)
                rows[uuid] = ExistingDocRow(docID: docID, headMtime: mtime, headSize: size, metaHash: metaHash)
                docMap[docID] = uuid
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw classifyError(rc)
            }
        }

        if ids == nil {
            sharedState.withLock { state in
                state.docIDToUUID = docMap
                state.docMapLoaded = true
            }
        }
        return rows
    }


    private nonisolated func lookupThreadIDOnReadQueue(db: OpaquePointer, docID: Int64) -> UUID? {
        guard let stmt = try? prepare(db, "SELECT thread_id FROM thread_docs WHERE doc_id = ?1;") else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, docID)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let ptr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return UUID(uuidString: String(cString: ptr))
    }

    private nonisolated func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK else {
            if let stmt { sqlite3_finalize(stmt) }
            throw classifyError(rc)
        }
        return stmt
    }

    private nonisolated func executeSQL(_ db: OpaquePointer, _ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw classifyError(rc)
        }
    }

    private nonisolated func stepDone(_ db: OpaquePointer, _ stmt: OpaquePointer?) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw classifyError(rc)
        }
    }

    private nonisolated func classifyError(_ code: Int32) -> SQLiteError {
        Self.isCorruptionCode(code) ? .corrupt(code) : .failed(code)
    }

    private nonisolated static func isCorruptionCode(_ code: Int32) -> Bool {
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT
            || primary == SQLITE_NOTADB
            || primary == SQLITE_FORMAT
    }

    private nonisolated static func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) -> Int32 {
        var copy = value
        return copy.withUTF8 { buffer in
            if let base = buffer.baseAddress {
                return sqlite3_bind_text(
                    stmt,
                    index,
                    UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self),
                    Int32(buffer.count),
                    SQLITE_TRANSIENT
                )
            }
            return sqlite3_bind_text(stmt, index, "", 0, SQLITE_TRANSIENT)
        }
    }
}
