import AppKit
import os
import SwiftUI

/// Selectable paragraph with real links. SwiftUI `Text` with selection shows
/// the I-beam cursor over links too; this NSTextView shows the native
/// pointing hand over links and the I-beam over prose, with click-to-open,
/// exactly like every other Mac app. Plain paragraphs without links keep
/// using `InlineText`'s `Text` path, so only link paragraphs pay for this.
struct LinkParagraphView: NSViewRepresentable {
    let source: String
    var pointSize: CGFloat = TypeScale.shared.content(13)
    var codePointSize: CGFloat = TypeScale.shared.code(12)
    var serif: Bool = TypeScale.shared.serif
    var lineSpacingOverride: CGFloat? = nil
    var dimmed: Bool = false
    /// Whether the text is still arriving, so its parses bypass the shared caches.
    var streaming: Bool = false
    /// Bumped when favicons finish loading, so the icons appear.
    var revision: Int = 0
    var layoutRevision: Int = 0
    var mentions: [HydraPersona] = []
    var targets: [String: HydraMentionTarget] = [:]
    var linkBase: String? = nil
    var contextDirectories: [String] = []
    var hugsContent: Bool = false
    var onOpenHead: ((URL) -> Void)?
    var onInvalidateLayout: (() -> Void)? = nil

    /// Receives the text view, so the hover that sets the cursor can ask it what is under
    /// the pointer. The closure lives as long as the representable: capture only a weak
    /// box in it, never the paragraph's view value, or the text view keeps its row alive.
    var onHost: ((LinkTextView) -> Void)?

    private func syncContent(_ view: LinkTextView, context: Context) {
        let coordinator = context.coordinator
        let base = linkBase ?? context.environment.markdownLinkBase
        let mentionNames = mentions.map(\.name)
        let effectiveLineSpacing = lineSpacingOverride ?? TypeScale.proseLineSpacing(pointSize)
        let probesValid = MarkdownLinkTarget.areProbesValid(coordinator.lastCodePathProbes)
        guard coordinator.lastSource != source || coordinator.lastPointSize != pointSize
            || coordinator.lastCodePointSize != codePointSize || coordinator.lastSerif != serif
            || coordinator.lastLineSpacing != effectiveLineSpacing
            || coordinator.lastDimmed != dimmed || coordinator.lastStreaming != streaming
            || coordinator.lastRevision != revision
            || coordinator.lastLinkBase != base
            || coordinator.lastContextDirectories != contextDirectories
            || !probesValid
            || coordinator.lastMentions != mentionNames || coordinator.lastTargets != targets else {
            return
        }
        coordinator.lastSource = source
        coordinator.lastPointSize = pointSize
        coordinator.lastCodePointSize = codePointSize
        coordinator.lastSerif = serif
        coordinator.lastLineSpacing = effectiveLineSpacing
        coordinator.lastDimmed = dimmed
        coordinator.lastStreaming = streaming
        coordinator.lastRevision = revision
        coordinator.lastLinkBase = base
        coordinator.lastContextDirectories = contextDirectories
        coordinator.lastMentions = mentionNames
        coordinator.lastTargets = targets
        let (rendered, probes) = Self.attributedWithProbes(source: source, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: streaming, mentions: mentions, targets: targets, lineSpacingOverride: lineSpacingOverride, linkBase: base, contextDirectories: contextDirectories)
        coordinator.lastCodePathProbes = probes
        view.render(rendered)
        coordinator.needsVeilSync = true
    }

    func makeNSView(context: Context) -> LinkTextView {
        let view = LinkTextView()
        let base = linkBase ?? context.environment.markdownLinkBase
        context.coordinator.linkBase = base
        view.delegate = context.coordinator
        view.linkBase = base
        view.selectionOwner = context.environment.markdownSelectionOwner
        view.passesProseThrough = !context.environment.markdownBlockSelection
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        syncContent(view, context: context)
        onHost?(view)
        return view
    }

    func updateNSView(_ view: LinkTextView, context: Context) {
        let base = linkBase ?? context.environment.markdownLinkBase
        context.coordinator.linkBase = base
        view.linkBase = base
        view.selectionOwner = context.environment.markdownSelectionOwner
        view.passesProseThrough = !context.environment.markdownBlockSelection
        view.onOpenHead = onOpenHead
        view.onInvalidateLayout = onInvalidateLayout
        // Read so favicon-load and layout-invalidation bumps rebuild or re-measure as needed.
        _ = revision
        _ = layoutRevision
        let coordinator = context.coordinator
        let veiled = context.environment.markdownVeiled
        let scope = context.environment.veilRenderScope
        syncContent(view, context: context)
        if coordinator.needsVeilSync || coordinator.lastVeiled != veiled || coordinator.lastRenderScope !== scope {
            coordinator.needsVeilSync = false
            coordinator.lastVeiled = veiled
            coordinator.lastRenderScope = scope
            view.streamVeil.update(view, active: veiled, scope: scope)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LinkTextView, context: Context) -> CGSize? {
        _ = layoutRevision
        syncContent(nsView, context: context)
        if let width = proposal.width {
            guard width > 0 else { return .zero }
            if !hugsContent, !width.isFinite {
                let resolved = TextDisplayAudit.resolveAuditWidth(for: nsView)
                let w: CGFloat = resolved > 0 ? resolved : 680
                return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
            }
            return CGSize(width: width, height: nsView.height(forWidth: width))
        }
        if hugsContent { return nil }
        guard (nsView.textStorage?.length ?? 0) > 0 else { return nil }
        let resolved = TextDisplayAudit.resolveAuditWidth(for: nsView)
        let w: CGFloat = resolved > 0 ? resolved : 680
        return CGSize(width: w, height: nsView.measureForFallbackWidth(w))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    /// The text view otherwise outlives its row through its menu and its merge
    /// hand-off, which holds the thread's runtime: drop both when it goes away.
    static func dismantleNSView(_ view: LinkTextView, coordinator: Coordinator) {
        view.delegate = nil
        view.onOpenHead = nil
        view.onInvalidateLayout = nil
        view.linkBase = nil
        view.selectionOwner = nil
        view.streamVeil.detach(view)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        // The last inputs built into a string, so repeat updates with nothing new skip it.
        weak var lastRenderScope: VeilRenderScope?
        var lastSource: String?
        var lastBlocks: [MarkdownBlock]?
        var lastPointSize: CGFloat = 0
        var lastCodePointSize: CGFloat = 0
        var lastSerif = false
        var lastLineSpacing: CGFloat = -1
        var lastDimmed = false
        var lastStreaming = false
        var lastRevision: Int = 0
        var lastVeiled = false
        var needsVeilSync = false
        var lastMentions: [String] = []
        var lastTargets: [String: HydraMentionTarget] = [:]
        var lastHeads: [String: URL] = [:]
        var lastLinkBase: String?
        var lastContextDirectories: [String] = []
        var lastCodePathProbes: [MarkdownLinkTarget.CodePathProbe] = []
        weak var lastPreparedAttributed: NSAttributedString?
        var linkBase: String?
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
    }

    /// Same pretty string the `Text` path renders (short titles, bold
    /// links), rebuilt on AppKit types with an explicit base font, adaptive
    /// colors and favicon attachments.
    /// The four faces per point size and typeface, looked up once: the italic conversion goes through
    /// the font manager, and a streaming link paragraph rebuilds its string every flush.
    private struct FontKey: Hashable { let prose: CGFloat; let code: CGFloat; let serif: Bool }
    /// Quote and thinking text. `withAlphaComponent` on `labelColor` resolves it once,
    /// in the appearance current when the string is built (the system's, not the chat's),
    /// so dark chats on a light system drew near-black quotes; this resolves per draw.
    static let dimmedLabel = NSColor(name: nil) { appearance in
        var color = NSColor.labelColor
        appearance.performAsCurrentDrawingAppearance {
            color = NSColor.labelColor.usingColorSpace(.sRGB)?.withAlphaComponent(0.7) ?? .secondaryLabelColor
        }
        return color
    }

    @MainActor private static var fonts: [FontKey: (base: NSFont, bold: NSFont, italic: NSFont, mono: NSFont)] = [:]
    private struct ParagraphStyleKey: Hashable {
        let lineSpacing: CGFloat
        let paragraphSpacing: CGFloat
    }
    @MainActor private static var paragraphStyles = RecentCache<ParagraphStyleKey, NSParagraphStyle>(limit: 128)

    @MainActor
    static func sharedParagraphStyle(lineSpacing: CGFloat, paragraphSpacing: CGFloat = 0) -> NSParagraphStyle {
        let normalizedLine = lineSpacing == 0 ? 0 : lineSpacing
        let normalizedParagraph = paragraphSpacing == 0 ? 0 : paragraphSpacing
        let key = ParagraphStyleKey(lineSpacing: normalizedLine, paragraphSpacing: normalizedParagraph)
        if let cached = paragraphStyles.value(for: key) { return cached }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = normalizedLine
        style.paragraphSpacing = normalizedParagraph
        let frozen = style.copy() as! NSParagraphStyle
        paragraphStyles.insert(frozen, for: key)
        return frozen
    }

    private struct AttributedCacheKey: Hashable {
        let source: String
        let pointSize: CGFloat
        let codePointSize: CGFloat
        let serif: Bool
        let lineSpacing: CGFloat
        let dimmed: Bool
        let mentions: [HydraPersona]
        let targetURLs: [String: URL]
        let assetGeneration: Int
        let linkBase: String?
        let contextDirectories: [String]
    }

    private struct CachedAttributed {
        let attributed: NSAttributedString
        let probes: [MarkdownLinkTarget.CodePathProbe]
    }

    private static let attributedCacheLimit = 512
    private static let attributedCacheCostLimit = 6 * 1024 * 1024
    private static let attributedCacheEntryCostLimit = 2 * 1024 * 1024

    @MainActor private static var attributedCache = RecentCache<AttributedCacheKey, CachedAttributed>(
        limit: attributedCacheLimit,
        costLimit: attributedCacheCostLimit,
        entryCostLimit: attributedCacheEntryCostLimit
    )

    @MainActor private static var activeProbeCollector: (([MarkdownLinkTarget.CodePathProbe]) -> Void)?

    /// Collects all `CodePathProbe` verdicts evaluated synchronously inside `body`
    /// (used by `ProseRunRepresentable.prepare` without changing `append`'s signature).
    @MainActor
    static func collectingCodePathProbes<T>(_ body: () -> T) -> (T, [MarkdownLinkTarget.CodePathProbe]) {
        var collected: [MarkdownLinkTarget.CodePathProbe] = []
        let previous = activeProbeCollector
        activeProbeCollector = { batch in
            collected.append(contentsOf: batch)
            previous?(batch)
        }
        defer { activeProbeCollector = previous }
        let value = body()
        return (value, collected)
    }

    @MainActor
    static func clearCache() {
        attributedCache = RecentCache<AttributedCacheKey, CachedAttributed>(
            limit: attributedCacheLimit,
            costLimit: attributedCacheCostLimit,
            entryCostLimit: attributedCacheEntryCostLimit
        )
        dragonCache = RecentCache<String, NSImage>(
            limit: 256,
            costLimit: 4 * 1024 * 1024,
            entryCostLimit: 256 * 1024
        )
        paragraphStyles = RecentCache<ParagraphStyleKey, NSParagraphStyle>(limit: 128)
        TextHeightMeasurer.clear()
    }

    @MainActor
    static func trimOlderGeneration() {
        attributedCache.dropOlderGeneration()
        dragonCache.dropOlderGeneration()
        paragraphStyles.dropOlderGeneration()
    }

    @MainActor
    static func attributed(source: String, pointSize: CGFloat, codePointSize: CGFloat = TypeScale.shared.code(12), dimmed: Bool, streaming: Bool = false, mentions: [HydraPersona] = [], targets: [String: HydraMentionTarget] = [:], lineSpacingOverride: CGFloat? = nil, linkBase: String? = nil, contextDirectories: [String] = []) -> NSAttributedString {
        attributedWithProbes(source: source, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: streaming, mentions: mentions, targets: targets, lineSpacingOverride: lineSpacingOverride, linkBase: linkBase, contextDirectories: contextDirectories).attributed
    }

    @MainActor
    static func attributedWithProbes(source: String, pointSize: CGFloat, codePointSize: CGFloat = TypeScale.shared.code(12), dimmed: Bool, streaming: Bool = false, mentions: [HydraPersona] = [], targets: [String: HydraMentionTarget] = [:], lineSpacingOverride: CGFloat? = nil, linkBase: String? = nil, contextDirectories: [String] = []) -> (attributed: NSAttributedString, probes: [MarkdownLinkTarget.CodePathProbe]) {
        let resolvedLineSpacing = lineSpacingOverride ?? TypeScale.proseLineSpacing(pointSize)
        if !streaming {
            let key = AttributedCacheKey(
                source: source,
                pointSize: pointSize,
                codePointSize: codePointSize,
                serif: TypeScale.shared.serif,
                lineSpacing: resolvedLineSpacing,
                dimmed: dimmed,
                mentions: mentions,
                targetURLs: targets.mapValues(\.url),
                assetGeneration: RichLink.assetGeneration,
                linkBase: linkBase,
                contextDirectories: contextDirectories
            )
            if let hit = attributedCache.value(for: key), MarkdownLinkTarget.areProbesValid(hit.probes) {
                return (hit.attributed, hit.probes)
            }
            let style = sharedParagraphStyle(lineSpacing: resolvedLineSpacing)
            let (built, probes) = collectingCodePathProbes {
                var dirs = contextDirectories
                return mutableAttributed(source: source, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: false, mentions: mentions, targets: targets, paragraphStyle: style, linkBase: linkBase, contextDirectories: &dirs)
            }
            let frozen = NSAttributedString(attributedString: built)
            attributedCache.insert(CachedAttributed(attributed: frozen, probes: probes), for: key, cost: max(64, frozen.length * 16))
            return (frozen, probes)
        }
        let style = sharedParagraphStyle(lineSpacing: resolvedLineSpacing)
        let (built, probes) = collectingCodePathProbes {
            var dirs = contextDirectories
            return mutableAttributed(source: source, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, streaming: true, mentions: mentions, targets: targets, paragraphStyle: style, linkBase: linkBase, contextDirectories: &dirs)
        }
        return (built, probes)
    }

    @MainActor
    static func mutableAttributed(source: String, pointSize: CGFloat, codePointSize: CGFloat = TypeScale.shared.code(12), dimmed: Bool, streaming: Bool = false, mentions: [HydraPersona] = [], targets: [String: HydraMentionTarget] = [:], paragraphStyle: NSParagraphStyle? = nil, linkBase: String? = nil) -> NSMutableAttributedString {
        let (pretty, probes) = RichLink.prettyAttributedWithProbes(source, streaming: streaming, linkBase: linkBase)
        if !probes.isEmpty { activeProbeCollector?(probes) }
        return buildMutableAttributed(from: pretty, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, mentions: mentions, targets: targets, paragraphStyle: paragraphStyle)
    }

    @MainActor
    static func mutableAttributed(source: String, pointSize: CGFloat, codePointSize: CGFloat = TypeScale.shared.code(12), dimmed: Bool, streaming: Bool = false, mentions: [HydraPersona] = [], targets: [String: HydraMentionTarget] = [:], paragraphStyle: NSParagraphStyle? = nil, linkBase: String? = nil, contextDirectories: inout [String]) -> NSMutableAttributedString {
        let (pretty, probes) = RichLink.prettyAttributedWithProbes(source, streaming: streaming, linkBase: linkBase, contextDirectories: &contextDirectories)
        if !probes.isEmpty { activeProbeCollector?(probes) }
        return buildMutableAttributed(from: pretty, pointSize: pointSize, codePointSize: codePointSize, dimmed: dimmed, mentions: mentions, targets: targets, paragraphStyle: paragraphStyle)
    }

    @MainActor
    private static func buildMutableAttributed(from pretty: AttributedString, pointSize: CGFloat, codePointSize: CGFloat, dimmed: Bool, mentions: [HydraPersona], targets: [String: HydraMentionTarget], paragraphStyle: NSParagraphStyle?) -> NSMutableAttributedString {
        let key = FontKey(prose: pointSize, code: codePointSize, serif: TypeScale.shared.serif)
        let (base, bold, italic, mono) = fonts[key] ?? {
            let base = ThemeTypeface.nsFont(size: pointSize)
            let set = (base, ThemeTypeface.nsFont(size: pointSize, weight: .bold),
                       NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask),
                       NSFont.monospacedSystemFont(ofSize: codePointSize, weight: .regular))
            fonts[key] = set
            return set
        }()
        let textColor = dimmed ? dimmedLabel : NSColor.labelColor
        let out = NSMutableAttributedString()
        for run in pretty.runs {
            let string = String(pretty[run.range].characters)
            guard !string.isEmpty else { continue }
            var font = base
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                font = mono
            } else {
                if intent.contains(.emphasized) { font = italic }
                if intent.contains(.stronglyEmphasized) { font = bold }
            }
            if let url = run.link {
                if let host = url.host?.lowercased(),
                   let icon = FaviconCache.cached(host: host) {
                    let attachment = NSTextAttachment()
                    attachment.image = icon
                    let iconSize = min(20, max(12, (pointSize * 0.95).rounded()))
                    let iconY = ((base.capHeight - iconSize) * 0.5).rounded()
                    attachment.bounds = NSRect(x: 0, y: iconY, width: iconSize, height: iconSize)
                    out.append(NSAttributedString(attachment: attachment))
                    out.append(NSAttributedString(string: " ", attributes: [
                        .font: base,
                        .foregroundColor: textColor,
                    ]))
                }
                // Colour and underline come from the view's `linkTextAttributes`.
                out.append(NSAttributedString(string: string, attributes: [
                    .font: font,
                    .link: url,
                ]))
            } else {
                appendProse(string, font: font, color: textColor, base: base, bold: bold, mentions: mentions, targets: targets, into: out)
            }
        }
        let style = paragraphStyle ?? sharedParagraphStyle(lineSpacing: TypeScale.proseLineSpacing(pointSize))
        out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        if out.length > 0 {
            out.fixAttributes(in: NSRange(location: 0, length: out.length))
        }
        return out
    }

    @MainActor private static var dragonCache = RecentCache<String, NSImage>(
        limit: 256,
        costLimit: 4 * 1024 * 1024,
        entryCostLimit: 256 * 1024
    )

    private static func dragonImageCost(size: CGFloat) -> Int {
        guard size.isFinite, size > 0 else { return 256 }
        let side = min(Int(ceil(size)), 1024)
        return max(256, side * side * 16)
    }

    private static func nsColor(_ persona: HydraPersona) -> NSColor {
        NSColor(red: Double((persona.hex >> 16) & 0xFF) / 255, green: Double((persona.hex >> 8) & 0xFF) / 255, blue: Double(persona.hex & 0xFF) / 255, alpha: 1)
    }

    @MainActor private static func dragonImage(_ persona: HydraPersona, size: CGFloat) -> NSImage {
        RichLink.armMemoryPressure()
        let key = persona.asset + "@" + String(format: "%06X", persona.hex) + "@\(size)"
        if let cached = dragonCache.value(for: key) { return cached }
        let tint = nsColor(persona)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let source = NSImage(named: persona.asset)
            source?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        dragonCache.insert(image, for: key, cost: dragonImageCost(size: size))
        return image
    }

    @MainActor private static func appendProse(_ string: String, font: NSFont, color: NSColor, base: NSFont, bold: NSFont, mentions: [HydraPersona], targets: [String: HydraMentionTarget], into out: NSMutableAttributedString) {
        if mentions.isEmpty {
            out.append(NSAttributedString(string: string, attributes: [
                .font: font,
                .foregroundColor: color,
            ]))
            return
        }
        // As tall as the font's own line, from its descender up: any taller and the
        // attachment would lift the line it sits on above its neighbours.
        let glyphSize = (base.ascender - base.descender).rounded(.down)
        var runStart = string.startIndex
        func flush(from: String.Index, to: String.Index) {
            if from < to {
                out.append(NSAttributedString(string: String(string[from ..< to]), attributes: [
                    .font: font,
                    .foregroundColor: color,
                ]))
            }
        }
        for match in MentionScanner.matches(in: string, candidates: mentions, name: \.name) {
            let persona = match.value
            flush(from: runStart, to: match.range.lowerBound)
            let attachment = NSTextAttachment()
            attachment.image = dragonImage(persona, size: glyphSize)
            attachment.bounds = NSRect(x: 0, y: base.descender, width: glyphSize, height: glyphSize)
            if let target = targets[persona.name] {
                // Custom attribute, not .link: linkTextAttributes would recolour the name in the accent.
                // No pointing hand either: a head chip keeps the normal arrow cursor. Its hover
                // popover and its click still work; the hand is what a real link wears.
                let headAttributes: [NSAttributedString.Key: Any] = [.hydraHead: target.url]
                let attach = NSMutableAttributedString(attachment: attachment)
                attach.addAttributes(headAttributes, range: NSRange(location: 0, length: attach.length))
                out.append(attach)
            } else {
                out.append(NSAttributedString(attachment: attachment))
            }
            out.append(NSAttributedString(string: " ", attributes: [.font: base, .foregroundColor: color]))
            if let target = targets[persona.name] {
                out.append(NSAttributedString(string: persona.name, attributes: [.font: bold, .foregroundColor: nsColor(persona), .hydraHead: target.url]))
            } else {
                out.append(NSAttributedString(string: persona.name, attributes: [.font: bold, .foregroundColor: nsColor(persona)]))
            }
            runStart = match.range.upperBound
        }
        flush(from: runStart, to: string.endIndex)
    }
}

enum MarkdownLinkOpener {
    @MainActor
    static func open(_ url: URL, base: String?, anchorView: NSView? = nil, anchorRect: NSRect? = nil) {
        switch MarkdownLinkTarget.resolve(url, base: base) {
        case .web(let u):
            NSWorkspace.shared.open(u)
        case .file(let u):
            NSWorkspace.shared.open(u)
        case .missing(let path):
            if let anchorView, let anchorRect {
                LinkPopover.shared.showMissing(path: path, relativeTo: anchorRect, of: anchorView)
            } else if let fallback = fallbackAnchor() {
                LinkPopover.shared.showMissing(path: path, relativeTo: fallback.rect, of: fallback.view)
            } else {
                NSSound.beep()
            }
        }
    }

    /// Anchors missing-file notices triggered through anchorless `OpenURLAction` (e.g. table cells)
    /// to the click location inside the active window's content view.
    @MainActor
    private static func fallbackAnchor() -> (view: NSView, rect: NSRect)? {
        let currentEvent = NSApp?.currentEvent
        let window = currentEvent?.window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
        guard let window, let contentView = window.contentView else { return nil }
        let windowPoint = (currentEvent?.window === window)
            ? currentEvent!.locationInWindow
            : window.mouseLocationOutsideOfEventStream
        let point = contentView.convert(windowPoint, from: nil)
        let clampedX = min(max(point.x, contentView.bounds.minX), max(contentView.bounds.minX, contentView.bounds.maxX - 1))
        let clampedY = min(max(point.y, contentView.bounds.minY), max(contentView.bounds.minY, contentView.bounds.maxY - 1))
        return (contentView, NSRect(x: clampedX, y: clampedY, width: 1, height: 1))
    }
}

extension NSAttributedString.Key {
    static let hydraHead = NSAttributedString.Key("tivano.hydraHead")
}

private struct MarkdownLinkBaseKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// Identity of the enclosing message menu; unrelated to the rendered text or frame.
    @Entry var markdownSelectionOwner: UUID? = nil

    var markdownLinkBase: String? {
        get { self[MarkdownLinkBaseKey.self] }
        set { self[MarkdownLinkBaseKey.self] = newValue }
    }
}

/// A second, measurement-only layout manager on a `LinkTextView`'s own text storage, so
/// `sizeThatFits` probes at other widths never resize the live `textContainer` or discard
/// its glyph layout. Sharing the storage costs no copy, keeps the glyphs across widths
/// (a new width only re-breaks lines) and follows streamed edits incrementally.
@MainActor
final class TextHeightMeasurer {
    /// Live measurers, so memory pressure can drop their layout; each rebuilds on its next probe.
    private static let all = NSHashTable<TextHeightMeasurer>.weakObjects()

    /// The owning view's storage, which outlives this measurer (the view owns both).
    private unowned let storage: NSTextStorage
    private var layoutManager: NSLayoutManager?
    private var container: NSTextContainer?

    init(storage: NSTextStorage) {
        self.storage = storage
    }

    func measure(width: CGFloat) -> CGFloat {
        guard width > 0, storage.length > 0 else { return 0 }
        let containerWidth = width.isFinite ? width : CGFloat.greatestFiniteMagnitude
        let layout: NSLayoutManager
        let box: NSTextContainer
        if let existing = layoutManager, let existingContainer = container {
            layout = existing
            box = existingContainer
        } else {
            RichLink.armMemoryPressure()
            layout = NSLayoutManager()
            // Measured on demand only; idle-time layout here would redo every width.
            layout.backgroundLayoutEnabled = false
            box = NSTextContainer(size: NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude))
            box.widthTracksTextView = false
            box.heightTracksTextView = false
            box.lineFragmentPadding = 0
            layout.addTextContainer(box)
            storage.addLayoutManager(layout)
            layoutManager = layout
            container = box
            Self.all.add(self)
        }
        if box.containerSize.width != containerWidth {
            box.containerSize = NSSize(width: containerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: box)
        return ceil(layout.usedRect(for: box).height)
    }

    /// Detaches the measurement layout from the storage, freeing its glyphs and lines.
    func clear() {
        guard let layout = layoutManager else { return }
        storage.removeLayoutManager(layout)
        layoutManager = nil
        container = nil
        Self.all.remove(self)
    }

    static func clear() {
        for measurer in all.allObjects { measurer.clear() }
    }
}

/// Non-editable selectable text view whose frame is owned by SwiftUI; measurement uses
/// an offscreen stack so width probes never disturb display layout.
final class LinkTextView: NSTextView {
    /// Keep at most one active selection per window (tracked per window) so a stale inactive gray
    /// selection never sits beside the active one.
    private static let activeSelectionViews = NSMapTable<NSWindow, LinkTextView>.weakToWeakObjects()
    private static var isClearingPreviousSelection = false

    private var lastMeasuredHeight: CGFloat = 0

    /// Selectability asked for while the view is still editable (before `init`'s deferred
    /// turn): turning selection off on an editable text view turns editing off too, which
    /// syncs the input method in the middle of the SwiftUI pass that made the view.
    private var pendingSelectable: Bool?

    override var isSelectable: Bool {
        get { pendingSelectable ?? super.isSelectable }
        set {
            if super.isEditable {
                pendingSelectable = newValue
            } else {
                pendingSelectable = nil
                super.isSelectable = newValue
            }
        }
    }

    override var isEditable: Bool {
        get { super.isEditable }
        set {
            super.isEditable = newValue
            if !newValue, let pending = pendingSelectable {
                pendingSelectable = nil
                super.isSelectable = pending
            }
        }
    }

    /// None, ever. AppKit gives a read-only text view no input context, but this view stays
    /// editable until `init`'s deferred turn, and an editable text view's context syncs the
    /// input method with the first responder on every text or selection change. `render`
    /// writes a new reply's first text in that window, inside the chat column's layout, and
    /// the sync deactivated the input method there and waited for its reply in a nested run
    /// loop (blank replies). With no context those writes sync nothing; the view never takes
    /// text input, so the context had nothing to do.
    override var inputContext: NSTextInputContext? { nil }

    var linkBase: String?

    /// Value-only identity supplied by the message menu, never a row or runtime reference.
    var selectionOwner: UUID?

    /// Inside a finished reply the prose passes the mouse through to SwiftUI, whose drag
    /// swaps in the whole-reply selection; links still take the click and open.
    var passesProseThrough = false

    var onOpenHead: ((URL) -> Void)?
    var onInvalidateLayout: (() -> Void)?

    /// Fades streamed characters in over the laid-out text (see `StreamVeil`).
    let streamVeil = LinkTextVeil()

    /// The view owns its text storage. `init(frame:textContainer:)` only takes a
    /// container and holds it weakly; a bare container with no layout manager or
    /// storage behind it is released on the spot, leaving the view with no
    /// `textContainer` and no `textStorage`, so `render` had nothing to write into
    /// and every link paragraph came out blank.
    private let storage = NSTextStorage()

    /// Measures widths other than the live one; see `TextHeightMeasurer`.
    private lazy var heightMeasurer = TextHeightMeasurer(storage: storage)

    init() {
        let layoutManager = NSLayoutManager()
        // Lay out only what is drawn or measured. Idle-time layout would re-lay every row's
        // whole text after each width change, offscreen rows included, while a pane is dragged.
        layoutManager.backgroundLayoutEnabled = false
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        // Not `widthTracksTextView`: with it AppKit lays the whole text out synchronously on
        // every width change, even offscreen; `setFrameSize` follows the width instead and
        // leaves the layout to the next draw.
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        // SwiftUI owns the view frame; AppKit tracks container width from bounds without
        // resizing the view or applying autoresizing adjustments behind SwiftUI's back.
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Read-only from the next main-queue turn rather than here. Turning editing off makes
        // AppKit sync the input contexts with the first responder, and when focus moved since
        // the last sync (a click, a column switch) that deactivates the input method and waits
        // for its reply in a nested run loop. These views are made while a chat column lays
        // out, so SwiftUI's transaction observers ran inside the column's own pass: the window
        // re-laid out and the column's graph was re-entered ("Cycle detected"), leaving the
        // reply blank until the column was rebuilt. A new view takes no key or mouse event
        // before that turn. Until that turn `inputContext` (nil) keeps the text written by
        // `render` from syncing as well.
        DispatchQueue.main.async { [weak self] in
            self?.isEditable = false
        }
        isSelectable = true
        drawsBackground = false
        importsGraphics = true
        allowsUndo = false
        usesFindBar = false
        focusRingType = .none
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // MARK: - No per-view tracking

    // A text view normally keeps a tracking area and cursor rects of its own, and AppKit
    // rebuilds every one of them on each frame the content scrolls, which a long thread
    // full of link paragraphs turned into a per-frame tax. These views keep none: the
    // paragraph's SwiftUI hover sets the pointing hand over a link instead (see
    // `InlineText`), and clicks still reach `clickedOnLink` through `mouseDown`.
    override func updateTrackingAreas() {
        for area in trackingAreas { removeTrackingArea(area) }
    }

    override func resetCursorRects() {}

    override func cursorUpdate(with event: NSEvent) {}

    /// Whether `point`, in this view's coordinates, sits over rendered text glyphs of a selectable view.
    func isOverText(at point: CGPoint) -> Bool {
        guard isSelectable, let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return false }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs else { return false }
        return layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(point)
    }

    /// Whether `point`, in this view's coordinates, is over a link or a head mention.
    /// Whether a real link sits under `point`, for the pointing hand. A head mention is
    /// clickable too, but it keeps the normal arrow cursor: only links wear the hand.
    func hasLink(at point: CGPoint) -> Bool {
        link(at: point) != nil
    }

    /// The link under `point`, in this view's coordinates.
    func link(at point: CGPoint) -> URL? {
        linkAndRange(at: point)?.url
    }

    /// The head mention under `point`, and the run of characters it covers.
    func headMention(at point: CGPoint) -> (url: URL, range: NSRange)? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(point) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        var range = NSRange(location: 0, length: 0)
        guard index < textStorage.length,
              let link = textStorage.attribute(.hydraHead, at: index, longestEffectiveRange: &range, in: NSRange(location: 0, length: textStorage.length)) else { return nil }
        let url: URL?
        if let value = link as? URL { url = value } else if let string = link as? String { url = URL(string: string) } else { url = nil }
        guard let url else { return nil }
        return (url, range)
    }

    /// The persona name and the bounding rect of the head run under `point`, for the popover anchor.
    func headMentionRect(at point: CGPoint) -> (name: String, url: URL, rect: NSRect)? {
        guard let (url, range) = headMention(at: point),
              let layoutManager, let textContainer, let textStorage else { return nil }
        // The glyph is an attachment run of its own, so a hover over it names nothing;
        // step past it (and the space after it) to the name run beside it.
        var nameRange = range
        // The attachment character is what the glyph run is made of; it is no name.
        func runName(_ range: NSRange) -> String {
            (textStorage.string as NSString).substring(with: range)
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmed
        }
        var name = runName(nameRange)
        if name.isEmpty {
            let full = NSRange(location: 0, length: textStorage.length)
            var index = range.location + range.length
            while index < textStorage.length,
                  textStorage.attribute(.hydraHead, at: index, effectiveRange: nil) == nil {
                index += 1
            }
            guard index < textStorage.length else { return nil }
            var next = NSRange(location: 0, length: 0)
            guard textStorage.attribute(.hydraHead, at: index, longestEffectiveRange: &next, in: full) != nil else { return nil }
            nameRange = next
            name = runName(nameRange)
            guard !name.isEmpty else { return nil }
        }
        let glyphs = layoutManager.glyphRange(forCharacterRange: nameRange, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        if rect.isEmpty { rect = NSRect(x: point.x, y: point.y, width: 1, height: 1) }
        return (name, url, rect)
    }

    /// The link under `point` and the run of characters it covers.
    private func linkAndRange(at point: CGPoint) -> (url: URL, range: NSRange)? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(point) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        var range = NSRange(location: 0, length: 0)
        guard index < textStorage.length,
              let link = textStorage.attribute(.link, at: index, longestEffectiveRange: &range, in: NSRange(location: 0, length: textStorage.length)) else { return nil }
        let url: URL?
        if let value = link as? URL { url = value } else if let string = link as? String { url = URL(string: string) } else { url = nil }
        guard let url else { return nil }
        return (url, range)
    }

    /// The bounding rect of the link run covering `charIndex`, in this view's coordinates.
    func linkRect(at charIndex: Int) -> NSRect {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else {
            return NSRect(origin: bounds.origin, size: NSSize(width: 1, height: 1))
        }
        let clampedIndex = max(0, min(charIndex, textStorage.length - 1))
        var effectiveRange = NSRange(location: clampedIndex, length: 1)
        let fullRange = NSRange(location: 0, length: textStorage.length)
        var linkRange = NSRange(location: 0, length: 0)
        if textStorage.attribute(.link, at: clampedIndex, longestEffectiveRange: &linkRange, in: fullRange) != nil,
           linkRange.length > 0 {
            effectiveRange = linkRange
        }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: effectiveRange, actualCharacterRange: nil)
        if glyphRange.length > 0 {
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            if !rect.isEmpty { return rect }
            let fallback = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphRange.location, length: 1), in: textContainer)
            if !fallback.isEmpty {
                return NSRect(origin: fallback.origin, size: NSSize(width: max(1, fallback.width), height: max(1, fallback.height)))
            }
            let location = layoutManager.location(forGlyphAt: glyphRange.location)
            return NSRect(x: location.x, y: location.y, width: 1, height: 1)
        }
        return NSRect(origin: bounds.origin, size: NSSize(width: 1, height: 1))
    }

    // MARK: - Link popover

    /// A right-click on a link opens the link popover under the words, instead of the system's
    /// text menu; the popover puts Merge first on a merge or pull request link. Handled here
    /// rather than in `menu(for:)` so the click never moves the selection. Prose keeps the
    /// system's menu.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Glyph lookups below and the click that follows use the shown width.
        matchContainerToBounds()
        guard passesProseThrough, let superview else { return super.hitTest(point) }
        // `hitTest` gets the superview's coordinates; the link lookup wants this view's.
        let local = convert(point, from: superview)
        if linkAndRange(at: local) != nil || headMention(at: local) != nil { return super.hitTest(point) }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let (url, _) = headMention(at: point) {
            onOpenHead?(url)
            return
        }
        super.mouseDown(with: event)
        guard let window else {
            NSCursor.arrow.set()
            return
        }
        let endPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(endPoint) || (!isOverText(at: endPoint) && !hasLink(at: endPoint)) {
            NSCursor.arrow.set()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !presentLinkPopover(for: event) else { return }
        super.rightMouseDown(with: event)
    }

    /// Control-click reaches the menu path; a link opens the popover there too.
    override func menu(for event: NSEvent) -> NSMenu? {
        presentLinkPopover(for: event) ? nil : super.menu(for: event)
    }

    // Half-point line spacing leaves bottom selection pixels stranded on partial redraws.
    override func setNeedsDisplay(_ rect: NSRect, avoidAdditionalLayout flag: Bool) {
        guard !rect.isEmpty, !rect.isInfinite, !rect.isNull else {
            super.setNeedsDisplay(rect, avoidAdditionalLayout: flag)
            return
        }
        var dirty = bounds.intersection(rect.insetBy(dx: -1, dy: -2))
        guard !dirty.isEmpty else {
            super.setNeedsDisplay(rect, avoidAdditionalLayout: flag)
            return
        }
        if window != nil {
            dirty = backingAlignedRect(dirty, options: .alignAllEdgesOutward)
        }
        super.setNeedsDisplay(dirty, avoidAdditionalLayout: flag)
    }

    // Half-point line spacing leaves bottom selection pixels stranded when clearing selection.
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        let hadSelection = selectedRanges.contains { $0.rangeValue.length > 0 }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        let hasSelection = selectedRanges.contains { $0.rangeValue.length > 0 }
        if hadSelection && !hasSelection {
            needsDisplay = true
        }
        guard !Self.isClearingPreviousSelection else { return }
        guard let window else { return }
        if hasSelection {
            if let old = Self.activeSelectionViews.object(forKey: window), old !== self,
               old.window === window, old.selectedRanges.contains(where: { $0.rangeValue.length > 0 }) {
                Self.isClearingPreviousSelection = true
                defer { Self.isClearingPreviousSelection = false }
                let location = old.selectedRange().location
                let clampedLocation = location == NSNotFound ? 0 : min(location, old.textStorage?.length ?? 0)
                old.setSelectedRange(NSRange(location: clampedLocation, length: 0))
            }
            Self.activeSelectionViews.setObject(self, forKey: window)
        } else if Self.activeSelectionViews.object(forKey: window) === self {
            Self.activeSelectionViews.removeObject(forKey: window)
        }
    }

    // Keep 0x0 / collapsed mounts out of key-view-loop recalculations during render while
    // keeping laid-out non-empty paragraphs in the Tab loop for keyboard selection and Copy.
    override var canBecomeKeyView: Bool {
        super.canBecomeKeyView && bounds.width > 0 && bounds.height > 0 && (textStorage?.length ?? 0) > 0
    }

    // Half-point line spacing leaves active selection pixels on resign; keep selection for Copy.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            needsDisplay = true
        }
        return resigned
    }

    private func presentLinkPopover(for event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard let (url, range) = linkAndRange(at: point), let layoutManager, let textContainer else { return false }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        if rect.isEmpty { rect = NSRect(x: point.x, y: point.y, width: 1, height: 1) }
        LinkPopover.shared.show(url: url, linkBase: linkBase, relativeTo: rect, of: self)
        return true
    }

    /// Up to four exact proposal widths, so alternating SwiftUI probes can reuse
    /// measurements instead of laying out the whole string again.
    private var measuredHeights: [CGFloat: CGFloat] = [:]
    private var measuredWidthOrder: [CGFloat] = []
    private var intrinsicInvalidationQueued = false
    private var lastLinkAccentColor: NSColor?
    private var renderedSource: NSAttributedString?

    private func updateLinkTextAttributes() {
        // Links wear the theme's accent with no underline, like the rest of
        // the chrome; the system accent for System/Light/Dark. Set per render
        // so a theme change recolours links already on screen.
        let accent = Chrome.accentNSColor
        guard lastLinkAccentColor != accent else { return }
        lastLinkAccentColor = accent
        linkTextAttributes = [
            .foregroundColor: accent,
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand,
        ]
    }

    private func invalidateMeasuredText() {
        lastMeasuredHeight = 0
        measuredHeights.removeAll()
        measuredWidthOrder.removeAll()
        cancelPendingRecheck()
        scheduleReconcile(reason: "text", repaint: false)
        // `render` runs from `updateNSView`, often inside the hosting view's layout pass
        // (a column laid out as it is shown); invalidating there can skip the pass and
        // leave the text undrawn inside its bubble.
        queueIntrinsicContentSizeInvalidation()
    }

    func matchesRendered(_ text: NSAttributedString) -> Bool {
        guard let storage = textStorage, storage.length == text.length else { return false }
        if let renderedSource, renderedSource === text { return true }
        return storage.isEqual(to: text)
    }

    /// New content; skips the layout pass when nothing changed (favicons and
    /// streaming rebuilds both funnel through here).
    func render(_ text: NSAttributedString) {
        if let renderedSource, renderedSource === text, let storage = textStorage, storage.length == renderedSource.length {
            updateLinkTextAttributes()
            return
        }
        updateLinkTextAttributes()
        if let storage = textStorage, !storage.isEqual(to: text) {
            let count = storage.length
            let extends = text.length >= count && text.string.utf16.starts(with: storage.string.utf16)
            let selection = extends && selectedRange().length > 0 ? selectedRanges : []
            // A closing Markdown delimiter can restyle old text; only an identical
            // attributed prefix may retain its glyph layout.
            if text.length > count, extends,
               text.attributedSubstring(from: NSRange(location: 0, length: count)).isEqual(to: storage) {
                storage.append(text.attributedSubstring(from: NSRange(location: count, length: text.length - count)))
            } else {
                storage.setAttributedString(text)
            }
            if !selection.isEmpty { selectedRanges = selection }
            invalidateMeasuredText()
        }
        renderedSource = (text.copy() as? NSAttributedString) ?? NSAttributedString(attributedString: text)
    }

    /// A literal tail extension follows `render`'s selection rule; anything else needs its full path.
    @discardableResult
    func replaceStreamingTail(from utf16Offset: Int, with tail: NSAttributedString) -> Bool {
        guard let storage = textStorage, utf16Offset >= 0, utf16Offset <= storage.length else { return false }
        let oldTailLength = storage.length - utf16Offset
        guard tail.length >= oldTailLength,
              tail.string.utf16.starts(with: storage.string.utf16.dropFirst(utf16Offset)) else { return false }
        updateLinkTextAttributes()
        let range = NSRange(location: utf16Offset, length: oldTailLength)
        if oldTailLength == tail.length,
           storage.attributedSubstring(from: range).isEqual(to: tail) { return true }
        let selection = selectedRange().length > 0 ? selectedRanges : []
        // Like `render`: an unchanged attributed tail keeps its glyph layout and only the
        // new characters are appended; a restyled tail is replaced whole.
        if tail.length > oldTailLength,
           tail.attributedSubstring(from: NSRange(location: 0, length: oldTailLength))
               .isEqual(to: storage.attributedSubstring(from: range)) {
            storage.append(tail.attributedSubstring(from: NSRange(location: oldTailLength, length: tail.length - oldTailLength)))
        } else {
            storage.replaceCharacters(in: range, with: tail)
        }
        renderedSource = nil
        if !selection.isEmpty { selectedRanges = selection }
        invalidateMeasuredText()
        return true
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        guard width > 0, storage.length > 0 else { return 0 }
        if let height = measuredHeights[width] { return height }
        let height: CGFloat
        if width.isFinite, let layout = layoutManager, let container = textContainer {
            // Measured on the display stack: SwiftUI almost always sets the frame to the
            // width it just asked about, so this layout is the one that gets drawn and a
            // width change costs one layout, not two. Any other width is put back before
            // the view draws or is checked (`matchContainerToBounds`).
            setContainerWidth(width)
            layout.ensureLayout(for: container)
            height = ceil(layout.usedRect(for: container).height)
            if bounds.width > 0, bounds.width != width {
                scheduleReconcile(reason: "probe", repaint: false)
            }
        } else {
            // A content-hugging bubble asks for its natural width; that layout would never
            // be drawn, so it stays off the display stack.
            height = heightMeasurer.measure(width: width)
        }
        if measuredWidthOrder.count == 4 {
            let expiredWidth = measuredWidthOrder.removeFirst()
            measuredHeights[expiredWidth] = nil
        }
        measuredWidthOrder.append(width)
        measuredHeights[width] = height
        if height > 0, width.isFinite, bounds.width <= 0 || abs(width - bounds.width) <= 0.5 {
            lastMeasuredHeight = height
        }
        return height
    }

    private func queueIntrinsicContentSizeInvalidation() {
        guard !intrinsicInvalidationQueued else { return }
        intrinsicInvalidationQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            intrinsicInvalidationQueued = false
            invalidateIntrinsicContentSize()
        }
    }

    func measureForFallbackWidth(_ width: CGFloat) -> CGFloat {
        bounds.width > 0 ? height(forWidth: width) : heightMeasurer.measure(width: width)
    }

    override var intrinsicContentSize: NSSize {
        let width = TextDisplayAudit.resolveAuditWidth(for: self)
        guard width > 0 else { return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
        return NSSize(width: NSView.noIntrinsicMetric, height: measureForFallbackWidth(width))
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        // Only a real width change: AppKit re-sets the same size when a measurement changes
        // the container, and matching there would undo the measurement mid-way.
        if newSize.width != oldSize.width {
            matchContainerToBounds()
        }
        // A view growing out of a zero-area frame can miss its initial draw if AppKit
        // clipped an earlier invalidation to empty bounds.
        if (oldSize.width <= 0 || oldSize.height <= 0), newSize.width > 0, newSize.height > 0 {
            needsDisplay = true
        }
        if newSize != oldSize {
            // AppKit redraws what a resize exposes, and a reply that grows with every streamed
            // chunk would otherwise repaint whole each time; the zero-area case is handled above.
            scheduleReconcile(reason: "frame", repaint: false)
        }
    }

    /// The one place the display container's width is set. Lazy: it only invalidates, and
    /// the layout happens when the text is drawn or measured.
    private func setContainerWidth(_ width: CGFloat) {
        guard let container = textContainer, container.containerSize.width != width else { return }
        container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    /// The text is laid out at exactly the width it is shown at whenever it is drawn,
    /// checked or hit-tested (see `hitTest`); a measurement at another width never outlives that.
    private func matchContainerToBounds() {
        guard bounds.width > 0 else { return }
        setContainerWidth(bounds.width)
    }

    override func viewWillDraw() {
        matchContainerToBounds()
        if needsViewportReconcile {
            needsViewportReconcile = false
            scheduleReconcile(reason: "viewport", repaint: false)
        }
        super.viewWillDraw()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let oldWindow = window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeOcclusionStateNotification,
                object: oldWindow
            )
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cancelPendingRecheck()
        guard let window else {
            streamVeil.reconcileVisibility(self)
            return
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeOcclusionState(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
        streamVeil.reconcileVisibility(self)
        scheduleReconcile(reason: "window")
    }

    @objc private func windowDidChangeOcclusionState(_ notification: Notification) {
        // Kept hidden columns share the window; they wake on their own unhide.
        if !isHiddenOrHasHiddenAncestor, window?.occlusionState.contains(.visible) == true {
            streamVeil.reconcileVisibility(self)
            scheduleReconcile(reason: "occlusion")
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        streamVeil.reconcileVisibility(self)
        scheduleReconcile(reason: "unhide")
    }

    // MARK: - Display reconciliation

    #if DEBUG
    static var debugHeightHealDisabled = false
    #endif

    private static let displayLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Tivano",
        category: "LinkTextView"
    )

    private var pendingReconcileReason: StaticString?
    private var pendingRepaint = false
    private var needsViewportReconcile = false
    private var recheckWorkItem: DispatchWorkItem?
    /// Delays of the rechecks after a height mismatch: one soon, one after a transient
    /// SwiftUI answer has had time to clear, then the audit's record takes over.
    private static let recheckDelays: [TimeInterval] = [0.5, 2.0]
    private var recheckAttempt = 0

    /// `repaint` is false for text changes, measurements and resizes: the layout manager and
    /// AppKit already redraw exactly what changed, and repainting the whole paragraph after
    /// every streamed chunk would redraw all of it each time.
    private func scheduleReconcile(reason: StaticString, repaint: Bool = true) {
        let wasQueued = pendingReconcileReason != nil
        pendingReconcileReason = reason
        pendingRepaint = pendingRepaint || repaint
        guard !wasQueued else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let reason = self.pendingReconcileReason else { return }
            let repaint = self.pendingRepaint
            self.pendingReconcileReason = nil
            self.pendingRepaint = false
            self.reconcileDisplay(reason: reason, repaint: repaint)
        }
    }

    private func scheduleRecheck() {
        recheckWorkItem?.cancel()
        let delay = Self.recheckDelays[min(recheckAttempt, Self.recheckDelays.count - 1)]
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recheckWorkItem = nil
            self.reconcileDisplay(reason: "recheck", repaint: true, isRecheck: true)
        }
        recheckWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPendingRecheck() {
        recheckWorkItem?.cancel()
        recheckWorkItem = nil
    }

    private func reconcileDisplay(reason: StaticString, repaint: Bool, isRecheck: Bool = false) {
        matchContainerToBounds()
        guard window != nil,
              !isHiddenOrHasHiddenAncestor,
              let textStorage, textStorage.length > 0 else { return }
        if !isRecheck,
           recheckWorkItem == nil,
           bounds.width > 0,
           bounds.height > 0,
           let scroll = enclosingScrollView,
           visibleRect.intersection(bounds).isEmpty,
           TextDisplayAudit.firstZeroHeightAncestor(of: self) == nil {
            let rectInScroll = convert(bounds, to: scroll.documentView ?? scroll.contentView)
            if !rectInScroll.intersects(scroll.documentVisibleRect.insetBy(dx: 0, dy: -256)) {
                needsViewportReconcile = true
                return
            }
        }
        needsViewportReconcile = false
        let effectiveWidth = TextDisplayAudit.resolveAuditWidth(for: self)
        if effectiveWidth <= 0 {
            if !isRecheck {
                recheckAttempt = 0
                scheduleRecheck()
            } else if recheckAttempt + 1 < Self.recheckDelays.count {
                recheckAttempt += 1
                scheduleRecheck()
            }
            return
        }
        if repaint, bounds.width > 0, bounds.height > 0, !visibleRect.intersection(bounds).isEmpty {
            needsDisplay = true
        }
        var checkHeight = true
        #if DEBUG
        if Self.debugHeightHealDisabled { checkHeight = false }
        #endif
        let transparentAncestor = TextDisplayAudit.hasHiddenOrTransparentAncestor(self)
        var heightMismatch = false
        var hostClipped = false
        var actualHeight: Double = 0
        var expectedHeight: Double = 0
        if checkHeight {
            let expected = bounds.width > 0
                ? height(forWidth: bounds.width)
                : heightMeasurer.measure(width: effectiveWidth)
            let actual = bounds.height
            hostClipped = expected > 0.5 && TextDisplayAudit.firstZeroHeightAncestor(of: self) != nil
            heightMismatch = bounds.width <= 0 || abs(actual - expected) > 0.5 || hostClipped
            actualHeight = Double(actual)
            expectedHeight = Double(expected)
        }
        if heightMismatch || transparentAncestor {
            let width = Double(effectiveWidth)
            let reasonName = "\(reason)"
            if heightMismatch {
                // Ask SwiftUI again for the size; each recheck asks once more, and after
                // the last one any lasting mismatch is left to the audit's record.
                invalidateIntrinsicContentSize()
                superview?.needsLayout = true
                if bounds.width <= 0 || hostClipped {
                    TextDisplayAudit.firstSizedAncestor(of: self)?.needsLayout = true
                }
                TextDisplayAudit.firstZeroHeightAncestor(of: self)?.needsLayout = true
                onInvalidateLayout?()
            }
            if !isRecheck {
                recheckAttempt = 0
                if heightMismatch {
                    Self.displayLog.info("height reconcile (\(reasonName, privacy: .public)): width \(width) bounds \(actualHeight) expected \(expectedHeight)")
                }
                scheduleRecheck()
                return
            } else if recheckAttempt + 1 < Self.recheckDelays.count {
                recheckAttempt += 1
                scheduleRecheck()
                return
            } else {
                if heightMismatch {
                    Self.displayLog.error("height reconcile failed after rechecks: width \(width) bounds \(actualHeight) expected \(expectedHeight)")
                }
            }
        } else {
            cancelPendingRecheck()
        }
        // Streamed text is still dissolving in; pass `textFading` so transparency is skipped
        // while structural height/clip anomalies are still audited and healed.
        if TextDisplayAudit.audit(self, reason: reason, textFading: streamVeil.isDissolving) {
            needsDisplay = true
            superview?.needsLayout = true
            if bounds.width <= 0 || bounds.height <= 0 || TextDisplayAudit.firstZeroHeightAncestor(of: self) != nil {
                var allowHeal = true
                #if DEBUG
                if Self.debugHeightHealDisabled { allowHeal = false }
                #endif
                if allowHeal {
                    onInvalidateLayout?()
                }
            }
        }
    }
}
