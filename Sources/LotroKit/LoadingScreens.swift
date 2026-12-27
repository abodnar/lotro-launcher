import Foundation

/// Keeps the pictures the game shows while loading up to date. The patcher leaves them to the official launcher, which fetches them all every time.
public struct LoadingScreens: Sendable {
    /// What was installed, so the server can be asked whether it has anything newer.
    private struct Record: Codable, Equatable {
        var tag: String, size: Int, modified: Date
    }

    private struct Picture: Sendable {
        let path: String, address: URL
    }

    private static let sizeLimit = 20_000_000

    private let http: any HTTP
    private let gameFolder: URL
    private let backups: BackupStore
    private let records: URL

    public init(http: any HTTP, gameFolder: URL, backups: BackupStore, records: URL) {
        self.http = http
        self.gameFolder = gameFolder
        self.backups = backups
        self.records = records
    }

    /// Returns how many pictures were replaced. One that can't be fetched is left as it is.
    public func refresh(list: URL) async throws -> Int {
        let (data, response) = try await http.send(URLRequest(url: try secured(list)))
        guard response.statusCode == 200 else { throw ServerError(reason: "The list of loading screens couldn't be read.") }
        let pictures = try XML.parse(data).all("File").compactMap(picture)
        var known = (try? JSONDecoder().decode([String: Record].self, from: Data(contentsOf: records))) ?? [:]

        let current = known
        let fetched = await withTaskGroup(of: (Picture, Data, String?)?.self) { group -> [(Picture, Data, String?)] in
            for picture in pictures { group.addTask { await fetch(picture, known: current[picture.path]) } }
            var new: [(Picture, Data, String?)] = []
            for await result in group { if let result { new.append(result) } }
            return new
        }
        guard !fetched.isEmpty else { return 0 }

        // Held only while writing, so a slow download can't get in the way of an update.
        let lock = try backups.lock()
        defer { withExtendedLifetime(lock) {} }
        var written = 0
        for (picture, image, tag) in fetched {
            guard let file = destination(picture.path) else { continue }
            if (try? Data(contentsOf: file)) != image {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try image.write(to: file, options: .atomic)
                written += 1
            }
            known[picture.path] = tag.flatMap { record(of: file, tag: $0) }
        }
        try JSONEncoder().encode(known).write(to: records, options: .atomic)
        return written
    }

    private func fetch(_ picture: Picture, known: Record?) async -> (Picture, Data, String?)? {
        var request = URLRequest(url: picture.address)
        // The tag counts only while the picture here is still the one it came with.
        if let known, let file = destination(picture.path), record(of: file, tag: known.tag) == known {
            request.setValue(known.tag, forHTTPHeaderField: "If-None-Match")
        }
        guard let (data, response) = try? await http.send(request), response.statusCode == 200,
              data.starts(with: [0xFF, 0xD8]), data.count <= Self.sizeLimit
        else { return nil }
        return (picture, data, response.value(forHTTPHeaderField: "ETag"))
    }

    /// Accepts only English JPEGs from SSG that belong in the game's `raw/en` folder.
    private func picture(_ element: XMLElement) -> Picture? {
        guard let name = element.text("FileName"), let address = element.text("DownloadUrl").flatMap(URL.init(string:)).flatMap({ try? secured($0) }) else { return nil }
        let parts = name.split(separator: "\\", omittingEmptySubsequences: false)
        guard parts.count > 2, parts[0].lowercased() == "raw", parts[1].lowercased() == "en", name.lowercased().hasSuffix(".jpg"),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") && !$0.contains(":") })
        else { return nil }
        let path = parts.joined(separator: "/")
        return destination(path) == nil ? nil : Picture(path: path, address: address)
    }

    /// `nil` if a link would lead somewhere else.
    private func destination(_ path: String) -> URL? {
        let file = gameFolder.resolvingSymlinksInPath().appending(path: path)
        return file.resolvingSymlinksInPath().path == file.path ? file : nil
    }

    private func record(of file: URL, tag: String) -> Record? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attributes[.size] as? Int, let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return Record(tag: tag, size: size, modified: modified)
    }
}
