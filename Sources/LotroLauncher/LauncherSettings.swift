import Foundation
import LotroKit
import Observation

/// What an account was last played with.
struct AccountChoices: Equatable {
    var world, subscription: String?
}

/// The person's choices, kept in user defaults.
@MainActor @Observable final class LauncherSettings {
    var useTouchID: Bool { didSet { store.set(useTouchID, forKey: "useTouchID") } }
    var askBeforeUpdating: Bool { didSet { store.set(askBeforeUpdating, forKey: "askBeforeUpdating") } }
    var keepOpen: Bool { didSet { store.set(keepOpen, forKey: "keepOpen") } }
    var playsAfterSignIn: Bool { didSet { store.set(playsAfterSignIn, forKey: "playsAfterSignIn") } }
    var tellsWhenBack: Bool { didSet { store.set(tellsWhenBack, forKey: "tellsWhenBack") } }
    var preCache: Bool { didSet { store.set(preCache, forKey: "preCache") } }
    var resetDisplayOnce: Bool { didSet { store.set(resetDisplayOnce, forKey: "resetDisplayOnce") } }
    var client: GameRunner.Client { didSet { store.set(client.rawValue, forKey: "client") } }
    /// The language that the game is in now. It changes only once another one is complete.
    var gameLanguage: GameLanguage { didSet { store.set(gameLanguage.rawValue, forKey: "gameLanguage") } }
    /// The language that the game was last played in from here.
    var playedLanguage: GameLanguage { didSet { store.set(playedLanguage.rawValue, forKey: "playedLanguage") } }
    /// This one and the subscription are for whoever isn't saved. Saved accounts have their own.
    var lastWorld: String? { didSet { store.set(lastWorld, forKey: "lastWorld") } }
    /// Fills in the sign-in form, so that only the password is needed after signing out.
    var lastUsername: String? { didSet { store.set(lastUsername, forKey: "lastUsername") } }
    var subscriptionID: String? { didSet { store.set(subscriptionID, forKey: "subscriptionID") } }
    var crossOverPath: String? { didSet { store.set(crossOverPath, forKey: "crossOverPath") } }
    /// What was seen of SSG's test server.
    var bullroarer: BullroarerWatch.History { didSet { store.set(try? JSONEncoder().encode(bullroarer), forKey: "bullroarer") } }
    /// The date of the last alert from SSG that was read. Older ones don't come back.
    var lastAlert: Date? { didSet { store.set(lastAlert, forKey: "lastAlert") } }
    var bottlesPath: String? { didSet { store.set(bottlesPath, forKey: "bottlesPath") } }

    /// The saved account that was chosen last.
    var accountID: String? { didSet { store.set(accountID, forKey: "account") } }
    private var accountChoices: [String: [String: String]] { didSet { store.set(accountChoices, forKey: "accountChoices") } }

    @ObservationIgnored private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        store.register(defaults: ["useTouchID": true, "playsAfterSignIn": true, "tellsWhenBack": true, "preCache": true])
        useTouchID = store.bool(forKey: "useTouchID")
        askBeforeUpdating = store.bool(forKey: "askBeforeUpdating")
        keepOpen = store.bool(forKey: "keepOpen")
        playsAfterSignIn = store.bool(forKey: "playsAfterSignIn")
        tellsWhenBack = store.bool(forKey: "tellsWhenBack")
        preCache = store.bool(forKey: "preCache")
        resetDisplayOnce = store.bool(forKey: "resetDisplayOnce")
        client = store.string(forKey: "client").flatMap(GameRunner.Client.init(rawValue:)) ?? .x64
        gameLanguage = store.string(forKey: "gameLanguage").flatMap(GameLanguage.init(rawValue:)) ?? .english
        playedLanguage = store.string(forKey: "playedLanguage").flatMap(GameLanguage.init(rawValue:)) ?? .english
        lastWorld = store.string(forKey: "lastWorld")
        lastUsername = store.string(forKey: "lastUsername")
        subscriptionID = store.string(forKey: "subscriptionID")
        crossOverPath = store.string(forKey: "crossOverPath")
        bullroarer = store.data(forKey: "bullroarer").flatMap { try? JSONDecoder().decode(BullroarerWatch.History.self, from: $0) } ?? .init()
        lastAlert = store.object(forKey: "lastAlert") as? Date
        bottlesPath = store.string(forKey: "bottlesPath")
        accountID = store.string(forKey: "account")
        accountChoices = store.dictionary(forKey: "accountChoices") as? [String: [String: String]] ?? [:]
    }

    /// By a saved account's ID, or `nil` for whoever isn't saved.
    subscript(account: String?) -> AccountChoices {
        get {
            guard let account else { return AccountChoices(world: lastWorld, subscription: subscriptionID) }
            return AccountChoices(world: accountChoices[account]?["world"], subscription: accountChoices[account]?["subscription"])
        }
        set {
            guard let account else { return (lastWorld, subscriptionID) = (newValue.world, newValue.subscription) }
            let choices = ["world": newValue.world, "subscription": newValue.subscription].compactMapValues(\.self)
            accountChoices[account] = choices.isEmpty ? nil : choices
        }
    }

    func forgetSavedAccounts() { (accountID, accountChoices) = (nil, [:]) }
}
