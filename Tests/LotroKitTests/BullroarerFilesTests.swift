import CryptoKit
import Foundation
import Testing
@testable import LotroKit

/// A made-up game, and a made-up Bullroarer that's different from it.
@Suite struct BullroarerFilesTests {
    struct Crash: Error {}

    let folder: TemporaryFolder
    let backups: BackupStore
    let server = FakeDownloads()
    var normal: URL { folder.url.appending(path: "Bottles/LOTRO/drive_c/The Lord of the Rings Online") }
    var storage: URL { folder.url.appending(path: "Launcher") }
    var own: URL { storage.appending(path: "Bullroarer") }
    var game: URL { own.appending(path: "The Lord of the Rings Online") }

    static let names = ["client_general.dat", "client_mesh.dat", "client_mesh_aux_1.datx", "client_local_English.dat"]
    static func config(_ version: String = "5000.1") -> LauncherConfig { LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/QA/Caradhras/", "Game.Version": version, "GameClient.AlwaysPatchHighRes": "true"]) }
    let config = config()

    init() throws {
        folder = try TemporaryFolder()
        backups = BackupStore(gameFolder: folder.url.appending(path: "Bottles/LOTRO/drive_c/The Lord of the Rings Online"), storage: folder.url.appending(path: "Launcher/Backups"))
        try folder.write("live program", to: "Bottles/LOTRO/drive_c/The Lord of the Rings Online/x64/lotroclient64.exe")
        for name in Self.names + ["client_local_DE.dat", "client_Unknown-Kind.dat"] { try folder.write("live \(name)", to: "Bottles/LOTRO/drive_c/The Lord of the Rings Online/\(name)") }
        try FileManager.default.createDirectory(at: folder.url.appending(path: "Bottles/LOTRO/dosdevices"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.url.appending(path: "Bottles/LOTRO/dosdevices/z:").path, withDestinationPath: "/")
        offer("one")
    }

    static func original(_ name: String, _ version: String) -> Data { Data("Bullroarer \(version) \(name)".utf8) }

    /// Puts a version on SSG's server.
    func offer(_ version: String) {
        for name in Self.names { server.files[name] = Self.original(name, version) }
        server.files["en_highres_download_list.xml"] = Data("<FileList>\((Self.names.map { LanguageFilesTests.entry($0, Self.original($0, version)) } + [LanguageFilesTests.program]).joined())</FileList>".utf8)
    }

    func files(_ processes: any ProcessRunner = FakeProcesses([.none]), freeSpace: Int64 = .max, willChange: @escaping @Sendable () throws -> Void = {}) -> BullroarerFiles {
        BullroarerFiles(normal: GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: normal, bottle: folder.url.appending(path: "Bottles/LOTRO")), normalBackups: backups, storage: storage,
                        server: server, processes: processes, logFolder: folder.url.appending(path: "Logs"), freeSpace: { freeSpace }, note: { _ in }, pause: { try await Task.sleep(for: $0 == GameData.listPatience ? .seconds(120) : $0 / 50) }, willChange: willChange)
    }

    /// Brings Bullroarer's data up to date, as the real patcher does.
    func patcher(_ output: String = UpdaterTests.changes) -> FakePatcher {
        let game = game
        return FakePatcher(Array(repeating: output, count: 20)) { _ in
            for name in Self.names where output == UpdaterTests.changes && FileManager.default.fileExists(atPath: game.appending(path: name).path) { try? Data("current \(name)".utf8).write(to: game.appending(path: name)) }
            try? Data("Bullroarer program".utf8).write(to: game.appending(path: "x64/lotroclient64.exe"))
        }
    }

    static let refusal = "Connecting to 1.2.3.4:8015\r\nChecking files...files to patch: 0 bytes to download: 0\r\nFile patching complete\r\nchecking data...Data patch check failed result code: 0x81930003\r\nFailed to check data: Unknown result code: 0x81930003\r\n"

    /// Everything the launcher does, in its order.
    func setUp(_ files: BullroarerFiles, _ config: LauncherConfig? = nil) async throws {
        let config = config ?? self.config
        try files.recover()
        if let plan = try await files.plan(config) { try await files.install(plan, config) { _ in } }
        guard case .updated = try await files.update("1.2.3.4:8015", onProgress: { _ in }) else { throw CocoaError(.featureUnsupported) }
        guard await files.missing(config).isEmpty else { throw CocoaError(.fileNoSuchFile) }
        try files.finish()
    }

    func everything(in folder: URL) throws -> [String: Data] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).reduce(into: [:]) { $0[$1] = try? Data(contentsOf: folder.appending(path: $1)) }
    }
    static let complete = Dictionary(uniqueKeysWithValues: names.map { ($0, Data("current \($0)".utf8)) } + [("x64/lotroclient64.exe", Data("Bullroarer program".utf8))])

    // MARK: Setting it up

    @Test func aWholeGameIsMadeAndTheNormalOneIsOnlyRead() async throws {
        let before = try everything(in: normal), patcher = patcher(), files = files(patcher)
        #expect(!files.exists)
        let plan = try #require(await files.plan(config)), size = Self.names.reduce(0) { $0 + Self.original($1, "one").count }
        #expect(plan.reason == .first && plan.downloadSize == size && plan.fullSize == size && plan.spaceNeeded == size + 5_000_000_000)
        #expect(!files.exists, "Asking makes nothing")
        try await setUp(files)
        #expect(try everything(in: game) == Self.complete, "Neither the live data nor another language's is in it")
        #expect(try everything(in: normal) == before)
        #expect(files.exists && files.size() > 0)
        #expect(try await files.plan(config) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: own.path).sorted() == ["Game Files.json", "The Lord of the Rings Online", "Update", "state.json"], "The downloads are gone")
        #expect(try FileManager.default.contentsOfDirectory(atPath: own.appending(path: "Update").path).sorted() == ["lock", "state.json"], "No backups")
        #expect(try own.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(patcher.runs.allSatisfy { $0.contains("1.2.3.4:8015") && $0.contains(game.path) && $0.contains("--language=English") && !$0.contains(normal.path) })
        #expect(try files.install.windowsPath("x64/lotroclient64.exe").hasPrefix(#"Z:\"#))
    }

    @Test func theRealListHasAllOfItsData() async throws {
        server.files["en_highres_download_list.xml"] = try fixture("bullroarer/files.xml")
        let data = try fixture("bullroarer/config.xml"), config = try await ServerClient(testServer: FakeHTTP { _ in (200, data) }).config(at: URL(string: "https://gls-bullroarer.lotro.com/c")!)
        let plan = try #require(await files().plan(config))
        #expect(plan.files.names.count == 31 && plan.downloadSize == 46_632_271_872)
        #expect(server.requests.map(\.url?.absoluteString) == ["http://installer.lotro.com/lotro/QA/Caradhras/5000.0071.1440.1066/en_highres_download_list.xml"])
    }

    @Test func cancellingKeepsTheDownloadForTheNextTry() async throws {
        let files = files(patcher()), plan = try #require(await files.plan(config)), (reached, signal) = AsyncStream.makeStream(of: Void.self)
        server.beforePiece = { name, position in
            guard position >= 8, !name.hasSuffix(".xml") else { return }
            signal.yield()
            try await Task.sleep(for: .seconds(60))
        }
        let work = Task { try await files.install(plan, config) { _ in } }
        for await _ in reached { break }
        while try await files.plan(config)?.downloadSize == plan.downloadSize { try await Task.sleep(for: .milliseconds(1)) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(files.exists && files.size() > 0)
        let rest = try #require(await files.plan(config))
        #expect(rest.reason == .first && rest.downloadSize < plan.downloadSize && rest.fullSize == plan.fullSize)
        server.beforePiece = { _, _ in }
        try await setUp(files)
        #expect(try everything(in: game) == Self.complete)
        #expect(server.requests.contains { $0.value(forHTTPHeaderField: "Range") == "bytes=8-" })
    }

    @Test(arguments: ["checksum", "error", "space", "game", "link"]) func whenSomethingIsWrongThereIsNothingToPlay(problem: String) async throws {
        let plan = try #require(await files().plan(config)), before = try everything(in: normal)
        switch problem {
        case "checksum": server.files["client_general.dat"]![3] ^= 1
        case "error": server.status = 404
        case "link": try FileManager.default.createSymbolicLink(at: normal.appending(path: "raw"), withDestinationURL: normal)
        default: break
        }
        let files = files(FakeProcesses([problem == "game" ? .game : .none]), freeSpace: problem == "space" ? Int64(plan.spaceNeeded) - 1 : .max)
        await #expect(throws: (any Error).self) { try await files.install(plan, config) { _ in } }
        server.status = nil
        #expect(try await files.plan(config)?.reason == .first)
        #expect(BullroarerFilesTests.names.allSatisfy { !FileManager.default.fileExists(atPath: game.appending(path: $0).path) })
        if problem == "link" {
            try FileManager.default.removeItem(at: normal.appending(path: "raw"))
            #expect(!FileManager.default.fileExists(atPath: game.path))
        }
        #expect(try everything(in: normal) == before)
    }

    @Test func aBottleWithoutADriveForTheFolderIsToldBeforeTheDownload() async throws {
        try FileManager.default.removeItem(at: folder.url.appending(path: "Bottles/LOTRO/dosdevices/z:"))
        await #expect(throws: ServerError.self) { try await files().plan(config) }
        #expect(server.requests.isEmpty)
    }

    // MARK: Later

    @Test func filesThatThePatcherDeletedAreDownloadedAgainAsAWholeSet() async throws {
        let files = files(patcher())
        try await setUp(files)
        try FileManager.default.removeItem(at: game.appending(path: "client_mesh_aux_1.datx"))
        let missing = await files.missing(config)
        #expect(missing == ["client_mesh_aux_1.datx"])
        let plan = try #require(await files.plan(config, missing: missing))
        #expect(plan.reason == .missing && plan.files.names.sorted() == ["client_mesh.dat", "client_mesh_aux_1.datx"])
        try await files.install(plan, config) { _ in }
        try await setUp(files)
        #expect(try everything(in: game) == Self.complete)
    }

    @Test func anOutdatedGameIsReplacedAndNotKeptMeanwhile() async throws {
        try await setUp(files(patcher()))
        let files = files(patcher(Self.refusal)), newer = Self.config("5000.2")
        #expect(try await files.plan(newer) == nil, "Only the patch server knows")
        #expect(try await files.update("1.2.3.4:8015") { _ in } == .failed(PatchOutputParser.dataRefused))
        #expect(try await files.plan(config) == nil, "The same files again wouldn't help")
        offer("two")
        let plan = try #require(await files.plan(newer))
        #expect(plan.reason == .outdated && plan.downloadSize == plan.fullSize)
        server.beforePiece = { name, _ in if name.hasSuffix("dat") { throw URLError(.cannotDecodeRawData) } }
        await #expect(throws: (any Error).self) { try await files.install(plan, newer) { _ in } }
        #expect(BullroarerFilesTests.names.allSatisfy { !FileManager.default.fileExists(atPath: game.appending(path: $0).path) }, "The old ones don't take up space")
        server.beforePiece = { _, _ in }
        try await setUp(self.files(patcher()), newer)
        #expect(try everything(in: game) == Self.complete)
    }

    // MARK: Crashes

    /// Stops before every change to the disk, then starts again. It can never be played before it's complete, and the normal game never changes.
    @Test func aCrashAtAnyStepIsTakenUpAgain() async throws {
        let before = try everything(in: normal)
        var steps = 0
        for crash in 1... {
            if files().exists { try files().delete() }
            let counter = Counter(from: 1)
            do { try await setUp(files(patcher()) { if counter.next() >= crash { throw Crash() } }) } catch {}
            steps = crash
            #expect(try everything(in: normal) == before, "crash \(crash)")
            if counter.next() <= crash { break }
            let again = files(patcher())
            try await setUp(again)
            #expect(try everything(in: game) == Self.complete, "crash \(crash)")
            #expect(try again.state() == .init(), "crash \(crash)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: own.path).sorted() == ["Game Files.json", "The Lord of the Rings Online", "Update", "state.json"], "crash \(crash)")
        }
        #expect(steps > 10, "\(steps)")
    }

    // MARK: Deleting

    @Test func deletingTakesAllOfItAndNothingElse() async throws {
        let before = try everything(in: normal)
        try folder.write("mine", to: "Launcher/Accounts/one")
        try await setUp(files(patcher()))
        try files().delete()
        #expect(!files().exists)
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.path).sorted() == ["Accounts", "Backups"])
        #expect(try everything(in: normal) == before)
        #expect(throws: ServerError.self, "There's nothing to delete") { try files().delete() }
    }

    @Test func aPartOfADownloadCanBeDeleted() async throws {
        let files = files(), plan = try #require(await files.plan(config))
        server.status = 500
        await #expect(throws: (any Error).self) { try await files.install(plan, config) { _ in } }
        #expect(files.exists)
        try files.delete()
        #expect(!files.exists && !FileManager.default.fileExists(atPath: own.path))
    }

    /// Whatever stands where the launcher's folder should be, only that one is ever deleted.
    @Test(arguments: ["link to a folder", "link to the game", "no record", "record is a link", "file"]) func anythingElseIsLeftAlone(kind: String) throws {
        let files = FileManager.default, other = folder.url.appending(path: "Precious")
        try folder.write("{}", to: "Precious/state.json")
        try files.createDirectory(at: storage, withIntermediateDirectories: true)
        switch kind {
        case "link to a folder": try files.createSymbolicLink(at: own, withDestinationURL: other)
        case "link to the game":
            try folder.write("{}", to: "Bottles/LOTRO/drive_c/The Lord of the Rings Online/state.json")
            try files.createSymbolicLink(at: own, withDestinationURL: normal)
        case "no record": try folder.write("mine", to: "Launcher/Bullroarer/notes.txt")
        case "record is a link":
            try folder.write("mine", to: "Launcher/Bullroarer/notes.txt")
            try files.createSymbolicLink(at: own.appending(path: "state.json"), withDestinationURL: other.appending(path: "state.json"))
        default: try folder.write("mine", to: "Launcher/Bullroarer")
        }
        let before = try everything(in: folder.url)
        #expect(!self.files().exists)
        #expect(throws: (any Error).self) { try self.files().delete() }
        try self.files().expire(now: .now + 100 * 86400)
        #expect(try everything(in: folder.url) == before)
    }

    /// Links inside it are deleted, and not what they lead to.
    @Test func linksInsideAreNotFollowed() async throws {
        try await setUp(files(patcher()))
        try folder.write("mine", to: "Precious/file")
        try FileManager.default.createSymbolicLink(at: game.appending(path: "link"), withDestinationURL: folder.url.appending(path: "Precious"))
        try files().delete()
        #expect(!FileManager.default.fileExists(atPath: own.path) && FileManager.default.fileExists(atPath: folder.url.appending(path: "Precious/file").path))
    }

    @Test func nothingIsDeletedWhileAGameOrPatcherRuns() async throws {
        try await setUp(files(patcher()))
        for process in [GameProcess.game, .patcher, .officialLauncher] { #expect(throws: BackupError.busy) { try files(FakeProcesses([process])).delete() } }
        #expect(try everything(in: game) == Self.complete)
    }

    @Test func aDeletionThatIsCutShortIsFinishedLater() async throws {
        for crash in 1...2 {
            try await setUp(files(patcher()))
            let counter = Counter(from: 1)
            // The first step takes it out of use, and the second deletes it.
            do { try files(willChange: { if counter.next() >= crash { throw Crash() } }).delete() } catch {}
            #expect(files().exists == (crash == 1))
            if crash == 1 { #expect(try everything(in: game) == Self.complete, "All or nothing"); continue }
            #expect(try FileManager.default.contentsOfDirectory(atPath: storage.path).contains(".Bullroarer deleted"))
            try files().expire(now: .now)
            #expect(try FileManager.default.contentsOfDirectory(atPath: storage.path) == ["Backups"])
        }
    }

    @Test func aDownloadThatNobodyCameBackForIsDeletedAfterAWeek() async throws {
        let files = files(), plan = try #require(await files.plan(config))
        server.status = 500
        await #expect(throws: (any Error).self) { try await files.install(plan, config) { _ in } }
        try files.expire(now: .now + 6 * 86400)
        #expect(files.exists)
        try files.expire(now: .now + 8 * 86400)
        #expect(!files.exists)
        server.status = nil
        try await setUp(self.files(patcher()))
        try files.expire(now: .now + 100 * 86400)
        #expect(files.exists, "A complete one stays until the person deletes it")
    }
}
