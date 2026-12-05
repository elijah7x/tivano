#!/usr/bin/env python3
"""Offline guard: a chat whose history files will not read is never lost.

Behavioral fixtures (macOS, xcrun swiftc) compile the real Tivano/Core sources, Storage.swift
and the store files it needs (ControlHistoryReader, ThreadSearchIndex, DocumentPrefetch), the
real ThreadRuntime+HistoryGuard.swift and ThreadRuntime.snapshotForSave, extracted into a stub
runtime, into a binary in a temporary folder. Every case runs in a new process whose
--control-replay folder sits inside that temporary folder, so Storage.root is that folder's
storage; the harness refuses to run otherwise and never reads or writes the real library.

Source assertions cover what the fixtures cannot compile: ThreadRuntime's history-load and
completeHistoryLoad call sites, and the writer's pruning these guards exist for.
"""
from pathlib import Path
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
THREAD_RUNTIME = ROOT / 'Tivano/App/Runtime/ThreadRuntime.swift'
HISTORY_GUARD = ROOT / 'Tivano/App/Runtime/ThreadRuntime+HistoryGuard.swift'
CONTEXT_REFS = ROOT / 'Tivano/App/Runtime/ThreadRuntime+ContextRefs.swift'
STORAGE = ROOT / 'Tivano/Services/Store/Storage.swift'
CORE = ROOT / 'Tivano/Core'
STORE_SOURCES = (
    STORAGE,
    ROOT / 'Tivano/Services/Store/ControlHistoryReader.swift',
    ROOT / 'Tivano/Services/Store/ThreadSearchIndex.swift',
    ROOT / 'Tivano/Services/Store/DocumentPrefetch.swift',
)

SNAPSHOT_MARKER = '    private func snapshotForSave() -> ThreadSave'
TEMP_PREFIX = 'tivano-history-partial-load-'
COMPILE_TIMEOUT = 240
CASE_TIMEOUT = 60
CASES = (
    'recent_skips_unread',
    'recent_without_flags',
    'held_thread',
    'unheld_prunes',
    'save_keeps_unread',
    'held_notice',
    'held_released',
    'partial_move_rollback',
    'delete_held_thread',
    'history_notice_shown',
)

LEFT_IN_PLACE = "Older parts of this chat couldn't be read. Tivano left the files where they are."


def function_body(text, marker):
    start = text.find(marker)
    if start < 0:
        return None
    opening = text.find('{', start + len(marker))
    if opening < 0:
        return None
    depth = 0
    for index in range(opening, len(text)):
        if text[index] == '{':
            depth += 1
        elif text[index] == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return None


def read(path, failures):
    try:
        return path.read_text(encoding='utf-8')
    except OSError as error:
        failures.append(f'could not read {path.relative_to(ROOT)}: {error}')
        return None


def check_storage(storage, failures):
    # The hazard this guards against: a save deletes every turn file its head does not list,
    # and fails outright on a listed turn that is neither dirty nor on disk.
    write = function_body(storage, 'private func writeThread(_ snapshot: ThreadSave) -> Bool')
    if write is None:
        failures.append('could not extract DiskWriter.writeThread(_:); update the extraction marker')
        return
    if 'let live = Set(index.map' not in write or 'existing.subtracting(live)' not in write:
        failures.append('could not locate the unlisted-turn pruning in DiskWriter.writeThread(_:); update the markers')
    if not re.search(r'else\s+if\s+!existing\.contains\(name\)\s*\{\s*throw\b', write):
        failures.append('could not locate the missing-turn-file failure in DiskWriter.writeThread(_:); update the markers')


def condition_before(body, statement):
    """The condition of the `if <condition> {` that opens right before `statement`."""
    match = re.search(r'\bif\s+([^{}\n]+?)\s*\{\s*' + statement, body)
    return match.group(1) if match else None


def check_runtime(runtime, failures):
    load = function_body(runtime, '    init(threadID: UUID, app: AppModel)')
    if load is None:
        failures.append('could not extract ThreadRuntime.init(threadID:app:); update the extraction marker')
    else:
        release = re.search(
            r'if\s+decoded\s*==\s*nil\s*\{\s*keptAt\s*=\s*Storage\.setAside\(\s*threadID\s*,\s*moving:\s*true\s*\)\s*\}'
            r'\s*else\s*\{\s*DiskWriter\.shared\.releaseHold\(\s*threadID\s*\)\s*\}',
            load,
        )
        if release is None:
            failures.append(
                'ThreadRuntime.init must release any hold via DiskWriter.shared.releaseHold(threadID) '
                'when decoded != nil in the history load'
            )
        aside = load.find('keptAt = Storage.setAside(threadID, moving: false)')
        complete = load.find('completeHistoryLoad(unreadable: keptAt, partly: true)')
        remaining = re.search(r'let\s+remaining\s*=\s*\(recent\.turnIndex\s*\?\?\s*\[\]\)\.filter', load)
        if aside < 0 or complete < 0 or aside > complete or remaining is None:
            failures.append(
                'could not locate let remaining, keptAt = Storage.setAside(threadID, moving: false) and '
                'completeHistoryLoad(unreadable: keptAt, partly: true) in ThreadRuntime.init; update the markers'
            )
        else:
            between = load[aside:complete]
            keep = re.search(r'if\s+keptAt\s*==\s*nil\s*\{[^{}]*\bkeepUnreadTurns\(([^{}\n]*)\)', between)
            if keep is None or not re.search(r'\bremaining\b', keep.group(1)):
                failures.append(
                    'ThreadRuntime.init must keep the unread references (remaining) when Storage.setAside returns nil, '
                    'before completeHistoryLoad(unreadable: keptAt, partly: true)'
                )

    if not re.search(r'(?m)^\s*(?:@ObservationIgnored\s+)?var\s+historyUnreadTurns\s*:\s*\[ThreadTurnReference\]\s*=\s*\[\]\s*$', runtime):
        failures.append('ThreadRuntime must store the unread references in var historyUnreadTurns: [ThreadTurnReference] = []')

    complete_body = function_body(runtime, 'private func completeHistoryLoad(')
    if complete_body is None:
        failures.append('could not extract ThreadRuntime.completeHistoryLoad(); update the extraction marker')
        return
    if not re.search(
        r'if\s+let\s+message\s*=\s*Self\.historyUnreadableNotice\(\s*keptAt:\s*keptAt\s*,\s*partly:\s*partly\s*,'
        r'\s*held:\s*historyHeld\s*\)\s*,\s*!historyNoticeShown\(\s*message\s*\)\s*\{\s*'
        r'append\(\s*TimelineItem\([^\n]*Notice\(\s*level:\s*\.warning\s*,\s*message:\s*message\s*\)',
        complete_body,
    ):
        failures.append(
            'completeHistoryLoad() must append historyUnreadableNotice(keptAt: keptAt, partly: partly, held: historyHeld) '
            'as a .warning notice only when !historyNoticeShown(message)'
        )
    control = condition_before(complete_body, r'controlHistoryUnreadable\s*=\s*true')
    if control is None:
        failures.append('could not locate controlHistoryUnreadable = true in completeHistoryLoad(); update the markers')
    elif not all(re.search(term, control) for term in (r'keptAt\s*!=\s*nil', r'\bpartly\b', r'\bhistoryHeld\b')):
        failures.append(
            'completeHistoryLoad() must set controlHistoryUnreadable when keptAt != nil, partly or historyHeld: '
            'local control must refuse a held chat, whose saves never reach the disk'
        )
    started = condition_before(complete_body, r'app\?\.updateThread\(threadID\)\s*\{\s*\$0\.hasStartedTurn\s*=\s*true')
    if started is None:
        failures.append('could not locate hasStartedTurn = true in completeHistoryLoad(); update the markers')
    elif not all(re.search(term, started) for term in (r'keptAt\s*!=\s*nil', r'\bhistoryHeld\b')):
        failures.append(
            'completeHistoryLoad() must mark a held chat as started, as it does one whose files were kept aside: '
            'it had a history, so it is no new chat'
        )


def check_history_guard(guard, failures):
    on_disk = function_body(guard, 'nonisolated static func unreadTurnsOnDisk(')
    if on_disk is None:
        failures.append('ThreadRuntime+HistoryGuard.swift is missing nonisolated static func unreadTurnsOnDisk(')
    elif not re.search(r'\.filter\s*\{[^{}]*FileManager\.default\.fileExists\(atPath:\s*Storage\.turnURL\(\s*threadID\s*,\s*\$0\.id\s*\)\.path\s*\)', on_disk):
        failures.append(
            'unreadTurnsOnDisk must keep, in order, the references whose turn files exist: '
            'a listed turn with no file fails every save'
        )

    notice = function_body(guard, 'static func historyUnreadableNotice(')
    if notice is None:
        failures.append('ThreadRuntime+HistoryGuard.swift is missing static func historyUnreadableNotice(')
        return
    kept = re.search(r'if\s+let\s+keptAt\s*\{', notice)
    left = re.search(r'Chrome\.localized\(\s*"' + re.escape(LEFT_IN_PLACE) + r'"\s*\)', notice)
    if kept is None or left is None:
        failures.append(f'historyUnreadableNotice must say {LEFT_IN_PLACE!r} when nothing could be copied aside')
        return
    kept_block = function_body(notice[kept.start():], 'if')
    if kept_block is None:
        failures.append('could not extract the if let keptAt block in historyUnreadableNotice; update the markers')
        return
    for kept_message in (
        "Older parts of this chat couldn't be read. Tivano kept the files in %@.",
        "This chat's history couldn't be read. Tivano kept the files in %@.",
    ):
        if kept_message not in kept_block:
            failures.append(f'historyUnreadableNotice must keep {kept_message!r} for a copy that succeeded')
    # The nil path follows the if-let block; the code that gives the message must test partly.
    kept_end = kept.start() + len(kept_block)
    gate = re.sub(r'//[^\n]*', '', notice[kept_end:left.start()])
    if left.start() < kept_end or not re.search(r'\bpartly\b', gate):
        failures.append(
            f'historyUnreadableNotice must give {LEFT_IN_PLACE!r} only when the copy failed '
            '(keptAt is nil) and only older turns were unread (partly)'
        )


def check_context_refs(context_refs, failures):
    body = function_body(context_refs, '    func buildReferencedThreadsContext(')
    if body is None:
        failures.append('could not extract ThreadRuntime.buildReferencedThreadsContext; update the extraction marker')
        return
    if not re.search(
        r'Storage\.readDocument\(\s*targetID\s*\)\?\.document\s*\?\?\s*Storage\.readRecentDocument\(\s*targetID\s*\)\?\.document',
        body,
    ):
        failures.append(
            'ThreadRuntime+ContextRefs.swift must fall back to Storage.readRecentDocument(targetID)?.document '
            'when Storage.readDocument(targetID)?.document returns nil'
        )


# Leaves of the app layer the fixtures need. ThreadRuntime keeps only what
# ThreadRuntime+HistoryGuard.swift and the extracted snapshotForSave use; the runtime's
# install, revert and save plumbing are played by the harness.
RUNTIME_STUB = r'''
import Foundation

enum Chrome {
    static func localized(_ key: String) -> String { key }
}

@MainActor
final class TimelineEntry {
    let id: String
    let turnID: UUID?
    var item: TimelineItem

    init(_ item: TimelineItem) {
        id = item.id
        turnID = item.turnID
        self.item = item
    }
}

@MainActor
final class ThreadRuntime {
    let threadID: UUID
    var entries: [TimelineEntry] = []
    var turns: [TurnRecord] = []
    var usage: ContextUsage?
    var continuation: ThreadContinuation?
    var forwardedContinuation: ThreadContinuation?
    var followUps: [FollowUpPrompt] = []
    var hydraMerges: [HydraMergeRecord] = []
    var threadCue: ThreadCue?
    var currentTurnID: UUID?
    var finishingTurnID: UUID?
    var saveRevision = 0
    var turnRevisions: [UUID: UInt64] = [:]
    var savedTurnRevisions: [UUID: UInt64] = [:]
    var nextTurnRevision: UInt64 = 0
    var itemPositions: [String: Double] = [:]
    var historyUnreadTurns: [ThreadTurnReference] = []

    init(threadID: UUID) {
        self.threadID = threadID
    }

    func flushDeltas(scheduleSave: Bool = true) {}

    func updateItemPositionsIfNeeded() {}

    func markTurnDirty(_ id: UUID?) {
        saveRevision += 1
        guard let id else { return }
        nextTurnRevision &+= 1
        turnRevisions[id] = nextTurnRevision
    }

/* SNAPSHOT_FOR_SAVE */
}
'''


HARNESS = r'''
import Foundation
import Synchronization

struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw CheckError(message()) }
}

/// The physical path of an existing folder. Foundation's standardized paths drop a leading
/// `/private` for some temporary folders and not for others, so they cannot be compared.
func physicalPath(_ url: URL) throws -> String {
    guard let resolved = realpath(url.path, nil) else {
        throw CheckError("could not resolve \(url.path): \(String(cString: strerror(errno)))")
    }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Refuses to run unless Storage.root is the storage of this check's own replay folder.
func isolatedStorage() throws {
    guard let replay = CaptureRun.replayDirectory else {
        throw CheckError("no --control-replay folder: refusing to touch the real library")
    }
    let folder = try physicalPath(replay)
    guard folder.hasPrefix("/"), folder.contains("/tivano-history-partial-load-") else {
        throw CheckError("the replay folder is not this check's temporary folder: \(folder)")
    }
    // Storage makes its threads folder, and the storage root with it, on first use; under a
    // control replay both sit inside the replay folder checked above.
    let threadsDirectory = Storage.threadsDirectory
    let root = try physicalPath(Storage.root)
    guard root.hasPrefix(folder + "/") else {
        throw CheckError("Storage.root \(root) is outside the replay folder \(folder)")
    }
    let threads = try physicalPath(threadsDirectory)
    guard threads.hasPrefix(root + "/") else {
        throw CheckError("the threads folder \(threads) is outside Storage.root \(root)")
    }
}

/// A finished turn with a question and a reply, placed after the turns before it.
func storedTurn(_ id: UUID, index: Int) -> StoredTurn {
    let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 60)
    let question = TimelineItem(id: "question-" + id.uuidString, turnID: id, date: date,
                                content: .user(UserMessage(text: "question \(index)")))
    let reply = TimelineItem(id: "reply-" + id.uuidString, turnID: id, date: date.addingTimeInterval(1),
                             content: .assistant(AssistantMessage(text: "reply \(index)")))
    var record = TurnRecord(id: id, index: index, status: .completed)
    record.startedAt = date
    record.completedAt = date.addingTimeInterval(2)
    record.userItemID = question.id
    return StoredTurn(turn: record, items: [question, reply],
                      itemPositions: [question.id: Double(index * 2 + 1), reply.id: Double(index * 2 + 2)])
}

/// Turn references as a head stores them, built from JSON so the fixture pins the stored key:
/// `"unread": true` where asked, no key otherwise.
func references(_ turns: [(id: UUID, unread: Bool)]) throws -> [ThreadTurnReference] {
    let objects: [[String: Any]] = turns.map { turn in
        var object: [String: Any] = ["id": turn.id.uuidString, "revision": 1]
        if turn.unread { object["unread"] = true }
        return object
    }
    return try JSONDecoder.storage.decode([ThreadTurnReference].self, from: JSONSerialization.data(withJSONObject: objects))
}

func listed(_ ids: [UUID], unread: Bool = false) throws -> [ThreadTurnReference] {
    try references(ids.map { (id: $0, unread: unread) })
}

func head(_ thread: UUID, _ index: [ThreadTurnReference]) -> ThreadDocument {
    var document = ThreadDocument(threadID: thread)
    document.turnIndex = index
    document.itemPositions = [:]
    return document
}

func save(_ document: ThreadDocument, _ dirty: [UUID: StoredTurn] = [:]) -> Bool {
    DiskWriter.shared.writeThreadSynchronously(ThreadSave(head: document, dirtyTurns: dirty))
}

func writeError(_ thread: UUID) -> String {
    DiskWriter.shared.lastWriteError(of: Storage.threadURL(thread)) ?? "no error recorded"
}

/// A turn file that will never decode, as damage leaves one.
func writeCorruptTurn(_ thread: UUID, _ turn: UUID) throws {
    try FileManager.default.createDirectory(at: Storage.turnsURL(thread), withIntermediateDirectories: true)
    try Data("{\"revisions\": {\"1\": [truncated".utf8).write(to: Storage.turnURL(thread, turn))
}

func turnFile(_ id: UUID) -> String { "turns/" + id.uuidString + ".json" }

/// Every file of a thread with its bytes: "head", and "turns/<turn>.json" for each turn file.
func files(of thread: UUID) throws -> [String: Data] {
    let manager = FileManager.default
    var result: [String: Data] = [:]
    let headURL = Storage.threadURL(thread)
    if manager.fileExists(atPath: headURL.path) { result["head"] = try Data(contentsOf: headURL) }
    let turns = Storage.turnsURL(thread)
    if manager.fileExists(atPath: turns.path) {
        for name in try manager.contentsOfDirectory(atPath: turns.path) {
            result["turns/" + name] = try Data(contentsOf: turns.appendingPathComponent(name))
        }
    }
    return result
}

func changes(_ before: [String: Data], _ after: [String: Data]) -> String {
    Set(before.keys).union(after.keys).sorted().compactMap { name -> String? in
        if before[name] == after[name] { return nil }
        if before[name] == nil { return name + " added" }
        if after[name] == nil { return name + " removed" }
        return name + " rewritten"
    }.joined(separator: ", ")
}

/// The stored head's index as "<turn>:unread" or "<turn>:listed", read from the bytes on disk.
func storedIndex(_ thread: UUID) throws -> [String] {
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: Storage.threadURL(thread)))
    guard let stored = object as? [String: Any], let index = stored["turnIndex"] as? [[String: Any]] else {
        throw CheckError("the stored head has no turnIndex")
    }
    return index.map { entry in
        let id = entry["id"] as? String ?? "?"
        guard let flag = entry["unread"] else { return id + ":listed" }
        return id + ((flag as? Bool) == true ? ":unread" : ":unexpected \(flag)")
    }
}

func described(_ ids: [UUID], _ state: String) -> [String] {
    ids.map { $0.uuidString + ":" + state }
}

/// Eight turns whose two oldest would not read: their files are corrupt, and the head lists
/// them first, flagged unread when `flagged`, as a load that could not copy them aside saves
/// them. A revert then leaves three of the six that read, and its save prunes the rest.
func seedRevertedChat(flagged: Bool) throws -> (thread: UUID, unread: [UUID], left: [UUID], corrupt: [String: Data]) {
    let thread = UUID()
    let unread = [UUID(), UUID()]
    let readable = (0..<6).map { _ in UUID() }
    for id in unread { try writeCorruptTurn(thread, id) }
    let corrupt = try files(of: thread)
    var dirty: [UUID: StoredTurn] = [:]
    for (offset, id) in readable.enumerated() { dirty[id] = storedTurn(id, index: offset + 2) }
    let eight = try listed(unread, unread: flagged) + listed(readable)
    try require(save(head(thread, eight), dirty), "seeding the eight-turn chat failed: \(writeError(thread))")
    let left = Array(readable.prefix(3))
    let five = try listed(unread, unread: flagged) + listed(left)
    try require(save(head(thread, five)), "saving the reverted chat failed: \(writeError(thread))")
    return (thread, unread, left, corrupt)
}

/// A chat whose newest turn will not read, so its recent read fails; its two older turns read.
func seedUnreadableChat() throws -> UUID {
    let thread = UUID()
    let readable = [UUID(), UUID()]
    let broken = UUID()
    var dirty: [UUID: StoredTurn] = [:]
    for (offset, id) in readable.enumerated() { dirty[id] = storedTurn(id, index: offset) }
    try require(save(head(thread, try listed(readable)), dirty), "seeding the unreadable chat failed: \(writeError(thread))")
    try writeCorruptTurn(thread, broken)
    try require(save(head(thread, try listed(readable + [broken]))), "listing the broken turn failed: \(writeError(thread))")
    try require(Storage.readRecentDocument(thread) == nil, "the broken turn read; the fixture no longer fails the recent read")
    return thread
}

/// Makes `Unreadable` under threads/ a file, so no set-aside folder can be made there.
func blockSetAside() throws {
    try Data("not a folder".utf8).write(to: Storage.threadsDirectory.appendingPathComponent("Unreadable"))
}

/// What the runtime saves after a failed load installed an empty document: its notice, no turns.
func emptyHeadWithNotice(_ thread: UUID) -> ThreadSave {
    var document = ThreadDocument(threadID: thread)
    let notice = TimelineItem(id: "notice", turnID: nil, content: .notice(Notice(level: .warning, message: "notice")))
    document.turnIndex = []
    document.items = [notice]
    document.itemPositions = [notice.id: 1]
    return ThreadSave(head: document, dirtyTurns: [:])
}

final class Completion: @unchecked Sendable {
    private let state = Mutex<Bool?>(nil)
    private let signal = DispatchSemaphore(value: 0)

    func finish(_ success: Bool) {
        state.withLock { $0 = success }
        signal.signal()
    }

    /// The reported result, or nil when none came within 30 seconds.
    func wait() -> Bool? {
        guard signal.wait(timeout: .now() + 30) == .success else { return nil }
        return state.withLock { $0 }
    }
}

// (i) A recent read takes its window over the turns not flagged unread.
@MainActor func recentSkipsUnread() throws {
    let chat = try seedRevertedChat(flagged: true)
    let stored = try files(of: chat.thread)
    try require(Set(stored.keys) == Set(["head"] + (chat.unread + chat.left).map(turnFile)),
                "the revert's save kept or pruned the wrong turn files: \(stored.keys.sorted())")
    for (name, bytes) in chat.corrupt {
        try require(stored[name] == bytes, "the revert's save rewrote the unread turn file \(name)")
    }
    guard let recent = Storage.readRecentDocument(chat.thread)?.document else {
        throw CheckError("readRecentDocument failed: the two unread turns counted toward the recent window, so a chat whose three newest turns read would be moved aside whole")
    }
    try require(recent.turns.map(\.id) == chat.left, "readRecentDocument must return the three readable turns, got \(recent.turns.map(\.id))")
    let rows = chat.left.flatMap { ["question-" + $0.uuidString, "reply-" + $0.uuidString] }
    try require(recent.items.map(\.id) == rows, "readRecentDocument must return the three turns' rows in order, got \(recent.items.map(\.id))")
    try require((recent.turnIndex ?? []).map(\.id) == chat.unread + chat.left,
                "the unread turns must stay listed first, so the runtime's remaining list still asks for them")
    let flags = try storedIndex(chat.thread)
    try require(flags == described(chat.unread, "unread") + described(chat.left, "listed"),
                "the stored head must write unread: true on the two unread turns and on no other: \(flags)")
    let loaded = Set(recent.turns.map(\.id))
    let remaining = (recent.turnIndex ?? []).filter { !loaded.contains($0.id) }
    try require(remaining.map(\.id) == chat.unread, "the runtime's remaining list must be the two unread turns, got \(remaining.map(\.id))")
    try require(Storage.readTurns(chat.thread, references: remaining) == nil, "the corrupt unread turns read; the fixture no longer models them")
    print("PASS [recent_skips_unread]: the recent read returned the 3 readable turns and kept the 2 unread ones listed first")
}

// (ii) Control: without the flags, the same index fails the recent read.
@MainActor func recentWithoutFlags() throws {
    let chat = try seedRevertedChat(flagged: false)
    let flags = try storedIndex(chat.thread)
    try require(flags == described(chat.unread + chat.left, "listed"), "a head without the flag must not write it: \(flags)")
    try require(Storage.readRecentDocument(chat.thread) == nil,
                "without the unread flags the recent read must still fail; the corrupt turns no longer fall in its window, so recent_skips_unread proves nothing")
    print("PASS [recent_without_flags]: the same index without the flags still fails the recent read")
}

// (iii) A chat whose history would neither read nor move aside: no save, queued save or
// delete touches its files.
@MainActor func heldThread() throws {
    let thread = try seedUnreadableChat()
    try blockSetAside()
    try require(Storage.setAside(thread, moving: true) == nil, "moving the chat aside succeeded; the fixture no longer models a failed move")
    let before = try files(of: thread)
    try require(before.count == 4, "the fixture must leave the head and three turn files, found \(before.keys.sorted())")
    let empty = emptyHeadWithNotice(thread)
    let saved = DiskWriter.shared.writeThreadSynchronously(empty)
    let afterSave = try files(of: thread)
    try require(afterSave == before, "a save of the held chat rewrote its head or pruned its turns: \(changes(before, afterSave))")
    try require(saved, "a save of the held chat must report success: a failure brings the save banner, retries that never succeed and a quit that will not finish")
    let completion = Completion()
    DiskWriter.shared.writeThread(empty) { completion.finish($0) }
    let queued = completion.wait()
    try require(queued != nil, "a queued save of the held chat never completed")
    try require(queued == true, "a queued save of the held chat must report success")
    let afterQueued = try files(of: thread)
    try require(afterQueued == before, "a queued save of the held chat rewrote or pruned its files: \(changes(before, afterQueued))")
    Storage.deleteDocuments([thread])
    let afterDelete = try files(of: thread)
    try require(afterDelete == before, "deleting the held chat removed its files: \(changes(before, afterDelete))")
    print("PASS [held_thread]: saves, a queued save and a delete left the held chat's head and 3 turn files byte-identical")
}

// (iv) Control: a chat that is not held still writes, prunes and deletes, beside one that is.
@MainActor func unheldPrunes() throws {
    let held = try seedUnreadableChat()
    try blockSetAside()
    try require(Storage.setAside(held, moving: true) == nil, "moving the unreadable chat aside succeeded; the fixture no longer models a failed move")
    let heldFiles = try files(of: held)
    let thread = UUID()
    let turns = [UUID(), UUID(), UUID()]
    var dirty: [UUID: StoredTurn] = [:]
    for (offset, id) in turns.enumerated() { dirty[id] = storedTurn(id, index: offset) }
    try require(save(head(thread, try listed(turns)), dirty), "seeding a chat that reads failed: \(writeError(thread))")
    let seeded = try files(of: thread)
    try require(Set(seeded.keys) == Set(["head"] + turns.map(turnFile)), "seeding wrote \(seeded.keys.sorted())")
    let kept = Array(turns.prefix(2))
    try require(save(head(thread, try listed(kept))), "a save of a chat that is not held failed: \(writeError(thread))")
    let after = try files(of: thread)
    try require(Set(after.keys) == Set(["head"] + kept.map(turnFile)),
                "a save of a chat that is not held must prune the turn its head no longer lists, left \(after.keys.sorted()): the hold must cover only its own chat")
    try require(after["head"] != seeded["head"], "a save of a chat that is not held did not rewrite its head")
    try require(Storage.readRecentDocument(thread)?.document.turns.map(\.id) == kept, "the chat that is not held did not read back its two turns")
    Storage.deleteDocuments([thread])
    let deleted = try files(of: thread)
    try require(deleted.isEmpty, "deleting a chat that is not held left \(deleted.keys.sorted())")
    let heldAfter = try files(of: held)
    try require(heldAfter == heldFiles, "the held chat's files changed: \(changes(heldFiles, heldAfter))")
    print("PASS [unheld_prunes]: a chat that is not held pruned its unlisted turn and was deleted, beside a held one")
}

// Replaces the old source assertion on snapshotForSave: the turns a load could neither read
// nor copy aside are saved first and flagged, their files survive the save, and the next open
// reads the chat.
@MainActor func saveKeepsUnread() throws {
    let thread = UUID()
    let older = [UUID(), UUID()]
    let gone = UUID()
    let newer = (0..<6).map { _ in UUID() }
    for id in older { try writeCorruptTurn(thread, id) }
    let corrupt = try files(of: thread)
    var dirty: [UUID: StoredTurn] = [gone: storedTurn(gone, index: 2)]
    for (offset, id) in newer.enumerated() { dirty[id] = storedTurn(id, index: offset + 3) }
    try require(save(head(thread, try listed(older + [gone] + newer)), dirty), "seeding the nine-turn chat failed: \(writeError(thread))")
    try FileManager.default.removeItem(at: Storage.turnURL(thread, gone))

    // ThreadRuntime.init: the recent read, then the older turns, which fail, and no copy aside.
    guard let recent = Storage.readRecentDocument(thread)?.document else {
        throw CheckError("the six newest turns did not read; the fixture is broken")
    }
    try require(recent.turns.map(\.id) == newer, "the first open must read the six newest turns, got \(recent.turns.map(\.id))")
    let runtime = ThreadRuntime(threadID: thread)
    runtime.turns = recent.turns
    runtime.entries = recent.items.map { TimelineEntry($0) }
    runtime.itemPositions = recent.itemPositions ?? [:]
    for reference in recent.turnIndex ?? [] {
        runtime.savedTurnRevisions[reference.id] = reference.revision
        runtime.turnRevisions[reference.id] = reference.revision
        runtime.nextTurnRevision = max(runtime.nextTurnRevision, reference.revision)
    }
    let loaded = Set(recent.turns.map(\.id))
    let remaining = (recent.turnIndex ?? []).filter { !loaded.contains($0.id) }
    try require(remaining.map(\.id) == older + [gone], "the remaining list must be the three older turns, got \(remaining.map(\.id))")
    try require(Storage.readTurns(thread, references: remaining) == nil, "the older turns read; the fixture no longer fails them")
    runtime.keepUnreadTurns(ThreadRuntime.unreadTurnsOnDisk(thread, remaining))

    // The user reverts the three newest turns, and the chat saves.
    let reverted = Set(newer.suffix(3))
    runtime.turns.removeAll { reverted.contains($0.id) }
    runtime.entries.removeAll { entry in entry.turnID.map { reverted.contains($0) } ?? false }
    let left = Array(newer.prefix(3))
    let snapshot = runtime.snapshotForSave()
    try require((snapshot.head.turnIndex ?? []).map(\.id) == older + left,
                "snapshotForSave must list the kept unread turns first, in order, then the turns in the timeline; got \((snapshot.head.turnIndex ?? []).map(\.id))")
    try require(snapshot.dirtyTurns.isEmpty, "the save rewrote turns that did not change: \(snapshot.dirtyTurns.keys.sorted { $0.uuidString < $1.uuidString })")
    try require(DiskWriter.shared.writeThreadSynchronously(snapshot), "the save failed: \(writeError(thread))")
    let stored = try files(of: thread)
    try require(Set(stored.keys) == Set(["head"] + (older + left).map(turnFile)), "the save kept or pruned the wrong turn files: \(stored.keys.sorted())")
    for (name, bytes) in corrupt {
        try require(stored[name] == bytes, "the save rewrote or pruned the unread turn file \(name)")
    }
    let flags = try storedIndex(thread)
    try require(flags == described(older, "unread") + described(left, "listed"),
                "the save must write unread: true on the kept turns and on no other: \(flags)")

    // The next open: the recent read leaves the unread turns to the older-turn read.
    guard let reopened = Storage.readRecentDocument(thread)?.document else {
        throw CheckError("the next open's recent read failed on the kept unread turns, so the chat would be moved aside whole")
    }
    try require(reopened.turns.map(\.id) == left, "the next open must read the three turns left, got \(reopened.turns.map(\.id))")
    try require((reopened.turnIndex ?? []).map(\.id) == older + left, "the next open must still list the unread turns first")
    print("PASS [save_keeps_unread]: the save listed the 2 unread turns first and flagged, kept their files, and the next open read the 3 left")
}

// The notice a load leaves, and the hold it reflects: only a failed move with files in place holds.
@MainActor func heldNotice() throws {
    let held = "This chat's history couldn't be read or moved aside. Tivano left the files where they are and won't save changes to this chat."
    let leftInPlace = "Older parts of this chat couldn't be read. Tivano left the files where they are."
    let folder = URL(fileURLWithPath: "/fixture/Unreadable/kept", isDirectory: true)
    let expectations: [(URL?, Bool, Bool, String?)] = [
        (nil, false, true, held), (nil, true, true, held), (folder, false, true, held), (folder, true, true, held),
        (nil, false, false, nil), (nil, true, false, leftInPlace),
        (folder, true, false, "Older parts of this chat couldn't be read. Tivano kept the files in \(folder.path)."),
        (folder, false, false, "This chat's history couldn't be read. Tivano kept the files in \(folder.path)."),
    ]
    for (keptAt, partly, isHeld, expected) in expectations {
        let notice = ThreadRuntime.historyUnreadableNotice(keptAt: keptAt, partly: partly, held: isHeld)
        try require(notice == expected,
                    "historyUnreadableNotice(keptAt: \(keptAt?.path ?? "nil"), partly: \(partly), held: \(isHeld)) gave \(notice ?? "nil"), expected \(expected ?? "nil")")
    }

    let unreadable = try seedUnreadableChat()
    let copied = try seedUnreadableChat()
    let nothing = UUID()
    try blockSetAside()
    try require(Storage.setAside(copied, moving: false) == nil, "copying the chat aside succeeded; the fixture no longer models a failed copy")
    try require(Storage.setAside(nothing, moving: true) == nil, "a chat with nothing on disk was set aside")
    try require(Storage.setAside(unreadable, moving: true) == nil, "moving the chat aside succeeded; the fixture no longer models a failed move")
    try require(ThreadRuntime(threadID: unreadable).historyHeld, "a move aside that failed with the files in place must hold the chat")
    try require(!ThreadRuntime(threadID: copied).historyHeld, "a failed copy aside must not hold the chat: its unread turns stay listed instead")
    try require(!ThreadRuntime(threadID: nothing).historyHeld, "a chat with nothing on disk must not be held: its first save writes it")
    var first = ThreadDocument(threadID: nothing)
    first.turnIndex = []
    try require(save(first), "the first save of a chat with nothing on disk failed: \(writeError(nothing))")
    try require(FileManager.default.fileExists(atPath: Storage.threadURL(nothing).path), "the first save of a chat with nothing on disk wrote nothing")
    print("PASS [held_notice]: the held notice wins over the others, and only a failed move with files in place holds a chat")
}

// (v) A held thread is released by a later successful move-aside, and a save afterwards writes.
@MainActor func heldReleased() throws {
    let manager = FileManager.default
    let thread = try seedUnreadableChat()
    let original = try files(of: thread)
    let blocker = Storage.threadsDirectory.appendingPathComponent("Unreadable")
    try blockSetAside()
    try require(Storage.setAside(thread, moving: true) == nil, "moving the chat aside succeeded; the fixture no longer models a failed move")
    try require(DiskWriter.shared.isHolding(thread), "a failed move aside must hold the chat")
    try require(DiskWriter.shared.writeThreadSynchronously(emptyHeadWithNotice(thread)), "a save of the held chat must report success")
    try require(try files(of: thread) == original, "a save while held changed the files")

    try manager.removeItem(at: blocker)
    guard let folder = Storage.setAside(thread, moving: true) else {
        throw CheckError("a later move aside failed after unblocking Unreadable")
    }
    try require(!DiskWriter.shared.isHolding(thread), "a successful move aside must release the hold")
    try require(!ThreadRuntime(threadID: thread).historyHeld, "historyHeld must clear once the hold is released")
    try require(try files(of: thread).isEmpty, "threads/ still had files after a successful move aside")
    try require(manager.fileExists(atPath: folder.appendingPathComponent(Storage.threadURL(thread).lastPathComponent).path),
                "head was not moved into the set-aside folder")
    try require(manager.fileExists(atPath: folder.appendingPathComponent(Storage.turnsURL(thread).lastPathComponent).path),
                "turns directory was not moved into the set-aside folder")

    let freshTurn = UUID()
    let fresh = storedTurn(freshTurn, index: 0)
    try require(save(head(thread, try listed([freshTurn])), [freshTurn: fresh]),
                "saving after release failed: \(writeError(thread))")
    let written = try files(of: thread)
    try require(Set(written.keys) == Set(["head", turnFile(freshTurn)]),
                "saving after release wrote \(written.keys.sorted()), expected head and the fresh turn")
    try require(Storage.readRecentDocument(thread)?.document.turns.map(\.id) == [freshTurn],
                "fresh history saved after release did not read back")
    print("PASS [held_released]: a later successful move aside released the hold and a following save wrote fresh history")
}

// (vi) Partial move rollback: when the second item cannot move, the head moves back,
// no new empty Unreadable folder remains, and the thread is held.
@MainActor func partialMoveRollback() throws {
    let manager = FileManager.default
    let thread = try seedUnreadableChat()
    let before = try files(of: thread)
    let turnsPath = Storage.turnsURL(thread).path
    try manager.setAttributes([.immutable: true], ofItemAtPath: turnsPath)
    defer {
        try? manager.setAttributes([.immutable: false], ofItemAtPath: turnsPath)
    }

    try require(Storage.setAside(thread, moving: true) == nil,
                "moving the chat aside succeeded with an immutable turns directory; the fixture no longer models a partial move failure")
    let after = try files(of: thread)
    try require(after == before, "partial move rollback left changed files in threads/: \(changes(before, after))")
    let unreadable = Storage.threadsDirectory.appendingPathComponent("Unreadable")
    if manager.fileExists(atPath: unreadable.path) {
        let entries = try manager.contentsOfDirectory(atPath: unreadable.path)
        try require(entries.isEmpty, "partial move rollback left folders in Unreadable/: \(entries)")
    }
    try require(DiskWriter.shared.isHolding(thread), "a failed partial move aside must hold the thread")
    try require(ThreadRuntime(threadID: thread).historyHeld, "historyHeld must be true after a failed partial move aside")
    print("PASS [partial_move_rollback]: a partial move failure moved the head back, removed its empty Unreadable folder and held the thread")
}

// (vii) Deleting a held thread moves its files into Unreadable/ and leaves nothing in threads/.
@MainActor func deleteHeldThread() throws {
    let manager = FileManager.default
    let thread = try seedUnreadableChat()
    let original = try files(of: thread)
    try require(original.count == 4, "the fixture must leave the head and three turn files, found \(original.keys.sorted())")
    let blocker = Storage.threadsDirectory.appendingPathComponent("Unreadable")
    try blockSetAside()
    try require(Storage.setAside(thread, moving: true) == nil, "moving the chat aside succeeded; the fixture no longer models a failed move")
    try require(DiskWriter.shared.isHolding(thread), "a failed move aside must hold the chat")
    try manager.removeItem(at: blocker)

    Storage.deleteDocuments([thread])
    let afterDelete = try files(of: thread)
    try require(afterDelete.isEmpty, "deleting a held chat left files in threads/: \(afterDelete.keys.sorted())")
    try require(!DiskWriter.shared.isHolding(thread), "deleting a held chat must release the hold once nothing remains in threads/")

    let unreadable = Storage.threadsDirectory.appendingPathComponent("Unreadable")
    let folders = try manager.contentsOfDirectory(atPath: unreadable.path).filter { $0.hasPrefix(thread.uuidString + " ") }
    try require(folders.count == 1, "expected one Unreadable folder for the deleted held chat, found \(folders)")
    let keptFolder = unreadable.appendingPathComponent(folders[0], isDirectory: true)
    var kept: [String: Data] = [:]
    let keptHead = keptFolder.appendingPathComponent(Storage.threadURL(thread).lastPathComponent)
    if manager.fileExists(atPath: keptHead.path) { kept["head"] = try Data(contentsOf: keptHead) }
    let keptTurns = keptFolder.appendingPathComponent(Storage.turnsURL(thread).lastPathComponent)
    if manager.fileExists(atPath: keptTurns.path) {
        for name in try manager.contentsOfDirectory(atPath: keptTurns.path) {
            kept["turns/" + name] = try Data(contentsOf: keptTurns.appendingPathComponent(name))
        }
    }
    try require(kept == original, "the deleted held chat's files in Unreadable/ did not match the originals: \(changes(original, kept))")
    print("PASS [delete_held_thread]: deleting a held chat moved its files into Unreadable/, cleared threads/ and released the hold")
}

// (viii) historyNoticeShown matches only when the last timeline entry is a notice with the same message.
@MainActor func historyNoticeShown() throws {
    let runtime = ThreadRuntime(threadID: UUID())
    let message = "Older parts of this chat couldn't be read. Tivano left the files where they are."
    try require(!runtime.historyNoticeShown(message), "an empty timeline must not report the notice as shown")

    let user = TimelineEntry(TimelineItem(id: "u1", turnID: UUID(), content: .user(UserMessage(text: "hello"))))
    runtime.entries = [user]
    try require(!runtime.historyNoticeShown(message), "a timeline ending with a user message must not report the notice as shown")

    let otherNotice = TimelineEntry(TimelineItem(id: "n1", turnID: nil, content: .notice(Notice(level: .warning, message: "Other warning"))))
    runtime.entries = [user, otherNotice]
    try require(!runtime.historyNoticeShown(message), "a different notice at the end must not suppress the history notice")

    let matchingNotice = TimelineEntry(TimelineItem(id: "n2", turnID: nil, content: .notice(Notice(level: .warning, message: message))))
    runtime.entries = [user, matchingNotice]
    try require(runtime.historyNoticeShown(message), "the same notice at the end of the timeline must be recognized as already shown")

    let laterUser = TimelineEntry(TimelineItem(id: "u2", turnID: UUID(), content: .user(UserMessage(text: "later"))))
    runtime.entries = [user, matchingNotice, laterUser]
    try require(!runtime.historyNoticeShown(message), "an earlier matching notice followed by another row must not count as the last entry")
    print("PASS [history_notice_shown]: historyNoticeShown matches only when the last timeline entry is a notice with the same message")
}

@main
struct HistoryPartialLoadHarness {
    @MainActor
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            fputs("usage: history-partial-load-checks <case> --control-replay <folder>\n", stderr)
            exit(2)
        }
        let name = arguments[1]
        do {
            try isolatedStorage()
            switch name {
            case "recent_skips_unread": try recentSkipsUnread()
            case "recent_without_flags": try recentWithoutFlags()
            case "held_thread": try heldThread()
            case "unheld_prunes": try unheldPrunes()
            case "save_keeps_unread": try saveKeepsUnread()
            case "held_notice": try heldNotice()
            case "held_released": try heldReleased()
            case "partial_move_rollback": try partialMoveRollback()
            case "delete_held_thread": try deleteHeldThread()
            case "history_notice_shown": try historyNoticeShown()
            default: throw CheckError("unknown case \(name)")
            }
        } catch {
            fputs("FAIL [\(name)]: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def extract_snapshot(runtime, failures):
    count = runtime.count(SNAPSHOT_MARKER)
    if count != 1:
        failures.append(f'expected one {SNAPSHOT_MARKER.strip()!r} in ThreadRuntime.swift, found {count}; update the extraction marker')
        return None
    body = function_body(runtime, SNAPSHOT_MARKER)
    if body is None:
        failures.append('could not extract ThreadRuntime.snapshotForSave(): no balanced body after the marker')
        return None
    return body.replace('private func snapshotForSave', 'func snapshotForSave', 1)


def toolchain(failures):
    if sys.platform != 'darwin':
        failures.append('the behavioral fixtures need macOS and xcrun swiftc')
        return None
    xcrun = shutil.which('xcrun')
    if xcrun is None:
        failures.append('xcrun is missing; the behavioral fixtures cannot compile')
        return None
    try:
        swiftc = subprocess.check_output([xcrun, '--find', 'swiftc'], text=True, timeout=60).strip()
        sdk = subprocess.check_output([xcrun, '--sdk', 'macosx', '--show-sdk-path'], text=True, timeout=60).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f'could not resolve swiftc and the macOS SDK: {error}')
        return None
    arch = platform.machine().strip()
    if not swiftc or not sdk or not arch:
        failures.append('could not resolve swiftc, the macOS SDK or the architecture')
        return None
    return swiftc, sdk, arch


def fixture_sources(failures):
    core = sorted(path for path in CORE.rglob('*.swift') if path.is_file())
    if not core:
        failures.append('found no Swift sources under Tivano/Core')
        return None
    missing = [path for path in (*STORE_SOURCES, HISTORY_GUARD) if not path.is_file()]
    if missing:
        failures.append('missing fixture sources: ' + ', '.join(str(path.relative_to(ROOT)) for path in missing))
        return None
    return [str(path) for path in (*core, *STORE_SOURCES, HISTORY_GUARD)]


def run_fixtures(runtime, failures):
    snapshot = extract_snapshot(runtime, failures) if runtime is not None else None
    tools = toolchain(failures)
    sources = fixture_sources(failures)
    if snapshot is None or tools is None or sources is None:
        failures.append('the behavioral fixtures did not run')
        return
    swiftc, sdk, arch = tools
    with tempfile.TemporaryDirectory(prefix=TEMP_PREFIX) as temporary:
        base = Path(temporary).resolve()
        build = base / 'build'
        module_cache = build / 'ModuleCache'
        module_cache.mkdir(parents=True)
        stub = build / 'RuntimeStub.swift'
        harness = build / 'Harness.swift'
        binary = build / 'history-partial-load-checks'
        stub.write_text(RUNTIME_STUB.replace('/* SNAPSHOT_FOR_SAVE */', snapshot), encoding='utf-8')
        harness.write_text(HARNESS, encoding='utf-8')
        environment = dict(os.environ, TMPDIR=str(build))
        command = [
            swiftc, '-parse-as-library', '-swift-version', '6',
            '-enable-upcoming-feature', 'InferIsolatedConformances',
            '-enable-upcoming-feature', 'NonisolatedNonsendingByDefault',
            '-D', 'DEBUG', '-sdk', sdk, '-target', f'{arch}-apple-macosx15.0',
            '-module-name', 'HistoryPartialLoadChecks', '-module-cache-path', str(module_cache),
            '-lsqlite3', '-j', '4', *sources, str(stub), str(harness), '-o', str(binary),
        ]
        try:
            compiled = subprocess.run(command, cwd=build, env=environment, capture_output=True, text=True,
                                      timeout=COMPILE_TIMEOUT)
        except subprocess.TimeoutExpired:
            failures.append(f'compiling the fixtures timed out after {COMPILE_TIMEOUT}s')
            return
        except OSError as error:
            failures.append(f'could not run swiftc: {error}')
            return
        if compiled.returncode != 0:
            output = (compiled.stdout + compiled.stderr).strip()
            failures.append(f'compiling the fixtures failed (exit {compiled.returncode}):\n{output}')
            return
        for case in CASES:
            folder = base / ('run-' + case)
            home = folder / 'home'
            home.mkdir(parents=True)
            # The harness resolves the replay folder's physical path before it touches Storage.
            (folder / 'replay').mkdir()
            case_environment = dict(environment, HOME=str(home), TMPDIR=str(folder))
            try:
                result = subprocess.run([str(binary), case, '--control-replay', str(folder / 'replay')],
                                        cwd=folder, env=case_environment, capture_output=True, text=True,
                                        timeout=CASE_TIMEOUT)
            except subprocess.TimeoutExpired:
                failures.append(f'{case}: timed out after {CASE_TIMEOUT}s')
                continue
            passed = f'PASS [{case}]'
            lines = [line for line in result.stdout.splitlines() if line.startswith(passed)]
            if result.returncode != 0 or not lines:
                detail = result.stderr.strip() or result.stdout.strip() or f'exit {result.returncode} without a PASS line'
                failures.append(f'{case}: {detail}')
            else:
                for line in lines:
                    print(line)


def main():
    failures = []
    runtime = read(THREAD_RUNTIME, failures)
    guard = read(HISTORY_GUARD, failures)
    context_refs = read(CONTEXT_REFS, failures)
    storage = read(STORAGE, failures)
    if storage is not None:
        check_storage(storage, failures)
    if runtime is not None:
        check_runtime(runtime, failures)
    if guard is not None:
        check_history_guard(guard, failures)
    if context_refs is not None:
        check_context_refs(context_refs, failures)
    run_fixtures(runtime, failures)

    if failures:
        for failure in failures:
            print(f'FAIL: {failure}', file=sys.stderr)
        return 1
    print('OK: unread turns stay listed and out of the recent window, and a chat that would neither read nor move aside is held, with a warning')
    return 0


if __name__ == '__main__':
    sys.exit(main())
