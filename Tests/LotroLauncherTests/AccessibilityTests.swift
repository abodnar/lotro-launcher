import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// What VoiceOver finds in the window.
@MainActor @Suite struct AccessibilityTests {
    struct Element { let role, label, title, value, hint: String }

    let tests = LauncherModelTests()

    /// Every element of a view, in the order that VoiceOver goes through them.
    func elements(of view: some View) async throws -> [Element] {
        // SwiftUI makes them only once something like VoiceOver asks the app to.
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
        await TestWindow.waitForTurn()
        defer { TestWindow.isOpen = false }
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 900, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func read(_ element: AnyObject) -> [Element] {
            func ask(_ name: String) -> Any? { element.responds(to: NSSelectorFromString(name)) ? element.perform(NSSelectorFromString(name))?.takeUnretainedValue() : nil }
            func text(_ name: String) -> String { ask(name).map { ($0 as? NSAttributedString)?.string ?? "\($0)" } ?? "" }
            let own = Element(role: text("accessibilityRole"), label: text("accessibilityLabel"), title: text("accessibilityTitle"), value: text("accessibilityValue"), hint: text("accessibilityHelp"))
            return [own] + (ask("accessibilityChildren") as? [AnyObject] ?? []).flatMap(read)
        }
        return read(host)
    }

    @Test func theFieldsKeepTheirNamesOnceFilledIn() async throws {
        let model = await tests.opened()
        model.show(.needsSignIn(message: nil))
        model.signInName = "typed"
        let fields = try await elements(of: FooterView(model: model)).filter { $0.role == "AXTextField" }
        #expect(fields.map(\.label) == ["Username", "Password"])
    }

    @Test(arguments: [true, false]) func theSignInButtonSaysWhenItStartsTheGame(starts: Bool) async throws {
        tests.settings.lastWorld = "Peregrin"
        tests.settings.playsAfterSignIn = starts
        let model = await tests.opened()
        model.show(.needsSignIn(message: nil))
        let buttons = try await elements(of: FooterView(model: model)).filter { $0.role == "AXButton" }.map(\.label)
        #expect(buttons == [starts ? "Sign In and Play" : "Sign In"])
    }

    /// The whole text would be read before anything else could be.
    @Test func newsIsReadAsATitleAndADate() async throws {
        let item = NewsItem(id: "1", title: "Fireworks", link: URL(string: "https://www.lotro.com")!, date: Date(timeIntervalSince1970: 1_800_000_000), summary: "Bring a blanket.")
        let found = try await elements(of: NewsView(items: [item])).filter { $0.role == "AXButton" && !$0.label.isEmpty }.map(\.label)
        #expect(found == ["Fireworks, \(item.date.formatted(.dateTime.month(.wide).day()))"])
    }

    /// More than fit in the window, as in SSG's feed. Items out of view must be there too, for the arrow keys.
    @Test func everyNewsItemCanBeReached() async throws {
        let items = (1...30).map { NewsItem(id: "\($0)", title: "Item \($0)", link: URL(string: "https://www.lotro.com")!, date: .now, summary: "") }
        let found = try await elements(of: NewsView(items: items).frame(height: 400)).filter { $0.role == "AXButton" && $0.label.hasPrefix("Item") }
        #expect(found.count == 30)
    }

    /// The items of the menu at the top right, with a mark for the one that's checked.
    func accountMenu(_ model: LauncherModel) -> [String] {
        let menu = NSHostingMenu(rootView: AccountMenu(model: model))
        menu.update()
        return menu.items.map { $0.isSeparatorItem ? "-" : ($0.state == .on ? "✓ " : "") + $0.title }
    }

    @Test func theAccountMenuListsAccountsOnceThereAreTwo() async throws {
        let model = await tests.opened()
        #expect(accountMenu(model) == ["Add Account…", "Sign Out"])
        tests.outside.logins.append(Credentials(username: "you", password: "pw2"))
        await model.open()
        #expect(accountMenu(model) == ["✓ me", "you", "-", "Add Account…", "Sign Out of “me”"])
        model.addAccount()
        await model.signIn(username: "guest", password: "x", remember: false)
        #expect(accountMenu(model) == ["me", "you", "-", "Add Account…", "Sign Out of “guest”"])
    }

    @Test func theAccountMenuSaysWhatItIs() async throws {
        let found = try await elements(of: MainView(model: await tests.opened()))
        // macOS 27 gives it as a title.
        #expect(found.contains { [$0.label, $0.title].contains("Account: me") })
    }

    @Test func theWorldMenuSaysItsNameOnce() async throws {
        let found = try await elements(of: FooterView(model: await tests.opened()))
        #expect(found.filter { $0.role == "AXPopUpButton" }.map(\.label) == ["World"])
    }

    /// The help tag has the same words, for when they don't fit.
    @Test(arguments: [LauncherModel.Phase.updateFailed("Reason."), .needsSignIn(message: "Reason.")]) func aReasonIsReadOnce(phase: LauncherModel.Phase) async throws {
        let model = await tests.opened()
        model.show(phase)
        let found = try await elements(of: FooterView(model: model)).filter { $0.role == "AXStaticText" }
        #expect(!found.isEmpty && found.allSatisfy { $0.hint.isEmpty })
    }

    @Test func aBannerThatLeadsNowhereIsNotAButton() async throws {
        BannerView.sample = ImageRenderer(content: Color.red.frame(width: 20, height: 20)).cgImage
        defer { BannerView.sample = nil }
        func buttons(_ target: URL?) async throws -> Int { try await elements(of: BannerView(source: nil, target: target)).count { $0.role == "AXButton" } }
        #expect(try await buttons(URL(string: "https://www.lotro.com")) == 1)
        #expect(try await buttons(nil) == 0)
    }
}
