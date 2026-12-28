import Foundation

/// Both versions of the game keep their settings in the same folder in Documents. This puts the normal game's back after a session on Bullroarer.
/// Whatever it replaces is kept as well, so nothing that either game wrote is ever lost.
public struct SharedSettings: Sendable {
    /// What the game itself writes and doesn't keep apart by server.
    static let names = ["UserPreferences.ini", "lotro.keymap"]
    static let sessionsKept = 10

    private struct Session: Codable { let date: Date, names: [String] }

    /// Called before each change to the disk, so tests can stop there as a crash would.
    enum Step { case save, open, keep, putBack, close, remove }
    var willTake: @Sendable (Step) throws -> Void = { _ in }

    private let folder, storage: URL
    private let processes: any ProcessRunner
    private let note: @Sendable (String) -> Void
    /// Exists from before Bullroarer starts until the normal settings are back.
    private var session: URL { storage.appending(path: "Bullroarer Session") }
    private var kept: URL { storage.appending(path: "Saved Game Settings") }

    /// `folder` is the game's folder in Documents, and `storage` the launcher's own.
    public init(folder: URL, storage: URL, processes: any ProcessRunner, note: @escaping @Sendable (String) -> Void = { _ in }) {
        (self.folder, self.storage, self.processes, self.note) = (folder, storage, processes, note)
    }

    /// Whether the settings in Documents may be Bullroarer's.
    public var isOpen: Bool { FileManager.default.fileExists(atPath: session.path) }

    /// Copies the normal settings. Bullroarer mustn't start if this fails.
    public func begin(now: Date) throws {
        // Settings from a session that never ended aren't the normal ones.
        try end()
        let files = FileManager.default, new = storage.appending(path: ".Bullroarer Session"), normal = new.appending(path: "Normal")
        try? files.removeItem(at: new)
        try files.createDirectory(at: normal, withIntermediateDirectories: true)
        var names: [String] = []
        for name in Self.names {
            guard let content = try content(folder.appending(path: name)) else { continue }
            try willTake(.save)
            try content.write(to: normal.appending(path: name))
            names.append(name)
        }
        try JSONEncoder().encode(Session(date: now, names: names)).write(to: new.appending(path: "session.json"))
        // It counts only once all of it is there.
        try willTake(.open)
        try files.moveItem(at: new, to: session)
        note("Normal game settings saved before Bullroarer: \(names.joined(separator: ", "))")
    }

    /// Puts the normal settings back. Without a session there's nothing to do. After a crash, doing it again is safe.
    public func end() throws {
        guard isOpen else { return }
        guard try processes.gameProcess() == .none else { throw BackupError.busy }
        let files = FileManager.default, info = try JSONDecoder().decode(Session.self, from: Data(contentsOf: session.appending(path: "session.json"))), other = session.appending(path: "Bullroarer")
        var changed: [String] = []
        for name in Self.names {
            // The person may keep the file elsewhere, with a link to it here.
            let file = folder.appending(path: name).resolvingSymlinksInPath()
            let normal = info.names.contains(name) ? try Data(contentsOf: session.appending(path: "Normal/\(name)")) : nil, current = try content(file)
            guard current != normal else { continue }
            changed.append(name)
            if let current {
                try willTake(.keep)
                try files.createDirectory(at: other, withIntermediateDirectories: true)
                try current.write(to: other.appending(path: name), options: .atomic)
            }
            try willTake(.putBack)
            if let normal {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try normal.write(to: file, options: .atomic)
            } else {
                try files.removeItem(at: file)
            }
        }
        try files.createDirectory(at: kept, withIntermediateDirectories: true)
        try willTake(.close)
        try files.moveItem(at: session, to: kept.appending(path: "Bullroarer \(timestamp(info.date))"))
        note("Normal game settings are back after Bullroarer. Changed: \(changed.isEmpty ? "none" : changed.joined(separator: ", "))")
        removeOldSessions()
    }

    private func removeOldSessions() {
        let sessions = ((try? FileManager.default.contentsOfDirectory(atPath: kept.path)) ?? []).filter { $0.hasPrefix("Bullroarer ") }.sorted(by: >)
        for name in sessions.dropFirst(Self.sessionsKept) {
            guard (try? willTake(.remove)) != nil else { return }
            try? FileManager.default.removeItem(at: kept.appending(path: name))
        }
    }

    /// `nil` only if there's no such file. One that can't be read is a problem.
    private func content(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }
}
