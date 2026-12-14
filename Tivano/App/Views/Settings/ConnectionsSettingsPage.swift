import SwiftUI

/// MCP servers, local control, remote MCP and code hosts in one place.
struct ConnectionsSettingsPage: View {
    @Environment(AppModel.self) private var model
    @State private var isCLIExpanded = false
    @State private var isMCPExpanded = false

    var query = ""

    private var trimmedQuery: String { query.trimmed }

    private var cliStatus: ControlStatus {
        guard model.localControl.listening else { return .error }
        return model.settings.isExternalControlEnabled ? .on : .off
    }

    private var mcpStatus: ControlStatus {
        guard model.settings.isRemoteMCPEnabled else { return .off }
        return model.remoteMCP.listening ? .listening : .error
    }

    private func shows(_ keys: [String]) -> Bool {
        guard !trimmedQuery.isEmpty else { return true }
        return keys.contains { key in
            [key, Chrome.localized(key)].contains {
                $0.localizedCaseInsensitiveContains(trimmedQuery)
            }
        }
    }

    var body: some View {
        MCPSettingsPage(query: query)

        let showsCLI = shows(["Tivano CLI", "Local control", "CLI", "tivano"])
        let showsRemoteMCP = shows(["Tivano MCP", "Remote MCP", "MCP"])
        if showsCLI || showsRemoteMCP {
            ChromeSection(title: "Control Tivano") {
                if showsCLI {
                    TivanoControlCard(
                        symbol: "terminal",
                        title: "Tivano CLI",
                        subtitle: "Control this edition of Tivano from the terminal or local scripts.",
                        status: cliStatus,
                        isSearching: !trimmedQuery.isEmpty,
                        isExpanded: $isCLIExpanded
                    ) {
                        LocalControlSettingsRows()
                        ChromeRowDivider()
                        CLIInstallationSettingsRows()
                    }
                }
                if showsRemoteMCP {
                    TivanoControlCard(
                        symbol: "antenna.radiowaves.left.and.right",
                        title: "Tivano MCP",
                        subtitle: "Let cloud agents control this edition of Tivano over MCP.",
                        status: mcpStatus,
                        isSearching: !trimmedQuery.isEmpty,
                        isExpanded: $isMCPExpanded
                    ) {
                        RemoteMCPSettingsRows()
                    }
                }
            }
        }

        if shows(["Code hosts", "GitHub", "Cursor Origin", "Origin CLI", "GitLab", "Gitea", "Forgejo", "Pull requests"]) {
            CodeHostsSection()
        }
    }
}

private enum ControlStatus: String {
    case on = "On"
    case off = "Off"
    case listening = "Listening"
    case error = "Error"
}

private struct TivanoControlCard<Rows: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    let status: ControlStatus
    let isSearching: Bool
    @Binding var isExpanded: Bool
    @ViewBuilder var rows: Rows

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let expanded = isSearching || isExpanded
        let tint = status == .on || status == .listening ? Chrome.accent : Chrome.secondaryText
        ChromeCard {
            Button {
                withAnimation(reduceMotion ? nil : Chrome.panelSlide) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.ui(.body, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 28, height: 28)
                        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: Chrome.localized(title))
                            .font(.ui(.body, weight: .semibold))
                            .foregroundStyle(Chrome.primaryText)
                        Text(verbatim: Chrome.localized(subtitle))
                            .font(.ui(.subheadline))
                            .foregroundStyle(Chrome.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: Chrome.localized(status.rawValue))
                        .font(.ui(.subheadline))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.ui(.caption, weight: .semibold))
                        .foregroundStyle(Chrome.secondaryText)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.leading, 16)
                .padding(.trailing, Chrome.rowControlTrailingPadding)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSearching)
            .accessibilityValue(Text(verbatim: Chrome.localized(expanded ? "Expanded" : "Collapsed")))

            ChromeReveal(isExpanded: expanded) {
                VStack(spacing: 0) {
                    ChromeRowDivider()
                    rows
                }
            }
            .clipped()
        }
    }
}
