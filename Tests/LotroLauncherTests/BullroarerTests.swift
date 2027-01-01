import AppKit
import Foundation
import SwiftUI
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// SSG's test server, scripted. What happens there is written to the same events, starting with "br".
final class TestServer: @unchecked Sendable {
    var look: @Sendable () async throws -> Bool = { true }
    var isReachable = true, isOpen = true, newsFails = false, patchingIsOff = false
    /// What has to be downloaded each time it's asked.
    var plans: [BullroarerPlan?] = [nil]
    var planError, installError, deletionError, beginError, endError: (any Error)?
    var results: [UpdateResult] = [.upToDate], missing: [[String]] = [[]]
    var pendingPreview = false
    var state = BackupStore.State()
    var exists = false, isSessionOpen = false
    /// Runs in the middle of a download.
    var duringInstall: @Sendable () async throws -> Void = {}

    private func next<T>(_ list: ReferenceWritableKeyPath<TestServer, [T]>) -> T { self[keyPath: list].count > 1 ? self[keyPath: list].removeFirst() : self[keyPath: list][0] }

    static func plan(_ reason: BullroarerPlan.Reason = .first, remaining: Int = 100) -> BullroarerPlan {
        BullroarerPlan(reason: reason, files: RepairTests.plan(["client_mesh.dat"]), downloadSize: remaining)
    }

    func services(_ outside: Outside) -> BullroarerServices {
        BullroarerServices(
            look: { outside.note("br look"); return try await self.look() },
            game: { self.game($0, outside) },
            plan: { _, missing in
                outside.note("br plan" + missing.map { " \($0)" }.joined())
                if let error = self.planError { throw error }
                return missing.isEmpty ? self.next(\.plans) : Self.plan(.missing)
            },
            install: { _, _, onProgress in
                outside.note("br install")
                self.exists = true
                onProgress(5)
                try await self.duringInstall()
                if let error = self.installError { throw error }
            },
            finish: { outside.note("br finish") },
            exists: { self.exists },
            size: { 47_000_000_000 },
            delete: {
                outside.note("br delete")
                if let error = self.deletionError { throw error }
                self.exists = false
            },
            beginSettings: {
                outside.note("br settings saved")
                if let error = self.beginError { throw error }
                self.isSessionOpen = true
            },
            endSettings: {
                guard self.isSessionOpen else { return }
                outside.note("br settings back")
                if let error = self.endError { throw error }
                self.isSessionOpen = false
            }
        )
    }

    private func game(_ normal: LauncherServices, _ outside: Outside) -> LauncherServices {
        var services = normal
        services.datacenter = {
            guard self.isReachable else { throw URLError(.timedOut) }
            let world = World(id: "Bullroarer", statusURL: URL(string: "https://gls-bullroarer.lotro.com/s")!, chatServer: "b")
            return Datacenter(worlds: [world], authServer: URL(string: "https://gls-bullroarer.lotro.com/a")!, patchServer: "b:1", configURL: URL(string: "https://gls-bullroarer.lotro.com/c")!)
        }
        services.config = { _ in LauncherConfig(["URL.BannerSource": "http://live.lotro.com/beta.png", "DisablePatch": self.patchingIsOff ? "true" : "false"]) }
        services.status = { _ in outside.note("br status"); return self.isOpen ? WorldStatus(loginServers: ["b"], queueURLs: [], nowServing: 0) : nil }
        services.news = { _, language in
            if self.newsFails { throw URLError(.timedOut) }
            return [NewsItem(id: "b", title: "Test \(language)", link: URL(string: "https://forums.lotro.com")!, date: .distantPast, summary: "")]
        }
        services.login = { server, name, _ in
            outside.note("br login \(name) \(server.host()!)")
            return Session(ticket: "B", subscriptions: outside.subscriptions)
        }
        services.preview = { _, _ in outside.note("br preview"); return self.pendingPreview }
        services.update = { server, _, _, onProgress in
            outside.note("br update \(server)")
            outside.progress.forEach(onProgress)
            return self.next(\.results)
        }
        services.backupState = { self.state }
        services.recover = { outside.note("br recover"); return self.state }
        services.missingFiles = { _, _ in self.next(\.missing) }
        services.startGame = { outside.note("br start"); outside.requests.append($0); await outside.duringStart(); return outside.next(\.starts) }
        return services
    }
}

@MainActor @Suite struct BullroarerTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }
    var server: TestServer { tests.outside.testServer }

    /// Ready to play, with the test server's state known.
    func opened() async -> LauncherModel {
        let model = await tests.opened()
        await model.lookAtBullroarer(ifOlderThan: 0)
        return model
    }

    /// What happened since Bullroarer was chosen.
    func chosen() async -> (LauncherModel, events: () -> [String]) {
        let model = await opened()
        await model.warming?.value
        await model.refreshingScreens?.value
        let before = outside.events.count
        await model.chooseWorld("Bullroarer")
        await model.loadingNews?.value
        return (model, { Array(outside.events.dropFirst(before)) })
    }

    // MARK: Choosing it

    @Test func itsOwnGameIsUpdatedAndPlayed() async throws {
        tests.settings.lastWorld = "Peregrin"
        let model = await opened(), live = model.news
        #expect(!model.isBullroarer && model.chosenWorld == "Peregrin [RP]")
        let before = outside.events.count
        await model.chooseWorld("Bullroarer")
        await model.loadingNews?.value
        #expect(model.isBullroarer && model.phase == .ready && model.chosenWorld == "Bullroarer" && model.isChosenWorldUp == true)
        #expect(model.news.map(\.title) == ["Test english"] && model.links.banner?.lastPathComponent == "beta.png")
        #expect(model.status.sentence == "Ready to play on Bullroarer.")
        await model.play()
        let request = try #require(outside.requests.first)
        #expect(request.world.id == "Bullroarer" && request.authServer.host() == "gls-bullroarer.lotro.com" && request.session.ticket == "B" && request.language == .english)
        #expect(outside.events.dropFirst(before).filter { $0.hasPrefix("br") } == ["br recover", "br plan", "br update b:1", "br finish", "br login me gls-bullroarer.lotro.com", "br status", "br settings saved", "br start", "br settings back"])
        #expect(!outside.events.dropFirst(before).contains { $0.hasPrefix("login") || $0 == "start" || $0.hasPrefix("update") || $0 == "quit" })
        await model.chooseWorld("Sting")
        #expect(!model.isBullroarer && model.phase == .ready && model.chosenWorld == "Sting" && model.news == live && model.links.banner?.lastPathComponent == "en.png")
        // The normal game's check still counts.
        #expect(!outside.events.dropFirst(before).contains { $0.hasPrefix("update") })
    }

    /// Its updates come at any time, unlike the normal game's.
    @Test func itIsCheckedAgainAfterAnHour() async {
        let (model, events) = await chosen()
        func checks() -> Int { events().filter { $0 == "br update b:1" }.count }
        outside.clock += 59 * 60
        await model.play()
        #expect(checks() == 1)
        outside.clock += 2 * 60
        await model.play()
        #expect(checks() == 2 && events().filter { $0 == "br start" }.count == 2)
    }

    @Test func theLastWorldAndSubscriptionStayTheAccounts() async {
        outside.subscriptions.append(Subscription(id: "S2", title: "Two"))
        tests.settings.accountID = "id me"
        tests.settings["id me"] = AccountChoices(world: "Sting", subscription: "S1")
        let (model, _) = await chosen()
        await model.play()
        #expect(model.phase == .chooseSubscription(outside.subscriptions), "The other game's choice says nothing here")
        await model.choose(outside.subscriptions[1])
        #expect(outside.requests.map(\.subscription.id) == ["S2"])
        await model.play()
        #expect(outside.requests.map(\.subscription.id) == ["S2", "S2"], "It isn't asked twice in a row")
        #expect(tests.settings["id me"] == AccountChoices(world: "Sting", subscription: "S1"))
        #expect(await tests.opened().chosenWorld == "Sting", "The launcher never opens with Bullroarer")
    }

    @Test func signingInNeverStartsIt() async {
        outside.iniWorld = "Bullroarer"
        outside.unlockError = .unusable
        let (model, events) = await chosen()
        await model.play()
        #expect(model.phase == .needsSignIn(message: "The saved password couldn't be read. Enter it again.") && !model.signInStartsGame)
        await model.signIn(username: "me", password: "pw", remember: true)
        #expect(model.phase == .ready && model.isBullroarer && !events().contains("br start"))
    }

    @Test func aTicketFromOneServerIsNotSentToTheOther() async {
        outside.saved = nil
        tests.settings.playsAfterSignIn = false
        let model = await opened()
        await model.signIn(username: "guest", password: "x", remember: false)
        #expect(model.phase == .ready)
        await model.chooseWorld("Bullroarer")
        #expect(model.phase == .needsSignIn(message: nil))
        model.leaveBullroarer()
        #expect(model.phase == .ready && model.accountName == "guest")
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T"])
    }

    /// Renewing the ticket for one server says nothing about the other's.
    @Test func bothTicketsAreRenewedOnTheirOwn() async {
        outside.saved = nil
        tests.settings.playsAfterSignIn = false
        let model = await opened()
        await model.signIn(username: "guest", password: "x", remember: false)
        await model.chooseWorld("Bullroarer")
        outside.clock += 1
        await model.signIn(username: "guest", password: "x", remember: false)
        outside.clock += 3601
        var playing: Task<Void, Never>?
        outside.duringRenewal = {
            guard playing == nil else { return }
            model.leaveBullroarer()
            playing = Task { await model.play() }
            for _ in 0..<50 { await Task.yield() }
        }
        await model.keepSignedIn()
        await playing?.value
        #expect(outside.events.filter { $0.hasPrefix("renew") } == ["renew B", "renew T"] && outside.requests.map(\.session.ticket) == ["T+"])
    }

    @Test func aRefusalIsRememberedBesideTheOtherServers() async {
        outside.saved = nil
        tests.settings.playsAfterSignIn = false
        let model = await opened()
        await model.signIn(username: "guest", password: "x", remember: false)
        outside.renewError = .rejected(message: "Expired")
        outside.clock += 3601
        await model.keepSignedIn()
        await model.chooseWorld("Bullroarer")
        await model.signIn(username: "guest", password: "x", remember: false)
        outside.clock += 3601
        await model.keepSignedIn()
        #expect(outside.events.count { $0.hasPrefix("renew") } == 2)
        model.leaveBullroarer()
        outside.renewError = .unreachable
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && outside.requests.isEmpty)
    }

    @Test func anotherAccountChosenThereBringsItsOwnWorld() async throws {
        outside.logins.append(Credentials(username: "you", password: "pw2"))
        tests.settings.accountID = "id me"
        tests.settings["id me"].world = "Sting"
        tests.settings["id you"].world = "Peregrin [RP]"
        let (model, _) = await chosen()
        model.switchAccount(to: try #require(model.accounts.first { $0.username == "you" }))
        #expect(model.isBullroarer && model.phase == .ready)
        model.leaveBullroarer()
        #expect(model.chosenWorld == "Peregrin [RP]" && model.accountName == "you")
    }

    @Test func onlyAServerThatIsUpCanBeChosen() async {
        for answer in [{ false }, { throw URLError(.timedOut) }, { throw ServerError(reason: "nonsense") }] as [@Sendable () async throws -> Bool] {
            server.look = answer
            let model = await opened()
            #expect(!model.canChooseBullroarer && model.phase == .ready)
            await model.chooseWorld("Bullroarer")
            #expect(!model.isBullroarer)
        }
        server.look = { true }
        #expect(await opened().canChooseBullroarer)
        #expect(!(await tests.opened().canChooseBullroarer), "Not before it was asked")
    }

    @Test func itIsAskedAlongWithTheOtherWorlds() async {
        let model = tests.model()
        outside.duringStatus = { await model.lookAtBullroarer(ifOlderThan: 300) }
        #expect(model.bullroarer.isUp == nil)
        await model.open()
        #expect(model.bullroarer.isUp == true && outside.count("br look") == 1)
        outside.duringStatus = {}
        await model.lookAtBullroarer(ifOlderThan: 300)
        #expect(outside.count("br look") == 1, "Its answer is still new")
    }

    /// Only the other worlds tell whether the problem is Bullroarer's, so it's asked again once they've answered.
    @Test func anEarlyNoIsCheckedAgain() async {
        server.look = { false }
        let model = tests.model()
        outside.duringStatus = { await model.lookAtBullroarer(ifOlderThan: 300) }
        await model.open()
        outside.duringStatus = {}
        #expect(model.bullroarer.isUp == false && tests.settings.bullroarer.closedSince == nil)
        await model.lookAtBullroarer(ifOlderThan: 300)
        #expect(tests.settings.bullroarer.closedSince == outside.clock)
        let looks = outside.count("br look")
        await model.lookAtBullroarer(ifOlderThan: 300)
        #expect(outside.count("br look") == looks)
    }

    @Test func aSlowServerHoldsNothingUp() async {
        server.look = { try await Task.sleep(for: .seconds(60)); return true }
        let model = tests.model(), watching = Task { await model.watchBullroarer() }
        await model.open()
        #expect(model.phase == .ready)
        while !outside.events.contains("br look") { await Task.yield() }
        await model.refreshWorlds(ifOlderThan: 0)
        await model.play()
        #expect(outside.count("start") == 1)
        watching.cancel()
        await watching.value
    }

    @Test func theOtherWorldsAreStillWatchedWhileItIsChosen() async {
        let (model, _) = await chosen()
        outside.available = ["Peregrin [RP]"]
        outside.clock += 600
        await model.refreshWorlds(ifOlderThan: 300)
        #expect(model.availability["Sting"] == false && model.isBullroarer && model.phase == .ready && model.outage == nil)
        #expect(outside.count("ask to notify") == 0)
    }

    @Test func aServerThatClosesMeanwhileIsSaidSo() async {
        let (model, _) = await chosen()
        server.isOpen = false
        await model.play()
        #expect(model.phase == .error("\("Bullroarer") isn't available right now.") && model.outage?.line == "Bullroarer is down.")
        #expect(!outside.events.contains("br settings saved"))
        model.leaveBullroarer()
        #expect(model.phase == .ready && !model.isBullroarer)
    }

    @Test func aServerThatSaysNothingAnymoreCanBeLeftOrTriedAgain() async {
        server.isReachable = false
        let (model, _) = await chosen()
        #expect(model.phase == .error("Bullroarer's server isn't answering. It may have closed."))
        server.isReachable = true
        await model.retry()
        #expect(model.phase == .ready && model.isBullroarer)
        server.isReachable = false
        await model.checkForUpdates()
        model.leaveBullroarer()
        #expect(model.phase == .ready && model.chosenWorld == "Sting")
    }

    @Test func withoutItsNewsTheListIsEmpty() async {
        server.newsFails = true
        let (model, _) = await chosen()
        #expect(model.phase == .ready && model.news.isEmpty)
    }

    @Test func whatIsForTheNormalGameWaitsUntilItIsChosenAgain() async throws {
        let (model, events) = await chosen()
        #expect(!model.canCheckFiles && !model.canChangeLanguage && !model.hasBackup)
        await model.checkFiles()
        await model.repair()
        await model.openOfficialLauncher()
        await model.restoreBackup()
        #expect(try await model.planLanguage(.german) == nil)
        #expect(events().allSatisfy { $0.hasPrefix("br") })
        #expect(model.phase == .ready)
    }

    // MARK: Setting it up

    @Test func withoutItsFilesThePersonIsAskedAndCanDecline() async {
        server.plans = [TestServer.plan()]
        let (model, events) = await chosen()
        #expect(model.phase == .bullroarerNeeded(TestServer.plan()) && !events().contains("br install"))
        #expect(model.status.words.title == "Download Bullroarer (100 bytes)?")
        #expect(model.status.words.detail?.english.contains("SSG's test server, with its own characters") == true)
        #expect(!model.offersPlay)
        model.leaveBullroarer()
        #expect(model.phase == .ready && model.chosenWorld == "Sting" && !events().contains("br install"))
    }

    @Test func afterTheDownloadItIsUpdatedAndReady() async {
        server.plans = [TestServer.plan(remaining: 60)]
        let (model, events) = await chosen()
        let seen = await tests.phases(of: model) { await model.downloadBullroarer() }
        #expect(seen.contains(.downloadingBullroarer(done: 5, total: 100)) && model.phase == .ready)
        #expect(events() == ["br recover", "br plan", "br install", "br update b:1", "br finish"])
        #expect(model.bullroarer.hasFiles)
    }

    @Test func aCompleteDownloadIsNotAskedAbout() async {
        server.plans = [TestServer.plan(remaining: 0)]
        let (model, events) = await chosen()
        #expect(model.phase == .ready && events().contains("br install"))
    }

    @Test func cancellingGoesBackAndGoesOnLater() async {
        server.plans = [TestServer.plan(), TestServer.plan(remaining: 40)]
        server.duringInstall = { try await Task.sleep(for: .seconds(60)) }
        let (model, _) = await chosen(), work = Task { await model.downloadBullroarer() }
        while model.phase != .downloadingBullroarer(done: 5, total: 100) { await Task.yield() }
        #expect(!model.canDeleteBullroarer && !model.phase.usesGameFiles)
        model.cancelFiles()
        await work.value
        #expect(model.phase == .ready && model.chosenWorld == "Sting" && model.bullroarer.hasFiles && !outside.events.contains("br update b:1"))
        await model.chooseWorld("Bullroarer")
        #expect(model.phase == .bullroarerNeeded(TestServer.plan(remaining: 40)))
    }

    @Test func aFailedDownloadCanBeTriedAgainOrLeft() async {
        server.plans = [TestServer.plan()]
        server.installError = ServerError(reason: "No space.")
        let (model, _) = await chosen()
        await model.downloadBullroarer()
        #expect(model.phase == .bullroarerFailed(TestServer.plan(), "No space.") && !model.offersPlay)
        #expect(model.status.words.detail == "No space. Your normal game isn't affected.")
        server.installError = nil
        await model.retry()
        #expect(model.phase == .ready && outside.count("br install") == 2)
    }

    @Test func aRefusedUpdateOffersTheDownloadAgain() async {
        server.plans = [nil, TestServer.plan(.outdated)]
        server.results = [.failed(PatchOutputParser.dataRefused), .upToDate]
        let (model, _) = await chosen()
        #expect(model.phase == .bullroarerNeeded(TestServer.plan(.outdated)))
        await model.downloadBullroarer()
        #expect(model.phase == .ready)
    }

    @Test func aFailedUpdateIsNeverPlayedAndReadsTheServersAgain() async {
        server.results = [.failed("Reason."), .upToDate]
        let (model, events) = await chosen()
        #expect(model.phase == .updateFailed("Reason.") && !model.offersPlay)
        await model.retry()
        #expect(model.phase == .ready && events().count { $0 == "br recover" } == 2)
    }

    @Test func filesThatThePatcherDeletedAreOfferedAgain() async {
        server.missing = [[RepairTests.mesh], []]
        let (model, events) = await chosen()
        #expect(model.phase == .bullroarerNeeded(TestServer.plan(.missing)) && events().contains("br plan client_mesh.dat"))
        await model.downloadBullroarer()
        #expect(model.phase == .ready)
    }

    /// After a crash there's no backup to choose, so the update simply goes on.
    @Test func anInterruptedUpdateGoesOnByItself() async {
        server.state = tests.damaged
        server.results = [.failed("Reason.")]
        tests.settings.askBeforeUpdating = true
        let (model, events) = await chosen()
        #expect(events() == ["br recover", "br plan", "br update b:1", "br plan"] && !model.offersPlay)
    }

    @Test func anUpdateIsAskedAboutIfThePersonWantsThat() async {
        tests.settings.askBeforeUpdating = true
        server.pendingPreview = true
        let (model, events) = await chosen()
        #expect(model.phase == .updateAvailable && !events().contains("br update b:1"))
        await model.acceptUpdate()
        #expect(model.phase == .ready)
    }

    @Test func withoutThePatcherItCannotBePlayed() async {
        server.patchingIsOff = true
        let (model, _) = await chosen()
        #expect(model.phase == .error("LOTRO's updates are turned off right now. Try again later."))
    }

    // MARK: The settings that both games use

    @Test func withoutACopyOfTheSettingsItDoesNotStart() async {
        server.beginError = CocoaError(.fileWriteNoPermission)
        let (model, events) = await chosen()
        await model.play()
        #expect(model.phase == .error("Bullroarer wasn't started, because a copy of your normal game settings couldn't be saved first.") && !events().contains("br start"))
    }

    @Test func theSettingsAreBackOnlyAfterTheGame() async {
        outside.processes = [.none]
        outside.duringStart = { [outside] in outside.processes = [.game, .game, .game, .none] }
        outside.duringPause = { [outside] _ in outside.note("wait"); await Task.yield() }
        let (model, events) = await chosen()
        await model.play()
        let back = events().firstIndex(of: "br settings back"), last = events().lastIndex(of: "wait")
        #expect(back != nil && last != nil && back! > last! && model.phase == .ready)
    }

    @Test func aGameThatClosesAtOnceBringsThemBackToo() async {
        outside.starts = [.exitedEarly]
        let (model, _) = await chosen()
        await model.play()
        #expect(model.phase == .error("The game closed right after it started.") && !server.isSessionOpen)
    }

    /// A crash of the launcher, or a game that took too long, leaves them for later.
    @Test func theNormalGameNeverStartsWithTheOthersSettings() async {
        server.isSessionOpen = true
        server.endError = CocoaError(.fileWriteNoPermission)
        let model = await tests.opened()
        #expect(model.phase == .ready, "It's no reason not to open")
        await model.play()
        #expect(model.phase == .error("LOTRO wasn't started, because your game settings from before Bullroarer couldn't be put back. \(Message(CocoaError(.fileWriteNoPermission)))"))
        #expect(!outside.events.contains("start"))
        server.endError = nil
        await model.retry()
        await model.play()
        #expect(outside.count("start") == 1 && !server.isSessionOpen)
    }

    @Test func theyAreBackBeforeTheOfficialLauncherOpens() async {
        let model = await tests.opened()
        server.isSessionOpen = true
        server.endError = CocoaError(.fileWriteNoPermission)
        await model.openOfficialLauncher()
        #expect(!outside.events.contains("official"))
        server.endError = nil
        await model.open()
        #expect(!server.isSessionOpen)
    }

    // MARK: Deleting

    @Test func deletingGoesBackToTheNormalGame() async throws {
        server.exists = true
        let (model, _) = await chosen()
        #expect(model.canDeleteBullroarer)
        try await model.deleteBullroarer()
        #expect(model.phase == .ready && !model.isBullroarer && !model.bullroarer.hasFiles && !model.canDeleteBullroarer)
    }

    @Test func itCanBeDeletedWhileTheServersAreDown() async throws {
        server.exists = true
        server.look = { false }
        outside.serverProblem = ServerError(reason: "503")
        let model = await opened()
        #expect(model.phase == .offline && model.canDeleteBullroarer)
        server.deletionError = BackupError.busy
        await #expect(throws: BackupError.self) { try await model.deleteBullroarer() }
        #expect(model.canDeleteBullroarer)
        server.deletionError = nil
        try await model.deleteBullroarer()
        #expect(!model.canDeleteBullroarer && model.phase == .offline)
    }

    @Test func afterTheServerClosedDeletingIsOfferedOnce() async {
        server.exists = true
        let model = await opened()
        func look(after seconds: TimeInterval) async {
            outside.clock += seconds
            await model.lookAtBullroarer(ifOlderThan: 0)
        }
        server.look = { false }
        await look(after: 60)
        #expect(!model.offersBullroarerDeletion, "It may be back in a moment")
        await look(after: 3600)
        #expect(model.offersBullroarerDeletion)
        model.show(.playing)
        #expect(!model.offersBullroarerDeletion, "Not now")
        model.show(.ready)
        model.bullroarer.keepFiles()
        await look(after: 90_000)
        #expect(!model.offersBullroarerDeletion)
        // The launcher may not be open when it closes.
        server.look = { true }
        await look(after: 60)
        server.look = { false }
        await look(after: 60)
        outside.clock += 90_000
        #expect(await opened().offersBullroarerDeletion)
    }

    @Test func aServerThatOnlyCannotBeReachedHasNotClosed() async {
        server.exists = true
        let model = await opened()
        func offers(_ look: @escaping @Sendable () async throws -> Bool, after seconds: TimeInterval) async -> Bool {
            server.look = look
            for wait in [60, seconds] {
                outside.clock += wait
                await model.lookAtBullroarer(ifOlderThan: 0)
            }
            defer { model.bullroarer.hear(.open, now: outside.clock, isRestFine: true) }
            return model.offersBullroarerDeletion
        }
        #expect(!(await offers({ throw URLError(.timedOut) }, after: 4000)))
        #expect(!(await offers({ throw URLError(.serverCertificateUntrusted) }, after: 200_000)))
        #expect(await offers({ throw URLError(.timedOut) }, after: 90_000), "A whole day is long enough")
        outside.isOnline = false
        #expect(!(await offers({ throw URLError(.timedOut) }, after: 90_000)))
        outside.isOnline = true
        outside.available = []
        await model.refreshWorlds(ifOlderThan: 0)
        #expect(!(await offers({ false }, after: 90_000)), "All of LOTRO is down")
    }

    @Test func withoutFilesNothingIsOffered() async {
        let model = await opened()
        server.look = { false }
        await model.lookAtBullroarer(ifOlderThan: 0)
        outside.clock += 9000
        await model.lookAtBullroarer(ifOlderThan: 0)
        #expect(!model.offersBullroarerDeletion && !model.canDeleteBullroarer)
    }

    // MARK: The window

    func worldMenu(_ model: LauncherModel) -> [NSMenuItem] {
        let menu = NSHostingMenu(rootView: WorldPicker(model: model).labelsHidden().pickerStyle(.inline))
        menu.update()
        // On its own, a list like this has a line above and below.
        return Array(menu.items.trimmingPrefix(while: \.isSeparatorItem).reversed().trimmingPrefix(while: \.isSeparatorItem).reversed())
    }

    @Test func theMenuSaysThatItIsStillBeingChecked() async throws {
        let item = try #require(worldMenu(await tests.opened()).last)
        #expect(item.title == "Bullroarer (checking…)" && !item.isEnabled)
    }

    /// It can't be chosen until the normal game is checked, even if its server has already answered.
    @Test func theMenuSaysWhyItCannotBeChosenYet() async throws {
        let model = await opened()
        model.show(.checking)
        let item = try #require(worldMenu(model).last)
        #expect(item.title == "Bullroarer (checking…)" && !item.isEnabled)
        #expect(try await hasSpinner(model))
        model.show(.ready)
        #expect(worldMenu(model).last?.title == "Bullroarer")
        #expect(try await !hasSpinner(model))
    }

    func hasSpinner(_ model: LauncherModel) async throws -> Bool {
        await TestWindow.waitForTurn()
        defer { TestWindow.isOpen = false }
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 600, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FooterView(model: model))
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        func find(_ view: NSView) -> Bool { view is NSProgressIndicator || view.subviews.contains(where: find) }
        return window.contentView.map(find) ?? false
    }

    @Test func itStandsApartAtTheEndOfTheWorldMenu() async throws {
        let model = await opened()
        let items = worldMenu(model)
        #expect(items.map { $0.isSeparatorItem ? "-" : $0.title } == ["Grond [EU] (unavailable)", "Sting", "Peregrin [RP]", "-", "Bullroarer"])
        #expect(items.last?.isEnabled == true)
        server.look = { false }
        await model.lookAtBullroarer(ifOlderThan: 0)
        let closed = try #require(worldMenu(model).last)
        #expect(closed.title == "Bullroarer (unavailable)" && !closed.isEnabled)
    }

    @Test func theWindowSaysThatItIsBullroarer() async throws {
        let accessibility = AccessibilityTests(), label = "Bullroarer, SSG's test server"
        let (model, _) = await chosen()
        #expect(try await accessibility.elements(of: MainView(model: model)).contains { $0.label.contains(label) || $0.value.contains(label) })
        model.leaveBullroarer()
        #expect(try await !accessibility.elements(of: MainView(model: model)).contains { $0.label.contains(label) || $0.value.contains(label) })
    }

    @Test func everyStateHasAWayOut() async throws {
        let (model, _) = await chosen(), plan = TestServer.plan()
        for (phase, buttons) in [(LauncherModel.Phase.bullroarerNeeded(plan), ["Not Now", "Download"]), (.bullroarerFailed(plan, "R."), ["Not Now", "Try Again"]), (.error("R."), ["Not Now", "Try Again"]),
                                 (.updateFailed("R."), ["Not Now", "Try Again"]), (.patchServerSilent, ["Not Now", "Try Again"]), (.updateAvailable, ["Not Now", "Update"]),
                                 (.needsSignIn(message: nil), ["Not Now", "Sign In"]), (.downloadingBullroarer(done: 1, total: 2), ["Cancel"])] {
            model.show(phase)
            #expect(try await AccessibilityTests().elements(of: FooterView(model: model)).filter { $0.role == "AXButton" }.map(\.label) == buttons, "\(phase)")
        }
    }

    @Test func theQuestionsKeepTheFilesUnlessToldOtherwise() {
        let own = deletionQuestion(47_000_000_000), closed = closedQuestion(47_000_000_000)
        #expect(own.messageText == "Delete Bullroarer's files (47 GB)?" && own.buttons.map(\.keyEquivalent) == ["\r", "\u{1b}"])
        #expect(closed.buttons.map(\.title) == ["Keep", "Delete"] && closed.buttons.map(\.keyEquivalent) == ["\r", ""])
    }

    @Test func voiceOverSaysWhatHappens() async {
        let plan = TestServer.plan()
        func said(_ old: LauncherModel.Phase, _ new: LauncherModel.Phase) -> String? {
            Announcement(from: Status(phase: old, world: "Bullroarer", isBullroarer: true), to: Status(phase: new, world: "Bullroarer", isBullroarer: true)).map { ($0.interrupts ? "! " : "") + $0.text.english }
        }
        #expect(said(.checking, .ready) == "Ready to play on Bullroarer.")
        #expect(said(.checking, .bullroarerNeeded(plan))?.hasPrefix("Download Bullroarer (100 bytes)? It's SSG's test server") == true)
        #expect(said(.bullroarerNeeded(plan), .downloadingBullroarer(done: 0, total: 2)) == "Downloading Bullroarer")
        #expect(said(.downloadingBullroarer(done: 0, total: 2), .downloadingBullroarer(done: 1, total: 2)) == nil)
        #expect(said(.downloadingBullroarer(done: 1, total: 2), .bullroarerFailed(plan, "R.")) == "! Bullroarer isn't ready. R. Your normal game isn't affected.")
        #expect(said(.downloadingBullroarer(done: 1, total: 2), .updating(PatchProgress())) == "Updating Bullroarer")
    }
}
