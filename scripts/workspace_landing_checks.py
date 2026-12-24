#!/usr/bin/env python3
"""Offline checks for WorkspaceLanding worktree lifecycle, landing, and undo.

Verifies static safety markers in WorkspaceLanding.swift, then compiles the real
WorkspaceLanding.swift, Git.swift, WorkingTreeWatch.swift, PathIdentity.swift,
and SharedLibraryLease.swift with `swiftc -O` over minimal shims inside a
temporary directory and runs real temporary Git repositories in parallel with
an isolated HOME and Git configuration.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(__file__).resolve().parents[1]
LANDING_SOURCE = ROOT / "Tivano/Services/Git/WorkspaceLanding.swift"
GIT_SOURCE = ROOT / "Tivano/Services/Git/Git.swift"
WATCH_SOURCE = ROOT / "Tivano/Services/Git/WorkingTreeWatch.swift"
PATH_IDENTITY_SOURCE = ROOT / "Tivano/Core/Support/PathIdentity.swift"
SHARED_LEASE_SOURCE = ROOT / "Tivano/Core/Support/SharedLibraryLease.swift"
REQUIRED_FILES = (
    LANDING_SOURCE,
    GIT_SOURCE,
    WATCH_SOURCE,
    PATH_IDENTITY_SOURCE,
    SHARED_LEASE_SOURCE,
)

CHECKS_MAIN_SWIFT = r'''import Darwin
import Foundation

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw CheckFailure(message()) }
}

func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

func writeFile(_ url: URL, _ content: String) throws {
    try makeDirectory(url.deletingLastPathComponent())
    try Data(content.utf8).write(to: url)
}

func writeBytes(_ url: URL, _ data: Data) throws {
    try makeDirectory(url.deletingLastPathComponent())
    try data.write(to: url)
}

func readBytes(_ url: URL) throws -> Data {
    try Data(contentsOf: url)
}

func readText(_ url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

@discardableResult
func runGit(
    _ arguments: [String],
    in directory: URL,
    extraEnv: [String: String] = [:],
    allowFailure: Bool = false
) async throws -> ShellResult {
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_ATTR_NOSYSTEM"] = "1"
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env.removeValue(forKey: "GIT_AUTHOR_NAME")
    env.removeValue(forKey: "GIT_AUTHOR_EMAIL")
    env.removeValue(forKey: "GIT_COMMITTER_NAME")
    env.removeValue(forKey: "GIT_COMMITTER_EMAIL")
    for (key, value) in extraEnv {
        env[key] = value
    }
    let result = try await Shell.run(
        LoginEnvironment.git,
        ["-c", "core.quotepath=false", "-c", "color.ui=false"] + arguments,
        in: directory,
        environment: env,
        timeout: 60
    )
    if !allowFailure {
        try require(
            result.succeeded,
            "git \(arguments.joined(separator: " ")) failed in \(directory.path) (status \(result.status)): \(result.failureMessage)"
        )
    }
    return result
}

func seedRepository(
    at root: URL,
    name: String = "repo",
    configureIdentity: Bool = true
) async throws -> (repo: URL, worktreesRoot: URL, initialCommit: String) {
    let repo = root.appendingPathComponent(name, isDirectory: true)
    let worktreesRoot = root.appendingPathComponent("worktrees", isDirectory: true)
    try makeDirectory(repo)
    try makeDirectory(worktreesRoot)

    try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: repo)
    if configureIdentity {
        try await runGit(["config", "user.name", "Elijah Tester"], in: repo)
        try await runGit(["config", "user.email", "elijah-test@example.invalid"], in: repo)
    }
    try await runGit(["config", "commit.gpgsign", "false"], in: repo)

    try writeFile(repo.appendingPathComponent("base.txt"), "line 1\nline 2\nline 3\n")
    try writeFile(repo.appendingPathComponent(".gitignore"), "*.ignored\nbuild-out/\n")
    try await runGit(["add", "base.txt", ".gitignore"], in: repo)

    let commitArgs: [String]
    if configureIdentity {
        commitArgs = ["commit", "--quiet", "-m", "initial commit"]
    } else {
        commitArgs = [
            "-c", "user.name=Seed Author",
            "-c", "user.email=seed@example.invalid",
            "commit", "--quiet", "-m", "initial commit",
        ]
    }
    try await runGit(commitArgs, in: repo)
    let initial = try await runGit(["rev-parse", "HEAD"], in: repo).trimmedOutput
    return (repo, worktreesRoot, initial)
}

func commitMessage(of ref: String, in repo: URL) async throws -> String {
    try await runGit(["log", "-1", "--format=%B", ref], in: repo).trimmedOutput
}

func commitAuthor(of ref: String, in repo: URL) async throws -> String {
    try await runGit(["log", "-1", "--format=%an <%ae>", ref], in: repo).trimmedOutput
}

func commitParents(of ref: String, in repo: URL) async throws -> [String] {
    try await runGit(["show", "-s", "--format=%P", ref], in: repo)
        .trimmedOutput
        .split(separator: " ")
        .map(String.init)
}

func rawPorcelainStatus(in repo: URL) async throws -> Data {
    try await runGit(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: repo).stdout
}

func lsTreePaths(of ref: String, in repo: URL) async throws -> [String] {
    let out = try await runGit(["ls-tree", "-r", "--name-only", "-z", ref], in: repo).output
    return out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
}

func lsTreeEntry(of path: String, in ref: String, repo: URL) async throws -> String {
    try await runGit(["--literal-pathspecs", "ls-tree", "-z", ref, "--", path], in: repo)
        .output
        .split(separator: "\0", omittingEmptySubsequences: true)
        .first
        .map(String.init) ?? ""
}

// MARK: - 1. targetBranch(of:)

func testTargetBranch(_ root: URL) async throws {
    let nonGit = root.appendingPathComponent("not-a-repo", isDirectory: true)
    try makeDirectory(nonGit)
    try require(await WorkspaceLanding.targetBranch(of: nonGit.path) == nil, "non-git dir must return nil")
    try require(
        await WorkspaceLanding.targetBranch(of: root.appendingPathComponent("missing").path) == nil,
        "missing dir must return nil"
    )

    let unborn = root.appendingPathComponent("unborn", isDirectory: true)
    try makeDirectory(unborn)
    try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: unborn)
    try require(await WorkspaceLanding.targetBranch(of: unborn.path) == nil, "unborn repo must return nil")

    let seeded = try await seedRepository(at: root)
    try require(
        await WorkspaceLanding.targetBranch(of: seeded.repo.path) == "main",
        "expected targetBranch == main"
    )

    try await runGit(["checkout", "--quiet", "--detach", "HEAD"], in: seeded.repo)
    try require(await WorkspaceLanding.targetBranch(of: seeded.repo.path) == nil, "detached HEAD must return nil")
}

// MARK: - 2. makeCopy twice, non-ASCII title, and pre-existing folder collision

func testMakeCopyTwiceAndCollision(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    let copy1 = try await landing.makeCopy(
        taskKey: "t1",
        title: "Fix Login Bug!",
        workspaceSlug: "alpha",
        in: seeded.worktreesRoot
    )
    try require(copy1.branch == "tivano/alpha/t1-fix-login-bug", "unexpected copy1 branch: \(copy1.branch)")
    try require(copy1.baseCommit == seeded.initialCommit, "copy1 baseCommit mismatch")
    try require(FileManager.default.fileExists(atPath: copy1.path + "/base.txt"), "copy1 missing base.txt")

    // Second copy with identical parameters must get a unique branch and folder.
    let copy2 = try await landing.makeCopy(
        taskKey: "t1",
        title: "Fix Login Bug!",
        workspaceSlug: "alpha",
        in: seeded.worktreesRoot
    )
    try require(copy2.branch == "tivano/alpha/t1-fix-login-bug-2", "unexpected copy2 branch: \(copy2.branch)")
    try require(copy2.path != copy1.path, "copy2 reused copy1 path")
    try require(FileManager.default.fileExists(atPath: copy2.path + "/base.txt"), "copy2 missing base.txt")

    // Pre-occupied folder at the next candidate slot must never be reused or overwritten.
    let bystander = seeded.worktreesRoot.appendingPathComponent("alpha-t1-fix-login-bug-3", isDirectory: true)
    try writeFile(bystander.appendingPathComponent("precious.txt"), "do not touch\n")
    let copy3 = try await landing.makeCopy(
        taskKey: "t1",
        title: "Fix Login Bug!",
        workspaceSlug: "alpha",
        in: seeded.worktreesRoot
    )
    try require(
        PathIdentity.resolved(copy3.path) != PathIdentity.resolved(bystander.path),
        "copy3 reused bystander folder"
    )
    try require(
        try readText(bystander.appendingPathComponent("precious.txt")) == "do not touch\n",
        "bystander file was modified"
    )

    // Non-ASCII title yields empty ascii slug without trailing hyphen.
    let copy4 = try await landing.makeCopy(
        taskKey: "t2",
        title: "修复登录界面 🎉",
        workspaceSlug: "alpha",
        in: seeded.worktreesRoot
    )
    try require(copy4.branch == "tivano/alpha/t2", "unexpected non-ASCII title branch: \(copy4.branch)")
}

// MARK: - 3. reopenCopy after deletion & branch gone

func testReopenAfterFolderDeleted(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    let copy = try await landing.makeCopy(
        taskKey: "reopen",
        title: "Next Day",
        workspaceSlug: "ws",
        in: seeded.worktreesRoot
    )
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("work.txt"), "day 1\n")
    let saved = try await landing.save(copy, message: "day 1 work")
    try require(saved != nil, "expected save to create commit")

    // Reopening while healthy returns the same copy.
    let same = try await landing.reopenCopy(copy)
    try require(PathIdentity.resolved(same.path) == PathIdentity.resolved(copy.path), "healthy reopen changed path")
    try require(same.branch == copy.branch, "healthy reopen changed branch")

    // Delete the worktree folder completely and reopen.
    try FileManager.default.removeItem(atPath: copy.path)
    try require(!FileManager.default.fileExists(atPath: copy.path), "expected copy folder to be deleted")

    let reopened = try await landing.reopenCopy(copy)
    try require(PathIdentity.resolved(reopened.path) == PathIdentity.resolved(copy.path), "reopen should restore deleted path")
    try require(reopened.branch == copy.branch, "reopen branch mismatch")
    try require(
        try readText(URL(fileURLWithPath: reopened.path).appendingPathComponent("work.txt")) == "day 1\n",
        "reopened copy missing committed file"
    )

    // Remove worktree and delete branch; reopen must throw.
    try await runGit(["worktree", "remove", reopened.path], in: seeded.repo)
    try await runGit(["branch", "-D", copy.branch], in: seeded.repo)
    var threw = false
    do {
        _ = try await landing.reopenCopy(copy)
    } catch {
        threw = true
    }
    try require(threw, "reopenCopy must throw when branch is gone")
}

// MARK: - 4. Stolen folder never returned

func testStolenFolderNeverReturned(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let repoResolved = PathIdentity.resolved(seeded.repo.path)

    // (a) Deleted copy path replaced by an unrelated directory containing user files.
    let copyA = try await landing.makeCopy(taskKey: "steal-a", title: "A", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyA.path).appendingPathComponent("a.txt"), "from a\n")
    _ = try await landing.save(copyA, message: "commit a")
    try FileManager.default.removeItem(atPath: copyA.path)
    try writeFile(URL(fileURLWithPath: copyA.path).appendingPathComponent("stolen.txt"), "hands off\n")

    let reopenedA = try await landing.reopenCopy(copyA)
    try require(PathIdentity.resolved(reopenedA.path) != PathIdentity.resolved(copyA.path), "reopenCopy returned stolen folder")
    try require(PathIdentity.resolved(reopenedA.path) != repoResolved, "reopenCopy returned user repo")
    try require(
        try readText(URL(fileURLWithPath: copyA.path).appendingPathComponent("stolen.txt")) == "hands off\n",
        "stolen folder contents were disturbed"
    )
    try require(
        try readText(URL(fileURLWithPath: reopenedA.path).appendingPathComponent("a.txt")) == "from a\n",
        "reopened sibling missing branch files"
    )

    // (b) Copy path switched to another branch -> never returned.
    let copyB = try await landing.makeCopy(taskKey: "steal-b", title: "B", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try await runGit(["switch", "--quiet", "-c", "other-branch"], in: URL(fileURLWithPath: copyB.path))
    let reopenedB = try await landing.reopenCopy(copyB)
    try require(PathIdentity.resolved(reopenedB.path) != PathIdentity.resolved(copyB.path), "reopenCopy returned folder switched to another branch")
    try require(PathIdentity.resolved(reopenedB.path) != repoResolved, "reopenCopy returned user repo for B")

    // (c) Copy path replaced by a symlink to the user's own repository -> never returned.
    let copyC = try await landing.makeCopy(taskKey: "steal-c", title: "C", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try FileManager.default.removeItem(atPath: copyC.path)
    try FileManager.default.createSymbolicLink(atPath: copyC.path, withDestinationPath: seeded.repo.path)
    var returnedRepoForC = false
    do {
        let reopenedC = try await landing.reopenCopy(copyC)
        if PathIdentity.resolved(reopenedC.path) == repoResolved || PathIdentity.lexical(reopenedC.path) == PathIdentity.lexical(copyC.path) {
            returnedRepoForC = true
        }
    } catch {
        // Throwing is also acceptable when git still sees the symlinked .git dir.
    }
    try require(!returnedRepoForC, "reopenCopy returned symlink to user repo")

    // (d) Forged Copy pointing directly at the user's own folder -> must throw, never return repo.
    let forged = WorkspaceLanding.Copy(path: seeded.repo.path, branch: "main", baseCommit: seeded.initialCommit)
    var threwForged = false
    do {
        _ = try await landing.reopenCopy(forged)
    } catch {
        threwForged = true
    }
    try require(threwForged, "reopenCopy must reject user's own folder")

    // (e) Branch checked out in user's own folder after copy deleted -> must throw, never return repo.
    let copyE = try await landing.makeCopy(taskKey: "steal-e", title: "E", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try await runGit(["worktree", "remove", copyE.path], in: seeded.repo)
    try await runGit(["switch", "--quiet", copyE.branch], in: seeded.repo)
    var threwCheckedOutInRepo = false
    do {
        _ = try await landing.reopenCopy(copyE)
    } catch {
        threwCheckedOutInRepo = true
    }
    try require(threwCheckedOutInRepo, "reopenCopy must never return user's own folder even if branch is checked out there")
}

// MARK: - 5. save with odd paths, ignored files, clean nil, and conflict refusal

func testSaveOddPathsAndIgnoredFiles(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "odd", title: "Odd Paths", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)

    // Clean copy: hasChanges is false, save returns nil.
    try require(!(try await landing.hasChanges(copy)), "fresh copy must have no changes")
    try require(try await landing.changedFiles(copy).isEmpty, "fresh copy changedFiles must be empty")
    try require(try await landing.save(copy, message: "empty") == nil, "clean save must return nil")

    let oddPaths = [
        "dir with space/hello world.txt",
        "quote\"and'single.txt",
        "line1\nline2.txt",
        "中文目录/测试文件.txt",
        "rocket 🚀 file.txt",
    ]
    for path in oddPaths {
        try writeFile(copyURL.appendingPathComponent(path), "payload for \(path)\n")
    }
    // Ignored files must not count as changes or be committed.
    try writeFile(copyURL.appendingPathComponent("scratch.ignored"), "ignore me\n")
    try writeFile(copyURL.appendingPathComponent("build-out/artifact.bin"), "ignore dir\n")

    try require(try await landing.hasChanges(copy), "copy with odd files must haveChanges")
    let detected = Set(try await landing.changedFiles(copy))
    for path in oddPaths {
        try require(detected.contains(path), "changedFiles missing odd path: \(path.debugDescription), got \(detected)")
    }
    try require(!detected.contains("scratch.ignored"), "changedFiles included ignored file")
    try require(!detected.contains("build-out/artifact.bin"), "changedFiles included ignored dir file")

    // Byproducts of tools never reach the project, whether or not it has an ignore file; a folder of
    // that name the project tracks is its own business.
    try writeFile(copyURL.appendingPathComponent("__pycache__/a.cpython-315.pyc"), "x")
    try writeFile(copyURL.appendingPathComponent("中文目录/__pycache__/b.pyc"), "x")
    try writeFile(copyURL.appendingPathComponent("new/deep/node_modules/m/index.js"), "x")
    try writeFile(copyURL.appendingPathComponent("vendor/node_modules/kept/index.js"), "x")
    let copyGit = Git(copy.path)
    try Git.check(await copyGit.run(["add", "-f", "--", "vendor/node_modules/kept/index.js"]))
    try writeFile(copyURL.appendingPathComponent("vendor/node_modules/kept/more.js"), "x")

    let message = "Add odd-path files"
    guard let savedCommit = try await landing.save(copy, message: message) else {
        throw CheckFailure("save returned nil with uncommitted odd files")
    }
    let committedFiles = Set(try await lsTreePaths(of: savedCommit, in: seeded.repo))
    for path in oddPaths {
        try require(committedFiles.contains(path), "saved commit missing odd path: \(path.debugDescription)")
    }
    try require(!committedFiles.contains("scratch.ignored"), "saved commit included ignored file")
    try require(!committedFiles.contains { $0.contains("__pycache__") || $0.hasPrefix("new/") }, "saved commit included byproducts: \(committedFiles)")
    for path in ["__pycache__/a.cpython-315.pyc", "中文目录/__pycache__/b.pyc", "new/deep/node_modules/m/index.js"] {
        try require(FileManager.default.fileExists(atPath: copyURL.appendingPathComponent(path).path), "save deleted \(path)")
    }
    try require(try await landing.unsavedFiles(copy).isEmpty, "byproducts count as unsaved")
    try require(!(try await landing.changedFiles(copy)).contains { $0.contains("__pycache__") || $0.hasPrefix("new/") }, "byproducts count as changes")
    try require(committedFiles.contains("vendor/node_modules/kept/index.js") && committedFiles.contains("vendor/node_modules/kept/more.js"), "a tracked folder lost its files")
    try require(!committedFiles.contains("build-out/artifact.bin"), "saved commit included ignored dir")

    let actualMessage = try await commitMessage(of: savedCommit, in: seeded.repo)
    try require(actualMessage == message, "commit message modified: \(actualMessage)")
    try require(!actualMessage.lowercased().contains("tivano"), "commit message must not add attribution")
    try require(
        try await commitAuthor(of: savedCommit, in: seeded.repo) == "Elijah Tester <elijah-test@example.invalid>",
        "save did not use user's own Git identity"
    )

    // Saving again when only ignored files remain returns nil.
    try require(try await landing.save(copy, message: "second") == nil, "second save on clean copy must return nil")

    // hasChanges still true after commit because relative to targetBranch merge base.
    try require(try await landing.hasChanges(copy), "committed copy must still report hasChanges relative to merge base")
    guard case .done = await landing.land(copy, expectedHead: savedCommit, message: "odd") else { throw CheckFailure("byproducts blocked the landing") }
}

// MARK: - 6. land clean + symlinks, executable bits, deletions, renames, case-only renames, odd paths, submodules

func testLandCleanAndSpecialEntries(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)

    // Seed a submodule origin repository with two commits.
    let subOrigin = root.appendingPathComponent("sub-origin", isDirectory: true)
    try makeDirectory(subOrigin)
    try await runGit(["-c", "init.defaultBranch=main", "init", "--quiet"], in: subOrigin)
    try await runGit(["config", "user.name", "Elijah Tester"], in: subOrigin)
    try await runGit(["config", "user.email", "elijah-test@example.invalid"], in: subOrigin)
    try await runGit(["config", "commit.gpgsign", "false"], in: subOrigin)
    try writeFile(subOrigin.appendingPathComponent("sub.txt"), "sub v1\n")
    try await runGit(["add", "sub.txt"], in: subOrigin)
    try await runGit(["commit", "--quiet", "-m", "sub v1"], in: subOrigin)
    let subC1 = try await runGit(["rev-parse", "HEAD"], in: subOrigin).trimmedOutput
    try writeFile(subOrigin.appendingPathComponent("sub.txt"), "sub v2\n")
    try await runGit(["add", "sub.txt"], in: subOrigin)
    try await runGit(["commit", "--quiet", "-m", "sub v2"], in: subOrigin)
    let subC2 = try await runGit(["rev-parse", "HEAD"], in: subOrigin).trimmedOutput

    // Add initial files for deletion, rename, case-only rename, and submodule in main repo.
    try writeFile(seeded.repo.appendingPathComponent("delete-me.txt"), "bye\n")
    try writeFile(seeded.repo.appendingPathComponent("rename-old.txt"), "same content for rename detection\n")
    try writeFile(seeded.repo.appendingPathComponent("CaseFile.txt"), "case content\n")
    try await runGit(["add", "delete-me.txt", "rename-old.txt", "CaseFile.txt"], in: seeded.repo)
    try await runGit(["-c", "protocol.file.allow=always", "submodule", "add", "--quiet", subOrigin.path, "sub"], in: seeded.repo)
    try await runGit(["checkout", "--quiet", subC1], in: seeded.repo.appendingPathComponent("sub"))
    try await runGit(["add", "sub"], in: seeded.repo)
    try await runGit(["commit", "--quiet", "-m", "seed special entries"], in: seeded.repo)
    let tipBefore = try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "special", title: "Special", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)

    // Deletion
    try FileManager.default.removeItem(at: copyURL.appendingPathComponent("delete-me.txt"))
    // Rename
    try await runGit(["mv", "rename-old.txt", "rename-new.txt"], in: copyURL)
    // Case-only rename
    try await runGit(["mv", "CaseFile.txt", "casefile.txt"], in: copyURL)
    // Executable script
    let scriptURL = copyURL.appendingPathComponent("run.sh")
    try writeFile(scriptURL, "#!/bin/sh\necho hi\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    // Symlink
    try FileManager.default.createSymbolicLink(
        atPath: copyURL.appendingPathComponent("link.txt").path,
        withDestinationPath: "base.txt"
    )
    // Odd paths
    let oddPath = "中文 \"space\"\n🚀.txt"
    try writeFile(copyURL.appendingPathComponent(oddPath), "odd landed\n")
    // Submodule pointer update to subC2
    try await runGit(["update-index", "--cacheinfo", "160000,\(subC2),sub"], in: copyURL)

    // Save two commits to verify land squashes them into ONE commit on targetBranch.
    let firstSave = try await landing.save(copy, message: "wip 1")
    try require(firstSave != nil, "expected first save")
    try writeFile(copyURL.appendingPathComponent("second.txt"), "two\n")
    guard let expectedHead = try await landing.save(copy, message: "wip 2") else {
        throw CheckFailure("expected second save")
    }

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "Land special entries")
    guard case .done(let landedCommit, let files) = outcome else {
        throw CheckFailure("expected .done for special land, got \(outcome)")
    }
    try require(try await commitParents(of: landedCommit, in: seeded.repo) == [tipBefore], "land must create one commit on tip")
    try require(try await commitMessage(of: landedCommit, in: seeded.repo) == "Land special entries", "landed message mismatch")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == landedCommit, "target HEAD did not advance")

    let treePaths = Set(try await lsTreePaths(of: landedCommit, in: seeded.repo))
    try require(!treePaths.contains("delete-me.txt"), "deleted file still present")
    try require(!treePaths.contains("rename-old.txt") && treePaths.contains("rename-new.txt"), "rename failed")
    try require(!treePaths.contains("CaseFile.txt") && treePaths.contains("casefile.txt"), "case-only rename failed: \(treePaths)")
    try require(treePaths.contains(oddPath), "odd path missing from landed tree")
    try require(files.contains(oddPath), "odd path missing from landed files: \(files)")

    let scriptEntry = try await lsTreeEntry(of: "run.sh", in: landedCommit, repo: seeded.repo)
    try require(scriptEntry.hasPrefix("100755 "), "executable bit lost: \(scriptEntry)")
    let linkEntry = try await lsTreeEntry(of: "link.txt", in: landedCommit, repo: seeded.repo)
    try require(linkEntry.hasPrefix("120000 "), "symlink mode lost: \(linkEntry)")
    try require(
        try FileManager.default.destinationOfSymbolicLink(atPath: seeded.repo.appendingPathComponent("link.txt").path) == "base.txt",
        "symlink target mismatch in target checkout"
    )
    let subEntry = try await lsTreeEntry(of: "sub", in: landedCommit, repo: seeded.repo)
    try require(subEntry.hasPrefix("160000 commit \(subC2)"), "submodule gitlink did not land: \(subEntry)")

    // Landing again with identical tree returns .nothing.
    let copyHeadAfter = try await runGit(["rev-parse", "HEAD"], in: copyURL).trimmedOutput
    try require(copyHeadAfter == landedCommit, "copy was not moved to landedCommit after land")
    let repeatOutcome = await landing.land(copy, expectedHead: copyHeadAfter, message: "noop")
    try require(repeatOutcome == .nothing, "expected .nothing when tree matches tip, got \(repeatOutcome)")
}

// MARK: - 7. land with unrelated dirty, staged, and untracked work (byte-for-byte & status)

func testLandWithUnrelatedDirtyStagedUntracked(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    try writeFile(seeded.repo.appendingPathComponent("keep-mod.txt"), "original mod\n")
    try writeFile(seeded.repo.appendingPathComponent("keep-staged.txt"), "original staged\n")
    try writeFile(seeded.repo.appendingPathComponent("keep-both.txt"), "original both\n")
    try await runGit(["add", "keep-mod.txt", "keep-staged.txt", "keep-both.txt"], in: seeded.repo)
    try await runGit(["commit", "--quiet", "-m", "add unrelated files"], in: seeded.repo)

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "unrel", title: "Unrelated", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)
    try writeFile(copyURL.appendingPathComponent("feature.txt"), "new feature\n")
    try writeFile(copyURL.appendingPathComponent("base.txt"), "line 1 updated\nline 2\nline 3\n")
    guard let expectedHead = try await landing.save(copy, message: "feature work") else {
        throw CheckFailure("expected save commit")
    }

    // Populate unrelated uncommitted, staged, both-staged-and-dirty, staged-added, and untracked files in user's folder.
    let modBytes = Data([0x00, 0x01, 0x02, 0xFF, 0x41, 0x0A])
    let stagedBytes = Data("staged exact bytes\n".utf8)
    let bothStagedBytes = Data("staged half\n".utf8)
    let bothWorktreeBytes = Data("worktree half with trailing bytes \u{1F680}".utf8)
    let addedStagedBytes = Data("brand new staged file\n".utf8)
    let untrackedBytes = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x0A])

    try writeBytes(seeded.repo.appendingPathComponent("keep-mod.txt"), modBytes)
    try writeBytes(seeded.repo.appendingPathComponent("keep-staged.txt"), stagedBytes)
    try await runGit(["add", "keep-staged.txt"], in: seeded.repo)
    try writeBytes(seeded.repo.appendingPathComponent("keep-both.txt"), bothStagedBytes)
    try await runGit(["add", "keep-both.txt"], in: seeded.repo)
    try writeBytes(seeded.repo.appendingPathComponent("keep-both.txt"), bothWorktreeBytes)
    try writeBytes(seeded.repo.appendingPathComponent("keep-added.txt"), addedStagedBytes)
    try await runGit(["add", "keep-added.txt"], in: seeded.repo)
    try writeBytes(seeded.repo.appendingPathComponent("keep-untracked.txt"), untrackedBytes)

    let statusBefore = try await rawPorcelainStatus(in: seeded.repo)

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "Land feature alongside dirty work")
    guard case .done(_, let files) = outcome else {
        throw CheckFailure("expected .done with unrelated dirty work, got \(outcome)")
    }
    try require(Set(files) == Set(["feature.txt", "base.txt"]), "unexpected landed files: \(files)")

    // Verify landed changes arrived in target checkout.
    try require(try readText(seeded.repo.appendingPathComponent("feature.txt")) == "new feature\n", "feature.txt not landed")
    try require(try readText(seeded.repo.appendingPathComponent("base.txt")) == "line 1 updated\nline 2\nline 3\n", "base.txt not landed")

    // Verify every unrelated file survived byte-for-byte, staged state included, and git status is identical.
    let statusAfter = try await rawPorcelainStatus(in: seeded.repo)
    try require(statusAfter == statusBefore, "git status --porcelain changed after land")
    try require(try readBytes(seeded.repo.appendingPathComponent("keep-mod.txt")) == modBytes, "keep-mod.txt bytes changed")
    try require(try readBytes(seeded.repo.appendingPathComponent("keep-staged.txt")) == stagedBytes, "keep-staged.txt bytes changed")
    try require(try readBytes(seeded.repo.appendingPathComponent("keep-both.txt")) == bothWorktreeBytes, "keep-both.txt worktree bytes changed")
    try require(try readBytes(seeded.repo.appendingPathComponent("keep-added.txt")) == addedStagedBytes, "keep-added.txt bytes changed")
    try require(try readBytes(seeded.repo.appendingPathComponent("keep-untracked.txt")) == untrackedBytes, "keep-untracked.txt bytes changed")

    let idxStaged = try await runGit(["show", ":keep-staged.txt"], in: seeded.repo).stdout
    let idxBoth = try await runGit(["show", ":keep-both.txt"], in: seeded.repo).stdout
    let idxAdded = try await runGit(["show", ":keep-added.txt"], in: seeded.repo).stdout
    try require(idxStaged == stagedBytes, "keep-staged.txt index blob changed")
    try require(idxBoth == bothStagedBytes, "keep-both.txt index blob changed")
    try require(idxAdded == addedStagedBytes, "keep-added.txt index blob changed")
}

// MARK: - 8. land with overlapping dirty file (unstaged and staged)

func testLandOverlappingDirtyFile(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "dirty-overlap", title: "Overlap", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("base.txt"), "copy change\n")
    guard let expectedHead = try await landing.save(copy, message: "edit base") else {
        throw CheckFailure("expected save")
    }

    // Unstaged overlap in user's folder.
    let userBytes = Data("user unsaved edits\n".utf8)
    try writeBytes(seeded.repo.appendingPathComponent("base.txt"), userBytes)
    let outcome1 = await landing.land(copy, expectedHead: expectedHead, message: "should block")
    guard case .blocked(reason: .dirtyFiles(let paths1)) = outcome1 else {
        throw CheckFailure("expected .blocked(.dirtyFiles) for unstaged overlap, got \(outcome1)")
    }
    try require(paths1.contains("base.txt"), "expected base.txt in dirtyFiles: \(paths1)")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == seeded.initialCommit, "HEAD moved on blocked land")
    try require(try readBytes(seeded.repo.appendingPathComponent("base.txt")) == userBytes, "user dirty file modified")

    // Staged overlap in user's folder.
    try await runGit(["add", "base.txt"], in: seeded.repo)
    let outcome2 = await landing.land(copy, expectedHead: expectedHead, message: "should block staged")
    guard case .blocked(reason: .dirtyFiles(let paths2)) = outcome2 else {
        throw CheckFailure("expected .blocked(.dirtyFiles) for staged overlap, got \(outcome2)")
    }
    try require(paths2.contains("base.txt"), "expected base.txt in staged dirtyFiles: \(paths2)")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == seeded.initialCommit, "HEAD moved on staged block")
}

// MARK: - 9. land with overlapping untracked file

func testLandOverlappingUntrackedFile(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "untracked-overlap", title: "Untracked", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("collision.txt"), "from copy\n")
    guard let expectedHead = try await landing.save(copy, message: "add collision") else {
        throw CheckFailure("expected save")
    }

    let userBytes = Data("user untracked content\n".utf8)
    try writeBytes(seeded.repo.appendingPathComponent("collision.txt"), userBytes)

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "should block untracked")
    guard case .blocked(reason: .dirtyFiles(let paths)) = outcome else {
        throw CheckFailure("expected .blocked(.dirtyFiles) for untracked overlap, got \(outcome)")
    }
    try require(paths.contains("collision.txt"), "expected collision.txt in dirtyFiles: \(paths)")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == seeded.initialCommit, "HEAD moved on untracked block")
    try require(try readBytes(seeded.repo.appendingPathComponent("collision.txt")) == userBytes, "user untracked file modified")
}

// MARK: - 10. land with target not checked out anywhere

func testLandTargetNotCheckedOut(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    try await runGit(["switch", "--quiet", "-c", "other"], in: seeded.repo)
    try writeFile(seeded.repo.appendingPathComponent("other-dirty.txt"), "untouched\n")

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "unco", title: "Unchecked", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("on-main.txt"), "hello main\n")
    guard let expectedHead = try await landing.save(copy, message: "commit on main") else {
        throw CheckFailure("expected save")
    }

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "Land to unchecked-out main")
    guard case .done(let landedCommit, let files) = outcome else {
        throw CheckFailure("expected .done for unchecked-out target, got \(outcome)")
    }
    try require(files == ["on-main.txt"], "unexpected files: \(files)")
    try require(
        try await runGit(["rev-parse", "refs/heads/main"], in: seeded.repo).trimmedOutput == landedCommit,
        "refs/heads/main did not advance"
    )
    try require(
        try await runGit(["symbolic-ref", "--short", "HEAD"], in: seeded.repo).trimmedOutput == "other",
        "repo switched away from other"
    )
    try require(!FileManager.default.fileExists(atPath: seeded.repo.appendingPathComponent("on-main.txt").path), "other checkout was modified")
    try require(try readText(seeded.repo.appendingPathComponent("other-dirty.txt")) == "untouched\n", "other checkout dirty file lost")
}

// MARK: - 11. target checked out in another worktree

func testLandTargetInAnotherWorktree(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    try await runGit(["switch", "--quiet", "-c", "other"], in: seeded.repo)
    let targetWT = root.appendingPathComponent("main-wt", isDirectory: true)
    try await runGit(["worktree", "add", "--quiet", targetWT.path, "main"], in: seeded.repo)

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "other-wt", title: "Other WT", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("via-wt.txt"), "from other wt\n")
    guard let expectedHead = try await landing.save(copy, message: "via wt") else {
        throw CheckFailure("expected save")
    }

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "Land into other worktree")
    guard case .done(let landedCommit, _) = outcome else {
        throw CheckFailure("expected .done for target in another worktree, got \(outcome)")
    }
    try require(try await runGit(["rev-parse", "HEAD"], in: targetWT).trimmedOutput == landedCommit, "target worktree did not advance")
    try require(try readText(targetWT.appendingPathComponent("via-wt.txt")) == "from other wt\n", "target worktree missing landed file")
    try require(try await runGit(["symbolic-ref", "--short", "HEAD"], in: seeded.repo).trimmedOutput == "other", "main repo branch changed")
}

// MARK: - 12. target moved & expectedHead mismatch & dirty copy

func testTargetMovedAndExpectedHeadMismatch(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "moved", title: "Moved", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)

    try writeFile(copyURL.appendingPathComponent("f1.txt"), "v1\n")
    guard let head1 = try await landing.save(copy, message: "v1") else { throw CheckFailure("expected head1") }
    try writeFile(copyURL.appendingPathComponent("f2.txt"), "v2\n")
    guard let head2 = try await landing.save(copy, message: "v2") else { throw CheckFailure("expected head2") }

    // expectedHead mismatch (stale head1 while copy is at head2).
    let mismatch = await landing.land(copy, expectedHead: head1, message: "stale head")
    try require(mismatch == .blocked(reason: .targetMoved), "expected .targetMoved for expectedHead mismatch, got \(mismatch)")

    // Dirty copy must not land unchecked edits.
    try writeFile(copyURL.appendingPathComponent("unchecked.txt"), "not saved\n")
    let dirtyCopy = await landing.land(copy, expectedHead: head2, message: "dirty copy")
    try require(dirtyCopy == .blocked(reason: .targetMoved), "expected .targetMoved for dirty copy, got \(dirtyCopy)")
    try FileManager.default.removeItem(at: copyURL.appendingPathComponent("unchecked.txt"))

    // Target moves between check and land.
    try writeFile(seeded.repo.appendingPathComponent("upstream.txt"), "new on main\n")
    try await runGit(["add", "upstream.txt"], in: seeded.repo)
    try await runGit(["commit", "--quiet", "-m", "advance main"], in: seeded.repo)

    let moved = await landing.land(copy, expectedHead: head2, message: "after target moved")
    try require(moved == .blocked(reason: .targetMoved), "expected .targetMoved after target advanced, got \(moved)")
}

// MARK: - 13. merge / rebase in progress in target checkout

func testOperationInProgressBlocksLand(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    // Create a conflicting branch in main repo to trigger a real merge conflict in progress.
    try await runGit(["switch", "--quiet", "-c", "side"], in: seeded.repo)
    try writeFile(seeded.repo.appendingPathComponent("base.txt"), "side line 1\nline 2\nline 3\n")
    try await runGit(["add", "base.txt"], in: seeded.repo)
    try await runGit(["commit", "--quiet", "-m", "side edit"], in: seeded.repo)

    try await runGit(["switch", "--quiet", "main"], in: seeded.repo)
    try writeFile(seeded.repo.appendingPathComponent("base.txt"), "main line 1\nline 2\nline 3\n")
    try await runGit(["add", "base.txt"], in: seeded.repo)
    try await runGit(["commit", "--quiet", "-m", "main edit"], in: seeded.repo)

    // Create copy from current main before starting the conflicting merge in user's folder.
    let copy = try await landing.makeCopy(taskKey: "op", title: "Op", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("separate.txt"), "ok\n")
    guard let expectedHead = try await landing.save(copy, message: "separate work") else {
        throw CheckFailure("expected save")
    }

    // Start a conflicting merge in user's folder (leaves MERGE_HEAD).
    let mergeAttempt = try await runGit(["merge", "side"], in: seeded.repo, allowFailure: true)
    try require(!mergeAttempt.succeeded, "expected conflicting merge in user folder")

    let outcome = await landing.land(copy, expectedHead: expectedHead, message: "during merge")
    try require(outcome == .blocked(reason: .operationInProgress), "expected .operationInProgress during merge, got \(outcome)")

    // Abort merge, then test a paused rebase (detached HEAD while rebasing main).
    try await runGit(["merge", "--abort"], in: seeded.repo)
    let rebaseAttempt = try await runGit(["rebase", "side"], in: seeded.repo, allowFailure: true)
    try require(!rebaseAttempt.succeeded, "expected conflicting rebase in user folder")

    let rebaseOutcome = await landing.land(copy, expectedHead: expectedHead, message: "during rebase")
    try require(rebaseOutcome == .blocked(reason: .operationInProgress), "expected .operationInProgress during rebase, got \(rebaseOutcome)")
}

// MARK: - 14. Two copies changing the same line -> conflict inside copy 2 -> resolve -> land

func testTwoCopiesSameLineConflictResolveAndLand(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    let copy1 = try await landing.makeCopy(taskKey: "c1", title: "Copy One", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copy2 = try await landing.makeCopy(taskKey: "c2", title: "Copy Two", workspaceSlug: "ws", in: seeded.worktreesRoot)

    try writeFile(URL(fileURLWithPath: copy1.path).appendingPathComponent("base.txt"), "copy 1 line\nline 2\nline 3\n")
    guard let head1 = try await landing.save(copy1, message: "copy 1 change") else { throw CheckFailure("expected head1") }

    try writeFile(URL(fileURLWithPath: copy2.path).appendingPathComponent("base.txt"), "copy 2 line\nline 2\nline 3\n")
    guard let head2 = try await landing.save(copy2, message: "copy 2 change") else { throw CheckFailure("expected head2") }

    // Copy 1 lands cleanly.
    let land1 = await landing.land(copy1, expectedHead: head1, message: "Land copy 1")
    guard case .done(let commit1, _) = land1 else {
        throw CheckFailure("copy 1 land failed: \(land1)")
    }
    let userStatusAfterLand1 = try await rawPorcelainStatus(in: seeded.repo)
    let userContentAfterLand1 = try readText(seeded.repo.appendingPathComponent("base.txt"))
    try require(userContentAfterLand1 == "copy 1 line\nline 2\nline 3\n", "copy 1 content not in user folder")

    // Copy 2 cannot land yet (target moved).
    let blocked2 = await landing.land(copy2, expectedHead: head2, message: "Land copy 2 early")
    try require(blocked2 == .blocked(reason: .targetMoved), "copy 2 should be blocked with targetMoved, got \(blocked2)")

    // Copy 2 brings up to date -> conflict left in progress INSIDE copy 2; user's folder untouched.
    let update2 = try await landing.bringUpToDate(copy2)
    guard case .conflict(let conflictFiles) = update2 else {
        throw CheckFailure("expected .conflict from bringUpToDate, got \(update2)")
    }
    try require(conflictFiles == ["base.txt"], "unexpected conflict files: \(conflictFiles)")
    try require(await Git(copy2.path).hasOperationInProgress(), "merge must remain in progress inside copy 2")
    let conflictedText = try readText(URL(fileURLWithPath: copy2.path).appendingPathComponent("base.txt"))
    try require(conflictedText.contains("<<<<<<<"), "expected conflict markers inside copy 2")

    // User's folder is completely untouched.
    try require(!(await Git(seeded.repo.path).hasOperationInProgress()), "user folder must not have merge in progress")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == commit1, "user HEAD changed during conflict")
    try require(try await rawPorcelainStatus(in: seeded.repo) == userStatusAfterLand1, "user status changed during conflict")
    try require(try readText(seeded.repo.appendingPathComponent("base.txt")) == userContentAfterLand1, "user base.txt changed during conflict")

    // save() must refuse while copy 2 has unresolved conflict / merge in progress.
    var saveRefused = false
    do {
        _ = try await landing.save(copy2, message: "must fail")
    } catch {
        saveRefused = true
    }
    try require(saveRefused, "save must refuse during unresolved conflict")

    // Resolve inside copy 2, complete merge commit, then land.
    let copy2URL = URL(fileURLWithPath: copy2.path)
    try writeFile(copy2URL.appendingPathComponent("base.txt"), "combined 1 + 2\nline 2\nline 3\n")
    try await runGit(["add", "base.txt"], in: copy2URL)
    try await runGit(["commit", "--no-edit", "--quiet"], in: copy2URL)
    let resolvedHead2 = try await runGit(["rev-parse", "HEAD"], in: copy2URL).trimmedOutput

    let land2 = await landing.land(copy2, expectedHead: resolvedHead2, message: "Land resolved copy 2")
    guard case .done(_, let files2) = land2 else {
        throw CheckFailure("copy 2 land after resolution failed: \(land2)")
    }
    try require(files2 == ["base.txt"], "unexpected files2: \(files2)")
    try require(
        try readText(seeded.repo.appendingPathComponent("base.txt")) == "combined 1 + 2\nline 2\nline 3\n",
        "resolved content not in user folder"
    )
}

// MARK: - 15. Two copies landing at the same time & repositoryBusy

func testTwoCopiesLandSimultaneouslyAndBusyLease(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    let copy1 = try await landing.makeCopy(taskKey: "race-1", title: "Race 1", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copy2 = try await landing.makeCopy(taskKey: "race-2", title: "Race 2", workspaceSlug: "ws", in: seeded.worktreesRoot)

    try writeFile(URL(fileURLWithPath: copy1.path).appendingPathComponent("r1.txt"), "one\n")
    guard let head1 = try await landing.save(copy1, message: "r1") else { throw CheckFailure("expected head1") }
    try writeFile(URL(fileURLWithPath: copy2.path).appendingPathComponent("r2.txt"), "two\n")
    guard let head2 = try await landing.save(copy2, message: "r2") else { throw CheckFailure("expected head2") }

    let (o1, o2): (WorkspaceLanding.Outcome, WorkspaceLanding.Outcome) = await withTaskGroup(of: (Int, WorkspaceLanding.Outcome).self) { group in
        group.addTask { (1, await landing.land(copy1, expectedHead: head1, message: "Land race 1")) }
        group.addTask { (2, await landing.land(copy2, expectedHead: head2, message: "Land race 2")) }
        var r1: WorkspaceLanding.Outcome = .nothing
        var r2: WorkspaceLanding.Outcome = .nothing
        for await (index, outcome) in group {
            if index == 1 { r1 = outcome } else { r2 = outcome }
        }
        return (r1, r2)
    }

    let isDone: (WorkspaceLanding.Outcome) -> Bool = {
        if case .done = $0 { return true }
        return false
    }
    let isValidRaceBlock: (WorkspaceLanding.Outcome) -> Bool = {
        $0 == .blocked(reason: .targetMoved) || $0 == .blocked(reason: .repositoryBusy)
    }
    try require(
        (isDone(o1) && isValidRaceBlock(o2)) || (isDone(o2) && isValidRaceBlock(o1)),
        "expected exactly one done and one targetMoved/repositoryBusy, got o1=\(o1), o2=\(o2)"
    )

    // The blocked copy brings itself up to date and lands cleanly.
    let secondCopy = isDone(o1) ? copy2 : copy1
    let updated = try await landing.bringUpToDate(secondCopy)
    guard case .done(let updatedHead, _) = updated else {
        throw CheckFailure("second copy bringUpToDate failed: \(updated)")
    }
    let secondLand = await landing.land(secondCopy, expectedHead: updatedHead, message: "Land second race copy")
    guard case .done = secondLand else {
        throw CheckFailure("second copy land failed: \(secondLand)")
    }
    try require(try readText(seeded.repo.appendingPathComponent("r1.txt")) == "one\n", "r1.txt missing")
    try require(try readText(seeded.repo.appendingPathComponent("r2.txt")) == "two\n", "r2.txt missing")

    // Holding repositoryWriteLease externally causes land to return .repositoryBusy without waiting forever.
    let copy3 = try await landing.makeCopy(taskKey: "busy", title: "Busy", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy3.path).appendingPathComponent("busy.txt"), "busy\n")
    guard let head3 = try await landing.save(copy3, message: "busy") else { throw CheckFailure("expected head3") }

    let heldLease = try await Git(seeded.repo.path).repositoryWriteLease(wait: false)
    defer { withExtendedLifetime(heldLease) {} }
    let start = ContinuousClock.now
    let busyOutcome = await landing.land(copy3, expectedHead: head3, message: "blocked by lease")
    let elapsed = ContinuousClock.now - start
    try require(busyOutcome == .blocked(reason: .repositoryBusy), "expected .repositoryBusy, got \(busyOutcome)")
    try require(elapsed < .seconds(10), "repositoryBusy waited too long: \(elapsed)")
}

// MARK: - 16. Continue after landing and land again

func testContinueAfterLandingAndLandAgain(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "cont", title: "Continue", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)

    try writeFile(copyURL.appendingPathComponent("part1.txt"), "part 1\n")
    guard let head1 = try await landing.save(copy, message: "part 1") else { throw CheckFailure("expected head1") }
    let land1 = await landing.land(copy, expectedHead: head1, message: "Land part 1")
    guard case .done(let commit1, _) = land1 else { throw CheckFailure("land1 failed: \(land1)") }

    // Copy branch was reset --keep to commit1 and is clean.
    try require(try await runGit(["rev-parse", "HEAD"], in: copyURL).trimmedOutput == commit1, "copy did not advance to commit1")
    try require(!(try await landing.hasChanges(copy)), "copy should report no changes right after landing")

    // Continue working in the same copy and land again.
    try writeFile(copyURL.appendingPathComponent("part2.txt"), "part 2\n")
    guard let head2 = try await landing.save(copy, message: "part 2") else { throw CheckFailure("expected head2") }
    let land2 = await landing.land(copy, expectedHead: head2, message: "Land part 2")
    guard case .done(let commit2, let files2) = land2 else { throw CheckFailure("land2 failed: \(land2)") }

    try require(files2 == ["part2.txt"], "second land should only include part2.txt, got \(files2)")
    try require(try await commitParents(of: commit2, in: seeded.repo) == [commit1], "second land parent must be commit1")
    try require(try readText(seeded.repo.appendingPathComponent("part1.txt")) == "part 1\n", "part1.txt missing")
    try require(try readText(seeded.repo.appendingPathComponent("part2.txt")) == "part 2\n", "part2.txt missing")
}

// MARK: - 17, 18, 19, 20. Undo clean, after unrelated work, conflicting, twice, and non-ancestor

func testUndoScenarios(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    // (a) Clean undo & undo twice.
    let copyA = try await landing.makeCopy(taskKey: "u-a", title: "Undo A", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyA.path).appendingPathComponent("added-a.txt"), "hello a\n")
    guard let headA = try await landing.save(copyA, message: "a") else { throw CheckFailure("expected headA") }
    guard case .done(let commitA, _) = await landing.land(copyA, expectedHead: headA, message: "Land A") else {
        throw CheckFailure("land A failed")
    }
    try require(FileManager.default.fileExists(atPath: seeded.repo.appendingPathComponent("added-a.txt").path), "added-a missing")

    let undoA1 = await landing.undo(landedCommit: commitA, message: "Undo A")
    guard case .done(let undoCommitA, let undoFilesA) = undoA1 else {
        throw CheckFailure("expected clean undo of A, got \(undoA1)")
    }
    try require(undoFilesA == ["added-a.txt"], "unexpected undoFilesA: \(undoFilesA)")
    try require(!FileManager.default.fileExists(atPath: seeded.repo.appendingPathComponent("added-a.txt").path), "added-a still exists after undo")
    try require(try await commitMessage(of: undoCommitA, in: seeded.repo) == "Undo A", "undo message mismatch")

    // Undo twice -> .nothing.
    let undoA2 = await landing.undo(landedCommit: commitA, message: "Undo A again")
    try require(undoA2 == .nothing, "second undo of A must return .nothing, got \(undoA2)")

    // (b) Undo after later unrelated work.
    let copyB1 = try await landing.makeCopy(taskKey: "u-b1", title: "B1", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyB1.path).appendingPathComponent("b1.txt"), "b1\n")
    guard let headB1 = try await landing.save(copyB1, message: "b1") else { throw CheckFailure("expected headB1") }
    guard case .done(let commitB1, _) = await landing.land(copyB1, expectedHead: headB1, message: "Land B1") else {
        throw CheckFailure("land B1 failed")
    }

    let copyB2 = try await landing.makeCopy(taskKey: "u-b2", title: "B2", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyB2.path).appendingPathComponent("b2.txt"), "b2\n")
    guard let headB2 = try await landing.save(copyB2, message: "b2") else { throw CheckFailure("expected headB2") }
    guard case .done(_, _) = await landing.land(copyB2, expectedHead: headB2, message: "Land B2") else {
        throw CheckFailure("land B2 failed")
    }

    let undoB1 = await landing.undo(landedCommit: commitB1, message: "Undo B1 after B2")
    guard case .done(_, let undoFilesB1) = undoB1 else {
        throw CheckFailure("expected undo B1 after unrelated B2 to succeed, got \(undoB1)")
    }
    try require(undoFilesB1 == ["b1.txt"], "unexpected undoFilesB1: \(undoFilesB1)")
    try require(!FileManager.default.fileExists(atPath: seeded.repo.appendingPathComponent("b1.txt").path), "b1.txt not removed")
    try require(try readText(seeded.repo.appendingPathComponent("b2.txt")) == "b2\n", "later unrelated b2.txt lost")

    // (c) Undo conflicting with later work -> .conflict(files) and nothing changes.
    let copyC1 = try await landing.makeCopy(taskKey: "u-c1", title: "C1", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyC1.path).appendingPathComponent("base.txt"), "v1 line\nline 2\nline 3\n")
    guard let headC1 = try await landing.save(copyC1, message: "c1") else { throw CheckFailure("expected headC1") }
    guard case .done(let commitC1, _) = await landing.land(copyC1, expectedHead: headC1, message: "Land C1") else {
        throw CheckFailure("land C1 failed")
    }

    let copyC2 = try await landing.makeCopy(taskKey: "u-c2", title: "C2", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyC2.path).appendingPathComponent("base.txt"), "v2 line\nline 2\nline 3\n")
    guard let headC2 = try await landing.save(copyC2, message: "c2") else { throw CheckFailure("expected headC2") }
    guard case .done(let commitC2, _) = await landing.land(copyC2, expectedHead: headC2, message: "Land C2") else {
        throw CheckFailure("land C2 failed")
    }

    let statusBeforeConflictUndo = try await rawPorcelainStatus(in: seeded.repo)
    let undoConflict = await landing.undo(landedCommit: commitC1, message: "Conflicting undo")
    guard case .conflict(let conflictFiles) = undoConflict else {
        throw CheckFailure("expected .conflict for conflicting undo, got \(undoConflict)")
    }
    try require(conflictFiles == ["base.txt"], "unexpected undo conflict files: \(conflictFiles)")
    try require(try await runGit(["rev-parse", "HEAD"], in: seeded.repo).trimmedOutput == commitC2, "HEAD moved on conflicting undo")
    try require(try await rawPorcelainStatus(in: seeded.repo) == statusBeforeConflictUndo, "status changed on conflicting undo")
    try require(try readText(seeded.repo.appendingPathComponent("base.txt")) == "v2 line\nline 2\nline 3\n", "base.txt changed on conflicting undo")

    // (d) Commit not an ancestor of target tip -> .nothing.
    let copyD = try await landing.makeCopy(taskKey: "u-d", title: "D", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyD.path).appendingPathComponent("unlanded.txt"), "d\n")
    guard let unlandedCommit = try await landing.save(copyD, message: "unlanded") else { throw CheckFailure("expected unlanded") }
    let nonAncestor = await landing.undo(landedCommit: unlandedCommit, message: "Not landed")
    try require(nonAncestor == .nothing, "undo of non-ancestor must return .nothing, got \(nonAncestor)")
}

// MARK: - 21. Failing pre-commit & post-merge hooks in user's repository are not run

func testFailingHooksNotRun(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let sentinel = root.appendingPathComponent("hook-ran.sentinel")
    let hooksDir = seeded.repo.appendingPathComponent(".git/hooks", isDirectory: true)
    try makeDirectory(hooksDir)

    let hookScript = """
    #!/bin/sh
    echo "$0" >> "\(sentinel.path)"
    exit 42
    """
    for hook in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-checkout", "pre-merge-commit", "post-merge"] {
        let hookURL = hooksDir.appendingPathComponent(hook)
        try writeFile(hookURL, hookScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookURL.path)
    }

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "hooks", title: "Hooks", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copy.path).appendingPathComponent("h.txt"), "no hooks\n")
    guard let expectedHead = try await landing.save(copy, message: "save without hooks") else {
        throw CheckFailure("expected save")
    }
    let landed = await landing.land(copy, expectedHead: expectedHead, message: "land without hooks")
    guard case .done(let commit, _) = landed else {
        throw CheckFailure("land failed with hooks installed: \(landed)")
    }
    let undone = await landing.undo(landedCommit: commit, message: "undo without hooks")
    guard case .done = undone else {
        throw CheckFailure("undo failed with hooks installed: \(undone)")
    }
    try await landing.discard(copy)

    try require(!FileManager.default.fileExists(atPath: sentinel.path), "a user Git hook was executed")
}

// MARK: - 22. Missing user.name produces clear error in save, land, and undo

func testMissingUserName(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root, configureIdentity: false)
    // Configure only user.email so user.name is definitely missing.
    try await runGit(["config", "user.email", "only-email@example.invalid"], in: seeded.repo)

    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let copy = try await landing.makeCopy(taskKey: "noid", title: "No Identity", workspaceSlug: "ws", in: seeded.worktreesRoot)
    let copyURL = URL(fileURLWithPath: copy.path)
    try writeFile(copyURL.appendingPathComponent("x.txt"), "need identity\n")

    // save() must throw clear text mentioning user.name.
    var saveErrorText: String?
    do {
        _ = try await landing.save(copy, message: "should fail")
    } catch {
        saveErrorText = error.localizedDescription
    }
    try require(saveErrorText != nil, "save must throw when user.name is not configured")
    try require(
        saveErrorText!.lowercased().contains("user.name"),
        "save error text should mention user.name, got: \(saveErrorText!)"
    )

    // Create a valid commit with explicit CLI identity so we can test land() without user.name configured.
    try await runGit(["add", "x.txt"], in: copyURL)
    try await runGit(
        ["-c", "user.name=Temp", "-c", "user.email=temp@example.invalid", "commit", "--quiet", "-m", "temp"],
        in: copyURL
    )
    let expectedHead = try await runGit(["rev-parse", "HEAD"], in: copyURL).trimmedOutput

    let landOutcome = await landing.land(copy, expectedHead: expectedHead, message: "land without user.name")
    guard case .failed(let landError) = landOutcome else {
        throw CheckFailure("expected .failed from land without user.name, got \(landOutcome)")
    }
    try require(
        landError.lowercased().contains("user.name"),
        "land error text should mention user.name, got: \(landError)"
    )

    // Land a commit with identity temporarily, then unset user.name and test undo().
    try await runGit(["config", "user.name", "Temporary Name"], in: seeded.repo)
    guard case .done(let landedCommit, _) = await landing.land(copy, expectedHead: expectedHead, message: "landed") else {
        throw CheckFailure("expected land with temporary identity to succeed")
    }
    try await runGit(["config", "--unset", "user.name"], in: seeded.repo)

    let undoOutcome = await landing.undo(landedCommit: landedCommit, message: "undo without user.name")
    guard case .failed(let undoError) = undoOutcome else {
        throw CheckFailure("expected .failed from undo without user.name, got \(undoOutcome)")
    }
    try require(
        undoError.lowercased().contains("user.name"),
        "undo error text should mention user.name, got: \(undoError)"
    )
}

// MARK: - 23. discard keeps branch with unmerged commits, deletes branch without

func testDiscardBranchRetention(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")

    // Copy 1 has no commits beyond targetBranch -> discard removes folder AND branch.
    let copyClean = try await landing.makeCopy(taskKey: "disc-clean", title: "Clean", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try await landing.discard(copyClean)
    try require(!FileManager.default.fileExists(atPath: copyClean.path), "discard did not remove clean copy folder")
    let cleanRef = try await runGit(["show-ref", "--verify", "--quiet", "refs/heads/\(copyClean.branch)"], in: seeded.repo, allowFailure: true)
    try require(!cleanRef.succeeded, "discard should delete branch with no unique commits")

    // Copy 2 has a commit not in targetBranch -> discard removes folder AND keeps branch.
    let copyKeep = try await landing.makeCopy(taskKey: "disc-keep", title: "Keep", workspaceSlug: "ws", in: seeded.worktreesRoot)
    try writeFile(URL(fileURLWithPath: copyKeep.path).appendingPathComponent("saved.txt"), "keep me\n")
    guard let savedCommit = try await landing.save(copyKeep, message: "unmerged work") else {
        throw CheckFailure("expected save")
    }
    try await landing.discard(copyKeep)
    try require(!FileManager.default.fileExists(atPath: copyKeep.path), "discard did not remove copyKeep folder")
    let keptCommit = try await runGit(["rev-parse", "--verify", "refs/heads/\(copyKeep.branch)"], in: seeded.repo).trimmedOutput
    try require(keptCommit == savedCommit, "discard lost branch with unmerged commit")
}

// MARK: - 24. Older Git (< 2.40) detection in undo

func testOlderGitUndo(_ root: URL) async throws {
    let seeded = try await seedRepository(at: root)
    let landing = WorkspaceLanding(repository: seeded.repo.path, targetBranch: "main")
    let outcome = await landing.undo(landedCommit: seeded.initialCommit, message: "undo on old git")
    guard case .failed(let message) = outcome else {
        throw CheckFailure("expected .failed on Git < 2.40, got \(outcome)")
    }
    try require(message.contains("2.40"), "older-Git error must clearly mention 2.40, got: \(message)")
}

@main
enum WorkspaceLandingChecks {
    static func main() async {
        let suiteRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tivano-workspace-landing-\(UUID().uuidString)", isDirectory: true)
        do {
            try makeDirectory(suiteRoot)
        } catch {
            fputs("FAIL: could not create suite temp directory: \(error)\n", stderr)
            exit(1)
        }
        defer { try? FileManager.default.removeItem(at: suiteRoot) }

        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--scenario", CommandLine.arguments[2] == "older-git" {
            do {
                try await testOlderGitUndo(suiteRoot.appendingPathComponent("older-git", isDirectory: true))
                print("PASS older-git undo version gate")
                return
            } catch {
                fputs("FAIL [older-git]: \(error)\n", stderr)
                exit(1)
            }
        }

        let scenarios: [(String, @Sendable (URL) async throws -> Void)] = [
            ("targetBranch", testTargetBranch),
            ("makeCopy-twice-and-collision", testMakeCopyTwiceAndCollision),
            ("reopen-after-delete", testReopenAfterFolderDeleted),
            ("stolen-folder-never-returned", testStolenFolderNeverReturned),
            ("save-odd-paths-and-ignored", testSaveOddPathsAndIgnoredFiles),
            ("land-clean-and-special-entries", testLandCleanAndSpecialEntries),
            ("land-unrelated-dirty-staged-untracked", testLandWithUnrelatedDirtyStagedUntracked),
            ("land-overlapping-dirty", testLandOverlappingDirtyFile),
            ("land-overlapping-untracked", testLandOverlappingUntrackedFile),
            ("land-target-not-checked-out", testLandTargetNotCheckedOut),
            ("land-target-in-another-worktree", testLandTargetInAnotherWorktree),
            ("target-moved-and-expected-head", testTargetMovedAndExpectedHeadMismatch),
            ("operation-in-progress-blocks-land", testOperationInProgressBlocksLand),
            ("two-copies-same-line-conflict", testTwoCopiesSameLineConflictResolveAndLand),
            ("two-copies-simultaneous-land-and-busy", testTwoCopiesLandSimultaneouslyAndBusyLease),
            ("continue-after-landing-and-land-again", testContinueAfterLandingAndLandAgain),
            ("undo-scenarios", testUndoScenarios),
            ("failing-hooks-not-run", testFailingHooksNotRun),
            ("missing-user-name", testMissingUserName),
            ("discard-branch-retention", testDiscardBranchRetention),
        ]

        let maxConcurrent = 6
        var failures: [(String, String)] = []
        await withTaskGroup(of: (String, String?).self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrent, scenarios.count) {
                let (name, run) = scenarios[nextIndex]
                let dir = suiteRoot.appendingPathComponent(name, isDirectory: true)
                nextIndex += 1
                group.addTask {
                    do {
                        try makeDirectory(dir)
                        try await run(dir)
                        return (name, nil)
                    } catch {
                        return (name, "\(error)")
                    }
                }
            }
            for await (name, failure) in group {
                if let failure {
                    failures.append((name, failure))
                    fputs("FAIL [\(name)]: \(failure)\n", stderr)
                } else {
                    print("PASS \(name)")
                }
                if nextIndex < scenarios.count {
                    let (nextName, nextRun) = scenarios[nextIndex]
                    let nextDir = suiteRoot.appendingPathComponent(nextName, isDirectory: true)
                    nextIndex += 1
                    group.addTask {
                        do {
                            try makeDirectory(nextDir)
                            try await nextRun(nextDir)
                            return (nextName, nil)
                        } catch {
                            return (nextName, "\(error)")
                        }
                    }
                }
            }
        }

        if !failures.isEmpty {
            fputs("FAIL: \(failures.count) of \(scenarios.count) scenarios failed\n", stderr)
            exit(1)
        }
        print("OK: all \(scenarios.count) workspace landing scenarios passed")
    }
}
'''

SHIMS_SWIFT = r'''import CryptoKit
import Foundation

enum AppText {
    static func localized(_ key: String) -> String { key }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct ShellResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data
    var timedOut: Bool = false

    var succeeded: Bool { status == 0 }
    var output: String { String(decoding: stdout, as: UTF8.self) }
    var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    var trimmedOutput: String { output.trimmed }
    var failureMessage: String {
        let error = errorOutput.trimmed
        let message = error.isEmpty ? trimmedOutput : error
        return message.isEmpty ? "The command failed with exit code \(status)." : message
    }
}

struct ShellError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

enum LoginEnvironment {
    static var git: URL {
        if let path = ProcessInfo.processInfo.environment["TIVANO_CHECK_GIT"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/git")
    }
    static var current: [String: String] { ProcessInfo.processInfo.environment }
    static func which(_ name: String, in environment: [String: String]? = nil) -> URL? { nil }
}

enum Shell {
    static func run(
        _ executable: URL,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory
            .appendingPathComponent("tivano-workspace-landing-cmd-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let stdinURL = scratch.appendingPathComponent("stdin")
        let stdoutURL = scratch.appendingPathComponent("stdout")
        let stderrURL = scratch.appendingPathComponent("stderr")
        try (input ?? Data()).write(to: stdinURL)
        manager.createFile(atPath: stdoutURL.path, contents: nil)
        manager.createFile(atPath: stderrURL.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: stdinURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.environment = environment ?? LoginEnvironment.current
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in
                continuation.resume()
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        return ShellResult(
            status: process.terminationStatus,
            stdout: try Data(contentsOf: stdoutURL),
            stderr: try Data(contentsOf: stderrURL)
        )
    }

    static func run(
        tool name: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 120
    ) async throws -> ShellResult {
        guard let executable = LoginEnvironment.which(name) else {
            throw ShellError("\(name) was not found on your PATH.")
        }
        return try await run(executable, arguments, in: directory, environment: environment, input: input, timeout: timeout)
    }
}

enum SharedResourceLock {
    static func url(resource: String) -> URL {
        let hash = SHA256.hash(data: Data(resource.utf8)).map { String(format: "%02x", $0) }.joined()
        let base = ProcessInfo.processInfo.environment["TIVANO_CHECK_LOCKS_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("tivano-check-locks", isDirectory: true)
        return base.appendingPathComponent("\(hash).lock")
    }
}

struct CursorOriginRemote: Equatable, Sendable {
    let owner: String
    let repo: String
    var fullName: String { "\(owner)/\(repo)" }
    var webURL: URL {
        URL(string: "https://cursor.com/codebase")!.appendingPathComponent(owner).appendingPathComponent(repo)
    }
    init?(remote: String) { nil }
}

struct MergeRequestLink: Equatable, Sendable {
    enum Forge: Equatable, Sendable { case gitlab, github, cursorOrigin, gitea }
    var url: URL
    var forge: Forge
    var number: Int
    var originRepository: String? { nil }
    init?(url: URL) { nil }
}

enum CodeHostID {
    static func remoteHost(from remote: String) -> String? { nil }
    static func resolveForge(remote: String, configuredHosts: [String: MergeRequestLink.Forge]) -> MergeRequestLink.Forge { .gitea }
}

enum CodeHostCLI {
    static func configuredHostsSnapshot() -> [String: MergeRequestLink.Forge] { [:] }
    static func resolveConfiguredHosts() async -> [String: MergeRequestLink.Forge] { [:] }
}

struct RevertPreview: Sendable {
    struct File: Identifiable, Sendable {
        let path: String
        let additions: Int
        let deletions: Int
        let isBinary: Bool
        var isKept = false
        var id: String { path }
    }
    var files: [File]
    init(files: [File]) { self.files = files }
    init(numstat text: String) throws { files = [] }
}
'''


def require_match(text: str, pattern: str, label: str, failures: list[str]) -> None:
    if not re.search(pattern, text, flags=re.MULTILINE):
        failures.append(f"{label}: missing expected pattern /{pattern}/")


def forbid_match(text: str, pattern: str, label: str, failures: list[str], *, exact_case: bool = False) -> None:
    flags = re.MULTILINE if exact_case else re.MULTILINE | re.IGNORECASE
    if re.search(pattern, text, flags=flags):
        failures.append(f"{label}: found forbidden pattern /{pattern}/")


def check_static_rules(failures: list[str]) -> None:
    source = LANDING_SOURCE.read_text(encoding="utf-8")

    require_match(source, r"\bstruct\s+WorkspaceLanding\s*:\s*Sendable\b", "WorkspaceLanding struct", failures)
    require_match(source, r"\bstruct\s+Copy\s*:\s*Hashable,\s*Sendable\b", "Copy struct", failures)
    require_match(source, r"\benum\s+Outcome\s*:\s*Hashable,\s*Sendable\b", "Outcome enum", failures)
    require_match(source, r"\benum\s+Blocked\s*:\s*Hashable,\s*Sendable\b", "Blocked enum", failures)
    require_match(source, r"static\s+func\s+targetBranch\s*\(\s*of\s+repository:\s*String\s*\)\s+async\s*->\s*String\?", "targetBranch(of:)", failures)
    require_match(source, r"func\s+makeCopy\s*\(", "makeCopy", failures)
    require_match(source, r"func\s+reopenCopy\s*\(", "reopenCopy", failures)
    require_match(source, r"func\s+save\s*\(", "save", failures)
    require_match(source, r"func\s+hasChanges\s*\(", "hasChanges", failures)
    require_match(source, r"func\s+changedFiles\s*\(", "changedFiles", failures)
    require_match(source, r"func\s+bringUpToDate\s*\(", "bringUpToDate", failures)
    require_match(source, r"func\s+land\s*\(", "land", failures)
    require_match(source, r"func\s+undo\s*\(", "undo", failures)
    require_match(source, r"func\s+discard\s*\(", "discard", failures)

    # Safety bans: no force, no stash, no reset --hard, no clean, no push, no fetch, no AI attribution.
    forbid_match(source, r"--force", "no --force", failures)
    forbid_match(source, r'"-f"', "no -f", failures, exact_case=True)  # `commit -F` is the message file
    forbid_match(source, r'"-D"', "no -D", failures, exact_case=True)  # `branch -d` refuses unmerged work
    forbid_match(source, r"--hard", "no reset --hard", failures)
    forbid_match(source, r'"stash"', "no git stash", failures)
    forbid_match(source, r'"clean"', "no git clean", failures)
    forbid_match(source, r'"push"', "no git push", failures)
    forbid_match(source, r'"fetch"', "no git fetch", failures)
    forbid_match(source, r"Co-Authored-By", "no attribution trailers", failures)


def run_swift_checks(failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-workspace-landing-checks-") as temp:
        directory = Path(temp)
        home_dir = directory / "home"
        tmp_dir = directory / "tmp"
        locks_dir = directory / "locks"
        home_dir.mkdir(mode=0o700)
        tmp_dir.mkdir(mode=0o700)
        locks_dir.mkdir(mode=0o700)

        main_path = directory / "ChecksMain.swift"
        shims_path = directory / "Shims.swift"
        binary = directory / "workspace-landing-checks"
        module_cache = directory / "ModuleCache"

        main_path.write_text(CHECKS_MAIN_SWIFT, encoding="utf-8")
        shims_path.write_text(SHIMS_SWIFT, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(PATH_IDENTITY_SOURCE),
            str(SHARED_LEASE_SOURCE),
            str(WATCH_SOURCE),
            str(GIT_SOURCE),
            str(LANDING_SOURCE),
            str(shims_path),
            str(main_path),
            "-o", str(binary),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=150,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to invoke swiftc: {exc}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        git = shutil.which("git") or "/usr/bin/git"
        base_env = os.environ.copy()
        for key in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            base_env.pop(key, None)
        base_env["HOME"] = str(home_dir)
        base_env["TMPDIR"] = str(tmp_dir)
        base_env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        base_env["GIT_CONFIG_NOSYSTEM"] = "1"
        base_env["GIT_ATTR_NOSYSTEM"] = "1"
        base_env["GIT_TERMINAL_PROMPT"] = "0"
        base_env["TIVANO_CHECK_GIT"] = git
        base_env["TIVANO_CHECK_LOCKS_DIR"] = str(locks_dir)

        try:
            run = subprocess.run(
                [str(binary)],
                cwd=directory,
                env=base_env,
                capture_output=True,
                text=True,
                timeout=55,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute compiled workspace-landing-checks: {exc}")
            return
        if run.stdout:
            print(run.stdout, end="")
        if run.stderr:
            print(run.stderr, end="", file=sys.stderr)
        if run.returncode != 0:
            failures.append(f"compiled workspace-landing-checks exited with status {run.returncode}")
            return

        # Verify undo detects Git < 2.40 via a lightweight wrapper that only overrides --version.
        fake_git = directory / "fake-old-git"
        fake_git.write_text(
            f'#!/bin/sh\n'
            f'for arg in "$@"; do\n'
            f'  if [ "$arg" = "--version" ]; then\n'
            f'    echo "git version 2.39.5 (Apple Git-154)"\n'
            f'    exit 0\n'
            f'  fi\n'
            f'done\n'
            f'exec "{git}" "$@"\n',
            encoding="utf-8",
        )
        fake_git.chmod(stat.S_IRWXU)
        old_git_env = dict(base_env)
        old_git_env["TIVANO_CHECK_GIT"] = str(fake_git)
        try:
            old_run = subprocess.run(
                [str(binary), "--scenario", "older-git"],
                cwd=directory,
                env=old_git_env,
                capture_output=True,
                text=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            failures.append(f"failed to execute older-git scenario: {exc}")
            return
        if old_run.stdout:
            print(old_run.stdout, end="")
        if old_run.stderr:
            print(old_run.stderr, end="", file=sys.stderr)
        if old_run.returncode != 0:
            failures.append(f"older-git scenario exited with status {old_run.returncode}")


def main() -> int:
    failures: list[str] = []
    missing = [path for path in REQUIRED_FILES if not path.is_file()]
    if missing:
        for path in missing:
            print(f"FAIL: missing required source file: {path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    check_static_rules(failures)
    if not failures:
        run_swift_checks(failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
