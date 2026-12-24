import AppKit
import SwiftUI

/// Top-line workspace title button that opens the workspace switcher popover.
struct WorkspaceSwitcherButton: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceSpace
    let onNewWorkspace: () -> Void

    @State private var isPresented = false
    @State private var isHovering = false

    var body: some View {
        let center = model.workspaces
        let otherNeedsUser = center.active.contains { $0.id != workspace.id && center.needsUser($0.id) }

        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: workspace.name)
                    .font(.ui(size: 15.5, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if otherNeedsUser {
                    Circle()
                        .fill(Chrome.warning)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(Text("Needs your attention"))
                }
                Image(systemName: "chevron.down")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, 10)
            .frame(height: Chrome.capsuleContentHeight)
            .background {
                Capsule(style: .continuous)
                    .fill(isPresented || isHovering ? Chrome.overlay(0.07) : .clear)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if isHovering != hovering {
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
        }
        .help(Text("Switch workspace"))
        .accessibilityLabel(Text(verbatim: workspace.name))
        .accessibilityHint(Text("Switch workspace"))
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent) {
            WorkspaceSwitcher(
                currentWorkspace: workspace,
                onNewWorkspace: {
                    isPresented = false
                    onNewWorkspace()
                }
            )
        }
        .background { NoWindowDragArea() }
        .pointerStyle(.default)
    }
}

/// Popover listing workspaces (with the needs-you dot), inline rename, archive, and new workspace.
struct WorkspaceSwitcher: View {
    @Environment(AppModel.self) private var model
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss
    let currentWorkspace: WorkspaceSpace
    let onNewWorkspace: () -> Void

    @State private var isRenaming = false
    @State private var isRemovingProject = false
    @State private var renameText = ""
    @FocusState private var isRenameFocused: Bool

    var body: some View {
        let center = model.workspaces
        let active = center.active
        let archived = center.archived
        let repos = center.repos(in: currentWorkspace.id)
        let isDisabled = center.failure != nil

        PopoverMenu(maxWidth: 300, maxHeight: 420, scrolls: active.count + archived.count > 8) {
            if isRenaming {
                renameEditor(center: center)
            } else {
                ForEach(active) { space in
                    workspaceRow(space, isSelected: space.id == currentWorkspace.id, center: center)
                }

                PopoverDivider()

                Button {
                    renameText = currentWorkspace.name
                    isRenaming = true
                } label: {
                    inlineMenuItemLabel(title: Chrome.localized("Rename…"), symbol: "pencil")
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .opacity(isDisabled ? 0.4 : 1)

                PopoverItem("Add project…", symbol: "folder.badge.plus", isEnabled: !isDisabled) {
                    chooseProjectsToAdd(workspaceID: currentWorkspace.id, center: center)
                }

                removeProjectSubmenuRow(repos: repos, isDisabled: isDisabled, center: center)

                PopoverItem("Archive workspace", symbol: "archivebox", isEnabled: !isDisabled) {
                    let fallbackID = center.active.first { $0.id != currentWorkspace.id }?.id
                    center.setArchived(currentWorkspace.id, true)
                    if let fallbackID {
                        center.select(fallbackID)
                    } else {
                        center.selectedID = nil
                        center.panel = nil
                    }
                }

                PopoverItem("New workspace…", symbol: "plus", isEnabled: !isDisabled) {
                    onNewWorkspace()
                }

                if !archived.isEmpty {
                    PopoverDivider()
                    PopoverSectionHeader("Archived")
                    ForEach(archived) { space in
                        archivedRow(space, isDisabled: isDisabled, center: center)
                    }
                }
            }
        }
    }

    private func close() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    private func renameEditor(center: WorkspaceCenter) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename workspace")
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)

            TextField(Chrome.localized("Workspace name"), text: $renameText)
                .textFieldStyle(.roundedBorder)
                .focused($isRenameFocused)
                .onSubmit {
                    commitRename(center: center)
                }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button("Cancel") {
                    isRenaming = false
                }
                .chromePillButton()

                Button("Save") {
                    commitRename(center: center)
                }
                .chromePillButton(prominent: true)
                .disabled(renameText.trimmed.isEmpty)
            }
        }
        .padding(8)
        .frame(width: 268)
        .onAppear { isRenameFocused = true }
    }

    private func commitRename(center: WorkspaceCenter) {
        let trimmed = renameText.trimmed
        guard !trimmed.isEmpty else { return }
        center.rename(currentWorkspace.id, to: trimmed)
        isRenaming = false
        close()
    }

    private func workspaceRow(_ space: WorkspaceSpace, isSelected: Bool, center: WorkspaceCenter) -> some View {
        WorkspaceSwitcherRow(
            title: space.name,
            isSelected: isSelected,
            needsUser: center.needsUser(space.id)
        ) {
            center.select(space.id)
            close()
        }
    }

    private func archivedRow(_ space: WorkspaceSpace, isDisabled: Bool, center: WorkspaceCenter) -> some View {
        HStack(spacing: 4) {
            PopoverItem(space.name, symbol: "arrow.uturn.backward", isEnabled: !isDisabled, localizesTitle: false) {
                center.setArchived(space.id, false)
                center.select(space.id)
            }
            Button {
                let id = space.id
                Task { @MainActor in
                    await center.delete(id)
                }
            } label: {
                Image.themed("trash")
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .help(Text("Delete"))
            .accessibilityLabel(Text("Delete"))
        }
    }

    private func chooseProjectsToAdd(workspaceID: UUID, center: WorkspaceCenter) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = Chrome.localized("Add")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }
        Task { @MainActor in
            do {
                for url in urls {
                    try await center.addFolder(url, to: workspaceID)
                }
            } catch {
                model.alert = AppAlert(
                    title: Chrome.localized("Could not change the workspace"),
                    message: error.localizedDescription
                )
            }
        }
    }

    private func removeProjectSubmenuRow(
        repos: [WorkspaceRepo],
        isDisabled: Bool,
        center: WorkspaceCenter
    ) -> some View {
        let canRemove = !isDisabled && !repos.isEmpty
        return Button {
            guard canRemove else { return }
            isRemovingProject.toggle()
        } label: {
            WorkspaceInlineMenuRowLabel(
                title: Chrome.localized("Remove project"),
                symbol: "folder.badge.minus",
                showsSubmenuChevron: true,
                isActive: isRemovingProject
            )
        }
        .buttonStyle(.plain)
        .disabled(!canRemove)
        .opacity(canRemove ? 1 : 0.4)
        .popover(isPresented: $isRemovingProject, arrowEdge: .trailing) {
            PopoverMenu(maxWidth: 260, maxHeight: 320, scrolls: repos.count > 8) {
                ForEach(repos) { repo in
                    PopoverItem(repo.name, symbol: "folder", isEnabled: !isDisabled, localizesTitle: false) {
                        removeProject(repo.id, center: center)
                    }
                }
            }
        }
    }

    private func removeProject(_ repoID: UUID, center: WorkspaceCenter) {
        isRemovingProject = false
        Task { @MainActor in
            do {
                try await center.removeRepo(repoID)
            } catch {
                model.alert = AppAlert(
                    title: Chrome.localized("Could not change the workspace"),
                    message: error.localizedDescription
                )
            }
        }
    }

    private func inlineMenuItemLabel(title: String, symbol: String) -> some View {
        WorkspaceInlineMenuRowLabel(title: title, symbol: symbol)
    }
}

private struct WorkspaceInlineMenuRowLabel: View {
    let title: String
    let symbol: String
    var showsSubmenuChevron = false
    var isActive = false
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image.themed(symbol)
                .font(.ui(.callout))
                .frame(width: 16)
            Text(verbatim: title)
                .font(.ui(.body))
                .lineLimit(1)
            Spacer(minLength: 16)
            if showsSubmenuChevron {
                Image(systemName: "chevron.right")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .foregroundStyle(Chrome.primaryText)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovering || isActive ? Chrome.overlay(0.1) : .clear)
        }
        .contentShape(.rect)
        .onHover { hovering in
            if isHovering != hovering {
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
        }
        .pointerStyle(.default)
    }
}

private struct WorkspaceSwitcherRow: View {
    let title: String
    let isSelected: Bool
    let needsUser: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.ui(.subheadline, weight: .semibold))
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 14)
                Text(verbatim: title)
                    .font(.ui(.body, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 12)
                if needsUser {
                    Circle()
                        .fill(Chrome.warning)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(Text("Needs your attention"))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.1) : .clear)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if isHovering != hovering {
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
        }
        .pointerStyle(.default)
        .accessibilityLabel(Text(verbatim: needsUser ? "\(title), \(Chrome.localized("Needs your attention"))" : title))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
