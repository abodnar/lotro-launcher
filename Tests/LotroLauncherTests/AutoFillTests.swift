import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// macOS fills in the username only if it's the field before the password in the window's Tab order.
/// Two windows with a form at once can keep each other from getting the cursor, so these run one after another.
@MainActor @Suite(.serialized) struct AutoFillTests {
    let tests = LauncherModelTests()

    func fields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
    }

    /// Shows the bottom of the window. Returns whether the password's neighbour was right each time the cursor moved, which is when macOS looks.
    func watchCursor(_ model: LauncherModel, during work: (NSWindow) async throws -> Void) async throws -> [Bool] {
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 900, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: FooterView(model: model))
        try await Task.sleep(for: .milliseconds(100))
        var wasLinked: [Bool] = []
        let watch = window.observe(\.firstResponder) { window, _ in
            MainActor.assumeIsolated {
                let found = self.fields(in: window.contentView!)
                // The window itself has the focus while a form goes away.
                guard window.firstResponder !== window, found.contains(where: { $0.currentEditor() != nil || window.firstResponder === $0 }) else { return }
                wasLinked.append(found.first { $0 is NSSecureTextField }?.previousKeyView === found.first { !($0 is NSSecureTextField) })
            }
        }
        defer { watch.invalidate() }
        try await work(window)
        return wasLinked
    }

    func expectLinked(in window: NSWindow, cursorInUsername: Bool) async throws {
        try await Task.sleep(for: .milliseconds(200))
        let found = fields(in: window.contentView!)
        #expect(found.count == 2)
        let username = try #require(found.first { !($0 is NSSecureTextField) }), password = try #require(found.first { $0 is NSSecureTextField })
        #expect(username.nextValidKeyView === password)
        #expect(password.previousValidKeyView === username)
        #expect((cursorInUsername ? username : password).currentEditor() != nil)
    }

    /// The form appears after the window does, as it does once the update check is done.
    @Test(arguments: ["", "remembered"]) func theFieldsAreLinkedBeforeTheCursorIsPlaced(name: String) async throws {
        let model = await tests.opened()
        let wasLinked = try await watchCursor(model) { window in
            try #require(fields(in: window.contentView!).isEmpty)
            model.signInName = name
            for message: Message? in [nil, "The username or password is wrong."] {
                model.show(.needsSignIn(message: message))
                try await expectLinked(in: window, cursorInUsername: name.isEmpty)
            }
        }
        #expect(!wasLinked.isEmpty && !wasLinked.contains(false))
    }

    /// Add Account… can replace a form that's already there, for another account.
    @Test(arguments: [true, false]) func theFieldsForAnotherAccountAreNewAndLinked(fromForm: Bool) async throws {
        tests.outside.loginError = .rejected(message: "No.")
        let model = await tests.opened()
        if fromForm { await model.play() }
        let wasLinked = try await watchCursor(model) { window in
            fields(in: window.contentView!).first { $0 is NSSecureTextField }?.stringValue = "half"
            let before = fields(in: window.contentView!)
            #expect(before.isEmpty == !fromForm)
            for _ in 0..<2 {
                model.addAccount()
                try await expectLinked(in: window, cursorInUsername: true)
                let new = fields(in: window.contentView!)
                #expect(new.allSatisfy { $0.stringValue.isEmpty } && !new.contains { field in before.contains { $0 === field } })
                model.cancelAdding()
                try await Task.sleep(for: .milliseconds(200))
                if fromForm { try await expectLinked(in: window, cursorInUsername: false) } else { #expect(fields(in: window.contentView!).isEmpty) }
            }
        }
        #expect(!wasLinked.isEmpty && !wasLinked.contains(false))
    }

    @Test func addingAnAccountCanBeCancelled() async throws {
        let model = await tests.opened()
        model.show(.needsSignIn(message: nil))
        func buttons() async throws -> [String] { try await AccessibilityTests().elements(of: FooterView(model: model)).filter { $0.role == "AXButton" }.map(\.label) }
        #expect(try await buttons() == ["Sign In"])
        model.addAccount()
        #expect(try await buttons() == ["Cancel", "Sign In"])
    }
}
