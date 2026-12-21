import Foundation
import Darwin
import Synchronization
import os

/// A child process that exchanges JSON messages over stdio, one per line or
/// behind a `Content-Length` header.
///
/// Reading, parsing and writing happen on private queues. Parsed messages are
/// delivered through `messages`, which finishes once stdout closes or the
/// process exits.
final class StdioProcess: @unchecked Sendable {
    typealias Framing = StdioFramer.Framing

    /// Keeps a frame's bytes counted against this process's output backlog budget until released.
    final class BacklogHold: Sendable {
        private struct State {
            var bytes: Int
            var ingress: OSAllocatedUnfairLock<Int>?
        }

        private let state: Mutex<State>

        var bytes: Int {
            state.withLock { $0.bytes }
        }

        fileprivate init(bytes: Int, ingress: OSAllocatedUnfairLock<Int>) {
            self.state = Mutex(State(bytes: bytes, ingress: ingress))
        }

        /// Folds a coalesced frame's raw bytes into this hold before the entry is taken.
        @discardableResult
        fileprivate func absorb(_ additionalBytes: Int) -> Bool {
            state.withLock { current in
                guard current.ingress != nil else { return false }
                current.bytes += additionalBytes
                return true
            }
        }

        func release() {
            let released = state.withLock { current -> (Int, OSAllocatedUnfairLock<Int>)? in
                guard let lock = current.ingress else { return nil }
                current.ingress = nil
                return (current.bytes, lock)
            }
            if let (bytes, ingress) = released {
                ingress.withLock { $0 -= bytes }
            }
        }

        deinit {
            release()
        }
    }

    fileprivate final class MessageQueue: Sendable {
        struct Batch: Sendable {
            let entries: [MessageStream.Entry]
            let hasMore: Bool
            let didSuspend: Bool
        }

        private enum CachedKey {
            case unchecked
            case none
            case key(String)
        }

        private struct QueuedEntry {
            var value: JSONValue
            var bytes: Int
            let hold: BacklogHold
            var cachedKey: CachedKey
        }

        private enum Waiter: Sendable {
            case single(CheckedContinuation<MessageStream.Entry?, Never>)
            case batch(CheckedContinuation<Batch?, Never>)

            func resumeNil() {
                switch self {
                case .single(let continuation):
                    continuation.resume(returning: nil)
                case .batch(let continuation):
                    continuation.resume(returning: nil)
                }
            }
        }

        private enum ImmediateSingle: Sendable {
            case entry(MessageStream.Entry)
            case finished
            case empty
        }

        private enum ImmediateBatch: Sendable {
            case batch(Batch)
            case finished
            case empty
        }

        private enum EnqueueOutcome: Sendable {
            case queued
            case rejected(Int)
            case resumeSingle(CheckedContinuation<MessageStream.Entry?, Never>, MessageStream.Entry)
            case resumeBatch(CheckedContinuation<Batch?, Never>, Batch)
        }

        private struct QueueState {
            var buffer: [QueuedEntry?] = []
            var head = 0
            var finished = false
            var cancelled = false
            var waiter: Waiter?
        }

        private let state = Mutex(QueueState())
        private let coalescing: StreamCoalescing?

        init(coalescing: StreamCoalescing?) {
            self.coalescing = coalescing
        }

        deinit {
            let holds = state.withLock { state -> [BacklogHold] in
                var holds: [BacklogHold] = []
                if state.head < state.buffer.count {
                    holds.reserveCapacity(state.buffer.count - state.head)
                    for index in state.head..<state.buffer.count {
                        if let entry = state.buffer[index] {
                            holds.append(entry.hold)
                        }
                    }
                }
                state.buffer.removeAll(keepingCapacity: false)
                state.head = 0
                return holds
            }
            for hold in holds { hold.release() }
        }

        func enqueue(value: JSONValue, bytes: Int, ingress: OSAllocatedUnfairLock<Int>) {
            let rule = coalescing
            let outcome = state.withLock { state -> EnqueueOutcome in
                if state.finished || state.cancelled {
                    return .rejected(bytes)
                }
                if let waiter = state.waiter {
                    state.waiter = nil
                    let hold = BacklogHold(bytes: bytes, ingress: ingress)
                    let entry = MessageStream.Entry(value: value, bytes: bytes, hold: hold)
                    switch waiter {
                    case .single(let continuation):
                        return .resumeSingle(continuation, entry)
                    case .batch(let continuation):
                        return .resumeBatch(
                            continuation,
                            Batch(entries: [entry], hasMore: false, didSuspend: true)
                        )
                    }
                }
                var incomingCachedKey: CachedKey = .unchecked
                if let rule, state.head < state.buffer.count {
                    let tailIndex = state.buffer.count - 1
                    if var tail = state.buffer[tailIndex] {
                        let tailKey: String?
                        switch tail.cachedKey {
                        case .unchecked:
                            let computed = rule.key(tail.value)
                            tail.cachedKey = computed.map { .key($0) } ?? .none
                            state.buffer[tailIndex] = tail
                            tailKey = computed
                        case .none:
                            tailKey = nil
                        case .key(let existingKey):
                            tailKey = existingKey
                        }
                        if let tailKey {
                            let incomingKey = rule.key(value)
                            incomingCachedKey = incomingKey.map { .key($0) } ?? .none
                            if incomingKey == tailKey {
                                // Move the tail out while merging so its JSONValue storage stays
                                // uniquely referenced for amortized O(delta) string append.
                                state.buffer[tailIndex] = nil
                                if rule.mergeInto(&tail.value, appending: value) {
                                    tail.bytes += bytes
                                    tail.hold.absorb(bytes)
                                    state.buffer[tailIndex] = tail
                                    return .queued
                                }
                                state.buffer[tailIndex] = tail
                            }
                        }
                    }
                }
                let hold = BacklogHold(bytes: bytes, ingress: ingress)
                state.buffer.append(QueuedEntry(value: value, bytes: bytes, hold: hold, cachedKey: incomingCachedKey))
                return .queued
            }
            switch outcome {
            case .queued:
                break
            case .rejected(let rejectedBytes):
                ingress.withLock { $0 -= rejectedBytes }
            case .resumeSingle(let continuation, let entry):
                continuation.resume(returning: entry)
            case .resumeBatch(let continuation, let batch):
                continuation.resume(returning: batch)
            }
        }

        func finish() {
            let waiter = state.withLock { state -> Waiter? in
                guard !state.finished else { return nil }
                state.finished = true
                guard state.head == state.buffer.count else { return nil }
                let waiter = state.waiter
                state.waiter = nil
                return waiter
            }
            waiter?.resumeNil()
        }

        func cancel() {
            let (waiter, holds) = state.withLock { state -> (Waiter?, [BacklogHold]) in
                state.cancelled = true
                let waiter = state.waiter
                state.waiter = nil
                var holds: [BacklogHold] = []
                if state.head < state.buffer.count {
                    holds.reserveCapacity(state.buffer.count - state.head)
                    for index in state.head..<state.buffer.count {
                        if let entry = state.buffer[index] {
                            holds.append(entry.hold)
                        }
                    }
                }
                state.buffer.removeAll(keepingCapacity: false)
                state.head = 0
                return (waiter, holds)
            }
            for hold in holds { hold.release() }
            waiter?.resumeNil()
        }

        func next(isolation: isolated (any Actor)? = #isolation) async -> MessageStream.Entry? {
            if Task.isCancelled {
                cancel()
                return nil
            }
            switch tryTakeOne() {
            case .entry(let entry):
                return entry
            case .finished:
                return nil
            case .empty:
                break
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.takeOneOrWait(continuation)
                }
            } onCancel: {
                self.cancel()
            }
        }

        func nextBatch(maxCount: Int, isolation: isolated (any Actor)? = #isolation) async -> Batch? {
            let limit = max(1, maxCount)
            if Task.isCancelled {
                cancel()
                return nil
            }
            switch tryTakeBatch(maxCount: limit) {
            case .batch(let result):
                return result
            case .finished:
                return nil
            case .empty:
                break
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    self.takeBatchOrWait(maxCount: limit, continuation: continuation)
                }
            } onCancel: {
                self.cancel()
            }
        }

        private func tryTakeOne() -> ImmediateSingle {
            state.withLock { state in
                if state.cancelled { return .finished }
                if state.head < state.buffer.count {
                    return .entry(Self.popOne(from: &state))
                }
                return state.finished ? .finished : .empty
            }
        }

        private func takeOneOrWait(_ continuation: CheckedContinuation<MessageStream.Entry?, Never>) {
            let immediate: ImmediateSingle = state.withLock { state in
                if state.cancelled { return .finished }
                if state.head < state.buffer.count {
                    return .entry(Self.popOne(from: &state))
                }
                if state.finished { return .finished }
                state.waiter = .single(continuation)
                return .empty
            }
            switch immediate {
            case .entry(let entry):
                continuation.resume(returning: entry)
            case .finished:
                continuation.resume(returning: nil)
            case .empty:
                break
            }
        }

        private func tryTakeBatch(maxCount: Int) -> ImmediateBatch {
            state.withLock { state in
                if state.cancelled { return .finished }
                if state.head < state.buffer.count {
                    let entries = Self.popEntries(from: &state, maxCount: maxCount)
                    let hasMore = state.head < state.buffer.count
                    return .batch(Batch(entries: entries, hasMore: hasMore, didSuspend: false))
                }
                return state.finished ? .finished : .empty
            }
        }

        private func takeBatchOrWait(maxCount: Int, continuation: CheckedContinuation<Batch?, Never>) {
            let immediate: ImmediateBatch = state.withLock { state in
                if state.cancelled { return .finished }
                if state.head < state.buffer.count {
                    let entries = Self.popEntries(from: &state, maxCount: maxCount)
                    let hasMore = state.head < state.buffer.count
                    return .batch(Batch(entries: entries, hasMore: hasMore, didSuspend: false))
                }
                if state.finished { return .finished }
                state.waiter = .batch(continuation)
                return .empty
            }
            switch immediate {
            case .batch(let batch):
                continuation.resume(returning: batch)
            case .finished:
                continuation.resume(returning: nil)
            case .empty:
                break
            }
        }

        private static func popOne(from state: inout QueueState) -> MessageStream.Entry {
            let queued = state.buffer[state.head]!
            state.buffer[state.head] = nil
            state.head += 1
            compactIfNeeded(&state)
            return MessageStream.Entry(value: queued.value, bytes: queued.bytes, hold: queued.hold)
        }

        private static func popEntries(from state: inout QueueState, maxCount: Int) -> [MessageStream.Entry] {
            let available = state.buffer.count - state.head
            let count = min(maxCount, available)
            var entries: [MessageStream.Entry] = []
            entries.reserveCapacity(count)
            for _ in 0..<count {
                let queued = state.buffer[state.head]!
                state.buffer[state.head] = nil
                state.head += 1
                entries.append(MessageStream.Entry(value: queued.value, bytes: queued.bytes, hold: queued.hold))
            }
            compactIfNeeded(&state)
            return entries
        }

        private static func compactIfNeeded(_ state: inout QueueState) {
            if state.head == state.buffer.count {
                state.buffer.removeAll(keepingCapacity: state.buffer.capacity <= 256)
                state.head = 0
            } else if state.head >= 64, state.head * 2 >= state.buffer.count {
                state.buffer.removeFirst(state.head)
                state.head = 0
            }
        }
    }

    fileprivate final class ConsumerLease: Sendable {
        let queue: MessageQueue
        init(queue: MessageQueue) { self.queue = queue }
        deinit { queue.cancel() }
    }

    struct MessageStream: AsyncSequence, Sendable {
        typealias Element = JSONValue

        struct Frame: Sendable {
            let value: JSONValue
            let bytes: Int
            let hold: BacklogHold

            func release() {
                hold.release()
            }
        }

        struct FrameBatch: Sendable {
            let frames: [Frame]
            let hasMore: Bool
            let didSuspend: Bool
        }

        struct Frames: AsyncSequence, Sendable {
            typealias Element = Frame
            struct AsyncIterator: AsyncIteratorProtocol {
                fileprivate let lease: ConsumerLease
                mutating func next(isolation actor: isolated (any Actor)?) async -> Frame? {
                    guard let entry = await lease.queue.next(isolation: actor) else { return nil }
                    return Frame(value: entry.value, bytes: entry.bytes, hold: entry.hold)
                }
                mutating func next() async -> Frame? { await next(isolation: #isolation) }

                mutating func nextBatch(
                    maxCount: Int,
                    isolation actor: isolated (any Actor)? = #isolation
                ) async -> FrameBatch? {
                    guard let batch = await lease.queue.nextBatch(maxCount: maxCount, isolation: actor) else {
                        return nil
                    }
                    return FrameBatch(
                        frames: batch.entries.map { Frame(value: $0.value, bytes: $0.bytes, hold: $0.hold) },
                        hasMore: batch.hasMore,
                        didSuspend: batch.didSuspend
                    )
                }
            }
            fileprivate let queue: MessageQueue
            func makeAsyncIterator() -> AsyncIterator {
                AsyncIterator(lease: ConsumerLease(queue: queue))
            }
        }

        fileprivate struct Entry: Sendable {
            let value: JSONValue
            let bytes: Int
            let hold: BacklogHold
        }

        struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate let lease: ConsumerLease
            mutating func next(isolation actor: isolated (any Actor)?) async -> JSONValue? {
                guard let entry = await lease.queue.next(isolation: actor) else { return nil }
                entry.hold.release()
                return entry.value
            }
            mutating func next() async -> JSONValue? { await next(isolation: #isolation) }

            mutating func nextBatch(
                maxCount: Int,
                isolation actor: isolated (any Actor)? = #isolation
            ) async -> [JSONValue]? {
                guard let batch = await lease.queue.nextBatch(maxCount: maxCount, isolation: actor) else {
                    return nil
                }
                var values: [JSONValue] = []
                values.reserveCapacity(batch.entries.count)
                for entry in batch.entries {
                    entry.hold.release()
                    values.append(entry.value)
                }
                return values
            }
        }

        fileprivate let queue: MessageQueue

        var frames: Frames {
            Frames(queue: queue)
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(lease: ConsumerLease(queue: queue))
        }
    }

    let messages: MessageStream

    private let framing: Framing
    private let rejectsInvalidJSON: Bool
    private let outputBacklogLimit: Int
    private let queue: MessageQueue
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let writeQueue = DispatchQueue(label: "tivano.stdio.write")
    private let descendants = DescendantTracker()

    private struct State {
        var framer: StdioFramer
        var errorBuffer = Data()
        var failureReason: String?
        var lastOutputAt: Date?
        var outputFinished = false
        var terminating = false
        var queuedBytes = 0
        var timedWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var exitStatus: Int32?
        var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    }

    private let state: Mutex<State>
    /// Bytes delivered and not yet finished by the consumer (buffered in `messages` or held by a
    /// `BacklogHold`); apart from `state` because holds release it without retaining `StdioProcess`.
    private let ingressBytes: OSAllocatedUnfairLock<Int>

    init(
        executable: URL,
        arguments: [String],
        directory: URL,
        environment: [String: String],
        framing: Framing = .lines,
        rejectsInvalidJSON: Bool = false,
        outputBacklogLimit: Int = 256 * 1024 * 1024,
        coalescing: StreamCoalescing? = nil
    ) {
        let queue = MessageQueue(coalescing: coalescing)
        state = Mutex(State(framer: StdioFramer(framing: framing)))
        ingressBytes = OSAllocatedUnfairLock(initialState: 0)
        messages = MessageStream(queue: queue)
        self.queue = queue
        self.framing = framing
        self.rejectsInvalidJSON = rejectsInvalidJSON
        self.outputBacklogLimit = max(0, outputBacklogLimit)
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
    }

    deinit {
        queue.finish()
    }

    var isRunning: Bool { process.isRunning }

    /// Exited, and its descendants are past their TERM/KILL grace: nothing left to clean up.
    var isFinished: Bool { !process.isRunning && descendants.hasSettled }
    var processIdentifier: Int32 { process.processIdentifier }

    /// The last few kilobytes written to stderr, used when a provider fails.
    var errorTail: String {
        state.withLock { String(decoding: $0.errorBuffer.suffix(4_000), as: UTF8.self) }
    }

    var failureReason: String? { state.withLock { $0.failureReason } }
    var exitStatus: Int32? { state.withLock { $0.exitStatus } }
    var lastOutputAt: Date? { state.withLock { $0.lastOutputAt } }
    /// Bytes currently counted against this process's output backlog budget.
    var outputBacklogBytes: Int { ingressBytes.withLock { $0 } }

    func start() throws {
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.finishOutput()
            } else {
                self.state.withLock { $0.lastOutputAt = Date() }
                self.consume(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self.appendError(data)
        }
        process.terminationHandler = { [weak self] process in
            self?.descendants.terminate()
            self?.didExit(process.terminationStatus)
        }
        do {
            try process.run()
            descendants.start(process.processIdentifier)
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            queue.finish()
            throw error
        }
    }

    func send(_ message: JSONValue, completion: ((Bool) -> Void)? = nil) {
        let body = message.data()
        switch framing {
        case .lines:
            write(body + Data([0x0A]), completion: completion)
        case .contentLength:
            write(Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body, completion: completion)
        }
    }

    /// Writes raw bytes to the process's stdin: a prompt piped to a one-shot CLI.
    func write(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        if !tryWrite(data, completion: completion) {
            fail(AppText.localized("The agent input queue exceeded 32 MB or the connection closed."))
        }
    }

    /// Enqueues raw bytes for the process's stdin without failing the process when the
    /// queue lacks room, the process is terminating, or output has finished.
    func tryWrite(_ data: Data, completion: ((Bool) -> Void)? = nil) -> Bool {
        let accepted = state.withLock { state in
            guard !state.terminating, !state.outputFinished,
                  state.queuedBytes <= 32 * 1024 * 1024 - data.count else { return false }
            state.queuedBytes += data.count
            return true
        }
        guard accepted else {
            completion?(false)
            return false
        }
        writeQueue.async { [self] in
            defer { state.withLock { $0.queuedBytes -= data.count } }
            guard !state.withLock({ $0.terminating }) else { completion?(false); return }
            do {
                try stdin.fileHandleForWriting.write(contentsOf: data)
                completion?(true)
            } catch {
                fail(String(format: AppText.localized("Writing to the agent failed: %@"), error.localizedDescription))
                completion?(false)
            }
        }
        return true
    }

    fileprivate struct ProcessIdentity: Sendable {
        let pid: pid_t
        let parent: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    fileprivate static func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 1, pid != getpid() else { return nil }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == Int32(size) else { return nil }
        return ProcessIdentity(pid: pid, parent: pid_t(info.pbi_ppid), seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    private static func matches(_ member: ProcessIdentity) -> Bool {
        guard let current = identity(member.pid) else { return false }
        return current.seconds == member.seconds && current.microseconds == member.microseconds
    }

    private static func processTree(_ roots: [ProcessIdentity], limit: Int) -> [ProcessIdentity] {
        var collected: [ProcessIdentity] = []
        var visited = Set<pid_t>()
        func collect(_ member: ProcessIdentity, parent: ProcessIdentity? = nil) {
            guard visited.count < limit, !visited.contains(member.pid), matches(member) else { return }
            if let parent {
                guard matches(parent), let current = identity(member.pid), current.parent == parent.pid else { return }
            }
            visited.insert(member.pid)
            // libproc.c returns PID counts; proc_info.c's nil-buffer result is the
            // system-wide nprocs + 20 estimate, not this parent's child count.
            // https://github.com/apple-oss-distributions/xnu/blob/main/libsyscall/wrappers/libproc/libproc.c
            var capacity = min(limit, min(64, max(32, Int(proc_listchildpids(member.pid, nil, 0)))))
            var children: [pid_t] = []
            for _ in 0..<4 {
                var buffer = [pid_t](repeating: 0, count: capacity)
                let found = buffer.withUnsafeMutableBytes { bytes in
                    proc_listchildpids(member.pid, bytes.baseAddress, Int32(bytes.count))
                }
                children = Array(buffer.prefix(max(0, min(Int(found), capacity))))
                guard Int(found) >= capacity, capacity < limit else { break }
                capacity = min(limit, capacity * 2)
            }
            for pid in children where visited.count < limit {
                guard let child = identity(pid) else { continue }
                collect(child, parent: member)
            }
            collected.append(member)
        }
        for root in roots { collect(root) }
        return collected
    }

    private static func signal(_ tree: [ProcessIdentity], _ signal: Int32) {
        for member in tree {
            guard matches(member) else { continue }
            kill(member.pid, signal)
        }
    }

    /// Only observed identities remain attributable after reparenting. An unseen
    /// process that has already detached cannot safely be recovered from a PID scan.
    final class DescendantTracker: @unchecked Sendable {
        /// Shared serial queue and single 1 Hz timer for every live tracker in the process,
        /// avoiding one DispatchQueue + DispatchSourceTimer per running child process.
        private final class Scheduler: @unchecked Sendable {
            static let shared = Scheduler()

            private struct Entry {
                weak var tracker: DescendantTracker?
            }

            let queue = DispatchQueue(label: "tivano.process.descendants", qos: .utility)
            private var entries: [ObjectIdentifier: Entry] = [:]
            private var timer: DispatchSourceTimer?

            func register(_ tracker: DescendantTracker) {
                entries[ObjectIdentifier(tracker)] = Entry(tracker: tracker)
                guard timer == nil else { return }
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
                source.setEventHandler { [self] in
                    tick()
                }
                timer = source
                source.resume()
            }

            func unregister(_ id: ObjectIdentifier) {
                entries.removeValue(forKey: id)
                if entries.isEmpty {
                    timer?.cancel()
                    timer = nil
                }
            }

            private func tick() {
                var stale: [ObjectIdentifier] = []
                for (id, entry) in entries {
                    guard let tracker = entry.tracker else {
                        stale.append(id)
                        continue
                    }
                    tracker.observeIfActive()
                }
                for id in stale {
                    entries.removeValue(forKey: id)
                }
                if entries.isEmpty {
                    timer?.cancel()
                    timer = nil
                }
            }
        }

        private static let limit = 256
        private static var queue: DispatchQueue { Scheduler.shared.queue }
        private var members: [pid_t: ProcessIdentity] = [:]
        private var started = false
        private var terminating = false
        private var killTimer: DispatchSourceTimer?
        private let settled = Mutex(false)

        /// Whether the TERM/KILL sweep has run to its end.
        var hasSettled: Bool { settled.withLock { $0 } }

        func start(_ pid: pid_t) {
            guard let root = StdioProcess.identity(pid) else {
                Self.queue.async { [self] in
                    started = true
                    if terminating, members.isEmpty {
                        finishTermination()
                    }
                }
                return
            }
            Self.queue.async { [self] in
                started = true
                members[root.pid] = root
                observe()
                // Exit/cancellation can enqueue termination before start's work.
                guard !terminating else {
                    if hasSettled {
                        StdioProcess.signal(postorder(), SIGKILL)
                        members.removeAll()
                    } else {
                        StdioProcess.signal(postorder(), SIGTERM)
                    }
                    return
                }
                Scheduler.shared.register(self)
            }
        }

        private func observeIfActive() {
            guard !terminating else { return }
            observe()
        }

        private func observe() {
            members = members.filter { StdioProcess.matches($0.value) }
            let roots = members.values.sorted { $0.pid < $1.pid }
            let tree = StdioProcess.processTree(roots, limit: Self.limit)
            for member in tree where members.count < Self.limit || members[member.pid] != nil {
                // Preserve the observed parent for postorder after it exits.
                if members[member.pid] == nil { members[member.pid] = member }
            }
        }

        private func postorder() -> [ProcessIdentity] {
            var visited = Set<pid_t>()
            var result: [ProcessIdentity] = []
            let children = Dictionary(grouping: members.values, by: \.parent)
            func visit(_ member: ProcessIdentity) {
                guard visited.insert(member.pid).inserted else { return }
                for child in children[member.pid] ?? [] { visit(child) }
                result.append(member)
            }
            for member in members.values { visit(member) }
            return result
        }

        private func finishTermination() {
            killTimer?.cancel()
            killTimer = nil
            members.removeAll()
            settled.withLock { $0 = true }
        }

        func terminate() {
            Self.queue.async { [self] in
                guard !terminating else { return }
                terminating = true
                Scheduler.shared.unregister(ObjectIdentifier(self))
                observe()
                if started, members.isEmpty {
                    finishTermination()
                    return
                }
                StdioProcess.signal(postorder(), SIGTERM)
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                let timer = DispatchSource.makeTimerSource(queue: Self.queue)
                timer.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
                timer.setEventHandler { [self] in
                    guard !hasSettled else { return }
                    observe()
                    if started, members.isEmpty {
                        finishTermination()
                        return
                    }
                    if ContinuousClock.now >= deadline {
                        StdioProcess.signal(postorder(), SIGKILL)
                        finishTermination()
                    }
                }
                killTimer = timer
                timer.resume()
            }
        }

        /// Synchronously SIGKILLs every live tracked process that still matches its identity.
        func killNow() {
            Self.queue.sync {
                terminating = true
                Scheduler.shared.unregister(ObjectIdentifier(self))
                observe()
                StdioProcess.signal(postorder(), SIGKILL)
                finishTermination()
            }
        }

        deinit {
            let id = ObjectIdentifier(self)
            Self.queue.async { Scheduler.shared.unregister(id) }
        }
    }

    func terminate() {
        let shouldTerminate = state.withLock { state in
            guard !state.terminating else { return false }
            state.terminating = true
            return true
        }
        guard shouldTerminate else { return }
        let handle = stdin.fileHandleForWriting
        writeQueue.async { try? handle.close() }
        descendants.terminate()
    }

    /// Synchronously SIGKILLs the root process (or its process group) and every
    /// tracked descendant that still matches its recorded identity.
    func killNow() {
        let shouldClose = state.withLock { state -> Bool in
            let first = !state.terminating
            state.terminating = true
            return first
        }
        if shouldClose {
            let handle = stdin.fileHandleForWriting
            writeQueue.async { try? handle.close() }
        }
        let pid = process.processIdentifier
        let rootRunning = process.isRunning && pid > 1
        let rootIsGroupLeader = rootRunning && getpgid(pid) == pid
        descendants.killNow()
        if rootIsGroupLeader {
            kill(-pid, SIGKILL)
        } else if process.isRunning, pid > 1 {
            kill(pid, SIGKILL)
        }
    }

    func terminateAndWait(timeout: TimeInterval) async {
        terminate()
        let id = UUID()
        await withCheckedContinuation { continuation in
            let exited = state.withLock { state in
                guard state.exitStatus == nil else { return true }
                state.timedWaiters[id] = continuation
                return false
            }
            if exited { continuation.resume(); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [self] in
                state.withLock { $0.timedWaiters.removeValue(forKey: id) }?.resume()
            }
        }
    }

    private func fail(_ reason: String) {
        let first = state.withLock { state in
            guard state.failureReason == nil else { return false }
            state.failureReason = reason
            return true
        }
        guard first else { return }
        NSLog("StdioProcess: %@", reason)
        terminate()
        stdout.fileHandleForReading.readabilityHandler = nil
        finishOutput()
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let exited = state.withLock { state -> Int32? in
                if let exitStatus = state.exitStatus { return exitStatus }
                state.exitWaiters.append(continuation)
                return nil
            }
            if let exited { continuation.resume(returning: exited) }
        }
    }

    private func consume(_ data: Data) {
        do {
            let messages = try state.withLock { state in
                guard !state.outputFinished else { return [Data]() }
                return try state.framer.append(data)
            }
            for message in messages { deliver(message) }
        } catch { fail(error.localizedDescription) }
    }

    private func deliver(_ line: Data) {
        var line = line
        while let last = line.last, last == 0x0D || last == 0x20 { line.removeLast() }
        guard !line.isEmpty else { return }
        guard let message = JSONValue.parse(line) else {
            if rejectsInvalidJSON { fail(AppText.localized("The agent sent invalid JSON on its protocol output.")) }
            return
        }
        guard !state.withLock({ $0.outputFinished }) else { return }
        let size = line.count
        guard reserveOutputBacklogBytes(size) else { return }
        queue.enqueue(value: message, bytes: size, ingress: ingressBytes)
    }

    private func reserveOutputBacklogBytes(_ size: Int) -> Bool {
        let limit = outputBacklogLimit
        let accepted = ingressBytes.withLock { queued in
            guard queued <= limit - size else { return false }
            queued += size
            return true
        }
        guard accepted else {
            if !state.withLock({ $0.outputFinished }) {
                fail(AppText.localized("The agent output backlog exceeded 256 MB."))
            }
            return false
        }
        return true
    }

    private func finishOutput() {
        let remainder = state.withLock { state -> Data? in
            guard !state.outputFinished else { return nil }
            return state.framer.finish()
        }
        if failureReason == nil, let remainder { deliver(remainder) }
        state.withLock { $0.outputFinished = true }
        queue.finish()
    }

    private func appendError(_ data: Data) {
        state.withLock { state in
            state.errorBuffer.append(data)
            if state.errorBuffer.count > 64_000 {
                state.errorBuffer = Data(state.errorBuffer.suffix(16_000))
            }
        }
    }

    private func didExit(_ status: Int32) {
        let waiters = state.withLock { state in
            state.exitStatus = status
            let waiters = state.exitWaiters
            state.exitWaiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: status) }
        let timed = state.withLock { state in
            let waiting = Array(state.timedWaiters.values)
            state.timedWaiters.removeAll()
            return waiting
        }
        for waiter in timed { waiter.resume() }

        // A grandchild can inherit stdout and keep it open after the provider exits.
        let handle = stdout.fileHandleForReading
        let errorHandle = stderr.fileHandleForReading
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            handle.readabilityHandler = nil
            errorHandle.readabilityHandler = nil
            self?.finishOutput()
        }
    }
}
