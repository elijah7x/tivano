import AppKit
import SwiftUI

struct QuickChatSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        ChromeSection(title: "Quick chat") {
            ChromeCard {
                ChromeRow(title: "Global shortcut", detail: "Opens a quick chat box over any app. Return sends it as a new chat, placed and modelled like any other new chat.") {
                    SettingsSwitch(isOn: $settings.quickChatEnabled)
                        .accessibilityLabel(Text("Global shortcut"))
                }
                ChromeRowDivider()
                ChromeRow(title: "Shortcut", detail: detail, localizesDetail: false) {
                    QuickChatShortcutRecorder(settings: settings)
                        .disabled(!settings.quickChatEnabled)
                        .opacity(settings.quickChatEnabled ? 1 : 0.5)
                }
            }
        }
        .focusEffectDisabled()
    }

    private var detail: String {
        let explanation = Chrome.localized("Opens or hides the quick chat box.")
        if model.settings.quickChatEnabled, GlobalHotKey.shared.lastRegistrationFailed {
            return explanation + " " + Chrome.localized("Another app or macOS is using this shortcut. Choose another.")
        }
        return explanation
    }
}

private struct QuickChatShortcutRecorder: View {
    private static let controlWidth: CGFloat = 176
    private static let controlHeight: CGFloat = 28

    @Bindable var settings: AppSettings

    @State private var session = ShortcutRecordingSession()
    @State private var isPresenting = false

    var body: some View {
        let chord = settings.quickChatChord
        Button {
            isPresenting.toggle()
        } label: {
            Group {
                if let chord {
                    HStack(spacing: 7) {
                        ForEach(Keycap.caps(for: chord)) { cap in
                            Text(verbatim: cap.symbol)
                                .font(.ui(.body, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: chord.description))
                } else {
                    Text("Record shortcut")
                        .font(.ui(.callout, weight: .medium))
                        .lineLimit(1)
                }
            }
            .frame(width: Self.controlWidth, height: Self.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShortcutCombinedControlStyle(isSet: chord != nil, isRecording: isPresenting))
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: chord)
        .popover(isPresented: $isPresenting, arrowEdge: .top) {
            ShortcutRecordingPopoverContent(session: session)
                .presentedChrome()
        }
        .onChange(of: isPresenting) { _, presenting in
            if presenting {
                session.begin(validate: validate, actions: actions(current: chord)) {
                    isPresenting = false
                } onCommit: { captured in
                    settings.quickChatChord = captured
                }
            } else {
                session.cancel()
            }
        }
        .onDisappear { session.cancel() }
    }

    private func validate(_ chord: KeyChord) -> String? {
        if KeyNames.isModifierKey(chord.keyCode) { return "Add a key to the modifiers." }
        if chord.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return "Add ⌘, ⌃ or ⌥ so the shortcut works in every app."
        }
        return nil
    }

    private func actions(current: KeyChord?) -> [ShortcutRecordingAction] {
        [
            ShortcutRecordingAction(id: "clear", title: "Remove shortcut", isDestructive: true) {
                settings.quickChatChord = nil
                isPresenting = false
            },
            ShortcutRecordingAction(id: "reset", title: "Reset to default", isDestructive: false) {
                settings.quickChatChord = AppSettings.defaultQuickChatChord
                isPresenting = false
            }
        ]
    }
}

private struct ShortcutCombinedControlStyle: ButtonStyle {
    let isSet: Bool
    let isRecording: Bool

    func makeBody(configuration: Configuration) -> some View {
        ShortcutCombinedControlContent(configuration: configuration, isSet: isSet, isRecording: isRecording)
    }
}

private struct ShortcutCombinedControlContent: View {
    let configuration: ButtonStyleConfiguration
    let isSet: Bool
    let isRecording: Bool

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    private var fill: Color {
        if isRecording { return Chrome.accent.opacity(configuration.isPressed ? 0.34 : 0.26) }
        if isSet { return Chrome.overlay(configuration.isPressed ? 0.34 : (isHovering ? 0.30 : 0.24)) }
        return Chrome.overlay(configuration.isPressed ? 0.14 : (isHovering ? 0.11 : 0.07))
    }

    private var ink: Color {
        guard isEnabled else { return Chrome.secondaryText.opacity(0.6) }
        return isSet || isRecording ? Chrome.primaryText : Chrome.secondaryText
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .foregroundStyle(ink)
            .background(shape.fill(fill))
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .animation(Chrome.hover, value: isHovering)
            .animation(Chrome.hover, value: isRecording)
            .onHover { if isHovering != $0 { isHovering = $0 } }
    }
}

// MARK: - Keycaps

struct Keycap: Identifiable, Equatable {
    enum Phase: Equatable {
        case pressed
        case ghost
    }

    let id: String
    let symbol: String
    let name: String?
    let phase: Phase

    var isModifier: Bool { name != nil }

    static func modifierCaps(for flags: NSEvent.ModifierFlags, phase: Phase) -> [Keycap] {
        var caps: [Keycap] = []
        if flags.contains(.control) { caps.append(Keycap(id: "control", symbol: "⌃", name: "ctrl", phase: phase)) }
        if flags.contains(.option) { caps.append(Keycap(id: "option", symbol: "⌥", name: "opt", phase: phase)) }
        if flags.contains(.shift) { caps.append(Keycap(id: "shift", symbol: "⇧", name: "shift", phase: phase)) }
        if flags.contains(.command) { caps.append(Keycap(id: "command", symbol: "⌘", name: "cmd", phase: phase)) }
        return caps
    }

    static func keyCap(keyCode: Int, phase: Phase) -> Keycap {
        Keycap(id: "key", symbol: KeyNames.label(for: keyCode), name: nil, phase: phase)
    }

    static func caps(for chord: KeyChord) -> [Keycap] {
        modifierCaps(for: chord.modifierFlags, phase: .pressed) + [keyCap(keyCode: chord.keyCode, phase: .pressed)]
    }

    static let ghostCommand = Keycap(id: "command", symbol: "⌘", name: "cmd", phase: .ghost)
    static let ghostKey = Keycap(id: "key", symbol: "A", name: nil, phase: .ghost)
}

enum KeycapTint: Equatable {
    case neutral
    case rejected
    case accepted

    static let rejectedColor = Color(red: 0.94, green: 0.43, blue: 0.46)
    static let acceptedColor = Color(red: 0.30, green: 0.84, blue: 0.45)
}

/// A dark key whose face sits down when pressed, with a lip that lights in the verdict's colour.
private struct KeycapView: View {
    let cap: Keycap
    let tint: KeycapTint

    private static let height: CGFloat = 44
    private static let modifierWidth: CGFloat = 64
    private static let keyMinWidth: CGFloat = 38
    private static let radius: CGFloat = 8
    private static let keyTravel: CGFloat = 2

    private var isPressed: Bool { cap.phase == .pressed }

    var body: some View {
        label
            .frame(width: cap.isModifier ? Self.modifierWidth : nil, height: Self.height)
            .frame(minWidth: cap.isModifier ? nil : Self.keyMinWidth)
            .background { face }
            .shadow(color: .black.opacity(0.45), radius: 1.5, x: 0, y: 1)
            .opacity(isPressed ? 1 : 0.36)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isPressed)
            .accessibilityLabel(Text(verbatim: cap.name ?? cap.symbol))
    }

    private var face: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        return ZStack {
            shape.fill(Color(white: 0.07))
                .offset(y: Self.keyTravel)
            shape
                .fill(LinearGradient(colors: [Color(white: 0.225), Color(white: 0.155)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [Color.white.opacity(0.09), Color.white.opacity(0)], startPoint: .top, endPoint: .center),
                        lineWidth: 1
                    )
                }
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(lipColor)
                        .frame(height: 1.5)
                        .padding(.horizontal, 7)
                        .padding(.bottom, 2.5)
                }
                .offset(y: isPressed ? Self.keyTravel - 0.5 : 0)
        }
    }

    @ViewBuilder
    private var label: some View {
        if cap.isModifier {
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: cap.symbol)
                    .font(.ui(.callout, weight: .medium))
                Text(verbatim: cap.name ?? "")
                    .font(.ui(.subheadline, weight: .semibold))
            }
            .foregroundStyle(inkColor)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .offset(y: isPressed ? Self.keyTravel - 0.5 : 0)
        } else {
            Text(verbatim: cap.symbol)
                .font(.ui(size: 14, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(inkColor)
                .padding(.horizontal, 10)
                .id(cap.symbol)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .offset(y: isPressed ? Self.keyTravel - 0.5 : 0)
        }
    }

    private var inkColor: Color {
        switch tint {
        case .neutral: Color.white.opacity(0.92)
        case .rejected: KeycapTint.rejectedColor
        case .accepted: KeycapTint.acceptedColor
        }
    }

    private var lipColor: Color {
        guard isPressed else { return Color.white.opacity(0.10) }
        return switch tint {
        case .neutral: Color.white.opacity(0.55)
        case .rejected: KeycapTint.rejectedColor.opacity(0.9)
        case .accepted: KeycapTint.acceptedColor.opacity(0.9)
        }
    }
}

// MARK: - Recording popover

struct ShortcutRecordingAction: Identifiable {
    let id: String
    let title: String
    let isDestructive: Bool
    let perform: () -> Void
}

private struct ShortcutRecordingPopoverContent: View {
    let session: ShortcutRecordingSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(session.caps) { cap in
                    KeycapView(cap: cap, tint: session.tint)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            if let message = session.message {
                Text(verbatim: Chrome.localized(message))
                    .font(.ui(.subheadline, weight: .medium))
                    .foregroundStyle(KeycapTint.rejectedColor)
                    .lineLimit(1)
                    .transition(.opacity)
            }
            if !session.actions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(session.actions) { action in
                        Button(role: action.isDestructive ? .destructive : nil, action: action.perform) {
                            Text(verbatim: Chrome.localized(action.title))
                        }
                        .chromePillButton()
                    }
                }
            }
        }
        .padding(14)
        .fixedSize()
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.8), value: session.caps)
        .animation(.easeOut(duration: 0.14), value: session.tint)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Press keys…"))
    }
}

/// One recording, from the click on the control to the popover folding away. A chord is judged the
/// moment its key goes down and can be replaced while anything is held; it saves once every key is up.
@MainActor
@Observable
final class ShortcutRecordingSession {
    enum Verdict: Equatable {
        case listening
        case rejected
        case accepted
    }

    private(set) var caps: [Keycap] = [Keycap.ghostCommand]
    private(set) var verdict: Verdict = .listening
    private(set) var actions: [ShortcutRecordingAction] = []
    private(set) var message: String?

    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var validate: ((KeyChord) -> String?)?
    @ObservationIgnored private var onClose: (() -> Void)?
    @ObservationIgnored private var onCommit: ((KeyChord) -> Void)?
    @ObservationIgnored private var heldModifiers: NSEvent.ModifierFlags = []
    @ObservationIgnored private var heldKeyCode: Int?
    @ObservationIgnored private var latched: KeyChord?
    @ObservationIgnored private var isFinishing = false
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    @ObservationIgnored private var finishTask: Task<Void, Never>?

    var tint: KeycapTint {
        switch verdict {
        case .listening: .neutral
        case .rejected: .rejected
        case .accepted: .accepted
        }
    }

    func begin(
        validate: @escaping (KeyChord) -> String?,
        actions: [ShortcutRecordingAction],
        onClose: @escaping () -> Void,
        onCommit: @escaping (KeyChord) -> Void
    ) {
        if isActive { close() }
        self.validate = validate
        self.actions = actions
        self.onClose = onClose
        self.onCommit = onCommit
        heldKeyCode = nil
        latched = nil
        isFinishing = false
        verdict = .listening
        message = nil
        heldModifiers = NSEvent.modifierFlags.intersection(KeyChord.allowedModifiers)
        refreshCaps()
        isActive = true

        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.isActive else { return event }
            switch event.type {
            case .flagsChanged: self.handleFlagsChanged(event)
            case .keyDown: self.handleKeyDown(event)
            case .keyUp: self.handleKeyUp(event)
            default: return event
            }
            return nil
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    func cancel() {
        guard isActive else { return }
        close()
    }

    private func close() {
        finishTask?.cancel()
        finishTask = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        isActive = false
        isFinishing = false
        let onClose = self.onClose
        self.onClose = nil
        onClose?()
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(KeyChord.allowedModifiers)
        let added = !flags.subtracting(heldModifiers).isEmpty
        heldModifiers = flags
        guard !isFinishing else { return }
        if added { Haptics.perform(.alignment) }
        if flags.isEmpty, heldKeyCode == nil {
            letGo()
        } else {
            refreshCaps()
        }
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let keyCode = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(KeyChord.allowedModifiers)
        if keyCode == 53, flags.isEmpty {
            cancel()
            return
        }
        guard !isFinishing else { return }
        heldKeyCode = keyCode
        heldModifiers = flags
        judge(KeyChord(keyCode: keyCode, modifiers: flags))
    }

    private func handleKeyUp(_ event: NSEvent) {
        guard heldKeyCode == Int(event.keyCode) else { return }
        heldKeyCode = nil
        guard !isFinishing else { return }
        if heldModifiers.isEmpty {
            letGo()
        } else {
            refreshCaps()
        }
    }

    private func judge(_ chord: KeyChord) {
        latched = chord
        if let refusal = validate?(chord) {
            verdict = .rejected
            message = refusal
            Haptics.perform(.generic)
        } else {
            verdict = .accepted
            message = nil
            Haptics.perform(.levelChange)
        }
        refreshCaps()
    }

    private func letGo() {
        guard let latched else {
            refreshCaps()
            return
        }
        switch verdict {
        case .accepted:
            isFinishing = true
            refreshCaps()
            finishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, self.isActive else { return }
                self.onCommit?(latched)
                self.close()
            }
        case .rejected:
            self.latched = nil
            verdict = .listening
            refreshCaps()
        case .listening:
            refreshCaps()
        }
    }

    private func refreshCaps() {
        let next: [Keycap]
        if let latched, verdict != .listening {
            next = Keycap.caps(for: latched)
        } else {
            let modifiers = Keycap.modifierCaps(for: heldModifiers, phase: .pressed)
            if modifiers.isEmpty {
                next = [Keycap.ghostCommand]
            } else if let heldKeyCode {
                next = modifiers + [Keycap.keyCap(keyCode: heldKeyCode, phase: .pressed)]
            } else {
                next = modifiers + [Keycap.ghostKey]
            }
        }
        if next != caps { caps = next }
    }
}
