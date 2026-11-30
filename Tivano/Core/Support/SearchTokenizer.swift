import Foundation

struct ThreadSearchMetadata: Sendable, Hashable {
    var id: UUID
    var title: String
    var projectName: String?
    var branch: String?
    var hydraPersona: String?
    var hydraTask: String?

    nonisolated init(
        id: UUID,
        title: String,
        projectName: String? = nil,
        branch: String? = nil,
        hydraPersona: String? = nil,
        hydraTask: String? = nil
    ) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.branch = branch
        self.hydraPersona = hydraPersona
        self.hydraTask = hydraTask
    }
}

enum SearchTokenizer {
    private nonisolated static let maxNonCJKIndexRunBytes = 96
    private nonisolated static let maxNonCJKIndexTokenBytes = 64
    private nonisolated static let maxQueryUTF8Bytes = 512
    private nonisolated static let maxQueryClauses = 24

    private enum ScalarClass {
        case upper
        case lower
        case digit
    }

    nonisolated static func indexTokens(for text: String, maxUTF8Bytes: Int = 262_144) -> String {
        guard maxUTF8Bytes > 0, !text.isEmpty else { return "" }
        let bounded = truncateAtScalarBoundary(text, maxUTF8Bytes: maxUTF8Bytes)
        guard !bounded.isEmpty else { return "" }

        var output: [String] = []
        output.reserveCapacity(min(2048, bounded.utf8.count / 3 + 4))

        var cjkRun: [UnicodeScalar] = []
        var wordRun: [UnicodeScalar] = []
        var wordRunBytes = 0
        var wordRunIsASCII = true

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            let count = cjkRun.count
            if count >= 2 {
                for index in 0..<(count - 1) {
                    var bigram = String()
                    bigram.unicodeScalars.reserveCapacity(2)
                    bigram.unicodeScalars.append(cjkRun[index])
                    bigram.unicodeScalars.append(cjkRun[index + 1])
                    output.append(bigram)
                }
            }
            for scalar in cjkRun {
                output.append(String(scalar))
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        func flushWord() {
            guard !wordRun.isEmpty else { return }
            defer {
                wordRun.removeAll(keepingCapacity: true)
                wordRunBytes = 0
                wordRunIsASCII = true
            }
            guard wordRunBytes <= maxNonCJKIndexRunBytes else { return }

            var emittedInRun = Set<String>()
            let full = normalizeNonCJK(wordRun, isASCII: wordRunIsASCII)
            if !full.isEmpty, full.utf8.count <= maxNonCJKIndexTokenBytes {
                emittedInRun.insert(full)
                output.append(full)
            }

            let subwords = splitNonCJKSubwords(wordRun)
            if subwords.count > 1 {
                for subword in subwords {
                    let subASCII = wordRunIsASCII || subword.allSatisfy { $0.value < 0x80 }
                    let normalized = normalizeNonCJK(subword, isASCII: subASCII)
                    if !normalized.isEmpty,
                       normalized.utf8.count <= maxNonCJKIndexTokenBytes,
                       emittedInRun.insert(normalized).inserted {
                        output.append(normalized)
                    }
                }
            }
        }

        for scalar in bounded.unicodeScalars {
            if isCJKScalar(scalar) {
                flushWord()
                cjkRun.append(scalar)
            } else if isNonCJKAlphanumeric(scalar) {
                flushCJK()
                wordRun.append(scalar)
                wordRunBytes += scalar.utf8.count
                if scalar.value >= 0x80 { wordRunIsASCII = false }
            } else if !wordRun.isEmpty, scalar.properties.generalCategory == .nonspacingMark {
                wordRun.append(scalar)
                wordRunBytes += scalar.utf8.count
                wordRunIsASCII = false
            } else {
                flushCJK()
                flushWord()
            }
        }
        flushCJK()
        flushWord()

        return output.joined(separator: " ")
    }

    nonisolated static func ftsQuery(for rawQuery: String) -> String? {
        guard !rawQuery.isEmpty else { return nil }
        let bounded = truncateAtScalarBoundary(rawQuery, maxUTF8Bytes: maxQueryUTF8Bytes)
        guard !bounded.isEmpty else { return nil }

        var clauses: [String] = []
        var seen = Set<String>()

        func appendClause(_ clause: String) {
            guard clauses.count < maxQueryClauses else { return }
            if seen.insert(clause).inserted {
                clauses.append(clause)
            }
        }

        func quotedTerm(_ term: String) -> String? {
            let sanitized = term.replacingOccurrences(of: "\"", with: "")
            guard !sanitized.isEmpty else { return nil }
            return "\"\(sanitized)\""
        }

        var cjkRun: [UnicodeScalar] = []
        var wordRun: [UnicodeScalar] = []
        var wordRunIsASCII = true

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            defer { cjkRun.removeAll(keepingCapacity: true) }
            guard clauses.count < maxQueryClauses else { return }
            if cjkRun.count == 1 {
                if let quoted = quotedTerm(String(cjkRun[0])) {
                    appendClause(quoted)
                }
            } else {
                for index in 0..<(cjkRun.count - 1) {
                    guard clauses.count < maxQueryClauses else { break }
                    var bigram = String()
                    bigram.unicodeScalars.reserveCapacity(2)
                    bigram.unicodeScalars.append(cjkRun[index])
                    bigram.unicodeScalars.append(cjkRun[index + 1])
                    if let quoted = quotedTerm(bigram) {
                        appendClause(quoted)
                    }
                }
            }
        }

        func flushWord() {
            guard !wordRun.isEmpty else { return }
            defer {
                wordRun.removeAll(keepingCapacity: true)
                wordRunIsASCII = true
            }
            guard clauses.count < maxQueryClauses else { return }

            let subwords = splitNonCJKSubwords(wordRun)
            if subwords.count > 1 {
                for subword in subwords {
                    guard clauses.count < maxQueryClauses else { break }
                    let subASCII = wordRunIsASCII || subword.allSatisfy { $0.value < 0x80 }
                    let normalized = normalizeNonCJK(subword, isASCII: subASCII)
                    if let quoted = quotedTerm(normalized) {
                        appendClause(quoted + "*")
                    }
                }
            } else {
                let normalized = normalizeNonCJK(wordRun, isASCII: wordRunIsASCII)
                if let quoted = quotedTerm(normalized) {
                    appendClause(quoted + "*")
                }
            }
        }

        for scalar in bounded.unicodeScalars {
            if clauses.count >= maxQueryClauses { break }
            if isCJKScalar(scalar) {
                flushWord()
                cjkRun.append(scalar)
            } else if isNonCJKAlphanumeric(scalar) {
                flushCJK()
                wordRun.append(scalar)
                if scalar.value >= 0x80 { wordRunIsASCII = false }
            } else if !wordRun.isEmpty, scalar.properties.generalCategory == .nonspacingMark {
                wordRun.append(scalar)
                wordRunIsASCII = false
            } else {
                flushCJK()
                flushWord()
            }
        }
        flushCJK()
        flushWord()

        return clauses.isEmpty ? nil : clauses.joined(separator: " ")
    }

    nonisolated static func snippet(in text: String, matching query: String, radius: Int = 56) -> String? {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, !text.isEmpty else { return nil }

        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var matchRange = text.range(of: trimmedQuery, options: options)

        if matchRange == nil {
            let candidates = snippetQueryCandidates(from: trimmedQuery)
            for candidate in candidates {
                if let found = text.range(of: candidate, options: options) {
                    matchRange = found
                    break
                }
            }
        }

        guard let range = matchRange else { return nil }

        let effectiveRadius = max(0, radius)
        let windowStart = text.index(range.lowerBound, offsetBy: -effectiveRadius, limitedBy: text.startIndex) ?? text.startIndex
        let windowEnd = text.index(range.upperBound, offsetBy: effectiveRadius, limitedBy: text.endIndex) ?? text.endIndex

        var collapsed = String()
        var pendingSpace = false
        for character in text[windowStart..<windowEnd] {
            if character.isWhitespace || character.isNewline {
                if !collapsed.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    collapsed.append(" ")
                    pendingSpace = false
                }
                collapsed.append(character)
            }
        }
        guard !collapsed.isEmpty else { return nil }

        let needsLeadingEllipsis = text[..<windowStart].contains { !$0.isWhitespace && !$0.isNewline }
        let needsTrailingEllipsis = text[windowEnd...].contains { !$0.isWhitespace && !$0.isNewline }

        if !needsLeadingEllipsis && !needsTrailingEllipsis {
            return collapsed
        }
        var result = String()
        result.reserveCapacity(collapsed.utf8.count + 6)
        if needsLeadingEllipsis { result.append("…") }
        result.append(collapsed)
        if needsTrailingEllipsis { result.append("…") }
        return result
    }

    // MARK: - Helpers

    private nonisolated static func truncateAtScalarBoundary(_ text: String, maxUTF8Bytes: Int) -> Substring {
        guard text.utf8.count > maxUTF8Bytes else { return text[...] }
        var total = 0
        var end = text.unicodeScalars.startIndex
        while end < text.unicodeScalars.endIndex {
            let nextCount = text.unicodeScalars[end].utf8.count
            if total + nextCount > maxUTF8Bytes { break }
            total += nextCount
            end = text.unicodeScalars.index(after: end)
        }
        return text[..<end]
    }

    private nonisolated static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2CEAF,
             0x3040...0x30FF,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private nonisolated static func isNonCJKAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        if value < 0x80 {
            return (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
        }
        return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    private nonisolated static func normalizeNonCJK(_ scalars: [UnicodeScalar], isASCII: Bool) -> String {
        if isASCII {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(scalars.count)
            for scalar in scalars {
                let v = UInt8(scalar.value)
                bytes.append((v >= 0x41 && v <= 0x5A) ? (v + 32) : v)
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        var raw = String()
        raw.unicodeScalars.reserveCapacity(scalars.count)
        raw.unicodeScalars.append(contentsOf: scalars)
        return raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private nonisolated static func scalarClass(_ scalar: UnicodeScalar, fallback: ScalarClass) -> ScalarClass {
        let value = scalar.value
        if value < 0x80 {
            if value >= 0x41 && value <= 0x5A { return .upper }
            if value >= 0x30 && value <= 0x39 { return .digit }
            return .lower
        }
        if scalar.properties.generalCategory == .nonspacingMark {
            return fallback
        }
        if scalar.properties.numericType != nil { return .digit }
        if scalar.properties.isUppercase { return .upper }
        return .lower
    }

    private nonisolated static func splitNonCJKSubwords(_ scalars: [UnicodeScalar]) -> [[UnicodeScalar]] {
        let count = scalars.count
        guard count > 1 else { return count == 1 ? [scalars] : [] }

        var classes: [ScalarClass] = []
        classes.reserveCapacity(count)
        var lastClass: ScalarClass = .lower
        for scalar in scalars {
            let current = scalarClass(scalar, fallback: lastClass)
            classes.append(current)
            lastClass = current
        }

        var parts: [[UnicodeScalar]] = []
        var start = 0
        for index in 1..<count {
            if scalars[index].properties.generalCategory == .nonspacingMark {
                continue
            }
            let prev = classes[index - 1]
            let curr = classes[index]
            let isLetterDigitBoundary = (prev == .digit) != (curr == .digit)
            let isLowerToUpper = prev == .lower && curr == .upper
            var isAcronymEnd = false
            if prev == .upper && curr == .upper {
                var nextIndex = index + 1
                while nextIndex < count && scalars[nextIndex].properties.generalCategory == .nonspacingMark {
                    nextIndex += 1
                }
                if nextIndex < count && classes[nextIndex] == .lower {
                    isAcronymEnd = true
                }
            }
            if isLetterDigitBoundary || isLowerToUpper || isAcronymEnd {
                parts.append(Array(scalars[start..<index]))
                start = index
            }
        }
        parts.append(Array(scalars[start..<count]))
        return parts
    }

    private nonisolated static func snippetQueryCandidates(from query: String) -> [String] {
        let bounded = truncateAtScalarBoundary(query, maxUTF8Bytes: maxQueryUTF8Bytes)
        var rawCandidates: [(term: String, order: Int)] = []
        var seenFolded = Set<String>()
        var orderCounter = 0

        func addCandidate(_ term: String) {
            guard !term.isEmpty else { return }
            let folded = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            guard !folded.isEmpty, seenFolded.insert(folded).inserted else { return }
            rawCandidates.append((term, orderCounter))
            orderCounter += 1
        }

        var cjkRun: [UnicodeScalar] = []
        var wordRun: [UnicodeScalar] = []

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            defer { cjkRun.removeAll(keepingCapacity: true) }
            var full = String()
            full.unicodeScalars.reserveCapacity(cjkRun.count)
            full.unicodeScalars.append(contentsOf: cjkRun)
            addCandidate(full)
            if cjkRun.count >= 2 {
                for index in 0..<(cjkRun.count - 1) {
                    var bigram = String()
                    bigram.unicodeScalars.reserveCapacity(2)
                    bigram.unicodeScalars.append(cjkRun[index])
                    bigram.unicodeScalars.append(cjkRun[index + 1])
                    addCandidate(bigram)
                }
            }
        }

        func flushWord() {
            guard !wordRun.isEmpty else { return }
            defer { wordRun.removeAll(keepingCapacity: true) }
            var full = String()
            full.unicodeScalars.reserveCapacity(wordRun.count)
            full.unicodeScalars.append(contentsOf: wordRun)
            addCandidate(full)
            let subwords = splitNonCJKSubwords(wordRun)
            if subwords.count > 1 {
                for subword in subwords {
                    var part = String()
                    part.unicodeScalars.reserveCapacity(subword.count)
                    part.unicodeScalars.append(contentsOf: subword)
                    addCandidate(part)
                }
            }
        }

        for scalar in bounded.unicodeScalars {
            if isCJKScalar(scalar) {
                flushWord()
                cjkRun.append(scalar)
            } else if isNonCJKAlphanumeric(scalar) {
                flushCJK()
                wordRun.append(scalar)
            } else if !wordRun.isEmpty, scalar.properties.generalCategory == .nonspacingMark {
                wordRun.append(scalar)
            } else {
                flushCJK()
                flushWord()
            }
        }
        flushCJK()
        flushWord()

        rawCandidates.sort { lhs, rhs in
            let lhsLen = lhs.term.count
            let rhsLen = rhs.term.count
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return lhs.order < rhs.order
        }
        return rawCandidates.map(\.term)
    }
}
