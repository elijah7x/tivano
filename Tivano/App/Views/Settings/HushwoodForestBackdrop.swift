import AppKit
import SwiftUI

/// Borderless, transparent-ground hand-drawn ink & graphite pine valley sketch horizon.
/// Renders once per quantized pixel size and color scheme into an offscreen NSImage with zero timers,
/// animations, or idle CPU, letting Tivano's Liquid Glass wallpaper shine directly through.
struct HushwoodForestBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if size.width > 1, size.height > 1 {
                let image = RenderCache.image(
                    for: size,
                    scale: max(1, displayScale),
                    isDark: colorScheme == .dark
                )
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .accessibilityHidden(true)
            } else {
                Color.clear
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Renders a deterministic, borderless hand-sketched pine valley horizon on a transparent canvas.
    static func renderImage(size: CGSize, scale: CGFloat, isDark: Bool) -> NSImage {
        let clampedScale = max(1, scale)
        let width = max(1, size.width)
        let height = max(1, size.height)
        let pixelWidth = max(1, Int((width * clampedScale).rounded()))
        let pixelHeight = max(1, Int((height * clampedScale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return NSImage(size: CGSize(width: width, height: height))
        }

        // Start from a 100% transparent ground (alpha = 0) with zero background wash.
        ctx.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Flip to top-left origin in logical points.
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: CGFloat(pixelWidth) / width, y: -CGFloat(pixelHeight) / height)

        let palette = Palette(isDark: isDark)
        var rng = SeededRNG(seed: 81_573)

        drawFarValleyLayer(in: ctx, width: width, height: height, palette: palette, rng: &rng)
        drawMidValleyLayer(in: ctx, width: width, height: height, palette: palette, rng: &rng)
        drawNearFlankLayer(in: ctx, width: width, height: height, palette: palette, rng: &rng)
        drawDriftingLeaf(in: ctx, colorSpace: colorSpace, width: width, height: height, palette: palette)
        applyFourEdgeFeatherMask(in: ctx, colorSpace: colorSpace, width: width, height: height)

        guard let cgImage = ctx.makeImage() else {
            return NSImage(size: CGSize(width: width, height: height))
        }
        return NSImage(cgImage: cgImage, size: CGSize(width: width, height: height))
    }
}

// MARK: - Offscreen cache

@MainActor
private enum RenderCache {
    private struct Key: Hashable {
        let pixelWidth: Int
        let pixelHeight: Int
        let isDark: Bool
    }

    private static let maxEntries = 8
    private static let pixelQuantum = 4
    private static var entries: [Key: NSImage] = [:]
    private static var order: [Key] = []

    static func image(for size: CGSize, scale: CGFloat, isDark: Bool) -> NSImage {
        let rawW = max(1, Int((size.width * scale).rounded()))
        let rawH = max(1, Int((size.height * scale).rounded()))
        let qW = max(pixelQuantum, ((rawW + pixelQuantum / 2) / pixelQuantum) * pixelQuantum)
        let qH = max(pixelQuantum, ((rawH + pixelQuantum / 2) / pixelQuantum) * pixelQuantum)
        let key = Key(pixelWidth: qW, pixelHeight: qH, isDark: isDark)

        if let cached = entries[key] {
            return cached
        }

        let quantizedSize = CGSize(width: CGFloat(qW) / scale, height: CGFloat(qH) / scale)
        let rendered = HushwoodForestBackdrop.renderImage(size: quantizedSize, scale: scale, isDark: isDark)

        if order.count >= maxEntries, let evicted = order.first {
            order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        entries[key] = rendered
        order.append(key)
        return rendered
    }
}

// MARK: - Deterministic PRNG

private struct SeededRNG {
    private var state: UInt32

    init(seed: UInt32) {
        self.state = seed
    }

    mutating func next() -> Double {
        state = state &* 1_664_525 &+ 1_013_904_223
        return Double(state) / 4_294_967_296.0
    }

    mutating func nextCGFloat() -> CGFloat {
        CGFloat(next())
    }
}

// MARK: - Palette

private struct Palette {
    let isDark: Bool
    let inkHex: UInt32

    let farAlpha: CGFloat
    let farHatchAlpha: CGFloat

    let midAlpha: CGFloat
    let midHatchAlpha: CGFloat

    let nearAlpha: CGFloat
    let nearHatchAlpha: CGFloat

    let leafContourHex: UInt32
    let leafContourAlpha: CGFloat
    let leafVeinAlpha: CGFloat
    let breezeAlpha: CGFloat

    init(isDark: Bool) {
        self.isDark = isDark
        if isDark {
            // Soft moonlit silver-sage ink (#D4E7E4 at layered alphas 0.14–0.34)
            inkHex = 0xD4E7E4
            farAlpha = 0.15
            farHatchAlpha = 0.10
            midAlpha = 0.24
            midHatchAlpha = 0.14
            nearAlpha = 0.34
            nearHatchAlpha = 0.16
            leafContourHex = 0xE6D5B8
            leafContourAlpha = 0.44
            leafVeinAlpha = 0.36
            breezeAlpha = 0.22
        } else {
            // Quiet pine-graphite ink (#1F3C3A at layered alphas 0.14–0.36)
            inkHex = 0x1F3C3A
            farAlpha = 0.16
            farHatchAlpha = 0.10
            midAlpha = 0.26
            midHatchAlpha = 0.15
            nearAlpha = 0.36
            nearHatchAlpha = 0.18
            leafContourHex = 0x4A3A26
            leafContourAlpha = 0.46
            leafVeinAlpha = 0.38
            breezeAlpha = 0.24
        }
    }

    func ink(alpha: CGFloat) -> CGColor {
        rgba(inkHex, alpha: alpha)
    }
}

private func rgba(_ hex: UInt32, alpha: CGFloat) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: alpha
    )
}

// MARK: - Sketch Layers

private extension HushwoodForestBackdrop {
    static func valleyY(
        x: CGFloat,
        width w: CGFloat,
        height h: CGFloat,
        center: CGFloat,
        baseY: CGFloat,
        flankRise: CGFloat,
        exponent: CGFloat = 1.52,
        phase: CGFloat
    ) -> CGFloat {
        let u = x / max(w, 1)
        let span = u < center ? max(center, 0.001) : max(1.0 - center, 0.001)
        let d = min(1.0, abs(u - center) / span)
        let rise = flankRise * pow(d, exponent)
        let harmonic = 0.020 * sin(9.2 * u + phase)
            + 0.010 * sin(21.5 * u + phase * 1.7)
            + 0.004 * sin(46.0 * u + phase * 0.85)
        return h * (baseY - rise - harmonic)
    }

    /// Far overlapping valley ridge: delicate broken graphite contour + sparse distant pines.
    static func drawFarValleyLayer(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        palette: Palette,
        rng: inout SeededRNG
    ) {
        let ridge: (CGFloat) -> CGFloat = { x in
            valleyY(
                x: x,
                width: w,
                height: h,
                center: 0.515,
                baseY: 0.68,
                flankRise: 0.35,
                exponent: 1.56,
                phase: 1.15
            )
        }

        drawSketchedContour(
            in: ctx,
            xStart: 0,
            xEnd: w,
            width: w,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.farAlpha,
            minLineWidth: 0.60,
            maxLineWidth: 0.84,
            centerSoftening: 0.42,
            edgeFadeRange: nil,
            rng: &rng
        )

        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.03,
            xEnd: w * 0.37,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.farHatchAlpha,
            slopeSign: 1,
            minLength: 4.0,
            maxLength: 8.5,
            spacing: 8.5,
            rng: &rng
        )
        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.63,
            xEnd: w * 0.97,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.farHatchAlpha,
            slopeSign: -1,
            minLength: 4.0,
            maxLength: 8.5,
            spacing: 8.5,
            rng: &rng
        )

        // Sparse distant wispy pines along the far flanks
        let farAnchors: [(u: CGFloat, hFrac: CGFloat)] = [
            (0.065, 0.20), (0.112, 0.22), (0.168, 0.18), (0.232, 0.16), (0.295, 0.13), (0.352, 0.11),
            (0.648, 0.11), (0.706, 0.135), (0.768, 0.165), (0.832, 0.185), (0.888, 0.215), (0.935, 0.20),
        ]
        for anchor in farAnchors {
            let px = (anchor.u + (rng.nextCGFloat() - 0.5) * 0.018) * w
            let treeH = h * anchor.hFrac * (0.82 + 0.34 * rng.nextCGFloat())
            drawSketchedPine(
                in: ctx,
                x: px,
                baseY: ridge(px) + 1.5,
                height: treeH,
                inkHex: palette.inkHex,
                baseAlpha: palette.farAlpha * 1.05,
                breadthScale: 0.92,
                detailLevel: 0,
                rng: &rng
            )
        }
    }

    /// Primary mid valley contour: organically wobbled ink stroke, dry-brush slope hatching,
    /// and sparse feathery pines rising toward the outer flanks while keeping the center open.
    static func drawMidValleyLayer(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        palette: Palette,
        rng: inout SeededRNG
    ) {
        let ridge: (CGFloat) -> CGFloat = { x in
            valleyY(
                x: x,
                width: w,
                height: h,
                center: 0.488,
                baseY: 0.78,
                flankRise: 0.41,
                exponent: 1.48,
                phase: 4.45
            )
        }

        drawSketchedContour(
            in: ctx,
            xStart: 0,
            xEnd: w,
            width: w,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.midAlpha,
            minLineWidth: 0.70,
            maxLineWidth: 1.06,
            centerSoftening: 0.32,
            edgeFadeRange: nil,
            rng: &rng
        )

        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.02,
            xEnd: w * 0.40,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.midHatchAlpha,
            slopeSign: 1,
            minLength: 5.5,
            maxLength: 12.5,
            spacing: 7.2,
            rng: &rng
        )
        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.60,
            xEnd: w * 0.98,
            ridgeLine: ridge,
            inkHex: palette.inkHex,
            baseAlpha: palette.midHatchAlpha,
            slopeSign: -1,
            minLength: 5.5,
            maxLength: 12.5,
            spacing: 7.2,
            rng: &rng
        )

        // Sparse feathery mid-slope pines: taller toward flanks, delicate toward valley center.
        let midAnchors: [(u: CGFloat, hFrac: CGFloat)] = [
            // Left slope
            (0.050, 0.42), (0.098, 0.38), (0.145, 0.34), (0.198, 0.29),
            (0.252, 0.24), (0.308, 0.19), (0.365, 0.14),
            // Right slope
            (0.635, 0.145), (0.692, 0.195), (0.748, 0.245), (0.802, 0.295),
            (0.855, 0.345), (0.902, 0.385), (0.950, 0.42),
        ]
        for anchor in midAnchors {
            let px = (anchor.u + (rng.nextCGFloat() - 0.5) * 0.016) * w
            let treeH = h * anchor.hFrac * (0.84 + 0.30 * rng.nextCGFloat())
            drawSketchedPine(
                in: ctx,
                x: px,
                baseY: ridge(px) + 2.0,
                height: treeH,
                inkHex: palette.inkHex,
                baseAlpha: palette.midAlpha * 1.06,
                breadthScale: 0.96,
                detailLevel: 1,
                rng: &rng
            )
        }
    }

    /// Foreground flank shoulders & taller slender calligraphic pines framing left & right edges,
    /// tapering gently out into open air well before the center valley.
    static func drawNearFlankLayer(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        palette: Palette,
        rng: inout SeededRNG
    ) {
        let leftShoulder: (CGFloat) -> CGFloat = { x in
            let u = x / max(w, 1)
            let t = max(0, min(1, (0.35 - u) / 0.35))
            let wave = 0.015 * sin(16.0 * u + 2.1) + 0.006 * sin(37.0 * u + 0.7)
            return h * (0.89 - 0.33 * pow(t, 1.45) - wave)
        }

        let rightShoulder: (CGFloat) -> CGFloat = { x in
            let u = x / max(w, 1)
            let t = max(0, min(1, (u - 0.65) / 0.35))
            let wave = 0.015 * sin(16.0 * u + 5.2) + 0.006 * sin(37.0 * u + 3.4)
            return h * (0.89 - 0.34 * pow(t, 1.45) - wave)
        }

        drawSketchedContour(
            in: ctx,
            xStart: 0,
            xEnd: w * 0.35,
            width: w,
            ridgeLine: leftShoulder,
            inkHex: palette.inkHex,
            baseAlpha: palette.nearAlpha,
            minLineWidth: 0.76,
            maxLineWidth: 1.15,
            centerSoftening: 0.0,
            edgeFadeRange: (fadeStart: w * 0.24, fadeEnd: w * 0.35),
            rng: &rng
        )
        drawSketchedContour(
            in: ctx,
            xStart: w * 0.65,
            xEnd: w,
            width: w,
            ridgeLine: rightShoulder,
            inkHex: palette.inkHex,
            baseAlpha: palette.nearAlpha,
            minLineWidth: 0.76,
            maxLineWidth: 1.15,
            centerSoftening: 0.0,
            edgeFadeRange: (fadeStart: w * 0.76, fadeEnd: w * 0.65),
            rng: &rng
        )

        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.02,
            xEnd: w * 0.27,
            ridgeLine: leftShoulder,
            inkHex: palette.inkHex,
            baseAlpha: palette.nearHatchAlpha,
            slopeSign: 1,
            minLength: 5.0,
            maxLength: 11.5,
            spacing: 7.8,
            rng: &rng
        )
        drawSlopeHatching(
            in: ctx,
            xStart: w * 0.73,
            xEnd: w * 0.98,
            ridgeLine: rightShoulder,
            inkHex: palette.inkHex,
            baseAlpha: palette.nearHatchAlpha,
            slopeSign: -1,
            minLength: 5.0,
            maxLength: 11.5,
            spacing: 7.8,
            rng: &rng
        )

        // Slender calligraphic foreground pines anchoring the outer flanks
        let leftPines: [(u: CGFloat, hFrac: CGFloat)] = [
            (0.074, 0.64),
            (0.128, 0.54),
            (0.186, 0.42),
            (0.248, 0.30),
        ]
        for spec in leftPines {
            let px = (spec.u + (rng.nextCGFloat() - 0.5) * 0.012) * w
            let treeH = h * spec.hFrac * (0.92 + 0.14 * rng.nextCGFloat())
            drawSketchedPine(
                in: ctx,
                x: px,
                baseY: leftShoulder(px) + 2.5,
                height: treeH,
                inkHex: palette.inkHex,
                baseAlpha: palette.nearAlpha,
                breadthScale: 0.88,
                detailLevel: 2,
                rng: &rng
            )
        }

        let rightPines: [(u: CGFloat, hFrac: CGFloat)] = [
            (0.752, 0.30),
            (0.814, 0.43),
            (0.872, 0.55),
            (0.926, 0.65),
        ]
        for spec in rightPines {
            let px = (spec.u + (rng.nextCGFloat() - 0.5) * 0.012) * w
            let treeH = h * spec.hFrac * (0.92 + 0.14 * rng.nextCGFloat())
            drawSketchedPine(
                in: ctx,
                x: px,
                baseY: rightShoulder(px) + 2.5,
                height: treeH,
                inkHex: palette.inkHex,
                baseAlpha: palette.nearAlpha,
                breadthScale: 0.88,
                detailLevel: 2,
                rng: &rng
            )
        }
    }

    // MARK: - Hand-sketched stroke primitives

    /// Organically wobbled hand-sketched graphite/ink contour with variable pressure (0.6–1.15pt),
    /// natural pencil lift-offs, and a whisper-light secondary echo pass.
    static func drawSketchedContour(
        in ctx: CGContext,
        xStart: CGFloat,
        xEnd: CGFloat,
        width w: CGFloat,
        ridgeLine: (CGFloat) -> CGFloat,
        inkHex: UInt32,
        baseAlpha: CGFloat,
        minLineWidth: CGFloat,
        maxLineWidth: CGFloat,
        centerSoftening: CGFloat,
        edgeFadeRange: (fadeStart: CGFloat, fadeEnd: CGFloat)?,
        rng: inout SeededRNG
    ) {
        guard xEnd > xStart else { return }

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let step: CGFloat = 4.2
        var x = xStart
        var prevPt = CGPoint(x: x, y: ridgeLine(x) + (rng.nextCGFloat() - 0.5) * 0.9)
        var prevEchoPt = CGPoint(x: x, y: prevPt.y + 0.95 + (rng.nextCGFloat() - 0.5) * 0.9)

        while x < xEnd {
            let segLen = step * (0.78 + 0.48 * rng.nextCGFloat())
            let nextX = min(xEnd, x + segLen)
            let midX = (x + nextX) * 0.5
            let u = midX / max(w, 1)

            let wobble = (rng.nextCGFloat() - 0.5) * 1.15
            let nextPt = CGPoint(x: nextX, y: ridgeLine(nextX) + wobble)
            let nextEchoPt = CGPoint(
                x: nextX,
                y: nextPt.y + 0.85 + (rng.nextCGFloat() - 0.5) * 1.2
            )

            // Soften subtly across the open valley center so the mist breathes.
            let centerDist = abs(u - 0.5) / 0.5
            let centerWeight = 1.0 - centerSoftening * pow(max(0, 1.0 - centerDist * 1.6), 1.5)

            // Optional smooth taper at open ends of foreground shoulders.
            var endWeight: CGFloat = 1.0
            if let range = edgeFadeRange {
                let denom = range.fadeEnd - range.fadeStart
                if abs(denom) > 0.001 {
                    let t = (midX - range.fadeStart) / denom
                    if t > 0 {
                        endWeight = max(0, 1.0 - min(1, t))
                    }
                }
            }

            let weight = centerWeight * endWeight
            if weight > 0.02 {
                // Organic pencil lift-off probability (slightly more airy across center mist)
                let liftThreshold: CGFloat = 0.055 + (1.0 - centerDist) * 0.075
                let pressureWave = 0.5 + 0.5 * sin(u * 26.0 + 0.8) * cos(u * 11.0)
                let pressure = min(1.0, max(0.0, pressureWave * 0.65 + rng.nextCGFloat() * 0.35))

                if rng.nextCGFloat() > liftThreshold {
                    let strokeWidth = minLineWidth + (maxLineWidth - minLineWidth) * pressure
                    let strokeAlpha = baseAlpha * weight * (0.70 + 0.30 * pressure)
                    ctx.setStrokeColor(rgba(inkHex, alpha: strokeAlpha))
                    ctx.setLineWidth(strokeWidth)
                    ctx.beginPath()
                    ctx.move(to: prevPt)
                    ctx.addLine(to: nextPt)
                    ctx.strokePath()
                }

                // Faint graphite tooth echo stroke
                if rng.nextCGFloat() > 0.28 {
                    let echoWidth = max(0.45, minLineWidth * (0.68 + 0.22 * rng.nextCGFloat()))
                    let echoAlpha = baseAlpha * weight * (0.28 + 0.18 * rng.nextCGFloat())
                    ctx.setStrokeColor(rgba(inkHex, alpha: echoAlpha))
                    ctx.setLineWidth(echoWidth)
                    ctx.beginPath()
                    ctx.move(to: prevEchoPt)
                    ctx.addLine(to: nextEchoPt)
                    ctx.strokePath()
                }
            }

            prevPt = nextPt
            prevEchoPt = nextEchoPt
            x = nextX
        }

        ctx.restoreGState()
    }

    /// Whisper-light diagonal dry-brush pencil hatching just beneath a ridge crest that fades out
    /// rapidly into open air.
    static func drawSlopeHatching(
        in ctx: CGContext,
        xStart: CGFloat,
        xEnd: CGFloat,
        ridgeLine: (CGFloat) -> CGFloat,
        inkHex: UInt32,
        baseAlpha: CGFloat,
        slopeSign: CGFloat,
        minLength: CGFloat,
        maxLength: CGFloat,
        spacing: CGFloat,
        rng: inout SeededRNG
    ) {
        guard xEnd > xStart else { return }

        ctx.saveGState()
        ctx.setLineCap(.round)

        var x = xStart + rng.nextCGFloat() * spacing * 0.5
        while x < xEnd {
            // Natural sketchbook clustering: skip occasional stretches for airy rhythm
            if rng.nextCGFloat() > 0.24 {
                let progress = (x - xStart) / max(1, xEnd - xStart)
                let flankStrength = slopeSign > 0 ? (1.0 - progress * 0.55) : (0.45 + progress * 0.55)
                let len = (minLength + (maxLength - minLength) * rng.nextCGFloat()) * flankStrength
                let angle = (58.0 + rng.nextCGFloat() * 16.0) * .pi / 180.0
                let dx = slopeSign * cos(angle) * len
                let dy = sin(angle) * len
                let startY = ridgeLine(x) + 1.1 + rng.nextCGFloat() * 2.0
                let bend = (rng.nextCGFloat() - 0.5) * 1.1

                // Three micro-segments tapering rapidly in alpha & stroke width into open air
                let p0 = CGPoint(x: x, y: startY)
                let p1 = CGPoint(x: x + dx * 0.36 + bend * 0.3, y: startY + dy * 0.36)
                let p2 = CGPoint(x: x + dx * 0.70 + bend * 0.7, y: startY + dy * 0.70)
                let p3 = CGPoint(x: x + dx + bend, y: startY + dy)

                let jitterAlpha = 0.72 + 0.28 * rng.nextCGFloat()
                let segments: [(CGPoint, CGPoint, CGFloat, CGFloat)] = [
                    (p0, p1, baseAlpha * jitterAlpha * 0.95, 0.58),
                    (p1, p2, baseAlpha * jitterAlpha * 0.52, 0.46),
                    (p2, p3, baseAlpha * jitterAlpha * 0.20, 0.36),
                ]
                for (a, b, alpha, lineWidth) in segments {
                    ctx.setStrokeColor(rgba(inkHex, alpha: alpha))
                    ctx.setLineWidth(lineWidth)
                    ctx.beginPath()
                    ctx.move(to: a)
                    ctx.addLine(to: b)
                    ctx.strokePath()
                }
            }

            x += spacing * (0.65 + 0.85 * rng.nextCGFloat())
        }

        ctx.restoreGState()
    }

    /// Sparse, feathery hand-sketched pine built purely from calligraphic trunk strokes and wispy
    /// drooping bough & needle strokes — zero solid blobs.
    static func drawSketchedPine(
        in ctx: CGContext,
        x: CGFloat,
        baseY: CGFloat,
        height h: CGFloat,
        inkHex: UInt32,
        baseAlpha: CGFloat,
        breadthScale: CGFloat,
        detailLevel: Int,
        rng: inout SeededRNG
    ) {
        guard h > 6 else { return }

        let lean = h * (rng.nextCGFloat() - 0.5) * 0.085
        let breadth = h * (0.175 + rng.nextCGFloat() * 0.055) * breadthScale
        let treeAlpha = baseAlpha * (0.80 + 0.20 * rng.nextCGFloat())

        ctx.saveGState()
        ctx.translateBy(x: x, y: baseY)
        ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: -lean / h, d: 1, tx: 0, ty: 0))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // 1. Tapered calligraphic trunk drawn in gentle wobbled segments
        let trunkSegments = detailLevel >= 2 ? 5 : 3
        let trunkSway = (rng.nextCGFloat() - 0.5) * h * 0.032
        var prevTrunkPt = CGPoint(x: 0, y: -h)
        for seg in 1...trunkSegments {
            let t = CGFloat(seg) / CGFloat(trunkSegments)
            let y = -h * (1.0 - t)
            let swayX = sin(t * .pi) * trunkSway + (rng.nextCGFloat() - 0.5) * 0.45
            let nextPt = CGPoint(x: swayX, y: y)
            let width = 0.42 + (detailLevel >= 2 ? 0.62 : 0.44) * t
            let segAlpha = treeAlpha * (seg == trunkSegments ? 0.68 : 0.92)
            ctx.setStrokeColor(rgba(inkHex, alpha: segAlpha))
            ctx.setLineWidth(width)
            ctx.beginPath()
            ctx.move(to: prevTrunkPt)
            ctx.addLine(to: nextPt)
            ctx.strokePath()
            prevTrunkPt = nextPt
        }

        // 2. Delicate feathery leader whiskers near the crown apex
        let crownFlicks = detailLevel >= 1 ? 4 : 2
        for i in 0..<crownFlicks {
            let side: CGFloat = (i % 2 == 0) ? -1 : 1
            let z = -h * (0.95 - CGFloat(i) * 0.032)
            let reach = side * breadth * (0.14 + 0.09 * rng.nextCGFloat())
            let droop = h * (0.020 + 0.016 * rng.nextCGFloat())
            ctx.setStrokeColor(rgba(inkHex, alpha: treeAlpha * 0.78))
            ctx.setLineWidth(0.46)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: z))
            ctx.addQuadCurve(
                to: CGPoint(x: reach, y: z + droop),
                control: CGPoint(x: reach * 0.55, y: z + droop * 1.15)
            )
            ctx.strokePath()
        }

        // 3. Sparse, wispy drooping hand-drawn boughs + feathery needle strokes
        let tierBase = detailLevel == 0 ? 7 : (detailLevel == 1 ? 11 : 15)
        let tierCount = max(6, min(20, Int(CGFloat(tierBase) * (0.75 + 0.45 * min(1.0, h / 46.0)))))

        for i in 0..<tierCount {
            let f = 0.11 + (CGFloat(i) + rng.nextCGFloat() * 0.65) / CGFloat(tierCount) * 0.77
            let side: CGFloat = (i % 2 == 0) ? -1 : 1
            let envelope = 0.16 + 0.88 * pow(f, 0.78) * (1.0 - 0.14 * max(0, f - 0.74) / 0.26)
            let boughX = side * breadth * envelope * (0.74 + 0.42 * rng.nextCGFloat())
            let z = -h * (1.0 - f)
            let trunkX = sin(f * .pi) * trunkSway
            let droop = h * (0.032 + 0.036 * rng.nextCGFloat()) * (0.65 + 0.55 * f)
            let tipLift = droop * (0.18 + 0.16 * rng.nextCGFloat())

            // Primary curved drooping bough stroke
            let boughWidth = (0.48 + 0.34 * f) * (detailLevel >= 2 ? 1.0 : 0.88)
            let boughAlpha = treeAlpha * (0.74 + 0.24 * rng.nextCGFloat())
            ctx.setStrokeColor(rgba(inkHex, alpha: boughAlpha))
            ctx.setLineWidth(boughWidth)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: trunkX, y: z))
            ctx.addQuadCurve(
                to: CGPoint(x: trunkX + boughX, y: z + droop - tipLift),
                control: CGPoint(x: trunkX + boughX * 0.56, y: z + droop * 0.96)
            )
            ctx.strokePath()

            // Wispy needle flicks radiating softly off the bough (airy, never solid)
            let needleCount = detailLevel == 0 ? 2 : (detailLevel == 1 ? 3 : 4)
            for n in 0..<needleCount {
                let u = 0.28 + (CGFloat(n) + 0.25 + rng.nextCGFloat() * 0.45) / CGFloat(needleCount) * 0.68
                let bx = trunkX + boughX * u
                let by = z + droop * (u * 0.86)
                let needleLen = max(1.8, abs(boughX) * (0.20 + 0.16 * rng.nextCGFloat()))
                let downSign: CGFloat = (n % 3 == 0 && detailLevel >= 1) ? -0.35 : 1.0
                let nx = bx + side * needleLen * (0.42 + 0.38 * rng.nextCGFloat())
                let ny = by + downSign * needleLen * (0.46 + 0.34 * rng.nextCGFloat())

                ctx.setStrokeColor(rgba(inkHex, alpha: boughAlpha * (0.52 + 0.32 * rng.nextCGFloat())))
                ctx.setLineWidth(0.38 + 0.20 * rng.nextCGFloat())
                ctx.beginPath()
                ctx.move(to: CGPoint(x: bx, y: by))
                ctx.addLine(to: CGPoint(x: nx, y: ny))
                ctx.strokePath()
            }
        }

        ctx.restoreGState()
    }

    /// Delicate hand-sketched tiny leaf (~12pt wide) with fine ink contour and subtle warm amber
    /// watercolor tint (#D99240 @ 0.55) drifting quietly above the open center valley.
    static func drawDriftingLeaf(
        in ctx: CGContext,
        colorSpace: CGColorSpace,
        width w: CGFloat,
        height h: CGFloat,
        palette: Palette
    ) {
        let leafCenter = CGPoint(x: w * 0.50, y: h * 0.36)
        // Blade spans ~28.5 units in local leaf space -> scale so blade reads ~12pt wide.
        let s: CGFloat = 12.0 / 28.5

        ctx.saveGState()
        ctx.translateBy(x: leafCenter.x, y: leafCenter.y)
        ctx.rotate(by: -11.5 * .pi / 180.0)
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -14.5, y: 0.4)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Two whisper-fine breeze filaments trailing quietly behind
        ctx.setStrokeColor(rgba(0xD99240, alpha: palette.breezeAlpha))
        ctx.setLineWidth(0.55 / s)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: -20.5, y: 1.5))
        ctx.addCurve(
            to: CGPoint(x: -5.2, y: 1.9),
            control1: CGPoint(x: -15.5, y: -1.4),
            control2: CGPoint(x: -10.5, y: 3.3)
        )
        ctx.strokePath()

        ctx.setStrokeColor(palette.ink(alpha: palette.breezeAlpha * 0.78))
        ctx.setLineWidth(0.45 / s)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: -15.5, y: 6.0))
        ctx.addQuadCurve(to: CGPoint(x: -6.2, y: 5.3), control: CGPoint(x: -10.8, y: 4.3))
        ctx.strokePath()

        // Delicate petiole stem
        ctx.setStrokeColor(rgba(palette.leafContourHex, alpha: palette.leafContourAlpha))
        ctx.setLineWidth(0.65 / s)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 1.0, y: 3.5))
        ctx.addQuadCurve(to: CGPoint(x: -3.2, y: 4.6), control: CGPoint(x: -1.3, y: 4.9))
        ctx.strokePath()

        // Hand-sketched leaf silhouette
        let blade = CGMutablePath()
        blade.move(to: CGPoint(x: 1.0, y: 3.5))
        blade.addCurve(
            to: CGPoint(x: 29.5, y: -2.5),
            control1: CGPoint(x: 5.8, y: -6.8),
            control2: CGPoint(x: 18.2, y: -10.2)
        )
        blade.addCurve(
            to: CGPoint(x: 1.0, y: 3.5),
            control1: CGPoint(x: 22.8, y: 7.4),
            control2: CGPoint(x: 11.0, y: 10.2)
        )
        blade.closeSubpath()

        // Subtle warm amber watercolor wash (#D99240 @ 0.55)
        ctx.saveGState()
        ctx.addPath(blade)
        ctx.clip()
        if let watercolor = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                rgba(0xE6A34C, alpha: 0.46),
                rgba(0xD99240, alpha: 0.55),
                rgba(0xBC7B35, alpha: 0.44),
            ] as CFArray,
            locations: [0.0, 0.54, 1.0]
        ) {
            ctx.drawLinearGradient(
                watercolor,
                start: CGPoint(x: 1, y: 6),
                end: CGPoint(x: 29, y: -4),
                options: []
            )
        }
        ctx.restoreGState()

        // Fine ink contour
        ctx.setStrokeColor(rgba(palette.leafContourHex, alpha: palette.leafContourAlpha))
        ctx.setLineWidth(0.65 / s)
        ctx.addPath(blade)
        ctx.strokePath()

        // Delicate central midrib vein + two fine lateral ticks
        ctx.setStrokeColor(rgba(palette.leafContourHex, alpha: palette.leafVeinAlpha))
        ctx.setLineWidth(0.48 / s)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 2.4, y: 3.2))
        ctx.addQuadCurve(to: CGPoint(x: 27.0, y: -2.0), control: CGPoint(x: 14.8, y: 1.2))
        ctx.strokePath()

        ctx.setLineWidth(0.38 / s)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 10.5, y: 1.6))
        ctx.addLine(to: CGPoint(x: 14.2, y: -2.2))
        ctx.move(to: CGPoint(x: 16.4, y: 0.6))
        ctx.addLine(to: CGPoint(x: 19.6, y: 3.1))
        ctx.strokePath()

        ctx.restoreGState()
    }

    /// Smooth four-edge destinationOut vignette mask: soft horizontal feathering on the left 12%
    /// and right 12% plus soft vertical dissolve at top and bottom so every stroke dissolves to
    /// alpha = 0 before touching any edge, leaving a completely invisible bounding box.
    static func applyFourEdgeFeatherMask(
        in ctx: CGContext,
        colorSpace: CGColorSpace,
        width w: CGFloat,
        height h: CGFloat
    ) {
        let featherColors = [
            rgba(0x000000, alpha: 1.0),
            rgba(0x000000, alpha: 0.74),
            rgba(0x000000, alpha: 0.28),
            rgba(0x000000, alpha: 0.0),
        ]
        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: featherColors as CFArray,
            locations: [0.0, 0.24, 0.58, 1.0]
        ) else { return }

        let sideWidth = w * 0.12
        let topHeight = h * 0.14
        let bottomHeight = h * 0.24

        // Left 12% horizontal feather
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: sideWidth + 1, height: h))
        ctx.setBlendMode(.destinationOut)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: sideWidth, y: 0),
            options: [.drawsBeforeStartLocation]
        )
        ctx.restoreGState()

        // Right 12% horizontal feather
        ctx.saveGState()
        ctx.clip(to: CGRect(x: w - sideWidth - 1, y: 0, width: sideWidth + 1, height: h))
        ctx.setBlendMode(.destinationOut)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: w, y: 0),
            end: CGPoint(x: w - sideWidth, y: 0),
            options: [.drawsBeforeStartLocation]
        )
        ctx.restoreGState()

        // Top soft vertical dissolve
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: topHeight + 1))
        ctx.setBlendMode(.destinationOut)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: topHeight),
            options: [.drawsBeforeStartLocation]
        )
        ctx.restoreGState()

        // Bottom soft vertical dissolve
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: h - bottomHeight - 1, width: w, height: bottomHeight + 1))
        ctx.setBlendMode(.destinationOut)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: h),
            end: CGPoint(x: 0, y: h - bottomHeight),
            options: [.drawsBeforeStartLocation]
        )
        ctx.restoreGState()
    }
}
