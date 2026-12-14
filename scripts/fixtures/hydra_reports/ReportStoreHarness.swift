import CryptoKit
import Foundation
import SQLite3
import Synchronization

enum Probe {
    enum Sentinel: Error { case replacement }
    static let openError = Mutex<Int32>(SQLITE_OK)
    static let openCount = Mutex(0)
    static let searchError = Mutex<Int32>(SQLITE_OK)
    static let rebuilds = Mutex(0)
    static let reject = Mutex(false)
    static let callback = Mutex<Bool?>(nil)
    static let attempts = Mutex(0)
    static let encodes = Mutex(0)
    static let admitted = Mutex(0)
    static let release = DispatchSemaphore(value: 0)
}

@main
struct ReportStoreHarness {
    static let store = LibraryPartitionStore.shared
    static var manager: FileManager { .default }
    static let text = "报告\0🧪" + String(repeating: "abc", count: 2048)

    static func library() -> Library {
        var library = Library()
        var thread = ChatThread(projectID: nil, provider: .claude, model: "test", effort: "medium", runtimeMode: .supervised)
        var head = HydraHeadInfo(index: 1, task: "fixture", kind: .tivano, origin: .delegated)
        head.summary = text
        thread.hydra = head
        library.threads = [thread]
        return library
    }

    static func load() -> Library {
        guard case let .loaded(value) = Storage.loadLibraryRecovering(), value.threads.count == 1 else {
            fatalError("lost thread or failed clean library load")
        }
        return value
    }

    static func inline() throws -> String? {
        let data = try Data(contentsOf: Storage.libraryURL)
        return try JSONDecoder.storage.decode(Library.self, from: data).threads.first?.hydra?.summary
    }

    #if INLINE_BASELINE
    // Only APIs available in 3ad69add4. Refusal to compile is never a negative result.
    static func legacy(_ scenario: String) async throws {
        var value = library()
        let root = Storage.root
        let key = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        func reject(_ reason: String) -> Never {
            print("REJECT \(scenario) \(reason)")
            exit(42)
        }
        switch scenario {
        case "search-busy", "search-corrupt":
            var second = value.threads[0]
            second.id = UUID()
            second.title = "UntouchedSibling"
            value.threads.append(second)
            let index = ThreadSearchIndex.shared
            index.scheduleBackfill(from: value, delay: .zero, allowDuringCapture: true)
            await index.flushForTesting()
            let before = await index.search(query: "UntouchedSibling", scopeIDs: nil, snippetLimit: 0)
            precondition(before.orderedIDs == [second.id])
            let rebuilds = Probe.rebuilds.withLock { $0 }
            Probe.searchError.withLock { $0 = scenario == "search-busy" ? SQLITE_BUSY : SQLITE_CORRUPT }
            index.noteThreadSaved(value.threads[0].id, allowDuringCapture: true)
            await index.flushForTesting()
            precondition(Probe.searchError.withLock { $0 } == SQLITE_OK)
            let after = await index.search(query: "UntouchedSibling", scopeIDs: nil, snippetLimit: 0)
            if scenario == "search-busy" && Probe.rebuilds.withLock({ $0 }) > rebuilds { reject("transient-rebuilt") }
            if scenario == "search-corrupt" && after.totalCount == 0 { reject("sibling-lost") }
        case "unavailable":
            let data = try JSONEncoder.storage.encode(value)
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            var threads = json["threads"] as! [[String: Any]]
            var head = threads[0]["hydra"] as! [String: Any]
            head["summary"] = nil
            head["summaryRef"] = key
            threads[0]["hydra"] = head
            json["threads"] = threads
            try JSONSerialization.data(withJSONObject: json).write(to: Storage.libraryURL)
            var partial = load()
            partial.threads[0].title = "forced rewrite"
            precondition(store.writeSynchronously(partial))
            let saved = try Data(contentsOf: Storage.libraryURL)
            if saved.range(of: Data(key.utf8)) == nil { reject("reference-dropped") }
        case "group":
            let gate = DispatchSemaphore(value: 0)
            DiskWriter.shared.coalesceWrite(for: root.appendingPathComponent("gate"), writeAction: {
                precondition(gate.wait(timeout: .now() + 8) == .success)
                return 0
            }, completion: { precondition($0) })
            var tasks = [Task<Void, Error>]()
            for i in 1...8 {
                value.threads[0].title = "pending \(i)"
                let snapshot = value
                tasks.append(Task { try await store.writeOrThrow(snapshot) })
                while Probe.admitted.withLock({ $0 }) != i { await Task.yield() }
            }
            gate.signal()
            for task in tasks { try await task.value }
            if Probe.attempts.withLock({ $0 }) > 2 { reject("unbatched") }
        case "migration":
            var cold = value.threads[0]
            cold.id = UUID()
            cold.isArchived = true
            value.threads.append(cold)
            try JSONEncoder.storage.encode(value).write(to: Storage.libraryURL)
            precondition(store.writeSynchronously(value))
            let hot = try Data(contentsOf: Storage.libraryURL)
            let archive = try Data(contentsOf: LibraryPartitionStore.coldURL(for: root))
            if [hot, archive].allSatisfy({ $0.range(of: Data("\"summary\"".utf8)) != nil &&
                $0.range(of: Data(key.utf8)) == nil }) { reject("still-inline") }
        default: fatalError("unknown baseline scenario")
        }
        fatalError("baseline unexpectedly satisfied invariant")
    }
    #else
    static func reference() throws -> String {
        let data = try Data(contentsOf: Storage.libraryURL)
        let value = try JSONDecoder.storage.decode(Library.self, from: data)
        guard let key = value.threads[0].hydra?.unresolvedSummaryRef else { fatalError("missing revision") }
        return key
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func revisions() throws -> Set<String> {
        var db: OpaquePointer?
        let file = HydraReportStore.url(for: Storage.root)
        precondition(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "SELECT hash, report FROM hydra_report_revisions", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var keys = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return keys }
            precondition(rc == SQLITE_ROW)
            guard let column = sqlite3_column_text(stmt, 0), let report = sqlite3_column_text(stmt, 1) else {
                fatalError("invalid revision row")
            }
            let key = String(cString: column)
            let bytes = UnsafeBufferPointer(start: report, count: Int(sqlite3_column_bytes(stmt, 1)))
            precondition(hash(String(decoding: bytes, as: UTF8.self)) == key)
            keys.insert(key)
        }
    }

    static func unavailable() throws {
        let value = library()
        precondition(store.writeSynchronously(value))
        DiskWriter.shared.waitForQueuedWrites()
        let root = Storage.root
        let file = HydraReportStore.url(for: root)
        let moved = root.appendingPathComponent("away.sqlite")
        let key = try reference()
        let id = value.threads[0].id
        func expectMissing() throws {
            let result = Storage.loadLibraryRecovering()
            guard case var .loaded(partial) = result else { fatalError("unreadable report blocked chats") }
            precondition(result.unresolvedReportRefs == [id: key] && partial.threads[0].hydra?.summary == nil)
            partial.threads[0].title = UUID().uuidString
            precondition(store.writeSynchronously(partial))
            let saved = try reference()
            precondition(saved == key)
            let names = try manager.contentsOfDirectory(atPath: root.path)
            precondition(!names.contains { $0.contains("quarantine") || $0.contains("before-recovery") })
        }
        try manager.moveItem(at: file, to: moved)
        try expectMissing()
        precondition(!manager.fileExists(atPath: file.path))
        try manager.moveItem(at: moved, to: file)
        for code in [SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_READONLY, SQLITE_PERM, SQLITE_FULL, SQLITE_NOMEM,
                     SQLITE_BUSY, SQLITE_LOCKED] {
            Probe.openError.withLock { $0 = code }
            Probe.openCount.withLock { $0 = 0 }
            try expectMissing()
            let attempts = Probe.openCount.withLock { $0 }
            precondition(attempts == (code == SQLITE_BUSY || code == SQLITE_LOCKED ? 5 : 1))
            precondition(manager.fileExists(atPath: file.path))
        }
        Probe.openError.withLock { $0 = SQLITE_OK }
        precondition(load().threads[0].hydra?.summary == text)
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        precondition(sqlite3_exec(db, "DELETE FROM hydra_report_revisions", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        try expectMissing()
    }

    static func collection() throws {
        var value = library()
        let root = Storage.root
        let original = value.threads[0].id
        precondition(store.writeSynchronously(value))
        DiskWriter.shared.waitForQueuedWrites()
        let names = ["library-previous.json", "library-cold-previous.json", "library-recovery-test.json",
                     "library-cold-quarantine-test-reconcile.json", "library-before-recovery-test.json",
                     "library-cold-before-recovery-test.json", "library-quarantine-test.json"]
        var keep = Set<String>()
        for name in names {
            value.threads[0].hydra?.summary = name
            precondition(store.writeSynchronously(value))
            try Data(contentsOf: Storage.libraryURL).write(to: root.appendingPathComponent(name), options: .atomic)
            keep.insert(hash(name))
        }
        value.threads.removeAll()
        precondition(store.writeSynchronously(value))
        var reused = library().threads[0]
        reused.id = original
        reused.hydra?.summary = nil
        value.threads = [reused]
        precondition(store.writeSynchronously(value))
        func collect(_ seconds: Double) {
            DiskWriter.shared.readSynchronously {
                HydraReportStore.collect(root: root, now: Date.now.addingTimeInterval(seconds))
            }
        }
        let bad = root.appendingPathComponent("library-cold-quarantine-broken.json")
        try Data("{".utf8).write(to: bad)
        collect(1200)
        let before = try revisions()
        precondition(before == keep.union([hash(text)]))
        try manager.removeItem(at: bad)
        collect(0)
        let recent = try revisions()
        precondition(recent == before)
        collect(1200)
        let after = try revisions()
        precondition(after == keep)
        try manager.removeItem(at: root.appendingPathComponent("library-cold-previous.json"))
        let restored = load()
        precondition(restored.threads[0].id == original && restored.threads[0].hydra?.summary == nil)
        precondition(restored.threads[0].hydra?.unresolvedSummaryRef == nil)
    }

    static func reports() throws {
        let root = Storage.root
        let initial = library()
        let original = try JSONEncoder.storage.encode(initial)
        try original.write(to: Storage.libraryURL)
        let old = load()
        precondition(old.threads[0].hydra?.summary == text)
        // Simulate death after SQLite commit, before JSON replacement.
        precondition(DiskWriter.shared.readSynchronously {
            HydraReportStore.project(old.threads, root: root)[0].hydra?.unresolvedSummaryRef == hash(text)
        })
        let unchanged = try Data(contentsOf: Storage.libraryURL)
        precondition(unchanged == original)
        store.resetCachedState(for: root)
        var recovered = load()
        precondition(recovered.threads[0].hydra?.summary == text)
        precondition(store.writeSynchronously(recovered))
        DiskWriter.shared.waitForQueuedWrites()
        let omitted = try inline()
        precondition(omitted == nil && load().threads[0].hydra?.summary == text)
        precondition(Probe.encodes.withLock { $0 } == 1)
        let before = try Data(contentsOf: Storage.libraryURL)
        store.resetCachedState(for: root)
        recovered = load()
        precondition(store.writeSynchronously(recovered))
        let after = try Data(contentsOf: Storage.libraryURL)
        precondition(before == after && DiskWriter.shared.lastWrittenSize(of: Storage.libraryURL) == 0)
        precondition(Probe.encodes.withLock { $0 } == 1)
        let oldKey = try reference()
        precondition(oldKey == hash(text))
        recovered.threads[0].hydra?.summary = "changed"
        recovered.threads[0].hydra?.status = .completed
        let staged = DiskWriter.shared.readSynchronously {
            HydraReportStore.project(recovered.threads, root: root)
        }
        let newKey = hash("changed")
        precondition(staged[0].hydra?.unresolvedSummaryRef == newKey)
        let persisted = try revisions()
        precondition(persisted == [oldKey, newKey])
        Probe.reject.withLock { $0 = true }
        precondition(!store.writeSynchronously(recovered))
        Probe.reject.withLock { $0 = false }
        let afterFailure = try Data(contentsOf: Storage.libraryURL)
        precondition(afterFailure == before)
        store.resetCachedState(for: root)
        let prior = load()
        precondition(prior.threads[0].hydra?.status == .running && prior.threads[0].hydra?.summary == text)
        precondition(store.writeSynchronously(recovered))
        let changedKey = try reference()
        precondition(changedKey == newKey && load().threads[0].hydra?.summary == "changed")
        let retained = try revisions()
        precondition(retained.contains(oldKey))
        precondition(Probe.encodes.withLock { $0 } == 3)
        let current = try Data(contentsOf: Storage.libraryURL)
        try before.write(to: root.appendingPathComponent("library-previous.json"), options: .atomic)
        try Data("{".utf8).write(to: Storage.libraryURL, options: .atomic)
        guard case let .recovered(previous, _, _, _, true, _, _) = Storage.loadLibraryRecovering() else {
            fatalError("expected previous-file recovery")
        }
        precondition(previous.threads[0].hydra?.summary == text && previous.threads[0].hydra?.status == .running)
        try current.write(to: Storage.libraryURL, options: .atomic)
        let db = HydraReportStore.url(for: root)
        let broken = Data(repeating: 0x61, count: 4096)
        try broken.write(to: db, options: .atomic)
        let result = Storage.loadLibraryRecovering()
        precondition(result.unresolvedReportRefs == [initial.threads[0].id: newKey])
        guard case let .loaded(damaged) = result else { fatalError("corrupt DB blocked load") }
        precondition(damaged.threads[0].id == initial.threads[0].id && damaged.threads[0].hydra?.summary == nil)
        let files = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for prefix in ["hydra-reports-before-recovery-", "hydra-reports-quarantine-"] {
            guard let file = files.first(where: { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "sqlite" }),
                  try Data(contentsOf: file) == broken else { fatalError("missing recovery copy") }
        }
        precondition(!manager.fileExists(atPath: db.path))
    }

    static func fallback() throws {
        let db = HydraReportStore.url(for: Storage.root)
        try manager.createDirectory(at: db, withIntermediateDirectories: false)
        let snapshot = library()
        precondition(store.writeSynchronously(snapshot))
        DiskWriter.shared.waitForQueuedWrites()
        let kept = try inline()
        precondition(kept == text)
        try manager.removeItem(at: db)
        precondition(store.writeSynchronously(snapshot))
        let omitted = try inline()
        precondition(omitted == nil && load().threads[0].hydra?.summary == text)
    }

    @MainActor
    static func burst(_ scenario: String) async throws {
        let failing = scenario.hasSuffix("failure")
        let sync = scenario.hasPrefix("sync")
        Probe.reject.withLock { $0 = failing }
        // FIFO gate ahead of all writes. The fixture signals only after actual admission.
        DiskWriter.shared.coalesceWrite(for: Storage.root.appendingPathComponent("gate"), writeAction: {
            precondition(Probe.release.wait(timeout: .now() + 8) == .success)
            return 0
        }, completion: { precondition($0) })
        var value = library()
        var tasks = [Task<Bool, Never>]()
        for i in 1...120 {
            value.threads[0].title = "save \(i)"
            let snapshot = value
            tasks.append(Task { @MainActor in
                do {
                    try await store.writeOrThrow(snapshot)
                    return true
                } catch Probe.Sentinel.replacement { return false }
                catch { fatalError("lost original error: \(error)") }
            })
            while Probe.admitted.withLock({ $0 }) != i { await Task.yield() }
        }
        if sync {
            value.threads[0].title = "sync"
            precondition(store.writeSynchronously(value) == !failing)
            if !failing { precondition(load().threads[0].title == "sync") }
        } else {
            if scenario == "scheduled-failure" {
                store.encodeAndWrite(value) { result in Probe.callback.withLock { $0 = result } }
            }
            Probe.release.signal()
        }
        for task in tasks {
            let result = await task.value
            precondition(result == !failing)
        }
        DiskWriter.shared.waitForQueuedWrites()
        if scenario == "scheduled-failure" { precondition(Probe.callback.withLock { $0 } == false) }
        let count = Probe.attempts.withLock { $0 }
        precondition((1...2).contains(count) && Probe.encodes.withLock { $0 } == count)
        if !failing { precondition(load().threads[0].title == value.threads[0].title) }
    }

    static func search() async {
        var snapshot = library()
        let project = Project(name: "OriginalFixture", path: Storage.root.path)
        snapshot.projects = [project]
        snapshot.threads[0].projectID = project.id
        var second = snapshot.threads[0]
        second.id = UUID()
        second.projectID = nil
        second.hydra = nil
        snapshot.threads.append(second)
        let index = ThreadSearchIndex.shared
        precondition(store.writeSynchronously(snapshot))
        await index.flushForTesting()
        snapshot.projects[0].name = "RenamedFixture"
        precondition(store.writeSynchronously(snapshot))
        snapshot.threads[1].title = "UpdatedSibling"
        precondition(store.writeSynchronously(snapshot))
        await index.flushForTesting()
        let first = await index.search(query: "RenamedFixture", scopeIDs: nil, snippetLimit: 0)
        let other = await index.search(query: "UpdatedSibling", scopeIDs: nil, snippetLimit: 0)
        let obsolete = await index.search(query: "OriginalFixture", scopeIDs: nil, snippetLimit: 0)
        precondition(first.orderedIDs == [snapshot.threads[0].id] && other.orderedIDs == [second.id])
        precondition(obsolete.totalCount == 0)
        let baseline = Probe.rebuilds.withLock { $0 }
        Probe.searchError.withLock { $0 = SQLITE_BUSY }
        snapshot.threads[0].title = "DeferredCandidate"
        precondition(store.writeSynchronously(snapshot))
        await index.flushForTesting()
        precondition(Probe.searchError.withLock { $0 } == SQLITE_OK && Probe.rebuilds.withLock { $0 } == baseline)
        let pending = await index.search(query: "DeferredCandidate", scopeIDs: nil, snippetLimit: 0)
        precondition(pending.totalCount == 0)
        snapshot.threads[1].title = "UnrelatedChange"
        precondition(store.writeSynchronously(snapshot))
        await index.flushForTesting()
        let retried = await index.search(query: "DeferredCandidate", scopeIDs: nil, snippetLimit: 0)
        precondition(retried.orderedIDs == [snapshot.threads[0].id])
        Probe.searchError.withLock { $0 = SQLITE_CORRUPT }
        snapshot.threads[1].title = "CorruptCandidate"
        precondition(store.writeSynchronously(snapshot))
        await index.flushForTesting()
        precondition(Probe.rebuilds.withLock { $0 } == baseline + 1)
        let rebuilt = await index.search(query: "DeferredCandidate", scopeIDs: nil, snippetLimit: 0)
        let updated = await index.search(query: "CorruptCandidate", scopeIDs: nil, snippetLimit: 0)
        precondition(rebuilt.orderedIDs == [snapshot.threads[0].id] && updated.orderedIDs == [second.id])
    }

    #endif

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, CaptureRun.isIsolated,
              args[1] == "search" ? CaptureRun.isControlReplay : CaptureRun.isEnabled,
              let root = CaptureRun.storageRoot, Storage.root == root,
              root.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path == URL(fileURLWithPath: manager.currentDirectoryPath).resolvingSymlinksInPath().path,
              manager.currentDirectoryPath.contains("tivano-hydra-reports-"),
              !manager.fileExists(atPath: root.path) else { fatalError("isolated capture root required") }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        #if INLINE_BASELINE
        try await legacy(args[1])
        #else
        switch args[1] {
        case "reports": try reports()
        case "fallback": try fallback()
        case "search": await search()
        case "unavailable": try unavailable()
        case "collection": try collection()
        case "burst", "sync", "failure", "sync-failure", "scheduled-failure": try await burst(args[1])
        default: fatalError("unknown scenario")
        }
        print("PASS \(args[1])")
        #endif
    }
}
