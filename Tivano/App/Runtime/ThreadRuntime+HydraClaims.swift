import Foundation

extension ThreadRuntime {
    func v2OwnershipCheckout(_ delegation: HydraDelegation, app: AppModel, thread: ChatThread) -> String? {
        v2OwnershipCheckout(project: delegation.project, app: app, thread: thread)
    }

    func v2OwnershipCheckout(project: String?, app: AppModel, thread: ChatThread) -> String? {
        let leadCheckout = app.hydraCheckout(of: thread)
        guard let project, !project.trimmed.isEmpty else { return leadCheckout }
        let expanded = (project.trimmed as NSString).expandingTildeInPath
        if let target = app.projects.first(where: { $0.name.caseInsensitiveCompare(expanded) == .orderedSame }) {
            return target.id == thread.projectID ? (leadCheckout ?? target.path) : target.path
        }
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        guard let leadCheckout else { return nil }
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: leadCheckout, isDirectory: true)).standardizedFileURL.path
    }

    /// Resolves the base directory an existing head's owned `files` are relative to, in the
    /// same landing-checkout space new claims resolve into (never the head's temporary copy).
    func v2HeadOwnershipCheckout(_ head: ChatThread, app: AppModel, thread: ChatThread) -> String? {
        if let filesBase = head.hydra?.filesBase, !filesBase.trimmed.isEmpty {
            return filesBase
        }
        if let target = head.hydra?.targetCheckout, !target.trimmed.isEmpty {
            return target
        }
        if let pending = head.hydra?.pendingProjectReference, !pending.trimmed.isEmpty {
            return v2OwnershipCheckout(project: pending, app: app, thread: thread)
        }
        if head.projectID == thread.projectID {
            return app.hydraCheckout(of: thread)
        }
        if let projectID = head.projectID, let project = app.project(projectID) {
            return project.path
        }
        return app.hydraCheckout(of: thread)
    }

    static func v2HolderState(_ status: HydraHeadInfo.Status) -> HydraFileClaims.HolderState {
        switch status {
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        case .stopped: .stopped
        }
    }

    /// Collects existing head claims (running, finished, and queued) for `job` in the same
    /// canonical checkout space as new claims. Finished heads are included with non-holding
    /// states so continue entries can inherit their files without blocking new heads.
    func v2ExistingClaims(
        job: HydraJobRecord,
        team: [ChatThread],
        queued: [(delegation: HydraDelegation, continueHeadID: UUID?)],
        app: AppModel,
        thread: ChatThread
    ) -> [HydraFileClaims.ExistingClaim] {
        var claims: [HydraFileClaims.ExistingClaim] = []
        let filesByHeadID = Dictionary(job.heads.map { ($0.headID, $0.files) }, uniquingKeysWith: { _, latest in latest })
        let headsByID = Dictionary(team.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        for head in team {
            guard let info = head.hydra, info.kind == .tivano, info.jobID == job.id else { continue }
            claims.append(HydraFileClaims.ExistingClaim(
                headID: head.id,
                name: info.persona.name,
                checkout: v2HeadOwnershipCheckout(head, app: app, thread: thread),
                files: filesByHeadID[head.id] ?? [],
                state: Self.v2HolderState(info.status)
            ))
        }

        for item in queued {
            let delegation = item.delegation
            let name = delegation.continueHead ?? delegation.name ?? delegation.task
            let checkout: String?
            let files: [String]
            if let headID = item.continueHeadID {
                checkout = headsByID[headID].flatMap { v2HeadOwnershipCheckout($0, app: app, thread: thread) }
                    ?? v2OwnershipCheckout(delegation, app: app, thread: thread)
                files = delegation.filesGiven ? delegation.files : (delegation.files.isEmpty ? (filesByHeadID[headID] ?? []) : delegation.files)
            } else {
                checkout = v2OwnershipCheckout(delegation, app: app, thread: thread)
                files = delegation.files
            }
            claims.append(HydraFileClaims.ExistingClaim(
                headID: item.continueHeadID,
                name: name,
                checkout: checkout,
                files: files,
                state: .queued
            ))
        }

        return claims
    }

    /// Rewrites an absolute ownership path that resolves inside `checkout` to its
    /// checkout-relative form so downstream safety checks (`hydraOwnedPathIsSafe`) and
    /// briefs agree with claim admission. Relative and unresolvable paths stay as is.
    static func v2CheckoutRelativePath(_ file: String, checkout: String) -> String {
        let trimmed = file.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed as NSString).isAbsolutePath else { return file }
        guard let root = HydraFileClaims.resolvePath(".", checkout: checkout),
              let resolved = HydraFileClaims.resolvePath(trimmed, checkout: checkout) else {
            return file
        }
        if resolved == root { return "." }
        if root == "/" {
            let relative = resolved.drop(while: { $0 == "/" })
            return relative.isEmpty ? "." : String(relative)
        }
        if resolved.hasPrefix(root + "/") {
            return String(resolved.dropFirst(root.count + 1))
        }
        // Handle a case-insensitive volume where resolvePath accepted a differently cased prefix.
        if resolved.caseInsensitiveCompare(root) == .orderedSame {
            return "."
        }
        if let range = resolved.range(of: root + "/", options: [.anchored, .caseInsensitive]) {
            let relative = String(resolved[range.upperBound...])
            return relative.isEmpty ? "." : relative
        }
        return file
    }

    /// Validates admitted entries against each other and against running/queued heads of
    /// `job`, returning a lead-facing refusal message on invalid or overlapping paths.
    /// On success, continue entries with no explicit `files` inherit the continued head's
    /// current claim so `packet.team`, `hydraWaiting`, and the job record keep it.
    func v2ValidateAndInheritClaims(
        admitted: inout [(delegation: HydraDelegation, continueHeadID: UUID?, castID: UUID?, profile: HydraHeadProfile?)],
        queued: [(delegation: HydraDelegation, continueHeadID: UUID?)],
        team: [ChatThread],
        job: HydraJobRecord,
        app: AppModel,
        thread: ChatThread
    ) -> String? {
        let existing = v2ExistingClaims(job: job, team: team, queued: queued, app: app, thread: thread)
        let headsByID = Dictionary(team.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let candidates = admitted.map { operation -> HydraFileClaims.CandidateClaim in
            let delegation = operation.delegation
            let name = delegation.continueHead ?? delegation.name ?? delegation.task
            let checkout: String?
            if let headID = operation.continueHeadID, let head = headsByID[headID] {
                checkout = v2HeadOwnershipCheckout(head, app: app, thread: thread)
                    ?? v2OwnershipCheckout(delegation, app: app, thread: thread)
            } else {
                checkout = v2OwnershipCheckout(delegation, app: app, thread: thread)
            }
            return HydraFileClaims.CandidateClaim(
                name: name,
                continueHeadID: operation.continueHeadID,
                checkout: checkout,
                files: delegation.files,
                filesGiven: delegation.filesGiven
            )
        }
        let evaluation = HydraFileClaims.evaluate(candidates: candidates, existing: existing)
        guard evaluation.invalidPaths.isEmpty else {
            return "No heads went out. These ownership paths are empty, outside their target checkout, or have no resolvable checkout:\n"
                + evaluation.invalidPaths.joined(separator: "\n")
                + "\nTo work in a folder outside your checkout, set \"project\" to that folder's absolute path and list \"files\" relative to it."
        }
        guard evaluation.conflicts.isEmpty else {
            return HydraPrompts.v2OverlapRefusal(evaluation.conflicts)
        }
        for index in admitted.indices where admitted[index].continueHeadID != nil && !admitted[index].delegation.filesGiven {
            admitted[index].delegation.files = evaluation.resolvedFiles[index]
        }
        // Normalize admitted absolute paths to checkout-relative form so downstream checks
        // (`hydraOwnedPathIsSafe`, backups, briefs) accept every path admission accepted.
        for index in admitted.indices {
            guard let checkout = candidates[index].checkout
                ?? admitted[index].continueHeadID.flatMap({ id in existing.last { $0.headID == id }?.checkout }) else {
                continue
            }
            admitted[index].delegation.files = admitted[index].delegation.files.map {
                Self.v2CheckoutRelativePath($0, checkout: checkout)
            }
        }
        return nil
    }
}
