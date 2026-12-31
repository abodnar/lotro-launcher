import AppKit
import LotroKit
import SwiftUI

@main struct LauncherApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("LOTRO", id: "main") { MainView(model: delegate.model) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .commands { LauncherCommands(model: delegate.model) }
        Settings { SettingsView(model: delegate.model, settings: delegate.model.settings) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: LauncherModel = {
        let settings = LauncherSettings()
        return LauncherModel(services: LauncherServices.live, locate: { () throws(LocateError) in try locateGame(settings) },
                             credentials: EnclaveCredentialStore.live, settings: settings, log: .live, quit: { NSApp.terminate(nil) })
    }()
    private var speaker: StatusSpeaker?
    private var saying: Task<Void, Never>?
    /// Runs while quitting waits for a check to finish.
    private var quitTimer: Task<Void, Never>?
    private static let longestQuietWait = Duration.seconds(20)

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.isAsking = { NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil } }
        speaker = StatusSpeaker(model: model) { [weak self] announcement in
            self?.saying?.cancel()
            self?.saying = Task { await announcement.post() }
        }
        // Not tied to the window, so closing it can't cut anything short.
        Task { await model.open() }
        Task { await model.watchWorlds() }
        Task { await model.watchBullroarer() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await model.becameActive() }
        Task { await model.lookAtBullroarer(ifOlderThan: 60) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// The patcher must never be cut short. A check takes seconds, so it finishes out of sight. An update, or a slow check, asks first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.isBullroarer, model.phase == .playing {
            showMainWindow()
            return ask("Bullroarer is still running.", "Your normal game settings can only be put back when it's done. If you quit now, the launcher will do that the next time you open it. Until then, don't start LOTRO any other way.",
                       confirm: "Stay Open", cancel: "Quit Anyway") ? .terminateCancel : .terminateNow
        }
        guard model.phase.usesGameFiles else { return .terminateNow }
        if case .updating = model.phase {
            // Quitting may have been asked for by closing the window.
            showMainWindow()
            return confirmQuitting() ? .terminateNow : .terminateCancel
        }
        model.isQuitting = true
        // A sheet goes with its window. Hidden by itself, it would never be answered.
        sender.windows.filter { $0.isVisible && $0.sheetParent == nil }.forEach { $0.orderOut(nil) }
        model.onPhaseChange = { [weak self] phase in
            if case .updating = phase { self?.finishWaiting(asking: true) } else if !phase.usesGameFiles { self?.finishWaiting(asking: false) }
        }
        quitTimer = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.longestQuietWait)) != nil else { return }
            self?.finishWaiting(asking: true)
        }
        return .terminateLater
    }

    private func finishWaiting(asking: Bool) {
        guard let quitTimer else { return }
        quitTimer.cancel()
        self.quitTimer = nil
        model.onPhaseChange = nil
        if asking { showMainWindow() }
        let quits = !asking || confirmQuitting()
        model.isQuitting = quits
        NSApp.reply(toApplicationShouldTerminate: quits)
    }

    private func confirmQuitting() -> Bool {
        !ask(model.isBullroarer ? "Bullroarer is still being updated." : "LOTRO is still being updated.",
             model.isBullroarer ? "Quitting now can damage its files, and then you'd have to download them again. Your normal game isn't affected." : "Quitting now can leave the game damaged. The backup made before this update is kept.",
             confirm: "Keep Updating", cancel: "Quit Anyway")
    }
}

@MainActor func showMainWindow() {
    let window = mainWindow()
    window?.deminiaturize(nil)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate()
}

struct LauncherCommands: Commands {
    let model: LauncherModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates") { Task { await model.checkForUpdates() } }.disabled(!model.phase.isSettled)
        }
        CommandGroup(replacing: .newItem) {}
        CommandMenu("Game") {
            Button("Check Game Files…") { Task { await model.checkFiles() } }.disabled(!model.canCheckFiles)
            Button("Restore Backup…") { restoreBackup(model) }.disabled(!model.hasBackup || !model.phase.isSettled)
            // Only while there's something to delete, which most people never have.
            if model.bullroarer.hasFiles { Button("Delete Bullroarer's Files…") { deleteBullroarer(model) }.disabled(!model.canDeleteBullroarer) }
            Button("Open Official Launcher") { Task { await model.openOfficialLauncher() } }.disabled(!model.phase.isSettled || model.isBullroarer)
            Divider()
            SignOutButton(model: model)
        }
        CommandGroup(replacing: .help) {
            link("LOTRO Community", model.links.community)
            link("LOTRO Account", model.links.account)
            link("LOTRO Support", model.links.support)
            Divider()
            Button("Save Diagnostic Report…") { saveReport(model) }
        }
    }

    private func link(_ title: LocalizedStringKey, _ url: URL?) -> some View {
        Button(title) { if let url { NSWorkspace.shared.open(url) } }.disabled(url == nil)
    }
}

// MARK: Dialogs

/// Returns whether the first, default button was chosen.
@MainActor func ask(_ question: Message, _ detail: Message, confirm: Message, cancel: Message) -> Bool {
    let alert = NSAlert()
    alert.messageText = question.shown
    alert.informativeText = detail.shown
    alert.addButton(withTitle: confirm.shown)
    let second = alert.addButton(withTitle: cancel.shown)
    if cancel == "Cancel" { second.keyEquivalent = "\u{1b}" }
    return alert.runModal() == .alertFirstButtonReturn
}

@MainActor func restoreBackup(_ model: LauncherModel) {
    guard ask("Restore the game from before its last update?",
              "This replaces the current game files. You'll need to update again before you can play.", confirm: "Restore", cancel: "Cancel") else { return }
    Task { await model.restoreBackup() }
}

@MainActor func deleteBullroarer(_ model: LauncherModel) {
    if deletionQuestion(model.bullroarerSize()).runModal() == .alertFirstButtonReturn { delete(model) }
}

@MainActor func deletionQuestion(_ size: Int) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = Message("Delete Bullroarer's files (\(bytes: size))?").shown
    alert.informativeText = Message("Your normal game isn't affected. To play on Bullroarer again, you'd have to download them again.").shown
    alert.addButton(withTitle: Message("Delete").shown)
    alert.addButton(withTitle: Message("Cancel").shown).keyEquivalent = "\u{1b}"
    return alert
}

/// Asked once after the server has closed.
@MainActor func offerBullroarerDeletion(_ model: LauncherModel) {
    // It may have changed since.
    guard model.offersBullroarerDeletion else { return }
    let isDeleted = run(closedQuestion(model.bullroarerSize())) == .alertSecondButtonReturn
    model.bullroarer.keepFiles()
    if isDeleted { delete(model) }
}

/// Shows what SSG marked as important, until it's been read.
/// It's a sheet, because a window of its own would stop everything else until someone clicks, such as watching for a world to come back.
@MainActor func showAlert(_ model: LauncherModel, in window: @MainActor () -> NSWindow? = mainWindow, pause: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
                          open: (URL) -> Void = { NSWorkspace.shared.open($0) }) async {
    while let item = model.alert {
        // Another question may be open, and the same key would answer both.
        guard let window = window(), window.isVisible, window.attachedSheet == nil, NSApp.modalWindow == nil else {
            guard (try? await pause()) != nil else { return }
            continue
        }
        let alert = alertWindow(item)
        let escape = pressFirstButton(of: alert)
        let answer = await alert.beginSheetModal(for: window)
        if let escape { NSEvent.removeMonitor(escape) }
        model.finish(item)
        if answer == .alertSecondButtonReturn { open(item.link) }
    }
}

@MainActor func mainWindow() -> NSWindow? { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true } }

@MainActor func alertWindow(_ item: NewsItem) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = Message("Alert from SSG: \(item.title)").shown
    alert.informativeText = item.summary.count > 600 ? item.summary.prefix(600) + "…" : item.summary
    alert.addButton(withTitle: Message("OK").shown)
    alert.addButton(withTitle: Message("Read More").shown)
    // Quitting is fine without an answer. The alert comes back next time.
    alert.window.preventsApplicationTerminationWhenModal = false
    return alert
}

/// It comes by itself, perhaps while someone is typing. So Return and Esc both keep the files.
@MainActor func closedQuestion(_ size: Int) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = Message("Bullroarer has closed. Delete its files (\(bytes: size))?").shown
    alert.informativeText = Message("They'll most likely be out of date when it opens again. Your normal game isn't affected.").shown
    alert.addButton(withTitle: Message("Keep").shown)
    alert.addButton(withTitle: Message("Delete").shown).hasDestructiveAction = true
    return alert
}

/// Esc chooses the first button here, as Return does. A button can have only one key.
@MainActor func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
    let escape = pressFirstButton(of: alert)
    defer { if let escape { NSEvent.removeMonitor(escape) } }
    return alert.runModal()
}

/// For as long as the result isn't removed.
@MainActor private func pressFirstButton(of alert: NSAlert) -> Any? {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard event.keyCode == 53, event.window === alert.window else { return event }
        MainActor.assumeIsolated { alert.buttons.first?.performClick(nil) }
        return nil
    }
}

@MainActor private func delete(_ model: LauncherModel) {
    Task {
        do { try await model.deleteBullroarer() } catch {
            let alert = NSAlert()
            alert.messageText = Message("Bullroarer's files couldn't be deleted").shown
            alert.informativeText = LauncherModel.message(for: error).shown
            alert.runModal()
        }
    }
}

@MainActor func replaceFiles(_ model: LauncherModel) {
    Task {
        do {
            let choices = try await model.repairChoices()
            guard !choices.isEmpty else { return }
            let (question, menu) = replaceQuestion(choices)
            guard question.runModal() == .alertFirstButtonReturn else { return }
            await model.replaceFiles(choices[menu.indexOfSelectedItem])
        } catch {
            let alert = NSAlert()
            alert.messageText = Message("The list of files couldn't be loaded").shown
            alert.informativeText = LauncherModel.message(for: error).shown
            alert.runModal()
        }
    }
}

@MainActor func replaceQuestion(_ choices: [RepairPlan]) -> (question: NSAlert, menu: NSPopUpButton) {
    let alert = NSAlert(), menu = NSPopUpButton()
    alert.messageText = Message("Which files should be replaced?").shown
    alert.informativeText = Message("The launcher will download new ones from SSG. It makes a backup before it replaces anything.").shown
    // Added one by one, because the menu drops names that are the same.
    for plan in choices {
        menu.menu?.addItem(NSMenuItem(title: Message("\(DataKind.names(plan.kinds)) (\(bytes: plan.downloadSize))").shown, action: nil, keyEquivalent: ""))
    }
    menu.selectItem(at: 0)
    menu.setAccessibilityLabel(alert.messageText)
    menu.sizeToFit()
    alert.accessoryView = menu
    alert.addButton(withTitle: Message("Replace").shown)
    alert.addButton(withTitle: Message("Cancel").shown).keyEquivalent = "\u{1b}"
    alert.window.initialFirstResponder = menu
    return (alert, menu)
}

@MainActor func saveReport(_ model: LauncherModel) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = Message("LOTRO Launcher Report.zip").shown
    panel.allowedContentTypes = [.zip]
    panel.message = Message("The report has the launcher's and patcher's logs, but no password or account name. It isn't sent anywhere.").shown
    guard panel.runModal() == .OK, let file = panel.url else { return }
    let install = try? locateGame(model.settings)
    Task {
        do {
            try await Task.detached { try saveDiagnosticReport(to: file, install: install) }.value
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = Message("The report couldn't be saved").shown
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

@MainActor func chooseLocation(for error: LocateError, _ model: LauncherModel) {
    let panel = NSOpenPanel(), isApp = error == .crossOverMissing
    panel.canChooseFiles = isApp
    panel.canChooseDirectories = !isApp
    if isApp { panel.allowedContentTypes = [.application] }
    panel.message = (isApp ? "Choose CrossOver." : "Choose the CrossOver bottle that has LOTRO in it." as Message).shown
    panel.prompt = Message("Choose").shown
    panel.directoryURL = isApp ? .applicationDirectory : .applicationSupportDirectory.appending(path: "CrossOver/Bottles")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if isApp { model.settings.crossOverPath = url.path } else { model.settings.bottlesPath = url.path }
    Task { await model.open() }
}
