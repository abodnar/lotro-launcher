import Foundation
import LotroKit
import Observation

/// What the model needs for SSG's test server, beside the normal game.
struct BullroarerServices: Sendable {
    /// Whether anyone can play there now. Throws if there's no answer.
    var look: @Sendable () async throws -> Bool
    /// Makes what takes the place of the normal game's services while Bullroarer is chosen.
    var game: @Sendable (_ normal: LauncherServices) -> LauncherServices

    /// What has to be downloaded first, if anything. The names are of data files that turned out to be missing.
    var plan: @Sendable (LauncherConfig, _ missing: [String]) async throws -> BullroarerPlan?
    /// Reports how many bytes are here. An update has to follow.
    var install: @Sendable (BullroarerPlan, LauncherConfig, _ onProgress: @escaping @Sendable (Int) -> Void) async throws -> Void
    /// Call once the game is up to date and complete.
    var finish: @Sendable () throws -> Void
    /// Whether there are any files of it, even a part of a download.
    var exists: @Sendable () -> Bool
    var size: @Sendable () -> Int
    var delete: @Sendable () throws -> Void

    /// Both games use the same settings in Documents. These save the normal ones before a session on Bullroarer, and put them back after it.
    var beginSettings: @Sendable () throws -> Void
    var endSettings: @Sendable () throws -> Void
}

/// What's known about Bullroarer, whichever world is chosen: whether it's up, and whether its files are still of use.
@MainActor @Observable final class BullroarerWatch {
    static let name = "Bullroarer"

    enum Answer {
        case open, closed, silent
        /// Something went wrong that says nothing about the server.
        case unclear

        init(_ look: () async throws -> Bool) async {
            do {
                self = try await look() ? .open : .closed
            } catch let error as URLError {
                self = [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed].contains(error.code) ? .silent : .unclear
            } catch {
                // It did answer, but not with a list of its worlds.
                self = .closed
            }
        }
    }

    /// Kept from launch to launch, because the server may close while the launcher isn't open.
    struct History: Codable, Equatable {
        /// Whether it was open since the person was last asked about its files.
        var wasOpen = false
        var closedSince, silentSince: Date?
    }

    /// Short breaks aren't the end of a test. A server that says nothing may only be hard to reach, so that takes longer.
    static let closedFor: TimeInterval = 3600, silentFor: TimeInterval = 86400

    /// `nil` until it was asked.
    var isUp: Bool?
    var hasFiles = false { didSet { if !hasFiles { isClosed = false } } }
    private var isClosed = false
    /// Whether to ask the person, once, if the files should go.
    var offersDeletion: Bool { isClosed && hasFiles }
    @ObservationIgnored private let settings: LauncherSettings

    init(settings: LauncherSettings) { self.settings = settings }

    /// `isRestFine` is whether everything else can be reached. If not, the problem isn't Bullroarer's.
    func hear(_ answer: Answer, now: Date, isRestFine: Bool) {
        isUp = answer == .open
        var history = settings.bullroarer
        switch answer {
        case .open: (history, isClosed) = (History(wasOpen: true), false)
        case .closed where isRestFine:
            (history.closedSince, history.silentSince) = (history.closedSince ?? now, nil)
            if history.wasOpen, let since = history.closedSince, now.timeIntervalSince(since) >= Self.closedFor { isClosed = true }
        case .silent where isRestFine:
            history.silentSince = history.silentSince ?? now
            if history.wasOpen, let since = history.silentSince, now.timeIntervalSince(since) >= Self.silentFor { isClosed = true }
        default: break
        }
        if history != settings.bullroarer { settings.bullroarer = history }
    }

    /// Not asked again until it has been open once more.
    func keepFiles() {
        settings.bullroarer.wasOpen = false
        isClosed = false
    }
}
