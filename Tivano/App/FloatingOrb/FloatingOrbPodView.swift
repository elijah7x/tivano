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
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let activeThread = controller.activeThreadID.flatMap { model.thread($0) }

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
        .environment(\.isOnGlassPanel, true)
        .floatingGlass(shape)
        .floatingGlassContainer()
        .padding(Self.outerShadowPadding)
    }
}

private struct FloatingOrbPodHeader: View {
    let controller: FloatingOrbController
    let thread: ChatThread?

    @State private var showsSwitchPopover = false

    var body: some View {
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
                if controller.quickSwitchItems.count >= 2 {
                    Button {
                        showsSwitchPopover.toggle()
                    } label: {
                        Image.themed("arrow.left.arrow.right")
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
                        PopoverMenu(scrolls: false) {
                            ForEach(controller.quickSwitchItems.prefix(2)) { item in
                                PopoverItem(
                                    item.title,
                                    detail: item.statusLabel,
                                    isChecked: item.id == thread?.id,
                                    localizesTitle: false
                                ) {
                                    controller.selectThread(item.id)
                                }
                            }
                        }
                    }
                }

                ChromeIconButton(symbol: "plus.bubble", help: "New chat") {
                    controller.startNewThread()
                }

                ChromeIconButton(
                    symbol: controller.isPodPinned ? "pin.fill" : "pin",
                    isActive: controller.isPodPinned,
                    help: controller.isPodPinned ? "Unpin open" : "Pin open"
                ) {
                    controller.togglePin()
                }

                ChromeIconButton(
                    symbol: "arrow.up.left.and.arrow.down.right",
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
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Chrome.overlay(0.06))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Chrome.overlay(0.09), lineWidth: 1)
                    }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
    }

    private func handleKey(_ key: ComposerKey) -> Bool {
        switch key {
        case .submit:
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
