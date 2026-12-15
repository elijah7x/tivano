import Foundation

/// The message for the clipboard: its markdown source as written, without the Hydra
/// delegation fences the timeline draws as a card. Used by the row menu's Copy (see
/// `copyActions` in TimelineRows.swift) when nothing is selected.
enum MessageText {
    @MainActor
    static func markdown(_ source: String) -> String {
        var kept: [Substring] = []
        var enclosingFence: (char: Character, count: Int)? = nil
        var skippingDelegation = false
        for line in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if skippingDelegation {
                if let marker = fencePrefix(trimmed),
                   marker.char == "`",
                   marker.count >= 3,
                   trimmed.dropFirst(marker.count).allSatisfy({ $0 == " " || $0 == "\t" }) {
                    skippingDelegation = false
                }
                continue
            }
            if let outer = enclosingFence {
                kept.append(line)
                if let marker = fencePrefix(trimmed),
                   marker.char == outer.char,
                   marker.count >= outer.count,
                   trimmed.dropFirst(marker.count).allSatisfy({ $0 == " " || $0 == "\t" }) {
                    enclosingFence = nil
                }
                continue
            }
            if let marker = fencePrefix(trimmed) {
                let tail = trimmed.dropFirst(marker.count)
                if marker.char == "`", tail.contains("`") {
                    kept.append(line)
                    continue
                }
                let fence = String(repeating: marker.char, count: marker.count)
                let info = tail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if MarkdownView.isDelegationFence(info: info, fence: fence) {
                    skippingDelegation = true
                    continue
                }
                enclosingFence = marker
            }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fencePrefix(_ line: Substring) -> (char: Character, count: Int)? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        let count = line.prefix { $0 == first }.count
        return count >= 3 ? (first, count) : nil
    }
}
