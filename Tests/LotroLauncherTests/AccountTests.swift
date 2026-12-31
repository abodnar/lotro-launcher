import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// More than one saved account.
@MainActor @Suite struct AccountTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }
    var settings: LauncherSettings { tests.settings }

    init() {
        outside.logins = [Credentials(username: "me", password: "pw"), Credentials(username: "you", password: "pw2")]
        settings.lastWorld = "Peregrin"
        settings.keepOpen = true
    }

    func account(_ name: String, _ model: LauncherModel) throws -> SavedAccount { try #require(model.accounts.first { $0.username == name }) }

    // MARK: Switching

    @Test func switchingAsksForNothingUntilPlayIsPressed() async throws {
        let model = await tests.opened()
        #expect(model.accountName == "me" && model.accounts.map(\.username) == ["me", "you"] && model.isOneOfSeveral)
        #expect(try model.isCurrent(account("me", model)) && !model.isCurrent(account("you", model)))
        try model.switchAccount(to: account("you", model))
        #expect(model.accountName == "you" && model.phase == .ready)
        #expect(outside.count("unlock") == 0)
        await model.play()
        #expect(outside.count("unlock") == 1 && outside.count("login you pw2") == 1 && outside.count("start") == 1)
        // The one used last is there the next time.
        #expect(await tests.opened().accountName == "you")
    }

    /// The one who signed in a moment ago isn't played as after the switch.
    @Test func aSwitchEndsTheSession() async throws {
        outside.saved = Credentials(username: "you", password: "pw2")
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "me", password: "typed", remember: true)
        try model.switchAccount(to: account("you", model))
        await model.play()
        #expect(outside.count("login you pw2") == 1 && outside.requests.count == 1)
    }

    @Test func everyAccountHasItsOwnWorldAndSubscription() async throws {
        outside.subscriptions = [Subscription(id: "S1", title: "One"), Subscription(id: "S2", title: "Two")]
        let model = await tests.opened()
        await model.play()
        await model.choose(outside.subscriptions[0])
        try model.switchAccount(to: account("you", model))
        // It has none yet, so the choice stays.
        #expect(model.selectedWorld?.id == "Peregrin [RP]")
        model.selectedWorld = tests.world("Sting")
        await model.play()
        #expect(model.phase == .chooseSubscription(outside.subscriptions))
        await model.choose(outside.subscriptions[1])
        #expect(outside.requests.map(\.world.id) == ["Peregrin [RP]", "Sting"])

        for (name, world, subscription) in [("me", "Peregrin [RP]", "S1"), ("you", "Sting", "S2")] {
            try model.switchAccount(to: account(name, model))
            #expect(model.selectedWorld?.id == world)
            await model.play()
            #expect(outside.requests.last?.subscription.id == subscription)
        }
        try model.switchAccount(to: account("me", model))
        #expect(await tests.opened().selectedWorld?.id == "Peregrin [RP]")
    }

    @Test func switchingLeavesARejectedPasswordBehind() async throws {
        outside.loginError = .rejected(message: "No.")
        let model = await tests.opened()
        await model.play()
        #expect(model.phase == .needsSignIn(message: "No."))
        try model.switchAccount(to: account("you", model))
        #expect(model.phase == .ready && model.offersPlay)
        // The other one's password is asked for, should it be needed.
        await model.play()
        #expect(model.signInName == "you")
    }

    @Test func switchingLeavesAnAccountsProblemBehind() async throws {
        outside.loginError = .noSubscription
        let model = await tests.opened()
        await model.play()
        guard case .error = model.phase else { Issue.record("\(model.phase)"); return }
        try model.switchAccount(to: account("you", model))
        #expect(model.phase == .ready)
    }

    @Test func switchingDoesNotHideADamagedGame() async throws {
        outside.backup = tests.damaged
        let model = await tests.opened()
        let phase = model.phase
        #expect(!model.canAddAccount)
        model.addAccount()
        try model.switchAccount(to: account("you", model))
        #expect(model.phase == phase && model.accountName == "you" && !model.isAddingAccount)
    }

    @Test func nothingSwitchesWhileSigningIn() async throws {
        let model = await tests.opened(), you = try account("you", model)
        outside.duringLogin = { model.switchAccount(to: you); model.signOut(); model.addAccount() }
        await model.play()
        #expect(outside.count("login me pw") == 1 && outside.count("start") == 1 && outside.logins.count == 2 && model.accountName == "me")
    }

    /// The check can end in a problem while the question for the fingerprint is still there.
    @Test func aFingerprintForAnAccountLeftBehindIsNotUsed() async throws {
        let (checked, finishCheck) = AsyncStream.makeStream(of: Void.self)
        outside.results = [.failed("Bad thing")]
        outside.duringUnlock = { for await _ in checked {} }
        let model = tests.model()
        var playing: Task<Void, Never>?
        outside.duringCheck = {
            playing = Task { await model.play() }
            while outside.count("unlock") == 0 { await Task.yield() }
        }
        await model.open()
        #expect(model.phase == .updateFailed("Bad thing"))
        try model.switchAccount(to: account("you", model))
        finishCheck.finish()
        await playing?.value
        #expect(model.accountName == "you" && outside.count("login me pw") == 0)
    }

    @Test func pressingPlayDuringTheCheckUsesTheChosenAccount() async {
        await tests.opened().switchAccount(to: SavedAccount(id: "id you", username: "you"))
        let model = tests.model()
        outside.duringCheck = { [outside] in
            outside.duringCheck = {}
            #expect(model.offersPlay && outside.count("unlock") == 0)
            await model.play()
        }
        await model.open()
        #expect(outside.count("login you pw2") == 1 && outside.count("start") == 1)
    }

    // MARK: Adding

    @Test func addingShowsAnEmptyForm() async throws {
        let model = await tests.opened()
        model.remembersPassword = false
        #expect(model.canAddAccount && !model.isAddingAccount)
        model.addAccount()
        #expect(model.isAddingAccount && !model.canAddAccount)
        #expect(model.signInPrompt == .init(message: nil, isChecking: false) && model.signInName == "" && model.remembersPassword)
        #expect(model.accountName == "me" && outside.logins.count == 2)
    }

    @Test func cancellingLosesNothing() async throws {
        let model = await tests.opened()
        model.selectedWorld = tests.world("Sting")
        model.addAccount()
        model.signInName = "half"
        model.cancelAdding()
        #expect(model.phase == .ready && model.accountName == "me" && model.signInName == "me" && !model.isAddingAccount)
        #expect(model.selectedWorld?.id == "Sting" && outside.logins.count == 2)
        await model.play()
        #expect(outside.count("login me pw") == 1)
    }

    /// Someone who typed a password a moment ago doesn't have to do it again.
    @Test func cancellingKeepsTheSession() async throws {
        outside.saved = nil
        settings.playsAfterSignIn = false
        let model = await tests.opened()
        await model.signIn(username: "new", password: "typed", remember: false)
        model.addAccount()
        model.cancelAdding()
        #expect(model.accountName == "new" && model.phase == .ready && !model.remembersPassword)
        await model.play()
        #expect(outside.count("login new typed") == 1 && outside.count("start") == 1)
    }

    @Test func cancellingReturnsToTheFormBefore() async throws {
        outside.loginError = .rejected(message: "No.")
        let model = await tests.opened()
        await model.play()
        model.addAccount()
        #expect(model.phase == .needsSignIn(message: nil) && model.signInName == "")
        await model.signIn(username: "wrong", password: "x", remember: true)
        #expect(model.phase == .needsSignIn(message: "No.") && model.isAddingAccount && model.signInName == "wrong")
        model.cancelAdding()
        #expect(model.phase == .needsSignIn(message: "No.") && model.signInName == "me" && !model.isAddingAccount)
    }

    @Test func choosingTheCurrentAccountCancelsToo() async throws {
        let model = await tests.opened()
        model.addAccount()
        try model.switchAccount(to: account("me", model))
        #expect(model.phase == .ready && !model.isAddingAccount && model.accountName == "me")
    }

    @Test func aCheckDoesNotEndTheAdding() async throws {
        let model = await tests.opened()
        model.addAccount()
        model.signInName = "half"
        outside.duringCheck = {
            #expect(model.signInPrompt == .init(message: nil, isChecking: true) && !model.offersPlay)
        }
        await model.checkForUpdates()
        #expect(model.phase == .needsSignIn(message: nil) && model.isAddingAccount && model.signInName == "half")
        outside.duringCheck = { model.cancelAdding(); #expect(model.offersPlay) }
        await model.checkForUpdates()
        #expect(model.phase == .ready && !model.isAddingAccount)
    }

    @Test func anAddedAccountIsSavedAndUsed() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "new", password: "typed", remember: true)
        #expect(model.accounts.map(\.username) == ["me", "new", "you"] && model.accountName == "new" && !model.isAddingAccount)
        // It hasn't played anywhere yet, so there's no world to go straight to, not even one that another account played on.
        #expect(model.phase == .ready && outside.requests.isEmpty)
        model.selectedWorld = tests.world("Sting")
        await model.play()
        #expect(outside.count("unlock") == 0)
        try model.switchAccount(to: account("me", model))
        #expect(model.selectedWorld?.id == "Peregrin [RP]")
    }

    @Test func theOfficialLaunchersWorldIsNotANewAccounts() async throws {
        outside.iniWorld = "Peregrin"
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "new", password: "typed", remember: true)
        #expect(model.phase == .ready && outside.requests.isEmpty)
    }

    /// The button promises it before anyone knows whether the password is right.
    @Test(arguments: ["me", "ME", "you", "new"], [true, false]) func theButtonSaysWhetherSigningInPlays(name: String, remember: Bool) async throws {
        for (savedNames, worlds) in [([], ["Peregrin"]), (["me"], ["Peregrin"]), (["me", "you"], ["Peregrin", nil]), (["me", "you"], ["Peregrin", "Sting"]), (["me", "you"], [nil, "Sting"])] as [([String], [String?])] {
            let tests = LauncherModelTests()
            tests.outside.logins = savedNames.map { Credentials(username: $0, password: "pw") }
            tests.settings.keepOpen = true
            if savedNames.isEmpty { tests.settings.lastWorld = worlds[0] }
            var model = await tests.opened()
            for (account, world) in zip(model.accounts, worlds) { tests.settings[account.id].world = world }
            model = await tests.opened()
            if !savedNames.isEmpty { model.addAccount() }
            (model.signInName, model.remembersPassword) = (name, remember)
            let promised = model.signInStartsGame
            await model.signIn(username: name, password: "typed", remember: remember)
            #expect((tests.outside.count("start") == 1) == promised, "\(savedNames) \(worlds)")
        }
    }

    @Test func aSavedAccountIsUpdatedAndNotListedTwice() async throws {
        let model = await tests.opened()
        try model.switchAccount(to: account("you", model))
        model.selectedWorld = tests.world("Sting")
        await model.play()
        try model.switchAccount(to: account("me", model))
        model.addAccount()
        await model.signIn(username: "YOU", password: "changed", remember: true)
        #expect(model.accounts.map(\.username) == ["YOU", "me"] && model.accountName == "YOU")
        #expect(outside.logins.last == Credentials(username: "YOU", password: "changed"))
        // It went straight to its own last world.
        #expect(outside.requests.map(\.world.id) == ["Sting", "Sting"])
    }

    @Test func anAccountThatIsNotRememberedIsNotListed() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        #expect(model.accountName == "guest" && model.accounts.map(\.username) == ["me", "you"] && outside.count("save") == 0)
        #expect(!model.accounts.contains(where: model.isCurrent) && model.isOneOfSeveral)
        model.selectedWorld = tests.world("Sting")
        outside.duringStart = { #expect(model.accountName == "guest") }
        await model.play()
        #expect(outside.requests.last?.world.id == "Sting" && outside.count("unlock") == 0)
        // Its ticket is used up, so the saved account is back, with its own world.
        #expect(model.phase == .ready && model.accountName == "me" && model.selectedWorld?.id == "Peregrin [RP]" && model.signInName == "me")
        #expect(await tests.opened().accountName == "me")
        #expect(settings.lastUsername == "me")
    }

    @Test func oneSavedAccountIsListedBesideAnUnsavedOne() async throws {
        outside.saved = Credentials(username: "me", password: "pw")
        let model = await tests.opened()
        #expect(!model.isOneOfSeveral)
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        #expect(model.isOneOfSeveral)
        try model.switchAccount(to: account("me", model))
        #expect(!model.isOneOfSeveral && model.accountName == "me" && model.phase == .ready)
    }

    @Test func aFailedStartDoesNotPlayAsSomeoneElse() async throws {
        outside.starts = [.neverAppeared]
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        model.selectedWorld = tests.world("Sting")
        await model.play()
        await model.retry()
        #expect(model.phase == .ready && model.accountName == "me" && model.selectedWorld?.id == "Peregrin [RP]")
    }

    @Test func anOldSessionDoesNotBecomeSomeoneElses() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        outside.renewError = .rejected(message: "Expired")
        outside.clock += 7200
        await model.play()
        #expect(outside.count("unlock") == 0 && outside.count("start") == 0)
        #expect(model.phase == .needsSignIn(message: nil) && model.signInName == "guest" && model.isAddingAccount)
        model.cancelAdding()
        #expect(model.accountName == "me" && model.phase == .ready)
    }

    /// The form stays when a check ends, with what was typed.
    @Test func anOldSessionIsAskedForDuringACheckToo() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        outside.renewError = .rejected(message: "Expired")
        outside.clock += 7200
        outside.duringCheck = {
            await model.play()
            model.signInName = "guest2"
        }
        await model.checkForUpdates()
        guard case .needsSignIn = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(outside.count("unlock") == 0 && model.signInName == "guest2" && model.isAddingAccount && model.accountName == "guest")
        model.cancelAdding()
        #expect(model.accountName == "me" && model.phase == .ready)
    }

    @Test func aSavedAccountIsRecognizedEvenIfNotRemembered() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "You", password: "typed", remember: false)
        #expect(try model.isCurrent(account("you", model)) && model.accounts.count == 2 && outside.count("save") == 0)
        #expect(outside.logins.last?.password == "pw2")
    }

    @Test func aPasswordThatCannotBeSavedStillPlays() async throws {
        let model = await tests.opened()
        outside.savingFails = true
        model.addAccount()
        await model.signIn(username: "new", password: "typed", remember: true)
        #expect(model.accountName == "new" && model.accounts.count == 2 && model.phase == .ready)
        await model.play()
        #expect(outside.count("start") == 1 && outside.count("unlock") == 0)
    }

    // MARK: Signing out

    @Test func signingOutSwitchesToTheNextAccount() async throws {
        outside.logins.append(Credentials(username: "zoe", password: "pw3"))
        let model = await tests.opened()
        try model.switchAccount(to: account("you", model))
        model.signOut()
        #expect(model.accounts.map(\.username) == ["me", "zoe"] && outside.logins.count == 2)
        #expect(model.accountName == "zoe" && model.phase == .ready && outside.count("unlock") == 0)
        model.signOut()
        #expect(model.accountName == "me" && !model.isOneOfSeveral)
        model.signOut()
        #expect(model.accountName == nil && outside.logins.isEmpty && model.phase == .needsSignIn(message: nil))
        #expect(model.signInName == "me" && settings.lastUsername == "me")
        #expect(await tests.opened().accountName == nil)
    }

    @Test func signingOutForgetsWhatTheAccountPlayed() async throws {
        let model = await tests.opened(), me = try account("me", model)
        #expect(settings[me.id].world == "Peregrin")
        model.signOut()
        #expect(settings[me.id] == .init())
    }

    @Test func anUnsavedAccountSignsOutAlone() async throws {
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "guest", password: "typed", remember: false)
        model.signOut()
        #expect(model.accountName == "me" && model.phase == .ready && outside.logins.count == 2 && model.signInName == "me")
    }

    @Test func signingOutWhileAddingEndsTheAdding() async throws {
        let model = await tests.opened()
        model.addAccount()
        model.signOut()
        #expect(model.accountName == "you" && model.phase == .ready && !model.isAddingAccount)
        model.addAccount()
        model.signOut()
        #expect(model.phase == .needsSignIn(message: nil) && !model.isAddingAccount && model.signInName == "you")
    }

    /// As before there could be more than one: the world stays, and the subscription doesn't.
    @Test func theLastAccountsWorldOutlivesSigningOut() async throws {
        outside.saved = Credentials(username: "me", password: "pw")
        settings.subscriptionID = "S1"
        let model = await tests.opened()
        model.signOut()
        #expect(settings.lastWorld == "Peregrin" && settings.subscriptionID == nil && settings.accountID == nil)
        await model.signIn(username: "me", password: "typed", remember: true)
        #expect(outside.requests.map(\.world.id) == ["Peregrin [RP]"])
    }

    @Test func turningOffTouchIDDeletesEveryPassword() async throws {
        settings.subscriptionID = "S1"
        let model = await tests.opened()
        model.setUseTouchID(false)
        #expect(outside.logins.isEmpty && model.accounts.isEmpty && model.accountName == nil && model.phase == .needsSignIn(message: nil) && model.signInName == "me")
        #expect(settings.lastWorld == "Peregrin" && settings.subscriptionID == "S1" && settings["id me"] == .init())
    }

    @Test(arguments: [true, false]) func turningOffTouchIDKeepsTheSession(isAdding: Bool) async throws {
        settings.playsAfterSignIn = false
        let model = await tests.opened()
        model.addAccount()
        await model.signIn(username: "new", password: "typed", remember: true)
        if isAdding { model.addAccount() }
        model.setUseTouchID(false)
        if isAdding { model.cancelAdding() }
        #expect(model.accountName == "new" && model.phase == .ready && outside.logins.isEmpty)
        model.selectedWorld = tests.world("Sting")
        await model.play()
        #expect(settings.lastWorld == "Sting" && settings.accountID == nil)
        #expect(outside.count("start") == 1 && outside.count("unlock") == 0)
    }

    @Test func turningOffTouchIDWhileAddingLeavesAForm() async throws {
        let model = await tests.opened()
        model.addAccount()
        model.setUseTouchID(false)
        #expect(!model.isAddingAccount && model.phase == .needsSignIn(message: nil) && model.signInName == "me")
    }

    @Test func turningOffTouchIDKeepsTheWorldOfWhoeverIsSignedIn() async throws {
        settings.subscriptionID = "S1"
        outside.positions = [5]
        outside.queueHangs = true
        let model = await tests.opened()
        let playing = Task { await model.play() }
        while model.phase != .queued(position: 5) { await Task.yield() }
        model.cancelQueue()
        await playing.value
        model.setUseTouchID(false)
        #expect(model.accountName == "me" && model.phase == .ready && settings.lastWorld == "Peregrin" && settings.subscriptionID == "S1")
    }

    @Test func turningOffTouchIDWithoutTheGameKeepsTheWorld() async throws {
        _ = await tests.opened()
        let model = tests.model(locate: { () throws(LocateError) in throw .crossOverMissing })
        await model.open()
        model.setUseTouchID(false)
        #expect(outside.logins.isEmpty && settings.lastWorld == "Peregrin" && settings.accountID == nil)
    }

    @Test func turningOffTouchIDDuringItsQuestionLeavesAForm() async throws {
        let model = await tests.opened()
        outside.duringUnlock = { model.setUseTouchID(false) }
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && model.accountName == nil && outside.count("login me pw") == 0)
    }

    // MARK: Moving over from one account

    @Test func theWorldAndSubscriptionMoveOver() async throws {
        outside.subscriptions = [Subscription(id: "S1", title: "One"), Subscription(id: "S2", title: "Two")]
        outside.saved = Credentials(username: "me", password: "pw")
        settings.subscriptionID = "S2"
        let model = await tests.opened()
        #expect(settings[settings.accountID] == .init(world: "Peregrin", subscription: "S2") && settings.accountID == "id me")
        #expect(settings.lastWorld == nil && settings.subscriptionID == nil && settings.lastUsername == "me")
        await model.play()
        #expect(outside.requests.last?.subscription.id == "S2" && outside.requests.last?.world.id == "Peregrin [RP]")
    }

    @Test func theChoicesAreStillThereTheNextTime() {
        let store = UserDefaults(suiteName: FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)").path)!
        let settings = LauncherSettings(store: store)
        settings["1"] = .init(world: "Sting", subscription: nil)
        settings["2"] = .init(world: nil, subscription: "S")
        settings["3"] = .init(world: "Sting", subscription: "S")
        settings["3"] = .init()
        settings.accountID = "2"
        let later = LauncherSettings(store: store)
        #expect(later["1"] == .init(world: "Sting") && later["2"] == .init(subscription: "S") && later["3"] == .init() && later.accountID == "2")
        #expect(store.dictionary(forKey: "accountChoices")?.count == 2)
    }

    @Test func noSavedNameReachesTheLog() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "lotro-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ActivityLog(folder: folder)
        outside.activity = log
        outside.logins = [Credentials(username: "Ringbearer", password: "SpeakFriend"), Credentials(username: "Samwise", password: "Potatoes")]
        _ = await tests.opened()
        #expect(log.clean("Ringbearer and Samwise") == "[hidden] and [hidden]")
    }
}
