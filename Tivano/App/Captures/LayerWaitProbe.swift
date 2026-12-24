#if DEBUG
import AppKit
import ObjectiveC

/// Names the layer behind each main-thread wait for the window server, for `--interaction-bench`
/// with `TIVANO_LAYER_WAITS=1`. SwiftUI packs small layers into shared surfaces and, when it runs
/// out of room, waits for an earlier commit to be displayed.
@MainActor
enum LayerWaitProbe {
    nonisolated(unsafe) private static var layer: CALayer?
    nonisolated(unsafe) private static var recent: [String] = []

    static func installIfAsked() {
        guard ProcessInfo.processInfo.environment["TIVANO_LAYER_WAITS"] != nil,
              let layerClass = NSClassFromString("RBLayer"),
              let display = class_getInstanceMethod(layerClass, NSSelectorFromString("displayWithBounds:callback:")),
              let contextClass = NSClassFromString("CAContext"),
              let wait = class_getInstanceMethod(contextClass, NSSelectorFromString("waitForCommitId:timeout:")) else { return }
        typealias Display = @convention(c) (AnyObject, Selector, CGRect, AnyObject?) -> Bool
        let displaySelector = NSSelectorFromString("displayWithBounds:callback:")
        let originalDisplay = unsafeBitCast(method_getImplementation(display), to: Display.self)
        let displayBlock: @convention(block) (AnyObject, CGRect, AnyObject?) -> Bool = { target, bounds, callback in
            let outer = layer
            layer = target as? CALayer
            defer { layer = outer }
            if Thread.isMainThread, let shown = layer { recent.append(describe(shown, chain: 3)); if recent.count > 400 { recent.removeFirst(200) } }
            return originalDisplay(target, displaySelector, bounds, callback)
        }
        method_setImplementation(display, imp_implementationWithBlock(displayBlock))

        typealias Wait = @convention(c) (AnyObject, Selector, UInt32, Double) -> Bool
        let waitSelector = NSSelectorFromString("waitForCommitId:timeout:")
        let originalWait = unsafeBitCast(method_getImplementation(wait), to: Wait.self)
        let waitBlock: @convention(block) (AnyObject, UInt32, Double) -> Bool = { context, commit, timeout in
            let start = ProcessInfo.processInfo.systemUptime
            let shown = originalWait(context, waitSelector, commit, timeout)
            let spent = (ProcessInfo.processInfo.systemUptime - start) * 1000
            if Thread.isMainThread, spent > 8 {
                let root = context.value(forKey: "layer") as? CALayer
                let current = context.value(forKey: "commitId") ?? "?"
                let owner = root.flatMap { root in NSApp.windows.first { $0.contentView?.layer.map { top(of: $0) === top(of: root) } ?? false } }
                WebsiteCaptures.log("layer-wait \(Int(spent)) ms of \(Int(timeout * 1000)), displayed \(shown), commit \(commit) now \(current), window \(owner.map { "\(type(of: $0)) visible \($0.occlusionState.contains(.visible))" } ?? "none")")
                let place = layer.map { $0.convert($0.bounds, to: top(of: $0)) } ?? .zero
                WebsiteCaptures.log("  layer: \(layer.map { describe($0, chain: 14) } ?? "?") at \(Int(place.minX)),\(Int(place.minY))")
                WebsiteCaptures.log("  before it: \(recent.suffix(12).joined(separator: " ; "))")
            }
            return shown
        }
        method_setImplementation(wait, imp_implementationWithBlock(waitBlock))
    }

    private static func top(of layer: CALayer) -> CALayer {
        var layer = layer
        while let above = layer.superlayer { layer = above }
        return layer
    }

    private static func describe(_ layer: CALayer, chain: Int) -> String {
        var names: [String] = ["\(Int(layer.bounds.width))x\(Int(layer.bounds.height))"]
        var next: CALayer? = layer
        while let current = next, names.count <= chain {
            if let view = current.delegate as? NSView { names.append(String(describing: type(of: view)).prefix(48) + (view.isHiddenOrHasHiddenAncestor ? "(hidden)" : "")) }
            next = current.superlayer
        }
        return names.joined(separator: "<")
    }
}
#endif
