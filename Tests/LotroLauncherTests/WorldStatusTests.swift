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
    }

    /// Opened with Sting chosen while it's down.
    func openedWhileDown() async -> LauncherModel {
        outside.available = ["Peregrin [RP]"]
        tests.settings.lastWorld = "Sting"
        return await tests.opened()
    }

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
        await model.tellWhenBack(true)
        #expect(await watch(model, for: 180) == [60, 120, 180])
        await model.tellWhenBack(false)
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

    // MARK: Telling when a world is back

    @Test func tellsOnceWhenTheWorldIsBack() async {
        let model = await openedWhileDown()
        #expect(outside.count("ask to notify") == 0)
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == "Sting" && outside.count("ask to notify") == 1)
        await refreshed(model)
        #expect(model.awaitedWorld == "Sting" && outside.count("notify Sting is back") == 0)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(model.awaitedWorld == nil && outside.count("notify Sting is back") == 1)
        outside.available = []
        await refreshed(model)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(outside.count("notify Sting is back") == 1)
    }

    @Test func aFailedReadIsNotTheWorldComingBack() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        outside.unreadable = ["Sting"]
        await refreshed(model)
        #expect(model.awaitedWorld == "Sting" && outside.count("notify Sting is back") == 0)
    }

    @Test func openingAgainTellsToo() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        outside.available = ["Sting"]
        await model.open()
        #expect(model.awaitedWorld == nil && outside.count("notify Sting is back") == 1)
    }

    @Test func waitingCanBeTurnedOff() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        await model.tellWhenBack(false)
        outside.available = ["Sting"]
        await refreshed(model)
        #expect(model.awaitedWorld == nil && outside.count("notify Sting is back") == 0)
    }

    @Test func choosingAnotherWorldKeepsWaiting() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        model.selectedWorld = model.worlds[2]
        outside.available = ["Sting", "Peregrin [RP]"]
        await refreshed(model)
        #expect(outside.count("notify Sting is back") == 1 && model.selectedWorld?.id == "Peregrin [RP]")
    }

    @Test func onlyOneWorldIsWaitedFor() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        model.selectedWorld = model.worlds[0]
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == "Grond [EU]")
    }

    @Test func onlyAWorldThatIsDownCanBeWaitedFor() async {
        let model = await tests.opened()
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == nil && outside.count("ask to notify") == 0)
    }

    @Test func beingRefusedIsSaidAndEndsTheWait() async {
        outside.allowsNotifications = false
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == nil && model.notificationsAreOff)
        outside.allowsNotifications = true
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == "Sting" && !model.notificationsAreOff)
    }

    @Test func turningItOffBeforeAnsweringIsNotARefusal() async {
        outside.allowsNotifications = false
        let model = await openedWhileDown()
        outside.whileAskingToNotify = { await model.tellWhenBack(false) }
        await model.tellWhenBack(true)
        #expect(model.awaitedWorld == nil && !model.notificationsAreOff)
    }

    @Test func playingThereEndsTheWaitQuietly() async {
        tests.settings.keepOpen = true
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        outside.available = ["Sting"]
        await model.play()
        #expect(outside.count("start") == 1 && model.availability["Sting"] == true)
        await refreshed(model)
        #expect(model.awaitedWorld == nil && outside.count("notify Sting is back") == 0)
    }

    @Test func nothingIsToldOnceQuittingStarts() async {
        let model = await openedWhileDown()
        await model.tellWhenBack(true)
        outside.available = ["Sting"]
        outside.duringStatus = { model.isQuitting = true }
        await refreshed(model)
        #expect(outside.count("notify Sting is back") == 0)
        // Quitting can still be called off.
        outside.duringStatus = {}
        model.isQuitting = false
        await refreshed(model)
        #expect(outside.count("notify Sting is back") == 1)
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
        let model = await openedWhileDown()
        let before = try lines().count
        await refreshed(model)
        #expect(try lines().count == before)
        await model.tellWhenBack(true)
        await model.tellWhenBack(false)
        await model.tellWhenBack(true)
        await refreshed(model)
        outside.available = ["Sting"]
        await refreshed(model)
        outside.allowsNotifications = false
        outside.available = []
        await refreshed(model)
        await model.tellWhenBack(true)
        #expect(try lines().dropFirst(before) == [
            "Waiting for Sting to come back", "Stopped waiting for Sting", "Waiting for Sting to come back",
            "Sting is available", "Peregrin [RP] is unavailable", "Notification sent: Sting is back",
            "Sting is unavailable", "Waiting for Sting to come back", "Notifications aren't allowed", "Stopped waiting for Sting",
        ])
    }
}
