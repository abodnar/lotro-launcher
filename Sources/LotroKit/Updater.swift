import Foundation
import Synchronization

public enum UpdateResult: Sendable, Equatable {
    case upToDate, updated, offline, blocked(GameProcess), failed(Message)
}

/// Runs LOTRO's own patcher in the bottle, with a backup made first.
public struct Updater: Sendable {
    static let attempts = 3
    /// How long a patcher that's changing the game may stay silent before the person is asked. It might wait forever.
    static let stuckAfter: TimeInterval = 120
    /// Past runs' output is kept here, inside the log folder.
    static let runsFolder = "Patcher Runs"
    static let runsKept = 10

    private let install: GameInstall
    private let patchServer: String
    private let language: GameLanguage
    private let processes: any ProcessRunner
    private let backups: BackupStore
    private let logFolder: URL
    private let note: @Sendable (String) -> Void
    private let lastWake: @Sendable () -> Date
    private let pause: @Sendable (Duration) async throws -> Void

    public init(install: GameInstall, patchServer: String, language: GameLanguage, processes: any ProcessRunner, backups: BackupStore, logFolder: URL,
                note: @escaping @Sendable (String) -> Void = { _ in }, lastWake: @escaping @Sendable () -> Date = { LotroKit.lastWake() },
                pause: @escaping @Sendable (Duration) async throws -> Void) {
        self.install = install
        self.patchServer = patchServer
        self.language = language
        self.processes = processes
        self.backups = backups
        self.logFolder = logFolder
        self.note = note
        self.lastWake = lastWake
        self.pause = pause
    }

    /// Settles what a crash left behind, once nothing is using the game folder.
    public func recover() throws -> BackupStore.State {
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        guard try processes.gameProcess() == .none else { throw BackupError.busy }
        return try backups.recover()
    }

    public func expireBackup(now: Date) throws {
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        try backups.expire(now: now)
    }

    /// Clears away a patcher from an earlier launch that's still waiting for the patch server. One that's further along is left to finish.
    /// Returns whether that one seems stuck, so that the person can be asked.
    public func stopSilentPatcher() async throws -> Bool {
        try await exclusively {
            guard try stopIfSilent() else { return try leftoverIsStuck() }
            repeat { try await pause(.seconds(1)) } while try stopIfSilent()
            guard try processes.gameProcess() == .none, try backups.current().activity == .updating else { return false }
            try backups.record(quiet()?.stage.mayHaveChangedFiles == true ? .failed : .neverConnected)
            return false
        }
    }

    /// Without a record of its update, the next one would back up a half-changed game, so there's nothing to offer.
    private func leftoverIsStuck() throws -> Bool {
        guard let quiet = quiet(), quiet.isStuck, try backups.current().activity != .idle else { return false }
        return try processes.hasPatcher(writingTo: log, startedBefore: quiet.since)
    }

    /// Stops a patcher that has been silent for a long time while changing the game. Ask the person first.
    /// It works beside the update it belongs to, which then fails. After an earlier launch, `recover()` marks that as unfinished.
    public func stopStuckPatcher() throws -> Bool {
        guard let quiet = quiet(), quiet.isStuck else { return false }
        guard try processes.stopPatcher(writingTo: log, startedBefore: quiet.since) else { return false }
        note("Stopped the patcher because the person asked. It had been silent for \(Int(quiet.duration)) s.")
        return true
    }

    /// Whether program files are waiting to be updated. Updates to game data alone can't be seen this way.
    public func preview() async throws -> Bool {
        try await exclusively { try await runPreview() }
    }

    /// A repair is asked for when the game seems broken, so it doesn't replace an older backup.
    public func update(isRepair: Bool = false, onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> UpdateResult {
        try await exclusively { try await runUpdate(isRepair, onProgress) }
    }

    public func restore() async throws -> UpdateResult {
        try await exclusively {
            let running = try processes.gameProcess()
            guard running == .none else { return .blocked(running) }
            try backups.restore()
            return .upToDate
        }
    }

    /// Runs in its own task, so cancelling the caller can't leave a running patcher unwatched.
    private func exclusively<Output: Sendable>(_ work: @escaping @Sendable () async throws -> Output) async throws -> Output {
        let lock = try backups.lock()
        return try await Task {
            defer { withExtendedLifetime(lock) {} }
            return try await work()
        }.value
    }

    private func runPreview() async throws -> Bool {
        guard try processes.gameProcess() == .none else { throw ServerError(reason: "The game or its launcher is running.") }
        // A game that may be damaged needs the update either way.
        guard try backups.current().activity == .idle else { return true }
        // A preview installs nothing, unless the patcher replaces itself.
        try backups.begin(now: .now)
        let outcome = try await run(["--filesonly", "--noapply"], mode: .filePreview, onProgress: { _ in })
        try await waitForPatcherToEnd(after: outcome)
        try backups.record(outcome == .selfPatch ? .selfPatch : .success(changed: false))
        switch outcome {
        case .success(let pending): return pending
        case .neverConnected: throw URLError(.cannotConnectToHost)
        case .selfPatch: return true
        case .failed(let reason): throw ServerError(reason: reason)
        }
    }

    private func runUpdate(_ isRepair: Bool, _ onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> UpdateResult {
        let running = try processes.gameProcess()
        guard running == .none else { return .blocked(running) }
        try backups.begin(now: .now, isRepair: isRepair)
        for attempt in 1...Self.attempts {
            if attempt > 1, try processes.gameProcess() != .none {
                try backups.record(.failed)
                return .failed("The game or its launcher was opened before the update finished.")
            }
            let outcome = try await run(["--highres"], mode: .full, onProgress: onProgress)
            try await waitForPatcherToEnd(after: outcome)
            switch outcome {
            case .success(let changed):
                // An earlier attempt may have made the changes this one found already done.
                let updated = try backups.current().gameMayHaveChanged || changed
                try backups.record(.success(changed: changed))
                return updated ? .updated : .upToDate
            case .neverConnected:
                try backups.record(.neverConnected)
                return try backups.current().activity == .idle ? .offline : .failed("The patch server couldn't be reached, and the last update didn't finish.")
            case .failed(let reason):
                try backups.record(.failed)
                return .failed(reason)
            case .selfPatch:
                try backups.record(.selfPatch)
            }
        }
        try backups.record(.failed)
        return .failed("LOTRO's patcher kept asking to update itself.")
    }

    private func waitForPatcherToEnd(after outcome: PatchOutcome) async throws {
        // A self-patch, which may also end in a failure, hands over to a helper that may not have started yet.
        let quietChecks = switch outcome {
        case .success, .neverConnected: 1
        case .selfPatch, .failed: 5
        }
        var quiet = 0
        while true {
            quiet = try processes.gameProcess() == .patcher ? 0 : quiet + 1
            if quiet >= quietChecks { return }
            try await pause(.seconds(1))
        }
    }

    private var log: URL { logFolder.appending(path: "patcher.log") }

    /// Tries once more if the patch server didn't answer.
    private func run(_ options: [String], mode: PatchOutputParser.Mode, onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> PatchOutcome {
        let first = await runOnce(options, mode: mode, onProgress: onProgress)
        guard first.wasSilent else { return first.outcome }
        try await waitForPatcherToEnd(after: first.outcome)
        // The next try may find nothing left to do, but the game isn't what it was.
        if first.outcome != .neverConnected { try backups.record(.failed) }
        guard try processes.gameProcess() == .none else { return first.outcome }
        return await runOnce(options, mode: mode, onProgress: onProgress).outcome
    }

    private func runOnce(_ options: [String], mode: PatchOutputParser.Mode, onProgress: @escaping @Sendable (PatchProgress) -> Void) async -> (outcome: PatchOutcome, wasSilent: Bool) {
        var parser = PatchOutputParser(mode: mode)
        let latest = Mutex(PatchProgress())
        // One is left over only if the app ended before the patcher did.
        keepLog("unfinished")
        let clock = ContinuousClock(), start = clock.now
        note("Patcher started for \(mode == .full ? "an update" : "a preview") in \(language.name)")
        func ended(_ result: String, _ detail: String) {
            note("Patcher ended after \((clock.now - start).formatted(.units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1)).locale(Locale(identifier: "en_US")))): \(detail)")
            keepLog(result)
        }
        // As an argument of its own, `DE` would be turned into the path of the game's `de` folder by CrossOver.
        // The patcher ignores a language that it doesn't know, and still reports success.
        let arguments = [
            "--bottle", install.bottleName, "--no-gui", "--no-update", "--wait", "--workdir", install.gameFolder.path,
            "--cx-app", #"C:\windows\syswow64\rundll32.exe"#, "patchclient.dll,Patch", patchServer,
            "--language=\(language.gameName)", "--productcode", "LOTRO",
        ] + options
        let watch = Task {
            var stopped = false
            while (try? await pause(.seconds(1))) != nil, !Task.isCancelled {
                if (try? stopIfSilent()) == true { stopped = true }
                let isStuck = quiet()?.isStuck == true
                latest.withLock {
                    guard $0.isStuck != isStuck else { return }
                    $0.isStuck = isStuck
                    onProgress($0)
                }
            }
            return stopped
        }
        do {
            for try await data in processes.run(install.wine, arguments, directory: install.gameFolder, log: log) {
                parser.consume(data)
                latest.withLock {
                    $0 = parser.progress
                    onProgress($0)
                }
            }
        } catch {
            _ = await stopWatching(watch)
            ended("failed", "it couldn't be run, \(Message(error))")
            return (.failed("LOTRO's patcher couldn't be run."), false)
        }
        let wasStopped = await stopWatching(watch), outcome = parser.finish()
        // If it got an answer just before it was stopped, it ended early like any other failure.
        guard wasStopped, let stage = quiet()?.stage, stage.patience != nil else {
            if case .success = outcome { ended("ok", "\(outcome)") } else { ended("failed", "\(outcome)") }
            return (outcome, false)
        }
        ended("silent", "it was stopped")
        return (stage.mayHaveChangedFiles ? .failed("LOTRO's patch server stopped answering partway through the update.") : .neverConnected, true)
    }

    private func stopWatching(_ watch: Task<Bool, Never>) async -> Bool {
        watch.cancel()
        return await watch.value
    }

    private func stopIfSilent() throws -> Bool {
        guard let quiet = quiet(), let patience = quiet.stage.patience, quiet.duration >= patience else { return false }
        guard try processes.stopPatcher(writingTo: log, startedBefore: quiet.since) else { return false }
        note("Stopped the patcher, which had been silent for \(Int(quiet.duration)) s: \(quiet.stage.activity)")
        return true
    }

    /// Moves the output of a finished run out of the way of the next one. Keeps the latest ones, and the last that went wrong.
    private func keepLog(_ result: String) {
        let files = FileManager.default, folder = logFolder.appending(path: Self.runsFolder)
        guard files.fileExists(atPath: log.path) else { return }
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        try? files.moveItem(at: log, to: folder.appending(path: "\(timestamp(.now)) \(result).log"))
        let runs = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".log") }.sorted(by: >)
        let lastProblem = runs.first { !$0.hasSuffix(" ok.log") }
        for name in runs.dropFirst(Self.runsKept) where name != lastProblem { try? files.removeItem(at: folder.appending(path: name)) }
    }

    /// The log says how far the patcher got, and when it last said anything.
    private func quiet() -> Quiet? {
        // The time is read last, so anything printed in between ends the silence.
        guard let output = try? Data(contentsOf: log),
              let since = try? FileManager.default.attributesOfItem(atPath: log.path)[.modificationDate] as? Date else { return nil }
        return Quiet(stage: PatchStage(String(decoding: output, as: UTF8.self)), since: since, lastWake: lastWake())
    }

    private struct Quiet {
        let stage: PatchStage, since: Date, lastWake: Date
        /// Nothing can happen while the Mac sleeps, so that doesn't count.
        var duration: TimeInterval { Date.now.timeIntervalSince(max(since, lastWake)) }
        var isStuck: Bool { stage.patience == nil && duration >= Updater.stuckAfter }
    }
}
