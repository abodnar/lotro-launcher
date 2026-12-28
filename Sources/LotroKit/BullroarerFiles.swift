import Foundation

/// What has to be downloaded before anyone can play on Bullroarer.
public struct BullroarerPlan: Sendable, Equatable {
    /// `outdated` means that the patch server can't bring the files here up to date.
    public enum Reason: Sendable { case first, outdated, missing }

    public let reason: Reason
    let files: RepairPlan
    /// What isn't here yet, in bytes.
    public let downloadSize: Int
    /// How much of a disk has to be free for it.
    public var spaceNeeded: Int { downloadSize + Int(GameDownloads.spareSpace) }
    public var fullSize: Int { files.downloadSize }
}

/// The game for Bullroarer, SSG's test server. It has its own data files and patch server, and nothing of it is meant to stay.
/// The normal game is only ever read: this one starts as a clone of it, without its data files, in a folder that belongs to the launcher.
public struct BullroarerFiles: Sendable {
    private struct Record: Codable, Equatable {
        /// The version that the data files were downloaded for, once they're in the game.
        var version: String?
        /// Whether the patch server refused these files.
        var isRefused = false
        /// Whether it could be played once.
        var isComplete = false
    }

    private static let language = GameLanguage.english
    private let folder, trash: URL
    private let normal: GameInstall, normalBackups: BackupStore
    /// The game itself, for whoever starts it.
    public let install: GameInstall
    private let processes: any ProcessRunner
    private let updates: BackupStore
    private let data: GameData
    private let makeUpdater: @Sendable (_ patchServer: String) -> Updater
    private let note: @Sendable (String) -> Void
    /// Called before each change to the disk, so tests can stop there as a crash would.
    private let willChange: @Sendable () throws -> Void
    private var recordFile: URL { folder.appending(path: "state.json") }
    private var gameFolder: URL { install.gameFolder }

    /// `storage` is the launcher's own folder. It has to be on the same disk as the normal game.
    public init(normal: GameInstall, normalBackups: BackupStore, storage: URL, server: any Downloader, processes: any ProcessRunner, logFolder: URL,
                freeSpace: @escaping @Sendable () throws -> Int64, note: @escaping @Sendable (String) -> Void = { _ in }, pause: @escaping @Sendable (Duration) async throws -> Void) {
        self.init(normal: normal, normalBackups: normalBackups, storage: storage, server: server, processes: processes, logFolder: logFolder, freeSpace: freeSpace, note: note, pause: pause, willChange: {})
    }

    init(normal: GameInstall, normalBackups: BackupStore, storage: URL, server: any Downloader, processes: any ProcessRunner, logFolder: URL,
         freeSpace: @escaping @Sendable () throws -> Int64, note: @escaping @Sendable (String) -> Void, pause: @escaping @Sendable (Duration) async throws -> Void, willChange: @escaping @Sendable () throws -> Void) {
        self.willChange = willChange
        (self.normal, self.normalBackups, self.processes, self.note) = (normal, normalBackups, processes, note)
        folder = storage.appending(path: "Bullroarer", directoryHint: .isDirectory)
        trash = storage.appending(path: ".Bullroarer deleted", directoryHint: .isDirectory)
        let install = normal.with(gameFolder: folder.appending(path: normal.gameFolder.lastPathComponent))
        var store = BackupStore(gameFolder: install.gameFolder, storage: folder.appending(path: "Update"), keepsBackups: false, note: note)
        store.willTake = { _ in try willChange() }
        let updates = store
        (self.install, self.updates) = (install, updates)
        data = GameData(server: server, processes: processes, gameFolder: install.gameFolder, staging: folder.appending(path: "Downloads"), records: folder.appending(path: "Game Files.json"),
                        backups: updates, isTestServer: true, freeSpace: freeSpace, note: note, pause: pause)
        makeUpdater = { Updater(install: install, patchServer: $0, language: Self.language, processes: processes, backups: updates, logFolder: logFolder, note: note, pause: pause) }
    }

    // MARK: What's here

    /// Whether anything of it is on the disk, even a part of a download.
    public var exists: Bool { kind(of: folder) == S_IFDIR && kind(of: recordFile) == S_IFREG }

    private func read() -> Record { (try? JSONDecoder().decode(Record.self, from: Data(contentsOf: recordFile))) ?? Record() }

    private func change(_ work: (inout Record) -> Void) throws {
        var record = read()
        work(&record)
        try willChange()
        try JSONEncoder().encode(record).write(to: recordFile, options: .atomic)
    }

    /// The space that deleting it would free, in bytes. The program files don't count, because they share theirs with the normal game.
    public func size() -> Int {
        let downloads = data.downloads.staging
        let files: [URL] = Self.dataFiles(in: gameFolder).map { gameFolder.appending(path: $0) } + Self.names(in: downloads).map { downloads.appending(path: $0) }
        return files.reduce(0) { sum, file in
            let size = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            return sum + (size ?? 0)
        }
    }

    /// What has to be downloaded, or `nil` if nothing has to. `missing` names data files that the game turned out not to have.
    public func plan(_ config: LauncherConfig, missing: [String] = []) async throws -> BullroarerPlan? {
        // Better now than after the download.
        do { _ = try install.windowsPath("lotroclient.exe") } catch { throw ServerError(reason: "CrossOver can't start a game from the launcher's folder, because no drive of the bottle leads there.") }
        let record = read(), reason: BullroarerPlan.Reason
        if record.version == nil || kind(of: gameFolder) != S_IFDIR { reason = .first } else if record.isRefused, record.version != config["Game.Version"] { reason = .outdated } else if !missing.isEmpty { reason = .missing } else { return nil }
        let files = reason == .missing ? try await data.plan(missing, Self.language, config) : try await data.everything(Self.language, config)
        return BullroarerPlan(reason: reason, files: files, downloadSize: data.downloads.remaining(files.files))
    }

    // MARK: Setting it up

    /// Downloads the data files, and puts them into a copy of the normal game's program files once all of them are here. An update has to follow.
    /// Cancelling, or a failure, keeps what was downloaded so far for the next try.
    public func install(_ plan: BullroarerPlan, _ config: LauncherConfig, onProgress: @escaping @Sendable (Int) -> Void) async throws {
        try create()
        try data.downloads.removeOthers(than: plan.files.files)
        try copyPrograms()
        if plan.reason == .outdated { try removeData() }
        try await data.install(plan.files, onProgress: onProgress)
        try change { ($0.version, $0.isRefused) = (config["Game.Version"], false) }
    }

    /// It appears together with its record, which is what marks it as the launcher's own.
    private func create() throws {
        guard !exists else { return }
        guard kind(of: folder) == nil else { throw Self.notOwn }
        let files = FileManager.default, new = folder.deletingLastPathComponent().appending(path: ".Bullroarer new")
        try? files.removeItem(at: new)
        try willChange()
        try files.createDirectory(at: new, withIntermediateDirectories: true)
        try JSONEncoder().encode(Record()).write(to: new.appending(path: "state.json"))
        // Everything in it can be made again.
        var excluded = new, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try files.moveItem(at: new, to: folder)
    }

    private func copyPrograms() throws {
        guard kind(of: gameFolder) == nil else { return }
        let files = FileManager.default, new = folder.appending(path: "New")
        try? files.removeItem(at: new)
        // Nothing may change the normal game while it's cloned.
        try normalBackups.whileGameIsUnused(processes) {
            try willChange()
            guard clonefile(normal.gameFolder.path, new.path, 0) == 0 else { throw BackupError.system(Message(errno: errno)) }
        }
        try willChange()
        for name in Self.dataFiles(in: new) { try files.removeItem(at: new.appending(path: name)) }
        // The patcher would follow a link, perhaps into the normal game.
        for path in try files.subpathsOfDirectory(atPath: new.path) where kind(of: new.appending(path: path)) == S_IFLNK {
            note("A link in the game folder: \(path)")
            throw ServerError(reason: "There's a link in the game folder that leads somewhere else, so Bullroarer can't be set up safely.")
        }
        try willChange()
        try files.moveItem(at: new, to: gameFolder)
        note("Program files copied for Bullroarer")
    }

    /// Nobody can play with the old ones anymore, so they don't have to take up space during the download.
    private func removeData() throws {
        try change { $0.version = nil }
        try updates.whileGameIsUnused(processes) {
            try willChange()
            for name in Self.dataFiles(in: gameFolder) { try FileManager.default.removeItem(at: gameFolder.appending(path: name)) }
        }
    }

    /// All data files, whether the repair would know them or not.
    private static func dataFiles(in folder: URL) -> [String] {
        names(in: folder).filter { $0.lowercased().wholeMatch(of: /client_.*\.datx?/) != nil }
    }

    private static func names(in folder: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    // MARK: Updating

    /// Settles what a crash left behind.
    public func recover() throws { if exists { _ = try makeUpdater("").recover() } }

    public func state() throws -> BackupStore.State { exists ? try updates.current() : .init() }

    public func preview(_ patchServer: String) async throws -> Bool { try await makeUpdater(patchServer).preview() }

    public func update(_ patchServer: String, onProgress: @escaping @Sendable (PatchProgress) -> Void) async throws -> UpdateResult {
        let result = try await makeUpdater(patchServer).update(isRepair: true, onProgress: onProgress)
        if case .failed(let reason) = result, reason.english == PatchOutputParser.dataRefused.english { try change { $0.isRefused = true } }
        return result
    }

    /// The patcher reports success without some data files, and even deletes some.
    public func missing(_ config: LauncherConfig?) async -> [String] { await data.missing(Self.language, config) }

    /// Call once it's up to date and nothing is missing.
    public func finish() throws {
        if !read().isComplete { try change { $0.isComplete = true } }
        try data.finishRepair()
    }

    /// Whether a patcher from an earlier launch is stuck here.
    public func stopSilentPatcher() async throws -> Bool { exists ? try await makeUpdater("").stopSilentPatcher() : false }

    public func stopStuckPatcher() throws -> Bool { try makeUpdater("").stopStuckPatcher() }

    // MARK: Deleting

    private static var notOwn: ServerError { ServerError(reason: "Bullroarer's folder isn't the one that the launcher made, so nothing was changed.") }

    /// Deletes everything of it, and nothing else. If that's cut short, `expire` goes on with it.
    public func delete() throws {
        guard exists, try Self.realPath(folder) == Self.realPath(folder.deletingLastPathComponent()) + "/Bullroarer",
              try !(Self.realPath(normal.gameFolder) + "/").hasPrefix(Self.realPath(folder) + "/") else { throw Self.notOwn }
        try removeTrash()
        try updates.whileGameIsUnused(processes) {
            // From here on, there's never half a game.
            try willChange()
            guard renamex_np(folder.path, trash.path, UInt32(RENAME_EXCL)) == 0 else { throw BackupError.system(Message(errno: errno)) }
        }
        note("Bullroarer's files deleted")
        // What can't be deleted now goes the next time.
        do { try removeTrash() } catch { note("Some of Bullroarer's files are still there: \(Message(error))") }
    }

    /// A link is deleted itself, and never what it leads to.
    private func removeTrash() throws {
        guard kind(of: trash) != nil else { return }
        try willChange()
        try FileManager.default.removeItem(at: trash)
    }

    /// Clears away the rest of what was deleted, and a download that nobody came back for.
    public func expire(now: Date) throws {
        try removeTrash()
        guard exists else { return }
        guard !read().isComplete else { return try data.expireDownloads(now: now) }
        let staging = data.downloads.staging, dates = ([recordFile] + Self.names(in: staging).map { staging.appending(path: $0) }).compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        if let newest = dates.max(), now.timeIntervalSince(newest) >= BackupStore.lifetime { try delete() }
    }

    /// The type of what's at this path, without following a link there.
    private func kind(of file: URL) -> mode_t? {
        var info = stat()
        return lstat(file.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private static func realPath(_ file: URL) throws -> String {
        guard let path = realpath(file.path, nil) else { throw BackupError.system(Message(errno: errno)) }
        defer { free(path) }
        return String(cString: path)
    }
}
