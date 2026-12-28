import Foundation

/// A language that the game itself comes in.
public enum GameLanguage: String, Sendable, CaseIterable {
    case english = "en", german = "de", french = "fr"

    /// What the patcher, the game and the game's own files call it.
    var gameName: String {
        switch self {
        case .english: "English"
        case .german: "DE"
        case .french: "FR"
        }
    }

    /// Its name in the log. A `Message` says it in the Mac's language.
    public var name: String {
        switch self {
        case .english: "English"
        case .german: "German"
        case .french: "French"
        }
    }

    /// Its name for the people who speak it.
    public var ownName: String {
        switch self {
        case .english: "English"
        case .german: "Deutsch"
        case .french: "Français"
        }
    }

    /// Holds the game's text and voices.
    var dataFile: String { "client_local_\(gameName).dat" }

    public static func installed(in gameFolder: URL) -> [GameLanguage] {
        allCases.filter { FileManager.default.fileExists(atPath: gameFolder.appending(path: $0.dataFile).path) }
    }
}

/// Keeps a copy of the game's settings from before it's played in another language. The original is only read.
public func saveCopy(ofPreferences original: URL, before language: GameLanguage, in folder: URL, now: Date) throws {
    let files = FileManager.default
    guard files.fileExists(atPath: original.path) else { return }
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    try files.copyItem(at: original, to: folder.appending(path: "UserPreferences before \(language.name) \(timestamp(now)).ini"))
}
