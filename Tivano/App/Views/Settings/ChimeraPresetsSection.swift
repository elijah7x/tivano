import AppKit
import SwiftUI

struct ChimeraPresetsSection: View {
    @Environment(AppModel.self) private var model
    @State private var isLibraryPresented = false
    @State private var isNewRolePresented = false
    @State private var columnHover = ChimeraColumnHover(slotCount: Self.fixedSlotCount)
    @State private var trackWidth: CGFloat = Self.defaultTrackWidth
    @State private var highlightedPresetID: ChimeraPreset.ID?
    @State private var pendingScrollPresetID: ChimeraPreset.ID?
    @State private var showCreatedFeedback = false

    private static let fixedSlotCount = 3
    nonisolated private static let roleColumnWidth: CGFloat = 128
    private static let otherColumnWidth: CGFloat = 172
    nonisolated private static let tableHorizontalPadding: CGFloat = 10
    private static let defaultTrackWidth: CGFloat = 680 - tableHorizontalPadding * 2 - roleColumnWidth

    private var availableLibraryCount: Int {
        let existingBuiltins = Set(model.settings.chimeraPresets.compactMap(\.builtin))
        let unaddedBuiltins = ChimeraCategory.allCases.reduce(0) { total, category in
            total + ChimeraBuiltin.libraryCases(in: category).filter { !existingBuiltins.contains($0) }.count
        }
        let disabledCount = model.settings.chimeraPresets.filter { !$0.enabled }.count
        return unaddedBuiltins + disabledCount
    }

    private var catalogTargetProviders: [ProviderKind] {
        var seen = Set<ProviderKind>()
        var ordered: [ProviderKind] = []
        let candidates: [ProviderKind] =
            ProviderKind.alphabetical.filter { model.settings.isEnabled($0) && model.providers.status($0).isInstalled }
            + model.settings.chimeraPresets.compactMap { $0.pick?.provider }
            + model.settings.chimeraPresets.compactMap { $0.backup?.provider }
            + model.settings.chimeraPinnedColumns.compactMap { $0?.provider }
            + model.settings.chimeraPresets.compactMap { model.settings.chimeraRoleOtherPicks[$0.id]?.provider }
        for provider in candidates where seen.insert(provider).inserted {
            ordered.append(provider)
        }
        return ordered
    }

    private var routingAnimation: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: 0.14)
            : .spring(response: 0.30, dampingFraction: 0.82)
    }

    var body: some View {
        @Bindable var settings = model.settings
        let enabledPresets = ChimeraPreset.ordered(settings.chimeraPresets.filter(\.enabled))
        let effectiveColumns = resolvedSlotColumns()

        let builtins = enabledPresets.filter { !$0.isCustomRole }
        let customs = enabledPresets.filter(\.isCustomRole)

        ChromeSection(title: "Adaptive roles", trailing: AnyView(headerControls)) {
            Text(verbatim: Chrome.localized("Click a column header to set up to 3 common models, or use Other models on the right (Follow the lead by default). Click a role name to edit its prompt."))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)

            ChromeCard {
                VStack(alignment: .leading, spacing: 0) {
                    ChimeraRoutingHeaderRow(
                        effectiveColumns: effectiveColumns,
                        enabledPresets: enabledPresets,
                        roleColumnWidth: Self.roleColumnWidth,
                        otherColumnWidth: Self.otherColumnWidth,
                        columnHover: columnHover,
                        onReplaceColumn: { index, newPick, moveRoles in
                            replaceColumn(
                                at: index,
                                in: effectiveColumns,
                                with: newPick,
                                moveExistingRoles: moveRoles
                            )
                        },
                        onClearColumn: { index in
                            clearColumn(at: index, in: effectiveColumns)
                        }
                    )
                    .padding(.horizontal, Self.tableHorizontalPadding)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                    if enabledPresets.isEmpty {
                        HStack(spacing: 10) {
                            Text(verbatim: Chrome.localized("Disabled roles stay in the role library with their prompt and model preserved."))
                                .font(.ui(.subheadline))
                                .foregroundStyle(Chrome.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button {
                                isLibraryPresented = true
                            } label: {
                                Label {
                                    Text(verbatim: Chrome.localized("Role library"))
                                } icon: {
                                    Image(systemName: "square.grid.2x2")
                                }
                            }
                            .chromePillButton()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(builtins) { preset in
                                routingRow(
                                    for: preset,
                                    effectiveColumns: effectiveColumns
                                )
                            }

                            if !builtins.isEmpty && !customs.isEmpty {
                                Divider()
                                    .opacity(0.35)
                                    .padding(.vertical, 4)
                            }

                            ForEach(customs) { preset in
                                routingRow(
                                    for: preset,
                                    effectiveColumns: effectiveColumns
                                )
                            }
                        }
                        .padding(.horizontal, Self.tableHorizontalPadding)
                        .padding(.top, 2)
                        .padding(.bottom, 8)
                    }

                    ChromeRowDivider()

                    ChromeRow(
                        title: "Auto-dispatch",
                        detail: "Send sub-agents out as soon as the lead picks them, without waiting for you."
                    ) {
                        SettingsSwitch(isOn: $settings.chimeraAutoDispatch)
                            .accessibilityLabel(Text("Auto-dispatch"))
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    max(0, proxy.size.width - Self.tableHorizontalPadding * 2 - Self.roleColumnWidth)
                } action: { width in
                    if abs(trackWidth - width) > 0.25 {
                        trackWidth = width
                    }
                }
            }
            .task(id: catalogTargetProviders) {
                for provider in catalogTargetProviders {
                    guard !Task.isCancelled else { return }
                    await model.providers.loadCatalog(provider)
                }
            }
            .task(id: highlightedPresetID) {
                guard highlightedPresetID != nil else { return }
                try? await Task.sleep(for: .seconds(2.6))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.45)) {
                    highlightedPresetID = nil
                    showCreatedFeedback = false
                }
            }
        }
    }

    private var headerControls: some View {
        let availableCount = availableLibraryCount
        let libraryTitle = availableCount > 0
            ? String(format: Chrome.localized("Role library (%lld)"), Int64(availableCount))
            : Chrome.localized("Role library")

        return HStack(spacing: 8) {
            Button {
                model.startChimeraRoleAnalysis()
            } label: {
                Label {
                    Text(verbatim: Chrome.localized("Analyze & configure"))
                } icon: {
                    Image(systemName: "sparkles")
                }
            }
            .chromePillButton()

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

            if showCreatedFeedback {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(verbatim: Chrome.localized("Added"))
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText)
                }
                .padding(.horizontal, 6)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }

            Button {
                isNewRolePresented.toggle()
            } label: {
                Label {
                    Text(verbatim: Chrome.localized("Custom role"))
                } icon: {
                    Image(systemName: "plus")
                }
            }
            .chromePillButton()
            .anchoredPopover(isPresented: $isNewRolePresented, arrowEdge: .bottom) {
                NewCustomRolePopover { createdID in
                    pendingScrollPresetID = createdID
                    withAnimation(Chrome.panelSlide) {
                        highlightedPresetID = createdID
                        showCreatedFeedback = true
                    }
                }
            }
        }
    }

    private func routingRow(
        for preset: ChimeraPreset,
        effectiveColumns: [ChimeraPick?]
    ) -> some View {
        let id = preset.id
        return ChimeraRoutingRow(
            preset: presetBinding(for: preset),
            effectiveColumns: effectiveColumns,
            roleColumnWidth: Self.roleColumnWidth,
            otherColumnWidth: Self.otherColumnWidth,
            trackWidth: trackWidth,
            columnHover: columnHover,
            isHighlighted: highlightedPresetID == id,
            pendingScrollToMe: pendingScrollPresetID == id,
            routingAnimation: routingAnimation,
            onScrolledIntoView: {
                if pendingScrollPresetID == id {
                    pendingScrollPresetID = nil
                }
            },
            onRemove: {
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

    // MARK: - Fixed 3-slot column resolution & mutations

    private func storedSlotColumns() -> [ChimeraPick?] {
        var slots: [ChimeraPick?] = Array(model.settings.chimeraPinnedColumns.prefix(Self.fixedSlotCount))
        while slots.count < Self.fixedSlotCount {
            slots.append(nil)
        }
        return slots
    }

    private func resolvedSlotColumns() -> [ChimeraPick?] {
        storedSlotColumns().map { slot in
            guard let pick = slot,
                  pick.model?.trimmed.nilIfEmpty != "default",
                  model.chimeraCanRun(pick) else {
                return nil
            }
            return ChimeraPick(
                provider: pick.provider,
                model: pick.model?.trimmed.nilIfEmpty,
                effort: pick.effort?.trimmed.nilIfEmpty
            )
        }
    }

    private func isPresetInFixedSlot(_ preset: ChimeraPreset, slotKey: ChimeraColumnKey) -> Bool {
        guard let existing = preset.pick, ChimeraColumnKey(existing) == slotKey else { return false }
        if model.settings.chimeraRoleUsesOtherSlot.contains(preset.id),
           let savedOther = model.settings.chimeraRoleOtherPicks[preset.id],
           ChimeraColumnKey(savedOther) == slotKey {
            return false
        }
        return true
    }

    private func replaceColumn(
        at index: Int,
        in effectiveColumns: [ChimeraPick?],
        with newPick: ChimeraPick,
        moveExistingRoles: Bool
    ) {
        guard effectiveColumns.indices.contains(index) else { return }
        let normalizedNew = ChimeraPick(
            provider: newPick.provider,
            model: newPick.model?.trimmed.nilIfEmpty,
            effort: newPick.effort?.trimmed.nilIfEmpty
        )
        guard model.chimeraCanRun(normalizedNew) else { return }
        let oldKey = effectiveColumns[index].map(ChimeraColumnKey.init)
        let newKey = ChimeraColumnKey(normalizedNew)

        withAnimation(routingAnimation) {
            if let oldKey, moveExistingRoles {
                var updatedPresets = model.settings.chimeraPresets
                var presetsChanged = false
                for idx in updatedPresets.indices where updatedPresets[idx].enabled {
                    if isPresetInFixedSlot(updatedPresets[idx], slotKey: oldKey) {
                        updatedPresets[idx].pick = normalizedNew
                        presetsChanged = true
                    }
                }
                if presetsChanged {
                    model.settings.chimeraPresets = updatedPresets
                }
            }

            var nextColumns = storedSlotColumns()
            if let existingIdx = nextColumns.firstIndex(where: { $0.map { ChimeraColumnKey($0) == newKey } ?? false }),
               existingIdx != index {
                nextColumns.swapAt(index, existingIdx)
                nextColumns[index] = normalizedNew
            } else {
                nextColumns[index] = normalizedNew
            }
            model.settings.chimeraPinnedColumns = nextColumns
        }
    }

    private func clearColumn(at index: Int, in effectiveColumns: [ChimeraPick?]) {
        guard effectiveColumns.indices.contains(index),
              effectiveColumns[index] != nil else { return }

        withAnimation(routingAnimation) {
            var nextColumns = storedSlotColumns()
            nextColumns[index] = nil
            model.settings.chimeraPinnedColumns = nextColumns
        }
    }
}

// MARK: - Helpers

/// Per-column hover state backed by independent `ObservedValue<Bool>` cells so pointer moves
/// only invalidate the header and dot cells in the affected column, not the whole table.
@MainActor
private final class ChimeraColumnHover {
    private var activeColumn: Int?
    private let slots: [ObservedValue<Bool>]

    init(slotCount: Int) {
        slots = (0..<slotCount).map { _ in ObservedValue(false) }
    }

    func isHovered(_ column: Int) -> Bool {
        guard slots.indices.contains(column) else { return false }
        return slots[column].value
    }

    func setHovered(_ hovering: Bool, column: Int) {
        if hovering {
            guard activeColumn != column else { return }
            if let previous = activeColumn, slots.indices.contains(previous) {
                slots[previous].value = false
            }
            activeColumn = column
            if slots.indices.contains(column) {
                slots[column].value = true
            }
        } else if activeColumn == column {
            activeColumn = nil
            if slots.indices.contains(column) {
                slots[column].value = false
            }
        }
    }
}

private struct ChimeraColumnKey: Hashable {
    let provider: ProviderKind
    let model: String?
    let effort: String?

    init(provider: ProviderKind, model: String?, effort: String? = nil) {
        self.provider = provider
        self.model = model?.trimmed.nilIfEmpty
        self.effort = effort?.trimmed.nilIfEmpty
    }

    init(_ pick: ChimeraPick) {
        self.init(provider: pick.provider, model: pick.model, effort: pick.effort)
    }
}

@MainActor
private enum ChimeraRoutingFormat {
    static func shortModelName(for pick: ChimeraPick, registry: ProviderRegistry) -> String {
        if let modelID = pick.model?.trimmed.nilIfEmpty {
            if let option = registry.model(modelID, for: pick.provider) {
                return option.shortName
            }
            if pick.provider == .tivanoCode, let parsed = BYOKModelRef.parse(modelID) {
                return parsed.modelID
            }
            return modelID
        }
        return registry.defaultModel(for: pick.provider)?.shortName ?? Chrome.localized("Default model")
    }

    static func compactPickLabel(for pick: ChimeraPick, registry: ProviderRegistry) -> String {
        let modelName = shortModelName(for: pick, registry: registry)
        if let effort = pick.effort?.trimmed.nilIfEmpty {
            return "\(modelName) · \(Chrome.localized(ModelOption.effortTitle(effort)))"
        }
        return modelName
    }

    static func fullModelSummary(for pick: ChimeraPick, registry: ProviderRegistry) -> String {
        let modelName = shortModelName(for: pick, registry: registry)
        if let effort = pick.effort?.trimmed.nilIfEmpty {
            return "\(pick.provider.displayName) · \(modelName) · \(Chrome.localized(ModelOption.effortTitle(effort)))"
        }
        return "\(pick.provider.displayName) · \(modelName)"
    }

    static func activeDotColor(isAvailable: Bool = true) -> Color {
        isAvailable ? Chrome.accent.opacity(0.86) : .orange
    }
}

// MARK: - Column Header Row

private struct ChimeraRoutingHeaderRow: View {
    @Environment(AppModel.self) private var model
    let effectiveColumns: [ChimeraPick?]
    let enabledPresets: [ChimeraPreset]
    let roleColumnWidth: CGFloat
    let otherColumnWidth: CGFloat
    let columnHover: ChimeraColumnHover
    let onReplaceColumn: (Int, ChimeraPick, Bool) -> Void
    let onClearColumn: (Int) -> Void

    @State private var editingColumnIndex: Int?

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: Chrome.localized("Role"))
                .font(.ui(size: 11.5, weight: .medium))
                .foregroundStyle(Chrome.secondaryText.opacity(0.75))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 9)
                .frame(width: roleColumnWidth, alignment: .leading)

            HStack(spacing: 0) {
                // Columns 0..<3: Fixed configurable common model slots (including empty slots)
                ForEach(Array(effectiveColumns.enumerated()), id: \.offset) { offset, pick in
                    let colIndex = offset
                    let colKey = pick.map(ChimeraColumnKey.init)
                    let colCount = colKey.map { key in
                        enabledPresets.filter { preset in
                            guard let existing = preset.pick, ChimeraColumnKey(existing) == key else { return false }
                            if model.settings.chimeraRoleUsesOtherSlot.contains(preset.id),
                               let savedOther = model.settings.chimeraRoleOtherPicks[preset.id],
                               ChimeraColumnKey(savedOther) == key {
                                return false
                            }
                            return true
                        }.count
                    } ?? 0
                    let isEditing = Binding<Bool>(
                        get: { editingColumnIndex == offset },
                        set: { shown in
                            if shown {
                                editingColumnIndex = offset
                            } else if editingColumnIndex == offset {
                                editingColumnIndex = nil
                            }
                        }
                    )
                    ChimeraColumnHeaderButton(
                        pick: pick,
                        columnOffset: offset,
                        columnIndex: colIndex,
                        roleCount: colCount,
                        columnHover: columnHover,
                        isEditing: isEditing,
                        onReplaceColumn: onReplaceColumn,
                        onClearColumn: onClearColumn
                    )
                    .frame(maxWidth: .infinity)
                }

                // Rightmost static "Other models" column header
                otherModelsHeader
                    .frame(width: otherColumnWidth)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: 40)
        .background(Chrome.overlay(0.03), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var otherModelsHeader: some View {
        Text(verbatim: Chrome.localized("Other models"))
            .font(.ui(size: 11.5, weight: .medium))
            .foregroundStyle(Chrome.primaryText)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, 26)
            .padding(.trailing, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

private struct ChimeraColumnHeaderButton: View {
    @Environment(AppModel.self) private var model
    let pick: ChimeraPick?
    let columnOffset: Int
    let columnIndex: Int
    let roleCount: Int
    let columnHover: ChimeraColumnHover
    @Binding var isEditing: Bool
    let onReplaceColumn: (Int, ChimeraPick, Bool) -> Void
    let onClearColumn: (Int) -> Void

    var body: some View {
        let isHot = columnHover.isHovered(columnIndex) || isEditing
        let helpText = pick.map { ChimeraRoutingFormat.fullModelSummary(for: $0, registry: model.providers) }
            ?? Chrome.localized("Choose a model")

        Button {
            isEditing.toggle()
        } label: {
            Group {
                if let pick {
                    VStack(spacing: 1.5) {
                        HStack(spacing: 3) {
                            Text(verbatim: ChimeraRoutingFormat.compactPickLabel(for: pick, registry: model.providers))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Chrome.primaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(Chrome.chevronFont)
                                .foregroundStyle(Chrome.secondaryText.opacity(isHot ? 0.85 : 0.45))
                        }
                        HStack(spacing: 3) {
                            ProviderIcon(provider: pick.provider, size: 10)
                            Text(verbatim: pick.provider.displayName)
                                .font(.ui(size: 10))
                                .foregroundStyle(Chrome.secondaryText.opacity(0.62))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(Chrome.secondaryText.opacity(isHot ? 0.9 : 0.65))
                        Text(verbatim: Chrome.localized("Choose a model"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText.opacity(isHot ? 0.95 : 0.72))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(Chrome.chevronFont)
                            .foregroundStyle(Chrome.secondaryText.opacity(isHot ? 0.85 : 0.45))
                    }
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isHot ? Chrome.overlay(0.06) : .clear)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .help(Text(verbatim: helpText))
        .onHover { hovering in
            columnHover.setHovered(hovering, column: columnIndex)
        }
        .anchoredPopover(isPresented: $isEditing, arrowEdge: .bottom, sizing: .tracksContent) {
            ChimeraColumnModelPopover(
                currentPick: pick,
                roleCount: roleCount,
                onClear: pick != nil ? { onClearColumn(columnOffset) } : nil
            ) { newPick, moveRoles in
                onReplaceColumn(columnOffset, newPick, moveRoles)
            }
        }
    }
}

// MARK: - Single Role Routing Row

private struct ChimeraRoutingRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.settingsStickyContext) private var stickyContext
    @Binding var preset: ChimeraPreset
    let effectiveColumns: [ChimeraPick?]
    let roleColumnWidth: CGFloat
    let otherColumnWidth: CGFloat
    let trackWidth: CGFloat
    let columnHover: ChimeraColumnHover
    let isHighlighted: Bool
    let pendingScrollToMe: Bool
    let routingAnimation: Animation
    let onScrolledIntoView: () -> Void
    let onRemove: () -> Void

    @State private var isRowHovering = false
    @State private var isRoleEditorPresented = false
    @State private var isOtherPickerPresented = false
    @State private var isOtherDotHovering = false
    @State private var isOtherLabelHovering = false

    private struct RowScrollGeometry: Equatable {
        let contentMinY: CGFloat
        let contentMaxY: CGFloat
        let viewportHeight: CGFloat
    }

    private struct OtherSlotPresentation: Equatable {
        let contentOpacity: Double
        let iconSaturation: Double
        let chevronOpacity: Double

        static func resolve(
            isActive: Bool,
            isLabelHot: Bool,
            isDotHovering: Bool,
            isRowHovering: Bool
        ) -> Self {
            if isActive {
                return Self(contentOpacity: 1, iconSaturation: 1, chevronOpacity: 1)
            }
            if isLabelHot {
                return Self(contentOpacity: 0.92, iconSaturation: 1, chevronOpacity: 1)
            }
            if isDotHovering {
                return Self(contentOpacity: 0.84, iconSaturation: 1, chevronOpacity: 0.85)
            }
            if isRowHovering {
                return Self(contentOpacity: 0.44, iconSaturation: 0, chevronOpacity: 0)
            }
            return Self(contentOpacity: 0, iconSaturation: 0, chevronOpacity: 0)
        }
    }

    private var displayTitle: String {
        if let custom = preset.name.trimmed.nilIfEmpty {
            return custom
        }
        if let builtin = preset.builtin {
            return Chrome.localized(builtin.title)
        }
        return Chrome.localized("Custom role")
    }

    private var isBuiltinModified: Bool {
        preset.builtin != nil && (!preset.name.trimmed.isEmpty || !preset.specialty.trimmed.isEmpty)
    }

    /// 0..<effectiveColumns.count = configured common slots; nil = rightmost Other models column (dedicated model or Follow the lead).
    private var activeFixedSlot: Int? {
        guard let pick = preset.pick else { return nil }
        let key = ChimeraColumnKey(pick)
        if model.settings.chimeraRoleUsesOtherSlot.contains(preset.id),
           let savedOther = model.settings.chimeraRoleOtherPicks[preset.id],
           ChimeraColumnKey(savedOther) == key {
            return nil
        }
        return effectiveColumns.firstIndex(where: { $0.map { ChimeraColumnKey($0) == key } ?? false })
    }

    var body: some View {
        let mainColumnCount = effectiveColumns.count
        let selectedSlot = activeFixedSlot
        let isOtherSlotActive = selectedSlot == nil
        let isPickAvailable = preset.pick.map { model.chimeraCanRun($0) } ?? true
        let puckColor = ChimeraRoutingFormat.activeDotColor(isAvailable: isPickAvailable)
        let savedOtherPick = model.settings.chimeraRoleOtherPicks[preset.id]
        let displayOtherPick: ChimeraPick? = isOtherSlotActive ? preset.pick : savedOtherPick
        let mainWidth = max(0, trackWidth - otherColumnWidth)
        let colWidth = mainColumnCount > 0 ? mainWidth / CGFloat(mainColumnCount) : 0
        let puckX: CGFloat = if let slot = selectedSlot {
            colWidth * (CGFloat(slot) + 0.5)
        } else {
            mainWidth + 13
        }

        HStack(spacing: 0) {
            // Left role name button
            Button {
                isRoleEditorPresented.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: preset.systemImage)
                        .font(.ui(size: 12.5, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText)
                        .frame(width: 16, alignment: .center)
                    Text(verbatim: displayTitle)
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isBuiltinModified {
                        Circle()
                            .fill(Chrome.accent)
                            .frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 9)
                .frame(width: roleColumnWidth, height: 30, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isRoleEditorPresented || isRowHovering ? Chrome.overlay(0.06) : .clear)
                )
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)
            .anchoredPopover(isPresented: $isRoleEditorPresented, arrowEdge: .trailing) {
                ChimeraRoleEditPopover(preset: $preset, onRemove: onRemove)
            }

            // Right track area with animated column-locked puck
            ZStack(alignment: .leading) {
                // Subtle hover track rail connecting all 4 routing columns
                if mainColumnCount > 0 {
                    let railStart = colWidth * 0.5
                    let railEnd = mainWidth + 13
                    let railLength = max(0, railEnd - railStart)
                    Capsule(style: .continuous)
                        .fill(Chrome.overlay(0.08))
                        .frame(width: railLength, height: 2)
                        .offset(x: railStart)
                        .opacity(isRowHovering ? 1 : 0)
                        .animation(Chrome.hover, value: isRowHovering)
                        .allowsHitTesting(false)
                }

                HStack(spacing: 0) {
                    // Columns 0..<3 dot hit targets (empty slots are quiet placeholders)
                    ForEach(0..<mainColumnCount, id: \.self) { col in
                        if let targetPick = effectiveColumns[col] {
                            let accessibilityLabel = "\(displayTitle) · \(ChimeraRoutingFormat.fullModelSummary(for: targetPick, registry: model.providers))"
                            ChimeraRoutingDotButton(
                                columnIndex: col,
                                columnHover: columnHover,
                                accessibilityLabel: accessibilityLabel,
                                isSelected: selectedSlot == col
                            ) {
                                if isOtherSlotActive,
                                   let currentOther = preset.pick,
                                   model.settings.chimeraRoleOtherPicks[preset.id] != currentOther {
                                    model.settings.setChimeraRoleOtherPick(currentOther, for: preset.id)
                                }
                                model.settings.setChimeraRoleUsesOtherSlot(false, for: preset.id)
                                withAnimation(routingAnimation) {
                                    preset.pick = targetPick
                                }
                            }
                        } else {
                            ZStack {
                                Circle()
                                    .fill(Chrome.overlay(0.08))
                                    .frame(width: 4, height: 4)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .allowsHitTesting(false)
                        }
                    }

                    // Rightmost "Other models" slot (dedicated model or Follow the lead)
                    otherSlotView(
                        savedOtherPick: savedOtherPick,
                        displayOtherPick: displayOtherPick,
                        isOtherSlotActive: isOtherSlotActive
                    )
                    .frame(width: otherColumnWidth, height: 34)
                }

                // Refined calm active puck indicator
                Circle()
                    .fill(puckColor)
                    .frame(width: 9, height: 9)
                    .overlay {
                        Circle()
                            .strokeBorder(.white.opacity(0.35), lineWidth: 0.5)
                    }
                    .background {
                        Circle()
                            .fill(puckColor.opacity(0.14))
                            .frame(width: 15, height: 15)
                    }
                    .position(x: puckX, y: 17)
                    .animation(routingAnimation, value: selectedSlot)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
        }
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHighlighted ? Chrome.accent.opacity(0.14) : .clear)
        )
        .overlay {
            if isHighlighted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Chrome.accent.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .background {
            if pendingScrollToMe {
                Color.clear
                    .allowsHitTesting(false)
                    .onGeometryChange(for: RowScrollGeometry.self) { proxy in
                        let contentFrame = proxy.frame(in: .named(SettingsStickyCoordinates.space))
                        let viewportHeight = proxy.bounds(of: .scrollView)?.height ?? 0
                        return RowScrollGeometry(
                            contentMinY: contentFrame.minY,
                            contentMaxY: contentFrame.maxY,
                            viewportHeight: viewportHeight
                        )
                    } action: { geo in
                        scrollIntoViewIfNeeded(geo)
                    }
            }
        }
        .onHover { hovering in
            if isRowHovering != hovering {
                withAnimation(Chrome.hover) { isRowHovering = hovering }
            }
        }
    }

    private func scrollIntoViewIfNeeded(_ geo: RowScrollGeometry) {
        guard pendingScrollToMe,
              let stickyContext,
              geo.viewportHeight > 0,
              geo.contentMaxY > 0 else { return }
        let visibleTop = stickyContext.travel + stickyContext.topInset
        let visibleBottom = stickyContext.travel + geo.viewportHeight - 28
        if geo.contentMaxY > visibleBottom {
            let targetY = max(0, geo.contentMaxY - geo.viewportHeight + 72)
            stickyContext.scrollRequest = SettingsScrollOffset.ScrollRequest(y: targetY, then: {})
        } else if geo.contentMinY < visibleTop {
            let targetY = max(0, geo.contentMinY - stickyContext.topInset - 12)
            stickyContext.scrollRequest = SettingsScrollOffset.ScrollRequest(y: targetY, then: {})
        }
        onScrolledIntoView()
    }

    private func otherSlotView(
        savedOtherPick: ChimeraPick?,
        displayOtherPick: ChimeraPick?,
        isOtherSlotActive: Bool
    ) -> some View {
        let isOtherAvailable = displayOtherPick.map { model.chimeraCanRun($0) } ?? true
        let isLabelHot = isOtherLabelHovering || isOtherPickerPresented
        let presentation = OtherSlotPresentation.resolve(
            isActive: isOtherSlotActive,
            isLabelHot: isLabelHot,
            isDotHovering: isOtherDotHovering,
            isRowHovering: isRowHovering
        )
        let rawOtherName = displayOtherPick.map { ChimeraRoutingFormat.compactPickLabel(for: $0, registry: model.providers) }
        let otherModelName = rawOtherName.map { name in
            isOtherAvailable ? name : String(format: Chrome.localized("%@ (unavailable)"), name)
        }
        let helpText: String = {
            guard let displayOtherPick else { return Chrome.localized("Follow the lead") }
            let summary = ChimeraRoutingFormat.fullModelSummary(for: displayOtherPick, registry: model.providers)
            return isOtherAvailable ? summary : String(format: Chrome.localized("%@ (unavailable)"), summary)
        }()
        let canClearOther = savedOtherPick != nil || (isOtherSlotActive && preset.pick != nil)

        return HStack(spacing: 0) {
            if isOtherSlotActive {
                Color.clear
                    .frame(width: 26, height: 34)
                    .allowsHitTesting(false)
            } else {
                Button {
                    isOtherDotHovering = false
                    if let saved = savedOtherPick {
                        model.settings.setChimeraRoleOtherPick(saved, for: preset.id)
                        model.settings.setChimeraRoleUsesOtherSlot(true, for: preset.id)
                        withAnimation(routingAnimation) {
                            preset.pick = saved
                        }
                    } else {
                        model.settings.setChimeraRoleUsesOtherSlot(false, for: preset.id)
                        withAnimation(routingAnimation) {
                            preset.pick = nil
                        }
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                isOtherDotHovering
                                    ? Chrome.accent.opacity(0.55)
                                    : Chrome.overlay(0.18)
                            )
                            .frame(width: isOtherDotHovering ? 7 : 4, height: isOtherDotHovering ? 7 : 4)
                            .animation(Chrome.hover, value: isOtherDotHovering)
                    }
                    .frame(width: 26, height: 34)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerStyle(.default)
                .accessibilityLabel(Text(verbatim: "\(displayTitle) · \(helpText)"))
                .help(Text(verbatim: helpText))
                .onHover { hovering in
                    if isOtherDotHovering != hovering {
                        withAnimation(Chrome.hover) { isOtherDotHovering = hovering }
                    }
                }
            }

            Button {
                isOtherPickerPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    if let otherPick = displayOtherPick, let otherModelName {
                        if !isOtherAvailable {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(presentation.iconSaturation > 0 ? Color.orange : Chrome.secondaryText)
                        } else {
                            ProviderIcon(provider: otherPick.provider, size: 11)
                                .saturation(presentation.iconSaturation)
                        }
                        Text(verbatim: otherModelName)
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                isOtherAvailable || presentation.iconSaturation == 0
                                    ? Chrome.primaryText
                                    : Color.orange
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Image(systemName: "doc.on.doc")
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Chrome.secondaryText)
                        Text(verbatim: Chrome.localized("Follow the lead"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Chrome.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                        .foregroundStyle(Chrome.secondaryText)
                        .opacity(presentation.chevronOpacity)
                }
                .opacity(presentation.contentOpacity)
                .animation(Chrome.hover, value: presentation)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isLabelHot ? Chrome.overlay(0.06) : .clear)
                )
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)
            .accessibilityLabel(Text(verbatim: "\(displayTitle) · \(helpText)"))
            .accessibilityAddTraits(isOtherSlotActive ? [.isSelected] : [])
            .help(Text(verbatim: helpText))
            .onHover { hovering in
                if isOtherLabelHovering != hovering {
                    withAnimation(Chrome.hover) { isOtherLabelHovering = hovering }
                }
            }
            .anchoredPopover(isPresented: $isOtherPickerPresented, arrowEdge: .bottom, sizing: .tracksContent) {
                ChimeraRowOtherModelPopover(
                    roleName: displayTitle,
                    systemImage: preset.systemImage,
                    currentPick: displayOtherPick,
                    backupPick: $preset.backup,
                    canClearOther: canClearOther,
                    onClearOther: {
                        model.settings.setChimeraRoleOtherPick(nil, for: preset.id)
                        if isOtherSlotActive {
                            model.settings.setChimeraRoleUsesOtherSlot(false, for: preset.id)
                            withAnimation(routingAnimation) {
                                preset.pick = nil
                            }
                        }
                    }
                ) { chosen in
                    if let chosen {
                        let newPick = ChimeraPick(
                            provider: chosen.provider,
                            model: chosen.modelID.trimmed.nilIfEmpty,
                            effort: chosen.effort?.trimmed.nilIfEmpty
                        )
                        model.settings.setChimeraRoleOtherPick(newPick, for: preset.id)
                        model.settings.setChimeraRoleUsesOtherSlot(true, for: preset.id)
                        withAnimation(routingAnimation) {
                            preset.pick = newPick
                        }
                    } else {
                        model.settings.setChimeraRoleOtherPick(nil, for: preset.id)
                        model.settings.setChimeraRoleUsesOtherSlot(false, for: preset.id)
                        withAnimation(routingAnimation) {
                            preset.pick = nil
                        }
                    }
                }
            }
        }
    }
}

private struct ChimeraRoutingDotButton: View {
    let columnIndex: Int
    let columnHover: ChimeraColumnHover
    let accessibilityLabel: String
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isCellHovering = false

    var body: some View {
        let isCellHot = isCellHovering

        Button(action: onSelect) {
            ZStack {
                Circle()
                    .fill(isCellHot ? Chrome.accent.opacity(0.55) : Chrome.overlay(0.18))
                    .frame(width: isCellHot ? 7 : 4, height: isCellHot ? 7 : 4)
                    .animation(Chrome.hover, value: isCellHot)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .onHover { hovering in
            if isCellHovering != hovering {
                isCellHovering = hovering
            }
            columnHover.setHovered(hovering, column: columnIndex)
        }
    }
}

// MARK: - Popover: New Custom Role (fixes silent empty creation bug)

private struct NewCustomRolePopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss

    let onCreated: (ChimeraPreset.ID) -> Void

    @State private var name = ""
    @State private var prompt = ""
    @State private var pick: ChimeraPick?
    @State private var backup: ChimeraPick?
    @FocusState private var isNameFocused: Bool

    private var canCreate: Bool {
        !name.trimmed.isEmpty && !prompt.trimmed.isEmpty
    }

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    private func submit() {
        guard let created = model.settings.createCustomChimeraRole(name: name, specialty: prompt, pick: pick) else {
            return
        }
        if let backup,
           let index = model.settings.chimeraPresets.firstIndex(where: { $0.id == created.id }) {
            model.settings.chimeraPresets[index].backup = backup
        }
        onCreated(created.id)
        closePopover()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: Chrome.localized("New custom role"))
                .font(.ui(.title3, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: Chrome.localized("Name"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                TextField("", text: $name, prompt: Text(verbatim: Chrome.localized("Custom role")))
                    .textFieldStyle(.plain)
                    .focused($isNameFocused)
                    .focusEffectDisabled()
                    .font(.ui(.body))
                    .foregroundStyle(Chrome.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityLabel(Text("Name"))
            }

            HStack(alignment: .center, spacing: 12) {
                Text(verbatim: Chrome.localized("Model"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                Spacer(minLength: 8)
                ChimeraPickPicker(pick: $pick, maxWidth: 220)
                    // Prevent inner PopoverItem("Follow the lead") from dismissing this popover.
                    .environment(\.closePopoverBox, nil)
            }

            ChimeraBackupModelRow(pick: $backup, maxWidth: 220)

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: Chrome.localized("Prompt"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $prompt)
                        .font(.ui(.body))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .accessibilityLabel(Text("Prompt"))
                    if prompt.isEmpty {
                        Text(verbatim: Chrome.localized("You are … Good at … Focus on …"))
                            .font(.ui(.body))
                            .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 92)
                .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            Text(verbatim: Chrome.localized("Enter both a role name and a prompt to create the role."))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Spacer()
                Button {
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Cancel"))
                }
                .chromePillButton()

                Button {
                    submit()
                } label: {
                    Text(verbatim: Chrome.localized("Create role"))
                }
                .chromePillButton(prominent: true)
                .disabled(!canCreate)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            DispatchQueue.main.async {
                isNameFocused = true
            }
        }
    }
}

// MARK: - Popover: Edit Role (enable switch, name, prompt, restore/remove)

private struct ChimeraRoleEditPopover: View {
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss

    @Binding var preset: ChimeraPreset
    let onRemove: () -> Void

    private var displayTitle: String {
        if let custom = preset.name.trimmed.nilIfEmpty {
            return custom
        }
        if let builtin = preset.builtin {
            return Chrome.localized(builtin.title)
        }
        return Chrome.localized("Custom role")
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

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: preset.systemImage)
                    .font(.ui(size: 13, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(verbatim: displayTitle)
                    .font(.ui(.title3, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: Chrome.localized("Enable role"))
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                    Text(verbatim: Chrome.localized("Disabled roles stay in the role library with their prompt and model preserved."))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SettingsSwitch(isOn: $preset.enabled)
                    .accessibilityLabel(Text("Enable role"))
            }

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
                    .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityLabel(Text("Name"))
            }

            ChimeraBackupModelRow(pick: $preset.backup, maxWidth: 220)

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
                            .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 92)
                .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
                    Button(role: .destructive) {
                        closePopover()
                        onRemove()
                    } label: {
                        Text(verbatim: Chrome.localized(preset.isLibraryRole ? "Return to library" : "Delete role"))
                    }
                    .chromePillButton()
                }
                Spacer(minLength: 4)
                Button {
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Done"))
                }
                .chromePillButton(prominent: true)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}

// MARK: - Popover: Column Header Model Replacement

private struct ChimeraColumnModelPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss

    let currentPick: ChimeraPick?
    let roleCount: Int
    let onClear: (() -> Void)?
    let onApply: (ChimeraPick, Bool) -> Void

    @State private var stagedPick: ChimeraPick?
    @State private var moveExistingRoles = true

    init(
        currentPick: ChimeraPick?,
        roleCount: Int,
        onClear: (() -> Void)? = nil,
        onApply: @escaping (ChimeraPick, Bool) -> Void
    ) {
        self.currentPick = currentPick
        self.roleCount = roleCount
        self.onClear = onClear
        self.onApply = onApply
        _stagedPick = State(initialValue: currentPick)
    }

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    var body: some View {
        let registry = model.providers
        let providers = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = stagedPick.flatMap { current in
            current.model.flatMap { registry.model($0, for: current.provider) }
                ?? registry.defaultModel(for: current.provider)
        }
        let selection = stagedPick.map {
            NewThreadModelSelection(
                provider: $0.provider,
                modelID: $0.model ?? option?.id ?? "",
                effort: $0.effort
            )
        }
        let canApply = stagedPick.map { model.chimeraCanRun($0) } ?? false

        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: Chrome.localized("Column model"))
                .font(.ui(.title3, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 4)

            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: stagedPick?.provider ?? providers.first,
                automaticTitle: "Follow the lead",
                showsAutomaticChoice: false,
                allowedProviders: providers
            ) { chosen in
                if let chosen {
                    stagedPick = ChimeraPick(provider: chosen.provider, model: chosen.modelID, effort: chosen.effort)
                }
            }

            if roleCount > 0, currentPick != nil {
                Divider().opacity(0.5)
                    .padding(.horizontal, 14)

                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: String(format: Chrome.localized("Move %lld roles in this column too"), Int64(roleCount)))
                            .font(.ui(.body, weight: .medium))
                            .foregroundStyle(Chrome.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: Chrome.localized("When off, only the column header changes and existing roles keep their current model."))
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    SettingsSwitch(isOn: $moveExistingRoles)
                        .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Move %lld roles in this column too"), Int64(roleCount))))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            Divider().opacity(0.5)

            HStack(spacing: 8) {
                if currentPick != nil, let onClear {
                    Button {
                        onClear()
                        closePopover()
                    } label: {
                        Text(verbatim: Chrome.localized("Clear slot"))
                    }
                    .chromePillButton()
                }
                Spacer()
                Button {
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Cancel"))
                }
                .chromePillButton()

                Button {
                    if let stagedPick {
                        onApply(stagedPick, moveExistingRoles)
                    }
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Done"))
                }
                .chromePillButton(prominent: true)
                .disabled(!canApply)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 360)
    }
}

// MARK: - Popover: Row Overflow / All-Models Picker

private struct ChimeraRowOtherModelPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(\.closePopoverBox) private var closePopoverBox
    @Environment(\.dismiss) private var dismiss

    let roleName: String
    let systemImage: String
    let currentPick: ChimeraPick?
    @Binding var backupPick: ChimeraPick?
    let canClearOther: Bool
    let onClearOther: () -> Void
    let onSelect: (NewThreadModelSelection?) -> Void

    private func closePopover() {
        if let close = closePopoverBox?.close {
            close()
        } else {
            dismiss()
        }
    }

    var body: some View {
        let registry = model.providers
        let providers = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = currentPick.flatMap { current in
            let known = current.model.flatMap { registry.model($0, for: current.provider) }
            return current.model == nil ? registry.defaultModel(for: current.provider) : known
        }
        let selection = currentPick.map {
            NewThreadModelSelection(provider: $0.provider, modelID: $0.model ?? option?.id ?? "", effort: $0.effort)
        }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.ui(size: 12.5, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 22, height: 22)
                    .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text(verbatim: roleName)
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 4)

            if let currentPick, !model.chimeraCanRun(currentPick) {
                let unavailableSummary = String(
                    format: Chrome.localized("%@ (unavailable)"),
                    ChimeraRoutingFormat.fullModelSummary(for: currentPick, registry: registry)
                )
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.ui(size: 11))
                        .foregroundStyle(.orange)
                    Text(verbatim: unavailableSummary)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }

            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: currentPick?.provider ?? providers.first,
                automaticTitle: "Follow the lead",
                showsAutomaticChoice: true,
                allowedProviders: providers
            ) { chosen in
                onSelect(chosen)
            }

            if model.workspaces.isEnabled {
                Divider().opacity(0.5)
                    .padding(.horizontal, 14)

                ChimeraBackupModelRow(pick: $backupPick, maxWidth: 210)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }

            Divider().opacity(0.5)

            HStack(spacing: 8) {
                if canClearOther {
                    Button {
                        onClearOther()
                        closePopover()
                    } label: {
                        Text(verbatim: Chrome.localized("Clear slot"))
                    }
                    .chromePillButton()
                }
                Spacer()
                Button {
                    closePopover()
                } label: {
                    Text(verbatim: Chrome.localized("Done"))
                }
                .chromePillButton(prominent: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 360)
    }
}

// MARK: - Backup Model Row & Picker

struct ChimeraBackupModelRow: View {
    @Environment(AppModel.self) private var model
    @Binding var pick: ChimeraPick?
    var maxWidth: CGFloat = 220

    var body: some View {
        if model.workspaces.isEnabled {
            HStack(alignment: .center, spacing: 12) {
                Text(verbatim: Chrome.localized("Backup model"))
                    .font(.ui(.subheadline, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                Spacer(minLength: 8)
                ChimeraBackupPickPicker(pick: $pick, maxWidth: maxWidth)
            }
            .help(Text(verbatim: Chrome.localized(ChimeraBackupPickPicker.helpKey)))
        }
    }
}

struct ChimeraBackupPickPicker: View {
    static let helpKey = "Used in workspaces when the role’s model cannot run or has used up its limit."

    @Environment(AppModel.self) private var model
    @Binding var pick: ChimeraPick?
    var maxWidth: CGFloat = 220
    @State private var isPresented = false

    var body: some View {
        let registry = model.providers
        let providers = ProviderKind.alphabetical.filter {
            model.settings.isEnabled($0) && registry.status($0).isInstalled
        }
        let option = pick.flatMap { pick in
            let known = pick.model.flatMap { registry.model($0, for: pick.provider) }
            return pick.model == nil ? registry.defaultModel(for: pick.provider) : known
        }
        let options: [ModelOption] = pick.map { pick in
            let kept = Set([pick.model, option?.id].compactMap { $0 })
            return model.pickerModels(for: pick.provider, keeping: kept)
        } ?? []
        let selection = pick.map {
            NewThreadModelSelection(provider: $0.provider, modelID: $0.model ?? option?.id ?? "", effort: $0.effort)
        }
        let effortTitle = option.flatMap { option in
            option.efforts.isEmpty ? nil : Chrome.localized(ModelOption.effortTitle(
                pick?.effort.flatMap { option.efforts.contains($0) ? $0 : nil } ?? option.defaultEffort ?? ""
            ))
        }
        let title = pick.map {
            [
                option?.label(among: options) ?? $0.model ?? Chrome.localized("Default model"),
                effortTitle,
            ]
            .compactMap { $0 }.joined(separator: " · ")
        } ?? Chrome.localized("None")
        let available = pick.map { model.chimeraCanRun($0) } ?? true
        let displayedTitle = available ? title : String(format: Chrome.localized("%@ (unavailable)"), title)
        let helpText = Chrome.localized(Self.helpKey)

        ModelChoiceButton(
            title: displayedTitle,
            help: helpText,
            iconName: pick?.provider.iconName,
            accessibilityLabel: "Backup model",
            maxWidth: maxWidth,
            isPresented: $isPresented
        ) {
            NewThreadModelPicker(
                selection: selection,
                selectedModelID: selection?.modelID,
                initialProvider: pick?.provider ?? providers.first,
                automaticTitle: "None",
                showsAutomaticChoice: true,
                allowedProviders: providers
            ) { selection in
                if let selection {
                    pick = ChimeraPick(
                        provider: selection.provider,
                        model: selection.modelID.trimmed.nilIfEmpty,
                        effort: selection.effort?.trimmed.nilIfEmpty
                    )
                } else {
                    pick = nil
                    isPresented = false
                }
            }
            .environment(\.closePopoverBox, nil)
        }
        .task(id: pick?.provider) {
            if let provider = pick?.provider {
                await registry.loadCatalog(provider)
            }
        }
    }
}
