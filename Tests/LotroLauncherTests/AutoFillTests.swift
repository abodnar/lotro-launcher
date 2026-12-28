import AppKit
@testable import LotroKit
import SwiftUI
import Testing
@testable import LotroLauncher

/// macOS fills in the username only if it's the field before the password in the window's Tab order.
@MainActor @Suite struct AutoFillTests {
    let tests = LauncherModelTests()

    func fields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + view.subviews.flatMap(fields)
    }

    /// A busy Mac can take far longer than usual to show a form and place the cursor.
    func wait(_ isDone: @MainActor () -> Bool) async throws {
        let start = ContinuousClock.now
        while !isDone(), ContinuousClock.now - start < .seconds(10) { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Shows the bottom of the window. Returns whether the password's neighbour was right each time the cursor moved, which is when macOS looks.
    func watchCursor(_ model: LauncherModel, during work: (NSWindow) async throws -> Void) async throws -> [Bool] {
        await TestWindow.waitForTurn()
        defer { TestWindow.isOpen = false }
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
        try await wait {
            let found = fields(in: window.contentView!), username = found.first { !($0 is NSSecureTextField) }, password = found.first { $0 is NSSecureTextField }
            return found.count == 2 && username?.nextValidKeyView === password && (cursorInUsername ? username : password)?.currentEditor() != nil
        }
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
            if fromForm { try await wait { !fields(in: window.contentView!).isEmpty } }
            fields(in: window.contentView!).first { $0 is NSSecureTextField }?.stringValue = "half"
            let before = fields(in: window.contentView!)
            #expect(before.isEmpty == !fromForm)
            for _ in 0..<2 {
                model.addAccount()
                try await expectLinked(in: window, cursorInUsername: true)
                let new = fields(in: window.contentView!)
                #expect(new.allSatisfy { $0.stringValue.isEmpty } && !new.contains { field in before.contains { $0 === field } })
                model.cancelAdding()
                if fromForm {
                    try await expectLinked(in: window, cursorInUsername: false)
                } else {
                    try await wait { fields(in: window.contentView!).isEmpty }
                    #expect(fields(in: window.contentView!).isEmpty)
                }
            }
        }
        #expect(!wasLinked.isEmpty && !wasLinked.contains(false))
    }

    /// About one form in fifty came up without the cursor while SwiftUI's `FocusState` placed it.
    @Test func everyFormGetsTheCursor() async throws {
        tests.outside.loginError = .rejected(message: "No.")
        let model = await tests.opened()
        await model.play()
        _ = try await watchCursor(model) { window in
            for round in 0..<50 {
                if round.isMultiple(of: 2) { model.addAccount() } else { model.cancelAdding() }
                @MainActor func hasCursor() -> Bool {
                    let field = fields(in: window.contentView!).first { ($0 is NSSecureTextField) != round.isMultiple(of: 2) }
                    return field?.currentEditor() != nil
                }
                try await wait(hasCursor)
                let isPlaced = hasCursor()
                try #require(isPlaced, "Form \(round)")
            }
        }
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

/// SwiftUI's text fields share one editor between all windows, so a form in one takes the cursor away from another. Tests therefore open theirs in turn.
@MainActor enum TestWindow {
    static var isOpen = false

    static func waitForTurn() async {
        while isOpen { try? await Task.sleep(for: .milliseconds(2)) }
        isOpen = true
    }
}
