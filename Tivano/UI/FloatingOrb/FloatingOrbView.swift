import Combine
import Foundation
import SwiftUI

/// Motif A "Optical Dew Core" (凝露光核) floating conversation orb.
///
/// Adapts across Liquid Glass (light & dark), Texture, Creation, and Reduce Transparency while
/// keeping zero `TimelineView` overhead in static states (`.idle` and `.unread`) and overlaying
/// the `8pt` status badge strictly outside the glass clipping surface (`CONTRACT.md` §四.6).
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
    private static let stillFocalDX: Float = -0.08
    private static let stillFocalDY: Float = -0.11
    private static let stillWorkingTime: TimeInterval = 0.85
    private static let stillApprovalBreath: Double = 0.35
    private static let workingArcPeriod: TimeInterval = 7.8
    private static let approvalBreathPeriod: TimeInterval = 3.2

    private static let creationShadow = Color(red: 0.11, green: 0.10, blue: 0.09).opacity(0.09)
    private static let opaqueDarkSurface = Color(.sRGB, red: 30 / 255, green: 34 / 255, blue: 42 / 255, opacity: 1)
    private static let darkGlassWash = Color(.sRGB, red: 30 / 255, green: 30 / 255, blue: 32 / 255, opacity: 0.42)
    private static let lightGlassWash = Color(.sRGB, red: 1, green: 1, blue: 1, opacity: 0.35)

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
                effectiveHovered: effectiveHovered,
                solid: effectiveSolid
            )
            .frame(width: d, height: d)

            // Placed outside the glass Circle as a sibling layer (never inside `.floatingGlass`
            // and never sharing `ChromeGlassEffectContainer`) so interactive glass compositing
            // never clips the badge on press or hover.
            if state.showsBadge {
                statusBadge(scale: scale, isDark: isDark, isCreation: isCreation)
                    .padding(2.4 * scale)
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

    // MARK: - Four-Appearance Shell

    @ViewBuilder
    private func orbShell(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        effectiveHovered: Bool,
        solid: SolidSurfaces?
    ) -> some View {
        let core = opticalCore(
            diameter: diameter,
            scale: scale,
            isDark: isDark,
            isCreation: isCreation
        )
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .allowsHitTesting(false)
        .accessibilityHidden(true)

        if let solid {
            // Creation: warm white porcelain ground, hairline darkening on hover, soft warm shadow, no glass shine.
            core
                .background {
                    Circle()
                        .fill(solid.elevated)
                        .shadow(color: Self.creationShadow, radius: 10 * scale, x: 0, y: 3 * scale)
                }
                .overlay {
                    if isPressed {
                        Circle()
                            .fill(Color.black.opacity(0.035))
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            effectiveHovered ? solid.hairlineStrong : solid.hairline,
                            lineWidth: 1 * scale
                        )
                        .animation(Chrome.hover, value: effectiveHovered)
                        .allowsHitTesting(false)
                }
        } else if reduceTransparency {
            // Accessibility Reduce Transparency: opaque solid fallback with crisp rim.
            core
                .background {
                    Circle()
                        .fill(isDark ? Self.opaqueDarkSurface : Color.white)
                        .shadow(
                            color: .black.opacity(isDark ? 0.28 : 0.09),
                            radius: 8 * scale,
                            x: 0,
                            y: 2.5 * scale
                        )
                }
                .overlay {
                    Circle()
                        .fill(interactionWash(isDark: isDark, isHovered: effectiveHovered))
                        .allowsHitTesting(false)
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            Self.liquidGlassRim(isDark: isDark, isHovered: effectiveHovered),
                            lineWidth: 1 * scale
                        )
                        .allowsHitTesting(false)
                }
        } else if ThemeManager.style == .texture || !ThemeStyle.supportsLiquidGlass {
            // Texture: explicit frosted sphere (never bypassed by macOS 26 Liquid Glass).
            core
                .background {
                    ZStack {
                        Circle()
                            .fill(Material.ultraThin)
                            .materialActiveAppearance(.active)
                            .shadow(
                                color: .black.opacity(isDark ? 0.24 : 0.10),
                                radius: 7 * scale,
                                x: 0,
                                y: 2 * scale
                            )
                        Circle()
                            .fill(Chrome.glassTint.opacity(0.28))
                        Circle()
                            .fill(interactionWash(isDark: isDark, isHovered: effectiveHovered))
                    }
                }
                .overlay {
                    Circle()
                        .strokeBorder(Self.textureTopRimGradient(isDark: isDark), lineWidth: 1 * scale)
                        .allowsHitTesting(false)
                }
        } else {
            // Liquid Glass: live active behind-window glass sphere with subtle optical crest & fine rim.
            core
                .overlay {
                    Circle()
                        .strokeBorder(
                            Self.liquidGlassSpecularGradient(isDark: isDark, dockedEdge: dockedEdge),
                            lineWidth: 1 * scale
                        )
                        .allowsHitTesting(false)
                }
                .floatingGlass(
                    Circle(),
                    tint: isDark ? Self.darkGlassWash : Self.lightGlassWash,
                    rim: Self.liquidGlassRim(isDark: isDark, isHovered: effectiveHovered),
                    isInteractive: true
                )
                .materialActiveAppearance(.active)
        }
    }

    // MARK: - Optical Dew Core (Four Visual States)

    @ViewBuilder
    private func opticalCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let shouldFreeze = isPaused || reduceMotion
        switch state {
        case .idle:
            // Zero TimelineView mounted in idle (0% CPU).
            idleCore(diameter: diameter, scale: scale, isDark: isDark, isCreation: isCreation)

        case .working:
            if shouldFreeze {
                workingCore(
                    time: Self.stillWorkingTime,
                    diameter: diameter,
                    scale: scale,
                    isDark: isDark,
                    isCreation: isCreation
                )
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused || reduceMotion)) { timeline in
                    let time = timeline.date.timeIntervalSinceReferenceDate
                    workingCore(
                        time: time,
                        diameter: diameter,
                        scale: scale,
                        isDark: isDark,
                        isCreation: isCreation
                    )
                }
            }

        case .unread:
            // Zero TimelineView mounted in unread (0% CPU).
            unreadCore(diameter: diameter, scale: scale, isDark: isDark, isCreation: isCreation)

        case .approval:
            ZStack {
                dewField(
                    coreDiameter: 0.50 * diameter,
                    dx: Self.stillFocalDX,
                    dy: Self.stillFocalDY,
                    colors: FloatingOrbBrandPalette.approvalMesh(isDark: isDark),
                    glint: FloatingOrbBrandPalette.approvalHighlight,
                    opacity: isDark ? 0.54 : 0.48,
                    fadeInnerStop: 0.28,
                    fadeRimStopAlpha: 0.16
                )

                if shouldFreeze {
                    approvalBreathingRings(
                        breath: Self.stillApprovalBreath,
                        scale: scale,
                        isDark: isDark
                    )
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused || reduceMotion)) { timeline in
                        let time = timeline.date.timeIntervalSinceReferenceDate
                        let breath = 0.5 - 0.5 * cos((time / Self.approvalBreathPeriod) * (.pi * 2))
                        approvalBreathingRings(
                            breath: breath,
                            scale: scale,
                            isDark: isDark
                        )
                    }
                }
            }
        }
    }

    private func idleCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let coreDiameter = 0.54 * diameter
        let palette = Self.brandMeshColors(isDark: isDark, isCreation: isCreation)
        let glint = FloatingOrbBrandPalette.glint(isCreation: isCreation)
        let primary = FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation)

        return ZStack {
            dewField(
                coreDiameter: coreDiameter,
                dx: Self.stillFocalDX,
                dy: Self.stillFocalDY,
                colors: palette,
                glint: glint,
                opacity: isDark ? 0.56 : 0.44,
                fadeInnerStop: 0.30,
                fadeRimStopAlpha: 0.15
            )

            refractionRing(
                ringDiameter: 26.2 * scale,
                lineWidth: 0.75 * scale,
                glint: glint,
                tint: primary,
                opacity: isDark ? 0.54 : 0.46
            )
        }
    }

    private func workingCore(
        time: TimeInterval,
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let coreDiameter = 0.54 * diameter
        let dx = Float(0.17 * sin(0.93 * time))
        let dy = Float(0.14 * cos(0.62 * time))
        let palette = Self.brandMeshColors(isDark: isDark, isCreation: isCreation)
        let glint = FloatingOrbBrandPalette.glint(isCreation: isCreation)
        let primary = FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation)
        let headTip: Color = if isDark {
            glint
        } else if isCreation {
            FloatingOrbBrandPalette.clayDeep
        } else {
            FloatingOrbBrandPalette.azureDeep
        }
        let arcDiameter = 27.4 * scale
        let arcAngle = (time / Self.workingArcPeriod) * (.pi * 2) - 0.7

        return ZStack {
            dewField(
                coreDiameter: coreDiameter,
                dx: dx,
                dy: dy,
                colors: palette,
                glint: glint,
                opacity: 0.96,
                fadeInnerStop: 0.62,
                fadeRimStopAlpha: 0.50
            )

            refractionRing(
                ringDiameter: 26.2 * scale,
                lineWidth: 0.75 * scale,
                glint: glint,
                tint: primary,
                opacity: 0.92
            )

            Circle()
                .trim(from: 0.004, to: 0.496)
                .rotation(.degrees(-90))
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: primary.opacity(0.0), location: 0.0),
                            .init(color: primary.opacity(0.93), location: 0.55),
                            .init(color: headTip.opacity(0.96), location: 0.86),
                            .init(color: glint.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    style: StrokeStyle(lineWidth: 0.9 * scale, lineCap: .round)
                )
                .frame(width: arcDiameter, height: arcDiameter)
                .rotationEffect(.radians(arcAngle))
        }
    }

    private func unreadCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let beadDiameter = 0.38 * diameter
        let palette = Self.brandMeshColors(isDark: isDark, isCreation: isCreation)
        let glint = FloatingOrbBrandPalette.glint(isCreation: isCreation)
        let primary = FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation)

        return ZStack {
            dewField(
                coreDiameter: beadDiameter,
                dx: Self.stillFocalDX,
                dy: Self.stillFocalDY,
                colors: palette,
                glint: glint,
                opacity: 1.0,
                fadeInnerStop: 0.78,
                fadeRimStopAlpha: 0.86
            )

            refractionRing(
                ringDiameter: 19.6 * scale,
                lineWidth: 0.75 * scale,
                glint: glint,
                tint: primary,
                opacity: 0.90
            )
        }
    }

    private func approvalBreathingRings(
        breath: Double,
        scale: CGFloat,
        isDark: Bool
    ) -> some View {
        let amber = FloatingOrbBrandPalette.approvalTint(isDark: isDark)
        let innerRingDiameter = 22.4 * scale
        let outerRingDiameter = (28.2 + 1.6 * breath) * scale

        return ZStack {
            Circle()
                .stroke(amber.opacity(0.55 + 0.38 * breath), lineWidth: 0.9 * scale)
                .frame(width: innerRingDiameter, height: innerRingDiameter)

            Circle()
                .stroke(amber.opacity(0.68 - 0.35 * breath), lineWidth: 0.75 * scale)
                .frame(width: outerRingDiameter, height: outerRingDiameter)
        }
    }

    // MARK: - Optical Primitives

    private func dewField(
        coreDiameter: CGFloat,
        dx: Float,
        dy: Float,
        colors: [Color],
        glint: Color,
        opacity: Double,
        fadeInnerStop: CGFloat,
        fadeRimStopAlpha: Double
    ) -> some View {
        let radius = max(coreDiameter * 0.5, 0.5)
        let glowCenter = UnitPoint(
            x: 0.5 + 0.5 * (-0.31 + Double(dx)),
            y: 0.5 + 0.5 * (-0.39 + Double(dy))
        )

        return ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: Self.meshPoints(dx: dx, dy: dy),
                colors: colors,
                smoothsColors: true
            )

            RadialGradient(
                stops: [
                    .init(color: glint.opacity(0.96), location: 0.0),
                    .init(color: glint.opacity(0.68), location: 0.19),
                    .init(color: glint.opacity(0.0), location: 1.0),
                ],
                center: glowCenter,
                startRadius: 0,
                endRadius: radius * 0.99
            )
        }
        .opacity(opacity)
        .frame(width: coreDiameter, height: coreDiameter)
        .mask {
            RadialGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white, location: fadeInnerStop),
                    .init(color: .white.opacity(fadeRimStopAlpha), location: 0.90),
                    .init(color: .white.opacity(0), location: 1.0),
                ],
                center: .center,
                startRadius: 0,
                endRadius: radius * 0.99
            )
        }
        .clipShape(Circle())
    }

    private func refractionRing(
        ringDiameter: CGFloat,
        lineWidth: CGFloat,
        glint: Color,
        tint: Color,
        opacity: Double
    ) -> some View {
        Circle()
            .stroke(
                LinearGradient(
                    stops: [
                        .init(color: glint.opacity(0.94), location: 0.0),
                        .init(color: tint.opacity(0.26), location: 0.36),
                        .init(color: glint.opacity(0.60), location: 0.70),
                        .init(color: tint.opacity(0.62), location: 1.0),
                    ],
                    startPoint: UnitPoint(x: 0.25, y: 0.0),
                    endPoint: UnitPoint(x: 0.75, y: 1.0)
                ),
                lineWidth: lineWidth
            )
            .opacity(opacity)
            .frame(width: ringDiameter, height: ringDiameter)
    }

    // MARK: - External 8pt Status Badge

    private func statusBadge(scale: CGFloat, isDark: Bool, isCreation: Bool) -> some View {
        let badgeDiameter = 8.0 * scale
        let fill: Color = switch state {
        case .approval:
            FloatingOrbBrandPalette.approvalTint(isDark: isDark)
        case .unread, .idle, .working:
            FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation)
        }

        return Circle()
            .fill(fill)
            .frame(width: badgeDiameter, height: badgeDiameter)
            .overlay {
                Circle()
                    .strokeBorder(Color.white.opacity(isDark ? 0.90 : 0.94), lineWidth: 1.0 * scale)
            }
            .shadow(
                color: .black.opacity(isDark ? 0.28 : 0.14),
                radius: 1.5 * scale,
                x: 0,
                y: 1.0 * scale
            )
    }

    // MARK: - Helpers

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

    private func interactionWash(isDark: Bool, isHovered: Bool) -> Color {
        if isPressed {
            return .black.opacity(isDark ? 0.15 : 0.08)
        }
        if isHovered {
            return .white.opacity(isDark ? 0.07 : 0.14)
        }
        return .clear
    }

    private static func brandMeshColors(isDark: Bool, isCreation: Bool) -> [Color] {
        if isCreation {
            return FloatingOrbBrandPalette.creationClay()
        }
        return isDark ? FloatingOrbBrandPalette.azureDark() : FloatingOrbBrandPalette.azureLight()
    }

    private static func meshPoints(dx: Float, dy: Float) -> [SIMD2<Float>] {
        let cx = min(max(0.5 + dx, 0.15), 0.85)
        let cy = min(max(0.5 + dy, 0.15), 0.85)
        return [
            SIMD2<Float>(0.0, 0.0), SIMD2<Float>(0.5, 0.0), SIMD2<Float>(1.0, 0.0),
            SIMD2<Float>(0.0, 0.5), SIMD2<Float>(cx, cy), SIMD2<Float>(1.0, 0.5),
            SIMD2<Float>(0.0, 1.0), SIMD2<Float>(0.5, 1.0), SIMD2<Float>(1.0, 1.0),
        ]
    }

    private static func liquidGlassRim(isDark: Bool, isHovered: Bool) -> Color {
        if isDark {
            return Color(.sRGB, red: 175 / 255, green: 198 / 255, blue: 210 / 255, opacity: isHovered ? 0.22 : 0.14)
        }
        return Color(.sRGB, red: 68 / 255, green: 86 / 255, blue: 97 / 255, opacity: isHovered ? 0.22 : 0.14)
    }

    private static func liquidGlassSpecularGradient(
        isDark: Bool,
        dockedEdge: FloatingOrbDockedEdge
    ) -> LinearGradient {
        let crestOpacity = isDark ? 0.44 : 0.78
        let startPoint: UnitPoint = switch dockedEdge {
        case .none:
            UnitPoint(x: 0.34, y: 0.02)
        case .left:
            UnitPoint(x: 0.72, y: 0.08)
        case .right:
            UnitPoint(x: 0.28, y: 0.08)
        }
        let endPoint: UnitPoint = switch dockedEdge {
        case .none:
            UnitPoint(x: 0.66, y: 0.98)
        case .left:
            UnitPoint(x: 0.24, y: 0.92)
        case .right:
            UnitPoint(x: 0.76, y: 0.92)
        }
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(crestOpacity), location: 0.0),
                .init(color: .white.opacity(0.0), location: 0.42),
            ],
            startPoint: startPoint,
            endPoint: endPoint
        )
    }

    private static func textureTopRimGradient(isDark: Bool) -> LinearGradient {
        if isDark {
            return LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.22), location: 0.0),
                    .init(color: .white.opacity(0.09), location: 0.5),
                    .init(color: .white.opacity(0.03), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(0.50), location: 0.0),
                .init(color: .white.opacity(0.20), location: 0.5),
                .init(color: .white.opacity(0.06), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}
