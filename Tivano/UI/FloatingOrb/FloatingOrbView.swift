import Combine
import Foundation
import SwiftUI

/// Motif A "Optical Dew Core" (凝露光核) floating conversation orb with Clear-Sky Deep Glaze
/// (晴空深釉) optical layering and WindowServer-composited GPU Core Animation motion.
///
/// Adapts across Liquid Glass (light & dark), Texture, Creation, and Reduce Transparency with
/// zero per-frame SwiftUI timer overhead in every state (`.idle` and `.unread` stay strictly
/// static at 0 fps; `.working` and `.approval` run exclusively on Core Animation layers), while
/// overlaying the `8pt` status badge strictly outside the glass clipping surface (`CONTRACT.md` §四.6).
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

    private static let creationShadow = Color(red: 0.11, green: 0.10, blue: 0.09).opacity(0.09)
    private static let opaqueDarkSurface = Color(.sRGB, red: 22 / 255, green: 30 / 255, blue: 44 / 255, opacity: 1)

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
            // and never sharing `ChromeGlassEffectContainer`) so glass compositing never clips
            // the badge on press or hover.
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
            // Creation: warm white satin porcelain ground, hairline darkening on hover, soft warm shadow, no glass shine.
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
            // Accessibility Reduce Transparency: opaque high-contrast sphere with crisp sky rim.
            core
                .background {
                    Circle()
                        .fill(isDark ? Self.opaqueDarkSurface : Color.white)
                        .shadow(
                            color: isDark ? FloatingOrbBrandPalette.darkGlassShadow : FloatingOrbBrandPalette.lightGlassShadow,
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
            // Texture: explicit frosted sphere with clear sky glaze wash (never bypassed by macOS 26 Liquid Glass).
            core
                .background {
                    ZStack {
                        Circle()
                            .fill(Material.ultraThin)
                            .materialActiveAppearance(.active)
                            .shadow(
                                color: isDark ? FloatingOrbBrandPalette.darkGlassShadow : FloatingOrbBrandPalette.lightGlassShadow,
                                radius: 8 * scale,
                                x: 0,
                                y: 2.5 * scale
                            )
                        Circle()
                            .fill(isDark ? FloatingOrbBrandPalette.deepGlassTint : FloatingOrbBrandPalette.lightGlassTint)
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
            // Liquid Glass: live active behind-window glass sphere with Clear-Sky Deep Glaze tint,
            // directional specular crest + colored lower-right rim reflection, and soft grounding shadow.
            core
                .overlay {
                    if isPressed {
                        Circle()
                            .fill(Color.black.opacity(isDark ? 0.14 : 0.06))
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    Circle()
                        .strokeBorder(
                            Self.liquidGlassSpecularGradient(
                                isDark: isDark,
                                dockedEdge: dockedEdge,
                                state: state
                            ),
                            lineWidth: 1 * scale
                        )
                        .allowsHitTesting(false)
                }
                .floatingGlass(
                    Circle(),
                    tint: isDark ? FloatingOrbBrandPalette.deepGlassTint : FloatingOrbBrandPalette.lightGlassTint,
                    rim: Self.liquidGlassRim(isDark: isDark, isHovered: effectiveHovered),
                    isInteractive: false
                )
                .shadow(
                    color: isDark ? FloatingOrbBrandPalette.darkGlassShadow : FloatingOrbBrandPalette.lightGlassShadow,
                    radius: (isDark ? 10 : 9) * scale,
                    x: 0,
                    y: 3.5 * scale
                )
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
        ZStack {
            subsurfaceChamber(diameter: diameter, isDark: isDark, isCreation: isCreation)

            switch state {
            case .idle:
                idleCore(diameter: diameter, scale: scale, isDark: isDark, isCreation: isCreation)

            case .working:
                workingCore(diameter: diameter, scale: scale, isDark: isDark, isCreation: isCreation)

            case .unread:
                unreadCore(diameter: diameter, scale: scale, isDark: isDark, isCreation: isCreation)

            case .approval:
                approvalCore(diameter: diameter, isDark: isDark)
            }

            // GPU-composited Core Animation motion layer is mounted exclusively for animated states
            // (.working and .approval); .idle and .unread stay strictly static with zero motion layer.
            if state.usesTimeline {
                FloatingOrbMotionLayerView(
                    state: state,
                    diameter: diameter,
                    isDark: isDark,
                    isCreation: isCreation,
                    isPaused: isPaused || reduceMotion
                )
                .frame(width: diameter, height: diameter)
                .allowsHitTesting(false)
            }

            innerBevelHairline(
                diameter: diameter,
                scale: scale,
                isDark: isDark,
                isCreation: isCreation
            )

            if !isCreation {
                curvedGlassOptics(diameter: diameter, scale: scale, isDark: isDark)
            }
        }
    }

    private func idleCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let coreDiameter = 0.68 * diameter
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
                opacity: isDark ? 0.90 : 0.86,
                fadeInnerStop: 0.56,
                fadeRimStopAlpha: 0.42
            )

            refractionRing(
                ringDiameter: 32.4 * scale,
                lineWidth: 0.85 * scale,
                glint: glint,
                tint: primary,
                opacity: isDark ? 0.92 : 0.88
            )
        }
    }

    private func workingCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let coreDiameter = 0.72 * diameter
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
                opacity: 0.98,
                fadeInnerStop: 0.68,
                fadeRimStopAlpha: 0.58
            )

            refractionRing(
                ringDiameter: 32.4 * scale,
                lineWidth: 0.85 * scale,
                glint: glint,
                tint: primary,
                opacity: 0.96
            )
        }
    }

    private func unreadCore(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let beadDiameter = 0.50 * diameter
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
                fadeInnerStop: 0.82,
                fadeRimStopAlpha: 0.88
            )

            refractionRing(
                ringDiameter: 24.8 * scale,
                lineWidth: 0.85 * scale,
                glint: glint,
                tint: primary,
                opacity: 0.95
            )
        }
    }

    private func approvalCore(
        diameter: CGFloat,
        isDark: Bool
    ) -> some View {
        dewField(
            coreDiameter: 0.60 * diameter,
            dx: Self.stillFocalDX,
            dy: Self.stillFocalDY,
            colors: FloatingOrbBrandPalette.approvalMesh(isDark: isDark),
            glint: FloatingOrbBrandPalette.approvalHighlight,
            opacity: isDark ? 0.90 : 0.86,
            fadeInnerStop: 0.54,
            fadeRimStopAlpha: 0.36
        )
    }

    // MARK: - Optical Layering Primitives

    /// Full-diameter subsurface spherical depth chamber giving three-dimensional glaze volume
    /// on both light and dark wallpapers.
    @ViewBuilder
    private func subsurfaceChamber(
        diameter: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let radius = max(diameter * 0.5, 0.5)
        if isCreation {
            // Soft satin porcelain contour (warm coral clay, matte finish).
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: FloatingOrbBrandPalette.clayHighlight.opacity(0.28), location: 0.0),
                            .init(color: FloatingOrbBrandPalette.clayChamber.opacity(state == .approval ? 0.16 : 0.24), location: 0.62),
                            .init(color: FloatingOrbBrandPalette.clay.opacity(state == .approval ? 0.10 : 0.14), location: 1.0),
                        ],
                        center: UnitPoint(x: 0.40, y: 0.34),
                        startRadius: 0,
                        endRadius: radius * 1.15
                    )
                )
        } else if state == .approval {
            // Subtle warm amber refraction over clear sapphire depth.
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: isDark
                                ? [
                                    .init(color: FloatingOrbBrandPalette.approvalAmberDark.opacity(0.28), location: 0.0),
                                    .init(color: FloatingOrbBrandPalette.approvalChamberDark.opacity(0.46), location: 0.60),
                                    .init(color: FloatingOrbBrandPalette.deepChamberDark.opacity(0.58), location: 1.0),
                                ]
                                : [
                                    .init(color: FloatingOrbBrandPalette.approvalHighlight.opacity(0.36), location: 0.0),
                                    .init(color: FloatingOrbBrandPalette.approvalAmber.opacity(0.24), location: 0.56),
                                    .init(color: FloatingOrbBrandPalette.deepChamberLight.opacity(0.18), location: 0.86),
                                    .init(color: FloatingOrbBrandPalette.cobaltRim.opacity(0.20), location: 1.0),
                                ],
                            center: UnitPoint(x: 0.42, y: 0.38),
                            startRadius: 0,
                            endRadius: radius * 1.12
                        )
                    )

                Circle()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: FloatingOrbBrandPalette.approvalChamberDark.opacity(isDark ? 0.26 : 0.12), location: 1.0),
                            ],
                            startPoint: UnitPoint(x: 0.22, y: 0.16),
                            endPoint: UnitPoint(x: 0.84, y: 0.92)
                        )
                    )
            }
        } else {
            // Clear-Sky Deep Glaze: luminous azure/cobalt spherical refraction belly.
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            stops: isDark
                                ? [
                                    .init(color: FloatingOrbBrandPalette.azureMid.opacity(0.34), location: 0.0),
                                    .init(color: FloatingOrbBrandPalette.azureDeep.opacity(0.46), location: 0.48),
                                    .init(color: FloatingOrbBrandPalette.deepSapphire.opacity(0.62), location: 0.82),
                                    .init(color: FloatingOrbBrandPalette.deepChamberDark.opacity(0.76), location: 1.0),
                                ]
                                : [
                                    .init(color: FloatingOrbBrandPalette.causticLight.opacity(0.38), location: 0.0),
                                    .init(color: FloatingOrbBrandPalette.azureTop.opacity(0.36), location: 0.44),
                                    .init(color: FloatingOrbBrandPalette.deepChamberLight.opacity(0.40), location: 0.78),
                                    .init(color: FloatingOrbBrandPalette.cobaltRim.opacity(0.48), location: 1.0),
                                ],
                            center: UnitPoint(x: 0.44, y: 0.40),
                            startRadius: 0,
                            endRadius: radius * 1.12
                        )
                    )

                Circle()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: FloatingOrbBrandPalette.causticLight.opacity(isDark ? 0.10 : 0.18), location: 0.0),
                                .init(color: .clear, location: 0.46),
                                .init(color: FloatingOrbBrandPalette.cobaltRim.opacity(isDark ? 0.30 : 0.18), location: 1.0),
                            ],
                            startPoint: UnitPoint(x: 0.20, y: 0.14),
                            endPoint: UnitPoint(x: 0.86, y: 0.94)
                        )
                    )
            }
        }
    }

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
            .opacity(opacity)

            // Drawn independently at full crisp opacity before the circular radial mask so the
            // eccentric upper-left specular dew glint is never crushed by core opacity.
            RadialGradient(
                stops: [
                    .init(color: glint.opacity(0.98), location: 0.0),
                    .init(color: glint.opacity(0.72), location: 0.19),
                    .init(color: glint.opacity(0.18), location: 0.48),
                    .init(color: glint.opacity(0.0), location: 1.0),
                ],
                center: glowCenter,
                startRadius: 0,
                endRadius: radius * 0.96
            )
        }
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
                        .init(color: glint.opacity(0.96), location: 0.0),
                        .init(color: tint.opacity(0.32), location: 0.36),
                        .init(color: glint.opacity(0.64), location: 0.70),
                        .init(color: tint.opacity(0.68), location: 1.0),
                    ],
                    startPoint: UnitPoint(x: 0.25, y: 0.0),
                    endPoint: UnitPoint(x: 0.75, y: 1.0)
                ),
                lineWidth: lineWidth
            )
            .opacity(opacity)
            .frame(width: ringDiameter, height: ringDiameter)
    }

    /// Delicate outer inner-bevel hairline inset `3.5 * scale` from the sphere perimeter.
    private func innerBevelHairline(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> some View {
        let bevelDiameter = max(diameter - 7.0 * scale, 1)
        let topColor: Color
        let midColor: Color
        let bottomColor: Color

        if isCreation {
            topColor = FloatingOrbBrandPalette.clayHighlight.opacity(0.45)
            midColor = FloatingOrbBrandPalette.clay.opacity(0.10)
            bottomColor = FloatingOrbBrandPalette.clayDeep.opacity(0.18)
        } else if state == .approval {
            topColor = FloatingOrbBrandPalette.approvalHighlight.opacity(isDark ? 0.38 : 0.58)
            midColor = FloatingOrbBrandPalette.approvalTint(isDark: isDark).opacity(0.14)
            bottomColor = FloatingOrbBrandPalette.approvalCaustic.opacity(isDark ? 0.28 : 0.36)
        } else {
            topColor = FloatingOrbBrandPalette.highlight.opacity(isDark ? 0.40 : 0.62)
            midColor = FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: false).opacity(0.16)
            bottomColor = FloatingOrbBrandPalette.causticLight.opacity(isDark ? 0.30 : 0.38)
        }

        return Circle()
            .stroke(
                LinearGradient(
                    stops: [
                        .init(color: topColor, location: 0.0),
                        .init(color: midColor, location: 0.48),
                        .init(color: bottomColor, location: 1.0),
                    ],
                    startPoint: UnitPoint(x: 0.18, y: 0.08),
                    endPoint: UnitPoint(x: 0.82, y: 0.92)
                ),
                lineWidth: 0.55 * scale
            )
            .frame(width: bevelDiameter, height: bevelDiameter)
    }

    /// Curved glass optics for non-Creation spheres: upper-left specular dome crescent,
    /// pin-sharp upper-left catchlight dot, and lower-right refractive caustic bounce arc.
    private func curvedGlassOptics(
        diameter: CGFloat,
        scale: CGFloat,
        isDark: Bool
    ) -> some View {
        let isApproval = state == .approval
        let causticColor = isApproval
            ? FloatingOrbBrandPalette.approvalCaustic
            : FloatingOrbBrandPalette.causticLight
        let domeTint = isApproval
            ? FloatingOrbBrandPalette.approvalHighlight
            : FloatingOrbBrandPalette.highlight

        return ZStack {
            // Lower-right refractive caustic bounce arc hugging the inner glass rim.
            Circle()
                .trim(from: 0.03, to: 0.28)
                .stroke(
                    AngularGradient(
                        stops: [
                            .init(color: causticColor.opacity(0.0), location: 0.0),
                            .init(color: causticColor.opacity(isDark ? 0.62 : 0.78), location: 0.50),
                            .init(color: causticColor.opacity(0.0), location: 1.0),
                        ],
                        center: .center,
                        startAngle: .degrees(10.8),
                        endAngle: .degrees(100.8)
                    ),
                    style: StrokeStyle(lineWidth: 2.1 * scale, lineCap: .round)
                )
                .frame(width: max(diameter - 6.5 * scale, 1), height: max(diameter - 6.5 * scale, 1))
                .blur(radius: 1.15 * scale)

            // Upper-left specular dome crescent (rotated -26 deg).
            Ellipse()
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(isDark ? 0.44 : 0.72), location: 0.0),
                            .init(color: domeTint.opacity(isDark ? 0.16 : 0.26), location: 0.46),
                            .init(color: Color.white.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 22.0 * scale, height: 10.4 * scale)
                .rotationEffect(.degrees(-26))
                .offset(x: -5.8 * scale, y: -12.6 * scale)
                .blur(radius: 0.55 * scale)

            // Tiny crisp upper-left catchlight dot.
            Ellipse()
                .fill(Color.white.opacity(isDark ? 0.88 : 0.96))
                .frame(width: 3.4 * scale, height: 2.2 * scale)
                .rotationEffect(.degrees(-28))
                .offset(x: -10.2 * scale, y: -11.4 * scale)
                .blur(radius: 0.20 * scale)
        }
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
            return FloatingOrbBrandPalette.causticSky.opacity(isHovered ? 0.30 : 0.18)
        }
        return FloatingOrbBrandPalette.cobaltRim.opacity(isHovered ? 0.28 : 0.18)
    }

    private static func liquidGlassSpecularGradient(
        isDark: Bool,
        dockedEdge: FloatingOrbDockedEdge,
        state: FloatingOrbVisualState
    ) -> LinearGradient {
        let crestOpacity = isDark ? 0.52 : 0.84
        let reflectionColor = state == .approval
            ? FloatingOrbBrandPalette.approvalCaustic
            : FloatingOrbBrandPalette.causticLight
        let reflectionOpacity = isDark ? 0.36 : 0.44
        let startPoint: UnitPoint = switch dockedEdge {
        case .none:
            UnitPoint(x: 0.26, y: 0.02)
        case .left:
            UnitPoint(x: 0.72, y: 0.08)
        case .right:
            UnitPoint(x: 0.28, y: 0.08)
        }
        let endPoint: UnitPoint = switch dockedEdge {
        case .none:
            UnitPoint(x: 0.76, y: 0.98)
        case .left:
            UnitPoint(x: 0.24, y: 0.92)
        case .right:
            UnitPoint(x: 0.76, y: 0.92)
        }
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(crestOpacity), location: 0.0),
                .init(color: .white.opacity(0.0), location: 0.40),
                .init(color: reflectionColor.opacity(0.0), location: 0.66),
                .init(color: reflectionColor.opacity(reflectionOpacity), location: 1.0),
            ],
            startPoint: startPoint,
            endPoint: endPoint
        )
    }

    private static func textureTopRimGradient(isDark: Bool) -> LinearGradient {
        if isDark {
            return LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.28), location: 0.0),
                    .init(color: FloatingOrbBrandPalette.causticSky.opacity(0.12), location: 0.52),
                    .init(color: FloatingOrbBrandPalette.causticLight.opacity(0.18), location: 1.0),
                ],
                startPoint: UnitPoint(x: 0.25, y: 0.0),
                endPoint: UnitPoint(x: 0.75, y: 1.0)
            )
        }
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(0.62), location: 0.0),
                .init(color: FloatingOrbBrandPalette.azureTop.opacity(0.22), location: 0.52),
                .init(color: FloatingOrbBrandPalette.causticLight.opacity(0.32), location: 1.0),
            ],
            startPoint: UnitPoint(x: 0.25, y: 0.0),
            endPoint: UnitPoint(x: 0.75, y: 1.0)
        )
    }
}
