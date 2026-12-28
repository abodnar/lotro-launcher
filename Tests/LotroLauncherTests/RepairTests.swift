import AppKit
import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// Checking and repairing the data files, with the reading and downloading themselves scripted.
@MainActor @Suite struct RepairTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }

    nonisolated static func plan(_ names: [String]) -> RepairPlan {
        RepairPlan(files: names.compactMap { GameFile(data: $0, from: #"\"# + $0, size: 100, md5: String(repeating: "0", count: 32), base: URL(string: "http://installer.lotro.com/")!) })
    }
    static let mesh = "client_mesh.dat", damaged = GameDataReport(damaged: [mesh]), missing = GameDataReport(missing: [mesh])
    static let broken = LauncherModel.Phase.filesBroken(FileDamage(damaged: [mesh], downloadSize: 100)), gone = LauncherModel.Phase.filesBroken(FileDamage(missing: [mesh], downloadSize: 100))

    /// Starts work that's then stuck until the model is told to cancel.
    func hanging(_ model: LauncherModel, until phase: LauncherModel.Phase, _ work: @escaping @MainActor () async -> Void) async {
        outside.duringFiles = { try await Task.sleep(for: .seconds(60)) }
        let task = Task { await work() }
        while model.phase != phase { await Task.yield() }
        model.cancelFiles()
        await task.value
        outside.duringFiles = {}
    }

    // MARK: Checking

    @Test func aHealthyGameIsSaidToBeInOrderAndNothingIsChanged() async {
        let model = await tests.opened()
        await model.warming?.value
        await model.refreshingScreens?.value
        let before = outside.events
        #expect(model.canCheckFiles)
        let seen = await tests.phases(of: model) { await model.checkFiles() }
        #expect(seen.contains(.checkingFiles(done: 5, total: 10, isAfterRepair: false)))
        #expect(model.phase == .filesInOrder && outside.events.dropFirst(before.count) == ["check all"])
        await model.leaveFiles()
        #expect(model.phase == .ready)
    }

    @Test func checkingIsOfferedOnlyWhenNothingElseIsGoingOn() async {
        let model = await tests.opened()
        for phase in [LauncherModel.Phase.checking, .updating(.init()), .playing, .busy(.patcher), .starting, .queued(position: 1), .checkingFiles(done: 0, total: 1, isAfterRepair: false), .downloadingFiles(done: 0, total: 1), .missing(.gameMissing)] {
            model.show(phase)
            #expect(!model.canCheckFiles, "\(phase)")
            await model.checkFiles()
        }
        #expect(!outside.events.contains("check all"))
        outside.recoveryFails = true
        #expect(await !tests.opened().canCheckFiles)
    }

    @Test func cancellingACheckGoesBack() async {
        outside.saved = nil
        let model = await tests.opened()
        await hanging(model, until: .checkingFiles(done: 5, total: 10, isAfterRepair: false)) { await model.checkFiles() }
        #expect(model.phase == .needsSignIn(message: nil))
    }

    @Test func aCheckAfterAFailedUpdateGoesBackToIt() async {
        outside.results = [.failed("broken")]
        let model = await tests.opened()
        await model.checkFiles()
        #expect(model.phase == .filesInOrder)
        await model.leaveFiles()
        #expect(model.phase == .updateFailed("broken"), "A game that's half updated isn't played just because its data files are in order")
    }

    @Test func aCheckThatFailsSaysWhy() async {
        outside.checkError = BackupError.busy
        let model = await tests.opened()
        await model.checkFiles()
        #expect(model.phase == .error(LauncherModel.message(for: BackupError.busy)))
        await model.retry()
        #expect(model.phase == .ready)
    }

    // MARK: Repairing

    @Test func damageIsRepairedInTheRightOrder() async {
        outside.reports = [Self.damaged, GameDataReport()]
        let model = await tests.opened()
        await model.checkFiles()
        #expect(model.phase == Self.broken && !outside.events.contains { $0.hasPrefix("replace") })
        let before = outside.events.count
        let seen = await tests.phases(of: model) { await model.repairFiles() }
        #expect(seen.contains(.downloadingFiles(done: 5, total: 100)) && seen.contains(.checkingFiles(done: 5, total: 10, isAfterRepair: true)))
        #expect(outside.events.dropFirst(before) == ["plan client_mesh.dat", "replace client_mesh.dat", "repair", "check client_mesh.dat", "finish repair"])
        #expect(model.phase == .repaired)
        await model.leaveFiles()
        #expect(model.phase == .ready)
    }

    @Test func damageCanBeLeft() async {
        outside.reports = [Self.damaged]
        let model = await tests.opened()
        await model.checkFiles()
        await model.leaveFiles()
        #expect(model.phase == .ready && !outside.events.contains("repair"))
    }

    @Test func cancellingTheDownloadChangesNothing() async {
        outside.reports = [Self.damaged]
        let model = await tests.opened()
        await model.checkFiles()
        await hanging(model, until: .downloadingFiles(done: 5, total: 100)) { await model.repairFiles() }
        #expect(model.phase == .ready && !outside.events.contains("repair") && outside.backup == .init())
    }

    @Test func aFailedDownloadCanBeTriedAgainOrLeft() async {
        outside.reports = [Self.damaged, GameDataReport()]
        outside.repairError = ServerError(reason: "broken")
        let model = await tests.opened()
        await model.checkFiles()
        await model.repairFiles()
        #expect(model.phase == .repairFailed("broken") && !outside.events.contains("repair"))
        await model.retry()
        #expect(model.phase == .repairFailed("broken"))
        outside.repairError = nil
        await model.retry()
        #expect(model.phase == .repaired && outside.count("replace client_mesh.dat") == 3)
    }

    @Test func aKindOfFileCanBeReplacedWithoutAnyDamage() async throws {
        let model = await tests.opened()
        #expect(try await model.repairChoices().isEmpty)
        await model.checkFiles()
        let choices = try await model.repairChoices()
        await model.replaceFiles(choices[1])
        #expect(outside.events.contains("replace client_map_1.dat") && model.phase == .repaired)
    }

    @Test func withoutTheSizeThePersonIsAskedAgain() async {
        outside.reports = [Self.damaged, GameDataReport()]
        outside.planError = ServerError(reason: "no list")
        let model = await tests.opened()
        await model.checkFiles()
        #expect(model.phase == .filesBroken(FileDamage(damaged: [Self.mesh], problem: "no list")))
        outside.planError = nil
        await model.repairFiles()
        #expect(model.phase == Self.broken && !outside.events.contains { $0.hasPrefix("replace") })
        await model.repairFiles()
        #expect(model.phase == .repaired)
    }

    /// The files can't be brought up to date then.
    @Test func nothingIsReplacedWhileUpdatesAreOff() async {
        outside.reports = [Self.damaged]
        outside.patchingIsOff = true
        let model = await tests.opened()
        await model.checkFiles()
        await model.repairFiles()
        guard case .repairFailed = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(!outside.events.contains { $0.hasPrefix("replace") })
        await model.leaveFiles()
        #expect(model.phase == .ready)
    }

    @Test func anUpdateThatFailsAfterwardsNeverOffersPlay() async {
        outside.reports = [Self.damaged, GameDataReport()]
        let model = await tests.opened()
        await model.checkFiles()
        outside.results = [.failed("broken"), .updated]
        await model.repairFiles()
        #expect(model.phase == .updateFailed("broken") && !model.offersPlay)
        await model.retry()
        #expect(model.phase == .repaired && outside.count("replace client_mesh.dat") == 1)
    }

    @Test func filesThatAreStillDamagedAreShown() async {
        outside.reports = [Self.damaged]
        let model = await tests.opened()
        await model.checkFiles()
        await model.repairFiles()
        #expect(model.phase == Self.broken && !outside.events.contains("finish repair"))
        await model.leaveFiles()
        #expect(model.phase == .ready && outside.backup.unchecked == nil, "It was the person's choice, so nobody asks again")
    }

    // MARK: Interruptions

    /// The files were swapped, but the patcher never got to them.
    @Test func aRepairThatWasCutShortGoesOnAtTheNextLaunch() async {
        outside.backup = tests.damaged
        outside.backup.unchecked = [Self.mesh]
        let model = await tests.opened()
        guard case .updateFailed(let reason) = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(reason == "The last repair didn't finish. Try again to resume it." && model.hasBackup && !model.offersPlay && !outside.events.contains("update p:1"))
        await model.retry()
        #expect(outside.events.suffix(3) == ["update p:1", "check client_mesh.dat", "finish repair"] && model.phase == .repaired)
    }

    /// The update was done, but the app ended before the check.
    @Test func whatWasNotCheckedIsCheckedAtTheNextLaunch() async {
        outside.backup.unchecked = [Self.mesh]
        let model = await tests.opened()
        #expect(outside.events.contains("check client_mesh.dat") && model.phase == .repaired)
        outside.backup.unchecked = [Self.mesh]
        outside.checkError = BackupError.busy
        let other = await tests.opened()
        #expect(other.phase == .error(LauncherModel.message(for: BackupError.busy)))
        outside.checkError = nil
        await other.retry()
        #expect(other.phase == .repaired)
    }

    @Test func quittingWaitsForNeitherACheckNorADownload() {
        for phase in [LauncherModel.Phase.checkingFiles(done: 0, total: 1, isAfterRepair: false), .downloadingFiles(done: 0, total: 1), .filesInOrder, .repaired] { #expect(!phase.usesGameFiles) }
    }

    // MARK: Missing files

    /// The patcher says that all is well.
    @Test(arguments: [false, true]) func missingFilesAreNeverReadyToPlay(updatesAreOff: Bool) async {
        outside.missing = [[Self.mesh]]
        outside.patchingIsOff = updatesAreOff
        let model = await tests.opened()
        #expect(model.phase == Self.gone && !model.offersPlay)
        await model.leaveFiles()
        #expect(model.phase == Self.gone, "There's no way around it")
        await model.play()
        await model.checkForUpdates()
        #expect(model.phase == Self.gone && !outside.events.contains("start"))
        outside.missing = [[]]
        await model.checkForUpdates()
        #expect(model.phase == .ready)
    }

    @Test func pressingPlayEarlyDoesNotGetAroundMissingFiles() async {
        outside.missing = [[Self.mesh]]
        let model = tests.model()
        outside.duringCheck = { await model.play() }
        await model.open()
        #expect(model.phase == Self.gone && !outside.events.contains("start"))
    }

    @Test func missingFilesAreRepaired() async {
        outside.missing = [[Self.mesh], []]
        let model = await tests.opened()
        await model.repairFiles()
        #expect(model.phase == .repaired && outside.events.contains("replace client_mesh.dat"))
    }

    @Test func cancellingLeavesThemMissing() async {
        outside.missing = [[Self.mesh]]
        let model = await tests.opened()
        await hanging(model, until: .downloadingFiles(done: 5, total: 100)) { await model.repairFiles() }
        #expect(model.phase == Self.gone)
        await hanging(model, until: .checkingFiles(done: 5, total: 10, isAfterRepair: false)) { await model.checkFiles() }
        #expect(model.phase == Self.gone)
        outside.repairError = ServerError(reason: "broken")
        await model.repairFiles()
        await model.leaveFiles()
        #expect(model.phase == Self.gone)
    }

    @Test func filesFoundMissingByACheckBlockPlayToo() async {
        outside.reports = [Self.missing]
        let model = await tests.opened()
        await model.checkFiles()
        await model.leaveFiles()
        #expect(model.phase == Self.gone)
    }

    /// The person may have put them back. The patcher still has to see them.
    @Test func filesThatAreBackNeedAnUpdateFirst() async {
        outside.missing = [[Self.mesh], []]
        let model = await tests.opened()
        await model.checkFiles()
        #expect(model.phase == .filesInOrder)
        await model.leaveFiles()
        #expect(model.phase == .ready && outside.count("update p:1") == 2)
    }

    @Test func withoutTheServerMissingFilesCannotBeRepairedYet() async {
        outside.missing = [[Self.mesh]]
        outside.planError = URLError(.timedOut)
        let model = await tests.opened()
        #expect(model.phase == .filesBroken(FileDamage(missing: [Self.mesh], problem: LauncherModel.message(for: URLError(.timedOut)))))
    }

    // MARK: What it says

    func status(_ phase: LauncherModel.Phase) -> String { Status(phase: phase).sentence.english }
    func said(_ old: LauncherModel.Phase, _ new: LauncherModel.Phase) -> String? {
        Announcement(from: Status(phase: old), to: Status(phase: new)).map { ($0.interrupts ? "! " : "") + $0.text.english }
    }

    @Test func theDamageIsNamedInPlainWords() {
        #expect(status(.filesBroken(FileDamage(damaged: ["client_sound.dat", "client_sound_aux_1.datx", "client_map_1.dat"], downloadSize: 23_000_000)))
            == "Some game files are damaged. Damaged: Sounds, Maps. The repair downloads 23 MB and makes a backup first.")
        #expect(status(.filesBroken(FileDamage(damaged: ["client_map_1.dat"], missing: ["client_mesh.dat"], problem: "No list.")))
            == "Some game files are missing. Missing: 3D models. Damaged: Maps. No list.")
    }

    @Test func everyStepIsAnnounced() {
        let reading = LauncherModel.Phase.checkingFiles(done: 0, total: 0, isAfterRepair: false), loading = LauncherModel.Phase.downloadingFiles(done: 0, total: 9)
        #expect(said(.ready, reading) == "Checking the game files")
        #expect(said(reading, .checkingFiles(done: 5, total: 9, isAfterRepair: false)) == nil)
        #expect(said(reading, .filesInOrder) == status(.filesInOrder))
        #expect(said(reading, Self.broken) == "! " + status(Self.broken))
        #expect(said(.checking, Self.gone) == "! " + status(Self.gone))
        #expect(said(Self.broken, loading) == "Downloading game files")
        #expect(said(loading, .downloadingFiles(done: 5, total: 9)) == nil)
        #expect(said(loading, .repairFailed("Broken.")) == "! The game wasn't repaired. Broken. The game files are as they were.")
        #expect(said(.updating(.init()), .checkingFiles(done: 0, total: 0, isAfterRepair: true)) == "Checking the new files")
        #expect(said(.checkingFiles(done: 0, total: 0, isAfterRepair: true), .repaired) == "The game is repaired. The new files have been checked and are up to date.")
        #expect(said(.repaired, .ready) == "Ready to play.")
    }

    @Test func theChoiceNamesKindsAndSizes() {
        let (question, menu) = replaceQuestion([Self.plan(["client_sound.dat", "client_sound_aux_1.datx"]), Self.plan(["client_map_1.dat"])])
        #expect(menu.itemTitles == ["Sounds (200 bytes)", "Maps (100 bytes)"] && menu.indexOfSelectedItem == 0)
        #expect(question.buttons.map(\.title) == ["Replace", "Cancel"] && question.buttons[1].keyEquivalent == "\u{1b}")
    }

    @Test func theButtonsCanBeFoundAndProgressCanBeRead() async throws {
        let model = await tests.opened(), reader = AccessibilityTests()
        func buttons(_ phase: LauncherModel.Phase) async throws -> [String] {
            model.show(phase)
            return try await reader.elements(of: FooterView(model: model)).filter { $0.role == "AXButton" }.map(\.label)
        }
        #expect(try await buttons(.filesInOrder) == ["Replace Files…", "Done"])
        #expect(try await buttons(Self.broken) == ["Not Now", "Repair"])
        #expect(try await buttons(Self.gone) == ["Repair"])
        #expect(try await buttons(.repairFailed("x")) == ["Not Now", "Try Again"])
        #expect(try await buttons(.repaired) == ["Done"])
        #expect(try await buttons(.checkingFiles(done: 1, total: 2, isAfterRepair: true)) == [])
        #expect(try await buttons(.downloadingFiles(done: 1_000_000_000, total: 2_000_000_000)) == ["Cancel"])
        let found = try await reader.elements(of: FooterView(model: model))
        #expect(found.contains { ($0.label + $0.value).contains("1 GB of 2 GB") }, "\(found)")
    }
}
