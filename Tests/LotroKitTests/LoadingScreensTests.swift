import Foundation
import Testing
@testable import LotroKit

@Suite struct LoadingScreensTests {
    let folder: TemporaryFolder
    let backups: BackupStore
    var game: URL { folder.url.appending(path: "Game") }
    let list = URL(string: "http://akamai.lotro.com/list.xml")!

    init() throws {
        folder = try TemporaryFolder()
        backups = BackupStore(gameFolder: folder.url.appending(path: "Game"), storage: folder.url.appending(path: "Backups"))
        try folder.write("old", to: "Game/raw/en/logo/one.jpg")
    }

    func entry(_ name: String, _ address: String = "http://live.lotro.com/one.jpg") -> String {
        "<File><FileName>\(name)</FileName><DownloadUrl>\(address)</DownloadUrl></File>"
    }

    /// Answers like SSG's server: each image is its version, which is also its tag.
    func server(_ entries: [String], version: String = "\u{FF}\u{D8}1", failing: Bool = false) -> FakeHTTP {
        let xml = "<FileList>\(entries.joined())</FileList>", image = Data([0xFF, 0xD8]) + Data(version.utf8), tag = "\"\(version.count)-\(version.last!)\""
        return FakeHTTP(headers: { _ in ["Etag": tag] }) { request in
            if request.url!.path == "/list.xml" { return (200, Data(xml.utf8)) }
            if failing { return (500, image) }
            return request.value(forHTTPHeaderField: "If-None-Match") == tag ? (304, Data()) : (200, image)
        }
    }

    func screens(_ http: FakeHTTP) -> LoadingScreens {
        LoadingScreens(http: http, gameFolder: game, backups: backups, records: folder.url.appending(path: "screens.json"))
    }

    func installed(_ path: String = "raw/en/logo/one.jpg") -> Data? { try? Data(contentsOf: game.appending(path: path)) }

    let one = #"raw\en\logo\one.jpg"#

    @Test func fetchesNewImagesOverHTTPS() async throws {
        let http = server([entry(one), entry(#"raw\en\logo\two.jpg"#)])
        #expect(try await screens(http).refresh(list: list, language: .english) == 2)
        #expect(installed()?.prefix(2) == Data([0xFF, 0xD8]))
        #expect(installed("raw/en/logo/two.jpg") == installed())
        #expect(http.requests.allSatisfy { $0.url?.scheme == "https" })
    }

    @Test func unchangedImagesAreNotDownloadedAgain() async throws {
        let http = server([entry(one)])
        _ = try await screens(http).refresh(list: list, language: .english)
        #expect(http.requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(try await screens(http).refresh(list: list, language: .english) == 0)
        #expect(http.requests.last?.value(forHTTPHeaderField: "If-None-Match") != nil)
        #expect(try await screens(server([entry(one)], version: "22")).refresh(list: list, language: .english) == 1)
    }

    /// Restoring a backup brings back older images.
    @Test func anImageChangedHereIsFetchedAgain() async throws {
        let http = server([entry(one)])
        _ = try await screens(http).refresh(list: list, language: .english)
        try folder.write("restored", to: "Game/raw/en/logo/one.jpg")
        #expect(try await screens(http).refresh(list: list, language: .english) == 1)
        #expect(installed()?.first == 0xFF)
    }

    @Test(arguments: [
        #"raw\de\logo\one.jpg"#, #"raw\en\..\..\lotroclient.jpg"#, #"..\raw\en\one.jpg"#, #"raw\en\logo\one.exe"#, #"C:\raw\en\one.jpg"#, "/raw/en/one.jpg", #"raw\en\"#,
    ])
    func otherFilesAreIgnored(name: String) async throws {
        let http = server([entry(name)])
        #expect(try await screens(http).refresh(list: list, language: .english) == 0)
        #expect(http.requests.count == 1)
    }

    @Test func eachLanguageHasItsOwn() async throws {
        let http = server([entry(one), entry(#"raw\de\logo\one_de.jpg"#)])
        #expect(try await screens(http).refresh(list: list, language: .german) == 1)
        #expect(installed("raw/de/logo/one_de.jpg")?.first == 0xFF)
        #expect(installed() == Data("old".utf8))
    }

    @Test func imagesComeOnlyFromSSG() async throws {
        let http = server([entry(one, "http://example.com/one.jpg")])
        #expect(try await screens(http).refresh(list: list, language: .english) == 0)
        #expect(http.requests.count == 1)
    }

    @Test func aFailedDownloadKeepsTheOldImage() async throws {
        #expect(try await screens(server([entry(one)], failing: true)).refresh(list: list, language: .english) == 0)
        #expect(installed() == Data("old".utf8))
    }

    @Test func aReplyThatIsNotAnImageIsIgnored() async throws {
        let entries = "<FileList>\(entry(one))</FileList>"
        let http = FakeHTTP { $0.url!.path == "/list.xml" ? (200, Data(entries.utf8)) : (200, Data("<html>".utf8)) }
        #expect(try await screens(http).refresh(list: list, language: .english) == 0)
        #expect(installed() == Data("old".utf8))
    }

    @Test func nothingIsWrittenDuringAnUpdate() async throws {
        let lock = try backups.lock()
        await #expect(throws: BackupError.busy) { try await screens(server([entry(one)])).refresh(list: list, language: .english) }
        #expect(installed() == Data("old".utf8))
        withExtendedLifetime(lock) {}
    }

    @Test func aLinkOutOfTheGameIsNotFollowed() async throws {
        try folder.write("mine", to: "Elsewhere/one.jpg")
        try FileManager.default.createSymbolicLink(at: game.appending(path: "raw/en/link"), withDestinationURL: folder.url.appending(path: "Elsewhere"))
        #expect(try await screens(server([entry(#"raw\en\link\one.jpg"#), entry(#"raw\en\link\new.jpg"#)])).refresh(list: list, language: .english) == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "Elsewhere/new.jpg").path))
        #expect(try String(contentsOf: folder.url.appending(path: "Elsewhere/one.jpg"), encoding: .utf8) == "mine")
    }
}
