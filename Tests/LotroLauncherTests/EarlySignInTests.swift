import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// Signing in while the check for updates is still running.
@MainActor @Suite struct EarlySignInTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }

    /// Opens the launcher, doing something in the middle of its first check.
    func open(_ early: @escaping @MainActor (LauncherModel) async -> Void) async -> LauncherModel {
        let model = tests.model()
        outside.duringCheck = { [outside] in
            outside.duringCheck = {}
            #expect(model.phase == .checking)
            await early(model)
            #expect(outside.count("start") == 0)
        }
        await model.open()
        return model
    }

    @Test func theGameStartsOnceTheCheckIsDone() async {
        let model = await open { model in
            #expect(model.offersPlay)
            await model.play()
            #expect(model.early == .waiting)
            #expect(outside.count("unlock") == 1 && outside.count("login me pw") == 1)
        }
        #expect(outside.count("start") == 1 && outside.count("unlock") == 1 && outside.count("update p:1") == 1)
        #expect(model.early == .idle)
    }

    @Test func theGameStartsAfterAnUpdateToo() async {
        var progress = PatchProgress()
        progress.filesTotal = 3
        outside.progress = [progress]
        outside.results = [.updated]
        _ = await open { await $0.play() }
        #expect(outside.count("start") == 1)
    }

    @Test func signingInMayTakeLongerThanTheCheck() async {
        let (checked, finishCheck) = AsyncStream.makeStream(of: Void.self)
        var playing: Task<Void, Never>?
        outside.duringLogin = { for await _ in checked {} }
        let model = await open { model in
            playing = Task { await model.play() }
            while model.early != .signingIn { await Task.yield() }
        }
        #expect(model.phase == .signingIn)
        #expect(outside.count("start") == 0)
        finishCheck.finish()
        await playing?.value
        #expect(outside.count("start") == 1)
    }

    @Test func waitingCanBeCancelled() async {
        let model = await open { model in
            await model.play()
            model.cancelEarlyPlay()
        }
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0)
        await model.play()
        #expect(outside.count("start") == 1 && outside.count("unlock") == 1)
    }

    @Test func decliningTouchIDLeavesTheCheckRunning() async {
        outside.unlockError = .cancelled
        let model = await open { model in
            await model.play()
            #expect(model.offersPlay && model.early == .idle)
        }
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0)
    }

    @Test(arguments: [true, false]) func aTypedPasswordWorksEarly(playsAfterSignIn: Bool) async {
        outside.saved = nil
        tests.settings.lastWorld = "Sting"
        tests.settings.playsAfterSignIn = playsAfterSignIn
        let model = await open { model in
            #expect(model.signInPrompt == .init(message: nil, isChecking: true))
            await model.signIn(username: "me", password: "typed", remember: true)
            #expect(model.signInPrompt == nil && model.accountName == "me")
        }
        #expect(outside.count("start") == (playsAfterSignIn ? 1 : 0))
        if !playsAfterSignIn { #expect(model.phase == .ready) }
        #expect(outside.count("login me typed") == 1)
        #expect(outside.saved?.password == "typed")
    }

    /// The fields must stay the same ones when the check ends, or what's being typed would be lost.
    @Test func theFieldsStayWhenTheCheckEnds() async {
        outside.saved = nil
        let model = await open { #expect($0.signInPrompt?.isChecking == true) }
        #expect(model.signInPrompt == .init(message: nil, isChecking: false))
    }

    @Test func aRejectedPasswordIsExplainedDuringAndAfterTheCheck() async {
        outside.loginError = .rejected(message: "No.")
        let model = await open { model in
            await model.play()
            #expect(model.signInPrompt == .init(message: "No.", isChecking: true))
        }
        #expect(model.phase == .needsSignIn(message: "No."))
        #expect(outside.count("start") == 0 && outside.count("login me pw") == 1 && outside.saved != nil)
    }

    @Test func anUnreachableSignInServerIsExplained() async {
        outside.loginError = .unreachable
        let model = await open { model in
            await model.play()
            #expect(model.offersPlay && model.earlyProblem?.message == "The sign-in server couldn't be reached.")
        }
        #expect(model.phase == .error("The sign-in server couldn't be reached."))
        await model.retry()
        #expect(model.phase == .ready)
    }

    @Test func aFailedUpdateStartsNothing() async {
        outside.results = [.failed("Bad thing"), .upToDate]
        let model = await open { await $0.play() }
        #expect(model.phase == .updateFailed("Bad thing") && model.early == .idle)
        await model.retry()
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0)
    }

    @Test func anUpdateThatNeedsAnAnswerStartsNothing() async {
        tests.settings.askBeforeUpdating = true
        outside.pendingPreview = true
        let model = await open { await $0.play() }
        #expect(model.phase == .updateAvailable)
        await model.acceptUpdate()
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0)
    }

    @Test func someoneElsesGameIsNotFollowedByAnother() async {
        outside.results = [.blocked(.game), .upToDate]
        outside.processes = [.none, .game, .none]
        let model = await open { await $0.play() }
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0)
    }

    @Test func quittingStartsNothing() async {
        let model = await open { model in
            await model.play()
            model.isQuitting = true
        }
        #expect(!model.phase.usesGameFiles)
        #expect(outside.count("start") == 0)
    }

    @Test func pressingPlayTwiceSignsInOnce() async {
        _ = await open { model in
            await model.play()
            await model.play()
        }
        #expect(outside.count("start") == 1 && outside.count("unlock") == 1)
    }

    @Test func aLaterCheckBeforePlayingCanBeCancelled() async {
        let model = await tests.opened()
        outside.clock += 7 * 3600
        outside.duringCheck = {
            #expect(model.early == .waiting && !model.offersPlay)
            model.cancelEarlyPlay()
        }
        await model.play()
        #expect(model.phase == .ready)
        #expect(outside.count("start") == 0 && outside.count("unlock") == 0)
    }

    @Test func nothingIsOfferedBeforeTheWorldsAreKnown() {
        let model = tests.model()
        #expect(model.phase == .checking && !model.offersPlay && model.signInPrompt == nil)
    }
}
