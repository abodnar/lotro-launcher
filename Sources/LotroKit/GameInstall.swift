import Foundation

public enum LocateError: Error, Equatable {
    case crossOverMissing, bottleMissing, gameMissing
}

/// Where the game lives and the CrossOver tool that runs it.
public struct GameInstall: Sendable, Equatable {
    public let wine: URL
    public let bottleName: String
    public let gameFolder: URL
    /// Where the bottle is, for a game that's outside of it.
    private let bottle: URL?

    public init(wine: URL, bottleName: String, gameFolder: URL, bottle: URL? = nil) {
        self.wine = wine
        self.bottleName = bottleName
        self.gameFolder = gameFolder
        self.bottle = bottle
    }

    /// The same tool and bottle, with a game somewhere else.
    func with(gameFolder: URL) -> GameInstall { GameInstall(wine: wine, bottleName: bottleName, gameFolder: gameFolder, bottle: bottle) }

    public static func locate(crossOver: URL, bottles: URL, bottleName: String = "LOTRO") throws(LocateError) -> GameInstall {
        let files = FileManager.default
        let wine = crossOver.appending(path: "Contents/SharedSupport/CrossOver/bin/wine")
        guard files.fileExists(atPath: wine.path) else { throw .crossOverMissing }
        let bottle = bottles.appending(path: bottleName)
        guard files.fileExists(atPath: bottle.path) else { throw .bottleMissing }
        let game = bottle.appending(path: "drive_c/Program Files (x86)/StandingStoneGames/The Lord of the Rings Online")
        guard files.fileExists(atPath: game.appending(path: "patchclient.dll").path) else { throw .gameMissing }
        return GameInstall(wine: wine, bottleName: bottleName, gameFolder: game, bottle: bottle)
    }

    public struct NotInBottle: Error {}

    /// CrossOver only accepts paths that start with a drive letter for programs, not Unix ones.
    public func windowsPath(_ relative: String) throws -> String {
        let parts = gameFolder.pathComponents, inside = relative.split(separator: "/").map(String.init)
        if let drive = parts.firstIndex(of: "drive_c") { return (["C:"] + parts[(drive + 1)...] + inside).joined(separator: "\\") }
        guard let (letter, rest) = drive(for: gameFolder) else { throw NotInBottle() }
        return ([letter] + rest + inside).joined(separator: "\\")
    }

    /// A bottle's drives are links to folders, such as `y:` to the home folder and `z:` to the whole Mac. This finds the closest one.
    private func drive(for folder: URL) -> (letter: String, rest: ArraySlice<String>)? {
        guard let links = bottle?.appending(path: "dosdevices"), let names = try? FileManager.default.contentsOfDirectory(atPath: links.path) else { return nil }
        let parts = folder.resolvingSymlinksInPath().pathComponents
        return names.filter { $0.wholeMatch(of: /[A-Za-z]:/) != nil }.sorted().compactMap { name in
            let root = links.appending(path: name).resolvingSymlinksInPath().pathComponents
            return parts.starts(with: root) ? (name.uppercased(), parts.dropFirst(root.count)) : nil
        }.min { $0.rest.count < $1.rest.count }
    }
}

/// Where a file in the game folder is, or `nil` if a link on the way would lead somewhere else.
func file(at path: String, inside gameFolder: URL) -> URL? {
    var place = gameFolder
    for part in path.split(separator: "/") {
        place.append(path: String(part))
        var info = stat()
        if lstat(place.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK { return nil }
    }
    return place
}

/// The most recent world recorded by the official launcher, such as `Peregrin`.
public func lastPlayedWorld(preferencesINI: String) -> String? {
    for line in preferencesINI.split(whereSeparator: \.isNewline) where line.hasPrefix("WorldName_1=") {
        let name = line.dropFirst("WorldName_1=".count).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
    return nil
}
