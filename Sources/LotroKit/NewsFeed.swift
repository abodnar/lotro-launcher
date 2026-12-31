import Foundation

public struct NewsItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let link: URL
    public let date: Date
    public let summary: String
    /// How SSG marked it. Most items have no mark.
    public let category: String
    /// Whether SSG's launcher would show it in a window of its own.
    public var isAlert: Bool { Self.isAlert(category) }

    public init(id: String, title: String, link: URL, date: Date, summary: String, category: String = "") {
        self.id = id
        self.title = title
        self.link = link
        self.date = date
        self.summary = summary
        self.category = category
    }

    fileprivate static func isAlert(_ category: String) -> Bool { ["high", "fatal"].contains { category.lowercased().contains($0) } }
}

public func parseNews(_ data: Data) throws -> [NewsItem] {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    var items: [NewsItem] = [], places: [String: Int] = [:]
    for item in try XML.parse(data).all("item") {
        let detail = item.text("description") ?? "", category = item.all("category").compactMap(\.stringValue).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title = item.text("title"), let published = item.text("pubDate"), let date = format.date(from: published) else { continue }
        // Bullroarer's items have a link only in their text.
        var address = item.text("link") ?? detail.firstMatch(of: /href=.(https:[^\x22\x27]+)/).map { String($0.1) } ?? ""
        var id = "\(address) \(title)", link = usable(address)
        if link == nil, NewsItem.isAlert(category) {
            // An alert is too important to leave out only because of its link.
            address = "https://www.lotro.com/home/news"
            (id, link) = ("\(address) \(title) \(published)", usable(address))
        }
        guard let link else { continue }
        let new = NewsItem(id: id, title: title, link: link, date: date, summary: plainText(detail), category: category)
        // The feed sometimes lists the same post twice. The mark may be on either.
        if let place = places[id] {
            if new.isAlert, !items[place].isAlert { items[place] = new }
        } else {
            places[id] = items.count
            items.append(new)
        }
    }
    return items
}

private func usable(_ address: String) -> URL? {
    guard let link = URL(string: address), link.scheme == "https", link.host?.isEmpty == false else { return nil }
    return link
}

private func plainText(_ html: String) -> String {
    let text = html
        .replacing(/\s*\n\s*/, with: " ")
        .replacing(/(?i)<br\s*\/?>|<\/(p|li|h\d|div)>/, with: "\n")
        .replacing(/<[^>]*>/, with: "")
        .replacing("&nbsp;", with: " ")
    let decoded = CFXMLCreateStringByUnescapingEntities(nil, text as CFString, nil) as String? ?? text
    return decoded.replacing("\u{200B}", with: "").replacing("\u{A0}", with: " ")
        .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains { $0.isLetter || $0.isNumber } }.joined(separator: "\n")
}
