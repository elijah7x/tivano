import SwiftUI

/// A reasoning effort beside its model's name, the lead's in colour. The level is the provider's own
/// word, so it stays in English in every language, and its colour warms as it climbs.
///
/// The composer is always on screen, so nothing here runs on its own: a light passes over
/// the two highest levels once when they are chosen, and over the highest again when the
/// pointer reaches the chip.
struct ModelEffortBadge: View {
    let effort: String
    let isHovered: Bool
    /// The sub-agents' level: the same box in grey, still at every level, so only the lead's has colour.
    var isMuted = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweeps = 0

    private var tier: EffortTier { EffortTier(effort) }

    var body: some View {
        let isDark = colorScheme == .dark
        let colors = isMuted ? [Chrome.secondaryText] : tier.colors(isDark: isDark)
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Text(verbatim: ModelOption.effortTitle(effort))
            .font(.ui(.caption, weight: .medium))
            .foregroundStyle(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
            .lineLimit(1)
            .fixedSize()
            .contentTransition(.opacity)
            // No vertical padding: the box stays about as tall as the name beside it.
            .padding(.horizontal, 4.5)
            .background {
                shape.fill(LinearGradient(
                    colors: colors.map { $0.opacity(isDark ? 0.16 : 0.09) },
                    startPoint: .leading, endPoint: .trailing
                ))
            }
            .overlay { sweep(isDark: isDark).clipShape(shape) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: effort)
            .onChange(of: effort) { if !isMuted, tier >= .extraHigh { play() } }
            .onChange(of: isHovered) { _, hovered in if !isMuted, hovered, tier == .maximum { play() } }
    }

    private func play() {
        guard !reduceMotion else { return }
        sweeps += 1
    }

    private func sweep(isDark: Bool) -> some View {
        GeometryReader { proxy in
            let band = max(18, proxy.size.width * 0.45)
            LinearGradient(colors: [.clear, .white.opacity(isDark ? 0.45 : 0.85), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: band)
                .keyframeAnimator(initialValue: 0.0, trigger: sweeps) { content, progress in
                    content
                        .offset(x: -band + (proxy.size.width + band) * progress)
                        .opacity(progress > 0 && progress < 1 ? 1 : 0)
                } keyframes: { _ in
                    MoveKeyframe(0)
                    CubicKeyframe(1, duration: 0.7)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The steps of the badge's colour, by the level's meaning rather than its place on one
/// model's scale, so High looks the same on every model.
private enum EffortTier: Int, Comparable {
    case neutral, minimal, low, medium, high, extraHigh, maximum

    init(_ effort: String) {
        self = switch ModelOption.effortRank(effort) {
        case 1: .minimal
        case 2: .low
        case 3: .medium
        case 4: .high
        case 5: .extraHigh
        case let rank? where rank > 5: .maximum
        default: .neutral
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    func colors(isDark: Bool) -> [Color] {
        let magenta = isDark ? Color(red: 0.96, green: 0.60, blue: 0.84) : Color(red: 0.67, green: 0.19, blue: 0.54)
        switch self {
        case .neutral: return [Chrome.secondaryText]
        case .minimal: return [isDark ? Color(red: 0.69, green: 0.82, blue: 0.50) : Color(red: 0.30, green: 0.43, blue: 0.10)]
        case .low: return [isDark ? Color(red: 0.44, green: 0.80, blue: 0.76) : Color(red: 0.04, green: 0.43, blue: 0.42)]
        case .medium: return [isDark ? Color(red: 0.54, green: 0.73, blue: 1.0) : Color(red: 0.12, green: 0.37, blue: 0.78)]
        case .high: return [isDark ? Color(red: 0.74, green: 0.67, blue: 1.0) : Color(red: 0.40, green: 0.27, blue: 0.76)]
        case .extraHigh: return [magenta]
        case .maximum: return [magenta, isDark ? Color(red: 1.0, green: 0.68, blue: 0.42) : Color(red: 0.76, green: 0.29, blue: 0.05)]
        }
    }
}
