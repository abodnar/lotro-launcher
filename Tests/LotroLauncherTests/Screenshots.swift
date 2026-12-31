import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// Draws every state of the window for a person to look at. Runs only when asked:
/// `SCREENSHOTS=/some/folder BANNER=/some/image.png swift test --filter Screenshots`
/// For another language, `scripts/test-in-app.sh de Screenshots` in place of `swift test`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["SCREENSHOTS"] != nil)) struct Screenshots {
    @Test func everyState() async throws {
        let environment = ProcessInfo.processInfo.environment, folder = URL(filePath: environment["SCREENSHOTS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var progress = PatchProgress(), data = PatchProgress()
        (progress.filesDone, progress.filesTotal, progress.bytesTotal) = (2, 12, 230_000_000)
        (data.dataPatches, data.bytesTotal) = (40, 1_200_000_000)
        var downloading = data, installing = data
        downloading.dataDownloaded = 13
        var stuck = downloading
        stuck.isStuck = true
        (installing.stepsDone, installing.stepsTotal) = (30, 40)
        let states: [(String, LauncherModel.Phase)] = [
            ("ready", .ready), ("signin", .needsSignIn(message: nil)), ("rejected", .needsSignIn(message: "The username or password is incorrect.")),
            ("checking", .checking), ("available", .updateAvailable), ("updating", .updating(progress)), ("updating-data", .updating(data)), ("downloading-data", .updating(downloading)), ("installing-data", .updating(installing)), ("stuck", .updating(stuck)),
            ("failed", .updateFailed("The last update didn't finish, so the game may be damaged.")), ("restoring", .restoring), ("signing-in", .signingIn),
            ("subscriptions", .chooseSubscription([.init(id: "1", title: "First"), .init(id: "2", title: "Second", standing: .suspended)])), ("queued", .queued(position: 1204)),
            ("starting", .starting), ("playing", .playing), ("busy", .busy(.officialLauncher)), ("offline", .offline), ("silent", .patchServerSilent),
            ("error", .error("\("Peregrin [RP]") isn't available right now.")), ("missing", .missing(.crossOverMissing)), ("missing-game", .missing(.gameMissing)),
            // The longest ones.
            ("error-long", .error("LOTRO's login queue turned the request away. The world may be closed, or there were too many sign-ins in a short time. Try again in a few minutes.")),
            ("failed-long", .updateFailed("The patch server couldn't be reached, and the last update didn't finish.")), ("rejected-long", .needsSignIn(message: LauncherModel.message(for: LoginError.badReply))), ("busy-long", .busy(.patcher)),
            ("language", .downloadingLanguage(.german, done: 1_200_000_000, total: 4_616_670_872)), ("language-checking", .downloadingLanguage(.german, done: 1, total: 1)),
            ("language-space", .languageFailed(.german, "There isn't enough free space. \(GameLanguage.german) needs \(bytes: 9_620_000_000) while it's being added.")),
            ("language-failed", .languageFailed(.german, Message(URLError(.networkConnectionLost)))), ("language-unproven", .languageFailed(.german, LauncherModel.notPatched(.german))),
            ("files-checking", .checkingFiles(done: 12_400_000_000, total: 47_100_000_000, isAfterRepair: false)), ("files-rechecking", .checkingFiles(done: 1_400_000_000, total: 6_200_000_000, isAfterRepair: true)),
            ("files-fine", .filesInOrder), ("files-damaged", .filesBroken(FileDamage(damaged: ["client_cell_6.dat"], downloadSize: 144_703_488))),
            ("files-damaged-long", .filesBroken(FileDamage(damaged: ["client_highres.dat", "client_sound.dat", "client_local_English.dat", "client_anim.dat", "client_mesh.dat"], downloadSize: 30_000_000_000))),
            ("files-missing", .filesBroken(FileDamage(missing: ["client_mesh.dat", "client_mesh_aux_1.datx"], downloadSize: 5_964_300_288))),
            ("files-missing-offline", .filesBroken(FileDamage(missing: ["client_mesh.dat"], problem: Message(URLError(.notConnectedToInternet))))),
            ("files-downloading", .downloadingFiles(done: 1_200_000_000, total: 5_964_300_288)), ("files-repaired", .repaired),
            ("files-failed", .repairFailed("There isn't enough free space. The repair needs \(bytes: 10_960_000_000) while it's running.")), ("files-interrupted", .updateFailed("The last repair didn't finish. Try again to resume it.")),
        ]
        let tests = LauncherModelTests()
        tests.outside.backup.kept = .init(folder: "f", inode: 1, date: .now)
        tests.settings.lastWorld = "Peregrin"
        let feed = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../LotroKitTests/Fixtures/news.xml")
        tests.outside.news = try parseNews(Data(contentsOf: feed))
        let model = await tests.opened()
        if let path = environment["BANNER"], let banner = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            BannerView.sample = BannerView.trimmed(banner)
        }
        // Window captures leave out the blur.
        let banner = ImageRenderer(content: BannerView(source: nil, target: nil).frame(width: 304, height: 540))
        banner.scale = 2
        try write(NSBitmapImageRep(cgImage: #require(banner.cgImage)), to: folder.appending(path: "banner.png"))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name, phase) in states {
                model.show(phase)
                try await draw(MainView(model: model), appearance, to: folder.appending(path: "\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
            for (name, early, isSignedOut) in [("early-play", LauncherModel.Early.idle, false), ("early-waiting", .waiting, false), ("early-signin", .idle, true)] {
                model.show(.checking, early: early, isSignedOut: isSignedOut)
                try await draw(MainView(model: model), appearance, to: folder.appending(path: "\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
            model.show(.ready)
            try await draw(SettingsView(model: model, settings: model.settings), appearance, to: folder.appending(path: "settings-\(appearance == .aqua ? "light" : "dark").png"))
        }
        try await drawAccounts(in: folder)
        try await drawQuestions(in: folder)
        try await drawWorldStatus(in: folder)
        try await drawBullroarer(in: folder)
        if BannerView.sample != nil { try await drawForReadme(model, in: folder) }
    }

    /// Adding an account, and what changes with two. Open menus can't be drawn.
    private func drawAccounts(in folder: URL) async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let tests = LauncherModelTests(), suffix = appearance == .aqua ? "light" : "dark"
            tests.outside.logins = [Credentials(username: "ringbearer", password: "1"), Credentials(username: "samwise", password: "2")]
            let model = await tests.opened()
            func draw(_ name: String) async throws { try await self.draw(MainView(model: model), appearance, to: folder.appending(path: "account-\(name)-\(suffix).png")) }
            try await draw("first")
            model.addAccount()
            try await draw("adding")
            tests.outside.loginError = .rejected(message: "The username or password is incorrect.")
            await model.signIn(username: "someone", password: "x", remember: true)
            try await draw("adding-rejected")
            // The widest the buttons get.
            tests.settings[model.accounts[0].id].world = model.selectedWorld?.id
            model.signInName = "ringbearer"
            try await draw("adding-saved")
            model.cancelAdding()
            model.switchAccount(to: model.accounts[1])
            try await draw("second")
            try await self.draw(SettingsView(model: model, settings: model.settings), appearance, to: folder.appending(path: "account-settings-\(suffix).png"))
        }
    }

    private func drawQuestions(in folder: URL) async throws {
        let file = try #require(GameFile(listed: "client_local_DE.dat", from: #"\client_local_DE.dat"#, size: 4_616_670_872, md5: String(repeating: "0", count: 32),
                                         base: URL(string: "http://installer.lotro.com/")!, language: .german))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let sizes = [("client_sound.dat", 8_189_378_560), ("client_map_1.dat", 162_529_280), ("client_highres.dat", 13_485_736_960)]
            let choices = sizes.compactMap { name, size in GameFile(data: name, from: #"\"# + name, size: size, md5: String(repeating: "0", count: 32), base: URL(string: "http://installer.lotro.com/")!) }.map { RepairPlan(files: [$0]) }
            let language = languageQuestion(LanguagePlan(from: .english, to: .german, files: [file], missing: [file], leftovers: [], mark: nil))
            let alert = alertWindow(NewsItem(id: "a", title: "Game Worlds Unavailable", link: URL(string: "https://www.lotro.com")!, date: .now,
                                             summary: "The game worlds are closed for emergency maintenance. We expect them back at 6:00 PM Eastern.", category: "high"))
            for (name, question) in [("language", language), ("alert", alert), ("replace", replaceQuestion(choices).question)] { try await draw(question, appearance, to: folder.appending(path: "\(name)-question-\(appearance == .aqua ? "light" : "dark").png")) }
        }
    }

    private func draw(_ question: NSAlert, _ appearance: NSAppearance.Name, to file: URL) async throws {
        let window = question.window
        window.appearance = NSAppearance(named: appearance)
        question.layout()
        // It takes on the appearance only once it's on a screen.
        window.setFrameOrigin(CGPoint(x: -5000, y: -5000))
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let view = try #require(window.contentView), panel = NSBox(frame: view.bounds)
        // The panel's own background isn't part of the view.
        (panel.boxType, panel.borderWidth, panel.fillColor) = (.custom, 0, .windowBackgroundColor)
        view.addSubview(panel, positioned: .below, relativeTo: view.subviews.first)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try write(bitmap, to: file)
    }

    /// The states of a chosen world that isn't simply online.
    private func drawWorldStatus(in folder: URL) async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            func draw(_ model: LauncherModel, _ name: String) async throws {
                try await self.draw(MainView(model: model), appearance, to: folder.appending(path: "world-\(name)-\(appearance == .aqua ? "light" : "dark").png"))
            }
            func tests() -> LauncherModelTests {
                let tests = LauncherModelTests()
                tests.settings.lastWorld = "Peregrin"
                tests.outside.available = ["Sting"]
                return tests
            }
            func opened(_ tests: LauncherModelTests) async -> LauncherModel {
                let model = await tests.opened()
                await model.telling?.value
                return model
            }
            let alert = tests()
            alert.outside.available = ["Sting", "Peregrin"]
            alert.outside.news = [NewsItem(id: "a", title: "Game Worlds Unavailable", link: URL(string: "https://www.lotro.com")!, date: .now, summary: "The game worlds are closed for emergency maintenance.", category: "high"),
                                  NewsItem(id: "b", title: "LOTRO Sales", link: URL(string: "https://www.lotro.com")!, date: .now, summary: "Here are this week's sales!")]
            // Its sheet would cover the rest.
            alert.settings.readAlerts = ["a"]
            try await draw(await opened(alert), "alert")
            let down = tests()
            try await draw(await opened(down), "down")
            down.outside.saved = nil
            try await draw(await opened(down), "down-signin")
            let refused = tests()
            refused.outside.allowsNotifications = false
            try await draw(await opened(refused), "refused")
            let off = tests()
            off.settings.tellsWhenBack = false
            try await draw(await opened(off), "down-untold")
            let unknown = tests()
            unknown.outside.unreadable = ["Peregrin [RP]"]
            try await draw(await opened(unknown), "unknown")
            let servers = tests()
            servers.outside.serverProblem = ServerError(reason: "503")
            try await draw(await opened(servers), "servers-down")
            let patching = tests()
            patching.outside.results = [.offline]
            try await draw(await opened(patching), "down-patch-silent")
        }
    }

    /// The states of SSG's test server. `scripts/test-in-app.sh de Screenshots/bullroarer` draws only these.
    @Test func bullroarer() async throws {
        let environment = ProcessInfo.processInfo.environment, folder = URL(filePath: environment["SCREENSHOTS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let path = environment["BANNER"], let banner = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) { BannerView.sample = BannerView.trimmed(banner) }
        try await drawBullroarer(in: folder)
    }

    private func drawBullroarer(in folder: URL) async throws {
        let tests = LauncherModelTests()
        tests.outside.testServer.exists = true
        let model = await tests.opened()
        await model.lookAtBullroarer(ifOlderThan: 0)
        await model.chooseWorld("Bullroarer")
        await model.loadingNews?.value
        let size = 46_632_271_872
        func plan(_ reason: BullroarerPlan.Reason, _ download: Int) -> BullroarerPlan { BullroarerPlan(reason: reason, files: RepairPlan(files: []), downloadSize: download) }
        var progress = PatchProgress()
        (progress.filesDone, progress.filesTotal, progress.bytesTotal) = (2, 15, 25_000_000)
        var stuck = progress
        stuck.isStuck = true
        let states: [(String, LauncherModel.Phase)] = [
            ("ready", .ready), ("signin", .needsSignIn(message: nil)), ("needed", .bullroarerNeeded(plan(.first, size))), ("outdated", .bullroarerNeeded(plan(.outdated, size))), ("missing", .bullroarerNeeded(plan(.missing, 5_964_300_288))),
            ("downloading", .downloadingBullroarer(done: 12_400_000_000, total: size)), ("downloaded", .downloadingBullroarer(done: 1, total: 1)), ("updating", .updating(progress)), ("stuck", .updating(stuck)),
            ("failed", .bullroarerFailed(plan(.first, size), "There isn't enough free space. Bullroarer needs \(bytes: size + 5_000_000_000).")),
            ("failed-long", .bullroarerFailed(plan(.first, size), "CrossOver can't start a game from the launcher's folder, because no drive of the bottle leads there.")),
            ("refused", .updateFailed(PatchOutputParser.dataRefused)), ("silent", .patchServerSilent), ("closed", .error("Bullroarer's server isn't answering. It may have closed.")),
            ("starting", .starting), ("playing", .playing), ("settings-not-back", .error("Your normal game settings couldn't be put back yet. The launcher will try again before it starts LOTRO.")),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            func file(_ name: String) -> URL { folder.appending(path: "bullroarer-\(name)-\(appearance == .aqua ? "light" : "dark").png") }
            for (name, phase) in states {
                model.show(phase)
                try await draw(MainView(model: model), appearance, to: file(name))
            }
            model.show(.ready)
            try await draw(SettingsView(model: model, settings: model.settings), appearance, to: file("settings"))
            for (name, question) in [("delete-question", deletionQuestion(size)), ("closed-question", closedQuestion(size))] { try await draw(question, appearance, to: file(name)) }
        }
    }

    /// The README's pictures: the whole window, in front.
    private func drawForReadme(_ model: LauncherModel, in folder: URL) async throws {
        let banner = ImageRenderer(content: BannerView(source: nil, target: nil).frame(width: 304, height: 540))
        banner.scale = 2
        let panel = try #require(banner.cgImage)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let view = MainView(model: model).overlay(alignment: .topLeading) { Image(decorative: panel, scale: 2).ignoresSafeArea() }
            let window = FrontWindow(contentRect: CGRect(x: -5000, y: -5000, width: 900, height: 540), styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            let bitmap = try await capture(view, appearance, in: window, wholeWindow: true)
            // Captures have square corners and no edge, so the window would run into a page of the same color.
            let shape = RoundedRectangle(cornerRadius: 10)
            let picture = ImageRenderer(content: Image(decorative: try #require(bitmap.cgImage), scale: 2)
                .clipShape(shape)
                .overlay { shape.strokeBorder(appearance == .aqua ? Color.black.opacity(0.2) : .white.opacity(0.25), lineWidth: 1) })
            picture.scale = 2
            // Browsers take a file without a color profile to be sRGB, and `cwebp` leaves the profile out.
            let finished = try NSBitmapImageRep(cgImage: #require(picture.cgImage))
            try write(#require(finished.converting(to: .sRGB, renderingIntent: .default)), to: folder.appending(path: "readme-\(appearance == .aqua ? "light" : "dark").png"))
        }
    }

    private func draw(_ view: some View, _ appearance: NSAppearance.Name, to file: URL) async throws {
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 1, height: 1), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        try write(await capture(view, appearance, in: window), to: file)
    }

    private func capture(_ view: some View, _ appearance: NSAppearance.Name, in window: NSWindow, wholeWindow: Bool = false) async throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view)
        window.setContentSize(host.fittingSize)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderBack(nil)
        if window is FrontWindow {
            window.becomeKey()
            window.becomeMain()
        }
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let drawn = wholeWindow ? try #require(host.superview) : host
        let bitmap = try #require(drawn.bitmapImageRepForCachingDisplay(in: drawn.bounds))
        drawn.cacheDisplay(in: drawn.bounds, to: bitmap)
        return bitmap
    }

    private func write(_ bitmap: NSBitmapImageRep, to file: URL) throws {
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
}

/// Draws its buttons in color, as if it were in front, without taking the keyboard from anyone.
private final class FrontWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}
