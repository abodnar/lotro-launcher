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
        try await drawWorldStatus(in: folder)
        try await drawForReadme(model, in: folder)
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

    /// The README's pictures: the whole window, in front. They never use `BANNER`, because SSG's artwork must stay out of the project.
    private func drawForReadme(_ model: LauncherModel, in folder: URL) async throws {
        let landscape = ImageRenderer(content: Landscape())
        landscape.scale = 2
        BannerView.sample = landscape.cgImage
        defer { BannerView.sample = nil }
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

/// Stands in for SSG's promotion, in about the same shape.
private struct Landscape: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.13, green: 0.20, blue: 0.38), Color(red: 0.55, green: 0.42, blue: 0.52), Color(red: 0.97, green: 0.72, blue: 0.48)], startPoint: .top, endPoint: .init(x: 0.5, y: 0.7))
            Circle().fill(Color(red: 1, green: 0.90, blue: 0.70)).frame(width: 54).position(x: 178, y: 176)
            Hills(base: 0.62, height: 0.07, waves: 1.3, shift: 0.4).fill(Color(red: 0.47, green: 0.42, blue: 0.53))
            Hills(base: 0.71, height: 0.06, waves: 1.0, shift: 2.6).fill(Color(red: 0.29, green: 0.36, blue: 0.43))
            Hills(base: 0.81, height: 0.05, waves: 1.2, shift: 5.0).fill(Color(red: 0.17, green: 0.28, blue: 0.29))
            Hills(base: 0.91, height: 0.04, waves: 0.8, shift: 1.2).fill(Color(red: 0.08, green: 0.17, blue: 0.18))
        }
        .frame(width: 264, height: 333)
    }
}

private struct Hills: Shape {
    let base, height, waves, shift: Double

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            for x in stride(from: rect.minX, through: rect.maxX, by: 1) {
                path.addLine(to: CGPoint(x: x, y: rect.height * (base - height * sin(x / rect.width * waves * 2 * .pi + shift))))
            }
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
    }
}
