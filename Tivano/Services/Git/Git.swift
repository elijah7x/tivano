import Foundation
import Synchronization
import Darwin
import ObjectiveC

struct GitStatus: Equatable, Sendable {
    var branch: String?
    var upstream: String?
    var ahead = 0
    var behind = 0
    var changedFiles = 0
}

struct GitBranch: Identifiable, Hashable, Sendable {
    var name: String
    var isCurrent: Bool
    var upstream: String?

    var id: String { name }
}

enum GitError: LocalizedError, Sendable {
    case timedOut(command: String)
    case cursorOriginSetup

    var errorDescription: String? {
        switch self {
        case .cursorOriginSetup: AppText.localized("Cursor Origin needs the origin CLI. Install it and run `origin auth login`.")
        case .timedOut(let command): String(format: AppText.localized("Timed out running %@."), command)
        }
    }
}

enum GitLane: Hashable, Sendable {
    case read, checkpoint, worktree, long

    /// Concurrency capacity for local worktree operations: `min(6, max(3, activeProcessorCount / 2))`.
    static func worktreeCapacity(activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        min(6, max(3, activeProcessorCount / 2))
    }

    static func capacity(for lane: GitLane, activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        switch lane {
        case .read: 12
        case .checkpoint: 3
        case .worktree: worktreeCapacity(activeProcessorCount: activeProcessorCount)
        case .long: 2
        }
    }

    static func inferred(command: String, environment: [String: String] = [:]) -> Self {
        switch command {
        case "fetch", "push", "pull", "clone": .long
        case "worktree": .worktree
        case "write-tree", "commit-tree", "update-ref", "read-tree", "hash-object": .checkpoint
        case "add", "update-index", "rm": environment["GIT_INDEX_FILE"] != nil ? .checkpoint : .read
        default: .read
        }
    }
}

actor GitAdmission {
    static let shared = GitAdmission()
    private var available: [GitLane: Int]
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var queues: [GitLane: [Waiter]] = [:]

    init(activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) {
        available = [
            .read: GitLane.capacity(for: .read, activeProcessorCount: activeProcessorCount),
            .checkpoint: GitLane.capacity(for: .checkpoint, activeProcessorCount: activeProcessorCount),
            .worktree: GitLane.capacity(for: .worktree, activeProcessorCount: activeProcessorCount),
            .long: GitLane.capacity(for: .long, activeProcessorCount: activeProcessorCount),
        ]
    }

    func perform<T: Sendable>(lane: GitLane, operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(lane)
        defer { release(lane) }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire(_ lane: GitLane) async throws {
        try Task.checkCancellation()
        if available[lane, default: 0] > 0 {
            available[lane, default: 0] -= 1
            return
        }
        let id = UUID()
        let cancelled = Mutex(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelled.withLock({ $0 }) {
                    continuation.resume(throwing: CancellationError())
                } else {
                    queues[lane, default: []].append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { await self.cancel(id, lane: lane) }
        }
    }

    private func cancel(_ id: UUID, lane: GitLane) {
        guard let index = queues[lane]?.firstIndex(where: { $0.id == id }) else { return }
        queues[lane]?.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release(_ lane: GitLane) {
        if queues[lane]?.isEmpty == false {
            queues[lane]?.removeFirst().continuation.resume()
        } else {
            available[lane, default: 0] += 1
        }
    }
}

/// Per-repository reader-writer barrier for `git worktree` subcommands.
///
/// Independent worktree operations (`add`, `remove`, `list`, `lock`, `unlock`) share the
/// barrier and run concurrently up to the `.worktree` lane capacity. Exclusive repository-wide
/// subcommands (`prune`, `repair`, `move`) take exclusive access for that repository so `prune`
/// never races an in-flight `add` or `remove`, while other repositories proceed unblocked.
actor WorktreeBarrier {
    static let shared = WorktreeBarrier()

    private struct Waiter {
        let id: UUID
        let exclusive: Bool
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct RepoState {
        var activeShared = 0
        var activeExclusive = false
        var waiters: [Waiter] = []
    }

    private var repos: [String: RepoState] = [:]

    func perform<T: Sendable>(
        repository: String,
        exclusive: Bool,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(repository: repository, exclusive: exclusive)
        defer { release(repository: repository, exclusive: exclusive) }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire(repository: String, exclusive: Bool) async throws {
        try Task.checkCancellation()
        var state = repos[repository] ?? RepoState()
        if exclusive {
            if !state.activeExclusive && state.activeShared == 0 && state.waiters.isEmpty {
                state.activeExclusive = true
                repos[repository] = state
                return
            }
        } else {
            if !state.activeExclusive && state.waiters.isEmpty {
                state.activeShared += 1
                repos[repository] = state
                return
            }
        }
        let id = UUID()
        let cancelled = Mutex(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelled.withLock({ $0 }) {
                    continuation.resume(throwing: CancellationError())
                } else {
                    var current = repos[repository] ?? RepoState()
                    current.waiters.append(Waiter(id: id, exclusive: exclusive, continuation: continuation))
                    repos[repository] = current
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Task { await self.cancel(id, repository: repository) }
        }
    }

    private func cancel(_ id: UUID, repository: String) {
        guard var state = repos[repository],
              let index = state.waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = state.waiters.remove(at: index)
        repos[repository] = state
        waiter.continuation.resume(throwing: CancellationError())
        drain(repository: repository)
    }

    private func release(repository: String, exclusive: Bool) {
        guard var state = repos[repository] else { return }
        if exclusive {
            state.activeExclusive = false
        } else {
            state.activeShared = max(0, state.activeShared - 1)
        }
        repos[repository] = state
        drain(repository: repository)
    }

    private func drain(repository: String) {
        guard var state = repos[repository] else { return }
        var ready: [CheckedContinuation<Void, Error>] = []
        while let next = state.waiters.first {
            if next.exclusive {
                guard !state.activeExclusive && state.activeShared == 0 else { break }
                state.waiters.removeFirst()
                state.activeExclusive = true
                ready.append(next.continuation)
                break
            } else {
                guard !state.activeExclusive else { break }
                state.waiters.removeFirst()
                state.activeShared += 1
                ready.append(next.continuation)
            }
        }
        if !state.activeExclusive && state.activeShared == 0 && state.waiters.isEmpty {
            repos.removeValue(forKey: repository)
        } else {
            repos[repository] = state
        }
        for continuation in ready {
            continuation.resume()
        }
    }
}

/// In-process, per-repository FIFO reader-writer gate with writer preference.
///
/// Keyed by the lock file's resolved path so a repository and all of its linked worktrees
/// share one gate. Once an exclusive request is queued, newly arriving shared requests in
/// this process queue behind it until existing shared holders finish and the writer runs,
/// preventing reader streams from starving landings. Cross-process and cross-edition
/// exclusion remains enforced by OS `flock` (`LOCK_SH` / `LOCK_EX`) on the same lock file.
final class RepositoryLeaseGate: Sendable {
    static let shared = RepositoryLeaseGate()

    final class Token: Sendable {
        private let gate: RepositoryLeaseGate
        private let key: String
        private let exclusive: Bool
        private let released = Mutex(false)

        fileprivate init(gate: RepositoryLeaseGate, key: String, exclusive: Bool) {
            self.gate = gate
            self.key = key
            self.exclusive = exclusive
        }

        func release() {
            let shouldRelease = released.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            if shouldRelease {
                gate.release(key: key, exclusive: exclusive)
            }
        }

        deinit {
            release()
        }
    }

    private final class AssociationKeyBox: Sendable {}
    private static let associationKeyBox = AssociationKeyBox()
    private static var associationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(associationKeyBox).toOpaque())
    }

    /// Binds `token` to `lease` so releasing `lease` unlocks `flock` in `SharedLibraryLease.deinit`
    /// first and then synchronously releases this gate slot when associated objects tear down.
    static func attach(_ token: Token, to lease: Any) {
        objc_setAssociatedObject(lease, associationKey, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Resolves symlinks on the nearest existing ancestor so the key is identical before and
    /// after the lock file is created on disk (e.g., `/var/...` vs `/private/var/...`).
    static func key(for url: URL) -> String {
        var current = url.standardized
        var trailing: [String] = []
        while true {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved))
                for component in trailing.reversed() {
                    result.appendPathComponent(component)
                }
                return result.standardized.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return url.standardized.path }
            trailing.append(current.lastPathComponent)
            current = parent
        }
    }

    private struct Waiter {
        let id: UUID
        let exclusive: Bool
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct Entry {
        var activeShared = 0
        var activeExclusive = false
        var waiters: [Waiter] = []
    }

    private enum StopReason: Sendable {
        case cancelled
        case timedOut

        var error: Error {
            switch self {
            case .cancelled: CancellationError()
            case .timedOut: POSIXError(.EWOULDBLOCK)
            }
        }
    }

    private final class StopBox: Sendable {
        let reason = Mutex<StopReason?>(nil)
    }

    private let state = Mutex<[String: Entry]>([:])

    private static func canAcquireImmediately(entry: Entry, exclusive: Bool) -> Bool {
        if exclusive {
            return !entry.activeExclusive && entry.activeShared == 0 && entry.waiters.isEmpty
        }
        return !entry.activeExclusive && entry.waiters.isEmpty
    }

    private static func drain(_ entry: inout Entry) -> [CheckedContinuation<Void, Error>] {
        var ready: [CheckedContinuation<Void, Error>] = []
        while let next = entry.waiters.first {
            if next.exclusive {
                guard !entry.activeExclusive && entry.activeShared == 0 else { break }
                entry.waiters.removeFirst()
                entry.activeExclusive = true
                ready.append(next.continuation)
                break
            } else {
                guard !entry.activeExclusive else { break }
                entry.waiters.removeFirst()
                entry.activeShared += 1
                ready.append(next.continuation)
            }
        }
        return ready
    }

    func acquire(
        url: URL,
        exclusive: Bool,
        wait: Bool,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Token {
        try Task.checkCancellation()
        let key = Self.key(for: url)
        let acquiredImmediately = state.withLock { entries -> Bool in
            var entry = entries[key] ?? Entry()
            guard Self.canAcquireImmediately(entry: entry, exclusive: exclusive) else { return false }
            if exclusive {
                entry.activeExclusive = true
            } else {
                entry.activeShared += 1
            }
            entries[key] = entry
            return true
        }
        if acquiredImmediately {
            return Token(gate: self, key: key, exclusive: exclusive)
        }
        guard wait else { throw POSIXError(.EWOULDBLOCK) }
        if let deadline, ContinuousClock.now >= deadline {
            throw POSIXError(.EWOULDBLOCK)
        }

        let id = UUID()
        let stopBox = StopBox()
        var timeoutTask: Task<Void, Never>?
        if let deadline {
            let remaining = max(.zero, deadline - ContinuousClock.now)
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: remaining) }
                catch { return }
                stopBox.reason.withLock { if $0 == nil { $0 = .timedOut } }
                self?.abort(id: id, key: key, error: POSIXError(.EWOULDBLOCK))
            }
        }
        defer { timeoutTask?.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome {
                    case acquired
                    case aborted(StopReason)
                    case queued
                }
                let outcome: Outcome = state.withLock { entries in
                    if let reason = stopBox.reason.withLock({ $0 }) { return .aborted(reason) }
                    var entry = entries[key] ?? Entry()
                    if Self.canAcquireImmediately(entry: entry, exclusive: exclusive) {
                        if exclusive {
                            entry.activeExclusive = true
                        } else {
                            entry.activeShared += 1
                        }
                        entries[key] = entry
                        return .acquired
                    }
                    entry.waiters.append(Waiter(id: id, exclusive: exclusive, continuation: continuation))
                    entries[key] = entry
                    return .queued
                }
                switch outcome {
                case .acquired:
                    continuation.resume()
                case .aborted(let reason):
                    continuation.resume(throwing: reason.error)
                case .queued:
                    break
                }
            }
        } onCancel: {
            stopBox.reason.withLock { $0 = .cancelled }
            self.abort(id: id, key: key, error: CancellationError())
        }

        let token = Token(gate: self, key: key, exclusive: exclusive)
        do {
            try Task.checkCancellation()
        } catch {
            token.release()
            throw error
        }
        return token
    }

    private func abort(id: UUID, key: String, error: Error) {
        let (aborted, ready): (CheckedContinuation<Void, Error>?, [CheckedContinuation<Void, Error>]) = state.withLock { entries in
            guard var entry = entries[key],
                  let index = entry.waiters.firstIndex(where: { $0.id == id }) else {
                return (nil, [])
            }
            let waiter = entry.waiters.remove(at: index)
            let ready = Self.drain(&entry)
            if !entry.activeExclusive && entry.activeShared == 0 && entry.waiters.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
            return (waiter.continuation, ready)
        }
        aborted?.resume(throwing: error)
        for continuation in ready {
            continuation.resume()
        }
    }

    fileprivate func release(key: String, exclusive: Bool) {
        let ready: [CheckedContinuation<Void, Error>] = state.withLock { entries in
            guard var entry = entries[key] else { return [] }
            if exclusive {
                entry.activeExclusive = false
            } else {
                entry.activeShared = max(0, entry.activeShared - 1)
            }
            let ready = Self.drain(&entry)
            if !entry.activeExclusive && entry.activeShared == 0 && entry.waiters.isEmpty {
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
            return ready
        }
        for continuation in ready {
            continuation.resume()
        }
    }

    func hasWaitingExclusive(for url: URL) -> Bool {
        let key = Self.key(for: url)
        return state.withLock { entries in
            entries[key]?.waiters.contains(where: \.exclusive) ?? false
        }
    }

    func activeCounts(for url: URL) -> (shared: Int, exclusive: Bool, waiters: Int) {
        let key = Self.key(for: url)
        return state.withLock { entries in
            guard let entry = entries[key] else { return (0, false, 0) }
            return (entry.activeShared, entry.activeExclusive, entry.waiters.count)
        }
    }
}

/// OS-owned advisory repository lease supporting shared (`LOCK_SH`) and exclusive (`LOCK_EX`)
/// modes over the same lock file inode as `SharedLibraryLease`. Never unlink lock files:
/// that would create a second inode and break mutual exclusion across callers and editions.
final class RepositoryLease: Sendable {
    enum Mode: Sendable {
        case shared
        case exclusive

        fileprivate var flockOperation: Int32 {
            switch self {
            case .shared: LOCK_SH | LOCK_NB
            case .exclusive: LOCK_EX | LOCK_NB
            }
        }
    }

    let mode: Mode
    private let descriptor: Int32
    private let gateToken: RepositoryLeaseGate.Token?

    convenience init(at url: URL, mode: Mode) throws {
        try self.init(at: url, mode: mode, gateToken: nil)
    }

    fileprivate init(at url: URL, mode: Mode, gateToken: RepositoryLeaseGate.Token?) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let operation = mode.flockOperation
        while flock(fd, operation) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.mode = mode
        self.descriptor = fd
        self.gateToken = gateToken
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
        gateToken?.release()
    }
}

/// A thin wrapper around the git command line. Every call runs off the main actor.
struct Git: Sendable {
    let directory: URL

    init(_ path: String) {
        directory = URL(fileURLWithPath: path)
    }

    /// The same exclusive lease for landing and merging, including linked worktrees and editions.
    /// Callers hold it over their whole operation; helpers must not acquire it again.
    @concurrent
    func repositoryWriteLease(wait: Bool = false) async throws -> SharedLibraryLease {
        let common = try await output(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed
        guard !common.isEmpty else { throw ShellError(AppText.localized("Git did not return its common directory.")) }
        let url = SharedResourceLock.url(resource: URL(fileURLWithPath: common).resolvingSymlinksInPath().path)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30 * 60))
        let gateToken = try await RepositoryLeaseGate.shared.acquire(url: url, exclusive: true, wait: wait, deadline: deadline)
        var backoffMilliseconds = 10
        do {
            while true {
                try Task.checkCancellation()
                do {
                    let lease = try SharedLibraryLease(at: url)
                    RepositoryLeaseGate.attach(gateToken, to: lease)
                    return lease
                } catch let error as POSIXError where wait && error.code == .EWOULDBLOCK && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(backoffMilliseconds))
                    backoffMilliseconds = min(backoffMilliseconds * 2, 150)
                }
            }
        } catch {
            gateToken.release()
            throw error
        }
    }

    /// Shared repository lease (`LOCK_SH`) for operations that only read the shared checkout or
    /// create/remove independent worktrees. Multiple shared leases overlap freely while still
    /// excluding, and waiting on, exclusive write leases (`repositoryWriteLease`).
    @concurrent
    func repositorySharedLease(wait: Bool = false) async throws -> RepositoryLease {
        try await repositoryLease(mode: .shared, wait: wait)
    }

    /// Acquires a repository lease in `mode` (`.shared` via `LOCK_SH` or `.exclusive` via `LOCK_EX`)
    /// on the same lock file as `repositoryWriteLease`, gated in-process by FIFO writer-preferring
    /// `RepositoryLeaseGate` and backed by adaptive 10→150 ms backoff for cross-process contention.
    @concurrent
    func repositoryLease(mode: RepositoryLease.Mode, wait: Bool = false) async throws -> RepositoryLease {
        let common = try await output(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed
        guard !common.isEmpty else { throw ShellError(AppText.localized("Git did not return its common directory.")) }
        let url = SharedResourceLock.url(resource: URL(fileURLWithPath: common).resolvingSymlinksInPath().path)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30 * 60))
        let gateToken = try await RepositoryLeaseGate.shared.acquire(url: url, exclusive: mode == .exclusive, wait: wait, deadline: deadline)
        var backoffMilliseconds = 10
        do {
            while true {
                try Task.checkCancellation()
                do {
                    return try RepositoryLease(at: url, mode: mode, gateToken: gateToken)
                } catch let error as POSIXError where wait && error.code == .EWOULDBLOCK && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(backoffMilliseconds))
                    backoffMilliseconds = min(backoffMilliseconds * 2, 150)
                }
            }
        } catch {
            gateToken.release()
            throw error
        }
    }

    private static var executable: URL { LoginEnvironment.git }

    private static let optionsWithValues: Set<String> = [
        "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env",
    ]

    /// Parses the git subcommand and, when it is `worktree`, its nested subcommand (`add`, `remove`, `prune`, …).
    static func parsedCommand(in arguments: [String]) -> (command: String, worktreeSubcommand: String?) {
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if optionsWithValues.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            if arg == "worktree" {
                var sub = index + 1
                while sub < arguments.count {
                    let next = arguments[sub]
                    if !next.hasPrefix("-") { return (arg, next) }
                    sub += 1
                }
                return (arg, nil)
            }
            return (arg, nil)
        }
        return ("", nil)
    }

    static func isExclusiveWorktreeSubcommand(_ subcommand: String?) -> Bool {
        switch subcommand {
        case "prune", "repair", "move": true
        default: false
        }
    }

    private func worktreeRepositoryKey(environment extra: [String: String]) async -> String {
        let dotGit = directory.appendingPathComponent(".git").path
        var isDirectory: ObjCBool = false
        let hasOverride = extra["GIT_DIR"] != nil || extra["GIT_COMMON_DIR"] != nil
            || LoginEnvironment.current["GIT_DIR"] != nil || LoginEnvironment.current["GIT_COMMON_DIR"] != nil
        if !hasOverride, FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory), isDirectory.boolValue {
            return URL(fileURLWithPath: dotGit).resolvingSymlinksInPath().path
        }
        if let result = try? await run(["rev-parse", "--path-format=absolute", "--git-common-dir"], environment: extra),
           result.succeeded {
            let common = result.trimmedOutput
            if !common.isEmpty {
                return URL(fileURLWithPath: common).resolvingSymlinksInPath().path
            }
        }
        return directory.resolvingSymlinksInPath().path
    }

    @discardableResult
    func run(
        _ arguments: [String],
        environment extra: [String: String] = [:],
        input: Data? = nil,
        timeout: TimeInterval? = nil,
        lane: GitLane? = nil
    ) async throws -> ShellResult {
        var environment = LoginEnvironment.current
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment.merge(extra) { _, new in new }
        let parsed = Self.parsedCommand(in: arguments)
        let command = parsed.command
        let assignedLane = lane ?? GitLane.inferred(command: command, environment: extra)
        // Merges read status and diffs too, so the bound only stops a read that has hung.
        let deadline = timeout ?? (command == "status" ? 60 : command == "diff" ? (arguments.contains("--binary") ? 300 : 90) : (assignedLane == .long || assignedLane == .worktree) ? 300 : 120)
        let resolvedEnvironment = environment
        let directory = self.directory
        let execute: @Sendable () async throws -> ShellResult = {
            try await GitAdmission.shared.perform(lane: assignedLane) {
                try await withThrowingTaskGroup(of: ShellResult.self) { group in
                    group.addTask {
                        try await Shell.run(
                            Self.executable,
                            ["-c", "core.quotepath=false", "-c", "color.ui=false"] + arguments,
                            in: directory,
                            environment: resolvedEnvironment,
                            input: input,
                            timeout: deadline + 5
                        )
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(deadline))
                        throw GitError.timedOut(command: "git " + arguments.joined(separator: " "))
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!
                }
            }
        }
        if command == "worktree" {
            let repoKey = await worktreeRepositoryKey(environment: extra)
            let exclusive = Self.isExclusiveWorktreeSubcommand(parsed.worktreeSubcommand)
            return try await WorktreeBarrier.shared.perform(repository: repoKey, exclusive: exclusive, operation: execute)
        }
        return try await execute()
    }

    func output(_ arguments: [String]) async throws -> String {
        let result = try await run(arguments)
        try Self.check(result)
        return result.output
    }

    static func check(_ result: ShellResult) throws {
        if !result.succeeded { throw ShellError(result.failureMessage) }
    }

    // MARK: - Repository

    func isRepository() async -> Bool {
        (try? await run(["rev-parse", "--is-inside-work-tree"]))?.trimmedOutput == "true"
    }

    func repositoryRoot() async throws -> URL {
        let prefix = try await output(["rev-parse", "--show-prefix"])
        var root = directory
        for _ in prefix.trimmed.split(separator: "/") {
            root.deleteLastPathComponent()
        }
        return root
    }

    func hasCommits() async -> Bool {
        (try? await run(["rev-parse", "--verify", "--quiet", "HEAD"]))?.succeeded ?? false
    }

    func status() async -> GitStatus? {
        guard let result = try? await run(["status", "--porcelain=v2", "--branch"]), result.succeeded else { return nil }
        var status = GitStatus()
        for line in result.output.split(separator: "\n") {
            if let head = line.value(after: "# branch.head ") {
                status.branch = head == "(detached)" ? nil : head
            } else if let upstream = line.value(after: "# branch.upstream ") {
                status.upstream = upstream
            } else if let counts = line.value(after: "# branch.ab ") {
                for token in counts.split(separator: " ") {
                    if token.hasPrefix("+") { status.ahead = Int(token.dropFirst()) ?? 0 }
                    if token.hasPrefix("-") { status.behind = Int(token.dropFirst()) ?? 0 }
                }
            } else if !line.hasPrefix("#") {
                status.changedFiles += 1
            }
        }
        return status
    }

    func branches() async -> [GitBranch] {
        let format = "%(HEAD)%09%(refname:short)%09%(upstream:short)"
        guard let text = try? await output(["for-each-ref", "--sort=-committerdate", "--format=\(format)", "refs/heads"]) else {
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return nil }
            let upstream = parts.count > 2 && !parts[2].isEmpty ? String(parts[2]) : nil
            return GitBranch(name: String(parts[1]), isCurrent: parts[0] == "*", upstream: upstream)
        }
    }

    func switchBranch(_ name: String) async throws {
        try Self.check(await run(["switch", name]))
    }

    func createBranch(_ name: String) async throws {
        try Self.check(await run(["switch", "-c", name]))
    }

    func renameBranch(_ old: String, to new: String) async throws {
        try Self.check(await run(["branch", "-m", old, new]))
    }

    func isValidBranchName(_ name: String) async -> Bool {
        (try? await run(["check-ref-format", "--branch", name]))?.succeeded == true
    }

    func addWorktree(at path: String, branch: String, base: String?) async throws {
        var arguments = ["worktree", "add", "-b", branch, path]
        if let base { arguments.append(base) }
        try Self.check(await run(arguments))
    }

    /// `force` is only for a copy whose work was just preserved elsewhere: a head's copy
    /// keeps its edits uncommitted, so Git refuses to remove it without `--force`.
    func removeWorktree(at path: String, force: Bool = false) async throws {
        try Self.check(await run(["worktree", "remove"] + (force ? ["--force"] : []) + [path]))
    }

    /// Force-deletes a local branch; only for one this app just created and abandoned.
    func deleteBranch(_ branch: String) async throws {
        try Self.check(await run(["branch", "-D", branch]))
    }

    func remoteURL() async -> String? {
        guard let text = try? await output(["remote", "get-url", "origin"]) else { return nil }
        return text.trimmed.nilIfEmpty
    }

    /// The https page for the origin remote, when it is a hosted repository.
    func remoteWebURL() async -> URL? {
        guard var remote = await remoteURL() else { return nil }
        if let origin = CursorOriginRemote(remote: remote) { return origin.webURL }
        if remote.hasSuffix(".git") { remote.removeLast(4) }
        if remote.hasPrefix("git@"), let colon = remote.firstIndex(of: ":") {
            let host = remote[remote.index(remote.startIndex, offsetBy: 4)..<colon]
            remote = "https://\(host)/\(remote[remote.index(after: colon)...])"
        } else if remote.hasPrefix("ssh://git@") {
            remote = "https://" + remote.dropFirst("ssh://git@".count)
        }
        return remote.hasPrefix("http") ? URL(string: remote) : nil
    }

    func listFiles() async -> [String] {
        guard let text = try? await output(["ls-files", "-z", "--cached", "--others", "--exclude-standard"]) else { return [] }
        return text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - Commit and publish

    func workingChanges() async -> (summary: String, patch: String) {
        let summary = (try? await output(["status", "--short"])) ?? ""
        var patch = (try? await output(["diff", "HEAD", "--no-ext-diff"])) ?? ""
        if patch.utf8.count > 40_000 { patch = String(patch.prefix(40_000)) }
        return (summary, patch)
    }

    func commitAll(message: String) async throws {
        try Self.check(await run(["add", "-A"]))
        try Self.check(await run(["commit", "-F", "-"], input: Data(message.utf8)))
    }

    func push() async throws {
        try Self.check(await run(["push", "-u", "origin", "HEAD"], timeout: 300))
    }

    /// Opens a pull request (GitHub) or merge request (GitLab) for the current branch, or
    /// for `source` into `target` when those are given.
    func createPullRequest(title: String, body: String, source: String? = nil, target: String? = nil) async throws -> URL? {
        let result: ShellResult
        switch await forge() {
        case .cursorOrigin:
            guard let remote = await remoteURL(), let origin = CursorOriginRemote(remote: remote) else {
                throw ShellError(AppText.localized("The Cursor Origin repository could not be identified."))
            }
            var arguments = ["pr", "create", "-R", origin.fullName, "--title", title, "--body-file", "-", "--status", "open"]
            if let source { arguments += ["--head", source] }
            if let target { arguments += ["--base", target] }
            let created = try await runOrigin(arguments, input: Data(body.utf8))
            if created.succeeded,
               let url = Self.originRequestURL(in: created.output + "\n" + created.errorOutput, repository: origin.fullName) {
                return url
            }
            let text = (created.output + created.errorOutput).lowercased()
            guard created.succeeded || text.contains("already exist") || text.contains("already has") else {
                try Self.check(created)
                return nil
            }
            let branch: String
            if let source { branch = source }
            else { branch = try await output(["branch", "--show-current"]).trimmed }
            guard !branch.isEmpty else {
                throw ShellError(AppText.localized("Cursor Origin did not return a pull request URL."))
            }
            let viewed = try await runOrigin(["pr", "view", branch, "-R", origin.fullName, "--json", "url,status"])
            try Self.check(viewed)
            guard let request = try? JSONDecoder().decode(OriginRequest.self, from: viewed.stdout) else {
                throw ShellError(AppText.localized("Cursor Origin did not return a pull request URL."))
            }
            if !created.succeeded, !["open", "draft"].contains(request.status?.lowercased() ?? "") {
                try Self.check(created)
            }
            guard let address = request.url, let url = Self.originRequestURL(in: address, repository: origin.fullName) else {
                throw ShellError(AppText.localized("Cursor Origin did not return a pull request URL."))
            }
            return url
        case .gitlab:
            var arguments = ["mr", "create", "--title", title, "--description", body, "--yes"]
            if let source { arguments += ["--source-branch", source] }
            if let target { arguments += ["--target-branch", target] }
            result = try await Shell.run(tool: "glab", arguments, in: directory, timeout: 300)
        case .github:
            var arguments = ["pr", "create", "--title", title, "--body", body]
            if let source { arguments += ["--head", source] }
            if let target { arguments += ["--base", target] }
            result = try await Shell.run(tool: "gh", arguments, in: directory, timeout: 300)
        case .gitea:
            var arguments = ["pulls", "create", "--title", title, "--description", body]
            if let source { arguments += ["--head", source] }
            if let target { arguments += ["--base", target] }
            result = try await Shell.run(tool: "tea", arguments, in: directory, timeout: 300)
        }
        if !result.succeeded, let existing = Self.existingRequestURL(in: result, web: await remoteWebURL()) {
            return existing
        }
        try Self.check(result)
        let text = result.output + "\n" + result.errorOutput
        let match = text.firstMatch(of: #/https://\S+/#)
        return match.flatMap { URL(string: String($0.output)) }
    }

    /// The open request a forge names when creating another for the same branch fails:
    /// GitHub and Gitea print its address, GitLab names it as `!<number>`. A retried
    /// merge then carries on with that request rather than failing on it.
    static func existingRequestURL(in result: ShellResult, web: URL?) -> URL? {
        let text = result.output + "\n" + result.errorOutput
        guard text.lowercased().contains("already exist") else { return nil }
        if let match = text.firstMatch(of: #/https://\S+/#), let url = URL(string: String(match.output)) {
            return url
        }
        guard let match = text.firstMatch(of: #/!(\d+)/#), var web else { return nil }
        if web.user != nil, var components = URLComponents(url: web, resolvingAgainstBaseURL: false) {
            components.user = nil
            components.password = nil
            if let stripped = components.url { web = stripped }
        }
        return web.appending(path: "-/merge_requests/\(match.1)")
    }

    /// Which forge the origin remote is on, checking Cursor Origin, configured self-hosted
    /// CLI hosts (e.g. self-hosted GitLab domains), well-known names, and Gitea as fallback.
    func forge() async -> MergeRequestLink.Forge {
        let remote = await remoteURL() ?? ""
        if CursorOriginRemote(remote: remote) != nil { return .cursorOrigin }
        if let host = CodeHostID.remoteHost(from: remote) {
            let cached = CodeHostCLI.configuredHostsSnapshot()
            if let configured = cached[host] { return configured }
            if host.contains("gitlab") { return .gitlab }
            if host.contains("github") { return .github }
            let resolved = await CodeHostCLI.resolveConfiguredHosts()
            return CodeHostID.resolveForge(remote: remote, configuredHosts: resolved)
        }
        return CodeHostID.resolveForge(remote: remote, configuredHosts: [:])
    }

    /// Lands a request with the forge's own CLI. GitLab answers 405 while it is still
    /// checking a fresh request, so that is tried again a few times.
    func mergePullRequest(_ link: MergeRequestLink) async throws {
        let number = String(link.number)
        var lastFailure = "The request could not be merged."
        for attempt in 0..<6 {
            let result: ShellResult
            switch link.forge {
            case .cursorOrigin:
                guard let repository = link.originRepository,
                      let remote = await remoteURL(),
                      CursorOriginRemote(remote: remote)?.fullName == repository else {
                    throw ShellError(AppText.localized("The Cursor Origin pull request does not match this repository."))
                }
                let merged = try await runOrigin(["pr", "merge", number, "-R", repository])
                try Self.check(merged)
                let viewed = try await runOrigin(["pr", "view", number, "-R", repository, "--json", "status,mergedAt"])
                try Self.check(viewed)
                guard let request = try? JSONDecoder().decode(OriginRequest.self, from: viewed.stdout),
                      request.status?.lowercased() == "merged" || request.mergedAt != nil else {
                    throw ShellError(AppText.localized("Cursor Origin has not confirmed that the pull request was merged."))
                }
                return
            case .gitlab: result = try await Shell.run(tool: "glab", ["mr", "merge", number, "--yes", "--squash", "--remove-source-branch"], in: directory, timeout: 300)
            case .github: result = try await Shell.run(tool: "gh", ["pr", "merge", number, "--merge"], in: directory, timeout: 300)
            case .gitea: result = try await Shell.run(tool: "tea", ["pulls", "merge", number], in: directory, timeout: 300)
            }
            if result.succeeded { return }
            lastFailure = result.failureMessage
            let text = (result.output + result.errorOutput).lowercased()
            guard link.forge == .gitlab, text.contains("405") || text.contains("not allowed") || text.contains("checking") else { break }
            try? await Task.sleep(for: .seconds(3 + attempt * 2))
        }
        throw ShellError(lastFailure)
    }

    private struct OriginRequest: Decodable {
        var url: String?
        var status: String?
        var mergedAt: String?
    }

    private static func originRequestURL(in text: String, repository: String) -> URL? {
        for match in text.matches(of: #/https://(?:www\.)?cursor\.com/codebase/[^\s/]+/[^\s/]+/pull/[0-9]+/#) {
            if let url = URL(string: String(match.output)),
               let link = MergeRequestLink(url: url), link.originRepository == repository {
                return url
            }
        }
        return nil
    }

    private func runOrigin(_ arguments: [String], input: Data? = nil) async throws -> ShellResult {
        guard LoginEnvironment.which("origin") != nil else { throw GitError.cursorOriginSetup }
        let result = try await Shell.run(tool: "origin", arguments, in: directory, input: input, timeout: 300)
        if !result.succeeded {
            let text = (result.output + result.errorOutput).lowercased()
            if text.contains("not signed in") || text.contains("not logged in") || text.contains("not authenticated")
                || text.contains("unauthorized") || text.contains("authentication required") || text.contains("origin auth login") {
                throw GitError.cursorOriginSetup
            }
        }
        return result
    }

    // MARK: - Landing a team's work

    /// The branch the remote treats as its default: what origin's HEAD points at, else
    /// main or master where one exists.
    func defaultBranch() async -> String {
        if let head = try? await output(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]).trimmed,
           !head.isEmpty {
            return head.hasPrefix("origin/") ? String(head.dropFirst("origin/".count)) : head
        }
        for candidate in ["main", "master"] where (try? await run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(candidate)"]))?.succeeded == true {
            return candidate
        }
        return "main"
    }

    /// A tree of HEAD with only `paths` taken from the working tree, additions and
    /// deletions included: what one thread's work amounts to, with nothing else that
    /// happens to be uncommitted alongside it.
    @concurrent
    func captureTree(paths: [String]) async throws -> String {
        let fileManager = FileManager.default
        let index = fileManager.temporaryDirectory.appendingPathComponent("tivano-index-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try Self.check(await run(["read-tree", "HEAD"], environment: environment, lane: .checkpoint))
        if !paths.isEmpty {
            try Self.check(await run(["--literal-pathspecs", "add", "-A", "--ignore-errors", "--pathspec-from-file=-", "--pathspec-file-nul"], environment: environment, input: Self.nulSeparated(paths), timeout: 300, lane: .checkpoint))
        }
        let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        return tree.trimmedOutput
    }

    /// The team's `paths` on top of `base`, a commit the checkout's `head` is an ancestor
    /// of: what the work amounts to on the remote as it is now. A checkout that has fallen
    /// behind otherwise sends a merge request built on its old HEAD, and every file the
    /// remote changed since then conflicts on the forge, which is how one finished job
    /// opened a conflicted merge request every five minutes. A file `base` changed since
    /// `head` too is merged three ways with git's own `merge-file` (head's version, the
    /// base's, the working tree's). Nil when any such file conflicts, is changed on one
    /// side and deleted on the other, or was added on both sides differently.
    /// `sourceTree` is the immutable input, also used when synchronizing the checkout.
    @concurrent
    func captureTree(paths: [String], onto base: String, from head: String) async throws -> (tree: String, sourceTree: String)? {
        let sourceTree = try await captureTree(paths: paths)
        let fileManager = FileManager.default
        let scratch = fileManager.temporaryDirectory.appendingPathComponent("tivano-rebase-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }
        let environment = ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path]
        try Self.check(await run(["read-tree", base], environment: environment, lane: .checkpoint))

        // Renames as a delete and an add, so a file the remote moved away counts as changed.
        let upstream = Set(try await output(["diff", "--name-only", "--no-renames", "-z", head, base]).split(separator: "\0").map(String.init))
        let clean = paths.filter { !upstream.contains($0) }
        let contested = paths.filter { upstream.contains($0) }
        if !clean.isEmpty {
            try Self.check(await run(["--literal-pathspecs", "restore", "--staged", "--source=\(sourceTree)", "--pathspec-from-file=-", "--pathspec-file-nul"], environment: environment, input: Self.nulSeparated(clean), timeout: 300, lane: .checkpoint))
        }

        for path in contested {
            let ancestor = try await blobData(head, path)
            let remote = try await blobData(base, path)
            let working = try await blobData(sourceTree, path)
            switch (remote, working) {
            case (nil, nil):
                // Gone on both sides: the base already has it the way the team left it.
                continue
            case (let remote?, nil):
                // The team deleted it: fine only while the remote left it as head had it.
                guard remote == ancestor else { return nil }
                try Self.check(await run(["--literal-pathspecs", "rm", "--cached", "--quiet", "--ignore-unmatch", "--", path], environment: environment, lane: .checkpoint))
            case (nil, _?):
                // The remote deleted a file the team kept or changed.
                return nil
            case (let remote?, let working?):
                guard remote != working else { continue }
                // Added on both sides with different contents: nothing to merge from.
                guard let ancestor else { return nil }
                let ancestorMode = try await fileMode(head, path)
                let remoteMode = try await fileMode(base, path)
                let workingMode = try await fileMode(sourceTree, path)
                let modes: [String?] = [ancestorMode, remoteMode, workingMode]
                guard modes.allSatisfy({ $0 == "100644" || $0 == "100755" }) else { return nil }
                let current = scratch.appendingPathComponent("current")
                let common = scratch.appendingPathComponent("common")
                let other = scratch.appendingPathComponent("other")
                try working.write(to: current)
                try ancestor.write(to: common)
                try remote.write(to: other)
                // Exit 0 is a clean merge written into `current`; above 0 counts conflicts.
                let result = try await run(["merge-file", "--quiet", "--", current.path, common.path, other.path])
                guard result.succeeded else { return nil }
                let content = try Data(contentsOf: current)
                let blob = try await run(["hash-object", "-w", "--stdin"], input: content, lane: .checkpoint)
                try Self.check(blob)
                let mode = (workingMode == ancestorMode ? remoteMode : workingMode) ?? "100644"
                try Self.check(await run(["update-index", "--add", "--cacheinfo", "\(mode),\(blob.trimmedOutput),\(path)"], environment: environment, lane: .checkpoint))
            }
        }
        let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        return (tree.trimmedOutput, sourceTree)
    }

    /// A file's bytes at a commit, or nil where the commit has no such file.
    private func blobData(_ commit: String, _ path: String) async throws -> Data? {
        guard try await presentPaths(among: [path], in: commit).contains(path) else { return nil }
        let result = try await run(["cat-file", "blob", "\(commit):\(path)"])
        try Self.check(result)
        return result.stdout
    }

    /// A file's mode at a commit ("100644", "100755"), or nil where it has none.
    private func fileMode(_ commit: String, _ path: String) async throws -> String? {
        let listing = try await output(["--literal-pathspecs", "ls-tree", "-z", commit, "--", path])
        guard let entry = listing.split(separator: "\0").first,
              let mode = entry.split(separator: " ").first else { return nil }
        return String(mode)
    }

    func treeHash(of ref: String) async throws -> String {
        try await output(["rev-parse", "\(ref)^{tree}"]).trimmed
    }

    func commitHash(of ref: String = "HEAD") async throws -> String {
        try await output(["rev-parse", "--verify", ref]).trimmed
    }

    func message(of ref: String) async throws -> String {
        try await output(["log", "-1", "--format=%B", ref]).trimmed
    }

    /// A commit of `tree` on `parent` in the user's own name, for a branch to carry.
    func commitWork(_ tree: String, parent: String, message: String) async throws -> String {
        let result = try await run(["commit-tree", tree, "-p", parent, "-F", "-"], input: Data(message.utf8), lane: .checkpoint)
        try Self.check(result)
        return result.trimmedOutput
    }

    func updateRef(_ ref: String, to commit: String) async throws {
        try Self.check(await run(["update-ref", ref, commit], lane: .checkpoint))
    }

    /// Moves `ref` only while it still points at `old`, so a branch someone else moved in
    /// the meantime is left where it is rather than run over. `old` nil means the ref must
    /// not exist yet.
    func updateRef(_ ref: String, to commit: String, expecting old: String?) async throws {
        try Self.check(await run(["update-ref", ref, commit, old ?? ""], lane: .checkpoint))
    }

    /// Pushes a branch. `force` is for a branch Tivano owns outright (a Hydra job's),
    /// which a retry rebuilds on a newer base, so its open merge request follows along
    /// instead of a second one being opened.
    func pushBranch(_ name: String, force: Bool = false) async throws {
        try Self.check(await run(["push", "-u"] + (force ? ["--force"] : []) + ["origin", "refs/heads/\(name):refs/heads/\(name)"], timeout: 300))
    }

    func fetch() async throws {
        try Self.check(await run(["fetch", "--quiet", "origin"], timeout: 300))
    }

    func isAncestor(_ commit: String, of other: String) async -> Bool {
        (try? await run(["merge-base", "--is-ancestor", commit, other]))?.succeeded ?? false
    }

    func mergeBase(_ a: String, _ b: String) async -> String? {
        guard let result = try? await run(["merge-base", a, b]), result.succeeded else { return nil }
        return result.trimmedOutput.nilIfEmpty
    }

    /// Paths that differ between two commits or trees, as they are on disk: NUL-separated,
    /// so a name with a quote or a tab in it comes back unquoted and usable as a path.
    func changedPaths(from: String, to: String) async throws -> [String] {
        try await output(["diff", "--name-only", "-z", from, to]).split(separator: "\0").map(String.init)
    }

    /// Lines added and removed per file between two trees, over `paths` alone and without a
    /// patch: what a change too big to show line by line still counts for.
    func lineCounts(from: String, to: String, paths: [String]) async throws -> [RevertPreview.File] {
        var files: [RevertPreview.File] = []
        var start = 0
        while start < paths.count {
            let chunk = Array(paths[start..<min(start + Self.diffPathChunk, paths.count)])
            let text = try await output(["--literal-pathspecs", "diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", from, to, "--"] + chunk)
            files += try RevertPreview(numstat: text).files
            start += chunk.count
        }
        return files
    }

    /// Paths with uncommitted changes, staged or not, untracked ones included.
    func dirtyPaths() async throws -> [String] {
        let text = try await output(["status", "--porcelain=v1", "-z", "--untracked-files=all"])
        var records = text.split(separator: "\0", omittingEmptySubsequences: false)[...]
        var paths: [String] = []
        while let entry = records.popFirst() {
            guard entry.count > 3 else { continue }
            let code = entry.prefix(2)
            paths.append(String(entry.dropFirst(3)))
            // A rename or a copy is two records: the new name, then the name it came from.
            // That second record is not an entry of its own, and both names are dirty.
            if code.contains("R") || code.contains("C"), let origin = records.popFirst(), !origin.isEmpty {
                paths.append(String(origin))
            }
        }
        return paths
    }

    /// Paths from `paths` that the checkout ignores.
    func ignoredPaths(among paths: [String]) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let result = try await run(["check-ignore", "-z", "--stdin"], input: Self.nulSeparated(paths))
        if result.status != 1 { try Self.check(result) }
        return Set(result.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))
    }

    /// Paths from `paths` that HEAD holds. That is what `captureTree(paths:)` reads its
    /// index from, so a path in HEAD can be staged even once it is gone from disk (the
    /// deletion is the work), while a path in neither is a pathspec that matches nothing
    /// and takes the whole `git add` down. `ls-files` reads no pathspec file, so the
    /// check goes through `cat-file --batch-check`, one `HEAD:<path>` per line on stdin,
    /// which answers in order with `missing` for what HEAD does not have.
    func trackedPaths(among paths: [String]) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let committed: Set<String>
        if await hasCommits() {
            committed = try await presentPaths(among: paths, in: "HEAD")
        } else {
            // Only an absent symbolic branch is unborn; an unreadable existing ref
            // must still fail rather than turn tracked files into an empty set.
            let branch = try await output(["symbolic-ref", "HEAD"]).trimmed
            let exists = try await run(["show-ref", "--verify", "--quiet", branch])
            guard exists.status == 1 else {
                try Self.check(exists)
                throw ShellError(AppText.localized("The checkout's Git status could not be read."))
            }
            committed = []
        }
        let indexed = try await output(["ls-files", "--cached", "-z"])
        return committed.union(Set(indexed.split(separator: "\0").map(String.init)).intersection(paths))
    }

    /// Paths from `paths` that `ref` holds, answered by one `cat-file --batch-check` over
    /// the lot rather than a `cat-file -e` per path: a branch that moved on by thousands
    /// of files (a build's output merged once by mistake, say) used to mean thousands of
    /// git processes one after another, with the main actor picking each one up in turn.
    func presentPaths(among paths: [String], in ref: String) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        // A missing ref must not make every requested path look deleted.
        let tree = try await treeHash(of: ref)
        let objects = try await treeObjects(in: tree, at: paths)
        var tracked = Set<String>()
        for (path, object) in zip(paths, objects) {
            if object != nil { tracked.insert(path) }
        }
        return tracked
    }

    /// Object names and types at exactly `paths` in `tree`, in request order; an absent
    /// path is nil. `-Z` keeps names containing whitespace or newlines intact.
    private func treeObjects(in tree: String, at paths: [String]) async throws -> [(name: String, type: String)?] {
        guard !paths.isEmpty else { return [] }
        let input = paths.reduce(into: Data()) { data, path in
            data.append(contentsOf: "\(tree):\(path)".utf8)
            data.append(0)
        }
        let result = try await run(["cat-file", "--batch-check=%(objectname) %(objecttype)", "-Z"], input: input)
        try Self.check(result)
        var answers = result.output.split(separator: "\0", omittingEmptySubsequences: false)
        guard answers.last == "" else { throw ShellError(AppText.localized("Incomplete git cat-file response.")) }
        answers.removeLast()
        guard answers.count == paths.count else { throw ShellError(AppText.localized("Incomplete git cat-file response.")) }
        var objects: [(name: String, type: String)?] = []
        objects.reserveCapacity(paths.count)
        for (path, answer) in zip(paths, answers) {
            if answer == "\(tree):\(path) missing" {
                objects.append(nil)
                continue
            }
            let fields = answer.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw ShellError(AppText.localized("Unexpected git cat-file response.")) }
            let name = String(fields[0]), type = String(fields[1])
            // Git reports a gitlink whose commit is not in this object store as "submodule".
            guard !name.isEmpty, ["blob", "tree", "commit", "tag", "submodule"].contains(type) else {
                throw ShellError(AppText.localized("Unexpected git cat-file response."))
            }
            objects.append((name: name, type: type))
        }
        return objects
    }

    private static func nulSeparated(_ paths: [String]) -> Data {
        paths.reduce(into: Data()) { data, path in
            data.append(contentsOf: path.utf8)
            data.append(0)
        }
    }

    /// Whether a rebase, merge or cherry-pick is underway: nothing may move then.
    ///
    /// Every marker is per-worktree, so one `rev-parse --git-dir` names where all of them
    /// live — a linked worktree's own git directory, where git writes them, not the shared
    /// one — and the rest is six `fileExists` calls. Asking `--git-path` per marker was six
    /// git processes on every landing and every merge. A directory git cannot be asked
    /// about, or one that is no repository at all, counts as busy: callers use the answer
    /// to keep out of a checkout's way, and a state nobody can read is no reason to write
    /// into it. (`GIT_DIR`, when the environment sets it, is honoured by `--git-dir` too.)
    func hasOperationInProgress() async -> Bool {
        guard let gitDirectory = try? await output(["rev-parse", "--path-format=absolute", "--git-dir"]).trimmed,
              !gitDirectory.isEmpty else { return true }
        for marker in ["rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG"] {
            if FileManager.default.fileExists(atPath: gitDirectory + "/" + marker) { return true }
        }
        return false
    }

    func pullFastForward() async throws {
        try Self.check(await run(["pull", "--ff-only", "--quiet"], timeout: 300))
    }

    /// Caller holds repositoryWriteLease. The real index lock excludes ordinary Git
    /// writers; the patch is applied to current files, never copied from an old snapshot.
    func synchronizeCheckout(from head: String, sourceTree: String, to remote: String, branch: String) async throws {
        let manager = FileManager.default
        let indexPath = try await output(["rev-parse", "--path-format=absolute", "--git-path", "index"]).trimmed
        guard !indexPath.isEmpty else { throw ShellError(AppText.localized("Git did not return its index path.")) }
        let lockPath = indexPath + ".lock"
        let descriptor = open(lockPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var published = false
        defer {
            close(descriptor)
            if !published { unlink(lockPath) }
        }
        let identifier = UUID().uuidString.lowercased()
        let recovery = URL(fileURLWithPath: indexPath).deletingLastPathComponent()
            .appendingPathComponent("tivano-recovery/\(identifier)", isDirectory: true)
        try manager.createDirectory(at: recovery, withIntermediateDirectories: true)
        do {
            guard try await commitHash() == head,
                  try await output(["symbolic-ref", "HEAD"]).trimmed == branch else {
                throw ShellError(AppText.localized("The checkout changed while the merge was prepared."))
            }
            let original = recovery.appendingPathComponent("index.before")
            try manager.copyItem(atPath: indexPath, toPath: original.path)
            let next = recovery.appendingPathComponent("index.after")
            try manager.copyItem(at: original, to: next)
            let environment = ["GIT_INDEX_FILE": next.path]
            // Two-tree index merging retains unrelated staged edits and refuses overlap.
            try Self.check(await run(["read-tree", "-i", "-m", head, remote], environment: environment, lane: .checkpoint))
            let patch = try await diff(from: sourceTree, to: remote, binary: true)
            try Data(patch.utf8).write(to: recovery.appendingPathComponent("sync.patch"), options: .atomic)
            let working = try await captureTree()
            let recoveryRef = "refs/tivano/recovery/\(identifier)"
            try await updateRef(recoveryRef + "/working", to: working)
            try await updateRef(recoveryRef + "/source", to: sourceTree)
            try await updateRef(recoveryRef + "/head", to: head)
            let manifest = ["checkout": directory.path, "branch": branch, "head": head,
                            "remote": remote, "sourceTree": sourceTree, "workingTree": working,
                            "recoveryRef": recoveryRef]
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
                .write(to: recovery.appendingPathComponent("recovery.json"), options: .atomic)
            let index = try Data(contentsOf: next)
            // Write the held lock in place, preserving its inode until the final rename.
            try index.write(to: URL(fileURLWithPath: lockPath))
            let transaction = "start\nupdate \(branch) \(remote) \(head)\nprepare\n"
            // Verify the expected branch value before touching working files.
            try Self.check(await run(["update-ref", "--stdin"], input: Data((transaction + "abort\n").utf8), lane: .checkpoint))
            if !patch.isEmpty {
                let conflicts = try await apply(patch, allowConflicts: false)
                guard conflicts.isEmpty else {
                    throw ShellError(String(format: AppText.localized("Checkout synchronization has conflicts: %@"), conflicts.joined(separator: ", ")))
                }
            }
            // index.lock blocks normal checkout/switch writers. Recheck HEAD after the
            // file merge; the named branch update independently compares its old OID.
            // A raw symbolic-ref writer does not honor index.lock; recovery remains
            // available if an external process changes refs outside this protocol.
            guard try await output(["symbolic-ref", "HEAD"]).trimmed == branch else {
                throw ShellError(AppText.localized("The checkout changed while the merge was prepared."))
            }
            try Self.check(await run(["update-ref", "--stdin"], input: Data((transaction + "commit\n").utf8), lane: .checkpoint))
            guard rename(lockPath, indexPath) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            published = true
            for suffix in ["working", "source", "head"] {
                _ = try? await run(["update-ref", "-d", recoveryRef + "/" + suffix], lane: .checkpoint)
            }
            try? manager.removeItem(at: recovery)
        } catch {
            throw ShellError(String(format: AppText.localized("Checkout synchronization failed. Recovery: %@\n%@"), recovery.path, error.localizedDescription))
        }
    }

    // MARK: - Checkpoints

    static func checkpointRef(thread: UUID, turn: Int, phase: String) -> String {
        "refs/tivano/checkpoints/\(thread.uuidString.lowercased())/\(turn)-\(phase)"
    }

    /// Snapshots the working tree into a hidden ref without touching the user's index or
    /// branch. A tree already checkpointed since anything changed reuses its commit, so a
    /// turn starting on an untouched tree costs the `update-ref` alone.
    @concurrent
    func captureCheckpoint(_ ref: String) async throws {
        let indexPath = await indexPath()
        let watch = indexPath.flatMap { watch(indexPath: $0) }
        let tree = try await currentTree(indexPath: indexPath, watch: watch)
        let commit: String
        if let known = watch?.commit(of: tree) {
            commit = known
        } else {
            let result = try await run(["commit-tree", tree, "-m", "Tivano checkpoint"], environment: Self.identity, lane: .checkpoint)
            try Self.check(result)
            commit = result.trimmedOutput
            watch?.remember(commit: commit, of: tree)
        }
        try Self.check(await run(["update-ref", ref, commit], lane: .checkpoint))
    }

    /// The working tree as a tree object, from the directory's watch when it can vouch
    /// that nothing changed since the last capture, else captured now.
    @concurrent
    func currentTree() async throws -> String {
        let indexPath = await indexPath()
        let watch = indexPath.flatMap { watch(indexPath: $0) }
        return try await currentTree(indexPath: indexPath, watch: watch)
    }

    @concurrent
    private func currentTree(indexPath: String?, watch: WorkingTreeWatch?) async throws -> String {
        guard let indexPath, let watch else { return try await captureTree() }
        return try await watch.currentTree(indexPath: indexPath) { scratch, paths in
            guard let scratch else { return try await captureTree() }
            return try await captureTree(scratch: scratch, paths: paths, indexPath: indexPath)
        }
    }

    /// `captureTree` over a scratch index kept between captures: with `paths`, the
    /// directories the watch saw change since the last capture, only they are walked and
    /// the rest of the index stands. A walk that fails, as when a path vanished with
    /// nothing of it in the index, is redone whole.
    @concurrent
    private func captureTree(scratch: URL, paths: [String]?, indexPath: String) async throws -> String {
        let environment = ["GIT_INDEX_FILE": scratch.path]
        if let paths, !paths.isEmpty, FileManager.default.fileExists(atPath: scratch.path),
           (try? await run(["--literal-pathspecs", "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul"], environment: environment, input: Self.nulSeparated(paths), timeout: 300, lane: .checkpoint))?.succeeded == true {
            let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
            try Self.check(tree)
            return tree.trimmedOutput
        }
        try? FileManager.default.removeItem(at: scratch)
        if FileManager.default.fileExists(atPath: indexPath) {
            try? FileManager.default.copyItem(atPath: indexPath, toPath: scratch.path)
        } else if await hasCommits() {
            try Self.check(await run(["read-tree", "HEAD"], environment: environment, lane: .checkpoint))
        }
        try Self.check(await run(["add", "-A", "--", "."], environment: environment, timeout: 300, lane: .checkpoint))
        let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        return tree.trimmedOutput
    }

    private func watch(indexPath: String) -> WorkingTreeWatch? {
        WorkingTreeWatch.shared(for: directory.path, gitDirectory: (indexPath as NSString).deletingLastPathComponent)
    }

    /// The working tree as a tree object: a cheap before/after marker for a
    /// diff, with no commit and nothing referenced. Respects .gitignore.
    @concurrent
    func captureTree() async throws -> String {
        let fileManager = FileManager.default
        let index = fileManager.temporaryDirectory.appendingPathComponent("tivano-index-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]

        // Starting from the real index keeps git's stat cache, so unchanged files are not re-hashed.
        let realIndex = try await output(["rev-parse", "--path-format=absolute", "--git-path", "index"]).trimmed
        if fileManager.fileExists(atPath: realIndex) {
            try fileManager.copyItem(atPath: realIndex, toPath: index.path)
        } else if await hasCommits() {
            try Self.check(await run(["read-tree", "HEAD"], environment: environment, lane: .checkpoint))
        }
        try Self.check(await run(["add", "-A", "--", "."], environment: environment, timeout: 300, lane: .checkpoint))
        let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        return tree.trimmedOutput
    }

    /// What a worktree's index path was resolved from: its `.git` file, which names the
    /// git directory, and the environment overrides git would honour over it.
    struct GitFileStamp: Equatable {
        var identifier: UInt64?
        var modified: Date?
        var size: Int?
        var overrides: String

        init(gitFile: String, environment: [String: String]) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: gitFile)
            identifier = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
            modified = attributes?[.modificationDate] as? Date
            size = attributes?[.size] as? Int
            overrides = (environment["GIT_DIR"] ?? "") + "\u{0}" + (environment["GIT_INDEX_FILE"] ?? "")
        }
    }

    /// Resolved index paths of worktrees by working directory. A session works in a
    /// handful of directories; past the bound the cache is simply dropped.
    static let worktreeIndexPaths = Mutex<[String: (stamp: GitFileStamp, path: String?)]>([:])

    /// The repository's index file. A checkout with its own `.git` directory keeps it right
    /// there, which saves the git process that asking would cost on every snapshot. A
    /// worktree (`.git` is a file naming the git directory) asks once and keeps the answer
    /// while that file stands unchanged: a snapshot asks three or four times, and every
    /// command tool takes two snapshots. A directory inside a repository, with no `.git`
    /// of its own, still asks every time, since the answer depends on its ancestors.
    @concurrent
    private func indexPath() async -> String? {
        var isDirectory: ObjCBool = false
        let dotGit = directory.appendingPathComponent(".git").path
        let environment = LoginEnvironment.current
        let exists = FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory)
        if exists, isDirectory.boolValue, environment["GIT_DIR"] == nil, environment["GIT_INDEX_FILE"] == nil {
            return dotGit + "/index"
        }
        let stamp = exists ? GitFileStamp(gitFile: dotGit, environment: environment) : nil
        if let stamp, let cached = Self.worktreeIndexPaths.withLock({ $0[directory.path] }), cached.stamp == stamp {
            return cached.path
        }
        let path = try? await output(["rev-parse", "--path-format=absolute", "--git-path", "index"])
            .trimmed
        if let stamp {
            Self.worktreeIndexPaths.withLock { paths in
                if paths.count >= 64 { paths.removeAll() }
                paths[directory.path] = (stamp, path)
            }
        }
        return path
    }

    /// Paths per `git diff` call when a caller names many: well under the argument limit.
    private static let diffPathChunk = 400

    /// The patch between two trees or refs. `binary` puts whole binary blobs in it, so a
    /// picture a head added applies elsewhere. Over `paths` alone when given: a diff of a
    /// tree that holds build output runs to hundreds of megabytes, so the caller names
    /// the files it wants rather than cutting the rest out afterwards.
    func diff(from: String, to: String, binary: Bool = false, paths: [String]? = nil) async throws -> String {
        // `diff` takes no pathspec file, so the paths go on the command line, and as
        // plain names: a `?` or `[` in one is a character, not a pattern. Long lists go in
        // chunks: a command that touched thousands of files would otherwise blow the
        // argument limit, and one diff per chunk joins into the same patch.
        var arguments = paths == nil ? [] : ["--literal-pathspecs"]
        arguments += ["diff", "--no-ext-diff", "-M"]
        if binary { arguments.append("--binary") }
        arguments += [from, to]
        guard let paths, paths.count > Self.diffPathChunk else {
            if let paths { arguments += ["--"] + paths }
            let result = try await run(arguments, timeout: binary ? 300 : 90)
            try Self.check(result)
            return result.output
        }
        var output = ""
        var start = 0
        while start < paths.count {
            let chunk = Array(paths[start..<min(start + Self.diffPathChunk, paths.count)])
            let result = try await run(arguments + ["--"] + chunk, timeout: binary ? 300 : 90)
            try Self.check(result)
            if !output.isEmpty, !output.hasSuffix("\n") { output += "\n" }
            output += result.output
            start += chunk.count
        }
        return output
    }

    /// What undoing a thread's file changes would touch: of `paths` (the files its agent
    /// changed, relative to this directory), the ones that differ between `base` and `end`,
    /// the tree the thread last left. A file the checkout has changed again since then is
    /// somebody else's work now, so it is marked kept. Other threads' files never appear:
    /// only `paths` are looked at. Without an `end` tree (no turn finished) the files are
    /// compared to the checkout as it is, which then counts as what the thread left.
    func previewRestore(base: String, end known: String?, paths: [String]) async throws -> RevertPreview {
        guard !paths.isEmpty else { return RevertPreview(files: []) }
        let end: String
        if let known { end = known } else { end = try await captureTree(paths: paths) }
        // `git diff` takes no pathspec file; a turn touches tens of files, well within the arguments.
        var preview = try RevertPreview(numstat: await output(["--literal-pathspecs", "diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", base, end, "--"] + paths))
        guard !preview.files.isEmpty else { return preview }
        let root = try await repositoryRoot()
        let left = try await blobs(in: end, at: preview.files.map(\.path), root: root)
        let now = try await workingBlobs(at: preview.files.map(\.path), root: root)
        preview.files = preview.files.map { file in
            var file = file
            file.isKept = left[file.path] != now[file.path]
            return file
        }
        return preview
    }

    /// Puts `paths` (repository-relative) back as they are in `ref`, deleting the ones it
    /// lacks. Nothing outside `paths` is touched.
    func restore(_ paths: [String], from ref: String) async throws {
        guard !paths.isEmpty else { return }
        let root = try await repositoryRoot()
        let present = try await blobs(in: ref, at: paths, root: root)
        let restored = paths.filter { present[$0] != nil }
        if !restored.isEmpty {
            let result = try await run(
                ["--literal-pathspecs", "restore", "--source", ref, "--worktree", "--staged", "--pathspec-from-file=-", "--pathspec-file-nul"],
                input: Data(restored.map { root.appendingPathComponent($0).path }.joined(separator: "\0").utf8)
            )
            try Self.check(result)
        }
        let created = paths.filter { present[$0] == nil }
        if !created.isEmpty {
            _ = try? await run(
                ["--literal-pathspecs", "rm", "-q", "--cached", "--ignore-unmatch", "--pathspec-from-file=-", "--pathspec-file-nul"],
                input: Data(created.map { root.appendingPathComponent($0).path }.joined(separator: "\0").utf8)
            )
            for path in created { try? FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
        }
    }

    /// The object ID of each of `paths` (repository-relative) in `ref`, for the ones it has.
    private func blobs(in ref: String, at paths: [String], root: URL) async throws -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        // Resolve the ref even when every path is absent: an invalid tree is not a deletion.
        let tree = try await treeHash(of: ref)
        // Lexical on purpose: `standardizedFileURL` drops a leading `/private` only from paths
        // that exist, so in a repository opened as /private/tmp/… a file gone from disk
        // would look like one outside it.
        let rootPath = root.standardized.path + "/"
        var requested: [String: [String]] = [:]
        for path in paths {
            let absolute = root.appendingPathComponent(path).standardized.path
            guard absolute.hasPrefix(rootPath) else { throw ShellError("Invalid repository-relative path: \(path)") }
            requested[String(absolute.dropFirst(rootPath.count)), default: []].append(path)
        }
        let names = Array(requested.keys)
        let objects = try await treeObjects(in: tree, at: names)
        var blobs: [String: String] = [:]
        blobs.reserveCapacity(paths.count)
        for (name, object) in zip(names, objects) {
            guard let object else { continue }
            for path in requested[name] ?? [] { blobs[path] = object.name }
        }
        return blobs
    }

    /// The blob each of `paths` (repository-relative) would hash to as it is on disk; a
    /// missing file has none.
    private func workingBlobs(at paths: [String], root: URL) async throws -> [String: String] {
        let existing = paths.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
        guard !existing.isEmpty else { return [:] }
        // --stdin-paths is line-based; argv preserves newlines and quotes in filenames.
        var blobs: [String: String] = [:]
        var start = 0
        while start < existing.count {
            let chunk = Array(existing[start..<min(start + Self.diffPathChunk, existing.count)])
            let result = try await run(["hash-object", "--"] + chunk.map { root.appendingPathComponent($0).path }, lane: .checkpoint)
            try Self.check(result)
            let hashes = result.output.split(whereSeparator: \.isNewline)
            guard hashes.count == chunk.count else { throw ShellError("git hash-object answered for \(hashes.count) of \(chunk.count) files.") }
            for (path, hash) in zip(chunk, hashes) { blobs[path] = String(hash) }
            start += chunk.count
        }
        return blobs
    }

    func deleteCheckpoints(thread: UUID) async {
        let prefix = "refs/tivano/checkpoints/\(thread.uuidString.lowercased())/"
        guard let refs = try? await output(["for-each-ref", "--format=%(refname)", prefix]) else { return }
        let commands = refs.split(separator: "\n").map { "delete \($0)\n" }.joined()
        guard !commands.isEmpty else { return }
        _ = try? await run(["update-ref", "--stdin"], input: Data(commands.utf8), lane: .checkpoint)
    }

    // MARK: - Copies of the checkout

    private static let identity = [
        "GIT_AUTHOR_NAME": "Tivano", "GIT_AUTHOR_EMAIL": "tivano@localhost",
        "GIT_COMMITTER_NAME": "Tivano", "GIT_COMMITTER_EMAIL": "tivano@localhost",
    ]

    /// A commit of `tree` on top of HEAD that no ref points at: the checkout as it is,
    /// uncommitted work included, with the history behind it. Something a worktree can
    /// start from.
    func commitTree(_ tree: String, message: String) async throws -> String {
        var arguments = ["commit-tree", tree, "-m", message]
        if await hasCommits() { arguments += ["-p", "HEAD"] }
        let result = try await run(arguments, environment: Self.identity, lane: .checkpoint)
        try Self.check(result)
        return result.trimmedOutput
    }

    /// A worktree at `path` with `commit` checked out and no branch: a copy of the
    /// checkout to work in, whose own status shows only what changed in it.
    func addDetachedWorktree(at path: String, commit: String) async throws {
        try Self.check(await run(["worktree", "add", "--detach", path, commit], timeout: 300))
    }

    /// Forgets worktrees whose folders are gone from disk.
    func pruneWorktrees() async {
        _ = try? await run(["worktree", "prune"])
    }

    /// Applies `patch` to the working tree and stages nothing. A hunk that no longer fits
    /// is merged three-way against the blobs the patch names; a file the merge cannot
    /// settle keeps conflict markers, and those paths come back. Throws when nothing
    /// could be applied at all.
    func apply(_ patch: String, allowConflicts: Bool = true) async throws -> [String] {
        let data = Data(patch.utf8)
        let plain = try await run(["apply", "--binary", "--whitespace=nowarn", "-"], input: data)
        if plain.succeeded { return [] }

        // The three-way merge works through an index that matches the working tree, so
        // it gets a throwaway one that does, and the real index never changes.
        let fileManager = FileManager.default
        let index = fileManager.temporaryDirectory.appendingPathComponent("tivano-apply-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        let realIndex = try await output(["rev-parse", "--path-format=absolute", "--git-path", "index"]).trimmed
        if fileManager.fileExists(atPath: realIndex) {
            try fileManager.copyItem(atPath: realIndex, toPath: index.path)
        } else if await hasCommits() {
            try Self.check(await run(["read-tree", "HEAD"], environment: environment, lane: .checkpoint))
        }
        try Self.check(await run(["add", "-A", "--", "."], environment: environment, timeout: 300, lane: .checkpoint))
        let before = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(before)
        // A conflicted three-way apply writes markers. Pin the current contents first
        // so deleting the scratch index cannot discard the user's pre-conflict version.
        let recoveryRef = "refs/tivano/recovery/\(UUID().uuidString.lowercased())/before-apply"
        if allowConflicts { try await updateRef(recoveryRef, to: before.trimmedOutput) }
        if !allowConflicts {
            let checked = try await run(["apply", "--cached", "--3way", "--binary", "--whitespace=nowarn", "-"], environment: environment, input: data, lane: .checkpoint)
            if !checked.succeeded {
                let unmerged = try await run(["diff", "--name-only", "--diff-filter=U", "-z"], environment: environment, lane: .checkpoint)
                try Self.check(unmerged)
                let conflicts = unmerged.output.split(separator: "\0").map(String.init)
                guard !conflicts.isEmpty else { throw ShellError(checked.failureMessage) }
                return conflicts
            }
            let after = try await run(["write-tree"], environment: environment, lane: .checkpoint)
            try Self.check(after)
            let resolved = try await diff(from: before.trimmedOutput, to: after.trimmedOutput, binary: true)
            if !resolved.isEmpty {
                try Self.check(await run(["apply", "--binary", "--whitespace=nowarn", "-"], input: Data(resolved.utf8)))
            }
            return []
        }
        let merged = try await run(["apply", "--3way", "--binary", "--whitespace=nowarn", "-"], environment: environment, input: data, lane: .checkpoint)
        if merged.succeeded {
            _ = try? await run(["update-ref", "-d", recoveryRef], lane: .checkpoint)
            return []
        }
        let unmerged = try await run(["diff", "--name-only", "--diff-filter=U", "-z"], environment: environment, lane: .checkpoint)
        try Self.check(unmerged)
        let conflicts = unmerged.output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        guard !conflicts.isEmpty else { throw ShellError(merged.failureMessage) }
        return conflicts
    }
}

private extension Substring {
    func value(after prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
