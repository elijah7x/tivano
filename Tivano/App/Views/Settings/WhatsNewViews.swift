import SwiftUI

enum WhatsNewSummary {
    @MainActor
    static func line(for whatsNew: WhatsNew) -> String {
        var parts: [String] = []
        if whatsNew.versionCount > 1 {
            parts.append(String(localized: "\(whatsNew.versionCount) versions"))
        }
        for category in ReleaseNoteCategory.allCases {
            let count = whatsNew.count(for: category)
            guard count > 0 else { continue }
            parts.append(countFragment(for: category, count: count))
        }
        return parts.joined(separator: " · ")
    }

    @MainActor
    static func line(for digest: UpdateReleaseNotesDigest) -> String {
        var parts: [String] = []
        for section in digest.sections {
            let count = section.changeCount
            guard count > 0 else { continue }
            parts.append(countFragment(for: section.category, count: count))
        }
        return parts.joined(separator: " · ")
    }

    private static func countFragment(for category: ReleaseNoteCategory, count: Int) -> String {
        switch category {
        case .newFeatures:
            String(localized: "\(count) new features")
        case .bugFixes:
            String(localized: "\(count) fixes")
        case .refinements:
            String(localized: "\(count) refinements")
        }
    }
}

struct ReleaseNotesSectionItem: Equatable, Identifiable {
    let category: ReleaseNoteCategory
    let bullets: [String]
    let rollup: String?
    let changeCount: Int

    var id: ReleaseNoteCategory { category }

    static func from(digest: UpdateReleaseNotesDigest) -> [ReleaseNotesSectionItem] {
        digest.sections.map { section in
            ReleaseNotesSectionItem(
                category: section.category,
                bullets: section.bullets,
                rollup: section.rollup,
                changeCount: section.changeCount
            )
        }
    }

    @MainActor
    static func from(whatsNew: WhatsNew) -> [ReleaseNotesSectionItem] {
        ReleaseNoteCategory.allCases.compactMap { category in
            let bullets = whatsNew.bullets(for: category)
            guard !bullets.isEmpty else { return nil }
            return ReleaseNotesSectionItem(
                category: category,
                bullets: bullets,
                rollup: nil,
                changeCount: bullets.count
            )
        }
    }
}

/// Full-width, cardless release notes reading stream shared by incoming updates and
/// installed version notes. Shows a minimalist text-only underline filter bar whenever
/// two or more categories are present.
struct ReleaseNotesStreamView: View {
    let sections: [ReleaseNotesSectionItem]
    var fallbackMarkdown: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedCategory: ReleaseNoteCategory?
    @Namespace private var filterUnderlineNamespace

    private var visibleSections: [ReleaseNotesSectionItem] {
        guard let selectedCategory else { return sections }
        return sections.filter { $0.category == selectedCategory }
    }

    private var showsFilterBar: Bool {
        sections.count >= 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !sections.isEmpty {
                if showsFilterBar {
                    filterBar
                }
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(visibleSections) { section in
                        categoryBlock(section, showsHeading: selectedCategory == nil)
                    }
                }
            } else if let fallbackMarkdown, !fallbackMarkdown.isEmpty {
                MarkdownView(text: fallbackMarkdown).equatable()
                    .environment(\.markdownPointSize, TypeScale.shared.content(12.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: sections) { _, newSections in
            if let selectedCategory, !newSections.contains(where: { $0.category == selectedCategory }) {
                self.selectedCategory = nil
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 18) {
            filterTab(
                title: Chrome.localized("All"),
                count: nil,
                isSelected: selectedCategory == nil
            ) {
                selectCategory(nil)
            }
            ForEach(sections) { section in
                filterTab(
                    title: Chrome.localized(section.category.sectionTitle),
                    count: section.changeCount,
                    isSelected: selectedCategory == section.category
                ) {
                    selectCategory(section.category)
                }
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Chrome.overlay(0.065))
                .frame(height: 1)
        }
    }

    private func selectCategory(_ category: ReleaseNoteCategory?) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            selectedCategory = category
        }
    }

    private func filterTab(
        title: String,
        count: Int?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        ReleaseNotesFilterTab(
            title: title,
            count: count,
            isSelected: isSelected,
            underlineNamespace: filterUnderlineNamespace,
            action: action
        )
    }

    private func categoryBlock(_ section: ReleaseNotesSectionItem, showsHeading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeading {
                HStack(spacing: 7) {
                    Circle()
                        .fill(section.category.cardTint.opacity(0.85))
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                    Text(verbatim: Chrome.localized(section.category.sectionTitle))
                        .font(.ui(.subheadline, weight: .semibold))
                        .foregroundStyle(Chrome.primaryText.opacity(0.9))
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(section.bullets.enumerated()), id: \.offset) { _, bullet in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle()
                            .fill(showsHeading ? Chrome.overlay(0.28) : section.category.cardTint.opacity(0.75))
                            .frame(width: showsHeading ? 4 : 5.5, height: showsHeading ? 4 : 5.5)
                            .offset(y: -2.5)
                            .accessibilityHidden(true)
                        Text(verbatim: bullet)
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineSpacing(3.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, showsHeading ? 12.5 : 0)
                }

                if let rollup = section.rollup, !rollup.isEmpty {
                    Text(verbatim: rollup)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText.opacity(0.78))
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, showsHeading ? 12.5 : 0)
                        .padding(.top, 2)
                }
            }
        }
    }
}

private struct ReleaseNotesFilterTab: View {
    let title: String
    let count: Int?
    let isSelected: Bool
    let underlineNamespace: Namespace.ID
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: title)
                    .font(.ui(.subheadline, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(
                        isSelected
                            ? Chrome.primaryText
                            : (isHovering ? Chrome.primaryText.opacity(0.84) : Chrome.secondaryText)
                    )
                if let count {
                    Text(verbatim: "\(count)")
                        .font(.ui(.caption).monospacedDigit())
                        .foregroundStyle(Chrome.secondaryText.opacity(isSelected ? 0.78 : 0.52))
                }
            }
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Chrome.primaryText.opacity(0.86))
                        .frame(height: 1.5)
                        .matchedGeometryEffect(id: "releaseNotesFilterUnderline", in: underlineNamespace)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}
