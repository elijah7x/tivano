import SwiftUI

struct ChimeraRoleProposalCard: View {
    let json: String
    var isStreaming = false

    @Environment(AppModel.self) private var model
    @Environment(\.solidSurfaces) private var solid
    @State private var items: [ChimeraRoleProposalItem] = []
    @State private var syncedJSON = ""
    @State private var hasApplied = false

    private var parsedProposal: ChimeraRoleProposal? {
        ChimeraRoleProposal.parse(json: json)
    }

    private var displayItems: [ChimeraRoleProposalItem] {
        items.isEmpty ? (parsedProposal?.items ?? []) : items
    }

    private var enabledCount: Int {
        displayItems.filter { $0.enabled && $0.isApplicable }.count
    }

    private var rejectedCount: Int {
        parsedProposal?.rejectedCount ?? 0
    }

    var body: some View {
        Group {
            if isStreaming && items.isEmpty {
                streamingPlaceholder
            } else if !isStreaming && items.isEmpty && parsedProposal == nil {
                rawFallback
            } else if !displayItems.isEmpty {
                proposalCard
            } else {
                rawFallback
            }
        }
        .onAppear { syncIfNeeded() }
        .onChange(of: json) { _, _ in syncIfNeeded() }
        .onChange(of: items) { _, _ in
            if hasApplied { hasApplied = false }
        }
    }

    private var streamingPlaceholder: some View {
        HStack(alignment: .center, spacing: TimelineMetrics.iconSpacing) {
            ChimeraMarkImage()
                .foregroundStyle(Chrome.secondaryText)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            Text(verbatim: Chrome.localized("Preparing role recommendations…"))
                .font(.chat(.callout, weight: .medium))
                .foregroundStyle(Chrome.primaryText)
        }
        .padding(.leading, TimelineMetrics.pillLeading)
        .padding(.trailing, TimelineMetrics.pillTrailing)
        .padding(.vertical, TimelineMetrics.pillVertical)
        .background(
            solid?.elevated ?? Chrome.overlay(0.04),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(solid?.hairline ?? Chrome.overlay(0.09), lineWidth: 0.5)
        }
    }

    private var rawFallback: some View {
        Text(verbatim: json)
            .font(.system(size: TypeScale.shared.code(12), design: .monospaced))
            .foregroundStyle(Chrome.primaryText)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Chrome.overlay(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var proposalCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ChimeraMarkImage()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(Chrome.secondaryText)
                    .accessibilityHidden(true)
                Text(verbatim: Chrome.localized("Recommended role setup"))
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                Spacer()
                Text(verbatim: String(format: Chrome.localized("Selected %lld"), Int64(enabledCount)))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            }

            VStack(spacing: 6) {
                ForEach(displayItems) { item in
                    roleRow(item)
                }
            }

            Divider()
                .opacity(0.6)

            HStack(spacing: 10) {
                Text(verbatim: {
                    var base = hasApplied
                        ? Chrome.localized("Updated your adaptive roles")
                        : Chrome.localized("Adjust models or switches before applying")
                    if rejectedCount > 0 {
                        base += " · " + String(format: Chrome.localized("%lld invalid role entry skipped"), Int64(rejectedCount))
                    }
                    return base
                }())
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if hasApplied {
                    Button {
                        WindowManager.shared.showSettings(page: .hydra)
                    } label: {
                        Text(verbatim: Chrome.localized("Open Settings"))
                    }
                    .chromePillButton()

                    Button {
                        if model.applyChimeraRoleProposal(displayItems) > 0 {
                            hasApplied = true
                        }
                    } label: {
                        Label {
                            Text(verbatim: Chrome.localized("Applied"))
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    }
                    .chromePillButton(prominent: true)
                    .disabled(enabledCount == 0)
                } else {
                    Button {
                        if model.applyChimeraRoleProposal(displayItems) > 0 {
                            hasApplied = true
                        }
                    } label: {
                        Text(verbatim: String(format: Chrome.localized("Apply role setup (%lld)"), Int64(enabledCount)))
                    }
                    .chromePillButton(prominent: true)
                    .disabled(enabledCount == 0)
                }
            }
        }
        .padding(14)
        .background(
            solid?.elevated ?? Chrome.overlay(0.04),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(solid?.hairline ?? Chrome.overlay(0.09), lineWidth: 0.5)
        }
        .pointerStyle(.default)
    }

    private func roleRow(_ item: ChimeraRoleProposalItem) -> some View {
        let title = item.builtin.map { Chrome.localized($0.title) } ?? item.name
        let originKey: String = {
            if let builtin = item.builtin {
                return builtin.isDefaultCore ? "Core" : "Role library"
            }
            return "Custom role"
        }()
        let trimmedReason = item.reason.trimmed
        let customPromptPreview = item.builtin == nil
            ? item.prompt.replacingOccurrences(of: "\n", with: " ").trimmed
            : ""

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: title)
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: Chrome.localized(originKey))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }
                if !trimmedReason.isEmpty {
                    Text(verbatim: trimmedReason)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !customPromptPreview.isEmpty {
                    Text(verbatim: customPromptPreview)
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                ChimeraPickPicker(pick: pickBinding(for: item.id), maxWidth: 200)
                SettingsSwitch(isOn: enabledBinding(for: item.id))
                    .accessibilityLabel(Text(verbatim: title))
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Chrome.overlay(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .opacity(item.enabled ? 1 : 0.5)
    }

    private func syncIfNeeded() {
        guard json != syncedJSON, let parsed = ChimeraRoleProposal.parse(json: json) else { return }
        items = parsed.items
        syncedJSON = json
    }

    private func ensureSyncedForEdit() {
        guard items.isEmpty, let parsed = ChimeraRoleProposal.parse(json: json) else { return }
        items = parsed.items
        syncedJSON = json
    }

    private func pickBinding(for id: ChimeraRoleProposalItem.ID) -> Binding<ChimeraPick?> {
        Binding(
            get: {
                items.first(where: { $0.id == id })?.pick
                    ?? displayItems.first(where: { $0.id == id })?.pick
            },
            set: { newValue in
                ensureSyncedForEdit()
                guard let index = items.firstIndex(where: { $0.id == id }) else { return }
                items[index].pick = newValue
            }
        )
    }

    private func enabledBinding(for id: ChimeraRoleProposalItem.ID) -> Binding<Bool> {
        Binding(
            get: {
                items.first(where: { $0.id == id })?.enabled
                    ?? displayItems.first(where: { $0.id == id })?.enabled
                    ?? true
            },
            set: { newValue in
                ensureSyncedForEdit()
                guard let index = items.firstIndex(where: { $0.id == id }) else { return }
                items[index].enabled = newValue
            }
        )
    }
}
