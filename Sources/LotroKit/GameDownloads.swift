import CryptoKit
import Foundation
import Synchronization

/// How much can still be written, counting what macOS would clear away for it.
public func freeSpace(on folder: URL) throws -> Int64 {
    try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
}

/// One of the game's files, as SSG's list describes it.
public struct GameFile: Sendable, Equatable {
    /// Inside the game folder, with forward slashes.
    let path: String
    let address: URL
    let size: Int
    let md5: String

    private static let largest = 10_000_000_000

    /// The list comes over plain HTTP, so it's believed only as far as it can be checked. `isAllowed` gets the parts of the path.
    private init?(listed name: String, from source: String, size: Int, md5: String, base: URL, where isAllowed: ([String]) -> Bool) {
        guard let parts = Self.parts(of: name[...]), let last = parts.last, (1...Self.largest).contains(size), md5.wholeMatch(of: /[0-9a-f]{32}/) != nil,
              source.hasPrefix("\\"), let sourceParts = Self.parts(of: source.dropFirst()), sourceParts.last?.lowercased() == last.lowercased(), isAllowed(parts)
        else { return nil }
        path = parts.joined(separator: "/")
        address = sourceParts.reduce(base) { $0.appending(path: $1) }
        self.size = size
        self.md5 = md5
    }

    /// This takes the language's own data file and its videos in `raw`, and nothing else. A program can never get in or out this way.
    init?(listed name: String, from source: String, size: Int, md5: String, base: URL, language: GameLanguage) {
        self.init(listed: name, from: source, size: size, md5: md5, base: base) { parts in
            let last = parts.last?.lowercased() ?? ""
            let isData = parts.count == 1 && last == language.dataFile.lowercased()
            let isVideo = parts.count > 2 && parts[0].lowercased() == "raw" && parts[1].lowercased() == language.rawValue && last.hasSuffix(".bik")
            return isData || isVideo
        }
    }

    /// This takes the data files at the top of the game folder, and nothing else.
    init?(data name: String, from source: String, size: Int, md5: String, base: URL) {
        self.init(listed: name, from: source, size: size, md5: md5, base: base) { $0.count == 1 && DataFileName($0[0]) != nil }
    }

    /// `nil` unless each part of the path is a plain name.
    private static func parts(of path: Substring) -> [String]? {
        let parts = path.split(separator: "\\", omittingEmptySubsequences: false)
        return parts.allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_. +-]*/) != nil } ? parts.map(String.init) : nil
    }
}

/// SSG's files that a new install starts from. They're months old, so the patcher has to bring them up to date.
struct GameDownloads: Sendable {
    /// For the copies that the patcher makes while it updates the new files, and so that the Mac isn't left with a full disk.
    static let spareSpace: Int64 = 5_000_000_000
    static let longestList = 5_000_000
    private static let atOnce = 4, attempts = 3
    /// The only server that's asked without encryption, because it has no valid certificate. `build-app.sh` has to allow it by name too.
    private static let host = "installer.lotro.com"

    let server: any Downloader
    /// Where downloads wait until all of them are complete. It has to be on the same disk as the game.
    let staging: URL
    let freeSpace: @Sendable () throws -> Int64
    let note: @Sendable (String) -> Void
    let pause: @Sendable (Duration) async throws -> Void

    // MARK: The list

    /// What the list says about a file. Nothing of it has been checked yet.
    struct Entry { let name, source: String?, size: Int?, md5: String?, base: URL }

    /// Everything a new install in this language has. The messages are for a server that has moved, and for a list that makes no sense.
    func list(_ language: GameLanguage, _ config: LauncherConfig, moved: Message, unreadable: Message) async throws -> [Entry] {
        guard let version = config["Game.Version"], version.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil, let address = config["URL.AkamaiDownloadURL"].flatMap(URL.init(string:)),
              ["http", "https"].contains(address.scheme), address.host == Self.host, address.port == nil, address.user == nil, address.query == nil
        else { throw ServerError(reason: moved) }
        let base = address.appending(path: version)
        var data = Data()
        do {
            let (response, content) = try await server.open(URLRequest(url: base.appending(path: "\(language.rawValue)_highres_download_list.xml")))
            guard response.statusCode == 200 else { throw ServerError(reason: unreadable) }
            for try await piece in content {
                data += piece
                guard data.count <= Self.longestList else { throw ServerError(reason: unreadable) }
            }
        } catch {
            // `URLSession` has its own error for this.
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard let entries = try? XML.parse(data).all("File") else { throw ServerError(reason: unreadable) }
        return entries.map { entry in
            Entry(name: entry.all("To").first?.stringValue, source: entry.all("From").first?.stringValue,
                  size: entry.text("Size").flatMap { Int($0) }, md5: entry.text("MD5")?.lowercased(), base: base)
        }
    }

    // MARK: Downloading

    /// The name of a download is its checksum, so files with the same content are downloaded once.
    func staged(_ file: GameFile) -> URL { staging.appending(path: file.md5) }

    /// Gets all of these files into `staging`, and returns once each of them matches the list. `tooFull` gets how much space it takes.
    /// Cancelling, or a failure, keeps what was downloaded so far for the next try.
    func fetch(_ wanted: [GameFile], as name: String, tooFull: (Int) -> Message, onProgress: @escaping @Sendable (Int) -> Void) async throws {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var folder = staging, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)

        let files = Self.different(wanted).sorted { $0.size > $1.size }, rest = remaining(wanted), needed = Int64(rest) + Self.spareSpace
        guard try freeSpace() >= needed else { throw ServerError(reason: tooFull(Int(needed))) }
        note("Downloading \(name): \(files.count) files, \(wanted.reduce(0) { $0 + $1.size }) bytes, of which \(rest) are still missing")
        let progress = SharedProgress(files.reduce(0) { $0 + $1.size }, onProgress)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = files[...]
            for file in waiting.prefix(Self.atOnce) { group.addTask { try await download(file, progress) } }
            waiting = waiting.dropFirst(Self.atOnce)
            while try await group.next() != nil {
                if let file = waiting.popFirst() { group.addTask { try await download(file, progress) } }
            }
        }
        try Task.checkCancellation()
    }

    private static func different(_ files: [GameFile]) -> [GameFile] { Array(Dictionary(files.map { ($0.md5, $0) }) { first, _ in first }.values) }

    /// How much of these isn't here yet, in bytes.
    func remaining(_ files: [GameFile]) -> Int { Self.different(files).reduce(0) { $0 + $1.size - min(size(of: staged($1)), $1.size) } }

    /// Deletes downloads that aren't for any of these, such as those of an older version.
    func removeOthers(than files: [GameFile]) throws {
        let wanted = Set(files.map(\.md5))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] where !wanted.contains(name) { try FileManager.default.removeItem(at: staging.appending(path: name)) }
    }

    /// Takes a broken connection up again where it stopped.
    private func download(_ file: GameFile, _ progress: SharedProgress) async throws {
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

    private func fetchRest(of file: GameFile, _ progress: SharedProgress) async throws {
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
        progress.set(count, for: file.md5)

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
                progress.set(count, for: file.md5)
            }
            // A cancelled task sees the end of the content, not an error.
            try Task.checkCancellation()
        }
        guard count == file.size, md5Text(checksum.finalize()) == file.md5 else {
            try FileManager.default.removeItem(at: target)
            note("A download doesn't match the list: \(file.path)")
            throw Self.wrong(file)
        }
    }

    func clear() { try? FileManager.default.removeItem(at: staging) }

    /// Clears away downloads that nobody came back for.
    func expire(now: Date) throws {
        let files = try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.contentModificationDateKey])
        guard let newest = files?.compactMap({ try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }).max(),
              now.timeIntervalSince(newest) >= BackupStore.lifetime else { return }
        try FileManager.default.removeItem(at: staging)
        note("Unfinished download deleted: \(staging.lastPathComponent)")
    }

    private func size(of file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
    }

    private static func wrong(_ file: GameFile) -> ServerError {
        ServerError(reason: "A file from SSG's server wasn't the one that its list describes, so it wasn't used.")
    }
}

/// Adds up what runs side by side, in bytes. It reports every few megabytes, and once at the end.
final class SharedProgress: Sendable {
    private let state = Mutex<(done: [String: Int], reported: Int)>(([:], 0))
    private let total: Int
    private let report: @Sendable (Int) -> Void

    init(_ total: Int, _ report: @escaping @Sendable (Int) -> Void) { (self.total, self.report) = (total, report) }

    func set(_ count: Int, for file: String) {
        state.withLock {
            $0.done[file] = count
            let sum = $0.done.values.reduce(0, +)
            guard abs(sum - $0.reported) >= 5_000_000 || sum == total else { return }
            $0.reported = sum
            report(sum)
        }
    }
}

func md5Text(_ checksum: Insecure.MD5Digest) -> String { checksum.map { String(format: "%02x", $0) }.joined() }

extension BackupStore {
    /// Keeps out this app's own updates too.
    func whileGameIsUnused<Output>(_ processes: any ProcessRunner, _ work: () throws -> Output) throws -> Output {
        let lock = try lock()
        defer { withExtendedLifetime(lock) {} }
        guard try processes.gameProcess() == .none else { throw BackupError.busy }
        return try work()
    }
}
