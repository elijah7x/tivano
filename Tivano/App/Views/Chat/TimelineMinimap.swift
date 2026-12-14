import AppKit
import SwiftUI

/// One tick in the conversation outline. Titles come from the block's own
/// content (user prompt, reply preview, tool verb, "Worked for …"), so the
/// rail reads as a miniature table of contents for the thread.
struct TimelineMinimapEntry: Identifiable, Hashable {
    let id: String
    let title: String
    let snippet: String
    /// 0…1, drives the tick width. Long replies read wide, short notices narrow.
    let weight: Double
}

enum TimelineMinimap {
    /// Cheap fingerprint of everything a minimap tick reads from a `UserMessage`
    /// (leading words/snippet, capped character weight, and fallback attachment label).
    /// Large messages (such as multi-head Hydra reports) hash a bounded head/tail window
    /// plus UTF-8 length so cache checks stay O(1).
    struct UserMessageFingerprint: Hashable {
        let textUTF8Count: Int
        let textHash: UInt64
        let attachmentCount: Int
        let imageAttachmentCount: Int
        let firstAttachmentName: String?

        init(_ message: UserMessage) {
            let utf8 = message.text.utf8
            textUTF8Count = utf8.count
            textHash = Self.hashText(utf8)
            let attachments = message.attachments
            attachmentCount = attachments.count
            if attachments.isEmpty {
                imageAttachmentCount = 0
                firstAttachmentName = nil
            } else {
                imageAttachmentCount = attachments.reduce(0) { $0 + ($1.isImage ? 1 : 0) }
                firstAttachmentName = attachments.first?.name
            }
        }

        private static func hashText(_ utf8: String.UTF8View) -> UInt64 {
            var hash: UInt64 = 14_695_981_039_346_656_037
            let prime: UInt64 = 1_099_511_628_211
            let count = utf8.count
            if count <= 2048 {
                for byte in utf8 {
                    hash ^= UInt64(byte)
                    hash &*= prime
                }
            } else {
                let headEnd = utf8.index(utf8.startIndex, offsetBy: 1024)
                for byte in utf8[..<headEnd] {
                    hash ^= UInt64(byte)
                    hash &*= prime
                }
                hash ^= UInt64(truncatingIfNeeded: count)
                hash &*= prime
                let tailStart = utf8.index(utf8.endIndex, offsetBy: -256)
                for byte in utf8[tailStart...] {
                    hash ^= UInt64(byte)
                    hash &*= prime
                }
            }
            return hash
        }
    }

    struct EntryCacheKey: Hashable {
        let id: String
        let fingerprint: UserMessageFingerprint
    }

    struct UserBlockKey: Equatable {
        let id: String
        let entryIdentity: ObjectIdentifier
        let fingerprint: UserMessageFingerprint
    }

    /// Finds the user-message slot a block contributes to the minimap without touching
    /// `entry.item` on streaming assistant or tool entries.
    nonisolated static func userBlockSlot(in block: DisplayBlock) -> (id: String, entry: TimelineEntry)? {
        switch block {
        case .turn(let id, _, let entries, _, _):
            guard let entry = entries.first(where: { $0.kind == .user }) else { return nil }
            return (id: id, entry: entry)
        case .group(.single(let entry), _, _):
            guard entry.kind == .user else { return nil }
            return (id: entry.id, entry: entry)
        case .group(.work, _, _), .group(.heads, _, _), .working, .headsWorking, .backgroundTasks, .helpersWorking:
            return nil
        }
    }

    @MainActor
    static func entries(for blocks: [DisplayBlock]) -> [TimelineMinimapEntry] {
        blocks.compactMap(entry(for:))
    }

    /// One tick per message the user sent — prompts, follow-ups, attachments.
    /// Replies, tool runs, notices and summaries never get ticks.
    @MainActor
    private static func entry(for block: DisplayBlock) -> TimelineMinimapEntry? {
        guard let slot = userBlockSlot(in: block),
              case .user(let message) = slot.entry.item.content else { return nil }
        return userEntry(id: slot.id, message: message)
    }

    private static let entryCacheLimit = 800

    /// Titles by block id and message fingerprint. Each distinct user message is cut once
    /// across passes and threads, while edited messages produce a new fingerprint.
    @MainActor private static var entryCache = RecentCache<EntryCacheKey, TimelineMinimapEntry>(limit: entryCacheLimit)
    @MainActor private static var memoryPressureObserver: (any NSObjectProtocol)?

    @MainActor
    private static func armMemoryPressureIfNeeded() {
        guard memoryPressureObserver == nil else { return }
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .memoryPressure, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                entryCache = RecentCache(limit: entryCacheLimit)
            }
        }
    }

    @MainActor
    fileprivate static func userEntry(
        id: String,
        message: UserMessage,
        fingerprint: UserMessageFingerprint? = nil
    ) -> TimelineMinimapEntry {
        armMemoryPressureIfNeeded()
        let key = EntryCacheKey(id: id, fingerprint: fingerprint ?? UserMessageFingerprint(message))
        if let cached = entryCache.value(for: key) { return cached }
        let title = userTitle(for: message)
        let snippet = preview(message.text)
        let entry = TimelineMinimapEntry(
            id: id,
            title: title,
            snippet: snippet.isEmpty || snippet == title ? "" : snippet,
            weight: weight(of: message.text)
        )
        entryCache.insert(entry, for: key)
        return entry
    }

    private static func userTitle(for message: UserMessage) -> String {
        let title = firstWords(message.text, limit: 8)
        if !title.isEmpty { return title }
        let images = message.attachments.filter(\.isImage).count
        if images == 1 { return Chrome.localized("1 image") }
        if images > 1 { return String(format: Chrome.localized("%d images"), images) }
        return message.attachments.first?.name ?? Chrome.localized("Message")
    }

    private static func firstWords(_ text: String, limit: Int) -> String {
        guard limit > 0 else {
            return text.contains(where: { !$0.isWhitespace }) ? "…" : ""
        }
        var result = ""
        var wordCount = 0
        var index = text.startIndex
        let end = text.endIndex
        while index < end {
            while index < end, text[index].isWhitespace {
                text.formIndex(after: &index)
            }
            guard index < end else { break }
            if wordCount == limit {
                result.append("…")
                return result
            }
            let wordStart = index
            while index < end, !text[index].isWhitespace {
                text.formIndex(after: &index)
            }
            if wordCount > 0 { result.append(" ") }
            result.append(contentsOf: text[wordStart..<index])
            wordCount += 1
        }
        return result
    }

    private static func preview(_ text: String, limit: Int = 160) -> String {
        var result = ""
        result.reserveCapacity(min(limit + 3, text.utf8.count))
        var count = 0
        var pendingSpace = false
        var index = text.startIndex
        let end = text.endIndex
        while index < end {
            while index < end, text[index].isWhitespace {
                text.formIndex(after: &index)
            }
            guard index < end else { break }
            if pendingSpace {
                if count == limit {
                    result.append("…")
                    return result
                }
                result.append(" ")
                count += 1
                pendingSpace = false
            }
            while index < end, !text[index].isWhitespace {
                if count == limit {
                    result.append("…")
                    return result
                }
                result.append(text[index])
                count += 1
                text.formIndex(after: &index)
            }
            pendingSpace = true
        }
        return result
    }

    private static func weight(of text: String) -> Double {
        var count = 0
        var index = text.startIndex
        let end = text.endIndex
        while index < end, count < 420 {
            text.formIndex(after: &index)
            count += 1
        }
        return min(1, max(0.15, Double(count) / 420))
    }
}

/// Builds the outline in its own body. The titles read message text, so building them in the
/// timeline's body made the whole conversation re-render on every streamed token; here only
/// the rail does. Equal user blocks build an equal outline, so a timeline pass that changed
/// only streaming replies, tools or pills skips this entirely.
struct TimelineMinimapColumn: View, Equatable {
    let blocks: [DisplayBlock]
    let outline: [MinimapOutlineBlock]
    /// Which blocks are on screen and whether the timeline follows new text. Scrolling
    /// writes here, and only the selection below reads it.
    let tracking: TimelineScrollTracking
    /// Full chat-column height. Ticks centre in this, not in the timeline, so the
    /// composer and queue tab growing never shifts them.
    var centerHeight: CGFloat
    var onNavigate: (String, Bool) -> Void

    nonisolated static func == (lhs: TimelineMinimapColumn, rhs: TimelineMinimapColumn) -> Bool {
        lhs.tracking === rhs.tracking
            && lhs.centerHeight == rhs.centerHeight
            && lhs.outline == rhs.outline
            && Self.sameUserBlocks(lhs.blocks, rhs.blocks)
    }

    /// Compares only the user-message block slots that feed the minimap, avoiding full
    /// `[DisplayBlock]` array equality across streaming tool/reply entries and summaries.
    nonisolated private static func sameUserBlocks(_ lhs: [DisplayBlock], _ rhs: [DisplayBlock]) -> Bool {
        var lhsIndex = lhs.startIndex
        var rhsIndex = rhs.startIndex
        while true {
            var lhsSlot: (id: String, entry: TimelineEntry)?
            while lhsIndex < lhs.endIndex {
                if let slot = TimelineMinimap.userBlockSlot(in: lhs[lhsIndex]) {
                    lhsSlot = slot
                    lhs.formIndex(after: &lhsIndex)
                    break
                }
                lhs.formIndex(after: &lhsIndex)
            }
            var rhsSlot: (id: String, entry: TimelineEntry)?
            while rhsIndex < rhs.endIndex {
                if let slot = TimelineMinimap.userBlockSlot(in: rhs[rhsIndex]) {
                    rhsSlot = slot
                    rhs.formIndex(after: &rhsIndex)
                    break
                }
                rhs.formIndex(after: &rhsIndex)
            }
            switch (lhsSlot, rhsSlot) {
            case (nil, nil):
                return true
            case let (l?, r?):
                guard l.id == r.id, l.entry === r.entry else { return false }
            default:
                return false
            }
        }
    }

    @MainActor
    private final class EntriesMemo {
        private var cachedKeys: [TimelineMinimap.UserBlockKey] = []
        private var hasCached = false
        private var cachedEntries: [TimelineMinimapEntry] = []
        private var frozenEntries: [TimelineMinimapEntry]?

        func entries(for blocks: [DisplayBlock], resizing: Bool) -> [TimelineMinimapEntry] {
            if resizing {
                if let frozenEntries { return frozenEntries }
                if !hasCached {
                    rebuild(for: blocks)
                }
                let frozenEntries = cachedEntries
                self.frozenEntries = frozenEntries
                return frozenEntries
            }
            frozenEntries = nil
            if !hasCached || !matchesCachedKeys(blocks) {
                rebuild(for: blocks)
            }
            return cachedEntries
        }

        private func matchesCachedKeys(_ blocks: [DisplayBlock]) -> Bool {
            var cursor = 0
            for block in blocks {
                guard let slot = TimelineMinimap.userBlockSlot(in: block),
                      case .user(let message) = slot.entry.item.content else { continue }
                guard cursor < cachedKeys.count else { return false }
                let expected = cachedKeys[cursor]
                guard expected.id == slot.id,
                      expected.entryIdentity == ObjectIdentifier(slot.entry),
                      expected.fingerprint == TimelineMinimap.UserMessageFingerprint(message) else {
                    return false
                }
                cursor += 1
            }
            return cursor == cachedKeys.count
        }

        private func rebuild(for blocks: [DisplayBlock]) {
            var keys: [TimelineMinimap.UserBlockKey] = []
            var entries: [TimelineMinimapEntry] = []
            for block in blocks {
                guard let slot = TimelineMinimap.userBlockSlot(in: block),
                      case .user(let message) = slot.entry.item.content else { continue }
                let fingerprint = TimelineMinimap.UserMessageFingerprint(message)
                keys.append(TimelineMinimap.UserBlockKey(
                    id: slot.id,
                    entryIdentity: ObjectIdentifier(slot.entry),
                    fingerprint: fingerprint
                ))
                entries.append(TimelineMinimap.userEntry(id: slot.id, message: message, fingerprint: fingerprint))
            }
            cachedKeys = keys
            cachedEntries = entries
            hasCached = true
        }
    }

    @Environment(WindowLiveResize.self) private var liveResize
    /// Equal blocks reuse their outline. Resizing holds the previous outline until the settle.
    @State private var entriesMemo = EntriesMemo()

    var body: some View {
        MinimapSelection(
            entries: entriesMemo.entries(for: blocks, resizing: liveResize.isActive),
            outline: outline,
            tracking: tracking,
            centerHeight: centerHeight,
            onNavigate: onNavigate
        )
    }
}

/// A block's place in the outline: its id and whether it earns a tick.
struct MinimapOutlineBlock: Equatable {
    let id: String
    let hasUserMessage: Bool
}

/// Lights the tick for the block the reader is on. This is the only view that observes the
/// scroll tracking, so every visibility change while scrolling re-runs just this small body.
private struct MinimapSelection: View {
    let entries: [TimelineMinimapEntry]
    let outline: [MinimapOutlineBlock]
    let tracking: TimelineScrollTracking
    let centerHeight: CGFloat
    let onNavigate: (String, Bool) -> Void

    var body: some View {
        TimelineMinimapRail(
            entries: entries,
            centerHeight: centerHeight,
            selectedID: activeID,
            onNavigate: onNavigate
        )
        .equatable()
    }

    /// The block the reader is on, resolved by the timeline from its scroll geometry.
    private var activeID: String? {
        tracking.activeBlockID ?? outline.last(where: \.hasUserMessage)?.id
    }
}

/// Slim rail on the left edge of the chat: one tick per message the user sent,
/// a preview bubble on hover, tap or drag to jump. Mounted for the whole
/// life of a thread, so it costs nothing at rest: no timers, no continuous
/// animation, plain rects only, and the bubble mounts solely while hovering.
struct TimelineMinimapRail: View, Equatable {
    let entries: [TimelineMinimapEntry]
    /// Full chat-column height. Ticks centre in this, so composer and queue
    /// growth never moves them; the container stays timeline-height, so hit
    /// testing, scrubbing and the preview card never reach into the composer.
    var centerHeight: CGFloat
    var selectedID: String?
    /// Live scrub reports `animated: false` (the timeline tracks 1:1);
    /// release reports `true` (one glide to the landing block).
    var onNavigate: (String, Bool) -> Void

    /// The same outline with the same tick lit draws the same rail, so a visibility change
    /// that moved nothing is skipped here.
    nonisolated static func == (lhs: TimelineMinimapRail, rhs: TimelineMinimapRail) -> Bool {
        lhs.entries == rhs.entries && lhs.centerHeight == rhs.centerHeight && lhs.selectedID == rhs.selectedID
    }

    @Environment(\.chatColumnVisibility) private var columnVisibility
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WindowLiveResize.self) private var liveResize

    @MainActor
    private final class EntryLookupCache {
        private var sourceEntries: [TimelineMinimapEntry]?
        private var byID: [String: (index: Int, entry: TimelineMinimapEntry)] = [:]

        func match(for id: String, in entries: [TimelineMinimapEntry]) -> (index: Int, entry: TimelineMinimapEntry)? {
            if sourceEntries != entries {
                sourceEntries = entries
                var map: [String: (index: Int, entry: TimelineMinimapEntry)] = [:]
                map.reserveCapacity(entries.count)
                for (index, entry) in entries.enumerated() where map[entry.id] == nil {
                    map[entry.id] = (index, entry)
                }
                byID = map
            }
            return byID[id]
        }
    }

    /// Tick under the pointer, nil once the pointer leaves the rail.
    @State private var hoveredID: String?
    /// True while a press is down on the rail (tap or scrub).
    @State private var isPressing = false
    /// Rebuilt only when `entries` changes, so hover and scrub lookups stay O(1).
    @State private var entryLookupCache = EntryLookupCache()

    private var isExpanded: Bool { hoveredID != nil || isPressing }
    private var baseOpacity: Double { isExpanded ? 0.4 : 0.25 }
    private var hoverAnimation: Animation? {
        // Held mid-resize: a hover curve restarted every frame lagged the whole rail.
        if liveResize.isActive || reduceMotion { return nil }
        return .smooth(duration: 0.22)
    }

    var body: some View {
        GeometryReader { proxy in
            let metrics = MinimapRailMetrics(
                centeringHeight: centerHeight,
                clickableHeight: proxy.size.height,
                count: entries.count
            )
            ZStack(alignment: .leading) {
                // The pointer only counts over the tick stack itself. The rest of the column is
                // left to whatever else is there: the window buttons sit over its top with the
                // sidebar hidden, and a full-height area took their hover and their clicks.
                // Within the stack the area is solid, so a scrub never drops between ticks.
                Color.clear
                    .contentShape(RailHitArea(rect: metrics.hitRect(count: entries.count, railSize: proxy.size)))
                    .pointerStyle(.link)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            // Hovering alone previews the tick under the pointer; only a press jumps.
                            let id = metrics.entryID(at: location.y, entries: entries)
                            if hoveredID != id {
                                hoveredID = id
                                if id != nil {
                                    Haptics.perform(.alignment)
                                }
                            }
                        case .ended:
                            hoveredID = nil
                        }
                    }
                    .gesture(scrubGesture(metrics: metrics))

                ticks(metrics: metrics)
                    .allowsHitTesting(false)

                if let hovered = hoveredMatch {
                    previewCard(for: hovered.entry, index: hovered.index, metrics: metrics, railHeight: proxy.size.height)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .offset(x: reduceMotion ? 0 : -6)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .animation(hoverAnimation, value: hoveredID)
        .animation(hoverAnimation, value: isPressing)
        .animation((!columnVisibility.isShown || ScrollActivity.shared.isScrolling) ? nil : hoverAnimation, value: selectedID)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation outline")
    }

    @ViewBuilder
    private func ticks(metrics: MinimapRailMetrics) -> some View {
        VStack(alignment: .leading, spacing: metrics.spacing) {
            ForEach(entries) { entry in
                tick(for: entry)
            }
        }
        .padding(.top, metrics.topInset)
        // The ticks re-centre without a slide when the column's height is what changed:
        // its first measurement (the rail lays out at height 0 first, ticks at the top)
        // and a window resize. Otherwise the tick that lit up animated the whole stack
        // down from the top on every thread opened.
        .animation(nil, value: centerHeight)
        .animation(nil, value: metrics.spacing)
        .animation(nil, value: metrics.topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func tick(for entry: TimelineMinimapEntry) -> some View {
        let isSelected = entry.id == selectedID
        let isHovered = entry.id == hoveredID
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            // The block the reader is on burns in the accent — the same "this is the live one"
            // the effort track and an active chip use. Hover previews in plain ink.
            .fill(isSelected && !isHovered
                ? AnyShapeStyle(Chrome.accent)
                : AnyShapeStyle(.primary.opacity(isHovered ? 0.95 : baseOpacity)))
            .frame(width: tickWidth(for: entry, isHovered: isHovered, isSelected: isSelected), height: MinimapRailMetrics.tickHeight)
            .padding(.leading, 8)
            .accessibilityElement()
            .accessibilityLabel(entry.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onNavigate(entry.id, true) }
    }

    private func tickWidth(for entry: TimelineMinimapEntry, isHovered: Bool, isSelected: Bool) -> CGFloat {
        // 10 pt narrowest, 26 pt widest. Hovered and selected ticks punch
        // out to full width so the eye finds them while scrubbing.
        let base = 10 + CGFloat(entry.weight) * 12
        if isHovered || isSelected { return 26 }
        return isExpanded ? min(26, base + 2) : base
    }

    private var hoveredMatch: (index: Int, entry: TimelineMinimapEntry)? {
        guard let hoveredID else { return nil }
        return entryLookupCache.match(for: hoveredID, in: entries)
    }

    /// The card that follows the pointer: the same Liquid Glass surface, corner radius and type
    /// scale as the app's other floating cards, so the rail reads as part of Tivano.
    @ViewBuilder
    private func previewCard(
        for entry: TimelineMinimapEntry,
        index: Int,
        metrics: MinimapRailMetrics,
        railHeight: CGFloat
    ) -> some View {
        let tickCenterY = metrics.centerY(for: index)
        // Estimated half height keeps the card inside the chat area without a measurement
        // loop (measuring would re-lay-out on every hover change).
        let half = estimatedCardHeight(entry) / 2
        let top = half + 2
        let bottom = max(top, railHeight - half - 2)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
                if !entry.snippet.isEmpty {
                    Text(entry.snippet)
                        .font(.ui(.callout))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(3)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .contentTransition(.opacity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: Self.cardWidth, alignment: .leading)
            .floatingCardSurface()
            Spacer(minLength: 0)
        }
        .padding(.leading, 34)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .offset(y: min(max(tickCenterY, top), bottom) - railHeight / 2)
    }

    /// A one-line title plus up to three snippet lines, wrapped at the card's width.
    private func estimatedCardHeight(_ entry: TimelineMinimapEntry) -> CGFloat {
        let title: CGFloat = 17
        let padding: CGFloat = 20
        guard !entry.snippet.isEmpty else { return title + padding }
        let glyphsPerLine = max(1, (Int(Self.cardWidth) - 24) / 7)
        let lines = min(3, max(1, (entry.snippet.count + glyphsPerLine - 1) / glyphsPerLine))
        return title + 3 + CGFloat(lines) * 15 + padding
    }

    private static let cardWidth: CGFloat = 300

    private func scrubGesture(metrics: MinimapRailMetrics) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                isPressing = true
                guard let id = metrics.entryID(at: value.location.y, entries: entries) else { return }
                if hoveredID != id {
                    hoveredID = id
                    onNavigate(id, false)
                }
            }
            .onEnded { value in
                isPressing = false
                if let id = metrics.entryID(at: value.location.y, entries: entries) {
                    hoveredID = id
                    onNavigate(id, true)
                }
            }
    }
}

/// Pure rail geometry, shared by the gesture and the card so Y always maps
/// to the same entry. Ticks stay centred on the full column height while that
/// strip fits in the clickable rail, so a short thread does not jump when the
/// composer or the queue tab grows. A strip that would cross the composer
/// tightens toward `tightestSpacing`, then packs into the clickable band so
/// the last tick stays above the composer.
private struct MinimapRailMetrics {
    static let tickHeight: CGFloat = 2
    private static let roomySpacing: CGFloat = 8
    private static let tightestSpacing: CGFloat = 2

    let spacing: CGFloat
    /// Distance from the rail's top to the first tick.
    let topInset: CGFloat

    init(centeringHeight: CGFloat, clickableHeight: CGFloat, count: Int) {
        let center = centeringHeight
        guard count > 0, center > 0 else {
            spacing = Self.roomySpacing
            topInset = 0
            return
        }
        let ticks = CGFloat(count) * Self.tickHeight
        let gaps = CGFloat(max(0, count - 1))
        let bandTop = Self.chromeClearance
        let bandBottom = clickableHeight
        let band = bandBottom - bandTop

        func content(for gap: CGFloat) -> CGFloat { ticks + gaps * gap }
        func centeredTop(for gap: CGFloat) -> CGFloat { (center - content(for: gap)) / 2 }
        func centeredFits(_ gap: CGFloat) -> Bool {
            let top = centeredTop(for: gap)
            return top >= bandTop && top + content(for: gap) <= bandBottom
        }
        // The rail lays out at height 0 before it has a band. Keep the old
        // centred placement for that pass so the first real layout is not a slide.
        guard band > Self.tickHeight else {
            let gap = ticks + gaps * Self.roomySpacing <= center
                ? Self.roomySpacing
                : max(Self.tightestSpacing, (center - ticks) / max(1, gaps))
            spacing = gap
            topInset = centeredTop(for: gap)
            return
        }
        if centeredFits(Self.roomySpacing) {
            spacing = Self.roomySpacing
            topInset = centeredTop(for: Self.roomySpacing)
            return
        }
        // Largest gap in [tightest, roomy] whose centred strip still sits in the band.
        let centeredLimit = min(center - 2 * bandTop, 2 * bandBottom - center, band)
        if gaps > 0, centeredLimit >= ticks {
            let fitted = (centeredLimit - ticks) / gaps
            if fitted >= Self.tightestSpacing {
                let gap = min(Self.roomySpacing, fitted)
                spacing = gap
                topInset = centeredTop(for: gap)
                return
            }
        }
        let tightContent = content(for: Self.tightestSpacing)
        if tightContent <= band {
            spacing = Self.tightestSpacing
            let ideal = centeredTop(for: Self.tightestSpacing)
            topInset = min(max(ideal, bandTop), bandBottom - tightContent)
            return
        }
        // Still too tall at the spacing floor: overlap ticks so the whole strip,
        // including the last one, is inside the clickable band.
        guard gaps > 0 else {
            spacing = Self.tightestSpacing
            topInset = min(max(centeredTop(for: Self.tightestSpacing), bandTop), bandBottom - Self.tickHeight)
            return
        }
        spacing = (band - ticks) / gaps
        topInset = bandTop
    }

    private var pitch: CGFloat { Self.tickHeight + spacing }

    func centerY(for index: Int) -> CGFloat {
        topInset + CGFloat(index) * pitch + Self.tickHeight / 2
    }

    func entryID(at y: CGFloat, entries: [TimelineMinimapEntry]) -> String? {
        guard !entries.isEmpty else { return nil }
        guard pitch > 0.0001 else { return entries[entries.count - 1].id }
        let raw = (y - topInset - Self.tickHeight / 2 + pitch / 2) / pitch
        let clamped = min(max(Int(raw.rounded(.down)), 0), entries.count - 1)
        return entries[clamped].id
    }

    /// The chrome row floats over the top of the column; ticks under it are veiled and take no pointer.
    private static var chromeClearance: CGFloat { Chrome.chromeTopPadding + Chrome.capsuleHeight }

    /// Where the rail takes the pointer: the tick stack, reaching half a pitch past its first
    /// and last tick (as far as `entryID(at:)` gives them), kept out from under the chrome row
    /// and inside the rail. The column above and below stays clear for whatever is there.
    func hitRect(count: Int, railSize: CGSize) -> CGRect {
        guard count > 0 else { return .zero }
        let top = max(centerY(for: 0) - pitch / 2, Self.chromeClearance)
        let bottom = min(centerY(for: count - 1) + pitch / 2, railSize.height)
        guard bottom > top else { return .zero }
        return CGRect(x: 0, y: top, width: railSize.width, height: bottom - top)
    }
}

/// A fixed rectangle in the rail's own space, for its hit test. The rail fills its column, so
/// the shape's path is the rect as computed, not stretched to the bounds it is asked about.
private struct RailHitArea: Shape {
    let rect: CGRect

    func path(in _: CGRect) -> Path {
        Path(rect)
    }
}
