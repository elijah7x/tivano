#if DEBUG
import AppKit
import Darwin
import Observation
import ScreenCaptureKit
import SwiftUI

/// Isolated live preview (`--floating-orb-preview`), automated high-DPI screenshot runner
/// (`--floating-orb-captures`), and Thor stress driver (`--floating-orb-stress`) for the
/// floating conversation orb.
@MainActor
@Observable
final class FloatingOrbPreview {
    static let shared = FloatingOrbPreview()

    nonisolated static var isPreviewRequested: Bool {
        CaptureRun.isEnabled && CommandLine.arguments.contains("--floating-orb-preview")
    }

    nonisolated static var isCapturesRequested: Bool {
        CaptureRun.isEnabled && CommandLine.arguments.contains("--floating-orb-captures")
    }

    nonisolated static var isStressRequested: Bool {
        CaptureRun.isEnabled && CommandLine.arguments.contains("--floating-orb-stress")
    }

    var isPaused = false
    var dockedEdge: FloatingOrbDockedEdge = .none
    var badgeOnLeading = false

    private var previewWindow: NSWindow?
    private var stressWindow: NSWindow?

    private static var parsedAppearance: AppearanceMode {
        let arguments = CommandLine.arguments
        let raw: String? = if let index = arguments.firstIndex(of: "--appearance"),
                              arguments.indices.contains(index + 1) {
            arguments[index + 1]
        } else if let prefixed = arguments.first(where: { $0.hasPrefix("--appearance=") }) {
            String(prefixed.dropFirst("--appearance=".count))
        } else {
            nil
        }
        switch raw?.lowercased() {
        case "light": return .light
        case "dark": return .dark
        case "system": return .system
        default: return .light
        }
    }

    // MARK: - Interactive Preview (`--floating-orb-preview`)

    static func runPreview(model: AppModel) async {
        await model.bootstrap()
        model.settings.hasSeenHydraIntro = true
        model.settings.hydraDefaultEnabled = false
        model.settings.themeStyle = .liquidGlass
        model.settings.appearanceMode = parsedAppearance
        model.settings.weatherWindowMode = .off

        let seeded = await seedLongDemoThreads(in: model, turnsPerThread: 5)
        if let primaryID = seeded.first {
            model.selectedThreadID = primaryID
        }

        shared.isPaused = false
        shared.dockedEdge = .none
        shared.badgeOnLeading = false

        let windowSize = NSSize(width: 1120, height: 680)
        let window = WindowManager.shared.makeCaptureWindow(size: windowSize)
        window.title = "Floating Chat Orb Preview"
        window.contentMinSize = NSSize(width: 960, height: 580)
        installPreviewContent(on: window, model: model)
        window.center()
        if CommandLine.arguments.contains("--background-preview") {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        WindowManager.shared.adoptPreviewWindow(window)
        shared.previewWindow = window
    }

    private static func installPreviewContent(on window: NSWindow, model: AppModel) {
        let frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
        let liveResize = WindowLiveResize(window: window)
        let root = FloatingOrbPreviewHostedRoot(model: model, liveResize: liveResize) {
            FloatingOrbInteractivePreviewView(model: model) {
                model.settings.floatingChatOrbEnabled = true
                FloatingOrbController.shared.showForPreview(model: model, openPod: true)
            }
        }
        let hosting = FrameHostingView(rootView: AnyView(root))
        hosting.frame = frame
        let container = NSView(frame: frame)
        container.addSubview(hosting)
        window.contentView = container
    }

    // MARK: - Automated Captures (`--floating-orb-captures`)

    static func runCaptures(model: AppModel) async {
        guard let output = CaptureRun.outputDirectory else { exit(1) }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(180))
            WebsiteCaptures.log("floating-orb-captures out of time, quitting")
            exit(2)
        }

        WebsiteCaptures.log("floating-orb-captures start \(output.path)")
        await model.bootstrap()
        guard model.isLibraryLoaded else {
            WebsiteCaptures.log("floating-orb-captures library failed to load")
            exit(1)
        }

        model.settings.hasSeenHydraIntro = true
        model.settings.hydraDefaultEnabled = false
        model.settings.floatingChatOrbEnabled = false
        model.settings.weatherWindowMode = .off

        let stage = Stage(model: model)
        stage.show(size: NSSize(width: 1100, height: 820))
        let recorder = Recorder(output: output, stage: stage)

        // (1)-(4): Four-state 48pt + 160pt comparison boards across all four visual modes.
        await captureStateBoards(model: model, stage: stage, recorder: recorder, output: output)

        // (5): Real ConversationSettingsPage scrolled to show Floating chat orb above Quick chat.
        await captureSettingsShot(model: model, stage: stage, recorder: recorder, output: output)

        // (6): Real FloatingOrbPodView seeded with a multi-turn long conversation + composer.
        let podSubrectOK = await capturePodShot(model: model, stage: stage, recorder: recorder, output: output)

        let expected = [
            "orb-states-liquid-light",
            "orb-states-liquid-dark",
            "orb-states-texture",
            "orb-states-creation",
            "floating-orb-settings",
            "floating-orb-pod",
        ]
        var allPresent = podSubrectOK
        for name in expected {
            let url = output.appendingPathComponent("\(name).png")
            let validation = validateCapturedPNG(at: url)
            WebsiteCaptures.log(
                "floating-orb-captures artifact \(name).png ok=\(validation.ok) "
                    + "bytes=\(validation.bytes) size=\(validation.width)x\(validation.height) "
                    + "variance=\(String(format: "%.2f", validation.variance)) reason=\(validation.reason)"
            )
            if !validation.ok {
                allPresent = false
            }
        }
        WebsiteCaptures.log("floating-orb-captures done ok=\(allPresent)")
        exit(allPresent ? 0 : 1)
    }

    private struct BoardCaptureSpec {
        let name: String
        let style: ThemeStyle
        let appearance: AppearanceMode
        let title: String
        let subtitle: String
    }

    private static func captureStateBoards(
        model: AppModel,
        stage: Stage,
        recorder: Recorder,
        output: URL
    ) async {
        stage.contentWindow?.orderOut(nil)

        let boardSize = NSSize(width: 1040, height: 560)
        let boardWindow = DCDisplayCycleGuardedWindow(
            contentRect: NSRect(origin: .zero, size: boardSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        boardWindow.isOpaque = false
        boardWindow.backgroundColor = .clear
        boardWindow.hasShadow = true
        boardWindow.level = .floating
        boardWindow.isReleasedWhenClosed = false
        boardWindow.center()
        defer {
            boardWindow.contentView = nil
            boardWindow.orderOut(nil)
            boardWindow.close()
        }

        let specs: [BoardCaptureSpec] = [
            BoardCaptureSpec(
                name: "orb-states-liquid-light",
                style: .liquidGlass,
                appearance: .light,
                title: "悬浮对话球 · 液态玻璃 浅色",
                subtitle: "晴空深釉蓝 · 四态 48pt 1:1 & 160pt 微距"
            ),
            BoardCaptureSpec(
                name: "orb-states-liquid-dark",
                style: .liquidGlass,
                appearance: .dark,
                title: "悬浮对话球 · 液态玻璃 深色",
                subtitle: "晴空深釉蓝 · 四态 48pt 1:1 & 160pt 微距"
            ),
            BoardCaptureSpec(
                name: "orb-states-texture",
                style: .texture,
                appearance: .dark,
                title: "悬浮对话球 · 质感主题",
                subtitle: "磨砂玻璃 · 晴空深釉蓝 · 四态 48pt 1:1 & 160pt 微距"
            ),
            BoardCaptureSpec(
                name: "orb-states-creation",
                style: .create,
                appearance: .light,
                title: "悬浮对话球 · 创作主题",
                subtitle: "暖白素瓷 + 珊瑚红 · 四态 48pt 1:1 & 160pt 微距"
            ),
        ]

        for spec in specs {
            let isDark = spec.style != .create && spec.appearance == .dark
            let nsAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            let solid: SolidSurfaces? = spec.style == .create ? .creation : nil

            model.settings.themeStyle = spec.style
            model.settings.appearanceMode = spec.appearance
            ThemeManager.apply(theme: spec.style == .create ? AppTheme.creationDefault : .system, style: spec.style)
            NSApp.appearance = nsAppearance
            boardWindow.appearance = nsAppearance

            stage.setBackdrop(FloatingOrbStudioBackdrop(style: spec.style, isDark: isDark))

            let boardView = FloatingOrbStatesBoardView(
                title: spec.title,
                subtitle: spec.subtitle,
                style: spec.style,
                isDark: isDark,
                isPaused: true,
                dockedEdge: .none,
                badgeOnLeading: false,
                onSelectOrb: nil
            )
            .environment(model)
            .font(.ui(.body))
            .preferredColorScheme(isDark ? .dark : .light)
            .environment(\.solidSurfaces, solid)
            .frame(width: boardSize.width, height: boardSize.height)

            let hosting = NSHostingView(rootView: boardView)
            hosting.frame = NSRect(origin: .zero, size: boardSize)
            hosting.appearance = nsAppearance
            boardWindow.contentView = hosting
            boardWindow.center()
            boardWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()

            try? await Task.sleep(for: .milliseconds(500))
            await captureWithFallback(
                name: spec.name,
                rect: boardWindow.frame,
                fallbackView: hosting,
                appearance: nsAppearance,
                recorder: recorder,
                output: output,
                activate: false
            )
        }
    }

    private static func captureSettingsShot(
        model: AppModel,
        stage: Stage,
        recorder: Recorder,
        output: URL
    ) async {
        model.settings.floatingChatOrbEnabled = false
        model.settings.themeStyle = .liquidGlass
        model.settings.theme = .system
        model.settings.appearanceMode = .light
        ThemeManager.apply(theme: .system, style: .liquidGlass)
        let aqua = NSAppearance(named: .aqua)
        NSApp.appearance = aqua

        stage.setBackdrop(FloatingOrbStudioBackdrop(style: .liquidGlass, isDark: false))
        stage.resize(to: NSSize(width: 1100, height: 820))
        if let stageWindow = stage.contentWindow {
            stageWindow.appearance = aqua
            stageWindow.makeKeyAndOrderFront(nil)
            WindowManager.shared.adoptPreviewWindow(stageWindow)
        }
        await stage.ensureActive()

        SettingsNavigation.shared.present(page: .conversation)

        if let stageWindow = stage.contentWindow {
            let deadline = Date.now.addingTimeInterval(3.0)
            while Date.now < deadline {
                if let scroll = settingsContentScrollView(in: stageWindow),
                   let doc = scroll.documentView,
                   doc.bounds.height > scroll.contentView.bounds.height + 80 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
            try? await Task.sleep(for: .milliseconds(300))
            scrollSettingsToBottom(in: stageWindow)
            try? await Task.sleep(for: .milliseconds(250))
            // Second pass in case async section layout expanded after first scroll.
            scrollSettingsToBottom(in: stageWindow)
            try? await Task.sleep(for: .milliseconds(450))

            let rect = stageWindow.frame.insetBy(dx: -36, dy: -36)
            await captureWithFallback(
                name: "floating-orb-settings",
                rect: rect,
                fallbackView: stageWindow.contentView,
                appearance: aqua,
                recorder: recorder,
                output: output,
                activate: true
            )
        }

        SettingsNavigation.shared.dismiss()
        try? await Task.sleep(for: .milliseconds(200))
    }

    private static func capturePodShot(
        model: AppModel,
        stage: Stage,
        recorder: Recorder,
        output: URL
    ) async -> Bool {
        let seededIDs = await seedLongDemoThreads(in: model, turnsPerThread: 6)
        if let primaryID = seededIDs.first {
            model.selectedThreadID = primaryID
        }

        model.settings.themeStyle = .liquidGlass
        model.settings.theme = .system
        model.settings.appearanceMode = .light
        ThemeManager.apply(theme: .system, style: .liquidGlass)
        let aqua = NSAppearance(named: .aqua)
        NSApp.appearance = aqua

        stage.setBackdrop(FloatingOrbStudioBackdrop(style: .liquidGlass, isDark: false))
        stage.contentWindow?.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(250))

        let stageWindowNumber = stage.contentWindow?.windowNumber ?? -1
        let preExisting = Set(NSApp.windows.map(\.windowNumber))

        model.settings.floatingChatOrbEnabled = true
        FloatingOrbController.shared.showForPreview(model: model, openPod: true)

        var podWindow: NSWindow?
        let deadline = Date.now.addingTimeInterval(3.0)
        while Date.now < deadline {
            podWindow = FloatingOrbController.shared.debugPodWindow()
                ?? findPodPanel(excludingStageWindowNumber: stageWindowNumber, preExisting: preExisting)
            if podWindow != nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        // Let timeline markdown layout, composer, and glass compositing settle.
        try? await Task.sleep(for: .milliseconds(750))

        let resolvedPod = FloatingOrbController.shared.debugPodWindow()
            ?? podWindow
            ?? findPodPanel(excludingStageWindowNumber: stageWindowNumber, preExisting: preExisting)
        let orbWindow = FloatingOrbController.shared.debugOrbWindow()
            ?? findOrbPanel(
                excludingStageWindowNumber: stageWindowNumber,
                excludingPodWindowNumber: resolvedPod?.windowNumber ?? -1
            )

        let scContent = try? await SCShareableContent.currentProcess
        let scWindowIDs = Set(scContent?.windows.map(\.windowID) ?? [])
        let podHasHostingView = resolvedPod?.contentView?.subviews.contains(where: { $0 is FloatingOrbPodHostingView }) ?? false
        if let resolvedPod {
            let inSCShareable = resolvedPod.windowNumber > 0
                && scWindowIDs.contains(CGWindowID(resolvedPod.windowNumber))
            let contentBounds = resolvedPod.contentView?.bounds ?? .zero
            WebsiteCaptures.log(
                "floating-orb-captures pod diagnostics "
                    + "windowNumber=\(resolvedPod.windowNumber) "
                    + "isVisible=\(resolvedPod.isVisible) "
                    + "isOnActiveSpace=\(resolvedPod.isOnActiveSpace) "
                    + "occlusionVisible=\(resolvedPod.occlusionState.contains(.visible)) "
                    + "hasHostingView=\(podHasHostingView) "
                    + "frame=\(NSStringFromRect(resolvedPod.frame)) "
                    + "contentViewBounds=\(NSStringFromRect(contentBounds)) "
                    + "inSCShareableContent=\(inSCShareable) "
                    + "scWindowCount=\(scWindowIDs.count)"
            )
        } else {
            WebsiteCaptures.log(
                "floating-orb-captures pod diagnostics resolvedPod=nil scWindowCount=\(scWindowIDs.count)"
            )
        }
        if let orbWindow {
            let orbInSCShareable = orbWindow.windowNumber > 0
                && scWindowIDs.contains(CGWindowID(orbWindow.windowNumber))
            WebsiteCaptures.log(
                "floating-orb-captures orb diagnostics "
                    + "windowNumber=\(orbWindow.windowNumber) "
                    + "isVisible=\(orbWindow.isVisible) "
                    + "isOnActiveSpace=\(orbWindow.isOnActiveSpace) "
                    + "occlusionVisible=\(orbWindow.occlusionState.contains(.visible)) "
                    + "frame=\(NSStringFromRect(orbWindow.frame)) "
                    + "inSCShareableContent=\(orbInSCShareable)"
            )
        }

        let podVisualRect: NSRect?
        let captureRect: NSRect
        if let resolvedPod {
            let visualPod = resolvedPod.frame.insetBy(
                dx: FloatingOrbPodView.outerShadowPadding,
                dy: FloatingOrbPodView.outerShadowPadding
            )
            podVisualRect = visualPod
            var union = visualPod
            if let orbWindow {
                let visualOrb = FloatingOrbGeometry.orbFrame(forPanelFrame: orbWindow.frame)
                let candidate = union.union(visualOrb)
                if candidate.width <= 760, candidate.height <= 780 {
                    union = candidate
                }
            }
            captureRect = union.insetBy(dx: -44, dy: -44)
        } else {
            podVisualRect = nil
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            captureRect = NSRect(
                x: screen.midX - 300,
                y: screen.midY - 320,
                width: 600,
                height: 640
            )
        }

        let usedFallback = await captureWithFallback(
            name: "floating-orb-pod",
            rect: captureRect,
            fallbackView: resolvedPod?.contentView,
            appearance: aqua,
            recorder: recorder,
            output: output,
            activate: false
        )

        let imageScreenRect: NSRect = if usedFallback {
            resolvedPod?.frame ?? captureRect
        } else if let visible = NSScreen.main?.visibleFrame {
            captureRect.intersection(visible)
        } else {
            captureRect
        }
        let podURL = output.appendingPathComponent("floating-orb-pod.png")
        let subrectValidation = validatePodSubrectPNG(
            at: podURL,
            podVisualRect: podVisualRect,
            imageScreenRect: imageScreenRect,
            minimumVariance: 120.0
        )
        WebsiteCaptures.log(
            "floating-orb-captures pod-subrect validation ok=\(subrectValidation.ok) "
                + "hasHostingView=\(podHasHostingView) "
                + "size=\(subrectValidation.width)x\(subrectValidation.height) "
                + "variance=\(String(format: "%.2f", subrectValidation.variance)) "
                + "minRequired=120.00 usedFallback=\(usedFallback) reason=\(subrectValidation.reason)"
        )
        return podHasHostingView && subrectValidation.ok
    }

    // MARK: - Automated Thor Stress (`--floating-orb-stress`)

    static func runStress(model: AppModel) async {
        guard let output = CaptureRun.outputDirectory else { exit(1) }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(180))
            WebsiteCaptures.log("floating-orb-stress out of time, quitting")
            exit(2)
        }

        WebsiteCaptures.log("floating-orb-stress start \(output.path)")
        await model.bootstrap()
        guard model.isLibraryLoaded else {
            WebsiteCaptures.log("floating-orb-stress library failed to load")
            exit(1)
        }

        model.settings.hasSeenHydraIntro = true
        model.settings.hydraDefaultEnabled = false
        model.settings.weatherWindowMode = .off
        model.settings.floatingChatOrbEnabled = true

        let seededIDs = await seedLongDemoThreads(in: model, turnsPerThread: 12)
        guard seededIDs.count >= 2 else {
            WebsiteCaptures.log("floating-orb-stress failed to seed 2 long conversations")
            exit(1)
        }
        model.selectedThreadID = seededIDs[0]

        let window = WindowManager.shared.makeCaptureWindow(size: NSSize(width: 1100, height: 760))
        window.center()
        window.orderFrontRegardless()
        WindowManager.shared.adoptPreviewWindow(window)
        shared.stressWindow = window
        try? await Task.sleep(for: .milliseconds(300))

        let report: FloatingOrbStressReport = await FloatingOrbController.shared.runDebugStress(model: model)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportURL = output.appendingPathComponent("floating-orb-stress.json")
        do {
            let data = try encoder.encode(report)
            try data.write(to: reportURL, options: .atomic)
        } catch {
            WebsiteCaptures.log("floating-orb-stress failed to write JSON report: \(error.localizedDescription)")
            exit(1)
        }

        WebsiteCaptures.log(
            "floating-orb-stress passed=\(report.passed) "
                + "visibilityTransitions=\(report.visibilityTransitions) "
                + "podMountUnmountCycles=\(report.podMountUnmountCycles) "
                + "threadSwitchCycles=\(report.threadSwitchCycles) "
                + "podUsesGuardedPanel=\(report.podUsesGuardedPanel) "
                + "contentClearedAfterHide=\(report.contentClearedAfterHide) "
                + "windowProbeVerified=\(report.windowProbeVerified) "
                + "draftCollisionRescued=\(report.draftCollisionRescued) "
                + "cleanDeactivateVerified=\(report.cleanDeactivateVerified) "
                + "notes=\(String(describing: report.notes))"
        )
        exit(report.passed ? 0 : 1)
    }

    // MARK: - Seeded Multi-Turn Long Conversations

    @discardableResult
    private static func seedLongDemoThreads(in model: AppModel, turnsPerThread: Int) async -> [UUID] {
        for thread in model.threads where thread.hasUnread {
            model.updateThread(thread.id) { $0.hasUnread = false }
        }

        let specs: [(title: String, topic: String)] = [
            ("悬浮对话球交互与贴边方案", "orb-layout"),
            ("台前调度可见性状态机排查", "stage-manager"),
        ]

        var createdIDs: [UUID] = []
        let now = Date.now

        for (index, spec) in specs.enumerated() {
            guard let thread = model.newThread(affiliation: .standalone, workspace: .local) else { continue }
            model.updateThread(thread.id) {
                $0.title = spec.title
                $0.hasCustomTitle = true
                $0.hydraEnabled = false
                $0.hasUnread = false
            }

            let runtime = model.runtime(for: thread.id)
            let loadDeadline = Date.now.addingTimeInterval(5)
            while runtime.isLoadingHistory, Date.now < loadDeadline {
                try? await Task.sleep(for: .milliseconds(30))
            }

            for turn in 1...turnsPerThread {
                let prompt = demoQuestion(topic: spec.topic, turn: turn)
                let reply = demoAnswer(topic: spec.topic, turn: turn)
                let messageID = "\(spec.topic)-m-\(turn)"
                runtime.rehearseTurn(prompt)
                runtime.rehearse(.messageDelta(id: messageID, text: reply))
                runtime.rehearse(.messageCompleted(id: messageID, text: ""))
                runtime.rehearse(.turnCompleted(status: .completed, error: nil))
                let finishDeadline = Date.now.addingTimeInterval(5)
                while runtime.isRunning, Date.now < finishDeadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }

            // Ensure thread 0 is strictly newest so FloatingOrbThreadSelector picks it first.
            let timestamp = now.addingTimeInterval(TimeInterval(-index * 45))
            model.updateThread(thread.id) {
                $0.updatedAt = timestamp
                $0.lastStatus = .completed
                $0.hasUnread = false
            }
            createdIDs.append(thread.id)
        }

        return createdIDs
    }

    private static func demoQuestion(topic: String, turn: Int) -> String {
        if topic == "orb-layout" {
            switch turn {
            case 1:
                return "悬浮对话球在多屏和靠边吸附时，怎么保证展开对话舱不遮挡球体也不越界？"
            case 2:
                return "如果把球拖到两个显示器共享的拼接边，半隐藏贴边会不会把球切进隔壁屏幕？"
            case 3:
                return "请给出 `FloatingOrbGeometry.podFrame` 的展开方向选择和边界钳制要点。"
            case 4:
                return "对话舱隐藏后视图树需要卸载吗？长时间挂机时内存和观察者怎么收口？"
            case 5:
                return "切到创作主题后，悬浮球和对话舱应该保留液态玻璃还是切到暖白素瓷？"
            default:
                return "第 \(turn) 轮复核：在长对话快速滚动与切换会话时，如何保持对话舱输入区和底锚稳定？"
            }
        } else {
            switch turn {
            case 1:
                return "macOS 开启台前调度（Stage Manager）后，Tivano 主窗口退到左侧缩略条时悬浮球应该出现吗？"
            case 2:
                return "如果 Tivano 和浏览器在同一组台前调度里并排显示，窗口未被遮挡时悬浮球该如何判断？"
            case 3:
                return "检查窗口遮挡面积时，怎么避免多窗口重叠造成重复计数？"
            default:
                return "第 \(turn) 轮边界检查：从其他 Space 切回或最小化主窗口后，状态机需要立即重算哪些输入？"
            }
        }
    }

    private static func demoAnswer(topic: String, turn: Int) -> String {
        if topic == "orb-layout" {
            switch turn {
            case 1:
                return """
                展开逻辑按「剩余水平空间更大的一侧」决定方向，并同步钳制在当前屏幕的 `visibleFrame` 内：

                - **水平方向**：比较球体左侧与右侧到屏幕可用区的距离，优先向更宽敞的一侧展开 `392×536pt` 对话舱，保留 `10pt` 间距。
                - **垂直对齐**：球体位于屏幕上半区时顶部对齐、下半区时底部对齐，并留出 `8pt` 屏幕安全边距。
                - **重叠检测**：若小屏钳制后与球体发生交集，直接返回 `overlapsOrb = true` 供控制器避让。
                """
            case 2:
                return "不会。`FloatingOrbGeometry.sharedEdges(of:among:)` 会在垂向有正交叠且边界误差 `<= 2pt` 时识别出共享拼接边；共享边上禁用半隐藏贴边吸附，只保留普通屏幕内钳制，避免球体被切进相邻显示器。"
            case 3:
                return """
                关键规则收敛在纯函数 `FloatingOrbGeometry.podFrame` 里，方便离线夹具直接覆盖多屏矩阵：

                ```swift
                let (frame, overlapsOrb) = FloatingOrbGeometry.podFrame(
                    orbFrame: orbRect,
                    visibleFrame: screen.visibleFrame
                )
                ```

                这样无论是外接 4K 还是 13 寸内置屏，对话舱尺寸都会自动收缩到 `visibleFrame` 减去边距以内，不会出现裁切。
                """
            case 4:
                return "需要。对话舱面板在 `orderOut` 之后按既有 Quick Chat 约定把 `contentView` 置空，彻底释放 SwiftUI 观察订阅和排版缓存，避免在后台长期驻留时持续消耗 CPU 或内存。"
            case 5:
                return "遵循主题契约：液态玻璃与质感主题采用**晴空深釉蓝**凝露光核；切到**创作主题**时自动切换到**暖白素瓷（#FEFEFD / #FFFFFF）+ 珊瑚红（#B5654A）**实底材质与细描边，不再叠加玻璃反光。"
            default:
                return """
                第 \(turn) 轮复核结论：

                1. 对话舱使用 `DCDisplayCycleGuardedPanel` 承载，防止 macOS 26 透明标题/玻璃层在布局周期内重入崩溃。
                2. 切换会话只更新目标线程绑定与时间线数据源，保持外层面板复用、隐藏即清空 `contentView`。
                3. 静止态（`idle` / `unread`）零 `TimelineView` 挂载，仅 `working` 与 `approval` 在可见且未暂停时驱动动效。
                """
            }
        } else {
            switch turn {
            case 1:
                return "应该出现。左侧缩略条里 WindowServer 上报的窗口尺寸远小于 AppKit 原始窗口（比例低于 `0.85`）或位于屏幕负坐标区，`isFullScaleOnStage` 会判定为 `false`，从而正常显示悬浮对话球。"
            case 2:
                return "当 Tivano 与其他应用在同一台前调度分组中并排可见（满尺寸、在当前 Space、未最小化且遮挡面积比例 `< 35%`）时，主窗口本身已经触手可及，策略会返回 `.hidden` 让悬浮球自动退场，避免屏幕同时出现两个 Tivano 入口。"
            case 3:
                return "`isSubstantiallyCovered` 使用沿 X 轴扫描线并合并 Y 区间的方式计算精确并集面积，只统计正常层级且属于其他进程的不透明前景窗口，彻底避免多个重叠窗口重复累加覆盖率。"
            default:
                return "第 \(turn) 轮核对完成：监听应用激活/失活、活跃 Space 切换、主窗口遮挡与最小化变化，触发去抖后的 `FloatingOrbVisibilityPolicy.evaluate` 重算，确保切换流畅无闪烁。"
            }
        }
    }

    // MARK: - Window, Scroll & Capture Helpers

    @discardableResult
    private static func captureWithFallback(
        name: String,
        rect: NSRect,
        fallbackView: NSView?,
        appearance: NSAppearance?,
        recorder: Recorder,
        output: URL,
        activate: Bool
    ) async -> Bool {
        let targetURL = output.appendingPathComponent("\(name).png")
        try? FileManager.default.removeItem(at: targetURL)

        await recorder.still(name, rect, activate: activate)

        if validateCapturedPNG(at: targetURL).ok {
            return false
        }

        WebsiteCaptures.log("floating-orb-captures fallback bitmap render for \(name)")
        guard let fallbackView,
              let data = renderHighDPIPNG(view: fallbackView, appearance: appearance) else {
            WebsiteCaptures.log("floating-orb-captures fallback failed for \(name)")
            return true
        }
        try? data.write(to: targetURL, options: .atomic)
        return true
    }

    private struct CapturedPNGValidation {
        let ok: Bool
        let bytes: Int
        let width: Int
        let height: Int
        let variance: Double
        let reason: String
    }

    private static func computePixelStats(
        for cgImage: CGImage
    ) -> (variance: Double, maxAlpha: UInt8, hasDifferentPixel: Bool)? {
        let sampleWidth = min(cgImage.width, 128)
        let sampleHeight = min(cgImage.height, 128)
        guard sampleWidth > 0, sampleHeight > 0 else { return nil }
        let bytesPerRow = sampleWidth * 4
        var pixels = [UInt8](repeating: 0, count: sampleHeight * bytesPerRow)
        guard let context = CGContext(
            data: &pixels,
            width: sampleWidth,
            height: sampleHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .none
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

        let pixelCount = sampleWidth * sampleHeight
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var sumA = 0.0
        var sumR2 = 0.0
        var sumG2 = 0.0
        var sumB2 = 0.0
        var sumA2 = 0.0
        var maxAlpha: UInt8 = 0
        var hasDifferentPixel = false
        let firstR = pixels[0]
        let firstG = pixels[1]
        let firstB = pixels[2]
        let firstA = pixels[3]

        for index in 0..<pixelCount {
            let offset = index * 4
            let rByte = pixels[offset]
            let gByte = pixels[offset + 1]
            let bByte = pixels[offset + 2]
            let aByte = pixels[offset + 3]

            if aByte > maxAlpha { maxAlpha = aByte }
            if !hasDifferentPixel,
               rByte != firstR || gByte != firstG || bByte != firstB || aByte != firstA {
                hasDifferentPixel = true
            }

            let r = Double(rByte)
            let g = Double(gByte)
            let b = Double(bByte)
            let a = Double(aByte)
            sumR += r
            sumR2 += r * r
            sumG += g
            sumG2 += g * g
            sumB += b
            sumB2 += b * b
            sumA += a
            sumA2 += a * a
        }

        let n = Double(pixelCount)
        let varR = max(0, (sumR2 / n) - (sumR / n) * (sumR / n))
        let varG = max(0, (sumG2 / n) - (sumG / n) * (sumG / n))
        let varB = max(0, (sumB2 / n) - (sumB / n) * (sumB / n))
        let varA = max(0, (sumA2 / n) - (sumA / n) * (sumA / n))
        return (varR + varG + varB + varA, maxAlpha, hasDifferentPixel)
    }

    private static func validatePodSubrectPNG(
        at url: URL,
        podVisualRect: NSRect?,
        imageScreenRect: NSRect,
        minimumVariance: Double
    ) -> CapturedPNGValidation {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard let podVisualRect else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "missing-pod-window")
        }
        guard bytes > 0 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "empty-file")
        }
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "decode-failed")
        }
        guard !imageScreenRect.isNull, !imageScreenRect.isEmpty,
              imageScreenRect.width > 0, imageScreenRect.height > 0 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cgImage.width, height: cgImage.height, variance: 0, reason: "invalid-image-rect")
        }

        let visiblePod = podVisualRect.intersection(imageScreenRect)
        guard !visiblePod.isNull, !visiblePod.isEmpty,
              visiblePod.width > 1, visiblePod.height > 1 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "pod-outside-capture")
        }

        let normX = (visiblePod.minX - imageScreenRect.minX) / imageScreenRect.width
        let normY = (imageScreenRect.maxY - visiblePod.maxY) / imageScreenRect.height
        let normW = visiblePod.width / imageScreenRect.width
        let normH = visiblePod.height / imageScreenRect.height

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let cropMinX = max(0, Int((normX * imgW).rounded(.down)))
        let cropMinY = max(0, Int((normY * imgH).rounded(.down)))
        let cropMaxX = min(cgImage.width, Int(((normX + normW) * imgW).rounded(.up)))
        let cropMaxY = min(cgImage.height, Int(((normY + normH) * imgH).rounded(.up)))
        let cropW = cropMaxX - cropMinX
        let cropH = cropMaxY - cropMinY
        guard cropW >= 16, cropH >= 16 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cropW, height: cropH, variance: 0, reason: "pod-subrect-too-small")
        }

        let cropRect = CGRect(x: cropMinX, y: cropMinY, width: cropW, height: cropH)
        guard let cropped = cgImage.cropping(to: cropRect) else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cropW, height: cropH, variance: 0, reason: "subrect-crop-failed")
        }
        guard let stats = computePixelStats(for: cropped) else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cropW, height: cropH, variance: 0, reason: "bitmap-context-failed")
        }
        guard stats.maxAlpha > 0 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cropW, height: cropH, variance: stats.variance, reason: "pod-subrect-transparent")
        }
        guard stats.hasDifferentPixel, stats.variance > minimumVariance else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: cropW, height: cropH, variance: stats.variance, reason: "pod-subrect-blank-or-missing")
        }
        return CapturedPNGValidation(ok: true, bytes: bytes, width: cropW, height: cropH, variance: stats.variance, reason: "ok")
    }

    private static func validateCapturedPNG(at url: URL) -> CapturedPNGValidation {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard bytes > 0 else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "empty-file")
        }
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return CapturedPNGValidation(ok: false, bytes: bytes, width: 0, height: 0, variance: 0, reason: "decode-failed")
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 200, height >= 200 else {
            return CapturedPNGValidation(
                ok: false,
                bytes: bytes,
                width: width,
                height: height,
                variance: 0,
                reason: "dimensions-too-small"
            )
        }

        guard let stats = computePixelStats(for: cgImage) else {
            return CapturedPNGValidation(
                ok: false,
                bytes: bytes,
                width: width,
                height: height,
                variance: 0,
                reason: "bitmap-context-failed"
            )
        }

        guard stats.maxAlpha > 0 else {
            return CapturedPNGValidation(
                ok: false,
                bytes: bytes,
                width: width,
                height: height,
                variance: stats.variance,
                reason: "fully-transparent"
            )
        }
        guard stats.hasDifferentPixel, stats.variance > 1.0 else {
            return CapturedPNGValidation(
                ok: false,
                bytes: bytes,
                width: width,
                height: height,
                variance: stats.variance,
                reason: "uniform-color"
            )
        }
        return CapturedPNGValidation(
            ok: true,
            bytes: bytes,
            width: width,
            height: height,
            variance: stats.variance,
            reason: "ok"
        )
    }

    private static func renderHighDPIPNG(view: NSView, appearance: NSAppearance?) -> Data? {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale: CGFloat = 2
        let pixelsWide = max(1, Int((bounds.width * scale).rounded()))
        let pixelsHigh = max(1, Int((bounds.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = bounds.size
        let render = {
            view.cacheDisplay(in: bounds, to: rep)
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(render)
        } else {
            render()
        }
        return rep.representation(using: .png, properties: [:])
    }

    private static func findPodPanel(
        excludingStageWindowNumber: Int,
        preExisting: Set<Int>
    ) -> NSWindow? {
        let candidates = NSApp.windows.filter { window in
            window.windowNumber != excludingStageWindowNumber
                && window.isVisible
                && window.alphaValue > 0.05
                && window.frame.width >= 260
                && window.frame.width <= 680
                && window.frame.height >= 300
                && window.frame.height <= 820
        }
        if let freshPanel = candidates.first(where: { $0 is NSPanel && !preExisting.contains($0.windowNumber) }) {
            return freshPanel
        }
        if let panel = candidates.first(where: { $0 is NSPanel }) {
            return panel
        }
        return candidates.first(where: { !preExisting.contains($0.windowNumber) }) ?? candidates.first
    }

    private static func findOrbPanel(
        excludingStageWindowNumber: Int,
        excludingPodWindowNumber: Int
    ) -> NSWindow? {
        NSApp.windows.first { window in
            window is NSPanel
                && window.windowNumber != excludingStageWindowNumber
                && window.windowNumber != excludingPodWindowNumber
                && window.isVisible
                && window.alphaValue > 0.05
                && window.frame.width >= 48
                && window.frame.width <= 160
                && window.frame.height >= 48
                && window.frame.height <= 160
        }
    }

    private static func settingsContentScrollView(in window: NSWindow) -> NSScrollView? {
        guard let root = window.contentView else { return nil }
        return findAllScrollViews(in: root)
            .filter { scroll in
                let docHeight = scroll.documentView?.bounds.height ?? 0
                return scroll.bounds.width >= 400 && docHeight > scroll.contentView.bounds.height + 40
            }
            .max { lhs, rhs in
                (lhs.documentView?.bounds.height ?? 0) < (rhs.documentView?.bounds.height ?? 0)
            }
    }

    private static func scrollSettingsToBottom(in window: NSWindow) {
        guard let scroll = settingsContentScrollView(in: window),
              let document = scroll.documentView else {
            return
        }
        let clip = scroll.contentView
        let bottomY: CGFloat = clip.isFlipped
            ? max(0, document.bounds.maxY - clip.bounds.height)
            : document.bounds.minY
        let targetRect = NSRect(origin: NSPoint(x: clip.bounds.minX, y: bottomY), size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(targetRect).origin)
        scroll.reflectScrolledClipView(clip)

        let revealRect = NSRect(
            x: 0,
            y: clip.isFlipped ? max(0, document.bounds.maxY - 40) : document.bounds.minY,
            width: 10,
            height: 40
        )
        document.scrollToVisible(revealRect)
        scroll.reflectScrolledClipView(clip)
    }

    private static func findAllScrollViews(in view: NSView) -> [NSScrollView] {
        var result: [NSScrollView] = []
        if let scroll = view as? NSScrollView {
            result.append(scroll)
        }
        for subview in view.subviews {
            result.append(contentsOf: findAllScrollViews(in: subview))
        }
        return result
    }
}

// MARK: - Hosted Root & Studio Backdrops

private struct FloatingOrbPreviewHostedRoot<Content: View>: View {
    let model: AppModel
    let liveResize: WindowLiveResize
    @ViewBuilder let content: () -> Content

    var body: some View {
        let scheme = model.settings.effectiveColorScheme
        content()
            .modifier(HostedEnvironment(model: model, liveResize: liveResize))
            .preferredColorScheme(scheme)
            .onChange(of: scheme, initial: true) { _, scheme in
                NSApp.appearance = switch scheme {
                case nil: nil
                case .light: NSAppearance(named: .aqua)
                case .dark: NSAppearance(named: .darkAqua)
                @unknown default: nil
                }
            }
    }
}

private struct FloatingOrbStudioBackdrop: View {
    let style: ThemeStyle
    let isDark: Bool

    var body: some View {
        if style == .create {
            LinearGradient(
                colors: [Color(hex: "#FBFBF9"), Color(hex: "#F2F0EC")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
        } else if isDark {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(hex: "#0D131F"),
                        Color(hex: "#152033"),
                        Color(hex: "#1B2940"),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [
                        FloatingOrbBrandPalette.azureGlow.opacity(0.24),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.28, y: 0.24),
                    startRadius: 20,
                    endRadius: 520
                )
                RadialGradient(
                    colors: [
                        FloatingOrbBrandPalette.approvalAmberDark.opacity(0.14),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.78, y: 0.72),
                    startRadius: 20,
                    endRadius: 460
                )
            }
            .ignoresSafeArea()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(hex: "#EEF5FD"),
                        Color(hex: "#F5F8FC"),
                        Color(hex: "#E6EEF8"),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(
                    colors: [
                        FloatingOrbBrandPalette.skyLight.opacity(0.32),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.25, y: 0.22),
                    startRadius: 20,
                    endRadius: 520
                )
                RadialGradient(
                    colors: [
                        FloatingOrbBrandPalette.approvalAmber.opacity(0.12),
                        .clear,
                    ],
                    center: UnitPoint(x: 0.80, y: 0.78),
                    startRadius: 20,
                    endRadius: 440
                )
            }
            .ignoresSafeArea()
        }
    }
}

// MARK: - Interactive Preview View (`--floating-orb-preview`)

private struct FloatingOrbInteractivePreviewView: View {
    let model: AppModel
    let onOpenRealOrb: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let preview = FloatingOrbPreview.shared
        let style = model.settings.themeStyle
        let isDark = style != .create && colorScheme == .dark

        ZStack(alignment: .top) {
            FloatingOrbStatesBoardView(
                title: boardTitle(style: style, isDark: isDark),
                subtitle: boardSubtitle(style: style),
                style: style,
                isDark: isDark,
                isPaused: preview.isPaused,
                dockedEdge: preview.dockedEdge,
                badgeOnLeading: preview.badgeOnLeading,
                onSelectOrb: { _ in onOpenRealOrb() }
            )
            .padding(.top, 56)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)

            HStack(spacing: 6) {
                chip(title: "液态玻璃", symbol: "sparkles", isSelected: style == .liquidGlass) {
                    model.settings.themeStyle = .liquidGlass
                }
                chip(title: "质感", symbol: "square.on.square", isSelected: style == .texture) {
                    model.settings.themeStyle = .texture
                }
                chip(title: "创作", symbol: "paintbrush", isSelected: style == .create) {
                    model.settings.themeStyle = .create
                }

                Divider()
                    .frame(height: 14)
                    .opacity(0.35)

                chip(
                    title: isDark ? "深色" : "浅色",
                    symbol: isDark ? "moon.fill" : "sun.min.fill",
                    isSelected: false
                ) {
                    model.settings.appearanceMode = isDark ? .light : .dark
                }
                .disabled(style == .create)
                .opacity(style == .create ? 0.45 : 1)

                chip(
                    title: preview.isPaused ? "静止帧" : "实时动效",
                    symbol: preview.isPaused ? "pause.circle" : "play.circle",
                    isSelected: !preview.isPaused
                ) {
                    preview.isPaused.toggle()
                }

                Divider()
                    .frame(height: 14)
                    .opacity(0.35)

                Button(action: onOpenRealOrb) {
                    HStack(spacing: 5) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(verbatim: "打开悬浮球与对话舱")
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(
                                FloatingOrbBrandPalette.primaryTint(
                                    isDark: isDark,
                                    isCreation: style == .create
                                )
                            )
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .chromeGlassCapsule()
            .padding(.top, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FloatingOrbStudioBackdrop(style: style, isDark: isDark))
    }

    private func boardTitle(style: ThemeStyle, isDark: Bool) -> String {
        switch style {
        case .liquidGlass:
            isDark ? "悬浮对话球 · 液态玻璃 深色" : "悬浮对话球 · 液态玻璃 浅色"
        case .texture:
            "悬浮对话球 · 质感主题"
        case .create:
            "悬浮对话球 · 创作主题"
        }
    }

    private func boardSubtitle(style: ThemeStyle) -> String {
        switch style {
        case .create:
            "暖白素瓷 + 珊瑚红 · 点击任意球体或上方按钮打开真实悬浮对话舱"
        case .texture:
            "磨砂玻璃 · 晴空深釉蓝 · 点击任意球体或上方按钮打开真实悬浮对话舱"
        case .liquidGlass:
            "晴空深釉蓝 · 点击任意球体或上方按钮打开真实悬浮对话舱"
        }
    }

    private func chip(title: String, symbol: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .medium))
                Text(verbatim: title)
                    .font(.ui(size: 11, weight: isSelected ? .semibold : .regular))
            }
            .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Chrome.accent.opacity(0.22))
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Four-State Comparison Board (48pt 1:1 + 160pt Macro)

private struct FloatingOrbStatesBoardView: View {
    let title: String
    let subtitle: String
    let style: ThemeStyle
    let isDark: Bool
    let isPaused: Bool
    let dockedEdge: FloatingOrbDockedEdge
    let badgeOnLeading: Bool
    let onSelectOrb: ((FloatingOrbVisualState) -> Void)?

    private var isCreation: Bool { style == .create }

    private var primaryInk: Color {
        if isCreation { return SolidSurfaces.creation.ink }
        return isDark ? Color.white.opacity(0.94) : Color(hex: "#16202E")
    }

    private var secondaryInk: Color {
        if isCreation { return SolidSurfaces.creation.muted }
        return isDark ? Color.white.opacity(0.66) : Color(hex: "#4C5C70")
    }

    private var cardBackground: Color {
        if isCreation { return SolidSurfaces.creation.card }
        return isDark ? Color.white.opacity(0.055) : Color.white.opacity(0.58)
    }

    private var cardBorder: Color {
        if isCreation { return SolidSurfaces.creation.hairline }
        return isDark ? Color.white.opacity(0.11) : Color(hex: "#445661").opacity(0.12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.ui(size: 20, weight: .semibold))
                        .foregroundStyle(primaryInk)
                    Text(verbatim: subtitle)
                        .font(.ui(size: 12.5, weight: .regular))
                        .foregroundStyle(secondaryInk)
                }

                Spacer(minLength: 16)

                HStack(spacing: 8) {
                    paletteSwatch(
                        color: FloatingOrbBrandPalette.primaryTint(isDark: isDark, isCreation: isCreation),
                        label: isCreation ? "珊瑚红" : "晴空深釉蓝"
                    )
                    paletteSwatch(
                        color: FloatingOrbBrandPalette.approvalTint(isDark: isDark),
                        label: "等待确认 · 暖琥珀"
                    )
                }
            }

            HStack(spacing: 16) {
                ForEach(FloatingOrbVisualState.allCases, id: \.self) { state in
                    stateColumn(for: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.clear)
                .background(FloatingOrbStudioBackdrop(style: style, isDark: isDark))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(cardBorder, lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    private func stateColumn(for state: FloatingOrbVisualState) -> some View {
        let card = VStack(spacing: 14) {
            VStack(spacing: 3) {
                Text(verbatim: stateTitle(state))
                    .font(.ui(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryInk)
                Text(verbatim: stateDetail(state))
                    .font(.ui(size: 11, weight: .regular))
                    .foregroundStyle(secondaryInk)
            }

            // 160pt macro inspection well
            ZStack {
                wellBackdrop(state: state)
                FloatingOrbView(
                    state: state,
                    diameter: 160,
                    dockedEdge: dockedEdge,
                    isPaused: isPaused,
                    badgeOnLeading: badgeOnLeading
                )
            }
            .frame(width: 196, height: 196)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(cardBorder, lineWidth: 0.75)
            )

            Text(verbatim: "160pt · 微距")
                .font(.ui(size: 10.5, weight: .medium))
                .foregroundStyle(secondaryInk)

            // 48pt 1:1 desktop scale well
            HStack(spacing: 12) {
                ZStack {
                    wellBackdrop(state: state)
                    FloatingOrbView(
                        state: state,
                        diameter: 48,
                        dockedEdge: dockedEdge,
                        isPaused: isPaused,
                        badgeOnLeading: badgeOnLeading
                    )
                }
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(cardBorder, lineWidth: 0.75)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "48pt · 1:1")
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(primaryInk)
                    Text(verbatim: state.usesTimeline ? "动态光核" : "静止 0% CPU")
                        .font(.ui(size: 10.5, weight: .regular))
                        .foregroundStyle(secondaryInk)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        )

        if let onSelectOrb {
            Button {
                onSelectOrb(state)
            } label: {
                card
            }
            .buttonStyle(.plain)
        } else {
            card
        }
    }

    @ViewBuilder
    private func wellBackdrop(state: FloatingOrbVisualState) -> some View {
        if isCreation {
            LinearGradient(
                colors: [SolidSurfaces.creation.canvas, SolidSurfaces.creation.sidebar],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else if isDark {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: "#111A29"), Color(hex: "#1A273B")],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .fill(
                        (state == .approval
                            ? FloatingOrbBrandPalette.approvalAmberDark
                            : FloatingOrbBrandPalette.azureGlow
                        ).opacity(0.18)
                    )
                    .blur(radius: 24)
                    .offset(x: -18, y: -20)
            }
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: "#E8F1FC"), Color(hex: "#DCE7F5")],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .fill(
                        (state == .approval
                            ? FloatingOrbBrandPalette.approvalAmber
                            : FloatingOrbBrandPalette.skyLight
                        ).opacity(0.24)
                    )
                    .blur(radius: 22)
                    .offset(x: -16, y: -18)
            }
        }
    }

    private func paletteSwatch(color: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.65), lineWidth: 0.75))
            Text(verbatim: label)
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(secondaryInk)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .background(
            Capsule(style: .continuous)
                .fill(cardBackground)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 0.75)
        )
    }

    private func stateTitle(_ state: FloatingOrbVisualState) -> String {
        switch state {
        case .idle: "Idle · 静默"
        case .working: "Working · 工作中"
        case .unread: "Unread · 未读"
        case .approval: "Approval · 等待确认"
        }
    }

    private func stateDetail(_ state: FloatingOrbVisualState) -> String {
        switch state {
        case .idle: "静态凝露光核"
        case .working: "流转光核 + 轨道弧"
        case .unread: "高亮光珠 + 角标"
        case .approval: "暖琥珀呼吸双环"
        }
    }
}
#endif
