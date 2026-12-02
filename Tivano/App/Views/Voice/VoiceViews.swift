import AppKit
import SwiftUI

// Voice agent mode's chrome: the composer button and orb, and the full-window stage.
// A call follows no chat selection, so the stage lives above the conversation column:
// the user moves between threads while the orchestrator listens.
//
// Ported from Zeron (https://github.com/zeronsh/zeron, MIT), `crates/ui/src/shell/voice_stage.rs`:
// adapted to Tivano's type scale and floating glass. See THIRD_PARTY_NOTICES.md.

enum VoiceStageMetrics {
    struct StageLayout: Equatable, Sendable {
        let orbScale: CGFloat
        let orbBox: CGFloat
        let captionWidth: CGFloat
        let captionHeight: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
    }

    /// The stage paints the hero orb magnified to fill the canvas.
    static let orbScale: CGFloat = 2.25
    /// Stage orb footprint, including breathing room around the artwork.
    static let orbBox: CGFloat = 128 * orbScale + 112
    /// Call-bar geometry: round controls inside a floating pill.
    static let barControl: CGFloat = 44
    static let barPadding: CGFloat = 8
    /// Ease-out-expo in over 460 ms, a plain ease out over 220 ms.
    static let enter = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.46)
    static let exit = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.22)

    static func layout(for stageSize: CGSize) -> StageLayout {
        let topInset: CGFloat = 52
        let bottomInset: CGFloat = 112
        let statusAllowance: CGFloat = 36
        let usableHeight = max(320, stageSize.height - topInset - bottomInset)
        let captionHeight = min(204, max(80, (80 + (usableHeight - 396) * 0.26).rounded()))
        let remainingOrb = usableHeight - statusAllowance - captionHeight
        let orbBox = min(Self.orbBox, max(240, remainingOrb))
        let orbScale = min(Self.orbScale, max(1.5, (orbBox - 64) / 128))
        let captionWidth = min(660, max(320, stageSize.width - 96))
        return StageLayout(
            orbScale: orbScale,
            orbBox: orbBox,
            captionWidth: captionWidth,
            captionHeight: captionHeight,
            topInset: topInset,
            bottomInset: bottomInset
        )
    }

    static func normalizedCaption(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct VoiceFailureCard: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.ui(size: 12, weight: .semibold))
                .foregroundStyle(Chrome.warning)
                .padding(.top, 1)
            Text(verbatim: Chrome.localized(text))
                .font(.ui(size: 12))
                .foregroundStyle(Chrome.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText.opacity(0.45))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss"))
        }
        .padding(12)
        .frame(width: 232)
    }
}

// MARK: - Composer orb

/// The live orb above the call chat's composer. Every other chat keeps its plain
/// composer; pressing the orb returns to the stage.
struct VoiceComposerOrb: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatColumnVisibility) private var columnVisibility
    let threadID: UUID

    var body: some View {
        let voice = model.voice!
        if voice.isLive, voice.threadID == threadID {
            Button { voice.setStageOpen(true) } label: {
                ThinkingOrb(state: voice.orbState, size: .avatar, microphone: voice.microphone, speaker: voice.speaker, reducedMotion: reduceMotion, paused: !columnVisibility.isShown)
                    .padding(4)
                    .floatingGlass(Circle(), isInteractive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open voice"))
            .help("Open voice")
            .padding(.bottom, 4)
            .transition(.opacity)
        }
    }
}

// MARK: - Composer button

/// A Codex chat's live-voice button, a waveform rather than a dictation mic: starts a
/// call on this chat, keeping its history and session, and while that call is live
/// raises its stage. A call elsewhere disables it.
struct VoiceComposerButton: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread

    var body: some View {
        let voice = model.voice!
        if thread.provider == .codex, !thread.isHydraHead, !thread.isArchived, voice.isOffered {
            let liveHere = voice.isLive && voice.threadID == thread.id
            let liveElsewhere = voice.isLive && !liveHere
            let help = voice.isLive && voice.threadID == nil ? voice.statusText : liveHere ? "Open voice" : liveElsewhere ? "Voice is live in another chat" : "Start voice in this chat"
            HStack(spacing: 6) {
                Button {
                    if liveHere { voice.setStageOpen(true) } else { voice.start(in: thread.id) }
                } label: {
                    Image(systemName: "waveform")
                        .font(Chrome.iconFont)
                }
                .buttonStyle(.iconChip(active: liveHere))
                .focusable(false)
                .disabled(liveElsewhere)
                .help(Text(verbatim: Chrome.localized(help)))
                .accessibilityLabel(Text(verbatim: Chrome.localized(help)))
                if let failure = voice.failureText {
                    InfoHoverButton(help: failure, width: 232) {
                        VoiceFailureCard(text: failure) { voice.dismissReason() }
                    }
                }
            }
        }
    }
}

// MARK: - Stage

/// The full-window stage over the chat area: the call's orb, its live caption and the
/// call controls. Escape returns to the chats without ending the call; M mutes.
struct VoiceStage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How far the stage has arrived: 0 hidden, 1 fully covering the chat.
    let reveal: CGFloat
    @FocusState private var focused: Bool

    var body: some View {
        let voice = model.voice!
        GeometryReader { proxy in
            let layout = VoiceStageMetrics.layout(for: proxy.size)
            ZStack {
                VStack(spacing: 0) {
                    ThinkingOrb(
                        state: voice.orbState,
                        size: .hero,
                        scale: layout.orbScale,
                        microphone: voice.microphone,
                        speaker: voice.speaker,
                        reducedMotion: reduceMotion,
                        paused: !voice.stageOpen || SettingsNavigation.shared.isPresented
                    )
                    // The orb blooms out of the sidebar as the stage arrives.
                    .scaleEffect(0.82 + 0.18 * reveal)
                    .frame(width: layout.orbBox, height: layout.orbBox)
                    Text(verbatim: Chrome.localized(voice.statusText))
                        .font(.ui(size: 12))
                        .foregroundStyle(Chrome.secondaryText)
                        .padding(.bottom, 8)
                        .accessibilityAddTraits(.updatesFrequently)
                    VoiceCaptionView(
                        turnID: voice.caption.turnID,
                        text: voice.caption.text,
                        width: layout.captionWidth,
                        height: layout.captionHeight
                    )
                    .padding(.top, 10)
                }
                .offset(y: 18 * (1 - reveal))
                .padding(.top, layout.topInset)
                .padding(.bottom, layout.bottomInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VoiceCallBar()
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 32 - 16 * (1 - reveal))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The stage covers the chat's titlebar: its top band still drags the window.
        .overlay(alignment: .top) { WindowDragArea().frame(height: 52) }
        .opacity(reveal)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.escape) {
            guard voice.stageOpen, !SettingsNavigation.shared.isPresented else { return .ignored }
            voice.setStageOpen(false)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "mM"), phases: .down) { press in
            guard voice.stageOpen, !SettingsNavigation.shared.isPresented,
                  press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
            voice.toggleMute()
            return .handled
        }
    }
}

/// The newest speaker turn as a scrollable multi-line teleprompter that tracks
/// new text smoothly while letting the user scroll back manually.
private struct VoiceCaptionView: View {
    let turnID: Int
    let text: String
    let width: CGFloat
    let height: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pinnedToBottom = true
    @State private var userInteracting = false
    @State private var scrolledFromTop = false
    @State private var hasHiddenTail = false

    private static let bottomAnchorID = "voice-caption-bottom"

    private struct ScrollSnapshot: Equatable {
        var offsetY: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat

        var maxOffsetY: CGFloat { max(0, contentHeight - containerHeight) }
        var distanceFromBottom: CGFloat { max(0, maxOffsetY - offsetY) }
    }

    var body: some View {
        let caption = VoiceStageMetrics.normalizedCaption(text)
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Text(verbatim: caption)
                        .font(.ui(size: 14))
                        .lineSpacing(6)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                    Color.clear
                        .frame(height: 2)
                        .id(Self.bottomAnchorID)
                }
            }
            .scrollIndicators(.never)
            .onScrollPhaseChange { _, newPhase in
                userInteracting = newPhase == .tracking || newPhase == .interacting || newPhase == .decelerating
            }
            .onScrollGeometryChange(for: ScrollSnapshot.self) { geo in
                ScrollSnapshot(
                    offsetY: geo.contentOffset.y.rounded(),
                    contentHeight: geo.contentSize.height.rounded(),
                    containerHeight: geo.containerSize.height.rounded()
                )
            } action: { old, next in
                if next.maxOffsetY <= 1 {
                    pinnedToBottom = true
                } else if (next.offsetY < old.offsetY - 1 || userInteracting) && next.distanceFromBottom > 18 {
                    pinnedToBottom = false
                } else if !pinnedToBottom && next.distanceFromBottom <= 18 {
                    pinnedToBottom = true
                }

                let top = next.offsetY > 2
                if scrolledFromTop != top { scrolledFromTop = top }
                let tail = next.distanceFromBottom > 4
                if hasHiddenTail != tail { hasHiddenTail = tail }

                if pinnedToBottom && !userInteracting && next.maxOffsetY > 1 {
                    if old.containerHeight == 0 || next.containerHeight != old.containerHeight || next.contentHeight < old.contentHeight {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    } else if next.contentHeight > old.contentHeight {
                        if reduceMotion {
                            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                        } else {
                            withAnimation(.easeOut(duration: 0.22)) {
                                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .onChange(of: turnID) { _, _ in
                pinnedToBottom = true
                userInteracting = false
                scrolledFromTop = false
                hasHiddenTail = false
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
        .onChange(of: caption.isEmpty) { _, isEmpty in
            guard isEmpty else { return }
            pinnedToBottom = true
            userInteracting = false
            scrolledFromTop = false
            hasHiddenTail = false
        }
        .frame(width: width, height: height, alignment: .top)
        .mask { edgeMask }
        .clipped()
    }

    private var edgeMask: LinearGradient {
        let fade = height > 0 ? min(0.45, 16 / height) : 0
        var stops: [Gradient.Stop] = []
        if scrolledFromTop && fade > 0 {
            stops.append(.init(color: .clear, location: 0))
            stops.append(.init(color: .black, location: fade))
        } else {
            stops.append(.init(color: .black, location: 0))
        }
        if hasHiddenTail && fade > 0 {
            stops.append(.init(color: .black, location: 1 - fade))
            stops.append(.init(color: .clear, location: 1))
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// Video-call style bar: session time, the call controls grouped around a red hang-up,
/// and the way back to the chats.
private struct VoiceCallBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let voice = model.voice!
        let paused = !voice.stageOpen || SettingsNavigation.shared.isPresented || !FrontMonitor.shared.isVisible
        let awaiting = voice.work == .awaitingInput
        let muted = voice.muted
        let liveTone: Color = voice.phase != .active || muted ? Chrome.primaryText.opacity(0.35) : (awaiting ? Chrome.warning : Chrome.success)
        HStack(spacing: 6) {
            // Session clock, like a meeting's running time.
            HStack(spacing: 8) {
                Circle().fill(liveTone).frame(width: 7, height: 7)
                if paused {
                    elapsedTime(at: .now)
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        elapsedTime(at: context.date)
                    }
                }
                Text(verbatim: voice.hostName == "This Mac" ? Chrome.localized("This Mac") : voice.hostName)
                    .font(.ui(size: 12))
                    .foregroundStyle(Chrome.primaryText.opacity(0.45))
                    .lineLimit(1)
            }
            .padding(.leading, 10)
            .padding(.trailing, 6)

            divider

            // Microphone: inverted plate while muted.
            VoiceRoundControl(active: muted, help: muted ? "Unmute · M" : "Mute · M", action: voice.toggleMute) {
                Image(systemName: muted ? "mic.slash" : "mic")
            }
            .disabled(voice.phase != .active)

            if voice.threadID != nil {
                VoiceRoundControl(active: false, help: awaiting ? "Codex is asking you something" : "Transcript", action: voice.openTranscript) {
                    Image(systemName: "bubble.left")
                        .foregroundStyle(awaiting ? Chrome.warning : Chrome.primaryText)
                }
                .overlay(alignment: .topTrailing) {
                    if awaiting {
                        Circle()
                            .fill(Chrome.warning)
                            .frame(width: 8, height: 8)
                            .padding(9)
                    }
                }
            }

            // The hang-up: the one saturated control, wide enough to never be mistaken
            // for its neighbours.
            VoiceEndButton(action: voice.end)

            divider

            VoiceRoundControl(active: false, help: "Back to chats · Esc", action: { voice.setStageOpen(false) }) {
                Image(systemName: "chevron.down")
                    .foregroundStyle(Chrome.secondaryText)
            }
        }
        .padding(VoiceStageMetrics.barPadding)
        .floatingGlass(Capsule(style: .continuous))
    }

    private func elapsedTime(at date: Date) -> some View {
        Text(verbatim: model.voice!.activeSince.map { VoiceCatalog.formatElapsed(max(0, Int(date.timeIntervalSince($0)))) } ?? "–:––")
            .font(.ui(size: 13, design: .monospaced))
            .foregroundStyle(Chrome.secondaryText)
            .frame(minWidth: 40, alignment: .leading)
    }

    private var divider: some View {
        Rectangle()
            .fill(Chrome.primaryText.opacity(0.12))
            .frame(width: 1, height: 24)
            .padding(.horizontal, 4)
    }
}

/// A round call-bar control; `active` inverts it onto the solid plate.
private struct VoiceRoundControl<Label: View>: View {
    let active: Bool
    let help: String
    let action: () -> Void
    @ViewBuilder var label: Label
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            label
                .font(.ui(size: 17, weight: .regular))
                .foregroundStyle(active ? Color(nsColor: .windowBackgroundColor) : Chrome.primaryText)
                .frame(width: VoiceStageMetrics.barControl, height: VoiceStageMetrics.barControl)
                .background(Circle().fill(active ? Chrome.primaryText : Chrome.primaryText.opacity(hovered ? 0.12 : 0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Chrome.hover, value: hovered)
        .accessibilityLabel(Text(verbatim: Chrome.localized(help)))
        .help(Chrome.localized(help))
    }
}

private struct VoiceEndButton: View {
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "phone.down.fill")
                    .font(.ui(size: 15, weight: .regular))
                Text("End")
                    .font(.ui(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: VoiceStageMetrics.barControl)
            .background(Capsule(style: .continuous).fill(Chrome.danger))
            .overlay { Capsule(style: .continuous).fill(Color.black.opacity(hovered ? 0.14 : 0)) }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Chrome.hover, value: hovered)
        .help("End voice")
    }
}
