import LotroKit
import SwiftUI

/// The one place that says what's happening and offers the next step.
struct FooterView: View {
    let model: LauncherModel

    var body: some View {
        // These two stay as they are when the check ends, so nothing being typed or chosen is lost.
        if let prompt = model.signInPrompt {
            SignInView(model: model, prompt: prompt)
        } else if model.offersPlay {
            ReadyView(model: model)
        } else {
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .missing(let error):
            message(Self.title(for: error), Self.detail(for: error)) {
                action("Choose Location…") { chooseLocation(for: error, model) }
            }
        case .checking:
            switch model.early {
            case .idle: waiting("Checking for updates…")
            case .signingIn: waiting("Signing in…")
            case .waiting:
                HStack {
                    waiting("Checking for updates. LOTRO starts when that's done.")
                    Button("Cancel") { model.cancelEarlyPlay() }.controlSize(.large).keyboardShortcut(.cancelAction)
                }
            }
        case .updateAvailable:
            message("An update is ready", "Install it to play.") { action("Update") { await model.acceptUpdate() } }
        case .updating(let progress) where progress.isStuck:
            message("The update seems stuck", "Nothing has happened for 2 minutes. You can keep waiting, or stop it and try again. Your backup is kept.") {
                Button("Stop and Try Again") { model.stopStuckUpdate() }.controlSize(.large)
            }
        case .updating(let progress): UpdateProgressView(progress: progress)
        case .updateFailed(let reason):
            message("The update didn't finish", reason) {
                if model.hasBackup { Button("Restore Backup…") { restoreBackup(model) }.controlSize(.large) }
                action("Try Again") { await model.retry() }
            }
        case .restoring: waiting("Restoring the backup…")
        case .needsSignIn, .ready: EmptyView()
        case .signingIn: waiting("Signing in…")
        case .chooseSubscription(let subscriptions): SubscriptionView(model: model, subscriptions: subscriptions)
        case .queued(let position):
            message(model.selectedWorld.map { "Waiting for \($0.id)" } ?? "Waiting for the world", "Place in line: \(position)") {
                Button("Cancel") { model.cancelQueue() }.controlSize(.large).keyboardShortcut(.cancelAction)
            }
        case .starting: waiting("Starting LOTRO…")
        case .playing: message("LOTRO is running", "Have fun.") {}
        case .downloadingLanguage(let language, let done, let total):
            HStack(spacing: 16) {
                LanguageProgressView(language: language, done: done, total: total)
                Button("Cancel") { Task { await model.cancelLanguage() } }.controlSize(.large).keyboardShortcut(.cancelAction)
            }
        case .languageFailed(let language, let reason):
            message("\(language) wasn't added", "\(reason) The game is still in \(model.settings.gameLanguage).") {
                Button("Not Now") { Task { await model.cancelLanguage() } }.controlSize(.large).keyboardShortcut(.cancelAction)
                action("Try Again") { await model.retry() }
            }
        case .busy(let process): waiting("\(LauncherModel.name(of: process)) is running. Waiting for it to finish…")
        case .offline where model.serversAreDown:
            message(model.outage?.title ?? "", model.outage?.advice ?? "Its servers aren't working right now. They may be down for maintenance.") {
                action("Try Again") { await model.retry() }
            }
        case .offline:
            message("LOTRO's servers can't be reached", "Check your internet connection. They may also be down for maintenance.") {
                action("Try Again") { await model.retry() }
            }
        case .patchServerSilent:
            message("LOTRO's patch server isn't answering", model.outage.map(Self.line) ?? "The game wasn't changed. Try again in a few minutes.") {
                action("Try Again") { await model.retry() }
            }
        case .error(let reason):
            message("Something went wrong", reason) { action("Try Again") { await model.retry() } }
        }
    }

    private func waiting(_ text: Message) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text.shown)
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private func message(_ title: Message, _ detail: Message, @ViewBuilder buttons: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title.shown).font(.headline)
                Text(detail.shown).foregroundStyle(.secondary).lineLimit(4).help(detail.shown)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            buttons()
        }
    }

    private func action(_ title: Message, _ run: @escaping @MainActor () async -> Void) -> some View {
        Button(title.shown) { Task { await run() } }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
    }

    /// What's down, as one line.
    fileprivate static func line(_ outage: (title: Message, advice: Message?)) -> Message { "\(outage.title). \(outage.advice ?? "")" }

    private static func title(for error: LocateError) -> Message {
        switch error {
        case .crossOverMissing: "CrossOver wasn't found"
        case .bottleMissing: "The LOTRO bottle wasn't found"
        case .gameMissing: "LOTRO isn't in this bottle"
        }
    }

    private static func detail(for error: LocateError) -> Message {
        switch error {
        case .crossOverMissing: "LOTRO is a Windows game and needs CrossOver to run."
        case .bottleMissing: "Choose the CrossOver bottle that has the game in it."
        case .gameMissing: "Install the game there with CrossOver, or choose another bottle."
        }
    }
}

private struct ReadyView: View {
    @Bindable var model: LauncherModel

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Picker("World", selection: $model.selectedWorld) {
                    ForEach(model.worlds) { world in
                        Text(model.availability[world.id] == false ? Message("\(world.id) (unavailable)").shown : world.id).tag(Optional(world))
                    }
                }
                .labelsHidden().frame(width: 220).accessibilityLabel("World")
                HStack(spacing: 6) {
                    if let problem = model.earlyProblem {
                        Label(problem.message.shown, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(2).help(problem.message.shown)
                    } else {
                        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(status.shown).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Button { Task { await model.play() } } label: { Text("Play").font(.title3.weight(.medium)).padding(.horizontal, 22).padding(.vertical, 3) }
                .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        }
    }

    /// `nil` when the servers didn't say.
    private var isAvailable: Bool? { model.selectedWorld.flatMap { model.availability[$0.id] } }

    private var color: Color {
        switch isAvailable {
        case true?: .green
        case false?: .orange
        case nil: .gray
        }
    }

    private var status: Message {
        if let outage = model.outage, outage.advice != nil { return FooterView.line(outage) }
        let world: Message = model.outage.map { "\($0.title)." } ?? (isAvailable == true ? "Online." : "This world couldn't be checked.")
        let game: Message = model.phase == .checking ? "Checking for updates…" : "Game is up to date."
        return "\(world) \(game)"
    }
}

private struct SignInView: View {
    @Bindable var model: LauncherModel
    let prompt: LauncherModel.SignInPrompt
    @State private var password = ""
    @FocusState private var focus: Field?
    private enum Field { case username, password }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = prompt.message {
                Label(message.shown, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).lineLimit(2).help(message.shown)
            }
            HStack(spacing: 10) {
                TextField("Username", text: $model.signInName).textContentType(.username).focused($focus, equals: .username)
                SecureField("Password", text: $password).textContentType(.password).focused($focus, equals: .password)
                Button("Sign In") {
                    let typed = password
                    password = ""
                    Task { await model.signIn(username: model.signInName, password: typed, remember: model.remembersPassword) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(model.signInName.isEmpty || password.isEmpty)
            }
            .textFieldStyle(.roundedBorder).controlSize(.large)
            HStack {
                if model.settings.useTouchID { Toggle("Remember with Touch ID", isOn: $model.remembersPassword) }
                Spacer()
                if let outage = model.outage { Text(FooterView.line(outage).shown).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing) }
                else if prompt.isChecking { Text("Checking for updates…").foregroundStyle(.secondary) }
            }
        }
        .onAppear {
            if model.signInName.isEmpty { model.signInName = model.savedUsername ?? "" }
            focus = model.signInName.isEmpty ? .username : .password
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
                ForEach(subscriptions) { Text($0.title).tag($0.id) }
            }
            .frame(maxWidth: 320)
            Spacer()
            Button("Continue") {
                guard let subscription = subscriptions.first(where: { $0.id == chosen }) else { return }
                Task { await model.choose(subscription) }
            }
            .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
        }
        .onAppear { chosen = subscriptions.first?.id ?? "" }
    }
}

struct LanguageProgressView: View {
    let language: GameLanguage
    let done, total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Message("Downloading \(language)").shown).font(.headline)
            // With nothing left to download, what's here is still being checked.
            if done < total { ProgressView(value: Double(done), total: Double(total)) } else { ProgressView().progressViewStyle(.linear) }
            Text(detail.shown).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    var detail: Message {
        done < total ? "\(bytes: done) of \(bytes: total). If you cancel, you can go on later." : "Checking the files"
    }
}

struct UpdateProgressView: View {
    let progress: PatchProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Updating LOTRO").font(.headline)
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
