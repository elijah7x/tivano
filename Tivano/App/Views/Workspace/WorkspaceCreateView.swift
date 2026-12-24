import AppKit
import SwiftUI

/// Shown on first use when no workspace exists yet: one plain sentence and one primary button.
struct WorkspaceFirstUseView: View {
    @Environment(AppModel.self) private var model
    let onStart: () -> Void

    var body: some View {
        let center = model.workspaces
        let archived = center.archived

        VStack(spacing: 16) {
            Text("Coordinate work across several projects in one place.")
                .font(.ui(.title3))
                .foregroundStyle(Chrome.primaryText)
                .multilineTextAlignment(.center)

            Button("New workspace", action: onStart)
                .chromePillButton(prominent: true)
                .disabled(center.failure != nil)

            if !archived.isEmpty, center.failure == nil {
                HStack(spacing: 8) {
                    ForEach(archived.prefix(3)) { space in
                        Button {
                            center.setArchived(space.id, false)
                            center.select(space.id)
                        } label: {
                            Text(verbatim: space.name)
                        }
                        .chromePillButton(.compact)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Creates a workspace: name, folders (existing projects to tick + `NSOpenPanel` multi-folder picker
/// with remove), and main model choice restricted to `center.mainProviders`.
struct WorkspaceCreateView: View {
    @Environment(AppModel.self) private var model
    let canCancel: Bool
    let onCancel: () -> Void
    let onCreated: () -> Void

    @State private var name = ""
    @State private var selectedPaths: Set<String> = []
    @State private var extraFolders: [URL] = []
    @State private var pick: ChimeraPick?
    @State private var isModelPickerPresented = false
    @State private var isCreating = false
    @State private var errorMessage: String?
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let center = model.workspaces
        let projects = orderedProjects
        let projectPathSet = Set(projects.map { Self.normalizedPath($0.url) })
        let customFolders = extraFolders.filter { !projectPathSet.contains(Self.normalizedPath($0)) }
        let duplicateFolderNames = Self.duplicateNames(in: customFolders)
        let allowedProviders = resolvedAllowedMainProviders(center: center)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: Chrome.sectionSpacing) {
                Text("New workspace")
                    .font(.ui(.title2, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)

                ChromeSection(title: "Name") {
                    ChromeCard {
                        TextField(Chrome.localized("Workspace name"), text: $name)
                            .textFieldStyle(.plain)
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.primaryText)
                            .focused($isNameFocused)
                            .padding(.horizontal, Chrome.contentHorizontalPadding)
                            .frame(height: 40)
                            .onSubmit {
                                submitIfReady()
                            }
                    }
                }

                ChromeSection(title: "Folders") {
                    ChromeCard {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(projects) { project in
                                projectTickRow(project)
                            }

                            ForEach(customFolders, id: \.path) { url in
                                customFolderRow(url, showsParent: duplicateFolderNames.contains(url.lastPathComponent))
                            }

                            chooseFoldersButtonRow
                        }
                        .padding(6)
                    }
                }

                ChromeSection(title: "Model") {
                    ChromeCard {
                        ChromeRow(title: "Main model") {
                            mainModelPickerButton(allowedProviders: allowedProviders)
                        }
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Text(verbatim: errorMessage)
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if canCancel {
                        Button("Cancel", action: onCancel)
                            .chromePillButton()
                            .disabled(isCreating)
                    }
                    Button("Create") {
                        submitIfReady()
                    }
                    .chromePillButton(prominent: true)
                    .disabled(!canSubmit)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: 480, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            seedDefaultPickIfNeeded(center: center)
            isNameFocused = true
        }
        .task(id: pick?.provider) {
            if let provider = pick?.provider {
                await model.providers.loadCatalog(provider)
            }
        }
    }

    private var orderedProjects: [Project] {
        let active = model.projects.filter { !$0.isShelved }
        let shelved = model.projects.filter(\.isShelved)
        return active + shelved
    }

    private var selectedFolderURLs: [URL] {
        var urls: [URL] = []
        var seen: Set<String> = []
        for project in orderedProjects {
            let key = Self.normalizedPath(project.url)
            if selectedPaths.contains(key), seen.insert(key).inserted {
                urls.append(project.url)
            }
        }
        for url in extraFolders {
            let key = Self.normalizedPath(url)
            if selectedPaths.contains(key), seen.insert(key).inserted {
                urls.append(url)
            }
        }
        return urls
    }

    private var canSubmit: Bool {
        !isCreating
            && !selectedFolderURLs.isEmpty
            && pick != nil
            && model.workspaces.failure == nil
    }

    private func resolvedAllowedMainProviders(center: WorkspaceCenter) -> [ProviderKind] {
        let available = Set(model.providers.availableProviders)
        let ready = center.mainProviders.filter { available.contains($0) }
        return ready.isEmpty ? center.mainProviders : ready
    }

    private func seedDefaultPickIfNeeded(center: WorkspaceCenter) {
        guard pick == nil else { return }
        let allowed = center.mainProviders
        let available = Set(model.providers.availableProviders)
        let preview = model.newThreadPreview()
        if allowed.contains(preview.provider), available.contains(preview.provider) {
            pick = ChimeraPick(provider: preview.provider, model: preview.model, effort: preview.effort)
            return
        }
        if let firstReady = allowed.first(where: { available.contains($0) }) ?? allowed.first {
            let defaultModel = model.providers.defaultModel(for: firstReady)
            pick = ChimeraPick(provider: firstReady, model: defaultModel?.id, effort: defaultModel?.defaultEffort)
        }
    }

    private func projectTickRow(_ project: Project) -> some View {
        let pathKey = Self.normalizedPath(project.url)
        let isTicked = selectedPaths.contains(pathKey)
        return WorkspaceCreateFolderRow(
            title: project.name,
            subtitle: nil,
            isTicked: isTicked,
            onToggle: {
                if isTicked {
                    selectedPaths.remove(pathKey)
                } else {
                    selectedPaths.insert(pathKey)
                }
            },
            onRemove: nil
        )
    }

    private func customFolderRow(_ url: URL, showsParent: Bool) -> some View {
        let pathKey = Self.normalizedPath(url)
        let parent = showsParent ? url.deletingLastPathComponent().lastPathComponent : nil
        return WorkspaceCreateFolderRow(
            title: url.lastPathComponent,
            subtitle: parent,
            isTicked: selectedPaths.contains(pathKey),
            onToggle: nil,
            onRemove: {
                selectedPaths.remove(pathKey)
                extraFolders.removeAll { Self.normalizedPath($0) == pathKey }
            }
        )
    }

    private var chooseFoldersButtonRow: some View {
        WorkspaceCreateActionRow(title: Chrome.localized("Choose folders…"), symbol: "plus") {
            chooseFoldersFromPanel()
        }
    }

    private func chooseFoldersFromPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = Chrome.localized("Add")
        guard panel.runModal() == .OK else { return }

        let knownProjectPaths = Set(orderedProjects.map { Self.normalizedPath($0.url) })
        var knownExtraPaths = Set(extraFolders.map(Self.normalizedPath))

        for url in panel.urls {
            let key = Self.normalizedPath(url)
            selectedPaths.insert(key)
            if !knownProjectPaths.contains(key), knownExtraPaths.insert(key).inserted {
                extraFolders.append(url)
            }
        }
    }

    private func mainModelPickerButton(allowedProviders: [ProviderKind]) -> some View {
        let registry = model.providers
        let currentOption = pick.flatMap { current in
            current.model.flatMap { registry.model($0, for: current.provider) }
                ?? registry.defaultModel(for: current.provider)
        }
        let options: [ModelOption] = pick.map { current in
            let kept = Set([current.model, currentOption?.id].compactMap { $0 })
            return model.pickerModels(for: current.provider, keeping: kept)
        } ?? []
        let selection = pick.map { current in
            NewThreadModelSelection(
                provider: current.provider,
                modelID: current.model ?? currentOption?.id ?? "",
                effort: current.effort
            )
        }
        let effortTitle = currentOption.flatMap { opt in
            opt.efforts.isEmpty ? nil : Chrome.localized(ModelOption.effortTitle(
                pick?.effort.flatMap { opt.efforts.contains($0) ? $0 : nil } ?? opt.defaultEffort ?? ""
            ))
        }
        let label = pick.map { current in
            [
                currentOption?.label(among: options) ?? current.model ?? current.provider.displayName,
                effortTitle,
            ]
            .compactMap { $0 }
            .joined(separator: " · ")
        } ?? Chrome.localized("Choose a model")

        return ModelChoiceButton(
            title: label,
            help: label,
            iconName: pick?.provider.iconName,
            accessibilityLabel: "Main model",
            maxWidth: 240,
            isPresented: $isModelPickerPresented
        ) {
            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: pick?.provider ?? allowedProviders.first,
                showsAutomaticChoice: false,
                allowedProviders: allowedProviders
            ) { chosen in
                guard let chosen else { return }
                pick = ChimeraPick(
                    provider: chosen.provider,
                    model: chosen.modelID,
                    effort: chosen.effort
                )
            }
        }
    }

    private func submitIfReady() {
        guard canSubmit, let chosenPick = pick else { return }
        let urls = selectedFolderURLs
        let fallbackName = urls.first?.lastPathComponent ?? Chrome.localized("Workspace")
        let resolvedName = name.trimmed.nilIfEmpty ?? fallbackName
        let center = model.workspaces
        let beforeIDs = Set(center.active.map(\.id))

        isCreating = true
        errorMessage = nil

        Task { @MainActor in
            do {
                try await center.create(name: resolvedName, folders: urls, pick: chosenPick)
                if let created = center.active.first(where: { !beforeIDs.contains($0.id) }) {
                    center.select(created.id)
                } else if center.selected == nil, let first = center.active.first {
                    center.select(first.id)
                }
                isCreating = false
                onCreated()
            } catch {
                errorMessage = error.localizedDescription
                isCreating = false
            }
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private static func duplicateNames(in urls: [URL]) -> Set<String> {
        var counts: [String: Int] = [:]
        for url in urls {
            counts[url.lastPathComponent, default: 0] += 1
        }
        return Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
    }
}

private struct WorkspaceCreateFolderRow: View {
    let title: String
    let subtitle: String?
    let isTicked: Bool
    let onToggle: (() -> Void)?
    let onRemove: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 10) {
            if let onToggle {
                Button(action: onToggle) {
                    HStack(spacing: 10) {
                        Image(systemName: isTicked ? "checkmark.square.fill" : "square")
                            .font(.ui(size: 14))
                            .foregroundStyle(isTicked ? AnyShapeStyle(Chrome.accent) : AnyShapeStyle(Chrome.secondaryText))
                            .frame(width: 18)
                        rowLabels
                        Spacer(minLength: 8)
                    }
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(Text(verbatim: Chrome.localized(isTicked ? "Selected" : "Not selected")))
            } else {
                Image.themed("folder")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 18)
                rowLabels
                Spacer(minLength: 8)
            }

            if let onRemove {
                Button(action: onRemove) {
                    Image.themed("xmark")
                        .font(.ui(.caption, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(Text("Remove folder"))
                .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Remove %@"), title)))
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 34)
        .background {
            shape.fill(isHovering ? Chrome.overlay(0.05) : .clear)
        }
        .onHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
        .pointerStyle(.default)
    }

    private var rowLabels: some View {
        HStack(spacing: 6) {
            Text(verbatim: title)
                .font(.ui(.body))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

private struct WorkspaceCreateActionRow: View {
    let title: String
    let symbol: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                Image.themed(symbol)
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 18)
                Text(verbatim: title)
                    .font(.ui(.body))
                    .foregroundStyle(Chrome.primaryText)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background {
            shape.fill(isHovering ? Chrome.overlay(0.05) : .clear)
        }
        .onHover { hovering in
            if isHovering != hovering {
                isHovering = hovering
            }
        }
        .pointerStyle(.default)
    }
}
