import CryptoKit
import Foundation
import SQLite3
import Synchronization

extension LibraryLoad {
    var unresolvedReportRefs: [UUID: String] {
        let library: Library
        switch self {
        case .loaded(let value), .recovered(let value, _, _, _, _, _, _): library = value
        case .failed: return [:]
        }
        var result = [UUID: String]()
        for thread in library.threads {
            if let ref = thread.hydra?.unresolvedSummaryRef { result[thread.id] = ref }
        }
        return result
    }
}

extension Storage {
    nonisolated static func loadLibraryRecovering() -> LibraryLoad {
        let result = loadLibraryRecovering { library in
            HydraReportStore.fill(&library, root: root)
        }
        let count = result.unresolvedReportRefs.count
        if count > 0 { NSLog("Tivano could not resolve %ld Hydra reports. References retained.", count) }
        return result
    }
}

enum HydraReportStore {
    static func url(for root: URL) -> URL {
        root.appendingPathComponent("hydra-reports.sqlite")
    }

    private struct Failure: Error {
        let code: Int32
    }

    private struct Revision: Sendable {
        let text: String
        let hash: String

        init(_ text: String) {
            self.text = text
            let digits = Array("0123456789abcdef".utf8)
            var hex = [UInt8]()
            hex.reserveCapacity(64)
            for byte in SHA256.hash(data: Data(text.utf8)) {
                hex.append(digits[Int(byte >> 4)])
                hex.append(digits[Int(byte & 15)])
            }
            self.hash = String(decoding: hex, as: UTF8.self)
        }

        func matches(_ other: String) -> Bool {
            // String equality alone treats distinct Unicode normalizations as equal.
            guard text.utf8.count == other.utf8.count else { return false }
            return text.utf8.withContiguousStorageIfAvailable { lhs in
                other.utf8.withContiguousStorageIfAvailable { rhs in
                    lhs.baseAddress == rhs.baseAddress || lhs.elementsEqual(rhs)
                } ?? text.utf8.elementsEqual(other.utf8)
            } ?? text.utf8.elementsEqual(other.utf8)
        }
    }

    private struct Identity: Equatable, Sendable {
        var inode: UInt64
        var size: UInt64
        var modified: Date
    }

    private struct Snapshot: Sendable {
        var identity: Identity
        var confirmed: [UUID: Revision]
    }

    // IDs only accelerate hashing of unchanged text. Reads always require explicit refs.
    private static let snapshots = Mutex<[URL: Snapshot]>([:])
    private static let collections = Mutex<[URL: ContinuousClock.Instant]>([:])

    private static func identity(_ url: URL) -> Identity? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return Identity(inode: inode.uint64Value, size: size.uint64Value, modified: modified)
    }

    private static func check(_ rc: Int32, expected: Int32 = SQLITE_OK) throws {
        guard rc == expected else { throw Failure(code: rc & 0xff) }
    }

    private static func withDatabase<T>(_ url: URL, create: Bool, writable: Bool = false, body: (OpaquePointer) throws -> T) throws -> T {
        func attempt() throws -> T {
            var connection: OpaquePointer?
            let flags = create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : (writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY)
            let rc = sqlite3_open_v2(url.path, &connection, flags, nil)
            defer { if let connection { sqlite3_close(connection) } }
            try check(rc)
            guard let db = connection else { throw Failure(code: SQLITE_CANTOPEN) }
            return try body(db)
        }
        for delay in [0.05, 0.15, 0.30, 0.50] {
            do { return try attempt() }
            catch let failure as Failure where failure.code == SQLITE_BUSY || failure.code == SQLITE_LOCKED {
                Thread.sleep(forTimeInterval: delay)
            }
        }
        return try attempt()
    }

    private static func statement<T>(_ db: OpaquePointer, _ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil))
        guard let prepared else { throw Failure(code: SQLITE_ERROR) }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    private static func bind(_ text: String, to stmt: OpaquePointer, at index: Int32) throws {
        guard let count = Int32(exactly: text.utf8.count) else { throw Failure(code: SQLITE_TOOBIG) }
        try check(sqlite3_bind_text(stmt, index, text, count, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }

    private static func read(_ db: OpaquePointer, refs: Set<String>) throws -> [String: Revision] {
        var rows = [String: Revision]()
        let keys = Array(refs)
        for start in stride(from: 0, to: keys.count, by: 500) {
            let batch = keys[start..<min(start + 500, keys.count)]
            let parameters = Array(repeating: "?", count: batch.count).joined(separator: ",")
            try statement(db, "SELECT hash, report FROM hydra_report_revisions WHERE hash IN (\(parameters))") { stmt in
                for (i, key) in batch.enumerated() { try bind(key, to: stmt, at: Int32(i + 1)) }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    try check(rc, expected: SQLITE_ROW)
                    guard let key = sqlite3_column_text(stmt, 0),
                          let bytes = sqlite3_column_text(stmt, 1) else { throw Failure(code: SQLITE_NOMEM) }
                    let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, 1)))
                    guard let text = String(validating: buffer, as: UTF8.self) else { continue }
                    let revision = Revision(text)
                    if revision.hash == String(cString: key) { rows[revision.hash] = revision }
                }
            }
        }
        return rows
    }

    private static func fill(_ threads: inout [ChatThread], rows: [String: Revision]) -> [UUID: Revision] {
        var confirmed = [UUID: Revision]()
        for i in threads.indices {
            guard let ref = threads[i].hydra?.unresolvedSummaryRef, let revision = rows[ref] else { continue }
            confirmed[threads[i].id] = revision
            threads[i].hydra?.summary = revision.text
        }
        return confirmed
    }

    static func fill(_ library: inout Library, root: URL) {
        let file = url(for: root)
        snapshots.withLock { $0[file] = nil }
        let refs = Set(library.threads.compactMap { $0.hydra?.unresolvedSummaryRef })
        guard !refs.isEmpty, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let rows = try withDatabase(file, create: false) { try read($0, refs: refs) }
            let confirmed = fill(&library.threads, rows: rows)
            if let stamp = identity(file) {
                snapshots.withLock { $0[file] = Snapshot(identity: stamp, confirmed: confirmed) }
            }
        } catch {
            let code = (error as? Failure)?.code
            if code == SQLITE_CORRUPT || code == SQLITE_NOTADB { quarantine(file) }
            else { NSLog("Tivano report store unavailable: %@", String(describing: error)) }
        }
    }

    private static func quarantine(_ file: URL) {
        let manager = FileManager.default
        let stamp = ISO8601.fractional.format(.now).replacingOccurrences(of: ":", with: "-")
        let root = file.deletingLastPathComponent()
        let backup = root.appendingPathComponent("hydra-reports-before-recovery-\(stamp).sqlite")
        let target = root.appendingPathComponent("hydra-reports-quarantine-\(stamp).sqlite")
        let suffixes = ["", "-wal", "-shm", "-journal"].filter { manager.fileExists(atPath: file.path + $0) }
        do {
            for suffix in suffixes {
                try manager.copyItem(atPath: file.path + suffix, toPath: backup.path + suffix)
            }
            for suffix in suffixes.reversed() {
                try manager.moveItem(atPath: file.path + suffix, toPath: target.path + suffix)
            }
            NSLog("Tivano quarantined unreadable Hydra reports at %@", target.lastPathComponent)
        } catch {
            NSLog("Tivano could not quarantine Hydra reports: %@", error.localizedDescription)
        }
    }

    private static func transaction(_ db: OpaquePointer, body: () throws -> Void) throws {
        try statement(db, "PRAGMA journal_mode=WAL") { stmt in
            try check(sqlite3_step(stmt), expected: SQLITE_ROW)
            guard let mode = sqlite3_column_text(stmt, 0), String(cString: mode) == "wal"
            else { throw Failure(code: SQLITE_ERROR) }
        }
        try check(sqlite3_exec(db, "PRAGMA synchronous=FULL", nil, nil, nil))
        try check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil))
        do {
            try body()
            try check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private static func insert(_ revisions: [String: Revision], file: URL) throws {
        try withDatabase(file, create: true) { db in
            try transaction(db) {
                try check(sqlite3_exec(db, """
                    CREATE TABLE IF NOT EXISTS hydra_report_revisions(
                        hash TEXT PRIMARY KEY, report TEXT NOT NULL, created_at REAL NOT NULL)
                    """, nil, nil, nil))
                var conflicts = Set<String>()
                try statement(db, """
                    INSERT INTO hydra_report_revisions(hash, report, created_at) VALUES (?, ?, ?)
                    ON CONFLICT(hash) DO NOTHING
                    """) { stmt in
                    let now = Date.now.timeIntervalSince1970
                    for (hash, revision) in revisions {
                        try bind(hash, to: stmt, at: 1)
                        try bind(revision.text, to: stmt, at: 2)
                        try check(sqlite3_bind_double(stmt, 3, now))
                        try check(sqlite3_step(stmt), expected: SQLITE_DONE)
                        if sqlite3_changes(db) == 0 { conflicts.insert(hash) }
                        try check(sqlite3_reset(stmt))
                    }
                }
                let existing = try read(db, refs: conflicts)
                for hash in conflicts {
                    guard let expected = revisions[hash], existing[hash]?.matches(expected.text) == true else {
                        throw Failure(code: SQLITE_MISMATCH)
                    }
                }
            }
        }
    }

    /// Project only confirmed text into refs in a private copy. The caller's model
    /// and ordinary encoders keep inline text. Unresolved references pass through.
    static func project(_ threads: [ChatThread], root: URL) -> [ChatThread] {
        let file = url(for: root)
        let cached = snapshots.withLock { $0[file] }
        let previous = cached?.identity == identity(file) ? cached?.confirmed ?? [:] : [:]
        var pending = [String: Revision]()
        var current = [UUID: Revision]()
        var projected = threads
        for index in threads.indices {
            guard let text = threads[index].hydra?.summary else { continue }
            let id = threads[index].id
            let revision: Revision
            if let known = previous[id], known.matches(text) {
                revision = known
            } else {
                revision = Revision(text)
                pending[revision.hash] = revision
            }
            current[id] = revision
            projected[index].hydra?.summary = nil
            projected[index].hydra?.unresolvedSummaryRef = revision.hash
        }
        do {
            if !pending.isEmpty { try insert(pending, file: file) }
            if let stamp = identity(file) {
                snapshots.withLock { $0[file] = Snapshot(identity: stamp, confirmed: current) }
            }
            return projected
        } catch {
            snapshots.withLock { $0[file] = nil }
            NSLog("Tivano keeping Hydra reports inline: %@", String(describing: error))
            return threads
        }
    }

    static func scheduleCollection(root: URL) {
        let file = url(for: root)
        let due = collections.withLock { last in
            let now = ContinuousClock.now
            if let prior = last[file], prior.duration(to: now) < .seconds(600) { return false }
            last[file] = now
            return true
        }
        guard due else { return }
        DiskWriter.shared.afterWrite { collect(root: root, now: Date.now) }
    }

    /// Called on the serial writer after JSON publication. Read every candidate
    /// before opening a transaction. Recovery files may contain arbitrary raw records.
    static func collect(root: URL, now: Date) {
        let file = url(for: root)
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return }
        do {
            // A first migration has no expired revisions. Avoid parsing the whole
            // library again on the writer's queue in that common case.
            let cutoff = now.timeIntervalSince1970 - 600
            let eligible = try withDatabase(file, create: false) { db in
                try statement(db, "SELECT 1 FROM hydra_report_revisions WHERE created_at < ? LIMIT 1") { stmt in
                    try check(sqlite3_bind_double(stmt, 1, cutoff))
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { return false }
                    try check(rc, expected: SQLITE_ROW)
                    return true
                }
            }
            guard eligible else { return }
            var live = Set<String>()
            func visit(_ value: Any) throws {
                if let object = value as? [String: Any] {
                    for (key, child) in object {
                        if key == "summaryRef" {
                            guard let ref = child as? String else { throw CocoaError(.fileReadCorruptFile) }
                            live.insert(ref)
                        } else { try visit(child) }
                    }
                } else if let array = value as? [Any] {
                    for item in array { try visit(item) }
                }
            }
            let files = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            guard files.contains(where: { $0.lastPathComponent == "library.json" }) else { return }
            for candidate in files {
                let name = candidate.lastPathComponent
                guard name == "library.json" || (name.hasPrefix("library-") && name.hasSuffix(".json")) else { continue }
                try autoreleasepool {
                    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: candidate))
                    try visit(json)
                }
            }
            try withDatabase(file, create: false, writable: true) { db in
                try transaction(db) {
                    var obsolete = [String]()
                    try statement(db, "SELECT hash FROM hydra_report_revisions WHERE created_at < ?") { stmt in
                        try check(sqlite3_bind_double(stmt, 1, cutoff))
                        while true {
                            let rc = sqlite3_step(stmt)
                            if rc == SQLITE_DONE { break }
                            try check(rc, expected: SQLITE_ROW)
                            guard let key = sqlite3_column_text(stmt, 0) else { throw Failure(code: SQLITE_NOMEM) }
                            let hash = String(cString: key)
                            if !live.contains(hash) { obsolete.append(hash) }
                        }
                    }
                    try statement(db, "DELETE FROM hydra_report_revisions WHERE hash=?") { stmt in
                        for hash in obsolete {
                            try bind(hash, to: stmt, at: 1)
                            try check(sqlite3_step(stmt), expected: SQLITE_DONE)
                            try check(sqlite3_reset(stmt))
                        }
                    }
                }
            }
            if let stamp = identity(file) {
                snapshots.withLock { cache in
                    guard var snapshot = cache[file] else { return }
                    snapshot.confirmed = snapshot.confirmed.filter { live.contains($0.value.hash) }
                    snapshot.identity = stamp
                    cache[file] = snapshot
                }
            }
        } catch {
            NSLog("Tivano skipped Hydra report collection: %@", String(describing: error))
        }
    }
}
