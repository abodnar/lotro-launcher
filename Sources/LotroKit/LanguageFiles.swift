import CryptoKit
import Foundation

/// What it takes to play in another language.
public struct LanguagePlan: Sendable, Equatable {
    public let from, to: GameLanguage
    /// Everything that the new language needs, and the part of it that isn't here yet.
    let files, missing: [GameFile]
    /// What only the old language uses.
    public let leftovers: [String]
    /// The checksum of the new language's `corestrings.dll`, or `nil` if it wouldn't tell the two apart.
    let mark: String?
    public var downloadSize: Int { missing.reduce(0) { $0 + $1.size } }
}

/// Adds a language's files to the game, and takes away those of the one before it.
/// The patcher then brings the new ones up to date. It could download them too, but it can't take up a broken download again.
public struct LanguageFiles: Sendable {
    private static let markedFile = "corestrings.dll"

    private let downloads: GameDownloads
    private let processes: any ProcessRunner
    private let gameFolder: URL
    private let backups: BackupStore
    private let keepsDownloads: Bool
    private let note: @Sendable (String) -> Void

    /// `staging` is where downloads wait until all of them are complete. It has to be on the same disk as the game.
    public init(server: any Downloader, processes: any ProcessRunner, gameFolder: URL, staging: URL, backups: BackupStore, freeSpace: @escaping @Sendable () throws -> Int64,
                keepsDownloads: Bool = false, note: @escaping @Sendable (String) -> Void = { _ in }, pause: @escaping @Sendable (Duration) async throws -> Void) {
        downloads = GameDownloads(server: server, staging: staging, freeSpace: freeSpace, note: note, pause: pause)
        self.processes = processes
        self.gameFolder = gameFolder
        self.backups = backups
        self.keepsDownloads = keepsDownloads
        self.note = note
    }

    // MARK: Planning

    public func plan(from old: GameLanguage, to new: GameLanguage, config: LauncherConfig) async throws -> LanguagePlan {
        let (oldList, newList) = (try await list(old, config), try await list(new, config))
        let shared = Set(newList.names), mark = newList.marks[Self.markedFile]
        return LanguagePlan(from: old, to: new, files: newList.files, missing: newList.files.filter { !exists($0.path) },
                            leftovers: oldList.files.map(\.path).filter { !shared.contains($0.lowercased()) },
                            mark: mark == oldList.marks[Self.markedFile] ? nil : mark)
    }

    /// The language's own files, and the names and checksums of all files in its list.
    private func list(_ language: GameLanguage, _ config: LauncherConfig) async throws -> (files: [GameFile], names: [String], marks: [String: String]) {
        let unreadable: Message = "SSG's list of files for \(language) couldn't be read."
        let entries = try await downloads.list(language, config, moved: "SSG changed where the game's files are. Use the official launcher to change the language for now.", unreadable: unreadable)
        let files = entries.compactMap { entry -> GameFile? in
            guard let name = entry.name, let source = entry.source, let size = entry.size, let md5 = entry.md5 else { return nil }
            return GameFile(listed: name, from: source, size: size, md5: md5, base: entry.base, language: language)
        }
        guard files.contains(where: { $0.path.lowercased() == language.dataFile.lowercased() }) else { throw ServerError(reason: unreadable) }
        let marks = entries.compactMap { entry in entry.name.flatMap { name in entry.md5.map { (name.lowercased(), $0) } } }
        return (files, entries.compactMap(\.name).map { $0.replacing("\\", with: "/").lowercased() }, Dictionary(marks) { first, _ in first })
    }

    // MARK: Adding

    /// Puts the missing files into the game folder once all of them are here and match the list. Nothing that's there already is replaced.
    /// Cancelling, or a failure, keeps what was downloaded so far for the next try.
    public func install(_ plan: LanguagePlan, onProgress: @escaping @Sendable (Int) -> Void) async throws {
        guard !plan.missing.isEmpty else { return }
        try await downloads.fetch(plan.missing, as: plan.to.name, tooFull: { "There isn't enough free space. \(plan.to) needs \(bytes: $0) while it's being added." }, onProgress: onProgress)
        try backups.whileGameIsUnused(processes) {
            for file in plan.missing where !exists(file.path) { try place(file) }
        }
        note("\(plan.to.name) added")
        if !keepsDownloads { downloads.clear() }
    }

    /// A clone appears all at once, takes no space, and fails if there's anything there already.
    private func place(_ file: GameFile) throws {
        guard let target = LotroKit.file(at: file.path, inside: gameFolder) else { throw ServerError(reason: "A link in the game folder leads somewhere else, so nothing was added there.") }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard clonefile(downloads.staged(file).path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 || errno == EEXIST else { throw BackupError.system(Message(errno: errno)) }
    }

    /// Clears away downloads that nobody came back for.
    public func expireDownloads(now: Date) throws { try downloads.expire(now: now) }

    // MARK: Removing

    /// Whether the patcher really changed the game to the new language. It reports success even if it ignored the language.
    /// Each language has its own `corestrings.dll`, which only the patcher replaces.
    public func isPatched(_ plan: LanguagePlan) -> Bool {
        guard let mark = plan.mark, let file = file(at: Self.markedFile, inside: gameFolder), let content = try? Data(contentsOf: file) else { return false }
        return md5Text(Insecure.MD5.hash(data: content)) == mark
    }

    /// Deletes what only the old language uses, once the new one is complete and the patcher has changed to it. Returns how many files that was.
    @discardableResult
    public func remove(_ plan: LanguagePlan) throws -> Int {
        try backups.whileGameIsUnused(processes) {
            guard isPatched(plan), plan.files.allSatisfy({ exists($0.path) }) else { throw ServerError(reason: "\(plan.to) isn't complete, so \(plan.from) stays.") }
            var removed = 0
            for path in plan.leftovers {
                guard let file = LotroKit.file(at: path, inside: gameFolder), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try FileManager.default.removeItem(at: file)
                removed += 1
            }
            note("\(plan.from.name) removed: \(removed) files")
            return removed
        }
    }

    /// Even a link that leads nowhere counts.
    private func exists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: gameFolder.appending(path: path).path)) != nil
    }
}
