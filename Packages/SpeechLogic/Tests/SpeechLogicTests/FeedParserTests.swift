import XCTest
@testable import SpeechLogic

/// The feed parser's tests.
///
/// WHY these cases: a feed URL used to be imported as if it were a web
/// PAGE — Readability found no article in it and the importer fell
/// through to a regex tag-stripper, so the reader got a wall of raw XML.
/// The parser is the first half of the fix (the second half is the
/// importer wiring), and it has to survive the shapes real feeds use:
/// RSS 2.0, Atom, RSS 1.0/RDF and JSON Feed — plus the two things that
/// silently broke feeds before, an HTML named entity in a description
/// (XML rejects the WHOLE document) and `content:encoded` colliding with
/// Atom's `content`.
final class FeedParserTests: XCTestCase {

    // MARK: - Fixtures

    private let rss2 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel>
        <title>Example Blog</title>
        <link>https://example.com/</link>
        <description>Notes from the example</description>
        <item>
          <title>First post</title>
          <link>https://example.com/first</link>
          <description><![CDATA[<p>The short version.</p>]]></description>
          <content:encoded><![CDATA[<p>The full body of the first post.</p>]]></content:encoded>
          <pubDate>Wed, 02 Oct 2002 13:00:00 GMT</pubDate>
          <author>alice@example.com</author>
        </item>
        <item>
          <title>Second post</title>
          <link>https://example.com/second</link>
          <description>Just a teaser.</description>
          <pubDate>Tue, 01 Jan 2030 09:30:00 +0200</pubDate>
          <dc:creator xmlns:dc="http://purl.org/dc/elements/1.1/">Bob</dc:creator>
        </item>
      </channel>
    </rss>
    """

    private let atom = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom Example</title>
      <link rel="self" href="https://atom.example/feed.xml"/>
      <link rel="alternate" href="https://atom.example/"/>
      <entry>
        <title>Atom entry</title>
        <link rel="alternate" href="https://atom.example/entry-1"/>
        <id>tag:atom.example,2026:1</id>
        <published>2026-05-04T10:20:30Z</published>
        <updated>2026-05-05T10:20:30Z</updated>
        <author><name>Carol</name></author>
        <summary type="text">A short summary.</summary>
        <content type="html"><p>The full entry body.</p></content>
      </entry>
      <entry>
        <title>Second Atom entry</title>
        <link href="https://atom.example/entry-2"/>
        <updated>2026-05-06T10:20:30+02:00</updated>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Inline xhtml body.</p></div></content>
      </entry>
    </feed>
    """

    private let rdf = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
             xmlns="http://purl.org/rss/1.0/"
             xmlns:dc="http://purl.org/dc/elements/1.1/">
      <channel rdf:about="https://rdf.example/">
        <title>RDF Example</title>
        <link>https://rdf.example/</link>
        <description>An RSS 1.0 feed</description>
      </channel>
      <item rdf:about="https://rdf.example/one">
        <title>RDF item</title>
        <link>https://rdf.example/one</link>
        <description>The body of the RDF item.</description>
        <dc:date>2026-04-01T08:00:00Z</dc:date>
      </item>
    </rdf:RDF>
    """

    private let jsonFeed = """
    {
      "version": "https://jsonfeed.org/version/1.1",
      "title": "JSON Example",
      "home_page_url": "https://json.example/",
      "items": [
        {
          "title": "JSON item",
          "url": "https://json.example/one",
          "date_published": "2026-02-03T04:05:06.789Z",
          "authors": [{"name": "Dave"}],
          "content_html": "<p>The JSON body.</p>",
          "image": "https://json.example/pic.png"
        },
        {
          "title": "Second JSON item",
          "url": "https://json.example/two",
          "content_text": "Plain text, not HTML.",
          "attachments": [
            {"url": "https://json.example/file.pdf", "mime_type": "application/pdf"},
            {"url": "https://json.example/pic2.jpg", "mime_type": "image/jpeg"}
          ]
        }
      ]
    }
    """

    // MARK: - RSS 2.0

    func testParsesRSS2ChannelAndItems() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: rss2))
        XCTAssertEqual(feed.format, .rss)
        XCTAssertEqual(feed.title, "Example Blog")
        XCTAssertEqual(feed.link, URL(string: "https://example.com/"))
        XCTAssertEqual(feed.entries.count, 2)
        XCTAssertEqual(feed.entries[0].title, "First post")
        XCTAssertEqual(feed.entries[0].link, URL(string: "https://example.com/first"))
        XCTAssertEqual(feed.entries[0].author, "alice@example.com")
    }

    func testRSSContentEncodedIsTheFullBodyAndTheDescriptionTheSummary() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: rss2))
        let first = feed.entries[0]
        XCTAssertEqual(first.summary, "<p>The short version.</p>")
        XCTAssertEqual(first.content, "<p>The full body of the first post.</p>")
        // The long form wins for the body.
        XCTAssertEqual(first.bodyHTML, "<p>The full body of the first post.</p>")
        // A full body is NOT a teaser — no full-text extraction needed.
        XCTAssertFalse(first.needsFullText)
    }

    func testRSSSummaryOnlyEntryNeedsFullText() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: rss2))
        let second = feed.entries[1]
        XCTAssertEqual(second.title, "Second post")
        XCTAssertNil(second.content)
        XCTAssertEqual(second.bodyHTML, "Just a teaser.")
        XCTAssertTrue(second.needsFullText)
        // dc:creator is the author when there is no <author>.
        XCTAssertEqual(second.author, "Bob")
    }

    func testRSSDatesParse() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: rss2))
        let first = try XCTUnwrap(feed.entries[0].published)
        XCTAssertEqual(first.timeIntervalSince1970, 1033563600, accuracy: 1)
        XCTAssertNotNil(feed.entries[1].published)
    }

    // MARK: - Atom

    func testParsesAtomFeedAndEntries() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: atom))
        XCTAssertEqual(feed.format, .atom)
        XCTAssertEqual(feed.title, "Atom Example")
        // The alternate link is the page; the `self` link is not.
        XCTAssertEqual(feed.link, URL(string: "https://atom.example/"))
        XCTAssertEqual(feed.entries.count, 2)
        XCTAssertEqual(feed.entries[0].title, "Atom entry")
        XCTAssertEqual(feed.entries[0].link, URL(string: "https://atom.example/entry-1"))
        XCTAssertEqual(feed.entries[0].author, "Carol")
        XCTAssertEqual(feed.entries[0].summary, "A short summary.")
        XCTAssertEqual(feed.entries[0].content, "<p>The full entry body.</p>")
        XCTAssertNotNil(feed.entries[0].published)
    }

    func testAtomEntryWithoutRelUsesItsOnlyLink() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: atom))
        XCTAssertEqual(feed.entries[1].link, URL(string: "https://atom.example/entry-2"))
    }

    func testAtomInlineXHTMLContentSurvives() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: atom))
        let body = feed.entries[1].bodyHTML
        XCTAssertTrue(body.contains("Inline xhtml body."), "inline xhtml body was lost: \(body)")
    }

    // MARK: - RSS 1.0 / RDF

    func testParsesRDFItemsBesideTheChannel() throws {
        let feed = try XCTUnwrap(FeedParser.parse(xml: rdf))
        XCTAssertEqual(feed.format, .rdf)
        XCTAssertEqual(feed.title, "RDF Example")
        XCTAssertEqual(feed.entries.count, 1)
        XCTAssertEqual(feed.entries[0].title, "RDF item")
        XCTAssertEqual(feed.entries[0].bodyHTML, "The body of the RDF item.")
        XCTAssertNotNil(feed.entries[0].published)
    }

    // MARK: - JSON Feed

    func testParsesJSONFeed() throws {
        let feed = try XCTUnwrap(FeedParser.parse(data: Data(jsonFeed.utf8)))
        XCTAssertEqual(feed.format, .jsonFeed)
        XCTAssertEqual(feed.title, "JSON Example")
        XCTAssertEqual(feed.link, URL(string: "https://json.example/"))
        XCTAssertEqual(feed.entries.count, 2)
        XCTAssertEqual(feed.entries[0].title, "JSON item")
        XCTAssertEqual(feed.entries[0].author, "Dave")
        XCTAssertEqual(feed.entries[0].content, "<p>The JSON body.</p>")
        XCTAssertEqual(feed.entries[0].imageURL, URL(string: "https://json.example/pic.png"))
        XCTAssertNotNil(feed.entries[0].published)
    }

    func testJSONFeedPicksTheFirstImageAttachment() throws {
        let feed = try XCTUnwrap(FeedParser.parse(data: Data(jsonFeed.utf8)))
        // The PDF attachment is not the picture; the JPEG one is.
        XCTAssertEqual(feed.entries[1].imageURL, URL(string: "https://json.example/pic2.jpg"))
    }

    func testJSONThatIsNotAFeedIsRejected() {
        XCTAssertNil(FeedParser.parse(data: Data("{\"hello\":\"world\"}".utf8)))
    }

    // MARK: - Detection

    func testDetectsFeedsByContentType() {
        let rssData = Data(rss2.utf8)
        XCTAssertTrue(FeedParser.isFeed(contentType: "application/rss+xml", data: rssData))
        XCTAssertTrue(FeedParser.isFeed(contentType: "application/atom+xml", data: Data(atom.utf8)))
        XCTAssertTrue(FeedParser.isFeed(contentType: "application/feed+json", data: Data(jsonFeed.utf8)))
        XCTAssertFalse(FeedParser.isFeed(contentType: "text/html", data: Data("<html><body>hi</body></html>".utf8)))
    }

    func testSniffsFeedsWhenTheContentTypeLies() {
        XCTAssertTrue(FeedParser.isFeed(contentType: "text/html", data: Data(rss2.utf8)))
        XCTAssertTrue(FeedParser.isFeed(contentType: nil, data: Data(atom.utf8)))
        XCTAssertTrue(FeedParser.isFeed(contentType: nil, data: Data(jsonFeed.utf8)))
    }

    func testAnHTMLPageIsNotAFeed() {
        let page = Data("<!DOCTYPE html><html><head><title>No</title></head><body>Story</body></html>".utf8)
        XCTAssertFalse(FeedParser.isFeed(contentType: "text/html", data: page))
        XCTAssertFalse(FeedParser.isFeed(contentType: nil, data: page))
    }

    // MARK: - Entities

    func testNamedEntitiesDoNotBreakTheWholeDocument() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Entities</title>
          <item><title>Caf&eacute; & dash</title><description>one&nbsp;two&mdash;three</description></item>
        </channel></rss>
        """
        let feed = try XCTUnwrap(FeedParser.parse(xml: xml))
        XCTAssertEqual(feed.title, "Entities")
        XCTAssertEqual(feed.entries.count, 1)
        XCTAssertEqual(feed.entries[0].title, "Café & dash")
        XCTAssertEqual(feed.entries[0].summary, "one two\u{2014}three")
    }

    func testSanitizeEntitiesKeepsXMLsOwnFive() {
        let out = FeedParser.sanitizeEntities("a & b < c > d \"e\" &apos;f&apos;")
        // The bare ampersand is ESCAPED: XML forbids a raw "&" in its
        // text, and one unescaped ampersand rejects the whole document.
        XCTAssertEqual(out, "a &amp; b < c > d \"e\" &apos;f&apos;")
    }

    func testSanitizeEntitiesRewritesUnknownNamedEntitiesToSpaces() {
        XCTAssertEqual(FeedParser.sanitizeEntities("one&nbsp;two"), "one&#160;two")
        XCTAssertEqual(FeedParser.sanitizeEntities("one&bogus;two"), "one two")
        // A bare ampersand is text, not an entity — it is escaped so the
        // document stays parseable, and the parser decodes it back.
        XCTAssertEqual(FeedParser.sanitizeEntities("Tom & Jerry"), "Tom &amp; Jerry")
    }

    // MARK: - Dates

    func testParsesTheDateFormatsFeedsUse() {
        XCTAssertNotNil(FeedParser.parseDate("Wed, 02 Oct 2002 13:00:00 GMT"))
        XCTAssertNotNil(FeedParser.parseDate("Tue, 01 Jan 2030 09:30:00 +0200"))
        XCTAssertNotNil(FeedParser.parseDate("2026-05-04T10:20:30Z"))
        XCTAssertNotNil(FeedParser.parseDate("2026-05-04T10:20:30+02:00"))
        XCTAssertNotNil(FeedParser.parseDate("2026-02-03T04:05:06.789Z"))
        XCTAssertNil(FeedParser.parseDate("last tuesday"))
        XCTAssertNil(FeedParser.parseDate(nil))
    }

    func testFractionalSecondsParseToTheSameSecond() throws {
        let date = try XCTUnwrap(FeedParser.parseDate("2026-02-03T04:05:06.789Z"))
        XCTAssertEqual(date.timeIntervalSince1970, 1770091506, accuracy: 1)
    }

    // MARK: - Images

    func testFirstImageURLInABody() {
        let html = "<p>text</p><img src=\"https://cdn.example/pic.jpg\" alt=\"x\">"
        XCTAssertEqual(
            FeedParser.firstImageURL(in: html),
            URL(string: "https://cdn.example/pic.jpg")
        )
        XCTAssertNil(FeedParser.firstImageURL(in: "<p>no picture</p>"))
    }

    func testRSSEnclosureIsTheEntryImage() throws {
        let xml = """
        <rss version="2.0"><channel><title>Podcast</title>
          <item><title>Episode</title><link>https://example.com/e</link>
            <description>text</description>
            <enclosure url="https://example.com/cover.jpg" type="image/jpeg" length="1"/>
          </item>
        </channel></rss>
        """
        let feed = try XCTUnwrap(FeedParser.parse(xml: xml))
        XCTAssertEqual(feed.entries[0].imageURL, URL(string: "https://example.com/cover.jpg"))
    }

    func testANonImageEnclosureIsNotTheEntryImage() throws {
        let xml = """
        <rss version="2.0"><channel><title>Podcast</title>
          <item><title>Episode</title><link>https://example.com/e</link>
            <description>text</description>
            <enclosure url="https://example.com/audio.mp3" type="audio/mpeg" length="1"/>
          </item>
        </channel></rss>
        """
        let feed = try XCTUnwrap(FeedParser.parse(xml: xml))
        XCTAssertNil(feed.entries[0].imageURL)
    }

    // MARK: - Limits

    func testTheEntryCapHolds() {
        var items = ""
        for index in 0..<(FeedParser.maxEntries + 25) {
            items += "<item><title>Item \(index)</title><link>https://example.com/\(index)</link></item>"
        }
        let xml = "<rss version=\"2.0\"><channel><title>Many</title>\(items)</channel></rss>"
        let feed = FeedParser.parse(xml: xml)
        XCTAssertEqual(feed?.entries.count, FeedParser.maxEntries)
    }

    func testAFeedWithNoItemsIsNotAFeed() {
        XCTAssertNil(FeedParser.parse(xml: "<rss version=\"2.0\"><channel><title>Empty</title></channel></rss>"))
        XCTAssertNil(FeedParser.parse(xml: ""))
    }
}
