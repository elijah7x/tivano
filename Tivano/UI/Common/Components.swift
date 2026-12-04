import AppKit
import SwiftUI

struct ProviderIcon: View {
    let provider: ProviderKind
    var size: CGFloat = 14

    var body: some View {
        Image(provider.iconName)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

struct ProviderCardHeader<Trailing: View>: View {
    static var iconSize: CGFloat { 28 }
    static var iconSpacing: CGFloat { 12 }
    static var leadingPadding: CGFloat { 16 }
    static var verticalPadding: CGFloat { 14 }

    let provider: ProviderKind
    let subtitle: String?
    private let hasTrailing: Bool
    private let trailing: Trailing

    init(
        provider: ProviderKind,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.provider = provider
        self.subtitle = subtitle
        self.hasTrailing = Trailing.self != EmptyView.self
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Self.iconSpacing) {
            ProviderIcon(provider: provider, size: Self.iconSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: provider.displayName)
                    .font(.ui(.title3, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                }
            }
            Spacer(minLength: hasTrailing ? 8 : 0)
            if hasTrailing {
                trailing
            }
        }
        .padding(.leading, Self.leadingPadding)
        .padding(.trailing, hasTrailing ? Chrome.rowControlTrailingPadding : Self.leadingPadding)
        .padding(.vertical, Self.verticalPadding)
    }
}

extension ProviderCardHeader where Trailing == EmptyView {
    init(provider: ProviderKind, subtitle: String? = nil) {
        self.init(provider: provider, subtitle: subtitle) {
            EmptyView()
        }
    }
}

enum RelativeTime {
    /// Dates older than a week by their formatted day: every sidebar row past that age
    /// asked ICU again on each evaluation of the list.
    @MainActor private static var days = RecentCache<Date, String>(limit: 256)

    @MainActor
    static func short(_ date: Date, now: Date = .now) -> String {
        let seconds = now.timeIntervalSince(date)
        switch seconds {
        case ..<60: return Chrome.localized("now")
        case ..<3_600: return String(format: Chrome.localized("%lldm"), Int(seconds / 60))
        case ..<86_400: return String(format: Chrome.localized("%lldh"), Int(seconds / 3_600))
        case ..<604_800: return String(format: Chrome.localized("%lldd"), Int(seconds / 86_400))
        default:
            if let day = days.value(for: date) { return day }
            let day = date.formatted(.dateTime.month(.abbreviated).day())
            days.insert(day, for: date)
            return day
        }
    }

    static func duration(_ interval: TimeInterval) -> String {
        AppFormatting.duration(seconds: max(0, Int(interval.rounded())), allowed: [.seconds, .minutes, .hours])
    }
}

struct DiffStatLabel: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        HStack(spacing: 4) {
            Text("+\(additions)").foregroundStyle(Chrome.success)
            Text("−\(deletions)").foregroundStyle(Chrome.danger)
        }
        .font(.ui(.caption).monospacedDigit())
    }
}

/// A compact, borderless control used inside glass surfaces, where nested glass would muddy the material.
struct ChipButtonStyle: ButtonStyle {
    var isActive = false
    /// A lone glyph: a round chip the size of the composer's other icon buttons, where
    /// the text chip's padding would stretch it into an oval.
    var isIcon = false

    func makeBody(configuration: Configuration) -> some View {
        ChipBody(configuration: configuration, isActive: isActive, isIcon: isIcon)
    }

    private struct ChipBody: View {
        let configuration: Configuration
        let isActive: Bool
        let isIcon: Bool
        @State private var isHovering = false

        var body: some View {
            label
                .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .background {
                    Capsule().fill(fill)
                }
                .contentShape(.capsule)
                .onHover { isHovering = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovering)
        }

        private var fill: AnyShapeStyle {
            if isActive { return AnyShapeStyle(.tint.opacity(configuration.isPressed ? 0.26 : 0.16)) }
            if configuration.isPressed { return AnyShapeStyle(.primary.opacity(0.12)) }
            return AnyShapeStyle(.primary.opacity(isHovering ? 0.07 : 0))
        }

        @ViewBuilder private var label: some View {
            if isIcon {
                configuration.label
                    .frame(width: Chrome.capsuleContentHeight, height: Chrome.capsuleContentHeight)
            } else {
                configuration.label
                    .font(.ui(.callout))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
            }
        }
    }
}

extension ButtonStyle where Self == ChipButtonStyle {
    static var chip: ChipButtonStyle { ChipButtonStyle() }

    static func chip(active: Bool) -> ChipButtonStyle {
        ChipButtonStyle(isActive: active)
    }

    static func iconChip(active: Bool) -> ChipButtonStyle {
        ChipButtonStyle(isActive: active, isIcon: true)
    }
}

enum Workspace {
    struct Editor: Identifiable {
        var id: String { bundleID }
        var name: String
        var bundleID: String
    }

    static let editors = [
        Editor(name: "Visual Studio Code", bundleID: "com.microsoft.VSCode"),
        Editor(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92"),
        Editor(name: "Zed", bundleID: "dev.zed.Zed"),
        Editor(name: "Xcode", bundleID: "com.apple.dt.Xcode"),
        Editor(name: "Terminal", bundleID: "com.apple.Terminal"),
        Editor(name: "Ghostty", bundleID: "com.mitchellh.ghostty"),
        Editor(name: "iTerm", bundleID: "com.googlecode.iterm2"),
    ]

    /// Non-secret provider routing/config variables safe to export into a temporary Terminal `.command` script.
    private static let terminalExportedEnvironmentKeys: [String] = [
        "MINIMAX_DATA_DIR",
        "MAVIS_DATA_DIR",
        "MAVIS_REGION",
        "MAVIS_BUILD_ENV",
        "CODEX_HOME",
        "CLAUDE_CONFIG_DIR",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR",
        "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST",
        "DSH_HOME",
        "KIMI_CODE_HOME",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "GROK_HOME",
        "PI_CODING_AGENT_DIR",
        "GH_DATA_DIR",
    ]

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Opens Terminal with the command already running, so an interactive CLI login gets a real shell.
    @discardableResult
    static func openTerminal(
        running command: String,
        executable: URL? = nil,
        arguments: [String]? = nil,
        environment: [String: String] = [:],
        scriptTag: String? = nil,
        completionMarker: URL? = nil
    ) -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tivano-login", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Unique file when tracking completion so concurrent launches never overwrite a running script.
        let tokenSource = scriptTag ?? command.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let token = tokenSource.filter { $0.isLetter || $0.isNumber }
        let scriptName: String
        if completionMarker != nil {
            let prefix = token.isEmpty ? "login" : "login-\(token)"
            scriptName = "\(prefix)-\(UUID().uuidString).command"
        } else {
            scriptName = token.isEmpty ? "login.command" : "login-\(token).command"
        }
        let script = directory.appendingPathComponent(scriptName)

        var lines = ["#!/bin/zsh -l"]
        if let completionMarker {
            let trapBody = "touch \(shellQuote(completionMarker.path)); rm -f \(shellQuote(script.path))"
            lines.append("trap \(shellQuote(trapBody)) EXIT")
        }
        var pathParts: [String] = []
        if let execDir = executable?.deletingLastPathComponent().path, !execDir.isEmpty {
            pathParts.append(execDir)
        }
        if let envPath = environment["PATH"], !envPath.isEmpty {
            for entry in envPath.split(separator: ":").map(String.init) where !entry.isEmpty && !pathParts.contains(entry) {
                pathParts.append(entry)
            }
        }
        if !pathParts.isEmpty {
            lines.append("export PATH=\(shellQuote(pathParts.joined(separator: ":"))):\"$PATH\"")
        }
        for key in terminalExportedEnvironmentKeys {
            if let value = environment[key], !value.isEmpty {
                lines.append("export \(key)=\(shellQuote(value))")
            }
        }
        let invocation: String
        if let executable {
            let args = arguments ?? Array(command.split(whereSeparator: \.isWhitespace).dropFirst().map(String.init))
            invocation = ([executable.path] + args).map(shellQuote).joined(separator: " ")
        } else {
            invocation = command
        }
        lines.append(invocation)
        let contents = lines.joined(separator: "\n") + "\n"
        do {
            try contents.write(to: script, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return NSWorkspace.shared.open(script)
    }

    static func open(_ path: String, with editor: Editor) {
        guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.bundleID) else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Icons by bundle id. Each is a Launch Services lookup plus an icon read, and the "Open in"
    /// menu asks for every editor's whenever the chat's chrome is rebuilt.
    @MainActor private static var icons: [String: NSImage] = [:]

    @MainActor
    static func icon(for editor: Editor) -> NSImage? {
        if let cached = icons[editor.bundleID] { return cached }
        guard let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.bundleID) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: application.path)
        image.size = NSSize(width: 16, height: 16)
        icons[editor.bundleID] = image
        return image
    }

    static func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
