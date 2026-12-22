import Foundation
import SwiftUI
import Synchronization

/// Per-row magnification levels for the sidebar's continuous hover, kept out of `@Observable`
/// so pointer moves never invalidate `SidebarView.body`. Only the leaf modifier on a row whose
/// level actually changed re-renders (at most six rows on a jump across the list).
@MainActor
final class SidebarMagnifier {
    private var cells: [UUID: ObservedValue<Int>] = [:]
    private var active: [UUID: Int] = [:]
    private(set) var hoveredID: UUID?
    private(set) var isDisabled = false

    func level(_ id: UUID) -> ObservedValue<Int> {
        if let cell = cells[id] { return cell }
        let cell = ObservedValue(active[id] ?? 0)
        cells[id] = cell
        return cell
    }

    func set(hovered: UUID?, neighbors: [UUID]) {
        var next: [UUID: Int] = [:]
        if let hovered {
            next[hovered] = 2
        }
        for id in neighbors where id != hovered && next[id] == nil {
            guard next.count < 3 else { break }
            next[id] = 1
        }
        hoveredID = hovered
        apply(next)
    }

    func reset() {
        hoveredID = nil
        guard !active.isEmpty else { return }
        apply([:])
    }

    func setDisabled(_ disabled: Bool) {
        isDisabled = disabled
        guard disabled, hoveredID != nil || !active.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reset()
        }
    }

    private func apply(_ next: [UUID: Int]) {
        var candidates = Array(active.keys)
        for id in next.keys where active[id] == nil {
            candidates.append(id)
        }
        active = next
        var writes: [(ObservedValue<Int>, Int)] = []
        writes.reserveCapacity(min(candidates.count, 6))
        for id in candidates {
            let target = next[id] ?? 0
            if let cell = cells[id] {
                if cell.value != target, writes.count < 6 {
                    writes.append((cell, target))
                }
            } else if target != 0 {
                cells[id] = ObservedValue(target)
            }
        }
        for (cell, value) in writes {
            cell.value = value
        }
    }
}

/// Leaf magnification modifier: observes only this row's `ObservedValue<Int>` cell so neither
/// `SidebarView.body` nor the enclosing row's `Equatable` inputs depend on hover magnification.
struct SidebarMagnify: ViewModifier {
    let id: UUID
    let magnifier: SidebarMagnifier?

    func body(content: Content) -> some View {
        let level = magnifier?.level(id).value ?? 0
        content
            .scaleEffect(Self.scale(for: level), anchor: .leading)
            .offset(x: Self.offset(for: level))
            .animation(magnifier?.isDisabled == false ? .smooth(duration: 0.2) : nil, value: level)
    }

    private static func scale(for level: Int) -> CGFloat {
        switch level {
        case 2: 1.06
        case 1: 1.025
        default: 1
        }
    }

    private static func offset(for level: Int) -> CGFloat {
        switch level {
        case 2: 3
        case 1: 1
        default: 0
        }
    }
}

/// Every row's frame in the list's space, kept out of observation like row heights:
/// rows write as they lay out, and only hover magnification or a drag grab reads them.
/// Each entry tracks the view instance (`owner`) that wrote it so a disappearing row
/// cannot clear a newer instance's frame for the same id.
@MainActor
final class SidebarRowFrames {
    private(set) var frames: [UUID: CGRect] = [:]
    private var owners: [UUID: UUID] = [:]
    /// Plain, non-observed flag set during `Chrome.panelSlide` so `SidebarRowFrameTracker`'s
    /// geometry closure returns the last reported value instead of running `action` on every frame.
    private nonisolated let holdFlag = Mutex(false)
    /// Bumped once when a slide hold clears; read only by `SidebarRowFrameTracker` so every
    /// visible row reports its final frame once.
    let flushRevision = ObservedValue<UInt64>(0)
    private var holdClearTask: Task<Void, Never>?

    nonisolated var isHoldingFrames: Bool {
        holdFlag.withLock { $0 }
    }

    func beginHold(for duration: Duration = .milliseconds(450)) {
        holdFlag.withLock { $0 = true }
        holdClearTask?.cancel()
        holdClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            self.endHold()
        }
    }

    func endHold() {
        holdClearTask?.cancel()
        holdClearTask = nil
        let wasHolding = holdFlag.withLock { holding -> Bool in
            guard holding else { return false }
            holding = false
            return true
        }
        if wasHolding {
            flushRevision.value &+= 1
        }
    }

    func note(_ id: UUID, _ frame: CGRect, owner: UUID) {
        if owners[id] == owner && frames[id] == frame { return }
        owners[id] = owner
        frames[id] = frame
    }

    @discardableResult
    func forget(_ id: UUID, owner: UUID) -> Bool {
        guard owners[id] == owner else { return false }
        owners[id] = nil
        frames[id] = nil
        return true
    }

    func frame(of id: UUID) -> CGRect? {
        frames[id]
    }

    /// The row under `point`, if a visible one is.
    func row(at point: CGPoint) -> UUID? {
        frames.first { $0.value.contains(point) }?.key
    }

    /// Matches across the 1pt spacing between adjacent rows without bridging gaps or headers.
    func hoveredRow(at point: CGPoint) -> UUID? {
        if let exact = row(at: point) { return exact }
        return frames.first { $0.value.insetBy(dx: 0, dy: -0.5).contains(point) }?.key
    }
}

/// Tracks a row's frame only while the view instance is appeared and trackable, preventing
/// late scroll-out geometry callbacks from writing stale frames back or racing with a
/// replacement instance for the same id.
struct SidebarRowFrameTracker: ViewModifier {
    let id: UUID
    let space: String
    let frames: SidebarRowFrames
    var isTrackable: Bool = true
    var onHeight: ((CGFloat) -> Void)? = nil
    var onRemoved: (() -> Void)? = nil

    @State private var owner = UUID()
    @State private var appearGeneration = 0
    @State private var isAppeared = false
    @State private var lastReported = ReportedFrameBox()

    private struct ReportedFrame: Equatable, Sendable {
        let frame: CGRect
        let generation: Int
        let active: Bool
        let flush: UInt64
    }

    private final class ReportedFrameBox: Sendable {
        private let state = Mutex<ReportedFrame?>(nil)

        func load() -> ReportedFrame? {
            state.withLock { $0 }
        }

        func store(_ value: ReportedFrame) {
            state.withLock { $0 = value }
        }
    }

    func body(content: Content) -> some View {
        let generation = appearGeneration
        let active = isAppeared && isTrackable
        let flush = frames.flushRevision.value
        let currentOwner = owner
        let space = self.space
        let frames = self.frames
        let lastReported = self.lastReported
        content
            .onGeometryChange(for: ReportedFrame.self) { [generation, active, flush, space, frames, lastReported] proxy in
                if frames.isHoldingFrames, let previous = lastReported.load() {
                    return previous
                }
                let reported = ReportedFrame(
                    frame: proxy.frame(in: .named(space)),
                    generation: generation,
                    active: active,
                    flush: flush
                )
                lastReported.store(reported)
                return reported
            } action: { reported in
                onHeight?(reported.frame.height)
                guard reported.generation == appearGeneration else { return }
                if reported.active && isAppeared && isTrackable {
                    frames.note(id, reported.frame, owner: currentOwner)
                } else if frames.forget(id, owner: currentOwner) {
                    onRemoved?()
                }
            }
            .onAppear {
                isAppeared = true
                appearGeneration &+= 1
            }
            .onDisappear {
                isAppeared = false
                if frames.forget(id, owner: currentOwner) {
                    onRemoved?()
                }
            }
    }
}
