import Foundation
import LotroKit

/// Where the app keeps the account, the backups and the patcher's log.
private let folder = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher")

extension ActivityLog {
    static let live = ActivityLog(folder: folder.appending(path: "Logs"))
}

/// The versions that matter when something goes wrong.
func versions(_ install: GameInstall?) -> String {
    let app = Bundle.main.infoDictionary ?? [:]
    // The tool is inside the app, at Contents/SharedSupport/CrossOver/bin/wine.
    let crossOver = install.map { (0..<5).reduce($0.wine) { url, _ in url.deletingLastPathComponent() } }
    let crossOverVersion = crossOver.flatMap { NSDictionary(contentsOf: $0.appending(path: "Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }
    // `ProcessInfo` says it in the Mac's language.
    let system = NSDictionary(contentsOf: URL(filePath: "/System/Library/CoreServices/SystemVersion.plist")) ?? [:]
    return "LOTRO Launcher \(app["CFBundleShortVersionString"] ?? "?") (\(app["SourceVersion"] ?? "development")), macOS Version \(system["ProductVersion"] ?? "?") (Build \(system["ProductBuildVersion"] ?? "?")), CrossOver \(crossOverVersion ?? "not found")"
}

func saveDiagnosticReport(to file: URL, install: GameInstall?) throws {
    let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    let about = """
    \(versions(install))
    Free space: \(space.map { $0.formatted(.byteCount(style: .file).locale(Locale(identifier: "en_US"))) } ?? "unknown")
    Made at \(Date.now.formatted(.iso8601))

    This report has no password, login ticket or account name in it. Look through it before you share it.
    """
    try DiagnosticReport(folder: folder, gameFolder: install?.gameFolder, log: .live, about: about).save(to: file)
}

extension EnclaveCredentialStore {
    static let live = EnclaveCredentialStore(folder: folder)
}

extension LauncherServices {
    static func live(_ install: GameInstall) -> LauncherServices {
        let note: @Sendable (String) -> Void = { ActivityLog.live.note($0) }
        note("Opened: \(versions(install))")
        let plainHTTP = URLSessionHTTP(), http = NotingHTTP(plainHTTP, note: note), processes = SystemProcessRunner()
        let client = ServerClient(http: http)
        // For what's asked every few minutes. Noting each failure would fill the log.
        let polling = ServerClient(http: NotingHTTP(plainHTTP, changesOnly: true, note: note))
        let backups = BackupStore(gameFolder: install.gameFolder, storage: folder.appending(path: "Backups"), note: note)
        let pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        let runner = GameRunner(install: install, processes: processes, pause: pause)
        // Only previews and updates use the patch server's address and the language.
        let updater: @Sendable (String, GameLanguage) -> Updater = {
            Updater(install: install, patchServer: $0, language: $1, processes: processes, backups: backups, logFolder: folder.appending(path: "Logs"), note: note, pause: pause)
        }

        let languages = LanguageFiles(server: URLSessionDownloader(), processes: processes, gameFolder: install.gameFolder, staging: folder.appending(path: "Language Files"),
                                      backups: backups, freeSpace: { try freeSpace(on: folder) }, note: note, pause: pause)
        let data = GameData(server: URLSessionDownloader(), processes: processes, gameFolder: install.gameFolder, staging: folder.appending(path: "Repair Files"),
                            records: folder.appending(path: "Game Files.json"), backups: backups, freeSpace: { try freeSpace(on: folder) }, note: note, pause: pause)
        /// The Mac would go to sleep in the middle of something long.
        @Sendable func awake<Output>(_ reason: String, _ work: () async throws -> Output) async rethrows -> Output {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: reason)
            defer { ProcessInfo.processInfo.endActivity(activity) }
            return try await work()
        }
        // Only these accept the test server's expired certificate, and only for that server.
        let plainTestHTTP = URLSessionHTTP.testServer, testHTTP = NotingHTTP(plainTestHTTP, note: note)
        let testClient = ServerClient(testServer: testHTTP), testPolling = ServerClient(testServer: NotingHTTP(plainTestHTTP, changesOnly: true, note: note))
        let gameSettings = URL.documentsDirectory.appending(path: "The Lord of the Rings Online"), preferences = gameSettings.appending(path: "UserPreferences.ini")
        let testFiles = BullroarerFiles(normal: install, normalBackups: backups, storage: folder, server: URLSessionDownloader(), processes: processes, logFolder: folder.appending(path: "Logs"),
                                        freeSpace: { try freeSpace(on: folder) }, note: note, pause: pause)
        let sharedSettings = SharedSettings(folder: gameSettings, storage: folder, processes: processes, note: note)

        let bullroarer = BullroarerServices(
            look: {
                guard let world = try await testPolling.datacenter().worlds.first else { return false }
                return try await testPolling.status(of: world) != nil
            },
            game: { $0.changed(for: testFiles, client: testClient, http: testHTTP, polling: testPolling, runner: GameRunner(install: testFiles.install, processes: processes, pause: pause), note: note) },
            plan: { try await testFiles.plan($0, missing: $1) },
            install: { plan, config, onProgress in
                try await awake("Downloading Bullroarer") { try await testFiles.install(plan, config, onProgress: onProgress) }
            },
            finish: { try testFiles.finish() },
            exists: { testFiles.exists },
            size: { testFiles.size() },
            delete: { try testFiles.delete() },
            beginSettings: { try sharedSettings.begin(now: .now) },
            endSettings: { try sharedSettings.end() }
        )

        return LauncherServices(
            datacenter: { try await client.datacenter() },
            config: { try await client.config(at: $0) },
            status: { try await polling.status(of: $0) },
            checkServers: { _ = try await polling.config(at: try await polling.datacenter().configURL) },
            isOnline: {
                // SSG's website isn't one of the game's servers. Any answer will do.
                var request = URLRequest(url: URL(string: "https://www.lotro.com/")!)
                request.httpMethod = "HEAD"
                return (try? await plainHTTP.send(request)) != nil
            },
            news: { try await readNews($0, $1, http) },
            lastPlayedWorld: { (try? String(contentsOf: preferences, encoding: .utf8)).flatMap(LotroKit.lastPlayedWorld(preferencesINI:)) },
            login: { try await LoginClient(http: http).login(server: $0, username: $1, password: $2) },
            renew: { try await LoginClient(http: http).renew($0, server: $1) },
            queue: { try await wait(for: $0, http: http, pause: pause, onPosition: $1) },
            preview: { try await updater($0, $1).preview() },
            update: {
                data.rememberFiles()
                // A game that lacks files mustn't replace a good backup.
                return try await updater($0, $1).update(isRepair: $2 || data.hasLostFiles($1), onProgress: $3)
            },
            restore: { try await updater("", .english).restore() },
            backupState: { try backups.current() },
            recover: { try updater("", .english).recover() },
            expireBackup: {
                try updater("", .english).expireBackup(now: .now)
                try languages.expireDownloads(now: .now)
                try data.expireDownloads(now: .now)
                // Trouble with the test server's files mustn't keep anyone from playing.
                do { try testFiles.expire(now: .now) } catch { note("Bullroarer's leftovers are still there: \(Message(error))") }
            },
            // A patcher may also be left over from Bullroarer.
            stopSilentPatcher: {
                if (try? await testFiles.stopSilentPatcher()) == true { return true }
                return try await updater("", .english).stopSilentPatcher()
            },
            stopStuckPatcher: { try testFiles.stopStuckPatcher() || updater("", .english).stopStuckPatcher() },
            gameProcess: { try processes.gameProcess() },
            startGame: { request in try await start(request, with: runner, note: note) },
            bringGameForward: { handFront(toProgram: "lotroclient") },
            openOfficialLauncher: { try runner.openOfficialLauncher() },
            warmGameLogic: { _ = await LotroKit.warmGameLogic(in: install.gameFolder) },
            refreshLoadingScreens: { config, language in
                guard let list = config["URL.DownloadFilesList"].flatMap(URL.init(string:)) else { return }
                // The images already in the game stay if this fails.
                _ = try? await LoadingScreens(http: http, gameFolder: install.gameFolder, backups: backups, records: folder.appending(path: "LoadingScreens.json")).refresh(list: list, language: language)
            },
            installedLanguages: { GameLanguage.installed(in: install.gameFolder) },
            planLanguage: { try await languages.plan(from: $0, to: $1, config: $2) },
            installLanguage: { plan, onProgress in
                try await awake("Downloading a game language") { try await languages.install(plan, onProgress: onProgress) }
            },
            isLanguagePatched: { languages.isPatched($0) },
            removeOldLanguage: { try languages.remove($0) },
            savePreferences: { try saveCopy(ofPreferences: preferences, before: $0, in: folder.appending(path: "Saved Game Settings"), now: .now) },
            missingFiles: { await data.missing($0, $1) },
            checkFiles: { names, language, config, onProgress in
                try await awake("Checking the game files") { try await data.check(names, language, config, onProgress: onProgress) }
            },
            planRepair: { try await data.plan($0, $1, $2) },
            repairChoices: { try await data.plans($0, $1) },
            installRepair: { plan, onProgress in
                try await awake("Downloading game files") { try await data.install(plan, onProgress: onProgress) }
            },
            finishRepair: { try data.finishRepair() },
            allowNotifications: { await Notifications.live.allow() },
            notify: { await Notifications.live.post($0.shown, $1.shown) },
            bullroarer: bullroarer,
            now: { .now },
            pause: pause
        )
    }

    /// The same for Bullroarer: its own servers and game files, and nothing that changes the normal game.
    private func changed(for files: BullroarerFiles, client: ServerClient, http: any HTTP, polling: ServerClient, runner: GameRunner, note: @escaping @Sendable (String) -> Void) -> LauncherServices {
        var services = self
        let pause = pause
        services.datacenter = { try await client.datacenter() }
        services.config = { try await client.config(at: $0) }
        services.status = { try await polling.status(of: $0) }
        services.checkServers = { _ = try await polling.config(at: try await polling.datacenter().configURL) }
        services.news = { try await readNews($0, $1, http) }
        services.login = { try await LoginClient(http: http).login(server: $0, username: $1, password: $2) }
        services.renew = { try await LoginClient(http: http).renew($0, server: $1) }
        services.queue = { try await wait(for: $0, http: http, pause: pause, onPosition: $1) }
        services.preview = { server, _ in try await files.preview(server) }
        services.update = { server, _, _, onProgress in try await files.update(server, onProgress: onProgress) }
        services.backupState = { try files.state() }
        services.recover = { try files.recover(); return try files.state() }
        services.startGame = { try await start($0, with: runner, note: note) }
        services.missingFiles = { _, config in await files.missing(config) }
        // The model doesn't use these for Bullroarer. If it ever did, the normal game still mustn't change.
        services.restore = { throw BackupError.noBackup }
        services.expireBackup = {}
        services.warmGameLogic = {}
        services.refreshLoadingScreens = { _, _ in }
        services.planLanguage = { _, _, _ in throw CocoaError(.featureUnsupported) }
        services.installLanguage = { _, _ in throw CocoaError(.featureUnsupported) }
        services.removeOldLanguage = { _ in throw CocoaError(.featureUnsupported) }
        services.checkFiles = { _, _, _, _ in throw CocoaError(.featureUnsupported) }
        services.planRepair = { _, _, _ in throw CocoaError(.featureUnsupported) }
        services.repairChoices = { _, _ in [] }
        services.installRepair = { _, _ in throw CocoaError(.featureUnsupported) }
        services.finishRepair = {}
        services.savePreferences = { _ in }
        return services
    }
}

private func readNews(_ config: LauncherConfig, _ language: GameLanguage, _ http: any HTTP) async throws -> [NewsItem] {
    guard let address = config["URL.NewsFeed"]?.replacing("{lang}", with: language.rawValue), let url = URL(string: address) else { return [] }
    return try parseNews(try await http.send(URLRequest(url: secured(url))).0)
}

private func wait(for request: LaunchRequest, http: any HTTP, pause: @escaping @Sendable (Duration) async throws -> Void, onPosition: @Sendable (Int) -> Void) async throws {
    try await LoginQueue(http: http, config: request.config, pause: pause).wait(
        status: request.status, session: request.session, subscription: request.subscription, onPosition: onPosition)
}

private func start(_ request: LaunchRequest, with runner: GameRunner, note: @Sendable (String) -> Void) async throws -> GameRunner.StartResult {
    let clock = ContinuousClock(), start = clock.now
    let result = try await runner.start(runner.arguments(
        config: request.config, authServer: request.authServer, world: request.world, status: request.status, session: request.session,
        subscription: request.subscription, language: request.language, client: request.client, resetDisplay: request.resetDisplay))
    note("Start of \(request.client.rawValue) on \(request.world.id): \(result) after \(Int((clock.now - start) / .seconds(1))) s")
    return result
}

/// Looks in the usual places, or where the person said to look.
@MainActor func locateGame(_ settings: LauncherSettings) throws(LocateError) -> GameInstall {
    let crossOver = settings.crossOverPath.map { URL(filePath: $0) } ?? URL(filePath: "/Applications/CrossOver.app")
    let bottles = settings.bottlesPath.map { URL(filePath: $0) } ?? URL.applicationSupportDirectory.appending(path: "CrossOver/Bottles")
    // Either a bottle or the folder that holds the bottles can be chosen.
    if FileManager.default.fileExists(atPath: bottles.appending(path: "drive_c").path) {
        return try GameInstall.locate(crossOver: crossOver, bottles: bottles.deletingLastPathComponent(), bottleName: bottles.lastPathComponent)
    }
    return try GameInstall.locate(crossOver: crossOver, bottles: bottles)
}
