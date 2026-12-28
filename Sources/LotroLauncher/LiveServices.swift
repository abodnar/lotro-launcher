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
        let preferences = URL.documentsDirectory.appending(path: "The Lord of the Rings Online/UserPreferences.ini")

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
            news: { config, language in
                guard let address = config["URL.NewsFeed"]?.replacing("{lang}", with: language.rawValue), let url = URL(string: address) else { return [] }
                return try parseNews(try await http.send(URLRequest(url: secured(url))).0)
            },
            lastPlayedWorld: { (try? String(contentsOf: preferences, encoding: .utf8)).flatMap(LotroKit.lastPlayedWorld(preferencesINI:)) },
            login: { try await LoginClient(http: http).login(server: $0, username: $1, password: $2) },
            queue: { request, onPosition in
                try await LoginQueue(http: http, config: request.config, pause: pause).wait(
                    status: request.status, session: request.session, subscription: request.subscription, onPosition: onPosition)
            },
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
            },
            stopSilentPatcher: { try await updater("", .english).stopSilentPatcher() },
            stopStuckPatcher: { try updater("", .english).stopStuckPatcher() },
            gameProcess: { try processes.gameProcess() },
            startGame: { request in
                let clock = ContinuousClock(), start = clock.now
                let result = try await runner.start(runner.arguments(
                    config: request.config, authServer: request.authServer, world: request.world, status: request.status, session: request.session,
                    subscription: request.subscription, language: request.language, client: request.client, resetDisplay: request.resetDisplay))
                note("Start of \(request.client.rawValue) on \(request.world.id): \(result) after \(Int((clock.now - start) / .seconds(1))) s")
                return result
            },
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
            now: { .now },
            pause: pause
        )
    }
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
