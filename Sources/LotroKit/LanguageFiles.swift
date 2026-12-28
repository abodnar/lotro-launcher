import CryptoKit
import Foundation
import Synchronization

/// How much can still be written, counting what macOS would clear away for it.
public func freeSpace(on folder: URL) throws -> Int64 {
    try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
}

/// One of a language's files, as SSG's list describes it.
public struct GameFile: Sendable, Equatable {
    /// Inside the game folder, with forward slashes.
    let path: String
    let address: URL
    let size: Int
    let md5: String

    private static let largest = 10_000_000_000

    /// The list comes over plain HTTP, so it's believed only as far as it can be checked. This takes the language's own data file
    /// and its videos in `raw`, and nothing else. A program can never get in or out this way.
    init?(listed name: String, from source: String, size: Int, md5: String, base: URL, language: GameLanguage) {
        guard let parts = Self.parts(of: name[...]), let last = parts.last, (1...Self.largest).contains(size), md5.wholeMatch(of: /[0-9a-f]{32}/) != nil,
              source.hasPrefix("\\"), let sourceParts = Self.parts(of: source.dropFirst()), sourceParts.last?.lowercased() == last.lowercased()
        else { return nil }
        let isData = parts.count == 1 && last.lowercased() == language.dataFile.lowercased()
        let isVideo = parts.count > 2 && parts[0].lowercased() == "raw" && parts[1].lowercased() == language.rawValue && last.lowercased().hasSuffix(".bik")
        guard isData || isVideo else { return nil }
        path = parts.joined(separator: "/")
        address = sourceParts.reduce(base) { $0.appending(path: $1) }
        self.size = size
        self.md5 = md5
    }

    /// `nil` unless each part of the path is a plain name.
    private static func parts(of path: Substring) -> [String]? {
        let parts = path.split(separator: "\\", omittingEmptySubsequences: false)
        return parts.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_. +-]*/) != nil } ? parts.map(String.init) : nil
    }
}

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
    /// For the copies that the patcher makes while it updates the new files, and so that the Mac isn't left with a full disk.
    static let spareSpace: Int64 = 5_000_000_000
    static let longestList = 5_000_000
    private static let atOnce = 4, attempts = 3
    private static let markedFile = "corestrings.dll"
    /// The only server that's asked without encryption, because it has no valid certificate. `build-app.sh` has to allow it by name too.
    private static let host = "installer.lotro.com"

    private let server: any Downloader
    private let processes: any ProcessRunner
    private let gameFolder: URL
    private let staging: URL
    private let backups: BackupStore
    private let freeSpace: @Sendable () throws -> Int64
    private let keepsDownloads: Bool
    private let note: @Sendable (String) -> Void
    private let pause: @Sendable (Duration) async throws -> Void

    /// `staging` is where downloads wait until all of them are complete. It has to be on the same disk as the game.
    public init(server: any Downloader, processes: any ProcessRunner, gameFolder: URL, staging: URL, backups: BackupStore, freeSpace: @escaping @Sendable () throws -> Int64,
                keepsDownloads: Bool = false, note: @escaping @Sendable (String) -> Void = { _ in }, pause: @escaping @Sendable (Duration) async throws -> Void) {
        self.server = server
        self.processes = processes
        self.gameFolder = gameFolder
        self.staging = staging
        self.backups = backups
        self.freeSpace = freeSpace
        self.keepsDownloads = keepsDownloads
        self.note = note
        self.pause = pause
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
        let unreadable = ServerError(reason: "SSG's list of files for \(language.name) couldn't be read.")
        guard let version = config["Game.Version"], version.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil, let address = config["URL.AkamaiDownloadURL"].flatMap(URL.init(string:)),
              ["http", "https"].contains(address.scheme), address.host == Self.host, address.port == nil, address.user == nil, address.query == nil
        else { throw ServerError(reason: "SSG changed where the game's files are. Use the official launcher to change the language for now.") }
        let base = address.appending(path: version)
        let (response, content) = try await server.open(URLRequest(url: base.appending(path: "\(language.rawValue)_highres_download_list.xml")))
        guard response.statusCode == 200 else { throw unreadable }
        var data = Data()
        for try await piece in content {
            data += piece
            guard data.count <= Self.longestList else { throw unreadable }
        }
        try Task.checkCancellation()
        guard let entries = try? XML.parse(data).all("File") else { throw unreadable }
        let names = entries.compactMap { $0.all("To").first?.stringValue }
        let files = entries.compactMap { entry -> GameFile? in
            guard let name = entry.all("To").first?.stringValue, let source = entry.all("From").first?.stringValue,
                  let size = entry.text("Size").flatMap({ Int($0) }), let md5 = entry.text("MD5")?.lowercased() else { return nil }
            return GameFile(listed: name, from: source, size: size, md5: md5, base: base, language: language)
        }
        guard files.contains(where: { $0.path.lowercased() == language.dataFile.lowercased() }) else { throw unreadable }
        let marks = entries.compactMap { entry in entry.text("To").flatMap { name in entry.text("MD5").map { (name.lowercased(), $0.lowercased()) } } }
        return (files, names.map { $0.replacing("\\", with: "/").lowercased() }, Dictionary(marks) { first, _ in first })
    }

    // MARK: Adding

    /// Puts the missing files into the game folder once all of them are here and match the list. Nothing that's there already is replaced.
    /// Cancelling, or a failure, keeps what was downloaded so far for the next try.
    public func install(_ plan: LanguagePlan, onProgress: @escaping @Sendable (Int) -> Void) async throws {
        guard !plan.missing.isEmpty else { return }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var folder = staging, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)

        // The name of a download is its checksum, so files with the same content are downloaded once.
        let files = Dictionary(plan.missing.map { ($0.md5, $0) }) { first, _ in first }.values.sorted { $0.size > $1.size }
        let here = Dictionary(uniqueKeysWithValues: files.map { ($0.md5, size(of: staged($0))) })
        let needed = files.reduce(0) { $0 + Int64($1.size - min(here[$1.md5] ?? 0, $1.size)) } + Self.spareSpace
        guard try freeSpace() >= needed else {
            throw ServerError(reason: "There isn't enough free space. \(plan.to.name) needs \(needed.formatted(.byteCount(style: .file))) while it's being added.")
        }
        note("Downloading \(plan.to.name): \(files.count) files, \(plan.downloadSize) bytes, of which \(here.values.reduce(0, +)) are here already")
        let progress = Progress(files, onProgress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = files[...]
            for file in waiting.prefix(Self.atOnce) { group.addTask { try await download(file, progress) } }
            waiting = waiting.dropFirst(Self.atOnce)
            while try await group.next() != nil {
                if let file = waiting.popFirst() { group.addTask { try await download(file, progress) } }
            }
        }
        try Task.checkCancellation()
        try whileGameIsUnused {
            for file in plan.missing where !exists(file.path) { try place(file) }
        }
        note("\(plan.to.name) added")
        if !keepsDownloads { try? FileManager.default.removeItem(at: staging) }
    }

    /// Takes a broken connection up again where it stopped.
    private func download(_ file: GameFile, _ progress: Progress) async throws {
        var failures = 0
        while true {
            let before = size(of: staged(file))
            do {
                return try await fetchRest(of: file, progress)
            } catch let error as URLError {
                // `URLSession` has its own error for this.
                try Task.checkCancellation()
                failures = size(of: staged(file)) > before ? 1 : failures + 1
                note("A download broke off: \(file.path), \(error.code.rawValue)")
                guard failures < Self.attempts else { throw error }
                try await pause(.seconds(5))
            }
        }
    }

    private func fetchRest(of file: GameFile, _ progress: Progress) async throws {
        let target = staged(file)
        if !FileManager.default.fileExists(atPath: target.path) { FileManager.default.createFile(atPath: target.path, contents: nil) }
        let output = try FileHandle(forUpdating: target)
        defer { try? output.close() }
        var checksum = Insecure.MD5(), count = 0
        while count <= file.size, let piece = try autoreleasepool(invoking: { try output.read(upToCount: 4 << 20) }), !piece.isEmpty {
            try Task.checkCancellation()
            checksum.update(data: piece)
            count += piece.count
        }
        if count > file.size { (checksum, count) = (Insecure.MD5(), 0) }
        try output.truncate(atOffset: UInt64(count))
        progress.set(count, for: file)

        if count < file.size {
            var request = URLRequest(url: file.address)
            if count > 0 { request.setValue("bytes=\(count)-", forHTTPHeaderField: "Range") }
            let (response, content) = try await server.open(request)
            if count > 0, response.statusCode == 200 {
                // The server sends all of it again.
                (checksum, count) = (Insecure.MD5(), 0)
                try output.truncate(atOffset: 0)
            } else {
                let isRest = response.statusCode == 206 && response.value(forHTTPHeaderField: "Content-Range") == "bytes \(count)-\(file.size - 1)/\(file.size)"
                guard count > 0 ? isRest : response.statusCode == 200 else { throw Self.wrong(file) }
            }
            for try await piece in content {
                guard count + piece.count <= file.size else { break }
                try output.write(contentsOf: piece)
                checksum.update(data: piece)
                count += piece.count
                progress.set(count, for: file)
            }
            // A cancelled task sees the end of the content, not an error.
            try Task.checkCancellation()
        }
        guard count == file.size, Self.text(checksum.finalize()) == file.md5 else {
            try FileManager.default.removeItem(at: target)
            note("A download doesn't match the list: \(file.path)")
            throw Self.wrong(file)
        }
    }

    /// A clone appears all at once, takes no space, and fails if there's anything there already.
    private func place(_ file: GameFile) throws {
        guard let target = LotroKit.file(at: file.path, inside: gameFolder) else { throw ServerError(reason: "A link in the game folder leads somewhere else, so nothing was added there.") }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard clonefile(staged(file).path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 || errno == EEXIST else { throw BackupError.system(String(cString: strerror(errno))) }
    }

    /// Clears away downloads that nobody came back for.
    public func expireDownloads(now: Date) throws {
        let files = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.contentModificationDateKey])
        guard let newest = files?.compactMap({ try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }).max(),
              now.timeIntervalSince(newest) >= BackupStore.lifetime else { return }
        try FileManager.default.removeItem(at: staging)
        note("Unfinished language download deleted")
    }

    // MARK: Removing

    /// Whether the patcher really changed the game to the new language. It reports success even if it ignored the language.
    /// Each language has its own `corestrings.dll`, which only the patcher replaces.
    public func isPatched(_ plan: LanguagePlan) -> Bool {
        guard let mark = plan.mark, let file = file(at: Self.markedFile, inside: gameFolder), let content = try? Data(contentsOf: file) else { return false }
        return Self.text(Insecure.MD5.hash(data: content)) == mark
    }

    /// Deletes what only the old language uses, once the new one is complete and the patcher has changed to it. Returns how many files that was.
    @discardableResult
    public func remove(_ plan: LanguagePlan) throws -> Int {
        try whileGameIsUnused {
            guard isPatched(plan), plan.files.allSatisfy({ exists($0.path) }) else { throw ServerError(reason: "\(plan.to.name) isn't complete, so \(plan.from.name) stays.") }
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

    // MARK: Helpers

    /// Keeps out this app's own updates too.
    private func whileGameIsUnused<Output>(_ work: () throws -> Output) throws -> Output {
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        guard try processes.gameProcess() == .none else { throw BackupError.busy }
        return try work()
    }

    private func staged(_ file: GameFile) -> URL { staging.appending(path: file.md5) }

    private func size(of file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    }

    /// Even a link that leads nowhere counts.
    private func exists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: gameFolder.appending(path: path).path)) != nil
    }

    private static func text(_ checksum: Insecure.MD5Digest) -> String { checksum.map { String(format: "%02x", $0) }.joined() }

    private static func wrong(_ file: GameFile) -> ServerError {
        ServerError(reason: "A file from SSG's server wasn't the one that its list describes, so it wasn't used.")
    }

    /// Adds up the downloads that run side by side. It reports every few megabytes, and once at the end.
    private final class Progress: Sendable {
        private let state: Mutex<(done: [String: Int], reported: Int)>
        private let total: Int
        private let report: @Sendable (Int) -> Void

        init(_ files: [GameFile], _ report: @escaping @Sendable (Int) -> Void) {
            state = Mutex(([:], 0))
            total = files.reduce(0) { $0 + $1.size }
            self.report = report
        }

        func set(_ count: Int, for file: GameFile) {
            state.withLock {
                $0.done[file.md5] = count
                let sum = $0.done.values.reduce(0, +)
                guard abs(sum - $0.reported) >= 5_000_000 || sum == total else { return }
                $0.reported = sum
                report(sum)
            }
        }
    }
}
