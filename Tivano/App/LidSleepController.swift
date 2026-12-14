import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class LidSleepController {
    static let shared = LidSleepController()

    private(set) var hasClamshell: Bool = false
    private(set) var isSleepDisabled: Bool = false
    private(set) var enabledAt: Date? = nil
    private(set) var enabledByTivano: Bool = false
    private(set) var wasExternallyReset: Bool = false
    private(set) var isUpdating: Bool = false
    private(set) var lastError: String? = nil

    @ObservationIgnored private var machine = LidSleepStateMachine()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func start() {
        guard !started else { return }
        started = true
        if CaptureRun.isEnabled { return }

        observers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            },
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            },
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            },
        ]

        refresh()
    }

    func refresh() {
        if CaptureRun.isEnabled { return }
        let snapshot = LidSleepIORegistry.readSnapshot()
        let effects = machine.applySnapshot(snapshot, now: Date())
        syncFromMachine()
        if effects.shouldSleepDisplayNow {
            triggerDisplaySleepNow()
        }
        updatePolling()
    }

    private func syncFromMachine() {
        if hasClamshell != machine.hasClamshell { hasClamshell = machine.hasClamshell }
        if isSleepDisabled != machine.isSleepDisabled { isSleepDisabled = machine.isSleepDisabled }
        if enabledAt != machine.enabledAt { enabledAt = machine.enabledAt }
        if enabledByTivano != machine.enabledByTivano { enabledByTivano = machine.enabledByTivano }
        if wasExternallyReset != machine.wasExternallyReset { wasExternallyReset = machine.wasExternallyReset }
    }

    private func updatePolling() {
        if isSleepDisabled && hasClamshell && !CaptureRun.isEnabled {
            guard pollTask == nil else { return }
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(2))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled, let self else { break }
                    self.refresh()
                }
            }
        } else {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func triggerDisplaySleepNow() {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                // Ignore errors silently; display sleep on lid close is best-effort.
            }
        }
    }

    func setSleepDisabled(_ disabled: Bool) {
        guard !isUpdating, !CaptureRun.isEnabled else { return }
        isUpdating = true
        lastError = nil

        let promptKey = disabled
            ? "Tivano needs permission to disable macOS lid-close sleep. Restore it in Settings when done."
            : "Tivano needs permission to restore normal macOS sleep."
        let prompt = Self.localized(promptKey)
        let script = LidSleepSupport.appleScriptSource(
            for: disabled ? .disable : .restore,
            prompt: prompt
        )

        Task { @MainActor [weak self] in
            let (status, stderrText) = await Self.runAppleScript(script)
            guard let self else { return }
            defer { self.isUpdating = false }

            if status == 0 {
                var snapshot = LidSleepIORegistry.readSnapshot()
                if snapshot.isSleepDisabled != disabled {
                    // `pmset` updates powerd asynchronously; give IOPMrootDomain a brief moment to reflect it.
                    for _ in 0..<5 {
                        try? await Task.sleep(for: .milliseconds(100))
                        snapshot = LidSleepIORegistry.readSnapshot()
                        if snapshot.isSleepDisabled == disabled { break }
                    }
                }
                if snapshot.isSleepDisabled == disabled {
                    if disabled {
                        self.machine.markTivanoEnabled(at: .now)
                    } else {
                        self.machine.markTivanoRestored()
                    }
                    _ = self.machine.applySnapshot(snapshot, now: .now)
                    self.syncFromMachine()
                    self.updatePolling()
                } else {
                    _ = self.machine.applySnapshot(snapshot, now: .now)
                    self.syncFromMachine()
                    self.updatePolling()
                    self.lastError = Self.localized("System power settings did not update.")
                }
            } else {
                switch LidSleepSupport.classifyAppleScriptFailure(exitCode: status, stderr: stderrText) {
                case .cancelled:
                    break
                case .failed(let message):
                    self.lastError = message
                }
            }
        }
    }

    func dismissExternalResetNotice() {
        machine.dismissExternalResetNotice()
        syncFromMachine()
    }

    func clearError() {
        lastError = nil
    }

    private static func localized(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: "Localizable")
    }

    private nonisolated static func runAppleScript(_ script: String) async -> (status: Int32, stderr: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let stderrPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                    return
                }

                let stderrData = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                process.waitUntilExit()
                let stderrText = String(decoding: stderrData, as: UTF8.self)
                continuation.resume(returning: (process.terminationStatus, stderrText))
            }
        }
    }
}
