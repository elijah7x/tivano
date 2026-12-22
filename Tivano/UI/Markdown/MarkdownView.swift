import AppKit
import SwiftUI

enum MarkdownSegment: Equatable, Sendable {
    case prose([MarkdownBlock])
    case block(MarkdownBlock)
}

@MainActor
@Observable
private final class StreamingParseCoordinator {
    @ObservationIgnored private var result: (text: String, parse: MarkdownParser.Parse)?
    /// Bumped only when a parse finished off the main thread lands, so the view redraws
    /// with it even if no more text arrives; the synchronous path writes nothing observed.
    private var landed = 0
    @ObservationIgnored private var requested: String?
    @ObservationIgnored private var pending: String?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var generation = 0

    func parse(_ text: String) -> (blocks: [MarkdownBlock], stable: Int, generation: Int) {
        _ = landed
        if requested != text {
            if let requested, !text.utf8.starts(with: requested.utf8) {
                generation &+= 1
                result = nil
            }
            requested = text
            let tailSize = text.utf8.count - (result?.parse.restart ?? 0)
            if tailSize <= 4096 {
                pending = nil
                let parsed = MarkdownParser.parse(text, extending: result)
                result = (text, parsed)
                MarkdownView.rememberStreamingParse(text, parsed)
            } else {
                pending = text
                startNext()
            }
        }
        return (result?.parse.blocks ?? [], result?.parse.stable ?? 0, generation)
    }

    private func startNext() {
        guard !running, let text = pending else { return }
        pending = nil
        guard text != result?.text else { return }
        running = true
        let previous = result
        let generation = generation
        Task { [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) {
                MarkdownParser.parse(text, extending: previous)
            }.value
            guard let self else { return }
            self.running = false
            // Append-only streams may outpace parsing indefinitely. Publish a completed
            // prefix, but never overwrite a newer synchronous parse or another text generation.
            if self.generation == generation,
               let requested = self.requested, requested.utf8.starts(with: text.utf8),
               self.result == nil || text.utf8.count > (self.result?.text.utf8.count ?? 0) {
                self.result = (text, parsed)
                MarkdownView.rememberStreamingParse(text, parsed)
                self.landed &+= 1
            }
            self.startNext()
        }
    }
}

private enum StreamingMarkdownSegment: Identifiable {
    case paragraphs(start: Int, end: Int, texts: [String])
    case block(index: Int, block: MarkdownBlock)

    var id: String {
        switch self {
        case .paragraphs(let start, _, _): "p-\(start)"
        case .block(let index, _): "b-\(index)"
        }
    }
}

@MainActor
private enum MarkdownMemoryPressure {
    private static var observer: (any NSObjectProtocol)?

    static func armIfNeeded() {
        MarkdownIdleTrim.armIfNeeded()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .memoryPressure, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                MarkdownView.clearCaches()
                MarkdownBlockView.clearCaches()
                RichLink.clearCaches()
                FaviconCache.clearCache()
                ProseRunRepresentable.clearCache()
                LinkParagraphView.clearCache()
                TableBlock.clearCache()
            }
        }
    }
}

/// Drops the older generation of the Markdown and prose caches after 5 minutes of
/// inactivity or no user input. Runs at most once a minute, skips while any message is
/// streaming, and never mutates views on screen.
@MainActor
private enum MarkdownIdleTrim {
    static let idleThreshold: TimeInterval = 300
    static let checkInterval: TimeInterval = 60

    private static var timer: Timer?
    private static var resignObserver: (any NSObjectProtocol)?
    private static var activeObserver: (any NSObjectProtocol)?
    private static var inactiveSince: TimeInterval?
    private static var activeStreamingCount = 0
    private static var lastStreamingActivity: TimeInterval = -.infinity
    private static var hasTrimmedCurrentIdle = false

    static func armIfNeeded() {
        guard timer == nil else { return }
        if NSApp?.isActive == false {
            inactiveSince = ProcessInfo.processInfo.systemUptime
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if inactiveSince == nil {
                    inactiveSince = ProcessInfo.processInfo.systemUptime
                }
            }
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                inactiveSince = nil
                hasTrimmedCurrentIdle = false
            }
        }
        let repeating = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { _ in
            MainActor.assumeIsolated {
                tick()
            }
        }
        repeating.tolerance = 15
        timer = repeating
    }

    static func beginStreaming() {
        armIfNeeded()
        activeStreamingCount += 1
        lastStreamingActivity = ProcessInfo.processInfo.systemUptime
        hasTrimmedCurrentIdle = false
    }

    static func endStreaming() {
        activeStreamingCount = max(0, activeStreamingCount - 1)
        lastStreamingActivity = ProcessInfo.processInfo.systemUptime
    }

    static func noteStreamingActivity() {
        lastStreamingActivity = ProcessInfo.processInfo.systemUptime
        hasTrimmedCurrentIdle = false
    }

    private static func tick() {
        guard activeStreamingCount == 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastStreamingActivity >= checkInterval else { return }
        let inactiveFor = inactiveSince.map { now - $0 } ?? 0
        let sinceInput = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: MarkdownView.anyInputEvent)
        guard inactiveFor >= idleThreshold || sinceInput >= idleThreshold else {
            hasTrimmedCurrentIdle = false
            return
        }
        guard !hasTrimmedCurrentIdle else { return }
        hasTrimmedCurrentIdle = true
        MarkdownView.trimOlderGeneration()
        MarkdownBlockView.trimOlderGeneration()
        RichLink.trimOlderGeneration()
        ProseRunRepresentable.trimOlderGeneration()
        LinkParagraphView.trimOlderGeneration()
        TableBlock.trimOlderGeneration()
    }
}

struct MarkdownView: View, Equatable {
    let text: String
    static let warmCandidateLimit = 96
    static let warmScanLimit = 384
    static let warmBatchLimit = 24
    /// True while the text is still arriving. A streaming message parses through a slot of
    /// its own instead of the shared cache: it changes on every flush, and each of those
    /// would otherwise take a cache entry away from a finished message that scrolling back
    /// through the thread will ask for again.
    var isStreaming = false
    /// Separate finished texts shown as one: each is parsed on its own (a list or an open
    /// code fence never runs into the next), then their blocks render together so prose
    /// across them lands in one native text view and selects as one. `text` stays the
    /// joined text for copying and equality.
    var parts: [String]? = nil
    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownProseRuns) private var proseRuns
    @Environment(\.markdownLinkBase) private var markdownLinkBase
    @State private var sawStreaming = false
    @State private var countedStreaming = false
    @State private var streamingCoordinator = StreamingParseCoordinator()

    /// Equal text renders equally, so finished replies are skipped entirely while a
    /// new reply streams or the timeline rebuilds around them.
    nonisolated static func == (lhs: MarkdownView, rhs: MarkdownView) -> Bool {
        lhs.text == rhs.text && lhs.isStreaming == rhs.isStreaming && lhs.parts == rhs.parts
    }

    nonisolated static func canMergeIntoProseRun(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .heading, .paragraph:
            true
        case .list(_, _, let items):
            items.allSatisfy { $0.children.allSatisfy(canMergeIntoProseRun) }
        case .quote, .code, .table, .image, .rule:
            false
        }
    }

    nonisolated static func segments(_ blocks: [MarkdownBlock]) -> [MarkdownSegment] {
        var out: [MarkdownSegment] = []
        var run: [MarkdownBlock] = []
        func close() {
            if !run.isEmpty {
                out.append(.prose(run))
                run = []
            }
        }
        for block in blocks {
            if canMergeIntoProseRun(block) {
                run.append(block)
            } else {
                close()
                out.append(.block(block))
            }
        }
        close()
        return out
    }

    static func interBlockGap(after previous: MarkdownBlock, before next: MarkdownBlock, pointSize: CGFloat) -> CGFloat {
        var total: CGFloat
        if case .heading(let level, _) = previous {
            total = TypeScale.proseHeadingBottomSpacing(pointSize, level: level)
        } else {
            total = TypeScale.proseParagraphSpacing(pointSize)
        }
        if case .heading(let nextLevel, _) = next {
            total += TypeScale.proseHeadingTopExtra(pointSize, level: nextLevel)
        }
        return total
    }

    private static func firstBlock(in segment: MarkdownSegment) -> MarkdownBlock? {
        switch segment {
        case .prose(let run): run.first
        case .block(let block): block
        }
    }

    private static func lastBlock(in segment: MarkdownSegment) -> MarkdownBlock? {
        switch segment {
        case .prose(let run): run.last
        case .block(let block): block
        }
    }

    private static func firstBlock(in segment: StreamingMarkdownSegment, blocks: [MarkdownBlock]) -> MarkdownBlock? {
        switch segment {
        case .paragraphs(let start, _, _): blocks.indices.contains(start) ? blocks[start] : nil
        case .block(_, let block): block
        }
    }

    private static func lastBlock(in segment: StreamingMarkdownSegment, blocks: [MarkdownBlock]) -> MarkdownBlock? {
        switch segment {
        case .paragraphs(_, let end, _): blocks.indices.contains(end) ? blocks[end] : nil
        case .block(_, let block): block
        }
    }

    private static func streamingSegments(_ blocks: [MarkdownBlock], mergeParagraphs: Bool) -> [StreamingMarkdownSegment] {
        var out: [StreamingMarkdownSegment] = []
        var runStart = 0
        var runTexts: [String] = []
        func close(at end: Int) {
            if !runTexts.isEmpty {
                out.append(.paragraphs(start: runStart, end: end, texts: runTexts))
                runTexts = []
            }
        }
        for (index, block) in blocks.enumerated() {
            if case .paragraph(let text) = block {
                if mergeParagraphs {
                    if runTexts.isEmpty { runStart = index }
                    runTexts.append(text)
                } else {
                    out.append(.paragraphs(start: index, end: index, texts: [text]))
                }
            } else {
                close(at: index - 1)
                out.append(.block(index: index, block: block))
            }
        }
        close(at: blocks.count - 1)
        return out
    }

    /// The lead's delegation card has faded out in place by the time its block leaves the
    /// reply (see `ThreadRuntime.holdSentDelegationBlock`), so it goes without a transition
    /// of its own and the text below closes up without animation: a removal that glided the
    /// card over that text drew it as a ghost. Every other block comes and goes with the soft appear.
    private static func transition(for block: MarkdownBlock) -> AnyTransition {
        if case .code(let language, _, let fence) = block,
           let info = language?.lowercased(),
           Self.isDelegationFence(info: info, fence: fence) {
            return .asymmetric(insertion: .softAppear, removal: .identity)
        }
        return .softAppear
    }

    /// The info strings the delegation card wears: streaming or read, sent, and fading out.
    static func isDelegationInfo(_ info: String) -> Bool {
        info == "hydra"
            || info == "chimera"
            || info == "hydra-sent"
            || info == "chimera-sent"
            || info == "hydra-leaving"
            || info == "chimera-leaving"
    }

    /// Only exact triple-backtick openers are dispatched by `HydraPrompts`; tilde fences and
    /// four-or-more-backtick fences remain ordinary code examples.
    static func isDelegationFence(info: String, fence: String) -> Bool {
        fence == "```" && isDelegationInfo(info)
    }

    /// Whether a delegation fence has already been dispatched and is holding or fading out.
    static func isSentDelegationInfo(_ info: String) -> Bool {
        info == "hydra-sent"
            || info == "chimera-sent"
            || info == "hydra-leaving"
            || info == "chimera-leaving"
    }

    /// Whether a sent delegation card is currently fading out before removal.
    static func isLeavingDelegationInfo(_ info: String) -> Bool {
        info == "hydra-leaving" || info == "chimera-leaving"
    }

    private nonisolated static func mayHaveLocalPathReference(_ source: String) -> Bool {
        source.contains("/") || source.contains("file://") || source.contains("](")
    }

    private nonisolated static func collectBlockDirectories(
        _ block: MarkdownBlock,
        base: String?,
        into directories: inout [String]
    ) {
        switch block {
        case .paragraph(let text), .heading(_, let text):
            MarkdownLinkTarget.collectResolvedDirectories(in: text, base: base, into: &directories)
        case .list(_, _, let items):
            for item in items {
                if !item.text.isEmpty {
                    MarkdownLinkTarget.collectResolvedDirectories(in: item.text, base: base, into: &directories)
                }
                for child in item.children {
                    collectBlockDirectories(child, base: base, into: &directories)
                }
            }
        case .quote(let inner):
            for child in inner {
                collectBlockDirectories(child, base: base, into: &directories)
            }
        case .table(let header, _, let rows):
            for cell in header {
                MarkdownLinkTarget.collectResolvedDirectories(in: cell, base: base, into: &directories)
            }
            for row in rows {
                for cell in row {
                    MarkdownLinkTarget.collectResolvedDirectories(in: cell, base: base, into: &directories)
                }
            }
        case .code, .image, .rule:
            break
        }
    }

    @MainActor
    private static func collectCachedTextDirectories(
        _ source: String,
        base: String?,
        into directories: inout [String],
        probes: inout [MarkdownLinkTarget.CodePathProbe]
    ) {
        guard mayHaveLocalPathReference(source) else { return }
        let (_, textProbes) = RichLink.prettyAttributedWithProbes(
            source,
            streaming: false,
            linkBase: base,
            contextDirectories: &directories
        )
        if !textProbes.isEmpty {
            probes.append(contentsOf: textProbes)
        }
    }

    @MainActor
    private static func collectCachedBlockDirectories(
        _ block: MarkdownBlock,
        base: String?,
        into directories: inout [String],
        probes: inout [MarkdownLinkTarget.CodePathProbe]
    ) {
        switch block {
        case .paragraph(let text), .heading(_, let text):
            collectCachedTextDirectories(text, base: base, into: &directories, probes: &probes)
        case .list(_, _, let items):
            for item in items {
                if !item.text.isEmpty {
                    collectCachedTextDirectories(item.text, base: base, into: &directories, probes: &probes)
                }
                for child in item.children {
                    collectCachedBlockDirectories(child, base: base, into: &directories, probes: &probes)
                }
            }
        case .quote(let inner):
            for child in inner {
                collectCachedBlockDirectories(child, base: base, into: &directories, probes: &probes)
            }
        case .table(let header, _, let rows):
            for cell in header {
                collectCachedTextDirectories(cell, base: base, into: &directories, probes: &probes)
            }
            for row in rows {
                for cell in row {
                    collectCachedTextDirectories(cell, base: base, into: &directories, probes: &probes)
                }
            }
        case .code, .image, .rule:
            break
        }
    }

    @MainActor
    private static func cachedSegmentContextDirectories(
        for keyText: String,
        segments: [MarkdownSegment],
        base: String?
    ) -> [[String]] {
        guard segments.count > 1 else { return Array(repeating: [], count: segments.count) }
        MarkdownMemoryPressure.armIfNeeded()
        let key = SegmentContextKey(text: keyText, linkBase: base, assetGeneration: RichLink.assetGeneration)
        if let hit = segmentContextCache.value(for: key),
           hit.contexts.count == segments.count,
           MarkdownLinkTarget.areProbesValid(hit.probes) {
            return hit.contexts
        }
        var out: [[String]] = []
        out.reserveCapacity(segments.count)
        var directories: [String] = []
        var probes: [MarkdownLinkTarget.CodePathProbe] = []
        for segment in segments {
            out.append(directories)
            switch segment {
            case .prose(let run):
                for block in run {
                    collectCachedBlockDirectories(block, base: base, into: &directories, probes: &probes)
                }
            case .block(let block):
                collectCachedBlockDirectories(block, base: base, into: &directories, probes: &probes)
            }
        }
        let cost = max(64, keyText.utf8.count + out.reduce(0) { $0 + $1.reduce(0) { $0 + $1.utf8.count + 16 } })
        segmentContextCache.insert(CachedSegmentContexts(contexts: out, probes: probes), for: key, cost: cost)
        return out
    }

    private static func streamingSegmentContextDirectories(
        for segments: [StreamingMarkdownSegment],
        base: String?
    ) -> [[String]] {
        guard segments.count > 1 else { return Array(repeating: [], count: segments.count) }
        var out: [[String]] = []
        out.reserveCapacity(segments.count)
        var directories: [String] = []
        for segment in segments {
            out.append(directories)
            switch segment {
            case .paragraphs(_, _, let texts):
                for text in texts {
                    MarkdownLinkTarget.collectResolvedDirectories(in: text, base: base, into: &directories)
                }
            case .block(_, let block):
                collectBlockDirectories(block, base: base, into: &directories)
            }
        }
        return out
    }

    /// The directories that resolve a segment's relative links. They only decide which file
    /// paths become links, so a position that does not match loses links, never the app.
    private static func contextDirectories(_ contexts: [[String]], at position: Int) -> [String] {
        assert(contexts.indices.contains(position), "No link context for position \(position) of \(contexts.count)")
        return contexts.indices.contains(position) ? contexts[position] : []
    }

    private static func blockContextDirectories(
        for blocks: [MarkdownBlock],
        base: String?
    ) -> [[String]] {
        guard blocks.count > 1 else { return Array(repeating: [], count: blocks.count) }
        var out: [[String]] = []
        out.reserveCapacity(blocks.count)
        var directories: [String] = []
        for block in blocks {
            out.append(directories)
            collectBlockDirectories(block, base: base, into: &directories)
        }
        return out
    }

    var body: some View {
        // While the text streams, the parse also says how many of its leading blocks are
        // final; those are the ones a flush cannot change, and the views for them are
        // compared by that fact alone (see `MarkdownBlockView.settled`).
        let parse = isStreaming ? streamingCoordinator.parse(text)
            : (blocks: parts.map { $0.flatMap(Self.blocks(for:)) } ?? Self.blocks(for: text), stable: 0, generation: 0)
        let blocks = parse.blocks
        let stable = parse.stable
        let last = blocks.count - 1
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        Group {
        if !isStreaming && !sawStreaming && proseRuns {
            // Parts get their own key: the joined text alone may parse differently.
            let segmentKey = parts.map { "\u{0}parts\u{0}" + $0.joined(separator: "\u{0}") } ?? text
            let segments = Self.cachedSegments(for: segmentKey, blocks: blocks)
            let contexts = Self.cachedSegmentContextDirectories(for: segmentKey, segments: segments, base: markdownLinkBase)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    let topGap: CGFloat = {
                        guard index > 0,
                              let prevLastBlock = Self.lastBlock(in: segments[index - 1]),
                              let currFirstBlock = Self.firstBlock(in: segment) else { return 0 }
                        return Self.interBlockGap(after: prevLastBlock, before: currFirstBlock, pointSize: resolvedSize)
                    }()
                    Group {
                        switch segment {
                        case .prose(let run):
                            ProseRunView(blocks: run, contextDirectories: Self.contextDirectories(contexts, at: index))
                                .equatable()
                        case .block(let block):
                            MarkdownBlockView(block: block, contextDirectories: Self.contextDirectories(contexts, at: index))
                                .equatable()
                                .transition(Self.transition(for: block))
                        }
                    }
                    .padding(.top, topGap)
                }
            }
            .environment(\.markdownVeiled, isStreaming)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if isStreaming || sawStreaming {
            let streamSegments = Self.streamingSegments(blocks, mergeParagraphs: proseRuns)
            let contexts = Self.streamingSegmentContextDirectories(for: streamSegments, base: markdownLinkBase)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(streamSegments.enumerated()), id: \.element.id) { position, segment in
                    let topGap: CGFloat = {
                        guard position > 0,
                              let prevLastBlock = Self.lastBlock(in: streamSegments[position - 1], blocks: blocks),
                              let currFirstBlock = Self.firstBlock(in: segment, blocks: blocks) else { return 0 }
                        return Self.interBlockGap(after: prevLastBlock, before: currFirstBlock, pointSize: resolvedSize)
                    }()
                    Group {
                        switch segment {
                        case .paragraphs(_, let end, let texts):
                            StreamingProseRunView(
                                paragraphs: texts,
                                isStreamingTail: isStreaming && end == last,
                                settled: end < stable,
                                generation: parse.generation,
                                contextDirectories: Self.contextDirectories(contexts, at: position)
                            )
                            .equatable()
                            .transition(.softAppear)
                        // The block's index counts parsed blocks. Merged paragraphs leave fewer
                        // segments than blocks, so it must never look anything up by segment.
                        case .block(let blockIndex, let block):
                            MarkdownBlockView(block: block, settled: blockIndex < stable, generation: parse.generation, contextDirectories: Self.contextDirectories(contexts, at: position))
                                .equatable()
                                // Only the block still being written is streaming; the ones above it are
                                // settled and cache like any finished text.
                                .environment(\.markdownStreaming, isStreaming && blockIndex == last)
                                .transition(Self.transition(for: block))
                        }
                    }
                    .padding(.top, topGap)
                }
            }
            // Every block of a streaming reply veils what arrives (see `StreamVeil`), not only
            // the last: a paragraph that just closed keeps dissolving its tail instead of
            // snapping the moment the next block starts.
            .environment(\.markdownVeiled, isStreaming)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear { if isStreaming { sawStreaming = true } }
            .onDisappear { sawStreaming = false }
        } else {
            let contexts = Self.blockContextDirectories(for: blocks, base: markdownLinkBase)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    MarkdownBlockView(block: block, contextDirectories: Self.contextDirectories(contexts, at: index))
                        .equatable()
                        .transition(Self.transition(for: block))
                        .padding(.top, index == 0 ? 0 : Self.interBlockGap(after: blocks[index - 1], before: block, pointSize: resolvedSize))
                }
            }
            .environment(\.markdownVeiled, false)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        }
        .onAppear {
            syncStreamingActivity(isStreaming)
        }
        .onChange(of: isStreaming) { wasStreaming, streaming in
            if streaming { sawStreaming = true }
            syncStreamingActivity(streaming)
            if wasStreaming && !streaming {
                Self.releaseStreamingSlots(for: text, blocks: Self.blocks(for: text), linkBase: markdownLinkBase)
            }
        }
        .onDisappear {
            syncStreamingActivity(false)
        }
    }

    private func syncStreamingActivity(_ streaming: Bool) {
        if streaming && !countedStreaming {
            countedStreaming = true
            MarkdownIdleTrim.beginStreaming()
        } else if !streaming && countedStreaming {
            countedStreaming = false
            MarkdownIdleTrim.endStreaming()
        }
    }

    private struct WarmedBaseKey: Hashable {
        let text: String
        let linkBase: String?
    }

    private struct SegmentContextKey: Hashable {
        let text: String
        let linkBase: String?
        let assetGeneration: Int
    }

    private struct CachedSegmentContexts {
        let contexts: [[String]]
        let probes: [MarkdownLinkTarget.CodePathProbe]
    }

    private struct WarmInput: Sendable {
        let text: String
        let blocks: [MarkdownBlock]?
    }

    private struct WarmInlineKey: Hashable {
        let source: String
        let contextDirectories: [String]
    }

    private struct WarmInlineEntry: Sendable {
        let source: String
        let pretty: AttributedString
        let contextDirectories: [String]
        let probes: [MarkdownLinkTarget.CodePathProbe]
        let resultingContextDirectories: [String]
    }

    private struct WarmParsedMessage: Sendable {
        let text: String
        let blocks: [MarkdownBlock]
        let segments: [MarkdownSegment]
        let segmentContexts: [[String]]?
        let segmentContextProbes: [MarkdownLinkTarget.CodePathProbe]
        let inline: [WarmInlineEntry]
    }

    /// `kCGAnyInputEventType`, which Quartz leaves out of the Swift enum.
    fileprivate static let anyInputEvent = CGEventType(rawValue: ~0)!

    private static let blockCacheLimit = 800
    private static let blockCacheCostLimit = 6 * 1024 * 1024
    private static let blockCacheEntryCostLimit = 2 * 1024 * 1024
    private static let segmentCacheLimit = 800
    private static let segmentCacheCostLimit = 6 * 1024 * 1024
    private static let segmentCacheEntryCostLimit = 2 * 1024 * 1024
    private static let warmedBaseCacheLimit = 800
    private static let warmedBaseCacheCostLimit = 2 * 1024 * 1024
    private static let warmedBaseCacheEntryCostLimit = 256 * 1024
    private static let segmentContextCacheLimit = 800
    private static let segmentContextCacheCostLimit = 2 * 1024 * 1024
    private static let segmentContextCacheEntryCostLimit = 256 * 1024

    /// Parsed blocks by source. Rows are rebuilt as they scroll into view, but a finished
    /// message parses to the same blocks, so each distinct text parses once.
    @MainActor private static var blockCache = RecentCache<String, [MarkdownBlock]>(limit: blockCacheLimit, costLimit: blockCacheCostLimit, entryCostLimit: blockCacheEntryCostLimit)
    @MainActor private static var segmentCache = RecentCache<String, [MarkdownSegment]>(limit: segmentCacheLimit, costLimit: segmentCacheCostLimit, entryCostLimit: segmentCacheEntryCostLimit)
    @MainActor private static var warmedBaseCache = RecentCache<WarmedBaseKey, Bool>(limit: warmedBaseCacheLimit, costLimit: warmedBaseCacheCostLimit, entryCostLimit: warmedBaseCacheEntryCostLimit)
    @MainActor private static var segmentContextCache = RecentCache<SegmentContextKey, CachedSegmentContexts>(limit: segmentContextCacheLimit, costLimit: segmentContextCacheCostLimit, entryCostLimit: segmentContextCacheEntryCostLimit)
    /// Latest parses supplied by streaming coordinators, newest last, for reuse when
    /// streaming ends. Slots let a lead and its heads retain their parses together.
    @MainActor private static var streamingParses: [(text: String, parse: MarkdownParser.Parse, cost: Int)] = []
    @MainActor private static var streamingParsesCost = 0
    /// Enough for a lead and a whole team of heads streaming in its panel at once. With
    /// four slots, twenty heads evicted each other's parse on every flush and every
    /// render parsed its reply from the start again, on the main thread.
    nonisolated fileprivate static let streamingSlots = 48
    private static let streamingParsesCostLimit = 4 * 1024 * 1024
    private static let streamingParsesEntryCostLimit = 2 * 1024 * 1024

    @MainActor
    fileprivate static func clearSegmentContextCache() {
        segmentContextCache = RecentCache<SegmentContextKey, CachedSegmentContexts>(limit: segmentContextCacheLimit, costLimit: segmentContextCacheCostLimit, entryCostLimit: segmentContextCacheEntryCostLimit)
    }

    @MainActor
    fileprivate static func clearWarmedBaseCache() {
        warmedBaseCache = RecentCache<WarmedBaseKey, Bool>(limit: warmedBaseCacheLimit, costLimit: warmedBaseCacheCostLimit, entryCostLimit: warmedBaseCacheEntryCostLimit)
    }

    @MainActor
    fileprivate static func clearCaches() {
        blockCache = RecentCache<String, [MarkdownBlock]>(limit: blockCacheLimit, costLimit: blockCacheCostLimit, entryCostLimit: blockCacheEntryCostLimit)
        segmentCache = RecentCache<String, [MarkdownSegment]>(limit: segmentCacheLimit, costLimit: segmentCacheCostLimit, entryCostLimit: segmentCacheEntryCostLimit)
        clearWarmedBaseCache()
        clearSegmentContextCache()
        streamingParses.removeAll()
        streamingParsesCost = 0
    }

    @MainActor
    fileprivate static func trimOlderGeneration() {
        blockCache.dropOlderGeneration()
        segmentCache.dropOlderGeneration()
        warmedBaseCache.dropOlderGeneration()
        segmentContextCache.dropOlderGeneration()
    }

    @MainActor
    private static func cachedSegments(for text: String, blocks: [MarkdownBlock]) -> [MarkdownSegment] {
        if let hit = segmentCache.value(for: text) { return hit }
        let built = segments(blocks)
        segmentCache.insert(built, for: text, cost: max(64, text.utf8.count * 4))
        return built
    }

    /// Pre-builds AppKit prose attributed strings for finished messages off the scroll path,
    /// pausing whenever the reader is scrolling or interacting so background warmups never drop a frame.
    @MainActor
    static func warmProseRuns(_ texts: some Sequence<String>, mentions: [HydraPersona], targets: [String: HydraMentionTarget], linkBase: String? = nil) async {
        MarkdownMemoryPressure.armIfNeeded()
        var seen = Set<String>()
        var inputWaitRemaining: TimeInterval = 3.0
        for text in texts.prefix(warmCandidateLimit) {
            guard !Task.isCancelled else { return }
            guard seen.insert(text).inserted else { continue }
            while ScrollActivity.shared.isScrolling
                || (inputWaitRemaining > 0
                    && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInputEvent) < 0.3) {
                let waitingForScroll = ScrollActivity.shared.isScrolling
                let started = CACurrentMediaTime()
                try? await Task.sleep(for: .milliseconds(waitingForScroll ? 30 : 50))
                guard !Task.isCancelled else { return }
                if !waitingForScroll {
                    inputWaitRemaining -= max(0.05, CACurrentMediaTime() - started)
                }
            }
            guard let blocks = blockCache.value(for: text) else { continue }
            let pointSize = (TypeScale.shared.content(13) * 2).rounded() / 2
            let segments = cachedSegments(for: text, blocks: blocks)
            let contexts = cachedSegmentContextDirectories(for: text, segments: segments, base: linkBase)
            for (index, segment) in segments.enumerated() {
                guard !Task.isCancelled else { return }
                if case .prose(let run) = segment {
                    _ = ProseRunRepresentable.prepare(
                        blocks: run,
                        pointSize: pointSize,
                        dimmed: false,
                        mentions: mentions,
                        targets: targets,
                        linkBase: linkBase,
                        initialContextDirectories: contextDirectories(contexts, at: index)
                    )
                }
            }
            await Task.yield()
        }
    }

    @MainActor
    fileprivate static func rememberStreamingParse(_ text: String, _ parse: MarkdownParser.Parse) {
        MarkdownMemoryPressure.armIfNeeded()
        MarkdownIdleTrim.noteStreamingActivity()
        let cost = max(64, text.utf8.count * 4)
        if let slot = streamingParses.lastIndex(where: { $0.text == text }) {
            let removed = streamingParses.remove(at: slot)
            streamingParsesCost = max(0, streamingParsesCost - removed.cost)
        } else if let slot = streamingParses.lastIndex(where: { extends($0.text, to: text) }) {
            let removed = streamingParses.remove(at: slot)
            streamingParsesCost = max(0, streamingParsesCost - removed.cost)
        }
        guard cost <= streamingParsesEntryCostLimit else { return }
        while !streamingParses.isEmpty && (streamingParses.count >= streamingSlots || streamingParsesCost + cost > streamingParsesCostLimit) {
            let evicted = streamingParses.removeFirst()
            streamingParsesCost = max(0, streamingParsesCost - evicted.cost)
        }
        streamingParses.append((text, parse, cost))
        streamingParsesCost += cost
    }

    @MainActor
    private static func collectInlineSources(_ blocks: [MarkdownBlock], into sources: inout Set<String>) {
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(_, let text):
                sources.insert(text)
            case .list(_, _, let items):
                for item in items {
                    if !item.text.isEmpty { sources.insert(item.text) }
                    collectInlineSources(item.children, into: &sources)
                }
            case .quote(let inner):
                collectInlineSources(inner, into: &sources)
            case .table(let header, _, let rows):
                for cell in header { sources.insert(MarkdownParser.normalizeTableCell(cell)) }
                for row in rows {
                    for cell in row { sources.insert(MarkdownParser.normalizeTableCell(cell)) }
                }
            case .code, .image, .rule:
                break
            }
        }
    }

    @MainActor
    fileprivate static func releaseStreamingSlots(for text: String, blocks: [MarkdownBlock], linkBase: String?) {
        streamingParses.removeAll { slot in
            guard slot.text == text || extends(slot.text, to: text) else { return false }
            streamingParsesCost = max(0, streamingParsesCost - slot.cost)
            return true
        }
        var sources: Set<String> = []
        collectInlineSources(blocks, into: &sources)
        if !sources.isEmpty {
            RichLink.releaseStreamingSlots(for: sources, linkBase: linkBase)
        }
    }

    /// Reuses a coordinator's completed streaming parse before caching finished blocks.
    @MainActor
    static func blocks(for text: String) -> [MarkdownBlock] {
        MarkdownMemoryPressure.armIfNeeded()
        if let cached = blockCache.value(for: text) { return cached }
        // A message that just finished streaming is already parsed; keep that parse.
        let parsed: [MarkdownBlock]
        if let slot = streamingParses.lastIndex(where: { $0.text == text }) {
            let removed = streamingParses.remove(at: slot)
            streamingParsesCost = max(0, streamingParsesCost - removed.cost)
            parsed = removed.parse.blocks
        } else if let slot = streamingParses.lastIndex(where: { extends($0.text, to: text) }) {
            let previous = streamingParses.remove(at: slot)
            streamingParsesCost = max(0, streamingParsesCost - previous.cost)
            parsed = MarkdownParser.parse(text, extending: (previous.text, previous.parse)).blocks
        } else {
            parsed = MarkdownParser.parse(text)
        }
        blockCache.insert(parsed, for: text, cost: max(64, text.utf8.count * 4))
        return parsed
    }

    /// Whether `text` is `earlier` with more streamed onto its end. A streamed reply only
    /// ever grows, so the head and the tail of the earlier text are compared where they
    /// sit in the new one, rather than every byte of a reply that runs to tens of
    /// kilobytes on every render.
    private static func extends(_ earlier: String, to text: String) -> Bool {
        let earlierCount = earlier.utf8.count
        let count = text.utf8.count
        guard earlierCount > 0, earlierCount < count else { return false }
        let probe = 64
        if earlierCount <= probe * 2 { return text.utf8.starts(with: earlier.utf8) }
        let earlierBytes = earlier.utf8
        let bytes = text.utf8
        if !bytes.prefix(probe).elementsEqual(earlierBytes.prefix(probe)) { return false }
        let earlierTail = earlierBytes.suffix(probe)
        let tailStart = bytes.index(bytes.startIndex, offsetBy: earlierCount - probe)
        let tailEnd = bytes.index(tailStart, offsetBy: probe)
        return bytes[tailStart..<tailEnd].elementsEqual(earlierTail)
    }

    /// Parses finished messages before their rows are built, off the main thread, so a row
    /// scrolling into view finds its blocks and its paragraphs' runs already made instead of
    /// parsing them on the frame. Texts already cached for `linkBase` cost nothing.
    @MainActor
    static func warm(_ texts: some Sequence<String>, linkBase: String? = nil) async throws {
        MarkdownMemoryPressure.armIfNeeded()
        try Task.checkCancellation()
        let missing = warmTexts(texts, linkBase: linkBase)
        guard !missing.isEmpty else { return }
        let inputs = missing.map { WarmInput(text: $0, blocks: blockCache.value(for: $0)) }
        let startAssetGeneration = RichLink.assetGeneration
        let parsed = try await parseWarm(inputs, linkBase: linkBase)
        try Task.checkCancellation()
        for item in parsed {
            try Task.checkCancellation()
            if !blockCache.contains(item.text) {
                blockCache.insert(item.blocks, for: item.text, cost: max(64, item.text.utf8.count * 4))
            }
            if !segmentCache.contains(item.text) {
                segmentCache.insert(item.segments, for: item.text, cost: max(64, item.text.utf8.count * 4))
            }
            for entry in item.inline {
                try Task.checkCancellation()
                RichLink.warm(
                    entry.source,
                    with: entry.pretty,
                    linkBase: linkBase,
                    contextDirectories: entry.contextDirectories,
                    probes: entry.probes,
                    resultingContextDirectories: entry.resultingContextDirectories
                )
            }
            if let contexts = item.segmentContexts, RichLink.assetGeneration == startAssetGeneration {
                let contextKey = SegmentContextKey(text: item.text, linkBase: linkBase, assetGeneration: startAssetGeneration)
                if !segmentContextCache.contains(contextKey) {
                    let cost = max(64, item.text.utf8.count + contexts.reduce(0) { $0 + $1.reduce(0) { $0 + $1.utf8.count + 16 } })
                    segmentContextCache.insert(
                        CachedSegmentContexts(contexts: contexts, probes: item.segmentContextProbes),
                        for: contextKey,
                        cost: cost
                    )
                }
            }
            let baseKey = WarmedBaseKey(text: item.text, linkBase: linkBase)
            warmedBaseCache.insert(true, for: baseKey, cost: max(64, item.text.utf8.count + (linkBase?.utf8.count ?? 0)))
        }
    }

    @MainActor
    static func isCached(_ text: String, linkBase: String? = nil) -> Bool {
        blockCache.contains(text) && warmedBaseCache.contains(WarmedBaseKey(text: text, linkBase: linkBase))
    }

    @MainActor
    static func warmTexts(_ texts: some Sequence<String>, linkBase: String? = nil) -> [String] {
        var missing: [String] = []
        var seen: Set<String> = []
        var remainingBytes = 1_048_576
        var scanned = 0
        for text in texts {
            scanned += 1
            if scanned > warmScanLimit { break }
            guard !isCached(text, linkBase: linkBase) else { continue }
            let bytes = text.utf8.prefix(262_145).count
            guard bytes <= 262_144, bytes <= remainingBytes,
                  seen.insert(text).inserted else { continue }
            missing.append(text)
            remainingBytes -= bytes
            if missing.count == warmBatchLimit { break }
        }
        return missing
    }

    @concurrent
    private nonisolated static func parseWarm(_ inputs: [WarmInput], linkBase: String?) async throws -> [WarmParsedMessage] {
        var parsed: [WarmParsedMessage] = []
        parsed.reserveCapacity(inputs.count)
        var seenInlineResults: [WarmInlineKey: (resultingDirectories: [String], probes: [MarkdownLinkTarget.CodePathProbe])] = [:]
        for input in inputs {
            try Task.checkCancellation()
            let blocks = input.blocks ?? MarkdownParser.parse(input.text)
            let segments = Self.segments(blocks)
            var inline: [WarmInlineEntry] = []

            func warmSource(_ source: String, directories: inout [String]) throws -> [MarkdownLinkTarget.CodePathProbe] {
                try Task.checkCancellation()
                let incoming = directories
                let key = WarmInlineKey(source: source, contextDirectories: incoming)
                if let cached = seenInlineResults[key] {
                    directories = cached.resultingDirectories
                    return cached.probes
                }
                var probes: [MarkdownLinkTarget.CodePathProbe] = []
                let built = RichLink.build(source, linkBase: linkBase, contextDirectories: &directories, probes: &probes)
                let resulting = directories
                seenInlineResults[key] = (resulting, probes)
                inline.append(WarmInlineEntry(
                    source: source,
                    pretty: built,
                    contextDirectories: incoming,
                    probes: probes,
                    resultingContextDirectories: resulting
                ))
                return probes
            }

            func collectContextText(_ source: String, directories: inout [String], probes: inout [MarkdownLinkTarget.CodePathProbe]) throws {
                guard Self.mayHaveLocalPathReference(source) else { return }
                let textProbes = try warmSource(source, directories: &directories)
                if !textProbes.isEmpty {
                    probes.append(contentsOf: textProbes)
                }
            }

            func collectContextBlock(_ block: MarkdownBlock, directories: inout [String], probes: inout [MarkdownLinkTarget.CodePathProbe]) throws {
                try Task.checkCancellation()
                switch block {
                case .paragraph(let text), .heading(_, let text):
                    try collectContextText(text, directories: &directories, probes: &probes)
                case .list(_, _, let items):
                    for item in items {
                        if !item.text.isEmpty {
                            try collectContextText(item.text, directories: &directories, probes: &probes)
                        }
                        for child in item.children {
                            try collectContextBlock(child, directories: &directories, probes: &probes)
                        }
                    }
                case .quote(let inner):
                    for child in inner {
                        try collectContextBlock(child, directories: &directories, probes: &probes)
                    }
                case .table(let header, _, let rows):
                    for cell in header {
                        try collectContextText(cell, directories: &directories, probes: &probes)
                    }
                    for row in rows {
                        for cell in row {
                            try collectContextText(cell, directories: &directories, probes: &probes)
                        }
                    }
                case .code, .image, .rule:
                    break
                }
            }

            func warmProseBlocks(_ run: [MarkdownBlock], directories: inout [String]) throws {
                for block in run {
                    try Task.checkCancellation()
                    switch block {
                    case .paragraph(let text), .heading(_, let text):
                        _ = try warmSource(text, directories: &directories)
                    case .list(_, _, let items):
                        for item in items {
                            if !item.text.isEmpty {
                                _ = try warmSource(item.text, directories: &directories)
                            }
                            try warmProseBlocks(item.children, directories: &directories)
                        }
                    case .quote(let inner):
                        try warmProseBlocks(inner, directories: &directories)
                    case .code, .table, .image, .rule:
                        break
                    }
                }
            }

            func warmStandaloneBlock(_ block: MarkdownBlock, initial: [String]) throws {
                try Task.checkCancellation()
                switch block {
                case .paragraph(let text), .heading(_, let text):
                    var dirs = initial
                    _ = try warmSource(text, directories: &dirs)
                case .list(_, _, let items):
                    var directories = initial
                    for item in items {
                        if !item.text.isEmpty {
                            var itemDirs = directories
                            _ = try warmSource(item.text, directories: &itemDirs)
                            if Self.mayHaveLocalPathReference(item.text) {
                                directories = itemDirs
                            }
                        }
                        for child in item.children {
                            try warmStandaloneBlock(child, initial: directories)
                            var ignored: [MarkdownLinkTarget.CodePathProbe] = []
                            try collectContextBlock(child, directories: &directories, probes: &ignored)
                        }
                    }
                case .quote(let inner):
                    var directories = initial
                    for child in inner {
                        try warmStandaloneBlock(child, initial: directories)
                        var ignored: [MarkdownLinkTarget.CodePathProbe] = []
                        try collectContextBlock(child, directories: &directories, probes: &ignored)
                    }
                case .code, .table, .image, .rule:
                    break
                }
            }

            let segmentContexts: [[String]]?
            var segmentContextProbes: [MarkdownLinkTarget.CodePathProbe] = []
            if segments.count > 1 {
                var contexts: [[String]] = []
                contexts.reserveCapacity(segments.count)
                var directories: [String] = []
                for segment in segments {
                    contexts.append(directories)
                    switch segment {
                    case .prose(let run):
                        for block in run {
                            try collectContextBlock(block, directories: &directories, probes: &segmentContextProbes)
                        }
                    case .block(let block):
                        try collectContextBlock(block, directories: &directories, probes: &segmentContextProbes)
                    }
                }
                segmentContexts = contexts
            } else {
                segmentContexts = nil
            }

            for (index, segment) in segments.enumerated() {
                let initialDirs = segmentContexts?[index] ?? []
                switch segment {
                case .prose(let run):
                    var dirs = initialDirs
                    try warmProseBlocks(run, directories: &dirs)
                case .block(let block):
                    try warmStandaloneBlock(block, initial: initialDirs)
                }
            }

            parsed.append(WarmParsedMessage(
                text: input.text,
                blocks: blocks,
                segments: segments,
                segmentContexts: segmentContexts,
                segmentContextProbes: segmentContextProbes,
                inline: inline
            ))
        }
        try Task.checkCancellation()
        return parsed
    }
}

struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    /// The parser said this block is final: no later flush of the same streaming reply can
    /// change it (see `MarkdownParser.Parse.stable`). Two settled views in the same slot
    /// are therefore the same block, and comparing their content -- every byte of every
    /// earlier block of the reply, on every flush -- is work the flush does not need.
    var settled = false
    var generation = 0
    var contextDirectories: [String] = []
    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownDimmed) private var dimmed
    @Environment(\.markdownListDepth) private var listDepth
    @Environment(\.markdownStreaming) private var streaming
    @Environment(\.hydraMentionPersonas) private var hydraMentionPersonas
    @Environment(\.hydraMentionTargets) private var hydraMentionTargets
    @Environment(\.markdownLinkBase) private var markdownLinkBase

    /// Blocks compare by content, so a finished block is skipped while the reply keeps streaming.
    /// A settled pair skips that comparison: the position and the parser's own word are
    /// enough (see `settled`). Anything not settled -- the block still being written, and
    /// every block of a finished message -- compares as it always has.
    nonisolated static func == (lhs: MarkdownBlockView, rhs: MarkdownBlockView) -> Bool {
        if lhs.settled, rhs.settled, lhs.generation == rhs.generation {
            return lhs.contextDirectories == rhs.contextDirectories
        }
        return lhs.block == rhs.block && lhs.contextDirectories == rhs.contextDirectories
    }

    private static func listItemContexts(
        for items: [MarkdownListItem],
        initial: [String],
        base: String?
    ) -> [(text: [String], children: [[String]])] {
        var directories = initial
        var result: [(text: [String], children: [[String]])] = []
        result.reserveCapacity(items.count)
        for item in items {
            let itemDirs = directories
            if !item.text.isEmpty {
                MarkdownLinkTarget.collectResolvedDirectories(in: item.text, base: base, into: &directories)
            }
            var childContexts: [[String]] = []
            childContexts.reserveCapacity(item.children.count)
            for child in item.children {
                childContexts.append(directories)
                collectNestedDirectories(child, base: base, into: &directories)
            }
            result.append((itemDirs, childContexts))
        }
        return result
    }

    private static func quoteChildContexts(
        for blocks: [MarkdownBlock],
        initial: [String],
        base: String?
    ) -> [[String]] {
        var directories = initial
        var result: [[String]] = []
        result.reserveCapacity(blocks.count)
        for child in blocks {
            result.append(directories)
            collectNestedDirectories(child, base: base, into: &directories)
        }
        return result
    }

    private static func collectNestedDirectories(
        _ block: MarkdownBlock,
        base: String?,
        into directories: inout [String]
    ) {
        switch block {
        case .paragraph(let text), .heading(_, let text):
            MarkdownLinkTarget.collectResolvedDirectories(in: text, base: base, into: &directories)
        case .list(_, _, let items):
            for item in items {
                if !item.text.isEmpty {
                    MarkdownLinkTarget.collectResolvedDirectories(in: item.text, base: base, into: &directories)
                }
                for child in item.children {
                    collectNestedDirectories(child, base: base, into: &directories)
                }
            }
        case .quote(let inner):
            for child in inner {
                collectNestedDirectories(child, base: base, into: &directories)
            }
        case .table(let header, _, let rows):
            for cell in header {
                MarkdownLinkTarget.collectResolvedDirectories(in: cell, base: base, into: &directories)
            }
            for row in rows {
                for cell in row {
                    MarkdownLinkTarget.collectResolvedDirectories(in: cell, base: base, into: &directories)
                }
            }
        case .code, .image, .rule:
            break
        }
    }

    var body: some View {
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        Group {
            switch block {
            case .heading(let level, let text):
                let size = TypeScale.proseHeadingPointSize(resolvedSize, level: level)
                InlineText(text, lineSpacingOverride: TypeScale.proseHeadingLineSpacing(size), contextDirectories: contextDirectories)
                    .font(Self.proseFont(pointSize: size, weight: .semibold))
                    .environment(\.markdownPointSize, size)
            case .paragraph(let text):
                // Every head named anywhere in the paragraph is decorated inline: glyph +
                // coloured bold name inside one flowing Text, with only the prose veiled.
                // Only the AppKit paragraph can say what is under the pointer, so a finished
                // paragraph naming a head takes that path; while streaming the SwiftUI path
                // keeps its veil and still opens the chat on click.
                if RichLink.containsLinks(in: text, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories) {
                    InlineText(text, hasLinks: true, contextDirectories: contextDirectories)
                } else if !streaming, listDepth == 0, mentionsTarget(in: text) {
                    InlineText(text, hasLinks: true, contextDirectories: contextDirectories)
                } else if listDepth == 0, let segments = mentionSegments(in: text) {
                    VeiledText(segments: segments)
                        .lineSpacing(TypeScale.proseLineSpacing(resolvedSize))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    InlineText(text, hasLinks: false, contextDirectories: contextDirectories)
                }
            case .code(let language, let code, let fence):
                // The lead's delegation block (triple-backtick `hydra` or `chimera`) is a brief for
                // the team, not code: it reads as a card while it streams and whenever it stays in the reply.
                let info = language?.lowercased()
                if let info, MarkdownView.isDelegationFence(info: info, fence: fence), let delegationRenderer = MarkdownDelegationCard.render {
                    // `hydra-leaving` / `chimera-leaving`: the card fades where it stands, still taking up
                    // its room, before the block leaves the reply and the text below closes up.
                    let isSent = MarkdownView.isSentDelegationInfo(info)
                    let isLeaving = MarkdownView.isLeavingDelegationInfo(info)
                    delegationRenderer(code, isSent)
                        .opacity(isLeaving ? 0 : 1)
                        .scaleEffect(isLeaving ? 0.98 : 1, anchor: .top)
                        .allowsHitTesting(!isLeaving)
                } else if info == "chimera-roles", let roleRenderer = MarkdownRoleProposalCard.render {
                    roleRenderer(code, streaming)
                } else {
                    CodeBlock(language: language, code: code)
                }
            case .list(let ordered, let start, let items):
                let metrics = TypeScale.proseListMetrics(pointSize: resolvedSize, ordered: ordered, start: start, count: items.count)
                let childGap = TypeScale.proseListChildSpacing(resolvedSize)
                let itemContexts = Self.listItemContexts(for: items, initial: contextDirectories, base: markdownLinkBase)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        let itemCtx = itemContexts[index]
                        HStack(alignment: .firstTextBaseline, spacing: metrics.gap) {
                            marker(ordered: ordered, number: start + index, checked: item.checked, pointSize: resolvedSize)
                                .frame(minWidth: metrics.slotWidth, alignment: ordered && item.checked == nil ? .trailing : .center)
                            VStack(alignment: .leading, spacing: childGap) {
                                if !item.text.isEmpty {
                                    InlineText(
                                        item.text,
                                        hasLinks: RichLink.containsLinks(in: item.text, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: itemCtx.text),
                                        contextDirectories: itemCtx.text
                                    )
                                }
                                ForEach(Array(item.children.enumerated()), id: \.offset) { childIdx, child in
                                    MarkdownBlockView(block: child, contextDirectories: itemCtx.children[childIdx])
                                        .equatable()
                                }
                            }
                            // Nested lists read one level deeper, so their dots turn into rings.
                            .environment(\.markdownListDepth, listDepth + 1)
                        }
                        .padding(.bottom, index == items.count - 1 ? 0 : (listDepth == 0 && !item.children.isEmpty ? TypeScale.proseListGroupSpacing(resolvedSize) : TypeScale.proseListItemSpacing(resolvedSize, depth: listDepth)))
                    }
                }
            case .quote(let blocks):
                let quoteGap = TypeScale.proseQuoteSpacing(resolvedSize)
                let barWidth = max(2.5, (resolvedSize * 0.2).rounded())
                let childContexts = Self.quoteChildContexts(for: blocks, initial: contextDirectories, base: markdownLinkBase)
                HStack(alignment: .top, spacing: quoteGap) {
                    Capsule().fill(.quaternary).frame(width: barWidth)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(blocks.enumerated()), id: \.offset) { idx, child in
                            MarkdownBlockView(block: child, contextDirectories: childContexts[idx])
                                .equatable()
                                .padding(.top, idx == 0 ? 0 : (Self.isHeading(blocks[idx - 1]) || Self.isHeading(child) ? MarkdownView.interBlockGap(after: blocks[idx - 1], before: child, pointSize: resolvedSize) : quoteGap))
                        }
                    }
                    .padding(.vertical, 2)
                }
                .foregroundStyle(Chrome.secondaryText)
                .environment(\.markdownDimmed, true)
            case .table(let header, let alignments, let rows):
                TableBlock(header: header, alignments: alignments, rows: rows, contextDirectories: contextDirectories)
            case .image(let alt, let source):
                MarkdownImageBlock(alt: alt, source: source)
            case .rule:
                Rectangle()
                    .fill(.quaternary)
                    .frame(height: 1)
                    .padding(.vertical, (resolvedSize * 0.35).rounded())
            }
        }
        .font(Self.proseFont(pointSize: pointSize))
    }

    fileprivate static func proseFont(pointSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        let resolved = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        guard TypeScale.shared.serif else { return .system(size: resolved, weight: weight) }
        let scaled = (resolved * 2).rounded() / 2
        return Font(ThemeTypeface.nsFont(size: scaled, weight: ThemeTypeface.weight(weight)) as CTFont)
    }

    private static func isHeading(_ block: MarkdownBlock) -> Bool {
        if case .heading = block { return true }
        return false
    }

    /// The glyph's size and drop: the font's own line, from its descender up, the same
    /// box the AppKit paragraph gives it (`LinkParagraphView.appendProse`), so the line
    /// it sits on is no taller than the others and nothing moves when streaming ends.
    private static func mentionGlyphMetrics(pointSize: CGFloat) -> (size: CGFloat, offset: CGFloat) {
        let font = ThemeTypeface.nsFont(size: pointSize)
        return ((font.ascender - font.descender).rounded(.down), font.descender)
    }

    /// The head's dragon as a template image small enough to sit in a Text run.
    /// Redrawn once per (asset, size), then kept; tinted like the name.
    @MainActor
    static func mentionGlyph(_ persona: HydraPersona, size: CGFloat) -> Image {
        MarkdownMemoryPressure.armIfNeeded()
        let key = persona.asset + "@\(size)"
        if let cached = glyphCache.value(for: key) { return cached }
        // Drawn on demand rather than into fixed pixels, so it stays crisp on any display.
        let source = NSImage(named: persona.asset)
        let out = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            source?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        out.isTemplate = true
        let image = Image(nsImage: out).renderingMode(.template)
        glyphCache.insert(image, for: key, cost: glyphCost(size: size))
        return image
    }

    private static func glyphCost(size: CGFloat) -> Int {
        guard size.isFinite, size > 0 else { return 256 }
        let side = min(Int(ceil(size)), 1024)
        return max(256, side * side * 16)
    }

    @MainActor private static var glyphCache = RecentCache<String, Image>(limit: 256, costLimit: 4 * 1024 * 1024, entryCostLimit: 256 * 1024)

    private struct MentionTargetKey: Hashable {
        let text: String
        let names: [String]
    }

    private struct MentionSegmentsKey: Hashable {
        let text: String
        let personas: [HydraPersona]
        let targetURLs: [String: URL]
        let pointSize: CGFloat
        let codePointSize: CGFloat
        let linkBase: String?
        let contextDirectories: [String]
    }

    private struct CachedMentionSegments {
        let segments: [VeiledText.Segment]?
        let probes: [MarkdownLinkTarget.CodePathProbe]
    }

    @MainActor private static var mentionTargetCache = RecentCache<MentionTargetKey, Bool>(limit: 512, costLimit: 1 * 1024 * 1024, entryCostLimit: 64 * 1024)
    @MainActor private static var mentionSegmentsCache = RecentCache<MentionSegmentsKey, CachedMentionSegments>(limit: 512, costLimit: 2 * 1024 * 1024, entryCostLimit: 256 * 1024)

    @MainActor
    fileprivate static func clearCaches() {
        glyphCache = RecentCache<String, Image>(limit: 256, costLimit: 4 * 1024 * 1024, entryCostLimit: 256 * 1024)
        mentionTargetCache = RecentCache<MentionTargetKey, Bool>(limit: 512, costLimit: 1 * 1024 * 1024, entryCostLimit: 64 * 1024)
        mentionSegmentsCache = RecentCache<MentionSegmentsKey, CachedMentionSegments>(limit: 512, costLimit: 2 * 1024 * 1024, entryCostLimit: 256 * 1024)
    }

    @MainActor
    fileprivate static func trimOlderGeneration() {
        glyphCache.dropOlderGeneration()
        mentionTargetCache.dropOlderGeneration()
        mentionSegmentsCache.dropOlderGeneration()
    }

    /// Every head name mentioned anywhere in the paragraph, as prose/fixed segments so
    /// each renders as glyph + coloured bold name inline in one flowing Text. Matches are
    /// word-bounded (never another letter) and longest-name-first, so 'Hank 2' beats 'Hank'.
    private func mentionsTarget(in text: String) -> Bool {
        guard !hydraMentionTargets.isEmpty else { return false }
        let names = hydraMentionTargets.keys.sorted()
        let key = MentionTargetKey(text: text, names: names)
        if let hit = Self.mentionTargetCache.value(for: key) { return hit }
        let result = !Self.mentionRanges(in: text, names: names).isEmpty
        Self.mentionTargetCache.insert(result, for: key, cost: max(64, text.utf8.count))
        return result
    }

    /// Word-bounded ranges of any of `names` in `text`, longest-name-first, so
    /// 'Hank 2' beats 'Hank'.
    nonisolated static func mentionRanges(in text: String, names: [String]) -> [Range<String.Index>] {
        MentionScanner.matches(in: text, candidates: names, name: { $0 }).map(\.range)
    }
    private func mentionSegments(in text: String) -> [VeiledText.Segment]? {
        guard !hydraMentionPersonas.isEmpty else { return nil }
        let resolvedPointSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        let codePointSize = TypeScale.shared.code(12)
        let key: MentionSegmentsKey?
        if !streaming {
            let candidate = MentionSegmentsKey(
                text: text,
                personas: hydraMentionPersonas,
                targetURLs: hydraMentionTargets.mapValues(\.url),
                pointSize: resolvedPointSize,
                codePointSize: codePointSize,
                linkBase: markdownLinkBase,
                contextDirectories: contextDirectories
            )
            if let hit = Self.mentionSegmentsCache.value(for: candidate),
               MarkdownLinkTarget.areProbesValid(hit.probes) {
                return hit.segments
            }
            key = candidate
        } else {
            key = nil
        }
        let (pretty, probes) = RichLink.scaledPrettyAttributedWithProbes(text, codePointSize: codePointSize, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories)
        let chars = String(pretty.characters)
        let matches = MentionScanner.matches(in: chars, candidates: hydraMentionPersonas, name: \.name)
        let segments: [VeiledText.Segment]?
        if matches.isEmpty {
            segments = nil
        } else {
            func prettyRange(_ r: Range<String.Index>) -> Range<AttributedString.Index> {
                let lo = chars.distance(from: chars.startIndex, to: r.lowerBound)
                let hi = chars.distance(from: chars.startIndex, to: r.upperBound)
                let base = pretty.characters
                return base.index(base.startIndex, offsetBy: lo)..<base.index(base.startIndex, offsetBy: hi)
            }
            var built: [VeiledText.Segment] = []
            var cursor = chars.startIndex
            for match in matches {
                if cursor < match.range.lowerBound {
                    built.append(.prose(AttributedString(pretty[prettyRange(cursor..<match.range.lowerBound)])))
                }
                built.append(.fixed(mentionText(match.value, pointSize: resolvedPointSize)))
                cursor = match.range.upperBound
            }
            if cursor < chars.endIndex {
                built.append(.prose(AttributedString(pretty[prettyRange(cursor..<chars.endIndex)])))
            }
            segments = built
        }
        if let key {
            Self.mentionSegmentsCache.insert(CachedMentionSegments(segments: segments, probes: probes), for: key, cost: max(64, text.utf8.count * 12))
        }
        return segments
    }

    private func mentionText(_ persona: HydraPersona, pointSize resolvedPointSize: CGFloat) -> Text {
        let metrics = Self.mentionGlyphMetrics(pointSize: resolvedPointSize)
        let glyph = Text(Self.mentionGlyph(persona, size: metrics.size))
            .foregroundColor(persona.color)
            .baselineOffset(metrics.offset)
        // A link in a Text keeps the colour the attribute sets and opens through the environment.
        if let target = hydraMentionTargets[persona.name] {
            var name = AttributedString(persona.name)
            name.link = target.url
            name.foregroundColor = persona.color
            name.inlinePresentationIntent = .stronglyEmphasized
            return Text("\(glyph) \(Text(name))")
        }
        let name = Text(verbatim: persona.name).fontWeight(.bold).foregroundColor(persona.color)
        return Text("\(glyph) \(name)")
    }

    @ViewBuilder
    private func marker(ordered: Bool, number: Int, checked: Bool?, pointSize: CGFloat) -> some View {
        if let checked {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.system(size: (pointSize * 0.92).rounded(), weight: .medium))
                .foregroundStyle(checked ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
        } else if ordered {
            Text("\(number).")
                .monospacedDigit()
                .fontWeight(.medium)
                .foregroundStyle(markerColor)
        } else {
            // A hidden bullet glyph keeps the text baseline; the dot drawn over it is the
            // marker, in the theme accent. Nested levels get a ring instead of a fill.
            Text("•")
                .hidden()
                .overlay {
                    if listDepth == 0 {
                        let diameter = TypeScale.proseBulletDiameter(pointSize, hollow: false)
                        Circle()
                            .fill(markerColor)
                            .frame(width: diameter, height: diameter)
                    } else {
                        let diameter = TypeScale.proseBulletDiameter(pointSize, hollow: true)
                        Circle()
                            .strokeBorder(markerColor, lineWidth: max(1.1, (pointSize * 0.085 * 10).rounded() / 10))
                            .frame(width: diameter, height: diameter)
                    }
                }
        }
    }

    private var markerColor: Color {
        Chrome.accent.opacity(dimmed ? 0.55 : 0.9)
    }
}

/// How many lists the block sits inside; the marker style follows it.
private struct MarkdownListDepthKey: EnvironmentKey {
    static let defaultValue = 0
}

/// Draws a `hydra` delegation block. The card is an App view that UI can't name, so the
/// app sets this at launch; until then the block reads as code.
enum MarkdownDelegationCard {
    @MainActor static var render: ((String, Bool) -> AnyView)?
}

/// Draws a `chimera-roles` role proposal block. The card is an App view that UI can't name, so
/// the app sets this at launch; until then the block reads as code.
enum MarkdownRoleProposalCard {
    @MainActor static var render: ((String, Bool) -> AnyView)?
}

extension EnvironmentValues {
    @Entry var hydraMentionPersonas: [HydraPersona] = []
    /// The heads this chat sent out, by persona name, for the hover card and the click.
    @Entry var hydraMentionTargets: [String: HydraMentionTarget] = [:]
    var markdownListDepth: Int {
        get { self[MarkdownListDepthKey.self] }
        set { self[MarkdownListDepthKey.self] = newValue }
    }
}

/// Pretty link titles plus favicons for chat markdown.
///
/// Bare URLs (`https://…`) used to fill the row. The rule: show the title
/// (an explicit `[title](url)` or the host and path without a scheme) with the
/// favicon in front.
enum RichLink {
    private struct PrettyCacheKey: Hashable {
        let source: String
        let linkBase: String?
        let contextDirectories: [String]
    }

    private struct ScaledKey: Hashable {
        let source: String
        let codePointSize: CGFloat
        let linkBase: String?
        let contextDirectories: [String]
    }

    private struct CachedAttributed {
        let attributed: AttributedString
        let probes: [MarkdownLinkTarget.CodePathProbe]
        let resultingContextDirectories: [String]
    }

    private static let prettyCacheLimit = 1200
    private static let prettyCacheCostLimit = 16 * 1024 * 1024
    private static let prettyCacheEntryCostLimit = 2 * 1024 * 1024
    private static let scaledCacheLimit = 1000
    private static let scaledCacheCostLimit = 6 * 1024 * 1024
    private static let scaledCacheEntryCostLimit = 2 * 1024 * 1024
    private static let streamingPrettyCostLimit = 4 * 1024 * 1024
    private static let streamingScaledCostLimit = 2 * 1024 * 1024
    private static let streamingEntryCostLimit = 1 * 1024 * 1024

    @MainActor private static var prettyCache = RecentCache<PrettyCacheKey, CachedAttributed>(limit: prettyCacheLimit, costLimit: prettyCacheCostLimit, entryCostLimit: prettyCacheEntryCostLimit)
    @MainActor private static var scaledCache = RecentCache<ScaledKey, CachedAttributed>(limit: scaledCacheLimit, costLimit: scaledCacheCostLimit, entryCostLimit: scaledCacheEntryCostLimit)
    @MainActor private static var scaledSizes: Set<CGFloat> = []
    @MainActor private static var prettyKeysBySource: [String: Set<PrettyCacheKey>] = [:]
    /// The paragraphs still being streamed, kept apart so their every flush leaves the
    /// cache alone. Extending a source reuses its slot instead of retaining every prefix
    /// or evicting another stream; independent streams share `MarkdownView`'s parse-slot budget.
    @MainActor private static var streamingPretty: [(source: String, linkBase: String?, contextDirectories: [String], value: CachedAttributed, cost: Int)] = []
    @MainActor private static var streamingScaled: [(source: String, codePointSize: CGFloat, linkBase: String?, contextDirectories: [String], value: CachedAttributed, cost: Int)] = []
    @MainActor private static var streamingPrettyCost = 0
    @MainActor private static var streamingScaledCost = 0
    private static let streamingSlots = MarkdownView.streamingSlots

    @MainActor static private(set) var assetGeneration = 0

    @MainActor
    static func bumpAssetGeneration() {
        assetGeneration &+= 1
        MarkdownView.clearSegmentContextCache()
    }

    @MainActor
    static func armMemoryPressure() {
        MarkdownMemoryPressure.armIfNeeded()
    }

    @MainActor
    fileprivate static func clearCaches() {
        prettyCache = RecentCache<PrettyCacheKey, CachedAttributed>(limit: prettyCacheLimit, costLimit: prettyCacheCostLimit, entryCostLimit: prettyCacheEntryCostLimit)
        scaledCache = RecentCache<ScaledKey, CachedAttributed>(limit: scaledCacheLimit, costLimit: scaledCacheCostLimit, entryCostLimit: scaledCacheEntryCostLimit)
        scaledSizes.removeAll()
        prettyKeysBySource.removeAll()
        streamingPretty.removeAll()
        streamingScaled.removeAll()
        streamingPrettyCost = 0
        streamingScaledCost = 0
        assetGeneration &+= 1
        MarkdownView.clearSegmentContextCache()
        MarkdownView.clearWarmedBaseCache()
    }

    @MainActor
    fileprivate static func trimOlderGeneration() {
        prettyCache.dropOlderGeneration()
        scaledCache.dropOlderGeneration()
    }

    @MainActor
    fileprivate static func releaseStreamingSlots(for sources: Set<String>, linkBase: String?) {
        streamingPretty.removeAll { slot in
            guard slot.linkBase == linkBase, sources.contains(slot.source) else { return false }
            streamingPrettyCost = max(0, streamingPrettyCost - slot.cost)
            return true
        }
        streamingScaled.removeAll { slot in
            guard slot.linkBase == linkBase, sources.contains(slot.source) else { return false }
            streamingScaledCost = max(0, streamingScaledCost - slot.cost)
            return true
        }
    }

    @MainActor
    private static func recordPrettyKey(_ key: PrettyCacheKey) {
        if prettyKeysBySource.count >= 2048, prettyKeysBySource[key.source] == nil {
            prettyKeysBySource.removeAll(keepingCapacity: true)
            prettyCache = RecentCache<PrettyCacheKey, CachedAttributed>(limit: prettyCacheLimit, costLimit: prettyCacheCostLimit, entryCostLimit: prettyCacheEntryCostLimit)
            scaledCache = RecentCache<ScaledKey, CachedAttributed>(limit: scaledCacheLimit, costLimit: scaledCacheCostLimit, entryCostLimit: scaledCacheEntryCostLimit)
            scaledSizes.removeAll(keepingCapacity: true)
            MarkdownView.clearSegmentContextCache()
            MarkdownView.clearWarmedBaseCache()
        }
        prettyKeysBySource[key.source, default: []].insert(key)
    }

    @MainActor
    static func prettyAttributed(_ source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> AttributedString {
        prettyAttributedWithProbes(source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories).attributed
    }

    @MainActor
    private static func prettyEntry(_ source: String, streaming: Bool, linkBase: String?, contextDirectories: [String]) -> CachedAttributed {
        MarkdownMemoryPressure.armIfNeeded()
        if streaming {
            MarkdownIdleTrim.noteStreamingActivity()
            if let pretty = streamingPretty.last(where: {
                $0.source == source && $0.linkBase == linkBase && $0.contextDirectories == contextDirectories
            }), MarkdownLinkTarget.areProbesValid(pretty.value.probes) {
                return pretty.value
            }
            // Synthetic closers affect display only, never the source or cache key.
            var dirs = contextDirectories
            var probes: [MarkdownLinkTarget.CodePathProbe] = []
            let value = CachedAttributed(
                attributed: build(StreamMend.mended(source), linkBase: linkBase, contextDirectories: &dirs, probes: &probes),
                probes: probes,
                resultingContextDirectories: dirs
            )
            let cost = max(64, source.utf8.count * 12)
            if let slot = streamingPretty.lastIndex(where: {
                $0.linkBase == linkBase && $0.contextDirectories == contextDirectories && source.hasPrefix($0.source)
            }) {
                let removed = streamingPretty.remove(at: slot)
                streamingPrettyCost = max(0, streamingPrettyCost - removed.cost)
            }
            if cost <= streamingEntryCostLimit {
                while !streamingPretty.isEmpty && (streamingPretty.count >= streamingSlots || streamingPrettyCost + cost > streamingPrettyCostLimit) {
                    let evicted = streamingPretty.removeFirst()
                    streamingPrettyCost = max(0, streamingPrettyCost - evicted.cost)
                }
                streamingPretty.append((source, linkBase, contextDirectories, value, cost))
                streamingPrettyCost += cost
            }
            return value
        }
        let key = PrettyCacheKey(source: source, linkBase: linkBase, contextDirectories: contextDirectories)
        if let hit = prettyCache.value(for: key), MarkdownLinkTarget.areProbesValid(hit.probes) {
            return hit
        }
        let value: CachedAttributed
        if let slot = streamingPretty.lastIndex(where: {
            $0.source == source && $0.linkBase == linkBase && $0.contextDirectories == contextDirectories
        }) {
            let removed = streamingPretty.remove(at: slot)
            streamingPrettyCost = max(0, streamingPrettyCost - removed.cost)
            let streamed = removed.value
            // Truly unclosed markup must settle as written, not as its streamed preview.
            if StreamMend.mended(source) == source, MarkdownLinkTarget.areProbesValid(streamed.probes) {
                value = streamed
            } else {
                var dirs = contextDirectories
                var probes: [MarkdownLinkTarget.CodePathProbe] = []
                value = CachedAttributed(
                    attributed: build(source, linkBase: linkBase, contextDirectories: &dirs, probes: &probes),
                    probes: probes,
                    resultingContextDirectories: dirs
                )
            }
        } else {
            var dirs = contextDirectories
            var probes: [MarkdownLinkTarget.CodePathProbe] = []
            value = CachedAttributed(
                attributed: build(source, linkBase: linkBase, contextDirectories: &dirs, probes: &probes),
                probes: probes,
                resultingContextDirectories: dirs
            )
        }
        recordPrettyKey(key)
        prettyCache.insert(value, for: key, cost: max(64, source.utf8.count * 12))
        return value
    }

    @MainActor
    static func prettyAttributedWithProbes(_ source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (attributed: AttributedString, probes: [MarkdownLinkTarget.CodePathProbe]) {
        let entry = prettyEntry(source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories)
        return (entry.attributed, entry.probes)
    }

    @MainActor
    static func prettyAttributedWithProbes(_ source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: inout [String]) -> (attributed: AttributedString, probes: [MarkdownLinkTarget.CodePathProbe]) {
        let entry = prettyEntry(source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories)
        contextDirectories = entry.resultingContextDirectories
        return (entry.attributed, entry.probes)
    }

    @MainActor
    static func scaledPrettyAttributed(_ source: String, pretty: AttributedString? = nil, codePointSize: CGFloat, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> AttributedString {
        scaledPrettyAttributedWithProbes(source, pretty: pretty, codePointSize: codePointSize, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories).attributed
    }

    @MainActor
    static func scaledPrettyAttributedWithProbes(_ source: String, pretty: AttributedString? = nil, codePointSize: CGFloat, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (attributed: AttributedString, probes: [MarkdownLinkTarget.CodePathProbe]) {
        if streaming {
            MarkdownIdleTrim.noteStreamingActivity()
            if let hit = streamingScaled.last(where: {
                $0.source == source && $0.codePointSize == codePointSize && $0.linkBase == linkBase && $0.contextDirectories == contextDirectories
            }), MarkdownLinkTarget.areProbesValid(hit.value.probes) {
                return (hit.value.attributed, hit.value.probes)
            }
            let base: AttributedString
            let probes: [MarkdownLinkTarget.CodePathProbe]
            if let pretty {
                base = pretty
                probes = []
            } else {
                let resolved = prettyAttributedWithProbes(source, streaming: true, linkBase: linkBase, contextDirectories: contextDirectories)
                base = resolved.attributed
                probes = resolved.probes
            }
            let scaled = CachedAttributed(attributed: InlineText.scaledInlineCode(base, pointSize: codePointSize), probes: probes, resultingContextDirectories: [])
            let cost = max(64, source.utf8.count * 12)
            if let slot = streamingScaled.lastIndex(where: {
                $0.codePointSize == codePointSize && $0.linkBase == linkBase && $0.contextDirectories == contextDirectories && source.hasPrefix($0.source)
            }) {
                let removed = streamingScaled.remove(at: slot)
                streamingScaledCost = max(0, streamingScaledCost - removed.cost)
            }
            if cost <= streamingEntryCostLimit {
                while !streamingScaled.isEmpty && (streamingScaled.count >= streamingSlots || streamingScaledCost + cost > streamingScaledCostLimit) {
                    let evicted = streamingScaled.removeFirst()
                    streamingScaledCost = max(0, streamingScaledCost - evicted.cost)
                }
                streamingScaled.append((source, codePointSize, linkBase, contextDirectories, scaled, cost))
                streamingScaledCost += cost
            }
            return (scaled.attributed, scaled.probes)
        }
        if let slot = streamingScaled.lastIndex(where: {
            $0.source == source && $0.codePointSize == codePointSize && $0.linkBase == linkBase && $0.contextDirectories == contextDirectories
        }) {
            let removed = streamingScaled.remove(at: slot)
            streamingScaledCost = max(0, streamingScaledCost - removed.cost)
        }
        let key = ScaledKey(source: source, codePointSize: codePointSize, linkBase: linkBase, contextDirectories: contextDirectories)
        if let hit = scaledCache.value(for: key), MarkdownLinkTarget.areProbesValid(hit.probes) {
            return (hit.attributed, hit.probes)
        }
        let resolved = prettyAttributedWithProbes(source, streaming: false, linkBase: linkBase, contextDirectories: contextDirectories)
        let base = pretty ?? resolved.attributed
        let scaled = CachedAttributed(attributed: InlineText.scaledInlineCode(base, pointSize: codePointSize), probes: resolved.probes, resultingContextDirectories: [])
        if scaledSizes.count >= 32 {
            scaledSizes.removeAll(keepingCapacity: true)
            scaledCache = RecentCache<ScaledKey, CachedAttributed>(limit: scaledCacheLimit, costLimit: scaledCacheCostLimit, entryCostLimit: scaledCacheEntryCostLimit)
        }
        recordPrettyKey(PrettyCacheKey(source: source, linkBase: linkBase, contextDirectories: contextDirectories))
        scaledSizes.insert(codePointSize)
        scaledCache.insert(scaled, for: key, cost: max(64, source.utf8.count * 12))
        return (scaled.attributed, scaled.probes)
    }

    /// Stores a run built off the main thread (see `MarkdownView.warm`).
    @MainActor
    static func warm(
        _ source: String,
        with pretty: AttributedString,
        linkBase: String? = nil,
        contextDirectories: [String] = [],
        probes: [MarkdownLinkTarget.CodePathProbe] = [],
        resultingContextDirectories: [String]? = nil
    ) {
        let key = PrettyCacheKey(source: source, linkBase: linkBase, contextDirectories: contextDirectories)
        if !prettyCache.contains(key) {
            recordPrettyKey(key)
            prettyCache.insert(
                CachedAttributed(
                    attributed: pretty,
                    probes: probes,
                    resultingContextDirectories: resultingContextDirectories ?? contextDirectories
                ),
                for: key,
                cost: max(64, source.utf8.count * 12)
            )
        }
    }

    nonisolated static func build(_ source: String, linkBase: String? = nil) -> AttributedString {
        var contextDirectories: [String] = []
        var probes: [MarkdownLinkTarget.CodePathProbe] = []
        return build(source, linkBase: linkBase, contextDirectories: &contextDirectories, probes: &probes)
    }

    nonisolated static func build(_ source: String, linkBase: String?, contextDirectories: inout [String]) -> AttributedString {
        var probes: [MarkdownLinkTarget.CodePathProbe] = []
        return build(source, linkBase: linkBase, contextDirectories: &contextDirectories, probes: &probes)
    }

    nonisolated static func build(_ source: String, linkBase: String?, contextDirectories: inout [String], probes: inout [MarkdownLinkTarget.CodePathProbe]) -> AttributedString {
        let base = baseAttributed(source, linkBase: linkBase, contextDirectories: &contextDirectories, probes: &probes)
        guard base.runs.contains(where: { $0.link != nil }) else { return base }
        var result = AttributedString()
        for run in base.runs {
            let slice = AttributedString(base[run.range])
            guard let url = run.link else {
                result.append(slice)
                continue
            }
            let display = String(slice.characters)
            var linkSlice: AttributedString
            if isBareDisplay(display, url: url) {
                linkSlice = AttributedString(prettyTitle(for: url))
                linkSlice.link = url
            } else {
                linkSlice = slice
            }
            // Every link renders bold, whether the author titled it or the
            // URL was bare. Other intent bits (italic, code) are preserved.
            var intent = run.inlinePresentationIntent ?? []
            intent.insert(.stronglyEmphasized)
            linkSlice.inlinePresentationIntent = intent
            result.append(linkSlice)
        }
        return result
    }

    @MainActor
    private static func collectLinkAssets(
        from source: String,
        streaming: Bool,
        linkBase: String? = nil,
        contextDirectories: inout [String],
        hosts: inout [String],
        seenHosts: inout Set<String>,
        videos: inout [String],
        seenVideos: inout Set<String>
    ) {
        guard !source.isEmpty else { return }
        let (pretty, _) = prettyAttributedWithProbes(source, streaming: streaming, linkBase: linkBase, contextDirectories: &contextDirectories)
        for run in pretty.runs {
            guard let link = run.link else { continue }
            if let host = link.host?.lowercased(), !host.isEmpty, seenHosts.insert(host).inserted {
                hosts.append(host)
            }
            if let id = LinkTitles.videoID(for: link), seenVideos.insert(id).inserted {
                videos.append(id)
            }
        }
    }

    @MainActor
    static func linkAssets(for source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (hosts: [String], videos: [String]) {
        var hosts: [String] = []
        var seenHosts = Set<String>()
        var videos: [String] = []
        var seenVideos = Set<String>()
        var dirs = contextDirectories
        collectLinkAssets(from: source, streaming: streaming, linkBase: linkBase, contextDirectories: &dirs, hosts: &hosts, seenHosts: &seenHosts, videos: &videos, seenVideos: &seenVideos)
        return (hosts, videos)
    }

    @MainActor
    static func linkAssetPlan(for source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (key: String, needsFetch: Bool) {
        let (hosts, videos) = linkAssets(for: source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories)
        guard !(hosts.isEmpty && videos.isEmpty) else { return ("", false) }
        let needsFetch = hosts.contains(where: { FaviconCache.needsFetch(host: $0) })
            || videos.contains(where: { LinkTitles.needsFetch(videoID: $0) })
        return (hosts.joined(separator: ",") + "|" + videos.joined(separator: ","), needsFetch)
    }

    @MainActor
    static func linkAssetPlan(forEach sources: [String], streamingLast: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (key: String, needsFetch: Bool) {
        let details = linkAssetDetails(forEach: sources, streamingLast: streamingLast, linkBase: linkBase, contextDirectories: contextDirectories)
        return (details.key, details.needsFetch)
    }

    @MainActor
    static func linkAssetDetails(forEach sources: [String], streamingLast: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> (key: String, hosts: [String], videos: [String], needsFetch: Bool) {
        var hosts: [String] = []
        var seenHosts = Set<String>()
        var videos: [String] = []
        var seenVideos = Set<String>()
        var dirs = contextDirectories
        let lastIndex = sources.count - 1
        for (index, source) in sources.enumerated() {
            collectLinkAssets(
                from: source,
                streaming: streamingLast && index == lastIndex,
                linkBase: linkBase,
                contextDirectories: &dirs,
                hosts: &hosts,
                seenHosts: &seenHosts,
                videos: &videos,
                seenVideos: &seenVideos
            )
        }
        guard !(hosts.isEmpty && videos.isEmpty) else { return ("", [], [], false) }
        let needsFetch = hosts.contains(where: { FaviconCache.needsFetch(host: $0) })
            || videos.contains(where: { LinkTitles.needsFetch(videoID: $0) })
        return (hosts.joined(separator: ",") + "|" + videos.joined(separator: ","), hosts, videos, needsFetch)
    }

    /// Drops a paragraph's warmed pretty strings, so a landed video title shows.
    @MainActor
    static func invalidate(_ source: String) {
        if let keys = prettyKeysBySource.removeValue(forKey: source) {
            for key in keys {
                prettyCache.removeValue(for: key)
                for size in scaledSizes {
                    scaledCache.removeValue(for: ScaledKey(source: source, codePointSize: size, linkBase: key.linkBase, contextDirectories: key.contextDirectories))
                }
            }
        }
        streamingPretty.removeAll { slot in
            guard slot.source == source else { return false }
            streamingPrettyCost = max(0, streamingPrettyCost - slot.cost)
            return true
        }
        streamingScaled.removeAll { slot in
            guard slot.source == source else { return false }
            streamingScaledCost = max(0, streamingScaledCost - slot.cost)
            return true
        }
        assetGeneration &+= 1
        MarkdownView.clearSegmentContextCache()
    }

    /// Short display title for a bare URL. Forge links collapse to their
    /// native reference (`!3190`, `#123`); a video link reads as the video's
    /// own title once it has been fetched; everything else keeps the host
    /// plus the last path segment, so a deep path never spills into chat.
    static func prettyTitle(for url: URL) -> String {
        if let reference = forgeReference(for: url) { return reference }
        if let title = LinkTitles.cached(for: url) { return capped(title, at: 48) }
        guard var host = url.host?.lowercased(), !host.isEmpty else {
            return compactFallback(url.absoluteString)
        }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let segments = (url.path.removingPercentEncoding ?? url.path)
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        guard let last = segments.last else { return host }
        if namelessSegments.contains(last.lowercased()) { return host }
        let tail = last.count > 24 ? String(last.prefix(21)) + "…" : last
        let title = segments.count == 1 ? host + "/" + tail : host + "/…/" + tail
        if title.count > 40 {
            return String(title.prefix(19)) + "…" + String(title.suffix(18))
        }
        return title
    }

    /// Path tails that carry no name of their own, so a URL ending in one shows its host alone.
    private static let namelessSegments: Set<String> = [
        "watch", "view", "index", "index.html", "index.php", "home", "default", "page"
    ]

    /// Titles past the limit keep their head and end in a single ellipsis.
    private static func capped(_ title: String, at limit: Int) -> String {
        guard title.count > limit else { return title }
        return String(title.prefix(limit - 3)) + "…"
    }

    /// `!3190` for merge requests, `#123` for issues and pull requests.
    /// Matches GitLab (`/-/merge_requests/`, `/-/issues/`) and GitHub-style
    /// (`/pull/`, `/issues/`) paths on any host.
    static func forgeReference(for url: URL) -> String? {
        let segments = url.path.split(separator: "/").map(String.init)
        // GitLab nests the kind behind /-/: /group/project/-/merge_requests/3190
        if let dash = segments.firstIndex(of: "-"),
           dash + 2 < segments.count,
           let id = Int(segments[dash + 2]) {
            switch segments[dash + 1] {
            case "merge_requests": return "!\(id)"
            case "issues": return "#\(id)"
            default: break
            }
        }
        // GitHub style: /owner/repo/pull/123 or /owner/repo/issues/123
        if segments.count >= 2, let id = Int(segments.last ?? "") {
            let kind = segments[segments.count - 2]
            if kind == "pull" || kind == "issues" { return "#\(id)" }
        }
        return nil
    }

    /// Hostless URLs (mailto:, custom schemes) have no host to lean on, so
    /// they only get the length cap.
    static func compactFallback(_ absolute: String) -> String {
        guard absolute.count > 40 else { return absolute }
        return String(absolute.prefix(19)) + "…" + String(absolute.suffix(18))
    }

    @MainActor
    static func containsLinks(in source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> Bool {
        prettyAttributed(source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories).runs.contains { $0.link != nil }
    }

    static func isBareDisplay(_ display: String, url: URL) -> Bool {
        if url.isFileURL || url.host == nil { return false }
        guard MarkdownLinkTarget.canShortenBareLink(display) else { return false }
        var d = display.trimmed
        if d.hasPrefix("<"), d.hasSuffix(">"), d.count >= 2 {
            d = String(d.dropFirst().dropLast())
        }
        while let last = d.last, ".,;:!?)]}>".contains(last) { d.removeLast() }
        if d == url.absoluteString { return true }
        if (d.hasPrefix("http://") || d.hasPrefix("https://")) && !d.contains(" ") && !d.contains("\n") {
            return true
        }
        return false
    }

    /// A bare domain as people type it in chat: tivano.app, www.tivano.app/pricing?a=1.
    /// The lookbehind is not supported by Swift's `Regex`, so this stays on
    /// `NSRegularExpression`.
    private static let bareDomainPattern = try? NSRegularExpression(
        pattern: "(?<![A-Za-z0-9@._/-])((?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\\.)+[A-Za-z]{2,24})(/[^\\s<>()，。；：！？、（）【】《》〈〉「」『』〔〕“”‘’…]*)?",
        options: [.caseInsensitive])

    /// TLDs a chat linkifier is sure of. Curated, not every TLD: a file name
    /// (MarkdownView.swift, index.html, package.json) has a bare domain's shape.
    private static let bareDomainTLDs: Set<String> = [
        "com", "org", "net", "edu", "gov", "mil", "info", "biz", "io", "ai", "app", "dev", "co", "me",
        "xyz", "site", "online", "store", "shop", "tech", "cloud", "tools", "blog", "fm", "gg", "so", "tv",
        "live", "news", "studio", "design", "social", "works", "codes", "run", "page", "link", "chat", "bot",
        "art", "fun", "space", "world", "email", "group", "team", "digital", "agency", "solutions", "software",
        "systems", "network", "media", "photo", "video", "games", "zone", "city", "life", "one", "plus", "pro",
        "nl", "de", "be", "uk", "fr", "es", "it", "se", "no", "dk", "fi", "is", "ch", "at", "pl", "ie", "eu",
        "ca", "us", "au", "nz", "jp", "cn", "in", "br", "mx", "za", "pt", "gr", "cz", "ro", "hu", "sk", "kr",
        "sg", "hk", "tw", "th", "my", "id", "ph", "vn", "tr", "il", "ae", "sa", "cl", "ar", "pe"
    ]

    private static func mayContainBareDomain(_ slice: AttributedSubstring) -> Bool {
        var afterDot = false
        for scalar in slice.unicodeScalars {
            let value = scalar.value
            // ICU case folding can also match non-ASCII letters to [A-Za-z].
            if afterDot && ((65...90).contains(value) || (97...122).contains(value) || value >= 128) {
                return true
            }
            afterDot = value == 46
        }
        return false
    }

    /// Links the bare domains Foundation leaves alone: `tivano.app` typed in chat
    /// reads as a link with its favicon, the same as a full URL does.
    private static func autolinkedBareDomains(_ parsed: AttributedString) -> AttributedString {
        guard let pattern = bareDomainPattern else { return parsed }
        var out: AttributedString?
        for run in parsed.runs {
            let slice = parsed[run.range]
            if run.link != nil || (run.inlinePresentationIntent ?? []).contains(.code) || !mayContainBareDomain(slice) {
                out?.append(AttributedString(slice))
                continue
            }
            let text = String(slice.characters)
            let ns = text as NSString
            let matches = pattern.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            let trimSet = ".,;:!?'\""
            var candidates: [(range: Range<String.Index>, count: Int, url: URL)] = []
            for match in matches {
                guard let range = Range(match.range, in: text) else { continue }
                var matchText = text[range]
                // Trailing punctuation belongs to the sentence, not the link.
                while let last = matchText.last, trimSet.contains(last) { matchText = matchText.dropLast() }
                guard !matchText.isEmpty else { continue }
                let domainPart = matchText.firstIndex(of: "/").map { matchText[..<$0] } ?? matchText
                let lastLabel = domainPart.split(separator: ".").last?.lowercased() ?? ""
                guard bareDomainTLDs.contains(lastLabel),
                      let url = URL(string: "https://" + String(matchText)) else { continue }
                candidates.append((range: range, count: matchText.count, url: url))
            }
            guard !candidates.isEmpty else {
                out?.append(AttributedString(slice))
                continue
            }
            var built: AttributedString
            if let existing = out {
                out = nil
                built = existing
            } else {
                built = run.range.lowerBound > parsed.startIndex
                    ? AttributedString(parsed[parsed.startIndex..<run.range.lowerBound])
                    : AttributedString()
            }
            // Offsets are Characters throughout: the regex reports UTF-16 ranges, and
            // `Range(_:in:)` turns one back into the text's own indices, so a sentence with
            // an emoji or an accent before the domain still links the domain itself.
            var cursor = 0
            var pieceIndex = slice.characters.startIndex
            var pieceOffset = 0
            var textIndex = text.startIndex
            var textOffset = 0
            func piece(_ span: Range<Int>) -> AttributedString {
                let lo = slice.characters.index(pieceIndex, offsetBy: span.lowerBound - pieceOffset)
                let hi = slice.characters.index(lo, offsetBy: span.count)
                pieceIndex = hi
                pieceOffset = span.upperBound
                return AttributedString(slice[lo..<hi])
            }
            for candidate in candidates {
                let distance = text.distance(from: textIndex, to: candidate.range.lowerBound)
                let start = textOffset + distance
                textIndex = candidate.range.lowerBound
                textOffset = start
                guard start >= cursor else { continue }
                let end = start + candidate.count
                if start > cursor { built.append(piece(cursor..<start)) }
                var linkSlice = piece(start..<end)
                linkSlice.link = candidate.url
                built.append(linkSlice)
                cursor = end
            }
            let count = textOffset + text.distance(from: textIndex, to: text.endIndex)
            if cursor < count { built.append(piece(cursor..<count)) }
            out = built
        }
        return out ?? parsed
    }

    private static func baseAttributed(_ source: String, linkBase: String? = nil) -> AttributedString {
        var contextDirectories: [String] = []
        var probes: [MarkdownLinkTarget.CodePathProbe] = []
        return baseAttributed(source, linkBase: linkBase, contextDirectories: &contextDirectories, probes: &probes)
    }

    private static func baseAttributed(_ source: String, linkBase: String?, contextDirectories: inout [String], probes: inout [MarkdownLinkTarget.CodePathProbe]) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        return autolinkedBareDomains(
            MarkdownLinkTarget.autolinkedLocalPaths(
                MarkdownLinkTarget.endingBareLinksAtPunctuation(parsed, source: source),
                base: linkBase,
                requireExistingCodeSpans: true,
                contextDirectories: &contextDirectories,
                probes: &probes
            )
        )
    }
}

/// Base point size for link paragraphs. SwiftUI's `.font` environment is
/// opaque, so non-default contexts set this explicitly; zero resolves to the current
/// Content size in the view body, where Observation can track it.
private struct MarkdownPointSizeKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

/// Whether the paragraph renders in secondary styling (quotes, thinking).
/// Threaded explicitly for the same reason as the point size above.
private struct MarkdownDimmedKey: EnvironmentKey {
    static let defaultValue = false
}

/// Whether the paragraph's text is still arriving, so its parses bypass the shared caches.
private struct MarkdownStreamingKey: EnvironmentKey {
    static let defaultValue = false
}

/// Whether each block selects its own text. On everywhere, replies included: a
/// finished reply's blocks are copyable at all times, one paragraph at a time. Whole
/// replies go to the clipboard as markdown through the row menu's Copy (`MessageText`).
private struct MarkdownBlockSelectionKey: EnvironmentKey {
    static let defaultValue = true
}

private struct MarkdownProseRunsKey: EnvironmentKey {
    static let defaultValue = true
}

/// The owner of the Markdown being drawn (a timeline row's ID), so per-block state that
/// outlives a remount, such as an expanded code block or table, stays with its message.
private struct MarkdownMemoryScopeKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var markdownMemoryScope: String? {
        get { self[MarkdownMemoryScopeKey.self] }
        set { self[MarkdownMemoryScopeKey.self] = newValue }
    }
    var markdownPointSize: CGFloat {
        get { self[MarkdownPointSizeKey.self] }
        set { self[MarkdownPointSizeKey.self] = newValue }
    }
    var markdownDimmed: Bool {
        get { self[MarkdownDimmedKey.self] }
        set { self[MarkdownDimmedKey.self] = newValue }
    }
    var markdownStreaming: Bool {
        get { self[MarkdownStreamingKey.self] }
        set { self[MarkdownStreamingKey.self] = newValue }
    }
    var markdownBlockSelection: Bool {
        get { self[MarkdownBlockSelectionKey.self] }
        set { self[MarkdownBlockSelectionKey.self] = newValue }
    }
    var markdownProseRuns: Bool {
        get { self[MarkdownProseRunsKey.self] }
        set { self[MarkdownProseRunsKey.self] = newValue }
    }
}

/// `.textSelection(.enabled)` only for idle blocks whose environment allows selection.
struct MarkdownBlockSelection: ViewModifier {
    var isLive = false
    @Environment(\.markdownBlockSelection) private var enabled
    @Environment(\.markdownStreaming) private var streaming
    func body(content: Content) -> some View {
        // SwiftUI rebuilds the whole TextKit layout for selectable text on every content change.
        if enabled && !streaming && !isLive {
            content.textSelection(.enabled)
        } else {
            content.textSelection(.disabled)
        }
    }
}

@MainActor
enum FaviconCache {
    private static var memory: [String: NSImage] = [:]
    private static let failedLimit = 512

    static func cached(host: String) -> NSImage? {
        memory[host.lowercased()]
    }

    static func needsFetch(host: String) -> Bool {
        let key = host.lowercased()
        if memory[key] != nil || failed.contains(key) { return false }
        guard isPublic(host: key) else {
            rememberFailed(key)
            return false
        }
        return true
    }

    /// Hosts with no icon are remembered too, and concurrent asks share one request: a streaming
    /// reply restarts its row's task on every token, and scrolling re-runs it on every appear.
    private static var failed: Set<String> = []
    private static var inFlight: [String: Task<NSImage?, Never>] = [:]

    private static func rememberFailed(_ key: String) {
        guard !failed.contains(key) else { return }
        if failed.count >= failedLimit {
            failed.removeAll(keepingCapacity: true)
        }
        failed.insert(key)
    }

    fileprivate static func clearCache() {
        memory.removeAll(keepingCapacity: false)
        failed.removeAll(keepingCapacity: false)
    }

    static func image(for host: String) async -> NSImage? {
        let key = host.lowercased()
        if let hit = memory[key] { return hit }
        guard !failed.contains(key) else { return nil }
        // Icons come from a service on the web, so the host is told to it. Tool output is
        // full of names that belong to this machine and this network; those never leave.
        guard isPublic(host: key) else {
            rememberFailed(key)
            return nil
        }
        if let task = inFlight[key] { return await task.value }
        let task = Task { () -> NSImage? in
            guard let data = await iconData(for: key) else { return nil }
            let processed = await Task.detached(priority: .utility) {
                processedIconData(data)
            }.value
            guard let processed, let image = NSImage(data: processed) else { return nil }
            image.size = NSSize(width: 14, height: 14)
            return image
        }
        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil
        if let image {
            if memory.count >= 300 { memory.removeAll(keepingCapacity: true) }
            memory[key] = image
            RichLink.bumpAssetGeneration()
        } else {
            rememberFailed(key)
        }
        return image
    }

    /// The icon the host itself serves. Fetching `/favicon.ico` from the host keeps the
    /// hosts a reply links to away from a third-party favicon service; a host that serves
    /// nothing gets no icon, and a private host is refused before this is reached (see
    /// `isPublic(host:)`).
    private static func iconData(for host: String) async -> Data? {
        guard let url = URL(string: "https://\(host)/favicon.ico") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              NSImage(data: data) != nil else { return nil }
        return data
    }

    nonisolated private static func processedIconData(_ data: Data) -> Data? {
        guard let clean = cleaned(data) else { return nil }
        return resizedIcon(clean).tiffRepresentation
    }

    nonisolated private static func cleaned(_ data: Data) -> NSImage? {
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let long = max(image.size.width, image.size.height)
        let scale = long > 64 ? 64 / long : 1
        let width = max(1, Int((image.size.width * scale).rounded()))
        let height = max(1, Int((image.size.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height),
                   from: NSRect(origin: .zero, size: image.size),
                   operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        removeWhitePlate(in: rep)
        let out = NSImage(size: NSSize(width: width, height: height))
        out.addRepresentation(rep)
        return out
    }

    nonisolated private static func removeWhitePlate(in rep: NSBitmapImageRep) {
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard width > 0, height > 0 else { return }
        func channels(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int)? {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return nil }
            return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()),
                    Int((c.blueComponent * 255).rounded()), Int((c.alphaComponent * 255).rounded()))
        }
        func isWhite(_ p: (r: Int, g: Int, b: Int, a: Int)) -> Bool {
            guard p.a > 200 else { return false }
            let lo = min(p.r, min(p.g, p.b))
            let hi = max(p.r, max(p.g, p.b))
            return lo >= 236 && hi - lo <= 20
        }
        var plate = [Bool](repeating: false, count: width * height)
        var stack: [Int] = []
        for x in 0..<width {
            for y in [0, height - 1] {
                if let p = channels(x, y), isWhite(p), !plate[y * width + x] {
                    plate[y * width + x] = true
                    stack.append(y * width + x)
                }
            }
        }
        for y in 0..<height {
            for x in [0, width - 1] {
                if let p = channels(x, y), isWhite(p), !plate[y * width + x] {
                    plate[y * width + x] = true
                    stack.append(y * width + x)
                }
            }
        }
        while let idx = stack.popLast() {
            let x = idx % width
            let y = idx / width
            let neighbours = [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
            for (nx, ny) in neighbours {
                guard nx >= 0, nx < width, ny >= 0, ny < height, !plate[ny * width + nx] else { continue }
                guard let p = channels(nx, ny), isWhite(p) else { continue }
                plate[ny * width + nx] = true
                stack.append(ny * width + nx)
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let r = Int((c.redComponent * 255).rounded())
                let g = Int((c.greenComponent * 255).rounded())
                let b = Int((c.blueComponent * 255).rounded())
                let lo = min(r, min(g, b))
                if plate[y * width + x] {
                    rep.setColor(NSColor(deviceRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: 0), atX: x, y: y)
                    continue
                }
                let hasPlateNeighbour = (x + 1 < width && plate[y * width + x + 1])
                    || (x - 1 >= 0 && plate[y * width + x - 1])
                    || (y + 1 < height && plate[(y + 1) * width + x])
                    || (y - 1 >= 0 && plate[(y - 1) * width + x])
                guard hasPlateNeighbour, lo >= 160 else { continue }
                let alpha = 1 - Double(lo) / 255
                guard alpha > 0.02 else {
                    rep.setColor(NSColor(deviceRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: 0), atX: x, y: y)
                    continue
                }
                func unpremult(_ v: Double) -> Double {
                    min(1, max(0, (v / 255 - (1 - alpha)) / alpha))
                }
                rep.setColor(NSColor(deviceRed: unpremult(Double(r)), green: unpremult(Double(g)), blue: unpremult(Double(b)), alpha: alpha), atX: x, y: y)
            }
        }
    }

    /// Suffixes that only ever name something inside a network, never a site on the web.
    private static let privateSuffixes = [
        ".local", ".localhost", ".localdomain", ".internal", ".intranet",
        ".lan", ".home", ".home.arpa", ".test", ".invalid", ".corp",
    ]

    /// Whether a host is one a public favicon service could possibly know: not the loopback,
    /// not a bare machine name, not one of the private suffixes, and not an address in the
    /// ranges that never leave a network. A host that fails any of these is never asked about.
    static func isPublic(host: String) -> Bool {
        guard !host.isEmpty, host != "localhost" else { return false }
        // An IPv6 literal (no brackets by the time it comes off a URL) has no favicon worth
        // the request, and half of them are link-local or unique-local addresses.
        guard !host.contains(":") else { return false }
        for suffix in privateSuffixes where host.hasSuffix(suffix) { return false }
        // A single label with no dot in it is a machine on this network, not a site.
        guard host.contains(".") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        var octets: [Int] = []
        for label in labels {
            guard let value = Int(label), (0...255).contains(value) else { break }
            octets.append(value)
        }
        guard octets.count == 4, octets.count == labels.count else { return true }
        switch (octets[0], octets[1]) {
        case (0, _), (10, _), (127, _): return false
        case (169, 254), (192, 168): return false
        case (172, 16...31): return false
        // Carrier-grade NAT, which tunnels and VPNs hand out.
        case (100, 64...127): return false
        default: return true
        }
    }

    nonisolated private static func resizedIcon(_ image: NSImage) -> NSImage {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 28, pixelsHigh: 28,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: 28, height: 28),
                   from: NSRect(origin: .zero, size: image.size),
                   operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: NSSize(width: 14, height: 14))
        out.addRepresentation(rep)
        return out
    }
}

struct InlineText: View {
    let source: String
    /// Set when the caller already branched on containsLinks, so the check runs once.
    let hasLinks: Bool?
    /// The caller is a bubble that hugs its text: no full-width frame.
    var hugsContent = false
    var lineSpacingOverride: CGFloat? = nil
    var contextDirectories: [String] = []
    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownDimmed) private var dimmed
    @Environment(\.markdownStreaming) private var streaming
    @Environment(\.hydraMentionPersonas) private var hydraMentionPersonas
    @Environment(\.hydraMentionTargets) private var hydraMentionTargets
    @Environment(\.markdownLinkBase) private var markdownLinkBase
    @Environment(\.openURL) private var openURL
    @State private var faviconRevision = 0
    @State private var layoutRevision = 0
    /// The link paragraph's text view, for the hover that sets the cursor.
    @State private var linkView = WeakView()
    /// Whether the pointing hand is up over a link, so hover only sets the cursor on change.
    @State private var showsHand = false
    /// The head whose card is up, so hover only re-shows the card on change.
    @State private var hoveredHeadID: UUID?

    init(_ source: String, hasLinks: Bool? = nil, hugsContent: Bool = false, lineSpacingOverride: CGFloat? = nil, contextDirectories: [String] = []) {
        self.source = source
        self.hasLinks = hasLinks
        self.hugsContent = hugsContent
        self.lineSpacingOverride = lineSpacingOverride
        self.contextDirectories = contextDirectories
    }

    var body: some View {
        // faviconRevision read so loaded favicons rebuild the text.
        let _ = faviconRevision
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        let scaled = (resolvedSize * 2).rounded() / 2
        let codeSize = TypeScale.shared.code(max(9, scaled - CGFloat(TypeScale.shared.content - TypeScale.stockContent) - 1))
        // Local file links have no host, but still need the native link opener.
        let pretty: AttributedString? = hasLinks == nil ? RichLink.prettyAttributed(source, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories) : nil
        let hasLinkText = hasLinks ?? pretty!.runs.contains { $0.link != nil }
        if hasLinkText {
            // An AppKit view has no text baseline of its own, so a list's marker sat on the
            // paragraph's top edge and the text started a line below it. The first line's
            // baseline is the base font's ascender from the top; the last is one line up
            // from the bottom. Measured once per size and kept: the alignment guides run
            // off the main actor, so they take the two numbers rather than the font.
            let metrics = Self.metrics(pointSize: scaled)
            let ascender = metrics.ascender
            let lineHeight = metrics.lineHeight
            // Stable hosts and video ids key the link work, so a streamed token with no
            // new link leaves the task alone.
            let assetPlan = RichLink.linkAssetPlan(for: source, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories)
            // The hover and the host callback keep only the text view's weak box and the
            // hand binding: the hover responder and the representable must not keep this
            // paragraph (and its styled text) alive after it scrolls away.
            let linkBox = linkView
            let targets = hydraMentionTargets
            let layoutRev = $layoutRevision
            LinkParagraphView(source: source, pointSize: scaled, codePointSize: codeSize, lineSpacingOverride: lineSpacingOverride, dimmed: dimmed, streaming: streaming, revision: faviconRevision, layoutRevision: layoutRevision, mentions: hydraMentionPersonas, targets: hydraMentionTargets, linkBase: markdownLinkBase, contextDirectories: contextDirectories, hugsContent: hugsContent, onOpenHead: { url in openURL(url) }, onInvalidateLayout: { layoutRev.wrappedValue &+= 1 }, onHost: { [weak linkBox] view in linkBox?.value = view })
                .frame(maxWidth: hugsContent ? nil : .infinity, alignment: .leading)
                .alignmentGuide(.firstTextBaseline) { _ in ascender }
                .alignmentGuide(.lastTextBaseline) { $0.height - lineHeight + ascender }
                // The pointing hand over links and the head card over a mention, from here
                // rather than the text view's own tracking (see `LinkHoverModifier`).
                .modifier(LinkHoverModifier(linkView: linkBox, showsHand: $showsHand, hoveredHeadID: $hoveredHeadID, personas: hydraMentionPersonas, targets: targets))
                // Stable hosts and video ids key the link work, so a streamed token with no
                // new link leaves the task alone.
                .task(id: assetPlan.needsFetch ? assetPlan.key : "") { [source, streaming, markdownLinkBase, contextDirectories, needsFetch = assetPlan.needsFetch, revision = $faviconRevision] in
                    guard needsFetch else { return }
                    await Self.fetchLinkAssets(source: source, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories, revision: revision)
                }
        } else {
            // Link-free, so the attributed string renders as one Text; bold, italic and
            // code come through as inline presentation intents. Streamed characters fade
            // in through the veil.
            VeiledText(RichLink.scaledPrettyAttributed(source, pretty: pretty, codePointSize: codeSize, streaming: streaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories))
                .lineSpacing(lineSpacingOverride ?? TypeScale.proseLineSpacing(scaled))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: hugsContent ? nil : .infinity, alignment: .leading)
        }
    }

    @MainActor
    static func scaledInlineCode(_ source: AttributedString, pointSize: CGFloat) -> AttributedString {
        guard source.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) else { return source }
        var result = source
        for run in source.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].font = .system(size: pointSize, design: .monospaced)
        }
        return result
    }

    private struct MetricsKey: Hashable {
        let pointSize: CGFloat
        let serif: Bool
    }

    /// The base font's baseline numbers, measured once per point size and typeface. Asking AppKit for a
    /// font and its metrics on every render of every link paragraph is work with one answer.
    @MainActor private static var metricsBySize: [MetricsKey: (ascender: CGFloat, lineHeight: CGFloat)] = [:]

    @MainActor
    private static func metrics(pointSize: CGFloat) -> (ascender: CGFloat, lineHeight: CGFloat) {
        let key = MetricsKey(pointSize: pointSize, serif: TypeScale.shared.serif)
        if let known = metricsBySize[key] { return known }
        let font = ThemeTypeface.nsFont(size: pointSize)
        let measured = (ceil(font.ascender), ceil(font.ascender - font.descender + font.leading))
        metricsBySize[key] = measured
        return measured
    }

    /// Static so the `.task` above keeps only the paragraph's source and the refresh
    /// binding, never the whole view value (and its styled text) after it goes away.
    /// Fetches favicons for each link host and video titles for each video link.
    static func fetchLinkAssets(source: String, streaming: Bool, linkBase: String? = nil, contextDirectories: [String] = [], revision: Binding<Int>) async {
        await fetchLinkAssets(sources: [source], streamingLast: streaming, linkBase: linkBase, contextDirectories: contextDirectories, revision: revision)
    }

    static func fetchLinkAssets(sources: [String], streamingLast: Bool = false, linkBase: String? = nil, contextDirectories: [String] = [], revision: Binding<Int>) async {
        guard !sources.isEmpty else { return }
        let lastIndex = sources.count - 1
        let extracted = await MainActor.run {
            sources.enumerated().compactMap { index, source -> (source: String, hosts: [String], videos: [String])? in
                guard !source.isEmpty else { return nil }
                let (hosts, videos) = RichLink.linkAssets(for: source, streaming: streamingLast && index == lastIndex, linkBase: linkBase, contextDirectories: contextDirectories)
                guard !(hosts.isEmpty && videos.isEmpty) else { return nil }
                return (source, hosts, videos)
            }
        }
        var anyChanged = false
        var toInvalidate: [String] = []
        for item in extracted {
            var changed = false
            for host in item.hosts where FaviconCache.cached(host: host) == nil {
                if await FaviconCache.image(for: host) != nil { changed = true }
            }
            for id in item.videos {
                if await LinkTitles.title(forVideo: id) != nil { changed = true }
            }
            if changed {
                anyChanged = true
                toInvalidate.append(item.source)
            }
        }
        if anyChanged {
            await MainActor.run {
                for source in toInvalidate { RichLink.invalidate(source) }
                revision.wrappedValue += 1
            }
        }
    }

    @MainActor
    static func attributed(_ source: String, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> AttributedString {
        RichLink.prettyAttributed(source, streaming: streaming, linkBase: linkBase, contextDirectories: contextDirectories)
    }
}

/// A hover flag kept in an object instead of view state. A code block's body holds its whole
/// text, counts its lines and cuts its head off; running all of that again because the
/// pointer crossed the block is what made the copy control feel sticky over a big dump.
/// Only the control reads this, so only the control re-renders.
@MainActor
@Observable
private final class BlockHover {
    var isHovering = false
}

/// The copy control on a code block's header, in a view of its own so the hover that
/// reveals it never reaches the block's text.
private struct CodeBlockCopyButton: View {
    let text: String
    let hover: BlockHover

    var body: some View {
        CopyButton(text: text)
            .opacity(hover.isHovering ? 1 : 0)
            .pointerStyle(.default)
    }
}

@MainActor
private final class CodeMetrics {
    private var source = ""
    private var count = 1
    private(set) var prefix = ""
    private var prefixComplete = false

    func update(_ code: String, limit: Int) -> Int {
        guard source != code else { return count }
        let append = code.utf8.starts(with: source.utf8)
        let offset = append ? source.utf8.count : 0
        if !append { count = 1; prefix = ""; prefixComplete = false }
        let start = code.utf8.index(code.utf8.startIndex, offsetBy: offset)
        var prefixBytes: [UInt8] = []
        for byte in code.utf8[start...] {
            if byte == 10 { count += 1 }
            if !prefixComplete {
                if count > limit { prefixComplete = true }
                else { prefixBytes.append(byte) }
            }
        }
        prefix += String(decoding: prefixBytes, as: UTF8.self)
        source = code
        return count
    }
}

struct CodeBlock: View {
    let language: String?
    let code: String

    @State private var hover = BlockHover()
    @Environment(\.markdownMemoryScope) private var memoryScope
    /// The reader's own toggle; nil until they press it, so a remounted block takes its
    /// remembered state on the first layout.
    @State private var toggled: Bool?
    @State private var metrics = CodeMetrics()

    /// Long dumps render collapsed: materializing thousands of lines at once is what
    /// makes expanding feel laggy. The full text is one instant tap away.
    private static let collapsedLineLimit = 120
    private static let memoryLimit = 500

    private struct MemoryKey: Hashable {
        let scope: String
        let language: String?
        let utf8Count: Int
        let digest: Int

        init(scope: String, language: String?, code: String) {
            self.scope = scope
            self.language = language
            self.utf8Count = code.utf8.count
            var hasher = Hasher()
            hasher.combine(language)
            hasher.combine(code)
            self.digest = hasher.finalize()
        }
    }

    /// Expanded code blocks remembered across row recycling so remounting a block keeps
    /// its expanded height on the first layout.
    @MainActor private static var expandedBlocks: Set<MemoryKey> = []

    @MainActor
    private static func rememberShowsAll(_ expanded: Bool, for key: MemoryKey) {
        if expanded {
            if expandedBlocks.count >= memoryLimit { expandedBlocks.removeAll(keepingCapacity: true) }
            expandedBlocks.insert(key)
        } else {
            expandedBlocks.remove(key)
        }
    }

    private var remembersExpanded: Bool {
        guard let memoryScope, !Self.expandedBlocks.isEmpty else { return false }
        return Self.expandedBlocks.contains(MemoryKey(scope: memoryScope, language: language, code: code))
    }

    init(language: String?, code: String) {
        self.language = language
        self.code = code
    }

    var body: some View {
        // A count of newlines, not a split: hovering re-runs this body, and a big dump split
        // into an array of lines on every hover is what made the copy button feel sticky.
        let lineCount = metrics.update(code, limit: Self.collapsedLineLimit)
        let showsAll = toggled ?? (lineCount > Self.collapsedLineLimit && remembersExpanded)
        let truncated = !showsAll && lineCount > Self.collapsedLineLimit
        let visible = truncated ? metrics.prefix : code
        // The box alone: the hover handler must not keep this block (and its whole
        // text) alive after it scrolls away.
        let hoverBox = hover
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language ?? Chrome.localized("code"))
                    .font(.chat(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                Spacer()
                CodeBlockCopyButton(text: code, hover: hover)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.top, 7)
            ScrollView(.horizontal, showsIndicators: false) {
                // Code streams line by line and veils in like prose.
                VeiledText(verbatim: visible)
                    .font(.code(.callout))
                    .lineSpacing(TypeScale.codeLineSpacing(TypeScale.shared.code(12)))
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 13)
                    .padding(.top, 6)
            }
            if lineCount > Self.collapsedLineLimit {
                Button(showsAll ? Chrome.localized("Show less") : String(format: Chrome.localized("Show all %lld lines"), lineCount)) {
                    let expanded = !showsAll
                    toggled = expanded
                    if let memoryScope {
                        Self.rememberShowsAll(expanded, for: MemoryKey(scope: memoryScope, language: language, code: code))
                    }
                }
                .buttonStyle(.link)
                .font(.chat(.caption))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .pointerStyle(.default)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
        .onHover { [weak hoverBox] in hoverBox?.isHovering = $0 }
    }


}

struct MarkdownImageBlock: View {
    let alt: String
    let source: String

    var body: some View {
        if let path = PreviewImages.localImagePath(source) {
            AttachmentStrip(attachments: [PreviewImages.attachment(for: path)], medium: true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
        } else {
            InlineText(alt.isEmpty ? source : alt, hasLinks: false)
        }
    }
}

struct TableBlock: View {
    let header: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let contextDirectories: [String]
    private let memoryKey: MemoryKey

    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownMemoryScope) private var memoryScope
    @Environment(\.markdownStreaming) private var streaming
    @Environment(\.markdownLinkBase) private var markdownLinkBase
    /// The reader's own toggle; nil until they press it (see `remembersExpanded`).
    @State private var toggled: Bool?
    /// The outer prose container's width, rounded to whole points so sub-point jitter does
    /// not relayout the table. Seeded from memory or the last observed container width.
    /// The forget generation this table's width was measured in: a table still mounted
    /// across `forgetMeasuredWidths()` must not write its older width back.
    @State private var widthGeneration: Int
    @State private var availableWidth: CGFloat

    private static let collapsedRowLimit = 30
    private static let memoryLimit = 500

    private struct MemoryKey: Hashable {
        let headerCount: Int
        let rowCount: Int
        let digest: Int

        /// The header, the row count and the first and last rows: enough to tell tables
        /// apart without walking thousands of hidden rows on every scroll-time mount.
        init(header: [String], rows: [[String]]) {
            self.headerCount = header.count
            self.rowCount = rows.count
            var hasher = Hasher()
            hasher.combine(header)
            hasher.combine(rows.first)
            hasher.combine(rows.last)
            self.digest = hasher.finalize()
        }
    }

    /// Last measured width and expanded state per table, so a remounted table wraps and
    /// expands identically on its first layout.
    @MainActor private static var measuredWidths: [MemoryKey: CGFloat] = [:]
    /// Last positive container width observed by any table in the current width generation,
    /// used as a fallback so newly mounted or streaming tables avoid an unmeasured frame.
    @MainActor private static var lastContainerWidth: CGFloat = 0
    private struct ScopedKey: Hashable {
        let scope: String
        let table: MemoryKey
    }
    @MainActor private static var expandedTables: Set<ScopedKey> = []

    /// The pane width changed: remembered widths would wrap remounted tables wrongly.
    @MainActor
    static func forgetMeasuredWidths() {
        measuredWidths.removeAll(keepingCapacity: true)
        lastContainerWidth = 0
        currentWidthGeneration &+= 1
    }
    @MainActor private static var currentWidthGeneration = 0

    #if DEBUG
    @MainActor private static var debugForgetObserver: (any NSObjectProtocol)?

    @MainActor
    private static func installDebugForgetObserverIfNeeded() {
        guard debugForgetObserver == nil else { return }
        debugForgetObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("TivanoDebugForgetRowMemories"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Self.forgetMeasuredWidths()
            }
        }
    }
    #endif

    @MainActor
    private static func rememberContainerWidth(_ width: CGFloat) {
        #if DEBUG
        installDebugForgetObserverIfNeeded()
        #endif
        guard width > 0 else { return }
        lastContainerWidth = width
    }

    @MainActor
    private static func rememberWidth(_ width: CGFloat, for key: MemoryKey) {
        rememberContainerWidth(width)
        guard width > 0 else { return }
        if measuredWidths[key] == width { return }
        if measuredWidths.count >= memoryLimit { measuredWidths.removeAll(keepingCapacity: true) }
        measuredWidths[key] = width
    }

    @MainActor
    private static func rememberShowsAll(_ expanded: Bool, for key: ScopedKey) {
        if expanded {
            if expandedTables.count >= memoryLimit { expandedTables.removeAll(keepingCapacity: true) }
            expandedTables.insert(key)
        } else {
            expandedTables.remove(key)
        }
    }

    init(header: [String], alignments: [MarkdownTableAlignment] = [], rows: [[String]], contextDirectories: [String] = []) {
        self.header = header
        self.alignments = alignments
        self.rows = rows
        self.contextDirectories = contextDirectories
        let key = MemoryKey(header: header, rows: rows)
        self.memoryKey = key
        _availableWidth = State(initialValue: Self.measuredWidths[key] ?? Self.lastContainerWidth)
        _widthGeneration = State(initialValue: Self.currentWidthGeneration)
    }

    private var remembersExpanded: Bool {
        guard let memoryScope, !Self.expandedTables.isEmpty else { return false }
        return Self.expandedTables.contains(ScopedKey(scope: memoryScope, table: memoryKey))
    }

    private struct CellKey: Hashable {
        let source: String
        let codePointSize: CGFloat
        let linkBase: String?
        let contextDirectories: [String]
    }

    private struct CachedCell {
        let attributed: AttributedString
        let probes: [MarkdownLinkTarget.CodePathProbe]
    }

    private static let cellCacheLimit = 1000
    private static let cellCacheCostLimit = 4 * 1024 * 1024
    private static let cellCacheEntryCostLimit = 512 * 1024

    /// Cell runs by source text, so a re-layout joins cached runs instead of re-parsing.
    @MainActor private static var cellCache = RecentCache<CellKey, CachedCell>(limit: cellCacheLimit, costLimit: cellCacheCostLimit, entryCostLimit: cellCacheEntryCostLimit)

    @MainActor
    fileprivate static func clearCache() {
        cellCache = RecentCache<CellKey, CachedCell>(limit: cellCacheLimit, costLimit: cellCacheCostLimit, entryCostLimit: cellCacheEntryCostLimit)
        MarkdownTableSolver.clearCache()
    }

    @MainActor
    fileprivate static func trimOlderGeneration() {
        cellCache.dropOlderGeneration()
        MarkdownTableSolver.trimOlderGeneration()
    }

    @MainActor
    private static func cell(_ source: String, codePointSize: CGFloat, streaming: Bool = false, linkBase: String? = nil, contextDirectories: [String] = []) -> AttributedString {
        MarkdownMemoryPressure.armIfNeeded()
        let normalized = MarkdownParser.normalizeTableCell(source)
        if streaming {
            return InlineText.scaledInlineCode(InlineText.attributed(normalized, streaming: true, linkBase: linkBase, contextDirectories: contextDirectories), pointSize: codePointSize)
        }
        let key = CellKey(source: normalized, codePointSize: codePointSize, linkBase: linkBase, contextDirectories: contextDirectories)
        if let hit = cellCache.value(for: key), MarkdownLinkTarget.areProbesValid(hit.probes) {
            return hit.attributed
        }
        let resolved = RichLink.prettyAttributedWithProbes(normalized, streaming: false, linkBase: linkBase, contextDirectories: contextDirectories)
        let value = InlineText.scaledInlineCode(resolved.attributed, pointSize: codePointSize)
        cellCache.insert(CachedCell(attributed: value, probes: resolved.probes), for: key, cost: max(64, normalized.utf8.count * 12))
        return value
    }

    private static func textAlignment(for alignment: MarkdownTableAlignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    var body: some View {
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        let codeSize = TypeScale.shared.code(max(9, resolvedSize - CGFloat(TypeScale.shared.content - TypeScale.stockContent) - 1))
        let resolvedAlignments: [MarkdownTableAlignment] = (0..<header.count).map { column in
            column < alignments.count ? alignments[column] : .leading
        }
        let showsAll = toggled ?? remembersExpanded
        let visible = showsAll ? rows : Array(rows.prefix(Self.collapsedRowLimit))
        let headerStreaming = streaming && visible.isEmpty
        let isSerif = TypeScale.shared.serif

        var head: [AttributedString] = []
        head.reserveCapacity(header.count)
        var minimums = Array(repeating: CGFloat(0), count: header.count)
        var maximums = Array(repeating: CGFloat(0), count: header.count)
        var totals = Array(repeating: CGFloat(0), count: header.count)

        for column in header.indices {
            let raw = header[column]
            let normalizedSource = MarkdownParser.normalizeTableCell(raw)
            let attrCell = Self.cell(raw, codePointSize: codeSize, streaming: headerStreaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories)
            head.append(attrCell)
            let metrics = MarkdownTableSolver.cellMetrics(
                source: normalizedSource,
                attributed: attrCell,
                isHeader: true,
                pointSize: resolvedSize,
                codePointSize: codeSize,
                serif: isSerif,
                cacheable: !headerStreaming
            )
            minimums[column] = max(minimums[column], metrics.minWidth)
            maximums[column] = max(maximums[column], metrics.maxWidth)
            totals[column] += metrics.totalWidth
        }

        var cells: [[AttributedString]] = []
        cells.reserveCapacity(visible.count)
        for rowIndex in visible.indices {
            let rowStreaming = streaming && rowIndex == visible.count - 1
            let rawRow = visible[rowIndex]
            let limit = min(rawRow.count, head.count)
            var attrRow: [AttributedString] = []
            attrRow.reserveCapacity(limit)
            for column in 0..<limit {
                let raw = rawRow[column]
                let normalizedSource = MarkdownParser.normalizeTableCell(raw)
                let attrCell = Self.cell(raw, codePointSize: codeSize, streaming: rowStreaming, linkBase: markdownLinkBase, contextDirectories: contextDirectories)
                attrRow.append(attrCell)
                let metrics = MarkdownTableSolver.cellMetrics(
                    source: normalizedSource,
                    attributed: attrCell,
                    isHeader: false,
                    pointSize: resolvedSize,
                    codePointSize: codeSize,
                    serif: isSerif,
                    cacheable: !rowStreaming
                )
                minimums[column] = max(minimums[column], metrics.minWidth)
                maximums[column] = max(maximums[column], metrics.maxWidth)
                if rowStreaming && visible.count > 1 {
                    totals[column] = max(totals[column], metrics.totalWidth)
                } else {
                    totals[column] += metrics.totalWidth
                }
            }
            cells.append(attrRow)
        }

        let columnSpacing = (resolvedSize * 1.1).rounded()
        let rowSpacing = (resolvedSize * 0.6).rounded()
        let horizontalPadding = (resolvedSize * 0.95).rounded()
        let innerAvailable: CGFloat = availableWidth > 0 ? max(1, availableWidth - horizontalPadding * 2) : 0
        let plan = MarkdownTableSolver.resolvePlan(
            scopeKey: memoryScope,
            header: header,
            minimums: minimums,
            maximums: maximums,
            totals: totals,
            rowCount: visible.count,
            availableWidth: innerAvailable,
            columnSpacing: columnSpacing,
            streaming: streaming
        )
        if !streaming, availableWidth > 0, widthGeneration == Self.currentWidthGeneration {
            Self.rememberWidth(availableWidth, for: memoryKey)
        }
        let cardWidth: CGFloat? = availableWidth > 0 ? min(availableWidth, plan.tableWidth + horizontalPadding * 2) : nil

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal) {
                    MarkdownTableGridLayout(
                        columnWidths: plan.columnWidths,
                        alignments: resolvedAlignments,
                        hasBodyRows: !cells.isEmpty,
                        horizontalSpacing: columnSpacing,
                        verticalSpacing: rowSpacing
                    ) {
                        ForEach(head.indices, id: \.self) { column in
                            Text(head[column])
                                .fontWeight(.semibold)
                                .multilineTextAlignment(Self.textAlignment(for: resolvedAlignments[column]))
                        }
                        if !cells.isEmpty {
                            Divider()
                                .opacity(0.45)
                        }
                        ForEach(cells.indices, id: \.self) { row in
                            ForEach(head.indices, id: \.self) { column in
                                Text(column < cells[row].count ? cells[row][column] : AttributedString(""))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .multilineTextAlignment(Self.textAlignment(for: resolvedAlignments[column]))
                            }
                        }
                    }
                    .font(MarkdownBlockView.proseFont(pointSize: resolvedSize))
                    .lineSpacing((TypeScale.proseLineSpacing(resolvedSize) * 0.65).rounded())
                    .modifier(MarkdownBlockSelection())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: plan.tableWidth, alignment: .leading)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, (resolvedSize * 0.8).rounded())
                }
                // The timeline hides its own vertical indicator. That environment value also
                // reaches nested scroll views, so opt the table's horizontal indicator back in.
                .scrollIndicators(.visible, axes: .horizontal)
                if !showsAll, rows.count > Self.collapsedRowLimit {
                    Button(String(format: Chrome.localized("Show all %lld rows"), rows.count)) {
                        toggled = true
                        if let memoryScope {
                            Self.rememberShowsAll(true, for: ScopedKey(scope: memoryScope, table: memoryKey))
                        }
                    }
                    .buttonStyle(.link)
                    .font(.chat(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .pointerStyle(.default)
                }
            }
            .frame(minWidth: 0, maxWidth: cardWidth, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
            if width > 0 {
                Self.rememberContainerWidth(width)
                if !streaming { Self.rememberWidth(width, for: memoryKey) }
            }
            if widthGeneration != Self.currentWidthGeneration { widthGeneration = Self.currentWidthGeneration }
            if width != availableWidth { availableWidth = width }
        }
    }
}

/// Unwraps prose that the model hard-wrapped at a fixed column before the text
/// reaches the pasteboard. Anything that could be code is left untouched.
enum ProseReflow {
    static func reflowed(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var output: [String] = []
        var paragraph: [String] = []
        var fenceOpen = false
        var fenceLanguage = ""

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let trimmed = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }
            let canReflow = trimmed.count >= 2
                && fenceLanguage.isEmpty
                && zip(paragraph, trimmed).allSatisfy { raw, trimmedLine in
                    !trimmedLine.isEmpty && raw.first?.isWhitespace != true
                }
                && trimmed.allSatisfy { line in
                    guard let first = line.first else { return false }
                    if "#>-*+|".contains(first) { return false }
                    if let d = first.wholeNumberValue, d >= 0, line.count > 1,
                       line[line.index(after: line.startIndex)] == "." || line[line.index(after: line.startIndex)] == ")" {
                        return false
                    }
                    return true
                }
                && trimmed.dropLast().allSatisfy { $0.count >= 45 }
                && trimmed.dropLast().allSatisfy { line in
                    if let last1 = line.last {
                        if "{};:=([\\|".contains(last1) { return false }
                        if line.hasSuffix("->") || line.hasSuffix("=>") { return false }
                    }
                    return true
                }
                && trimmed.allSatisfy { !$0.contains("  ") && !$0.contains("\t") }
                && trimmed.joined(separator: " ").range(of: #"[.!?] "#, options: .regularExpression) != nil
            if canReflow {
                output.append(trimmed.joined(separator: " "))
            } else {
                output.append(contentsOf: paragraph)
            }
            paragraph = []
        }

        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("```") {
                flushParagraph()
                output.append(line)
                if fenceOpen {
                    fenceOpen = false
                    fenceLanguage = ""
                } else {
                    fenceOpen = true
                    fenceLanguage = String(trimmedLine.dropFirst(3)).lowercased()
                }
            } else if trimmedLine.isEmpty {
                flushParagraph()
                output.append(line)
            } else if fenceOpen {
                flushParagraph()
                output.append(line)
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()
        return output.joined(separator: "\n")
    }
}

struct CopyButton: View {
    let text: String
    var label = "Copy"

    @State private var didCopy = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ProseReflow.reflowed(text), forType: .string)
            didCopy = true
            // The binding alone: the delayed reset must not keep this button (and its
            // whole text) alive.
            Task { [copied = $didCopy] in
                try? await Task.sleep(for: .seconds(1.4))
                copied.wrappedValue = false
            }
        } label: {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Chrome.secondaryText)
        .help(Text(verbatim: Chrome.localized(label)))
        .pointerStyle(.default)
    }
}
