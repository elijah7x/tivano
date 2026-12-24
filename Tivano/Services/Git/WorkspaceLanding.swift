import Darwin
import Foundation

/// Git worktree lifecycle, single-commit landing, and revert for Workspace tasks.
struct WorkspaceLanding: Sendable {
    struct Copy: Hashable, Sendable {
        var path: String
        var branch: String
        var baseCommit: String
    }

    enum Outcome: Hashable, Sendable {
        case done(commit: String, files: [String])
        case nothing
        case conflict(files: [String])
        case blocked(reason: Blocked)
        case failed(String)
    }

    enum Blocked: Hashable, Sendable {
        case dirtyFiles([String])
        case operationInProgress
        case repositoryBusy
        case targetMoved
        case targetMissing
    }

    let repository: String
    let targetBranch: String

    private static let noHooksArgs = ["-c", "core.hooksPath=/dev/null"]
    private static let noHooksNoSignArgs = [
        "-c", "core.hooksPath=/dev/null",
        "-c", "commit.gpgsign=false",
        "-c", "user.useConfigOnly=true",
    ]
    private static let leaseWaitLimit: Duration = .seconds(2)

    /// Current local branch name, or nil when not a Git checkout, unborn, or detached HEAD.
    static func targetBranch(of repository: String) async -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: repository, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let git = Git(repository)
        guard await git.isRepository(), await git.hasCommits() else { return nil }
        return await currentLocalBranch(in: git)
    }

    /// Creates a new worktree and branch from the current tip of `targetBranch`.
    func makeCopy(taskKey: String, title: String, workspaceSlug: String, in root: URL) async throws -> Copy {
        let repoGit = Git(repository)
        guard await repoGit.isRepository() else {
            throw ShellError("Not a Git repository: \(repository)")
        }
        let targetRef = "refs/heads/\(targetBranch)"
        guard let baseCommit = try await resolveCommit(of: targetRef, in: repoGit) else {
            throw ShellError("Target branch '\(targetBranch)' does not exist.")
        }

        let safeWorkspace = Self.sanitizeRefSegment(workspaceSlug, fallback: "workspace")
        let safeTaskKey = Self.sanitizeRefSegment(taskKey, fallback: "task")
        let titleSlug = Self.asciiTitleSlug(title)
        let baseLeaf = titleSlug.isEmpty ? safeTaskKey : "\(safeTaskKey)-\(titleSlug)"
        let baseBranch = "tivano/\(safeWorkspace)/\(baseLeaf)"
        let baseFolder = "\(safeWorkspace)-\(baseLeaf)"

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let protectedFolders = try await userOwnFolders(in: repoGit)

        for attempt in 1...1000 {
            let suffix = attempt == 1 ? "" : "-\(attempt)"
            let branch = baseBranch + suffix
            let candidateURL = root.appendingPathComponent(baseFolder + suffix, isDirectory: true)
            let resolvedCandidate = PathIdentity.resolved(candidateURL.path)

            if protectedFolders.contains(resolvedCandidate) { continue }
            if Self.entryExists(atPath: candidateURL.path) { continue }
            if await Self.branchExists(branch, in: repoGit) { continue }

            let worktrees = try await worktreeList(in: repoGit)
            if worktrees.contains(where: { PathIdentity.resolved($0.path) == resolvedCandidate }) {
                continue
            }

            let result = try await repoGit.run(
                Self.noHooksArgs + ["worktree", "add", "-b", branch, "--", candidateURL.path, baseCommit]
            )
            if result.succeeded {
                return Copy(
                    path: PathIdentity.resolved(candidateURL.path),
                    branch: branch,
                    baseCommit: baseCommit
                )
            }
            if Self.isWorktreeCollision(result.failureMessage) {
                continue
            }
            try Git.check(result)
        }
        throw ShellError("Could not allocate a unique worktree and branch for \(baseBranch).")
    }

    /// Reopens a task copy: returns it if still a valid worktree on its branch, else recreates it.
    func reopenCopy(_ copy: Copy) async throws -> Copy {
        let repoGit = Git(repository)
        guard await repoGit.isRepository() else {
            throw ShellError("Not a Git repository: \(repository)")
        }
        let branchRef = "refs/heads/\(copy.branch)"
        guard try await resolveCommit(of: branchRef, in: repoGit) != nil else {
            throw ShellError("Branch '\(copy.branch)' no longer exists.")
        }

        let protectedFolders = try await userOwnFolders(in: repoGit)
        let lexicalCopy = PathIdentity.lexical(copy.path)
        let resolvedCopy = PathIdentity.resolved(copy.path)

        if protectedFolders.contains(lexicalCopy) {
            throw ShellError("Refusing to use the main repository folder as a task copy.")
        }

        let commonDir = try await resolvedCommonDir(in: repoGit)
        let worktrees = try await worktreeList(in: repoGit)
        if !protectedFolders.contains(resolvedCopy),
           await isValidCopyWorktree(
               copy,
               resolvedPath: resolvedCopy,
               commonDir: commonDir,
               worktrees: worktrees,
               protectedFolders: protectedFolders
           ) {
            return Copy(path: resolvedCopy, branch: copy.branch, baseCommit: copy.baseCommit)
        }

        // Prune stale metadata for deleted worktrees before recreating.
        await repoGit.pruneWorktrees()
        let refreshedWorktrees = try await worktreeList(in: repoGit)
        if let active = refreshedWorktrees.first(where: { $0.branch == branchRef }) {
            let activeResolved = PathIdentity.resolved(active.path)
            if protectedFolders.contains(activeResolved) {
                throw ShellError("Branch '\(copy.branch)' is currently checked out in the repository folder.")
            }
            throw ShellError("Branch '\(copy.branch)' is already checked out at another worktree.")
        }

        let requestedURL = URL(fileURLWithPath: copy.path)
        let parentURL = requestedURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)

        let baseName = requestedURL.lastPathComponent
        for attempt in 1...1000 {
            let candidateURL = attempt == 1
                ? requestedURL
                : parentURL.appendingPathComponent("\(baseName)-\(attempt)", isDirectory: true)
            let resolvedCandidate = PathIdentity.resolved(candidateURL.path)

            if protectedFolders.contains(PathIdentity.lexical(candidateURL.path))
                || protectedFolders.contains(resolvedCandidate) {
                continue
            }
            if Self.entryExists(atPath: candidateURL.path) { continue }
            if refreshedWorktrees.contains(where: { PathIdentity.resolved($0.path) == resolvedCandidate }) {
                continue
            }

            let result = try await repoGit.run(
                Self.noHooksArgs + ["worktree", "add", "--", candidateURL.path, copy.branch]
            )
            if result.succeeded {
                let finalPath = PathIdentity.resolved(candidateURL.path)
                guard !protectedFolders.contains(finalPath) else {
                    throw ShellError("Refusing to return the main repository folder.")
                }
                return Copy(path: finalPath, branch: copy.branch, baseCommit: copy.baseCommit)
            }
            if Self.isWorktreeCollision(result.failureMessage) {
                continue
            }
            try Git.check(result)
        }
        throw ShellError("Could not recreate a worktree for branch '\(copy.branch)'.")
    }

    /// Commits all non-ignored changes in `copy` using the user's Git identity, no hooks or signing.
    func save(_ copy: Copy, message: String) async throws -> String? {
        let copyGit = try await validatedCopyGit(copy)

        if await copyGit.hasOperationInProgress() {
            throw ShellError("Cannot save while a Git operation is in progress in the task copy.")
        }
        let unmerged = try await unmergedPaths(in: copyGit)
        if !unmerged.isEmpty {
            throw ShellError("Cannot save while the task copy has unresolved conflicts: \(unmerged.joined(separator: ", "))")
        }

        let dirty = try await unsavedPaths(in: copyGit)
        if dirty.isEmpty { return nil }

        if let identityError = await missingUserIdentityMessage(in: copyGit) {
            throw ShellError(identityError)
        }

        let byproducts = try await byproductFiles(in: copyGit)
        try Git.check(await copyGit.run(Self.noHooksArgs + ["add", "-A", "--", "."]))
        if !byproducts.isEmpty {
            try Git.check(await copyGit.run(
                ["--literal-pathspecs", "rm", "--cached", "-q", "--pathspec-from-file=-", "--pathspec-file-nul"],
                input: Data(byproducts.joined(separator: "\0").utf8)
            ))
        }

        let diffCached = try await copyGit.run(["diff", "--cached", "--quiet"])
        if diffCached.status == 0 { return nil }
        if diffCached.status != 1 { try Git.check(diffCached) }

        let commit = try await copyGit.run(
            Self.noHooksNoSignArgs + ["commit", "--no-verify", "--no-gpg-sign", "-F", "-"],
            input: Data(message.utf8)
        )
        try Git.check(commit)
        return try await copyGit.commitHash(of: "HEAD")
    }

    /// What tools leave behind by themselves. A project without an ignore file would get it committed.
    private static let byproducts: Set<String> = ["__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", "node_modules", "DerivedData", ".DS_Store"]

    /// Untracked, non-ignored files inside byproducts. They stay on disk and are never committed.
    private func byproductFiles(in copyGit: Git) async throws -> Set<String> {
        let listed = try await copyGit.output(["ls-files", "--others", "--exclude-standard", "-z"])
        var found: [String: [String]] = [:]
        for path in listed.split(separator: "\0").map(String.init) {
            let parts = path.split(separator: "/")
            guard let index = parts.firstIndex(where: { Self.byproducts.contains(String($0)) }) else { continue }
            found[parts[...index].joined(separator: "/"), default: []].append(path)
        }
        var files: Set<String> = []
        for (folder, paths) in found {
            // A tracked file inside means the project keeps this folder on purpose.
            guard try await copyGit.output(["--literal-pathspecs", "ls-files", "-z", "--", folder]).isEmpty else { continue }
            files.formUnion(paths)
        }
        return files
    }

    private func unsavedPaths(in copyGit: Git) async throws -> [String] {
        let dirty = try await copyGit.dirtyPaths()
        guard !dirty.isEmpty else { return [] }
        let byproducts = try await byproductFiles(in: copyGit)
        return dirty.filter { !byproducts.contains($0) }
    }

    /// Files in `copy` that a save would commit.
    func unsavedFiles(_ copy: Copy) async throws -> [String] {
        try await unsavedPaths(in: validatedCopyGit(copy))
    }

    /// Whether `copy` has committed or uncommitted changes relative to `targetBranch`'s merge base.
    func hasChanges(_ copy: Copy) async throws -> Bool {
        let copyGit = try await validatedCopyGit(copy)
        if !(try await unmergedPaths(in: copyGit)).isEmpty { return true }
        return !(try await changedFiles(copy)).isEmpty
    }

    /// Paths changed in `copy` (committed or not) relative to `targetBranch`'s merge base.
    func changedFiles(_ copy: Copy) async throws -> [String] {
        let copyGit = try await validatedCopyGit(copy)
        let base = try await copyMergeBase(in: copyGit)
        let unmerged = try await unmergedPaths(in: copyGit)
        if unmerged.isEmpty {
            let workingTree = try await copyGit.captureTree()
            let byproducts = try await byproductFiles(in: copyGit)
            return try await copyGit.changedPaths(from: base, to: workingTree).filter { !byproducts.contains($0) }
        }
        // Index has unresolved entries so captureTree cannot write a tree; union committed and dirty paths.
        let committed = try await copyGit.changedPaths(from: base, to: "HEAD")
        let dirty = try await unsavedPaths(in: copyGit)
        return Self.deduplicated(committed + dirty + unmerged)
    }

    /// Merges `targetBranch` into `copy`; leaves conflicts in progress inside `copy` for resolution.
    func bringUpToDate(_ copy: Copy) async throws -> Outcome {
        let copyGit = try await validatedCopyGit(copy)
        let targetRef = "refs/heads/\(targetBranch)"
        guard let targetTip = try await resolveCommit(of: targetRef, in: copyGit) else {
            return .blocked(reason: .targetMissing)
        }
        if await copyGit.hasOperationInProgress() {
            return .blocked(reason: .operationInProgress)
        }
        let unmerged = try await unmergedPaths(in: copyGit)
        if !unmerged.isEmpty {
            return .conflict(files: unmerged)
        }
        if await copyGit.isAncestor(targetTip, of: "HEAD") {
            return .nothing
        }
        let dirty = try await unsavedPaths(in: copyGit)
        if !dirty.isEmpty {
            return .blocked(reason: .dirtyFiles(dirty))
        }

        let isFastForward = await copyGit.isAncestor("HEAD", of: targetTip)
        if !isFastForward, let identityError = await missingUserIdentityMessage(in: copyGit) {
            return .failed(identityError)
        }

        let headBefore = try await copyGit.commitHash(of: "HEAD")
        let result = try await copyGit.run(
            Self.noHooksNoSignArgs + [
                "-c", "merge.autoStash=false",
                "merge", "--no-edit", "--no-verify", "--no-gpg-sign", "--no-autostash",
                "-m", "Merge \(targetBranch) into \(copy.branch)",
                targetTip,
            ],
            environment: ["GIT_EDITOR": ":"]
        )
        if result.succeeded {
            let newHead = try await copyGit.commitHash(of: "HEAD")
            let files = try await copyGit.changedPaths(from: headBefore, to: newHead)
            return .done(commit: newHead, files: files)
        }

        let conflicts = try await unmergedPaths(in: copyGit)
        if !conflicts.isEmpty {
            return .conflict(files: conflicts)
        }
        return .failed(result.failureMessage)
    }

    /// Lands `expectedHead` of `copy` onto `targetBranch` as a single commit.
    func land(_ copy: Copy, expectedHead: String, message: String) async -> Outcome {
        let repoGit = Git(repository)
        do {
            guard let lease = try await acquireWriteLease(in: repoGit, timeout: Self.leaseWaitLimit) else {
                return .blocked(reason: .repositoryBusy)
            }
            defer { withExtendedLifetime(lease) {} }

            let targetRef = "refs/heads/\(targetBranch)"
            guard let targetTip = try await resolveCommit(of: targetRef, in: repoGit) else {
                return .blocked(reason: .targetMissing)
            }

            let protectedFolders = try await userOwnFolders(in: repoGit)
            let resolvedCopy = PathIdentity.resolved(copy.path)
            if protectedFolders.contains(PathIdentity.lexical(copy.path))
                || protectedFolders.contains(resolvedCopy) {
                return .failed("Refusing to land from the main repository folder.")
            }
            let commonDir = try await resolvedCommonDir(in: repoGit)
            let copyGit = Git(copy.path)
            guard Self.entryExists(atPath: copy.path),
                  await belongsToRepository(copyGit, expectedPath: resolvedCopy, commonDir: commonDir) else {
                return .failed("Task copy is not a valid worktree of this repository.")
            }

            // Copy must be on its branch, without uncommitted work, at expectedHead, containing targetTip.
            guard await Self.currentLocalBranch(in: copyGit) == copy.branch else {
                return .blocked(reason: .targetMoved)
            }
            if await copyGit.hasOperationInProgress() {
                return .blocked(reason: .targetMoved)
            }
            let copyDirty = try await unsavedPaths(in: copyGit)
            guard copyDirty.isEmpty else {
                return .blocked(reason: .targetMoved)
            }
            guard let resolvedExpected = try await resolveCommit(of: expectedHead, in: copyGit),
                  let copyHead = try await resolveCommit(of: "HEAD", in: copyGit),
                  copyHead == resolvedExpected else {
                return .blocked(reason: .targetMoved)
            }
            guard await copyGit.isAncestor(targetTip, of: resolvedExpected) else {
                return .blocked(reason: .targetMoved)
            }

            let expectedTree = try await copyGit.treeHash(of: resolvedExpected)
            let outcome = try await advanceTargetBranch(
                from: targetTip,
                toTree: expectedTree,
                message: message,
                repoGit: repoGit
            )

            if case .done(let landedCommit, _) = outcome {
                // Keep the copy on the landed commit so later work continues linearly.
                _ = try? await copyGit.run(Self.noHooksArgs + ["reset", "--keep", landedCommit])
            }
            return outcome
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Reverts `landedCommit` on `targetBranch` via `git merge-tree --write-tree` (Git 2.40+).
    func undo(landedCommit: String, message: String) async -> Outcome {
        let repoGit = Git(repository)
        do {
            let versionResult = try await repoGit.run(["--version"])
            guard versionResult.succeeded else {
                return .failed("Could not determine Git version: \(versionResult.failureMessage)")
            }
            guard let version = Self.parseGitVersion(versionResult.output),
                  version.major > 2 || (version.major == 2 && version.minor >= 40) else {
                return .failed("Undo requires Git 2.40 or newer (found \(versionResult.trimmedOutput)).")
            }

            guard let lease = try await acquireWriteLease(in: repoGit, timeout: Self.leaseWaitLimit) else {
                return .blocked(reason: .repositoryBusy)
            }
            defer { withExtendedLifetime(lease) {} }

            let targetRef = "refs/heads/\(targetBranch)"
            guard let targetTip = try await resolveCommit(of: targetRef, in: repoGit) else {
                return .blocked(reason: .targetMissing)
            }
            guard let landed = try await resolveCommit(of: landedCommit, in: repoGit) else {
                return .nothing
            }
            guard await repoGit.isAncestor(landed, of: targetTip) else {
                return .nothing
            }
            guard let parent = try await resolveCommit(of: "\(landed)^", in: repoGit) else {
                return .failed("Cannot undo a root commit that has no parent.")
            }

            let mergeTree = try await repoGit.run([
                "merge-tree", "--write-tree", "--name-only", "-z",
                "--merge-base=\(landed)", targetTip, parent,
            ])

            if mergeTree.status == 1 {
                let conflicts = Self.parseMergeTreeConflictFiles(mergeTree.output)
                if !conflicts.isEmpty {
                    return .conflict(files: conflicts)
                }
                return .failed(mergeTree.failureMessage)
            }
            guard mergeTree.succeeded else {
                return .failed(mergeTree.failureMessage)
            }

            guard let inverseTree = mergeTree.output.split(separator: "\0", omittingEmptySubsequences: false).first.map(String.init),
                  !inverseTree.isEmpty else {
                return .failed("Git merge-tree did not return a tree object.")
            }

            return try await advanceTargetBranch(
                from: targetTip,
                toTree: inverseTree,
                message: message,
                repoGit: repoGit
            )
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Removes the worktree folder and deletes the branch only if it has no commits outside `targetBranch`.
    func discard(_ copy: Copy) async throws {
        let repoGit = Git(repository)
        guard await repoGit.isRepository() else {
            throw ShellError("Not a Git repository: \(repository)")
        }

        let protectedFolders = try await userOwnFolders(in: repoGit)
        let lexicalCopy = PathIdentity.lexical(copy.path)
        let resolvedCopy = PathIdentity.resolved(copy.path)
        if protectedFolders.contains(lexicalCopy) || protectedFolders.contains(resolvedCopy) {
            throw ShellError("Refusing to discard the main repository folder.")
        }

        let commonDir = try await resolvedCommonDir(in: repoGit)
        if Self.entryExists(atPath: copy.path) {
            let copyGit = Git(copy.path)
            if await belongsToRepository(copyGit, expectedPath: resolvedCopy, commonDir: commonDir) {
                try Git.check(await repoGit.run(Self.noHooksArgs + ["worktree", "remove", "--", copy.path]))
            } else {
                throw ShellError("Refusing to remove a folder that is not a worktree of this repository.")
            }
        } else {
            await repoGit.pruneWorktrees()
        }

        let branchRef = "refs/heads/\(copy.branch)"
        guard let branchTip = try await resolveCommit(of: branchRef, in: repoGit) else { return }
        let targetRef = "refs/heads/\(targetBranch)"
        guard try await resolveCommit(of: targetRef, in: repoGit) != nil else { return }

        guard await repoGit.isAncestor(branchTip, of: targetRef) else { return }

        let remainingWorktrees = try await worktreeList(in: repoGit)
        if remainingWorktrees.contains(where: { $0.branch == branchRef && !$0.isPrunable }) {
            return
        }

        try Git.check(
            await repoGit.run(Self.noHooksArgs + ["update-ref", "-d", branchRef, branchTip], lane: .checkpoint)
        )
    }

    // MARK: - Advancing the target branch (caller holds write lease)

    private func advanceTargetBranch(
        from targetTip: String,
        toTree newTree: String,
        message: String,
        repoGit: Git
    ) async throws -> Outcome {
        let targetRef = "refs/heads/\(targetBranch)"
        let targetTree = try await repoGit.treeHash(of: targetTip)
        if newTree == targetTree {
            return .nothing
        }

        let worktrees = try await worktreeList(in: repoGit)
        let liveCheckedOut = worktrees.filter { entry in
            entry.branch == targetRef && !entry.isPrunable && Self.entryExists(atPath: entry.path)
        }
        if liveCheckedOut.count > 1 {
            return .failed("Target branch '\(targetBranch)' is checked out in multiple worktrees.")
        }
        let targetWorktree = liveCheckedOut.first

        // Rebase and bisect detach HEAD while still owning `targetBranch`; never move the ref under them.
        if targetWorktree == nil {
            for entry in worktrees where entry.isDetached && !entry.isPrunable && Self.entryExists(atPath: entry.path) {
                if await isWorktreeOperatingOnBranch(entry.path, targetBranch: targetBranch) {
                    return .blocked(reason: .operationInProgress)
                }
            }
        }

        var touchedPaths: [String] = []
        var targetIgnoreCase = false
        if let targetWorktree {
            let targetGit = Git(targetWorktree.path)
            if await targetGit.hasOperationInProgress() {
                return .blocked(reason: .operationInProgress)
            }
            touchedPaths = try await changedPathsNoRenames(from: targetTip, to: newTree, in: repoGit)
            let dirtyInTarget = try await targetGit.dirtyPaths()
            targetIgnoreCase = await isCaseInsensitive(in: targetGit)
            let overlap = Self.overlappingPaths(
                dirty: dirtyInTarget,
                touched: touchedPaths,
                caseInsensitive: targetIgnoreCase
            )
            if !overlap.isEmpty {
                return .blocked(reason: .dirtyFiles(overlap))
            }
        }

        if let identityError = await missingUserIdentityMessage(in: repoGit) {
            return .failed(identityError)
        }

        let commitResult = try await repoGit.run(
            Self.noHooksNoSignArgs + ["commit-tree", newTree, "-p", targetTip, "-F", "-"],
            input: Data(message.utf8),
            lane: .checkpoint
        )
        guard commitResult.succeeded else {
            return .failed(commitResult.failureMessage)
        }
        let landedCommit = commitResult.trimmedOutput

        if let targetWorktree {
            let targetGit = Git(targetWorktree.path)
            guard await Self.currentLocalBranch(in: targetGit) == targetBranch,
                  let currentHead = try await resolveCommit(of: "HEAD", in: targetGit),
                  currentHead == targetTip else {
                return .blocked(reason: .targetMoved)
            }

            let mergeResult = try await targetGit.run(
                Self.noHooksNoSignArgs + [
                    "-c", "merge.autoStash=false",
                    "merge", "--ff-only", "--no-autostash", "--no-verify",
                    landedCommit,
                ],
                environment: ["GIT_EDITOR": ":"]
            )
            if !mergeResult.succeeded {
                if await targetGit.hasOperationInProgress() {
                    return .blocked(reason: .operationInProgress)
                }
                let combined = mergeResult.errorOutput + "\n" + mergeResult.output
                if Self.isDirtyMergeRefusal(combined) {
                    let freshDirty = (try? await targetGit.dirtyPaths()) ?? []
                    let overlap = Self.overlappingPaths(
                        dirty: freshDirty,
                        touched: touchedPaths,
                        caseInsensitive: targetIgnoreCase
                    )
                    let reported = !overlap.isEmpty
                        ? overlap
                        : Self.parseDirtyMergePaths(from: combined)
                    return .blocked(reason: .dirtyFiles(!reported.isEmpty ? reported : freshDirty))
                }
                if combined.lowercased().contains("not possible to fast-forward") {
                    return .blocked(reason: .targetMoved)
                }
                return .failed(mergeResult.failureMessage)
            }
        } else {
            let updateResult = try await repoGit.run(
                Self.noHooksArgs + ["update-ref", targetRef, landedCommit, targetTip],
                lane: .checkpoint
            )
            if !updateResult.succeeded {
                guard let currentTip = try await resolveCommit(of: targetRef, in: repoGit) else {
                    return .blocked(reason: .targetMissing)
                }
                if currentTip != targetTip || Self.isRefRaceError(updateResult.failureMessage) {
                    return .blocked(reason: .targetMoved)
                }
                return .failed(updateResult.failureMessage)
            }
        }

        let files = try await repoGit.changedPaths(from: targetTip, to: landedCommit)
        return .done(commit: landedCommit, files: files)
    }

    // MARK: - Helpers

    private struct WorktreeEntry: Sendable {
        var path: String
        var head: String?
        var branch: String?
        var isBare = false
        var isDetached = false
        var isPrunable = false
    }

    private func acquireWriteLease(in git: Git, timeout: Duration) async throws -> SharedLibraryLease? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var backoffMs = 15
        while true {
            try Task.checkCancellation()
            do {
                return try await git.repositoryWriteLease(wait: false)
            } catch let error as POSIXError where error.code == .EWOULDBLOCK {
                if ContinuousClock.now >= deadline { return nil }
                let remaining = deadline - ContinuousClock.now
                let step = min(remaining, .milliseconds(backoffMs))
                if step <= .zero { return nil }
                try await Task.sleep(for: step)
                backoffMs = min(backoffMs * 2, 50)
            }
        }
    }

    private func validatedCopyGit(_ copy: Copy) async throws -> Git {
        let repoGit = Git(repository)
        guard await repoGit.isRepository() else {
            throw ShellError("Not a Git repository: \(repository)")
        }
        let protectedFolders = try await userOwnFolders(in: repoGit)
        let resolvedCopy = PathIdentity.resolved(copy.path)
        if protectedFolders.contains(PathIdentity.lexical(copy.path))
            || protectedFolders.contains(resolvedCopy) {
            throw ShellError("Refusing to operate on the main repository folder as a task copy.")
        }
        let commonDir = try await resolvedCommonDir(in: repoGit)
        let copyGit = Git(copy.path)
        guard Self.entryExists(atPath: copy.path),
              await belongsToRepository(copyGit, expectedPath: resolvedCopy, commonDir: commonDir) else {
            throw ShellError("Task copy is not a valid worktree of this repository.")
        }
        guard await Self.currentLocalBranch(in: copyGit) == copy.branch else {
            throw ShellError("Task copy is no longer on branch '\(copy.branch)'.")
        }
        return copyGit
    }

    private func copyMergeBase(in copyGit: Git) async throws -> String {
        let targetRef = "refs/heads/\(targetBranch)"
        guard try await resolveCommit(of: targetRef, in: copyGit) != nil else {
            throw ShellError("Target branch '\(targetBranch)' does not exist.")
        }
        guard let base = await copyGit.mergeBase(targetRef, "HEAD") else {
            throw ShellError("No common ancestor between '\(targetBranch)' and HEAD.")
        }
        return base
    }

    private func isValidCopyWorktree(
        _ copy: Copy,
        resolvedPath: String,
        commonDir: String,
        worktrees: [WorktreeEntry],
        protectedFolders: Set<String>
    ) async -> Bool {
        guard !protectedFolders.contains(resolvedPath) else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: copy.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        let branchRef = "refs/heads/\(copy.branch)"
        guard worktrees.contains(where: { entry in
            PathIdentity.resolved(entry.path) == resolvedPath
                && entry.branch == branchRef
                && !entry.isPrunable
                && !entry.isBare
        }) else { return false }

        let copyGit = Git(copy.path)
        guard await belongsToRepository(copyGit, expectedPath: resolvedPath, commonDir: commonDir) else {
            return false
        }
        return await Self.currentLocalBranch(in: copyGit) == copy.branch
    }

    private func belongsToRepository(_ copyGit: Git, expectedPath: String, commonDir: String) async -> Bool {
        // Linked worktrees always have a `.git` file, never a `.git` directory.
        let dotGitPath = copyGit.directory.appendingPathComponent(".git").path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGitPath, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        guard let copyCommon = try? await resolvedCommonDir(in: copyGit),
              copyCommon == commonDir else { return false }
        guard let topLevel = try? await copyGit.output(["rev-parse", "--path-format=absolute", "--show-toplevel"]).trimmed,
              !topLevel.isEmpty else { return false }
        return PathIdentity.resolved(topLevel) == expectedPath
    }

    private func userOwnFolders(in repoGit: Git) async throws -> Set<String> {
        var folders: Set<String> = [PathIdentity.resolved(repository)]
        if let root = try? await repoGit.repositoryRoot() {
            folders.insert(PathIdentity.resolved(root.path))
        }
        if let mainWorktree = try await worktreeList(in: repoGit).first {
            folders.insert(PathIdentity.resolved(mainWorktree.path))
        }
        return folders
    }

    private func resolvedCommonDir(in git: Git) async throws -> String {
        let common = try await git.output(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed
        guard !common.isEmpty else { throw ShellError("Git did not return its common directory.") }
        return PathIdentity.resolved(common)
    }

    private func worktreeList(in git: Git) async throws -> [WorktreeEntry] {
        let text = try await git.output(["worktree", "list", "--porcelain", "-z"])
        return Self.parseWorktreeList(text)
    }

    private func resolveCommit(of ref: String, in git: Git) async throws -> String? {
        guard !ref.isEmpty else { return nil }
        let result = try await git.run(["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"])
        guard result.succeeded else { return nil }
        return result.trimmedOutput.nilIfEmpty
    }

    private func unmergedPaths(in git: Git) async throws -> [String] {
        let text = try await git.output(["diff", "--name-only", "--diff-filter=U", "-z"])
        return Self.deduplicated(text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))
    }

    private func changedPathsNoRenames(from: String, to: String, in git: Git) async throws -> [String] {
        let text = try await git.output(["diff", "--name-only", "--no-renames", "-z", from, to])
        return Self.deduplicated(text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))
    }

    private func isCaseInsensitive(in git: Git) async -> Bool {
        (try? await git.output(["config", "--bool", "--get", "core.ignorecase"]).trimmed) == "true"
    }

    private func isWorktreeOperatingOnBranch(_ worktreePath: String, targetBranch: String) async -> Bool {
        let git = Git(worktreePath)
        guard let gitDir = try? await git.output(["rev-parse", "--path-format=absolute", "--git-dir"]).trimmed,
              !gitDir.isEmpty else { return false }
        let targetRef = "refs/heads/\(targetBranch)"
        for relative in ["rebase-merge/head-name", "rebase-apply/head-name"] {
            if let text = try? String(contentsOfFile: gitDir + "/" + relative, encoding: .utf8),
               text.trimmed == targetRef {
                return true
            }
        }
        if let bisectStart = try? String(contentsOfFile: gitDir + "/BISECT_START", encoding: .utf8),
           bisectStart.trimmed == targetBranch {
            return true
        }
        return false
    }

    private func missingUserIdentityMessage(in git: Git) async -> String? {
        let env = LoginEnvironment.current
        let envAuthorName = env["GIT_AUTHOR_NAME"]?.trimmed.nilIfEmpty
        let envAuthorEmail = env["GIT_AUTHOR_EMAIL"]?.trimmed.nilIfEmpty
        let envCommitterName = env["GIT_COMMITTER_NAME"]?.trimmed.nilIfEmpty
        let envCommitterEmail = env["GIT_COMMITTER_EMAIL"]?.trimmed.nilIfEmpty

        let configName = (try? await git.output(["config", "--get", "user.name"]).trimmed)?.nilIfEmpty
        let configEmail = (try? await git.output(["config", "--get", "user.email"]).trimmed)?.nilIfEmpty

        let hasName = (envAuthorName != nil && envCommitterName != nil) || configName != nil
        let hasEmail = (envAuthorEmail != nil && envCommitterEmail != nil) || configEmail != nil

        if !hasName && !hasEmail {
            return "Git user.name and user.email are not configured. Set them in your Git config before committing."
        }
        if !hasName {
            return "Git user.name is not configured. Set user.name in your Git config before committing."
        }
        if !hasEmail {
            return "Git user.email is not configured. Set user.email in your Git config before committing."
        }
        return nil
    }

    private static func currentLocalBranch(in git: Git) async -> String? {
        guard let result = try? await git.run(["symbolic-ref", "--quiet", "HEAD"]),
              result.succeeded else { return nil }
        let ref = result.trimmedOutput
        guard ref.hasPrefix("refs/heads/") else { return nil }
        return String(ref.dropFirst("refs/heads/".count)).nilIfEmpty
    }

    private static func branchExists(_ name: String, in git: Git) async -> Bool {
        (try? await git.run(["show-ref", "--verify", "--quiet", "refs/heads/\(name)"]))?.succeeded == true
    }

    private static func entryExists(atPath path: String) -> Bool {
        var info = Darwin.stat()
        return Darwin.lstat(path, &info) == 0
    }

    private static func sanitizeRefSegment(_ raw: String, fallback: String) -> String {
        var result = ""
        var previousDash = false
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let isAlphaNum = (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
            if isAlphaNum || scalar == "_" {
                result.unicodeScalars.append(scalar)
                previousDash = false
            } else if !result.isEmpty && !previousDash {
                result.append("-")
                previousDash = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? fallback : trimmed
    }

    private static func asciiTitleSlug(_ title: String, limit: Int = 48) -> String {
        var result = ""
        var previousDash = false
        for scalar in title.unicodeScalars {
            let value = scalar.value
            if (value >= 0x30 && value <= 0x39) || (value >= 0x61 && value <= 0x7A) {
                result.unicodeScalars.append(scalar)
                previousDash = false
            } else if value >= 0x41 && value <= 0x5A {
                result.unicodeScalars.append(UnicodeScalar(value + 32)!)
                previousDash = false
            } else if !result.isEmpty && !previousDash {
                result.append("-")
                previousDash = true
            }
        }
        var trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if trimmed.count > limit {
            trimmed = String(trimmed.prefix(limit)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        return trimmed
    }

    private static func parseWorktreeList(_ output: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        var current: WorktreeEntry?
        for record in output.split(separator: "\0", omittingEmptySubsequences: false) {
            if record.isEmpty {
                if let entry = current {
                    entries.append(entry)
                    current = nil
                }
                continue
            }
            if record.hasPrefix("worktree ") {
                if let entry = current { entries.append(entry) }
                current = WorktreeEntry(path: String(record.dropFirst("worktree ".count)))
            } else if record.hasPrefix("HEAD ") {
                current?.head = String(record.dropFirst("HEAD ".count))
            } else if record.hasPrefix("branch ") {
                current?.branch = String(record.dropFirst("branch ".count))
            } else if record == "bare" {
                current?.isBare = true
            } else if record == "detached" {
                current?.isDetached = true
            } else if record == "prunable" || record.hasPrefix("prunable ") {
                current?.isPrunable = true
            }
        }
        if let entry = current {
            entries.append(entry)
        }
        return entries
    }

    private static func parseMergeTreeConflictFiles(_ output: String) -> [String] {
        let records = output.split(separator: "\0", omittingEmptySubsequences: false)
        guard records.count > 1 else { return [] }
        var files: [String] = []
        var seen: Set<String> = []
        for record in records.dropFirst() {
            if record.isEmpty { break }
            let path = String(record)
            if seen.insert(path).inserted {
                files.append(path)
            }
        }
        return files
    }

    private static func parseGitVersion(_ text: String) -> (major: Int, minor: Int)? {
        guard let match = text.firstMatch(of: #/(\d+)\.(\d+)/#),
              let major = Int(match.1),
              let minor = Int(match.2) else { return nil }
        return (major, minor)
    }

    private static func overlappingPaths(
        dirty: [String],
        touched: [String],
        caseInsensitive: Bool
    ) -> [String] {
        func normalize(_ path: String) -> String {
            var value = path
            while value.hasSuffix("/") { value.removeLast() }
            return caseInsensitive ? value.lowercased() : value
        }

        let normalizedTouched = touched.map(normalize)
        let touchedSet = Set(normalizedTouched)
        var touchedAncestors: Set<String> = []
        for path in normalizedTouched {
            var current = path
            while let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
                if !touchedAncestors.insert(current).inserted { break }
            }
        }

        var result: [String] = []
        var seen: Set<String> = []
        for dirtyPath in dirty {
            let norm = normalize(dirtyPath)
            var overlaps = touchedSet.contains(norm) || touchedAncestors.contains(norm)
            if !overlaps {
                var current = norm
                while let slash = current.lastIndex(of: "/") {
                    current = String(current[..<slash])
                    if touchedSet.contains(current) {
                        overlaps = true
                        break
                    }
                }
            }
            if overlaps, seen.insert(dirtyPath).inserted {
                result.append(dirtyPath)
            }
        }
        return result
    }

    private static func isWorktreeCollision(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("already exists")
            || lower.contains("already checked out")
            || lower.contains("already used by worktree")
            || lower.contains("already a missing")
            || lower.contains("cannot lock ref")
    }

    private static func isDirtyMergeRefusal(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("would be overwritten by merge")
            || lower.contains("would be removed by merge")
            || lower.contains("would lose untracked files")
            || lower.contains("your local changes to the following files")
            || lower.contains("the following untracked working tree files")
            || lower.contains("not uptodate")
    }

    private static func parseDirtyMergePaths(from message: String) -> [String] {
        var paths: [String] = []
        var collecting = false
        for rawLine in message.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let lower = line.lowercased()
            if lower.contains("would be overwritten by merge")
                || lower.contains("would be removed by merge")
                || lower.contains("would lose untracked files") {
                collecting = true
                continue
            }
            if collecting {
                if line.hasPrefix("\t") {
                    let path = String(line.dropFirst())
                    if !path.isEmpty { paths.append(path) }
                } else {
                    collecting = false
                }
            }
        }
        return deduplicated(paths)
    }

    private static func isRefRaceError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("but expected")
            || lower.contains("cannot lock ref")
            || lower.contains("is at ")
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}
