import Foundation

private nonisolated struct DecisionVisualCandidate: Sendable {
    let label: String
    let path: String
    let mimeType: String
}

extension ThreadRuntime {
    private nonisolated static let maxDecisionVisualArtifacts = 3
    private nonisolated static let maxDecisionVisualImageBytes = 4_000_000

    /// Schedules an out-of-band, non-blocking multimodal visual check for a completed turn.
    /// Fail-open: any unavailable config, unreadable file, or model error exits silently.
    func scheduleDecisionVisualCheck(for turn: TurnRecord) {
        guard !CaptureRun.isEnabled,
              persistenceEnabled,
              turn.status == .completed,
              let app = self.app,
              let thread = app.thread(threadID),
              !thread.isArchived,
              let runtime = app.settings.activeDecisionRuntimeConfig,
              runtime.config.supportsImageInput else { return }

        let wireFormat = runtime.config.effectiveWireFormat
        let checkoutRoot = try? app.executionDirectory(for: thread)
        let candidates = collectDecisionVisualCandidates(
            for: turn,
            provider: thread.provider,
            checkoutRoot: checkoutRoot,
            wireFormat: wireFormat
        )
        guard !candidates.isEmpty else { return }

        let taskContext = decisionVisualTaskContext(for: turn)
        let turnID = turn.id

        Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let artifacts = Self.loadDecisionVisualArtifacts(
                from: candidates,
                limit: Self.maxDecisionVisualArtifacts
            )
            guard !Task.isCancelled, !artifacts.isEmpty else { return }
            let outcome = await DecisionAssist.inspectVisualArtifacts(
                runtime: runtime,
                taskContext: taskContext,
                artifacts: artifacts
            )
            guard !Task.isCancelled, let outcome else { return }
            await self?.surfaceDecisionVisualOutcome(outcome, forTurnID: turnID)
        }
    }

    private func surfaceDecisionVisualOutcome(
        _ outcome: DecisionAssist.VisualCheckOutcome,
        forTurnID turnID: UUID
    ) {
        guard !CaptureRun.isEnabled,
              persistenceEnabled,
              let app = self.app,
              app.settings.activeDecisionRuntimeConfig != nil,
              app.thread(threadID)?.isArchived != true,
              turns.contains(where: { $0.id == turnID }),
              let note = outcome.formattedNote?.trimmed,
              !note.isEmpty else { return }
        appendNotice(.info, note, turnID: turnID)
    }

    private func decisionVisualTaskContext(for turn: TurnRecord) -> String {
        let direct = userText(of: turn).trimmed
        if !direct.isEmpty { return direct }
        for entry in entries where entry.item.turnID == turn.id {
            if case .user(let message) = entry.item.content {
                let text = message.text.trimmed
                if !text.isEmpty { return text }
            }
        }
        return ""
    }

    private func collectDecisionVisualCandidates(
        for turn: TurnRecord,
        provider: ProviderKind,
        checkoutRoot: String?,
        wireFormat: DecisionWireFormat
    ) -> [DecisionVisualCandidate] {
        var candidates: [DecisionVisualCandidate] = []
        var seenPaths = Set<String>()

        func appendCandidate(label: String, path: String, mimeType: String) {
            let trimmedPath = path.trimmed
            guard !trimmedPath.isEmpty else { return }
            let normalizedMime = mimeType.trimmed.lowercased()
            guard Self.isSupportedDecisionVisualImageMimeType(normalizedMime, wireFormat: wireFormat) else { return }
            let standardized = URL(fileURLWithPath: trimmedPath).standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { return }
            let displayLabel = label.trimmed.isEmpty
                ? URL(fileURLWithPath: standardized).lastPathComponent
                : label.trimmed
            candidates.append(
                DecisionVisualCandidate(
                    label: displayLabel,
                    path: standardized,
                    mimeType: normalizedMime
                )
            )
        }

        // (i) Attachment images returned by tool calls in this turn.
        // Tivano Code already inspects MCP tool images in-loop; skip them to avoid duplicate alerts.
        for entry in entries where entry.item.turnID == turn.id {
            guard case .tool(let call) = entry.item.content else { continue }
            if provider == .tivanoCode && call.kind == .mcp { continue }
            guard let images = call.images, !images.isEmpty else { continue }
            for attachment in images where attachment.isImage {
                let mime = attachment.mimeType.trimmed.lowercased()
                let resolvedMime = mime.isEmpty ? (Self.touchedVisualImageMimeType(forPath: attachment.path) ?? "") : mime
                appendCandidate(label: attachment.name, path: attachment.path, mimeType: resolvedMime)
            }
        }

        // (ii) Newly created or modified image files listed in turn.touchedPaths.
        for rawPath in turn.touchedPaths ?? [] {
            let trimmed = rawPath.trimmed
            guard !trimmed.isEmpty else { continue }
            let resolvedPath: String
            if trimmed.hasPrefix("/") {
                resolvedPath = trimmed
            } else if let checkoutRoot, !checkoutRoot.isEmpty {
                resolvedPath = (checkoutRoot as NSString).appendingPathComponent(trimmed)
            } else {
                continue
            }
            guard let mimeType = Self.touchedVisualImageMimeType(forPath: resolvedPath) else { continue }
            appendCandidate(label: trimmed, path: resolvedPath, mimeType: mimeType)
        }

        return candidates
    }

    private nonisolated static func loadDecisionVisualArtifacts(
        from candidates: [DecisionVisualCandidate],
        limit: Int
    ) -> [DecisionAssist.VisualArtifact] {
        guard limit > 0 else { return [] }
        let fileManager = FileManager.default
        var artifacts: [DecisionAssist.VisualArtifact] = []
        artifacts.reserveCapacity(min(limit, candidates.count))

        for candidate in candidates {
            guard !Task.isCancelled else { break }
            guard artifacts.count < limit else { break }
            let resolvedPath = URL(fileURLWithPath: candidate.path).resolvingSymlinksInPath().path
            guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedPath),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let fileSize = (attributes[.size] as? NSNumber)?.intValue,
                  fileSize > 0,
                  fileSize <= maxDecisionVisualImageBytes else {
                continue
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: resolvedPath)),
                  !data.isEmpty,
                  data.count <= maxDecisionVisualImageBytes else {
                continue
            }
            artifacts.append(
                DecisionAssist.VisualArtifact(
                    label: candidate.label,
                    mimeType: candidate.mimeType,
                    base64: data.base64EncodedString(),
                    isVideo: false
                )
            )
        }

        return artifacts
    }

    private nonisolated static func touchedVisualImageMimeType(forPath path: String) -> String? {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        default: return nil
        }
    }

    private nonisolated static func isSupportedDecisionVisualImageMimeType(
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
}
