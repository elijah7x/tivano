import Darwin
import Foundation

/// Pre-folded UTF-8 haystack for archived threads so bulk search can run `memmem` off the
/// main actor instead of calling `String.range(of:options:)` per thread on every keystroke.
struct ArchiveSearchText: Sendable {
    /// Byte `0xFF` never appears in valid UTF-8, so a folded query can never match across fields.
    static let fieldSeparator: UInt8 = 0xFF

    struct Snapshot: Sendable {
        let id: UUID
        let displayTitle: String
        let personaName: String?
        let task: String?
    }

    struct Entry: Sendable {
        let id: UUID
        let displayTitle: String
        let personaName: String?
        let task: String?
        let foldedUTF8: [UInt8]
    }

    let entries: [Entry]
    private let entriesByID: [UUID: Int]

    init(entries: [Entry] = []) {
        self.entries = entries
        var byID: [UUID: Int] = [:]
        byID.reserveCapacity(entries.count)
        for (index, entry) in entries.enumerated() where byID[entry.id] == nil {
            byID[entry.id] = index
        }
        self.entriesByID = byID
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Builds a folded index from a snapshot of archived threads, reusing unchanged entries
    /// (same display title, persona name, and task) from `previous`. Returns `nil` if cancelled.
    static func build(
        from snapshots: [Snapshot],
        reusing previous: ArchiveSearchText? = nil
    ) -> ArchiveSearchText? {
        var entries: [Entry] = []
        entries.reserveCapacity(snapshots.count)
        for (index, snapshot) in snapshots.enumerated() {
            if index & 0x3F == 0, Task.isCancelled { return nil }
            if let previous, let oldIndex = previous.entriesByID[snapshot.id] {
                let old = previous.entries[oldIndex]
                if old.displayTitle == snapshot.displayTitle,
                   old.personaName == snapshot.personaName,
                   old.task == snapshot.task {
                    entries.append(old)
                    continue
                }
            }
            var bytes = Array(fold(snapshot.displayTitle).utf8)
            if let personaName = snapshot.personaName {
                bytes.append(fieldSeparator)
                bytes.append(contentsOf: fold(personaName).utf8)
            }
            if let task = snapshot.task {
                bytes.append(fieldSeparator)
                bytes.append(contentsOf: fold(task).utf8)
            }
            entries.append(Entry(
                id: snapshot.id,
                displayTitle: snapshot.displayTitle,
                personaName: snapshot.personaName,
                task: snapshot.task,
                foldedUTF8: bytes
            ))
        }
        guard !Task.isCancelled else { return nil }
        return ArchiveSearchText(entries: entries)
    }

    /// Returns the IDs of entries matching `foldedQuery` (already folded with `fold(_:)`).
    /// An empty folded query matches every entry. Returns `nil` if the task is cancelled.
    func matchingIDs(forFoldedQuery foldedQuery: String) -> Set<UUID>? {
        if foldedQuery.isEmpty {
            var all = Set<UUID>()
            all.reserveCapacity(entries.count)
            for (index, entry) in entries.enumerated() {
                if index & 0xFF == 0, Task.isCancelled { return nil }
                all.insert(entry.id)
            }
            return Task.isCancelled ? nil : all
        }
        let needle = Array(foldedQuery.utf8)
        guard !needle.isEmpty else { return [] }
        var matches = Set<UUID>()
        var cancelled = false
        needle.withUnsafeBytes { needleBuffer in
            guard let needleBase = needleBuffer.baseAddress else { return }
            let needleCount = needleBuffer.count
            for (index, entry) in entries.enumerated() {
                if index & 0x7F == 0, Task.isCancelled {
                    cancelled = true
                    return
                }
                let haystack = entry.foldedUTF8
                guard haystack.count >= needleCount else { continue }
                let hit = haystack.withUnsafeBytes { haystackBuffer -> Bool in
                    guard let haystackBase = haystackBuffer.baseAddress else { return false }
                    return memmem(haystackBase, haystackBuffer.count, needleBase, needleCount) != nil
                }
                if hit {
                    matches.insert(entry.id)
                }
            }
        }
        if cancelled || Task.isCancelled { return nil }
        return matches
    }

    /// Trims `query`, treats an empty query as matching every archived thread, folds non-empty
    /// queries, and runs `matchingIDs(forFoldedQuery:)`. Returns `nil` if cancelled.
    func matchingIDs(for query: String) -> Set<UUID>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return matchingIDs(forFoldedQuery: "")
        }
        let folded = Self.fold(trimmed)
        guard !folded.isEmpty else { return [] }
        return matchingIDs(forFoldedQuery: folded)
    }

    @concurrent
    func matchingIDsAsync(for query: String) async -> Set<UUID>? {
        matchingIDs(for: query)
    }
}

/// Caches the latest `ArchiveSearchText` keyed by `model.archivedSearchRevision`, builds at most
/// one index at a time off the main actor, reuses unchanged entries across revisions, and
/// drops the cache under `.memoryPressure`.
@MainActor
final class ArchiveSearchTextCache {
    static let shared = ArchiveSearchTextCache()

    private weak var source: AppModel?
    private var cachedRevision: UInt64?
    private var cachedText: ArchiveSearchText?
    private var cacheGeneration: UInt64 = 0
    private var activeBuildID: UInt64 = 0
    private var inFlightRevision: UInt64?
    private var inFlightTask: Task<ArchiveSearchText?, Never>?
    private var memoryPressureObserver: (any NSObjectProtocol)?

    init() {
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clear()
            }
        }
    }

    isolated deinit {
        inFlightTask?.cancel()
        if let memoryPressureObserver {
            NotificationCenter.default.removeObserver(memoryPressureObserver)
        }
    }

    func clear() {
        cacheGeneration &+= 1
        cachedRevision = nil
        cachedText = nil
        inFlightRevision = nil
        inFlightTask?.cancel()
    }

    func searchText(for model: AppModel) async -> ArchiveSearchText? {
        while !Task.isCancelled {
            let revision = model.archivedSearchRevision
            if source === model, cachedRevision == revision, let cachedText {
                return cachedText
            }
            if let existing = inFlightTask {
                if source === model, inFlightRevision == revision {
                    let result = await existing.value
                    guard !Task.isCancelled else { return nil }
                    if let result, source === model, cachedRevision == revision {
                        return result
                    }
                    continue
                }
                // Revision moved, model changed, or memory pressure invalidated the in-flight build:
                // cancel and wait for it to finish so at most one build runs at a time.
                existing.cancel()
                _ = await existing.value
                guard !Task.isCancelled else { return nil }
                continue
            }

            let previous = (source === model) ? cachedText : nil
            let snapshots = Self.snapshots(from: model)
            source = model
            inFlightRevision = revision
            activeBuildID &+= 1
            let buildID = activeBuildID
            let generation = cacheGeneration
            let task = Task<ArchiveSearchText?, Never> { @MainActor [weak self, weak model] in
                let built = await Self.buildOffMain(from: snapshots, reusing: previous)
                guard let self else { return built }
                if self.activeBuildID == buildID {
                    self.inFlightTask = nil
                    self.inFlightRevision = nil
                }
                if let built, let model, self.source === model, self.cacheGeneration == generation {
                    self.cachedText = built
                    self.cachedRevision = revision
                }
                return built
            }
            inFlightTask = task
            let built = await task.value
            guard !Task.isCancelled else { return nil }
            if let built, source === model, cachedRevision == revision, model.archivedSearchRevision == revision {
                return built
            }
        }
        return nil
    }

    func matchingIDs(for query: String, in model: AppModel) async -> Set<UUID>? {
        guard let text = await searchText(for: model) else { return nil }
        guard !Task.isCancelled else { return nil }
        return await text.matchingIDsAsync(for: query)
    }

    @concurrent
    private static func buildOffMain(
        from snapshots: [ArchiveSearchText.Snapshot],
        reusing previous: ArchiveSearchText?
    ) async -> ArchiveSearchText? {
        ArchiveSearchText.build(from: snapshots, reusing: previous)
    }

    private static func snapshots(from model: AppModel) -> [ArchiveSearchText.Snapshot] {
        let untitled = ChatThread.untitled
        let localizedUntitled = AppText.localized(untitled)
        var result: [ArchiveSearchText.Snapshot] = []
        for thread in model.threadsUnobserved where thread.isArchived {
            let displayTitle = thread.title == untitled ? localizedUntitled : thread.title
            let hydra = thread.hydra
            result.append(ArchiveSearchText.Snapshot(
                id: thread.id,
                displayTitle: displayTitle,
                personaName: hydra?.persona.name,
                task: hydra?.task
            ))
        }
        return result
    }
}
