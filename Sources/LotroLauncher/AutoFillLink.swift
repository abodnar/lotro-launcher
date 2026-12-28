import AppKit
import SwiftUI

/// Makes the password field the one after the username field in the window's Tab order.
///
/// macOS 15 fills in a saved login from the password field, and takes the field before it for the username.
/// AppKit works out that order when a window opens, so fields that SwiftUI adds later have no neighbours, and only the password is filled in.
/// macOS looks for the neighbour as soon as the cursor arrives, so place the cursor in `onLinked`.
struct AutoFillLink: NSViewRepresentable {
    let onLinked: () -> Void

    func makeNSView(context: Context) -> LinkingView { LinkingView(onLinked: onLinked) }
    func updateNSView(_ view: LinkingView, context: Context) {}

    final class LinkingView: NSView {
        private let onLinked: () -> Void

        init(onLinked: @escaping () -> Void) {
            self.onLinked = onLinked
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // The fields are added in the same pass, but after this view.
            DispatchQueue.main.async { [weak self] in
                guard let self, let content = window?.contentView else { return }
                let fields = Self.fields(in: content)
                if let username = fields.first(where: { $0.contentType == .username }) {
                    username.nextKeyView = fields.first { $0.contentType == .password }
                }
                onLinked()
            }
        }

        private static func fields(in view: NSView) -> [NSTextField] {
            view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields(in: $0) }
        }
    }
}
