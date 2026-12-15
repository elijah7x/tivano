import SwiftUI

struct FloatingOrbSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        ChromeSection(title: "Floating chat orb") {
            ChromeCard {
                ChromeRow(
                    title: "Show over other apps",
                    detail: "A small orb waits above other apps so you can pick up a chat in a click. It steps aside whenever Tivano is in front."
                ) {
                    SettingsSwitch(isOn: $settings.floatingChatOrbEnabled)
                        .accessibilityLabel(Text("Show over other apps"))
                }
            }
        }
        .focusEffectDisabled()
    }
}
