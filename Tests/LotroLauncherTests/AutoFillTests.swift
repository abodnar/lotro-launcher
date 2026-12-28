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

    /// The form appears after the window does, as it does once the update check is done.
    @Test(arguments: ["", "remembered"]) func theFieldsAreLinkedBeforeTheCursorIsPlaced(name: String) async throws {
        let model = await tests.opened()
        let window = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 900, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: FooterView(model: model))
        try await Task.sleep(for: .milliseconds(100))
        try #require(fields(in: window.contentView!).isEmpty)

        // What the password's neighbour is each time the cursor moves, which is when macOS looks.
        var wasLinked: [Bool] = []
        let watch = window.observe(\.firstResponder) { window, _ in
            MainActor.assumeIsolated {
                let found = self.fields(in: window.contentView!)
                guard found.contains(where: { $0.currentEditor() != nil || window.firstResponder === $0 }) else { return }
                wasLinked.append(found.first { $0 is NSSecureTextField }?.previousKeyView === found.first { !($0 is NSSecureTextField) })
            }
        }
        defer { watch.invalidate() }
        model.signInName = name
        for message: Message? in [nil, "The username or password is wrong."] {
            model.show(.needsSignIn(message: message))
            try await Task.sleep(for: .milliseconds(200))
            let found = fields(in: window.contentView!)
            let username = try #require(found.first { !($0 is NSSecureTextField) }), password = try #require(found.first { $0 is NSSecureTextField })
            #expect(username.nextValidKeyView === password)
            #expect(password.previousValidKeyView === username)
            #expect((name.isEmpty ? username : password).currentEditor() != nil)
        }
        #expect(!wasLinked.isEmpty && !wasLinked.contains(false))
    }
}
