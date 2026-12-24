import SwiftUI

/// Wraps option pills cleanly across lines when a question offers several choices.
struct WorkspaceOptionFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        var totalHeight: CGFloat = 0
        var widest: CGFloat = 0
        for (index, row) in rows.enumerated() {
            if index > 0 { totalHeight += verticalSpacing }
            totalHeight += row.height
            widest = max(widest, row.width)
        }
        return CGSize(width: proposal.width ?? widest, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: max(0, bounds.width), subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for (index, subview) in subviews.enumerated() {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = CGSize(width: min(ideal.width, maxWidth), height: ideal.height)
            let nextWidth = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty && nextWidth > maxWidth {
                rows.append(current)
                current = Row(items: [RowItem(index: index, size: size)], width: size.width, height: size.height)
            } else {
                current.items.append(RowItem(index: index, size: size))
                current.width = nextWidth
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

/// Hosts pending proposed external actions and the active user question directly above the main composer.
struct WorkspaceBottomPromptStack: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceSpace
    var isDisabled = false

    @State private var pageIndex = 0

    var body: some View {
        let center = model.workspaces
        let actions = center.proposedActions(in: workspace.id)
        let openQuestions = visibleOpenQuestions(center: center)
        let primaryQuestion = center.pendingQuestion(in: workspace.id)
        let activeQuestion: WorkspaceQuestion? = {
            guard !openQuestions.isEmpty else { return primaryQuestion }
            let clamped = min(max(0, pageIndex), openQuestions.count - 1)
            return openQuestions[clamped]
        }()
        let activeIndex = activeQuestion.flatMap { q in openQuestions.firstIndex { $0.id == q.id } } ?? 0

        if !actions.isEmpty || activeQuestion != nil {
            VStack(spacing: 10) {
                if !actions.isEmpty {
                    WorkspaceProposedActionsCard(
                        actions: actions,
                        isDisabled: isDisabled
                    )
                    .transition(.softAppear)
                }
                if let activeQuestion {
                    WorkspaceQuestionCard(
                        question: activeQuestion,
                        showsTaskLink: true,
                        currentIndex: activeIndex,
                        totalCount: max(1, openQuestions.count),
                        isDisabled: isDisabled,
                        onStep: openQuestions.count > 1 ? { delta in
                            let count = openQuestions.count
                            guard count > 1 else { return }
                            pageIndex = (activeIndex + delta + count) % count
                        } : nil
                    )
                    .id(activeQuestion.id)
                    .transition(.softAppear)
                }
            }
            .onChange(of: openQuestions.count) { _, newCount in
                if pageIndex >= newCount {
                    pageIndex = max(0, newCount - 1)
                }
            }
        }
    }

    /// All open user questions in this workspace not currently shown in the right-hand task panel,
    /// ordered oldest first so index 0 matches `WorkspaceCenter.pendingQuestion(in:)`.
    private func visibleOpenQuestions(center: WorkspaceCenter) -> [WorkspaceQuestion] {
        center.ledger.questions
            .filter { question in
                guard question.workspaceID == workspace.id, question.isOpen, question.audience == .user else {
                    return false
                }
                if case .task(let shownTaskID) = center.panel, question.taskID == shownTaskID {
                    return false
                }
                return true
            }
            .sorted { $0.createdAt < $1.createdAt }
    }
}

/// One short question card with option pills and an explicit inline text field for a custom answer.
/// Typing in the main composer below sends an ordinary message and never answers this card silently.
struct WorkspaceQuestionCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let question: WorkspaceQuestion
    var showsTaskLink = true
    var currentIndex = 0
    var totalCount = 1
    var isDisabled = false
    var onStep: ((Int) -> Void)? = nil

    @State private var customAnswer = ""

    var body: some View {
        let center = model.workspaces
        let linkedTask = showsTaskLink ? question.taskID.flatMap { center.task($0) } : nil

        VStack(alignment: .leading, spacing: 10) {
            if linkedTask != nil || totalCount > 1 {
                HStack(spacing: 6) {
                    if let linkedTask {
                        Button {
                            let wasClosed = center.panel == nil
                            if wasClosed && !reduceMotion {
                                withAnimation(Chrome.panelSlide) {
                                    center.panel = .task(linkedTask.id)
                                }
                            } else {
                                center.panel = .task(linkedTask.id)
                            }
                        } label: {
                            Text(verbatim: linkedTask.title)
                                .font(.ui(.subheadline, weight: .medium))
                                .foregroundStyle(Chrome.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                    }

                    Spacer(minLength: 8)

                    if totalCount > 1 {
                        HStack(spacing: 4) {
                            if let onStep {
                                Button {
                                    onStep(-1)
                                } label: {
                                    Image.themed("chevron.left")
                                        .font(.ui(.caption, weight: .semibold))
                                        .foregroundStyle(Chrome.secondaryText)
                                        .frame(width: 22, height: 22)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("Previous question"))
                            }

                            Text(verbatim: String(format: Chrome.localized("%lld of %lld"), Int64(currentIndex + 1), Int64(totalCount)))
                                .font(.ui(.caption).monospacedDigit())
                                .foregroundStyle(Chrome.secondaryText)

                            if let onStep {
                                Button {
                                    onStep(1)
                                } label: {
                                    Image.themed("chevron.right")
                                        .font(.ui(.caption, weight: .semibold))
                                        .foregroundStyle(Chrome.secondaryText)
                                        .frame(width: 22, height: 22)
                                        .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("Next question"))
                            }
                        }
                    }
                }
            }

            Text(verbatim: question.text)
                .font(.ui(.body, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if !question.options.isEmpty {
                WorkspaceOptionFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                        Button {
                            center.answer(question.id, with: option)
                        } label: {
                            Text(verbatim: option)
                        }
                        .chromePillButton()
                        .disabled(isDisabled)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(
                    Chrome.localized(question.options.isEmpty ? "Your answer…" : "Other answer…"),
                    text: $customAnswer
                )
                .textFieldStyle(.plain)
                .font(.ui(.callout))
                .foregroundStyle(Chrome.primaryText)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Chrome.overlay(0.06))
                }
                .disabled(isDisabled)
                .onSubmit {
                    submitCustomAnswer()
                }

                if !customAnswer.trimmed.isEmpty {
                    Button("Answer") {
                        submitCustomAnswer()
                    }
                    .chromePillButton(.compact, prominent: true)
                    .disabled(isDisabled)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingCardSurface(cornerRadius: Chrome.cardCornerRadius)
        .pointerStyle(.default)
    }

    private func submitCustomAnswer() {
        let trimmed = customAnswer.trimmed
        guard !trimmed.isEmpty, !isDisabled else { return }
        customAnswer = ""
        model.workspaces.answer(question.id, with: trimmed)
    }
}

/// Proposed external actions (`push`, `publish`, `send`, `deploy`) waiting for an explicit button click.
/// Nothing typed can approve them; individual items can be unticked or declined.
struct WorkspaceProposedActionsCard: View {
    @Environment(AppModel.self) private var model
    let actions: [WorkspaceAction]
    var isDisabled = false

    @State private var untickedIDs: Set<UUID> = []

    var body: some View {
        let center = model.workspaces
        let tickedActions = actions.filter { !untickedIDs.contains($0.id) }
        let titleActions = tickedActions.isEmpty ? actions : tickedActions
        let approveLabel = approvalButtonTitle(for: titleActions, center: center)

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(actions) { action in
                    actionRow(action, center: center)
                }
            }

            HStack(spacing: 8) {
                Button(actions.count > 1 ? "Decline all" : "Decline") {
                    center.decline(actions.map(\.id))
                }
                .chromePillButton()
                .disabled(isDisabled)

                Spacer(minLength: 8)

                Button {
                    guard !tickedActions.isEmpty else { return }
                    center.approve(tickedActions.map(\.id))
                } label: {
                    Text(verbatim: approveLabel)
                }
                .chromePillButton(prominent: true)
                .disabled(tickedActions.isEmpty || isDisabled)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingCardSurface(cornerRadius: Chrome.cardCornerRadius)
        .pointerStyle(.default)
        .onChange(of: actions.map(\.id)) { _, validIDs in
            let validSet = Set(validIDs)
            untickedIDs.formIntersection(validSet)
        }
    }

    private func actionRow(_ action: WorkspaceAction, center: WorkspaceCenter) -> some View {
        let isTicked = !untickedIDs.contains(action.id)
        let repoName = center.repo(action.repoID)?.name ?? ""
        let shortCommit: String? = action.kind == .push
            ? action.commit?.trimmed.nilIfEmpty.map { String($0.prefix(8)) }
            : nil
        let command: String? = action.kind == .push
            ? nil
            : action.command.flatMap { $0.trimmed.isEmpty ? nil : $0.trimmingCharacters(in: .newlines) }
        let accessibilitySummary = [repoName.nilIfEmpty, shortCommit, action.summary]
            .compactMap { $0 }
            .joined(separator: " · ")

        return HStack(alignment: .top, spacing: 10) {
            Button {
                if isTicked {
                    untickedIDs.insert(action.id)
                } else {
                    untickedIDs.remove(action.id)
                }
            } label: {
                Image(systemName: isTicked ? "checkmark.square.fill" : "square")
                    .font(.ui(size: 14))
                    .foregroundStyle(isTicked ? AnyShapeStyle(Chrome.accent) : AnyShapeStyle(Chrome.secondaryText))
                    .frame(width: 20, height: 20)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .accessibilityLabel(Text(verbatim: accessibilitySummary))
            .accessibilityValue(Text(verbatim: Chrome.localized(isTicked ? "Selected" : "Not selected")))

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !repoName.isEmpty {
                        Text(verbatim: repoName)
                            .font(.ui(.callout, weight: .semibold))
                            .foregroundStyle(Chrome.primaryText)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    if let shortCommit {
                        Text(verbatim: shortCommit)
                            .font(.ui(.caption, design: .monospaced))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                            .fixedSize()
                            .textSelection(.enabled)
                    }
                    Text(verbatim: action.summary)
                        .font(.ui(.callout))
                        .foregroundStyle(repoName.isEmpty && shortCommit == nil ? Chrome.primaryText : Chrome.secondaryText)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let command {
                    Text(verbatim: command)
                        .font(.ui(.caption, design: .monospaced))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Chrome.overlay(0.06))
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if actions.count > 1 {
                Button {
                    center.decline([action.id])
                } label: {
                    Image.themed("xmark")
                        .font(.ui(.caption, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .help(Text("Decline"))
                .accessibilityLabel(Text("Decline"))
            }
        }
        .padding(.vertical, 3)
    }

    private func approvalButtonTitle(for selected: [WorkspaceAction], center: WorkspaceCenter) -> String {
        let count = Int64(selected.count)
        let kinds = Set(selected.map(\.kind))
        let distinctRepos = Set(selected.map(\.repoID))

        guard kinds.count == 1, let kind = kinds.first else {
            return String(format: Chrome.localized("Run %lld actions"), count)
        }

        if selected.count == 1 {
            let repoName = center.repo(selected[0].repoID)?.name ?? ""
            if !repoName.isEmpty {
                return switch kind {
                case .push: String(format: Chrome.localized("Push %@"), repoName)
                case .publish: String(format: Chrome.localized("Publish %@"), repoName)
                case .send: String(format: Chrome.localized("Send from %@"), repoName)
                case .deploy: String(format: Chrome.localized("Deploy %@"), repoName)
                }
            }
            return switch kind {
            case .push: Chrome.localized("Push")
            case .publish: Chrome.localized("Publish")
            case .send: Chrome.localized("Send")
            case .deploy: Chrome.localized("Deploy")
            }
        }

        if distinctRepos.count == selected.count {
            return switch kind {
            case .push: String(format: Chrome.localized("Push %lld projects"), count)
            case .publish: String(format: Chrome.localized("Publish %lld projects"), count)
            case .send: String(format: Chrome.localized("Send %lld items"), count)
            case .deploy: String(format: Chrome.localized("Deploy %lld projects"), count)
            }
        }

        return switch kind {
        case .push: String(format: Chrome.localized("Push %lld items"), count)
        case .publish: String(format: Chrome.localized("Publish %lld items"), count)
        case .send: String(format: Chrome.localized("Send %lld items"), count)
        case .deploy: String(format: Chrome.localized("Deploy %lld items"), count)
        }
    }
}
