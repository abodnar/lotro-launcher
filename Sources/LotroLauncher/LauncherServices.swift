import Foundation
import LotroKit

struct LaunchRequest: Sendable {
    let config: LauncherConfig
    let authServer: URL
    let world: World
    let status: WorldStatus
    let session: Session
    let subscription: Subscription
    let language: GameLanguage
    let client: GameRunner.Client
    let resetDisplay: Bool
}

/// Everything the model needs from outside, made once the game has been located.
struct LauncherServices: Sendable {
    var datacenter: @Sendable () async throws -> Datacenter
    var config: @Sendable (URL) async throws -> LauncherConfig
    var status: @Sendable (World) async throws -> WorldStatus?
    /// Fails as loading the server information would, but keeps nothing.
    var checkServers: @Sendable () async throws -> Void
    /// Whether this Mac's own connection works, whatever state the game's servers are in.
    var isOnline: @Sendable () async -> Bool
    var news: @Sendable (LauncherConfig, GameLanguage) async throws -> [NewsItem]
    var lastPlayedWorld: @Sendable () -> String?

    var login: @Sendable (_ server: URL, _ username: String, _ password: Password) async throws -> Session
    /// Makes a sign-in last longer.
    var renew: @Sendable (Session, _ server: URL) async throws -> Session
    var queue: @Sendable (LaunchRequest, _ onPosition: @escaping @Sendable (Int) -> Void) async throws -> Void

    var preview: @Sendable (_ patchServer: String, GameLanguage) async throws -> Bool
    var update: @Sendable (_ patchServer: String, GameLanguage, _ isRepair: Bool, _ onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> UpdateResult
    var restore: @Sendable () async throws -> UpdateResult
    var backupState: @Sendable () throws -> BackupStore.State
    var recover: @Sendable () throws -> BackupStore.State
    var expireBackup: @Sendable () throws -> Void
    /// Returns whether a patcher from an earlier launch is stuck and can only be stopped by the person.
    var stopSilentPatcher: @Sendable () async throws -> Bool
    /// Returns whether there was a patcher to stop.
    var stopStuckPatcher: @Sendable () throws -> Bool

    var gameProcess: @Sendable () throws -> GameProcess
    var startGame: @Sendable (LaunchRequest) async throws -> GameRunner.StartResult
    /// Returns true once there's nothing left to do.
    var bringGameForward: @MainActor @Sendable () -> Bool
    var openOfficialLauncher: @Sendable () throws -> Void
    var warmGameLogic: @Sendable () async -> Void
    var refreshLoadingScreens: @Sendable (LauncherConfig, GameLanguage) async -> Void

    var installedLanguages: @Sendable () -> [GameLanguage]
    var planLanguage: @Sendable (_ from: GameLanguage, _ to: GameLanguage, LauncherConfig) async throws -> LanguagePlan
    /// Downloads what's missing, and adds it to the game once it's complete. Reports how many bytes are here.
    var installLanguage: @Sendable (LanguagePlan, _ onProgress: @escaping @Sendable (Int) -> Void) async throws -> Void
    /// Whether the patcher really changed to the new language, which its report doesn't tell.
    var isLanguagePatched: @Sendable (LanguagePlan) -> Bool
    /// Deletes what only the old language uses.
    var removeOldLanguage: @Sendable (LanguagePlan) throws -> Void
    /// Keeps a copy of the game's settings from before it's played in this language.
    var savePreferences: @Sendable (_ before: GameLanguage) throws -> Void

    /// The data files that the game needs but doesn't have. The patcher doesn't notice.
    var missingFiles: @Sendable (GameLanguage, LauncherConfig?) async -> [String]
    /// Reads all data files, or only these and the rest of their sets. Reports the bytes read, and all of them.
    var checkFiles: @Sendable (_ names: [String]?, GameLanguage, LauncherConfig?, _ onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> GameDataReport
    var planRepair: @Sendable (_ names: [String], GameLanguage, LauncherConfig) async throws -> RepairPlan
    /// What can be replaced, by kind.
    var repairChoices: @Sendable (GameLanguage, LauncherConfig) async throws -> [RepairPlan]
    /// Downloads SSG's originals, and puts them into the game once they're complete. An update has to follow. Reports how many bytes are here.
    var installRepair: @Sendable (RepairPlan, _ onProgress: @escaping @Sendable (Int) -> Void) async throws -> Void
    /// Clears up once the replaced files don't need another look.
    var finishRepair: @Sendable () throws -> Void

    /// Asks the person the first time. Returns whether notifications are allowed.
    var allowNotifications: @Sendable () async -> Bool
    /// Returns whether macOS took the notification.
    var notify: @Sendable (_ title: Message, _ detail: Message) async -> Bool

    var bullroarer: BullroarerServices

    var now: @Sendable () -> Date
    var pause: @Sendable (Duration) async throws -> Void
}
