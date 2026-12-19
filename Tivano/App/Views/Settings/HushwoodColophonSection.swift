import AppKit
import SwiftUI

/// Frameless monochrome totem that crossfades smoothly to its color variant on hover.
struct ColophonTotem: View {
    let monochromeAsset: String
    let colorAsset: String
    let size: CGFloat
    let isHovering: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Image(monochromeAsset)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(Chrome.primaryText.opacity(0.84))
                .opacity(isHovering ? 0 : 1)
            Image(colorAsset)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(isHovering ? 1 : 0)
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isHovering)
        .accessibilityHidden(true)
    }
}

/// Standalone, host-agnostic Hushwood studio page shared across all Hushwood apps.
struct HushwoodStudioPage: View {
    @Environment(\.openURL) private var openURL
    @State private var isBrandHovering = false
    @State private var isContactPopoverPresented = false

    private static let websiteURL = URL(string: "https://hushwood.io/")!
    private static let emailAddress = "desk@hushwood.io"
    private static let mailtoURL = URL(string: "mailto:desk@hushwood.io")!

    fileprivate struct PeerTool: Identifiable, Sendable {
        let id: String
        let name: String
        let detail: String
        let url: URL
        let monochromeAsset: String
        let colorAsset: String
    }

    private static let peerTools: [PeerTool] = [
        PeerTool(
            id: "tivano",
            name: "Tivano",
            detail: "Native macOS multi-agent workbench: let agents work, keep judgement yours",
            url: URL(string: "https://hushwood.io/tivano/")!,
            monochromeAsset: "FamilyTotemTivano",
            colorAsset: "FamilyTotemTivanoColor"
        ),
        PeerTool(
            id: "token-taken",
            name: "Token Taken",
            detail: "A styled token dashboard to see where it went, reflect, and share",
            url: URL(string: "https://hushwood.io/token-taken/")!,
            monochromeAsset: "FamilyTotemTokenTaken",
            colorAsset: "FamilyTotemTokenTakenColor"
        ),
        PeerTool(
            id: "turna",
            name: "Turna",
            detail: "Menu bar account switcher focused purely on core AI providers",
            url: URL(string: "https://hushwood.io/turna/")!,
            monochromeAsset: "FamilyTotemTurna",
            colorAsset: "FamilyTotemTurnaColor"
        ),
        PeerTool(
            id: "markode",
            name: "Markode",
            detail: "Stage edit ideas on the fly and pass them cleanly to any agent",
            url: URL(string: "https://hushwood.io/markode/")!,
            monochromeAsset: "FamilyTotemMarkode",
            colorAsset: "FamilyTotemMarkodeColor"
        ),
        PeerTool(
            id: "beread",
            name: "BeRead",
            detail: "Calm reader for the AI era, built to focus and revise with AI",
            url: URL(string: "https://hushwood.io/beread/")!,
            monochromeAsset: "FamilyTotemBeRead",
            colorAsset: "FamilyTotemBeReadColor"
        ),
        PeerTool(
            id: "haustyle",
            name: "Haustyle",
            detail: "Curate your taste as a lasting asset, and co-create with AI in it",
            url: URL(string: "https://hushwood.io/haustyle/")!,
            monochromeAsset: "FamilyTotemHaustyle",
            colorAsset: "FamilyTotemHaustyleColor"
        ),
        PeerTool(
            id: "jing",
            name: "Jing",
            detail: "An unhurried, zen-minded macOS cleaner and uninstaller",
            url: URL(string: "https://hushwood.io/jing/")!,
            monochromeAsset: "FamilyTotemJing",
            colorAsset: "FamilyTotemJingColor"
        ),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HushwoodForestBackdrop()
                .frame(maxWidth: .infinity)
                .frame(height: 104)
                .padding(.horizontal, -12)

            headerRow
                .padding(.top, -10)

            Text(verbatim: Chrome.localized("An open-source studio crafting small, thoughtful tools to make everyday creation simpler and calmer."))
                .font(.ui(size: 15))
                .foregroundStyle(Chrome.primaryText.opacity(0.78))
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)

            Text(verbatim: Chrome.localized("Open-source tools"))
                .font(.ui(.caption, weight: .medium))
                .foregroundStyle(Chrome.secondaryText.opacity(0.72))
                .padding(.top, 28)
                .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Self.peerTools) { tool in
                    HushwoodPeerToolRow(tool: tool) {
                        openURL(tool.url)
                    }
                }
            }
            .padding(.horizontal, -10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                openURL(Self.websiteURL)
            } label: {
                HStack(spacing: 11) {
                    Image("HushwoodBrandSeal")
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                    Image("HushwoodWordmark")
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(height: 21)
                }
                .foregroundStyle(Chrome.primaryText.opacity(isBrandHovering ? 1 : 0.90))
                .contentShape(.rect)
                .animation(Chrome.hover, value: isBrandHovering)
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .onHover { hovering in
                guard isBrandHovering != hovering else { return }
                isBrandHovering = hovering
            }
            .help(Text(verbatim: "hushwood.io"))
            .accessibilityLabel(Text(verbatim: "hushwood"))

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                ColophonSketchPillButton(
                    title: "Visit website",
                    iconAsset: "HushwoodCircleGo",
                    isActive: false,
                    sketchVariant: 0
                ) {
                    openURL(Self.websiteURL)
                }
                .help(Text(verbatim: "hushwood.io"))

                ColophonSketchPillButton(
                    title: "Contact",
                    iconAsset: "HushwoodCircleMail",
                    isActive: isContactPopoverPresented,
                    sketchVariant: 1
                ) {
                    isContactPopoverPresented.toggle()
                }
                .help(Text(verbatim: Self.emailAddress))
                .anchoredPopover(isPresented: $isContactPopoverPresented, arrowEdge: .bottom) {
                    HushwoodContactPopover(
                        emailAddress: Self.emailAddress,
                        mailtoURL: Self.mailtoURL,
                        onDismiss: { isContactPopoverPresented = false }
                    )
                }
            }
        }
    }
}

/// Transparent-ground studio action framed by a delicate hand-sketched graphite/ink loop
/// matching the pine horizon's brushwork (zero heavy solid pill blocks).
private struct ColophonSketchPillButton: View {
    let title: String
    let iconAsset: String
    let isActive: Bool
    let sketchVariant: Int
    let action: () -> Void

    @State private var isHovering = false

    private var isHighlighted: Bool { isHovering || isActive }

    var body: some View {
        let shape = Capsule(style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                Text(verbatim: Chrome.localized(title))
                    .font(.ui(.subheadline, weight: .medium))
                    .foregroundStyle(Chrome.primaryText.opacity(isHighlighted ? 0.96 : 0.82))
                    .lineLimit(1)
                Image(iconAsset)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 14.5, height: 14.5)
                    .foregroundStyle(Chrome.primaryText.opacity(isHighlighted ? 0.78 : 0.46))
                    .accessibilityHidden(true)
            }
            .padding(.leading, 13)
            .padding(.trailing, 9)
            .frame(height: 29)
            .background {
                if isHighlighted {
                    shape.fill(Chrome.overlay(0.042))
                }
            }
            .overlay {
                SketchPillOutline(variant: sketchVariant, isHighlighted: isHighlighted)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .animation(Chrome.hover, value: isHighlighted)
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
    }
}

/// Delicate double-pass hand-sketched ink loop with subtle organic wobble and tapered overlap,
/// evoking a fine pencil or fountain-pen flourish rather than a machined capsule border.
private struct SketchPillOutline: View {
    let variant: Int
    let isHighlighted: Bool

    var body: some View {
        Canvas { context, size in
            guard size.width > 12, size.height > 12 else { return }
            let primaryInk = Chrome.primaryText.opacity(isHighlighted ? 0.44 : 0.23)
            let secondaryInk = Chrome.primaryText.opacity(isHighlighted ? 0.20 : 0.09)

            let primaryPath = sketchedLoop(
                in: CGRect(origin: .zero, size: size).insetBy(dx: 1.2, dy: 1.2),
                seed: variant == 0 ? 17 : 53,
                amplitude: 0.55,
                overshoot: 0.055
            )
            let echoPath = sketchedLoop(
                in: CGRect(origin: .zero, size: size).insetBy(dx: 1.9, dy: 1.7),
                seed: variant == 0 ? 89 : 131,
                amplitude: 0.75,
                overshoot: 0.025
            )

            context.stroke(
                primaryPath,
                with: .color(primaryInk),
                style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                echoPath,
                with: .color(secondaryInk),
                style: StrokeStyle(lineWidth: 0.55, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func sketchedLoop(in rect: CGRect, seed: Int, amplitude: CGFloat, overshoot: CGFloat) -> Path {
        let r = min(rect.height * 0.5, rect.width * 0.5)
        let straight = max(0, rect.width - 2 * r)
        let arcLen = CGFloat.pi * r
        let perimeter = 2 * straight + 2 * arcLen
        guard perimeter > 1 else { return Path() }

        let steps = 56
        let total = 1.0 + overshoot
        let startOffset: CGFloat = variant == 0 ? 0.08 : 0.56
        let s = CGFloat(seed)

        func pointOnCapsule(u rawU: CGFloat) -> (CGPoint, CGPoint) {
            let u = rawU.truncatingRemainder(dividingBy: 1.0)
            var d = (u < 0 ? u + 1.0 : u) * perimeter
            let cxL = rect.minX + r
            let cxR = rect.maxX - r
            let cy = rect.midY

            if d <= straight {
                let x = cxL + d
                return (CGPoint(x: x, y: rect.minY), CGPoint(x: 0, y: -1))
            }
            d -= straight
            if d <= arcLen {
                let a = -CGFloat.pi * 0.5 + (d / arcLen) * CGFloat.pi
                return (CGPoint(x: cxR + cos(a) * r, y: cy + sin(a) * r), CGPoint(x: cos(a), y: sin(a)))
            }
            d -= arcLen
            if d <= straight {
                let x = cxR - d
                return (CGPoint(x: x, y: rect.maxY), CGPoint(x: 0, y: 1))
            }
            d -= straight
            let a = CGFloat.pi * 0.5 + (d / arcLen) * CGFloat.pi
            return (CGPoint(x: cxL + cos(a) * r, y: cy + sin(a) * r), CGPoint(x: cos(a), y: sin(a)))
        }

        var path = Path()
        for i in 0...steps {
            let frac = CGFloat(i) / CGFloat(steps)
            let u = startOffset + frac * total
            let (pt, normal) = pointOnCapsule(u: u)
            // Organic low-frequency hand wobble + subtle drift at loop closure
            let w1 = sin(frac * 6.28318 * 2.0 + s * 0.7) * 0.55
            let w2 = cos(frac * 6.28318 * 5.0 + s * 1.3) * 0.28
            let endLift = frac > 0.88 ? (frac - 0.88) * 3.8 : 0
            let offset = (w1 + w2) * amplitude + endLift * (variant == 0 ? 0.55 : -0.55)
            let p = CGPoint(x: pt.x + normal.x * offset, y: pt.y + normal.y * offset)
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        return path
    }
}

private struct HushwoodContactPopover: View {
    let emailAddress: String
    let mailtoURL: URL
    let onDismiss: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: Chrome.localized("Studio inbox"))
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                Text(verbatim: emailAddress)
                    .font(.ui(.body, weight: .medium).monospacedDigit())
                    .foregroundStyle(Chrome.primaryText)
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                Button(Chrome.localized("Write email")) {
                    openURL(mailtoURL)
                    onDismiss()
                }
                .chromePillButton(prominent: true)

                Button(Chrome.localized(didCopy ? "Copied" : "Copy address")) {
                    copyAddress()
                }
                .chromePillButton()
            }
        }
        .padding(14)
        .frame(width: 248, alignment: .leading)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(emailAddress, forType: .string)
        didCopy = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            didCopy = false
            copyResetTask = nil
        }
    }
}

private struct HushwoodPeerToolRow: View {
    let tool: HushwoodStudioPage.PeerTool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                ColophonTotem(
                    monochromeAsset: tool.monochromeAsset,
                    colorAsset: tool.colorAsset,
                    size: 24,
                    isHovering: isHovering
                )

                Text(verbatim: tool.name)
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .frame(width: 100, alignment: .leading)

                Text(verbatim: Chrome.localized(tool.detail))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image("HushwoodCircleGo")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(Chrome.primaryText.opacity(isHovering ? 0.64 : 0.18))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isHovering {
                    shape.fill(Chrome.overlay(0.05))
                }
            }
            .contentShape(shape)
            .animation(Chrome.hover, value: isHovering)
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .help(Text(verbatim: tool.url.absoluteString.replacingOccurrences(of: "https://", with: "")))
    }
}
