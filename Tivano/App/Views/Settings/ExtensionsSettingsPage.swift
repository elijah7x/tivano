import SwiftUI

/// Optional settings pages kept off by default so the Settings sidebar stays focused.
struct ExtensionsSettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings

        ExtensionsLeadCard()

        ChromeSection(title: "Extensions") {
            ChromeCard {
                ChromeRow(
                    title: "Connections",
                    detail: "MCP servers, Tivano CLI, Tivano MCP, and code hosts such as GitHub, GitLab, and Gitea."
                ) {
                    HStack(spacing: 10) {
                        if settings.extensionsConnectionsEnabled {
                            Button("Open") {
                                SettingsNavigation.shared.page = .connections
                            }
                            .chromePillButton()
                        }
                        SettingsSwitch(isOn: $settings.extensionsConnectionsEnabled)
                            .accessibilityLabel(Text("Connections"))
                    }
                }
                ChromeRowDivider()
                ChromeRow(
                    title: "Token usage",
                    detail: "Daily token consumption, cost breakdowns, and provider statistics."
                ) {
                    HStack(spacing: 10) {
                        if settings.extensionsTokenUsageEnabled {
                            Button("Open") {
                                SettingsNavigation.shared.page = .tokenUsage
                            }
                            .chromePillButton()
                        }
                        SettingsSwitch(isOn: $settings.extensionsTokenUsageEnabled)
                            .accessibilityLabel(Text("Token usage"))
                    }
                }
            }
        }
    }
}

private struct ExtensionsLeadCard: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "puzzlepiece.extension.fill")
                .font(.ui(.body))
                .foregroundStyle(Chrome.accent)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Keep Settings focused, expand when you need more")
                    .font(.ui(.body, weight: .semibold))
                    .foregroundStyle(Chrome.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Optional capabilities stay off by default so the sidebar stays clean. Turn on any extension here to add its page to Settings; turning it off hides the page without deleting your data.")
                    .font(.ui(.callout))
                    .foregroundStyle(Chrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Chrome.primaryText.opacity(0.05))
        )
    }
}
