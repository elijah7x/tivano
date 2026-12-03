import CoreGraphics
import Foundation

struct FileMentionLabel: Equatable, Sendable {
    var name: String
    var detail: String? = nil
}

struct FileMentionSuggestionPlacement: Equatable, Sendable {
    var size: CGSize
    var opensAbove: Bool
}

struct ThreadMention: Equatable, Hashable, Sendable {
    var threadID: UUID
    var title: String

    init(threadID: UUID, title: String) {
        self.threadID = threadID
        self.title = title
    }
}

enum InlineContextToken: Equatable, Sendable {
    case file(path: String)
    case thread(ThreadMention)

    var rawToken: String {
        switch self {
        case .file(let path):
            return "@" + path
        case .thread(let mention):
            return FileMentions.encodeThreadMention(id: mention.threadID, title: mention.title)
        }
    }
}

enum FileMentions {
    /// How many spaces a path may hold before the scan stops looking further.
    static let maxSpacesInPath = 6
    private static let threadURLPrefixUTF16: [UInt16] = Array("](tivano://thread/".utf16)
    private static let threadUUIDLength = 36

    static func encodeThreadMention(id: UUID, title: String) -> String {
        let normalizedNewlines = title.replacingOccurrences(of: "\r\n", with: " ")
        var cleaned = ""
        cleaned.reserveCapacity(normalizedNewlines.count)
        for scalar in normalizedNewlines.unicodeScalars {
            switch scalar {
            case "\t", "\n", "\r", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}":
                cleaned.append(" ")
            case "[":
                cleaned.append("(")
            case "]":
                cleaned.append(")")
            default:
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = trimmed.isEmpty ? "Untitled" : trimmed
        return "@[\(cleanTitle)](tivano://thread/\(id.uuidString.lowercased()))"
    }

    static func threadTokens(in text: String) -> [(range: NSRange, mention: ThreadMention)] {
        let utf16 = Array(text.utf16)
        let count = utf16.count
        let prefix = Self.threadURLPrefixUTF16
        let minTokenLength = 2 + 1 + prefix.count + Self.threadUUIDLength + 1
        guard count >= minTokenLength else { return [] }

        let nsString = text as NSString
        var results: [(range: NSRange, mention: ThreadMention)] = []
        var i = 0

        while i + minTokenLength <= count {
            guard utf16[i] == 0x40, utf16[i + 1] == 0x5B else {
                i += 1
                continue
            }

            let titleStart = i + 2
            var j = titleStart
            var advanced = false

            while j < count {
                let unit = utf16[j]
                if unit == 0x5B { // '[' - cannot nest; resume at inner '@[' if present
                    i = (j > i + 1 && utf16[j - 1] == 0x40) ? (j - 1) : j
                    advanced = true
                    break
                }
                if unit == 0x0A || unit == 0x0D { // '\n' or '\r'
                    i = j + 1
                    advanced = true
                    break
                }
                if unit == 0x5D { // ']'
                    let uuidStart = j + prefix.count
                    let closeParenIndex = uuidStart + Self.threadUUIDLength
                    if j > titleStart,
                       closeParenIndex < count,
                       utf16[closeParenIndex] == 0x29,
                       matchesUTF16Prefix(utf16, at: j, prefix: prefix),
                       let uuid = parseUUID(utf16, at: uuidStart) {
                        let title = nsString.substring(with: NSRange(location: titleStart, length: j - titleStart))
                        let tokenEnd = closeParenIndex + 1
                        results.append((
                            range: NSRange(location: i, length: tokenEnd - i),
                            mention: ThreadMention(threadID: uuid, title: title)
                        ))
                        i = tokenEnd
                    } else {
                        i = j + 1
                    }
                    advanced = true
                    break
                }
                j += 1
            }

            if !advanced {
                break
            }
        }

        return results
    }

    static func inlineTokens(
        in text: String,
        resolveFile: ((String) -> Bool?)?
    ) -> [(range: NSRange, token: InlineContextToken)] {
        let threads = threadTokens(in: text)
        var results: [(range: NSRange, token: InlineContextToken)] = threads.map {
            (range: $0.range, token: .thread($0.mention))
        }

        if let resolveFile {
            let files = tokens(in: text, resolve: resolveFile)
            for file in files {
                let overlapsThread = threads.contains { NSIntersectionRange(file.range, $0.range).length > 0 }
                if !overlapsThread {
                    results.append((range: file.range, token: .file(path: file.path)))
                }
            }
        }

        results.sort { $0.range.location < $1.range.location }
        return results
    }

    static func extractThreadMentions(from text: String) -> (rewrittenText: String, mentions: [ThreadMention]) {
        let found = threadTokens(in: text)
        guard !found.isEmpty else { return (text, []) }

        var mentions: [ThreadMention] = []
        var seenIDs: Set<UUID> = []
        mentions.reserveCapacity(found.count)
        for item in found where seenIDs.insert(item.mention.threadID).inserted {
            mentions.append(item.mention)
        }

        let mutable = NSMutableString(string: text)
        for item in found.reversed() {
            let shortID = item.mention.threadID.uuidString.prefix(8).lowercased()
            let replacement = "「\(item.mention.title)」(thread: \(shortID))"
            mutable.replaceCharacters(in: item.range, with: replacement)
        }
        return (mutable as String, mentions)
    }

    static func removingToken(_ rawToken: String, from text: String) -> String {
        guard !rawToken.isEmpty, !text.isEmpty else { return text }

        let isThreadToken: Bool = {
            let parsed = threadTokens(in: rawToken)
            return parsed.count == 1
                && parsed[0].range.location == 0
                && parsed[0].range.length == (rawToken as NSString).length
        }()
        let needsWhitespaceBoundaries = !isThreadToken && rawToken.hasPrefix("@")

        var result = ""
        result.reserveCapacity(text.count)
        var searchStart = text.startIndex
        var copyStart = text.startIndex
        var removedAny = false

        while searchStart < text.endIndex,
              let range = text.range(of: rawToken, range: searchStart..<text.endIndex) {
            if needsWhitespaceBoundaries {
                let leadingOK = range.lowerBound == text.startIndex
                    || text[text.index(before: range.lowerBound)].unicodeScalars.allSatisfy(\.properties.isWhitespace)
                let trailingOK = range.upperBound == text.endIndex
                    || text[range.upperBound].unicodeScalars.allSatisfy(\.properties.isWhitespace)
                if !(leadingOK && trailingOK) {
                    searchStart = text.index(after: range.lowerBound)
                    continue
                }
            }

            result.append(contentsOf: text[copyStart..<range.lowerBound])
            var nextIndex = range.upperBound
            if nextIndex < text.endIndex, text[nextIndex] == " " {
                nextIndex = text.index(after: nextIndex)
            }
            copyStart = nextIndex
            searchStart = nextIndex
            removedAny = true
        }

        guard removedAny else { return text }
        result.append(contentsOf: text[copyStart..<text.endIndex])
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result
    }

    private static func matchesUTF16Prefix(_ units: [UInt16], at start: Int, prefix: [UInt16]) -> Bool {
        for offset in 0..<prefix.count {
            if units[start + offset] != prefix[offset] {
                return false
            }
        }
        return true
    }

    private static func isHexDigit(_ unit: UInt16) -> Bool {
        (unit >= 0x30 && unit <= 0x39)
            || (unit >= 0x41 && unit <= 0x46)
            || (unit >= 0x61 && unit <= 0x66)
    }

    private static func parseUUID(_ units: [UInt16], at start: Int) -> UUID? {
        for offset in 0..<Self.threadUUIDLength {
            let unit = units[start + offset]
            if offset == 8 || offset == 13 || offset == 18 || offset == 23 {
                if unit != 0x2D { return nil }
            } else if !isHexDigit(unit) {
                return nil
            }
        }
        let uuidString = String(decoding: units[start..<(start + Self.threadUUIDLength)], as: UTF16.self)
        return UUID(uuidString: uuidString)
    }

    static func tokens(in text: String, resolve: (String) -> Bool?) -> [(range: NSRange, path: String)] {
        var results: [(range: NSRange, path: String)] = []
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        var utf16Offset = 0
        var atBoundary = true

        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "@", atBoundary {
                let tokenStartOffset = utf16Offset
                var cursor = scalars.index(after: index)
                var cursorOffset = utf16Offset + 1
                let pathStart = cursor

                while cursor < scalars.endIndex, !scalars[cursor].properties.isWhitespace {
                    cursorOffset += scalars[cursor].utf16.count
                    cursor = scalars.index(after: cursor)
                }

                if cursor > pathStart {
                    // A picked path may hold spaces ("Docs/My Notes.md"): the run is extended
                    // over single spaces and the longest candidate that resolves wins, so the
                    // chip covers the whole path on insertion and again on reload.
                    var match: (end: String.UnicodeScalarView.Index, endOffset: Int)?
                    if resolve(String(scalars[pathStart..<cursor])) != nil { match = (cursor, cursorOffset) }
                    var probe = cursor
                    var probeOffset = cursorOffset
                    for _ in 0..<Self.maxSpacesInPath {
                        guard probe < scalars.endIndex, scalars[probe] == " " else { break }
                        var next = scalars.index(after: probe)
                        var nextOffset = probeOffset + 1
                        guard next < scalars.endIndex, !scalars[next].properties.isWhitespace else { break }
                        while next < scalars.endIndex, !scalars[next].properties.isWhitespace {
                            nextOffset += scalars[next].utf16.count
                            next = scalars.index(after: next)
                        }
                        if resolve(String(scalars[pathStart..<next])) != nil { match = (next, nextOffset) }
                        probe = next
                        probeOffset = nextOffset
                    }
                    if let match {
                        results.append((
                            range: NSRange(location: tokenStartOffset, length: match.endOffset - tokenStartOffset),
                            path: String(scalars[pathStart..<match.end])
                        ))
                        cursor = match.end
                        cursorOffset = match.endOffset
                    }
                }

                index = cursor
                utf16Offset = cursorOffset
                atBoundary = false
                continue
            }

            atBoundary = scalar.properties.isWhitespace
            utf16Offset += scalar.utf16.count
            index = scalars.index(after: index)
        }

        return results
    }

    static func labels(for paths: [String]) -> [String: FileMentionLabel] {
        var uniquePaths: [String] = []
        var seen: Set<String> = []
        for path in paths where seen.insert(path).inserted {
            uniquePaths.append(path)
        }

        struct Entry {
            let path: String
            let name: String
            let parents: [String]
        }

        var groups: [String: [Entry]] = [:]
        for path in uniquePaths {
            let (name, parents) = splitComponents(path)
            groups[name, default: []].append(Entry(path: path, name: name, parents: parents))
        }

        var result: [String: FileMentionLabel] = [:]
        result.reserveCapacity(uniquePaths.count)

        for (name, entries) in groups {
            if entries.count == 1 {
                result[entries[0].path] = FileMentionLabel(name: name, detail: nil)
                continue
            }

            var depths = entries.map { $0.parents.isEmpty ? 0 : 1 }

            while true {
                var buckets: [String?: [Int]] = [:]
                for index in entries.indices {
                    let depth = depths[index]
                    let candidate: String? = depth == 0
                        ? nil
                        : entries[index].parents.suffix(depth).joined(separator: "/")
                    buckets[candidate, default: []].append(index)
                }

                var grew = false
                for indices in buckets.values where indices.count > 1 {
                    for index in indices where depths[index] < entries[index].parents.count {
                        depths[index] += 1
                        grew = true
                    }
                }

                if !grew {
                    for index in entries.indices {
                        let depth = depths[index]
                        let detail: String? = depth == 0
                            ? nil
                            : entries[index].parents.suffix(depth).joined(separator: "/")
                        result[entries[index].path] = FileMentionLabel(name: name, detail: detail)
                    }
                    break
                }
            }
        }

        return result
    }

    static func parentDirectory(for path: String) -> String {
        splitComponents(path).parents.joined(separator: "/")
    }

    static func suggestionPlacement(
        desiredHeight: CGFloat,
        preferredWidth: CGFloat = 450,
        containerWidth: CGFloat,
        spaceAbove: CGFloat? = nil,
        spaceBelow: CGFloat? = nil,
        minAboveHeight: CGFloat = 148
    ) -> FileMentionSuggestionPlacement {
        let width = containerWidth > 0 ? min(preferredWidth, max(300, floor(containerWidth))) : preferredWidth
        guard let spaceAbove, let spaceBelow else {
            return FileMentionSuggestionPlacement(
                size: CGSize(width: width, height: desiredHeight),
                opensAbove: true
            )
        }
        if spaceAbove >= minAboveHeight || spaceAbove >= spaceBelow {
            return FileMentionSuggestionPlacement(
                size: CGSize(width: width, height: min(desiredHeight, max(70, floor(spaceAbove)))),
                opensAbove: true
            )
        }
        return FileMentionSuggestionPlacement(
            size: CGSize(width: width, height: min(desiredHeight, max(70, floor(spaceBelow)))),
            opensAbove: false
        )
    }

    private static func splitComponents(_ path: String) -> (name: String, parents: [String]) {
        var trimmed = path[...]
        while trimmed.last == "/" {
            trimmed = trimmed.dropLast()
        }
        if trimmed.isEmpty {
            return (name: path, parents: [])
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let name = parts.last else {
            return (name: String(trimmed), parents: [])
        }
        return (name: name, parents: Array(parts.dropLast()))
    }
}
