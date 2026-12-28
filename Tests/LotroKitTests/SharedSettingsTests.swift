import Foundation
import Testing
@testable import LotroKit

/// The settings that both versions of the game write, in a made-up Documents folder.
@Suite struct SharedSettingsTests {
    struct Crash: Error {}

    let folder: TemporaryFolder
    var documents: URL { folder.url.appending(path: "Documents/The Lord of the Rings Online") }
    var storage: URL { folder.url.appending(path: "Launcher") }
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        folder = try TemporaryFolder()
        try write("normal", "keys")
        try folder.write("mine", to: "Documents/The Lord of the Rings Online/Plugins/one.lua")
    }

    func write(_ preferences: String, _ keys: String) throws {
        try folder.write(preferences, to: "Documents/The Lord of the Rings Online/UserPreferences.ini")
        try folder.write(keys, to: "Documents/The Lord of the Rings Online/lotro.keymap")
    }

    func settings(_ running: GameProcess = .none, willTake: @escaping @Sendable (SharedSettings.Step) throws -> Void = { _ in }) -> SharedSettings {
        var settings = SharedSettings(folder: documents, storage: storage, processes: FakeProcesses([running]))
        settings.willTake = willTake
        return settings
    }

    func text(_ name: String) -> String? { try? String(contentsOf: documents.appending(path: name), encoding: .utf8) }
    var now: [String?] { ["UserPreferences.ini", "lotro.keymap"].map(text) }
    /// Every saved copy, by its path in `Saved Game Settings`.
    func saved() throws -> [String: String] {
        let kept = storage.appending(path: "Saved Game Settings")
        return try FileManager.default.subpathsOfDirectory(atPath: kept.path).reduce(into: [:]) { $0[$1.split(separator: "/").suffix(2).joined(separator: "/")] = try? String(contentsOf: kept.appending(path: $1), encoding: .utf8) }
    }

    @Test func theNormalSettingsComeBackAndBothAreKept() throws {
        try settings().begin(now: start)
        #expect(settings().isOpen && now == ["normal", "keys"])
        try write("test server", "keys")
        try settings().end()
        #expect(!settings().isOpen && now == ["normal", "keys"] && text("Plugins/one.lua") == "mine")
        let saved = try saved()
        #expect(saved["Normal/UserPreferences.ini"] == "normal" && saved["Normal/lotro.keymap"] == "keys" && saved["Bullroarer/UserPreferences.ini"] == "test server" && saved["Bullroarer/lotro.keymap"] == nil)
        try settings().end()
        #expect(now == ["normal", "keys"], "A second time does nothing")
    }

    /// What the normal game changes between two sessions is what comes back after the second.
    @Test func changesByTheNormalGameStay() throws {
        for round in 1...3 {
            try settings().begin(now: start + TimeInterval(round))
            try write("test server", "test keys")
            try settings().end()
            try write("normal \(round)", "keys \(round)")
            try settings().end()
            #expect(now == ["normal \(round)", "keys \(round)"])
        }
    }

    /// The copy in the session is the normal one. What's in Documents by then isn't.
    @Test func aSessionThatNeverEndedIsNotTakenForTheNormalSettings() throws {
        try settings().begin(now: start)
        try write("test server", "test keys")
        try settings().begin(now: start + 60)
        #expect(now == ["normal", "keys"])
        try write("test server again", "keys")
        try settings().end()
        #expect(now == ["normal", "keys"])
    }

    @Test func filesThatWereNotThereAreTakenAwayButKept() throws {
        try FileManager.default.removeItem(at: documents)
        try settings().begin(now: start)
        try write("test server", "test keys")
        try settings().end()
        #expect(now == [nil, nil])
        #expect(try saved()["Bullroarer/lotro.keymap"] == "test keys")
    }

    @Test func aFileThatBullroarerDeletedComesBack() throws {
        try settings().begin(now: start)
        try FileManager.default.removeItem(at: documents)
        try settings().end()
        #expect(now == ["normal", "keys"])
    }

    @Test func aLinkStaysALink() throws {
        let file = documents.appending(path: "UserPreferences.ini"), target = folder.url.appending(path: "Elsewhere/prefs.ini")
        try folder.write("normal", to: "Elsewhere/prefs.ini")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        try settings().begin(now: start)
        try Data("test server".utf8).write(to: target)
        try settings().end()
        #expect(try String(contentsOf: target, encoding: .utf8) == "normal")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
    }

    /// The game writes its settings when it ends.
    @Test func nothingIsPutBackWhileAGameRuns() throws {
        try settings().begin(now: start)
        try write("test server", "keys")
        #expect(throws: BackupError.busy) { try settings(.game).end() }
        #expect(settings().isOpen && now == ["test server", "keys"])
    }

    @Test func settingsThatCannotBeReadStopTheStart() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: documents.appending(path: "UserPreferences.ini").path)
        #expect(throws: (any Error).self) { try settings().begin(now: start) }
        #expect(!settings().isOpen)
    }

    @Test func onlyTheLastSessionsAreKept() throws {
        try folder.write("other", to: "Launcher/Saved Game Settings/UserPreferences before German.ini")
        for round in 0..<13 {
            try settings().begin(now: start + TimeInterval(round))
            try settings().end()
        }
        let kept = try FileManager.default.contentsOfDirectory(atPath: storage.appending(path: "Saved Game Settings").path)
        #expect(kept.count == SharedSettings.sessionsKept + 1 && kept.contains("UserPreferences before German.ini"))
    }

    /// Stops before every change to the disk, then starts again. The normal settings are always either in place or waiting.
    @Test func aCrashAtAnyStepLosesNothing() throws {
        for crash in 1... {
            try? FileManager.default.removeItem(at: storage)
            try write("normal", "keys")
            let counter = Counter(from: 1), crashing = settings { _ in if counter.next() >= crash { throw Crash() } }
            var hasStarted = false
            do {
                try crashing.begin(now: start)
                hasStarted = true
                try write("test server", "test keys")
                try crashing.end()
            } catch {}
            let isDone = counter.next() <= crash
            #expect(hasStarted || now == ["normal", "keys"], "crash \(crash)")
            // The next launch.
            try settings().end()
            #expect(now == ["normal", "keys"] && !settings().isOpen, "crash \(crash)")
            if hasStarted { #expect(try saved()["Bullroarer/UserPreferences.ini"] == "test server", "crash \(crash)") }
            if isDone { return }
        }
    }
}
