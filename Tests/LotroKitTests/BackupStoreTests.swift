import Foundation
import Testing
@testable import LotroKit

@Suite struct BackupStoreTests {
    let folder: TemporaryFolder
    let game: URL, storage: URL
    let store: BackupStore
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        folder = try TemporaryFolder()
        game = folder.url.appending(path: "The Lord of the Rings Online")
        storage = folder.url.appending(path: "Backups")
        store = BackupStore(gameFolder: game, storage: storage)
        try folder.write("v1", to: "The Lord of the Rings Online/sub/data.dat")
    }

    func setGame(_ text: String) throws { try Data(text.utf8).write(to: game.appending(path: "sub/data.dat")) }
    func contents(_ root: URL) -> String? { try? String(contentsOf: root.appending(path: "sub/data.dat"), encoding: .utf8) }
    func backup(_ record: BackupStore.Record?) -> String? { record.flatMap { contents(store.location(of: $0)) } }
    func folders() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: storage.path).filter { $0 != "state.json" } }

    /// Runs one update that rewrites the game's data.
    func update(to text: String, at date: Date) throws {
        try store.begin(now: date)
        try setGame(text)
        try store.record(.success(changed: true))
    }

    @Test func nothingChangedLeavesNoBackup() throws {
        try store.begin(now: start)
        #expect(try store.current().activity == .updating)
        try store.record(.success(changed: false))
        #expect(try store.current() == .init())
        #expect(try folders().isEmpty)
    }

    @Test func nothingChangedKeepsAnOlderBackup() throws {
        try update(to: "v2", at: start)
        try store.begin(now: start)
        try store.record(.success(changed: false))
        #expect(try backup(store.current().kept) == "v1")
        #expect(try folders().count == 1)
    }

    @Test func anUpdateReplacesTheOlderBackup() throws {
        try update(to: "v2", at: start)
        try update(to: "v3", at: start)
        let state = try store.current()
        #expect(state.activity == .idle && state.pending == nil)
        #expect(backup(state.kept) == "v2")
        #expect(contents(game) == "v3")
        #expect(try folders().count == 1)
    }

    @Test func backupsKeepTheGameFoldersNameSoVortaSkipsThem() throws {
        try store.begin(now: start)
        let record = try #require(try store.current().pending)
        #expect(store.location(of: record).lastPathComponent == "The Lord of the Rings Online")
    }

    @Test func backupsAreExcludedFromTimeMachine() throws {
        try store.begin(now: start)
        #expect(try storage.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func aFirstRunThatNeverConnectedLeavesNoTrace() throws {
        try store.begin(now: start)
        try store.record(.neverConnected)
        #expect(try store.current() == .init())
        #expect(try folders().isEmpty)
    }

    @Test(arguments: [BackupStore.Outcome.failed, .selfPatch]) func theFirstCloneSurvivesGoingOffline(first: BackupStore.Outcome) throws {
        try store.begin(now: start)
        try setGame("broken")
        try store.record(first)
        try store.begin(now: start)
        try store.record(.neverConnected)
        let state = try store.current()
        #expect(state.activity == .damaged)
        #expect(backup(state.pending) == "v1")
    }

    @Test func aRetryWithNothingLeftToDoKeepsTheFirstClone() throws {
        try store.begin(now: start)
        try setGame("half")
        try store.record(.failed)
        try store.begin(now: start)
        try store.record(.success(changed: false))
        let state = try store.current()
        #expect(state.activity == .idle && !state.gameMayHaveChanged)
        #expect(backup(state.kept) == "v1")
    }

    @Test func anInterruptedUpdateCountsAsDamaged() throws {
        try store.begin(now: start)
        try setGame("half")
        let reopened = BackupStore(gameFolder: game, storage: storage)
        #expect(try reopened.recover().activity == .damaged)
        try reopened.begin(now: start)
        try reopened.record(.neverConnected)
        #expect(try backup(reopened.current().pending) == "v1")
        try reopened.restore()
        #expect(contents(game) == "v1")
    }

    @Test func restoringUsesTheNewestCloneAndKeepsTheOther() throws {
        try update(to: "v2", at: start)
        try store.begin(now: start)
        try setGame("broken")
        try store.record(.failed)
        try store.restore()
        let state = try store.current()
        #expect(contents(game) == "v2")
        #expect(state.activity == .idle && state.pending == nil && !state.gameMayHaveChanged)
        #expect(backup(state.kept) == "v1")
        #expect(try folders().count == 1)
        try store.restore()
        #expect(contents(game) == "v1")
        #expect(try store.current() == .init())
    }

    @Test func restoringWithoutABackupThrows() throws {
        #expect(throws: (any Error).self) { try store.restore() }
        #expect(contents(game) == "v1")
    }

    /// Leaves the disk as a crash at each point of a restore would.
    @Test(arguments: ["before the swap", "after the swap", "before cleaning up"]) func recoversFromACrashWhileRestoring(moment: String) throws {
        try store.begin(now: start)
        try setGame("broken")
        try store.record(.failed)
        var state = try store.current()
        let record = try #require(state.pending)
        state.activity = .restoring
        try store.save(state)
        if moment != "before the swap" { try BackupStore.swap(game, store.location(of: record)) }
        if moment == "before cleaning up" { try store.save(.init()) }

        #expect(try store.recover() == .init())
        #expect(contents(game) == "v1")
        #expect(try folders().isEmpty)
        #expect(try store.recover() == .init())
        #expect(contents(game) == "v1")
    }

    @Test func aCloneTheStateDoesNotMentionIsRemoved() throws {
        try update(to: "v2", at: start)
        try folder.write("x", to: "Backups/\(UUID().uuidString)/The Lord of the Rings Online/a")
        try folder.write("mine", to: "Backups/notes.txt")
        _ = try store.recover()
        #expect(try folders().count == 2)
        #expect(FileManager.default.fileExists(atPath: storage.appending(path: "notes.txt").path))
        #expect(try backup(store.current().kept) == "v1")
    }

    @Test func aBackupDeletedByHandIsForgotten() throws {
        try update(to: "v2", at: start)
        try FileManager.default.removeItem(at: store.location(of: try #require(try store.current().kept)))
        #expect(try store.recover().kept == nil)
    }

    @Test func anUnreadableStateDeletesNothing() throws {
        try update(to: "v2", at: start)
        try folder.write("{nonsense", to: "Backups/state.json")
        #expect(throws: (any Error).self) { try store.recover() }
        #expect(throws: (any Error).self) { try store.begin(now: start) }
        #expect(try folders().count == 1)
    }

    @Test func backupsExpireAfterAWeek() throws {
        try update(to: "v2", at: start)
        try store.expire(now: start.addingTimeInterval(7 * 86400 - 3600))
        #expect(try store.current().kept != nil)
        try store.expire(now: start.addingTimeInterval(7 * 86400))
        #expect(try store.current().kept == nil)
        #expect(try folders().isEmpty)
    }

    @Test func nothingExpiresWhileTheGameIsDamaged() throws {
        try update(to: "v2", at: start)
        try store.begin(now: start)
        try store.record(.failed)
        try store.expire(now: start.addingTimeInterval(30 * 86400))
        let state = try store.current()
        #expect(backup(state.kept) == "v1" && backup(state.pending) == "v2")
        #expect(try folders().count == 2)
    }

    @Test func aFailedCloneChangesNothing() throws {
        let missing = BackupStore(gameFolder: folder.url.appending(path: "nowhere"), storage: storage)
        #expect(throws: (any Error).self) { try missing.begin(now: start) }
        #expect(try missing.current() == .init())
        #expect(try folders().isEmpty)
    }

    // MARK: Copies that must survive

    /// Leaves an older good backup (v1), a damaged game, and no clone from the failed update.
    func damageAndLoseTheClone() throws {
        try update(to: "v2", at: start)
        try store.begin(now: start)
        try setGame("half")
        try store.record(.failed)
        try FileManager.default.removeItem(at: storage.appending(path: try #require(try store.current().pending).folder))
    }

    @Test func anAttemptThatWasNeverRecordedCountsAsDamage() throws {
        try store.begin(now: start)
        try setGame("half")
        try store.begin(now: start)
        try store.record(.neverConnected)
        let state = try store.current()
        #expect(state.activity == .damaged)
        #expect(backup(state.pending) == "v1")
    }

    @Test(arguments: [true, false]) func aDamagedGameIsNeverBackedUp(relaunched: Bool) throws {
        try damageAndLoseTheClone()
        if relaunched { _ = try store.recover() }
        try store.begin(now: start)
        try store.record(.failed)
        #expect(try folders().count == 1)
        try store.restore()
        #expect(contents(game) == "v1")
    }

    @Test(arguments: [true, false]) func aRepairWithoutACloneKeepsTheOlderBackup(relaunched: Bool) throws {
        try damageAndLoseTheClone()
        if relaunched { _ = try store.recover() }
        try store.begin(now: start)
        try setGame("v3")
        try store.record(.success(changed: true))
        let state = try store.current()
        #expect(state.activity == .idle && !state.gameMayHaveChanged)
        #expect(backup(state.kept) == "v1")
    }

    @Test func restoringFallsBackToTheOlderBackup() throws {
        try damageAndLoseTheClone()
        try store.restore()
        #expect(contents(game) == "v1")
        #expect(try store.current() == .init())
    }

    @Test func missingRecordsDeleteNothing() throws {
        try store.begin(now: start)
        try setGame("half")
        try store.record(.failed)
        try FileManager.default.removeItem(at: storage.appending(path: "state.json"))
        #expect(throws: (any Error).self) { try store.recover() }
        #expect(throws: (any Error).self) { try store.begin(now: start) }
        #expect(try folders().count == 1)
    }

    // MARK: States that must clear

    @Test func aRestoreWhoseCloneIsGoneCanStillBeSettled() throws {
        try update(to: "v2", at: start)
        try store.begin(now: start)
        try setGame("half")
        try store.record(.failed)
        var state = try store.current()
        state.activity = .restoring
        try store.save(state)
        try FileManager.default.removeItem(at: storage.appending(path: try #require(state.pending).folder))
        for _ in 0..<2 { #expect(try store.recover().activity == .damaged) }
        try store.restore()
        #expect(contents(game) == "v1")
    }

    @Test func aCloneThatCannotBeDeletedIsLeftForLater() throws {
        try update(to: "v2", at: start)
        let old = storage.appending(path: try #require(try store.current().kept).folder)
        let file = old.appending(path: "The Lord of the Rings Online/sub/data.dat")
        #expect(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(file.path, 0) }
        try update(to: "v3", at: start)
        #expect(try backup(store.current().kept) == "v2")
        for _ in 0..<2 { #expect(try store.recover().activity == .idle) }
        chflags(file.path, 0)
        _ = try store.recover()
        #expect(try folders().count == 1)
    }

    @Test func anOldBackupDeletedByHandDoesNotSpoilAnUpdate() throws {
        try update(to: "v2", at: start)
        try FileManager.default.removeItem(at: storage.appending(path: try #require(try store.current().kept).folder))
        try update(to: "v3", at: start)
        #expect(try backup(store.current().kept) == "v2")
    }

    // MARK: Crashes

    /// Stops an update or a restore before every change it makes to the disk, then relaunches.
    @Test(arguments: ["update", "retry", "failure", "restore"]) func aCrashAtAnyStepKeepsAGoodCopy(work: String) throws {
        for crash in 1... {
            try? FileManager.default.removeItem(at: storage)
            try setGame("v1")
            try update(to: "v2", at: start)
            if work != "update" {
                try store.begin(now: start)
                try setGame("half")
                if work != "failure" { try store.record(.failed) }
            }
            let steps = Counter(from: 0)
            var crashing = store
            crashing.willTake = { _ in
                steps.record(1)
                // Nothing after a crash happens either.
                if steps.recorded.count >= crash { throw CocoaError(.userCancelled) }
            }
            do {
                switch work {
                case "restore": try crashing.restore()
                case "failure": try crashing.record(.failed)
                default:
                    try crashing.begin(now: start)
                    try setGame("half")
                    try setGame("v3")
                    try crashing.record(.success(changed: true))
                }
            } catch {}
            let finished = steps.recorded.count < crash

            let state = try store.recover()
            #expect(try store.recover() == state)
            let game = try #require(contents(game)), copies = [backup(state.pending), backup(state.kept)]
            #expect(!copies.contains("half"), "crash \(crash)")
            #expect(copies.contains("v2") || game == "v2", "crash \(crash)")
            if game == "half" { #expect(state.activity == .damaged && state.gameMayHaveChanged, "crash \(crash)") }
            #expect(try folders().count == copies.count { $0 != nil }, "crash \(crash)")
            if finished { break }
        }
    }

    @Test func aCloneIsRemovedIfItCannotBeRecorded() throws {
        let saves = Counter(from: 0)
        var failing = store
        failing.willTake = { step in
            guard step == .save else { return }
            saves.record(1)
            if saves.recorded.count == 2 { throw CocoaError(.fileWriteOutOfSpace) }
        }
        #expect(throws: (any Error).self) { try failing.begin(now: start) }
        #expect(try folders().isEmpty)
        #expect(try store.current() == .init())
    }

    @Test func anUnfinishedRestoreBlocksAnUpdate() throws {
        try store.begin(now: start)
        try store.record(.failed)
        var state = try store.current()
        state.activity = .restoring
        try store.save(state)
        #expect(throws: BackupError.restoreUnfinished) { try store.begin(now: start) }
    }

    // MARK: Repairs

    @Test(arguments: [true, false]) func aRepairKeepsTheOlderBackup(failsFirst: Bool) throws {
        try update(to: "v2", at: start)
        try setGame("broken")
        try store.begin(now: start, isRepair: true)
        try setGame("v2")
        if failsFirst {
            try store.record(.failed)
            _ = try store.recover()
            try store.begin(now: start)
        }
        try store.record(.success(changed: true))
        #expect(try backup(store.current().kept) == "v1")
        #expect(try store.current().pending == nil)
        #expect(try folders().count == 1)
    }

    @Test func aRepairWithoutAnOlderBackupKeepsItsOwn() throws {
        try store.begin(now: start, isRepair: true)
        try setGame("v2")
        try store.record(.success(changed: true))
        #expect(try backup(store.current().kept) == "v1")
    }

    // MARK: Copies whose identity changed, as after moving to another disk

    func replaceTheCloneWithACopy() throws {
        let folder = store.location(of: try #require(try store.current().kept)), copy = storage.appending(path: "copy")
        try FileManager.default.copyItem(at: folder, to: copy)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: copy, to: folder)
    }

    @Test func aCopiedBackupCanStillBeRestored() throws {
        try update(to: "v2", at: start)
        try replaceTheCloneWithACopy()
        try store.restore()
        #expect(contents(game) == "v1")
        #expect(try store.recover() == .init())
    }

    @Test func aRestoreThatCannotBeUnderstoodDeletesNothingAndCanBeTriedAgain() throws {
        try update(to: "v2", at: start)
        var state = try store.current()
        state.activity = .restoring
        try store.save(state)
        try replaceTheCloneWithACopyWhileRestoring(state)
        for _ in 0..<2 { #expect(try store.recover().activity == .damaged) }
        #expect(try backup(store.current().kept) == "v1")
        try store.begin(now: start)
    }

    func replaceTheCloneWithACopyWhileRestoring(_ state: BackupStore.State) throws {
        let folder = store.location(of: try #require(state.kept)), copy = storage.appending(path: "copy")
        try FileManager.default.copyItem(at: folder, to: copy)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: copy, to: folder)
    }

    /// Closing the lock file twice would close whatever file was opened in between, and writes meant for that one could end up in another.
    @Test func aLockThatIsTakenClosesNoOtherFile() async throws {
        let lock = try store.lock(), store = store, file = folder.url.appending(path: "other")
        try Data().write(to: file)
        let wrong = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    for _ in 0..<20_000 { _ = try? store.lock() }
                    return 0
                }
                group.addTask {
                    (0..<20_000).count { _ in
                        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
                        return close(descriptor) != 0
                    }
                }
            }
            return await group.reduce(0, +)
        }
        withExtendedLifetime(lock) {}
        #expect(wrong == 0)
    }

    /// A program being started has copies of this app's open files for a moment.
    @Test func aCopyOfTheLockFileDoesNotKeepItLocked() throws {
        var lock: BackupLock? = try store.lock()
        var copy: Int32 = -1
        for descriptor in Int32(0)..<1024 {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &path) == 0, String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self).hasSuffix("\(folder.url.lastPathComponent)/Backups/lock") else { continue }
            copy = dup(descriptor)
            break
        }
        try #require(copy >= 0)
        defer { close(copy) }
        withExtendedLifetime(lock) {}
        lock = nil
        _ = try store.lock()
    }
}
