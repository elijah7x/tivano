import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Zero-CPU-wakeup WindowServer-composited Core Animation motion layer for the Plan A
/// 3D optical crystal glass and porcelain-dew orb.
///
/// Hosts six pre-baked `CALayer`s back-to-front purely on the render server with zero
/// `TimelineView` or main-thread per-frame wakeups:
/// 1. `backVaporLayer` (CW swirling glacial mist behind the core)
/// 2. `nucleusLayer` (3D alabaster-porcelain pearl with gentle Lissajous drift + soft breath)
/// 3. `frontSilkLayer` (CCW gossamer silk ribbons embracing the core)
/// 4. `workingCometLayer` (outer meniscus refracted comet arc, visible only in `.working`)
/// 5. `opticalShellLayer` (static 3D monotonic Fresnel crystal glass shell)
/// 6. `approvalGlowLayer` (outer meniscus warm amber breath, visible only in `.approval`)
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

    private static let backVaporSpinKey = "floatingOrb.backVaporSpin"
    private static let nucleusDriftKey = "floatingOrb.nucleusDrift"
    private static let nucleusBreathKey = "floatingOrb.nucleusBreath"
    private static let frontSilkSpinKey = "floatingOrb.frontSilkSpin"
    private static let workingCometSpinKey = "floatingOrb.workingCometSpin"
    private static let approvalGlowBreathKey = "floatingOrb.approvalGlowBreath"

    // Balanced resting angles (non-flipped AppKit CALayer +Y up: negative Z rotation is CW,
    // positive Z rotation is CCW).
    private static let backVaporRestingAngle: CGFloat = -0.35
    private static let frontSilkRestingAngle: CGFloat = 0.35
    private static let workingCometRestingAngle: CGFloat = 0.0

    private static let stillActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "contentsScale": NSNull(),
        "cornerRadius": NSNull(),
        "hidden": NSNull(),
        "contents": NSNull(),
        "sublayers": NSNull(),
    ]

    private enum MistCadence: Equatable {
        case calm
        case working
    }

    private struct AssetBucketKey: Hashable {
        let pixelSize: Int
        let isDark: Bool
        let isCreation: Bool
        let isApproval: Bool
    }

    // MARK: - Sublayers (Back-to-Front)

    private let backVaporLayer = CALayer()
    private let nucleusLayer = CALayer()
    private let frontSilkLayer = CALayer()
    private let workingCometLayer = CALayer()
    private let opticalShellLayer = CALayer()
    private let approvalGlowLayer = CALayer()

    private var orderedSublayers: [CALayer] {
        [
            backVaporLayer,
            nucleusLayer,
            frontSilkLayer,
            workingCometLayer,
            opticalShellLayer,
            approvalGlowLayer,
        ]
    }

    // MARK: - State

    private var visualState: FloatingOrbVisualState = .idle
    private var diameter: CGFloat = 48
    private var isDark = false
    private var isCreation = false
    private var isPaused = false
    private var hasConfigured = false
    private var backingScale: CGFloat = 2
    private var appliedAssetKey: AssetBucketKey?
    private var activeMistCadence: MistCadence?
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

        let previousCadence = Self.cadence(for: self.visualState)
        let nextCadence = Self.cadence(for: state)
        let cadenceChanged = !hasConfigured || previousCadence != nextCadence
        let stateChanged = !hasConfigured || self.visualState != state
        let sizeChanged = !hasConfigured || abs(self.diameter - clampedDiameter) >= 1e-4
        let appearanceChanged = !hasConfigured || self.isDark != isDark || self.isCreation != isCreation

        self.visualState = state
        self.diameter = clampedDiameter
        self.isDark = isDark
        self.isCreation = isCreation
        self.isPaused = isPaused
        self.hasConfigured = true

        if sizeChanged {
            placeLayers()
        }
        if sizeChanged || appearanceChanged || appliedAssetKey != currentAssetKey {
            applyOpticalLayers()
        }

        let forceMistReinstall = cadenceChanged || sizeChanged
        let forceWorkingReinstall = state == .working && (stateChanged || sizeChanged)
        let forceApprovalReinstall = state == .approval && (stateChanged || sizeChanged)
        syncMotionState(
            forceMistReinstall: forceMistReinstall,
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
        syncMotionState(
            forceMistReinstall: true,
            forceWorkingReinstall: visualState == .working,
            forceApprovalReinstall: visualState == .approval
        )
    }

    // MARK: - Layer Setup & Geometry

    private func setupLayers() {
        guard let root = layer else { return }
        root.actions = Self.stillActions
        root.masksToBounds = true

        for sublayer in orderedSublayers {
            sublayer.actions = Self.stillActions
            sublayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            sublayer.contentsGravity = .resizeAspect
            root.addSublayer(sublayer)
        }

        workingCometLayer.isHidden = true
        approvalGlowLayer.isHidden = true
        opticalShellLayer.opacity = 1.0

        applyBackingScaleToLayers()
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
        let orbBounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        layer?.cornerRadius = min(size.width, size.height) * 0.5
        for sublayer in orderedSublayers {
            sublayer.bounds = orbBounds
            sublayer.position = center
        }

        CATransaction.commit()
    }

    private func updateBackingScaleIfNeeded() {
        let nextScale = max(window?.backingScaleFactor ?? backingScale, 1)
        guard abs(nextScale - backingScale) >= 1e-3 else { return }
        backingScale = nextScale
        applyBackingScaleToLayers()
        if appliedAssetKey != currentAssetKey {
            applyOpticalLayers()
        }
    }

    private func applyBackingScaleToLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = backingScale
        for sublayer in orderedSublayers {
            sublayer.contentsScale = backingScale
        }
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

    private static func cadence(for state: FloatingOrbVisualState) -> MistCadence {
        state == .working ? .working : .calm
    }

    private static func opticalOpacities(
        for state: FloatingOrbVisualState
    ) -> (vapor: Float, nucleus: Float, silk: Float) {
        switch state {
        case .idle:
            return (0.92, 0.96, 0.88)
        case .unread:
            return (0.98, 1.00, 0.96)
        case .working:
            return (1.00, 1.00, 1.00)
        case .approval:
            return (0.94, 1.00, 0.92)
        }
    }

    // MARK: - State Synchronization

    private func syncMotionState(
        forceMistReinstall: Bool = false,
        forceWorkingReinstall: Bool = false,
        forceApprovalReinstall: Bool = false
    ) {
        if appliedAssetKey != currentAssetKey {
            applyOpticalLayers()
        }

        let opacities = Self.opticalOpacities(for: visualState)
        let targetCadence = Self.cadence(for: visualState)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backVaporLayer.opacity = opacities.vapor
        nucleusLayer.opacity = opacities.nucleus
        frontSilkLayer.opacity = opacities.silk
        opticalShellLayer.opacity = 1.0
        CATransaction.commit()

        switch visualState {
        case .idle, .unread:
            removeWorkingAnimations()
            removeApprovalAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            workingCometLayer.isHidden = true
            approvalGlowLayer.isHidden = true
            CATransaction.commit()

            if canAnimateNow {
                ensureMistAnimations(cadence: targetCadence, forceReinstall: forceMistReinstall)
            } else {
                applyMistRestingFrame()
            }

        case .working:
            removeApprovalAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            workingCometLayer.isHidden = false
            approvalGlowLayer.isHidden = true
            CATransaction.commit()

            if canAnimateNow {
                ensureMistAnimations(cadence: targetCadence, forceReinstall: forceMistReinstall)
                let cometRunning = workingCometLayer.animation(forKey: Self.workingCometSpinKey) != nil
                if forceWorkingReinstall || !cometRunning {
                    installWorkingAnimations()
                }
            } else {
                applyMistRestingFrame()
                applyWorkingRestingFrame()
            }

        case .approval:
            removeWorkingAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            workingCometLayer.isHidden = true
            approvalGlowLayer.isHidden = false
            CATransaction.commit()

            if canAnimateNow {
                ensureMistAnimations(cadence: targetCadence, forceReinstall: forceMistReinstall)
                let approvalRunning = approvalGlowLayer.animation(forKey: Self.approvalGlowBreathKey) != nil
                if forceApprovalReinstall || !approvalRunning {
                    installApprovalAnimations()
                }
            } else {
                applyMistRestingFrame()
                applyApprovalRestingFrame()
            }
        }
    }

    // MARK: - Mist & Porcelain Pearl Core Animation Choreography

    private func ensureMistAnimations(cadence: MistCadence, forceReinstall: Bool) {
        let alreadyRunning = activeMistCadence == cadence
            && backVaporLayer.animation(forKey: Self.backVaporSpinKey) != nil
            && nucleusLayer.animation(forKey: Self.nucleusDriftKey) != nil
            && nucleusLayer.animation(forKey: Self.nucleusBreathKey) != nil
            && frontSilkLayer.animation(forKey: Self.frontSilkSpinKey) != nil
        if forceReinstall || !alreadyRunning {
            installMistAnimations(cadence: cadence)
        }
    }

    private func removeMistAnimations() {
        backVaporLayer.removeAnimation(forKey: Self.backVaporSpinKey)
        nucleusLayer.removeAnimation(forKey: Self.nucleusDriftKey)
        nucleusLayer.removeAnimation(forKey: Self.nucleusBreathKey)
        frontSilkLayer.removeAnimation(forKey: Self.frontSilkSpinKey)
        activeMistCadence = nil
    }

    private func applyMistRestingFrame() {
        removeMistAnimations()
        let center = effectiveCenter
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backVaporLayer.transform = CATransform3DMakeRotation(Self.backVaporRestingAngle, 0, 0, 1)
        nucleusLayer.transform = CATransform3DIdentity
        nucleusLayer.position = center
        frontSilkLayer.transform = CATransform3DMakeRotation(Self.frontSilkRestingAngle, 0, 0, 1)
        CATransaction.commit()
    }

    private func installMistAnimations(cadence: MistCadence) {
        removeMistAnimations()
        guard canAnimateNow else {
            applyMistRestingFrame()
            return
        }

        let center = effectiveCenter
        let scale = orbScale
        let isWorking = cadence == .working

        let backVaporDuration: CFTimeInterval = isWorking ? 11.0 : 26.0
        let frontSilkDuration: CFTimeInterval = isWorking ? 7.5 : 18.0
        let nucleusDriftDuration: CFTimeInterval = isWorking ? 7.2 : 16.0
        let nucleusBreathDuration: CFTimeInterval = isWorking ? 2.8 : 5.6
        let driftAmpX: CGFloat = 1.1 * scale
        let driftAmpY: CGFloat = 0.86 * scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backVaporLayer.transform = CATransform3DMakeRotation(Self.backVaporRestingAngle, 0, 0, 1)
        nucleusLayer.transform = CATransform3DIdentity
        nucleusLayer.position = center
        frontSilkLayer.transform = CATransform3DMakeRotation(Self.frontSilkRestingAngle, 0, 0, 1)
        CATransaction.commit()

        // Non-flipped AppKit CALayer (+Y up): negative Z rotation is clockwise.
        let vaporSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        vaporSpin.fromValue = Double(Self.backVaporRestingAngle)
        vaporSpin.toValue = Double(Self.backVaporRestingAngle) - Double.pi * 2
        vaporSpin.duration = backVaporDuration
        vaporSpin.repeatCount = .infinity
        vaporSpin.isRemovedOnCompletion = false
        vaporSpin.beginTime = backVaporLayer.convertTime(1, from: nil)
        backVaporLayer.add(vaporSpin, forKey: Self.backVaporSpinKey)

        // Porcelain-dew pearl drifts gently along a closed Lissajous curve (+/-1.1pt at 48pt)
        // while breathing softly between 0.97 and 1.03 scale (never rotates so upper-left lighting stays true).
        let nucleusDrift = CAKeyframeAnimation(keyPath: "position")
        nucleusDrift.path = Self.makeLissajousDriftPath(center: center, ampX: driftAmpX, ampY: driftAmpY)
        nucleusDrift.duration = nucleusDriftDuration
        nucleusDrift.calculationMode = .paced
        nucleusDrift.repeatCount = .infinity
        nucleusDrift.isRemovedOnCompletion = false
        nucleusDrift.beginTime = nucleusLayer.convertTime(1, from: nil)
        nucleusLayer.add(nucleusDrift, forKey: Self.nucleusDriftKey)

        let nucleusBreath = CABasicAnimation(keyPath: "transform.scale")
        nucleusBreath.fromValue = 0.97
        nucleusBreath.toValue = 1.03
        nucleusBreath.duration = nucleusBreathDuration
        nucleusBreath.autoreverses = true
        nucleusBreath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        nucleusBreath.repeatCount = .infinity
        nucleusBreath.isRemovedOnCompletion = false
        nucleusBreath.beginTime = nucleusLayer.convertTime(1, from: nil)
        nucleusLayer.add(nucleusBreath, forKey: Self.nucleusBreathKey)

        // Positive Z rotation is counter-clockwise.
        let silkSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        silkSpin.fromValue = Double(Self.frontSilkRestingAngle)
        silkSpin.toValue = Double(Self.frontSilkRestingAngle) + Double.pi * 2
        silkSpin.duration = frontSilkDuration
        silkSpin.repeatCount = .infinity
        silkSpin.isRemovedOnCompletion = false
        silkSpin.beginTime = frontSilkLayer.convertTime(1, from: nil)
        frontSilkLayer.add(silkSpin, forKey: Self.frontSilkSpinKey)

        activeMistCadence = cadence
    }

    // MARK: - Working State Active Cue (Outer Meniscus Refracted Comet)

    private func removeWorkingAnimations() {
        workingCometLayer.removeAnimation(forKey: Self.workingCometSpinKey)
    }

    private func applyWorkingRestingFrame() {
        removeWorkingAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        workingCometLayer.opacity = 0.90
        workingCometLayer.transform = CATransform3DMakeRotation(Self.workingCometRestingAngle, 0, 0, 1)
        CATransaction.commit()
    }

    private func installWorkingAnimations() {
        removeWorkingAnimations()
        guard canAnimateNow else {
            applyWorkingRestingFrame()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        workingCometLayer.opacity = 0.96
        workingCometLayer.transform = CATransform3DMakeRotation(Self.workingCometRestingAngle, 0, 0, 1)
        CATransaction.commit()

        // Smooth clockwise 4.6s rotation along the outer meniscus (r = 0.945).
        let cometSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        cometSpin.fromValue = Double(Self.workingCometRestingAngle)
        cometSpin.toValue = Double(Self.workingCometRestingAngle) - Double.pi * 2
        cometSpin.duration = 4.6
        cometSpin.repeatCount = .infinity
        cometSpin.isRemovedOnCompletion = false
        cometSpin.beginTime = workingCometLayer.convertTime(1, from: nil)
        workingCometLayer.add(cometSpin, forKey: Self.workingCometSpinKey)
    }

    // MARK: - Approval State Warm Amber Outer Meniscus Breath

    private func removeApprovalAnimations() {
        approvalGlowLayer.removeAnimation(forKey: Self.approvalGlowBreathKey)
    }

    private func applyApprovalRestingFrame() {
        removeApprovalAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        approvalGlowLayer.opacity = 0.85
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
        approvalGlowLayer.opacity = 0.78
        CATransaction.commit()

        let glowOpacity = CABasicAnimation(keyPath: "opacity")
        glowOpacity.fromValue = 0.55
        glowOpacity.toValue = 1.0
        glowOpacity.duration = 2.6

        let glowGroup = CAAnimationGroup()
        glowGroup.animations = [glowOpacity]
        glowGroup.duration = 2.6
        glowGroup.autoreverses = true
        glowGroup.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glowGroup.repeatCount = .infinity
        glowGroup.isRemovedOnCompletion = false
        glowGroup.beginTime = approvalGlowLayer.convertTime(1, from: nil)
        approvalGlowLayer.add(glowGroup, forKey: Self.approvalGlowBreathKey)
    }

    // MARK: - Pre-Baked Asset Binding

    private var currentAssetKey: AssetBucketKey {
        AssetBucketKey(
            pixelSize: FloatingOrbMistEngine.quantizedPixelSize(diameter: diameter, backingScale: backingScale),
            isDark: isCreation ? false : isDark,
            isCreation: isCreation,
            isApproval: visualState == .approval
        )
    }

    private func applyOpticalLayers() {
        let key = currentAssetKey
        guard let baked = FloatingOrbMistEngine.layers(
            diameter: diameter,
            backingScale: backingScale,
            isDark: isDark,
            isCreation: isCreation,
            isApproval: visualState == .approval
        ) else {
            return
        }

        appliedAssetKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backVaporLayer.contents = baked.backVapor
        nucleusLayer.contents = baked.nucleus
        frontSilkLayer.contents = baked.frontSilk
        workingCometLayer.contents = baked.workingComet
        opticalShellLayer.contents = baked.crystalShell
        approvalGlowLayer.contents = baked.approvalGlow
        CATransaction.commit()
    }

    // MARK: - Lissajous Parallax Drift Path

    private static func makeLissajousDriftPath(
        center: CGPoint,
        ampX: CGFloat,
        ampY: CGFloat
    ) -> CGPath {
        let path = CGMutablePath()
        let samples = 64
        for index in 0...samples {
            let phase = (Double(index) / Double(samples)) * (.pi * 2)
            let x = center.x + ampX * CGFloat(sin(phase))
            let y = center.y + ampY * CGFloat(sin(2 * phase))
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
}
