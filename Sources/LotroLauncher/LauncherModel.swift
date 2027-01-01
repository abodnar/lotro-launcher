import Foundation
import LotroKit
import Observation

struct LauncherLinks: Equatable {
    var banner, bannerTarget, community, account, support: URL?

    init(_ config: LauncherConfig? = nil, language: GameLanguage = .english) {
        func link(_ key: String) -> URL? {
            guard let url = config?[key].flatMap({ URL(string: $0.replacing("{lang}", with: language.rawValue)) }), ["http", "https"].contains(url.scheme) else { return nil }
            return url
        }
        banner = link("URL.BannerSource")
        bannerTarget = link("URL.BannerTarget")
        community = link("URL.Community")
        account = link("URL.Account")
        support = link("URL.Support")
    }
}

/// Data files that are missing or damaged, and what it takes to repair them.
struct FileDamage: Equatable {
    var damaged: [String] = [], missing: [String] = []
    var downloadSize: Int?
    /// Why that isn't known. There's nothing to repair them with yet.
    var problem: Message?
    var names: [String] { missing + damaged }
}

/// Everything the window shows, and everything it can do.
@MainActor @Observable final class LauncherModel {
    enum Phase: Equatable {
        case missing(LocateError)
        case checking, updateAvailable, updating(PatchProgress), updateFailed(Message), restoring
        case needsSignIn(message: Message?), ready
        case signingIn, chooseSubscription([Subscription]), queued(position: Int), starting, playing
        case downloadingLanguage(GameLanguage, done: Int, total: Int), languageFailed(GameLanguage, Message)
        case checkingFiles(done: Int, total: Int, isAfterRepair: Bool), filesInOrder, filesBroken(FileDamage)
        case downloadingFiles(done: Int, total: Int), repairFailed(Message), repaired
        case bullroarerNeeded(BullroarerPlan), downloadingBullroarer(done: Int, total: Int), bullroarerFailed(BullroarerPlan, Message)
        case busy(GameProcess), offline, patchServerSilent, error(Message)

        /// Whether the person can start something new.
        var isSettled: Bool {
            switch self {
            case .updateAvailable, .updateFailed, .needsSignIn, .ready, .offline, .patchServerSilent, .languageFailed, .filesInOrder, .filesBroken, .repairFailed, .repaired, .bullroarerNeeded, .bullroarerFailed, .error: true
            default: false
            }
        }

        /// What the activity log says. Sign-in messages come from the server, so they're left out.
        var logLine: String {
            switch self {
            case .missing(let error): "Not found: \(error)"
            case .checking: "Checking for updates"
            case .updateAvailable: "An update is ready"
            case .updating(let progress):
                if progress.isStuck { "The update seems stuck" }
                else if progress.filesDone < progress.filesTotal { "Updating \(progress.filesTotal) program files" }
                else if progress.dataDownloaded > 0 { "Downloading game data: \(progress.dataPatches) downloads" }
                else { "Preparing game data: \(progress.dataPatches) downloads, \(progress.bytesTotal) bytes" }
            case .updateFailed(let reason): "The update failed: \(reason)"
            case .restoring: "Restoring the backup"
            case .needsSignIn(let message): message == nil ? "Waiting for sign-in" : "Waiting for sign-in after a problem"
            case .ready: "Ready to play"
            case .signingIn: "Signing in"
            case .chooseSubscription(let subscriptions): "Choosing one of \(subscriptions.count) subscriptions"
            case .queued(let position): "In the login queue at \(position)"
            case .starting: "Starting the game"
            case .playing: "The game is running"
            case .downloadingLanguage(let language, _, _): "Adding \(language.name)"
            case .languageFailed(let language, let reason): "\(language.name) wasn't added: \(reason)"
            case .checkingFiles(_, _, let isAfterRepair): isAfterRepair ? "Checking the replaced files" : "Checking the game files"
            case .filesInOrder: "No damage found"
            case .filesBroken(let damage): "Game files broken. Missing: \(damage.missing.joined(separator: ", ")). Damaged: \(damage.damaged.joined(separator: ", ")). To download: \(damage.downloadSize.map { "\($0) bytes" } ?? "unknown")"
            case .downloadingFiles: "Downloading game files"
            case .repairFailed(let reason): "The game wasn't repaired: \(reason)"
            case .repaired: "The game is repaired"
            case .bullroarerNeeded(let plan): "Bullroarer needs a download of \(plan.downloadSize) bytes: \(plan.reason)"
            case .downloadingBullroarer: "Downloading Bullroarer"
            case .bullroarerFailed(_, let reason): "Bullroarer wasn't set up: \(reason)"
            case .busy(let process): "Waiting for another program: \(process)"
            case .offline: "Offline"
            case .patchServerSilent: "The patch server isn't answering"
            case .error(let reason): "Problem: \(reason)"
            }
        }

        /// Whether it's part of checking or repairing the data files.
        var isAboutFiles: Bool {
            switch self {
            case .checkingFiles, .filesInOrder, .filesBroken, .downloadingFiles, .repairFailed, .repaired: true
            default: false
            }
        }

        /// Whether the game's files may be being changed, so quitting should wait.
        var usesGameFiles: Bool {
            switch self {
            case .checking, .updating, .restoring: true
            default: false
            }
        }
    }

    /// How far someone got who pressed Play or signed in while the check was still running.
    enum Early { case idle, signingIn, waiting }

    struct SignInPrompt: Equatable { let message: Message?, isChecking: Bool }

    struct Outage: Equatable {
        let title: Message, advice: Message?
        var line: Message { advice.map { "\(title). \($0)" } ?? "\(title)." }
    }

    private(set) var phase = Phase.checking {
        didSet {
            guard phase != oldValue else { return }
            switch phase {
            case .checking, .patchServerSilent: break
            // The try got somewhere, and what comes next is news.
            default: isTryingByItself = false
            }
            isRetryingItself = isTryingByItself
            if phase.logLine != oldValue.logLine { log?.note(phase.logLine) }
            if !phase.isAboutFiles { (beforeFileCheck, broken) = (nil, FileDamage()) }
            switch phase {
            case .checking, .updating, .ready, .signingIn, .starting: break
            // Anything else needs a decision first, or means that someone is playing already.
            default: if early == .waiting { early = .idle }
            }
            onPhaseChange?(phase)
        }
    }
    private(set) var early = Early.idle
    /// Why signing in early didn't work. Shown now, and still there when the check is done.
    private(set) var earlyProblem: (message: Message, needsPassword: Bool)?
    private var acceptsEarly: Bool {
        // Sign-in fields that come and go by themselves would take what's typed with them.
        phase == .checking && !isBullroarer && early == .idle && selectedWorld != nil && (!isRetryingItself || isAccountKnown && !isAddingAccount)
    }
    private var isAccountKnown: Bool { signedIn != nil || (settings.useTouchID && account != nil) }

    /// Set while the sign-in fields should show, including during a check.
    var signInPrompt: SignInPrompt? {
        if case .needsSignIn(let message) = phase { return SignInPrompt(message: message, isChecking: false) }
        guard acceptsEarly, isAddingAccount || earlyProblem?.needsPassword ?? !isAccountKnown else { return nil }
        return SignInPrompt(message: earlyProblem?.message, isChecking: true)
    }
    /// Whether signing in with what's typed now goes on to play.
    var signInStartsGame: Bool { startsGame(signingInAs: signInName, remember: remembersPassword) }
    /// Signing in is the go-ahead, unless there's still a world to choose, or it's down.
    private func startsGame(signingInAs name: String, remember: Bool) -> Bool {
        guard settings.playsAfterSignIn, !isBullroarer else { return false }
        let known = accounts.first { $0.isNamed(name) }
        // Beside others, where the game was last played says nothing about a new account.
        let isAlone = accounts.allSatisfy { $0.isNamed(name) }
        let isAdded = known == nil && !isAlone && remember && settings.useTouchID
        let own = isAdded ? nil : settings[known?.id].world
        guard let last = own ?? (isAlone ? services?.lastPlayedWorld() : nil), let world = matchWorld(last, in: worlds), availability[world.id] != false else { return false }
        // Another account's own world is chosen for it.
        return world == selectedWorld || (!isAlone && known?.id != player)
    }
    var offersPlay: Bool { phase == .ready || (acceptsEarly && signInPrompt == nil) }

    private(set) var worlds: [World] = []
    /// Whether each world is up. Worlds that couldn't be read yet aren't in it.
    private(set) var availability: [String: Bool] = [:]
    /// Set while the whole service is down, so that there's no asking about single worlds.
    private(set) var serversAreDown = false
    /// What the person is told about once it's back: the chosen world, or all of LOTRO.
    private(set) var awaitedWorld: String? {
        didSet {
            guard awaitedWorld != oldValue else { return }
            log?.note(awaitedWorld.map { "Waiting for \($0) to come back" } ?? "Stopped waiting for \(oldValue ?? "")")
            stayAwakeIfTelling()
        }
    }
    /// Set when macOS doesn't allow telling.
    private(set) var notificationsAreOff = false { didSet { stayAwakeIfTelling() } }
    private var willTell: Bool { awaitedWorld != nil && !notificationsAreOff }

    /// What's down, if anything, and what the person can expect.
    var outage: Outage? {
        if isBullroarer { return bullroarer.isUp == false ? Outage(title: "\(BullroarerWatch.name) is down", advice: nil) : nil }
        guard let name = serversAreDown ? "LOTRO" : selectedWorld.flatMap({ availability[$0.id] == false ? $0.id : nil }) else { return nil }
        let advice: Message? = willTell ? "You'll be told when it's back." : awaitedWorld != nil ? "Notifications are off in System Settings." : nil
        return Outage(title: "\(name) is down", advice: advice)
    }
    var status: Status {
        // Only a check leaves room for a problem from signing in early.
        Status(phase: phase, early: early, problem: phase == .checking ? earlyProblem?.message : nil, world: chosenWorld, outage: outage,
               serversAreDown: serversAreDown && !isBullroarer, willTell: willTell, gameLanguage: settings.gameLanguage, isBullroarer: isBullroarer, isRetryingItself: isRetryingItself)
    }
    private(set) var news: [NewsItem] = [] {
        didSet {
            // A mark may be added later.
            let known = Set(oldValue.map { [$0.id, $0.category] })
            for item in news where !item.category.isEmpty && !known.contains([item.id, item.category]) { log?.note("News marked \"\(item.category)\": \(item.title)") }
        }
    }
    /// The oldest alert from SSG that nobody has read yet. Not in the middle of something else, such as starting the game.
    var alert: NewsItem? {
        guard phase.isSettled, early == .idle, !isBullroarer, !isQuitting, let services else { return nil }
        // The feed goes back months, and what was urgent then isn't now.
        let oldest = services.now().addingTimeInterval(-7 * 86400)
        return news.filter { $0.isAlert && $0.date > oldest && !settings.readAlerts.contains($0.id) }.min { $0.date < $1.date }
    }
    func finish(_ alert: NewsItem) {
        log?.note("Alert read: \(alert.title)")
        // Those of other game languages stay in the list. It just mustn't grow forever.
        settings.readAlerts = (settings.readAlerts + [alert.id]).suffix(100)
    }
    private(set) var links = LauncherLinks()
    private(set) var hasBackup = false

    /// Everyone whose password is saved, and the one that's used unless someone else signed in.
    private(set) var accounts: [SavedAccount] = []
    private var account: SavedAccount?
    var savedUsername: String? { account?.username }
    /// Someone who signed in without being saved. Kept while the game runs, although the ticket is used up by then.
    private var guest: String?
    /// Whoever is signed in now, or would be on pressing Play.
    var accountName: String? { guest ?? savedUsername }
    /// Whether it has to be said which account something is about.
    var isOneOfSeveral: Bool { accounts.count > 1 || (guest != nil && account != nil) }
    func isCurrent(_ account: SavedAccount) -> Bool { guest == nil && account == self.account }
    /// Whose world and subscription are used.
    private var player: String? { guest == nil ? account?.id : nil }

    /// What to go back to if no account is added after all.
    private var beforeAdding: (phase: Phase, name: String, remembers: Bool)?
    var isAddingAccount: Bool { beforeAdding != nil }
    var canAddAccount: Bool {
        switch phase {
        case .ready, .needsSignIn: !isAddingAccount
        default: false
        }
    }

    var selectedWorld: World? {
        didSet {
            if let oldValue, oldValue.id != selectedWorld?.id { awaitedWorld = nil }
            followOutage()
        }
    }
    /// Kept here so a failed sign-in doesn't undo what was typed or chosen.
    var signInName = ""
    var remembersPassword = true
    /// Set while the app waits to quit, so nothing new is started.
    @ObservationIgnored var isQuitting = false
    let settings: LauncherSettings

    /// A change of the game's language that isn't finished.
    private struct LanguageChange {
        let plan: LanguagePlan, keepsOld: Bool
        /// Whether the new files are in the game folder, so that the patcher can go on from there.
        var isInPlace = false
    }
    private var languageChange: LanguageChange?
    /// The language in the settings, which may still be on its way.
    var chosenLanguage: GameLanguage { languageChange?.plan.to ?? settings.gameLanguage }
    /// Only a game that's known to be in order. The change ends with an update, so that has to be possible.
    var canChangeLanguage: Bool {
        switch phase {
        case .ready, .needsSignIn, .error, .languageFailed: lastCheck != nil && !isBullroarer && !isPatchingOff && languageChange?.isInPlace != true
        default: false
        }
    }

    /// What to go back to after looking at the files.
    @ObservationIgnored private var beforeFileCheck: Phase?
    /// The files being repaired.
    @ObservationIgnored private var broken = FileDamage()
    /// Whether an earlier crash is settled, so that nothing else is using the files.
    var canCheckFiles: Bool { phase.isSettled && hasRecovered && !isBullroarer }

    /// What belongs to the normal game, put aside while Bullroarer is chosen.
    private struct NormalGame {
        let services: LauncherServices, center: Datacenter?, config: LauncherConfig?, lastCheck: Date?
        let links: LauncherLinks, news: [NewsItem], world: World?
        let signedIn: SignIn?, accountName, player: String?
    }
    private var normalGame: NormalGame?
    let bullroarer: BullroarerWatch
    /// Whether this is about SSG's test server and its own game files, not the normal game.
    var isBullroarer: Bool { normalGame != nil }
    private var isDeletingBullroarer = false
    @ObservationIgnored private var bullroarerSubscription: String?
    @ObservationIgnored private var lastLook: Date?
    @ObservationIgnored private var isLooking = false

    @ObservationIgnored private let log: ActivityLog?
    @ObservationIgnored var onPhaseChange: ((Phase) -> Void)?
    @ObservationIgnored private(set) var warming: Task<Void, Never>?
    @ObservationIgnored private(set) var refreshingScreens: Task<Void, Never>?
    @ObservationIgnored private(set) var loadingNews: Task<Void, Never>?

    @ObservationIgnored private let makeServices: (GameInstall) throws -> LauncherServices
    @ObservationIgnored private let locate: () throws(LocateError) -> GameInstall
    @ObservationIgnored private let quit: () -> Void
    @ObservationIgnored private let credentials: any CredentialStore
    @ObservationIgnored private var services: LauncherServices?
    @ObservationIgnored private var center: Datacenter?
    @ObservationIgnored private var config: LauncherConfig?
    /// Whether an interrupted update or restore has been settled. Until then, only `open()` may go near the game folder.
    @ObservationIgnored private var hasRecovered = false
    @ObservationIgnored private var lastCheck: Date?
    /// When the patch server last didn't answer, and how often in a row.
    @ObservationIgnored private var patchSilence: (date: Date, count: Int)?
    /// Whether nobody asked for what the window says now, because it came from another try to reach the patch server.
    private var isRetryingItself = false
    @ObservationIgnored private var isTryingByItself = false
    /// Whether a dialog waits for an answer. What it asks about would be refused in the middle of a try.
    @ObservationIgnored var isAsking: () -> Bool = { false }
    /// Worlds that were down during the last check or later. They may have an update by the time they're back.
    @ObservationIgnored private var downSinceCheck: Set<String> = []
    /// The reading of the worlds' status that's going on, if any.
    @ObservationIgnored private var reading: Task<Reading, Never>?
    @ObservationIgnored private var isAskingServers = false
    /// When the last reading started, even if it failed.
    @ObservationIgnored private var lastReading: Date?
    @ObservationIgnored private var lastNews: Date?
    /// How often in a row nothing answered although this Mac is online.
    @ObservationIgnored private var silences = 0
    /// Why the server information couldn't be loaded.
    @ObservationIgnored private var serverProblem: (any Error)?
    /// The last question or notification to macOS.
    @ObservationIgnored private(set) var telling: Task<Void, Never>?
    @ObservationIgnored private var staysAwake: (any NSObjectProtocol)?
    @ObservationIgnored private var stoppedUpdate = false
    /// Kept only until a game starts, so signing in and then pressing Play doesn't ask twice.
    private var signedIn: SignIn?
    private struct SignIn {
        let session: Session
        /// When SSG gave this ticket.
        let date: Date
        /// When the password was used. Renewals don't change it.
        let start: Date

        init(_ session: Session, date: Date, start: Date? = nil) { (self.session, self.date, self.start) = (session, date, start ?? date) }
    }
    @ObservationIgnored private var cancelQueueing: (() -> Void)?
    @ObservationIgnored private var lastRenewal: Date?
    @ObservationIgnored private var renewing: (date: Date, task: Task<Void, Never>)?
    /// The tickets that SSG won't renew, the normal game's and Bullroarer's. The sign-in stays until Play asks for another, so whoever signed in stays chosen.
    @ObservationIgnored private var refused: Set<Date> = []

    /// Often, so that what's left of a ticket's day outlasts a night of sleep.
    private static let renewalInterval: TimeInterval = 3600
    /// SSG refused tickets after 24 hours, measured on 1 January 2027. The game is told that its ticket lasts 6 hours.
    private static let ticketLifetime: TimeInterval = 18 * 3600
    /// SSG's test server has no set hours for its updates.
    private static let bullroarerCheckLifetime: TimeInterval = 3600
    /// macOS puts its own words around this.
    private static var unlockReason: Message { "sign in to LOTRO" }
    private static var patchingIsOff: Message { "LOTRO's updates are turned off right now. Try again later." }
    private static var stopped: Message { "Checking for updates was stopped." }
    /// How far a patcher from an earlier launch got isn't shown, only that it's stuck.
    private static let stuck: Phase = {
        var progress = PatchProgress()
        progress.isStuck = true
        return .updating(progress)
    }()
    private func interrupted(_ state: BackupStore.State?) -> Message {
        state?.unchecked == nil ? "The last update didn't finish, so the game may be damaged." : "The last repair didn't finish. Try again to resume it."
    }

    init(services: @escaping (GameInstall) throws -> LauncherServices, locate: @escaping () throws(LocateError) -> GameInstall,
         credentials: any CredentialStore, settings: LauncherSettings, log: ActivityLog? = nil, quit: @escaping () -> Void) {
        makeServices = services
        self.locate = locate
        self.credentials = credentials
        self.settings = settings
        bullroarer = BullroarerWatch(settings: settings)
        self.log = log
        self.quit = quit
    }

    /// SSG can tell launchers not to run the patcher.
    private var isPatchingOff: Bool { config?["DisablePatch"]?.lowercased() == "true" }

    // MARK: Opening

    func open() async {
        if isBullroarer { return await openBullroarer() }
        phase = .checking
        earlyProblem = nil
        hasRecovered = false
        stoppedUpdate = false
        dropUnfinishedLanguage()
        let services: LauncherServices
        do {
            services = try makeServices(try locate())
        } catch let error as LocateError {
            phase = .missing(error)
            return
        } catch {
            phase = .error(Self.message(for: error))
            return
        }
        self.services = services
        bullroarer.hasFiles = services.bullroarer.exists()
        loadAccounts()
        matchInstalledLanguage(services)
        let isOnline = await loadServerInformation(services)
        // Nothing may touch the game folder while something else might be using it.
        guard await waitUntilIdle(services) else { return }
        // If this fails, it's tried again before the game starts.
        do { try services.bullroarer.endSettings() } catch { log?.note("The normal game settings aren't back yet: \(Self.message(for: error))") }
        do {
            let state = try services.recover()
            // An interrupted restore may just have been finished.
            matchInstalledLanguage(services)
            try services.expireBackup()
            hasRecovered = true
            refreshBackup(services)
            if state.activity != .idle {
                phase = .updateFailed(interrupted(state))
                if stoppedUpdate { await patchAgain(isRepair: false) }
                return
            }
        } catch {
            phase = .error("The backups couldn't be checked, so nothing was changed. \(Self.message(for: error))")
            return
        }
        guard isOnline else {
            phase = .offline
            if let serverProblem { await noteServerProblem(serverProblem, services) }
            return
        }
        await check(services)
        await playIfWaiting()
    }

    /// Without this, a short problem would last until someone looks. Each try starts the patcher in CrossOver, so after the first it's less often.
    func retryPatchServer() async {
        guard phase == .patchServerSilent, !isQuitting, !isAsking(), let services, let patchSilence,
              services.now().timeIntervalSince(patchSilence.date) >= (patchSilence.count == 1 ? 60 : 300),
              // Its return is noticed anyway, and brings another try.
              selectedWorld.map({ availability[$0.id] != false }) ?? true else { return }
        isTryingByItself = true
        defer { isTryingByItself = false }
        await retry()
    }

    private func patchServerDidNotAnswer(_ services: LauncherServices) {
        patchSilence = (services.now(), (patchSilence?.count ?? 0) + 1)
        phase = .patchServerSilent
    }

    func retry() async {
        switch phase {
        case .updateFailed: await patchAgain(isRepair: false)
        case .error where center != nil && hasRecovered:
            // Without a finished check, there's no saying that the game is up to date.
            if lastCheck == nil, let services { await check(services) } else { becomeReady() }
        case .languageFailed: await addLanguage()
        case .filesBroken, .repairFailed: await repairFiles()
        case .bullroarerFailed(let plan, _): await setUpBullroarer(plan)
        case .missing, .offline, .patchServerSilent, .error: await open()
        default: break
        }
        await playIfWaiting()
    }

    private func loadServerInformation(_ services: LauncherServices) async -> Bool {
        lastReading = services.now()
        do {
            let center = try await services.datacenter()
            let config = try await services.config(center.configURL)
            self.center = center
            self.config = config
            serversAreDown = false
            worlds = center.worlds
            links = LauncherLinks(config, language: settings.gameLanguage)
            lastNews = services.now()
            async let latest = try? services.news(config, settings.gameLanguage)
            await readWorlds(services)
            news = await latest ?? news
            selectedWorld = selectedWorld.flatMap { matchWorld($0.id, in: worlds) }
                ?? (settings[player].world ?? services.lastPlayedWorld()).flatMap { matchWorld($0, in: worlds) }
                ?? worlds.first { availability[$0.id] == true } ?? worlds.first
            return true
        } catch {
            serverProblem = error
            log?.note("The server information couldn't be loaded: \(Self.message(for: error))")
            return false
        }
    }

    /// Shows what's running until it ends. Returns false if that can't be told.
    private func waitUntilIdle(_ services: LauncherServices) async -> Bool {
        do {
            while true {
                let running = try services.gameProcess()
                if running == .none { return true }
                if running != .patcher || phase != Self.stuck { phase = running == .game ? .playing : .busy(running) }
                if running == .patcher {
                    // A failure here only means waiting longer.
                    let isStuck = (try? await services.stopSilentPatcher()) ?? false
                    phase = isStuck ? Self.stuck : .busy(running)
                }
                try await services.pause(.seconds(2))
            }
        } catch {
            phase = .error(Self.message(for: error))
            return false
        }
    }

    // MARK: World status

    private typealias Reading = (found: [String: Bool], isSilent: Bool)

    /// Keeps the worlds' status up to date until its task is cancelled.
    func watchWorlds() async {
        while !Task.isCancelled {
            // A first silence is soon looked at again.
            await refreshWorlds(ifOlderThan: willTell || silences == 1 ? 60 : 300)
            await retryPatchServer()
            await keepSignedIn()
            // There are no services until the game is found.
            let pause = services?.pause ?? { try await Task.sleep(for: $0) }
            guard (try? await pause(.seconds(10))) != nil else { return }
        }
    }

    func becameActive() async {
        // The person may have come from System Settings. macOS asks only once, so this doesn't bother anyone.
        if awaitedWorld != nil, notificationsAreOff { askToNotify() }
        await refreshWorlds(ifOlderThan: 60)
    }

    /// Changes only what's known about the worlds, unless an outage that kept the person from playing is over.
    func refreshWorlds(ifOlderThan age: TimeInterval) async {
        guard !isQuitting, reading == nil, !isAskingServers, let services, let lastReading,
              services.now().timeIntervalSince(lastReading) >= age else { return }
        if let normalGame {
            if phase.isSettled { await readWorlds(normalGame.services) }
            return
        }
        if phase == .offline { return await askServersAgain(services) }
        guard phase.isSettled, let world = selectedWorld else { return }
        let wasDown = availability[world.id] == false
        await readWorlds(services)
        refreshNews(services)
        guard wasDown, availability[world.id] == true, !isQuitting else { return }
        if phase == .patchServerSilent || phase == .error(Self.unavailable(world)) { await retry() }
    }

    /// The window may stay open for days, and SSG changes its notices during maintenance.
    private func refreshNews(_ services: LauncherServices) {
        guard !isQuitting, !isBullroarer, let config, services.now().timeIntervalSince(lastNews ?? .distantPast) >= 300 else { return }
        lastNews = services.now()
        let language = settings.gameLanguage
        loadingNews = Task {
            // An empty list is more likely a mistake than no news at all.
            guard let latest = try? await services.news(config, language), !latest.isEmpty, latest != news,
                  !Task.isCancelled, !isBullroarer, settings.gameLanguage == language else { return }
            news = latest
        }
    }

    /// Opens as usual once the servers answer. Until then, nothing in the window moves.
    private func askServersAgain(_ services: LauncherServices) async {
        lastReading = services.now()
        isAskingServers = true
        var problem: (any Error)?
        do { try await services.checkServers() } catch { problem = error }
        if let problem { await noteServerProblem(problem, services) }
        isAskingServers = false
        if problem == nil, phase == .offline, !isQuitting { await open() }
    }

    /// An answer that can't be used means that the servers are down. No answer may also be this Mac's connection.
    private func noteServerProblem(_ problem: any Error, _ services: LauncherServices) async {
        if problem is URLError {
            silences = await services.isOnline() ? silences + 1 : 0
            guard silences > 1 else { return }
        }
        guard phase == .offline, !isQuitting else { return }
        serversAreDown = true
        // Whatever was known before says nothing about when they're back.
        record(Dictionary(uniqueKeysWithValues: worlds.map { ($0.id, false) }))
        followOutage()
    }

    private func readWorlds(_ services: LauncherServices) async {
        dropReading()
        lastReading = services.now()
        let task = Task { [worlds] in
            let found = await Self.availability(of: worlds, status: services.status)
            let isSilent = found.isEmpty ? await services.isOnline() : false
            return Reading(found, isSilent)
        }
        reading = task
        let (found, isSilent) = await task.value
        // Something newer may have taken its place.
        guard reading == task else { return }
        reading = nil
        silences = isSilent ? silences + 1 : 0
        // Once may only mean that this Mac's connection came back in the middle. By the second time, it was working all along.
        record(silences > 1 ? Dictionary(uniqueKeysWithValues: worlds.map { ($0.id, false) }) : found)
        followOutage()
    }

    private func dropReading() {
        reading?.cancel()
        reading = nil
    }

    /// Worlds that aren't in `found` couldn't be read, so they keep the status they had.
    private func record(_ found: [String: Bool]) {
        downSinceCheck.formUnion(found.filter { !$0.value }.keys)
        for world in worlds {
            guard let isAvailable = found[world.id], isAvailable != availability[world.id] else { continue }
            if availability[world.id] != nil { log?.note("\(world.id) is \(isAvailable ? "available" : "unavailable")") }
            availability[world.id] = isAvailable
        }
    }

    private nonisolated static func availability(of worlds: [World], status: @escaping @Sendable (World) async throws -> WorldStatus?) async -> [String: Bool] {
        await withTaskGroup(of: (String, Bool)?.self) { group in
            for world in worlds {
                group.addTask {
                    // No answer isn't the same as an empty one, which means that the world is down.
                    do { return (world.id, try await status(world) != nil) } catch { return nil }
                }
            }
            var found: [String: Bool] = [:]
            for await case let (id, isAvailable)? in group { found[id] = isAvailable }
            return found
        }
    }

    // MARK: Telling when the chosen world is back

    func setTellsWhenBack(_ isOn: Bool) {
        settings.tellsWhenBack = isOn
        followOutage()
    }

    /// Starts waiting when the chosen world is down, and tells when it's back. Safe to call at any time.
    private func followOutage() {
        guard !isQuitting, !isBullroarer else { return }
        guard settings.tellsWhenBack else { awaitedWorld = nil; return }
        let isAvailable = serversAreDown ? false : selectedWorld.flatMap { availability[$0.id] }
        switch isAvailable {
        case false?:
            let isNew = awaitedWorld == nil
            awaitedWorld = selectedWorld?.id ?? "LOTRO"
            if isNew { askToNotify() }
        case true? where awaitedWorld != nil:
            awaitedWorld = nil
            if let world = selectedWorld { tell("\(world.id) is back") }
        default: break
        }
    }

    /// macOS shows its question only the first time.
    private func askToNotify() {
        guard let services else { return }
        telling = Task {
            let isAllowed = await services.allowNotifications()
            if !isAllowed, !notificationsAreOff { log?.note("Notifications aren't allowed") }
            notificationsAreOff = !isAllowed
        }
    }

    /// Maintenance often starts while nobody is at the Mac, and without an answer macOS shows nothing when the world is back.
    private func askToNotifyAhead() {
        guard settings.tellsWhenBack, !isBullroarer, telling == nil else { return }
        askToNotify()
    }

    private func tell(_ title: Message) {
        guard let services else { return }
        telling = Task {
            let isSent = await services.notify(title, "The world is up again.")
            log?.note(isSent ? "Notification sent: \(title)" : "The notification couldn't be sent: \(title)")
        }
    }

    /// macOS slows down apps behind other windows. Checking every minute, and so the notification, would come late.
    private func stayAwakeIfTelling() {
        guard willTell != (staysAwake != nil) else { return }
        if let staysAwake { ProcessInfo.processInfo.endActivity(staysAwake) }
        staysAwake = willTell ? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Waiting for a world") : nil
    }

    // MARK: Updating

    func checkForUpdates() async {
        guard phase.isSettled, let services else { return }
        if isBullroarer { return await open() }
        if case .updateFailed = phase { return await patchAgain(isRepair: false) }
        guard center != nil, hasRecovered else { return await open() }
        await check(services)
        await playIfWaiting()
    }

    func acceptUpdate() async {
        guard phase == .updateAvailable, let services else { return }
        await update(services)
        await playIfWaiting()
    }

    /// Runs the patcher because the person thinks the game is broken.
    func repair() async {
        guard !isBullroarer else { return }
        log?.note("Repair asked for")
        await patchAgain(isRepair: true)
    }

    private func patchAgain(isRepair: Bool) async {
        guard phase.isSettled, let services else { return }
        guard hasRecovered, !isBullroarer else { return await open() }
        let before = phase
        phase = .checking
        if center == nil, await !loadServerInformation(services) {
            if case .updateFailed = before { phase = before } else { phase = .offline }
            return
        }
        guard !isPatchingOff else {
            if case .updateFailed = before { phase = .updateFailed(Self.patchingIsOff) } else { phase = .error(Self.patchingIsOff) }
            return
        }
        await update(services, isRepair: isRepair)
        await playIfWaiting()
    }

    func restoreBackup() async {
        guard phase.isSettled, hasRecovered, hasBackup, let services else { return }
        phase = .restoring
        lastCheck = nil
        languageChange = nil
        do {
            if case .blocked(let running) = try await services.restore() {
                phase = .updateFailed("\(Self.name(of: running)) is running. Close it, then try again.")
            } else {
                matchInstalledLanguage(services)
                // The old version still needs the update, but the person decides when to try it again.
                phase = .updateAvailable
            }
        } catch {
            phase = .updateFailed("The backup couldn't be restored. \(Self.message(for: error))")
        }
        refreshBackup(services)
    }

    private func check(_ services: LauncherServices) async {
        phase = .checking
        lastCheck = nil
        if let normalGame { return await checkBullroarer(services, normalGame.services.bullroarer) }
        dropUnfinishedLanguage()
        if isPatchingOff { languageChange = nil }
        guard let center else { phase = .offline; return }
        guard !isQuitting else { phase = .error(Self.stopped); return }
        guard !isPatchingOff else {
            if await hasAllFiles(services) { becomeReady() }
            return
        }
        if settings.askBeforeUpdating, await !isPreviewClear(services, center) { return }
        await update(services)
    }

    /// Whether there's nothing to ask before the update. Otherwise the window says what there is.
    private func isPreviewClear(_ services: LauncherServices, _ center: Datacenter) async -> Bool {
        do {
            if try await !services.preview(center.patchServer, chosenLanguage) { return true }
            phase = .updateAvailable
        } catch is URLError {
            patchServerDidNotAnswer(services)
        } catch {
            phase = .error(Self.message(for: error))
        }
        return false
    }

    private func update(_ services: LauncherServices, isRepair: Bool = false) async {
        guard let center else { phase = .offline; return }
        phase = .checking
        lastCheck = nil
        guard !isQuitting else { phase = .error(Self.stopped); return }
        stoppedUpdate = false
        dropUnfinishedLanguage()
        let language = chosenLanguage, start = services.now()
        do {
            let result = try await follow({ try await services.update(center.patchServer, language, isRepair, $0) }) { (progress: PatchProgress) in
                if progress.filesTotal > 0 || progress.dataPatches > 0 || progress.isStuck { self.phase = .updating(progress) }
            }
            refreshBackup(services)
            switch result {
            case .upToDate, .updated:
                if let plan = languageChange?.plan, !services.isLanguagePatched(plan) {
                    // The program files may be in between now, so nothing is played before another check.
                    phase = .languageFailed(plan.to, Self.notPatched(plan.to))
                    return
                }
                guard await hasAllFiles(services) else { return }
                // It may have missed what came out since.
                lastCheck = start
                patchSilence = nil
                if !isBullroarer { downSinceCheck = Set(availability.filter { !$0.value }.keys) }
                finishLanguageChange(services)
                await finishRepair(services)
            case .offline: patchServerDidNotAnswer(services)
            case .failed where stoppedUpdate: await update(services, isRepair: isRepair)
            case .failed(let reason): if await !needsBullroarerAgain() { phase = .updateFailed(reason) }
            case .blocked:
                if await waitUntilIdle(services) { await update(services, isRepair: isRepair) }
            }
        } catch {
            refreshBackup(services)
            phase = .updateFailed(Self.message(for: error))
        }
    }

    /// The update that this stops then fails, and is tried again. So is one from an earlier launch.
    func stopStuckUpdate() {
        guard case .updating(let progress) = phase, progress.isStuck, let services else { return }
        if (try? services.stopStuckPatcher()) == true { stoppedUpdate = true }
    }

    private func refreshBackup(_ services: LauncherServices) {
        guard let state = try? services.backupState() else { return }
        hasBackup = !isBullroarer && (state.kept != nil || state.pending != nil)
    }

    private func becomeReady() {
        // A guest's ticket is used up, so the saved account is next.
        if guest != nil, signedIn == nil, !isAddingAccount, !isBullroarer { if let account { use(account) } else { guest = nil } }
        let state = try? services?.backupState()
        guard let services, state?.activity == .idle else { phase = .updateFailed(interrupted(state)); return }
        if early == .signingIn {
            // Whoever is signing in goes on from here.
            phase = .signingIn
        } else if let problem = earlyProblem {
            earlyProblem = nil
            phase = problem.needsPassword ? .needsSignIn(message: problem.message) : .error(problem.message)
        } else {
            phase = isAccountKnown && !isAddingAccount ? .ready : .needsSignIn(message: nil)
        }
        guard !isBullroarer else { return }
        if warming == nil, settings.preCache {
            warming = Task { await services.warmGameLogic() }
        }
        if refreshingScreens == nil, let config {
            let language = settings.gameLanguage
            refreshingScreens = Task { await services.refreshLoadingScreens(config, language) }
        }
    }

    // MARK: The data files

    /// The language whose files are there. One that's still being added doesn't count.
    private var filesLanguage: GameLanguage { languageChange?.isInPlace == true ? chosenLanguage : settings.gameLanguage }

    /// The patcher reports success even without some of them, and nobody can play like that.
    private func hasAllFiles(_ services: LauncherServices) async -> Bool {
        let missing = await services.missingFiles(filesLanguage, config)
        guard !missing.isEmpty else { return true }
        if isBullroarer {
            if await !needsBullroarerAgain(missing) { phase = .updateFailed("Some of Bullroarer's files are missing.") }
            return false
        }
        phase = .filesBroken(await withDownloadSize(FileDamage(missing: missing), services))
        return false
    }

    private func withDownloadSize(_ damage: FileDamage, _ services: LauncherServices) async -> FileDamage {
        var damage = damage
        do {
            if center == nil, await !loadServerInformation(services), let serverProblem { throw serverProblem }
            guard let config else { return damage }
            let names = damage.names, language = filesLanguage
            damage.downloadSize = try await follow({ (_: @Sendable (Int) -> Void) in try await services.planRepair(names, language, config).downloadSize }) { _ in }
            damage.problem = nil
        } catch is CancellationError {
        } catch { damage.problem = Self.message(for: error) }
        return damage
    }

    /// Reads everything and changes nothing.
    func checkFiles() async {
        guard canCheckFiles, !isQuitting, let services else { return }
        if !phase.isAboutFiles { beforeFileCheck = phase }
        if case .filesBroken(let damage) = phase { broken = damage }
        phase = .checkingFiles(done: 0, total: 0, isAfterRepair: false)
        do {
            let report = try await readFiles(nil, services)
            broken = FileDamage()
            if report == GameDataReport() { phase = .filesInOrder; return }
            // There's no going back to Play without them.
            if !report.missing.isEmpty { lastCheck = nil }
            phase = .filesBroken(await withDownloadSize(FileDamage(damaged: report.damaged, missing: report.missing), services))
        } catch is CancellationError {
            await leaveFiles()
        } catch {
            // Without them, the next step has to be another check.
            if !broken.missing.isEmpty { lastCheck = nil }
            phase = .error(Self.message(for: error))
        }
    }

    private func readFiles(_ names: [String]?, _ services: LauncherServices) async throws -> GameDataReport {
        let language = filesLanguage, config = config
        return try await follow({ report in try await services.checkFiles(names, language, config) { report(($0, $1)) } }) { (read: (done: Int, total: Int)) in
            phase = .checkingFiles(done: read.done, total: read.total, isAfterRepair: names != nil)
        }
    }

    /// Goes back to where the person was. Files that are missing are still missing.
    func leaveFiles() async {
        guard phase.isAboutFiles, let services else { return }
        if case .filesBroken(let damage) = phase, !damage.missing.isEmpty { return }
        if !broken.missing.isEmpty { phase = .filesBroken(broken); return }
        // The person has decided to play with what's there.
        if case .filesBroken = phase, (try? services.backupState())?.unchecked != nil { finishReplacing() }
        switch beforeFileCheck {
        case nil, .ready, .needsSignIn:
            if lastCheck == nil { await check(services) } else { becomeReady() }
            await playIfWaiting()
        case let before?: phase = before
        }
    }

    func cancelFiles() {
        switch phase {
        case .checkingFiles(_, _, isAfterRepair: false), .downloadingFiles, .downloadingBullroarer: cancelQueueing?()
        default: break
        }
    }

    /// What the person can choose to have replaced although nothing is wrong with it.
    func repairChoices() async throws -> [RepairPlan] {
        guard phase == .filesInOrder, let services else { return [] }
        if config == nil, await !loadServerInformation(services), let serverProblem { throw serverProblem }
        guard let config else { return [] }
        return try await services.repairChoices(filesLanguage, config)
    }

    func replaceFiles(_ plan: RepairPlan) async {
        guard phase == .filesInOrder else { return }
        broken = FileDamage(damaged: plan.names, downloadSize: plan.downloadSize)
        await installRepair()
    }

    /// The person agrees to the size of the download first, so it has to be known.
    func repairFiles() async {
        guard let services, !isQuitting else { return }
        if case .filesBroken(let damage) = phase {
            guard damage.downloadSize != nil else {
                phase = .downloadingFiles(done: 0, total: 0)
                phase = .filesBroken(await withDownloadSize(damage, services))
                return
            }
            broken = damage
        } else if case .repairFailed = phase {} else { return }
        await installRepair()
    }

    private func installRepair() async {
        guard let services, !isQuitting else { return }
        guard !isPatchingOff else { phase = .repairFailed(Self.patchingIsOff); return }
        let names = broken.names, language = filesLanguage
        log?.note("Repair of these files asked for: \(names.joined(separator: ", "))")
        phase = .downloadingFiles(done: 0, total: broken.downloadSize ?? 0)
        // Both may need the backups at the same moment.
        await refreshingScreens?.value
        guard let config else { phase = .offline; return }
        do {
            try await follow({ report in
                let plan = try await services.planRepair(names, language, config)
                try await services.installRepair(plan) { report(($0, plan.downloadSize)) }
            }) { (here: (done: Int, total: Int)) in phase = .downloadingFiles(done: here.done, total: here.total) }
        } catch is CancellationError {
            await leaveFiles()
            return
        } catch {
            phase = .repairFailed(Self.message(for: error))
            return
        }
        await update(services, isRepair: true)
        await playIfWaiting()
    }

    /// Looks at the files that a repair replaced, now that they're up to date. It may have been before this launch.
    private func finishRepair(_ services: LauncherServices) async {
        if let normalGame {
            // If this fails, only a few leftovers stay.
            do { try normalGame.services.bullroarer.finish() } catch { log?.note("Bullroarer's downloads couldn't be cleared up: \(Self.message(for: error))") }
            return becomeReady()
        }
        guard let names = (try? services.backupState())?.unchecked else { return becomeReady() }
        phase = .checkingFiles(done: 0, total: 0, isAfterRepair: true)
        do {
            let report = try await readFiles(names, services)
            guard report == GameDataReport() else {
                if !report.missing.isEmpty { lastCheck = nil }
                phase = .filesBroken(await withDownloadSize(FileDamage(damaged: report.damaged, missing: report.missing), services))
                return
            }
            finishReplacing()
            phase = .repaired
        } catch {
            lastCheck = nil
            phase = .error(Self.message(for: error))
        }
    }

    /// If this fails, the files are only checked once more.
    private func finishReplacing() {
        do { try services?.finishRepair() } catch { log?.note("The repair couldn't be cleared up: \(Self.message(for: error))") }
    }

    // MARK: The game's language

    /// Finds out what changing to it takes, so that the person can be asked. Changes nothing.
    func planLanguage(_ language: GameLanguage) async throws -> LanguagePlan? {
        guard canChangeLanguage, language != settings.gameLanguage, let services, let config else { return nil }
        return try await services.planLanguage(settings.gameLanguage, language, config)
    }

    func changeLanguage(_ plan: LanguagePlan, keepsOld: Bool) async {
        guard canChangeLanguage, !isQuitting, plan.from == settings.gameLanguage else { return }
        log?.note("Change to \(plan.to.name) asked for\(keepsOld ? ", keeping \(plan.from.name)" : "")")
        languageChange = LanguageChange(plan: plan, keepsOld: keepsOld)
        await addLanguage()
    }

    /// The old language stays in use until the new one is complete and the patcher is done with it.
    private func addLanguage() async {
        guard let plan = languageChange?.plan, let services, !isQuitting else { return }
        phase = .downloadingLanguage(plan.to, done: 0, total: plan.downloadSize)
        do {
            try await follow({ try await services.installLanguage(plan, $0) }) { (done: Int) in
                self.phase = .downloadingLanguage(plan.to, done: done, total: plan.downloadSize)
            }
        } catch is CancellationError {
            log?.note("The change to \(plan.to.name) was cancelled")
            await giveUpLanguage(services)
            return
        } catch {
            phase = .languageFailed(plan.to, Self.message(for: error))
            return
        }
        languageChange?.isInPlace = true
        // Both may need the backups at the same moment.
        await refreshingScreens?.value
        await update(services)
        await playIfWaiting()
    }

    /// The patcher must never be asked for a language whose files aren't there.
    private func dropUnfinishedLanguage() {
        if languageChange?.isInPlace == false { languageChange = nil }
    }

    private func giveUpLanguage(_ services: LauncherServices) async {
        languageChange = nil
        if lastCheck == nil { await check(services) } else { becomeReady() }
        await playIfWaiting()
    }

    func cancelLanguage() async {
        switch phase {
        case .downloadingLanguage: cancelQueueing?()
        case .languageFailed: if let services { await giveUpLanguage(services) }
        default: break
        }
    }

    /// Only now is the new language up to date, so the old one's files can go.
    private func finishLanguageChange(_ services: LauncherServices) {
        guard let change = languageChange else { return }
        languageChange = nil
        useLanguage(change.plan.to, services)
        guard !change.keepsOld, !change.plan.leftovers.isEmpty else { return }
        // Files that stay cost only space.
        do { try services.removeOldLanguage(change.plan) } catch { log?.note("\(change.plan.from.name) wasn't removed: \(Self.message(for: error))") }
    }

    /// A restored backup, or a game installed some other way, may not have the language that was used last.
    private func matchInstalledLanguage(_ services: LauncherServices) {
        let installed = services.installedLanguages()
        guard !installed.contains(settings.gameLanguage), let other = installed.first else { return }
        log?.note("The game has no \(settings.gameLanguage.name) files, so it's in \(other.name)")
        useLanguage(other, services)
    }

    private func useLanguage(_ language: GameLanguage, _ services: LauncherServices) {
        settings.gameLanguage = language
        refreshingScreens = nil
        guard let config else { return }
        links = LauncherLinks(config, language: language)
        loadingNews = Task { news = (try? await services.news(config, language)) ?? news }
    }

    // MARK: Signing in

    func signIn(username: String, password: Password, remember: Bool) async {
        guard let prompt = signInPrompt, !isQuitting, let services, let center else { return }
        signInName = username
        remembersPassword = remember
        earlyProblem = nil
        if prompt.isChecking { early = .signingIn } else { phase = .signingIn }
        do {
            signedIn = SignIn(try await login(services, center, username, password), date: services.now())
        } catch {
            let message = Self.message(for: error)
            if prompt.isChecking { endEarly(problem: (message, true)) } else { phase = .needsSignIn(message: message) }
            return
        }
        let plays = startsGame(signingInAs: username, remember: remember), before = player
        beforeAdding = nil
        settings.lastUsername = remember ? username : nil
        // Failing to save only means typing the password again next time.
        if remember, settings.useTouchID, let saved = try? credentials.save(Credentials(username: username, password: password)) {
            accounts = credentials.accounts()
            makeCurrent(saved)
        } else if let saved = accounts.first(where: { $0.isNamed(username) }) {
            makeCurrent(saved)
        }
        guest = account?.isNamed(username) == true ? nil : username
        if player != before, let own = settings[player].world, accounts.contains(where: { !$0.isNamed(username) }) { selectWorld(own) }
        if prompt.isChecking {
            await finishEarly(plays: plays)
        } else {
            phase = .ready
            if plays { await start() }
        }
    }

    // MARK: Signing in during a check

    /// Does the signing in now. The game starts when the check is done.
    private func playEarly() async {
        guard offersPlay, !isQuitting, let services, let center else { return }
        earlyProblem = nil
        early = .signingIn
        switch await authenticate(services, center) {
        case .signedIn: await finishEarly(plays: true)
        case .cancelled: endEarly(problem: nil)
        case .needsPassword(let message): endEarly(problem: (message ?? "Sign in to play.", true))
        case .failed(let message): endEarly(problem: (message, false))
        }
    }

    private func finishEarly(plays: Bool) async {
        let isStillWanted = switch phase {
        case .checking, .updating, .signingIn: plays
        default: false
        }
        endEarly(problem: nil)
        early = isStillWanted ? .waiting : .idle
        await playIfWaiting()
    }

    private func endEarly(problem: (message: Message, needsPassword: Bool)?) {
        early = .idle
        earlyProblem = problem
        // The check finished first, and left the rest to this.
        if phase == .signingIn { becomeReady() }
    }

    private func playIfWaiting() async {
        guard early == .waiting, phase == .ready, !isQuitting else { return }
        early = .idle
        await start()
    }

    func cancelEarlyPlay() { if early == .waiting { early = .idle } }

    private func login(_ services: LauncherServices, _ center: Datacenter, _ username: String, _ password: Password) async throws -> Session {
        log?.hide([username])
        log?.hide(password)
        do {
            let session = try await services.login(center.authServer, username, password)
            log?.hide(session)
            log?.note("Signed in")
            askToNotifyAhead()
            return session
        } catch {
            // The server's own words might name the account.
            log?.note("Signing in failed: \(Self.kind(of: error))")
            throw error
        }
    }

    private static func kind(of error: any Error) -> String {
        switch error {
        case LoginError.rejected: "not accepted"
        case LoginError.noSubscription: "no subscription"
        case LoginError.unreachable: "server not reached"
        case LoginError.badReply: "unreadable answer"
        default: "\(type(of: error))"
        }
    }

    /// A ticket lasts only so long, but can be traded for a new one before that. SSG's launcher does this too.
    func keepSignedIn() async {
        guard phase.isSettled, early == .idle, !isQuitting, let services, let center, let signedIn, !refused.contains(signedIn.date),
              services.now().timeIntervalSince(signedIn.date) > Self.renewalInterval,
              lastRenewal.map({ services.now().timeIntervalSince($0) >= 300 }) ?? true else { return }
        await renewSignIn(services, center)
    }

    /// Without a new ticket, the old one stays. One at a time, because SSG may not accept the same one twice.
    private func renewSignIn(_ services: LauncherServices, _ center: Datacenter) async {
        guard let old = signedIn else { return }
        while let renewing {
            await renewing.task.value
            // Otherwise it was for Bullroarer's servers, or the other way around.
            if renewing.date == old.date { return }
        }
        lastRenewal = services.now()
        let task = Task {
            do {
                let new = try await services.renew(old.session, center.authServer)
                log?.hide(new)
                log?.note("Sign-in renewed")
                // Someone may have signed out or started the game in the meantime.
                if signedIn?.date == old.date { signedIn = SignIn(new, date: services.now(), start: old.start) }
            } catch {
                log?.note("The sign-in couldn't be renewed: \(Self.kind(of: error))")
                if case LoginError.rejected = error { refused.insert(old.date) }
            }
            renewing = nil
        }
        renewing = (old.date, task)
        await task.value
    }

    private enum Authentication { case signedIn, cancelled, needsPassword(Message?), failed(Message) }

    /// Uses the saved password, unless someone signed in a moment ago.
    private func authenticate(_ services: LauncherServices, _ center: Datacenter) async -> Authentication {
        let name = accountName, old = signedIn
        // Whether renewing makes more than a day of a sign-in isn't known, so an old one has to be renewed right now.
        let isTooOld = old.map { services.now().timeIntervalSince($0.start) > Self.ticketLifetime } ?? false
        if let old, isTooOld || services.now().timeIntervalSince(old.date) > Self.renewalInterval { await renewSignIn(services, center) }
        // The check may have ended in the meantime, and another account been chosen.
        guard name == accountName else { return .cancelled }
        // A renewal that went wrong some other way says nothing about the ticket.
        if let old, signedIn?.date == old.date, isTooOld || refused.contains(old.date) { signedIn = nil }
        guard signedIn == nil else { return .signedIn }
        guard guest == nil, let account else {
            // Nobody else is signed in instead without being asked, but can be.
            if account != nil { beforeAdding = (.ready, signInName, remembersPassword) }
            return .needsPassword(nil)
        }
        do {
            let saved = try await credentials.unlock(account, reason: Self.unlockReason.shown)
            // The check may have ended in the meantime, and another account been chosen.
            guard isCurrent(account) else { return .cancelled }
            let session = try await login(services, center, saved.username, saved.password)
            guard isCurrent(account) else { return .cancelled }
            signedIn = SignIn(session, date: services.now())
            return .signedIn
        } catch CredentialError.cancelled {
            return .cancelled
        } catch CredentialError.unusable {
            return .needsPassword("The saved password couldn't be read. Enter it again.")
        } catch LoginError.rejected(let message) {
            return .needsPassword(Message(verbatim: message))
        } catch {
            return .failed(Self.message(for: error))
        }
    }

    /// Forgets the current account. With others saved, the next one takes its place.
    func signOut() {
        guard phase.isSettled else { return }
        if guest != nil, let account {
            settings.subscriptionID = nil
            return use(account)
        }
        if let account, let index = accounts.firstIndex(of: account), accounts.count > 1 {
            try? credentials.delete(account)
            accounts.remove(at: index)
            settings[account.id] = .init()
            return use(accounts[index % accounts.count])
        }
        forgetSavedAccounts()
        (guest, signedIn, beforeAdding) = (nil, nil, nil)
        signInName = settings.lastUsername ?? ""
        settings.subscriptionID = nil
        if case .ready = phase { phase = .needsSignIn(message: nil) }
    }

    func setUseTouchID(_ isOn: Bool) {
        settings.useTouchID = isOn
        guard !isOn else { return }
        let name = accountName
        forgetSavedAccounts()
        // Whoever is signed in stays, but isn't saved anymore.
        guard signedIn == nil else { return guest = name }
        if isAddingAccount {
            beforeAdding = nil
            if signInName.isEmpty { signInName = settings.lastUsername ?? "" }
        }
        if phase == .ready { phase = .needsSignIn(message: nil) }
    }

    /// The world and subscription stay for whoever signs in next, as long as they aren't a guest's already.
    private func forgetSavedAccounts() {
        try? credentials.deleteAll()
        if guest == nil, let id = settings.accountID { settings[nil] = settings[id] }
        settings.forgetSavedAccounts()
        (accounts, account) = ([], nil)
    }

    // MARK: Accounts

    private func loadAccounts() {
        accounts = credentials.accounts()
        log?.hide(accounts.map(\.username))
        if let account = accounts.first(where: { $0.id == settings.accountID }) ?? accounts.first {
            makeCurrent(account)
            settings.lastUsername = account.username
        } else {
            account = nil
        }
        if signInName.isEmpty { signInName = settings.lastUsername ?? "" }
        log?.hide([signInName])
    }

    private func makeCurrent(_ account: SavedAccount) {
        self.account = account
        // The first saved account takes over what was chosen before there could be more than one.
        if settings.accountID == nil {
            settings[account.id] = settings[nil]
            settings[nil] = .init()
        }
        settings.accountID = account.id
    }

    /// Nobody is asked for a fingerprint until Play is pressed.
    func switchAccount(to account: SavedAccount) {
        guard phase.isSettled, accounts.contains(account) else { return }
        if isCurrent(account) { cancelAdding() } else { use(account) }
    }

    /// Goes on as this account, which signs in again.
    private func use(_ account: SavedAccount) {
        makeCurrent(account)
        (guest, signedIn, beforeAdding, earlyProblem) = (nil, nil, nil, nil)
        settings.lastUsername = account.username
        (signInName, remembersPassword) = (account.username, true)
        selectWorld(settings[account.id].world)
        switch phase {
        case .needsSignIn: phase = .ready
        // The problem may have been the other account's.
        case .error where center != nil && hasRecovered && lastCheck != nil: becomeReady()
        default: break
        }
    }

    /// Without a world of its own, an account starts from the one that's chosen.
    private func selectWorld(_ name: String?) {
        if !isBullroarer, let world = name.flatMap({ matchWorld($0, in: worlds) }) { selectedWorld = world }
    }

    func addAccount() {
        guard canAddAccount else { return }
        beforeAdding = (phase, signInName, remembersPassword)
        earlyProblem = nil
        (signInName, remembersPassword) = ("", true)
        phase = .needsSignIn(message: nil)
    }

    func cancelAdding() {
        guard let before = beforeAdding else { return }
        (beforeAdding, earlyProblem) = (nil, nil)
        (signInName, remembersPassword) = (before.name, before.remembers)
        if case .needsSignIn = phase { phase = before.phase }
        if guest != nil, signedIn == nil, let account { use(account) }
    }

    // MARK: Playing

    func play() async {
        log?.note("Play pressed")
        await start()
    }

    private func start() async {
        if phase == .checking { return await playEarly() }
        guard phase == .ready, let services, let center else { return }
        do {
            // Someone else's game: wait for it, but don't start another when it ends.
            guard try services.gameProcess() == .none else {
                if await waitUntilIdle(services) { becomeReady() }
                return
            }
        } catch {
            phase = .error(Self.message(for: error))
            return
        }
        phase = .signingIn
        if mayNeedUpdate(services) {
            early = .waiting
            await check(services)
            guard early == .waiting, phase == .ready else { early = .idle; return }
            early = .idle
            phase = .signingIn
        }
        await signInAndLaunch(services, center)
    }

    private func signInAndLaunch(_ services: LauncherServices, _ center: Datacenter) async {
        switch await authenticate(services, center) {
        case .signedIn: await launch(services)
        case .cancelled: phase = isAccountKnown ? .ready : .needsSignIn(message: nil)
        case .needsPassword(let message): phase = .needsSignIn(message: message)
        case .failed(let message): phase = .error(message)
        }
    }

    private func mayNeedUpdate(_ services: LauncherServices) -> Bool {
        guard let lastCheck else { return true }
        if isBullroarer { return services.now().timeIntervalSince(lastCheck) > Self.bullroarerCheckLifetime }
        return selectedWorld.map { downSinceCheck.contains($0.id) } ?? true || UpdateSchedule.mayHaveBroughtAnUpdate(since: lastCheck, by: services.now())
    }

    func choose(_ subscription: Subscription) async {
        guard case .chooseSubscription = phase, let services, let center else { return }
        if isBullroarer { bullroarerSubscription = subscription.id } else { settings[player].subscription = subscription.id }
        // The choice may have waited for hours.
        phase = .signingIn
        await signInAndLaunch(services, center)
    }

    func cancelQueue() { cancelQueueing?() }

    private func launch(_ services: LauncherServices) async {
        guard let session = signedIn?.session, let center, let config, let world = selectedWorld else { return becomeReady() }
        let chosen = isBullroarer ? bullroarerSubscription : settings[player].subscription
        guard session.subscriptions.contains(where: \.canPlay) else {
            // Another try asks SSG again.
            signedIn = nil
            log?.note("Every subscription is banned")
            phase = .error("SSG has blocked this account from playing LOTRO. Only SSG's support can help with that.")
            return
        }
        guard let subscription = session.subscriptions.count == 1 ? session.subscriptions.first : session.subscriptions.first(where: { $0.id == chosen && $0.canPlay }) else {
            phase = .chooseSubscription(session.subscriptions)
            return
        }
        if subscription.standing != .active { log?.note("The subscription's state: \(subscription.standing.rawValue)") }
        phase = .starting
        do {
            guard try services.gameProcess() == .none else {
                if await waitUntilIdle(services) { becomeReady() }
                return
            }
            if !isBullroarer {
                do { try services.bullroarer.endSettings() } catch {
                    phase = .error("LOTRO wasn't started, because your game settings from before Bullroarer couldn't be put back. \(Self.message(for: error))")
                    return
                }
            }
            let status = try await services.status(world)
            if isBullroarer {
                bullroarer.isUp = status != nil
            } else {
                // This is newer than what a refresh may still bring.
                dropReading()
                // Whoever is on the way in doesn't need to be told.
                if status != nil { awaitedWorld = nil }
                record([world.id: status != nil])
                followOutage()
            }
            guard let status else {
                phase = .error(Self.unavailable(world))
                return
            }
            if !isBullroarer, settings.playedLanguage != settings.gameLanguage {
                do { try services.savePreferences(settings.gameLanguage) } catch {
                    log?.note("The game's settings couldn't be copied: \(Message(error))")
                    phase = .error("LOTRO wasn't started, because a copy of your game settings couldn't be saved first.")
                    return
                }
                settings.playedLanguage = settings.gameLanguage
            }
            let request = LaunchRequest(config: config, authServer: center.authServer, world: world, status: status, session: session,
                                        subscription: subscription, language: isBullroarer ? .english : settings.gameLanguage, client: settings.client, resetDisplay: settings.resetDisplayOnce)
            do {
                try await follow({ try await services.queue(request, $0) }) { (position: Int) in self.phase = .queued(position: position) }
            } catch is CancellationError {
                phase = .ready
                return
            }
            phase = .starting
            // SSG may not accept a ticket twice, so another try signs in again.
            signedIn = nil
            if let own = normalGame?.services.bullroarer {
                do { try own.beginSettings() } catch {
                    log?.note("The normal game settings couldn't be copied: \(Message(error))")
                    phase = .error("Bullroarer wasn't started, because a copy of your normal game settings couldn't be saved first.")
                    return
                }
            }
            var isGameInFront = false
            let focusing = Task {
                while !Task.isCancelled {
                    if services.bringGameForward() { isGameInFront = true; return }
                    try await services.pause(.milliseconds(500))
                }
            }
            defer { focusing.cancel() }
            switch try await services.startGame(request) {
            case .running: break
            // It may still come, so Bullroarer's settings stay until something else needs the normal ones.
            case .neverAppeared: phase = .error("The game didn't start. CrossOver may need attention."); return
            case .exitedEarly:
                phase = .error(Self.closedEarly(subscription.standing))
                _ = endBullroarerSettings()
                return
            }
            if isBullroarer {
                phase = .playing
                // The launcher has to stay for what comes after the game.
                while try services.gameProcess() == .game { try await services.pause(.seconds(2)) }
                if endBullroarerSettings() { becomeReady() } else { phase = .error("Your normal game settings couldn't be put back yet. The launcher will try again before it starts LOTRO.") }
                return
            }
            settings[player].world = world.id
            settings.resetDisplayOnce = false
            phase = .playing
            guard settings.keepOpen else {
                // Only an app that's still open can hand over the front. A game that never shows a window isn't waited for long.
                for _ in 0..<60 where !isGameInFront {
                    guard try services.gameProcess() == .game else { break }
                    try await services.pause(.milliseconds(500))
                }
                quit()
                return
            }
            while try services.gameProcess() == .game { try await services.pause(.seconds(2)) }
            becomeReady()
        } catch {
            signedIn = nil
            phase = .error(Self.message(for: error))
        }
    }

    func openOfficialLauncher() async {
        guard phase.isSettled, !isBullroarer, let services else { return }
        log?.note("Official launcher asked for")
        do {
            try services.bullroarer.endSettings()
            try services.openOfficialLauncher()
            phase = .busy(.officialLauncher)
            // It takes a moment to appear.
            for _ in 0..<30 where try services.gameProcess() == .none { try await services.pause(.seconds(1)) }
        } catch {
            phase = .error(Self.message(for: error))
            return
        }
        guard await waitUntilIdle(services) else { return }
        await open()
    }

    // MARK: Bullroarer

    /// The world that the menu shows, by name.
    var chosenWorld: String? { isBullroarer ? BullroarerWatch.name : selectedWorld?.id }
    /// `nil` when the servers didn't say.
    var isChosenWorldUp: Bool? { isBullroarer ? bullroarer.isUp : selectedWorld.flatMap { availability[$0.id] } }
    /// Only from a normal game that's in order, so that there's something to come back to.
    var canChooseBullroarer: Bool { phase == .ready && !isBullroarer && !isDeletingBullroarer && bullroarer.isUp == true }

    func chooseWorld(_ name: String) async {
        if name == BullroarerWatch.name { return await enterBullroarer() }
        guard let world = worlds.first(where: { $0.id == name }) else { return }
        if !isBullroarer { selectedWorld = world } else if phase.isSettled { returnToNormalGame(world) }
    }

    private func enterBullroarer() async {
        guard canChooseBullroarer, !isQuitting, let services else { return }
        log?.note("Bullroarer chosen")
        loadingNews?.cancel()
        normalGame = NormalGame(services: services, center: center, config: config, lastCheck: lastCheck, links: links, news: news, world: selectedWorld,
                                signedIn: signedIn, accountName: accountName, player: player)
        self.services = services.bullroarer.game(services)
        // A ticket is only good for the servers that gave it out.
        (center, config, lastCheck, signedIn) = (nil, nil, nil, nil)
        (links, news, hasBackup, awaitedWorld) = (LauncherLinks(), [], false, nil)
        await open()
    }

    /// Goes back to the normal game and the world chosen before.
    func leaveBullroarer() { if phase.isSettled { returnToNormalGame(nil) } }

    private func returnToNormalGame(_ world: World?) {
        guard let normal = normalGame else { return }
        log?.note("Bullroarer left")
        loadingNews?.cancel()
        _ = endBullroarerSettings()
        normalGame = nil
        (services, center, config, lastCheck, links, news) = (normal.services, normal.center, normal.config, normal.lastCheck, normal.links, normal.news)
        signedIn = accountName == normal.accountName ? normal.signedIn : nil
        (hasRecovered, beforeAdding, earlyProblem, stoppedUpdate) = (true, nil, nil, false)
        selectedWorld = world ?? normal.world
        // As when another account is chosen beside the normal game.
        if world == nil, player != normal.player { selectWorld(settings[player].world) }
        refreshBackup(normal.services)
        becomeReady()
    }

    private func endBullroarerSettings() -> Bool {
        guard let normalGame else { return true }
        do { try normalGame.services.bullroarer.endSettings(); return true } catch {
            log?.note("The normal game settings aren't back yet: \(Self.message(for: error))")
            return false
        }
    }

    private func openBullroarer() async {
        guard let services, let own = normalGame?.services.bullroarer else { return }
        phase = .checking
        (hasRecovered, stoppedUpdate, lastCheck) = (false, false, nil)
        do {
            let center = try await services.datacenter(), config = try await services.config(center.configURL)
            (self.center, self.config) = (center, config)
            links = LauncherLinks(config)
            // Without news, the list is only empty.
            loadingNews = Task {
                let latest = (try? await services.news(config, .english)) ?? []
                if isBullroarer, !Task.isCancelled { news = latest }
            }
            selectedWorld = matchWorld(BullroarerWatch.name, in: center.worlds) ?? center.worlds.first
        } catch {
            log?.note("Bullroarer's information couldn't be loaded: \(Self.message(for: error))")
            phase = .error("Bullroarer's server isn't answering. It may have closed.")
            return
        }
        guard await waitUntilIdle(services) else { return }
        do {
            try own.endSettings()
            _ = try services.recover()
            hasRecovered = true
        } catch {
            phase = .error(Self.message(for: error))
            return
        }
        await check(services)
    }

    /// Whatever was cut short is taken up again, because there's no backup to go back to.
    private func checkBullroarer(_ services: LauncherServices, _ own: BullroarerServices) async {
        guard let center, let config else { return await openBullroarer() }
        guard !isQuitting else { phase = .error(Self.stopped); return }
        guard !isPatchingOff else { phase = .error(Self.patchingIsOff); return }
        do {
            if let plan = try await own.plan(config, []) { return await offerBullroarer(plan) }
            if settings.askBeforeUpdating, try services.backupState().activity == .idle, await !isPreviewClear(services, center) { return }
        } catch {
            phase = .error(Self.message(for: error))
            return
        }
        await update(services)
    }

    /// The person agrees to the size of the download first.
    private func offerBullroarer(_ plan: BullroarerPlan) async {
        if plan.downloadSize > 0 { phase = .bullroarerNeeded(plan) } else { await setUpBullroarer(plan) }
    }

    func downloadBullroarer() async {
        guard case .bullroarerNeeded(let plan) = phase else { return }
        await setUpBullroarer(plan)
    }

    private func setUpBullroarer(_ plan: BullroarerPlan) async {
        guard !isQuitting, let services, let config, let own = normalGame?.services.bullroarer else { return }
        phase = .downloadingBullroarer(done: 0, total: plan.fullSize)
        // It may still be changing the game that this one starts from.
        await refreshingScreens?.value
        do {
            defer { bullroarer.hasFiles = own.exists() }
            try await follow({ try await own.install(plan, config, $0) }) { (done: Int) in phase = .downloadingBullroarer(done: done, total: plan.fullSize) }
        } catch is CancellationError {
            log?.note("The download of Bullroarer was cancelled")
            returnToNormalGame(nil)
            return
        } catch {
            phase = .bullroarerFailed(plan, Self.message(for: error))
            return
        }
        await update(services)
    }

    /// Whether other data files have to be downloaded, because the patch server refused these, or some are missing.
    private func needsBullroarerAgain(_ missing: [String] = []) async -> Bool {
        guard let config, let own = normalGame?.services.bullroarer else { return false }
        do {
            guard let plan = try await own.plan(config, missing) else { return false }
            await offerBullroarer(plan)
        } catch {
            phase = .error(Self.message(for: error))
        }
        return true
    }

    /// Keeps what's known about the test server up to date until its task is cancelled. Nothing about the other worlds waits for it.
    func watchBullroarer() async {
        while !Task.isCancelled {
            await lookAtBullroarer(ifOlderThan: 300)
            let pause = services?.pause ?? { try await Task.sleep(for: $0) }
            guard (try? await pause(.seconds(10))) != nil else { return }
        }
    }

    func lookAtBullroarer(ifOlderThan age: TimeInterval) async {
        guard !isQuitting, !isLooking, let services = normalGame?.services ?? services,
              lastLook.map({ services.now().timeIntervalSince($0) >= age }) ?? true else { return }
        (isLooking, lastLook) = (true, services.now())
        defer { isLooking = false }
        let answer = await BullroarerWatch.Answer(services.bullroarer.look)
        // Only the other worlds tell whether a problem is Bullroarer's alone. While they haven't answered, it's asked again soon.
        if answer != .open, worlds.isEmpty || reading != nil { lastLook = nil }
        let isRestFine = !serversAreDown && worlds.contains { availability[$0.id] == true }
        let wasUp = bullroarer.isUp
        // The other worlds keep their status while this Mac is offline.
        bullroarer.hear(answer, now: services.now(), isRestFine: answer == .open ? true : isRestFine ? await services.isOnline() : false)
        if let isUp = bullroarer.isUp, isUp != wasUp { log?.note("\(BullroarerWatch.name) is \(isUp ? "available" : "unavailable")") }
    }

    var canDeleteBullroarer: Bool { bullroarer.hasFiles && phase.isSettled && !isDeletingBullroarer }
    /// Whether to ask now if the files should go. Not in the middle of something else.
    var offersBullroarerDeletion: Bool { bullroarer.offersDeletion && canDeleteBullroarer && !isQuitting }
    func bullroarerSize() -> Int { (normalGame?.services ?? services)?.bullroarer.size() ?? 0 }

    func deleteBullroarer() async throws {
        guard canDeleteBullroarer else { return }
        leaveBullroarer()
        guard let own = services?.bullroarer else { return }
        log?.note("Deleting Bullroarer's files asked for")
        isDeletingBullroarer = true
        defer { (isDeletingBullroarer, bullroarer.hasFiles) = (false, own.exists()) }
        try await Task.detached { try own.delete() }.value
    }

    // MARK: Helpers

    #if DEBUG
    /// For screenshots of states that are hard to hold still.
    func show(_ phase: Phase, early: Early = .idle, isSignedOut: Bool = false) {
        self.phase = phase
        self.early = early
        account = isSignedOut ? nil : accounts.first
    }
    #endif

    /// Runs work that reports values, handling each in order before the result is returned.
    private func follow<Value: Sendable, Output: Sendable>(
        _ work: @escaping @Sendable (@escaping @Sendable (Value) -> Void) async throws -> Output, each: (Value) -> Void
    ) async throws -> Output {
        let (values, continuation) = AsyncStream.makeStream(of: Value.self)
        let task = Task.detached {
            defer { continuation.finish() }
            return try await work { continuation.yield($0) }
        }
        cancelQueueing = { task.cancel() }
        defer { cancelQueueing = nil }
        for await value in values { each(value) }
        return try await task.value
    }

    static func notPatched(_ language: GameLanguage) -> Message { "LOTRO's patcher didn't change the game to \(language)." }

    /// The state may have nothing to do with it, but it's the first thing to look at.
    private static func closedEarly(_ standing: Subscription.Standing) -> Message {
        let closed: Message = "The game closed right after it started."
        let reason: Message? = switch standing {
        case .suspended: "SSG says that this subscription is suspended."
        case .expired: "SSG says that this subscription has expired."
        case .expiredTrial: "SSG says that this trial has expired."
        case .active, .banned, .unknown: nil
        }
        return reason.map { "\(closed) \($0)" } ?? closed
    }

    private static func unavailable(_ world: World) -> Message { "\(world.id) isn't available right now." }

    nonisolated static func name(of process: GameProcess) -> Message {
        switch process {
        case .none: "Nothing"
        case .game: "The game"
        case .officialLauncher: "The official launcher"
        case .patcher: "LOTRO's patcher"
        }
    }

    static func message(for error: any Error) -> Message {
        switch error {
        case let error as ServerError: error.reason
        // The second is SSG's wording for a wrong username or password.
        case LoginError.rejected(let message): message.isEmpty || message.contains("Subscriber Formal Entity") ? "LOTRO didn't accept that username and password." : Message(verbatim: message)
        case LoginError.noSubscription: "This account has no LOTRO subscription."
        case LoginError.unreachable: "The sign-in server couldn't be reached."
        case LoginError.badReply: "The sign-in server gave an answer that couldn't be read. It may be down for maintenance."
        case BackupError.system(let reason): reason
        case BackupError.noBackup: "There's no usable backup."
        case BackupError.busy: "The game, or another copy of this app, is using the game folder. Try again when it's done."
        case BackupError.restoreUnfinished: "An earlier restore didn't finish. Quit and open the app again."
        default: Message(error)
        }
    }
}
