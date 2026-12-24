import Foundation
import SQLite3

enum WorkspaceLedgerError: LocalizedError {
    case unavailable(String)
    case damaged(String)
    case newerFormat(Int)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .damaged(let reason): reason
        case .newerFormat(let version): "Unsupported workspace ledger version \(version)"
        }
    }
}

actor WorkspaceLedgerStore {
    private let file: URL
    private var connection: LedgerConnection?
    private var damage: WorkspaceLedgerError?

    init(root: URL) {
        file = Self.url(for: root)
    }

    nonisolated static func url(for root: URL) -> URL {
        root.appendingPathComponent("workspaces.sqlite")
    }

    func load() throws -> WorkspaceLedgerSnapshot {
        if let damage { throw damage }
        if connection == nil && !FileManager.default.fileExists(atPath: file.path) {
            return WorkspaceLedgerSnapshot()
        }
        return try access(writing: false) { try $0.snapshot() }
    }

    func apply(_ mutations: [WorkspaceLedgerMutation]) throws {
        guard !mutations.isEmpty else { return }
        try access(writing: true) { try $0.apply(mutations) }
    }

    private func access<T>(writing: Bool, _ body: (LedgerConnection) throws -> T) throws -> T {
        if let damage { throw damage }
        do {
            if connection == nil {
                if FileManager.default.fileExists(atPath: file.path) {
                    // A writable close can checkpoint a WAL even if no mutation ran.
                    let reader = try LedgerConnection(file, flags: SQLITE_OPEN_READONLY)
                    try reader.inspect()
                    connection = reader
                } else {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    connection = try LedgerConnection(file, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
                }
            }
            if writing, connection?.readOnly == true {
                connection = nil
                connection = try LedgerConnection(file, flags: SQLITE_OPEN_READWRITE)
            }
            guard let connection else { throw WorkspaceLedgerError.unavailable(file.lastPathComponent) }
            return try body(connection)
        } catch let error as WorkspaceLedgerError {
            if case .damaged = error { damage = error }
            throw error
        } catch {
            throw WorkspaceLedgerError.unavailable(error.localizedDescription)
        }
    }
}

private final class LedgerConnection {
    private static let tables = ["workspaces", "repos", "tasks", "questions", "notes", "changes", "events", "actions"]
    private let db: OpaquePointer
    let readOnly: Bool
    private var configured = false

    init(_ file: URL, flags: Int32) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(file.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw WorkspaceLedgerError.unavailable(String(cString: sqlite3_errstr(result)))
        }
        db = handle
        readOnly = flags == SQLITE_OPEN_READONLY
        try check(sqlite3_busy_timeout(db, 3000))
    }

    deinit { sqlite3_close_v2(db) }

    private func check(_ code: Int32, expecting: Int32 = SQLITE_OK) throws {
        guard code != expecting else { return }
        let reason = String(cString: sqlite3_errmsg(db))
        switch code & 0xff {
        case SQLITE_NOTADB, SQLITE_CORRUPT: throw WorkspaceLedgerError.damaged(reason)
        default: throw WorkspaceLedgerError.unavailable(reason)
        }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt else { throw WorkspaceLedgerError.unavailable("SQLITE_ERROR") }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func scalar(_ sql: String) throws -> String {
        try statement(sql) { stmt in
            try check(sqlite3_step(stmt), expecting: SQLITE_ROW)
            guard let text = sqlite3_column_text(stmt, 0) else { throw WorkspaceLedgerError.unavailable("SQLITE_NOMEM") }
            return String(cString: text)
        }
    }

    private func version() throws -> Int {
        guard let value = Int(try scalar("PRAGMA user_version")), value >= 0 else {
            throw WorkspaceLedgerError.damaged("user_version")
        }
        guard value <= 1 else { throw WorkspaceLedgerError.newerFormat(value) }
        return value
    }

    func inspect() throws {
        let current = try version()
        guard try scalar("PRAGMA quick_check(1)") == "ok" else {
            throw WorkspaceLedgerError.damaged("quick_check")
        }
        if current == 0 {
            guard try scalar("SELECT count(*) FROM sqlite_master") == "0" else {
                throw WorkspaceLedgerError.damaged("user_version")
            }
        } else {
            for table in Self.tables {
                do {
                    try statement("SELECT rowid,id,workspace_id,payload,updated_at FROM \(table) LIMIT 0") { _ in }
                } catch where sqlite3_errcode(db) == SQLITE_ERROR {
                    throw WorkspaceLedgerError.damaged(table)
                }
            }
        }
    }

    private func transaction<T>(_ begin: String, _ body: () throws -> T) throws -> T {
        try execute(begin)
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    func snapshot() throws -> WorkspaceLedgerSnapshot {
        try transaction("BEGIN") {
            var result = WorkspaceLedgerSnapshot()
            guard try version() == 1 else { return result }
            let decoder = JSONDecoder()
            func read<T: Decodable>(_ table: String, into key: WritableKeyPath<WorkspaceLedgerSnapshot, [T]>) throws {
                try statement("SELECT payload FROM \(table) ORDER BY rowid") { stmt in
                    while true {
                        let step = sqlite3_step(stmt)
                        if step == SQLITE_DONE { return }
                        try check(step, expecting: SQLITE_ROW)
                        guard let bytes = sqlite3_column_blob(stmt, 0),
                              let row = try? decoder.decode(T.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
                        else {
                            result.unreadableRows += 1
                            continue
                        }
                        result[keyPath: key].append(row)
                    }
                }
            }
            try read("workspaces", into: \.workspaces)
            try read("repos", into: \.repos)
            try read("tasks", into: \.tasks)
            try read("questions", into: \.questions)
            try read("notes", into: \.notes)
            try read("changes", into: \.changes)
            try read("events", into: \.events)
            try read("actions", into: \.actions)
            return result
        }
    }

    func apply(_ mutations: [WorkspaceLedgerMutation]) throws {
        if !configured {
            _ = try version()
            guard try scalar("PRAGMA journal_mode=WAL") == "wal" else {
                throw WorkspaceLedgerError.unavailable("journal_mode")
            }
            try execute("PRAGMA synchronous=FULL")
            configured = true
        }
        try transaction("BEGIN IMMEDIATE") {
            if try version() == 0 {
                for table in Self.tables {
                    try execute("""
                        CREATE TABLE \(table)(id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL,
                            payload BLOB NOT NULL, updated_at REAL);
                        CREATE INDEX \(table)_workspace ON \(table)(workspace_id);
                        """)
                }
                try execute("PRAGMA user_version=1")
            }
            for mutation in mutations {
                switch mutation {
                case .deleteRepo(let id):
                    try delete("repos", column: "id", id: id)
                case .deleteWorkspace(let id):
                    for table in Self.tables { try delete(table, column: "workspace_id", id: id) }
                case .put(let record):
                    switch record {
                    case .workspace(let v): try put(v, "workspaces", v.id)
                    case .repo(let v): try put(v, "repos", v.workspaceID)
                    case .task(let v): try put(v, "tasks", v.workspaceID)
                    case .question(let v): try put(v, "questions", v.workspaceID)
                    case .note(let v): try put(v, "notes", v.workspaceID)
                    case .change(let v): try put(v, "changes", v.workspaceID)
                    case .event(let v): try put(v, "events", v.workspaceID)
                    case .action(let v): try put(v, "actions", v.workspaceID)
                    }
                }
            }
        }
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func delete(_ table: String, column: String, id: UUID) throws {
        try statement("DELETE FROM \(table) WHERE \(column)=?") { stmt in
            try check(sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient))
            try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
    }

    private func put<T: Encodable & Identifiable>(_ row: T, _ table: String, _ workspace: UUID) throws where T.ID == UUID {
        let payload = try JSONEncoder().encode(row)
        try statement("""
            INSERT INTO \(table)(id,workspace_id,payload,updated_at) VALUES(?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET workspace_id=excluded.workspace_id,
                payload=excluded.payload, updated_at=excluded.updated_at
            """) { stmt in
            try check(sqlite3_bind_text(stmt, 1, row.id.uuidString, -1, transient))
            try check(sqlite3_bind_text(stmt, 2, workspace.uuidString, -1, transient))
            try payload.withUnsafeBytes { bytes in
                try check(sqlite3_bind_blob64(stmt, 3, bytes.baseAddress, UInt64(bytes.count), transient))
            }
            try check(sqlite3_bind_double(stmt, 4, Date.now.timeIntervalSince1970))
            try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
    }
}
