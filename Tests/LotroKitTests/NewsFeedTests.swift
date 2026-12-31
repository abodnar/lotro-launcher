import Foundation
import Testing
@testable import LotroKit

@Suite struct NewsFeedTests {
    func item(_ link: String, _ description: String = "", title: String = "T") -> Data {
        Data("<rss><channel><item><title>\(title)</title><link>\(link)</link><description>\(XML.escape(description))</description><pubDate>Thu, 24 Dec 2026 08:00:00 -0800</pubDate></item></channel></rss>".utf8)
    }

    @Test func readsAFeed() throws {
        let news = try parseNews(try fixture("news.xml"))
        let first = try #require(news.first)
        #expect(first.title == "Mushroom Week: December 24th - 31st!")
        #expect(first.link.absoluteString == "https://www.lotro.com/news/mushroom-week-en?locale=en_US")
        #expect(first.date == ISO8601DateFormatter().date(from: "2026-12-24T16:00:00Z"))
        #expect(first.summary == "A Week of Mushrooms! - Basket #4\n20% more mushrooms in the Shire\n30% fewer angry farmers\nNow through December 31st!\nAlso in the market:\nFresh bread & honey")
        #expect(news.count == 5)
        #expect(Set(news.map(\.id)).count == news.count)
        for item in news { #expect(!item.summary.contains("<") && !item.summary.contains("&nbsp;") && !item.summary.contains("\u{200B}")) }
    }

    @Test func turnsHTMLIntoText() throws {
        let news = try parseNews(item("https://www.lotro.com/a", "<p>Tom &amp; Jerry&#8217;s<br />new&nbsp;<a href=\"https://x.y\">link</a></p>\n<p></p><p>End &lt;3</p>"))
        #expect(news.first?.summary == "Tom & Jerry’s\nnew link\nEnd <3")
    }

    @Test(arguments: ["http://www.lotro.com/a", "javascript:alert(1)", "file:///etc/passwd", ""]) func dropsLinksThatAreNotHTTPS(link: String) throws {
        #expect(try parseNews(item(link)).isEmpty)
    }

    /// As in Bullroarer's feed.
    @Test func anItemWithoutALinkUsesTheOneInItsText() throws {
        func feed(_ address: String) -> Data {
            let text = "<p>The server is: <strong>Open</strong></p>\n<p><a href=\"\(address)\" target=\"_blank\">Read more.</a></p>>"
            return Data("<rss><channel><item><title>T</title><description>\(XML.escape(text))</description><pubDate>Thu, 24 Dec 2026 08:00:00 -0800</pubDate></item></channel></rss>".utf8)
        }
        let news = try parseNews(feed("https://forums.lotro.com/a"))
        #expect(news.map(\.link.absoluteString) == ["https://forums.lotro.com/a"] && news.first?.summary == "The server is: Open\nRead more.")
        #expect(try parseNews(feed("http://forums.lotro.com/a")).isEmpty)
    }

    /// SSG's launcher looks for these words anywhere in the category.
    @Test(arguments: [("", false), ("high", true), ("Priority: HIGH", true), ("Fatal", true), ("low", false), ("Events", false)])
    func theCategorySaysWhetherItIsAnAlert(category: String, isAlert: Bool) throws {
        func feed(link: String) -> Data {
            Data("<rss><channel><item><title>T</title>\(link)<category>\(category)</category><pubDate>Thu, 24 Dec 2026 08:00:00 -0800</pubDate></item></channel></rss>".utf8)
        }
        let item = try #require(try parseNews(feed(link: "<link>https://www.lotro.com/a</link>")).first)
        #expect(item.category == category && item.isAlert == isAlert && item.link.absoluteString == "https://www.lotro.com/a")
        // An alert isn't lost if its link can't be used.
        for link in ["", "<link>http://www.lotro.com/a</link>", "<link>javascript:x</link>", "<link>https:///x</link>", "<link>https:foo</link>"] {
            #expect(try parseNews(feed(link: link)).map(\.link.absoluteString) == (isAlert ? ["https://www.lotro.com/home/news"] : []))
        }
    }

    @Test func noAlertIsLostToAnotherItem() throws {
        func item(_ link: String, _ category: String, day: Int) -> String {
            "<item><title>T</title><link>\(link)</link>\(category)<pubDate>Thu, \(day) Dec 2026 08:00:00 -0800</pubDate></item>"
        }
        func news(_ items: String...) throws -> [NewsItem] { try parseNews(Data("<rss>\(items.joined())</rss>".utf8)) }
        let mark = "<category>high</category>", page = "https://www.lotro.com/a"
        #expect(try news(item(page, "", day: 24), item(page, mark, day: 24)).map(\.isAlert) == [true])
        #expect(try news(item(page, mark, day: 24), item(page, "", day: 24)).map(\.isAlert) == [true])
        // The same title on two days, without a link to tell them apart.
        #expect(Set(try news(item("", mark, day: 23), item("", mark, day: 24)).map(\.id)).count == 2)
    }

    @Test func somethingElseIsNotAFeed() {
        #expect(throws: (any Error).self) { try parseNews(Data("not xml".utf8)) }
    }

    @Test func warmingWithoutTheFileIsHarmless() async throws {
        let folder = try TemporaryFolder()
        #expect(await warmGameLogic(in: folder.url) == 0)
    }

    @Test func warmingReadsTheWholeFile() async throws {
        let folder = try TemporaryFolder()
        try Data(count: 9_000_000).write(to: folder.url.appending(path: "client_gamelogic.dat"))
        #expect(await warmGameLogic(in: folder.url) == 9_000_000)
    }
}
