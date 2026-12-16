import Foundation

enum MarkdownTableAlignment: Hashable, Sendable {
    case leading
    case center
    case trailing
}

/// Block-level Markdown for agent output. Inline styling is handled by `AttributedString`.
enum MarkdownBlock: Hashable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case code(language: String?, code: String, fence: String = "```")
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    case quote([MarkdownBlock])
    case table(header: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case image(alt: String, source: String)
    case rule
}

struct MarkdownListItem: Hashable, Sendable {
    var text: String
    var checked: Bool?
    var children: [MarkdownBlock]
}

enum MarkdownParser {
    /// A parse, with how much of it survives the text growing by appending, as a streaming
    /// reply does. The parser decides each line from that line and the next, so with `m` the
    /// index of the last line (the one still being written), every decision up to a block
    /// that starts at line `m - 2` or earlier is final: the blocks before it are `stable`,
    /// and a longer text is parsed again from `restart`, that block's UTF-8 offset (see
    /// `parse(_:extending:)`). With no such block, nothing is reused.
    struct Parse: Equatable, Sendable {
        var blocks: [MarkdownBlock]
        var stable: Int
        var restart: Int
        var openFence: OpenFence? = nil
    }

    struct OpenFence: Equatable, Sendable {
        var marker: String
        var language: String?
        var completed: String
        var completedLines: Int
        var partial: String
    }

    static func parse(_ text: String) -> [MarkdownBlock] {
        parse(text[...]).blocks
    }

    /// The parse of `text` given `previous`, the parse of an earlier text. When `text` merely
    /// extends it, the stable blocks are reused and only the tail is parsed.
    static func parse(_ text: String, extending previous: (text: String, parse: Parse)?) -> Parse {
        if let previous, var fence = previous.parse.openFence,
           text.utf8.count > previous.text.utf8.count,
           text.utf8.starts(with: previous.text.utf8) {
            let start = text.utf8.index(text.utf8.startIndex, offsetBy: previous.text.utf8.count)
            let added = String(decoding: text.utf8[start...], as: UTF8.self)
            let pieces = (fence.partial + added).components(separatedBy: "\n")
            var closed = false
            for (index, raw) in pieces.enumerated() {
                let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                let candidate = trimmed(line)
                if candidate.hasPrefix(fence.marker), candidate.allSatisfy({ $0 == fence.marker.first }) {
                    closed = true
                    break
                }
                if index < pieces.count - 1 {
                    if fence.completedLines > 0 { fence.completed += "\n" }
                    fence.completed += line
                    fence.completedLines += 1
                }
            }
            if !closed {
                fence.partial = pieces.last ?? ""
                let partial = fence.partial.hasSuffix("\r") ? String(fence.partial.dropLast()) : fence.partial
                let code = fence.completed + (fence.completedLines > 0 ? "\n" : "") + partial
                var result = previous.parse
                result.blocks[result.blocks.count - 1] = .code(language: fence.language, code: code, fence: fence.marker)
                result.openFence = fence
                return result
            }
        }
        guard let previous, previous.parse.stable > 0,
              text.utf8.count > previous.text.utf8.count, text.utf8.starts(with: previous.text.utf8) else {
            return parse(text[...])
        }
        let restart = previous.parse.restart
        let tail = parse(text[text.utf8.index(text.utf8.startIndex, offsetBy: restart)...])
        return Parse(
            blocks: Array(previous.parse.blocks[..<previous.parse.stable]) + tail.blocks,
            stable: previous.parse.stable + tail.stable,
            restart: restart + tail.restart,
            openFence: tail.openFence
        )
    }

    /// Converts HTML `<br>` line-break tags outside matched inline backtick code spans
    /// into `\n`, trimming horizontal spaces and tabs immediately around each replaced tag.
    static func normalizeTableCell(_ raw: String) -> String {
        let slice = raw[...]
        let utf8 = slice.utf8
        guard utf8.contains(0x3C) else { return raw } // '<'
        let spans = matchedBacktickSpans(in: slice)
        var out: [UInt8] = []
        var didReplace = false
        var spanIndex = 0
        var index = utf8.startIndex
        let end = utf8.endIndex

        func ensureOut(upTo limit: String.Index) {
            if !didReplace {
                out.reserveCapacity(utf8.count)
                out.append(contentsOf: utf8[utf8.startIndex..<limit])
                didReplace = true
            }
        }

        while index < end {
            if spanIndex < spans.count {
                let span = spans[spanIndex]
                if index >= span.lowerBound {
                    if index < span.upperBound {
                        if didReplace {
                            out.append(contentsOf: utf8[index..<span.upperBound])
                        }
                        index = span.upperBound
                        spanIndex += 1
                        continue
                    }
                    spanIndex += 1
                    continue
                }
            }
            if utf8[index] == 0x3C, !isEscapedByBackslashes(at: index, in: utf8), let tagEnd = matchHTMLBreakTag(from: index, in: utf8) {
                ensureOut(upTo: index)
                while let last = out.last, last == 0x20 || last == 0x09 {
                    out.removeLast()
                }
                out.append(0x0A) // '\n'
                index = tagEnd
                while index < end, utf8[index] == 0x20 || utf8[index] == 0x09 {
                    index = utf8.index(after: index)
                }
                continue
            }
            if didReplace {
                out.append(utf8[index])
            }
            index = utf8.index(after: index)
        }
        return didReplace ? String(decoding: out, as: UTF8.self) : raw
    }

    /// Splits on `\n`, dropping a `\r` before it, without a whole-text copy first.
    private static func parse(_ text: Substring) -> Parse {
        let utf8 = text.utf8
        let pieces = utf8.split(separator: 0x0A, omittingEmptySubsequences: false)
        var lines: [String] = []
        lines.reserveCapacity(pieces.count)
        var starts: [Int] = []
        starts.reserveCapacity(pieces.count)
        for piece in pieces {
            starts.append(utf8.distance(from: utf8.startIndex, to: piece.startIndex))
            lines.append(String(Substring(piece.last == 0x0D ? piece.dropLast() : piece)))
        }
        let parsed = parse(lines[...])
        // The last block that starts at least two lines above the last line: the decisions
        // that end everything before it never read the line still being written.
        var openFence: OpenFence?
        if let opening = parsed.blockLines.last, let lastBlock = parsed.blocks.last, case .code(let language, _, _) = lastBlock,
           opening + 1 < lines.count, let marker = fenceMarker(trimmed(lines[opening])) {
            let body = lines[(opening + 1)...]
            let hasClosure = body.contains { line in
                let candidate = trimmed(line)
                return candidate.hasPrefix(marker) && candidate.allSatisfy { $0 == marker.first }
            }
            if !hasClosure {
                let rawPartial = String(decoding: pieces.last ?? utf8[utf8.endIndex...], as: UTF8.self)
                openFence = OpenFence(marker: marker, language: language,
                    completed: body.dropLast().joined(separator: "\n"),
                    completedLines: body.count - 1, partial: rawPartial)
            }
        }
        guard let stable = parsed.blockLines.lastIndex(where: { $0 <= lines.count - 3 }) else {
            return Parse(blocks: parsed.blocks, stable: 0, restart: 0, openFence: openFence)
        }
        return Parse(blocks: parsed.blocks, stable: stable, restart: starts[parsed.blockLines[stable]], openFence: openFence)
    }

    /// Quotes and list items nest by recursion, one level per `>` or indent step, which model
    /// output decides. Past this many levels the inner lines are paragraph text.
    private static let maxDepth = 8

    /// The blocks of `lines`, and the line each top-level block starts on.
    private static func parse(_ lines: ArraySlice<String>, depth: Int = 0) -> (blocks: [MarkdownBlock], blockLines: [Int]) {
        var blocks: [MarkdownBlock] = []
        var blockLines: [Int] = []
        var index = lines.startIndex
        var paragraph: [String] = []
        var paragraphStart = index

        func flushParagraph() {
            let text = paragraph.joined(separator: "\n").trimmed
            if !text.isEmpty {
                blocks.append(.paragraph(text))
                blockLines.append(paragraphStart)
            }
            paragraph.removeAll()
        }

        while index < lines.endIndex {
            let line = lines[index]
            let trimmed = self.trimmed(line)

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if let fence = fenceMarker(trimmed) {
                flushParagraph()
                blockLines.append(index)
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.endIndex {
                    let candidate = self.trimmed(lines[index])
                    if candidate.hasPrefix(fence), candidate.allSatisfy({ $0 == fence.first }) { index += 1; break }
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(language: language.isEmpty ? nil : language, code: code.joined(separator: "\n"), fence: fence))
                continue
            }

            if let heading = headingLevel(trimmed) {
                flushParagraph()
                blockLines.append(index)
                let content = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(level: heading, text: content.trimmingCharacters(in: CharacterSet(charactersIn: "# "))))
                index += 1
                continue
            }

            if isRule(trimmed) {
                flushParagraph()
                blockLines.append(index)
                blocks.append(.rule)
                index += 1
                continue
            }

            if trimmed.hasPrefix(">"), depth < maxDepth {
                flushParagraph()
                blockLines.append(index)
                var quoted: [String] = []
                while index < lines.endIndex {
                    let candidate = self.trimmed(lines[index])
                    guard candidate.hasPrefix(">") else { break }
                    var content = candidate.dropFirst()
                    if content.hasPrefix(" ") { content = content.dropFirst() }
                    quoted.append(String(content))
                    index += 1
                }
                blocks.append(.quote(parse(quoted[...], depth: depth + 1).blocks))
                continue
            }

            if index + 1 < lines.endIndex, trimmed.contains("|"), let parsedAlignments = tableDelimiterAlignments(lines[index + 1]) {
                flushParagraph()
                blockLines.append(index)
                let header = tableCells(trimmed)
                let alignments = normalizedTableAlignments(parsedAlignments, count: header.count)
                var rows: [[String]] = []
                index += 2
                while index < lines.endIndex {
                    let candidate = self.trimmed(lines[index])
                    guard !candidate.isEmpty, candidate.contains("|") else { break }
                    rows.append(tableCells(candidate))
                    index += 1
                }
                blocks.append(.table(header: header, alignments: alignments, rows: rows))
                continue
            }

            if depth < maxDepth, let marker = listMarker(line), paragraph.isEmpty || !marker.ordered || marker.start == 1 {
                flushParagraph()
                blockLines.append(index)
                let (list, next) = parseList(lines, from: index, depth: depth)
                blocks.append(list)
                index = next
                continue
            }

            // A line holding several images is left as text: its first `](` would swallow the rest.
            if trimmed.hasPrefix("!["), trimmed.hasSuffix(")"), trimmed.components(separatedBy: "](").count == 2,
               let delimiter = trimmed.range(of: "](") {
                let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<delimiter.lowerBound])
                var source = String(trimmed[delimiter.upperBound..<trimmed.index(before: trimmed.endIndex)])
                    .trimmingCharacters(in: .whitespaces)
                if source.hasPrefix("<"), source.hasSuffix(">") {
                    source = String(source.dropFirst().dropLast())
                }
                if source.hasPrefix("/") || source.hasPrefix("file://") || source.hasPrefix("~/") {
                    flushParagraph()
                    blockLines.append(index)
                    blocks.append(.image(alt: alt, source: source))
                    index += 1
                    continue
                }
            }

            if paragraph.isEmpty { paragraphStart = index }
            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        return (blocks, blockLines)
    }

    private struct ListMarker {
        var indent: Int
        var ordered: Bool
        var start: Int
        var contentOffset: Int
        var content: String
    }

    private static func parseList(_ lines: ArraySlice<String>, from start: Int, depth: Int) -> (MarkdownBlock, Int) {
        guard let first = listMarker(lines[start]) else { return (.paragraph(lines[start]), start + 1) }
        var items: [MarkdownListItem] = []
        var index = start
        var currentText: [String] = []
        var childLines: [String] = []
        var hasItem = false

        func flushItem() {
            guard hasItem else { return }
            var text = currentText.joined(separator: "\n").trimmingCharacters(in: .whitespaces)
            var checked: Bool?
            if text.hasPrefix("[ ] ") {
                checked = false
                text.removeFirst(4)
            } else if text.lowercased().hasPrefix("[x] ") {
                checked = true
                text.removeFirst(4)
            }
            items.append(MarkdownListItem(text: text, checked: checked, children: parse(childLines[...], depth: depth + 1).blocks))
            currentText.removeAll()
            childLines.removeAll()
        }

        while index < lines.endIndex {
            let line = lines[index]
            let trimmed = self.trimmed(line)
            if trimmed.isEmpty {
                let next = index + 1
                if next < lines.endIndex, indentation(lines[next]) > first.indent, !self.trimmed(lines[next]).isEmpty {
                    childLines.append("")
                    index += 1
                    continue
                }
                if next < lines.endIndex, let marker = listMarker(lines[next]), marker.indent == first.indent, marker.ordered == first.ordered {
                    index += 1
                    continue
                }
                break
            }
            if let marker = listMarker(line), marker.indent <= first.indent {
                guard marker.ordered == first.ordered else { break }
                flushItem()
                hasItem = true
                currentText = [marker.content]
                index += 1
                continue
            }
            if indentation(line) > first.indent {
                let dropped = String(line.dropFirst(min(indentation(line), first.contentOffset)))
                if childLines.isEmpty, listMarker(line) == nil, fenceMarker(trimmed) == nil {
                    currentText.append(trimmed)
                } else {
                    childLines.append(dropped)
                }
                index += 1
                continue
            }
            if childLines.isEmpty, headingLevel(trimmed) == nil, fenceMarker(trimmed) == nil, !trimmed.hasPrefix(">") {
                currentText.append(trimmed)
                index += 1
                continue
            }
            break
        }
        flushItem()
        return (.list(ordered: first.ordered, start: first.start, items: items), index)
    }

    /// `trimmingCharacters(in: .whitespaces)`, skipped for the usual line that starts and ends
    /// with printable ASCII: no space or tab there, and no lead byte of a Unicode space either.
    private static func trimmed(_ line: String) -> String {
        if let first = line.utf8.first, let last = line.utf8.last,
           first > 0x20, first < 0x7F, last > 0x20, last < 0x7F { return line }
        return line.trimmingCharacters(in: .whitespaces)
    }

    private static func listMarker(_ line: String) -> ListMarker? {
        let indent = indentation(line)
        let body = line.dropFirst(indent)
        if let first = body.first, "-*+".contains(first) {
            let rest = body.dropFirst()
            guard rest.hasPrefix(" ") || rest.hasPrefix("\t") else { return nil }
            let content = rest.drop(while: { $0 == " " || $0 == "\t" })
            return ListMarker(indent: indent, ordered: false, start: 1, contentOffset: indent + 2, content: String(content))
        }
        let digits = body.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let rest = body.dropFirst(digits.count)
        guard let delimiter = rest.first, delimiter == "." || delimiter == ")" else { return nil }
        let afterDelimiter = rest.dropFirst()
        guard afterDelimiter.hasPrefix(" ") || afterDelimiter.isEmpty else { return nil }
        let content = afterDelimiter.drop(while: { $0 == " " })
        return ListMarker(indent: indent, ordered: true, start: Int(digits) ?? 1, contentOffset: indent + digits.count + 2, content: String(content))
    }

    private static func indentation(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " { count += 1 } else if character == "\t" { count += 4 } else { break }
        }
        return count
    }

    private static func fenceMarker(_ trimmed: String) -> String? {
        for marker in ["```", "~~~"] where trimmed.hasPrefix(marker) {
            guard let fenceCharacter = marker.first else { continue }
            return String(trimmed.prefix(while: { $0 == fenceCharacter }))
        }
        return nil
    }

    private static func headingLevel(_ trimmed: String) -> Int? {
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        return rest.isEmpty || rest.hasPrefix(" ") ? hashes : nil
    }

    /// Three or more of one of `-`, `*`, `_`, spaces between them allowed. Every bullet line
    /// starts with one of those, so this checks bytes rather than building a string.
    private static func isRule(_ trimmed: String) -> Bool {
        guard let first = trimmed.utf8.first, first == 0x2D || first == 0x2A || first == 0x5F else { return false }
        var count = 0
        for byte in trimmed.utf8 {
            if byte == first { count += 1 } else if byte != 0x20 { return false }
        }
        return count >= 3
    }

    private static func tableDelimiterAlignments(_ line: String) -> [MarkdownTableAlignment]? {
        let cells = tableCells(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownTableAlignment] = []
        alignments.reserveCapacity(cells.count)
        for cell in cells {
            guard let alignment = tableDelimiterAlignment(cell) else { return nil }
            alignments.append(alignment)
        }
        return alignments
    }

    private static func tableDelimiterAlignment(_ cell: String) -> MarkdownTableAlignment? {
        var body = cell[...]
        let hasLeadingColon = body.first == ":"
        if hasLeadingColon { body = body.dropFirst() }
        let hasTrailingColon = body.last == ":"
        if hasTrailingColon { body = body.dropLast() }
        guard !body.isEmpty, body.allSatisfy({ $0 == "-" }) else { return nil }
        if hasLeadingColon && hasTrailingColon { return .center }
        if hasTrailingColon { return .trailing }
        return .leading
    }

    private static func normalizedTableAlignments(_ alignments: [MarkdownTableAlignment], count: Int) -> [MarkdownTableAlignment] {
        guard count > 0 else { return [] }
        if alignments.count == count { return alignments }
        if alignments.count > count { return Array(alignments.prefix(count)) }
        return alignments + Array(repeating: .leading, count: count - alignments.count)
    }

    private static func tableCells(_ line: String) -> [String] {
        var content = trimmed(line)[...]
        if content.utf8.first == 0x7C { // '|'
            content = content[content.utf8.index(after: content.utf8.startIndex)...]
        }
        if !content.utf8.isEmpty {
            let last = content.utf8.index(before: content.utf8.endIndex)
            if content.utf8[last] == 0x7C, !isEscapedByBackslashes(at: last, in: content.utf8) {
                content = content[..<last]
            }
        }
        let spans = matchedBacktickSpans(in: content)
        let utf8 = content.utf8
        var cells: [String] = []
        var cellStart = utf8.startIndex
        var spanIndex = 0
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            if spanIndex < spans.count {
                let span = spans[spanIndex]
                if index >= span.lowerBound {
                    if index < span.upperBound {
                        index = span.upperBound
                        spanIndex += 1
                        continue
                    }
                    spanIndex += 1
                    continue
                }
            }
            if utf8[index] == 0x7C, !isEscapedByBackslashes(at: index, in: utf8) {
                cells.append(unescapeTableCellPipes(content[cellStart..<index]))
                index = utf8.index(after: index)
                cellStart = index
                continue
            }
            index = utf8.index(after: index)
        }
        cells.append(unescapeTableCellPipes(content[cellStart..<end]))
        return cells
    }

    private static func unescapeTableCellPipes(_ raw: Substring) -> String {
        let trimmedCell = raw.trimmingCharacters(in: .whitespaces)
        guard trimmedCell.utf8.contains(0x5C), trimmedCell.utf8.contains(0x7C) else {
            return trimmedCell
        }
        let utf8 = trimmedCell.utf8
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            let byte = utf8[index]
            if byte == 0x5C { // '\'
                var run = 0
                while index < end, utf8[index] == 0x5C {
                    run += 1
                    index = utf8.index(after: index)
                }
                if index < end, utf8[index] == 0x7C { // '|'
                    let keep = (run & 1) == 1 ? (run - 1) : run
                    for _ in 0..<keep { out.append(0x5C) }
                    out.append(0x7C)
                    index = utf8.index(after: index)
                } else {
                    for _ in 0..<run { out.append(0x5C) }
                }
            } else {
                out.append(byte)
                index = utf8.index(after: index)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Identifies matched inline backtick code spans according to CommonMark rules:
    /// a maximal run of `k` backticks closes at the next maximal run of exact length `k`.
    /// Unmatched backtick runs are treated as literal text.
    private static func matchedBacktickSpans(in text: Substring) -> [Range<String.Index>] {
        let utf8 = text.utf8
        guard utf8.contains(0x60) else { return [] } // '`'
        var spans: [Range<String.Index>] = []
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            let byte = utf8[index]
            if byte == 0x5C { // '\'
                let next = utf8.index(after: index)
                if next < end, utf8[next] == 0x5C || utf8[next] == 0x60 {
                    index = utf8.index(after: next)
                    continue
                }
                index = next
                continue
            }
            if byte != 0x60 {
                index = utf8.index(after: index)
                continue
            }
            let openStart = index
            var openCount = 0
            while index < end, utf8[index] == 0x60 {
                openCount += 1
                index = utf8.index(after: index)
            }
            var scan = index
            var closeEnd: String.Index?
            while scan < end {
                if utf8[scan] != 0x60 {
                    scan = utf8.index(after: scan)
                    continue
                }
                var closeCount = 0
                while scan < end, utf8[scan] == 0x60 {
                    closeCount += 1
                    scan = utf8.index(after: scan)
                }
                if closeCount == openCount {
                    closeEnd = scan
                    break
                }
            }
            if let closeEnd {
                spans.append(openStart..<closeEnd)
                index = closeEnd
            }
        }
        return spans
    }

    private static func isEscapedByBackslashes(at index: String.Index, in utf8: Substring.UTF8View) -> Bool {
        var backslashes = 0
        var cursor = index
        while cursor > utf8.startIndex {
            cursor = utf8.index(before: cursor)
            if utf8[cursor] == 0x5C {
                backslashes += 1
            } else {
                break
            }
        }
        return (backslashes & 1) == 1
    }

    private static func matchHTMLBreakTag(from start: String.Index, in utf8: Substring.UTF8View) -> String.Index? {
        let end = utf8.endIndex
        guard start < end, utf8[start] == 0x3C else { return nil } // '<'
        let bIndex = utf8.index(after: start)
        guard bIndex < end, utf8[bIndex] == 0x62 || utf8[bIndex] == 0x42 else { return nil } // 'b' / 'B'
        let rIndex = utf8.index(after: bIndex)
        guard rIndex < end, utf8[rIndex] == 0x72 || utf8[rIndex] == 0x52 else { return nil } // 'r' / 'R'
        var cursor = utf8.index(after: rIndex)
        while cursor < end, utf8[cursor] == 0x20 || utf8[cursor] == 0x09 {
            cursor = utf8.index(after: cursor)
        }
        guard cursor < end else { return nil }
        if utf8[cursor] == 0x3E { // '>'
            return utf8.index(after: cursor)
        }
        if utf8[cursor] == 0x2F { // '/'
            let close = utf8.index(after: cursor)
            if close < end, utf8[close] == 0x3E { // '>'
                return utf8.index(after: close)
            }
        }
        return nil
    }
}
