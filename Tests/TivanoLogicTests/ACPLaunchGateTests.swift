import Foundation
import Testing

@Suite("ACPLaunchGates", .serialized)
struct ACPLaunchGateTests {
    private enum ProbeOutcome: Sendable {
        case opencode(ContinuousClock.Instant)
        case antigravity(Double)
        case kimi(Double)
    }

    private enum LexState {
        case string(hashes: Int)
        case multiline(hashes: Int)
        case interp(depth: Int)
    }

    private static func elapsedSeconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }

    private static func matchesPrefix(_ scalars: [UnicodeScalar], at index: Int, _ prefix: String) -> Bool {
        let target = Array(prefix.unicodeScalars)
        guard index + target.count <= scalars.count else { return false }
        for offset in 0..<target.count {
            if scalars[index + offset] != target[offset] { return false }
        }
        return true
    }

    /// Replaces Swift comments (and optionally string contents) with spaces while keeping newlines.
    private static func maskSwiftCommentsAndStrings(_ source: String, maskStrings: Bool = true) -> String {
        let scalars = Array(source.unicodeScalars)
        var out = scalars
        let length = scalars.count
        var i = 0
        var stack: [LexState] = []

        func blank(_ start: Int, _ end: Int) {
            for pos in start..<end where out[pos] != "\n" {
                out[pos] = " "
            }
        }

        while i < length {
            let ch = scalars[i]
            let nxt: UnicodeScalar? = (i + 1 < length) ? scalars[i + 1] : nil

            switch stack.last {
            case nil, .some(.interp(_)):
                if ch == "/" && nxt == "/" {
                    let start = i
                    i += 2
                    while i < length && scalars[i] != "\n" { i += 1 }
                    blank(start, i)
                    continue
                }
                if ch == "/" && nxt == "*" {
                    let start = i
                    var depth = 1
                    i += 2
                    while i < length && depth > 0 {
                        if matchesPrefix(scalars, at: i, "/*") {
                            depth += 1
                            i += 2
                        } else if matchesPrefix(scalars, at: i, "*/") {
                            depth -= 1
                            i += 2
                        } else {
                            i += 1
                        }
                    }
                    blank(start, i)
                    continue
                }
                if ch == "#" {
                    var hashes = 0
                    while i + hashes < length && scalars[i + hashes] == "#" {
                        hashes += 1
                    }
                    if matchesPrefix(scalars, at: i + hashes, "\"\"\"") {
                        if maskStrings { blank(i, i + hashes + 3) }
                        stack.append(.multiline(hashes: hashes))
                        i += hashes + 3
                        continue
                    }
                    if i + hashes < length && scalars[i + hashes] == "\"" {
                        if maskStrings { blank(i, i + hashes + 1) }
                        stack.append(.string(hashes: hashes))
                        i += hashes + 1
                        continue
                    }
                }
                if matchesPrefix(scalars, at: i, "\"\"\"") {
                    if maskStrings { blank(i, i + 3) }
                    stack.append(.multiline(hashes: 0))
                    i += 3
                    continue
                }
                if ch == "\"" {
                    if maskStrings { blank(i, i + 1) }
                    stack.append(.string(hashes: 0))
                    i += 1
                    continue
                }
                if case .some(.interp(let depth)) = stack.last {
                    if ch == "(" {
                        stack[stack.count - 1] = .interp(depth: depth + 1)
                    } else if ch == ")" {
                        if depth == 0 {
                            stack.removeLast()
                            if maskStrings { blank(i, i + 1) }
                        } else {
                            stack[stack.count - 1] = .interp(depth: depth - 1)
                        }
                    }
                }
                i += 1

            case .some(.string(let hashes)), .some(.multiline(let hashes)):
                let isMultiline: Bool
                if case .some(.multiline(_)) = stack.last { isMultiline = true } else { isMultiline = false }
                let escape = "\\" + String(repeating: "#", count: hashes)
                if matchesPrefix(scalars, at: i, escape + "(") {
                    let count = escape.unicodeScalars.count + 1
                    if maskStrings { blank(i, i + count) }
                    stack.append(.interp(depth: 0))
                    i += count
                    continue
                }
                if matchesPrefix(scalars, at: i, escape) {
                    let end = min(i + escape.unicodeScalars.count + 1, length)
                    if maskStrings { blank(i, end) }
                    i = end
                    continue
                }
                let closing = (isMultiline ? "\"\"\"" : "\"") + String(repeating: "#", count: hashes)
                if matchesPrefix(scalars, at: i, closing) {
                    let count = closing.unicodeScalars.count
                    if maskStrings { blank(i, i + count) }
                    stack.removeLast()
                    i += count
                    continue
                }
                if maskStrings { blank(i, i + 1) }
                i += 1
            }
        }

        return String(String.UnicodeScalarView(out))
    }

    private static func firstMatch(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) throws -> NSRange? {
        let regex = try NSRegularExpression(pattern: pattern, options: options)
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: fullRange)?.range
    }

    @Test("Per-provider ACPCapabilities.launchSpacing defaults and overrides")
    func perProviderLaunchSpacingDefaultsAndOverrides() {
        #expect(ACPCapabilities().launchSpacing == 0)
        #expect(ProviderKind.opencode.acpCapabilities.launchSpacing == 1.5)

        let unthrottledProviders: [ProviderKind] = [
            .antigravity,
            .kimi,
            .grok,
            .dsh,
            .minimaxCode,
            .commandcode,
            .devin,
        ]
        for provider in unthrottledProviders {
            #expect(
                provider.acpCapabilities.launchSpacing == 0,
                "ProviderKind.\(provider.rawValue).acpCapabilities.launchSpacing must be 0"
            )
        }
    }

    @Test("20 concurrent antigravity + 20 concurrent kimi waits complete under 0.25s")
    func concurrentUnthrottledWaitsCompleteQuickly() async {
        ACPLaunchGates.resetForTesting()
        defer { ACPLaunchGates.resetForTesting() }

        let start = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    await ACPLaunchGates.wait(for: .antigravity)
                }
                group.addTask {
                    await ACPLaunchGates.wait(for: .kimi)
                }
            }
        }
        let elapsed = Self.elapsedSeconds(start.duration(to: ContinuousClock.now))
        #expect(
            elapsed < 0.25,
            "20 concurrent .antigravity + 20 concurrent .kimi waits took \(elapsed)s, expected < 0.25s"
        )
    }

    @Test("3 concurrent opencode waits with spacing 0.12 span >= 0.20s without blocking antigravity or kimi")
    func opencodeSpacingSerializesWithoutBlockingOtherProviders() async throws {
        ACPLaunchGates.resetForTesting()
        defer { ACPLaunchGates.resetForTesting() }

        let opencodeStart = ContinuousClock.now
        let (opencodeFinishes, agyElapsed, kimiElapsed) = await withTaskGroup(
            of: ProbeOutcome.self
        ) { group -> ([ContinuousClock.Instant], Double, Double) in
            for _ in 0..<3 {
                group.addTask {
                    await ACPLaunchGates.wait(for: .opencode, spacing: 0.12)
                    return .opencode(ContinuousClock.now)
                }
            }
            group.addTask {
                // Brief pause so .opencode tasks have already claimed their slots and entered sleep.
                try? await Task.sleep(for: .milliseconds(20))
                let start = ContinuousClock.now
                await ACPLaunchGates.wait(for: .antigravity)
                return .antigravity(Self.elapsedSeconds(start.duration(to: ContinuousClock.now)))
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(20))
                let start = ContinuousClock.now
                await ACPLaunchGates.wait(for: .kimi, spacing: 0.12)
                return .kimi(Self.elapsedSeconds(start.duration(to: ContinuousClock.now)))
            }

            var finishes: [ContinuousClock.Instant] = []
            var agyDuration: Double = .infinity
            var kimiDuration: Double = .infinity
            for await outcome in group {
                switch outcome {
                case .opencode(let finishedAt):
                    finishes.append(finishedAt)
                case .antigravity(let duration):
                    agyDuration = duration
                case .kimi(let duration):
                    kimiDuration = duration
                }
            }
            return (finishes, agyDuration, kimiDuration)
        }

        #expect(opencodeFinishes.count == 3)
        let latestOpencode = try #require(opencodeFinishes.max())
        let opencodeSpan = Self.elapsedSeconds(opencodeStart.duration(to: latestOpencode))
        #expect(
            opencodeSpan >= 0.20,
            "3 concurrent .opencode waits (spacing 0.12s) spanned \(opencodeSpan)s, expected >= 0.20s"
        )
        #expect(
            agyElapsed < 0.05,
            "Concurrent .antigravity wait while .opencode gated took \(agyElapsed)s, expected < 0.05s"
        )
        #expect(
            kimiElapsed < 0.05,
            "Concurrent .kimi wait (spacing 0.12s) while .opencode gated took \(kimiElapsed)s, expected < 0.05s"
        )
    }

    @Test("resetForTesting clears booked opencode slot so next wait finishes under 0.05s")
    func resetForTestingClearsBookedOpencodeSlot() async {
        ACPLaunchGates.resetForTesting()
        defer { ACPLaunchGates.resetForTesting() }

        await ACPLaunchGates.wait(for: .opencode, spacing: 0.20)
        ACPLaunchGates.resetForTesting()
        let afterResetStart = ContinuousClock.now
        await ACPLaunchGates.wait(for: .opencode, spacing: 0.20)
        let afterResetElapsed = Self.elapsedSeconds(afterResetStart.duration(to: ContinuousClock.now))
        #expect(
            afterResetElapsed < 0.05,
            "First .opencode wait after resetForTesting() took \(afterResetElapsed)s, expected < 0.05s"
        )
    }

    @Test("Structural wiring guards in ACPSession.swift and ACPCapabilities.swift")
    func structuralWiringGuards() throws {
        let acpSrc = try RepositorySource.read("Tivano/Services/Providers/ACPSession.swift")
        let capSrc = try RepositorySource.read("Tivano/Services/Providers/ACPCapabilities.swift")

        let acpMasked = Self.maskSwiftCommentsAndStrings(acpSrc, maskStrings: true)

        let staticLaunchGateMatch = try Self.firstMatch(#"\bstatic\s+(?:let|var)\s+launchGate\b"#, in: acpMasked)
        #expect(
            staticLaunchGateMatch == nil,
            "ACPSession.swift must no longer declare a global static launchGate"
        )
        let selfLaunchGateMatch = try Self.firstMatch(#"\bSelf\.launchGate\b"#, in: acpMasked)
        #expect(
            selfLaunchGateMatch == nil,
            "ACPSession.swift must no longer reference Self.launchGate"
        )
        let actorLaunchGateMatch = try Self.firstMatch(#"\bactor\s+ACPLaunchGate\b"#, in: acpMasked)
        #expect(
            actorLaunchGateMatch == nil,
            "ACPSession.swift must no longer declare a single-gate actor ACPLaunchGate"
        )

        let startBody = try #require(
            RepositorySource.extractBracedBlock(in: acpMasked, marker: "func start(applyingSelection: Bool)"),
            "ACPSession.swift missing unique func start(applyingSelection: Bool) block"
        )
        let waitMatch = try Self.firstMatch(
            #"\bawait\s+ACPLaunchGates\.wait\(\s*for:\s*configuration\.provider\s*\)"#,
            in: startBody
        )
        let waitRange = try #require(
            waitMatch,
            "ACPSession.start(applyingSelection:) must call await ACPLaunchGates.wait(for: configuration.provider)"
        )
        let stdioMatch = try Self.firstMatch(#"\bStdioProcess\s*\("#, in: startBody)
        let stdioRange = try #require(
            stdioMatch,
            "ACPSession.start(applyingSelection:) is missing StdioProcess( launch site"
        )
        #expect(
            waitRange.location < stdioRange.location,
            "ACPSession.start(applyingSelection:) must await ACPLaunchGates.wait(for: configuration.provider) before StdioProcess("
        )

        let capMasked = Self.maskSwiftCommentsAndStrings(capSrc, maskStrings: true)
        let capStruct = try #require(
            RepositorySource.extractBracedBlock(in: capMasked, marker: "struct ACPCapabilities"),
            "ACPCapabilities.swift missing unique struct ACPCapabilities block"
        )
        let launchSpacingMatch = try Self.firstMatch(#"\bvar\s+launchSpacing\b"#, in: capStruct)
        #expect(
            launchSpacingMatch != nil,
            "ACPCapabilities.swift: struct ACPCapabilities must define launchSpacing"
        )
        let gatesTypeMatch = try Self.firstMatch(#"\b(?:enum|actor|struct|class)\s+ACPLaunchGates\b"#, in: capMasked)
        #expect(
            gatesTypeMatch != nil,
            "ACPCapabilities.swift must define ACPLaunchGates"
        )
        let waitDeclMatch = try Self.firstMatch(#"\bfunc\s+wait\s*\(\s*for\b"#, in: capMasked)
        #expect(
            waitDeclMatch != nil,
            "ACPCapabilities.swift: ACPLaunchGates must define wait(for:...)"
        )
        let resetDeclMatch = try Self.firstMatch(#"\bfunc\s+resetForTesting\s*\(\s*\)"#, in: capMasked)
        #expect(
            resetDeclMatch != nil,
            "ACPCapabilities.swift: ACPLaunchGates must define resetForTesting()"
        )
    }
}
