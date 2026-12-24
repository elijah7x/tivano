#!/usr/bin/env python3
"""Exercise the production workspace ledger in disposable roots."""
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if not __debug__:
    raise SystemExit("workspace ledger checks require Python without -O")
sys.dont_write_bytecode = True
from library_split_checks import ROOT, resolve_toolchain


HARNESS = r'''
import Foundation
import SQLite3

enum AppEdition { case release }
enum AppInfo {
    static let edition = AppEdition.release
    static func releaseVersion(in bundle: Bundle) -> String? { nil }
}
enum ProviderKind: String, Codable, Sendable {
    case codex, claude
    var displayName: String { rawValue }
}

func require(_ value: Bool, _ message: String) {
    if !value { fatalError(message) }
}

func sql(_ file: URL, _ command: String) {
    var db: OpaquePointer?
    require(sqlite3_open(file.path, &db) == SQLITE_OK, "fixture open")
    defer { sqlite3_close(db) }
    require(sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK, "fixture SQL: \(command)")
}

extension WorkspaceLedgerSnapshot {
    mutating func add(_ name: String) {
        let date = Date(timeIntervalSinceReferenceDate: 765432100.1234567)
        let space = WorkspaceSpace(name: name, mainThreadID: UUID(), createdAt: date, updatedAt: date,
                                   isArchived: true, lastNumber: 8, handedSessionID: "session-1", isAnswering: true, dispatches: 3)
        let w = space.id
        workspaces.append(space)
        let repo = WorkspaceRepo(workspaceID: w, projectID: UUID(), name: "repo", path: "shared", targetBranch: "beta")
        repos.append(repo)
        let task = WorkspaceTask(workspaceID: w, repoID: repo.id, number: 6, title: "title", brief: "brief",
            doneWhen: "done", roleID: UUID(), roleName: "role", rolePrompt: "prompt",
            pick: ChimeraPick(provider: .codex, model: "one", effort: "high"),
            backup: ChimeraPick(provider: .claude, model: "two", effort: "low"), modelNote: "note",
            threadID: UUID(), after: [1, 2], state: .done, note: "ok", report: "report", copyPath: "copy",
            branch: "branch", baseCommit: "base", directiveRevision: 3, seenRevision: 2, nudges: 1,
            resumesAt: date, createdAt: date, updatedAt: date, startedAt: date, finishedAt: date)
        tasks.append(task)
        questions.append(WorkspaceQuestion(workspaceID: w, taskID: task.id, number: 7, text: "?", options: ["a", "b"],
            source: .worker, audience: .user, purpose: .pickModel, answer: "a", answeredBy: .user, basis: "basis",
            withdrawn: true, delivered: true, createdAt: date, answeredAt: date))
        notes.append(WorkspaceNote(workspaceID: w, taskID: task.id, kind: .userWord, text: "原话\n\0", createdAt: date))
        changes.append(WorkspaceChange(workspaceID: w, taskID: task.id, repoID: repo.id, state: .undone,
            checkCommand: "check", checkPassed: true, checkOutput: "passed", files: ["a"], headCommit: "head",
            targetBranch: "beta", landedCommit: "land", undoCommit: "undo", reason: "reason", createdAt: date, updatedAt: date))
        events.append(WorkspaceEvent(workspaceID: w, taskID: task.id, kind: .landed, text: "event", wakes: true,
                                     createdAt: date, deliveredAt: date))
        actions.append(WorkspaceAction(workspaceID: w, repoID: repo.id, number: 8, kind: .send, summary: "send",
            command: "cmd", commit: "hash", state: .succeeded, result: "result", createdAt: date, updatedAt: date))
    }

    func batch(_ i: Int) -> [WorkspaceLedgerMutation] {
        [.put(.workspace(workspaces[i])), .put(.repo(repos[i])), .put(.task(tasks[i])),
         .put(.question(questions[i])), .put(.note(notes[i])), .put(.change(changes[i])),
         .put(.event(events[i])), .put(.action(actions[i]))]
    }
}

@main struct Harness {
    static func exercise(_ root: URL) async throws {
        let file = root.appendingPathComponent("workspaces.sqlite")
        let store = WorkspaceLedgerStore(root: root)
        require(WorkspaceLedgerStore.url(for: root) == file, "wrong path")
        try await store.apply([])
        require(try await store.load() == WorkspaceLedgerSnapshot(), "missing ledger")
        require(!FileManager.default.fileExists(atPath: root.path), "created missing root")

        var expected = WorkspaceLedgerSnapshot()
        expected.add("first")
        let first = expected
        expected.add("second")
        try await store.apply(expected.batch(0) + expected.batch(1))
        require(try await WorkspaceLedgerStore(root: root).load() == expected, "round trip or shared path")
        expected.tasks[0].report = "changed"
        try await store.apply([.put(.task(expected.tasks[0]))])
        require(try await store.load() == expected, "replace or order")
        try await store.apply([.put(.task(first.tasks[0]))])
        expected.tasks[0] = first.tasks[0]

        sql(file, "CREATE TRIGGER reject BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT,'fixture'); END")
        do {
            try await store.apply([.deleteWorkspace(first.workspaces[0].id), .put(.note(first.notes[0]))])
            fatalError("accepted aborted batch")
        } catch WorkspaceLedgerError.unavailable(_) {}
        sql(file, "DROP TRIGGER reject")
        require(try await store.load() == expected, "partial batch")

        let second = expected.workspaces[1].id
        sql(file, "UPDATE notes SET payload=x'ff' WHERE workspace_id='\(second.uuidString)'")
        expected.notes.removeLast()
        expected.unreadableRows = 1
        require(try await store.load() == expected, "broken row isolation")
        try await store.apply([.deleteRepo(expected.repos.removeLast().id)])
        require(try await WorkspaceLedgerStore(root: root).load() == expected, "lost broken row or wrong repo deletion")
        sql(file, """
            CREATE TEMP TABLE proof(ok INTEGER CHECK(ok=1));
            INSERT INTO proof SELECT count(*) FROM notes WHERE workspace_id='\(second.uuidString)' AND payload=x'ff';
            """)
        try await store.apply([.put(.repo(WorkspaceRepo(workspaceID: second, projectID: UUID(),
                                                      name: "again", path: "shared"))), .deleteWorkspace(second)])
        require(try await store.load() == first, "workspace deletion")
    }

    static func refuse(_ root: URL, newer: Bool) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = WorkspaceLedgerStore.url(for: root)
        if newer { sql(file, "PRAGMA user_version=42") }
        else { try Data(repeating: 0xab, count: 4096).write(to: file) }
        let before = try Data(contentsOf: file)
        let store = WorkspaceLedgerStore(root: root)
        for mode in 0...2 {
            do {
                if mode == 0 { _ = try await store.load() }
                else {
                    let writer = mode == 1 ? store : WorkspaceLedgerStore(root: root)
                    try await writer.apply([.deleteWorkspace(UUID())])
                }
                fatalError("unsafe open")
            } catch WorkspaceLedgerError.newerFormat(42) where newer {}
              catch WorkspaceLedgerError.damaged(_) where !newer {}
            require(try Data(contentsOf: file) == before, "file changed")
        }
    }

    static func writeLoop(_ root: URL) async throws {
        let store = WorkspaceLedgerStore(root: root)
        var snapshot = WorkspaceLedgerSnapshot()
        snapshot.add("loop")
        try await store.apply(snapshot.batch(0))
        try Data().write(to: root.appendingPathComponent("ready"))
        let padding = String(repeating: "x", count: 131072)
        while true {
            snapshot.workspaces[0].lastNumber += 1
            let n = snapshot.workspaces[0].lastNumber
            snapshot.tasks[0].number = n
            var batch: [WorkspaceLedgerMutation] = [.put(.workspace(snapshot.workspaces[0]))]
            for i in 0..<64 {
                batch.append(.put(.note(WorkspaceNote(workspaceID: snapshot.workspaces[0].id, kind: .preference,
                                                      text: "\(n)-\(i)" + padding))))
            }
            batch.append(.put(.task(snapshot.tasks[0])))
            try await store.apply(batch)
        }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        switch CommandLine.arguments[1] {
        case "exercise":
            try await exercise(root.appendingPathComponent("normal"))
            try await refuse(root.appendingPathComponent("corrupt"), newer: false)
            try await refuse(root.appendingPathComponent("future"), newer: true)
        case "loop": try await writeLoop(root)
        case "recover":
            let s = try await WorkspaceLedgerStore(root: root).load()
            require(s.workspaces.count == 1 && s.tasks.count == 1 && s.unreadableRows == 0, "lost committed rows")
            let n = s.workspaces[0].lastNumber
            require(n >= 8 && s.tasks[0].number == (n == 8 ? 6 : n) && s.notes.count == 1 + 64 * (n - 8),
                    "torn transaction")
        default: fatalError("unknown scenario")
        }
        print("PASS " + CommandLine.arguments[1])
    }
}
'''


def main() -> None:
    swiftc, sdk, arch = resolve_toolchain()
    models = ROOT / "Tivano/Core/Models"
    chimera = (models / "Chimera.swift").read_text()
    marker = "enum ChimeraDifficulty:"
    if chimera.count(marker) != 1 or chimera.count("struct ChimeraPick:") != 1:
        raise RuntimeError("unexpected ChimeraPick source boundaries")
    with tempfile.TemporaryDirectory(prefix="workspace-ledger-") as directory:
        tmp = Path(directory).resolve()
        harness = tmp / "Harness.swift"
        harness.write_text(chimera.split(marker)[0] + HARNESS)
        binary = tmp / "ledger"
        subprocess.run([swiftc, "-swift-version", "6", "-parse-as-library", "-sdk", sdk,
                        "-target", f"{arch}-apple-macosx15.0", "-module-cache-path", tmp / "cache",
                        "-lsqlite3", models / "Workspace.swift", ROOT / "Tivano/Services/Store/WorkspaceLedgerStore.swift",
                        harness, "-o", binary], cwd=tmp, check=True, timeout=120)

        def run(mode: str, root: Path) -> None:
            result = subprocess.run([binary, mode, root], cwd=tmp, check=True, timeout=25,
                                    stdout=subprocess.PIPE, text=True)
            if result.stdout.strip() != f"PASS {mode}":
                raise RuntimeError(f"unexpected {mode} output {result.stdout!r}")
            print(result.stdout.strip())

        run("exercise", tmp)
        crash = tmp / "crash"
        wal = crash / "workspaces.sqlite-wal"
        with subprocess.Popen([binary, "loop", crash], cwd=tmp) as writer:
            try:
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    if writer.poll() is not None:
                        raise RuntimeError("writer exited before SIGKILL")
                    if (crash / "ready").exists() and wal.exists() and wal.stat().st_size > 1024 * 1024:
                        break
                    time.sleep(0.001)
                else:
                    raise RuntimeError("no WAL growth during write loop")
            finally:
                writer.kill()
                writer.wait(timeout=5)
            if writer.returncode != -signal.SIGKILL:
                raise RuntimeError(f"unexpected writer status {writer.returncode}")
        run("recover", crash)


if __name__ == "__main__":
    main()
