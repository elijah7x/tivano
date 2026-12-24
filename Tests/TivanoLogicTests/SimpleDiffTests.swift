import Foundation
import Testing

@Suite("SimpleDiff")
struct SimpleDiffTests {
    private enum DiffOp {
        case context(text: String, old: Int, new: Int)
        case deletion(text: String, old: Int)
        case addition(text: String, new: Int)

        nonisolated var oldNumber: Int? {
            switch self {
            case .context(_, let old, _): old
            case .deletion(_, let old): old
            case .addition: nil
            }
        }

        nonisolated var newNumber: Int? {
            switch self {
            case .context(_, _, let new): new
            case .addition(_, let new): new
            case .deletion: nil
            }
        }

        nonisolated var isChange: Bool {
            switch self {
            case .context: false
            case .deletion, .addition: true
            }
        }

        nonisolated var line: String {
            switch self {
            case .context(let text, _, _): " " + text
            case .deletion(let text, _): "-" + text
            case .addition(let text, _): "+" + text
            }
        }
    }

    /// Frozen copy of the original pre-optimization `SimpleDiff.unified` implementation.
    private enum ReferenceSimpleDiff {
        nonisolated static let diffLimit = 200_000
        private nonisolated static let contextLines = 3

        nonisolated static func unified(old: String, new: String) -> FileEdit.Stats {
            let oldLines = old.isEmpty ? [] : old.components(separatedBy: "\n")
            let newLines = new.isEmpty ? [] : new.components(separatedBy: "\n")

            guard old.utf8.count + new.utf8.count <= diffLimit else {
                var prefix = 0
                while prefix < oldLines.count, prefix < newLines.count, oldLines[prefix] == newLines[prefix] {
                    prefix += 1
                }
                var suffix = 0
                while suffix < oldLines.count - prefix, suffix < newLines.count - prefix,
                      oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
                    suffix += 1
                }
                return FileEdit.Stats(diff: nil, additions: newLines.count - prefix - suffix, deletions: oldLines.count - prefix - suffix)
            }

            var removed = Set<Int>()
            var inserted = Set<Int>()
            for change in newLines.difference(from: oldLines) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            guard !removed.isEmpty || !inserted.isEmpty else {
                return FileEdit.Stats(diff: nil, additions: 0, deletions: 0)
            }

            var ops: [DiffOp] = []
            ops.reserveCapacity(oldLines.count + newLines.count)
            var i = 0
            var j = 0
            while i < oldLines.count || j < newLines.count {
                if i < oldLines.count, removed.contains(i) {
                    ops.append(.deletion(text: oldLines[i], old: i + 1))
                    i += 1
                } else if j < newLines.count, inserted.contains(j) {
                    ops.append(.addition(text: newLines[j], new: j + 1))
                    j += 1
                } else if i < oldLines.count, j < newLines.count {
                    ops.append(.context(text: oldLines[i], old: i + 1, new: j + 1))
                    i += 1
                    j += 1
                } else {
                    break
                }
            }

            let changes = ops.indices.filter { ops[$0].isChange }
            var hunks: [String] = []
            var groupStart = changes[0]
            var groupEnd = changes[0]
            func appendHunk() {
                let start = max(0, groupStart - contextLines)
                let end = min(ops.count - 1, groupEnd + contextLines)
                let slice = ops[start...end]
                let oldStart = slice.compactMap(\.oldNumber).first ?? 0
                let newStart = slice.compactMap(\.newNumber).first ?? 0
                let oldCount = slice.count { $0.oldNumber != nil }
                let newCount = slice.count { $0.newNumber != nil }
                var lines = ["@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"]
                lines += slice.map(\.line)
                hunks.append(lines.joined(separator: "\n"))
            }
            for change in changes.dropFirst() {
                if change - groupEnd <= 2 * contextLines + 1 {
                    groupEnd = change
                } else {
                    appendHunk()
                    groupStart = change
                    groupEnd = change
                }
            }
            appendHunk()
            return FileEdit.Stats(diff: hunks.joined(separator: "\n"), additions: inserted.count, deletions: removed.count)
        }
    }

    /// Deliberately broken variant whose hunk header line numbers are shifted off by one.
    private enum BrokenOffByOneDiff {
        nonisolated static func unified(old: String, new: String, oldShift: Int, newShift: Int) -> FileEdit.Stats {
            var stats = SimpleDiff.unified(old: old, new: new)
            guard let diff = stats.diff else { return stats }
            let mutated = diff.components(separatedBy: "\n").map { line -> String in
                guard line.hasPrefix("@@ -"), line.hasSuffix(" @@") else { return line }
                let body = line.dropFirst(4).dropLast(3)
                let parts = body.split(separator: " ", omittingEmptySubsequences: false)
                let oldParts = parts[0].split(separator: ",", omittingEmptySubsequences: false)
                let newParts = parts[1].dropFirst().split(separator: ",", omittingEmptySubsequences: false)
                let oldStart = Int(oldParts[0])! + oldShift
                let oldCount = Int(oldParts[1])!
                let newStart = Int(newParts[0])! + newShift
                let newCount = Int(newParts[1])!
                return "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
            }
            stats.diff = mutated.joined(separator: "\n")
            return stats
        }
    }

    private struct CheckFailure: Error, CustomStringConvertible, Sendable {
        let description: String
        init(_ message: String) { description = message }
    }

    private struct HunkHeader {
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int
    }

    private struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { self.state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(_ upperBound: Int) -> Int {
            Int(next() % UInt64(upperBound))
        }
    }

    private static func requireCheck(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
        if !condition() { throw CheckFailure(message()) }
    }

    private static func parseHunkHeader(_ line: String) throws -> HunkHeader {
        guard line.hasPrefix("@@ -"), line.hasSuffix(" @@") else {
            throw CheckFailure("malformed hunk header: \(line.debugDescription)")
        }
        let body = line.dropFirst(4).dropLast(3)
        let parts = body.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].hasPrefix("+") else {
            throw CheckFailure("malformed hunk range: \(line.debugDescription)")
        }
        let oldParts = parts[0].split(separator: ",", omittingEmptySubsequences: false)
        let newParts = parts[1].dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard oldParts.count == 2, newParts.count == 2,
              let oldStart = Int(oldParts[0]),
              let oldCount = Int(oldParts[1]),
              let newStart = Int(newParts[0]),
              let newCount = Int(newParts[1]) else {
            throw CheckFailure("non-integer hunk header: \(line.debugDescription)")
        }
        return HunkHeader(oldStart: oldStart, oldCount: oldCount, newStart: newStart, newCount: newCount)
    }

    private static func applyUnifiedDiff(old: String, diff: String) throws -> (text: String, additions: Int, deletions: Int) {
        let oldLines = old.isEmpty ? [] : old.components(separatedBy: "\n")
        let diffLines = diff.components(separatedBy: "\n")
        try requireCheck(!diffLines.isEmpty && diffLines[0].hasPrefix("@@ "), "diff must start with a hunk header")

        var hunks: [(header: HunkHeader, body: ArraySlice<String>)] = []
        var idx = 0
        while idx < diffLines.count {
            let header = try parseHunkHeader(diffLines[idx])
            let bodyStart = idx + 1
            idx = bodyStart
            while idx < diffLines.count && !diffLines[idx].hasPrefix("@@ ") {
                idx += 1
            }
            hunks.append((header, diffLines[bodyStart..<idx]))
        }

        var result: [String] = []
        var oldCursor = 0
        var totalAdditions = 0
        var totalDeletions = 0
        var sawEmptyNewHunk = false

        for (hunkIndex, hunk) in hunks.enumerated() {
            let header = hunk.header
            let hunkOldIndex: Int
            if header.oldCount == 0 {
                try requireCheck(header.oldStart == 0, "hunk \(hunkIndex): empty old side must have start 0, got \(header.oldStart)")
                try requireCheck(oldLines.isEmpty, "hunk \(hunkIndex): oldCount == 0 on non-empty old")
                hunkOldIndex = 0
            } else {
                try requireCheck(header.oldStart >= 1, "hunk \(hunkIndex): non-empty old side must have start >= 1, got \(header.oldStart)")
                hunkOldIndex = header.oldStart - 1
            }
            try requireCheck(hunkOldIndex >= oldCursor, "hunk \(hunkIndex): oldStart \(header.oldStart) overlaps prior cursor \(oldCursor)")
            try requireCheck(hunkOldIndex <= oldLines.count, "hunk \(hunkIndex): oldStart \(header.oldStart) past end \(oldLines.count)")

            result.append(contentsOf: oldLines[oldCursor..<hunkOldIndex])
            oldCursor = hunkOldIndex

            if header.newCount == 0 {
                try requireCheck(header.newStart == 0, "hunk \(hunkIndex): empty new side must have start 0, got \(header.newStart)")
                try requireCheck(result.isEmpty, "hunk \(hunkIndex): newCount == 0 with non-empty prefix output")
                sawEmptyNewHunk = true
            } else {
                try requireCheck(header.newStart == result.count + 1, "hunk \(hunkIndex): expected newStart \(result.count + 1), got \(header.newStart)")
            }

            var seenOld = 0
            var seenNew = 0
            var hunkAdditions = 0
            var hunkDeletions = 0

            for line in hunk.body {
                guard let tag = line.first else {
                    throw CheckFailure("hunk \(hunkIndex): empty diff body line without prefix")
                }
                let payload = String(line.dropFirst())
                switch tag {
                case " ":
                    try requireCheck(oldCursor < oldLines.count, "hunk \(hunkIndex): context past end of old")
                    try requireCheck(oldLines[oldCursor] == payload, "hunk \(hunkIndex): context mismatch at old line \(oldCursor + 1): expected \(oldLines[oldCursor].debugDescription), got \(payload.debugDescription)")
                    result.append(oldLines[oldCursor])
                    oldCursor += 1
                    seenOld += 1
                    seenNew += 1
                case "-":
                    try requireCheck(oldCursor < oldLines.count, "hunk \(hunkIndex): deletion past end of old")
                    try requireCheck(oldLines[oldCursor] == payload, "hunk \(hunkIndex): deletion mismatch at old line \(oldCursor + 1): expected \(oldLines[oldCursor].debugDescription), got \(payload.debugDescription)")
                    oldCursor += 1
                    seenOld += 1
                    hunkDeletions += 1
                case "+":
                    result.append(payload)
                    seenNew += 1
                    hunkAdditions += 1
                default:
                    throw CheckFailure("hunk \(hunkIndex): unexpected diff prefix \(String(tag).debugDescription)")
                }
            }

            try requireCheck(seenOld == header.oldCount, "hunk \(hunkIndex): oldCount mismatch (header \(header.oldCount), body \(seenOld))")
            try requireCheck(seenNew == header.newCount, "hunk \(hunkIndex): newCount mismatch (header \(header.newCount), body \(seenNew))")
            try requireCheck(hunkAdditions > 0 || hunkDeletions > 0, "hunk \(hunkIndex): hunk contains no changes")
            totalAdditions += hunkAdditions
            totalDeletions += hunkDeletions
        }

        result.append(contentsOf: oldLines[oldCursor..<oldLines.count])
        if sawEmptyNewHunk {
            try requireCheck(result.isEmpty, "empty new side hunk left trailing lines")
        }
        return (result.isEmpty ? "" : result.joined(separator: "\n"), totalAdditions, totalDeletions)
    }

    private static func verify(
        old: String,
        new: String,
        actual: FileEdit.Stats,
        expected: FileEdit.Stats,
        requireByteEqual: Bool,
        label: String
    ) throws {
        try requireCheck(
            actual.additions == expected.additions && actual.deletions == expected.deletions,
            "\(label): count mismatch: actual (+\(actual.additions) -\(actual.deletions)) != reference (+\(expected.additions) -\(expected.deletions))"
        )
        try requireCheck(
            (actual.diff == nil) == (expected.diff == nil),
            "\(label): diff nil mismatch: actual \(actual.diff == nil) != reference \(expected.diff == nil)"
        )
        if requireByteEqual {
            try requireCheck(
                actual.diff == expected.diff && actual.additions == expected.additions && actual.deletions == expected.deletions,
                "\(label): output differs from reference.\nActual:\n\(actual.diff ?? "<nil>")\nReference:\n\(expected.diff ?? "<nil>")"
            )
        }
        if let diff = actual.diff {
            let applied = try applyUnifiedDiff(old: old, diff: diff)
            try requireCheck(
                applied.text == new,
                "\(label): applied diff does not reconstruct new"
            )
            try requireCheck(
                applied.additions == actual.additions && applied.deletions == actual.deletions,
                "\(label): applied counts (+\(applied.additions) -\(applied.deletions)) != reported (+\(actual.additions) -\(actual.deletions))"
            )
        } else if old.utf8.count + new.utf8.count <= SimpleDiff.diffLimit {
            try requireCheck(old == new, "\(label): nil diff for non-identical inputs under diffLimit")
        }
    }

    @Test("All 32 exact fixed cases match reference and reconstruct new text")
    func exactFixedCases() throws {
        let exactCases: [(String, String, String)] = [
            ("both empty", "", ""),
            ("identical single line", "hello", "hello"),
            ("identical multi-line", "a\nb\nc\n", "a\nb\nc\n"),
            ("identical CRLF", "a\r\nb\r\n", "a\r\nb\r\n"),
            ("empty to single line", "", "hello"),
            ("empty to multi-line", "", "a\nb\nc"),
            ("empty to trailing newline", "", "a\nb\n"),
            ("empty to single newline", "", "\n"),
            ("empty to CRLF", "", "a\r\nb\r\n"),
            ("single line to empty", "hello", ""),
            ("multi-line to empty", "a\nb\nc", ""),
            ("trailing newline to empty", "a\nb\n", ""),
            ("single newline to empty", "\n", ""),
            ("CRLF to empty", "a\r\nb\r\n", ""),
            ("add trailing newline single", "a", "a\n"),
            ("remove trailing newline single", "a\n", "a"),
            ("add trailing newline multi", "a\nb\nc", "a\nb\nc\n"),
            ("remove trailing newline multi", "a\nb\nc\n", "a\nb\nc"),
            ("add leading newline", "a", "\na"),
            ("remove leading newline", "\na", "a"),
            ("CRLF to LF", "a\r\nb\r\nc\r\n", "a\nb\nc\n"),
            ("LF to CRLF", "a\nb\nc\n", "a\r\nb\r\nc\r\n"),
            ("CRLF edit middle", "h1\r\nh2\r\nh3\r\nh4\r\nold\r\nt1\r\nt2\r\nt3\r\nt4\r\n", "h1\r\nh2\r\nh3\r\nh4\r\nnew\r\nt1\r\nt2\r\nt3\r\nt4\r\n"),
            ("pure insert at start", "a\nb\nc\nd\ne", "x\ny\na\nb\nc\nd\ne"),
            ("pure insert at end", "a\nb\nc\nd\ne", "a\nb\nc\nd\ne\nx\ny"),
            ("pure insert in middle", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8", "l1\nl2\nl3\nl4\nins1\nins2\nl5\nl6\nl7\nl8"),
            ("pure delete at start", "x\ny\na\nb\nc\nd\ne", "a\nb\nc\nd\ne"),
            ("pure delete at end", "a\nb\nc\nd\ne\nx\ny", "a\nb\nc\nd\ne"),
            ("pure delete in middle", "l1\nl2\nl3\nl4\ndel1\ndel2\nl5\nl6\nl7\nl8", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8"),
            ("full rewrite single", "old", "new"),
            ("full rewrite multi", "a\nb\nc", "x\ny\nz\nw"),
            ("unicode and emoji", "你好\n🚀\n世界\n", "你好\n✨\n世界\n"),
        ]

        #expect(exactCases.count == 32)
        for (name, old, new) in exactCases {
            let actual = SimpleDiff.unified(old: old, new: new)
            let expected = ReferenceSimpleDiff.unified(old: old, new: new)
            try Self.verify(old: old, new: new, actual: actual, expected: expected, requireByteEqual: true, label: "fixed[\(name)]")
        }
    }

    @Test("Explicit empty-old and empty-new hunk headers")
    func explicitEmptySideHeaders() {
        let added = SimpleDiff.unified(old: "", new: "first\nsecond")
        #expect(added.diff == "@@ -0,0 +1,2 @@\n+first\n+second", "empty old header mismatch: \(added.diff ?? "<nil>")")
        let deleted = SimpleDiff.unified(old: "first\nsecond", new: "")
        #expect(deleted.diff == "@@ -1,2 +0,0 @@\n-first\n-second", "empty new header mismatch: \(deleted.diff ?? "<nil>")")
    }

    @Test("Hunk merging boundaries across gaps 1 through 10")
    func hunkMergingGapBoundaries() throws {
        for gap in 1...10 {
            var oldLines: [String] = ["p0", "p1", "p2", "p3", "editA_old"]
            var newLines: [String] = ["p0", "p1", "p2", "p3", "editA_new"]
            for g in 0..<gap {
                oldLines.append("mid_\(g)")
                newLines.append("mid_\(g)")
            }
            oldLines += ["editB_old", "s0", "s1", "s2", "s3"]
            newLines += ["editB_new", "s0", "s1", "s2", "s3"]
            let old = oldLines.joined(separator: "\n")
            let new = newLines.joined(separator: "\n")
            let actual = SimpleDiff.unified(old: old, new: new)
            let expected = ReferenceSimpleDiff.unified(old: old, new: new)
            try Self.verify(old: old, new: new, actual: actual, expected: expected, requireByteEqual: true, label: "hunk-gap[\(gap)]")
            let hunkCount = (actual.diff ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("@@ ") }.count
            let expectedHunks = gap <= 6 ? 1 : 2
            #expect(hunkCount == expectedHunks, "hunk-gap[\(gap)]: expected \(expectedHunks) hunks, got \(hunkCount)")
        }
    }

    @Test("200 KB UTF-8 diffLimit boundary cases")
    func diffLimitBoundaries() throws {
        let atLimitNew = String(repeating: "a", count: SimpleDiff.diffLimit)
        let atLimitActual = SimpleDiff.unified(old: "", new: atLimitNew)
        let atLimitExpected = ReferenceSimpleDiff.unified(old: "", new: atLimitNew)
        #expect(atLimitActual.diff != nil, "at diffLimit should still produce diff")
        try Self.verify(old: "", new: atLimitNew, actual: atLimitActual, expected: atLimitExpected, requireByteEqual: true, label: "diffLimit[exact]")

        let overLimitNew = String(repeating: "a", count: SimpleDiff.diffLimit + 1)
        let overLimitActual = SimpleDiff.unified(old: "", new: overLimitNew)
        let overLimitExpected = ReferenceSimpleDiff.unified(old: "", new: overLimitNew)
        #expect(overLimitActual.diff == nil, "over diffLimit must drop diff")
        try Self.verify(old: "", new: overLimitNew, actual: overLimitActual, expected: overLimitExpected, requireByteEqual: true, label: "diffLimit[over-empty-old]")

        let overLimitOld = SimpleDiff.unified(old: overLimitNew, new: "")
        let overLimitOldExpected = ReferenceSimpleDiff.unified(old: overLimitNew, new: "")
        #expect(overLimitOld.diff == nil, "over diffLimit empty new must drop diff")
        try Self.verify(old: overLimitNew, new: "", actual: overLimitOld, expected: overLimitOldExpected, requireByteEqual: true, label: "diffLimit[over-empty-new]")

        let overChunk = String(repeating: "line-content-0123456789\n", count: 5_000)
        let overA = "head\n" + overChunk + "mid-old\n" + "tail"
        let overB = "head\n" + overChunk + "mid-new-1\nmid-new-2\n" + "tail"
        let overBothActual = SimpleDiff.unified(old: overA, new: overB)
        let overBothExpected = ReferenceSimpleDiff.unified(old: overA, new: overB)
        #expect(overBothActual.diff == nil && overBothActual.additions == 2 && overBothActual.deletions == 1, "over diffLimit head/tail counts wrong")
        try Self.verify(old: overA, new: overB, actual: overBothActual, expected: overBothExpected, requireByteEqual: true, label: "diffLimit[over-both]")

        let overIdentical = SimpleDiff.unified(old: overA, new: overA)
        #expect(overIdentical.diff == nil && overIdentical.additions == 0 && overIdentical.deletions == 0, "over diffLimit identical must be zero counts")
    }

    @Test("2,000 seeded random edits with few repeated lines")
    func randomFewRepeats() throws {
        let count = 2_000
        var rng = SplitMix64(seed: 0x51A9_1ED1_FF00_0001)
        var nextLineID = 0
        func uniqueLine(_ crlf: Bool) -> String {
            nextLineID += 1
            return crlf ? "u\(nextLineID)\r" : "u\(nextLineID)"
        }

        for trial in 0..<count {
            let crlf = rng.nextInt(5) == 0
            let baseLen = rng.nextInt(65)
            var oldLines: [String] = []
            oldLines.reserveCapacity(baseLen)
            for _ in 0..<baseLen {
                oldLines.append(uniqueLine(crlf))
            }
            if baseLen > 0 && rng.nextInt(3) == 0 {
                oldLines.append("")
            }

            var newLines = oldLines
            let mode = rng.nextInt(12)
            if mode == 0 {
                newLines = []
            } else if mode == 1 {
                // Keep identical.
            } else if mode == 2 {
                // Full rewrite with fresh unique lines.
                let n = rng.nextInt(40)
                newLines = (0..<n).map { _ in uniqueLine(crlf) }
            } else {
                let ops = 1 + rng.nextInt(6)
                for _ in 0..<ops {
                    let kind = rng.nextInt(4)
                    if kind == 0 || newLines.isEmpty {
                        let pos = rng.nextInt(newLines.count + 1)
                        let span = 1 + rng.nextInt(4)
                        let inserted = (0..<span).map { _ in uniqueLine(crlf) }
                        newLines.insert(contentsOf: inserted, at: pos)
                    } else if kind == 1 {
                        let pos = rng.nextInt(newLines.count)
                        let span = min(1 + rng.nextInt(4), newLines.count - pos)
                        newLines.removeSubrange(pos..<(pos + span))
                    } else if kind == 2 {
                        let pos = rng.nextInt(newLines.count)
                        let span = min(1 + rng.nextInt(3), newLines.count - pos)
                        let replCount = 1 + rng.nextInt(3)
                        let replacement = (0..<replCount).map { _ in uniqueLine(crlf) }
                        newLines.replaceSubrange(pos..<(pos + span), with: replacement)
                    } else {
                        // Toggle trailing empty element (trailing newline difference).
                        if newLines.last == "" {
                            newLines.removeLast()
                        } else {
                            newLines.append("")
                        }
                    }
                }
            }

            let old = oldLines.isEmpty ? "" : oldLines.joined(separator: "\n")
            let new = newLines.isEmpty ? "" : newLines.joined(separator: "\n")
            let oldSplit = old.isEmpty ? [] : old.components(separatedBy: "\n")
            let newSplit = new.isEmpty ? [] : new.components(separatedBy: "\n")
            let unambiguous = Set(oldSplit).count == oldSplit.count && Set(newSplit).count == newSplit.count

            let actual = SimpleDiff.unified(old: old, new: new)
            let expected = ReferenceSimpleDiff.unified(old: old, new: new)
            try Self.verify(
                old: old,
                new: new,
                actual: actual,
                expected: expected,
                requireByteEqual: unambiguous,
                label: "random-few-repeats[\(trial)]"
            )
        }
    }

    @Test("1,000 seeded random edits with many repeated lines")
    func randomManyRepeats() throws {
        let count = 1_000
        var rng = SplitMix64(seed: 0x51A9_1ED1_FF00_0002)
        let alphabet = ["a", "b", "c", "", "a\r"]

        for trial in 0..<count {
            let oldLen = rng.nextInt(55)
            var oldLines = (0..<oldLen).map { _ in alphabet[rng.nextInt(alphabet.count)] }
            var newLines = oldLines

            let mode = rng.nextInt(8)
            if mode == 0 {
                newLines = []
            } else if mode == 1 {
                let newLen = rng.nextInt(55)
                newLines = (0..<newLen).map { _ in alphabet[rng.nextInt(alphabet.count)] }
            } else {
                let ops = 1 + rng.nextInt(6)
                for _ in 0..<ops {
                    let kind = rng.nextInt(3)
                    if kind == 0 || newLines.isEmpty {
                        let pos = rng.nextInt(newLines.count + 1)
                        let span = 1 + rng.nextInt(4)
                        let inserted = (0..<span).map { _ in alphabet[rng.nextInt(alphabet.count)] }
                        newLines.insert(contentsOf: inserted, at: pos)
                    } else if kind == 1 {
                        let pos = rng.nextInt(newLines.count)
                        let span = min(1 + rng.nextInt(4), newLines.count - pos)
                        newLines.removeSubrange(pos..<(pos + span))
                    } else {
                        let pos = rng.nextInt(newLines.count)
                        newLines[pos] = alphabet[rng.nextInt(alphabet.count)]
                    }
                }
            }
            if oldLines.count == 1 && oldLines[0].isEmpty { oldLines = ["", ""] }
            if newLines.count == 1 && newLines[0].isEmpty { newLines = ["", ""] }

            let old = oldLines.isEmpty ? "" : oldLines.joined(separator: "\n")
            let new = newLines.isEmpty ? "" : newLines.joined(separator: "\n")

            let actual = SimpleDiff.unified(old: old, new: new)
            let expected = ReferenceSimpleDiff.unified(old: old, new: new)
            try Self.verify(
                old: old,
                new: new,
                actual: actual,
                expected: expected,
                requireByteEqual: false,
                label: "random-many-repeats[\(trial)]"
            )
        }
    }

    @Test("Negative controls catch off-by-one hunk header line numbers")
    func negativeControlsCatchOffByOne() {
        let old = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8"
        let new = "l1\nl2\nl3\nl4\nchanged\nl6\nl7\nl8"
        let expected = ReferenceSimpleDiff.unified(old: old, new: new)

        let brokenOld = BrokenOffByOneDiff.unified(old: old, new: new, oldShift: 1, newShift: 0)
        #expect(throws: CheckFailure.self, "negative control failed: verifier did not catch oldStart off-by-one") {
            try Self.verify(old: old, new: new, actual: brokenOld, expected: expected, requireByteEqual: false, label: "negative-old-shift")
        }

        let brokenNew = BrokenOffByOneDiff.unified(old: old, new: new, oldShift: 0, newShift: 1)
        #expect(throws: CheckFailure.self, "negative control failed: verifier did not catch newStart off-by-one") {
            try Self.verify(old: old, new: new, actual: brokenNew, expected: expected, requireByteEqual: false, label: "negative-new-shift")
        }
    }

    @Test("SimpleDiff.unified runs nonisolated off the main actor")
    func offMainActorExecution() async throws {
        let source = try RepositorySource.read("Tivano/Core/Support/Text.swift")
        let simpleDiffBlock = try #require(
            RepositorySource.extractBracedBlock(in: source, marker: "enum SimpleDiff {"),
            "Tivano/Core/Support/Text.swift: missing unique 'enum SimpleDiff {'"
        )
        #expect(
            simpleDiffBlock.contains("nonisolated static func unified("),
            "Tivano/Core/Support/Text.swift: SimpleDiff.unified must be declared nonisolated"
        )
        let old = (1...100).map { "line \($0)" }.joined(separator: "\n")
        let new = (1...100).map { $0 == 50 ? "line 50 edited" : "line \($0)" }.joined(separator: "\n")
        let stats = await Task.detached(priority: .userInitiated) {
            SimpleDiff.unified(old: old, new: new)
        }.value
        let expected = ReferenceSimpleDiff.unified(old: old, new: new)
        try Self.verify(old: old, new: new, actual: stats, expected: expected, requireByteEqual: true, label: "off-main-actor")
    }
}
