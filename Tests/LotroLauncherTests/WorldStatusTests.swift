import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// Keeping the worlds' status up to date, and telling when one is back.
@MainActor @Suite struct WorldStatusTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }
    /// How often the worlds were read, counting the first time.
    var reads: Int { outside.count("status Sting") }

    func refreshed(_ model: LauncherModel, after seconds: TimeInterval = 300) async {
        outside.clock += seconds
        await model.refreshWorlds(ifOlderThan: 60)
        await model.telling?.value
    }

    /// Opened with Sting chosen while it's down.
    func openedWhileDown() async -> LauncherModel {
        outside.available = ["Peregrin [RP]"]
        tests.settings.lastWorld = "Sting"
        return await opened()
    }

    func opened() async -> LauncherModel {
        let model = await tests.opened()
        await model.telling?.value
        return model
    }

    var told: [String] { outside.events.filter { $0.hasPrefix("notify") } }

    /// Gives up after a while, so a mistake fails the test instead of hanging it.
    func wait(until isDone: () -> Bool) async {
        for _ in 0..<10_000 where !isDone() { await Task.yield() }
        #expect(isDone())
    }

    // MARK: Refreshing

    @Test func aRefreshShowsWhatChangedAndNothingElse() async {
        outside.saved = nil
        let model = await tests.opened()
        (model.signInName, model.remembersPassword, model.selectedWorld) = ("typed", false, model.worlds[2])
        outside.available = ["Grond [EU]", "Sting"]
        let seen = await tests.phases(of: model) { await refreshed(model) }
        #expect(model.availability == ["Grond [EU]": true, "Sting": true, "Peregrin [RP]": false])
        #expect(seen.isEmpty && model.phase == .needsSignIn(message: nil))
        #expect(model.signInName == "typed" && !model.remembersPassword && model.selectedWorld?.id == "Peregrin [RP]")
    }

    /// The window may stay open for days, and SSG changes its notices during maintenance.
    @Test func theNewsIsReadAgainEveryFiveMinutes() async {
        let model = await openedWhileDown(), asked = "news \(GameLanguage.english)"
        outside.news[0] = NewsItem(id: "1", title: "Changed", link: outside.news[0].link, date: .distantPast, summary: "")
        await refreshed(model, after: 299)
        await model.loadingNews?.value
        #expect(outside.count(asked) == 1 && model.news.first?.title == "News")
        await refreshed(model, after: 60)
        await model.loadingNews?.value
        #expect(outside.count(asked) == 2 && model.news.first?.title == "Changed")
        // An empty list is more likely a mistake than no news at all.
        outside.news = []
        await refreshed(model)
        await model.loadingNews?.value
        #expect(outside.count(asked) == 3 && model.news.first?.title == "Changed")
    }

    @Test func aWorldThatCannotBeReadKeepsItsStatus() async {
        let model = await tests.opened()
        outside.unreadable = ["Grond [EU]", "Sting", "Peregrin [RP]"]
        await refreshed(model)
        #expect(reads == 2)
        #expect(model.availability == ["Grond [EU]": false, "Sting": true, "Peregrin [RP]": true])
        outside.unreadable = ["Sting"]
        outside.available = []
        await refreshed(model)
        #expect(model.availability == ["Grond [EU]": false, "Sting": true, "Peregrin [RP]": false])
    }

    @Test func aWorldThatWasNeverReadIsNotCalledDown() async {
        outside.unreadable = ["Sting"]
        #expect(await tests.opened().availability == ["Grond [EU]": false, "Peregrin [RP]": true])
    }

    @Test func refreshesAreAtLeastAMinuteApart() async {
        let model = await tests.opened()
        await refreshed(model, after: 59)
        #expect(reads == 1)
        await refreshed(model, after: 1)
        #expect(reads == 2)
        // A failure counts too, so a server in trouble isn't asked more often.
        outside.unreadable = ["Sting"]
        await refreshed(model, after: 60)
        await refreshed(model, after: 59)
        #expect(reads == 3)
    }

    @Test func refreshesNeverOverlap() async {
        let model = await tests.opened()
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        outside.duringStatus = { for await _ in held {} }
        let first = Task { await refreshed(model) }
        await wait { reads == 2 }
        let second = Task { await refreshed(model) }
        for _ in 0..<50 { await Task.yield() }
        #expect(reads == 2)
        release.finish()
        await first.value
        await second.value
    }

    @Test func openingAgainReplacesARefresh() async {
        let model = await tests.opened()
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        outside.duringStatus = { for await _ in held {} }
        outside.available = []
        let refresh = Task { await refreshed(model) }
        await wait { reads == 2 && outside.count("status Grond [EU]") == 2 && outside.count("status Peregrin [RP]") == 2 }
        outside.duringStatus = {}
        outside.available = ["Sting"]
        await model.open()
        release.finish()
        await refresh.value
        #expect(model.availability["Sting"] == true)
    }

    @Test func aLaunchKnowsBetterThanARefresh() async {
        let model = await tests.opened()
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        outside.duringStatus = { for await _ in held {} }
        let refresh = Task { await refreshed(model) }
        await wait { reads == 2 }
        outside.duringStatus = {}
        outside.available = []
        await model.play()
        release.finish()
        await refresh.value
        #expect(model.availability["Sting"] == false)
    }

    @Test(arguments: [LauncherModel.Phase.checking, .updating(.init()), .restoring, .signingIn, .queued(position: 2), .starting, .playing, .busy(.officialLauncher)])
    func nothingIsReadWhileBusy(phase: LauncherModel.Phase) async {
        let model = await tests.opened()
        model.show(phase)
        await refreshed(model)
        #expect(reads == 1)
    }

    @Test func nothingIsReadWithoutWorldsOrWhileQuitting() async {
        outside.isOnline = false
        let model = await tests.opened()
        await refreshed(model)
        #expect(reads == 0)
        outside.isOnline = true
        await model.retry()
        model.isQuitting = true
        await refreshed(model)
        #expect(reads == 1)
    }

    /// Watches for this long, by a clock that moves only when the model pauses. Returns after how many seconds the worlds were read.
    func watch(_ model: LauncherModel, for seconds: TimeInterval) async -> [Int] {
        let start = outside.clock
        var times: [Int] = []
        outside.duringStatus = { [outside] in times.append(Int(outside.clock.timeIntervalSince(start))) }
        outside.duringPause = { [outside] in
            outside.clock += $0 / .seconds(1)
            if outside.clock.timeIntervalSince(start) > seconds { throw CancellationError() }
        }
        await model.watchWorlds()
        outside.duringStatus = {}
        return Set(times).sorted()
    }

    @Test func watchingReadsEveryFiveMinutes() async {
        #expect(await watch(tests.opened(), for: 900) == [300, 600, 900])
    }

    @Test func watchingReadsEveryMinuteWhileWaiting() async {
        let model = await openedWhileDown()
        #expect(await watch(model, for: 180) == [60, 120, 180])
        model.setTellsWhenBack(false)
        // The last reading was 10 seconds before this starts.
        #expect(await watch(model, for: 600) == [290, 590])
    }

    @Test func watchingEndsWhenCancelled() async {
        let model = await tests.opened()
        let watching = Task { await model.watchWorlds() }
        watching.cancel()
        await watching.value
    }

    @Test func watchingGoesOnAfterQuittingIsCalledOff() async {
        let model = await tests.opened()
        model.isQuitting = true
        #expect(await watch(model, for: 600) == [])
        model.isQuitting = false
        #expect(await watch(model, for: 60) == [0])
    }

    // MARK: Telling when the chosen world is back

    @Test func tellsOnceForEachOutage() async {
        let model = await openedWhileDown()
        #expect(model.awaitedWorld == "Sting" && outside.count("ask to notify") == 1)
        #expect(model.outage?.title == "Sting is down" && model.outage?.advice == "You'll be told when it's back.")
        await refreshed(model)
        #expect(told.isEmpty)
        outside.available = ["Sting"]
        await refreshed(model)
        await refreshed(model)
        #expect(model.awaitedWorld == nil && model.outage == nil && told == ["notify Sting is back"])
        outside.available = []
        await refreshed(model)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(told == ["notify Sting is back", "notify Sting is back"])
    }

    @Test func aWorldThatWasNeverDownIsNotMentioned() async {
        let model = await opened()
        await refreshed(model)
        outside.available = ["Grond [EU]", "Sting", "Peregrin [RP]"]
        await refreshed(model)
        #expect(told.isEmpty && outside.count("ask to notify") == 0)
    }

    @Test func goingDownLaterCountsToo() async {
        let model = await opened()
        outside.available = []
        await refreshed(model)
        #expect(model.awaitedWorld == "Sting" && outside.count("ask to notify") == 1)
    }

    @Test func openingAgainTellsToo() async {
        let model = await openedWhileDown()
        outside.available = ["Sting"]
        await model.open()
        await model.telling?.value
        #expect(told == ["notify Sting is back"])
    }

    @Test func choosingAnotherWorldWaitsForThatOne() async {
        let model = await openedWhileDown()
        model.selectedWorld = model.worlds[0]
        #expect(model.awaitedWorld == "Grond [EU]")
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(told.isEmpty)
        outside.available = ["Grond [EU]", "Sting"]
        await refreshed(model)
        #expect(told == ["notify Grond [EU] is back"])
    }

    @Test func choosingAWorldThatIsUpEndsTheWait() async {
        let model = await openedWhileDown()
        model.selectedWorld = model.worlds[2]
        #expect(model.awaitedWorld == nil)
        outside.available = ["Sting", "Peregrin [RP]"]
        await refreshed(model)
        #expect(told.isEmpty)
    }

    /// Maintenance often starts while nobody is at the Mac to answer macOS.
    @Test func signingInAsksAheadOfAnyOutage() async {
        let model = await opened()
        #expect(outside.count("ask to notify") == 0)
        await model.play()
        await model.telling?.value
        #expect(outside.count("ask to notify") == 1 && model.awaitedWorld == nil && told.isEmpty)
    }

    @Test func typingAPasswordAsksAheadToo() async {
        outside.saved = nil
        let model = await opened()
        await model.signIn(username: "me", password: "right", remember: false)
        await model.telling?.value
        #expect(outside.count("ask to notify") == 1)
    }

    @Test func aFailedSignInAsksNothing() async {
        outside.saved = nil
        outside.loginError = LoginError.rejected(message: "no")
        let model = await opened()
        await model.signIn(username: "me", password: "wrong", remember: false)
        #expect(model.telling == nil && outside.count("ask to notify") == 0)
    }

    @Test func turnedOffSigningInAsksNothing() async {
        tests.settings.tellsWhenBack = false
        let model = await opened()
        await model.play()
        #expect(model.telling == nil && outside.count("ask to notify") == 0)
    }

    @Test func turnedOffNothingIsAskedOrTold() async {
        tests.settings.tellsWhenBack = false
        let model = await openedWhileDown()
        #expect(model.awaitedWorld == nil && model.outage?.title == "Sting is down" && model.outage?.advice == nil)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(told.isEmpty && outside.count("ask to notify") == 0)
    }

    @Test func theSettingWorksWhileTheWorldIsDown() async {
        let model = await openedWhileDown()
        model.setTellsWhenBack(false)
        #expect(model.awaitedWorld == nil && !tests.settings.tellsWhenBack)
        model.setTellsWhenBack(true)
        #expect(model.awaitedWorld == "Sting" && tests.settings.tellsWhenBack)
        await model.telling?.value
    }

    @Test func theSettingIsOnUntilTurnedOffAndIsKept() {
        let store = UserDefaults(suiteName: FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)").path)!
        let settings = LauncherSettings(store: store)
        #expect(settings.tellsWhenBack)
        settings.tellsWhenBack = false
        #expect(!LauncherSettings(store: store).tellsWhenBack)
    }

    @Test func aRefusalIsSaidUntilItChanges() async {
        outside.allowsNotifications = false
        let model = await openedWhileDown()
        #expect(model.notificationsAreOff && model.outage?.advice == "Notifications are off in System Settings.")
        // Nothing is promised, so there's no hurry.
        #expect(await watch(model, for: 300) == [300])
        outside.allowsNotifications = true
        await model.becameActive()
        await model.telling?.value
        #expect(!model.notificationsAreOff && model.outage?.advice == "You'll be told when it's back.")
    }

    @Test func playingThereEndsTheWaitQuietly() async {
        tests.settings.keepOpen = true
        let model = await openedWhileDown()
        outside.available = ["Sting"]
        await model.play()
        #expect(outside.count("start") == 1 && model.availability["Sting"] == true)
        await refreshed(model)
        #expect(model.awaitedWorld == nil && told.isEmpty)
    }

    @Test func aLaunchThatFindsTheWorldDownWaitsAndThenClearsTheError() async {
        let model = await opened()
        outside.available = []
        await model.play()
        #expect(model.awaitedWorld == "Sting" && model.phase == .error("Sting isn't available right now."))
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(told == ["notify Sting is back"] && model.phase == .ready)
    }

    @Test func nothingIsToldOnceQuittingStarts() async {
        let model = await openedWhileDown()
        outside.available = ["Sting"]
        outside.duringStatus = { model.isQuitting = true }
        await refreshed(model)
        #expect(told.isEmpty)
        // Quitting can still be called off.
        outside.duringStatus = {}
        model.isQuitting = false
        await refreshed(model)
        #expect(told == ["notify Sting is back"])
    }

    // MARK: Maintenance

    static let everyWorld: Set<String> = ["Grond [EU]", "Sting", "Peregrin [RP]"]

    @Test func losingTheMacsOwnConnectionIsNotAnOutage() async {
        let model = await opened()
        outside.isOnline = false
        for _ in 0..<3 { await refreshed(model) }
        #expect(model.availability["Sting"] == true && model.awaitedWorld == nil)
        outside.isOnline = true
        await refreshed(model)
        #expect(told.isEmpty && outside.count("ask to notify") == 0)
    }

    @Test func losingTheConnectionDuringAnOutageIsNotTheWorldComingBack() async {
        let model = await openedWhileDown()
        outside.isOnline = false
        await refreshed(model)
        #expect(model.awaitedWorld == "Sting" && told.isEmpty)
    }

    /// Once could be this Mac's connection coming back in the middle of a reading.
    @Test func statusServersThatStaySilentAreDown() async {
        let model = await opened()
        outside.unreadable = Self.everyWorld
        await refreshed(model)
        #expect(model.awaitedWorld == nil && model.availability["Sting"] == true)
        #expect(await watch(model, for: 60) == [60])
        await model.telling?.value
        #expect(model.awaitedWorld == "Sting" && model.availability["Sting"] == false)
        outside.unreadable = []
        await refreshed(model)
        #expect(told == ["notify Sting is back"])
    }

    @Test func silenceMustComeTwiceInARow() async {
        let model = await opened()
        for _ in 0..<2 {
            outside.unreadable = Self.everyWorld
            await refreshed(model)
            outside.unreadable = []
            await refreshed(model)
            outside.isOnline = false
            await refreshed(model)
            outside.isOnline = true
        }
        #expect(model.awaitedWorld == nil && told.isEmpty)
    }

    /// Opened during maintenance: there isn't even a list of worlds yet.
    @Test(arguments: [true, false]) func openedWhileTheServersAnswerWithAnError(isKnown: Bool) async {
        if isKnown { outside.iniWorld = "Peregrin" }
        outside.serverProblem = ServerError(reason: "503")
        let model = await opened()
        #expect(model.phase == .offline && model.serversAreDown && model.awaitedWorld != nil)
        #expect(model.outage?.title == "LOTRO is down" && outside.count("ask to notify") == 1)
        let seen = await tests.phases(of: model) { await refreshed(model, after: 60) }
        #expect(seen.isEmpty && told.isEmpty)
        outside.serverProblem = nil
        await refreshed(model, after: 60)
        #expect(told == [isKnown ? "notify Peregrin [RP] is back" : "notify Sting is back"])
        #expect(model.phase == .ready && !model.serversAreDown && outside.count("ask to notify") == 1)
        await model.play()
        #expect(outside.count("start") == 1)
    }

    @Test func openedWhileTheServersAreSilent() async {
        outside.serverProblem = URLError(.timedOut)
        let model = await opened()
        #expect(model.phase == .offline && !model.serversAreDown && model.awaitedWorld == nil)
        await refreshed(model, after: 60)
        #expect(model.serversAreDown && model.awaitedWorld != nil)
        outside.serverProblem = nil
        await refreshed(model, after: 60)
        #expect(told == ["notify Sting is back"] && model.phase == .ready)
    }

    @Test func openedWithoutAConnectionRecoversQuietly() async {
        outside.isOnline = false
        let model = await opened()
        for _ in 0..<3 { await refreshed(model) }
        #expect(model.phase == .offline && !model.serversAreDown)
        outside.isOnline = true
        await refreshed(model)
        #expect(model.phase == .ready && told.isEmpty && outside.count("ask to notify") == 0)
    }

    /// The server list can come back before the worlds do.
    @Test func theServersComingBackIsNotYetTheWorld() async {
        outside.serverProblem = ServerError(reason: "503")
        outside.iniWorld = "Peregrin"
        let model = await opened()
        (outside.serverProblem, outside.available) = (nil, [])
        await refreshed(model)
        #expect(model.phase == .ready && model.awaitedWorld == "Peregrin [RP]" && told.isEmpty)
        outside.available = ["Peregrin [RP]"]
        await refreshed(model)
        #expect(told == ["notify Peregrin [RP] is back"] && outside.count("ask to notify") == 1)
    }

    /// What was known before the servers went down says nothing about afterwards.
    @Test func anOldStatusIsNotTheWorldComingBack() async {
        let model = await opened()
        outside.serverProblem = ServerError(reason: "503")
        await model.open()
        #expect(model.phase == .offline && model.awaitedWorld == "Sting")
        (outside.serverProblem, outside.unreadable) = (nil, ["Sting"])
        await refreshed(model)
        #expect(model.awaitedWorld == "Sting" && told.isEmpty)
    }

    @Test func aSilentPatchServerIsTriedAgainOnceTheWorldIsBack() async {
        outside.results = [.offline, .upToDate]
        let model = await openedWhileDown()
        #expect(model.phase == .patchServerSilent && model.awaitedWorld == "Sting")
        await refreshed(model)
        #expect(model.phase == .patchServerSilent && outside.count("update p:1") == 1)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(told == ["notify Sting is back"] && model.phase == .ready)
    }

    /// SSG's launcher does it every minute. Here each try starts the patcher in CrossOver, so it's less often after the first.
    @Test func aSilentPatchServerIsTriedAgainByItself() async {
        outside.results = [.offline, .offline, .offline, .upToDate]
        let model = await opened()
        func wait(_ seconds: TimeInterval) async -> Int {
            outside.clock += seconds
            await model.retryPatchServer()
            return outside.count("update p:1")
        }
        #expect(await wait(59) == 1)
        #expect(await wait(1) == 2 && model.phase == .patchServerSilent && model.status.isRetryingItself)
        #expect(await wait(299) == 2)
        #expect(await wait(1) == 3 && model.phase == .patchServerSilent)
        await model.retry()
        #expect(model.phase == .ready && !model.status.isRetryingItself && told.isEmpty)
        #expect(await wait(9999) == 4)
    }

    /// Only what it did by itself is quiet.
    @Test func whatThePersonAsksForIsNotTakenForAnAutomaticTry() async {
        outside.results = [.offline]
        let model = await opened()
        outside.clock += 60
        await model.retryPatchServer()
        #expect(model.phase == .patchServerSilent && model.status.isRetryingItself)
        outside.duringCheck = { #expect(!model.status.isRetryingItself) }
        await model.checkForUpdates()
        #expect(model.phase == .patchServerSilent && !model.status.isRetryingItself)
    }

    /// They would disappear again with what's typed in them.
    @Test func anAutomaticTryShowsNoSignInFields() async {
        outside.results = [.offline]
        outside.saved = nil
        let model = await opened()
        var prompts: [Bool] = []
        outside.duringCheck = { prompts.append(model.signInPrompt != nil || model.offersPlay) }
        outside.clock += 60
        await model.retryPatchServer()
        await model.retry()
        #expect(prompts == [false, true])
    }

    @Test func anAutomaticTryLeavesAddingAnAccountAlone() async {
        let model = await opened()
        model.addAccount()
        outside.results = [.offline]
        var prompts: [Bool] = []
        outside.duringCheck = { prompts.append(model.signInPrompt != nil) }
        await model.checkForUpdates()
        outside.clock += 60
        await model.retryPatchServer()
        #expect(prompts == [true, false] && model.phase == .patchServerSilent)
    }

    /// The person was asked for something in between, or saw something else happen.
    @Test func aSilentServerIsNewsAgainAfterAnythingElse() async {
        outside.results = [.offline, .blocked(.officialLauncher), .offline]
        let model = await opened()
        outside.processes = [.none, .officialLauncher, .none]
        outside.clock += 60
        await model.retryPatchServer()
        #expect(model.phase == .patchServerSilent && outside.count("update p:1") == 3 && !model.status.isRetryingItself)
    }

    @Test func anOpenQuestionIsNotDisturbed() async {
        outside.results = [.offline, .upToDate]
        let model = await opened()
        model.isAsking = { true }
        outside.clock += 9999
        await model.retryPatchServer()
        #expect(outside.count("update p:1") == 1)
        model.isAsking = { false }
        await model.retryPatchServer()
        #expect(model.phase == .ready)
    }

    /// While the world is down, its return is what's waited for.
    @Test func aSilentPatchServerIsNotTriedWhileTheWorldIsDownOrTheAppQuits() async {
        outside.results = [.offline, .upToDate]
        let down = await openedWhileDown()
        outside.clock += 9999
        await down.retryPatchServer()
        #expect(outside.count("update p:1") == 1)
        outside.results = [.offline, .upToDate]
        outside.available = ["Sting"]
        let model = await opened()
        let before = outside.count("update p:1")
        model.isQuitting = true
        outside.clock += 9999
        await model.retryPatchServer()
        #expect(outside.count("update p:1") == before)
    }

    @Test func theServersAreNotAskedWhileQuittingOrTwiceAtOnce() async {
        outside.serverProblem = ServerError(reason: "503")
        let model = await opened()
        model.isQuitting = true
        await refreshed(model)
        #expect(outside.count("check servers") == 0)
        model.isQuitting = false
        outside.duringServerCheck = {
            outside.duringServerCheck = {}
            await refreshed(model)
        }
        await refreshed(model)
        #expect(outside.count("check servers") == 1)
    }

    // MARK: The activity log

    @Test func theLogHasChangesButNotRefreshes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        outside.activity = ActivityLog(folder: folder)
        // The usual "me" would also be hidden inside other words.
        outside.saved = Credentials(username: "Ringbearer", password: "SpeakFriend")
        func lines() throws -> [String] {
            try String(contentsOf: folder.appending(path: "activity.log"), encoding: .utf8).split(separator: "\n").map { $0.components(separatedBy: "  ").dropFirst().joined(separator: "  ") }
        }
        let model = await opened()
        let before = try lines().count
        await refreshed(model)
        #expect(try lines().count == before)
        outside.available = ["Peregrin [RP]"]
        for _ in 0..<3 { await refreshed(model) }
        outside.available = ["Sting"]
        await refreshed(model)
        outside.allowsNotifications = false
        outside.available = []
        for _ in 0..<3 { await refreshed(model) }
        model.setTellsWhenBack(false)
        #expect(try lines().dropFirst(before) == [
            "Sting is unavailable", "Waiting for Sting to come back",
            "Sting is available", "Peregrin [RP] is unavailable", "Stopped waiting for Sting", "Notification sent: Sting is back",
            "Sting is unavailable", "Waiting for Sting to come back", "Notifications aren't allowed", "Stopped waiting for Sting",
        ])
    }
}
