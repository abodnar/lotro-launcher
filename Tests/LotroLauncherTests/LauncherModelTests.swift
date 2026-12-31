import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// The outside world, scripted. Everything that happens is written to `events`.
final class Outside: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var recoveryFails = false
    var previewFails = false
    var patchingIsOff = false
    var previewIsSilent = false
    var launcherFails = false
    var whileLoading: () -> Void = {}
    /// Runs in the middle of a preview or an update.
    var duringCheck: @MainActor () async -> Void = {}
    var duringLogin: @MainActor () async -> Void = {}
    var news = [NewsItem(id: "1", title: "News", link: URL(string: "https://www.lotro.com")!, date: .distantPast, summary: "")]
    func note(_ event: String) { lock.withLock { log.append(event) } }
    var events: [String] { lock.withLock { log } }
    func count(_ event: String) -> Int { events.count { $0 == event } }

    var processes: [GameProcess] = [.none]
    var results: [UpdateResult] = [.upToDate]
    var starts: [GameRunner.StartResult] = [.running]
    var fronts = [true]
    var duringStart: @MainActor () async -> Void = {}
    var progress: [PatchProgress] = []
    /// Runs once an update has reported its progress.
    var afterProgress: @MainActor () async -> Void = {}
    var canStop = true
    /// Whether a patcher from an earlier launch is stuck.
    var leftover: @MainActor () async throws -> Bool = { false }
    var pendingPreview = false
    var backup = BackupStore.State()
    /// What restoring the backup does, if not that.
    var restoreResult: UpdateResult = .upToDate
    var restoreError: (any Error)?
    /// The saved passwords.
    var logins = [Credentials(username: "me", password: "pw")]
    /// For tests with one account.
    var saved: Credentials? {
        get { logins.first }
        set { logins = newValue.map { [$0] } ?? [] }
    }
    var savingFails = false
    var unlockError: CredentialError?
    var duringUnlock: @MainActor () async -> Void = {}
    var loginError: LoginError?
    /// Why a ticket can't be renewed.
    var renewError: LoginError?
    var duringRenewal: @MainActor () async -> Void = {}
    var ticket = "T"
    var activity: ActivityLog?
    var subscriptions = [Subscription(id: "S1", title: "One")]
    var positions: [Int] = []
    var queueHangs = false
    var isOnline = true
    var available: Set<String> = ["Sting", "Peregrin [RP]"]
    /// Why the server information can't be loaded, while this Mac's own connection works.
    var serverProblem: (any Error)?
    var duringServerCheck: @MainActor () async -> Void = {}
    /// Worlds whose status can't be read, which isn't the same as being down.
    var unreadable: Set<String> = []
    /// Runs once a world's status is known, but before it's handed over.
    var duringStatus: @MainActor () async -> Void = {}
    var allowsNotifications = true
    var whileAskingToNotify: @MainActor () async -> Void = {}
    var duringPause: @Sendable (Duration) async throws -> Void = { _ in await Task.yield() }
    var iniWorld: String?
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var requests: [LaunchRequest] = []
    var installed = [GameLanguage.english]
    var languageError: (any Error)?
    /// Runs in the middle of a language download.
    var duringLanguage: @Sendable () async throws -> Void = {}
    var preferencesFail = false
    /// The data files that are missing after each update.
    var missing: [[String]] = [[]]
    /// What each look at the data files finds.
    var reports = [GameDataReport()]
    var checkError: (any Error)?
    var planError: (any Error)?
    var repairError: (any Error)?
    /// Runs in the middle of reading or downloading data files.
    var duringFiles: @Sendable () async throws -> Void = {}
    /// Whether the patcher really changes the language. It says so either way.
    var patcherKnowsLanguage = true

    let testServer = TestServer()

    func reachServers() throws {
        guard isOnline else { throw URLError(.notConnectedToInternet) }
        if let serverProblem { throw serverProblem }
    }

    func next<T>(_ list: ReferenceWritableKeyPath<Outside, [T]>) -> T {
        lock.withLock { self[keyPath: list].count > 1 ? self[keyPath: list].removeFirst() : self[keyPath: list][0] }
    }
}

struct FakeCredentials: CredentialStore {
    let outside: Outside
    private func account(_ credentials: Credentials) -> SavedAccount { SavedAccount(id: "id \(credentials.username.lowercased())", username: credentials.username) }
    func accounts() -> [SavedAccount] { outside.logins.map(account).sorted { $0.username < $1.username } }
    func save(_ credentials: Credentials) throws -> SavedAccount {
        outside.note("save")
        if outside.savingFails { throw CredentialError.unusable }
        outside.logins.removeAll { account($0).isNamed(credentials.username) }
        outside.logins.append(credentials)
        return account(credentials)
    }
    func unlock(_ account: SavedAccount, reason: String) async throws -> Credentials {
        outside.note("unlock")
        let saved = outside.logins.first { account.isNamed($0.username) }!
        await outside.duringUnlock()
        if let error = outside.unlockError { throw error }
        return saved
    }
    func delete(_ account: SavedAccount) throws { outside.note("delete"); outside.logins.removeAll { account.isNamed($0.username) } }
    func deleteAll() throws { outside.note("delete all"); outside.logins = [] }
}

@MainActor @Suite struct LauncherModelTests {
    let outside = Outside()
    let settings = LauncherSettings(store: UserDefaults(suiteName: FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)").path)!)

    func world(_ name: String) -> World { World(id: name, statusURL: URL(string: "https://gls.lotro.com/\(name.count)")!, chatServer: "c") }

    func model(locate: @escaping () throws(LocateError) -> GameInstall = { GameInstall(wine: URL(filePath: "/w"), bottleName: "LOTRO", gameFolder: URL(filePath: "/g")) }) -> LauncherModel {
        let outside = outside
        let worlds = [world("Grond [EU]"), world("Sting"), world("Peregrin [RP]")]
        let status = WorldStatus(loginServers: ["l"], queueURLs: [], nowServing: 0)
        let services = LauncherServices(
            datacenter: {
                try outside.reachServers()
                return Datacenter(worlds: worlds, authServer: URL(string: "https://gls.lotro.com/a")!, patchServer: "p:1", configURL: URL(string: "https://gls.lotro.com/c")!)
            },
            config: { _ in LauncherConfig(["DisablePatch": outside.patchingIsOff ? "true" : "false", "URL.Support": "https://help.standingstonegames.com", "URL.Account": "https://my.example/?l={lang}", "URL.BannerSource": "http://live.lotro.com/{lang}.png"]) },
            status: {
                outside.note("status \($0.id)")
                outside.whileLoading()
                let isUnreadable = outside.unreadable.contains($0.id), isAvailable = outside.available.contains($0.id)
                await outside.duringStatus()
                if isUnreadable || !outside.isOnline { throw URLError(.timedOut) }
                return isAvailable ? status : nil
            },
            checkServers: {
                outside.note("check servers")
                await outside.duringServerCheck()
                try outside.reachServers()
            },
            isOnline: { outside.note("check online"); return outside.isOnline },
            news: { _, language in outside.note("news \(language)"); return outside.news },
            lastPlayedWorld: { outside.iniWorld },
            login: { _, username, password in
                outside.note("login \(username) \(password.revealed)")
                await outside.duringLogin()
                if let error = outside.loginError { throw error }
                return Session(ticket: outside.ticket, subscriptions: outside.subscriptions)
            },
            renew: { session, _ in
                outside.note("renew \(session.ticket)")
                await outside.duringRenewal()
                if let error = outside.renewError { throw error }
                return Session(ticket: session.ticket + "+", subscriptions: session.subscriptions)
            },
            queue: { _, onPosition in
                outside.positions.forEach(onPosition)
                if outside.queueHangs { try await Task.sleep(for: .seconds(60)) }
            },
            preview: { _, language in
                outside.note(language == .english ? "preview" : "preview \(language)")
                await outside.duringCheck()
                if outside.previewIsSilent { throw URLError(.cannotConnectToHost) }
                if outside.previewFails { throw ServerError(reason: "broken") }
                return outside.pendingPreview
            },
            update: { server, language, isRepair, onProgress in
                outside.note((isRepair ? "repair" : "update \(server)") + (language == .english ? "" : " \(language)"))
                await outside.duringCheck()
                outside.progress.forEach(onProgress)
                await outside.afterProgress()
                let result = outside.next(\.results)
                if result == .upToDate || result == .updated { (outside.backup.activity, outside.backup.gameMayHaveChanged) = (.idle, false) }
                return result
            },
            restore: {
                outside.note("restore")
                if let error = outside.restoreError { throw error }
                guard outside.restoreResult == .upToDate else { return outside.restoreResult }
                outside.backup = .init()
                return .upToDate
            },
            backupState: { outside.backup },
            recover: {
                outside.note("recover")
                if outside.recoveryFails { throw BackupError.busy }
                return outside.backup
            },
            expireBackup: { outside.note("expire") },
            stopSilentPatcher: { outside.note("stop silent"); return try await outside.leftover() },
            stopStuckPatcher: { outside.note("stop stuck"); return outside.canStop },
            gameProcess: { outside.next(\.processes) },
            startGame: { outside.note("start"); outside.requests.append($0); await outside.duringStart(); return outside.next(\.starts) },
            bringGameForward: { outside.note("front"); return outside.next(\.fronts) },
            openOfficialLauncher: {
                outside.note("official")
                if outside.launcherFails { throw ServerError(reason: "broken") }
            },
            warmGameLogic: { outside.note("warm") },
            refreshLoadingScreens: { _, language in outside.note(language == .english ? "screens" : "screens \(language)") },
            installedLanguages: { outside.installed },
            planLanguage: { from, to, _ in LanguagePlan(from: from, to: to, files: [], missing: [], leftovers: ["old"], mark: nil) },
            installLanguage: { plan, onProgress in
                outside.note("install \(plan.to)")
                onProgress(5)
                try await outside.duringLanguage()
                if let error = outside.languageError { throw error }
                outside.installed.append(plan.to)
            },
            isLanguagePatched: { _ in outside.patcherKnowsLanguage },
            removeOldLanguage: { plan in
                outside.note("remove \(plan.from)")
                outside.installed.removeAll { $0 == plan.from }
            },
            savePreferences: {
                outside.note("save preferences before \($0)")
                if outside.preferencesFail { throw CocoaError(.fileWriteNoPermission) }
            },
            missingFiles: { _, _ in outside.next(\.missing) },
            checkFiles: { names, language, _, onProgress in
                outside.note("check \(names?.joined(separator: " ") ?? "all")" + (language == .english ? "" : " \(language)"))
                onProgress(5, 10)
                try await outside.duringFiles()
                if let error = outside.checkError { throw error }
                return outside.next(\.reports)
            },
            planRepair: { names, _, _ in
                outside.note("plan \(names.joined(separator: " "))")
                if let error = outside.planError { throw error }
                return RepairTests.plan(names)
            },
            repairChoices: { _, _ in [RepairTests.plan(["client_sound.dat"]), RepairTests.plan(["client_map_1.dat"])] },
            installRepair: { plan, onProgress in
                outside.note("replace \(plan.names.joined(separator: " "))")
                onProgress(5)
                try await outside.duringFiles()
                if let error = outside.repairError { throw error }
                (outside.backup.activity, outside.backup.gameMayHaveChanged, outside.backup.unchecked) = (.damaged, true, plan.names)
            },
            finishRepair: { outside.note("finish repair"); outside.backup.unchecked = nil },
            allowNotifications: {
                outside.note("ask to notify")
                await outside.whileAskingToNotify()
                return outside.allowsNotifications
            },
            notify: { title, _ in outside.note("notify \(title)"); return outside.allowsNotifications },
            bullroarer: outside.testServer.services(outside),
            now: { outside.clock },
            pause: { try await outside.duringPause($0) }
        )
        return LauncherModel(services: { _ in services }, locate: locate, credentials: FakeCredentials(outside: outside), settings: settings, log: outside.activity, quit: { outside.note("quit") })
    }

    func opened() async -> LauncherModel {
        let model = model()
        await model.open()
        return model
    }

    var damaged: BackupStore.State {
        var state = BackupStore.State()
        state.activity = .damaged
        state.pending = .init(folder: "f", inode: 1, date: .distantPast)
        return state
    }

    // MARK: Opening

    @Test func opensReadyToPlay() async {
        let model = await opened()
        #expect(model.phase == .ready)
        #expect(model.savedUsername == "me")
        #expect(model.worlds.count == 3)
        #expect(model.availability == ["Grond [EU]": false, "Sting": true, "Peregrin [RP]": true])
        #expect(model.news.count == 1)
        #expect(model.links.support?.absoluteString == "https://help.standingstonegames.com")
        #expect(model.links.account?.absoluteString == "https://my.example/?l=en")
        #expect(outside.events.contains("expire"))
    }

    @Test func asksForSignInWithoutASavedPassword() async {
        outside.saved = nil
        #expect(await opened().phase == .needsSignIn(message: nil))
    }

    @Test func warmsTheCacheOnlyAfterUpdating() async throws {
        let model = await opened()
        await model.warming?.value
        let warm = try #require(outside.events.firstIndex(of: "warm")), update = try #require(outside.events.firstIndex(of: "update p:1"))
        #expect(update < warm)
    }

    @Test func doesNotWarmTheCacheWhenTurnedOff() async {
        settings.preCache = false
        let model = await opened()
        await model.warming?.value
        #expect(!outside.events.contains("warm"))
    }

    @Test func choosesTheWorldPlayedLast() async {
        settings.lastWorld = "Sting"
        outside.iniWorld = "Peregrin"
        #expect(await opened().selectedWorld?.id == "Sting")
    }

    @Test func startsFromTheOfficialLaunchersLastWorld() async {
        outside.iniWorld = "Peregrin"
        #expect(await opened().selectedWorld?.id == "Peregrin [RP]")
    }

    @Test func otherwiseChoosesTheFirstAvailableWorld() async {
        #expect(await opened().selectedWorld?.id == "Sting")
    }

    @Test func saysWhatIsMissing() async {
        let model = model(locate: { () throws(LocateError) in throw .bottleMissing })
        await model.open()
        #expect(model.phase == .missing(.bottleMissing))
    }

    @Test func aDamagedGameIsNotPatchedUntilAsked() async {
        outside.backup = damaged
        let model = await opened()
        guard case .updateFailed = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(model.hasBackup)
        #expect(!outside.events.contains("update p:1"))
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func quittingWaitsOnlyForWorkOnTheGameFiles() {
        for phase in [LauncherModel.Phase.checking, .updating(.init()), .restoring] { #expect(phase.usesGameFiles) }
        for phase in [LauncherModel.Phase.ready, .playing, .updateAvailable, .queued(position: 1), .starting] { #expect(!phase.usesGameFiles) }
    }

    @Test func nothingIsSkippedAfterAFailedRecovery() async {
        outside.recoveryFails = true
        let model = await opened()
        guard case .error = model.phase else { Issue.record("expected an error"); return }
        await model.checkForUpdates()
        await model.repair()
        await model.retry()
        #expect(outside.count("update") == 0)
        outside.recoveryFails = false
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func waitsForARunningPatcherBeforeRecovering() async {
        outside.processes = [.patcher, .patcher, .none]
        let model = model()
        let seen = await phases(of: model) { await model.open() }
        #expect(seen.contains(.busy(.patcher)))
        #expect(outside.processes == [.none])
        #expect(outside.count("recover") == 1)
        #expect(model.phase == .ready)
    }

    @Test func showsAGameThatIsAlreadyRunning() async {
        outside.results = [.blocked(.game), .upToDate]
        outside.processes = [.game, .none]
        let model = model()
        let seen = await phases(of: model) { await model.open() }
        #expect(seen.contains(.playing))
        #expect(model.phase == .ready)
    }

    // MARK: Updating

    @Test func showsProgress() async {
        var progress = PatchProgress()
        progress.filesTotal = 3
        outside.progress = [PatchProgress(), progress]
        outside.results = [.updated]
        let model = model()
        let seen = await phases(of: model) { await model.open() }
        #expect(seen.contains(.updating(progress)))
        #expect(model.phase == .ready)
    }

    /// Opens with an update that gets stuck once, and stops it.
    func openedAndStopped(results: [UpdateResult]) async -> LauncherModel {
        var stuck = PatchProgress()
        (stuck.dataPatches, stuck.isStuck) = (9, true)
        (outside.progress, outside.results) = ([stuck], results)
        let model = model()
        outside.afterProgress = {
            while model.phase != .updating(stuck) { await Task.yield() }
            self.outside.afterProgress = {}
            model.stopStuckUpdate()
        }
        await model.open()
        return model
    }

    @Test func aStuckUpdateIsStoppedAndTriedAgain() async {
        #expect(await openedAndStopped(results: [.failed("stopped"), .updated]).phase == .ready)
        #expect(outside.count("stop stuck") == 1 && outside.count("update p:1") == 2)
    }

    @Test func anUpdateIsTriedAgainOnlyOncePerStop() async {
        #expect(await openedAndStopped(results: [.failed("stopped"), .failed("again")]).phase == .updateFailed("again"))
        #expect(outside.count("update p:1") == 2)
    }

    @Test func anUpdateThatWasNotStoppedIsNotTriedAgain() async {
        outside.canStop = false
        #expect(await openedAndStopped(results: [.failed("by itself")]).phase == .updateFailed("by itself"))
        #expect(outside.count("update p:1") == 1)
    }

    @Test func onlyAStuckUpdateCanBeStopped() async {
        let model = await opened()
        model.stopStuckUpdate()
        #expect(outside.count("stop stuck") == 0)
    }

    @Test func beingOfflineIsNotDamage() async {
        outside.isOnline = false
        #expect(await opened().phase == .offline)
        #expect(!outside.events.contains("update p:1"))
    }

    @Test func retryingAfterBeingOfflineOpensNormally() async {
        outside.isOnline = false
        let model = await opened()
        outside.isOnline = true
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func aPatchServerThatDoesNotAnswerIsNamed() async {
        outside.results = [.offline, .upToDate]
        let model = await opened()
        #expect(model.phase == .patchServerSilent)
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func aPreviewWithoutAnAnswerNamesThePatchServer() async {
        settings.askBeforeUpdating = true
        outside.previewIsSilent = true
        #expect(await opened().phase == .patchServerSilent)
    }

    @Test func loadingScreensAreRefreshedOnceTheGameIsReady() async throws {
        let model = await opened()
        await model.refreshingScreens?.value
        let screens = try #require(outside.events.firstIndex(of: "screens")), update = try #require(outside.events.firstIndex(of: "update p:1"))
        #expect(update < screens)
        await model.checkForUpdates()
        await model.refreshingScreens?.value
        #expect(outside.count("screens") == 1)
    }

    @Test(arguments: [true, false]) func ssgCanTurnUpdatesOff(asks: Bool) async {
        outside.patchingIsOff = true
        settings.askBeforeUpdating = asks
        let model = await opened()
        #expect(model.phase == .ready)
        await model.play()
        #expect(outside.count("start") == 1)
        #expect(outside.count("update p:1") == 0 && outside.count("preview") == 0)
    }

    @Test func aRepairSaysThatUpdatesAreOff() async {
        outside.patchingIsOff = true
        let model = await opened()
        await model.repair()
        #expect(model.phase == .error("LOTRO's updates are turned off right now. Try again later."))
        #expect(outside.count("repair") == 0)
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func aDamagedGameStaysDamagedWhileUpdatesAreOff() async {
        outside.patchingIsOff = true
        outside.backup = damaged
        let model = await opened()
        await model.retry()
        #expect(model.phase == .updateFailed("LOTRO's updates are turned off right now. Try again later."))
        #expect(outside.count("update p:1") == 0)
    }

    @Test func aSilentPatcherFromAnEarlierLaunchIsStopped() async {
        outside.processes = [.patcher, .none]
        #expect(await opened().phase == .ready)
        #expect(outside.count("stop silent") == 1)
    }

    /// Opens while a patcher from an earlier launch is stuck, until `press` ends it.
    func openedWithLeftover(press: @escaping @MainActor (LauncherModel) -> Void) async -> (model: LauncherModel, seen: [LauncherModel.Phase]) {
        outside.backup = damaged
        outside.processes = [.patcher]
        outside.leftover = { true }
        let model = model()
        outside.duringPause = { _ in await press(model) }
        let seen = await phases(of: model) { await model.open() }
        return (model, seen)
    }

    static let stuck: LauncherModel.Phase = {
        var progress = PatchProgress()
        progress.isStuck = true
        return .updating(progress)
    }()

    @Test func aStuckPatcherFromAnEarlierLaunchIsStoppedAndTriedAgain() async throws {
        let (model, seen) = await openedWithLeftover { model in
            #expect(model.phase == Self.stuck)
            // Pressing twice is the same as pressing once.
            model.stopStuckUpdate()
            model.stopStuckUpdate()
            self.outside.processes = [.none]
        }
        #expect(seen.contains(Self.stuck))
        #expect(model.phase == .ready && outside.count("update p:1") == 1)
        #expect(try #require(outside.events.lastIndex(of: "stop stuck")) < #require(outside.events.firstIndex(of: "recover")))
        // The next failure isn't one that was asked for.
        outside.results = [.failed("no")]
        await model.checkForUpdates()
        #expect(model.phase == .updateFailed("no") && outside.count("update p:1") == 2)
    }

    @Test func aStuckPatcherFromAnEarlierLaunchIsNotStoppedUnasked() async {
        var waits = 0
        let (model, seen) = await openedWithLeftover { _ in
            waits += 1
            if waits == 5 { self.outside.processes = [.none] }
        }
        guard case .updateFailed = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(outside.count("stop stuck") == 0 && outside.count("update p:1") == 0)
        // The button stays put between looks.
        #expect(seen.count { $0 == Self.stuck } == 1)
    }

    /// It may have finished or not, so the person decides what's next, as after any interrupted update.
    @Test func aPatcherThatEndsJustBeforeItIsStoppedIsNotTriedAgain() async {
        outside.canStop = false
        let (model, _) = await openedWithLeftover { model in
            model.stopStuckUpdate()
            self.outside.processes = [.none]
        }
        guard case .updateFailed = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(outside.count("update p:1") == 0)
    }

    @Test func aStopThatFailsCanBeTriedAgain() async {
        outside.canStop = false
        let (model, _) = await openedWithLeftover { model in
            #expect(model.phase == Self.stuck)
            model.stopStuckUpdate()
            if self.outside.canStop { self.outside.processes = [.none] }
            self.outside.canStop = true
        }
        #expect(model.phase == .ready && outside.count("stop stuck") == 2)
    }

    @Test(arguments: [true, false]) func theButtonGoesAwayWhenItMovesAgain(fails: Bool) async {
        var waits = 0
        _ = await openedWithLeftover { model in
            waits += 1
            if waits == 1 {
                self.outside.leftover = { if fails { throw BackupError.busy } else { return false } }
            } else {
                #expect(model.phase == .busy(.patcher))
                model.stopStuckUpdate()
                self.outside.processes = [.none]
            }
        }
        #expect(waits == 2 && outside.count("stop stuck") == 0)
    }

    @Test func aStoppedPatcherIsNotTriedAgainWhileUpdatesAreOff() async {
        outside.patchingIsOff = true
        let (model, _) = await openedWithLeftover { model in
            model.stopStuckUpdate()
            self.outside.processes = [.none]
        }
        #expect(model.phase == .updateFailed("LOTRO's updates are turned off right now. Try again later."))
        // Opening again later doesn't go on with it by itself.
        outside.patchingIsOff = false
        await model.open()
        #expect(outside.count("update p:1") == 0)
    }

    @Test func otherProgramsAreOnlyWaitedFor() async {
        outside.processes = [.officialLauncher, .game, .none]
        _ = await opened()
        #expect(outside.count("stop silent") == 0)
    }

    @Test func aFailedUpdateIsShown() async {
        outside.results = [.failed("Bad thing")]
        #expect(await opened().phase == .updateFailed("Bad thing"))
    }

    @Test func asksBeforeUpdating() async {
        settings.askBeforeUpdating = true
        outside.pendingPreview = true
        let model = await opened()
        #expect(model.phase == .updateAvailable)
        await model.play()
        #expect(!outside.events.contains("update p:1") && !outside.events.contains("start"))
        await model.acceptUpdate()
        #expect(model.phase == .ready)
        #expect(outside.count("update p:1") == 1)
    }

    @Test func aPreviewWithNothingPendingStillChecksGameData() async {
        settings.askBeforeUpdating = true
        #expect(await opened().phase == .ready)
        #expect(outside.count("preview") == 1 && outside.count("update p:1") == 1)
    }

    @Test func repairSkipsThePreview() async {
        settings.askBeforeUpdating = true
        let model = await opened()
        await model.repair()
        #expect(outside.count("preview") == 1 && outside.count("update p:1") == 1 && outside.count("repair") == 1)
    }

    @Test func restoringAsksBeforeUpdatingAgain() async {
        outside.backup = damaged
        let model = await opened()
        await model.restoreBackup()
        #expect(outside.count("restore") == 1)
        #expect(model.phase == .updateAvailable)
        #expect(!model.hasBackup)
        #expect(!outside.events.contains("update p:1"))
    }

    @Test func aBackupIsNotRestoredBesideTheGame() async {
        outside.backup = damaged
        outside.restoreResult = .blocked(.game)
        let model = await opened()
        await model.restoreBackup()
        #expect(model.phase == .updateFailed("The game is running. Close it, then try again."))
        #expect(model.hasBackup)
        #expect(outside.count("restore") == 1 && !outside.events.contains("start"))
    }

    @Test func aRestoreThatFailsSaysSoAndKeepsTheBackup() async {
        outside.backup = damaged
        outside.restoreError = BackupError.busy
        let model = await opened()
        await model.restoreBackup()
        guard case .updateFailed(let reason) = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(reason.english.hasPrefix("The backup couldn't be restored. "))
        #expect(model.hasBackup)
    }

    // MARK: Signing in and playing

    @Test func playsWithTouchIDAndCloses() async {
        let model = await opened()
        await model.play()
        #expect(outside.events.filter { ["unlock", "login me pw", "start", "quit"].contains($0) } == ["unlock", "login me pw", "start", "quit"])
        #expect(model.phase == .playing)
        #expect(settings[settings.accountID].world == "Sting")
        #expect(outside.requests.first?.subscription.id == "S1")
    }

    @Test func theGameComesForwardBeforeTheLauncherCloses() async {
        outside.fronts = [false, false, false, true]
        let model = await opened()
        outside.processes = [.none, .none, .game]
        await model.play()
        #expect(outside.count("front") == 4)
        #expect(outside.events.last == "quit")
    }

    @Test func theGameComesForwardAsSoonAsItAppears() async {
        outside.duringStart = { [outside] in while outside.count("front") == 0 { await Task.yield() } }
        await opened().play()
        #expect(outside.count("front") == 1 && outside.count("quit") == 1)
    }

    @Test func aGameWithoutAWindowDoesNotKeepTheLauncherOpen() async {
        outside.fronts = [false]
        let model = await opened()
        outside.processes = [.none, .none, .game]
        await model.play()
        #expect(outside.count("quit") == 1)
    }

    @Test func nothingComesForwardAfterAFailedStart() async {
        outside.fronts = [false]
        outside.starts = [.neverAppeared]
        await opened().play()
        let count = outside.count("front")
        for _ in 0..<50 { await Task.yield() }
        #expect(outside.count("front") <= count + 1)
    }

    @Test func playingTwiceAtOnceStartsOneGame() async {
        let model = await opened()
        async let first: Void = model.play()
        async let second: Void = model.play()
        _ = await (first, second)
        #expect(outside.count("start") == 1)
        #expect(outside.count("login me pw") == 1)
    }

    @Test func staysOpenWhenAsked() async {
        settings.keepOpen = true
        outside.processes = [.none, .none, .game, .game, .none]
        let model = await opened()
        await model.play()
        #expect(!outside.events.contains("quit"))
        #expect(model.phase == .ready)
    }

    @Test func signsInAndRemembers() async {
        outside.saved = nil
        let model = await opened()
        await model.signIn(username: "new", password: "secret", remember: true)
        #expect(model.phase == .ready)
        #expect(model.savedUsername == "new")
        #expect(outside.saved == Credentials(username: "new", password: "secret"))
        await model.play()
        #expect(outside.count("login new secret") == 1)
        #expect(!outside.events.contains("unlock"))
        #expect(outside.events.contains("start"))
    }

    @Test func signsInWithoutRemembering() async {
        outside.saved = nil
        settings.keepOpen = true
        let model = await opened()
        await model.signIn(username: "new", password: "secret", remember: false)
        #expect(model.phase == .ready)
        #expect(!outside.events.contains("save"))
        await model.play()
        #expect(outside.events.contains("start"))
        #expect(model.phase == .needsSignIn(message: nil))
    }

    @Test func aRejectedSignInSavesNothing() async {
        outside.saved = nil
        outside.loginError = .rejected(message: "No such account")
        let model = await opened()
        await model.signIn(username: "new", password: "bad", remember: true)
        #expect(model.phase == .needsSignIn(message: "No such account"))
        #expect(!outside.events.contains("save"))
    }

    @Test func aRejectedSavedPasswordIsKeptAndNotRetried() async {
        outside.loginError = .rejected(message: "Down")
        let model = await opened()
        await model.play()
        #expect(model.phase == .needsSignIn(message: "Down"))
        #expect(outside.count("login me pw") == 1)
        #expect(outside.saved == Credentials(username: "me", password: "pw") && !outside.events.contains("delete"))
    }

    @Test func decliningTouchIDReturnsQuietly() async {
        outside.unlockError = .cancelled
        let model = await opened()
        await model.play()
        #expect(model.phase == .ready)
        #expect(!outside.events.contains("start"))
    }

    @Test func anUnusablePasswordIsAskedForAgain() async {
        outside.unlockError = .unusable
        let model = await opened()
        await model.play()
        guard case .needsSignIn(.some) = model.phase else { Issue.record("\(model.phase)"); return }
        // It may only be a passing fault, so a new sign-in replaces the password, not this.
        #expect(outside.saved == Credentials(username: "me", password: "pw") && !outside.events.contains("delete"))
    }

    @Test func asksOnceWhichSubscription() async {
        outside.subscriptions.append(Subscription(id: "S2", title: "Two"))
        settings.keepOpen = true
        let model = await opened()
        await model.play()
        #expect(model.phase == .chooseSubscription(outside.subscriptions))
        await model.choose(outside.subscriptions[1])
        #expect(outside.requests.last?.subscription.id == "S2")
        await model.play()
        #expect(outside.requests.count == 2)
        #expect(outside.requests.last?.subscription.id == "S2")
    }

    @Test func showsThePlaceInTheQueue() async {
        outside.positions = [5, 2]
        let model = await opened()
        let seen = await phases(of: model) { await model.play() }
        #expect(seen.contains(.queued(position: 2)))
        #expect(outside.events.contains("start"))
    }

    @Test func leavingTheQueueReturnsToReady() async {
        outside.positions = [5]
        outside.queueHangs = true
        let model = await opened()
        let playing = Task { await model.play() }
        while model.phase != .queued(position: 5) { await Task.yield() }
        model.cancelQueue()
        await playing.value
        #expect(model.phase == .ready)
        #expect(!outside.events.contains("start"))
    }

    @Test func anUnavailableWorldIsExplained() async {
        let model = await opened()
        outside.available = []
        await model.play()
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test(arguments: [GameRunner.StartResult.neverAppeared, .exitedEarly]) func aGameThatDoesNotStartIsAnError(result: GameRunner.StartResult) async {
        outside.starts = [result]
        settings.resetDisplayOnce = true
        let model = await opened()
        await model.play()
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(!outside.events.contains("quit"))
        #expect(settings.resetDisplayOnce)
    }

    @Test func resettingTheDisplayHappensOnce() async {
        settings.resetDisplayOnce = true
        let model = await opened()
        await model.play()
        #expect(outside.requests.first?.resetDisplay == true)
        #expect(!settings.resetDisplayOnce)
    }

    @Test func signingOutForgetsThePassword() async {
        settings.subscriptionID = "S1"
        let model = await opened()
        model.signOut()
        #expect(model.phase == .needsSignIn(message: nil))
        #expect(outside.saved == nil && model.savedUsername == nil && settings.subscriptionID == nil)
    }

    @Test func theUsernameIsStillThereAfterSigningOut() async {
        let model = await opened()
        #expect(model.signInName == "me")
        model.signOut()
        #expect(model.signInName == "me")
        // And the next time the app is opened.
        #expect(await opened().signInName == "me")
    }

    @Test(arguments: [true, false]) func aUsernameIsRememberedOnlyIfAsked(remember: Bool) async {
        outside.saved = nil
        settings.useTouchID = false
        settings.lastUsername = "me"
        let model = await opened()
        await model.signIn(username: "new", password: "secret", remember: remember)
        model.signOut()
        #expect(model.signInName == (remember ? "new" : ""))
        #expect(await opened().signInName == (remember ? "new" : ""))
    }

    @Test func aWrongUsernameIsNotRemembered() async {
        let model = await opened()
        model.signOut()
        outside.loginError = .rejected(message: "")
        await model.signIn(username: "wrong", password: "secret", remember: true)
        #expect(settings.lastUsername == "me")
    }

    @Test func turningOffTouchIDDeletesThePassword() async {
        let model = await opened()
        model.setUseTouchID(false)
        #expect(outside.saved == nil && !settings.useTouchID)
        #expect(model.phase == .needsSignIn(message: nil))
        await model.signIn(username: "a", password: "b", remember: true)
        #expect(outside.saved == nil)
    }

    @Test func theOfficialLauncherDoesNotOpenDuringAnUpdate() async {
        outside.backup = damaged
        let model = model()
        await model.openOfficialLauncher()
        #expect(!outside.events.contains("official"))
        outside.backup = .init()
        await model.open()
        outside.processes = [.officialLauncher, .none]
        await model.openOfficialLauncher()
        #expect(outside.count("official") == 1)
        #expect(model.phase == .ready)
        #expect(outside.count("update p:1") == 2)
    }

    /// Every phase the model passes through while `work` runs.
    func phases(of model: LauncherModel, during work: () async -> Void) async -> [LauncherModel.Phase] {
        var seen: [LauncherModel.Phase] = []
        model.onPhaseChange = { seen.append($0) }
        await work()
        model.onPhaseChange = nil
        return seen
    }

    // MARK: The activity log

    @Test func theLogTellsTheStoryWithoutTheAccount() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        outside.activity = ActivityLog(folder: folder)
        outside.saved = Credentials(username: "Ringbearer", password: "SpeakFriend")
        outside.ticket = "TICKET-123"
        outside.subscriptions = [Subscription(id: "SUB-9", title: "Second Breakfast")]
        settings.keepOpen = true

        let model = await opened()
        // Error messages come from outside, and may repeat anything.
        outside.loginError = .rejected(message: "Ringbearer / SpeakFriend is wrong")
        await model.play()
        await model.signIn(username: "Samwise", password: "Potatoes", remember: false)
        outside.loginError = nil
        outside.positions = [7]
        outside.processes = [.none, .none, .none, .none, .game, .none]
        await model.signIn(username: "Ringbearer", password: "SpeakFriend", remember: false)
        if model.phase == .ready { await model.play() }
        outside.results = [.failed("no room for Ringbearer, SpeakFriend, TICKET-123, SUB-9 or Second Breakfast")]
        await model.repair()

        let log = try String(contentsOf: folder.appending(path: "activity.log"), encoding: .utf8)
        for step in ["Checking for updates", "Ready to play", "Play pressed", "Signing in failed: not accepted", "Signed in", "In the login queue at 7", "Starting the game", "Repair asked for", "The update failed: no room for [hidden]"] {
            #expect(log.contains(step), "\(step)")
        }
        for secret in ["Ringbearer", "SpeakFriend", "Samwise", "Potatoes", "TICKET-123", "SUB-9", "Second Breakfast"] {
            #expect(!log.localizedCaseInsensitiveContains(secret), "\(secret)")
        }
    }

    /// Starting by itself once a check is done isn't the same as being pressed.
    @Test func theLogTellsChoicesFromWhatFollows() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        outside.activity = ActivityLog(folder: folder)
        settings.keepOpen = true
        let model = model()
        outside.duringCheck = { [outside] in
            outside.duringCheck = {}
            await model.play()
        }
        await model.open()
        #expect(outside.count("start") == 1)
        await model.openOfficialLauncher()
        let log = try String(contentsOf: folder.appending(path: "activity.log"), encoding: .utf8)
        #expect(log.components(separatedBy: "Play pressed").count == 2)
        #expect(log.contains("Official launcher asked for"))
    }

    // MARK: Never claiming more than was checked

    @Test func tryingAgainAfterAFailedCheckChecksAgain() async {
        let model = await opened()
        settings.askBeforeUpdating = true
        outside.previewFails = true
        await model.checkForUpdates()
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        await model.retry()
        #expect(outside.count("preview") == 2)
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        outside.previewFails = false
        await model.retry()
        #expect(outside.count("preview") == 3 && model.phase == .ready)
    }

    @Test func aDamagedGameIsNeverReady() async {
        let model = await opened()
        outside.results = [.failed("no")]
        await model.checkForUpdates()
        outside.backup = damaged
        outside.launcherFails = true
        await model.openOfficialLauncher()
        await model.retry()
        #expect(model.phase != .ready)
        await model.play()
        #expect(outside.count("start") == 0)
    }

    @Test func aFailedRestoreIsFollowedByACheck() async {
        outside.backup.kept = .init(folder: "f", inode: 1, date: .distantPast)
        let model = await opened()
        await model.restoreBackup()
        let updates = outside.count("update p:1")
        outside.launcherFails = true
        await model.openOfficialLauncher()
        await model.retry()
        #expect(outside.count("update p:1") == updates + 1)
    }

    // MARK: Quitting

    @Test func quittingWhileLoadingStartsNoPatcher() async {
        let model = model()
        outside.whileLoading = { DispatchQueue.main.sync { MainActor.assumeIsolated { model.isQuitting = true } } }
        await model.open()
        #expect(outside.count("update p:1") == 0 && outside.count("preview") == 0)
        #expect(!model.phase.usesGameFiles)
        outside.whileLoading = {}
        model.isQuitting = false
        await model.retry()
        #expect(model.phase == .ready)
    }

    // MARK: Playing and signing in

    @Test(arguments: [GameRunner.StartResult.neverAppeared, .exitedEarly]) func aFailedStartUsesANewTicketNextTime(result: GameRunner.StartResult) async {
        outside.starts = [result]
        let model = await opened()
        for _ in 0..<2 { await model.play(); await model.retry() }
        #expect(outside.count("login me pw") == 2)
    }

    @Test func playDoesNotFollowSomeoneElsesGame() async {
        let model = await opened()
        outside.clock += 7 * 3600
        outside.results = [.blocked(.game), .upToDate]
        outside.processes = [.game, .none]
        await model.play()
        #expect(outside.count("start") == 0)
        #expect(model.phase == .ready)
    }

    @Test func aRejectedSignInKeepsWhatWasChosen() async {
        outside.saved = nil
        outside.loginError = .rejected(message: "no")
        let model = await opened()
        await model.signIn(username: "typed", password: "bad", remember: false)
        #expect(model.signInName == "typed" && !model.remembersPassword)
    }

    @Test func turningOffTouchIDDeletesThePasswordEvenWithoutTheGame() async {
        let model = model(locate: { () throws(LocateError) in throw .crossOverMissing })
        await model.open()
        model.setUseTouchID(false)
        #expect(outside.saved == nil)
    }

    @Test(arguments: [true, false]) func signingInGoesStraightToTheLastWorld(isOn: Bool) async {
        outside.saved = nil
        outside.iniWorld = "Peregrin"
        settings.playsAfterSignIn = isOn
        let model = await opened()
        await model.signIn(username: "new", password: "secret", remember: true)
        #expect(outside.requests.map(\.world.id) == (isOn ? ["Peregrin [RP]"] : []))
        #expect(outside.count("login new secret") == 1 && !outside.events.contains("unlock"))
    }

    @Test func aFirstSignInWaitsForAWorldToBeChosen() async {
        outside.saved = nil
        let model = await opened()
        await model.signIn(username: "new", password: "secret", remember: true)
        #expect(outside.requests.isEmpty && model.phase == .ready)
    }

    @Test func aWrongPasswordIsExplainedPlainly() {
        #expect(LauncherModel.message(for: LoginError.rejected(message: "No Subscriber Formal Entity was found.")) == "LOTRO didn't accept that username and password.")
        #expect(LauncherModel.message(for: LoginError.rejected(message: "Account closed")) == "Account closed")
    }

    @Test func signingOutWorksWithoutASavedPassword() async {
        outside.saved = nil
        let model = await opened()
        #expect(model.accountName == nil)
        await model.signIn(username: "new", password: "secret", remember: false)
        #expect(model.phase == .ready && model.accountName == "new")
        model.signOut()
        #expect(model.phase == .needsSignIn(message: nil) && model.accountName == nil)
    }

    @Test func theAccountShownIsTheOneSignedIn() async {
        let model = await opened()
        #expect(model.accountName == "me")
        model.signOut()
        await model.signIn(username: "other", password: "secret", remember: false)
        #expect(model.accountName == "other")
    }
}
