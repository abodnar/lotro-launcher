import Foundation

public enum BackupError: Error, Equatable {
    case noBackup, restoreUnfinished, busy, system(Message)
}

/// Keeps instant APFS clones of the game folder, so a damaged update can be undone.
/// Callers must hold `lock()` and make sure that no patcher or game is running.
public struct BackupStore: Sendable {
    public struct Record: Codable, Sendable, Equatable {
        let folder: String
        /// Identifies the good copy, whichever path it's at.
        var inode: UInt64
        public let date: Date
        /// Made just before a repair, so perhaps from a game that was already broken.
        var predatesRepair = false
    }

    public struct State: Codable, Sendable, Equatable {
        public enum Activity: String, Codable, Sendable { case idle, updating, damaged, restoring }
        public var activity = Activity.idle
        /// The clone made for the current update.
        public var pending: Record?
        /// The backup from the last successful update.
        public var kept: Record?
        /// True once an unfinished attempt may have touched the game. `pending` is then the only good copy.
        public var gameMayHaveChanged = false
        /// Data files that a repair replaced and nobody has checked since.
        public var unchecked: [String]?
        public init() {}
    }

    public enum Outcome: Sendable { case success(changed: Bool), neverConnected, selfPatch, failed }

    static let lifetime: TimeInterval = 7 * 86400

    private let gameFolder: URL
    private let storage: URL
    /// Off for a game that can be made again. Its state is still recorded.
    private let keepsBackups: Bool
    private var stateFile: URL { storage.appending(path: "state.json") }

    enum Step { case clone, save, swap, remove }
    /// Called before each change to the disk, so tests can stop there as a crash would.
    var willTake: @Sendable (Step) throws -> Void = { _ in }

    private let note: @Sendable (String) -> Void

    public init(gameFolder: URL, storage: URL, keepsBackups: Bool = true, note: @escaping @Sendable (String) -> Void = { _ in }) {
        self.note = note
        self.keepsBackups = keepsBackups
        self.gameFolder = gameFolder
        self.storage = storage
    }

    /// What's recorded, leaving out clones that are no longer on disk.
    public func current() throws -> State {
        guard FileManager.default.fileExists(atPath: stateFile.path) else {
            // Without its records, there's no telling whether a clone is the only good copy.
            guard try cloneFolders().isEmpty else {
                throw BackupError.system("There are backups in \(storage.path), but the file that describes them is missing.")
            }
            return State()
        }
        var state = try JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))
        // An unfinished restore still needs its record, to tell whether the swap happened.
        guard state.activity != .restoring else { return state }
        if let pending = state.pending, !exists(pending) { state.pending = nil }
        if let kept = state.kept, !exists(kept) { state.kept = nil }
        return state
    }

    /// Keeps every other operation out, in this app or another copy of it, until the result is released.
    public func lock() throws -> BackupLock {
        try prepareStorage()
        return try BackupLock(file: storage.appending(path: "lock"))
    }

    /// Settles anything a crash left behind. Call at launch.
    public func recover() throws -> State {
        var state = try current()
        if state.activity == .restoring { state = try settleRestore(state) }
        if state.activity == .updating {
            state.activity = .damaged
            state.gameMayHaveChanged = true
        }
        if FileManager.default.fileExists(atPath: stateFile.path) { try save(state) }
        removeUnlistedClones(state)
        return state
    }

    /// Makes the clone for an update. A retry reuses the first clone, and never makes another: the game may be damaged by now.
    public func begin(now: Date, isRepair: Bool = false) throws {
        var state = try current()
        guard state.activity != .restoring else { throw BackupError.restoreUnfinished }
        // An attempt whose result was never recorded may have changed anything.
        if state.activity != .idle { state.gameMayHaveChanged = true }
        var made: Record?
        if keepsBackups, state.pending == nil, !state.gameMayHaveChanged {
            // The records must exist before the first clone does.
            try save(state)
            made = try clone(now)
            made?.predatesRepair = isRepair
            note("Backup made")
            state.pending = made
        }
        state.activity = .updating
        do { try save(state) } catch {
            if let made { remove(made) }
            throw error
        }
    }

    /// Swaps in a copy of the game that `change` has worked on, so there's never a game with only some of the changes in it.
    /// From just before that until an update succeeds, the game counts as damaged. `unchecked` names what was replaced.
    func replaceGame(now: Date, unchecked: [String], change: (_ copy: URL) throws -> Void) throws {
        let before = try current()
        guard before.activity != .restoring else { throw BackupError.restoreUnfinished }
        // The records must exist before the first clone does. Until the swap, this one isn't in them, so that a crash gets it deleted.
        try save(before)
        let copy = try clone(now)
        defer { remove(copy) }
        try change(location(of: copy))
        var state = before
        if keepsBackups, state.pending == nil, !state.gameMayHaveChanged {
            state.pending = try clone(now)
            state.pending?.predatesRepair = true
            note("Backup made")
        }
        (state.activity, state.gameMayHaveChanged, state.unchecked) = (.damaged, true, unchecked)
        do {
            try save(state)
            try willTake(.swap)
            try Self.swap(gameFolder, location(of: copy))
        } catch {
            // Nothing was changed, so nothing has to be put right.
            try save(before)
            if before.pending == nil, let made = state.pending { remove(made) }
            throw error
        }
        note("Files replaced: \(unchecked.joined(separator: ", "))")
    }

    /// Whatever a repair replaced has been checked by now.
    func forgetUnchecked() throws {
        var state = try current()
        guard state.unchecked != nil else { return }
        state.unchecked = nil
        try save(state)
    }

    public func record(_ outcome: Outcome) throws {
        var state = try current()
        var unneeded: Record?
        switch outcome {
        case .success(let changed) where changed || state.gameMayHaveChanged:
            // After a repair, or without a clone, an older backup is still the best there is.
            if let pending = state.pending, pending.predatesRepair, state.kept != nil {
                unneeded = pending
                state.pending = nil
            } else if let pending = state.pending {
                unneeded = state.kept
                state.kept = pending
                state.pending = nil
            }
            state.activity = .idle
            state.gameMayHaveChanged = false
        case .neverConnected where state.gameMayHaveChanged:
            state.activity = .damaged
        case .success, .neverConnected:
            unneeded = state.pending
            state.pending = nil
            state.activity = .idle
        case .selfPatch:
            state.gameMayHaveChanged = true
        case .failed:
            state.gameMayHaveChanged = true
            state.activity = .damaged
        }
        // Save first: a crash here leaves an unlisted clone, never a listed one that's gone.
        try save(state)
        if let unneeded { remove(unneeded) }
    }

    public func restore() throws {
        var state = try current()
        if state.activity == .restoring {
            state = try settleRestore(state)
            if state.activity == .idle { return }
        }
        guard var record = state.pending ?? state.kept else { throw BackupError.noBackup }
        // Moving to another disk changes it.
        record.inode = try Self.inode(of: location(of: record))
        if state.pending != nil { state.pending = record } else { state.kept = record }
        state.activity = .restoring
        try save(state)
        _ = try finishRestoring(record, state)
    }

    public func expire(now: Date) throws {
        var state = try current()
        guard state.activity == .idle, let kept = state.kept, now.timeIntervalSince(kept.date) >= Self.lifetime else { return }
        state.kept = nil
        try save(state)
        remove(kept)
    }

    // MARK: Steps

    /// Finishes a restore that was cut short, or gives it up if its clone is gone.
    private func settleRestore(_ state: State) throws -> State {
        guard let record = state.pending ?? state.kept else { throw BackupError.noBackup }
        var state = state
        if try Self.inode(of: gameFolder) == record.inode { return try finishRestoring(record, state) }
        if exists(record) {
            if try Self.inode(of: location(of: record)) == record.inode { return try finishRestoring(record, state) }
            // Neither folder is the one recorded, so there's no telling whether the swap happened. Keep both.
            state.activity = .damaged
            state.gameMayHaveChanged = true
            try save(state)
            return state
        }
        if state.pending == record { state.pending = nil } else { state.kept = nil }
        state.activity = state.gameMayHaveChanged ? .damaged : .idle
        try save(state)
        return try current()
    }

    /// Swaps the good copy in, unless a crash came after the swap.
    private func finishRestoring(_ record: Record, _ state: State) throws -> State {
        var state = state
        if try Self.inode(of: gameFolder) != record.inode {
            guard try Self.inode(of: location(of: record)) == record.inode else { throw BackupError.noBackup }
            try willTake(.swap)
            try Self.swap(gameFolder, location(of: record))
        }
        if state.pending == record { state.pending = nil } else { state.kept = nil }
        state.activity = .idle
        state.gameMayHaveChanged = false
        state.unchecked = nil
        try save(state)
        note("Backup from \(timestamp(record.date)) restored")
        remove(record)
        return state
    }

    /// `clonefile` fails rather than falling back to copying 47 GB, as `FileManager` would.
    private func clone(_ now: Date) throws -> Record {
        try prepareStorage()
        try willTake(.clone)
        let name = UUID().uuidString, parent = storage.appending(path: name)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        do {
            let copy = parent.appending(path: gameFolder.lastPathComponent)
            guard clonefile(gameFolder.path, copy.path, 0) == 0 else { throw Self.systemError() }
            let record = Record(folder: name, inode: try Self.inode(of: copy), date: now)
            return record
        } catch {
            try? FileManager.default.removeItem(at: parent)
            throw error
        }
    }

    /// Keeps the game folder's name, which a backup program's exclusions may match.
    func location(of record: Record) -> URL {
        storage.appending(path: record.folder).appending(path: gameFolder.lastPathComponent)
    }

    func save(_ state: State) throws {
        try prepareStorage()
        try willTake(.save)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }

    static func swap(_ first: URL, _ second: URL) throws {
        guard renamex_np(first.path, second.path, UInt32(RENAME_SWAP)) == 0 else { throw systemError() }
    }

    private func prepareStorage() throws {
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        var folder = storage, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    private func exists(_ record: Record) -> Bool {
        FileManager.default.fileExists(atPath: location(of: record).path)
    }

    private func remove(_ record: Record) { removeFolder(record.folder) }

    /// Nothing refers to the folder any more, so a failure costs only space, and the next launch tries again.
    private func removeFolder(_ name: String) {
        do {
            try willTake(.remove)
            try FileManager.default.removeItem(at: storage.appending(path: name))
            note("Backup or leftover copy deleted")
        } catch CocoaError.fileNoSuchFile {
        } catch {
            note("An old backup couldn't be deleted: \(Message(error))")
        }
    }

    private func removeUnlistedClones(_ state: State) {
        let listed = [state.pending?.folder, state.kept?.folder]
        for name in (try? cloneFolders()) ?? [] where !listed.contains(name) { removeFolder(name) }
    }

    /// Only the folders this store could have made.
    private func cloneFolders() throws -> [String] {
        guard FileManager.default.fileExists(atPath: storage.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: storage.path).filter { UUID(uuidString: $0) != nil }
    }

    private static func inode(of url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw systemError() }
        return info.st_ino
    }

    private static func systemError() -> BackupError { .system(Message(errno: errno)) }
}

/// An exclusive lock on the backups, which the system releases if the app ends.
public final class BackupLock: Sendable {
    private let descriptor: Int32

    init(file: URL) throws {
        // Closed on exec, so a program the app starts can't go on holding it.
        descriptor = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BackupError.system(Message(errno: errno)) }
        // `deinit` closes the file even if this throws. Closing it here as well could close another file that was opened in between.
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw BackupError.busy }
    }

    deinit {
        // Closing isn't enough while a program is being started, which copies this app's open files for a moment.
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
