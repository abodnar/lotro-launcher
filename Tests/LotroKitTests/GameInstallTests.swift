import Foundation
import Testing
@testable import LotroKit

@Suite struct GameInstallTests {
    static let game = "Bottles/LOTRO/drive_c/Program Files (x86)/StandingStoneGames/The Lord of the Rings Online"
    static let wine = "CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine"

    func locate(_ folder: TemporaryFolder) throws(LocateError) -> GameInstall {
        try GameInstall.locate(crossOver: folder.url.appending(path: "CrossOver.app"), bottles: folder.url.appending(path: "Bottles"))
    }

    @Test func findsTheGameInTheBottle() throws {
        let folder = try TemporaryFolder()
        try folder.write("", to: Self.wine)
        try folder.write("", to: Self.game + "/patchclient.dll")
        let install = try locate(folder)
        #expect(install.bottleName == "LOTRO")
        #expect(install.wine.path == folder.url.appending(path: Self.wine).path)
        #expect(install.gameFolder.path == folder.url.appending(path: Self.game).path)
    }

    @Test func reportsMissingCrossOver() throws {
        let folder = try TemporaryFolder()
        try folder.write("", to: Self.game + "/patchclient.dll")
        #expect(throws: LocateError.crossOverMissing) { try locate(folder) }
    }

    @Test func reportsMissingBottle() throws {
        let folder = try TemporaryFolder()
        try folder.write("", to: Self.wine)
        #expect(throws: LocateError.bottleMissing) { try locate(folder) }
    }

    @Test func aGameFolderWithoutThePatcherIsNotAGame() throws {
        let folder = try TemporaryFolder()
        try folder.write("", to: Self.wine)
        try folder.write("", to: Self.game + "/readme.txt")
        #expect(throws: LocateError.gameMissing) { try locate(folder) }
    }

    @Test func translatesToAWindowsPath() throws {
        let install = GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: URL(filePath: "/x/" + Self.game))
        #expect(try install.windowsPath("x64/lotroclient64.exe")
            == #"C:\Program Files (x86)\StandingStoneGames\The Lord of the Rings Online\x64\lotroclient64.exe"#)
    }

    @Test func aFolderOutsideTheBottleHasNoWindowsPath() {
        let install = GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: URL(filePath: "/tmp/clone"))
        #expect(throws: (any Error).self) { try install.windowsPath("a.exe") }
    }

    /// As in a real bottle, which has the home folder as `y:` and the whole Mac as `z:`.
    @Test func aFolderOutsideTheBottleIsReachedThroughItsDrives() throws {
        let folder = try TemporaryFolder(), home = folder.url.appending(path: "Home"), drives = "Bottles/LOTRO/dosdevices"
        try folder.write("", to: Self.wine)
        try folder.write("", to: Self.game + "/patchclient.dll")
        try folder.write("", to: "Home/Library/Bullroarer/Game/a.exe")
        try folder.write("", to: drives + "/e::")
        func link(_ name: String, to target: String) throws { try FileManager.default.createSymbolicLink(atPath: folder.url.appending(path: "\(drives)/\(name)").path, withDestinationPath: target) }
        try link("c:", to: "../drive_c")
        try link("d:", to: "/Volumes/Not There")
        let install = try locate(folder).with(gameFolder: home.appending(path: "Library/Bullroarer/Game"))
        #expect(throws: (any Error).self) { try install.windowsPath("a.exe") }
        try link("z:", to: "/")
        let inside = home.resolvingSymlinksInPath().pathComponents.dropFirst().joined(separator: "\\")
        #expect(try install.windowsPath("x64/a.exe") == #"Z:\"# + inside + #"\Library\Bullroarer\Game\x64\a.exe"#)
        try link("y:", to: home.path)
        #expect(try install.windowsPath("x64/a.exe") == #"Y:\Library\Bullroarer\Game\x64\a.exe"#)
    }

    @Test func readsTheLastPlayedWorld() {
        #expect(lastPlayedWorld(preferencesINI: "[Launcher]\r\nX=1\r\n[User_1]\r\nWorldName_1=Peregrin\r\nWorldName_2=Angmar\r\n") == "Peregrin")
        #expect(lastPlayedWorld(preferencesINI: "[User_1]\r\nWorldName_2=Angmar") == nil)
    }
}
