import Darwin
import Dispatch
import Foundation

private let gib: UInt64 = 1024 * 1024 * 1024
private let mib: UInt64 = 1024 * 1024

private let claudeDescriptor = HydraAdmissionPolicy.Descriptor(
    headClass: .processBacked,
    estimatedBytes: HydraAdmissionPolicy.claudeEstimateBytes
)
private let codexDescriptor = HydraAdmissionPolicy.Descriptor(
    headClass: .processBacked,
    estimatedBytes: HydraAdmissionPolicy.codexEstimateBytes
)
private let otherCLIDescriptor = HydraAdmissionPolicy.Descriptor(
    headClass: .processBacked,
    estimatedBytes: HydraAdmissionPolicy.defaultCLIEstimateBytes
)
private let apiKeyDescriptor = HydraAdmissionPolicy.Descriptor(
    headClass: .inProcess,
    estimatedBytes: HydraAdmissionPolicy.apiKeyEstimateBytes
)

private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

private func reserveAndBind(
    _ policy: inout HydraAdmissionPolicy,
    lead: UUID,
    descriptor: HydraAdmissionPolicy.Descriptor,
    available: UInt64?,
    now: TimeInterval
) -> UUID? {
    guard let token = policy.reserve(
        lead: lead,
        descriptor: descriptor,
        availableMemoryBytes: available,
        now: now
    ) else {
        return nil
    }
    let headID = UUID()
    expect(policy.bind(token: token, headID: headID), "bind must succeed for a fresh reservation")
    return headID
}

private func testMemoryFloorAndProviderEstimates() {
    // 8 GiB -> 12% is ~0.96 GiB, so 2 GiB floor dominates.
    expect(
        HydraAdmissionPolicy.memoryFloor(physicalMemoryBytes: 8 * gib) == 2 * gib,
        "8 GiB machine must use 2 GiB memory floor"
    )
    // 32 GiB -> 12% is 3.84 GiB > 2 GiB.
    let expected32Floor: UInt64 = (32 * gib / 100) * 12 + ((32 * gib % 100) * 12) / 100
    expect(
        HydraAdmissionPolicy.memoryFloor(physicalMemoryBytes: 32 * gib) == expected32Floor,
        "32 GiB machine must use 12% memory floor"
    )
    expect(expected32Floor > 2 * gib, "12% of 32 GiB must exceed 2 GiB")

    // Verify page-sum arithmetic matches (free + inactive + purgeable + speculative) * pageSize.
    let availableFromPages = HydraAdmissionPolicy.availableMemoryBytes(
        freePages: 100,
        inactivePages: 200,
        purgeablePages: 300,
        speculativePages: 400,
        pageSize: 16_384
    )
    expect(availableFromPages == 1_000 * 16_384, "availableMemoryBytes must sum all 4 page counts * pageSize")

    // Verify static estimates.
    expect(HydraAdmissionPolicy.claudeEstimateBytes == 350 * mib, "claude estimate must be 350 MB")
    expect(HydraAdmissionPolicy.codexEstimateBytes == 200 * mib, "codex estimate must be 200 MB")
    expect(HydraAdmissionPolicy.defaultCLIEstimateBytes == 250 * mib, "other CLI estimate must be 250 MB")
    expect(HydraAdmissionPolicy.apiKeyEstimateBytes == 30 * mib, "API-key estimate must be 30 MB")

    // 16 GiB -> 2 GiB floor; provide floor + 1050 MiB (exactly 3 Claude heads of headroom).
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let floor = policy.memoryFloorBytesValue
    let available = floor + 1_050 * mib
    let leadA = UUID()

    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 10) != nil, "1st claude head must be admitted")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 10) != nil, "2nd claude head must be admitted")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 10) != nil, "3rd claude head must be admitted right down to floor")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 10) == nil, "4th claude head must be denied below floor")

    let snap = policy.snapshot()
    expect(snap.running == 3 && snap.reserved == 0, "expected 3 running and 0 reserved")
    expect(snap.admitted == 3 && snap.queued == 1, "expected 3 admitted and 1 queued")
    expect(snap.peakRunning == 3 && snap.peakActive == 3, "expected peakRunning == 3 and peakActive == 3")

    // With 220 MiB left above floor, codex (200 MiB) fits while other CLI (250 MiB) and claude (350 MiB) do not.
    let availableForCodex = floor + 3 * 350 * mib + 220 * mib
    expect(policy.reserve(lead: leadA, descriptor: otherCLIDescriptor, availableMemoryBytes: availableForCodex, now: 10) == nil, "250 MB CLI head must not fit in 220 MB headroom")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: codexDescriptor, available: availableForCodex, now: 10) != nil, "200 MB codex head must fit in 220 MB headroom")

    // With 35 MiB left above floor, API-key (30 MiB) fits while codex (200 MiB) does not.
    let availableForAPI = floor + 3 * 350 * mib + 200 * mib + 35 * mib
    expect(policy.reserve(lead: leadA, descriptor: codexDescriptor, availableMemoryBytes: availableForAPI, now: 10) == nil, "200 MB codex head must not fit in 35 MB headroom")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: apiKeyDescriptor, available: availableForAPI, now: 10) != nil, "30 MB API-key head must fit in 35 MB headroom")
}

private func testReservationExpiry() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let floor = policy.memoryFloorBytesValue
    let leadA = UUID()
    let available = floor + 700 * mib

    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 100.0) != nil, "1st head at t=100 must be admitted")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 100.0) != nil, "2nd head at t=100 must be admitted")
    expect(policy.activeReservedBytes(at: 100.0) == 700 * mib, "activeReservedBytes at t=100 must be 700 MiB")
    expect(policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: available, now: 119.9) == nil, "3rd head at t=119.9 must still be blocked by recent reservations")
    expect(policy.activeReservedBytes(at: 119.9) == 700 * mib, "reservations must still be active at 19.9s")

    // At t=120.0 (20 s elapsed), earlier reservations expire.
    expect(policy.activeReservedBytes(at: 120.0) == 0, "reservations must expire at 20.0s")
    let postSettleAvailable = floor + 400 * mib
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: postSettleAvailable, now: 120.0) != nil, "3rd head must be admitted once 20s reservations expire")
    expect(policy.activeReservedBytes(at: 120.0) == 350 * mib, "only the newly admitted head's reservation must be active at t=120")
}

private func testWarningAndCriticalPressure() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 36 * gib)
    let floor = policy.memoryFloorBytesValue
    let healthyAvailable = 9 * gib
    let plenty = 24 * gib
    let leadA = UUID()
    let leadB = UUID()
    let leadC = UUID()

    // Warning: governed purely by the memory floor, not capped at 2 heads per lead.
    // On a 36 GiB machine (12% floor ≈ 4.32 GiB), 9 GiB available leaves ample headroom for 3+ heads.
    expect(healthyAvailable > floor, "9 GiB available must exceed the 12% floor on 36 GiB RAM")
    policy.pressure = .warning
    let a1 = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: healthyAvailable, now: 10)
    expect(a1 != nil && policy.waitReason(forLead: leadA) == nil, "warning pressure with healthy memory must admit 1st head with nil waitReason")
    let a2 = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: healthyAvailable, now: 10)
    expect(a2 != nil && policy.waitReason(forLead: leadA) == nil, "warning pressure with healthy memory must admit 2nd head with nil waitReason")
    let a3 = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: healthyAvailable, now: 10)
    expect(a3 != nil && policy.waitReason(forLead: leadA) == nil, "warning pressure with healthy memory must admit 3rd head (not capped at 2) with nil waitReason")
    let a4 = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: healthyAvailable, now: 10)
    expect(a4 != nil && policy.waitReason(forLead: leadA) == nil, "warning pressure with healthy memory must admit 4th head with nil waitReason")
    expect(policy.activeCount(forLead: leadA) == 4, "leadA must have 4 running heads under warning pressure with healthy memory")

    let b1 = reserveAndBind(&policy, lead: leadB, descriptor: claudeDescriptor, available: healthyAvailable, now: 10)
    expect(b1 != nil && policy.waitReason(forLead: leadB) == nil, "warning pressure with healthy memory must admit head for leadB with nil waitReason")
    expect(policy.activeCount(forLead: leadB) == 1, "leadB must have 1 running head")
    expect(policy.snapshot().running == 5, "running heads must never be stopped under warning pressure")

    // Warning: once available memory drops below floor + recent + estimatedBytes, admission is denied with .memoryLimit.
    let recent = policy.activeReservedBytes(at: 10)
    let belowFloor = floor + recent + HydraAdmissionPolicy.claudeEstimateBytes - 1
    expect(
        policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: belowFloor, now: 10) == nil,
        "warning pressure must deny admission when available memory drops below floor + recent + estimatedBytes"
    )
    expect(
        policy.waitReason(forLead: leadA) == .memoryLimit,
        "warning pressure memory-floor denial must record .memoryLimit wait reason"
    )

    // Critical: admit only leads with no running head; leads with >= 1 running head are denied with .memoryLimit,
    // and running heads are never stopped.
    policy.pressure = .critical
    expect(
        policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: plenty, now: 11) == nil,
        "critical pressure must block lead with 4 running heads"
    )
    expect(
        policy.waitReason(forLead: leadA) == .memoryLimit,
        "critical pressure denial on leadA must record .memoryLimit wait reason"
    )
    expect(
        policy.reserve(lead: leadB, descriptor: claudeDescriptor, availableMemoryBytes: plenty, now: 11) == nil,
        "critical pressure must block lead with 1 running head"
    )
    expect(
        policy.waitReason(forLead: leadB) == .memoryLimit,
        "critical pressure denial on leadB must record .memoryLimit wait reason"
    )

    let c1 = reserveAndBind(&policy, lead: leadC, descriptor: claudeDescriptor, available: plenty, now: 11)
    expect(c1 != nil, "critical pressure must still admit 1 head for a lead with no running head")
    expect(policy.waitReason(forLead: leadC) == nil, "progress-guaranteed head under critical pressure must keep waitReason nil")
    expect(
        policy.reserve(lead: leadC, descriptor: claudeDescriptor, availableMemoryBytes: plenty, now: 11) == nil,
        "critical pressure must block leadC's 2nd head"
    )
    expect(
        policy.waitReason(forLead: leadC) == .memoryLimit,
        "critical pressure denial on leadC's 2nd head must record .memoryLimit wait reason"
    )
    expect(policy.snapshot().running == 6, "running heads must never be stopped under critical pressure")
}

private func testProgressGuaranteeAndHardCaps() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 32 * gib)
    policy.pressure = .critical

    // Even with zero available memory and critical pressure, a lead with 0 running heads gets 1 head.
    let leadA = UUID()
    let leadB = UUID()
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: 0, now: 50) != nil, "progress guarantee must admit 1st head for leadA despite 0 available memory and critical pressure")
    expect(policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: 0, now: 50) == nil, "progress guarantee must not admit 2nd head for leadA")
    expect(reserveAndBind(&policy, lead: leadB, descriptor: claudeDescriptor, available: 0, now: 50) != nil, "progress guarantee must admit 1st head for leadB")

    // Fill process-backed heads to hard cap (192).
    for _ in 2..<HydraAdmissionPolicy.maxProcessBackedHeads {
        let lead = UUID()
        expect(reserveAndBind(&policy, lead: lead, descriptor: otherCLIDescriptor, available: 0, now: 50) != nil, "process-backed head below 192 cap must be admitted for idle lead")
    }
    expect(policy.snapshot().processBackedActive == 192, "expected 192 active process-backed heads")

    // 193rd process-backed head must fail EVEN for a lead with 0 running heads (limited by rule a).
    let freshLead = UUID()
    expect(policy.reserve(lead: freshLead, descriptor: claudeDescriptor, availableMemoryBytes: 100 * gib, now: 50) == nil, "193rd process-backed head must be denied even for a lead with no running head")
    expect(policy.waitReason(forLead: freshLead) == .globalCap, "hitting the 192 process-backed cap must record .globalCap wait reason")
    policy.removeWaiter(lead: freshLead)
    expect(policy.waitReason(forLead: freshLead) == nil, "removeWaiter must clear waitReason for freshLead back to nil")

    // In-process cap (256) is independent of the 192 process-backed cap.
    for _ in 0..<HydraAdmissionPolicy.maxInProcessHeads {
        let lead = UUID()
        expect(reserveAndBind(&policy, lead: lead, descriptor: apiKeyDescriptor, available: 0, now: 50) != nil, "in-process head below 256 cap must be admitted for idle lead")
    }
    expect(policy.snapshot().inProcessActive == 256, "expected 256 active in-process heads")
    let freshInProcessLead = UUID()
    expect(policy.reserve(lead: freshInProcessLead, descriptor: apiKeyDescriptor, availableMemoryBytes: 100 * gib, now: 50) == nil, "257th in-process head must be denied even for a lead with no running head")
    expect(policy.waitReason(forLead: freshInProcessLead) == .globalCap, "hitting the 256 in-process cap must record .globalCap wait reason")
    policy.removeWaiter(lead: freshInProcessLead)
    expect(policy.waitReason(forLead: freshInProcessLead) == nil, "removeWaiter must clear waitReason for freshInProcessLead back to nil")
}

private func testRoundRobinFairnessSelectedFirst() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let leadA = UUID()
    let leadB = UUID()
    let leadC = UUID()

    // Deduplicated FIFO enqueue.
    policy.enqueue(lead: leadA)
    policy.enqueue(lead: leadB)
    policy.enqueue(lead: leadC)
    policy.enqueue(lead: leadA)
    expect(policy.waitingLeads == [leadA, leadB, leadC], "enqueue must be deduplicated FIFO")
    expect(policy.snapshot().peakWaitingLeads == 3, "peakWaitingLeads must be 3")

    // Selected lead comes first, followed by remaining FIFO order.
    expect(policy.pumpOrder(selectedLeadID: leadC) == [leadC, leadA, leadB], "selected lead must go first in pumpOrder")
    expect(policy.pumpOrder(selectedLeadID: nil) == [leadA, leadB, leadC], "nil selection must preserve FIFO order")

    // Simulate a pump pass with 1 head per wake and capacity for 5 heads while each lead wants 3.
    var remaining: [UUID: Int] = [leadA: 3, leadB: 3, leadC: 3]
    var admittedOrder: [UUID] = []
    let floor = policy.memoryFloorBytesValue
    let available = floor + 5 * 350 * mib

    // Give each lead 1 running head first so progress guarantee doesn't bypass the 5-slot budget.
    for lead in [leadA, leadB, leadC] {
        // Reserve at t=0 so these reservations expire by t=100.
        expect(reserveAndBind(&policy, lead: lead, descriptor: claudeDescriptor, available: 32 * gib, now: 0) != nil, "seed head must be admitted")
    }

    while !policy.waitingLeads.isEmpty {
        let order = policy.pumpOrder(selectedLeadID: leadC)
        var progressed = false
        for lead in order {
            guard (remaining[lead] ?? 0) > 0 else {
                policy.recordWakeOutcome(lead: lead, admitted: false, stillWaiting: false)
                continue
            }
            if reserveAndBind(&policy, lead: lead, descriptor: claudeDescriptor, available: available, now: 100) != nil {
                remaining[lead]! -= 1
                admittedOrder.append(lead)
                policy.recordWakeOutcome(lead: lead, admitted: true, stillWaiting: remaining[lead]! > 0)
                progressed = true
            } else {
                policy.recordWakeOutcome(lead: lead, admitted: false, stillWaiting: true)
            }
        }
        if !progressed { break }
    }

    expect(admittedOrder == [leadC, leadA, leadB, leadC, leadA], "pump must wake selected lead first and rotate round-robin (got \(admittedOrder.count) admissions)")

    // With no selected lead and 1 slot opening at a time, order rotates strictly FIFO round-robin.
    var rrPolicy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let rA = UUID()
    let rB = UUID()
    let rC = UUID()
    rrPolicy.enqueue(lead: rA)
    rrPolicy.enqueue(lead: rB)
    rrPolicy.enqueue(lead: rC)
    var wakes: [UUID] = []
    for _ in 0..<6 {
        let next = rrPolicy.pumpOrder(selectedLeadID: nil).first!
        wakes.append(next)
        rrPolicy.recordWakeOutcome(lead: next, admitted: true, stillWaiting: true)
    }
    expect(wakes == [rA, rB, rC, rA, rB, rC], "round-robin without selection must rotate strictly A, B, C, A, B, C")
}

private func testReleaseAndCancelWakeNextWaiter() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let floor = policy.memoryFloorBytesValue
    let available = floor + 2 * 350 * mib
    let leadA = UUID()
    let leadB = UUID()

    // Test cancel on unbound reservation frees slot and reservation immediately.
    let cancelledToken = policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: available, now: 10)
    expect(cancelledToken != nil, "initial reservation must succeed")
    expect(policy.snapshot().reserved == 1 && policy.snapshot().running == 0 && policy.snapshot().admitted == 1, "unbound reservation must count under reserved")
    expect(policy.cancel(token: cancelledToken!), "cancel must succeed for unbound reservation")
    expect(policy.snapshot().reserved == 0 && policy.snapshot().admitted == 0, "cancel must release reserved count and revert admitted count")

    // Fill the 2-head budget with 1 head on leadA and 1 head on leadB, then block leadB's 2nd head.
    let headA1 = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 10)
    let headB1 = reserveAndBind(&policy, lead: leadB, descriptor: claudeDescriptor, available: available, now: 10)
    expect(headA1 != nil && headB1 != nil, "both initial heads must be admitted")

    // Both leads now have 1 running head and 0 headroom above floor.
    expect(policy.reserve(lead: leadB, descriptor: claudeDescriptor, availableMemoryBytes: available, now: 10) == nil, "leadB's 2nd head must wait when budget is full")
    policy.enqueue(lead: leadB)
    expect(policy.snapshot().waitingLeads == 1, "leadB must be queued")

    // Releasing leadA's head frees capacity so pumping wakes leadB.
    expect(policy.release(head: headA1!), "release must return true for bound head")
    expect(!policy.release(head: headA1!), "duplicate release must return false")
    expect(policy.snapshot().running == 1, "running count must drop to 1 after release")

    let wokenLead = policy.pumpOrder(selectedLeadID: nil).first
    expect(wokenLead == leadB, "release must allow pump to wake leadB next")
    let headB2 = reserveAndBind(&policy, lead: leadB, descriptor: claudeDescriptor, available: available, now: 10)
    expect(headB2 != nil, "woken leadB must now succeed in reserving after release")
    policy.recordWakeOutcome(lead: leadB, admitted: true, stillWaiting: false)
    expect(policy.snapshot().waitingLeads == 0, "waitingLeads must return to 0 after leadB drains")
}

private func testReconcileDropsStaleTickets() {
    var policy = HydraAdmissionPolicy(physicalMemoryBytes: 16 * gib)
    let floor = policy.memoryFloorBytesValue
    let available = floor + 3 * 350 * mib
    let leadA = UUID()

    let liveHead = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 20)!
    let finishedHead = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 20)!
    let missingHead = reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 20)!

    expect(policy.reserve(lead: leadA, descriptor: claudeDescriptor, availableMemoryBytes: available, now: 20) == nil, "budget must be full before reconcile")

    let dropped = Set(policy.reconcile { headID in
        if headID == liveHead { return .running }
        if headID == finishedHead { return .notRunning }
        if headID == missingHead { return .missing }
        return .missing
    })

    expect(dropped == [finishedHead, missingHead], "reconcile must drop finished and missing heads while keeping live head")
    expect(policy.snapshot().running == 1, "running count must drop to 1 after reconcile")
    expect(policy.activeCount(forLead: leadA) == 1, "lead active count must drop to 1 after reconcile")
    expect(reserveAndBind(&policy, lead: leadA, descriptor: claudeDescriptor, available: available, now: 20) != nil, "reconcile must free capacity for subsequent admission")
}

private func expectedOpenFileTarget(hardLimit: rlim_t) -> rlim_t {
    var target = min(hardLimit, rlim_t(Darwin.OPEN_MAX))
    var maxFilesPerProc: CInt = 0
    var size = MemoryLayout<CInt>.size
    if sysctlbyname("kern.maxfilesperproc", &maxFilesPerProc, &size, nil, 0) == 0,
       maxFilesPerProc > 0 {
        target = min(target, rlim_t(maxFilesPerProc))
    }
    return target
}

private final class LockedLimitResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(before: rlim_t, after: rlim_t)] = []

    func append(_ value: (before: rlim_t, after: rlim_t)) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func all() -> [(before: rlim_t, after: rlim_t)] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private func testRaiseOpenFileLimitFrom256() {
    var initial = rlimit()
    expect(getrlimit(RLIMIT_NOFILE, &initial) == 0, "getrlimit(RLIMIT_NOFILE) must succeed")
    let expectedTarget = expectedOpenFileTarget(hardLimit: initial.rlim_max)
    expect(expectedTarget > 256, "expected open-file target (\(expectedTarget)) must exceed 256")

    var lowered = rlimit(rlim_cur: 256, rlim_max: initial.rlim_max)
    expect(setrlimit(RLIMIT_NOFILE, &lowered) == 0, "setrlimit to 256 must succeed in child process")

    var checkLow = rlimit()
    expect(getrlimit(RLIMIT_NOFILE, &checkLow) == 0 && checkLow.rlim_cur == 256, "soft limit must be 256 before raiseOpenFileLimit()")

    let raised = ProcessLimits.raiseOpenFileLimit()
    expect(raised.before == 256, "raiseOpenFileLimit() must report before == 256, got \(raised.before)")
    expect(raised.after == expectedTarget, "raiseOpenFileLimit() must raise soft limit to \(expectedTarget), got \(raised.after)")
    expect(raised.after > 256, "raiseOpenFileLimit() must lift soft limit above 256")

    var verified = rlimit()
    expect(getrlimit(RLIMIT_NOFILE, &verified) == 0 && verified.rlim_cur == expectedTarget, "kernel RLIMIT_NOFILE must equal raised limit \(expectedTarget)")

    // Repeated call must be idempotent and never lower.
    let repeated = ProcessLimits.raiseOpenFileLimit()
    expect(repeated.before == expectedTarget && repeated.after == expectedTarget, "repeated raiseOpenFileLimit() must keep limit unchanged")
}

private func testRaiseOpenFileLimitNeverLowersAndConcurrent() {
    var initial = rlimit()
    expect(getrlimit(RLIMIT_NOFILE, &initial) == 0, "getrlimit must succeed")
    let inherited = ProcessLimits.raiseOpenFileLimit()
    expect(inherited.after >= inherited.before, "raiseOpenFileLimit() must never lower inherited soft limit")

    // Test concurrent calls from multiple threads after dropping soft limit to 256.
    let expectedTarget = expectedOpenFileTarget(hardLimit: initial.rlim_max)
    if expectedTarget > 256 {
        var lowered = rlimit(rlim_cur: 256, rlim_max: initial.rlim_max)
        expect(setrlimit(RLIMIT_NOFILE, &lowered) == 0, "setrlimit to 256 must succeed for concurrency test")
        let results = LockedLimitResults()
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                results.append(ProcessLimits.raiseOpenFileLimit())
                group.leave()
            }
        }
        group.wait()
        let all = results.all()
        expect(all.count == 8, "all 8 concurrent calls must complete")
        for pair in all {
            expect(pair.after >= pair.before, "concurrent call must never lower limit")
            expect(pair.after == expectedTarget, "every concurrent call must end at expected target \(expectedTarget)")
        }
    }

    // Lower hard + soft limit to 512 (if allowed) and confirm raiseOpenFileLimit() neither fails nor lowers.
    let capped: rlim_t = min(initial.rlim_max, 512)
    var tight = rlimit(rlim_cur: capped, rlim_max: capped)
    expect(setrlimit(RLIMIT_NOFILE, &tight) == 0, "setrlimit to tight hard limit must succeed")
    let noLower = ProcessLimits.raiseOpenFileLimit()
    expect(noLower.before == capped && noLower.after == capped, "raiseOpenFileLimit() must never lower when soft == hard == \(capped)")
}

@main
enum AdmissionHarness {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--child-rlimit-256"] {
            testRaiseOpenFileLimitFrom256()
            print("OK: ProcessLimits.raiseOpenFileLimit() lifted 256 soft limit to target and stayed idempotent")
            return
        }
        if args == ["--child-rlimit-never-lowers"] {
            testRaiseOpenFileLimitNeverLowersAndConcurrent()
            print("OK: ProcessLimits.raiseOpenFileLimit() never lowers and is thread-safe")
            return
        }
        expect(args.isEmpty, "unexpected arguments: \(args)")
        testMemoryFloorAndProviderEstimates()
        testReservationExpiry()
        testWarningAndCriticalPressure()
        testProgressGuaranteeAndHardCaps()
        testRoundRobinFairnessSelectedFirst()
        testReleaseAndCancelWakeNextWaiter()
        testReconcileDropsStaleTickets()
        print("OK: HydraAdmissionPolicy passed all admission, expiry, pressure, progress, fairness, release, and reconcile checks")
    }
}
