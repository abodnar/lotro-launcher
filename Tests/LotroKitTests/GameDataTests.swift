import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import LotroKit

@Suite struct GameDataTests {
    let folder: TemporaryFolder
    let backups: BackupStore
    let server = FakeDownloads()
    var game: URL { folder.url.appending(path: "Game") }
    var staging: URL { folder.url.appending(path: "Repair Files") }
    var records: URL { folder.url.appending(path: "records.json") }
    let config = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "4908.0071", "GameClient.AlwaysPatchHighRes": "true"])

    static let mesh = ["client_mesh.dat", "client_mesh_aux_1.datx"], highres = ["client_highres.dat", "client_highres_aux_1.datx"]
    static let english = ["client_cell_1.dat", "client_map_1.dat", "client_sound.dat", "client_local_English.dat"] + mesh + highres
    /// The files in the game are newer than SSG's originals.
    static func installed(_ name: String) -> Data { DataFileBuilder.healthy(UInt8(100 + english.firstIndex(of: name)!)) }
    static func original(_ name: String) -> Data { DataFileBuilder.healthy(UInt8(1 + english.firstIndex(of: name)!)) }

    init() throws {
        folder = try TemporaryFolder()
        backups = BackupStore(gameFolder: folder.url.appending(path: "Game"), storage: folder.url.appending(path: "Backups"))
        try folder.write("program", to: "Game/program.exe")
        for name in Self.english {
            try Self.installed(name).write(to: game.appending(path: name))
            server.files[name] = Self.original(name)
        }
        list(Self.english.map { LanguageFilesTests.entry($0, Self.original($0)) })
    }

    func list(_ entries: [String], _ language: GameLanguage = .english) {
        server.files["\(language.rawValue)_highres_download_list.xml"] = Data("<?xml version=\"1.0\"?><FileList>\(([LanguageFilesTests.program] + entries).joined())</FileList>".utf8)
    }

    /// `patience` is how long a list may take. It's far more than a busy Mac needs, except where a test waits for it to run out.
    func data(freeSpace: Int64 = .max, running: [GameProcess] = [.none], backups: BackupStore? = nil, patience: Duration = .seconds(120), note: @escaping @Sendable (String) -> Void = { _ in }) -> GameData {
        GameData(server: server, processes: FakeProcesses(running), gameFolder: game, staging: staging, records: records, backups: backups ?? self.backups, freeSpace: { freeSpace }, note: note) {
            try await Task.sleep(for: $0 == GameData.listPatience ? patience : $0 / 50)
        }
    }

    func check(_ names: [String]? = nil) async throws -> GameDataReport { try await data().check(names, .english, config) { _, _ in } }
    func plan(_ names: String...) async throws -> RepairPlan { try await data().plan(names, .english, config) }
    func content(_ name: String) -> Data? { try? Data(contentsOf: game.appending(path: name)) }
    func everything(in folder: URL? = nil) throws -> [String: Data] {
        let folder = folder ?? game
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).reduce(into: [:]) { $0[$1] = try? Data(contentsOf: folder.appending(path: $1)) }
    }
    func damage(_ name: String) throws {
        var bytes = try #require(content(name))
        for index in 0x400..<bytes.count { bytes[index] = 0 }
        try bytes.write(to: game.appending(path: name))
    }
    func remove(_ name: String) throws { try FileManager.default.removeItem(at: game.appending(path: name)) }

    // MARK: Names

    @Test func filesOfASetBelongTogether() {
        #expect(DataFileName("client_mesh.dat")?.set == "client_mesh" && DataFileName("client_mesh_aux_1.datx")?.set == "client_mesh" && DataFileName("CLIENT_Mesh_AUX_12.datx")?.set == "client_mesh")
        #expect(DataFileName("client_cell_1.dat")?.set == "client_cell_1" && DataFileName("client_cell_14.dat")?.set == "client_cell_14" && DataFileName("client_local_English.dat")?.set == "client_local_english")
        for name in ["client_mesh.exe", "client_mesh.dat.exe", "../client_mesh.dat", "x/client_mesh.dat", "mesh.dat", "client_.dat", "client_mesh.dat\n", "lotroclient.exe", ""] { #expect(DataFileName(name) == nil, "\(name)") }
        #expect(DataKind.of(["client_mesh_aux_1.datx", "client_mesh.dat", "client_sound.dat", "client_new_2.dat"]) == [.sounds, .models, .other])
    }

    @Test(arguments: [#"client_mesh.exe"#, #"x64\client_mesh.dat"#, #"..\client_mesh.dat"#, #"raw\en\client_mesh.dat"#, "client_mesh.dat/x", "patchclient.dll", ".client_mesh.dat"])
    func aRepairTakesOnlyDataFiles(name: String) {
        #expect(GameFile(data: name, from: #"\payload\"# + name, size: 1, md5: String(repeating: "a", count: 32), base: URL(string: "http://installer.lotro.com/")!) == nil)
    }

    // MARK: Missing files

    @Test func nothingIsMissingFromAWholeGame() async { #expect(await data().missing(.english, config) == []) }

    @Test func missingAndEmptyFilesAreNoticed() async throws {
        try remove("client_mesh.dat")
        try Data().write(to: game.appending(path: "client_map_1.dat"))
        #expect(await data().missing(.english, config) == ["client_map_1.dat", "client_mesh.dat"])
    }

    @Test func anotherLanguageIsNotDemanded() async throws {
        list((Self.english + ["client_local_DE.dat", "client_local_FR.dat"]).map { LanguageFilesTests.entry($0) })
        #expect(await data().missing(.english, config) == [])
        list(["client_cell_1.dat", "client_local_DE.dat"].map { LanguageFilesTests.entry($0) }, .german)
        #expect(await data().missing(.german, config) == ["client_local_DE.dat"])
        try folder.write("Deutsch", to: "Game/client_local_DE.dat")
        try remove("client_local_English.dat")
        #expect(await data().missing(.german, config) == [])
    }

    @Test func theListIsAskedForOncePerVersion() async {
        for _ in 0..<3 { _ = await data().missing(.english, config) }
        #expect(server.requests.count == 1)
        let newer = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "5000"])
        _ = await data().missing(.english, newer)
        #expect(server.requests.count == 2)
    }

    @Test(arguments: [true, false]) func withoutTheListTheLastGoodGameDecides(isEmptyHanded: Bool) async throws {
        server.status = 500
        #expect(await data().missing(.english, isEmptyHanded ? nil : config) == [])
        try remove("client_mesh_aux_1.datx")
        #expect(await data().missing(.english, isEmptyHanded ? nil : config) == ["client_mesh_aux_1.datx"])
        #expect(data().hasLostFiles(.english))
        try Self.installed("client_mesh_aux_1.datx").write(to: game.appending(path: "client_mesh_aux_1.datx"))
        try remove("client_local_English.dat")
        #expect(data().hasLostFiles(.english) && !data().hasLostFiles(.german))
    }

    /// The patcher may delete files the very first time.
    @Test func filesFromBeforeTheFirstUpdateAreRemembered() async throws {
        server.status = 500
        data().rememberFiles()
        try remove("client_mesh.dat")
        data().rememberFiles()
        #expect(await data().missing(.english, config) == ["client_mesh.dat"])
    }

    @Test func aServerThatHangsDoesNotHoldUpAHealthyGame() async {
        // An hour, so that even a very busy test machine finishes long before the server would answer.
        server.beforePiece = { _, _ in try await Task.sleep(for: .seconds(3600)) }
        let clock = ContinuousClock(), start = clock.now
        #expect(await data(patience: .milliseconds(200)).missing(.english, config) == [])
        #expect(clock.now - start < .seconds(60))
    }

    @Test func highresFilesCountOnlyIfEveryoneGetsThemOrTheyWereThere() async throws {
        let optional = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "4908.0071"])
        try remove("client_highres_aux_1.datx")
        #expect(await data().missing(.english, optional) == ["client_highres_aux_1.datx"])
        try remove("client_highres.dat")
        #expect(await data().missing(.english, optional) == [])
        #expect(await data().missing(.english, config) == Self.highres)
    }

    @Test func highresFilesThatWereThereAreMissed() async throws {
        let optional = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "4908.0071"])
        #expect(await data().missing(.english, optional) == [])
        for name in Self.highres { try remove(name) }
        #expect(await data().missing(.english, optional) == Self.highres)
    }

    // MARK: Checking

    @Test func aHealthyGameHasNothingWrongAndIsNotChanged() async throws {
        let before = try everything(), progress = Mutex<[Int]>([])
        #expect(try await data().check(nil, .english, config, onProgress: { done, total in progress.withLock { $0 += [done, total] } }) == GameDataReport())
        #expect(try everything() == before)
        let total = Self.english.reduce(0) { $0 + Self.installed($1).count }
        #expect(progress.withLock { $0.suffix(2) } == [total, total])
    }

    @Test func damagedAndMissingFilesAreNamed() async throws {
        try damage("client_mesh_aux_1.datx")
        try remove("client_map_1.dat")
        #expect(try await check() == GameDataReport(damaged: ["client_mesh_aux_1.datx"], missing: ["client_map_1.dat"]))
        #expect(try await check(["client_sound.dat"]) == GameDataReport())
        #expect(try await check(["client_mesh.dat"]) == GameDataReport(damaged: ["client_mesh_aux_1.datx"]), "The whole set is read")
    }

    @Test func checkingWorksWithoutTheServer() async throws {
        server.status = 500
        _ = await data().missing(.english, nil)
        try damage("client_mesh.dat")
        #expect(try await check() == GameDataReport(damaged: ["client_mesh.dat"]))
    }

    @Test(arguments: [[GameProcess.game], [.none, .patcher]]) func checkingNeedsTheGameToItself(running: [GameProcess]) async throws {
        await #expect(throws: BackupError.busy) { try await data(running: running).check(nil, .english, config) { _, _ in } }
        let lock = try backups.lock()
        await #expect(throws: BackupError.busy) { try await check() }
        withExtendedLifetime(lock) {}
    }

    @Test func checkingCanBeCancelledAndLetsGo() async throws {
        let work = Task {
            while !Task.isCancelled { await Task.yield() }
            _ = try await check()
        }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(try await check() == GameDataReport())
    }

    // MARK: Planning

    @Test func aSetIsOnlyEverReplacedAsAWhole() async throws {
        let plan = try await plan("client_mesh_aux_1.datx")
        #expect(plan.names.sorted() == Self.mesh && plan.kinds == [.models])
        #expect(plan.downloadSize == Self.mesh.reduce(0) { $0 + Self.original($1).count })
        #expect(try await data().plans(.english, config).map(\.kinds) == [[.sounds], [.maps], [.texts], [.landscape], [.models], [.highres]])
    }

    /// Leaving the file out would replace only a part of its set.
    @Test func aListWithAnUnusableDataFileIsNotUsed() async throws {
        for bad in [LanguageFilesTests.entry("client_mesh_aux_1.datx", md5: "x"), LanguageFilesTests.entry("client_mesh_aux_1.datx", size: 0), LanguageFilesTests.entry("client_mesh_aux_1.datx", from: "http://example.com/client_mesh_aux_1.datx")] {
            list([LanguageFilesTests.entry("client_mesh.dat"), LanguageFilesTests.entry("client_local_English.dat"), bad])
            await #expect(throws: ServerError.self) { try await plan("client_mesh.dat") }
        }
    }

    @Test func whatSSGDoesNotOfferCannotBeReplaced() async throws {
        await #expect(throws: ServerError.self) { try await plan("client_new.dat") }
        await #expect(throws: ServerError.self) { try await plan("client_mesh.dat", "client_new.dat") }
        await #expect(throws: ServerError.self) { try await plan("program.exe") }
        await #expect(throws: ServerError.self) { try await plan("client_local_DE.dat") }
        await #expect(throws: ServerError.self) { try await data().plan(["client_mesh.dat"], .english, LauncherConfig(["URL.AkamaiDownloadURL": "http://example.com/", "Game.Version": "1"])) }
    }

    // MARK: Replacing

    @Test func theWholeSetIsReplacedAndNothingElse() async throws {
        try damage("client_mesh.dat")
        try folder.write("added by an update", to: "Game/client_mesh_aux_2.datx")
        var expected = try everything()
        let before = expected
        try await data().install(try await plan("client_mesh.dat")) { _ in }
        for name in Self.mesh { expected[name] = Self.original(name) }
        expected["client_mesh_aux_2.datx"] = nil
        #expect(try everything() == expected)
        let state = try backups.current()
        #expect(state.activity == .damaged && state.gameMayHaveChanged && state.unchecked?.sorted() == Self.mesh, "It has to be updated before anyone plays")
        #expect(try everything(in: backups.location(of: #require(state.pending))) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "Backups").path).count == 3, "One backup, its record and the lock")

        try data().finishRepair()
        #expect(try backups.current().unchecked == nil && !FileManager.default.fileExists(atPath: staging.path))
    }

    @Test(arguments: ["checksum", "size", "error", "space", "game", "link"]) func whenSomethingIsWrongNothingChanges(problem: String) async throws {
        try damage("client_mesh.dat")
        if problem == "link" {
            try FileManager.default.moveItem(at: game.appending(path: "client_mesh.dat"), to: folder.url.appending(path: "elsewhere.dat"))
            try FileManager.default.createSymbolicLink(at: game.appending(path: "client_mesh.dat"), withDestinationURL: folder.url.appending(path: "elsewhere.dat"))
        }
        let before = try everything(), plan = try await plan("client_mesh.dat")
        switch problem {
        case "checksum": server.files["client_mesh_aux_1.datx"]![0x500] ^= 1
        case "size": server.files["client_mesh_aux_1.datx"]!.removeLast()
        case "error": server.status = 404
        default: break
        }
        let data = data(freeSpace: problem == "space" ? Int64(plan.downloadSize) + GameDownloads.spareSpace - 1 : .max, running: [problem == "game" ? .game : .none])
        await #expect(throws: (any Error).self) { try await data.install(plan) { _ in } }
        #expect(try everything() == before)
        #expect(try backups.current() == .init())
    }

    @Test func cancellingChangesNothingAndCanBeTakenUpAgain() async throws {
        try damage("client_mesh.dat")
        let before = try everything(), plan = try await plan("client_mesh.dat"), (reached, signal) = AsyncStream.makeStream(of: Void.self)
        server.beforePiece = { _, position in
            guard position >= 400 else { return }
            signal.yield()
            try await Task.sleep(for: .seconds(60))
        }
        let work = Task { try await data().install(plan) { _ in } }
        for await _ in reached { break }
        while !data().waitingPlaces(plan).values.contains(where: { ((try? Data(contentsOf: $0))?.count ?? 0) >= 400 }) { try await Task.sleep(for: .milliseconds(1)) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(try everything() == before && backups.current() == .init())
        server.beforePiece = { _, _ in }
        try await data().install(plan) { _ in }
        #expect(Self.mesh.allSatisfy { content($0) == Self.original($0) })
        #expect(server.requests.contains { $0.value(forHTTPHeaderField: "Range") == "bytes=400-" })
    }

    // MARK: With the patcher

    func updater(_ patcher: FakePatcher, _ backups: BackupStore? = nil) -> Updater {
        Updater(install: GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: game), patchServer: "p", language: .english, processes: patcher,
                backups: backups ?? self.backups, logFolder: folder.url.appending(path: "Logs"), lastWake: { .distantPast }) { _ in try await Task.sleep(for: .milliseconds(1)) }
    }

    /// Brings SSG's originals up to date, as the real one does.
    func patcher(_ outputs: [String] = [UpdaterTests.changes]) -> FakePatcher {
        let game = game
        return FakePatcher(outputs) { _ in
            for name in Self.english where (try? Data(contentsOf: game.appending(path: name))) == Self.original(name) { try? Self.installed(name).write(to: game.appending(path: name)) }
        }
    }

    /// Everything that the app does for a repair, in its order.
    func repair(_ backups: BackupStore, _ plan: RepairPlan) async throws {
        try await data(backups: backups).install(plan) { _ in }
        guard try await updater(patcher(), backups).update(isRepair: true, onProgress: { _ in }) == .updated else { throw CocoaError(.featureUnsupported) }
        guard try await data(backups: backups).check(plan.names, .english, config, onProgress: { _, _ in }) == GameDataReport() else { throw CocoaError(.fileReadCorruptFile) }
        try data(backups: backups).finishRepair()
    }

    @Test(arguments: [true, false]) func aRepairedGameIsWholeAndAnOlderBackupStays(hasOlder: Bool) async throws {
        if hasOlder { _ = try await updater(FakePatcher([UpdaterTests.changes])).update { _ in } }
        let older = try backups.current().kept
        try damage("client_mesh.dat")
        let broken = try everything()
        try await repair(backups, plan("client_mesh.dat"))
        #expect(Self.english.allSatisfy { content($0) == Self.installed($0) })
        let state = try backups.current(), kept = try #require(state.kept)
        #expect(state.activity == .idle && state.pending == nil && !state.gameMayHaveChanged && state.unchecked == nil)
        if hasOlder { #expect(kept == older) } else { #expect(try everything(in: backups.location(of: kept)) == broken) }
    }

    /// The files in the game are SSG's old ones by then, so this isn't like being offline before an update.
    @Test func aPatchServerThatIsNotThereLeavesTheRepairUnfinished() async throws {
        try damage("client_mesh.dat")
        try await data().install(try await plan("client_mesh.dat")) { _ in }
        guard case .failed = try await updater(FakePatcher([UpdaterTests.offline])).update(isRepair: true, onProgress: { _ in }) else { Issue.record("expected a failure"); return }
        #expect(try backups.recover().activity == .damaged && backups.current().pending != nil)
        #expect(try await updater(patcher()).update { _ in } == .updated)
        #expect(try backups.current().activity == .idle && backups.current().unchecked != nil, "Still to be checked")
    }

    @Test func aRepairCanBeUndoneBeforeItIsFinished() async throws {
        try damage("client_mesh.dat")
        let broken = try everything()
        try await data().install(try await plan("client_mesh.dat")) { _ in }
        _ = try backups.recover()
        try backups.restore()
        #expect(try everything() == broken && backups.current() == .init())
    }

    /// Stops before every change to the disk after the download, then relaunches. Either nothing was replaced, or the game counts as unfinished with whole sets in it.
    @Test(arguments: [true, false]) func aCrashAtAnyStepIsRecovered(hasOlder: Bool) async throws {
        var outcomes: Set<String> = []
        for crash in 1... {
            try? FileManager.default.removeItem(at: folder.url.appending(path: "Backups"))
            for name in Self.english { try Self.installed(name).write(to: game.appending(path: name)) }
            if hasOlder { _ = try await updater(FakePatcher([UpdaterTests.changes])).update { _ in } }
            let healthy = try everything()
            try damage("client_mesh.dat")
            let broken = try everything(), plan = try await plan("client_mesh.dat"), steps = Counter(from: 0)
            var crashing = backups
            crashing.willTake = { _ in
                steps.record(1)
                // Nothing after a crash happens either.
                if steps.recorded.count >= crash { throw CocoaError(.userCancelled) }
            }
            do { try await repair(crashing, plan) } catch {}
            let finished = steps.recorded.count < crash

            let state = try backups.recover(), now = try everything()
            let replaced = Self.mesh.filter { now[$0] != broken[$0] }
            #expect(replaced.isEmpty || replaced.count == 2 || now == healthy, "crash \(crash): \(replaced)")
            if now[Self.mesh[0]] == Self.original(Self.mesh[0]) { #expect(state.activity == .damaged && state.unchecked != nil, "crash \(crash)") }
            if state.activity == .idle, state.unchecked == nil { #expect(now == broken || now == healthy, "crash \(crash)") }
            let copies = try [state.pending, state.kept].compactMap(\.self).map { try everything(in: backups.location(of: $0)) }
            #expect(copies.allSatisfy { $0 == broken || $0 == healthy }, "crash \(crash)")
            if hasOlder { #expect(copies.contains(healthy) , "crash \(crash)") }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "Backups").path).count { UUID(uuidString: $0) != nil } == copies.count, "crash \(crash)")
            outcomes.insert("\(state.activity) \(state.unchecked != nil) \(now == broken ? "old" : now == healthy ? "done" : "replaced")")

            // The next launch updates, checks what isn't checked, and repairs again if the damage is still there.
            _ = try await updater(patcher()).update { _ in }
            if try await check() != GameDataReport() { try await repair(backups, plan) }
            #expect(try everything() == healthy, "crash \(crash)")
            if finished { break }
        }
        #expect(outcomes.isSuperset(of: ["idle false old", "damaged true old", "damaged true replaced", "damaged true done", "idle false done"]), "\(outcomes)")
    }

    @Test func forgottenDownloadsAreDeletedAfterAWeek() throws {
        try folder.write("part", to: "Repair Files/abc")
        try data().expireDownloads(now: .now)
        #expect(FileManager.default.fileExists(atPath: staging.path))
        try data().expireDownloads(now: .now + 8 * 86400)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }
}
