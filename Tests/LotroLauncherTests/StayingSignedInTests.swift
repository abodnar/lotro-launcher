import Foundation
import Testing
@testable import LotroKit
@testable import LotroLauncher

/// A sign-in that's kept until it's used, and what SSG says about the subscriptions in it.
@MainActor @Suite struct StayingSignedInTests {
    let tests = LauncherModelTests()
    var outside: Outside { tests.outside }

    /// Someone who isn't saved, and would have to type the password again.
    func signedIn() async -> LauncherModel {
        outside.saved = nil
        // The world is down, so signing in doesn't start the game.
        let model = await tests.opened()
        outside.available = []
        await model.signIn(username: "guest", password: "x", remember: false)
        outside.available = ["Sting", "Peregrin [RP]"]
        await model.retry()
        #expect(model.phase == .ready && outside.requests.isEmpty)
        return model
    }

    func logins() -> Int { outside.events.count { $0.hasPrefix("login") } }
    func renewals() -> Int { outside.events.count { $0.hasPrefix("renew") } }

    @Test func anOldSignInIsRenewedInsteadOfAskingAgain() async {
        let model = await signedIn()
        outside.clock += 3601
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T+"] && logins() == 1)
    }

    @Test func aFreshSignInIsUsedAsItIs() async {
        let model = await signedIn()
        outside.clock += 3500
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T"] && renewals() == 0)
    }

    @Test func aRefusedSignInIsNotUsed() async {
        let model = await signedIn()
        outside.renewError = .rejected(message: "Expired")
        outside.clock += 3601
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && outside.requests.isEmpty)
    }

    /// SSG accepts a ticket for a day, and the game expects one that lasts 6 hours, so it's still good when the renewal goes wrong.
    @Test(arguments: [LoginError.badReply, .unreachable], [3601, 17.9 * 3600]) func aFailedRenewalDoesNotEndTheSignIn(error: LoginError, age: TimeInterval) async {
        let model = await signedIn()
        outside.renewError = error
        outside.clock += age
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T"] && renewals() == 1 && logins() == 1)
    }

    @Test(arguments: [LoginError.badReply, .unreachable]) func aSignInTooOldForTheGameIsNotUsed(error: LoginError) async {
        let model = await signedIn()
        outside.renewError = error
        outside.clock += 18.1 * 3600
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && outside.requests.isEmpty)
    }

    /// Nobody knows whether SSG counts the day from the sign-in or from the last renewal.
    @Test(arguments: [600, 3601]) func renewalsDoNotProlongWhatIsUsedWithoutOne(sinceRenewal: TimeInterval) async {
        let model = await signedIn()
        for _ in 0..<19 {
            outside.clock += 3601
            await model.keepSignedIn()
        }
        #expect(renewals() == 19)
        outside.renewError = .unreachable
        outside.clock += sinceRenewal
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && outside.requests.isEmpty && renewals() == 20)
    }

    @Test func aSignInThatIsStillRenewedIsUsedAfterDays() async {
        let model = await signedIn()
        for _ in 0..<50 {
            outside.clock += 3601
            await model.keepSignedIn()
        }
        outside.clock += 600
        await model.play()
        #expect(outside.requests.count == 1 && renewals() == 51 && logins() == 1)
    }

    @Test func aSignInIsRenewedWhileTheLauncherIsOpen() async {
        let model = await signedIn()
        await model.keepSignedIn()
        #expect(renewals() == 0)
        for _ in 0..<3 {
            outside.clock += 3601
            await model.keepSignedIn()
            await model.keepSignedIn()
        }
        #expect(outside.events.filter { $0.hasPrefix("renew") } == ["renew T", "renew T+", "renew T++"])
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T+++"] && logins() == 1)
    }

    @Test func aLostConnectionDoesNotEndTheSignIn() async {
        let model = await signedIn()
        outside.renewError = .unreachable
        outside.clock += 3601
        await model.keepSignedIn()
        // Not every few seconds.
        await model.keepSignedIn()
        #expect(renewals() == 1)
        outside.renewError = nil
        outside.clock += 300
        await model.keepSignedIn()
        #expect(renewals() == 2)
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T+"])
    }

    /// An error page during maintenance says nothing about the ticket.
    @Test func anUnreadableAnswerDoesNotEndTheSignIn() async {
        let model = await signedIn()
        outside.renewError = .badReply
        outside.clock += 3601
        await model.keepSignedIn()
        outside.renewError = nil
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T+"] && logins() == 1)
    }

    /// With another account saved, Play must not go on as that one.
    @Test func aRefusedRenewalAsksTheSamePersonAgain() async {
        let model = await tests.opened()
        model.addAccount()
        outside.available = []
        await model.signIn(username: "guest", password: "x", remember: false)
        outside.available = ["Sting", "Peregrin [RP]"]
        await model.retry()
        outside.renewError = .rejected(message: "Expired")
        for _ in 0..<3 {
            outside.clock += 24 * 3600
            await model.keepSignedIn()
        }
        #expect(renewals() == 1 && model.phase == .ready && model.accountName == "guest")
        // Long enough for Play to check for updates first.
        outside.clock += 7 * 24 * 3600
        await model.play()
        #expect(model.phase == .needsSignIn(message: nil) && model.signInName == "guest" && outside.count("unlock") == 0 && outside.requests.isEmpty)
    }

    @Test func aTicketIsSentOnlyOnceAtATime() async {
        let model = await signedIn()
        outside.clock += 3601
        var playing: Task<Void, Never>?
        outside.duringRenewal = {
            if playing == nil { playing = Task { await model.play() } }
            for _ in 0..<50 { await Task.yield() }
        }
        await model.keepSignedIn()
        await playing?.value
        #expect(outside.events.filter { $0.hasPrefix("renew") } == ["renew T"] && outside.requests.map(\.session.ticket) == ["T+"])
    }

    @Test func turningOffTouchIDDuringARenewalDoesNotStopTheGame() async {
        outside.available = []
        let model = await tests.opened()
        await model.play()
        outside.available = ["Sting", "Peregrin [RP]"]
        await model.retry()
        #expect(model.phase == .ready && logins() == 1)
        model.selectedWorld = tests.world("Sting")
        outside.clock += 3601
        outside.duringRenewal = { model.setUseTouchID(false) }
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["T+"])
    }

    @Test func aChoiceThatWaitedForHoursGetsANewTicket() async {
        outside.subscriptions = [subscription("A", .active), subscription("B", .active)]
        let model = await signedIn()
        await model.play()
        #expect(model.phase == .chooseSubscription(outside.subscriptions))
        outside.clock += 3601
        await model.choose(outside.subscriptions[1])
        #expect(outside.requests.map(\.session.ticket) == ["T+"] && outside.requests.map(\.subscription.id) == ["B"])
    }

    @Test func nothingIsRenewedWithoutASignInOrWhileQuitting() async {
        let nobody = await tests.opened()
        outside.clock += 9999
        await nobody.keepSignedIn()
        let model = await signedIn()
        model.isQuitting = true
        outside.clock += 3601
        await model.keepSignedIn()
        #expect(renewals() == 0)
    }

    /// What comes back late belongs to nobody anymore.
    @Test func aLateRenewalDoesNotReplaceWhoeverSignedInSince() async {
        let model = await signedIn()
        outside.duringRenewal = {
            model.signOut()
            (outside.ticket, outside.available) = ("OTHER", [])
            await model.signIn(username: "other", password: "y", remember: false)
            outside.available = ["Sting", "Peregrin [RP]"]
            await model.retry()
        }
        outside.clock += 3601
        await model.keepSignedIn()
        await model.play()
        #expect(outside.requests.map(\.session.ticket) == ["OTHER"])
    }

    @Test func theNewTicketIsKeptOutOfTheLog() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = ActivityLog(folder: folder)
        (outside.activity, outside.ticket) = (log, "TICKET-1")
        let model = await signedIn()
        outside.clock += 3601
        await model.keepSignedIn()
        #expect(log.clean("a TICKET-1+ b") == "a [hidden] b")
    }

    // MARK: Subscriptions

    func subscription(_ id: String, _ standing: Subscription.Standing) -> Subscription { Subscription(id: id, title: "Sub \(id)", standing: standing) }

    @Test func aBannedSubscriptionIsNotPlayed() async {
        outside.subscriptions = [subscription("A", .banned)]
        let model = await tests.opened()
        await model.play()
        #expect(model.phase == .error("SSG has blocked this account from playing LOTRO. Only SSG's support can help with that.") && outside.requests.isEmpty)
    }

    /// LOTRO is free to play, so SSG's launcher lets these in too.
    @Test(arguments: [Subscription.Standing.active, .suspended, .expired, .expiredTrial, .unknown]) func theOthersArePlayed(standing: Subscription.Standing) async {
        outside.subscriptions = [subscription("A", standing)]
        await tests.opened().play()
        #expect(outside.requests.map(\.subscription.id) == ["A"])
    }

    @Test func aBannedSubscriptionIsNotChosenAgain() async {
        outside.subscriptions = [subscription("A", .active), subscription("B", .active), subscription("C", .active)]
        tests.settings.keepOpen = true
        let model = await tests.opened()
        await model.play()
        await model.choose(outside.subscriptions[0])
        outside.subscriptions[0] = subscription("A", .banned)
        await model.play()
        #expect(model.phase == .chooseSubscription(outside.subscriptions) && outside.requests.count == 1)
        await model.choose(outside.subscriptions[0])
        #expect(model.phase == .chooseSubscription(outside.subscriptions) && outside.requests.count == 1)
        await model.choose(outside.subscriptions[1])
        #expect(outside.requests.map(\.subscription.id) == ["A", "B"])
    }

    @Test(arguments: [(Subscription.Standing.suspended, "The game closed right after it started. SSG says that this subscription is suspended."),
                      (.expired, "The game closed right after it started. SSG says that this subscription has expired."),
                      (.expiredTrial, "The game closed right after it started. SSG says that this trial has expired."),
                      (.active, "The game closed right after it started."), (.unknown, "The game closed right after it started.")])
    func aSubscriptionProblemIsNamedWhenTheGameCloses(standing: Subscription.Standing, text: String) async {
        outside.subscriptions = [subscription("A", standing)]
        outside.starts = [.exitedEarly]
        let model = await tests.opened()
        await model.play()
        guard case .error(let message) = model.phase else { Issue.record("\(model.phase)"); return }
        #expect(message.english == text)
    }

    @Test func theChoiceNamesTheState() {
        let words = [Subscription.Standing.active, .unknown, .suspended, .expired, .expiredTrial, .banned].map { subscription("A", $0).label.english }
        #expect(words == ["Sub A", "Sub A", "Sub A (suspended)", "Sub A (expired)", "Sub A (trial expired)", "Sub A (blocked by SSG)"])
    }

    /// Trying again by itself isn't worth an interruption each time.
    @Test func voiceOverSaysOnlyOnceThatThePatchServerIsSilent() {
        func said(_ old: LauncherModel.Phase, _ new: LauncherModel.Phase) -> String? {
            Announcement(from: Status(phase: old, isRetryingItself: true), to: Status(phase: new, isRetryingItself: true))?.text.english
        }
        #expect(said(.patchServerSilent, .checking) == nil && said(.checking, .patchServerSilent) == nil)
        #expect(said(.checking, .ready) != nil)
        // Someone waits to play, so it's news.
        #expect(Announcement(from: Status(phase: .checking, early: .waiting, isRetryingItself: true), to: Status(phase: .patchServerSilent, isRetryingItself: true)) != nil)
    }
}
