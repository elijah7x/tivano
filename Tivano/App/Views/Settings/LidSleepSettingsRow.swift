import SwiftUI

/// High-contrast danger indicator shown when system lid-close sleep is turned off.
/// Uses an outer contrast ring (top bar) or soft danger halo (Settings sidebar) so it
/// stays distinct from `UpdateAvailableDot` even under Creation's Coral Red accent.
struct LidSleepDisabledDot: View {
    var inline = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if inline {
                ZStack {
                    Circle()
                        .fill(Chrome.danger.opacity(0.22))
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(Chrome.danger)
                        .frame(width: 7, height: 7)
                }
            } else {
                let ringColor = colorScheme == .dark ? Color.black.opacity(0.65) : Color.white.opacity(0.92)
                Circle()
                    .fill(Chrome.danger)
                    .frame(width: 9, height: 9)
                    .background {
                        Circle()
                            .stroke(ringColor, lineWidth: 1.5)
                            .frame(width: 10.5, height: 10.5)
                    }
                    .shadow(color: Chrome.danger.opacity(0.32), radius: 2.5)
                    .offset(x: -0.5, y: -0.5)
            }
        }
        .accessibilityLabel(Text("Lid-close sleep is off"))
    }
}

/// Nested row inside ConversationSettingsPage's "Conversation interface" ChromeCard for
/// manually disabling macOS lid-close sleep.
struct LidSleepSettingsRow: View {
    var body: some View {
        let lidSleep = LidSleepController.shared
        let rowTint: Color = lidSleep.isSleepDisabled
            ? Chrome.danger.opacity(0.09)
            : (lidSleep.wasExternallyReset ? Chrome.warning.opacity(0.08) : Color.clear)

        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    if lidSleep.isSleepDisabled {
                        Circle()
                            .fill(Chrome.danger)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: Chrome.localized("Disable sleep on lid close"))
                        .font(.ui(.body))
                        .foregroundStyle(Chrome.primaryText)
                    if lidSleep.isSleepDisabled {
                        activeElapsedLabel(enabledAt: lidSleep.enabledAt)
                    }
                }

                if lidSleep.isSleepDisabled {
                    inlineNotice(
                        text: Chrome.localized("System sleep stays off even if you quit Tivano or restart. Restore before putting your Mac in a bag to avoid heat or battery drain."),
                        barColor: Chrome.danger,
                        textColor: Chrome.primaryText
                    )
                    .padding(.top, 2)
                } else {
                    Text(verbatim: Chrome.localized("Keeps tasks running after closing the lid, even unplugged, with auto screen-off. Needs admin auth."))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    if lidSleep.wasExternallyReset {
                        inlineNotice(
                            text: Chrome.localized("Another app restored normal sleep (for example, a remote desktop agent). Turn this back on if needed."),
                            barColor: Chrome.warning,
                            textColor: Chrome.warning
                        )
                        .padding(.top, 2)
                    }
                }

                if let error = lidSleep.lastError, !error.isEmpty {
                    Text(verbatim: String(format: Chrome.localized("Couldn't change sleep settings: %@"), error))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actionControl(lidSleep: lidSleep)
        }
        .padding(.leading, 16)
        .padding(.trailing, Chrome.rowControlTrailingPadding)
        .padding(.vertical, 11)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: Chrome.cardCornerRadius,
                bottomTrailingRadius: Chrome.cardCornerRadius,
                topTrailingRadius: 0,
                style: .continuous
            )
            .fill(rowTint)
        )
    }

    private func inlineNotice(text: String, barColor: Color, textColor: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                .fill(barColor)
                .frame(width: 2.5)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(.ui(.subheadline))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func activeElapsedLabel(enabledAt: Date?) -> some View {
        if let enabledAt {
            if FrontMonitor.shared.isVisible {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    elapsedText(since: enabledAt, at: context.date)
                }
            } else {
                elapsedText(since: enabledAt, at: .now)
            }
        } else {
            elapsedText(Chrome.localized("Active"))
        }
    }

    private func elapsedText(since enabledAt: Date, at now: Date) -> some View {
        let minutes = Int(max(0, now.timeIntervalSince(enabledAt)) / 60)
        let label = minutes >= 1
            ? String(format: Chrome.localized("Active · %lldm"), Int64(minutes))
            : Chrome.localized("Active")
        return elapsedText(label)
    }

    private func elapsedText(_ label: String) -> some View {
        Text(verbatim: label)
            .font(.ui(.subheadline, weight: .medium))
            .foregroundStyle(Chrome.danger)
            .monospacedDigit()
            .lineLimit(1)
    }

    @ViewBuilder
    private func actionControl(lidSleep: LidSleepController) -> some View {
        let button = Button {
            lidSleep.setSleepDisabled(!lidSleep.isSleepDisabled)
        } label: {
            Text(verbatim: Chrome.localized(lidSleep.isSleepDisabled ? "Restore sleep…" : "Turn on…"))
        }

        Group {
            if lidSleep.isSleepDisabled {
                button
                    .chromePillButton(.regular, prominent: true)
                    .tint(Chrome.danger)
            } else {
                button
                    .chromePillButton(.regular)
            }
        }
        .disabled(lidSleep.isUpdating)
    }
}
