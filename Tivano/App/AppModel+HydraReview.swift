import Foundation

// Hydra 2.0: the independent, read-only review of a job's diff before it is
// merged. See docs/hydra2.md §6.
extension AppModel {
    enum HydraReviewOutcome { case started, pending, skipped }

    /// Reviews the job once, keeping it open until findings reach an idle lead.
    func reviewHydraJob(of leadID: UUID, jobID: UUID) async -> HydraReviewOutcome {
        guard let lead = thread(leadID),
              let job = lead.hydraJobs.first(where: { $0.id == jobID }),
              job.reviewEngine == nil, job.reviewSkipped == nil else { return .skipped }
        func skip(_ reason: String) -> HydraReviewOutcome {
            updateHydraJob(jobID, of: leadID) { $0.reviewSkipped = reason }
            return .skipped
        }
        guard settings.hydraReviewEnabled else { return skip("independent review is off") }
        guard let checkoutPath = lead.worktreePath ?? project(lead.projectID)?.path else {
            return skip("not applicable: no checkout")
        }
        let checkout = URL(fileURLWithPath: checkoutPath, isDirectory: true)
        let runtime = runtime(for: leadID)
        // Claimed before the first wait and given back on every way out: a second settle (a
        // background task ending, a turn finishing) that comes while this one reads the checkout,
        // before `hydraReviewRunning` is set, finds the review taken rather than starting another.
        guard runtime.claimHydraReview() else { return .pending }
        defer { runtime.releaseHydraReviewClaim() }
        await runtime.ensureLoaded()
        guard existingRuntime(for: leadID) === runtime else { return .pending }
        guard runtime.phase == .idle, !runtime.isReverting else { return .pending }
        guard runtime.hydraReviewRunning == nil else { return .pending }
        let jobHeads = hydraHeads(of: leadID, jobID: jobID)
        var hasGitTarget = await Git(checkoutPath).isRepository()
        if !hasGitTarget {
            for head in jobHeads {
                if let target = head.hydra?.targetCheckout, await Git(target).isRepository() {
                    hasGitTarget = true
                    break
                }
            }
        }
        // The checkout reads waited: a replaced runtime no longer owns the lead, and a job
        // ended (stopped, Hydra turned off) or reviewed meanwhile has nothing left for this review.
        guard existingRuntime(for: leadID) === runtime else { return .pending }
        guard let stillOpen = openHydraJob(of: leadID), stillOpen.id == jobID, stillOpen.ending == nil,
              stillOpen.reviewEngine == nil, stillOpen.reviewSkipped == nil else { return .skipped }
        guard hasGitTarget else { return skip("not applicable: not a Git checkout") }
        guard let selected = hydraReviewEngine() else {
            return skip("no review model available")
        }
        runtime.hydraReviewRunning = selected.reviewer
        runtime.hydraReviewProvider = selected.provider
        updateTaskSleepPrevention()
        defer {
            runtime.hydraReviewRunning = nil
            runtime.hydraReviewProvider = nil
            updateTaskSleepPrevention()
        }

        var paths: [String: Set<String>] = [:]
        func collect(_ path: String, root: String) {
            let trimmed = path.trimmed
            let absolute = trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("://")
                ? trimmed : (root as NSString).appendingPathComponent(trimmed)
            if let relative = TouchedPaths.relative(absolute, root: root) {
                paths[root, default: []].insert(relative)
            }
        }
        for head in jobHeads {
            guard let info = head.hydra else { continue }
            let root = info.targetCheckout ?? checkoutPath
            if let landing = info.landing, landing.landed {
                for file in landing.files { collect(file.path, root: root) }
            }
            if !info.hasOwnCopy, info.landing == nil {
                let headRuntime = self.runtime(for: head.id)
                await headRuntime.ensureLoaded()
                for turn in headRuntime.turns {
                    for path in turn.touchedPaths ?? [] { collect(path, root: root) }
                }
            }
        }
        if let turnID = job.turnID, let start = runtime.turns.firstIndex(where: { $0.id == turnID }) {
            for turn in runtime.turns.suffix(from: start) {
                for path in turn.touchedPaths ?? [] { collect(path, root: checkoutPath) }
            }
        }
        var patch = ""
        var checkoutPatches: [(root: String, patch: String)] = []
        var skippedNonGitChanges = false
        for root in paths.keys.sorted() {
            let git = Git(root)
            guard await git.isRepository() else {
                skippedNonGitChanges = true
                continue
            }
            guard let current = try? await git.currentTree() else { return skip("review failed: git tree") }
            let base: String
            if let recorded = job.baseTrees?[root] {
                base = recorded
            } else {
                updateHydraJob(jobID, of: leadID) {
                    if $0.baseTrees == nil { $0.baseTrees = [:] }
                    $0.baseTrees?[root] = current
                }
                base = "HEAD"
            }
            let sortedPaths = (paths[root] ?? []).sorted()
            var checkoutPatch = ""
            var start = 0
            while start < sortedPaths.count {
                let chunk = Array(sortedPaths[start..<min(start + 400, sortedPaths.count)])
                // Both trees include untracked files, including those already present at job start.
                guard let diff = try? await git.run(["--literal-pathspecs", "diff", "--no-ext-diff", base, current, "--"] + chunk),
                      diff.succeeded else { return skip("review failed: git diff") }
                checkoutPatch += diff.output
                start += chunk.count
            }
            if !checkoutPatch.trimmed.isEmpty {
                patch += "# checkout: \(root)\n\(checkoutPatch)\n"
                checkoutPatches.append((root: root, patch: checkoutPatch))
            }
        }
        guard !patch.trimmed.isEmpty else {
            return skip(skippedNonGitChanges ? "not applicable: not a Git checkout" : "no changes")
        }

        let hasMultipleCheckouts = checkoutPatches.count > 1
        var slices: [ReviewDiffSlice] = []
        for entry in checkoutPatches {
            slices.append(contentsOf: Self.reviewDiffSlices(
                from: entry.patch,
                root: entry.root,
                prefixWithRoot: hasMultipleCheckouts
            ))
        }

        func closedReviewOutcome() -> HydraReviewOutcome? {
            guard existingRuntime(for: leadID) === runtime else { return .pending }
            guard let stillOpen = openHydraJob(of: leadID), stillOpen.id == jobID, stillOpen.ending == nil,
                  stillOpen.reviewEngine == nil, stillOpen.reviewSkipped == nil else { return .skipped }
            return nil
        }

        if let decisionRuntime = settings.activeDecisionRuntimeConfig, patch.count > 80_000, slices.count > 1 {
            let prioritized = await DecisionAssist.prioritizePatchForReview(
                runtime: decisionRuntime,
                request: job.request,
                slices: slices,
                maxChars: 80_000
            )
            if let closed = closedReviewOutcome() { return closed }
            if settings.activeDecisionRuntimeConfig != nil, !prioritized.patch.trimmed.isEmpty {
                patch = prioritized.patch
            }
        }
        if patch.count > 80_000 {
            let notice = "\n\n[Patch truncated to 80,000 characters.]"
            patch = String(patch.prefix(80_000 - notice.count)) + notice
        }

        var noteLines: [String] = []
        for head in jobHeads {
            guard let info = head.hydra,
                  let notes = info.reportNotes ?? job.heads.first(where: { $0.headID == head.id })?.notes else { continue }
            var fields: [String] = []
            if let deviations = notes.deviations { fields.append("Deviations \(deviations)") }
            if let unfinished = notes.unfinished { fields.append("Unfinished \(unfinished)") }
            if let uncertain = notes.uncertain { fields.append("Uncertain \(uncertain)") }
            if !fields.isEmpty { noteLines.append("\(info.persona.name): \(fields.joined(separator: " / "))") }
        }
        if let decisionRuntime = settings.activeDecisionRuntimeConfig {
            let auditFindings = await DecisionAssist.auditDiffSemanticInvariants(
                runtime: decisionRuntime,
                request: job.request,
                notes: noteLines.joined(separator: "\n"),
                patch: patch
            )
            if let closed = closedReviewOutcome() { return closed }
            if settings.activeDecisionRuntimeConfig != nil {
                for finding in auditFindings {
                    noteLines.append("Decision check: \(finding)")
                }
            }
        }
        let prompt = HydraPrompts.v2ReviewPrompt(request: job.request, notes: noteLines.joined(separator: "\n"), patch: patch)
        let findings: String
        let readableDirectories = paths.keys.sorted().map { URL(fileURLWithPath: $0, isDirectory: true) }
        switch await TextGeneration.review(
            prompt,
            engine: selected.engine,
            directory: checkout,
            readableDirectories: readableDirectories
        ) {
        case .success(let text): findings = text
        case .failure(let failure):
            return skip("review failed (\(selected.reviewer)): \(failure.description)")
        }
        guard openHydraJob(of: leadID)?.id == jobID, openHydraJob(of: leadID)?.ending == nil else { return .skipped }
        let findingCount = findings.components(separatedBy: .newlines).count {
            $0.range(of: #"^[\s\-*>#_]*Finding\s*\d"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        updateHydraJob(jobID, of: leadID) {
            $0.reviewEngine = selected.reviewer
            $0.reviewFindings = findingCount
        }
        guard findingCount > 0 else { return .skipped }
        let text = HydraPrompts.v2ReviewMessage(reviewer: selected.reviewer, findings: findings)
        // The review took minutes: the user may have sent the lead something meanwhile.
        // The findings wait for the lead's next settle rather than being dropped.
        guard runtime.phase == .idle, !runtime.isReverting else {
            updateHydraJob(jobID, of: leadID) { $0.pendingReview = text }
            return .pending
        }
        await runtime.sendHydraReview(text, jobID: jobID)
        return .started
    }

    private func hydraReviewEngine() -> (engine: TextGeneration.Engine, reviewer: String, provider: ProviderKind)? {
        for choice in [settings.hydraReviewFirst, settings.hydraReviewSecond] {
            let provider = choice.provider
            guard HydraReviewChoice.providers.contains(provider),
                  providers.status(provider).auth != .signedOut,
                  let executable = providers.executable(for: provider) else { continue }
            let environment = providers.environment(for: provider)
            let engine: TextGeneration.Engine
            let model: String?
            var effort = choice.effort
            switch provider {
            case .claude:
                model = choice.model
                engine = .claude(executable: executable, environment: environment, model: model, effort: choice.effort)
            case .codex:
                guard let resolvedModel = choice.model ?? providers.defaultModel(for: .codex)?.id else { continue }
                model = resolvedModel
                engine = .codex(executable: executable, environment: environment, model: resolvedModel, effort: choice.effort)
            // For these CLIs an unset review model means the CLI's own default, not the
            // model last used in a chat (which `defaultModel(for:)` prefers).
            case .grok:
                model = choice.model
                let wire = choice.model.map { grokWireSelection(model: $0, effort: choice.effort) } ?? (model: nil, effort: choice.effort)
                engine = .grok(executable: executable, environment: environment, model: wire.model, effort: wire.effort)
            case .pi:
                model = choice.model
                engine = .pi(executable: executable, environment: environment, model: model, effort: choice.effort)
            case .antigravity:
                let rawModel = choice.model
                let catalog = AntigravitySession.addingSeedRows(providers.models(for: .antigravity), seed: ProviderRegistry.antigravitySeed)
                let normalized = AntigravitySession.normalize(model: rawModel, effort: choice.effort, catalog: catalog)
                model = rawModel
                // Without a model, normalize sends no effort; the label must not claim one.
                if rawModel == nil { effort = nil }
                engine = .antigravity(executable: executable, environment: environment, model: normalized.model, effort: normalized.effort)
            default: continue
            }
            var reviewer = provider.displayName
            if let model { reviewer += " \(providers.model(model, for: provider)?.name ?? model)" }
            if let effort, !effort.isEmpty { reviewer += " · \(ModelOption.effortTitle(effort))" }
            return (engine, reviewer, provider)
        }
        return nil
    }

    private nonisolated static func reviewDiffSlices(
        from checkoutPatch: String,
        root: String,
        prefixWithRoot: Bool
    ) -> [ReviewDiffSlice] {
        var lines = checkoutPatch.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
        }
        if lines.last == "" { lines.removeLast() }

        var slices: [ReviewDiffSlice] = []
        var currentLines: [String] = []

        func flushCurrent() {
            guard !currentLines.isEmpty else { return }
            let block = currentLines.joined(separator: "\n")
            guard !block.trimmed.isEmpty else {
                currentLines.removeAll(keepingCapacity: true)
                return
            }
            let filePath = extractReviewDiffPath(from: currentLines)
            let resolvedPath: String
            if filePath.isEmpty {
                resolvedPath = root
            } else if prefixWithRoot {
                resolvedPath = (root as NSString).appendingPathComponent(filePath)
            } else {
                resolvedPath = filePath
            }
            var churn = 0
            for line in currentLines {
                if line.hasPrefix("+++") || line.hasPrefix("---") {
                    continue
                }
                if line.hasPrefix("+") || line.hasPrefix("-") {
                    churn += 1
                }
            }
            slices.append(
                ReviewDiffSlice(
                    path: resolvedPath,
                    diffText: "# checkout: \(root)\n\(block)",
                    churn: churn
                )
            )
            currentLines.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushCurrent()
                currentLines.append(line)
            } else if !currentLines.isEmpty {
                currentLines.append(line)
            }
        }
        flushCurrent()
        return slices
    }

    private nonisolated static func extractReviewDiffPath(from lines: [String]) -> String {
        var path = ""
        if let first = lines.first, first.hasPrefix("diff --git ") {
            let rest = first.dropFirst("diff --git ".count)
            if let range = rest.range(of: " \"b/", options: .backwards) {
                path = stripDiffPathPrefix(String(rest[range.lowerBound...]).trimmed)
            } else if let range = rest.range(of: " b/", options: .backwards) {
                path = stripDiffPathPrefix(String(rest[range.upperBound...]))
            } else {
                path = stripDiffPathPrefix(String(rest))
            }
        }
        for line in lines.dropFirst() {
            if line.hasPrefix("@@") { break }
            if line.hasPrefix("rename to ") {
                path = stripDiffPathPrefix(String(line.dropFirst("rename to ".count)))
            } else if line.hasPrefix("+++ "), line != "+++ /dev/null" {
                path = stripDiffPathPrefix(String(line.dropFirst(4)))
            } else if line.hasPrefix("--- "), path.isEmpty, line != "--- /dev/null" {
                path = stripDiffPathPrefix(String(line.dropFirst(4)))
            }
        }
        return path
    }

    private nonisolated static func stripDiffPathPrefix(_ raw: String) -> String {
        var value = raw.trimmed
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if value.hasPrefix("a/") || value.hasPrefix("b/") {
            value.removeFirst(2)
        }
        return value
    }
}
