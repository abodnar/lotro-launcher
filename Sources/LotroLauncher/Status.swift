import LotroKit

/// Everything that decides what the bottom of the window says, at one moment.
struct Status: Equatable {
    var phase: LauncherModel.Phase
    var early = LauncherModel.Early.idle
    /// Why signing in during a check didn't work.
    var problem: Message?
    var world: String?
    var outage: LauncherModel.Outage?
    var serversAreDown = false, willTell = false
    var gameLanguage = GameLanguage.english
    var isBullroarer = false
    /// Whether the launcher tries to reach the patch server without being asked.
    var isRetryingItself = false

    /// The same words for the eye and for VoiceOver.
    var words: (title: Message, detail: Message?) { (isBullroarer ? bullroarerWords : nil) ?? normalWords }

    /// Where the normal game's words don't fit.
    private var bullroarerWords: (title: Message, detail: Message?)? {
        switch phase {
        case .checking where early == .waiting: ("Checking for updates. Bullroarer starts when that's done.", nil)
        case .updating(let progress) where progress.isStuck:
            ("The update seems stuck", "Nothing has happened for 2 minutes. You can keep waiting, or stop it and try again.")
        case .updating: ("Updating Bullroarer", nil)
        case .ready: ("Ready to play on Bullroarer.", nil)
        case .starting: ("Starting Bullroarer…", nil)
        case .playing: ("Bullroarer is running", "Leave the launcher open. It puts your normal game settings back when you're done.")
        case .patchServerSilent: ("Bullroarer's patch server isn't answering", "The game wasn't changed. The launcher keeps trying.")
        case .bullroarerNeeded(let plan):
            switch plan.reason {
            case .first: ("Download Bullroarer (\(bytes: plan.downloadSize))?", "It's SSG's test server, with its own characters and its own copy of the game. You'll need \(bytes: plan.spaceNeeded) of free space. You can delete it at any time.")
            case .outdated: ("Bullroarer has a new version", "Your current files can't be updated to it, so new ones have to be downloaded: \(bytes: plan.downloadSize).")
            case .missing: ("Some of Bullroarer's files are missing", "They have to be downloaded again: \(bytes: plan.downloadSize).")
            }
        case .downloadingBullroarer: ("Downloading Bullroarer", nil)
        case .bullroarerFailed(_, let reason): ("Bullroarer isn't ready", "\(reason) Your normal game isn't affected.")
        default: nil
        }
    }

    private var normalWords: (title: Message, detail: Message?) {
        switch phase {
        case .missing(.crossOverMissing): ("CrossOver wasn't found", "LOTRO is a Windows game and needs CrossOver to run.")
        case .missing(.bottleMissing): ("The LOTRO bottle wasn't found", "Choose the CrossOver bottle that has the game in it.")
        case .missing(.gameMissing): ("LOTRO isn't in this bottle", "Install the game there with CrossOver, or choose another bottle.")
        case .checking:
            switch early {
            case .idle: ("Checking for updates…", nil)
            case .signingIn: ("Signing in…", nil)
            case .waiting: ("Checking for updates. LOTRO starts when that's done.", nil)
            }
        case .updateAvailable: ("An update is ready", "Install it to play.")
        case .updating(let progress) where progress.isStuck:
            ("The update seems stuck", "Nothing has happened for 2 minutes. You can keep waiting, or stop it and try again. Your backup is kept.")
        case .updating: ("Updating LOTRO", nil)
        case .updateFailed(let reason): ("The update didn't finish", reason)
        case .restoring: ("Restoring the backup…", nil)
        case .needsSignIn(let message): ("Sign in to play.", message)
        case .ready: ("Ready to play.", nil)
        case .signingIn: ("Signing in…", nil)
        case .chooseSubscription: ("Choose which subscription to play with.", nil)
        case .queued(let position): (world.map { "Waiting for \($0)" } ?? "Waiting for the world", "Place in line: \(position)")
        case .starting: ("Starting LOTRO…", nil)
        case .playing: ("LOTRO is running", "Have fun.")
        case .downloadingLanguage(let language, _, _): ("Downloading \(language)", nil)
        case .languageFailed(let language, let reason): ("\(language) wasn't added", "\(reason) The game is still in \(gameLanguage).")
        case .checkingFiles(_, _, isAfterRepair: false): ("Checking the game files", nil)
        case .checkingFiles: ("Checking the new files", nil)
        case .filesInOrder: ("No damage found", "Sounds, maps, text and game logic can only be partly checked. If something still seems wrong, you can replace files anyway.")
        case .filesBroken(let damage): (damage.missing.isEmpty ? "Some game files are damaged" : "Some game files are missing", Self.explain(damage))
        case .downloadingFiles: ("Downloading game files", nil)
        case .repairFailed(let reason): ("The game wasn't repaired", "\(reason) The game files are as they were.")
        case .repaired: ("The game is repaired", "The new files have been checked and are up to date.")
        case .busy(let process): ("\(LauncherModel.name(of: process)) is running. Waiting for it to finish…", nil)
        case .offline where serversAreDown: (outage?.title ?? "", outage?.advice ?? "Its servers aren't working right now. They may be down for maintenance.")
        case .offline: ("LOTRO's servers can't be reached", "Check your internet connection. They may also be down for maintenance.")
        case .patchServerSilent: ("LOTRO's patch server isn't answering", outage?.line ?? "The game wasn't changed. The launcher keeps trying.")
        case .error(let reason): ("Something went wrong", reason)
        case .bullroarerNeeded, .downloadingBullroarer, .bullroarerFailed: ("Bullroarer", nil)
        }
    }

    private static func explain(_ damage: FileDamage) -> Message {
        var parts: [Message] = []
        if !damage.missing.isEmpty { parts.append("Missing: \(DataKind.names(DataKind.of(damage.missing))).") }
        if !damage.damaged.isEmpty { parts.append("Damaged: \(DataKind.names(DataKind.of(damage.damaged))).") }
        if let size = damage.downloadSize { parts.append("The repair downloads \(bytes: size) and makes a backup first.") }
        if let problem = damage.problem { parts.append(problem) }
        return parts.dropFirst().reduce(parts.first ?? "") { "\($0) \($1)" }
    }

    var sentence: Message {
        let (title, detail) = words
        guard let detail else { return title }
        return title.english.hasSuffix("?") ? "\(title) \(detail)" : "\(title). \(detail)"
    }
}
