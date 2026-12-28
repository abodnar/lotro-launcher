import LotroKit
import SwiftUI

struct SettingsView: View {
    let model: LauncherModel
    @Bindable var settings: LauncherSettings

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding { settings.useTouchID } set: { model.setUseTouchID($0) }) {
                    Text("Sign in with Touch ID")
                    Text("Turning this off deletes the saved password.")
                }
            }
            Section {
                Toggle("Log in to the last world after signing in", isOn: $settings.playsAfterSignIn)
                Toggle("Tell me when my world is back", isOn: Binding { settings.tellsWhenBack } set: { model.setTellsWhenBack($0) })
                Toggle("Ask before installing updates", isOn: $settings.askBeforeUpdating)
                Toggle("Keep launcher open while playing", isOn: $settings.keepOpen)
            }
            Section {
                Picker("Game client", selection: $settings.client) {
                    Text("64-bit").tag(GameRunner.Client.x64)
                    Text("32-bit").tag(GameRunner.Client.x86)
                }
                Toggle("Load game logic ahead of time", isOn: $settings.preCache)
                Toggle("Reset display settings on next launch", isOn: $settings.resetDisplayOnce)
                LabeledContent("Repair game files") {
                    Button("Repair…") {
                        guard ask("Check and repair the game files?", "LOTRO's patcher replaces program files that are missing or wrong.", confirm: "Repair", cancel: "Cancel") else { return }
                        Task { await model.repair() }
                    }
                    .disabled(!model.phase.isSettled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
