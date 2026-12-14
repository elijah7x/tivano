import Darwin
import Dispatch
import Foundation

// MARK: - Pure Policy

/// Pure, app-independent admission policy for global Hydra sub-agent scaling.
/// Extracted directly by `scripts/hydra_admission_checks.py` and compiled standalone.
struct HydraAdmissionPolicy: Sendable {
    enum HeadClass: Equatable, Hashable, Sendable {
        case processBacked
        case inProcess
    }

    enum Pressure: Int, Equatable, Hashable, Comparable, Sendable {
        case normal = 0
        case warning = 1
        case critical = 2

        static func < (lhs: Pressure, rhs: Pressure) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    enum HeadLiveness: Equatable, Sendable {
        case running
        case notRunning
        case missing
    }

    enum WaitReason: Equatable, Hashable, Sendable {
        case memoryLimit
        case globalCap
    }

    struct Descriptor: Equatable, Hashable, Sendable {
        var headClass: HeadClass
        var estimatedBytes: UInt64

        init(headClass: HeadClass, estimatedBytes: UInt64) {
            self.headClass = headClass
            self.estimatedBytes = estimatedBytes
        }
    }

    struct Ticket: Equatable, Sendable {
        var token: UUID
        var leadID: UUID
        var headID: UUID?
        var descriptor: Descriptor
        var admittedAt: TimeInterval
    }

    struct Snapshot: Equatable, Sendable {
        var running: Int
        var reserved: Int
        var processBackedActive: Int
        var inProcessActive: Int
        var waitingLeads: Int
        var admitted: Int
        var queued: Int
        var peakRunning: Int
        var peakReserved: Int
        var peakActive: Int
        var peakWaitingLeads: Int
        var pressure: Pressure
    }

    static let maxProcessBackedHeads = 192
    static let maxInProcessHeads = 256
    static let memoryFloorBytes: UInt64 = 2 * 1024 * 1024 * 1024
    static let memoryFloorPercent: UInt64 = 12
    static let reservationWindowSeconds: TimeInterval = 20

    static let claudeEstimateBytes: UInt64 = 350 * 1024 * 1024
    static let codexEstimateBytes: UInt64 = 200 * 1024 * 1024
    static let defaultCLIEstimateBytes: UInt64 = 250 * 1024 * 1024
    static let apiKeyEstimateBytes: UInt64 = 30 * 1024 * 1024

    static func memoryFloor(physicalMemoryBytes: UInt64) -> UInt64 {
        let percentBytes = (physicalMemoryBytes / 100) * memoryFloorPercent
            + ((physicalMemoryBytes % 100) * memoryFloorPercent) / 100
        return max(memoryFloorBytes, percentBytes)
    }

    static func availableMemoryBytes(
        freePages: UInt64,
        inactivePages: UInt64,
        purgeablePages: UInt64,
        speculativePages: UInt64,
        pageSize: UInt64
    ) -> UInt64 {
        let pages = freePages &+ inactivePages &+ purgeablePages &+ speculativePages
        let product = pages.multipliedReportingOverflow(by: pageSize)
        return product.overflow ? UInt64.max : product.partialValue
    }

    let physicalMemoryBytes: UInt64
    var pressure: Pressure = .normal

    private(set) var ticketsByToken: [UUID: Ticket] = [:]
    private(set) var tokenByHeadID: [UUID: UUID] = [:]
    private(set) var waitingLeads: [UUID] = []

    private(set) var runningCount = 0
    private(set) var reservedCount = 0
    private(set) var processBackedCount = 0
    private(set) var inProcessCount = 0
    private var activeCountByLead: [UUID: Int] = [:]
    private(set) var lastWaitReasonByLead: [UUID: WaitReason] = [:]

    private(set) var admittedTotal = 0
    private(set) var queuedTotal = 0
    private(set) var peakRunning = 0
    private(set) var peakReserved = 0
    private(set) var peakActive = 0
    private(set) var peakWaitingLeads = 0

    init(physicalMemoryBytes: UInt64) {
        self.physicalMemoryBytes = physicalMemoryBytes
    }

    var memoryFloorBytesValue: UInt64 {
        Self.memoryFloor(physicalMemoryBytes: physicalMemoryBytes)
    }

    func activeCount(forLead leadID: UUID) -> Int {
        activeCountByLead[leadID] ?? 0
    }

    func waitReason(forLead leadID: UUID) -> WaitReason? {
        lastWaitReasonByLead[leadID]
    }

    /// Bytes reserved by active tickets admitted within the last `reservationWindowSeconds`.
    func activeReservedBytes(at now: TimeInterval) -> UInt64 {
        var total: UInt64 = 0
        for ticket in ticketsByToken.values {
            let age = now - ticket.admittedAt
            if age < Self.reservationWindowSeconds {
                total = Self.saturatingAdd(total, ticket.descriptor.estimatedBytes)
            }
        }
        return total
    }

    /// Evaluates why one more head of `descriptor` cannot be admitted for `leadID`, or `nil` when admissible.
    func denialReason(
        lead leadID: UUID,
        descriptor: Descriptor,
        availableMemoryBytes: UInt64?,
        now: TimeInterval
    ) -> WaitReason? {
        // (a) Hard global caps apply even to the progress guarantee.
        switch descriptor.headClass {
        case .processBacked:
            guard processBackedCount < Self.maxProcessBackedHeads else { return .globalCap }
        case .inProcess:
            guard inProcessCount < Self.maxInProcessHeads else { return .globalCap }
        }

        let leadActive = activeCountByLead[leadID] ?? 0

        // (d) Progress guarantee: a lead with no running head can always admit one, limited only by (a).
        if leadActive == 0 {
            return nil
        }

        // (c) Critical memory pressure denies new admissions beyond the progress guarantee;
        // normal and warning rely purely on the available memory floor below.
        if pressure == .critical {
            return .memoryLimit
        }

        // (b) Available memory minus recent reservations (including this head) must stay at or above floor.
        if let available = availableMemoryBytes {
            let floor = memoryFloorBytesValue
            let recent = activeReservedBytes(at: now)
            let needed = Self.saturatingAdd(Self.saturatingAdd(floor, recent), descriptor.estimatedBytes)
            guard available >= needed else { return .memoryLimit }
        }

        return nil
    }

    /// Evaluates whether one more head of `descriptor` can be admitted for `leadID`.
    func canAdmit(
        lead leadID: UUID,
        descriptor: Descriptor,
        availableMemoryBytes: UInt64?,
        now: TimeInterval
    ) -> Bool {
        denialReason(
            lead: leadID,
            descriptor: descriptor,
            availableMemoryBytes: availableMemoryBytes,
            now: now
        ) == nil
    }

    /// Attempts to reserve a slot; returns the reservation token or nil when the lead must wait.
    mutating func reserve(
        lead leadID: UUID,
        descriptor: Descriptor,
        availableMemoryBytes: UInt64?,
        now: TimeInterval
    ) -> UUID? {
        if let reason = denialReason(
            lead: leadID,
            descriptor: descriptor,
            availableMemoryBytes: availableMemoryBytes,
            now: now
        ) {
            lastWaitReasonByLead[leadID] = reason
            queuedTotal += 1
            return nil
        }
        lastWaitReasonByLead.removeValue(forKey: leadID)
        let token = UUID()
        let ticket = Ticket(
            token: token,
            leadID: leadID,
            headID: nil,
            descriptor: descriptor,
            admittedAt: now
        )
        ticketsByToken[token] = ticket
        reservedCount += 1
        incrementClassCount(descriptor.headClass)
        activeCountByLead[leadID, default: 0] += 1
        admittedTotal += 1
        updatePeaks()
        return token
    }

    /// Binds an unbound reservation token to its spawned or continued head ID.
    @discardableResult
    mutating func bind(token: UUID, headID: UUID) -> Bool {
        guard var ticket = ticketsByToken[token], ticket.headID == nil else { return false }
        if let existingToken = tokenByHeadID[headID], existingToken != token {
            _ = removeTicket(token: existingToken)
        }
        ticket.headID = headID
        ticketsByToken[token] = ticket
        tokenByHeadID[headID] = token
        reservedCount = max(0, reservedCount - 1)
        runningCount += 1
        updatePeaks()
        return true
    }

    /// Cancels an unbound reservation when spawning or continuing produced no head.
    @discardableResult
    mutating func cancel(token: UUID) -> Bool {
        guard let ticket = ticketsByToken[token], ticket.headID == nil else { return false }
        guard removeTicket(token: token) else { return false }
        admittedTotal = max(0, admittedTotal - 1)
        return true
    }

    /// Releases a bound head's ticket. Returns true if a ticket was removed.
    @discardableResult
    mutating func release(head headID: UUID) -> Bool {
        guard let token = tokenByHeadID[headID] else { return false }
        return removeTicket(token: token)
    }

    /// Appends `leadID` to the FIFO waiter queue if not already present.
    mutating func enqueue(lead leadID: UUID) {
        if !waitingLeads.contains(leadID) {
            waitingLeads.append(leadID)
            updatePeaks()
        }
    }

    mutating func removeWaiter(lead leadID: UUID) {
        waitingLeads.removeAll { $0 == leadID }
        lastWaitReasonByLead.removeValue(forKey: leadID)
    }

    /// Returns waiting leads in wake order: selected lead first (if waiting), then FIFO.
    func pumpOrder(selectedLeadID: UUID?) -> [UUID] {
        guard let selectedLeadID,
              let index = waitingLeads.firstIndex(of: selectedLeadID) else {
            return waitingLeads
        }
        if index == 0 { return waitingLeads }
        var ordered: [UUID] = []
        ordered.reserveCapacity(waitingLeads.count)
        ordered.append(selectedLeadID)
        for (offset, leadID) in waitingLeads.enumerated() where offset != index {
            ordered.append(leadID)
        }
        return ordered
    }

    /// Updates the waiter queue after a lead is woken during `pump()`.
    /// Leads with no remaining waiting items leave the queue; leads that admitted a head and
    /// still have more waiting items rotate to the tail for round-robin fairness.
    mutating func recordWakeOutcome(lead leadID: UUID, admitted: Bool, stillWaiting: Bool) {
        guard stillWaiting else {
            removeWaiter(lead: leadID)
            return
        }
        if admitted {
            waitingLeads.removeAll { $0 == leadID }
            waitingLeads.append(leadID)
            updatePeaks()
        }
    }

    /// Drops bound tickets whose head thread is missing or no longer `.running`.
    /// Returns the dropped head IDs.
    @discardableResult
    mutating func reconcile(liveness: (UUID) -> HeadLiveness) -> [UUID] {
        var stale: [(token: UUID, headID: UUID)] = []
        for (headID, token) in tokenByHeadID {
            if liveness(headID) != .running {
                stale.append((token, headID))
            }
        }
        for item in stale {
            _ = removeTicket(token: item.token)
        }
        return stale.map(\.headID)
    }

    func snapshot() -> Snapshot {
        Snapshot(
            running: runningCount,
            reserved: reservedCount,
            processBackedActive: processBackedCount,
            inProcessActive: inProcessCount,
            waitingLeads: waitingLeads.count,
            admitted: admittedTotal,
            queued: queuedTotal,
            peakRunning: peakRunning,
            peakReserved: peakReserved,
            peakActive: peakActive,
            peakWaitingLeads: peakWaitingLeads,
            pressure: pressure
        )
    }

    private mutating func removeTicket(token: UUID) -> Bool {
        guard let ticket = ticketsByToken.removeValue(forKey: token) else { return false }
        if let headID = ticket.headID {
            if tokenByHeadID[headID] == token {
                tokenByHeadID.removeValue(forKey: headID)
            }
            runningCount = max(0, runningCount - 1)
        } else {
            reservedCount = max(0, reservedCount - 1)
        }
        decrementClassCount(ticket.descriptor.headClass)
        if let current = activeCountByLead[ticket.leadID] {
            if current <= 1 {
                activeCountByLead.removeValue(forKey: ticket.leadID)
            } else {
                activeCountByLead[ticket.leadID] = current - 1
            }
        }
        return true
    }

    private mutating func incrementClassCount(_ headClass: HeadClass) {
        switch headClass {
        case .processBacked: processBackedCount += 1
        case .inProcess: inProcessCount += 1
        }
    }

    private mutating func decrementClassCount(_ headClass: HeadClass) {
        switch headClass {
        case .processBacked: processBackedCount = max(0, processBackedCount - 1)
        case .inProcess: inProcessCount = max(0, inProcessCount - 1)
        }
    }

    private mutating func updatePeaks() {
        if runningCount > peakRunning { peakRunning = runningCount }
        if reservedCount > peakReserved { peakReserved = reservedCount }
        let active = runningCount + reservedCount
        if active > peakActive { peakActive = active }
        if waitingLeads.count > peakWaitingLeads { peakWaitingLeads = waitingLeads.count }
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let sum = lhs.addingReportingOverflow(rhs)
        return sum.overflow ? UInt64.max : sum.partialValue
    }
}

// MARK: - Runtime Coordinator

/// Coordinates global Hydra sub-agent admission across all chats on top of each lead's tier cap.
@MainActor
final class HydraAdmission {
    typealias Snapshot = HydraAdmissionPolicy.Snapshot
    typealias Pressure = HydraAdmissionPolicy.Pressure

    @MainActor
    final class Reservation {
        private weak var owner: HydraAdmission?
        private let token: UUID
        private var resolved = false

        fileprivate init(owner: HydraAdmission, token: UUID) {
            self.owner = owner
            self.token = token
        }

        func bind(headID: UUID) {
            guard !resolved else { return }
            resolved = true
            owner?.bindReservation(token: token, headID: headID)
        }

        func cancel() {
            guard !resolved else { return }
            resolved = true
            owner?.cancelReservation(token: token)
        }

        isolated deinit {
            if !resolved {
                owner?.cancelReservation(token: token)
            }
        }
    }

    private struct WeakRuntime {
        weak var runtime: ThreadRuntime?
    }

    static let shared = HydraAdmission()

    private static let reconcileInterval: Duration = .seconds(5)

    private var policy: HydraAdmissionPolicy
    private var waiters: [UUID: WeakRuntime] = [:]
    private weak var app: AppModel?
    private var notedCapacityKeys: [UUID: UUID] = [:]
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    private var reconcileTask: Task<Void, Never>?
    private var pumpTask: Task<Void, Never>?
    private var isPumping = false
    private var pumpPending = false
    private let availableMemoryReader: () -> UInt64?
    private let clock: () -> TimeInterval

    init(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        availableMemoryReader: (() -> UInt64?)? = nil,
        clock: (() -> TimeInterval)? = nil,
        installPressureSource: Bool = true
    ) {
        _ = ProcessLimits.raiseOpenFileLimit()
        self.policy = HydraAdmissionPolicy(physicalMemoryBytes: physicalMemoryBytes)
        self.availableMemoryReader = availableMemoryReader ?? Self.readAvailableMemoryBytes
        self.clock = clock ?? { ProcessInfo.processInfo.systemUptime }
        if installPressureSource {
            self.policy.pressure = Self.readSystemMemoryPressure() ?? .normal
            installMemoryPressureSource()
        }
    }

    isolated deinit {
        memoryPressureSource?.cancel()
        reconcileTask?.cancel()
        pumpTask?.cancel()
    }

    static func descriptor(for provider: ProviderKind) -> HydraAdmissionPolicy.Descriptor {
        if provider.isAPIKeyBased {
            return HydraAdmissionPolicy.Descriptor(
                headClass: .inProcess,
                estimatedBytes: HydraAdmissionPolicy.apiKeyEstimateBytes
            )
        }
        let bytes: UInt64 = switch provider {
        case .claude: HydraAdmissionPolicy.claudeEstimateBytes
        case .codex: HydraAdmissionPolicy.codexEstimateBytes
        default: HydraAdmissionPolicy.defaultCLIEstimateBytes
        }
        return HydraAdmissionPolicy.Descriptor(
            headClass: .processBacked,
            estimatedBytes: bytes
        )
    }

    func reserve(lead: UUID, provider: ProviderKind) -> Reservation? {
        let descriptor = Self.descriptor(for: provider)
        guard let token = policy.reserve(
            lead: lead,
            descriptor: descriptor,
            availableMemoryBytes: availableMemoryReader(),
            now: clock()
        ) else {
            return nil
        }
        return Reservation(owner: self, token: token)
    }

    func release(head: UUID) {
        if policy.release(head: head) {
            schedulePumpIfNeeded()
        }
    }

    func noteHeadIdle(_ head: UUID) {
        release(head: head)
    }

    /// When other leads are queued for global capacity, routes a releasing lead through `pump()`
    /// so selected-first and round-robin waiter order cannot be bypassed by immediate re-claim.
    func yieldsDirectSpawn(from runtime: ThreadRuntime) -> Bool {
        guard policy.waitingLeads.contains(where: { $0 != runtime.threadID }) else { return false }
        enqueue(runtime)
        return true
    }

    func enqueue(_ runtime: ThreadRuntime) {
        if let runtimeApp = runtime.app {
            app = runtimeApp
        }
        waiters[runtime.threadID] = WeakRuntime(runtime: runtime)
        policy.enqueue(lead: runtime.threadID)
        updateReconcileTimer()
    }

    func dequeue(lead: UUID) {
        waiters.removeValue(forKey: lead)
        policy.removeWaiter(lead: lead)
        updateReconcileTimer()
    }

    /// Returns true once per distinct job/batch key for a lead so the capacity wait note appears once per job.
    func claimCapacityNote(lead: UUID, key: UUID) -> Bool {
        if notedCapacityKeys[lead] == key { return false }
        notedCapacityKeys[lead] = key
        return true
    }

    func snapshot() -> Snapshot {
        policy.snapshot()
    }

    func waitReason(for lead: UUID) -> HydraAdmissionPolicy.WaitReason? {
        policy.waitReason(forLead: lead)
    }

    func activeCount(forLead lead: UUID) -> Int {
        policy.activeCount(forLead: lead)
    }

    /// Reconciles active tickets and wakes waiting leads round-robin, selected lead first,
    /// until no waiting lead can admit another head.
    func pump() {
        reconcileNow()
        guard !isPumping else {
            pumpPending = true
            return
        }
        isPumping = true
        defer {
            isPumping = false
            updateReconcileTimer()
            if pumpPending {
                pumpPending = false
                schedulePumpIfNeeded()
            }
        }

        while !policy.waitingLeads.isEmpty {
            let selected = resolvedSelectedLeadID()
            let order = policy.pumpOrder(selectedLeadID: selected)
            guard !order.isEmpty else { break }

            var admittedInPass = false
            for leadID in order {
                guard let runtime = waiters[leadID]?.runtime else {
                    waiters.removeValue(forKey: leadID)
                    policy.removeWaiter(lead: leadID)
                    continue
                }
                if runtime.hydraWaitingCount == 0 {
                    waiters.removeValue(forKey: leadID)
                    policy.removeWaiter(lead: leadID)
                    continue
                }
                if runtime.chimeraCasting != nil {
                    continue
                }
                let spawned = runtime.resumeWaitingHeadsAfterAdmission(maxSpawns: 1)
                let stillWaiting = runtime.hydraWaitingCount > 0
                policy.recordWakeOutcome(lead: leadID, admitted: spawned > 0, stillWaiting: stillWaiting)
                if !stillWaiting {
                    waiters.removeValue(forKey: leadID)
                }
                if spawned > 0 {
                    admittedInPass = true
                }
            }
            if !admittedInPass {
                break
            }
        }
    }

    // MARK: - Internal helpers

    private func bindReservation(token: UUID, headID: UUID) {
        _ = policy.bind(token: token, headID: headID)
    }

    private func cancelReservation(token: UUID) {
        if policy.cancel(token: token) {
            schedulePumpIfNeeded()
        }
    }

    private func schedulePumpIfNeeded() {
        guard !policy.waitingLeads.isEmpty, pumpTask == nil else { return }
        pumpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.pumpTask = nil
            self.pump()
        }
    }

    private func resolvedApp() -> AppModel? {
        if let app { return app }
        for box in waiters.values {
            if let found = box.runtime?.app {
                app = found
                return found
            }
        }
        return nil
    }

    private func resolvedSelectedLeadID() -> UUID? {
        guard let app = resolvedApp(), let selectedID = app.selectedThreadID else { return nil }
        if let thread = app.thread(selectedID), thread.isHydraHead, let parentID = thread.parentThreadID {
            return parentID
        }
        return selectedID
    }

    private func reconcileNow() {
        if memoryPressureSource != nil, let current = Self.readSystemMemoryPressure() {
            handlePressureChange(current)
        }
        // Drop dead weak waiter references first.
        for leadID in policy.waitingLeads {
            if let runtime = waiters[leadID]?.runtime {
                if runtime.hydraWaitingCount == 0 {
                    waiters.removeValue(forKey: leadID)
                    policy.removeWaiter(lead: leadID)
                }
            } else {
                waiters.removeValue(forKey: leadID)
                policy.removeWaiter(lead: leadID)
            }
        }
        guard let app = resolvedApp() else { return }
        // O(1) lookup per tracked head via app.thread(_:); never scans all threads.
        _ = policy.reconcile { headID in
            guard let thread = app.thread(headID) else { return .missing }
            return thread.hydra?.status == .running ? .running : .notRunning
        }
    }

    private func updateReconcileTimer() {
        if policy.waitingLeads.isEmpty {
            reconcileTask?.cancel()
            reconcileTask = nil
            return
        }
        guard reconcileTask == nil else { return }
        reconcileTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.reconcileInterval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.pump()
                if self.policy.waitingLeads.isEmpty {
                    self.reconcileTask = nil
                    return
                }
            }
        }
    }

    private func installMemoryPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event: DispatchSource.MemoryPressureEvent = self.memoryPressureSource?.data else { return }
                let next: Pressure
                if let current = Self.readSystemMemoryPressure() {
                    next = current
                } else if event.contains(.critical) {
                    next = .critical
                } else if event.contains(.warning) {
                    next = .warning
                } else {
                    next = .normal
                }
                self.handlePressureChange(next)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func handlePressureChange(_ next: Pressure) {
        let previous = policy.pressure
        policy.pressure = next
        if next < previous {
            schedulePumpIfNeeded()
        }
    }

    private nonisolated static func readSystemMemoryPressure() -> Pressure? {
        var level: CInt = 0
        var size = MemoryLayout<CInt>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return nil
        }
        switch level {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return nil
        }
    }

    /// Reads available memory from `host_statistics64` as
    /// `(free + inactive + purgeable + speculative) * vm_kernel_page_size` (via `host_page_size`).
    private nonisolated static func readAvailableMemoryBytes() -> UInt64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let host = mach_host_self()
        defer { mach_port_deallocate(task_self_trap(), host) }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return nil
        }
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(host, HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return nil
        }
        return HydraAdmissionPolicy.availableMemoryBytes(
            freePages: UInt64(stats.free_count),
            inactivePages: UInt64(stats.inactive_count),
            purgeablePages: UInt64(stats.purgeable_count),
            speculativePages: UInt64(stats.speculative_count),
            pageSize: UInt64(pageSize)
        )
    }
}
