import AppKit
import os
import SwiftUI

/// A Hydra merge stage's words in the app language. With several projects the stage reads
/// "Project: words", and only the words after the last colon are translated.
enum MergeStageText {
    static func localized(_ stage: String) -> String {
        let whole = Chrome.localized(stage)
        if whole != stage { return whole }
        guard let colon = stage.range(of: ": ", options: .backwards) else { return stage }
        return String(stage[..<colon.upperBound]) + Chrome.localized(String(stage[colon.upperBound...]))
    }
}

/// The timeline's shared geometry. One vertical rhythm governs every pair of rows —
/// reply to reply, reply to work line, work line to row — so the distance between
/// text and the steps never varies. A message's hover controls sit inside that gap
/// rather than widening it.
enum TimelineMetrics {
    /// The gap between any two consecutive rows in the timeline.
    static let rowSpacing: CGFloat = 24
    /// The gap between a reply's paragraphs (`MarkdownView`'s block spacing), also kept
    /// between the replies of a folded turn: with its steps folded away they read as one answer.
    @MainActor static var paragraphSpacing: CGFloat { TypeScale.proseParagraphSpacing }
    /// The room a message keeps for its hover line (copy, revert). Reserved inside
    /// the row so showing the controls never moves text, then subtracted from the
    /// row's own height so they fill the gap below instead of adding to it.
    static let hoverLineHeight: CGFloat = 22
    /// The icon column every transcript row starts with. Rows carry no leading inset,
    /// so the column sits on the reply text's own x and all labels line up after it.
    static let iconWidth: CGFloat = 16
    static let iconSpacing: CGFloat = 8
    /// One pill for everything that sits in the conversation as a badge or a card: the
    /// head pills, the question badge, the merge pill, a notice, the lead's delegation
    /// card, the working line. Same corner, same insets, so they line up in the column
    /// and read as one family. Trailing is wider than leading because most end in a
    /// chevron or a time, which sits lighter than the glyph that opens them.
    static let pillLeading: CGFloat = 12
    static let pillTrailing: CGFloat = 14
    static let pillVertical: CGFloat = 8
    static let pillRadius: CGFloat = 18
}

/// The pasteboard half of `CopyButton` (see MarkdownView.swift), for the message menus.
private func copyMessageText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(ProseReflow.reflowed(text), forType: .string)
}

/// The one copy item every message menu opens with: Copy for the reader's selection,
/// like Command-C, or Copy all for the whole message's markdown when nothing is selected.
@MainActor
private func copyActions(text: String, selection: SelectionCopy) -> [RowAction] {
    let textSnapshot = text
    return [
        RowAction(title: selection.hasSelection ? "Copy" : "Copy all", symbol: "doc.on.doc", confirms: "Copied") {
            if !selection.copy() { copyMessageText(MessageText.markdown(textSnapshot)) }
        },
    ]
}

/// Maps branch failures to catalog keys; unknown errors fall back to their description.
private func branchErrorMessage(for error: Error) -> String {
    if let failure = error as? ThreadBranchFailure {
        switch failure {
        case .busy:
            return "Wait for the current reply to finish before branching."
        case .unavailablePoint, .notFound:
            return "This message can no longer be branched from."
        case .directoryUnavailable:
            return "The chat's folder is unavailable."
        }
    }
    return error.localizedDescription
}

/// Builds a popover callback that branches the thread without retaining row state.
@MainActor
private func branchAction(model: AppModel, sourceID: UUID, point: ThreadBranchPoint) -> @MainActor () -> Void {
    { [weak model, sourceID, point] in
        guard let model else { return }
        Task { @MainActor [weak model] in
            guard let model else { return }
            do {
                _ = try await model.branchThread(from: sourceID, at: point)
            } catch {
                model.alert = AppAlert(title: "Could not branch chat", message: branchErrorMessage(for: error))
            }
        }
    }
}

/// Carries a message row's context-menu intents outside its @State, the way the sidebar's
/// menuRequests does: the AppKit menu outlives the right-click, so its callbacks must not
/// retain the row. The row takes the request up below.
@Observable
private final class MessageMenuRequests {
    var confirmRevert = false
}

struct UserMessageRow: View {
    let entry: TimelineEntry
    let runtime: ThreadRuntime
    /// Whether the message can be edited right now, which rewinds its turn. Decided by the
    /// timeline, which reads the provider and the turn list once for every row.
    let canRevert: Bool
    var turnHasOutput = false

    @Environment(AppModel.self) private var model
    @Environment(\.revealTimelineEnd) private var revealBox
    @Environment(\.timelineBlockID) private var blockID
    @State private var fallbackExpanded = false
    private var promptExpanded: Bool {
        get { revealBox?.presentation.prompts[entry.id] ?? fallbackExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.prompts[entry.id] = newValue }
            else { fallbackExpanded = newValue }
        }
    }

    private func promptPreview(_ text: String) -> String {
        if let cached = revealBox?.presentation.previews[entry.id] { return cached }
        let lines = text.split(separator: "\n", maxSplits: 8, omittingEmptySubsequences: false)
        let firstLines = lines.prefix(8).joined(separator: "\n")
        var preview = String(firstLines.prefix(600))
        if preview.count < firstLines.count, let boundary = preview.lastIndex(where: { $0.isWhitespace }) {
            preview = String(preview[..<boundary])
        }
        if preview != text { preview = preview.trimmingCharacters(in: .whitespacesAndNewlines) + "…" }
        revealBox?.presentation.previews[entry.id] = preview
        return preview
    }

    @State private var isHovering = false
    @State private var isConfirmingRevert = false
    /// Carries the edit-from-here intent out of the context menu without retaining the row.
    @State private var menuRequests = MessageMenuRequests()
    /// The editor popover, anchored to the pencil.
    @State private var editor = PromptEditorPopover<MessageEditor>()

    var body: some View {
        if case .user(let message) = entry.item.content, message.isFromHydra {
            HydraReportRow(message: message, runtime: runtime)
        } else if case .user(let message) = entry.item.content, message.isHydraBrief {
            HydraBriefRow(message: message, entry: entry, runtime: runtime, hasOutput: turnHasOutput)
        } else if case .user(let message) = entry.item.content {
            // Which message is open for editing is the thread's, so the editor survives
            // the row: leaving the thread closes the popover only, and the row coming
            // back reopens it on the edit as it was left.
            let isEditing = entry.turnID != nil && runtime.messageEdit?.id == entry.turnID
            VStack(alignment: .trailing, spacing: 6) {
                if !message.attachments.isEmpty {
                    AttachmentStrip(attachments: message.attachments)
                }
                let parts = ReplyQuote.peel(message.text)
                let threadMentions = Self.uniqueThreadMentions(in: parts.body)
                let displayBody = threadMentions.isEmpty
                    ? parts.body
                    : ThreadReferenceSnapshot.sanitizingThreadMentions(in: parts.body)
                let preview = promptPreview(displayBody)
                if !parts.quotes.isEmpty || !threadMentions.isEmpty {
                    // The quotes and referenced conversations the message carries, as chips
                    // above the bubble, so a reply reads cleanly without raw mention URIs.
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(parts.quotes) { quote in
                            HStack(spacing: 5) {
                                Image(systemName: "text.quote")
                                    .font(.chat(.footnote, weight: .semibold))
                                    .foregroundStyle(Chrome.secondaryText)
                                Text(verbatim: quote.excerpt)
                                    .font(.chat(.subheadline))
                                    .foregroundStyle(Chrome.primaryText.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 260, alignment: .leading)
                            }
                            .fixedSize()
                            .modifier(ChipChrome())
                            .help(quote.text)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Quote: %@"), quote.excerpt)))
                        }
                        ForEach(threadMentions, id: \.threadID) { mention in
                            let targetThread = model.thread(mention.threadID)
                            let title = targetThread?.displayTitle ?? mention.title
                            let isAvailable = targetThread != nil
                            Button {
                                guard model.thread(mention.threadID) != nil else { return }
                                model.openThread(mention.threadID)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "bubble.left")
                                        .font(.chat(.footnote, weight: .semibold))
                                        .foregroundStyle(Chrome.secondaryText)
                                    Text(verbatim: title)
                                        .font(.chat(.subheadline))
                                        .foregroundStyle(Chrome.primaryText.opacity(isAvailable ? 0.9 : 0.55))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 260, alignment: .leading)
                                    if isAvailable {
                                        Image(systemName: "arrow.up.right")
                                            .font(.chat(.caption2, weight: .semibold))
                                            .foregroundStyle(Chrome.secondaryText)
                                    }
                                }
                                .fixedSize()
                                .modifier(ChipChrome())
                                .contentShape(Capsule(style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(!isAvailable)
                            .help(title)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(verbatim: title))
                        }
                    }
                    .padding(.trailing, UserBubble.tail)
                }
                if !displayBody.isEmpty {
                    // The user's own words render like the answers do: a domain types as a link
                    // with its favicon in front. `hugsContent` keeps the bubble hugging its text
                    // instead of filling the row.
                    let bubbleSize = TypeScale.shared.content(13)
                    InlineText(promptExpanded ? displayBody : preview, hugsContent: true)
                        .font(TypeScale.shared.serif ? Font(ThemeTypeface.nsFont(size: bubbleSize) as CTFont) : .system(size: bubbleSize))
                        .textSelection(.enabled)
                        .padding(.leading, 14)
                        // The tail hangs past the body; the text keeps its inset from the body.
                        .padding(.trailing, 14 + UserBubble.tail)
                        .padding(.vertical, 10)
                        .background(.tint.opacity(0.14), in: UserBubble())
                }
                if preview != displayBody {
                    Button(Chrome.localized(promptExpanded ? "Show less" : "Show more")) {
                        revealBox?.disclosure(blockID, false)
                        promptExpanded.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.chat(.callout))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, UserBubble.tail)
                }
                HStack(spacing: 2) {
                    if canRevert, let turnID = entry.turnID {
                        Button {
                            // The pencil toggles: a second tap while open closes the editor.
                            runtime.messageEdit = isEditing ? nil : PromptEdit(id: turnID, text: message.text, attachments: message.attachments)
                        } label: {
                            Image(systemName: "pencil")
                                .frame(width: 22, height: 22)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(isEditing ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .help("Edit message")
                        .accessibilityLabel(Text(verbatim: Chrome.localized("Edit message")))
                        // The pointer settling on the pencil is the editor about to open: its
                        // file preview starts now, so the click finds it done or nearly so.
                        .onHover { hovering in
                            if hovering { _ = runtime.revertPreview(for: turnID) }
                        }
                        .background {
                            AttachmentAnchorCapture { anchor in
                                editor.setAnchor(anchor)
                                // The anchor lands in its window after the row appears: the
                                // moment a reopened thread can show the editor again.
                                syncEditor(isEditing)
                            }
                        }
                    }
                }
                // Pinned to the hover line's room, so the row keeps it (and the gap
                // math below holds) with no copy button left to size it.
                .frame(height: TimelineMetrics.hoverLineHeight)
                .opacity(isHovering || isEditing ? 1 : 0)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 96)
            // The binding alone, so the hover responder never keeps this row (and its
            // message) alive after it scrolls away.
            .onHover { [hovering = $isHovering] in hovering.wrappedValue = $0 }
            // Snapshots only: the popover opens at the pointer and its builder must not
            // capture the row, so the popover cannot pin the row's state storage
            // after dismiss. The revert intent goes through the binding alone, the
            // way the hover responder does below.
            .rightClickPopover { [text = message.text, turnID = entry.turnID, canRevert, confirming = $menuRequests.confirmRevert, weak runtime, weak model] selection in
                var onBranch: (@MainActor () -> Void)?
                if let turnID, let runtime, let model, runtime.canBranch(at: .before(turnID: turnID)) {
                    onBranch = branchAction(model: model, sourceID: runtime.threadID, point: .before(turnID: turnID))
                }
                return Self.messageActions(
                    text: text,
                    canRevert: canRevert,
                    confirmRevert: confirming,
                    onBranch: onBranch,
                    selection: selection
                )
            }
            // The room for the hover line lives inside the row but is taken back out
            // of its height, so the controls show up in the gap to the next row and
            // that gap stays the same whether or not they are showing. (6 = the
            // VStack's spacing above them.)
            .padding(.bottom, -(TimelineMetrics.hoverLineHeight + 6))
            .onChange(of: menuRequests.confirmRevert) { _, asked in
                guard asked else { return }
                // The menu posts the intent, the row takes it up, like the sidebar's
                // menuRequests: the confirmation dialog then opens on the row itself.
                menuRequests.confirmRevert = false
                isConfirmingRevert = true
            }
            .confirmationDialog("Edit from this message?", isPresented: $isConfirmingRevert) {
                Button("Revert and keep file changes") { revert(restoreFiles: false) }
                Button("Revert files too", role: .destructive) { revert(restoreFiles: true) }
            } message: {
                Text("This message and everything after it leave the thread, and your prompt returns to the composer.")
            }
            .onChange(of: isEditing) { _, editing in syncEditor(editing) }
            .onDisappear { editor.close() }
        }
    }

    private static func uniqueThreadMentions(in text: String) -> [ThreadMention] {
        var seen = Set<UUID>()
        return FileMentions.extractThreadMentions(from: text).mentions.filter { seen.insert($0.threadID).inserted }
    }

    private func revert(restoreFiles: Bool) {
        guard let turnID = entry.turnID else { return }
        // A revert that cannot start (a turn still running) says so in the thread itself.
        Task { _ = try? await runtime.revert(to: turnID, restoreFiles: restoreFiles) }
    }

    private func syncEditor(_ isEditing: Bool) {
        editor.sync(isEditing ? runtime.messageEdit : nil, dismiss: { runtime.messageEdit = nil }) { edit in
            MessageEditor(edit: edit, runtime: runtime)
        }
    }

    /// The context menu's items, from value snapshots with weak captures: the AppKit menu
    /// outlives the right-click, so its callbacks must not retain the row.
    private static func messageActions(
        text: String,
        canRevert: Bool,
        confirmRevert: Binding<Bool>,
        onBranch: (@MainActor () -> Void)? = nil,
        selection: SelectionCopy
    ) -> [RowAction] {
        var items = copyActions(text: text, selection: selection)
        var startsGroup = true
        if canRevert {
            items.append(RowAction(title: "Edit from here", symbol: "arrow.uturn.backward", startsGroup: startsGroup) { [confirm = confirmRevert] in
                confirm.wrappedValue = true
            })
            startsGroup = false
        }
        if let onBranch {
            items.append(RowAction(title: "Branch from here", symbol: "arrow.triangle.branch", startsGroup: startsGroup, action: onBranch))
        }
        return items
    }
}

/// Heads reporting back to their lead: their glyphs and names on a line, and their reports
/// in a popover off it. It sits on the user's side, since that is where the lead reads it from,
/// but reads as the team's, not the user's. A note from Hydra itself (heads held back, the
/// team's work merged) takes the same row with the Hydra mark in the glyphs' place; a note
/// that leads with the merge request's address links to it from the pill.
struct HydraReportRow: View {
    let message: UserMessage
    let runtime: ThreadRuntime
    @Environment(AppModel.self) private var model

    @State private var isShowingReport = false
    @State private var headIDs: [String: UUID] = [:]
    @State private var digestCache = DigestCache()

    /// Caches the parsed digest by source text so `body` and the pre-warm `.task`
    /// never parse the same report twice.
    @MainActor
    private final class DigestCache {
        private var text: String?
        private var digest: HydraReportDigest?

        func parse(_ text: String) -> HydraReportDigest {
            if self.text == text, let digest { return digest }
            let parsed = HydraReportDigest.parse(text)
            self.text = text
            self.digest = parsed
            return parsed
        }
    }

    var body: some View {
        let personas = (message.hydraHeads ?? []).map(HydraRoster.persona(at:))
        let names = personas.map(\.name)
        // A note from Hydra itself says what it is on its first line; the rest is the message.
        // That line ends like a sentence, and the pill reads it as a label.
        // A heads' report keeps its full text for the popover, but the pill reads a
        // short human summary with the heads first, never the file-heavy detail.
        let parts = message.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
        let review = Self.review(in: message.text)
        let title = review.map { String(format: Chrome.localized("Independent review by %@"), $0.reviewer) } ?? (personas.isEmpty ? Self.withoutTrailingStop(parts.first.map(String.init) ?? Chrome.localized("Sub-agents")) : Self.reportSummary(names: names, text: message.text, digest: digestCache.parse(message.text)))
        let body = review?.findings ?? (personas.isEmpty ? String(parts.count > 1 ? parts[1] : "").trimmed : message.text)
        // A merge note puts the merge request's address on the body's first line: that becomes
        // a link on the pill, and the chevron stays only for what the note says after it.
        let link = personas.isEmpty ? Self.leadingURL(in: body) : nil
        let details = link == nil ? body : Self.withoutFirstLine(body)
        // The link is a control of its own beside the button, never inside its label: a
        // link nested in a button takes the button's clicks on macOS, and the text
        // stopped opening the popover.
        HStack(spacing: 8) {
            Button {
                guard !details.isEmpty else { return }
                if !isShowingReport {
                    headIDs = Self.resolveHeadIDs(for: message.hydraHeads ?? [], leadID: runtime.threadID, model: model)
                }
                isShowingReport.toggle()
            } label: {
                HStack(spacing: 8) {
                    // The mark takes a glyph's slot, so both rows sit the same in the pill.
                    // (Only one or the other: an empty stack would still keep its spacing.)
                    if personas.isEmpty {
                        HydraMarkImage()
                            .foregroundStyle(Chrome.secondaryText)
                            .frame(width: 18, height: 18)
                    } else {
                        HStack(spacing: -4) {
                            ForEach(Array(personas.enumerated()), id: \.offset) { _, persona in
                                HydraGlyph(persona: persona, size: 18)
                            }
                        }
                    }
                    Text(verbatim: title)
                        .foregroundColor(Chrome.primaryText.opacity(0.9))
                        .font(.chat(.callout, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !details.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.chat(.caption2, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(details.isEmpty)
            .help(Text(verbatim: details.isEmpty ? "" : Chrome.localized("Show the message")))
            .badgePopover(isPresented: $isShowingReport) {
                // Reports from heads draw the digest; a merge note draws its own card;
                // every other note keeps the markdown view.
                if let link, let request = MergeRequestLink(url: link), let note = HydraMergeNote.parse(details, link: request) {
                    HydraMergePopover(note: note)
                } else if !personas.isEmpty {
                    // The badge's popover hosts its content outside this view tree, so the
                    // app model the cards open threads through must be passed in.
                    HydraReportsPopover(title: title, text: body, personas: personas, headIDs: headIDs)
                        .environment(model)
                } else {
                    HydraReportPopover(text: body)
                }
            }
            if let link {
                Link(destination: link) {
                    Text("Open")
                        .font(.chat(.caption, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .help("Open in the browser")
            }
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        .padding(.trailing, TimelineMetrics.pillTrailing)
        .padding(.vertical, TimelineMetrics.pillVertical)
        .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        // The report parses off the main thread as the pill appears, so the tap that
        // opens it finds the blocks ready rather than parsing the whole batch first. A
        // heads' report is read one head at a time, so it is each head's body that warms.
        .task(id: body) {
            guard !details.isEmpty else { return }
            let texts = personas.isEmpty ? [body] : digestCache.parse(body).heads.map(\.body)
            try? await MarkdownView.warm(texts)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 96)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    /// Maps each reporting `.tivano` head's roster name to its thread ID; `.native` heads
    /// have no own transcript and are skipped.
    private static func resolveHeadIDs(for indices: [Int], leadID: UUID, model: AppModel) -> [String: UUID] {
        let wanted = Set(indices)
        guard !wanted.isEmpty else { return [:] }
        var ids: [String: UUID] = [:]
        for thread in model.hydraTeam(of: leadID) {
            guard let info = thread.hydra, info.kind == .tivano, wanted.contains(info.index) else { continue }
            if ids[info.persona.name] == nil {
                ids[info.persona.name] = thread.id
            }
        }
        return ids
    }

    static func review(in text: String) -> (reviewer: String, findings: String)? {
        guard text.hasPrefix("[Hydra] Review") else { return nil }
        let lines = text.components(separatedBy: "\n")
        let header = lines.first ?? ""
        let prefix = "[Hydra] Review: an independent review by "
        let reviewer = header.hasPrefix(prefix)
            ? String(header.dropFirst(prefix.count)).components(separatedBy: " of this job").first ?? Chrome.localized("Sub-agents")
            : Chrome.localized("Sub-agents")
        let body = lines.dropFirst().joined(separator: "\n").trimmed
        let bodyLines = body.components(separatedBy: "\n")
        if let separator = bodyLines.indices.first(where: { index in
            bodyLines[index].trimmed == "---"
                && bodyLines.dropFirst(index + 1).first(where: { !$0.trimmed.isEmpty })?.trimmed.hasPrefix("For the lead:") == true
        }) {
            return (reviewer, bodyLines[..<separator].joined(separator: "\n").trimmed)
        }
        let findings = body.components(separatedBy: "\n\nFor each finding, write one line").first ?? body
        return (reviewer, findings.trimmed)
    }

    /// The title without the one full stop a note's first line ends on.
    nonisolated static func withoutTrailingStop(_ title: String) -> String {
        title.hasSuffix(".") ? String(title.dropLast()) : title
    }

    /// The pill for heads reporting back: just who is done, since the report itself is
    /// one tap away in the popover. "Hank is done", "Hank and Walter are done"; a head
    /// whose `## Name: task (failed)` section says otherwise is named with its outcome
    /// instead, so a failure never hides behind "done".
    private static func reportSummary(names: [String], text: String, digest: HydraReportDigest) -> String {
        let flagged = digest.heads.filter { $0.flags.flagsSomething }
        if let head = flagged.first {
            return flagged.count == 1
                ? String(format: Chrome.localized("%@ reported open points"), head.name)
                : String(format: Chrome.localized("%d sub-agents reported open points"), flagged.count)
        }
        if digest.heads.contains(where: \.reportFormatMissing) { return Chrome.localized("Report format not followed.") }
        let outcomes = reportOutcomes(in: text)
        let done = names.filter { outcomes[$0] == nil }
        let others = names.filter { outcomes[$0] != nil }
        var parts: [String] = []
        if !done.isEmpty {
            parts.append(String(format: Chrome.localized(done.count == 1 ? "%@ is done" : "%@ are done"), list(done)))
        }
        for name in others {
            parts.append(String(format: Chrome.localized(outcomes[name] == "stopped" ? "%@ stopped" : "%@ failed"), name))
        }
        let joined = parts.dropFirst().reduce(parts.first ?? "") { String(format: Chrome.localized("%@, %@"), $0, $1) }
        return TextCleanup.singleLine(joined, limit: 140)
    }

    /// "Hank", "Hank and Walter", "Hank, Walter and Ada".
    private static func list(_ names: [String]) -> String {
        if names.count <= 1 { return names.first ?? "" }
        return names.dropLast().joined(separator: Chrome.localized(", ")) + Chrome.localized(" and ") + (names.last ?? "")
    }

    /// Each head's outcome off its `## Name: task (failed)` / `(stopped)` section, by
    /// name; a head that finished has no entry.
    private static func reportOutcomes(in text: String) -> [String: String] {
        var outcomes: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("## "), let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[line.index(line.startIndex, offsetBy: 3)..<colon]).trimmingCharacters(in: .whitespaces)
            let lower = line[colon...].lowercased()
            if lower.contains("(failed") { outcomes[name] = "failed" }
            else if lower.contains("(stopped") { outcomes[name] = "stopped" }
        }
        return outcomes
    }

    /// The address on the body's first line, when that line is an address and nothing else.
    nonisolated static func leadingURL(in body: String) -> URL? {
        guard let line = body.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces),
              line.lowercased().hasPrefix("http://") || line.lowercased().hasPrefix("https://"),
              !line.contains(where: \.isWhitespace) else { return nil }
        return URL(string: line)
    }

    /// The body past its first line: what a note says after the address it leads with.
    nonisolated static func withoutFirstLine(_ body: String) -> String {
        guard let newline = body.firstIndex(where: \.isNewline) else { return "" }
        return String(body[newline...]).trimmed
    }
}

struct BackgroundTasksWorkingRow: View {
    let descriptions: [String]

    private var label: String {
        let first = descriptions.first ?? Chrome.localized("a background command")
        return descriptions.count > 1
            ? String(format: Chrome.localized("Waiting on a background task: %@ and %lld more"), first, descriptions.count - 1)
            : String(format: Chrome.localized("Waiting on a background task: %@"), first)
    }

    var body: some View {
        HStack(spacing: 8) {
            MiniSpinner(cellSize: 2.4)
            Text(verbatim: label)
                .font(.chat(.callout))
                .foregroundStyle(Chrome.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Sub-agents at work that no floating panel shows: with panels Off a plain helper runs
/// outside any panel, and heads keep working while their panel is hidden. The timeline
/// keeps this pill as its last row, so the reader always sees who is still out and can
/// open their panel from the stream instead of hunting for them in the sidebar.
struct HelpersWorkingRow: View {
    @Environment(AppModel.self) private var model
    let runtime: ThreadRuntime

    /// Whether the timeline should append the pill: some helper of this chat at work
    /// without a visible panel (panels Off, or a panel closed while it works).
    @MainActor
    static func shows(runtime: ThreadRuntime, model: AppModel) -> Bool {
        !hidden(runtime: runtime, model: model).isEmpty
    }

    /// The working helpers no panel shows, newest first.
    @MainActor
    static func hidden(runtime: ThreadRuntime, model: AppModel) -> [ChatThread] {
        model.children(of: runtime.threadID)
            .filter { helper in
                guard !helper.isArchived else { return false }
                guard let helperRuntime = model.existingRuntime(for: helper.id),
                      helperRuntime.isRunning || helperRuntime.isHydraMerging else { return false }
                return helper.isHydraHead ? runtime.isHydraPanelHidden : !helper.isInPanel
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        let helpers = Self.hidden(runtime: runtime, model: model)
        if let first = helpers.first {
            let title = helpers.count == 1
                ? String(format: Chrome.localized("%@ is working"), Self.name(of: first))
                : String(format: Chrome.localized("%d sub-agents working"), helpers.count)
            let personas = helpers.compactMap(\.hydra?.persona).prefix(3)
            Button {
                if first.isHydraHead {
                    if runtime.isHydraPanelHidden { HydraButton.togglePanel(model: model, runtime: runtime) }
                } else {
                    model.showSubagentPanel(first.id)
                }
            } label: {
                HStack(spacing: 8) {
                    if personas.isEmpty {
                        Image(systemName: "person.2")
                            .font(.chat(.caption, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .frame(width: 18, height: 18)
                    } else {
                        HStack(spacing: -4) {
                            ForEach(Array(personas.enumerated()), id: \.offset) { _, persona in
                                HydraGlyph(persona: persona, size: 18)
                            }
                        }
                    }
                    Text(verbatim: title)
                        .foregroundColor(Chrome.primaryText.opacity(0.9))
                        .font(.chat(.callout, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    MiniSpinner(cellSize: 2.4)
                    Image(systemName: "chevron.right")
                        .font(.chat(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .padding(.leading, TimelineMetrics.pillLeading)
                .padding(.trailing, TimelineMetrics.pillTrailing)
                .padding(.vertical, TimelineMetrics.pillVertical)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: Chrome.localized("Show the sub-agent panel")))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityHint(Text(verbatim: Chrome.localized("Show the sub-agent panel")))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 96)
            .transition(.softAppear)
        }
    }

    private static func name(of helper: ChatThread) -> String {
        if let persona = helper.hydra?.persona { return persona.name }
        let title = helper.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? Chrome.localized("Sub-agent") : title
    }
}

struct HydraHeadsWorkingRow: View {
    @Environment(AppModel.self) private var model
    let heads: [Int]
    let runtime: ThreadRuntime

    var body: some View {
        // Read through this thread's own cells (`helpers(of:)` holds every unarchived head,
        // in the panel or not), the same list as `hydraTeam(of:)` without its scan of
        // `model.threads`: a write to some other chat never re-renders these pills.
        let team = model.helpers(of: runtime.threadID)
            .filter(\.isHydraHead)
        let infos = Dictionary(team.compactMap(\.hydra).map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        let finished = heads.compactMap { infos[$0] }
        // Every pill starts at the same left edge, glyphs in one column, whatever its
        // width: trailing alignment hung each narrower pill off the widest one's right
        // edge, and a head coming or going moved them all.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(finished, id: \.index) { head in
                FinishedHeadPill(head: head)
                    .transition(.settleGlide)
            }
        }
        .animation(.smooth(duration: 0.3), value: finished.map(\.index))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 96)
    }

    /// The finished heads whose report has not reached the lead yet: a finished head whose
    /// batch still has a head at work, or — with no batch — a head that finished since the
    /// earliest running head set out, so heads done in an earlier turn stay out. Order is the caller's.
    static func finishedHeads(in threads: [ChatThread]) -> [HydraHeadInfo] {
        let infos = threads.compactMap(\.hydra)
        let running = infos.filter { $0.status == .running }
        guard !running.isEmpty else { return [] }
        let since = running.map(\.startedAt).min() ?? .distantPast
        return infos.filter { info in
            guard info.isFinished else { return false }
            guard let batch = info.batchID else { return (info.finishedAt ?? .distantPast) >= since }
            return running.contains { $0.batchID == batch }
        }
    }
}

/// A head finished while its batch still works: its outcome now, its report one tap away.
/// The working pill's small twin, without the shimmer.
private struct FinishedHeadPill: View {
    let head: HydraHeadInfo

    @State private var isShowingReport = false

    var body: some View {
        let title: String = switch head.status {
        case .failed: String(format: Chrome.localized("%@ failed"), head.persona.name)
        case .stopped: String(format: Chrome.localized("%@ was stopped"), head.persona.name)
        default: String(format: Chrome.localized("%@ finished working"), head.persona.name)
        }
        let outcome = Chrome.localizedAround(head.status == .failed ? "%@ failed" : (head.status == .stopped ? "%@ was stopped" : "%@ finished working"))
        Button {
            isShowingReport.toggle()
        } label: {
            HStack(spacing: 8) {
                HydraGlyph(persona: head.persona, size: 18, status: head.status)
                Text("\(Text(verbatim: outcome.before))\(HydraNameStyle.text(head.persona, base: Chrome.primaryText.opacity(0.75)))\(Text(verbatim: outcome.after))")
                    .font(.chat(.callout, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.chat(.caption2, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.leading, TimelineMetrics.pillLeading)
            .padding(.trailing, TimelineMetrics.pillTrailing)
            .padding(.vertical, TimelineMetrics.pillVertical)
            .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Show the report")
        .badgePopover(isPresented: $isShowingReport) {
            HydraHeadReportPopover(head: head)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
    }
}

/// A shimmer sweeping across the content on a loop: a narrow bright band sliding
/// left to right, masked to the content itself. Still when reduced motion is on.
private struct HydraShimmer: ViewModifier {
    @Environment(\.chatColumnVisibility) private var columnVisibility
    @State private var width: CGFloat = 0

    /// One pass of the band, from off the left edge to off the right.
    private static let sweep: TimeInterval = 1.8

    func body(content: Content) -> some View {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            content
        } else {
            // The band lives in a layer the size of the text and is masked to the text
            // there: masking the band alone would cut the text to the band's own width.
            let band = max(24, width / 3)
            content
                .onGeometryChange(for: CGFloat.self) { ($0.size.width * 2).rounded() / 2 } action: { newWidth in
                    if width != newWidth { width = newWidth }
                }
                .overlay {
                    // Thirty frames a second is enough for a band this soft, a quarter of the
                    // display's rate; and it holds still while the reader scrolls anywhere, so
                    // the mask pass below never lands on a scrolled frame.
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: ScrollActivity.shared.isScrolling || !columnVisibility.isShown || !FrontMonitor.shared.isVisible)) { context in
                        let phase = CGFloat(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.sweep) / Self.sweep)
                        Color.clear
                            .overlay(alignment: .leading) {
                                LinearGradient(
                                    stops: [
                                        .init(color: Chrome.primaryText.opacity(0), location: 0),
                                        .init(color: Chrome.primaryText.opacity(0.9), location: 0.5),
                                        .init(color: Chrome.primaryText.opacity(0), location: 1),
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: band)
                                .offset(x: -band + phase * (width + band))
                            }
                            .mask { content }
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}

/// The lead's brief to a head, as the report pill's twin: a small pill where the user's
/// message would sit, with the full brief one tap away in a popover. While the brief's
/// turn has no assistant output yet the head is still cooking, so the pill reads so with
/// the thinking shimmer; once the head has answered it reads as the brief.
struct HydraBriefRow: View {
    let message: UserMessage
    let entry: TimelineEntry
    let runtime: ThreadRuntime
    var hasOutput = false

    @State private var isShowingBrief = false

    var body: some View {
        let persona = runtime.thread?.hydra?.persona ?? HydraRoster.persona(at: 0)
        // Whether the brief's turn has another entry arrives as a precomputed flag from
        // `TimelineMeta`, so this row never subscribes to `runtime.entries`.
        let cooking = !hasOutput && runtime.isRunning
        let title = cooking
            ? String(format: Chrome.localized("%@ is starting to cook…"), persona.name)
            : String(format: Chrome.localized("%@'s brief"), persona.name)
        VStack(alignment: .trailing, spacing: 6) {
            if !message.attachments.isEmpty {
                AttachmentStrip(attachments: message.attachments)
            }
            Button {
                isShowingBrief.toggle()
            } label: {
                HStack(spacing: 8) {
                    HydraGlyph(persona: persona, size: 18, isRunning: cooking)
                    Group {
                        if cooking {
                            Text(verbatim: title)
                                .modifier(HydraShimmer())
                        } else {
                            Text(verbatim: title)
                        }
                    }
                    .font(.chat(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Image(systemName: "chevron.right")
                        .font(.chat(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .padding(.leading, TimelineMetrics.pillLeading)
                .padding(.trailing, TimelineMetrics.pillTrailing)
                .padding(.vertical, TimelineMetrics.pillVertical)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Show the brief")
            .badgePopover(isPresented: $isShowingBrief) {
                HydraBriefPopover(persona: persona, task: runtime.thread?.hydra?.task, text: message.text)
            }
            .accessibilityLabel(Text(title))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 96)
        .accessibilityElement(children: .contain)
    }
}

/// A head's report in the popover its pill opens: the markdown at reading width, scrolling
/// past the panel's height rather than pushing the timeline apart.
///
/// A batch of reports runs to tens of thousands of characters. The blocks are in place
/// before the popover's first layout (the pill parses them off the main thread as it
/// appears, so a tap finds them cached; a cold tap parses now), and `PopoverScroll`
/// lays them out once at the popover's width, so it opens at its final size instead of
/// growing after it is shown. They are built lazily, so opening costs the blocks on
/// screen rather than the whole report.
private struct HydraReportPopover: View {
    let text: String
    var width: CGFloat = 460
    private let blocks: [MarkdownBlock]

    @MainActor
    init(text: String, width: CGFloat = 460) {
        self.text = text
        self.width = width
        blocks = MarkdownView.blocks(for: text)
    }

    var body: some View {
        PopoverScroll(maxHeight: 460, width: width) {
            // Every block at once: the body is laid out whole to size the panel before it
            // opens, and a lazy stack measured differently once shown (see `PopoverScroll`).
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    MarkdownBlockView(block: block)
                        .equatable()
                }
            }
            // The note reads at the popover's own compact size.
            .font(.chat(.callout))
            .environment(\.markdownPointSize, TypeScale.shared.content(12))
            .environment(\.markdownDimmed, false)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: width)
    }
}

/// The lead's delegation block, the fenced `hydra` JSON at the end of its reply, as the
/// card it stands for: the mark, "Summoning heads", and under them one row per head with
/// the glyph of the head being summoned, its task, and the project it goes to when that
/// is not the chat's own. Never the JSON itself. The card reads the block as it streams
/// and adds each head as its brief closes; while nothing has closed yet, or when the
/// block cannot be read, it says the heads are being summoned and nothing more.
private struct HydraWaitsForBlockEndKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var hydraWaitsForBlockEnd: Bool {
        get { self[HydraWaitsForBlockEndKey.self] }
        set { self[HydraWaitsForBlockEndKey.self] = newValue }
    }
}

struct HydraDelegationBlock: View {
    @Environment(\.hydraWaitsForBlockEnd) private var waitsForBlockEnd
    let json: String
    var sent = false

    var body: some View {
        let reading = Self.reading(of: json)
        let preparing = waitsForBlockEnd && !reading.isComplete
        let delegations = preparing ? [] : reading.delegations
        let streaming = !reading.isComplete && !sent
        let hasContinuations = delegations.contains { $0.continueHead != nil }
        // The mark and the title share a line; the heads run under both, each glyph in
        // the mark's column, so the list reads from the card's own left edge.
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: TimelineMetrics.iconSpacing) {
                HydraMarkImage()
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(verbatim: waitsForBlockEnd && !sent ? Chrome.localized("Preparing the delegation…") : Self.title(for: delegations, streaming: streaming, sent: sent))
                    .font(.chat(.callout, weight: .medium))
                    .contentTransition(.opacity)
                if sent && !hasContinuations {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.chat(.callout, weight: .medium))
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel(Text(verbatim: Chrome.localized("Sent")))
                }
            }
            if !delegations.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(delegations.enumerated()), id: \.offset) { _, delegation in
                        headRow(delegation)
                    }
                    if streaming {
                        HStack(alignment: .center, spacing: TimelineMetrics.iconSpacing) {
                            Color.clear.frame(width: 16, height: 16)
                            Text("Writing the next brief…")
                                .font(.chat(.caption))
                                .foregroundStyle(Chrome.secondaryText)
                        }
                    }
                }
            }
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        .padding(.trailing, TimelineMetrics.pillTrailing)
        .padding(.vertical, TimelineMetrics.pillVertical)
        .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        .overlay {
            // Out: one wave of the accent flows through the card, as through the heads panel.
            if sent {
                DotFieldSweep(tint: Chrome.accentNSColor)
                    .clipShape(RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
                    .transition(.opacity)
            }
        }
        .animation(Chrome.panelSlide, value: sent)
        .animation(waitsForBlockEnd ? nil : Chrome.panelSlide, value: delegations.count)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
    }

    /// One head on its way: the glyph of the head the lead named (the mark when it named
    /// none), its task, and the project it goes to when the brief sends it elsewhere.
    private func headRow(_ delegation: HydraDelegation) -> some View {
        HStack(alignment: .center, spacing: TimelineMetrics.iconSpacing) {
            if let persona = Self.persona(named: delegation.continueHead ?? delegation.name) {
                HydraGlyph(persona: persona, size: 16)
                    .accessibilityLabel(Text(persona.name))
            } else {
                HydraMarkImage()
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            }
            Text(verbatim: delegation.continueHead.map { String(format: Chrome.localized("Sending %@ back: %@"), $0, delegation.task) } ?? delegation.task)
                .font(.chat(.caption))
                .foregroundStyle(Chrome.primaryText.opacity(0.75))
                .lineLimit(1)
                .truncationMode(.tail)
            if let project = Self.projectName(delegation.project) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.right")
                        .accessibilityHidden(true)
                    Text(verbatim: project)
                }
                .font(.chat(.caption2, weight: .medium))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
                .padding(.leading, 2)
                // Its own key: "in %@" already means a duration elsewhere in the catalog.
                .accessibilityLabel(Text("goes to \(project)"))
            }
        }
        .transition(.opacity)
    }

    /// "Summoning heads" while the briefs still stream; once the block has closed, how many
    /// are going (or went) out, the one head by name when the lead named it.
    private static func title(for delegations: [HydraDelegation], streaming: Bool, sent: Bool) -> String {
        if streaming || delegations.isEmpty { return Chrome.localized("Starting sub-agents") }
        let continuations = delegations.filter { $0.continueHead != nil }
        if let continuation = continuations.first {
            // `sent` marks the block consumed, before continuation acceptance is known.
            if delegations.count == 1 {
                return String(format: Chrome.localized("Sending %@ back to work"), continuation.continueHead ?? "")
            }
            let newHeads = delegations.count - continuations.count
            if newHeads == 0 { return String(format: Chrome.localized("Sending %d continuations"), continuations.count) }
            return String(format: Chrome.localized("Sending %d new sub-agents and %d continuations"), newHeads, continuations.count)
        }
        if delegations.count == 1 {
            if let persona = persona(named: delegations[0].name) { return String(format: Chrome.localized(sent ? "Started %@" : "Starting %@"), persona.name) }
            return Chrome.localized(sent ? "Started a sub-agent" : "Starting a sub-agent")
        }
        return String(format: Chrome.localized(sent ? "Started %d sub-agents" : "Starting %d sub-agents"), delegations.count)
    }

    /// The roster persona the lead announced for an entry, when it is a roster name.
    private static func persona(named name: String?) -> HydraPersona? {
        guard let name, !name.trimmed.isEmpty else { return nil }
        return HydraRoster.persona(named: name)
    }

    /// A project the brief names, as its name: a path reads as its last folder.
    private static func projectName(_ project: String?) -> String? {
        guard let project = project?.trimmed, !project.isEmpty else { return nil }
        let name = project.contains("/") ? (project as NSString).lastPathComponent : project
        return name.isEmpty ? project : name
    }

    /// The block read as far as it has streamed, by source: the reader is a single linear
    /// pass over the body and reads partial blocks on purpose, so every flush is cached
    /// and a finished block is the same card on every evaluation.
    @MainActor private static var readingCache = RecentCache<String, HydraPrompts.StreamedDelegations>(limit: 200)

    /// The entries whose briefs have closed so far, in the block's order, and whether the
    /// block itself has closed. The card reads the block as it streams and lists each
    /// head as its brief closes; nothing until the first entry's brace has closed.
    @MainActor
    private static func reading(of json: String) -> HydraPrompts.StreamedDelegations {
        if let cached = readingCache.value(for: json) { return cached }
        let reading = HydraPrompts.streamedDelegations(inBody: json[...])
        readingCache.insert(reading, for: json)
        return reading
    }
}

/// What the merge pill shows: the merge under way, or the note about how it went.
enum HydraMergePhase: Equatable {
    case merging
    case outcome(UserMessage)
}

/// A merge outcome note read for the pill: the title it leads with, the merge request's
/// address when the body leads with one, and what the note says past that.
private struct HydraMergeOutcome {
    let title: String
    /// The note past its title, for the popover.
    let body: String
    /// The merge request's address, when the body leads with one: a link beside the pill.
    let link: URL?
    /// What the note says after the address, if any: with none, the pill has no popover.
    let details: String

    init(_ message: UserMessage) {
        let parts = message.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
        title = HydraReportRow.withoutTrailingStop(parts.first.map(String.init) ?? Chrome.localized("Sub-agents"))
        body = String(parts.count > 1 ? parts[1] : "").trimmed
        link = HydraReportRow.leadingURL(in: body)
        details = link == nil ? body : HydraReportRow.withoutFirstLine(body)
    }
}

/// The merge's progress: a track of one dot per stage with the head above it, hopping to
/// the dot of the stage under way. Done, every dot lights and the head gives one small
/// bounce before the track fades and the head settles back to its resting size.
///
/// The whole track is one animatable drawing (`HydraMergeTrackBody`): the head's place on
/// the track, how far the outcome has lit the dots, and how far the head has settled are
/// three continuous values, and every frame is drawn from them. So a stage that changes
/// while the head is still in the air retargets the same motion instead of restarting it
/// from the ground, a jump over several dots arcs over each one, and the lift, the glide
/// and the size change can never fall out of step with each other.
struct HydraMergeTrack: View {
    enum Mode { case running, done, resting }

    let step: Int
    let count: Int
    let mode: Mode

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HydraMergeTrackBody(
            position: CGFloat(step),
            done: mode == .running ? 0 : 1,
            rest: mode == .resting ? 1 : 0,
            count: count,
            hops: !reduceMotion
        )
        .animation(.smooth(duration: 0.5), value: step)
        .animation(.smooth(duration: 0.45), value: mode)
    }
}

/// The track as drawn from its three continuous values; SwiftUI interpolates them.
private struct HydraMergeTrackBody: View, Animatable {
    /// The head's place along the track in dots: whole at rest on a dot, fractional in
    /// flight between two.
    var position: CGFloat
    /// 0 while the merge runs, 1 once it is over: lights the dots left to right and pops
    /// the head on the way.
    var done: CGFloat
    /// 0 on the track, 1 settled: the track fades and the head grows to its resting size.
    var rest: CGFloat
    let count: Int
    let hops: Bool

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(position, AnimatablePair(done, rest)) }
        set { position = newValue.first; done = newValue.second.first; rest = newValue.second.second }
    }

    private static let dot: CGFloat = 4
    private static let gap: CGFloat = 3
    private static let headSize: CGFloat = 12
    private static let restingSize: CGFloat = 18
    private static let height: CGFloat = 20
    private static let lift: CGFloat = 4

    private var trackWidth: CGFloat {
        CGFloat(count) * Self.dot + CGFloat(count - 1) * Self.gap
    }

    private static func dotCentre(_ i: CGFloat) -> CGFloat {
        i * (dot + gap) + dot / 2
    }

    /// How lit dot `i` is: fully once the head has reached it, and otherwise as far as
    /// the outcome's wave has come, sweeping the track left to right as `done` rises.
    private func lit(_ i: Int) -> CGFloat {
        let reached: CGFloat = position + 0.35 >= CGFloat(i) ? 1 : 0
        let wave = min(max(done * CGFloat(count + 1) - CGFloat(i), 0), 1)
        return max(reached, wave)
    }

    var body: some View {
        // The head in flight arcs over every dot it crosses: the arc is zero at each whole
        // dot and highest half way, so a jump over several dots hops each one in turn.
        let arc = hops ? Self.lift * abs(sin(.pi * position)) : 0
        let side = Self.headSize + (Self.restingSize - Self.headSize) * rest
        let x = (Self.dotCentre(position) - Self.headSize / 2) * (1 - rest)
        let y = -arc * (1 - rest) + (Self.height - Self.restingSize) / 2 * rest
        // One pop as the outcome lands, up and back within the same rise of `done`.
        let pop = hops ? 1 + 0.18 * sin(.pi * min(done, 1)) : 1
        ZStack(alignment: .topLeading) {
            HStack(spacing: Self.gap) {
                ForEach(0..<count, id: \.self) { i in
                    Circle()
                        .fill(Chrome.overlay(0.28))
                        .overlay(Circle().fill(Chrome.accent).opacity(lit(i)))
                        .frame(width: Self.dot, height: Self.dot)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .opacity(1 - rest)
            HydraMarkImage()
                .foregroundStyle(Chrome.secondaryText)
                .frame(width: side, height: side)
                .scaleEffect(pop)
                .offset(x: x, y: y)
        }
        // Pinned to the leading edge: the dots keep their full width under the head even
        // once they have faded, so the stack stays as wide as the track while the frame
        // has shrunk to the resting head. Centred in it, the stack overhung the frame on
        // both sides and the settled head sat half outside the pill, a gap before the words.
        .frame(width: trackWidth + (Self.restingSize - trackWidth) * rest, height: Self.height, alignment: .topLeading)
    }
}

/// The team's work on its way to the remote once the lead has finished, and then the word
/// on how it went, in one pill in the report pill's frame. While the merge runs: the head on
/// its track of dots (see `HydraMergeTrack`) and the stage the merge is at right now (the
/// same words the sidebar shows). Merged, the track lights and the head settles. Once the outcome note lands: the note's title with its report
/// a tap away, and the merge request's link beside it. The timeline draws the pill under the
/// outcome note's own id from the first stage on (see `ThreadRuntime.hydraMergeNoteID`), so
/// this one row keeps its identity across the change and morphs: the contents crossfade
/// while the capsule glides to the new width. It holds no condition of its own.
struct HydraMergeRow: View {
    let runtime: ThreadRuntime
    let phase: HydraMergePhase

    @State private var isShowingReport = false
    @State private var flourish = false

    /// The one motion for anything in the pill changing: the stage's words, the time's
    /// digits, and the merging state giving way to the outcome.
    private static let change = Animation.smooth(duration: 0.3)

    var body: some View {
        let outcome: HydraMergeOutcome? = if case .outcome(let message) = phase { HydraMergeOutcome(message) } else { nil }
        let isMerging = outcome == nil
        // A merging pill for a merge that is over (the flag is down and no outcome note
        // has taken the pill's place) has nothing to say: it goes, rather than reading
        // "Merging…" for good. Observed here, so the flag going down takes it away.
        ZStack(alignment: .leading) {
            if isMerging, !runtime.isHydraMerging {
                EmptyView()
            } else {
                pill(outcome: outcome, isMerging: isMerging)
                    .transition(.settleGlide)
            }
        }
        .animation(.spring(Chrome.glideSpring), value: runtime.isHydraMerging)
    }

    private func pill(outcome: HydraMergeOutcome?, isMerging: Bool) -> some View {
        // The same stage words the sidebar shows beside its own spinner.
        let stage = MergeStageText.localized(runtime.hydraMergeStage ?? "Merging") + "…"
        // The stage alone, no clock: the merge's stages say what it is doing, and a
        // count of seconds beside them read as a stall.
        return HStack(spacing: 8) {
            // The track stays put through the change; the head opens the report like the title does.
            // Done, the head stands on the last dot: the merge clears its step as the
            // outcome note lands, so the runtime's own would send it back to the first.
            let mode = trackMode(outcome: outcome)
            let count = HydraMergeStage.allCases.count
            HydraMergeTrack(step: mode == .running ? (runtime.hydraMergeStep?.rawValue ?? 0) : count - 1, count: count, mode: mode)
                .contentShape(.rect)
                .onTapGesture {
                    guard let outcome, !outcome.details.isEmpty else { return }
                    isShowingReport.toggle()
                }
                .accessibilityHidden(true)
            // Only the contents of the current state take part in layout: a still copy of
            // them sizes the slot, and it changes over at once (an identity transition), so
            // the pill glides straight from the one width to the other. The contents on
            // show are drawn over that slot at their own size and clipped to it, the old
            // ones fading out as the new ones fade in; laid out side by side instead, the
            // two would hold the pill wide for the length of the fade.
            ZStack(alignment: .leading) {
                if let outcome {
                    outcomeLabel(outcome)
                        .transition(.identity)
                } else {
                    mergingLabel(stage: stage)
                        .transition(.identity)
                }
            }
            .hidden()
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    if let outcome {
                        outcomeControls(outcome)
                            .fixedSize()
                            .transition(.opacity)
                    } else {
                        mergingContent(stage: stage)
                            .fixedSize()
                            .transition(.opacity)
                    }
                }
            }
            // Room above and below for the stage words' lift, and a hair either side for
            // the controls' own edges, given back after the clip.
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
            .clipped()
            .padding(.horizontal, -2)
            .padding(.vertical, -6)
            // Scoped to the slot, so the shimmer's own frames beside it are never caught in
            // the transaction; the pill around it follows the slot's animated width.
            .animation(Self.change, value: isMerging)
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        .padding(.trailing, TimelineMetrics.pillTrailing)
        .padding(.vertical, TimelineMetrics.pillVertical)
        .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 96)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: outcome?.title ?? String(format: Chrome.localized("Merging the team's work: %@"), stage)))
        .onChange(of: isMerging) { wasMerging, merging in
            // Whether the work reached the remote is kept beside the note (its words are
            // localized), so the track lights on the outcome, not on its title.
            guard wasMerging, !merging, outcome != nil, runtime.hydraMergeSucceeded == true else { return }
            flourish = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1100))
                flourish = false
            }
        }
        // The report parses off the main thread as the pill appears, so the tap that
        // opens it finds the blocks ready rather than parsing the whole batch first.
        .task(id: outcome?.body) {
            guard let outcome, !outcome.details.isEmpty else { return }
            try? await MarkdownView.warm([outcome.body])
        }
    }

    private func trackMode(outcome: HydraMergeOutcome?) -> HydraMergeTrack.Mode {
        guard outcome != nil else { return .running }
        return flourish ? .done : .resting
    }

    // MARK: Merging

    /// The merging state as shown: the spinner, the stage with its shimmer, the time.
    private func mergingContent(stage: String) -> some View {
        HStack(spacing: 8) {
            // A new stage is a new text: the old one fades up and out as the new one fades in
            // from below, each with its own shimmer at its own width. A content transition
            // over the shimmer crossfaded the band's mask between the two lengths, so the
            // words tore mid-fade.
            //
            // Only the new words take part in layout: a hidden copy of them sizes the slot,
            // so the pill glides straight from the old width to the new one. The words on
            // show are drawn over that slot at their own size and clipped to it, so the
            // outgoing text neither holds the pill wide until its fade ends (it snapped
            // narrower afterwards) nor runs past the slot over the time beside it.
            Text(verbatim: stage)
                .font(.chat(.callout, weight: .medium))
                .hidden()
                .overlay(alignment: .leading) {
                    ZStack(alignment: .leading) {
                        Text(verbatim: stage)
                            .font(.chat(.callout, weight: .medium))
                            .foregroundStyle(Chrome.primaryText.opacity(0.9))
                            .modifier(HydraShimmer())
                            .fixedSize()
                            .id(stage)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 5)),
                                removal: .opacity.combined(with: .offset(y: -5))
                            ))
                    }
                }
                // Room above and below for the words' lift, given back after the clip.
                .padding(.vertical, 6)
                .clipped()
                .padding(.vertical, -6)
                // On the slot alone: the whole row's transaction would catch the shimmer's
                // next frame too and ease it, so the band hitched at every new stage.
                .animation(Self.change, value: stage)
        }
    }

    /// The merging state's still copy, for its size only: the spinner's slot and the
    /// words, in the font they show in.
    private func mergingLabel(stage: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: stage)
                .font(.chat(.callout, weight: .medium))
                .animation(Self.change, value: stage)
        }
    }

    // MARK: Outcome

    /// The outcome as shown: the title opens the report, the link opens the merge request.
    /// The link is a control of its own beside the button, never inside its label: a link
    /// nested in a button takes the button's clicks on macOS, and the text stopped opening
    /// the popover.
    private func outcomeControls(_ outcome: HydraMergeOutcome) -> some View {
        HStack(spacing: 8) {
            Button {
                guard !outcome.details.isEmpty else { return }
                isShowingReport.toggle()
            } label: {
                outcomeTitle(outcome)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(outcome.details.isEmpty)
            .help(Text(verbatim: outcome.details.isEmpty ? "" : Chrome.localized("Show the message")))
            .popover(isPresented: $isShowingReport, arrowEdge: .bottom) {
                // A merge note draws its own card; every other outcome keeps the markdown view.
                if let link = outcome.link, let request = MergeRequestLink(url: link), let note = HydraMergeNote.parse(outcome.details, link: request) {
                    HydraMergePopover(note: note)
                        .presentedChrome()
                } else {
                    HydraReportPopover(text: outcome.body)
                        .presentedChrome()
                }
            }
            if let link = outcome.link {
                Link(destination: link) {
                    openLabel
                }
                .help("Open in the browser")
            }
        }
    }

    /// The outcome's still copy, for its size only: the same title and link text without
    /// the controls around them, which add nothing to their size.
    private func outcomeLabel(_ outcome: HydraMergeOutcome) -> some View {
        HStack(spacing: 8) {
            outcomeTitle(outcome)
            if outcome.link != nil {
                openLabel
            }
        }
    }

    /// The title, and the chevron when there is a report behind it.
    private func outcomeTitle(_ outcome: HydraMergeOutcome) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: outcome.title)
                .font(.chat(.callout, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.tail)
            if !outcome.details.isEmpty {
                Image(systemName: "chevron.right")
                    .font(.chat(.caption2, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
    }

    private var openLabel: some View {
        Text("Open")
            .font(.chat(.caption, weight: .semibold))
            .foregroundStyle(Chrome.secondaryText)
    }
}

/// iMessage's outgoing bubble: rounded on three corners, the bottom-right one drawn out into
/// the little tail that curls back under the bubble. The shape only; the fill is the row's.
/// The tail's tip sits `tail` points past the body's trailing edge, at the very bottom.
struct UserBubble: Shape {
    static let cornerRadius: CGFloat = 18
    static let tail: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        let r = Self.cornerRadius
        let left = rect.minX
        let top = rect.minY
        let bottom = rect.maxY
        // The body's trailing edge; the tail reaches past it.
        let edge = rect.maxX - Self.tail
        var path = Path()
        path.move(to: CGPoint(x: left + r, y: top))
        path.addLine(to: CGPoint(x: edge - r, y: top))
        path.addArc(center: CGPoint(x: edge - r, y: top + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: edge, y: bottom - 11))
        // Out to the tip at the bottom corner, then curling back in under the body and
        // easing into the bottom edge.
        path.addCurve(
            to: CGPoint(x: edge + Self.tail, y: bottom),
            control1: CGPoint(x: edge, y: bottom - 1),
            control2: CGPoint(x: edge + Self.tail, y: bottom)
        )
        path.addCurve(
            to: CGPoint(x: edge - 7, y: bottom - 4),
            control1: CGPoint(x: edge, y: bottom + 0.5),
            control2: CGPoint(x: edge - 4, y: bottom - 1)
        )
        path.addCurve(
            to: CGPoint(x: edge - 21, y: bottom),
            control1: CGPoint(x: edge - 12, y: bottom),
            control2: CGPoint(x: edge - 16, y: bottom)
        )
        path.addLine(to: CGPoint(x: left + r, y: bottom))
        path.addArc(center: CGPoint(x: left + r, y: bottom - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: left, y: top + r))
        path.addArc(center: CGPoint(x: left + r, y: top + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

struct AssistantMessageRow: View {
    let entry: TimelineEntry
    /// The turn's summary, set only on the turn's last reply. Precomputed by the
    /// timeline, so rows never scan the thread.
    let summary: TurnSummary?
    let runtime: ThreadRuntime
    @State private var isHovering = false

    var body: some View {
        if case .assistant(let message) = entry.item.content {
            VStack(alignment: .leading, spacing: 2) {
                MarkdownView(text: message.text, isStreaming: message.isStreaming).equatable()
                // One side for both kinds of message: the summary sits on the trailing
                // edge, where the copy control used to be.
                HStack(spacing: 8) {
                    if let summary {
                        Text(TurnEndRow.label(for: summary))
                            .font(.chat(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                    }
                    Spacer(minLength: 8)
                }
                // Pinned to the hover line's room, so the row keeps it (and the gap math
                // below holds) with no copy button left to size it.
                .frame(height: TimelineMetrics.hoverLineHeight)
                .opacity(isHovering && !message.isStreaming ? 1 : 0)
            }
            .onHover { [hovering = $isHovering] isOver in
                withAnimation(.easeOut(duration: 0.12)) { hovering.wrappedValue = isOver }
            }
            .messageMenu(text: message.text, runtime: runtime, turnID: entry.turnID)
            // Same trade as the user row: the hover line's room stays inside the row
            // (so hovering it works and text never moves), but not in its height, so
            // the controls fill the gap below instead of adding to it. (2 = the
            // VStack's spacing above them.)
            .padding(.bottom, -(TimelineMetrics.hoverLineHeight + 2))
        }
    }

    /// The context menu's items, from value snapshots with weak captures: the AppKit menu
    /// outlives the right-click, so its callbacks must not retain the row.
    static func messageActions(
        text: String,
        runtime: ThreadRuntime,
        selection: SelectionCopy,
        onBranch: (@MainActor () -> Void)? = nil
    ) -> [RowAction] {
        let quoteSnapshot = selection.text ?? text
        var items = copyActions(text: text, selection: selection)
        items.append(RowAction(title: "Add to reply", symbol: "arrow.turn.down.left", startsGroup: true, confirms: "Added") { [weak runtime] in
            guard let runtime else { return }
            guard !runtime.draft.quotes.contains(where: { $0.text == quoteSnapshot }) else { return }
            runtime.draft.quotes.append(ReplyQuote(text: quoteSnapshot))
        })
        if let onBranch {
            items.append(RowAction(title: "Branch from here", symbol: "arrow.triangle.branch", action: onBranch))
        }
        return items
    }
}

private struct ReplyMessageMenuModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    let text: String
    let runtime: ThreadRuntime
    let turnID: UUID?

    func body(content: Content) -> some View {
        // Snapshots and weak refs only: the popover builder must not capture the
        // row, so the popover cannot pin the row's state storage after dismiss.
        content.rightClickPopover { [text, turnID, weak runtime, weak model] selection in
            guard let runtime else { return copyActions(text: text, selection: selection) }
            var onBranch: (@MainActor () -> Void)?
            if let turnID, let model, runtime.canBranch(at: .through(turnID: turnID)) {
                onBranch = branchAction(model: model, sourceID: runtime.threadID, point: .through(turnID: turnID))
            }
            return AssistantMessageRow.messageActions(
                text: text,
                runtime: runtime,
                selection: selection,
                onBranch: onBranch
            )
        }
    }
}

extension View {
    /// The right-click popover of a reply, opened at the pointer, wherever its text
    /// is shown: copy, quoting it into the chat box, and branching from its turn.
    /// Snapshots only: the popover builder must not capture the
    /// row, so the popover cannot pin the row's state storage after dismiss.
    func messageMenu(text: String, runtime: ThreadRuntime, turnID: UUID? = nil) -> some View {
        modifier(ReplyMessageMenuModifier(text: text, runtime: runtime, turnID: turnID))
    }
}

private struct FoldedAnswerView: View {
    private static let auditLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Tivano",
        category: "FoldedAnswerAudit"
    )

    @MainActor
    private final class HeightProbe {
        var lastMeasuredHeight: CGFloat?
    }

    private struct VisibilityReaction: ViewModifier {
        let visibility: ChatColumnVisibility
        let onChange: (Bool) -> Void

        func body(content: Content) -> some View {
            content.onChange(of: visibility.isShown) { _, shown in
                onChange(shown)
            }
        }
    }

    @Environment(\.chatColumnVisibility) private var columnVisibility
    let parts: [String]
    let turnID: UUID?
    let runtime: ThreadRuntime
    @State private var rebuildGeneration = 0
    @State private var consecutiveZeroRebuilds = 0
    @State private var zeroHeightCheckTask: Task<Void, Never>?
    @State private var heightProbe = HeightProbe()

    private func cancelZeroHeightCheck() {
        if let task = zeroHeightCheckTask {
            task.cancel()
            zeroHeightCheckTask = nil
        }
    }

    private func scheduleZeroHeightCheckIfNeeded(text: String) {
        guard columnVisibility.isShown else {
            cancelZeroHeightCheck()
            return
        }
        #if DEBUG
        if LinkTextView.debugHeightHealDisabled { return }
        #endif
        guard consecutiveZeroRebuilds < 2,
              zeroHeightCheckTask == nil,
              text.contains(where: { !$0.isWhitespace }) else { return }
        let attempt = consecutiveZeroRebuilds
        let charCount = text.count
        let turnLabel = turnID?.uuidString ?? "nil"
        zeroHeightCheckTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            zeroHeightCheckTask = nil
            guard columnVisibility.isShown else { return }
            Self.auditLog.fault("FoldedAnswerView zero-height: turnID=\(turnLabel, privacy: .public) chars=\(charCount, privacy: .public) attempt=\(attempt, privacy: .public)")
            consecutiveZeroRebuilds += 1
            rebuildGeneration &+= 1
        }
    }

    var body: some View {
        let text = parts.joined(separator: "\n\n")
        MarkdownView(text: text, parts: parts.count > 1 ? parts : nil).equatable()
            .onGeometryChange(for: CGFloat.self, of: { ($0.size.height * 2).rounded() / 2 }) { height in
                heightProbe.lastMeasuredHeight = height
                if height > 0.5 {
                    cancelZeroHeightCheck()
                    if consecutiveZeroRebuilds != 0 {
                        consecutiveZeroRebuilds = 0
                    }
                    return
                }
                scheduleZeroHeightCheckIfNeeded(text: text)
            }
            .id(rebuildGeneration)
            .modifier(VisibilityReaction(visibility: columnVisibility) { shown in
                if shown {
                    if let height = heightProbe.lastMeasuredHeight, height <= 0.5 {
                        scheduleZeroHeightCheckIfNeeded(text: text)
                    }
                } else {
                    cancelZeroHeightCheck()
                }
            })
            .onDisappear {
                cancelZeroHeightCheck()
            }
            .messageMenu(text: text, runtime: runtime, turnID: turnID)
    }
}

/// Consecutive tool calls, rendered inline with no card: a summary header
/// ("Edited files, ran commands") whose chevron collapses the rows. A group the
/// agent has moved on from (reply text follows it) starts collapsed, so past work
/// reads as one tappable line above the answer; the live group stays expanded.
/// A lone tool renders as its row alone.
struct WorkGroup: View {
    let entries: [TimelineEntry]
    let runtime: ThreadRuntime
    var workingDirectory: String?
    var startsCollapsed = false

    var body: some View {
        if entries.count == 1, let only = entries.first {
            ToolRow(entry: only, runtime: runtime, workingDirectory: workingDirectory)
        } else {
            ActivityTreeGroup(entries: entries, runtime: runtime, workingDirectory: workingDirectory, startsCollapsed: startsCollapsed)
        }
    }
}

/// A tool group's rows: only the two latest steps show, the rest fold under
/// one "N earlier steps" line until tapped. Shared by the expanded work group
/// and the running turn's working line.
struct WorkSteps: View {
    let entries: [TimelineEntry]
    let runtime: ThreadRuntime
    var workingDirectory: String?
    @Binding var showsAll: Bool
    @Environment(\.revealTimelineEnd) private var revealBox

    var body: some View {
        let hidden = showsAll ? 0 : max(0, entries.count - 2)
        if hidden > 0 {
            Button {
                withAnimation(.snappy(duration: 0.24)) {
                    showsAll = true
                    revealBox?.action()
                }
            } label: {
                HStack(spacing: TimelineMetrics.iconSpacing) {
                    Image(systemName: "ellipsis")
                        .font(.chat(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: TimelineMetrics.iconWidth)
                    Text(verbatim: hidden == 1 ? Chrome.localized("1 earlier step") : String(format: Chrome.localized("%d earlier steps"), hidden))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .font(.chat(.callout))
                .padding(.trailing, 12)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        ForEach(entries.suffix(entries.count - hidden)) { entry in
            if case .assistant(let message) = entry.item.content {
                // What the agent said between two steps, read as a step of the work: small
                // and dimmed like its thinking, in line with the tool rows.
                MarkdownView(text: message.text, isStreaming: message.isStreaming).equatable()
                    .foregroundStyle(Chrome.secondaryText)
                    .environment(\.markdownPointSize, TypeScale.shared.content(12))
                    .environment(\.markdownDimmed, true)
                    .padding(.leading, TimelineMetrics.iconWidth + TimelineMetrics.iconSpacing)
            } else {
                ToolRow(entry: entry, runtime: runtime, workingDirectory: workingDirectory)
            }
        }
    }
}

/// The heads a turn sent out, one tool row each, as a plain list: no header, no
/// chevron, never folded. Sits below the turn's steps and replies while the turn runs
/// and under the folded turn once it is over, so a head never disappears with the steps.
struct HydraHeadsList: View {
    let entries: [TimelineEntry]
    let runtime: ThreadRuntime
    var workingDirectory: String?

    var body: some View {
        // Badges, not lines of text: they stack closer than rows of text do.
        VStack(alignment: .leading, spacing: 8) {
            ForEach(entries) { entry in
                ToolRow(entry: entry, runtime: runtime, workingDirectory: workingDirectory)
            }
        }
    }
}

/// The "Edited files, ran commands" line above a tool group, derived from the
/// calls' kinds rather than their localized titles. First part capitalized, the
/// rest lowered, in a fixed kind order. A kind with a call still running reads
/// in the present tense ("Editing files, ran commands").
///
/// Main-actor isolated like the entries it reads: `TimelineEntry.item` lives on
/// the main actor, so this can only run where view bodies run.
@MainActor
enum WorkGroupSummary {
    private static let order: [ToolCall.Kind] = [.edit, .read, .command, .search, .web, .mcp, .agent, .other]

    static func text(for entries: [TimelineEntry]) -> String {
        // Kind → whether a call of it is still running, in one pass; this runs once a
        // second under the working indicator.
        var running: [ToolCall.Kind: Bool] = [:]
        for entry in entries {
            guard case .tool(let call) = entry.item.content else { continue }
            running[call.kind, default: false] = running[call.kind, default: false] || call.status == .running
        }
        var parts: [String] = []
        for kind in order {
            guard let isRunning = running[kind] else { continue }
            parts.append(label(for: kind, running: isRunning))
        }
        if parts.isEmpty { return Chrome.localized("Worked") }
        guard parts.count > 1 else { return parts[0] }
        let rest = parts.dropFirst().map { part -> String in
            guard let head = part.first else { return part }
            return String(head).lowercased() + String(part.dropFirst())
        }
        return ([parts[0]] + rest).joined(separator: Chrome.localized(", "))
    }

    private static func label(for kind: ToolCall.Kind, running: Bool) -> String {
        switch kind {
        case .edit: Chrome.localized(running ? "Editing files" : "Edited files")
        case .read: Chrome.localized(running ? "Reading files" : "Read files")
        case .command: Chrome.localized(running ? "Running commands" : "Ran commands")
        case .search: Chrome.localized(running ? "Searching" : "Searched")
        case .web: Chrome.localized(running ? "Browsing" : "Browsed")
        case .mcp: Chrome.localized(running ? "Calling tools" : "Called tools")
        case .agent: Chrome.localized(running ? "Delegating tasks" : "Delegated tasks")
        case .other: Chrome.localized(running ? "Using tools" : "Used tools")
        }
    }
}

struct ToolRow: View {
    @Environment(AppModel.self) private var model
    let entry: TimelineEntry
    let runtime: ThreadRuntime
    var workingDirectory: String?
    @State private var fallbackExpanded = false
    @Environment(\.timelineBlockID) private var blockID
    private var disclosureID: String { blockID + "/tool/\(entry.id)" }
    private var isExpanded: Bool {
        get { revealBox?.presentation.disclosures[disclosureID] ?? fallbackExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[disclosureID] = newValue }
            else { fallbackExpanded = newValue }
        }
    }
    /// The row's label (icon through chevron), so the changes popover hangs from the
    /// text that was tapped, and the panel that shows an image the agent looked at.
    /// Both are made on first use: a thread holds hundreds of tool rows, and building a
    /// popover and an anchor view for each of them is work the scroll pays for a panel
    /// almost none of them ever opens.
    @State private var preview = AttachmentPreviewSlot()
    /// Whether the pointer has been on the row's label, which is when its anchor view is
    /// mounted. A click always follows a hover, and hovering is off while the timeline
    /// scrolls, so a row scrolling past never mounts one. Once mounted it stays: a popover
    /// is positioned against this view, and taking it away under an open one closes it.
    @State private var needsAnchor = false
    /// Whether the steps popover of the head this row sent out is open.
    @State private var isShowingHead = false
    @Environment(\.revealTimelineEnd) private var revealBox
    @Environment(\.activityTreeStyle) private var treeStyle

    var body: some View {
        if case .tool(let call) = entry.item.content {
            // A row that carries a diff never unfolds: the diff opens in the changes
            // popover, below the row's label. A read of an image opens the image itself
            // the same way, whatever text came with it, and so does any other row with an
            // image and nothing else to show. Only a row whose content is its own output
            // (a command's text, a tool's detail) still expands in place.
            let edits = call.edits.filter { !$0.path.isEmpty }
            let opensDiff = !edits.isEmpty
            let imagePath = opensDiff ? nil : PreviewImages.resolveToolImagePath(for: call, workingDirectory: workingDirectory)
            let showsOutput = !opensDiff && (!call.output.isEmpty || !(call.detail ?? "").isEmpty)
            let opensImage = imagePath != nil && (call.kind == .read || !showsOutput)
            let opensPopover = opensDiff || opensImage
            // A row that sent out a head opens the head's steps in a popover of its own,
            // never its raw tool output.
            let headID = call.kind == .agent ? runtime.hydraHead(forTool: entry.id) : nil
            let opensHead = headID != nil
            // A call with no change to show, no image and no output of its own has
            // nothing to open. Rendered as a line of text rather than a control, so the
            // pointer and VoiceOver both treat it as what it is.
            let isTappable = opensPopover || opensHead || showsOutput
            // Values and weak boxes only below: the button action must not keep this
            // row's entry (and its text) alive through menus and hovers.
            let turn = entry.turnID
            let diffEdits = edits
            let slot = preview
            let rt = runtime
            VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                if isTappable {
                    Button {
                        [weak slot, weak rt, revealBox, presented = $isShowingHead, expanded = Binding(get: { isExpanded }, set: { isExpanded = $0 })] in
                        if opensHead {
                            presented.wrappedValue.toggle()
                        } else if opensDiff {
                            guard let view = slot?.anchor.value else { return }
                            rt?.showDiff(on: view, edge: .minY, turn: turn, focusEdits: diffEdits)
                        } else if opensImage, let imagePath {
                            slot?.panel.toggle(PreviewImages.attachment(for: imagePath), over: slot?.anchor.value, edge: .minY)
                        } else {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                expanded.wrappedValue.toggle()
                                if expanded.wrappedValue { revealBox?.action() }
                            }
                        }
                    } label: {
                        line(call: call, imagePath: imagePath, opensPopover: opensPopover, opensHead: opensHead, showsOutput: showsOutput)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: helpText(opensDiff: opensDiff, opensImage: opensImage, opensHead: opensHead, showsOutput: showsOutput)))
                } else {
                    line(call: call, imagePath: imagePath, opensPopover: opensPopover, opensHead: opensHead, showsOutput: showsOutput)
                }
                if isExpanded, showsOutput, !opensImage {
                    ToolDetailView(call: call, disclosureID: disclosureID, workingDirectory: workingDirectory)
                        .padding(.trailing, 12)
                }
                if let images = call.images, !images.isEmpty, !(call.kind == .read && imagePath != nil) {
                    AttachmentStrip(attachments: images, medium: true)
                }
            }
            .onDisappear { [weak slot] in slot?.close() }
        }
    }

    /// The head a delegation call is sending out, read from the call itself before its
    /// thread is linked: a roster name leading the title ("Pip: the merge popover") names
    /// the face; otherwise the team's first face stands in and the row speaks of "a head".
    /// The task is the title past the name.
    private static func departingHead(for call: ToolCall) -> (persona: HydraPersona, name: String?, task: String) {
        let title = call.title.trimmed
        // "Subagent" and the like are the tool's own word for itself, not a task.
        let generic: Set<String> = ["subagent", "agent", "task", ""]
        if let colon = title.firstIndex(of: ":") {
            let name = String(title[..<colon]).trimmed
            if let persona = HydraRoster.persona(named: name) {
                let task = String(title[title.index(after: colon)...]).trimmed
                return (persona, persona.name, task)
            }
        }
        return (HydraRoster.persona(at: 0), nil, generic.contains(title.lowercased()) ? "" : title)
    }

    /// What the departing row says: on its way, out, or never sent.
    private static func departureLabel(for call: ToolCall, name: String?, task: String) -> String {
        let who = name ?? Chrome.localized("a sub-agent")
        let template = switch call.status {
        case .running: "Sending out %@"
        case .failed: "Could not send out %@"
        default: "Sent out %@"
        }
        if task.isEmpty { return String(format: Chrome.localized(template), who) }
        return String(format: Chrome.localized(template + ": %@"), who, task)
    }

    /// The glyph's badge for a departing row: nothing on its way, the outcome once known.
    private static func departureStatus(for call: ToolCall) -> HydraHeadInfo.Status? {
        switch call.status {
        case .running: return nil
        case .failed: return .failed
        default: return .completed
        }
    }

    /// The row itself: icon, text, stats and chevron, laid out the same whether or not
    /// the line can be tapped.
    @ViewBuilder
    private func line(call: ToolCall, imagePath: String?, opensPopover: Bool, opensHead: Bool, showsOutput: Bool) -> some View {
        // The slot alone: the hover responder and the anchor view must not keep this
        // row's entry (and its text) alive after it scrolls away.
        let previewSlot = preview
        // A row that sent out a head wears the head's glyph and name, in the badge the
        // finished turn's card and the working line wear, rather than as a line of text.
        let head = call.kind == .agent ? runtime.hydraHead(forTool: entry.id).flatMap { model.thread($0)?.hydra } : nil
        // Before the head's thread is linked to the call (the moment it goes out, or a
        // call that failed to send one), the row still wears a head's glyph and speaks of
        // sending it out: the name from the call's own title when it leads with one from
        // the roster, else the team's first face. Never a spinner and "Delegating Subagent".
        let departing: (persona: HydraPersona, name: String?, task: String)? = call.kind == .agent && head == nil ? Self.departingHead(for: call) : nil
        let mcp = ToolPresentation.mcpParts(call)
        let isBadge = head != nil || departing != nil || mcp != nil
        HStack(spacing: TimelineMetrics.iconSpacing) {
            HStack(spacing: isBadge ? 8 : TimelineMetrics.iconSpacing) {
                if let head {
                    HydraGlyph(persona: head.persona, size: treeStyle ? TimelineMetrics.iconWidth : 18, isRunning: call.status == .running && head.status == .running, status: head.status)
                } else if let departing {
                    HydraGlyph(persona: departing.persona, size: treeStyle ? TimelineMetrics.iconWidth : 18, isRunning: call.status == .running, status: Self.departureStatus(for: call))
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                } else if let mcp {
                    MCPGlyph(entry: mcp.entry, size: treeStyle ? TimelineMetrics.iconWidth : 18, isRunning: call.status == .running, status: call.status)
                } else {
                    ToolStatusIcon(call: call, symbol: imagePath != nil && call.kind == .read ? "photo" : nil)
                }
                // One text run after the icon, so the row reads as
                // icon + space + text instead of three spaced items.
                Text(verbatim: head.map { String(format: Chrome.localized(call.status == .running ? "Sending out %@: %@" : "Sent out %@: %@"), $0.persona.name, call.title) }
                    ?? departing.map { Self.departureLabel(for: call, name: $0.name, task: $0.task) }
                    ?? mcp.map { ToolPresentation.mcpLabel(entry: $0.entry, tool: $0.tool, running: call.status == .running) }
                    ?? ToolPresentation.label(for: call))
                    .font(isBadge ? .chat(.callout, weight: .medium) : .chat(.callout))
                    .foregroundStyle(isBadge ? AnyShapeStyle(Chrome.primaryText.opacity(0.9)) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let stats = ToolPresentation.stats(for: call) {
                    DiffStatLabel(additions: stats.additions, deletions: stats.deletions)
                }
                // Beside the subject, not out at the trailing edge: the chevron
                // belongs to the row's own text.
                if opensPopover || opensHead {
                    Image(systemName: "chevron.down")
                        .font(.chat(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                } else if showsOutput {
                    Image(systemName: "chevron.right")
                        .font(.chat(.caption2, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
            }
            .padding(.leading, isBadge && !treeStyle ? TimelineMetrics.pillLeading : 0)
            .padding(.trailing, isBadge ? TimelineMetrics.pillTrailing : 0)
            .padding(.vertical, isBadge && !treeStyle ? TimelineMetrics.pillVertical : 0)
            .background {
                if isBadge {
                    RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous)
                        .fill(.quaternary.opacity(0.32))
                }
            }
            .onHover { [needed = $needsAnchor] hovering in
                if hovering, !needed.wrappedValue { needed.wrappedValue = true }
            }
            .background {
                if opensPopover, needsAnchor {
                    AttachmentAnchorCapture { [weak previewSlot] in previewSlot?.setAnchor($0) }
                }
            }
            // On the text run (the badge), not the full-width row: hung from the row, the
            // popover's arrow pointed at the row's middle, well to the right of the words.
            .modifier(HeadStepsPopoverModifier(headID: opensHead ? runtime.hydraHead(forTool: entry.id) : nil, isPresented: $isShowingHead))
            Spacer(minLength: 8)
            if call.status == .failed, let exitCode = call.exitCode {
                Text("exit \(exitCode)")
                    .font(.chat(.caption).monospacedDigit())
                    .foregroundStyle(Chrome.danger)
            } else if call.status == .declined {
                Text("Declined")
                    .font(.chat(.caption))
                    .foregroundStyle(Chrome.warning)
            }
        }
        .font(.chat(.callout))
        .padding(.trailing, 12)
    }

    private func helpText(opensDiff: Bool, opensImage: Bool, opensHead: Bool, showsOutput: Bool) -> String {
        if opensHead { return Chrome.localized("Show the sub-agent's steps") }
        if opensDiff { return Chrome.localized("Show this change") }
        if opensImage { return Chrome.localized("Show the image") }
        guard showsOutput else { return "" }
        return Chrome.localized(isExpanded ? "Hide the output" : "Show the output")
    }
}

/// Hangs the head's steps popover from a row that sent out a head. A row that did not
/// mounts nothing: the popover, its state and its anchor exist only where they can open.
private struct HeadStepsPopoverModifier: ViewModifier {
    let headID: UUID?
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        if let headID {
            content.popover(isPresented: $isPresented, arrowEdge: .bottom) {
                HydraHeadStepsPopover(headID: headID)
                    .presentedChrome()
            }
        } else {
            content
        }
    }
}

/// What a head did, in plain text: its brief, then every step it took, then its report.
/// Reads the head's own runtime straight from the model, so the list grows while the
/// head still works.
struct HydraHeadStepsPopover: View {
    let headID: UUID
    @Environment(AppModel.self) private var model

    private static let width: CGFloat = 440
    private static let maxHeight: CGFloat = 520

    var body: some View {
        let hydra = model.thread(headID)?.hydra
        let steps = Self.steps(in: model.runtime(for: headID).entries)
        let report = hydra.flatMap { head -> String? in
            guard head.isFinished else { return nil }
            let text = HydraReportFlagsRows.withoutTrailingFlags((head.summary ?? "").trimmed)
            return text.isEmpty ? nil : text
        }
        PopoverScroll(maxHeight: Self.maxHeight) {
            VStack(alignment: .leading, spacing: 16) {
                if let hydra {
                    header(hydra)
                    if hydra.isFinished { HydraReportFlagsRows(head: hydra) }
                    if !hydra.task.isEmpty {
                        Text(verbatim: hydra.task)
                            .font(.chat(.callout))
                            .foregroundStyle(Chrome.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    sectionTitle("Steps")
                    if steps.isEmpty {
                        Text("No steps yet.")
                            .font(.chat(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                    } else {
                        ForEach(steps) { entry in
                            step(entry)
                        }
                    }
                }
                if let report {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle("Report")
                        Text(verbatim: report)
                            .font(.chat(.callout))
                            .foregroundStyle(Chrome.primaryText)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(16)
            .frame(width: Self.width, alignment: .leading)
        }
        .frame(width: Self.width)
    }

    /// The head's glyph and name, with where it stands on the trailing side.
    private func header(_ hydra: HydraHeadInfo) -> some View {
        HStack(alignment: .center, spacing: TimelineMetrics.iconSpacing) {
            HydraGlyph(persona: hydra.persona, size: 22, isRunning: hydra.status == .running, status: hydra.status)
            Text(verbatim: hydra.persona.name)
                .font(.chat(.headline))
                .foregroundStyle(Chrome.primaryText)
            Spacer(minLength: 12)
            Text(verbatim: Self.statusLine(for: hydra))
                .font(.chat(.caption))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(verbatim: Chrome.localized(title))
            .font(.chat(.caption, weight: .semibold))
            .foregroundStyle(Chrome.secondaryText)
    }

    /// One step, laid out like the timeline's own rows: the icon column, then the text.
    @ViewBuilder
    private func step(_ entry: TimelineEntry) -> some View {
        switch entry.item.content {
        case .tool(let call):
            let mcp = ToolPresentation.mcpParts(call)
            HStack(alignment: .firstTextBaseline, spacing: TimelineMetrics.iconSpacing) {
                Group {
                    if let mcp {
                        MCPGlyph(entry: mcp.entry, size: 14, isRunning: call.status == .running, status: call.status)
                    } else {
                        ToolStatusIcon(call: call)
                    }
                }
                .frame(width: TimelineMetrics.iconWidth)
                Text(verbatim: mcp.map { ToolPresentation.mcpLabel(entry: $0.entry, tool: $0.tool, running: call.status == .running) } ?? ToolPresentation.label(for: call))
                    .font(.chat(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let stats = ToolPresentation.stats(for: call) {
                    DiffStatLabel(additions: stats.additions, deletions: stats.deletions)
                }
            }
        case .assistant(let message):
            Text(verbatim: message.text)
                .font(.chat(.callout))
                .foregroundStyle(Chrome.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .user(let message):
            // A later brief: the lead steering the head on.
            Text(verbatim: message.text)
                .font(.chat(.callout))
                .foregroundStyle(Chrome.secondaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .notice(let notice):
            HStack(alignment: .firstTextBaseline, spacing: TimelineMetrics.iconSpacing) {
                Image(systemName: Self.noticeSymbol(for: notice.level))
                    .font(.chat(.caption))
                    .foregroundStyle(Self.noticeColor(for: notice.level))
                    .frame(width: TimelineMetrics.iconWidth)
                Text(verbatim: notice.message)
                    .font(.chat(.callout))
                    .foregroundStyle(Self.noticeColor(for: notice.level))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        default:
            EmptyView()
        }
    }

    /// "Working…" or the outcome, then the tool count and, once the head is done, how
    /// long it took.
    private static func statusLine(for hydra: HydraHeadInfo) -> String {
        let outcome: String = switch hydra.status {
        case .running: Chrome.localized("Working…")
        case .completed: Chrome.localized("Done")
        case .failed: Chrome.localized("Failed")
        case .stopped: Chrome.localized("Stopped")
        }
        var parts = [outcome]
        if hydra.toolCalls > 0 {
            parts.append(hydra.toolCalls == 1 ? Chrome.localized("1 tool") : String(format: Chrome.localized("%d tools"), hydra.toolCalls))
        }
        if let finishedAt = hydra.finishedAt {
            parts.append(RelativeTime.duration(finishedAt.timeIntervalSince(hydra.startedAt)))
        }
        return parts.joined(separator: " · ")
    }

    /// The entries worth a line: every tool call, reply and notice, and any brief after
    /// the first. The first user entry is the task itself, shown above; thinking, plans,
    /// todo lists and turn ends are the head's own bookkeeping.
    private static func steps(in entries: [TimelineEntry]) -> [TimelineEntry] {
        var sawBrief = false
        return entries.filter { entry in
            switch entry.item.content {
            case .user(let message):
                if !sawBrief {
                    sawBrief = true
                    return false
                }
                return !message.text.trimmed.isEmpty
            case .assistant(let message):
                return !message.text.trimmed.isEmpty
            case .tool, .notice:
                return true
            case .reasoning, .turnEnd, .plan, .todos:
                return false
            }
        }
    }

    private static func noticeSymbol(for level: Notice.Level) -> String {
        switch level {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.octagon"
        }
    }

    private static func noticeColor(for level: Notice.Level) -> Color {
        switch level {
        case .info: .secondary
        case .warning: Chrome.warning
        case .error: Chrome.danger
        }
    }
}

private struct ToolStatusIcon: View {
    let call: ToolCall
    /// Stands in for the kind's symbol: a photo for a read that looked at one.
    var symbol: String?

    var body: some View {
        Group {
            switch call.status {
            case .running:
                ProgressView()
                    .controlSize(.mini)
            case .failed:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Chrome.danger)
            case .declined:
                Image(systemName: "hand.raised.slash")
                    .foregroundStyle(Chrome.warning)
            case .completed:
                Image(systemName: symbol ?? ToolPresentation.symbol(for: call.kind))
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .font(.chat(.caption))
        .frame(width: TimelineMetrics.iconWidth)
    }
}

private struct ToolDetailView: View {
    let call: ToolCall
    let disclosureID: String
    var workingDirectory: String?
    @Environment(\.revealTimelineEnd) private var revealBox
    @State private var fallbackFullOutput = false
    private var showsFullOutput: Bool {
        get { revealBox?.presentation.disclosures[disclosureID + "/output"] ?? fallbackFullOutput }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[disclosureID + "/output"] = newValue }
            else { fallbackFullOutput = newValue }
        }
    }

    /// Tool output renders inline and collapsed: a nested scroll view inside the
    /// timeline's scroll view fights gestures and hitches, and materializing tens of
    /// thousands of characters at once is what made expanding feel laggy.
    private static let outputLineLimit = 30
    private static let nonNewlines = CharacterSet.newlines.inverted

    /// The output trimmed of surrounding newlines, cut to its first `outputLineLimit`
    /// lines unless `full`, and its line count, without copying the whole output.
    private static func preview(of output: String, full: Bool) -> (text: String, lines: Int) {
        let start = output.rangeOfCharacter(from: nonNewlines)?.lowerBound ?? output.endIndex
        let end = output.rangeOfCharacter(from: nonNewlines, options: .backwards)?.upperBound ?? start
        let trimmed = output[start..<end]
        var lineCount = 1
        var collapsedEnd = end
        for index in trimmed.utf8.indices where trimmed.utf8[index] == 0x0A {
            lineCount += 1
            if lineCount == outputLineLimit + 1 { collapsedEnd = index }
        }
        let visibleEnd = !full && lineCount > outputLineLimit ? collapsedEnd : end
        return (String(output[start..<visibleEnd]), lineCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
            if let imagePath = PreviewImages.resolveToolImagePath(for: call, workingDirectory: workingDirectory) {
                ToolImagePreview(path: imagePath)
            }
            if let detail = call.detail, !detail.isEmpty {
                Text(detail)
                    .font(.code(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .textSelection(.enabled)
                    .lineLimit(12)
            }
            ForEach(Array(call.edits.enumerated()), id: \.offset) { _, edit in
                if let diff = edit.diff, !diff.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(edit.path)
                            .font(.chat(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        DiffLinesView(file: DiffDetailCache.file(diff: diff, path: edit.path), showsLineNumbers: false)
                    }
                    .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                } else if !edit.path.isEmpty {
                    // An edit past a command's per-file patch limit keeps only its
                    // counts: the path and the reported counts still show.
                    HStack(spacing: 8) {
                        Text(edit.path)
                            .font(.chat(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                        Spacer(minLength: 8)
                        if edit.additions + edit.deletions > 0 {
                            DiffStatLabel(additions: edit.additions, deletions: edit.deletions)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                }
            }
            if !call.output.isEmpty {
                // A running command's row re-renders on every flush: trim, count lines and
                // find the collapsed prefix in index space, then allocate only the visible text.
                let (visible, lineCount) = Self.preview(of: call.output, full: showsFullOutput)
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    Text(visible)
                        .font(.code(.caption))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
                    if lineCount > Self.outputLineLimit {
                        Button(showsFullOutput ? Chrome.localized("Show less") : String(format: Chrome.localized("Show full output (%d lines)"), lineCount)) {
                            showsFullOutput.toggle()
                        }
                        .buttonStyle(.link)
                        .font(.chat(.caption))
                    }
                }
            }
        }
    }
}

/// Parsed per-file diffs for expanded tool rows. Parsing runs once per distinct diff,
/// so opening and closing a row is instant no matter how large the patch is.
private enum DiffDetailCache {
    @MainActor private static var cache = RecentCache<String, DiffFile>(limit: 60)

    @MainActor
    static func file(diff: String, path: String) -> DiffFile {
        let key = path + "\n" + diff
        if let hit = cache.value(for: key) { return hit }
        let parsed = DiffParser.parseHunks(diff, path: path)
        cache.insert(parsed, for: key)
        return parsed
    }
}

enum ToolPresentation {
    /// Titles a provider gives a call that carries no subject of its own, only the
    /// tool's own name ("Read file", "Run command", "Search the web"). The row's verb
    /// already says what happened, in the user's language, so the title goes instead of
    /// standing beside it in English. Matched whole, never on the word inside a path, a
    /// command or a search pattern. Bare nouns ("output", "page") stay out: a call on a
    /// file of that name would lose its subject.
    private static let restatingTitles: Set<String> = [
        "read", "read file", "read files", "read image", "view file",
        "file info", "get file info", "cat", "edit", "edit file", "edit files", "write",
        "write file", "write files", "create", "create file", "edit notebook", "apply patch",
        "patch", "multiedit", "search", "search files", "find files", "list files",
        "list directory", "list folder", "glob", "grep", "find", "fetch", "fetch page",
        "fetch url", "search the web", "web search", "browse", "browse page", "webfetch",
        "run command", "run shell command", "execute command", "shell command", "bash",
        "shell", "execute", "subagent", "agent", "task", "delegate",
        "use tool",
    ]

    /// Titles whose own action the row's kind has no verb for ("Monitor command",
    /// "Create pull request"): said whole, rather than after "Used".
    private static let actionTitles: [String: (running: String, done: String)] = [
        "create pull request": ("Creating a pull request", "Created a pull request"),
        "generate image": ("Generating an image", "Generated an image"),
        "sql query": ("Running a SQL query", "Ran a SQL query"),
        "stop shell": ("Stopping the shell task", "Stopped the shell task"),
        "monitor command": ("Monitoring the command", "Monitored the command"),
        "review": ("Reviewing the change", "Reviewed the change"),
    ]

    /// Titles the agent's own code already wrote in the user's language ("Shell tasks",
    /// "Stop shell", "Agent output"): said as they are, never behind another verb.
    private static let writtenTitles = ["Shell output", "Shell tasks", "Stop shell", "Agent output", "Image"]

    /// The row's text run: verb plus subject. Agents that title a call with the
    /// tool's own name ("Edit file", "Write file") would read "Edited Edit file" or
    /// "Editing Write file" — a leading word that only restates the kind goes, so it
    /// reads "Edited file".
    static func label(for call: ToolCall) -> String {
        let roots: [String] = switch call.kind {
        case .command: ["run", "bash", "shell", "exec", "execute", "command"]
        case .read: ["read", "view", "open", "cat"]
        case .edit: ["edit", "write", "multiedit", "create", "notebookedit", "apply_patch", "patch"]
        case .search: ["search", "grep", "glob", "find"]
        case .web: ["fetch", "webfetch", "websearch", "browse"]
        case .mcp: ["call"]
        case .agent: ["delegate", "agent", "task"]
        case .other: ["use"]
        }
        let fallback = call.kind == .other
            ? Chrome.localized(call.status == .running ? "Using tool" : "Used tool")
            : verb(for: call)
        let title = call.title.trimmed
        guard !title.isEmpty else { return fallback }
        let lowered = title.lowercased()
        if restatingTitles.contains(lowered) { return fallback }
        if let action = actionTitles[lowered] {
            return Chrome.localized(call.status == .running ? action.running : action.done)
        }
        if writtenTitles.contains(where: { Chrome.localized($0) == title }) { return title }
        // "Skill · brainstorming": the leading word names what kind of tool it was, in
        // the user's language; the name after it stays as the provider wrote it.
        if let range = title.range(of: " · ") {
            let prefix = String(title[..<range.lowerBound]).trimmed
            let rest = String(title[range.upperBound...]).trimmed
            if !rest.isEmpty, ["Skill", "Rule", "Command"].contains(prefix) { return Chrome.localized(prefix) + " · " + rest }
        }
        var subject = title
        let words = title.split(separator: " ", maxSplits: 1)
        if let first = words.first?.lowercased(), roots.contains(first) {
            subject = words.count > 1 ? String(words[1]) : ""
        }
        if let counted = countedFiles(subject) { subject = counted }
        if call.kind == .other, subject.trimmed.isEmpty { return fallback }
        return [verb(for: call), subject].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "3 files" left after the tool's own name ("Edit 3 files"): the count, from the
    /// same key the turn's card counts files with.
    private static func countedFiles(_ subject: String) -> String? {
        let words = subject.split(separator: " ")
        guard words.count == 2, let count = Int(words[0]), ["file", "files"].contains(words[1].lowercased()) else { return nil }
        return count == 1 ? Chrome.localized("1 file") : String(format: Chrome.localized("%d files"), count)
    }

    static func verb(for call: ToolCall) -> String {
        let running = call.status == .running
        return switch call.kind {
        case .command: Chrome.localized(running ? "Running" : "Ran")
        case .read: Chrome.localized(running ? "Reading" : "Read")
        case .edit: Chrome.localized(running ? "Editing" : "Edited")
        case .search: Chrome.localized(running ? "Searching" : "Searched")
        case .web: Chrome.localized(running ? "Browsing" : "Browsed")
        case .mcp: Chrome.localized(running ? "Calling" : "Called")
        case .agent: Chrome.localized(running ? "Delegating" : "Delegated")
        case .other: Chrome.localized(running ? "Using" : "Used")
        }
    }

    static func symbol(for kind: ToolCall.Kind) -> String {
        switch kind {
        case .command: "terminal"
        case .read: "doc.text"
        case .edit: "pencil"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .mcp: "puzzlepiece.extension"
        case .agent: "person.2"
        case .other: "wrench.and.screwdriver"
        }
    }

    static func stats(for call: ToolCall) -> (additions: Int, deletions: Int)? {
        guard !call.edits.isEmpty else { return nil }
        let additions = call.edits.reduce(0) { $0 + $1.additions }
        let deletions = call.edits.reduce(0) { $0 + $1.deletions }
        return additions + deletions > 0 ? (additions, deletions) : nil
    }

    static func mcpParts(_ call: ToolCall) -> (entry: MCPCatalogEntry, tool: String)? {
        guard call.kind == .mcp else { return nil }
        guard let range = call.title.range(of: " · ") else { return nil }
        let server = String(call.title[..<range.lowerBound]).trimmed
        let tool = String(call.title[range.upperBound...]).trimmed
        guard !server.isEmpty, !tool.isEmpty else { return nil }
        guard let entry = MCPCatalog.entry(matching: server) else { return nil }
        return (entry, tool)
    }

    static func mcpLabel(entry: MCPCatalogEntry, tool: String, running: Bool) -> String {
        "\(entry.name): \(tool)"
    }
}

struct PlanCard: View {
    let entry: TimelineEntry
    let runtime: ThreadRuntime

    @State private var isShowingPlan = false

    var body: some View {
        if case .plan(let plan) = entry.item.content {
            ChatBadge(
                title: Self.title(for: plan.state),
                caption: Self.caption(for: plan.state),
                showsChevron: !plan.markdown.isEmpty,
                needsAttention: Self.needsAttention(for: plan.state),
                isEnabled: !plan.markdown.isEmpty,
                isPresented: $isShowingPlan,
                glyph: {
                    if plan.state == .drafting {
                        WorkingSpinner(cellSize: 3).frame(width: 14)
                    } else {
                        Image(systemName: "list.bullet.clipboard").foregroundStyle(.tint)
                    }
                },
                detail: {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Plan").font(.chat(.headline))
                            Spacer()
                            CopyButton(text: plan.markdown)
                                .pointerStyle(.default)
                        }
                        PopoverScroll(maxHeight: 420) {
                            MarkdownView(text: plan.markdown, isStreaming: plan.state == .drafting).equatable()
                                .padding(.horizontal, 16)
                        }
                        if plan.state == .proposed {
                            // The controls stay where they are while the thread is busy, greyed
                            // rather than gone: a plan whose buttons vanish mid-turn reads as a
                            // plan that has already been dealt with.
                            let isBusy = runtime.pendingPlanApproval != nil || runtime.isRunning
                            HStack(spacing: 8) {
                                Button("Implement plan") {
                                    isShowingPlan = false
                                    runtime.implementPlan(entry.id)
                                }
                                .chromeGlassButtonStyle(prominent: true)
                                .pointerStyle(.default)
                                Button("Dismiss") {
                                    isShowingPlan = false
                                    runtime.dismissPlan(entry.id)
                                }
                                .chromeGlassButtonStyle()
                                .pointerStyle(.default)
                            }
                            .disabled(isBusy)
                            .help(Text(verbatim: isBusy ? Chrome.localized("Wait for the current turn to finish") : ""))
                        }
                    }
                    .padding(16)
                    .frame(width: 520)
                }
            )
        }
    }

    private static func title(for state: ProposedPlan.State) -> String {
        switch state {
        case .drafting: Chrome.localized("Writing a plan")
        case .proposed: Chrome.localized("Plan ready")
        case .accepted, .dismissed: Chrome.localized("Plan")
        }
    }

    private static func caption(for state: ProposedPlan.State) -> String? {
        switch state {
        case .drafting: nil
        case .proposed: Chrome.localized("Implement or dismiss")
        case .accepted: Chrome.localized("Approved")
        case .dismissed: Chrome.localized("Dismissed")
        }
    }

    private static func needsAttention(for state: ProposedPlan.State) -> Bool {
        state == .proposed
    }
}

struct TodoListRow: View {
    let entry: TimelineEntry

    var body: some View {
        if case .todos(let steps) = entry.item.content, !steps.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                    Text("\(steps.count { $0.status == .done }) of \(steps.count) done")
                }
                .font(.chat(.caption))
                .foregroundStyle(Chrome.secondaryText)
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: Self.symbol(for: step.status))
                            .foregroundStyle(step.status == .pending ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                        Text(step.text)
                            .foregroundStyle(step.status == .done ? .secondary : .primary)
                            .strikethrough(step.status == .done, color: .secondary)
                    }
                    .font(.chat(.callout))
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.32), in: .rect(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
            // The card hugs its longest step, like the badges: the row takes the
            // width (less the badges' trailing room) only to lead-align the card and
            // give long steps a line to wrap at.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 96)
            // One checklist per turn: updates rewrite these steps in place, so
            // checking an item off animates the same list instead of adding a row.
            .animation(.snappy(duration: 0.2), value: steps)
        }
    }

    private static func symbol(for status: TodoStep.Status) -> String {
        switch status {
        case .pending: "circle"
        case .active: "circle.dotted.circle"
        case .done: "checkmark.circle.fill"
        }
    }
}

struct NoticeRow: View {
    let entry: TimelineEntry

    var body: some View {
        if case .notice(let notice) = entry.item.content {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Self.symbol(for: notice.level))
                    .foregroundStyle(Self.color(for: notice.level))
                Text(notice.message)
                    .textSelection(.enabled)
                    .foregroundStyle(notice.level == .info ? .secondary : .primary)
            }
            .font(.chat(.callout))
            .padding(.leading, notice.level == .info ? 0 : TimelineMetrics.pillLeading)
            .padding(.trailing, notice.level == .info ? 0 : TimelineMetrics.pillTrailing)
            .padding(.vertical, notice.level == .info ? 0 : TimelineMetrics.pillVertical)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Self.background(for: notice.level), in: .rect(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        }
    }

    private static func symbol(for level: Notice.Level) -> String {
        switch level {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.octagon"
        }
    }

    /// The theme's own status colours, like every other warning and failure in the app,
    /// rather than the system orange and red.
    private static func color(for level: Notice.Level) -> Color {
        switch level {
        case .info: .secondary
        case .warning: Chrome.warning
        case .error: Chrome.danger
        }
    }

    private static func background(for level: Notice.Level) -> Color {
        switch level {
        case .info: .clear
        case .warning: Chrome.warning.opacity(0.1)
        case .error: Chrome.danger.opacity(0.1)
        }
    }
}

struct TurnEndRow: View {
    let summary: TurnSummary
    /// Whether the turn produced a reply. Set by the timeline; when true the duration
    /// lives on the reply's hover line instead.
    let hasReply: Bool
    let continueAction: (() -> Void)?
    let continueDisabled: Bool

    var body: some View {
        if !hasReply || continueAction != nil {
            HStack(spacing: 8) {
                if !hasReply {
                    Text(Self.label(for: summary))
                        .font(.chat(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                }
                if let continueAction {
                    Button(Chrome.localized("Continue"), action: continueAction)
                        .buttonStyle(.plain)
                        .font(.chat(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .disabled(continueDisabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func label(for summary: TurnSummary) -> String {
        let duration = RelativeTime.duration(summary.duration)
        return switch summary.status {
        case .completed, .running: String(format: Chrome.localized("Worked for %@"), duration)
        case .interrupted: String(format: Chrome.localized("Stopped after %@"), duration)
        case .failed: String(format: Chrome.localized("Failed after %@"), duration)
        }
    }
}

/// The quiet round control on a finished turn's line (revert, changes): a flat overlay
/// disc with a secondary glyph that comes up to full under the pointer. Solid accent
/// discs here shouted from every turn of every chat.
private struct MutedRoundGlyph: View {
    let symbol: String
    @State private var isHovering = false

    var body: some View {
        Image(systemName: symbol)
            .font(Chrome.iconFont)
            .foregroundStyle(isHovering ? Chrome.primaryText : Chrome.secondaryText)
            .frame(width: 28, height: 28)
            .background(Chrome.overlay(isHovering ? 0.18 : 0.1), in: .circle)
            .contentShape(.circle)
            .onHover { hovering in
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
    }
}

struct TurnFinishedBlock: View {
    let runtime: ThreadRuntime
    let turnID: UUID
    let summary: TurnSummary
    let userEntries: [TimelineEntry]
    /// Everything in the turn except the user message, the turn-end marker and
    /// reasoning. Pre-partitioned by the timeline, so rows never scan the thread.
    let content: [TimelineEntry]
    let workingDirectory: String?
    /// Whether the turn can be reverted right now. Decided by the timeline, which reads
    /// the provider and the turn list once for every row.
    let canUndo: Bool
    /// Whether the timeline reads chronologically: the turn
    /// opens on its full steps in arrival order and the chevron folds to the answer,
    /// rather than opening to the steps from the folded answer.
    let chronological: Bool
    let continueAction: (() -> Void)?
    let continueDisabled: Bool
    var turnHasOutput = true

    @Environment(\.timelineBlockID) private var blockID
    @State private var fallbackExpanded: Bool
    private var isExpanded: Bool {
        get { revealBox?.presentation.finished[turnID] ?? fallbackExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.finished[turnID] = newValue }
            else { fallbackExpanded = newValue }
        }
    }
    @State private var fallbackStepLimit = 60
    private var stepLimit: Int {
        get { revealBox?.stepLimits[turnID] ?? fallbackStepLimit }
        nonmutating set {
            if let revealBox { revealBox.stepLimits[turnID] = newValue }
            else { fallbackStepLimit = newValue }
        }
    }

    /// The paging row's words: the next page, or what is left when less than a page is.
    static func earlierStepsLabel(hidden: Int) -> String {
        let next = min(60, hidden)
        return next == hidden
            ? (hidden == 1 ? Chrome.localized("Show 1 earlier step") : String(format: Chrome.localized("Show %lld earlier steps"), hidden))
            : String(format: Chrome.localized("Show %lld earlier steps (%lld hidden)"), next, hidden)
    }

    init(runtime: ThreadRuntime, turnID: UUID, summary: TurnSummary, userEntries: [TimelineEntry], content: [TimelineEntry], workingDirectory: String?, canUndo: Bool, chronological: Bool, continueAction: (() -> Void)?, continueDisabled: Bool, turnHasOutput: Bool = true) {
        self.runtime = runtime
        self.turnID = turnID
        self.summary = summary
        self.userEntries = userEntries
        self.content = content
        self.workingDirectory = workingDirectory
        self.canUndo = canUndo
        self.chronological = chronological
        self.continueAction = continueAction
        self.continueDisabled = continueDisabled
        self.turnHasOutput = turnHasOutput
        _fallbackExpanded = State(initialValue: chronological)
    }
    @Environment(\.revealTimelineEnd) private var revealBox
    /// What the body last derived from the turn, keyed on identities, image-carrying tools
    /// and the fold. An object, so hits compare in place without allocating key arrays.
    @State private var derivedCache = DerivedCache()

    /// Images can arrive on an existing tool entry after the turn has folded, and a
    /// reply's text can land on an existing entry after the block first rendered blank;
    /// reading it here keeps the block observing it.
    @MainActor
    private final class DerivedCache {
        private var key: [(id: ObjectIdentifier, hasImages: Bool, hasText: Bool)] = []
        private var expanded = false
        private var stepLimit = 0
        private var derived: Derived?

        func resolve(content: [TimelineEntry], expanded: Bool, stepLimit: Int) -> Derived {
            if let derived, expanded == self.expanded, stepLimit == self.stepLimit, matches(content) {
                return derived
            }
            let next = Derived(content: content, expanded: expanded, stepLimit: stepLimit)
            key = content.map { (ObjectIdentifier($0), TimelineGroup.hasImages($0), Self.hasText($0)) }
            self.expanded = expanded
            self.stepLimit = stepLimit
            self.derived = next
            return next
        }

        private func matches(_ content: [TimelineEntry]) -> Bool {
            guard content.count == key.count else { return false }
            for (index, entry) in content.enumerated() {
                let cached = key[index]
                guard ObjectIdentifier(entry) == cached.id,
                      TimelineGroup.hasImages(entry) == cached.hasImages,
                      Self.hasText(entry) == cached.hasText else {
                    return false
                }
            }
            return true
        }

        private static func hasText(_ entry: TimelineEntry) -> Bool {
            guard entry.kind == .assistant, case .assistant(let message) = entry.item.content else {
                return false
            }
            return message.text.contains(where: { !$0.isWhitespace })
        }
    }

    @State private var legacyChanges: FileChangeSummary?

    /// Everything the body derives from the turn's content, gathered in one pass per
    /// render instead of a filter per use.
    private struct Derived {
        /// What the turn said, in order and folded or not: every reply with something to
        /// read (the heads a lead sent out are drawn in its reply), its plans, and its
        /// errors and warnings, so a failed turn never hides what went wrong. The chevron
        /// opens the steps alone; plain info notices stay with them.
        var conversation: [TimelineEntry] = []
        var hasEdits = false
        var hasResponse = false
        /// Image results stay above the response, outside the steps fold.
        var imageEntries: [TimelineEntry] = []
        /// Heads without image results stay below the response, folded or not.
        var headEntries: [TimelineEntry] = []
        /// The turn's steps, built only while they are showing. The conversation,
        /// images and heads stay outside the steps fold.
        var detailGroups: [TimelineGroup] = []

        @MainActor
        init(content: [TimelineEntry], expanded: Bool, stepLimit: Int) {
            for entry in content {
                switch entry.kind {
                case .assistant:
                    // A message still streaming when its turn failed can be blank. Asked
                    // character by character, which stops at the first word: trimming made
                    // a second copy of every reply in the turn on every render of the block.
                    guard case .assistant(let message) = entry.item.content,
                          message.text.contains(where: { !$0.isWhitespace }) else { continue }
                    conversation.append(entry)
                case .plan:
                    conversation.append(entry)
                case .notice:
                    if case .notice(let notice) = entry.item.content, notice.level != .info {
                        conversation.append(entry)
                    }
                case .tool:
                    guard case .tool(let call) = entry.item.content else { continue }
                    if call.images?.isEmpty == false {
                        imageEntries.append(entry)
                    } else if call.kind == .agent {
                        headEntries.append(entry)
                    }
                    if !call.edits.isEmpty { hasEdits = true }
                default:
                    break
                }
            }
            hasResponse = !conversation.isEmpty
            if expanded {
                let shown = Set((conversation + imageEntries).map(ObjectIdentifier.init))
                detailGroups = TimelineGroup.build(Array(content.suffix(stepLimit)), showReasoning: false).filter {
                    switch $0 {
                    case .heads: false
                    case .single(let entry): !shown.contains(ObjectIdentifier(entry)) && entry.kind != .assistant
                    case .work: true
                    }
                }
            }
        }
    }

    /// Two replies in a row are one answer with its steps folded away, a paragraph apart;
    /// a plan or a notice keeps the row gap.
    @MainActor private static func conversationGap(after previous: TimelineEntry, before entry: TimelineEntry) -> CGFloat {
        previous.kind == .assistant && entry.kind == .assistant ? TimelineMetrics.paragraphSpacing : TimelineMetrics.rowSpacing
    }

    /// Consecutive replies of a finished turn read as one answer (see `conversationGap`), so
    /// they render as one Markdown view (each reply still parsed on its own): one native
    /// text view lets a selection cross what were separate replies. Other entries pass through.
    private static func mergedReplies(_ entries: [TimelineEntry]) -> [(entry: TimelineEntry, parts: [String], previous: TimelineEntry?)] {
        var out: [(entry: TimelineEntry, parts: [String], previous: TimelineEntry?)] = []
        var last: TimelineEntry?
        for entry in entries {
            if case .assistant(let message) = entry.item.content {
                if let prev = last, prev.kind == .assistant, let index = out.indices.last {
                    out[index].parts.append(message.text)
                } else {
                    out.append((entry, [message.text], last))
                }
            } else {
                out.append((entry, [], last))
            }
            last = entry
        }
        return out
    }

    var body: some View {
        let currentStepLimit = isExpanded ? stepLimit : 60
        let derived = derivedCache.resolve(content: content, expanded: isExpanded, stepLimit: currentStepLimit)
        let showsHeads = !derived.headEntries.isEmpty
        let showsImages = !derived.imageEntries.isEmpty
        // The files as the turn's own diff saw them, or as an older turn's were worked out
        // once (see the task below).
        let changes = summary.changes
            ?? (summary.filesChanged > 0 || derived.hasEdits ? runtime.storedChanges(forTurn: turnID) : nil)
            ?? legacyChanges
        let hasFiles = changes?.files.isEmpty == false
        let showsSteps = isExpanded && !derived.detailGroups.isEmpty
        let showsBody = showsHeads || showsImages || hasFiles || derived.hasResponse || showsSteps
        VStack(alignment: .leading, spacing: 0) {
            ForEach(userEntries) { entry in
                UserMessageRow(entry: entry, runtime: runtime, canRevert: canUndo, turnHasOutput: turnHasOutput)
                    .padding(.bottom, TimelineMetrics.rowSpacing)
            }
            HStack(spacing: 8) {
                Button {
                    revealBox?.disclosure(blockID, false)
                    // Match the activity tree fold's nonanimated height change.
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(TurnEndRow.label(for: summary))
                            .font(.chat(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                        Image(systemName: "chevron.right")
                            .font(.chat(.caption2, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: Chrome.localized(isExpanded ? "Hide this turn's steps" : "Show this turn's steps")))
                .accessibilityLabel(Text(verbatim: Chrome.localized(isExpanded ? "Hide this turn's steps" : "Show this turn's steps")))
                if let continueAction {
                    Button(Chrome.localized("Continue"), action: continueAction)
                        .buttonStyle(.plain)
                        .font(.chat(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .disabled(continueDisabled)
                }
            }

            if showsBody {
                Divider()
                    .opacity(0.6)
                    // Half a row gap on each side, so the header and the body sit one
                    // row gap apart with the rule in between.
                    .padding(.vertical, TimelineMetrics.rowSpacing / 2)

                if showsSteps {
                VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                    if content.count > currentStepLimit {
                        Button(Self.earlierStepsLabel(hidden: content.count - currentStepLimit)) {
                            stepLimit = currentStepLimit + 60
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    ForEach(derived.detailGroups) { group in
                        TurnStepGroupRow(group: group, runtime: runtime, workingDirectory: workingDirectory)
                    }
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous)
                        .fill(.quaternary.opacity(0.32))
                }
                .padding(.bottom, derived.hasResponse || showsImages || showsHeads ? TimelineMetrics.rowSpacing : 0)
            }
            ForEach(derived.imageEntries) { entry in
                TimelineGroupView(
                    group: .single(entry),
                    runtime: runtime,
                    summary: nil,
                    hasReply: false,
                    context: RowContext(workingDirectory: workingDirectory, canRewind: canUndo, chronological: chronological)
                )
                .padding(.bottom, TimelineMetrics.rowSpacing)
            }
            if derived.hasResponse {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(Self.mergedReplies(derived.conversation).enumerated()), id: \.element.entry.id) { index, part in
                        let entry = part.entry
                        Group {
                            switch entry.item.content {
                            case .assistant:
                                // The finished turn's consecutive replies as one text, so a selection
                                // runs across them; the same menu as a reply row.
                                FoldedAnswerView(parts: part.parts, turnID: entry.turnID ?? turnID, runtime: runtime)
                            case .plan:
                                PlanCard(entry: entry, runtime: runtime)
                            default:
                                NoticeRow(entry: entry)
                            }
                        }
                        .padding(.top, index == 0 ? 0 : Self.conversationGap(after: part.previous!, before: entry))
                    }
                }
                // Only above what follows in the block: the timeline's own row gap comes after it.
                .padding(.bottom, showsHeads || hasFiles ? TimelineMetrics.rowSpacing : 0)
            }

            // The heads the turn sent out stay in view under the response, folded or not.
            if showsHeads {
                HydraHeadsList(entries: derived.headEntries, runtime: runtime, workingDirectory: workingDirectory)
                    .padding(.bottom, hasFiles ? TimelineMetrics.rowSpacing : 0)
            }

            if let changes, !changes.files.isEmpty {
                // Weak runtime: the card (and its review closure) must not keep the thread
                // alive after its turn scrolls away.
                let reviewRuntime = runtime
                TurnFileCard(
                    changes: changes,
                    canUndo: canUndo,
                    onRevert: { Task { _ = try? await runtime.revert(to: turnID, restoreFiles: true) } },
                    // On the button itself, so the changes open where the reader
                    // clicked, whatever is above the chat box.
                    onReview: { [weak reviewRuntime] button in reviewRuntime?.showDiff(on: button, turn: turnID) }
                )
            }
            }
        }
        .task(id: turnID) {
            guard summary.changes == nil,
                  summary.filesChanged > 0 || derived.hasEdits,
                  runtime.storedChanges(forTurn: turnID) == nil else { return }
            let files = await runtime.parsedDiff(selection: turnID)
            guard !Task.isCancelled else { return }
            let changes = FileChangeSummary(files: files)
            legacyChanges = changes
            runtime.storeLegacyChanges(changes, turnID: turnID)
        }
    }
}

/// Renders one step group inside a finished turn's expanded steps (shared by
/// `TurnFinishedBlock` and `HydraReviewTurnCard`).
private struct TurnStepGroupRow: View {
    let group: TimelineGroup
    let runtime: ThreadRuntime
    let workingDirectory: String?

    var body: some View {
        switch group {
        case .single(let entry):
            switch entry.kind {
            case .assistant:
                AssistantMessageRow(entry: entry, summary: nil, runtime: runtime)
            case .tool:
                WorkGroup(entries: [entry], runtime: runtime, workingDirectory: workingDirectory)
            case .plan:
                PlanCard(entry: entry, runtime: runtime)
            case .todos:
                TodoListRow(entry: entry)
            case .notice:
                NoticeRow(entry: entry)
            case .user, .reasoning, .turnEnd:
                EmptyView()
            }
        case .work(_, let entries, let startsCollapsed):
            WorkGroup(entries: entries, runtime: runtime, workingDirectory: workingDirectory, startsCollapsed: startsCollapsed)
        case .heads:
            // Never among the steps: the heads list below shows them.
            EmptyView()
        }
    }
}

@MainActor
private enum HydraReviewCache {
    private static var itemsCache = RecentCache<String, [HydraReviewVerdicts.Item]>(
        limit: 64, costLimit: 4_194_304, entryCostLimit: 1_048_576
    )
    private static var inlineCache = RecentCache<String, AttributedString>(
        limit: 256, costLimit: 2_097_152, entryCostLimit: 131_072
    )
    private static var memoryPressureObserver: (any NSObjectProtocol)?

    private static func armMemoryPressureIfNeeded() {
        guard memoryPressureObserver == nil else { return }
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                itemsCache = RecentCache(limit: 64, costLimit: 4_194_304, entryCostLimit: 1_048_576)
                inlineCache = RecentCache(limit: 256, costLimit: 2_097_152, entryCostLimit: 131_072)
            }
        }
    }

    static func items(for reply: String) -> [HydraReviewVerdicts.Item] {
        armMemoryPressureIfNeeded()
        if let cached = itemsCache.value(for: reply) { return cached }
        let parsed = HydraReviewVerdicts.items(reply)
        itemsCache.insert(parsed, for: reply, cost: max(64, reply.utf8.count))
        return parsed
    }

    static func inlineMarkdown(for text: String) -> AttributedString {
        armMemoryPressureIfNeeded()
        if let cached = inlineCache.value(for: text) { return cached }
        let built = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        inlineCache.insert(built, for: text, cost: max(64, text.utf8.count * 2))
        return built
    }
}

/// Displays a finished Hydra independent-review turn as one expandable card with the lead's
/// closing summary (and any warning/error notices) visible below it. Expanding grows the card
/// in place to show per-finding verdicts, the raw reviewer findings toggle, the turn's process
/// steps, spawned heads, and the edited-files card, without showing the review request capsule.
struct HydraReviewTurnCard: View {
    let runtime: ThreadRuntime
    let turnID: UUID
    let summary: TurnSummary
    let userEntries: [TimelineEntry]
    let content: [TimelineEntry]
    let workingDirectory: String?
    let canUndo: Bool
    let chronological: Bool
    let continueAction: (() -> Void)?
    let continueDisabled: Bool
    var turnHasOutput = true
    let reviewer: String

    @Environment(\.revealTimelineEnd) private var revealBox
    @Environment(\.timelineBlockID) private var blockID
    @State private var fallbackExpanded = false
    @State private var fallbackExpandedFindings: Set<Int> = []
    @State private var fallbackRawExpanded = false
    @State private var fallbackStepsExpanded = false
    @State private var legacyChanges: FileChangeSummary?

    private var disclosureKey: String { "review/" + turnID.uuidString }
    private var rawDisclosureKey: String { disclosureKey + "/raw" }
    private var stepsDisclosureKey: String { disclosureKey + "/steps" }

    private var isExpanded: Bool {
        get { revealBox?.presentation.disclosures[disclosureKey] ?? fallbackExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[disclosureKey] = newValue }
            else { fallbackExpanded = newValue }
        }
    }

    private var isRawExpanded: Bool {
        get { revealBox?.presentation.disclosures[rawDisclosureKey] ?? fallbackRawExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[rawDisclosureKey] = newValue }
            else { fallbackRawExpanded = newValue }
        }
    }

    private var isStepsExpanded: Bool {
        get { revealBox?.presentation.disclosures[stepsDisclosureKey] ?? fallbackStepsExpanded }
        nonmutating set {
            if let revealBox { revealBox.presentation.disclosures[stepsDisclosureKey] = newValue }
            else { fallbackStepsExpanded = newValue }
        }
    }

    init(
        runtime: ThreadRuntime,
        turnID: UUID,
        summary: TurnSummary,
        userEntries: [TimelineEntry],
        content: [TimelineEntry],
        workingDirectory: String?,
        canUndo: Bool,
        chronological: Bool,
        continueAction: (() -> Void)?,
        continueDisabled: Bool,
        turnHasOutput: Bool = true,
        reviewer: String
    ) {
        self.runtime = runtime
        self.turnID = turnID
        self.summary = summary
        self.userEntries = userEntries
        self.content = content
        self.workingDirectory = workingDirectory
        self.canUndo = canUndo
        self.chronological = chronological
        self.continueAction = continueAction
        self.continueDisabled = continueDisabled
        self.turnHasOutput = turnHasOutput
        self.reviewer = reviewer
    }

    static func reviewer(of userEntries: [TimelineEntry]) -> String? {
        guard let first = userEntries.first,
              case .user(let message) = first.item.content,
              message.hydraHeads?.isEmpty == true,
              message.text.hasPrefix("[Hydra] Review") else {
            return nil
        }
        return HydraReportRow.review(in: message.text)?.reviewer
    }

    private func findingDisclosureKey(_ number: Int) -> String {
        "\(disclosureKey)/finding/\(number)"
    }

    private func isFindingExpanded(_ number: Int) -> Bool {
        revealBox?.presentation.disclosures[findingDisclosureKey(number)]
            ?? fallbackExpandedFindings.contains(number)
    }

    private func toggleWithoutAnimation(_ change: () -> Void) {
        revealBox?.disclosure(blockID, false)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            change()
        }
    }

    private func toggleFinding(_ number: Int) {
        toggleWithoutAnimation {
            let next = !isFindingExpanded(number)
            if let revealBox {
                revealBox.presentation.disclosures[findingDisclosureKey(number)] = next
            } else if next {
                fallbackExpandedFindings.insert(number)
            } else {
                fallbackExpandedFindings.remove(number)
            }
        }
    }

    private var rawFindings: String? {
        guard let first = userEntries.first,
              case .user(let message) = first.item.content,
              let findings = HydraReportRow.review(in: message.text)?.findings,
              !findings.isEmpty else {
            return nil
        }
        return findings
    }

    private func findingRowText(for item: HydraReviewVerdicts.Item, expanded: Bool) -> Text {
        let number = Text(verbatim: "Finding \(item.number)").fontWeight(.medium)
        let verdict = Text(verbatim: " · " + Chrome.localized(item.accepted ? "Accepted" : "Rejected"))
            .foregroundColor(Chrome.secondaryText)
        if expanded || item.text.isEmpty {
            return Text("\(number)\(verdict)")
        }
        // The one-line preview reads the explanation's inline Markdown (bold, code) rather
        // than showing its markers; the opened row renders it in full below.
        let inline = HydraReviewCache.inlineMarkdown(for: item.text)
        let detail = Text(" ") + Text(inline)
        return Text("\(number)\(verdict)\(detail)")
    }

    @ViewBuilder
    private func reviewMarkdown(_ text: String, dimmed: Bool) -> some View {
        MarkdownView(text: text).equatable()
            .font(.chat(.callout))
            .foregroundStyle(dimmed ? Chrome.secondaryText : Chrome.primaryText)
            .environment(\.markdownPointSize, TypeScale.shared.content(12))
            .environment(\.markdownDimmed, dimmed)
    }

    private static func stepGroups(in content: [TimelineEntry], skipping skippedIDs: Set<ObjectIdentifier>) -> [TimelineGroup] {
        TimelineGroup.build(content, showReasoning: false).filter { group in
            switch group {
            case .heads:
                return false
            case .single(let entry):
                if skippedIDs.contains(ObjectIdentifier(entry)) { return false }
                switch entry.kind {
                case .user, .reasoning, .turnEnd:
                    return false
                case .assistant:
                    // Verdict lines already show under Findings; a message left blank
                    // without them has nothing more to say among the steps.
                    guard case .assistant(let message) = entry.item.content else { return false }
                    return !HydraReviewVerdicts.strippingVerdictLines(message.text).isEmpty
                case .tool, .plan, .todos, .notice:
                    return true
                }
            case .work:
                return true
            }
        }
    }

    var body: some View {
        let reply: String = {
            var first: String?
            var parts: [String]?
            for entry in content {
                guard case .assistant(let message) = entry.item.content else { continue }
                if first == nil {
                    first = message.text
                } else {
                    if parts == nil { parts = [first!] }
                    parts!.append(message.text)
                }
            }
            if let parts { return parts.joined(separator: "\n") }
            return first ?? ""
        }()
        let items = HydraReviewCache.items(for: reply)
        let accepted = items.count { $0.accepted }
        let rejected = items.count - accepted
        let toggleLabel = Chrome.localized(isExpanded ? "Hide the review" : "Show the review")

        let lastAssistantEntry = content.last { entry in
            guard entry.kind == .assistant, case .assistant(let message) = entry.item.content else {
                return false
            }
            return message.text.contains(where: { !$0.isWhitespace })
        }
        let summaryText: String = {
            guard let lastAssistantEntry, case .assistant(let message) = lastAssistantEntry.item.content else {
                return ""
            }
            return HydraReviewVerdicts.strippingVerdictLines(message.text)
        }()
        let alertNotices = content.filter { entry in
            entry.kind == .notice && {
                guard case .notice(let notice) = entry.item.content else { return false }
                return notice.level != .info
            }()
        }
        let headEntries = content.filter { entry in
            guard case .tool(let call) = entry.item.content else { return false }
            return call.kind == .agent
        }
        let hasEdits = content.contains { entry in
            guard case .tool(let call) = entry.item.content else { return false }
            return !call.edits.isEmpty
        }
        let changes = summary.changes
            ?? (summary.filesChanged > 0 || hasEdits ? runtime.storedChanges(forTurn: turnID) : nil)
            ?? legacyChanges
        let rawFindings = self.rawFindings

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        toggleWithoutAnimation {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.seal")
                                .font(.chat(.callout))
                                .frame(width: TimelineMetrics.iconWidth)
                                .foregroundStyle(Chrome.secondaryText)
                            Text(verbatim: String(format: Chrome.localized("Independent review by %@"), reviewer))
                                .font(.chat(.callout, weight: .medium))
                                .foregroundStyle(Chrome.primaryText.opacity(0.9))
                                .lineLimit(1)
                            if !items.isEmpty {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(Chrome.success)
                                        .frame(width: 6, height: 6)
                                    Text(verbatim: String(format: Chrome.localized("%lld accepted"), accepted))
                                        .font(.chat(.caption))
                                        .foregroundStyle(Chrome.secondaryText)
                                }
                                if rejected > 0 {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .strokeBorder(Chrome.secondaryText, lineWidth: 1)
                                            .frame(width: 6, height: 6)
                                        Text(verbatim: String(format: Chrome.localized("%lld rejected"), rejected))
                                            .font(.chat(.caption))
                                            .foregroundStyle(Chrome.secondaryText)
                                    }
                                }
                            }
                            if let changes, !changes.files.isEmpty {
                                DiffStatLabel(additions: changes.additions, deletions: changes.deletions)
                            }
                            Text(verbatim: TurnEndRow.label(for: summary))
                                .font(.chat(.caption))
                                .foregroundStyle(Chrome.secondaryText)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.chat(.caption2, weight: .semibold))
                                .foregroundStyle(Chrome.secondaryText)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                        .padding(.leading, TimelineMetrics.pillLeading)
                        .padding(.trailing, TimelineMetrics.pillTrailing)
                        .padding(.vertical, TimelineMetrics.pillVertical)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: toggleLabel))
                    .accessibilityLabel(Text(verbatim: toggleLabel))

                    if isExpanded {
                        Divider()
                            .opacity(0.6)

                        VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                            if !items.isEmpty || rawFindings != nil {
                                VStack(alignment: .leading, spacing: 8) {
                                    if !items.isEmpty {
                                        Text(verbatim: Chrome.localized("Findings"))
                                            .font(.chat(.caption, weight: .medium))
                                            .foregroundStyle(Chrome.secondaryText)

                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(items, id: \.number) { item in
                                                let findingExpanded = isFindingExpanded(item.number)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Button {
                                                        toggleFinding(item.number)
                                                    } label: {
                                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                                            if item.accepted {
                                                                Circle()
                                                                    .fill(Chrome.success)
                                                                    .frame(width: 6, height: 6)
                                                            } else {
                                                                Circle()
                                                                    .strokeBorder(Chrome.secondaryText, lineWidth: 1)
                                                                    .frame(width: 6, height: 6)
                                                            }
                                                            findingRowText(for: item, expanded: findingExpanded)
                                                                .font(.chat(.callout))
                                                                .foregroundStyle(item.accepted ? Chrome.primaryText : Chrome.secondaryText)
                                                                .strikethrough(!item.accepted, color: Chrome.secondaryText.opacity(0.6))
                                                                .lineLimit(findingExpanded ? nil : 1)
                                                                .truncationMode(.tail)
                                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                        }
                                                        .contentShape(.rect)
                                                    }
                                                    .buttonStyle(.plain)

                                                    if findingExpanded, !item.text.isEmpty {
                                                        reviewMarkdown(item.text, dimmed: !item.accepted)
                                                            .padding(.leading, 14)
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    if let rawFindings {
                                        VStack(alignment: .leading, spacing: 8) {
                                            Button {
                                                toggleWithoutAnimation {
                                                    isRawExpanded.toggle()
                                                }
                                            } label: {
                                                Text(verbatim: Chrome.localized(isRawExpanded ? "Hide the reviewer's findings" : "Show the reviewer's findings"))
                                                    .font(.chat(.callout))
                                                    .foregroundStyle(Chrome.secondaryText)
                                                    .contentShape(.rect)
                                            }
                                            .buttonStyle(.plain)

                                            if isRawExpanded {
                                                reviewMarkdown(rawFindings, dimmed: false)
                                            }
                                        }
                                    }
                                }
                            }

                            // Only steps worth opening get a Process toggle: a review that
                            // failed before doing anything has nothing behind the chevron.
                            let stepGroups: [TimelineGroup] = {
                                var ids = Set(alertNotices.map(ObjectIdentifier.init))
                                if let lastAssistantEntry { ids.insert(ObjectIdentifier(lastAssistantEntry)) }
                                return Self.stepGroups(in: content, skipping: ids)
                            }()
                            if !stepGroups.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: Chrome.localized("Process"))
                                    .font(.chat(.caption, weight: .medium))
                                    .foregroundStyle(Chrome.secondaryText)

                                Button {
                                    toggleWithoutAnimation {
                                        isStepsExpanded.toggle()
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(TurnEndRow.label(for: summary))
                                            .font(.chat(.callout))
                                            .foregroundStyle(Chrome.secondaryText)
                                        Image(systemName: "chevron.right")
                                            .font(.chat(.caption2, weight: .semibold))
                                            .foregroundStyle(Chrome.secondaryText)
                                            .rotationEffect(.degrees(isStepsExpanded ? 90 : 0))
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .help(Text(verbatim: Chrome.localized(isStepsExpanded ? "Hide this turn's steps" : "Show this turn's steps")))
                                .accessibilityLabel(Text(verbatim: Chrome.localized(isStepsExpanded ? "Hide this turn's steps" : "Show this turn's steps")))

                                if isStepsExpanded {
                                        VStack(alignment: .leading, spacing: TimelineMetrics.rowSpacing) {
                                            ForEach(stepGroups) { group in
                                                if case .single(let entry) = group, case .assistant(let message) = entry.item.content {
                                                    FoldedAnswerView(parts: [HydraReviewVerdicts.strippingVerdictLines(message.text)], turnID: entry.turnID ?? turnID, runtime: runtime)
                                                } else {
                                                    TurnStepGroupRow(group: group, runtime: runtime, workingDirectory: workingDirectory)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            if !headEntries.isEmpty {
                                HydraHeadsList(entries: headEntries, runtime: runtime, workingDirectory: workingDirectory)
                            }

                            if let changes, !changes.files.isEmpty {
                                let reviewRuntime = runtime
                                TurnFileCard(
                                    changes: changes,
                                    canUndo: canUndo,
                                    onRevert: { Task { _ = try? await runtime.revert(to: turnID, restoreFiles: true) } },
                                    onReview: { [weak reviewRuntime] button in reviewRuntime?.showDiff(on: button, turn: turnID) }
                                )
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .padding(.bottom, 14)
                    }
                }
                .background {
                    RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous)
                        .fill(.quaternary.opacity(0.32))
                }

                // A failed or stopped review stays folded; its Continue sits beside the
                // card rather than behind it.
                if let continueAction {
                    Button(Chrome.localized("Continue"), action: continueAction)
                        .buttonStyle(.plain)
                        .font(.chat(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .disabled(continueDisabled)
                }
            }

            if !summaryText.isEmpty {
                FoldedAnswerView(parts: [summaryText], turnID: turnID, runtime: runtime)
                    .padding(.top, TimelineMetrics.rowSpacing)
            }

            ForEach(alertNotices) { entry in
                NoticeRow(entry: entry)
                    .padding(.top, TimelineMetrics.rowSpacing)
            }
        }
        .task(id: turnID) {
            guard summary.changes == nil,
                  summary.filesChanged > 0 || hasEdits,
                  runtime.storedChanges(forTurn: turnID) == nil else { return }
            let files = await runtime.parsedDiff(selection: turnID)
            guard !Task.isCancelled else { return }
            let changes = FileChangeSummary(files: files)
            legacyChanges = changes
            runtime.storeLegacyChanges(changes, turnID: turnID)
        }
    }
}

private struct TurnFileCard: View {
    /// The turn's files, header totals included: one list, so the count in the title and
    /// the rows behind it can never disagree.
    let changes: FileChangeSummary
    let canUndo: Bool
    /// Runs the revert; the card confirms first.
    let onRevert: () -> Void
    /// Receives the Review button's own view, for the popover to open on.
    let onReview: (NSView) -> Void
    /// The Review button's own view, captured once the pointer has been on it: a folded
    /// turn is a block of the lazy stack, and the anchor is only ever for a click, which
    /// has to hover the button first.
    @State private var reviewAnchor = WeakView()
    @State private var needsReviewAnchor = false
    @State private var isShowingFiles = false
    @State private var isConfirmingRevert = false

    var body: some View {
        // The anchor box alone: the hover responder and the anchor view must not keep
        // this card alive after it scrolls away.
        let reviewBox = reviewAnchor
        let files = changes.files
        let title = files.count == 1 ? Chrome.localized("Edited 1 file") : String(format: Chrome.localized("Edited %d files"), files.count)
        HStack(spacing: 8) {
            Button { isShowingFiles.toggle() } label: {
                HStack(spacing: 8) {
                    Image("badge-edit")
                        .renderingMode(.template)
                        .resizable()
                        .frame(width: 18, height: 18)
                        .foregroundStyle(Chrome.secondaryText)
                    Text(verbatim: title)
                        .font(.chat(.callout, weight: .medium))
                        .foregroundStyle(Chrome.primaryText.opacity(0.9))
                    DiffStatLabel(additions: changes.additions, deletions: changes.deletions)
                    if !files.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.chat(.caption2, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(files.isEmpty)
            .help("Show the files this turn changed")
            .popover(isPresented: $isShowingFiles, arrowEdge: .bottom) {
                filesPopover.presentedChrome()
            }
            // A fixed gap, not a spacer: the card hugs its title and stats, and the round
            // buttons follow it rather than sitting at the far side of the column.
            Color.clear.frame(width: 20, height: 1)
            if canUndo {
                Button { isConfirmingRevert = true } label: {
                    MutedRoundGlyph(symbol: "arrow.uturn.backward")
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Revert from this turn")
                .popover(isPresented: $isConfirmingRevert, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Revert this turn and everything after it?")
                            .font(.chat(size: 14, weight: .semibold))
                        Text("Files go back to how they were before this turn, and this turn and anything after it leave the conversation.")
                            .font(.chat(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Spacer()
                            Button("Cancel") { isConfirmingRevert = false }
                                .chromeGlassButtonStyle()
                                .pointerStyle(.default)
                            Button("Revert") { isConfirmingRevert = false; onRevert() }
                                .chromeGlassButtonStyle(prominent: true)
                                .pointerStyle(.default)
                                .keyboardShortcut(.defaultAction)
                        }
                        .controlSize(.small)
                    }
                    .padding(16)
                    .frame(width: 300)
                    .presentedChrome()
                }
            }
            Button { [weak reviewBox] in
                guard let view = reviewBox?.value else { return }
                onReview(view)
            } label: {
                MutedRoundGlyph(symbol: "plusminus")
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { [needed = $needsReviewAnchor] hovering in
                if hovering, !needed.wrappedValue { needed.wrappedValue = true }
            }
            .background {
                if needsReviewAnchor {
                    AttachmentAnchorCapture { [weak reviewBox] in reviewBox?.value = $0 }
                }
            }
            .help("Show this turn's changes")
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        // The round buttons sit in the card with the same clearance on every side.
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }

    private var filesPopover: some View {
        let files = changes.files
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(files.prefix(12), id: \.path) { file in
                HStack(spacing: 8) {
                    Text(verbatim: file.path)
                        .font(.chat(.callout))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if file.isBinary {
                        Text("Binary")
                            .font(.chat(.caption))
                            .foregroundStyle(Chrome.secondaryText)
                    } else {
                        DiffStatLabel(additions: file.additions, deletions: file.deletions)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            if files.count > 12 {
                Text(verbatim: files.count == 13 ? Chrome.localized("and 1 more file") : String(format: Chrome.localized("and %d more files"), files.count - 12))
                    .font(.chat(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
            }
        }
    }
}

struct HydraReviewRunningRow: View {
    let reviewer: String

    var body: some View {
        HStack(spacing: 8) {
            MiniSpinner(cellSize: 2.4)
            Text(verbatim: String(format: Chrome.localized("Independent review by %@…"), reviewer))
                .font(.chat(.callout, weight: .medium))
                .foregroundStyle(Chrome.primaryText.opacity(0.9))
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        .padding(.trailing, TimelineMetrics.pillTrailing)
        .padding(.vertical, TimelineMetrics.pillVertical)
        .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: TimelineMetrics.pillRadius, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
