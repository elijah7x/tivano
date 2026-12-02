import AppKit
import SwiftUI

/// Unified Code Hosts settings section (GitHub, Cursor Origin, GitLab, Gitea) in one card,
/// with inline sign-in/sign-out panels and an uninstalled hosts strip at the bottom.
struct CodeHostsSection: View {
    private var registry: CodeHostRegistry { .shared }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hasLoaded = false
    @State private var expandedHost: CodeHostID? = nil
    @State private var expandedMode: CodeHostInlineMode = .connect(switchingMethod: false)
    @State private var selectedMissingHost: CodeHostID? = nil
    @State private var renderedMissingHost: CodeHostID? = nil

    private var visibleHosts: [CodeHostID] {
        CodeHostID.allCases.filter { registry.isVisibleAsRow($0) }
    }

    private var missingHosts: [CodeHostID] {
        CodeHostID.allCases.filter { !registry.isVisibleAsRow($0) }
    }

    var body: some View {
        let visible = visibleHosts
        let missing = missingHosts
        let activeMissingHost = selectedMissingHost.flatMap { missing.contains($0) ? $0 : nil }
        let displayMissingHost = activeMissingHost ?? renderedMissingHost

        ChromeSection(title: "Code hosts", trailing: AnyView(refreshAllButton)) {
            ChromeCard {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, host in
                    if index > 0 { ChromeRowDivider() }
                    CodeHostRow(
                        host: host,
                        activeInlineMode: expandedHost == host ? expandedMode : nil,
                        onOpenInline: { mode in openInline(host, mode) },
                        onToggleInline: { mode in toggleInline(host, mode) },
                        onCloseInline: { closeInline(for: host) }
                    )
                }

                if !missing.isEmpty {
                    if !visible.isEmpty { ChromeRowDivider() }
                    HStack(spacing: 8) {
                        Text("Other supported hosts")
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        HStack(spacing: 7) {
                            ForEach(missing) { host in
                                MissingCodeHostChip(
                                    host: host,
                                    isSelected: activeMissingHost == host
                                ) {
                                    toggleMissingHost(host)
                                }
                            }
                        }
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, Chrome.rowControlTrailingPadding)
                    .padding(.vertical, 11)

                    ChromeReveal(isExpanded: activeMissingHost != nil) {
                        if let host = displayMissingHost {
                            MissingCodeHostInstallPanel(host: host) {
                                closeMissingHost()
                            }
                        }
                    }
                    .clipped()
                }
            }

            Text("Pull requests and merges automatically use the host matching each repository's remote.")
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            registry.loadIfNeeded()
            hasLoaded = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard hasLoaded else { return }
            registry.refreshAll()
        }
        .onChange(of: missing) { _, currentMissing in
            if let selected = selectedMissingHost, !currentMissing.contains(selected) {
                animateChange { selectedMissingHost = nil }
            }
        }
    }

    private var refreshAllButton: some View {
        CodeHostIconButton(
            symbol: "arrow.clockwise",
            help: "Refresh all code hosts",
            size: 24,
            isEnabled: !registry.isRefreshingAll
        ) {
            registry.refreshAll()
        }
    }

    private func openInline(_ host: CodeHostID, _ mode: CodeHostInlineMode) {
        animateChange {
            selectedMissingHost = nil
            expandedHost = host
            expandedMode = mode
        }
    }

    private func toggleInline(_ host: CodeHostID, _ mode: CodeHostInlineMode) {
        animateChange {
            if expandedHost == host && expandedMode == mode {
                expandedHost = nil
            } else {
                selectedMissingHost = nil
                expandedHost = host
                expandedMode = mode
            }
        }
    }

    private func closeInline(for host: CodeHostID) {
        guard expandedHost == host else { return }
        animateChange {
            expandedHost = nil
        }
    }

    private func toggleMissingHost(_ host: CodeHostID) {
        if selectedMissingHost == host {
            animateChange { selectedMissingHost = nil }
        } else {
            renderedMissingHost = host
            animateChange {
                expandedHost = nil
                selectedMissingHost = host
            }
        }
    }

    private func closeMissingHost() {
        animateChange {
            selectedMissingHost = nil
        }
    }

    private func animateChange(_ body: () -> Void) {
        if reduceMotion {
            body()
        } else {
            withAnimation(Chrome.panelSlide, body)
        }
    }
}

private enum CodeHostInlineMode: Equatable {
    case connect(switchingMethod: Bool)
    case confirmSignOut
}

// MARK: - Host row

private struct CodeHostRow: View {
    let host: CodeHostID
    let activeInlineMode: CodeHostInlineMode?
    let onOpenInline: (CodeHostInlineMode) -> Void
    let onToggleInline: (CodeHostInlineMode) -> Void
    let onCloseInline: () -> Void

    private var registry: CodeHostRegistry { .shared }
    private var github: GitHubConnection { .shared }

    @State private var showMenu = false
    @State private var renderedInlineMode: CodeHostInlineMode? = nil
    @State private var customHost = ""

    private var cliStatus: CodeHostCLIStatus {
        registry.status(for: host)
    }

    private var isCLIHostSignedIn: Bool {
        if case .signedIn = cliStatus { return true }
        return false
    }

    private var isCheckingOrBusy: Bool {
        if registry.isBusy(host) { return true }
        if host == .github {
            switch github.phase {
            case .checking, .connecting, .awaitingBrowser:
                return true
            case .disconnected, .connected:
                return false
            }
        }
        if case .checking = cliStatus { return true }
        return false
    }

    private var statusDotColor: Color? {
        if host == .github {
            return github.phase == .disconnected ? Chrome.warning : nil
        }
        switch cliStatus {
        case .signedOut: return Chrome.warning
        case .expired: return Chrome.danger
        case .checking, .signedIn, .missing: return nil
        }
    }

    var body: some View {
        let displayMode = activeInlineMode ?? renderedInlineMode

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Chrome.overlay(0.05))
                    .frame(width: 30, height: 30)
                    .overlay {
                        Image(host.iconAssetName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 17, height: 17)
                            .foregroundStyle(Chrome.primaryText)
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: host.displayName)
                            .font(.ui(.body, weight: .semibold))
                            .foregroundStyle(Chrome.primaryText)
                        if let dotColor = statusDotColor {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                    }
                    subtitleView
                }

                Spacer(minLength: 12)

                trailingControl
            }
            .padding(.leading, 16)
            .padding(.trailing, Chrome.rowControlTrailingPadding)
            .padding(.vertical, 11)

            feedbackBanner

            ChromeReveal(isExpanded: activeInlineMode != nil) {
                if let mode = displayMode {
                    inlinePanel(for: mode)
                }
            }
            .clipped()
        }
        .onChange(of: activeInlineMode) { _, mode in
            if let mode {
                renderedInlineMode = mode
                prepareCustomHostIfNeeded(for: mode)
            } else {
                customHost = ""
            }
        }
        .onChange(of: github.phase) { previous, current in
            guard host == .github, case .connect(let switchingMethod) = activeInlineMode else { return }
            if current == .connected {
                let finishedNewSignIn = previous == .connecting || isAwaitingBrowser(previous)
                if !switchingMethod || finishedNewSignIn {
                    onCloseInline()
                }
            }
        }
        .onChange(of: isCLIHostSignedIn) { wasSignedIn, nowSignedIn in
            guard host != .github, !wasSignedIn, nowSignedIn else { return }
            if case .connect(let switchingMethod) = activeInlineMode, !switchingMethod {
                onCloseInline()
            }
        }
    }

    // MARK: Subtitle

    @ViewBuilder
    private var subtitleView: some View {
        if host == .github {
            switch github.phase {
            case .connected:
                HStack(spacing: 6) {
                    if let avatarURL = github.user?.avatarURL {
                        AsyncImage(url: avatarURL) { phase in
                            if case .success(let image) = phase {
                                image
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 15, height: 15)
                                    .clipShape(Circle())
                            }
                        }
                    }
                    Text(verbatim: githubConnectedSubtitle)
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            case .checking:
                Text(verbatim: Chrome.localized("Checking…"))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            case .connecting:
                Text(verbatim: Chrome.localized("Connecting…"))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            case .awaitingBrowser:
                Text(verbatim: Chrome.localized("Waiting for GitHub…"))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
            case .disconnected:
                Text(verbatim: Chrome.localized(
                    github.cliIsSignedIn
                        ? "Not connected · GitHub CLI available"
                        : "Not connected"
                ))
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
            }
        } else {
            Text(verbatim: cliSubtitle)
                .font(.ui(.subheadline))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var githubConnectedSubtitle: String {
        if let login = github.user?.login, !login.isEmpty {
            switch github.source {
            case .githubCLI:
                return String(format: Chrome.localized("@%@ · GitHub CLI"), login)
            case .tivano:
                return String(format: Chrome.localized("@%@ · Keychain"), login)
            case nil:
                return "@\(login)"
            }
        }
        switch github.source {
        case .githubCLI:
            return Chrome.localized("Connected · GitHub CLI")
        case .tivano:
            return Chrome.localized("Connected · Keychain")
        case nil:
            return Chrome.localized("Connected")
        }
    }

    private var cliSubtitle: String {
        switch cliStatus {
        case .checking:
            return Chrome.localized("Checking…")
        case .signedIn(let acc):
            let accountText = acc.account?.trimmed ?? ""
            let hostText = host.supportsCustomHost ? (acc.host?.trimmed ?? "") : ""
            switch (!accountText.isEmpty, !hostText.isEmpty) {
            case (true, true):
                return "\(accountText) · \(hostText) · \(host.cliDisplayName)"
            case (true, false):
                return "\(accountText) · \(host.cliDisplayName)"
            case (false, true):
                return String(format: Chrome.localized("Signed in · %@ · %@"), hostText, host.cliDisplayName)
            case (false, false):
                return String(format: Chrome.localized("Signed in · %@"), host.cliDisplayName)
            }
        case .signedOut:
            return String(format: Chrome.localized("Not signed in · %@ installed"), host.cliDisplayName)
        case .expired:
            return Chrome.localized("Credentials expired · Sign in again")
        case .missing:
            return Chrome.localized("Not installed")
        }
    }

    // MARK: Trailing control

    @ViewBuilder
    private var trailingControl: some View {
        if isCheckingOrBusy {
            ProgressView()
                .controlSize(.small)
        } else if host == .github {
            if github.isConnected {
                connectedMenuButton
            } else {
                Button(Chrome.localized("Connect")) {
                    onToggleInline(.connect(switchingMethod: false))
                }
                .chromePillButton()
            }
        } else {
            switch cliStatus {
            case .signedIn:
                connectedMenuButton
            case .signedOut:
                Button(Chrome.localized("Sign in")) {
                    onToggleInline(.connect(switchingMethod: false))
                }
                .chromePillButton()
            case .expired:
                Button("Sign in again") {
                    onToggleInline(.connect(switchingMethod: false))
                }
                .chromePillButton(.regular, prominent: true)
            case .checking:
                ProgressView()
                    .controlSize(.small)
            case .missing:
                EmptyView()
            }
        }
    }

    private var connectedMenuButton: some View {
        CodeHostIconButton(
            symbol: "ellipsis",
            help: "Host options",
            accessibilityLabel: String(format: Chrome.localized("%@ options"), host.displayName),
            size: 28,
            isActive: showMenu
        ) {
            showMenu.toggle()
        }
        .anchoredPopover(isPresented: $showMenu, arrowEdge: .bottom) {
            PopoverMenu(scrolls: false) {
                PopoverItem("Refresh status", symbol: "arrow.clockwise") {
                    registry.refresh(host)
                }
                PopoverItem(registry.webActionTitle(for: host), symbol: "safari", localizesTitle: false) {
                    NSWorkspace.shared.open(registry.webURL(for: host))
                }
                switch host {
                case .cursorOrigin:
                    PopoverItem("Configure Git credentials", symbol: "terminal") {
                        Task { await registry.setupOriginGit() }
                    }
                case .github:
                    PopoverItem("Change sign-in method…", symbol: "key") {
                        onOpenInline(.connect(switchingMethod: true))
                    }
                case .gitlab, .gitea:
                    PopoverItem("Add or switch host…", symbol: "server.rack") {
                        onOpenInline(.connect(switchingMethod: true))
                    }
                }
                PopoverDivider()
                if host == .github {
                    PopoverItem(
                        github.source == .githubCLI ? "Disconnect from Tivano" : "Disconnect",
                        symbol: "xmark.circle",
                        isDestructive: true
                    ) {
                        github.disconnect()
                    }
                } else {
                    PopoverItem("Sign out…", symbol: "rectangle.portrait.and.arrow.right", isDestructive: true) {
                        onOpenInline(.confirmSignOut)
                    }
                }
            }
        }
    }

    // MARK: Feedback banner

    @ViewBuilder
    private var feedbackBanner: some View {
        if let error = registry.actionErrors[host], !error.isEmpty {
            CodeHostFeedbackBanner(message: error, isError: true) {
                registry.clearFeedback(for: host)
            }
        } else if let message = registry.actionMessages[host], !message.isEmpty {
            CodeHostFeedbackBanner(message: message, isError: false) {
                registry.clearFeedback(for: host)
            }
        } else if host == .github, activeInlineMode == nil, let error = github.errorMessage, !error.isEmpty {
            CodeHostFeedbackBanner(message: error, isError: true) {
                github.errorMessage = nil
            }
        }
    }

    // MARK: Inline panels

    @ViewBuilder
    private func inlinePanel(for mode: CodeHostInlineMode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch mode {
            case .connect(let switchingMethod):
                if host == .github {
                    githubConnectPanel(switchingMethod: switchingMethod)
                } else {
                    cliConnectPanel(switchingMethod: switchingMethod)
                }
            case .confirmSignOut:
                cliConfirmSignOutPanel
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Chrome.overlay(0.05))
        )
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.bottom, 12)
    }

    private func githubConnectPanel(switchingMethod: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(verbatim: Chrome.localized(switchingMethod ? "Change GitHub sign-in method" : "Connect GitHub"))
                    .font(.ui(.callout, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                Spacer(minLength: 8)
                Button("Close") {
                    onCloseInline()
                }
                .chromePillButton(.compact)
            }
            GitHubConnectView()
        }
    }

    private func cliConnectPanel(switchingMethod: Bool) -> some View {
        let trimmedCustomHost = host.supportsCustomHost ? customHost.trimmed : ""
        let hasInvalidCustomHost: Bool = {
            guard host.supportsCustomHost, !trimmedCustomHost.isEmpty else { return false }
            if host == .gitea {
                return CodeHostID.normalizedURL(from: trimmedCustomHost) == nil
            }
            return CodeHostID.normalizedHost(trimmedCustomHost) == nil
        }()
        let command = hasInvalidCustomHost ? nil : host.loginCommand(host: trimmedCustomHost.isEmpty ? nil : trimmedCustomHost)
        let expiredMessage: String? = {
            if case .expired(_, _, let message) = cliStatus {
                let trimmed = message.trimmed
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }()
        let titleText: String = {
            if switchingMethod {
                return String(format: Chrome.localized("Add or switch %@ host"), host.displayName)
            }
            if case .expired = cliStatus {
                return String(format: Chrome.localized("Sign in to %@ again"), host.displayName)
            }
            return String(format: Chrome.localized("Sign in to %@"), host.displayName)
        }()

        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: titleText)
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)

            if let expiredMessage {
                Text(verbatim: expiredMessage)
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: String(format: Chrome.localized("Run this command in Terminal to sign in with %@."), host.cliDisplayName))
                    .font(.ui(.subheadline))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if host.supportsCustomHost {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Host")
                        .font(.ui(.subheadline, weight: .medium))
                        .foregroundStyle(Chrome.secondaryText)
                    TextField(
                        String(format: Chrome.localized("%@ or self-hosted domain"), host.defaultHost),
                        text: $customHost
                    )
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Chrome.overlay(0.06),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    if hasInvalidCustomHost {
                        Text("Enter a valid hostname or URL.")
                            .font(.ui(.caption))
                            .foregroundStyle(Chrome.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let command {
                CodeHostCommandBox(command: command)
            }

            HStack(spacing: 8) {
                Button("Sign in in Terminal") {
                    if let command {
                        Workspace.openTerminal(running: command)
                    }
                }
                .chromePillButton(.regular, prominent: true)
                .disabled(command == nil)

                Button("Check again") {
                    registry.refresh(host)
                }
                .chromePillButton()
                .disabled(registry.isBusy(host))

                Spacer(minLength: 4)

                Button("Close") {
                    onCloseInline()
                }
                .chromePillButton()
            }
        }
    }

    private var cliConfirmSignOutPanel: some View {
        let preview = host.logoutCommandPreview(host: registry.account(for: host)?.host)

        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: String(format: Chrome.localized("Sign out of %@?"), host.displayName))
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)

            Text(verbatim: String(
                format: Chrome.localized("This runs %@ and clears your local %@ credentials outside Tivano as well."),
                preview,
                host.cliDisplayName
            ))
            .font(.ui(.subheadline))
            .foregroundStyle(Chrome.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Sign out", role: .destructive) {
                    Task {
                        await registry.signOutCLI(host)
                        if registry.actionErrors[host] == nil {
                            onCloseInline()
                        }
                    }
                }
                .chromePillButton()
                .disabled(registry.isBusy(host))

                Button("Cancel") {
                    onCloseInline()
                }
                .chromePillButton()
            }
        }
    }

    private func prepareCustomHostIfNeeded(for mode: CodeHostInlineMode) {
        guard host.supportsCustomHost, case .connect = mode, customHost.isEmpty else { return }
        if case .expired(_, let expiredHost?, _) = cliStatus {
            let trimmed = expiredHost.trimmed
            if !trimmed.isEmpty, trimmed != host.defaultHost {
                customHost = trimmed
            }
        }
    }

    private func isAwaitingBrowser(_ phase: GitHubConnection.Phase) -> Bool {
        if case .awaitingBrowser = phase { return true }
        return false
    }
}

// MARK: - Missing host chip & install panel

private struct MissingCodeHostChip: View {
    let host: CodeHostID
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(host.iconAssetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(Chrome.primaryText)
                Text(verbatim: host.displayName)
                    .font(.ui(.callout, weight: .medium))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Chrome.overlay(0.06), in: Capsule(style: .continuous))
            .overlay {
                if isSelected {
                    Capsule(style: .continuous)
                        .strokeBorder(Chrome.accent, lineWidth: 1.5)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.default)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct MissingCodeHostInstallPanel: View {
    let host: CodeHostID
    let onClose: () -> Void

    private var registry: CodeHostRegistry { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: String(format: Chrome.localized("Install %@"), host.cliDisplayName))
                .font(.ui(.callout, weight: .semibold))
                .foregroundStyle(Chrome.primaryText)

            Text(verbatim: String(
                format: Chrome.localized("The %@ command was not found on your PATH. Install it to sign in and open pull requests on %@."),
                host.cliTool,
                host.displayName
            ))
            .font(.ui(.subheadline))
            .foregroundStyle(Chrome.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            CodeHostCommandBox(command: host.installCommand)

            HStack(spacing: 8) {
                Button("Install guide") {
                    NSWorkspace.shared.open(host.installDocsURL)
                }
                .chromePillButton()

                Button("Check again") {
                    registry.refresh(host)
                }
                .chromePillButton()
                .disabled(registry.isBusy(host))

                Spacer(minLength: 4)

                Button("Close") {
                    onClose()
                }
                .chromePillButton()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Chrome.overlay(0.05))
        )
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.bottom, 12)
    }
}

// MARK: - Reusable pieces

private struct CodeHostCommandBox: View {
    let command: String

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(verbatim: command)
                .font(.ui(.subheadline, design: .monospaced))
                .foregroundStyle(Chrome.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(Chrome.localized(copied ? "Copied" : "Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
                resetTask?.cancel()
                resetTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            }
            .chromePillButton(.compact)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Chrome.overlay(0.05))
        )
        .onChange(of: command) { _, _ in
            copied = false
            resetTask?.cancel()
            resetTask = nil
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}

private struct CodeHostFeedbackBanner: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: message)
                .font(.ui(.subheadline))
                .foregroundStyle(isError ? Chrome.danger : Chrome.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.ui(.caption, weight: .semibold))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerStyle(.default)
            .accessibilityLabel(Text(verbatim: Chrome.localized("Dismiss")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Chrome.overlay(0.04))
        )
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.bottom, 10)
    }
}

private struct CodeHostIconButton: View {
    let symbol: String
    let help: String
    var accessibilityLabel: String? = nil
    var size: CGFloat = 24
    var isActive = false
    var isEnabled = true
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.ui(.subheadline, weight: .medium))
                .foregroundStyle(isHovering || isActive ? Chrome.primaryText : Chrome.secondaryText)
                .frame(width: size, height: size)
                .background {
                    if isHovering || isActive {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Chrome.overlay(isActive ? 0.1 : 0.06))
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .help(Text(verbatim: Chrome.localized(help)))
        .accessibilityLabel(Text(verbatim: accessibilityLabel ?? Chrome.localized(help)))
        .onHover { hovering in
            guard isHovering != hovering else { return }
            withAnimation(Chrome.hover) { isHovering = hovering }
        }
        .pointerStyle(.default)
    }
}
