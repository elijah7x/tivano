import Foundation

/// A capture run: the app launched with `--website-captures <folder>`
/// to render development screenshots. The run keeps to its
/// own storage folder and defaults suite under that folder and never reads the Keychain,
/// so the store, the settings and the provider adapters ask here before touching the
/// real ones. `WebsiteCaptures` and `ProductCaptures` in the app layer drive the run.
enum CaptureRun {
    /// The folder the captures are written to, from the launch arguments; nil in a normal launch.
    nonisolated static let outputDirectory: URL? = {
        #if DEBUG
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--website-captures"),
           arguments.indices.contains(index + 1) {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        #endif
        return nil
    }()

    nonisolated static var isEnabled: Bool { outputDirectory != nil }

    /// The folder an isolated control replay run owns, from `--control-replay <folder>`; nil otherwise.
    nonisolated static let replayDirectory: URL? = {
        #if DEBUG
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--control-replay"),
           arguments.indices.contains(index + 1) {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        #endif
        return nil
    }()

    nonisolated static var isControlReplay: Bool { replayDirectory != nil }

    nonisolated static var isIsolated: Bool { isEnabled || isControlReplay }

    /// When launched with `--no-providers`, the capture run reports every provider as
    /// uninstalled instead of installed and signed in, to preview the no-provider state.
    nonisolated static let simulatesNoProviders: Bool = {
        #if DEBUG
        return isEnabled && CommandLine.arguments.contains("--no-providers")
        #else
        return false
        #endif
    }()

    /// When launched with `--blank-home`, `--mention-demo`, `--review-demo` or `--rehearse-sends`
    /// (every `scripts/quick_run.sh` instance), sending a message rehearses a local demo reply
    /// instead of starting a real provider turn.
    nonisolated static let rehearsesSends: Bool = {
        #if DEBUG
        return isEnabled && (
            CommandLine.arguments.contains("--blank-home")
            || CommandLine.arguments.contains("--mention-demo")
            || CommandLine.arguments.contains("--review-demo")
            || CommandLine.arguments.contains("--rehearse-sends")
        )
        #else
        return false
        #endif
    }()

    /// When launched with `--quit-on-close` (passed by `scripts/quick_run.sh`),
    /// closing the last window terminates the app so ephemeral instances do not linger in the Dock.
    nonisolated static let quitsWhenLastWindowCloses: Bool = {
        #if DEBUG
        return isEnabled && CommandLine.arguments.contains("--quit-on-close")
        #else
        return false
        #endif
    }()

    /// When launched with `--preview-updates` or `--settings-page-preview about`,
    /// the capture run exposes update-channel controls while keeping real updates disabled.
    nonisolated static let previewsAppUpdates: Bool = {
        #if DEBUG
        guard isEnabled else { return false }
        let arguments = CommandLine.arguments
        if arguments.contains("--preview-updates") { return true }
        if let index = arguments.firstIndex(of: "--settings-page-preview"),
           arguments.indices.contains(index + 1) {
            return arguments[index + 1].lowercased() == "about"
        }
        return false
        #else
        return false
        #endif
    }()

    /// The library and thread files the run reads, under the output or replay folder.
    nonisolated static var storageRoot: URL? {
        (outputDirectory ?? replayDirectory)?.appendingPathComponent("storage", isDirectory: true)
    }

    /// The defaults the run reads and writes instead of the app's own.
    nonisolated static var defaults: UserDefaults? {
        isIsolated ? UserDefaults(suiteName: suiteName) : nil
    }

    /// The defaults suite the run owns; a run starts by wiping it.
    nonisolated static let suiteName: String = {
        guard let directory = outputDirectory ?? replayDirectory else { return "dev.tivano.Tivano.product-captures" }
        // An absolute preferences domain keeps its plist inside the capture folder,
        // rather than in the user's Library/Preferences. The path also isolates two
        // runs and stays stable when the same capture folder is resumed.
        return directory.standardizedFileURL.appendingPathComponent("settings").path
    }()

    #if DEBUG
    nonisolated static func prepareControlReplay() {
        guard let dir = replayDirectory, let root = storageRoot, let defaults else { return }
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: root.appendingPathComponent("threads", isDirectory: true), withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: dir.appendingPathComponent("home", isDirectory: true), withIntermediateDirectories: true)
        let seedURL = dir.appendingPathComponent("replay-seed.json")
        guard defaults.object(forKey: "controlReplaySeeded") == nil,
              fileManager.fileExists(atPath: seedURL.path),
              let data = try? Data(contentsOf: seedURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        for (key, value) in object {
            if let string = value as? String {
                defaults.set(string, forKey: key)
            } else if let dictionary = value as? [String: String] {
                defaults.set(dictionary, forKey: key)
            } else if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    defaults.set(number.boolValue, forKey: key)
                } else if CFNumberIsFloatType(number) {
                    defaults.set(number.doubleValue, forKey: key)
                } else {
                    defaults.set(number.intValue, forKey: key)
                }
            } else if JSONSerialization.isValidJSONObject(value),
                      let encoded = try? JSONSerialization.data(withJSONObject: value) {
                defaults.set(encoded, forKey: key)
            }
        }
        defaults.set(true, forKey: "controlReplaySeeded")
        defaults.synchronize()
    }
    #endif
}
