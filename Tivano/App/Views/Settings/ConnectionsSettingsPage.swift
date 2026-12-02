import SwiftUI

/// MCP servers, local control, remote MCP and code hosts in one place.
struct ConnectionsSettingsPage: View {
    var query = ""

    private var trimmedQuery: String { query.trimmed }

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

        if shows(["Local control", "CLI", "tivano"]) {
            ChromeSection(title: "Local control") {
                ChromeCard { LocalControlSettingsRows() }
                CLIInstallationSettings()
            }
        }

        if shows(["Remote MCP", "MCP"]) {
            ChromeSection(title: "Remote MCP") {
                ChromeCard { RemoteMCPSettingsRows() }
            }
        }

        if shows(["Code hosts", "GitHub", "Cursor Origin", "Origin CLI", "GitLab", "Gitea", "Forgejo", "Pull requests"]) {
            CodeHostsSection()
        }
    }
}
