import CoreGraphics
import CoreImage
import Foundation

/// Pre-baked Plan A ("Clear-Sky Porcelain Pearl in 3D Optical Crystal Glass") texture bundle
/// composited by Core Animation on the GPU with zero per-frame CPU rendering cost.
///
/// Every image uses top-down sRGB premultiplied RGBA coordinates (`row 0` = visual top,
/// upper-left key light = `(-x, -y)`), which macOS `CALayer.contents` renders right-side up.
struct PrebakedMistLayers {
    /// Swirling glacial mist (or warm coral-clay vapor in Creation) behind the core, pulled inside `r <= 0.83`.
    let backVapor: CGImage
    /// Unwarped physically-shaded 3D alabaster-porcelain pearl (or Song-porcelain coral-blush glaze in Creation).
    let nucleus: CGImage
    /// Delicate gossamer spiral silk ribbons embracing the core with center clearance.
    let frontSilk: CGImage
    /// Single monotonic 3D Fresnel crystal glass wall (or matte bisque porcelain rim in Creation), zero 5pt inner ring.
    let crystalShell: CGImage
    /// Dedicated luminous refracted meniscus comet arc at `r = 0.945` for smooth CW rotation in `.working`.
    let workingComet: CGImage
    /// Dedicated warm amber outer meniscus pulse glow at `r = 0.935` for gentle breathing in `.approval`.
    let approvalGlow: CGImage
}

/// One-time pre-baking engine and bounded LRU cache for the Plan A 3D optical crystal glass
/// and porcelain-dew floating orb textures (faithful port of `Variant.v1PorcelainDew`).
@MainActor
enum FloatingOrbMistEngine {
    private struct CacheKey: Hashable {
        let pixelSize: Int
        let isDark: Bool
        let isCreation: Bool
        let isApproval: Bool
    }

    private struct Vec3 {
        var x: Double
        var y: Double
        var z: Double

        @inline(__always)
        static func + (lhs: Vec3, rhs: Vec3) -> Vec3 {
            Vec3(x: lhs.x + rhs.x, y: lhs.y + rhs.y, z: lhs.z + rhs.z)
        }

        @inline(__always)
        static func * (lhs: Vec3, scalar: Double) -> Vec3 {
            Vec3(x: lhs.x * scalar, y: lhs.y * scalar, z: lhs.z * scalar)
        }

        @inline(__always)
        var length: Double {
            sqrt(x * x + y * y + z * z)
        }

        @inline(__always)
        func normalized() -> Vec3 {
            let l = max(length, 1e-9)
            return Vec3(x: x / l, y: y / l, z: z / l)
        }

        @inline(__always)
        func dot(_ other: Vec3) -> Double {
            x * other.x + y * other.y + z * other.z
        }

        @inline(__always)
        func clamped01() -> Vec3 {
            Vec3(
                x: FloatingOrbMistEngine.clamp01(x),
                y: FloatingOrbMistEngine.clamp01(y),
                z: FloatingOrbMistEngine.clamp01(z)
            )
        }
    }

    /// Top-down premultiplied RGBA pixel buffer (`y = 0` is visual top of the resulting `CGImage`).
    private struct PixelBuffer {
        let width: Int
        let height: Int
        var bytes: [UInt8]

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            self.bytes = [UInt8](repeating: 0, count: width * height * 4)
        }

        @inline(__always)
        mutating func setPixel(x: Int, y: Int, r: Double, g: Double, b: Double, a: Double) {
            let aa = FloatingOrbMistEngine.clamp01(a)
            let idx = (y * width + x) * 4
            bytes[idx + 0] = UInt8(FloatingOrbMistEngine.clamp01(r * aa) * 255.0 + 0.5)
            bytes[idx + 1] = UInt8(FloatingOrbMistEngine.clamp01(g * aa) * 255.0 + 0.5)
            bytes[idx + 2] = UInt8(FloatingOrbMistEngine.clamp01(b * aa) * 255.0 + 0.5)
            bytes[idx + 3] = UInt8(aa * 255.0 + 0.5)
        }

        @inline(__always)
        mutating func setPremulPixel(x: Int, y: Int, pr: Double, pg: Double, pb: Double, a: Double) {
            let aa = FloatingOrbMistEngine.clamp01(a)
            let idx = (y * width + x) * 4
            bytes[idx + 0] = UInt8(FloatingOrbMistEngine.clamp01(pr) * 255.0 + 0.5)
            bytes[idx + 1] = UInt8(FloatingOrbMistEngine.clamp01(pg) * 255.0 + 0.5)
            bytes[idx + 2] = UInt8(FloatingOrbMistEngine.clamp01(pb) * 255.0 + 0.5)
            bytes[idx + 3] = UInt8(aa * 255.0 + 0.5)
        }

        func makeCGImage(colorSpace: CGColorSpace) -> CGImage? {
            let data = Data(bytes)
            guard let provider = CGDataProvider(data: data as CFData) else { return nil }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }
    }

    private static let maxCachedBuckets = 16
    private static let sRGBSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let ciContext: CIContext = CIContext(options: [
        .workingColorSpace: sRGBSpace,
        .useSoftwareRenderer: false,
    ])

    private static var cache: [CacheKey: PrebakedMistLayers] = [:]
    private static var cacheOrder: [CacheKey] = []

    /// Clamps and quantizes the pixel backing size to multiples of 16 in `[64, 384]` so minor
    /// scale/layout variations reuse cached optical buckets cleanly.
    static func quantizedPixelSize(diameter: CGFloat, backingScale: CGFloat) -> Int {
        let clampedRaw = min(max(Int((max(diameter, 1) * max(backingScale, 1)).rounded()), 64), 384)
        let quantized = ((clampedRaw + 8) / 16) * 16
        return min(max(quantized, 64), 384)
    }

    /// Returns cached (or freshly pre-baked) Plan A 3D optical layer textures for the active orb
    /// metrics, appearance, and approval mode.
    static func layers(
        diameter: CGFloat,
        backingScale: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool = false
    ) -> PrebakedMistLayers? {
        let pixelSize = quantizedPixelSize(diameter: diameter, backingScale: backingScale)
        let effectiveDark = isCreation ? false : isDark
        let key = CacheKey(
            pixelSize: pixelSize,
            isDark: effectiveDark,
            isCreation: isCreation,
            isApproval: isApproval
        )

        if let cached = cache[key] {
            if let existingIndex = cacheOrder.firstIndex(of: key), existingIndex != cacheOrder.count - 1 {
                cacheOrder.remove(at: existingIndex)
                cacheOrder.append(key)
            }
            return cached
        }

        guard let baked = bakeOpticalBundle(
            pixelSize: pixelSize,
            isDark: effectiveDark,
            isCreation: isCreation,
            isApproval: isApproval
        ) else {
            return nil
        }

        if cache.count >= maxCachedBuckets, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        cache[key] = baked
        cacheOrder.append(key)
        return baked
    }

    // MARK: - Math & C2 Quintic Signed fBM

    @inline(__always)
    private nonisolated static func clamp01(_ x: Double) -> Double {
        max(0.0, min(1.0, x))
    }

    @inline(__always)
    private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    @inline(__always)
    private static func mix(_ a: Vec3, _ b: Vec3, _ t: Double) -> Vec3 {
        Vec3(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t), z: lerp(a.z, b.z, t))
    }

    @inline(__always)
    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = clamp01((x - edge0) / (edge1 - edge0))
        return t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func quintic(_ t: Double) -> Double {
        t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
    }

    @inline(__always)
    private static func sq(_ x: Double) -> Double {
        x * x
    }

    @inline(__always)
    private static func hash2D(_ ix: Int, _ iy: Int, _ seed: UInt32) -> Double {
        var n = UInt32(truncatingIfNeeded: ix &* 374_761_393 &+ iy &* 668_265_263) ^ (seed &* 2_246_822_519)
        n = (n ^ (n >> 13)) &* 1_274_126_177
        n = n ^ (n >> 16)
        return Double(n & 0x00FF_FFFF) / Double(0x0100_0000)
    }

    private static func smoothNoise(_ x: Double, _ y: Double, _ seed: UInt32) -> Double {
        let ix = Int(floor(x))
        let iy = Int(floor(y))
        let fx = quintic(x - Double(ix))
        let fy = quintic(y - Double(iy))
        let v00 = hash2D(ix, iy, seed)
        let v10 = hash2D(ix + 1, iy, seed)
        let v01 = hash2D(ix, iy + 1, seed)
        let v11 = hash2D(ix + 1, iy + 1, seed)
        return lerp(lerp(v00, v10, fx), lerp(v01, v11, fx), fy)
    }

    /// C2 quintic smoothstep signed fBM in `[-1, 1]` (zero sharp `abs()` V-creases).
    private static func smoothFBM(_ x: Double, _ y: Double, _ seed: UInt32, octaves: Int = 3) -> Double {
        var sum = 0.0
        var amp = 0.56
        var freq = 1.0
        var norm = 0.0
        for octave in 0..<octaves {
            let sample = smoothNoise(
                x * freq + Double(octave) * 7.3,
                y * freq - Double(octave) * 4.1,
                seed &+ UInt32(octave * 19)
            )
            sum += (sample * 2.0 - 1.0) * amp
            norm += amp
            freq *= 2.02
            amp *= 0.48
        }
        return sum / max(norm, 1e-6)
    }

    private static func gaussianSoften(_ image: CGImage, radius: Double) -> CGImage {
        guard radius > 0.05 else { return image }
        let ci = CIImage(cgImage: image)
        let extent = ci.extent
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return image }
        blur.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        guard let output = blur.outputImage?.cropped(to: extent),
              let cg = ciContext.createCGImage(output, from: extent) else {
            return image
        }
        return cg
    }

    // MARK: - Complete Plan A Optical Bundle

    private static func bakeOpticalBundle(
        pixelSize: Int,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool
    ) -> PrebakedMistLayers? {
        guard let backVapor = bakeBackVapor(
            pxSize: pixelSize,
            isDark: isDark,
            isCreation: isCreation,
            isApproval: isApproval
        ),
            let nucleus = bakeNucleus(
                pxSize: pixelSize,
                isDark: isDark,
                isCreation: isCreation,
                isApproval: isApproval
            ),
            let frontSilk = bakeFrontSilk(
                pxSize: pixelSize,
                isDark: isDark,
                isCreation: isCreation,
                isApproval: isApproval
            ),
            let crystalShell = bakeCrystalShell(
                pxSize: pixelSize,
                isDark: isDark,
                isCreation: isCreation,
                isApproval: isApproval
            ),
            let workingComet = bakeWorkingComet(
                pxSize: pixelSize,
                isDark: isDark,
                isCreation: isCreation
            ),
            let approvalGlow = bakeApprovalGlow(
                pxSize: pixelSize,
                isDark: isDark,
                isCreation: isCreation
            ) else {
            return nil
        }

        return PrebakedMistLayers(
            backVapor: backVapor,
            nucleus: nucleus,
            frontSilk: frontSilk,
            crystalShell: crystalShell,
            workingComet: workingComet,
            approvalGlow: approvalGlow
        )
    }

    // MARK: - 1. Back Vapor (Swirling Glacial Mist Behind Core, r <= 0.83)

    private static func bakeBackVapor(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half

        let deepCol: Vec3
        let midCol: Vec3
        let glowCol: Vec3
        if isCreation {
            deepCol = isApproval ? Vec3(x: 0.80, y: 0.54, z: 0.18) : Vec3(x: 0.78, y: 0.48, z: 0.37)
            midCol = isApproval ? Vec3(x: 0.94, y: 0.74, z: 0.36) : Vec3(x: 0.91, y: 0.68, z: 0.58)
            glowCol = isApproval ? Vec3(x: 1.00, y: 0.94, z: 0.76) : Vec3(x: 0.99, y: 0.92, z: 0.86)
        } else if isApproval {
            deepCol = Vec3(x: 0.76, y: 0.48, z: 0.12)
            midCol = Vec3(x: 0.94, y: 0.69, z: 0.24)
            glowCol = Vec3(x: 1.00, y: 0.92, z: 0.68)
        } else {
            deepCol = isDark ? Vec3(x: 0.11, y: 0.40, z: 0.86) : Vec3(x: 0.14, y: 0.46, z: 0.86)
            midCol = isDark ? Vec3(x: 0.30, y: 0.68, z: 0.98) : Vec3(x: 0.32, y: 0.69, z: 0.96)
            glowCol = Vec3(x: 0.78, y: 0.96, z: 1.00)
        }

        // Pull smoothly inside crystal wall to preserve crisp transparent glass rim margin (Plan A: r <= 0.83).
        let outerFeather = 0.83
        let innerFeather = outerFeather * 0.42
        let baseAlpha: Double = isCreation ? 0.42 : (isDark ? 0.56 : 0.52)

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf // -1 visual top, +1 visual bottom
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf // -1 visual left, +1 visual right
                let r = hypot(u, v)
                if r > outerFeather + 0.05 { continue }

                let theta = atan2(v, u)
                let swirl = theta + (1.0 - min(r, 1.0)) * 2.15
                let su = cos(swirl) * r
                let sv = sin(swirl) * r

                let wx = smoothFBM(su * 2.0 + 1.4, sv * 2.0 - 0.8, 103, octaves: 3)
                let wy = smoothFBM(su * 2.0 - 1.7, sv * 2.0 + 1.2, 223, octaves: 3)
                let n = smoothFBM((su + wx * 0.28) * 2.3, (sv + wy * 0.28) * 2.3, 311, octaves: 3)

                // Asymmetric sweeping nebula arms break circular symmetry.
                let arm1 = 0.5 + 0.5 * sin(swirl * 2.0 - 0.45 + n * 1.4)
                let arm2 = 0.5 + 0.5 * cos(swirl * 1.0 + 1.1 - n * 1.1)
                let arms = pow(arm1, 1.35) * 0.68 + pow(arm2, 1.6) * 0.42

                let radialMask = 1.0 - smoothstep(innerFeather, outerFeather, r)
                let softCloud = smoothstep(-0.30, 0.72, n * 0.65 + arms * 0.60 - r * 0.18)

                let alpha = clamp01(radialMask * (0.20 + 0.80 * softCloud) * baseAlpha)
                if alpha <= 0.002 { continue }

                let coreProx = 1.0 - smoothstep(0.12, outerFeather, r)
                let c1 = mix(deepCol, midCol, smoothstep(-0.28, 0.52, n + coreProx * 0.35))
                let col = mix(c1, glowCol, clamp01(coreProx * 0.38 + pow(arm1, 2.2) * 0.30))

                buf.setPixel(x: x, y: y, r: col.x, g: col.y, b: col.z, a: alpha)
            }
        }

        guard let raw = buf.makeCGImage(colorSpace: sRGBSpace) else { return nil }
        return gaussianSoften(raw, radius: Double(pxSize) * 0.011)
    }

    // MARK: - 2. Front Gossamer Silk (Sweeping Spiral Ribbons with Center Clearance)

    private static func bakeFrontSilk(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half

        let ribbonBright: Vec3
        let ribbonMid: Vec3
        let ribbonDeep: Vec3
        if isCreation {
            ribbonBright = isApproval ? Vec3(x: 1.00, y: 0.96, z: 0.82) : Vec3(x: 1.00, y: 0.97, z: 0.94)
            ribbonMid = isApproval ? Vec3(x: 0.94, y: 0.72, z: 0.32) : Vec3(x: 0.89, y: 0.62, z: 0.51)
            ribbonDeep = isApproval ? Vec3(x: 0.82, y: 0.54, z: 0.16) : Vec3(x: 0.76, y: 0.44, z: 0.33)
        } else if isApproval {
            ribbonBright = Vec3(x: 1.00, y: 0.96, z: 0.82)
            ribbonMid = Vec3(x: 0.96, y: 0.74, z: 0.32)
            ribbonDeep = Vec3(x: 0.84, y: 0.54, z: 0.14)
        } else {
            ribbonBright = Vec3(x: 0.96, y: 0.995, z: 1.00)
            ribbonMid = Vec3(x: 0.54, y: 0.86, z: 1.00)
            ribbonDeep = Vec3(x: 0.24, y: 0.58, z: 0.94)
        }

        let outerR = 0.81
        let silkAlpha: Double = isCreation ? 0.44 : (isDark ? 0.56 : 0.50)

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf
                let r = hypot(u, v)
                if r > outerR + 0.05 { continue }

                let theta = atan2(v, u)
                let twist = theta - r * 2.85
                let su = cos(twist) * r
                let sv = sin(twist) * r

                let n1 = smoothFBM(su * 2.4 + 2.1, sv * 2.4 - 1.3, 521, octaves: 3)
                let n2 = smoothFBM(su * 3.0 - 1.5, sv * 3.0 + 2.4, 647, octaves: 3)

                // Primary sweeping silk veil hugging the core.
                let rTarget1 = 0.44 + n1 * 0.16
                let band1 = exp(-sq((r - rTarget1) / 0.145))
                let gate1 = pow(max(0.0, 0.5 + 0.5 * sin(twist + 0.4 + n2 * 0.95)), 1.45)

                // Secondary wispy counter-arc plume.
                let rTarget2 = 0.58 + n2 * 0.14
                let band2 = exp(-sq((r - rTarget2) / 0.12))
                let gate2 = pow(max(0.0, 0.5 + 0.5 * sin(twist * 2.0 - 1.6 + n1 * 1.0)), 2.0)

                // Delicate inner wisp brushing the core rim to visually integrate core + silk.
                let innerBrush = exp(-sq((r - (0.28 + n2 * 0.09)) / 0.11))
                    * pow(max(0.0, 0.5 + 0.5 * cos(twist - 0.8 + n1 * 0.7)), 1.9) * 0.55

                let wisp = clamp01(band1 * gate1 * 0.88 + band2 * gate2 * 0.58 + innerBrush)
                let outerFade = 1.0 - smoothstep(outerR * 0.56, outerR, r)
                let coreClearance = 0.34 + 0.66 * smoothstep(0.08, 0.34, r)

                let alpha = clamp01(wisp * outerFade * coreClearance * silkAlpha)
                if alpha <= 0.002 { continue }

                let c1 = mix(ribbonDeep, ribbonMid, smoothstep(0.12, 0.55, wisp))
                let col = mix(c1, ribbonBright, smoothstep(0.45, 0.92, wisp))
                buf.setPixel(x: x, y: y, r: col.x, g: col.y, b: col.z, a: alpha)
            }
        }

        guard let raw = buf.makeCGImage(colorSpace: sRGBSpace) else { return nil }
        return gaussianSoften(raw, radius: Double(pxSize) * 0.0075)
    }

    // MARK: - 3. Unwarped Physically-Shaded 3D Porcelain-Dew Pearl Nucleus

    private static func bakeNucleus(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half

        // Upper-left key light in top-down coordinates (-x left, -y visual top, +z toward viewer).
        let keyLight = Vec3(x: -0.54, y: -0.60, z: 0.59).normalized()
        let viewDir = Vec3(x: 0.0, y: 0.0, z: 1.0)
        let halfVec = (keyLight + viewDir).normalized()
        let cushionDir = Vec3(x: -0.36, y: -0.44, z: 0.82).normalized()

        // Subtle organic off-center shift toward upper-left breaks sterile bullseye symmetry.
        let offX = -0.035
        let offY = -0.030
        let coreR = 0.37
        let auraOuterR = min(0.84, coreR * 2.15)

        let auraCol: Vec3
        let auraStrength: Double
        if isCreation {
            auraCol = isApproval ? Vec3(x: 0.96, y: 0.74, z: 0.30) : Vec3(x: 0.93, y: 0.70, z: 0.59)
            auraStrength = 0.34
        } else if isApproval {
            auraCol = Vec3(x: 0.99, y: 0.76, z: 0.30)
            auraStrength = 0.56
        } else {
            auraCol = Vec3(x: 0.44, y: 0.82, z: 1.00)
            auraStrength = 0.46 * (isDark ? 1.15 : 1.0)
        }

        // Plan A alabaster-porcelain pearl palette (precomputed outside pixel loop).
        let litAlabaster = isApproval ? Vec3(x: 1.000, y: 0.992, z: 0.955) : Vec3(x: 0.996, y: 0.999, z: 1.000)
        let midSatin = isApproval ? Vec3(x: 0.992, y: 0.900, z: 0.670) : Vec3(x: 0.890, y: 0.954, z: 0.998)
        let deepBeer = isApproval ? Vec3(x: 0.880, y: 0.585, z: 0.175) : Vec3(x: 0.350, y: 0.695, z: 0.965)
        let cavernBeer = isApproval ? Vec3(x: 0.700, y: 0.410, z: 0.100) : Vec3(x: 0.185, y: 0.485, z: 0.885)
        let aquaBounce = isApproval ? Vec3(x: 1.000, y: 0.925, z: 0.680) : Vec3(x: 0.700, y: 0.965, z: 1.000)
        let warmSun = Vec3(x: 1.000, y: 0.976, z: 0.932)

        // Creation Song-porcelain ivory & coral-blush glaze palette.
        let ivoryCrest = Vec3(x: 1.00, y: 0.992, z: 0.976)
        let blushMid = isApproval ? Vec3(x: 0.99, y: 0.87, z: 0.58) : Vec3(x: 0.96, y: 0.81, z: 0.73)
        let coralGlaze = isApproval ? Vec3(x: 0.90, y: 0.64, z: 0.24) : Vec3(x: 0.84, y: 0.56, z: 0.46)
        let creationRimGlow = isApproval ? Vec3(x: 1.00, y: 0.94, z: 0.74) : Vec3(x: 1.00, y: 0.94, z: 0.89)

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf
                let du = u - offX
                let dv = v - offY
                let r = hypot(du, dv)
                if r > auraOuterR { continue }

                // A) Luminous inner corona radiating softly into the surrounding mist.
                let auraDist = max(0.0, (r - coreR * 0.55) / (auraOuterR - coreR * 0.55))
                let auraFalloff = pow(max(0.0, 1.0 - auraDist), 2.2)

                var outPR = auraCol.x * auraFalloff * auraStrength
                var outPG = auraCol.y * auraFalloff * auraStrength
                var outPB = auraCol.z * auraFalloff * auraStrength
                var outA = clamp01(auraFalloff * auraStrength)

                // B) Suspended unwarped 3D alabaster-porcelain pearl (zero dark eyeball look).
                let effectiveRC = r / coreR
                if effectiveRC < 1.04 {
                    let ux = du / coreR
                    let uy = dv / coreR
                    let rcClamped = min(1.0, effectiveRC)
                    let nz = sqrt(max(0.0, 1.0 - rcClamped * rcClamped))
                    let normal = Vec3(x: ux, y: uy, z: nz).normalized()

                    let nDotL = clamp01(normal.dot(keyLight))
                    let lit = clamp01(0.34 + 0.66 * nDotL)
                    let fresnel = pow(max(0.0, 1.0 - nz), 2.5)
                    let brBounce = pow(max(0.0, clamp01(ux * 0.64 + uy * 0.77)), 1.8)

                    let coreCol: Vec3
                    let coreAlpha: Double

                    if isCreation {
                        let ang = atan2(dv, du)
                        let glazeFlow = 0.5 + 0.5 * sin(ang * 2.0 - rcClamped * 2.4 + 0.5)
                        var c = mix(coralGlaze, blushMid, smoothstep(0.08, 0.70, lit * 0.78 + glazeFlow * 0.28))
                        c = mix(c, ivoryCrest, smoothstep(0.42, 0.94, lit * 0.84 + glazeFlow * 0.18) * 0.86)
                        c = mix(c, creationRimGlow, brBounce * fresnel * 0.55)
                        let spec = pow(max(0.0, normal.dot(halfVec)), 32.0) * 0.20
                        coreCol = (c + Vec3(x: 1.0, y: 0.99, z: 0.97) * spec).clamped01()
                        coreAlpha = (1.0 - smoothstep(0.46, 1.02, effectiveRC)) * 0.88
                    } else {
                        var c = mix(midSatin, litAlabaster, smoothstep(0.24, 0.84, lit))
                        c = mix(c, warmSun, pow(max(0.0, nDotL), 1.8) * 0.10)

                        let optDepth = clamp01((1.0 - lit) * 0.82 + fresnel * 0.34)
                        c = mix(c, deepBeer, smoothstep(0.14, 0.82, optDepth) * 0.70)
                        c = mix(c, cavernBeer, smoothstep(0.55, 0.95, optDepth) * 0.36)
                        c = mix(c, aquaBounce, brBounce * (0.28 + 0.68 * fresnel) * 0.72)

                        let specCushion = pow(max(0.0, normal.dot(cushionDir)), 6.0) * 0.22
                        let specCrisp = pow(max(0.0, normal.dot(halfVec)), 52.0) * 0.40
                        coreCol = (c
                            + Vec3(x: 1.0, y: 0.996, z: 0.990) * specCushion
                            + Vec3(x: 0.98, y: 0.996, z: 1.0) * specCrisp).clamped01()
                        coreAlpha = (1.0 - smoothstep(0.68, 1.02, effectiveRC)) * 0.94
                    }

                    let ca = clamp01(coreAlpha)
                    outPR = coreCol.x * ca + outPR * (1.0 - ca)
                    outPG = coreCol.y * ca + outPG * (1.0 - ca)
                    outPB = coreCol.z * ca + outPB * (1.0 - ca)
                    outA = ca + outA * (1.0 - ca)
                }

                if outA > 0.001 {
                    buf.setPremulPixel(x: x, y: y, pr: outPR, pg: outPG, pb: outPB, a: outA)
                }
            }
        }

        return buf.makeCGImage(colorSpace: sRGBSpace)
    }

    // MARK: - 4. Single Continuous Monotonic 3D Crystal Glass Shell (Zero 5pt Inner Compass Ring)

    private static func bakeCrystalShell(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool,
        isApproval: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half
        let aaWidth = 1.25 * invHalf

        // Upper-left key light (-x left, -y visual top, +z toward viewer).
        let keyLight = Vec3(x: -0.56, y: -0.64, z: 0.525).normalized()
        let viewDir = Vec3(x: 0.0, y: 0.0, z: 1.0)
        let halfVec = (keyLight + viewDir).normalized()

        let absorbTint = isApproval ? Vec3(x: 0.84, y: 0.58, z: 0.18) : Vec3(x: 0.26, y: 0.58, z: 0.90)
        let absorbW = isApproval ? (isDark ? 0.30 : 0.26) : (isDark ? 0.16 : 0.19)
        let edgeCol = isApproval
            ? Vec3(x: 0.72, y: 0.46, z: 0.12)
            : (isDark ? Vec3(x: 0.08, y: 0.24, z: 0.46) : Vec3(x: 0.22, y: 0.46, z: 0.74))
        let warmPearl = Vec3(x: 1.00, y: 0.94, z: 0.83)
        let coolAqua = isApproval ? Vec3(x: 1.00, y: 0.86, z: 0.50) : Vec3(x: 0.46, y: 0.90, z: 1.00)
        let causticCol = isApproval ? Vec3(x: 1.00, y: 0.90, z: 0.64) : Vec3(x: 0.84, y: 0.98, z: 1.00)
        let rimCol = isApproval ? Vec3(x: 1.00, y: 0.92, z: 0.70) : Vec3(x: 0.95, y: 0.99, z: 1.00)

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf
                let r = hypot(u, v)
                if r > 1.0 + aaWidth { continue }

                let sphereAA = smoothstep(1.0 + aaWidth, 1.0 - aaWidth * 0.6, r)
                let clampedR = min(r, 0.9999)
                let nz = sqrt(max(0.0, 1.0 - clampedR * clampedR))
                let normal = Vec3(x: u, y: v, z: nz)
                let invR = r > 1e-6 ? 1.0 / r : 0.0
                let dirX = u * invR
                let dirY = v * invR

                var pr = 0.0, pg = 0.0, pb = 0.0, pa = 0.0
                @inline(__always)
                func over(_ c: Vec3, _ a: Double) {
                    let aa = clamp01(a)
                    pr = c.x * aa + pr * (1.0 - aa)
                    pg = c.y * aa + pg * (1.0 - aa)
                    pb = c.z * aa + pb * (1.0 - aa)
                    pa = aa + pa * (1.0 - aa)
                }
                @inline(__always)
                func addGlow(_ c: Vec3, _ a: Double) {
                    let aa = clamp01(a)
                    pr = min(1.0, pr + c.x * aa)
                    pg = min(1.0, pg + c.y * aa)
                    pb = min(1.0, pb + c.z * aa)
                    pa = clamp01(pa + aa * (1.0 - pa * 0.52))
                }

                if isCreation {
                    // Warm matte-satin bisque porcelain rim (zero glass glare, zero inner ring).
                    let rimFresnel = pow(max(0.0, 1.0 - nz), 2.5)
                    let ulAlign = max(0.0, dirX * (-0.64) + dirY * (-0.77))
                    let brAlign = max(0.0, dirX * 0.64 + dirY * 0.77)

                    over(Vec3(x: 0.80, y: 0.72, z: 0.64), rimFresnel * brAlign * 0.24)
                    over(Vec3(x: 1.00, y: 0.995, z: 0.985), rimFresnel * ulAlign * 0.44)
                    if isApproval {
                        // Steady warm amber rim base; `approvalGlow` breathes gently on top.
                        let glowBand = pow(max(0.0, 1.0 - nz), 3.4) * 0.28
                        over(Vec3(x: 0.96, y: 0.74, z: 0.30), glowBand)
                    }
                    let hairline = smoothstep(0.955, 0.995, r)
                    let hairCol = isApproval ? Vec3(x: 0.84, y: 0.57, z: 0.18) : Vec3(x: 0.71, y: 0.65, z: 0.59)
                    over(hairCol, hairline * (isApproval ? 0.78 : 0.44))

                    let finalA = clamp01(pa * sphereAA)
                    if finalA > 0.001 {
                        buf.setPremulPixel(
                            x: x,
                            y: y,
                            pr: clamp01(pr * sphereAA),
                            pg: clamp01(pg * sphereAA),
                            pb: clamp01(pb * sphereAA),
                            a: finalA
                        )
                    }
                    continue
                }

                // Single monotonic 3D Fresnel crystal glass wall (~98% pure clear center).
                let fresnelSoft = pow(max(0.0, 1.0 - nz), 3.2)
                let fresnelTight = pow(max(0.0, 1.0 - nz), 6.2)

                let ulAlign = max(0.0, dirX * (-0.64) + dirY * (-0.77))
                let brAlign = max(0.0, dirX * 0.62 + dirY * 0.78)
                let diagAxis = dirX * (-0.70) + dirY * (-0.71)

                // 1. Subtle Beer-Lambert peripheral glass absorption.
                over(absorbTint, fresnelSoft * absorbW)

                // 2. 360-degree razor-clean outer refractive silhouette (clean crystal azure, no dark shadow edge).
                let outerBoundary = smoothstep(0.952, 0.996, r)
                let edgeShadeWeight = 0.68 + 0.32 * smoothstep(-0.4, 0.8, dirX * 0.55 + dirY * 0.83)
                over(edgeCol, outerBoundary * edgeShadeWeight * (isDark ? 0.18 : 0.32))

                // 3. Monotonic 3-channel Snell dispersion inside the single Fresnel wall.
                if diagAxis > 0 {
                    addGlow(warmPearl, diagAxis * fresnelSoft * (isDark ? 0.24 : 0.18))
                } else {
                    addGlow(coolAqua, (-diagAxis) * fresnelSoft * (isDark ? 0.36 : 0.26))
                }

                // 4. Lower-right internal total-reflection caustic crescent hugging outer rim.
                let causticEnv = pow(brAlign, 2.3) * fresnelSoft * (1.0 - smoothstep(0.975, 1.0, r) * 0.35)
                addGlow(causticCol, causticEnv * (isDark ? 0.76 : 0.62))

                // 5. Upper-left grazing studio skylight arc, Fresnel rim brilliance & pinpoint dome spark.
                let ulSkylight = pow(ulAlign, 3.0) * fresnelSoft * (1.0 - smoothstep(0.985, 1.0, r) * 0.25)
                addGlow(Vec3(x: 1.00, y: 1.00, z: 1.00), ulSkylight * (isDark ? 0.88 : 0.82))
                addGlow(rimCol, fresnelTight * (0.26 + 0.74 * pow(ulAlign, 1.4)) * (isDark ? 0.72 : 0.44))

                let glassSpark = pow(max(0.0, normal.dot(halfVec)), 110.0) * smoothstep(0.45, 0.82, r)
                addGlow(Vec3(x: 1.00, y: 1.00, z: 1.00), glassSpark * 0.56)

                // 6. Steady warm golden-amber base meniscus infusion in approval (`approvalGlow` breathes on top).
                if isApproval {
                    addGlow(Vec3(x: 1.00, y: 0.76, z: 0.28), fresnelSoft * 0.30)
                    over(Vec3(x: 0.90, y: 0.60, z: 0.16), smoothstep(0.94, 0.99, r) * 0.44)
                }

                let finalA = clamp01(pa * sphereAA)
                if finalA > 0.001 {
                    buf.setPremulPixel(
                        x: x,
                        y: y,
                        pr: clamp01(pr * sphereAA),
                        pg: clamp01(pg * sphereAA),
                        pb: clamp01(pb * sphereAA),
                        a: finalA
                    )
                }
            }
        }

        return buf.makeCGImage(colorSpace: sRGBSpace)
    }

    // MARK: - 5. Working Refracted Meniscus Comet Arc (r = 0.945, Smooth CW Rotation)

    private static func bakeWorkingComet(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half
        let aaWidth = 1.25 * invHalf

        let tailCol: Vec3
        let headCol: Vec3
        let gain: Double
        if isCreation {
            tailCol = Vec3(x: 0.76, y: 0.36, z: 0.25)
            headCol = Vec3(x: 0.94, y: 0.68, z: 0.54)
            gain = 0.86
        } else if isDark {
            tailCol = Vec3(x: 0.36, y: 0.80, z: 1.00)
            headCol = Vec3(x: 1.00, y: 1.00, z: 1.00)
            gain = 0.95
        } else {
            tailCol = Vec3(x: 0.14, y: 0.50, z: 0.92)
            headCol = Vec3(x: 0.64, y: 0.91, z: 1.00)
            gain = 0.92
        }

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf
                let r = hypot(u, v)
                if r < 0.74 || r > 1.0 + aaWidth { continue }

                // In top-down coords, atan2(v, u) increases clockwise, so the bright head (t -> 1)
                // naturally leads when rotated clockwise by Core Animation.
                let angle = atan2(v, u)
                var da = angle - (-0.55)
                while da > .pi { da -= 2.0 * .pi }
                while da < -.pi { da += 2.0 * .pi }
                guard da > -1.45 && da < 0.65 else { continue }

                let t = (da + 1.45) / 2.10
                let cometProfile = pow(sin(t * .pi), 1.3) * (0.30 + 0.70 * t)
                let cometWall = exp(-sq((r - 0.945) / 0.032))
                let haloWall = isCreation ? 0.0 : exp(-sq((r - 0.945) / 0.056)) * 0.24
                let sphereAA = smoothstep(1.0 + aaWidth, 1.0 - aaWidth * 0.6, r)

                let alpha = clamp01(cometProfile * (cometWall + haloWall) * gain * sphereAA)
                if alpha <= 0.001 { continue }

                let col = mix(tailCol, headCol, t)
                buf.setPixel(x: x, y: y, r: col.x, g: col.y, b: col.z, a: alpha)
            }
        }

        return buf.makeCGImage(colorSpace: sRGBSpace)
    }

    // MARK: - 6. Approval Warm Amber Outer Meniscus Pulse Glow (r = 0.935, Zero Inner Ring)

    private static func bakeApprovalGlow(
        pxSize: Int,
        isDark: Bool,
        isCreation: Bool
    ) -> CGImage? {
        var buf = PixelBuffer(width: pxSize, height: pxSize)
        let half = Double(pxSize) * 0.5
        let invHalf = 1.0 / half
        let aaWidth = 1.25 * invHalf

        let amberCore = Vec3(x: 1.00, y: 0.76, z: 0.28)
        let amberCrest = Vec3(x: 1.00, y: 0.92, z: 0.64)
        let creationAmber = Vec3(x: 0.96, y: 0.72, z: 0.26)

        for y in 0..<pxSize {
            let v = (Double(y) + 0.5 - half) * invHalf
            for x in 0..<pxSize {
                let u = (Double(x) + 0.5 - half) * invHalf
                let r = hypot(u, v)
                if r < 0.68 || r > 1.0 + aaWidth { continue }

                let sphereAA = smoothstep(1.0 + aaWidth, 1.0 - aaWidth * 0.6, r)
                let clampedR = min(r, 0.9999)
                let nz = sqrt(max(0.0, 1.0 - clampedR * clampedR))
                let fresnelSoft = pow(max(0.0, 1.0 - nz), 3.2)
                let meniscusBand = exp(-sq((r - 0.935) / 0.048))

                var pr = 0.0, pg = 0.0, pb = 0.0, pa = 0.0
                if isCreation {
                    let a = clamp01((meniscusBand * 0.42 + pow(max(0.0, 1.0 - nz), 3.4) * 0.22) * sphereAA)
                    pr = creationAmber.x * a
                    pg = creationAmber.y * a
                    pb = creationAmber.z * a
                    pa = a
                } else {
                    let baseA = clamp01(meniscusBand * (isDark ? 0.52 : 0.46) + fresnelSoft * (isDark ? 0.32 : 0.24))
                    let crestA = clamp01(meniscusBand * pow(max(0.0, 1.0 - nz), 3.0) * (isDark ? 0.28 : 0.22))
                    pr = min(1.0, amberCore.x * baseA + amberCrest.x * crestA) * sphereAA
                    pg = min(1.0, amberCore.y * baseA + amberCrest.y * crestA) * sphereAA
                    pb = min(1.0, amberCore.z * baseA + amberCrest.z * crestA) * sphereAA
                    pa = clamp01((baseA + crestA * (1.0 - baseA * 0.52)) * sphereAA)
                }

                if pa > 0.001 {
                    buf.setPremulPixel(x: x, y: y, pr: pr, pg: pg, pb: pb, a: pa)
                }
            }
        }

        return buf.makeCGImage(colorSpace: sRGBSpace)
    }
}
