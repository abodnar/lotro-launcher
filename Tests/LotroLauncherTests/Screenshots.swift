import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// Draws every state of the window for a person to look at. Runs only when asked:
/// `SCREENSHOTS=/some/folder BANNER=/some/image.png swift test --filter Screenshots`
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
            ("subscriptions", .chooseSubscription([.init(id: "1", title: "First"), .init(id: "2", title: "Second")])), ("queued", .queued(position: 1204)),
            ("starting", .starting), ("playing", .playing), ("busy", .busy(.officialLauncher)), ("offline", .offline), ("silent", .patchServerSilent),
            ("error", .error("Peregrin [RP] isn't available right now.")), ("missing", .missing(.crossOverMissing)),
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
    }

    private func draw(_ view: some View, _ appearance: NSAppearance.Name, to file: URL) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -5000, y: -5000), size: host.fittingSize), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(250))
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        window.close()
        try write(bitmap, to: file)
    }

    private func write(_ bitmap: NSBitmapImageRep, to file: URL) throws {
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }
}
