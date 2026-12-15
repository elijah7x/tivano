import SwiftUI

/// Visual states rendered by the floating conversation orb.
enum FloatingOrbVisualState: String, CaseIterable, Equatable, Sendable {
    case idle
    case working
    case unread
    case approval

    /// Whether the orb displays its external corner status badge.
    var showsBadge: Bool {
        switch self {
        case .unread, .approval:
            true
        case .idle, .working:
            false
        }
    }

    /// Whether the orb animates over time when motion is permitted and unpaused.
    var usesTimeline: Bool {
        switch self {
        case .working, .approval:
            true
        case .idle, .unread:
            false
        }
    }
}

/// Screen-edge docking state for the floating conversation orb.
enum FloatingOrbDockedEdge: String, Codable, Equatable, Sendable {
    case none
    case left
    case right

    var isDocked: Bool {
        self != .none
    }
}

/// Fixed "Clear-Sky Deep Glaze" (晴空深釉) Liquid Glass brand blue palette, Creation coral clay
/// palette, and approval warm amber tokens for the floating orb.
///
/// Intentionally independent of `ThemeManager.spec.accent` so the Liquid Glass and Texture orbs
/// always wear Tivano's sky-azure glaze rather than the active chat accent.
enum FloatingOrbBrandPalette {
    // MARK: - Clear-Sky Deep Glaze (晴空深釉 · Liquid Glass & Texture)

    static let highlight = Color(hex: "#EBF8FF")
    static let skyLight = Color(hex: "#9BBDFB")
    static let azureTop = Color(hex: "#77BAF5")
    static let azureUpper = Color(hex: "#62AAF2")
    static let azureMid = Color(hex: "#4D97EB")
    static let azureGlow = Color(hex: "#3781E2")
    static let azureDeep = Color(hex: "#2F74DB")
    static let cobaltRim = Color(hex: "#2461CC")

    /// Luminous primary azure tuned for dark glass grounds.
    static let darkPrimary = Color(hex: "#6AAAF2")
    static let azureDarkPrimary = darkPrimary

    /// Luminous sky-ice caustic highlights and spherical depth chamber tokens.
    static let causticLight = Color(hex: "#D8F2FF")
    static let causticSky = Color(hex: "#B5E1FF")
    static let deepChamberLight = Color(hex: "#3D88E6")
    static let deepChamberDark = Color(hex: "#163973")
    static let deepSapphire = Color(hex: "#1B4894")

    /// Clear sky-tinted Liquid Glass / Texture washes (replaces neutral grey washes).
    static let lightGlassTint = Color(hex: "#DCEEFF").opacity(0.20)
    static let deepGlassTint = Color(hex: "#12243F").opacity(0.34)

    /// Grounding drop shadow tints for the Liquid Glass sphere.
    static let lightGlassShadow = Color(hex: "#1D4E9E").opacity(0.18)
    static let darkGlassShadow = Color(hex: "#081633").opacity(0.42)

    // MARK: - Creation Warm Coral Clay (创作 · 暖珊瑚红)

    static let clay = Color(hex: "#B5654A")
    static let clayHighlight = Color(hex: "#FFF7F2")
    static let claySoft = Color(hex: "#F2C5B4")
    static let clayUpper = Color(hex: "#CE7E64")
    static let clayDeep = Color(hex: "#914833")
    static let clayChamber = Color(hex: "#E4BAA8")

    // MARK: - Approval Warm Amber (等待确认 · 暖琥珀)

    static let approvalAmber = Color(hex: "#C8943A")
    static let approvalAmberDark = Color(hex: "#D8A44A")
    static let approvalHighlight = Color(hex: "#FFF8DF")
    static let approvalCaustic = Color(hex: "#FFE8B8")
    static let approvalChamberDark = Color(hex: "#523514")

    private static let approvalSoft = Color(hex: "#FFE5B1")
    private static let approvalMid = Color(hex: "#E3B054")
    private static let approvalDeep = Color(hex: "#95642D")

    // MARK: - Prebuilt 3x3 Mesh Node Arrays (Row-Major)

    private static let azureLightNodes: [Color] = [
        azureTop, highlight, azureUpper,
        azureMid, azureUpper, azureGlow,
        cobaltRim, azureDeep, azureMid,
    ]

    private static let azureDarkNodes: [Color] = [
        azureTop, highlight, darkPrimary,
        azureMid, darkPrimary, azureGlow,
        cobaltRim, azureDeep, azureMid,
    ]

    private static let creationClayNodes: [Color] = [
        claySoft, clayHighlight, clayUpper,
        clay, claySoft, clay,
        clayDeep, clayUpper, claySoft,
    ]

    private static let approvalLightNodes: [Color] = [
        approvalSoft, approvalHighlight, approvalMid,
        approvalAmber, approvalMid, approvalAmber,
        approvalDeep, approvalAmber, approvalMid,
    ]

    private static let approvalDarkNodes: [Color] = [
        approvalSoft, approvalHighlight, approvalMid,
        approvalAmberDark, approvalMid, approvalAmber,
        approvalDeep, approvalAmberDark, approvalMid,
    ]

    // MARK: - 9-Node 3x3 MeshGradient Helpers

    /// Nine row-major colors for a 3×3 `MeshGradient` in Light appearance.
    static func azureLight() -> [Color] {
        azureLightNodes
    }

    /// Nine row-major colors for a 3×3 `MeshGradient` in Dark appearance.
    static func azureDark() -> [Color] {
        azureDarkNodes
    }

    /// Nine row-major colors for a 3×3 `MeshGradient` in the Creation theme.
    static func creationClay() -> [Color] {
        creationClayNodes
    }

    /// Nine row-major colors for the soft warm-amber micro-core in `.approval`.
    static func approvalMesh(isDark: Bool) -> [Color] {
        isDark ? approvalDarkNodes : approvalLightNodes
    }

    /// Primary core / ring / unread-badge hue for the active appearance.
    static func primaryTint(isDark: Bool, isCreation: Bool) -> Color {
        if isCreation { return clay }
        return isDark ? darkPrimary : azureMid
    }

    /// Specular dew glint hue for the active appearance.
    static func glint(isCreation: Bool) -> Color {
        isCreation ? clayHighlight : highlight
    }

    /// Approval ring and badge hue for the active appearance.
    static func approvalTint(isDark: Bool) -> Color {
        isDark ? approvalAmberDark : approvalAmber
    }
}
