import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// When Play checks for updates first. The clock starts at 3:00 on a Friday in SSG's time zone.
@MainActor @Suite struct WhenToCheckTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }
    var checks: Int { outside.count("update p:1") }
    static let hour: TimeInterval = 3600

    /// Opened with Peregrin chosen, and checked once.
    func opened() async -> LauncherModel {
        tests.settings.keepOpen = true
        tests.settings.lastWorld = "Peregrin [RP]"
        let model = await tests.opened()
        #expect(checks == 1 && model.phase == .ready)
        return model
    }

    private final class Steps: @unchecked Sendable { var taken = 0 }

    /// Plays until the clock has moved on by all of these, one after the other.
    func play(_ model: LauncherModel, for steps: [TimeInterval], during: @escaping @Sendable (Int) -> Void = { _ in }) async {
        let outside = outside, start = outside.count("start")
        let progress = Steps()
        outside.processes = [.none, .none] + steps.map { _ in .game } + [.none]
        outside.duringPause = { _ in
            guard outside.count("start") > start, progress.taken < steps.count else { return }
            outside.clock += steps[progress.taken]
            progress.taken += 1
            during(progress.taken)
        }
        await model.play()
        #expect(outside.count("start") == start + 1 && progress.taken == steps.count && model.phase == .ready)
        outside.duringPause = { _ in await Task.yield() }
    }

    func refresh(_ model: LauncherModel, up: Set<String>) async {
        outside.available = up
        outside.clock += 300
        await model.refreshWorlds(ifOlderThan: 60)
    }

    @Test(arguments: [
        (0, 5.9, false), (0, 6.1, true), // 9:00
        (6.5, 3, false), (6.5, 4, true), // 13:00, when an update that began at 9:00 is out
        (10.5, 19, false), (10.5, 20, true), // the next morning
    ]) func anUpdateMayHaveComeAtNineOrByOne(opens: Double, later: Double, checksAgain: Bool) async {
        outside.clock += opens * Self.hour
        let model = await opened()
        outside.clock += later * Self.hour
        await model.play()
        #expect(checks == (checksAgain ? 2 : 1) && outside.count("start") == 1)
    }

    /// In summer, 9:00 there is an hour earlier by universal time.
    @Test func theHoursAreSSGsInSummerToo() async {
        outside.clock = Date(timeIntervalSince1970: 1_814_443_200) // 1 July 2027, 8:00 there
        let model = await opened()
        outside.clock += 0.9 * Self.hour
        await model.play()
        #expect(checks == 1)
        outside.clock += 0.2 * Self.hour
        await model.play()
        #expect(checks == 2)
    }

    /// It only knows about updates that were out when it began.
    @Test func aLongCheckCountsFromItsStart() async {
        outside.clock += 5.9 * Self.hour
        let outside = outside
        outside.duringCheck = {
            outside.duringCheck = {}
            outside.clock += 0.5 * Self.hour
        }
        let model = await opened()
        await model.play()
        #expect(checks == 2 && outside.count("start") == 1)
    }

    @Test func playingAllEveningNeedsNoOtherCheck() async {
        outside.clock += 16 * Self.hour // 19:00
        let model = await opened()
        await play(model, for: [4 * Self.hour])
        await model.play()
        #expect(checks == 1 && outside.count("start") == 2)
    }

    /// The game closes when its world goes down. The launcher then looks at the worlds again.
    @Test func aGameThatTheWorldEndedIsFollowedByACheck() async {
        outside.clock += 16 * Self.hour
        let model = await opened(), outside = outside
        await play(model, for: [Self.hour]) { _ in outside.available = [] }
        await model.refreshWorlds(ifOlderThan: 300)
        #expect(model.availability["Peregrin [RP]"] == false)
        await refresh(model, up: ["Peregrin [RP]"])
        await model.play()
        #expect(checks == 2 && outside.count("start") == 2)
    }

    @Test func anOutageMayHaveBroughtAnUpdate() async {
        let model = await opened()
        await refresh(model, up: ["Peregrin [RP]"])
        await model.play()
        #expect(checks == 1)
        await refresh(model, up: [])
        await refresh(model, up: ["Peregrin [RP]"])
        await model.play()
        #expect(checks == 2 && outside.count("start") == 2)
        await model.play()
        #expect(checks == 2)
    }

    /// The update may come between the check and the end of the outage.
    @Test func aCheckDuringTheOutageIsNotTheLast() async {
        let model = await opened()
        await refresh(model, up: [])
        await model.checkForUpdates()
        #expect(checks == 2)
        await refresh(model, up: ["Peregrin [RP]"])
        await model.play()
        #expect(checks == 3 && outside.count("start") == 1)
    }

    @Test func anotherWorldsOutageDoesNotMatter() async {
        let model = await opened()
        await refresh(model, up: ["Peregrin [RP]"])
        await refresh(model, up: ["Peregrin [RP]", "Sting"])
        await model.play()
        #expect(checks == 1 && outside.count("start") == 1)
    }
}
