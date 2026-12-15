import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Zero-CPU-wakeup WindowServer-composited Core Animation motion layer for the floating orb.
///
/// Mirrors `HydraBreathRingView` and `SpinnerLayerView` so `.working` and `.approval` animate
/// strictly on the render server with zero per-frame SwiftUI or main-thread work, while `.idle`
/// and `.unread` stay strictly static at 0 fps (never mounted and never animated even on hover).
struct FloatingOrbMotionLayerView: NSViewRepresentable {
    let state: FloatingOrbVisualState
    let diameter: CGFloat
    let isDark: Bool
    let isCreation: Bool
    let isPaused: Bool

    func makeNSView(context: Context) -> FloatingOrbMotionNSView {
        let view = FloatingOrbMotionNSView()
        view.configure(
            state: state,
            diameter: diameter,
            isDark: isDark,
            isCreation: isCreation,
            isPaused: isPaused
        )
        return view
    }

    func updateNSView(_ nsView: FloatingOrbMotionNSView, context: Context) {
        nsView.configure(
            state: state,
            diameter: diameter,
            isDark: isDark,
            isCreation: isCreation,
            isPaused: isPaused
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: FloatingOrbMotionNSView, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }
}

final class FloatingOrbMotionNSView: NSView {
    private static let referenceDiameter: CGFloat = 48

    private static let causticOrbitKey = "floatingOrb.causticOrbit"
    private static let causticBreathKey = "floatingOrb.causticBreath"
    private static let primarySpinKey = "floatingOrb.primaryArcSpin"
    private static let secondarySpinKey = "floatingOrb.secondaryArcSpin"
    private static let approvalInnerKey = "floatingOrb.approvalInnerBreath"
    private static let approvalOuterKey = "floatingOrb.approvalOuterPulse"

    private static let stillActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "path": NSNull(),
        "strokeColor": NSNull(),
        "fillColor": NSNull(),
        "lineWidth": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "contentsScale": NSNull(),
        "colors": NSNull(),
        "locations": NSNull(),
        "startPoint": NSNull(),
        "endPoint": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull(),
        "sublayers": NSNull(),
    ]

    private struct WorkingAssets {
        let causticGlow: CGImage?
        let primaryArc: CGImage?
        let secondaryArc: CGImage?
    }

    private struct WorkingAssetKey: Hashable {
        let diameterTenths: Int
        let backingScaleTenths: Int
        let isDark: Bool
        let isCreation: Bool
    }

    @MainActor private static var assetCache: [WorkingAssetKey: WorkingAssets] = [:]
    private static let maxCachedAssetBuckets = 16

    // MARK: - Sublayers

    private let causticGlowLayer = CALayer()
    private let primaryArcLayer = CALayer()
    private let secondaryArcLayer = CALayer()
    private let approvalInnerRing = CAShapeLayer()
    private let approvalOuterRing = CAShapeLayer()

    // MARK: - State

    private var visualState: FloatingOrbVisualState = .idle
    private var diameter: CGFloat = 48
    private var isDark = false
    private var isCreation = false
    private var isPaused = false
    private var hasConfigured = false
    private var backingScale: CGFloat = 2
    private var appliedWorkingAssetKey: WorkingAssetKey?
    private var lastLaidOutBounds: CGRect = .zero

    // MARK: - Observers

    private weak var observedWindow: NSWindow?
    private nonisolated(unsafe) var defaultCenterObservers: [any NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [any NSObjectProtocol] = []
    private nonisolated(unsafe) var windowObservers: [any NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        setupLayers()
        installSystemObservers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    deinit {
        for observer in defaultCenterObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: diameter, height: diameter)
    }

    override var acceptsFirstResponder: Bool { false }

    override var canBecomeKeyView: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: - Configuration

    func configure(
        state: FloatingOrbVisualState,
        diameter: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        isPaused: Bool
    ) {
        let clampedDiameter = max(diameter, 1)

        if hasConfigured,
           self.visualState == state,
           abs(self.diameter - clampedDiameter) < 1e-4,
           self.isDark == isDark,
           self.isCreation == isCreation,
           self.isPaused == isPaused {
            return
        }

        let stateChanged = !hasConfigured || self.visualState != state
        let sizeChanged = !hasConfigured || abs(self.diameter - clampedDiameter) >= 1e-4
        let appearanceChanged = !hasConfigured || self.isDark != isDark || self.isCreation != isCreation
        let creationChanged = !hasConfigured || self.isCreation != isCreation

        self.visualState = state
        self.diameter = clampedDiameter
        self.isDark = isDark
        self.isCreation = isCreation
        self.isPaused = isPaused
        self.hasConfigured = true

        if sizeChanged {
            placeLayers()
        }
        if appearanceChanged {
            updateApprovalColors()
        }
        if state == .working && (sizeChanged || appearanceChanged || appliedWorkingAssetKey != currentWorkingAssetKey) {
            applyWorkingAssets()
        }

        let forceWorkingReinstall = state == .working && (stateChanged || sizeChanged || creationChanged)
        let forceApprovalReinstall = state == .approval && (stateChanged || sizeChanged)
        syncMotionState(
            forceWorkingReinstall: forceWorkingReinstall,
            forceApprovalReinstall: forceApprovalReinstall
        )
    }

    // MARK: - View & Window Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observedWindow !== window {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            observedWindow = window
            if let window {
                let names: [NSNotification.Name] = [
                    NSWindow.didChangeOcclusionStateNotification,
                    NSWindow.didMiniaturizeNotification,
                    NSWindow.didDeminiaturizeNotification,
                ]
                windowObservers = names.map { name in
                    NotificationCenter.default.addObserver(
                        forName: name,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.syncMotionState()
                        }
                    }
                }
            }
        }

        updateBackingScaleIfNeeded()
        syncMotionState()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScaleIfNeeded()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncMotionState()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncMotionState()
    }

    override func layout() {
        super.layout()
        guard bounds != lastLaidOutBounds else { return }
        lastLaidOutBounds = bounds
        placeLayers()
        if visualState == .working {
            syncMotionState(forceWorkingReinstall: true)
        } else if visualState == .approval {
            syncMotionState(forceApprovalReinstall: true)
        }
    }

    // MARK: - Layer Setup & Geometry

    private func setupLayers() {
        guard let root = layer else { return }
        root.actions = Self.stillActions
        root.masksToBounds = true

        for sublayer in [causticGlowLayer, primaryArcLayer, secondaryArcLayer] {
            sublayer.actions = Self.stillActions
            sublayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            sublayer.contentsGravity = .resizeAspect
            sublayer.isHidden = true
            root.addSublayer(sublayer)
        }

        for ring in [approvalInnerRing, approvalOuterRing] {
            ring.actions = Self.stillActions
            ring.fillColor = nil
            ring.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            ring.isHidden = true
            root.addSublayer(ring)
        }

        applyBackingScaleToLayers()
        updateApprovalColors()
        placeLayers()
    }

    private func installSystemObservers() {
        defaultCenterObservers = [
            NotificationCenter.default.addObserver(
                forName: .NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncMotionState()
                }
            },
            NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncMotionState()
                }
            },
        ]

        workspaceObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncMotionState()
                }
            },
        ]
    }

    private var effectiveCanvasSize: CGSize {
        if bounds.width > 0 && bounds.height > 0 {
            return bounds.size
        }
        return CGSize(width: diameter, height: diameter)
    }

    private var effectiveCenter: CGPoint {
        let size = effectiveCanvasSize
        return CGPoint(x: size.width * 0.5, y: size.height * 0.5)
    }

    private var orbScale: CGFloat {
        diameter / Self.referenceDiameter
    }

    private func placeLayers() {
        let size = effectiveCanvasSize
        let center = effectiveCenter
        let scale = orbScale
        let causticSize = max(diameter * 0.56, 4)

        let innerDiameter = 23.6 * scale
        let innerLineWidth = 1.05 * scale
        let outerDiameter = 29.8 * scale
        let outerLineWidth = 0.90 * scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        layer?.cornerRadius = min(size.width, size.height) * 0.5

        causticGlowLayer.bounds = CGRect(x: 0, y: 0, width: causticSize, height: causticSize)
        causticGlowLayer.position = CGPoint(x: center.x - 2.6 * scale, y: center.y + 2.8 * scale)

        let arcBounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        primaryArcLayer.bounds = arcBounds
        primaryArcLayer.position = center
        secondaryArcLayer.bounds = arcBounds
        secondaryArcLayer.position = center

        let innerRect = CGRect(x: 0, y: 0, width: innerDiameter, height: innerDiameter)
        approvalInnerRing.bounds = innerRect
        approvalInnerRing.position = center
        approvalInnerRing.lineWidth = innerLineWidth
        approvalInnerRing.path = CGPath(
            ellipseIn: innerRect.insetBy(dx: innerLineWidth * 0.5, dy: innerLineWidth * 0.5),
            transform: nil
        )

        let outerRect = CGRect(x: 0, y: 0, width: outerDiameter, height: outerDiameter)
        approvalOuterRing.bounds = outerRect
        approvalOuterRing.position = center
        approvalOuterRing.lineWidth = outerLineWidth
        approvalOuterRing.path = CGPath(
            ellipseIn: outerRect.insetBy(dx: outerLineWidth * 0.5, dy: outerLineWidth * 0.5),
            transform: nil
        )

        CATransaction.commit()
    }

    private func updateBackingScaleIfNeeded() {
        let nextScale = max(window?.backingScaleFactor ?? backingScale, 1)
        guard abs(nextScale - backingScale) >= 1e-3 else { return }
        backingScale = nextScale
        applyBackingScaleToLayers()
        if visualState == .working {
            applyWorkingAssets()
        }
    }

    private func applyBackingScaleToLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = backingScale
        causticGlowLayer.contentsScale = backingScale
        primaryArcLayer.contentsScale = backingScale
        secondaryArcLayer.contentsScale = backingScale
        approvalInnerRing.contentsScale = backingScale
        approvalOuterRing.contentsScale = backingScale
        CATransaction.commit()
    }

    private func updateApprovalColors() {
        let amber = Self.cgColor(FloatingOrbBrandPalette.approvalTint(isDark: isDark))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        approvalInnerRing.strokeColor = amber
        approvalOuterRing.strokeColor = amber
        CATransaction.commit()
    }

    // MARK: - Animation Gate (Intentionally Independent of NSApp.isActive)

    private var canAnimateNow: Bool {
        guard !isPaused,
              let window,
              !isHiddenOrHasHiddenAncestor,
              window.occlusionState.contains(.visible),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            return false
        }
        let thermal = ProcessInfo.processInfo.thermalState
        return thermal != .serious && thermal != .critical
    }

    // MARK: - State Synchronization

    private func syncMotionState(
        forceWorkingReinstall: Bool = false,
        forceApprovalReinstall: Bool = false
    ) {
        switch visualState {
        case .idle, .unread:
            removeWorkingAnimations()
            removeApprovalAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            causticGlowLayer.isHidden = true
            primaryArcLayer.isHidden = true
            secondaryArcLayer.isHidden = true
            approvalInnerRing.isHidden = true
            approvalOuterRing.isHidden = true
            CATransaction.commit()

        case .working:
            removeApprovalAnimations()
            if appliedWorkingAssetKey != currentWorkingAssetKey {
                applyWorkingAssets()
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            causticGlowLayer.isHidden = false
            primaryArcLayer.isHidden = false
            secondaryArcLayer.isHidden = false
            approvalInnerRing.isHidden = true
            approvalOuterRing.isHidden = true
            CATransaction.commit()

            if canAnimateNow {
                let alreadyRunning = causticGlowLayer.animation(forKey: Self.causticOrbitKey) != nil
                    && primaryArcLayer.animation(forKey: Self.primarySpinKey) != nil
                    && secondaryArcLayer.animation(forKey: Self.secondarySpinKey) != nil
                if forceWorkingReinstall || !alreadyRunning {
                    installWorkingAnimations()
                }
            } else {
                applyWorkingRestingFrame()
            }

        case .approval:
            removeWorkingAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            causticGlowLayer.isHidden = true
            primaryArcLayer.isHidden = true
            secondaryArcLayer.isHidden = true
            approvalInnerRing.isHidden = false
            approvalOuterRing.isHidden = false
            CATransaction.commit()

            if canAnimateNow {
                let alreadyRunning = approvalInnerRing.animation(forKey: Self.approvalInnerKey) != nil
                    && approvalOuterRing.animation(forKey: Self.approvalOuterKey) != nil
                if forceApprovalReinstall || !alreadyRunning {
                    installApprovalAnimations()
                }
            } else {
                applyApprovalRestingFrame()
            }
        }
    }

    // MARK: - Working State Animations

    private func removeWorkingAnimations() {
        causticGlowLayer.removeAnimation(forKey: Self.causticOrbitKey)
        causticGlowLayer.removeAnimation(forKey: Self.causticBreathKey)
        primaryArcLayer.removeAnimation(forKey: Self.primarySpinKey)
        secondaryArcLayer.removeAnimation(forKey: Self.secondarySpinKey)
    }

    private func applyWorkingRestingFrame() {
        removeWorkingAnimations()
        let center = effectiveCenter
        let scale = orbScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        causticGlowLayer.position = CGPoint(x: center.x - 2.6 * scale, y: center.y + 2.8 * scale)
        causticGlowLayer.opacity = isCreation ? 0.60 : 0.78
        causticGlowLayer.transform = CATransform3DIdentity
        primaryArcLayer.opacity = 1.0
        primaryArcLayer.transform = CATransform3DMakeRotation(0.28, 0, 0, 1)
        secondaryArcLayer.opacity = 1.0
        secondaryArcLayer.transform = CATransform3DMakeRotation(-0.35, 0, 0, 1)
        CATransaction.commit()
    }

    private func installWorkingAnimations() {
        removeWorkingAnimations()
        guard canAnimateNow else {
            applyWorkingRestingFrame()
            return
        }

        let center = effectiveCenter
        let scale = orbScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        causticGlowLayer.position = center
        causticGlowLayer.opacity = isCreation ? 0.62 : 0.78
        causticGlowLayer.transform = CATransform3DIdentity
        primaryArcLayer.opacity = 1.0
        primaryArcLayer.transform = CATransform3DIdentity
        secondaryArcLayer.opacity = 1.0
        secondaryArcLayer.transform = CATransform3DIdentity
        CATransaction.commit()

        let orbit = CAKeyframeAnimation(keyPath: "position")
        orbit.path = Self.makeCausticOrbitPath(center: center, scale: scale)
        orbit.duration = 6.4
        orbit.calculationMode = .paced
        orbit.repeatCount = .infinity
        orbit.isRemovedOnCompletion = false
        orbit.beginTime = causticGlowLayer.convertTime(1, from: nil)
        causticGlowLayer.add(orbit, forKey: Self.causticOrbitKey)

        let opacityBreath = CABasicAnimation(keyPath: "opacity")
        opacityBreath.fromValue = isCreation ? 0.48 : 0.62
        opacityBreath.toValue = isCreation ? 0.76 : 0.94

        let scaleBreath = CABasicAnimation(keyPath: "transform.scale")
        scaleBreath.fromValue = 0.92
        scaleBreath.toValue = 1.10

        let breathGroup = CAAnimationGroup()
        breathGroup.animations = [opacityBreath, scaleBreath]
        breathGroup.duration = 4.2
        breathGroup.autoreverses = true
        breathGroup.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breathGroup.repeatCount = .infinity
        breathGroup.isRemovedOnCompletion = false
        breathGroup.beginTime = causticGlowLayer.convertTime(1, from: nil)
        causticGlowLayer.add(breathGroup, forKey: Self.causticBreathKey)

        // Non-flipped AppKit coordinates (+Y up): negative Z rotation is clockwise.
        let primarySpin = CABasicAnimation(keyPath: "transform.rotation.z")
        primarySpin.fromValue = 0.0
        primarySpin.toValue = -Double.pi * 2
        primarySpin.duration = 5.8
        primarySpin.repeatCount = .infinity
        primarySpin.isRemovedOnCompletion = false
        primarySpin.beginTime = primaryArcLayer.convertTime(1, from: nil)
        primaryArcLayer.add(primarySpin, forKey: Self.primarySpinKey)

        // Positive Z rotation is counter-clockwise.
        let secondarySpin = CABasicAnimation(keyPath: "transform.rotation.z")
        secondarySpin.fromValue = 0.0
        secondarySpin.toValue = Double.pi * 2
        secondarySpin.duration = 9.2
        secondarySpin.repeatCount = .infinity
        secondarySpin.isRemovedOnCompletion = false
        secondarySpin.beginTime = secondaryArcLayer.convertTime(1, from: nil)
        secondaryArcLayer.add(secondarySpin, forKey: Self.secondarySpinKey)
    }

    // MARK: - Approval State Animations

    private func removeApprovalAnimations() {
        approvalInnerRing.removeAnimation(forKey: Self.approvalInnerKey)
        approvalOuterRing.removeAnimation(forKey: Self.approvalOuterKey)
    }

    private func applyApprovalRestingFrame() {
        removeApprovalAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        approvalInnerRing.opacity = 0.86
        approvalInnerRing.transform = CATransform3DIdentity
        approvalOuterRing.opacity = 0.50
        approvalOuterRing.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    private func installApprovalAnimations() {
        removeApprovalAnimations()
        guard canAnimateNow else {
            applyApprovalRestingFrame()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        approvalInnerRing.opacity = 0.76
        approvalInnerRing.transform = CATransform3DIdentity
        approvalOuterRing.opacity = 0.0
        approvalOuterRing.transform = CATransform3DIdentity
        CATransaction.commit()

        let innerOpacity = CABasicAnimation(keyPath: "opacity")
        innerOpacity.fromValue = 0.56
        innerOpacity.toValue = 0.96
        let innerScale = CABasicAnimation(keyPath: "transform.scale")
        innerScale.fromValue = 0.98
        innerScale.toValue = 1.03

        let innerGroup = CAAnimationGroup()
        innerGroup.animations = [innerOpacity, innerScale]
        innerGroup.duration = 1.6
        innerGroup.autoreverses = true
        innerGroup.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        innerGroup.repeatCount = .infinity
        innerGroup.isRemovedOnCompletion = false
        innerGroup.beginTime = approvalInnerRing.convertTime(1, from: nil)
        approvalInnerRing.add(innerGroup, forKey: Self.approvalInnerKey)

        let outerScale = CABasicAnimation(keyPath: "transform.scale")
        outerScale.fromValue = 0.96
        outerScale.toValue = 1.12
        let outerOpacity = CABasicAnimation(keyPath: "opacity")
        outerOpacity.fromValue = 0.78
        outerOpacity.toValue = 0.0

        let outerGroup = CAAnimationGroup()
        outerGroup.animations = [outerScale, outerOpacity]
        outerGroup.duration = 2.6
        outerGroup.timingFunction = CAMediaTimingFunction(name: .easeOut)
        outerGroup.repeatCount = .infinity
        outerGroup.isRemovedOnCompletion = false
        outerGroup.beginTime = approvalOuterRing.convertTime(1, from: nil)
        approvalOuterRing.add(outerGroup, forKey: Self.approvalOuterKey)
    }

    // MARK: - Pre-Baked Working CGImage Cache

    private var currentWorkingAssetKey: WorkingAssetKey {
        WorkingAssetKey(
            diameterTenths: Int((diameter * 10).rounded()),
            backingScaleTenths: Int((backingScale * 10).rounded()),
            isDark: isDark,
            isCreation: isCreation
        )
    }

    private func applyWorkingAssets() {
        let key = currentWorkingAssetKey
        let assets: WorkingAssets
        if let cached = Self.assetCache[key] {
            assets = cached
        } else {
            if Self.assetCache.count >= Self.maxCachedAssetBuckets {
                Self.assetCache.removeAll(keepingCapacity: true)
            }
            let scale = orbScale
            assets = WorkingAssets(
                causticGlow: Self.renderCausticGlowImage(
                    diameter: diameter,
                    backingScale: backingScale,
                    isDark: isDark,
                    isCreation: isCreation
                ),
                primaryArc: Self.renderTaperedArcImage(
                    diameter: diameter,
                    backingScale: backingScale,
                    radius: 16.4 * scale,
                    peakLineWidth: 1.35 * scale,
                    sweep: .pi * 1.02,
                    clockwise: true,
                    startAngle: .pi * 0.72,
                    isDark: isDark,
                    isCreation: isCreation,
                    isPrimary: true
                ),
                secondaryArc: Self.renderTaperedArcImage(
                    diameter: diameter,
                    backingScale: backingScale,
                    radius: 13.0 * scale,
                    peakLineWidth: 0.85 * scale,
                    sweep: .pi * 0.72,
                    clockwise: false,
                    startAngle: .pi * 1.18,
                    isDark: isDark,
                    isCreation: isCreation,
                    isPrimary: false
                )
            )
            Self.assetCache[key] = assets
        }

        appliedWorkingAssetKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        causticGlowLayer.contents = assets.causticGlow
        primaryArcLayer.contents = assets.primaryArc
        secondaryArcLayer.contents = assets.secondaryArc
        CATransaction.commit()
    }

    private static func makeCausticOrbitPath(center: CGPoint, scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let samples = 64
        let baseX = center.x - 1.0 * scale
        let baseY = center.y + 1.2 * scale
        let rx = 4.6 * scale
        let ry = 3.8 * scale

        for index in 0...samples {
            let phase = (Double(index) / Double(samples)) * (.pi * 2)
            let x = baseX + rx * CGFloat(sin(phase))
            let y = baseY + ry * CGFloat(cos(phase) + 0.28 * sin(2 * phase))
            let point = CGPoint(x: x, y: y)
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    private static func makeBitmapContext(
        pointSize: CGSize,
        backingScale: CGFloat
    ) -> CGContext? {
        let scale = max(backingScale, 1)
        let pixelWidth = max(Int((pointSize.width * scale).rounded(.up)), 1)
        let pixelHeight = max(Int((pointSize.height * scale).rounded(.up)), 1)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        context.scaleBy(x: scale, y: scale)
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        return context
    }

    private static func renderCausticGlowImage(
        diameter: CGFloat,
        backingScale: CGFloat,
        isDark: Bool,
        isCreation: Bool
    ) -> CGImage? {
        let size = max(diameter * 0.56, 4)
        guard let context = makeBitmapContext(pointSize: CGSize(width: size, height: size), backingScale: backingScale),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }

        let colors: [CGColor]
        let locations: [CGFloat]
        if isCreation {
            colors = [
                cgColor(FloatingOrbBrandPalette.clayHighlight, alpha: 0.80),
                cgColor(FloatingOrbBrandPalette.claySoft, alpha: 0.44),
                cgColor(FloatingOrbBrandPalette.clayUpper, alpha: 0.14),
                cgColor(FloatingOrbBrandPalette.clay, alpha: 0.0),
            ]
            locations = [0.0, 0.34, 0.70, 1.0]
        } else if isDark {
            colors = [
                cgColor(FloatingOrbBrandPalette.highlight, alpha: 0.92),
                cgColor(FloatingOrbBrandPalette.causticSky, alpha: 0.58),
                cgColor(FloatingOrbBrandPalette.darkPrimary, alpha: 0.24),
                cgColor(FloatingOrbBrandPalette.azureDeep, alpha: 0.0),
            ]
            locations = [0.0, 0.30, 0.66, 1.0]
        } else {
            colors = [
                cgColor(FloatingOrbBrandPalette.causticLight, alpha: 0.90),
                cgColor(FloatingOrbBrandPalette.azureTop, alpha: 0.52),
                cgColor(FloatingOrbBrandPalette.azureMid, alpha: 0.18),
                cgColor(FloatingOrbBrandPalette.azureDeep, alpha: 0.0),
            ]
            locations = [0.0, 0.32, 0.68, 1.0]
        }

        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: colors as CFArray,
            locations: locations
        ) else {
            return nil
        }

        let center = CGPoint(x: size * 0.5, y: size * 0.5)
        context.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: size * 0.5,
            options: []
        )
        return context.makeImage()
    }

    private static func renderTaperedArcImage(
        diameter: CGFloat,
        backingScale: CGFloat,
        radius: CGFloat,
        peakLineWidth: CGFloat,
        sweep: CGFloat,
        clockwise: Bool,
        startAngle: CGFloat,
        isDark: Bool,
        isCreation: Bool,
        isPrimary: Bool
    ) -> CGImage? {
        guard let context = makeBitmapContext(
            pointSize: CGSize(width: diameter, height: diameter),
            backingScale: backingScale
        ) else {
            return nil
        }

        let center = CGPoint(x: diameter * 0.5, y: diameter * 0.5)
        let dir: CGFloat = clockwise ? -1 : 1
        let segments = 64
        let stepAngle = sweep / CGFloat(segments)

        let tailRGB: (r: CGFloat, g: CGFloat, b: CGFloat)
        let midRGB: (r: CGFloat, g: CGFloat, b: CGFloat)
        let headRGB: (r: CGFloat, g: CGFloat, b: CGFloat)
        let peakAlpha: CGFloat

        if isCreation {
            if isPrimary {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.claySoft)
                midRGB = srgbComponents(FloatingOrbBrandPalette.clay)
                headRGB = srgbComponents(FloatingOrbBrandPalette.clayDeep)
                peakAlpha = 0.88
            } else {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.claySoft)
                midRGB = srgbComponents(FloatingOrbBrandPalette.clayUpper)
                headRGB = srgbComponents(FloatingOrbBrandPalette.clayHighlight)
                peakAlpha = 0.60
            }
        } else if isPrimary {
            if isDark {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.azureMid)
                midRGB = srgbComponents(FloatingOrbBrandPalette.darkPrimary)
                headRGB = srgbComponents(FloatingOrbBrandPalette.highlight)
                peakAlpha = 0.96
            } else {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.azureMid)
                midRGB = srgbComponents(FloatingOrbBrandPalette.azureDeep)
                headRGB = srgbComponents(FloatingOrbBrandPalette.causticLight)
                peakAlpha = 0.94
            }
        } else {
            if isDark {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.azureTop)
                midRGB = srgbComponents(FloatingOrbBrandPalette.causticSky)
                headRGB = srgbComponents(FloatingOrbBrandPalette.highlight)
                peakAlpha = 0.76
            } else {
                tailRGB = srgbComponents(FloatingOrbBrandPalette.azureUpper)
                midRGB = srgbComponents(FloatingOrbBrandPalette.causticSky)
                headRGB = srgbComponents(FloatingOrbBrandPalette.causticLight)
                peakAlpha = 0.70
            }
        }

        context.setLineCap(.butt)

        // Subtle optical bloom under the leading half of the primary glass comet.
        if !isCreation && isPrimary {
            let glowRGB = srgbComponents(isDark ? FloatingOrbBrandPalette.darkPrimary : FloatingOrbBrandPalette.azureTop)
            for index in 0..<segments {
                let t0 = CGFloat(index) / CGFloat(segments)
                let t1 = CGFloat(index + 1) / CGFloat(segments)
                let tMid = (t0 + t1) * 0.5
                guard tMid > 0.35 else { continue }
                let localT = (tMid - 0.35) / 0.65
                let a0 = startAngle + dir * (t0 * sweep)
                let a1 = startAngle + dir * (t1 * sweep + stepAngle * 0.05)
                let width = peakLineWidth * (1.8 + 0.9 * localT)
                let alpha = pow(localT, 1.4) * (isDark ? 0.24 : 0.18)

                context.setStrokeColor(red: glowRGB.r, green: glowRGB.g, blue: glowRGB.b, alpha: alpha)
                context.setLineWidth(width)
                context.beginPath()
                context.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: clockwise)
                context.strokePath()
            }
        }

        // Main smooth tapered comet stroke.
        for index in 0..<segments {
            let t0 = CGFloat(index) / CGFloat(segments)
            let t1 = CGFloat(index + 1) / CGFloat(segments)
            let tMid = (t0 + t1) * 0.5
            let a0 = startAngle + dir * (t0 * sweep)
            let a1 = startAngle + dir * (t1 * sweep + (index + 1 < segments ? stepAngle * 0.05 : 0))

            let widthFactor = 0.20 + 0.80 * pow(tMid, 0.72)
            let alpha = pow(tMid, 1.45) * peakAlpha
            let color = blendThree(tMid, tailRGB, midRGB, headRGB)

            context.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: alpha)
            context.setLineWidth(peakLineWidth * widthFactor)
            context.beginPath()
            context.addArc(center: center, radius: radius, startAngle: a0, endAngle: a1, clockwise: clockwise)
            context.strokePath()
        }

        // Rounded luminous head cap.
        let headAngle = startAngle + dir * sweep
        let headPoint = CGPoint(
            x: center.x + cos(headAngle) * radius,
            y: center.y + sin(headAngle) * radius
        )
        let capRadius = peakLineWidth * 0.52
        context.setFillColor(red: headRGB.r, green: headRGB.g, blue: headRGB.b, alpha: peakAlpha)
        context.fillEllipse(
            in: CGRect(
                x: headPoint.x - capRadius,
                y: headPoint.y - capRadius,
                width: capRadius * 2,
                height: capRadius * 2
            )
        )

        return context.makeImage()
    }

    private static func cgColor(_ color: Color, alpha: CGFloat? = nil) -> CGColor {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        if let alpha {
            return resolved.withAlphaComponent(alpha).cgColor
        }
        return resolved.cgColor
    }

    private static func srgbComponents(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        return (resolved.redComponent, resolved.greenComponent, resolved.blueComponent)
    }

    private static func blendThree(
        _ t: CGFloat,
        _ start: (r: CGFloat, g: CGFloat, b: CGFloat),
        _ mid: (r: CGFloat, g: CGFloat, b: CGFloat),
        _ end: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if t < 0.65 {
            let local = t / 0.65
            return (
                start.r + (mid.r - start.r) * local,
                start.g + (mid.g - start.g) * local,
                start.b + (mid.b - start.b) * local
            )
        }
        let local = (t - 0.65) / 0.35
        return (
            mid.r + (end.r - mid.r) * local,
            mid.g + (end.g - mid.g) * local,
            mid.b + (end.b - mid.b) * local
        )
    }
}
