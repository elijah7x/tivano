#!/usr/bin/env python3
"""Offline checks for WorkspaceRules and WorkspacePrompts pure logic.

Compiles the real Workspace.swift, WorkspaceRules.swift and WorkspacePrompts.swift
with JSONValue.swift, PathIdentity.swift, the ChimeraPick prefix of Chimera.swift,
and minimal AppInfo/ProviderKind shims (the same dependency split as
workspace_ledger_checks.py) into a temporary directory. No App, network, or user
data is touched.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

if not __debug__:
    raise SystemExit("workspace engine checks require Python without -O")
sys.dont_write_bytecode = True
from library_split_checks import ROOT, resolve_toolchain

HARNESS = r'''import Darwin
import Foundation

enum AppEdition: String, Sendable { case release, dev, preview }

enum AppInfo {
    static let edition: AppEdition = .release
    static func releaseVersion(in bundle: Bundle) -> String? { nil }
}

enum ProviderKind: String, Codable, Hashable, Sendable {
    case codex, claude
    var displayName: String { rawValue }
}

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { self.description = message }
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure(message) }
}

func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: seconds)
}

func makeTask(
    workspace: UUID,
    repo: UUID,
    number: Int,
    state: WorkspaceTaskState = .queued,
    after: [Int] = [],
    createdAt: Date = Date(timeIntervalSinceReferenceDate: 1_000),
    title: String = "task",
    brief: String = "brief",
    doneWhen: String = "done",
    rolePrompt: String? = "Role prompt.",
    report: String? = nil,
    note: String? = nil
) -> WorkspaceTask {
    WorkspaceTask(
        workspaceID: workspace,
        repoID: repo,
        number: number,
        title: title,
        brief: brief,
        doneWhen: doneWhen,
        roleID: nil,
        roleName: nil,
        rolePrompt: rolePrompt,
        pick: ChimeraPick(provider: .codex, model: "gpt-5", effort: "high"),
        backup: nil,
        modelNote: nil,
        threadID: nil,
        mainTurnID: nil,
        after: after,
        state: state,
        note: note,
        report: report,
        copyPath: nil,
        branch: nil,
        baseCommit: nil,
        directiveRevision: 0,
        seenRevision: 0,
        nudges: 0,
        failures: 0,
        rounds: 0,
        resumesAt: nil,
        handedSessionID: nil,
        createdAt: createdAt,
        updatedAt: createdAt,
        startedAt: nil,
        finishedAt: nil
    )
}

func makeRepo(workspace: UUID, name: String, path: String, targetBranch: String? = "beta") -> WorkspaceRepo {
    WorkspaceRepo(workspaceID: workspace, projectID: UUID(), name: name, path: path, targetBranch: targetBranch)
}

func expectResult(
    _ text: String,
    status: WorkspaceWorkerResult.Status,
    summary: String = "",
    check: String? = nil,
    noCheckReason: String? = nil,
    question: String? = nil,
    options: [String] = []
) throws {
    let actual = WorkspacePrompts.read(text)
    let expected = WorkspaceWorkerResult(
        status: status,
        summary: summary,
        check: check,
        noCheckReason: noCheckReason,
        question: question,
        options: options
    )
    try require(actual == .result(expected), "expected \(expected), got \(actual)")
}

func testStartable() throws {
    let wsA = UUID()
    let wsB = UUID()
    let gitRepoA = makeRepo(workspace: wsA, name: "A", path: "/work/a", targetBranch: "beta")
    let gitRepoB = makeRepo(workspace: wsB, name: "B", path: "/work/b", targetBranch: "beta")

    // The limit is shared across workspaces and running tasks count towards it.
    let running1 = makeTask(workspace: wsA, repo: gitRepoA.id, number: 1, state: .running, createdAt: date(1))
    let running2 = makeTask(workspace: wsB, repo: gitRepoB.id, number: 2, state: .running, createdAt: date(2))
    let q1 = makeTask(workspace: wsA, repo: gitRepoA.id, number: 10, createdAt: date(100))
    let q2 = makeTask(workspace: wsB, repo: gitRepoB.id, number: 11, createdAt: date(200))
    let q3 = makeTask(workspace: wsA, repo: gitRepoA.id, number: 12, createdAt: date(300))
    let q4 = makeTask(workspace: wsB, repo: gitRepoB.id, number: 13, createdAt: date(400))
    let q5 = makeTask(workspace: wsA, repo: gitRepoA.id, number: 14, createdAt: date(500))
    let limited = WorkspaceRules.startable([running1, running2, q1, q2, q3, q4, q5], repos: [gitRepoA, gitRepoB])
    try require(limited == [q1.id, q2.id], "startable must respect the shared limit and count running tasks, got \(limited)")
    let noRoom = WorkspaceRules.startable([running1, running2, q1], repos: [gitRepoA, gitRepoB], limit: 1)
    try require(noRoom == [], "running tasks beyond a custom limit must leave no room, got \(noRoom)")

    // Order by createdAt, then number.
    let orderTasks = [
        makeTask(workspace: wsA, repo: gitRepoA.id, number: 5, createdAt: date(100)),
        makeTask(workspace: wsA, repo: gitRepoA.id, number: 3, createdAt: date(100)),
        makeTask(workspace: wsA, repo: gitRepoA.id, number: 9, createdAt: date(50)),
        makeTask(workspace: wsA, repo: gitRepoA.id, number: 1, createdAt: date(200)),
    ]
    let ordered = WorkspaceRules.startable(orderTasks, repos: [gitRepoA])
    try require(ordered == [orderTasks[2].id, orderTasks[1].id, orderTasks[0].id, orderTasks[3].id],
                "startable must order by createdAt then number, got \(ordered)")

    // Predecessors are matched per workspace; failed, stopped and unfinished ones hold.
    let aDone = makeTask(workspace: wsA, repo: gitRepoA.id, number: 1, state: .done, createdAt: date(1))
    let aFailed = makeTask(workspace: wsA, repo: gitRepoA.id, number: 2, state: .failed, createdAt: date(1))
    let aStopped = makeTask(workspace: wsA, repo: gitRepoA.id, number: 3, state: .stopped, createdAt: date(1))
    let aWaiting = makeTask(workspace: wsA, repo: gitRepoA.id, number: 4, state: .waiting, createdAt: date(1))
    let aReady = makeTask(workspace: wsA, repo: gitRepoA.id, number: 5, after: [1], createdAt: date(100))
    let aAfterFailed = makeTask(workspace: wsA, repo: gitRepoA.id, number: 6, after: [2], createdAt: date(101))
    let aAfterStopped = makeTask(workspace: wsA, repo: gitRepoA.id, number: 7, after: [3], createdAt: date(102))
    let aAfterWaiting = makeTask(workspace: wsA, repo: gitRepoA.id, number: 8, after: [4], createdAt: date(103))
    let aAfterMixed = makeTask(workspace: wsA, repo: gitRepoA.id, number: 9, after: [1, 2], createdAt: date(104))
    let bDone2 = makeTask(workspace: wsB, repo: gitRepoB.id, number: 2, state: .done, createdAt: date(1))
    let bAfterDone = makeTask(workspace: wsB, repo: gitRepoB.id, number: 6, after: [2], createdAt: date(105))
    let depTasks = [aDone, aFailed, aStopped, aWaiting, aReady, aAfterFailed, aAfterStopped,
                    aAfterWaiting, aAfterMixed, bDone2, bAfterDone]
    let depStartable = WorkspaceRules.startable(depTasks, repos: [gitRepoA, gitRepoB])
    try require(depStartable == [aReady.id, bAfterDone.id],
                "startable must hold unfinished predecessors per workspace, got \(depStartable)")

    // A non-Git folder runs one task at a time, including while another is landing or running.
    let nonGitA = makeRepo(workspace: wsA, name: "Docs", path: "/tmp/workspace-engine-folder", targetBranch: nil)
    let nonGitB = makeRepo(workspace: wsA, name: "DocsAlias", path: "/tmp/workspace-engine-folder/.", targetBranch: nil)
    let folderQ1 = makeTask(workspace: wsA, repo: nonGitA.id, number: 1, createdAt: date(10))
    let folderQ2 = makeTask(workspace: wsA, repo: nonGitB.id, number: 2, createdAt: date(20))
    let folderStartable = WorkspaceRules.startable([folderQ1, folderQ2], repos: [nonGitA, nonGitB])
    try require(folderStartable == [folderQ1.id],
                "a non-Git folder runs only one task at a time, got \(folderStartable)")
    let landing = makeTask(workspace: wsA, repo: nonGitB.id, number: 3, state: .landing, createdAt: date(1))
    let whileLanding = WorkspaceRules.startable([landing, folderQ1, folderQ2], repos: [nonGitA, nonGitB])
    try require(whileLanding == [], "a landing task keeps a non-Git folder occupied, got \(whileLanding)")
    let runningNonGit = makeTask(workspace: wsA, repo: nonGitA.id, number: 4, state: .running, createdAt: date(1))
    let whileRunning = WorkspaceRules.startable([runningNonGit, folderQ1, folderQ2], repos: [nonGitA, nonGitB])
    try require(whileRunning == [], "a running task keeps a non-Git folder occupied, got \(whileRunning)")

    // Git repos run in parallel, both across repos and within one repo.
    let gitParallelA = makeRepo(workspace: wsA, name: "GitA", path: "/work/git-a", targetBranch: "beta")
    let gitParallelB = makeRepo(workspace: wsA, name: "GitB", path: "/work/git-b", targetBranch: "beta")
    let gitTasks = (1...4).map { index in
        makeTask(workspace: wsA, repo: index % 2 == 0 ? gitParallelA.id : gitParallelB.id,
                 number: index, createdAt: date(Double(index)))
    }
    let gitResult = WorkspaceRules.startable(gitTasks, repos: [gitParallelA, gitParallelB])
    try require(gitResult == gitTasks.map(\.id), "Git repos must run in parallel, got \(gitResult)")

}

func testRulesValues() throws {
    try require(WorkspaceRules.realCheck(nil) == nil, "realCheck(nil) must be nil")
    try require(WorkspaceRules.realCheck("") == nil, "realCheck(empty) must be nil")
    try require(WorkspaceRules.realCheck("  \n") == nil, "realCheck(blank) must be nil")
    try require(WorkspaceRules.realCheck("true") == nil, "realCheck(\"true\") must be nil")
    try require(WorkspaceRules.realCheck(":") == nil, "realCheck(\":\") must be nil")
    try require(WorkspaceRules.realCheck("echo ok") == nil, "realCheck(\"echo ok\") must be nil")
    try require(WorkspaceRules.realCheck("ls") == nil, "realCheck(\"ls\") must be nil")
    try require(WorkspaceRules.realCheck("npm test || true") == nil, "realCheck(\"npm test || true\") must be nil")
    try require(WorkspaceRules.realCheck("cd x && ls") == nil, "realCheck(\"cd x && ls\") must be nil")
    try require(WorkspaceRules.realCheck("npm test") == "npm test", "realCheck(\"npm test\") must be returned")
    try require(WorkspaceRules.realCheck("  npm test \n") == "npm test", "realCheck must return the command trimmed")
    try require(WorkspaceRules.realCheck("cd app && swift test") == "cd app && swift test",
                "realCheck must return a chained real check trimmed")
    try require(WorkspaceRules.realCheck("python3 -m pytest -q") == "python3 -m pytest -q",
                "realCheck must return a pytest command trimmed")

    try require(WorkspaceRules.isTextOnly([]) == false, "isTextOnly([]) must be false")
    try require(WorkspaceRules.isTextOnly(["README.md", "docs/a.txt"]) == true,
                "markdown and txt files must be text only")
    try require(WorkspaceRules.isTextOnly(["README.md", "docs/a.txt", "Sources/App.swift"]) == false,
                "adding a Swift file must make isTextOnly false")

    try require(WorkspaceRules.repoName(for: "/work/shop", taken: []) == "shop", "first repo name is the folder")
    try require(WorkspaceRules.repoName(for: "/work/shop", taken: ["shop"]) == "work/shop",
                "a taken name gets its parent")
    try require(WorkspaceRules.repoName(for: "/work/shop", taken: ["shop", "work/shop"]) == "shop 2",
                "a further clash gets a number")
    try require(WorkspaceRules.repoName(for: "/work/shop", taken: ["shop", "work/shop", "shop 2"]) == "shop 3",
                "a third clash gets the next number")
    try require(WorkspaceRules.repoName(for: "/work/shop", taken: ["SHOP"]) == "work/shop",
                "repo name comparison ignores case")
    try require(WorkspaceRules.repoName(for: "/work/shop", taken: ["SHOP", "Work/Shop"]) == "shop 2",
                "numbered repo name comparison ignores case")

    try require(WorkspaceRules.wakeDelay(for: .question, othersAtWork: true) == 1,
                "question wake delay must be shortest")
    try require(WorkspaceRules.wakeDelay(for: .question, othersAtWork: false) == 1,
                "question wake delay must be shortest without others")
    try require(WorkspaceRules.wakeDelay(for: .answered, othersAtWork: true) == 1,
                "answer wake delay must be shortest")
    try require(WorkspaceRules.wakeDelay(for: .answered, othersAtWork: false) == 1,
                "answer wake delay must be shortest without others")
    try require(WorkspaceRules.wakeDelay(for: .landed, othersAtWork: true) == 90,
                "landed wake delay must wait longer while others are at work")
    try require(WorkspaceRules.wakeDelay(for: .landed, othersAtWork: false) == 4,
                "landed wake delay must be short when nobody else works")
    try require(WorkspaceRules.wakeDelay(for: .failed, othersAtWork: true) == 4,
                "failed wake delay must stay at 4")

    try require(WorkspaceRules.tail("short\ntext", limit: 100) == "short\ntext",
                "short tail output must be unchanged")
    try require(WorkspaceRules.tail("line1\nline2\nline3\nline4", limit: 12) == "…\nline3\nline4",
                "long tail output must be cut at a line start under an ellipsis line")
    try require(WorkspaceRules.tail("abcdef", limit: 4) == "…\ncdef",
                "long single-line tail output must begin with an ellipsis line")
}

func testPromptsRead() throws {
    try expectResult(
        "```tivano-result\n{\"status\":\"done\",\"summary\":\"fixed it\",\"check\":\"swift test\"}\n```",
        status: .done, summary: "fixed it", check: "swift test"
    )

    let twoBlocks = "```tivano-result\n{\"status\":\"done\",\"summary\":\"first\"}\n```\n\nbetween\n\n```tivano-result\n{\"status\":\"done\",\"summary\":\"second\"}\n```"
    try expectResult(twoBlocks, status: .done, summary: "second")

    let surrounded = "Before the block.\n\n```tivano-result\n{\"status\":\"done\",\"summary\":\"inside\",\"check\":\"make test\"}\n```\n\nAfter the block."
    try expectResult(surrounded, status: .done, summary: "inside", check: "make test")

    let inlineBackticks = "```tivano-result\n{\"status\":\"done\",\"summary\":\"wrap ```code``` here\"}\n```"
    try expectResult(inlineBackticks, status: .done, summary: "wrap ```code``` here")

    let missing = WorkspacePrompts.read("just a plain reply")
    try require(missing == .missing, "text without a block must read as .missing, got \(missing)")

    let invalid = WorkspacePrompts.read("```tivano-result\n{not json}\n```")
    try require(invalid == .broken, "invalid JSON must read as .broken, got \(invalid)")
    let unknownStatus = WorkspacePrompts.read("```tivano-result\n{\"status\":\"working\"}\n```")
    try require(unknownStatus == .broken, "unknown status must read as .broken, got \(unknownStatus)")

    try expectResult(
        "```tivano-result\n{\"status\":\"ask\",\"question\":\"Which colour?\",\"options\":[\"blue\",\"green\"]}\n```",
        status: .ask, question: "Which colour?", options: ["blue", "green"]
    )
    let emptyAsk = WorkspacePrompts.read("```tivano-result\n{\"status\":\"ask\"}\n```")
    try require(emptyAsk == .broken, "ask without question or summary must read as .broken, got \(emptyAsk)")
    let blankAsk = WorkspacePrompts.read("```tivano-result\n{\"status\":\"ask\",\"summary\":\"   \"}\n```")
    try require(blankAsk == .broken, "ask with blank summary and no question must read as .broken, got \(blankAsk)")

    try expectResult(
        "```tivano-result\n{\"status\":\"completed\",\"summary\":\"all done\"}\n```",
        status: .done, summary: "all done"
    )
    try expectResult(
        "```tivano-result\n{\"status\":\"partial\",\"summary\":\"half done\"}\n```",
        status: .blocked, summary: "half done"
    )

    try expectResult(
        "```tivano-result\n{\"status\":\"done\",\"summary\":\"unclosed\"}",
        status: .done, summary: "unclosed"
    )
}

func testWithoutResultAndSilent() throws {
    let wrapped = "Intro\n```tivano-result\n{\"status\":\"done\",\"summary\":\"x\"}\n```\nOutro"
    let done = WorkspaceWorkerResult(status: .done, summary: "x", check: nil, noCheckReason: nil,
                                    question: nil, options: [])
    let stripped = WorkspacePrompts.withoutResult(wrapped, result: done)
    try require(stripped == "Intro\n\nOutro", "withoutResult must remove only the block, got \(stripped)")

    let only = "```tivano-result\n{\"status\":\"done\",\"summary\":\"all set\"}\n```"
    let allSet = WorkspaceWorkerResult(status: .done, summary: "all set", check: nil, noCheckReason: nil,
                                       question: nil, options: [])
    try require(WorkspacePrompts.withoutResult(only, result: allSet) == "all set",
                "a reply that is only a done block must become its summary")
    try require(WorkspacePrompts.withoutResult("plain text", result: allSet) == "plain text",
                "withoutResult must leave text without a block unchanged")

    let onlyAsk = "```tivano-result\n{\"status\":\"ask\",\"question\":\"Which key?\",\"options\":[\"a\",\"b\"]}\n```"
    let asking = WorkspaceWorkerResult(status: .ask, summary: "", check: nil, noCheckReason: nil,
                                       question: "Which key?", options: ["a", "b"])
    try require(WorkspacePrompts.withoutResult(onlyAsk, result: asking) == "Which key?",
                "a reply that is only an ask block must become its question")

    for reply in ["NO_REPLY", "  NO_REPLY\n", "`NO_REPLY`", "```NO_REPLY```", "NO_REPLY.", "**NO_REPLY**"] {
        try require(WorkspacePrompts.isSilent(reply), "reply \(reply.debugDescription) must be silent")
    }
    try require(!WorkspacePrompts.isSilent("ordinary text"), "ordinary text must not be silent")
    try require(!WorkspacePrompts.isSilent(""), "an empty reply must not be silent")

    try require(WorkspacePrompts.isAppTurn(WorkspacePrompts.updateTurn), "the update turn must be an app turn")
    try require(WorkspacePrompts.isAppTurn(WorkspacePrompts.updateTurn + "\nmore"),
                "text starting with the update turn must be an app turn")
    try require(WorkspacePrompts.isAppTurn(WorkspacePrompts.limitResume),
                "the limit resume turn must be an app turn")
    try require(!WorkspacePrompts.isAppTurn("ordinary text"), "ordinary text must not be an app turn")
    try require(!WorkspacePrompts.isAppTurn(""), "an empty message must not be an app turn")
    try require(!WorkspacePrompts.isAppTurn("prefix " + WorkspacePrompts.updateTurn),
                "the update turn must be at the start to be an app turn")
}

func testHandover() throws {
    let wsA = UUID()
    let wsB = UUID()
    let repoA = makeRepo(workspace: wsA, name: "App", path: "/work/app", targetBranch: "beta")
    let repoB = makeRepo(workspace: wsB, name: "OtherApp", path: "/work/other", targetBranch: "beta")
    let openTask = makeTask(workspace: wsA, repo: repoA.id, number: 12, state: .queued,
                            createdAt: date(10), title: "Build sidebar")
    let otherTask = makeTask(workspace: wsB, repo: repoB.id, number: 3, state: .queued,
                             createdAt: date(30), title: "OTHER-SECRET-TASK")

    let prefNote = WorkspaceNote(workspaceID: wsA, taskID: nil, kind: .preference,
                                 text: "Always use tabs", createdAt: date(1))
    let wordNote = WorkspaceNote(workspaceID: wsA, taskID: openTask.id, kind: .userWord,
                                 text: "Keep the sidebar narrow", createdAt: date(2))
    let otherNote = WorkspaceNote(workspaceID: wsB, taskID: otherTask.id, kind: .userWord,
                                  text: "OTHER-SECRET-NOTE", createdAt: date(3))
    let userQuestion = WorkspaceQuestion(
        workspaceID: wsA, taskID: openTask.id, number: 7, text: "Which colour?", options: [],
        source: .worker, audience: .user, purpose: .answer, answer: nil, answeredBy: nil,
        basis: nil, withdrawn: false, delivered: false, createdAt: date(4), answeredAt: nil
    )
    let otherQuestion = WorkspaceQuestion(
        workspaceID: wsB, taskID: otherTask.id, number: 8, text: "OTHER-SECRET-QUESTION", options: [],
        source: .worker, audience: .user, purpose: .answer, answer: nil, answeredBy: nil,
        basis: nil, withdrawn: false, delivered: false, createdAt: date(5), answeredAt: nil
    )

    let ledger = WorkspaceLedgerSnapshot(
        repos: [repoA, repoB],
        tasks: [openTask, otherTask],
        questions: [userQuestion, otherQuestion],
        notes: [prefNote, wordNote, otherNote]
    )
    guard let handover = WorkspacePrompts.handover(ledger, workspace: wsA, recent: []) else {
        throw CheckFailure("handover must exist for a populated workspace")
    }
    try require(handover.contains("## Lasting preferences"), "handover must contain preferences section")
    try require(handover.contains("- Always use tabs"), "handover must contain the preference text")
    try require(handover.contains("## Open tasks"), "handover must contain open tasks section")
    try require(handover.contains("- T12 \"Build sidebar\" (App): not started yet"),
                "handover must contain the open task line")
    try require(handover.contains("## The user's own words, oldest first"),
                "handover must contain the user's words section")
    try require(handover.contains("- Keep the sidebar narrow"),
                "handover must contain the user's words verbatim")
    try require(handover.contains("## Waiting for the user"),
                "handover must contain the user question section")
    try require(handover.contains("- Q7: Which colour?"),
                "handover must contain the open user question")
    for secret in ["OTHER-SECRET-TASK", "OTHER-SECRET-NOTE", "OTHER-SECRET-QUESTION"] {
        try require(!handover.contains(secret), "handover must never contain another workspace's rows: \(secret)")
    }

    try require(WorkspacePrompts.handover(ledger, workspace: UUID(), recent: []) == nil,
                "handover must be nil for an empty workspace")

    let wsLong = UUID()
    var longNotes: [WorkspaceNote] = []
    longNotes.reserveCapacity(500)
    for index in 0..<500 {
        longNotes.append(WorkspaceNote(
            workspaceID: wsLong, taskID: nil, kind: .userWord,
            text: String(format: "word%04d ", index) + String(repeating: "x", count: 2_000),
            createdAt: date(Double(index))
        ))
    }
    let longLedger = WorkspaceLedgerSnapshot(notes: longNotes)
    guard let bounded = WorkspacePrompts.handover(longLedger, workspace: wsLong, recent: []) else {
        throw CheckFailure("handover must exist for 500 user words")
    }
    try require(bounded.contains("word0499 "), "handover must keep the newest user word")
    try require(bounded.contains("word0493 "), "handover must keep the newest seven user words")
    try require(!bounded.contains("word0492 "), "handover must drop older user words once over budget")
    try require(bounded.contains("(493 earlier; read_decisions finds them)"),
                "handover must count the dropped user words")
    let keptWordLines = bounded.components(separatedBy: "\n").filter { $0.hasPrefix("- word") }
    try require(keptWordLines.count == 7, "handover must keep exactly 7 long user words, got \(keptWordLines.count)")
    try require(bounded.count < 12_000, "handover must stay bounded, got \(bounded.count) characters")
}

func testStateCoordinatorBrief() throws {
    let ws = UUID()
    let repo = makeRepo(workspace: ws, name: "App", path: "/work/app", targetBranch: "beta")
    let doneTask = makeTask(workspace: ws, repo: repo.id, number: 5, state: .done,
                            createdAt: date(10), title: "Finish feature",
                            report: "Worker claims every test passes.")
    let passedChange = WorkspaceChange(
        workspaceID: ws, taskID: doneTask.id, repoID: repo.id, state: .landed,
        checkCommand: "swift test", checkPassed: true, acceptedUnchecked: false, checkOutput: "ok",
        files: ["Sources/A.swift", "Sources/B.swift"], headCommit: "head", targetBranch: "beta",
        landedCommit: "landed", undoCommit: nil, reason: nil, createdAt: date(20), updatedAt: date(20)
    )
    let passedState = WorkspacePrompts.state(doneTask, ledger: WorkspaceLedgerSnapshot(changes: [passedChange]))
    try require(passedState == "landed on beta, 2 file(s), check passed: swift test",
                "landed state must name the branch and passed check, got \(passedState)")
    try require(!passedState.contains("Worker claims"), "a worker's report must never appear as fact in state()")

    let uncheckedChange = WorkspaceChange(
        workspaceID: ws, taskID: doneTask.id, repoID: repo.id, state: .landed,
        checkCommand: nil, checkPassed: nil, acceptedUnchecked: true, checkOutput: nil,
        files: ["Sources/A.swift"], headCommit: "head", targetBranch: "beta",
        landedCommit: "landed", undoCommit: nil, reason: nil, createdAt: date(20), updatedAt: date(20)
    )
    let uncheckedState = WorkspacePrompts.state(doneTask, ledger: WorkspaceLedgerSnapshot(changes: [uncheckedChange]))
    try require(uncheckedState == "landed on beta, 1 file(s), not checked",
                "unchecked landed state must say not checked, got \(uncheckedState)")

    let failedTask = makeTask(workspace: ws, repo: repo.id, number: 6, state: .failed,
                              createdAt: date(11), title: "Broken task", report: "SECRET REPORT", note: "check failed")
    let failedState = WorkspacePrompts.state(failedTask, ledger: WorkspaceLedgerSnapshot())
    try require(failedState == "not finished (check failed)",
                "failed state must use the app's note, got \(failedState)")
    try require(!failedState.contains("SECRET REPORT"), "a worker's report must never appear in failed state()")

    let repos = [
        makeRepo(workspace: ws, name: "app", path: "/Users/example/app", targetBranch: "beta"),
        makeRepo(workspace: ws, name: "notes", path: "/Users/example/notes", targetBranch: nil),
    ]
    let coordinator = WorkspacePrompts.coordinator(
        name: "Focus",
        repos: repos,
        roles: [("builder", "Builds features"), ("tester", "Writes checks")]
    )
    try require(coordinator.contains("You coordinate one Tivano workspace, \"Focus\"."),
                "coordinator prompt must name the workspace")
    try require(coordinator.contains("Projects in this workspace:\n- app: /Users/example/app\n- notes: /Users/example/notes (no Git: work there cannot be undone)\n"),
                "coordinator prompt must name every repo and say when one has no Git")
    try require(coordinator.contains("Worker roles:\n- builder: Builds features\n- tester: Writes checks\nOmit the role when none fits."),
                "coordinator prompt must name every role")

    let briefTask = makeTask(
        workspace: ws, repo: repo.id, number: 4, state: .queued, createdAt: date(30),
        title: "Add login", brief: "Make the login page work.", doneWhen: "The login tests pass",
        rolePrompt: "You are the builder."
    )
    let predecessor = makeTask(
        workspace: ws, repo: repo.id, number: 3, state: .done, createdAt: date(29),
        title: "Prepare API", report: "API ready"
    )
    let brief = WorkspacePrompts.brief(briefTask, repo: repo, setup: ["npm install"], predecessors: [predecessor])
    try require(brief.hasPrefix("You are the builder.\n\n# Add login\n\nMake the login page work.\n\nDone when: The login tests pass\n"),
                "brief must carry role prompt, title, brief and done-when")
    try require(brief.contains("Finished before this and already in your files:\n- Prepare API: API ready"),
                "brief must carry predecessors")
    try require(brief.contains("## How to end"), "brief must carry result block instructions")
    try require(brief.contains("```tivano-result"), "brief must show the result block fence")
    try require(brief.contains("{\"status\": \"done\", \"summary\": \"what is different now, in one or two plain sentences\", \"check\": \"the command that proves it\"}"),
                "brief must carry the result block JSON example")
    try require(brief.contains("do not switch branches, push, publish or deploy."),
                "brief must forbid pushing")
}

func negativeControl() throws {
    try require(WorkspaceRules.realCheck("npm test") == nil,
                "negative control: a real check was wrongly expected to be nil")
}

@main
struct WorkspaceEngineChecks {
    static func main() {
        let mode = CommandLine.arguments.dropFirst().first ?? "all"
        do {
            switch mode {
            case "all":
                try testStartable()
                try testRulesValues()
                print("PASS: WorkspaceRules startable, realCheck, isTextOnly, repoName, wakeDelay, tail")
                try testPromptsRead()
                try testWithoutResultAndSilent()
                try testHandover()
                try testStateCoordinatorBrief()
                print("PASS: WorkspacePrompts read, withoutResult, isAppTurn/isSilent, handover, state, coordinator, brief")
            case "negative":
                try negativeControl()
                fputs("UNEXPECTED_PASS: negative control did not fail\n", stderr)
                exit(2)
            default:
                throw CheckFailure("unknown mode: \(mode)")
            }
        } catch {
            fputs("FAIL [\(mode)]: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''

EXPECTED_PASS = (
    "PASS: WorkspaceRules startable, realCheck, isTextOnly, repoName, wakeDelay, tail",
    "PASS: WorkspacePrompts read, withoutResult, isAppTurn/isSilent, handover, state, coordinator, brief",
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    if sys.flags.optimize:
        fail("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

    swiftc, sdk, arch = resolve_toolchain()
    models = ROOT / "Tivano/Core/Models"
    chimera = (models / "Chimera.swift").read_text(encoding="utf-8")
    marker = "enum ChimeraDifficulty:"
    if chimera.count(marker) != 1 or chimera.count("struct ChimeraPick:") != 1:
        fail("unexpected ChimeraPick source boundaries")

    sources = (
        models / "Workspace.swift",
        models / "WorkspaceRules.swift",
        models / "WorkspacePrompts.swift",
        ROOT / "Tivano/Core/Support/JSONValue.swift",
        ROOT / "Tivano/Core/Support/PathIdentity.swift",
    )
    for path in sources:
        if not path.is_file():
            fail(f"{path.relative_to(ROOT)} is missing")

    with tempfile.TemporaryDirectory(prefix="workspace-engine-") as directory:
        tmp = Path(directory).resolve()
        harness = tmp / "Harness.swift"
        harness.write_text(chimera.split(marker)[0] + HARNESS, encoding="utf-8")
        binary = tmp / "engine"
        compiled = subprocess.run(
            [
                swiftc,
                "-swift-version", "6",
                "-parse-as-library",
                "-sdk", sdk,
                "-target", f"{arch}-apple-macosx15.0",
                "-module-cache-path", str(tmp / "module-cache"),
                *(str(path) for path in sources),
                str(harness),
                "-o", str(binary),
            ],
            cwd=tmp,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if compiled.returncode != 0:
            fail(
                f"swiftc failed (exit {compiled.returncode}):\n"
                f"{(compiled.stderr or compiled.stdout).strip()}"
            )

        ran = subprocess.run([str(binary), "all"], cwd=tmp, capture_output=True, text=True, timeout=30)
        if ran.returncode != 0:
            fail(f"workspace-engine-checks exited {ran.returncode}:\n{(ran.stderr or ran.stdout).strip()}")
        lines = tuple(line for line in ran.stdout.splitlines() if line.strip())
        if lines != EXPECTED_PASS:
            fail(f"unexpected PASS output: {lines!r}")
        for line in lines:
            print(line)

        # Self-negative-control: a deliberately wrong expectation must be reported as a failure.
        negative = subprocess.run([str(binary), "negative"], cwd=tmp, capture_output=True, text=True, timeout=30)
        if negative.returncode == 0:
            fail("self-negative-control unexpectedly passed when a wrong expectation was asserted")
        expected_stderr = "FAIL [negative]: negative control: a real check was wrongly expected to be nil"
        if expected_stderr not in negative.stderr:
            fail(f"self-negative-control failed with unexpected stderr: {negative.stderr!r}")
        print("PASS: self-negative-control reported a deliberately wrong expectation as a failure")


if __name__ == "__main__":
    main()
