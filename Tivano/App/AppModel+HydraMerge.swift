import AppKit
import Foundation
import CryptoKit

// With "Merge when the team is done" on, a Hydra lead's finished job lands by itself: the
// files the lead and its heads changed go out as a commit on a branch of their own, the
// branch is pushed, a merge request is opened and merged with the forge's CLI, and the
// checkout is brought up to date. The checkout never changes branch for any of it: the
// commit is built from a snapshot of the working tree, so nothing running in the checkout
// meanwhile is disturbed, and nothing uncommitted that is not the team's goes along.

/// A head whose work a merge takes, for the note the merge popover reads.
struct HydraMergeHead {
    var name: String
    var index: Int
    var task: String
    /// The head's files among the merge's, relative to the checkout.
    var files: [String]
}

/// What merging one project's share of a Hydra job came to.
private enum HydraProjectMerge {
    case merged
    case syncFailed
    case alreadyOnMain
    case nothing
    case failed
    /// Not now, and nothing to tell: the checkout is mid-rebase or mid-merge, or the lead
    /// took up work again while the files were gathered. The sweep picks the job up again.
    case deferred
}

@MainActor
private enum HydraMergeActivity {
    enum Phase { case resuming, queued, running, retry }
    struct Entry {
        let leadID: UUID?
        var jobID: UUID? = nil
        var phase: Phase
    }
    // Runtime eviction must not hide an async merge that still holds repository locks.
    static var owners: [ObjectIdentifier: [UUID: Entry]] = [:]
    struct Input: Equatable {
        var head: String
        let remote: String
        let target: String
        /// The working tree and a rebase or merge in progress: fixing files or aborting an
        /// operation without a commit is a change worth another try too.
        var tree: String?
        var operationInProgress = false
    }
    struct RetryBudget {
        let jobID: UUID?
        var retries = 0
        var failures = 0
        var exhausted = false
        var notified = false
        var inputs: [String: Input] = [:]
    }
    // Closing a job must not give its unmerged work a fresh recovery budget.
    static var retryBudgets: [ObjectIdentifier: [UUID: RetryBudget]] = [:]
}

@MainActor
private enum HydraMergeSweepMemo {
    // Leads that a completed recovery sweep loaded, evaluated, and found nothing to merge,
    // keyed by AppModel identity then lead ID to the lead's `updatedAt` at evaluation time.
    static var cleanUpdatedAt: [ObjectIdentifier: [UUID: Date]] = [:]
}

extension AppModel {
    /// One project's share of a job: the paths this merge takes, the turns and heads they
    /// settle, the paths that lie under no checkout, and the heads' files.
    typealias HydraWork = (paths: [String], turnIDs: [UUID], headIDs: [UUID], outside: [String], heads: [HydraMergeHead])

    /// Whether any chat's team work is on its way to the remote right now.
    var isAnyHydraMergeRunning: Bool {
        !(HydraMergeActivity.owners[ObjectIdentifier(self)] ?? [:]).isEmpty
    }

    func hasHydraMergePending(of leadID: UUID, jobID: UUID) -> Bool {
        HydraMergeActivity.owners[ObjectIdentifier(self)]?.values.contains {
            $0.leadID == leadID && $0.jobID == jobID
        } ?? false
    }

    private var hasActiveHydraMerge: Bool {
        HydraMergeActivity.owners[ObjectIdentifier(self)]?.values.contains { $0.phase == .running } ?? false
    }

    private func unregisterHydraMergeActivity(_ id: UUID) {
        let owner = ObjectIdentifier(self)
        HydraMergeActivity.owners[owner]?.removeValue(forKey: id)
        if HydraMergeActivity.owners[owner]?.isEmpty == true {
            HydraMergeActivity.owners.removeValue(forKey: owner)
        }
    }

    /// How long after its last message a lead is still one the auto-merge visits. It is
    /// the window `resumeHydraMerges` sweeps, and so also how long a head's claim on its
    /// files lives once the lead has gone quiet: a lead outside it never merges again,
    /// and a claim of its heads could only hold those files from every later merge.
    private static var hydraMergeWindow: TimeInterval { 3 * 24 * 3600 }

    private func hydraHasUnmergedLandedHead(_ leadID: UUID) -> Bool {
        hydraTeam(of: leadID).contains {
            $0.hydra.map { $0.mergedAt == nil && ($0.landing?.landed ?? false) } ?? false
        }
    }

    private func dropHydraMergeSweepMemo(for leadID: UUID) {
        let owner = ObjectIdentifier(self)
        HydraMergeSweepMemo.cleanUpdatedAt[owner]?.removeValue(forKey: leadID)
        if HydraMergeSweepMemo.cleanUpdatedAt[owner]?.isEmpty == true {
            HydraMergeSweepMemo.cleanUpdatedAt.removeValue(forKey: owner)
        }
    }

    private func pruneHydraMergeSweepMemo(keeping activeLeadIDs: Set<UUID>) {
        let owner = ObjectIdentifier(self)
        guard var memos = HydraMergeSweepMemo.cleanUpdatedAt[owner] else { return }
        memos = memos.filter { activeLeadIDs.contains($0.key) }
        if memos.isEmpty {
            HydraMergeSweepMemo.cleanUpdatedAt.removeValue(forKey: owner)
        } else {
            HydraMergeSweepMemo.cleanUpdatedAt[owner] = memos
        }
    }

    /// A complete, settled v2 ledger proves no lead turn remains for recovery, and a memo
    /// from a prior clean sweep proves an unchanged empty-ledger lead has nothing pending.
    /// Landed heads need their own mark: a turn's merge state is not evidence of a head's work.
    private func hydraRecoveryCanSkipHistoryLoad(_ lead: ChatThread) -> Bool {
        let jobs = lead.hydraJobs
        let allJobsSettled = !jobs.isEmpty && jobs.allSatisfy { job in
            !job.isOpen && job.ending == .completed
                && (job.merge == .merged || job.merge == .nothing)
        }
        return HydraMergeSweep.canSkipHistoryLoad(
            memoUpdatedAt: HydraMergeSweepMemo.cleanUpdatedAt[ObjectIdentifier(self)]?[lead.id],
            currentUpdatedAt: lead.updatedAt,
            hasUnmergedLandedHead: hydraHasUnmergedLandedHead(lead.id),
            ledgerIsEmpty: jobs.isEmpty,
            allJobsSettled: allJobsSettled
        )
    }

    /// Merges the last run left unfinished: a lead chat with the auto-merge on, no turn
    /// running, no head still out, and work of its own that never went out - a finished
    /// turn's files, or a head whose landing no merge has taken, which stands even when
    /// every turn reads as spent. The merge itself finds the files and lets a job that
    /// changed nothing be.
    func resumeHydraMerges() async {
        guard persistenceEnabled, settings.hydraAutoMerge else { return }
        let owner = ObjectIdentifier(self)
        guard HydraMergeActivity.owners[owner]?.values.contains(where: { $0.phase == .resuming }) != true else { return }
        let recoveryID = UUID()
        HydraMergeActivity.owners[owner, default: [:]][recoveryID] = .init(leadID: nil, phase: .resuming)
        defer { unregisterHydraMergeActivity(recoveryID) }
        let cutoff = Date.now.addingTimeInterval(-Self.hydraMergeWindow)
        let leads = threads.filter { !$0.isArchived && hydraIsOn($0) && $0.updatedAt > cutoff }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        pruneHydraMergeSweepMemo(keeping: Set(leads.map(\.id)))
        // Load every possible competitor before choosing the first winner. A settled v2
        // lead, or an unchanged empty-ledger lead a prior sweep found clean, has no work
        // or ordering claims in its history.
        for lead in leads where !hydraRecoveryCanSkipHistoryLoad(lead) {
            dropHydraMergeSweepMemo(for: lead.id)
            await runtime(for: lead.id).ensureLoaded()
            guard settings.hydraAutoMerge, !Task.isCancelled else { return }
        }
        var cleanLeads: [(id: UUID, updatedAt: Date)] = []
        for lead in leads {
            guard settings.hydraAutoMerge, !Task.isCancelled else { return }
            guard let currentLead = thread(lead.id), !currentLead.isArchived, hydraIsOn(currentLead) else { continue }
            guard openHydraJob(of: lead.id) == nil else { continue }
            if let last = currentLead.hydraJobs.last, let ending = last.ending, ending != .completed { continue }
            guard let runtime = existingRuntime(for: lead.id),
                  runtime.isReadyForHydraMerge, !runtime.isHydraMerging else { continue }
            // The job is finished, whatever its turns read: a lead whose report-review turn
            // was booked spent while its head's work never went out has no unmerged turn
            // left, and requiring one here stranded exactly that head. A head whose landing
            // no merge has taken yet is work of its own, and the test below counts it.
            let unmerged = runtime.hydraUnmergedTurns
            let finished = unmerged.filter { $0.status == .completed }
            // A chat with nothing of its own to show never merges: Hydra merely being
            // switched on is not work, and the checkout sweep would otherwise take whatever
            // else in that checkout had changed, another chat's files or the user's own.
            let hasOwnWork = finished.contains { !($0.touchedPaths ?? []).isEmpty }
                || hydraHasUnmergedLandedHead(lead.id)
            guard hasOwnWork else {
                if currentLead.hydraJobs.isEmpty,
                   !unmerged.contains(where: { !($0.touchedPaths ?? []).isEmpty }) {
                    cleanLeads.append((lead.id, currentLead.updatedAt))
                }
                continue
            }
            dropHydraMergeSweepMemo(for: lead.id)
            await autoMergeHydraWork(of: lead.id, recovering: true)
            guard settings.hydraAutoMerge, !Task.isCancelled else { return }
        }
        guard settings.hydraAutoMerge, !Task.isCancelled else { return }
        for entry in cleanLeads {
            guard let currentLead = thread(entry.id),
                  currentLead.updatedAt == entry.updatedAt,
                  currentLead.hydraJobs.isEmpty,
                  !hydraHasUnmergedLandedHead(entry.id) else { continue }
            HydraMergeSweepMemo.cleanUpdatedAt[owner, default: [:]][entry.id] = entry.updatedAt
        }
    }

    /// Lands a lead's finished work, when the setting says so. Runs once per finished job;
    /// what happened lands in the lead's timeline as a note from Hydra.
    func autoMergeHydraWork(of leadID: UUID, recovering: Bool = false, jobID: UUID? = nil) async {
        if let jobID {
            guard let job = openHydraJob(of: leadID), job.id == jobID, job.ending == nil else { return }
        }
        defer {
            if let jobID, let job = openHydraJob(of: leadID), job.id == jobID,
               job.ending == nil, job.merge == nil {
                scheduleHydraMergeRetry(of: leadID, jobID: jobID)
            }
        }
        guard persistenceEnabled, settings.hydraAutoMerge, let waiting = thread(leadID), hydraIsOn(waiting),
              let queued = existingRuntime(for: leadID), !queued.isHydraMerging, !queued.isHydraMergeQueued,
              queued.isReadyForHydraMerge else { return }
        if waiting.projectID == nil {
            guard let directory = try? executionDirectory(for: waiting),
                  !hydraExplicitCheckouts(of: leadID, besides: directory).isEmpty else {
                recordHydraJobMerge(.nothing, of: leadID, jobID: jobID)
                return
            }
        }
        guard await hydraMergeBudgetAllowsAttempt(of: leadID) else {
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        let owner = ObjectIdentifier(self)
        guard HydraMergeActivity.owners[owner]?.values.contains(where: { $0.leadID == leadID }) != true else { return }
        let activityID = UUID()
        HydraMergeActivity.owners[owner, default: [:]][activityID] = .init(leadID: leadID, jobID: jobID, phase: .queued)
        queued.isHydraMergeQueued = true
        defer {
            queued.isHydraMergeQueued = false
            unregisterHydraMergeActivity(activityID)
        }
        // One merge goes out at a time: several jobs finishing in the same moment would
        // otherwise snapshot shared files side by side. A job that finishes while another
        // merges waits its turn right here and goes the moment that one is done. It used
        // to step aside for the sweep five minutes later, and a chat that was plainly
        // finished sat there unmerged.
        if hasActiveHydraMerge {
            while hasActiveHydraMerge {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
        }
        // Everything is read again after the wait, and the flag below is set with no
        // suspension after this guard, so of several waiters exactly one goes.
        guard persistenceEnabled, settings.hydraAutoMerge, let lead = thread(leadID), hydraIsOn(lead),
              let ownCheckout = try? executionDirectory(for: lead),
              let runtime = existingRuntime(for: leadID), runtime === queued,
              !runtime.isHydraMerging, !hasActiveHydraMerge, !Task.isCancelled,
              runtime.isReadyForHydraMerge else { return }
        HydraMergeActivity.owners[owner]?[activityID]?.phase = .running
        queued.isHydraMergeQueued = false
        runtime.isHydraMerging = true
        runtime.hydraMergeStartedAt = .now
        runtime.hydraMergeNoteID = ThreadRuntime.newHydraMergeNoteID()
        runtime.hydraMergeStage = HydraMergeStage.gathering.words
        runtime.hydraMergeStep = .gathering
        defer {
            runtime.isHydraMerging = false
            runtime.hydraMergeStage = nil
            runtime.hydraMergeStep = nil
            runtime.hydraMergeStartedAt = nil
            runtime.hydraMergeNoteID = nil
        }
        // A head's work still going into the checkout finishes first: the snapshot the
        // commit is built from must hold the patch whole or not at all. Landings that have
        // not started yet wait for the merge instead (see `waitForSettledCheckout`).
        await runtime.hydraLanding?.value
        guard settings.hydraAutoMerge, !Task.isCancelled, existingRuntime(for: leadID) === runtime,
              runtime.isReadyForHydraMerge else { return }

        // What the team touched, and only that, so a sibling's uncommitted work in the
        // same checkout stays behind. The chat's own checkout goes first, then every
        // other sidebar project that holds touched files, one merge each; only paths
        // under no sidebar project at all stay out. What the records do not hold in one
        // of those other checkouts cannot be told apart from a sibling's work there and
        // stays behind without a word: none of it was this merge's to take.
        let project = project(lead.projectID)
        // A head sent to another checkout of this same project is its own merge. Its
        // files are not part of the lead checkout's group, and that group does not
        // fast-forward the project folder on the way past.
        let explicitGroups = hydraExplicitCheckouts(of: leadID, besides: ownCheckout)
        let explicitCheckouts = explicitGroups.map(\.checkout)
        let own: HydraWork
        var groups: [(project: Project, checkout: String, work: HydraWork, syncsProjectCheckout: Bool)] = []
        do {
            own = try await hydraWork(of: leadID, runtime: runtime, checkout: ownCheckout, git: Git(ownCheckout), projectID: project?.id, leadCheckout: ownCheckout, leadProjectID: lead.projectID, sweepsCheckout: true, otherCheckouts: explicitCheckouts)
            if let project { groups.append((project, ownCheckout, own, true)) }
            for extra in explicitGroups {
                let work = try await hydraWork(of: leadID, runtime: runtime, checkout: extra.checkout, git: Git(extra.checkout), projectID: extra.project.id, leadCheckout: ownCheckout, leadProjectID: lead.projectID, sweepsCheckout: false, otherCheckouts: explicitCheckouts)
                groups.append((extra.project, extra.checkout, work, false))
            }
            // An outside path belongs to the sidebar project with the longest path that
            // holds it, so nested checkouts resolve to the inner one. A path already covered
            // by an explicit checkout stays with that checkout's group.
            var owners: [String: Project] = [:]
            for path in own.outside where !explicitCheckouts.contains(where: { TouchedPaths.relative(path, root: $0) != nil }) {
                if let holder = projects.filter({ $0.id != project?.id && TouchedPaths.relative(path, root: $0.path) != nil }).max(by: { $0.path.count < $1.path.count }) {
                    owners[path] = holder
                }
            }
            for other in projects where other.id != project?.id && owners.values.contains(where: { $0.id == other.id }) {
                let work = try await hydraWork(of: leadID, runtime: runtime, checkout: other.path, git: Git(other.path), projectID: other.id, leadCheckout: ownCheckout, leadProjectID: lead.projectID, sweepsCheckout: false, otherCheckouts: explicitCheckouts)
                groups.append((other, other.path, work, true))
            }
        } catch {
            note(leadID, AppText.localized("Could not inspect the sub-agents' work."), error.localizedDescription, status: .failed)
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        // A head's scratch (a throwaway script in /tmp, a stray write into its own copy)
        // is nobody's project and not worth a word; only a real folder outside the
        // sidebar is something the user can act on.
        let stray = own.outside.filter { path in
            !Self.isScratchPath(path)
                && !projects.contains { TouchedPaths.relative(path, root: $0.path) != nil }
                && !explicitCheckouts.contains { TouchedPaths.relative(path, root: $0) != nil }
        }
        func strayBody(_ paths: [String]) -> String {
            let listed = paths.prefix(6).map { "`\($0)`" }.joined(separator: ", ")
            let shown = paths.count > 6 ? String(format: Chrome.localized("%@, and %d more"), listed, paths.count - 6) : listed
            guard paths.count > 1 else {
                return String(format: Chrome.localized("1 file was changed outside every project: %@. Add the folder that holds them to the sidebar and ask for the merge again."), shown)
            }
            return String(format: Chrome.localized("%d files were changed outside every project: %@. Add the folder that holds them to the sidebar and ask for the merge again."), paths.count, shown)
        }
        // Heads whose checkout had nothing to send are marked with the job, not ahead of
        // a checkout that still has files. A failed group returns before either mark.
        let everyHeadID = groups.flatMap(\.work.headIDs)
        var hasNonGitGroup = false
        for group in groups where !(await Git(group.checkout).isRepository()) {
            hasNonGitGroup = true
        }
        groups.removeAll { $0.work.paths.isEmpty }
        guard !groups.isEmpty else {
            // Recovery gathered no patch to write. Absence of local changes alone
            // does not prove that an interrupted merge reached the remote.
            if recovering, stray.isEmpty, !hasNonGitGroup { return }
            guard !stray.isEmpty else {
                guard project != nil else {
                    recordHydraJobMerge(.nothing, of: leadID, jobID: jobID)
                    return
                }
                // Nothing to send and nothing outside a project: whatever the turns
                // recorded is already on the branch, ignored, build output, or gone. Mark
                // it spent, or the merge note counts those files forever.
                runtime.markHydraMerged(own.turnIDs)
                let spentAt = Date.now
                for headID in everyHeadID { updateHydraHead(headID) { $0.mergedAt = spentAt } }
                if !hasNonGitGroup, runtime.hydraMerges.last?.outcome == .held {
                    recordHydraSettlement(leadID: leadID, runtime: runtime)
                }
                recordHydraJobMerge(.nothing, of: leadID, jobID: jobID)
                return
            }
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .stray, project: nil, label: nil, url: nil, files: stray.count, detail: strayBody(stray)))
            note(leadID, Chrome.localized("Auto-merge skipped: the sub-agents' files are outside every project."), strayBody(stray), status: .failed)
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        let several = groups.count > 1
        var outcomes: [HydraProjectMerge] = []
        for group in groups {
            outcomes.append(await mergeHydraProject(of: leadID, lead: lead, project: group.project, checkout: group.checkout, work: group.work, runtime: runtime, several: several, syncsProjectCheckout: group.syncsProjectCheckout, jobID: jobID))
        }
        if outcomes.contains(.failed) {
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        guard !outcomes.contains(.deferred) else { return }
        if recovering, !hasNonGitGroup, outcomes.allSatisfy({ $0 == .alreadyOnMain }) { return }
        // Another job that waited on this one, or was put off by it, goes now rather than
        // at the next sweep. Scheduled, so it starts once this merge has let go.
        Task { [weak self] in await self?.resumeHydraMerges() }
        // The work is on the default branch now, so these turns are spent: the next
        // job merges what comes after them and never this again.
        runtime.markHydraMerged(groups.flatMap { $0.work.turnIDs })
        let mergedAt = Date.now
        for headID in everyHeadID { updateHydraHead(headID) { $0.mergedAt = mergedAt } }
        if outcomes.contains(.syncFailed) {
            // The remote owns these turns now. Retain the local failure without
            // submitting the same work again on every recovery sweep.
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        // The projects' shares went out; only what no project holds stayed behind.
        if !stray.isEmpty {
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .stray, project: nil, label: nil, url: nil, files: stray.count, detail: strayBody(stray)))
            note(leadID, stray.count == 1
                ? Chrome.localized("Auto-merge left a file outside every project.")
                : String(format: Chrome.localized("Auto-merge left %d files outside every project."), stray.count), strayBody(stray))
        } else if !hasNonGitGroup, outcomes.allSatisfy({ $0 == .alreadyOnMain }) {
            recordHydraSettlement(leadID: leadID, runtime: runtime)
        }
        let outcome: HydraJobRecord.MergeOutcome = !stray.isEmpty ? .failed : outcomes.allSatisfy({ $0 == .alreadyOnMain || $0 == .nothing }) ? .nothing : .merged
        recordHydraJobMerge(outcome, of: leadID, jobID: jobID)
    }

    /// A path no sidebar project could ever hold: a head's copy of a checkout under the
    /// worktrees folder, the temporary folders a head drops a throwaway script into,
    /// `~/Library`, and the dot-folders under home where agents keep their own state
    /// (`~/.claude`, `~/.codex`, `~/.tivano`): a lead writing its memory files
    /// is not leaving work behind.
    private static func isScratchPath(_ path: String) -> Bool {
        let full = ((path as NSString).expandingTildeInPath as NSString).standardizingPath
        let home = (LoginEnvironment.homeDirectory as NSString).standardizingPath
        var roots = [Storage.worktreesDirectory.path, NSTemporaryDirectory(), "/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
        roots.append((home as NSString).appendingPathComponent("Library"))
        let underHome = home.hasSuffix("/") ? home : home + "/"
        if full.hasPrefix(underHome), full.dropFirst(underHome.count).first == "." { return true }
        // `standardizingPath` drops a leading `/private` only while the file still exists,
        // so a head's temp file deleted since it was written keeps its `/private/tmp`
        // form while the roots lose theirs: both spellings are tried.
        let spellings = full.hasPrefix("/private/") ? [full, String(full.dropFirst("/private".count))] : [full]
        return roots.contains { root in
            let root = (root as NSString).standardizingPath
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return spellings.contains { $0.hasPrefix(prefix) }
        }
    }

    /// Merges one project's share of a lead's finished work from its checkout: the guards
    /// for repository, remote and operation in progress; the conflict-marker check; the
    /// commit, branch, push, merge request and notes. The caller groups the projects and
    /// marks the turns and heads merged once every project went through.
    ///
    /// It says something only when the user has to act (a sign-in, conflict markers, a
    /// real conflict with the remote). Everything that clears by itself - a checkout mid-
    /// rebase, a commit landing while the work was prepared, a forge still checking the
    /// request - is retried quietly instead of posted.
    private func mergeHydraProject(of leadID: UUID, lead: ChatThread, project: Project, checkout: String, work: HydraWork, runtime: ThreadRuntime, several: Bool, syncsProjectCheckout: Bool, jobID: UUID?) async -> HydraProjectMerge {
        func stage(_ name: String) -> String { several ? "\(project.name): \(name)" : name }
        func title(_ name: String) -> String { several ? String(format: Chrome.localized("%@: %@"), project.name, name) : name }
        // The words carry the project's name with several projects, the step is the dot on the pill's track.
        func advance(_ step: HydraMergeStage) { runtime.hydraMergeStage = stage(step.words); runtime.hydraMergeStep = step }
        func fail(_ headline: String, _ body: String, label: String? = nil, url: URL? = nil, retryable: Bool = false) -> HydraProjectMerge {
            let detail = String(format: Chrome.localized("%@: %@"), title(headline), body)
            let owner = ObjectIdentifier(self)
            if retryable {
                HydraMergeActivity.retryBudgets[owner]?[leadID]?.failures += 1
                scheduleHydraMergeRetry(of: leadID, jobID: jobID)
            }
            let budget = HydraMergeActivity.retryBudgets[owner]?[leadID]
            let saysExhausted = retryable && budget?.exhausted == true
                && (budget?.failures ?? 0) > 0 && budget?.notified != true
            if saysExhausted {
                HydraMergeActivity.retryBudgets[owner]?[leadID]?.notified = true
                note(leadID, title(String(format: Chrome.localized("%@: %@"), Chrome.localized("Stopped"), headline)), body, status: .failed)
            }
            // The same failure again (the sweep retries every job it can) is not news.
            if let last = runtime.hydraMerges.last, last.outcome == .failed, last.detail == detail { return .failed }
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .failed, project: project.name, label: label, url: url, files: 0, detail: detail, retryable: retryable ? true : nil))
            if !retryable { note(leadID, title(headline), body, status: .failed) }
            return .failed
        }

        let git = Git(checkout)
        guard await git.isRepository() else { return .nothing }
        guard await git.hasCommits() else { return .failed }
        // Linked worktrees share refs. Serialize automatic merges across editions
        // using the common git directory, not a per-process queue or checkout path.
        guard let repoLease = try? await git.repositoryWriteLease() else {
            scheduleHydraMergeRetry(of: leadID, jobID: jobID)
            return .deferred
        }
        defer { withExtendedLifetime(repoLease) {} }
        guard let remote = await git.remoteURL() else {
            return fail(Chrome.localized("Auto-merge skipped: no remote."), Chrome.localized("The team's work is in the checkout; there is no origin to push it to."))
        }
        let target = await git.defaultBranch()
        if let head = try? await git.commitHash() {
            HydraMergeActivity.retryBudgets[ObjectIdentifier(self)]?[leadID]?.inputs[checkout] =
                .init(head: head, remote: remote, target: target,
                      tree: try? await git.currentTree(), operationInProgress: await git.hasOperationInProgress())
        }
        // Someone is rebasing or merging in this checkout: the work waits for them, quietly,
        // and looks again in a minute.
        guard !(await git.hasOperationInProgress()) else {
            scheduleHydraMergeRetry(of: leadID, jobID: jobID)
            return .deferred
        }

        let sorted = work.paths
        // A head's landing can leave conflict markers behind (see `Git.apply`), and a lead
        // told not to look at git status may answer without settling them. Those markers
        // must never reach the remote: the job stays in the checkout until they are gone.
        let conflicted = await Self.pathsWithConflictMarkers(sorted, in: checkout)
        guard conflicted.isEmpty else {
            let files = conflicted.map { "`\($0)`" }.joined(separator: ", ")
            let headline = conflicted.count == 1
                ? Chrome.localized("Auto-merge paused: conflict markers in a file.")
                : String(format: Chrome.localized("Auto-merge paused: conflict markers in %d files."), conflicted.count)
            let body = conflicted.count == 1
                ? String(format: Chrome.localized("%@ still holds conflict markers from a sub-agent's landing. Resolve them and the merge goes out by itself."), files)
                : String(format: Chrome.localized("%@ still hold conflict markers from a sub-agent's landing. Resolve them and the merge goes out by itself."), files)
            return fail(headline, body)
        }

        do {
            guard let status = await git.status() else { throw ShellError(AppText.localized("The checkout's Git status could not be read.")) }
            let current = status.branch
            // A spent branch is treated like the default branch: the job gets its own
            // branch on the remote, never on history the remote squashed away.
            let spent: Bool
            if let current, current != target {
                _ = try? await git.fetch()
                spent = await branchIsSpent(git, branch: current, target: target)
            } else {
                spent = false
            }
            let ownBranch = current == nil || current == target || spent
            let branch = ownBranch ? Self.hydraBranchName(for: lead, checkout: syncsProjectCheckout ? nil : checkout) : current!

            // A commit landing while the work is prepared (the user's, in a terminal) moves
            // HEAD under it. That is no reason to stop: the work is prepared again on top.
            var prepared: (head: String, commit: String, message: String, files: [DiffFile], sourceTree: String)?
            // The text engine writes the message from the patch; a retry with the same
            // patch reuses it rather than asking again.
            var described: (patch: String, message: String)?
            for _ in 0..<3 {
                let head = try await git.commitHash()
                advance(.committing)
                // On the default branch the work is built on the remote as it is now, so a
                // checkout that fell behind never sends a request that conflicts on the forge.
                var parent = head
                var tree: String?
                var sourceTree: String?
                if ownBranch, (try? await git.fetch()) != nil,
                   let remote = try? await git.commitHash(of: "origin/\(target)"), remote != head,
                   (spent ? true : await git.isAncestor(head, of: remote)) {
                    guard let rebased = try await git.captureTree(paths: sorted, onto: remote, from: head) else {
                        let headline = String(format: Chrome.localized("Auto-merge skipped: `%@` changed the same lines."), target)
                        let body = sorted.count == 1
                            ? String(format: Chrome.localized("The remote changed a file the team changed too, in the same places. The work is in the checkout: bring `%@` in (`git pull`), settle the overlap, and the merge goes out by itself."), target)
                            : String(format: Chrome.localized("The remote changed files the team changed too, in the same places. The work is in the checkout: bring `%@` in (`git pull`), settle the overlap, and the merge goes out by itself."), target)
                        return fail(headline, body)
                    }
                    parent = remote
                    tree = rebased.tree
                    sourceTree = rebased.sourceTree
                }
                let captured: String
                if let tree {
                    captured = tree
                } else {
                    captured = try await git.captureTree(paths: sorted)
                }
                // A lead can resume while gathering or capturing files: it has work under
                // way again, and this job goes out with it once it finishes.
                guard settings.hydraAutoMerge, !Task.isCancelled,
                      existingRuntime(for: leadID) === runtime,
                      runtime.isReadyForHydraMerge else { return .deferred }
                // Everything the team did is committed already: taken along by another chat's
                // merge from the same checkout, or committed by hand. The job is spent either
                // way, and there is nothing to tell: the work is where it was meant to go.
                if try await captured == git.treeHash(of: parent) {
                    // A retry after a failed merge request sends the branch again; the
                    // job's commit being on the branch does not mean it is on main.
                    if !ownBranch,
                       (try? await git.commitHash(of: "refs/tivano/sent/\(branch)")) == head,
                       (try? await git.commitHash(of: "refs/tivano/merged/\(branch)")) != head {
                        let base = await git.mergeBase(head, "origin/\(target)") ?? parent
                        let patch = try await git.diff(from: base, to: head)
                        let files = await Task.detached(priority: .utility) { DiffParser.parse(patch) }.value
                        prepared = (head, head, try await git.message(of: head), files, try await git.treeHash(of: head))
                        break
                    }
                    return .alreadyOnMain
                }

                let patch = try await git.diff(from: parent, to: captured)
                // A whole job's patch is big and parsing it counts every line: off the main
                // actor, so the chat stays live while the work goes out.
                let files = await Task.detached(priority: .utility) { DiffParser.parse(patch) }.value
                advance(.describing)
                let message: String
                if let described, described.patch == patch {
                    message = described.message
                } else {
                    message = await commitMessage(for: lead, files: files, patch: patch, directory: checkout)
                    described = (patch, message)
                }
                guard settings.hydraAutoMerge, !Task.isCancelled,
                      existingRuntime(for: leadID) === runtime,
                      runtime.isReadyForHydraMerge else { return .deferred }
                let commit = try await git.commitWork(captured, parent: parent, message: message)
                // Writing the branch to a commit prepared from `head` drops anything committed
                // since: HEAD is read again, and a checkout that moved is prepared again.
                guard try await git.commitHash() == head else { continue }
                prepared = (head, commit, message, files, sourceTree ?? captured)
                break
            }
            guard let prepared else {
                return fail(Chrome.localized("Auto-merge skipped: the checkout kept moving."), String(format: Chrome.localized("Commits kept landing on `%@` while the team's work was prepared. The work is in the checkout and goes out on the next try."), current ?? target), retryable: true)
            }
            let head = prepared.head
            let files = prepared.files
            let subject = TextCleanup.singleLine(prepared.message, limit: 72)

            guard settings.hydraAutoMerge, !Task.isCancelled,
                  existingRuntime(for: leadID) === runtime,
                  runtime.isReadyForHydraMerge else { return .deferred }
            if ownBranch {
                // The job's own branch: one per chat, rebuilt on each try, so a retry updates
                // the request it opened instead of opening another.
                try await git.updateRef("refs/heads/\(branch)", to: prepared.commit)
            } else if prepared.commit != head {
                try await git.synchronizeCheckout(from: head, sourceTree: prepared.sourceTree,
                                                  to: prepared.commit, branch: "refs/heads/\(branch)")
                // Our own commit is not new input that should replenish retries.
                HydraMergeActivity.retryBudgets[ObjectIdentifier(self)]?[leadID]?.inputs[checkout]?.head = prepared.commit
                try await git.updateRef("refs/tivano/sent/\(branch)", to: prepared.commit)
            }
            advance(.pushing)
            try await git.pushBranch(branch, force: ownBranch)

            let body = mergeRequestBody(for: lead, files: files, through: Set(work.turnIDs), runtime: runtime)
            advance(.opening)
            // The same refusal whichever call failed: the branch is out, the request is not.
            let requestFailed = String(format: Chrome.localized("Auto-merge pushed %@ but could not open a merge request."), branch)
            let requestStays = String(format: Chrome.localized("The work is in the checkout and on `%@`; the next try opens the request."), branch)
            let requestURL: URL?
            do {
                requestURL = try await hydraCreateMergeRequest(git: git, title: subject, body: body, source: branch, target: target)
            } catch GitError.cursorOriginSetup {
                return fail(requestFailed, GitError.cursorOriginSetup.localizedDescription)
            } catch let error as HydraMergeRequestError {
                if case .gitLabAuth = error {
                    return fail(requestFailed, error.localizedDescription)
                }
                return fail(requestFailed, "\(error.localizedDescription)\n\n\(requestStays)", retryable: true)
            } catch {
                return fail(requestFailed, "\(error.localizedDescription)\n\n\(requestStays)", retryable: true)
            }
            guard let url = requestURL,
                  let link = MergeRequestLink(url: url) else {
                return fail(requestFailed, Chrome.localized("The forge did not say where the request is. The next try opens it again."), retryable: true)
            }
            advance(.merging)
            let mergeFailed = String(format: Chrome.localized("Auto-merge opened %@ but could not merge it."), link.label)
            do {
                try await git.mergePullRequest(link)
            } catch GitError.cursorOriginSetup {
                return fail(mergeFailed, "\(url.absoluteString)\n\n\(GitError.cursorOriginSetup.localizedDescription)", label: link.label, url: url)
            } catch {
                let next = String(format: Chrome.localized("The next try brings the request up to date with `%@` and merges it."), target)
                return fail(mergeFailed, "\(url.absoluteString)\n\n\(error.localizedDescription)\n\n\(next)", label: link.label, url: url, retryable: true)
            }

            if !ownBranch {
                try? await git.updateRef("refs/tivano/merged/\(branch)", to: prepared.commit)
            }

            // The note's body is the merge's record, not prose the UI draws: `HydraMergeNote`
            // parses these lines (see `HydraMergePopover`) and the card re-renders them with
            // its own localized labels, so the format stays fixed English here.
            var lines = [url.absoluteString, "", Self.filesLine(files) + " landed on `\(target)` from `\(branch)`."]
            if !work.heads.isEmpty {
                lines.append("")
                lines.append("Heads")
                for head in work.heads {
                    if head.files.isEmpty {
                        lines.append("- \(head.name) (\(head.index)): \(head.task) — no files")
                    } else {
                        lines.append("- \(head.name) (\(head.index)): \(head.task) — \(head.files.count == 1 ? "1 file" : "\(head.files.count) files"): \(head.files.joined(separator: ", "))")
                    }
                }
            }
            // What the merge left out (files written outside the checkout, build output,
            // ignored or missing paths, a sibling chat's files) is not said: none of it
            // was this merge's to take, and every line about it read as if something
            // had gone wrong.
            if ownBranch || (syncsProjectCheckout && lead.worktreePath == nil) {
                advance(.syncing)
                do {
                    guard let current else { throw ShellError(AppText.localized("The checkout is detached; synchronize it manually.")) }
                    try await syncDefaultBranch(git, from: ownBranch ? head : prepared.commit,
                                                target: target, branch: "refs/heads/\(current)",
                                                sourceTree: prepared.sourceTree,
                                                headIsMerged: spent || !ownBranch)
                    if let synchronizedHead = try? await git.commitHash() {
                        HydraMergeActivity.retryBudgets[ObjectIdentifier(self)]?[leadID]?.inputs[checkout]?.head = synchronizedHead
                    }
                    // Parsed, not shown: the card reads this line as the checkout's own standing.
                    lines.append("The checkout is up to date.")
                } catch {
                    // The forge succeeded. Do not describe this as an unpushed job or
                    // automatically retry a patch that may already be partly applied.
                    _ = fail(AppText.localized("Merged sub-agent changes, but could not synchronize the checkout."),
                             "\(url.absoluteString)\n\n\(error.localizedDescription)", label: link.label, url: url)
                    return .syncFailed
                }
            } else if syncsProjectCheckout {
                // The lead worked in a worktree: the project's own checkout follows when it can.
                // An explicit checkout of the same repository does not fast-forward that folder.
                advance(.syncing)
                let main = Git(project.path)
                do {
                    guard let status = await main.status() else { throw ShellError(AppText.localized("The project checkout's Git status could not be read.")) }
                    if status.branch == target, try await main.dirtyPaths().isEmpty, !(await main.hasOperationInProgress()) {
                        try await main.pullFastForward()
                        lines.append("The project checkout is up to date.")
                    }
                } catch {
                    _ = fail(AppText.localized("Merged sub-agent changes, but could not synchronize the checkout."),
                             "\(url.absoluteString)\n\n\(error.localizedDescription)", label: link.label, url: url)
                    return .syncFailed
                }
            }
            runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .merged, project: project.name, label: link.label, url: url, files: files.count, detail: nil))
            note(leadID, title(String(format: Chrome.localized("Merged sub-agent changes in %@"), link.label)), lines.joined(separator: "\n"), merged: true)
            existingRuntime(for: leadID)?.noteDiffChanged()
            return .merged
        } catch {
            let next = Chrome.localized("The work is in the checkout; the next try sends it again.")
            return fail(Chrome.localized("Could not merge the sub-agents' work."), "\(error.localizedDescription)\n\n\(next)", retryable: true)
        }
    }

    private func hydraMergeBudgetAllowsAttempt(of leadID: UUID) async -> Bool {
        let owner = ObjectIdentifier(self)
        let jobID = thread(leadID)?.hydraJobs.last?.id
        guard let budget = HydraMergeActivity.retryBudgets[owner]?[leadID], budget.jobID == jobID else {
            HydraMergeActivity.retryBudgets[owner, default: [:]][leadID] = .init(jobID: jobID)
            return true
        }
        // Spent only on waiting (no merge reached the remote yet): the sweep's own pace is the cap.
        guard budget.exhausted, !budget.inputs.isEmpty else { return true }
        // An exhausted sweep only probes inputs; it never gathers a patch, fetches,
        // describes a commit or contacts the forge until something actually changes.
        for (checkout, previous) in budget.inputs {
            let git = Git(checkout)
            guard let head = try? await git.commitHash(), let remote = await git.remoteURL() else { continue }
            let input = HydraMergeActivity.Input(head: head, remote: remote, target: await git.defaultBranch(),
                                                 tree: try? await git.currentTree(), operationInProgress: await git.hasOperationInProgress())
            if input != previous {
                HydraMergeActivity.retryBudgets[owner, default: [:]][leadID] = .init(jobID: jobID)
                return true
            }
        }
        return false
    }

    /// A retry a minute after a failure that clears by itself, rather than at the sweep
    /// five minutes on: the forge finishing its checks, a remote that moved, a push that
    /// timed out. One is pending per chat at a time.
    private func scheduleHydraMergeRetry(of leadID: UUID, jobID: UUID? = nil) {
        let owner = ObjectIdentifier(self)
        if let jobID {
            guard let job = openHydraJob(of: leadID), job.id == jobID, job.ending == nil else { return }
        }
        guard HydraMergeActivity.owners[owner]?.values.contains(where: {
            $0.leadID == leadID && $0.phase == .retry
        }) != true else { return }
        guard let runtime = existingRuntime(for: leadID), !runtime.hasHydraMergeRetryPending else { return }
        // A retry asked for before any attempt (the lead not ready yet) opens the budget.
        let budget = HydraMergeActivity.retryBudgets[owner]?[leadID]
            ?? .init(jobID: thread(leadID)?.hydraJobs.last?.id)
        if HydraMergeActivity.retryBudgets[owner]?[leadID] == nil {
            HydraMergeActivity.retryBudgets[owner, default: [:]][leadID] = budget
        }
        guard !budget.exhausted, budget.retries < 3 else {
            HydraMergeActivity.retryBudgets[owner]?[leadID]?.exhausted = true
            recordHydraJobMerge(.failed, of: leadID, jobID: jobID)
            return
        }
        HydraMergeActivity.retryBudgets[owner]?[leadID]?.retries += 1
        runtime.hasHydraMergeRetryPending = true
        let retryID = UUID()
        HydraMergeActivity.owners[owner, default: [:]][retryID] = .init(leadID: leadID, jobID: jobID, phase: .retry)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self else { return }
            self.unregisterHydraMergeActivity(retryID)
            self.existingRuntime(for: leadID)?.hasHydraMergeRetryPending = false
            guard !Task.isCancelled else { return }
            await self.autoMergeHydraWork(of: leadID, jobID: jobID)
            if let jobID, self.openHydraJob(of: leadID)?.id == jobID {
                await self.settleHydraJob(of: leadID)
            }
        }
    }

    /// Opens the merge request for a Hydra branch. On GitLab this wraps `glab mr create`
    /// rather than calling `Git.createPullRequest` straight: glab answers a missing or
    /// expired token with `401 Unauthorized` next to a recovery file, which used to land in
    /// the timeline as-is. The token is checked with `glab auth status` first, a 401
    /// re-checks it (it may have been refreshed while the push ran) and otherwise tells
    /// the user how to sign in again, and any other failure that left a recovery file is
    /// retried once with `--recover` so its saved options are picked up. Squash and
    /// source-branch removal are explicit for GitLab team merges.
    private func hydraCreateMergeRequest(git: Git, title: String, body: String, source: String, target: String) async throws -> URL? {
        guard await git.forge() == .gitlab, LoginEnvironment.which("glab") != nil else {
            return try await git.createPullRequest(title: title, body: body, source: source, target: target)
        }
        let host = await git.remoteWebURL()?.host ?? "your GitLab host"
        // An explicit project keeps glab from resolving the wrong one; it names the same
        // origin remote glab would use on its own. Any credentials embedded in the remote
        // stay out of the arguments.
        var arguments = ["mr", "create", "--title", title, "--description", body, "--yes", "--squash-before-merge"]
        if var web = await git.remoteWebURL(), web.host != nil {
            if web.user != nil, var components = URLComponents(url: web, resolvingAgainstBaseURL: false) {
                components.user = nil
                components.password = nil
                if let stripped = components.url { web = stripped }
            }
            arguments += ["--repo", web.absoluteString]
        }
        arguments += ["--source-branch", source, "--target-branch", target]

        // No token on file means `mr create` can only fail with a 401: say how to sign in
        // instead of running into it.
        if let detail = await hydraGitLabAuthFailure(in: git.directory) {
            throw HydraMergeRequestError.gitLabAuth(host: host, branch: source, detail: detail)
        }

        var failure = try await Shell.run(tool: "glab", arguments, in: git.directory, timeout: 300)
        if failure.succeeded { return Self.hydraMergeRequestURL(from: failure) }
        // The chat's branch already has an open request from an earlier try: the push just
        // brought it up to date, so that request is the one to merge.
        if let existing = Git.existingRequestURL(in: failure, web: await git.remoteWebURL()) { return existing }
        if Self.isGitLabAuthFailure(failure) {
            // The token may have been refreshed while the push ran: check again before
            // giving up, and retry with the explicit options when it is good now.
            if await hydraGitLabAuthFailure(in: git.directory) == nil {
                let retry = try await Shell.run(tool: "glab", arguments, in: git.directory, timeout: 300)
                if retry.succeeded { return Self.hydraMergeRequestURL(from: retry) }
                failure = retry
            }
            if Self.isGitLabAuthFailure(failure) {
                throw HydraMergeRequestError.gitLabAuth(host: host, branch: source, detail: failure.failureMessage)
            }
        }
        // A failure that saved its options is retried once with `--recover`, which loads
        // them back from the recovery file.
        if Self.mentionsRecoverFile(failure) {
            let retry = try await Shell.run(tool: "glab", arguments + ["--recover"], in: git.directory, timeout: 300)
            if retry.succeeded { return Self.hydraMergeRequestURL(from: retry) }
            failure = retry
        }
        throw HydraMergeRequestError.creationFailed(failure.failureMessage)
    }

    /// The reason `glab auth status` gives for not being signed in, or nil when the token
    /// is good. Runs in the checkout so glab checks the host the merge goes to.
    private func hydraGitLabAuthFailure(in directory: URL) async -> String? {
        // A throw means glab itself could not run here; let the creation attempt surface
        // that. A non-zero exit is glab reporting it is not signed in.
        guard let status = try? await Shell.run(tool: "glab", ["auth", "status"], in: directory, timeout: 30) else { return nil }
        if status.succeeded { return nil }
        let message = status.failureMessage
        return message.isEmpty ? Chrome.localized("glab is not signed in to this GitLab host.") : message
    }

    /// Whether glab's output is an authentication refusal: the 401 the merge used to fail with.
    private static func isGitLabAuthFailure(_ result: ShellResult) -> Bool {
        let text = (result.output + "\n" + result.errorOutput).lowercased()
        return text.contains("401") || text.contains("unauthorized")
            || (text.contains("authentication") && (text.contains("failed") || text.contains("expired") || text.contains("invalid") || text.contains("required")))
    }

    /// Whether glab's output points at a recovery file its failed creation left behind.
    private static func mentionsRecoverFile(_ result: ShellResult) -> Bool {
        (result.output + "\n" + result.errorOutput).lowercased().contains("recover")
    }

    /// The merge request's page in glab's output, parsed the same way `Git` does.
    private static func hydraMergeRequestURL(from result: ShellResult) -> URL? {
        let text = result.output + "\n" + result.errorOutput
        let match = text.firstMatch(of: #/https://\S+/#)
        return match.flatMap { URL(string: String($0.output)) }
    }

    /// Explicit checkouts this lead's unfinished heads were sent to, other than the
    /// lead's own. Each one is merged on its own and does not fast-forward the project folder.
    private func hydraExplicitCheckouts(of leadID: UUID, besides checkout: String) -> [(project: Project, checkout: String)] {
        var seen: Set<String> = []
        var result: [(project: Project, checkout: String)] = []
        let base = HydraPaths.canonical(checkout)
        for head in hydraTeam(of: leadID) {
            guard let info = head.hydra, info.mergedAt == nil,
                  info.landing?.patchPath == nil, info.landing?.error == nil,
                  let target = info.targetCheckout, !target.isEmpty,
                  let project = project(head.projectID) else { continue }
            let canonical = HydraPaths.canonical(target)
            guard canonical != base, seen.insert(canonical).inserted else { continue }
            result.append((project, target))
        }
        return result
    }

    /// The checkout a head's landed paths are relative to. An explicit target wins.
    /// Otherwise a head in the lead's project landed in the lead's checkout, and a head
    /// sent to another project landed in that project's folder.
    private func hydraHeadLandingRoot(_ head: ChatThread, leadCheckout: String, leadProjectID: UUID?) -> String {
        if let target = head.hydra?.targetCheckout, !target.isEmpty { return target }
        if head.projectID == leadProjectID { return leadCheckout }
        return project(head.projectID)?.path ?? leadCheckout
    }

    /// The checkout a thread's recorded paths belong to. A head's copy is not that
    /// checkout: the copy is where it edited, and the work landed in the target.
    private func hydraRecordedCheckout(_ thread: ChatThread) -> String? {
        if let target = thread.hydra?.targetCheckout, !target.isEmpty { return target }
        if thread.isHydraHead, let parentID = thread.parentThreadID, let lead = self.thread(parentID) {
            if thread.projectID == lead.projectID {
                return try? executionDirectory(for: lead)
            }
            return project(thread.projectID)?.path
        }
        return try? executionDirectory(for: thread)
    }

    /// The files a lead's job changed, gathered three ways because no one way sees them
    /// all:
    ///
    /// - the turns of this job, meaning the ones no merge has taken yet, and the paths
    ///   they reported;
    /// - the heads that worked alongside those turns: what a Tivano-run head landed, and,
    ///   for a head the provider runs inside the lead's own session, the edits its own
    ///   timeline reported. A native head works in this very checkout and lands nothing,
    ///   so without its timeline its files are simply missing and the branch goes out
    ///   half-written;
    /// - and, where the first of those turns left a checkpoint, whatever else the checkout
    ///   holds that it did not then, less whatever was already uncommitted at the time.
    ///   That catches the edits no tool reported, a head writing through a shell say, and
    ///   costs nothing for a file whose content matches HEAD anyway.
    ///
    /// Paths outside the checkout are dropped rather than passed on: a lead writes to its
    /// own memory files, and `git add -A -- <path>` on one of those fails outright and
    /// takes the whole merge with it.
    private func hydraWork(of leadID: UUID, runtime: ThreadRuntime, checkout: String, git: Git, projectID: UUID?, leadCheckout: String, leadProjectID: UUID?, sweepsCheckout: Bool, otherCheckouts: [String] = []) async throws -> HydraWork {
        let turns = runtime.hydraUnmergedTurns
        // Turn paths are stored relative to the lead's checkout. Anchored there, they
        // match this pass only when this pass is that checkout, not a sibling worktree
        // that happens to contain the same relative path.
        var reported: [String] = turns.flatMap { $0.touchedPaths ?? [] }.map { path in
            let trimmed = path.trimmed
            guard !trimmed.isEmpty else { return "" }
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://") { return trimmed }
            return (leadCheckout as NSString).appendingPathComponent(trimmed)
        }
        // What this job's own tools and landings wrote, as opposed to what its turns saw
        // change on disk: a file another chat also claims goes out here only when this
        // job edited it itself.
        var edited: [String] = []
        // A head counts until a merge has taken its work (see `HydraHeadInfo.mergedAt`),
        // and only that explicit mark proves a merge took it: a lead turn's `hydraMerged`
        // flag is bookkeeping, and a turn falsely booked spent would let a timestamp
        // shortcut discard a head whose files were still in the checkout. A head from
        // before the mark existed that already went out settles below instead, where the
        // gathering finds its paths unchanged from HEAD.
        var headPaths: [(id: UUID, name: String, index: Int, task: String, paths: [String])] = []
        var copyPaths = Set<String>()
        for head in hydraTeam(of: leadID) {
            guard let info = head.hydra, info.mergedAt == nil,
                  info.landing?.patchPath == nil, info.landing?.error == nil else { continue }
            // The checkout the head's work landed in. An explicit target wins over the
            // project id, so two worktrees of one sidebar project stay apart. A path the
            // head's tools reported lies in its own copy of that checkout and stands for
            // the same path there; a landing path is relative to it already. Anchored at
            // that checkout, a path resolves against this pass's checkout or counts as
            // outside it. A path that belongs to another explicit checkout is left for
            // that pass, even when the folder sits inside this one.
            let headRoot = hydraHeadLandingRoot(head, leadCheckout: leadCheckout, leadProjectID: leadProjectID)
            let belongs = HydraPaths.same(headRoot, checkout)
            func anchored(_ path: String) -> String {
                let trimmed = path.trimmed
                guard !trimmed.isEmpty else { return "" }
                if let copy = head.worktreePath, let inCopy = TouchedPaths.relative(trimmed, root: copy) {
                    return (headRoot as NSString).appendingPathComponent(inCopy)
                }
                if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://") { return trimmed }
                return (headRoot as NSString).appendingPathComponent(trimmed)
            }
            func claim(_ path: String) {
                let absolute = anchored(path)
                guard !absolute.isEmpty else { return }
                if belongs {
                    reported.append(absolute)
                    edited.append(absolute)
                    return
                }
                guard TouchedPaths.relative(absolute, root: checkout) == nil,
                      !otherCheckouts.contains(where: { TouchedPaths.relative(absolute, root: $0) != nil }) else { return }
                reported.append(absolute)
                edited.append(absolute)
            }
            var own: [String] = []
            var seen = Set<String>()
            func collect(_ path: String) {
                guard belongs, !path.isEmpty, let relative = TouchedPaths.relative(anchored(path), root: checkout), seen.insert(relative).inserted else { return }
                own.append(relative)
            }
            for file in info.landing?.files ?? [] {
                claim(file.path)
                collect(file.path)
            }
            // A head's timeline runs to megabytes. One still open is read as it is; one
            // that has gone cold is decoded off the main actor rather than brought back
            // as a runtime, which would parse the whole history on the main thread for
            // every head of the team, one after another, while the chat sits frozen.
            let items: [TimelineItem]
            if let live = existingRuntime(for: head.id) {
                items = live.entries.map(\.item)
            } else {
                let headID = head.id
                guard let document = await Task.detached(priority: .utility, operation: { Storage.decodeDocument(headID) }).value else {
                    throw ShellError(String(format: AppText.localized("A sub-agent's history could not be read; its work was not settled: %@."), headID.uuidString))
                }
                items = document.items
            }
            for item in items {
                guard case .tool(let call) = item.content else { continue }
                for edit in call.edits {
                    claim(edit.path)
                    collect(edit.path)
                }
            }
            guard belongs else { continue }
            if head.worktreePath != nil { copyPaths.formUnion(own) }
            headPaths.append((head.id, HydraRoster.persona(at: info.index).name, info.index, TextCleanup.singleLine(info.task, limit: 120), own))
        }

        // The lead's own tool edits, from its timeline: a lead works in any sidebar project
        // too, and a path it wrote outside its checkout is that project's share of the merge.
        // Its turns' `touchedPaths` hold only what lies inside the checkout.
        let unmerged = Set(turns.map(\.id))
        for entry in runtime.entries where entry.item.turnID.map(unmerged.contains) == true {
            guard case .tool(let call) = entry.item.content else { continue }
            for edit in call.edits {
                let trimmed = edit.path.trimmed
                guard !trimmed.isEmpty else { continue }
                let path = trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://")
                    ? trimmed
                    : (leadCheckout as NSString).appendingPathComponent(trimmed)
                reported.append(path)
                edited.append(path)
            }
        }

        var paths = Set<String>()
        var outside = Set<String>()
        for path in reported where !path.isEmpty {
            let inOtherCheckout = otherCheckouts.contains { other in
                !HydraPaths.same(other, checkout)
                    && HydraPaths.canonical(other).count > HydraPaths.canonical(checkout).count
                    && TouchedPaths.relative(path, root: other) != nil
            }
            if !inOtherCheckout, let relative = TouchedPaths.relative(path, root: checkout) {
                paths.insert(relative)
            } else {
                outside.insert(path)
            }
        }

        // Files another chat's team put in this same checkout that no merge has taken
        // yet: that chat's merge carries them, never this one's. Without this, the
        // sweep below took a sibling's landed files along, and the sibling's own merge
        // then found nothing left and said nothing.
        //
        // Two sets come back. Every reservation keeps the sweep off a sibling's file this
        // merge has no record of. The blocking claims are the reservations that also hold
        // this job: a file only a finished, idle sibling job ranks behind this one owns is
        // settled by the ordering instead, and this job's own record of it may go out (see
        // `siblingOwnedPaths`).
        let needsGit = await git.isRepository()
        if !needsGit, FileManager.default.fileExists(atPath: git.directory.appendingPathComponent(".git").path) {
            throw ShellError(AppText.localized("The checkout's Git status could not be read."))
        }
        let siblingFiles = siblingOwnedPaths(in: checkout, projectID: projectID, excluding: leadID)
        let siblingClaims = Set(siblingFiles.reserved.keys)
        let blockingClaims = siblingFiles.blocking
        if sweepsCheckout, needsGit, await git.hasCommits(), let base = turns.first?.baseCheckpoint {
            let alreadyDirty = try await git.changedPaths(from: "HEAD", to: base)
            let now = try await git.captureTree()
            let changedSince = try await git.changedPaths(from: base, to: now)
            let theirs = Set(alreadyDirty)
            let fresh = changedSince.filter { !theirs.contains($0) }
            paths.formUnion(fresh.filter { relative in
                guard !siblingClaims.contains(relative) else { return false }
                let absolute = (checkout as NSString).appendingPathComponent(relative)
                return !otherCheckouts.contains { TouchedPaths.relative(absolute, root: $0) != nil }
            })
        }

        // Nothing waits on another chat. A file another chat also claims goes out with
        // this job when this job's own tools or heads wrote it: whole, the way the
        // checkout has it, and that chat's merge later finds it on the branch already.
        // One this job only saw change on disk while its turn ran (a turn's touched paths
        // are read off the checkout's diff) is the other chat's work, and goes out with
        // that chat's merge instead. This used to hold the whole job with a note that it
        // was waiting for another chat, and a finished chat could sit unmerged for good.
        let ownEdits = Set(edited.compactMap { TouchedPaths.relative($0, root: checkout) })
        paths.subtract(Set(blockingClaims.keys).subtracting(ownEdits))
        // Old rows can carry a sibling's write; a head's own copy remains its own evidence.
        CheckoutClaims.retainOwners(Set(threads.filter { !$0.isArchived }.map(\.id)), root: checkout)
        paths.subtract(CheckoutClaims.foreign(paths.subtracting(copyPaths), root: checkout, owner: leadID, since: .distantPast))
        let tracked: Set<String>
        if needsGit { tracked = try await git.trackedPaths(among: paths.sorted()) }
        else { tracked = [] }
        paths = paths.filter { tracked.contains($0) || !TouchedPaths.isBuildOutput($0) }
        if needsGit { paths.subtract(try await git.ignoredPaths(among: paths.subtracting(tracked).sorted())) }
        let fileManager = FileManager.default
        let checkoutURL = URL(fileURLWithPath: checkout)
        let missing = Set(paths.filter { path in
            !fileManager.fileExists(atPath: checkoutURL.appendingPathComponent(path).path) && !tracked.contains(path)
        })
        paths.subtract(missing)
        let heads = headPaths.map { entry in
            HydraMergeHead(name: entry.name, index: entry.index, task: entry.task, files: entry.paths.filter { paths.contains($0) })
        }
        // What this merge settles: every turn and head of the job. A file left to another
        // chat goes out with that chat's merge, not this one's.
        return (paths.sorted(), turns.map(\.id), headPaths.map(\.id), outside.sorted(), heads)
    }

    /// Files another chat's team put or is still putting in this same checkout that no
    /// merge has taken yet, each mapped to the chat that holds it, split in two: every
    /// reservation, and the claims that hold this job outright. That chat's own merge
    /// carries them, never this one's, so the checkout sweep in `hydraWork` keeps every
    /// reservation out of a merge the same way.
    ///
    /// A claim holds - `blocking` - unless it is a file only a finished, idle, eligible
    /// competing job ranks behind this one owns (`hydraIsFinishedIdleEligible`,
    /// `hydraRanksAfter`): two finished jobs that recorded the same files used to hold
    /// each other for good, and nothing said so. One ordering by lead UUID settles which
    /// of them takes a contested file, so the earliest job keeps priority and every job
    /// reads the same order. Active work, a job that has not completed after an
    /// interruption, a failed head's partial work, and a pending landing keep their hold.
    ///
    /// A claim stands only while the chat that made it can still land its work
    /// (`canStillMerge`). A head left unmarked by an older merge - its lead merged again
    /// since, or the job is long over - used to go on claiming its files forever, and
    /// every chat that later touched one of them went out empty, without a word.
    private func siblingOwnedPaths(in checkout: String, projectID: UUID?, excluding leadID: UUID) -> (reserved: [String: String], blocking: [String: String]) {
        let team = Set(hydraTeam(of: leadID).map(\.id))
        var reserved: [String: String] = [:]
        var blocking: [String: String] = [:]
        func reserve(_ path: String, owner: String, blocks: Bool) {
            guard let relative = TouchedPaths.relative(path, root: checkout) else { return }
            reserved[relative] = owner
            if blocks { blocking[relative] = owner }
        }
        for other in threads where other.id != leadID && other.projectID == projectID && !team.contains(other.id) {
            // Same relative path in another worktree of this repository is that
            // worktree's claim, not this checkout's.
            guard let otherCheckout = hydraRecordedCheckout(other), HydraPaths.same(otherCheckout, checkout) else { continue }
            if other.isHydraHead {
                guard let info = other.hydra, info.mergedAt == nil else { continue }
                // A head still out has files coming whatever its lead is doing; a head
                // that has finished holds them only for a lead that can still land them.
                let parent = other.parentThreadID.flatMap { thread($0) }
                guard info.status == .running || parent.map(canStillMerge) == true else { continue }
                // A running head is active work and a stopped or failed one left partial
                // work behind: both hold whatever their lead is doing. Only a completed
                // head whose lead is a finished, idle, eligible competitor ranking behind
                // this job loses its hold to the ordering.
                let rankedOut = info.status == .completed
                    && parent.map { hydraRanksAfter($0, leadID) && hydraIsFinishedIdleEligible($0) } == true
                for file in info.landing?.files ?? [] {
                    reserve(file.path, owner: parent?.title ?? other.title, blocks: !rankedOut)
                }
            } else if let live = existingRuntime(for: other.id) {
                // A later completed turn finishes the resumed job, including its
                // earlier interrupted edits. Without one, readiness remains false
                // and those partial edits keep their hold.
                let rankedOut = hydraRanksAfter(other, leadID) && hydraIsFinishedIdleEligible(other)
                for turn in live.hydraUnmergedTurns where canStillMerge(other) || turn.status != .completed {
                    for path in turn.touchedPaths ?? [] {
                        reserve(path, owner: other.title, blocks: !rankedOut)
                    }
                }
            }
        }
        return (reserved, blocking)
    }

    /// Whether a lead is a finished job that can still land its own work and so takes part
    /// in the ordering between competing jobs: idle and not merging, every head in, no
    /// landing still being written, its last turn completed, and unmerged work that the
    /// resume sweep can still pick up. A stopped or failed head whose work was kept as a
    /// patch keeps the whole job out, so its partial files stay protected.
    private func hydraIsFinishedIdleEligible(_ lead: ChatThread) -> Bool {
        guard hydraIsOn(lead), let live = existingRuntime(for: lead.id) else { return false }
        guard live.isReadyForHydraMerge, !live.isHydraMerging,
              !hydraHasPendingLanding(lead.id) else { return false }
        return canStillMerge(lead)
    }

    /// Whether a head's work is still on its way into the checkout: files that have not
    /// gone in cleanly, which is how a stopped or failed head keeps its partial work as a
    /// patch. A head that changed nothing carries no files and no work to wait for.
    private func hydraHasPendingLanding(_ leadID: UUID) -> Bool {
        hydraTeam(of: leadID).contains { head in
            guard let info = head.hydra, info.mergedAt == nil, let landing = info.landing else { return false }
            return !landing.files.isEmpty && !landing.landed
        }
    }

    /// One stable total ordering across every project, by lead UUID: the earliest job
    /// keeps priority and every job reads the same order, so a contested file is never
    /// settled by a different winner than its neighbours.
    private func hydraRanksAfter(_ lead: ChatThread, _ other: UUID) -> Bool {
        lead.id.uuidString > other.uuidString
    }

    /// Active work keeps its claims regardless of age. Completed head landings stop
    /// reserving files when their idle lead is no longer eligible for recovery.
    private func canStillMerge(_ lead: ChatThread) -> Bool {
        let live = existingRuntime(for: lead.id)
        if let live, live.phase != .idle || live.isHydraMerging { return true }
        guard !lead.isArchived, hydraIsOn(lead),
              lead.updatedAt > Date.now.addingTimeInterval(-Self.hydraMergeWindow) else { return false }
        // Landed head work no merge has taken keeps the claim alive the same way an
        // unmerged turn does: this is the eligibility `resumeHydraMerges` uses.
        let landedHeadWork = hydraTeam(of: lead.id).contains { $0.hydra.map { $0.mergedAt == nil && ($0.landing?.landed ?? false) } ?? false }
        guard let live else { return lead.lastStatus == .completed }
        return live.turns.last?.status == .completed && (!live.hydraUnmergedTurns.isEmpty || landedHeadWork)
    }

    /// A non-default branch is spent when it holds nothing `origin/<target>` lacks.
    private func branchIsSpent(_ git: Git, branch: String, target: String) async -> Bool {
        do {
            let head = try await git.commitHash()
            if (try? await git.commitHash(of: "refs/tivano/merged/\(branch)")) == head { return true }
            guard let base = await git.mergeBase("HEAD", "origin/\(target)") else { return false }
            let own = try await git.changedPaths(from: base, to: "HEAD")
            if own.isEmpty { return true }
            let changed = Set(try await git.changedPaths(from: "HEAD", to: "origin/\(target)"))
            return !own.contains { changed.contains($0) }
        } catch {
            return false
        }
    }

    /// The caller already owns the repository lease. Preserve edits made since the
    /// source capture by applying its delta to the current checkout through Git.
    private func syncDefaultBranch(_ git: Git, from head: String, target: String, branch: String, sourceTree: String, headIsMerged: Bool = false) async throws {
        try await git.fetch()
        let remote = try await git.commitHash(of: "origin/\(target)")
        if !headIsMerged {
            guard await git.isAncestor(head, of: remote) else {
                throw ShellError(AppText.localized("The default branch diverged; the checkout was kept for manual synchronization."))
            }
        }
        try await git.synchronizeCheckout(from: head, sourceTree: sourceTree, to: remote, branch: branch)
    }

    /// The commit message: written by the text engine from the patch, like the commit
    /// sheet's, else the chat's title over the heads' tasks.
    private func commitMessage(for lead: ChatThread, files: [DiffFile], patch: String, directory: String) async -> String {
        if let engine = textEngine(preferring: lead.provider) {
            let summary = files.map { "\($0.change == .added ? "A" : ($0.change == .deleted ? "D" : "M")) \($0.path)" }.joined(separator: "\n")
            if let text = await TextGeneration.commitMessage(
                summary: summary,
                patch: patch,
                instructions: "",
                engine: engine,
                directory: URL(fileURLWithPath: directory)
            ), !text.isEmpty {
                return text
            }
        }
        var lines = [lead.title == ChatThread.untitled ? "Tivano: sub-agent changes" : lead.title, ""]
        for head in hydraTeam(of: lead.id) {
            guard let info = head.hydra, !info.task.isEmpty else { continue }
            lines.append("- \(info.persona.name): \(TextCleanup.singleLine(info.task, limit: 100))")
        }
        return lines.joined(separator: "\n").trimmed
    }

    /// The request's description: what the team did and how the lead summed it up.
    private func mergeRequestBody(for lead: ChatThread, files: [DiffFile], through: Set<UUID>, runtime: ThreadRuntime) -> String {
        var lines = ["Opened by Tivano after its sub-agents finished.", ""]
        let heads = hydraTeam(of: lead.id).compactMap(\.hydra).filter { !$0.task.isEmpty }
        if !heads.isEmpty {
            lines.append("## Sub-agents")
            for info in heads {
                var line = "- **\(info.persona.name)**: \(TextCleanup.singleLine(info.task, limit: 120))"
                if let landing = info.landing, !landing.files.isEmpty {
                    line += " (\(landing.files.count == 1 ? "1 file" : "\(landing.files.count) files"))"
                }
                lines.append(line)
            }
            lines.append("")
        }
        if let reply = runtime.entries.last(where: { $0.kind == .assistant && $0.item.turnID.map(through.contains) == true }).flatMap({ entry -> String? in
            guard case .assistant(let message) = entry.item.content else { return nil }
            return message.text.trimmed
        }), !reply.isEmpty {
            lines.append("## The lead's summary")
            lines.append(reply.count > 2_000 ? String(reply.prefix(2_000)) + "…" : reply)
            lines.append("")
        }
        lines.append("## Files")
        lines += files.map { "- `\($0.path)` (+\($0.additions) −\($0.deletions))" }
        return lines.joined(separator: "\n")
    }

    /// The chat's own branch: the same on every try, so a retry after a failed merge
    /// updates the request it opened. A fresh name per try opened a new request every
    /// five minutes for one job (ten of them, all conflicting, on September 22).
    private static func hydraBranchName(for lead: ChatThread, checkout: String? = nil) -> String {
        let title = lead.title == ChatThread.untitled ? "team" : lead.title
        var slug = title.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.count > 40 { slug = String(slug.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
        let suffix = String(lead.id.uuidString.lowercased().prefix(6))
        // Two checkouts of one repository share refs, so each extra group needs its own
        // retry-stable branch instead of reopening another group's merge request.
        let checkoutSuffix = checkout.map {
            let hash = SHA256.hash(data: Data(HydraPaths.canonical($0).utf8))
                .map { String(format: "%02x", $0) }.joined()
            return "-" + hash.prefix(8)
        } ?? ""
        return "hydra/\(slug.isEmpty ? "team" : slug)-\(suffix)\(checkoutSuffix)"
    }

    /// The files among `paths` that hold a three-way merge's conflict markers: a line that
    /// opens with `<<<<<<< ` and one that opens with `>>>>>>> `. Read off the main actor;
    /// a file that is gone (a deletion the team made) or too large to be source is skipped.
    private nonisolated static func pathsWithConflictMarkers(_ paths: [String], in checkout: String) async -> [String] {
        await Task.detached(priority: .utility) {
            let root = URL(fileURLWithPath: checkout)
            let opening = Data("\n<<<<<<< ".utf8)
            let closing = Data("\n>>>>>>> ".utf8)
            return paths.filter { path in
                let url = root.appendingPathComponent(path)
                guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 4_000_000,
                      let data = try? Data(contentsOf: url) else { return false }
                let body = Data([0x0A]) + data
                return body.range(of: opening) != nil && body.range(of: closing) != nil
            }
        }.value
    }

    private func recordHydraSettlement(leadID: UUID, runtime: ThreadRuntime) {
        guard hydraUnmergedFileCount(of: leadID) == 0 else { return }
        runtime.recordHydraMerge(HydraMergeRecord(at: .now, outcome: .settled, project: nil, label: nil, url: nil, files: 0, detail: nil))
        note(leadID, Chrome.localized("Already on main: nothing to merge."), Chrome.localized("Every change from this chat is on main already, taken along by an earlier merge request (this chat's or another's) or committed by hand. Nothing was sent and no new merge request was opened."))
    }

    private func recordHydraJobMerge(_ outcome: HydraJobRecord.MergeOutcome, of leadID: UUID, jobID: UUID?) {
        guard let jobID, let job = thread(leadID)?.hydraJobs.first(where: { $0.id == jobID }),
              job.isOpen, job.ending == nil else { return }
        if outcome == .failed,
           HydraMergeActivity.owners[ObjectIdentifier(self)]?.values.contains(where: {
               $0.leadID == leadID && $0.jobID == jobID && $0.phase == .retry
           }) == true { return }
        updateHydraJob(jobID, of: leadID) { $0.merge = outcome }
    }

    private static func filesLine(_ files: [DiffFile]) -> String {
        let additions = files.reduce(0) { $0 + $1.additions }
        let deletions = files.reduce(0) { $0 + $1.deletions }
        return "\(files.count == 1 ? "1 file" : "\(files.count) files") (+\(additions) −\(deletions))"
    }

    /// A note from Hydra in the lead's timeline, and word of it when the chat is out of view.
    ///
    /// The note's words are localized here, as they are written. Its row is found again by
    /// the id the merging pill was drawn with (see `ThreadRuntime.hydraMergeNotePrefix`), and
    /// whether the work reached the remote is kept on the runtime, so nothing reads the note's
    /// text back once it is stored.
    private func note(_ leadID: UUID, _ title: String, _ body: String, status: TurnStatus = .completed, merged: Bool = false) {
        // The note lands under the id the merging pill has been drawn with, so the timeline
        // keeps one row from the first stage to the outcome; the id is spent here, so a
        // second note in the same run would get one of its own.
        let runtime = existingRuntime(for: leadID)
        let id = runtime?.hydraMergeNoteID
        runtime?.hydraMergeNoteID = nil
        runtime?.hydraMergeSucceeded = merged
        runtime?.appendHydraNote(title + "\n" + body, id: id ?? ThreadRuntime.newHydraMergeNoteID())
        clearDeferredResult(leadID)
        updateThread(leadID) {
            $0.pendingResultTurnID = nil
            $0.unreadStatus = status
            $0.hasUnread = true
            $0.unreadRevision = UUID()
        }
        updateDockBadge()
        if let lead = thread(leadID) {
            notify(threadID: leadID, title: lead.displayTitle, body: title)
        }
    }
}

/// Why a Hydra merge request could not be opened on GitLab.
private enum HydraMergeRequestError: LocalizedError {
    /// glab is not signed in, or GitLab answered 401: the token is missing or expired.
    case gitLabAuth(host: String, branch: String, detail: String)
    /// glab failed for any other reason, recovery retry included.
    case creationFailed(String)

    var errorDescription: String? {
        switch self {
        case .gitLabAuth(let host, let branch, let detail):
            return String(format: Chrome.localized("GitLab refused the login (401 Unauthorized) for %@: the token glab signs in with is missing or expired.\n\n%@\n\nSign back in with `glab auth login --hostname %@` (or export a valid GITLAB_TOKEN), then ask for the merge again. The branch `%@` is already pushed, so the team's work is safe."), host, detail, host, branch)
        case .creationFailed(let message):
            return message
        }
    }
}
