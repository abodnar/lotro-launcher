import Foundation
import LotroKit

struct LaunchRequest: Sendable {
    let config: LauncherConfig
    let authServer: URL
    let world: World
    let status: WorldStatus
    let session: Session
    let subscription: Subscription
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
    var news: @Sendable (LauncherConfig) async throws -> [NewsItem]
    var lastPlayedWorld: @Sendable () -> String?

    var login: @Sendable (_ server: URL, _ username: String, _ password: String) async throws -> Session
    var queue: @Sendable (LaunchRequest, _ onPosition: @escaping @Sendable (Int) -> Void) async throws -> Void

    var preview: @Sendable (_ patchServer: String) async throws -> Bool
    var update: @Sendable (_ patchServer: String, _ isRepair: Bool, _ onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> UpdateResult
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
    var refreshLoadingScreens: @Sendable (LauncherConfig) async -> Void

    /// Asks the person the first time. Returns whether notifications are allowed.
    var allowNotifications: @Sendable () async -> Bool
    /// Returns whether macOS took the notification.
    var notify: @Sendable (_ title: String, _ detail: String) async -> Bool

    var now: @Sendable () -> Date
    var pause: @Sendable (Duration) async throws -> Void
}
