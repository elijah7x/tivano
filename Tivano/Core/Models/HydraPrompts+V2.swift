import Foundation

// Hydra 2.0 prompt text for leads, heads and reviewers. See docs/hydra2.md.
extension HydraPrompts {
    /// What each tilt asks of the lead, in the policy. Field data (both Macs, Oct 2026)
    /// showed leads delegating about one agentic task in ten whatever the tilt, so each
    /// rule names the kinds of work that go out, not only the principle.
    static func v2TiltRule(_ tilt: HydraTilt) -> String {
        switch tilt {
        case .restrained:
            "Delegate the parts that would crowd your context or take long: an audit or sweep across many files, research across many sources, or several independent pieces that can run at once. Do the rest yourself."
        case .active:
            "Default to heads for any part you can brief on its own that would take you more than a few tool calls: research, an audit, a mechanical change, a clearly specified feature or fix, or several variants or modules built in parallel. Do a part yourself when it is short, or when you must judge it while reading."
        case .aggressive:
            "Heads are your default for nearly all work: brief every part you can describe on its own, investigations included, where heads gather and report while you decide. Do something yourself only when it is a quick answer or a one-step edit, or when it cannot be briefed without doing the reading yourself."
        }
    }

    /// The standing policy for a v2 lead (system prompt, or per-message preamble). Kept
    /// short on purpose: rules that only matter in some turns (refusals, reports) arrive
    /// with those turns instead of standing here.
    static func v2Policy(_ launch: HydraLaunch) -> String {
        if launch.isChimera { return ChimeraPrompts.policy(launch, disabledRoles: launch.chimeraDisabledRoles) }
        let team: String
        if let cap = launch.maxHeads, cap != launch.concurrencyTier.maxConcurrentHeads {
            team = "up to \(cap) helper agents"
        } else {
            switch launch.concurrencyTier {
            case .conservative:
                team = "up to 4 helper agents (1–4 at once; decide the smallest count the task needs)"
            case .relaxed:
                team = "up to 8 helper agents (decide the count yourself: fewer for small tasks, 4–8 in parallel when work splits cleanly)"
            case .unlimited:
                team = "helper agents (decide the parallel count yourself from how many genuinely independent parts the task has, with no fixed cap)"
            }
        }
        var heads = ""
        if !launch.headsMatchLead, let label = launch.headsLabel ?? launch.workerModel { heads += " Heads run on \(label)." }
        if let note = launch.headsNote?.trimmed, !note.isEmpty { heads += " They are good at: \(note)." }
        let others = launch.projects.dropFirst().map(\.name)
        let projects = others.isEmpty ? "" : " Other sidebar projects also accept their name in `\"project\"`: \(others.joined(separator: ", "))."
        return """
        [Hydra 2] You lead \(team) ("heads"). Before your first tool call on every user message, follow-ups such as "continue" included, decide which parts of the work go to heads. \(v2TiltRule(launch.tilt))\(heads) You keep judgement, cross-file design and integration, and revise the plan as reports arrive. An audit, review or sweep the user asks for is reading work heads can do: they read and report, you judge what they found.

        To delegate, end your reply with one block and stop:

        ```hydra
        [{"task": "short title", "prompt": "numbered steps naming files, symbols and exact changes", "files": ["paths/this/head/changes"]}]
        ```

        Every new-head entry needs `"files"`: the paths that head changes, or `[]` for a head that only reads and reports. No path may appear in two entries. Optional: `"name"`, `"project"`. Use only this block to delegate, never your own sub-agent tool, and never put three backticks inside a prompt. Tivano gives every head the user's request and the team's file split; resolve design choices in the brief and ask the head no questions. To send a finished head of this request back to its part, use an entry `{"continue": "<head name>", "prompt": "..."}`; heads of earlier requests cannot be sent back, so give their part to a new head. A user message while heads are out belongs to the same job.

        Without `"project"`, a head works in and lands changes in your checkout. To work elsewhere—a worktree, another repository or any folder, including non-Git folders—set `"project"` to its absolute path and list `"files"` relative to it. Non-Git folders, the home folder included, are changed in place without a copy or merge. Tivano backs up a head's listed files first and shows you their diff when it reports, so list exact files. A head that only reads may work in the home folder with "files": []. A head that writes there gets the narrowest folder containing its files. A head that needs other files stops and reports, and you send it back with "continue" if you agree. SSH hosts are not supported workplaces: do remote writes yourself; heads can only read or prepare.\(projects)

        Give each head every file its change needs, including callers, models and shared types. If one task produces an API another consumes, send the consumer after the producer lands, or give it the exact interface; do not batch dependent tasks without it. When a head must restore earlier content, name the base commit.

        Heads never build, run tests or verify; you run the narrowest required build or test yourself after they report. Read the files their reports flag first.
        """
    }

    /// In front of every user message of a v2 job, follow-ups included: the delegation
    /// decision, short enough to sit on every turn.
    static func v2DelegationRequest(_ launch: HydraLaunch) -> String {
        let (name, rule) = switch launch.tilt {
        case .restrained: ("restrained", "send heads only the parts that would crowd your context: audits, broad research, several parallel pieces")
        case .active: ("proactive", "send heads any part you can brief that would take more than a few tool calls; keep short work and work you must judge while reading")
        case .aggressive: ("aggressive", "send heads nearly everything you can brief; keep only quick answers, one-step edits and work you cannot brief")
        }
        if launch.isChimera {
            return "[Chimera, \(name)] Before you start, decide which parts go to heads: \(rule). Every new entry needs \"role\" and \"files\" ([] for read-only).\n\n---\n\n"
        }
        return "[Hydra 2, \(name)] Before you start, decide which parts go to heads: \(rule). Every new-head entry needs \"files\" ([] for read-only).\n\n---\n\n"
    }

    /// One-time notice prepended when sub-agents are turned off on a transcript that
    /// still carries earlier Hydra or Chimera delegation instructions.
    static let v2DisabledNotice = "[Hydra] Sub-agents are turned off for this chat. Ignore earlier Hydra or Chimera delegation instructions in this conversation, do not output a ```hydra or ```chimera block, and do the work yourself.\n\n---\n\n"

    /// Why a delegation block was refused when sub-agents are turned off for this chat.
    static let v2DisabledRefusal = """
    [Hydra] No heads went out: sub-agents are turned off for this chat.
    Do not output a ```hydra or ```chimera block. Complete the work yourself directly.
    """

    /// In front of a report message: team state and whether another round is available.
    static func v2ReportNote(team: String?, merge: String? = nil, canDelegate: Bool, remainingRounds: Int? = nil, stalledByIdleRounds: Bool = false, nearIdleStall: Bool = false, isChimera: Bool = false) -> String {
        var more: String
        if canDelegate {
            let fence = isChimera ? "```chimera" : "```hydra"
            more = "If the reports open up the next stage of the work, or a head failed, or a piece of the user's request is still undone, send heads out again for exactly that, with the same \(fence) block at the end of your reply; to rework the own part of a head of this request, prefer an entry with \"continue\": \"<head name>\" and the instruction in \"prompt\", which continues in its own session and copy."
            if let remaining = remainingRounds, remaining > 0, remaining <= HydraDelegationBudget.lowRemainingWarningThreshold {
                more += " (\(remaining == 1 ? "1 round of heads remains" : "\(remaining) rounds of heads remain") for this request; plan to wrap up.)"
            }
            if nearIdleStall {
                more += " (The last \(HydraDelegationBudget.maxIdleRounds - 1) rounds produced no file changes; one more round without file changes or lead edits/builds will close delegation for this request.)"
            }
        } else if stalledByIdleRounds {
            more = "Send out no more heads for this request: the last \(HydraDelegationBudget.maxIdleRounds) rounds produced no file changes, so whatever is left, do yourself."
        } else {
            more = "Send out no more heads for this request; whatever is left, do yourself."
        }
        return "[Hydra] Your heads reported back below." + (team.map { " " + $0 } ?? "") + (merge.map { " " + $0 } ?? "") + " " + more + "\n\n---\n\n"
    }

    /// How a v2 head works. No pacing rules: they were written for slower models and only
    /// make a capable head second-guess itself.
    static let v2HowToWork = """
    - Read what the task needs, then make the change. Do exactly this task: stop and report under Unfinished before changing any file you do not own, and never revert or reformat others' work.
    - Never build, test, lint or verify; the lead does that.
    - If something blocks you, stop and say so in your report instead of working around it.
    """

    /// A new v2 head's whole brief: the lead's entry, the handoff packet, the workplace,
    /// how to work and the three-line report format.
    static func v2HeadPrompt(persona: HydraPersona, delegation: HydraDelegation, workplace: Workplace, packet: HydraHandoffPacket, rolePrompt: String? = nil) -> String {
        let workplaceText = workplaceRules(workplace)
        let limit = HydraHandoffPacket.requestLimit
        let request = String(packet.request.prefix(limit))
        let truncation = packet.request.count > limit ? "\n\n[The user's request was truncated to the first \(limit) characters.]" : ""
        let attachments = packet.attachments.isEmpty ? "" : "\n\nAttachment paths:\n" + packet.attachments.map { "- \($0)" }.joined(separator: "\n")
        let team = packet.team.map { member in
            "- \(member.name)\(member.name == persona.name ? " (you)" : ""): \(member.task) (\(member.files.isEmpty ? "reads only" : "owns: " + member.files.joined(separator: ", ")))"
        }.joined(separator: "\n")
        let roleSection = rolePrompt?.trimmed.nilIfEmpty.map { "\n\n## Your role\n\($0)" } ?? ""
        return """
        You are \(persona.name), a Hydra head in Tivano: one of several helpers working in parallel for a lead agent. The lead delegated this task to you.\(roleSection)

        ## Your task: \(delegation.task)
        \(withoutVerificationSteps(delegation.prompt))

        ## Where you work
        \(workplaceText)

        ## How to work
        \(v2HowToWork)

        ## Context from Tivano
        The user's request, verbatim:
        \(request)\(truncation)\(attachments)

        Team:
        \(team)

        \(delegation.files.isEmpty ? "You change no files: read, investigate and report what you found." : "Change only files you own. Report any needed change to other files under Unfinished before changing them.")

        ## Your report
        Tivano already knows which files you changed; do not list them. Report the result in one or two sentences, then end with exactly these three lines, each `none` when empty:
        Deviations: ...
        Unfinished: ...
        Uncertain: ...
        """
    }

    /// What a finished head gets when the lead sends it back (`"continue"`).
    static func v2ContinuePrompt(
        delegation: HydraDelegation,
        packet: HydraHandoffPacket,
        workplace: Workplace? = nil,
        freshCopy: Bool = false,
        checkout: String? = nil,
        filesBase: String? = nil
    ) -> String {
        var sections: [String] = []
        switch workplace {
        case .ownCopy(let path):
            if freshCopy {
                var rule = workplaceRules(.ownCopy(path: path))
                if let checkout, let filesBase {
                    rule += "\n\nPaths in your file list and the team split are relative to \(filesBase). Your copy at \(path) corresponds to \(checkout): resolve each listed path against \(filesBase), then use its path relative to \(checkout) inside your copy. Change files only inside your copy."
                }
                sections.append(rule)
            } else {
                sections.append("You keep your own copy and files.")
            }
        case nil:
            sections.append("You keep your own copy and files.")
        case .shared:
            if let rule = workplace.map(workplaceRules), !rule.isEmpty {
                sections.append(rule)
            }
        }
        if delegation.filesGiven {
            if delegation.files.isEmpty {
                sections.append("You change no files: read, investigate and report what you found.")
            } else {
                sections.append("You now own and may change only these files: \(delegation.files.joined(separator: ", ")). Stop and report under Unfinished before changing any other file.")
            }
        }
        let workplaceRule = sections.joined(separator: "\n\n")
        return """
        The lead sends you back to your part:
        \(delegation.prompt)

        \(workplaceRule) Report as before: one or two sentences of result, then exactly the three lines `Deviations: ...`, `Unfinished: ...` and `Uncertain: ...`, each `none` when empty; do not list changed files.
        """
    }

    /// The report message to the lead: head results, flags and integration guidance.
    static func v2ReportMessage(_ reports: [HydraReport], stillWorking: [String] = [], compact: Bool = false) -> String {
        let names = reports.map { HydraRoster.persona(at: $0.headIndex).name }
        var opening = "Hydra reports: \(list(names)) finished."
        if !stillWorking.isEmpty {
            opening += " \(list(stillWorking)) \(stillWorking.count == 1 ? "is" : "are") still at work; \(stillWorking.count == 1 ? "its report comes" : "their reports come") as a later message."
        }

        // Heads that failed to start on one provider with the same error share one cause.
        var startupGroups: [String: [HydraReport]] = [:]
        var startupProviders: [String] = []
        for report in reports where report.status == .failed && report.startupFailure {
            let provider = report.provider ?? "their provider"
            if startupGroups[provider] == nil { startupProviders.append(provider) }
            startupGroups[provider, default: []].append(report)
        }
        var firstWithError: [String: String] = [:]

        var sections: [String] = []
        for report in reports {
            let persona = HydraRoster.persona(at: report.headIndex)
            let outcome = switch report.status {
            case .completed: ""
            case .failed: " (failed)"
            case .stopped:
                switch report.stopReason {
                case .stalled:
                    " (stopped by Tivano: it stalled with no progress; its copy and session are kept, so you can continue it)"
                case .budget:
                    " (ran out of its time budget before finishing)"
                case nil:
                    " (stopped by the user before finishing)"
                }
            case .running: ""
            }
            var effort: [String] = []
            if let elapsed = report.elapsed, elapsed >= 1 { effort.append(duration(elapsed)) }
            if report.toolCalls > 0 { effort.append(report.toolCalls == 1 ? "1 tool" : "\(report.toolCalls) tools") }
            let took = effort.isEmpty ? "" : " (" + effort.joined(separator: ", ") + ")"
            var lines = ["## \(persona.name): \(report.task)\(outcome)\(took)"]

            var flags: [String] = []
            if let notes = report.notes {
                if let deviations = notes.deviations { flags.append("Deviations: \(deviations)") }
                if let unfinished = notes.unfinished { flags.append("Unfinished: \(unfinished)") }
                if let uncertain = notes.uncertain { flags.append("Uncertain: \(uncertain)") }
            } else if report.status == .completed, report.expectsNotes {
                flags.append("Report format not followed.")
            }
            lines.append("Flags:\n" + (flags.isEmpty ? "none" : flags.joined(separator: "\n")))

            if let landing = landingLine(for: report) { lines.append(landing) }
            let body = report.text.trimmed
            if report.status == .failed, report.startupFailure, !body.isEmpty {
                let key = (report.provider ?? "") + "\u{0}" + body
                if let first = firstWithError[key] {
                    lines.append("Same startup failure as \(first).")
                    sections.append(lines.joined(separator: "\n"))
                    continue
                }
                firstWithError[key] = persona.name
            }
            lines.append(body.isEmpty ? "No report." : body)
            sections.append(lines.joined(separator: "\n"))
        }

        var closing: [String] = []
        if reports.contains(where: { $0.landing?.landed == true }) {
            closing.append("The changes listed above are in your checkout already; nothing needs applying.")
        }
        if reports.contains(where: { $0.copyPath == nil && !$0.readOnly && $0.status == .completed }) {
            closing.append("The heads worked in your checkout, so their changes are there already.")
        }
        if reports.contains(where: { !($0.landing?.conflicts.isEmpty ?? true) }) {
            closing.append("A file listed with conflicts was merged three-way and keeps conflict markers: resolve those first, and tell the user in one line that you settled them, so the landing card above does not read as broken.")
        }
        var owners: [String: [String]] = [:]
        for report in reports {
            for file in report.landing?.files ?? [] {
                owners[file.path, default: []].append(HydraRoster.persona(at: report.headIndex).name)
            }
        }
        for (path, names) in owners.sorted(by: { $0.key < $1.key }) where names.count > 1 {
            closing.append("\(list(names)) both changed \(path): read it as it is now before you build on it.")
        }
        for report in reports {
            guard let landing = report.landing, let path = landing.patchPath else { continue }
            closing.append("\(HydraRoster.persona(at: report.headIndex).name)'s changes would not apply on their own; the patch is at \(path). Apply it with `git apply --3way \(path)` and settle what conflicts.")
        }
        for provider in startupProviders {
            let names = (startupGroups[provider] ?? []).map { HydraRoster.persona(at: $0.headIndex).name }
            let providerReports = reports.filter { ($0.provider ?? "their provider") == provider }
            if providerReports.contains(where: { $0.status == .completed }) {
                closing.append("\(list(names)) failed on \(provider) before doing any work while other heads on \(provider) succeeded, so the failure is likely temporary: you may send their parts to \(provider) again or do them yourself.")
            } else if !providerReports.contains(where: { $0.status == .running }) {
                let one = names.count == 1
                closing.append("\(list(names)) failed on \(provider) before doing any work. The cause is \(provider)'s environment (its install, sign-in, configuration or MCP servers), not the task: sending heads to \(provider) again fails the same way. Do \(one ? "its part" : "their parts") yourself, and tell the user in one line the error above and that it needs fixing on \(provider)'s side.")
            }
        }
        if reports.contains(where: { $0.status == .failed && !$0.startupFailure }) {
            closing.append("A head that failed leaves its part to you: do it yourself or send it out again.")
        }
        if reports.contains(where: { $0.status == .stopped && $0.stopReason == nil }) {
            closing.append("A head the user stopped leaves its part alone unless the user asks for it.")
        }
        if reports.contains(where: { $0.stopReason == .stalled }) {
            closing.append("A head Tivano stopped for stalling may be continued once with a smaller, more specific step, or its part given to a new head.")
        }
        if reports.contains(where: { $0.status == .stopped && $0.stopReason == .budget }) {
            closing.append("A head that ran out of its time budget leaves its unfinished part for you or a new head to take over; any unlanded changes remain in its copy or recovery patch.")
        }
        closing.append("Read the flagged files first, then spot-check the rest; fix integration yourself and run the narrowest required check. Do not use git status or git diff to review this, and revert nothing: others may be editing the checkout.")
        closing.append(compact ? compactReportStyleRule : reportStyleRule)
        if !stillWorking.isEmpty {
            closing.append("Do not wait for \(list(stillWorking)) and do not take over \(stillWorking.count == 1 ? "its" : "their") tasks; tell the user \(stillWorking.count == 1 ? "it is" : "they are") still at work and that you will hear from \(stillWorking.count == 1 ? "it" : "them").")
        }

        return """
        \(opening)

        \(sections.joined(separator: "\n\n"))

        \(closing.joined(separator: " "))
        """
    }

    /// Why a v2 block was refused: two entries claimed overlapping paths, or an entry
    /// overlapped a head of this job that is already running or queued.
    static func v2OverlapRefusal(_ conflicts: [HydraFileClaims.Conflict]) -> String {
        let claims = conflicts.map { conflict -> String in
            let holders = conflict.holders.map { holder -> String in
                var qualifiers: [String] = []
                switch holder.existingState {
                case .running:
                    qualifiers.append("already working")
                case .queued:
                    qualifiers.append("already working, queued")
                case .completed, .failed, .stopped, nil:
                    break
                }
                if holder.path != conflict.path {
                    qualifiers.append("via \(holder.path)")
                }
                if qualifiers.isEmpty { return holder.name }
                return "\(holder.name) (\(qualifiers.joined(separator: ", ")))"
            }.joined(separator: ", ")
            return "- \(conflict.path): \(holders)"
        }.joined(separator: "\n")
        let hasActiveExisting = conflicts.contains { $0.hasActiveExistingHolder }
        let opening = hasActiveExisting
            ? "[Hydra] No heads went out: one or more claimed paths overlap another task or a head already working on this request."
            : "[Hydra] No heads went out: more than one task claims overlapping paths."
        let closing = hasActiveExisting
            ? "Wait for heads already working on those paths to finish, or resend one whole block with non-overlapping paths."
            : "Resend one whole block with non-overlapping paths so each path is owned once."
        return "\(opening)\n\(claims)\n\(closing)"
    }

    /// Why a v2 block was refused: an entry missing `files`, or naming no task.
    static func v2MissingFilesRefusal(tasks: [String]) -> String {
        "[Hydra] No heads went out: these entries have no \"files\" array: \(list(tasks)). Resend the whole block with a \"files\" array on every new-head entry, listing the paths that head changes, or [] for a head that only reads and reports."
    }

    /// Why a `"continue"` entry did not go out.
    static func v2ContinueRefusal(name: String, reason: String) -> String {
        "[Hydra] \(name) was not sent back: \(reason). Do that part yourself or send a new head; this is a note for you, not something to tell the user."
    }

    /// Why a v2 block was refused: the lead's Hydra job is no longer open.
    static let v2ClosedJobRefusal = """
    No heads went out: this Hydra job is no longer open.
    Another delegation block in this turn cannot open a job and will be dropped. Finish what you can yourself now, or tell the user to send a follow-up message to start a new Hydra job.
    """

    /// Tells the lead that tasks from its delegation block are waiting on the concurrency cap,
    /// so it does not conclude the dispatch failed and send them again.
    static func v2QueuedHeadsNote(queued: Int, maxHeads: Int) -> String {
        let tasks = queued == 1 ? "1 of your tasks is" : "\(queued) of your tasks are"
        let heads = maxHeads == 1 ? "1 head" : "\(maxHeads) heads"
        return "[Hydra] \(tasks) queued, not lost: the cap allows \(heads) at once. They start automatically as heads finish; do not send them again."
    }

    static func v2EarlierHeadBrief(name: String, prompt: String) -> String {
        "\(name) worked on this part in an earlier request of this chat; its changes are already in the checkout. Continue from them:\n\n" + prompt
    }

    /// The cross-vendor reviewer's whole prompt: request, head notes and the job's diff; the reviewer may read the checkouts.
    static func v2ReviewPrompt(request: String, notes: String, patch: String) -> String {
        """
        You are an independent reviewer from another vendor, reviewing this job's change. You may read files in the checkouts named by the `# checkout:` headers in the diff to confirm declarations, callers and surrounding code before you report; read only, change nothing and run nothing that writes. If you cannot read files, use only the material below.

        Report only problems that would make the change behave wrongly or fail the user's request: bugs, broken callers, missing pieces of the request and unsafe operations. Report a problem only when the diff or the files you read show it; leave out claims about compiler, OS or library behaviour you have not confirmed. Report no style, naming or preference issues.

        You do not see the lead's chat replies, the builds and checks it ran, deployments, or files outside Git, so do not report something as missing, unbuilt or unverified on that basis. The diff starts from the tree at the beginning of the job, so it can include commits the user asked to merge or earlier approved work; do not ask to revert them unless they break the request.

        If there are none, output exactly NO FINDINGS. Otherwise output at most 8 lines, most severe first. Each line starts `Finding N:` and gives `path:line`, the concrete failure scenario and the fix. Add no introduction or summary.

        ## User request
        \(request)

        ## Heads' flags
        \(notes)

        ## Unified diff
        ~~~~diff
        \(patch)
        ~~~~
        """
    }

    /// The `[Hydra] Review` message to the lead with the reviewer's findings.
    static func v2ReviewMessage(reviewer: String, findings: String) -> String {
        """
        [Hydra] Review: an independent review by \(reviewer) of this job's changes.

        \(findings)

        ---
        For the lead:
        Check each finding against the checkout before acting, and reject any that is already handled, out of scope or false. For each finding, write one plain line, without bullets or bold, `Finding N: accepted - <what you changed>` or `Finding N: rejected - <why>`. Fix accepted findings yourself, send no heads out, and run the narrowest build if you changed code. Then answer the user in one or two lines about what the review changed.
        """
    }
}
