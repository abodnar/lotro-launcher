import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import LotroKit

/// SSG's download server, with whatever is wrong with it that a test needs.
final class FakeDownloads: Downloader, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [URLRequest] = [], active = 0, most = 0
    var files: [String: Data] = [:]
    /// Files whose connection breaks after so many bytes, as often as it says.
    var breaks: [String: (after: Int, times: Int)] = [:]
    var status: Int?
    var ignoresRanges = false
    /// Runs before each piece of 4 bytes.
    var beforePiece: @Sendable (String, Int) async throws -> Void = { _, _ in }

    var requests: [URLRequest] { lock.withLock { asked } }
    func requests(for name: String) -> [URLRequest] { requests.filter { $0.url!.lastPathComponent == name } }
    var mostAtOnce: Int { lock.withLock { most } }

    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, DownloadContent) {
        let name = request.url!.lastPathComponent
        let (content, limit) = lock.withLock { () -> (Data?, Int?) in
            asked.append(request)
            active += 1
            most = max(most, active)
            guard let (after, times) = breaks[name], times > 0 else { return (files[name], nil) }
            breaks[name] = (after, times - 1)
            return (files[name], after)
        }
        let range = ignoresRanges ? nil : request.value(forHTTPHeaderField: "Range")?.firstMatch(of: /bytes=(\d+)-/)
        let from = range.flatMap { Int($0.1) } ?? 0
        let code = content == nil ? 404 : status ?? (from > 0 ? 206 : 200), body = content?.dropFirst(from) ?? Data()
        let headers = from > 0 ? ["Content-Range": "bytes \(from)-\((content?.count ?? 1) - 1)/\(content?.count ?? 0)"] : [:]
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        let (pieces, stream) = AsyncThrowingStream.makeStream(of: Data.self)
        let sending = Task { [beforePiece] in
            defer { self.lock.withLock { self.active -= 1 } }
            var sent = 0, rest = body
            while !rest.isEmpty {
                do { try await beforePiece(name, from + sent) } catch { return stream.finish(throwing: error) }
                if let limit, sent >= limit { return stream.finish(throwing: URLError(.networkConnectionLost)) }
                stream.yield(Data(rest.prefix(4)))
                (sent, rest) = (sent + 4, rest.dropFirst(4))
            }
            stream.finish()
        }
        stream.onTermination = { _ in sending.cancel() }
        // As with `URLSessionDownloader`, reading that ends for any reason ends the download.
        return (response, DownloadContent(pieces) { sending.cancel() })
    }
}

@Suite struct LanguageFilesTests {
    let folder: TemporaryFolder
    let backups: BackupStore
    let server = FakeDownloads()
    var game: URL { folder.url.appending(path: "Game") }
    var staging: URL { folder.url.appending(path: "Language Files") }
    let config = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "4908.0071"])

    let german = Data("die deutschen Texte".utf8), video = Data("ein Film".utf8)

    init() throws {
        folder = try TemporaryFolder()
        backups = BackupStore(gameFolder: folder.url.appending(path: "Game"), storage: folder.url.appending(path: "Backups"))
        for path in ["client_local_English.dat", "raw/en/intro.bik", "raw/en/logo/one.jpg", "client_general.dat", "program.exe", "corestrings.dll"] { try folder.write("old \(path)", to: "Game/\(path)") }
        server.files["client_local_DE.dat"] = german
        server.files["intro_de.bik"] = video
        list(.english, englishEntries)
        list(.german, germanEntries)
    }

    static func entry(_ to: String, from: String? = nil, _ content: Data = Data("x".utf8), size: Int? = nil, md5: String? = nil) -> String {
        let sum = md5 ?? Insecure.MD5.hash(data: content).map { String(format: "%02x", $0) }.joined()
        return "<File><From>\(from ?? #"\payload\"# + to)</From><To>\(to)</To><Size>\(size ?? content.count)</Size><MD5>\(sum)</MD5></File>"
    }
    static let program = entry("program.exe"), shared = entry("client_general.dat")
    static let germanStrings = Data("deutsch".utf8), englishMark = entry("corestrings.dll", Data("english".utf8)), germanMark = entry("corestrings.dll", germanStrings)
    /// What the patcher does when it's really asked for German.
    func patchToGerman() throws { try Self.germanStrings.write(to: game.appending(path: "corestrings.dll")) }
    var englishEntries: [String] { [Self.program, Self.englishMark, Self.shared, Self.entry("client_local_English.dat"), Self.entry(#"raw\en\intro.bik"#)] }
    var germanEntries: [String] { [Self.program, Self.germanMark, Self.shared, Self.entry("client_local_DE.dat", from: #"\output\dat\win32\client_local_DE.dat"#, german), Self.entry(#"raw\de\intro_de.bik"#, video)] }

    func list(_ language: GameLanguage, _ entries: [String]) {
        server.files["\(language.rawValue)_highres_download_list.xml"] = Data("<?xml version=\"1.0\"?><FileList>\(entries.joined())</FileList>".utf8)
    }

    func languageFiles(freeSpace: Int64 = .max, running: GameProcess = .none) -> LanguageFiles {
        LanguageFiles(server: server, processes: FakeProcesses([running]), gameFolder: game, staging: staging, backups: backups, freeSpace: { freeSpace }) { _ in await Task.yield() }
    }

    func plan() async throws -> LanguagePlan { try await languageFiles().plan(from: .english, to: .german, config: config) }

    func content(_ path: String) -> Data? { try? Data(contentsOf: game.appending(path: path)) }
    /// Everything in the game folder, to compare.
    func everything() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: game.path) { if let data = content(path) { found[path] = data } }
        return found
    }

    // MARK: The list

    @Test func plansOnlyWhatIsMissing() async throws {
        let plan = try await plan()
        #expect(plan.missing.map(\.path) == ["client_local_DE.dat", "raw/de/intro_de.bik"])
        #expect(plan.downloadSize == german.count + video.count)
        #expect(plan.leftovers == ["client_local_English.dat", "raw/en/intro.bik"])
        #expect(plan.missing[0].address.absoluteString == "http://installer.lotro.com/lotro/4908.0071/output/dat/win32/client_local_DE.dat")
        try folder.write("already here", to: "Game/client_local_DE.dat")
        #expect(try await self.plan().missing.map(\.path) == ["raw/de/intro_de.bik"])
    }

    @Test(arguments: [
        #"raw\de\..\..\program.bik"#, #"..\raw\de\film.bik"#, #"\raw\de\film.bik"#, "/raw/de/film.bik", #"raw/de/film.bik"#, #"C:\raw\de\film.bik"#, #"raw\de\film.exe"#, #"raw\de\film.dll"#,
        #"raw\de\film.bik.exe"#, #"raw\en\film.bik"#, #"raw\de\.hidden.bik"#, #"raw\de\\film.bik"#, #"raw\de\a:b.bik"#, "raw\\de\\a\u{0}b.bik", "client_local_English.dat", "client_local_FR.dat", "client_general2.dat",
        #"x64\client_local_DE.dat"#, #"raw\de\..\film.bik"#, "film.bik", "patch.dll", #"raw\de"#, #"raw\de\."#, #"raw\de\%2e%2e\film.bik"#, "raw\\de\\film.bik\n", "",
    ])
    func otherFilesAreIgnored(name: String) async throws {
        #expect(GameFile(listed: name, from: #"\payload\film.bik"#, size: 1, md5: String(repeating: "a", count: 32), base: URL(string: "http://installer.lotro.com/")!, language: .german) == nil)
        if !name.contains("\u{0}") { list(.german, germanEntries + [Self.entry(name)]) }
        #expect(try await plan().missing.map(\.path) == ["client_local_DE.dat", "raw/de/intro_de.bik"])
    }

    /// The address could name another file than the one it's saved as.
    @Test(arguments: [#"\tools\evil.exe"#, #"\payload\..\film.bik"#, #"http://example.com/film.bik"#, #"\\example.com\film.bik"#, #"\payload\film.bik?x"#, ""])
    func anAddressThatIsNotForTheFileIsIgnored(from: String) async throws {
        list(.german, germanEntries + [Self.entry(#"raw\de\film.bik"#, from: from)])
        #expect(try await plan().missing.map(\.path) == ["client_local_DE.dat", "raw/de/intro_de.bik"])
    }

    @Test(arguments: [(0, nil), (-5, nil), (99_000_000_000, nil), (1, "../../x"), (1, "abc")] as [(Int, String?)])
    func aFileThatCannotBeCheckedIsIgnored(size: Int, md5: String?) async throws {
        list(.german, germanEntries + [Self.entry(#"raw\de\film.bik"#, size: size, md5: md5)])
        #expect(try await plan().missing.count == 2)
    }

    @Test(arguments: ["http://example.com/lotro/", "http://installer.lotro.com.example.com/", "http://x@installer.lotro.com/", "http://installer.lotro.com:81/", "file:///etc/", "ftp://installer.lotro.com/"])
    func filesComeOnlyFromSSG(address: String) async throws {
        let config = LauncherConfig(["URL.AkamaiDownloadURL": address, "Game.Version": "1"])
        await #expect(throws: ServerError.self) { try await languageFiles().plan(from: .english, to: .german, config: config) }
        #expect(server.requests.isEmpty)
    }

    @Test func aVersionThatIsNotOneIsRefused() async throws {
        let config = LauncherConfig(["URL.AkamaiDownloadURL": "http://installer.lotro.com/lotro/", "Game.Version": "../x"])
        await #expect(throws: ServerError.self) { try await languageFiles().plan(from: .english, to: .german, config: config) }
    }

    @Test(arguments: [Data("<html>".utf8), Data("<FileList></FileList>".utf8), Data(repeating: 0x20, count: GameDownloads.longestList + 1)])
    func aListThatCannotBeUsedStopsEverything(reply: Data) async throws {
        for language in [GameLanguage.english, .german] {
            let good = server.files
            server.files["\(language.rawValue)_highres_download_list.xml"] = reply
            await #expect(throws: (any Error).self) { try await plan() }
            server.files = good
        }
    }

    // MARK: Downloading

    @Test func installsWhatWasChecked() async throws {
        let before = try everything(), progress = Mutex<[Int]>([])
        try await languageFiles().install(try await plan()) { done in progress.withLock { $0.append(done) } }
        #expect(content("client_local_DE.dat") == german && content("raw/de/intro_de.bik") == video)
        #expect(try everything().filter { before[$0.key] != nil } == before)
        #expect(progress.withLock { $0.last } == german.count + video.count)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test func aFileThatIsAlreadyThereIsNeverReplaced() async throws {
        let plan = try await plan()
        try folder.write("mine", to: "Game/client_local_DE.dat")
        try await languageFiles().install(plan) { _ in }
        #expect(content("client_local_DE.dat") == Data("mine".utf8))
        #expect(content("raw/de/intro_de.bik") == video)
    }

    /// One bad file keeps all of them out.
    @Test func aWrongChecksumInstallsNothing() async throws {
        let plan = try await plan(), before = try everything()
        server.files["intro_de.bik"] = Data("ein Virus".utf8.prefix(video.count))
        await #expect(throws: ServerError.self) { try await languageFiles().install(plan) { _ in } }
        #expect(try everything() == before)
        // It isn't taken up again either.
        server.files["intro_de.bik"] = video
        try await languageFiles().install(plan) { _ in }
        #expect(content("raw/de/intro_de.bik") == video)
    }

    @Test func aFileThatIsTooLongIsCutOff() async throws {
        let plan = try await plan(), before = try everything()
        server.files["client_local_DE.dat"] = german + Data(repeating: 1, count: 4000)
        await #expect(throws: ServerError.self) { try await languageFiles().install(plan) { _ in } }
        #expect(try everything() == before)
        for file in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            #expect(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize! <= german.count)
        }
    }

    @Test(arguments: [404, 500, 302, 206]) func anErrorInstallsNothing(status: Int) async throws {
        let plan = try await plan(), before = try everything()
        server.status = status
        await #expect(throws: (any Error).self) { try await languageFiles().install(plan) { _ in } }
        #expect(try everything() == before)
    }

    @Test func aBrokenConnectionIsTakenUpAgain() async throws {
        let plan = try await plan()
        server.breaks["client_local_DE.dat"] = (8, 1)
        try await languageFiles().install(plan) { _ in }
        #expect(content("client_local_DE.dat") == german)
        #expect(server.requests(for: "client_local_DE.dat").map { $0.value(forHTTPHeaderField: "Range") } == [nil, "bytes=8-"])
    }

    @Test func aServerThatStartsOverIsFollowed() async throws {
        let plan = try await plan()
        server.ignoresRanges = true
        server.breaks["client_local_DE.dat"] = (8, 1)
        try await languageFiles().install(plan) { _ in }
        #expect(content("client_local_DE.dat") == german)
    }

    @Test func aConnectionThatKeepsBreakingGivesUpAndIsResumedLater() async throws {
        let plan = try await plan(), before = try everything()
        server.breaks["client_local_DE.dat"] = (0, 3)
        await #expect(throws: URLError.self) { try await languageFiles().install(plan) { _ in } }
        #expect(try everything() == before)
        try await languageFiles().install(plan) { _ in }
        #expect(content("client_local_DE.dat") == german)
    }

    @Test func cancellingChangesNothingAndCanBeResumed() async throws {
        let plan = try await plan(), before = try everything()
        let (reached, signal) = AsyncStream.makeStream(of: Void.self)
        server.beforePiece = { name, position in
            guard name == "client_local_DE.dat", position == 12 else { return }
            signal.yield()
            try await Task.sleep(for: .seconds(60))
        }
        let work = Task { try await languageFiles().install(plan) { _ in } }
        for await _ in reached { break }
        // What was sent has to be written first.
        while try size(of: plan.missing[0]) < 12 { try await Task.sleep(for: .milliseconds(1)) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(try everything() == before)

        server.beforePiece = { _, _ in }
        try await languageFiles().install(plan) { _ in }
        #expect(content("client_local_DE.dat") == german)
        #expect(server.requests(for: "client_local_DE.dat").last?.value(forHTTPHeaderField: "Range") == "bytes=12-")
    }

    private func size(of file: GameFile) throws -> Int {
        (try? FileManager.default.attributesOfItem(atPath: staging.appending(path: file.md5).path)[.size] as? Int) ?? 0
    }

    /// Everything may be here already by the time the person cancels.
    @Test func cancellingAtTheEndStillInstallsNothing() async throws {
        let plan = try await plan(), before = try everything(), work = Mutex<Task<Void, any Error>?>(nil)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for (file, content) in zip(plan.missing, [german, video]) { try content.write(to: staging.appending(path: file.md5)) }
        let (ready, signal) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            for await _ in ready { break }
            try await languageFiles().install(plan) { if $0 == plan.downloadSize { work.withLock { $0?.cancel() } } }
        }
        work.withLock { $0 = task }
        signal.yield()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try everything() == before)
    }

    /// A server that never stops sending can't fill the disk.
    @Test func readingStopsAtTheListedSize() async throws {
        let plan = try await plan(), end = german.count, late = Counter(from: 0)
        server.files["client_local_DE.dat"] = german + Data(repeating: 1, count: 4000)
        server.beforePiece = { _, position in
            if position > end { try await Task.sleep(for: .milliseconds(5)) }
            if position > 2000 { late.record(position) }
        }
        await #expect(throws: ServerError.self) { try await languageFiles().install(plan) { _ in } }
        #expect(late.recorded.isEmpty)
    }

    @Test func downloadsAtMostFourAtOnce() async throws {
        let videos = (0..<12).map { index in
            let name = "film\(index).bik", content = Data("Film Nummer \(index)".utf8)
            server.files[name] = content
            return Self.entry(#"raw\de\"# + name, content)
        }
        list(.german, germanEntries + videos)
        server.beforePiece = { _, _ in try await Task.sleep(for: .milliseconds(2)) }
        try await languageFiles().install(try await plan()) { _ in }
        #expect(content("raw/de/film11.bik") != nil)
        #expect((2...4).contains(server.mostAtOnce))
    }

    @Test func aFullDiskStopsItBeforeItStarts() async throws {
        let plan = try await plan(), needed = Int64(plan.downloadSize) + GameDownloads.spareSpace
        let asked = server.requests.count
        await #expect(throws: ServerError.self) { try await languageFiles(freeSpace: needed - 1).install(plan) { _ in } }
        #expect(server.requests.count == asked)
        try await languageFiles(freeSpace: needed).install(plan) { _ in }
        #expect(content("client_local_DE.dat") == german)
    }

    @Test(arguments: [GameProcess.game, .officialLauncher, .patcher]) func nothingIsInstalledWhileTheGameIsInUse(running: GameProcess) async throws {
        let plan = try await plan(), before = try everything()
        await #expect(throws: BackupError.busy) { try await languageFiles(running: running).install(plan) { _ in } }
        #expect(try everything() == before)
        let lock = try backups.lock()
        await #expect(throws: BackupError.busy) { try await languageFiles().install(plan) { _ in } }
        #expect(try everything() == before)
        withExtendedLifetime(lock) {}
    }

    @Test func aLinkOutOfTheGameIsNotFollowed() async throws {
        try folder.write("mine", to: "Elsewhere/film.bik")
        try FileManager.default.createSymbolicLink(at: game.appending(path: "raw/de"), withDestinationURL: folder.url.appending(path: "Elsewhere"))
        await #expect(throws: (any Error).self) { try await languageFiles().install(try await plan()) { _ in } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "Elsewhere").path) == ["film.bik"])
    }

    @Test func unfinishedDownloadsAreDeletedAfterAWeek() throws {
        try folder.write("part", to: "Language Files/abc")
        try languageFiles().expireDownloads(now: .now)
        #expect(FileManager.default.fileExists(atPath: staging.path))
        try languageFiles().expireDownloads(now: .now.addingTimeInterval(8 * 86400))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    // MARK: Removing

    @Test func removesOnlyTheOldLanguagesFiles() async throws {
        let plan = try await plan()
        try await languageFiles().install(plan) { _ in }
        try patchToGerman()
        let before = try everything()
        #expect(try languageFiles().remove(plan) == 2)
        #expect(try everything() == before.filter { !["client_local_English.dat", "raw/en/intro.bik"].contains($0.key) })
        #expect(content("raw/en/logo/one.jpg") != nil)
    }

    @Test func nothingIsRemovedUntilTheNewLanguageIsComplete() async throws {
        let plan = try await plan()
        try patchToGerman()
        #expect(throws: ServerError.self) { try languageFiles().remove(plan) }
        try await languageFiles().install(plan) { _ in }
        try FileManager.default.removeItem(at: game.appending(path: "raw/de/intro_de.bik"))
        #expect(throws: ServerError.self) { try languageFiles().remove(plan) }
        #expect(content("client_local_English.dat") != nil && content("raw/en/intro.bik") != nil)
    }

    /// The patcher reports success even if it ignored the language, so that alone isn't enough.
    @Test func nothingIsRemovedUnlessThePatcherChangedTheLanguage() async throws {
        let plan = try await plan(), files = languageFiles()
        try await files.install(plan) { _ in }
        #expect(!files.isPatched(plan))
        #expect(throws: ServerError.self) { try files.remove(plan) }
        try FileManager.default.removeItem(at: game.appending(path: "corestrings.dll"))
        #expect(!files.isPatched(plan))
        #expect(content("client_local_English.dat") != nil && content("raw/en/intro.bik") != nil)
        try patchToGerman()
        #expect(files.isPatched(plan))
        #expect(try files.remove(plan) == 2)
    }

    /// If both languages had the same file, or the list had none, it would prove nothing.
    @Test func withoutAWayToTellNothingIsRemoved() async throws {
        for mark in [[Self.englishMark], []] {
            list(.german, germanEntries.filter { !$0.contains("corestrings") } + mark)
            #expect(try await !languageFiles().isPatched(plan()))
        }
        try patchToGerman()
        list(.english, englishEntries.filter { !$0.contains("corestrings") } + [Self.germanMark])
        list(.german, germanEntries)
        #expect(try await !languageFiles().isPatched(plan()))
    }

    /// A list that names other files can't have them deleted.
    @Test func aBadListRemovesNothingElse() async throws {
        try folder.write("mine", to: "outside.bik")
        list(.english, englishEntries + [#"raw\en\..\..\..\outside.bik"#, #"..\outside.bik"#, "program.exe", "client_general.dat", #"raw\de\intro_de.bik"#, #"raw\en\logo\one.jpg"#, "client_local_DE.dat"].map { Self.entry($0) })
        list(.german, germanEntries.filter { !$0.contains("program.exe") && !$0.contains("client_general") })
        let plan = try await plan()
        #expect(plan.leftovers == ["client_local_English.dat", "raw/en/intro.bik"])
    }

    /// Files that both languages use stay, however their names are written.
    @Test func sharedFilesStay() async throws {
        list(.german, germanEntries + [Self.entry(#"RAW\EN\Intro.bik"#)])
        #expect(try await plan().leftovers == ["client_local_English.dat"])
    }

    @Test func aLinkIsNotRemovedThrough() async throws {
        let plan = try await plan()
        try await languageFiles().install(plan) { _ in }
        try patchToGerman()
        try folder.write("mine", to: "Elsewhere/intro.bik")
        try FileManager.default.removeItem(at: game.appending(path: "raw/en"))
        try FileManager.default.createSymbolicLink(at: game.appending(path: "raw/en"), withDestinationURL: folder.url.appending(path: "Elsewhere"))
        #expect(try languageFiles().remove(plan) == 1)
        #expect(FileManager.default.fileExists(atPath: folder.url.appending(path: "Elsewhere/intro.bik").path))
    }

    @Test func nothingIsRemovedWhileTheGameIsInUse() async throws {
        let plan = try await plan()
        try await languageFiles().install(plan) { _ in }
        try patchToGerman()
        #expect(throws: BackupError.busy) { try languageFiles(running: .game).remove(plan) }
        #expect(content("client_local_English.dat") != nil)
    }

    @Test func goingBackDownloadsOnlyWhatIsMissing() async throws {
        let english = Data("English text".utf8), film = Data("a film".utf8)
        (server.files["client_local_English.dat"], server.files["intro.bik"]) = (english, film)
        list(.english, [Self.program, Self.shared, Self.entry("client_local_English.dat", english), Self.entry(#"raw\en\intro.bik"#, film)])
        let there = try await plan()
        try await languageFiles().install(there) { _ in }
        try patchToGerman()
        try languageFiles().remove(there)
        let back = try await languageFiles().plan(from: .german, to: .english, config: config)
        #expect(back.missing.map(\.path) == ["client_local_English.dat", "raw/en/intro.bik"])
        try await languageFiles().install(back) { _ in }
        #expect(content("client_local_English.dat") == english)
        #expect(back.leftovers == ["client_local_DE.dat", "raw/de/intro_de.bik"])
    }

    @Test func tellsWhichLanguagesAreInstalled() throws {
        #expect(GameLanguage.installed(in: game) == [.english])
        try folder.write("x", to: "Game/client_local_FR.dat")
        #expect(GameLanguage.installed(in: game) == [.english, .french])
    }
}

@Suite struct SavedPreferencesTests {
    @Test func aCopyIsMadeAndTheOriginalStays() throws {
        let folder = try TemporaryFolder(), original = try folder.write("LastLocale=en", to: "Documents/UserPreferences.ini"), copies = folder.url.appending(path: "Copies")
        try saveCopy(ofPreferences: original, before: .german, in: copies, now: .now)
        try saveCopy(ofPreferences: original, before: .german, in: copies, now: .now.addingTimeInterval(1))
        let names = try FileManager.default.contentsOfDirectory(atPath: copies.path)
        #expect(names.count == 2 && names.allSatisfy { $0.hasPrefix("UserPreferences before German ") && $0.hasSuffix(".ini") })
        #expect(try String(contentsOf: copies.appending(path: names[0]), encoding: .utf8) == "LastLocale=en")
        #expect(try String(contentsOf: original, encoding: .utf8) == "LastLocale=en")
    }

    @Test func aGameThatWasNeverPlayedHasNothingToCopy() throws {
        let folder = try TemporaryFolder()
        try saveCopy(ofPreferences: folder.url.appending(path: "none.ini"), before: .german, in: folder.url.appending(path: "Copies"), now: .now)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "Copies").path))
    }

    /// A copy that can't be made has to stop the launch, so it mustn't pass quietly.
    @Test func aFailureIsReported() throws {
        let folder = try TemporaryFolder(), original = try folder.write("x", to: "a.ini"), blocked = try folder.write("a file, not a folder", to: "Copies")
        #expect(throws: (any Error).self) { try saveCopy(ofPreferences: original, before: .german, in: blocked, now: .now) }
    }
}
