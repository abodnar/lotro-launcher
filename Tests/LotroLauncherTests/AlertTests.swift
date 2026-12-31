import AppKit
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// News that SSG marked as important.
@MainActor @Suite struct AlertTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }

    func item(_ title: String, _ category: String, day: Double) -> NewsItem {
        NewsItem(id: title, title: title, link: URL(string: "https://www.lotro.com/a")!, date: Date(timeIntervalSince1970: day * 86400), summary: "S", category: category)
    }

    @Test func eachIsShownOnceAndTheOldestFirst() async throws {
        outside.news = [item("New", "high", day: 3), item("Plain", "", day: 4), item("Old", "fatal", day: 1)]
        let model = await tests.opened()
        #expect(model.alert?.title == "Old")
        model.finish(try #require(model.alert))
        #expect(model.alert?.title == "New")
        model.finish(try #require(model.alert))
        #expect(model.alert == nil)
        // Nor the next time.
        #expect(await tests.opened().alert == nil)
        outside.news.append(item("Newer", "High", day: 5))
        #expect(await tests.opened().alert?.title == "Newer")
    }

    @Test func oneThatComesWhileTheWindowIsOpenIsShownToo() async {
        let model = await tests.opened()
        #expect(model.alert == nil)
        outside.news = [item("Now", "high", day: 3)]
        outside.clock += 300
        await model.refreshWorlds(ifOlderThan: 60)
        await model.loadingNews?.value
        #expect(model.alert?.title == "Now")
    }

    @Test func itWaitsWhileSomethingElseIsGoingOn() async {
        outside.news = [item("Now", "high", day: 3)]
        let model = await tests.opened()
        for phase in [LauncherModel.Phase.checking, .updating(PatchProgress()), .signingIn, .starting, .playing] {
            model.show(phase)
            #expect(model.alert == nil, "\(phase)")
        }
        model.show(.ready)
        #expect(model.alert != nil)
        model.isQuitting = true
        #expect(model.alert == nil)
    }

    /// There's no other way to find out whether SSG still uses these.
    @Test func everyMarkIsLoggedOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        outside.activity = ActivityLog(folder: folder)
        outside.news = [item("Odd one", "Events", day: 1), item("Plain", "", day: 2)]
        let model = await tests.opened()
        outside.news.append(item("Now", "high", day: 3))
        outside.clock += 300
        await model.refreshWorlds(ifOlderThan: 60)
        await model.loadingNews?.value
        let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "log" })
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { $0.contains("News marked") }
        #expect(lines.count == 2 && lines[0].hasSuffix("News marked \"Events\": Odd one") && lines[1].hasSuffix("News marked \"high\": Now"))
    }

    @Test func returnAndEscOnlyCloseIt() {
        let window = alertWindow(item("Down today", "high", day: 1))
        #expect(window.messageText == "Alert from SSG: Down today" && window.informativeText == "S")
        #expect(window.buttons.map(\.title) == ["OK", "Read More"] && window.buttons.map(\.keyEquivalent) == ["\r", ""])
    }

    @Test func voiceOverSaysThatItIsAnAlert() async throws {
        let news = item("Down today", "high", day: 1)
        let found = try await AccessibilityTests().elements(of: NewsView(items: [news])).filter { $0.role == "AXButton" && !$0.label.isEmpty }.map(\.label)
        #expect(found == ["Alert: Down today, \(news.date.formatted(.dateTime.month(.wide).day()))"])
    }
}
