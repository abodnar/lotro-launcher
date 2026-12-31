import LotroKit
import SwiftUI

/// The one place that says what's happening and offers the next step.
struct FooterView: View {
    let model: LauncherModel

    var body: some View {
        // These two stay as they are when the check ends, so nothing being typed or chosen is lost.
        if let prompt = model.signInPrompt {
            // For another account it's a new form, with nothing in it and the cursor placed again.
            SignInView(model: model, prompt: prompt).id(model.isAddingAccount)
        } else if model.offersPlay {
            ReadyView(model: model)
        } else {
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .missing(let error): message { action("Choose Location…") { chooseLocation(for: error, model) } }
        case .checking where model.early == .waiting:
            HStack {
                waiting
                Button("Cancel") { model.cancelEarlyPlay() }.controlSize(.large).keyboardShortcut(.cancelAction)
            }
        case .checking, .restoring, .signingIn, .starting, .busy: waiting
        case .updateAvailable: message { action("Update") { await model.acceptUpdate() } }
        case .updating(let progress) where progress.isStuck:
            message { Button("Stop and Try Again") { model.stopStuckUpdate() }.controlSize(.large) }
        case .updating(let progress): UpdateProgressView(title: model.status.words.title, progress: progress)
        case .updateFailed:
            message {
                if model.hasBackup { Button("Restore Backup…") { restoreBackup(model) }.controlSize(.large) }
                action("Try Again") { await model.retry() }
            }
        case .needsSignIn, .ready: EmptyView()
        case .chooseSubscription(let subscriptions): SubscriptionView(model: model, subscriptions: subscriptions)
        case .queued: message { Button("Cancel") { model.cancelQueue() }.controlSize(.large).keyboardShortcut(.cancelAction) }
        case .playing: message {}
        case .downloadingLanguage(let language, let done, let total):
            HStack(spacing: 16) {
                DownloadProgressView(title: "Downloading \(language)", done: done, total: total)
                Button("Cancel") { Task { await model.cancelLanguage() } }.controlSize(.large).keyboardShortcut(.cancelAction)
            }
        case .languageFailed:
            message {
                Button("Not Now") { Task { await model.cancelLanguage() } }.controlSize(.large).keyboardShortcut(.cancelAction)
                action("Try Again") { await model.retry() }
            }
        case .checkingFiles(let done, let total, let isAfterRepair):
            HStack(spacing: 16) {
                DownloadProgressView(title: model.status.words.title, done: done, total: total, detail: "\(bytes: done) of \(bytes: total)")
                if !isAfterRepair { cancelFiles }
            }
        case .downloadingFiles(let done, let total), .downloadingBullroarer(let done, let total):
            HStack(spacing: 16) {
                DownloadProgressView(title: model.status.words.title, done: done, total: total)
                cancelFiles
            }
        case .filesInOrder:
            message {
                Button("Replace Files…") { replaceFiles(model) }.controlSize(.large)
                action("Done") { await model.leaveFiles() }
            }
            .background { escape }
        case .filesBroken(let damage):
            message {
                if damage.missing.isEmpty { notNow } else if model.hasBackup { Button("Restore Backup…") { restoreBackup(model) }.controlSize(.large) }
                action(damage.downloadSize == nil ? "Try Again" : "Repair") { await model.repairFiles() }
            }
        case .repairFailed:
            message {
                notNow
                action("Try Again") { await model.retry() }
            }
        case .repaired: message { action("Done") { await model.leaveFiles() } }.background { escape }
        case .bullroarerNeeded: message { action("Download") { await model.downloadBullroarer() } }
        case .offline, .patchServerSilent, .error, .bullroarerFailed: message { action("Try Again") { await model.retry() } }
        }
    }

    private var cancelFiles: some View { Button("Cancel") { model.cancelFiles() }.controlSize(.large).keyboardShortcut(.cancelAction) }
    private var notNow: some View { Button("Not Now") { Task { await model.leaveFiles() } }.controlSize(.large).keyboardShortcut(.cancelAction) }
    /// A button can have only one key, and Done already has Return.
    private var escape: some View {
        Button("") { Task { await model.leaveFiles() } }.keyboardShortcut(.cancelAction).opacity(0).focusable(false).accessibilityHidden(true)
    }

    private var waiting: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(model.status.words.title.shown)
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private func message(@ViewBuilder buttons: () -> some View) -> some View {
        let (title, detail) = model.status.words
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title.shown).font(.headline)
                if let detail { Text(detail.shown).foregroundStyle(.secondary).lineLimit(4).helpTag(detail) }
            }
            .accessibilityElement(children: .combine)
            Spacer()
            if model.isBullroarer, model.phase.isSettled { notNowBullroarer }
            buttons()
        }
    }

    /// There's no world menu to leave with in these states.
    private var notNowBullroarer: some View { Button("Not Now") { model.leaveBullroarer() }.controlSize(.large).keyboardShortcut(.cancelAction) }

    private func action(_ title: Message, _ run: @escaping @MainActor () async -> Void) -> some View {
        Button(title.shown) { Task { await run() } }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
    }
}

private extension View {
    /// All of a text that may be cut off. VoiceOver reads the whole text anyway, so it shouldn't read this as well.
    func helpTag(_ text: Message) -> some View { help(text.shown).accessibilityHint(Text(verbatim: "")) }
}

private struct ReadyView: View {
    @Bindable var model: LauncherModel
    private enum Control { case world, play }
    /// The keyboard starts at Play, or at the menu while there's nothing to play on. Otherwise all the news would come first.
    @FocusState private var focused: Control?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                // Wide enough for "Meriadoc [EU-RP] (nicht verfügbar)", since only the menu says it.
                WorldPicker(model: model).labelsHidden().frame(width: 260).focused($focused, equals: .world)
                HStack(spacing: 6) {
                    if let problem = model.earlyProblem {
                        Label(problem.message.shown, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(2).helpTag(problem.message)
                    } else {
                        if model.phase == .checking {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                        } else {
                            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                        }
                        Text(status.shown).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button { Task { await model.play() } } label: { Text("Play").font(.title3.weight(.medium)).padding(.horizontal, 22).padding(.vertical, 3) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                .focused($focused, equals: .play)
                .disabled(isAvailable == false)
        }
        .onAppear { focused = isAvailable == false ? .world : .play }
    }

    private var isAvailable: Bool? { model.isChosenWorldUp }

    private var color: Color {
        switch isAvailable {
        case true?: .green
        case false?: .orange
        case nil: .gray
        }
    }

    private var status: Message {
        let game: Message = model.phase == .checking ? "Checking for updates…" : "Game is up to date."
        // The menu above already says that the world is unavailable.
        if let outage = model.outage { return outage.advice ?? game }
        let world: Message = isAvailable == true ? "Online." : "This world couldn't be checked."
        return "\(world) \(game)"
    }
}

/// Apart from `ReadyView` so that tests can read its items on every version of macOS.
struct WorldPicker: View {
    let model: LauncherModel

    var body: some View {
        Picker("World", selection: Binding { model.chosenWorld } set: { choose($0) }) {
            ForEach(model.worlds) { name($0.id, isUp: model.availability[$0.id] != false) }
            Divider()
            name(BullroarerWatch.name, isUp: isBullroarerUp).selectionDisabled(!model.isBullroarer && !model.canChooseBullroarer)
        }
    }

    /// It can't be chosen before the normal game is checked, so until then it counts as being checked as well.
    private var isBullroarerUp: Bool? {
        model.phase == .checking && !model.isBullroarer && model.bullroarer.isUp == true ? nil : model.bullroarer.isUp
    }

    /// `nil` is for a world that's still being checked.
    private func name(_ world: String, isUp: Bool?) -> some View {
        let text = switch isUp {
        case true?: world
        case false?: Message("\(world) (unavailable)").shown
        case nil: Message("\(world) (checking…)").shown
        }
        return Text(text).tag(Optional(world))
    }

    private func choose(_ world: String?) {
        guard let world, world != model.chosenWorld else { return }
        Task { await model.chooseWorld(world) }
    }
}

private struct SignInView: View {
    @Bindable var model: LauncherModel
    let prompt: LauncherModel.SignInPrompt
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = prompt.message {
                Label(message.shown, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(2).helpTag(message)
            }
            HStack(spacing: 10) {
                // The names inside the fields are gone once something is typed.
                TextField("Username", text: $model.signInName).textContentType(.username).accessibilityLabel("Username")
                SecureField("Password", text: $password).textContentType(.password).accessibilityLabel("Password")
                if model.isAddingAccount { Button("Cancel") { model.cancelAdding() }.keyboardShortcut(.cancelAction) }
                else if model.isBullroarer { Button("Not Now") { model.leaveBullroarer() }.keyboardShortcut(.cancelAction) }
                Button(model.signInStartsGame ? "Sign In and Play" : "Sign In") {
                    let typed = password
                    password = ""
                    Task { await model.signIn(username: model.signInName, password: Password(typed), remember: model.remembersPassword) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(model.signInName.isEmpty || password.isEmpty)
            }
            .textFieldStyle(.roundedBorder).controlSize(.large)
            HStack {
                if model.settings.useTouchID { Toggle("Remember with Touch ID", isOn: $model.remembersPassword) }
                Spacer()
                if let outage = model.outage { Text(outage.line.shown).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing) }
                else if prompt.isChecking { Text("Checking for updates…").foregroundStyle(.secondary) }
            }
        }
        .background { AutoFillLink(start: model.signInName.isEmpty ? .username : .password) }
    }
}

extension Subscription {
    /// Its name, and what's wrong with it.
    var label: Message {
        switch standing {
        case .active, .unknown: Message(verbatim: title)
        case .suspended: "\(title) (suspended)"
        case .expired: "\(title) (expired)"
        case .expiredTrial: "\(title) (trial expired)"
        case .banned: "\(title) (blocked by SSG)"
        }
    }
}

private struct SubscriptionView: View {
    let model: LauncherModel
    let subscriptions: [Subscription]
    @State private var chosen = ""

    var body: some View {
        HStack {
            Picker("Play with", selection: $chosen) {
                ForEach(subscriptions) { Text($0.label.shown).tag($0.id).selectionDisabled(!$0.canPlay) }
            }
            .frame(maxWidth: 320)
            Spacer()
            Button("Continue") {
                guard let subscription = subscriptions.first(where: { $0.id == chosen }) else { return }
                Task { await model.choose(subscription) }
            }
            .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        }
        .onAppear { chosen = subscriptions.first(where: \.canPlay)?.id ?? "" }
    }
}

struct DownloadProgressView: View {
    let title: Message
    let done, total: Int
    var detail: Message?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.shown).font(.headline)
            // With nothing left to download, what's here is still being checked.
            if done < total { ProgressView(value: Double(done), total: Double(total)) } else { ProgressView().progressViewStyle(.linear) }
            Text(explanation.shown).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    var explanation: Message {
        if let detail, total > 0 { return detail }
        return done < total ? "\(bytes: done) of \(bytes: total). If you cancel, you can resume later." : "Checking the files"
    }
}

struct UpdateProgressView: View {
    var title: Message = "Updating LOTRO"
    let progress: PatchProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.shown).font(.headline)
            if let fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
            Text(detail.shown).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// What's being counted now. Steps differ in size, so this is only a rough guide to the time left.
    private var count: (done: Int, total: Int, work: Message)? {
        let (files, steps, downloads) = (progress.filesDone, progress.stepsDone, progress.dataDownloaded)
        if files < progress.filesTotal { return (files, progress.filesTotal, "File \(files + 1) of \(progress.filesTotal)") }
        if (1..<max(progress.stepsTotal, 1)).contains(steps) { return (steps, progress.stepsTotal, "Preparing game data, step \(steps + 1) of \(progress.stepsTotal)") }
        // Nothing counted yet may mean that the patcher doesn't say how far along it is.
        return downloads > 0 && downloads < progress.dataPatches ? (downloads, progress.dataPatches, "Downloading game data, step \(downloads + 1) of \(progress.dataPatches)") : nil
    }

    var fraction: Double? { count.map { Double($0.done) / Double($0.total) } }

    var detail: Message {
        let isDownloading = progress.filesDone < progress.filesTotal || progress.dataDownloaded < progress.dataPatches
        let work = count?.work ?? (isDownloading ? "Updating game data" : "Finishing")
        return progress.bytesTotal > 0 && isDownloading ? "\(work), \(bytes: progress.bytesTotal) to download" : work
    }
}
