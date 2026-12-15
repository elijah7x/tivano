import Foundation
import IOKit

struct LidSleepSnapshot: Equatable, Sendable {
    let hasClamshell: Bool
    let isLidClosed: Bool
    let isSleepDisabled: Bool
}

enum LidSleepCommand: Equatable, Sendable {
    case disable
    case restore

    var shellCommand: String {
        switch self {
        case .disable: "/usr/bin/pmset -a disablesleep 1"
        case .restore: "/usr/bin/pmset -a disablesleep 0"
        }
    }

    var targetDisabled: Bool { self == .disable }
}

struct LidSleepEffects: Equatable, Sendable {
    let shouldSleepDisplayNow: Bool
}

enum LidSleepAuthError: Error, Equatable, Sendable {
    case cancelled
    case failed(String)
}

struct LidSleepStateMachine: Equatable, Sendable {
    private(set) var hasClamshell: Bool = false
    private(set) var isLidClosed: Bool = false
    private(set) var isSleepDisabled: Bool = false
    private(set) var enabledAt: Date? = nil
    private(set) var enabledByTivano: Bool = false
    private(set) var wasExternallyReset: Bool = false
    private var hasObservedSnapshot: Bool = false

    init() {}

    mutating func applySnapshot(_ snapshot: LidSleepSnapshot, now: Date) -> LidSleepEffects {
        let previousClosed = isLidClosed
        let previousDisabled = isSleepDisabled
        let hadObserved = hasObservedSnapshot

        hasObservedSnapshot = true
        hasClamshell = snapshot.hasClamshell
        isLidClosed = snapshot.isLidClosed

        let shouldSleepDisplayNow = snapshot.isSleepDisabled && hadObserved && !previousClosed && snapshot.isLidClosed

        if snapshot.isSleepDisabled {
            isSleepDisabled = true
            wasExternallyReset = false
            if !previousDisabled && !enabledByTivano {
                enabledAt = nil
            }
        } else {
            if previousDisabled && enabledByTivano {
                wasExternallyReset = true
            }
            isSleepDisabled = false
            enabledByTivano = false
            enabledAt = nil
        }

        return LidSleepEffects(shouldSleepDisplayNow: shouldSleepDisplayNow)
    }

    mutating func markTivanoEnabled(at now: Date) {
        isSleepDisabled = true
        enabledByTivano = true
        enabledAt = now
        wasExternallyReset = false
    }

    mutating func markTivanoRestored() {
        isSleepDisabled = false
        enabledByTivano = false
        enabledAt = nil
        wasExternallyReset = false
    }

    mutating func dismissExternalResetNotice() {
        wasExternallyReset = false
    }
}

enum LidSleepSupport {
    static func appleScriptSource(for command: LidSleepCommand, prompt: String) -> String {
        let escapedPrompt = prompt
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        return "do shell script \"\(command.shellCommand)\" with prompt \"\(escapedPrompt)\" with administrator privileges"
    }

    static func parsePmsetSleepDisabled(_ output: String) -> Bool? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("SleepDisabled") else { continue }
            let remainder = line.dropFirst("SleepDisabled".count)
            guard let first = remainder.first, first.isWhitespace else { continue }
            let value = remainder.trimmingCharacters(in: .whitespaces)
            if value == "1" { return true }
            if value == "0" { return false }
        }
        return nil
    }

    static func decodeSnapshot(
        serviceAvailable: Bool,
        clamshellState: Bool?,
        sleepDisabled: Bool?
    ) -> LidSleepSnapshot? {
        guard serviceAvailable, let sleepDisabled else { return nil }
        return LidSleepSnapshot(
            hasClamshell: clamshellState != nil,
            isLidClosed: clamshellState ?? false,
            isSleepDisabled: sleepDisabled
        )
    }

    static func classifyAppleScriptFailure(exitCode: Int32, stderr: String) -> LidSleepAuthError {
        let lowered = stderr.lowercased()
        if stderr.contains("-128")
            || lowered.contains("user canceled")
            || lowered.contains("user cancelled")
        {
            return .cancelled
        }
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(message.isEmpty ? "Exit code \(exitCode)" : message)
    }
}

enum LidSleepIORegistry {
    static func readSnapshot() -> LidSleepSnapshot? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else {
            return LidSleepSupport.decodeSnapshot(serviceAvailable: false, clamshellState: nil, sleepDisabled: nil)
        }
        defer { _ = IOObjectRelease(service) }

        let clamshellProp = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? Bool

        let sleepProp = IORegistryEntryCreateCFProperty(
            service,
            "SleepDisabled" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? Bool

        return LidSleepSupport.decodeSnapshot(
            serviceAvailable: true,
            clamshellState: clamshellProp,
            sleepDisabled: sleepProp
        )
    }
}
