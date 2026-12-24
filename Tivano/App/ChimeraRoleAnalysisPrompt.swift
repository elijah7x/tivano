import Foundation

private struct ChimeraUsageKey: Hashable {
    let provider: String
    let model: String
    let effort: String
}

private struct ChimeraTelemetryBucket {
    var runs = 0
    var completed = 0
    var totalSeconds = 0.0
    var timedRuns = 0
    var continuedRuns = 0
    var continuationTrackedRuns = 0
}

private struct ChimeraLastPickKey: Hashable {
    let role: String
    let provider: String
    let model: String
    let effort: String
}

/// Builds the read-only 30-day Adaptive Roles analysis prompt that Settings › Hydra prefills into a new chat.
extension AppModel {

    func chimeraRoleAnalysisPrompt(now: Date = .now) -> String {
        let windowStart = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let recentChats = threads.filter { !$0.isHelper && $0.workspaceRef == nil && $0.updatedAt >= windowStart }

        var recentlyUsedModels: [ProviderKind: Set<String>] = [:]
        for chat in recentChats {
            if let modelID = chat.model?.trimmed.nilIfEmpty {
                recentlyUsedModels[chat.provider, default: []].insert(modelID)
            }
        }
        for preset in settings.chimeraPresets {
            if let pick = preset.pick, let modelID = pick.model?.trimmed.nilIfEmpty {
                recentlyUsedModels[pick.provider, default: []].insert(modelID)
            }
        }
        for thread in threads where thread.hydra != nil && thread.updatedAt >= windowStart {
            if let modelID = thread.model?.trimmed.nilIfEmpty {
                recentlyUsedModels[thread.provider, default: []].insert(modelID)
            }
        }

        let sections = [
            chimeraReadyProvidersSection(recentlyUsedModels: recentlyUsedModels),
            chimeraConversationMixSection(recentChats: recentChats),
            chimeraSubAgentTelemetrySection(windowStart: windowStart),
            chimeraRolesCatalogSection(),
        ]
        let digest = sections.joined(separator: "\n\n")
        let timestamp = now.formatted(date: .abbreviated, time: .shortened)
        let fence = String(repeating: "\u{0060}", count: 3)

        let template = Chrome.localized(
            "## Goal\nAnalyze my last 30 days of Tivano usage and sub-agent telemetry below, then recommend an Adaptive Roles setup tailored to my workflows. Read-only analysis: do not edit files, create commits, or run destructive commands.\n\n## 30-day usage digest (%1$@)\n%2$@\n\n## Instructions\n1. Summarize 2-4 concise observations about my recent task habits and actual model completion or continuation patterns, replying in my preferred language.\n2. Recommend model and reasoning-effort assignments ordered from light to deep roles. Cover fitting core roles, optionally enable matching roles from the Role Library, and add 0-2 tailored custom roles (each with a concise, routable prompt of at most 200 characters) only if clear recurring workflows are missing.\n3. Only use provider and model IDs listed in \"Ready providers & models on this Mac\" (or use null for provider to follow the lead model, and null for model or effort when using defaults). Only choose effort values supported by that model.\n4. End your reply with ONE fenced code block opening with %3$@chimera-roles and closing with %3$@ containing a valid JSON array (no comments or trailing commas):\n- Built-in or Role Library role: {\"builtin\": \"scout\", \"provider\": \"...\", \"model\": \"...\", \"effort\": \"...\", \"reason\": \"...\"}\n- Custom role: {\"name\": \"...\", \"prompt\": \"...\", \"provider\": \"...\", \"model\": \"...\", \"effort\": \"...\", \"reason\": \"...\"}\n\n## Do not\nDo not edit files, run destructive commands, or invent provider or model IDs not listed above."
        )
        return String(format: template, timestamp, digest, fence)
    }

    private func chimeraReadyProvidersSection(recentlyUsedModels: [ProviderKind: Set<String>]) -> String {
        var lines = ["### Ready providers & models on this Mac"]
        let ready = ProviderKind.alphabetical.filter {
            settings.isEnabled($0) && providers.status($0).isInstalled
        }
        guard !ready.isEmpty else {
            lines.append("- " + Chrome.localized("No ready providers detected."))
            return lines.joined(separator: "\n")
        }

        for provider in ready {
            let catalog = providers.models(for: provider)
            let header = "- \(provider.rawValue) (\(Self.chimeraSanitizedInline(provider.displayName, limit: 40))):"
            guard !catalog.isEmpty else {
                lines.append("\(header) default model only")
                continue
            }

            let shown = Self.selectedCatalogModels(
                from: catalog,
                recentlyUsed: recentlyUsedModels[provider] ?? [],
                limit: 12
            )
            let formattedModels = shown.map { option -> String in
                let id = Self.chimeraSanitizedInline(option.id, limit: 80)
                let shortName = Self.chimeraSanitizedInline(option.shortName, limit: 60)
                let efforts = option.efforts.isEmpty ? "-" : option.efforts.joined(separator: "/")
                if shortName.caseInsensitiveCompare(id) == .orderedSame {
                    return "\(id) (efforts: \(efforts))"
                }
                return "\(id) (\(shortName); efforts: \(efforts))"
            }
            var line = "\(header) \(formattedModels.joined(separator: ", "))"
            if catalog.count > shown.count {
                line += " (+\(catalog.count - shown.count) more)"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func chimeraConversationMixSection(recentChats: [ChatThread]) -> String {
        var lines = [
            "### 30-day conversation mix",
            "- Non-helper chats updated in the last 30 days: \(recentChats.count)",
        ]
        guard !recentChats.isEmpty else {
            lines.append("- " + Chrome.localized("No chats recorded in the last 30 days."))
            return lines.joined(separator: "\n")
        }

        var usageCounts: [ChimeraUsageKey: Int] = [:]
        var projectCounts: [String: Int] = [:]
        var standaloneCount = 0
        for chat in recentChats {
            let key = ChimeraUsageKey(
                provider: chat.provider.rawValue,
                model: chat.model?.trimmed.nilIfEmpty ?? "default",
                effort: chat.effort?.trimmed.nilIfEmpty ?? "default"
            )
            usageCounts[key, default: 0] += 1
            if let projectID = chat.projectID, let name = project(projectID)?.name.trimmed.nilIfEmpty {
                projectCounts[name, default: 0] += 1
            } else {
                standaloneCount += 1
            }
        }

        let sortedUsage = usageCounts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            if lhs.key.provider != rhs.key.provider { return lhs.key.provider < rhs.key.provider }
            if lhs.key.model != rhs.key.model { return lhs.key.model < rhs.key.model }
            return lhs.key.effort < rhs.key.effort
        }
        lines.append("")
        lines.append("| Provider | Model | Effort | Chats |")
        lines.append("|---|---|---|---|")
        for (key, count) in sortedUsage.prefix(16) {
            let cells = [
                key.provider,
                key.model,
                key.effort,
                String(count),
            ].map { Self.chimeraSanitizedTableCell($0, limit: 80) }
            lines.append("| \(cells.joined(separator: " | ")) |")
        }
        if sortedUsage.count > 16 {
            lines.append("- (+\(sortedUsage.count - 16) more provider/model combinations)")
        }

        let topProjects = projectCounts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending
        }
        var projectParts = topProjects.prefix(12).map {
            "\(Self.chimeraSanitizedInline($0.key, limit: 48)) (\($0.value))"
        }
        if standaloneCount > 0 {
            projectParts.append("\(Chrome.localized("Standalone")) (\(standaloneCount))")
        }
        if !projectParts.isEmpty {
            lines.append("")
            lines.append("- Top projects: \(projectParts.joined(separator: ", "))")
        }

        let titledChats = recentChats
            .filter {
                let title = $0.title.trimmed
                return !title.isEmpty && title != ChatThread.untitled
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(24)
        if !titledChats.isEmpty {
            lines.append("")
            lines.append("Recent chat titles (up to 24):")
            for chat in titledChats {
                let projectName = chat.projectID.flatMap { project($0)?.name.trimmed.nilIfEmpty }
                    ?? Chrome.localized("Standalone")
                let cleanProject = Self.chimeraSanitizedInline(projectName, limit: 48)
                let cleanTitle = Self.chimeraSanitizedInline(chat.title, limit: 100)
                lines.append("- [\(cleanProject)] \(cleanTitle)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func chimeraSubAgentTelemetrySection(windowStart: Date) -> String {
        var buckets: [ChimeraUsageKey: ChimeraTelemetryBucket] = [:]
        var recordedHeadIDs: Set<UUID> = []
        var totalJobs = 0
        var totalLeadEdits = 0
        var totalReviewFindings = 0
        var totalReviewedJobs = 0

        for thread in threads {
            for job in thread.hydraJobs {
                let activityDate = job.finishedAt ?? job.startedAt
                guard activityDate >= windowStart else { continue }
                totalJobs += 1
                totalLeadEdits += job.leadEditsAfterReports
                if let findings = job.reviewFindings {
                    totalReviewFindings += findings
                    totalReviewedJobs += 1
                }

                for head in job.heads {
                    recordedHeadIDs.insert(head.headID)
                    let provider = head.provider?.trimmed.nilIfEmpty
                        ?? job.headsProvider?.trimmed.nilIfEmpty
                        ?? job.leadProvider?.trimmed.nilIfEmpty
                        ?? "unknown"
                    let sameProviderAsJobHeads = head.provider == nil || head.provider == job.headsProvider
                    let model = head.model?.trimmed.nilIfEmpty
                        ?? (sameProviderAsJobHeads ? job.headsModel?.trimmed.nilIfEmpty : nil)
                        ?? "default"
                    let effort = head.effort?.trimmed.nilIfEmpty
                        ?? (sameProviderAsJobHeads ? job.headsEffort?.trimmed.nilIfEmpty : nil)
                        ?? "default"
                    let key = ChimeraUsageKey(provider: provider, model: model, effort: effort)

                    var bucket = buckets[key, default: ChimeraTelemetryBucket()]
                    bucket.runs += 1
                    if head.status == .completed { bucket.completed += 1 }
                    if let seconds = head.seconds, seconds >= 0, seconds.isFinite {
                        bucket.totalSeconds += seconds
                        bucket.timedRuns += 1
                    }
                    bucket.continuationTrackedRuns += 1
                    if head.continuations > 0 { bucket.continuedRuns += 1 }
                    buckets[key] = bucket
                }
            }
        }

        for thread in threads {
            guard let hydra = thread.hydra, !recordedHeadIDs.contains(thread.id) else { continue }
            let activityDate = hydra.executionFinishedAt ?? hydra.finishedAt ?? thread.updatedAt
            guard activityDate >= windowStart else { continue }
            let key = ChimeraUsageKey(
                provider: thread.provider.rawValue,
                model: thread.model?.trimmed.nilIfEmpty ?? "default",
                effort: thread.effort?.trimmed.nilIfEmpty ?? "default"
            )
            var bucket = buckets[key, default: ChimeraTelemetryBucket()]
            bucket.runs += 1
            if hydra.status == .completed { bucket.completed += 1 }
            let duration: TimeInterval?
            if let start = hydra.executionStartedAt, let end = hydra.executionFinishedAt, end >= start {
                duration = end.timeIntervalSince(start)
            } else if let end = hydra.finishedAt, end >= hydra.startedAt {
                duration = end.timeIntervalSince(hydra.startedAt)
            } else {
                duration = nil
            }
            if let duration, duration.isFinite {
                bucket.totalSeconds += duration
                bucket.timedRuns += 1
            }
            buckets[key] = bucket
        }

        var lines = ["### Sub-agent execution telemetry (last 30 days)"]
        if buckets.isEmpty {
            lines.append("- " + Chrome.localized("No sub-agent runs recorded in the last 30 days."))
        } else {
            let totalRuns = buckets.values.reduce(0) { $0 + $1.runs }
            let totalCompleted = buckets.values.reduce(0) { $0 + $1.completed }
            let totalContinued = buckets.values.reduce(0) { $0 + $1.continuedRuns }
            let reviewSummary = totalReviewedJobs > 0
                ? "\(totalReviewFindings) across \(totalReviewedJobs) reviewed jobs"
                : "none"
            lines.append(
                "- Job-level summary: \(totalJobs) jobs, \(totalRuns) head runs (\(totalCompleted) completed), \(totalContinued) continued runs (follow-ups or rework), \(totalLeadEdits) lead post-report edits across jobs, review findings: \(reviewSummary) (lead edits and review findings are job-level only, not attributed per model)."
            )
            lines.append("")
            lines.append("| Provider | Model | Effort | Runs | Completed | Avg sec | Continued (follow-up/rework) |")
            lines.append("|---|---|---|---|---|---|---|")

            let sortedBuckets = buckets.sorted { lhs, rhs in
                if lhs.value.runs != rhs.value.runs { return lhs.value.runs > rhs.value.runs }
                if lhs.value.completed != rhs.value.completed { return lhs.value.completed > rhs.value.completed }
                if lhs.key.provider != rhs.key.provider { return lhs.key.provider < rhs.key.provider }
                return lhs.key.model < rhs.key.model
            }
            for (key, bucket) in sortedBuckets.prefix(16) {
                let avgSeconds = bucket.timedRuns > 0
                    ? "\(Int((bucket.totalSeconds / Double(bucket.timedRuns)).rounded()))s"
                    : "-"
                let continued: String
                if bucket.continuationTrackedRuns > 0 {
                    let percent = Int((Double(bucket.continuedRuns) * 100.0 / Double(bucket.continuationTrackedRuns)).rounded())
                    continued = "\(bucket.continuedRuns)/\(bucket.continuationTrackedRuns) (\(percent)%)"
                } else {
                    continued = "-"
                }
                let cells = [
                    key.provider,
                    key.model,
                    key.effort,
                    String(bucket.runs),
                    String(bucket.completed),
                    avgSeconds,
                    continued,
                ].map { Self.chimeraSanitizedTableCell($0, limit: 80) }
                lines.append("| \(cells.joined(separator: " | ")) |")
            }
            if sortedBuckets.count > 16 {
                lines.append("- (+\(sortedBuckets.count - 16) more sub-agent model entries)")
            }
        }

        var pickCounts: [ChimeraLastPickKey: Int] = [:]
        for thread in threads where !thread.chimeraLastPicks.isEmpty {
            for (role, pick) in thread.chimeraLastPicks {
                let normalizedRole = role.trimmed.lowercased()
                guard !normalizedRole.isEmpty else { continue }
                let key = ChimeraLastPickKey(
                    role: normalizedRole,
                    provider: pick.provider.rawValue,
                    model: pick.model?.trimmed.nilIfEmpty ?? "default",
                    effort: pick.effort?.trimmed.nilIfEmpty ?? "default"
                )
                pickCounts[key, default: 0] += 1
            }
        }
        if !pickCounts.isEmpty {
            let sortedPicks = pickCounts.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                if lhs.key.role != rhs.key.role { return lhs.key.role < rhs.key.role }
                return lhs.key.provider < rhs.key.provider
            }
            lines.append("")
            lines.append("Recurring per-thread role picks (`chimeraLastPicks`):")
            for (key, count) in sortedPicks.prefix(16) {
                let role = Self.chimeraSanitizedInline(key.role, limit: 48)
                let model = Self.chimeraSanitizedInline(key.model, limit: 60)
                let effort = Self.chimeraSanitizedInline(key.effort, limit: 24)
                lines.append("- \(role) -> \(key.provider) / \(model) (effort: \(effort)) ×\(count)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func chimeraRolesCatalogSection() -> String {
        var lines = ["### Current Adaptive Roles & Role Library catalog"]

        let presets = ChimeraPreset.ordered(settings.chimeraPresets)
        lines.append("")
        lines.append("Current configured roles:")
        if presets.isEmpty {
            lines.append("- " + Chrome.localized("None configured yet."))
        } else {
            lines.append("| ID | Name | State | Assigned model | Prompt |")
            lines.append("|---|---|---|---|---|")
            for preset in presets {
                let id = preset.builtin?.rawValue ?? "custom"
                let name = preset.briefName.nilIfEmpty ?? "Unnamed"
                let state = preset.enabled ? "enabled" : "disabled"
                let pickLabel: String
                if let pick = preset.pick {
                    let model = pick.model?.trimmed.nilIfEmpty ?? "default"
                    let effort = pick.effort?.trimmed.nilIfEmpty ?? "default"
                    pickLabel = "\(pick.provider.rawValue) / \(model) (effort: \(effort))"
                } else {
                    pickLabel = "follow lead"
                }
                let cells = [
                    Self.chimeraSanitizedTableCell(id, limit: 32),
                    Self.chimeraSanitizedTableCell(name, limit: 48),
                    state,
                    Self.chimeraSanitizedTableCell(pickLabel, limit: 80),
                    Self.chimeraSanitizedTableCell(preset.effectivePrompt, limit: 200),
                ]
                lines.append("| \(cells.joined(separator: " | ")) |")
            }
        }

        lines.append("")
        lines.append("Core built-in roles (8, light to deep):")
        lines.append("| builtin | Difficulty | Title | Default prompt |")
        lines.append("|---|---|---|---|")
        for role in ChimeraBuiltin.defaultCoreCases {
            let cells = [
                role.rawValue,
                role.difficulty.shortTitle,
                role.title,
                role.defaultPrompt,
            ].map { Self.chimeraSanitizedTableCell($0, limit: 200) }
            lines.append("| \(cells.joined(separator: " | ")) |")
        }

        lines.append("")
        lines.append("Role Library (8 optional built-in roles):")
        lines.append("| builtin | Category | Difficulty | Title | Default prompt |")
        lines.append("|---|---|---|---|---|")
        for role in ChimeraBuiltin.libraryCases {
            let cells = [
                role.rawValue,
                role.libraryCategory?.title ?? "-",
                role.difficulty.shortTitle,
                role.title,
                role.defaultPrompt,
            ].map { Self.chimeraSanitizedTableCell($0, limit: 200) }
            lines.append("| \(cells.joined(separator: " | ")) |")
        }

        return lines.joined(separator: "\n")
    }

    private static func selectedCatalogModels(
        from catalog: [ModelOption],
        recentlyUsed: Set<String>,
        limit: Int
    ) -> [ModelOption] {
        guard catalog.count > limit else { return catalog }
        var seen: Set<String> = []
        var picked: [ModelOption] = []
        func append(_ options: [ModelOption]) {
            for option in options {
                guard picked.count < limit else { break }
                if seen.insert(option.id).inserted {
                    picked.append(option)
                }
            }
        }
        append(catalog.filter(\.isDefault))
        append(catalog.filter { recentlyUsed.contains($0.id) })
        append(catalog)
        return picked
    }

    private static func chimeraSanitizedInline(_ value: String, limit: Int) -> String {
        let collapsed = value
            .replacingOccurrences(of: String(repeating: "\u{0060}", count: 3), with: "'''")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(max(0, limit - 1))) + "…"
    }

    private static func chimeraSanitizedTableCell(_ value: String, limit: Int) -> String {
        chimeraSanitizedInline(value, limit: limit)
            .replacingOccurrences(of: "|", with: "/")
    }
}
