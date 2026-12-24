#!/usr/bin/env python3
"""Offline checks for SimpleDiff.unified correctness, equivalence, and off-main safety.

Extracts `SimpleDiff` and `DiffOp` verbatim from `Tivano/Core/Support/Text.swift`
(failing loudly when markers are missing), compiles them with `xcrun swiftc -O`
(Swift 6, macOS 15) alongside a frozen copy of the pre-optimization algorithm and
a unified-diff applier, and verifies:

1. Fixed edge cases: both empty, identical texts, empty old / empty new (header
   start 0, count 0), trailing newline differences, CRLF and mixed CRLF/LF,
   pure middle insertion/deletion, hunk-merging boundaries, and the 200 KB UTF-8
   diffLimit cutoff.
2. 2000 seeded random edits with few/no repeated lines (byte-for-byte equal to
   the frozen reference where unambiguous, counts equal, and hunk application
   reconstructs `new`).
3. 1000 seeded random edits with many repeated lines (counts equal to the frozen
   reference, and hunk application reconstructs `new`).
4. `SimpleDiff.unified` is `nonisolated` and callable from a detached task.
5. Negative control: a deliberately broken variant with line numbers off by one
   is caught by the verifier.

Python 3.9 compatible. Offline only; touches no network, Keychain, or user data.
"""
from __future__ import annotations

import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

if sys.flags.optimize:
    raise SystemExit("run without -O or PYTHONOPTIMIZE; assertions must remain enabled")

ROOT = Path(os.environ.get("TIVANO_CHECK_ROOT") or Path(__file__).resolve().parents[1]).resolve()
TEXT_SOURCE = ROOT / "Tivano/Core/Support/Text.swift"

SIMPLE_DIFF_MARKER = "enum SimpleDiff {"
DIFF_OP_MARKER = "private enum DiffOp {"


def extract_unique_block(source: str, marker: str, label: str, failures: list[str]) -> str | None:
    count = source.count(marker)
    if count != 1:
        failures.append(f"{label}: expected marker {marker!r} once, found {count}")
        return None
    pos = source.find(marker)
    start = source.rfind("\n", 0, pos) + 1
    opening = source.find("{", pos)
    if opening < 0:
        failures.append(f"{label}: missing opening brace for {marker!r}")
        return None

    depth = 0
    in_string: str | None = None
    in_line_comment = False
    block_comment_depth = 0
    interp_stack: list[list[object]] = []
    index = opening
    length = len(source)

    while index < length:
        ch = source[index]
        nxt = source[index + 1] if index + 1 < length else ""
        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
            index += 1
            continue
        if block_comment_depth > 0:
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                index += 2
                continue
            if ch == "*" and nxt == "/":
                block_comment_depth -= 1
                index += 2
                continue
            index += 1
            continue
        if in_string is not None:
            if in_string == "multi" and source[index:index + 3] == '"""':
                in_string = None
                index += 3
                continue
            if in_string == "single" and ch == '"':
                in_string = None
                index += 1
                continue
            if ch == "\\" and index + 1 < length:
                if nxt == "(":
                    interp_stack.append([in_string, 1])
                    in_string = None
                    index += 2
                    continue
                index += 2
                continue
            if in_string == "single" and ch == "\n":
                in_string = None
            index += 1
            continue

        if ch == "/" and nxt == "/":
            in_line_comment = True
            index += 2
            continue
        if ch == "/" and nxt == "*":
            block_comment_depth = 1
            index += 2
            continue
        if source[index:index + 3] == '"""':
            in_string = "multi"
            index += 3
            continue
        if ch == '"':
            in_string = "single"
            index += 1
            continue
        if interp_stack:
            if ch == "(":
                interp_stack[-1][1] = int(interp_stack[-1][1]) + 1
            elif ch == ")":
                interp_stack[-1][1] = int(interp_stack[-1][1]) - 1
                if interp_stack[-1][1] == 0:
                    in_string = str(interp_stack.pop()[0])
            index += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
        index += 1

    failures.append(f"{label}: unterminated block for {marker!r}")
    return None


HARNESS_PREFIX = r'''import Foundation

struct FileEdit: Codable, Hashable, Sendable {
    struct Stats: Equatable, Sendable {
        var diff: String?
        var additions: Int
        var deletions: Int
    }

    var path: String
    var diff: String?
    var additions = 0
    var deletions = 0
}
'''

HARNESS_SUFFIX = r'''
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

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() { throw CheckFailure(message()) }
}

private struct HunkHeader {
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
}

private func parseHunkHeader(_ line: String) throws -> HunkHeader {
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

private func applyUnifiedDiff(old: String, diff: String) throws -> (text: String, additions: Int, deletions: Int) {
    let oldLines = old.isEmpty ? [] : old.components(separatedBy: "\n")
    let diffLines = diff.components(separatedBy: "\n")
    try require(!diffLines.isEmpty && diffLines[0].hasPrefix("@@ "), "diff must start with a hunk header")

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
            try require(header.oldStart == 0, "hunk \(hunkIndex): empty old side must have start 0, got \(header.oldStart)")
            try require(oldLines.isEmpty, "hunk \(hunkIndex): oldCount == 0 on non-empty old")
            hunkOldIndex = 0
        } else {
            try require(header.oldStart >= 1, "hunk \(hunkIndex): non-empty old side must have start >= 1, got \(header.oldStart)")
            hunkOldIndex = header.oldStart - 1
        }
        try require(hunkOldIndex >= oldCursor, "hunk \(hunkIndex): oldStart \(header.oldStart) overlaps prior cursor \(oldCursor)")
        try require(hunkOldIndex <= oldLines.count, "hunk \(hunkIndex): oldStart \(header.oldStart) past end \(oldLines.count)")

        result.append(contentsOf: oldLines[oldCursor..<hunkOldIndex])
        oldCursor = hunkOldIndex

        if header.newCount == 0 {
            try require(header.newStart == 0, "hunk \(hunkIndex): empty new side must have start 0, got \(header.newStart)")
            try require(result.isEmpty, "hunk \(hunkIndex): newCount == 0 with non-empty prefix output")
            sawEmptyNewHunk = true
        } else {
            try require(header.newStart == result.count + 1, "hunk \(hunkIndex): expected newStart \(result.count + 1), got \(header.newStart)")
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
                try require(oldCursor < oldLines.count, "hunk \(hunkIndex): context past end of old")
                try require(oldLines[oldCursor] == payload, "hunk \(hunkIndex): context mismatch at old line \(oldCursor + 1): expected \(oldLines[oldCursor].debugDescription), got \(payload.debugDescription)")
                result.append(oldLines[oldCursor])
                oldCursor += 1
                seenOld += 1
                seenNew += 1
            case "-":
                try require(oldCursor < oldLines.count, "hunk \(hunkIndex): deletion past end of old")
                try require(oldLines[oldCursor] == payload, "hunk \(hunkIndex): deletion mismatch at old line \(oldCursor + 1): expected \(oldLines[oldCursor].debugDescription), got \(payload.debugDescription)")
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

        try require(seenOld == header.oldCount, "hunk \(hunkIndex): oldCount mismatch (header \(header.oldCount), body \(seenOld))")
        try require(seenNew == header.newCount, "hunk \(hunkIndex): newCount mismatch (header \(header.newCount), body \(seenNew))")
        try require(hunkAdditions > 0 || hunkDeletions > 0, "hunk \(hunkIndex): hunk contains no changes")
        totalAdditions += hunkAdditions
        totalDeletions += hunkDeletions
    }

    result.append(contentsOf: oldLines[oldCursor..<oldLines.count])
    if sawEmptyNewHunk {
        try require(result.isEmpty, "empty new side hunk left trailing lines")
    }
    return (result.isEmpty ? "" : result.joined(separator: "\n"), totalAdditions, totalDeletions)
}

private func verify(
    old: String,
    new: String,
    actual: FileEdit.Stats,
    expected: FileEdit.Stats,
    requireByteEqual: Bool,
    label: String
) throws {
    try require(
        actual.additions == expected.additions && actual.deletions == expected.deletions,
        "\(label): count mismatch: actual (+\(actual.additions) -\(actual.deletions)) != reference (+\(expected.additions) -\(expected.deletions))"
    )
    try require(
        (actual.diff == nil) == (expected.diff == nil),
        "\(label): diff nil mismatch: actual \(actual.diff == nil) != reference \(expected.diff == nil)"
    )
    if requireByteEqual {
        try require(
            actual == expected,
            "\(label): output differs from reference.\nActual:\n\(actual.diff ?? "<nil>")\nReference:\n\(expected.diff ?? "<nil>")"
        )
    }
    if let diff = actual.diff {
        let applied = try applyUnifiedDiff(old: old, diff: diff)
        try require(
            applied.text == new,
            "\(label): applied diff does not reconstruct new"
        )
        try require(
            applied.additions == actual.additions && applied.deletions == actual.deletions,
            "\(label): applied counts (+\(applied.additions) -\(applied.deletions)) != reported (+\(actual.additions) -\(actual.deletions))"
        )
    } else if old.utf8.count + new.utf8.count <= SimpleDiff.diffLimit {
        try require(old == new, "\(label): nil diff for non-identical inputs under diffLimit")
    }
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

private func runFixedCases() throws {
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

    for (name, old, new) in exactCases {
        let actual = SimpleDiff.unified(old: old, new: new)
        let expected = ReferenceSimpleDiff.unified(old: old, new: new)
        try verify(old: old, new: new, actual: actual, expected: expected, requireByteEqual: true, label: "fixed[\(name)]")
    }

    // Explicit header checks for empty sides (start 0, count 0).
    let added = SimpleDiff.unified(old: "", new: "first\nsecond")
    try require(added.diff == "@@ -0,0 +1,2 @@\n+first\n+second", "empty old header mismatch: \(added.diff ?? "<nil>")")
    let deleted = SimpleDiff.unified(old: "first\nsecond", new: "")
    try require(deleted.diff == "@@ -1,2 +0,0 @@\n-first\n-second", "empty new header mismatch: \(deleted.diff ?? "<nil>")")

    // Hunk merging boundaries: 5, 6 (merge) vs 7, 8, 9 (separate) unchanged lines between edits.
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
        try verify(old: old, new: new, actual: actual, expected: expected, requireByteEqual: true, label: "hunk-gap[\(gap)]")
        let hunkCount = (actual.diff ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("@@ ") }.count
        let expectedHunks = gap <= 6 ? 1 : 2
        try require(hunkCount == expectedHunks, "hunk-gap[\(gap)]: expected \(expectedHunks) hunks, got \(hunkCount)")
    }

    // 200 KB UTF-8 diffLimit boundary cases.
    let atLimitNew = String(repeating: "a", count: SimpleDiff.diffLimit)
    let atLimitActual = SimpleDiff.unified(old: "", new: atLimitNew)
    let atLimitExpected = ReferenceSimpleDiff.unified(old: "", new: atLimitNew)
    try require(atLimitActual.diff != nil, "at diffLimit should still produce diff")
    try verify(old: "", new: atLimitNew, actual: atLimitActual, expected: atLimitExpected, requireByteEqual: true, label: "diffLimit[exact]")

    let overLimitNew = String(repeating: "a", count: SimpleDiff.diffLimit + 1)
    let overLimitActual = SimpleDiff.unified(old: "", new: overLimitNew)
    let overLimitExpected = ReferenceSimpleDiff.unified(old: "", new: overLimitNew)
    try require(overLimitActual.diff == nil, "over diffLimit must drop diff")
    try verify(old: "", new: overLimitNew, actual: overLimitActual, expected: overLimitExpected, requireByteEqual: true, label: "diffLimit[over-empty-old]")

    let overLimitOld = SimpleDiff.unified(old: overLimitNew, new: "")
    let overLimitOldExpected = ReferenceSimpleDiff.unified(old: overLimitNew, new: "")
    try require(overLimitOld.diff == nil, "over diffLimit empty new must drop diff")
    try verify(old: overLimitNew, new: "", actual: overLimitOld, expected: overLimitOldExpected, requireByteEqual: true, label: "diffLimit[over-empty-new]")

    let overChunk = String(repeating: "line-content-0123456789\n", count: 5_000)
    let overA = "head\n" + overChunk + "mid-old\n" + "tail"
    let overB = "head\n" + overChunk + "mid-new-1\nmid-new-2\n" + "tail"
    let overBothActual = SimpleDiff.unified(old: overA, new: overB)
    let overBothExpected = ReferenceSimpleDiff.unified(old: overA, new: overB)
    try require(overBothActual.diff == nil && overBothActual.additions == 2 && overBothActual.deletions == 1, "over diffLimit head/tail counts wrong")
    try verify(old: overA, new: overB, actual: overBothActual, expected: overBothExpected, requireByteEqual: true, label: "diffLimit[over-both]")

    let overIdentical = SimpleDiff.unified(old: overA, new: overA)
    try require(overIdentical == FileEdit.Stats(diff: nil, additions: 0, deletions: 0), "over diffLimit identical must be zero counts")

    print("PASS fixed cases (\(exactCases.count) core + 10 hunk-gap + 5 diffLimit cases)")
}

private func runRandomFewRepeats(count: Int) throws {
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
        try verify(
            old: old,
            new: new,
            actual: actual,
            expected: expected,
            requireByteEqual: unambiguous,
            label: "random-few-repeats[\(trial)]"
        )
    }
    print("PASS \(count) seeded random edits with few repeated lines")
}

private func runRandomManyRepeats(count: Int) throws {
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
        try verify(
            old: old,
            new: new,
            actual: actual,
            expected: expected,
            requireByteEqual: false,
            label: "random-many-repeats[\(trial)]"
        )
    }
    print("PASS \(count) seeded random edits with many repeated lines")
}

private func runNegativeControls() throws {
    let old = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8"
    let new = "l1\nl2\nl3\nl4\nchanged\nl6\nl7\nl8"
    let expected = ReferenceSimpleDiff.unified(old: old, new: new)

    let brokenOld = BrokenOffByOneDiff.unified(old: old, new: new, oldShift: 1, newShift: 0)
    var caughtOld = false
    do {
        try verify(old: old, new: new, actual: brokenOld, expected: expected, requireByteEqual: false, label: "negative-old-shift")
    } catch is CheckFailure {
        caughtOld = true
    }
    try require(caughtOld, "negative control failed: verifier did not catch oldStart off-by-one")

    let brokenNew = BrokenOffByOneDiff.unified(old: old, new: new, oldShift: 0, newShift: 1)
    var caughtNew = false
    do {
        try verify(old: old, new: new, actual: brokenNew, expected: expected, requireByteEqual: false, label: "negative-new-shift")
    } catch is CheckFailure {
        caughtNew = true
    }
    try require(caughtNew, "negative control failed: verifier did not catch newStart off-by-one")

    print("PASS negative controls caught off-by-one line numbers")
}

private func runOffMainActorCheck() async throws {
    let old = (1...100).map { "line \($0)" }.joined(separator: "\n")
    let new = (1...100).map { $0 == 50 ? "line 50 edited" : "line \($0)" }.joined(separator: "\n")
    let stats = await Task.detached(priority: .userInitiated) {
        SimpleDiff.unified(old: old, new: new)
    }.value
    let expected = ReferenceSimpleDiff.unified(old: old, new: new)
    try verify(old: old, new: new, actual: stats, expected: expected, requireByteEqual: true, label: "off-main-actor")
    print("PASS SimpleDiff.unified runs nonisolated in Task.detached")
}

@main
struct SimpleDiffChecksMain {
    static func main() async {
        do {
            try runFixedCases()
            try runRandomFewRepeats(count: 2000)
            try runRandomManyRepeats(count: 1000)
            try runNegativeControls()
            try await runOffMainActorCheck()
            print("OK: simple_diff_checks passed")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
'''


def run_swift_checks(swift_source: str, failures: list[str]) -> None:
    try:
        swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, timeout=30).strip()
        sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=30).strip()
    except (OSError, subprocess.SubprocessError) as error:
        failures.append(f"could not locate swiftc / macOS SDK via xcrun: {error}")
        return

    arch = platform.machine().strip()
    with tempfile.TemporaryDirectory(prefix="tivano-simple-diff-checks-") as temp:
        directory = Path(temp)
        source_path = directory / "SimpleDiffChecks.swift"
        binary_path = directory / "simple-diff-checks"
        module_cache = directory / "ModuleCache"

        source_path.write_text(swift_source, encoding="utf-8")

        compile_cmd = [
            swiftc,
            "-O",
            "-parse-as-library",
            "-swift-version", "6",
            "-sdk", sdk,
            "-target", f"{arch}-apple-macosx15.0",
            "-module-cache-path", str(module_cache),
            "-j", "4",
            str(source_path),
            "-o", str(binary_path),
        ]
        try:
            compiled = subprocess.run(
                compile_cmd,
                cwd=directory,
                capture_output=True,
                text=True,
                timeout=120,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f"failed to invoke swiftc: {error}")
            return
        if compiled.returncode != 0:
            detail = (compiled.stderr or compiled.stdout).strip()
            failures.append(f"swiftc failed (exit {compiled.returncode}):\n{detail}")
            return

        try:
            ran = subprocess.run(
                [str(binary_path)],
                cwd=directory,
                capture_output=True,
                text=True,
                timeout=60,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            failures.append(f"failed to execute simple-diff-checks: {error}")
            return
        if ran.stdout:
            print(ran.stdout, end="")
        if ran.stderr:
            print(ran.stderr, end="", file=sys.stderr)
        if ran.returncode != 0:
            failures.append(f"simple-diff-checks exited with status {ran.returncode}")


def main() -> int:
    failures: list[str] = []
    if not TEXT_SOURCE.is_file():
        print(f"FAIL: missing required source file: {TEXT_SOURCE.relative_to(ROOT)}", file=sys.stderr)
        return 1

    text = TEXT_SOURCE.read_text(encoding="utf-8")
    simple_diff_block = extract_unique_block(text, SIMPLE_DIFF_MARKER, "Tivano/Core/Support/Text.swift", failures)
    diff_op_block = extract_unique_block(text, DIFF_OP_MARKER, "Tivano/Core/Support/Text.swift", failures)

    if simple_diff_block is not None and "nonisolated static func unified(" not in simple_diff_block:
        failures.append("Tivano/Core/Support/Text.swift: SimpleDiff.unified must be declared nonisolated")

    if not failures and simple_diff_block is not None and diff_op_block is not None:
        swift_source = "\n\n".join((HARNESS_PREFIX, simple_diff_block, diff_op_block, HARNESS_SUFFIX))
        run_swift_checks(swift_source, failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
