import SwiftUI

/// The five visual states a task ever wears on screen, driven solely by `WorkspaceCenter.look(of:)`.
/// Failed, stopped, or incomplete tasks use `.notDone` and never show a tick.
struct WorkspaceTaskLookMark: View {
    let look: WorkspaceTaskLook

    var accessibilityTitle: String {
        switch look {
        case .notStarted: Chrome.localized("Not started")
        case .working: Chrome.localized("Working")
        case .needsYou: Chrome.localized("Waiting for you")
        case .done: Chrome.localized("Done")
        case .notDone: Chrome.localized("Not finished")
        }
    }

    var body: some View {
        ZStack {
            switch look {
            case .notStarted:
                Circle()
                    .strokeBorder(
                        Chrome.secondaryText.opacity(0.55),
                        style: StrokeStyle(lineWidth: 1.4, dash: [2.4, 2.2])
                    )
                    .frame(width: 13, height: 13)
            case .working:
                MiniSpinner(cellSize: 2.3)
            case .needsYou:
                ZStack {
                    Circle()
                        .fill(Chrome.warning.opacity(0.20))
                        .frame(width: 14, height: 14)
                    Circle()
                        .fill(Chrome.warning)
                        .frame(width: 8, height: 8)
                }
            case .done:
                ZStack {
                    Circle()
                        .fill(Chrome.success.opacity(0.16))
                        .frame(width: 15, height: 15)
                    Image.themed("checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Chrome.success)
                }
            case .notDone:
                ZStack {
                    Circle()
                        .fill(Chrome.danger.opacity(0.15))
                        .frame(width: 15, height: 15)
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Chrome.danger)
                }
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityTitle))
    }
}

/// One single-line task row in the main stream or the right-hand task list:
/// state mark, title, and one grey phrase (the task's note or its project name).
struct WorkspaceTaskRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let task: WorkspaceTask

    @State private var isHovering = false

    var body: some View {
        let center = model.workspaces
        let look = center.look(of: task)
        let repoName = center.repo(task.repoID)?.name ?? ""
        let phrase = task.note?.trimmed.nilIfEmpty ?? repoName
        let isSelected = center.panel == .task(task.id)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let markLabel = WorkspaceTaskLookMark(look: look).accessibilityTitle
        let combinedLabel = phrase.isEmpty
            ? "\(task.title), \(markLabel)"
            : "\(task.title), \(markLabel), \(phrase)"

        Button {
            let next: WorkspacePanel? = isSelected ? nil : .task(task.id)
            let togglesPanelOpen = (center.panel == nil) != (next == nil)
            if togglesPanelOpen && !reduceMotion {
                withAnimation(Chrome.panelSlide) {
                    center.panel = next
                }
            } else {
                center.panel = next
            }
        } label: {
            HStack(spacing: 9) {
                WorkspaceTaskLookMark(look: look)
                Text(verbatim: task.title)
                    .font(.ui(.body, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if !phrase.isEmpty {
                    Text(verbatim: phrase)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 220, alignment: .trailing)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape
                .fill(fill(isSelected: isSelected))
                .animation(Chrome.hover, value: isSelected)
                .animation(Chrome.hover, value: isHovering)
        }
        .onHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
        .pointerStyle(.default)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: combinedLabel))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private func fill(isSelected: Bool) -> Color {
        if isSelected { return Chrome.accent.opacity(0.12) }
        if isHovering { return Chrome.overlay(0.06) }
        return .clear
    }
}
