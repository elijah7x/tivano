import AppKit
import SwiftUI

/// Expanded floating chat pod hosted inside `FloatingOrbPodPanel`.
struct FloatingOrbPodView: View {
    let controller: FloatingOrbController

    static let outerShadowPadding: CGFloat = 16
    private static let cornerRadius: CGFloat = 24

    var body: some View {
        if let model = controller.model {
            podContent(model: model)
                // Inner `.environment` modifiers win over `HostedEnvironment`'s outer
                // `.environment(\.popoverHostEnvironment, popoverHost)` in SwiftUI's
                // outer-to-inner environment flow.
                .environment(\.chatColumnVisibility, controller.podColumnVisibility)
                .environment(\.veilRenderScope, controller.podVeilScope)
                .environment(\.popoverHostEnvironment, controller.podPopoverHost)
                .modifier(
                    HostedEnvironment(
                        model: model,
                        liveResize: controller.podLiveResize,
                        isLayoutActive: controller.isPodVisible
                    )
                )
                .preferredColorScheme(model.settings.effectiveColorScheme)
                .onDisappear {
                    controller.notePodContentDisappeared()
                }
        }
    }

    private func podContent(model: AppModel) -> some View {
        let activeThread = controller.activeThreadID.flatMap { model.thread($0) }
        let _ = model.settings.themeStyle
        let _ = model.settings.theme
        let backdropOpacity = model.settings.backdropOpacity
        let wallpaper = WallpaperStore.shared.image

        return VStack(spacing: 0) {
            FloatingOrbPodHeader(
                controller: controller,
                thread: activeThread
            )

            if let notice = controller.fallbackNotice {
                FloatingOrbFallbackNoticeRow(
                    notice: notice,
                    hasRescuedDraft: controller.pendingRescuedDraft != nil,
                    onRestoreDraft: {
                        controller.restorePendingRescuedDraft()
                    },
                    onDismiss: {
                        controller.dismissFallbackNotice()
                    }
                )
            }

            Group {
                if let thread = activeThread {
                    FloatingOrbBoundThreadBody(
                        controller: controller,
                        thread: thread,
                        model: model
                    )
                    .id(thread.id)
                } else {
                    FloatingOrbEmptyPodBody(
                        controller: controller,
                        model: model
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(
            FloatingOrbPodSurface(
                opacity: backdropOpacity,
                wallpaper: wallpaper,
                cornerRadius: Self.cornerRadius,
                outerShadowPadding: Self.outerShadowPadding
            )
        )
    }
}

private struct FloatingOrbPodSurface: ViewModifier {
    let opacity: Double
    let wallpaper: NSImage?
    let cornerRadius: CGFloat
    let outerShadowPadding: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.solidSurfaces) private var solid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark
        content
            .background {
                FloatingOrbPodBackdrop(
                    opacity: opacity,
                    wallpaper: wallpaper,
                    cornerRadius: cornerRadius
                )
            }
            .clipShape(shape)
            .overlay {
                shape
                    .strokeBorder(
                        solid?.hairline ?? Chrome.floatingGlassRim(isDark: isDark),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            }
            .pointerStyle(.default)
            .padding(outerShadowPadding)
            .background {
                if !reduceTransparency {
                    shape
                        .fill(Color.black)
                        .padding(outerShadowPadding)
                        .shadow(
                            color: solid != nil
                                ? .black.opacity(0.08)
                                : .black.opacity(isDark ? 0.34 : 0.12),
                            radius: 6,
                            x: 0,
                            y: 3
                        )
                        .mask {
                            FloatingOrbPodExteriorShadowMask(
                                inset: outerShadowPadding,
                                cornerRadius: cornerRadius
                            )
                            .fill(style: FillStyle(eoFill: true))
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// Even-odd cutout mask leaving only the region strictly outside the pod's rounded rectangle,
/// so the pod's drop shadow is drawn outside the clip with zero fill or wash inside.
private struct FloatingOrbPodExteriorShadowMask: Shape {
    let inset: CGFloat
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        let inner = rect.insetBy(dx: inset, dy: inset)
        if inner.width > 0, inner.height > 0 {
            path.addPath(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .path(in: inner)
            )
        }
        return path
    }
}

/// Mirrors `WindowBackdrop` inside the floating pod's 24pt continuous rounded rect so the pod
/// matches the main window's active theme, style, transparency slider, and wallpaper.
private struct FloatingOrbPodBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.solidSurfaces) private var solid
    @State private var themeRevision = 0

    let opacity: Double
    let wallpaper: NSImage?
    let cornerRadius: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    private func wallpaperImage(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
    }

    private var solidBackdrop: some View {
        shape
            .fill(colorScheme == .dark ? Color.black : Color.white)
            .overlay {
                shape.fill(Chrome.glassTint.opacity(0.12))
            }
    }

    var body: some View {
        let _ = themeRevision
        let isDark = colorScheme == .dark
        let isSolid = opacity >= 0.98
        Group {
            if let solid {
                shape.fill(solid.canvas)
            } else if (isSolid || reduceTransparency) && wallpaper == nil {
                solidBackdrop
            } else {
                Group {
                    if let wallpaper, ThemeManager.style == .texture {
                        BehindWindowBlur()
                            .overlay {
                                wallpaperImage(wallpaper)
                                    .opacity(WindowBackdrop.textureWallpaperOpacity(for: opacity))
                            }
                            .overlay {
                                shape
                                    .fill(isDark ? Color.black : Color.white)
                                    .opacity(WindowBackdrop.wallpaperVeil(isDark: isDark))
                            }
                            .clipShape(shape)
                            .transition(.opacity)
                    } else if let wallpaper {
                        shape
                            .fill(.clear)
                            .overlay {
                                wallpaperImage(wallpaper)
                                    .opacity(opacity)
                            }
                            .clipShape(shape)
                            .overlay {
                                if !isSolid {
                                    shape
                                        .fill(.clear)
                                        .chromeGlassEffect(.regular, in: shape)
                                        .materialActiveAppearance(.active)
                                }
                            }
                            .transition(.opacity)
                    } else {
                        Group {
                            switch ThemeManager.style {
                            case .liquidGlass:
                                shape
                                    .fill(.clear)
                                    .chromeGlassEffect(.regular, in: shape)
                                    .materialActiveAppearance(.active)
                            case .texture, .create:
                                BehindWindowBlur()
                                    .clipShape(shape)
                            }
                        }
                        .overlay {
                            shape
                                .fill(isDark ? Color.black : Color.white)
                                .opacity(WindowBackdrop.scrim(for: opacity, isDark: isDark))
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.3), value: wallpaper != nil)
                .overlay {
                    shape.fill(Chrome.glassTint.opacity(0.12))
                }
            }
        }
        .clipShape(shape)
        // Keep the backdrop hit-testable (matching `WindowBackdrop`): on a borderless non-opaque
        // panel (`isOpaque = false`, `backgroundColor = .clear`), `.allowsHitTesting(false)` removes
        // Liquid Glass / translucent pixels from WindowServer's event shape and lets wheel/trackpad
        // scroll events over assistant prose fall straight through to windows behind the pod.
        .onReceive(NotificationCenter.default.publisher(for: ThemeManager.didChange)) { _ in
            themeRevision &+= 1
        }
    }
}

private struct FloatingOrbPodHeader: View {
    let controller: FloatingOrbController
    let thread: ChatThread?

    @State private var showsSwitchPopover = false

    private static let switchPopoverMaxHeight: CGFloat = 340
    private static let switchPopoverRowHeight: CGFloat = 26
    private static let switchPopoverVerticalPadding: CGFloat = 12

    var body: some View {
        let switchItems = controller.switchableThreads
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: thread?.displayTitle ?? Chrome.localized("New chat"))
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let thread {
                    Text(verbatim: controller.statusLabel(for: thread.id))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                if switchItems.count >= 2 {
                    Button {
                        showsSwitchPopover.toggle()
                    } label: {
                        Image.themed("list.bullet")
                            .font(Chrome.iconFont)
                            .foregroundStyle(
                                showsSwitchPopover
                                    ? Chrome.primaryText
                                    : Chrome.primaryText.opacity(0.92)
                            )
                            .frame(width: Chrome.capsuleContentHeight, height: Chrome.capsuleContentHeight)
                            .background {
                                if showsSwitchPopover {
                                    Circle()
                                        .fill(Chrome.overlay(0.12))
                                        .padding(1)
                                }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: Chrome.localized("Switch chat")))
                    .accessibilityLabel(Text(verbatim: Chrome.localized("Switch chat")))
                    .pointerStyle(.default)
                    .anchoredPopover(isPresented: $showsSwitchPopover, arrowEdge: .bottom) {
                        let idealHeight = min(
                            CGFloat(switchItems.count) * Self.switchPopoverRowHeight + Self.switchPopoverVerticalPadding,
                            Self.switchPopoverMaxHeight
                        )
                        PopoverMenu(
                            maxHeight: Self.switchPopoverMaxHeight,
                            idealHeight: idealHeight,
                            scrolls: true
                        ) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(switchItems) { item in
                                    PopoverItem(
                                        item.title,
                                        detail: item.statusLabel,
                                        isChecked: item.id == thread?.id,
                                        localizesTitle: false
                                    ) {
                                        showsSwitchPopover = false
                                        controller.selectThread(item.id)
                                    }
                                }
                            }
                        }
                    }
                }

                ChromeIconButton(
                    symbol: "arrow.up.forward.app",
                    help: "Open in Tivano"
                ) {
                    controller.openInMainWindow()
                }

                ChromeIconButton(symbol: "xmark", help: "Collapse to orb") {
                    controller.collapsePod(force: true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .onChange(of: switchItems.count) { _, count in
            if count < 2 && showsSwitchPopover {
                showsSwitchPopover = false
            }
        }
    }
}

private struct FloatingOrbFallbackNoticeRow: View {
    let notice: FloatingOrbFallbackNotice
    let hasRescuedDraft: Bool
    let onRestoreDraft: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(verbatim: notice.message)
                .font(.ui(.caption))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if hasRescuedDraft {
                Button(action: onRestoreDraft) {
                    Text(verbatim: Chrome.localized("Restore unsent draft"))
                }
                .chromePillButton(.compact)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText.opacity(0.8))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }
}

private struct FloatingOrbBoundThreadBody: View {
    let controller: FloatingOrbController
    let thread: ChatThread
    let model: AppModel

    @State private var scrollChrome = ChromeScrollModel()
    @State private var scrollState = TimelineScrollState()

    var body: some View {
        let runtime = model.runtime(for: thread.id)
        let project = model.project(thread.projectID)
        let projectName = project?.name ?? (thread.affiliation == .standalone ? Chrome.localized("Task") : nil)
        let workingDirectory = (try? model.executionDirectory(for: thread)).flatMap { $0.isEmpty ? nil : $0 }

        ThreadTimeline(
            runtime: runtime,
            scrollChrome: scrollChrome,
            scrollState: scrollState,
            projectName: projectName,
            workingDirectory: workingDirectory,
            supportsRewind: false,
            columnHeight: 0,
            showsMinimap: false,
            usesTimelineTopFade: false
        )
        .equatable()
        .mask {
            FloatingOrbPodTopFadeMask(model: scrollChrome)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ComposerArea(
                runtime: runtime,
                workingDirectory: workingDirectory,
                compactModelChip: true,
                takesFocusOnAppear: controller.shouldFocusComposerOnOpen,
                showsChanges: false
            )
            .overlay(alignment: .top) {
                JumpToLatestButton(scrollState: scrollState)
            }
        }
    }
}

/// Scroll-gated 12 pt top edge fade for the floating pod timeline. Observes `ChromeScrollModel`
/// in isolation so scrolling never re-evaluates `FloatingOrbBoundThreadBody`, keeping unscrolled
/// pods completely opaque while softening only the top 12 pt seam under `FloatingOrbPodHeader`.
private struct FloatingOrbPodTopFadeMask: View {
    let model: ChromeScrollModel

    private static let fadeHeight: CGFloat = 12

    var body: some View {
        let progress = Double(model.progress)
        VStack(spacing: 0) {
            ZStack {
                Self.fade
                Color.black.opacity(1 - progress)
            }
            .frame(height: Self.fadeHeight)
            Color.black
        }
    }

    private static var fade: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .black.opacity(0.60), location: 0.45),
                .init(color: .black, location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

private struct FloatingOrbEmptyPodBody: View {
    @Bindable var controller: FloatingOrbController
    let model: AppModel

    @State private var composerController = ComposerController()
    @State private var textHeight: CGFloat = 24

    private static let minEditorHeight: CGFloat = 24
    private static let maxEditorHeight: CGFloat = 120

    private var canSend: Bool {
        !controller.emptyDraftAttachments.isEmpty
            || controller.emptyDraftCommand != nil
            || controller.emptyDraftText.contains { !$0.isWhitespace }
    }

    var body: some View {
        let preview = model.newThreadPreview()
        let workingDirectory = model.project(preview.projectID)?.path
        let editorHeight = min(max(textHeight, Self.minEditorHeight), Self.maxEditorHeight)

        VStack(spacing: 0) {
            Spacer(minLength: 16)

            VStack(spacing: 12) {
                FloatingOrbView(state: .idle, diameter: 40, isPaused: true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                Text(verbatim: Chrome.localized("Start a new chat"))
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .padding(.horizontal, 24)

            Spacer(minLength: 16)

            HStack(alignment: .bottom, spacing: 8) {
                ComposerTextView(
                    text: $controller.emptyDraftText,
                    height: $textHeight,
                    placeholder: Chrome.localized("Ask anything, or pick up where you left off…"),
                    controller: composerController,
                    onKey: handleKey,
                    onAttach: { controller.attachToEmptyDraft($0) },
                    onCursorChange: { _ in },
                    takesFocusOnAppear: controller.shouldFocusComposerOnOpen,
                    mentionRoot: workingDirectory,
                    resolveThreadTitle: { id in model.thread(id)?.displayTitle }
                )
                .frame(height: editorHeight)
                .transaction { $0.animation = nil }
                .frame(height: editorHeight, alignment: .top)
                .clipped()

                Button {
                    composerController.commitPendingText()
                    guard canSend else { return }
                    controller.sendFromEmptyState()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(Chrome.iconFont.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Chrome.accent, in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.4)
                .accessibilityLabel(Text("Send"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .modifier(ComposerSurface())
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }

    private func handleKey(_ key: ComposerKey) -> Bool {
        switch key {
        case .submit:
            composerController.commitPendingText()
            guard canSend else { return true }
            controller.sendFromEmptyState()
            return true
        case .escape:
            controller.collapsePod(force: true)
            return true
        case .up, .down, .tab, .right, .steer, .deleteAtStart:
            return false
        }
    }
}
