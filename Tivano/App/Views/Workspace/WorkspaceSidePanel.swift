import SwiftUI

enum WorkspacePanelMetrics {
    /// Below roughly 900 pt the panel takes the right two thirds and the main thread keeps
    /// the remaining third so it stays readable and typable and is never fully covered.
    static let narrowBreakpoint: CGFloat = 900

    static func panelWidth(for containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return 380 }
        if containerWidth < narrowBreakpoint {
            return max(240, (containerWidth * (2.0 / 3.0)).rounded())
        }
        return min(620, max(380, (containerWidth * 0.42).rounded()))
    }
}

/// The single right-hand panel of a workspace: shows either the workspace's task list
/// (open/unfinished tasks first, then done; no undo here) or one task's detail panel.
struct WorkspaceSidePanel: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceSpace
    let panel: WorkspacePanel
    let width: CGFloat
    let onClose: () -> Void

    private static let trailingInset: CGFloat = 10
    private static let bottomInset: CGFloat = 10

    var body: some View {
        Group {
            switch panel {
            case .tasks:
                WorkspaceTaskListPanel(workspace: workspace, onClose: onClose)
            case .task(let taskID):
                WorkspaceTaskPanel(
                    workspace: workspace,
                    taskID: taskID,
                    onShowAllTasks: { model.workspaces.panel = .tasks },
                    onClose: onClose
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.isOnGlassPanel, true)
        .floatingCardSurface(cornerRadius: Chrome.sheetCornerRadius)
        .padding(.trailing, Self.trailingInset)
        .padding(.bottom, Self.bottomInset)
        .frame(width: width)
        .pointerStyle(.default)
    }
}

private struct WorkspaceTaskListPanel: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceSpace
    let onClose: () -> Void

    var body: some View {
        let center = model.workspaces
        let allTasks = center.tasks(in: workspace.id)
        let openTasks = allTasks.filter { $0.state != .done }
        let doneTasks = allTasks.filter { $0.state == .done }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Tasks")
                    .font(.ui(.headline, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                Spacer(minLength: 8)
                ChromeIconButton(symbol: "xmark", help: "Close", action: onClose)
            }
            .padding(.leading, 16)
            .padding(.trailing, 10)
            .frame(height: 48)

            ScrollView(.vertical) {
                if allTasks.isEmpty {
                    Text("No tasks yet")
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !openTasks.isEmpty {
                            if !doneTasks.isEmpty {
                                sectionLabel("In progress")
                            }
                            ForEach(openTasks) { task in
                                WorkspaceTaskRow(task: task)
                            }
                        }

                        if !doneTasks.isEmpty {
                            sectionLabel("Done")
                                .padding(.top, openTasks.isEmpty ? 0 : 10)
                            ForEach(doneTasks) { task in
                                WorkspaceTaskRow(task: task)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func sectionLabel(_ key: String) -> some View {
        Text(verbatim: Chrome.localized(key))
            .font(.ui(.subheadline, weight: .medium))
            .foregroundStyle(Chrome.secondaryText)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}
