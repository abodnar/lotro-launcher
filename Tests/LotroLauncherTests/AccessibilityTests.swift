import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// What VoiceOver finds in the window.
@MainActor @Suite struct AccessibilityTests {
    struct Element { let role, label, value, hint: String }

    let tests = LauncherModelTests()

    /// Every element of a view, in the order that VoiceOver goes through them.
    func elements(of view: some View) async throws -> [Element] {
        // SwiftUI makes them only once something like VoiceOver asks the app to.
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 900, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func read(_ element: AnyObject) -> [Element] {
            func ask(_ name: String) -> Any? { element.responds(to: NSSelectorFromString(name)) ? element.perform(NSSelectorFromString(name))?.takeUnretainedValue() : nil }
            func text(_ name: String) -> String { ask(name).map { "\($0)" } ?? "" }
            let own = Element(role: text("accessibilityRole"), label: text("accessibilityLabel"), value: text("accessibilityValue"), hint: text("accessibilityHelp"))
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
