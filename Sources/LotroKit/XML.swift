import Foundation

enum XML {
    static func parse(_ data: Data) throws -> XMLElement {
        guard let root = try XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever).rootElement() else {
            throw URLError(.cannotParseResponse)
        }
        return root
    }

    static func escape(_ text: String) -> String {
        text.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;").replacing("'", with: "&apos;")
    }
}

extension XMLElement {
    /// Every descendant with this name, ignoring namespaces, in document order.
    func all(_ name: String) -> [XMLElement] {
        (children ?? []).compactMap { $0 as? XMLElement }.flatMap { child in
            (child.localName == name ? [child] : []) + child.all(name)
        }
    }

    func text(_ name: String) -> String? {
        all(name).first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
