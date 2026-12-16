import Combine
import Foundation
import SwiftUI

/// Plan A "Clear-Sky Porcelain Pearl in 3D Optical Crystal Glass" (晴空素瓷 · 琉璃凝珠)
/// floating conversation orb composited via WindowServer Core Animation.
///
/// Adapts across Liquid Glass (`Glass.clear` behind-window refraction on macOS 26+), Texture,
/// Creation (warm matte satin porcelain), and Reduce Transparency with zero `TimelineView` or
/// main-thread per-frame wakeups in every state, while overlaying the `8.5pt` status badge strictly
/// outside the circular clip (`CONTRACT.md` §四.6).
struct FloatingOrbView: View {
    let state: FloatingOrbVisualState
    var diameter: CGFloat = 48
    var dockedEdge: FloatingOrbDockedEdge = .none
    var isHovered: Bool = false
    var isPressed: Bool = false
    var isPaused: Bool = false
    var badgeOnLeading: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.solidSurfaces) private var solidSurfaces
    @State private var internalHover = false
    @State private var themeRevision = 0

    private static let referenceDiameter: CGFloat = 48
    private static let creationShadowBase = Color(.sRGB, red: 0.11, green: 0.10, blue: 0.09, opacity: 1.0)

    init(
        state: FloatingOrbVisualState,
        diameter: CGFloat = 48,
        dockedEdge: FloatingOrbDockedEdge = .none,
        isHovered: Bool = false,
        isPressed: Bool = false,
        isPaused: Bool = false,
        badgeOnLeading: Bool = false
    ) {
        self.state = state
        self.diameter = diameter
        self.dockedEdge = dockedEdge
        self.isHovered = isHovered
        self.isPressed = isPressed
        self.isPaused = isPaused
        self.badgeOnLeading = badgeOnLeading
    }

    var body: some View {
        let _ = themeRevision
        let d = max(diameter, 1)
        let scale = d / Self.referenceDiameter
        let effectiveSolid = solidSurfaces ?? (ThemeManager.style == .create ? .creation : nil)
        let isCreation = effectiveSolid != nil
        let isDark = !isCreation && colorScheme == .dark
        let effectiveHovered = isHovered || internalHover

        ZStack(alignment: badgeOnLeading ? .topLeading : .topTrailing) {
            orbShell(
                diameter: d,
                scale: scale,
                isDark: isDark,
                isCreation: isCreation,
                effectiveHovered: effectiveHovered
            )
            .frame(width: d, height: d)

            // Placed outside the orb clip as a sibling layer so the corner status badge is never
            // clipped by the circular crystal lens on press or hover.
            if state.showsBadge {
                statusBadge(scale: scale, isDark: isDark, isCreation: isCreation)
                    .padding(1.5 * scale)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
            }
        }
        .frame(width: d, height: d)
        .scaleEffect(interactionScale(effectiveHovered: effectiveHovered))
        .contentShape(Circle())
        .pointerStyle(.default)
        .onHover { hovering in
            guard internalHover != hovering else { return }
            withAnimation(Chrome.hover) {
                internalHover = hovering
            }
        }
        .animation(interactionAnimation, value: isPressed)
        .animation(interactionAnimation, value: effectiveHovered)
        .animation(interactionAnimation, value: state.showsBadge)
        .animation(interactionAnimation, value: badgeOnLeading)
        .onReceive(NotificationCenter.default.publisher(for: ThemeManager.didChange)) { _ in
            themeRevision &+= 1
        }
    }

    // MARK: - 3D Optical Crystal Glass Shell

    /// Renders the Plan A 3D optical crystal glass orb across Liquid Glass (light & dark),
    /// Texture, Creation (matte warm porcelain), and Reduce Transparency.
    ///
    /// Intentionally does NOT wrap the orb in `.floatingGlass(...)` / `Glass.regular`:
    /// macOS 26 `Glass.regular` frosts the transparent crystal interior over dark wallpapers.
    /// Instead, Liquid Glass mode places a dedicated `Glass.clear` behind-window backdrop strictly
    /// behind the pre-baked `FloatingOrbMotionLayerView` (which hosts the single monotonic 3D
    /// Fresnel `opticalShellLayer`, porcelain pearl, swirling vapor, and silk ribbons).
    private func orbShell(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        effectiveHovered: Bool
    ) -> some View {
        let isTexture = !isCreation && !reduceTransparency
            && (ThemeManager.style == .texture || !ThemeStyle.supportsLiquidGlass)

        return ZStack {
            // 1. Dedicated behind-window backdrop strictly behind the WindowServer optical stack.
            vesselGround(
                diameter: diameter,
                isDark: isDark,
                isCreation: isCreation,
                isTexture: isTexture
            )

            // 2. Pre-baked Plan A WindowServer CALayer stack (vapor, pearl nucleus, silk,
            //    working meniscus comet, 3D Fresnel crystal shell, approval meniscus breath).
            opticalCore(
                diameter: diameter,
                isDark: isDark,
                isCreation: isCreation
            )

            // 3. Subtle hover/press interaction wash inside the circular clip.
            if isPressed || effectiveHovered {
                Circle()
                    .fill(interactionWash(isDark: isDark, isCreation: isCreation, isHovered: effectiveHovered))
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .background {
            groundingShadow(
                diameter: diameter,
                scale: scale,
                isDark: isDark,
                isCreation: isCreation
            )
        }
    }

    // MARK: - Optical Core (Four Explicit Visual States)

    private func opticalCore(
        diameter: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        // Every visual state is rendered inside the single pre-baked WindowServer CALayer stack
        // (zero SwiftUI TimelineView and zero 5pt inner compass ring).
        let resolvedState: FloatingOrbVisualState = switch state {
        case .idle:
            .idle
        case .working:
            .working
        case .unread:
            .unread
        case .approval:
            .approval
        }

        return FloatingOrbMotionLayerView(
            state: resolvedState,
            diameter: diameter,
            isDark: isDark,
            isCreation: isCreation,
            isPaused: isPaused || reduceMotion
        )
        .frame(width: diameter, height: diameter)
        .allowsHitTesting(false)
    }

    // MARK: - Behind-Window Optical Ground

    @ViewBuilder
    private func vesselGround(
        diameter: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        isTexture: Bool
    ) -> some View {
        if isCreation {
            // Creation: warm matte bisque porcelain radial gradient (upper-left lit, zero glass glare).
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: FloatingOrbBrandPalette.creationPorcelainCrest, location: 0.0),
                            .init(color: FloatingOrbBrandPalette.creationPorcelainMid, location: 0.65),
                            .init(color: FloatingOrbBrandPalette.creationPorcelainEdge, location: 1.0),
                        ],
                        center: UnitPoint(x: 0.35, y: 0.34),
                        startRadius: 0,
                        endRadius: diameter * 0.56
                    )
                )
        } else if reduceTransparency {
            // Accessibility Reduce Transparency: opaque high-contrast backing preserving pearl clarity.
            Circle()
                .fill(isDark ? FloatingOrbBrandPalette.crystalDarkShell : Color.white)
        } else if isTexture {
            // Texture: ultra-thin translucent material behind the 3D optical stack.
            ZStack {
                Circle()
                    .fill(Material.ultraThin)
                    .materialActiveAppearance(.active)
                Circle()
                    .fill(
                        isDark
                            ? FloatingOrbBrandPalette.crystalDarkShell.opacity(0.36)
                            : FloatingOrbBrandPalette.mistGlow.opacity(0.14)
                    )
            }
        } else {
            // Liquid Glass (macOS 26+): dedicated clear behind-window glass refraction backdrop
            // strictly behind the pre-baked optical layers so the center remains ~98% clear.
            Circle()
                .fill(.clear)
                .chromeGlassEffect(.clear, in: Circle())
                .materialActiveAppearance(.active)
        }
    }

    // MARK: - Exterior Grounding Shadow & Transmitted Caustic Pool

    /// Lower-right contact shadow + transmitted sky-azure (or warm amber in `.approval`) refracted
    /// caustic pool beneath the lower-right rim, strictly masked outside the orb interior via
    /// `.destinationOut` so nothing tints the clear crystal center and `FloatingOrbMotionLayerView`
    /// remains directly WindowServer-composited without an outer `.compositingGroup()`.
    private func groundingShadow(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let radius = diameter * 0.5
        let bleed = 18 * scale
        let usesNativeClearGlass = !isCreation && !reduceTransparency
            && ThemeManager.style == .liquidGlass && ThemeStyle.supportsLiquidGlass
        // macOS 26 `Glass.clear` already casts a native elevation shadow; stacking a second dark
        // contact shadow creates a smoky halo around the rim. Keep only a whisper-light contact
        // shadow when native clear glass is absent, plus a delicate lower-right transmitted caustic.
        let shadowAlpha: Double = usesNativeClearGlass
            ? 0.0
            : (isCreation ? 0.07 : (isDark ? 0.18 : 0.09))
        let shadowDiameter = radius * 1.20 * 2

        let isApproval = (state == .approval)
        let causticAlpha: Double = isDark ? 0.16 : 0.18
        let causticCore = isApproval
            ? FloatingOrbBrandPalette.transmittedApprovalCausticCore
            : FloatingOrbBrandPalette.transmittedCausticCore
        let causticOuter = isApproval
            ? FloatingOrbBrandPalette.transmittedApprovalCausticOuter
            : FloatingOrbBrandPalette.transmittedCausticOuter
        let causticDiameter = radius * 0.88 * 2

        return ZStack {
            if shadowAlpha > 0.001 {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(
                                    color: (isCreation
                                        ? Self.creationShadowBase
                                        : FloatingOrbBrandPalette.opticalShadowCore).opacity(shadowAlpha),
                                    location: 0.0
                                ),
                                .init(
                                    color: (isCreation
                                        ? Self.creationShadowBase
                                        : FloatingOrbBrandPalette.opticalShadowOuter).opacity(shadowAlpha * 0.35),
                                    location: 0.72
                                ),
                                .init(
                                    color: (isCreation
                                        ? Self.creationShadowBase
                                        : FloatingOrbBrandPalette.opticalShadowOuter).opacity(0.0),
                                    location: 1.0
                                ),
                            ],
                            center: .center,
                            startRadius: radius * 0.78,
                            endRadius: radius * 1.20
                        )
                    )
                    .frame(width: shadowDiameter, height: shadowDiameter)
                    .offset(x: radius * 0.04, y: radius * 0.10)
            }

            // Delicate transmitted refracted caustic pool beneath the lower-right rim (disabled in Creation).
            if !isCreation {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: [
                                .init(color: causticCore.opacity(causticAlpha), location: 0.0),
                                .init(
                                    color: causticOuter.opacity(causticAlpha * 0.28),
                                    location: 0.50
                                ),
                                .init(color: causticOuter.opacity(0.0), location: 1.0),
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: radius * 0.88
                        )
                    )
                    .frame(width: causticDiameter, height: causticDiameter)
                    .offset(x: radius * 0.20, y: radius * 0.26)
            }
        }
        .frame(width: diameter + bleed * 2, height: diameter + bleed * 2)
        .mask {
            ZStack {
                Color.white
                Circle()
                    .frame(width: max(diameter - 1 * scale, 1), height: max(diameter - 1 * scale, 1))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
        }
        .allowsHitTesting(false)
    }

    // MARK: - External Unclipped Status Badge

    private func statusBadge(scale: CGFloat, isDark: Bool, isCreation: Bool) -> some View {
        let badgeDiameter = 8.5 * scale
        let fill: Color = switch state {
        case .approval:
            FloatingOrbBrandPalette.approvalRing
        case .unread, .idle, .working:
            isCreation ? FloatingOrbBrandPalette.creationMistDeep : FloatingOrbBrandPalette.mistSky
        }

        return Circle()
            .fill(fill)
            .frame(width: badgeDiameter, height: badgeDiameter)
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(0.96), lineWidth: 1.25 * scale)
            }
            .shadow(
                color: .black.opacity(isDark ? 0.32 : 0.24),
                radius: 1.6 * scale,
                x: 0,
                y: 1.0 * scale
            )
    }

    // MARK: - Interaction Helpers

    private var interactionAnimation: Animation {
        reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(response: 0.24, dampingFraction: 0.78)
    }

    private func interactionScale(effectiveHovered: Bool) -> CGFloat {
        guard !reduceMotion else { return 1.0 }
        if isPressed { return 0.96 }
        if effectiveHovered, !dockedEdge.isDocked { return 1.025 }
        return 1.0
    }

    private func interactionWash(isDark: Bool, isCreation: Bool, isHovered: Bool) -> Color {
        if isPressed {
            if isCreation { return .black.opacity(0.04) }
            return .black.opacity(isDark ? 0.12 : 0.06)
        }
        if isHovered, !isCreation {
            return .white.opacity(isDark ? 0.05 : 0.08)
        }
        return .clear
    }
}
