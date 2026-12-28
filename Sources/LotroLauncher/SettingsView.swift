import AppKit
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
                    if model.accounts.count > 1 { Text("Turning this off deletes all saved passwords.") } else { Text("Turning this off deletes the saved password.") }
                }
            }
            Section {
                Toggle("Log in to the last world after signing in", isOn: $settings.playsAfterSignIn)
                Toggle("Tell me when my world is back", isOn: Binding { settings.tellsWhenBack } set: { model.setTellsWhenBack($0) })
                Toggle("Ask before installing updates", isOn: $settings.askBeforeUpdating)
                Toggle("Keep launcher open while playing", isOn: $settings.keepOpen)
            }
            Section {
                Picker(selection: Binding { model.chosenLanguage } set: { choose($0, model) }) {
                    ForEach(GameLanguage.allCases, id: \.self) { Text($0.ownName).tag($0) }
                } label: {
                    Text("Game language")
                    if model.isBullroarer { Text("Bullroarer is always in English.") } else { Text("The news uses it too. The launcher's own language is set in System Settings.") }
                }
                .disabled(!model.canChangeLanguage)
            }
            Section {
                Picker("Game client", selection: $settings.client) {
                    Text("64-bit").tag(GameRunner.Client.x64)
                    Text("32-bit").tag(GameRunner.Client.x86)
                }
                Toggle("Load game logic ahead of time", isOn: $settings.preCache)
                Toggle("Reset display settings on next launch", isOn: $settings.resetDisplayOnce)
                LabeledContent("Repair program files") {
                    Button("Repair…") {
                        guard ask("Check and repair the program files?", "LOTRO's patcher replaces those that are missing or wrong. To check sounds, maps and other game data, choose Check Game Files… in the Game menu.", confirm: "Repair", cancel: "Cancel") else { return }
                        Task { await model.repair() }
                    }
                    .disabled(!model.phase.isSettled || model.isBullroarer)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor private func choose(_ language: GameLanguage, _ model: LauncherModel) {
    Task {
        do {
            guard let plan = try await model.planLanguage(language) else { return }
            // With everything here already, there's nothing to ask. The old language stays too.
            var keepsOld = true
            if plan.downloadSize > 0 {
                let question = languageQuestion(plan)
                guard question.runModal() == .alertFirstButtonReturn else { return }
                keepsOld = question.suppressionButton?.state == .on
            }
            showMainWindow()
            await model.changeLanguage(plan, keepsOld: keepsOld)
        } catch {
            let alert = NSAlert()
            alert.messageText = Message("The language couldn't be changed").shown
            alert.informativeText = LauncherModel.message(for: error).shown
            alert.runModal()
        }
    }
}

@MainActor func languageQuestion(_ plan: LanguagePlan) -> NSAlert {
    let alert = NSAlert(), (old, new) = (plan.from, plan.to)
    alert.messageText = Message("Download \(new) (\(bytes: plan.downloadSize))?").shown
    alert.informativeText = Message("The game stays in \(old) until \(new) is ready. \(old) is then removed, unless you keep it. It can take up to a week to get that space back, because the launcher keeps a backup of the game.").shown
    alert.addButton(withTitle: Message("Download").shown)
    alert.addButton(withTitle: Message("Cancel").shown).keyEquivalent = "\u{1b}"
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = Message("Keep \(old) too").shown
    return alert
}
