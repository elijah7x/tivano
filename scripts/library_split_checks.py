#!/usr/bin/env python3
"""Offline verification for Stage 2.1 hot/cold library split (library.json + library-cold.json).

Compiles real Storage.swift, LibraryPartitionStore.swift, ControlHistoryReader.swift,
ThreadSearchIndex.swift, DocumentPrefetch.swift, and Tivano/Core models into a temporary
binary and runs isolated scenarios under --control-replay without touching any real user
library. Also supports --rehearse-copy <external_copy_dir> for numeric parity rehearsal.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]

HARNESS_SWIFT = r'''
import Darwin
import Foundation

struct CheckError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw CheckError(message: message) }
}

struct FileStatSnapshot: Equatable {
    var inode: UInt64
    var mtime: Date
    var size: Int
}

func statSnapshot(of url: URL) throws -> FileStatSnapshot {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    try require(inode != 0, "Missing inode for \(url.lastPathComponent)")
    let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
    let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
    return FileStatSnapshot(inode: inode, mtime: mtime, size: size)
}

struct HotFileInspect: Decodable {
    var projects: [Project]
    var threads: [ChatThread]
    var writeGeneration: UInt64?
    var hasColdPartition: Bool?
}

struct ColdFileInspect: Decodable {
    var threads: [ChatThread]
    var writeGeneration: UInt64?
}

struct RawHotFile: Encodable {
    var projects: [Project]
    var threads: [ChatThread]
    var writeGeneration: UInt64
}

struct RawColdFile: Encodable {
    var threads: [ChatThread]
    var writeGeneration: UInt64
}

func inspectHot(at root: URL) throws -> HotFileInspect {
    let data = try Data(contentsOf: LibraryPartitionStore.hotURL(for: root))
    return try JSONDecoder.storage.decode(HotFileInspect.self, from: data)
}

func inspectCold(at root: URL) throws -> ColdFileInspect {
    let data = try Data(contentsOf: LibraryPartitionStore.coldURL(for: root))
    return try JSONDecoder.storage.decode(ColdFileInspect.self, from: data)
}

func makeSyntheticReleaseShapeLibrary() -> Library {
    let baseDate = Date(timeIntervalSince1970: 1_795_000_000)

    // 12 projects (~2.85 KB total)
    var projects: [Project] = []
    projects.reserveCapacity(12)
    for index in 0..<12 {
        var project = Project(
            name: String(format: "Workspace-%02d", index + 1),
            path: String(format: "/Users/synthetic/Developer/workspace-%02d", index + 1)
        )
        project.addedAt = baseDate.addingTimeInterval(Double(index * 3600))
        project.icon = index % 2 == 0 ? .symbol("hammer.fill") : .emoji("🛠")
        if index < 4 {
            project.scripts = [
                ProjectScript(name: "Build", command: "swift build", symbol: "play", runOnWorktreeCreate: false)
            ]
        }
        projects.append(project)
    }

    let helperSummaryBase = String(repeating: "Implemented targeted storage partition updates, verified crash ordering, and preserved attachment references across threads. ", count: 55)
    let helperTaskBase = String(repeating: "Implement and review isolated module changes in worktree checkout with full verification coverage. ", count: 3)
    let jobRequestBase = String(repeating: "Coordinate multi-head implementation, cross-check invariants, and integrate verified changes cleanly into dev. ", count: 16)

    func makeJobRecord(leadIndex: Int, jobIndex: Int, headIDs: [UUID]) -> HydraJobRecord {
        var job = HydraJobRecord()
        job.turnID = UUID()
        job.startedAt = baseDate.addingTimeInterval(Double(leadIndex * 600 + jobIndex * 60))
        job.finishedAt = job.startedAt.addingTimeInterval(45)
        job.request = "Job \(leadIndex)-\(jobIndex): " + jobRequestBase
        job.leadProvider = "claude"
        job.leadModel = "claude-opus-4-6"
        job.leadEffort = "high"
        job.headsProvider = "antigravity"
        job.headsModel = "gemini-3.8-flash"
        job.headsEffort = "medium"
        job.tilt = .active
        job.baseCommit = String(format: "%040x", leadIndex * 100 + jobIndex + 1)
        job.baseDirty = false
        job.rounds = 2
        job.leadBuilt = true
        job.ending = .completed
        job.merge = .merged
        job.heads = headIDs.enumerated().map { offset, headID in
            var head = HydraJobHeadRecord(headID: headID, name: "Head-\(offset + 1)")
            head.provider = "antigravity"
            head.model = "gemini-3.8-flash"
            head.effort = "medium"
            head.briefChars = 1400
            head.files = ["Tivano/Services/Store/File\(offset).swift", "scripts/check_\(offset).py"]
            head.status = .completed
            head.seconds = 32.5
            head.landedFiles = 2
            head.notes = HydraReportNotes(deviations: nil, unfinished: nil, uncertain: nil)
            head.followedReportFormat = true
            return head
        }
        return job
    }

    func makeHelper(
        index: Int,
        parent: ChatThread,
        project: Project,
        archived: Bool,
        jobID: UUID,
        extraSummaryChars: Int
    ) -> ChatThread {
        var helper = ChatThread(
            projectID: project.id,
            provider: index % 3 == 0 ? .pi : .antigravity,
            model: index % 3 == 0 ? "pi-default" : "gemini-3.8-flash",
            effort: "medium",
            runtimeMode: .supervised
        )
        helper.title = "Helper \(archived ? "Cold" : "Hot") #\(index)"
        helper.createdAt = parent.createdAt.addingTimeInterval(Double(index * 5))
        helper.updatedAt = helper.createdAt.addingTimeInterval(120)
        helper.hasStartedTurn = true
        helper.isArchived = archived
        helper.parentThreadID = parent.id
        helper.providerSessionID = "sess-helper-\(archived ? "c" : "h")-\(index)"
        helper.worktreePath = "\(project.path)/worktrees/helper-\(index)"
        helper.branch = "hydra/helper-\(index)"
        helper.lastStatus = .completed
        var info = HydraHeadInfo(
            index: index % 25,
            task: "Task #\(index): " + helperTaskBase,
            kind: .tivano,
            origin: .delegated
        )
        info.status = .completed
        info.summary = "Report #\(index): " + helperSummaryBase + String(repeating: "x", count: extraSummaryChars)
        info.activity = "Completed changes"
        info.toolCalls = 14
        info.tokens = 42_000
        info.startedAt = helper.createdAt
        info.finishedAt = helper.updatedAt
        info.targetCheckout = project.path
        info.jobID = jobID
        var landing = HydraLanding()
        landing.files = [
            HydraLanding.File(path: "Tivano/Services/Store/Storage.swift", additions: 42, deletions: 8),
            HydraLanding.File(path: "Tivano/App/AppModel.swift", additions: 12, deletions: 4),
        ]
        info.landing = landing
        info.reportNotes = HydraReportNotes(deviations: nil, unfinished: nil, uncertain: nil)
        helper.hydra = info
        return helper
    }

    var threads: [ChatThread] = []
    threads.reserveCapacity(1252)

    // 356 active threads: 28 leads with hydraJobs + 323 helpers with parentThreadID + 5 standalone active
    var activeLeads: [ChatThread] = []
    activeLeads.reserveCapacity(28)
    for index in 0..<28 {
        let project = projects[index % projects.count]
        var lead = ChatThread(
            projectID: project.id,
            provider: .claude,
            model: "claude-opus-4-6",
            effort: "high",
            runtimeMode: .supervised
        )
        lead.title = "Active Lead #\(index + 1)"
        lead.createdAt = baseDate.addingTimeInterval(Double(index * 1800))
        lead.updatedAt = lead.createdAt.addingTimeInterval(900)
        lead.hasStartedTurn = true
        lead.isArchived = false
        lead.providerSessionID = "sess-active-lead-\(index)"
        lead.branch = "dev"
        lead.lastStatus = .completed
        lead.hydraSpawnCount = 12
        activeLeads.append(lead)
    }

    var activeHelpers: [ChatThread] = []
    activeHelpers.reserveCapacity(323)
    var activeLeadHelperIDs: [UUID: [UUID]] = [:]
    for index in 0..<323 {
        let leadIndex = index % activeLeads.count
        let lead = activeLeads[leadIndex]
        let project = projects[leadIndex % projects.count]
        let helper = makeHelper(
            index: index,
            parent: lead,
            project: project,
            archived: false,
            jobID: UUID(),
            extraSummaryChars: 120
        )
        activeLeadHelperIDs[lead.id, default: []].append(helper.id)
        activeHelpers.append(helper)
    }
    for index in activeLeads.indices {
        let headIDs = activeLeadHelperIDs[activeLeads[index].id] ?? []
        let job1 = makeJobRecord(leadIndex: index, jobIndex: 0, headIDs: Array(headIDs.prefix(4)))
        let job2 = makeJobRecord(leadIndex: index, jobIndex: 1, headIDs: Array(headIDs.dropFirst(4).prefix(4)))
        activeLeads[index].hydraJobs = [job1, job2]
    }
    threads.append(contentsOf: activeLeads)
    threads.append(contentsOf: activeHelpers)
    for index in 0..<5 {
        var standalone = ChatThread(
            projectID: nil,
            provider: .claude,
            model: "claude-opus-4-6",
            effort: "medium",
            runtimeMode: .supervised
        )
        standalone.title = "Standalone Active #\(index + 1)"
        standalone.createdAt = baseDate.addingTimeInterval(Double(index * 900))
        standalone.updatedAt = standalone.createdAt.addingTimeInterval(300)
        standalone.hasStartedTurn = true
        standalone.isArchived = false
        threads.append(standalone)
    }

    // 896 archived threads: 96 archived leads with hydraJobs + 784 archived helpers with parentThreadID + 16 other archived
    var archivedLeads: [ChatThread] = []
    archivedLeads.reserveCapacity(96)
    for index in 0..<96 {
        let project = projects[index % projects.count]
        var lead = ChatThread(
            projectID: project.id,
            provider: .claude,
            model: "claude-opus-4-6",
            effort: "high",
            runtimeMode: .supervised
        )
        lead.title = "Archived Lead #\(index + 1)"
        lead.createdAt = baseDate.addingTimeInterval(Double(-(index + 1) * 3600))
        lead.updatedAt = lead.createdAt.addingTimeInterval(1200)
        lead.hasStartedTurn = true
        lead.isArchived = true
        lead.providerSessionID = "sess-archived-lead-\(index)"
        lead.branch = "archive-\(index)"
        lead.lastStatus = .completed
        lead.hydraSpawnCount = 8
        archivedLeads.append(lead)
    }

    var archivedHelpers: [ChatThread] = []
    archivedHelpers.reserveCapacity(784)
    var archivedLeadHelperIDs: [UUID: [UUID]] = [:]
    for index in 0..<784 {
        let leadIndex = index % archivedLeads.count
        let lead = archivedLeads[leadIndex]
        let project = projects[leadIndex % projects.count]
        let helper = makeHelper(
            index: index,
            parent: lead,
            project: project,
            archived: true,
            jobID: UUID(),
            extraSummaryChars: 500
        )
        archivedLeadHelperIDs[lead.id, default: []].append(helper.id)
        archivedHelpers.append(helper)
    }
    for index in archivedLeads.indices {
        let headIDs = archivedLeadHelperIDs[archivedLeads[index].id] ?? []
        let job1 = makeJobRecord(leadIndex: 100 + index, jobIndex: 0, headIDs: Array(headIDs.prefix(4)))
        let job2 = makeJobRecord(leadIndex: 100 + index, jobIndex: 1, headIDs: Array(headIDs.dropFirst(4).prefix(4)))
        archivedLeads[index].hydraJobs = [job1, job2]
    }
    threads.append(contentsOf: archivedLeads)
    threads.append(contentsOf: archivedHelpers)
    for index in 0..<16 {
        let project = projects[index % projects.count]
        var other = ChatThread(
            projectID: project.id,
            provider: .codex,
            model: "gpt-5.4",
            effort: "medium",
            runtimeMode: .supervised
        )
        other.title = "Archived Misc #\(index + 1)"
        other.createdAt = baseDate.addingTimeInterval(Double(-(index + 200) * 3600))
        other.updatedAt = other.createdAt.addingTimeInterval(600)
        other.hasStartedTurn = true
        other.isArchived = true
        threads.append(other)
    }

    var library = Library()
    library.projects = projects
    library.threads = threads
    return library
}

func verifyRestoredLibrary(
    _ actual: Library,
    expectedIDs: Set<UUID>,
    expectedParents: [UUID: UUID],
    expectedHydraJobs: [UUID: [HydraJobRecord]],
    expectedEditedID: UUID? = nil,
    expectedEditedTitle: String? = nil,
    expectedNewID: UUID? = nil
) throws {
    let actualIDs = Set(actual.threads.map(\.id))
    try require(actual.threads.count == actualIDs.count, "Duplicate thread IDs found: count=\(actual.threads.count) unique=\(actualIDs.count)")
    try require(actual.threads.count == expectedIDs.count, "Expected \(expectedIDs.count) threads, got \(actual.threads.count)")
    let missing = expectedIDs.subtracting(actualIDs)
    try require(missing.isEmpty, "Missing thread IDs: \(missing.count)")
    let byID = Dictionary(uniqueKeysWithValues: actual.threads.map { ($0.id, $0) })
    for (childID, expectedParentID) in expectedParents {
        guard let child = byID[childID] else {
            throw CheckError(message: "Missing child thread \(childID)")
        }
        try require(child.parentThreadID == expectedParentID, "parentThreadID mismatch for \(childID)")
        try require(byID[expectedParentID] != nil, "Parent thread \(expectedParentID) missing for child \(childID)")
    }
    for (leadID, expectedJobs) in expectedHydraJobs {
        guard let lead = byID[leadID] else {
            throw CheckError(message: "Missing lead thread \(leadID)")
        }
        try require(lead.hydraJobs.count == expectedJobs.count, "hydraJobs count mismatch for \(leadID)")
        for (lhs, rhs) in zip(lead.hydraJobs, expectedJobs) {
            try require(lhs.id == rhs.id, "hydraJob id mismatch for \(leadID)")
            try require(lhs.heads.map(\.headID) == rhs.heads.map(\.headID), "hydraJob headIDs mismatch for \(leadID)")
        }
    }
    if let expectedEditedID, let expectedEditedTitle {
        guard let edited = byID[expectedEditedID] else {
            throw CheckError(message: "Edited thread missing: \(expectedEditedID)")
        }
        try require(edited.title == expectedEditedTitle, "Edited title not preserved: got \(edited.title)")
    }
    if let expectedNewID {
        try require(byID[expectedNewID] != nil, "New thread missing: \(expectedNewID)")
    }
}

func runBenchmark() async throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    var library = makeSyntheticReleaseShapeLibrary()
    let activeCount = library.threads.filter { !$0.isArchived }.count
    let archivedCount = library.threads.filter { $0.isArchived }.count
    try require(library.projects.count == 12, "Expected 12 projects")
    try require(activeCount == 356, "Expected 356 active threads")
    try require(archivedCount == 896, "Expected 896 archived threads")

    let projectsBytes = try JSONEncoder.storage.encode(library.projects).count
    let monolithicData = try JSONEncoder.storage.encode(library)
    let monolithicBytes = monolithicData.count

    // Seed monolithic library.json (simulating pre-split disk state) and split via LibraryPartitionStore.
    try monolithicData.write(to: Storage.libraryURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Initial split write failed")

    let coldURL = LibraryPartitionStore.coldURL(for: root)
    let hotURL = LibraryPartitionStore.hotURL(for: root)
    let coldAfterSplit = try statSnapshot(of: coldURL)
    let coldInspectBefore = try inspectCold(at: root)
    try require(coldInspectBefore.threads.count == 896, "Cold file should hold 896 archived threads")
    let hotInspectBefore = try inspectHot(at: root)
    try require(hotInspectBefore.threads.count == 356, "Hot file should hold 356 active threads")
    let expected = Dictionary(uniqueKeysWithValues: library.threads.compactMap { thread in
        thread.hydra?.summary.map { (thread.id, $0) }
    })
    try require(!expected.isEmpty, "No inline reports in migration fixture")
    try require((hotInspectBefore.threads + coldInspectBefore.threads).allSatisfy { $0.hydra?.summary == nil },
                "Persisted summaries still inline in a partition")
    for partition in [hotInspectBefore.threads, coldInspectBefore.threads] {
        let heads = partition.filter { expected[$0.id] != nil }
        try require(!heads.isEmpty && heads.allSatisfy { $0.hydra?.unresolvedSummaryRef?.utf8.count == 64 },
                    "Each migrated hot and cold report needs its own explicit revision")
    }
    guard case .loaded(let restored) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Split report reload failed")
    }
    let restoredReports = Dictionary(uniqueKeysWithValues: restored.threads.compactMap { thread in
        thread.hydra?.summary.map { (thread.id, $0) }
    })
    try require(restoredReports == expected, "Split report reload changed hot or archived summaries")

    // Routine active-only mutation & save.
    guard let activeIndex = library.threads.firstIndex(where: { !$0.isArchived }) else {
        throw CheckError(message: "No active thread found")
    }
    library.threads[activeIndex].title = "Updated active thread title"
    library.threads[activeIndex].updatedAt = library.threads[activeIndex].updatedAt.addingTimeInterval(60)
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Routine active save failed")

    let routineHotBytes = DiskWriter.shared.lastWrittenSize(of: hotURL) ?? -1
    let hotDiskBytes = try Data(contentsOf: hotURL).count
    try require(routineHotBytes == hotDiskBytes, "Reported bytes \(routineHotBytes) != hot disk bytes \(hotDiskBytes)")
    let reductionPct = Double(monolithicBytes - routineHotBytes) / Double(monolithicBytes) * 100.0

    let reductionText = String(format: "%.2f", reductionPct)
    print("BENCHMARK: projects=\(projectsBytes)B monolithic=\(monolithicBytes)B hot=\(hotDiskBytes)B cold=\(coldAfterSplit.size)B routine_save=\(routineHotBytes)B reduction=\(reductionText)%")
    try require(reductionPct > 70.0, "Expected >70.0% write reduction, got \(reductionText)%")

    // Assert library-cold.json was NOT rewritten on active-only save.
    let coldAfterActiveSave = try statSnapshot(of: coldURL)
    let coldInspectAfterActive = try inspectCold(at: root)
    try require(coldAfterActiveSave == coldAfterSplit, "library-cold.json was rewritten during active-only save")
    try require(coldInspectAfterActive.writeGeneration == coldInspectBefore.writeGeneration, "cold writeGeneration changed on active-only save")

    // Cold-only mutation & save: assert library.json is NOT rewritten.
    let hotBeforeColdSave = try statSnapshot(of: hotURL)
    let hotInspectBeforeCold = try inspectHot(at: root)
    guard let archivedIndex = library.threads.firstIndex(where: { $0.isArchived }) else {
        throw CheckError(message: "No archived thread found")
    }
    library.threads[archivedIndex].title = "Updated archived thread title"
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Cold-only save failed")

    let hotAfterColdSave = try statSnapshot(of: hotURL)
    let hotInspectAfterCold = try inspectHot(at: root)
    let coldInspectAfterCold = try inspectCold(at: root)
    try require(hotAfterColdSave == hotBeforeColdSave, "library.json was rewritten during cold-only save")
    try require(hotInspectAfterCold.writeGeneration == hotInspectBeforeCold.writeGeneration, "hot writeGeneration changed on cold-only save")
    try require((coldInspectAfterCold.writeGeneration ?? 0) > (coldInspectBefore.writeGeneration ?? 0), "cold writeGeneration did not advance")

    // No-op save: writes 0 bytes and touches neither file.
    let coldBeforeNoop = try statSnapshot(of: coldURL)
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "No-op save failed")
    try require(DiskWriter.shared.lastWrittenSize(of: hotURL) == 0, "No-op save wrote non-zero bytes")
    try require(try statSnapshot(of: hotURL) == hotAfterColdSave, "No-op save touched library.json")
    try require(try statSnapshot(of: coldURL) == coldBeforeNoop, "No-op save touched library-cold.json")

    // Async encodeAndWrite + writeOrThrow smoke check.
    library.threads[activeIndex].title = "Updated via writeOrThrow"
    try await LibraryPartitionStore.shared.writeOrThrow(library, root: root)
    let hotAfterThrow = try inspectHot(at: root)
    try require(hotAfterThrow.threads.first(where: { $0.id == library.threads[activeIndex].id })?.title == "Updated via writeOrThrow", "writeOrThrow did not persist")
    print("PASS: benchmark (>70% reduction, dirty-only hot/cold isolation, no-op 0 bytes)")
}

func makeSmallLibrary() -> Library {
    let project = Project(name: "MoveProject", path: "/Users/synthetic/move-project")
    var threads: [ChatThread] = []
    for index in 0..<6 {
        var thread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
        thread.title = "Thread \(index)"
        thread.hasStartedTurn = true
        thread.isArchived = index >= 3
        threads.append(thread)
    }
    var library = Library()
    library.projects = [project]
    library.threads = threads
    return library
}

func runMovesAndCrashes() throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    var library = makeSmallLibrary()
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Seed write failed")

    // 1. Archive (Hot -> Cold)
    let t1ID = library.threads[0].id
    library.threads[0].isArchived = true
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Hot->Cold write failed")
    var hot = try inspectHot(at: root)
    var cold = try inspectCold(at: root)
    try require(!hot.threads.contains(where: { $0.id == t1ID }), "Archived thread still in hot")
    try require(cold.threads.contains(where: { $0.id == t1ID && $0.isArchived }), "Archived thread missing in cold")
    try require((hot.writeGeneration ?? 0) > (cold.writeGeneration ?? 0), "Hot->Cold must write cold first then hot")
    guard case .loaded(let afterArchive) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Failed to reload after Hot->Cold")
    }
    try require(afterArchive.threads.count == 6 && Set(afterArchive.threads.map(\.id)).count == 6, "Count/dup mismatch after Hot->Cold")
    try require(afterArchive.threads.first(where: { $0.id == t1ID })?.isArchived == true, "t1 should be archived")

    // 2. Unarchive (Cold -> Hot)
    library.threads[0].isArchived = false
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Cold->Hot write failed")
    hot = try inspectHot(at: root)
    cold = try inspectCold(at: root)
    try require(hot.threads.contains(where: { $0.id == t1ID && !$0.isArchived }), "Unarchived thread missing in hot")
    try require(!cold.threads.contains(where: { $0.id == t1ID }), "Unarchived thread still in cold")
    try require((cold.writeGeneration ?? 0) > (hot.writeGeneration ?? 0), "Cold->Hot must write hot first then cold")
    guard case .loaded(let afterUnarchive) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Failed to reload after Cold->Hot")
    }
    try require(afterUnarchive.threads.count == 6 && Set(afterUnarchive.threads.map(\.id)).count == 6, "Count/dup mismatch after Cold->Hot")
    try require(afterUnarchive.threads.first(where: { $0.id == t1ID })?.isArchived == false, "t1 should be active")

    // 3. Simultaneous bidirectional move (t2 Hot->Cold, t3 Cold->Hot)
    let t2ID = library.threads[1].id
    let t3ID = library.threads[3].id
    library.threads[1].isArchived = true
    library.threads[3].isArchived = false
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Bidirectional move write failed")
    hot = try inspectHot(at: root)
    cold = try inspectCold(at: root)
    try require(!hot.threads.contains(where: { $0.id == t2ID }) && cold.threads.contains(where: { $0.id == t2ID }), "t2 did not move to cold")
    try require(hot.threads.contains(where: { $0.id == t3ID }) && !cold.threads.contains(where: { $0.id == t3ID }), "t3 did not move to hot")
    try require((cold.writeGeneration ?? 0) == (hot.writeGeneration ?? 0) + 1, "Bidirectional move must finish with cold at G+3 after hot G+2")
    guard case .loaded(let afterBidi) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Failed to reload after bidirectional move")
    }
    try require(afterBidi.threads.count == 6 && Set(afterBidi.threads.map(\.id)).count == 6, "Count/dup mismatch after bidirectional move")
    try require(afterBidi.threads.first(where: { $0.id == t2ID })?.isArchived == true, "t2 should be archived")
    try require(afterBidi.threads.first(where: { $0.id == t3ID })?.isArchived == false, "t3 should be active")

    // 4. Simulated mid-move crash: Hot -> Cold step 1 only (cold written at G+1, hot still at G with old active copy)
    let hotURL = LibraryPartitionStore.hotURL(for: root)
    let coldURL = LibraryPartitionStore.coldURL(for: root)
    hot = try inspectHot(at: root)
    cold = try inspectCold(at: root)
    let crashHotToColdID = hot.threads[0].id
    var movedToCold = hot.threads[0]
    movedToCold.isArchived = true
    let baseGen1 = max(hot.writeGeneration ?? 0, cold.writeGeneration ?? 0)
    // Rewrite hot at baseGen1 so hotGen == baseGen1, then simulate crash after cold write at baseGen1 + 1.
    try JSONEncoder.storage.encode(RawHotFile(projects: hot.projects, threads: hot.threads, writeGeneration: baseGen1))
        .write(to: hotURL, options: .atomic)
    try JSONEncoder.storage.encode(RawColdFile(threads: cold.threads + [movedToCold], writeGeneration: baseGen1 + 1))
        .write(to: coldURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let crash1Loaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Hot->Cold crash recovery failed")
    }
    try require(crash1Loaded.threads.count == 6 && Set(crash1Loaded.threads.map(\.id)).count == 6, "Hot->Cold crash lost or duplicated threads")
    try require(crash1Loaded.threads.first(where: { $0.id == crashHotToColdID })?.isArchived == true, "Hot->Cold crash did not pick cold winner")
    // Subsequent save deduplicates cleanly.
    try require(LibraryPartitionStore.shared.writeSynchronously(crash1Loaded, root: root), "Post-crash1 save failed")
    try require(!(try inspectHot(at: root)).threads.contains(where: { $0.id == crashHotToColdID }), "Post-crash1 save left duplicate in hot")

    // 5. Simulated mid-move crash: Cold -> Hot step 1 only (hot written at G+1, cold still at G with old archived copy)
    hot = try inspectHot(at: root)
    cold = try inspectCold(at: root)
    let crashColdToHotID = cold.threads[0].id
    var movedToHot = cold.threads[0]
    movedToHot.isArchived = false
    let baseGen2 = max(hot.writeGeneration ?? 0, cold.writeGeneration ?? 0)
    try JSONEncoder.storage.encode(RawColdFile(threads: cold.threads, writeGeneration: baseGen2))
        .write(to: coldURL, options: .atomic)
    try JSONEncoder.storage.encode(RawHotFile(projects: hot.projects, threads: hot.threads + [movedToHot], writeGeneration: baseGen2 + 1))
        .write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let crash2Loaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Cold->Hot crash recovery failed")
    }
    try require(crash2Loaded.threads.count == 6 && Set(crash2Loaded.threads.map(\.id)).count == 6, "Cold->Hot crash lost or duplicated threads")
    try require(crash2Loaded.threads.first(where: { $0.id == crashColdToHotID })?.isArchived == false, "Cold->Hot crash did not pick hot winner")
    try require(LibraryPartitionStore.shared.writeSynchronously(crash2Loaded, root: root), "Post-crash2 save failed")
    try require(!(try inspectCold(at: root)).threads.contains(where: { $0.id == crashColdToHotID }), "Post-crash2 save left duplicate in cold")

    // 6. Simulated bidirectional step 1 crash and step 2 crash
    hot = try inspectHot(at: root)
    cold = try inspectCold(at: root)
    var bidiToCold = hot.threads[0]
    let bidiToColdID = bidiToCold.id
    bidiToCold.isArchived = true
    var bidiToHot = cold.threads[0]
    let bidiToHotID = bidiToHot.id
    bidiToHot.isArchived = false
    let finalCold = cold.threads.filter { $0.id != bidiToHotID } + [bidiToCold]
    let finalHot = hot.threads.filter { $0.id != bidiToColdID } + [bidiToHot]
    let baseGen3 = max(hot.writeGeneration ?? 0, cold.writeGeneration ?? 0)
    // Step 1 crash: cold has finalCold + [bidiToHot] at G+1, hot still at G.
    try JSONEncoder.storage.encode(RawHotFile(projects: hot.projects, threads: hot.threads, writeGeneration: baseGen3))
        .write(to: hotURL, options: .atomic)
    try JSONEncoder.storage.encode(RawColdFile(threads: finalCold + [bidiToHot], writeGeneration: baseGen3 + 1))
        .write(to: coldURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let bidiCrash1) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Bidi step-1 crash recovery failed")
    }
    try require(bidiCrash1.threads.count == 6 && Set(bidiCrash1.threads.map(\.id)).count == 6, "Bidi step-1 crash count/dup mismatch")
    try require(bidiCrash1.threads.first(where: { $0.id == bidiToColdID })?.isArchived == true, "Bidi step-1 wrong winner for toCold")
    try require(bidiCrash1.threads.first(where: { $0.id == bidiToHotID })?.isArchived == false, "Bidi step-1 wrong winner for toHot")

    // Step 2 crash: hot also updated to finalHot at G+2, cold still transitional at G+1.
    try JSONEncoder.storage.encode(RawHotFile(projects: hot.projects, threads: finalHot, writeGeneration: baseGen3 + 2))
        .write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let bidiCrash2) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Bidi step-2 crash recovery failed")
    }
    try require(bidiCrash2.threads.count == 6 && Set(bidiCrash2.threads.map(\.id)).count == 6, "Bidi step-2 crash count/dup mismatch")
    try require(bidiCrash2.threads.first(where: { $0.id == bidiToColdID })?.isArchived == true, "Bidi step-2 wrong winner for toCold")
    try require(bidiCrash2.threads.first(where: { $0.id == bidiToHotID })?.isArchived == false, "Bidi step-2 wrong winner for toHot")

    print("PASS: Hot->Cold, Cold->Hot, bidirectional moves, and mid-move crash recovery")
}

func runDowngradeReupgrade() throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let initial = makeSyntheticReleaseShapeLibrary()
    var expectedIDs = Set(initial.threads.map(\.id))
    var expectedParents: [UUID: UUID] = [:]
    var expectedHydraJobs: [UUID: [HydraJobRecord]] = [:]
    for thread in initial.threads {
        if let parent = thread.parentThreadID { expectedParents[thread.id] = parent }
        if !thread.hydraJobs.isEmpty { expectedHydraJobs[thread.id] = thread.hydraJobs }
    }

    // 1. Start with monolithic 1,252-thread library.json (no writeGeneration, no library-cold.json).
    let monolithic = try JSONEncoder.storage.encode(initial)
    try monolithic.write(to: Storage.libraryURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    guard case .loaded(let upgradedLoaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Failed to load initial monolithic library")
    }
    try require(upgradedLoaded.threads.count == 1252, "Initial load thread count != 1252")

    // 2. Partitioned save splits into 356 hot + 896 cold.
    try require(LibraryPartitionStore.shared.writeSynchronously(upgradedLoaded, root: root), "Upgrade split save failed")
    let hotAfterUpgrade = try inspectHot(at: root)
    let coldAfterUpgrade = try inspectCold(at: root)
    try require(hotAfterUpgrade.threads.count == 356 && hotAfterUpgrade.writeGeneration != nil, "Upgrade hot split mismatch")
    try require(coldAfterUpgrade.threads.count == 896 && coldAfterUpgrade.writeGeneration != nil, "Upgrade cold split mismatch")

    let coldURL = LibraryPartitionStore.coldURL(for: root)
    let coldBytesBeforeDowngrade = try Data(contentsOf: coldURL)

    // 3. Simulated downgraded old build: reads ONLY library.json, edits 1 active thread title, adds 1 new active thread,
    //    writes ONLY library.json via JSONEncoder.storage.encode(Library) (stripping writeGeneration), leaves library-cold.json untouched.
    var downgraded = try JSONDecoder.storage.decode(Library.self, from: Data(contentsOf: Storage.libraryURL))
    try require(downgraded.threads.count == 356, "Downgraded build should read 356 active threads")
    let editedID = downgraded.threads[0].id
    let editedTitle = "Edited while downgraded"
    downgraded.threads[0].title = editedTitle
    var newActive = ChatThread(
        projectID: downgraded.projects.first?.id,
        provider: .claude,
        model: "claude-opus-4-6",
        effort: "medium",
        runtimeMode: .supervised
    )
    newActive.title = "Created while downgraded"
    newActive.hasStartedTurn = true
    downgraded.threads.append(newActive)
    expectedIDs.insert(newActive.id)

    try JSONEncoder.storage.encode(downgraded).write(to: Storage.libraryURL, options: .atomic)
    try require((try inspectHot(at: root)).writeGeneration == nil, "Downgraded save must strip writeGeneration")
    try require(try Data(contentsOf: coldURL) == coldBytesBeforeDowngrade, "Downgrade must leave library-cold.json untouched")

    // 4. Re-upgrade: loadLibraryRecovering() restores all 1,253 threads, downgraded edit, new thread, and all parentThreadID/hydraJobs refs.
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let reupgraded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Re-upgrade load failed")
    }
    try verifyRestoredLibrary(
        reupgraded,
        expectedIDs: expectedIDs,
        expectedParents: expectedParents,
        expectedHydraJobs: expectedHydraJobs,
        expectedEditedID: editedID,
        expectedEditedTitle: editedTitle,
        expectedNewID: newActive.id
    )

    // 5. Explicit duplicate-ID downgrade tie-breaker: hotGen == nil && coldGen != nil -> hot wins!
    var dupColdThread = coldAfterUpgrade.threads[0]
    let dupID = dupColdThread.id
    dupColdThread.title = "Edited duplicate while downgraded"
    dupColdThread.isArchived = false
    var hotWithDup = downgraded
    hotWithDup.threads.append(dupColdThread)
    try JSONEncoder.storage.encode(hotWithDup).write(to: Storage.libraryURL, options: .atomic)
    try require((try inspectHot(at: root)).writeGeneration == nil, "Hot file must have nil writeGeneration for downgrade duplicate check")
    try require((try inspectCold(at: root)).writeGeneration != nil, "Cold file must have non-nil writeGeneration")

    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let dupLoaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Downgrade duplicate load failed")
    }
    try verifyRestoredLibrary(
        dupLoaded,
        expectedIDs: expectedIDs,
        expectedParents: expectedParents,
        expectedHydraJobs: expectedHydraJobs,
        expectedEditedID: dupID,
        expectedEditedTitle: "Edited duplicate while downgraded",
        expectedNewID: newActive.id
    )
    try require(dupLoaded.threads.first(where: { $0.id == dupID })?.isArchived == false, "Hot record must win when hotGen == nil && coldGen != nil")

    // Re-saving after re-upgrade deduplicates and restores writeGeneration.
    try require(LibraryPartitionStore.shared.writeSynchronously(dupLoaded, root: root), "Post re-upgrade save failed")
    let finalHot = try inspectHot(at: root)
    let finalCold = try inspectCold(at: root)
    try require(finalHot.writeGeneration != nil, "Post re-upgrade hot missing writeGeneration")
    try require(finalHot.threads.contains(where: { $0.id == dupID }), "Promoted duplicate missing from hot")
    try require(!finalCold.threads.contains(where: { $0.id == dupID }), "Promoted duplicate not removed from cold")

    print("PASS: upgrade -> downgrade -> re-upgrade (1,253 threads, title edits, hotGen==nil duplicate rule, all parentThreadID & hydraJobs refs)")
}

func runColdAttachments() async throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let project = Project(name: "AttachProject", path: "/Users/synthetic/attach-project")
    var activeThread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    activeThread.title = "Active chat"
    activeThread.hasStartedTurn = true
    activeThread.isArchived = false

    var coldThread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    coldThread.title = "Archived cold chat"
    coldThread.hasStartedTurn = true
    coldThread.isArchived = true

    var library = Library()
    library.projects = [project]
    library.threads = [activeThread, coldThread]
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Split write failed")
    try require(!(try inspectHot(at: root)).threads.contains(where: { $0.id == coldThread.id }), "Cold thread should not be in hot")
    try require((try inspectCold(at: root)).threads.contains(where: { $0.id == coldThread.id }), "Cold thread should be in cold")

    let attachmentsDir = Storage.attachmentsDirectory
    let oldDate = Date.now.addingTimeInterval(-48 * 60 * 60)

    func createAgedAttachment(ext: String, content: String) throws -> Attachment {
        let id = UUID()
        let filename = "\(id.uuidString).\(ext)"
        let url = attachmentsDir.appendingPathComponent(filename)
        try Data(content.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        return Attachment(id: id, name: "file.\(ext)", path: url.path, mimeType: MimeType.of(ext))
    }

    let headAtt = try createAgedAttachment(ext: "png", content: "cold head attachment")
    let turnAtt = try createAgedAttachment(ext: "txt", content: "cold turn attachment")
    let contAtt = try createAgedAttachment(ext: "pdf", content: "cold continuation attachment")
    let orphanAtt = try createAgedAttachment(ext: "jpg", content: "unreferenced orphan attachment")

    let turnID = UUID()
    let turnRecord = TurnRecord(id: turnID, index: 0, status: .completed)
    let turnItem = TimelineItem(
        turnID: turnID,
        content: .user(UserMessage(text: "archived turn message", attachments: [turnAtt]))
    )
    let storedTurn = StoredTurn(turn: turnRecord, items: [turnItem], itemPositions: [turnItem.id: 1.0])

    let headTurn = TurnRecord(id: UUID(), index: 1, status: .completed)
    let headItem = TimelineItem(
        turnID: headTurn.id,
        content: .user(UserMessage(text: "archived head message", attachments: [headAtt]))
    )
    var doc = ThreadDocument(threadID: coldThread.id)
    doc.turnIndex = [ThreadTurnReference(id: turnID, revision: 1)]
    doc.turns = [headTurn]
    doc.items = [headItem]
    doc.itemPositions = [headItem.id: 2.0]
    doc.continuation = ThreadContinuation(
        sourceThreadID: UUID(),
        sourceTitle: "Forwarded source",
        context: "Prior context",
        attachments: [contAtt]
    )

    let saved = DiskWriter.shared.writeThreadSynchronously(ThreadSave(head: doc, dirtyTurns: [turnID: storedTurn]))
    try require(saved, "Writing cold thread document failed")
    DiskWriter.shared.waitForQueuedWrites()

    let fm = FileManager.default
    try require(fm.fileExists(atPath: headAtt.path), "headAtt missing before sweep")
    try require(fm.fileExists(atPath: turnAtt.path), "turnAtt missing before sweep")
    try require(fm.fileExists(atPath: contAtt.path), "contAtt missing before sweep")
    try require(fm.fileExists(atPath: orphanAtt.path), "orphanAtt missing before sweep")

    await Storage.sweepOrphanedAttachments()

    try require(fm.fileExists(atPath: headAtt.path), "Cold head attachment was deleted by sweep")
    try require(fm.fileExists(atPath: turnAtt.path), "Cold turn attachment was deleted by sweep")
    try require(fm.fileExists(atPath: contAtt.path), "Cold continuation attachment was deleted by sweep")
    try require(!fm.fileExists(atPath: orphanAtt.path), "Unreferenced >24h orphan attachment was not deleted")

    print("PASS: sweepOrphanedAttachments kept all 3 cold-thread attachments (head, turn, continuation) and deleted orphan")
}

func runCorruption() throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let library = makeSyntheticReleaseShapeLibrary()
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "Initial split write failed")

    // First clean load populates library-previous.json and library-cold-previous.json.
    guard case .loaded(let initial) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Initial clean load failed")
    }
    try require(initial.threads.count == 1252, "Initial load count mismatch")
    let coldURL = LibraryPartitionStore.coldURL(for: root)
    let coldPreviousURL = root.appendingPathComponent("library-cold-previous.json")
    try require(FileManager.default.fileExists(atPath: coldPreviousURL.path), "library-cold-previous.json was not created")

    // 1. Truncate library-cold.json -> must recover from library-cold-previous.json with backup.
    let truncatedBytes = Data("{\"threads\":[{\"id\":\"truncated-cold".utf8)
    try truncatedBytes.write(to: coldURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    let firstLoad = Storage.loadLibraryRecovering()
    switch firstLoad {
    case .recovered(let recovered, let skipped, let quarantine, let backup, let fromPrevious, _, _):
        try require(fromPrevious, "Expected recovery from library-cold-previous.json")
        try require(skipped == 0, "Expected skipped == 0 for clean previous recovery, got \(skipped)")
        try require(quarantine == nil, "Expected nil quarantine for clean previous recovery")
        try require(backup.lastPathComponent.hasPrefix("library-cold-before-recovery-"), "Unexpected cold backup name: \(backup.lastPathComponent)")
        try require(try Data(contentsOf: backup) == truncatedBytes, "Cold backup bytes do not match truncated file")
        try require(recovered.threads.count == 1252, "Recovered count mismatch: \(recovered.threads.count)")
    case .loaded:
        throw CheckError(message: "Truncated library-cold.json silently loaded")
    case .failed(let error):
        throw CheckError(message: "Truncated library-cold.json failed instead of recovering from previous: \(error)")
    }

    // 2. Damage BOTH library-cold.json AND library-cold-previous.json -> must return .failed (never silently drop 896 archived threads).
    try truncatedBytes.write(to: coldURL, options: .atomic)
    try Data("{also-corrupt".utf8).write(to: coldPreviousURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    let secondLoad = Storage.loadLibraryRecovering()
    guard case .failed = secondLoad else {
        throw CheckError(message: "Expected .failed when both library-cold.json and library-cold-previous.json are damaged")
    }

    print("PASS: truncated cold recovery from library-cold-previous.json with backup + .failed guard when both damaged")
}

func runNegativeControl() throws {
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let initial = makeSyntheticReleaseShapeLibrary()
    let expectedIDs = Set(initial.threads.map(\.id))
    var expectedParents: [UUID: UUID] = [:]
    var expectedHydraJobs: [UUID: [HydraJobRecord]] = [:]
    for thread in initial.threads {
        if let parent = thread.parentThreadID { expectedParents[thread.id] = parent }
        if !thread.hydraJobs.isEmpty { expectedHydraJobs[thread.id] = thread.hydraJobs }
    }

    try require(LibraryPartitionStore.shared.writeSynchronously(initial, root: root), "Initial split write failed")

    // Deliberately drop 1 archived thread from library-cold.json; assertion harness MUST reject it.
    let coldURL = LibraryPartitionStore.coldURL(for: root)
    let cold = try inspectCold(at: root)
    let droppedThreads = Array(cold.threads.dropFirst())
    try JSONEncoder.storage.encode(RawColdFile(threads: droppedThreads, writeGeneration: cold.writeGeneration ?? 1))
        .write(to: coldURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    guard case .loaded(let loaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "Load failed unexpectedly in negative control")
    }
    try verifyRestoredLibrary(
        loaded,
        expectedIDs: expectedIDs,
        expectedParents: expectedParents,
        expectedHydraJobs: expectedHydraJobs
    )
    print("UNEXPECTED_PASS: negative control failed to catch missing cold thread")
}

func runReviewFindings() throws {
    let root = Storage.root
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let hotURL = LibraryPartitionStore.hotURL(for: root)
    let hotPrevURL = root.appendingPathComponent("library-previous.json")
    let coldURL = LibraryPartitionStore.coldURL(for: root)
    let coldPrevURL = root.appendingPathComponent("library-cold-previous.json")

    func wipeRoot() throws {
        if fm.fileExists(atPath: root.path) {
            for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                try fm.removeItem(at: item)
            }
        }
        LibraryPartitionStore.shared.resetCachedState(for: root)
    }

    // --- Finding 1: Missing library-cold.json after split ---
    try wipeRoot()
    let baseLib = makeSmallLibrary() // 1 project, 3 active + 3 archived = 6 threads
    try require(LibraryPartitionStore.shared.writeSynchronously(baseLib, root: root), "F1 initial split failed")
    try require(fm.fileExists(atPath: coldPrevURL.path), "F1 library-cold-previous.json should be seeded on split")

    // 1a. Remove library-cold.json while library-cold-previous.json exists -> must recover 6 threads from previous, never silently load 3!
    try fm.removeItem(at: coldURL)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    switch Storage.loadLibraryRecovering() {
    case .recovered(let rec, let skipped, _, let backup, let fromPrevious, _, _):
        try require(fromPrevious, "F1a expected fromPrevious == true")
        try require(skipped == 0, "F1a expected skipped == 0")
        try require(backup == coldPrevURL, "F1a expected backup == coldPrevURL")
        try require(rec.threads.count == 6 && rec.threads.filter(\.isArchived).count == 3, "F1a lost archived threads: count=\(rec.threads.count)")
        // Saving recovered library must recreate library-cold.json on disk.
        try require(LibraryPartitionStore.shared.writeSynchronously(rec, root: root), "F1a rewrite after recovery failed")
        try require(fm.fileExists(atPath: coldURL.path), "F1a library-cold.json was not recreated on save")
    case .loaded(let bad):
        throw CheckError(message: "F1a silently loaded incomplete library (\(bad.threads.count) threads) when library-cold.json was missing")
    case .failed(let err):
        throw CheckError(message: "F1a failed instead of recovering from library-cold-previous.json: \(err)")
    }

    // 1b. Remove BOTH library-cold.json and library-cold-previous.json after split -> must return .failed (block writes).
    try fm.removeItem(at: coldURL)
    try fm.removeItem(at: coldPrevURL)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .failed = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F1b expected .failed when library-cold.json and backup are missing after split")
    }

    // --- Finding 2: Missing library.json while cold index exists ---
    try wipeRoot()
    try require(LibraryPartitionStore.shared.writeSynchronously(baseLib, root: root), "F2 initial split failed")
    try require(fm.fileExists(atPath: hotPrevURL.path), "F2 library-previous.json should be seeded on split")

    // 2a. Remove library.json while library-previous.json and library-cold.json exist -> recover hot + merge cold.
    try fm.removeItem(at: hotURL)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    switch Storage.loadLibraryRecovering() {
    case .recovered(let rec, let skipped, _, let backup, let fromPrevious, _, _):
        try require(fromPrevious, "F2a expected fromPrevious == true")
        try require(skipped == 0, "F2a expected skipped == 0")
        try require(backup == hotPrevURL, "F2a expected backup == hotPrevURL")
        try require(rec.projects.count == 1 && rec.threads.count == 6, "F2a expected 1 project + 6 threads, got \(rec.projects.count)p/\(rec.threads.count)t")
        try require(LibraryPartitionStore.shared.writeSynchronously(rec, root: root), "F2a rewrite after recovery failed")
        try require(fm.fileExists(atPath: hotURL.path), "F2a library.json was not recreated on save")
    case .loaded(let bad):
        throw CheckError(message: "F2a silently loaded (\(bad.projects.count)p/\(bad.threads.count)t) when library.json was missing")
    case .failed(let err):
        throw CheckError(message: "F2a failed instead of recovering from library-previous.json: \(err)")
    }

    // 2b. Remove BOTH library.json and library-previous.json while library-cold.json exists -> must fail read-only.
    try fm.removeItem(at: hotURL)
    try fm.removeItem(at: hotPrevURL)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .failed = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F2b expected .failed when library.json and backup are missing while cold exists")
    }

    // --- Finding 3: Interrupted migration vs downgrade when hotGen == nil ---
    // 3a. Crash during first split after writing cold before writing hot: archive + metadata in cold MUST win.
    try wipeRoot()
    var preSplit = makeSmallLibrary()
    let monolithicBytes = try JSONEncoder.storage.encode(preSplit)
    try monolithicBytes.write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    let archivedDuringFirstSplitID = preSplit.threads[0].id
    preSplit.threads[0].isArchived = true
    preSplit.threads[0].title = "Archived with metadata during first split"
    try require(LibraryPartitionStore.shared.writeSynchronously(preSplit, root: root), "F3a split write failed")
    // Restore pre-split monolithic library.json to simulate crash right after writeColdFile before writeHotFile.
    try monolithicBytes.write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)
    try require(LibraryPartitionStore.shared.needsLaunchSync(for: root), "F3a needsLaunchSync should be true")

    guard case .loaded(let f3aLoaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F3a interrupted first-split load failed")
    }
    try require(f3aLoaded.threads.count == 6, "F3a expected 6 threads")
    guard let f3aTarget = f3aLoaded.threads.first(where: { $0.id == archivedDuringFirstSplitID }) else {
        throw CheckError(message: "F3a target thread missing")
    }
    try require(f3aTarget.isArchived, "F3a lost archive state on interrupted first split")
    try require(f3aTarget.title == "Archived with metadata during first split", "F3a lost metadata on interrupted first split: \(f3aTarget.title)")

    // 3b. Downgraded build saves hot (hotGen == nil), then re-upgraded build archives another thread and crashes after cold write before hot write.
    try require(LibraryPartitionStore.shared.writeSynchronously(f3aLoaded, root: root), "F3b normalize save failed")
    var downgradedHot = try JSONDecoder.storage.decode(Library.self, from: Data(contentsOf: hotURL))
    let downEditedID = downgradedHot.threads[0].id
    downgradedHot.threads[0].title = "Downgrade active edit"
    let downgradedHotBytes = try JSONEncoder.storage.encode(downgradedHot)
    try downgradedHotBytes.write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    guard case .loaded(var reupBeforeCrash) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F3b pre-crash reupgrade load failed")
    }
    let archivedAfterDownID = reupBeforeCrash.threads.first(where: { !$0.isArchived && $0.id != downEditedID })!.id
    if let idx = reupBeforeCrash.threads.firstIndex(where: { $0.id == archivedAfterDownID }) {
        reupBeforeCrash.threads[idx].isArchived = true
        reupBeforeCrash.threads[idx].title = "Archived during post-downgrade save"
    }
    try require(LibraryPartitionStore.shared.writeSynchronously(reupBeforeCrash, root: root), "F3b post-downgrade save failed")
    // Restore downgradedHotBytes over hotURL to reproduce crash after writeColdFile before writeHotFile.
    try downgradedHotBytes.write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    guard case .loaded(let f3bLoaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F3b interrupted post-downgrade migration load failed")
    }
    try require(f3bLoaded.threads.first(where: { $0.id == archivedAfterDownID })?.isArchived == true, "F3b lost archive state after post-downgrade crash")
    try require(f3bLoaded.threads.first(where: { $0.id == archivedAfterDownID })?.title == "Archived during post-downgrade save", "F3b lost metadata after post-downgrade crash")
    try require(f3bLoaded.threads.first(where: { $0.id == downEditedID })?.title == "Downgrade active edit", "F3b lost active edit from downgraded hot file")

    // --- Finding 4: Reconcile downgrade deletions of active parent chat or project ---
    try wipeRoot()
    let pDelete = Project(name: "DeletedProject", path: "/Users/synthetic/deleted-project")
    let pKeep = Project(name: "KeptProject", path: "/Users/synthetic/kept-project")

    func makeChat(title: String, projectID: UUID?, parentID: UUID? = nil, archived: Bool, hydraHead: Bool = false) -> ChatThread {
        let fixedDate = Date(timeIntervalSince1970: 1_795_000_000)
        var t = ChatThread(projectID: projectID, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
        t.title = title
        t.createdAt = fixedDate
        t.updatedAt = fixedDate.addingTimeInterval(60)
        t.hasStartedTurn = true
        t.claudeUsesDefaultAccount = true
        t.isArchived = archived
        t.parentThreadID = parentID
        if hydraHead {
            var info = HydraHeadInfo(index: 0, task: title, kind: .tivano, origin: .delegated)
            info.status = .completed
            info.startedAt = fixedDate
            t.hydra = info
        }
        return t
    }

    let hotInDeletedProj = makeChat(title: "Hot in deleted proj", projectID: pDelete.id, archived: false)
    let coldInDeletedProj = makeChat(title: "Cold in deleted proj", projectID: pDelete.id, archived: true)
    let coldCrossProjDescendant = makeChat(title: "Cold cross-proj child of deleted proj thread", projectID: nil, parentID: coldInDeletedProj.id, archived: true, hydraHead: true)

    let hotDeletedLead = makeChat(title: "Hot deleted lead", projectID: pKeep.id, archived: false)
    let coldChildOfDeletedLead = makeChat(title: "Cold child of deleted lead", projectID: pKeep.id, parentID: hotDeletedLead.id, archived: true, hydraHead: true)
    let coldGrandchildOfDeletedLead = makeChat(title: "Cold grandchild of deleted lead", projectID: pKeep.id, parentID: coldChildOfDeletedLead.id, archived: true)

    let hotArchivedWhileDownLead = makeChat(title: "Lead archived while downgraded", projectID: pKeep.id, archived: false)
    let coldChildOfArchivedLead = makeChat(title: "Cold child of lead archived while downgraded", projectID: pKeep.id, parentID: hotArchivedWhileDownLead.id, archived: true, hydraHead: true)

    let hotKeptLead = makeChat(title: "Hot kept lead", projectID: pKeep.id, archived: false)
    let coldChildOfKeptLead = makeChat(title: "Cold child of kept lead", projectID: pKeep.id, parentID: hotKeptLead.id, archived: true, hydraHead: true)

    var f4Initial = Library()
    f4Initial.projects = [pDelete, pKeep]
    f4Initial.threads = [
        hotInDeletedProj, coldInDeletedProj, coldCrossProjDescendant,
        hotDeletedLead, coldChildOfDeletedLead, coldGrandchildOfDeletedLead,
        hotArchivedWhileDownLead, coldChildOfArchivedLead,
        hotKeptLead, coldChildOfKeptLead,
    ]
    try require(LibraryPartitionStore.shared.writeSynchronously(f4Initial, root: root), "F4 initial split failed")

    // Simulate downgraded version loading ONLY library.json:
    // - removeProject(pDelete) removes pDelete + hotInDeletedProj
    // - delete(hotDeletedLead) removes hotDeletedLead
    // - archive(hotArchivedWhileDownLead) marks hotArchivedWhileDownLead.isArchived = true in library.json
    var f4Downgraded = try JSONDecoder.storage.decode(Library.self, from: Data(contentsOf: hotURL))
    f4Downgraded.projects.removeAll { $0.id == pDelete.id }
    f4Downgraded.threads.removeAll { $0.projectID == pDelete.id || $0.id == hotDeletedLead.id }
    if let idx = f4Downgraded.threads.firstIndex(where: { $0.id == hotArchivedWhileDownLead.id }) {
        f4Downgraded.threads[idx].isArchived = true
    }
    try JSONEncoder.storage.encode(f4Downgraded).write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    guard case .recovered(let f4Reupgraded, let skipped, let quarantineURL, let backupURL, let fromPrevious, _, _) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F4 re-upgrade load expected .recovered with quarantine")
    }
    try require(!fromPrevious, "F4 expected fromPrevious == false")
    try require(skipped == 4, "F4 expected skipped == 4, got \(skipped)")
    try require(backupURL.lastPathComponent.hasPrefix("library-cold-before-recovery-"), "F4 unexpected backup name: \(backupURL.lastPathComponent)")
    try require(fm.fileExists(atPath: backupURL.path), "F4 backup file missing at \(backupURL.lastPathComponent)")
    guard let quarantineURL else {
        throw CheckError(message: "F4 expected non-nil quarantine URL")
    }
    try require(quarantineURL.lastPathComponent.hasPrefix("library-cold-quarantine-"), "F4 unexpected quarantine name: \(quarantineURL.lastPathComponent)")
    try require(fm.fileExists(atPath: quarantineURL.path), "F4 quarantine file missing at \(quarantineURL.lastPathComponent)")

    let quarantineBytesBeforeSave = try Data(contentsOf: quarantineURL)
    let backupBytesBeforeSave = try Data(contentsOf: backupURL)
    let quarantinedCold = try JSONDecoder.storage.decode(ColdFileInspect.self, from: quarantineBytesBeforeSave)
    let expectedQuarantined: [ChatThread] = [
        coldInDeletedProj, coldCrossProjDescendant,
        coldChildOfDeletedLead, coldGrandchildOfDeletedLead,
    ]
    try require(quarantinedCold.threads.count == expectedQuarantined.count, "F4 quarantine count mismatch: got \(quarantinedCold.threads.count), expected \(expectedQuarantined.count)")
    try require(Set(quarantinedCold.threads.map(\.id)).count == quarantinedCold.threads.count, "F4 quarantine file contains duplicate thread IDs")
    let quarantinedByID = Dictionary(uniqueKeysWithValues: quarantinedCold.threads.map { ($0.id, $0) })
    let expectedQuarantinedByID = Dictionary(uniqueKeysWithValues: expectedQuarantined.map { ($0.id, $0) })
    try require(quarantinedByID == expectedQuarantinedByID, "F4 quarantined ChatThread dictionary mismatch")
    try require(Set(quarantinedCold.threads) == Set(expectedQuarantined), "F4 quarantined ChatThread set mismatch")

    let f4ProjectIDs = Set(f4Reupgraded.projects.map(\.id))
    let f4ThreadIDs = Set(f4Reupgraded.threads.map(\.id))
    try require(f4ProjectIDs == [pKeep.id], "F4 expected only pKeep, got \(f4ProjectIDs)")

    let expectedRemoved: Set<UUID> = [
        hotInDeletedProj.id, coldInDeletedProj.id, coldCrossProjDescendant.id,
        hotDeletedLead.id, coldChildOfDeletedLead.id, coldGrandchildOfDeletedLead.id,
    ]
    let expectedKept: Set<UUID> = [
        hotArchivedWhileDownLead.id, coldChildOfArchivedLead.id,
        hotKeptLead.id, coldChildOfKeptLead.id,
    ]
    try require(f4ThreadIDs.isDisjoint(with: expectedRemoved), "F4 restored deleted project/parent descendants: \(f4ThreadIDs.intersection(expectedRemoved))")
    try require(f4ThreadIDs == expectedKept, "F4 expected kept threads mismatch: got \(f4ThreadIDs.count), expected \(expectedKept.count)")

    // Verify full reference integrity across all restored threads.
    for thread in f4Reupgraded.threads {
        if let pid = thread.projectID {
            try require(f4ProjectIDs.contains(pid), "F4 dangling projectID \(pid) on \(thread.title)")
        }
        if let parentID = thread.parentThreadID {
            try require(f4ThreadIDs.contains(parentID), "F4 dangling parentThreadID \(parentID) on \(thread.title)")
        }
    }

    // Saving reconciled library rewrites library-cold.json without deleted children, preserves quarantine/backup, and reloads cleanly.
    try require(LibraryPartitionStore.shared.writeSynchronously(f4Reupgraded, root: root), "F4 post-reconcile save failed")
    let f4ColdAfterSave = try inspectCold(at: root)
    try require(Set(f4ColdAfterSave.threads.map(\.id)).isDisjoint(with: expectedRemoved), "F4 library-cold.json retained reconciled-deleted threads")
    try require(fm.fileExists(atPath: quarantineURL.path), "F4 quarantine file disappeared after save")
    try require(try Data(contentsOf: quarantineURL) == quarantineBytesBeforeSave, "F4 quarantine file modified after save")
    try require(fm.fileExists(atPath: backupURL.path), "F4 backup file disappeared after save")
    try require(try Data(contentsOf: backupURL) == backupBytesBeforeSave, "F4 backup file modified after save")

    let f4QuarantineFilesBeforeReload = try fm.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasPrefix("library-cold-quarantine-") }
    try require(f4QuarantineFilesBeforeReload == [quarantineURL.lastPathComponent], "F4 unexpected quarantine files before reload: \(f4QuarantineFilesBeforeReload)")

    guard case .loaded(let f4Final) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "F4 final reload failed")
    }
    try require(Set(f4Final.threads.map(\.id)) == expectedKept, "F4 final reload thread set mismatch")
    let f4QuarantineFilesAfterReload = try fm.contentsOfDirectory(atPath: root.path)
        .filter { $0.hasPrefix("library-cold-quarantine-") }
    try require(f4QuarantineFilesAfterReload == [quarantineURL.lastPathComponent], "F4 subsequent load created extra quarantine file: \(f4QuarantineFilesAfterReload)")

    // --- Finding 5: Dual-fault recovery (missing library.json + legacy unversioned library-previous.json older than library-cold.json) ---
    try wipeRoot()
    let pOld = Project(name: "OldProject", path: "/Users/synthetic/old-project")
    let pNew = Project(name: "NewProject", path: "/Users/synthetic/new-project")

    let hotOld = makeChat(title: "Hot old", projectID: pOld.id, archived: false)
    let coldOld = makeChat(title: "Cold old", projectID: pOld.id, archived: true)
    var legacyLib = Library()
    legacyLib.projects = [pOld]
    legacyLib.threads = [hotOld, coldOld]
    let legacyPrevBytes = try JSONEncoder.storage.encode(legacyLib)

    let hotNew = makeChat(title: "Hot new", projectID: pNew.id, archived: false)
    let coldInNewProj = makeChat(title: "Cold in new proj", projectID: pNew.id, archived: true)
    let coldChildOfHotNew = makeChat(title: "Cold child of hot new", projectID: pNew.id, parentID: hotNew.id, archived: true, hydraHead: true)
    let coldGrandchildOfHotNew = makeChat(title: "Cold grandchild of hot new", projectID: pNew.id, parentID: coldChildOfHotNew.id, archived: true)
    var postSplitLib = Library()
    postSplitLib.projects = [pOld, pNew]
    postSplitLib.threads = [
        hotOld, coldOld,
        hotNew, coldInNewProj, coldChildOfHotNew, coldGrandchildOfHotNew,
    ]
    try require(LibraryPartitionStore.shared.writeSynchronously(postSplitLib, root: root), "F5 post-split write failed")

    try fm.removeItem(at: hotURL)
    try legacyPrevBytes.write(to: hotPrevURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    switch Storage.loadLibraryRecovering() {
    case .recovered(let rec, let skipped, let quarantine, let backup, let fromPrevious, _, _):
        try require(fromPrevious == true, "F5 expected fromPrevious == true")
        try require(backup == hotPrevURL, "F5 expected backup == hotPrevURL, got \(backup.lastPathComponent)")
        try require(skipped == 0, "F5 expected skipped == 0, got \(skipped)")
        try require(quarantine == nil, "F5 expected nil quarantine for dual-fault recovery")
        let f5QuarantineFiles = try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix("library-cold-quarantine-") }
        try require(f5QuarantineFiles.isEmpty, "F5 unexpected quarantine files: \(f5QuarantineFiles)")
        let expectedColdIDs: Set<UUID> = [
            coldOld.id, coldInNewProj.id, coldChildOfHotNew.id, coldGrandchildOfHotNew.id,
        ]
        let recThreadIDs = Set(rec.threads.map(\.id))
        try require(rec.threads.count == recThreadIDs.count, "F5 duplicate thread IDs in recovered library")
        try require(expectedColdIDs.isSubset(of: recThreadIDs), "F5 removed cold threads during dual-fault recovery: missing \(expectedColdIDs.subtracting(recThreadIDs).count)")
        try require(recThreadIDs.contains(hotOld.id), "F5 missing hotOld thread")
        let recArchivedIDs = Set(rec.threads.filter(\.isArchived).map(\.id))
        try require(recArchivedIDs == expectedColdIDs, "F5 expected all 4 cold threads preserved, got \(recArchivedIDs.count)")
    case .loaded:
        throw CheckError(message: "F5 expected .recovered for dual-fault recovery, got .loaded")
    case .failed(let err):
        throw CheckError(message: "F5 failed instead of recovering dual fault: \(err)")
    }

    print("PASS: review findings 1-5 (missing cold/hot recovery+fail-readonly, interrupted migration digest, downgrade quarantine, dual-fault recovery)")

    // --- Finding 6: Cold-from-previous dual-fault (downgraded hot + missing library-cold.json recovered from library-cold-previous.json) ---
    try wipeRoot()
    try require(LibraryPartitionStore.shared.writeSynchronously(postSplitLib, root: root), "F6 post-split write failed")
    var f6DownHot = try JSONDecoder.storage.decode(Library.self, from: Data(contentsOf: hotURL))
    f6DownHot.projects.removeAll { $0.id == pNew.id }
    f6DownHot.threads.removeAll { $0.projectID == pNew.id }
    try JSONEncoder.storage.encode(f6DownHot).write(to: hotURL, options: .atomic)
    try fm.removeItem(at: coldURL)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    switch Storage.loadLibraryRecovering() {
    case .recovered(let rec6, let skipped6, let quarantine6, _, let fromPrevious6, _, _):
        try require(fromPrevious6 == true, "F6 expected fromPrevious == true")
        try require(skipped6 == 0 && quarantine6 == nil, "F6 expected 0 skipped/quarantined when cold came from previous")
        let rec6ColdIDs = Set(rec6.threads.filter(\.isArchived).map(\.id))
        try require(rec6ColdIDs.count == 4, "F6 must preserve all 4 cold threads when cold recovered from previous")
    default:
        throw CheckError(message: "F6 expected .recovered from cold previous without downgrade deletion")
    }

    // --- Finding 7: Compound recovery (hot workspace repair + cold downgrade quarantine preserves BOTH backups and quarantines) ---
    try wipeRoot()
    try require(LibraryPartitionStore.shared.writeSynchronously(postSplitLib, root: root), "F7 post-split write failed")
    var f7DownHotObj = try JSONSerialization.jsonObject(with: Data(contentsOf: hotURL)) as! [String: Any]
    f7DownHotObj.removeValue(forKey: "writeGeneration")
    f7DownHotObj.removeValue(forKey: "hasColdPartition")
    // Delete pNew and hotNew (simulating downgrade deletion -> 3 cold threads in pNew/hotNew will be quarantined)
    if var rawProjects = f7DownHotObj["projects"] as? [[String: Any]] {
        rawProjects.removeAll { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == pNew.id }
        f7DownHotObj["projects"] = rawProjects
    }
    if var rawThreads = f7DownHotObj["threads"] as? [[String: Any]] {
        rawThreads.removeAll { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == hotNew.id }
        // Inject repairable workspace damage on surviving hotOld (ready worktree with empty worktreePath -> skipped == 0, hot quarantine != nil)
        for i in rawThreads.indices {
            if (rawThreads[i]["id"] as? String).flatMap(UUID.init(uuidString:)) == hotOld.id {
                rawThreads[i]["worktreePath"] = ""
                rawThreads[i]["controlWorkspace"] = [
                    "mode": "worktree",
                    "phase": "ready",
                    "enforcesExecutionReadiness": true,
                ]
            }
        }
        f7DownHotObj["threads"] = rawThreads
    }
    try JSONSerialization.data(withJSONObject: f7DownHotObj, options: [.prettyPrinted, .sortedKeys]).write(to: hotURL, options: .atomic)
    LibraryPartitionStore.shared.resetCachedState(for: root)

    let f7Load = Storage.loadLibraryRecovering()
    switch f7Load {
    case .recovered(let rec7, let skipped7, let qPrimary, let bPrimary, let fromPrev7, let qSecondary, let bSecondary):
        try require(!fromPrev7, "F7 expected fromPrevious == false")
        try require(skipped7 == 3, "F7 expected skipped == 3 (3 cold threads from deleted pNew/hotNew), got \(skipped7)")
        try require(bPrimary.lastPathComponent.hasPrefix("library-before-recovery-"), "F7 primary backup must be hot backup: \(bPrimary.lastPathComponent)")
        guard let bSecondary else { throw CheckError(message: "F7 missing secondary cold backup") }
        try require(bSecondary.lastPathComponent.hasPrefix("library-cold-before-recovery-"), "F7 secondary backup must be cold backup: \(bSecondary.lastPathComponent)")
        guard let qPrimary, let qSecondary else { throw CheckError(message: "F7 missing primary or secondary quarantine URL") }
        try require(qPrimary.lastPathComponent.hasPrefix("library-quarantine-"), "F7 primary quarantine must be hot quarantine: \(qPrimary.lastPathComponent)")
        try require(qSecondary.lastPathComponent.hasPrefix("library-cold-quarantine-"), "F7 secondary quarantine must be cold quarantine: \(qSecondary.lastPathComponent)")
        try require(f7Load.recoveryBackups == [bPrimary, bSecondary], "F7 recoveryBackups mismatch")
        try require(f7Load.recoveryQuarantines == [qPrimary, qSecondary], "F7 recoveryQuarantines mismatch")
        try require(fm.fileExists(atPath: bPrimary.path) && fm.fileExists(atPath: bSecondary.path), "F7 backup files missing on disk")
        try require(fm.fileExists(atPath: qPrimary.path) && fm.fileExists(atPath: qSecondary.path), "F7 quarantine files missing on disk")
        try require(Set(rec7.threads.map(\.id)) == [hotOld.id, coldOld.id], "F7 unexpected surviving threads")
    default:
        throw CheckError(message: "F7 expected compound .recovered")
    }
}

func runRehearseCopy() throws {
    var currentStage = "init"
    do {
        try runRehearseCopyImpl(&currentStage)
    } catch let error as CheckError {
        throw error
    } catch {
        throw CheckError(message: "rehearse_copy failed at stage=\(currentStage)")
    }
}

private func runRehearseCopyImpl(_ currentStage: inout String) throws {
    let root = Storage.root
    let fm = FileManager.default
    let hotURL = LibraryPartitionStore.hotURL(for: root)
    let coldURL = LibraryPartitionStore.coldURL(for: root)

    func fileSize(_ url: URL) -> Int {
        (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
    }

    func countQuarantined() -> Int {
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return 0 }
        var total = 0
        for name in names where name.hasPrefix("library-cold-quarantine-") || name.hasPrefix("library-quarantine-") {
            let url = root.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            total += (object["projects"] as? [Any])?.count ?? 0
            total += (object["threads"] as? [Any])?.count ?? 0
        }
        return total
    }

    func reportStage(_ stage: String, library: Library, quarantinedCount: Int, removedCount: Int) {
        let projects = library.projects.count
        let totalThreads = library.threads.count
        let archivedThreads = library.threads.filter(\.isArchived).count
        let hotBytes = fileSize(hotURL)
        let coldBytes = fileSize(coldURL)
        print("rehearse_stage=\(stage) projects=\(projects) total_threads=\(totalThreads) archived_threads=\(archivedThreads) hot_bytes=\(hotBytes) cold_bytes=\(coldBytes) quarantined_count=\(quarantinedCount) removed_count=\(removedCount)")
    }

    // Stage 1: initial_load
    currentStage = "initial_load"
    LibraryPartitionStore.shared.resetCachedState(for: root)
    let initial: Library
    switch Storage.loadLibraryRecovering() {
    case .loaded(let loaded):
        initial = loaded
        let quarantined = countQuarantined()
        reportStage("initial_load", library: initial, quarantinedCount: quarantined, removedCount: 0)
        try require(quarantined == 0, "initial_load quarantined_count=\(quarantined)")
    case .recovered(let recovered, let skipped, _, _, _, _, _):
        let quarantined = max(skipped, countQuarantined())
        reportStage("initial_load", library: recovered, quarantinedCount: quarantined, removedCount: 0)
        throw CheckError(message: "initial_load returned recovered (skipped=\(skipped), quarantined=\(quarantined))")
    case .failed:
        throw CheckError(message: "initial_load returned failed")
    }

    let initialProjectIDs = Set(initial.projects.map(\.id))
    let initialThreadIDs = Set(initial.threads.map(\.id))
    let initialArchivedIDs = Set(initial.threads.filter(\.isArchived).map(\.id))
    let initialActiveIDs = Set(initial.threads.filter { !$0.isArchived }.map(\.id))
    try require(initial.projects.count == initialProjectIDs.count, "initial_load duplicate project IDs")
    try require(initial.threads.count == initialThreadIDs.count, "initial_load duplicate thread IDs")

    let normalizedInitial = try JSONDecoder.storage.decode(Library.self, from: JSONEncoder.storage.encode(initial))
    let expectedProjectsByID = Dictionary(uniqueKeysWithValues: normalizedInitial.projects.map { ($0.id, $0) })
    let expectedThreadsByID = Dictionary(uniqueKeysWithValues: normalizedInitial.threads.map { ($0.id, $0) })

    func assertParity(stage: String, actual: Library, quarantinedCount: Int, removedCount: Int) throws {
        try require(quarantinedCount == 0, "\(stage) quarantined_count=\(quarantinedCount)")
        try require(removedCount == 0, "\(stage) removed_count=\(removedCount)")
        let actualProjectIDs = Set(actual.projects.map(\.id))
        try require(actual.projects.count == actualProjectIDs.count, "\(stage) duplicate project IDs")
        try require(actual.projects.count == expectedProjectsByID.count, "\(stage) project count mismatch: got \(actual.projects.count), expected \(expectedProjectsByID.count)")
        try require(actualProjectIDs == initialProjectIDs, "\(stage) project ID set mismatch")
        let actualProjectsByID = Dictionary(uniqueKeysWithValues: actual.projects.map { ($0.id, $0) })
        try require(actualProjectsByID == expectedProjectsByID, "\(stage) project payload mismatch")

        let actualThreadIDs = Set(actual.threads.map(\.id))
        try require(actual.threads.count == actualThreadIDs.count, "\(stage) duplicate thread IDs")
        try require(actual.threads.count == expectedThreadsByID.count, "\(stage) thread count mismatch: got \(actual.threads.count), expected \(expectedThreadsByID.count)")
        try require(actualThreadIDs == initialThreadIDs, "\(stage) thread ID set mismatch")
        let actualArchivedIDs = Set(actual.threads.filter(\.isArchived).map(\.id))
        try require(actualArchivedIDs == initialArchivedIDs, "\(stage) archived thread ID set mismatch")
        let actualThreadsByID = Dictionary(uniqueKeysWithValues: actual.threads.map { ($0.id, $0) })
        try require(actualThreadsByID == expectedThreadsByID, "\(stage) thread payload mismatch")
    }

    // Partitioned writeSynchronously -> Stage 2: reloaded_split
    currentStage = "reloaded_split"
    try require(LibraryPartitionStore.shared.writeSynchronously(initial, root: root), "partitioned writeSynchronously failed")
    let hotAfterSplit = try inspectHot(at: root)
    try require(hotAfterSplit.writeGeneration != nil, "reloaded_split hot writeGeneration missing")
    try require(hotAfterSplit.threads.count == initialActiveIDs.count, "reloaded_split hot thread count mismatch: got \(hotAfterSplit.threads.count), expected \(initialActiveIDs.count)")
    if !initialArchivedIDs.isEmpty || fm.fileExists(atPath: coldURL.path) {
        let coldAfterSplit = try inspectCold(at: root)
        try require(coldAfterSplit.writeGeneration != nil, "reloaded_split cold writeGeneration missing")
        try require(coldAfterSplit.threads.count == initialArchivedIDs.count, "reloaded_split cold thread count mismatch: got \(coldAfterSplit.threads.count), expected \(initialArchivedIDs.count)")
    }

    LibraryPartitionStore.shared.resetCachedState(for: root)
    switch Storage.loadLibraryRecovering() {
    case .loaded(let reloadedSplit):
        let removed = initialThreadIDs.subtracting(Set(reloadedSplit.threads.map(\.id))).count
            + initialProjectIDs.subtracting(Set(reloadedSplit.projects.map(\.id))).count
        let quarantined = countQuarantined()
        reportStage("reloaded_split", library: reloadedSplit, quarantinedCount: quarantined, removedCount: removed)
        try assertParity(stage: "reloaded_split", actual: reloadedSplit, quarantinedCount: quarantined, removedCount: removed)
    case .recovered(let recovered, let skipped, _, _, _, _, _):
        let removed = initialThreadIDs.subtracting(Set(recovered.threads.map(\.id))).count
            + initialProjectIDs.subtracting(Set(recovered.projects.map(\.id))).count
        let quarantined = max(skipped, countQuarantined())
        reportStage("reloaded_split", library: recovered, quarantinedCount: quarantined, removedCount: removed)
        throw CheckError(message: "reloaded_split returned recovered (skipped=\(skipped), quarantined=\(quarantined), removed=\(removed))")
    case .failed:
        throw CheckError(message: "reloaded_split returned failed")
    }

    // Simulate downgraded old build saving hot Library (stripping writeGeneration & hasColdPartition) -> Stage 3: reloaded_after_downgrade
    currentStage = "reloaded_after_downgrade"
    let coldBytesBeforeDowngrade: Data? = fm.fileExists(atPath: coldURL.path) ? try Data(contentsOf: coldURL) : nil
    let downgradedHot = try JSONDecoder.storage.decode(Library.self, from: Data(contentsOf: hotURL))
    try JSONEncoder.storage.encode(downgradedHot).write(to: hotURL, options: .atomic)
    let hotAfterDowngrade = try inspectHot(at: root)
    try require(hotAfterDowngrade.writeGeneration == nil, "downgraded hot file retained writeGeneration")
    try require(hotAfterDowngrade.hasColdPartition == nil, "downgraded hot file retained hasColdPartition")
    if let coldBytesBeforeDowngrade {
        try require(try Data(contentsOf: coldURL) == coldBytesBeforeDowngrade, "downgrade modified cold file")
    }

    LibraryPartitionStore.shared.resetCachedState(for: root)
    switch Storage.loadLibraryRecovering() {
    case .loaded(let reloadedAfterDowngrade):
        let removed = initialThreadIDs.subtracting(Set(reloadedAfterDowngrade.threads.map(\.id))).count
            + initialProjectIDs.subtracting(Set(reloadedAfterDowngrade.projects.map(\.id))).count
        let quarantined = countQuarantined()
        reportStage("reloaded_after_downgrade", library: reloadedAfterDowngrade, quarantinedCount: quarantined, removedCount: removed)
        try assertParity(stage: "reloaded_after_downgrade", actual: reloadedAfterDowngrade, quarantinedCount: quarantined, removedCount: removed)
    case .recovered(let recovered, let skipped, _, _, _, _, _):
        let removed = initialThreadIDs.subtracting(Set(recovered.threads.map(\.id))).count
            + initialProjectIDs.subtracting(Set(recovered.projects.map(\.id))).count
        let quarantined = max(skipped, countQuarantined())
        reportStage("reloaded_after_downgrade", library: recovered, quarantinedCount: quarantined, removedCount: removed)
        throw CheckError(message: "reloaded_after_downgrade returned recovered (skipped=\(skipped), quarantined=\(quarantined), removed=\(removed))")
    case .failed:
        throw CheckError(message: "reloaded_after_downgrade returned failed")
    }
    DiskWriter.shared.waitForQueuedWrites()
}

/// Chats of the retired Cursor CLI (stored provider "cursor") read back as Grok Build chats that
/// cannot resume Cursor's session or models; Grok Build's own chats keep theirs.
func runRetiredProviders() throws {
    try require(ProviderKind(storedValue: "cursor") == .grok, "stored cursor should read as grok")
    try require(ProviderKind(storedValue: "opencodeGo") == .opencode, "stored opencodeGo should read as opencode")
    try require(ProviderKind(storedValue: "grok") == .grok, "stored grok should stay grok")
    try require(ProviderKind(storedValue: "no-such-provider") == nil, "an unknown stored provider must not decode")
    try require(ProviderKind(rawValue: "cursor") == nil, "cursor must not be a live provider")
    let decodedKinds = try JSONDecoder.storage.decode([ProviderKind].self, from: Data(#"["cursor","grok"]"#.utf8))
    try require(decodedKinds == [.grok, .grok], "decoded providers should map cursor to grok, got \(decodedKinds)")

    /// The thread as an older Tivano stored it: `provider` (and a staged switch's origin) raw.
    func stored(_ thread: ChatThread, provider: String, origin: String? = nil) throws -> ChatThread {
        guard var object = try JSONSerialization.jsonObject(with: JSONEncoder.storage.encode(thread)) as? [String: Any] else {
            throw CheckError(message: "thread did not encode as a JSON object")
        }
        try require(object["provider"] as? String == thread.provider.rawValue, "encoded thread lacks its provider")
        object["provider"] = provider
        if let origin {
            guard var switchOrigin = object["pendingProviderSwitch"] as? [String: Any] else {
                throw CheckError(message: "encoded thread lacks pendingProviderSwitch")
            }
            switchOrigin["provider"] = origin
            object["pendingProviderSwitch"] = switchOrigin
        }
        return try JSONDecoder.storage.decode(ChatThread.self, from: JSONSerialization.data(withJSONObject: object))
    }

    var cursorChat = ChatThread(projectID: nil, provider: .grok, model: "gpt-5", effort: "high", runtimeMode: .supervised, fastMode: true)
    cursorChat.title = "Cursor chat"
    cursorChat.hasStartedTurn = true
    cursorChat.providerSessionID = "cursor-session-1"
    cursorChat.providerResumeAt = "cursor-turn-9"
    cursorChat.providerForkPending = true
    let migrated = try stored(cursorChat, provider: "cursor")
    try require(migrated.id == cursorChat.id && migrated.title == "Cursor chat" && migrated.hasStartedTurn, "cursor chat lost its identity")
    try require(migrated.provider == .grok, "cursor chat should read as grok, got \(migrated.provider)")
    try require(migrated.model == nil && migrated.effort == nil && !migrated.fastMode, "cursor chat kept Cursor's model choice")
    try require(migrated.providerSessionID == nil && migrated.providerResumeAt == nil && !migrated.providerForkPending,
                "cursor chat kept Cursor's session")
    try require(migrated.cursorChatHandoffPending, "a started cursor chat should hand its history to Grok Build")
    let resaved = try JSONDecoder.storage.decode(ChatThread.self, from: JSONEncoder.storage.encode(migrated))
    try require(resaved.provider == .grok && resaved.cursorChatHandoffPending && resaved.model == nil,
                "the pending handoff did not survive a save")

    var unstarted = cursorChat
    unstarted.hasStartedTurn = false
    let fresh = try stored(unstarted, provider: "cursor")
    try require(fresh.provider == .grok && fresh.model == nil && !fresh.cursorChatHandoffPending, "an unstarted cursor chat needs no handoff")

    var grokChat = ChatThread(projectID: nil, provider: .grok, model: "grok-4", effort: "high", runtimeMode: .supervised, fastMode: true)
    grokChat.hasStartedTurn = true
    grokChat.providerSessionID = "grok-session-1"
    grokChat.sameModelEfforts = ["grok/grok-4": "low"]
    let kept = try stored(grokChat, provider: "grok")
    try require(kept.model == "grok-4" && kept.effort == "high" && kept.fastMode, "a grok chat lost its model choice")
    try require(kept.sameModelEfforts == ["grok/grok-4": "low"] && fresh.sameModelEfforts.isEmpty, "a chat lost its sub-agent effort")
    try require(kept.providerSessionID == "grok-session-1" && !kept.cursorChatHandoffPending, "a grok chat lost its session")

    var switching = ChatThread(projectID: nil, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    switching.hasStartedTurn = true
    switching.pendingProviderSwitch = ProviderSwitchOrigin(
        provider: .grok, model: "gpt-5", effort: "high", fastMode: true, dshMode: nil,
        runtimeMode: switching.runtimeMode, interactionMode: switching.interactionMode,
        chimeraHydraSnapshot: nil, chimeraEnabled: false, hydraEnabled: switching.hydraEnabled,
        hydraEnabledIsExplicit: switching.hydraEnabledIsExplicit, hydraPairID: nil, temporaryHydraPair: nil,
        providerSessionID: "cursor-session-4", providerResumeAt: "cursor-turn-2", providerForkPending: true)
    let undo = try stored(switching, provider: "claude", origin: "cursor")
    try require(undo.provider == .claude && undo.model == "claude-opus-4-6" && !undo.cursorChatHandoffPending,
                "a chat switching away from Cursor changed its target")
    guard let origin = undo.pendingProviderSwitch else { throw CheckError(message: "staged switch from cursor was dropped") }
    try require(origin.provider == .grok && origin.model == nil && origin.effort == nil && !origin.fastMode,
                "staged switch kept Cursor's model choice")
    try require(origin.providerSessionID == nil && origin.providerResumeAt == nil && !origin.providerForkPending,
                "staged switch kept Cursor's session")

    // A whole library as an older Tivano left it: one active and one archived Cursor chat.
    let root = Storage.root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var library = makeSmallLibrary()
    for index in [0, 3] {
        library.threads[index].provider = .grok
        library.threads[index].model = "gpt-5"
        library.threads[index].fastMode = true
        library.threads[index].providerSessionID = "cursor-session-\(index)"
    }
    let retiredIDs = [library.threads[0].id, library.threads[3].id]
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "seed write failed")
    var rewritten = 0
    for url in [LibraryPartitionStore.hotURL(for: root), LibraryPartitionStore.coldURL(for: root)] {
        guard var file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              var threads = file["threads"] as? [[String: Any]] else {
            throw CheckError(message: "\(url.lastPathComponent) has no threads array")
        }
        for index in threads.indices where retiredIDs.map(\.uuidString).contains(threads[index]["id"] as? String ?? "") {
            threads[index]["provider"] = "cursor"
            rewritten += 1
        }
        file["threads"] = threads
        try JSONSerialization.data(withJSONObject: file).write(to: url, options: .atomic)
    }
    try require(rewritten == 2, "expected to store 2 chats as cursor, stored \(rewritten)")
    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let loaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "a library with Cursor chats did not load cleanly")
    }
    try require(loaded.threads.count == 6, "library lost chats: \(loaded.threads.count)")
    for id in retiredIDs {
        guard let thread = loaded.threads.first(where: { $0.id == id }) else {
            throw CheckError(message: "Cursor chat \(id) missing after load")
        }
        try require(thread.provider == .grok && thread.model == nil && !thread.fastMode && thread.providerSessionID == nil
                    && thread.cursorChatHandoffPending, "Cursor chat \(id) did not become a pending Grok Build handoff")
    }
    try require(loaded.threads.filter { !retiredIDs.contains($0.id) }.allSatisfy {
        $0.provider == .claude && $0.model == "claude-opus-4-6" && !$0.cursorChatHandoffPending
    }, "other chats changed while loading Cursor chats")
    try require(LibraryPartitionStore.shared.writeSynchronously(loaded, root: root), "rewrite after load failed")
    let hot = try inspectHot(at: root)
    try require(hot.threads.first(where: { $0.id == retiredIDs[0] }).map { $0.provider == .grok && $0.cursorChatHandoffPending } == true,
                "the rewritten library did not keep the Grok Build handoff")
    print("retired_providers: ok")
}

/// Workspace membership survives the hot/cold split, and a library written before
/// workspaceRef existed decodes with nil membership.
func runWorkspaceRefRoundTrip() throws {
    let root = Storage.root
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)

    let project = Project(name: "WorkspaceProject", path: "/Users/synthetic/workspace-project")
    let workspaceID = UUID()
    let taskID = UUID()
    let mainRef = WorkspaceRef(workspaceID: workspaceID, taskID: nil)
    let taskRef = WorkspaceRef(workspaceID: workspaceID, taskID: taskID)

    var mainThread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    mainThread.title = "Workspace main thread"
    mainThread.hasStartedTurn = true
    mainThread.isArchived = false
    mainThread.workspaceRef = mainRef

    var taskThread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    taskThread.title = "Workspace task thread"
    taskThread.hasStartedTurn = true
    taskThread.isArchived = true
    taskThread.workspaceRef = taskRef

    var library = Library()
    library.projects = [project]
    library.threads = [mainThread, taskThread]
    try require(LibraryPartitionStore.shared.writeSynchronously(library, root: root), "workspaceRef seed write failed")

    let hot = try inspectHot(at: root)
    let cold = try inspectCold(at: root)
    try require(hot.threads.count == 1 && hot.threads[0].id == mainThread.id, "workspaceRef main thread not in hot partition")
    try require(cold.threads.count == 1 && cold.threads[0].id == taskThread.id, "workspaceRef task thread not in cold partition")
    try require(hot.threads[0].workspaceRef == mainRef, "main thread workspaceRef lost in hot partition")
    try require(cold.threads[0].workspaceRef == taskRef, "task thread workspaceRef lost in cold partition")
    try require(hot.threads[0].workspaceRef?.isMainThread == true && cold.threads[0].workspaceRef?.isMainThread == false,
                "workspaceRef main/task roles changed in the partition")

    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let loaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "library with workspaceRef did not load cleanly")
    }
    try require(loaded.threads.count == 2, "workspaceRef library lost threads: \(loaded.threads.count)")
    let loadedMain = loaded.threads.first(where: { $0.id == mainThread.id })
    let loadedTask = loaded.threads.first(where: { $0.id == taskThread.id })
    try require(loadedMain?.workspaceRef == mainRef, "main thread workspaceRef lost after load")
    try require(loadedTask?.workspaceRef == taskRef, "task thread workspaceRef lost after load")

    // A library written before the key existed decodes with workspaceRef nil.
    for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
        try fm.removeItem(at: item)
    }
    LibraryPartitionStore.shared.resetCachedState(for: root)

    var legacyThread = ChatThread(projectID: project.id, provider: .claude, model: "claude-opus-4-6", effort: "medium", runtimeMode: .supervised)
    legacyThread.title = "Legacy thread"
    legacyThread.hasStartedTurn = true
    legacyThread.isArchived = false
    var legacyLibrary = Library()
    legacyLibrary.projects = [project]
    legacyLibrary.threads = [legacyThread]
    guard var object = try JSONSerialization.jsonObject(with: JSONEncoder.storage.encode(legacyLibrary)) as? [String: Any],
          var threads = object["threads"] as? [[String: Any]], threads.count == 1 else {
        throw CheckError(message: "legacy library did not encode as one thread")
    }
    threads[0].removeValue(forKey: "workspaceRef")
    object["threads"] = threads
    try JSONSerialization.data(withJSONObject: object).write(to: Storage.libraryURL, options: .atomic)

    LibraryPartitionStore.shared.resetCachedState(for: root)
    guard case .loaded(let legacyLoaded) = Storage.loadLibraryRecovering() else {
        throw CheckError(message: "library without workspaceRef did not load cleanly")
    }
    try require(legacyLoaded.threads.count == 1 && legacyLoaded.threads[0].id == legacyThread.id,
                "legacy library lost its thread")
    try require(legacyLoaded.threads[0].workspaceRef == nil,
                "a library written without workspaceRef decoded with a value")
    print("PASS: workspaceRef survives hot/cold round trip; legacy library without the key decodes nil")
}

@main
struct LibrarySplitHarness {
    static func main() async {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            fputs("usage: library-split-checks <scenario> --control-replay <dir>\n", stderr)
            exit(2)
        }
        let scenario = args[1]
        do {
            switch scenario {
            case "benchmark":
                try await runBenchmark()
            case "moves":
                try runMovesAndCrashes()
            case "downgrade":
                try runDowngradeReupgrade()
            case "attachments":
                try await runColdAttachments()
            case "corruption":
                try runCorruption()
            case "review_findings":
                try runReviewFindings()
            case "retired_providers":
                try runRetiredProviders()
            case "workspace_ref":
                try runWorkspaceRefRoundTrip()
            case "rehearse_copy":
                try runRehearseCopy()
            case "negative":
                try runNegativeControl()
            default:
                throw CheckError(message: "Unknown scenario: \(scenario)")
            }
        } catch {
            fputs("FAIL [\(scenario)]: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


REHEARSE_REQUIRED_FILES = ("library.json",)
REHEARSE_OPTIONAL_FILES = (
    "library-cold.json",
    "library-previous.json",
    "library-cold-previous.json",
    "hydra-reports.sqlite",
    "hydra-reports.sqlite-wal",
)
REHEARSE_STAGES = ("initial_load", "reloaded_split", "reloaded_after_downgrade")
REHEARSE_LINE_RE = re.compile(
    r"^rehearse_stage=(initial_load|reloaded_split|reloaded_after_downgrade) "
    r"projects=(\d+) total_threads=(\d+) archived_threads=(\d+) "
    r"hot_bytes=(\d+) cold_bytes=(\d+) quarantined_count=(\d+) removed_count=(\d+)$"
)


def resolve_toolchain() -> tuple[str, str, str]:
    swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    arch = platform.machine().strip()
    assert swiftc and sdk and arch, "failed to resolve swiftc/sdk/arch"
    return swiftc, sdk, arch


def collect_sources() -> list[str]:
    core_dir = ROOT / "Tivano" / "Core"
    files = [str(p) for p in sorted(core_dir.rglob("*.swift")) if p.is_file()]
    store_files = [
        ROOT / "Tivano" / "Services" / "Store" / "Storage.swift",
        ROOT / "Tivano" / "Services" / "Store" / "LibraryPartitionStore.swift",
        ROOT / "Tivano" / "Services" / "Store" / "HydraReportStore.swift",
        ROOT / "Tivano" / "Services" / "Store" / "ControlHistoryReader.swift",
        ROOT / "Tivano" / "Services" / "Store" / "ThreadSearchIndex.swift",
        ROOT / "Tivano" / "Services" / "Store" / "DocumentPrefetch.swift",
    ]
    for path in store_files:
        assert path.is_file(), f"missing required source file: {path}"
        files.append(str(path))
    return files


def _paths_overlap(a: Path, b: Path) -> bool:
    return a == b or b in a.parents or a in b.parents


def _casefold_path(path: Path) -> Path:
    return Path(*[part.lower() for part in path.parts])


def check_forbidden_rehearse_path(resolved: Path) -> None:
    resolved_ci = _casefold_path(resolved)
    forbidden_roots = {ROOT.resolve()}
    try:
        common = subprocess.check_output(
            ["git", "-C", str(ROOT), "rev-parse", "--path-format=absolute", "--git-common-dir"],
            text=True, stderr=subprocess.DEVNULL, timeout=10,
        ).strip()
        if common:
            common_path = Path(common).resolve(strict=False)
            forbidden_roots.add(common_path)
            forbidden_roots.add(common_path.parent)
        wt_out = subprocess.check_output(
            ["git", "-C", str(ROOT), "worktree", "list", "--porcelain"],
            text=True, stderr=subprocess.DEVNULL, timeout=10,
        )
        for line in wt_out.splitlines():
            if line.startswith("worktree "):
                forbidden_roots.add(Path(line[len("worktree "):].strip()).resolve(strict=False))
    except (OSError, subprocess.SubprocessError):
        pass
    for repo_root in forbidden_roots:
        if _paths_overlap(resolved_ci, _casefold_path(repo_root)):
            raise ValueError("path overlaps repository/worktree root")

    home_resolved = Path.home().resolve()
    home_ci = _casefold_path(home_resolved)
    if resolved_ci == home_ci or resolved_ci in home_ci.parents:
        raise ValueError("path contains home directory (~/.tivano* and ~/Library/Application Support/Tivano*)")

    app_support_ci = _casefold_path((home_resolved / "Library" / "Application Support").resolve(strict=False))
    if resolved_ci == app_support_ci or resolved_ci in app_support_ci.parents:
        raise ValueError("path contains ~/Library/Application Support/Tivano*")
    if app_support_ci in resolved_ci.parents:
        first_child = resolved_ci.relative_to(app_support_ci).parts[0]
        if first_child.startswith("tivano"):
            raise ValueError("path overlaps ~/Library/Application Support/Tivano*")

    if home_ci in resolved_ci.parents:
        first_home_child = resolved_ci.relative_to(home_ci).parts[0]
        if first_home_child.startswith(".tivano"):
            raise ValueError("path overlaps ~/.tivano*")


def validate_rehearse_copy_dir(copy_dir_arg: str) -> Path:
    raw = Path(copy_dir_arg).expanduser()
    try:
        st = os.lstat(raw)
    except OSError as exc:
        raise ValueError("external copy directory does not exist or cannot be inspected") from exc
    if stat.S_ISLNK(st.st_mode):
        raise ValueError("symlink directory is not allowed")
    if not stat.S_ISDIR(st.st_mode):
        raise ValueError("path is not a directory")
    resolved = raw.resolve(strict=True)
    check_forbidden_rehearse_path(resolved)
    return resolved


def _copy_regular_non_symlink(src: Path, dst: Path) -> None:
    st = os.lstat(src)
    if stat.S_ISLNK(st.st_mode):
        raise ValueError(f"symlink index file is not allowed: {src.name}")
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f"non-regular index file is not allowed: {src.name}")
    fd = os.open(src, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            raise ValueError(f"non-regular index file is not allowed: {src.name}")
        with os.fdopen(fd, "rb") as reader, dst.open("wb") as writer:
            fd = -1
            shutil.copyfileobj(reader, writer)
    finally:
        if fd >= 0:
            os.close(fd)


def validate_rehearse_copy_files(copy_dir: Path) -> None:
    for name in REHEARSE_REQUIRED_FILES:
        src = copy_dir / name
        if not os.path.lexists(src):
            raise ValueError(f"missing required index file: {name}")
        st = os.lstat(src)
        if stat.S_ISLNK(st.st_mode):
            raise ValueError(f"symlink index file is not allowed: {name}")
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"non-regular index file is not allowed: {name}")
    for name in REHEARSE_OPTIONAL_FILES:
        src = copy_dir / name
        if os.path.lexists(src):
            st = os.lstat(src)
            if stat.S_ISLNK(st.st_mode):
                raise ValueError(f"symlink index file is not allowed: {name}")
            if not stat.S_ISREG(st.st_mode):
                raise ValueError(f"non-regular index file is not allowed: {name}")


def stage_rehearse_copy_files(copy_dir: Path, staging_storage: Path) -> None:
    for name in REHEARSE_REQUIRED_FILES:
        src = copy_dir / name
        if not os.path.lexists(src):
            raise ValueError(f"missing required index file: {name}")
        _copy_regular_non_symlink(src, staging_storage / name)
    for name in REHEARSE_OPTIONAL_FILES:
        src = copy_dir / name
        if os.path.lexists(src):
            _copy_regular_non_symlink(src, staging_storage / name)


def run_rehearse_copy(binary: Path, copy_dir_arg: str, *, emit_stdout: bool) -> list[str]:
    copy_dir = validate_rehearse_copy_dir(copy_dir_arg)
    staging_dir = Path(tempfile.mkdtemp(prefix=".rehearse-replay-", dir=copy_dir))
    try:
        staging_storage = staging_dir / "storage"
        staging_storage.mkdir()
        stage_rehearse_copy_files(copy_dir, staging_storage)
        result = subprocess.run(
            [str(binary), "rehearse_copy", "--control-replay", str(staging_dir)],
            cwd=staging_dir,
            capture_output=True,
            text=True,
            timeout=120,
        )
        valid_lines: list[str] = []
        for raw_line in result.stdout.splitlines():
            line = raw_line.strip()
            if not line:
                continue
            if not REHEARSE_LINE_RE.match(line):
                raise RuntimeError("rehearse_copy emitted unexpected non-numeric output")
            valid_lines.append(line)
        if emit_stdout:
            for line in valid_lines:
                print(line)
        if result.returncode != 0:
            sanitized = [
                ln.strip() for ln in result.stderr.splitlines()
                if ln.strip().startswith("FAIL [rehearse_copy]:")
            ]
            detail = sanitized[-1] if sanitized else f"exit {result.returncode}"
            raise RuntimeError(detail)
        actual_stages = tuple(REHEARSE_LINE_RE.match(line).group(1) for line in valid_lines)
        if actual_stages != REHEARSE_STAGES:
            raise RuntimeError(f"rehearse_copy stage sequence mismatch: got {actual_stages}")
        return valid_lines
    finally:
        if staging_dir.exists():
            shutil.rmtree(staging_dir)


def _write_synthetic_monolithic_copy(copy_dir: Path) -> None:
    p1_id = str(uuid.uuid4()).upper()
    p2_id = str(uuid.uuid4()).upper()
    lead_active_id = str(uuid.uuid4()).upper()
    lead_archived_id = str(uuid.uuid4()).upper()
    ts = "2026-11-30T00:00:00Z"
    payload = {
        "projects": [
            {"id": p1_id, "name": "SynthProjA", "path": "/Users/synthetic/proj-a", "addedAt": ts},
            {"id": p2_id, "name": "SynthProjB", "path": "/Users/synthetic/proj-b", "addedAt": ts},
        ],
        "threads": [
            {
                "id": lead_active_id,
                "projectID": p1_id,
                "title": "Active Lead",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "claude",
                "hasStartedTurn": True,
                "claudeUsesDefaultAccount": True,
                "isArchived": False,
            },
            {
                "id": str(uuid.uuid4()).upper(),
                "projectID": p1_id,
                "parentThreadID": lead_active_id,
                "title": "Active Helper",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "claude",
                "hasStartedTurn": True,
                "claudeUsesDefaultAccount": True,
                "isArchived": False,
            },
            {
                "id": str(uuid.uuid4()).upper(),
                "projectID": p2_id,
                "title": "Active Standalone B",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "codex",
                "hasStartedTurn": True,
                "isArchived": False,
            },
            {
                "id": lead_archived_id,
                "projectID": p1_id,
                "title": "Archived Lead",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "claude",
                "hasStartedTurn": True,
                "claudeUsesDefaultAccount": True,
                "isArchived": True,
            },
            {
                "id": str(uuid.uuid4()).upper(),
                "projectID": p1_id,
                "parentThreadID": lead_archived_id,
                "title": "Archived Helper",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "claude",
                "hasStartedTurn": True,
                "claudeUsesDefaultAccount": True,
                "isArchived": True,
            },
            {
                "id": str(uuid.uuid4()).upper(),
                "projectID": p2_id,
                "title": "Archived Misc B",
                "createdAt": ts,
                "updatedAt": ts,
                "provider": "codex",
                "hasStartedTurn": True,
                "isArchived": True,
            },
        ],
    }
    (copy_dir / "library.json").write_text(json.dumps(payload, sort_keys=True), encoding="utf-8")


def run_rehearse_copy_self_check(binary: Path, tmp_root: Path) -> None:
    home_resolved = Path.home().resolve()
    app_support = (home_resolved / "Library" / "Application Support").resolve(strict=False)
    forbidden_samples = [
        ROOT.resolve(),
        ROOT.resolve().parent,
        ROOT.resolve() / "sub",
        home_resolved,
        app_support,
        app_support / "Tivano",
        app_support / "Tivano Dev",
        app_support / "Tivano Preview",
        app_support / "tivano-custom",
        app_support / "TIVANO" / "nested",
        home_resolved / ".tivano",
        home_resolved / ".tivano-dev",
        home_resolved / ".tivano-preview" / "worktrees",
    ]
    for sample in forbidden_samples:
        try:
            check_forbidden_rehearse_path(sample)
        except ValueError:
            continue
        raise RuntimeError(f"--rehearse-copy self-check failed to reject forbidden path class: {sample.name}")

    synthetic_copy = tmp_root / "synthetic-copy"
    synthetic_copy.mkdir()
    _write_synthetic_monolithic_copy(synthetic_copy)
    caller_note = synthetic_copy / "caller-note.txt"
    caller_note.write_text("do-not-touch", encoding="utf-8")

    # Symlink directory must be rejected.
    symlink_dir = tmp_root / "symlink-copy"
    symlink_dir.symlink_to(synthetic_copy, target_is_directory=True)
    try:
        validate_rehearse_copy_dir(str(symlink_dir))
    except ValueError:
        pass
    else:
        raise RuntimeError("--rehearse-copy self-check failed to reject symlink directory")

    # Symlink index file must be rejected.
    symlink_file_dir = tmp_root / "symlink-file-copy"
    symlink_file_dir.mkdir()
    (symlink_file_dir / "library.json").symlink_to(synthetic_copy / "library.json")
    try:
        validate_rehearse_copy_files(symlink_file_dir)
    except ValueError:
        pass
    else:
        raise RuntimeError("--rehearse-copy self-check failed to reject symlink index file")

    original_lib_bytes = (synthetic_copy / "library.json").read_bytes()
    original_note_bytes = caller_note.read_bytes()

    lines = run_rehearse_copy(binary, str(synthetic_copy), emit_stdout=False)
    parsed: dict[str, tuple[int, ...]] = {}
    for line in lines:
        match = REHEARSE_LINE_RE.match(line)
        assert match is not None
        stage = match.group(1)
        nums = tuple(int(match.group(idx)) for idx in range(2, 9))
        parsed[stage] = nums

    for stage in REHEARSE_STAGES:
        projects, total_threads, archived_threads, hot_bytes, cold_bytes, quarantined_count, removed_count = parsed[stage]
        assert (projects, total_threads, archived_threads) == (2, 6, 3), f"unexpected counts at {stage}: {parsed[stage]}"
        assert hot_bytes > 0, f"expected hot_bytes > 0 at {stage}"
        assert quarantined_count == 0 and removed_count == 0, f"unexpected quarantine/removal at {stage}: {parsed[stage]}"
        if stage == "initial_load":
            assert cold_bytes == 0, f"expected cold_bytes == 0 at initial_load, got {cold_bytes}"
        else:
            assert cold_bytes > 0, f"expected cold_bytes > 0 at {stage}, got {cold_bytes}"

    remaining_entries = sorted(p.name for p in synthetic_copy.iterdir())
    assert remaining_entries == ["caller-note.txt", "library.json"], f"staging cleanup or caller files altered: {remaining_entries}"
    assert (synthetic_copy / "library.json").read_bytes() == original_lib_bytes, "caller library.json was modified"
    assert caller_note.read_bytes() == original_note_bytes, "caller bystander file was modified"

    corrupt_copy = tmp_root / "corrupt-copy"
    corrupt_copy.mkdir()
    (corrupt_copy / "library.json").write_text("{corrupt-json", encoding="utf-8")
    try:
        run_rehearse_copy(binary, str(corrupt_copy), emit_stdout=False)
    except RuntimeError:
        pass
    else:
        raise RuntimeError("--rehearse-copy self-check failed to reject corrupt library.json")
    assert [p.name for p in corrupt_copy.iterdir()] == ["library.json"], "corrupt --rehearse-copy left staging files behind"
    print("PASS: --rehearse-copy self-check (path/symlink guards, pass+fail staging cleanup, numeric parity)")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Offline verification and copy rehearsal for Tivano hot/cold library split."
    )
    parser.add_argument(
        "--rehearse-copy",
        metavar="EXTERNAL_COPY_DIR",
        help="Run isolated split + downgrade rehearsal on an external copy directory and print only numeric stage counts.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.rehearse_copy is not None:
        try:
            copy_dir = validate_rehearse_copy_dir(args.rehearse_copy)
            validate_rehearse_copy_files(copy_dir)
        except ValueError as exc:
            print(f"FAIL: --rehearse-copy rejected: {exc}", file=sys.stderr)
            return 1

    swiftc, sdk, arch = resolve_toolchain()
    sources = collect_sources()

    with tempfile.TemporaryDirectory(prefix="tivano-library-split-") as tmp:
        tmp_root = Path(tmp)
        harness = tmp_root / "Harness.swift"
        binary = tmp_root / "library-split-checks"
        module_cache = tmp_root / "ModuleCache"
        module_cache.mkdir()
        harness.write_text(HARNESS_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-parse-as-library",
            "-swift-version", "6",
            "-enable-upcoming-feature", "InferIsolatedConformances",
            "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-D", "DEBUG",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-name", "LibrarySplitChecks",
            "-module-cache-path", str(module_cache),
            "-lsqlite3",
            "-j", "4",
            *sources,
            str(harness),
            "-o", str(binary),
        ]
        compiled = subprocess.run(compile_cmd, cwd=ROOT, capture_output=True, text=True, timeout=150)
        if compiled.returncode != 0:
            if compiled.stdout:
                print(compiled.stdout, file=sys.stderr, end="" if compiled.stdout.endswith("\n") else "\n")
            if compiled.stderr:
                print(compiled.stderr, file=sys.stderr, end="" if compiled.stderr.endswith("\n") else "\n")
            print(f"FAIL: compilation failed (exit {compiled.returncode})", file=sys.stderr)
            return 1

        if args.rehearse_copy is not None:
            try:
                run_rehearse_copy(binary, args.rehearse_copy, emit_stdout=True)
            except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as exc:
                msg = "timeout" if isinstance(exc, subprocess.TimeoutExpired) else (str(exc) if isinstance(exc, (ValueError, RuntimeError)) else "io_error")
                print(f"FAIL: --rehearse-copy failed: {msg}", file=sys.stderr)
                return 1
            return 0

        for scenario in ("benchmark", "moves", "downgrade", "attachments", "corruption", "review_findings", "retired_providers", "workspace_ref"):
            run_dir = tmp_root / f"run-{scenario}"
            result = subprocess.run(
                [str(binary), scenario, "--control-replay", str(run_dir)],
                cwd=tmp_root,
                capture_output=True,
                text=True,
                timeout=60,
            )
            if result.stdout:
                print(result.stdout, end="" if result.stdout.endswith("\n") else "\n")
            if result.returncode != 0:
                if result.stderr:
                    print(result.stderr, file=sys.stderr, end="" if result.stderr.endswith("\n") else "\n")
                print(f"FAIL: scenario {scenario} exited {result.returncode}", file=sys.stderr)
                return 1

        # Self-negative-control: verify harness rejects a missing cold thread.
        neg_dir = tmp_root / "run-negative"
        neg = subprocess.run(
            [str(binary), "negative", "--control-replay", str(neg_dir)],
            cwd=tmp_root,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if neg.returncode == 0:
            print("FAIL: self-negative-control unexpectedly passed when a cold thread was dropped", file=sys.stderr)
            return 1
        if "Expected 1252 threads, got 1251" not in neg.stderr:
            print(f"FAIL: self-negative-control failed with unexpected stderr: {neg.stderr!r}", file=sys.stderr)
            return 1
        print("PASS: self-negative-control rejected dropped cold thread (Expected 1252 threads, got 1251)")

        try:
            run_rehearse_copy_self_check(binary, tmp_root)
        except Exception as exc:
            print(f"FAIL: --rehearse-copy self-check failed: {exc}", file=sys.stderr)
            return 1

    print("ALL LIBRARY SPLIT CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
