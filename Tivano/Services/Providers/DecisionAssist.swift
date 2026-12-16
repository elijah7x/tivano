import Foundation

/// Fail-open black-box decision-model assistance helpers for:
/// (A) soft-masking tool history preservation,
/// (B) review diff prioritization and semantic invariant auditing, and
/// (C) multimodal visual artifact checks.
enum DecisionAssist {

    // MARK: - A: Soft-Mask Preserved Tool Indices

    struct ToolMaskCandidate: Equatable, Sendable {
        let index: Int
        let callID: String
        let toolName: String
        let argumentsPreview: String
        let outputPreview: String
        let isError: Bool
    }

    private nonisolated static let maxToolMaskCandidates = 24

    nonisolated static func selectSoftMaskPreservedIndices(
        runtime: DecisionResolvedRuntimeConfig,
        goalContext: String,
        candidates: [ToolMaskCandidate],
        keepCount: Int
    ) async -> Set<Int>? {
        guard !CaptureRun.isIsolated else { return nil }
        guard runtime.config.isConfigured(apiKey: runtime.apiKey) else { return nil }
        guard keepCount > 0 else { return [] }
        guard !candidates.isEmpty else { return [] }
        if candidates.count <= keepCount {
            return Set(candidates.map(\.index))
        }

        let batch: [ToolMaskCandidate]
        if candidates.count <= maxToolMaskCandidates {
            batch = candidates
        } else {
            let prioritized = candidates.sorted { lhs, rhs in
                if lhs.isError != rhs.isError { return lhs.isError }
                return lhs.index > rhs.index
            }
            batch = Array(prioritized.prefix(maxToolMaskCandidates)).sorted { $0.index < $1.index }
        }

        var contextSections: [String] = []
        let trimmedGoal = goalContext.trimmed
        if !trimmedGoal.isEmpty {
            contextSections.append("Current goal context:\n\(capped(trimmedGoal, limit: 4_000))")
        }

        let perCandidateOutputLimit = max(300, min(1_200, 24_000 / max(1, batch.count)))
        var candidateLines: [String] = ["Candidate tool outputs:"]
        for candidate in batch {
            let status = candidate.isError ? "ERROR" : "OK"
            let args = capped(candidate.argumentsPreview.trimmed, limit: 400)
            let output = capped(candidate.outputPreview.trimmed, limit: perCandidateOutputLimit)
            candidateLines.append(
                """
                [#\(candidate.index)] tool=\(candidate.toolName) call_id=\(candidate.callID) status=\(status)
                args: \(args)
                output: \(output)
                """
            )
        }
        contextSections.append(candidateLines.joined(separator: "\n\n"))

        let questions: [DecisionNamedQuestion] = batch.map { candidate in
            DecisionNamedQuestion(
                id: "cand_\(candidate.index)",
                question: .noul(
                    instructions: "Should the full output of tool call #\(candidate.index) (\(candidate.toolName), call_id=\(candidate.callID)) be kept verbatim in working context rather than soft-masked?",
                    trueDescription: "Yes: this output contains important code, file state, error diagnostics, or constraints still needed to finish the current goal.",
                    falseDescription: "No: this output is stale, redundant, superseded, or safe to replace with a short placeholder."
                )
            )
        }

        do {
            let response = try await DecisionClient.ask(
                runtime: runtime,
                inputs: [.text(contextSections.joined(separator: "\n\n"))],
                questions: questions,
                timeout: 10
            )
            var scored: [(candidate: ToolMaskCandidate, probability: Double)] = []
            scored.reserveCapacity(batch.count)
            for candidate in batch {
                if case .noul(let probability, _) = response.answers["cand_\(candidate.index)"] {
                    scored.append((candidate, probability))
                }
            }
            guard !scored.isEmpty else { return nil }

            scored.sort { lhs, rhs in
                if lhs.probability != rhs.probability { return lhs.probability > rhs.probability }
                if lhs.candidate.isError != rhs.candidate.isError { return lhs.candidate.isError }
                return lhs.candidate.index > rhs.candidate.index
            }
            return Set(scored.prefix(keepCount).map(\.candidate.index))
        } catch {
            return nil
        }
    }

    // MARK: - B: Review Diff Prioritization & Semantic Audit

    struct ReviewDiffSlice: Equatable, Sendable {
        let path: String
        let diffText: String
        let churn: Int
    }

    struct PrioritizedPatchResult: Equatable, Sendable {
        let patch: String
        let omittedPaths: [String]
        let prioritized: Bool
    }

    private nonisolated static let maxReviewRiskFiles = 40
    private nonisolated static let maxSemanticAuditPatchChars = 60_000
    private nonisolated static let semanticAuditThreshold = 0.85

    private struct SemanticAuditCheck: Sendable {
        let id: String
        let instructions: String
        let trueDescription: String
        let falseDescription: String
        let findingMessage: String
    }

    private nonisolated static let semanticAuditChecks: [SemanticAuditCheck] = [
        SemanticAuditCheck(
            id: "swallowed_errors",
            instructions: "Does the diff swallow, ignore, or silently discard meaningful errors without propagating, logging, or handling them safely?",
            trueDescription: "Yes: an error path is silenced (e.g. bare try?, empty catch, or ignored status) where failure matters.",
            falseDescription: "No: errors are handled, propagated, or intentionally fail-open where appropriate.",
            findingMessage: "Swallowed errors: diff appears to suppress or ignore errors without proper handling or propagation."
        ),
        SemanticAuditCheck(
            id: "weakened_verification",
            instructions: "Does the diff weaken tests, assertions, checks, timeouts, thresholds, or safety guards to make a check pass?",
            trueDescription: "Yes: verification, assertions, guards, or thresholds were relaxed, bypassed, or removed.",
            falseDescription: "No: existing verification and safety invariants remain intact or stronger.",
            findingMessage: "Weakened verification: diff appears to weaken assertions, checks, thresholds, or safety guards."
        ),
        SemanticAuditCheck(
            id: "scope_drift_or_shortcuts",
            instructions: "Does the diff introduce unrelated scope drift, placeholder stubs, hardcoded shortcuts, or incomplete workarounds relative to the request?",
            trueDescription: "Yes: there are clearly out-of-scope edits, stubs, TODO shortcuts, or hardcoded workarounds.",
            falseDescription: "No: changes stay focused on the requested task and look complete.",
            findingMessage: "Scope drift or shortcuts: diff appears to include unrelated changes, stubs, or incomplete shortcuts."
        ),
        SemanticAuditCheck(
            id: "missing_edge_handling",
            instructions: "Does the diff leave a concrete edge case (empty/nil input, boundary condition, cancellation, concurrency race, or failure fallback) unhandled in a way likely to break?",
            trueDescription: "Yes: a concrete boundary, cancellation, nil/empty, or error path is visibly broken or missing.",
            falseDescription: "No: no clear high-risk edge-case omission is visible in the diff.",
            findingMessage: "Missing edge handling: diff appears to leave boundary, cancellation, nil/empty, or failure paths unhandled."
        ),
        SemanticAuditCheck(
            id: "unverified_claim",
            instructions: "Do the implementation notes claim completed behavior, fixes, or verification steps that are contradicted by or absent from the actual diff?",
            trueDescription: "Yes: the notes claim changes or verification that clearly do not match the diff.",
            falseDescription: "No: the notes are consistent with the diff.",
            findingMessage: "Unverified claim: notes appear to claim behavior or verification not supported by the diff."
        ),
    ]

    private nonisolated static let riskRubricLevels: [String] = [
        "0 - Trivial or low-risk change (docs, comments, formatting, localization text, or boilerplate).",
        "1 - Routine local change with narrow scope and minimal regression surface.",
        "2 - Moderate risk affecting logic, APIs, state transitions, UI behavior, or cross-file contracts.",
        "3 - High risk touching concurrency, security, credentials, persistence, migrations, error handling, or core invariants.",
    ]

    nonisolated static func assemblePrioritizedPatch(
        slices: [ReviewDiffSlice],
        riskScores: [String: Double],
        maxChars: Int
    ) -> PrioritizedPatchResult {
        let prioritized = slices.contains { riskScores[$0.path] != nil }
        guard !slices.isEmpty else {
            return PrioritizedPatchResult(patch: "", omittedPaths: [], prioritized: false)
        }

        let ordered = slices.sorted { lhs, rhs in
            let lhsScore = riskScores[lhs.path] ?? -1.0
            let rhsScore = riskScores[rhs.path] ?? -1.0
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            if lhs.churn != rhs.churn { return lhs.churn > rhs.churn }
            return lhs.path < rhs.path
        }

        guard maxChars > 0 else {
            return PrioritizedPatchResult(
                patch: "",
                omittedPaths: ordered.map(\.path),
                prioritized: prioritized
            )
        }

        let fullPatch = ordered.map(\.diffText).joined(separator: "\n")
        if fullPatch.count <= maxChars {
            return PrioritizedPatchResult(
                patch: fullPatch,
                omittedPaths: [],
                prioritized: prioritized
            )
        }

        var included: [String] = []
        var includedChars = 0
        var omitted: [String] = []
        let truncationMarker = "\n... [truncated]"

        for index in ordered.indices {
            let slice = ordered[index]
            let separatorCount = included.isEmpty ? 0 : 1
            let worstCaseOmitted = omitted + ordered[(index + 1)...].map(\.path)
            let footerCount = omittedFilesFooter(for: worstCaseOmitted).count
            if includedChars + separatorCount + slice.diffText.count + footerCount <= maxChars {
                included.append(slice.diffText)
                includedChars += separatorCount + slice.diffText.count
            } else if index == 0 {
                // Never omit the highest-priority file just because a smaller low-risk file fits:
                // include a truncated prefix of the top slice, leaving room to pack smaller high-risk files if any remain.
                let availableForFirst = maxChars - footerCount
                let targetBudget: Int
                if ordered.count > 1 {
                    let cappedFraction = max(truncationMarker.count + 32, Int(Double(maxChars) * 0.75))
                    targetBudget = min(availableForFirst, cappedFraction)
                } else {
                    targetBudget = availableForFirst
                }
                if targetBudget > truncationMarker.count + 16 {
                    let bodyBudget = targetBudget - truncationMarker.count
                    let truncated = String(slice.diffText.prefix(bodyBudget)) + truncationMarker
                    included.append(truncated)
                    includedChars += truncated.count
                } else if maxChars > truncationMarker.count + 16 {
                    let bodyBudget = maxChars - truncationMarker.count
                    let truncated = String(slice.diffText.prefix(bodyBudget)) + truncationMarker
                    return PrioritizedPatchResult(
                        patch: truncated,
                        omittedPaths: Array(ordered.dropFirst().map(\.path)),
                        prioritized: prioritized
                    )
                } else {
                    return PrioritizedPatchResult(
                        patch: String(slice.diffText.prefix(maxChars)),
                        omittedPaths: Array(ordered.dropFirst().map(\.path)),
                        prioritized: prioritized
                    )
                }
            } else {
                omitted.append(slice.path)
            }
        }

        var patch = included.joined(separator: "\n")
        if !omitted.isEmpty {
            let footer = omittedFilesFooter(for: omitted)
            if patch.count + footer.count <= maxChars {
                patch += footer
            } else if maxChars > patch.count {
                patch += String(footer.prefix(maxChars - patch.count))
            }
        }

        return PrioritizedPatchResult(
            patch: patch,
            omittedPaths: omitted,
            prioritized: prioritized
        )
    }

    nonisolated static func prioritizePatchForReview(
        runtime: DecisionResolvedRuntimeConfig,
        request: String,
        slices: [ReviewDiffSlice],
        maxChars: Int
    ) async -> PrioritizedPatchResult {
        guard !slices.isEmpty else {
            return PrioritizedPatchResult(patch: "", omittedPaths: [], prioritized: false)
        }
        guard slices.count > 1,
              !CaptureRun.isIsolated,
              runtime.config.isConfigured(apiKey: runtime.apiKey) else {
            return assemblePrioritizedPatch(slices: slices, riskScores: [:], maxChars: maxChars)
        }

        let batch: [ReviewDiffSlice]
        if slices.count <= maxReviewRiskFiles {
            batch = slices
        } else {
            let byChurn = slices.sorted { lhs, rhs in
                if lhs.churn != rhs.churn { return lhs.churn > rhs.churn }
                return lhs.path < rhs.path
            }
            batch = Array(byChurn.prefix(maxReviewRiskFiles))
        }

        let perFileLimit = max(400, min(2_000, 48_000 / max(1, batch.count)))
        var inputSections: [String] = []
        let trimmedRequest = request.trimmed
        if !trimmedRequest.isEmpty {
            inputSections.append("User request:\n\(capped(trimmedRequest, limit: 4_000))")
        }

        var fileBlocks: [String] = ["Changed files to score for code-review risk:"]
        var idToPath: [String: String] = [:]
        var questions: [DecisionNamedQuestion] = []
        idToPath.reserveCapacity(batch.count)
        questions.reserveCapacity(batch.count)

        for (index, slice) in batch.enumerated() {
            let questionID = "file_\(index)"
            idToPath[questionID] = slice.path
            fileBlocks.append(
                """
                --- \(slice.path) (churn: \(slice.churn)) ---
                \(capped(slice.diffText, limit: perFileLimit))
                """
            )
            questions.append(
                DecisionNamedQuestion(
                    id: questionID,
                    question: .score(
                        instructions: "Rate the code-review risk of changes in '\(slice.path)' (churn: \(slice.churn) lines) for this request using the 0-3 rubric.",
                        levels: riskRubricLevels
                    )
                )
            )
        }
        inputSections.append(fileBlocks.joined(separator: "\n\n"))

        do {
            let response = try await DecisionClient.ask(
                runtime: runtime,
                inputs: [.text(inputSections.joined(separator: "\n\n"))],
                questions: questions,
                timeout: 12
            )
            var riskScores: [String: Double] = [:]
            riskScores.reserveCapacity(idToPath.count)
            for (questionID, path) in idToPath {
                if case .score(let score, _, _) = response.answers[questionID] {
                    riskScores[path] = score
                }
            }
            return assemblePrioritizedPatch(slices: slices, riskScores: riskScores, maxChars: maxChars)
        } catch {
            return assemblePrioritizedPatch(slices: slices, riskScores: [:], maxChars: maxChars)
        }
    }

    nonisolated static func filterSemanticAuditFindings(
        answers: [String: DecisionAnswer]
    ) -> [String] {
        var findings: [String] = []
        for check in semanticAuditChecks {
            guard case .noul(let probability, let confidence) = answers[check.id] else { continue }
            if probability >= semanticAuditThreshold && confidence >= semanticAuditThreshold {
                findings.append(check.findingMessage)
            }
        }
        return findings
    }

    nonisolated static func auditDiffSemanticInvariants(
        runtime: DecisionResolvedRuntimeConfig,
        request: String,
        notes: String,
        patch: String
    ) async -> [String] {
        guard !CaptureRun.isIsolated else { return [] }
        guard runtime.config.isConfigured(apiKey: runtime.apiKey) else { return [] }
        let trimmedPatch = patch.trimmed
        guard !trimmedPatch.isEmpty else { return [] }

        var sections: [String] = []
        let trimmedRequest = request.trimmed
        if !trimmedRequest.isEmpty {
            sections.append("User request:\n\(capped(trimmedRequest, limit: 6_000))")
        }
        let trimmedNotes = notes.trimmed
        if !trimmedNotes.isEmpty {
            sections.append("Implementation notes:\n\(capped(trimmedNotes, limit: 8_000))")
        }
        sections.append("Actual diff hunks:\n\(capped(trimmedPatch, limit: maxSemanticAuditPatchChars))")

        let questions: [DecisionNamedQuestion] = semanticAuditChecks.map { check in
            DecisionNamedQuestion(
                id: check.id,
                question: .noul(
                    instructions: check.instructions,
                    trueDescription: check.trueDescription,
                    falseDescription: check.falseDescription
                )
            )
        }

        do {
            let response = try await DecisionClient.ask(
                runtime: runtime,
                inputs: [.text(sections.joined(separator: "\n\n"))],
                questions: questions,
                timeout: 15
            )
            return filterSemanticAuditFindings(answers: response.answers)
        } catch {
            return []
        }
    }

    // MARK: - C: Visual Artifact Inspection

    struct VisualArtifact: Equatable, Sendable {
        let label: String
        let mimeType: String
        let base64: String
        let isVideo: Bool
    }

    struct VisualCheckOutcome: Equatable, Sendable {
        let warnings: [String]
        let needsCloserInspection: Bool

        var formattedNote: String? {
            guard !warnings.isEmpty || needsCloserInspection else { return nil }
            var lines: [String] = []
            if !warnings.isEmpty {
                lines.append("Visual check flagged potential UI issues:")
                for warning in warnings {
                    lines.append("- \(warning)")
                }
            }
            if needsCloserInspection {
                lines.append("Uncertain visual signals detected; inspect the rendered output closely before concluding.")
            }
            return lines.joined(separator: "\n")
        }
    }

    private nonisolated static let maxVisualArtifacts = 3
    private nonisolated static let visualDefectWarningThreshold = 0.82
    private nonisolated static let visualIntentMismatchWarningThreshold = 0.20
    private nonisolated static let visualUncertainLowerBound = 0.40
    private nonisolated static let visualUncertainUpperBound = 0.82

    private struct VisualCheckRubric: Sendable {
        let id: String
        let instructions: String
        let trueDescription: String
        let falseDescription: String
        let warningMessage: String
        let isCritical: Bool
        let isPositiveCheck: Bool
    }

    private nonisolated static let visualRubricChecks: [VisualCheckRubric] = [
        VisualCheckRubric(
            id: "blank_or_broken_render",
            instructions: "Does the visual output appear blank, white-screened, missing core content, unstyled, or severely broken?",
            trueDescription: "Yes: the render is blank, broken, or missing expected page/app content.",
            falseDescription: "No: the visual output renders meaningful styled content.",
            warningMessage: "Blank or broken render: visual output appears empty, unstyled, or severely broken.",
            isCritical: true,
            isPositiveCheck: false
        ),
        VisualCheckRubric(
            id: "clipping_or_overlap",
            instructions: "Are visible UI elements, text, controls, or images clipped, cut off, or overlapping in an unintended way?",
            trueDescription: "Yes: elements visibly overlap, overflow, or get clipped unintentionally.",
            falseDescription: "No: elements sit cleanly within their bounds without unintended overlap.",
            warningMessage: "Clipping or overlap: visible elements appear clipped, truncated, or overlapping.",
            isCritical: true,
            isPositiveCheck: false
        ),
        VisualCheckRubric(
            id: "low_contrast_or_unreadable",
            instructions: "Is any important text, icon, or control unreadable due to low contrast, color clash, or tiny/blurry rendering?",
            trueDescription: "Yes: important text or controls have poor contrast or are hard to read.",
            falseDescription: "No: text and controls are legible with adequate contrast.",
            warningMessage: "Low contrast or unreadable text: text or key controls appear hard to read.",
            isCritical: true,
            isPositiveCheck: false
        ),
        VisualCheckRubric(
            id: "layout_spacing_defect",
            instructions: "Are there obvious layout, alignment, padding, or spacing defects that make the interface look broken or misaligned?",
            trueDescription: "Yes: alignment, margins, or spacing are noticeably broken or inconsistent.",
            falseDescription: "No: layout, alignment, and spacing look coherent.",
            warningMessage: "Layout or spacing defect: alignment, margins, or spacing appear noticeably off.",
            isCritical: false,
            isPositiveCheck: false
        ),
        VisualCheckRubric(
            id: "matches_task_intent",
            instructions: "Does the rendered visual output appear to match the described task or user intent?",
            trueDescription: "Yes: the rendered UI/content matches what the task context describes.",
            falseDescription: "No: the rendered UI/content clearly does not match the described task.",
            warningMessage: "Task intent mismatch: visual output does not appear to match the requested UI or task.",
            isCritical: true,
            isPositiveCheck: true
        ),
    ]

    nonisolated static func evaluateVisualAnswers(
        _ answers: [String: DecisionAnswer]
    ) -> VisualCheckOutcome {
        var warnings: [String] = []
        var needsCloserInspection = false

        for check in visualRubricChecks {
            guard case .noul(let probability, _) = answers[check.id] else { continue }
            if check.isPositiveCheck {
                if probability <= visualIntentMismatchWarningThreshold {
                    warnings.append(check.warningMessage)
                } else if check.isCritical {
                    let defectProbability = 1.0 - probability
                    if defectProbability >= visualUncertainLowerBound && defectProbability < visualUncertainUpperBound {
                        needsCloserInspection = true
                    }
                }
            } else {
                if probability >= visualDefectWarningThreshold {
                    warnings.append(check.warningMessage)
                } else if check.isCritical,
                          probability >= visualUncertainLowerBound && probability < visualUncertainUpperBound {
                    needsCloserInspection = true
                }
            }
        }

        return VisualCheckOutcome(
            warnings: warnings,
            needsCloserInspection: needsCloserInspection
        )
    }

    nonisolated static func inspectVisualArtifacts(
        runtime: DecisionResolvedRuntimeConfig,
        taskContext: String,
        artifacts: [VisualArtifact]
    ) async -> VisualCheckOutcome? {
        guard !CaptureRun.isIsolated else { return nil }
        guard runtime.config.isConfigured(apiKey: runtime.apiKey) else { return nil }

        let wireFormat = runtime.config.effectiveWireFormat
        let supported = artifacts.filter { artifact in
            guard !artifact.base64.trimmed.isEmpty else { return false }
            let mime = artifact.mimeType.trimmed.lowercased()
            guard !mime.isEmpty else { return false }
            if artifact.isVideo {
                return runtime.config.supportsVideoInput && mime.hasPrefix("video/")
            }
            guard runtime.config.supportsImageInput else { return false }
            return isSupportedImageMimeType(mime, wireFormat: wireFormat)
        }
        let selected = Array(supported.prefix(maxVisualArtifacts))
        guard !selected.isEmpty else { return nil }

        var inputs: [DecisionInputPart] = []
        let trimmedContext = taskContext.trimmed
        if !trimmedContext.isEmpty {
            inputs.append(.text("Task context:\n\(capped(trimmedContext, limit: 4_000))"))
        } else {
            inputs.append(.text("Inspect the attached rendered visual artifacts for UI defects."))
        }

        for artifact in selected {
            let label = artifact.label.trimmed
            if !label.isEmpty {
                inputs.append(.text("Artifact: \(label)"))
            }
            if artifact.isVideo {
                inputs.append(.media(.video(mimeType: artifact.mimeType.trimmed, base64: artifact.base64, resolution: "low")))
            } else {
                inputs.append(.media(.image(mimeType: artifact.mimeType.trimmed, base64: artifact.base64, resolution: "low")))
            }
        }

        let questions: [DecisionNamedQuestion] = visualRubricChecks.map { check in
            DecisionNamedQuestion(
                id: check.id,
                question: .noul(
                    instructions: check.instructions,
                    trueDescription: check.trueDescription,
                    falseDescription: check.falseDescription
                )
            )
        }

        do {
            let response = try await DecisionClient.ask(
                runtime: runtime,
                inputs: inputs,
                questions: questions,
                timeout: 15
            )
            guard !response.answers.isEmpty else { return nil }
            return evaluateVisualAnswers(response.answers)
        } catch {
            return nil
        }
    }

    // MARK: - Private Helpers

    private nonisolated static func omittedFilesFooter(for paths: [String]) -> String {
        guard !paths.isEmpty else { return "" }
        let maxListed = 8
        let listed = paths.prefix(maxListed).joined(separator: ", ")
        let suffix = paths.count > maxListed ? ", +\(paths.count - maxListed) more" : ""
        return "\n\n[Omitted \(paths.count) file(s): \(listed)\(suffix)]"
    }

    private nonisolated static func isSupportedImageMimeType(
        _ lowercasedMime: String,
        wireFormat: DecisionWireFormat
    ) -> Bool {
        switch wireFormat {
        case .typeSafeSystemOne:
            lowercasedMime == "image/png" || lowercasedMime == "image/jpeg" || lowercasedMime == "image/jpg"
        case .googleDecisions, .openAIDecisions, .openRouterDecisions:
            lowercasedMime == "image/png"
                || lowercasedMime == "image/jpeg"
                || lowercasedMime == "image/jpg"
                || lowercasedMime == "image/webp"
                || lowercasedMime == "image/gif"
        }
    }

    private nonisolated static func capped(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n... [truncated]"
    }
}

typealias ToolMaskCandidate = DecisionAssist.ToolMaskCandidate
typealias ReviewDiffSlice = DecisionAssist.ReviewDiffSlice
typealias PrioritizedPatchResult = DecisionAssist.PrioritizedPatchResult
typealias VisualArtifact = DecisionAssist.VisualArtifact
typealias VisualCheckOutcome = DecisionAssist.VisualCheckOutcome
