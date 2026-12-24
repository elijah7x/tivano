// Streams replies through the production MarkdownView in a window that is never shown.
// An out-of-range lookup in the view body traps, which fails the check.
import AppKit
import SwiftUI

@MainActor
@Observable
final class Feed {
    var text = ""
    var streaming = true
}

struct Stage: View {
    let feed: Feed
    let proseRuns: Bool

    var body: some View {
        MarkdownView(text: feed.text, isStreaming: feed.streaming)
            .environment(\.markdownProseRuns, proseRuns)
            .environment(\.markdownLinkBase, NSTemporaryDirectory())
            .frame(width: 480, alignment: .topLeading)
    }
}

/// Small repeatable generator, so a failure names a seed that replays it.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

let pieces = [
    "A plain paragraph with `Sources/App/main.swift` in it.",
    "另一个段落，带有[链接](docs/guide.md)。",
    "## A heading",
    "- one\n- two\n  - nested",
    "1. first\n2. second",
    "```swift\nlet value = 1\n```",
    "| a | b |\n| --- | --- |\n| 1 | 2 |",
    "> A quoted line",
    "---",
]

@MainActor
func settle(_ view: NSView) {
    view.needsLayout = true
    view.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
    view.layoutSubtreeIfNeeded()
}

@MainActor
func stream(_ blocks: [String], proseRuns: Bool, label: String) {
    // Written before rendering: a trap leaves this line as the last output.
    FileHandle.standardOutput.write(Data("render \(label)\n".utf8))
    let feed = Feed()
    let host = NSHostingView(rootView: Stage(feed: feed, proseRuns: proseRuns))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 800),
                          styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    var text = ""
    for block in blocks {
        // Half a block first: an open fence or table row parses differently from a closed one.
        let cut = block.index(block.startIndex, offsetBy: block.count / 2)
        let lead = text.isEmpty ? "" : "\n\n"
        feed.text = text + lead + block[..<cut]
        settle(host)
        text += lead + block
        feed.text = text
        settle(host)
    }
    feed.streaming = false
    settle(host)
    guard host.fittingSize.height > 10 else {
        print("FAIL \(label): nothing was laid out")
        exit(1)
    }
    window.contentView = nil
    window.close()
}

MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.prohibited)
    // The 3.5.0 crash: two paragraphs merge into one segment, then any other block follows.
    for (index, piece) in pieces.enumerated().dropFirst(2) {
        for proseRuns in [true, false] {
            stream([pieces[0], pieces[1], piece], proseRuns: proseRuns, label: "merged-then-\(index) proseRuns=\(proseRuns)")
        }
    }
    for seed in 1...40 {
        var random = Seeded(state: UInt64(seed))
        let blocks = (0..<Int.random(in: 2...9, using: &random)).map { _ in
            // Paragraphs weigh more, so runs of them merge often.
            Bool.random(using: &random) ? pieces[Int.random(in: 0...1, using: &random)] : pieces.randomElement(using: &random)!
        }
        stream(blocks, proseRuns: seed % 4 != 0, label: "seed-\(seed)")
    }
    // Counts no real provider sends, but a bad response or a damaged save can hold.
    FileHandle.standardOutput.write(Data("provider counts\n".utf8))
    var spend = TokenSpend(provider: .pi, totalTokens: .max, inputTokens: .max)
    spend.merge(TokenSpend(provider: .pi, totalTokens: .max, inputTokens: 1))
    let usage = ContextUsage(usedTokens: 100_000_000_000_000_000, windowTokens: 1)
    guard spend.totalTokens == .max, spend.inputTokens == .max, 2.addingClamped(3) == 5,
          Int.min.addingClamped(-1) == .min,
          ContextUsage.percent(usage.fraction ?? 0) == 1_000_000, ContextUsage.percent(.nan) == 0,
          ContextUsage.percent(0.429) == 42,
          (0...100).allSatisfy({ ContextUsage.percent(Double($0) / 100, rounded: true) == $0 }) else {
        print("FAIL provider counts")
        exit(1)
    }
    print("PASS markdown stream render")
}
