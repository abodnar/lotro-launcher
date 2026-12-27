import Foundation
import Testing
@testable import LotroKit

/// Plays back patcher output, running a side effect for each run.
final class FakePatcher: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [String?]
    private var processes: [GameProcess]
    private var calls: [[String]] = []
    private var checksBeforeRun: [Int] = [], checks = 0
    private var stuck: AsyncThrowingStream<Data, any Error>.Continuation?, stops = 0
    private let onRun: @Sendable (Int) -> Void
    private let hold: Duration
    private let age: TimeInterval
    private var failingCheck: Int?

    /// These stand for patchers that have said nothing more for a while. They run until they're stopped.
    static let silent = "Connecting to patch.lotro.com:6015\r\n"
    static let silentCheck = silent + "Checking files...\n"
    static let disconnected = silentCheck + "OnNetworkDisconnected()\r\n"
    static let filesDone = silentCheck + "files to patch: 1 bytes to download: 5\r\nPatching files:\r\nDownloading lua51.dll...\r\nFile patching complete\r\n"
    static let disconnectedLater = filesDone + "checking data...\nOnNetworkDisconnected()\r\n"
    static let silentDownload = filesDone + "checking data...\ndata patches: 9 bytes to download: 5\r\nresult code: 0x00000000\r\nPatching data:\r\nDownloading client_map_1.dat-1.\r\n"
    static let stuckOutputs = [silent, silentCheck, disconnected, disconnectedLater, silentDownload]
    var stopCount: Int { lock.withLock { stops } }

    /// Writes a log last touched some time ago.
    static func write(_ output: String, to log: URL, age: TimeInterval) throws {
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(output.utf8).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-age)], ofItemAtPath: log.path)
    }

    /// A `nil` output means the patcher couldn't be started.
    init(_ outputs: [String?], processes: [GameProcess] = [.none], hold: Duration = .zero, age: TimeInterval = 60, failingCheck: Int? = nil, onRun: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.outputs = outputs
        self.processes = processes
        self.hold = hold
        self.age = age
        self.failingCheck = failingCheck
        self.onRun = onRun
    }

    var runs: [[String]] { lock.withLock { calls } }
    /// How often the process list was read before each run.
    var checkCounts: [Int] { lock.withLock { checksBeforeRun } }

    func run(_ executable: URL, _ arguments: [String], directory: URL, log: URL) -> AsyncThrowingStream<Data, any Error> {
        let (output, number) = lock.withLock {
            calls.append(arguments)
            checksBeforeRun.append(checks)
            return (outputs.removeFirst(), calls.count)
        }
        onRun(number)
        try? Self.write(output ?? "", to: log, age: age)
        return AsyncThrowingStream { stream in
            if let output, Self.stuckOutputs.contains(output) {
                stream.yield(Data(output.utf8))
                return lock.withLock { stuck = stream }
            }
            Task { [hold] in
                try? await Task.sleep(for: hold)
                if let output { stream.yield(Data(output.utf8)); stream.finish() } else { stream.finish(throwing: CocoaError(.fileNoSuchFile)) }
            }
        }
    }

    func startDetached(_ executable: URL, _ arguments: [String], directory: URL) throws {}
    func stopPatcher(startedBefore: Date) throws -> Bool {
        lock.withLock {
            // Without a run of its own, it stands for one patcher left over from an earlier launch.
            guard stuck != nil || (calls.isEmpty && stops == 0) else { return false }
            stops += 1
            stuck?.finish()
            stuck = nil
            return true
        }
    }
    func gameProcess() throws -> GameProcess {
        try lock.withLock {
            checks += 1
            if checks == failingCheck { throw CocoaError(.fileReadUnknown) }
            return processes.count > 1 ? processes.removeFirst() : processes[0]
        }
    }
}

@Suite struct UpdaterTests {
    static let nothing = "Checking files...files to patch: 0 bytes to download: 0\r\nFile patching complete\r\nchecking data...data patches: 0 bytes to download: 0\r\nresult code: 0x00000000\r\nAll patching complete.\r\n"
    static let changes = nothing.replacing("files to patch: 0", with: "files to patch: 2")
    static let offline = "Connecting to patch.lotro.com:6015\r\nFailed to connect to the patch server: E_FAIL(0x80004005)\r\n"
    static let selfPatch = "Checking files...files to patch: 1 bytes to download: 5\r\nSelf patch required. Program will restart.\r\n"

    let folder: TemporaryFolder
    let game: URL
    let backups: BackupStore

    init() throws {
        folder = try TemporaryFolder()
        game = folder.url.appending(path: "Game")
        backups = BackupStore(gameFolder: game, storage: folder.url.appending(path: "Backups"))
        try folder.write("v1", to: "Game/data")
    }

    func updater(_ patcher: FakePatcher) -> Updater {
        Updater(install: GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: game), patchServer: "patch.lotro.com:6015",
                processes: patcher, backups: backups, logFolder: folder.url.appending(path: "Logs")) { _ in try await Task.sleep(for: .milliseconds(1)) }
    }

    @Test func runsThePatcherAsTested() async throws {
        let patcher = FakePatcher([Self.nothing])
        #expect(try await updater(patcher).update { _ in } == .upToDate)
        #expect(patcher.runs == [[
            "--bottle", "LOTRO", "--no-gui", "--no-update", "--wait", "--workdir", game.path, "--cx-app", #"C:\windows\syswow64\rundll32.exe"#,
            "patchclient.dll,Patch", "patch.lotro.com:6015", "--language", "English", "--productcode", "LOTRO", "--highres",
        ]])
        #expect(try backups.current() == .init())
    }

    @Test func aPreviewInstallsNothingAndMakesNoBackup() async throws {
        let preview = "Checking files...files to patch: 2 bytes to download: 5\r\nDownloading files:\r\nFile patching complete\r\n"
        let patcher = FakePatcher([preview])
        #expect(try await updater(patcher).preview())
        #expect(patcher.runs.first?.suffix(3) == ["LOTRO", "--filesonly", "--noapply"])
        #expect(try backups.current() == .init())
    }

    @Test func aFailedPreviewThrows() async throws {
        await #expect(throws: (any Error).self) { try await updater(FakePatcher([Self.offline])).preview() }
    }

    @Test func anUpdateKeepsABackup() async throws {
        let game = game
        let patcher = FakePatcher([Self.changes]) { _ in try? Data("v2".utf8).write(to: game.appending(path: "data")) }
        let seen = Counter(from: 0)
        #expect(try await updater(patcher).update { seen.record($0.filesTotal) } == .updated)
        #expect(seen.recorded.last == 2)
        let kept = try #require(try backups.current().kept)
        #expect(try String(contentsOf: backups.location(of: kept).appending(path: "data"), encoding: .utf8) == "v1")
    }

    @Test(arguments: [GameProcess.game, .officialLauncher, .patcher]) func nothingStartsWhileSomethingIsRunning(process: GameProcess) async throws {
        let patcher = FakePatcher([Self.nothing], processes: [process])
        #expect(try await updater(patcher).update { _ in } == .blocked(process))
        #expect(try await updater(patcher).restore() == .blocked(process))
        await #expect(throws: (any Error).self) { try await updater(patcher).preview() }
        #expect(patcher.runs.isEmpty)
        #expect(try backups.current() == .init())
    }

    @Test func beingOfflineIsNotDamage() async throws {
        #expect(try await updater(FakePatcher([Self.offline])).update { _ in } == .offline)
        #expect(try backups.current() == .init())
    }

    @Test func beingOfflineAfterAFailureStaysAFailure() async throws {
        let updater = updater(FakePatcher(["Checking files...Failed!\r\n", Self.offline]))
        for _ in 0..<2 {
            guard case .failed = try await updater.update(onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        }
        #expect(try backups.current().activity == .damaged)
    }

    @Test func aPatcherThatCannotStartIsAFailure() async throws {
        guard case .failed = try await updater(FakePatcher([nil])).update(onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        #expect(try backups.current().activity == .damaged)
    }

    @Test func aSelfPatchWaitsForQuietThenRunsAgain() async throws {
        let patcher = FakePatcher([Self.selfPatch, Self.nothing], processes: [.none, .none, .none, .patcher, .patcher, .none])
        #expect(try await updater(patcher).update { _ in } == .updated)
        // One check to start; then two quiet, two busy, five quiet in a row, and one before the next run.
        #expect(patcher.checkCounts == [1, 11])
    }

    @Test func aSelfPatchIsTriedThreeTimes() async throws {
        let patcher = FakePatcher([Self.selfPatch, Self.selfPatch, Self.selfPatch])
        guard case .failed = try await updater(patcher).update(onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        #expect(patcher.runs.count == 3)
        #expect(try backups.current().activity == .damaged)
    }

    @Test func cancellingTheCallerDoesNotAbandonTheUpdate() async throws {
        let patcher = FakePatcher([Self.changes], hold: .milliseconds(50))
        let updater = updater(patcher)
        let task = Task { try await updater.update { _ in } }
        while patcher.runs.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        #expect(try await task.value == .updated)
    }

    @Test func restoresTheBackup() async throws {
        let game = game
        let updater = updater(FakePatcher([Self.changes]) { _ in try? Data("v2".utf8).write(to: game.appending(path: "data")) })
        _ = try await updater.update { _ in }
        #expect(try await updater.restore() == .upToDate)
        #expect(try String(contentsOf: game.appending(path: "data"), encoding: .utf8) == "v1")
    }

    func good(_ record: BackupStore.Record?) -> String? {
        record.flatMap { try? String(contentsOf: backups.location(of: $0).appending(path: "data"), encoding: .utf8) }
    }

    @Test func anErrorAfterThePatcherRanKeepsTheBackup() async throws {
        let game = game
        let updater = updater(FakePatcher([Self.changes, Self.offline], failingCheck: 2) { run in
            if run == 1 { try? Data("half".utf8).write(to: game.appending(path: "data")) }
        })
        await #expect(throws: (any Error).self) { try await updater.update { _ in } }
        guard case .failed = try await updater.update(onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        #expect(try backups.current().activity == .damaged)
        #expect(try good(backups.current().pending) == "v1")
    }

    @Test func onlyOneUpdateRunsAtATime() async throws {
        let patcher = FakePatcher([Self.changes, Self.changes], hold: .milliseconds(100))
        let updater = updater(patcher)
        let first = Task { try await updater.update { _ in } }
        while patcher.runs.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        await #expect(throws: BackupError.busy) { try await updater.update { _ in } }
        await #expect(throws: BackupError.busy) { try await updater.restore() }
        await #expect(throws: BackupError.busy) { try await updater.preview() }
        #expect(throws: BackupError.busy) { try updater.recover() }
        #expect(throws: BackupError.busy) { try updater.expireBackup(now: .now) }
        #expect(try await first.value == .updated)
        #expect(patcher.runs.count == 1)
        #expect(try updater.recover().activity == .idle)
    }

    @Test(arguments: [GameProcess.game, .officialLauncher, .patcher]) func recoveryWaitsForTheGameFolder(process: GameProcess) throws {
        try backups.begin(now: .now)
        #expect(throws: BackupError.busy) { try updater(FakePatcher([], processes: [process])).recover() }
        #expect(try backups.current().activity == .updating)
    }

    @Test func aSelfPatchDoesNotRunAgainBesideTheOfficialLauncher() async throws {
        let patcher = FakePatcher([Self.selfPatch, Self.nothing], processes: [.none, .officialLauncher])
        guard case .failed = try await updater(patcher).update(onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        #expect(patcher.runs.count == 1)
        #expect(try good(backups.current().pending) == "v1")
    }

    @Test(arguments: [(nothing, 1), (offline, 1), ("Checking files...Failed!\r\nSelf patch required.\r\n", 5)])
    func aLingeringPatcherIsWaitedFor(output: String, quiet: Int) async throws {
        let patcher = FakePatcher([output, Self.nothing], processes: [.none, .patcher, .patcher, .none])
        _ = try await updater(patcher).update { _ in }
        _ = try await updater(patcher).update { _ in }
        #expect(patcher.checkCounts == [1, 1 + 2 + quiet + 1])
    }

    @Test(arguments: [selfPatch, "Self patch required.\r\nChecking files...Failed!\r\n"])
    func aSelfPatchDuringAPreviewKeepsABackup(output: String) async throws {
        let game = game
        let patcher = FakePatcher([output, Self.nothing], processes: [.none, .patcher, .none]) { run in
            if run == 1 { try? Data("half".utf8).write(to: game.appending(path: "data")) }
        }
        let updater = updater(patcher)
        #expect(try await updater.preview())
        let state = try backups.current()
        #expect(state.gameMayHaveChanged)
        #expect(good(state.pending) == "v1")
        // A damaged game needs the update, whatever a preview would say.
        #expect(try await updater.preview())
        #expect(patcher.runs.count == 1)
        #expect(try await updater.update { _ in } == .updated)
        #expect(patcher.checkCounts == [1, 1 + 1 + 5 + 1 + 1])
        #expect(try good(backups.current().kept) == "v1")
    }

    @Test func aFailedPreviewIsNotDamage() async throws {
        await #expect(throws: (any Error).self) { try await updater(FakePatcher(["Checking files...Failed!\r\n"])).preview() }
        #expect(try backups.current() == .init())
    }

    @Test func aRepairKeepsTheOlderBackup() async throws {
        let game = game
        let updater = updater(FakePatcher([Self.changes, Self.changes]) { try? Data("v\($0 + 1)".utf8).write(to: game.appending(path: "data")) })
        _ = try await updater.update { _ in }
        #expect(try await updater.update(isRepair: true) { _ in } == .updated)
        #expect(try good(backups.current().kept) == "v1")
    }

    // MARK: A patch server that doesn't answer

    @Test func aSilentPatcherIsStoppedAndTriedOnceMore() async throws {
        let patcher = FakePatcher([FakePatcher.silent, Self.nothing])
        #expect(try await updater(patcher).update { _ in } == .upToDate)
        #expect(patcher.runs.count == 2 && patcher.stopCount == 1)
        #expect(try backups.current() == .init())
    }

    @Test func aPatchServerThatStaysSilentIsNotDamage() async throws {
        let patcher = FakePatcher([FakePatcher.silent, FakePatcher.silent])
        #expect(try await updater(patcher).update { _ in } == .offline)
        #expect(patcher.runs.count == 2)
        #expect(try backups.current() == .init())
    }

    @Test func aSilentPreviewIsStoppedToo() async throws {
        await #expect(throws: URLError.self) { try await updater(FakePatcher([FakePatcher.silent, FakePatcher.silent])).preview() }
        #expect(try backups.current() == .init())
    }

    @Test func aSilentPatcherDoesNotRunAgainBesideTheGame() async throws {
        let patcher = FakePatcher([FakePatcher.silent, Self.nothing], processes: [.none, .none, .game])
        #expect(try await updater(patcher).update { _ in } == .offline)
        #expect(patcher.runs.count == 1)
    }

    var log: URL { folder.url.appending(path: "Logs/patcher.log") }

    @Test func aSilentPatcherFromAnEarlierLaunchIsStopped() async throws {
        try backups.begin(now: .now)
        try FakePatcher.write(FakePatcher.silent, to: log, age: 60)
        let patcher = FakePatcher([]), updater = updater(patcher)
        try await updater.stopSilentPatcher()
        #expect(patcher.stopCount > 0)
        #expect(try updater.recover() == .init())
    }

    @Test func stoppingAfterASelfPatchStillCountsAsDamage() async throws {
        try backups.begin(now: .now)
        try backups.record(.selfPatch)
        try FakePatcher.write(FakePatcher.silent, to: log, age: 60)
        try await updater(FakePatcher([])).stopSilentPatcher()
        #expect(try backups.current().activity == .damaged)
        #expect(try good(backups.current().pending) == "v1")
    }

    @Test(arguments: [
        ("", 5.0), ("Checking files...", 60), ("checking data...", 60), ("Checking files...\nOnNetworkDisconnected()\r\n", 5),
        ("Self patch required. Program will restart.\r\n", 600), ("Checking files...\nfiles to patch: 1 bytes to download: 5\r\n", 600),
        ("Checking files...\nfiles to patch: 1 bytes to download: 5\r\nPatching files:\r\nOnNetworkDisconnected()\r\n", 600),
        ("checking data...\ndata patches: 1 bytes to download: 5\r\nPatching data:\r\n", 600),
    ])
    func aPatcherThatMayBeWorkingIsNeverStopped(output: String, age: Double) async throws {
        try backups.begin(now: .now)
        try FakePatcher.write(FakePatcher.silent + output, to: log, age: age)
        let patcher = FakePatcher([])
        try await updater(patcher).stopSilentPatcher()
        #expect(patcher.stopCount == 0)
        #expect(try backups.current().activity == .updating)
    }

    @Test(arguments: [(FakePatcher.disconnected, 60.0), (FakePatcher.silentCheck, 130.0)] as [(String, Double)])
    func aCheckThatGetsStuckIsStoppedAndTriedOnceMore(output: String, age: Double) async throws {
        let patcher = FakePatcher([output, Self.nothing], age: age)
        #expect(try await updater(patcher).update { _ in } == .upToDate)
        #expect(patcher.runs.count == 2 && patcher.stopCount == 1)
        #expect(try backups.current() == .init())
    }

    @Test func aCheckThatGetsStuckTwiceIsNotDamage() async throws {
        #expect(try await updater(FakePatcher([FakePatcher.disconnected, FakePatcher.disconnected])).update { _ in } == .offline)
        #expect(try backups.current() == .init())
        await #expect(throws: URLError.self) { try await updater(FakePatcher([FakePatcher.disconnected, FakePatcher.disconnected])).preview() }
        #expect(try backups.current() == .init())
    }

    /// The program files were already updated when the game data check got stuck.
    @Test func aStuckDataCheckKeepsTheBackup() async throws {
        #expect(try await updater(FakePatcher([FakePatcher.disconnectedLater, Self.nothing])).update { _ in } == .updated)
        #expect(try backups.current().kept != nil && backups.current().activity == .idle)
    }

    @Test func aDataCheckThatGetsStuckTwiceIsUnfinished() async throws {
        let result = try await updater(FakePatcher([FakePatcher.disconnectedLater, FakePatcher.disconnected])).update { _ in }
        guard case .failed = result else { Issue.record("\(result)"); return }
        #expect(try backups.current().activity == .damaged && backups.current().pending != nil)
    }

    @Test func aStuckDataCheckFromAnEarlierLaunchIsUnfinished() async throws {
        try backups.begin(now: .now)
        try FakePatcher.write(FakePatcher.disconnectedLater, to: log, age: 60)
        try await updater(FakePatcher([])).stopSilentPatcher()
        #expect(try backups.current().activity == .damaged && backups.current().pending != nil)
    }

    @Test func aStuckDownloadIsReportedButStoppedOnlyWhenAsked() async throws {
        let patcher = FakePatcher([FakePatcher.silentDownload], age: 130), updater = updater(patcher)
        let (seen, continuation) = AsyncStream.makeStream(of: PatchProgress.self)
        let update = Task { try await updater.update { continuation.yield($0) } }
        // This patcher's log is old from the start, so it can seem stuck before its output has been read.
        for await progress in seen where progress.isStuck && progress.dataPatches == 9 {
            #expect(progress.dataDownloaded == 1)
            break
        }
        #expect(patcher.stopCount == 0)
        #expect(try updater.stopStuckPatcher())
        guard case .failed = try await update.value else { Issue.record("The update didn't fail."); return }
        #expect(patcher.stopCount == 1 && patcher.runs.count == 1)
        #expect(try backups.current().activity == .damaged && backups.current().pending != nil)
    }

    @Test func aDownloadThatMovesAgainIsNotStopped() throws {
        try FakePatcher.write(FakePatcher.silentDownload, to: log, age: 60)
        let patcher = FakePatcher([])
        #expect(try !updater(patcher).stopStuckPatcher())
        #expect(patcher.stopCount == 0)
    }

    func keptRuns() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "Logs/Patcher Runs").path).sorted().map { String($0.split(separator: " ").last!) }
    }

    /// A second try must not wipe out what went wrong in the first.
    @Test func everyRunsOutputIsKept() async throws {
        _ = try await updater(FakePatcher([FakePatcher.silent, Self.nothing])).update { _ in }
        #expect(try keptRuns() == ["silent.log", "ok.log"])
    }

    @Test func theLatestRunsAndTheLastProblemAreKept() async throws {
        _ = try await updater(FakePatcher(["Failed!\r\n"])).update { _ in }
        _ = try await updater(FakePatcher(["Failed!\r\n"])).update { _ in }
        for _ in 0..<12 { _ = try await updater(FakePatcher([Self.nothing])).update { _ in } }
        #expect(try keptRuns() == ["failed.log"] + Array(repeating: "ok.log", count: 10))
    }

    @Test func outputLeftByACrashIsKept() async throws {
        try FakePatcher.write(Self.changes, to: log, age: 60)
        _ = try await updater(FakePatcher([Self.nothing])).update { _ in }
        #expect(try keptRuns() == ["unfinished.log", "ok.log"])
    }

    @Test func onlyThePatcherThatWroteTheLogIsStopped() {
        let list = """
          10       02:00 /bin/perl wine --bottle LOTRO --cx-app C:\\windows\\syswow64\\rundll32.exe patchclient.dll,Patch patch.lotro.com:6015
          11       02:00 /lib/winewrapper.exe --run -- C:\\windows\\syswow64\\rundll32.exe patchclient.dll,Patch patch.lotro.com:6015
          12       01:58 C:\\windows\\syswow64\\rundll32.exe patchclient.dll,Patch patch.lotro.com:6015
          13       00:20 C:\\windows\\syswow64\\rundll32.exe patchclient.dll,Patch patch.lotro.com:6015
          14  1-00:00:00 C:\\windows\\syswow64\\rundll32.exe SelfPatch.dll,SelfPatch
          16       05:00 /bin/zsh -c ps | grep rundll32.exe patchclient.dll,Patch
          15       05:00 C:\\LOTRO\\x64\\lotroclient64.exe
        """
        let now = Date.now
        #expect(patcherIDs(in: list, startedBefore: now.addingTimeInterval(-60), now: now) == [12])
        #expect(patcherIDs(in: list, startedBefore: now.addingTimeInterval(-3600), now: now) == [])
        #expect(secondsRunning("1-02:03:04") == 93784)
    }
}
