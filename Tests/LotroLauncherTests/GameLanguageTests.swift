import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// Changing the game's language, with the downloading itself scripted.
@MainActor @Suite struct GameLanguageTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }
    var settings: LauncherSettings { tests.settings }

    /// Opens in English and changes to German.
    func changed(keepsOld: Bool = false, prepare: () -> Void = {}) async throws -> LauncherModel {
        let model = await tests.opened()
        prepare()
        try await model.changeLanguage(#require(await model.planLanguage(.german)), keepsOld: keepsOld)
        return model
    }

    @Test func staysEnglishUnlessChanged() async {
        let model = await tests.opened()
        #expect(settings.gameLanguage == .english && model.chosenLanguage == .english && model.canChangeLanguage)
        #expect(!outside.events.contains { $0.hasPrefix("install") || $0.hasPrefix("save preferences") })
    }

    @Test func changesInTheRightOrder() async throws {
        let model = try await changed()
        #expect(model.phase == .ready && settings.gameLanguage == .german && model.chosenLanguage == .german)
        let steps = outside.events.filter { ["install", "update", "remove"].contains($0.split(separator: " ")[0]) }
        #expect(steps == ["update p:1", "install german", "update p:1 german", "remove english"])
        #expect(LauncherSettings(store: .standard).gameLanguage == .english, "The person's own settings aren't touched by tests")
    }

    @Test func theOldLanguageStaysWhenAsked() async throws {
        _ = try await changed(keepsOld: true)
        #expect(settings.gameLanguage == .german && outside.installed == [.english, .german])
        #expect(!outside.events.contains("remove english"))
    }

    @Test func whatTheLauncherShowsFollows() async throws {
        let model = try await changed()
        await model.loadingNews?.value
        await model.refreshingScreens?.value
        #expect(model.links.banner?.absoluteString == "http://live.lotro.com/de.png" && model.links.account?.absoluteString == "https://my.example/?l=de")
        #expect(outside.events.contains("news german") && outside.events.contains("screens german"))
        await model.open()
        #expect(outside.events.last { $0.hasPrefix("update") } == "update p:1 german")
        #expect(model.links.banner?.absoluteString == "http://live.lotro.com/de.png")
    }

    @Test func showsTheDownload() async throws {
        let model = await tests.opened()
        let plan = try #require(await model.planLanguage(.german))
        let seen = await tests.phases(of: model) { await model.changeLanguage(plan, keepsOld: false) }
        #expect(seen.contains(.downloadingLanguage(.german, done: 5, total: 0)))
    }

    @Test func aFailedDownloadLeavesEverythingAsItWas() async throws {
        let model = try await changed { outside.languageError = ServerError(reason: "broken") }
        #expect(model.phase == .languageFailed(.german, "broken") && settings.gameLanguage == .english)
        #expect(!outside.events.contains("update p:1 german") && !outside.events.contains("remove english"))
        await model.cancelLanguage()
        #expect(model.phase == .ready && model.chosenLanguage == .english)
    }

    @Test func aFailedDownloadCanBeTriedAgain() async throws {
        let model = try await changed { outside.languageError = URLError(.networkConnectionLost) }
        outside.languageError = nil
        await model.retry()
        #expect(model.phase == .ready && settings.gameLanguage == .german)
        #expect(outside.count("install german") == 2 && outside.count("remove english") == 1)
    }

    /// Without its files, the patcher must not be asked for the new language.
    @Test func checkingAfterAFailedDownloadChecksTheOldLanguage() async throws {
        let model = try await changed { outside.languageError = ServerError(reason: "broken") }
        await model.checkForUpdates()
        #expect(outside.events.last { $0.hasPrefix("update") } == "update p:1")
        #expect(model.phase == .ready && settings.gameLanguage == .english && model.chosenLanguage == .english)
        #expect(!outside.events.contains("remove english"))
        outside.languageError = ServerError(reason: "broken")
        try await model.changeLanguage(#require(await model.planLanguage(.german)), keepsOld: false)
        await model.repair()
        #expect(outside.count("repair") == 1 && settings.gameLanguage == .english)
    }

    @Test func cancellingKeepsTheOldLanguage() async throws {
        outside.duringLanguage = { try await Task.sleep(for: .seconds(60)) }
        let model = await tests.opened(), plan = try #require(await model.planLanguage(.german))
        let work = Task { await model.changeLanguage(plan, keepsOld: false) }
        while model.phase != .downloadingLanguage(.german, done: 5, total: 0) { await Task.yield() }
        #expect(!model.canChangeLanguage && !model.phase.isSettled && !model.phase.usesGameFiles)
        await model.cancelLanguage()
        await work.value
        #expect(model.phase == .ready && settings.gameLanguage == .english && model.chosenLanguage == .english)
        #expect(!outside.events.contains("update p:1 german") && !outside.events.contains("remove english"))
    }

    /// The patcher says that all is well even when it ignored the language.
    @Test func anUnprovenUpdateChangesNothingAndChecksTheOldLanguageAgain() async throws {
        let model = try await changed { outside.patcherKnowsLanguage = false }
        guard case .languageFailed(.german, _) = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(settings.gameLanguage == .english && outside.installed == [.english, .german])
        await model.cancelLanguage()
        #expect(outside.events.last { $0.hasPrefix("update") } == "update p:1")
        #expect(model.phase == .ready && settings.gameLanguage == .english && model.canChangeLanguage)
        #expect(!outside.events.contains("remove english"))
    }

    @Test func anUnprovenUpdateCanBeTriedAgain() async throws {
        let model = try await changed { outside.patcherKnowsLanguage = false }
        outside.patcherKnowsLanguage = true
        await model.retry()
        #expect(model.phase == .ready && settings.gameLanguage == .german && outside.installed.contains(.german) && !outside.installed.contains(.english))
    }

    @Test func aFailedUpdateKeepsBothUntilItWorks() async throws {
        let model = try await changed { outside.results = [.failed("broken"), .updated] }
        #expect(model.phase == .updateFailed("broken") && settings.gameLanguage == .english && !model.canChangeLanguage)
        #expect(outside.installed == [.english, .german])
        await model.retry()
        #expect(model.phase == .ready && settings.gameLanguage == .german && outside.installed == [.german])
        #expect(outside.count("update p:1 german") == 2 && outside.count("install german") == 1)
    }

    @Test func aSilentPatchServerKeepsBothUntilItAnswers() async throws {
        let model = try await changed { outside.results = [.offline, .updated] }
        #expect(model.phase == .patchServerSilent && settings.gameLanguage == .english)
        #expect(!outside.events.contains("remove english"))
        await model.retry()
        #expect(model.phase == .ready && settings.gameLanguage == .german && outside.installed == [.german])
    }

    @Test func restoringTheBackupGivesUpTheChange() async throws {
        let model = try await changed {
            outside.results = [.failed("broken"), .upToDate]
            outside.backup.kept = .init(folder: "f", inode: 1, date: .distantPast)
        }
        await model.restoreBackup()
        #expect(model.phase == .updateAvailable && model.chosenLanguage == .english)
        await model.acceptUpdate()
        #expect(outside.events.last { $0.hasPrefix("update") } == "update p:1" && settings.gameLanguage == .english)
        #expect(!outside.events.contains("remove english"))
    }

    /// The backup may be from before the language was added.
    @Test func aRestoredGameIsInALanguageThatItHas() async throws {
        let model = try await changed { outside.backup.kept = .init(folder: "f", inode: 1, date: .distantPast) }
        #expect(settings.gameLanguage == .german)
        outside.installed = [.english]
        await model.restoreBackup()
        #expect(settings.gameLanguage == .english && model.links.account?.absoluteString == "https://my.example/?l=en")
    }

    @Test func aGameInstalledInGermanIsPlayedInGerman() async {
        outside.installed = [.german]
        let model = await tests.opened()
        #expect(model.phase == .ready && settings.gameLanguage == .german)
        #expect(outside.events.contains("update p:1 german"))
    }

    @Test func aGameWithoutAnyLanguageKeepsTheSetting() async {
        outside.installed = []
        _ = await tests.opened()
        #expect(settings.gameLanguage == .english)
    }

    @Test func itCannotBeChangedWhileTheGameIsNotInOrder() async throws {
        outside.results = [.failed("broken")]
        let model = await tests.opened()
        let plan = try await model.planLanguage(.german)
        #expect(!model.canChangeLanguage && plan == nil)
        outside.patchingIsOff = true
        let other = await tests.opened()
        #expect(other.phase == .ready && !other.canChangeLanguage)
    }

    @Test func askingBeforeUpdatesPreviewsTheNewLanguage() async throws {
        settings.askBeforeUpdating = true
        let model = try await changed()
        await model.checkForUpdates()
        #expect(outside.events.last { $0.hasPrefix("preview") } == "preview german")
        #expect(model.phase == .ready)
    }

    // MARK: Playing

    @Test func theFirstLaunchInALanguageCopiesTheSettingsOnce() async throws {
        settings.keepOpen = true
        let model = try await changed()
        await model.play()
        await model.play()
        #expect(outside.count("save preferences before german") == 1)
        let copy = try #require(outside.events.firstIndex(of: "save preferences before german")), start = try #require(outside.events.firstIndex(of: "start"))
        #expect(copy < start)
        #expect(outside.requests.map(\.language) == [.german, .german])
    }

    @Test func withoutACopyTheGameDoesNotStart() async throws {
        let model = try await changed { outside.preferencesFail = true }
        await model.play()
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(!outside.events.contains("start"))
        // It's tried again, not skipped.
        outside.preferencesFail = false
        await model.retry()
        await model.play()
        #expect(outside.count("save preferences before german") == 2 && outside.events.contains("start"))
    }

    // MARK: What it says

    @Test func theDownloadIsCounted() {
        #expect(LanguageProgressView(language: .german, done: 1_200_000_000, total: 4_616_670_872).detail == "\(bytes: 1_200_000_000) of \(bytes: 4_616_670_872). If you cancel, you can go on later.")
        #expect(LanguageProgressView(language: .german, done: 5, total: 5).detail == "Checking the files")
    }

    @Test func theQuestionNamesTheLanguagesAndKeepsNothingByDefault() throws {
        let file = try #require(GameFile(listed: "client_local_DE.dat", from: #"\client_local_DE.dat"#, size: 4_600_000_000, md5: String(repeating: "0", count: 32),
                                         base: URL(string: "http://installer.lotro.com/")!, language: .german))
        let question = languageQuestion(LanguagePlan(from: .english, to: .german, files: [file], missing: [file], leftovers: [], mark: nil))
        #expect(question.messageText == Message("Download German (\(bytes: 4_600_000_000))?").shown)
        #expect(question.suppressionButton?.title == "Keep English too" && question.suppressionButton?.state == .off)
    }
}
