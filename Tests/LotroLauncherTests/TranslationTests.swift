import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

private let project = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardizedFileURL
private let languages = ["de", "fr"]

private func table(_ name: String, _ language: String) throws -> [String: String] {
    try #require(NSDictionary(contentsOf: project.appending(path: "Resources/\(language).lproj/\(name).strings")) as? [String: String])
}

@Suite struct TranslationTests {
    @Test(arguments: languages) func nothingIsMissing(language: String) throws {
        let written = try Literal.all().filter(\.isText).map(\.key), there = try table("Localizable", language)
        #expect(Set(written).subtracting(there.keys).sorted() == [], "In the code, but not in the table. If nobody sees it, say so in `Literal`.")
        #expect(Set(there.keys).subtracting(written).sorted() == [], "In the table, but not in the code")
    }

    /// The same key twice would be a mistake that `NSDictionary` hides.
    @Test(arguments: languages) func nothingIsThereTwice(language: String) throws {
        for name in ["Localizable", "InfoPlist"] {
            let text = try String(contentsOf: project.appending(path: "Resources/\(language).lproj/\(name).strings"), encoding: .utf8)
            #expect(try text.matches(of: /(?m)^".*?" = "/).count == table(name, language).count)
        }
    }

    @Test(arguments: languages) func theValuesFit(language: String) throws {
        for (key, text) in try table("Localizable", language) {
            #expect(!text.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines) == text, "\(key)")
            // Without numbers, the values stand in the same order. With them, each is there exactly once.
            let wanted = key.components(separatedBy: "%@").count - 1
            let plain = text.components(separatedBy: "%@").count - 1, numbered = text.matches(of: /%(\d)\$@/).compactMap { Int($0.1) }.sorted()
            #expect(numbered.isEmpty ? plain == wanted : plain == 0 && numbered == Array(1...wanted), "\(key)")
            #expect(text.count { $0 == "%" } == wanted, "\(key)")
            #expect(key.hasSuffix("…") == text.hasSuffix("…") && key.hasSuffix(".") == text.hasSuffix("."), "\(key)")
        }
    }

    /// Straight quotes, and plain spaces that a line could break at, don't belong in either language.
    @Test(arguments: languages) func theTypographyIsRight(language: String) throws {
        for name in ["Localizable", "InfoPlist"] {
            for text in try table(name, language).values {
                #expect(!text.contains("'") && !text.contains("\"") && !text.contains("..."), "\(text)")
                let isRight = language == "de" ? !text.contains(/[^\u{A0}]…/) : !text.contains(/[^\u{A0}][:;?!»]|«[^\u{A0}]|[\s\u{A0}]…/)
                #expect(isRight, "\(text)")
            }
        }
    }

    @Test(arguments: languages) func macOSCanSayWhyItAsks(language: String) throws {
        let script = try String(contentsOf: project.appending(path: "scripts/build-app.sh"), encoding: .utf8)
        let reasons = script.matches(of: /<key>(NS\w+(?:UsageDescription|Copyright))</).map { String($0.1) }
        #expect(try reasons.count == 4 && Set(table("InfoPlist", language).keys) == Set(reasons))
    }

    /// The log is for whoever looks into a problem, so it's the same everywhere.
    @MainActor @Test(arguments: languages) func theActivityLogStaysEnglish(language: String) async throws {
        func log(in folderWithText: String) async throws -> (lines: [String], phases: [LauncherModel.Phase]) {
            let folder = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let tests = LauncherModelTests(), outside = tests.outside
            outside.activity = ActivityLog(folder: folder)
            // The usual ones are so short that hiding them takes letters out of other words.
            (outside.saved, outside.ticket) = (Credentials(username: "Ringbearer", password: "SpeakFriend"), "TICKET-1")
            outside.subscriptions = [Subscription(id: "SUB-1", title: "Second Breakfast")]
            var seen: [LauncherModel.Phase] = []
            func run() async throws {
                outside.results = [.failed("LOTRO's patcher couldn't be run."), .upToDate]
                let model = await tests.opened()
                seen.append(model.phase)
                await model.retry()
                outside.languageError = ServerError(reason: "SSG's list of files for \(GameLanguage.german) couldn't be read.")
                try await model.changeLanguage(#require(await model.planLanguage(.german)), keepsOld: false)
                seen.append(model.phase)
                await model.cancelLanguage()
                outside.available = []
                await model.play()
                seen.append(model.phase)
                await model.telling?.value
                outside.available = ["Sting", "Peregrin [RP]", "Grond [EU]"]
                outside.clock += 600
                await model.refreshWorlds(ifOlderThan: 0)
                await model.telling?.value
                outside.serverProblem = CocoaError(.fileReadNoSuchFile)
                await model.open()
            }
            let bundle = try #require(Bundle(url: project.appending(path: folderWithText)))
            try await Message.$bundle.withValue(bundle) { try await run() }
            let text = try String(contentsOf: folder.appending(path: "activity.log"), encoding: .utf8)
            return (text.split(separator: "\n").map { $0.components(separatedBy: "  ").dropFirst().joined(separator: "  ") }, seen)
        }
        let english = try await log(in: "Sources"), other = try await log(in: "Resources/\(language).lproj")
        #expect(other.lines == english.lines)
        for line in ["The update failed: LOTRO's patcher couldn't be run.", "German wasn't added: SSG's list of files for German couldn't be read.", "Problem: Sting isn't available right now.",
                     "Notification sent: Sting is back", "The server information couldn't be loaded: NSCocoaErrorDomain 260"] {
            #expect(english.lines.contains(line), "\(line)")
        }
        // It really was in the other language.
        #expect(zip(english.phases, other.phases).allSatisfy { $0 != $1 && $0.logLine == $1.logLine })
    }

    /// Runs only inside the finished app, through `scripts/test-in-app.sh`. This is what shows that the translations are found there.
    @MainActor @Test(.enabled(if: Bundle.main.bundleIdentifier?.hasSuffix(".tests") == true)) func theFinishedAppSpeaksTheLanguage() throws {
        let language = try #require(Bundle.main.preferredLocalizations.first)
        #expect(Set(Bundle.main.localizations) == ["en", "de", "fr"])
        guard language != "en" else {
            #expect(Message("Cancel").shown == "Cancel")
            return
        }
        for (key, text) in try table("Localizable", language) { #expect(Bundle.main.localizedString(forKey: key, value: nil, table: nil) == text) }
        for (key, text) in try table("InfoPlist", language) { #expect(Bundle.main.object(forInfoDictionaryKey: key) as? String == text) }
        // One from each module, and one from macOS.
        #expect(GameLanguage.allCases.allSatisfy { Message("\($0)").shown != $0.name })
        #expect(try LauncherModel.message(for: LoginError.unreachable).shown == table("Localizable", language)["The sign-in server couldn't be reached."])
        #expect(Message(errno: ENOSPC).shown != Message(errno: ENOSPC).english)
    }
}

/// A piece of text in the launcher's code, as the key it would have in the table.
private struct Literal {
    let key: String
    /// The functions and properties it stands in, from the outside in.
    let place: [String]

    /// What nobody sees, apart from whoever reads the log or the report.
    private static let unseenPlaces: Set = ["note", "ended", "logLine", "saveDiagnosticReport", "beginActivity", "awake", "describeDataFile", "report", "kind", "versions"]
    /// Names that are looked up or compared, not shown.
    private static let lookups: Set = ["text", "all", "appending", "contains", "hasPrefix", "hasSuffix", "isWaiting", "setValue", "firstIndex"]
    private static let unseen: Set = [
        "Applying", "Bullroarer", "Deutsch", "LOTRO Launcher Report", "LOTRO Launcher password", "Patcher Runs", "All patching complete.", "File patching complete",
        "%@ %@.log", "UserPreferences before %@ %@.ini", "bytes %@-%@/%@", "yyyy-MM-dd HH.mm.ss.SSS", "EEE, dd MMM yyyy HH:mm:ss Z",
    ]

    var isText: Bool {
        guard key.contains(/[A-Za-z]{2}/), !key.contains("<?xml"), !Self.unseen.contains(key),
              !place.contains(where: Self.unseenPlaces.contains), !Self.lookups.contains(place.last ?? "") else { return false }
        return key.contains(" ") || key.contains("…") || key.contains(/^(\d\d-|[A-Z])[a-z]+\.?$/)
    }

    static func all() throws -> [Literal] {
        try ["LotroKit", "LotroLauncher"].flatMap { module in
            let folder = project.appending(path: "Sources/\(module)")
            return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }.flatMap {
                var reader = Reader(text: Array(try String(contentsOf: folder.appending(path: $0), encoding: .utf8)))
                reader.readCode(until: nil)
                return reader.found
            }
        }
    }

    /// Knows just enough Swift to find the text in it.
    private struct Reader {
        let text: [Character]
        var found: [Literal] = []
        private var at = 0, places: [String] = [], word = "", declared = ""

        init(text: [Character]) { self.text = text }

        private func isNext(_ expected: String) -> Bool { text[at...].starts(with: expected) }

        mutating func readCode(until end: Character?) {
            while at < text.count, text[at] != end {
                if isNext("//") {
                    at = text[at...].firstIndex(of: "\n") ?? text.count
                } else if text[at] == "\"" || isNext("#\"") {
                    readText()
                } else if let close = ["(": ")", "{": "}", "[": "]"][text[at]] as Character? {
                    places.append(text[at] == "{" ? declared : word)
                    declared = text[at] == "{" ? "" : declared
                    at += 1
                    readCode(until: close)
                    at += 1
                    places.removeLast()
                } else if text[at].isLetter {
                    let next = String(text[at...].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                    if ["func", "var", "let"].contains(word) { declared = next }
                    word = next
                    at += next.count
                } else {
                    at += 1
                }
            }
        }

        private mutating func readText() {
            let isRaw = text[at] == "#"
            if isRaw { at += 1 }
            let quotes = isNext("\"\"\"") ? "\"\"\"" : "\"", end = quotes + (isRaw ? "#" : "")
            at += quotes.count
            var key = ""
            while !isNext(end) {
                if !isRaw, isNext("\\(") {
                    at += 2
                    readCode(until: ")")
                    key += "%@"
                } else if !isRaw, text[at] == "\\" {
                    key.append(text[at + 1])
                    at += 1
                } else {
                    key.append(text[at])
                }
                at += 1
            }
            at += end.count
            found.append(Literal(key: key, place: places))
        }
    }
}
