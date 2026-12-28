import Testing
@testable import LotroKit
@testable import LotroLauncher

/// What VoiceOver says by itself.
@MainActor @Suite struct AnnouncementTests {
    typealias Phase = LauncherModel.Phase
    static let updating = Phase.updating(PatchProgress())
    static let stuck: Phase = {
        var progress = PatchProgress()
        progress.isStuck = true
        return .updating(progress)
    }()
    static let down = LauncherModel.Outage(title: "Sting is down", advice: "You'll be told when it's back.")

    func status(_ phase: Phase, _ change: (inout Status) -> Void = { _ in }) -> Status {
        var status = Status(phase: phase, world: "Sting")
        change(&status)
        return status
    }

    func said(_ old: Status, _ new: Status) -> String? {
        Announcement(from: old, to: new).map { ($0.interrupts ? "! " : "") + $0.text.english }
    }

    func said(_ old: Phase, _ new: Phase) -> String? { said(status(old), status(new)) }

    // MARK: What is said

    @Test func anUpdateStartsAndFinishes() {
        #expect(said(.checking, Self.updating) == "Updating LOTRO")
        #expect(said(Self.updating, .ready) == "Game is up to date. Ready to play.")
        #expect(said(Self.updating, .needsSignIn(message: nil)) == "Game is up to date. Sign in to play.")
        // The sign-in from during the update goes on, and the game starts after it.
        #expect(said(Self.updating, .signingIn) == "Game is up to date.")
        #expect(said(.checking, .updateAvailable) == "An update is ready. Install it to play.")
    }

    @Test func progressIsNotSaid() {
        var further = PatchProgress()
        (further.filesDone, further.filesTotal) = (3, 12)
        #expect(said(Self.updating, .updating(further)) == nil)
        #expect(said(.downloadingLanguage(.german, done: 1, total: 9), .downloadingLanguage(.german, done: 9, total: 9)) == nil)
    }

    @Test func problemsInterrupt() {
        #expect(said(Self.updating, Self.stuck) == "! The update seems stuck. Nothing has happened for 2 minutes. You can keep waiting, or stop it and try again. Your backup is kept.")
        #expect(said(Self.stuck, Self.updating) == "Updating LOTRO")
        #expect(said(Self.updating, .updateFailed("Broken.")) == "! The update didn't finish. Broken.")
        #expect(said(.checking, .error("Broken.")) == "! Something went wrong. Broken.")
        #expect(said(.checking, .missing(.crossOverMissing)) == "! CrossOver wasn't found. LOTRO is a Windows game and needs CrossOver to run.")
        #expect(said(.checking, .patchServerSilent) == "! LOTRO's patch server isn't answering. The game wasn't changed. Try again in a few minutes.")
        #expect(said(.checking, .offline) == "! LOTRO's servers can't be reached. Check your internet connection. They may also be down for maintenance.")
        #expect(said(.downloadingLanguage(.german, done: 1, total: 9), .languageFailed(.german, "Broken.")) == "! German wasn't added. Broken. The game is still in English.")
    }

    @Test func readyIsSaidEvenAfterTheFirstCheck() {
        #expect(said(.checking, .ready) == "Ready to play.")
        #expect(said(.playing, .ready) == "Ready to play.")
    }

    /// The first place, then each time about half of the line is gone.
    @Test func thePlaceInTheQueue() {
        #expect(said(.starting, .queued(position: 1204)) == "Waiting for Sting. Place in line: 1204")
        #expect(said(.queued(position: 1204), .queued(position: 603)) == nil)
        #expect(said(.queued(position: 1204), .queued(position: 602)) == "Place in line: 602")
        #expect(said(.queued(position: 3), .queued(position: 2)) == nil)
        #expect(said(.queued(position: 2), .queued(position: 1)) == "Place in line: 1")
        #expect(said(.queued(position: 2), .queued(position: 5)) == nil)
        #expect(said(.queued(position: 1), .starting) == "Starting LOTRO…")
        // The game's own window comes to the front now.
        #expect(said(.starting, .playing) == nil)
    }

    @Test func signingIn() {
        #expect(said(.signingIn, .needsSignIn(message: "Wrong.")) == "! Wrong.")
        // The username or password field takes the focus, so VoiceOver reads that.
        #expect(said(.signingIn, .needsSignIn(message: nil)) == nil)
        #expect(said(.checking, .needsSignIn(message: nil)) == nil)
        #expect(said(.ready, .signingIn) == nil)
        #expect(said(.signingIn, .chooseSubscription([])) == "Choose which subscription to play with.")
    }

    @Test func signingInDuringACheck() {
        let wrong = status(.checking) { $0.problem = "Wrong." }
        #expect(said(status(.checking), wrong) == "! Wrong.")
        #expect(said(wrong, status(.checking)) == nil)
        // Said already.
        #expect(said(wrong, status(.needsSignIn(message: "Wrong."))) == nil)
        // The window had no room for it during the update.
        #expect(said(status(Self.updating), status(.needsSignIn(message: "Wrong."))) == "! Game is up to date. Wrong.")
        #expect(said(status(.checking), status(.checking) { $0.early = .waiting }) == "Checking for updates. LOTRO starts when that's done.")
    }

    @Test func aLanguage() {
        let download = Phase.downloadingLanguage(.german, done: 0, total: 9)
        #expect(said(.ready, download) == "Downloading German")
        #expect(said(download, .checking) == "Checking for updates…")
    }

    @Test func aWorldGoesDownAndComesBack() {
        let up = status(.ready), down = status(.ready) { $0.outage = Self.down }
        #expect(said(up, down) == "Sting is down. You'll be told when it's back.")
        #expect(said(down, up) == "Sting is back")
        // The notification says it.
        #expect(said(status(.ready) { ($0.outage, $0.willTell) = (Self.down, true) }, up) == nil)
        // Someone chose another one.
        #expect(said(down, status(.ready) { $0.world = "Grond" }) == nil)
        // The window doesn't show it now.
        #expect(said(status(.updateAvailable), status(.updateAvailable) { $0.outage = Self.down }) == nil)
    }

    @Test func readyWhileTheWorldIsDown() {
        let down = status(.ready) { $0.outage = Self.down }
        #expect(said(status(.checking), down) == "Game is up to date. Sting is down. You'll be told when it's back.")
        #expect(said(status(.checking) { $0.outage = Self.down }, down) == "Game is up to date.")
    }

    @Test func allOfLOTROIsDown() {
        let silent = status(.offline), down = status(.offline) { ($0.outage, $0.serversAreDown) = (.init(title: "LOTRO is down", advice: nil), true) }
        #expect(said(silent, down) == "LOTRO is down. Its servers aren't working right now. They may be down for maintenance.")
    }

    // MARK: Following the model

    @MainActor final class Ear {
        var heard: [String] = []
        var speaker: StatusSpeaker?

        init(_ model: LauncherModel) { speaker = StatusSpeaker(model: model) { [unowned self] in heard.append($0.text.english) } }

        /// Takes what was heard so far, once everything has been said.
        func take() async -> [String] {
            for _ in 0..<50 { await Task.yield() }
            defer { heard = [] }
            return heard
        }
    }

    let tests = LauncherModelTests()

    @Test func openingSaysOnlyThatItIsReady() async {
        let model = tests.model(), ear = Ear(model)
        await model.open()
        #expect(await ear.take() == ["Ready to play."])
    }

    /// Signing in with a world to go to passes through “ready” on the way.
    @Test func playingRightAfterSigningInIsNotCalledReady() async {
        tests.outside.saved = nil
        tests.settings.lastWorld = "Sting"
        let model = await tests.opened(), ear = Ear(model)
        await model.signIn(username: "me", password: "pw", remember: true)
        #expect(tests.outside.count("start") == 1)
        let heard = await ear.take()
        #expect(heard.contains("Starting LOTRO…") && !heard.contains("Ready to play."))
    }

    @Test func aLongQueueIsNotReadOut() async {
        let model = await tests.opened(), ear = Ear(model)
        for position in (1...20).reversed() {
            model.show(.queued(position: position))
            for _ in 0..<5 { await Task.yield() }
        }
        #expect(await ear.take() == ["Waiting for Sting. Place in line: 20", "Place in line: 10", "Place in line: 5", "Place in line: 2", "Place in line: 1"])
    }

    @Test func serversThatAnswerWithAnErrorAreSaidOnce() async {
        tests.outside.serverProblem = ServerError(reason: "503")
        let model = tests.model(), ear = Ear(model)
        await model.open()
        #expect(await ear.take() == ["LOTRO is down. You'll be told when it's back."])
    }

    @Test func nothingIsSaidWhileQuitting() async {
        let model = tests.model(), ear = Ear(model)
        model.isQuitting = true
        await model.open()
        #expect(await ear.take() == [])
    }
}
