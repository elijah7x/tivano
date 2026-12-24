import AppKit
import CoreText
import Foundation
import SwiftUI

struct MarkdownTableCellMetrics: Hashable, Sendable {
    var minWidth: CGFloat
    var maxWidth: CGFloat
    var totalWidth: CGFloat
}

struct MarkdownTableColumnPlan: Equatable, Sendable {
    var columnWidths: [CGFloat]
    var tableWidth: CGFloat
    var overflows: Bool
}

enum MarkdownTableSolver {
    private struct MetricsKey: Hashable {
        let source: String
        let isHeader: Bool
        let pointSize: CGFloat
        let codePointSize: CGFloat
        let serif: Bool
    }

    private struct StreamingSlotKey: Hashable {
        let scope: String
        let header: [String]
    }

    private struct StreamingSlot {
        let key: StreamingSlotKey
        var minimums: [CGFloat]
        var maximums: [CGFloat]
        var totals: [CGFloat]
        var rowCount: Int
        var availableWidth: CGFloat
        var columnSpacing: CGFloat
        var plan: MarkdownTableColumnPlan
        var cost: Int
    }

    @MainActor
    private static var metricsCache = RecentCache<MetricsKey, MarkdownTableCellMetrics>(
        limit: 2048,
        costLimit: 2 * 1024 * 1024,
        entryCostLimit: 64 * 1024
    )

    private static let streamingSlotLimit = 48
    private static let streamingCostLimit = 512 * 1024
    private static let streamingEntryCostLimit = 128 * 1024
    @MainActor
    private static var streamingSlots: [StreamingSlot] = []
    @MainActor
    private static var streamingSlotsCost = 0

    private static func streamingSlotCost(key: StreamingSlotKey, columnCount: Int) -> Int {
        let headerBytes = key.header.reduce(0) { $0 + $1.utf8.count + 24 }
        return max(64, key.scope.utf8.count + headerBytes + columnCount * 32)
    }

    @MainActor
    private static func appendStreamingSlot(_ slot: StreamingSlot) {
        guard slot.cost <= streamingEntryCostLimit else { return }
        while !streamingSlots.isEmpty && (streamingSlots.count >= streamingSlotLimit || streamingSlotsCost + slot.cost > streamingCostLimit) {
            let removed = streamingSlots.removeFirst()
            streamingSlotsCost = max(0, streamingSlotsCost - removed.cost)
        }
        streamingSlots.append(slot)
        streamingSlotsCost += slot.cost
    }

    @MainActor
    static func clearCache() {
        metricsCache = RecentCache<MetricsKey, MarkdownTableCellMetrics>(
            limit: 2048,
            costLimit: 2 * 1024 * 1024,
            entryCostLimit: 64 * 1024
        )
        streamingSlots.removeAll()
        streamingSlotsCost = 0
    }

    @MainActor
    static func trimOlderGeneration() {
        metricsCache.dropOlderGeneration()
    }

    @MainActor
    static func cellMetrics(
        source: String,
        attributed: AttributedString,
        isHeader: Bool,
        pointSize: CGFloat,
        codePointSize: CGFloat,
        serif: Bool,
        cacheable: Bool
    ) -> MarkdownTableCellMetrics {
        let safePointSize = pointSize.isFinite && pointSize > 0 ? pointSize : 13
        let safeCodePointSize = codePointSize.isFinite && codePointSize > 0
            ? codePointSize
            : max(9, safePointSize - 1)

        let cacheKey: MetricsKey?
        if cacheable {
            let key = MetricsKey(
                source: source,
                isHeader: isHeader,
                pointSize: safePointSize,
                codePointSize: safeCodePointSize,
                serif: serif
            )
            if let hit = metricsCache.value(for: key) {
                return hit
            }
            cacheKey = key
        } else {
            cacheKey = nil
        }

        let metrics = measureCell(
            attributed: attributed,
            isHeader: isHeader,
            pointSize: safePointSize,
            codePointSize: safeCodePointSize,
            serif: serif
        )

        if let cacheKey {
            metricsCache.insert(metrics, for: cacheKey, cost: max(64, source.utf8.count * 2))
        }
        return metrics
    }

    nonisolated static func solveColumns(
        minimums: [CGFloat],
        maximums: [CGFloat],
        totals: [CGFloat] = [],
        availableWidth: CGFloat,
        columnSpacing: CGFloat,
        dampingExponent: Double = 0.85
    ) -> MarkdownTableColumnPlan {
        let count = max(minimums.count, maximums.count)
        guard count > 0 else {
            return MarkdownTableColumnPlan(columnWidths: [], tableWidth: 0, overflows: false)
        }

        let spacing = columnSpacing.isFinite ? max(0, columnSpacing) : 0
        var minW = [CGFloat](repeating: 0, count: count)
        var maxW = [CGFloat](repeating: 0, count: count)
        var demand = [CGFloat](repeating: 0, count: count)

        for i in 0..<count {
            let rawMin = i < minimums.count && minimums[i].isFinite ? minimums[i] : 0
            let rawMax = i < maximums.count && maximums[i].isFinite ? maximums[i] : 0
            let rawTotal = i < totals.count && totals[i].isFinite ? totals[i] : rawMax
            let lo = max(0, ceil(rawMin))
            let hi = max(lo, ceil(rawMax))
            let dem = max(hi, ceil(rawTotal))
            minW[i] = lo
            maxW[i] = hi
            demand[i] = dem
        }

        let totalSpacing = CGFloat(max(0, count - 1)) * spacing

        if !availableWidth.isFinite || availableWidth <= 0 {
            let widths = maxW.map { min($0, 360) }
            let sumW = widths.reduce(0, +)
            return MarkdownTableColumnPlan(
                columnWidths: widths,
                tableWidth: sumW + totalSpacing,
                overflows: false
            )
        }

        let assignable = max(0, availableWidth - totalSpacing)
        let sumMin = minW.reduce(0, +)
        let sumMax = maxW.reduce(0, +)

        // Regime 1: all columns fit naturally without wrapping beyond explicit line breaks.
        if sumMax <= assignable {
            return MarkdownTableColumnPlan(
                columnWidths: maxW,
                tableWidth: sumMax + totalSpacing,
                overflows: false
            )
        }

        // Regime 3: even minimum widths exceed the available budget; allow horizontal scroll.
        if sumMin > assignable {
            return MarkdownTableColumnPlan(
                columnWidths: minW,
                tableWidth: sumMin + totalSpacing,
                overflows: true
            )
        }

        // Regime 2: damped water-filling between sumMin and sumMax.
        let targetTotal = assignable.rounded()
        var widths = minW.map(Double.init)
        var remaining = max(0.0, Double(targetTotal) - Double(sumMin))
        var active: [Int] = []
        active.reserveCapacity(count)
        for i in 0..<count where widths[i] < Double(maxW[i]) {
            active.append(i)
        }

        let exponent = dampingExponent.isFinite ? dampingExponent : 0.85

        while remaining > 1e-9 && !active.isEmpty {
            var weights = [Double](repeating: 0, count: active.count)
            var weightSum = 0.0
            for (idx, col) in active.enumerated() {
                let deficit = max(1.0, Double(demand[col]) - widths[col])
                let weight = pow(deficit, exponent)
                weights[idx] = weight
                weightSum += weight
            }
            guard weightSum > 0 else { break }

            let iterationRemaining = remaining
            var consumed = 0.0
            var clampedAny = false
            var nextActive: [Int] = []
            nextActive.reserveCapacity(active.count)

            for (idx, col) in active.enumerated() {
                let share = iterationRemaining * (weights[idx] / weightSum)
                let cap = Double(maxW[col])
                if widths[col] + share >= cap - 1e-9 {
                    let oldW = widths[col]
                    widths[col] = cap
                    consumed += cap - oldW
                    clampedAny = true
                } else {
                    nextActive.append(col)
                }
            }

            if clampedAny {
                remaining = max(0.0, iterationRemaining - consumed)
                active = nextActive
            } else {
                for (idx, col) in active.enumerated() {
                    let share = iterationRemaining * (weights[idx] / weightSum)
                    widths[col] = min(Double(maxW[col]), widths[col] + share)
                }
                remaining = 0
                break
            }
        }

        // Round widths to whole points while preserving minW[i] <= w[i] <= maxW[i]
        // and sum(w) == assignable.rounded().
        var rounded = [Int](repeating: 0, count: count)
        var remainders: [(col: Int, frac: Double)] = []
        remainders.reserveCapacity(count)
        var roundedSum = 0

        for i in 0..<count {
            let lo = Int(minW[i])
            let hi = Int(maxW[i])
            let clamped = min(Double(hi), max(Double(lo), widths[i]))
            let base = min(hi, max(lo, Int(floor(clamped))))
            rounded[i] = base
            roundedSum += base
            remainders.append((col: i, frac: clamped - Double(base)))
        }

        let targetInt = Int(targetTotal)
        var delta = targetInt - roundedSum
        if delta > 0 {
            remainders.sort { lhs, rhs in
                if lhs.frac != rhs.frac { return lhs.frac > rhs.frac }
                return lhs.col < rhs.col
            }
            for entry in remainders where delta > 0 {
                let col = entry.col
                if rounded[col] < Int(maxW[col]) {
                    rounded[col] += 1
                    delta -= 1
                }
            }
            if delta > 0 {
                for col in 0..<count where delta > 0 {
                    let room = Int(maxW[col]) - rounded[col]
                    if room > 0 {
                        let give = min(room, delta)
                        rounded[col] += give
                        delta -= give
                    }
                }
            }
        } else if delta < 0 {
            remainders.sort { lhs, rhs in
                if lhs.frac != rhs.frac { return lhs.frac < rhs.frac }
                return lhs.col > rhs.col
            }
            for entry in remainders where delta < 0 {
                let col = entry.col
                if rounded[col] > Int(minW[col]) {
                    rounded[col] -= 1
                    delta += 1
                }
            }
            if delta < 0 {
                for col in 0..<count where delta < 0 {
                    let room = rounded[col] - Int(minW[col])
                    if room > 0 {
                        let take = min(room, -delta)
                        rounded[col] -= take
                        delta += take
                    }
                }
            }
        }

        let finalWidths = rounded.map(CGFloat.init)
        let tableWidth = finalWidths.reduce(0, +) + totalSpacing
        return MarkdownTableColumnPlan(
            columnWidths: finalWidths,
            tableWidth: tableWidth,
            overflows: false
        )
    }

    @MainActor
    static func resolvePlan(
        scopeKey: String?,
        header: [String],
        minimums: [CGFloat],
        maximums: [CGFloat],
        totals: [CGFloat],
        rowCount: Int,
        availableWidth: CGFloat,
        columnSpacing: CGFloat,
        streaming: Bool
    ) -> MarkdownTableColumnPlan {
        let key = StreamingSlotKey(scope: scopeKey ?? "", header: header)
        if !streaming {
            streamingSlots.removeAll { slot in
                guard slot.key == key else { return false }
                streamingSlotsCost = max(0, streamingSlotsCost - slot.cost)
                return true
            }
            return solveColumns(
                minimums: minimums,
                maximums: maximums,
                totals: totals,
                availableWidth: availableWidth,
                columnSpacing: columnSpacing
            )
        }

        if let existingIndex = streamingSlots.lastIndex(where: { $0.key == key }) {
            var slot = streamingSlots.remove(at: existingIndex)
            streamingSlotsCost = max(0, streamingSlotsCost - slot.cost)
            let count = max(slot.minimums.count, max(minimums.count, maximums.count))
            var mergedMin = [CGFloat](repeating: 0, count: count)
            var mergedMax = [CGFloat](repeating: 0, count: count)
            var mergedTotal = [CGFloat](repeating: 0, count: count)

            for i in 0..<count {
                let oldMin = i < slot.minimums.count ? slot.minimums[i] : 0
                let newMin = i < minimums.count ? minimums[i] : 0
                mergedMin[i] = max(oldMin, newMin)

                let oldMax = i < slot.maximums.count ? slot.maximums[i] : 0
                let newMax = i < maximums.count ? maximums[i] : 0
                mergedMax[i] = max(oldMax, newMax)

                let oldTotal = i < slot.totals.count ? slot.totals[i] : 0
                let newTotal = i < totals.count ? totals[i] : 0
                mergedTotal[i] = max(oldTotal, newTotal)
            }

            let metricsUnchanged = mergedMin == slot.minimums
                && mergedMax == slot.maximums
                && mergedTotal == slot.totals

            slot.minimums = mergedMin
            slot.maximums = mergedMax
            slot.totals = mergedTotal

            let widthChanged = slot.availableWidth != availableWidth
            let spacingChanged = slot.columnSpacing != columnSpacing
            slot.rowCount = rowCount
            if widthChanged || spacingChanged || !metricsUnchanged {
                let fresh = solveColumns(
                    minimums: mergedMin,
                    maximums: mergedMax,
                    totals: mergedTotal,
                    availableWidth: availableWidth,
                    columnSpacing: columnSpacing
                )
                let widthDiffExceeded = slot.plan.columnWidths.count != fresh.columnWidths.count
                    || zip(slot.plan.columnWidths, fresh.columnWidths).contains { abs($0 - $1) >= 6 }

                if widthChanged || spacingChanged || widthDiffExceeded {
                    slot.availableWidth = availableWidth
                    slot.columnSpacing = columnSpacing
                    slot.plan = fresh
                }
            }

            slot.cost = streamingSlotCost(key: key, columnCount: count)
            appendStreamingSlot(slot)
            return slot.plan
        }

        let plan = solveColumns(
            minimums: minimums,
            maximums: maximums,
            totals: totals,
            availableWidth: availableWidth,
            columnSpacing: columnSpacing
        )
        let slotCost = streamingSlotCost(key: key, columnCount: max(minimums.count, maximums.count))
        appendStreamingSlot(
            StreamingSlot(
                key: key,
                minimums: minimums,
                maximums: maximums,
                totals: totals,
                rowCount: rowCount,
                availableWidth: availableWidth,
                columnSpacing: columnSpacing,
                plan: plan,
                cost: slotCost
            )
        )
        return plan
    }

    @MainActor
    static func measureCell(
        _ raw: String,
        pointSize: CGFloat,
        codePointSize: CGFloat,
        isHeader: Bool
    ) -> MarkdownTableCellMetrics {
        let normalized = MarkdownParser.normalizeTableCell(raw)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: normalized, options: options)) ?? AttributedString(normalized)
        return cellMetrics(
            source: normalized,
            attributed: parsed,
            isHeader: isHeader,
            pointSize: pointSize,
            codePointSize: codePointSize,
            serif: TypeScale.shared.serif,
            cacheable: true
        )
    }

    @MainActor
    static func measureColumns(
        header: [String],
        rows: [[String]],
        pointSize: CGFloat,
        codePointSize: CGFloat,
        streaming: Bool = false
    ) -> (minimums: [CGFloat], maximums: [CGFloat], totals: [CGFloat]) {
        var minimums = Array(repeating: CGFloat(0), count: header.count)
        var maximums = Array(repeating: CGFloat(0), count: header.count)
        var totals = Array(repeating: CGFloat(0), count: header.count)
        for col in header.indices {
            let m = measureCell(header[col], pointSize: pointSize, codePointSize: codePointSize, isHeader: true)
            minimums[col] = max(minimums[col], m.minWidth)
            maximums[col] = max(maximums[col], m.maxWidth)
            totals[col] += m.totalWidth
        }
        for (rowIndex, row) in rows.enumerated() {
            let partialTrailingRow = streaming && rows.count > 1 && rowIndex == rows.count - 1
            for col in 0..<min(row.count, header.count) {
                let m = measureCell(row[col], pointSize: pointSize, codePointSize: codePointSize, isHeader: false)
                minimums[col] = max(minimums[col], m.minWidth)
                maximums[col] = max(maximums[col], m.maxWidth)
                if partialTrailingRow {
                    totals[col] = max(totals[col], m.totalWidth)
                } else {
                    totals[col] += m.totalWidth
                }
            }
        }
        return (minimums, maximums, totals)
    }

    @MainActor
    static func resolvePlan(
        scopeKey: String? = nil,
        header: [String],
        rows: [[String]],
        availableWidth: CGFloat,
        pointSize: CGFloat,
        codePointSize: CGFloat,
        columnSpacing: CGFloat? = nil,
        streaming: Bool
    ) -> MarkdownTableColumnPlan {
        let spacing = columnSpacing ?? (pointSize * 1.1).rounded()
        let bounds = measureColumns(
            header: header,
            rows: rows,
            pointSize: pointSize,
            codePointSize: codePointSize,
            streaming: streaming
        )
        return resolvePlan(
            scopeKey: scopeKey,
            header: header,
            minimums: bounds.minimums,
            maximums: bounds.maximums,
            totals: bounds.totals,
            rowCount: rows.count,
            availableWidth: availableWidth,
            columnSpacing: spacing,
            streaming: streaming
        )
    }

    // MARK: - CoreText measurement helpers

    @MainActor
    private static func resolvedFont(size: CGFloat, weight: NSFont.Weight, serif: Bool) -> NSFont {
        if serif == TypeScale.shared.serif {
            return ThemeTypeface.nsFont(size: size, weight: weight)
        }
        return serif
            ? ThemeTypeface.serif(size: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
    }

    @MainActor
    private static func measureCell(
        attributed: AttributedString,
        isHeader: Bool,
        pointSize: CGFloat,
        codePointSize: CGFloat,
        serif: Bool
    ) -> MarkdownTableCellMetrics {
        let baseWeight: NSFont.Weight = isHeader ? .semibold : .regular
        let baseFont = resolvedFont(size: pointSize, weight: baseWeight, serif: serif)
        let convertedStrong = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let strongFont: NSFont = (convertedStrong == baseFont)
            ? resolvedFont(size: pointSize, weight: isHeader ? .bold : .semibold, serif: serif)
            : convertedStrong
        let codeFont = NSFont.monospacedSystemFont(ofSize: codePointSize, weight: baseWeight)

        let built = NSMutableAttributedString()
        for run in attributed.runs {
            let text = String(attributed[run.range].characters)
            guard !text.isEmpty else { continue }
            let intent = run.inlinePresentationIntent ?? []
            var font = baseFont
            if intent.contains(.code) {
                font = codeFont
            } else {
                if intent.contains(.stronglyEmphasized) {
                    font = strongFont
                }
                if intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
            }
            built.append(NSAttributedString(string: text, attributes: [.font: font]))
        }

        guard built.length > 0 else {
            return MarkdownTableCellMetrics(minWidth: 0, maxWidth: 0, totalWidth: 0)
        }

        let nsString = built.string as NSString
        let totalLength = nsString.length
        var segmentRanges: [NSRange] = []
        var segStart = 0
        var offset = 0
        while offset < totalLength {
            if nsString.character(at: offset) == 0x000A {
                var segEnd = offset
                if segEnd > segStart && nsString.character(at: segEnd - 1) == 0x000D {
                    segEnd -= 1
                }
                segmentRanges.append(NSRange(location: segStart, length: segEnd - segStart))
                segStart = offset + 1
            }
            offset += 1
        }
        var finalEnd = totalLength
        if finalEnd > segStart && nsString.character(at: finalEnd - 1) == 0x000D {
            finalEnd -= 1
        }
        segmentRanges.append(NSRange(location: segStart, length: finalEnd - segStart))

        let tokenCap = (pointSize * 13).rounded()
        var maxWidth: CGFloat = 0
        var totalWidth: CGFloat = 0
        var tokenMin: CGFloat = 0
        var cjkClusterMin: CGFloat = 0

        for segRange in segmentRanges {
            guard segRange.length > 0 else { continue }
            let segNS = built.attributedSubstring(from: segRange)
            let segWidth = measureWidth(segNS)
            maxWidth = max(maxWidth, segWidth)
            totalWidth += segWidth

            let segText = segNS.string
            var tokenCandidates: [(charCount: Int, range: Range<String.Index>)] = []
            var cjkCandidates: [(charCount: Int, range: Range<String.Index>)] = []

            var tokenStart: String.Index?
            var tokenCharCount = 0
            var cjkStart: String.Index?
            var cjkCharCount = 0
            var cjkClusterEnd: String.Index?

            func recordCandidate(
                charCount: Int,
                range: Range<String.Index>,
                into list: inout [(charCount: Int, range: Range<String.Index>)],
                limit: Int
            ) {
                guard charCount > 0 else { return }
                if list.count < limit {
                    list.append((charCount, range))
                    return
                }
                var minIdx = 0
                for idx in 1..<list.count where list[idx].charCount < list[minIdx].charCount {
                    minIdx = idx
                }
                if charCount > list[minIdx].charCount {
                    list[minIdx] = (charCount, range)
                }
            }

            func flushToken(upTo end: String.Index) {
                if let start = tokenStart, start < end {
                    recordCandidate(
                        charCount: tokenCharCount,
                        range: start..<end,
                        into: &tokenCandidates,
                        limit: 4
                    )
                }
                tokenStart = nil
                tokenCharCount = 0
            }

            func flushCJK(upTo end: String.Index) {
                if let start = cjkStart {
                    let clusterEnd = cjkClusterEnd ?? end
                    if start < clusterEnd {
                        recordCandidate(
                            charCount: min(cjkCharCount, 4),
                            range: start..<clusterEnd,
                            into: &cjkCandidates,
                            limit: 4
                        )
                    }
                }
                cjkStart = nil
                cjkCharCount = 0
                cjkClusterEnd = nil
            }

            var cursor = segText.startIndex
            while cursor < segText.endIndex {
                let nextCursor = segText.index(after: cursor)
                let ch = segText[cursor]
                if ch.isWhitespace {
                    flushToken(upTo: cursor)
                    flushCJK(upTo: cursor)
                } else if isCJKCharacter(ch) {
                    flushToken(upTo: cursor)
                    if cjkStart == nil {
                        cjkStart = cursor
                        cjkCharCount = 1
                    } else {
                        cjkCharCount += 1
                    }
                    if cjkCharCount == 4 {
                        cjkClusterEnd = nextCursor
                    }
                } else {
                    flushCJK(upTo: cursor)
                    if tokenStart == nil {
                        tokenStart = cursor
                        tokenCharCount = 1
                    } else {
                        tokenCharCount += 1
                    }
                    if ch == "/" || ch == "-" {
                        flushToken(upTo: nextCursor)
                    }
                }
                cursor = nextCursor
            }
            flushToken(upTo: segText.endIndex)
            flushCJK(upTo: segText.endIndex)

            if tokenMin < tokenCap, !tokenCandidates.isEmpty {
                tokenCandidates.sort { $0.charCount > $1.charCount }
                for candidate in tokenCandidates {
                    if tokenMin >= tokenCap { break }
                    let width: CGFloat
                    if candidate.range.lowerBound == segText.startIndex
                        && candidate.range.upperBound == segText.endIndex {
                        width = segWidth
                    } else {
                        let sub = segNS.attributedSubstring(from: NSRange(candidate.range, in: segText))
                        width = measureWidth(sub)
                    }
                    tokenMin = max(tokenMin, min(width, tokenCap))
                }
            }

            if !cjkCandidates.isEmpty {
                cjkCandidates.sort { $0.charCount > $1.charCount }
                for candidate in cjkCandidates {
                    let width: CGFloat
                    if candidate.range.lowerBound == segText.startIndex
                        && candidate.range.upperBound == segText.endIndex {
                        width = segWidth
                    } else {
                        let sub = segNS.attributedSubstring(from: NSRange(candidate.range, in: segText))
                        width = measureWidth(sub)
                    }
                    cjkClusterMin = max(cjkClusterMin, width)
                }
            }
        }

        let headerFloor: CGFloat = isHeader ? min(maxWidth, (pointSize * 7.5).rounded()) : 0
        let baselineFloor: CGFloat = maxWidth > 0 ? ceil(pointSize * 2.2) : 0
        let minWidth = min(maxWidth, max(tokenMin, max(cjkClusterMin, max(headerFloor, baselineFloor))))

        return MarkdownTableCellMetrics(
            minWidth: minWidth,
            maxWidth: maxWidth,
            totalWidth: totalWidth
        )
    }

    nonisolated private static func measureWidth(_ attributedString: NSAttributedString) -> CGFloat {
        guard attributedString.length > 0 else { return 0 }
        let line = CTLineCreateWithAttributedString(attributedString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        guard width.isFinite, width > 0 else { return 0 }
        return ceil(CGFloat(width)) + 2
    }

    nonisolated private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF,   // Hangul Jamo
             0x2E80...0x2FDF,   // CJK Radicals Supplement & Kangxi Radicals
             0x3001...0x303F,   // CJK Symbols and Punctuation (excluding U+3000 space)
             0x3040...0x309F,   // Hiragana
             0x30A0...0x30FF,   // Katakana
             0x3130...0x318F,   // Hangul Compatibility Jamo
             0x31F0...0x31FF,   // Katakana Phonetic Extensions
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xA960...0xA97F,   // Hangul Jamo Extended-A
             0xAC00...0xD7AF,   // Hangul Syllables
             0xD7B0...0xD7FF,   // Hangul Jamo Extended-B
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFE30...0xFE4F,   // CJK Compatibility Forms
             0xFF01...0xFF60,   // Fullwidth ASCII & punctuation
             0xFFE0...0xFFE6,   // Fullwidth symbols
             0x20000...0x2FA1F, // CJK Extensions B-F & Compatibility Supplement
             0x30000...0x323AF: // CJK Extensions G-I
            return true
        default:
            return false
        }
    }

    nonisolated private static func isCJKCharacter(_ character: Character) -> Bool {
        !character.isWhitespace && character.unicodeScalars.contains(where: isCJKScalar)
    }
}

struct MarkdownTableGridLayout: Layout {
    var columnWidths: [CGFloat]
    var alignments: [MarkdownTableAlignment]
    var hasBodyRows: Bool
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    init(
        columnWidths: [CGFloat],
        alignments: [MarkdownTableAlignment],
        hasBodyRows: Bool,
        horizontalSpacing: CGFloat,
        verticalSpacing: CGFloat
    ) {
        self.columnWidths = columnWidths
        self.alignments = alignments
        self.hasBodyRows = hasBodyRows
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    struct Cache {
        var isMeasured = false
        var subviewCount = 0
        var columnWidths: [CGFloat] = []
        var hasBodyRows = false
        var horizontalSpacing: CGFloat = 0
        var verticalSpacing: CGFloat = 0

        var normalizedWidths: [CGFloat] = []
        var columnX: [CGFloat] = []
        var totalWidth: CGFloat = 0
        var headerHeight: CGFloat = 0
        var dividerHeight: CGFloat = 0
        var hasDivider = false
        var bodyRowHeights: [CGFloat] = []
        var subviewSizes: [CGSize] = []
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.isMeasured = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measureIfNeeded(subviews: subviews, cache: &cache)
        return CGSize(width: cache.totalWidth, height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measureIfNeeded(subviews: subviews, cache: &cache)
        let columnCount = cache.normalizedWidths.count
        guard columnCount > 0, !subviews.isEmpty else { return }

        let vSpacing = verticalSpacing.isFinite ? max(0, verticalSpacing) : 0
        var y = bounds.minY

        func placeCell(_ subview: LayoutSubview, column: Int, rowTopY: CGFloat) {
            let width = cache.normalizedWidths[column]
            let colOriginX = bounds.minX + cache.columnX[column]
            let alignment: MarkdownTableAlignment = column < alignments.count ? alignments[column] : .leading
            let cellProposal = ProposedViewSize(width: width, height: nil)
            switch alignment {
            case .leading:
                subview.place(
                    at: CGPoint(x: colOriginX, y: rowTopY),
                    anchor: .topLeading,
                    proposal: cellProposal
                )
            case .center:
                subview.place(
                    at: CGPoint(x: colOriginX + width * 0.5, y: rowTopY),
                    anchor: .top,
                    proposal: cellProposal
                )
            case .trailing:
                subview.place(
                    at: CGPoint(x: colOriginX + width, y: rowTopY),
                    anchor: .topTrailing,
                    proposal: cellProposal
                )
            }
        }

        // Header cells
        let headerCount = min(columnCount, subviews.count)
        for col in 0..<headerCount {
            placeCell(subviews[col], column: col, rowTopY: y)
        }
        y += cache.headerHeight

        // Optional header divider
        if cache.hasDivider {
            y += vSpacing
            subviews[columnCount].place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: cache.totalWidth, height: nil)
            )
            y += cache.dividerHeight
        }

        // Body cells
        var index = cache.hasDivider ? columnCount + 1 : columnCount
        for rowHeight in cache.bodyRowHeights {
            y += vSpacing
            for col in 0..<columnCount where index + col < subviews.count {
                placeCell(subviews[index + col], column: col, rowTopY: y)
            }
            y += rowHeight
            index += columnCount
        }
    }

    private func measureIfNeeded(subviews: Subviews, cache: inout Cache) {
        if cache.isMeasured,
           cache.subviewCount == subviews.count,
           cache.columnWidths == columnWidths,
           cache.hasBodyRows == hasBodyRows,
           cache.horizontalSpacing == horizontalSpacing,
           cache.verticalSpacing == verticalSpacing {
            return
        }

        cache.isMeasured = true
        cache.subviewCount = subviews.count
        cache.columnWidths = columnWidths
        cache.hasBodyRows = hasBodyRows
        cache.horizontalSpacing = horizontalSpacing
        cache.verticalSpacing = verticalSpacing

        let columnCount = columnWidths.count
        guard columnCount > 0, !subviews.isEmpty else {
            cache.normalizedWidths = []
            cache.columnX = []
            cache.totalWidth = 0
            cache.headerHeight = 0
            cache.dividerHeight = 0
            cache.hasDivider = false
            cache.bodyRowHeights = []
            cache.subviewSizes = []
            cache.totalHeight = 0
            return
        }

        let hSpacing = horizontalSpacing.isFinite ? max(0, horizontalSpacing) : 0
        let vSpacing = verticalSpacing.isFinite ? max(0, verticalSpacing) : 0

        var normalizedWidths = [CGFloat](repeating: 0, count: columnCount)
        var colX = [CGFloat](repeating: 0, count: columnCount)
        var x: CGFloat = 0
        for col in 0..<columnCount {
            let w = columnWidths[col].isFinite ? max(0, columnWidths[col]) : 0
            normalizedWidths[col] = w
            colX[col] = x
            x += w
            if col + 1 < columnCount {
                x += hSpacing
            }
        }
        let totalWidth = x

        var sizes = [CGSize](repeating: .zero, count: subviews.count)

        // Header cells
        var headerHeight: CGFloat = 0
        let headerCount = min(columnCount, subviews.count)
        for col in 0..<headerCount {
            let size = subviews[col].sizeThatFits(ProposedViewSize(width: normalizedWidths[col], height: nil))
            sizes[col] = size
            headerHeight = max(headerHeight, size.height)
        }

        // Optional header divider
        let hasDivider = hasBodyRows && subviews.count > columnCount
        var dividerHeight: CGFloat = 0
        if hasDivider {
            let size = subviews[columnCount].sizeThatFits(ProposedViewSize(width: totalWidth, height: nil))
            sizes[columnCount] = size
            dividerHeight = size.height
        }

        // Body cells
        var bodyRowHeights: [CGFloat] = []
        var index = hasDivider ? columnCount + 1 : columnCount
        while index < subviews.count {
            var rowHeight: CGFloat = 0
            for col in 0..<columnCount where index + col < subviews.count {
                let size = subviews[index + col].sizeThatFits(ProposedViewSize(width: normalizedWidths[col], height: nil))
                sizes[index + col] = size
                rowHeight = max(rowHeight, size.height)
            }
            bodyRowHeights.append(rowHeight)
            index += columnCount
        }

        var totalHeight = headerHeight
        if hasDivider {
            totalHeight += vSpacing + dividerHeight
        }
        for rowHeight in bodyRowHeights {
            totalHeight += vSpacing + rowHeight
        }

        cache.normalizedWidths = normalizedWidths
        cache.columnX = colX
        cache.totalWidth = totalWidth
        cache.headerHeight = headerHeight
        cache.dividerHeight = dividerHeight
        cache.hasDivider = hasDivider
        cache.bodyRowHeights = bodyRowHeights
        cache.subviewSizes = sizes
        cache.totalHeight = totalHeight
    }
}
