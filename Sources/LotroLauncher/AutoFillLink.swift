import AppKit
import SwiftUI

/// Makes the password field the one after the username field in the window's Tab order.
///
/// macOS 15 fills in a saved login from the password field, and takes the field before it for the username.
/// AppKit works out that order when a window opens, so fields that SwiftUI adds later have no neighbours, and only the password is filled in.
/// macOS looks for the neighbour as soon as the cursor arrives, so this also places the cursor, after linking the fields.
/// `FocusState` isn't used for that. It sometimes did nothing for a form that had only just appeared.
struct AutoFillLink: NSViewRepresentable {
    /// The field that gets the cursor.
    let start: NSTextContentType

    func makeNSView(context: Context) -> LinkingView { LinkingView(start: start) }
    func updateNSView(_ view: LinkingView, context: Context) {}

    final class LinkingView: NSView {
        private let start: NSTextContentType

        init(start: NSTextContentType) {
            self.start = start
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // The fields are added in the same pass, but after this view.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let content = window.contentView else { return }
                let fields = Self.fields(in: content)
                if let username = fields.first(where: { $0.contentType == .username }) {
                    username.nextKeyView = fields.first { $0.contentType == .password }
                }
                if let field = fields.first(where: { $0.contentType == self.start }) { window.makeFirstResponder(field) }
            }
        }

        private static func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields(in: $0) }
        }
    }
}
