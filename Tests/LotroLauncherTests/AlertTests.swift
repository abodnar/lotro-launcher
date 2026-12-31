import AppKit
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// News that SSG marked as important.
@MainActor @Suite struct AlertTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }

    func item(_ title: String, _ category: String, day: Double) -> NewsItem {
        NewsItem(id: title, title: title, link: URL(string: "https://www.lotro.com/a")!, date: outside.clock.addingTimeInterval((day - 6) * 86400), summary: "S", category: category)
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
        // Whatever its date is.
        outside.news.append(item("Late", "High", day: 2))
        #expect(await tests.opened().alert?.title == "Late")
    }

    @Test func twoOfTheSameMomentAreBothShown() async throws {
        outside.news = [item("A", "high", day: 3), item("B", "high", day: 3)]
        let model = await tests.opened()
        var shown: [String] = []
        while let alert = model.alert, shown.count < 5 { shown.append(alert.title); model.finish(alert) }
        #expect(shown.sorted() == ["A", "B"])
    }

    /// Someone new shouldn't get months of them.
    @Test func whatIsOlderThanAWeekStaysInTheList() async {
        outside.news = [item("Old", "high", day: -1.01)]
        #expect(await tests.opened().alert == nil)
        outside.news = [item("Recent", "high", day: -0.99)]
        #expect(await tests.opened().alert != nil)
    }

    /// The rest of the launcher has to go on while a sheet waits for someone.
    @Test func aSheetShowsEachInTurnAndStopsNothing() async throws {
        outside.news = [item("First", "high", day: 1), item("Second", "high", day: 2)]
        let model = await tests.opened()
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 400), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        let busy = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .titled, backing: .buffered, defer: false)
        busy.isReleasedWhenClosed = false
        window.beginSheet(busy, completionHandler: nil)
        var opened: [URL] = [], waits = 0
        let showing = Task {
            await showAlert(model, in: { window }, pause: { waits += 1; try await Task.sleep(for: .milliseconds(10)) }, open: { opened.append($0) })
        }
        func sheet(_ isWanted: (NSWindow?) -> Bool) async throws -> NSWindow? {
            for _ in 0..<500 where !isWanted(window.attachedSheet) { try await Task.sleep(for: .milliseconds(10)) }
            return window.attachedSheet
        }
        // It waits for the question that's there already.
        while waits < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.attachedSheet === busy)
        window.endSheet(busy)
        let first = try #require(try await sheet { $0 != nil && $0 !== busy })
        #expect(!first.preventsApplicationTerminationWhenModal && NSApp.modalWindow == nil && model.alert?.title == "First")
        window.endSheet(first, returnCode: .alertFirstButtonReturn)
        let second = try #require(try await sheet { $0 != nil && $0 !== first })
        #expect(model.alert?.title == "Second" && opened.isEmpty)
        window.endSheet(second, returnCode: .alertSecondButtonReturn)
        await showing.value
        #expect(model.alert == nil && opened.count == 1)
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
        // Marked only later.
        outside.news[1] = item("Plain", "fatal", day: 2)
        outside.clock += 300
        await model.refreshWorlds(ifOlderThan: 60)
        await model.loadingNews?.value
        let file = try #require(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "log" })
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { $0.contains("News marked") }
        #expect(lines.map { $0.split(separator: "News marked ").last! } == ["\"Events\": Odd one", "\"high\": Now", "\"fatal\": Plain"])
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
