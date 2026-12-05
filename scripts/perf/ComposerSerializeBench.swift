import AppKit
import Darwin
import Dispatch
import Foundation

private struct RoundResult: Encodable, Sendable {
    let round: Int
    let oldMedianUs: Double
    let oldP95Us: Double
    let newMedianUs: Double
    let newP95Us: Double
}

private struct CaseResult: Encodable, Sendable {
    let targetChars: Int
    let mentionCount: Int
    let modelChars: Int
    let storageUTF16: Int
    let samples: Int
    let warmup: Int
    let rounds: Int
    let samplesPerRound: Int
    let serializeMedianUs: Double
    let serializeP95Us: Double
    let utf16ScanMedianUs: Double
    let utf16ScanP95Us: Double
    let impliedKeystrokeMedianUs: Double
    let impliedKeystrokeP95Us: Double
    let impliedIMEKeystrokeMedianUs: Double
    let impliedIMEKeystrokeP95Us: Double
    let attrScanMedianUs: Double
    let attrScanP95Us: Double
    let cachedCompareMedianUs: Double
    let cachedCompareP95Us: Double
    let oldModelMedianUs: Double
    let oldModelP95Us: Double
    let newModelMedianUs: Double
    let newModelP95Us: Double
    let deltaMedianPct: Double
    let speedupMedianRatio: Double
    let roundResults: [RoundResult]
}

private struct BenchmarkReport: Encodable, Sendable {
    let serializeCallsPerKeystroke: Int
    let utf16ScansPerKeystroke: Int
    let serializeCallsPerIMEKeystroke: Int
    let newSerializeCallsPerKeystroke: Int
    let newAttributeScansPerKeystroke: Int
    let newCachedComparesPerKeystroke: Int
    let rounds: Int
    let roundSchedule: [String]
    let checksum: UInt64
    let cases: [CaseResult]
}

/// Mirrors ComposerNSTextView's memoized modelText cache and didProcessEditingNotification invalidation.
@MainActor
private final class BenchModelTextCache {
    private var cachedText: String?
    private weak var cachedStorage: NSTextStorage?
    private weak var observedStorage: NSTextStorage?
    nonisolated(unsafe) private var observer: (any NSObjectProtocol)?

    var hasCachedValue: Bool {
        cachedText != nil
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func invalidate() {
        cachedText = nil
        cachedStorage = nil
    }

    private func observeIfNeeded(_ storage: NSTextStorage) {
        if observedStorage === storage, observer != nil {
            return
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        invalidate()
        observedStorage = storage
        observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: storage,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.invalidate()
            }
        }
    }

    @inline(never)
    func modelText(for storage: NSTextStorage) -> String {
        observeIfNeeded(storage)
        if let cached = cachedText, cachedStorage === storage {
            return cached
        }
        let serialized = FileMentionText.serialized(storage)
        cachedText = serialized
        cachedStorage = storage
        return serialized
    }
}

@main
@MainActor
enum ComposerSerializeBench {
    private static let draftSizes = [1_000, 10_000, 50_000, 200_000]
    private static let mentionCounts = [0, 10, 50]
    private static let defaultRounds = 2
    private static let serializeCallsPerKeystroke = 2
    private static let utf16ScansPerKeystroke = 1
    private static let serializeCallsPerIMEKeystroke = 1
    private static let newSerializeCallsPerKeystroke = 1
    private static let newAttributeScansPerKeystroke = 1
    private static let newCachedComparesPerKeystroke = 1

    /// Printable ASCII prose with newlines and no '@' or U+FFFC so mention tokens resolve unambiguously.
    private static let proseBytes: [UInt8] = Array(
        "The composer keeps typed text, inline file references, and multi-line edits responsive during long sessions.\n".utf8
    )

    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    private static func defaultCounts(for targetChars: Int) -> (warmup: Int, samples: Int) {
        if targetChars <= 10_000 {
            return (warmup: 25, samples: 300)
        } else if targetChars <= 50_000 {
            return (warmup: 15, samples: 180)
        } else {
            return (warmup: 10, samples: 100)
        }
    }

    private static func makeProseBytes(length: Int, seedOffset: Int) -> [UInt8] {
        guard length > 0 else { return [] }
        let unitCount = proseBytes.count
        var out = [UInt8](repeating: 0x20, count: length)
        for i in 0..<length {
            out[i] = proseBytes[(seedOffset + i) % unitCount]
        }
        return out
    }

    private static func makeDraft(targetChars: Int, mentionCount: Int) -> (plain: String, knownPaths: [String: Bool]) {
        if mentionCount == 0 {
            let bytes = makeProseBytes(length: targetChars, seedOffset: 0)
            return (String(decoding: bytes, as: UTF8.self), [:])
        }

        var knownPaths: [String: Bool] = [:]
        knownPaths.reserveCapacity(mentionCount)
        var tokens: [String] = []
        tokens.reserveCapacity(mentionCount)
        var tokenCharsTotal = 0

        for i in 0..<mentionCount {
            let suffix = i < 10 ? "0\(i)" : "\(i)"
            let path = "src/f\(suffix).swift"
            knownPaths[path] = false
            let token = "@" + path
            tokens.append(token)
            tokenCharsTotal += token.utf8.count
        }

        let gapCount = mentionCount + 1
        let totalGap = targetChars - tokenCharsTotal
        guard totalGap >= gapCount * 2 else {
            fail("draft size \(targetChars) too small for \(mentionCount) mentions (remaining gap \(totalGap))")
        }

        let baseGap = totalGap / gapCount
        let remainder = totalGap % gapCount

        var plain = ""
        plain.reserveCapacity(targetChars)
        var seed = 0

        for g in 0..<gapCount {
            let gapLen = baseGap + (g < remainder ? 1 : 0)
            var bytes = makeProseBytes(length: gapLen, seedOffset: seed)
            seed += gapLen
            if g > 0 {
                bytes[0] = 0x20
            }
            if g < mentionCount {
                bytes[gapLen - 1] = 0x20
            }
            plain += String(decoding: bytes, as: UTF8.self)
            if g < mentionCount {
                plain += tokens[g]
            }
        }

        return (plain, knownPaths)
    }

    private static func stringSink(_ text: String) -> UInt64 {
        let firstByte = UInt64(text.utf8.first ?? 0)
        return (UInt64(text.utf8.count) &<< 8) ^ firstByte
    }

    @inline(never)
    private static func serializeOnce(_ text: NSAttributedString) -> String {
        FileMentionText.serialized(text)
    }

    @inline(never)
    private static func compareStrings(_ lhs: String, _ rhs: String) -> Bool {
        lhs != rhs
    }

    @inline(never)
    private static func measureSerializeCall(_ text: NSAttributedString) -> UInt64 {
        stringSink(FileMentionText.serialized(text))
    }

    /// Mirrors the old ComposerNSTextView.attachmentCount(in:) UTF-16 U+FFFC scan.
    @inline(never)
    private static func scanAttachmentsUTF16(in storage: NSTextStorage) -> Int {
        var count = 0
        for codeUnit in storage.string.utf16 where codeUnit == 0xFFFC {
            count += 1
        }
        return count
    }

    /// Mirrors the new ComposerNSTextView.attachmentCount(in:) attribute-run count.
    @inline(never)
    private static func countAttachmentsByAttribute(in storage: NSTextStorage) -> Int {
        let totalLength = storage.length
        guard totalLength > 0 else { return 0 }
        var count = 0
        storage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: totalLength),
            options: [.longestEffectiveRangeNotRequired]
        ) { value, range, _ in
            if value != nil {
                count += range.length
            }
        }
        return count
    }

    /// Old keystroke model: 2x FileMentionText.serialized + 1x UTF-16 scan (+ uncached != compare).
    @inline(never)
    private static func runOldKeystroke(in storage: NSTextStorage) -> (sink: UInt64, count: Int, differed: Bool) {
        let fromDidChange = serializeOnce(storage)
        let count = scanAttachmentsUTF16(in: storage)
        let fromUpdate = serializeOnce(storage)
        let differed = compareStrings(fromUpdate, fromDidChange)
        let sink = stringSink(fromDidChange) ^ stringSink(fromUpdate) ^ UInt64(count)
        return (sink, count, differed)
    }

    /// New keystroke model: 1x FileMentionText.serialized (memoized) + 1x attribute-run count + cached != compare.
    @inline(never)
    private static func runNewKeystroke(
        in storage: NSTextStorage,
        cache: BenchModelTextCache
    ) -> (sink: UInt64, count: Int, differed: Bool) {
        let fromDidChange = cache.modelText(for: storage)
        let count = countAttachmentsByAttribute(in: storage)
        let fromUpdate = cache.modelText(for: storage)
        let differed = compareStrings(fromUpdate, fromDidChange)
        let sink = stringSink(fromDidChange) ^ stringSink(fromUpdate) ^ UInt64(count)
        return (sink, count, differed)
    }

    private static func verifyCacheInvalidation(
        font: NSFont,
        accent: NSColor,
        baseAttrs: [NSAttributedString.Key: Any]
    ) {
        let initial = "Check @src/a.swift here"
        let built = FileMentionText.attributed(
            from: initial,
            attributes: baseAttrs,
            font: font,
            accent: accent,
            resolveFile: { $0 == "src/a.swift" ? false : nil },
            resolveThreadTitle: nil
        )
        let firstStorage = NSTextStorage()
        firstStorage.beginEditing()
        firstStorage.setAttributedString(built)
        firstStorage.endEditing()

        let cache = BenchModelTextCache()
        guard cache.modelText(for: firstStorage) == initial, cache.hasCachedValue else {
            fail("cache self-check: initial serialize failed")
        }

        // Character edit must invalidate cache synchronously via didProcessEditingNotification.
        firstStorage.append(NSAttributedString(string: "!", attributes: baseAttrs))
        guard !cache.hasCachedValue else {
            fail("cache self-check: character edit did not clear cache")
        }
        guard cache.modelText(for: firstStorage) == initial + "!", cache.hasCachedValue else {
            fail("cache self-check: post-edit serialize mismatch")
        }

        // Attribute-only edit (such as relabel) must also invalidate cache synchronously.
        firstStorage.beginEditing()
        firstStorage.addAttribute(.toolTip, value: "updated", range: NSRange(location: 0, length: 1))
        firstStorage.endEditing()
        guard !cache.hasCachedValue else {
            fail("cache self-check: attribute-only edit did not clear cache")
        }
        guard cache.modelText(for: firstStorage) == initial + "!" else {
            fail("cache self-check: post-attribute-edit serialize mismatch")
        }

        // Replacing textStorage must re-register the observer and recompute.
        let secondStorage = NSTextStorage()
        secondStorage.beginEditing()
        secondStorage.setAttributedString(NSAttributedString(string: "second", attributes: baseAttrs))
        secondStorage.endEditing()
        guard cache.modelText(for: secondStorage) == "second", cache.hasCachedValue else {
            fail("cache self-check: storage swap did not recompute")
        }
        secondStorage.append(NSAttributedString(string: "2", attributes: baseAttrs))
        guard !cache.hasCachedValue else {
            fail("cache self-check: observer was not re-registered on swapped storage")
        }
        guard cache.modelText(for: secondStorage) == "second2" else {
            fail("cache self-check: swapped storage post-edit serialize mismatch")
        }
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let rank = p * Double(sorted.count - 1)
        let low = Int(rank.rounded(.down))
        let high = Int(rank.rounded(.up))
        if low == high { return sorted[low] }
        let weight = rank - Double(low)
        return sorted[low] * (1.0 - weight) + sorted[high] * weight
    }

    private static func padLeft(_ text: String, width: Int) -> String {
        if text.count >= width { return text }
        return String(repeating: " ", count: width - text.count) + text
    }

    private static func formatUs(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func formatDeltaPct(_ value: Double) -> String {
        String(format: "%+.1f%%", value)
    }

    private static func formatSpeedup(_ value: Double) -> String {
        String(format: "%.2fx", value)
    }

    private static func printTable(_ report: BenchmarkReport) {
        let schedule = report.roundSchedule.joined(separator: ",")
        print("Composer per-keystroke serialization & attachment count A/B benchmark (us; rounds=\(report.rounds), schedule=\(schedule))")
        print("Draft  Mentions  StorageUTF16  Ser p50  Ser p95  Scan p50  Scan p95  Key(2s+1u) p50  Key(2s+1u) p95  Attr p50  Cmp p50  Old p50  Old p95  New p50  New p95   Delta  Speedup")
        for row in report.cases {
            let sizeLabel = "\(row.targetChars / 1_000)k"
            let line = [
                padLeft(sizeLabel, width: 5),
                padLeft("\(row.mentionCount)", width: 8),
                padLeft("\(row.storageUTF16)", width: 12),
                padLeft(formatUs(row.serializeMedianUs), width: 7),
                padLeft(formatUs(row.serializeP95Us), width: 7),
                padLeft(formatUs(row.utf16ScanMedianUs), width: 8),
                padLeft(formatUs(row.utf16ScanP95Us), width: 8),
                padLeft(formatUs(row.impliedKeystrokeMedianUs), width: 14),
                padLeft(formatUs(row.impliedKeystrokeP95Us), width: 14),
                padLeft(formatUs(row.attrScanMedianUs), width: 8),
                padLeft(formatUs(row.cachedCompareMedianUs), width: 7),
                padLeft(formatUs(row.oldModelMedianUs), width: 7),
                padLeft(formatUs(row.oldModelP95Us), width: 7),
                padLeft(formatUs(row.newModelMedianUs), width: 7),
                padLeft(formatUs(row.newModelP95Us), width: 7),
                padLeft(formatDeltaPct(row.deltaMedianPct), width: 7),
                padLeft(formatSpeedup(row.speedupMedianRatio), width: 7),
            ].joined(separator: "  ")
            print(line)
        }
        print("checksum: \(report.checksum)")
    }

    static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        var jsonMode = false
        var sampleOverride: Int? = nil
        var roundsOverride: Int? = nil
        let args = Array(CommandLine.arguments.dropFirst())
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--json" {
                jsonMode = true
                idx += 1
            } else if arg == "--samples" {
                guard idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed > 0 else {
                    fail("--samples requires a positive integer")
                }
                sampleOverride = parsed
                idx += 2
            } else if arg == "--rounds" {
                guard idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed >= 2 else {
                    fail("--rounds requires an integer >= 2")
                }
                roundsOverride = parsed
                idx += 2
            } else {
                fail("unknown argument: \(arg)")
            }
        }

        let rounds = roundsOverride ?? defaultRounds
        var roundSchedule: [String] = []
        roundSchedule.reserveCapacity(rounds * 2)
        for _ in 0..<rounds {
            roundSchedule.append("old")
            roundSchedule.append("new")
        }

        let font = NSFont.systemFont(ofSize: 14)
        let accent = NSColor.controlAccentColor
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
        ]

        verifyCacheInvalidation(font: font, accent: accent, baseAttrs: baseAttrs)

        var checksum: UInt64 = 0
        var results: [CaseResult] = []
        results.reserveCapacity(draftSizes.count * mentionCounts.count)

        for targetChars in draftSizes {
            let defaults = defaultCounts(for: targetChars)
            let samples = sampleOverride ?? defaults.samples
            let warmup = min(defaults.warmup, max(3, samples / 4))
            let samplesPerRound = max(1, (samples + rounds - 1) / rounds)

            for mentionCount in mentionCounts {
                let (plain, knownPaths) = makeDraft(targetChars: targetChars, mentionCount: mentionCount)
                guard plain.utf16.count == targetChars else {
                    fail("expected \(targetChars) UTF-16 code units, built \(plain.utf16.count)")
                }

                let built = FileMentionText.attributed(
                    from: plain,
                    attributes: baseAttrs,
                    font: font,
                    accent: accent,
                    resolveFile: { knownPaths[$0] },
                    resolveThreadTitle: nil
                )
                let storage = NSTextStorage()
                storage.beginEditing()
                storage.setAttributedString(built)
                storage.endEditing()

                // Verify workload integrity before timing.
                let roundTripped = FileMentionText.serialized(storage)
                guard roundTripped == plain else {
                    fail("round-trip mismatch for size=\(targetChars) mentions=\(mentionCount)")
                }
                let scannedCount = scanAttachmentsUTF16(in: storage)
                guard scannedCount == mentionCount else {
                    fail("expected \(mentionCount) U+FFFC attachments, found \(scannedCount) for size=\(targetChars)")
                }
                let attrCount = countAttachmentsByAttribute(in: storage)
                guard attrCount == mentionCount else {
                    fail("expected \(mentionCount) attribute-run attachments, found \(attrCount) for size=\(targetChars)")
                }
                var mentionObjectCount = 0
                storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length), options: []) { value, attrRange, _ in
                    if value is FileMentionAttachment {
                        mentionObjectCount += attrRange.length
                    }
                }
                guard mentionObjectCount == mentionCount else {
                    fail("expected \(mentionCount) FileMentionAttachment objects, found \(mentionObjectCount) for size=\(targetChars)")
                }

                let cache = BenchModelTextCache()
                for _ in 0..<warmup {
                    autoreleasepool {
                        let oldRes = runOldKeystroke(in: storage)
                        if oldRes.count != mentionCount || oldRes.differed {
                            fail("old warmup mismatch for size=\(targetChars) mentions=\(mentionCount)")
                        }
                        cache.invalidate()
                        let newRes = runNewKeystroke(in: storage, cache: cache)
                        if newRes.count != mentionCount || newRes.differed {
                            fail("new warmup mismatch for size=\(targetChars) mentions=\(mentionCount)")
                        }
                        checksum &+= oldRes.sink &+ newRes.sink
                    }
                }

                // Component timings (preserve existing columns + new attribute-run & cached-compare components).
                cache.invalidate()
                let cachedParentText = cache.modelText(for: storage)
                guard cachedParentText == plain else {
                    fail("cached modelText mismatch for size=\(targetChars) mentions=\(mentionCount)")
                }

                var serializeUs: [Double] = []
                serializeUs.reserveCapacity(samples)
                var scanUs: [Double] = []
                scanUs.reserveCapacity(samples)
                var attrScanUs: [Double] = []
                attrScanUs.reserveCapacity(samples)
                var cachedCompareUs: [Double] = []
                cachedCompareUs.reserveCapacity(samples)

                for _ in 0..<samples {
                    autoreleasepool {
                        let s0 = DispatchTime.now().uptimeNanoseconds
                        let sVal = measureSerializeCall(storage)
                        let s1 = DispatchTime.now().uptimeNanoseconds
                        checksum &+= sVal
                        let sNs = s1 >= s0 ? (s1 - s0) : 0
                        serializeUs.append(Double(sNs) / 1_000.0)
                    }
                    autoreleasepool {
                        let u0 = DispatchTime.now().uptimeNanoseconds
                        let uVal = scanAttachmentsUTF16(in: storage)
                        let u1 = DispatchTime.now().uptimeNanoseconds
                        checksum &+= UInt64(uVal)
                        let uNs = u1 >= u0 ? (u1 - u0) : 0
                        scanUs.append(Double(uNs) / 1_000.0)
                    }
                    autoreleasepool {
                        let a0 = DispatchTime.now().uptimeNanoseconds
                        let aVal = countAttachmentsByAttribute(in: storage)
                        let a1 = DispatchTime.now().uptimeNanoseconds
                        if aVal != mentionCount {
                            fail("attribute count mismatch for size=\(targetChars) mentions=\(mentionCount)")
                        }
                        checksum &+= UInt64(aVal)
                        let aNs = a1 >= a0 ? (a1 - a0) : 0
                        attrScanUs.append(Double(aNs) / 1_000.0)
                    }
                    autoreleasepool {
                        let c0 = DispatchTime.now().uptimeNanoseconds
                        let cached = cache.modelText(for: storage)
                        let differed = compareStrings(cached, cachedParentText)
                        let c1 = DispatchTime.now().uptimeNanoseconds
                        if differed {
                            fail("cached compare mismatch for size=\(targetChars) mentions=\(mentionCount)")
                        }
                        checksum &+= stringSink(cached)
                        let cNs = c1 >= c0 ? (c1 - c0) : 0
                        cachedCompareUs.append(Double(cNs) / 1_000.0)
                    }
                }

                // Alternating A/B rounds in the same binary: old, new, old, new, ...
                var allOldUs: [Double] = []
                allOldUs.reserveCapacity(rounds * samplesPerRound)
                var allNewUs: [Double] = []
                allNewUs.reserveCapacity(rounds * samplesPerRound)
                var roundResults: [RoundResult] = []
                roundResults.reserveCapacity(rounds)

                for roundIndex in 0..<rounds {
                    var roundOldUs: [Double] = []
                    roundOldUs.reserveCapacity(samplesPerRound)
                    for _ in 0..<samplesPerRound {
                        autoreleasepool {
                            let t0 = DispatchTime.now().uptimeNanoseconds
                            let res = runOldKeystroke(in: storage)
                            let t1 = DispatchTime.now().uptimeNanoseconds
                            if res.count != mentionCount || res.differed {
                                fail("old keystroke mismatch for size=\(targetChars) mentions=\(mentionCount)")
                            }
                            checksum &+= res.sink
                            let ns = t1 >= t0 ? (t1 - t0) : 0
                            roundOldUs.append(Double(ns) / 1_000.0)
                        }
                    }

                    var roundNewUs: [Double] = []
                    roundNewUs.reserveCapacity(samplesPerRound)
                    for _ in 0..<samplesPerRound {
                        autoreleasepool {
                            cache.invalidate()
                            let t0 = DispatchTime.now().uptimeNanoseconds
                            let res = runNewKeystroke(in: storage, cache: cache)
                            let t1 = DispatchTime.now().uptimeNanoseconds
                            if res.count != mentionCount || res.differed {
                                fail("new keystroke mismatch for size=\(targetChars) mentions=\(mentionCount)")
                            }
                            checksum &+= res.sink
                            let ns = t1 >= t0 ? (t1 - t0) : 0
                            roundNewUs.append(Double(ns) / 1_000.0)
                        }
                    }

                    allOldUs.append(contentsOf: roundOldUs)
                    allNewUs.append(contentsOf: roundNewUs)

                    roundOldUs.sort()
                    roundNewUs.sort()
                    roundResults.append(
                        RoundResult(
                            round: roundIndex + 1,
                            oldMedianUs: percentile(roundOldUs, 0.50),
                            oldP95Us: percentile(roundOldUs, 0.95),
                            newMedianUs: percentile(roundNewUs, 0.50),
                            newP95Us: percentile(roundNewUs, 0.95)
                        )
                    )
                }

                serializeUs.sort()
                scanUs.sort()
                attrScanUs.sort()
                cachedCompareUs.sort()
                allOldUs.sort()
                allNewUs.sort()

                let serP50 = percentile(serializeUs, 0.50)
                let serP95 = percentile(serializeUs, 0.95)
                let scanP50 = percentile(scanUs, 0.50)
                let scanP95 = percentile(scanUs, 0.95)
                let keystrokeP50 = Double(serializeCallsPerKeystroke) * serP50 + Double(utf16ScansPerKeystroke) * scanP50
                let keystrokeP95 = Double(serializeCallsPerKeystroke) * serP95 + Double(utf16ScansPerKeystroke) * scanP95
                let imeP50 = Double(serializeCallsPerIMEKeystroke) * serP50 + Double(utf16ScansPerKeystroke) * scanP50
                let imeP95 = Double(serializeCallsPerIMEKeystroke) * serP95 + Double(utf16ScansPerKeystroke) * scanP95

                let attrP50 = percentile(attrScanUs, 0.50)
                let attrP95 = percentile(attrScanUs, 0.95)
                let cmpP50 = percentile(cachedCompareUs, 0.50)
                let cmpP95 = percentile(cachedCompareUs, 0.95)
                let oldP50 = percentile(allOldUs, 0.50)
                let oldP95 = percentile(allOldUs, 0.95)
                let newP50 = percentile(allNewUs, 0.50)
                let newP95 = percentile(allNewUs, 0.95)
                let deltaPct = oldP50 > 0 ? (((newP50 - oldP50) / oldP50) * 100.0) : 0
                let speedup = newP50 > 0 ? (oldP50 / newP50) : 0

                results.append(
                    CaseResult(
                        targetChars: targetChars,
                        mentionCount: mentionCount,
                        modelChars: plain.utf16.count,
                        storageUTF16: storage.length,
                        samples: samples,
                        warmup: warmup,
                        rounds: rounds,
                        samplesPerRound: samplesPerRound,
                        serializeMedianUs: serP50,
                        serializeP95Us: serP95,
                        utf16ScanMedianUs: scanP50,
                        utf16ScanP95Us: scanP95,
                        impliedKeystrokeMedianUs: keystrokeP50,
                        impliedKeystrokeP95Us: keystrokeP95,
                        impliedIMEKeystrokeMedianUs: imeP50,
                        impliedIMEKeystrokeP95Us: imeP95,
                        attrScanMedianUs: attrP50,
                        attrScanP95Us: attrP95,
                        cachedCompareMedianUs: cmpP50,
                        cachedCompareP95Us: cmpP95,
                        oldModelMedianUs: oldP50,
                        oldModelP95Us: oldP95,
                        newModelMedianUs: newP50,
                        newModelP95Us: newP95,
                        deltaMedianPct: deltaPct,
                        speedupMedianRatio: speedup,
                        roundResults: roundResults
                    )
                )
            }
        }

        let report = BenchmarkReport(
            serializeCallsPerKeystroke: serializeCallsPerKeystroke,
            utf16ScansPerKeystroke: utf16ScansPerKeystroke,
            serializeCallsPerIMEKeystroke: serializeCallsPerIMEKeystroke,
            newSerializeCallsPerKeystroke: newSerializeCallsPerKeystroke,
            newAttributeScansPerKeystroke: newAttributeScansPerKeystroke,
            newCachedComparesPerKeystroke: newCachedComparesPerKeystroke,
            rounds: rounds,
            roundSchedule: roundSchedule,
            checksum: checksum,
            cases: results
        )

        if jsonMode {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(report)
                guard let output = String(data: data, encoding: .utf8) else {
                    fail("failed to decode JSON output as UTF-8")
                }
                print(output)
            } catch {
                fail("failed to encode JSON report: \(error)")
            }
        } else {
            printTable(report)
        }
    }
}
