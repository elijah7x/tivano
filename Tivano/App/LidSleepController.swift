import AppKit
import Foundation
import IOKit
import Observation
import SystemConfiguration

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
    @ObservationIgnored private var hasPendingReadFailure = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var delayedRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var scPreferences: SCPreferences?
    @ObservationIgnored private var ioNotifyPort: IONotificationPortRef?
    @ObservationIgnored private var ioInterestObject: io_object_t = 0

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

        startPowerPreferencesObserver()
        startRootDomainInterestObserver()
        refresh()
    }

    func refresh() {
        if CaptureRun.isEnabled { return }
        guard let snapshot = LidSleepIORegistry.readSnapshot() else {
            // Preserve the last known state and keep retrying so a transient IOKit failure
            // never clears an active warning dot or stops monitoring.
            hasPendingReadFailure = true
            updatePolling()
            return
        }
        apply(snapshot, now: Date())
    }

    private func apply(_ snapshot: LidSleepSnapshot, now: Date) {
        hasPendingReadFailure = false
        let effects = machine.applySnapshot(snapshot, now: now)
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
        let shouldPoll = ((isSleepDisabled && hasClamshell) || hasPendingReadFailure) && !CaptureRun.isEnabled
        if shouldPoll {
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

    /// Event-driven observer for commits to `com.apple.PowerManagement.plist` (such as external
    /// `pmset` calls or third-party power tools), so changes while Tivano is backgrounded are
    /// picked up immediately without idle polling.
    private func startPowerPreferencesObserver() {
        guard scPreferences == nil else { return }
        guard let prefs = SCPreferencesCreate(
            nil,
            "Tivano" as CFString,
            "com.apple.PowerManagement.plist" as CFString
        ) else {
            return
        }
        var context = SCPreferencesContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCPreferencesCallBack = { _, _, info in
            guard let info else { return }
            let controller = Unmanaged<LidSleepController>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated {
                controller.handlePowerPreferencesChanged()
            }
        }
        guard SCPreferencesSetCallback(prefs, callback, &context),
              SCPreferencesSetDispatchQueue(prefs, .main)
        else {
            return
        }
        scPreferences = prefs
    }

    private func handlePowerPreferencesChanged() {
        refresh()
        delayedRefreshTask?.cancel()
        delayedRefreshTask = Task { @MainActor [weak self] in
            // `powerd` propagates SCPreferences commits into IOPMrootDomain asynchronously.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    /// Event-driven observer for `IOPMrootDomain` general interest messages (including
    /// `kIOPMMessageClamshellStateChange`), ensuring lid-close display sleep fires even if
    /// another process disabled sleep without activating Tivano first.
    private func startRootDomainInterestObserver() {
        guard ioNotifyPort == nil else { return }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return }
        defer { _ = IOObjectRelease(service) }

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)

        var interest: io_object_t = 0
        let callback: IOServiceInterestCallback = { refcon, _, _, _ in
            guard let refcon else { return }
            let controller = Unmanaged<LidSleepController>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated {
                controller.refresh()
            }
        }
        let status = IOServiceAddInterestNotification(
            port,
            service,
            kIOGeneralInterest,
            callback,
            Unmanaged.passUnretained(self).toOpaque(),
            &interest
        )
        guard status == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            return
        }
        ioNotifyPort = port
        ioInterestObject = interest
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
                if snapshot?.isSleepDisabled != disabled {
                    // `pmset` updates powerd asynchronously; give IOPMrootDomain a brief moment to reflect it.
                    for _ in 0..<5 {
                        try? await Task.sleep(for: .milliseconds(100))
                        snapshot = LidSleepIORegistry.readSnapshot()
                        if snapshot?.isSleepDisabled == disabled { break }
                    }
                }
                if let snapshot {
                    if snapshot.isSleepDisabled == disabled {
                        if disabled {
                            self.machine.markTivanoEnabled(at: .now)
                        } else {
                            self.machine.markTivanoRestored()
                        }
                        self.apply(snapshot, now: .now)
                    } else {
                        self.apply(snapshot, now: .now)
                        self.lastError = Self.localized("System power settings did not update.")
                    }
                } else {
                    // Command succeeded but IOKit readback is unavailable: fail safe by keeping
                    // the warning visible and polling until a valid snapshot can confirm state.
                    if disabled {
                        self.machine.markTivanoEnabled(at: .now)
                        self.syncFromMachine()
                    }
                    self.hasPendingReadFailure = true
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
