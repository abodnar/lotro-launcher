import Foundation

/// The name of one of the game's data files, such as `client_mesh.dat` or `client_mesh_aux_1.datx`.
struct DataFileName {
    /// What it shares with the other files of its set, such as `client_mesh`. The patcher destroys a set that isn't replaced as a whole.
    let set: String

    init?(_ name: String) {
        guard let match = name.lowercased().wholeMatch(of: /(client_[a-z0-9_]+?)(_aux_[0-9]+)?\.datx?/) else { return nil }
        set = String(match.1)
    }

    /// Each language has a file of its own. The others are only there if the person wants them.
    func isNeeded(for language: GameLanguage) -> Bool { !set.hasPrefix("client_local_") || set == DataFileName(language.dataFile)?.set }
}

/// What a data file is for, in words that a player knows.
public enum DataKind: String, Sendable, CaseIterable {
    /// The first ones can only be partly checked, so they're the likeliest to be chosen by hand.
    case sounds, maps, texts, logic, general, landscape, animations, models, textures, highres, other

    init(_ set: String) {
        self = switch set.dropFirst("client_".count).prefix(while: { $0 != "_" }) {
        case "sound": .sounds
        case "map": .maps
        case "local": .texts
        case "gamelogic": .logic
        case "general": .general
        case "cell": .landscape
        case "anim": .animations
        case "mesh": .models
        case "surface": .textures
        case "highres": .highres
        default: .other
        }
    }

    public static func of(_ names: [String]) -> [DataKind] {
        let found = Set(names.compactMap { DataFileName($0).map { DataKind($0.set) } })
        return allCases.filter(found.contains)
    }

    /// Several of them, for people.
    public static func names(_ kinds: [DataKind]) -> Message {
        guard let first = kinds.first?.name else { return "" }
        return kinds.dropFirst().reduce(first) { "\($0), \($1.name)" }
    }

    /// What it's called in a list.
    public var name: Message {
        switch self {
        case .sounds: "Sounds"
        case .maps: "Maps"
        case .texts: "Text and voices"
        case .logic: "Game logic"
        case .general: "General data"
        case .landscape: "Landscape"
        case .animations: "Animations"
        case .models: "3D models"
        case .textures: "Textures"
        case .highres: "High-resolution textures"
        case .other: "Other data"
        }
    }
}

/// What a look at the data files found.
public struct GameDataReport: Sendable, Equatable {
    /// Missing also means empty.
    public let damaged, missing: [String]

    public init(damaged: [String] = [], missing: [String] = []) { (self.damaged, self.missing) = (damaged, missing) }
}

/// SSG's originals for whole sets of data files.
public struct RepairPlan: Sendable, Equatable {
    let files: [GameFile]
    public var names: [String] { files.map(\.path) }
    public var kinds: [DataKind] { DataKind.of(names) }
    public var downloadSize: Int { files.reduce(0) { $0 + $1.size } }
}

/// Checks the game's data files, and replaces the ones that are damaged. LOTRO's own patcher does neither.
public struct GameData: Sendable {
    private static let atOnce = 4
    /// How long a healthy game may be kept waiting for SSG's list.
    static let listPatience = Duration.seconds(10)

    let downloads: GameDownloads
    private let processes: any ProcessRunner
    private let isTestServer: Bool
    private let gameFolder: URL
    private let records: URL
    private let backups: BackupStore
    private let note: @Sendable (String) -> Void
    private let pause: @Sendable (Duration) async throws -> Void

    /// `staging` is where downloads wait until all of them are complete. It has to be on the same disk as the game. `records` remembers which files there are.
    public init(server: any Downloader, processes: any ProcessRunner, gameFolder: URL, staging: URL, records: URL, backups: BackupStore, isTestServer: Bool = false,
                freeSpace: @escaping @Sendable () throws -> Int64, note: @escaping @Sendable (String) -> Void = { _ in }, pause: @escaping @Sendable (Duration) async throws -> Void) {
        downloads = GameDownloads(server: server, staging: staging, freeSpace: freeSpace, note: note, pause: pause)
        self.processes = processes
        self.isTestServer = isTestServer
        self.gameFolder = gameFolder
        self.records = records
        self.backups = backups
        self.note = note
        self.pause = pause
    }

    // MARK: Which files there should be

    private struct Records: Codable, Equatable {
        struct List: Codable, Equatable { let version: String, names: [String] }
        /// What SSG listed for each language.
        var lists: [String: List] = [:]
        /// What was there the last time that nothing was missing.
        var seen: [String] = []
    }

    private func read() -> Records { (try? JSONDecoder().decode(Records.self, from: Data(contentsOf: records))) ?? Records() }

    /// Without the records, the list is only asked for again.
    private func change(_ work: (inout Records) -> Void) {
        let before = read()
        var new = before
        work(&new)
        guard new != before else { return }
        do { try JSONEncoder().encode(new).write(to: records, options: .atomic) } catch { note("The list of data files couldn't be saved: \(Message(error))") }
    }

    private func list(_ language: GameLanguage, _ config: LauncherConfig) async throws -> [GameFile] {
        let unreadable: Message = "SSG's list of the game's files couldn't be read."
        let moved: Message = isTestServer ? "SSG changed where Bullroarer's files are, so they can't be downloaded." : "SSG changed where the game's files are. Use the official launcher to repair the game for now."
        let entries = try await downloads.list(language, config, moved: moved, unreadable: unreadable)
        let files = try entries.filter { $0.name.flatMap(DataFileName.init)?.isNeeded(for: language) == true }.map { entry in
            // Leaving out one file would break up its set.
            guard let name = entry.name, let source = entry.source, let size = entry.size, let md5 = entry.md5,
                  let file = GameFile(data: name, from: source, size: size, md5: md5, base: entry.base) else { throw ServerError(reason: unreadable) }
            return file
        }
        guard files.contains(where: { $0.path.lowercased() == language.dataFile.lowercased() }), Set(files.map { $0.path.lowercased() }).count == files.count else { throw ServerError(reason: unreadable) }
        change { $0.lists[language.rawValue] = .init(version: config["Game.Version"] ?? "", names: files.map(\.path)) }
        return files
    }

    /// Asks SSG only if this version's list isn't known yet. If that takes too long or fails, whatever was there after the last good update has to be enough.
    private func needed(_ language: GameLanguage, _ config: LauncherConfig?) async -> [String] {
        let known = read(), seen = known.seen.filter { DataFileName($0)?.isNeeded(for: language) == true }
        var names = [language.dataFile] + seen
        if let config {
            if let list = known.lists[language.rawValue], list.version == config["Game.Version"] {
                names = list.names
            } else if let list = await listInTime(language, config) {
                names = list
            }
            // SSG's settings say whether everyone gets these. Otherwise a game can do without them, but not with only some, or once it had them.
            let highres = names.filter { DataFileName($0)?.set == "client_highres" }
            let hadSome = highres.contains { isThere($0) || seen.contains($0) }
            if config["GameClient.AlwaysPatchHighRes"]?.lowercased() != "true", !hadSome { names.removeAll(where: highres.contains) }
        }
        return Set(names).sorted()
    }

    private func listInTime(_ language: GameLanguage, _ config: LauncherConfig) async -> [String]? {
        await withTaskGroup(of: [String]?.self) { group in
            group.addTask {
                do { return try await list(language, config).map(\.path) } catch {
                    if !(error is CancellationError) { note("SSG's list of data files couldn't be loaded: \(Message(error))") }
                    return nil
                }
            }
            group.addTask {
                try? await pause(Self.listPatience)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Call before the patcher first runs, which may delete some.
    public func rememberFiles() {
        change { if $0.seen.isEmpty { $0.seen = there() } }
    }

    /// The data files that the game needs in this language but doesn't have. The patcher reports success without them, and even deletes some.
    public func missing(_ language: GameLanguage, _ config: LauncherConfig?) async -> [String] {
        let missing = await needed(language, config).filter { !isThere($0) }
        if missing.isEmpty { change { $0.seen = there() } } else { note("Data files missing: \(missing.joined(separator: ", "))") }
        return missing
    }

    /// Whether files are gone that were there after the last good update. Says so without asking anyone.
    public func hasLostFiles(_ language: GameLanguage) -> Bool {
        read().seen.contains { DataFileName($0)?.isNeeded(for: language) == true && !isThere($0) }
    }

    /// An empty file is as bad as none.
    private func isThere(_ name: String) -> Bool { size(of: name) > 0 }

    private func size(of name: String) -> Int {
        var info = stat()
        return stat(gameFolder.appending(path: name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? Int(info.st_size) : 0
    }

    private func there() -> [String] { Self.dataFiles(in: gameFolder).filter(isThere).sorted() }

    private static func dataFiles(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { DataFileName($0) != nil }
    }

    // MARK: Checking

    /// Reads the data files, and changes nothing. With `names`, only these and the rest of their sets. `onProgress` gets the bytes read, and all of them.
    public func check(_ names: [String]? = nil, _ language: GameLanguage, _ config: LauncherConfig?, onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> GameDataReport {
        let needed = if let names { names } else { await needed(language, config) }
        try Task.checkCancellation()
        // Nothing may change the files while they're read.
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        func guardFiles() throws { guard try processes.gameProcess() == .none else { throw BackupError.busy } }
        try guardFiles()
        let sets = Set(needed.compactMap { DataFileName($0)?.set }), missing = needed.filter { !isThere($0) }
        // The patcher may have added files to a set.
        let files = there().filter { DataFileName($0).map { sets.contains($0.set) } == true }.map { (name: $0, size: size(of: $0)) }.sorted { $0.size > $1.size }
        let total = files.reduce(0) { $0 + $1.size }, progress = SharedProgress(total) { onProgress($0, total) }, clock = ContinuousClock(), start = clock.now
        var damaged: [String] = [], checked = 0
        try await withThrowingTaskGroup(of: (String, Result<DataFileReader.Summary, DataFileDamage>).self) { group in
            var waiting = files[...]
            func next() {
                guard let (name, _) = waiting.popFirst() else { return }
                group.addTask {
                    do { return (name, .success(try DataFileReader.check(gameFolder.appending(path: name)) { progress.set($0, for: name) })) }
                    catch let damage as DataFileDamage { return (name, .failure(damage)) }
                }
            }
            for _ in 0..<Self.atOnce { next() }
            while let (name, result) = try await group.next() {
                try Task.checkCancellation()
                switch result {
                case .success(let summary): checked += summary.checked
                case .failure(let damage):
                    note("Damaged: \(name), \(damage)")
                    damaged.append(name)
                }
                next()
            }
        }
        // Something that was started in the meantime may have changed them.
        try guardFiles()
        note("Checked \(files.count) data files, \(total) bytes, in \(Int((clock.now - start) / .seconds(1))) s: \(damaged.count) damaged, \(missing.count) missing, \(checked) bytes with a checksum")
        return GameDataReport(damaged: damaged.sorted(), missing: missing)
    }

    // MARK: Repairing

    private static var cannotReplace: Message { "SSG doesn't offer these files on their own. Use the official launcher to repair the game." }

    /// What it takes to replace these files, which means their whole sets.
    public func plan(_ names: [String], _ language: GameLanguage, _ config: LauncherConfig) async throws -> RepairPlan {
        let sets = Set(names.compactMap { DataFileName($0)?.set })
        let files = try await list(language, config).filter { DataFileName($0.path).map { sets.contains($0.set) } == true }
        guard !sets.isEmpty, Set(files.compactMap { DataFileName($0.path)?.set }) == sets else { throw ServerError(reason: Self.cannotReplace) }
        return RepairPlan(files: files)
    }

    /// Every data file that a game in this language has.
    func everything(_ language: GameLanguage, _ config: LauncherConfig) async throws -> RepairPlan { RepairPlan(files: try await list(language, config)) }

    /// Everything that can be replaced, by kind.
    public func plans(_ language: GameLanguage, _ config: LauncherConfig) async throws -> [RepairPlan] {
        let files = Dictionary(grouping: try await list(language, config)) { DataKind.of([$0.path])[0] }
        return DataKind.allCases.compactMap { files[$0].map(RepairPlan.init) }
    }

    /// Where a file waits until it's used. `lotro-probe` puts files there that are on this Mac already.
    public func waitingPlaces(_ plan: RepairPlan) -> [String: URL] { Dictionary(uniqueKeysWithValues: plan.files.map { ($0.path, downloads.staged($0)) }) }

    /// Puts SSG's originals into the game once all of them are here and match the list. The patcher then has to bring them up to date.
    /// Cancelling, or a failure, changes nothing and keeps what was downloaded so far for the next try.
    public func install(_ plan: RepairPlan, onProgress: @escaping @Sendable (Int) -> Void) async throws {
        let sets = Set(plan.files.compactMap { DataFileName($0.path)?.set })
        func isReplaced(_ name: String) -> Bool { DataFileName(name).map { sets.contains($0.set) } == true }
        guard Self.dataFiles(in: gameFolder).filter(isReplaced).allSatisfy({ file(at: $0, inside: gameFolder) != nil }) else {
            throw ServerError(reason: "A link in the game folder leads somewhere else, so nothing was replaced.")
        }
        try await downloads.fetch(plan.files, as: plan.names.joined(separator: ", "),
                                  tooFull: { isTestServer ? "There isn't enough free space. Bullroarer needs \(bytes: $0)." : "There isn't enough free space. The repair needs \(bytes: $0) while it's running." }, onProgress: onProgress)
        try backups.whileGameIsUnused(processes) {
            try backups.replaceGame(now: .now, unchecked: plan.names) { copy in
                // An update may have added to a set, and the patcher doesn't take a mixed one.
                for name in Self.dataFiles(in: copy) where isReplaced(name) { try FileManager.default.removeItem(at: copy.appending(path: name)) }
                for file in plan.files {
                    guard clonefile(downloads.staged(file).path, copy.appending(path: file.path).path, UInt32(CLONE_NOFOLLOW)) == 0 else { throw BackupError.system(Message(errno: errno)) }
                }
            }
        }
    }

    /// Call once the replaced files are up to date and checked.
    public func finishRepair() throws {
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        try backups.forgetUnchecked()
        downloads.clear()
    }

    /// Clears away downloads that nobody came back for.
    public func expireDownloads(now: Date) throws { try downloads.expire(now: now) }
}
