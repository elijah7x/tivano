import AppKit
import SwiftUI

struct ProseRunView: View, Equatable {
    let blocks: [MarkdownBlock]
    var contextDirectories: [String] = []
    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownDimmed) private var dimmed
    @Environment(\.hydraMentionPersonas) private var hydraMentionPersonas
    @Environment(\.hydraMentionTargets) private var hydraMentionTargets
    @Environment(\.markdownLinkBase) private var markdownLinkBase
    @Environment(\.openURL) private var openURL
    @State private var linkView = WeakView()
    @State private var showsHand = false
    @State private var hoveredHeadID: UUID?
    @State private var faviconRevision = 0
    @State private var layoutRevision = 0

    nonisolated static func == (lhs: ProseRunView, rhs: ProseRunView) -> Bool {
        lhs.blocks == rhs.blocks && lhs.contextDirectories == rhs.contextDirectories
    }

    var body: some View {
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        let scaled = (resolvedSize * 2).rounded() / 2
        let prepared = ProseRunRepresentable.prepare(
            blocks: blocks,
            pointSize: scaled,
            dimmed: dimmed,
            mentions: hydraMentionPersonas,
            targets: hydraMentionTargets,
            linkBase: markdownLinkBase,
            initialContextDirectories: contextDirectories
        )
        let linkBox = linkView
        let targets = hydraMentionTargets
        let layoutRev = $layoutRevision
        ProseTextLayout(
            attributed: prepared.attributed,
            fallbackWidth: 680,
            linkView: linkBox,
            layoutRevision: layoutRevision
        ) {
            ProseRunRepresentable(
                blocks: blocks,
                pointSize: scaled,
                dimmed: dimmed,
                revision: faviconRevision,
                layoutRevision: layoutRevision,
                mentions: hydraMentionPersonas,
                targets: hydraMentionTargets,
                linkBase: markdownLinkBase,
                contextDirectories: contextDirectories,
                preparedAttributed: prepared.attributed,
                onOpenHead: { url in openURL(url) },
                onInvalidateLayout: { layoutRev.wrappedValue &+= 1 },
                onHost: { [weak linkBox] view in linkBox?.value = view }
            )
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(LinkHoverModifier(linkView: linkBox, showsHand: $showsHand, hoveredHeadID: $hoveredHeadID, personas: hydraMentionPersonas, targets: targets))
            .task(id: prepared.needsAssetFetch ? prepared.linkKey : "") { [blocks, markdownLinkBase, contextDirectories, needsFetch = prepared.needsAssetFetch, revision = $faviconRevision] in
                guard needsFetch else { return }
                let sources = ProseRunRepresentable.inlineSources(blocks)
                await InlineText.fetchLinkAssets(sources: sources, streamingLast: false, linkBase: markdownLinkBase, contextDirectories: contextDirectories, revision: revision)
            }
    }
}

struct ProseTextLayout: Layout, @unchecked Sendable {
    let attributed: NSAttributedString
    let fallbackWidth: CGFloat
    let linkView: WeakView
    let layoutRevision: Int

    final class Cache: @unchecked Sendable {
        var attributedID: ObjectIdentifier?
        var attributedLength: Int = -1
        var storage: NSTextStorage?
        var measurer: TextHeightMeasurer?
        var heights: [CGFloat: CGFloat] = [:]
        var order: [CGFloat] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        let box = cache
        MainActor.assumeIsolated {
            let id = ObjectIdentifier(attributed)
            if box.attributedID != id || box.attributedLength != attributed.length {
                box.measurer?.clear()
                box.measurer = nil
                box.storage = nil
                box.heights.removeAll(keepingCapacity: true)
                box.order.removeAll(keepingCapacity: true)
                box.attributedID = nil
                box.attributedLength = -1
            }
        }
    }

    #if DEBUG
    @MainActor
    private var isDebugZeroHeightInjected: Bool {
        guard let marker = ProseRunRepresentable.debugZeroHeightMarker,
              Date.now < ProseRunRepresentable.debugZeroHeightUntil else {
            return false
        }
        return attributed.string.contains(marker)
    }
    #endif

    @MainActor
    private func resolvedFallbackWidth() -> CGFloat {
        let safeFallback = max(120, min(820, fallbackWidth.isFinite && fallbackWidth > 0 ? fallbackWidth : 680))
        if let view = linkView.value as? NSTextView {
            let r = TextDisplayAudit.resolveAuditWidth(for: view)
            if r.isFinite, r > 0 {
                return max(120, min(820, r))
            }
        }
        return safeFallback
    }

    @MainActor
    private func measureHeight(_ width: CGFloat, cache: Cache) -> CGFloat {
        guard width.isFinite, width > 0, attributed.length > 0 else { return 0 }
        let w = width
        if let view = linkView.value as? LinkTextView,
           view.matchesRendered(attributed) {
            if cache.measurer != nil || cache.storage != nil {
                cache.measurer?.clear()
                cache.measurer = nil
                cache.storage = nil
            }
            return view.height(forWidth: w)
        }
        let id = ObjectIdentifier(attributed)
        if cache.attributedID != id || cache.attributedLength != attributed.length {
            cache.measurer?.clear()
            cache.measurer = nil
            cache.storage = nil
            cache.heights.removeAll(keepingCapacity: true)
            cache.order.removeAll(keepingCapacity: true)
            cache.attributedID = id
            cache.attributedLength = attributed.length
        }
        if let cached = cache.heights[w] {
            if let index = cache.order.firstIndex(of: w), index != cache.order.count - 1 {
                cache.order.remove(at: index)
                cache.order.append(w)
            }
            return cached
        }
        let measurer: TextHeightMeasurer
        if let existing = cache.measurer {
            measurer = existing
        } else {
            let storage = NSTextStorage(attributedString: attributed)
            let created = TextHeightMeasurer(storage: storage)
            cache.storage = storage
            cache.measurer = created
            measurer = created
        }
        let height = measurer.measure(width: w)
        if cache.order.count == 4 {
            let evicted = cache.order.removeFirst()
            cache.heights.removeValue(forKey: evicted)
        }
        cache.order.append(w)
        cache.heights[w] = height
        return height
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let box = cache
        return MainActor.assumeIsolated {
            _ = layoutRevision
            guard attributed.length > 0 else { return .zero }
            #if DEBUG
            if isDebugZeroHeightInjected {
                return .zero
            }
            #endif
            if let pw = proposal.width {
                if pw <= 0 {
                    let fallback = resolvedFallbackWidth()
                    return CGSize(width: 0, height: max(1, measureHeight(fallback, cache: box)))
                }
                if !pw.isFinite {
                    let fallback = resolvedFallbackWidth()
                    return CGSize(width: fallback, height: max(1, measureHeight(fallback, cache: box)))
                }
                return CGSize(width: pw, height: max(1, measureHeight(pw, cache: box)))
            }
            let fallback = resolvedFallbackWidth()
            return CGSize(width: fallback, height: max(1, measureHeight(fallback, cache: box)))
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let box = cache
        MainActor.assumeIsolated {
            guard let child = subviews.first else { return }
            guard attributed.length > 0 else {
                child.place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
                return
            }
            #if DEBUG
            if isDebugZeroHeightInjected {
                child.place(at: bounds.origin, anchor: .topLeading, proposal: .zero)
                return
            }
            #endif
            let w: CGFloat
            if bounds.width.isFinite, bounds.width > 0 {
                w = bounds.width
            } else if let pw = proposal.width, pw.isFinite, pw > 0 {
                w = pw
            } else {
                w = resolvedFallbackWidth()
            }
            let h: CGFloat
            if bounds.height.isFinite, bounds.height > 0 {
                h = bounds.height
            } else {
                h = max(1, measureHeight(w, cache: box))
            }
            child.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: w, height: h)
            )
        }
    }
}

struct ProseRunRepresentable: NSViewRepresentable {
    struct PreparedProseRun {
        let attributed: NSAttributedString
        let linkKey: String
        let hosts: [String]
        let videos: [String]
        let needsAssetFetch: Bool
        let codePathProbes: [MarkdownLinkTarget.CodePathProbe]
    }

    private struct CacheKey: Hashable {
        let blocks: [MarkdownBlock]
        let pointSize: CGFloat
        let dimmed: Bool
        let serif: Bool
        let uiScale: Int
        let contentScale: Int
        let codeScale: Int
        let mentions: [HydraPersona]
        let targetURLs: [String: URL]
        let assetGeneration: Int
        let linkBase: String?
        let initialContextDirectories: [String]
    }

    private static let preparedCacheLimit = 1024
    private static let preparedCacheCostLimit = 20 * 1024 * 1024
    private static let preparedCacheEntryCostLimit = 4 * 1024 * 1024

    private struct ParagraphStyleKey: Hashable {
        let firstLineHeadIndent: CGFloat
        let headIndent: CGFloat
        let paragraphSpacingBefore: CGFloat
        let paragraphSpacing: CGFloat
        let lineSpacing: CGFloat
        let tabStopLocation: CGFloat?
        let defaultTabInterval: CGFloat
    }

    @MainActor private static var preparedCache = RecentCache<CacheKey, PreparedProseRun>(
        limit: preparedCacheLimit,
        costLimit: preparedCacheCostLimit,
        entryCostLimit: preparedCacheEntryCostLimit
    )

    @MainActor private static var paragraphStyles = RecentCache<ParagraphStyleKey, NSParagraphStyle>(limit: 256)

    @MainActor
    static func clearCache() {
        preparedCache = RecentCache<CacheKey, PreparedProseRun>(
            limit: preparedCacheLimit,
            costLimit: preparedCacheCostLimit,
            entryCostLimit: preparedCacheEntryCostLimit
        )
        paragraphStyles = RecentCache<ParagraphStyleKey, NSParagraphStyle>(limit: 256)
    }

    @MainActor
    static func trimOlderGeneration() {
        preparedCache.dropOlderGeneration()
        paragraphStyles.dropOlderGeneration()
    }

    @MainActor
    private static func internedParagraphStyle(
        firstLineHeadIndent: CGFloat,
        headIndent: CGFloat,
        paragraphSpacingBefore: CGFloat = 0,
        paragraphSpacing: CGFloat,
        lineSpacing: CGFloat,
        tabStopLocation: CGFloat? = nil,
        defaultTabInterval: CGFloat = 0
    ) -> NSParagraphStyle {
        func normalize(_ value: CGFloat) -> CGFloat { value == 0 ? 0 : value }
        let nFirst = normalize(firstLineHeadIndent)
        let nHead = normalize(headIndent)
        let nBefore = normalize(paragraphSpacingBefore)
        let nAfter = normalize(paragraphSpacing)
        let nLine = normalize(lineSpacing)
        let nTab = tabStopLocation.map(normalize)
        let nTabInterval = nTab != nil ? normalize(defaultTabInterval) : 0
        let key = ParagraphStyleKey(
            firstLineHeadIndent: nFirst,
            headIndent: nHead,
            paragraphSpacingBefore: nBefore,
            paragraphSpacing: nAfter,
            lineSpacing: nLine,
            tabStopLocation: nTab,
            defaultTabInterval: nTabInterval
        )
        if let cached = paragraphStyles.value(for: key) { return cached }
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = nFirst
        style.headIndent = nHead
        style.paragraphSpacingBefore = nBefore
        style.paragraphSpacing = nAfter
        style.lineSpacing = nLine
        if let nTab {
            style.tabStops = [NSTextTab(textAlignment: .left, location: nTab)]
            style.defaultTabInterval = nTabInterval
        }
        let frozen = style.copy() as! NSParagraphStyle
        paragraphStyles.insert(frozen, for: key)
        return frozen
    }

    #if DEBUG
    @MainActor static var debugZeroHeightMarker: String?
    @MainActor static var debugZeroHeightUntil = Date.distantPast
    #endif

    let blocks: [MarkdownBlock]
    var pointSize: CGFloat = TypeScale.shared.content(13)
    var codePointSize: CGFloat = TypeScale.shared.code(12)
    var serif: Bool = TypeScale.shared.serif
    var dimmed: Bool = false
    var revision: Int = 0
    var layoutRevision: Int = 0
    var mentions: [HydraPersona] = []
    var targets: [String: HydraMentionTarget] = [:]
    var linkBase: String? = nil
    var contextDirectories: [String] = []
    var preparedAttributed: NSAttributedString? = nil
    var onOpenHead: ((URL) -> Void)?
    var onInvalidateLayout: (() -> Void)? = nil
    var onHost: ((LinkTextView) -> Void)?

    func makeCoordinator() -> LinkParagraphView.Coordinator {
        LinkParagraphView.Coordinator()
    }

    private func syncContent(_ view: LinkTextView, context: Context) {
        let coordinator = context.coordinator
        let base = linkBase ?? context.environment.markdownLinkBase
        let mentionNames = mentions.map(\.name)
        let headLinks = targets.mapValues(\.url)
        let preparedChanged = preparedAttributed != nil && coordinator.lastPreparedAttributed !== preparedAttributed
        if preparedChanged
            || coordinator.lastBlocks != blocks || coordinator.lastPointSize != pointSize
            || coordinator.lastCodePointSize != codePointSize || coordinator.lastSerif != serif
            || coordinator.lastDimmed != dimmed || coordinator.lastRevision != revision
            || coordinator.lastLinkBase != base
            || coordinator.lastContextDirectories != contextDirectories
            || coordinator.lastMentions != mentionNames || coordinator.lastHeads != headLinks {
            coordinator.lastBlocks = blocks
            coordinator.lastPointSize = pointSize
            coordinator.lastCodePointSize = codePointSize
            coordinator.lastSerif = serif
            coordinator.lastDimmed = dimmed
            coordinator.lastRevision = revision
            coordinator.lastLinkBase = base
            coordinator.lastContextDirectories = contextDirectories
            coordinator.lastMentions = mentionNames
            coordinator.lastHeads = headLinks
            let rendered = preparedAttributed ?? Self.attributed(blocks: blocks, pointSize: pointSize, dimmed: dimmed, mentions: mentions, targets: targets, linkBase: base, initialContextDirectories: contextDirectories)
            coordinator.lastPreparedAttributed = preparedAttributed
            view.render(rendered)
        }
    }

    func makeNSView(context: Context) -> LinkTextView {
        let view = LinkTextView()
        let base = linkBase ?? context.environment.markdownLinkBase
        context.coordinator.linkBase = base
        view.delegate = context.coordinator
        view.passesProseThrough = false
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        onHost?(view)
        view.linkBase = base
        view.selectionOwner = context.environment.markdownSelectionOwner
        syncContent(view, context: context)
        return view
    }

    func updateNSView(_ view: LinkTextView, context: Context) {
        _ = revision
        _ = layoutRevision
        syncContent(view, context: context)
        // Outside the render check: handlers and selection ownership must land even
        // on an update that drew nothing.
        let base = linkBase ?? context.environment.markdownLinkBase
        context.coordinator.linkBase = base
        view.linkBase = base
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        view.selectionOwner = context.environment.markdownSelectionOwner
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LinkTextView, context: Context) -> CGSize? {
        _ = layoutRevision
        syncContent(nsView, context: context)
        #if DEBUG
        // Models SwiftUI receiving a zero height during the fold and not being asked again.
        if let marker = Self.debugZeroHeightMarker,
           Date.now < Self.debugZeroHeightUntil,
           nsView.textStorage?.string.contains(marker) == true {
            return .zero
        }
        #endif
        if let width = proposal.width {
            guard width > 0 else { return .zero }
            guard width.isFinite else {
                let resolved = TextDisplayAudit.resolveAuditWidth(for: nsView)
                let w: CGFloat = resolved > 0 ? resolved : 680
                return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
            }
            return CGSize(width: width, height: nsView.height(forWidth: width))
        }
        guard (nsView.textStorage?.length ?? 0) > 0 else { return nil }
        let resolved = TextDisplayAudit.resolveAuditWidth(for: nsView)
        let w: CGFloat = resolved > 0 ? resolved : 680
        return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
    }

    static func dismantleNSView(_ view: LinkTextView, coordinator: LinkParagraphView.Coordinator) {
        view.delegate = nil
        view.onOpenHead = nil
        view.onInvalidateLayout = nil
        view.linkBase = nil
        view.selectionOwner = nil
    }

    static func inlineSources(_ blocks: [MarkdownBlock]) -> [String] {
        var parts: [String] = []
        collect(blocks, into: &parts)
        return parts
    }

    private static func collect(_ blocks: [MarkdownBlock], into parts: inout [String]) {
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(_, let text):
                parts.append(text)
            case .list(_, _, let items):
                for item in items {
                    if !item.text.isEmpty { parts.append(item.text) }
                    collect(item.children, into: &parts)
                }
            case .quote(let inner):
                collect(inner, into: &parts)
            case .code, .table, .image, .rule:
                break
            }
        }
    }

    @MainActor
    static func prepare(blocks: [MarkdownBlock], pointSize: CGFloat, dimmed: Bool, mentions: [HydraPersona], targets: [String: HydraMentionTarget] = [:], linkBase: String? = nil, initialContextDirectories: [String] = []) -> PreparedProseRun {
        RichLink.armMemoryPressure()
        let key = CacheKey(
            blocks: blocks,
            pointSize: pointSize,
            dimmed: dimmed,
            serif: TypeScale.shared.serif,
            uiScale: TypeScale.shared.ui,
            contentScale: TypeScale.shared.content,
            codeScale: TypeScale.shared.code,
            mentions: mentions,
            targetURLs: targets.mapValues(\.url),
            assetGeneration: RichLink.assetGeneration,
            linkBase: linkBase,
            initialContextDirectories: initialContextDirectories
        )
        if let hit = preparedCache.value(for: key), MarkdownLinkTarget.areProbesValid(hit.codePathProbes) {
            if !hit.needsAssetFetch { return hit }
            let stillNeedsFetch = hit.hosts.contains(where: { FaviconCache.needsFetch(host: $0) })
                || hit.videos.contains(where: { LinkTitles.needsFetch(videoID: $0) })
            if stillNeedsFetch { return hit }
            let updated = PreparedProseRun(
                attributed: hit.attributed,
                linkKey: hit.linkKey,
                hosts: hit.hosts,
                videos: hit.videos,
                needsAssetFetch: false,
                codePathProbes: hit.codePathProbes
            )
            preparedCache.insert(updated, for: key, cost: max(64, updated.attributed.length * 16))
            return updated
        }
        let sources = inlineSources(blocks)
        let plan = RichLink.linkAssetDetails(forEach: sources, linkBase: linkBase, contextDirectories: initialContextDirectories)
        let (built, probes) = LinkParagraphView.collectingCodePathProbes {
            let out = NSMutableAttributedString()
            var contextDirectories = initialContextDirectories
            for block in blocks {
                Self.append(block, depth: 0, indent: 0, dimmed: dimmed, afterSpacing: TypeScale.proseParagraphSpacing(pointSize), pointSize: pointSize, mentions: mentions, targets: targets, linkBase: linkBase, contextDirectories: &contextDirectories, to: out)
            }
            if out.length > 0 {
                out.fixAttributes(in: NSRange(location: 0, length: out.length))
            }
            return out
        }
        let frozen = NSAttributedString(attributedString: built)
        let prepared = PreparedProseRun(
            attributed: frozen,
            linkKey: plan.key,
            hosts: plan.hosts,
            videos: plan.videos,
            needsAssetFetch: plan.needsFetch,
            codePathProbes: probes
        )
        preparedCache.insert(prepared, for: key, cost: max(64, frozen.length * 16))
        return prepared
    }

    @MainActor
    static func attributed(blocks: [MarkdownBlock], pointSize: CGFloat, dimmed: Bool, mentions: [HydraPersona], targets: [String: HydraMentionTarget] = [:], linkBase: String? = nil, initialContextDirectories: [String] = []) -> NSAttributedString {
        prepare(blocks: blocks, pointSize: pointSize, dimmed: dimmed, mentions: mentions, targets: targets, linkBase: linkBase, initialContextDirectories: initialContextDirectories).attributed
    }

    @MainActor
    static func append(_ block: MarkdownBlock, depth: Int, indent: CGFloat, dimmed: Bool, afterSpacing: CGFloat, pointSize: CGFloat, mentions: [HydraPersona], targets: [String: HydraMentionTarget], linkBase: String? = nil, contextDirectories: inout [String], to out: NSMutableAttributedString) {
        let base = ThemeTypeface.nsFont(size: pointSize)
        let color = dimmed ? LinkParagraphView.dimmedLabel : NSColor.labelColor
        // One text view holds the whole run, so the line spacing also falls between its
        // paragraphs; each gap gives it back to stay the SwiftUI blocks' own spacing.
        let lineSpacing = TypeScale.proseLineSpacing(pointSize)
        let codePointSize = TypeScale.shared.code(max(9, pointSize - CGFloat(TypeScale.shared.content - TypeScale.stockContent) - 1))
        switch block {
        case .paragraph(let text):
            separate(to: out, font: base, color: color)
            let style = internedParagraphStyle(
                firstLineHeadIndent: indent,
                headIndent: indent,
                paragraphSpacing: max(0, afterSpacing - lineSpacing),
                lineSpacing: lineSpacing
            )
            let line = LinkParagraphView.mutableAttributed(source: text, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, mentions: mentions, targets: targets, paragraphStyle: style, linkBase: linkBase, contextDirectories: &contextDirectories)
            out.append(line)
        case .heading(let level, let text):
            let hasPrior = out.length > 0
            separate(to: out, font: base, color: color)
            let size = TypeScale.proseHeadingPointSize(pointSize, level: level)
            let headingLeading = TypeScale.proseHeadingLineSpacing(size)
            let contentDelta = CGFloat(TypeScale.shared.content - TypeScale.stockContent)
            let headingStockSize = size - contentDelta
            let style = internedParagraphStyle(
                firstLineHeadIndent: indent,
                headIndent: indent,
                paragraphSpacingBefore: hasPrior ? TypeScale.proseHeadingTopExtra(pointSize, level: level) : 0,
                paragraphSpacing: max(0, TypeScale.proseHeadingBottomSpacing(pointSize, level: level) - headingLeading),
                lineSpacing: headingLeading
            )
            let line = LinkParagraphView.mutableAttributed(source: text, pointSize: size, codePointSize: TypeScale.shared.code(max(9, headingStockSize - 1)), dimmed: dimmed, mentions: mentions, targets: targets, paragraphStyle: style, linkBase: linkBase, contextDirectories: &contextDirectories)
            let semibold = ThemeTypeface.nsFont(size: size, weight: .semibold)
            line.enumerateAttribute(.font, in: NSRange(location: 0, length: line.length), options: []) { value, range, _ in
                guard let font = value as? NSFont else { return }
                let traits = font.fontDescriptor.symbolicTraits
                if !traits.contains(.bold) && !traits.contains(.monoSpace) {
                    line.addAttribute(.font, value: semibold, range: range)
                }
            }
            out.append(line)
        case .list(let ordered, let start, let items):
            let metrics = TypeScale.proseListMetrics(pointSize: pointSize, ordered: ordered, start: start, count: items.count)
            let markerColor = dimmed ? LinkParagraphView.dimmedLabel : NSColor.secondaryLabelColor
            for (index, item) in items.enumerated() {
                separate(to: out, font: base, color: color)
                let isLastItem = (index == items.count - 1)
                let itemAfterSpacing = isLastItem ? afterSpacing : (!item.children.isEmpty && depth == 0 ? TypeScale.proseListGroupSpacing(pointSize) : TypeScale.proseListItemSpacing(pointSize, depth: depth))
                let marker: String
                let markerFont: NSFont
                if let checked = item.checked {
                    marker = checked ? "☑" : "☐"
                    markerFont = base
                } else if ordered {
                    marker = "\(start + index)."
                    markerFont = ThemeTypeface.monospacedDigitNSFont(size: pointSize, weight: .medium)
                } else {
                    marker = depth == 0 ? "•" : "◦"
                    markerFont = base
                }
                let markerWidth = ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width)
                let slot = max(metrics.slotWidth, markerWidth)
                let step = slot + metrics.gap
                let firstIndent = (ordered && item.checked == nil)
                    ? (indent + max(0, slot - markerWidth))
                    : (indent + max(0, ((slot - markerWidth) * 0.5).rounded()))
                let bodyIndent = indent + step
                let line = NSMutableAttributedString(string: marker + "\t", attributes: [
                    .font: markerFont,
                    .foregroundColor: markerColor,
                ])
                if !item.text.isEmpty {
                    let body = LinkParagraphView.mutableAttributed(source: item.text, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, mentions: mentions, targets: targets, paragraphStyle: nil, linkBase: linkBase, contextDirectories: &contextDirectories)
                    // Continuation lines must stay in the item's paragraph: a "\n" would start a
                    // new one whose first line falls back to the marker's hanging indent.
                    body.mutableString.replaceOccurrences(of: "\n", with: "\u{2028}", options: [], range: NSRange(location: 0, length: body.length))
                    line.append(body)
                }
                if item.children.isEmpty {
                    let style = internedParagraphStyle(
                        firstLineHeadIndent: firstIndent,
                        headIndent: bodyIndent,
                        paragraphSpacing: max(0, itemAfterSpacing - lineSpacing),
                        lineSpacing: lineSpacing,
                        tabStopLocation: bodyIndent,
                        defaultTabInterval: max(28, step)
                    )
                    line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
                    out.append(line)
                } else {
                    let childGap = TypeScale.proseListChildSpacing(pointSize)
                    let style = internedParagraphStyle(
                        firstLineHeadIndent: firstIndent,
                        headIndent: bodyIndent,
                        paragraphSpacing: max(0, childGap - lineSpacing),
                        lineSpacing: lineSpacing,
                        tabStopLocation: bodyIndent,
                        defaultTabInterval: max(28, step)
                    )
                    line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
                    out.append(line)
                    for (childIndex, child) in item.children.enumerated() {
                        let childAfter = (childIndex == item.children.count - 1) ? itemAfterSpacing : childGap
                        append(child, depth: depth + 1, indent: bodyIndent, dimmed: dimmed, afterSpacing: childAfter, pointSize: pointSize, mentions: mentions, targets: targets, linkBase: linkBase, contextDirectories: &contextDirectories, to: out)
                    }
                }
            }
        case .quote(let inner):
            for (childIndex, child) in inner.enumerated() {
                let childAfter = (childIndex == inner.count - 1) ? afterSpacing : TypeScale.proseQuoteSpacing(pointSize)
                append(child, depth: depth, indent: indent + TypeScale.proseQuoteSpacing(pointSize), dimmed: true, afterSpacing: childAfter, pointSize: pointSize, mentions: mentions, targets: targets, linkBase: linkBase, contextDirectories: &contextDirectories, to: out)
            }
        case .code, .table, .image, .rule:
            break
        }
    }

    @MainActor
    private static func separate(to out: NSMutableAttributedString, font: NSFont, color: NSColor) {
        guard out.length > 0 else { return }
        out.append(NSAttributedString(string: "\n", attributes: [
            .font: font,
            .foregroundColor: color,
        ]))
    }
}

/// AppKit prose run used on the streaming path for plain paragraphs (and merged adjacent
/// plain paragraphs). Completed paragraphs and stabilized inline prefixes are formatted once;
/// each flush only parses the active tail and updates that range in `NSTextStorage`, while
/// `LinkTextVeil` drives the dissolve with layout-manager temporary attributes.
struct StreamingProseRunView: View, Equatable {
    let paragraphs: [String]
    let isStreamingTail: Bool
    var settled = false
    var generation = 0
    var contextDirectories: [String] = []
    @Environment(\.markdownPointSize) private var pointSize
    @Environment(\.markdownDimmed) private var dimmed
    @Environment(\.hydraMentionPersonas) private var hydraMentionPersonas
    @Environment(\.hydraMentionTargets) private var hydraMentionTargets
    @Environment(\.markdownLinkBase) private var markdownLinkBase
    @Environment(\.openURL) private var openURL
    @State private var linkView = WeakView()
    @State private var linkAssetCache = CompletedLinkAssetCache()
    @State private var showsHand = false
    @State private var hoveredHeadID: UUID?
    @State private var faviconRevision = 0
    @State private var layoutRevision = 0

    /// Caches hosts and video IDs for completed prefix paragraphs so streaming flushes
    /// only scan the actively growing tail paragraph.
    @MainActor
    private final class CompletedLinkAssetCache {
        private var assetGeneration = -1
        private var linkBase: String?
        private var completedSources: [String] = []
        private var hosts: [String] = []
        private var seenHosts: Set<String> = []
        private var videos: [String] = []
        private var seenVideos: Set<String> = []
        private var completedKey = ""

        func plan(for paragraphs: [String], streamingLast: Bool, linkBase: String? = nil) -> (key: String, needsFetch: Bool) {
            guard let last = paragraphs.last else { return ("", false) }
            if paragraphs.count == 1 {
                return RichLink.linkAssetPlan(for: last, streaming: streamingLast, linkBase: linkBase)
            }
            let completed = paragraphs.dropLast()
            let generation = RichLink.assetGeneration
            if assetGeneration != generation || self.linkBase != linkBase || !completed.starts(with: completedSources) {
                assetGeneration = generation
                self.linkBase = linkBase
                completedSources.removeAll(keepingCapacity: true)
                hosts.removeAll(keepingCapacity: true)
                seenHosts.removeAll(keepingCapacity: true)
                videos.removeAll(keepingCapacity: true)
                seenVideos.removeAll(keepingCapacity: true)
                completedKey = ""
            }
            if completedSources.count < completed.count {
                for index in completedSources.count..<completed.count {
                    let (pHosts, pVideos) = RichLink.linkAssets(for: completed[index], streaming: false, linkBase: linkBase)
                    for host in pHosts where seenHosts.insert(host).inserted {
                        hosts.append(host)
                    }
                    for video in pVideos where seenVideos.insert(video).inserted {
                        videos.append(video)
                    }
                }
                completedSources = Array(completed)
                completedKey = (hosts.isEmpty && videos.isEmpty)
                    ? ""
                    : hosts.joined(separator: ",") + "|" + videos.joined(separator: ",")
            }
            let (tailHosts, tailVideos) = RichLink.linkAssets(for: last, streaming: streamingLast, linkBase: linkBase)
            let hasNewTailHost = tailHosts.contains { !seenHosts.contains($0) }
            let hasNewTailVideo = tailVideos.contains { !seenVideos.contains($0) }
            if !hasNewTailHost && !hasNewTailVideo {
                guard !(hosts.isEmpty && videos.isEmpty) else { return ("", false) }
                let needsFetch = hosts.contains(where: { FaviconCache.needsFetch(host: $0) })
                    || videos.contains(where: { LinkTitles.needsFetch(videoID: $0) })
                return (completedKey, needsFetch)
            }
            var allHosts = hosts
            if hasNewTailHost {
                for host in tailHosts where !seenHosts.contains(host) {
                    allHosts.append(host)
                }
            }
            var allVideos = videos
            if hasNewTailVideo {
                for video in tailVideos where !seenVideos.contains(video) {
                    allVideos.append(video)
                }
            }
            let needsFetch = allHosts.contains(where: { FaviconCache.needsFetch(host: $0) })
                || allVideos.contains(where: { LinkTitles.needsFetch(videoID: $0) })
            return (allHosts.joined(separator: ",") + "|" + allVideos.joined(separator: ","), needsFetch)
        }
    }

    nonisolated static func == (lhs: StreamingProseRunView, rhs: StreamingProseRunView) -> Bool {
        if lhs.settled, rhs.settled, !lhs.isStreamingTail, !rhs.isStreamingTail, lhs.generation == rhs.generation {
            return lhs.contextDirectories == rhs.contextDirectories
        }
        return lhs.isStreamingTail == rhs.isStreamingTail && lhs.paragraphs == rhs.paragraphs && lhs.contextDirectories == rhs.contextDirectories
    }

    var body: some View {
        let resolvedSize = pointSize == 0 ? TypeScale.shared.content(13) : pointSize
        let scaled = (resolvedSize * 2).rounded() / 2
        let codeSize = TypeScale.shared.code(max(9, scaled - CGFloat(TypeScale.shared.content - TypeScale.stockContent) - 1))
        let linkKey = linkAssetCache.plan(for: paragraphs, streamingLast: isStreamingTail, linkBase: markdownLinkBase)
        let linkBox = linkView
        let targets = hydraMentionTargets
        let layoutRev = $layoutRevision
        StreamingProseRunRepresentable(
            paragraphs: paragraphs,
            isStreamingTail: isStreamingTail,
            pointSize: scaled,
            codePointSize: codeSize,
            dimmed: dimmed,
            revision: faviconRevision,
            layoutRevision: layoutRevision,
            mentions: hydraMentionPersonas,
            targets: hydraMentionTargets,
            linkBase: markdownLinkBase,
            contextDirectories: contextDirectories,
            onOpenHead: { url in openURL(url) },
            onInvalidateLayout: { layoutRev.wrappedValue &+= 1 },
            onHost: { [weak linkBox] view in linkBox?.value = view }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(LinkHoverModifier(linkView: linkBox, showsHand: $showsHand, hoveredHeadID: $hoveredHeadID, personas: hydraMentionPersonas, targets: targets))
        .task(id: linkKey.needsFetch ? linkKey.key : "") { [paragraphs, isStreamingTail, markdownLinkBase, contextDirectories, needsFetch = linkKey.needsFetch, revision = $faviconRevision] in
            guard needsFetch else { return }
            await InlineText.fetchLinkAssets(sources: paragraphs, streamingLast: isStreamingTail, linkBase: markdownLinkBase, contextDirectories: contextDirectories, revision: revision)
        }
    }
}

struct StreamingProseRunRepresentable: NSViewRepresentable {
    let paragraphs: [String]
    let isStreamingTail: Bool
    var pointSize: CGFloat = TypeScale.shared.content(13)
    var codePointSize: CGFloat = TypeScale.shared.code(12)
    var serif: Bool = TypeScale.shared.serif
    var dimmed: Bool = false
    var revision: Int = 0
    var layoutRevision: Int = 0
    var mentions: [HydraPersona] = []
    var targets: [String: HydraMentionTarget] = [:]
    var linkBase: String? = nil
    var contextDirectories: [String] = []
    var onOpenHead: ((URL) -> Void)?
    var onInvalidateLayout: (() -> Void)? = nil
    var onHost: ((LinkTextView) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private static func sameParagraphsBuffer(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { a in
            guard let aBase = a.baseAddress else { return false }
            return rhs.withUnsafeBufferPointer { b in
                aBase == b.baseAddress
            }
        }
    }

    private func syncContent(_ view: LinkTextView, widthHint: CGFloat, context: Context) {
        let coordinator = context.coordinator
        let base = linkBase ?? context.environment.markdownLinkBase
        let mentionNames: [String]
        if mentions == coordinator.lastRawMentions {
            mentionNames = coordinator.lastMentions
        } else {
            mentionNames = mentions.map(\.name)
            coordinator.lastRawMentions = mentions
        }
        let headLinks: [String: URL]
        if targets == coordinator.lastRawTargets {
            headLinks = coordinator.lastHeads
        } else {
            headLinks = targets.mapValues(\.url)
            coordinator.lastRawTargets = targets
        }
        let paragraphsChanged: Bool
        if Self.sameParagraphsBuffer(coordinator.lastParagraphs, paragraphs) {
            paragraphsChanged = false
        } else {
            paragraphsChanged = coordinator.lastParagraphs.count != paragraphs.count
                || coordinator.lastParagraphs.last != paragraphs.last
                || coordinator.lastParagraphs != paragraphs
        }
        let probesValid = MarkdownLinkTarget.areProbesValid(coordinator.lastCodePathProbes)
        if paragraphsChanged
            || coordinator.lastStreamingTail != isStreamingTail
            || coordinator.lastPointSize != pointSize || coordinator.lastCodePointSize != codePointSize
            || coordinator.lastSerif != serif
            || coordinator.lastDimmed != dimmed || coordinator.lastRevision != revision
            || coordinator.lastLinkBase != base
            || coordinator.lastContextDirectories != contextDirectories
            || !probesValid
            || coordinator.lastMentions != mentionNames || coordinator.lastHeads != headLinks {
            coordinator.lastParagraphs = paragraphs
            coordinator.lastStreamingTail = isStreamingTail
            coordinator.lastPointSize = pointSize
            coordinator.lastCodePointSize = codePointSize
            coordinator.lastSerif = serif
            coordinator.lastDimmed = dimmed
            coordinator.lastRevision = revision
            coordinator.lastLinkBase = base
            coordinator.lastContextDirectories = contextDirectories
            coordinator.lastMentions = mentionNames
            coordinator.lastHeads = headLinks
            let width = (widthHint > 0 && widthHint.isFinite) ? widthHint : view.bounds.width
            var renderedTail = false
            if probesValid, let (offset, tail) = coordinator.buildStreamingTail(
                paragraphs: paragraphs,
                isStreamingTail: isStreamingTail,
                pointSize: pointSize,
                codePointSize: codePointSize,
                dimmed: dimmed,
                revision: revision,
                mentions: mentions,
                mentionNames: mentionNames,
                targets: targets,
                headLinks: headLinks,
                linkBase: base,
                initialContextDirectories: contextDirectories,
                width: width
            ) {
                Self.preserveExistingAttachments(in: tail, from: view.textStorage, at: offset)
                renderedTail = view.replaceStreamingTail(from: offset, with: tail)
            }
            if !renderedTail {
                let built = coordinator.buildAttributed(
                    paragraphs: paragraphs,
                    isStreamingTail: isStreamingTail,
                    pointSize: pointSize,
                    codePointSize: codePointSize,
                    dimmed: dimmed,
                    revision: revision,
                    mentions: mentions,
                    mentionNames: mentionNames,
                    targets: targets,
                    headLinks: headLinks,
                    linkBase: base,
                    initialContextDirectories: contextDirectories,
                    forceRebuild: !probesValid,
                    width: width
                )
                Self.preserveExistingAttachments(in: built, from: view.textStorage, after: coordinator.reusedPrefixLength)
                view.render(built)
            }
            coordinator.needsVeilSync = true
        }
    }

    func makeNSView(context: Context) -> LinkTextView {
        let view = LinkTextView()
        let base = linkBase ?? context.environment.markdownLinkBase
        let selectable = context.environment.markdownBlockSelection
        context.coordinator.linkBase = base
        view.delegate = context.coordinator
        view.isSelectable = selectable
        view.passesProseThrough = !selectable
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        onHost?(view)
        view.linkBase = base
        view.selectionOwner = context.environment.markdownSelectionOwner
        syncContent(view, widthHint: view.bounds.width, context: context)
        return view
    }

    func updateNSView(_ view: LinkTextView, context: Context) {
        _ = revision
        _ = layoutRevision
        let coordinator = context.coordinator
        let selectable = context.environment.markdownBlockSelection
        view.isSelectable = selectable
        view.passesProseThrough = !selectable
        let veiled = context.environment.markdownVeiled
        let scope = context.environment.veilRenderScope
        syncContent(view, widthHint: view.bounds.width, context: context)
        if coordinator.needsVeilSync || coordinator.lastVeiled != veiled || coordinator.lastRenderScope !== scope {
            coordinator.needsVeilSync = false
            coordinator.lastVeiled = veiled
            coordinator.lastRenderScope = scope
            view.streamVeil.update(view, active: veiled, scope: scope)
        }
        let base = linkBase ?? context.environment.markdownLinkBase
        coordinator.linkBase = base
        view.linkBase = base
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        view.selectionOwner = context.environment.markdownSelectionOwner
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LinkTextView, context: Context) -> CGSize? {
        _ = layoutRevision
        let resolved = TextDisplayAudit.resolveAuditWidth(for: nsView)
        let widthHint: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            widthHint = proposed
        } else {
            widthHint = resolved
        }
        syncContent(nsView, widthHint: widthHint, context: context)
        if let width = proposal.width {
            guard width > 0 else { return .zero }
            guard width.isFinite else {
                let w: CGFloat = resolved > 0 ? resolved : 680
                return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
            }
            return CGSize(width: width, height: nsView.height(forWidth: width))
        }
        guard (nsView.textStorage?.length ?? 0) > 0 else { return nil }
        let w: CGFloat = resolved > 0 ? resolved : 680
        return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
    }

    static func dismantleNSView(_ view: LinkTextView, coordinator: Coordinator) {
        view.delegate = nil
        view.onOpenHead = nil
        view.onInvalidateLayout = nil
        view.linkBase = nil
        view.selectionOwner = nil
        view.streamVeil.detach(view)
    }

    /// Reuses `NSTextAttachment` instances already sitting in `storage` across the newly
    /// rebuilt tail overlap so `NSAttributedString.isEqual(to:)` stays true and `render`
    /// hits `NSTextStorage.append` when a favicon or persona glyph sits in the active tail.
    @MainActor
    private static func preserveExistingAttachments(in built: NSMutableAttributedString, from storage: NSTextStorage?, after start: Int) {
        guard let storage else { return }
        let count = storage.length
        guard count > 0, built.length >= count, start < count,
              built.string.utf16.starts(with: storage.string.utf16) else { return }
        let overlap = NSRange(location: max(0, start), length: count - max(0, start))
        guard overlap.length > 0 else { return }
        storage.enumerateAttribute(.attachment, in: overlap, options: []) { value, range, _ in
            guard range.length == 1,
                  let existing = value as? NSTextAttachment,
                  let replacement = built.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment,
                  existing !== replacement,
                  existing.image === replacement.image,
                  existing.bounds == replacement.bounds else { return }
            built.addAttribute(.attachment, value: existing, range: range)
        }
    }

    @MainActor
    private static func preserveExistingAttachments(in tail: NSMutableAttributedString, from storage: NSTextStorage?, at start: Int) {
        guard let storage, start >= 0, start < storage.length else { return }
        let oldTailLength = storage.length - start
        guard tail.length >= oldTailLength,
              tail.string.utf16.starts(with: storage.string.utf16.dropFirst(start)) else { return }
        let overlap = NSRange(location: start, length: oldTailLength)
        storage.enumerateAttribute(.attachment, in: overlap, options: []) { value, range, _ in
            let relative = NSRange(location: range.location - start, length: range.length)
            guard range.length == 1,
                  let existing = value as? NSTextAttachment,
                  let replacement = tail.attribute(.attachment, at: relative.location, effectiveRange: nil) as? NSTextAttachment,
                  existing !== replacement,
                  existing.image === replacement.image,
                  existing.bounds == replacement.bounds else { return }
            tail.addAttribute(.attachment, value: existing, range: relative)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var lastRenderScope: VeilRenderScope?
        var lastParagraphs: [String] = []
        var lastStreamingTail = false
        var lastPointSize: CGFloat = 0
        var lastCodePointSize: CGFloat = 0
        var lastSerif = false
        var lastDimmed = false
        var lastRevision = 0
        var lastVeiled = false
        var needsVeilSync = false
        var lastMentions: [String] = []
        var lastHeads: [String: URL] = [:]
        var lastRawMentions: [HydraPersona] = []
        var lastRawTargets: [String: HydraMentionTarget] = [:]
        var lastLinkBase: String?
        var lastContextDirectories: [String] = []
        var lastCodePathProbes: [MarkdownLinkTarget.CodePathProbe] = []
        var linkBase: String?

        private var stylePointSize: CGFloat = 0
        private var styleCodePointSize: CGFloat = 0
        private var styleSerif = false
        private var styleDimmed = false
        private var styleRevision = 0
        private var styleMentions: [String] = []
        private var styleHeads: [String: URL] = [:]
        private var styleLinkBase: String?
        private var styleContextDirectories: [String] = []

        private var completedSources: [String] = []
        private var completedAttributed = NSMutableAttributedString()
        private var completedContextDirectories: [String] = []
        private var completedProbes: [MarkdownLinkTarget.CodePathProbe] = []
        private var activeSource = ""
        private var stableUTF8Count = 0
        private var stableAttributed = NSMutableAttributedString()
        private var activeUTF16Offset: Int?
        private var renderedWidth: CGFloat?
        private var hasRendered = false
        private(set) var reusedPrefixLength = 0

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let rect = (textView as? LinkTextView)?.linkRect(at: charIndex)
            if let url = link as? URL {
                MarkdownLinkOpener.open(url, base: linkBase, anchorView: textView, anchorRect: rect)
                return true
            }
            if let string = link as? String, let url = URL(string: string) {
                MarkdownLinkOpener.open(url, base: linkBase, anchorView: textView, anchorRect: rect)
                return true
            }
            return false
        }

        @MainActor
        func buildStreamingTail(
            paragraphs: [String],
            isStreamingTail: Bool,
            pointSize: CGFloat,
            codePointSize: CGFloat,
            dimmed: Bool,
            revision: Int,
            mentions: [HydraPersona],
            mentionNames: [String],
            targets: [String: HydraMentionTarget],
            headLinks: [String: URL],
            linkBase: String?,
            initialContextDirectories: [String],
            width: CGFloat
        ) -> (offset: Int, text: NSMutableAttributedString)? {
            guard hasRendered, renderedWidth == width,
                  stylePointSize == pointSize, styleCodePointSize == codePointSize,
                  styleSerif == TypeScale.shared.serif, styleDimmed == dimmed,
                  styleRevision == revision, styleMentions == mentionNames, styleHeads == headLinks,
                  styleLinkBase == linkBase, styleContextDirectories == initialContextDirectories,
                  paragraphs.count == completedSources.count + 1,
                  let last = paragraphs.last,
                  last.utf8.starts(with: activeSource.utf8),
                  completedSources.elementsEqual(paragraphs.prefix(completedSources.count)),
                  let offset = activeUTF16Offset else { return nil }
            let lineSpacing = TypeScale.proseLineSpacing(pointSize)
            let paragraphSpacing = max(0, TypeScale.proseParagraphSpacing(pointSize) - lineSpacing)
            let style = LinkParagraphView.sharedParagraphStyle(lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing)
            let out = NSMutableAttributedString(attributedString: stableAttributed)
            let tail = stableUTF8Count == 0 ? last : String(decoding: last.utf8.dropFirst(stableUTF8Count), as: UTF8.self)
            var tailProbes: [MarkdownLinkTarget.CodePathProbe] = []
            if !tail.isEmpty {
                var tailContext = completedContextDirectories
                let (tailPiece, collected) = LinkParagraphView.collectingCodePathProbes {
                    Self.formatFixed(tail, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: isStreamingTail, mentions: mentions, targets: targets, style: style, linkBase: linkBase, contextDirectories: &tailContext)
                }
                tailProbes = collected
                out.append(tailPiece)
            }
            lastCodePathProbes = completedProbes + tailProbes
            activeSource = last
            return (offset, out)
        }

        @MainActor
        func buildAttributed(
            paragraphs: [String],
            isStreamingTail: Bool,
            pointSize: CGFloat,
            codePointSize: CGFloat,
            dimmed: Bool,
            revision: Int,
            mentions: [HydraPersona],
            mentionNames: [String],
            targets: [String: HydraMentionTarget],
            headLinks: [String: URL],
            linkBase: String?,
            initialContextDirectories: [String],
            forceRebuild: Bool = false,
            width: CGFloat
        ) -> NSMutableAttributedString {
            if forceRebuild
                || stylePointSize != pointSize || styleCodePointSize != codePointSize
                || styleSerif != TypeScale.shared.serif
                || styleDimmed != dimmed || styleRevision != revision
                || styleMentions != mentionNames || styleHeads != headLinks
                || styleLinkBase != linkBase || styleContextDirectories != initialContextDirectories {
                stylePointSize = pointSize
                styleCodePointSize = codePointSize
                styleSerif = TypeScale.shared.serif
                styleDimmed = dimmed
                styleRevision = revision
                styleMentions = mentionNames
                styleHeads = headLinks
                styleLinkBase = linkBase
                styleContextDirectories = initialContextDirectories
                resetCaches(initialContextDirectories: initialContextDirectories)
            }
            guard let last = paragraphs.last else {
                resetCaches(initialContextDirectories: initialContextDirectories)
                reusedPrefixLength = 0
                lastCodePathProbes = []
                return NSMutableAttributedString()
            }
            let lineSpacing = TypeScale.proseLineSpacing(pointSize)
            let paragraphSpacing = max(0, TypeScale.proseParagraphSpacing(pointSize) - lineSpacing)
            let style = LinkParagraphView.sharedParagraphStyle(lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing)
            let baseFont = ThemeTypeface.nsFont(size: pointSize)
            let textColor = dimmed ? LinkParagraphView.dimmedLabel : NSColor.labelColor
            let separatorAttributes: [NSAttributedString.Key: Any] = [
                .font: baseFont,
                .foregroundColor: textColor,
                .paragraphStyle: style,
            ]

            let prior = paragraphs.dropLast()
            if !prior.starts(with: completedSources) {
                resetCaches(initialContextDirectories: initialContextDirectories)
            }
            if completedSources.count < prior.count {
                for index in completedSources.count..<prior.count {
                    let source = prior[index]
                    if completedAttributed.length > 0 {
                        let sepStart = max(0, completedAttributed.length - 1)
                        completedAttributed.append(NSAttributedString(string: "\n", attributes: separatorAttributes))
                        completedAttributed.fixAttributes(in: NSRange(location: sepStart, length: completedAttributed.length - sepStart))
                    }
                    if index == completedSources.count, !activeSource.isEmpty, stableUTF8Count > 0,
                       source.utf8.starts(with: activeSource.utf8.prefix(stableUTF8Count)) {
                        completedAttributed.append(stableAttributed)
                        let rest = String(decoding: source.utf8.dropFirst(stableUTF8Count), as: UTF8.self)
                        if !rest.isEmpty {
                            let (piece, probes) = LinkParagraphView.collectingCodePathProbes {
                                Self.formatFixed(rest, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: false, mentions: mentions, targets: targets, style: style, linkBase: linkBase, contextDirectories: &completedContextDirectories)
                            }
                            completedProbes.append(contentsOf: probes)
                            completedAttributed.append(piece)
                        }
                        activeSource = ""
                        stableUTF8Count = 0
                        stableAttributed = NSMutableAttributedString()
                    } else {
                        let (piece, probes) = LinkParagraphView.collectingCodePathProbes {
                            Self.formatFixed(source, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: false, mentions: mentions, targets: targets, style: style, linkBase: linkBase, contextDirectories: &completedContextDirectories)
                        }
                        completedProbes.append(contentsOf: probes)
                        completedAttributed.append(piece)
                        activeSource = ""
                        stableUTF8Count = 0
                        stableAttributed = NSMutableAttributedString()
                    }
                }
                completedSources = Array(prior)
            }

            if !last.utf8.starts(with: activeSource.utf8) {
                activeSource = ""
                stableUTF8Count = 0
                stableAttributed = NSMutableAttributedString()
            }
            activeSource = last
            // The growing paragraph is re-formatted whole on every flush: cutting it mid-way
            // splits inline syntax (CJK-adjacent emphasis, strikethrough, titled links) into halves
            // that never heal. Only completed paragraphs are frozen.

            let out = NSMutableAttributedString(attributedString: completedAttributed)
            if out.length > 0 {
                let sepStart = max(0, out.length - 1)
                out.append(NSAttributedString(string: "\n", attributes: separatorAttributes))
                out.fixAttributes(in: NSRange(location: sepStart, length: out.length - sepStart))
            }
            let activeOffset = out.length
            out.append(stableAttributed)
            reusedPrefixLength = out.length

            let tail = stableUTF8Count == 0 ? last : String(decoding: last.utf8.dropFirst(stableUTF8Count), as: UTF8.self)
            var tailProbes: [MarkdownLinkTarget.CodePathProbe] = []
            if !tail.isEmpty {
                var tailContext = completedContextDirectories
                let (tailPiece, probes) = LinkParagraphView.collectingCodePathProbes {
                    Self.formatFixed(tail, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: isStreamingTail, mentions: mentions, targets: targets, style: style, linkBase: linkBase, contextDirectories: &tailContext)
                }
                tailProbes = probes
                out.append(tailPiece)
            }
            lastCodePathProbes = completedProbes + tailProbes
            activeUTF16Offset = activeOffset
            renderedWidth = width
            hasRendered = true
            return out
        }

        private func resetCaches(initialContextDirectories: [String] = []) {
            completedSources = []
            completedAttributed = NSMutableAttributedString()
            completedContextDirectories = initialContextDirectories
            completedProbes = []
            activeSource = ""
            stableUTF8Count = 0
            stableAttributed = NSMutableAttributedString()
            activeUTF16Offset = nil
            renderedWidth = nil
            hasRendered = false
        }

        @MainActor
        private static func formatFixed(
            _ source: String,
            pointSize: CGFloat,
            codePointSize: CGFloat,
            dimmed: Bool,
            streaming: Bool,
            mentions: [HydraPersona],
            targets: [String: HydraMentionTarget],
            style: NSParagraphStyle,
            linkBase: String?,
            contextDirectories: inout [String]
        ) -> NSMutableAttributedString {
            let piece = LinkParagraphView.mutableAttributed(
                source: source,
                pointSize: pointSize,
                codePointSize: codePointSize,
                dimmed: dimmed,
                streaming: streaming,
                mentions: mentions,
                targets: targets,
                paragraphStyle: style,
                linkBase: linkBase,
                contextDirectories: &contextDirectories
            )
            if piece.length > 0 {
                piece.fixAttributes(in: NSRange(location: 0, length: piece.length))
            }
            return piece
        }
    }
}
