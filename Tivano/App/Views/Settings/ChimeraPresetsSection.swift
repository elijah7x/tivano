import SwiftUI

struct ChimeraPresetsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.solidSurfaces) private var solidSurfaces
    @State private var expandedID: ChimeraPreset.ID?
    @State private var isLibraryPresented = false

    private enum RoleGridRow: Identifiable {
        case pair(ChimeraPreset, ChimeraPreset?)
        case expanded(ChimeraPreset)

        var id: String {
            switch self {
            case .pair(let left, let right):
                right.map { "pair:\(left.id.uuidString):\($0.id.uuidString)" } ?? "single:\(left.id.uuidString)"
            case .expanded(let preset):
                "expanded:\(preset.id.uuidString)"
            }
        }
    }

    private var availableLibraryCount: Int {
        let activeBuiltins = Set(model.settings.chimeraPresets.compactMap(\.builtin))
        return ChimeraCategory.allCases.reduce(0) { total, category in
            total + ChimeraBuiltin.libraryCases(in: category).filter { !activeBuiltins.contains($0) }.count
        }
    }

    var body: some View {
        let settings = model.settings
        let customs = settings.chimeraPresets.filter(\.isCustomRole)
        let availableCount = availableLibraryCount

        VStack(alignment: .leading, spacing: 16) {
            setupCalloutCard

            rosterToolbar(availableCount: availableCount)

            ForEach(ChimeraDifficulty.allCases, id: \.self) { tier in
                let tierPresets = settings.chimeraPresets
                    .filter { !$0.isCustomRole && $0.difficulty == tier }
                    .sorted { ($0.builtin?.difficultyRank ?? 0) < ($1.builtin?.difficultyRank ?? 0) }
                if !tierPresets.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        tierHeader(tier)
                        roleRows(tierPresets)
                    }
                }
            }

            if !customs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    customHeader
                    roleRows(customs)
                }
            }
        }
        .onChange(of: settings.chimeraPresets.map(\.id)) { _, ids in
            if let expandedID, !ids.contains(expandedID) {
                self.expandedID = nil
            }
        }
    }

    private var setupCalloutCard: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.ui(size: 15, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Chrome.localized("Not sure how to assign models? Let an agent analyze your chats"))
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Chrome.localized("Summarizes your 30-day task mix and sub-agent run history to match models and suggest custom roles."))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.startChimeraRoleAnalysis()
            } label: {
                Label("Analyze & configure", systemImage: "arrow.up.right")
            }
            .chromePillButton(prominent: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(solidSurfaces?.card ?? Chrome.overlay(0.035))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.accentColor.opacity(0.05))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.5)
                }
        )
    }

    private func rosterToolbar(availableCount: Int) -> some View {
        let libraryTitle = availableCount > 0
            ? String(format: Chrome.localized("Role library (%lld)"), Int64(availableCount))
            : Chrome.localized("Role library")

        return HStack(alignment: .center, spacing: 12) {
            Text(verbatim: Chrome.localized("Ordered from light to deep tasks · Click any role to view or edit its prompt"))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Button {
                    isLibraryPresented.toggle()
                } label: {
                    Label {
                        Text(verbatim: libraryTitle)
                    } icon: {
                        Image(systemName: "square.grid.2x2")
                    }
                }
                .chromePillButton()
                .anchoredPopover(isPresented: $isLibraryPresented, arrowEdge: .bottom) {
                    ChimeraRoleLibraryPopover()
                }

                Button {
                    let added = ChimeraPreset(specialty: "", pick: nil)
                    withAnimation(Chrome.panelSlide) {
                        model.settings.chimeraPresets.append(added)
                        expandedID = added.id
                    }
                } label: {
                    Label("Custom role", systemImage: "plus")
                }
                .chromePillButton()
            }
        }
        .padding(.horizontal, 2)
    }

    private func tierHeader(_ tier: ChimeraDifficulty) -> some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Chrome.secondaryText.opacity(index < tier.dotCount ? 0.85 : 0.25))
                        .frame(width: 5, height: 5)
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: Chrome.localized(tier.title))
                .font(.ui(.subheadline, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
            Spacer(minLength: 8)
            Text(verbatim: Chrome.localized(tier.hint))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText.opacity(0.75))
        }
        .padding(.horizontal, 2)
    }

    private var customHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: Chrome.localized("Custom specialties"))
                .font(.ui(.subheadline, weight: .semibold))
                .foregroundStyle(Chrome.secondaryText)
            Spacer(minLength: 8)
            Text(verbatim: Chrome.localized("Add roles and prompts for your own workflow"))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText.opacity(0.75))
        }
        .padding(.horizontal, 2)
    }

    private func roleRows(_ presets: [ChimeraPreset]) -> some View {
        let rows = makeRows(for: presets)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { row in
                switch row {
                case .pair(let left, let right):
                    HStack(alignment: .top, spacing: 10) {
                        roleCard(for: left, isExpanded: false)
                        if let right {
                            roleCard(for: right, isExpanded: false)
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity)
                        }
                    }
                case .expanded(let preset):
                    roleCard(for: preset, isExpanded: true)
                }
            }
        }
    }

    private func makeRows(for presets: [ChimeraPreset]) -> [RoleGridRow] {
        var rows: [RoleGridRow] = []
        var pending: ChimeraPreset?
        for preset in presets {
            if preset.id == expandedID {
                if let waiting = pending {
                    rows.append(.pair(waiting, nil))
                    pending = nil
                }
                rows.append(.expanded(preset))
            } else if let waiting = pending {
                rows.append(.pair(waiting, preset))
                pending = nil
            } else {
                pending = preset
            }
        }
        if let waiting = pending {
            rows.append(.pair(waiting, nil))
        }
        return rows
    }

    private func roleCard(for preset: ChimeraPreset, isExpanded: Bool) -> some View {
        let id = preset.id
        return ChimeraRoleCard(
            preset: presetBinding(for: preset),
            isExpanded: isExpanded,
            onToggleExpand: {
                withAnimation(Chrome.panelSlide) {
                    expandedID = expandedID == id ? nil : id
                }
            },
            onCollapse: {
                if expandedID == id {
                    withAnimation(Chrome.panelSlide) {
                        expandedID = nil
                    }
                }
            },
            onRemove: {
                if expandedID == id { expandedID = nil }
                withAnimation(Chrome.panelSlide) {
                    model.settings.removeChimeraPreset(id)
                }
            }
        )
    }

    private func presetBinding(for preset: ChimeraPreset) -> Binding<ChimeraPreset> {
        let id = preset.id
        return Binding(
            get: { model.settings.chimeraPresets.first(where: { $0.id == id }) ?? preset },
            set: { newPreset in
                guard let index = model.settings.chimeraPresets.firstIndex(where: { $0.id == id }) else { return }
                model.settings.chimeraPresets[index] = newPreset
            }
        )
    }
}

private struct ChimeraRoleCard: View {
    @Environment(\.solidSurfaces) private var solidSurfaces
    @Binding var preset: ChimeraPreset
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onCollapse: () -> Void
    let onRemove: () -> Void

    @State private var isCardHovering = false
    @State private var isRemoveHovering = false

    private var titleInfo: (text: String, isPlaceholder: Bool) {
        let trimmedName = preset.name.trimmed
        if !trimmedName.isEmpty {
            return (trimmedName, false)
        }
        if let builtin = preset.builtin {
            return (Chrome.localized(builtin.title), false)
        }
        return (Chrome.localized("Custom role"), true)
    }

    private var originTag: String? {
        if preset.isLibraryRole { return Chrome.localized("Role library") }
        if preset.isCustomRole { return Chrome.localized("Custom") }
        return nil
    }

    private var promptSummary: String {
        let raw: String
        if let builtin = preset.builtin, preset.specialty.trimmed.isEmpty {
            raw = Chrome.localized(builtin.defaultPrompt)
        } else {
            raw = preset.effectivePrompt
        }
        return raw.replacingOccurrences(of: "\n", with: " ").trimmed
    }

    private var namePlaceholder: String {
        preset.builtin.map { Chrome.localized($0.title) } ?? Chrome.localized("Custom role")
    }

    private var promptPlaceholder: String {
        if let builtin = preset.builtin {
            return Chrome.localized(builtin.defaultPrompt)
        }
        return Chrome.localized("You are … Good at … Focus on …")
    }

    var body: some View {
        let title = titleInfo
        let prompt = promptSummary

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Button(action: onToggleExpand) {
                    HStack(alignment: .center, spacing: 9) {
                        Image(systemName: preset.systemImage)
                            .font(.ui(size: 13, weight: .medium))
                            .foregroundStyle(Chrome.primaryText.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: title.text)
                                .font(.ui(.body, weight: .semibold))
                                .foregroundStyle(title.isPlaceholder ? Chrome.secondaryText : Chrome.primaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let originTag {
                                Text(verbatim: originTag)
                                    .font(.ui(.subheadline))
                                    .foregroundStyle(Chrome.secondaryText.opacity(0.75))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerStyle(.default)
                .opacity(preset.enabled ? 1 : 0.5)

                if isCardHovering || isExpanded {
                    Button(action: onToggleExpand) {
                        Text(verbatim: Chrome.localized(isExpanded ? "Collapse" : "Prompt"))
                            .font(.ui(.subheadline, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.default)
                }

                SettingsSwitch(isOn: $preset.enabled)
                    .accessibilityLabel(Text(verbatim: title.text))
            }

            if !isExpanded {
                Button(action: onToggleExpand) {
                    Text(verbatim: prompt.isEmpty ? promptPlaceholder : prompt)
                        .font(.ui(.subheadline))
                        .foregroundStyle(prompt.isEmpty ? Chrome.secondaryText.opacity(0.65) : Chrome.secondaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerStyle(.default)
                .opacity(preset.enabled ? 1 : 0.5)
            }

            HStack(alignment: .center, spacing: 8) {
                ChimeraPickPicker(pick: $preset.pick, maxWidth: 220)
                    .opacity(preset.enabled ? 1 : 0.5)
                Spacer(minLength: 4)
                if preset.isRemovable && !isExpanded {
                    Button(role: .destructive, action: onRemove) {
                        Text(verbatim: Chrome.localized(preset.isLibraryRole ? "Return to library" : "Remove"))
                            .font(.ui(.subheadline, weight: .medium))
                            .foregroundStyle(isRemoveHovering ? Color.red : Chrome.secondaryText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.default)
                    .opacity(isCardHovering ? 1 : 0)
                    .allowsHitTesting(isCardHovering)
                    .onHover { hovering in
                        if isRemoveHovering != hovering {
                            withAnimation(Chrome.hover) { isRemoveHovering = hovering }
                        }
                    }
                }
            }

            if isExpanded {
                inlineEditor
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(solidSurfaces?.elevated ?? Chrome.overlay(0.045))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isExpanded
                                ? Color.accentColor.opacity(0.26)
                                : (solidSurfaces?.hairline ?? Chrome.overlay(0.08)),
                            lineWidth: 0.5
                        )
                }
        )
        .onHover { hovering in
            if isCardHovering != hovering {
                withAnimation(Chrome.hover) { isCardHovering = hovering }
            }
        }
    }

    private var inlineEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider().opacity(0.5)

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: Chrome.localized("Name"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                TextField("", text: $preset.name, prompt: Text(verbatim: namePlaceholder))
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .font(.ui(.body))
                    .foregroundStyle(Chrome.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Chrome.overlay(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityLabel(Text("Name"))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: Chrome.localized("Prompt"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $preset.specialty)
                        .font(.ui(.body))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .accessibilityLabel(Text("Prompt"))
                    if preset.specialty.isEmpty {
                        Text(verbatim: promptPlaceholder)
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.secondaryText)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 84)
                .background(Chrome.overlay(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            HStack(spacing: 8) {
                if preset.builtin != nil {
                    Button {
                        preset.specialty = ""
                        preset.name = ""
                    } label: {
                        Text(verbatim: Chrome.localized("Restore default"))
                    }
                    .chromePillButton()
                    .disabled(preset.specialty.isEmpty && preset.name.isEmpty)
                }
                if preset.isRemovable {
                    Button(role: .destructive, action: onRemove) {
                        Text(verbatim: Chrome.localized(preset.isLibraryRole ? "Return to library" : "Delete role"))
                    }
                    .chromePillButton()
                }
                Spacer()
                Button(action: onCollapse) {
                    Text(verbatim: Chrome.localized("Done"))
                }
                .chromePillButton(prominent: true)
            }
        }
    }
}
