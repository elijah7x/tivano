import SwiftUI

/// Compact conversation summary displayed in the orb hover peek card and pod quick-switch list.
struct FloatingOrbPeekItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let status: FloatingOrbVisualState
    let isCurrent: Bool

    var statusLabel: String {
        switch status {
        case .approval:
            Chrome.localized("Waiting for approval")
        case .unread:
            Chrome.localized("New reply")
        case .working:
            Chrome.localized("Working…")
        case .idle:
            Chrome.localized("Ready")
        }
    }
}

/// Restrained hover peek card anchored beside the floating orb.
/// Shows up to two eligible threads (bound + status-driving or next most recent) or a
/// single "Start a new chat" action when no eligible conversations exist.
struct FloatingOrbPeekView: View {
    let items: [FloatingOrbPeekItem]
    let onSelectThread: (UUID) -> Void
    let onStartNewChat: () -> Void
    let onHoverChanged: (Bool) -> Void

    static let cardWidth: CGFloat = 244
    static let outerPadding: CGFloat = 10

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.solidSurfaces) private var solidSurfaces

    var body: some View {
        let visibleItems = Array(items.prefix(2))
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        VStack(alignment: .leading, spacing: 2) {
            if visibleItems.isEmpty {
                FloatingOrbPeekEmptyRow(action: onStartNewChat)
            } else {
                ForEach(visibleItems) { item in
                    FloatingOrbPeekThreadRow(
                        item: item,
                        isDark: solidSurfaces == nil && colorScheme == .dark,
                        isCreation: solidSurfaces != nil
                    ) {
                        onSelectThread(item.id)
                    }
                }
            }
        }
        .padding(6)
        .frame(width: Self.cardWidth, alignment: .leading)
        .environment(\.isOnGlassPanel, true)
        .floatingGlass(shape)
        .padding(Self.outerPadding)
        .fixedSize(horizontal: true, vertical: true)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }
}

private struct FloatingOrbPeekThreadRow: View {
    let item: FloatingOrbPeekItem
    let isDark: Bool
    let isCreation: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.title)
                        .font(.ui(.callout, weight: item.isCurrent ? .medium : .regular))
                        .foregroundStyle(Chrome.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if item.status.showsBadge {
                        Circle()
                            .fill(indicatorColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                }

                Text(verbatim: item.statusLabel)
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }

    private var indicatorColor: Color {
        switch item.status {
        case .approval:
            FloatingOrbBrandPalette.approvalTint(isDark: isDark)
        case .unread, .working, .idle:
            FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation)
        }
    }
}

private struct FloatingOrbPeekEmptyRow: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image.themed("plus.bubble")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                Text(verbatim: Chrome.localized("Start a new chat"))
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovering ? Chrome.overlay(0.08) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
    }
}
