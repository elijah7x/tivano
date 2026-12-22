import AppKit
import SwiftUI

/// The lead's team as a floating glass panel, in the same spot and size as the helper
/// panel: the head on stage in the middle, its conversation live as it works, and a strip
/// along the top that is the handle. The strip's left end counts the heads and opens
/// them in a popover, where any head can take the stage or be stopped; its right end
/// pops the head on stage out into a second panel of its own, and dismisses the panel. A Tivano-run head
/// keeps its own chat box at the bottom, so it can be steered or answered; a native head
/// shows what it is up to instead.
///
/// Popped out, the panel holds one head: no count at the left, and its right end puts the
/// head back in the team panel.
struct HydraPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowLiveResize.self) private var liveResize
    @Environment(\.chatColumnVisibility) private var columnVisibility
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.solidSurfaces) private var solid
    let runtime: ThreadRuntime
    let heads: [ChatThread]
    let size: CGSize
    let workingDirectory: String?
    let projectName: String?
    /// A second panel holding one head popped out of the team panel.
    var isPoppedOut = false
    /// The pointer's travel since the handle was grabbed.
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void
    /// Pops the head on stage out into its own panel; nil where it cannot go anywhere.
    var popOut: ((UUID) -> Void)? = nil
    var canPopOut = true
    /// Dismisses the panel; for a popped-out one, puts its head back in the team panel.
    let dismiss: () -> Void

    static let cornerRadius: CGFloat = 22
    /// The strip along the top, an overlay over the content: what sits under it in
    /// progress mode leaves it room (see `HydraHeadProgress`). The helper panel's handle
    /// is the same height.
    static let stripHeight: CGFloat = Chrome.chromeTopPadding + Chrome.capsuleHeight + 6
    /// How long a head that just finished keeps the stage: its wave crosses the panel
    /// and settles before the next head takes over or the panel goes. The model holds a
    /// finished head in the panel this long before clearing it (see `finishHydraHead`).
    static let finishHold: TimeInterval = 2.0

    /// A head that finished while on stage holds it for `finishHold`.
    @State private var hold: StageHold?

    private var wantedHead: ChatThread? {
        if isPoppedOut {
            return heads.first
        }
        if let picked = heads.first(where: { (head: ChatThread) -> Bool in head.id == runtime.hydraSelectedHeadID }) {
            return picked
        }
        if let running = heads.last(where: { (head: ChatThread) -> Bool in head.hydra?.status == .running }) {
            return running
        }
        return heads.last
    }

    private var heldHead: ChatThread? {
        guard let hold else { return nil }
        return heads.first { (head: ChatThread) -> Bool in head.id == hold.id }
    }

    var body: some View {
        // The head on stage: the one picked, else the newest still working, else the newest.
        // A popped-out panel holds one head, and that one is on stage. A head that has just
        // finished on stage keeps it while its wave plays, whatever else is at work.
        let selected: ChatThread? = heldHead ?? wantedHead
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let stageMark = StageMark(id: selected?.id, status: selected?.hydra?.status)
        ZStack {
            if let selected {
                HydraHeadTranscript(
                    head: selected,
                    height: size.height,
                    workingDirectory: workingDirectory,
                    projectName: projectName,
                    onDrag: onDrag,
                    onDragEnd: onDragEnd
                )
            }
        }
        .overlay {
            finishSweepOverlay(shape: shape)
        }
        .onChange(of: stageMark) { (old: StageMark, new: StageMark) in
            handleStageChange(old: old, new: new)
        }
        .task(id: hold) {
            await clearHoldAfterDelay()
        }
        .overlay(alignment: .top) {
            strip(selected: selected)
        }
        // What the strip's buttons do, and opening the head's chat, from anywhere on the
        // panel: no control of its own needed.
        .contextMenu {
            if let selected {
                panelMenu(selected)
            }
        }
        .frame(width: size.width, height: size.height)
        // The frame follows the pane every frame of a live resize: the strip's
        // swaps settle after, never during.
        .animation(nil, value: liveResize.isActive)
        .background {
            glassBackground(shape: shape)
        }
        // Glass supplies the edge (as in `WindowBackdrop`): a hairline on top of it
        // read as a second ring around the panel whenever its window was key.
        .clipShape(shape)
        // The scrim sits under the glass and carries the panel's shadow: a plain filled
        // shape, so its shadow is drawn once and kept. A shadow on the whole panel was
        // blurred again with every token the transcript streamed under it.
        .background {
            shadowScrim(shape: shape)
        }
    }

    @ViewBuilder
    private func finishSweepOverlay(shape: RoundedRectangle) -> some View {
        // Done: one wave of the head's colour flows through the whole panel.
        if let hold, let head = heads.first(where: { (candidate: ChatThread) -> Bool in candidate.id == hold.id }) {
            let persona: HydraPersona = head.hydra?.persona ?? HydraRoster.persona(at: 0)
            DotFieldSweep(tint: NSColor(persona.color))
                .clipShape(shape)
                .transition(.opacity)
                .id(hold)
        }
    }

    @ViewBuilder
    private func glassBackground(shape: RoundedRectangle) -> some View {
        // The helper panel's recipe: one glass surface, a scrim for the text over
        // whatever the panel floats above, and the theme's tint.
        let isDark: Bool = colorScheme == .dark
        if let solid {
            shape
                .fill(solid.elevated)
                .overlay { shape.strokeBorder(solid.hairline, lineWidth: 1) }
        } else {
            let tintOpacity: Double = isDark ? 0.22 : 0.16
            shape
                .fill(.clear)
                .chromeGlassEffect(.regular, in: shape)
                .overlay {
                    shape.fill(Chrome.glassTint.opacity(tintOpacity))
                }
        }
    }

    private func shadowScrim(shape: RoundedRectangle) -> some View {
        let isDark: Bool = colorScheme == .dark
        let baseColor: Color = isDark ? Color.black : Color.white
        let scrimOpacity: Double = isDark ? 0.3 : 0.34
        let shadowColor: Color = solid != nil ? Color.black.opacity(0.1) : Color.black.opacity(isDark ? 1.0 : 0.65)
        let shadowRadius: CGFloat = solid != nil ? 18 : 28
        let shadowY: CGFloat = solid != nil ? 6 : 10
        return shape
            .fill(baseColor.opacity(scrimOpacity))
            // A solid theme lifts the panel with a soft shadow rather than the glass's deep one.
            .shadow(color: shadowColor, radius: shadowRadius, y: shadowY)
    }

    private func handleStageChange(old: StageMark, new: StageMark) {
        // The head on stage just finished: it holds the stage for its wave.
        guard columnVisibility.isShown else { return }
        guard let id = new.id, old.id == id, old.status == .running, new.status != .running else { return }
        // Faded in as it is faded out below, so the wave never pops onto the stage.
        withAnimation(Chrome.panelSlide) { hold = StageHold(id: id, startedAt: .now) }
    }

    private func clearHoldAfterDelay() async {
        guard hold != nil else { return }
        guard (try? await Task.sleep(for: .seconds(Self.finishHold))) != nil else { return }
        withAnimation(Chrome.panelSlide) { hold = nil }
    }

    /// The handle across the top: the unified stage capsule at the left, the pop-out
    /// and close buttons at the right, and the room between them drags the panel.
    private func strip(selected: ChatThread?) -> some View {
        let minDragGap: CGFloat = 16
        let showsPopOut = !isPoppedOut && selected != nil && popOut != nil && heads.count > 1
        let rightButtonsWidth: CGFloat = showsPopOut ? (Chrome.capsuleHeight * 2 + 8) : Chrome.capsuleHeight
        let capsuleMaxWidth = min(260, max(120, size.width - 2 * Chrome.chromeHorizontalPadding - rightButtonsWidth - minDragGap))
        return HStack(alignment: .top, spacing: 0) {
            CappedWidthLayout(maxWidth: capsuleMaxWidth) {
                HydraHeadsButton(
                    runtime: runtime,
                    heads: heads,
                    selected: selected,
                    isPoppedOut: isPoppedOut,
                    panelWidth: size.width,
                    onDrag: onDrag,
                    onDragEnd: onDragEnd,
                    dismiss: dismiss
                )
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Chrome.chromeTopPadding)
            .padding(.leading, Chrome.chromeHorizontalPadding)
            .layoutPriority(0)
            // The handle. Invisible, like a window's title bar with no title; the cursor
            // says what it does.
            PanelDragHandle(onDrag: onDrag, onDragEnd: onDragEnd)
                .frame(minWidth: minDragGap, maxWidth: .infinity)
                .frame(height: Self.stripHeight)
                .help(Text(verbatim: Chrome.localized("Drag to move")))
                .accessibilityLabel(Text("Drag to move"))
                .layoutPriority(-1)
            HStack(spacing: 8) {
                if isPoppedOut {
                    ChromeCircleButton(symbol: "arrow.down.left", help: String(format: Chrome.localized("Put %@ back in the team panel"), selected?.hydra?.displayName ?? Chrome.localized("the sub-agent"))) {
                        dismiss()
                    }
                } else {
                    // The head on stage pops out into a second panel, as long as another
                    // head stays behind to keep this one.
                    if let selected, let popOut, heads.count > 1 {
                        let popHelp = canPopOut
                            ? String(format: Chrome.localized("Pop %@ out into its own panel"), selected.hydra?.displayName ?? Chrome.localized("this sub-agent"))
                            : Chrome.localized("Not enough vertical space for another panel")
                        ChromeCircleButton(symbol: "arrow.up.right", help: popHelp) {
                            guard canPopOut else { return }
                            popOut(selected.id)
                        }
                        .disabled(!canPopOut)
                        .opacity(canPopOut ? 1 : 0.38)
                        .transition(.softAppear)
                    }
                    ChromeCircleButton(symbol: "xmark", help: "Dismiss the panel; sub-agents keep working") {
                        dismiss()
                    }
                }
            }
            .padding(.top, Chrome.chromeTopPadding)
            .padding(.trailing, Chrome.chromeHorizontalPadding)
            .fixedSize()
            .layoutPriority(2)
        }
        .animation(liveResize.isActive ? nil : Chrome.panelSlide, value: selected?.id)
        .animation(liveResize.isActive ? nil : Chrome.panelSlide, value: heads.count > 1)
        .pointerStyle(.default)
    }
}

extension HydraPanel {
    /// The panel's menu: open or continue the head, then what the strip's buttons do.
    @ViewBuilder
    fileprivate func panelMenu(_ head: ChatThread) -> some View {
        let name = head.hydra?.displayName ?? Chrome.localized("this sub-agent")
        Button(String(format: Chrome.localized("Open %@'s chat"), name)) {
            model.openThread(head.id)
        }
        if let info = head.hydra, info.kind == .tivano,
           info.status == .failed || info.status == .stopped,
           info.hasOwnCopy, head.worktreePath != nil,
           !model.hydraCopiesReleasing.contains(head.id),
           model.hydraHeadIsInOpenJob(head) {
            Button(Chrome.localized("Continue sub-agent")) {
                model.continueFailedHydraHead(head.id)
            }
        }
        if let info = head.hydra, info.status == .running, info.canStop {
            Button(String(format: Chrome.localized("Stop %@"), name)) {
                model.stopHydraHead(head.id)
            }
        }
        Divider()
        if isPoppedOut {
            Button(String(format: Chrome.localized("Put %@ back in the team panel"), name)) { dismiss() }
        } else {
            if let popOut, heads.count > 1 {
                Button(String(format: Chrome.localized("Pop %@ out into its own panel"), name)) { popOut(head.id) }
                    .disabled(!canPopOut)
            }
            Button(Chrome.localized("Dismiss the panel; sub-agents keep working")) { dismiss() }
        }
    }
}

/// The head holding the stage past its finish, and since when: a new hold for the same
/// head plays its wave again.
private struct StageHold: Hashable {
    let id: UUID
    let startedAt: Date
}

/// What the stage shows, as the key that says a head finished on it.
private struct StageMark: Equatable {
    let id: UUID?
    let status: HydraHeadInfo.Status?
}

/// The unified stage capsule at the strip's left end: shows the head on stage, its model,
/// and the team count. Clicking opens the team popover (or the head's own chat when popped
/// out); pressing and dragging moves the panel.
private struct HydraHeadsButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let runtime: ThreadRuntime
    let heads: [ChatThread]
    let selected: ChatThread?
    let isPoppedOut: Bool
    let panelWidth: CGFloat
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void
    let dismiss: () -> Void

    @State private var isPresented = false
    @State private var isHovering = false

    private func primaryAction() {
        if isPoppedOut {
            if let selected {
                model.openThread(selected.id)
            }
        } else {
            isPresented.toggle()
        }
    }

    private func capsuleLabels(
        info: HydraHeadInfo?,
        badge: HydraPopoverModelBadge?,
        waitingStatus: ThreadActivityStatus?,
        teamLabel: String
    ) -> (tooltip: String, accessibility: String) {
        guard let info, let badge else { return (teamLabel, teamLabel) }
        if isPoppedOut {
            let openTitle = String(format: Chrome.localized("Open %@'s chat"), info.displayName)
            let tooltip = "\(openTitle) · \(badge.name)"
            let accessibility = waitingStatus.map {
                "\(info.displayName), \(badge.name), \(Chrome.localized($0.title)), \(openTitle)"
            } ?? "\(openTitle), \(badge.name)"
            return (tooltip, accessibility)
        }
        let tooltip = "\(info.displayName) · \(badge.name) · \(teamLabel)"
        let accessibility = waitingStatus.map {
            "\(info.displayName), \(badge.name), \(Chrome.localized($0.title)), \(teamLabel)"
        } ?? "\(info.displayName), \(badge.name), \(teamLabel)"
        return (tooltip, accessibility)
    }

    var body: some View {
        let waiting = runtime.chimeraCasting == nil ? runtime.hydraWaitingCount : 0
        let running = heads.count { $0.hydra?.status == .running }
        let showsCount = !isPoppedOut && (heads.count > 1 || waiting > 0)
        let showsCountChip = !isPoppedOut && (showsCount || selected == nil)
        let showsDetails = model.settings.hydraShowsHeadDetails && panelWidth >= 380
        let nameMaxWidth: CGFloat = panelWidth >= 340 ? (showsDetails ? 76 : 88) : 64
        let activeLabel = heads.count == 1 ? Chrome.localized("1 sub-agent") : String(format: Chrome.localized("%d sub-agents"), heads.count)
        let teamLabel = waiting > 0
            ? (waiting == 1 ? String(format: Chrome.localized("%@, 1 waiting"), activeLabel) : String(format: Chrome.localized("%@, %d waiting"), activeLabel, waiting))
            : activeLabel
        let selectedInfo = selected?.hydra
        let selectedWaitingStatus = selected.flatMap { head in
            selectedInfo.flatMap { hydraWaitingStatus($0.status, runtime: model.existingRuntime(for: head.id)) }
        }
        let selectedBadge = selected.map { HydraPopoverModelBadge.resolve(for: $0, registry: model.providers) }
        let labels = capsuleLabels(info: selectedInfo, badge: selectedBadge, waitingStatus: selectedWaitingStatus, teamLabel: teamLabel)

        HStack(spacing: 6) {
            if let selected, let info = selected.hydra {
                let waitingStatus = selectedWaitingStatus
                let badge = selectedBadge ?? HydraPopoverModelBadge.resolve(for: selected, registry: model.providers)
                Group {
                    if let waitingStatus {
                        ThreadStatusMark(status: waitingStatus)
                    } else {
                        HydraGlyph(persona: info.persona, size: 16, isRunning: info.status == .running, status: info.status)
                    }
                }
                .fixedSize()
                .layoutPriority(2)

                CappedWidthLayout(maxWidth: nameMaxWidth) {
                    HydraNameText(
                        persona: info.persona,
                        size: 12.5,
                        weight: .medium,
                        color: Chrome.primaryText.opacity(isHovering || isPresented ? 1 : 0.92)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                .layoutPriority(1)

                HStack(spacing: 4) {
                    ProviderIcon(provider: badge.provider, size: 12)
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize()
                    Text(verbatim: badge.name)
                        .font(.ui(size: 11.5, weight: .regular))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .layoutPriority(0)

                if showsDetails {
                    if let waitingStatus {
                        Text(verbatim: Chrome.localized(waitingStatus.title))
                            .font(.ui(.callout))
                            .foregroundStyle(Chrome.threadStatusColor(waitingStatus, isDark: colorScheme == .dark))
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(1)
                    } else {
                        HydraElapsedTime(startedAt: info.startedAt, finishedAt: info.finishedAt, isRunning: info.status == .running)
                            .lineLimit(1)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
            }

            if showsCountChip {
                let chipFillOpacity: Double = isHovering || isPresented
                    ? (colorScheme == .dark ? 0.11 : 0.085)
                    : (colorScheme == .dark ? 0.10 : 0.075)
                let chipForeground = isHovering || isPresented
                    ? Chrome.primaryText.opacity(0.92)
                    : Chrome.secondaryText
                HStack(spacing: 3.5) {
                    HStack(spacing: 1) {
                        Text(verbatim: "\(heads.count)")
                            .font(.ui(size: 11, weight: .semibold).monospacedDigit())
                        if waiting > 0 {
                            Text(verbatim: "+\(waiting)")
                                .font(.ui(size: 10.5, weight: .medium).monospacedDigit())
                                .opacity(0.85)
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(Chrome.chevronFont)
                }
                .foregroundStyle(chipForeground)
                .padding(.leading, 7.5)
                .padding(.trailing, 6.5)
                .frame(height: 22)
                .background {
                    Capsule(style: .continuous)
                        .fill(Chrome.overlay(chipFillOpacity))
                }
                .padding(.leading, selected == nil ? 0 : 2)
                .fixedSize()
                .layoutPriority(2)
            } else if !isPoppedOut {
                Image(systemName: "chevron.down")
                    .font(Chrome.chevronFont)
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize()
                    .layoutPriority(2)
            }
        }
        .padding(.leading, showsCountChip && selected == nil ? 5 : Chrome.capsuleHorizontalPadding)
        .padding(.trailing, showsCountChip ? 5 : Chrome.capsuleHorizontalPadding)
        .frame(height: Chrome.capsuleContentHeight)
        .padding(.vertical, Chrome.capsuleVerticalPadding)
        .background {
            Capsule(style: .continuous)
                .fill(Chrome.overlay(isHovering || isPresented ? 0.08 : 0))
        }
        .contentShape(Capsule(style: .continuous))
        .chromeGlassCapsule()
        .animation(Chrome.hover, value: isHovering)
        .pointerStyle(.default)
        .overlay {
            PanelDragHandle(onDrag: onDrag, onDragEnd: onDragEnd, cursor: .pointingHand, onClick: primaryAction)
                .onHover { isHovering = $0 }
                .help(Text(verbatim: labels.tooltip))
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(Text(verbatim: labels.accessibility))
                .accessibilityAction { primaryAction() }
        }
        .anchoredPopover(isPresented: $isPresented, arrowEdge: .bottom, sizing: .tracksContent) {
            PopoverMenu {
                let header = running == 0 ? Chrome.localized("Sub-agents") : (running == 1 ? Chrome.localized("1 sub-agent working") : String(format: Chrome.localized("%d sub-agents working"), running))
                PopoverSectionHeader(waiting > 0 ? (waiting == 1 ? String(format: Chrome.localized("%@, 1 waiting"), header) : String(format: Chrome.localized("%@, %d waiting"), header, waiting)) : header)
                ForEach(heads) { head in
                    HydraHeadRow(
                        head: head,
                        isOnStage: head.id == selected?.id,
                        select: {
                            model.markRead(head.id, revision: head.unreadRevision)
                            runtime.hydraSelectedHeadID = head.id
                            isPresented = false
                        },
                        openChat: {
                            model.openThread(head.id)
                            isPresented = false
                        }
                    )
                }
                if running > 1 || heads.contains(where: { $0.hydra?.isFinished == true }) {
                    PopoverDivider()
                }
                if running > 1 {
                    PopoverItem("Stop all sub-agents", symbol: "stop.circle") {
                        model.stopAllHydraHeads(of: runtime.threadID)
                        isPresented = false
                    }
                }
                if heads.contains(where: { $0.hydra?.isFinished == true }) {
                    PopoverItem("Clear finished sub-agents", symbol: "checkmark.circle") {
                        withAnimation(Chrome.panelSlide) {
                            model.clearFinishedHydraHeads(of: runtime.threadID)
                        }
                    }
                }
            }
        }
    }
}

/// One head in the popover: its glyph (wearing its outcome once it is done), its name and
/// task, what it is doing, an open-chat action, and a stop button while it works. The head
/// on stage sits on a tinted row.
private struct HydraHeadRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let head: ChatThread
    let isOnStage: Bool
    let select: () -> Void
    let openChat: () -> Void

    @State private var isHovering = false
    @State private var isOpenChatHovering = false

    var body: some View {
        if let stored = head.hydra {
            // A running head's note and counts live on its runtime, off the thread
            // record; this row is the one view that follows them.
            let info = HydraLiveInfo.shown(stored, model.existingRuntime(for: head.id))
            let waiting = hydraWaitingStatus(info.status, runtime: model.existingRuntime(for: head.id))
            let badge = HydraPopoverModelBadge.resolve(for: head, registry: model.providers)
            let statusLabel = waiting.map { Chrome.localized($0.title) } ?? HydraStatusText.short(info)
            let taskLabel = info.task.isEmpty ? Chrome.localized("Waiting for a task") : info.task
            let openChatLabel = String(format: Chrome.localized("Open %@'s chat"), info.displayName)
            HStack(spacing: 6) {
                Button(action: select) {
                    HStack(spacing: 10) {
                        if let waiting {
                            ThreadStatusMark(status: waiting)
                                .frame(width: 22, height: 22)
                        } else {
                            HydraGlyph(persona: info.persona, size: 22, isRunning: info.status == .running, status: info.status)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .center, spacing: 8) {
                                HydraNameText(persona: info.persona, size: 13, weight: .medium, color: Chrome.primaryText)
                                    .fixedSize()
                                HydraPopoverModelTag(badge: badge)
                                if let waiting {
                                    Text(verbatim: Chrome.localized(waiting.title))
                                        .font(.ui(.subheadline))
                                        .foregroundStyle(Chrome.threadStatusColor(waiting, isDark: colorScheme == .dark))
                                        .lineLimit(1)
                                        .fixedSize()
                                } else if info.status != .running {
                                    Text(verbatim: HydraStatusText.short(info))
                                        .font(.ui(.subheadline))
                                        .foregroundStyle(info.status == .failed ? Chrome.danger : Chrome.secondaryText)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                            Text(verbatim: taskLabel)
                                .font(.ui(.callout))
                                .foregroundStyle(Chrome.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: String(format: Chrome.localized(isOnStage ? "%@, %@, %@, on stage" : "%@, %@, %@"), "\(info.displayName), \(badge.name)", statusLabel, taskLabel)))

                Button(action: openChat) {
                    Image(systemName: "arrow.up.forward.square")
                        .font(Chrome.iconFont)
                        .foregroundStyle(isOpenChatHovering ? Chrome.primaryText : Chrome.secondaryText)
                        .frame(width: 26, height: 26)
                        .background {
                            Circle()
                                .fill(Chrome.overlay(isOpenChatHovering ? 0.12 : 0))
                        }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .opacity(isHovering || isOpenChatHovering || isOnStage ? 1 : 0.45)
                .onHover { hovering in
                    withAnimation(Chrome.hover) { isOpenChatHovering = hovering }
                }
                .help(Text(verbatim: openChatLabel))
                .accessibilityLabel(Text(verbatim: openChatLabel))

                if info.status == .running, info.canStop {
                    HydraStopButton(name: info.displayName) {
                        model.stopHydraHead(head.id)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOnStage ? Chrome.overlay(0.14) : (isHovering ? Chrome.overlay(0.08) : Color.clear))
            }
            .onHover { hovering in
                withAnimation(Chrome.hover) { isHovering = hovering }
            }
        }
    }
}

@MainActor
func hydraWaitingStatus(_ status: HydraHeadInfo.Status, runtime: ThreadRuntime?) -> ThreadActivityStatus? {
    guard status == .running, let runtime else { return nil }
    if !runtime.approvals.isEmpty { return .approval }
    if !runtime.questions.isEmpty { return .question }
    return nil
}

/// The stop button beside a working head: the same tinted circle with the white stop
/// mark the composer shows while a turn runs.
private struct HydraStopButton: View {
    let name: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "stop.fill")
                .font(Chrome.iconFont)
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.tint, in: .circle)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: String(format: Chrome.localized("Stop %@"), name)))
        .accessibilityLabel(Text(verbatim: String(format: Chrome.localized("Stop %@"), name)))
    }
}

/// A head's conversation, live as it works, with what it can be told below.
private struct HydraHeadTranscript: View {
    @Environment(AppModel.self) private var model
    let head: ChatThread
    let height: CGFloat
    let workingDirectory: String?
    let projectName: String?
    /// The panel's move, for the stage: in progress mode it has nothing to click.
    let onDrag: (CGSize) -> Void
    let onDragEnd: () -> Void

    @State private var scrollChrome = ChromeScrollModel()
    @State private var scrollState = TimelineScrollState()

    private func resolvedDirectory() -> String? {
        guard let path = try? model.executionDirectory(for: head), !path.isEmpty else { return nil }
        return path
    }

    var body: some View {
        let runtime: ThreadRuntime = model.runtime(for: head.id)
        let project: Project? = model.project(head.projectID)
        let directory: String? = resolvedDirectory()
        Group {
            stageContent(runtime: runtime, project: project, directory: directory)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            footerInset(runtime: runtime, directory: directory)
        }
        .chromeEdgeFade(scrollChrome)
        .onChange(of: head.id) { (oldID: UUID, newID: UUID) in
            handleHeadChange(oldID: oldID, newID: newID)
        }
    }

    @ViewBuilder
    private func stageContent(runtime: ThreadRuntime, project: Project?, directory: String?) -> some View {
        if model.settings.hydraShowsHeadDetails {
            let resolvedProjectName: String? = project?.name ?? (head.affiliation == .standalone ? Chrome.localized("Task") : nil)
            HydraHeadTimelineStage(
                runtime: runtime,
                scrollChrome: scrollChrome,
                scrollState: scrollState,
                projectName: resolvedProjectName,
                workingDirectory: directory
            )
            .id(head.id)
        } else {
            // The task and the progress bar stand in for the steps, which the
            // sidebar shows; the chat box below still steers the head.
            // Nothing on the stage answers the pointer, and it is most of the panel:
            // it moves the panel, as the strip does. The full transcript scrolls and
            // selects text instead, so it keeps the pointer.
            HydraHeadProgress(head: head, runtime: runtime)
                .id(head.id)
                .overlay {
                    PanelDragHandle(onDrag: onDrag, onDragEnd: onDragEnd)
                        .help(Text(verbatim: HydraHeadProgress.title(for: head)))
                        .padding(.top, HydraPanel.stripHeight)
                }
        }
    }

    @ViewBuilder
    private func footerInset(runtime: ThreadRuntime, directory: String?) -> some View {
        if head.hydra?.kind == .tivano {
            // A child Tivano runs itself can be steered and answered like any chat.
            ComposerArea(runtime: runtime, workingDirectory: directory, compactModelChip: true, takesFocusOnAppear: false, showsChanges: false)
                .overlay(alignment: .top) {
                    JumpToLatestButton(scrollState: scrollState)
                }
        } else if let stored = head.hydra {
            ThreadDirectoryError(threadID: head.id)
            HydraHeadFooter(info: HydraLiveInfo.shown(stored, runtime))
                .overlay(alignment: .top) {
                    JumpToLatestButton(scrollState: scrollState)
                }
        }
    }

    private func handleHeadChange(oldID: UUID, newID: UUID) {
        if oldID != newID {
            scrollChrome.update(travel: 0)
            scrollState.reset()
        }
    }
}

/// Hosts one head's timeline with its own constant `ChatColumnInitialFrame` object so its
/// 90 ms expansion never touches the lead column's initial-frame state or re-evaluates
/// `HydraHeadTranscript`. Keyed by `.id(head.id)` so switching heads starts fresh.
private struct HydraHeadTimelineStage: View {
    let runtime: ThreadRuntime
    let scrollChrome: ChromeScrollModel
    let scrollState: TimelineScrollState
    let projectName: String?
    let workingDirectory: String?

    @State private var initialFrame = ChatColumnInitialFrame(isActive: true)

    var body: some View {
        ThreadTimeline(
            runtime: runtime,
            scrollChrome: scrollChrome,
            scrollState: scrollState,
            projectName: projectName,
            workingDirectory: workingDirectory,
            supportsRewind: false,
            columnHeight: 0,
            // A panel's transcript needs no rail, and the rail's hover tracking
            // and geometry reader are per-frame work under the pointer.
            showsMinimap: false
        )
        .equatable()
        .environment(\.chatColumnInitialFrame, initialFrame)
        .environment(\.chatColumnInitialPaneHeight, 0)
        .task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            if initialFrame.isActive { initialFrame.isActive = false }
        }
    }
}

/// What a native head is up to, in place of a chat box: its progress note or last tool,
/// its tool count and its time.
private struct HydraHeadFooter: View {
    @Environment(\.colorScheme) private var colorScheme
    let info: HydraHeadInfo

    var body: some View {
        HStack(spacing: 8) {
            if info.status == .running {
                MiniSpinner()
            } else {
                Image(systemName: info.status == .completed ? "checkmark.circle.fill" : (info.status == .failed ? "xmark.circle.fill" : "stop.circle.fill"))
                    .font(.ui(.callout))
                    .foregroundStyle(info.status == .completed ? Chrome.success : (info.status == .failed ? Chrome.danger : Chrome.secondaryText))
            }
            Text(verbatim: HydraStatusText.footer(info))
                .font(.ui(.callout))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if info.toolCalls > 0 {
                Text(verbatim: info.toolCalls == 1 ? Chrome.localized("1 step") : String(format: Chrome.localized("%d steps"), info.toolCalls))
                    .font(.ui(.subheadline).monospacedDigit())
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        // Flat on the panel's glass: a second glass here sampled the same pixels twice.
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Chrome.panelControlFill(isDark: colorScheme == .dark)))
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .pointerStyle(.default)
    }
}

/// A running head's record with the live progress the panel actually prints on top of it.
/// Leaves out the live token total: the panel shows none, and following it would redraw
/// the row and footer on every token the head spends.
@MainActor
enum HydraLiveInfo {
    static func shown(_ stored: HydraHeadInfo, _ runtime: ThreadRuntime?) -> HydraHeadInfo {
        guard stored.status == .running, let runtime else { return stored }
        var info = stored
        if let activity = runtime.hydraActivity { info.activity = activity }
        info.toolCalls = max(info.toolCalls, runtime.hydraToolCalls)
        return info
    }
}

/// The words for a head's state.
enum HydraStatusText {
    static func short(_ status: HydraHeadInfo.Status, stopReason: HydraHeadInfo.StopReason? = nil) -> String {
        switch status {
        case .running: Chrome.localized("working")
        case .completed: Chrome.localized("done")
        case .failed: Chrome.localized("failed")
        case .stopped: Chrome.localized(stoppedWord(stopReason, capitalized: false))
        }
    }

    static func short(_ info: HydraHeadInfo) -> String {
        short(info.status, stopReason: info.stopReason)
    }

    static func long(_ info: HydraHeadInfo) -> String {
        switch info.status {
        case .running:
            return "· " + (info.activity.map { TextCleanup.singleLine($0, limit: 40) } ?? Chrome.localized("working"))
        case .completed:
            return "· " + Chrome.localized("done") + elapsed(info) + steps(info) + (landed(info).map { " · " + $0 } ?? "")
        case .failed:
            return "· " + Chrome.localized("failed")
        case .stopped:
            return "· " + Chrome.localized(stoppedWord(info.stopReason, capitalized: false))
        }
    }

    static func footer(_ info: HydraHeadInfo) -> String {
        switch info.status {
        case .running:
            return info.activity.map { TextCleanup.singleLine($0, limit: 80) } ?? Chrome.localized("Working")
        case .completed:
            return Chrome.localized("Done") + elapsed(info) + steps(info) + (landed(info).map { " · " + $0 } ?? "") + (info.summary.map { " · " + TextCleanup.singleLine($0, limit: 80) } ?? "")
        case .failed:
            return Chrome.localized("Failed") + (info.summary.map { " · " + TextCleanup.singleLine($0, limit: 80) } ?? "")
        case .stopped:
            return Chrome.localized(stoppedWord(info.stopReason, capitalized: true))
        }
    }

    private static func stoppedWord(_ reason: HydraHeadInfo.StopReason?, capitalized: Bool) -> String {
        switch reason {
        case .stalled: capitalized ? "Stalled" : "stalled"
        case .budget: capitalized ? "Out of time" : "out of time"
        case nil: capitalized ? "Stopped" : "stopped"
        }
    }

    /// Where a Tivano-run head's work went, in a few words; nil for a head with no copy
    /// of its own.
    static func landed(_ info: HydraHeadInfo) -> String? {
        guard let landing = info.landing else { return nil }
        if landing.isEmpty { return Chrome.localized("changed nothing") }
        let files = landing.files.count == 1 ? Chrome.localized("1 file") : String(format: Chrome.localized("%d files"), landing.files.count)
        if landing.patchPath != nil { return Chrome.localized("kept as a patch") }
        if landing.error != nil { return Chrome.localized("did not land") }
        if !landing.conflicts.isEmpty {
            return String(format: Chrome.localized("landed %@, %@"), files, landing.conflicts.count == 1 ? Chrome.localized("1 conflict") : String(format: Chrome.localized("%d conflicts"), landing.conflicts.count))
        }
        return String(format: Chrome.localized("landed %@"), files)
    }

    private static func steps(_ info: HydraHeadInfo) -> String {
        guard info.toolCalls > 0 else { return "" }
        return " · " + (info.toolCalls == 1 ? Chrome.localized("1 step") : String(format: Chrome.localized("%d steps"), info.toolCalls))
    }

    private static func elapsed(_ info: HydraHeadInfo) -> String {
        guard let finished = info.finishedAt else { return "" }
        let seconds = Int(finished.timeIntervalSince(info.startedAt))
        guard seconds > 0 else { return "" }
        let duration = AppFormatting.duration(seconds: seconds, allowed: [.seconds, .minutes])
        return " " + String(format: Chrome.localized("in %@"), duration)
    }
}
