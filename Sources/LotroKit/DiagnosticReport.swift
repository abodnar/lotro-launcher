import Foundation

/// Gathers what's needed to explain a problem into one zip file, for the person to share if they want to.
public struct DiagnosticReport: Sendable {
    /// The game and the official launcher keep logs in the same place, but those may name the account.
    static let patcherLogs = ["PatchClient.log", "PatchClient.1.old", "SelfPatch.log"]
    static let longest = 2_000_000

    private let folder: URL
    private let gameFolder: URL?
    private let log: ActivityLog
    private let about: String

    /// `folder` is where the app keeps its files.
    public init(folder: URL, gameFolder: URL?, log: ActivityLog, about: String) {
        self.folder = folder
        self.gameFolder = gameFolder
        self.log = log
        self.about = about
    }

    public func save(to destination: URL) throws {
        let files = FileManager.default
        let work = files.temporaryDirectory.appending(path: "report-\(UUID().uuidString)")
        defer { try? files.removeItem(at: work) }
        let content = work.appending(path: "LOTRO Launcher Report"), zip = work.appending(path: "report.zip")
        try write(to: content)
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noacl", "--keepParent", content.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
        try files.moveItem(at: zip, to: destination)
    }

    func write(to content: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: content, withIntermediateDirectories: true)
        try log.clean(about).write(to: content.appending(path: "About.txt"), atomically: true, encoding: .utf8)
        let logs = folder.appending(path: "Logs"), runs = logs.appending(path: Updater.runsFolder)
        for name in ["activity.log", "activity.old.log", "patcher.log"] { try add(logs.appending(path: name), to: content) }
        try add(folder.appending(path: "Backups/state.json"), to: content)
        for name in (try? files.contentsOfDirectory(atPath: runs.path)) ?? [] where name.hasSuffix(".log") {
            try add(runs.appending(path: name), to: content.appending(path: Updater.runsFolder))
        }
        for source in bottleLogFolders() {
            for name in Self.patcherLogs { try add(source.appending(path: name), to: content.appending(path: "LOTRO's own logs")) }
        }
    }

    /// Copies the end of a text file, without anything private. A missing one is left out.
    private func add(_ file: URL, to folder: URL) throws {
        guard let data = try? Data(contentsOf: file) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = log.clean(String(decoding: data.suffix(Self.longest), as: UTF8.self))
        try text.write(to: folder.appending(path: file.lastPathComponent), atomically: true, encoding: .utf8)
    }

    private func bottleLogFolders() -> [URL] {
        guard let parts = gameFolder?.pathComponents, let drive = parts.firstIndex(of: "drive_c") else { return [] }
        let users = URL(filePath: NSString.path(withComponents: Array(parts[...drive]))).appending(path: "users")
        return ((try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? []).map {
            users.appending(path: "\($0)/Local Settings/Application Data/The Lord of the Rings Online")
        }
    }
}
