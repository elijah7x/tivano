import AppKit
import SwiftUI

// MARK: - Release notes

/// The three sections a release's notes are written in.
enum ReleaseNoteCategory: CaseIterable, Identifiable {
    case newFeatures
    case bugFixes
    case refinements

    var id: Self { self }

    var assetName: String {
        switch self {
        case .newFeatures: "UpdateNewFeaturesIcon"
        case .bugFixes: "UpdateBugFixesIcon"
        case .refinements: "UpdateRefinementsIcon"
        }
    }

    /// Short title for compact labels.
    var cardTitle: String {
        switch self {
        case .newFeatures: "New"
        case .bugFixes: "Bugs"
        case .refinements: "Refinements"
        }
    }

    var sectionTitle: String {
        switch self {
        case .newFeatures: "New features"
        case .bugFixes: "Bug fixes"
        case .refinements: "Refinements"
        }
    }

    func countSummary(_ count: Int) -> String {
        switch self {
        case .newFeatures: count == 1 ? Chrome.localized("1 addition") : String(format: Chrome.localized("%lld additions"), count)
        case .bugFixes: String(format: Chrome.localized("%lld fixed"), count)
        case .refinements: String(format: Chrome.localized("%lld improved"), count)
        }
    }

    /// Accent dot tint per release note category.
    var cardTint: Color {
        switch self {
        case .newFeatures: Color(red: 0.09, green: 0.44, blue: 0.85)
        case .bugFixes: Color(red: 0.90, green: 0.30, blue: 0.24)
        case .refinements: Color(red: 0.43, green: 0.23, blue: 0.72)
        }
    }
}

/// A release's notes read into the three sections. The notes are the release description on
/// GitHub: a `## New features`, `## Bug fixes`, `## Refinements` heading each, bullets under
/// them. A section that is missing or empty is simply absent; bullets under any other heading,
/// such as the release's Thanks to contributors, are left out of the digest; notes in any other
/// shape read as nothing, and the page shows them as they are instead.
struct UpdateReleaseNotesDigest: Equatable {
    struct Section: Equatable, Identifiable {
        let category: ReleaseNoteCategory
        let bullets: [String]
        /// A closing "… 12 extra …" line, kept apart because it is a count, not a change.
        let rollup: String?
        let rollupCount: Int

        var id: ReleaseNoteCategory { category }
        var changeCount: Int { bullets.count + rollupCount }
    }

    let sections: [Section]
    var isEmpty: Bool { sections.isEmpty }

    func section(for category: ReleaseNoteCategory) -> Section? {
        sections.first { $0.category == category }
    }

    /// Language headings may be promoted from ### to ## when publishing. Category
    /// headings stay inside their language section; Thanks is shared by both.
    @MainActor private static var lastSelection: (raw: String, language: String, notes: String)?

    @MainActor
    static func selectedNotes(_ raw: String?, language: String) -> String? {
        guard let raw else { return nil }
        if let lastSelection, lastSelection.raw == raw, lastSelection.language == language {
            return lastSelection.notes
        }
        let notes = selectNotes(raw, language: language)
        lastSelection = (raw, language, notes)
        return notes
    }

    private static func selectNotes(_ raw: String, language: String) -> String {
        var english: [String] = []
        var chinese: [String] = []
        var thanks: [String] = []
        var current: String?
        var hasLanguageSections = false
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let header: String?
            if trimmed.hasPrefix("### ") {
                header = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("## ") {
                header = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else {
                header = nil
            }
            switch header {
            case "English", "简体中文":
                hasLanguageSections = true
                current = header
                continue
            case "Thanks" where hasLanguageSections:
                current = "Thanks"
            default:
                break
            }
            switch current {
            case "English": english.append(String(line))
            case "简体中文": chinese.append(String(line))
            case "Thanks": thanks.append(String(line))
            default: break
            }
        }
        guard hasLanguageSections else { return raw }
        let hasChineseContent = chinese.contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && category(forHeader: trimmed) == nil
        }
        let selected = language.lowercased().hasPrefix("zh") && hasChineseContent ? chinese : english
        let body = selected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let sharedThanks = thanks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return [body, sharedThanks].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private static let bulletMarkers: Set<Character> = ["-", "\u{2010}", "\u{2013}", "\u{2014}", "\u{2212}", "*", "•"]
    /// The last notes parsed: the Version page asks on every evaluation for the one release
    /// it shows, and the parse runs three regular expressions per bullet.
    @MainActor private static var last: (raw: String, digest: UpdateReleaseNotesDigest)?

    @MainActor
    static func parse(_ raw: String?) -> UpdateReleaseNotesDigest {
        guard let raw, !raw.isEmpty else { return UpdateReleaseNotesDigest(sections: []) }
        if let last, last.raw == raw { return last.digest }
        let digest = parseNotes(raw)
        last = (raw, digest)
        return digest
    }

    private static func parseNotes(_ raw: String) -> UpdateReleaseNotesDigest {
        var collected: [ReleaseNoteCategory: [String]] = [:]
        var current: ReleaseNoteCategory?
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed.hasPrefix("<") { continue }
            if let bullet = bulletBody(of: trimmed) {
                guard let current else { continue }
                let clean = strippedInlineMarkdown(bullet)
                if !clean.isEmpty { collected[current, default: []].append(clean) }
                continue
            }
            if let category = category(forHeader: trimmed) {
                current = category
            } else if isHeader(trimmed) {
                // Any other heading, such as the release's Thanks to contributors, closes
                // the section before it so its bullets are left out rather than appended.
                current = nil
            }
        }
        let sections = ReleaseNoteCategory.allCases.compactMap { category -> Section? in
            guard var items = collected[category], !items.isEmpty else { return nil }
            var seen = Set<String>()
            items = items.filter { seen.insert($0.lowercased()).inserted }
            if let last = items.last, let count = rollupCount(in: last) {
                return Section(category: category, bullets: Array(items.dropLast()), rollup: last, rollupCount: count)
            }
            return Section(category: category, bullets: items, rollup: nil, rollupCount: 0)
        }
        return UpdateReleaseNotesDigest(sections: sections)
    }

    private static func bulletBody(of line: String) -> String? {
        guard let marker = line.first, bulletMarkers.contains(marker) else { return nil }
        let rest = line.dropFirst()
        guard let next = rest.first, next == " " || next == "\t" else { return nil }
        let body = rest.trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : body
    }

    /// True for any line shaped like a heading: one or more `#` followed by a space, or a
    /// bold-only line. Plain text lines are not headings, even with a trailing colon.
    private static func isHeader(_ line: String) -> Bool {
        if line.hasPrefix("#") {
            var rest = line
            while rest.hasPrefix("#") { rest.removeFirst() }
            return rest.isEmpty || rest.first == " " || rest.first == "\t"
        }
        if line.hasPrefix("**") && line.hasSuffix("**") && line.count > 4 { return true }
        return false
    }

    /// The three section names, bare or in Markdown heading or bold chrome.
    private static func category(forHeader line: String) -> ReleaseNoteCategory? {
        var text = line
        while text.hasPrefix("#") { text.removeFirst() }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("**") { text.removeFirst(2) }
        if text.hasSuffix("**") { text.removeLast(2) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t:"))
        switch text.lowercased() {
        case "new features", "new", "新功能": return .newFeatures
        case "bug fixes", "fixes", "bugs", "问题修复": return .bugFixes
        case "refinements", "improvements", "优化改进": return .refinements
        default: return nil
        }
    }

    /// "Fixed 12 extra issues…" counts as 12.
    private static func rollupCount(in bullet: String) -> Int? {
        let words = bullet.split(separator: " ")
        guard let extraIndex = words.firstIndex(where: { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) == "extra" }),
              extraIndex > words.startIndex else { return nil }
        let digits = words[words.index(before: extraIndex)].filter(\.isNumber)
        guard let value = Int(digits), (1...100_000).contains(value) else { return nil }
        return value
    }

    /// The three inline markdown shapes the release notes use, stripped to their text.
    /// Runs per bullet, cheap because `parse` memoizes on the raw notes string.
    private static func strippedInlineMarkdown(_ text: String) -> String {
        var output = text.replacing(#/\[([^\]]+)\]\([^)]*\)/#) { $0.output.1 }
        output = output.replacing(#/\*\*([^*]+)\*\*/#) { $0.output.1 }
        output = output.replacing(#/`([^`]+)`/#) { $0.output.1 }
        return output.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Inline progress

/// Per-frame exponential chase of a target that only moves forward, so a download's uneven
/// reports become one continuous glide.
@MainActor
private final class FractionChase {
    private var displayed: Double
    private var lastTime: TimeInterval?

    init(initial: Double) {
        displayed = initial
    }

    func advance(to time: TimeInterval, target: Double, response: Double, minimumSpeed: Double) -> Double {
        defer { lastTime = time }
        guard let lastTime else {
            displayed = target
            return displayed
        }
        guard target >= displayed else {
            displayed = target
            return displayed
        }
        let dt = max(0, min(time - lastTime, 0.25))
        let remaining = target - displayed
        guard remaining > 0, dt > 0 else { return displayed }
        var step = remaining * (1 - exp(-dt / max(response, 0.01)))
        step = max(step, minimumSpeed * dt)
        displayed = min(displayed + step, target)
        if target - displayed < 0.0001 { displayed = target }
        return displayed
    }
}

/// Slim 3pt inline progress bar driven by `UpdateInstallProgress.FractionTarget`.
/// Pauses its frame clock once settled, while scrolling, or when the window is hidden.
struct SlimUpdateProgressBar: View {
    let target: UpdateInstallProgress.FractionTarget
    var response = 0.3
    var minimumSpeed = 0.0
    var trackHeight: CGFloat = 3

    @State private var chase: FractionChase
    @State private var settled = false

    init(
        target: UpdateInstallProgress.FractionTarget,
        response: Double = 0.3,
        minimumSpeed: Double = 0,
        trackHeight: CGFloat = 3
    ) {
        self.target = target
        self.response = response
        self.minimumSpeed = minimumSpeed
        self.trackHeight = trackHeight
        _chase = State(initialValue: FractionChase(initial: target.value))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: settled || ScrollActivity.shared.isScrolling || !FrontMonitor.shared.isVisible)) { timeline in
            let fraction = chase.advance(
                to: timeline.date.timeIntervalSinceReferenceDate,
                target: target.value,
                response: response,
                minimumSpeed: minimumSpeed
            )
            bar(fraction: fraction)
                .onChange(of: fraction == target.value, initial: true) { _, reached in
                    if reached != settled { settled = reached }
                }
        }
        .onChange(of: target.value) { _, _ in
            if settled { settled = false }
        }
    }

    private func bar(fraction: Double) -> some View {
        let clamped = min(max(fraction, 0), 1)
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Chrome.overlay(0.10))
                if clamped > 0 {
                    Capsule(style: .continuous)
                        .fill(Chrome.accent)
                        .frame(width: max(trackHeight, width * CGFloat(clamped)))
                }
            }
        }
        .frame(height: trackHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Updating Tivano"))
        .accessibilityValue(Text(clamped.formatted(.percent.precision(.fractionLength(0)))))
    }
}

/// Slim 3pt indeterminate bar for background downloads that do not publish byte progress.
struct IndeterminateSlimProgressBar: View {
    var trackHeight: CGFloat = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || ScrollActivity.shared.isScrolling || !FrontMonitor.shared.isVisible)) { timeline in
            let phase = reduceMotion
                ? 0.35
                : (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6)) / 1.6
            GeometryReader { proxy in
                let width = proxy.size.width
                let segmentWidth = max(24, width * 0.36)
                let offsetX = reduceMotion
                    ? (width - segmentWidth) * 0.5
                    : -segmentWidth + (width + segmentWidth) * CGFloat(phase)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Chrome.overlay(0.10))
                    Capsule(style: .continuous)
                        .fill(Chrome.accent.opacity(0.85))
                        .frame(width: segmentWidth)
                        .offset(x: offsetX)
                }
                .clipShape(Capsule(style: .continuous))
            }
        }
        .frame(height: trackHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Updating Tivano"))
    }
}

/// Observes the hot install fraction independently so byte progress does not re-render the page.
struct UpdateProgressPercentLabel: View {
    let target: UpdateInstallProgress.FractionTarget

    var body: some View {
        let clamped = min(max(target.value, 0), 1)
        Text(verbatim: clamped.formatted(.percent.precision(.fractionLength(0))))
            .font(.ui(.subheadline, weight: .medium).monospacedDigit())
            .foregroundStyle(Chrome.secondaryText)
            .frame(height: 29)
    }
}

// MARK: - Shared status & unread dot

/// The unread dot, on the Settings row and the About row while a release waits.
struct UpdateAvailableDot: View {
    var inline = false

    var body: some View {
        Circle()
            .fill(Chrome.accent)
            .frame(width: 7, height: 7)
            .offset(x: inline ? 0 : -0.5, y: inline ? 0 : -0.5)
            .accessibilityLabel(Text("Update available"))
    }
}

@MainActor
enum BackgroundUpdateStatus {
    static var isReady: Bool {
        guard AppInfo.allowsAppUpdates else { return false }
        if case .ready = AppUpdater.shared.autoUpdate { return true }
        return false
    }

    /// A background download in progress; the manual install waits for it instead.
    static var isDownloading: Bool {
        guard AppInfo.allowsAppUpdates else { return false }
        if case .downloading = AppUpdater.shared.autoUpdate { return true }
        return false
    }

    static var readyVersion: String? {
        guard AppInfo.allowsAppUpdates else { return nil }
        if case .ready(let version) = AppUpdater.shared.autoUpdate { return version }
        return nil
    }

    static var downloadingVersion: String? {
        guard AppInfo.allowsAppUpdates else { return nil }
        if case .downloading(let version) = AppUpdater.shared.autoUpdate { return version }
        return nil
    }

    static var message: String? {
        guard AppInfo.allowsAppUpdates else { return nil }
        switch AppUpdater.shared.autoUpdate {
        case .idle:
            return nil
        case .downloading(let version):
            return String(format: Chrome.localized("Downloading version %@…"), version)
        case .ready(let version):
            return String(format: Chrome.localized("Version %@ is ready and will install automatically."), version)
        case .failed(let version, _):
            return String(format: Chrome.localized("Couldn't prepare version %@ automatically. Tivano will try again later."), version)
        }
    }
}
